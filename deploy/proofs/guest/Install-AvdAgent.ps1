# Runs inside a Windows 11 VM, as SYSTEM, through a managed Run Command of proof P-16.
# It joins nothing itself: it waits until the Microsoft Entra login extension has joined the VM,
# then installs the AVD agent with the registration token and then the agent boot loader.
#
# The registration token arrives as a protected parameter. It is never printed, never logged and
# never written to a file. The only output is the list of facts at the end of this file: the
# pipeline reads those lines and nothing else. No verbose installer log (it would hold the token).
param(
    [Parameter(Mandatory)]
    [string] $RegistrationToken
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Write-Fact {
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [string] $Value
    )

    # Straight to standard output, so that a fact never ends up in the return value of a function.
    [Console]::Out.WriteLine(('rise.{0}={1}' -f $Name, $Value))
}

function Test-EntraJoined {
    $text = (& "$env:SystemRoot\System32\dsregcmd.exe" /status 2>&1 | Out-String)
    return ($text -match '(?m)^\s*AzureAdJoined\s*:\s*YES\s*$')
}

function Get-Installer {
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [string] $LinkId,

        [Parameter(Mandatory)]
        [string] $Directory
    )

    $path = Join-Path $Directory "$Name.msi"
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            Invoke-WebRequest `
                -UseBasicParsing `
                -Uri "https://go.microsoft.com/fwlink/?linkid=$LinkId" `
                -OutFile $path `
                -MaximumRedirection 10 `
                -TimeoutSec 180
            break
        }
        catch {
            if ($attempt -eq 5) {
                throw
            }
            Start-Sleep -Seconds (15 * $attempt)
        }
    }
    $signature = Get-AuthenticodeSignature -FilePath $path
    $valid = $signature.Status -eq 'Valid' -and
        $null -ne $signature.SignerCertificate -and
        $signature.SignerCertificate.Subject -match 'O=Microsoft Corporation'
    Write-Fact -Name ('signature' + $Name) -Value $(if ($valid) { 'valid' } else { 'invalid' })
    if (-not $valid) {
        throw 'InvalidSignature'
    }
    return $path
}

function Install-Msi {
    param(
        [Parameter(Mandatory)]
        [string[]] $Arguments
    )

    # Exit code 1618: another installation is running (Windows Update, for example). Wait and retry.
    for ($attempt = 1; $attempt -le 10; $attempt++) {
        $process = Start-Process `
            -FilePath "$env:SystemRoot\System32\msiexec.exe" `
            -ArgumentList $Arguments `
            -Wait `
            -PassThru `
            -WindowStyle Hidden
        if ($process.ExitCode -ne 1618) {
            return [int] $process.ExitCode
        }
        Start-Sleep -Seconds 30
    }
    return 1618
}

$directory = Join-Path $env:SystemRoot 'Temp\rise-avd'
$failed = $false
try {
    [void] [System.IO.Directory]::CreateDirectory($directory)

    # Measurement aid for the check after the restart: from here on the firewall of Windows writes down
    # the connections that it drops (event 5157), so that the check can say what a closed firewall holds
    # back. This VM is a proof VM that is deleted at the end of the run.
    $auditSet = 'failed'
    try {
        [void] (& "$env:SystemRoot\System32\auditpol.exe" /set '/subcategory:{0CCE9226-69AE-11D9-BED3-505054503030}' /failure:enable 2>&1)
        $auditSet = $(if ($LASTEXITCODE -eq 0) { 'on' } else { 'failed' })
    }
    catch {
        $auditSet = 'failed'
    }
    Write-Fact -Name 'auditset' -Value $auditSet

    $joined = $false
    for ($attempt = 0; $attempt -lt 60 -and -not $joined; $attempt++) {
        $joined = Test-EntraJoined
        if (-not $joined) {
            Start-Sleep -Seconds 10
        }
    }
    Write-Fact -Name 'aadjoined' -Value $(if ($joined) { 'YES' } else { 'NO' })
    if (-not $joined) {
        throw 'NotJoined'
    }

    # On a RISE image the first start joins, reads the profile from the user data and closes the firewall.
    # The agent has to install and register under that firewall, so wait until the first start is over (at
    # most eight minutes). Without the folder C:\RISE (any other image) there is nothing to wait for.
    $firstBoot = 'none'
    if (Test-Path -LiteralPath (Join-Path $env:SystemDrive 'RISE')) {
        $firstBoot = 'timeout'
        $statePath = Join-Path $env:SystemDrive 'RISE\state\first-boot.json'
        for ($attempt = 0; $attempt -lt 48; $attempt++) {
            try {
                if (Test-Path -LiteralPath $statePath -PathType Leaf) {
                    $firstResult = [string] ([System.IO.File]::ReadAllText($statePath) | ConvertFrom-Json).result
                    if ($firstResult -cin @('success', 'failed')) {
                        $firstBoot = $firstResult
                        break
                    }
                }
            }
            catch {
                # A file that is being written: try again.
                $null = $_
            }
            Start-Sleep -Seconds 10
        }
    }
    Write-Fact -Name 'firstboot' -Value $firstBoot

    $agent = Get-Installer -Name 'agent' -LinkId '2310011' -Directory $directory
    $loader = Get-Installer -Name 'bootloader' -LinkId '2311028' -Directory $directory

    $agentExit = Install-Msi -Arguments @('/i', $agent, '/quiet', '/qn', '/norestart', "REGISTRATIONTOKEN=$RegistrationToken")
    Write-Fact -Name 'agentexit' -Value ([string] $agentExit)
    if ($agentExit -notin @(0, 3010)) {
        throw 'AgentInstallFailed'
    }

    $loaderExit = Install-Msi -Arguments @('/i', $loader, '/quiet', '/qn', '/norestart')
    Write-Fact -Name 'bootloaderexit' -Value ([string] $loaderExit)
    if ($loaderExit -notin @(0, 3010)) {
        throw 'BootLoaderInstallFailed'
    }
    Write-Fact -Name 'result' -Value 'ok'
}
catch {
    # Only a short name reaches the output: the text of an exception can hold a path or a URL.
    $name = [string] $_.Exception.Message
    if ($name -notmatch '^[A-Za-z]{3,40}$') {
        $name = $_.Exception.GetType().Name
    }
    Write-Fact -Name 'error' -Value ($name -replace '[^A-Za-z0-9._-]', '')
    $failed = $true
}
finally {
    Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failed) {
    exit 1
}
exit 0
