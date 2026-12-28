# Runs inside a RISE exam VM, as SYSTEM, through a managed Run Command of the engine: it waits until the boot canary of
# the image has proven that AppLocker refuses a student in this start of Windows (state\enforcement.json, the same rule
# as Test-RiseEnforcementProven of the image), or has said that it will not. It changes nothing.
#
# The output is two lines: 'RISE-START enforcement' and 'RISE-REPORT {json}' with a fixed set of fields. Under an
# enforced allow list the text runs in Constrained Language Mode: only cmdlets, operators, casts and property reads.
param(
    [string] $RiseRoot = 'C:\RISE',

    [ValidateRange(0, 3600)]
    [int] $WaitSeconds = 840,

    [ValidateRange(1, 60)]
    [int] $PollSeconds = 10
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

$script:BlockedAfter = $null
$script:RepairedBy = $null
function Get-ProofCode {
    # proven, never and error are final for this boot; pending is not yet (or a record of another boot); absent is no file.
    $script:BlockedAfter = $null
    $script:RepairedBy = $null
    $path = Join-Path $RiseRoot 'state\enforcement.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        return 'absent'
    }
    try {
        $content = [string] (Get-Content -LiteralPath $path -Raw)
        $record = $content | ConvertFrom-Json
        # The boot time is read from the text: a newer PowerShell turns a date in a JSON file into another time zone.
        if ($content -notmatch '"bootTime"\s*:\s*"(?<time>[0-9TZ:.+-]{10,40})"') {
            return 'pending'
        }
        $recorded = [datetime] $Matches['time']
        $booted = (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime
        $difference = (New-TimeSpan -Start $booted -End $recorded).TotalSeconds
        if ($difference -lt -5 -or $difference -gt 5) {
            return 'pending'
        }
        if ([string] ($record | Select-Object -Property phase).phase -cne 'boot') {
            return 'pending'
        }
        $after = [string] ($record | Select-Object -Property blockedAfterSeconds).blockedAfterSeconds
        if ($after -match '^[0-9]{1,6}$') {
            $script:BlockedAfter = [int] $after
        }
        $repair = [string] ($record | Select-Object -Property repairedBy).repairedBy
        if ($repair -cmatch '^[a-z0-9-]{1,48}$') {
            $script:RepairedBy = $repair
        }
        $state = [string] ($record | Select-Object -Property state).state
        if ($state -ceq 'blocked') {
            return 'proven'
        }
        if ($state -ceq 'never' -or $state -ceq 'error') {
            return $state
        }
        return 'pending'
    }
    catch {
        # A file that is being written, or one that is not what it should be: not a proof yet.
        $null = $_
        return 'pending'
    }
}

Write-Output 'RISE-START enforcement'

$deadline = (Get-Date) + (New-TimeSpan -Seconds $WaitSeconds)
$proof = Get-ProofCode
while (($proof -ceq 'pending' -or $proof -ceq 'absent') -and (Get-Date) -lt $deadline) {
    Start-Sleep -Seconds $PollSeconds
    $proof = Get-ProofCode
}

$status = 'pending'
$exitCode = 3
$reason = 'applocker-proof-pending'
if ($proof -ceq 'proven') {
    $status = 'ok'
    $exitCode = 0
    $reason = ''
}
elseif ($proof -ceq 'never') {
    $status = 'failed'
    $exitCode = 1
    $reason = 'applocker-not-enforcing'
}
elseif ($proof -ceq 'error') {
    $status = 'failed'
    $exitCode = 1
    $reason = 'applocker-proof-error'
}

$report = @{
    schema = 1
    step = 'enforcement'
    status = $status
    exitCode = $exitCode
    reason = $reason
    bootTime = Get-BootTimeText
    facts = @{
        proof = $proof
        blockedAfterSeconds = $script:BlockedAfter
        repairedBy = $script:RepairedBy
    }
}
Write-Output ('RISE-REPORT ' + (ConvertTo-Json -InputObject $report -Compress -Depth 4))
exit 0
