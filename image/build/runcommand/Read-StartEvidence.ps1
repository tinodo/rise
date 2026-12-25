# Read-StartEvidence.ps1 - leest op de test-VM, ALLEEN LEZEN, wat helpt bij de vraag waarom AppLocker op sommige test-VM's niet handhaaft en op andere wel (Run Command, SYSTEM, Windows PowerShell 5.1, alleen ASCII).
# De pipeline (image/build/StartEvidence.Lib.ps1) draait het in de auditronde na de kanarie, de probe en de herstart, en zet de uitkomst in de sectie 'Opstart en AppLocker' van de samenvatting. Aanleiding: 10 van 10 test-VM's
# volgden 'vm-maken 1,1 tot 1,2 minuten: AppLocker handhaaft; 2,1 tot 2,7 minuten: AppLocker handhaaft niet'. De werkhypothese (NIET gemeten) is dat een VM op een trage (koude) schijf of host de dienst Application Identity op
# een ander moment start en het beleid dan niet oppikt. Dit script verandert niets op de VM en beoordeelt niets. Vier delen ($RiseStartPart), elk onder ~3600 tekens (Run Command geeft er hoogstens 4096 terug):
#   scm        de meldingen 7036, 7040, 7000, 7009, 7011, 7023, 7024, 7031 en 7034 van de dienstenbeheerder (System, Service Control Manager) over de dienst Application Identity (appidsvc) en het stuurprogramma appid, met hun tijd
#              (UTC, op de seconde), naast de referentietijden: de start van Windows (LastBootUpTime), het begin van de eerste start en de stap apply-profile uit first-boot.json (begin, klaar en het einde van de stap ervoor).
#              De pipeline rekent de tijden om naar seconden na het opstarten, na de start van de eerste-start-taak en na apply-profile.
#   applocker  alleen metadata: de bestandsnamen, de grootte en de LastWriteTime in C:\Windows\System32\AppLocker; per collectie onder HKLM\SOFTWARE\Policies\Microsoft\Windows\SrpV2 de EnforcementMode en het aantal
#              regels (alleen tellingen, nooit de regels); HKLM\SYSTEM\CurrentControlSet\Services\AppIDSvc: Start (en DelayedAutostart en Type); en de uitvoer van sc qprotection appidsvc en sc qtriggerinfo appidsvc.
#   host       de vingerafdruk van de host: Win32_Processor.Name, het aantal logische processors en sockets, de tijdzone van Windows en van HKLM\SOFTWARE\Microsoft\Virtual Machine\Guest\Parameters ALLEEN de NAMEN van de
#              waarden (nooit de waarden: die bevatten de naam van de host en ID's).
#   boot       de opstartprestatie van Windows (Microsoft-Windows-Diagnostics-Performance/Operational): de gebeurtenissen 100 (BootTime, MainPathBootTime, BootPostBootTime en een paar tijden van onderdelen, in ms; de nieuwste 6) en de
#              degradatie-gebeurtenissen 101 tot en met 110 (welke app, dienst of driver het opstarten vertraagde en hoeveel ms; de 10 met de langste vertraging van de nieuwste 80), plus de meldingen 7000, 7009 en 7011 (start-timeouts) van
#              de dienstenbeheerder (de nieuwste 30, hoogstens 8 getoond). Zonder venster als de pipeline geen begintijd geeft (dat doet ze niet: gebeurtenissen vroeg in een opstart kunnen een tijd hebben die voor LastBootUpTime ligt, en een venster
#              zou ze weglaten), dus de eerste en de tweede opstart staan er beide in en de tijd laat zien bij welke ze horen. De veldnamen van deze gebeurtenissen komen uit Learn en uit de gebeurtenissen die er al waren: ze zijn
#              NIET op een test-VM gemeten; een veld dat er niet is, ontbreekt, en zonder een bekend veld staan de namen van de velden in de uitvoer.
# De pipeline geeft het script voorvoegsels: $RiseStartPart en $RiseStartSince (het begin van het venster voor de gebeurtenissen, UTC, yyyy-MM-ddTHH:mm:ssZ; mag leeg zijn: dan het hele logboek, de nieuwste meldingen). De uitvoer
# begint met 'START begin <deel>' en eindigt met RISE-START {"ok":true,"part":"<deel>",...} met alleen getallen, codes en true of false. Alles is gemaskeerd en ingekort. Het script gebruikt alleen cmdlets, native opdrachten
# (sc.exe, wevtutil.exe, tzutil.exe) en gewone operators, geen .NET-typen buiten de kern: zo werkt het ook in Constrained Language Mode. Een bron die ontbreekt of niet te lezen is, geeft een regel met de reden; het script
# breekt nooit af. De tests zetten $RiseStartProviders (een hashtable met scriptblokken per bron) en $RiseStartFirstBoot (het pad van first-boot.json).
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$part = 'scm'
if (Test-Path variable:RiseStartPart) { $part = ([string] $RiseStartPart).Trim() }
$sinceText = ''
if (Test-Path variable:RiseStartSince) { $sinceText = [string] $RiseStartSince }
$override = @{}
if (Test-Path variable:RiseStartProviders) { $override = $RiseStartProviders }
$firstBootFile = 'C:\RISE\state\first-boot.json'
if (Test-Path variable:RiseStartFirstBoot) { $firstBootFile = [string] $RiseStartFirstBoot }

$script:Lines = @()
$script:Chars = 0
$script:Skipped = 0
$script:MaxChars = 3600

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

# Een woord uit de uitvoer van een bron (een status of een starttype): letters, cijfers, streepjes en punten, hoogstens 30 tekens; leeg wordt 'unknown'.
function ConvertTo-Word {
    param([AllowNull()][string] $Text)
    $t = [regex]::Replace([string] $Text, '[^A-Za-z0-9_.-]', '')
    if ($t.Length -gt 30) { $t = $t.Substring(0, 30) }
    if ($t.Length -eq 0) { return 'unknown' }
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

# Een tijd uit een bron (een gebeurtenis geeft 2026-12-25T02:05:30.1234567Z, first-boot.json 2026-12-25T02:05:30Z) als yyyy-MM-ddTHH:mm:ssZ; '-' als de tekst geen tijd is.
function ConvertTo-StampField {
    param([AllowNull()][string] $Text)
    $m = [regex]::Match([string] $Text, '^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.\d+)?Z$')
    if ($m.Success) { return ($m.Groups[1].Value + 'Z') }
    return '-'
}

# Een tijd uit een voorvoegsel van de pipeline (yyyy-MM-ddTHH:mm:ssZ), of $null als ze leeg of niet te lezen is. De cast naar [datetime] geeft de lokale tijd van de VM, net als de tijden van de bronnen.
function ConvertFrom-StampText {
    param([AllowNull()][string] $Text)
    if ([string]::IsNullOrEmpty($Text)) { return $null }
    if (-not [regex]::IsMatch($Text, '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$')) { return $null }
    $time = $null
    try { $time = [datetime] $Text } catch { $time = $null }
    return $time
}

# De bronnen. Een bron lezen: de standaardbron, of de bron die de test meegaf. Het resultaat is @{ Ok; Value } of @{ Ok = $false; Error }.
$script:Default = @{}
$script:Default['Now'] = { Get-Date }
$script:Default['BootTime'] = {
    $os = @(Get-CimInstance -ClassName 'Win32_OperatingSystem' -ErrorAction Stop | Select-Object -First 1)
    if ($os.Count -eq 0) { throw 'Win32_OperatingSystem gaf geen exemplaar' }
    $os[0].LastBootUpTime
}
# De staat van de eerste start (first-boot.json): het begin, het einde, de opstarttijd waarin hij liep, de tijd van de stap apply-profile en de tijd van de stap ervoor (het begin van apply-profile).
$script:Default['FirstBootFile'] = {
    param($Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw 'first-boot.json bestaat niet' }
    $d = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json
    $applyTime = ''
    $previousTime = ''
    $lastTime = ''
    foreach ($step in @($d.steps)) {
        if ((Get-Scalar $step 'name') -eq 'apply-profile') { $applyTime = (Get-Scalar $step 'time'); $previousTime = $lastTime }
        $lastTime = (Get-Scalar $step 'time')
    }
    @{ Started = (Get-Scalar $d 'startedTime'); Finished = (Get-Scalar $d 'finishedTime'); BootTime = (Get-Scalar $d 'bootTime'); Apply = $applyTime; Previous = $previousTime }
}
# De uitvoer van sc.exe (qc, qprotection, qtriggerinfo): sc.exe werkt in elke taalmodus.
$script:Default['ScText'] = {
    param($ScArguments)
    $exe = Join-Path $env:SystemRoot 'System32\sc.exe'
    @(& $exe @ScArguments 2>&1 | ForEach-Object { "$_" })
}
# De uitvoer van tzutil.exe /g: de id van de tijdzone van Windows.
$script:Default['TimeZone'] = {
    $exe = Join-Path $env:SystemRoot 'System32\tzutil.exe'
    @(& $exe '/g' 2>&1 | ForEach-Object { "$_" })
}
# Gebeurtenissen als XML-tekst (een element per gebeurtenis): wevtutil qe werkt in elke taalmodus. Oldest geeft de oudste eerst.
$script:Default['Events'] = {
    param($Log, $Ids, $Since, $Max, $Oldest, $Provider)
    @(Invoke-WevtQuery -Log $Log -Query (Get-WevtQuery -Ids @($Ids) -Since $Since -Provider $Provider) -Max $Max -Oldest:([bool] $Oldest))
}
# De meldingen van de dienstenbeheerder over de dienst en het stuurprogramma (de weergavenamen staan in param1 of param2 van de gebeurtenis), de nieuwste eerst.
$script:Default['ScmEvents'] = {
    param($Names, $Since, $Max)
    @(Invoke-WevtQuery -Log 'System' -Query (Get-ScmQuery -Names @($Names) -Since $Since) -Max $Max)
}
# Alleen metadata van de bestanden in C:\Windows\System32\AppLocker: de naam, de grootte en de LastWriteTime (UTC).
$script:Default['AppLockerFiles'] = {
    $dir = Join-Path $env:SystemRoot 'System32\AppLocker'
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { throw 'de map bestaat niet' }
    @(Get-ChildItem -LiteralPath $dir -File -Force -ErrorAction Stop | ForEach-Object { @{ Name = "$($_.Name)"; Length = "$($_.Length)"; Time = $_.LastWriteTimeUtc } })
}
# Per collectie onder SrpV2: de EnforcementMode en het aantal regels (de onderliggende sleutels). Alleen tellingen.
$script:Default['Srpv2'] = {
    $root = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\SrpV2'
    if (-not (Test-Path -LiteralPath $root)) { throw 'de sleutel SrpV2 bestaat niet' }
    @(Get-ChildItem -LiteralPath $root -ErrorAction Stop | ForEach-Object {
            $key = $_.PSPath
            $mode = ''
            $values = @(Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue | Select-Object -ExpandProperty 'EnforcementMode' -ErrorAction SilentlyContinue)
            if ($values.Count -gt 0) { $mode = "$($values[0])" }
            $rules = @(Get-ChildItem -LiteralPath $key -ErrorAction SilentlyContinue).Count
            @{ Collection = "$($_.PSChildName)"; Mode = $mode; Rules = $rules }
        })
}
# De waarden Start, DelayedAutostart en Type van de dienstsleutel van AppIDSvc.
$script:Default['ServiceKey'] = {
    $key = 'HKLM:\SYSTEM\CurrentControlSet\Services\AppIDSvc'
    if (-not (Test-Path -LiteralPath $key)) { throw 'de sleutel van de dienst bestaat niet' }
    $item = Get-ItemProperty -LiteralPath $key -ErrorAction Stop
    $out = @{}
    foreach ($name in 'Start', 'DelayedAutostart', 'Type') {
        $found = @($item | Select-Object -ExpandProperty $name -ErrorAction SilentlyContinue)
        if ($found.Count -gt 0) { $out[$name] = "$($found[0])" } else { $out[$name] = '' }
    }
    $out
}
# De processors: de naam van de eerste, het aantal logische processors (som) en het aantal sockets.
$script:Default['Cpu'] = {
    $all = @(Get-CimInstance -ClassName 'Win32_Processor' -ErrorAction Stop)
    if ($all.Count -eq 0) { throw 'Win32_Processor gaf geen exemplaar' }
    $logical = 0
    foreach ($p in $all) { $n = ConvertTo-Number (Get-Scalar $p 'NumberOfLogicalProcessors'); if ($n -gt 0) { $logical = $logical + $n } }
    @{ Name = (Get-Scalar $all[0] 'Name'); Logical = $logical; Sockets = $all.Count }
}
# ALLEEN de namen van de waarden onder Guest\Parameters (de waarden zelf bevatten de naam van de host en ID's).
$script:Default['GuestNames'] = {
    $key = 'HKLM:\SOFTWARE\Microsoft\Virtual Machine\Guest\Parameters'
    if (-not (Test-Path -LiteralPath $key)) { throw 'de sleutel bestaat niet' }
    @(Get-ItemProperty -LiteralPath $key -ErrorAction Stop | Get-Member -MemberType NoteProperty -ErrorAction Stop | Where-Object { $_.Name -notmatch '^PS' } | Select-Object -ExpandProperty Name)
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

# De gebeurtenissen als XML-tekst: een element per gebeurtenis.
function Get-TimeFilter {
    param($Since)
    if ($null -eq $Since) { return '' }
    return (" and TimeCreated[@SystemTime>='" + $Since.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.000Z') + "']")
}
function Get-WevtQuery {
    param([object[]] $Ids, $Since, [string] $Provider = '')
    $idText = (@($Ids | ForEach-Object { 'EventID=' + $_ }) -join ' or ')
    $providerText = ''
    if ($Provider.Length -gt 0) { $providerText = "Provider[@Name='" + $Provider + "'] and " }
    return ('*[System[' + $providerText + '(' + $idText + ')' + (Get-TimeFilter -Since $Since) + ']]')
}
# De meldingen van de dienstenbeheerder over de gevraagde weergavenamen (alleen namen zonder aanhalingstekens).
function Get-ScmQuery {
    param([string[]] $Names, $Since)
    $ids = (@(7036, 7040, 7000, 7009, 7011, 7023, 7024, 7031, 7034) | ForEach-Object { 'EventID=' + $_ }) -join ' or '
    $conditions = @()
    foreach ($name in @($Names)) {
        if (-not [regex]::IsMatch([string] $name, '^[A-Za-z0-9 ._()-]{1,60}$')) { continue }
        $conditions += ("Data[@Name='param1']='" + $name + "'")
        $conditions += ("Data[@Name='param2']='" + $name + "'")
    }
    if ($conditions.Count -eq 0) { throw 'geen weergavenaam om op te zoeken' }
    return ("*[System[Provider[@Name='Service Control Manager'] and (" + $ids + ')' + (Get-TimeFilter -Since $Since) + '] and EventData[' + ($conditions -join ' or ') + ']]')
}
function Invoke-WevtQuery {
    param([string] $Log, [string] $Query, [int] $Max, [switch] $Oldest)
    $exe = Join-Path $env:SystemRoot 'System32\wevtutil.exe'
    $direction = '/rd:true'
    if ($Oldest) { $direction = '/rd:false' }
    $lines = @(& $exe qe $Log ('/q:' + $Query) ('/c:' + $Max) $direction '/f:xml' 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { throw ('wevtutil qe mislukte (afsluitcode ' + $LASTEXITCODE + ')') }
    return @([regex]::Matches(($lines -join "`n"), '(?s)<Event[ >].*?</Event>') | ForEach-Object { $_.Value })
}
function ConvertFrom-XmlText {
    param([AllowNull()][string] $Text)
    $t = [string] $Text
    $t = $t.Replace('&lt;', '<').Replace('&gt;', '>').Replace('&quot;', '"').Replace('&apos;', "'").Replace('&amp;', '&')
    return $t
}
function Get-XmlData {
    param([string] $Event, [string] $Name)
    $m = [regex]::Match($Event, '(?s)<Data Name=[''"]' + [regex]::Escape($Name) + '[''"]>(.*?)</Data>')
    if ($m.Success) { return (ConvertFrom-XmlText -Text $m.Groups[1].Value) }
    return ''
}
# De namen van alle velden van de gebeurtenis, in de volgorde van het XML.
function Get-XmlDataName {
    param([string] $Xml)
    return @([regex]::Matches($Xml, '<Data Name=[''"]([^''"]+)[''"]') | ForEach-Object { $_.Groups[1].Value })
}
# De tijd van een gebeurtenis (UTC, op de seconde) uit het XML, of '-'.
function Get-EventTime {
    param([string] $Xml)
    $m = [regex]::Match($Xml, '<TimeCreated SystemTime=[''"]([^''"]+)[''"]')
    if ($m.Success) { return (ConvertTo-StampField $m.Groups[1].Value) }
    return '-'
}
function Get-EventId {
    param([string] $Xml)
    $m = [regex]::Match($Xml, '<EventID[^>]*>(\d+)</EventID>')
    if ($m.Success) { return [int] $m.Groups[1].Value }
    return 0
}

# De referentietijden: de start van Windows en de eerste start (begon, klaar, apply-profile klaar, het einde van de stap ervoor en de opstarttijd waarin de eerste start liep).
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
    }
    else { Add-Line ('EERSTESTART niet gelezen (' + $first.Error + ')') }
}

# De weergavenaam van een dienst of stuurprogramma uit sc.exe qc (DISPLAY_NAME); de standaardnaam als ze niet te lezen is of geen gewone naam is.
function Get-DisplayName {
    param([string] $Short, [string] $Default)
    $r = Get-Data -Name 'ScText' -Arguments @(, @('qc', $Short))
    if ($r.Ok) {
        foreach ($line in @($r.Value)) {
            $m = [regex]::Match([string] $line, '^\s*DISPLAY_NAME\s*:\s*(.+?)\s*$')
            if ($m.Success -and [regex]::IsMatch($m.Groups[1].Value, '^[A-Za-z0-9 ._()-]{1,60}$')) { return $m.Groups[1].Value }
        }
    }
    return $Default
}

# De details van een melding van de dienstenbeheerder, per ID. De namen van de velden zijn param1 tot en met param4 (Microsoft Learn: Service Control Manager events).
function Get-ScmDetail {
    param([int] $Id, [string] $Xml)
    $p1 = Get-XmlData -Event $Xml -Name 'param1'
    $p2 = Get-XmlData -Event $Xml -Name 'param2'
    $p3 = Get-XmlData -Event $Xml -Name 'param3'
    if ($Id -eq 7036) { return ('toestand=' + (ConvertTo-Word $p2)) }
    if ($Id -eq 7040) { return ('wijziging=' + (ConvertTo-Word $p2) + '>' + (ConvertTo-Word $p3)) }
    if ($Id -in 7009, 7011) { return ('timeout=' + (ConvertTo-Number $p1)) }
    if ($Id -in 7000, 7023, 7024) { return ('fout=' + (Get-Excerpt -Text $p2 -Max 60)) }
    if ($Id -in 7031, 7034) { return ('aantal=' + (ConvertTo-Number $p2)) }
    return ''
}

# Deel scm: zie de kop van dit bestand.
function Invoke-ScmPart {
    $stats = @{ events = 0 }
    Add-ReferenceLine
    $service = Get-DisplayName -Short 'appidsvc' -Default 'Application Identity'
    $driver = Get-DisplayName -Short 'appid' -Default 'AppID Driver'
    Add-Line ('NAAM bron=dienst kort=appidsvc weergave=' + $service)
    Add-Line ('NAAM bron=stuurprogramma kort=appid weergave=' + $driver)
    $since = ConvertFrom-StampText -Text $sinceText
    $read = Get-Data -Name 'ScmEvents' -Arguments @(@($service, $driver), $since, 60)
    if (-not $read.Ok) { Add-Line ('SCM niet gelezen (' + $read.Error + ')'); return $stats }
    $items = @()
    foreach ($e in @(Get-ValueList $read.Value)) {
        $xml = [string] $e
        $id = Get-EventId -Xml $xml
        $p1 = Get-XmlData -Event $xml -Name 'param1'
        $p2 = Get-XmlData -Event $xml -Name 'param2'
        $source = 'onbekend'
        if (($p1 -eq $service) -or ($p2 -eq $service)) { $source = 'dienst' }
        elseif (($p1 -eq $driver) -or ($p2 -eq $driver)) { $source = 'stuurprogramma' }
        $items += @{ Time = (Get-EventTime -Xml $xml); Id = $id; Source = $source; Detail = (Get-ScmDetail -Id $id -Xml $xml) }
    }
    if ($items.Count -eq 0) { Add-Line 'SCM geen meldingen over de dienst of het stuurprogramma'; return $stats }
    $counts = @{}
    # Hoogstens de 28 nieuwste meldingen staan in de uitvoer (de uitvoer van een Run Command is klein); de telling hieronder gaat over alle gelezen meldingen.
    $sorted = @($items | Sort-Object -Property @{ Expression = { $_.Time } })
    $skip = 0
    if ($sorted.Count -gt 28) { $skip = $sorted.Count - 28 }
    $position = 0
    foreach ($item in $sorted) {
        $position = $position + 1
        $stats.events = $stats.events + 1
        $key = $item.Source + ':' + $item.Id
        if ($counts.ContainsKey($key)) { $counts[$key] = $counts[$key] + 1 } else { $counts[$key] = 1 }
        if ($position -le $skip) { continue }
        Add-Line ('SCM tijd=' + $item.Time + ' id=' + $item.Id + ' bron=' + $item.Source + ' ' + $item.Detail)
    }
    if ($skip -gt 0) { Add-Line ('SCM nog ' + $skip + ' oudere meldingen niet getoond') }
    Add-Line ('SCMTEL ' + ((@($counts.Keys | Sort-Object) | ForEach-Object { $_ + '=' + $counts[$_] }) -join ' ')) -Max 200
    return $stats
}

# Een lijn uit sc.exe voor de samenvatting: GUID's worden de eerste acht tekens (een GUID van een gebeurtenisbron is geen geheim, maar Protect-Text maskeert elke GUID).
function ConvertTo-ScLine {
    param([AllowNull()][string] $Text, [int] $Max = 100)
    $t = [regex]::Replace([string] $Text, '(?i)\{?([0-9a-f]{8})-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\}?', '$1~')
    $t = ConvertTo-Ascii -Text $t -Max $Max
    return $t
}

# Deel applocker: zie de kop van dit bestand.
function Invoke-AppLockerPart {
    $stats = @{ files = 0; collections = 0 }
    Add-Line ('TIJD nu=' + (Format-Stamp (Get-Now)))

    $files = Get-Data -Name 'AppLockerFiles'
    if (-not $files.Ok) { Add-Line ('MAP C:\Windows\System32\AppLocker niet gelezen (' + $files.Error + ')') }
    else {
        $list = @(Get-ValueList $files.Value)
        $stats.files = $list.Count
        Add-Line ('MAP C:\Windows\System32\AppLocker aantal=' + $list.Count)
        $shown = 0
        foreach ($f in @($list | Sort-Object -Property @{ Expression = { Get-Scalar $_ 'Name' } })) {
            if ($shown -ge 12) { break }
            $shown = $shown + 1
            $time = 'onbekend'
            $raw = $null
            if ($f -is [hashtable]) { $raw = $f['Time'] }
            if ($raw -is [datetime]) { $time = Format-Stamp $raw }
            Add-Line ('BESTAND naam=' + (Get-Excerpt -Text (Get-Scalar $f 'Name') -Max 50) + ' grootte=' + (ConvertTo-Number (Get-Scalar $f 'Length')) + ' tijd=' + $time) -Max 150
        }
        if ($list.Count -gt $shown) { Add-Line ('BESTAND nog ' + ($list.Count - $shown) + ' bestanden niet getoond') }
    }

    $policy = Get-Data -Name 'Srpv2'
    if (-not $policy.Ok) { Add-Line ('SRPV2 niet gelezen (' + $policy.Error + ')') }
    else {
        $collections = @(Get-ValueList $policy.Value)
        $stats.collections = $collections.Count
        if ($collections.Count -eq 0) { Add-Line 'SRPV2 de sleutel heeft geen collecties' }
        foreach ($c in $collections) {
            Add-Line ('SRPV2 collectie=' + (ConvertTo-Word (Get-Scalar $c 'Collection')) + ' enforcementmode=' + $(if ((Get-Scalar $c 'Mode') -eq '') { 'afwezig' } else { [string] (ConvertTo-Number (Get-Scalar $c 'Mode')) }) + ' regels=' + (ConvertTo-Number (Get-Scalar $c 'Rules')))
        }
    }

    $key = Get-Data -Name 'ServiceKey'
    if (-not $key.Ok) { Add-Line ('DIENSTSLEUTEL appidsvc niet gelezen (' + $key.Error + ')') }
    else {
        $parts = @()
        foreach ($name in 'Start', 'DelayedAutostart', 'Type') {
            $value = Get-Scalar $key.Value $name
            $parts += ($name.ToLowerInvariant() + '=' + $(if ($value -eq '') { 'afwezig' } else { [string] (ConvertTo-Number $value) }))
        }
        Add-Line ('DIENSTSLEUTEL appidsvc ' + ($parts -join ' '))
    }

    foreach ($query in @(@('qprotection', 'BESCHERMING'), @('qtriggerinfo', 'TRIGGER'))) {
        $sc = Get-Data -Name 'ScText' -Arguments @(, @($query[0], 'appidsvc'))
        if (-not $sc.Ok) { Add-Line ($query[1] + ' appidsvc niet gelezen (' + $sc.Error + ')'); continue }
        $lines = @(@($sc.Value) | ForEach-Object { ConvertTo-ScLine -Text ([string] $_) } | Where-Object { $_.Length -gt 0 })
        if ($lines.Count -eq 0) { Add-Line ($query[1] + ' appidsvc sc ' + $query[0] + ' gaf geen uitvoer'); continue }
        $shown = 0
        foreach ($line in $lines) {
            if ($shown -ge 14) { break }
            $shown = $shown + 1
            Add-Line ($query[1] + ' ' + $line) -Max 120
        }
        if ($lines.Count -gt $shown) { Add-Line ($query[1] + ' nog ' + ($lines.Count - $shown) + ' regels niet getoond') }
    }
    return $stats
}

# Deel host: zie de kop van dit bestand.
function Invoke-HostPart {
    $stats = @{ cpu = 0; names = 0 }
    Add-Line ('TIJD nu=' + (Format-Stamp (Get-Now)))
    $cpu = Get-Data -Name 'Cpu'
    if (-not $cpu.Ok) { Add-Line ('CPU niet gelezen (' + $cpu.Error + ')') }
    else {
        $stats.cpu = 1
        Add-Line ('CPU naam=' + (Get-Excerpt -Text (Get-Scalar $cpu.Value 'Name') -Max 80) + ' logisch=' + (ConvertTo-Number (Get-Scalar $cpu.Value 'Logical')) + ' sockets=' + (ConvertTo-Number (Get-Scalar $cpu.Value 'Sockets'))) -Max 160
    }
    $zone = Get-Data -Name 'TimeZone'
    if (-not $zone.Ok) { Add-Line ('TIJDZONE niet gelezen (' + $zone.Error + ')') }
    else {
        $text = @(@($zone.Value) | Where-Object { ([string] $_).Trim().Length -gt 0 })
        if ($text.Count -gt 0) { Add-Line ('TIJDZONE id=' + (Get-Excerpt -Text ([string] $text[0]) -Max 50)) } else { Add-Line 'TIJDZONE tzutil gaf geen uitvoer' }
    }
    $names = Get-Data -Name 'GuestNames'
    if (-not $names.Ok) { Add-Line ('GASTPARAMETERS niet gelezen (' + $names.Error + ')') }
    else {
        $list = @(Get-ValueList $names.Value | ForEach-Object { ConvertTo-Word ([string] $_) } | Sort-Object)
        $stats.names = $list.Count
        Add-Line ('GASTPARAMETERS aantal=' + $list.Count + ' namen=' + ($list -join ',')) -Max 700
    }
    return $stats
}

# De velden van een gebeurtenis voor de uitvoer: de genoemde namen die er zijn, als naam=waarde (de waarde ingekort en gemaskeerd).
function Get-FieldPair {
    param([string] $Xml, [string[]] $Names, [int] $Max = 40)
    $pairs = @()
    foreach ($name in $Names) {
        $has = [regex]::IsMatch($Xml, '<Data Name=[''"]' + [regex]::Escape($name) + '[''"]')
        if (-not $has) { continue }
        $value = Get-Excerpt -Text (Get-XmlData -Event $Xml -Name $name) -Max $Max
        $value = [regex]::Replace($value, '\s', '_')
        $pairs += ($name + '=' + $(if ($value.Length -gt 0) { $value } else { '-' }))
    }
    return $pairs
}

# Deel boot: zie de kop van dit bestand. De gebeurtenissen 100 (een per opstart), 101 tot en met 110 (de degradaties) en de start-timeouts van de dienstenbeheerder worden elk apart gelezen, de nieuwste eerst, zodat veel degradaties van
# de laatste opstart de eerdere opstart niet verdringen. Van de degradaties toont het script de 10 met de langste vertraging (DegradationTime, anders TotalTime, in ms, als dat veld er is), op volgorde van de tijd; de aantallen
# staan in PRESTATIE. Zo past de uitvoer in een Run Command; wat het script weglaat, zegt het.
function Invoke-BootPart {
    $stats = @{ boot = 0; degradation = 0; timeouts = 0 }
    Add-ReferenceLine
    $since = ConvertFrom-StampText -Text $sinceText
    $log = 'Microsoft-Windows-Diagnostics-Performance/Operational'
    $known = @('BootTime', 'MainPathBootTime', 'BootPostBootTime', 'BootKernelInitTime', 'BootDriverInitTime', 'BootSmssInitTime', 'BootCriticalServicesInitTime', 'BootNumStartupApps', 'OSLoaderDuration')
    $boots = Get-Data -Name 'Events' -Arguments @($log, @(100), $since, 6, $false, '')
    $degradations = Get-Data -Name 'Events' -Arguments @($log, @(101..110), $since, 80, $false, '')
    $timeouts = Get-Data -Name 'Events' -Arguments @('System', @(7000, 7009, 7011), $since, 30, $false, 'Service Control Manager')

    $bootList = @()
    if ($boots.Ok) { $bootList = @(Get-ValueList $boots.Value | Sort-Object -Property @{ Expression = { Get-EventTime -Xml ([string] $_) } }) }
    $degradationList = @()
    if ($degradations.Ok) { $degradationList = @(Get-ValueList $degradations.Value) }
    $timeoutList = @()
    if ($timeouts.Ok) { $timeoutList = @(Get-ValueList $timeouts.Value | Sort-Object -Property @{ Expression = { Get-EventTime -Xml ([string] $_) } }) }
    $stats.boot = $bootList.Count
    $stats.degradation = $degradationList.Count
    $stats.timeouts = $timeoutList.Count
    Add-Line ('PRESTATIE gelezen: opstarttijden=' + $bootList.Count + ' degradaties=' + $degradationList.Count + ' scm-timeouts=' + $timeoutList.Count + $(if ($null -eq $since) { ' (de nieuwste, zonder venster)' } else { ' (de nieuwste in het venster)' }))

    if (-not $boots.Ok) { Add-Line ('OPSTARTTIJD niet gelezen (' + $boots.Error + ')') }
    elseif ($bootList.Count -eq 0) { Add-Line 'OPSTARTTIJD geen gebeurtenis 100 in het logboek' }
    foreach ($e in $bootList) {
        $xml = [string] $e
        $time = Get-EventTime -Xml $xml
        $pairs = @(Get-FieldPair -Xml $xml -Names $known -Max 12)
        if ($pairs.Count -gt 0) { Add-Line ('OPSTARTTIJD tijd=' + $time + ' id=100 ' + ($pairs -join ' ')) -Max 260 }
        else { Add-Line ('OPSTARTTIJD tijd=' + $time + ' id=100 geen bekend veld; velden=' + ((@(Get-XmlDataName -Xml $xml) | Select-Object -First 12) -join ',')) -Max 260 }
    }

    # De start-timeouts van de dienstenbeheerder over alle diensten: dus ook de eerste opstart. 7000: de dienst startte niet (param1 is de dienst); 7009 en 7011: de tijd (param1, ms) en de dienst (param2).
    if (-not $timeouts.Ok) { Add-Line ('SCMTIMEOUT niet gelezen (' + $timeouts.Error + ')') }
    elseif ($timeoutList.Count -eq 0) { Add-Line 'SCMTIMEOUT geen meldingen 7000, 7009 of 7011 in het logboek' }
    $shownTimeouts = 0
    foreach ($e in $timeoutList) {
        if ($shownTimeouts -ge 8) { break }
        $shownTimeouts = $shownTimeouts + 1
        $xml = [string] $e
        $id = Get-EventId -Xml $xml
        $name = $(if ($id -eq 7000) { Get-XmlData -Event $xml -Name 'param1' } else { Get-XmlData -Event $xml -Name 'param2' })
        Add-Line ('SCMTIMEOUT tijd=' + (Get-EventTime -Xml $xml) + ' id=' + $id + ' dienst=' + ([regex]::Replace((Get-Excerpt -Text $name -Max 50), '\s', '_')) + ' ' + (Get-ScmDetail -Id $id -Xml $xml)) -Max 200
    }
    if ($timeoutList.Count -gt $shownTimeouts) { Add-Line ('SCMTIMEOUT nog ' + ($timeoutList.Count - $shownTimeouts) + ' meldingen niet getoond') }

    if (-not $degradations.Ok) { Add-Line ('DEGRADATIE niet gelezen (' + $degradations.Error + ')') }
    elseif ($degradationList.Count -eq 0) { Add-Line 'DEGRADATIE geen gebeurtenissen 101 tot en met 110 in het logboek' }
    $items = @()
    foreach ($e in $degradationList) {
        $xml = [string] $e
        $ms = ConvertTo-Number (Get-XmlData -Event $xml -Name 'DegradationTime')
        if ($ms -lt 0) { $ms = ConvertTo-Number (Get-XmlData -Event $xml -Name 'TotalTime') }
        $items += @{ Xml = $xml; Ms = $ms; Time = (Get-EventTime -Xml $xml) }
    }
    $top = @($items | Sort-Object -Property @{ Expression = { $_.Ms }; Descending = $true } | Select-Object -First 10)
    foreach ($item in @($top | Sort-Object -Property @{ Expression = { $_.Time } })) {
        $xml = [string] $item.Xml
        $id = Get-EventId -Xml $xml
        $pairs = @(Get-FieldPair -Xml $xml -Names @('Name', 'FriendlyName', 'Version', 'TotalTime', 'DegradationTime', 'StartTime') -Max 40)
        if ($pairs.Count -gt 0) { Add-Line ('DEGRADATIE tijd=' + $item.Time + ' id=' + $id + ' ' + ($pairs -join ' ')) -Max 180 }
        else { Add-Line ('DEGRADATIE tijd=' + $item.Time + ' id=' + $id + ' geen bekend veld; velden=' + ((@(Get-XmlDataName -Xml $xml) | Select-Object -First 8) -join ',')) -Max 180 }
    }
    if ($degradationList.Count -gt $top.Count) { Add-Line ('DEGRADATIE nog ' + ($degradationList.Count - $top.Count) + ' gebeurtenissen niet getoond (alleen de 10 met de langste vertraging)') }
    return $stats
}

# --- De uitvoer ---

Add-Line ('START begin ' + $part)
$stats = @{}
$known = @('scm', 'applocker', 'host', 'boot')
if ($part -eq 'scm') { $stats = Invoke-ScmPart }
elseif ($part -eq 'applocker') { $stats = Invoke-AppLockerPart }
elseif ($part -eq 'host') { $stats = Invoke-HostPart }
elseif ($part -eq 'boot') { $stats = Invoke-BootPart }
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
