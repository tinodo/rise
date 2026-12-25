# Read-AppControlLayers.ps1 - leest op de test-VM WELKE LAAG van de applicatiecontrole WAT deed (Run Command, SYSTEM, Windows PowerShell 5.1, alleen ASCII, alleen lezen). De pipeline
# (image/build/AppControlLayers.Lib.ps1) draait het na de aanvalstest, in dezelfde run en op dezelfde VM (zo kloppen de tijden), en toont het in de sectie 'Welke laag deed wat' van de
# samenvatting. Aanleiding: in de auditbouw 2026.12.4 werden 20 van 35 aanvalspogingen niet geblokkeerd, terwijl apply-profile.ps1 het AppLocker-beleid zonder -AuditOnly maakt en alleen
# App Control (WDAC) in audit staat: 'audit blokkeert niets' verklaart dat dus niet vanzelf. Dit script verandert niets op de VM en beoordeelt niets: het geeft wat de VM zegt.
# Run Command geeft hoogstens 4096 tekens terug, dus de pipeline roept het in delen aan ($RiseLayersPart):
#   acceptance     per poging van de aanvalstest: soort en verwachting uit het plan van acceptance.ps1 (zonder -Apply: dat wijzigt niets). Wat er per poging gebeurde (afsluitcode, start, events, statisch
#                  oordeel, firewall, gevolg, waarneming) staat in C:\RISE\logs\acceptance.log: een compact logboek (hoogstens ongeveer 12 KB, een regel per poging van hoogstens 170 tekens) dat de pipeline
#                  in zijn geheel ophaalt (deel acceptance-log) en zelf leest. Dit deel telt alleen hoeveel pogingen er een regel in dat formaat hebben.
#   state          de dienst Application Identity (AppIDSvc; sc query appidsvc, de driver sc query appid en sc qtriggerinfo appidsvc), het EFFECTIEVE AppLocker-beleid (Get-AppLockerPolicy -Effective -Xml; per collectie
#                  alleen het type, de EnforcementMode en het aantal regels, nooit de regels zelf; zonder cmdlet de registersleutel SrpV2 als terugval), of dat beleid de bedoelde RISE-regels zijn (de vingerafdruk in
#                  C:\RISE\state\applocker.sha256 tegen die van Get-RiseAppLockerState uit het image, zoals de probe) en CiTool --list-policies -json (per beleid FriendlyName, IsEnforced,
#                  IsAuthorized en PolicyOptions; geen inhoud).
#   events-exe     het logboek Microsoft-Windows-AppLocker/EXE and DLL: het aantal per gebeurtenis-ID (totaal en vanaf het venster) en de top 10 paden van 8003 (audit: zou blokkeren) en 8004 (blokkeerde).
#   events-script  de logboeken MSI and Script en Packaged app-Execution: dezelfde tellingen en de top 10 paden van 8006 (audit) en 8007 (blokkeerde) uit MSI and Script.
#   events-rules   per AppLocker-logboek en per ID 8000 tot en met 8007 het aantal vanaf het venster, verdeeld naar SYSTEM, student en overig volgens TargetUser in UserData van de gebeurtenis (en ter vergelijking
#                  de SID in de kop: dat is bij AppLocker de aanroeper, de SYSTEM-launcher; nooit een naam), en de namen van de regels
#                  (RuleName) per ID van 8002 tot en met 8007: 8002 en 8005 (toegestaan) bewijzen dat AppLocker de processen beoordeelt.
#   wdac           het logboek Code Integrity (wevtutil gli en gl: grootte, instelling, aantal records, oudste record), de tijden van gebeurtenissen 3099 naast de start van Windows en van WaAppAgent.exe, de
#                  status uit Win32_DeviceGuard (UsermodeCodeIntegrityPolicyEnforcementStatus) en de top 10 bestanden van 3076 en 3077 vanaf het venster.
#   defender       Get-MpPreference (alleen DisableRealtimeMonitoring en de ASR-regels met hun actie, het ID op acht tekens na) en de gebeurtenissen 1121 en 1122 van Defender vanaf het venster.
#   acceptance-log het hele logboek van de aanvalstest als een regel in een kopie (C:\RISE\state\pipeline-acceptance-log.txt; de regels staan achter elkaar met ~NL~ ertussen) met lengte en SHA-256;
#                  de pipeline haalt de kopie in stukken van 3000 tekens op met Read-AcceptanceChunk.ps1 en controleert die (zoals bij het resultaat van de aanvalstest).
# De pipeline geeft het script voorvoegsels: $RiseLayersPart en $RiseLayersSince (het begin van het venster voor de gebeurtenissen, UTC, yyyy-MM-ddTHH:mm:ssZ: een minuut voor het begin
# van de aanvalstest; mag leeg zijn). De uitvoer begint met 'LAGEN begin <deel>', blijft onder ~3600 tekens (daarna vallen regels weg en zegt een regel dat) en eindigt met
# RISE-LAYERS {"ok":true,"part":"<deel>",...} met alleen getallen, codes en true of false. Alles is ingekort, ASCII en gemaskeerd (GUID's, SID's, profielmappen, e-mailadressen, de naam van deze
# computer en het token van de aanvalstest). Het script gebruikt alleen cmdlets, native opdrachten (sc.exe, wevtutil.exe, CiTool.exe) en gewone operators, geen .NET-typen buiten de kern: zo werkt het ook in
# Constrained Language Mode (ToXml() op een gebeurtenis niet: de XML komt van wevtutil qe). Een bron die ontbreekt of niet te lezen is, geeft een regel met de reden; het script breekt nooit af. De tests
# zetten $RiseLayersProviders (een hashtable met scriptblokken per bron) en de paden $RiseLayersAcceptanceScript, $RiseLayersAcceptanceLog, $RiseLayersStateFile, $RiseLayersModule, $RiseLayersLogCopy en $RiseLayersLogMax.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$part = 'acceptance'
if (Test-Path variable:RiseLayersPart) { $part = ([string] $RiseLayersPart).Trim() }
$sinceText = ''
if (Test-Path variable:RiseLayersSince) { $sinceText = [string] $RiseLayersSince }
$override = @{}
if (Test-Path variable:RiseLayersProviders) { $override = $RiseLayersProviders }
$acceptanceScript = 'C:\RISE\bin\acceptance.ps1'
if (Test-Path variable:RiseLayersAcceptanceScript) { $acceptanceScript = [string] $RiseLayersAcceptanceScript }
$acceptanceLog = 'C:\RISE\logs\acceptance.log'
if (Test-Path variable:RiseLayersAcceptanceLog) { $acceptanceLog = [string] $RiseLayersAcceptanceLog }
$stateFile = 'C:\RISE\state\applocker.sha256'
if (Test-Path variable:RiseLayersStateFile) { $stateFile = [string] $RiseLayersStateFile }
$moduleFile = 'C:\RISE\bin\lib\RiseAppControl.psm1'
if (Test-Path variable:RiseLayersModule) { $moduleFile = [string] $RiseLayersModule }
$logCopy = 'C:\RISE\state\pipeline-acceptance-log.txt'
if (Test-Path variable:RiseLayersLogCopy) { $logCopy = [string] $RiseLayersLogCopy }
$logMax = 60000
if (Test-Path variable:RiseLayersLogMax) { $logMax = [int] $RiseLayersLogMax }

$script:Lines = @()
$script:Chars = 0
$script:Skipped = 0
# De uitvoer blijft onder deze grens (tekens): Run Command geeft er hoogstens 4096 terug en de laatste regels (de resultaatregel, de melding van een begrensde uitvoer) komen erbij.
$script:MaxChars = 3600
# Hoeveel gebeurtenissen het script hoogstens telt (de nieuwste) en hoeveel meldingen het voor de paden leest.
$script:MaxEvents = 20000
$script:MaxMessages = 2000
$script:TopPaths = 10

# Maskeert wat niet in een samenvatting van een publieke repository hoort: GUID's (ook zonder streepjes of met accolades), SID's van accounts, profielmappen,
# e-mailadressen en tenantdomeinen, domein\naam en de naam van deze computer met een gebruiker erachter.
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

# Eerst maskeren, dan pas inkorten, zodat een afgekapt ID geen restant achterlaat. De namen met het token van de aanvalstest (acht hexadecimale tekens) krijgen <token>: zo vallen de
# paden van verschillende pogingen en van verschillende runs samen in een groep.
function Get-Excerpt {
    param([AllowNull()][string] $Text, [int] $Max = 150)
    $t = Protect-Text -Text $Text
    $t = [regex]::Replace($t, '(?i)(rise-acc-|acceptance-|acc-|ctl-|ok-|marker-|absent-)[0-9a-f]{8}(?![0-9a-f])', '$1<token>')
    return (ConvertTo-Ascii -Text $t -Max $Max)
}

function Get-ErrorText {
    param($ErrorRecord)
    $message = ''
    try { $message = [string] $ErrorRecord.Exception.Message } catch { $message = 'onbekende fout' }
    return (Get-Excerpt -Text $message -Max 120)
}

function Format-Time {
    param($Time)
    if ($Time -is [datetime]) { return ($Time.ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss') + 'Z') }
    return 'onbekend'
}

# Een woord uit de uitvoer van een bron (een status of een starttype): alleen letters, hoogstens 24 tekens; leeg wordt 'unknown'.
function ConvertTo-Word {
    param([AllowNull()][string] $Text)
    $t = [regex]::Replace([string] $Text, '[^A-Za-z_]', '')
    if ($t.Length -gt 24) { $t = $t.Substring(0, 24) }
    if ($t.Length -eq 0) { return 'unknown' }
    return $t
}

# Een veld van een regel met scheidingstekens: zonder | en zonder regeleinden, ingekort; leeg wordt '-'.
function ConvertTo-Field {
    param([AllowNull()][string] $Text, [int] $Max = 40)
    $t = (Get-Excerpt -Text $Text -Max $Max).Replace('|', '/').Trim()
    if ($t.Length -eq 0) { return '-' }
    return $t
}

# De uitvoer wordt eerst verzameld en pas aan het einde geschreven: zo kan het script de lengte bewaken en geven functies die een waarde teruggeven niets aan de uitvoer. Past een regel
# niet meer binnen de grens, dan valt ze weg en telt Skipped.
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

# Een eigenschap van een object of een sleutel van een hashtable als tekst ('' als ze er niet is) of als lijst. Select-Object -ExpandProperty werkt in elke taalmodus en geeft bij een
# ontbrekende eigenschap alleen een (onderdrukte) fout.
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

function Get-List {
    param($Object, [string] $Name)
    if ($null -eq $Object) { return @() }
    if ($Object -is [hashtable]) {
        if ($Object.ContainsKey($Name)) { return @($Object[$Name]) }
        return @()
    }
    return @($Object | Select-Object -ExpandProperty $Name -ErrorAction SilentlyContinue)
}

# --- De standaardbronnen: alleen cmdlets en native opdrachten ---
$script:Default = @{}
$script:Default['Now'] = { Get-Date }
# Het plan van de aanvalstest: acceptance.ps1 zonder -Apply schrijft alleen het plan en wijzigt niets. Alle uitvoer (ook van andere stromen) telt mee.
$script:Default['PlanLines'] = {
    param($Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw 'acceptance.ps1 bestaat niet' }
    @(& $Path *>&1 | ForEach-Object { "$_" })
}
$script:Default['LogLines'] = {
    param($Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw 'acceptance.log bestaat niet' }
    @(Get-Content -LiteralPath $Path -ErrorAction Stop | ForEach-Object { "$_" })
}
$script:Default['AppId'] = {
    $service = Get-Service -Name 'appidsvc' -ErrorAction Stop
    @{ Status = "$($service.Status)"; StartType = "$($service.StartType)" }
}
# De terugval voor een sessie waarin Get-Service geen starttype geeft: sc.exe werkt in elke taalmodus.
$script:Default['AppIdSc'] = {
    $exe = Join-Path $env:SystemRoot 'System32\sc.exe'
    $query = @(& $exe query appidsvc 2>&1 | ForEach-Object { "$_" })
    $config = @(& $exe qc appidsvc 2>&1 | ForEach-Object { "$_" })
    $status = ''
    $start = ''
    foreach ($line in $query) {
        $m = [regex]::Match([string] $line, '^\s*STATE\s+:\s+\d+\s+(\S+)')
        if ($m.Success) { $status = $m.Groups[1].Value }
    }
    foreach ($line in $config) {
        $m = [regex]::Match([string] $line, '^\s*START_TYPE\s+:\s+\d+\s+(\S+)')
        if ($m.Success) { $start = $m.Groups[1].Value }
    }
    if (($status -eq '') -and ($start -eq '')) { throw 'sc.exe gaf geen status en geen starttype' }
    @{ Status = $status; StartType = $start }
}
$script:Default['PolicyXml'] = {
    Import-Module AppLocker -ErrorAction Stop
    [string] (Get-AppLockerPolicy -Effective -Xml -ErrorAction Stop)
}
# De terugval: de registersleutel SrpV2 (waar AppLocker zijn beleid bewaart). Per collectie de waarde EnforcementMode (0 AuditOnly, 1 Enabled, ontbreekt: NotConfigured) en het aantal regels (de subsleutels).
$script:Default['PolicyRegistry'] = {
    $base = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\SrpV2'
    if (-not (Test-Path -LiteralPath $base)) { return @() }
    @(Get-ChildItem -LiteralPath $base -ErrorAction Stop | ForEach-Object {
            $mode = 'NotConfigured'
            $value = @(Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction SilentlyContinue | Select-Object -ExpandProperty EnforcementMode -ErrorAction SilentlyContinue)
            if ($value.Count -gt 0) {
                if ([string] $value[0] -eq '1') { $mode = 'Enabled' } elseif ([string] $value[0] -eq '0') { $mode = 'AuditOnly' } else { $mode = 'waarde ' + [string] $value[0] }
            }
            $rules = @(Get-ChildItem -LiteralPath $_.PSPath -ErrorAction SilentlyContinue).Count
            @{ Type = "$($_.PSChildName)"; Mode = $mode; Rules = [int] $rules; Allow = -1; Deny = -1; Services = '' }
        })
}
$script:Default['StateFile'] = {
    param($Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw 'het bestand bestaat niet' }
    $first = @(Get-Content -LiteralPath $Path -ErrorAction Stop | Select-Object -First 1)
    if ($first.Count -eq 0) { throw 'het bestand is leeg' }
    ([string] $first[0]).Trim()
}
# De actuele vingerafdruk zoals de probe die berekent: Get-RiseAppLockerState uit de module van het image (RiseAppControl.psm1).
$script:Default['Fingerprint'] = {
    param($Module)
    if (-not (Test-Path -LiteralPath $Module -PathType Leaf)) { throw 'RiseAppControl.psm1 bestaat niet' }
    Import-Module -Name $Module -Force -DisableNameChecking -ErrorAction Stop
    $state = Get-RiseAppLockerState
    ([string] $state.Fingerprint).Trim()
}
$script:Default['CiTool'] = {
    $exe = Join-Path $env:SystemRoot 'System32\CiTool.exe'
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { throw 'CiTool.exe bestaat niet' }
    # De lege invoer voorkomt dat CiTool bij een fout wacht op een toetsaanslag.
    $out = @('' | & $exe --list-policies -json 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { throw ('CiTool gaf afsluitcode ' + $LASTEXITCODE) }
    $text = ($out -join "`n").Trim()
    $brace = $text.IndexOf('{')
    if ($brace -lt 0) { throw 'de uitvoer van CiTool bevat geen JSON' }
    $data = $text.Substring($brace) | ConvertFrom-Json
    $list = @($data | Select-Object -ExpandProperty Policies -ErrorAction SilentlyContinue)
    if ($list.Count -eq 0) { $list = @($data) }
    @($list | ForEach-Object {
            @{ Name = (Get-Scalar $_ 'FriendlyName'); System = (Get-Scalar $_ 'IsSystemPolicy'); Enforced = (Get-Scalar $_ 'IsEnforced'); Authorized = (Get-Scalar $_ 'IsAuthorized'); Options = @(Get-List $_ 'PolicyOptions') }
        })
}
# De tellingen van een logboek: per gebeurtenis-ID het aantal (de nieuwste Max gebeurtenissen) en het aantal vanaf het begin van het venster. Zonder gebeurtenissen geeft Get-WinEvent de fout
# NoMatchingEventsFound: dat is een leeg resultaat. Elke andere fout (een logboek dat niet bestaat) gaat door.
$script:Default['EventCounts'] = {
    param($Log, $Max, $Since)
    $found = @()
    try {
        $found = @(Get-WinEvent -FilterHashtable @{ LogName = $Log } -MaxEvents $Max -ErrorAction Stop)
    }
    catch {
        if ("$($_.FullyQualifiedErrorId)" -notlike 'NoMatchingEventsFound*') { throw }
    }
    $total = @{}
    $window = @{}
    foreach ($e in $found) {
        $key = "$($e.Id)"
        $total[$key] = 1 + [int] $total[$key]
        if (($null -ne $Since) -and ($e.TimeCreated -ge $Since)) { $window[$key] = 1 + [int] $window[$key] }
    }
    @{ Read = [int] $found.Count; Total = $total; Window = $window }
}
# De meldingen van bepaalde gebeurtenissen vanaf het begin van het venster (het pad staat in de tekst van de melding; de tekst opmaken is traag, dus hoogstens Max).
$script:Default['EventMessages'] = {
    param($Log, $Ids, $Since, $Max)
    $filter = @{ LogName = $Log; Id = $Ids }
    if ($null -ne $Since) { $filter['StartTime'] = $Since }
    $found = @()
    try {
        $found = @(Get-WinEvent -FilterHashtable $filter -MaxEvents $Max -ErrorAction Stop)
    }
    catch {
        if ("$($_.FullyQualifiedErrorId)" -notlike 'NoMatchingEventsFound*') { throw }
    }
    @($found | ForEach-Object {
            $props = @($_.Properties | ForEach-Object { "$($_.Value)" })
            $first = ''
            if ($props.Count -gt 0) { $first = [string] $props[0] }
            @{ Id = [int] $_.Id; Message = "$($_.Message)"; First = $first }
        })
}
# De uitvoer van sc.exe (query en qtriggerinfo): sc.exe werkt in elke taalmodus.
$script:Default['ScText'] = {
    param($ScArguments)
    $exe = Join-Path $env:SystemRoot 'System32\sc.exe'
    @(& $exe @ScArguments 2>&1 | ForEach-Object { "$_" })
}
# De SID's van de lokale accounts die er nu zijn. De tijdelijke gebruiker van de aanvalstest wordt na de test verwijderd: zijn SID staat dus niet in deze lijst.
$script:Default['LocalSids'] = {
    @(Get-LocalUser -ErrorAction Stop | ForEach-Object { "$($_.SID)" })
}
# De terugval als Get-LocalUser niet laadt (de module LocalAccounts): de lokale accounts via CIM.
$script:Default['LocalSidsCim'] = {
    @(Get-CimInstance -ClassName 'Win32_UserAccount' -Filter 'LocalAccount=True' -ErrorAction Stop | ForEach-Object { "$($_.SID)" })
}
# Het aantal gebeurtenissen per ID en gebruiker vanaf het begin van het venster: de sleutel is '<ID>|<TargetUser>|<SID in de kop>'. TargetUser staat in UserData van de gebeurtenis (de naam van het veld is
# afgeleid en niet gemeten: het element TargetUser, anders het eerste element met User in de naam; Fields telt per gevonden veldnaam); de SID in de kop (Security UserID) is de gebruiker die de gebeurtenis
# schreef, bij AppLocker de aanroeper: de SYSTEM-launcher van de aanvalstest, niet de student. De XML komt van wevtutil qe (ToXml() bestaat niet in Constrained Language Mode).
$script:Default['EventUsers'] = {
    param($Log, $Ids, $Since, $Max)
    $events = @(Invoke-WevtQuery -Log $Log -Query (Get-WevtQuery -Ids @($Ids) -Since $Since) -Max $Max)
    $counts = @{}
    $fields = @{}
    foreach ($item in $events) {
        $e = [string] $item
        $id = ''
        $m = [regex]::Match($e, '<EventID[^>]*>(\d+)</EventID>')
        if ($m.Success) { $id = $m.Groups[1].Value }
        $header = ''
        $m = [regex]::Match($e, '<Security UserID=[''"]([^''"]*)[''"]')
        if ($m.Success) { $header = $m.Groups[1].Value }
        $target = ''
        $name = '(geen)'
        $block = [regex]::Match($e, '(?s)<UserData>(.*?)</UserData>')
        if ($block.Success) {
            $u = [regex]::Match($block.Groups[1].Value, '<(TargetUser)>([^<]*)</\1>')
            if (-not $u.Success) { $u = [regex]::Match($block.Groups[1].Value, '<([A-Za-z]*User[A-Za-z]*)>([^<]*)</\1>') }
            if ($u.Success) { $name = $u.Groups[1].Value; $target = $u.Groups[2].Value }
        }
        $fields[$name] = 1 + [int] $fields[$name]
        $key = $id + '|' + $target + '|' + $header
        $counts[$key] = 1 + [int] $counts[$key]
    }
    @{ Read = [int] $events.Count; Counts = $counts; Fields = $fields }
}
# De gebeurtenissen als XML-tekst (wevtutil qe werkt in elke taalmodus; ToXml() op een gebeurtenis niet). Een element per gebeurtenis, de nieuwste eerst.
function Get-WevtQuery {
    param([object[]] $Ids, $Since)
    $idText = (@($Ids | ForEach-Object { 'EventID=' + $_ }) -join ' or ')
    $query = '*[System[(' + $idText + ')'
    if ($null -ne $Since) { $query = $query + " and TimeCreated[@SystemTime>='" + $Since.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.000Z') + "']" }
    return ($query + ']]')
}
function Invoke-WevtQuery {
    param([string] $Log, [string] $Query, [int] $Max)
    $exe = Join-Path $env:SystemRoot 'System32\wevtutil.exe'
    $lines = @(& $exe qe $Log ('/q:' + $Query) ('/c:' + $Max) '/rd:true' '/f:xml' 2>&1 | ForEach-Object { "$_" })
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
# De namen van de regels (RuleName) van AppLocker-gebeurtenissen met een ID vanaf het begin van het venster.
$script:Default['RuleNames'] = {
    param($Log, $Id, $Since, $Max)
    $events = @(Invoke-WevtQuery -Log $Log -Query (Get-WevtQuery -Ids @($Id) -Since $Since) -Max $Max)
    @($events | ForEach-Object { [regex]::Match([string] $_, '(?s)<RuleName>(.*?)</RuleName>') } | ForEach-Object { ConvertFrom-XmlText -Text $_.Groups[1].Value })
}
# wevtutil gli (informatie over het logboek) of wevtutil gl (instellingen): de regels 'naam: waarde' als hashtable.
$script:Default['WevtInfo'] = {
    param($Command, $Log)
    $exe = Join-Path $env:SystemRoot 'System32\wevtutil.exe'
    $lines = @(& $exe $Command $Log 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { throw ('wevtutil ' + $Command + ' mislukte (afsluitcode ' + $LASTEXITCODE + ')') }
    $info = @{}
    foreach ($line in $lines) {
        $m = [regex]::Match([string] $line, '^\s*([A-Za-z]+):\s*(.*?)\s*$')
        if ($m.Success) { $info[$m.Groups[1].Value] = $m.Groups[2].Value }
    }
    $info
}
$script:Default['DeviceGuard'] = {
    $item = @(Get-CimInstance -Namespace 'root\Microsoft\Windows\DeviceGuard' -ClassName 'Win32_DeviceGuard' -ErrorAction Stop | Select-Object -First 1)
    if ($item.Count -eq 0) { throw 'Win32_DeviceGuard gaf geen exemplaar' }
    @{ Usermode = (Get-Scalar $item[0] 'UsermodeCodeIntegrityPolicyEnforcementStatus'); Kernel = (Get-Scalar $item[0] 'CodeIntegrityPolicyEnforcementStatus') }
}
$script:Default['BootTime'] = {
    $os = @(Get-CimInstance -ClassName 'Win32_OperatingSystem' -ErrorAction Stop | Select-Object -First 1)
    if ($os.Count -eq 0) { throw 'Win32_OperatingSystem gaf geen exemplaar' }
    $os[0].LastBootUpTime
}
# Wanneer de processen van de Azure-agent zijn gestart (het oudste exemplaar per naam). Een proces dat niet draait, staat er niet in.
$script:Default['Processes'] = {
    param($Names)
    $result = @()
    foreach ($name in $Names) {
        $found = @(Get-Process -Name $name -ErrorAction SilentlyContinue | Sort-Object StartTime | Select-Object -First 1)
        if ($found.Count -gt 0) { $result += @{ Name = $name; Start = $found[0].StartTime } }
    }
    $result
}
# De nieuwste gebeurtenissen 3099 (een Code Integrity-beleid is geladen) met hun tijd, de naam van het beleid, de Status en de Options.
$script:Default['CiPolicyEvents'] = {
    param($Log, $Max)
    $events = @(Invoke-WevtQuery -Log $Log -Query (Get-WevtQuery -Ids @(3099) -Since $null) -Max $Max)
    @($events | ForEach-Object {
            $e = [string] $_
            $time = ''
            $m = [regex]::Match($e, '<TimeCreated SystemTime=[''"]([^''"]+)[''"]')
            if ($m.Success) { $time = $m.Groups[1].Value }
            @{ Time = $time; Name = (Get-XmlData -Event $e -Name 'PolicyNameBuffer'); Status = (Get-XmlData -Event $e -Name 'Status'); Options = (Get-XmlData -Event $e -Name 'Options') }
        })
}
# De bestanden van gebeurtenissen 3076 en 3077 vanaf het begin van het venster (de naam van het bestand dat Code Integrity beoordeelde).
$script:Default['CiFiles'] = {
    param($Log, $Since, $Max)
    $events = @(Invoke-WevtQuery -Log $Log -Query (Get-WevtQuery -Ids @(3076, 3077) -Since $Since) -Max $Max)
    @($events | ForEach-Object {
            $e = [string] $_
            $id = ''
            $m = [regex]::Match($e, '<EventID[^>]*>(\d+)</EventID>')
            if ($m.Success) { $id = $m.Groups[1].Value }
            @{ Id = $id; File = (Get-XmlData -Event $e -Name 'File Name') }
        })
}
# De instellingen van Defender die voor de vraag tellen: of de real-time bescherming uit staat en de regels voor het verkleinen van het aanvalsoppervlak (ASR) met hun actie.
$script:Default['MpPreference'] = {
    $p = Get-MpPreference -ErrorAction Stop
    $ids = @()
    $actions = @()
    if ($null -ne $p.AttackSurfaceReductionRules_Ids) { $ids = @($p.AttackSurfaceReductionRules_Ids | ForEach-Object { "$_" }) }
    if ($null -ne $p.AttackSurfaceReductionRules_Actions) { $actions = @($p.AttackSurfaceReductionRules_Actions | ForEach-Object { "$_" }) }
    @{ Realtime = "$($p.DisableRealtimeMonitoring)"; AsrIds = $ids; AsrActions = $actions }
}
# Het logboek van de aanvalstest als tekst.
$script:Default['LogText'] = {
    param($Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw 'acceptance.log bestaat niet' }
    $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
    if ($null -eq $raw) { return '' }
    [string] $raw
}
$script:Default['WriteCopy'] = {
    param($Path, $Text)
    $directory = Split-Path -Parent $Path
    if ($directory -and -not (Test-Path -LiteralPath $directory)) { $null = New-Item -ItemType Directory -Force -Path $directory }
    Set-Content -LiteralPath $Path -Value $Text -Encoding Ascii -NoNewline -ErrorAction Stop
}
# De controlesom: Get-FileHash, en zo niet certutil.exe (zoals Run-Acceptance.ps1).
$script:Default['Sha256'] = {
    param($Path)
    try {
        $hash = [string] (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash
        if ($hash -match '^[0-9A-Fa-f]{64}$') { return $hash.ToLower() }
    }
    catch { $hash = '' }
    $exe = Join-Path $env:SystemRoot 'System32\certutil.exe'
    foreach ($line in @(& $exe -hashfile $Path SHA256 2>&1 | ForEach-Object { "$_" })) {
        $candidate = [regex]::Replace($line, '\s', '')
        if ($candidate -match '^[0-9A-Fa-f]{64}$') { return $candidate.ToLower() }
    }
    throw 'de controlesom kon niet worden berekend'
}

# Een bron lezen: de standaardbron, of de bron die de test meegaf. Het resultaat is @{ Ok; Value } of @{ Ok = $false; Error }.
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

function Get-Now {
    $r = Get-Data -Name 'Now'
    if ($r.Ok -and ($r.Value -is [datetime])) { return $r.Value }
    return (Get-Date)
}

# Een tijd uit een voorvoegsel van de pipeline (yyyy-MM-ddTHH:mm:ssZ), of $null als ze leeg of niet te lezen is. De cast naar [datetime] geeft de lokale tijd van de VM,
# net als de tijden die de bronnen teruggeven.
function ConvertFrom-StampText {
    param([AllowNull()][string] $Text)
    if ([string]::IsNullOrEmpty($Text)) { return $null }
    if (-not [regex]::IsMatch($Text, '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$')) { return $null }
    $time = $null
    try { $time = [datetime] $Text } catch { $time = $null }
    return $time
}

# Het effectieve AppLocker-beleid (XML) als lijst van collecties: type, EnforcementMode, aantal regels (path, publisher en hash), hoeveel Allow en Deny en de modus van de diensten.
function ConvertFrom-PolicyXml {
    param([AllowNull()][string] $Xml)
    $result = @()
    $pieces = [regex]::Split([string] $Xml, '<RuleCollection\s')
    for ($i = 1; $i -lt $pieces.Count; $i++) {
        $piece = [string] $pieces[$i]
        $head = [regex]::Match($piece, '^[^>]*').Value
        $type = ''
        $mode = ''
        $t = [regex]::Match($head, 'Type="([^"]*)"')
        if ($t.Success) { $type = $t.Groups[1].Value }
        $e = [regex]::Match($head, 'EnforcementMode="([^"]*)"')
        if ($e.Success) { $mode = $e.Groups[1].Value }
        $services = ''
        $s = [regex]::Match($piece, '<Services\s+EnforcementMode="([^"]*)"')
        if ($s.Success) { $services = $s.Groups[1].Value }
        $result += @{
            Type = $type
            Mode = $mode
            Rules = [int] ([regex]::Matches($piece, '<File(?:Path|Publisher|Hash)Rule\s').Count)
            Allow = [int] ([regex]::Matches($piece, '<File(?:Path|Publisher|Hash)Rule\s[^>]*Action="Allow"').Count)
            Deny = [int] ([regex]::Matches($piece, '<File(?:Path|Publisher|Hash)Rule\s[^>]*Action="Deny"').Count)
            Services = $services
        }
    }
    return $result
}

# Het pad uit de tekst van een AppLocker-melding ('<pad> was prevented from running.' en '... was allowed to run but would have been prevented from running if the AppLocker policy were enforced.').
# Zonder herkenbare tekst: het begin van de melding, anders de eerste eigenschap. Gemaskeerd en ingekort tot het einde van het pad.
function Get-EventPath {
    param($Event)
    $message = [string] (Get-Scalar $Event 'Message')
    $path = ''
    $m = [regex]::Match($message, '^(.+?) was (?:allowed|prevented)')
    if ($m.Success) { $path = $m.Groups[1].Value }
    elseif ($message.Trim().Length -gt 0) { $path = $message }
    elseif ((Get-Scalar $Event 'First').Length -gt 0) { $path = Get-Scalar $Event 'First' }
    else { $path = '(geen pad in de melding)' }
    $path = Get-Excerpt -Text $path -Max 400
    if ($path.Length -gt 75) { $path = '...' + $path.Substring($path.Length - 72) }
    return $path
}

# --- De delen ---

# Deel acceptance: per poging soort en verwachting (plan) en wat het logboek van de aanvalstest zegt. Geeft de getallen voor de resultaatregel.
function Invoke-AcceptancePart {
    $stats = @{ plan = -1; log = -1; attempts = 0 }
    $planIds = @()
    $planKind = @{}
    $planExpect = @{}
    $plan = Get-Data -Name 'PlanLines' -Arguments @($acceptanceScript)
    if (-not $plan.Ok) {
        Add-Line ('PLAN niet gelezen (' + $plan.Error + '): soort en verwachting ontbreken')
    }
    else {
        foreach ($line in @($plan.Value)) {
            $m = [regex]::Match([string] $line, '^\s+([a-z0-9][a-z0-9-]*) \| ([a-z]+) \| verwacht ([a-z]+) \|')
            if ($m.Success) {
                $planIds += $m.Groups[1].Value
                $planKind[$m.Groups[1].Value] = $m.Groups[2].Value
                $planExpect[$m.Groups[1].Value] = $m.Groups[3].Value
            }
        }
        $stats.plan = $planIds.Count
        if ($planIds.Count -eq 0) { Add-Line ('PLAN geen poging herkend in de uitvoer van acceptance.ps1 (' + @($plan.Value).Count + ' regels): soort en verwachting ontbreken') }
        else { Add-Line ('PLAN ' + $planIds.Count + ' pogingen uit acceptance.ps1 zonder -Apply (soort en verwachting)') }
    }

    # Hoeveel pogingen hebben een regel in het logboek: het compacte formaat (<id> <uitkomst>/<verwacht> L=... of een informatieve controle <id> r=... obs=...), dat met een tijd en [ATT] ervoor, of het oude
    # formaat van het image (<tijd> [INFO] <id>: <uitkomst> (resultaat van het proces ...)). De regels zelf leest de pipeline uit de kopie van het deel acceptance-log: ze passen met alle velden niet in de 4096 tekens
    # van een Run Command.
    $log = Get-Data -Name 'LogLines' -Arguments @($acceptanceLog)
    if (-not $log.Ok) {
        Add-Line ('LOG acceptance.log niet gelezen (' + $log.Error + ')')
    }
    else {
        $rows = @($log.Value)
        $withLine = 0
        $stamp = '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z '
        foreach ($raw in $rows) {
            $text = [string] $raw
            if ([regex]::IsMatch($text, '^[a-z0-9][a-z0-9-]* (?:(?:blocked|allowed|absent|error)/[a-z]*(?: |$)|(?:L|r|s|e|rule|al|alr|fw|fx|pre|obs)=)')) { $withLine = $withLine + 1 }
            elseif ([regex]::IsMatch($text, $stamp + '\[ATT\] (?!canary )[a-z0-9][a-z0-9-]* ')) { $withLine = $withLine + 1 }
            elseif ([regex]::IsMatch($text, $stamp + '\[INFO\] [a-z0-9][a-z0-9-]*: (?:blocked|allowed|absent|error) \(resultaat van het proces ')) { $withLine = $withLine + 1 }
        }
        $stats.log = $withLine
        Add-Line ('LOG ' + $rows.Count + ' regels in acceptance.log; ' + $withLine + ' pogingen met een regel (formaat compact, met [ATT] of oud)')
    }

    $stats.attempts = $planIds.Count
    foreach ($id in $planIds) {
        Add-Line ('ATT ' + $id + '|' + [string] $planKind[$id] + '|' + [string] $planExpect[$id])
    }
    return $stats
}

# Deel state: AppIDSvc, het effectieve AppLocker-beleid, de vingerafdruk en CiTool.
function Invoke-StatePart {
    $stats = @{ appid = 'unknown'; collections = -1; enforced = -1; audit = -1; fingerprint = 'unknown'; citool = -1 }
    Add-Line ('TIJD nu ' + (Format-Time (Get-Now)))

    $service = Get-Data -Name 'AppId'
    $via = ''
    if (-not $service.Ok) {
        $first = $service.Error
        $service = Get-Data -Name 'AppIdSc'
        $via = ' (sc.exe; Get-Service: ' + $first + ')'
    }
    if (-not $service.Ok) {
        Add-Line ('APPID AppIDSvc niet te lezen (' + $service.Error + ')')
    }
    else {
        $stats.appid = ConvertTo-Word -Text (Get-Scalar $service.Value 'Status')
        Add-Line ('APPID AppIDSvc (Application Identity): Status=' + $stats.appid + '; StartType=' + (ConvertTo-Word -Text (Get-Scalar $service.Value 'StartType')) + $via)
    }

    # De dienst en de driver die AppLocker nodig heeft (sc query appidsvc en sc query appid) en de triggers van de dienst (sc qtriggerinfo appidsvc): wat de dienst start en of de driver draait.
    foreach ($item in @(@{ Label = 'appidsvc (dienst)'; Arguments = @('query', 'appidsvc') }, @{ Label = 'appid (driver)'; Arguments = @('query', 'appid') })) {
        $query = Get-Data -Name 'ScText' -Arguments @(, $item.Arguments)
        if (-not $query.Ok) { Add-Line ('DIENST ' + $item.Label + ': sc query niet te lezen (' + $query.Error + ')'); continue }
        $type = ''
        $state = ''
        $exitCode = ''
        $failure = ''
        foreach ($line in @($query.Value)) {
            $m = [regex]::Match([string] $line, '^\s*TYPE\s+:\s+\d+\s+(\S+)')
            if ($m.Success) { $type = $m.Groups[1].Value }
            $m = [regex]::Match([string] $line, '^\s*STATE\s+:\s+\d+\s+(\S+)')
            if ($m.Success) { $state = $m.Groups[1].Value }
            $m = [regex]::Match([string] $line, '^\s*WIN32_EXIT_CODE\s+:\s+(\d+)')
            if ($m.Success) { $exitCode = $m.Groups[1].Value }
            if (($failure -eq '') -and ([string] $line -match '^\[SC\]')) { $failure = [string] $line }
        }
        if (($type -eq '') -and ($state -eq '')) { Add-Line ('DIENST ' + $item.Label + ': sc query gaf geen status (' + $failure + ')') }
        else { Add-Line ('DIENST ' + $item.Label + ': TYPE ' + (ConvertTo-Field -Text $type -Max 30) + '; STATE ' + (ConvertTo-Field -Text $state -Max 30) + '; WIN32_EXIT_CODE ' + (ConvertTo-Field -Text $exitCode -Max 10)) }
    }
    $trigger = Get-Data -Name 'ScText' -Arguments @(, @('qtriggerinfo', 'appidsvc'))
    if (-not $trigger.Ok) { Add-Line ('TRIGGER appidsvc: sc qtriggerinfo niet te lezen (' + $trigger.Error + ')') }
    else {
        $parts = @()
        foreach ($line in @($trigger.Value)) {
            $t = ([string] $line).Trim()
            if (($t.Length -eq 0) -or ($t -match '^\[SC\] QueryServiceConfig2 SUCCESS') -or ($t -match '^SERVICE_NAME:')) { continue }
            $parts += $t
        }
        if ($parts.Count -eq 0) { Add-Line 'TRIGGER appidsvc: sc qtriggerinfo gaf geen regels' }
        else { Add-Line ('TRIGGER appidsvc (sc qtriggerinfo): ' + ($parts -join ' / ')) -Max 320 }
    }

    $collections = @()
    $source = ''
    $xml = Get-Data -Name 'PolicyXml'
    if ($xml.Ok) {
        $collections = @(ConvertFrom-PolicyXml -Xml ([string] $xml.Value))
        $source = 'Get-AppLockerPolicy -Effective -Xml'
        if (([string] $xml.Value).Trim().Length -eq 0) { $source = $source + ' (lege uitvoer)' }
    }
    else {
        $registry = Get-Data -Name 'PolicyRegistry'
        if ($registry.Ok) {
            $collections = @($registry.Value)
            $source = 'register SrpV2 (terugval: de cmdlet gaf een fout: ' + $xml.Error + ')'
        }
        else {
            Add-Line ('APPLOCKER effectief beleid niet te lezen (cmdlet: ' + $xml.Error + '; register: ' + $registry.Error + ')')
        }
    }
    if ($source -ne '') {
        $enforced = 0
        $audit = 0
        Add-Line ('APPLOCKER effectief beleid, bron: ' + $source + '; ' + $collections.Count + ' collecties')
        foreach ($c in @($collections | Sort-Object { [string] $_.Type })) {
            $mode = [string] $c.Mode
            if ($mode -eq 'Enabled') { $enforced = $enforced + 1 } elseif ($mode -eq 'AuditOnly') { $audit = $audit + 1 }
            $split = ''
            if ([int] $c.Allow -ge 0) { $split = ' (allow ' + $c.Allow + ', deny ' + $c.Deny + ')' }
            $services = ''
            if ([string] $c.Services -ne '') { $services = '; diensten ' + $c.Services }
            Add-Line ('COLL ' + (ConvertTo-Field -Text ([string] $c.Type) -Max 24) + ' | ' + (ConvertTo-Field -Text $mode -Max 24) + ' | ' + $c.Rules + ' regels' + $split + $services)
        }
        $stats.collections = $collections.Count
        $stats.enforced = $enforced
        $stats.audit = $audit
    }

    $expected = Get-Data -Name 'StateFile' -Arguments @($stateFile)
    $actual = Get-Data -Name 'Fingerprint' -Arguments @($moduleFile)
    if (-not $expected.Ok) {
        Add-Line ('VINGERAFDRUK state\applocker.sha256 niet gelezen (' + $expected.Error + '): of dit het bedoelde RISE-beleid is, is niet gemeten')
    }
    elseif (-not $actual.Ok) {
        Add-Line ('VINGERAFDRUK actuele vingerafdruk niet berekend (' + $actual.Error + '): of dit het bedoelde RISE-beleid is, is niet gemeten')
    }
    else {
        $fileHash = ([string] $expected.Value).Trim()
        $nowHash = ([string] $actual.Value).Trim()
        if (($fileHash.Length -eq 0) -or ($nowHash.Length -eq 0)) {
            Add-Line 'VINGERAFDRUK een van de twee vingerafdrukken is leeg: niet gemeten'
        }
        else {
            $same = ($fileHash -ieq $nowHash)
            $stats.fingerprint = $(if ($same) { 'equal' } else { 'differs' })
            $verdict = $(if ($same) { 'GELIJK: het beleid is het beleid dat apply-profile zette' } else { 'VERSCHILT: het beleid is NIET het beleid dat apply-profile zette' })
            $shortFile = $fileHash
            if ($shortFile.Length -gt 16) { $shortFile = $shortFile.Substring(0, 16) }
            $shortNow = $nowHash
            if ($shortNow.Length -gt 16) { $shortNow = $shortNow.Substring(0, 16) }
            Add-Line ('VINGERAFDRUK state\applocker.sha256 ' + $shortFile + '...; actueel (Get-RiseAppLockerState) ' + $shortNow + '...; ' + $verdict) -Max 220
        }
    }

    $ci = Get-Data -Name 'CiTool'
    if (-not $ci.Ok) {
        Add-Line ('CITOOL --list-policies -json niet te lezen (' + $ci.Error + ')')
    }
    else {
        $policies = @($ci.Value)
        $stats.citool = $policies.Count
        $systemCount = 0
        foreach ($p in $policies) { if ((Get-Scalar $p 'System') -eq 'True') { $systemCount = $systemCount + 1 } }
        Add-Line ('CITOOL ' + $policies.Count + ' beleid(en), waarvan ' + $systemCount + ' van het systeem')
        foreach ($p in @($policies | Where-Object { (Get-Scalar $_ 'System') -ne 'True' })) {
            $options = @(Get-List $p 'Options' | ForEach-Object { ConvertTo-Field -Text ([string] $_) -Max 50 })
            $optionText = '-'
            if ($options.Count -gt 0) { $optionText = $options -join '; ' }
            Add-Line ('CITOOL ' + (ConvertTo-Field -Text (Get-Scalar $p 'Name') -Max 50) + ' | IsEnforced=' + (ConvertTo-Word -Text (Get-Scalar $p 'Enforced')) + ' | IsAuthorized=' + (ConvertTo-Word -Text (Get-Scalar $p 'Authorized')) + ' | PolicyOptions: ' + $optionText) -Max 260
        }
        foreach ($p in @($policies | Where-Object { (Get-Scalar $_ 'System') -eq 'True' })) {
            $optionCount = @(Get-List $p 'Options').Count
            Add-Line ('CITOOL (systeem) ' + (ConvertTo-Field -Text (Get-Scalar $p 'Name') -Max 40) + ' | IsEnforced=' + (ConvertTo-Word -Text (Get-Scalar $p 'Enforced')) + ' | IsAuthorized=' + (ConvertTo-Word -Text (Get-Scalar $p 'Authorized')) + ' | ' + $optionCount + ' opties') -Max 130
        }
    }
    return $stats
}

# De tellingen van een logboek als een regel GETAL: het aantal gelezen gebeurtenissen en per ID het aantal totaal/vanaf het venster (alleen de ID's in OnlyIds als die er zijn). Geeft Ok, Read, Window (het aantal
# gebeurtenissen in het venster van de getoonde ID's), Capped en Value (het antwoord van de bron).
function Add-CountLine {
    param([string] $Name, [string] $Short, $Since, [object[]] $OnlyIds = @())
    $result = @{ Ok = $false; Read = 0; Window = 0; Capped = $false; Value = $null }
    $counts = Get-Data -Name 'EventCounts' -Arguments @($Name, $script:MaxEvents, $Since)
    if (-not $counts.Ok) {
        Add-Line ('GETAL ' + $Short + ': logboek niet gelezen (' + $counts.Error + ')')
        return $result
    }
    $result.Ok = $true
    $result.Value = $counts.Value
    $read = [int] $counts.Value.Read
    $result.Read = $read
    $capText = ''
    if ($read -ge $script:MaxEvents) { $capText = ' (de grens van ' + $script:MaxEvents + ' is bereikt: de oudere gebeurtenissen zijn niet geteld)'; $result.Capped = $true }
    $keys = @($counts.Value.Total.Keys | Sort-Object { [int] $_ })
    if ($OnlyIds.Count -gt 0) { $keys = @($keys | Where-Object { $OnlyIds -contains [int] $_ }) }
    $parts = @()
    $shown = 0
    foreach ($key in $keys) {
        $windowCount = 0
        if ($counts.Value.Window.ContainsKey($key)) { $windowCount = [int] $counts.Value.Window[$key] }
        $result.Window = $result.Window + $windowCount
        $shown = $shown + 1
        if ($shown -le 14) { $parts += ($key + '=' + $counts.Value.Total[$key] + '/' + $windowCount) }
    }
    $more = ''
    if ($keys.Count -gt 14) { $more = '; en ' + ($keys.Count - 14) + ' andere ID''s' }
    $onlyText = ''
    if ($OnlyIds.Count -gt 0) { $onlyText = ' met de gevraagde ID''s' }
    if ($keys.Count -eq 0) { Add-Line ('GETAL ' + $Short + ': ' + $read + ' gebeurtenissen gelezen' + $capText + '; geen enkele gebeurtenis' + $onlyText) }
    else { Add-Line ('GETAL ' + $Short + ': ' + $read + ' gebeurtenissen gelezen' + $capText + '; per ID totaal/venster: ' + ($parts -join ' ') + $more) -Max 260 }
    return $result
}

# De top van de sleutels van gebeurtenissen (paden of namen, al gemaskeerd en ingekort): een regel met het totaal en daarna de grootste groepen eerst.
function Add-TopLines {
    param([string] $Prefix, [string] $Id, [object[]] $Keys, [string] $LimitText = '')
    if ($Keys.Count -eq 0) {
        Add-Line ($Prefix + ' ' + $Id + ': geen gebeurtenissen in het venster')
        return
    }
    $groups = @($Keys | Group-Object | Sort-Object -Property @{ Expression = 'Count'; Descending = $true }, @{ Expression = 'Name'; Descending = $false })
    Add-Line ($Prefix + ' ' + $Id + ': ' + $Keys.Count + ' gebeurtenissen in het venster' + $LimitText + ', ' + $groups.Count + ' verschillende; hieronder de top ' + $script:TopPaths)
    $count = 0
    foreach ($g in $groups) {
        if ($count -ge $script:TopPaths) { break }
        $count = $count + 1
        Add-Line ('PAD ' + $Id + ' ' + $g.Count + 'x ' + $g.Name) -Max 120
    }
}

function ConvertTo-Number {
    param([AllowNull()][string] $Text)
    $n = -1
    if ([regex]::IsMatch([string] $Text, '^[0-9]{1,12}$')) { $n = [int64] $Text }
    return $n
}

function Get-VenstertText {
    $since = ConvertFrom-StampText -Text $sinceText
    if ($null -ne $since) { return ('venster vanaf ' + (Format-Time $since) + ' (een minuut voor het begin van de aanvalstest, op de klok van de VM)') }
    return 'geen venster: alle gelezen gebeurtenissen'
}

# Wie deed iets volgens de SID in UserId van een AppLocker-gebeurtenis: SYSTEM, student of overig. De tijdelijke gebruiker van de aanvalstest (de student) wordt na de test verwijderd: een lokale SID met
# een RID van 1000 of hoger die bij geen bestaand account hoort, is dus de student (afgeleid, niet gemeten). Alles wat bestaat of niet lokaal is, is overig.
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

# Deel events-rules: per AppLocker-logboek (EXE and DLL, MSI and Script) en per gebeurtenis-ID 8000 tot en met 8007 het aantal vanaf het venster, verdeeld naar SYSTEM, student, overig en zonder veld volgens
# TargetUser in UserData (de naam van het veld is niet gemeten: de regel VELD telt per veldnaam), met tussen haakjes de verdeling volgens de SID in de kop (de aanroeper); nooit een naam. Per ID van 8002
# tot en met 8007 de namen van de regels (RuleName) die de gebeurtenissen noemden. 8002 en 8005 (toegestaan) bewijzen dat AppLocker de processen beoordeelt.
function Invoke-RulesPart {
    $stats = @{ logs = 0; read = 0; window = 0; capped = $false }
    $since = ConvertFrom-StampText -Text $sinceText
    Add-Line ('TIJD nu ' + (Format-Time (Get-Now)) + '; ' + (Get-VenstertText))
    $existing = @()
    $prefix = ''
    $local = Get-Data -Name 'LocalSids'
    $viaText = ''
    $localError = ''
    if (-not $local.Ok) {
        $localError = [string] $local.Error
        $local = Get-Data -Name 'LocalSidsCim'
        $viaText = ' (via CIM; Get-LocalUser: ' + $localError + ')'
    }
    if ($local.Ok) {
        $existing = @($local.Value | ForEach-Object { [string] $_ })
        foreach ($sid in $existing) {
            $m = [regex]::Match($sid, '^(S-1-5-21-[0-9]+-[0-9]+-[0-9]+)-[0-9]+$')
            if ($m.Success) { $prefix = $m.Groups[1].Value; break }
        }
        Add-Line ('ACCOUNTS ' + $existing.Count + ' lokale accounts bestaan nu' + $viaText + '; student = een lokaal account met RID 1000 of hoger dat niet meer bestaat (de tijdelijke gebruiker van de aanvalstest)') -Max 230
    }
    else {
        Add-Line ('ACCOUNTS bestaande accounts niet gelezen (Get-LocalUser: ' + $localError + '; CIM: ' + $local.Error + '); student is dan elk lokaal account met RID 1000 of hoger') -Max 230
    }
    $logs = @(
        @{ Name = 'Microsoft-Windows-AppLocker/EXE and DLL'; Short = 'EXE and DLL' },
        @{ Name = 'Microsoft-Windows-AppLocker/MSI and Script'; Short = 'MSI and Script' })
    foreach ($log in $logs) {
        $users = Get-Data -Name 'EventUsers' -Arguments @($log.Name, @(8000, 8001, 8002, 8003, 8004, 8005, 8006, 8007), $since, $script:MaxEvents)
        if (-not $users.Ok) {
            Add-Line ('GEBRUIKER ' + $log.Short + ': logboek niet gelezen (' + $users.Error + ')')
            continue
        }
        $stats.logs = $stats.logs + 1
        $stats.read = $stats.read + [int] $users.Value.Read
        if ([int] $users.Value.Read -ge $script:MaxEvents) { $stats.capped = $true }
        $table = @{}
        $headTable = @{}
        foreach ($key in @($users.Value.Counts.Keys)) {
            $pieces = ([string] $key).Split('|')
            $id = $pieces[0]
            $n = [int] $users.Value.Counts[$key]
            $targetClass = 'zonder'
            if ($pieces[1].Length -gt 0) { $targetClass = Get-UserClass -Sid $pieces[1] -Existing $existing -Prefix $prefix }
            $headClass = Get-UserClass -Sid $pieces[2] -Existing $existing -Prefix $prefix
            if (-not $table.ContainsKey($id)) { $table[$id] = @{ SYSTEM = 0; student = 0; overig = 0; zonder = 0 } }
            if (-not $headTable.ContainsKey($id)) { $headTable[$id] = @{ SYSTEM = 0; student = 0; overig = 0 } }
            $table[$id][$targetClass] = $table[$id][$targetClass] + $n
            $headTable[$id][$headClass] = $headTable[$id][$headClass] + $n
            $stats.window = $stats.window + $n
        }
        $ids = @($table.Keys | Sort-Object { [int] $_ })
        if ($ids.Count -eq 0) {
            Add-Line ('GEBRUIKER ' + $log.Short + ': geen gebeurtenissen 8000 tot en met 8007 in het venster')
            continue
        }
        $parts = @()
        foreach ($id in $ids) { $parts += ($id + ' ' + $table[$id].SYSTEM + '/' + $table[$id].student + '/' + $table[$id].overig + '/' + $table[$id].zonder + ' (kop ' + $headTable[$id].SYSTEM + '/' + $headTable[$id].student + '/' + $headTable[$id].overig + ')') }
        Add-Line ('GEBRUIKER ' + $log.Short + ' (SYSTEM/student/overig/zonder veld volgens TargetUser in UserData; tussen haakjes volgens de SID in de kop; vanaf het venster): ' + ($parts -join '; ')) -Max 320
        $fieldParts = @()
        foreach ($fieldName in @($users.Value.Fields.Keys | Sort-Object)) { $fieldParts += ($fieldName + '=' + $users.Value.Fields[$fieldName]) }
        Add-Line ('VELD ' + $log.Short + ': het gebruikersveld in UserData per gebeurtenis (de naam is niet gemeten): ' + ($fieldParts -join ' ')) -Max 200
        foreach ($id in $ids) {
            if ([int] $id -lt 8002) { continue }
            $names = Get-Data -Name 'RuleNames' -Arguments @($log.Name, [int] $id, $since, 400)
            if (-not $names.Ok) {
                Add-Line ('REGEL ' + $log.Short + ' ' + $id + ': RuleName niet gelezen (' + $names.Error + ')')
                continue
            }
            $labels = @()
            foreach ($name in @($names.Value)) {
                $text = Get-Excerpt -Text ([string] $name) -Max 55
                if ($text.Length -eq 0) { $text = '(geen naam)' }
                $labels += $text
            }
            if ($labels.Count -eq 0) { Add-Line ('REGEL ' + $log.Short + ' ' + $id + ': geen RuleName gevonden'); continue }
            $groups = @($labels | Group-Object | Sort-Object -Property @{ Expression = 'Count'; Descending = $true }, @{ Expression = 'Name'; Descending = $false })
            $top = @()
            $shown = 0
            foreach ($g in $groups) {
                if ($shown -ge 3) { break }
                $shown = $shown + 1
                $top += (([string] $g.Count) + 'x ' + $g.Name)
            }
            Add-Line ('REGEL ' + $log.Short + ' ' + $id + ' (' + $labels.Count + ' gebeurtenissen, ' + $groups.Count + ' regels): ' + ($top -join ' | ')) -Max 200
        }
    }
    return $stats
}

# Deel wdac: het logboek Code Integrity (grootte, instelling, aantal en oudste record: een volgelopen circulair logboek heeft geen gebeurtenissen meer van het begin), de tijd van gebeurtenissen 3099
# naast de start van Windows en van WaAppAgent.exe, de status die Win32_DeviceGuard zegt voor App Control (UsermodeCodeIntegrityPolicyEnforcementStatus: 0 uit, 1 audit, 2 gehandhaafd) en wat
# 3076 en 3077 vanaf het venster noemden.
function Invoke-WdacPart {
    $stats = @{ logsize = -1; maxsize = -1; records = -1; oldest = -1; usermode = -1; events3099 = -1; read = 0; window = 0; capped = $false }
    $ciLog = 'Microsoft-Windows-CodeIntegrity/Operational'
    $since = ConvertFrom-StampText -Text $sinceText
    Add-Line ('TIJD nu ' + (Format-Time (Get-Now)) + '; ' + (Get-VenstertText))

    $bootText = 'niet gelezen'
    $boot = Get-Data -Name 'BootTime'
    if ($boot.Ok -and ($boot.Value -is [datetime])) { $bootText = Format-Time $boot.Value } elseif (-not $boot.Ok) { $bootText = 'niet gelezen (' + $boot.Error + ')' }
    $agentStart = $null
    $agentTexts = @()
    $procs = Get-Data -Name 'Processes' -Arguments @(, @('WaAppAgent', 'WindowsAzureGuestAgent'))
    if (-not $procs.Ok) { $agentTexts += ('processen niet gelezen (' + $procs.Error + ')') }
    else {
        foreach ($p in @($procs.Value)) {
            $start = $null
            if ($p -is [hashtable]) { $start = $p['Start'] }
            if ($start -is [datetime]) {
                $agentTexts += ((Get-Scalar $p 'Name') + '.exe gestart ' + (Format-Time $start))
                if ((Get-Scalar $p 'Name') -eq 'WaAppAgent') { $agentStart = $start }
            }
        }
        if ($agentTexts.Count -eq 0) { $agentTexts += 'WaAppAgent.exe en WindowsAzureGuestAgent.exe draaien niet' }
    }
    Add-Line ('OPSTART Windows gestart ' + $bootText + '; ' + ($agentTexts -join '; ')) -Max 220

    $info = Get-Data -Name 'WevtInfo' -Arguments @('gli', $ciLog)
    if (-not $info.Ok) { Add-Line ('CILOG wevtutil gli niet te lezen (' + $info.Error + ')') }
    else {
        $v = $info.Value
        $stats.logsize = ConvertTo-Number (Get-Scalar $v 'fileSize')
        $stats.records = ConvertTo-Number (Get-Scalar $v 'numberOfLogRecords')
        $stats.oldest = ConvertTo-Number (Get-Scalar $v 'oldestRecordNumber')
        Add-Line ('CILOG wevtutil gli: fileSize=' + (ConvertTo-Field (Get-Scalar $v 'fileSize') -Max 14) + '; numberOfLogRecords=' + (ConvertTo-Field (Get-Scalar $v 'numberOfLogRecords') -Max 12) + '; oldestRecordNumber=' + (ConvertTo-Field (Get-Scalar $v 'oldestRecordNumber') -Max 12) + '; creationTime=' + (ConvertTo-Field (Get-Scalar $v 'creationTime') -Max 30) + '; lastWriteTime=' + (ConvertTo-Field (Get-Scalar $v 'lastWriteTime') -Max 30)) -Max 220
    }
    $config = Get-Data -Name 'WevtInfo' -Arguments @('gl', $ciLog)
    if (-not $config.Ok) { Add-Line ('CILOG wevtutil gl niet te lezen (' + $config.Error + ')') }
    else {
        $stats.maxsize = ConvertTo-Number (Get-Scalar $config.Value 'maxSize')
        Add-Line ('CILOG wevtutil gl: maxSize=' + (ConvertTo-Field (Get-Scalar $config.Value 'maxSize') -Max 14) + '; retention=' + (ConvertTo-Field (Get-Scalar $config.Value 'retention') -Max 8) + '; enabled=' + (ConvertTo-Field (Get-Scalar $config.Value 'enabled') -Max 8))
    }

    $guard = Get-Data -Name 'DeviceGuard'
    if (-not $guard.Ok) { Add-Line ('DEVICEGUARD Win32_DeviceGuard niet te lezen (' + $guard.Error + ')') }
    else {
        $names = @{ '0' = 'uit'; '1' = 'audit'; '2' = 'gehandhaafd' }
        $user = (Get-Scalar $guard.Value 'Usermode')
        $kernel = (Get-Scalar $guard.Value 'Kernel')
        $userName = 'onbekende waarde'
        if ($names.ContainsKey($user)) { $userName = $names[$user] }
        $kernelName = 'onbekende waarde'
        if ($names.ContainsKey($kernel)) { $kernelName = $names[$kernel] }
        $stats.usermode = ConvertTo-Number $user
        Add-Line ('DEVICEGUARD UsermodeCodeIntegrityPolicyEnforcementStatus=' + (ConvertTo-Field $user -Max 10) + ' (' + $userName + '); CodeIntegrityPolicyEnforcementStatus=' + (ConvertTo-Field $kernel -Max 10) + ' (' + $kernelName + ')') -Max 220
    }

    $counted = Add-CountLine -Name $ciLog -Short 'CodeIntegrity/Operational' -Since $since
    if ($counted.Ok) {
        $stats.read = $counted.Read
        $stats.window = $counted.Window
        $stats.capped = $counted.Capped
        $stats.events3099 = 0
        if ($counted.Value.Total.ContainsKey('3099')) { $stats.events3099 = [int] $counted.Value.Total['3099'] }
    }

    $policies = Get-Data -Name 'CiPolicyEvents' -Arguments @($ciLog, 12)
    if (-not $policies.Ok) { Add-Line ('CI3099 gebeurtenissen 3099 niet te lezen (' + $policies.Error + ')') }
    else {
        $list = @($policies.Value)
        Add-Line ('CI3099 de nieuwste ' + $list.Count + ' gebeurtenissen 3099 (een beleid is geladen): tijd (UTC), naam van het beleid, status, opties en het verschil met de start van WaAppAgent.exe')
        foreach ($e in $list) {
            $time = $null
            try { $time = [datetime] ([string] (Get-Scalar $e 'Time')) } catch { $time = $null }
            $diff = 'verschil onbekend'
            if (($null -ne $time) -and ($null -ne $agentStart)) {
                $seconds = [int] ($time - $agentStart).TotalSeconds
                if ($seconds -le 0) { $diff = ([string] (-1 * $seconds)) + ' s voor de start van WaAppAgent.exe' } else { $diff = ([string] $seconds) + ' s na de start van WaAppAgent.exe' }
            }
            Add-Line ('CI3099 ' + (Format-Time $time) + ' | ' + (ConvertTo-Field (Get-Scalar $e 'Name') -Max 40) + ' | status ' + (ConvertTo-Field (Get-Scalar $e 'Status') -Max 12) + ' | opties ' + (ConvertTo-Field (Get-Scalar $e 'Options') -Max 14) + ' | ' + $diff) -Max 200
        }
    }

    $files = Get-Data -Name 'CiFiles' -Arguments @($ciLog, $since, $script:MaxMessages)
    if (-not $files.Ok) { Add-Line ('PADEN 3076 en 3077 niet te lezen (' + $files.Error + ')') }
    else {
        foreach ($id in @('3076', '3077')) {
            $keys = @()
            foreach ($f in @($files.Value)) {
                if ((Get-Scalar $f 'Id') -ne $id) { continue }
                $name = Get-Excerpt -Text (Get-Scalar $f 'File') -Max 400
                $name = [regex]::Replace($name, '(?i)^\\device\\harddiskvolume[0-9]+', '')
                if ($name.Length -gt 75) { $name = '...' + $name.Substring($name.Length - 72) }
                if ($name.Length -eq 0) { $name = '(geen bestand)' }
                $keys += $name
            }
            Add-TopLines -Prefix 'PADEN' -Id $id -Keys $keys
        }
    }
    return $stats
}

# De naam van een actie van een ASR-regel (Microsoft Learn, Enable attack surface reduction rules): 0 uit, 1 Block, 2 Audit, 5 niet geconfigureerd, 6 Warn.
function Get-AsrActionName {
    param([string] $Value)
    $names = @{ '0' = 'Disabled'; '1' = 'Block'; '2' = 'Audit'; '5' = 'NotConfigured'; '6' = 'Warn' }
    if ($names.ContainsKey($Value)) { return $names[$Value] }
    return ('actie ' + (ConvertTo-Field $Value -Max 8))
}

# De sleutel van een gebeurtenis 1121 of 1122 van Defender: de eerste acht tekens van het ID van de regel en het pad (uit de tekst van de melding, Engels).
function Get-DefenderKey {
    param($Event)
    $message = [regex]::Replace([string] (Get-Scalar $Event 'Message'), '\s+', ' ')
    $rule = ''
    $m = [regex]::Match($message, '\bID: ([0-9A-Fa-f]{8})-')
    if ($m.Success) { $rule = $m.Groups[1].Value }
    $path = ''
    $m = [regex]::Match($message, '\bPath: (.+?) Process Name:')
    if ($m.Success) { $path = $m.Groups[1].Value } elseif ($message.Trim().Length -gt 0) { $path = $message } else { $path = '(geen pad in de melding)' }
    $path = Get-Excerpt -Text $path -Max 400
    if ($path.Length -gt 70) { $path = '...' + $path.Substring($path.Length - 67) }
    if ($rule -ne '') { return ('regel ' + $rule + ' ' + $path) }
    return $path
}

# Deel defender: de instellingen die voor de vraag tellen (real-time bescherming en ASR-regels, alleen de eerste acht tekens van het ID per regel) en de gebeurtenissen 1121 (blokkade) en 1122 (audit)
# van Defender vanaf het venster.
function Invoke-DefenderPart {
    $stats = @{ realtime = 'unknown'; asr = -1; read = 0; window = 0; capped = $false }
    $log = 'Microsoft-Windows-Windows Defender/Operational'
    $since = ConvertFrom-StampText -Text $sinceText
    Add-Line ('TIJD nu ' + (Format-Time (Get-Now)) + '; ' + (Get-VenstertText))
    $mp = Get-Data -Name 'MpPreference'
    if (-not $mp.Ok) { Add-Line ('MPPREF Get-MpPreference niet te lezen (' + $mp.Error + ')') }
    else {
        $ids = @(Get-List $mp.Value 'AsrIds')
        $actions = @(Get-List $mp.Value 'AsrActions')
        $stats.realtime = ConvertTo-Word -Text (Get-Scalar $mp.Value 'Realtime')
        $stats.asr = $ids.Count
        $note = ''
        if ($ids.Count -ne $actions.Count) { $note = ' (let op: ' + $actions.Count + ' acties)' }
        Add-Line ('MPPREF DisableRealtimeMonitoring=' + $stats.realtime + '; AttackSurfaceReductionRules_Ids: ' + $ids.Count + ' regels' + $note + '; hieronder de eerste acht tekens van het ID en de actie')
        $items = @()
        for ($i = 0; $i -lt $ids.Count; $i++) {
            $short = [string] $ids[$i]
            if ($short.Length -gt 8) { $short = $short.Substring(0, 8) }
            $action = '?'
            if ($i -lt $actions.Count) { $action = Get-AsrActionName -Value ([string] $actions[$i]) }
            $items += ((ConvertTo-Field $short -Max 8) + '=' + $action)
        }
        for ($i = 0; $i -lt $items.Count; $i = $i + 4) {
            $last = $i + 3
            if ($last -ge $items.Count) { $last = $items.Count - 1 }
            Add-Line ('ASR ' + ($items[$i..$last] -join ' '))
        }
    }
    $counted = Add-CountLine -Name $log -Short 'Windows Defender/Operational' -Since $since -OnlyIds @(1121, 1122)
    if ($counted.Ok) {
        $stats.read = $counted.Read
        $stats.window = $counted.Window
        $stats.capped = $counted.Capped
        $messages = Get-Data -Name 'EventMessages' -Arguments @($log, @(1121, 1122), $since, $script:MaxMessages)
        if (-not $messages.Ok) { Add-Line ('PADEN 1121 en 1122: meldingen niet gelezen (' + $messages.Error + ')') }
        else {
            foreach ($id in @(1121, 1122)) {
                $keys = @()
                foreach ($row in @($messages.Value)) {
                    if ([int] (Get-Scalar $row 'Id') -eq $id) { $keys += (Get-DefenderKey -Event $row) }
                }
                Add-TopLines -Prefix 'PADEN' -Id ([string] $id) -Keys $keys
            }
        }
    }
    return $stats
}

# Deel acceptance-log: het logboek van de aanvalstest (C:\RISE\logs\acceptance.log) als een regel in een kopie (elke regel schoon: tabs worden spaties, tekens buiten ASCII een vraagteken; de regels staan achter
# elkaar met ~NL~ ertussen, zodat de pipeline ze weer als aparte regels leest; hoogstens $RiseLayersLogMax tekens) met de lengte en de SHA-256 van die kopie. De pipeline leest de kopie daarna in stukken
# van 3000 tekens (Read-AcceptanceChunk.ps1) en controleert de lengte en de controlesom, zoals bij het resultaat van de aanvalstest zelf. De kopie is een bestand van de pipeline op de wegwerp test-VM;
# het logboek zelf verandert niet. Het logboek is van de laatste run alleen: de pipeline haalt het op voordat een volgende ronde het vervangt.
function Invoke-LogPart {
    $stats = @{ state = 'failed'; length = 0; sha256 = ''; lines = 0; clipped = $false }
    $text = Get-Data -Name 'LogText' -Arguments @($acceptanceLog)
    if (-not $text.Ok) {
        if ([string] $text.Error -like '*bestaat niet*') { $stats.state = 'missing' }
        Add-Line ('LOGBESTAND acceptance.log niet gelezen (' + $text.Error + ')')
        return $stats
    }
    $raw = [string] $text.Value
    $kept = @()
    foreach ($line in [regex]::Split($raw, '\r?\n')) {
        $clean = [regex]::Replace($line, '\t+', ' ')
        $clean = [regex]::Replace($clean, '[^\x20-\x7E]', '?').Trim()
        if ($clean.Length -gt 0) { $kept += $clean }
    }
    $lineCount = $kept.Count
    $one = ($kept -join '~NL~')
    if ($one.Length -gt $logMax) {
        $one = $one.Substring(0, $logMax)
        $stats.clipped = $true
    }
    $written = Get-Data -Name 'WriteCopy' -Arguments @($logCopy, $one)
    if (-not $written.Ok) {
        Add-Line ('LOGBESTAND de kopie schrijven mislukte (' + $written.Error + ')')
        return $stats
    }
    $sha = 'e3b0c44298fc1c14' + '9afbf4c8996fb924' + '27ae41e4649b934c' + 'a495991b7852b855'
    if ($one.Length -gt 0) {
        $hash = Get-Data -Name 'Sha256' -Arguments @($logCopy)
        if (-not $hash.Ok) {
            Add-Line ('LOGBESTAND de controlesom berekenen mislukte (' + $hash.Error + ')')
            return $stats
        }
        $sha = ([string] $hash.Value).Trim().ToLower()
    }
    $stats.state = 'ok'
    $stats.length = $one.Length
    $stats.sha256 = $sha
    $stats.lines = $lineCount
    $clipText = ''
    if ($stats.clipped) { $clipText = ' (afgekapt op ' + $logMax + ' tekens: het einde van het logboek is niet opgehaald)' }
    Add-Line ('LOGBESTAND acceptance.log: ' + $lineCount + ' regels, ' + $one.Length + ' tekens in de kopie' + $clipText)
    return $stats
}

# Deel events-exe en events-script: de AppLocker-logboeken. Per logboek het aantal per gebeurtenis-ID (totaal en vanaf het venster) en de top paden van de gebeurtenissen die audit (zou blokkeren)
# of blokkeren melden.
function Invoke-EventsPart {
    param([string] $Which)
    $stats = @{ logs = 0; read = 0; window = 0; capped = $false }
    $since = ConvertFrom-StampText -Text $sinceText
    $windowText = 'geen venster: alle gelezen gebeurtenissen'
    if ($null -ne $since) { $windowText = 'venster vanaf ' + (Format-Time $since) + ' (een minuut voor het begin van de aanvalstest, op de klok van de VM)' }
    Add-Line ('TIJD nu ' + (Format-Time (Get-Now)) + '; ' + $windowText)
    $logs = @()
    if ($Which -eq 'events-exe') {
        $logs += @{ Name = 'Microsoft-Windows-AppLocker/EXE and DLL'; Short = 'EXE and DLL'; Ids = @(8003, 8004) }
    }
    else {
        $logs += @{ Name = 'Microsoft-Windows-AppLocker/MSI and Script'; Short = 'MSI and Script'; Ids = @(8006, 8007) }
        $logs += @{ Name = 'Microsoft-Windows-AppLocker/Packaged app-Execution'; Short = 'Packaged app-Execution'; Ids = @() }
    }
    foreach ($log in $logs) {
        $counted = Add-CountLine -Name $log.Name -Short $log.Short -Since $since
        if (-not $counted.Ok) { continue }
        $stats.logs = $stats.logs + 1
        $stats.read = $stats.read + $counted.Read
        $stats.window = $stats.window + $counted.Window
        if ($counted.Capped) { $stats.capped = $true }
        if (@($log.Ids).Count -eq 0) { continue }

        $messages = Get-Data -Name 'EventMessages' -Arguments @($log.Name, @($log.Ids), $since, $script:MaxMessages)
        if (-not $messages.Ok) {
            Add-Line ('PADEN ' + $log.Short + ': meldingen niet gelezen (' + $messages.Error + ')')
            continue
        }
        $rows = @($messages.Value)
        foreach ($id in @($log.Ids)) {
            $paths = @()
            foreach ($row in $rows) {
                if ([int] (Get-Scalar $row 'Id') -eq [int] $id) { $paths += (Get-EventPath -Event $row) }
            }
            $limitText = ''
            if ($paths.Count -ge $script:MaxMessages) { $limitText = ' (de grens van ' + $script:MaxMessages + ' meldingen is bereikt)' }
            if ($paths.Count -eq 0) {
                Add-Line ('PADEN ' + $id + ': geen gebeurtenissen in het venster')
                continue
            }
            $groups = @($paths | Group-Object | Sort-Object -Property @{ Expression = 'Count'; Descending = $true }, @{ Expression = 'Name'; Descending = $false })
            Add-Line ('PADEN ' + $id + ': ' + $paths.Count + ' gebeurtenissen in het venster' + $limitText + ', ' + $groups.Count + ' verschillende paden; hieronder de top ' + $script:TopPaths)
            $count = 0
            foreach ($g in $groups) {
                if ($count -ge $script:TopPaths) { break }
                $count = $count + 1
                Add-Line ('PAD ' + $id + ' ' + $g.Count + 'x ' + $g.Name) -Max 120
            }
        }
    }
    return $stats
}

# --- De uitvoer ---

Add-Line ('LAGEN begin ' + $part)
$stats = @{}
$known = @('acceptance', 'acceptance-log', 'state', 'events-exe', 'events-script', 'events-rules', 'wdac', 'defender')
if ($part -eq 'acceptance') { $stats = Invoke-AcceptancePart }
elseif ($part -eq 'acceptance-log') { $stats = Invoke-LogPart }
elseif ($part -eq 'state') { $stats = Invoke-StatePart }
elseif (($part -eq 'events-exe') -or ($part -eq 'events-script')) { $stats = Invoke-EventsPart -Which $part }
elseif ($part -eq 'events-rules') { $stats = Invoke-RulesPart }
elseif ($part -eq 'wdac') { $stats = Invoke-WdacPart }
elseif ($part -eq 'defender') { $stats = Invoke-DefenderPart }
else { Add-Line ('LAGEN onbekend deel: ' + $part) }

foreach ($line in $script:Lines) { Write-Output $line }
if ($script:Skipped -gt 0) { Write-Output ('LAGEN uitvoer begrensd: nog ' + $script:Skipped + ' regels niet getoond') }
$partWord = 'unknown'
if ($known -contains $part) { $partWord = $part }
$json = '{"ok":true,"part":"' + $partWord + '"'
$capWord = 'false'
if (($stats.Count -gt 0) -and $stats.ContainsKey('capped') -and $stats.capped) { $capWord = 'true' }
if ($part -eq 'acceptance') { $json = $json + ',"plan":' + $stats.plan + ',"log":' + $stats.log + ',"attempts":' + $stats.attempts }
elseif ($part -eq 'acceptance-log') { $json = $json + ',"state":"' + $stats.state + '","length":' + $stats.length + ',"sha256":"' + $stats.sha256 + '","lines":' + $stats.lines + ',"clipped":' + $(if ($stats.clipped) { 'true' } else { 'false' }) }
elseif ($part -eq 'state') { $json = $json + ',"appid":"' + $stats.appid + '","collections":' + $stats.collections + ',"enforced":' + $stats.enforced + ',"audit":' + $stats.audit + ',"fingerprint":"' + $stats.fingerprint + '","citool":' + $stats.citool }
elseif (($part -eq 'events-exe') -or ($part -eq 'events-script') -or ($part -eq 'events-rules')) {
    $json = $json + ',"logs":' + $stats.logs + ',"read":' + $stats.read + ',"window":' + $stats.window + ',"capped":' + $capWord
}
elseif ($part -eq 'wdac') {
    $json = $json + ',"logsize":' + $stats.logsize + ',"maxsize":' + $stats.maxsize + ',"records":' + $stats.records + ',"oldest":' + $stats.oldest + ',"usermode":' + $stats.usermode + ',"events3099":' + $stats.events3099 + ',"read":' + $stats.read + ',"window":' + $stats.window + ',"capped":' + $capWord
}
elseif ($part -eq 'defender') {
    $json = $json + ',"realtime":"' + $stats.realtime + '","asr":' + $stats.asr + ',"read":' + $stats.read + ',"window":' + $stats.window + ',"capped":' + $capWord
}
$skippedWord = 'false'
if ($script:Skipped -gt 0) { $skippedWord = 'true' }
$json = $json + ',"limited":' + $skippedWord + '}'
Write-Output ('RISE-LAYERS ' + $json)
exit 0
