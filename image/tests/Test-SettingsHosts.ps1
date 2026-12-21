Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# De tests Test-RisePolicy*.vm.ps1 draaien op de VM-host (Windows PowerShell 5.1). Het runnerscript
# start ze daarin. Hier draaien ze ook in PowerShell 7, en de Registry.pol van de echte gegevens
# moet op beide hosts byte voor byte gelijk zijn.
$pwshPath = (Get-Process -Id $PID).Path
$windowsPowerShell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'

function Invoke-HostScript {
    param([string] $HostPath, [string[]] $Arguments)
    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(& $HostPath @Arguments 2>&1 | ForEach-Object { $_.ToString() })
    }
    finally { $ErrorActionPreference = $previous }
    return [pscustomobject]@{ ExitCode = [int] $global:LASTEXITCODE; Output = $output }
}

foreach ($file in (Get-ChildItem -LiteralPath $PSScriptRoot -Filter 'Test-RisePolicy*.vm.ps1' -File | Sort-Object Name)) {
    $path = $file.FullName
    Invoke-ImageTest -Name "PowerShell 7: $($file.Name) geeft dezelfde uitkomst als in Windows PowerShell 5.1" -Action {
        $result = Invoke-HostScript $pwshPath @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $path)
        if ($result.ExitCode -ne 0) { $result.Output | Out-Host }
        Assert-Equal 0 $result.ExitCode 'exitcode'
        $summary = @($result.Output | Where-Object { $_ -match '^\{"Total":\d+,"Passed":\d+\}$' } | Select-Object -Last 1)
        Assert-Equal 1 $summary.Count 'testsamenvatting'
        $counts = $summary[0] | ConvertFrom-Json
        Assert-True ($counts.Total -gt 0) 'er zijn tests uitgevoerd'
        Assert-Equal $counts.Total $counts.Passed 'alle tests geslaagd'
    }
}

Invoke-ImageTest -Name 'Registry.pol van de echte gegevens is op Windows PowerShell 5.1 en PowerShell 7 byte voor byte gelijk' -Action {
    Assert-True (Test-Path -LiteralPath $windowsPowerShell) 'Windows PowerShell 5.1 is aanwezig'
    $registryDirectory = Join-Path (Get-ImageRoot) 'policy\registry'
    $modulePath = Join-Path (Get-ImageRoot) 'payload\scripts\lib\RisePolicy.psm1'
    $script = @"
Set-StrictMode -Version Latest
`$ErrorActionPreference = 'Stop'
Import-Module '$modulePath' -Force
`$settings = @(Get-RiseRegistrySettings -Directory '$registryDirectory')
`$sites = @(Get-RiseEdgeRegistrySettings -Sites @('exam.example.nl', 'docs.example.nl') -StartPage 'https://exam.example.nl/start')
`$sha = [System.Security.Cryptography.SHA256]::Create()
foreach (`$scope in @('machine', 'nonadmin')) {
    `$all = @(`$settings) + @(`$sites)
    `$bytes = ConvertTo-RiseRegistryPolBytes -Settings `$all -Scope `$scope
    Write-Output ('HASH ' + `$scope + ' ' + `$bytes.Length + ' ' + [System.BitConverter]::ToString(`$sha.ComputeHash(`$bytes)))
}
"@
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($script))
    $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded)
    $five = Invoke-HostScript $windowsPowerShell $arguments
    $seven = Invoke-HostScript $pwshPath $arguments
    if ($five.ExitCode -ne 0) { $five.Output | Out-Host }
    if ($seven.ExitCode -ne 0) { $seven.Output | Out-Host }
    Assert-Equal 0 $five.ExitCode 'exitcode van Windows PowerShell 5.1'
    Assert-Equal 0 $seven.ExitCode 'exitcode van PowerShell 7'
    $fiveHashes = @($five.Output | Where-Object { $_ -match '^HASH ' })
    $sevenHashes = @($seven.Output | Where-Object { $_ -match '^HASH ' })
    Assert-Equal 2 $fiveHashes.Count 'twee hashes uit Windows PowerShell 5.1'
    Assert-Equal 2 $sevenHashes.Count 'twee hashes uit PowerShell 7'
    Assert-Equal ($fiveHashes -join '|') ($sevenHashes -join '|') 'dezelfde bytes op beide hosts'
}

Write-TestSummary
