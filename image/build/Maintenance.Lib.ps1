Set-StrictMode -Version Latest

# Het onderhoud van het examenimage: elke maand opnieuw bouwen en testen met de updates van Windows en van Office (besluit 14 van het ontwerp). Deze bibliotheek leest en controleert
# image/config/rise-maintenance.json (een schakelaar en een kleine lijst bouwconfiguraties) voor de workflow image-maintenance.yml en maakt het plan: de matrix voor de Azure-taken en een
# samenvatting die zegt wat er in de build vastligt en wat niet. Bibliotheek zonder param-blok (zie ImageManifest.Lib.ps1); Get-MaintenancePlan.ps1 is het script erboven.
. (Join-Path $PSScriptRoot 'ImageBuild.Lib.ps1')

$script:MaintenanceConfigRelativePath = 'image/config/rise-maintenance.json'
$script:MaintenanceSchemaPath = Join-Path $script:ImageBuildImageRoot 'schemas\maintenance.schema.json'
# Een bouw per maand en een versie krijgt een einddatum na zoveel dagen: korter dan een maand en een week laat de vorige versie verlopen voordat de volgende is getest en goedgekeurd.
$script:MaintenanceMinEndOfLifeDays = 45

# Wat een configuratie moet hebben om in het onderhoud te mogen. Elke regel geeft een fout (Problems) of een waarschuwing (Warnings). De algemene regels van een bouwconfiguratie (schema, preflight)
# controleert Read-ImageConfig; hier staan de regels die alleen voor het onderhoud gelden.
function Get-MaintenanceConfigIssue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $Config,
        [Parameter(Mandatory)] [string] $Path
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()
    if ((Get-BuildMethod -Config $Config) -ne 'vm') {
        $problems.Add("${Path}: het onderhoud bouwt met de bouwmethode vm (een eigen bouw-VM met Run Command); Image Builder (aib) past niet bij de opslagregels van de omgeving.")
    }
    $version = [string] (Get-OptionalProperty -InputObject $Config.windows -Name 'version' -Default '')
    if ($version -cne 'latest') {
        $problems.Add("${Path}: windows.version is $version en niet latest. Een onderhoudsbouw neemt elke maand de nieuwste Windows-image van de Marketplace; een vaste versie bouwt elke maand hetzelfde.")
    }
    if (-not (Get-WindowsUpdateSettings -Config $Config).Enabled) {
        $problems.Add("${Path}: windowsUpdate staat uit. Het onderhoud is er voor de updates van Windows.")
    }
    if (-not (Get-PostBuildSettings -Config $Config).Enabled) {
        $problems.Add("${Path}: postBuild.enabled staat uit. Een onderhoudsversie hoort getest te zijn (test-VM, probe en aanvalstest), anders krijgt ze het resultaat rise-tests niet.")
    }
    if (Test-AuditVersion -Config $Config) {
        $problems.Add("${Path}: de applicatiecontrole staat (deels) in audit. Een auditversie is nooit bruikbaar voor een examen en krijgt nooit het resultaat passed.")
    }
    if ((Get-OptionalProperty -InputObject (Get-OptionalProperty -InputObject $Config -Name 'buildVm') -Name 'continueAfterStepFailure' -Default $false) -eq $true) {
        $problems.Add("${Path}: buildVm.continueAfterStepFailure staat aan (diagnosemodus): die maakt nooit een imageversie.")
    }
    $days = [int] (Get-OptionalProperty -InputObject (Get-OptionalProperty -InputObject $Config -Name 'versioning') -Name 'endOfLifeDays' -Default 0)
    if ($days -lt $script:MaintenanceMinEndOfLifeDays) {
        $warnings.Add("${Path}: versioning.endOfLifeDays is $days; bij een bouw per maand is $($script:MaintenanceMinEndOfLifeDays) of meer verstandiger, anders is de vorige versie al verlopen voordat de nieuwe is getest. Azure dwingt de einddatum niet af (zie de documentatie), maar het rapport noemt de versie dan al.")
    }
    return [pscustomobject]@{ Problems = @($problems); Warnings = @($warnings) }
}

# Leest en controleert het onderhoudsbestand en de configuraties erin. Gooit niet bij een fout in het bestand: de fouten staan in Problems, zodat het plan ze kan tonen. Staat het onderhoud uit
# (enabled false), dan worden de configuraties niet gelezen: een kapotte configuratie mag het uitzetten niet in de weg zitten.
function Get-MaintenancePlan {
    [CmdletBinding()]
    param(
        [string] $RepositoryRoot = $script:ImageBuildRepositoryRoot,
        [string] $Path = $script:MaintenanceConfigRelativePath
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()
    $items = [System.Collections.Generic.List[object]]::new()
    $plan = [ordered]@{ Path = $Path; Enabled = $false; BuildResourceGroup = ''; Items = @(); Problems = @(); Warnings = @() }
    $full = Join-Path $RepositoryRoot ($Path -replace '/', '\')
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
        $plan.Problems = @("Het onderhoudsbestand $Path bestaat niet.")
        return [pscustomobject]$plan
    }
    $text = Get-Content -LiteralPath $full -Raw
    $schema = Test-JsonAgainstSchema -Json $text -SchemaFile $script:MaintenanceSchemaPath
    if (-not $schema.Valid) {
        $detail = @($schema.Errors | Select-Object -First 1)
        $plan.Problems = @("$Path volgt image/schemas/maintenance.schema.json niet$(if ($detail.Count -gt 0) { ': ' + (ConvertTo-SafeText -Text ([string] $detail[0])) } else { '.' })")
        return [pscustomobject]$plan
    }
    $document = $text | ConvertFrom-Json
    $plan.Enabled = ($document.enabled -eq $true)
    $plan.BuildResourceGroup = [string] (Get-OptionalProperty -InputObject $document -Name 'buildResourceGroup' -Default '')
    if ($plan.Enabled) {
        $slot = 0
        foreach ($configPath in @($document.configs)) {
            $slot++
            try {
                $config = Read-ImageConfig -Path ([string] $configPath) -RepositoryRoot $RepositoryRoot
            }
            catch {
                $problems.Add("${configPath}: $((ConvertTo-SafeText -Text $_.Exception.Message) -replace '\s+', ' ')")
                continue
            }
            $issue = Get-MaintenanceConfigIssue -Config $config -Path ([string] $configPath)
            foreach ($problem in $issue.Problems) { $problems.Add($problem) }
            foreach ($warning in $issue.Warnings) { $warnings.Add($warning) }
            $items.Add([pscustomobject]@{ Slot = $slot; Path = [string] $configPath; Name = [IO.Path]::GetFileNameWithoutExtension([string] $configPath); Config = $config })
        }
    }
    $plan.Items = @($items)
    $plan.Problems = @($problems)
    $plan.Warnings = @($warnings)
    return [pscustomobject]$plan
}

# De matrix voor de Azure-taken (strategy.matrix): per configuratie het pad en een volgnummer (slot, 1 of 2). Het volgnummer geeft elke taak een eigen uitvoer (version_1, version_2): de
# uitvoer van een matrix wordt samengevoegd en een naam die twee keer voorkomt, wordt overschreven (GitHub Docs, jobs.<job_id>.outputs). Met een vaste bouwgroep staat die bij elke taak.
function ConvertTo-MaintenanceMatrixJson {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [object] $Plan)

    $include = @(foreach ($item in @($Plan.Items)) {
            $entry = [ordered]@{ config = $item.Path; slot = [int] $item.Slot }
            if ($Plan.BuildResourceGroup) { $entry.buildResourceGroup = $Plan.BuildResourceGroup }
            $entry
        })
    return (ConvertTo-Json -InputObject ([ordered]@{ include = $include }) -Compress -Depth 5)
}

# Wat er in de build vastligt en wat niet, uit de bestanden zelf (niet uit een tekst die kan verouderen): de bron van Windows, Windows Update en per pakket de downloads met een controlesom en
# de keuze van kanaal en versie in configuration.xml van de Office Deployment Tool. Een regel is een waarde voor de tabel van het plan.
function Get-MaintenanceFact {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $Config,
        [string] $RepositoryRoot = $script:ImageBuildRepositoryRoot
    )

    $rows = [System.Collections.Generic.List[object]]::new()
    $windows = $Config.windows
    $latest = ([string] $windows.version -ceq 'latest')
    $rows.Add([pscustomobject]@{ Name = 'Windows-bron'; Text = "$($windows.publisher):$($windows.offer):$($windows.sku), versie $($windows.version): $(if ($latest) { 'niet vastgezet, de bouw leest de exacte versie van de Marketplace-image (vm image show) en legt hem vast in de samenvatting en in de tag rise-source-version' } else { 'VASTGEZET op een exacte versie' })" })
    $rows.Add([pscustomobject]@{ Name = 'Windows-uitgave'; Text = "vastgezet door de sku ($($windows.sku)): een nieuwe uitgave van Windows vraagt een wijziging van de configuratie" })
    $update = Get-WindowsUpdateSettings -Config $Config
    $rows.Add([pscustomobject]@{ Name = 'Windows Update'; Text = $(if ($update.Enabled) { "aan, hoogstens $($update.MaxPasses) passes; zonder titels met $($update.ExcludeTitles -join ' en ')" } else { 'UIT' }) })
    foreach ($pack in @(Get-OptionalProperty -InputObject $Config -Name 'packs' -Default @())) {
        $directory = Join-Path $RepositoryRoot "image\packs\$pack"
        $parts = [System.Collections.Generic.List[string]]::new()
        $manifest = Join-Path $directory 'pack.json'
        if (Test-Path -LiteralPath $manifest -PathType Leaf) {
            $definition = Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json
            foreach ($file in @(Get-OptionalProperty -InputObject $definition -Name 'files' -Default @())) {
                $parts.Add("download $([string] $file.name) vastgezet met SHA-256 in pack.json (een nieuwe versie is een wijziging van het pakket)")
            }
        }
        $odt = Join-Path $directory 'configuration.xml'
        if (Test-Path -LiteralPath $odt -PathType Leaf) {
            try {
                $add = ([xml] (Get-Content -LiteralPath $odt -Raw)).Configuration.Add
                $channel = [string] $add.GetAttribute('Channel')
                $pinned = [string] $add.GetAttribute('Version')
                $parts.Add($(if ($pinned -eq '') { "kanaal $channel zonder Version: de bouw haalt de actuele build van dat kanaal van de Office-CDN, niet vastgezet" } else { "kanaal $channel met VASTGEZETTE Version $pinned" }))
            }
            catch {
                $parts.Add('configuration.xml is niet te lezen')
            }
        }
        if ($parts.Count -gt 0) {
            $rows.Add([pscustomobject]@{ Name = "Pakket $pack"; Text = ($parts -join '; ') })
        }
    }
    $rows.Add([pscustomobject]@{ Name = 'Tests na de build'; Text = $(if ((Get-PostBuildSettings -Config $Config).Enabled) { 'aan; na slagen krijgt elke versie de tag rise-tests=passed' } else { 'UIT' }) })
    $galleries = @($Config.galleries | ForEach-Object { "$($_.name): $((@($_.targetRegions | ForEach-Object { "$($_.name) ($($_.replicaCount))" })) -join ', ')" })
    $rows.Add([pscustomobject]@{ Name = 'Galleries'; Text = ($galleries -join '; ') })
    $days = [int] (Get-OptionalProperty -InputObject (Get-OptionalProperty -InputObject $Config -Name 'versioning') -Name 'endOfLifeDays' -Default 0)
    $rows.Add([pscustomobject]@{ Name = 'Einddatum'; Text = $(if ($days -gt 0) { "$days dagen na de bouw" } else { 'geen' }) })
    $rows.Add([pscustomobject]@{ Name = 'Bouwtijd'; Text = "hoogstens $($Config.buildVm.buildTimeoutMinutes) minuten" })
    return @($rows)
}

# De samenvatting van het plan voor de run (Markdown).
function Get-MaintenanceSummaryLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $Plan,
        [string] $RepositoryRoot = $script:ImageBuildRepositoryRoot
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('## Onderhoud van het examenimage: plan')
    $lines.Add('')
    $lines.Add('| Onderdeel | Waarde |')
    $lines.Add('|---|---|')
    $lines.Add("| Bestand | $($Plan.Path) |")
    $lines.Add("| Onderhoud | $(if ($Plan.Enabled) { 'aan' } else { 'UIT (enabled false): er wordt niets gebouwd en er is geen goedkeuring nodig' }) |")
    $lines.Add("| Configuraties | $(@($Plan.Items).Count) |")
    $lines.Add("| Bouwgroep | $(if ($Plan.BuildResourceGroup) { "$($Plan.BuildResourceGroup) (vast: wordt na de run geleegd, niet verwijderd)" } else { 'een nieuwe resource group per run' }) |")
    foreach ($item in @($Plan.Items)) {
        $lines.Add('')
        $lines.Add("### $($item.Path) (taak $($item.Slot))")
        $lines.Add('')
        $lines.Add('| Onderdeel | Waarde |')
        $lines.Add('|---|---|')
        foreach ($row in @(Get-MaintenanceFact -Config $item.Config -RepositoryRoot $RepositoryRoot)) {
            $lines.Add("| $($row.Name) | $($row.Text) |")
        }
    }
    foreach ($warning in @($Plan.Warnings)) { $lines.Add(''); $lines.Add("- Waarschuwing: $warning") }
    foreach ($problem in @($Plan.Problems)) { $lines.Add(''); $lines.Add("- FOUT: $problem") }
    return @($lines)
}
