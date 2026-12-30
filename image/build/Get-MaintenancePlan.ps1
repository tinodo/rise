[CmdletBinding()]
param(
    # Het onderhoudsbestand, relatief aan de repository.
    [string] $Path = 'image/config/rise-maintenance.json',

    [string] $RepositoryRoot = '',

    # Waar de uitvoer voor de volgende taken van de workflow komt (GITHUB_OUTPUT); zonder pad schrijft het script alleen de samenvatting.
    [string] $OutputFile = $env:GITHUB_OUTPUT
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# De eerste taak van het maandelijkse onderhoud (image-maintenance.yml), zonder Azure: leest en controleert image/config/rise-maintenance.json en zijn configuraties, schrijft het plan in de
# samenvatting van de run en zet voor de volgende taken enabled (true of false) en matrix (de configuraties, een Azure-taak per configuratie) in de uitvoer. Een fout in het bestand of in een configuratie
# laat het script mislukken: dan start er geen Azure-taak en vraagt niemand goedkeuring.
. (Join-Path $PSScriptRoot 'Maintenance.Lib.ps1')

$root = if ($RepositoryRoot -ne '') { [IO.Path]::GetFullPath($RepositoryRoot) } else { $script:ImageBuildRepositoryRoot }
$plan = Get-MaintenancePlan -RepositoryRoot $root -Path $Path
Add-StepSummary -Line @(Get-MaintenanceSummaryLine -Plan $plan -RepositoryRoot $root)
if (@($plan.Problems).Count -gt 0) {
    throw ("Het onderhoudsplan klopt niet:`n" + ((@($plan.Problems) | ForEach-Object { "- $_" }) -join "`n"))
}
$enabled = if ($plan.Enabled -and @($plan.Items).Count -gt 0) { 'true' } else { 'false' }
if ($OutputFile) {
    Add-Content -LiteralPath $OutputFile -Value "enabled=$enabled" -Encoding utf8
    Add-Content -LiteralPath $OutputFile -Value "matrix=$(ConvertTo-MaintenanceMatrixJson -Plan $plan)" -Encoding utf8
}
Write-Host "Onderhoud: enabled=$enabled, $(@($plan.Items).Count) configuratie(s)."
