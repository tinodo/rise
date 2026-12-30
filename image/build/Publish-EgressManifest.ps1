[CmdletBinding()]
param(
    # De configuratie van de build, relatief aan de repository (image/config/<naam>.json).
    [Parameter(Mandatory)]
    [string] $Config,

    # De exacte naam van de imageversie die de build maakte, bijvoorbeeld 2026.12.16.
    [Parameter(Mandatory)]
    [string] $ImageVersion,

    # De commit waarmee de build liep (GITHUB_SHA): de werkmap moet er precies op staan.
    [Parameter(Mandatory)]
    [string] $BuildCommit,

    # De ref van de run (GITHUB_REF): alleen refs/heads/main.
    [string] $Ref = 'refs/heads/main',

    # Het nummer van de workflow-run (GITHUB_RUN_ID), alleen voor de commit-tekst.
    [string] $RunId = '',

    [string] $RepositoryRoot = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# De laatste stap van een geslaagde build met tests: het egress-manifest van de nieuwe imageversie op main zetten (zie Egress.Lib.ps1, Publish-EgressManifest). Dit draait in een aparte job
# zonder Azure, zonder environment en met alleen het recht om te schrijven in de repository. Het script schrijft niets anders dan image/egress/<imageversie>.json en pusht nooit met force.
. (Join-Path $PSScriptRoot 'Egress.Lib.ps1')

$root = if ($RepositoryRoot -ne '') { [IO.Path]::GetFullPath($RepositoryRoot) } else { $script:ImageBuildRepositoryRoot }
$result = Publish-EgressManifest -RepositoryRoot $root -Config $Config -ImageVersion $ImageVersion -BuildCommit $BuildCommit -Ref $Ref -RunId $RunId
$state = if ($result.Outcome -eq 'published') { "op main gezet (poging $($result.Attempts))" } else { 'stond al op main en is gelijk: niets gewijzigd' }
Add-StepSummary -Line @(
    "## Egress-manifest $ImageVersion",
    '',
    "- $($result.Path): $state; $($result.Summary).")
