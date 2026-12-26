# Runs inside a RISE image VM, as SYSTEM, through a managed Run Command of proof P-16 (input agent_install image).
# It does what the engine will do on a hardened image: wait until the first start of the image is over, then let the
# script of the image, C:\RISE\bin\register-host.ps1, install the AVD agent and the boot loader with the registration
# token. An image from 2026.12.7 on carries the two installers in C:\RISE\vendor and register-host.ps1 uses those; an image
# without them (C:\RISE\vendor is empty) gets the installers from this script: it fetches them from Microsoft, checks the
# signature and hands them to register-host.ps1 with -AgentMsi and -BootLoaderMsi.
#
# Written to run in Constrained Language Mode: an enforced App Control policy runs a script that it does not allow
# in that mode. So only cmdlets, operators and property reads: no method calls, no type literals, no Add-Type, no
# New-Object, no COM. A test parses this file and fails on anything else, and runs it in a constrained session.
#
# The registration token arrives as a protected parameter. It is never printed, never logged and never written to a
# file. The output is a list of facts `rise.<name>=<value>`: the pipeline reads those lines and nothing else.
#
# The token parameter has no Parameter(Mandatory) attribute: in run 51910559200 the handler's start of this script with an argument (a protected
# one and a plain one) was refused ('Cannot dot-source this command because it was defined in a different language mode') while the same
# text without an argument, and a small script with the same argument, started. Whether that attribute is the cause is what the next run
# measures; an empty token is checked in the body instead.
param(
    [string] $RegistrationToken,

    [string] $RiseRoot = 'C:\RISE',

    [string] $WorkDirectory = (Join-Path $env:SystemRoot 'Temp\rise-avd'),

    [ValidateRange(0, 60)]
    [int] $FirstStartMinutes = 12,

    # How long register-host.ps1 may wait for the boot canary to prove that AppLocker refused a student in this boot (the
    # registration gate of the image). The pipeline waited for that proof before it sent this script (Wait-AppLockerProof.ps1),
    # so this is only what is left for a canary that is still busy.
    [ValidateRange(0, 3600)]
    [int] $EnforcementWaitSeconds = 180,

    # The pipeline never changes this. The tests of the script turn the measurement aid off, because auditpol changes
    # the audit policy of the machine that runs the test.
    [ValidateSet('yes', 'no')]
    [string] $DropAudit = 'yes'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Write-Fact {
    param([string] $Name, [string] $Value)
    Write-Output ('rise.' + $Name + '=' + $Value)
}

# The language mode that this Run Command got: FullLanguage, or ConstrainedLanguage under an enforced allow list.
Write-Fact 'langmode' $ExecutionContext.SessionState.LanguageMode

if (-not $RegistrationToken) {
    Write-Fact 'regexit' '2'
    Write-Fact 'error' 'NoRegistrationToken'
    exit 2
}

$failed = $false
try {
    if (-not (Test-Path -LiteralPath $RiseRoot)) {
        throw 'NoRiseImage'
    }

    # Measurement aid for the check after the restart: from here on the firewall of Windows writes down the
    # connections that it drops (event 5157). This VM is a proof VM that is deleted at the end of the run.
    $auditSet = 'failed'
    if ($DropAudit -eq 'no') {
        $auditSet = 'off'
    }
    else {
        try {
            $null = & (Join-Path $env:SystemRoot 'System32\auditpol.exe') /set '/subcategory:{0CCE9226-69AE-11D9-BED3-505054503030}' /failure:enable 2>&1
            if ($LASTEXITCODE -eq 0) {
                $auditSet = 'on'
            }
        }
        catch {
            $null = $_
        }
    }
    Write-Fact 'auditset' $auditSet

    # The first start joins the VM to Microsoft Entra before anything else, reads the profile from the user data
    # and closes the firewall; register-host.ps1 refuses to run without a successful first start. Wait for it.
    $firstBoot = 'timeout'
    $statePath = Join-Path $RiseRoot 'state\first-boot.json'
    $deadline = (Get-Date) + (New-TimeSpan -Minutes $FirstStartMinutes)
    while ($firstBoot -eq 'timeout' -and (Get-Date) -lt $deadline) {
        if (Test-Path -LiteralPath $statePath -PathType Leaf) {
            try {
                $first = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
                $result = [string] $first.result
                if ($result -ceq 'success' -or $result -ceq 'failed') {
                    $firstBoot = $result
                }
            }
            catch {
                # A file that is being written: try again.
                $null = $_
            }
        }
        if ($firstBoot -eq 'timeout') {
            Start-Sleep -Seconds 10
        }
    }
    Write-Fact 'firstboot' $firstBoot
    if ($firstBoot -cne 'success') {
        throw 'FirstStartNotDone'
    }
    # The first start waits for the Entra join as its first step and fails without it.
    Write-Fact 'aadjoined' 'YES'

    $registerScript = Join-Path $RiseRoot 'bin\register-host.ps1'
    if (-not (Test-Path -LiteralPath $registerScript -PathType Leaf)) {
        throw 'RegisterHostMissing'
    }

    # An image from 2026.12.7 on carries the two installers in C:\RISE\vendor, and register-host.ps1 finds them there and checks
    # their hash, signature and publisher itself. Only an image without them needs the installers from Microsoft.
    $vendorDirectory = Join-Path $RiseRoot 'vendor'
    $vendorAgent = @(Get-ChildItem -LiteralPath $vendorDirectory -Filter 'Microsoft.RDInfra.RDAgent.Installer-x64*.msi' -File -ErrorAction SilentlyContinue)
    $vendorBootLoader = @(Get-ChildItem -LiteralPath $vendorDirectory -Filter 'Microsoft.RDInfra.RDAgentBootLoader.Installer-x64*.msi' -File -ErrorAction SilentlyContinue)
    $fromVendor = ($vendorAgent.Count -eq 1 -and $vendorBootLoader.Count -eq 1)
    Write-Fact 'vendor' $(if ($fromVendor) { 'yes' } else { 'no' })

    $installers = @(
        @{ Name = 'agent'; LinkId = '2310011' },
        @{ Name = 'bootloader'; LinkId = '2311028' }
    )
    $paths = @{}
    if (-not $fromVendor) {
        $null = New-Item -ItemType Directory -Force -Path $WorkDirectory
    }
    foreach ($installer in $(if ($fromVendor) { @() } else { $installers })) {
        $path = Join-Path $WorkDirectory ($installer.Name + '.msi')
        $downloaded = $false
        for ($attempt = 1; $attempt -le 5 -and -not $downloaded; $attempt++) {
            try {
                Invoke-WebRequest -UseBasicParsing -Uri ('https://go.microsoft.com/fwlink/?linkid=' + $installer.LinkId) -OutFile $path -MaximumRedirection 10 -TimeoutSec 180
                $downloaded = $true
            }
            catch {
                if ($attempt -eq 5) {
                    throw 'DownloadFailed'
                }
                Start-Sleep -Seconds (15 * $attempt)
            }
        }
        $signature = Get-AuthenticodeSignature -FilePath $path
        $valid = ($signature.Status -eq 'Valid') -and ($null -ne $signature.SignerCertificate) -and ($signature.SignerCertificate.Subject -match 'O=Microsoft Corporation')
        Write-Fact ('signature' + $installer.Name) $(if ($valid) { 'valid' } else { 'invalid' })
        if (-not $valid) {
            throw 'InvalidSignature'
        }
        $hash = Get-FileHash -LiteralPath $path -Algorithm SHA256
        Write-Fact ('sha' + $installer.Name) ($hash.Hash -replace '^(.{16}).*$', '$1')
        $paths[$installer.Name] = $path
    }

    # The registration gate of the image (register-host.ps1 asks the boot canary for proof about this boot, and refuses with exit
    # code 3 without it) is newer than image 2026.12.5: only a script that has the parameter gets it.
    $gateSupported = Select-String -LiteralPath $registerScript -Pattern 'EnforcementWaitSeconds' -Quiet
    Write-Fact 'regate' $(if ($gateSupported) { 'yes' } else { 'no' })
    $registerArguments = @{ RegistrationToken = $RegistrationToken }
    if (-not $fromVendor) {
        $registerArguments['AgentMsi'] = $paths['agent']
        $registerArguments['BootLoaderMsi'] = $paths['bootloader']
    }
    if ($gateSupported) {
        $registerArguments['EnforcementWaitSeconds'] = $EnforcementWaitSeconds
    }
    $registerStart = Get-Date
    $output = @(& $registerScript @registerArguments -Apply 2>&1)
    $registerExit = $LASTEXITCODE
    Write-Fact 'regseconds' ([string] [int] (New-TimeSpan -Start $registerStart -End (Get-Date)).TotalSeconds)
    Write-Fact 'regexit' ([string] $registerExit)

    # What the boot canary wrote about this boot: the proof that the gate asked for. Short values of a fixed form only.
    $enforcePath = Join-Path $RiseRoot 'state\enforcement.json'
    if (Test-Path -LiteralPath $enforcePath -PathType Leaf) {
        try {
            $enforce = Get-Content -LiteralPath $enforcePath -Raw | ConvertFrom-Json
            $enforceState = [string] ($enforce | Select-Object -Property state).state
            if ($enforceState -match '^[a-z]{3,12}$') {
                Write-Fact 'enfstate' $enforceState
            }
            $enforceAfter = [string] ($enforce | Select-Object -Property blockedAfterSeconds).blockedAfterSeconds
            if ($enforceAfter -match '^[0-9]{1,6}$') {
                Write-Fact 'enfafter' $enforceAfter
            }
            $enforceRepair = [string] ($enforce | Select-Object -Property repairedBy).repairedBy
            if ($enforceRepair -match '^[a-z-]{3,30}$') {
                Write-Fact 'enfrepair' $enforceRepair
            }
        }
        catch {
            $null = $_
        }
    }
    if ($registerExit -ne 0) {
        # The first line that register-host.ps1 calls an error, cut down to the characters that a fact may hold.
        # The token is not in that text (the script redacts it); a line that holds it anyway is not shown.
        $reason = 'none'
        foreach ($line in $output) {
            $text = [string] $line
            if ($text -like ('*' + $RegistrationToken + '*')) {
                $text = 'FOUT token in output'
            }
            if ($reason -eq 'none' -and $text -match '^FOUT') {
                $reason = ($text -replace '[^A-Za-z0-9._-]+', '-') -replace '^-+|-+$', ''
                $reason = $reason -replace '^(.{1,60}).*$', '$1'
            }
        }
        Write-Fact 'reason' $reason
        throw 'RegisterHostFailed'
    }
    Write-Fact 'result' 'ok'
}
catch {
    # Only a short name reaches the output: the text of an exception can hold a path or a URL.
    $name = [string] $_.Exception.Message
    if ($name -notmatch '^[A-Za-z]{3,40}$') {
        $name = 'Unexpected'
    }
    Write-Fact 'error' $name
    $failed = $true
}
finally {
    Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failed) {
    exit 1
}
exit 0
