Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

Invoke-ImageTest -Name 'Live: de runner heeft beide PowerShell-hosts en de cmdlets voor beleid' -Action {
    $windowsPowerShell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    Assert-True (Test-Path -LiteralPath $windowsPowerShell) 'Windows PowerShell 5.1 aanwezig'
    $version = & $windowsPowerShell -NoProfile -Command '$PSVersionTable.PSVersion.Major'
    Assert-Equal 5 ([int] $version) 'Windows PowerShell is versie 5'
    $found = @(
        & $windowsPowerShell -NoProfile -Command `
            'Get-Command New-NetFirewallRule, Test-AppLockerPolicy -ErrorAction SilentlyContinue | ForEach-Object { $_.Name }'
    )
    Assert-True ($found -contains 'New-NetFirewallRule') 'cmdlets voor de firewall aanwezig'
    Assert-True ($found -contains 'Test-AppLockerPolicy') 'cmdlets voor AppLocker aanwezig'
}

Write-TestSummary
