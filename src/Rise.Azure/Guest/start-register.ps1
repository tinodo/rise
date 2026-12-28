# Runs inside a RISE exam VM, as SYSTEM, through a managed Run Command of the engine: it starts
# C:\RISE\bin\register-host.ps1 of the image once, with the call operator (under an enforced allow list a start with
# -File fails), and reports its exit code and a short reason code. The registration token arrives as a protected
# parameter; it is never printed, logged or written to a file, and no line of register-host.ps1 is copied to the output.
#
# The output is two lines: 'RISE-START register' and 'RISE-REPORT {json}' with a fixed set of fields. The token has no
# Parameter(Mandatory) attribute: in run 51910559200 the handler refused a starter that had it.
param(
    [string] $RegistrationToken,

    [string] $RiseRoot = 'C:\RISE',

    [ValidateRange(0, 3600)]
    [int] $EnforcementWaitSeconds = 300
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$WarningPreference = 'SilentlyContinue'
$ProgressPreference = 'SilentlyContinue'

function Get-BootTimeText {
    try {
        $booted = (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime
        return (Get-Date -Date $booted -Format 'yyyy-MM-ddTHH\:mm\:sszzz')
    }
    catch {
        $null = $_
        return $null
    }
}

function Get-ReasonCode {
    # A short code from the first error line of register-host.ps1 that says which problem it was; its text stays on the VM.
    param($Lines)
    foreach ($line in $Lines) {
        $text = [string] $line
        if ($text -cmatch '^FOUT: (?<code>[a-z0-9-]{1,48})(,[a-z0-9-]+)*(:|$)') {
            return $Matches['code']
        }
        if ($text -cmatch '^FOUT: Windows Installer logt') { return 'msi-logging-policy' }
        if ($text -cmatch '^FOUT: de installatie van de agent ') { return 'agent-install-failed' }
        if ($text -cmatch '^FOUT: de installatie van de boot loader ') { return 'boot-loader-install-failed' }
        if ($text -cmatch '^FOUT: het registratietoken is niet bruikbaar') { return 'token-unusable' }
        if ($text -cmatch '^FOUT: de eerste start is niet geslaagd') { return 'first-start-not-successful' }
        if ($text -cmatch '^FOUT: installatiebestand ontbreekt') { return 'installer-missing' }
    }
    return 'register-failed'
}

Write-Output 'RISE-START register'

$status = 'failed'
$exitCode = 1
$reason = 'register-failed'
try {
    $registerScript = Join-Path $RiseRoot 'bin\register-host.ps1'
    if (-not $RegistrationToken) {
        $reason = 'token-unusable'
    }
    elseif (-not (Test-Path -LiteralPath $registerScript -PathType Leaf)) {
        $reason = 'register-host-missing'
    }
    else {
        $registerArguments = @{ RegistrationToken = $RegistrationToken; Root = $RiseRoot }
        # The registration gate of the image: only a script that has the parameter gets it.
        if (Select-String -LiteralPath $registerScript -Pattern 'EnforcementWaitSeconds' -Quiet) {
            $registerArguments['EnforcementWaitSeconds'] = $EnforcementWaitSeconds
        }
        $global:LASTEXITCODE = $null
        $output = @(& $registerScript @registerArguments -Apply *>&1)
        $code = $global:LASTEXITCODE
        if ($null -ne $code -and $code -ge 0 -and $code -le 255) {
            $exitCode = [int] $code
        }
        if ($null -ne $code -and $code -eq 0) {
            $status = 'ok'
            $reason = ''
        }
        else {
            $reason = Get-ReasonCode $output
            if ($reason -ceq 'applocker-proof-pending') {
                $status = 'pending'
            }
        }
    }
}
catch {
    $null = $_
}

$report = @{
    schema = 1
    step = 'register'
    status = $status
    exitCode = $exitCode
    reason = $reason
    bootTime = Get-BootTimeText
    facts = @{
        registered = ($status -ceq 'ok')
    }
}
Write-Output ('RISE-REPORT ' + (ConvertTo-Json -InputObject $report -Compress -Depth 4))
exit 0
