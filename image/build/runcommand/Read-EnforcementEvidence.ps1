# Read-EnforcementEvidence.ps1 - leest op de test-VM, ALLEEN LEZEN, wat de kanarie bij het opstarten en het AppLocker-bewijs van de eerste start zeggen (Run Command, SYSTEM, Windows PowerShell 5.1, alleen ASCII).
# De pipeline (image/build/StartEvidence.Lib.ps1) draait het in de auditronde na de kanarie, de probe en de herstart en zet de uitkomst in de sectie 'Opstart en AppLocker' van de samenvatting. Aanleiding: op een trage test-VM
# herstelde de kanarie van het image (RISE Boot Canary) AppLocker pas na een herstelstap, en de pipeline las niet welke stap hielp. Dit script verandert niets op de VM en beoordeelt niets. Een deel ($RiseStartPart),
# onder ~3600 tekens (Run Command geeft er hoogstens 4096 terug):
#   enforcement      C:\RISE\state\enforcement.json (de staat van de kanarie): ELK veld (STAAT naam=waarde; de volgorde van het schema eerst, daarna de overige, ook velden die het schema niet kent), een lijst van objecten (de
#                    ladder met de herstelstappen) als een regel per element (LIJST naam nummer sleutel=waarde ...), de metadata (grootte en LastWriteTime) van enforcement.json, boot-canary.log en first-boot.log, de stappen van
#                    first-boot.json (naam, status, code en tijd van elke stap, dus ook applocker-proof), het bewijs van stap 4b zelf (appLockerProof: BEWIJS4B result, code, via, seconden, sinds, klaar, omgezet, het aantal stappen
#                    en BEWIJS4B-STAP per herstelstap: stap, ok, na (seconden) en detail; ontbreekt de eigenschap of is ze null, dan zegt BEWIJS4B ontbreekt dat) en de referentietijden (de start van Windows en de eerste start).
# De logboeken zelf (boot-canary.log en first-boot.log) leest Read-LogPage.ps1, op volle breedte en pagina voor pagina; dit script las ze eerder, maar kortte elke regel in tot ongeveer 170 tot 200 tekens.
# Het script leest geen vaste velden: elk veld dat erin staat, staat er ook uit, zodat een ander formaat van het bestand (een nieuw veld) niets breekt. De pipeline geeft het script voorvoegsels: $RiseStartPart en
# $RiseStartSince (niet gebruikt; het voorvoegsel is gelijk aan dat van Read-StartEvidence.ps1). De uitvoer begint met 'START begin <deel>' en eindigt met RISE-START {"ok":true,"part":"<deel>",...} met alleen getallen,
# codes en true of false. Alles is gemaskeerd en ingekort. Het script gebruikt alleen cmdlets en gewone operators, geen .NET-typen buiten de kern: zo werkt het ook in Constrained Language Mode. Een bron die ontbreekt of niet
# te lezen is, geeft een regel met de reden; het script breekt nooit af. De tests zetten $RiseStartProviders (een hashtable met scriptblokken per bron) en $RiseStartFirstBoot (het pad van first-boot.json).
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$part = 'enforcement'
if (Test-Path variable:RiseStartPart) { $part = ([string] $RiseStartPart).Trim() }
$override = @{}
if (Test-Path variable:RiseStartProviders) { $override = $RiseStartProviders }
$firstBootFile = 'C:\RISE\state\first-boot.json'
if (Test-Path variable:RiseStartFirstBoot) { $firstBootFile = [string] $RiseStartFirstBoot }
$stateFile = 'C:\RISE\state\enforcement.json'
$canaryLogFile = 'C:\RISE\logs\boot-canary.log'
$firstBootLogFile = 'C:\RISE\logs\first-boot.log'

$script:Lines = @()
$script:Chars = 0
$script:Skipped = 0
$script:MaxChars = 3600
$script:Fields = 0
$script:Items = 0

# Maskeert wat niet in een samenvatting van een publieke repository hoort: GUID's (ook zonder streepjes of met accolades), SID's van accounts, profielmappen, e-mailadressen en tenantdomeinen, domein\naam
# en de naam van deze computer met een gebruiker erachter.
function Protect-Text {
    param([AllowNull()][string] $Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $t = $Text
    $t = [regex]::Replace($t, '(?i)\{?[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\}?', '<id>')
    $t = [regex]::Replace($t, '(?i)(?<![0-9a-f])[0-9a-f]{32}(?![0-9a-f])', '<id>')
    $t = [regex]::Replace($t, '(?i)S-1-(?:5-21|12-1|5-5)(?:-[0-9]+)+', 'S-1-<sid>')
    $t = [regex]::Replace($t, '(?i)(\\Users\\)(?!(?:Public|Default|Default User|All Users)(?:\\|$|[\s"''<>|]))([^\\\s"''<>|]+)', '$1<user>')
    $t = [regex]::Replace($t, '[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+', '<upn>')
    $t = [regex]::Replace($t, '(?i)[A-Za-z0-9-]+\.onmicrosoft\.com', '<tenant>.onmicrosoft.com')
    $t = [regex]::Replace($t, '(?i)AzureAD\\[^\s\\,;"''<>]+(?: [A-Za-z][^\s\\,;"''<>]*)?', 'AzureAD\<user>')
    $computer = [string] $env:COMPUTERNAME
    if ($computer.Length -ge 3) {
        $t = [regex]::Replace($t, '(?i)(?<![A-Za-z0-9])' + [regex]::Escape($computer) + '\\[^\s\\,;"''<>$]+', '<computer>\<user>')
    }
    return $t
}

function ConvertTo-Ascii {
    param([AllowNull()][string] $Text, [int] $Max = 400)
    if ($null -eq $Text) { return '' }
    $t = [regex]::Replace($Text, '[\r\n\t]+', ' ')
    $t = [regex]::Replace($t, '[^\x20-\x7E]', '?')
    $t = [regex]::Replace($t, ' {2,}', ' ')
    $t = $t.Trim()
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max - 3) + '...' }
    return $t
}

# Eerst maskeren, dan pas inkorten, zodat een afgekapt ID geen restant achterlaat.
function Get-Excerpt {
    param([AllowNull()][string] $Text, [int] $Max = 150)
    return (ConvertTo-Ascii -Text (Protect-Text -Text $Text) -Max $Max)
}

function Get-ErrorText {
    param($ErrorRecord)
    $message = ''
    try { $message = [string] $ErrorRecord.Exception.Message } catch { $message = 'onbekende fout' }
    return (Get-Excerpt -Text $message -Max 120)
}

# De uitvoer wordt eerst verzameld en pas aan het einde geschreven: zo kan het script de lengte bewaken. Past een regel niet meer binnen de grens, dan valt ze weg en telt Skipped.
function Add-Line {
    param([AllowNull()][string] $Text, [int] $Max = 150)
    $line = Get-Excerpt -Text $Text -Max $Max
    if (($script:Chars + $line.Length + 1) -gt $script:MaxChars) {
        $script:Skipped = $script:Skipped + 1
        return
    }
    $script:Lines += $line
    $script:Chars = $script:Chars + $line.Length + 1
}

# Een eigenschap van een object of een sleutel van een hashtable als tekst ('' als ze er niet is). Select-Object -ExpandProperty werkt in elke taalmodus.
function Get-Scalar {
    param($Object, [string] $Name)
    if ($null -eq $Object) { return '' }
    if ($Object -is [hashtable]) {
        if ($Object.ContainsKey($Name)) { return [string] $Object[$Name] }
        return ''
    }
    $items = @($Object | Select-Object -ExpandProperty $Name -ErrorAction SilentlyContinue)
    if ($items.Count -eq 0) { return '' }
    return [string] $items[0]
}

# Een woord uit de uitvoer van een bron (een naam, een status of een code): letters, cijfers, streepjes, punten en liggende streepjes, hoogstens 40 tekens; leeg wordt '-'.
function ConvertTo-Token {
    param([AllowNull()][string] $Text)
    $t = [regex]::Replace([string] $Text, '[^A-Za-z0-9_.-]', '')
    if ($t.Length -gt 40) { $t = $t.Substring(0, 40) }
    if ($t.Length -eq 0) { return '-' }
    return $t
}

# Een getal uit een bron: alleen cijfers; anders -1.
function ConvertTo-Number {
    param([AllowNull()][string] $Text)
    $n = -1
    if ([regex]::IsMatch([string] $Text, '^[0-9]{1,12}$')) { $n = [int64] $Text }
    return $n
}

# Een tijd als yyyy-MM-ddTHH:mm:ssZ (UTC, op de seconde).
function Format-Stamp {
    param($Time)
    if ($Time -is [datetime]) { return ($Time.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss') + 'Z') }
    return 'onbekend'
}

# Een tijd uit een bron (first-boot.json 2026-12-25T02:05:30Z, een logregel 2026-12-25T02:05:30Z) als yyyy-MM-ddTHH:mm:ssZ; '-' als de tekst geen tijd is.
function ConvertTo-StampField {
    param([AllowNull()][string] $Text)
    $m = [regex]::Match([string] $Text, '^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.\d+)?Z$')
    if ($m.Success) { return ($m.Groups[1].Value + 'Z') }
    return '-'
}

# De bronnen. Een bron lezen: de standaardbron, of de bron die de test meegaf. Het resultaat is @{ Ok; Value } of @{ Ok = $false; Error }.
$script:Default = @{}
$script:Default['Now'] = { Get-Date }
$script:Default['BootTime'] = {
    $os = @(Get-CimInstance -ClassName 'Win32_OperatingSystem' -ErrorAction Stop | Select-Object -First 1)
    if ($os.Count -eq 0) { throw 'Win32_OperatingSystem gaf geen exemplaar' }
    $os[0].LastBootUpTime
}
# De staat van de eerste start (first-boot.json): het begin, het einde, de opstarttijd waarin hij liep, de tijd van de stap apply-profile, de tijd van de stap ervoor (het begin van apply-profile) en elke stap met
# naam, status, code en tijd.
$script:Default['FirstBootFile'] = {
    param($Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw 'first-boot.json bestaat niet' }
    $d = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json
    $applyTime = ''
    $previousTime = ''
    $lastTime = ''
    $steps = @()
    foreach ($step in @($d.steps)) {
        if ((Get-Scalar $step 'name') -eq 'apply-profile') { $applyTime = (Get-Scalar $step 'time'); $previousTime = $lastTime }
        $lastTime = (Get-Scalar $step 'time')
        $steps += @{ Name = (Get-Scalar $step 'name'); Status = (Get-Scalar $step 'status'); Code = (Get-Scalar $step 'code'); Time = (Get-Scalar $step 'time') }
    }
    # Het bewijs van stap 4b (appLockerProof): ontbreekt de eigenschap of is ze null, dan is Proof $null (de stap is nog niet gedaan, of het image is van voor deze eigenschap).
    $proof = $null
    $proofItems = @($d | Select-Object -ExpandProperty appLockerProof -ErrorAction SilentlyContinue)
    if ($proofItems.Count -gt 0 -and $null -ne $proofItems[0]) {
        $one = $proofItems[0]
        $proofSteps = @()
        foreach ($s in @($one | Select-Object -ExpandProperty steps -ErrorAction SilentlyContinue)) {
            $proofSteps += @{ Step = (Get-Scalar $s 'step'); Ok = (Get-Scalar $s 'ok'); After = (Get-Scalar $s 'after'); Detail = (Get-Scalar $s 'detail') }
        }
        $proof = @{ Result = (Get-Scalar $one 'result'); Code = (Get-Scalar $one 'code'); Via = (Get-Scalar $one 'via'); Since = (Get-Scalar $one 'since'); Finished = (Get-Scalar $one 'finished'); Converted = (Get-Scalar $one 'convertedTime'); Seconds = (Get-Scalar $one 'seconds'); Steps = $proofSteps }
    }
    @{ Started = (Get-Scalar $d 'startedTime'); Finished = (Get-Scalar $d 'finishedTime'); BootTime = (Get-Scalar $d 'bootTime'); Apply = $applyTime; Previous = $previousTime; Steps = $steps; Proof = $proof }
}
# De staat van de kanarie: het JSON-object van enforcement.json.
$script:Default['StateJson'] = {
    param($Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw 'het bestand bestaat niet' }
    $text = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
    if ([string]::IsNullOrWhiteSpace($text)) { throw 'het bestand is leeg' }
    $text | ConvertFrom-Json -ErrorAction Stop
}
# Alleen metadata van een bestand: de grootte en de LastWriteTime (UTC).
$script:Default['FileInfo'] = {
    param($Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw 'het bestand bestaat niet' }
    $item = Get-Item -LiteralPath $Path -ErrorAction Stop
    @{ Length = "$($item.Length)"; Time = $item.LastWriteTimeUtc }
}

function Get-Data {
    param([string] $Name, [object[]] $Arguments = @())
    try {
        $block = $null
        if ($override.ContainsKey($Name)) { $block = $override[$Name] } else { $block = $script:Default[$Name] }
        if ($null -eq $block) { throw ('bron ' + $Name + ' is onbekend') }
        $value = & $block @Arguments
        return @{ Ok = $true; Value = $value }
    }
    catch {
        return @{ Ok = $false; Error = (Get-ErrorText -ErrorRecord $_) }
    }
}

# De waarden van een bron als lijst zonder lege elementen: een bron zonder resultaat geeft $null en @($null) zou een lijst met een element zijn.
function Get-ValueList {
    param($Value)
    $items = @()
    foreach ($item in @($Value)) { if ($null -ne $item) { $items = $items + $item } }
    return $items
}

function Get-Now {
    $r = Get-Data -Name 'Now'
    if ($r.Ok -and ($r.Value -is [datetime])) { return $r.Value }
    return (Get-Date)
}

# De referentietijden: de start van Windows en de eerste start (begon, klaar, apply-profile klaar, het einde van de stap ervoor en de opstarttijd waarin de eerste start liep). Geeft de staat van de eerste start
# (of $null) terug, voor de stappen.
function Add-ReferenceLine {
    Add-Line ('TIJD nu=' + (Format-Stamp (Get-Now)))
    $bootRead = Get-Data -Name 'BootTime'
    if ($bootRead.Ok -and ($bootRead.Value -is [datetime])) { Add-Line ('OPSTART tijd=' + (Format-Stamp $bootRead.Value)) }
    elseif ($bootRead.Ok) { Add-Line 'OPSTART niet gelezen (de bron gaf geen tijd)' }
    else { Add-Line ('OPSTART niet gelezen (' + $bootRead.Error + ')') }
    $first = Get-Data -Name 'FirstBootFile' -Arguments @($firstBootFile)
    if ($first.Ok) {
        $v = $first.Value
        Add-Line ('EERSTESTART begon=' + (ConvertTo-StampField (Get-Scalar $v 'Started')) + ' klaar=' + (ConvertTo-StampField (Get-Scalar $v 'Finished')) + ' apply=' + (ConvertTo-StampField (Get-Scalar $v 'Apply')) + ' vorige=' + (ConvertTo-StampField (Get-Scalar $v 'Previous')) + ' opstart=' + (ConvertTo-StampField (Get-Scalar $v 'BootTime'))) -Max 220
        return $v
    }
    Add-Line ('EERSTESTART niet gelezen (' + $first.Error + ')')
    return $null
}

# De namen van de eigenschappen van een object uit JSON, in een vaste volgorde: eerst de genoemde namen (de volgorde van het schema) die er zijn, daarna de overige op alfabet. Get-Member werkt in elke taalmodus.
function Get-OrderedName {
    param($Object, [string[]] $Preferred = @())
    $found = @(Get-Member -InputObject $Object -MemberType NoteProperty -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
    $ordered = @()
    foreach ($name in $Preferred) { if ($found -ccontains $name) { $ordered = $ordered + $name } }
    foreach ($name in $found) { if ($ordered -cnotcontains $name) { $ordered = $ordered + $name } }
    return $ordered
}

# Is de waarde een object met eigenschappen (geen tekst, getal, bool, datum of lijst)?
function Test-ObjectValue {
    param($Value)
    if ($null -eq $Value) { return $false }
    if ($Value -is [string] -or $Value -is [bool] -or $Value -is [datetime] -or $Value -is [int] -or $Value -is [int64] -or $Value -is [object[]]) { return $false }
    return (@(Get-Member -InputObject $Value -MemberType NoteProperty -ErrorAction SilentlyContinue).Count -gt 0)
}

# Een waarde als tekst: null, true, false, een tijd, een getal of een tekst (gemaskeerd en ingekort); met Compact zonder spaties (voor een regel met sleutel=waarde-paren).
function Format-Value {
    param($Value, [int] $Max = 120, [switch] $Compact)
    if ($null -eq $Value) { return 'null' }
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    if ($Value -is [datetime]) { return (Format-Stamp $Value) }
    $text = Get-Excerpt -Text ([string] $Value) -Max $Max
    if ($text.Length -eq 0) { return '(leeg)' }
    if ($Compact) { $text = [regex]::Replace($text, '\s', '_') }
    return $text
}

$script:StateOrder = @('schemaVersion', 'phase', 'state', 'bootTime', 'startedTime', 'time', 'attempts', 'blockedAfterSeconds', 'repairedBy', 'diagnose', 'ladder')
$script:ItemOrder = @('step', 'ok', 'after', 'detail')

# Een lijst in de staat: elk object als een regel LIJST <naam> <nummer> sleutel=waarde ..., de overige waarden (tekst of getallen) samen op een regel STAAT.
function Add-ListEntry {
    param([string] $Name, $Items)
    $scalars = @()
    $number = 0
    foreach ($item in @($Items)) {
        if (Test-ObjectValue -Value $item) {
            $number = $number + 1
            $pairs = @()
            foreach ($key in @(Get-OrderedName -Object $item -Preferred $script:ItemOrder)) {
                $pairs = $pairs + ($key + '=' + (Format-Value -Value $item.$key -Max 170 -Compact))
            }
            Add-Line ('LIJST ' + $Name + ' ' + $number + ' ' + ($pairs -join ' ')) -Max 300
            $script:Items = $script:Items + 1
        }
        else { $scalars = $scalars + (Format-Value -Value $item -Max 40 -Compact) }
    }
    if ($scalars.Count -gt 0) { Add-Line ('STAAT ' + $Name + '=' + ($scalars -join ',')) -Max 200; $script:Fields = $script:Fields + 1 }
    elseif ($number -eq 0) { Add-Line ('STAAT ' + $Name + '=(lege lijst)'); $script:Fields = $script:Fields + 1 }
}

# Elk veld van de staat als een regel STAAT <naam>=<waarde>; een object in een object (een niveau diep) als <naam>.<veld>, een lijst via Add-ListEntry.
function Add-StateEntry {
    param($Object, [string] $Prefix, [int] $Depth)
    foreach ($name in @(Get-OrderedName -Object $Object -Preferred $script:StateOrder)) {
        $value = $Object.$name
        $path = $Prefix + $name
        if ($value -is [object[]]) { Add-ListEntry -Name $path -Items $value; continue }
        if (Test-ObjectValue -Value $value) {
            if ($Depth -lt 1) { Add-StateEntry -Object $value -Prefix ($path + '.') -Depth ($Depth + 1) }
            else { Add-Line ('STAAT ' + $path + '=(object)'); $script:Fields = $script:Fields + 1 }
            continue
        }
        Add-Line ('STAAT ' + $path + '=' + (Format-Value -Value $value -Max 130)) -Max 170
        $script:Fields = $script:Fields + 1
    }
}

# Deel enforcement: zie de kop van dit bestand.
function Invoke-EnforcementPart {
    $stats = @{ fields = 0; items = 0; files = 0; steps = 0 }
    $first = Add-ReferenceLine
    $state = Get-Data -Name 'StateJson' -Arguments @($stateFile)
    if (-not $state.Ok) { Add-Line ('STAAT niet gelezen (' + $state.Error + ')') }
    elseif (-not (Test-ObjectValue -Value $state.Value)) { Add-Line 'STAAT niet gelezen (het bestand is geen JSON-object)' }
    else { Add-StateEntry -Object $state.Value -Prefix '' -Depth 0 }
    $stats.fields = $script:Fields
    $stats.items = $script:Items

    foreach ($spec in @(@('enforcement.json', 'state', $stateFile), @('boot-canary.log', 'logs', $canaryLogFile), @('first-boot.log', 'logs', $firstBootLogFile))) {
        $meta = Get-Data -Name 'FileInfo' -Arguments @($spec[2])
        if (-not $meta.Ok) { Add-Line ('BESTAND naam=' + $spec[0] + ' map=' + $spec[1] + ' niet gelezen (' + $meta.Error + ')'); continue }
        $time = 'onbekend'
        $raw = $null
        if ($meta.Value -is [hashtable]) { $raw = $meta.Value['Time'] }
        if ($raw -is [datetime]) { $time = Format-Stamp $raw }
        Add-Line ('BESTAND naam=' + $spec[0] + ' map=' + $spec[1] + ' grootte=' + (ConvertTo-Number (Get-Scalar $meta.Value 'Length')) + ' tijd=' + $time)
        $stats.files = $stats.files + 1
    }

    if ($null -ne $first) {
        # Het bewijs van stap 4b eerst: de stappen van de eerste start daarna mogen wegvallen als de uitvoer te lang wordt.
        $proof = $first['Proof']
        if ($null -eq $proof) {
            Add-Line 'BEWIJS4B ontbreekt: first-boot.json heeft geen appLockerProof (de stap is nog niet gedaan, of het image is van voor deze eigenschap)'
        }
        else {
            $proofSteps = @(Get-ValueList $proof['Steps'])
            Add-Line ('BEWIJS4B result=' + (ConvertTo-Token (Get-Scalar $proof 'Result')) + ' code=' + (ConvertTo-Token (Get-Scalar $proof 'Code')) + ' via=' + (ConvertTo-Token (Get-Scalar $proof 'Via')) + ' seconden=' + (ConvertTo-Number (Get-Scalar $proof 'Seconds')) + ' sinds=' + (ConvertTo-StampField (Get-Scalar $proof 'Since')) + ' klaar=' + (ConvertTo-StampField (Get-Scalar $proof 'Finished')) + ' omgezet=' + (ConvertTo-StampField (Get-Scalar $proof 'Converted')) + ' stappen=' + $proofSteps.Count) -Max 240
            $shownProof = 0
            foreach ($proofStep in $proofSteps) {
                if ($shownProof -ge 6) { break }
                $shownProof = $shownProof + 1
                $okText = Get-Scalar $proofStep 'Ok'
                $okWord = '-'
                if ($okText -eq 'True') { $okWord = 'ja' } elseif ($okText -eq 'False') { $okWord = 'nee' }
                Add-Line ('BEWIJS4B-STAP ' + $shownProof + ' stap=' + (ConvertTo-Token (Get-Scalar $proofStep 'Step')) + ' ok=' + $okWord + ' na=' + (ConvertTo-Number (Get-Scalar $proofStep 'After')) + ' detail=' + (Get-Excerpt -Text (Get-Scalar $proofStep 'Detail') -Max 130)) -Max 230
            }
            if ($proofSteps.Count -gt $shownProof) { Add-Line ('BEWIJS4B-STAP nog ' + ($proofSteps.Count - $shownProof) + ' stappen niet getoond') }
        }
        $steps = @(Get-ValueList $first['Steps'])
        $shown = 0
        foreach ($step in $steps) {
            if ($shown -ge 14) { break }
            $shown = $shown + 1
            Add-Line ('EERSTESTAP naam=' + (ConvertTo-Token (Get-Scalar $step 'Name')) + ' status=' + (ConvertTo-Token (Get-Scalar $step 'Status')) + ' code=' + (ConvertTo-Token (Get-Scalar $step 'Code')) + ' tijd=' + (ConvertTo-StampField (Get-Scalar $step 'Time')))
        }
        if ($steps.Count -gt $shown) { Add-Line ('EERSTESTAP nog ' + ($steps.Count - $shown) + ' stappen niet getoond') }
        $stats.steps = $steps.Count
    }
    return $stats
}

# --- De uitvoer ---

Add-Line ('START begin ' + $part)
$stats = @{}
$known = @('enforcement')
if ($part -eq 'enforcement') { $stats = Invoke-EnforcementPart }
else { Add-Line ('START onbekend deel: ' + $part) }

foreach ($line in $script:Lines) { Write-Output $line }
if ($script:Skipped -gt 0) { Write-Output ('START uitvoer begrensd: nog ' + $script:Skipped + ' regels niet getoond') }
$partWord = 'unknown'
if ($known -contains $part) { $partWord = $part }
$json = '{"ok":true,"part":"' + $partWord + '"'
foreach ($name in @($stats.Keys | Sort-Object)) { $json = $json + ',"' + $name + '":' + [int] $stats[$name] }
$skippedWord = 'false'
if ($script:Skipped -gt 0) { $skippedWord = 'true' }
$json = $json + ',"limited":' + $skippedWord + '}'
Write-Output ('RISE-START ' + $json)
exit 0
