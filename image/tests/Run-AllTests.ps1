[CmdletBinding()]
param(
    [string] $Filter = '*'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$windowsPowerShell = Join-Path $env:WINDIR `
    'System32\WindowsPowerShell\v1.0\powershell.exe'
$pwshPath = (Get-Process -Id $PID).Path

$files = @(
    Get-ChildItem -LiteralPath $PSScriptRoot -Filter 'Test-*.ps1' -File |
        Where-Object { $_.Name -like $Filter } |
        Sort-Object Name
)
if ($files.Count -eq 0) {
    throw 'Geen testbestanden gevonden.'
}

$total = 0
$passed = 0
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
    if ($exitCode -ne 0) {
        $output | ForEach-Object { $_.ToString() } | Out-Host
        throw "$($file.Name) is mislukt met exitcode $exitCode."
    }

    $summaryLine = @(
        $output |
            ForEach-Object { $_.ToString() } |
            Where-Object { $_ -match '^\{"Total":\d+,"Passed":\d+\}$' } |
            Select-Object -Last 1
    )
    if ($summaryLine.Count -ne 1) {
        $output | ForEach-Object { $_.ToString() } | Out-Host
        throw "$($file.Name) gaf geen testsamenvatting."
    }
    $summary = $summaryLine[0] | ConvertFrom-Json
    $total += [int] $summary.Total
    $passed += [int] $summary.Passed
    "PASS $($file.Name) ($($summary.Passed)/$($summary.Total))" | Out-Host
}

if ($passed -ne $total) {
    throw "Niet alle tests zijn geslaagd: $passed/$total."
}
"Tests geslaagd: $passed/$total." | Out-Host
