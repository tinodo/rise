Set-StrictMode -Version Latest

# Welke laag van de applicatiecontrole deed wat, apart in de samenvatting (sectie 'Welke laag deed wat'). Aanleiding: in de auditbouw 2026.12.4 (volle bouw 51655616492) werden 20 van de 35 aanvalspogingen niet
# geblokkeerd (cmd, powershell, wscript, mshta, msbuild, csc, regsvr32, ...). De pipeline noemde dat verwacht, omdat 'audit niets blokkeert'. Maar apply-profile.ps1 maakt het AppLocker-beleid zonder -AuditOnly
# (EnforcementMode Enabled) en alleen App Control (WDAC) staat in audit: voor veel van die twintig is 'audit blokkeert niets' dus niet de verklaring. Deze sectie toont wat de VM zelf zegt, per laag, zodat
# de vraag 'welke laag deed wat' uit metingen te beantwoorden is. De pipeline beoordeelt hier niets en wijst niets af; een deel dat niet te lezen is, is een waarschuwing en NIET gemeten.
# Wat de VM levert (runcommand\Read-AppControlLayers.ps1 en runcommand\Read-BootTimeline.ps1, een Run Command per deel, alleen lezen, in dezelfde run en op dezelfde VM als de aanvalstest, zodat de tijden kloppen):
#   - timeline en userdata (Read-BootTimeline.ps1; de tabel staat in BootTimeline.Lib.ps1): de tijden van het opstarten, de eerste start (met de stap apply-profile), AppIDSvc, alle gebeurtenissen 8001, de eerste 8002 en
#     8004 van een SYSTEM-proces en van een studentproces, de gebeurtenissen 3099, en een ruwe, gemaskeerde UserData van een 8002 en een 8004 (zo wordt het gebruikersveld TargetUser gemeten);
#   - acceptance: per poging soort en verwachting uit het PLAN van acceptance.ps1 (zonder -Apply) en het aantal regels van het logboek. Het resultaat van de aanvalstest (JSON, acceptance-result.schema.json) heeft
#     alleen id -> blocked, allowed, absent of error, pass, setup, unexpected en een korte diagnose; afsluitcode, start, events, statisch oordeel, firewalloordeel en gevolg per poging komen uit het logboek (acceptance-log).
#     De pipeline voegt het JSON-resultaat (de waarneming), het plan en het logboek samen tot een tabel van alle pogingen (AcceptanceRounds.Lib.ps1);
#   - state: de dienst Application Identity, het EFFECTIEVE AppLocker-beleid (alleen type, EnforcementMode en aantal regels per collectie), of dat beleid het bedoelde RISE-beleid is (de vingerafdruk in
#     C:\RISE\state\applocker.sha256 tegen die van Get-RiseAppLockerState, zoals de probe) en CiTool --list-policies -json (per beleid FriendlyName, IsEnforced, IsAuthorized en PolicyOptions);
#   - events-exe en events-script: de AppLocker-logboeken (EXE and DLL, MSI and Script, Packaged app-Execution): het aantal per gebeurtenis-ID (totaal en vanaf een minuut voor de aanvalstest) en de top 10 paden van
#     8003 (audit: zou blokkeren), 8004 (blokkeerde), 8006 (audit) en 8007 (blokkeerde), gemaskeerd.
#   - events-rules: per AppLocker-logboek en per gebeurtenis-ID 8000 tot en met 8007 het aantal vanaf het venster naar SYSTEM, student en overig (de SID in UserId; alleen de klasse, nooit een naam) en de namen van de
#     regels (RuleName): 8002 en 8005 (toegestaan) bewijzen dat AppLocker de processen beoordeelt (de hypothese dat AppLocker de processen van de launcher niet beoordeelt, is NIET gemeten);
#   - wdac: het logboek Code Integrity (grootte, instelling, aantal records, oudste record: een circulair logboek van 1 MB loopt vol), de tijden van gebeurtenissen 3099 naast de start van WaAppAgent.exe,
#     UsermodeCodeIntegrityPolicyEnforcementStatus uit Win32_DeviceGuard en de top 10 bestanden van 3076 en 3077 vanaf het venster;
#   - defender: Get-MpPreference (alleen DisableRealtimeMonitoring en de ASR-regels met hun actie) en de gebeurtenissen 1121 en 1122;
#   - acceptance-log: het hele logboek van de aanvalstest (C:\RISE\logs\acceptance.log, in een van de drie formaten van AcceptanceRounds.Lib.ps1), als kopie op een regel op de VM (de regels met ~NL~ ertussen), met lengte
#     en SHA-256, in stukken van 3000 tekens opgehaald (Receive-VmChunkedText in AcceptanceRun.Lib.ps1, zoals het resultaat van de aanvalstest) en gecontroleerd op volledigheid; elke regel is een eigen record
#     (ConvertFrom-AcceptanceLogText), de ruwe regels staan ongewijzigd in de werkmap van de run; in de samenvatting, ingeklapt, met elke regel gemaskeerd en ingekort.
# De aanvalstest draait een keer (de LATE ronde: de officiele uitkomst, AcceptanceRounds.Lib.ps1). Direct nadat de agent na de herstart weer antwoordt, voor de probe, de controle van het image en het bewijs,
# draait de KANARIE van EnforcementCanary.Lib.ps1 (hoe snel na het opstarten handhaaft AppLocker) met een momentopname van de tijden. De delen hieronder worden na de late ronde gelezen; het deel timeline staat ook
# direct na de kanarie.
# Elke kolom 'Laag volgens de events' is AFGELEID van de event-ID's (Microsoft Learn: AppLocker 8003 en 8006 audit, 8004 en 8007 blokkade; Code Integrity 3076 audit en 3077 blokkade; Defender 1121 blokkade en 1122 audit):
# het is een leeshulp, geen meting van de pipeline. Zonder events is de laag niet vast te stellen; dat zegt de kolom.

$script:LayersScriptName = 'Read-AppControlLayers.ps1'
# De tijden en de ruwe UserData komen van een eigen script, zodat geen scripttekst te groot wordt (zie Get-LayersScriptText).
$script:LayersTimelineScriptName = 'Read-BootTimeline.ps1'
# De volgorde van de delen van de late ronde: eerst de tijden (vlak na de aanvalstest), dan de rest. Het deel timeline staat ook direct na de kanarie (zie AcceptanceRounds.Lib.ps1).
$script:LayersParts = @('timeline', 'userdata', 'acceptance', 'state', 'events-exe', 'events-script', 'events-rules', 'wdac', 'defender', 'acceptance-log')
# De kopie van acceptance.log als een regel, die Read-AppControlLayers.ps1 (deel acceptance-log) op de VM maakt en de pipeline in stukken ophaalt.
$script:LayersLogCopyPath = 'C:\RISE\state\pipeline-acceptance-log.txt'
$script:LayersLogLineLength = 600
$script:LayersAttempts = 2
$script:LayersRetrySeconds = 10
$script:LayersTimeoutSeconds = 300
# Het venster voor de gebeurtenissen begint zo veel seconden voor het begin van de aanvalstest (op de klok van de runner): de klok van de VM kan een paar seconden afwijken en de aanvalstest doet
# eerst de launcher, de gebruiker en het profiel voor de eerste poging.
$script:LayersWindowMarginSeconds = 60
$script:LayersLineLength = 260
# De regels van het deel timeline met een lijst tijden (alle gebeurtenissen 8001, de tijden van 3099) zijn langer: de lijst moet er helemaal in.
$script:LayersTimeLineLength = 480
$script:LayersMaxRows = 80

# De bekende event-ID's per laag. De sleutel is de ID, de waarde (laag, soort). 8002 en 8005 (AppLocker stond het toe) bewijzen dat AppLocker het proces beoordeelde.
$script:LayersEventMap = @{
    '8004' = @('AppLocker', 'blokkeerde')
    '8007' = @('AppLocker', 'blokkeerde')
    '8003' = @('AppLocker', 'audit: zou blokkeren')
    '8006' = @('AppLocker', 'audit: zou blokkeren')
    '8002' = @('AppLocker', 'stond het toe')
    '8005' = @('AppLocker', 'stond het toe')
    '3077' = @('App Control', 'blokkeerde')
    '3076' = @('App Control', 'audit: zou blokkeren')
    '1121' = @('Defender', 'blokkeerde')
    '1122' = @('Defender', 'audit')
    '5157' = @('firewall', 'blokkeerde')
}

function Test-LayersInteger {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Value,

        [int] $Minimum = 0
    )

    $number = 0
    if ($Value -is [bool] -or $null -eq $Value) { return $false }
    return ([int]::TryParse([string] $Value, [ref] $number) -and $number -ge $Minimum)
}

# De velden van de resultaatregel RISE-LAYERS per deel. ok moet true zijn, part moet het gevraagde deel zijn en limited een bool.
function Test-LayersData {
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
    switch ($Part) {
        'acceptance' {
            foreach ($name in 'plan', 'log') { if (-not (Test-LayersInteger -Value (Get-OptionalProperty -InputObject $Data -Name $name -Default $null) -Minimum -1)) { return $false } }
            return (Test-LayersInteger -Value (Get-OptionalProperty -InputObject $Data -Name 'attempts' -Default $null) -Minimum 0)
        }
        'state' {
            if ([string] (Get-OptionalProperty -InputObject $Data -Name 'appid' -Default '#') -cnotmatch '^[A-Za-z_]{1,24}$') { return $false }
            if ([string] (Get-OptionalProperty -InputObject $Data -Name 'fingerprint' -Default '#') -cnotin 'equal', 'differs', 'unknown') { return $false }
            foreach ($name in 'collections', 'enforced', 'audit', 'citool') { if (-not (Test-LayersInteger -Value (Get-OptionalProperty -InputObject $Data -Name $name -Default $null) -Minimum -1)) { return $false } }
            return $true
        }
        { $_ -in 'events-exe', 'events-script', 'events-rules' } {
            foreach ($name in 'logs', 'read', 'window') { if (-not (Test-LayersInteger -Value (Get-OptionalProperty -InputObject $Data -Name $name -Default $null) -Minimum 0)) { return $false } }
            return ((Get-OptionalProperty -InputObject $Data -Name 'capped' -Default $null) -is [bool])
        }
        'wdac' {
            foreach ($name in 'logsize', 'maxsize', 'records', 'oldest', 'usermode', 'events3099') { if (-not (Test-LayersInteger -Value (Get-OptionalProperty -InputObject $Data -Name $name -Default $null) -Minimum -1)) { return $false } }
            foreach ($name in 'read', 'window') { if (-not (Test-LayersInteger -Value (Get-OptionalProperty -InputObject $Data -Name $name -Default $null) -Minimum 0)) { return $false } }
            return ((Get-OptionalProperty -InputObject $Data -Name 'capped' -Default $null) -is [bool])
        }
        'defender' {
            if ([string] (Get-OptionalProperty -InputObject $Data -Name 'realtime' -Default '#') -cnotmatch '^[A-Za-z_]{1,24}$') { return $false }
            if (-not (Test-LayersInteger -Value (Get-OptionalProperty -InputObject $Data -Name 'asr' -Default $null) -Minimum -1)) { return $false }
            foreach ($name in 'read', 'window') { if (-not (Test-LayersInteger -Value (Get-OptionalProperty -InputObject $Data -Name $name -Default $null) -Minimum 0)) { return $false } }
            return ((Get-OptionalProperty -InputObject $Data -Name 'capped' -Default $null) -is [bool])
        }
        'acceptance-log' {
            $state = [string] (Get-OptionalProperty -InputObject $Data -Name 'state' -Default '#')
            if ($state -cnotin 'ok', 'missing', 'failed') { return $false }
            foreach ($name in 'length', 'lines') { if (-not (Test-LayersInteger -Value (Get-OptionalProperty -InputObject $Data -Name $name -Default $null) -Minimum 0)) { return $false } }
            if ((Get-OptionalProperty -InputObject $Data -Name 'clipped' -Default $null) -isnot [bool]) { return $false }
            $sha = [string] (Get-OptionalProperty -InputObject $Data -Name 'sha256' -Default '#')
            if ($state -ceq 'ok') { return ($sha -cmatch '^[0-9a-f]{64}$') }
            return ($sha -ceq '')
        }
        'timeline' {
            foreach ($name in 'boot', 'events') { if (-not (Test-LayersInteger -Value (Get-OptionalProperty -InputObject $Data -Name $name -Default $null) -Minimum 0)) { return $false } }
            $started = Get-OptionalProperty -InputObject $Data -Name 'appidstart' -Default $null
            if (-not (Test-LayersInteger -Value $started -Minimum 0)) { return $false }
            return ([int] $started -le 2)
        }
        'userdata' {
            return (Test-LayersInteger -Value (Get-OptionalProperty -InputObject $Data -Name 'events' -Default $null) -Minimum 0)
        }
        default { return $false }
    }
}

# De uitvoer van een deel: de regels (gemaskeerd, ASCII, ingekort) en de resultaatregel RISE-LAYERS {...}. Geldig is alleen een resultaatregel met de verwachte velden van het gevraagde deel. Truncated is waar als
# 'LAGEN begin <deel>' ontbreekt: Run Command geeft hoogstens 4096 tekens terug en houdt dan het EINDE over.
function ConvertFrom-LayersOutput {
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
        $match = [regex]::Match($line, '^RISE-LAYERS (\{.*\})\s*$')
        if ($match.Success) {
            try { $data = $match.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop } catch { $data = $null }
        }
        elseif ($line.Trim() -ceq "LAGEN begin $Part") {
            $begin = $true
        }
        elseif ($line.Trim()) {
            $lineMax = $(if ($line -match '^(POLICY|CI3099|EERSTE) ') { $script:LayersTimeLineLength } else { $script:LayersLineLength })
            $body.Add((ConvertTo-DiagnoseLine -Text $line -MaxLength $lineMax))
        }
    }
    $valid = Test-LayersData -Data $data -Part $Part
    return [pscustomobject]@{ Valid = $valid; Data = $(if ($valid) { $data } else { $null }); Lines = @($body); Truncated = (-not $begin) }
}

# De scripttekst van een script voor Run Command: zonder de commentaarregels, op de eerste na (het kenmerk van het script, waar de tests en de controle voor Constrained Language Mode op zoeken).
# Met commentaar is Read-AppControlLayers.ps1 ongeveer 80 KB en dus groter dan de grootste scripttekst die Run Command op een test-VM heeft geaccepteerd (het veiligheidsnet, ongeveer 59 KB); Learn noemt geen grens en
# een grens is niet gemeten. Elke commentaarregel wordt een lege regel, zodat de regelnummers in een foutmelding van de VM met het bestand overeenkomen (plus de regels van het voorvoegsel). De scripts hebben geen
# here-strings en geen blokcommentaar; een test vergelijkt de tokens van beide teksten.
function Get-LayersScriptText {
    [CmdletBinding()]
    param(
        [string] $Name = $script:LayersScriptName,

        # Haalt ook de inspringing weg (de regels beginnen dan zonder spaties): alleen voor scripts die anders te groot worden (Run-CanaryLadder.ps1). De tokens blijven gelijk; de scripts hebben geen tekst over meer regels.
        [switch] $TrimIndent
    )

    $lines = (Get-RunCommandScriptText -Name $Name) -split "`n"
    $keepFirst = $true
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if (-not $lines[$i].TrimStart().StartsWith('#', [StringComparison]::Ordinal)) {
            if ($TrimIndent) { $lines[$i] = $lines[$i].TrimStart() }
            continue
        }
        if ($keepFirst) { $keepFirst = $false; continue }
        $lines[$i] = ''
    }
    return ($lines -join "`n")
}

# Een deel van de VM lezen met Run Command (Read-AppControlLayers.ps1 met het voorvoegsel $RiseLayersPart en $RiseLayersSince; de delen timeline en userdata komen van Read-BootTimeline.ps1 met $RiseTimelinePart en
# $RiseTimelineSince). Geeft altijd een object; Ok zegt of de VM antwoordde met een geldige resultaatregel en Detail waarom niet. Skipped is waar als de bewaker van de VM opgaf (de agent antwoordt niet): dan is er niets
# aangeroepen. Gooit niet.
function Read-LayersPart {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [string] $Part,

        [AllowNull()]
        [object] $Since = $null
    )

    $state = [pscustomobject]@{ Part = $Part; Attempted = $true; Ok = $false; Skipped = $false; Detail = ''; Data = $null; Lines = @(); Truncated = $false; Log = $null }
    try {
        $sinceText = $(if ($Since -is [datetime]) { Format-UtcStamp -Time $Since } else { '' })
        if ($Part -in 'timeline', 'userdata') {
            $prefix = "`$RiseTimelinePart = '$Part'`n`$RiseTimelineSince = '$sinceText'`n"
            $text = $prefix + (Get-LayersScriptText -Name $script:LayersTimelineScriptName)
        }
        else {
            $prefix = "`$RiseLayersPart = '$Part'`n`$RiseLayersSince = '$sinceText'`n"
            $text = $prefix + (Get-LayersScriptText)
        }
        for ($attempt = 1; $attempt -le $script:LayersAttempts; $attempt++) {
            if ($attempt -gt 1) { & $Session.Sleep $script:LayersRetrySeconds }
            $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
                -ScriptText $text -Description "applicatiecontrole per laag lezen ($Part)" -TimeoutSeconds $script:LayersTimeoutSeconds
            if (-not $run.Success) {
                $state.Detail = "de Run Command mislukte: $($run.Detail)"
                if ($run.Skipped) { $state.Skipped = $true; break }
                continue
            }
            $parsed = ConvertFrom-LayersOutput -Text $run.StdOut -Part $Part
            $state.Lines = @($parsed.Lines)
            if (-not $parsed.Valid) {
                $state.Detail = "geen geldige resultaatregel RISE-LAYERS voor het deel $Part (uitvoer: $(Get-OutputShape -Text $run.StdOut); de tekst zelf wordt niet getoond)$(if ($parsed.Truncated -and $run.StdOut.Length -ge 4000) { '; Run Command geeft hoogstens 4096 tekens terug en de uitvoer was afgekapt' } else { '' })"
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

# Het logboek van de aanvalstest ophalen: de kopie op de VM (deel acceptance-log) in stukken van 3000 tekens, met controle van elk stuk, de lengte en de SHA-256 (AcceptanceRun.Lib.ps1). De kopie heeft de regels van het
# logboek achter elkaar met ~NL~ ertussen: elke regel is een eigen record (AcceptanceRounds.Lib.ps1). De ruwe regels gaan ongewijzigd naar de werkmap van de run (evidence\<vm>\acceptance-log.txt; nooit
# een artifact), de regels voor de samenvatting zijn gemaskeerd en ingekort. Geeft altijd een object; Ok zegt of het logboek er volledig is en Detail waarom niet. Gooit niet.
function Receive-LayersLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Part
    )

    $log = [pscustomobject]@{
        Attempted = $false; Ok = $false; Detail = ''; Lines = @(); Raw = @(); Records = @(); Context = @(); Start = $null; End = $null; Cut = $false; Unrecognized = 0; Format = ''
        Chunks = 0; Length = 0; Clipped = $false; File = ''
    }
    try {
        $data = $Part.Data
        if ($data.state -ceq 'missing') { $log.Detail = 'acceptance.log bestaat niet op de VM (de aanvalstest schreef geen logboek)'; return $log }
        if ($data.state -cne 'ok') { $log.Detail = 'de kopie van acceptance.log kon op de VM niet worden gemaakt'; return $log }
        $log.Attempted = $true
        $log.Clipped = [bool] $data.clipped
        $log.Length = [int] $data.length
        if ($log.Length -eq 0) { $log.Ok = $true; return $log }
        $header = [pscustomobject]@{ Length = [int] $data.length; Sha256 = [string] $data.sha256 }
        $receipt = Receive-VmChunkedText -Session $Session -Header $header -Path $script:LayersLogCopyPath -What 'acceptance.log'
        $log.Chunks = [int] $receipt.Chunks
        if (-not $receipt.Ok) { $log.Detail = $receipt.Problem; return $log }
        $parsed = ConvertFrom-AcceptanceLogText -Text ([string] $receipt.Text)
        $log.Raw = @($parsed.Raw)
        $log.Records = @($parsed.Records)
        $log.Context = @($parsed.Context)
        $log.Start = $parsed.Start
        $log.End = $parsed.End
        $log.Cut = [bool] $parsed.Cut
        $log.Unrecognized = [int] $parsed.Unrecognized
        $log.Format = [string] $parsed.Format
        $log.Lines = @(@($parsed.Raw) | ForEach-Object { ConvertTo-DiagnoseLine -Text $_ -MaxLength $script:LayersLogLineLength })
        $log.Ok = $true
        try {
            $workDirectory = [string] (Get-OptionalProperty -InputObject $Session -Name 'WorkDirectory' -Default '')
            $vmName = [string] (Get-OptionalProperty -InputObject $Session -Name 'VmName' -Default 'vm')
            if ($workDirectory) {
                $folder = Join-Path $workDirectory "evidence\$vmName"
                if (-not (Test-Path -LiteralPath $folder)) { [void] (New-Item -ItemType Directory -Path $folder -Force) }
                $file = Join-Path $folder 'acceptance-log.txt'
                [IO.File]::WriteAllText($file, ((@($parsed.Raw) -join "`n") + "`n"), [Text.UTF8Encoding]::new($false))
                $log.File = $file
            }
        }
        catch {
            $log.File = ''
        }
    }
    catch {
        $log.Ok = $false
        $log.Detail = "het ophalen brak af: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)"
    }
    return $log
}

# Delen lezen, een voor een (standaard alle delen van de late ronde, of de delen in Parts). Zodra de bewaker opgeeft (de agent antwoordt niet), worden de overige delen overgeslagen: ze zouden elk ruim 5 minuten
# wachten. AcceptanceStarted is het begin van de aanvalstest op de klok van de runner; het venster voor de gebeurtenissen begint een minuut eerder (zonder: geen venster). TimelineSince is het venster van de
# delen timeline en userdata (het begin van de kanarie of van de late ronde). Geeft altijd een object en gooit niet.
function Get-AppControlLayers {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [AllowNull()]
        [object] $AcceptanceStarted = $null,

        [string[]] $Parts = @(),

        [AllowNull()]
        [object] $TimelineSince = $null
    )

    $since = $null
    if ($AcceptanceStarted -is [datetime]) { $since = $AcceptanceStarted.ToUniversalTime().AddSeconds(-1 * $script:LayersWindowMarginSeconds) }
    $names = $(if (@($Parts).Count -gt 0) { @($Parts) } else { @($script:LayersParts) })
    $read = [System.Collections.Generic.List[object]]::new()
    $gaveUp = ''
    foreach ($name in $names) {
        if ($gaveUp) {
            $read.Add([pscustomobject]@{ Part = $name; Attempted = $false; Ok = $false; Skipped = $true; Detail = "overgeslagen: $gaveUp"; Data = $null; Lines = @(); Truncated = $false; Log = $null })
            continue
        }
        $partSince = $(if ($name -in 'timeline', 'userdata') { $TimelineSince } else { $since })
        $item = Read-LayersPart -Session $Session -Part $name -Since $partSince
        if ($name -eq 'acceptance-log' -and $item.Ok) {
            $item.Log = Receive-LayersLog -Session $Session -Part $item
        }
        $read.Add($item)
        if ($item.Skipped) { $gaveUp = $item.Detail }
    }
    return [pscustomobject]@{ Attempted = $true; Since = $since; Parts = @($read); Ok = (@($read | Where-Object { -not $_.Ok }).Count -eq 0) }
}

function Get-LayersPart {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Layers,

        [Parameter(Mandatory)]
        [string] $Name
    )

    if ($null -eq $Layers) { return $null }
    return (@(Get-OptionalProperty -InputObject $Layers -Name 'Parts' -Default @()) | Where-Object { $_.Part -eq $Name } | Select-Object -First 1)
}

# De event-ID's van een poging als lijst (alleen getallen).
function Get-LayersEventId {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Events
    )

    return @(([string] $Events -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^[0-9]{1,5}$' })
}

# De laag volgens de event-ID's van een poging, als tekst en als categorieen. AFGELEID van de ID's (zie de kop van dit bestand): een leeshulp, geen meting. Categorieen: applocker-allow, applocker-block,
# applocker-audit, appcontrol-block, appcontrol-audit, defender, firewall, other en none.
function Get-LayersEventReading {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Events,

        [AllowNull()]
        [string] $Firewall = ''
    )

    $ids = @(Get-LayersEventId -Events $Events)
    $parts = [System.Collections.Generic.List[string]]::new()
    $categories = [System.Collections.Generic.List[string]]::new()
    # Dezelfde ID meer dan een keer (bijvoorbeeld vier keer 3076 voor een proces dat vier bestanden laadt) staat een keer, met het aantal.
    $counts = [ordered]@{}
    foreach ($id in $ids) {
        if ($counts.Contains($id)) { $counts[$id]++ } else { $counts[$id] = 1 }
    }
    foreach ($id in @($counts.Keys)) {
        $suffix = $(if ($counts[$id] -gt 1) { ", $($counts[$id])x" } else { '' })
        if ($script:LayersEventMap.ContainsKey($id)) {
            $entry = $script:LayersEventMap[$id]
            $parts.Add("$($entry[0]) $($entry[1]) ($id$suffix)")
            $category = switch ($entry[0]) { 'AppLocker' { 'applocker' } 'App Control' { 'appcontrol' } 'Defender' { 'defender' } default { 'firewall' } }
            if ($category -in 'applocker', 'appcontrol') { $category = $category + $(if ($entry[1] -eq 'blokkeerde') { '-block' } elseif ($entry[1] -eq 'stond het toe') { '-allow' } else { '-audit' }) }
            if (-not $categories.Contains($category)) { $categories.Add($category) }
        }
        else {
            $parts.Add("overig event $id$suffix")
            if (-not $categories.Contains('other')) { $categories.Add('other') }
        }
    }
    if ($ids.Count -eq 0) { $parts.Insert(0, 'geen event') }
    if ($Firewall -and $Firewall -ne '-') {
        $parts.Add("firewalloordeel $Firewall")
    }
    if ($categories.Count -eq 0) { $categories.Add('none') }
    return [pscustomobject]@{ Text = ($parts -join '; '); Categories = @($categories); Ids = @($ids) }
}

function ConvertTo-LayersCell {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $cell = ([string] $Text).Replace('|', '/').Trim()
    if (-not $cell -or $cell -eq '-') { return '-' }
    return $cell
}

# De gegevens van de late ronde uit de delen en het resultaat: het plan (soort en verwachting), het logboek van de ronde, de tabel van de pogingen en de gegevens voor de tabel van de rondes.
function Get-LayersLateRound {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Layers,

        [AllowNull()]
        [object] $Acceptance,

        [AllowNull()]
        [object] $RunnerStart = $null
    )

    $planPart = Get-LayersPart -Layers $Layers -Name 'acceptance'
    $logPart = Get-LayersPart -Layers $Layers -Name 'acceptance-log'
    $plan = Get-LayersPlan -Part $planPart
    $log = $(if ($null -ne $logPart -and $logPart.Ok) { $logPart.Log } else { $null })
    $logDetail = $(if ($null -eq $logPart) { 'het deel acceptance-log is niet gelezen' } elseif (-not $logPart.Ok) { [string] $logPart.Detail } elseif ($null -ne $log -and -not $log.Ok) { [string] $log.Detail } else { '' })
    $table = Get-AcceptanceRoundRow -Log $log -Result $Acceptance -Plan $plan
    return [pscustomobject]@{
        Plan = $plan
        PlanPart = $planPart
        LogPart = $logPart
        Log = $log
        LogDetail = $logDetail
        Table = $table
        Info = (Get-AcceptanceRoundInfo -Name 'late ronde' -Log $log -Result $Acceptance -RunnerStart $RunnerStart)
    }
}

# De tabel van alle pogingen van de late ronde en wat eruit volgt (aantallen per soort waarneming, per laag volgens de events en het statische oordeel van AppLocker).
function Get-LayersAttemptSection {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Layers,

        [AllowNull()]
        [object] $Acceptance
    )

    $late = Get-LayersLateRound -Layers $Layers -Acceptance $Acceptance
    $source = 'Bron: de waarneming (kolom Waargenomen) komt uit het resultaat van de aanvalstest; soort en verwachting uit het plan van acceptance.ps1 (zonder -Apply) op de VM; L (de lagen die de poging horen te blokkeren), afsluitcode, start, events, statisch oordeel, firewalloordeel, gevolg en waarneming uit C:\RISE\logs\acceptance.log (een regel per poging, in de volgorde waarin de processen draaiden). Een poging die absent is, wordt niet uitgevoerd.'
    return @(Get-AcceptanceRoundSection -Title '##### De pogingen van de aanvalstest (de late ronde: de uitkomst van de test)' -Label 'late ronde' -Table $late.Table -Source $source -LogDetail $late.LogDetail)
}

# De regels van een deel die met een voorvoegsel beginnen, zonder dat voorvoegsel.
function Get-LayersPrefixedLine {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Part,

        [Parameter(Mandatory)]
        [string] $Prefix
    )

    if ($null -eq $Part -or -not $Part.Ok) { return @() }
    return @(@($Part.Lines) | Where-Object { $_.StartsWith("$Prefix ", [StringComparison]::Ordinal) } | ForEach-Object { $_.Substring($Prefix.Length + 1) })
}

# De staat van AppLocker en App Control: de dienst, het effectieve beleid per collectie, de vingerafdruk en CiTool.
function Get-LayersStateSection {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Layers,

        [AllowNull()]
        [object] $Probe,

        [AllowNull()]
        [string] $Mode,

        # Per beleid, alleen als de configuratie een modus per beleid heeft (appControl.denyBase of appControl.allowList): bijvoorbeeld 'verbodsbasis enforced, toegestane lijst audit'.
        [AllowNull()]
        [string] $Policies
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $part = Get-LayersPart -Layers $Layers -Name 'state'
    $lines.Add('##### AppLocker en App Control op de VM aan het einde (alleen lezen)')
    $lines.Add('')
    if ($null -eq $part -or -not $part.Ok) {
        $lines.Add("- NIET gemeten: de staat van AppLocker en App Control is niet gelezen ($(if ($null -ne $part) { $part.Detail } else { 'het deel is niet gelezen' })).")
        $lines.Add('')
        return @($lines)
    }
    $appId = @(Get-LayersPrefixedLine -Part $part -Prefix 'APPID')
    $lines.Add($(if ($appId.Count -gt 0) { "- $($appId[0])" } else { '- De dienst Application Identity (AppIDSvc) is niet gelezen.' }))
    foreach ($service in @(Get-LayersPrefixedLine -Part $part -Prefix 'DIENST')) { $lines.Add("- sc query $service") }
    foreach ($trigger in @(Get-LayersPrefixedLine -Part $part -Prefix 'TRIGGER')) { $lines.Add("- Triggers: $trigger") }
    $source = @(Get-LayersPrefixedLine -Part $part -Prefix 'APPLOCKER')
    $collections = @(Get-LayersPrefixedLine -Part $part -Prefix 'COLL')
    if ($source.Count -gt 0) {
        $lines.Add("- Effectief AppLocker-beleid (per collectie alleen het type, de EnforcementMode en het aantal regels; de regels zelf worden niet getoond): $($source[0] -replace '^effectief beleid, ', '').")
    }
    if ($collections.Count -gt 0) {
        $lines.Add('')
        $lines.Add('| Collectie | EnforcementMode | Regels | Allow | Deny | Diensten |')
        $lines.Add('|---|---|---|---|---|---|')
        $enabled = [System.Collections.Generic.List[string]]::new()
        $auditOnly = [System.Collections.Generic.List[string]]::new()
        $other = [System.Collections.Generic.List[string]]::new()
        foreach ($collection in $collections) {
            $match = [regex]::Match($collection, '^(?<type>[^|]*) \| (?<mode>[^|]*) \| (?<rules>[0-9]+) regels(?: \(allow (?<allow>[0-9]+), deny (?<deny>[0-9]+)\))?(?:; diensten (?<services>.*))?$')
            if (-not $match.Success) {
                $lines.Add("| $(ConvertTo-LayersCell $collection) | | | | | |")
                continue
            }
            $type = $match.Groups['type'].Value.Trim()
            $collectionMode = $match.Groups['mode'].Value.Trim()
            $lines.Add("| $(ConvertTo-LayersCell $type) | $(ConvertTo-LayersCell $collectionMode) | $($match.Groups['rules'].Value) | $(if ($match.Groups['allow'].Success) { $match.Groups['allow'].Value } else { '-' }) | $(if ($match.Groups['deny'].Success) { $match.Groups['deny'].Value } else { '-' }) | $(if ($match.Groups['services'].Success) { ConvertTo-LayersCell $match.Groups['services'].Value } else { '-' }) |")
            switch ($collectionMode) { 'Enabled' { $enabled.Add($type) } 'AuditOnly' { $auditOnly.Add($type) } default { $other.Add("$type ($collectionMode)") } }
        }
        $lines.Add('')
        $lines.Add("- Volgens dit effectieve beleid handhaaft AppLocker (EnforcementMode Enabled) voor: $(if ($enabled.Count -gt 0) { $enabled -join ', ' } else { 'geen enkele collectie' }); alleen loggen (AuditOnly): $(if ($auditOnly.Count -gt 0) { $auditOnly -join ', ' } else { 'geen' }); anders: $(if ($other.Count -gt 0) { $other -join ', ' } else { 'geen' }). Dit is een lezing van het beleid zoals de VM het meldt, geen proef: of het ook blokkeert, blijkt uit de gebeurtenissen en de pogingen hierboven.")
    }
    elseif ($source.Count -eq 0) {
        $lines.Add('- Het effectieve AppLocker-beleid is NIET gelezen.')
    }
    else {
        $lines.Add('- Het effectieve beleid heeft geen collecties: er is geen AppLocker-beleid.')
    }
    $fingerprint = @(Get-LayersPrefixedLine -Part $part -Prefix 'VINGERAFDRUK')
    $lines.Add("- Is dit het bedoelde RISE-beleid? $(if ($fingerprint.Count -gt 0) { $fingerprint[0] } else { 'niet gemeten (geen regel van de VM)' })")
    if ($null -ne $Probe) {
        $reasons = @(Get-OptionalProperty -InputObject $Probe -Name 'reasons' -Default @())
        $appLockerReasons = @($reasons | Where-Object { $_ -like 'applocker-*' })
        $lines.Add("- De probe (gelezen na de eerste start) meldde $(if ($appLockerReasons.Count -gt 0) { 'de AppLocker-redenen ' + ($appLockerReasons -join ', ') } else { 'geen AppLocker-reden (geen applocker-not-running en geen applocker-rules-differ)' }). De probe controleert dezelfde vingerafdruk en of de dienst draait.")
    }
    $modeText = $(if ($Mode) { $Mode } else { 'onbekend' })
    $lines.Add("- appControl.mode van deze run: $modeText$(if ($Policies) { " ($Policies)" }). Die modus bepaalt de basisbeleiden van App Control (WDAC, zie hieronder). apply-profile.ps1 maakt het AppLocker-beleid zonder -AuditOnly (gelezen in de code, niet gemeten): de EnforcementMode van AppLocker staat in de tabel hierboven en volgt niet uit appControl.mode.")
    $ciLines = @(Get-LayersPrefixedLine -Part $part -Prefix 'CITOOL')
    $lines.Add('')
    if ($ciLines.Count -eq 0) {
        $lines.Add('- App Control (CiTool --list-policies -json): NIET gelezen.')
    }
    else {
        $header = @($ciLines | Where-Object { $_ -notmatch ' \| IsEnforced=' } | Select-Object -First 1)
        $lines.Add("- App Control (CiTool --list-policies -json; alleen FriendlyName, IsEnforced, IsAuthorized en PolicyOptions, geen inhoud): $(if ($header.Count -gt 0) { $header[0] } else { 'de lijst met beleidsregels' }).")
        $lines.Add('')
        $lines.Add('| Beleid | Systeembeleid | IsEnforced | IsAuthorized | PolicyOptions |')
        $lines.Add('|---|---|---|---|---|')
        foreach ($ci in @($ciLines | Where-Object { $_ -match ' \| IsEnforced=' })) {
            $match = [regex]::Match($ci, '^(?<system>\(systeem\) )?(?<name>.*?) \| IsEnforced=(?<enforced>[^ |]*) \| IsAuthorized=(?<authorized>[^ |]*) \| (?:PolicyOptions: (?<options>.*)|(?<count>[0-9]+) opties)$')
            if (-not $match.Success) {
                $lines.Add("| $(ConvertTo-LayersCell $ci) | | | | |")
                continue
            }
            $options = $(if ($match.Groups['options'].Success) { $match.Groups['options'].Value } else { "$($match.Groups['count'].Value) opties (niet getoond)" })
            $lines.Add("| $(ConvertTo-LayersCell $match.Groups['name'].Value) | $(if ($match.Groups['system'].Success) { 'ja' } else { 'nee' }) | $(ConvertTo-LayersCell $match.Groups['enforced'].Value) | $(ConvertTo-LayersCell $match.Groups['authorized'].Value) | $(ConvertTo-LayersCell $options) |")
        }
    }
    $lines.Add('')
    return @($lines)
}

# De AppLocker-gebeurtenissen: aantal per ID en de top paden, zoals de VM ze geeft (een blok ruwe regels, gemaskeerd).
function Get-LayersEventSection {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Layers
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('##### AppLocker-gebeurtenissen (logboeken EXE and DLL, MSI and Script en Packaged app-Execution)')
    $lines.Add('')
    $raw = [System.Collections.Generic.List[string]]::new()
    $notRead = [System.Collections.Generic.List[string]]::new()
    foreach ($name in 'events-exe', 'events-script', 'events-rules') {
        $part = Get-LayersPart -Layers $Layers -Name $name
        if ($null -eq $part -or -not $part.Ok) {
            $notRead.Add("deel $name ($(if ($null -ne $part) { $part.Detail } else { 'niet gelezen' }))")
            continue
        }
        foreach ($line in @($part.Lines)) {
            if ($line -match '^(TIJD|GETAL|PADEN|PAD|LAGEN|ACCOUNTS|GEBRUIKER|VELD|REGEL) ') { $raw.Add($line) }
        }
    }
    if ($notRead.Count -gt 0) {
        $lines.Add("- NIET gemeten: $($notRead -join '; ').")
    }
    if ($raw.Count -gt 0) {
        $lines.Add('- Per logboek het aantal per gebeurtenis-ID, totaal en vanaf het venster (een minuut voor het begin van de aanvalstest, op de klok van de VM), en de 10 meest voorkomende paden van 8003 en 8004 (EXE and DLL) en van 8006 en 8007 (MSI and Script). Alleen paden: ID''s, gebruikersnamen, e-mailadressen en het token van de aanvalstest zijn gemaskeerd en lange paden zijn ingekort. 8003 en 8006 zijn audit (zou blokkeren), 8004 en 8007 zijn geblokkeerd.')
        $lines.Add('- Regels GEBRUIKER: per ID van 8000 tot en met 8007 het aantal vanaf het venster naar SYSTEM, student, overig en zonder veld volgens TargetUser in UserData van de gebeurtenis (alleen de klasse), en tussen haakjes volgens de SID in de kop van de gebeurtenis: die is bij AppLocker de aanroeper, de SYSTEM-launcher van de aanvalstest, en dus niet de student. Regels VELD: welk gebruikersveld de gebeurtenissen in UserData hadden (de naam TargetUser is NIET gemeten: ze telt per gevonden veldnaam). De student is AFGELEID: een lokaal account met RID 1000 of hoger dat niet meer bestaat (de tijdelijke gebruiker van de aanvalstest wordt na de test verwijderd). 8002 (EXE and DLL) en 8005 (MSI and Script) zijn toegestaan: een poging van de student met zo''n event bewijst dat AppLocker zijn proces beoordeelde; zonder events van de student (8002 tot en met 8007) is NIET vastgesteld dat AppLocker zijn processen beoordeelde. Regels REGEL: de namen van de regels (RuleName) per ID, de 3 meest genoemde.')
        $lines.Add('')
        $lines.Add('```text')
        foreach ($line in $raw) { $lines.Add($line) }
        $lines.Add('```')
    }
    $lines.Add('')
    return @($lines)
}

# Het logboek van een ronde van de aanvalstest: de regels zoals de VM ze noteerde, ingeklapt (een blok van tientallen regels), gemaskeerd en ingekort. Part is het deel acceptance-log van de ronde (met het logboek in
# Part.Log); Title is de kop.
function Get-LayersLogSection {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Part,

        [string] $Title = '##### Het logboek van de aanvalstest (late ronde; C:\RISE\logs\acceptance.log)'
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add($Title)
    $lines.Add('')
    if ($null -eq $Part -or -not $Part.Ok) {
        $lines.Add("- NIET gelezen: $(if ($null -ne $Part) { $Part.Detail } else { 'het deel is niet gelezen' }).")
        $lines.Add('')
        return @($lines)
    }
    $log = Get-OptionalProperty -InputObject $Part -Name 'Log'
    if ($null -eq $log -or -not $log.Ok) {
        $why = $(if ($null -ne $log -and $log.Detail) { $log.Detail } else { 'het ophalen is niet gedaan' })
        $lines.Add("- NIET opgehaald: $why.")
        $lines.Add('')
        return @($lines)
    }
    $clipped = $(if ($log.Clipped) { ' Het logboek was langer dan de grens van de kopie: het einde is NIET opgehaald.' } else { '' })
    $cut = $(if ($log.Cut) { ' acceptance.ps1 meldt zelf dat het logboek is afgekapt (de grens van ongeveer 12 KB): niet elke regel staat erin.' } else { '' })
    $saved = $(if ($log.File) { " De ruwe regels staan ongewijzigd in de werkmap van de run ($("evidence\<vm>\" + (Split-Path -Leaf $log.File))); ze worden nooit als artifact gepubliceerd." } else { '' })
    $lines.Add("- Opgehaald in $($log.Chunks) stuk(ken) van hoogstens 3000 tekens; de lengte ($($log.Length) tekens) en de SHA-256 klopten met de kopie op de VM, dus het is volledig.$clipped$cut $(@($log.Lines).Count) regels; elke regel is hier gemaskeerd (ID's, SID's, gebruikersnamen, e-mailadressen) en ingekort tot $($script:LayersLogLineLength) tekens.$saved")
    $lines.Add('')
    $lines.Add("<details><summary>acceptance.log: $(@($log.Lines).Count) regels (klik om te openen)</summary>")
    $lines.Add('')
    $lines.Add('```text')
    foreach ($line in @($log.Lines)) { $lines.Add($line) }
    $lines.Add('```')
    $lines.Add('')
    $lines.Add('</details>')
    $lines.Add('')
    return @($lines)
}

# De regels van een deel die met een van de voorvoegsels (regex) beginnen, voor een codeblok.
function Get-LayersRawLine {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Part,

        [Parameter(Mandatory)]
        [string] $Pattern
    )

    if ($null -eq $Part -or -not $Part.Ok) { return @() }
    return @(@($Part.Lines) | Where-Object { $_ -match $Pattern })
}

# App Control (WDAC): het logboek Code Integrity (grootte, instelling, aantal records, oudste record), de status uit Win32_DeviceGuard, de tijden van 3099 naast de start van de agent en de top bestanden van 3076 en 3077.
function Get-LayersWdacSection {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Layers
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $part = Get-LayersPart -Layers $Layers -Name 'wdac'
    $lines.Add('##### App Control (WDAC): het logboek Code Integrity en de status (alleen lezen)')
    $lines.Add('')
    if ($null -eq $part -or -not $part.Ok) {
        $lines.Add("- NIET gemeten: $(if ($null -ne $part) { $part.Detail } else { 'het deel is niet gelezen' }).")
        $lines.Add('')
        return @($lines)
    }
    $data = $part.Data
    if ([int] $data.logsize -ge 0 -and [int] $data.maxsize -gt 0) {
        $percent = [int] [math]::Round(100.0 * [double] $data.logsize / [double] $data.maxsize, 0)
        $wrapped = $(if ([int] $data.oldest -gt 1) { "; het oudste record dat er nog is, heeft nummer $($data.oldest) (nummer 1 is de eerste gebeurtenis van het logboek: records ervoor zijn overschreven, want het logboek is circulair)" } elseif ([int] $data.oldest -eq 1) { '; het oudste record is nummer 1: er is nog niets overschreven' } else { '' })
        $lines.Add("- Het logboek Microsoft-Windows-CodeIntegrity/Operational is $($data.logsize) bytes groot bij een maximum van $($data.maxsize) bytes ($percent%), met $($data.records) records$wrapped. $(if ([int] $data.maxsize -eq 67108864) { 'Het maximum is 64 MB: dat heeft het veiligheidsnet gezet (sectie Veiligheidsnet) of de bouw van het image (Build-Policy.ps1, sinds 25 december 2026).' } else { 'Het maximum is niet 64 MB: het veiligheidsnet zette het niet (er was geen net, of het zetten mislukte), het image heeft het niet gebakken (een image van voor 25 december 2026) of het is later veranderd.' })")
    }
    else {
        $lines.Add('- De grootte en het maximum van het logboek Code Integrity zijn NIET (volledig) gelezen: zie de regels CILOG hieronder.')
    }
    $names = @{ 0 = 'uit'; 1 = 'audit'; 2 = 'gehandhaafd' }
    if ([int] $data.usermode -ge 0) {
        $lines.Add("- Win32_DeviceGuard meldt voor App Control van user mode (UsermodeCodeIntegrityPolicyEnforcementStatus): $($data.usermode) ($(if ($names.ContainsKey([int] $data.usermode)) { $names[[int] $data.usermode] } else { 'onbekende waarde' }); 0 uit, 1 audit, 2 gehandhaafd volgens Microsoft Learn, DeviceGuardConfigCodeIntegrityStatus).")
    }
    else {
        $lines.Add('- UsermodeCodeIntegrityPolicyEnforcementStatus uit Win32_DeviceGuard is NIET gelezen.')
    }
    $lines.Add("- Gebeurtenissen 3099 (een beleid is geladen): $(if ([int] $data.events3099 -ge 0) { "$($data.events3099) in het logboek" } else { 'het aantal is niet gelezen' }); hieronder de nieuwste met hun tijd naast de start van WaAppAgent.exe. Een circulair logboek dat vol is, heeft geen gebeurtenissen meer van het begin: dan ontbreken ook de gebeurtenissen van de Azure-agent.")
    $raw = @(Get-LayersRawLine -Part $part -Pattern '^(TIJD|OPSTART|CILOG|DEVICEGUARD|GETAL|CI3099|PADEN|PAD|LAGEN) ')
    if ($raw.Count -gt 0) {
        $lines.Add('')
        $lines.Add('```text')
        foreach ($line in $raw) { $lines.Add($line) }
        $lines.Add('```')
    }
    $lines.Add('')
    return @($lines)
}

# Defender: de instellingen die voor de vraag tellen (real-time bescherming, ASR-regels) en de gebeurtenissen 1121 en 1122.
function Get-LayersDefenderSection {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Layers
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $part = Get-LayersPart -Layers $Layers -Name 'defender'
    $lines.Add('##### Defender: instellingen en gebeurtenissen 1121 en 1122 (alleen lezen)')
    $lines.Add('')
    if ($null -eq $part -or -not $part.Ok) {
        $lines.Add("- NIET gemeten: $(if ($null -ne $part) { $part.Detail } else { 'het deel is niet gelezen' }).")
        $lines.Add('')
        return @($lines)
    }
    $lines.Add("- Alleen DisableRealtimeMonitoring en de regels voor het verkleinen van het aanvalsoppervlak (ASR: AttackSurfaceReductionRules_Ids en _Actions; per regel de eerste acht tekens van het ID en de actie) uit Get-MpPreference; 1121 is een blokkade en 1122 een audit van een ASR-regel (Microsoft Learn). Staat er bij MPPREF 'niet te lezen', dan staat de reden erbij (Get-MpPreference laadt bijvoorbeeld niet in Constrained Language Mode): dan is dat NIET gemeten.")
    $raw = @(Get-LayersRawLine -Part $part -Pattern '^(TIJD|MPPREF|ASR|GETAL|PADEN|PAD|LAGEN) ')
    if ($raw.Count -gt 0) {
        $lines.Add('')
        $lines.Add('```text')
        foreach ($line in $raw) { $lines.Add($line) }
        $lines.Add('```')
    }
    $lines.Add('')
    return @($lines)
}

# De regels van de sectie 'Welke laag deed wat' voor een test-VM. Leeg als de pipeline de lagen niet las (de test-VM bereikte die stap niet). De volgorde: de tijden, de kanarie, de pogingen van de late ronde (de
# officiële uitkomst), de context van de ronde, het logboek en dan de staat van AppLocker en App Control, de gebeurtenissen, het gebruikersveld, WDAC en Defender.
function Get-LayersSectionLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result
    )

    $layers = Get-OptionalProperty -InputObject $Result -Name 'Layers'
    if ($null -eq $layers) {
        return @()
    }
    $mode = [string] (Get-OptionalProperty -InputObject $Result -Name 'AppControlMode' -Default '')
    $acceptance = Get-OptionalProperty -InputObject $Result -Name 'Acceptance'
    $view = Get-AcceptanceRoundsView -Result $Result
    $early = $view.Early
    $earlyAttempted = $view.EarlyAttempted
    $late = $view.Late
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("#### Test-VM $($Result.Index) (gallery $($Result.Gallery), regio $($Result.Region))")
    $lines.Add('')
    $lines.Add('- Alleen gelezen op de VM, in dezelfde run en op dezelfde VM als de aanvalstest (zo kloppen de tijden). De pipeline geeft hier waarnemingen per laag en trekt geen conclusie over het image; wat een gezond image hier toont, is niet vastgesteld.')
    if ($earlyAttempted) {
        $lines.Add("- Direct nadat de VM-agent na de herstart weer antwoordde (voor de probe, de controle van het image en het bewijs) draaide de KANARIE ($($early.When)): hoe snel na het opstarten handhaaft AppLocker? Daarna volgde een momentopname van de tijden. De volledige aanvalstest draait een keer, na het bewijs: dat is de LATE ronde en de uitkomst van de test; de kanarie laat de test nooit mislukken.")
    }
    $count = @(@($layers.Parts) | Where-Object { $_.Ok }).Count
    $lines.Add("- $count van $(@($layers.Parts).Count) delen gelezen na de late ronde$(if (-not $layers.Ok) { '; wat niet gelezen is, staat bij zijn onderdeel als NIET gemeten' } else { '' }).")
    $lines.Add('')

    $lateTimeline = ConvertFrom-LayersTimeline -Part (Get-LayersPart -Layers $layers -Name 'timeline')
    $earlyTimeline = $(if ($earlyAttempted) { ConvertFrom-LayersTimeline -Part (Get-OptionalProperty -InputObject $early -Name 'Timeline') } else { $null })
    foreach ($line in @(Get-LayersTimelineSection -Early $earlyTimeline -Late $lateTimeline -LateRound $late.Info)) { $lines.Add($line) }

    if ($earlyAttempted) {
        $bootEarly = $(if ($null -ne $earlyTimeline) { $earlyTimeline.Boot } else { $null })
        foreach ($line in @(Get-CanarySection -Canary (Get-OptionalProperty -InputObject $early -Name 'Canary') -Boot $bootEarly)) { $lines.Add($line) }
    }

    foreach ($line in @(Get-LayersAttemptSection -Layers $layers -Acceptance $acceptance)) { $lines.Add($line) }
    $lines.Add('- Leeswijzer (Microsoft Learn, Using Event Viewer with AppLocker en Understanding Application Control event IDs): AppLocker 8003 en 8006 betekenen dat het bestand mocht draaien maar met gehandhaafd beleid geblokkeerd zou zijn (audit); 8004 en 8007 betekenen dat AppLocker het blokkeerde; 8002 en 8005 dat AppLocker het toestond. Code Integrity 3076 is hetzelfde voor App Control (audit) en 3077 betekent dat App Control het blokkeerde. Een poging zonder event is niet door een van die lagen gezien: de pipeline kan dan niet zeggen welke laag (of geen) het deed.')
    $lines.Add('')
    $context = @(Get-AcceptanceRoundContext -Log $late.Log)
    if ($context.Count -gt 0) {
        $lines.Add('Wat de late ronde zelf noteerde (de regels met een tijd uit acceptance.log, op de klok van de VM):')
        $lines.Add('')
        $lines.Add('```text')
        foreach ($item in $context) { $lines.Add($item) }
        $lines.Add('```')
        $lines.Add('')
    }

    foreach ($line in @(Get-LayersLogSection -Part $late.LogPart)) { $lines.Add($line) }
    foreach ($line in @(Get-LayersStateSection -Layers $layers -Probe (Get-OptionalProperty -InputObject $Result -Name 'Probe') -Mode $mode -Policies ([string] (Get-OptionalProperty -InputObject $Result -Name 'AppControlPolicies' -Default '')))) { $lines.Add($line) }
    foreach ($line in @(Get-LayersEventSection -Layers $layers)) { $lines.Add($line) }
    foreach ($line in @(Get-LayersUserDataSection -Part (Get-LayersPart -Layers $layers -Name 'userdata'))) { $lines.Add($line) }
    foreach ($line in @(Get-LayersWdacSection -Layers $layers)) { $lines.Add($line) }
    foreach ($line in @(Get-LayersDefenderSection -Layers $layers)) { $lines.Add($line) }
    return @($lines)
}

# Een korte zin voor de regel van de test-VM.
function Get-LayersStatusText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Layers
    )

    if ($null -eq $Layers) { return '' }
    $parts = @(Get-OptionalProperty -InputObject $Layers -Name 'Parts' -Default @())
    $ok = @($parts | Where-Object { $_.Ok }).Count
    $bad = @($parts | Where-Object { -not $_.Ok } | ForEach-Object { $_.Part })
    return "$ok van $($parts.Count) delen gelezen$(if ($bad.Count -gt 0) { " (NIET gelezen: $($bad -join ', '))" } else { '' })"
}

# De waarschuwing bij delen die niet te lezen waren: wat die delen meten, is dan niet gemeten. De test mislukt er niet door: de pipeline beoordeelt hier niets.
function Get-LayersWarning {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Layers
    )

    if ($null -eq $Layers) { return @() }
    $bad = @(@(Get-OptionalProperty -InputObject $Layers -Name 'Parts' -Default @()) | Where-Object { -not $_.Ok })
    if ($bad.Count -eq 0) { return @() }
    $items = @($bad | ForEach-Object { "$($_.Part) ($($_.Detail))" })
    return @("De sectie 'Welke laag deed wat' is niet compleet: $($items -join '; '). Wat die delen meten, is NIET gemeten.")
}
