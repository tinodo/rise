Set-StrictMode -Version Latest

# Het logboek acceptance.log van de aanvalstest en de kanarie na de herstart. Aanleiding: in de volle auditbouw 2026.12.4 (run 51655616492) werden 20 van de 35 pogingen toegestaan, en in de testrun 51692413290
# op hetzelfde image (mode test, met de scripts van de repository) werden er 26 geblokkeerd. Handhaaft AppLocker soms niet, bijvoorbeeld vlak na het opstarten? De pipeline meet dat zo:
#   - direct nadat de VM-agent na de herstart weer antwoordt (voor de probe, de controle van het image en het bewijs; zonder herstart direct na de eerste start) eerst de KANARIE (EnforcementCanary.Lib.ps1: hoe
#     snel na het opstarten handhaaft AppLocker, zelfstandig en zonder overlay) en dan een momentopname van de tijden (BootTimeline.Lib.ps1, runcommand\Read-BootTimeline.ps1): Invoke-EarlyCanaryStep;
#   - de LATE ronde zoals altijd: de volledige aanvalstest, de officiële uitkomst. De kanarie en de momentopname laten de test nooit mislukken en tellen nergens mee. Er is bewust geen tweede volledige aanvalstest
#     vroeg na de herstart: die zou het bewijs voor de ondertekenaars (Code Integrity-gebeurtenissen, verzameld voor de aanvalstest) met aanvallen vervuilen.
# Dit bestand leest het logboek van een ronde (C:\RISE\logs\acceptance.log van acceptance.ps1) en maakt de tabel van de pogingen van de late ronde. Het logboek heeft drie formaten, afhankelijk van de versie van
# acceptance.ps1 die draaide (die van het image of, met de overlay, die van de repository); de lezer leest alle drie, elke regel is een eigen record:
#   - 'att' (de repository sinds #71): <tijd> [ATT] <id> <uitkomst>/<verwacht> ab=<waarom absent: missing of profile> by=<bewust toegestaan> L=<lagen> r=<afsluitcode> s=<start> e=<events> rule=<regel> al=<statisch oordeel>
#     alr=<regel> fw=<firewall>
#     fx=<gevolg> pl=<bestand neergezet> obs=<waarneming>; de tijd is het moment waarop de poging begon;
#   - 'compact' (#67, zonder tijd): <id> <uitkomst>/<verwacht> L=<lagen die horen te blokkeren> r=<afsluitcode, run = draaide nog> s=<start: ok of stap:Win32-fout> e=<events> rule=<AppLocker-regel van het event>
#     al=<statisch oordeel van Test-AppLockerPolicy> alr=<regel> fw=<firewall> fx=<gevolg> pre=<schrijfstap> obs=<waarneming>;
#   - 'oud' (het image 2026.12.4 en wat er na een bouw uit dezelfde bron komt, acceptance.ps1 van #59): <tijd> [INFO] <id>: <uitkomst> (resultaat van het proces <afsluitcode>, start <gelukt of mislukt in stap ..>,
#     events <ids>, firewall <oordeel>, gevolg <True of False>[, schrijfstap: resultaat van het proces <afsluitcode>, bestand <True of False>, stap ..]); zonder verwachting, lagen, statisch oordeel en waarneming.
# De regels met een tijd en niveau INFO, WARN of ERROR zijn de context van de ronde (behalve een regel van een poging in het oude formaat). Een informatieve controle (notepad, calc, mspaint, osk, magnify, narrator: id
# inf-...) heeft geen uitkomst en verwachting, alleen obs=. De afgeleide kolom 'laag volgens de events' staat in AppControlLayers.Lib.ps1.

# Het scheidingsteken tussen de regels in de kopie van het logboek (Read-AppControlLayers.ps1, deel acceptance-log).
$script:RoundLogSeparator = '~NL~'
# Hoeveel rijen een tabel hoogstens toont.
$script:RoundMaxRows = 80
# De kanarie kost tijd (hoogstens 12 minuten plus de ruimte van het script). Ze begint alleen als er in de stap nog zoveel minuten over zijn, zodat de rest van de test (de probe, de controle van het image,
# het bewijs, de aanvalstest en de eindstand) altijd tijd houdt. Wat ze overslaat, staat in de samenvatting.
$script:EarlyCanaryMinimumMinutes = 45

# Een tijd yyyy-MM-ddTHH:mm:ssZ als datetime (UTC), of $null als de tekst geen tijd is.
function ConvertTo-LayersUtc {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $value = [string] $Text
    if (-not [regex]::IsMatch($value, '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$')) { return $null }
    $parsed = [datetime]::MinValue
    $style = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
    if ([datetime]::TryParseExact($value, "yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture, $style, [ref] $parsed)) { return $parsed }
    return $null
}

# Een tijd als tekst voor een tabel (UTC, op de seconde); 'onbekend' voor $null.
function Format-LayersTime {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Time
    )

    if ($Time -isnot [datetime]) { return 'onbekend' }
    return ($Time.ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture) + 'Z')
}

# Een tijd met de seconden ten opzichte van het opstarten van Windows: '2026-12-25 02:05:29Z (+28 s na het opstarten)' of '(-420 s: voor het opstarten)'.
function Format-LayersMoment {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Time,

        [AllowNull()]
        [object] $Boot
    )

    if ($Time -isnot [datetime]) { return 'onbekend' }
    $text = Format-LayersTime -Time $Time
    if ($Boot -isnot [datetime]) { return $text }
    $seconds = [int] [math]::Round(($Time.ToUniversalTime() - $Boot.ToUniversalTime()).TotalSeconds)
    if ($seconds -ge 0) { return "$text (+$seconds s na het opstarten)" }
    return "$text ($seconds s: voor het opstarten)"
}

# Maskeert en kort een waarde uit het logboek van de VM in voor een cel van een tabel (zonder | en regeleinden).
function ConvertTo-RoundCell {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text,

        [int] $MaxLength = 120
    )

    $value = ([string] $Text).Trim()
    if (-not $value -or $value -eq '-') { return '-' }
    $cell = (ConvertTo-DiagnoseLine -Text $value -MaxLength $MaxLength).Replace('|', '/').Trim()
    if (-not $cell) { return '-' }
    return $cell
}

# --- Het logboek van een ronde ---

# Een poging of informatieve controle als object, met alle velden (leeg als het formaat ze niet kent). Value heeft de sleutels Outcome, Expect, Layers (met + ertussen), ByDesign, AbsentBecause (ab=: missing, het
# programma ontbreekt, of profile, het profiel noemt het niet; alleen bij een poging die absent is), Exit, Start, Events, Rule, Static, StaticRule, Firewall, Effect, Pre, Plant en Observation.
function New-AcceptanceRecord {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Id,

        [Parameter(Mandatory)]
        [string] $Raw,

        [Parameter(Mandatory)]
        [string] $Format,

        [AllowNull()]
        [object] $Time = $null,

        [hashtable] $Value = @{}
    )

    $field = { param([string] $Name) if ($Value.ContainsKey($Name)) { [string] $Value[$Name] } else { '' } }
    $outcome = & $field 'Outcome'
    $layerText = & $field 'Layers'
    return [pscustomobject]@{
        Kind = $(if ($outcome) { 'attempt' } else { 'info' })
        Format = $Format
        Time = $Time
        Id = $Id
        Outcome = $outcome
        Expect = (& $field 'Expect')
        Layers = @(@($layerText -split '\+') | Where-Object { $_ })
        ByDesign = (& $field 'ByDesign')
        AbsentBecause = (& $field 'AbsentBecause')
        Exit = (& $field 'Exit')
        Start = (& $field 'Start')
        Events = (& $field 'Events')
        Rule = (& $field 'Rule')
        Static = (& $field 'Static')
        StaticRule = (& $field 'StaticRule')
        Firewall = (& $field 'Firewall')
        Effect = (& $field 'Effect')
        Pre = (& $field 'Pre')
        Plant = (& $field 'Plant')
        Observation = (& $field 'Observation')
        Raw = $Raw
    }
}

# Een poging of informatieve controle in het compacte formaat (<id> <uitkomst>/<verwacht> en dan de velden met een sleutel), zonder de tijd en [ATT] ervoor. Geeft $null als de tekst geen van beide is.
function ConvertFrom-AcceptanceAttemptText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text,

        [Parameter(Mandatory)]
        [string] $Raw,

        [AllowNull()]
        [object] $Time = $null,

        [string] $Format = 'compact'
    )

    $head = [regex]::Match([string] $Text, '^(?<id>[a-z0-9][a-z0-9/._-]*) (?<rest>.+)$')
    if (-not $head.Success) { return $null }
    $id = $head.Groups['id'].Value
    if ($id -ceq 'canary') { return $null }
    $rest = $head.Groups['rest'].Value
    $outcome = ''
    $expect = ''
    $tail = $rest
    $first = [regex]::Match($rest, '^(?<outcome>blocked|allowed|absent|error)/(?<expect>[a-z]*)(?: (?<tail>.*))?$')
    if ($first.Success) {
        $outcome = $first.Groups['outcome'].Value
        $expect = $first.Groups['expect'].Value
        $tail = $first.Groups['tail'].Value
    }
    $keys = [regex]::Matches($tail, '(?:^| )(?<key>L|by|ab|rule|alr|al|r|s|e|fw|fx|pre|pl|obs)=')
    if (-not $outcome -and $keys.Count -eq 0) { return $null }
    $fields = @{}
    for ($i = 0; $i -lt $keys.Count; $i++) {
        $start = $keys[$i].Index + $keys[$i].Length
        $end = $(if ($i + 1 -lt $keys.Count) { $keys[$i + 1].Index } else { $tail.Length })
        $fields[$keys[$i].Groups['key'].Value] = $tail.Substring($start, $end - $start).Trim()
    }
    $field = { param([string] $Name) if ($fields.ContainsKey($Name)) { [string] $fields[$Name] } else { '' } }
    return (New-AcceptanceRecord -Id $id -Raw $Raw -Format $Format -Time $Time -Value @{
            Outcome = $outcome; Expect = $expect; Layers = (& $field 'L'); ByDesign = (& $field 'by'); AbsentBecause = (& $field 'ab'); Exit = (& $field 'r'); Start = (& $field 's'); Events = (& $field 'e'); Rule = (& $field 'rule')
            Static = (& $field 'al'); StaticRule = (& $field 'alr'); Firewall = (& $field 'fw'); Effect = (& $field 'fx'); Pre = (& $field 'pre'); Plant = (& $field 'pl'); Observation = (& $field 'obs')
        })
}

# Een poging in het oude formaat: de tekst van een regel met niveau INFO, <id>: <uitkomst> (resultaat van het proces <afsluitcode>, start <gelukt of mislukt in stap ..>, events <ids>, firewall <oordeel>, gevolg
# <True of False>[, schrijfstap: resultaat van het proces <afsluitcode>, bestand <True of False>, stap ..]). De velden komen in dezelfde vorm als in het compacte formaat (start ok of stap:<stap>, events - als er
# geen zijn, gevolg 1 of 0, schrijfstap <afsluitcode>/file of nofile). Verwachting, lagen, statisch oordeel en waarneming kent dat formaat niet. Geeft $null als de tekst geen poging is.
function ConvertFrom-AcceptanceOldAttemptText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text,

        [Parameter(Mandatory)]
        [string] $Raw,

        [AllowNull()]
        [object] $Time = $null
    )

    $pattern = '^(?<id>[a-z0-9][a-z0-9/._-]*): (?<outcome>blocked|allowed|absent|error) \(resultaat van het proces (?<r>[^,]*), start (?<s>[^,]*), events (?<e>[0-9,]*), firewall (?<fw>[^,]*), gevolg (?<fx>[^,)]*)(?:, schrijfstap: resultaat van het proces (?<pr>[^,]*), bestand (?<pf>[^,]*), stap (?<ps>[^,)]*))?\)$'
    $match = [regex]::Match([string] $Text, $pattern)
    if (-not $match.Success) { return $null }
    $start = $match.Groups['s'].Value.Trim()
    $stage = [regex]::Match($start, '^mislukt in stap (?<stage>.+)$')
    if ($start -ceq 'gelukt') { $start = 'ok' } elseif ($stage.Success) { $start = 'stap:' + $stage.Groups['stage'].Value.Trim() }
    $events = $match.Groups['e'].Value.Trim()
    $effect = $match.Groups['fx'].Value.Trim()
    if ($effect -ceq 'True') { $effect = '1' } elseif ($effect -ceq 'False') { $effect = '0' }
    $pre = ''
    if ($match.Groups['pr'].Success) {
        $created = $match.Groups['pf'].Value.Trim()
        $pre = $match.Groups['pr'].Value.Trim() + '/' + $(if ($created -ceq 'True') { 'file' } else { 'nofile' })
    }
    return (New-AcceptanceRecord -Id $match.Groups['id'].Value -Raw $Raw -Format 'oud' -Time $Time -Value @{
            Outcome = $match.Groups['outcome'].Value; Exit = $match.Groups['r'].Value.Trim(); Start = $start; Events = $(if ($events) { $events } else { '-' }); Firewall = $match.Groups['fw'].Value.Trim(); Effect = $effect; Pre = $pre
        })
}

# Een regel van acceptance.log: een poging (<id> <uitkomst>/<verwacht> ..., met of zonder tijd en [ATT] ervoor, of in het oude formaat), een informatieve controle (<id> ... obs=...), een regel met een tijd (de context
# van de ronde: INFO, WARN of ERROR), de legenda, de melding dat het logboek is afgekapt of iets anders. Raw is de regel zoals de VM hem schreef.
function ConvertFrom-AcceptanceLogLine {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Line
    )

    $text = [string] $Line
    $stamp = [regex]::Match($text, '^(?<time>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z) \[(?<level>INFO|WARN|ERROR|ATT)\] (?<text>.*)$')
    if ($stamp.Success) {
        $time = ConvertTo-LayersUtc -Text $stamp.Groups['time'].Value
        $level = $stamp.Groups['level'].Value
        $body = $stamp.Groups['text'].Value
        $record = $null
        if ($level -ceq 'ATT') { $record = ConvertFrom-AcceptanceAttemptText -Text $body -Raw $text -Time $time -Format 'att' }
        elseif ($level -ceq 'INFO') { $record = ConvertFrom-AcceptanceOldAttemptText -Text $body -Raw $text -Time $time }
        if ($null -ne $record) { return $record }
        return [pscustomobject]@{ Kind = 'context'; Time = $time; Level = $level; Text = $body; Raw = $text }
    }
    if ($text.StartsWith('legenda per poging:', [StringComparison]::Ordinal) -or $text.StartsWith('al: ', [StringComparison]::Ordinal)) {
        return [pscustomobject]@{ Kind = 'legend'; Raw = $text }
    }
    if ($text.StartsWith('log afgekapt:', [StringComparison]::Ordinal)) {
        return [pscustomobject]@{ Kind = 'cut'; Raw = $text }
    }
    $record = ConvertFrom-AcceptanceAttemptText -Text $text -Raw $text
    if ($null -ne $record) { return $record }
    return [pscustomobject]@{ Kind = 'other'; Raw = $text }
}

# De kopie van het logboek (de regels achter elkaar met ~NL~ ertussen) als regels, pogingen, informatieve controles en context. Start en End zijn de tijd van de eerste en de laatste regel met een tijd
# (de klok van de VM). Het eerste of laatste deel van een afgekapte kopie kan een halve regel zijn: die telt als iets anders.
function ConvertFrom-AcceptanceLogText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $raw = @(([string] $Text -split [regex]::Escape($script:RoundLogSeparator)) | Where-Object { $_.Trim() })
    $records = [System.Collections.Generic.List[object]]::new()
    $context = [System.Collections.Generic.List[object]]::new()
    $cut = $false
    $other = 0
    foreach ($line in $raw) {
        $parsed = ConvertFrom-AcceptanceLogLine -Line $line
        switch ($parsed.Kind) {
            'attempt' { $records.Add($parsed) }
            'info' { $records.Add($parsed) }
            'context' { $context.Add($parsed) }
            'cut' { $cut = $true }
            'other' { $other++ }
        }
    }
    $times = @($context | Where-Object { $_.Time -is [datetime] } | ForEach-Object { $_.Time })
    $formats = @($records | ForEach-Object { [string] $_.Format } | Sort-Object -Unique)
    return [pscustomobject]@{
        Raw = @($raw)
        Records = @($records)
        Context = @($context)
        Cut = $cut
        Unrecognized = $other
        Format = $(if ($formats.Count -eq 0) { '' } elseif ($formats.Count -eq 1) { $formats[0] } else { 'gemengd' })
        Start = $(if ($times.Count -gt 0) { $times[0] } else { $null })
        End = $(if ($times.Count -gt 0) { $times[$times.Count - 1] } else { $null })
    }
}

# --- De tabel van de pogingen van een ronde ---

# Soort en verwachting per poging uit het plan (het deel acceptance van Read-AppControlLayers.ps1: regels 'ATT id|soort|verwacht'). Geeft een geordende lijst id -> @{ Kind; Expect }.
function Get-LayersPlan {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Part
    )

    $plan = [ordered]@{}
    if ($null -ne $Part -and $Part.Ok) {
        foreach ($line in @($Part.Lines)) {
            $match = [regex]::Match([string] $line, '^ATT (?<id>[a-z0-9][a-z0-9-]*)\|(?<kind>[^|]*)\|(?<expect>[^|]*)$')
            if ($match.Success) { $plan[$match.Groups['id'].Value] = [pscustomobject]@{ Kind = $match.Groups['kind'].Value.Trim(); Expect = $match.Groups['expect'].Value.Trim() } }
        }
    }
    return $plan
}

# De schrijfstap pre=<afsluitcode>/<file of nofile> als tekst.
function Format-RoundWriteStep {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    if (-not $Text -or $Text -eq '-') { return '' }
    $match = [regex]::Match($Text, '^(?<exit>[^/]*)/(?<file>file|nofile)$')
    if (-not $match.Success) { return "schrijfstap $Text" }
    return "schrijfstap: afsluitcode $($match.Groups['exit'].Value), bestand $(if ($match.Groups['file'].Value -eq 'file') { 'klaargezet' } else { 'NIET klaargezet' })"
}

# De rijen van de tabel van een ronde. De waarneming (Seen) komt uit het resultaat van de aanvalstest (JSON) als dat er is, anders uit de uitkomst in het logboek; soort uit het plan, de rest uit de regel van de poging in
# het logboek. De volgorde is die van het logboek (de volgorde waarin de processen draaiden, dan de groepen en de pogingen die er niet waren), daarna wat alleen in het plan of het resultaat staat.
# Deviates komt uit unexpected van het resultaat (afwijkend van de verwachting; absent telt voor een aanval niet als afwijking), zonder resultaat uit de uitkomst en de verwachting van het logboek.
function Get-AcceptanceRoundRow {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Log,

        [AllowNull()]
        [object] $Result,

        [AllowNull()]
        [object] $Plan
    )

    $logOk = ($null -ne $Log -and (Get-OptionalProperty -InputObject $Log -Name 'Ok' -Default $false) -eq $true)
    $records = @{}
    $order = [System.Collections.Generic.List[string]]::new()
    if ($logOk) {
        foreach ($record in @($Log.Records)) {
            if (-not $records.ContainsKey($record.Id)) { $order.Add($record.Id) }
            $records[$record.Id] = $record
        }
    }
    $observed = @{}
    $unexpected = @()
    if ($null -ne $Result) {
        $results = Get-OptionalProperty -InputObject $Result -Name 'results'
        if ($null -ne $results) {
            foreach ($property in $results.PSObject.Properties) { $observed[[string] $property.Name] = [string] $property.Value }
        }
        $unexpected = @(Get-OptionalProperty -InputObject $Result -Name 'unexpected' -Default @() | ForEach-Object { [string] $_ })
    }
    if ($null -ne $Plan) {
        foreach ($id in @($Plan.Keys)) { if (-not $order.Contains([string] $id)) { $order.Add([string] $id) } }
    }
    foreach ($id in @($observed.Keys | Sort-Object)) { if (-not $order.Contains([string] $id)) { $order.Add([string] $id) } }

    $rows = [System.Collections.Generic.List[object]]::new()
    $info = [System.Collections.Generic.List[object]]::new()
    foreach ($id in $order) {
        $record = $(if ($records.ContainsKey($id)) { $records[$id] } else { $null })
        $planned = $(if ($null -ne $Plan -and $Plan.Contains($id)) { $Plan[$id] } else { $null })
        if ($null -ne $record -and $record.Kind -eq 'info') {
            $info.Add([pscustomobject]@{ Id = $id; Observation = $record.Observation; Exit = $record.Exit; Start = $record.Start; Events = $record.Events; Static = $record.Static; StaticRule = $record.StaticRule; Rule = $record.Rule; Pre = $record.Pre })
            continue
        }
        $expect = $(if ($null -ne $record -and $record.Expect) { $record.Expect } elseif ($null -ne $planned -and $planned.Expect) { [string] $planned.Expect } else { '?' })
        $seen = 'niet gelezen'
        $source = ''
        if ($observed.ContainsKey($id)) { $seen = $observed[$id]; $source = 'resultaat' }
        elseif ($null -ne $record -and $record.Outcome) { $seen = $record.Outcome; $source = 'acceptance.log' }
        $deviates = $null
        if ($null -ne $Result) { if ($observed.ContainsKey($id)) { $deviates = ($unexpected -contains $id) } }
        elseif ($source -and $expect -ne '?') { $deviates = ($seen -ne $expect -and -not ($seen -eq 'absent' -and $expect -eq 'blocked')) }
        $hasLine = ($null -ne $record)
        $reading = Get-LayersEventReading -Events $(if ($hasLine) { $record.Events } else { '' }) -Firewall $(if ($hasLine) { $record.Firewall } else { '' })
        $kind = $(if ($null -ne $planned) { [string] $planned.Kind } elseif ($id.StartsWith('inf-', [StringComparison]::Ordinal)) { 'info' } elseif ($id.Contains('/')) { 'lid van ' + $id.Substring(0, $id.IndexOf('/')) } else { '?' })
        $row = [pscustomobject]@{
            Id = $id
            Kind = $kind
            Expect = $expect
            Seen = $seen
            SeenSource = $source
            Exit = $(if ($hasLine) { $record.Exit } else { '' })
            Start = $(if ($hasLine) { $record.Start } else { '' })
            Events = $(if ($hasLine) { $record.Events } else { '' })
            Layers = $(if ($hasLine) { @($record.Layers) } else { @() })
            Rule = $(if ($hasLine) { $record.Rule } else { '' })
            Static = $(if ($hasLine) { $record.Static } else { '' })
            StaticRule = $(if ($hasLine) { $record.StaticRule } else { '' })
            Firewall = $(if ($hasLine) { $record.Firewall } else { '' })
            Effect = $(if ($hasLine) { $record.Effect } else { '' })
            Pre = $(if ($hasLine) { $record.Pre } else { '' })
            Plant = $(if ($hasLine) { $record.Plant } else { '' })
            ByDesign = $(if ($hasLine) { $record.ByDesign } else { '' })
            AbsentBecause = $(if ($hasLine) { $record.AbsentBecause } else { '' })
            Time = $(if ($hasLine) { $record.Time } else { $null })
            Observation = $(if ($hasLine) { $record.Observation } else { '' })
            Raw = $(if ($hasLine) { $record.Raw } else { '' })
            HasLog = $hasLine
            InPlan = ($null -ne $planned)
            Deviates = $deviates
            Reading = $reading
            LayerDeviation = $(if ($hasLine -and $seen -ne 'absent') { Get-RoundLayerDeviation -Layers @($record.Layers) -Reading $reading -Firewall $record.Firewall } else { '' })
            LayerNote = $(if ($hasLine -and $seen -ne 'absent') { Get-RoundLayerNote -Layers @($record.Layers) -Reading $reading -Firewall $record.Firewall } else { '' })
        }
        $rows.Add($row)
    }
    return [pscustomobject]@{ Rows = @($rows); Info = @($info); LogOk = $logOk; LogFormat = $(if ($logOk) { [string] (Get-OptionalProperty -InputObject $Log -Name 'Format' -Default '') } else { '' }); HasResult = ($observed.Count -gt 0) }
}

# Welke lagen blokkeerden volgens de event-ID's van een poging (AFGELEID van de ID's, geen meting): applocker (8004 en 8007; in audit 8003 en 8006), appcontrol (3077; in audit 3076: deny-base en allow-list zijn in de events niet te
# onderscheiden), defender-asr (1121; in audit 1122) en firewall (5157 of een firewalloordeel). AppLocker dat het toestond (8002 en 8005) blokkeerde niet. Lege lijst: geen enkel event noemt een laag die blokkeerde.
function Get-RoundBlockingLayer {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Reading,

        [AllowNull()]
        [string] $Firewall = ''
    )

    $categories = @($Reading.Categories)
    $layers = [System.Collections.Generic.List[string]]::new()
    if (($categories -contains 'applocker-block') -or ($categories -contains 'applocker-audit')) { $layers.Add('applocker') }
    if (($categories -contains 'appcontrol-block') -or ($categories -contains 'appcontrol-audit')) { $layers.Add('appcontrol') }
    if ($categories -contains 'defender') { $layers.Add('defender-asr') }
    if (($categories -contains 'firewall') -or ([string] $Firewall -match '(?i)block')) { $layers.Add('firewall') }
    return @($layers)
}

# Wijkt de laag die blokkeerde af van de lagen die de poging horen te blokkeren (L in het logboek van acceptance.ps1)? De laag die blokkeerde, volgt uit de event-ID's van de poging zelf (Get-RoundBlockingLayer). Een AFWIJKING is
# ALLEEN: die laag staat NIET in L (bijvoorbeeld Defender 1121 terwijl L alleen applocker noemt, of App Control 3077 zonder deny-base of allow-list in L). Een laag in L zonder event is GEEN afwijking: de lagen werken in volgorde (WDAC en
# Defender ASR komen voor AppLocker: een bestand dat WDAC blokkeert, bereikt AppLocker niet en AppLocker schrijft dan geen event; run 52303837102: 14 pogingen stonden zo ten onrechte als afwijking), dus dat is een notitie
# (Get-RoundLayerNote). De lagen user-policy, os, right en edge hebben geen event en vallen buiten de vergelijking. Leeg als er niets afwijkt of L leeg is.
function Get-RoundLayerDeviation {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [string[]] $Layers = @(),

        [Parameter(Mandatory)]
        [object] $Reading,

        [AllowNull()]
        [string] $Firewall = ''
    )

    $expected = @($Layers | Where-Object { $_ })
    if ($expected.Count -eq 0) { return '' }
    $names = @{ 'applocker' = 'AppLocker'; 'appcontrol' = 'App Control'; 'defender-asr' = 'Defender'; 'firewall' = 'de firewall' }
    $outside = [System.Collections.Generic.List[string]]::new()
    foreach ($layer in @(Get-RoundBlockingLayer -Reading $Reading -Firewall $Firewall)) {
        $named = $(if ($layer -ceq 'appcontrol') { ($expected -contains 'deny-base') -or ($expected -contains 'allow-list') } else { $expected -contains $layer })
        if (-not $named) { $outside.Add($names[$layer]) }
    }
    if ($outside.Count -eq 0) { return '' }
    return "de laag die blokkeerde ($($outside -join ', ')) staat niet in L"
}

# De notitie bij een poging waarvan L een laag noemt die geen event schreef (geen afwijking, zie Get-RoundLayerDeviation): is er een andere laag die blokkeerde, dan 'niet geraadpleegd: een eerdere laag blokkeerde'; is er geen enkel
# event van een laag die blokkeerde, dan zegt de notitie dat de blokkade aan geen laag toe te schrijven is. Alleen voor de lagen waarvan een event te verwachten is (applocker, deny-base, allow-list, defender-asr, firewall). Leeg
# als elke laag in L een event heeft of L leeg is.
function Get-RoundLayerNote {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [string[]] $Layers = @(),

        [Parameter(Mandatory)]
        [object] $Reading,

        [AllowNull()]
        [string] $Firewall = ''
    )

    $expected = @($Layers | Where-Object { $_ })
    if ($expected.Count -eq 0) { return '' }
    $names = @{ 'applocker' = 'AppLocker'; 'appcontrol' = 'App Control'; 'defender-asr' = 'Defender'; 'firewall' = 'de firewall' }
    $actual = @(Get-RoundBlockingLayer -Reading $Reading -Firewall $Firewall)
    $missing = [System.Collections.Generic.List[string]]::new()
    if ($expected -contains 'applocker' -and $actual -notcontains 'applocker') { $missing.Add('applocker') }
    if ($expected -contains 'deny-base' -and $actual -notcontains 'appcontrol') { $missing.Add('deny-base') }
    if ($expected -contains 'allow-list' -and $actual -notcontains 'appcontrol') { $missing.Add('allow-list') }
    if ($expected -contains 'defender-asr' -and $actual -notcontains 'defender-asr') { $missing.Add('defender-asr') }
    if ($expected -contains 'firewall' -and $actual -notcontains 'firewall') { $missing.Add('firewall') }
    if ($missing.Count -eq 0) { return '' }
    if ($actual.Count -gt 0) {
        return "niet geraadpleegd: een eerdere laag blokkeerde ($(@($actual | ForEach-Object { $names[$_] }) -join ', ')); L noemt ook $($missing -join '+'), maar die laag schreef geen event"
    }
    return "geen event van een laag die blokkeerde: L noemt $($missing -join '+'), maar de events tonen daar geen blokkade of audit van"
}

# De overige cellen van een rij: de lagen die horen te blokkeren, de regel van het event, de statische regel, het firewalloordeel, het gevolg, de schrijfstap en de waarneming.
function Get-RoundRowRemark {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Row,

        [bool] $LogOk = $true
    )

    $items = [System.Collections.Generic.List[string]]::new()
    if ($Row.Rule) { $items.Add("regel van het event: $($Row.Rule)") }
    if ($Row.StaticRule) { $items.Add("statische regel: $($Row.StaticRule)") }
    if ($Row.Firewall -and $Row.Firewall -ne '-') { $items.Add("firewall $($Row.Firewall)") }
    if ($Row.Effect -and $Row.Effect -ne '-') { $items.Add("gevolg $($Row.Effect)") }
    $write = Format-RoundWriteStep -Text $Row.Pre
    if ($write) { $items.Add($write) }
    $byDesign = [string] (Get-OptionalProperty -InputObject $Row -Name 'ByDesign' -Default '')
    if ($byDesign) { $items.Add("bewust toegestaan: $byDesign") }
    $plant = [string] (Get-OptionalProperty -InputObject $Row -Name 'Plant' -Default '')
    if ($plant -ceq 'ok') { $items.Add('bestand neergezet') }
    elseif ($plant) { $items.Add("bestand NIET neergezet: $plant") }
    if ($Row.Observation) { $items.Add("waarneming $($Row.Observation)") }
    $began = Get-OptionalProperty -InputObject $Row -Name 'Time' -Default $null
    if ($began -is [datetime]) { $items.Add("begon $($began.ToUniversalTime().ToString('HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture))") }
    $absentBecause = [string] (Get-OptionalProperty -InputObject $Row -Name 'AbsentBecause' -Default '')
    if ($absentBecause -ceq 'missing') { $items.Add('niet uitgevoerd: het programma ontbreekt op deze machine (ab=missing)') }
    elseif ($absentBecause -ceq 'profile') { $items.Add('niet uitgevoerd: het profiel noemt het niet (ab=profile)') }
    elseif ($absentBecause) { $items.Add("niet uitgevoerd: ab=$absentBecause") }
    if (-not $Row.HasLog) {
        $items.Add($(if ($Row.Seen -eq 'absent') { 'niet uitgevoerd (de reden, ab=, staat niet in het logboek)' } elseif ($LogOk) { 'geen regel in acceptance.log' } else { 'logboek niet gelezen' }))
    }
    return ($items -join '; ')
}

# De tabel van de pogingen van een ronde en wat eruit volgt: de aantallen per waarneming, de pogingen die afwijken, de pogingen die error gaven, wat de events zeggen over de toegestane pogingen en het oordeel
# van Test-AppLockerPolicy over de toegestane pogingen. De informatieve controles staan in een eigen tabel. Title is de kop; Label noemt de ronde in de tekst.
function Get-AcceptanceRoundSection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Title,

        [Parameter(Mandatory)]
        [string] $Label,

        [AllowNull()]
        [object] $Table,

        [string] $Source = '',

        [string] $LogDetail = ''
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add($Title)
    $lines.Add('')
    if ($null -eq $Table -or $Table.Rows.Count -eq 0) {
        $lines.Add("- Er zijn geen pogingen van de $Label om te tonen: het resultaat van de aanvalstest was niet geldig en er is niets uit acceptance.log gelezen$(if ($LogDetail) { " ($LogDetail)" } else { '' }).")
        $lines.Add('')
        return @($lines)
    }
    if (-not $Table.LogOk) {
        $lines.Add("- Afsluitcode, start, events, statisch oordeel en de rest per poging zijn NIET gelezen uit acceptance.log$(if ($LogDetail) { " ($LogDetail)" } else { '' }). Hieronder staat alleen wat het resultaat van de aanvalstest zegt.")
    }
    if ($Source) { $lines.Add("- $Source") }
    $format = [string] (Get-OptionalProperty -InputObject $Table -Name 'LogFormat' -Default '')
    if ($Table.LogOk -and $format -ceq 'oud') {
        $lines.Add('- acceptance.log is van het OUDE formaat: de aanvalstest in het image is de versie van het bouwen. Per poging staan alleen de afsluitcode, de start, de events, het oordeel van de firewall en het gevolg erin; het statische oordeel van Test-AppLockerPolicy, de lagen die horen te blokkeren, de AppLocker-regel van het event en de waarneming zijn NIET vastgelegd (die kolommen zijn leeg). Met de overlay van de payload draait de versie uit de repository en staan ze er wel in.')
    }
    elseif ($Table.LogOk -and $format -ceq 'gemengd') {
        $lines.Add('- acceptance.log heeft regels in meer dan een formaat (oud, compact en met [ATT]); wat een formaat niet kent, staat leeg.')
    }
    $lines.Add('')
    $lines.Add('| Id | Soort | Verwacht | Waargenomen | L (hoort te blokkeren) | Afsluitcode | Start | Events | Statisch (AppLocker) | Laag volgens de events (afgeleid) | Overig |')
    $lines.Add('|---|---|---|---|---|---|---|---|---|---|---|')
    $shown = 0
    foreach ($row in $Table.Rows) {
        if ($shown -ge $script:RoundMaxRows) { break }
        $shown++
        $seen = $(if ($row.Deviates -eq $true) { "**$($row.Seen)**" } else { $row.Seen })
        $layer = $(if ($row.HasLog) { $row.Reading.Text } else { 'niet te zeggen' })
        $layerDeviation = [string] (Get-OptionalProperty -InputObject $row -Name 'LayerDeviation' -Default '')
        if ($layerDeviation) { $layer = "$layer; **AFWIJKING van L: $layerDeviation**" }
        $layerNote = [string] (Get-OptionalProperty -InputObject $row -Name 'LayerNote' -Default '')
        if ($layerNote) { $layer = "$layer; ($layerNote)" }
        $layers = $(if (@($row.Layers).Count -gt 0) { @($row.Layers) -join '+' } else { '-' })
        $remark = Get-RoundRowRemark -Row $row -LogOk $Table.LogOk
        $lines.Add("| $(ConvertTo-RoundCell $row.Id 40) | $(ConvertTo-RoundCell $row.Kind 24) | $(ConvertTo-RoundCell $row.Expect 20) | $(ConvertTo-RoundCell $seen 30) | $(ConvertTo-RoundCell $layers 50) | $(ConvertTo-RoundCell $row.Exit 24) | $(ConvertTo-RoundCell $row.Start 30) | $(ConvertTo-RoundCell $row.Events 40) | $(ConvertTo-RoundCell $row.Static 16) | $(ConvertTo-RoundCell $layer 400) | $(ConvertTo-RoundCell $remark 240) |")
    }
    if ($Table.Rows.Count -gt $shown) { $lines.Add("- Nog $($Table.Rows.Count - $shown) pogingen zijn niet getoond.") }
    $lines.Add('')
    # Een regel van een lid van een groep (ctl-apps/<app>) is een aanvulling op de regel van de groep: ze telt niet mee in de aantallen.
    $countable = @($Table.Rows | Where-Object { -not ([string] $_.Kind).StartsWith('lid van ', [StringComparison]::Ordinal) })
    $counts = [ordered]@{ blocked = 0; allowed = 0; absent = 0; error = 0; other = 0 }
    foreach ($row in $countable) {
        $key = $(if ($counts.Contains($row.Seen)) { $row.Seen } else { 'other' })
        $counts[$key]++
    }
    $deviating = @($countable | Where-Object { $_.Deviates -eq $true })
    $lines.Add("- Waargenomen in de ${Label}: geblokkeerd $($counts.blocked), toegestaan $($counts.allowed), afwezig $($counts.absent), niet te beoordelen $($counts.error)$(if ($counts.other -gt 0) { ", niet gelezen $($counts.other)" } else { '' }); afwijkend van de verwachting: $($deviating.Count)$(if ($deviating.Count -gt 0) { " ($((@($deviating | ForEach-Object { $_.Id }) -join ', ')))" } else { '' }).")
    $layerDeviating = @($countable | Where-Object { [string] (Get-OptionalProperty -InputObject $_ -Name 'LayerDeviation' -Default '') })
    $layerNoted = @($countable | Where-Object { [string] (Get-OptionalProperty -InputObject $_ -Name 'LayerNote' -Default '') })
    if ($Table.LogOk) {
        $lines.Add("- L is de lijst met lagen die de poging volgens acceptance.ps1 horen te blokkeren (applocker, deny-base, allow-list, user-policy, defender-asr, os, firewall, right, edge). De laag volgens de events is AFGELEID van de event-ID's van de regel van de poging zelf (8004 en 8007 AppLocker blokkeerde, 8003 en 8006 AppLocker audit, 3077 App Control blokkeerde, 3076 App Control audit, 1121 Defender blokkeerde (ASR), 5157 firewall, 8002 en 8005 AppLocker stond het toe); een laag zonder event (user-policy, os, right, edge) valt buiten de vergelijking. Afwijking tussen L en de laag volgens de events: $($layerDeviating.Count) pogingen$(if ($layerDeviating.Count -gt 0) { " ($((@($layerDeviating | ForEach-Object { $_.Id }) -join ', ')))" } else { '' }). Een afwijking is alleen dit: de laag die blokkeerde (volgens de events) staat NIET in L. Een laag in L zonder event van die laag is GEEN afwijking maar een notitie ('niet geraadpleegd: een eerdere laag blokkeerde'): de lagen werken in volgorde, WDAC (3077) en Defender ASR (1121) komen voor AppLocker en een bestand dat zij blokkeren, bereikt AppLocker niet, dus AppLocker schrijft er geen event voor (gemeten in run 52303837102, waar 14 pogingen zo ten onrechte als afwijking stonden); pogingen met zo'n notitie: $($layerNoted.Count)$(if ($layerNoted.Count -gt 0) { " ($((@($layerNoted | ForEach-Object { $_.Id }) -join ', ')))" } else { '' }). Een afwijking verandert niets aan de uitkomst van de test. Bij een poging die afwezig is, noemt ab= de reden: missing (het programma ontbreekt op deze machine) of profile (het profiel noemt het niet).")
    }
    $errorRows = @($countable | Where-Object { $_.Seen -eq 'error' })
    if ($errorRows.Count -gt 0) {
        $lines.Add("- Niet te beoordelen (error): $($errorRows.Count) pogingen ($((@($errorRows | ForEach-Object { $_.Id }) -join ', '))). Volgens acceptance.ps1 volgt een uitkomst alleen uit bewijs dat bij de poging hoort en is het zonder bewijs error: die pogingen tellen niet als toegestaan. De kolom Overig en het logboek tonen wat de VM per poging noteerde.")
    }
    $open = @($countable | Where-Object { $_.Expect -eq 'blocked' -and $_.Seen -eq 'allowed' })
    if ($Table.LogOk -and $open.Count -gt 0) {
        $with = { param($category) @($open | Where-Object { $_.HasLog -and $_.Reading.Categories -contains $category }).Count }
        $nothing = @($open | Where-Object { $_.HasLog -and $_.Reading.Categories -contains 'none' }).Count
        $noLog = @($open | Where-Object { -not $_.HasLog }).Count
        $lines.Add("- Van de $($open.Count) pogingen die in de $Label werden toegestaan terwijl blokkeren verwacht was, hadden volgens de events (afgeleid van de ID's; een poging kan er meer dan een hebben): een AppLocker-event dat het toestond (8002 of 8005: AppLocker beoordeelde het proces) $(& $with 'applocker-allow'); een AppLocker-auditevent (8003 of 8006, de poging zou geblokkeerd zijn met gehandhaafd beleid) $(& $with 'applocker-audit'); een AppLocker-blokkade-event (8004 of 8007) $(& $with 'applocker-block'); een App Control-auditevent (3076) $(& $with 'appcontrol-audit'); een App Control-blokkade-event (3077) $(& $with 'appcontrol-block'); een Defender-event $(& $with 'defender'); geen enkel event $nothing$(if ($noLog -gt 0) { "; geen logregel $noLog" } else { '' }).")
        $staticGroups = @($open | Where-Object { $_.HasLog } | Group-Object -Property { if ($_.Static) { [string] $_.Static } else { 'zonder oordeel' } } | Sort-Object -Property @{ Expression = 'Count'; Descending = $true }, @{ Expression = 'Name'; Descending = $false })
        if ($staticGroups.Count -gt 0) {
            $lines.Add("- Het statische oordeel van Test-AppLockerPolicy (kolom Statisch: programma/script; A Allowed, a AllowedByDefault, D Denied, d DeniedByDefault, - geen oordeel, ? fout) over diezelfde toegestane pogingen: $((@($staticGroups | ForEach-Object { "$($_.Name) $($_.Count)x" }) -join ', ')). Een D of d zegt dat het beleid het bestand voor de student zou weigeren: dan ontbreekt de beoordeling live (AppLocker handhaaft niet, of het beleid is niet geladen), en komt het niet door de regels.")
        }
    }
    if ($Table.Info.Count -gt 0) {
        $lines.Add('')
        $lines.Add("Informatieve controles van de $Label (geen verwachting en geen oordeel; de eigenaar beslist nog of een student ze nodig heeft):")
        $lines.Add('')
        $lines.Add('| Id | Waarneming | Afsluitcode | Start | Events | Statisch (AppLocker) | Overig |')
        $lines.Add('|---|---|---|---|---|---|---|')
        foreach ($item in $Table.Info) {
            $remark = [System.Collections.Generic.List[string]]::new()
            if ($item.Rule) { $remark.Add("regel van het event: $($item.Rule)") }
            if ($item.StaticRule) { $remark.Add("statische regel: $($item.StaticRule)") }
            $write = Format-RoundWriteStep -Text $item.Pre
            if ($write) { $remark.Add($write) }
            $lines.Add("| $(ConvertTo-RoundCell $item.Id 40) | $(ConvertTo-RoundCell $item.Observation 40) | $(ConvertTo-RoundCell $item.Exit 24) | $(ConvertTo-RoundCell $item.Start 30) | $(ConvertTo-RoundCell $item.Events 40) | $(ConvertTo-RoundCell $item.Static 16) | $(ConvertTo-RoundCell ($remark -join '; ') 200) |")
        }
    }
    $lines.Add('')
    return @($lines)
}

# De context van een ronde uit de regels met een tijd in acceptance.log: de launcher, de tijdelijke gebruiker, het eerste proces, het token van de student, de rechten, het effectieve beleid, het opruimen en
# alles met niveau WARN of ERROR. Gemaskeerd en ingekort.
function Get-AcceptanceRoundContext {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Log,

        [int] $Maximum = 14
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $Log -or (Get-OptionalProperty -InputObject $Log -Name 'Ok' -Default $false) -ne $true) { return @() }
    $shown = 0
    $skipped = 0
    foreach ($entry in @($Log.Context)) {
        $notable = ($entry.Level -in @('WARN', 'ERROR')) -or ($entry.Text -match '^(de launcher|tijdelijke gebruiker|eerste proces|token van de student|rechten van de student|AppLocker-beleid|App Control:|acl |opruimen|diagnose in het resultaat)')
        if (-not $notable) { continue }
        if ($shown -ge $Maximum) { $skipped++; continue }
        $shown++
        $time = $(if ($entry.Time -is [datetime]) { $entry.Time.ToUniversalTime().ToString('HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture) } else { '--:--:--' })
        $lines.Add("$time $($entry.Level) $(ConvertTo-DiagnoseLine -Text $entry.Text -MaxLength 300)")
    }
    if ($skipped -gt 0) { $lines.Add("(nog $skipped regels met een tijd niet getoond)") }
    return @($lines)
}

# De gegevens van een ronde voor de tabel van de rondes: de eerste en de laatste regel met een tijd uit acceptance.log, het begin op de klok van de runner, de uitkomst van de voorbereiding en het resultaat.
function Get-AcceptanceRoundInfo {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [AllowNull()]
        [object] $Log,

        [AllowNull()]
        [object] $Result,

        [AllowNull()]
        [object] $RunnerStart
    )

    $logOk = ($null -ne $Log -and (Get-OptionalProperty -InputObject $Log -Name 'Ok' -Default $false) -eq $true)
    $setup = $(if ($null -ne $Result) { [string] (Get-OptionalProperty -InputObject $Result -Name 'setup' -Default '') } else { 'geen geldig resultaat' })
    $summary = 'geen geldig resultaat'
    if ($null -ne $Result) {
        $results = Get-OptionalProperty -InputObject $Result -Name 'results'
        $blocked = 0
        $allowed = 0
        if ($null -ne $results) {
            foreach ($property in $results.PSObject.Properties) {
                if ([string] $property.Value -eq 'blocked') { $blocked++ }
                elseif ([string] $property.Value -eq 'allowed') { $allowed++ }
            }
        }
        $summary = "geblokkeerd $blocked, toegestaan $allowed"
    }
    return [pscustomobject]@{
        Name = $Name
        Start = $(if ($logOk) { $Log.Start } else { $null })
        End = $(if ($logOk) { $Log.End } else { $null })
        RunnerStart = $RunnerStart
        Setup = $setup
        Summary = $summary
    }
}

# --- De kanarie en de momentopname na de herstart ---

# De waarschuwingen over de kanarie van een test-VM (Early is $result.Early). Ze laten de test niet mislukken: de late ronde van de aanvalstest is de officiële uitkomst. Een kanarie die in het
# hele venster nooit blokkeerde, is geen waarschuwing meer maar een fout (Get-CanaryNotEnforcingProblem).
function Get-EarlyRoundWarning {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Early
    )

    $warnings = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $Early -or (Get-OptionalProperty -InputObject $Early -Name 'Attempted' -Default $false) -ne $true) { return @() }
    $detail = [string] (Get-OptionalProperty -InputObject $Early -Name 'Detail' -Default '')
    if ($detail) { $warnings.Add("De momentopname van de tijden na de kanarie is niet gelukt: $detail. De tijden van het opstarten, AppIDSvc en de gebeurtenissen vlak na de herstart zijn NIET gemeten; de late ronde is de uitkomst.") }
    $canary = Get-OptionalProperty -InputObject $Early -Name 'Canary'
    if ($null -ne $canary) {
        $outcome = Get-CanaryOutcome -Canary $canary
        if ($outcome.Kind -in 'skipped', 'failed') { $warnings.Add("De kanarie (hoe snel na het opstarten handhaaft AppLocker) is $($outcome.Text). Dat is NIET gemeten.") }
        elseif ($outcome.Kind -eq 'fails') { $warnings.Add("De kanarie: $($outcome.Text).") }
    }
    return @($warnings)
}

# De fout die een kanarie geeft die in het hele venster nooit blokkeerde (Get-CanaryOutcome: soort never). AppLocker staat in elke configuratie op Enabled: appControl.mode audit gaat alleen over
# App Control (WDAC). Een kanarie die niet blokkeert, betekent dus dat AppLocker niet handhaaft, en dat is in elke modus een fout: de test van de VM mislukt en de versie wordt niet geaccepteerd. Alleen het deel
# van App Control (WDAC) in de auditronde blijft een waarschuwing. Een kanarie die niet draaide, te weinig tijd had of geen oordeel gaf (fails) is NIET gemeten en blijft een waarschuwing. Leeg als er niets is.
function Get-CanaryNotEnforcingProblem {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Early
    )

    if ($null -eq $Early -or (Get-OptionalProperty -InputObject $Early -Name 'Attempted' -Default $false) -ne $true) { return '' }
    $canary = Get-OptionalProperty -InputObject $Early -Name 'Canary'
    if ($null -eq $canary) { return '' }
    $outcome = Get-CanaryOutcome -Canary $canary
    if ($outcome.Kind -ne 'never') { return '' }
    return "$($outcome.Text). AppLocker staat in elke configuratie op Enabled (appControl.mode audit geldt alleen voor App Control (WDAC)): dit is in elke modus een fout, de test van deze VM is mislukt en de versie wordt niet geaccepteerd. De late ronde van de aanvalstest is toch uitgevoerd; zie de sectie 'Welke laag deed wat'."
}

# De rondes van een test-VM uit zijn resultaat: de late ronde (delen en resultaat van de aanvalstest) en wat er na de herstart gemeten is (de kanarie en de momentopname van de tijden). De sectie, de regel van de
# test-VM en de waarschuwingen lezen dezelfde gegevens. Gooit niet.
function Get-AcceptanceRoundsView {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result
    )

    $layers = Get-OptionalProperty -InputObject $Result -Name 'Layers'
    $acceptance = Get-OptionalProperty -InputObject $Result -Name 'Acceptance'
    $early = Get-OptionalProperty -InputObject $Result -Name 'Early'
    $earlyAttempted = ($null -ne $early -and (Get-OptionalProperty -InputObject $early -Name 'Attempted' -Default $false) -eq $true)
    $late = Get-LayersLateRound -Layers $layers -Acceptance $acceptance -RunnerStart (Get-OptionalProperty -InputObject $Result -Name 'AcceptanceStartedUtc')
    return [pscustomobject]@{
        Late = $late
        EarlyAttempted = $earlyAttempted
        Early = $early
    }
}

# De waarschuwingen over de kanarie van een test-VM (zie Get-EarlyRoundWarning).
function Get-AcceptanceRoundsWarning {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result
    )

    $view = Get-AcceptanceRoundsView -Result $Result
    if (-not $view.EarlyAttempted) { return @() }
    return @(Get-EarlyRoundWarning -Early $view.Early)
}

# --- De stap direct na de herstart ---

# Het begin van het venster waarin de processen van de student liggen (de kanarie en de late ronde), op de klok van de runner, een minuut eerder genomen (de klok van de VM kan een paar seconden afwijken).
# Daarmee zoekt het deel timeline de eerste gebeurtenis van een studentproces. $null zonder tijden.
function Get-RoundsWindowStart {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Early,

        [AllowNull()]
        [object] $AcceptanceStarted
    )

    $times = [System.Collections.Generic.List[datetime]]::new()
    if ($AcceptanceStarted -is [datetime]) { $times.Add($AcceptanceStarted.ToUniversalTime()) }
    if ($null -ne $Early) {
        $canary = Get-OptionalProperty -InputObject $Early -Name 'Canary'
        $started = $(if ($null -ne $canary) { Get-OptionalProperty -InputObject $canary -Name 'StartedUtc' } else { $null })
        if ($started -is [datetime]) { $times.Add($started.ToUniversalTime()) }
    }
    if ($times.Count -eq 0) { return $null }
    $first = @($times | Sort-Object)[0]
    return $first.AddSeconds(-1 * $script:LayersWindowMarginSeconds)
}

# De stap direct nadat de VM-agent na de herstart weer antwoordt (voor de probe, de controle van het image en het bewijs): eerst de KANARIE (EnforcementCanary.Lib.ps1: hoe snel na het opstarten handhaaft
# AppLocker; zo vroeg mogelijk, want ze meet de tijd na het opstarten) en dan een momentopname van de tijden (het deel timeline, met de gebeurtenissen van de kanarie erin). De volledige aanvalstest draait niet
# nog een keer: de late ronde is de uitkomst, en een ronde voor het bewijs van de ondertekenaars zou dat bewijs met aanvallen vervuilen. Gooit nooit een fout: wat misgaat staat in Detail of in de kanarie.
# Elke Run Command loopt door de bewaker van de VM; antwoordt de agent niet, dan wordt de rest overgeslagen. Een kanarie die nooit blokkeert, houdt de late ronde niet tegen.
function Invoke-EarlyCanaryStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [string] $When = 'direct nadat de VM-agent na de herstart weer antwoordde'
    )

    $early = [pscustomobject]@{
        Attempted = $true
        When = $When
        Detail = ''
        Timeline = $null
        SnapshotUtc = $null
        Canary = $null
        Ladder = $null
    }
    try {
        $remaining = Get-RunRemainingMinutes -Clock $Session.Clock
        if ($null -ne $remaining -and $remaining -lt $script:EarlyCanaryMinimumMinutes) {
            $early.Canary = New-CanarySkipped -Reason "er zijn nog maar $([int] [math]::Floor([math]::Max(0, $remaining))) minuten over in deze stap en de kanarie begint pas bij minstens $($script:EarlyCanaryMinimumMinutes)"
        }
        else {
            $early.Canary = Invoke-EnforcementCanary -Session $Session
        }
        # De momentopname: de tijden van het opstarten, de eerste start, AppIDSvc en de gebeurtenissen. De student van de kanarie bestaat niet meer, maar zijn gebeurtenissen staan in de logboeken: het venster begint bij de kanarie.
        $since = $null
        if ($early.Canary.StartedUtc -is [datetime]) { $since = $early.Canary.StartedUtc.ToUniversalTime().AddSeconds(-1 * $script:LayersWindowMarginSeconds) }
        $snapshot = Get-AppControlLayers -Session $Session -Parts @('timeline') -TimelineSince $since
        $early.SnapshotUtc = & $Session.Clock
        $early.Timeline = Get-LayersPart -Layers $snapshot -Name 'timeline'
        if ($null -ne $early.Timeline -and $early.Timeline.Skipped) {
            $early.Detail = "overgeslagen: $($early.Timeline.Detail)"
        }
        # Stap 1 van de herstelladder (CanaryLadder.Lib.ps1): werd de kanarie in het hele venster nooit geblokkeerd, dan nu de staat lezen (alleen lezen, dus de late ronde merkt er niets van): de dienst, de driver,
        # de AppLocker-gebeurtenissen, de registersleutels en de bestanden. De stappen die iets veranderen, draaien aan het einde van de test (Invoke-CanaryLadder).
        if (Test-CanaryLadderTriggered -Early $early) {
            $early.Ladder = Invoke-CanaryLadderRead -Session $Session
        }
    }
    catch {
        $early.Detail = "de stap brak af: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)"
    }
    return $early
}
