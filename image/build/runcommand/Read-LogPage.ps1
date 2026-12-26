# Read-LogPage.ps1 - leest op de test-VM, ALLEEN LEZEN, een stuk (een pagina) van een logboek van RISE in C:\RISE\logs op VOLLE breedte (Run Command, SYSTEM, Windows PowerShell 5.1, alleen ASCII, ook in Constrained Language Mode).
# De pipeline (image/build/LogPages.Lib.ps1) roept het zo vaak aan als nodig is en zet de regels in een codeblok in de sectie 'Diagnose eerste start' en in 'Opstart en AppLocker'. Aanleiding: de regels van first-boot.log en
# boot-canary.log werden in de samenvatting afgekapt op ongeveer 70 tekens (Run Command geeft hoogstens 4096 tekens terug en een regel werd korter gemaakt om er meer in te krijgen), terwijl de regels over AppLocker (de stappen van
# de herstelladder, de momentopnamen, de omgezette bestanden, Srp\Gp, SrpV2, Registry.pol en gpt.ini) juist helemaal nodig zijn. Dit script kort een regel daarom nauwelijks in (tot 1200 tekens) en geeft in plaats daarvan minder
# regels per aanroep. De pagina's lopen van het EINDE van het logboek naar het begin: de eerste aanroep geeft de nieuwste regels (daar staat waarom de eerste start mislukte), de volgende de regels daarvoor.
# Voorvoegsels van de pipeline ($RiseLogFile, $RiseLogIndex, $RiseLogFilter, $RiseLogTo, $RiseLogFloor en $RiseLogTail):
#   $RiseLogFile     de naam van het logboek in C:\RISE\logs (letters, cijfers, punten, streepjes en liggende streepjes: nooit een pad); leeg betekent: gebruik $RiseLogIndex;
#   $RiseLogIndex    het nummer van het logboek, het nieuwste eerst op LastWriteTime (1 is het nieuwste); alleen gebruikt als $RiseLogFile leeg is;
#   $RiseLogFilter   all (elke regel) of applocker (alleen de regels over AppLocker, Application Identity, het bewijs van de omzetting, de herstelladder en de beleidslaag: Srp\Gp, SrpV2, Registry.pol en gpt.ini);
#   $RiseLogTo       de pagina eindigt vlak voor dit nummer (de plek na het filter, zonder dit nummer): -1 is het einde van het logboek; de pipeline geeft hier het veld from van de vorige pagina;
#   $RiseLogFloor    het laagste nummer dat nog gelezen mag worden (het begin van het venster): -1 is hoogstens de laatste $RiseLogTail regels; de pipeline geeft hier het veld floor van de eerste pagina;
#   $RiseLogTail     het venster van de eerste pagina: hoogstens de laatste zoveel regels na het filter (standaard 200).
# Een logboek dat tijdens het lezen groeit, verschuift niets: de nummers tellen vanaf het begin en er komen alleen regels aan het eind bij.
# De uitvoer begint met 'LOGPAGE begin <naam>' en eindigt met RISE-LOGPAGE {"ok":true,"file":"<naam>","filter":"all","read":true,"total":N,"selected":N,"floor":N,"from":N,"to":N,"count":N,"more":true,"cut":N} met alleen getallen,
# woorden en true of false. Elke regel van het logboek is een regel 'L <nummer> <tijd> <tekst>' (op volgorde van het logboek): het nummer is de plek na het filter, de tijd is yyyy-MM-ddTHH:mm:ssZ of een streepje en de tekst
# is de regel zoals het logboek haar heeft (zonder de tijd en zonder [INFO]), gemaskeerd (GUID's, SID's, profielmappen, e-mailadressen, tenantdomeinen, de computernaam met een gebruiker erachter) en in ASCII. Een pagina past in
# ~3600 tekens; 'more' zegt dat er daarvoor nog regels van het venster zijn. Een logboek dat er niet is of niet te lezen is, geeft een regel met de reden. Het script gebruikt alleen cmdlets en gewone operators, geen .NET-typen
# buiten de kern: zo werkt het ook in Constrained Language Mode. De tests zetten $RiseLogRoot (in plaats van C:\RISE\logs) en $RiseLogProviders (een hashtable met scriptblokken per bron: LogList en LogLines).
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$file = ''
if (Test-Path variable:RiseLogFile) { $file = ([string] $RiseLogFile).Trim() }
$index = 0
if (Test-Path variable:RiseLogIndex) { $index = [int] $RiseLogIndex }
$filter = 'all'
if (Test-Path variable:RiseLogFilter) { $filter = ([string] $RiseLogFilter).Trim() }
$to = -1
if (Test-Path variable:RiseLogTo) { $to = [int] $RiseLogTo }
$floorIn = -1
if (Test-Path variable:RiseLogFloor) { $floorIn = [int] $RiseLogFloor }
$tail = 200
if (Test-Path variable:RiseLogTail) { $tail = [int] $RiseLogTail }
$root = 'C:\RISE\logs'
if (Test-Path variable:RiseLogRoot) { $root = [string] $RiseLogRoot }
$override = @{}
if (Test-Path variable:RiseLogProviders) { $override = $RiseLogProviders }

$script:Lines = @()
$script:Chars = 0
$script:MaxChars = 3600
$script:MaxLine = 1200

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

function Get-Smaller {
    param([int] $A, [int] $B)
    if ($A -lt $B) { return $A }
    return $B
}

function Get-Larger {
    param([int] $A, [int] $B)
    if ($A -gt $B) { return $A }
    return $B
}

# Een woord voor de resultaatregel: letters, cijfers, punten, streepjes en liggende streepjes, hoogstens 60 tekens.
function ConvertTo-Token {
    param([AllowNull()][string] $Text)
    $t = [regex]::Replace([string] $Text, '[^A-Za-z0-9_.-]', '')
    if ($t.Length -gt 60) { $t = $t.Substring(0, 60) }
    if ($t.Length -eq 0) { return '-' }
    return $t
}

# De bronnen. Een bron lezen: de standaardbron, of de bron die de test meegaf. Het resultaat is @{ Ok; Value } of @{ Ok = $false; Error }.
$script:Default = @{}
# De logboeken in de map, het nieuwste eerst: de namen van de bestanden.
$script:Default['LogList'] = {
    param($Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { throw 'de map bestaat niet' }
    @(Get-ChildItem -LiteralPath $Path -File -ErrorAction Stop | Sort-Object -Property LastWriteTimeUtc -Descending | Select-Object -ExpandProperty Name)
}
# De regels van een logboek, een tekst per regel.
$script:Default['LogLines'] = {
    param($Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw 'het bestand bestaat niet' }
    @(Get-Content -LiteralPath $Path -ErrorAction Stop | ForEach-Object { "$_" })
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

# Hoort een regel bij het filter applocker? Alles over AppLocker, Application Identity, het bewijs van de omzetting (stap 4b), de herstelladder en de beleidslaag (Srp\Gp, SrpV2, Registry.pol, gpt.ini), de momentopnamen,
# de omgezette bestanden, de gebeurtenissen 8001 en de eerste start zelf.
function Test-AppLockerLine {
    param([string] $Text)
    return [regex]::IsMatch($Text, '(?i)applocker|appid|\b4b\b|bewijs|herstelladder|herstelstap|ladder|policyconverter|converter|momentopname|snapshot|omgezette|omzetting|exe\.applocker|srpv2|\bsrp\b|srp\\gp|registry\.pol|gpt\.ini|grouppolicy|gpupdate|beleidslaag|policylayer|8001|eerste start')
}

# De uitvoer wordt eerst verzameld en pas aan het einde geschreven: zo kan het script de lengte bewaken.
function Add-Line {
    param([AllowNull()][string] $Text, [int] $Max = 400)
    $line = Get-Excerpt -Text $Text -Max $Max
    $script:Lines += $line
    $script:Chars = $script:Chars + $line.Length + 1
}

$known = @('all', 'applocker')
$ok = $true
$reason = ''
if (($file.Length -eq 0 -and $index -lt 1) -or ($file.Length -gt 0 -and -not [regex]::IsMatch($file, '^[A-Za-z0-9][A-Za-z0-9._-]{0,59}$'))) { $ok = $false; $reason = 'file' }
elseif ($known -cnotcontains $filter) { $ok = $false; $reason = 'filter' }
elseif ($tail -lt 1 -or $tail -gt 5000) { $ok = $false; $reason = 'tail' }
elseif ($to -lt -1 -or $floorIn -lt -1) { $ok = $false; $reason = 'range' }

$name = '-'
$notes = @()
$read = $false
$total = 0
$selected = 0
$count = 0
$more = $false
$cut = 0
$floor = 0
$from = 0
$end = 0
if ($ok) {
    if ($file.Length -gt 0) { $name = $file }
    else {
        $list = Get-Data -Name 'LogList' -Arguments @($root)
        if (-not $list.Ok) { $notes = $notes + ('LOGPAGE niet gelezen (' + $list.Error + ')') }
        else {
            $names = @(Get-ValueList $list.Value)
            if ($names.Count -lt $index) { $notes = $notes + ('LOGPAGE geen logboek ' + $index + ' (er zijn ' + $names.Count + ' bestand(en) in de map)') }
            else { $name = ConvertTo-Token ([string] $names[$index - 1]) }
        }
    }
}
Add-Line ('LOGPAGE begin ' + $name)
foreach ($note in $notes) { Add-Line $note }
if ($ok -and $name -ne '-') {
    $path = $root + '\' + $name
    $logRead = Get-Data -Name 'LogLines' -Arguments @($path)
    if (-not $logRead.Ok) { Add-Line ('LOGPAGE niet gelezen (' + $logRead.Error + ')') }
    else {
        $read = $true
        $all = @(Get-ValueList $logRead.Value | Where-Object { ([string] $_).Trim().Length -gt 0 })
        $total = $all.Count
        $chosen = $all
        if ($filter -ceq 'applocker') { $chosen = @($all | Where-Object { Test-AppLockerLine -Text ([string] $_) }) }
        $selected = $chosen.Count
        $end = $selected
        if ($to -ge 0) { $end = Get-Smaller -A $selected -B $to }
        $floor = $floorIn
        if ($floor -lt 0) { $floor = Get-Larger -A 0 -B ($end - $tail) }
        $floor = Get-Smaller -A $floor -B $end
        $from = $end
        if ($selected -eq 0) { Add-Line 'LOGPAGE geen regel (het logboek is leeg of geen regel past bij het filter)' }
        $budget = $script:MaxChars - $script:Chars - 400
        $used = 0
        $page = @()
        for ($i = $end - 1; $i -ge $floor; $i--) {
            $raw = [string] $chosen[$i]
            $time = '-'
            $text = $raw
            $m = [regex]::Match($raw, '^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.\d+)?Z\s+(?:\[INFO\]\s+)?(.*)$')
            if ($m.Success) { $time = $m.Groups[1].Value + 'Z'; $text = $m.Groups[2].Value }
            $excerpt = Get-Excerpt -Text $text -Max $script:MaxLine
            $row = 'L ' + $i + ' ' + $time + ' ' + $excerpt
            if ((($used + $row.Length + 1) -gt $budget) -and ($count -gt 0)) { break }
            if (($used + $row.Length + 1) -gt $budget) { $row = $row.Substring(0, (Get-Smaller -A $row.Length -B $budget) - 3) + '...' }
            if (($excerpt.Length -ge $script:MaxLine) -and $excerpt.EndsWith('...')) { $cut = $cut + 1 }
            $page = @($row) + $page
            $used = $used + $row.Length + 1
            $count = $count + 1
            $from = $i
        }
        foreach ($row in $page) { $script:Lines += $row }
        $more = ($from -gt $floor)
    }
}

foreach ($line in $script:Lines) { Write-Output $line }
$fileWord = ConvertTo-Token $name
$filterWord = 'all'
if ($known -ccontains $filter) { $filterWord = $filter }
if ($ok) {
    $readWord = 'false'
    if ($read) { $readWord = 'true' }
    $moreWord = 'false'
    if ($more) { $moreWord = 'true' }
    Write-Output ('RISE-LOGPAGE {"ok":true,"file":"' + $fileWord + '","filter":"' + $filterWord + '","read":' + $readWord + ',"total":' + $total + ',"selected":' + $selected + ',"floor":' + $floor + ',"from":' + $from + ',"to":' + $end + ',"count":' + $count + ',"more":' + $moreWord + ',"cut":' + $cut + '}')
}
else {
    Write-Output ('RISE-LOGPAGE {"ok":false,"reason":"' + (ConvertTo-Token $reason) + '"}')
}
exit 0
