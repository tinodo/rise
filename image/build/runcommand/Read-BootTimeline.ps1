# Read-BootTimeline.ps1 - leest op de test-VM WANNEER het opstarten, de eerste start, AppIDSvc en AppLocker iets deden (Run Command, SYSTEM, Windows PowerShell 5.1, alleen ASCII, alleen lezen). De pipeline
# (image/build/AppControlLayers.Lib.ps1 en AcceptanceRounds.Lib.ps1) draait het direct na de kanarie (de stap na de herstart) en na de late ronde van de aanvalstest, en zet de uitkomst in de sectie 'Welke laag deed wat' van de samenvatting.
# Aanleiding: in de eerste auditbouw (2026.12.4) werden 20 van 35 pogingen toegestaan en in een latere testrun op hetzelfde image 26 geblokkeerd: handhaaft AppLocker soms niet, bijvoorbeeld vlak na het opstarten?
# Het script verandert niets op de VM en beoordeelt niets. Twee delen ($RiseTimelinePart), elk onder ~3600 tekens (Run Command geeft er hoogstens 4096 terug):
#   timeline  de tijden op de klok van de VM (UTC, op de seconde): de start van Windows (LastBootUpTime), first-boot.json (uitkomst, poging, begin, klaar, de tijd van de stap apply-profile en die van de stap ervoor, vorige=), de toestand van AppIDSvc en de driver appid, wanneer
#             AppIDSvc in de toestand running kwam (System, Service Control Manager 7036; zonder die melding de starttijd van het proces dat de dienst draait), ALLE gebeurtenissen 8001 (het AppLocker-beleid
#             is toegepast) met hun tijd (de nieuwste 20 per logboek), per ID de eerste en de laatste gebeurtenis, de eerste gebeurtenis 8002 en 8004 van een SYSTEM-proces en van een studentproces (volgens
#             TargetUser in UserData) en de tijden van de gebeurtenissen 3099 (een Code Integrity-beleid is geladen).
#   userdata  een ruwe, gemaskeerde UserData van een gebeurtenis 8002 en een van 8004 (veldnamen en waarden, zonder namen en SID's): zo wordt het veld TargetUser gemeten. Bij voorkeur de nieuwste gebeurtenis
#             van een student in het venster, anders de nieuwste.
# De pipeline geeft het script voorvoegsels: $RiseTimelinePart en $RiseTimelineSince (het begin van het venster waarin de student-gebeurtenissen worden gezocht, UTC, yyyy-MM-ddTHH:mm:ssZ; mag leeg zijn: dan zijn
# er geen student-gebeurtenissen om te zoeken). De uitvoer begint met 'LAGEN begin <deel>' en eindigt met RISE-LAYERS {"ok":true,"part":"<deel>",...} met alleen getallen, codes en true of false.
# De student is de tijdelijke gebruiker van de aanvalstest: die wordt na de test verwijderd, dus een lokale SID met een RID van 1000 of hoger die bij geen bestaand account hoort, is de student (afgeleid, niet
# gemeten). Alles is gemaskeerd en ingekort. Het script gebruikt alleen cmdlets, native opdrachten (sc.exe, wevtutil.exe) en gewone operators, geen .NET-typen buiten de kern: zo werkt het ook in Constrained
# Language Mode (ToXml() op een gebeurtenis niet: de XML komt van wevtutil qe). Een bron die ontbreekt of niet te lezen is, geeft een regel met de reden; het script breekt nooit af. De tests zetten
# $RiseTimelineProviders (een hashtable met scriptblokken per bron) en $RiseTimelineFirstBoot (het pad van first-boot.json).
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$part = 'timeline'
if (Test-Path variable:RiseTimelinePart) { $part = ([string] $RiseTimelinePart).Trim() }
$sinceText = ''
if (Test-Path variable:RiseTimelineSince) { $sinceText = [string] $RiseTimelineSince }
$override = @{}
if (Test-Path variable:RiseTimelineProviders) { $override = $RiseTimelineProviders }
$firstBootFile = 'C:\RISE\state\first-boot.json'
if (Test-Path variable:RiseTimelineFirstBoot) { $firstBootFile = [string] $RiseTimelineFirstBoot }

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

# Een woord uit de uitvoer van een bron (een status of een starttype): alleen letters, hoogstens 24 tekens; leeg wordt 'unknown'.
function ConvertTo-Word {
    param([AllowNull()][string] $Text)
    $t = [regex]::Replace([string] $Text, '[^A-Za-z_]', '')
    if ($t.Length -gt 24) { $t = $t.Substring(0, 24) }
    if ($t.Length -eq 0) { return 'unknown' }
    return $t
}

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

# De bronnen. Een bron lezen: de standaardbron, of de bron die de test meegaf. Het resultaat is @{ Ok; Value } of @{ Ok = $false; Error }.
$script:Default = @{}
$script:Default['Now'] = { Get-Date }
$script:Default['BootTime'] = {
    $os = @(Get-CimInstance -ClassName 'Win32_OperatingSystem' -ErrorAction Stop | Select-Object -First 1)
    if ($os.Count -eq 0) { throw 'Win32_OperatingSystem gaf geen exemplaar' }
    $os[0].LastBootUpTime
}
# De staat van de eerste start (first-boot.json): de uitkomst, de poging, het begin, het einde, de opstarttijd waarin hij liep, de tijd van de stap apply-profile en de tijd van de stap ervoor (het begin van apply-profile).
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
    @{ Result = (Get-Scalar $d 'result'); Attempts = (Get-Scalar $d 'attempts'); Started = (Get-Scalar $d 'startedTime'); Finished = (Get-Scalar $d 'finishedTime'); BootTime = (Get-Scalar $d 'bootTime'); PendingReboot = (Get-Scalar $d 'pendingReboot'); Apply = $applyTime; Previous = $previousTime }
}
$script:Default['AppId'] = {
    $service = Get-Service -Name 'appidsvc' -ErrorAction Stop
    @{ Status = "$($service.Status)"; StartType = "$($service.StartType)"; DisplayName = "$($service.DisplayName)" }
}
# De uitvoer van sc.exe (query en queryex): sc.exe werkt in elke taalmodus.
$script:Default['ScText'] = {
    param($ScArguments)
    $exe = Join-Path $env:SystemRoot 'System32\sc.exe'
    @(& $exe @ScArguments 2>&1 | ForEach-Object { "$_" })
}
# De gebeurtenissen 7036 van Service Control Manager (een dienst kwam in de toestand running of stopped) voor de dienst met deze weergavenaam, de nieuwste eerst: de tijd (UTC) en de toestand zoals Windows
# hem noemt (param2). De weergavenaam komt uit Get-Service; dat is de naam die Windows in param1 zet.
$script:Default['ServiceStateEvents'] = {
    param($DisplayName, $Max)
    $query = "*[System[Provider[@Name='Service Control Manager'] and (EventID=7036)]]"
    $events = @(Invoke-WevtQuery -Log 'System' -Query $query -Max $Max)
    @($events | ForEach-Object {
            $e = [string] $_
            if ((Get-XmlData -Event $e -Name 'param1') -eq $DisplayName) {
                @{ Time = (Get-EventTime -Xml $e); State = (Get-XmlData -Event $e -Name 'param2') }
            }
        })
}
# Wanneer het proces is gestart dat een dienst draait: sc.exe queryex geeft de PID en Get-Process de starttijd. Een dienst die niet draait, heeft geen PID.
$script:Default['ServiceProcess'] = {
    param($Name)
    $exe = Join-Path $env:SystemRoot 'System32\sc.exe'
    $processId = 0
    foreach ($line in @(& $exe queryex $Name 2>&1 | ForEach-Object { "$_" })) {
        $m = [regex]::Match([string] $line, '^\s*PID\s+:\s+(\d+)')
        if ($m.Success) { $processId = [int] $m.Groups[1].Value }
    }
    if ($processId -le 0) { throw 'de dienst draait niet (geen PID)' }
    $found = @(Get-Process -Id $processId -ErrorAction Stop)
    @{ Start = $found[0].StartTime }
}
# Gebeurtenissen als XML-tekst (een element per gebeurtenis): wevtutil qe werkt in elke taalmodus. Oldest geeft de oudste eerst.
$script:Default['Events'] = {
    param($Log, $Ids, $Since, $Max, $Oldest)
    @(Invoke-WevtQuery -Log $Log -Query (Get-WevtQuery -Ids @($Ids) -Since $Since) -Max $Max -Oldest:([bool] $Oldest))
}
# De SID's van de lokale accounts die er nu zijn. De tijdelijke gebruiker van de aanvalstest wordt na de test verwijderd: zijn SID staat dus niet in deze lijst.
$script:Default['LocalSids'] = {
    @(Get-LocalUser -ErrorAction Stop | ForEach-Object { "$($_.SID)" })
}
# De terugval als Get-LocalUser niet laadt (de module LocalAccounts): de lokale accounts via CIM.
$script:Default['LocalSidsCim'] = {
    @(Get-CimInstance -ClassName 'Win32_UserAccount' -Filter 'LocalAccount=True' -ErrorAction Stop | ForEach-Object { "$($_.SID)" })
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

# Een tijd uit een voorvoegsel van de pipeline (yyyy-MM-ddTHH:mm:ssZ), of $null als ze leeg of niet te lezen is. De cast naar [datetime] geeft de lokale tijd van de VM, net als de tijden van de bronnen.
function ConvertFrom-StampText {
    param([AllowNull()][string] $Text)
    if ([string]::IsNullOrEmpty($Text)) { return $null }
    if (-not [regex]::IsMatch($Text, '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$')) { return $null }
    $time = $null
    try { $time = [datetime] $Text } catch { $time = $null }
    return $time
}

# De gebeurtenissen als XML-tekst: een element per gebeurtenis.
function Get-WevtQuery {
    param([object[]] $Ids, $Since)
    $idText = (@($Ids | ForEach-Object { 'EventID=' + $_ }) -join ' or ')
    $query = '*[System[(' + $idText + ')'
    if ($null -ne $Since) { $query = $query + " and TimeCreated[@SystemTime>='" + $Since.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.000Z') + "']" }
    return ($query + ']]')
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
# De tijd van een gebeurtenis (UTC, op de seconde) uit het XML, of '-'.
function Get-EventTime {
    param([string] $Xml)
    $m = [regex]::Match($Xml, '<TimeCreated SystemTime=[''"]([^''"]+)[''"]')
    if ($m.Success) { return (ConvertTo-StampField $m.Groups[1].Value) }
    return '-'
}
# De velden van UserData: de elementen met tekst erin, in de volgorde van het XML (het element eromheen heeft geen tekst en telt niet).
function Get-UserDataField {
    param([string] $Xml)
    $fields = @()
    $block = [regex]::Match($Xml, '(?s)<UserData>(.*?)</UserData>')
    if (-not $block.Success) { return $fields }
    foreach ($m in [regex]::Matches($block.Groups[1].Value, '<([A-Za-z0-9_]+)(?:\s[^>]*)?>([^<]*)</\1>')) {
        $fields += @{ Name = $m.Groups[1].Value; Value = (ConvertFrom-XmlText -Text $m.Groups[2].Value) }
    }
    return $fields
}
# De gebruiker van een gebeurtenis: TargetUser in UserData (het element TargetUser, anders het eerste element met User in de naam), anders de SID in de kop (Security UserID). Geeft de SID en waar ze vandaan kwam.
function Get-EventUser {
    param([string] $Xml)
    $target = ''
    foreach ($f in @(Get-UserDataField -Xml $Xml)) { if ($f.Name -eq 'TargetUser') { $target = [string] $f.Value; break } }
    if ($target.Length -eq 0) {
        foreach ($f in @(Get-UserDataField -Xml $Xml)) { if ($f.Name -match 'User') { $target = [string] $f.Value; break } }
    }
    if ($target.Length -gt 0) { return @{ Sid = $target; Source = 'TargetUser' } }
    $m = [regex]::Match($Xml, '<Security UserID=[''"]([^''"]*)[''"]')
    if ($m.Success) { return @{ Sid = $m.Groups[1].Value; Source = 'kop' } }
    return @{ Sid = ''; Source = 'geen' }
}
# Wie deed iets volgens de SID: SYSTEM, student of overig. De tijdelijke gebruiker van de aanvalstest (de student) wordt na de test verwijderd: een lokale SID met een RID van 1000 of hoger die bij geen bestaand
# account hoort, is dus de student (afgeleid, niet gemeten). Alles wat bestaat of niet lokaal is, is overig.
function Get-UserClass {
    param([string] $Sid, [object[]] $Existing, [string] $Prefix)
    if ($Sid -eq 'S-1-5-18') { return 'SYSTEM' }
    if ($Existing -contains $Sid) { return 'overig' }
    $m = [regex]::Match($Sid, '^(S-1-5-21-[0-9]+-[0-9]+-[0-9]+)-([0-9]+)$')
    if ($m.Success -and ([int64] $m.Groups[2].Value -ge 1000)) {
        if (($Prefix -eq '') -or ($m.Groups[1].Value -eq $Prefix)) { return 'student' }
    }
    return 'overig'
}

# De bestaande lokale accounts en het voorvoegsel van de SID van deze machine: Existing en Prefix (leeg als ze niet te lezen zijn).
function Get-LocalAccount {
    $existing = @()
    $prefix = ''
    $local = Get-Data -Name 'LocalSids'
    if (-not $local.Ok) { $local = Get-Data -Name 'LocalSidsCim' }
    if ($local.Ok) {
        $existing = @(Get-ValueList $local.Value | ForEach-Object { [string] $_ })
        foreach ($sid in $existing) {
            $m = [regex]::Match($sid, '^(S-1-5-21-[0-9]+-[0-9]+-[0-9]+)-[0-9]+$')
            if ($m.Success) { $prefix = $m.Groups[1].Value; break }
        }
    }
    return @{ Existing = $existing; Prefix = $prefix; Read = [bool] $local.Ok }
}

# Het logboek en de ID's van een AppLocker-logboek in de volgorde van de tijdlijn.
$script:ExeLog = 'Microsoft-Windows-AppLocker/EXE and DLL'
$script:MsiLog = 'Microsoft-Windows-AppLocker/MSI and Script'

# De eerste gebeurtenis met een ID van een SYSTEM-proces en van een studentproces: eerst de oudste Max gebeurtenissen van het hele logboek voor SYSTEM, daarna de oudste Max vanaf het venster voor de student.
function Add-FirstUserLine {
    param([string] $Log, [string] $Short, [int] $Id, $Account, $Since)
    $system = '-'
    $systemNote = ''
    $all = Get-Data -Name 'Events' -Arguments @($Log, @($Id), $null, 40, $true)
    if (-not $all.Ok) { Add-Line ('EERSTE log=' + $Short + ' id=' + $Id + ' niet gelezen (' + $all.Error + ')'); return }
    foreach ($e in @(Get-ValueList $all.Value)) {
        $user = Get-EventUser -Xml ([string] $e)
        if ((Get-UserClass -Sid ([string] $user.Sid) -Existing $Account.Existing -Prefix $Account.Prefix) -eq 'SYSTEM') { $system = Get-EventTime -Xml ([string] $e); break }
    }
    if ($system -eq '-') { $systemNote = ' (niet in de eerste ' + @(Get-ValueList $all.Value).Count + ' gebeurtenissen)' }
    $student = '-'
    $studentNote = ''
    if ($null -eq $Since) { $studentNote = ' (geen venster)' }
    else {
        $window = Get-Data -Name 'Events' -Arguments @($Log, @($Id), $Since, 600, $true)
        if (-not $window.Ok) { $studentNote = ' (niet gelezen: ' + $window.Error + ')' }
        else {
            foreach ($e in @(Get-ValueList $window.Value)) {
                $user = Get-EventUser -Xml ([string] $e)
                if ((Get-UserClass -Sid ([string] $user.Sid) -Existing $Account.Existing -Prefix $Account.Prefix) -eq 'student') { $student = Get-EventTime -Xml ([string] $e); break }
            }
            if ($student -eq '-') { $studentNote = ' (geen in de ' + @(Get-ValueList $window.Value).Count + ' gebeurtenissen van het venster)' }
        }
    }
    Add-Line ('EERSTE log=' + $Short + ' id=' + $Id + ' SYSTEEM=' + $system + $systemNote + ' STUDENT=' + $student + $studentNote) -Max 200
}

# Deel timeline: zie de kop van dit bestand.
function Invoke-TimelinePart {
    $stats = @{ boot = 0; appidstart = 0; events = 0 }
    $since = ConvertFrom-StampText -Text $sinceText
    Add-Line ('TIJD nu=' + (Format-Stamp (Get-Now)))

    $boot = Get-Data -Name 'BootTime'
    if ($boot.Ok -and ($boot.Value -is [datetime])) {
        $stats.boot = 1
        Add-Line ('OPSTART tijd=' + (Format-Stamp $boot.Value))
    }
    elseif ($boot.Ok) { Add-Line 'OPSTART niet gelezen (de bron gaf geen tijd)' }
    else { Add-Line ('OPSTART niet gelezen (' + $boot.Error + ')') }

    $first = Get-Data -Name 'FirstBootFile' -Arguments @($firstBootFile)
    if ($first.Ok) {
        $v = $first.Value
        Add-Line ('EERSTESTART result=' + (ConvertTo-Word (Get-Scalar $v 'Result')) + ' poging=' + (ConvertTo-Number (Get-Scalar $v 'Attempts')) + ' begon=' + (ConvertTo-StampField (Get-Scalar $v 'Started')) + ' klaar=' + (ConvertTo-StampField (Get-Scalar $v 'Finished')) + ' opstart=' + (ConvertTo-StampField (Get-Scalar $v 'BootTime')) + ' herstart=' + (ConvertTo-Word (Get-Scalar $v 'PendingReboot')) + ' apply=' + (ConvertTo-StampField (Get-Scalar $v 'Apply')) + ' vorige=' + (ConvertTo-StampField (Get-Scalar $v 'Previous'))) -Max 240
    }
    else { Add-Line ('EERSTESTART niet gelezen (' + $first.Error + ')') }

    $displayName = 'Application Identity'
    $service = Get-Data -Name 'AppId'
    if ($service.Ok) {
        $name = Get-Scalar $service.Value 'DisplayName'
        if ($name.Length -gt 0) { $displayName = $name }
        Add-Line ('APPIDSVC status=' + (ConvertTo-Word (Get-Scalar $service.Value 'Status')) + ' starttype=' + (ConvertTo-Word (Get-Scalar $service.Value 'StartType')))
    }
    else { Add-Line ('APPIDSVC niet te lezen (' + $service.Error + ')') }

    $driver = Get-Data -Name 'ScText' -Arguments @(, @('query', 'appid'))
    if ($driver.Ok) {
        $state = ''
        foreach ($line in @($driver.Value)) {
            $m = [regex]::Match([string] $line, '^\s*STATE\s+:\s+\d+\s+(\S+)')
            if ($m.Success) { $state = $m.Groups[1].Value }
        }
        if ($state.Length -gt 0) { Add-Line ('DRIVER appid status=' + (ConvertTo-Word $state)) } else { Add-Line 'DRIVER appid sc query gaf geen status' }
    }
    else { Add-Line ('DRIVER appid niet te lezen (' + $driver.Error + ')') }

    $starts = Get-Data -Name 'ServiceStateEvents' -Arguments @($displayName, 1000)
    if (-not $starts.Ok) { Add-Line ('APPIDSVC-START niet gelezen (' + $starts.Error + ')') }
    else {
        $list = @(Get-ValueList $starts.Value)
        $running = @($list | Where-Object { (Get-Scalar $_ 'State') -match '^(?i)running$' })
        if ($running.Count -gt 0) {
            $stats.appidstart = 1
            Add-Line ('APPIDSVC-START tijd=' + (ConvertTo-StampField (Get-Scalar $running[0] 'Time')) + ' melding=running aantal=' + $running.Count)
        }
        elseif ($list.Count -gt 0) { Add-Line ('APPIDSVC-START niet vastgesteld: de nieuwste melding 7036 over de dienst zegt ' + (ConvertTo-Word (Get-Scalar $list[0] 'State')) + ' om ' + (ConvertTo-StampField (Get-Scalar $list[0] 'Time'))) }
        else { Add-Line 'APPIDSVC-START geen melding 7036 over de dienst in de laatste 1000 meldingen van de dienstenbeheerder' }
    }
    if ($stats.appidstart -eq 0) {
        # De terugval: wanneer het proces is gestart dat de dienst draait. De dienst draait in een gedeeld svchost-proces: dat kan eerder zijn gestart dan de dienst zelf.
        $process = Get-Data -Name 'ServiceProcess' -Arguments @('appidsvc')
        if ($process.Ok) {
            $startTime = $null
            if ($process.Value -is [hashtable]) { $startTime = $process.Value['Start'] }
            if ($startTime -is [datetime]) {
                $stats.appidstart = 2
                Add-Line ('APPIDSVC-PROCES tijd=' + (Format-Stamp $startTime) + ' (het proces dat de dienst draait; een gedeeld svchost-proces kan eerder zijn gestart dan de dienst)')
            }
        }
        else { Add-Line ('APPIDSVC-PROCES niet gelezen (' + $process.Error + ')') }
    }

    # ALLE gebeurtenissen 8001 (het AppLocker-beleid is toegepast) met hun tijd: de nieuwste 20 per logboek, in volgorde van de tijd.
    $logs = @(
        @{ Name = $script:ExeLog; Short = 'EXE and DLL'; Ids = @(8000, 8002, 8003, 8004) }
        @{ Name = $script:MsiLog; Short = 'MSI and Script'; Ids = @(8005, 8006, 8007) }
    )
    foreach ($log in $logs) {
        $policy = Get-Data -Name 'Events' -Arguments @($log.Name, @(8001), $null, 20, $false)
        if (-not $policy.Ok) { Add-Line ('POLICY log=' + $log.Short + ' niet gelezen (' + $policy.Error + ')') }
        else {
            $times = @()
            foreach ($e in @(Get-ValueList $policy.Value)) { $times += (Get-EventTime -Xml ([string] $e)) }
            $times = @($times | Sort-Object)
            if ($times.Count -eq 0) { Add-Line ('POLICY log=' + $log.Short + ' id=8001 geen') }
            else { $stats.events = $stats.events + 1; Add-Line ('POLICY log=' + $log.Short + ' id=8001 aantal=' + $times.Count + ' tijden=' + ($times -join ',')) -Max 480 }
        }
    }
    foreach ($log in $logs) {
        foreach ($id in @($log.Ids)) {
            $newest = Get-Data -Name 'Events' -Arguments @($log.Name, @($id), $null, 1, $false)
            $oldest = Get-Data -Name 'Events' -Arguments @($log.Name, @($id), $null, 1, $true)
            if (-not $newest.Ok) { Add-Line ('EVENT log=' + $log.Short + ' id=' + $id + ' niet gelezen (' + $newest.Error + ')'); continue }
            if (-not $oldest.Ok) { Add-Line ('EVENT log=' + $log.Short + ' id=' + $id + ' niet gelezen (' + $oldest.Error + ')'); continue }
            $newestList = @(Get-ValueList $newest.Value)
            $oldestList = @(Get-ValueList $oldest.Value)
            if (($newestList.Count -eq 0) -and ($oldestList.Count -eq 0)) { Add-Line ('EVENT log=' + $log.Short + ' id=' + $id + ' geen'); continue }
            $firstTime = '-'
            $lastTime = '-'
            if ($oldestList.Count -gt 0) { $firstTime = Get-EventTime -Xml ([string] $oldestList[0]) }
            if ($newestList.Count -gt 0) { $lastTime = Get-EventTime -Xml ([string] $newestList[0]) }
            $stats.events = $stats.events + 1
            Add-Line ('EVENT log=' + $log.Short + ' id=' + $id + ' eerste=' + $firstTime + ' laatste=' + $lastTime)
        }
    }

    # De eerste 8002 en 8004 van een SYSTEM-proces en van een studentproces (de student alleen vanaf het venster).
    $account = Get-LocalAccount
    foreach ($id in @(8002, 8004)) { Add-FirstUserLine -Log $script:ExeLog -Short 'EXE and DLL' -Id $id -Account $account -Since $since }

    # De tijden van de gebeurtenissen 3099 (een Code Integrity-beleid is geladen), de nieuwste 12 in volgorde van de tijd.
    $ci = Get-Data -Name 'Events' -Arguments @('Microsoft-Windows-CodeIntegrity/Operational', @(3099), $null, 12, $false)
    if (-not $ci.Ok) { Add-Line ('CI3099 niet gelezen (' + $ci.Error + ')') }
    else {
        $ciTimes = @()
        foreach ($e in @(Get-ValueList $ci.Value)) { $ciTimes += (Get-EventTime -Xml ([string] $e)) }
        $ciTimes = @($ciTimes | Sort-Object)
        if ($ciTimes.Count -eq 0) { Add-Line 'CI3099 geen gebeurtenissen' }
        else { Add-Line ('CI3099 aantal=' + $ciTimes.Count + ' tijden=' + ($ciTimes -join ',')) -Max 400 }
    }
    return $stats
}

# Deel userdata: een ruwe, gemaskeerde UserData van een gebeurtenis 8002 en een van 8004 (de nieuwste van een student in het venster, anders de nieuwste): de veldnamen en de waarden, zonder namen en SID's.
function Invoke-UserDataPart {
    $stats = @{ events = 0 }
    $since = ConvertFrom-StampText -Text $sinceText
    Add-Line ('TIJD nu=' + (Format-Stamp (Get-Now)))
    $account = Get-LocalAccount
    foreach ($id in @(8002, 8004)) {
        $read = Get-Data -Name 'Events' -Arguments @($script:ExeLog, @($id), $since, 300, $false)
        if (-not $read.Ok) { Add-Line ('USERDATA id=' + $id + ' niet gelezen (' + $read.Error + ')'); continue }
        $list = @(Get-ValueList $read.Value)
        if ($list.Count -eq 0) { Add-Line ('USERDATA id=' + $id + ' geen gebeurtenissen' + $(if ($null -ne $since) { ' in het venster' } else { '' })); continue }
        $chosen = [string] $list[0]
        $class = 'nieuwste'
        foreach ($e in $list) {
            $user = Get-EventUser -Xml ([string] $e)
            if ((Get-UserClass -Sid ([string] $user.Sid) -Existing $account.Existing -Prefix $account.Prefix) -eq 'student') { $chosen = [string] $e; $class = 'nieuwste van een student'; break }
        }
        $user = Get-EventUser -Xml $chosen
        $stats.events = $stats.events + 1
        Add-Line ('USERDATA id=' + $id + ' ' + $class + ' tijd=' + (Get-EventTime -Xml $chosen) + ' gebruikersveld uit ' + $user.Source + ', klasse ' + (Get-UserClass -Sid ([string] $user.Sid) -Existing $account.Existing -Prefix $account.Prefix))
        $fields = @(Get-UserDataField -Xml $chosen)
        if ($fields.Count -eq 0) { Add-Line ('VELD id=' + $id + ' de gebeurtenis heeft geen UserData met velden'); continue }
        $shown = 0
        foreach ($f in $fields) {
            if ($shown -ge 18) { break }
            $shown = $shown + 1
            Add-Line ('VELD id=' + $id + ' ' + $f.Name + '=' + (Get-Excerpt -Text ([string] $f.Value) -Max 70)) -Max 110
        }
        if ($fields.Count -gt $shown) { Add-Line ('VELD id=' + $id + ' nog ' + ($fields.Count - $shown) + ' velden niet getoond') }
    }
    return $stats
}

# --- De uitvoer ---

Add-Line ('LAGEN begin ' + $part)
$stats = @{}
$known = @('timeline', 'userdata')
if ($part -eq 'timeline') { $stats = Invoke-TimelinePart }
elseif ($part -eq 'userdata') { $stats = Invoke-UserDataPart }
else { Add-Line ('LAGEN onbekend deel: ' + $part) }

foreach ($line in $script:Lines) { Write-Output $line }
if ($script:Skipped -gt 0) { Write-Output ('LAGEN uitvoer begrensd: nog ' + $script:Skipped + ' regels niet getoond') }
$partWord = 'unknown'
if ($known -contains $part) { $partWord = $part }
$json = '{"ok":true,"part":"' + $partWord + '"'
if ($part -eq 'timeline') { $json = $json + ',"boot":' + $stats.boot + ',"appidstart":' + $stats.appidstart + ',"events":' + $stats.events }
elseif ($part -eq 'userdata') { $json = $json + ',"events":' + $stats.events }
$skippedWord = 'false'
if ($script:Skipped -gt 0) { $skippedWord = 'true' }
$json = $json + ',"limited":' + $skippedWord + '}'
Write-Output ('RISE-LAYERS ' + $json)
exit 0
