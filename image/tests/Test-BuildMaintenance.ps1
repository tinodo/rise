Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$buildRoot = Join-Path (Get-ImageRoot) 'build'
. (Join-Path $buildRoot 'Maintenance.Lib.ps1')
. (Join-Path $buildRoot 'ImageLifecycle.Lib.ps1')

# Het maandelijkse onderhoud: het bestand image/config/rise-maintenance.json en zijn regels (Maintenance.Lib.ps1, Get-MaintenancePlan.ps1), de feiten over wat de bouw vastzet en wat niet, het
# testresultaat op een versie (de tag rise-tests) en het rapport over versies voorbij hun einddatum (ImageLifecycle.Lib.ps1). De workflow zelf controleert Test-BuildWorkflow.ps1; de koppeling met de
# bouw (de tag en de uitvoer image_version na de tests) controleert Test-BuildOrchestration.ps1. Alles draait offline, met een nagebootste az.

$repositoryRoot = Get-RepositoryRoot
$referenceConfig = 'image/config/rise-exam-reference.json'
$subscription = '00000000-0000-0000-0000-000000000101'
$utf8 = [Text.UTF8Encoding]::new($false)
$now = [datetime]::Parse('2026-12-20T10:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)

# Een map met image/config/rise-maintenance.json en eventueel bouwconfiguraties (naam -> tekst), zoals de repository ze heeft.
function New-MaintenanceRoot {
    param([Parameter(Mandatory)] [string] $MaintenanceJson, [hashtable] $Config = @{})

    $root = New-TestWorkspace
    $folder = Join-Path $root 'image\config'
    New-Item -ItemType Directory -Force -Path $folder | Out-Null
    [IO.File]::WriteAllText((Join-Path $folder 'rise-maintenance.json'), $MaintenanceJson, $utf8)
    foreach ($name in $Config.Keys) {
        [IO.File]::WriteAllText((Join-Path $folder $name), [string] $Config[$name], $utf8)
    }
    return $root
}

# De tekst van een bouwconfiguratie van de repository, met een wijziging: het blok krijgt de configuratie als object.
function Get-ConfigText {
    param([string] $Source = $referenceConfig, [scriptblock] $Change = $null)

    $config = Get-Content -LiteralPath (Join-Path $repositoryRoot ($Source -replace '/', '\')) -Raw | ConvertFrom-Json
    if ($null -ne $Change) { & $Change $config }
    return ($config | ConvertTo-Json -Depth 20)
}

function Get-MaintenanceJson {
    param([bool] $Enabled = $true, [string[]] $Configs = @(), [string] $BuildGroup = '')

    $document = [ordered]@{ schemaVersion = 1; enabled = $Enabled; configs = @($Configs) }
    if ($BuildGroup) { $document.buildResourceGroup = $BuildGroup }
    return (ConvertTo-Json -InputObject $document -Compress)
}

# Het plan voor een enkele configuratie (een kopie van een bouwconfiguratie van de repository, met een wijziging).
function Get-PlanFor {
    param([scriptblock] $Change = $null, [string] $Source = $referenceConfig)

    $root = New-MaintenanceRoot -MaintenanceJson (Get-MaintenanceJson -Configs @('image/config/fixture.json')) -Config @{ 'fixture.json' = (Get-ConfigText -Source $Source -Change $Change) }
    try {
        return (Get-MaintenancePlan -RepositoryRoot $root)
    }
    finally {
        Remove-TestWorkspace -Path $root
    }
}

function Assert-OneProblem {
    param([Parameter(Mandatory)] [object] $Plan, [Parameter(Mandatory)] [string] $Pattern, [Parameter(Mandatory)] [string] $Message)

    Assert-Equal 1 @($Plan.Problems).Count "$Message (een fout)"
    Assert-True (@($Plan.Problems)[0] -match $Pattern) "$Message ($(@($Plan.Problems)[0]))"
}

function New-Answer {
    param([string] $Json = '', [int] $ExitCode = 0, [string] $Error = '')
    return [pscustomobject]@{
        ExitCode = $ExitCode
        StdOut = $(if ($Json) { @($Json) } else { @() })
        StdErr = $(if ($Error) { @($Error) } else { @() })
    }
}

# Een nep-az: elke aanroep wordt bewaard en het blok beantwoordt hem (zonder antwoord: gelukt zonder uitvoer).
function Set-FakeAz {
    param([Parameter(Mandatory)] [scriptblock] $Handler)

    $script:Calls = [System.Collections.Generic.List[object]]::new()
    $script:FakeHandler = $Handler
    Set-AzSafeRunner -Runner {
        param($Arguments)
        $script:Calls.Add(@($Arguments))
        $answer = & $script:FakeHandler @($Arguments)
        if ($null -eq $answer) { $answer = [pscustomobject]@{ ExitCode = 0; StdOut = @(); StdErr = @() } }
        $answer
    }
}

function Get-OptionValue {
    param([object[]] $Arguments, [string] $Name)
    $index = [array]::IndexOf(@($Arguments), $Name)
    if ($index -lt 0) { return $null }
    return $Arguments[$index + 1]
}

$galleryConfig = [pscustomobject]@{
    imageDefinition = 'rise-win11-exam'
    galleries = @(
        [pscustomobject]@{ name = 'rise_exam_primary'; resourceGroup = 'rg-rise-gallery-primary' },
        [pscustomobject]@{ name = 'rise_exam_standby'; resourceGroup = 'rg-rise-gallery-standby' }
    )
}

$work = New-TestWorkspace
$previousSubscription = $env:AZURE_SUBSCRIPTION_ID
$previousSummary = $env:GITHUB_STEP_SUMMARY
$previousOutput = $env:GITHUB_OUTPUT
$env:AZURE_SUBSCRIPTION_ID = $subscription
try {
    Invoke-ImageTest -Name 'Onderhoud: het bestand van de repository volgt het schema en geeft een plan zonder fouten en zonder ID''s, met een matrix per configuratie' -Action {
        $plan = Get-MaintenancePlan
        Assert-Equal 0 @($plan.Problems).Count "het plan heeft geen fouten ($(@($plan.Problems) -join ' | '))"
        Assert-True $plan.Enabled 'het onderhoud staat aan'
        Assert-True (@($plan.Items).Count -ge 1 -and @($plan.Items).Count -le 2) 'een of twee configuraties'
        foreach ($item in @($plan.Items)) {
            Assert-True (Test-Path -LiteralPath (Join-Path $repositoryRoot ($item.Path -replace '/', '\'))) "de configuratie bestaat: $($item.Path)"
        }
        $matrix = ConvertTo-MaintenanceMatrixJson -Plan $plan | ConvertFrom-Json
        Assert-Equal @($plan.Items).Count @($matrix.include).Count 'de matrix heeft een taak per configuratie'
        Assert-Equal 1 ([int] @($matrix.include)[0].slot) 'het eerste volgnummer is 1'
        Assert-Equal $plan.Items[0].Path @($matrix.include)[0].config 'met het pad van de configuratie'
        $lines = @(Get-MaintenanceSummaryLine -Plan $plan)
        Assert-Equal '## Onderhoud van het examenimage: plan' $lines[0] 'de kop van de samenvatting'
        Assert-True (-not (Test-TextContainsGuid -Text ($lines -join "`n"))) 'geen ID''s in de samenvatting'
        Assert-True (-not (Test-TextContainsGuid -Text (ConvertTo-MaintenanceMatrixJson -Plan $plan))) 'geen ID''s in de matrix'
    }

    Invoke-ImageTest -Name 'Onderhoud: de matrix heeft een vaste vorm (volgnummers vanaf 1), ook met twee configuraties en bij een uitgezet onderhoud' -Action {
        $root = New-MaintenanceRoot -MaintenanceJson (Get-MaintenanceJson -Configs @('image/config/een.json', 'image/config/twee.json')) -Config @{ 'een.json' = (Get-ConfigText); 'twee.json' = (Get-ConfigText) }
        try {
            $plan = Get-MaintenancePlan -RepositoryRoot $root
            Assert-Equal 0 @($plan.Problems).Count "twee geldige configuraties ($(@($plan.Problems) -join ' | '))"
            Assert-Equal '{"include":[{"config":"image/config/een.json","slot":1},{"config":"image/config/twee.json","slot":2}]}' (ConvertTo-MaintenanceMatrixJson -Plan $plan) 'de matrix met twee taken'
        }
        finally {
            Remove-TestWorkspace -Path $root
        }
        # Uitgezet: de configuraties worden niet gelezen, ook een kapotte of ontbrekende staat het uitzetten niet in de weg.
        $off = New-MaintenanceRoot -MaintenanceJson (Get-MaintenanceJson -Enabled $false -Configs @('image/config/bestaat-niet.json'))
        try {
            $plan = Get-MaintenancePlan -RepositoryRoot $off
            Assert-True (-not $plan.Enabled) 'het onderhoud staat uit'
            Assert-Equal 0 @($plan.Items).Count 'geen configuraties'
            Assert-Equal 0 @($plan.Problems).Count 'en geen fouten'
            Assert-Equal '{"include":[]}' (ConvertTo-MaintenanceMatrixJson -Plan $plan) 'een lege matrix'
            Assert-True ((@(Get-MaintenanceSummaryLine -Plan $plan -RepositoryRoot $off) -join "`n") -match 'UIT \(enabled false\)') 'de samenvatting zegt dat het uit staat en dat er geen goedkeuring nodig is'
        }
        finally {
            Remove-TestWorkspace -Path $off
        }
    }

    Invoke-ImageTest -Name 'Onderhoud: een vaste bouwgroep staat in het plan, in elke taak van de matrix en in de samenvatting; een andere groep wordt geweigerd' -Action {
        $root = New-MaintenanceRoot -MaintenanceJson (Get-MaintenanceJson -Configs @('image/config/een.json') -BuildGroup 'rg-rise-imagebuild-we') -Config @{ 'een.json' = (Get-ConfigText) }
        try {
            $plan = Get-MaintenancePlan -RepositoryRoot $root
            Assert-Equal 0 @($plan.Problems).Count "een geldige bouwgroep ($(@($plan.Problems) -join ' | '))"
            Assert-Equal '{"include":[{"config":"image/config/een.json","slot":1,"buildResourceGroup":"rg-rise-imagebuild-we"}]}' (ConvertTo-MaintenanceMatrixJson -Plan $plan) 'de matrix noemt de bouwgroep'
            Assert-True ((@(Get-MaintenanceSummaryLine -Plan $plan -RepositoryRoot $root) -join "`n") -match 'rg-rise-imagebuild-we \(vast') 'en de samenvatting ook'
        }
        finally {
            Remove-TestWorkspace -Path $root
        }
        foreach ($bad in 'rg-rise-gallery-primary', 'rg-rise-imagebuild-WE', 'rg-rise-imagebuild-') {
            $other = New-MaintenanceRoot -MaintenanceJson (Get-MaintenanceJson -Configs @('image/config/een.json') -BuildGroup $bad) -Config @{ 'een.json' = (Get-ConfigText) }
            try {
                Assert-True (@((Get-MaintenancePlan -RepositoryRoot $other).Problems).Count -ge 1) "geweigerd: $bad"
            }
            finally {
                Remove-TestWorkspace -Path $other
            }
        }
    }

    Invoke-ImageTest -Name 'Onderhoud: het schema weigert een leeg bestand, meer dan twee configuraties, een pad buiten image/config, een onbekende sleutel en een ontbrekend bestand' -Action {
        $cases = @(
            @{ Name = 'geen configuraties'; Json = (Get-MaintenanceJson -Configs @()) },
            @{ Name = 'drie configuraties'; Json = (Get-MaintenanceJson -Configs @('image/config/a.json', 'image/config/b.json', 'image/config/c.json')) },
            @{ Name = 'twee keer dezelfde'; Json = (Get-MaintenanceJson -Configs @('image/config/a.json', 'image/config/a.json')) },
            @{ Name = 'een pad buiten image/config'; Json = (Get-MaintenanceJson -Configs @('docs/image/index.json')) },
            @{ Name = 'een pad met een map omhoog'; Json = (Get-MaintenanceJson -Configs @('image/config/../x.json')) },
            @{ Name = 'een onbekende sleutel'; Json = '{"schemaVersion":1,"enabled":true,"configs":["image/config/a.json"],"extra":1}' },
            @{ Name = 'enabled als tekst'; Json = '{"schemaVersion":1,"enabled":"ja","configs":["image/config/a.json"]}' },
            @{ Name = 'een andere schemaVersion'; Json = '{"schemaVersion":2,"enabled":true,"configs":["image/config/a.json"]}' }
        )
        foreach ($case in $cases) {
            $root = New-MaintenanceRoot -MaintenanceJson $case.Json
            try {
                $plan = Get-MaintenancePlan -RepositoryRoot $root
                Assert-Equal 1 @($plan.Problems).Count "$($case.Name): een fout"
                Assert-True (@($plan.Problems)[0] -match 'maintenance\.schema\.json') "$($case.Name): de fout noemt het schema ($(@($plan.Problems)[0]))"
                Assert-True (-not $plan.Enabled -and @($plan.Items).Count -eq 0) "$($case.Name): er wordt niets gebouwd"
            }
            finally {
                Remove-TestWorkspace -Path $root
            }
        }
        $empty = New-TestWorkspace
        try {
            $plan = Get-MaintenancePlan -RepositoryRoot $empty
            Assert-OneProblem -Plan $plan -Pattern 'bestaat niet' -Message 'een ontbrekend onderhoudsbestand'
        }
        finally {
            Remove-TestWorkspace -Path $empty
        }
        $missing = New-MaintenanceRoot -MaintenanceJson (Get-MaintenanceJson -Configs @('image/config/bestaat-niet.json'))
        try {
            Assert-OneProblem -Plan (Get-MaintenancePlan -RepositoryRoot $missing) -Pattern 'bestaat-niet\.json.*bestaat niet' -Message 'een configuratie die niet bestaat'
        }
        finally {
            Remove-TestWorkspace -Path $missing
        }
        $broken = New-MaintenanceRoot -MaintenanceJson (Get-MaintenanceJson -Configs @('image/config/kapot.json')) -Config @{ 'kapot.json' = '{"schemaVersion":1}' }
        try {
            Assert-OneProblem -Plan (Get-MaintenancePlan -RepositoryRoot $broken) -Pattern 'kapot\.json' -Message 'een configuratie die het schema van de bouwconfiguratie niet volgt'
        }
        finally {
            Remove-TestWorkspace -Path $broken
        }
    }

    Invoke-ImageTest -Name 'Onderhoud: de regels voor een configuratie in het onderhoud (vm, Windows latest, Windows Update aan, tests aan, geen audit, geen diagnosemodus) geven elk een eigen fout' -Action {
        Assert-Equal 0 @((Get-PlanFor).Problems).Count 'de referentiebouw voldoet aan de regels'
        Assert-OneProblem -Plan (Get-PlanFor -Change { param($c) $c.windows.version = '26200.7462.251207' }) -Pattern 'windows\.version is 26200\.7462\.251207 en niet latest' -Message 'een vaste Windows-versie'
        Assert-OneProblem -Plan (Get-PlanFor -Change { param($c) $c.windowsUpdate.enabled = $false }) -Pattern 'windowsUpdate staat uit' -Message 'Windows Update uit'
        Assert-OneProblem -Plan (Get-PlanFor -Change { param($c) $c.postBuild.enabled = $false }) -Pattern 'postBuild\.enabled staat uit' -Message 'tests na de build uit'
        Assert-OneProblem -Plan (Get-PlanFor -Change { param($c) $c.appControl.mode = 'audit' }) -Pattern 'applicatiecontrole staat \(deels\) in audit' -Message 'een auditversie'
        Assert-OneProblem -Plan (Get-PlanFor -Change { param($c) $c.buildVm.continueAfterStepFailure = $true }) -Pattern 'continueAfterStepFailure staat aan' -Message 'de diagnosemodus'
        $aib = Get-PlanFor -Source 'image/config/rise-test-aib.json'
        Assert-True (@($aib.Problems | Where-Object { $_ -match 'bouwmethode vm' }).Count -eq 1) 'Image Builder (aib) past niet bij het onderhoud'
        Assert-True (@($aib.Problems).Count -ge 2) 'een testconfiguratie voldoet ook aan de andere regels niet'
    }

    Invoke-ImageTest -Name 'Onderhoud: een einddatum korter dan 45 dagen is een waarschuwing, geen fout' -Action {
        $short = Get-PlanFor -Change { param($c) $c.versioning.endOfLifeDays = 44 }
        Assert-Equal 0 @($short.Problems).Count 'geen fout'
        Assert-Equal 1 @($short.Warnings).Count 'een waarschuwing'
        Assert-True (@($short.Warnings)[0] -match 'endOfLifeDays is 44' -and @($short.Warnings)[0] -match '45') 'met het getal en de grens'
        Assert-Equal 0 @((Get-PlanFor -Change { param($c) $c.versioning.endOfLifeDays = 45 }).Warnings).Count 'vanaf 45 dagen geen waarschuwing'
        Assert-Equal 0 @((Get-PlanFor -Change { param($c) $c.versioning.endOfLifeDays = 120 }).Warnings).Count 'ook niet bij 120 dagen'
    }

    Invoke-ImageTest -Name 'Onderhoud: de feiten uit de bestanden: Windows latest en uitgave vastgezet, Windows Update, het Office-kanaal zonder versie, de ODT vastgezet met een controlesom' -Action {
        $plan = Get-MaintenancePlan
        $item = @($plan.Items | Where-Object { $_.Config.packs -contains 'rise-office' })[0]
        Assert-True ($null -ne $item) 'het onderhoud bouwt een configuratie met het Office-pakket'
        $facts = @{}
        foreach ($row in @(Get-MaintenanceFact -Config $item.Config)) { $facts[$row.Name] = $row.Text }
        Assert-True ($facts['Windows-bron'] -match 'versie latest: niet vastgezet' -and $facts['Windows-bron'] -match 'rise-source-version') 'Windows: de nieuwste Marketplace-image, de exacte versie in de samenvatting en de tag'
        Assert-True ($facts['Windows-uitgave'] -match 'vastgezet door de sku \(win11-25h2-ent\)') 'de uitgave van Windows is vastgezet door de sku'
        Assert-True ($facts['Windows Update'] -match '^aan, hoogstens \d+ passes') 'Windows Update staat aan'
        Assert-True ($facts['Pakket rise-office'] -match 'download officedeploymenttool_\d+-\d+\.exe vastgezet met SHA-256') 'de ODT is vastgezet met een controlesom'
        Assert-True ($facts['Pakket rise-office'] -match 'kanaal MonthlyEnterprise zonder Version') 'het Office-kanaal heeft geen vaste versie: de bouw haalt de actuele build'
        Assert-True ($facts['Tests na de build'] -match 'rise-tests=passed') 'de tests en de tag'
        Assert-True ($facts['Galleries'] -match 'rise_exam_primary: westeurope \(3\), swedencentral \(1\)') 'de galleries en de doelregio''s'
        Assert-True ($facts['Einddatum'] -match '^\d+ dagen na de bouw$') 'de einddatum'
        Assert-True (-not (Test-TextContainsGuid -Text (($facts.Values) -join "`n"))) 'geen ID''s'

        # Een vaste Office-versie en een vaste Windows-versie worden als vastgezet gemeld.
        $root = New-TestWorkspace
        try {
            $packs = Join-Path $root 'image\packs\rise-office'
            New-Item -ItemType Directory -Force -Path $packs | Out-Null
            Copy-Item -LiteralPath (Join-Path $repositoryRoot 'image\packs\rise-office\pack.json') -Destination (Join-Path $packs 'pack.json')
            $xml = (Get-Content -LiteralPath (Join-Path $repositoryRoot 'image\packs\rise-office\configuration.xml') -Raw).Replace('Channel="MonthlyEnterprise"', 'Channel="MonthlyEnterprise" Version="16.0.99999.20000"')
            [IO.File]::WriteAllText((Join-Path $packs 'configuration.xml'), $xml, $utf8)
            $pinned = $item.Config | ConvertTo-Json -Depth 20 | ConvertFrom-Json
            $pinned.windows.version = '26200.7462.251207'
            $text = (@(Get-MaintenanceFact -Config $pinned -RepositoryRoot $root) | ForEach-Object { "$($_.Name): $($_.Text)" }) -join "`n"
            Assert-True ($text -match 'Windows-bron: .*VASTGEZET op een exacte versie') 'een vaste Windows-versie wordt gemeld'
            Assert-True ($text -match 'kanaal MonthlyEnterprise met VASTGEZETTE Version 16\.0\.99999\.20000') 'een vaste Office-versie wordt gemeld'
        }
        finally {
            Remove-TestWorkspace -Path $root
        }
    }

    Invoke-ImageTest -Name 'Onderhoud: Get-MaintenancePlan.ps1 zet enabled en matrix in de uitvoer, schrijft het plan, en laat een fout in een configuratie mislukken voor er iets start' -Action {
        $script = Join-Path $buildRoot 'Get-MaintenancePlan.ps1'
        $root = New-MaintenanceRoot -MaintenanceJson (Get-MaintenanceJson -Configs @('image/config/een.json')) -Config @{ 'een.json' = (Get-ConfigText) }
        try {
            $outputFile = Join-Path $root 'uitvoer.txt'
            $env:GITHUB_STEP_SUMMARY = Join-Path $root 'samenvatting.md'
            & $script -RepositoryRoot $root -OutputFile $outputFile *> $null
            $output = @(Get-Content -LiteralPath $outputFile)
            Assert-Equal 'enabled=true' $output[0] 'enabled true'
            Assert-Equal 'matrix={"include":[{"config":"image/config/een.json","slot":1}]}' $output[1] 'de matrix'
            $summary = Get-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Raw
            Assert-True ($summary -match '### image/config/een\.json \(taak 1\)' -and $summary -match '\| Windows-bron \|') 'het plan staat in de samenvatting'
        }
        finally {
            Remove-TestWorkspace -Path $root
        }
        $bad = New-MaintenanceRoot -MaintenanceJson (Get-MaintenanceJson -Configs @('image/config/slecht.json')) -Config @{ 'slecht.json' = (Get-ConfigText -Change { param($c) $c.windowsUpdate.enabled = $false }) }
        try {
            $outputFile = Join-Path $bad 'uitvoer.txt'
            $env:GITHUB_STEP_SUMMARY = Join-Path $bad 'samenvatting.md'
            Assert-Throws -Action { & $script -RepositoryRoot $bad -OutputFile $outputFile *> $null } -Pattern 'Het onderhoudsplan klopt niet' -Message 'een configuratie die niet past'
            Assert-True (-not (Test-Path -LiteralPath $outputFile)) 'zonder uitvoer: geen Azure-taak start'
            Assert-True ((Get-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Raw) -match '- FOUT: .*windowsUpdate staat uit') 'de fout staat ook in de samenvatting'
        }
        finally {
            Remove-TestWorkspace -Path $bad
        }
        $off = New-MaintenanceRoot -MaintenanceJson (Get-MaintenanceJson -Enabled $false -Configs @('image/config/een.json'))
        try {
            $outputFile = Join-Path $off 'uitvoer.txt'
            $env:GITHUB_STEP_SUMMARY = Join-Path $off 'samenvatting.md'
            & $script -RepositoryRoot $off -OutputFile $outputFile *> $null
            $output = @(Get-Content -LiteralPath $outputFile)
            Assert-Equal 'enabled=false' $output[0] 'uitgezet: enabled false'
            Assert-Equal 'matrix={"include":[]}' $output[1] 'en een lege matrix'
        }
        finally {
            Remove-TestWorkspace -Path $off
        }
    }

    Invoke-ImageTest -Name 'Testresultaat: de tag rise-tests komt op elke versie van de run met alleen --set, nooit met een andere wijziging, en een mislukking per versie wordt gemeld' -Action {
        $versions = @(
            [pscustomobject]@{ Ok = $true; Gallery = 'rise_exam_primary'; ResourceGroup = 'rg-rise-gallery-primary'; Version = '2026.12.2' },
            [pscustomobject]@{ Ok = $true; Gallery = 'rise_exam_standby'; ResourceGroup = 'rg-rise-gallery-standby'; Version = '2026.12.2' },
            [pscustomobject]@{ Ok = $false; Gallery = 'rise_exam_derde'; ResourceGroup = 'rg-rise-gallery-derde'; Version = '2026.12.2' }
        )
        Set-FakeAz -Handler { param($Arguments) $null }
        $recorded = Set-ImageVersionTestResult -Config $galleryConfig -Versions $versions -Result 'passed'
        Assert-Equal 2 $recorded.Recorded 'twee versies hebben de tag; een versie die niet gelukt is, krijgt hem niet'
        Assert-Equal 0 @($recorded.Failures).Count 'zonder fouten'
        Assert-Equal 2 $script:Calls.Count 'twee az-aanroepen'
        $first = @($script:Calls[0])
        Assert-Equal 'sig' $first[0] 'sig image-version update'
        Assert-Equal 'image-version' $first[1] 'sig image-version update'
        Assert-Equal 'update' $first[2] 'sig image-version update'
        Assert-Equal 'rg-rise-gallery-primary' (Get-OptionValue -Arguments $first -Name '--resource-group') 'de resource group van de gallery'
        Assert-Equal 'rise_exam_primary' (Get-OptionValue -Arguments $first -Name '--gallery-name') 'de gallery'
        Assert-Equal 'rise-win11-exam' (Get-OptionValue -Arguments $first -Name '--gallery-image-definition') 'de definitie'
        Assert-Equal '2026.12.2' (Get-OptionValue -Arguments $first -Name '--gallery-image-version') 'de versie'
        Assert-Equal 'tags.rise-tests=passed' (Get-OptionValue -Arguments $first -Name '--set') 'alleen de tag'
        Assert-Equal 'rise_exam_standby' (Get-OptionValue -Arguments @($script:Calls[1]) -Name '--gallery-name') 'ook de versie in de tweede gallery'
        foreach ($call in $script:Calls) {
            Assert-True (@($call | Where-Object { $_ -in '--exclude-from-latest', '--add', '--remove', '--end-of-life-date' }).Count -eq 0) 'excludeFromLatest en de einddatum blijven ongemoeid'
            Assert-Equal 1 @($call | Where-Object { $_ -eq '--set' }).Count 'een wijziging per aanroep'
        }

        Set-FakeAz -Handler {
            param($Arguments)
            if ((Get-OptionValue -Arguments $Arguments -Name '--gallery-name') -eq 'rise_exam_standby') { return New-Answer -ExitCode 1 -Error 'ERROR: (Conflict) tijdelijk niet bereikbaar' }
            $null
        }
        $partial = Set-ImageVersionTestResult -Config $galleryConfig -Versions $versions -Result 'failed'
        Assert-Equal 1 $partial.Recorded 'een versie kreeg de tag'
        Assert-Equal 1 @($partial.Failures).Count 'een mislukking'
        Assert-True (@($partial.Failures)[0] -match 'rise-tests=failed' -and @($partial.Failures)[0] -match 'rise_exam_standby') 'met de tag en de gallery'
        Assert-Equal 'tags.rise-tests=failed' (Get-OptionValue -Arguments @($script:Calls[0]) -Name '--set') 'de waarde failed'
        Set-FakeAz -Handler { param($Arguments) $null }
        [void] (Set-ImageVersionTestResult -Config $galleryConfig -Versions @($versions[0]) -Result 'audit')
        Assert-Equal 'tags.rise-tests=audit' (Get-OptionValue -Arguments @($script:Calls[0]) -Name '--set') 'de waarde audit'
        Assert-Throws -Action { Set-ImageVersionTestResult -Config $galleryConfig -Versions $versions -Result 'Passed' } -Pattern 'passed, failed of audit' -Message 'alleen passed, failed of audit, ook niet met een hoofdletter'
        Assert-Throws -Action { Set-ImageVersionTestResult -Config $galleryConfig -Versions $versions -Result 'ok; --exclude-from-latest false' } -Pattern 'passed, failed of audit' -Message 'geen vrije tekst'
    }

    Invoke-ImageTest -Name 'Testresultaat: een uitvoer van de workflow heeft een vaste, veilige vorm' -Action {
        $file = Join-Path $work 'uitvoer.txt'
        $env:GITHUB_OUTPUT = $file
        Set-WorkflowOutput -Name 'image_version' -Value '2026.12.16'
        Assert-Equal 'image_version=2026.12.16' (@(Get-Content -LiteralPath $file) -join '|') 'naam en waarde'
        foreach ($value in "2026.12.16`nmatrix=x", "2026.12.16`n", 'twee woorden', '', ('9' * 65), '2026.12.16;x') {
            Assert-Throws -Action { Set-WorkflowOutput -Name 'image_version' -Value $value } -Pattern 'naam in kleine letters|Cannot bind' -Message "de waarde '$($value -replace "`n", '\n')' wordt geweigerd"
        }
        foreach ($name in 'Image_Version', 'image version', 'image_version=x', '1versie', '') {
            Assert-Throws -Action { Set-WorkflowOutput -Name $name -Value '1' } -Pattern 'naam in kleine letters|Cannot bind|empty' -Message "de naam '$name' wordt geweigerd"
        }
        Assert-Equal 1 @(Get-Content -LiteralPath $file).Count 'na de geweigerde waarden staat er nog een regel'
        Remove-Item -Path Env:\GITHUB_OUTPUT
        Set-WorkflowOutput -Name 'image_version' -Value '2026.12.17'
        Assert-Equal 1 @(Get-Content -LiteralPath $file).Count 'zonder GITHUB_OUTPUT (lokaal) wordt er niets geschreven'
    }

    Invoke-ImageTest -Name 'Levenscyclus: het rapport telt de versies per gallery, noemt de nieuwste geslaagde versie en de versies voorbij hun einddatum, en leest alleen' -Action {
        $primary = '[{"name":"2026.11.1","eol":"2026-12-01T00:00:00+00:00","tags":{"rise-tests":"passed"}},{"name":"2026.12.1","eol":"2027-01-15T00:00:00+00:00","tags":{"rise-tests":"passed","rise-source-version":"26200.1.1"}},{"name":"2026.12.2","eol":null,"tags":null},{"name":"2026.12.3","eol":"2027-01-20T00:00:00+00:00","tags":{"rise-tests":"failed"}},{"name":"2026.12.4","eol":"2027-01-21T00:00:00+00:00","tags":{"rise-tests":"audit"}},{"name":"geen-versie","eol":null,"tags":null}]'
        Set-FakeAz -Handler {
            param($Arguments)
            if ((Get-OptionValue -Arguments $Arguments -Name '--gallery-name') -eq 'rise_exam_primary') { return New-Answer -Json $primary }
            New-Answer -Json '[]'
        }
        $text = @(Get-ImageVersionLifecycleLine -Config $galleryConfig -Now $now) -join "`n"
        Assert-True ($text -match 'Gallery rise_exam_primary: 5 versies; geslaagd \(rise-tests=passed\): 2, niet geslaagd: 1, audit: 1, zonder testresultaat: 1\.') 'de aantallen per gallery'
        Assert-True ($text -match 'Nieuwste geslaagde versie: 2026\.12\.1 \(einddatum 2027-01-15\)\.') 'de nieuwste geslaagde versie met zijn einddatum'
        Assert-True ($text -match 'Voorbij hun einddatum in gallery rise_exam_primary \(1; niet verwijderd: de galleries hebben een slot tegen verwijderen, bewust\): 2026\.11\.1 \(einddatum 2026-12-01\)\.') 'de versies voorbij hun einddatum, zonder verwijdering'
        Assert-True ($text -match 'Gallery rise_exam_standby: 0 versies; .* Er is geen geslaagde versie\.') 'een lege gallery'
        Assert-True ($text -match 'Geen versie in gallery rise_exam_standby is voorbij zijn einddatum\.') 'zonder versies voorbij hun einddatum'
        Assert-True ($text -notmatch 'WAARSCHUWING') 'de nieuwste geslaagde versie is nog geldig: geen waarschuwing'
        Assert-True (-not (Test-TextContainsGuid -Text $text)) 'geen ID''s'
        Assert-Equal 2 $script:Calls.Count 'een aanroep per gallery'
        foreach ($call in $script:Calls) {
            $call = @($call)
            Assert-True ($call[0] -ceq 'sig' -and $call[1] -ceq 'image-version' -and $call[2] -ceq 'list') 'alleen sig image-version list: het rapport leest en verwijdert nooit'
        }
    }

    Invoke-ImageTest -Name 'Levenscyclus: een geslaagde versie die zelf verlopen is geeft een waarschuwing, veel verlopen versies worden afgekapt, en een gallery die niet te lezen is geeft een regel en geen fout' -Action {
        $old = '[{"name":"2026.10.1","eol":"2026-11-15T00:00:00+00:00","tags":{"rise-tests":"passed"}}]'
        Set-FakeAz -Handler {
            param($Arguments)
            if ((Get-OptionValue -Arguments $Arguments -Name '--gallery-name') -eq 'rise_exam_primary') { return New-Answer -Json $old }
            New-Answer -ExitCode 1 -Error 'ERROR: (AuthorizationFailed) geen recht'
        }
        $text = @(Get-ImageVersionLifecycleLine -Config $galleryConfig -Now $now) -join "`n"
        Assert-True ($text -match 'WAARSCHUWING gallery rise_exam_primary: de nieuwste geslaagde versie 2026\.10\.1 is zelf voorbij zijn einddatum; bouw een nieuwe versie\.') 'de waarschuwing'
        Assert-True ($text -match 'Gallery rise_exam_standby: de versies zijn niet gelezen') 'een gallery die niet te lezen is geeft een regel'

        $many = @(1..20 | ForEach-Object { '{"name":"2026.1.' + $_ + '","eol":"2026-02-01T00:00:00+00:00","tags":null}' }) -join ','
        Set-FakeAz -Handler { param($Arguments) New-Answer -Json ('[' + $many + ']') }
        $text = @(Get-ImageVersionLifecycleLine -Config ([pscustomobject]@{ imageDefinition = 'rise-win11-exam'; galleries = @($galleryConfig.galleries[0]) }) -Now $now) -join "`n"
        Assert-True ($text -match 'Voorbij hun einddatum in gallery rise_exam_primary \(20;') 'twintig verlopen versies'
        Assert-True ($text -match ' en 5 meer\.') 'er worden er vijftien genoemd en vijf geteld'
        Assert-True ($text -notmatch '2026\.1\.20 ') 'de laatste staat er niet bij'
        Assert-True ($text -match 'Er is geen geslaagde versie\.') 'zonder geslaagde versie'

        # Een lijst met alleen namen (het antwoord van een oudere vorm van de opdracht) wordt gelezen als versies zonder einddatum en zonder resultaat.
        Set-FakeAz -Handler { param($Arguments) New-Answer -Json '["2026.12.1","2026.11.4"]' }
        $text = @(Get-ImageVersionLifecycleLine -Config ([pscustomobject]@{ imageDefinition = 'rise-win11-exam'; galleries = @($galleryConfig.galleries[0]) }) -Now $now) -join "`n"
        Assert-True ($text -match '2 versies; geslaagd \(rise-tests=passed\): 0, niet geslaagd: 0, audit: 0, zonder testresultaat: 2\.') 'twee versies zonder resultaat'
    }

    Invoke-ImageTest -Name 'Onderhoud: de tag, de uitvoer en de einddatum veranderen niets aan excludeFromLatest: de pipeline zet de vlag nergens om' -Action {
        foreach ($file in 'ImageLifecycle.Lib.ps1', 'Maintenance.Lib.ps1', 'Get-MaintenancePlan.ps1', 'Egress.Lib.ps1') {
            $code = (Get-Content -LiteralPath (Join-Path $buildRoot $file) | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
            Assert-True ($code -notmatch '(?i)exclude-from-latest|excludeFromLatest') "$file raakt excludeFromLatest niet aan"
        }
        $invoke = (Get-Content -LiteralPath (Join-Path $buildRoot 'Invoke-ImageBuild.ps1') | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
        Assert-True ($invoke -notmatch '(?i)exclude-from-latest|excludeFromLatest') 'Invoke-ImageBuild.ps1 raakt excludeFromLatest niet aan'
        $vm = (Get-Content -LiteralPath (Join-Path $buildRoot 'VmBuild.Lib.ps1') | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
        Assert-True ($vm -match "-ExcludeFromLatest \`$true") 'elke nieuwe versie krijgt excludeFromLatest aan'
        Assert-True ($vm -notmatch '-ExcludeFromLatest \$false') 'en nergens uit'
    }

    Invoke-ImageTest -Name 'Onbewaakt onderhoud: de eigen rollen schrijven alleen in de vaste bouwgroep en de gallery, lezen verder alleen, en kunnen geen rechten of resource groups maken of verwijderen' -Action {
        $roles = @((Get-Content -LiteralPath (Join-Path (Get-ImageRoot) 'setup\maintenance-roles.json') -Raw | ConvertFrom-Json).roles)
        Assert-Equal 'buildResourceGroup,galleryResourceGroups,subscription' (@($roles.scope | Sort-Object) -join ',') 'een rol per scope'
        foreach ($role in $roles) {
            Assert-True ($role.description -cmatch '^RISE-OWNED: ') "$($role.name): de beschrijving begint met RISE-OWNED (anders laat de afbraak van de kern de groep staan)"
            foreach ($action in $role.actions) {
                Assert-True ($action -notmatch '\*' -or $action -match '/read$') "$($role.name): een jokerteken alleen bij lezen ($action)"
                Assert-True ($action -notmatch '^Microsoft\.(Authorization|ManagedIdentity)/' -or $action -match '/read$') "$($role.name): geen rechten of identiteiten wijzigen ($action)"
                Assert-True ($action -notmatch '^Microsoft\.Resources/subscriptions/resourceGroups/(write|delete|moveResources/action)$') "$($role.name): geen resource group maken, wijzigen of verwijderen ($action)"
            }
        }
        $subscriptionRole = @($roles | Where-Object { $_.scope -eq 'subscription' })[0]
        Assert-Equal 0 @($subscriptionRole.actions | Where-Object { $_ -notmatch '/read$' }).Count 'op het abonnement alleen lezen'
        $gallery = @($roles | Where-Object { $_.scope -eq 'galleryResourceGroups' })[0]
        Assert-Equal 0 @($gallery.actions | Where-Object { $_ -match '/delete$|share' }).Count 'in de gallery niets verwijderen en niets delen'
        . (Join-Path $buildRoot 'ImageBuild.Azure.ps1')
        $build = @($roles | Where-Object { $_.scope -eq 'buildResourceGroup' })[0]
        foreach ($type in $script:BuildGroupDeleteCommands.Keys) {
            Assert-True ($build.actions -ccontains "$type/delete") "de bouwrol mag verwijderen wat het legen verwijdert: $type"
        }
    }
}
finally {
    $env:AZURE_SUBSCRIPTION_ID = $previousSubscription
    if ($null -eq $previousSummary) { Remove-Item -Path Env:\GITHUB_STEP_SUMMARY -ErrorAction SilentlyContinue } else { $env:GITHUB_STEP_SUMMARY = $previousSummary }
    if ($null -eq $previousOutput) { Remove-Item -Path Env:\GITHUB_OUTPUT -ErrorAction SilentlyContinue } else { $env:GITHUB_OUTPUT = $previousOutput }
    Set-AzSafeRunner -Runner $null
    Remove-TestWorkspace -Path $work
}

Write-TestSummary
