[CmdletBinding()]
param(
    [string] $Filter = '*'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'live\LiveGuard.ps1')
Assert-LiveEnvironment

$windowsPowerShell = Join-Path $env:WINDIR `
    'System32\WindowsPowerShell\v1.0\powershell.exe'
$pwshPath = (Get-Process -Id $PID).Path
$liveRoot = Join-Path $PSScriptRoot 'live'

$files = @(
    Get-ChildItem -LiteralPath $liveRoot -Filter 'Live-*.ps1' -File |
        Where-Object { $_.Name -like $Filter } |
        Sort-Object Name
)
if ($files.Count -eq 0) {
    'Geen live tests gevonden.' | Out-Host
    return
}

$total = 0
$passed = 0
$failed = @()
foreach ($file in $files) {
    $isVmTest = $file.Name -like '*.vm.ps1'
    $hostPath = if ($isVmTest) { $windowsPowerShell } else { $pwshPath }
    if (-not (Test-Path -LiteralPath $hostPath)) {
        throw "$($file.Name) vraagt een host die ontbreekt: $hostPath"
    }

    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(
            & $hostPath -NoProfile -ExecutionPolicy Bypass `
                -File $file.FullName 2>&1
        )
    }
    finally {
        $ErrorActionPreference = $previous
    }
    $exitCode = [int] $global:LASTEXITCODE
    $lines = @($output | ForEach-Object { $_.ToString() })
    $lines | Out-Host

    $summaryLine = @(
        $lines | Where-Object { $_ -match '^\{"Total":\d+,"Passed":\d+\}$' } |
            Select-Object -Last 1
    )
    if ($exitCode -ne 0 -or $summaryLine.Count -ne 1) {
        $failed += $file.Name
        "FAIL $($file.Name) (exitcode $exitCode)" | Out-Host
        continue
    }
    $summary = $summaryLine[0] | ConvertFrom-Json
    $total += [int] $summary.Total
    $passed += [int] $summary.Passed
    if ($summary.Passed -ne $summary.Total) {
        $failed += $file.Name
    }
    "PASS $($file.Name) ($($summary.Passed)/$($summary.Total))" | Out-Host
}

$line = "Live tests: $passed/$total geslaagd in $($files.Count) bestanden."
$line | Out-Host
if ($env:GITHUB_STEP_SUMMARY) {
    ('### Live tests', $line) | Out-File -FilePath $env:GITHUB_STEP_SUMMARY -Append -Encoding utf8
}
if ($failed.Count -gt 0) {
    throw "Live tests mislukt in: $($failed -join ', ')"
}
