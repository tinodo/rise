# Install-FirstBoot.ps1 - zet de taak 'RISE First Boot' klaar op de build-VM. Dit is de stap 'firstboot' na de
# pakketten (image/build/post-pack-steps.json). Windows PowerShell 5.1, alleen ASCII.
# Zonder -Apply is dit een plan: het toont de taak als XML en registreert niets.
# Met -Apply roept het C:\RISE\bin\Install-FirstBootTask.ps1 -Apply aan. De taak draait first-boot.ps1 bij het
# opstarten van elke nieuwe VM; de build schrijft alleen bestanden en deze taak (besluit 13).
# -Root verlegt C:\RISE, -LibPath de modules; -Providers geeft een test door aan Install-FirstBootTask.ps1.
[CmdletBinding()]
param(
    [switch] $Apply,
    [string] $Root = 'C:\RISE',
    [string] $LibPath = (Join-Path $Root 'bin\lib'),
    [hashtable] $Providers
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$exitCode = 0
try {
    $taskScript = Join-Path $Root 'bin\Install-FirstBootTask.ps1'
    if (-not (Test-Path -LiteralPath $taskScript -PathType Leaf)) { throw ('input-missing: ' + $taskScript + ' ontbreekt.') }
    $arguments = @{ LibPath = $LibPath }
    if ($Apply) { $arguments['Apply'] = $true }
    if ($null -ne $Providers) { $arguments['Providers'] = $Providers }
    $global:LASTEXITCODE = 0
    $output = @(& $taskScript @arguments)
    $code = [int] $global:LASTEXITCODE
    Write-Output ('Install-FirstBoot.ps1 (' + $(if ($Apply) { 'apply' } else { 'plan' }) + ')')
    foreach ($line in $output) { Write-Output ([string] $line) }
    if ($code -ne 0) { throw ('firstboot-task: Install-FirstBootTask.ps1 gaf afsluitcode ' + $code + '.') }
}
catch {
    $exitCode = 1
    $text = [regex]::Replace([string] $_.Exception.Message, '[^\x20-\x7e]', '?')
    if ($text.Length -gt 600) { $text = $text.Substring(0, 600) }
    Write-Output ('FOUT: ' + $text)
}
exit $exitCode
