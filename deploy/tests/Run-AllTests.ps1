[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$tests = @(
    'Test-Common.ps1',
    'Test-CliContracts.ps1',
    'Test-Teardown.ps1',
    'Test-Bootstrap.ps1',
    'Test-Proofs.ps1',
    'Test-Avd.ps1',
    'Test-Network.ps1'
)
$powerShell = (Get-Process -Id $PID).Path
$total = 0
$passed = 0

foreach ($test in $tests) {
    $path = Join-Path $PSScriptRoot $test
    $previousErrorActionPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(
            & $powerShell -NoProfile -File $path 2>&1
        )
    }
    finally {
        $ErrorActionPreference =
            $previousErrorActionPreference
    }
    $exitCode = [int] $global:LASTEXITCODE
    if ($exitCode -ne 0) {
        $output | Out-Host
        throw "$test is mislukt met exitcode $exitCode."
    }

    $summaryLine = @(
        $output |
            ForEach-Object { $_.ToString() } |
            Where-Object { $_ -match '^\{"Total":\d+,"Passed":\d+\}$' } |
            Select-Object -Last 1
    )
    if ($summaryLine.Count -ne 1) {
        $output | Out-Host
        throw "$test gaf geen testsamenvatting."
    }
    $summary = $summaryLine[0] | ConvertFrom-Json
    $total += [int] $summary.Total
    $passed += [int] $summary.Passed
    "PASS $test ($($summary.Passed)/$($summary.Total))" | Out-Host
}

if ($passed -ne $total) {
    throw "Niet alle tests zijn geslaagd: $passed/$total."
}

"Tests geslaagd: $passed/$total." | Out-Host
