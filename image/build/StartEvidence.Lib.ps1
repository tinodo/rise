Set-StrictMode -Version Latest

# Het opstartpatroon en de evidentie van de start van een test-VM, alleen lezen (de rijen 'VM aanmaken' en 'Opstartpatroon' bovenaan de samenvatting en de sectie 'Opstart en AppLocker'). Aanleiding: 10 van 10 test-VM's
# volgden 'vm-maken 1,1 tot 1,2 minuten: AppLocker handhaaft; 2,1 tot 2,7 minuten: AppLocker handhaaft niet'. De werkhypothese van de eigenaar (NIET gemeten) is dat een VM op een trage (koude) schijf of host de dienst
# Application Identity op een ander moment start en het beleid dan niet oppikt. Deze bibliotheek stelt de oorzaak niet vast en beoordeelt niets: ze toont wat er is gemeten, naast de tijden van de pipeline, zodat de
# volgende trage VM laat zien wat er anders was. Twee onderdelen:
#   1. Het patroon per VM (Get-StartPattern, geen Run Command: het komt uit wat de test al weet): hoe lang vm-maken duurde en of dat snel of traag was ten opzichte van de referentie (de grens StartFastCreateSeconds is een
#      leeshulp tussen de twee groepen van eerdere runs, geen meting van een oorzaak), hoe lang de VM-agent erover deed, de eerste Run Command die slaagde en wanneer (seconden na het begin van de uitrol), en uit de
#      tijdlijn van de VM (BootTimeline.Lib.ps1, Get-LayersStartFact) het eerste 8001 na het begin van de eerste-start-taak en het aantal 8001 tijdens apply-profile, plus de uitkomst van de kanarie.
#   2. De evidentie van de VM (Invoke-StartEvidenceRead, runcommand\Read-StartEvidence.ps1, vier delen, een Run Command per deel, alleen lezen, in de auditronde na de herstart en de probe en voor de controle van het
#      image; ze vertraagt de kanarie niet en laat de test nooit mislukken):
#        scm        de meldingen 7036, 7040, 7000, 7009, 7011, 7023, 7024, 7031 en 7034 van de dienstenbeheerder over de dienst Application Identity en het stuurprogramma appid, met hun tijd en de seconden na het opstarten van
#                   Windows, na het begin van de eerste-start-taak en na apply-profile;
#        applocker  alleen metadata: de bestanden in C:\Windows\System32\AppLocker (naam, grootte, LastWriteTime), per collectie onder SrpV2 de EnforcementMode en het aantal regels, de dienstsleutel van AppIDSvc
#                   (Start) en de uitvoer van sc qprotection en sc qtriggerinfo;
#        host       de vingerafdruk van de host: de processor, het aantal logische processors en van Guest\Parameters alleen de NAMEN van de waarden (geen waarden: die bevatten de naam van de host en ID's);
#        boot       de opstartprestatie van Windows: de gebeurtenissen 100 (BootTime, MainPathBootTime, BootPostBootTime) en de degradaties 101 tot en met 110 en de start-timeouts 7000, 7009 en 7011 van de eerste en
#                   de tweede opstart.
# Een deel dat niet te lezen is, staat als NIET gemeten in de sectie en als waarschuwing bij de VM. Zodra de bewaker van de VM opgeeft (de agent antwoordt niet), worden de overige delen overgeslagen.

$script:StartEvidenceScriptName = 'Read-StartEvidence.ps1'
$script:StartEvidenceParts = @('scm', 'applocker', 'host', 'boot')
$script:StartEvidenceAttempts = 2
$script:StartEvidenceRetrySeconds = 10
$script:StartEvidenceTimeoutSeconds = 300
# De evidentie begint alleen als er in de stap nog zoveel minuten over zijn: vier Run Commands van elk ongeveer een halve minuut, en daarna moeten de controle van het image, de aanvalstest en de eindstand nog kunnen.
$script:StartEvidenceMinimumMinutes = 25
$script:StartEvidenceLineLength = 260
$script:StartEvidenceLongLineLength = 700
$script:StartEvidenceMaxRows = 60
# De grens tussen een snelle en een trage uitrol van de VM (seconden): de snelle VM's van eerdere runs deden er 1,1 tot 1,2 minuten over (66 tot 72 s), de trage 2,1 tot 2,7 minuten (126 tot 162 s). De grens ligt ertussen en
# is een leeshulp om het patroon per run direct te zien, geen meting van een oorzaak.
$script:StartFastCreateSeconds = 100
$script:StartReferenceMinutesText = '1.2'

# --- Het deel lezen ---

# De velden van de resultaatregel RISE-START per deel. ok moet true zijn, part moet het gevraagde deel zijn en limited een bool; de tellers zijn getallen vanaf 0.
function Test-StartEvidenceData {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Data,

        [Parameter(Mandatory)]
        [string] $Part
    )

    if ($null -eq $Data) { return $false }
    if ((Get-OptionalProperty -InputObject $Data -Name 'ok' -Default $null) -isnot [bool] -or -not [bool] $Data.ok) { return $false }
    if ([string] (Get-OptionalProperty -InputObject $Data -Name 'part' -Default '') -cne $Part) { return $false }
    if ((Get-OptionalProperty -InputObject $Data -Name 'limited' -Default $null) -isnot [bool]) { return $false }
    $names = @()
    if ($Part -ceq 'scm') { $names = @('events') }
    elseif ($Part -ceq 'applocker') { $names = @('files', 'collections') }
    elseif ($Part -ceq 'host') { $names = @('cpu', 'names') }
    elseif ($Part -ceq 'boot') { $names = @('boot', 'degradation', 'timeouts') }
    else { return $false }
    foreach ($name in $names) {
        if (-not (Test-LayersInteger -Value (Get-OptionalProperty -InputObject $Data -Name $name -Default $null) -Minimum 0)) { return $false }
    }
    return $true
}

# De uitvoer van een deel: de regels (gemaskeerd, ASCII, ingekort) en de resultaatregel RISE-START {...}. Geldig is alleen een resultaatregel met de verwachte velden van het gevraagde deel. Truncated is waar als
# 'START begin <deel>' ontbreekt: Run Command geeft hoogstens 4096 tekens terug en houdt dan het EINDE over.
function ConvertFrom-StartEvidenceOutput {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text,

        [Parameter(Mandatory)]
        [string] $Part
    )

    $data = $null
    $begin = $false
    $body = [System.Collections.Generic.List[string]]::new()
    foreach ($line in @([string] $Text -split "`r?`n")) {
        $match = [regex]::Match($line, '^RISE-START (\{.*\})\s*$')
        if ($match.Success) {
            try { $data = $match.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop } catch { $data = $null }
        }
        elseif ($line.Trim() -ceq "START begin $Part") {
            $begin = $true
        }
        elseif ($line.Trim()) {
            $lineMax = $(if ($line -match '^GASTPARAMETERS ') { $script:StartEvidenceLongLineLength } else { $script:StartEvidenceLineLength })
            $body.Add((ConvertTo-DiagnoseLine -Text $line -MaxLength $lineMax))
        }
    }
    $valid = Test-StartEvidenceData -Data $data -Part $Part
    return [pscustomobject]@{ Valid = $valid; Data = $(if ($valid) { $data } else { $null }); Lines = @($body); Truncated = (-not $begin) }
}

# De scripttekst van een deel voor Run Command: Read-StartEvidence.ps1 zonder de commentaarregels (zie Get-LayersScriptText) met het voorvoegsel $RiseStartPart en $RiseStartSince. Zonder Since leest het script het hele
# logboek (de nieuwste meldingen): gebeurtenissen vroeg in een opstart kunnen een tijd hebben die voor LastBootUpTime ligt, en een venster zou ze weglaten.
function Get-StartEvidenceScriptText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Part,

        [AllowNull()]
        [object] $Since = $null
    )

    $sinceText = $(if ($Since -is [datetime]) { Format-UtcStamp -Time $Since } else { '' })
    $prefix = "`$RiseStartPart = '$Part'`n`$RiseStartSince = '$sinceText'`n"
    return ($prefix + (Get-LayersScriptText -Name $script:StartEvidenceScriptName))
}

# Een deel van de VM lezen met Run Command. Geeft altijd een object; Ok zegt of de VM antwoordde met een geldige resultaatregel en Detail waarom niet. Skipped is waar als de bewaker van de VM opgaf (de agent antwoordt niet):
# dan is er niets aangeroepen. Gooit niet.
function Read-StartEvidencePart {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [string] $Part,

        [AllowNull()]
        [object] $Since = $null
    )

    $state = [pscustomobject]@{ Part = $Part; Attempted = $true; Ok = $false; Skipped = $false; Detail = ''; Data = $null; Lines = @(); Truncated = $false }
    try {
        $text = Get-StartEvidenceScriptText -Part $Part -Since $Since
        for ($attempt = 1; $attempt -le $script:StartEvidenceAttempts; $attempt++) {
            if ($attempt -gt 1) { & $Session.Sleep $script:StartEvidenceRetrySeconds }
            $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
                -ScriptText $text -Description "opstart-evidentie lezen ($Part)" -TimeoutSeconds $script:StartEvidenceTimeoutSeconds
            if (-not $run.Success) {
                $state.Detail = "de Run Command mislukte: $($run.Detail)"
                if ($run.Skipped) { $state.Skipped = $true; break }
                continue
            }
            $parsed = ConvertFrom-StartEvidenceOutput -Text $run.StdOut -Part $Part
            $state.Lines = @($parsed.Lines)
            if (-not $parsed.Valid) {
                $state.Detail = "geen geldige resultaatregel RISE-START voor het deel $Part (uitvoer: $(Get-OutputShape -Text $run.StdOut); de tekst zelf wordt niet getoond)$(if ($parsed.Truncated -and $run.StdOut.Length -ge 4000) { '; Run Command geeft hoogstens 4096 tekens terug en de uitvoer was afgekapt' } else { '' })"
                continue
            }
            $state.Ok = $true
            $state.Detail = ''
            $state.Data = $parsed.Data
            $state.Truncated = $parsed.Truncated
            break
        }
    }
    catch {
        $state.Ok = $false
        $state.Detail = "het lezen brak af: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)"
    }
    return $state
}

# Alle delen lezen, een voor een (standaard alle vier). Zodra de bewaker opgeeft, worden de overige delen overgeslagen. Begint niet als er in de stap te weinig minuten over zijn (Skipped, met de reden). Geeft altijd een
# object en gooit niet.
function Invoke-StartEvidenceRead {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [string[]] $Parts = @()
    )

    $names = $(if (@($Parts).Count -gt 0) { @($Parts) } else { @($script:StartEvidenceParts) })
    $evidence = [pscustomobject]@{ Attempted = $true; Skipped = $false; Detail = ''; Parts = @(); Ok = $false }
    try {
        $remaining = Get-RunRemainingMinutes -Clock $Session.Clock
        if ($null -ne $remaining -and $remaining -lt $script:StartEvidenceMinimumMinutes) {
            $evidence.Skipped = $true
            $evidence.Detail = "er zijn nog maar $([int] [math]::Floor([math]::Max(0, $remaining))) minuten over in deze stap en de evidentie begint pas bij minstens $($script:StartEvidenceMinimumMinutes)"
            return $evidence
        }
        $read = [System.Collections.Generic.List[object]]::new()
        $gaveUp = ''
        foreach ($name in $names) {
            if ($gaveUp) {
                $read.Add([pscustomobject]@{ Part = $name; Attempted = $false; Ok = $false; Skipped = $true; Detail = "overgeslagen: $gaveUp"; Data = $null; Lines = @(); Truncated = $false })
                continue
            }
            $item = Read-StartEvidencePart -Session $Session -Part $name
            $read.Add($item)
            if ($item.Skipped) { $gaveUp = $item.Detail }
        }
        $evidence.Parts = @($read)
        $evidence.Ok = (@($read | Where-Object { -not $_.Ok }).Count -eq 0)
    }
    catch {
        $evidence.Detail = "het lezen brak af: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)"
    }
    return $evidence
}

function Get-StartEvidencePart {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Evidence,

        [Parameter(Mandatory)]
        [string] $Name
    )

    if ($null -eq $Evidence) { return $null }
    return (@(Get-OptionalProperty -InputObject $Evidence -Name 'Parts' -Default @()) | Where-Object { $_.Part -eq $Name } | Select-Object -First 1)
}

# Een korte zin voor de regel van de test-VM.
function Get-StartEvidenceStatusText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Evidence
    )

    if ($null -eq $Evidence) { return 'niet gelezen' }
    if ((Get-OptionalProperty -InputObject $Evidence -Name 'Skipped' -Default $false) -eq $true) { return "overgeslagen: $($Evidence.Detail)" }
    $parts = @(Get-OptionalProperty -InputObject $Evidence -Name 'Parts' -Default @())
    $ok = @($parts | Where-Object { $_.Ok }).Count
    $bad = @($parts | Where-Object { -not $_.Ok } | ForEach-Object { $_.Part })
    return "$ok van $($parts.Count) delen gelezen$(if ($bad.Count -gt 0) { " (NIET gelezen: $($bad -join ', '))" } else { '' })"
}

# De waarschuwing bij een evidentie die niet compleet is: wat die delen meten, is dan niet gemeten. De test mislukt er niet door.
function Get-StartEvidenceWarning {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Evidence
    )

    if ($null -eq $Evidence) { return @() }
    if ((Get-OptionalProperty -InputObject $Evidence -Name 'Skipped' -Default $false) -eq $true) {
        return @("De sectie 'Opstart en AppLocker' is niet gelezen: $($Evidence.Detail). Wat die delen meten, is NIET gemeten.")
    }
    $detail = [string] (Get-OptionalProperty -InputObject $Evidence -Name 'Detail' -Default '')
    $bad = @(@(Get-OptionalProperty -InputObject $Evidence -Name 'Parts' -Default @()) | Where-Object { -not $_.Ok })
    if ($bad.Count -eq 0 -and -not $detail) { return @() }
    $items = @($bad | ForEach-Object { "$($_.Part) ($($_.Detail))" })
    if ($detail) { $items += $detail }
    return @("De sectie 'Opstart en AppLocker' is niet compleet: $($items -join '; '). Wat die delen meten, is NIET gemeten.")
}

# --- De regels van de VM lezen ---

# De sleutel=waarde-paren van een regel van de VM (de waarden hebben geen spaties; een waarde met spaties wordt tot de eerste spatie gelezen).
function ConvertFrom-StartEvidenceFields {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $fields = [ordered]@{}
    foreach ($match in [regex]::Matches([string] $Text, '(?:^|\s)(?<k>[a-z][a-z0-9-]*)=(?<v>\S*)')) {
        $key = $match.Groups['k'].Value
        if (-not $fields.Contains($key)) { $fields[$key] = $match.Groups['v'].Value }
    }
    return $fields
}

# Het deel scm als object: de referentietijden en de meldingen van de dienstenbeheerder. Read is onwaar als het deel niet gelezen is.
function ConvertFrom-StartEvidenceScm {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Part
    )

    $scm = [pscustomobject]@{
        Read = $false; Now = $null; Boot = $null; Started = $null; Finished = $null; Apply = $null; Previous = $null; FirstBoot = $null
        Rows = [System.Collections.Generic.List[object]]::new(); Counts = ''; Notes = [System.Collections.Generic.List[string]]::new(); Unread = [System.Collections.Generic.List[string]]::new()
    }
    if ($null -eq $Part -or (Get-OptionalProperty -InputObject $Part -Name 'Ok' -Default $false) -ne $true) { return $scm }
    $scm.Read = $true
    foreach ($line in @($Part.Lines)) {
        $text = [string] $line
        if ($text.StartsWith('TIJD ', [StringComparison]::Ordinal)) {
            $scm.Now = ConvertTo-LayersUtc -Text ((ConvertFrom-StartEvidenceFields -Text $text)['nu'])
        }
        elseif ($text.StartsWith('OPSTART ', [StringComparison]::Ordinal)) {
            if ($text -match '^OPSTART niet gelezen') { $scm.Unread.Add('de opstarttijd van Windows') }
            else { $scm.Boot = ConvertTo-LayersUtc -Text ((ConvertFrom-StartEvidenceFields -Text $text)['tijd']) }
        }
        elseif ($text.StartsWith('EERSTESTART ', [StringComparison]::Ordinal)) {
            if ($text -match '^EERSTESTART niet gelezen') { $scm.Unread.Add('first-boot.json') }
            else {
                $fields = ConvertFrom-StartEvidenceFields -Text $text
                $scm.Started = ConvertTo-LayersUtc -Text $fields['begon']
                $scm.Finished = ConvertTo-LayersUtc -Text $fields['klaar']
                $scm.Apply = ConvertTo-LayersUtc -Text $fields['apply']
                $scm.Previous = ConvertTo-LayersUtc -Text $fields['vorige']
                $scm.FirstBoot = ConvertTo-LayersUtc -Text $fields['opstart']
            }
        }
        elseif ($text.StartsWith('SCMTEL ', [StringComparison]::Ordinal)) {
            $scm.Counts = $text.Substring(7).Trim()
        }
        elseif ($text.StartsWith('SCM ', [StringComparison]::Ordinal)) {
            $match = [regex]::Match($text, '^SCM tijd=(?<t>\S+) id=(?<id>[0-9]+) bron=(?<b>\S+)(?: (?<d>.*))?$')
            if ($match.Success) {
                $scm.Rows.Add([pscustomobject]@{ Time = (ConvertTo-LayersUtc -Text $match.Groups['t'].Value); Id = $match.Groups['id'].Value; Source = $match.Groups['b'].Value; Detail = $match.Groups['d'].Value.Trim() })
            }
            elseif ($text -match '^SCM niet gelezen') { $scm.Unread.Add('de meldingen van de dienstenbeheerder') }
            else { $scm.Notes.Add($text.Substring(4).Trim()) }
        }
    }
    return $scm
}

# De seconden van een tijd ten opzichte van een referentie als tekst ('+45 s', '-12 s'), of '-' als een van beide ontbreekt.
function Format-StartOffset {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Time,

        [AllowNull()]
        [object] $Reference
    )

    if ($Time -isnot [datetime] -or $Reference -isnot [datetime]) { return '-' }
    return (Format-LayersSeconds -Seconds ([int] [math]::Round(($Time.ToUniversalTime() - $Reference.ToUniversalTime()).TotalSeconds)))
}

# Een korte uitleg van het ID van een melding van de dienstenbeheerder (Microsoft Learn, Service Control Manager events).
function Get-StartScmMeaning {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Id
    )

    $text = @{
        '7036' = 'de dienst of het stuurprogramma kwam in een andere toestand'
        '7040' = 'het starttype is gewijzigd'
        '7000' = 'de dienst startte niet'
        '7009' = 'time-out bij het wachten op de verbinding met de dienst'
        '7011' = 'time-out bij het wachten op antwoord van de dienst'
        '7023' = 'de dienst eindigde met een fout'
        '7024' = 'de dienst eindigde met een dienstspecifieke fout'
        '7031' = 'de dienst eindigde onverwacht (met herstelactie)'
        '7034' = 'de dienst eindigde onverwacht'
    }
    if ($text.ContainsKey($Id)) { return $text[$Id] }
    return 'onbekend ID'
}

# --- Het patroon per VM ---

# De duur van een stap in seconden, of $null als de stap niet in de lijst staat.
function Get-StartStepSeconds {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object[]] $Steps,

        [Parameter(Mandatory)]
        [string] $Name
    )

    $item = @(@($Steps) | Where-Object { $null -ne $_ -and $_.Name -eq $Name }) | Select-Object -First 1
    if ($null -eq $item) { return $null }
    return [int] $item.Seconds
}

# Het patroon van een test-VM uit het resultaat van de cyclus (zonder Run Command): de duur van vm-maken met het oordeel snel of traag, de wachttijd op de VM-agent, de eerste Run Command die slaagde, de feiten over het
# AppLocker-beleid uit de tijdlijn (direct na de kanarie, anders na de late ronde) en de uitkomst van de kanarie. Wat niet bekend is, is $null of unknown. Gooit niet.
function Get-StartPattern {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result
    )

    $steps = @(Get-OptionalProperty -InputObject $Result -Name 'Steps' -Default @())
    $create = Get-StartStepSeconds -Steps $steps -Name 'vm-maken'
    $speed = 'unknown'
    if ($null -ne $create) { $speed = $(if ($create -le $script:StartFastCreateSeconds) { 'fast' } else { 'slow' }) }
    $agent = Get-StartStepSeconds -Steps $steps -Name 'vm-agent'
    $first = Get-OptionalProperty -InputObject $Result -Name 'FirstCommand'

    $timeline = $null
    $source = ''
    $early = Get-OptionalProperty -InputObject $Result -Name 'Early'
    if ($null -ne $early) {
        $timeline = ConvertFrom-LayersTimeline -Part (Get-OptionalProperty -InputObject $early -Name 'Timeline')
        if ($null -ne $timeline) { $source = 'direct na de kanarie' }
    }
    if ($null -eq $timeline) {
        $layers = Get-OptionalProperty -InputObject $Result -Name 'Layers'
        if ($null -ne $layers) {
            $timeline = ConvertFrom-LayersTimeline -Part (Get-LayersPart -Layers $layers -Name 'timeline')
            if ($null -ne $timeline) { $source = 'na de late ronde' }
        }
    }
    $fact = Get-LayersStartFact -Timeline $timeline

    $canaryKind = 'none'
    $canaryText = ''
    if ($null -ne $early -and (Get-OptionalProperty -InputObject $early -Name 'Attempted' -Default $false) -eq $true) {
        $outcome = Get-CanaryOutcome -Canary (Get-OptionalProperty -InputObject $early -Name 'Canary')
        $canaryKind = $outcome.Kind
        $canaryText = $outcome.Text
    }
    return [pscustomobject]@{
        CreateSeconds = $create
        Speed = $speed
        AgentSeconds = $agent
        FirstCommand = $first
        Fact = $fact
        FactSource = $source
        CanaryKind = $canaryKind
        CanaryText = $canaryText
        CanaryExpected = ([string] (Get-OptionalProperty -InputObject $Result -Name 'AppControlMode' -Default 'audit') -ne 'enforced')
    }
}

# Het oordeel over de duur van vm-maken als tekst: 'snel (t.o.v. 1.2 min)' of 'traag (t.o.v. 1.2 min)'.
function Get-StartSpeedText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Pattern
    )

    if ($Pattern.Speed -eq 'fast') { return "snel t.o.v. $($script:StartReferenceMinutesText) min" }
    if ($Pattern.Speed -eq 'slow') { return "traag t.o.v. $($script:StartReferenceMinutesText) min" }
    return 'NIET gemeten'
}

# De uitkomst van de kanarie in een woord voor de regel van het patroon.
function Get-StartCanaryWord {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Pattern
    )

    if ($Pattern.CanaryKind -eq 'blocked') { return 'geblokkeerd' }
    if ($Pattern.CanaryKind -eq 'never') { return 'handhaaft NIET (nooit geblokkeerd)' }
    if ($Pattern.CanaryKind -eq 'fails') { return 'niet te beoordelen' }
    if ($Pattern.CanaryKind -eq 'none' -and -not $Pattern.CanaryExpected) { return 'niet van toepassing (de kanarie draait alleen in de auditronde)' }
    return 'NIET gemeten'
}

# Het patroon als een regel: 'vm-maken X min; eerste 8001 +Y s na start eerste-start-taak; 8001 tijdens apply-profile: n', gevolgd door wat erbij hoort (de wachttijd op de VM-agent, de eerste Run Command die slaagde
# en de kanarie). Wat niet vast te stellen is, staat als NIET gemeten of NIET vast te stellen, met de reden.
function Get-StartPatternText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Pattern
    )

    $parts = [System.Collections.Generic.List[string]]::new()
    if ($null -ne $Pattern.CreateSeconds) { $parts.Add("vm-maken $(Format-Minute -Seconds $Pattern.CreateSeconds) min ($(Get-StartSpeedText -Pattern $Pattern))") }
    else { $parts.Add('vm-maken NIET gemeten') }
    $fact = $Pattern.Fact
    if ($fact.FirstState -eq 'read') { $parts.Add("eerste 8001 $(Format-LayersSeconds -Seconds $fact.FirstSeconds) na start eerste-start-taak") }
    elseif ($fact.FirstState -eq 'none') { $parts.Add('eerste 8001: geen vanaf de opstart van de eerste start') }
    else { $parts.Add("eerste 8001 NIET vast te stellen ($($fact.FirstReason))") }
    if ($fact.ApplyState -in 'read', 'none') { $parts.Add("8001 tijdens apply-profile: $($fact.ApplyCount)") }
    else { $parts.Add("8001 tijdens apply-profile NIET vast te stellen ($($fact.ApplyReason))") }
    if ($null -ne $Pattern.AgentSeconds) { $parts.Add("VM-agent Ready na $(Format-Minute -Seconds $Pattern.AgentSeconds) min") }
    $first = $Pattern.FirstCommand
    if ($null -ne $first) {
        $parts.Add("eerste geslaagde Run Command ($($first.Description)) $(Format-Minute -Seconds $first.AfterSeconds) min na het begin van de uitrol$(if ($first.DurationSeconds -ge 0) { ", de aanroep duurde $([int] [math]::Round($first.DurationSeconds)) s" } else { '' })")
    }
    else { $parts.Add('eerste geslaagde Run Command NIET gemeten') }
    $parts.Add("kanarie: $(Get-StartCanaryWord -Pattern $Pattern)")
    return ($parts -join '; ')
}

# De rijen bovenaan de samenvatting (naam en tekst): VM aanmaken met het oordeel snel of traag, en het opstartpatroon per VM. Geen rijen zonder test-VM's.
function Get-StartPatternRow {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object[]] $Results
    )

    $create = [System.Collections.Generic.List[string]]::new()
    $pattern = [System.Collections.Generic.List[string]]::new()
    foreach ($result in @($Results)) {
        if ($null -eq $result) { continue }
        $item = Get-StartPattern -Result $result
        $label = "VM $($result.Index) (gallery $($result.Gallery))"
        if ($null -ne $item.CreateSeconds) { $create.Add("$label $(Format-Minute -Seconds $item.CreateSeconds) min: $(Get-StartSpeedText -Pattern $item)") }
        else { $create.Add("$label NIET gemeten (de VM bereikte vm-maken niet)") }
        $pattern.Add("$label`: $(Get-StartPatternText -Pattern $item)")
    }
    if ($create.Count -eq 0) { return @() }
    # Geen | in de tekst en geen regeleinden: de rijen komen in een tabel; de VM's staan onder elkaar met <br>.
    $note = "de snelle VM's van eerdere runs deden er 1.1 tot 1.2 min over en handhaafden, de trage 2.1 tot 2.7 min en handhaafden niet; de grens van $($script:StartFastCreateSeconds) s ligt ertussen en is een leeshulp, geen oorzaak: waarom het verschil er is, is NIET vastgesteld"
    return @(
        [pscustomobject]@{ Name = 'VM aanmaken'; Text = "$($create -join '<br>')<br>($note)" }
        [pscustomobject]@{ Name = 'Opstartpatroon'; Text = ($pattern -join '<br>') }
    )
}

# --- De sectie 'Opstart en AppLocker' ---

# De regels van de sectie voor een test-VM. Leeg als de pipeline de evidentie niet probeerde (de test-VM bereikte die stap niet of het was geen auditronde).
function Get-StartEvidenceSectionLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result
    )

    $evidence = Get-OptionalProperty -InputObject $Result -Name 'StartEvidence'
    if ($null -eq $evidence) { return @() }
    $pattern = Get-StartPattern -Result $Result
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("#### Test-VM $($Result.Index) (gallery $($Result.Gallery), regio $($Result.Region))")
    $lines.Add('')
    $lines.Add('- Alleen gelezen op de VM (runcommand\Read-StartEvidence.ps1: een Run Command per deel, na de herstart en de probe, voor de controle van het image) en op dezelfde VM als de kanarie en de aanvalstest. De pipeline beoordeelt hier niets en stelt geen oorzaak vast: dit is bewijs voor de vraag waarom AppLocker op sommige test-VM''s niet handhaaft en op andere wel. De werkhypothese van de eigenaar (een trage of koude schijf of host laat AppIDSvc het beleid niet oppikken) is NIET gemeten.')
    $lines.Add("- Het patroon van deze VM: $(Get-StartPatternText -Pattern $pattern)$(if ($pattern.FactSource) { " (de 8001 uit de momentopname $($pattern.FactSource))" } else { '' }).")
    $lines.Add("- $(Get-StartEvidenceStatusText -Evidence $evidence).$(if ($evidence.Detail -and -not $evidence.Skipped) { " $($evidence.Detail)" } else { '' })")
    $lines.Add('')

    foreach ($line in @(Get-StartEvidenceScmSection -Part (Get-StartEvidencePart -Evidence $evidence -Name 'scm'))) { $lines.Add($line) }
    foreach ($line in @(Get-StartEvidenceBlockSection -Title 'AppLocker op schijf en in het register (alleen metadata)' -Part (Get-StartEvidencePart -Evidence $evidence -Name 'applocker' ) -Skip @('TIJD '))) { $lines.Add($line) }
    foreach ($line in @(Get-StartEvidenceHostSection -Part (Get-StartEvidencePart -Evidence $evidence -Name 'host') -Pattern $pattern)) { $lines.Add($line) }
    foreach ($line in @(Get-StartEvidenceBlockSection -Title 'Opstartprestatie van Windows (eerste en tweede opstart)' -Part (Get-StartEvidencePart -Evidence $evidence -Name 'boot') -Skip @('TIJD ', 'OPSTART ', 'EERSTESTART '))) { $lines.Add($line) }
    return @($lines)
}

# De meldingen van de dienstenbeheerder als tabel, met de seconden na het opstarten, na het begin van de eerste-start-taak en na apply-profile.
function Get-StartEvidenceScmSection {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Part
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('##### Meldingen over AppIDSvc en het stuurprogramma appid (System-logboek, Service Control Manager)')
    $lines.Add('')
    $scm = ConvertFrom-StartEvidenceScm -Part $Part
    if (-not $scm.Read) {
        $detail = $(if ($null -eq $Part) { 'het deel is niet gelezen' } else { [string] (Get-OptionalProperty -InputObject $Part -Name 'Detail' -Default 'het deel is niet gelezen') })
        $lines.Add("- NIET gelezen: $detail. Er zijn dus geen tijden van de start en de herstarts van AppIDSvc en het stuurprogramma appid uit het System-logboek.")
        $lines.Add('')
        return @($lines)
    }
    $lines.Add("- Referentietijden (klok van de VM, UTC): Windows opgestart $(Format-LayersTime -Time $scm.Boot); eerste start begon $(Format-LayersTime -Time $scm.Started); stap voor apply-profile klaar $(Format-LayersTime -Time $scm.Previous); apply-profile klaar $(Format-LayersTime -Time $scm.Apply); eerste start klaar $(Format-LayersTime -Time $scm.Finished); de eerste start liep in de opstart van $(Format-LayersTime -Time $scm.FirstBoot); momentopname $(Format-LayersTime -Time $scm.Now).")
    if ($scm.Rows.Count -gt 0) {
        $lines.Add('')
        $lines.Add('| Tijd (UTC) | Na opstarten | Na begin eerste-start-taak | Na apply-profile klaar | ID | Bron | Wat |')
        $lines.Add('|---|---|---|---|---|---|---|')
        $shown = 0
        foreach ($row in @($scm.Rows)) {
            if ($shown -ge $script:StartEvidenceMaxRows) { break }
            $shown++
            $meaning = Get-StartScmMeaning -Id $row.Id
            $lines.Add("| $(Format-LayersTime -Time $row.Time) | $(Format-StartOffset -Time $row.Time -Reference $scm.Boot) | $(Format-StartOffset -Time $row.Time -Reference $scm.Started) | $(Format-StartOffset -Time $row.Time -Reference $scm.Apply) | $($row.Id) | $(ConvertTo-RoundCell $row.Source 20) | $(ConvertTo-RoundCell "$meaning; $($row.Detail)" 160) |")
        }
        if ($scm.Rows.Count -gt $shown) { $lines.Add("| ... | | | | | | nog $($scm.Rows.Count - $shown) meldingen niet getoond |") }
    }
    foreach ($note in @($scm.Notes)) { $lines.Add(''); $lines.Add("- $(ConvertTo-RoundCell $note 200)") }
    foreach ($item in @($scm.Unread | Select-Object -Unique)) { $lines.Add(''); $lines.Add("- NIET gelezen: $item.") }
    if ($scm.Counts) { $lines.Add(''); $lines.Add("- Aantal per bron en ID: $(ConvertTo-RoundCell $scm.Counts 200).") }
    $lines.Add('')
    $lines.Add('- De meldingen zijn de nieuwste 60 over de weergavenamen Application Identity en AppID Driver die het script las (de nieuwste 28 staan in de uitvoer), zonder tijdvenster (de bouw-VM van het image kan er ook meldingen in hebben: dan staan ze ver voor de opstart). 7036 is een toestandswijziging (running of stopped); een starttype dat tijdens de eerste start verandert (7040) of een stop en start van de dienst kan verklaren dat het beleid niet wordt opgepikt, maar dat is hier niet vastgesteld.')
    $lines.Add('')
    return @($lines)
}

# Een deel als blok tekst (de regels van de VM zoals ze zijn, gemaskeerd en ingekort), zonder de regels die al elders staan.
function Get-StartEvidenceBlockSection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Title,

        [AllowNull()]
        [object] $Part,

        [string[]] $Skip = @()
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("##### $Title")
    $lines.Add('')
    if ($null -eq $Part -or (Get-OptionalProperty -InputObject $Part -Name 'Ok' -Default $false) -ne $true) {
        $detail = $(if ($null -eq $Part) { 'het deel is niet gelezen' } else { [string] (Get-OptionalProperty -InputObject $Part -Name 'Detail' -Default 'het deel is niet gelezen') })
        $lines.Add("- NIET gelezen: $detail.")
        $lines.Add('')
        return @($lines)
    }
    $body = @(@($Part.Lines) | Where-Object { $text = [string] $_; -not (@($Skip | Where-Object { $text.StartsWith($_, [StringComparison]::Ordinal) }).Count -gt 0) })
    if ($body.Count -eq 0) { $body = @('(geen regels)') }
    foreach ($line in @(ConvertTo-DiagnoseBlockLine -Line $body)) { $lines.Add($line) }
    if ((Get-OptionalProperty -InputObject $Part.Data -Name 'limited' -Default $false) -eq $true) {
        $lines.Add('')
        $lines.Add('- De uitvoer van dit deel was te lang voor een Run Command: het script heeft regels weggelaten (zie de regel START uitvoer begrensd).')
    }
    $lines.Add('')
    return @($lines)
}

# De host-vingerafdruk met de tijden van de pipeline erbij (vm-maken, VM-agent, de eerste Run Command). Alleen de naam van de processor, de aantallen en de NAMEN van de gastparameters: geen hostnamen of ID's.
function Get-StartEvidenceHostSection {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Part,

        [Parameter(Mandatory)]
        [object] $Pattern
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('##### Host-vingerafdruk (geen hostnamen of ID''s)')
    $lines.Add('')
    $timing = [System.Collections.Generic.List[string]]::new()
    if ($null -ne $Pattern.CreateSeconds) { $timing.Add("vm-maken $(Format-Minute -Seconds $Pattern.CreateSeconds) min ($(Get-StartSpeedText -Pattern $Pattern))") } else { $timing.Add('vm-maken NIET gemeten') }
    if ($null -ne $Pattern.AgentSeconds) { $timing.Add("wachten op de VM-agent $(Format-Minute -Seconds $Pattern.AgentSeconds) min") }
    if ($null -ne $Pattern.FirstCommand) {
        $timing.Add("eerste geslaagde Run Command $(Format-Minute -Seconds $Pattern.FirstCommand.AfterSeconds) min na het begin van de uitrol")
    }
    $lines.Add("- Pipeline: $($timing -join '; '). Het verschil tussen het maken van de VM en de eerste Run Command die slaagt is de wachttijd op de VM-agent plus de aanroep zelf; een trage of koude schijf of host is een hypothese en NIET gemeten.")
    $lines.Add('')
    if ($null -eq $Part -or (Get-OptionalProperty -InputObject $Part -Name 'Ok' -Default $false) -ne $true) {
        $detail = $(if ($null -eq $Part) { 'het deel is niet gelezen' } else { [string] (Get-OptionalProperty -InputObject $Part -Name 'Detail' -Default 'het deel is niet gelezen') })
        $lines.Add("- NIET gelezen: $detail.")
        $lines.Add('')
        return @($lines)
    }
    $body = @(@($Part.Lines) | Where-Object { -not ([string] $_).StartsWith('TIJD ', [StringComparison]::Ordinal) })
    if ($body.Count -eq 0) { $body = @('(geen regels)') }
    foreach ($line in @(ConvertTo-DiagnoseBlockLine -Line $body)) { $lines.Add($line) }
    $lines.Add('')
    return @($lines)
}
