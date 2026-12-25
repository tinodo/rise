# Build-LaunchHelperStep.ps1 - bouwt de hulp-exe van de launcher op de build-VM. Dit is de stap 'launchhelper' na de pakketten en voor 'policy'
# (image/build/post-pack-steps.json). Windows PowerShell 5.1, alleen ASCII.
# Het script doet niets zelf: het roept C:\RISE\bin\Build-LaunchHelper.ps1 aan (de payload zet het daar neer; zie image/payload/scripts) en geeft zijn uitvoer en
# afsluitcode door, zoals Build-Shell.ps1 dat met build-shell.ps1 doet. Zo is het script ook beschikbaar op een test-VM waar alleen de payload is neergezet.
# Zonder -Apply is dit een plan: Build-LaunchHelper.ps1 draait dan ook zonder -Apply en bouwt niets. De stap policy (Build-Policy.ps1) leest RiseLaunchHelper.exe zelf, zet hem op hash op
# de toegestane lijst en legt de hash vast in manifest.json; draai deze stap dus altijd voor policy.
# -Root verlegt C:\RISE (voor tests), -BuilderPath het script dat gebouwd wordt (voor tests).
[CmdletBinding()]
param(
    [switch] $Apply,
    [string] $Root = 'C:\RISE',
    [string] $BuilderPath
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$exitCode = 0
try {
    if (-not $BuilderPath) { $BuilderPath = Join-Path $Root.TrimEnd('\') 'bin\Build-LaunchHelper.ps1' }
    if (-not (Test-Path -LiteralPath $BuilderPath -PathType Leaf)) {
        throw ('input-missing: ' + $BuilderPath + ' ontbreekt. De manifestregels van image/payload/scripts zetten het neer.')
    }
    $arguments = @{ Root = $Root }
    if ($Apply) { $arguments['Apply'] = $true }
    $global:LASTEXITCODE = 0
    $lines = @(& $BuilderPath @arguments)
    foreach ($line in $lines) { Write-Output ([string] $line) }
    if ([int] $global:LASTEXITCODE -ne 0) { $exitCode = 1 }
}
catch {
    $exitCode = 1
    $text = [regex]::Replace([string] $_.Exception.Message, '[^\x20-\x7e]', '?')
    if ($text.Length -gt 600) { $text = $text.Substring(0, 600) }
    Write-Output ('FOUT: ' + $text)
}
exit $exitCode
