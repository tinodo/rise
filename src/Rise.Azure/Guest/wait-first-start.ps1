# Runs inside a RISE exam VM, as SYSTEM, through a managed Run Command of the engine: it waits until the first start of
# the image is over and reports how it ended and whether the VM is joined to Microsoft Entra. It changes nothing.
#
# The output is two lines: 'RISE-START first-start' and 'RISE-REPORT {json}' with a fixed set of fields. Under an
# enforced allow list the text runs in Constrained Language Mode: only cmdlets, operators, casts and property reads.
param(
    [string] $RiseRoot = 'C:\RISE',

    [ValidateRange(0, 3600)]
    [int] $WaitSeconds = 1500,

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

Write-Output 'RISE-START first-start'

$image = Test-Path -LiteralPath $RiseRoot -PathType Container
$statePath = Join-Path $RiseRoot 'state\first-boot.json'
$deadline = (Get-Date) + (New-TimeSpan -Seconds $WaitSeconds)
$record = $null
$content = ''
$firstBoot = 'missing'
while ($image) {
    if (Test-Path -LiteralPath $statePath -PathType Leaf) {
        $firstBoot = 'running'
        try {
            $content = [string] (Get-Content -LiteralPath $statePath -Raw)
            $record = $content | ConvertFrom-Json
            $result = [string] ($record | Select-Object -Property result).result
            if ($result -ceq 'success' -or $result -ceq 'failed') {
                $firstBoot = $result
            }
        }
        catch {
            # A file that is being written: try again.
            $null = $_
        }
    }
    if ($firstBoot -ceq 'success' -or $firstBoot -ceq 'failed' -or (Get-Date) -ge $deadline) {
        break
    }
    Start-Sleep -Seconds $PollSeconds
}

# 'unknown' is not the same as 'not joined': only a line that says NO may get the VM replaced.
$joined = 'unknown'
$tenantId = ''
$deviceId = ''
try {
    $guid = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
    foreach ($line in @(dsregcmd.exe /status)) {
        $text = [string] $line
        if ($text -match '^\s*AzureAdJoined\s*:\s*(?<answer>YES|NO)\s*$') {
            $joined = $Matches['answer']
        }
        elseif ($text -match ('^\s*TenantId\s*:\s*(?<id>' + $guid + ')\s*$')) {
            $tenantId = $Matches['id']
        }
        elseif ($text -match ('^\s*DeviceId\s*:\s*(?<id>' + $guid + ')\s*$')) {
            $deviceId = $Matches['id']
        }
    }
}
catch {
    $null = $_
}

# The same rule as Test-RiseRebootDone of the image: after a first start that needs a restart, the policy is complete only
# in a start of Windows that is later than the one in which the first start checked itself.
$pendingReboot = $false
if ($firstBoot -ceq 'success') {
    $value = ($record | Select-Object -Property pendingReboot).pendingReboot
    if ($value -isnot [bool]) {
        $pendingReboot = $true
    }
    elseif ($value) {
        $pendingReboot = $true
        try {
            # The boot time is read from the text: a newer PowerShell turns a date in a JSON file into another time zone.
            if ($content -match '"bootTime"\s*:\s*"(?<time>[0-9TZ:.+-]{10,40})"') {
                $recorded = [datetime] $Matches['time']
                $booted = (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime
                if ((New-TimeSpan -Start $recorded -End $booted).TotalSeconds -gt 5) {
                    $pendingReboot = $false
                }
            }
        }
        catch {
            $null = $_
        }
    }
}

$status = 'pending'
$exitCode = 3
$reason = 'first-start-' + $firstBoot
if (-not $image) {
    $status = 'failed'
    $exitCode = 1
    $reason = 'no-rise-image'
}
elseif ($firstBoot -ceq 'success' -and $joined -eq 'YES') {
    $status = 'ok'
    $exitCode = 0
    $reason = ''
}
elseif ($firstBoot -ceq 'success' -and $joined -eq 'NO') {
    $status = 'failed'
    $exitCode = 1
    $reason = 'not-entra-joined'
}
elseif ($firstBoot -ceq 'success') {
    $reason = 'join-state-unknown'
}
elseif ($firstBoot -ceq 'failed') {
    $status = 'failed'
    $exitCode = 1
    $reason = 'first-start-failed'
    $code = [string] ($record | Select-Object -Property failure).failure
    if ($code -cmatch '^[a-z0-9-]{1,48}$') {
        $reason = $code
    }
}

$report = @{
    schema = 1
    step = 'first-start'
    status = $status
    exitCode = $exitCode
    reason = $reason
    bootTime = Get-BootTimeText
    facts = @{
        firstBoot = $firstBoot
        entraJoined = ($joined -eq 'YES')
        tenantId = $tenantId
        deviceId = $deviceId
        pendingReboot = $pendingReboot
    }
}
Write-Output ('RISE-REPORT ' + (ConvertTo-Json -InputObject $report -Compress -Depth 4))
exit 0
