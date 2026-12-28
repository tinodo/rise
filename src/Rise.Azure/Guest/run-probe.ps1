# Runs inside a RISE exam VM, as SYSTEM, through a managed Run Command of the engine: it starts C:\RISE\probe.ps1 of
# the image with the call operator and reports whether the VM is ready for an exam, with the codes of the failed checks.
#
# The output is two lines: 'RISE-START probe' and 'RISE-REPORT {json}' with a fixed set of fields. Under an enforced
# allow list the text runs in Constrained Language Mode: only cmdlets, operators, casts and property reads.
param(
    [string] $RiseRoot = 'C:\RISE'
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

function Get-ShortText {
    # Printable ASCII of a limited length, or nothing.
    param($Value, [int] $Maximum)
    $text = [string] $Value
    if (-not $text -or $text.Length -gt $Maximum -or $text -match '[^\x20-\x7e]') {
        return $null
    }
    return $text
}

Write-Output 'RISE-START probe'

$status = 'failed'
$exitCode = 1
$reason = 'probe-missing'
$ready = $false
$imageVersion = $null
$windowsBuild = $null
$profileId = $null
$reasons = @()
try {
    $probe = Join-Path $RiseRoot 'probe.ps1'
    if (Test-Path -LiteralPath $probe -PathType Leaf) {
        $reason = 'probe-failed'
        # probe.ps1 ends with exit code 0 in every case; the verdict is in the JSON line.
        $output = @(& $probe -Root $RiseRoot *>&1)
        $reason = 'probe-output-invalid'
        $json = $output | ForEach-Object { [string] $_ } | Where-Object { $_ -match '^\s*\{' } | Select-Object -Last 1
        if ($json) {
            $document = $json | ConvertFrom-Json
            $value = ($document | Select-Object -Property ready).ready
            if ($value -is [bool]) {
                $ready = $value
                $imageVersion = Get-ShortText ($document | Select-Object -Property imageVersion).imageVersion 40
                $windowsBuild = Get-ShortText ($document | Select-Object -Property windowsBuild).windowsBuild 40
                $profileId = Get-ShortText ($document | Select-Object -Property profile).profile 64
                $reasons = @(($document | Select-Object -Property reasons).reasons |
                        ForEach-Object { [string] $_ } |
                        Where-Object { $_ -cmatch '^[a-z0-9-]{1,48}$' } |
                        Select-Object -First 20)
                if ($ready) {
                    $status = 'ok'
                    $exitCode = 0
                    $reason = ''
                }
                else {
                    $status = 'pending'
                    $exitCode = 3
                    $reason = 'probe-not-ready'
                    if ($reasons.Count -gt 0) {
                        $reason = [string] $reasons[0]
                    }
                }
            }
        }
    }
}
catch {
    $null = $_
}

$report = @{
    schema = 1
    step = 'probe'
    status = $status
    exitCode = $exitCode
    reason = $reason
    bootTime = Get-BootTimeText
    facts = @{
        ready = $ready
        imageVersion = $imageVersion
        windowsBuild = $windowsBuild
        profile = $profileId
        reasons = @($reasons)
    }
}
Write-Output ('RISE-REPORT ' + (ConvertTo-Json -InputObject $report -Compress -Depth 4))
exit 0
