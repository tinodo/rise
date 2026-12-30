[CmdletBinding()]
param(
    # De configuratie van de build, relatief aan de repository (image/config/<naam>.json).
    [Parameter(Mandatory)]
    [string] $Config,

    # De exacte naam van de imageversie, bijvoorbeeld 2026.12.16.
    [Parameter(Mandatory)]
    [string] $ImageVersion,

    # De map met image/config en image/packs waaruit het manifest komt; standaard de repository van dit script. Een andere map is voor een versie die met een oudere commit is gebouwd.
    [string] $RepositoryRoot = '',

    # Waar het manifest komt; standaard image/egress/<imageversie>.json in de repository van dit script.
    [string] $OutputPath = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Schrijft het egress-manifest van een imageversie naar een bestand, zonder iets met git of Azure te doen (zie Egress.Lib.ps1). De pipeline zet het bestand na een build zelf op main
# (Publish-EgressManifest.ps1); dit script is voor een versie die er nog geen heeft, of voor een controle op een werkplek. Een eindpunt dat niet past (bijvoorbeeld tcp met een naam als host)
# laat het script mislukken met de reden.
. (Join-Path $PSScriptRoot 'Egress.Lib.ps1')

$source = if ($RepositoryRoot -ne '') { [IO.Path]::GetFullPath($RepositoryRoot) } else { $script:ImageBuildRepositoryRoot }
$manifest = New-EgressManifest -ConfigPath $Config -ImageVersion $ImageVersion -RepositoryRoot $source
$text = ConvertTo-EgressJson -Manifest $manifest
$problems = @(Test-EgressManifestText -Json $text -ExpectedImageVersion $ImageVersion)
if ($problems.Count -gt 0) {
    throw ("Het egress-manifest dat de generator maakte, klopt niet:`n" + (($problems | ForEach-Object { "- $_" }) -join "`n"))
}
$target = if ($OutputPath -ne '') { [IO.Path]::GetFullPath($OutputPath) } else { Join-Path $script:ImageBuildRepositoryRoot "image\egress\$ImageVersion.json" }
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target) | Out-Null
[IO.File]::WriteAllBytes($target, [Text.UTF8Encoding]::new($false).GetBytes($text))
Write-Host "Egress-manifest voor imageversie ${ImageVersion}: $(@($manifest.Endpoints).Count) eindpunten, geschreven naar $(Split-Path -Leaf $target)."
