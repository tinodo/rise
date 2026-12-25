Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Get-ImageRoot) 'build\PostBuild.Lib.ps1')

# De foutinjectie van mode test (postBuild.experiment, Experiment.Lib.ps1), kant van de pipeline: de namen en het kader, de instellingen en de twee eigen configuraties, de scripttekst, de resultaatregel van
# Run-AppIdExperiment.ps1 (gelezen uit de ECHTE uitvoer van het script, met nepbronnen), het uitvoeren met Run Command (een nepfunctie voor de aanroep zelf), het effect en de tekst van de uitkomst, het probleem dat de test nooit
# laat slagen, en de sectie met de verwachting naast de meting. Het script voor de VM staat in Test-BuildExperimentScript.vm.ps1; de stappen in de cyclus en de samenvatting in Test-BuildPostBuild.ps1 en Test-BuildTestMode.ps1.
# De gegevens zijn gemaakt: de tijden zijn verzonnen en wat een profielmap of een e-mailadres lijkt, wordt hier opgebouwd.

$mail = 'jan.jansen' + '@' + 'example.com'
$usersRoot = 'C:\' + 'Users\'
$experimentScript = Join-Path (Get-ImageRoot) 'build\runcommand\Run-AppIdExperiment.ps1'

# De ECHTE uitvoer van Run-AppIdExperiment.ps1 (hier in PowerShell 7 draaien de cmdlets hetzelfde als in Windows PowerShell 5.1), met een compacte nepbron voor sc.exe en de klok: de dienst start en stopt direct, tenzij Deny.
function Get-VmScriptOutput {
    param([string] $Name, [string] $State = 'STOPPED', [switch] $Deny, [string] $Text = '')

    $Record = @{ State = $State; Type = 'DEMAND_START'; Offset = 0; Deny = [bool] $Deny }
    $RiseExperimentName = $Name
    $RiseExperimentProviders = @{
        Now = { ([datetime] '2026-12-25T10:00:00Z').AddSeconds([int] $Record.Offset) }
        Sleep = { param($Seconds) $Record.Offset = [int] $Record.Offset + [int] $Seconds }
        Sc = {
            param($ScArguments)
            $verb = [string] $ScArguments[0]
            $code = 0
            $out = @()
            if ($verb -eq 'query') { $out = @('SERVICE_NAME: appidsvc', ('        STATE              : 1  ' + $Record.State)) }
            elseif ($verb -eq 'qc') { $out = @('SERVICE_NAME: appidsvc', ('        START_TYPE         : 3   ' + $Record.Type)) }
            elseif ($Record.Deny) { $code = 5; $out = @('[SC] OpenService FAILED 5:', '', 'Access is denied.') }
            elseif ($verb -eq 'start') { $Record.State = 'RUNNING'; $out = @('SERVICE_NAME: appidsvc', '        STATE              : 4  RUNNING') }
            elseif ($verb -eq 'config') { $Record.Type = 'DISABLED'; $out = @('[SC] ChangeServiceConfig SUCCESS') }
            elseif ($verb -eq 'stop') { $Record.State = 'STOPPED'; $out = @('SERVICE_NAME: appidsvc', '        STATE              : 1  STOPPED') }
            if ($Text) { $out = @($Text) }
            @{ Exit = $code; Lines = $out }
        }
    }
    return ((@(& $experimentScript) | ForEach-Object { [string] $_ }) -join "`n")
}

# Een nepvervanger voor Invoke-AzVmRunCommand: het antwoord komt uit $script:Answers (per aanroep het volgende; het laatste blijft gelden).
function Invoke-AzVmRunCommand {
    [CmdletBinding()]
    param([string] $ResourceGroup, [string] $VmName, [string] $ScriptText, [string] $WorkDirectory, [string] $Description = '', [int] $TimeoutSeconds = 0)
    $script:FakeCalls.Add([pscustomobject]@{ Text = $ScriptText; Description = $Description; Timeout = $TimeoutSeconds })
    $answer = $script:Answers[[math]::Min($script:FakeCalls.Count, $script:Answers.Count) - 1]
    if ($answer -is [scriptblock]) { return (& $answer) }
    return $answer
}

function New-Reply {
    param([string] $StdOut, [bool] $Success = $true, [bool] $Skipped = $false, [string] $Detail = '')
    return [pscustomobject]@{ Success = $Success; StdOut = $StdOut; StdErr = ''; Detail = $Detail; Reached = $Success; Skipped = $Skipped }
}

function Reset-Fake {
    param([object[]] $Answers)
    $script:FakeCalls = [System.Collections.Generic.List[object]]::new()
    $script:Answers = @($Answers)
    $script:Slept = [System.Collections.Generic.List[int]]::new()
    $script:Now = [datetime]::Parse('2026-12-25T10:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
}

function New-Session {
    return [pscustomobject]@{
        ResourceGroup = 'rg-test'; VmName = 'vm-risetest-1'; WorkDirectory = (Join-Path ([IO.Path]::GetTempPath()) 'rise-experiment-test')
        Sleep = { param($s) $script:Slept.Add([int] $s); $script:Now = $script:Now.AddSeconds($s) }
        Clock = { $script:Now = $script:Now.AddSeconds(2); $script:Now }
    }
}

# --- De namen, het kader en wat een run vraagt ---

Invoke-ImageTest -Name 'Namen en kader: twee namen, het kader zegt dat de test nooit als geslaagd telt, en een run vraagt alleen een injectie in mode test met een bekende naam' -Action {
    Assert-True ((Test-ExperimentName -Name 'appid-prestart') -and (Test-ExperimentName -Name 'appid-disabled')) 'de twee namen'
    foreach ($bad in '', 'APPID-PRESTART', 'appid', 'appid-prestart ', $null) {
        Assert-True (-not (Test-ExperimentName -Name $bad)) "geen naam: '$bad'"
    }
    Assert-Equal 'EXPERIMENT: foutinjectie appid-prestart; de test telt nooit als geslaagd' (Get-ExperimentBanner -Name 'appid-prestart') 'het kader'
    Assert-Equal 'EXPERIMENT: foutinjectie appid-disabled; de test telt nooit als geslaagd' (Get-ExperimentBanner -Name 'appid-disabled') 'ook voor de andere'
    $settings = [pscustomobject]@{ Experiment = 'appid-disabled' }
    Assert-Equal 'appid-disabled' (Get-ExperimentRequested -Settings $settings -Context ([pscustomobject]@{ Experiments = $true })) 'mode test met een naam'
    Assert-Equal '' (Get-ExperimentRequested -Settings $settings -Context ([pscustomobject]@{ Experiments = $false })) 'zonder experimenten (een bouw of een controle) nooit'
    Assert-Equal '' (Get-ExperimentRequested -Settings $settings -Context ([pscustomobject]@{})) 'een context zonder Experiments is geen mode test'
    Assert-Equal '' (Get-ExperimentRequested -Settings ([pscustomobject]@{ Experiment = '' }) -Context ([pscustomobject]@{ Experiments = $true })) 'zonder de sleutel niets'
    Assert-Equal '' (Get-ExperimentRequested -Settings ([pscustomobject]@{ Experiment = 'appid-iets' }) -Context ([pscustomobject]@{ Experiments = $true })) 'een onbekende naam telt niet (de preflight weigert hem al via het schema)'
    Assert-Equal '' (Get-ExperimentRequested -Settings ([pscustomobject]@{}) -Context ([pscustomobject]@{ Experiments = $true })) 'instellingen zonder het veld'
}

# --- De instellingen, het schema en de twee eigen configuraties ---

Invoke-ImageTest -Name 'Configuratie: postBuild.experiment staat alleen in de eigen configuraties rise-smoke-deny-<naam>.json (een per experiment in de tabel, gelijk aan rise-smoke-deny.json op wat de test van een bestaande versie leest), en het schema accepteert de namen van de tabel en weigert elke andere' -Action {
    $root = Get-RepositoryRoot
    $names = @($script:ExperimentDefinitions.Keys | Sort-Object)
    Assert-True ($names.Count -ge 2) 'de tabel heeft de experimenten'
    $withExperiment = @(Get-ChildItem -LiteralPath (Join-Path $root 'image\config') -Filter '*.json' -File | Where-Object {
            $json = Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json
            $null -ne (Get-OptionalProperty -InputObject (Get-OptionalProperty -InputObject $json -Name 'postBuild') -Name 'experiment' -Default $null)
        } | ForEach-Object { $_.Name } | Sort-Object)
    Assert-Equal (@($names | ForEach-Object { "rise-smoke-deny-$_.json" }) -join ',') ($withExperiment -join ',') 'alleen de eigen configuraties vragen een injectie (een per experiment in de tabel), nooit een gewone'
    # mode test bouwt niets: alleen wat de test van een bestaande versie leest, moet gelijk zijn aan rise-smoke-deny.json. De gegevens van een bouw mogen verschillen: de bouw-VM, Windows Update, de bewaartermijn en de
    # replica's (PR 104 zette de replica's van rise-smoke-deny.json op 3 en brak een toets die de hele bestanden vergeleek). Alles wat hier overblijft (de gallery's en regio's, de pakketten, de sites, de
    # applicatiecontrole, de toegankelijkheid, de instellingen van de teststap) moet gelijk blijven: anders meet het experiment iets anders dan de gewone run waarmee het vergeleken wordt.
    $comparable = {
        param($Config)
        $copy = $Config | ConvertTo-Json -Depth 20 | ConvertFrom-Json
        foreach ($section in 'buildVm', 'windowsUpdate', 'versioning') { $copy.PSObject.Properties.Remove($section) }
        foreach ($gallery in @($copy.galleries)) { foreach ($region in @($gallery.targetRegions)) { $region.PSObject.Properties.Remove('replicaCount') } }
        if ($null -ne $copy.postBuild) { $copy.postBuild.PSObject.Properties.Remove('experiment') }
        $copy | ConvertTo-Json -Depth 20
    }
    $base = Get-Content -LiteralPath (Join-Path $root 'image\config\rise-smoke-deny.json') -Raw | ConvertFrom-Json
    foreach ($name in $names) {
        $file = "rise-smoke-deny-$name.json"
        $copy = Get-Content -LiteralPath (Join-Path $root "image\config\$file") -Raw | ConvertFrom-Json
        Assert-Equal $name $copy.postBuild.experiment "$file vraagt $name"
        Assert-Equal (& $comparable $base) (& $comparable $copy) "verder is $file gelijk aan rise-smoke-deny.json op wat mode test leest"
        $settings = Get-PostBuildSettings -Config (Read-ImageConfig -Path "image/config/$file" -CheckPacks)
        Assert-Equal $name $settings.Experiment "de instellingen: $name"
        Assert-True ($settings.Enabled -and $settings.SafetyNetMinutes -eq 12) 'met de tests aan en het veiligheidsnet van 12 minuten, net als rise-smoke-deny.json'
    }
    foreach ($plain in 'rise-smoke-deny.json', 'rise-smoke-test.json', 'rise-smoke.json') {
        Assert-Equal '' (Get-PostBuildSettings -Config (Read-ImageConfig -Path "image/config/$plain" -CheckPacks)).Experiment "een gewone configuratie ($plain) vraagt niets"
    }
    Assert-Equal '' (Get-PostBuildSettings -Config ([pscustomobject]@{ galleries = @([pscustomobject]@{ name = 'g1' }) })).Experiment 'zonder sectie postBuild niets'
    # Het schema: de namen van de tabel mogen, alles anders niet; de enum van het schema en de tabel horen bij elkaar.
    $schema = Get-Content -LiteralPath (Join-Path $root 'image\schemas\image-config.schema.json') -Raw | ConvertFrom-Json
    $enum = @($schema.properties.postBuild.properties.experiment.enum | Sort-Object)
    Assert-Equal ($names -join ',') ($enum -join ',') 'de enum postBuild.experiment van het schema is gelijk aan de namen in de tabel van Experiment.Lib.ps1'
    $schemaBase = Read-ImageConfig -Path 'image/config/rise-smoke-deny.json'
    foreach ($valid in $names) {
        $document = $schemaBase | ConvertTo-Json -Depth 20 | ConvertFrom-Json
        $document.postBuild | Add-Member -NotePropertyName experiment -NotePropertyValue $valid -Force
        Assert-ImageConfig -ConfigText ($document | ConvertTo-Json -Depth 10) -CheckPacks
    }
    foreach ($invalid in 'appid-iets', 'APPID-PRESTART', '', 'true', 1) {
        $document = $schemaBase | ConvertTo-Json -Depth 20 | ConvertFrom-Json
        $document.postBuild | Add-Member -NotePropertyName experiment -NotePropertyValue $invalid -Force
        Assert-Throws { Assert-ImageConfig -ConfigText ($document | ConvertTo-Json -Depth 10) -CheckPacks } 'schema' "het schema weigert experiment '$invalid'"
    }
}

# --- De scripttekst ---

Invoke-ImageTest -Name 'Scripttekst: het voorvoegsel met de naam, dan het script zonder de commentaarregels (op de eerste na); de tekst draait hetzelfde als het bestand en blijft ruim onder de grens van Run Command' -Action {
    $raw = Get-Content -LiteralPath $experimentScript -Raw
    foreach ($name in 'appid-prestart', 'appid-disabled') {
        $text = Get-ExperimentScriptText -Name $name
        Assert-True ($text.StartsWith("`$RiseExperimentName = '$name'`n# Run-AppIdExperiment.ps1 - ")) "$name : het voorvoegsel, dan het kenmerk van het script (de eerste regel met commentaar)"
        Assert-True (-not $text.Contains("`r")) "$name : LF als regeleinde"
        Assert-True ($text.Length -lt ($raw.Length - 2000)) "$name : zonder de commentaarregels ($($text.Length) van $($raw.Length) tekens)"
        Assert-True ($text.Length -lt 12000) "$name : ruim onder de ongeveer 40 KB van een Run Command"
        Assert-Equal 1 @($text -split "`n" | Where-Object { $_.TrimStart().StartsWith('#') }).Count "$name : alleen de eerste commentaarregel blijft"
        $errors = $null
        $tokens = $null
        [void] [System.Management.Automation.Language.Parser]::ParseInput($text, [ref] $tokens, [ref] $errors)
        Assert-Equal 0 @($errors).Count "$name : de tekst parst ($(@($errors | ForEach-Object { $_.Message }) -join '; '))"
    }
    # De tekst zonder commentaar doet hetzelfde als het bestand (de pipeline bewaart hem ook als bestand: een exit in een scriptblok zou de hele test beeindigen).
    $Record = @{ State = 'RUNNING'; Type = 'DEMAND_START'; Offset = 0 }
    $RiseExperimentProviders = @{
        Now = { ([datetime] '2026-12-25T10:00:00Z').AddSeconds([int] $Record.Offset) }
        Sleep = { param($Seconds) $Record.Offset = [int] $Record.Offset + [int] $Seconds }
        Sc = {
            param($ScArguments)
            $verb = [string] $ScArguments[0]
            if ($verb -eq 'query') { return @{ Exit = 0; Lines = @(('        STATE              : 1  ' + $Record.State)) } }
            if ($verb -eq 'qc') { return @{ Exit = 0; Lines = @(('        START_TYPE         : 3   ' + $Record.Type)) } }
            if ($verb -eq 'config') { $Record.Type = 'DISABLED' }
            if ($verb -eq 'stop') { $Record.State = 'STOPPED' }
            @{ Exit = 0; Lines = @('[SC] ok') }
        }
    }
    $folder = New-TestWorkspace
    try {
        $file = Join-Path $folder 'experiment-text.ps1'
        [IO.File]::WriteAllText($file, (Get-ExperimentScriptText -Name 'appid-disabled'), [Text.UTF8Encoding]::new($false))
        $viaText = @(& $file) -join "`n"
    }
    finally {
        Remove-TestWorkspace -Path $folder
    }
    Assert-True ($viaText.Contains('RISE-EXPERIMENT {"ok":true,"name":"appid-disabled","configExit":0,"stopExit":0,"stopped":true,"seconds":0,"before":"RUNNING","state":"STOPPED","startType":"DISABLED"}')) "de scripttekst draait en geeft de resultaatregel`n$viaText"
}

# --- De uitvoer van het script ---

Invoke-ImageTest -Name 'Uitvoer: de resultaatregel van het ECHTE script volgt wat de pipeline eist (beide experimenten), de regels zijn ingekort en gemaskeerd, en een ontbrekende, afgekapte of andere resultaatregel is niet geldig' -Action {
    $prestart = ConvertFrom-ExperimentOutput -Text (Get-VmScriptOutput -Name 'appid-prestart') -Name 'appid-prestart'
    Assert-True ($prestart.Valid -and -not $prestart.Truncated -and $prestart.Data.startExit -eq 0 -and $prestart.Data.reached -eq $true -and $prestart.Data.before -eq 'STOPPED' -and $prestart.Data.state -eq 'RUNNING') 'appid-prestart: geldig, begin aanwezig, de velden'
    Assert-True (@($prestart.Lines).Count -ge 5 -and $prestart.Lines[0].StartsWith('TIJD begin=') -and @($prestart.Lines | Where-Object { $_ -like 'SC start exit=0 *' }).Count -eq 1) 'de regels van het script (zonder begin- en resultaatregel)'
    $disabled = ConvertFrom-ExperimentOutput -Text (Get-VmScriptOutput -Name 'appid-disabled' -State 'RUNNING') -Name 'appid-disabled'
    Assert-True ($disabled.Valid -and $disabled.Data.configExit -eq 0 -and $disabled.Data.stopExit -eq 0 -and $disabled.Data.stopped -eq $true -and $disabled.Data.startType -eq 'DISABLED' -and $disabled.Data.state -eq 'STOPPED') 'appid-disabled: geldig, de velden'
    $denied = ConvertFrom-ExperimentOutput -Text (Get-VmScriptOutput -Name 'appid-disabled' -State 'RUNNING' -Deny) -Name 'appid-disabled'
    Assert-True ($denied.Valid -and $denied.Data.configExit -eq 5 -and $denied.Data.stopped -eq $false -and $denied.Data.startType -eq 'DEMAND_START') 'toegang geweigerd is ook een geldige uitkomst (de pipeline beoordeelt hem apart)'
    Assert-True (-not (ConvertFrom-ExperimentOutput -Text (Get-VmScriptOutput -Name 'appid-prestart') -Name 'appid-disabled').Valid) 'de uitvoer van het ene experiment is niet geldig voor het andere'

    $secret = ConvertFrom-ExperimentOutput -Text (Get-VmScriptOutput -Name 'appid-prestart' -Text (('FOUT ' + $usersRoot + 'jan.jansen\x ' + $mail), ('y' * 600) -join "`n")) -Name 'appid-prestart'
    $secretLine = @($secret.Lines | Where-Object { $_ -like 'SC start*' })[0]
    Assert-True ($secret.Valid -and -not $secretLine.Contains($mail) -and -not $secretLine.Contains('jan.jansen')) "wat een profielmap of een e-mailadres lijkt is gemaskeerd ($secretLine)"
    Assert-True (@($secret.Lines | Where-Object { $_.Length -gt 300 }).Count -eq 0) 'en elke regel is hoogstens 300 tekens'

    $good = Get-VmScriptOutput -Name 'appid-prestart'
    $cut = ConvertFrom-ExperimentOutput -Text $good.Substring(0, $good.Length - 30) -Name 'appid-prestart'
    Assert-True (-not $cut.Valid -and $null -eq $cut.Data) 'een afgekapte resultaatregel is niet geldig'
    Assert-True (-not (ConvertFrom-ExperimentOutput -Text '' -Name 'appid-prestart').Valid) 'leeg'
    $noBegin = ConvertFrom-ExperimentOutput -Text (($good -split "`n" | Where-Object { $_ -notlike 'EXPERIMENT begin*' }) -join "`n") -Name 'appid-prestart'
    Assert-True ($noBegin.Valid -and $noBegin.Truncated) 'zonder de beginregel: geldig, maar afgekapt (Run Command houdt het einde over)'
    $line = ($good -split "`n" | Where-Object { $_ -like 'RISE-EXPERIMENT *' })[0]
    foreach ($broken in @(
            ($line -replace '"ok":true', '"ok":"ja"'),
            ($line -replace '"ok":true', '"ok":false'),
            ($line -replace '"name":"appid-prestart"', '"name":"appid-disabled"'),
            ($line -replace '"startExit":0', '"startExit":null'),
            ($line -replace '"startExit":0', '"startExit":-5'),
            ($line -replace ',"reached":true', ''),
            ($line -replace '"reached":true', '"reached":"true"'),
            ($line -replace '"seconds":[0-9]+', '"seconds":-1'),
            ($line -replace '"before":"STOPPED"', '"before":"stopped soon"'),
            ($line -replace '"before":"STOPPED"', '"before":5'),
            ($line -replace '"state":"RUNNING"', '"state":""'),
            ($line -replace '"state":"RUNNING"', '"state":"RUNNING; rm"'))) {
        Assert-True (-not (ConvertFrom-ExperimentOutput -Text ("EXPERIMENT begin appid-prestart`n" + $broken) -Name 'appid-prestart').Valid) "een resultaatregel die de velden niet volgt is niet geldig: $broken"
    }
    $disabledLine = (Get-VmScriptOutput -Name 'appid-disabled' -State 'RUNNING' -Deny:$false) -split "`n" | Where-Object { $_ -like 'RISE-EXPERIMENT *' } | Select-Object -First 1
    foreach ($broken in @(($disabledLine -replace ',"stopped":true', ''), ($disabledLine -replace '"startType":"DISABLED"', '"startType":3'), ($disabledLine -replace '"configExit":0', '"configExit":null'))) {
        Assert-True (-not (ConvertFrom-ExperimentOutput -Text ("EXPERIMENT begin appid-disabled`n" + $broken) -Name 'appid-disabled').Valid) "appid-disabled: een resultaatregel die de velden niet volgt is niet geldig: $broken"
    }
    Assert-True (-not (Test-ExperimentData -Data $null -Name 'appid-prestart') -and -not (Test-ExperimentData -Data ([pscustomobject]@{ ok = $true; name = 'appid-iets' }) -Name 'appid-iets')) 'zonder gegevens of met een onbekende naam is niets geldig'
}

# --- Het uitvoeren met Run Command ---

Invoke-ImageTest -Name 'Uitvoeren: een Run Command met het voorvoegsel, een time-out van 180 seconden en twee pogingen; het slaagt, herhaalt na een fout, geeft een duidelijke reden als het mislukt, slaat over als de bewaker opgaf en gooit nooit' -Action {
    $good = New-Reply -StdOut (Get-VmScriptOutput -Name 'appid-prestart')
    Reset-Fake -Answers @($good)
    $run = Invoke-AppIdExperiment -Session (New-Session) -Name 'appid-prestart'
    Assert-True ($run.Ok -and -not $run.Skipped -and $run.Detail -eq '' -and $run.Attempted -and $run.Name -eq 'appid-prestart') 'de eerste poging slaagt'
    Assert-Equal 1 $script:FakeCalls.Count 'een Run Command'
    Assert-Equal 'foutinjectie uitvoeren (appid-prestart)' $script:FakeCalls[0].Description 'met een eigen naam in het log van de bewaker'
    Assert-Equal 180 $script:FakeCalls[0].Timeout 'een time-out van 180 seconden'
    Assert-True ($script:FakeCalls[0].Text.StartsWith("`$RiseExperimentName = 'appid-prestart'`n")) 'de scripttekst begint met het voorvoegsel'
    Assert-True ($run.Data.startExit -eq 0 -and $run.Data.state -eq 'RUNNING' -and @($run.Lines).Count -ge 5 -and $run.StartedUtc -is [datetime] -and $run.FinishedUtc -gt $run.StartedUtc -and $run.Seconds -ge 1) 'de gegevens, de regels en de tijden van de runner (klok van de pipeline)'
    Assert-Equal 0 $script:Slept.Count 'zonder te wachten'

    # Een fout bij de eerste poging: 10 seconden wachten en een tweede poging.
    Reset-Fake -Answers @((New-Reply -StdOut '' -Success $false -Detail 'de VM-agent antwoordt niet'), $good)
    $again = Invoke-AppIdExperiment -Session (New-Session) -Name 'appid-prestart'
    Assert-True ($again.Ok -and $script:FakeCalls.Count -eq 2 -and ($script:Slept -join ',') -eq '10') 'na een fout: 10 seconden wachten en een tweede poging'
    # Beide mislukken.
    Reset-Fake -Answers @((New-Reply -StdOut '' -Success $false -Detail 'de VM-agent antwoordt niet'))
    $failed = Invoke-AppIdExperiment -Session (New-Session) -Name 'appid-disabled'
    Assert-True (-not $failed.Ok -and -not $failed.Skipped -and $failed.Detail -eq 'de Run Command mislukte: de VM-agent antwoordt niet' -and $script:FakeCalls.Count -eq 2) 'twee pogingen mislukt: niet gelukt, met de reden'
    # De bewaker gaf op: niets aangeroepen na de eerste melding.
    Reset-Fake -Answers @((New-Reply -StdOut '' -Success $false -Skipped $true -Detail 'agent onbereikbaar sinds 2026-12-25T09:50:00Z'))
    $skipped = Invoke-AppIdExperiment -Session (New-Session) -Name 'appid-prestart'
    Assert-True ($skipped.Skipped -and -not $skipped.Ok -and $script:FakeCalls.Count -eq 1 -and $script:Slept.Count -eq 0 -and $skipped.Detail -match 'agent onbereikbaar') 'de bewaker gaf op: overgeslagen, geen tweede poging'
    # Uitvoer zonder geldige resultaatregel: de tekst zelf wordt niet getoond.
    Reset-Fake -Answers @((New-Reply -StdOut ("EXPERIMENT begin appid-prestart`ngeheim " + $mail + "`nRISE-EXPERIMENT {kapot")))
    $invalid = Invoke-AppIdExperiment -Session (New-Session) -Name 'appid-prestart'
    Assert-True (-not $invalid.Ok -and $invalid.Detail -match 'geen geldige resultaatregel RISE-EXPERIMENT voor appid-prestart' -and $invalid.Detail -match 'de tekst zelf wordt niet getoond' -and -not $invalid.Detail.Contains($mail)) "ongeldige uitvoer: de omvang, niet de tekst`n$($invalid.Detail)"
    $large = New-Reply -StdOut (('x' * 4090))
    Reset-Fake -Answers @($large)
    $cut = Invoke-AppIdExperiment -Session (New-Session) -Name 'appid-prestart'
    Assert-True ($cut.Detail -match 'hoogstens 4096 tekens') 'een afgekapte uitvoer wordt als zodanig herkend'
    # Een uitzondering in de aanroep breekt de pipeline niet af.
    Reset-Fake -Answers @({ throw 'az brak af' })
    $thrown = Invoke-AppIdExperiment -Session (New-Session) -Name 'appid-prestart'
    Assert-True (-not $thrown.Ok -and $thrown.Detail -match 'het uitvoeren brak af: az brak af') 'een uitzondering wordt een melding'
}

# --- Het effect, de uitkomst, de waarschuwing en het probleem ---

function New-Outcome {
    param([string] $Name, [string] $Text)
    Reset-Fake -Answers @((New-Reply -StdOut $Text))
    return (Invoke-AppIdExperiment -Session (New-Session) -Name $Name)
}

Invoke-ImageTest -Name 'Effect: appid-prestart is toegepast, had geen effect (de dienst draaide al) of mislukte; appid-disabled is toegepast, deels (het starttype is veranderd, de dienst draait nog) of mislukt; de tekst noemt de afsluitcodes en de toestanden' -Action {
    $applied = New-Outcome -Name 'appid-prestart' -Text (Get-VmScriptOutput -Name 'appid-prestart')
    Assert-Equal 'applied' (Get-ExperimentEffect -Experiment $applied) 'prestart: toegepast'
    Assert-Equal 'uitgevoerd: sc start appidsvc gaf afsluitcode 0; de dienst was voor het starten STOPPED en was na 0 s RUNNING' (Get-ExperimentOutcomeText -Experiment $applied) 'de tekst'
    Assert-Equal 0 @(Get-ExperimentWarning -Experiment $applied).Count 'zonder waarschuwing'
    $already = New-Outcome -Name 'appid-prestart' -Text (Get-VmScriptOutput -Name 'appid-prestart' -State 'RUNNING')
    Assert-Equal 'already' (Get-ExperimentEffect -Experiment $already) 'prestart: de dienst draaide al'
    Assert-True ((Get-ExperimentOutcomeText -Experiment $already).StartsWith('GEEN EFFECT: de dienst draaide al voor het starten (toestand RUNNING; sc start gaf afsluitcode 0)')) 'GEEN EFFECT met de toestand'
    Assert-Equal 1 @(Get-ExperimentWarning -Experiment $already).Count 'en een waarschuwing dat de rest NIET de beoogde toestand meet'
    Assert-True ((@(Get-ExperimentWarning -Experiment $already)[0]) -match 'NIET de beoogde toestand van een trage VM') 'met die zin'
    $json = '{"ok":true,"name":"appid-prestart","startExit":5,"reached":false,"seconds":60,"before":"STOPPED","state":"STOPPED"}'
    $failed = New-Outcome -Name 'appid-prestart' -Text ("EXPERIMENT begin appid-prestart`nRISE-EXPERIMENT $json")
    Assert-Equal 'failed' (Get-ExperimentEffect -Experiment $failed) 'prestart: niet RUNNING geworden'
    Assert-Equal 'MISLUKT: na 60 s was de dienst STOPPED (voor het starten STOPPED; sc start gaf afsluitcode 5)' (Get-ExperimentOutcomeText -Experiment $failed) 'MISLUKT met de afsluitcode'

    $off = New-Outcome -Name 'appid-disabled' -Text (Get-VmScriptOutput -Name 'appid-disabled' -State 'RUNNING')
    Assert-Equal 'applied' (Get-ExperimentEffect -Experiment $off) 'disabled: toegepast'
    Assert-Equal 'uitgevoerd: sc config gaf afsluitcode 0 en sc stop afsluitcode 0; het starttype is DISABLED en de dienst is na 0 s STOPPED' (Get-ExperimentOutcomeText -Experiment $off) 'de tekst'
    $partialJson = '{"ok":true,"name":"appid-disabled","configExit":0,"stopExit":5,"stopped":false,"seconds":30,"before":"RUNNING","state":"RUNNING","startType":"DISABLED"}'
    $partial = New-Outcome -Name 'appid-disabled' -Text ("EXPERIMENT begin appid-disabled`nRISE-EXPERIMENT $partialJson")
    Assert-Equal 'partial' (Get-ExperimentEffect -Experiment $partial) 'disabled: alleen het starttype'
    Assert-True ((Get-ExperimentOutcomeText -Experiment $partial).StartsWith('DEELS: het starttype is DISABLED (sc config gaf afsluitcode 0), maar de dienst is na 30 s nog RUNNING (sc stop gaf afsluitcode 5); na een herstart start hij niet')) 'DEELS met de toestanden'
    Assert-Equal 1 @(Get-ExperimentWarning -Experiment $partial).Count 'met een waarschuwing'
    $deniedJson = '{"ok":true,"name":"appid-disabled","configExit":5,"stopExit":5,"stopped":false,"seconds":30,"before":"RUNNING","state":"RUNNING","startType":"DEMAND_START"}'
    $denied = New-Outcome -Name 'appid-disabled' -Text ("EXPERIMENT begin appid-disabled`nRISE-EXPERIMENT $deniedJson")
    Assert-Equal 'failed' (Get-ExperimentEffect -Experiment $denied) 'disabled: niets veranderd'
    Assert-True ((Get-ExperimentOutcomeText -Experiment $denied).StartsWith('MISLUKT: het starttype is DEMAND_START (sc config gaf afsluitcode 5) en de dienst is RUNNING (sc stop gaf afsluitcode 5)')) 'MISLUKT met de afsluitcodes'

    Reset-Fake -Answers @((New-Reply -StdOut '' -Success $false -Detail 'weg'))
    $broken = Invoke-AppIdExperiment -Session (New-Session) -Name 'appid-prestart'
    Assert-Equal 'unknown' (Get-ExperimentEffect -Experiment $broken) 'een Run Command die mislukte: onbekend'
    Assert-True ((Get-ExperimentOutcomeText -Experiment $broken).StartsWith('niet gelukt: de Run Command mislukte: weg')) 'de tekst zegt niet gelukt'
    Assert-Equal 'unknown' (Get-ExperimentEffect -Experiment $null) 'zonder resultaat: onbekend'
    Assert-Equal 'niet uitgevoerd: de VM bereikte de stap niet' (Get-ExperimentOutcomeText -Experiment $null) 'zonder resultaat: de VM bereikte de stap niet'
    Assert-Equal 1 @(Get-ExperimentWarning -Experiment $broken).Count 'een mislukte Run Command geeft een waarschuwing'
    Assert-Equal 0 @(Get-ExperimentWarning -Experiment $null).Count 'zonder resultaat geen waarschuwing (het probleem en de fout van de VM staan er al)'

    # Het probleem: de test telt nooit mee, ook als de injectie slaagde of de VM de stap niet bereikte.
    foreach ($item in @($applied, $already, $failed, $off, $broken, $null)) {
        $name = $(if ($null -ne $item) { $item.Name } else { 'appid-disabled' })
        $problem = Get-ExperimentProblem -Name $name -Experiment $item
        Assert-True ($problem.StartsWith("postBuild.experiment staat aan ($name), dus de test telt niet mee: EXPERIMENT: foutinjectie $name; de test telt nooit als geslaagd. Uitkomst van de injectie: ") -and $problem -notmatch '\|') "het probleem noemt de naam, het kader en de uitkomst ($name)"
    }
}

# --- De verwachting naast de meting, en de sectie ---

function New-TimelinePart {
    param([string[]] $Lines)
    return [pscustomobject]@{ Part = 'timeline'; Ok = $true; Lines = @($Lines) }
}

# Een momentopname van een snelle VM (het beleid is in de eerste start toegepast: twee 8001 tijdens apply-profile) en van een trage (geen 8001 tijdens apply-profile).
$fastTimeline = @(
    'TIJD nu=2026-12-25T14:26:11Z'
    'OPSTART tijd=2026-12-25T14:23:50Z'
    'EERSTESTART result=success poging=1 begon=2026-12-25T14:17:25Z klaar=2026-12-25T14:21:26Z opstart=2026-12-25T14:16:00Z herstart=True apply=2026-12-25T14:21:22Z vorige=2026-12-25T14:20:50Z'
    'POLICY log=EXE and DLL id=8001 aantal=5 tijden=2026-12-25T09:35:08Z,2026-12-25T14:18:29Z,2026-12-25T14:20:59Z,2026-12-25T14:21:03Z,2026-12-25T14:25:54Z'
    'POLICY log=MSI and Script id=8001 geen')
$slowTimeline = @(
    'TIJD nu=2026-12-25T10:20:00Z'
    'OPSTART tijd=2026-12-25T10:05:30Z'
    'EERSTESTART result=success poging=1 begon=2026-12-25T10:00:05Z klaar=2026-12-25T10:03:40Z opstart=2026-12-25T09:59:00Z herstart=True apply=2026-12-25T10:03:20Z vorige=2026-12-25T10:02:50Z'
    'POLICY log=EXE and DLL id=8001 aantal=3 tijden=2026-12-25T09:35:08Z,2026-12-25T10:00:11Z,2026-12-25T10:07:34Z'
    'POLICY log=MSI and Script id=8001 geen')

function New-CanaryObject {
    param([string] $Kind)
    if ($Kind -eq 'blocked') { return [pscustomobject]@{ Ok = $true; Attempts = 1; Enforced = $true; BlockedAt = 44; BlockedApply = 300; First = 44; Last = 44; Minutes = 12; Seconds = 720; Stop = 'blocked'; Samples = @() } }
    return [pscustomobject]@{ Ok = $true; Attempts = 29; Enforced = $false; BlockedAt = -1; BlockedApply = -1; First = 42; Last = 762; Minutes = 12; Seconds = 720; Stop = ''; Samples = @() }
}

function New-ExperimentResult {
    param([string] $Name, [object] $Experiment, [string[]] $TimelineLines = $slowTimeline, [string] $Canary = 'never', [object] $Probe = $null, [bool] $WithEarly = $true)
    $early = $null
    if ($WithEarly) {
        $early = [pscustomobject]@{ Attempted = $true; When = 'direct na de herstart'; Detail = ''; Timeline = (New-TimelinePart -Lines $TimelineLines); SnapshotUtc = $null; Canary = (New-CanaryObject -Kind $Canary); Ladder = $null }
    }
    return [pscustomobject]@{
        Index = 1; Gallery = 'galerij1'; Region = 'westeurope'; Stage = 'klaar'
        Steps = @([pscustomobject]@{ Name = 'vm-maken'; Seconds = 138 }, [pscustomobject]@{ Name = 'vm-agent'; Seconds = 95 })
        Early = $early; Layers = $null; FirstCommand = $null; StartEvidence = $null
        ExperimentName = $Name; Experiment = $Experiment; Probe = $Probe
    }
}

Invoke-ImageTest -Name 'Verwachting naast meting: appid-prestart verwacht een kanarie die nooit blokkeert en GEEN 8001 tijdens apply-profile; een overeenkomst bewijst niets over een echte trage VM, een afwijking staat er als zodanig en wat niet gemeten is als NIET vast te stellen' -Action {
    $applied = New-Outcome -Name 'appid-prestart' -Text (Get-VmScriptOutput -Name 'appid-prestart')
    $expected = 'Verwacht bij een bevestiging van de hypothese: de kanarie blokkeert nooit en er is GEEN 8001 tijdens apply-profile.'
    $match = @(Get-ExperimentComparison -Result (New-ExperimentResult -Name 'appid-prestart' -Experiment $applied -TimelineLines $slowTimeline -Canary 'never'))
    Assert-Equal $expected $match[0] 'de verwachting'
    Assert-True ($match[1].StartsWith('Gemeten: de kanarie werd in het hele venster nooit geblokkeerd (AppLocker handhaafde niet); 0 keer 8001 tijdens apply-profile. Het oordeel: komt overeen met de verwachting (op deze ene VM: dat bewijst niets over de oorzaak in een echte trage VM).')) "beide komen overeen`n$($match[1])"
    $against = @(Get-ExperimentComparison -Result (New-ExperimentResult -Name 'appid-prestart' -Experiment $applied -TimelineLines $fastTimeline -Canary 'blocked'))
    Assert-True ($against[1].Contains('de kanarie werd geblokkeerd (AppLocker handhaafde); 2 keer 8001 tijdens apply-profile.') -and $against[1].EndsWith('Het oordeel: komt NIET overeen met de verwachting.')) "beide wijken af`n$($against[1])"
    $mixed = @(Get-ExperimentComparison -Result (New-ExperimentResult -Name 'appid-prestart' -Experiment $applied -TimelineLines $fastTimeline -Canary 'never'))
    Assert-True ($mixed[1].EndsWith('Het oordeel: komt DEELS overeen met de verwachting.')) "de kanarie volgens de verwachting, de 8001 niet`n$($mixed[1])"
    $half = @(Get-ExperimentComparison -Result (New-ExperimentResult -Name 'appid-prestart' -Experiment $applied -TimelineLines @('TIJD nu=2026-12-25T10:20:00Z') -Canary 'never'))
    Assert-True ($half[1].Contains('8001 tijdens apply-profile NIET vast te stellen (') -and $half[1].EndsWith('Het oordeel: komt overeen voor wat gemeten is; de rest is NIET vast te stellen.')) "de 8001 zijn niet te lezen`n$($half[1])"
    $none = @(Get-ExperimentComparison -Result (New-ExperimentResult -Name 'appid-prestart' -Experiment $applied -WithEarly $false))
    Assert-True ($none[1].Contains('Gemeten: de kanarie is NIET gemeten; 8001 tijdens apply-profile NIET vast te stellen (') -and $none[1].EndsWith('Het oordeel: NIET vast te stellen.')) "zonder kanarie en tijdlijn`n$($none[1])"
}

Invoke-ImageTest -Name 'Verwachting naast meting: appid-disabled verwacht een kanarie die nooit blokkeert, en toont wat de probe van na de herstart zei (ready en de redenen) of dat die NIET gemeten is' -Action {
    $off = New-Outcome -Name 'appid-disabled' -Text (Get-VmScriptOutput -Name 'appid-disabled' -State 'RUNNING')
    $probe = [pscustomobject]@{ ready = $false; reasons = @('appcontrol-deny-not-enforced', 'applocker-not-enforcing') }
    $lines = @(Get-ExperimentComparison -Result (New-ExperimentResult -Name 'appid-disabled' -Experiment $off -Canary 'never' -Probe $probe))
    Assert-Equal 'Verwacht: na de herstart handhaaft AppLocker niet (de kanarie blokkeert nooit); de zelfcontrole van de eerste start moet dat melden en (zodra ze bestaat) herstellen of ready=false geven.' $lines[0] 'de verwachting'
    Assert-True ($lines[1].Contains('de kanarie werd in het hele venster nooit geblokkeerd (AppLocker handhaafde niet); de probe van na de herstart zegt ready=false, redenen: appcontrol-deny-not-enforced, applocker-not-enforcing.') -and $lines[1].EndsWith('Het oordeel: komt overeen met de verwachting (op deze ene VM: dat bewijst niets over de oorzaak in een echte trage VM).')) "overeenkomst met de probe`n$($lines[1])"
    $blocked = @(Get-ExperimentComparison -Result (New-ExperimentResult -Name 'appid-disabled' -Experiment $off -Canary 'blocked' -Probe $probe))
    Assert-True ($blocked[1].EndsWith('Het oordeel: komt NIET overeen met de verwachting.')) 'een kanarie die blokkeert terwijl de dienst uit staat wijkt af'
    $noProbe = @(Get-ExperimentComparison -Result (New-ExperimentResult -Name 'appid-disabled' -Experiment $off -Canary 'never' -Probe $null))
    Assert-True ($noProbe[1].Contains('de probe van na de herstart is NIET gemeten')) 'zonder probe: NIET gemeten'
}

Invoke-ImageTest -Name 'Sectie: de kop van de VM, het kader, wat de injectie deed, wanneer, de uitkomst, de regels van de VM in een blok, de verwachting naast de meting en de slotregel; zonder foutinjectie geen sectie, en zonder de stap een korte sectie' -Action {
    $applied = New-Outcome -Name 'appid-prestart' -Text (Get-VmScriptOutput -Name 'appid-prestart')
    $result = New-ExperimentResult -Name 'appid-prestart' -Experiment $applied -TimelineLines $slowTimeline -Canary 'never'
    $section = @(Get-ExperimentSectionLine -Result $result)
    $text = $section -join "`n"
    Assert-Equal '#### Test-VM 1 (gallery galerij1, regio westeurope)' $section[0] 'de kop van de VM'
    Assert-Equal '**EXPERIMENT: foutinjectie appid-prestart; de test telt nooit als geslaagd.**' $section[2] 'het kader'
    Assert-True ($text.Contains('- Wat: direct nadat de VM-agent antwoordde, in dezelfde stap en voor het veiligheidsnet en de extensie van de Entra-join (dus ruim voor apply-profile), startte de pipeline met Run Command de dienst Application Identity (`sc.exe start appidsvc`)') -and $text.Contains('De hypothese is NIET gemeten.')) 'wat de injectie deed, met de hypothese als NIET gemeten'
    Assert-True ($text -match '- Wanneer: de Run Command begon om 2026-12-25 10:00:\d\dZ en was klaar om 2026-12-25 10:00:\d\dZ \(klok van de runner, UTC; \d+ s\)') 'wanneer, op de klok van de runner'
    Assert-True ($text.Contains('- Uitkomst van de injectie: uitgevoerd: sc start appidsvc gaf afsluitcode 0;')) 'de uitkomst'
    Assert-True ($text.Contains('```text') -and $text -match '(?m)^TIJD begin=2026-12-25T10:00:00Z$' -and $text -match '(?m)^SC start exit=0 uitvoer=') 'de regels van de VM staan in een blok'
    Assert-True ($text.Contains('- Verwacht bij een bevestiging van de hypothese:') -and $text.Contains('- Gemeten: de kanarie werd in het hele venster nooit geblokkeerd')) 'de verwachting naast de meting'
    Assert-True ($section[-2].StartsWith('- De gevolgen voor AppLocker staan in de secties "Welke laag deed wat"') -and $section[-2].Contains('De test van deze VM slaagt nooit; de pipeline trekt hier geen conclusie over het image.') -and $section[-1] -eq '') 'de slotregel'
    Assert-True ($text -notmatch '\|') 'geen | in de sectie'
    Assert-Equal 0 @($section | Where-Object { $_ -cnotmatch '^[\x20-\x7e]*$' }).Count 'alleen ASCII'

    $off = New-Outcome -Name 'appid-disabled' -Text (Get-VmScriptOutput -Name 'appid-disabled' -State 'RUNNING')
    $disabled = (Get-ExperimentSectionLine -Result (New-ExperimentResult -Name 'appid-disabled' -Experiment $off -Canary 'never' -Probe ([pscustomobject]@{ ready = $false; reasons = @('applocker-not-enforcing') }))) -join "`n"
    Assert-True ($disabled.Contains('- Wat: na de geslaagde eerste start en voor de herstart zette de pipeline met Run Command het starttype van de dienst Application Identity op disabled (`sc.exe config appidsvc start= disabled`) en stopte de dienst (`sc.exe stop appidsvc`).') -and $disabled.Contains('de probe van na de herstart zegt ready=false, redenen: applocker-not-enforcing')) 'appid-disabled: wat de injectie deed en de probe'

    # Een injectie die mislukte: de uitkomst zegt het, zonder blok met regels.
    Reset-Fake -Answers @((New-Reply -StdOut '' -Success $false -Detail 'weg'))
    $failed = Invoke-AppIdExperiment -Session (New-Session) -Name 'appid-prestart'
    $failedText = (Get-ExperimentSectionLine -Result (New-ExperimentResult -Name 'appid-prestart' -Experiment $failed -WithEarly $false)) -join "`n"
    Assert-True ($failedText.Contains('- Uitkomst van de injectie: niet gelukt: de Run Command mislukte: weg.') -and -not $failedText.Contains('```text')) 'een mislukte injectie: de uitkomst en geen blok'

    # De sleutel stond aan, maar de VM bereikte de stap niet.
    $notReached = [pscustomobject]@{ Index = 2; Gallery = 'galerij2'; Region = 'westeurope'; Stage = 'vm-agent'; Steps = @(); ExperimentName = 'appid-disabled'; Experiment = $null }
    $short = @(Get-ExperimentSectionLine -Result $notReached)
    Assert-True ($short[0] -eq '#### Test-VM 2 (gallery galerij2, regio westeurope)' -and $short[2] -eq '**EXPERIMENT: foutinjectie appid-disabled; de test telt nooit als geslaagd.**' -and $short[4] -eq '- Uitkomst van de injectie: niet uitgevoerd: de VM bereikte de stap niet (de test stopte in stap vm-agent).') 'een korte sectie: het kader en dat de VM de stap niet bereikte'
    Assert-Equal 0 @(Get-ExperimentSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'g'; Region = 'r'; ExperimentName = ''; Experiment = $null })).Count 'zonder foutinjectie geen sectie'
    Assert-Equal 0 @(Get-ExperimentSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'g'; Region = 'r' })).Count 'een resultaat zonder de velden (een oudere haak): niets gaat stuk'
}

Invoke-ImageTest -Name 'Uitbreidbaar: een nieuw experiment is een regel in de tabel (script, fase, velden, uitkomst, verwachting): de naam, het kader, de scripttekst, de uitvoer, het effect, de tekst, het probleem, de vergelijking en de sectie lezen die tabel, en een regel zonder eigen scriptblokken krijgt een gewone uitkomst' -Action {
    $plain = 'appid-voorbeeld'
    $custom = 'appid-eigen'
    $fields = @(
        @{ Name = 'exit'; Type = 'int'; Min = -1 }
        @{ Name = 'ready'; Type = 'bool' }
        @{ Name = 'action'; Type = 'token' }
        @{ Name = 'state'; Type = 'word' }
    )
    $script:ExperimentDefinitions[$plain] = @{ Script = 'Run-AppIdExperiment.ps1'; Phase = 'after-first-start'; Step = 'experiment-voorbeeld'; Fields = $fields; Announce = 'doet iets op de test-VM'; What = 'deed iets (een voorbeeld in de test).'; Expected = 'Verwacht: iets.' }
    $script:ExperimentDefinitions[$custom] = @{
        Script = 'Run-AppIdExperiment.ps1'; Phase = 'prestart'; Step = 'experiment-eigen'; Fields = $fields; Announce = 'doet iets eigens'; What = 'deed iets eigens.'; Expected = 'Verwacht: iets eigens.'
        Effect = { param($Data) if ($Data.ready -eq $true) { return 'partial' } else { return 'failed' } }
        Outcome = { param($Effect, $Data) return "eigen uitkomst: $Effect met actie $($Data.action)" }
        Compare = { param($Result, $Pattern) return @{ Measured = 'het voorbeeld mat iets.'; Checks = @('match') } }
    }
    try {
        Assert-True ((Test-ExperimentName -Name $plain) -and (Test-ExperimentName -Name $custom)) 'de namen komen uit de tabel'
        Assert-Equal "EXPERIMENT: foutinjectie $plain; de test telt nooit als geslaagd" (Get-ExperimentBanner -Name $plain) 'het kader'
        Assert-Equal $plain (Get-ExperimentRequested -Settings ([pscustomobject]@{ Experiment = $plain }) -Context ([pscustomobject]@{ Experiments = $true })) 'een run kan het nieuwe experiment vragen'
        Assert-Equal '' (Get-ExperimentRequested -Settings ([pscustomobject]@{ Experiment = $plain }) -Context ([pscustomobject]@{ Experiments = $false })) 'maar buiten mode test niet'
        Assert-True ((Get-ExperimentDefinition -Name $plain).Phase -ceq 'after-first-start' -and (Get-ExperimentDefinition -Name $custom).Phase -ceq 'prestart' -and (Get-ExperimentDefinition -Name $custom).Step -ceq 'experiment-eigen') 'de fase en de stap komen uit de tabel (de cyclus leest ze daar)'
        Assert-True ((Get-ExperimentScriptText -Name $plain).StartsWith("`$RiseExperimentName = '$plain'`n# Run-AppIdExperiment.ps1 - ")) 'de scripttekst: het voorvoegsel en het script uit de tabel'

        $good = "EXPERIMENT begin $plain`nTIJD begin=2026-12-25T10:00:00Z`nRISE-EXPERIMENT {""ok"":true,""name"":""$plain"",""exit"":0,""ready"":true,""action"":""restart"",""state"":""RUNNING""}"
        $parsed = ConvertFrom-ExperimentOutput -Text $good -Name $plain
        Assert-True ($parsed.Valid -and -not $parsed.Truncated -and $parsed.Data.action -eq 'restart' -and $parsed.Data.exit -eq 0) 'de velden van de tabel (int, bool, token en word) worden gelezen'
        $line = ($good -split "`n")[-1]
        foreach ($broken in @(($line -replace '"exit":0', '"exit":null'), ($line -replace '"exit":0', '"exit":-2'), ($line -replace '"ready":true', '"ready":1'), ($line -replace '"action":"restart"', '"action":"Restart"'), ($line -replace '"action":"restart"', '"action":"x y"'),
                ($line -replace '"state":"RUNNING"', '"state":"running"'), ($line -replace ',"state":"RUNNING"', ''), ($line -replace '"name":"appid-voorbeeld"', '"name":"appid-eigen"'))) {
            Assert-True (-not (ConvertFrom-ExperimentOutput -Text ("EXPERIMENT begin $plain`n" + $broken) -Name $plain).Valid) "een resultaatregel die de velden van de tabel niet volgt is niet geldig: $broken"
        }

        Reset-Fake -Answers @((New-Reply -StdOut $good))
        $run = Invoke-AppIdExperiment -Session (New-Session) -Name $plain
        Assert-True ($run.Ok -and $run.Data.state -eq 'RUNNING' -and $script:FakeCalls[0].Description -eq "foutinjectie uitvoeren ($plain)" -and $script:FakeCalls[0].Text.StartsWith("`$RiseExperimentName = '$plain'`n")) 'uitvoeren met Run Command, met de naam in het voorvoegsel'

        # Een regel zonder eigen scriptblokken: toegepast, de velden als uitkomst, geen waarschuwing, een oordeel dat niets zegt.
        Assert-Equal 'applied' (Get-ExperimentEffect -Experiment $run) 'zonder Effect: toegepast'
        Assert-Equal 'uitgevoerd: exit=0; ready=True; action=restart; state=RUNNING' (Get-ExperimentOutcomeText -Experiment $run) 'zonder Outcome: de velden'
        Assert-Equal 0 @(Get-ExperimentWarning -Experiment $run).Count 'zonder waarschuwing'
        Assert-True ((Get-ExperimentProblem -Name $plain -Experiment $run).StartsWith("postBuild.experiment staat aan ($plain), dus de test telt niet mee: EXPERIMENT: foutinjectie $plain; de test telt nooit als geslaagd. Uitkomst van de injectie: uitgevoerd: exit=0;")) 'het probleem noemt de naam, het kader en de uitkomst'
        $comparison = @(Get-ExperimentComparison -Result (New-ExperimentResult -Name $plain -Experiment $run -Canary 'never'))
        Assert-Equal 'Verwacht: iets.' $comparison[0] 'de verwachting uit de tabel'
        Assert-Equal 'Gemeten: de kanarie werd in het hele venster nooit geblokkeerd (AppLocker handhaafde niet). Het oordeel: NIET vast te stellen.' $comparison[1] 'zonder Compare meet het alleen de kanarie en oordeelt het niet'
        $section = (Get-ExperimentSectionLine -Result (New-ExperimentResult -Name $plain -Experiment $run -Canary 'never')) -join "`n"
        Assert-True ($section.Contains("**EXPERIMENT: foutinjectie $plain; de test telt nooit als geslaagd.**") -and $section.Contains('- Wat: deed iets (een voorbeeld in de test).') -and $section.Contains('- Uitkomst van de injectie: uitgevoerd: exit=0; ready=True; action=restart; state=RUNNING.') -and $section.Contains('- Verwacht: iets.')) 'de sectie: het kader, wat de injectie deed, de uitkomst en de verwachting'

        # Een regel met eigen scriptblokken: die bepalen het effect, de zin en de meting.
        $customGood = $good.Replace($plain, $custom)
        Reset-Fake -Answers @((New-Reply -StdOut $customGood))
        $own = Invoke-AppIdExperiment -Session (New-Session) -Name $custom
        Assert-True ($own.Ok -and $own.Name -eq $custom) 'het eigen experiment draait'
        Assert-Equal 'partial' (Get-ExperimentEffect -Experiment $own) 'Effect uit de tabel'
        Assert-Equal 'eigen uitkomst: partial met actie restart' (Get-ExperimentOutcomeText -Experiment $own) 'Outcome uit de tabel'
        $warning = @(Get-ExperimentWarning -Experiment $own)
        Assert-True ($warning.Count -eq 1 -and $warning[0].Contains("De foutinjectie $custom deed niet wat ze moest (eigen uitkomst: partial met actie restart)")) 'een effect dat niet applied is, geeft een waarschuwing met de zin uit de tabel'
        $ownComparison = @(Get-ExperimentComparison -Result (New-ExperimentResult -Name $custom -Experiment $own -Canary 'never'))
        Assert-Equal 'Verwacht: iets eigens.' $ownComparison[0] 'de verwachting'
        Assert-Equal 'Gemeten: het voorbeeld mat iets. Het oordeel: komt overeen met de verwachting (op deze ene VM: dat bewijst niets over de oorzaak in een echte trage VM).' $ownComparison[1] 'Compare uit de tabel bepaalt het oordeel'

        # Zonder regel in de tabel is niets geldig en gooit niets.
        Assert-True (-not (Test-ExperimentData -Data ([pscustomobject]@{ ok = $true; name = 'appid-onbekend' }) -Name 'appid-onbekend') -and $null -eq (Get-ExperimentDefinition -Name 'appid-onbekend') -and $null -eq (Get-ExperimentDefinition -Name '')) 'een onbekende naam heeft geen regel en is nooit geldig'
        Assert-Equal 0 @(Get-ExperimentComparison -Result (New-ExperimentResult -Name 'appid-onbekend' -Experiment $null)).Count 'en geeft geen vergelijking'
        Assert-Throws { Get-ExperimentScriptText -Name 'appid-onbekend' } 'staat niet in de tabel' 'een onbekende naam heeft geen scripttekst'

        # De toets van een regel: elke regel in de tabel is volledig (de verplichte onderdelen, een bekende fase, velden met een bekend type, haken die scriptblokken zijn).
        foreach ($name in @($script:ExperimentDefinitions.Keys)) {
            Assert-Equal 0 @(Test-ExperimentDefinition -Name $name).Count "de regel van $name is volledig ($(@(Test-ExperimentDefinition -Name $name) -join '; '))"
        }
        $script:ExperimentDefinitions['appid-kapot'] = @{ Script = 'Run-AppIdExperiment.ps1'; Phase = 'later'; Step = ''; Announce = 'x'; Fields = @(@{ Name = 'a'; Type = 'float' }, @{ Name = 'b'; Type = 'int' }); Effect = 'geen blok' }
        $problems = @(Test-ExperimentDefinition -Name 'appid-kapot') -join ' | '
        foreach ($expected in 'appid-kapot mist Step', 'appid-kapot mist What', 'appid-kapot mist Expected', 'appid-kapot heeft een onbekende fase (later)', 'appid-kapot heeft een veld dat niet klopt', 'appid-kapot heeft een Effect die geen scriptblok is') {
            Assert-True $problems.Contains($expected) "een regel die niet klopt, geeft het probleem: $expected ($problems)"
        }
        Assert-Equal 1 @(Test-ExperimentDefinition -Name 'appid-bestaat-niet').Count 'een naam die niet in de tabel staat, is een probleem'
    }
    finally {
        $script:ExperimentDefinitions.Remove($plain)
        $script:ExperimentDefinitions.Remove($custom)
        $script:ExperimentDefinitions.Remove('appid-kapot')
    }
    Assert-True (-not (Test-ExperimentName -Name $plain) -and -not (Test-ExperimentName -Name $custom)) 'de proefregels zijn weer uit de tabel'
}

Write-TestSummary
