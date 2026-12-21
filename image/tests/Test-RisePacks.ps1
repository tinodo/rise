Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$packsRoot = Join-Path (Get-ImageRoot) 'packs'
$packSchema = Join-Path (Get-ImageRoot) 'schemas\pack.schema.json'

$packDirectories = @(
    Get-ChildItem -LiteralPath $packsRoot -Directory |
        Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'pack.json') }
)

Invoke-ImageTest -Name 'Pakketten: er is minstens een pakket' -Action {
    Assert-True ($packDirectories.Count -ge 1) 'minstens een pakket met pack.json'
}

foreach ($directory in $packDirectories) {
    Invoke-ImageTest -Name "Pakket $($directory.Name): beschrijving, naam en bestanden" -Action {
        $json = Get-Content -LiteralPath (Join-Path $directory.FullName 'pack.json') -Raw
        Assert-True ([bool] (Test-Json -Json $json -SchemaFile $packSchema -ErrorAction SilentlyContinue)) `
            'pack.json volgt het schema'
        $pack = $json | ConvertFrom-Json
        Assert-Equal $directory.Name $pack.name 'de mapnaam is de naam van het pakket'
        Assert-True (Test-Path -LiteralPath (Join-Path $directory.FullName 'install.ps1')) 'install.ps1 aanwezig'
        Assert-True (Test-Path -LiteralPath (Join-Path $directory.FullName 'smoketest.ps1')) 'smoketest.ps1 aanwezig'
    }
}

Invoke-ImageTest -Name 'Pakket rise-testapp: bouwt in een testmap en slaagt voor de rooktest' -Action {
    $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    Assert-True (Test-Path -LiteralPath $csc) 'csc.exe van .NET Framework 4 is aanwezig'
    $pack = Join-Path $packsRoot 'rise-testapp'
    $workspace = New-TestWorkspace
    try {
        $installDirectory = Join-Path $workspace 'Program Files\RISE Testapp'
        & (Join-Path $pack 'install.ps1') -InstallDir $installDirectory | Out-Null
        Assert-True (Test-Path -LiteralPath (Join-Path $installDirectory 'testapp.exe')) 'testapp.exe is gemaakt'

        $result = & pwsh -NoProfile -File (Join-Path $pack 'smoketest.ps1') -InstallDir $installDirectory
        Assert-Equal 0 $LASTEXITCODE 'de rooktest geeft exitcode 0'
        Assert-True (($result | Select-Object -Last 1) -eq 'OK') 'de rooktest meldt OK'

        $extra = Start-Process -FilePath (Join-Path $installDirectory 'testapp.exe') -ArgumentList '--onbekend' -PassThru -Wait
        Assert-Equal 2 $extra.ExitCode 'extra argumenten worden geweigerd'
    }
    finally {
        Remove-TestWorkspace -Path $workspace
    }
}

Write-TestSummary
