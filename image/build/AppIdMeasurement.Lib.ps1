Set-StrictMode -Version Latest

# De METING van de dienst Application Identity (AppIDSvc) midden in een examen, als experiment van mode test (postBuild.experiment = appid-meting, een regel in de tabel van Experiment.Lib.ps1).
# Aanleiding: de kanarie bewijst alleen de opstart; stopt of crasht AppIDSvc tijdens een examen, dan handhaaft AppLocker niet meer ([BRON, Learn, Configure the Application Identity service] 'Stopping this service
# prevents AppLocker policies from being enforced'). Het ontwerp van de bewaking hangt af van vier dingen die niemand kan afleiden: (1) staat AppLocker open zolang de dienst gestopt is, (2) loopt de handhaving door na
# een herstart van de dienst of is er een venster zonder blokkade, (3) mag een gewone gebruiker de dienst stoppen of starten, (4) werken sc failure en sc failureflag en herstelt de dienst na een crash zelf?
# Het script van de eigenaar van de payload (runcommand\Run-AppIdMeasurement.ps1, image/payload/README.md, 'AppLocker midden in een examen') meet dat op de wegwerp test-VM van een run; deze keten draait het als LAATSTE stap
# van de test (de stappen stoppen en crashen de dienst en zetten de herstelacties: alles wat daarna nog gemeten wordt, zou de uitkomst van de rest vervuilen), toont wat het per stap meldde en laat de test nooit slagen.
# Wat de pipeline doet: (a) Run Command met het script en de voorvoegsels $RiseAppIdStages en $RiseAppIdMaxMinutes (een poging: het script is niet herhaalbaar en duurt ongeveer 12 tot 15 minuten); (b) de kopregel
# RISE-APPID {json} lezen (de tellingen en afsluitcodes; Run Command geeft hoogstens 4096 tekens terug); (c) het resultaatbestand C:\RISE\state\pipeline-appid-measure.txt in stukken van 3000 tekens ophalen en op lengte en
# SHA-256 controleren (Receive-VmChunkedText in AcceptanceRun.Lib.ps1, zoals bij de kanarie); (d) daarna de AppLocker-gebeurtenissen 8001 (het beleid is toegepast) lezen met het deel timeline van
# Read-BootTimeline.ps1 (Read-LayersPart), om te zien wanneer een herstarte dienst het beleid weer toepaste. Alles wat het script of de VM niet gaf, staat als NIET gemeten: het script is nog nooit op een echte VM gedraaid.

$script:AppIdMeasurementScriptName = 'Run-AppIdMeasurement.ps1'
$script:AppIdMeasurementResultPath = 'C:\RISE\state\pipeline-appid-measure.txt'
# De volledige meting van de eigenaar van de payload: twee keer crash, voor en na failure.
$script:AppIdMeasurementStages = 'query,baseline,stopped,restart,crash,failure,crash'
# Het script begint na dit aantal minuten geen nieuwe stap meer (de volledige meting duurt ongeveer 12 tot 15 minuten); de laatste stap kan er dan nog 4 minuten (restart) en het opruimen overheen.
$script:AppIdMeasurementMaxMinutes = 20
# De harde limiet van de Run Command: de tijd hierboven, de laatste stap (hoogstens 240 seconden), het opruimen van het account en een marge.
$script:AppIdMeasurementTimeoutSeconds = 1560
# De stap begint alleen met zoveel minuten over in de teststap: de Run Command, de stukken van het bestand en de tijdlijn.
$script:AppIdMeasurementMinimumMinutes = 32
$script:AppIdMeasurementMaxChars = 20000
$script:AppIdMeasurementLineLength = 400

# De kopregel van Run-AppIdMeasurement.ps1: RISE-APPID {...}. Valid: er is een regel met een JSON-object en action appid-measure. Ok: het script draaide en schreef het resultaat (zo niet, dan staat de reden in Reason, een van
# stages-invalid, language-mode, module-missing, module-not-loaded, launcher-unavailable, user-failed, write-failed of hash-failed, en de tekst in Detail). Facts heeft alle velden van de meting (tellingen, afsluitcodes,
# seconden; -1 is niet te bepalen), schoongemaakt: een getal, een waar of onwaar, of een korte tekst zonder rare tekens. Wat de kopregel niet heeft, ontbreekt in Facts.
function ConvertFrom-AppIdMeasurementOutput {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $document = $null
    foreach ($line in @([string] $Text -split "`r?`n")) {
        $match = [regex]::Match($line, '^RISE-APPID (\{.*\})\s*$')
        if ($match.Success) {
            try { $document = $match.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop } catch { $document = $null }
        }
    }
    $blank = [ordered]@{ Valid = $false; Ok = $false; Reason = ''; Detail = ''; Stages = ''; Facts = $null; Lines = 0; Length = 0; Sha256 = ''; Clipped = $false }
    if ($null -eq $document -or (Get-OptionalProperty -InputObject $document -Name 'action') -ne 'appid-measure') { return [pscustomobject] $blank }
    if ((Get-OptionalProperty -InputObject $document -Name 'ok' -Default $false) -ne $true) {
        $reason = [string] (Get-OptionalProperty -InputObject $document -Name 'reason' -Default '')
        $blank.Valid = $true
        $blank.Reason = $(if ($reason -match '^[a-z-]{1,32}$') { $reason } else { 'onbekend' })
        $blank.Detail = (ConvertTo-DiagnoseLine -Text ([string] (Get-OptionalProperty -InputObject $document -Name 'detail' -Default '')) -MaxLength 200)
        return [pscustomobject] $blank
    }
    $length = [int64] 0
    $lineCount = [int64] 0
    $sha = [string] (Get-OptionalProperty -InputObject $document -Name 'sha256' -Default '')
    $stages = [string] (Get-OptionalProperty -InputObject $document -Name 'stages' -Default '')
    if (-not [int64]::TryParse([string] (Get-OptionalProperty -InputObject $document -Name 'length' -Default ''), [ref] $length) -or $length -lt 0 -or
        -not [int64]::TryParse([string] (Get-OptionalProperty -InputObject $document -Name 'lines' -Default ''), [ref] $lineCount) -or $lineCount -lt 0 -or
        $sha -notmatch '^[0-9a-f]{64}$' -or $stages -notmatch '^[a-z0-9,]{0,100}$') {
        return [pscustomobject] $blank
    }
    $facts = [ordered]@{}
    foreach ($property in @($document.PSObject.Properties)) {
        $key = [string] $property.Name
        if ($key -in 'ok', 'action', 'sha256', 'lines', 'length', 'clipped', 'reason', 'detail') { continue }
        if ($key -notmatch '^[A-Za-z][A-Za-z0-9]{0,40}$') { continue }
        $value = $property.Value
        if ($value -is [bool]) { $facts[$key] = $value }
        elseif ($value -is [int] -or $value -is [long]) { $facts[$key] = [int64] $value }
        elseif ($value -is [string]) { $facts[$key] = (ConvertTo-DiagnoseLine -Text $value -MaxLength 100) }
    }
    $blank.Valid = $true
    $blank.Ok = $true
    $blank.Stages = $stages
    $blank.Facts = [pscustomobject] $facts
    $blank.Lines = [int] [math]::Min($lineCount, [int]::MaxValue)
    $blank.Length = [int] [math]::Min($length, [int]::MaxValue)
    $blank.Sha256 = $sha
    $blank.Clipped = ((Get-OptionalProperty -InputObject $document -Name 'clipped' -Default $false) -eq $true)
    return [pscustomobject] $blank
}

# De tekst van het resultaatbestand: regels met ~NL~ ertussen, in de vormen INFO, SC <label> exit=N uitvoer=..., STAGE <stap> (uitleg) en STAGE <stap> pogingen=N ... (de samenvatting van een stap), POGING N stap=... t=...
# en EINDE. Geeft alle regels (gemaskeerd, ASCII, ingekort), de regels zonder de pogingen (voor het blok in de samenvatting), de SC-antwoorden per label, de samenvattingen per stap, de pogingen als rijen en het begin van de
# meting (de klok van de VM, uit de eerste regel INFO). Een regel die geen van die vormen heeft, staat in Other. De velden van een samenvatting zijn tekst; een getal is een getal.
function ConvertFrom-AppIdMeasurementText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $all = [System.Collections.Generic.List[string]]::new()
    $plain = [System.Collections.Generic.List[string]]::new()
    $sc = [ordered]@{}
    $stages = [System.Collections.Generic.List[object]]::new()
    $attempts = [System.Collections.Generic.List[object]]::new()
    $info = [System.Collections.Generic.List[string]]::new()
    $other = [System.Collections.Generic.List[string]]::new()
    $begin = $null
    $end = ''
    foreach ($raw in @(([string] $Text -split [regex]::Escape('~NL~')) | Where-Object { $_.Trim() })) {
        $line = ConvertTo-DiagnoseLine -Text $raw -MaxLength $script:AppIdMeasurementLineLength
        $all.Add($line)
        $match = [regex]::Match($line, '^POGING (?<n>[0-9]+) stap=(?<stage>\S+) t=(?<t>-?[0-9]+) dienst=(?<state>\S+) pid=(?<pid>-?[0-9]+) uitkomst=(?<verdict>\S+)(?: (?<detail>.*))?$')
        if ($match.Success) {
            $attempts.Add([pscustomobject]@{ Number = [int] $match.Groups['n'].Value; Stage = $match.Groups['stage'].Value; Seconds = [int] $match.Groups['t'].Value; State = $match.Groups['state'].Value; Verdict = $match.Groups['verdict'].Value; Detail = $match.Groups['detail'].Value })
            continue
        }
        $plain.Add($line)
        $match = [regex]::Match($line, '^SC (?<label>\S+) exit=(?<exit>-?[0-9]+) uitvoer=(?<text>.*)$')
        if ($match.Success) {
            $sc[$match.Groups['label'].Value] = [pscustomobject]@{ Exit = [int] $match.Groups['exit'].Value; Text = $match.Groups['text'].Value }
            continue
        }
        if ($line.StartsWith('STAGE ', [StringComparison]::Ordinal) -and $line -match ' pogingen=') {
            $name = [regex]::Match($line, '^STAGE (\S+) ').Groups[1].Value
            $fields = [ordered]@{}
            foreach ($pair in [regex]::Matches($line, ' (?<k>[a-z-]+)=(?<v>\S+)')) { $fields[$pair.Groups['k'].Value] = $pair.Groups['v'].Value }
            $stages.Add([pscustomobject]@{ Name = $name; Fields = [pscustomobject] $fields })
            continue
        }
        if ($line.StartsWith('INFO ', [StringComparison]::Ordinal)) {
            $info.Add($line.Substring(5))
            if ($null -eq $begin) {
                $time = [regex]::Match($line, '^INFO nu=(?<t>[0-9T:Z-]+) ')
                if ($time.Success) { $begin = ConvertTo-LayersUtc -Text $time.Groups['t'].Value }
            }
            continue
        }
        if ($line.StartsWith('EINDE ', [StringComparison]::Ordinal)) { $end = $line.Substring(6); continue }
        if (-not $line.StartsWith('STAGE ', [StringComparison]::Ordinal)) { $other.Add($line) }
    }
    return [pscustomobject]@{ All = @($all); Lines = @($plain); Sc = [pscustomobject] $sc; Stages = @($stages); Attempts = @($attempts); Info = @($info); Begin = $begin; End = $end; Other = @($other) }
}

# De meting draaien en het resultaat ophalen (de Run-haak van het experiment appid-meting in de tabel van Experiment.Lib.ps1). Geeft altijd een object in de vorm van Invoke-AppIdExperiment, met extra velden: Ok zegt of het
# script draaide en zijn kopregel klopt (Detail zegt waarom niet), Data zijn de velden van de kopregel (Facts), Measurement het gelezen resultaatbestand en FileProblem waarom het bestand NIET volledig is opgehaald (de
# kopregel telt dan nog wel: het effect is dan DEELS). Skipped is waar als er te weinig tijd was of als de bewaker van de VM opgaf (de agent antwoordt niet): dan is er niets (verder) aangeroepen. Timeline is het
# deel timeline van na de meting (AppLocker 8001) en Begin het begin van de meting op de klok van de VM. Gooit niet.
function Invoke-AppIdMeasurement {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [string] $Name
    )

    $state = [pscustomobject]@{
        Name = $Name; Attempted = $true; Ok = $false; Skipped = $false; Detail = ''; Data = $null; Lines = @(); Truncated = $false
        StartedUtc = $null; FinishedUtc = $null; Seconds = 0
        Measurement = $null; Timeline = $null; Chunks = 0; FileProblem = ''; Begin = $null
    }
    try {
        $state.StartedUtc = & $Session.Clock
        $remaining = Get-RunRemainingMinutes -Clock $Session.Clock
        if ($null -ne $remaining -and $remaining -lt $script:AppIdMeasurementMinimumMinutes) {
            $state.Skipped = $true
            $state.Detail = "er zijn nog maar $([int] [math]::Floor([math]::Max(0, $remaining))) minuten over in deze stap en de meting begint pas bij minstens $($script:AppIdMeasurementMinimumMinutes)"
            return $state
        }
        $text = "`$RiseAppIdStages = '$($script:AppIdMeasurementStages)'`n`$RiseAppIdMaxMinutes = $($script:AppIdMeasurementMaxMinutes)`n" + (Get-LayersScriptText -Name $script:AppIdMeasurementScriptName)
        $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
            -ScriptText $text -Description 'meting van de dienst Application Identity midden in een examen' -TimeoutSeconds $script:AppIdMeasurementTimeoutSeconds
        $state.FinishedUtc = & $Session.Clock
        if (-not $run.Success) {
            $state.Skipped = [bool] (Get-OptionalProperty -InputObject $run -Name 'Skipped' -Default $false)
            $state.Detail = "de Run Command mislukte: $($run.Detail)"
            return $state
        }
        $head = ConvertFrom-AppIdMeasurementOutput -Text $run.StdOut
        if (-not $head.Valid) {
            $state.Detail = "de VM gaf geen kopregel van de meting terug: Run-AppIdMeasurement.ps1 draaide niet of Run Command heeft de uitvoer afgekapt (uitvoer: $(Get-OutputShape -Text $run.StdOut); de tekst zelf wordt niet getoond)"
            return $state
        }
        if (-not $head.Ok) {
            $why = switch ($head.Reason) {
                'stages-invalid' { 'de stappen die de pipeline vroeg, zijn voor het script onbekend' }
                'language-mode' { 'de sessie draait niet in FullLanguage (de launcher heeft Add-Type nodig; onder gehandhaafde applicatiecontrole draait een script in Constrained Language Mode)' }
                'module-missing' { 'C:\RISE\bin\lib\RiseLaunch.psm1 ontbreekt op de VM' }
                'module-not-loaded' { 'de launcher (RiseLaunch.psm1) laadde niet' }
                'launcher-unavailable' { 'de launcher is niet bruikbaar (Add-Type)' }
                'user-failed' { 'het tijdelijke studentaccount kon niet worden gemaakt' }
                'write-failed' { 'het resultaat kon niet naar C:\RISE\state worden geschreven' }
                'hash-failed' { 'de controlesom van het resultaat kon op de VM niet worden berekend' }
                default { "reden: $($head.Reason)" }
            }
            $state.Detail = "de meting draaide niet op de VM: $why$(if ($head.Detail -and $why.IndexOf($head.Detail, [StringComparison]::OrdinalIgnoreCase) -lt 0) { " ($($head.Detail))" } else { '' })"
            return $state
        }
        $state.Ok = $true
        $state.Data = $head.Facts
        if ($head.Clipped) { $state.FileProblem = 'het resultaat op de VM was langer dan het maximum van het script: het bestand is afgekapt' }
        elseif ($head.Length -gt $script:AppIdMeasurementMaxChars) { $state.FileProblem = "het resultaatbestand is $($head.Length) tekens lang; de pipeline leest hoogstens $($script:AppIdMeasurementMaxChars)" }
        else {
            $receipt = $(if ($head.Length -eq 0) { New-AcceptanceReceipt -Text '' -Chunks 0 -Header $head } else { Receive-VmChunkedText -Session $Session -Header $head -Path $script:AppIdMeasurementResultPath -What 'de meting van AppIDSvc' })
            $state.Chunks = [int] $receipt.Chunks
            if (-not $receipt.Ok) { $state.FileProblem = [string] $receipt.Problem }
            else {
                $state.Measurement = ConvertFrom-AppIdMeasurementText -Text ([string] $receipt.Text)
                $state.Lines = @($state.Measurement.Lines)
                $state.Begin = $state.Measurement.Begin
            }
        }
        # De gebeurtenissen 8001 (het AppLocker-beleid is toegepast) van na de meting: wanneer een herstarte dienst het beleid weer toepaste. Een deel dat niet te lezen is, laat de meting staan.
        $since = $(if ($state.Begin -is [datetime]) { $state.Begin } else { $state.StartedUtc })
        $state.Timeline = Read-LayersPart -Session $Session -Part 'timeline' -Since $since
    }
    catch {
        $state.Ok = $false
        $state.Detail = "de meting brak af: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)"
    }
    finally {
        if ($null -eq $state.FinishedUtc) { $state.FinishedUtc = & $Session.Clock }
        if ($state.StartedUtc -is [datetime] -and $state.FinishedUtc -is [datetime]) { $state.Seconds = [int] ($state.FinishedUtc - $state.StartedUtc).TotalSeconds }
    }
    return $state
}

# Een veld van de kopregel, of $null als het script het niet meldde (de stap draaide niet).
function Get-AppIdFact {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Data,

        [Parameter(Mandatory)]
        [string] $Name
    )

    return (Get-OptionalProperty -InputObject $Data -Name $Name -Default $null)
}

function Test-AppIdStageDone {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Data,

        [Parameter(Mandatory)]
        [string] $Stage
    )

    return (@(([string] (Get-AppIdFact -Data $Data -Name 'stages') -split ',') | Where-Object { $_ -ceq $Stage }).Count -gt 0)
}

# Seconden uit de kopregel: -1 (of niets) is 'niet te bepalen'.
function Format-AppIdSeconds {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Value,

        [string] $Unknown = 'niet te bepalen'
    )

    $number = [int64] 0
    if ($null -ne $Value -and [int64]::TryParse([string] $Value, [ref] $number) -and $number -ge 0) { return "$number s" }
    return $Unknown
}

# De getallen van een stap met pogingen: het aantal pogingen en hoeveel geblokkeerd, toegestaan en mislukt waren (NIET gemeten als de stap niet draaide).
function Get-AppIdWatch {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Data,

        [Parameter(Mandatory)]
        [string] $Prefix,

        [string] $Stage = ''
    )

    $get = { param([string] $Name) $v = Get-AppIdFact -Data $Data -Name ($Prefix + $Name); if ($null -eq $v) { -1 } else { [int64] $v } }
    return [pscustomobject]@{
        Attempts = (& $get 'Attempts'); Blocked = (& $get 'Blocked'); Allowed = (& $get 'Allowed'); Failed = (& $get 'Failed')
        FirstBlock = (& $get 'FirstBlock'); LastAllowed = (& $get 'LastAllowed')
    }
}

# De antwoorden van de meting als korte zinnen (Short) en als langere zinnen voor de tabel (Long), per onderwerp: Baseline, Stopped, Restart, Rights, Failure, Crash1, Crash2, Service en Policy8001. Alleen wat de kopregel en
# het bestand zeggen; wat de VM niet meldde, staat als NIET gemeten.
function Get-AppIdMeasurementAnswer {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Experiment
    )

    $data = Get-OptionalProperty -InputObject $Experiment -Name 'Data' -Default $null
    $measurement = Get-OptionalProperty -InputObject $Experiment -Name 'Measurement' -Default $null
    $answers = [ordered]@{}
    $notRun = { param([string] $Stage) "NIET gemeten: de stap $Stage is niet gedraaid" }
    $counts = { param($Watch) "$($Watch.Attempts) pogingen: $($Watch.Blocked) geblokkeerd, $($Watch.Allowed) toegestaan, $($Watch.Failed) mislukt" }

    # De basislijn: blokkeert AppLocker de student nu?
    if (Test-AppIdStageDone -Data $data -Stage 'baseline') {
        $word = [string] (Get-AppIdFact -Data $data -Name 'baseline')
        $tries = [int64] (Get-OptionalProperty -InputObject $data -Name 'baselineAttempts' -Default 0)
        $text = switch ($word) {
            'blocked' { "AppLocker blokkeert de student nu (poging $tries was geblokkeerd): de stappen die de dienst aanraken zijn dan zinvol" }
            'allowed' { "AppLocker blokkeert de student NIET ($tries pogingen toegestaan): AppLocker handhaaft nu niet, dus de stappen die de dienst aanraken zijn overgeslagen" }
            default { "NIET te beoordelen: de starten van de student mislukten met een andere fout dan 1260 ($tries pogingen)" }
        }
        $answers['Baseline'] = [pscustomobject]@{ Short = "basislijn: $word"; Long = $text }
    }
    else { $answers['Baseline'] = [pscustomobject]@{ Short = 'basislijn: NIET gemeten'; Long = (& $notRun 'baseline') } }

    # Vraag 1: staat AppLocker open zolang de dienst gestopt is?
    if (Test-AppIdStageDone -Data $data -Stage 'stopped') {
        $stopExit = Get-AppIdFact -Data $data -Name 'stopExit'
        if ((Get-AppIdFact -Data $data -Name 'stopReached') -ne $true) {
            $text = "NIET te beoordelen: de dienst stopte niet (sc stop gaf afsluitcode $stopExit); zonder stop is er niets te observeren"
            $answers['Stopped'] = [pscustomobject]@{ Short = "gestopte dienst: NIET gemeten (sc stop gaf afsluitcode $stopExit)"; Long = $text }
        }
        else {
            $watch = Get-AppIdWatch -Data $data -Prefix 'stopped'
            $verdict = 'NIET te beoordelen (alle pogingen mislukten)'
            $word = 'NIET gemeten'
            if ($watch.Allowed -gt 0 -and $watch.Blocked -eq 0) { $word = 'OPEN'; $verdict = 'OPEN: AppLocker blokkeert niets zolang de dienst gestopt is (alle pogingen lukten)' }
            elseif ($watch.Blocked -gt 0 -and $watch.Allowed -eq 0) { $word = 'DICHT'; $verdict = 'DICHT: AppLocker blokkeert ook zonder de dienst (het stuurprogramma beoordeelt door met het geladen beleid)' }
            elseif ($watch.Blocked -gt 0 -and $watch.Allowed -gt 0) { $word = 'GEMENGD'; $verdict = 'GEMENGD: een deel van de pogingen werd geblokkeerd en een deel toegestaan' }
            $answers['Stopped'] = [pscustomobject]@{ Short = "gestopte dienst: $word ($(& $counts $watch))"; Long = "sc stop gaf afsluitcode $stopExit; $(& $counts $watch); $verdict" }
        }
    }
    else { $answers['Stopped'] = [pscustomobject]@{ Short = 'gestopte dienst: NIET gemeten'; Long = (& $notRun 'stopped') } }

    # Vraag 2: loopt de handhaving door na een herstart van de dienst?
    if (Test-AppIdStageDone -Data $data -Stage 'restart') {
        $startExit = Get-AppIdFact -Data $data -Name 'startExit'
        $running = Format-AppIdSeconds -Value (Get-AppIdFact -Data $data -Name 'startRunningAfter') -Unknown 'niet vastgesteld'
        $watch = Get-AppIdWatch -Data $data -Prefix 'restart'
        $first = Format-AppIdSeconds -Value $watch.FirstBlock -Unknown 'nooit'
        $last = Format-AppIdSeconds -Value $watch.LastAllowed -Unknown 'nooit'
        $window = 'NIET te beoordelen (alle pogingen mislukten)'
        $short = 'NIET gemeten'
        if ($watch.Allowed -gt 0 -and $watch.Blocked -gt 0) { $short = "venster zonder blokkade, eerste blokkade na $first"; $window = "er was een VENSTER zonder blokkade: de laatste toegestane poging was na $last, de eerste blokkade na $first (de dienst draaide na $running)" }
        elseif ($watch.Allowed -gt 0) { $short = 'blokkade niet terug'; $window = "de blokkade kwam NIET terug: alle $($watch.Allowed) pogingen werden toegestaan, tot $last na het starten (de dienst draaide na $running)" }
        elseif ($watch.Blocked -gt 0) { $short = 'handhaving direct terug'; $window = "de handhaving was direct terug: geen enkele poging werd toegestaan (de dienst draaide na $running)" }
        $answers['Restart'] = [pscustomobject]@{ Short = "herstart: $short ($(& $counts $watch))"; Long = "sc start gaf afsluitcode $startExit; $(& $counts $watch); $window" }
    }
    else { $answers['Restart'] = [pscustomobject]@{ Short = 'herstart: NIET gemeten'; Long = (& $notRun 'restart') } }

    # Vraag 3: mogen gewone gebruikers de dienst stoppen of starten?
    if (Test-AppIdStageDone -Data $data -Stage 'query') {
        $stop = Get-AppIdFact -Data $data -Name 'studentStop'
        $start = Get-AppIdFact -Data $data -Name 'studentStart'
        $yesNo = { param($v) if ($v -eq $true) { 'JA' } elseif ($v -eq $false) { 'nee' } else { 'NIET gemeten' } }
        $sdshow = @($(if ($null -ne $measurement) { @($measurement.Info) } else { @() }) | Where-Object { $_ -like 'sdshow:*' } | Select-Object -First 1)
        $process = [string] (Get-AppIdFact -Data $data -Name 'process')
        $processText = switch ($process) { 'alleen' { 'alleen van appidsvc' } 'gedeeld' { 'GEDEELD met een andere dienst (een crash raakt dan meer)' } default { 'NIET vastgesteld' } }
        $answers['Rights'] = [pscustomobject]@{
            Short = "gewone gebruiker mag stoppen: $(& $yesNo $stop), starten: $(& $yesNo $start)"
            Long = "een gewone gebruiker mag de dienst stoppen: $(& $yesNo $stop), starten: $(& $yesNo $start)$(if ($sdshow.Count -gt 0) { " ($($sdshow[0]))" }); het proces van appidsvc is $processText"
        }
    }
    else { $answers['Rights'] = [pscustomobject]@{ Short = 'rechten: NIET gemeten'; Long = (& $notRun 'query') } }

    # Vraag 4: de herstelacties (sc failure) en een crash.
    if (Test-AppIdStageDone -Data $data -Stage 'failure') {
        $set = Get-AppIdFact -Data $data -Name 'failureSetExit'
        $flag = Get-AppIdFact -Data $data -Name 'failureFlagExit'
        $after = $(if ($null -ne $measurement -and $null -ne $measurement.Sc.PSObject.Properties['qfailure-na']) { [string] $measurement.Sc.PSObject.Properties['qfailure-na'].Value.Text } else { '' })
        $afterFlag = $(if ($null -ne $measurement -and $null -ne $measurement.Sc.PSObject.Properties['qfailureflag-na']) { [string] $measurement.Sc.PSObject.Properties['qfailureflag-na'].Value.Text } else { '' })
        $resetMatch = [regex]::Match($after, 'RESET_PERIOD \(in seconds\)\s*:\s*(?<n>\d+)')
        $actionsMatch = [regex]::Match($after, 'FAILURE_ACTIONS\s*:\s*(?<a>.+)$')
        $flagMatch = [regex]::Match($afterFlag, 'NONCRASH_FAILURES\s*:\s*(?<f>\w+)')
        $readBack = $(if ($actionsMatch.Success) { "teruggelezen: acties $($actionsMatch.Groups['a'].Value.Trim())$(if ($resetMatch.Success) { ", de teller wordt na $($resetMatch.Groups['n'].Value) s gewist" })" } elseif ($after) { "teruggelezen: $after" } else { 'teruggelezen: NIET gemeten (het bestand is niet opgehaald)' })
        $flagText = $(if ($flagMatch.Success) { "; vlag voor een stop met een afsluitcode anders dan 0: $($flagMatch.Groups['f'].Value)" } elseif ($afterFlag) { "; vlag: $afterFlag" } else { '' })
        $answers['Failure'] = [pscustomobject]@{
            Short = "sc failure afsluitcode $set, sc failureflag afsluitcode $flag"
            Long = "sc failure gaf afsluitcode $set en sc failureflag afsluitcode $flag; $readBack$flagText"
        }
    }
    else { $answers['Failure'] = [pscustomobject]@{ Short = 'herstelacties: NIET gemeten'; Long = (& $notRun 'failure') } }
    foreach ($index in 1, 2) {
        $prefix = "c$index"
        $kill = [string] (Get-AppIdFact -Data $data -Name ($prefix + 'Kill'))
        $label = "crash $index"
        if (-not $kill) { $answers["Crash$index"] = [pscustomobject]@{ Short = "${label}: NIET gemeten"; Long = "NIET gemeten: de stap crash is $index keer niet gedraaid" }; continue }
        $exit = Get-AppIdFact -Data $data -Name ($prefix + 'Exit')
        $text = switch ($kill) {
            'denied' { "taskkill werd GEWEIGERD (afsluitcode $exit): een crash is niet na te bootsen, het beschermde proces laat zich niet stoppen" }
            'skipped' { 'niet gestopt: de dienst draaide niet of het proces is niet alleen van appidsvc' }
            default {
                $recovered = Format-AppIdSeconds -Value (Get-AppIdFact -Data $data -Name ($prefix + 'Recovered')) -Unknown 'NIET zelf hersteld'
                $manual = (Get-AppIdFact -Data $data -Name ($prefix + 'Manual')) -eq $true
                $blocked = Get-AppIdFact -Data $data -Name ($prefix + 'Blocked')
                $allowed = Get-AppIdFact -Data $data -Name ($prefix + 'Allowed')
                "het proces is gestopt (afsluitcode $exit); de dienst draaide weer na $recovered$(if ($manual) { ' (het script moest hem met de hand starten)' }); in de pogingen daarna: $blocked geblokkeerd, $allowed toegestaan"
            }
        }
        $answers["Crash$index"] = [pscustomobject]@{ Short = "${label}: $kill"; Long = $text }
    }

    # De dienst en het stuurprogramma uit de stap query.
    $sc = $(if ($null -ne $measurement) { $measurement.Sc } else { $null })
    $scText = { param([string] $Label) if ($null -ne $sc -and $null -ne $sc.PSObject.Properties[$Label]) { [string] $sc.PSObject.Properties[$Label].Value.Text } else { '' } }
    $word = { param([string] $Text, [string] $Key) $m = [regex]::Match($Text, $Key + '\s*:\s*\d+\s+([A-Z_]+)'); if ($m.Success) { $m.Groups[1].Value } else { '' } }
    $serviceState = & $word (& $scText 'queryex') 'STATE'
    if (-not $serviceState) { $serviceState = & $word (& $scText 'query') 'STATE' }
    $startType = & $word (& $scText 'qc') 'START_TYPE'
    $driverState = & $word (& $scText 'query-appid-driver') 'STATE'
    if (Test-AppIdStageDone -Data $data -Stage 'query') {
        $answers['Service'] = [pscustomobject]@{
            Short = "dienst $(if ($serviceState) { $serviceState } else { 'NIET gelezen' }), stuurprogramma appid $(if ($driverState) { $driverState } else { 'NIET gelezen' })"
            Long = "de dienst appidsvc: $(if ($serviceState) { $serviceState } else { 'NIET gelezen' }), starttype $(if ($startType) { $startType } else { 'NIET gelezen' }); het stuurprogramma appid: $(if ($driverState) { $driverState } else { 'NIET gelezen' })$(if ($null -eq $measurement) { ' (het bestand van de meting is niet opgehaald)' })"
        }
    }
    else { $answers['Service'] = [pscustomobject]@{ Short = 'dienst en stuurprogramma: NIET gemeten'; Long = (& $notRun 'query') } }

    # De gebeurtenissen 8001 van na de begin van de meting (de klok van de VM).
    $timeline = Get-OptionalProperty -InputObject $Experiment -Name 'Timeline' -Default $null
    $begin = Get-OptionalProperty -InputObject $Experiment -Name 'Begin' -Default $null
    if ($null -eq $timeline) { $answers['Policy8001'] = [pscustomobject]@{ Short = '8001: NIET gelezen'; Long = 'NIET gelezen: de tijdlijn van na de meting is niet opgehaald' } }
    elseif ((Get-OptionalProperty -InputObject $timeline -Name 'Ok' -Default $false) -ne $true) { $answers['Policy8001'] = [pscustomobject]@{ Short = '8001: NIET gelezen'; Long = "NIET gelezen: $(Get-OptionalProperty -InputObject $timeline -Name 'Detail' -Default 'de tijdlijn is niet gelezen')" } }
    else {
        $times = [System.Collections.Generic.List[datetime]]::new()
        $seen = $false
        foreach ($line in @(Get-OptionalProperty -InputObject $timeline -Name 'Lines' -Default @())) {
            $match = [regex]::Match([string] $line, '^POLICY log=EXE and DLL id=8001 aantal=[0-9]+ tijden=(?<t>\S+)')
            if (-not $match.Success) { continue }
            $seen = $true
            foreach ($item in @($match.Groups['t'].Value -split ',')) {
                $time = ConvertTo-LayersUtc -Text $item
                if ($time -is [datetime]) { $times.Add($time) }
            }
        }
        if (-not $seen) { $answers['Policy8001'] = [pscustomobject]@{ Short = '8001: NIET gelezen'; Long = 'NIET gelezen: de tijdlijn had geen regel over de gebeurtenissen 8001 van het logboek EXE and DLL' } }
        else {
            $inWindow = @($times | Where-Object { $begin -isnot [datetime] -or $_ -ge $begin } | Sort-Object)
            $text = $(if ($begin -is [datetime]) { "van na het begin van de meting ($(Format-LayersTime -Time $begin), klok van de VM)" } else { 'zonder het begin van de meting: alle gelezen gebeurtenissen' })
            $offsets = @($inWindow | ForEach-Object { if ($begin -is [datetime]) { "+$([int] ($_ - $begin).TotalSeconds) s" } else { Format-LayersTime -Time $_ } })
            $answers['Policy8001'] = [pscustomobject]@{
                Short = "8001: $($inWindow.Count) keer tijdens de meting"
                Long = $(if ($inWindow.Count -eq 0) { "geen gebeurtenis 8001 ${text}: een herstarte dienst paste het beleid in deze meting NIET (opnieuw) toe, of het logboek geeft het niet" } else { "$($inWindow.Count) keer 8001 (het beleid is toegepast) $text, na: $($offsets -join ', ')" })
            }
        }
    }
    return $answers
}

# Deed de meting wat ze moest doen? applied (alle gevraagde stappen draaiden en het bestand is volledig opgehaald), partial (een stap is overgeslagen, bijvoorbeeld omdat de basislijn geen blokkade gaf of de tijdslimiet van het
# script om was, of het bestand is niet volledig opgehaald). De haak Effect van de tabel.
function Get-AppIdMeasurementEffect {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Data,

        [AllowNull()]
        [object] $Experiment = $null
    )

    $requested = @($script:AppIdMeasurementStages -split ',')
    $done = @(([string] (Get-AppIdFact -Data $Data -Name 'stages') -split ',') | Where-Object { $_ })
    if ($done.Count -lt $requested.Count) { return 'partial' }
    if ([string] (Get-OptionalProperty -InputObject $Experiment -Name 'FileProblem' -Default '') -ne '') { return 'partial' }
    return 'applied'
}

# De uitkomst in een zin: de korte antwoorden. De haak Outcome van de tabel.
function Get-AppIdMeasurementOutcome {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Effect,

        [AllowNull()]
        [object] $Data,

        [AllowNull()]
        [object] $Experiment = $null
    )

    $answers = Get-AppIdMeasurementAnswer -Experiment $Experiment
    $parts = @($answers['Baseline'].Short, $answers['Stopped'].Short, $answers['Restart'].Short, $answers['Rights'].Short, $answers['Failure'].Short, $answers['Crash1'].Short, $answers['Crash2'].Short, $answers['Policy8001'].Short)
    $seconds = [int] (Get-OptionalProperty -InputObject $Experiment -Name 'Seconds' -Default 0)
    $file = [string] (Get-OptionalProperty -InputObject $Experiment -Name 'FileProblem' -Default '')
    if ($Effect -eq 'applied') { return "uitgevoerd in $seconds s (stappen $(Get-AppIdFact -Data $Data -Name 'stages')): $($parts -join '; ')" }
    $done = [string] (Get-AppIdFact -Data $Data -Name 'stages')
    $why = $(if ($file) { "het bestand van de meting is niet volledig opgehaald ($file)" } else { "niet alle gevraagde stappen draaiden (gedraaid: $done; gevraagd: $($script:AppIdMeasurementStages)); de reden staat in de regels van het script" })
    return "DEELS: $why; $($parts -join '; ')"
}

# Wat de meting beantwoordde, naast elkaar: de vier vragen van de eigenaar van de payload. De haak Compare van de tabel: er is geen verwachting en dus geen oordeel over een overeenkomst.
function Get-AppIdMeasurementCompare {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result,

        [AllowNull()]
        [object] $Pattern = $null
    )

    $experiment = Get-OptionalProperty -InputObject $Result -Name 'Experiment' -Default $null
    $answers = Get-AppIdMeasurementAnswer -Experiment $experiment
    $measured = "(1) $($answers['Stopped'].Short); (2) $($answers['Restart'].Short); (3) $($answers['Rights'].Short); (4) $($answers['Failure'].Short), $($answers['Crash1'].Short), $($answers['Crash2'].Short)."
    return @{
        Measured = $measured
        Checks = @()
        Verdict = 'er is geen verwachting en dus geen oordeel: dit zijn de antwoorden op de vier vragen van de eigenaar van de payload (zie image/payload/README.md); een meting op een VM zegt niets over een andere VM, en wat niet gemeten is, staat als NIET gemeten'
    }
}

# De tabel van de sectie: per stap wat het script meldde, de regels van het script in een blok (zonder de pogingen) en de pogingen in een uitklapblok. De haak Section van de tabel. Cellen bevatten geen | en geen backtick.
function Get-AppIdMeasurementSection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result,

        [AllowNull()]
        [object] $Experiment
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $Experiment -or (Get-OptionalProperty -InputObject $Experiment -Name 'Ok' -Default $false) -ne $true) { return @() }
    $answers = Get-AppIdMeasurementAnswer -Experiment $Experiment
    $cell = { param([string] $Text) (ConvertTo-DiagnoseLine -Text $Text -MaxLength 700).Replace('|', '/') }
    $file = [string] (Get-OptionalProperty -InputObject $Experiment -Name 'FileProblem' -Default '')
    $lines.Add('')
    $lines.Add('| Stap | Wat het script meldde |')
    $lines.Add('|---|---|')
    $add = { param([string] $Step, [string] $Text) $lines.Add("| $(& $cell $Step) | $(& $cell $Text) |") }
    & $add 'query: de dienst en het stuurprogramma' $answers['Service'].Long
    & $add 'query: wie de dienst mag stoppen of starten' $answers['Rights'].Long
    & $add 'baseline: blokkeert AppLocker de student nu?' $answers['Baseline'].Long
    & $add 'stopped: staat AppLocker open zolang de dienst gestopt is? (vraag 1)' $answers['Stopped'].Long
    & $add 'restart: loopt de handhaving door na een herstart? (vraag 2)' $answers['Restart'].Long
    & $add 'crash 1: taskkill op het proces, voor sc failure' $answers['Crash1'].Long
    & $add 'failure: sc failure en sc failureflag (vraag 4)' $answers['Failure'].Long
    & $add 'crash 2: taskkill op het proces, na sc failure' $answers['Crash2'].Long
    & $add 'AppLocker 8001 (het beleid is toegepast)' $answers['Policy8001'].Long
    $lines.Add('')
    $measurement = Get-OptionalProperty -InputObject $Experiment -Name 'Measurement' -Default $null
    if ($null -eq $measurement) {
        $lines.Add("- Het resultaatbestand van de meting is NIET opgehaald$(if ($file) { ": $file" } else { '' }); de tabel hierboven komt alleen uit de kopregel van het script en de tijdlijn.")
        $lines.Add('')
        return @($lines)
    }
    $end = [string] $measurement.End
    $lines.Add("- Het resultaatbestand (C:\RISE\state\pipeline-appid-measure.txt, lengte en SHA-256 gecontroleerd, $([int] $Experiment.Chunks) stukken): $(@($measurement.Lines).Count) regels zonder de pogingen en $(@($measurement.Attempts).Count) pogingen$(if ($end) { "; einde: $(& $cell $end)" }).")
    $lines.Add('')
    foreach ($line in @(ConvertTo-DiagnoseBlockLine -Line @($measurement.Lines))) { $lines.Add($line) }
    if (@($measurement.Attempts).Count -gt 0) {
        $lines.Add('')
        $lines.Add("<details><summary>De pogingen van de student ($(@($measurement.Attempts).Count); een proces als de tijdelijke student, geblokkeerd is Win32-fout 1260)</summary>")
        $lines.Add('')
        $attemptLines = @($measurement.All | Where-Object { $_.StartsWith('POGING ', [StringComparison]::Ordinal) })
        foreach ($line in @(ConvertTo-DiagnoseBlockLine -Line $attemptLines)) { $lines.Add($line) }
        $lines.Add('')
        $lines.Add('</details>')
    }
    $lines.Add('')
    return @($lines)
}
