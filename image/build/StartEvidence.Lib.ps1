Set-StrictMode -Version Latest

# Het opstartpatroon en de evidentie van de start van een test-VM, alleen lezen (de rijen 'VM aanmaken' en 'Opstartpatroon' bovenaan de samenvatting en de sectie 'Opstart en AppLocker'). Aanleiding: 10 van 10 test-VM's
# volgden 'vm-maken 1,1 tot 1,2 minuten: AppLocker handhaaft; 2,1 tot 2,7 minuten: AppLocker handhaaft niet'. De werkhypothese van de eigenaar (NIET gemeten) is dat een VM op een trage (koude) schijf of host de dienst
# Application Identity op een ander moment start en het beleid dan niet oppikt. Deze bibliotheek stelt de oorzaak niet vast en beoordeelt niets: ze toont wat er is gemeten, naast de tijden van de pipeline, zodat de
# volgende trage VM laat zien wat er anders was. Twee onderdelen:
#   1. Het patroon per VM (Get-StartPattern, geen Run Command: het komt uit wat de test al weet): hoe lang vm-maken duurde en of dat snel of traag was ten opzichte van de referentie (de grens StartFastCreateSeconds is een
#      leeshulp tussen de twee groepen van eerdere runs, geen meting van een oorzaak), hoe lang de VM-agent erover deed, de eerste Run Command die slaagde en wanneer (seconden na het begin van de uitrol), en uit de
#      tijdlijn van de VM (BootTimeline.Lib.ps1, Get-LayersStartFact) het eerste 8001 na het begin van de eerste-start-taak en het aantal 8001 tijdens apply-profile, plus de uitkomst van de kanarie.
#   2. De evidentie van de VM (Invoke-StartEvidenceRead, runcommand\Read-StartEvidence.ps1, runcommand\Read-EnforcementEvidence.ps1 en runcommand\Read-LogPage.ps1, zeven delen, een Run Command per deel of, voor de logboeken, per pagina, alleen
#      lezen, in de auditronde na de herstart en de probe en voor de controle van het image; ze vertraagt de kanarie niet en laat de test nooit mislukken):
#        scm        de meldingen 7036, 7040, 7000, 7009, 7011, 7023, 7024, 7031 en 7034 van de dienstenbeheerder over de dienst Application Identity en het stuurprogramma appid, met hun tijd en de seconden na het opstarten van
#                   Windows, na het begin van de eerste-start-taak en na apply-profile;
#        applocker  alleen metadata: de bestanden in C:\Windows\System32\AppLocker (naam, grootte, LastWriteTime, met de seconden na het opstarten en of de tijd voor, tijdens of na apply-profile ligt), per collectie onder
#                   SrpV2 de EnforcementMode en het aantal regels, de dienstsleutel van AppIDSvc (Start) en de uitvoer van sc qprotection en sc qtriggerinfo;
#        host       de vingerafdruk van de host: de processor, het aantal logische processors en van Guest\Parameters alleen de NAMEN van de waarden (geen waarden: die bevatten de naam van de host en ID's);
#        boot       de opstartprestatie van Windows: de gebeurtenissen 100 (BootTime, MainPathBootTime, BootPostBootTime) en de degradaties 101 tot en met 110 en de start-timeouts 7000, 7009 en 7011 van de eerste en
#                   de tweede opstart;
#        enforcement      de staat van de kanarie van het image bij het opstarten (state\enforcement.json: elk veld, ook de ladder met de herstelstappen), de metadata van enforcement.json, boot-canary.log en first-boot.log en de
#                         stappen van first-boot.json (ook applocker-proof);
#        canary-log       de laatste regels van logs\boot-canary.log, met de seconden na het opstarten;
#        first-boot-log   de regels van logs\first-boot.log over AppLocker en stap 4b (het bewijs van de omzetting en de stappen van de herstelladder), met de seconden na het begin van de eerste-start-taak en na apply-profile.
#      Het deel enforcement komt van Read-EnforcementEvidence.ps1, dat geen vaste velden of regels kent: elk veld en elke regel die er is, staat er ook, zodat een ander formaat van enforcement.json (een nieuw veld) niets
#      breekt. De delen canary-log en first-boot-log komen van Read-LogPage.ps1 (LogPages.Lib.ps1): de regels op VOLLE breedte (tot 1200 tekens), een Run Command per pagina, van het eind van het logboek naar het begin, in een
#      codeblok en niet in een tabel (een regel van de tabel stond afgekapt op ongeveer 200 tekens en de VM kortte de regels nog verder in). Het filter voor first-boot.log houdt elke regel over AppLocker, Application Identity,
#      het bewijs van de omzetting, de herstelladder en de beleidslaag (Srp\Gp, SrpV2, Registry.pol, gpt.ini); een ander formaat van first-boot.log breekt niets.
# Een deel dat niet te lezen is, staat als NIET gemeten in de sectie en als waarschuwing bij de VM. Zodra de bewaker van de VM opgeeft (de agent antwoordt niet), worden de overige delen overgeslagen.

$script:StartEvidenceScriptName = 'Read-StartEvidence.ps1'
$script:EnforcementEvidenceScriptName = 'Read-EnforcementEvidence.ps1'
$script:StartEvidenceParts = @('scm', 'applocker', 'host', 'boot', 'enforcement', 'canary-log', 'first-boot-log')
# De delen die Read-EnforcementEvidence.ps1 leest; de delen canary-log en first-boot-log gaan via Read-VmLogPages (zie $script:StartEvidenceLogs) en de andere delen komen van Read-StartEvidence.ps1.
$script:EnforcementEvidenceParts = @('enforcement')
# De logboeken van de sectie, op volle breedte: het bestand, het filter, het venster (hoeveel regels van het eind), hoeveel pagina's hoogstens (een Run Command van ongeveer een halve minuut elk) en de kop.
$script:StartEvidenceLogs = @{
    'canary-log' = @{ File = 'boot-canary.log'; Filter = 'all'; Tail = 60; MaxPages = 3; Label = 'boot-canary.log, de laatste regels' }
    'first-boot-log' = @{ File = 'first-boot.log'; Filter = 'applocker'; Tail = 300; MaxPages = 6; Label = 'first-boot.log, de regels over AppLocker en stap 4b' }
}
$script:StartEvidenceAttempts = 2
$script:StartEvidenceRetrySeconds = 10
$script:StartEvidenceTimeoutSeconds = 300
# De evidentie begint alleen als er in de stap nog zoveel minuten over zijn: zeven Run Commands van elk ongeveer een halve minuut, en daarna moeten de controle van het image, de aanvalstest en de eindstand nog kunnen.
$script:StartEvidenceMinimumMinutes = 25
# Een gehandhaafde bouw leest alleen het deel enforcement (een Run Command) en bij een staat die niet blocked is de twee logboeken: dat past in veel minder tijd.
$script:ImageCanaryMinimumMinutes = 8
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
    elseif ($Part -ceq 'enforcement') { $names = @('fields', 'items', 'files', 'steps') }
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
            $lineMax = $(if ($line -match '^(GASTPARAMETERS|LIJST) ') { $script:StartEvidenceLongLineLength } else { $script:StartEvidenceLineLength })
            $body.Add((ConvertTo-DiagnoseLine -Text $line -MaxLength $lineMax))
        }
    }
    $valid = Test-StartEvidenceData -Data $data -Part $Part
    return [pscustomobject]@{ Valid = $valid; Data = $(if ($valid) { $data } else { $null }); Lines = @($body); Truncated = (-not $begin) }
}

# Het script voor een deel: het deel van de kanarie en van het bewijs van de eerste start komt van Read-EnforcementEvidence.ps1, de andere delen van Read-StartEvidence.ps1. De logboeken (canary-log en first-boot-log) hebben
# geen script van deze bibliotheek: ze gaan via Read-StartEvidenceLogPart.
function Get-StartEvidenceScriptName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Part
    )

    if ($script:EnforcementEvidenceParts -ccontains $Part) { return $script:EnforcementEvidenceScriptName }
    return $script:StartEvidenceScriptName
}

# De scripttekst van een deel voor Run Command: het script van het deel zonder de commentaarregels (zie Get-LayersScriptText) met het voorvoegsel $RiseStartPart en $RiseStartSince. Zonder Since leest het script het hele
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
    return ($prefix + (Get-LayersScriptText -Name (Get-StartEvidenceScriptName -Part $Part)))
}

# Een logboek van de sectie lezen op volle breedte (canary-log of first-boot-log): een Run Command per pagina, van het eind naar het begin (LogPages.Lib.ps1). Geeft hetzelfde object als Read-StartEvidencePart, met het resultaat van
# de lezing in Log; Ok zegt of de VM antwoordde met een geldige pagina (ook als het logboek er niet is: dat staat dan in Log), Skipped of de bewaker van de VM opgaf. Gooit niet.
function Read-StartEvidenceLogPart {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [string] $Part
    )

    $spec = $script:StartEvidenceLogs[$Part]
    $state = [pscustomobject]@{ Part = $Part; Attempted = $true; Ok = $false; Skipped = $false; Detail = ''; Data = $null; Lines = @(); Truncated = $false; Log = $null }
    try {
        $read = Read-VmLogPages -Session $Session -File ([string] $spec.File) -Filter ([string] $spec.Filter) -Tail ([int] $spec.Tail) -MaxPages ([int] $spec.MaxPages) -Label ([string] $spec.Label)
        $state.Log = $read
        $state.Ok = ($read.Ok -eq $true)
        $state.Skipped = ($read.Skipped -eq $true)
        if (-not $state.Ok) { $state.Detail = [string] $read.Detail }
    }
    catch {
        $state.Ok = $false
        $state.Detail = "het lezen brak af: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)"
    }
    return $state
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
    if ($script:StartEvidenceLogs.ContainsKey($Part)) { return (Read-StartEvidenceLogPart -Session $Session -Part $Part) }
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

        [string[]] $Parts = @(),

        # Hoeveel minuten er in de stap minstens over moeten zijn om te beginnen (standaard genoeg voor alle delen).
        [int] $MinimumMinutes = $script:StartEvidenceMinimumMinutes
    )

    $names = $(if (@($Parts).Count -gt 0) { @($Parts) } else { @($script:StartEvidenceParts) })
    $evidence = [pscustomobject]@{ Attempted = $true; Skipped = $false; Detail = ''; Parts = @(); Ok = $false; Subset = (@($names).Count -lt @($script:StartEvidenceParts).Count) }
    try {
        $remaining = Get-RunRemainingMinutes -Clock $Session.Clock
        if ($null -ne $remaining -and $remaining -lt $MinimumMinutes) {
            $evidence.Skipped = $true
            $evidence.Detail = "er zijn nog maar $([int] [math]::Floor([math]::Max(0, $remaining))) minuten over in deze stap en de evidentie begint pas bij minstens $MinimumMinutes"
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
        ImageCanary = (Get-StartImageCanaryText -Evidence (Get-OptionalProperty -InputObject $Result -Name 'StartEvidence'))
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

# Het patroon als een regel: 'vm-maken X min; eerste 8001 +Y s na start eerste-start-taak; 8001 tijdens apply-profile: n', gevolgd door wat erbij hoort (de wachttijd op de VM-agent, de eerste Run Command die slaagde,
# de kanarie van de pipeline en, als de evidentie van de VM er is, de uitkomst van de kanarie van het image zelf bij het opstarten: de staat, de eerste blokkade en de herstelstap). Wat niet vast te stellen is, staat als
# NIET gemeten of NIET vast te stellen, met de reden.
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
    if ($Pattern.ImageCanary) { $parts.Add("bootkanarie van het image: $($Pattern.ImageCanary)") }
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
    $reference = Get-StartEvidenceReference -Evidence $evidence
    $subset = ((Get-OptionalProperty -InputObject $evidence -Name 'Subset' -Default $false) -eq $true)
    # Een gehandhaafde bouw leest alleen de delen van de kanarie van het image (Read-ImageCanaryEvidence): een deel dat niet is aangevraagd, krijgt geen sectie met NIET gelezen.
    $has = { param([string] $Name) (-not $subset) -or ($null -ne (Get-StartEvidencePart -Evidence $evidence -Name $Name)) }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("#### Test-VM $($Result.Index) (gallery $($Result.Gallery), regio $($Result.Region))")
    $lines.Add('')
    $lines.Add('- Alleen gelezen op de VM (runcommand\Read-StartEvidence.ps1, runcommand\Read-EnforcementEvidence.ps1 en, voor de twee logboeken op volle breedte, runcommand\Read-LogPage.ps1: een Run Command per deel, voor de logboeken per pagina, na de herstart en de probe, voor de controle van het image) en op dezelfde VM als de kanarie en de aanvalstest. De pipeline beoordeelt hier niets en stelt geen oorzaak vast: dit is bewijs voor de vraag waarom AppLocker op sommige test-VM''s niet handhaaft en op andere wel. De werkhypothese van de eigenaar (een trage of koude schijf of host laat AppIDSvc het beleid niet oppikken) is NIET gemeten.')
    if ($subset) {
        $lines.Add("- GEHANDHAAFDE BOUW: de pipeline leest hier alleen wat de kanarie van het IMAGE zelf bij het opstarten bewees (het deel enforcement: state\enforcement.json en de stappen van first-boot.json; bij een staat die niet blocked is ook de twee logboeken). De delen scm, applocker, host en boot (de tijden van AppIDSvc, de bestanden van AppLocker, de host en de opstartprestatie) zijn voor de auditronde en zijn hier niet gelezen. De pipeline start de taak RISE Boot Canary niet opnieuw: de staat van deze opstart is het bewijs en een tweede start zou hem overschrijven.")
    }
    $lines.Add("- Het patroon van deze VM: $(Get-StartPatternText -Pattern $pattern)$(if ($pattern.FactSource) { " (de 8001 uit de momentopname $($pattern.FactSource))" } else { '' }).")
    $lines.Add("- $(Get-StartEvidenceStatusText -Evidence $evidence).$(if ($evidence.Detail -and -not $evidence.Skipped) { " $($evidence.Detail)" } else { '' })")
    $lines.Add('')

    if (& $has 'scm') { foreach ($line in @(Get-StartEvidenceScmSection -Part (Get-StartEvidencePart -Evidence $evidence -Name 'scm'))) { $lines.Add($line) } }
    if (& $has 'applocker') { foreach ($line in @(Get-StartEvidenceAppLockerSection -Part (Get-StartEvidencePart -Evidence $evidence -Name 'applocker') -Reference $reference)) { $lines.Add($line) } }
    if (& $has 'enforcement') { foreach ($line in @(Get-StartEvidenceEnforcementSection -Part (Get-StartEvidencePart -Evidence $evidence -Name 'enforcement') -Reference $reference)) { $lines.Add($line) } }
    if (& $has 'canary-log') { foreach ($line in @(Get-StartEvidenceLogSection -Part (Get-StartEvidencePart -Evidence $evidence -Name 'canary-log') -Reference $reference -Kind 'canary')) { $lines.Add($line) } }
    if (& $has 'first-boot-log') { foreach ($line in @(Get-StartEvidenceLogSection -Part (Get-StartEvidencePart -Evidence $evidence -Name 'first-boot-log') -Reference $reference -Kind 'first-boot')) { $lines.Add($line) } }
    if (& $has 'host') { foreach ($line in @(Get-StartEvidenceHostSection -Part (Get-StartEvidencePart -Evidence $evidence -Name 'host') -Pattern $pattern)) { $lines.Add($line) } }
    if (& $has 'boot') { foreach ($line in @(Get-StartEvidenceBlockSection -Title 'Opstartprestatie van Windows (eerste en tweede opstart)' -Part (Get-StartEvidencePart -Evidence $evidence -Name 'boot') -Skip @('TIJD ', 'OPSTART ', 'EERSTESTART '))) { $lines.Add($line) } }
    return @($lines)
}

# --- De referentietijden, de bestanden van AppLocker en de kanarie bij het opstarten ---

# De referentietijden voor de tabellen: de start van Windows en de eerste start (begon, stap voor apply-profile klaar, apply-profile klaar, klaar), uit het eerste deel dat ze las (scm, boot of enforcement: ze hebben alle drie
# dezelfde regels TIJD, OPSTART en EERSTESTART). Het resultaat heeft de vorm van ConvertFrom-StartEvidenceScm; zonder een deel met de start van Windows is het het eerste deel dat is gelezen, anders een leeg object.
function Get-StartEvidenceReference {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Evidence
    )

    $firstRead = $null
    foreach ($name in 'scm', 'boot', 'enforcement') {
        $reference = ConvertFrom-StartEvidenceScm -Part (Get-StartEvidencePart -Evidence $Evidence -Name $name)
        if (-not $reference.Read) { continue }
        if ($reference.Boot -is [datetime]) { return $reference }
        if ($null -eq $firstRead) { $firstRead = $reference }
    }
    if ($null -ne $firstRead) { return $firstRead }
    return (ConvertFrom-StartEvidenceScm -Part $null)
}

# De sleutel=waarde-paren van een regel met sleutels in hoofd- en kleine letters (de velden van enforcement.json zijn camelCase), tot de eerste spatie per waarde.
function ConvertFrom-StartEvidencePairs {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $fields = [ordered]@{}
    foreach ($match in [regex]::Matches([string] $Text, '(?:^|\s)(?<k>[A-Za-z][A-Za-z0-9._-]*)=(?<v>\S*)')) {
        $key = $match.Groups['k'].Value
        if (-not $fields.Contains($key)) { $fields[$key] = $match.Groups['v'].Value }
    }
    return $fields
}

# Waar een tijd ligt ten opzichte van apply-profile in de eerste start: voor (de eerste start of het vastleggen van het image: de tijd is van voor het begin van de eerste-start-taak, of van voor apply-profile), tijdens
# of na apply-profile. Zonder de tijd van apply-profile uit first-boot.json is het niet vast te stellen.
function Get-StartApplyPhase {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Time,

        [AllowNull()]
        [object] $Reference
    )

    if ($Time -isnot [datetime]) { return 'onbekend' }
    if ($null -eq $Reference -or $Reference.Apply -isnot [datetime]) { return 'NIET vast te stellen (de tijd van apply-profile is niet gelezen)' }
    $moment = $Time.ToUniversalTime()
    $applyEnd = $Reference.Apply.ToUniversalTime()
    $applyBegin = $applyEnd
    if ($Reference.Previous -is [datetime]) { $applyBegin = $Reference.Previous.ToUniversalTime() }
    if ($moment -lt $applyBegin) {
        if ($Reference.Started -is [datetime] -and $moment -lt $Reference.Started.ToUniversalTime()) { return 'voor de eerste start' }
        return 'voor apply-profile'
    }
    if ($moment -le $applyEnd) { return 'tijdens apply-profile' }
    return 'na apply-profile'
}

# De drie cellen met de seconden van een tijd na het opstarten, na het begin van de eerste-start-taak en na apply-profile klaar ('-' zonder de referentie).
function Get-StartOffsetCell {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Time,

        [AllowNull()]
        [object] $Reference
    )

    if ($null -eq $Reference) { return '- | - | -' }
    return "$(Format-StartOffset -Time $Time -Reference $Reference.Boot) | $(Format-StartOffset -Time $Time -Reference $Reference.Started) | $(Format-StartOffset -Time $Time -Reference $Reference.Apply)"
}

# Een deel dat niet te lezen was, als een regel met de reden (voor een sectie).
function Get-StartEvidenceUnreadLine {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Part
    )

    $detail = $(if ($null -eq $Part) { 'het deel is niet gelezen' } else { [string] (Get-OptionalProperty -InputObject $Part -Name 'Detail' -Default 'het deel is niet gelezen') })
    return "- NIET gelezen: $detail."
}

# De bestanden in C:\Windows\System32\AppLocker (alleen metadata) als tabel met de seconden na het opstarten, na het begin van de eerste-start-taak en na apply-profile klaar en of de tijd voor, tijdens of na
# apply-profile ligt, gevolgd door de overige regels van het deel (de collecties, de dienstsleutel, sc qprotection en sc qtriggerinfo) als blok.
function Get-StartEvidenceAppLockerSection {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Part,

        [AllowNull()]
        [object] $Reference
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('##### AppLocker op schijf en in het register (alleen metadata)')
    $lines.Add('')
    if ($null -eq $Part -or (Get-OptionalProperty -InputObject $Part -Name 'Ok' -Default $false) -ne $true) {
        $lines.Add((Get-StartEvidenceUnreadLine -Part $Part))
        $lines.Add('')
        return @($lines)
    }
    $files = [System.Collections.Generic.List[object]]::new()
    foreach ($line in @($Part.Lines)) {
        $text = [string] $line
        if (-not $text.StartsWith('BESTAND naam=', [StringComparison]::Ordinal)) { continue }
        $fields = ConvertFrom-StartEvidencePairs -Text $text
        $files.Add([pscustomobject]@{ Name = [string] $fields['naam']; Size = [string] $fields['grootte']; Time = (ConvertTo-LayersUtc -Text ([string] $fields['tijd'])) })
    }
    if ($files.Count -gt 0) {
        $lines.Add('| Bestand | Grootte (bytes) | LastWriteTime (UTC) | Na opstarten | Na begin eerste-start-taak | Na apply-profile klaar | Voor of na apply-profile |')
        $lines.Add('|---|---|---|---|---|---|---|')
        foreach ($file in @($files)) {
            $lines.Add("| $(ConvertTo-RoundCell $file.Name 50) | $(ConvertTo-RoundCell $file.Size 12) | $(Format-LayersTime -Time $file.Time) | $(Get-StartOffsetCell -Time $file.Time -Reference $Reference) | $(Get-StartApplyPhase -Time $file.Time -Reference $Reference) |")
        }
        $lines.Add('')
        $lines.Add('- De bestanden .AppLocker zijn volgens de payload (stap 4b van de eerste start, image/payload/README.md) de omgezette regels van het beleid; hun LastWriteTime zegt wanneer het beleid voor het laatst is omgezet. Een tijd na het opstarten (een positief aantal seconden) is van na deze opstart, bijvoorbeeld van een herstelstap van de kanarie; een tijd voor de eerste start is van het vastleggen van het image. De tijden van apply-profile komen uit first-boot.json.')
        $lines.Add('')
    }
    $body = @(@($Part.Lines) | Where-Object { $text = [string] $_; -not ($text.StartsWith('TIJD ', [StringComparison]::Ordinal) -or $text.StartsWith('BESTAND naam=', [StringComparison]::Ordinal)) })
    if ($body.Count -eq 0) { $body = @('(geen regels)') }
    foreach ($line in @(ConvertTo-DiagnoseBlockLine -Line $body)) { $lines.Add($line) }
    if ((Get-OptionalProperty -InputObject $Part.Data -Name 'limited' -Default $false) -eq $true) {
        $lines.Add('')
        $lines.Add('- De uitvoer van dit deel was te lang voor een Run Command: het script heeft regels weggelaten (zie de regel START uitvoer begrensd).')
    }
    $lines.Add('')
    return @($lines)
}

# Het deel enforcement als object: elk veld van de staat (STAAT naam=waarde), de lijsten van objecten (LIJST naam nummer sleutel=waarde ..., de ladder), de metadata van de bestanden, de stappen van first-boot.json en wat
# niet te lezen was. Read is onwaar als het deel niet gelezen is. De velden en de sleutels van de lijsten staan er zoals de VM ze meldt: het script kent geen vaste velden.
function ConvertFrom-StartEvidenceEnforcement {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Part
    )

    $state = [pscustomobject]@{
        Read = $false
        Fields = [System.Collections.Generic.List[object]]::new()
        Lists = [ordered]@{}
        Files = [System.Collections.Generic.List[object]]::new()
        Steps = [System.Collections.Generic.List[object]]::new()
        Proof = $null
        Notes = [System.Collections.Generic.List[string]]::new()
        Unread = [System.Collections.Generic.List[string]]::new()
    }
    if ($null -eq $Part -or (Get-OptionalProperty -InputObject $Part -Name 'Ok' -Default $false) -ne $true) { return $state }
    $state.Read = $true
    foreach ($line in @($Part.Lines)) {
        $text = [string] $line
        if ($text.StartsWith('STAAT ', [StringComparison]::Ordinal)) {
            $match = [regex]::Match($text, '^STAAT (?<k>[^=\s]+)=(?<v>.*)$')
            if ($match.Success) { $state.Fields.Add([pscustomobject]@{ Name = $match.Groups['k'].Value; Value = $match.Groups['v'].Value.Trim() }) }
            elseif ($text -match '^STAAT niet gelezen \((?<r>.*)\)$') { $state.Unread.Add("state\enforcement.json: $($Matches['r'])") }
            else { $state.Notes.Add($text.Substring(6).Trim()) }
        }
        elseif ($text.StartsWith('LIJST ', [StringComparison]::Ordinal)) {
            $match = [regex]::Match($text, '^LIJST (?<n>\S+) (?<i>[0-9]+) (?<rest>.*)$')
            if (-not $match.Success) { $state.Notes.Add($text.Substring(6).Trim()); continue }
            $listName = $match.Groups['n'].Value
            if (-not $state.Lists.Contains($listName)) { $state.Lists[$listName] = [System.Collections.Generic.List[object]]::new() }
            $state.Lists[$listName].Add((ConvertFrom-StartEvidencePairs -Text $match.Groups['rest'].Value))
        }
        elseif ($text.StartsWith('BESTAND ', [StringComparison]::Ordinal)) {
            $fields = ConvertFrom-StartEvidencePairs -Text $text
            $reason = ''
            if ($text -match 'niet gelezen \((?<r>.*)\)$') { $reason = $Matches['r'] }
            $state.Files.Add([pscustomobject]@{ Name = [string] $fields['naam']; Dir = [string] $fields['map']; Size = [string] $fields['grootte']; Time = (ConvertTo-LayersUtc -Text ([string] $fields['tijd'])); Reason = $reason })
        }
        elseif ($text.StartsWith('BEWIJS4B-STAP ', [StringComparison]::Ordinal)) {
            if ($text -match '^BEWIJS4B-STAP nog ') { $state.Notes.Add($text.Substring(14).Trim()); continue }
            $fields = ConvertFrom-StartEvidencePairs -Text $text
            $detail = ''
            $detailMatch = [regex]::Match($text, ' detail=(?<d>.*)$')
            if ($detailMatch.Success) { $detail = $detailMatch.Groups['d'].Value.Trim() }
            if ($null -eq $state.Proof) { $state.Proof = [pscustomobject]@{ Present = $true; Reason = ''; Result = ''; Code = ''; Via = ''; Seconds = ''; Since = $null; Finished = $null; Converted = $null; Steps = [System.Collections.Generic.List[object]]::new(); Count = 0 } }
            $state.Proof.Steps.Add([pscustomobject]@{ Step = [string] $fields['stap']; Ok = [string] $fields['ok']; After = [string] $fields['na']; Detail = $detail })
        }
        elseif ($text.StartsWith('BEWIJS4B ', [StringComparison]::Ordinal)) {
            if ($text -match '^BEWIJS4B ontbreekt') {
                $state.Proof = [pscustomobject]@{ Present = $false; Reason = $text.Substring(9).Trim(); Result = ''; Code = ''; Via = ''; Seconds = ''; Since = $null; Finished = $null; Converted = $null; Steps = [System.Collections.Generic.List[object]]::new(); Count = 0 }
                continue
            }
            $fields = ConvertFrom-StartEvidencePairs -Text $text
            $count = 0
            if ($fields.Contains('stappen')) { [void] [int]::TryParse([string] $fields['stappen'], [ref] $count) }
            $previous = $state.Proof
            $stepList = [System.Collections.Generic.List[object]]::new()
            if ($null -ne $previous) { $stepList = $previous.Steps }
            $state.Proof = [pscustomobject]@{ Present = $true; Reason = ''; Result = [string] $fields['result']; Code = [string] $fields['code']; Via = [string] $fields['via']; Seconds = [string] $fields['seconden']; Since = (ConvertTo-LayersUtc -Text ([string] $fields['sinds'])); Finished = (ConvertTo-LayersUtc -Text ([string] $fields['klaar'])); Converted = (ConvertTo-LayersUtc -Text ([string] $fields['omgezet'])); Steps = $stepList; Count = $count }
        }
        elseif ($text.StartsWith('EERSTESTAP ', [StringComparison]::Ordinal)) {
            if ($text -match '^EERSTESTAP nog ') { $state.Notes.Add($text.Substring(11).Trim()); continue }
            $fields = ConvertFrom-StartEvidencePairs -Text $text
            $state.Steps.Add([pscustomobject]@{ Name = [string] $fields['naam']; Status = [string] $fields['status']; Code = [string] $fields['code']; Time = (ConvertTo-LayersUtc -Text ([string] $fields['tijd'])) })
        }
    }
    return $state
}

# De waarde van een veld van de staat als tekst, of $null als het veld er niet is.
function Get-StartEvidenceStateField {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $State,

        [Parameter(Mandatory)]
        [string] $Name
    )

    $found = @(@($State.Fields) | Where-Object { $_.Name -ceq $Name } | Select-Object -First 1)
    if ($found.Count -eq 0) { return $null }
    return [string] $found[0].Value
}

# Geldt de staat van de kanarie voor de huidige opstart van Windows? $true als bootTime in de staat op 5 seconden gelijk is aan de start van Windows, $false als niet, $null als een van beide tijden ontbreekt.
function Get-StartEvidenceStateCurrent {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $State,

        [AllowNull()]
        [object] $Reference
    )

    $boot = ConvertTo-LayersUtc -Text ([string] (Get-StartEvidenceStateField -State $State -Name 'bootTime'))
    if ($boot -isnot [datetime] -or $null -eq $Reference -or $Reference.Boot -isnot [datetime]) { return $null }
    $difference = [math]::Abs(($boot.ToUniversalTime() - $Reference.Boot.ToUniversalTime()).TotalSeconds)
    return ($difference -le 5)
}

# Een zin over wat de kanarie zegt, uit de velden die er zijn: de staat, de eerste blokkade in seconden na het opstarten en de herstelstap. Een veld dat er niet is, staat er niet.
function Get-StartEvidenceStateSummary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $State,

        [AllowNull()]
        [object] $Reference
    )

    $parts = [System.Collections.Generic.List[string]]::new()
    $name = Get-StartEvidenceStateField -State $State -Name 'state'
    $blocked = Get-StartEvidenceStateField -State $State -Name 'blockedAfterSeconds'
    $repaired = Get-StartEvidenceStateField -State $State -Name 'repairedBy'
    $attempts = Get-StartEvidenceStateField -State $State -Name 'attempts'
    $ladder = $(if ($State.Lists.Contains('ladder')) { @($State.Lists['ladder']).Count } else { 0 })
    if ($null -ne $name) { $parts.Add("de staat is $(ConvertTo-RoundCell $name 30)") }
    if ($null -ne $attempts -and $attempts -match '^[0-9]+$') { $parts.Add("$attempts pogingen") }
    if ($null -ne $blocked -and $blocked -match '^-?[0-9]+$') { $parts.Add("de eerste blokkade kwam $blocked s na het opstarten van Windows") }
    elseif ($null -ne $name -and $name -ceq 'never') { $parts.Add('er kwam geen blokkade') }
    if ($null -ne $repaired -and $repaired -cne 'null' -and $repaired -cne '(leeg)') { $parts.Add("hersteld na de stap $(ConvertTo-RoundCell $repaired 40)") }
    elseif ($null -ne $blocked -and $blocked -match '^-?[0-9]+$' -and $ladder -eq 0) { $parts.Add('zonder herstelstap') }
    $current = Get-StartEvidenceStateCurrent -State $State -Reference $Reference
    if ($current -eq $true) { $parts.Add('de staat geldt voor de huidige opstart (bootTime is gelijk aan de start van Windows, op 5 seconden)') }
    elseif ($current -eq $false) {
        $parts.Add("de staat geldt NIET voor de huidige opstart (bootTime $(Format-LayersTime -Time (ConvertTo-LayersUtc -Text ([string] (Get-StartEvidenceStateField -State $State -Name 'bootTime')))), Windows startte op $(Format-LayersTime -Time $Reference.Boot))")
    }
    if ($parts.Count -eq 0) { return '' }
    return ($parts -join '; ')
}

# Wat de kanarie van het image zelf zegt, kort voor de regel van het opstartpatroon: de staat, de eerste blokkade en de herstelstap; leeg zonder staat (een image zonder kanarie bij het opstarten, of een deel dat niet gelezen is).
function Get-StartImageCanaryText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Evidence
    )

    if ($null -eq $Evidence) { return '' }
    $state = ConvertFrom-StartEvidenceEnforcement -Part (Get-StartEvidencePart -Evidence $Evidence -Name 'enforcement')
    if (-not $state.Read) { return '' }
    $name = Get-StartEvidenceStateField -State $state -Name 'state'
    if ($null -eq $name) { return '' }
    $parts = [System.Collections.Generic.List[string]]::new()
    $parts.Add((ConvertTo-RoundCell $name 30))
    $blocked = Get-StartEvidenceStateField -State $state -Name 'blockedAfterSeconds'
    $repaired = Get-StartEvidenceStateField -State $state -Name 'repairedBy'
    if ($null -ne $blocked -and $blocked -match '^-?[0-9]+$') { $parts.Add("eerste blokkade $(if ($blocked -notmatch '^-') { '+' })$blocked s na het opstarten") }
    elseif ($name -ceq 'never') { $parts.Add('nooit geblokkeerd') }
    if ($null -ne $repaired -and $repaired -cne 'null' -and $repaired -cne '(leeg)') { $parts.Add("hersteld na stap $(ConvertTo-RoundCell $repaired 40)") }
    if ((Get-StartEvidenceStateCurrent -State $state -Reference (Get-StartEvidenceReference -Evidence $Evidence)) -eq $false) { $parts.Add('NIET van deze opstart') }
    return ($parts -join ', ')
}

# Wat de kanarie van het image zelf bewees, als object voor het oordeel van een gehandhaafde bouw: Read (het deel enforcement is gelezen), State (het veld state van state\enforcement.json: blocked, never, running, error), Blocked (State is
# precies blocked), Current (de staat geldt voor de huidige opstart: bootTime op 5 seconden gelijk aan de start van Windows; $null als een van beide tijden ontbreekt), Phase en Detail (waarom niet gelezen). Gooit niet.
function Get-ImageCanaryState {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Evidence
    )

    $result = [pscustomobject]@{ Read = $false; State = ''; Blocked = $false; Current = $null; Phase = ''; Seconds = ''; Detail = 'de kanarie van het image is niet gelezen' }
    if ($null -eq $Evidence) { return $result }
    $part = Get-StartEvidencePart -Evidence $Evidence -Name 'enforcement'
    if ($null -ne $part -and (Get-OptionalProperty -InputObject $part -Name 'Ok' -Default $false) -ne $true) {
        $result.Detail = [string] (Get-OptionalProperty -InputObject $part -Name 'Detail' -Default 'het deel enforcement is niet gelezen')
        return $result
    }
    $state = ConvertFrom-StartEvidenceEnforcement -Part $part
    if (-not $state.Read) { return $result }
    $name = Get-StartEvidenceStateField -State $state -Name 'state'
    if ($null -eq $name) {
        $result.Detail = "state\enforcement.json heeft het veld state niet$(if (@($state.Unread).Count -gt 0) { " ($(@($state.Unread) -join '; '))" } else { '' })"
        return $result
    }
    $result.Read = $true
    $result.Detail = ''
    $result.State = [string] $name
    $result.Blocked = ($name -ceq 'blocked')
    $result.Current = Get-StartEvidenceStateCurrent -State $state -Reference (Get-StartEvidenceReference -Evidence $Evidence)
    $phase = Get-StartEvidenceStateField -State $state -Name 'phase'
    if ($null -ne $phase) { $result.Phase = [string] $phase }
    $seconds = Get-StartEvidenceStateField -State $state -Name 'blockedAfterSeconds'
    if ($null -ne $seconds) { $result.Seconds = [string] $seconds }
    return $result
}

# De fouten voor het oordeel van een gehandhaafde bouw over de kanarie van het image (Get-ImageCanaryState): niet gelezen, een staat die niet blocked is, of een staat van een andere opstart. Leeg als de kanarie blocked zei voor
# deze opstart. De probe heeft dezelfde eis (enforcementProven), maar deze regel leest het bestand zelf: zonder bewijs van de VM zelf is er geen oordeel.
function Get-ImageCanaryProblem {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Canary
    )

    if ($null -eq $Canary -or -not $Canary.Read) {
        return @("De kanarie van het image (de taak RISE Boot Canary, state\enforcement.json) is niet gelezen ($(if ($null -ne $Canary) { $Canary.Detail } else { 'geen gegevens' })): dat AppLocker in deze opstart een student weigerde, is door de pipeline niet vastgesteld.")
    }
    if (-not $Canary.Blocked) {
        return @("De kanarie van het image (de taak RISE Boot Canary) staat op '$($Canary.State)' in plaats van blocked: in deze opstart is niet bewezen dat AppLocker een student weigert. Zie de sectie 'Opstart en AppLocker' voor state\enforcement.json en de logboeken.")
    }
    if ($Canary.Current -eq $false) {
        return @("De staat van de kanarie van het image (blocked) geldt niet voor deze opstart van Windows (bootTime in state\enforcement.json wijkt meer dan 5 seconden af van de start van Windows): het is het bewijs van een eerdere opstart.")
    }
    return @()
}

# Een gehandhaafde bouw: de kanarie van het image zelf lezen (deel enforcement: state\enforcement.json en de stappen van first-boot.json; een Run Command met Read-EnforcementEvidence.ps1, dat in Constrained Language Mode
# draait). Is de staat niet blocked (of niet te lezen), dan ook de twee logboeken (canary-log en first-boot-log, op volle breedte) voor de post-mortem. De delen scm, applocker, host en boot zijn voor de auditronde en worden
# hier niet gelezen. Geeft hetzelfde object als Invoke-StartEvidenceRead (Subset waar). Gooit niet.
function Read-ImageCanaryEvidence {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $evidence = Invoke-StartEvidenceRead -Session $Session -Parts @('enforcement') -MinimumMinutes $script:ImageCanaryMinimumMinutes
    if ($evidence.Skipped) { return $evidence }
    $canary = Get-ImageCanaryState -Evidence $evidence
    if ($canary.Read -and $canary.Blocked -and $canary.Current -ne $false) { return $evidence }
    $logs = Invoke-StartEvidenceRead -Session $Session -Parts @('canary-log', 'first-boot-log') -MinimumMinutes $script:ImageCanaryMinimumMinutes
    $evidence.Parts = @($evidence.Parts) + @($logs.Parts)
    $evidence.Ok = ($evidence.Ok -and $logs.Ok)
    if ($logs.Skipped) { $evidence.Detail = "de logboeken zijn niet gelezen: $($logs.Detail)" }
    return $evidence
}

# De sectie met de staat van de kanarie van het image (state\enforcement.json): elk veld in een tabel, de lijsten (de ladder met de herstelstappen), de metadata van de bestanden en de stappen van first-boot.json met de
# seconden na het opstarten, na het begin van de eerste-start-taak en na apply-profile klaar. De velden komen zoals de VM ze meldt: een ander formaat van het bestand (een nieuw veld) breekt niets.
function Get-StartEvidenceEnforcementSection {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Part,

        [AllowNull()]
        [object] $Reference
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('##### De kanarie van het image bij het opstarten (state\enforcement.json, het bewijs van de eerste start en de bestanden; alleen lezen)')
    $lines.Add('')
    $state = ConvertFrom-StartEvidenceEnforcement -Part $Part
    if (-not $state.Read) {
        $lines.Add((Get-StartEvidenceUnreadLine -Part $Part))
        $lines.Add('')
        return @($lines)
    }
    $lines.Add('- De staat is geschreven door de taak RISE Boot Canary van het image (eerst running, dan blocked, never of error): elk veld van het bestand staat hieronder, ook een veld dat de pipeline niet kent. De ladder zijn de herstelstappen die de kanarie deed; after is het aantal seconden sinds het begin van de pogingen van de kanarie (niet sinds het opstarten).')
    foreach ($item in @($state.Unread)) { $lines.Add("- NIET gelezen: $(ConvertTo-RoundCell $item 160).") }
    $summary = Get-StartEvidenceStateSummary -State $state -Reference $Reference
    if ($summary) { $lines.Add("- Samengevat: $summary.") }
    $lines.Add('')
    if ($state.Fields.Count -gt 0) {
        $lines.Add('| Veld | Waarde | Na opstarten |')
        $lines.Add('|---|---|---|')
        foreach ($field in @($state.Fields)) {
            $moment = ConvertTo-LayersUtc -Text $field.Value
            $offset = $(if ($moment -is [datetime] -and $null -ne $Reference) { Format-StartOffset -Time $moment -Reference $Reference.Boot } else { '-' })
            $lines.Add("| $(ConvertTo-RoundCell $field.Name 50) | $(ConvertTo-RoundCell $field.Value 170) | $offset |")
        }
        $lines.Add('')
    }
    foreach ($listName in @($state.Lists.Keys)) {
        $rows = @($state.Lists[$listName])
        $keys = [System.Collections.Generic.List[string]]::new()
        foreach ($row in $rows) { foreach ($key in @($row.Keys)) { if (-not $keys.Contains([string] $key)) { $keys.Add([string] $key) } } }
        $lines.Add("**$(ConvertTo-RoundCell $listName 40)** ($($rows.Count) elementen):")
        $lines.Add('')
        $lines.Add('| Nr | ' + (($keys | ForEach-Object { ConvertTo-RoundCell $_ 30 }) -join ' | ') + ' |')
        $lines.Add('|---|' + (($keys | ForEach-Object { '---' }) -join '|') + '|')
        $number = 0
        foreach ($row in $rows) {
            $number++
            $cells = @($keys | ForEach-Object { $value = $(if ($row.Contains($_)) { [string] $row[$_] } else { '' }); ConvertTo-RoundCell $value 170 })
            $lines.Add("| $number | $($cells -join ' | ') |")
        }
        $lines.Add('')
    }
    if ($state.Files.Count -gt 0) {
        $lines.Add('| Bestand | Map | Grootte (bytes) | LastWriteTime (UTC) | Na opstarten | Na begin eerste-start-taak | Na apply-profile klaar |')
        $lines.Add('|---|---|---|---|---|---|---|')
        foreach ($file in @($state.Files)) {
            if ($file.Reason) { $lines.Add("| $(ConvertTo-RoundCell $file.Name 40) | $(ConvertTo-RoundCell $file.Dir 12) | - | NIET gelezen: $(ConvertTo-RoundCell $file.Reason 80) | - | - | - |"); continue }
            $lines.Add("| $(ConvertTo-RoundCell $file.Name 40) | $(ConvertTo-RoundCell $file.Dir 12) | $(ConvertTo-RoundCell $file.Size 12) | $(Format-LayersTime -Time $file.Time) | $(Get-StartOffsetCell -Time $file.Time -Reference $Reference) |")
        }
        $lines.Add('')
    }
    $proof = $state.Proof
    if ($null -eq $proof) {
        $lines.Add('- Het bewijs van stap 4b (appLockerProof in first-boot.json): NIET gelezen: het script gaf er geen regel over (de uitvoer was begrensd, of het script is van voor deze regel).')
        $lines.Add('')
    }
    elseif (-not $proof.Present) {
        $lines.Add("- Het bewijs van stap 4b (appLockerProof in first-boot.json): $(ConvertTo-RoundCell $proof.Reason 220). Dan is de stap applocker-proof in de tabel hieronder het enige spoor van stap 4b.")
        $lines.Add('')
    }
    else {
        $offsetOf = { param($Moment, $Base) if ($Moment -is [datetime] -and $null -ne $Reference -and $null -ne $Base) { Format-StartOffset -Time $Moment -Reference $Base } else { '-' } }
        $lines.Add('Het bewijs van stap 4b (appLockerProof in first-boot.json): wat de eerste start zag van de omzetting van het beleid door AppLocker en welke herstelstappen ze deed. Volgens het schema (first-boot-state.schema.json) betekent result proven dat de omgezette bestanden er zijn, en pending-after-restart dat de omzetting binnen de ladder niet is gezien: de eerste start slaagt dan toch en de kanarie bij het opstarten en de registratiepoort bewijzen na de herstart dat AppLocker handhaaft.')
        $lines.Add('')
        $lines.Add('| Veld | Waarde | Na opstarten | Na begin eerste-start-taak |')
        $lines.Add('|---|---|---|---|')
        $lines.Add("| result | $(ConvertTo-RoundCell $proof.Result 40) | - | - |")
        $lines.Add("| code | $(ConvertTo-RoundCell $proof.Code 60) | - | - |")
        $lines.Add("| via | $(ConvertTo-RoundCell $proof.Via 30) | - | - |")
        $lines.Add("| seconds | $(ConvertTo-RoundCell $proof.Seconds 12) | - | - |")
        $lines.Add("| since | $(Format-LayersTime -Time $proof.Since) | $(& $offsetOf $proof.Since $(if ($null -ne $Reference) { $Reference.Boot } else { $null })) | $(& $offsetOf $proof.Since $(if ($null -ne $Reference) { $Reference.Started } else { $null })) |")
        $lines.Add("| finished | $(Format-LayersTime -Time $proof.Finished) | $(& $offsetOf $proof.Finished $(if ($null -ne $Reference) { $Reference.Boot } else { $null })) | $(& $offsetOf $proof.Finished $(if ($null -ne $Reference) { $Reference.Started } else { $null })) |")
        $lines.Add("| convertedTime | $(if ($proof.Converted -is [datetime]) { Format-LayersTime -Time $proof.Converted } else { 'null: geen omgezet bestand gezien' }) | $(& $offsetOf $proof.Converted $(if ($null -ne $Reference) { $Reference.Boot } else { $null })) | $(& $offsetOf $proof.Converted $(if ($null -ne $Reference) { $Reference.Started } else { $null })) |")
        $lines.Add('')
        if ($proof.Steps.Count -gt 0) {
            $lines.Add('De herstelstappen van het bewijs (in de volgorde waarin ze zijn gedaan; na is het aantal seconden sinds het begin van het bewijs; ok nee bij service-restart betekent dat de service niet is herstart):')
            $lines.Add('')
            $lines.Add('| Nr | Stap | Gelukt | Na (s) | Detail |')
            $lines.Add('|---|---|---|---|---|')
            $proofNumber = 0
            foreach ($proofStep in @($proof.Steps)) {
                $proofNumber++
                $lines.Add("| $proofNumber | $(ConvertTo-RoundCell $proofStep.Step 30) | $(ConvertTo-RoundCell $proofStep.Ok 8) | $(ConvertTo-RoundCell $proofStep.After 8) | $(ConvertTo-RoundCell $proofStep.Detail 170) |")
            }
            $lines.Add('')
        }
        elseif ($proof.Count -eq 0) {
            $lines.Add('- Het bewijs had geen herstelstappen: de omgezette bestanden waren er zonder ingreep, of de stap is gestopt voor de ladder begon.')
            $lines.Add('')
        }
    }
    if ($state.Steps.Count -gt 0) {
        $lines.Add('De stappen van de eerste start (first-boot.json; de stap applocker-proof is het bewijs van de omzetting, stap 4b):')
        $lines.Add('')
        $lines.Add('| Stap | Status | Code | Tijd (UTC) | Na begin eerste-start-taak | Na apply-profile klaar |')
        $lines.Add('|---|---|---|---|---|---|')
        foreach ($step in @($state.Steps)) {
            $started = $(if ($null -ne $Reference) { Format-StartOffset -Time $step.Time -Reference $Reference.Started } else { '-' })
            $applied = $(if ($null -ne $Reference) { Format-StartOffset -Time $step.Time -Reference $Reference.Apply } else { '-' })
            $lines.Add("| $(ConvertTo-RoundCell $step.Name 40) | $(ConvertTo-RoundCell $step.Status 30) | $(ConvertTo-RoundCell $step.Code 50) | $(Format-LayersTime -Time $step.Time) | $started | $applied |")
        }
        $lines.Add('')
    }
    foreach ($note in @($state.Notes)) { $lines.Add("- $(ConvertTo-RoundCell $note 200)") }
    if (@($state.Notes).Count -gt 0) { $lines.Add('') }
    if ((Get-OptionalProperty -InputObject $Part.Data -Name 'limited' -Default $false) -eq $true) {
        $lines.Add('- De uitvoer van dit deel was te lang voor een Run Command: het script heeft regels weggelaten (zie de regel START uitvoer begrensd).')
        $lines.Add('')
    }
    return @($lines)
}

# De regels van een logboek (boot-canary.log of first-boot.log) op VOLLE breedte in een codeblok, geen tabel (Read-VmLogPages, LogPages.Lib.ps1): per regel het nummer, de tijd, tussen haakjes de seconden na het opstarten (de kanarie) of na
# het begin van de eerste-start-taak en na apply-profile klaar (de eerste start) en de tekst zoals het logboek hem heeft, gemaskeerd. De kop zegt hoeveel regels het logboek heeft, hoeveel er na het filter overbleven en hoeveel er staan.
function Get-StartEvidenceLogSection {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Part,

        [AllowNull()]
        [object] $Reference,

        [Parameter(Mandatory)]
        [ValidateSet('canary', 'first-boot')]
        [string] $Kind
    )

    $canary = ($Kind -ceq 'canary')
    $title = $(if ($canary) { 'Logboek van de kanarie bij het opstarten (logs\boot-canary.log, de laatste regels, op volle breedte)' } else { 'Eerste start: het AppLocker-bewijs (stap 4b) in logs\first-boot.log, op volle breedte' })
    $log = Get-OptionalProperty -InputObject $Part -Name 'Log' -Default $null
    if ($null -eq $Part -or (Get-OptionalProperty -InputObject $Part -Name 'Ok' -Default $false) -ne $true -or $null -eq $log) {
        $lines = [System.Collections.Generic.List[string]]::new()
        $lines.Add("##### $title")
        $lines.Add('')
        $lines.Add((Get-StartEvidenceUnreadLine -Part $Part))
        $lines.Add('')
        return @($lines)
    }
    $moments = $(if ($canary) { @(@{ Name = 'opstart'; Time = $(if ($null -ne $Reference) { $Reference.Boot } else { $null }) }) } else {
            @(@{ Name = 'eerste-start-taak'; Time = $(if ($null -ne $Reference) { $Reference.Started } else { $null }) }, @{ Name = 'apply-profile klaar'; Time = $(if ($null -ne $Reference) { $Reference.Apply } else { $null }) })
        })
    return @(Get-LogPageSectionLine -Result $log -Title $title -Reference $moments -Heading '#####')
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
