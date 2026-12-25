# Run-CanaryLadder.ps1 - de HERSTEL- EN DIAGNOSELADDER van de kanarie (Run Command, SYSTEM, Windows PowerShell 5.1, alleen ASCII). De pipeline (image/build/CanaryLadder.Lib.ps1) draait de delen ervan alleen op een wegwerp test-VM
# waarop de kanarie (Run-EnforcementCanary.ps1) in de hele tijd (12 minuten) NOOIT werd geblokkeerd: AppLocker handhaaft daar niet, hoewel AppIDSvc draait en het beleid er staat (de eerste VM van een nieuwe versie in de
# volle bouwen 51655616492 en 51757393965). Doel: een falende VM vertelt wat het WEL herstelt. Het script verandert nooit het beleid: het leest, herstart de dienst Application Identity of draait gpupdate.
# De delen ($RiseLadderPart), elk met uitvoer onder ~3600 tekens (Run Command geeft hoogstens 4096 tekens terug):
#   service   stap 1 (alleen lezen), deel 1: de dienst appidsvc en de driver appid (sc.exe queryex en qc: toestand, PID en starttijd van het proces, starttype, account, programma, beveiligingsniveau en de rechten van de dienst),
#             en de AppLocker-gebeurtenissen sinds het opstarten (EXE and DLL, MSI and Script: 8000 tot en met 8007 en 4001 tot en met 4004, per ID het aantal, de eerste en de laatste tijd, alle tijden van 8001, de ruwe velden van de
#             eerste 8000 en 4001 tot en met 4004; het logboek Microsoft-Windows-AppID/Operational: alle gebeurtenissen sinds het opstarten per ID);
#   policy    stap 1 (alleen lezen), deel 2: de sleutel HKLM\SYSTEM\CurrentControlSet\Control\Srp\Gp (alleen de namen van de onderliggende sleutels met het aantal sleutels en waarden, geen inhoud), HKLM\SOFTWARE\Policies\Microsoft\Windows\SrpV2
#             (per collectie de EnforcementMode en het aantal regels), het effectieve beleid per collectie (type, EnforcementMode en aantal regels), en de bestanden C:\Windows\System32\GroupPolicy\Machine\Registry.pol en
#             C:\Windows\System32\AppLocker (alleen bestandsnamen, groottes en datums);
#   grouppolicy  stap 1 (alleen lezen), deel 3: het groepsbeleid van de machine, omdat de beleidslaag van het image (Registry.pol, gpt.ini) of de volgorde met de dienst gpsvc kan meespelen: de dienst gpsvc (toestand, PID, starttijd
#             van het proces), de gebeurtenissen van Microsoft-Windows-GroupPolicy/Operational sinds het opstarten per ID (aantal, eerste en laatste tijd), de INHOUD van de machine-Registry.pol (alleen sleutels en NAMEN en AANTALLEN van
#             waarden, nooit de gegevens: onder SrpV2 per collectie en onder Edge, plus de aanwijzingen die met ** beginnen) en van gpt.ini van C:\Windows\System32\GroupPolicy (het versienummer, de lijst met extensies als de eerste 8 hexadecimale
#             tekens van elke GUID, en de namen van de overige velden), en de namen en datums in die map;
#   appidsvc  stap 2: sc.exe stop appidsvc, wachten tot de dienst gestopt is (hoogstens 30 s), sc.exe start appidsvc, wachten tot hij draait (hoogstens 30 s); de afsluitcodes van sc.exe (de dienst is beschermd: dat het stoppen
#             wordt toegestaan, is NIET gemeten), de PID en starttijd voor en na, en de AppLocker-gebeurtenissen vanaf het begin van de stap (een nieuwe 8001 zegt dat het beleid opnieuw is geladen);
#   gpupdate  stap 3: gpupdate.exe /target:computer /force /wait:60 met een lege invoer; de afsluitcode, de duur, de datums van Registry.pol voor en na, en de AppLocker-gebeurtenissen vanaf het begin van de stap.
# De pipeline geeft het script het voorvoegsel $RiseLadderPart. De uitvoer begint met 'LADDER begin <deel>' en eindigt met RISE-LADDER {"ok":true,"part":"<deel>",...} met alleen getallen, codes en true of false. Alles is
# gemaskeerd en ingekort (GUID's, SID's van accounts, profielmappen, e-mailadressen en de computernaam komen niet in de uitvoer). Het script gebruikt alleen cmdlets, native opdrachten (sc.exe, wevtutil.exe, gpupdate.exe) en gewone operators,
# geen .NET-typen buiten de kern: het werkt ook in Constrained Language Mode. Een bron die ontbreekt of niet te lezen is, geeft een regel met de reden; het script breekt nooit af. De tests zetten $RiseLadderProviders
# (een hashtable met scriptblokken per bron) en $RiseLadderGpFolder (een andere map in plaats van C:\Windows\System32\GroupPolicy, voor de bestanden Machine\Registry.pol en gpt.ini).
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$part = 'service'
if (Test-Path variable:RiseLadderPart) { $part = ([string] $RiseLadderPart).Trim() }
$override = @{}
if (Test-Path variable:RiseLadderProviders) { $override = $RiseLadderProviders }

$script:Lines = @()
$script:Chars = 0
$script:Skipped = 0
$script:MaxChars = 3600
$script:ExeLog = 'Microsoft-Windows-AppLocker/EXE and DLL'
$script:MsiLog = 'Microsoft-Windows-AppLocker/MSI and Script'
$script:AppIdLog = 'Microsoft-Windows-AppID/Operational'
$script:GpLog = 'Microsoft-Windows-GroupPolicy/Operational'
$script:GpFolder = 'C:\Windows\System32\GroupPolicy'
if (Test-Path variable:RiseLadderGpFolder) { $script:GpFolder = [string] $RiseLadderGpFolder }
$script:PolicyPath = $script:GpFolder + '\Machine\Registry.pol'
$script:GptIniPath = $script:GpFolder + '\gpt.ini'
$script:AppLockerFolder = 'C:\Windows\System32\AppLocker'
$script:SrpGpKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Srp\Gp'
$script:SrpV2Key = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\SrpV2'
$script:ReadCap = 500

# Maskeert wat niet in een samenvatting van een publieke repository hoort: GUID's (ook zonder streepjes of met accolades), SID's van accounts, profielmappen, e-mailadressen en tenantdomeinen, domein\naam en de naam van deze
# computer met een gebruiker erachter.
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

# Een eigenschap van een object of een sleutel van een hashtable als tekst ('' als ze er niet is).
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

# Een woord uit de uitvoer van een bron (een status of een starttype): hoofdletters, cijfers en onderstrepingen, hoogstens 32 tekens; leeg wordt 'onbekend'.
function ConvertTo-Word {
    param([AllowNull()][string] $Text)
    $t = [regex]::Replace([string] $Text, '[^A-Za-z0-9_]', '')
    if ($t.Length -gt 32) { $t = $t.Substring(0, 32) }
    if ($t.Length -eq 0) { return 'onbekend' }
    return $t
}

function ConvertTo-Number {
    param([AllowNull()][string] $Text)
    $n = -1
    if ([regex]::IsMatch([string] $Text, '^-?[0-9]{1,12}$')) { $n = [int64] $Text }
    return $n
}

# Een tijd als yyyy-MM-ddTHH:mm:ssZ (UTC, op de seconde).
function Format-Stamp {
    param($Time)
    if ($Time -is [datetime]) { return ($Time.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss') + 'Z') }
    return 'onbekend'
}

# Een tijd uit een bron (een gebeurtenis geeft 2026-12-25T02:05:30.1234567Z) als yyyy-MM-ddTHH:mm:ssZ; '-' als de tekst geen tijd is.
function ConvertTo-StampField {
    param([AllowNull()][string] $Text)
    $m = [regex]::Match([string] $Text, '^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.\d+)?Z$')
    if ($m.Success) { return ($m.Groups[1].Value + 'Z') }
    return '-'
}

# Een tijd uit een tekst yyyy-MM-ddTHH:mm:ssZ, of $null. De cast geeft de lokale tijd van de VM, net als de tijden van de bronnen.
function ConvertFrom-StampText {
    param([AllowNull()][string] $Text)
    if (-not [regex]::IsMatch([string] $Text, '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$')) { return $null }
    $time = $null
    try { $time = [datetime] $Text } catch { $time = $null }
    return $time
}

# De seconden na het opstarten bij een tijd, als (+12s); leeg als een van beide niet bekend is.
function Get-Offset {
    param([AllowNull()][string] $Stamp, $Boot)
    if ($Boot -isnot [datetime]) { return '' }
    $time = ConvertFrom-StampText -Text $Stamp
    if ($null -eq $time) { return '' }
    $seconds = [int] (($time - $Boot).TotalSeconds)
    return ('(+' + $seconds + 's)')
}

# De bronnen. Een bron lezen: de standaardbron, of de bron die de test meegaf. Het resultaat is @{ Ok; Value } of @{ Ok = $false; Error }.
$script:Default = @{}
$script:Default['Now'] = { Get-Date }
$script:Default['Sleep'] = { param($Seconds) Start-Sleep -Milliseconds ([int] ([double] $Seconds * 1000)) }
$script:Default['BootTime'] = {
    $os = @(Get-CimInstance -ClassName 'Win32_OperatingSystem' -ErrorAction Stop | Select-Object -First 1)
    if ($os.Count -eq 0) { throw 'Win32_OperatingSystem gaf geen exemplaar' }
    $os[0].LastBootUpTime
}
# De uitvoer en de afsluitcode van sc.exe (werkt in elke taalmodus).
$script:Default['Sc'] = {
    param($ScArguments)
    $exe = Join-Path $env:SystemRoot 'System32\sc.exe'
    $text = @(& $exe @ScArguments 2>&1 | ForEach-Object { "$_" })
    @{ Lines = $text; Exit = [int] $LASTEXITCODE }
}
# gpupdate.exe met een lege invoer: een vraag aan de console kan zo niet blijven hangen.
$script:Default['Gpupdate'] = {
    param($GpArguments)
    $exe = Join-Path $env:SystemRoot 'System32\gpupdate.exe'
    $text = @($null | & $exe @GpArguments 2>&1 | ForEach-Object { "$_" })
    @{ Lines = $text; Exit = [int] $LASTEXITCODE }
}
$script:Default['ProcessStart'] = {
    param($ProcessId)
    $found = @(Get-Process -Id $ProcessId -ErrorAction Stop)
    $found[0].StartTime
}
# Gebeurtenissen als XML-tekst (een element per gebeurtenis): wevtutil qe werkt in elke taalmodus. Oldest geeft de oudste eerst.
$script:Default['Events'] = {
    param($Log, $Ids, $Since, $Max, $Oldest)
    @(Invoke-WevtQuery -Log $Log -Query (Get-WevtQuery -Ids @($Ids) -Since $Since) -Max $Max -Oldest:([bool] $Oldest))
}
# Een registersleutel: bestaat hij, hoeveel waarden en sleutels heeft hij en hoe heten zijn onderliggende sleutels (met hun aantallen). Geen inhoud van waarden.
$script:Default['RegKey'] = {
    param($Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @{ Exists = $false; Vals = 0; Sub = 0; Children = @() } }
    $key = Get-Item -LiteralPath $Path -ErrorAction Stop
    $children = @()
    foreach ($child in @(Get-ChildItem -LiteralPath $Path -ErrorAction Stop)) {
        $children += @{ Name = [string] $child.PSChildName; Vals = [int] $child.ValueCount; Sub = [int] $child.SubKeyCount }
    }
    @{ Exists = $true; Vals = [int] $key.ValueCount; Sub = [int] $key.SubKeyCount; Children = $children }
}
$script:Default['RegValue'] = {
    param($Path, $Name)
    $item = Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction Stop
    [string] $item.$Name
}
$script:Default['FileInfo'] = {
    param($Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @{ Exists = $false; Length = 0; Time = $null } }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    @{ Exists = $true; Length = [int64] $item.Length; Time = $item.LastWriteTime }
}
$script:Default['DirList'] = {
    param($Path, $Max)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return @{ Exists = $false; Items = @() } }
    $items = @()
    foreach ($item in @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction Stop | Select-Object -First $Max)) {
        $size = 0
        if (-not $item.PSIsContainer) { $size = [int64] $item.Length }
        $items += @{ Name = [string] $item.Name; Length = $size; Time = $item.LastWriteTime }
    }
    @{ Exists = $true; Items = $items }
}
$script:Default['EffectivePolicy'] = {
    Import-Module AppLocker -ErrorAction Stop
    [string] (Get-AppLockerPolicy -Effective -Xml -ErrorAction Stop)
}
# De tekst van een Registry.pol (een bestand met de kop PReg en UTF-16): Get-Content leest het als Unicode, zodat de sleutels en namen als tekst te lezen zijn (de gegevens in de binaire velden zijn dat niet en worden niet gebruikt).
$script:Default['PolText'] = {
    param($Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw 'Registry.pol bestaat niet' }
    [string] (Get-Content -LiteralPath $Path -Raw -Encoding Unicode -ErrorAction Stop)
}
$script:Default['IniLines'] = {
    param($Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw 'gpt.ini bestaat niet' }
    @(Get-Content -LiteralPath $Path -ErrorAction Stop)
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

function Get-WevtQuery {
    param([object[]] $Ids, $Since)
    $conditions = @()
    $idList = @($Ids | Where-Object { $null -ne $_ })
    if ($idList.Count -gt 0) { $conditions += ('(' + (@($idList | ForEach-Object { 'EventID=' + $_ }) -join ' or ') + ')') }
    if ($null -ne $Since) { $conditions += ("TimeCreated[@SystemTime>='" + $Since.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.000Z') + "']") }
    if ($conditions.Count -eq 0) { return '*' }
    return ('*[System[' + ($conditions -join ' and ') + ']]')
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
    return -1
}
# De velden van UserData: de elementen met tekst erin, in de volgorde van het XML.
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

# De toestand van een dienst of driver uit sc.exe queryex: toestand, PID, afsluitcode van de dienst, vlaggen en de afsluitcode van sc.exe zelf. Ok is onwaar als de bron niets gaf.
function Read-ScService {
    param([string] $Name)
    $r = @{ Ok = $false; State = 'onbekend'; ProcessId = 0; Win32 = -1; Flags = ''; Exit = -1; Error = '' }
    $q = Get-Data -Name 'Sc' -Arguments @(, @('queryex', $Name))
    if (-not $q.Ok) { $r.Error = $q.Error; return $r }
    $r.Ok = $true
    $r.Exit = ConvertTo-Number (Get-Scalar $q.Value 'Exit')
    $lines = @()
    if (($q.Value -is [hashtable]) -and $q.Value.ContainsKey('Lines')) { $lines = @(Get-ValueList $q.Value['Lines']) }
    foreach ($line in $lines) {
        $text = [string] $line
        $m = [regex]::Match($text, '^\s*STATE\s+:\s+\d+\s+(\S+)')
        if ($m.Success) { $r.State = ConvertTo-Word $m.Groups[1].Value; continue }
        $m = [regex]::Match($text, '^\s*WIN32_EXIT_CODE\s+:\s+(\d+)')
        if ($m.Success) { $r.Win32 = ConvertTo-Number $m.Groups[1].Value; continue }
        $m = [regex]::Match($text, '^\s*PID\s+:\s+(\d+)')
        if ($m.Success) { $r.ProcessId = ConvertTo-Number $m.Groups[1].Value; continue }
        $m = [regex]::Match($text, '^\s*\(([A-Z_, ]+)\)\s*$')
        if ($m.Success) { $r.Flags = [regex]::Replace($m.Groups[1].Value, '\s', '') }
    }
    if ($r.State -eq 'onbekend') { $r.Error = 'sc queryex gaf geen toestand (afsluitcode ' + $r.Exit + ')' }
    return $r
}

# De starttijd van het proces met deze PID (yyyy-MM-ddTHH:mm:ssZ), of '-'. Een gedeeld svchost-proces kan eerder zijn gestart dan de dienst zelf.
function Get-ProcessStampText {
    param([int64] $ProcessId)
    if ($ProcessId -le 0) { return '-' }
    $r = Get-Data -Name 'ProcessStart' -Arguments @($ProcessId)
    if ($r.Ok -and ($r.Value -is [datetime])) { return (Format-Stamp $r.Value) }
    return '-'
}

# De regels van een dienst: toestand en PID met de starttijd van het proces, dan de configuratie (sc qc), het beveiligingsniveau (sc qprotection) en de rechten van de dienst (sc sdshow).
function Add-ServiceLines {
    param([string] $Name, [bool] $Details)
    $reading = Read-ScService -Name $Name
    if ((-not $reading.Ok) -or ($reading.State -eq 'onbekend')) { Add-Line ('SERVICE ' + $Name + ' niet gelezen (' + $reading.Error + ')'); return 0 }
    Add-Line ('SERVICE ' + $Name + ' sc=' + $reading.Exit + ' toestand=' + $reading.State + ' win32=' + $reading.Win32 + ' pid=' + $reading.ProcessId + ' procstart=' + (Get-ProcessStampText $reading.ProcessId) + ' vlaggen=' + $reading.Flags)
    $config = Get-Data -Name 'Sc' -Arguments @(, @('qc', $Name))
    if ($config.Ok) {
        $start = ''
        $account = ''
        $binary = ''
        $lines = @()
        if (($config.Value -is [hashtable]) -and $config.Value.ContainsKey('Lines')) { $lines = @(Get-ValueList $config.Value['Lines']) }
        foreach ($line in $lines) {
            $m = [regex]::Match([string] $line, '^\s*START_TYPE\s+:\s+\d+\s+(\S+)')
            if ($m.Success) { $start = ConvertTo-Word $m.Groups[1].Value }
            $m = [regex]::Match([string] $line, '^\s*SERVICE_START_NAME\s+:\s+(.*)$')
            if ($m.Success) { $account = $m.Groups[1].Value }
            $m = [regex]::Match([string] $line, '^\s*BINARY_PATH_NAME\s+:\s+(.*)$')
            if ($m.Success) { $binary = $m.Groups[1].Value }
        }
        Add-Line ('CONFIG ' + $Name + ' starttype=' + $start + ' account=' + $account + ' programma=' + $binary) -Max 200
    }
    else { Add-Line ('CONFIG ' + $Name + ' niet gelezen (' + $config.Error + ')') }
    if ($Details) {
        $protection = Get-Data -Name 'Sc' -Arguments @(, @('qprotection', $Name))
        if ($protection.Ok -and ($protection.Value -is [hashtable]) -and $protection.Value.ContainsKey('Lines')) {
            $text = (@(Get-ValueList $protection.Value['Lines'] | ForEach-Object { ([string] $_).Trim() } | Where-Object { $_.Length -gt 0 }) -join ' ')
            Add-Line ('BESCHERMING ' + $Name + ' ' + $text) -Max 160
        }
        else { Add-Line ('BESCHERMING ' + $Name + ' niet gelezen') }
        $rights = Get-Data -Name 'Sc' -Arguments @(, @('sdshow', $Name))
        if ($rights.Ok -and ($rights.Value -is [hashtable]) -and $rights.Value.ContainsKey('Lines')) {
            $text = (@(Get-ValueList $rights.Value['Lines'] | ForEach-Object { ([string] $_).Trim() } | Where-Object { $_.Length -gt 0 }) -join ' ')
            Add-Line ('RECHTEN ' + $Name + ' ' + $text) -Max 260
        }
        else { Add-Line ('RECHTEN ' + $Name + ' niet gelezen') }
    }
    return 1
}

# Per gebeurtenis-ID het aantal en de eerste en laatste tijd uit een logboek, sinds een moment (de oudste eerst, hoogstens ReadCap gebeurtenissen). Geeft @{ Ok; Error; Stats (ID -> N, First, Last, Times, Raw); Read; Capped }.
function Get-EventStat {
    param([string] $Log, [object[]] $Ids, $Since, [int] $Cap = 500)
    $read = Get-Data -Name 'Events' -Arguments @($Log, @($Ids), $Since, $Cap, $true)
    if (-not $read.Ok) { return @{ Ok = $false; Error = $read.Error; Stats = @{}; Read = 0; Capped = $false } }
    $stats = @{}
    $list = @(Get-ValueList $read.Value)
    foreach ($e in $list) {
        $xml = [string] $e
        $id = [string] (Get-EventId -Xml $xml)
        $time = Get-EventTime -Xml $xml
        if (-not $stats.ContainsKey($id)) { $stats[$id] = @{ N = 0; First = $time; Last = $time; Times = @(); Raw = $xml } }
        $stats[$id].N = [int] $stats[$id].N + 1
        $stats[$id].Last = $time
        if (@($stats[$id].Times).Count -lt 12) { $stats[$id].Times = @($stats[$id].Times) + $time }
    }
    return @{ Ok = $true; Error = ''; Stats = $stats; Read = $list.Count; Capped = ($list.Count -ge $Cap) }
}

# De regel van een logboek met per ID het aantal (en de eerste en laatste tijd met de seconden na het opstarten), en de IDs zonder gebeurtenis.
function Add-EventLine {
    param([string] $Short, [object] $Stat, [object[]] $Ids, $Boot)
    $found = @()
    $none = @()
    foreach ($id in @($Ids)) {
        $key = [string] $id
        if ($Stat.Stats.ContainsKey($key)) {
            $s = $Stat.Stats[$key]
            $found += ($key + '=' + $s.N + '[' + $s.First + (Get-Offset -Stamp $s.First -Boot $Boot) + ' .. ' + $s.Last + (Get-Offset -Stamp $s.Last -Boot $Boot) + ']')
        }
        else { $none += $key }
    }
    $line = 'EVENTS ' + $Short + ' gelezen=' + $Stat.Read
    if ($Stat.Capped) { $line = $line + ' (begrensd)' }
    if ($found.Count -gt 0) { $line = $line + ' ' + ($found -join ' ') }
    if ($none.Count -gt 0) { $line = $line + ' zonder=' + ($none -join ',') }
    Add-Line $line -Max 420
}

# Een logboek van AppLocker lezen en tonen: de regel met de aantallen, alle tijden van 8001 en de ruwe velden van de eerste 8000 en 4001 tot en met 4004.
function Show-AppLockerLog {
    param([string] $Log, [string] $Short, [object[]] $Ids, $Since, $Boot)
    $stat = Get-EventStat -Log $Log -Ids $Ids -Since $Since -Cap $script:ReadCap
    if (-not $stat.Ok) { Add-Line ('EVENTS ' + $Short + ' niet gelezen (' + $stat.Error + ')'); return 0 }
    Add-EventLine -Short $Short -Stat $stat -Ids $Ids -Boot $Boot
    if ($stat.Stats.ContainsKey('8001')) {
        $times = @($stat.Stats['8001'].Times | ForEach-Object { $_ + (Get-Offset -Stamp $_ -Boot $Boot) })
        Add-Line ('POLICY ' + $Short + ' 8001 aantal=' + $stat.Stats['8001'].N + ' tijden=' + ($times -join ',')) -Max 480
    }
    foreach ($id in @(8000, 4001, 4002, 4003, 4004)) {
        $key = [string] $id
        if (-not $stat.Stats.ContainsKey($key)) { continue }
        $fields = @(Get-UserDataField -Xml ([string] $stat.Stats[$key].Raw) | Select-Object -First 6 | ForEach-Object { $_.Name + '=' + (Get-Excerpt -Text ([string] $_.Value) -Max 40) })
        Add-Line ('VELDEN ' + $Short + ' ' + $key + ' eerste=' + $stat.Stats[$key].First + ' ' + ($fields -join '; ')) -Max 260
    }
    return 1
}

# Een logboek zonder filter op ID (welke ID's er zijn is niet bekend): alle gebeurtenissen sinds het opstarten, per ID geteld, en van de eerste Fields ID's de ruwe velden.
function Show-PlainLog {
    param([string] $Log, [string] $Short, $Since, $Boot, [int] $Fields = 3)
    $stat = Get-EventStat -Log $Log -Ids @() -Since $Since -Cap 200
    if (-not $stat.Ok) { Add-Line ('EVENTS ' + $Short + ' niet gelezen (' + $stat.Error + ')'); return 0 }
    $found = @()
    foreach ($key in @($stat.Stats.Keys | Sort-Object { [int] $_ })) {
        $s = $stat.Stats[$key]
        $found += ($key + '=' + $s.N + '[' + $s.First + (Get-Offset -Stamp $s.First -Boot $Boot) + ' .. ' + $s.Last + (Get-Offset -Stamp $s.Last -Boot $Boot) + ']')
    }
    $capped = $(if ($stat.Capped) { ' (begrensd)' } else { '' })
    if ($found.Count -eq 0) { Add-Line ('EVENTS ' + $Short + ' gelezen=' + $stat.Read + $capped + ' geen gebeurtenissen sinds het opstarten') }
    else { Add-Line ('EVENTS ' + $Short + ' gelezen=' + $stat.Read + $capped + ' ' + ($found -join ' ')) -Max 420 }
    if ($Fields -gt 0) {
        foreach ($key in @($stat.Stats.Keys | Sort-Object { [int] $_ } | Select-Object -First $Fields)) {
            $values = @(Get-UserDataField -Xml ([string] $stat.Stats[$key].Raw) | Select-Object -First 5 | ForEach-Object { $_.Name + '=' + (Get-Excerpt -Text ([string] $_.Value) -Max 40) })
            if ($values.Count -gt 0) { Add-Line ('VELDEN ' + $Short + ' ' + $key + ' ' + ($values -join '; ')) -Max 260 }
        }
    }
    return 1
}

# De opstarttijd van Windows (LastBootUpTime) als datetime, of $null.
function Get-BootTime {
    $boot = Get-Data -Name 'BootTime'
    if ($boot.Ok -and ($boot.Value -is [datetime])) { return $boot.Value }
    return $null
}

# Deel service: stap 1, de dienst, de driver en de AppLocker-gebeurtenissen sinds het opstarten.
function Invoke-ServicePart {
    $stats = @{ boot = 0; services = 0; events = 0 }
    Add-Line ('TIJD nu=' + (Format-Stamp (Get-Now)))
    $boot = Get-BootTime
    if ($null -ne $boot) { $stats.boot = 1; Add-Line ('OPSTART tijd=' + (Format-Stamp $boot)) } else { Add-Line 'OPSTART niet gelezen' }
    $stats.services = $stats.services + (Add-ServiceLines -Name 'appidsvc' -Details $true)
    $stats.services = $stats.services + (Add-ServiceLines -Name 'appid' -Details $false)
    $ids = @(8000, 8001, 8002, 8003, 8004, 8005, 8006, 8007, 4001, 4002, 4003, 4004)
    $stats.events = $stats.events + (Show-AppLockerLog -Log $script:ExeLog -Short 'EXE and DLL' -Ids $ids -Since $boot -Boot $boot)
    $stats.events = $stats.events + (Show-AppLockerLog -Log $script:MsiLog -Short 'MSI and Script' -Ids $ids -Since $boot -Boot $boot)
    $stats.events = $stats.events + (Show-PlainLog -Log $script:AppIdLog -Short 'AppID/Operational' -Since $boot -Boot $boot -Fields 3)
    return $stats
}

# Een bestand: de grootte en de tijd van de laatste wijziging.
function Add-FileLine {
    param([string] $Label, [string] $Path)
    $file = Get-Data -Name 'FileInfo' -Arguments @($Path)
    if (-not $file.Ok) { Add-Line ('BESTAND ' + $Label + ' niet gelezen (' + $file.Error + ')'); return 0 }
    if ((Get-Scalar $file.Value 'Exists') -ne 'True') { Add-Line ('BESTAND ' + $Label + ' bestaat niet'); return 1 }
    $time = $null
    if ($file.Value -is [hashtable]) { $time = $file.Value['Time'] }
    Add-Line ('BESTAND ' + $Label + ' grootte=' + (ConvertTo-Number (Get-Scalar $file.Value 'Length')) + ' gewijzigd=' + (Format-Stamp $time))
    return 1
}

# De sleutel Srp\Gp: alleen namen en aantallen. De sleutel SrpV2: per collectie de EnforcementMode en het aantal regels (de onderliggende sleutels).
function Add-RegistryLines {
    $found = 0
    $gp = Get-Data -Name 'RegKey' -Arguments @($script:SrpGpKey)
    if (-not $gp.Ok) { Add-Line ('REGISTER Srp\Gp niet gelezen (' + $gp.Error + ')') }
    elseif ((Get-Scalar $gp.Value 'Exists') -ne 'True') { Add-Line 'REGISTER Srp\Gp bestaat niet'; $found = $found + 1 }
    else {
        $found = $found + 1
        $children = @()
        foreach ($c in @(Get-ValueList $gp.Value['Children'])) { $children += ((Get-Scalar $c 'Name') + '(sleutels=' + (Get-Scalar $c 'Sub') + ',waarden=' + (Get-Scalar $c 'Vals') + ')') }
        Add-Line ('REGISTER Srp\Gp waarden=' + (Get-Scalar $gp.Value 'Vals') + ' sleutels=' + (Get-Scalar $gp.Value 'Sub') + ' onderliggende=' + $(if ($children.Count -gt 0) { $children -join ',' } else { 'geen' })) -Max 300
    }
    $v2 = Get-Data -Name 'RegKey' -Arguments @($script:SrpV2Key)
    if (-not $v2.Ok) { Add-Line ('REGISTER SrpV2 niet gelezen (' + $v2.Error + ')') }
    elseif ((Get-Scalar $v2.Value 'Exists') -ne 'True') { Add-Line 'REGISTER SrpV2 bestaat niet'; $found = $found + 1 }
    else {
        $found = $found + 1
        Add-Line ('REGISTER SrpV2 waarden=' + (Get-Scalar $v2.Value 'Vals') + ' collecties=' + (Get-Scalar $v2.Value 'Sub'))
        foreach ($c in @(Get-ValueList $v2.Value['Children'])) {
            $name = Get-Scalar $c 'Name'
            $mode = Get-Data -Name 'RegValue' -Arguments @(($script:SrpV2Key + '\' + $name), 'EnforcementMode')
            $modeText = 'niet gelezen'
            if ($mode.Ok) { $modeText = ConvertTo-Number ([string] $mode.Value) }
            Add-Line ('REGISTER SrpV2\' + $name + ' EnforcementMode=' + $modeText + ' regels=' + (Get-Scalar $c 'Sub') + ' waarden=' + (Get-Scalar $c 'Vals'))
        }
    }
    return $found
}

# Het effectieve beleid per collectie: type, EnforcementMode en het aantal regels (alleen de tekst van de tags, geen paden of namen).
function Add-EffectivePolicyLines {
    $policy = Get-Data -Name 'EffectivePolicy'
    if (-not $policy.Ok) { Add-Line ('EFFECTIEF niet gelezen (' + $policy.Error + ')'); return 0 }
    $xml = [string] $policy.Value
    $count = 0
    foreach ($m in [regex]::Matches($xml, '(?s)<RuleCollection\b([^>]*?)(/>|>(.*?)</RuleCollection>)')) {
        $attributes = $m.Groups[1].Value
        $type = [regex]::Match($attributes, 'Type="([^"]*)"')
        $mode = [regex]::Match($attributes, 'EnforcementMode="([^"]*)"')
        $rules = 0
        if ($m.Groups[3].Success) { $rules = [regex]::Matches($m.Groups[3].Value, '<File(?:Path|Publisher|Hash)Rule\s').Count }
        $count = $count + 1
        Add-Line ('EFFECTIEF ' + $(if ($type.Success) { ConvertTo-Word $type.Groups[1].Value } else { 'onbekend' }) + ' EnforcementMode=' + $(if ($mode.Success) { ConvertTo-Word $mode.Groups[1].Value } else { 'onbekend' }) + ' regels=' + $rules)
    }
    if ($count -eq 0) { Add-Line ('EFFECTIEF geen RuleCollection in het beleid (lengte ' + $xml.Length + ')') }
    return $count
}

# Een map: de namen met grootte en tijd (hoogstens Max).
function Add-FolderLine {
    param([string] $Label, [string] $Path, [int] $Max = 12)
    $list = Get-Data -Name 'DirList' -Arguments @($Path, $Max)
    if (-not $list.Ok) { Add-Line ('BESTAND ' + $Label + ' niet gelezen (' + $list.Error + ')'); return 0 }
    if ((Get-Scalar $list.Value 'Exists') -ne 'True') { Add-Line ('BESTAND ' + $Label + ' bestaat niet'); return 1 }
    $items = @()
    foreach ($i in @(Get-ValueList $list.Value['Items'])) {
        $time = $null
        if ($i -is [hashtable]) { $time = $i['Time'] }
        $items += ((Get-Scalar $i 'Name') + '(' + (ConvertTo-Number (Get-Scalar $i 'Length')) + ',' + (Format-Stamp $time) + ')')
    }
    Add-Line ('BESTAND ' + $Label + ' bestanden=' + $items.Count + $(if ($items.Count -gt 0) { ' ' + ($items -join ' ') } else { '' })) -Max 420
    return 1
}

# Deel policy: stap 1, de registersleutels, het effectieve beleid en de bestanden.
function Invoke-PolicyPart {
    $stats = @{ keys = 0; files = 0; effective = 0 }
    Add-Line ('TIJD nu=' + (Format-Stamp (Get-Now)))
    $stats.keys = Add-RegistryLines
    $stats.effective = Add-EffectivePolicyLines
    $stats.files = $stats.files + (Add-FileLine -Label 'Registry.pol' -Path $script:PolicyPath)
    $stats.files = $stats.files + (Add-FolderLine -Label 'AppLocker-map' -Path $script:AppLockerFolder)
    return $stats
}

# Een Registry.pol als tekst (Get-Content -Encoding Unicode): de kop PReg (de eerste twee UTF-16-tekens zijn 0x5250 en 0x6765), de versie en de ingangen [sleutel;waarde;type;grootte;gegevens]. Alleen de sleutel en de naam van
# de waarde worden gelezen, nooit de gegevens. De ingangen worden met een reguliere expressie gezocht: een gegevensveld dat toevallig op het begin van een ingang lijkt, zou er een te veel geven (afgeleid, niet gemeten).
function ConvertFrom-PolText {
    param([AllowNull()][string] $Text)
    $r = @{ Header = 'onbekend'; Version = -1; Entries = @() }
    if ([string]::IsNullOrEmpty($Text)) { return $r }
    if (($Text.Length -ge 4) -and (([int] [char] $Text[0]) -eq 0x5250) -and (([int] [char] $Text[1]) -eq 0x6765)) {
        $r.Header = 'PReg'
        $r.Version = [int] [char] $Text[2]
    }
    $found = @()
    foreach ($m in [regex]::Matches($Text, '\[([^\x00]{0,400})\x00;([^\x00]{0,200})\x00;')) {
        $found += @{ Key = $m.Groups[1].Value; Value = $m.Groups[2].Value }
    }
    $r.Entries = $found
    return $r
}

# De ingangen onder een voorvoegsel (kleine letters, zonder slash aan het einde): het aantal waarden, de verschillende sleutels, de namen van de waarden direct onder het voorvoegsel en per eerste onderliggende sleutel
# het aantal waarden, de sleutels en de namen van de waarden.
function Get-PolGroup {
    param([object[]] $Entries, [string] $Prefix)
    $group = @{ Total = 0; KeySet = @{}; RootNames = @{}; Subs = @{} }
    foreach ($e in @($Entries)) {
        $key = [string] $e.Key
        $lower = $key.ToLower()
        if (-not (($lower -eq $Prefix) -or $lower.StartsWith($Prefix + '\'))) { continue }
        $group.Total = $group.Total + 1
        $group.KeySet[$lower] = $true
        $relative = ''
        if ($lower.Length -gt $Prefix.Length) { $relative = $key.Substring($Prefix.Length + 1) }
        $first = $relative
        $slash = $relative.IndexOf('\')
        if ($slash -ge 0) { $first = $relative.Substring(0, $slash) }
        $name = [string] $e.Value
        if ($first.Length -eq 0) {
            $before = 0
            if ($group.RootNames.ContainsKey($name)) { $before = [int] $group.RootNames[$name] }
            $group.RootNames[$name] = $before + 1
        }
        else {
            $sub = $null
            if ($group.Subs.ContainsKey($first)) { $sub = $group.Subs[$first] } else { $sub = @{ Total = 0; KeySet = @{}; Names = @{} }; $group.Subs[$first] = $sub }
            $sub.Total = $sub.Total + 1
            $sub.KeySet[$lower] = $true
            $before = 0
            if ($sub.Names.ContainsKey($name)) { $before = [int] $sub.Names[$name] }
            $sub.Names[$name] = $before + 1
        }
    }
    return $group
}

# De namen van waarden met hun aantal als tekst: naam(n), hoogstens Max namen.
function Get-PolNameText {
    param($Names, [int] $Max = 12)
    $items = @()
    foreach ($n in @($Names.Keys | Sort-Object)) {
        if ($items.Count -ge $Max) { break }
        $items += ((Get-Excerpt -Text ([string] $n) -Max 40) + '(' + $Names[$n] + ')')
    }
    $more = @($Names.Keys).Count - $items.Count
    $text = ($items -join ',')
    if ($more -gt 0) { $text = $text + ',+' + $more }
    if ($text.Length -eq 0) { $text = '-' }
    return $text
}

# De inhoud van de machine-Registry.pol: alleen sleutels, namen en aantallen. Onder SrpV2 per collectie, onder Edge de namen en de onderliggende sleutels, en de aanwijzingen die met ** beginnen (verwijderen).
function Add-PolSummaryLines {
    $stats = @{ entries = 0; srpv2 = 0; edge = 0 }
    $read = Get-Data -Name 'PolText' -Arguments @($script:PolicyPath)
    if (-not $read.Ok) { Add-Line ('POL Registry.pol niet gelezen (' + $read.Error + ')'); return $stats }
    $parsed = ConvertFrom-PolText -Text ([string] $read.Value)
    $entries = @($parsed.Entries)
    $stats.entries = $entries.Count
    $allKeys = @{}
    $directives = 0
    foreach ($e in $entries) {
        $allKeys[([string] $e.Key).ToLower()] = $true
        if (([string] $e.Value).StartsWith('**')) { $directives = $directives + 1 }
    }
    Add-Line ('POL Registry.pol kop=' + $parsed.Header + ' versie=' + $parsed.Version + ' ingangen=' + $entries.Count + ' sleutels=' + @($allKeys.Keys).Count + ' aanwijzingen=' + $directives)
    $srp = Get-PolGroup -Entries $entries -Prefix 'software\policies\microsoft\windows\srpv2'
    $stats.srpv2 = $srp.Total
    Add-Line ('POL SrpV2 waarden=' + $srp.Total + ' sleutels=' + @($srp.KeySet.Keys).Count + ' namen-direct=' + (Get-PolNameText -Names $srp.RootNames -Max 6))
    foreach ($name in @($srp.Subs.Keys | Sort-Object)) {
        $sub = $srp.Subs[$name]
        Add-Line ('POL SrpV2\' + (Get-Excerpt -Text $name -Max 30) + ' waarden=' + $sub.Total + ' sleutels=' + @($sub.KeySet.Keys).Count + ' namen=' + (Get-PolNameText -Names $sub.Names -Max 6))
    }
    $edge = Get-PolGroup -Entries $entries -Prefix 'software\policies\microsoft\edge'
    $stats.edge = $edge.Total
    Add-Line ('POL Edge waarden=' + $edge.Total + ' sleutels=' + @($edge.KeySet.Keys).Count + ' namen-direct=' + (Get-PolNameText -Names $edge.RootNames -Max 14)) -Max 420
    $subs = @()
    foreach ($name in @($edge.Subs.Keys | Sort-Object)) { $subs += ((Get-Excerpt -Text $name -Max 40) + '(' + $edge.Subs[$name].Total + ')') }
    if ($subs.Count -gt 0) { Add-Line ('POL Edge onderliggende sleutels (waarden) ' + ($subs -join ',')) -Max 320 }
    return $stats
}

# De extensielijst van gpt.ini (gPCMachineExtensionNames): groepen tussen blokhaken met GUID's tussen accolades. Alleen de eerste 8 hexadecimale tekens van elke GUID komen in de uitvoer.
function Get-ExtensionText {
    param([AllowNull()][string] $Value)
    $groups = @()
    $total = 0
    foreach ($g in [regex]::Matches([string] $Value, '\[((?:\{[0-9A-Fa-f-]{36}\})+)\]')) {
        $parts = @()
        foreach ($p in [regex]::Matches($g.Groups[1].Value, '\{([0-9A-Fa-f]{8})-[0-9A-Fa-f-]{27}\}')) {
            $parts += $p.Groups[1].Value.ToUpper()
            $total = $total + 1
        }
        $groups += ('[' + ($parts -join '+') + ']')
    }
    return @{ Groups = $groups; Total = $total }
}

# gpt.ini van het lokale groepsbeleid: het versienummer (de lage 16 bits zijn de versie van de computer, de hoge die van de gebruiker), de lijst met extensies voor de computer en de gebruiker en de namen van de overige velden.
function Add-GptLines {
    $stats = @{ version = -1; extensions = 0 }
    $read = Get-Data -Name 'IniLines' -Arguments @($script:GptIniPath)
    if (-not $read.Ok) { Add-Line ('GPT gpt.ini niet gelezen (' + $read.Error + ')'); return $stats }
    $version = -1
    $machine = ''
    $user = ''
    $others = @()
    foreach ($line in @(Get-ValueList $read.Value)) {
        $m = [regex]::Match(([string] $line).Trim(), '^([A-Za-z0-9_]+)\s*=\s*(.*)$')
        if (-not $m.Success) { continue }
        $name = $m.Groups[1].Value
        $value = $m.Groups[2].Value
        if ($name -ieq 'Version') { if ([regex]::IsMatch($value, '^[0-9]{1,10}$')) { $version = [int64] $value } }
        elseif ($name -ieq 'gPCMachineExtensionNames') { $machine = $value }
        elseif ($name -ieq 'gPCUserExtensionNames') { $user = $value }
        else { $others += (Get-Excerpt -Text $name -Max 40) }
    }
    $stats.version = $version
    if ($version -ge 0) {
        $computerVersion = $version % 65536
        $userVersion = ($version - $computerVersion) / 65536
        Add-Line ('GPT gpt.ini versie=' + $version + ' computer=' + $computerVersion + ' gebruiker=' + $userVersion + ' overige-velden=' + $(if ($others.Count -gt 0) { $others -join ',' } else { 'geen' }))
    }
    else { Add-Line ('GPT gpt.ini zonder Version overige-velden=' + $(if ($others.Count -gt 0) { $others -join ',' } else { 'geen' })) }
    $machineText = Get-ExtensionText -Value $machine
    $stats.extensions = $machineText.Total
    Add-Line ('GPT computer-extensies groepen=' + @($machineText.Groups).Count + ' guids=' + $machineText.Total + ' (eerste 8 tekens van elke GUID) ' + (@($machineText.Groups) -join '')) -Max 420
    if ($user.Length -gt 0) {
        $userText = Get-ExtensionText -Value $user
        Add-Line ('GPT gebruiker-extensies groepen=' + @($userText.Groups).Count + ' guids=' + $userText.Total + ' ' + (@($userText.Groups) -join '')) -Max 320
    }
    return $stats
}

# Deel grouppolicy: stap 1, het groepsbeleid van de machine: de dienst gpsvc, de gebeurtenissen van het groepsbeleid, de inhoud van Registry.pol en gpt.ini (alleen namen en aantallen) en de map.
function Invoke-GroupPolicyPart {
    $stats = @{ entries = 0; srpv2 = 0; edge = 0; gptversion = -1; extensions = 0 }
    Add-Line ('TIJD nu=' + (Format-Stamp (Get-Now)))
    $boot = Get-BootTime
    if ($null -ne $boot) { Add-Line ('OPSTART tijd=' + (Format-Stamp $boot)) } else { Add-Line 'OPSTART niet gelezen' }
    $null = Add-ServiceLines -Name 'gpsvc' -Details $false
    $null = Show-PlainLog -Log $script:GpLog -Short 'GroupPolicy/Operational' -Since $boot -Boot $boot -Fields 0
    $null = Add-FileLine -Label 'Registry.pol' -Path $script:PolicyPath
    $pol = Add-PolSummaryLines
    $stats.entries = $pol.entries
    $stats.srpv2 = $pol.srpv2
    $stats.edge = $pol.edge
    $null = Add-FileLine -Label 'gpt.ini' -Path $script:GptIniPath
    $gpt = Add-GptLines
    $stats.gptversion = $gpt.version
    $stats.extensions = $gpt.extensions
    $null = Add-FolderLine -Label 'GroupPolicy-map' -Path $script:GpFolder
    $null = Add-FolderLine -Label 'GroupPolicy-Machine-map' -Path ($script:GpFolder + '\Machine')
    return $stats
}

# De AppLocker-gebeurtenissen vanaf het begin van een stap: een nieuwe 8001 zegt dat het beleid opnieuw is geladen. Een korte pauze eerst: de dienst logt de gebeurtenis kort na het starten.
function Add-EventsSinceLine {
    param($Begin)
    $null = Get-Data -Name 'Sleep' -Arguments @(5)
    $since = $Begin.AddSeconds(-2)
    $stat = Get-EventStat -Log $script:ExeLog -Ids @(8000, 8001, 8002, 8003, 8004, 8005, 8006, 8007) -Since $since -Cap 300
    if (-not $stat.Ok) { Add-Line ('EVENTS-NA EXE and DLL niet gelezen (' + $stat.Error + ')'); return 0 }
    $found = @()
    foreach ($id in @(8000, 8001, 8002, 8003, 8004, 8005, 8006, 8007)) {
        $key = [string] $id
        if ($stat.Stats.ContainsKey($key)) { $found += ($key + '=' + $stat.Stats[$key].N + '[' + $stat.Stats[$key].First + ' .. ' + $stat.Stats[$key].Last + ']') }
    }
    Add-Line ('EVENTS-NA EXE and DLL sinds=' + (Format-Stamp $since) + ' ' + $(if ($found.Count -gt 0) { $found -join ' ' } else { 'geen gebeurtenissen' })) -Max 420
    if ($stat.Stats.ContainsKey('8001')) { return [int] $stat.Stats['8001'].N }
    return 0
}

# De afsluitcode en de eerste regels van een opdracht, voor de regel van de stap.
function Get-CommandText {
    param($Result)
    if (-not $Result.Ok) { return ('niet gestart (' + $Result.Error + ')') }
    $lines = @()
    if (($Result.Value -is [hashtable]) -and $Result.Value.ContainsKey('Lines')) { $lines = @(Get-ValueList $Result.Value['Lines'] | ForEach-Object { ([string] $_).Trim() } | Where-Object { $_.Length -gt 0 } | Select-Object -First 4) }
    return ('afsluitcode=' + (ConvertTo-Number (Get-Scalar $Result.Value 'Exit')) + ' tekst=' + ($lines -join ' / '))
}

# Wachten tot een dienst in de gewenste toestand is (hoogstens Seconds seconden, elke seconde kijken). Geeft @{ Reached; Seconds; State }.
function Wait-ServiceState {
    param([string] $Name, [string] $Wanted, [int] $Seconds)
    $waited = 0
    while ($true) {
        $reading = Read-ScService -Name $Name
        if ($reading.State -eq $Wanted) { return @{ Reached = $true; Seconds = $waited; State = $reading.State } }
        if ($waited -ge $Seconds) { return @{ Reached = $false; Seconds = $waited; State = $reading.State } }
        $null = Get-Data -Name 'Sleep' -Arguments @(1)
        $waited = $waited + 1
    }
}

# Deel appidsvc: stap 2, de dienst stoppen en starten.
function Invoke-AppIdPart {
    $stats = @{ stopExit = -1; startExit = -1; stopped = 'false'; running = 'false'; pidBefore = 0; pidAfter = 0; reloads = 0 }
    $begin = Get-Now
    Add-Line ('TIJD begin=' + (Format-Stamp $begin))
    $before = Read-ScService -Name 'appidsvc'
    $stats.pidBefore = [int64] $before.ProcessId
    Add-Line ('VOOR toestand=' + $before.State + ' pid=' + $before.ProcessId + ' procstart=' + (Get-ProcessStampText $before.ProcessId))
    $stop = Get-Data -Name 'Sc' -Arguments @(, @('stop', 'appidsvc'))
    if ($stop.Ok) { $stats.stopExit = ConvertTo-Number (Get-Scalar $stop.Value 'Exit') }
    Add-Line ('ACTIE sc stop appidsvc ' + (Get-CommandText $stop)) -Max 220
    if ($stats.stopExit -eq 0) {
        $stopped = Wait-ServiceState -Name 'appidsvc' -Wanted 'STOPPED' -Seconds 30
        if ($stopped.Reached) { $stats.stopped = 'true' }
        Add-Line ('WACHT gestopt=' + $stats.stopped + ' na ' + $stopped.Seconds + ' s laatste toestand=' + $stopped.State)
    }
    else { Add-Line 'WACHT niet op het stoppen: sc stop gaf geen afsluitcode 0 (de dienst is niet gestopt of het stoppen is geweigerd)' }
    $start = Get-Data -Name 'Sc' -Arguments @(, @('start', 'appidsvc'))
    if ($start.Ok) { $stats.startExit = ConvertTo-Number (Get-Scalar $start.Value 'Exit') }
    Add-Line ('ACTIE sc start appidsvc ' + (Get-CommandText $start)) -Max 220
    $running = Wait-ServiceState -Name 'appidsvc' -Wanted 'RUNNING' -Seconds 30
    if ($running.Reached) { $stats.running = 'true' }
    Add-Line ('WACHT running=' + $stats.running + ' na ' + $running.Seconds + ' s laatste toestand=' + $running.State)
    $after = Read-ScService -Name 'appidsvc'
    $stats.pidAfter = [int64] $after.ProcessId
    Add-Line ('NA toestand=' + $after.State + ' pid=' + $after.ProcessId + ' procstart=' + (Get-ProcessStampText $after.ProcessId) + ' pid-veranderd=' + $(if ($stats.pidBefore -ne $stats.pidAfter) { 'ja' } else { 'nee' }))
    $stats.reloads = Add-EventsSinceLine -Begin $begin
    return $stats
}

# Deel gpupdate: stap 3, het groepsbeleid van de computer opnieuw toepassen.
function Invoke-GpupdatePart {
    $stats = @{ exit = -1; seconds = 0; reloads = 0 }
    $begin = Get-Now
    Add-Line ('TIJD begin=' + (Format-Stamp $begin))
    $null = Add-FileLine -Label 'Registry.pol voor' -Path $script:PolicyPath
    $run = Get-Data -Name 'Gpupdate' -Arguments @(, @('/target:computer', '/force', '/wait:60'))
    if ($run.Ok) { $stats.exit = ConvertTo-Number (Get-Scalar $run.Value 'Exit') }
    $stats.seconds = [int] ((Get-Now) - $begin).TotalSeconds
    Add-Line ('ACTIE gpupdate /target:computer /force /wait:60 ' + (Get-CommandText $run) + ' seconden=' + $stats.seconds) -Max 260
    $null = Add-FileLine -Label 'Registry.pol na' -Path $script:PolicyPath
    $stats.reloads = Add-EventsSinceLine -Begin $begin
    return $stats
}

# --- De uitvoer ---

Add-Line ('LADDER begin ' + $part)
$stats = @{}
$known = @('service', 'policy', 'grouppolicy', 'appidsvc', 'gpupdate')
if ($part -eq 'service') { $stats = Invoke-ServicePart }
elseif ($part -eq 'policy') { $stats = Invoke-PolicyPart }
elseif ($part -eq 'grouppolicy') { $stats = Invoke-GroupPolicyPart }
elseif ($part -eq 'appidsvc') { $stats = Invoke-AppIdPart }
elseif ($part -eq 'gpupdate') { $stats = Invoke-GpupdatePart }
else { Add-Line ('LADDER onbekend deel: ' + $part) }

foreach ($line in $script:Lines) { Write-Output $line }
if ($script:Skipped -gt 0) { Write-Output ('LADDER uitvoer begrensd: nog ' + $script:Skipped + ' regels niet getoond') }
$partWord = 'unknown'
if ($known -contains $part) { $partWord = $part }
$json = '{"ok":true,"part":"' + $partWord + '"'
if ($part -eq 'service') { $json = $json + ',"boot":' + $stats.boot + ',"services":' + $stats.services + ',"events":' + $stats.events }
elseif ($part -eq 'policy') { $json = $json + ',"keys":' + $stats.keys + ',"files":' + $stats.files + ',"effective":' + $stats.effective }
elseif ($part -eq 'grouppolicy') { $json = $json + ',"entries":' + $stats.entries + ',"srpv2":' + $stats.srpv2 + ',"edge":' + $stats.edge + ',"gptVersion":' + $stats.gptversion + ',"extensions":' + $stats.extensions }
elseif ($part -eq 'appidsvc') { $json = $json + ',"stopExit":' + $stats.stopExit + ',"startExit":' + $stats.startExit + ',"stopped":' + $stats.stopped + ',"running":' + $stats.running + ',"pidBefore":' + $stats.pidBefore + ',"pidAfter":' + $stats.pidAfter + ',"reloads":' + $stats.reloads }
elseif ($part -eq 'gpupdate') { $json = $json + ',"exit":' + $stats.exit + ',"seconds":' + $stats.seconds + ',"reloads":' + $stats.reloads }
$skippedWord = 'false'
if ($script:Skipped -gt 0) { $skippedWord = 'true' }
$json = $json + ',"limited":' + $skippedWord + '}'
Write-Output ('RISE-LADDER ' + $json)
exit 0
