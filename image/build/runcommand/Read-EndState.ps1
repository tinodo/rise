# Read-EndState.ps1 - leest de EINDSTAND van de firewall op de test-VM (Run Command, SYSTEM, Windows PowerShell 5.1, alleen ASCII, alleen lezen). De pipeline
# (image/build/EndState.Lib.ps1) draait het als laatste stap van een test-VM, na de aanvalstest, en toont het in de sectie 'Geblokkeerd in de eindstand' van de
# samenvatting. De test-VM wordt daarna verwijderd; dit script verandert niets op de VM. Het toont wat de dichte firewall aan het EINDE blokkeert, en of de Azure VM-agent
# dan gezond is. Bronnen:
#   - de firewallprofielen (ActiveStore) en het aantal regels rise-*;
#   - de instelling van de controle op mislukte verbindingen (auditpol, subcategorie 'Filtering Platform Connection' op GUID): het veiligheidsnet zet haar aan en laat
#     haar aan staan tot de VM wordt verwijderd (Disarm-SafetyNet.ps1 met de schakelaar KeepAudit). Staat ze uit, dan zijn er geen gebeurtenissen 5157 en is de
#     blokkade NIET gemeten (de uitvoer zegt dat);
#   - Security 5157 (Windows Filtering Platform heeft een verbinding geblokkeerd) vanaf $RiseEndStateSince, gegroepeerd op richting, programma, adres, poort, protocol en
#     filter (de grootste groepen, met het aantal voor en vanaf $RiseEndStateSplit: het moment waarop de aanvalstest begon; de aanvalstest laat bewust verbindingen
#     blokkeren);
#   - het besluit of de VM-agent gezond is, met DEZELFDE regels en grenzen als het veiligheidsnet (runcommand\SafetyNet.ps1, Get-AgentVerdict): WaAppAgent.log van de laatste
#     3 minuten heeft geen regel met 'forbidden by its access permissions' en geen regel met 'Unable to retrieve the Fabric goal state', de agent logt nog en de laatste
#     heartbeat is niet ouder dan 5 minuten; elke twijfel, ook een log dat niet te lezen is, telt als ongezond. Alleen lezen: dit script herstelt niets.
# De pipeline geeft het script voorvoegsels: $RiseEndStateSince en $RiseEndStateSplit (tijden in UTC als yyyy-MM-ddTHH:mm:ssZ; Split mag leeg zijn). Run Command geeft
# hoogstens 4096 tekens terug: de uitvoer is daarom compact (hoogstens ~3600 tekens), begint met de regel 'ENDSTATE begin' (zo ziet de pipeline of het begin is afgekapt)
# en eindigt met RISE-ENDSTATE {"ok":true,"audit":"none|success|failure|both|unknown","outbound":"Block|Allow|mixed|unknown","firewallOn":"true|false|unknown",
# "riseRules":-1,"blocked":-1,"blockedBefore":-1,"blockedAfter":-1,"groups":-1,"capped":false,"agent":"healthy|unhealthy|unknown","forbidden":-1,"goalState":-1,"newestAge":-1,
# "heartbeatAge":-1} met alleen getallen, codes en true of false. Het script gebruikt alleen cmdlets en gewone operators, geen .NET-typen buiten de kern: zo werkt het ook in
# Constrained Language Mode. Een bron die ontbreekt of niet te lezen is, geeft een regel met de reden; het script breekt nooit af. De tests zetten $RiseEndStateAgentLog en
# $RiseEndStateProviders (een hashtable met scriptblokken per bron).
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$agentLog = 'C:\WindowsAzure\Logs\WaAppAgent.log'
if (Test-Path variable:RiseEndStateAgentLog) { $agentLog = [string] $RiseEndStateAgentLog }
$override = @{}
if (Test-Path variable:RiseEndStateProviders) { $override = $RiseEndStateProviders }
$sinceText = ''
if (Test-Path variable:RiseEndStateSince) { $sinceText = [string] $RiseEndStateSince }
$splitText = ''
if (Test-Path variable:RiseEndStateSplit) { $splitText = [string] $RiseEndStateSplit }
# De subcategorie op GUID, niet op naam: de naam is per taal anders (zie Install-SafetyNet.ps1).
$subcategoryGuid = '{0CCE9226-69AE-11D9-BED3-505054503030}'

$script:Lines = @()
$script:MaxGroups = 10
$script:MaxEvents = 3000
# De uitvoer blijft onder deze grens (tekens): Run Command geeft er hoogstens 4096 terug. Daarboven vallen de laatste groepen weg.
$script:MaxChars = 3500
# Het besluit of de agent gezond is: dezelfde grenzen als runcommand\SafetyNet.ps1 (een keuze van de pipeline, geen gegeven van Microsoft).
$script:HealthWindowMinutes = 3
$script:HeartbeatMinutes = 5
$script:HealthTailLines = 20000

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

function Format-Time {
    param($Time)
    if ($Time -is [datetime]) { return ($Time.ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss') + 'Z') }
    return 'onbekend'
}

function Format-Clock {
    param($Time)
    if ($Time -is [datetime]) { return ($Time.ToUniversalTime().ToString('HH:mm:ss') + 'Z') }
    return '?'
}

# De uitvoer wordt eerst verzameld en pas aan het einde geschreven: zo kan het script de lengte bewaken en geven functies die een waarde teruggeven niets aan de uitvoer.
function Add-Line {
    param([AllowNull()][string] $Text, [int] $Max = 150)
    $script:Lines += (Get-Excerpt -Text $Text -Max $Max)
}

# De standaardbronnen: alleen cmdlets en native opdrachten. Een bron geeft hashtables en tekst terug, nooit objecten van een type dat Constrained Language Mode niet toestaat.
$script:Default = @{}
$script:Default['Now'] = { Get-Date }
# De instelling van de subcategorie: de tekst van auditpol /get ... /r (Success, Failure, Success and Failure of No Auditing). De rij wordt gevonden op de GUID (het vierde veld).
$script:Default['AuditGet'] = {
    $exe = Join-Path $env:SystemRoot 'System32\auditpol.exe'
    $lines = @(& $exe /get "/subcategory:$subcategoryGuid" /r 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { throw ('auditpol /get mislukte (afsluitcode ' + $LASTEXITCODE + ')') }
    $text = $null
    foreach ($line in $lines) {
        $fields = @($line.Split(','))
        if (($fields.Count -ge 5) -and ([regex]::Replace(([string] $fields[3]).Trim(), '[{}]', '') -ieq [regex]::Replace($subcategoryGuid, '[{}]', ''))) { $text = ([string] $fields[4]).Trim() }
    }
    $text
}
$script:Default['Profiles'] = {
    @(Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction Stop | ForEach-Object {
            @{ Name = "$($_.Name)"; Enabled = "$($_.Enabled)"; In = "$($_.DefaultInboundAction)"; Out = "$($_.DefaultOutboundAction)" }
        })
}
# De terugval voor een sessie waarin de module NetSecurity niet laadt (Constrained Language Mode): netsh werkt in elke taalmodus.
$script:Default['ProfilesNetsh'] = {
    $exe = Join-Path $env:SystemRoot 'System32\netsh.exe'
    $lines = @(& $exe advfirewall show allprofiles 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { throw ('netsh advfirewall show allprofiles mislukte (afsluitcode ' + $LASTEXITCODE + ')') }
    $names = @('Domain', 'Private', 'Public')
    $states = @()
    $policies = @()
    foreach ($line in $lines) {
        $s = [regex]::Match([string] $line, '^\s*State\s+(\S+)\s*$')
        if ($s.Success) { $states += $s.Groups[1].Value }
        $m = [regex]::Match([string] $line, '(Allow|Block)Inbound(Always)?,(Allow|Block)Outbound')
        if ($m.Success) { $policies += @{ In = ($m.Groups[1].Value + 'Inbound' + $m.Groups[2].Value); Out = $m.Groups[3].Value } }
    }
    $result = @()
    for ($i = 0; $i -lt $policies.Count; $i++) {
        if ($i -ge 3) { break }
        $enabled = 'onbekend'
        if ($states.Count -gt $i) {
            if ($states[$i] -eq 'ON') { $enabled = 'True' } elseif ($states[$i] -eq 'OFF') { $enabled = 'False' }
        }
        $result += @{ Name = $names[$i]; Enabled = $enabled; In = $policies[$i].In; Out = $policies[$i].Out }
    }
    if ($result.Count -eq 0) { throw 'geen firewallbeleid gevonden in de uitvoer van netsh' }
    $result
}
$script:Default['RiseRules'] = {
    $all = @(Get-NetFirewallRule -Name 'rise-*' -PolicyStore ActiveStore -ErrorAction Stop)
    $enabled = @($all | Where-Object { "$($_.Enabled)" -eq 'True' })
    @{ Total = [int] $all.Count; Enabled = [int] $enabled.Count }
}
# De regels rise-* uit het register (de PersistentStore), als de cmdlet niet laadt.
$script:Default['RiseRulesRegistry'] = {
    $exe = Join-Path $env:SystemRoot 'System32\reg.exe'
    $lines = @(& $exe query 'HKLM\SYSTEM\CurrentControlSet\Services\SharedAccess\Parameters\FirewallPolicy\FirewallRules' 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { throw ('reg query mislukte (afsluitcode ' + $LASTEXITCODE + ')') }
    $total = 0
    $enabled = 0
    foreach ($line in $lines) {
        $m = [regex]::Match([string] $line, '^\s+(rise-.+?)\s+REG_SZ\s+(.*)$')
        if ($m.Success) {
            $total = $total + 1
            if ($m.Groups[2].Value -like '*|Active=TRUE|*') { $enabled = $enabled + 1 }
        }
    }
    @{ Total = $total; Enabled = $enabled }
}
# De gebeurtenissen: de tekst van de melding alleen als er te weinig eigenschappen zijn (de tekst opmaken is traag). Zonder gebeurtenissen die aan het filter voldoen geeft Get-WinEvent
# de fout NoMatchingEventsFound: dat is een leeg resultaat. Elke andere fout (geen toegang tot het logboek Security, bijvoorbeeld) gaat door: dan is de blokkade niet gelezen en dat staat in de uitvoer.
$script:Default['Events'] = {
    param($Log, $Ids, $Since, $Max)
    $found = @()
    try {
        $found = @(Get-WinEvent -FilterHashtable @{ LogName = $Log; Id = $Ids; StartTime = $Since } -MaxEvents $Max -ErrorAction Stop)
    }
    catch {
        if ("$($_.FullyQualifiedErrorId)" -notlike 'NoMatchingEventsFound*') { throw }
    }
    @($found | ForEach-Object {
            $props = @($_.Properties | ForEach-Object { "$($_.Value)" })
            $message = ''
            if ($props.Count -lt 9) { $message = "$($_.Message)" }
            @{ Time = $_.TimeCreated; Id = [int] $_.Id; Props = $props; Message = $message }
        })
}
# De gezondheid van de VM-agent volgens WaAppAgent.log: wat er in het venster van de laatste minuten in staat. Een regel heeft de vorm '[<proces-ID>] <tijd in ISO 8601 met Z>
# [<niveau>] <bericht>' (gemeten op de runner en op een test-VM; oudere versies van de agent schrijven '[<proces-ID>] [MM/dd/yyyy HH:mm:ss.ff] [<niveau>] <bericht>' in de lokale tijd). Een
# regel zonder tijd (de stacktrace en de ingesloten fouten van een uitzondering) hoort bij de melding erboven en telt met haar tijd mee. De bron geeft alleen tellingen en tijden;
# het besluit zelf staat in Get-AgentVerdict (dezelfde bron en hetzelfde besluit als runcommand\SafetyNet.ps1).
$script:Default['AgentHealth'] = {
    param($Path, $Now, $WindowMinutes, $TailLines)
    if (-not (Test-Path -LiteralPath $Path)) { return @{ Exists = $false } }
    $lines = @(Get-Content -LiteralPath $Path -Tail $TailLines -ErrorAction Stop)
    $start = $Now.AddMinutes(-1 * $WindowMinutes)
    $dated = 0
    $inWindow = 0
    $forbidden = 0
    $goal = 0
    $newest = $null
    $heartbeat = $null
    $current = $null
    foreach ($line in $lines) {
        $text = [string] $line
        $m = [regex]::Match($text, '^\[[0-9A-Fa-f]+\]\s+\[?(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z|\d{2}/\d{2}/\d{4} \d{2}:\d{2}:\d{2}(?:\.\d+)?)\]?\s')
        $time = $null
        if ($m.Success) {
            try { $time = [datetime] $m.Groups[1].Value } catch { $time = $null }
            $current = $time
            if ($null -eq $time) { continue }
            $dated = $dated + 1
            if (($null -eq $newest) -or ($time -gt $newest)) { $newest = $time }
            if ($text -like '*heartbeat*') {
                if (($null -eq $heartbeat) -or ($time -gt $heartbeat)) { $heartbeat = $time }
            }
            if ($time -ge $start) { $inWindow = $inWindow + 1 }
        }
        else {
            # Een regel zonder tijd hoort bij de melding erboven (de stacktrace en de ingesloten fouten van een uitzondering staan op volgende regels): ze krijgt de tijd van die melding.
            $time = $current
        }
        if (($null -ne $time) -and ($time -ge $start)) {
            if ($text -like '*forbidden by its access permissions*') { $forbidden = $forbidden + 1 }
            if ($text -like '*Unable to retrieve the Fabric goal state*') { $goal = $goal + 1 }
        }
    }
    @{ Exists = $true; Read = [int] $lines.Count; Dated = [int] $dated; InWindow = [int] $inWindow; Forbidden = [int] $forbidden; GoalState = [int] $goal; Newest = $newest; Heartbeat = $heartbeat }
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

# De sleutel van een geblokkeerde verbinding: richting, programma (zonder het voorvoegsel \device\harddiskvolumeN en bij een lang pad alleen het einde), adres, poort,
# protocol en het nummer van het filter dat blokkeerde (FilterRTID). De volgorde van de eigenschappen van gebeurtenis 5157 volgt Learn (ProcessID, Application,
# Direction, SourceAddress, SourcePort, DestAddress, DestPort, Protocol, FilterRTID, LayerName, LayerRTID); zijn er te weinig eigenschappen, dan leest dit de tekst van de melding.
function Get-BlockedKey {
    param($Event)
    $props = @($Event.Props)
    $app = ''
    $direction = ''
    $dest = ''
    $port = ''
    $protocol = ''
    $filter = ''
    if ($props.Count -ge 9) {
        $app = [string] $props[1]
        $direction = [string] $props[2]
        $dest = [string] $props[5]
        $port = [string] $props[6]
        $protocol = [string] $props[7]
        $filter = [string] $props[8]
    }
    else {
        $message = [string] $Event.Message
        $m = [regex]::Match($message, 'Application Name:\s*(\S+)')
        if ($m.Success) { $app = $m.Groups[1].Value }
        $m = [regex]::Match($message, 'Direction:\s*(\S+)')
        if ($m.Success) { $direction = $m.Groups[1].Value }
        $m = [regex]::Match($message, 'Destination Address:\s*(\S+)')
        if ($m.Success) { $dest = $m.Groups[1].Value }
        $m = [regex]::Match($message, 'Destination Port:\s*(\S+)')
        if ($m.Success) { $port = $m.Groups[1].Value }
        $m = [regex]::Match($message, 'Protocol:\s*(\S+)')
        if ($m.Success) { $protocol = $m.Groups[1].Value }
        $m = [regex]::Match($message, 'Filter Run-Time ID:\s*(\S+)')
        if ($m.Success) { $filter = $m.Groups[1].Value }
    }
    if (($direction -eq '%%14593') -or ($direction -eq 'Outbound')) { $direction = 'uit' }
    elseif (($direction -eq '%%14592') -or ($direction -eq 'Inbound')) { $direction = 'in' }
    if ($protocol -eq '6') { $protocol = 'TCP' }
    elseif ($protocol -eq '17') { $protocol = 'UDP' }
    elseif ($protocol -eq '1') { $protocol = 'ICMP' }
    elseif ($protocol) { $protocol = 'protocol ' + $protocol }
    else { $protocol = 'protocol ?' }
    if (-not $filter) { $filter = '?' }
    $app = [regex]::Replace($app, '(?i)^\\device\\harddiskvolume[0-9]+', '')
    if ($app.Length -gt 90) { $app = '...' + $app.Substring($app.Length - 87) }
    return (Get-Excerpt -Text ($direction + ' ' + $app + ' -> ' + $dest + ':' + $port + ' ' + $protocol + ' filter ' + $filter) -Max 150)
}

# --- De delen van de uitvoer ---

$now = Get-Now
$since = ConvertFrom-StampText -Text $sinceText
if ($null -eq $since) { $since = $now.AddMinutes(-60) }
$split = ConvertFrom-StampText -Text $splitText

Add-Line 'ENDSTATE begin'
$splitNote = ''
if ($null -ne $split) { $splitNote = '; de aanvalstest begon om ' + (Format-Clock $split) }
Add-Line ('TIJD nu ' + (Format-Time $now) + '; 5157 gelezen sinds ' + (Format-Time $since) + $splitNote)

# De controle op mislukte verbindingen.
$auditCode = 'unknown'
$audit = Get-Data -Name 'AuditGet'
if (-not $audit.Ok) { Add-Line ('AUDIT Filtering Platform Connection: niet te lezen (' + $audit.Error + ')') }
else {
    $setting = ([string] $audit.Value).Trim()
    if ($setting -eq 'No Auditing') { $auditCode = 'none' }
    elseif ($setting -eq 'Success') { $auditCode = 'success' }
    elseif ($setting -eq 'Failure') { $auditCode = 'failure' }
    elseif ($setting -eq 'Success and Failure') { $auditCode = 'both' }
    if ($auditCode -eq 'unknown') { Add-Line 'AUDIT Filtering Platform Connection: de tekst van de instelling is niet herkend (niet Engels?)' }
    else { Add-Line ('AUDIT Filtering Platform Connection: ' + $setting) }
}

# De firewallprofielen.
$outbound = 'unknown'
$firewallOn = 'unknown'
$profiles = Get-Data -Name 'Profiles'
$suffix = ''
if (-not $profiles.Ok) {
    $profiles = Get-Data -Name 'ProfilesNetsh'
    $suffix = ' (netsh)'
}
if (-not $profiles.Ok) { Add-Line ('PROFIELEN niet te lezen (' + $profiles.Error + ')') }
else {
    $list = @($profiles.Value)
    $blockCount = 0
    $allowCount = 0
    $onCount = 0
    $offCount = 0
    foreach ($item in $list) {
        Add-Line ('PROFIEL ' + $item.Name + ': Enabled=' + $item.Enabled + '; In=' + $item.In + '; Out=' + $item.Out + $suffix)
        if ([string] $item.Out -eq 'Block') { $blockCount = $blockCount + 1 }
        elseif ([string] $item.Out -eq 'Allow') { $allowCount = $allowCount + 1 }
        if ([string] $item.Enabled -eq 'True') { $onCount = $onCount + 1 }
        elseif ([string] $item.Enabled -eq 'False') { $offCount = $offCount + 1 }
    }
    if ($list.Count -gt 0) {
        if ($blockCount -eq $list.Count) { $outbound = 'Block' }
        elseif ($allowCount -eq $list.Count) { $outbound = 'Allow' }
        else { $outbound = 'mixed' }
        if ($onCount -eq $list.Count) { $firewallOn = 'true' }
        elseif ($offCount -gt 0) { $firewallOn = 'false' }
    }
}

# De regels rise-*.
$riseRules = -1
$rules = Get-Data -Name 'RiseRules'
$rulesNote = ''
if (-not $rules.Ok) {
    $rules = Get-Data -Name 'RiseRulesRegistry'
    $rulesNote = ' (register)'
}
if (-not $rules.Ok) { Add-Line ('REGELS rise-*: niet te lezen (' + $rules.Error + ')') }
else {
    $riseRules = [int] $rules.Value.Enabled
    Add-Line ('REGELS rise-*: ' + $rules.Value.Enabled + ' ingeschakeld van ' + $rules.Value.Total + $rulesNote)
}

# De geblokkeerde verbindingen.
$blocked = -1
$blockedBefore = -1
$blockedAfter = -1
$groupCount = -1
$capped = $false
$events = Get-Data -Name 'Events' -Arguments @('Security', @(5157), $since, $script:MaxEvents)
if (-not $events.Ok) { Add-Line ('BLOKKADES niet te lezen (' + $events.Error + ')') }
else {
    $eventList = @($events.Value)
    $blocked = $eventList.Count
    if ($blocked -ge $script:MaxEvents) { $capped = $true }
    $capText = ''
    if ($capped) { $capText = ' (de grens van ' + $script:MaxEvents + ' is bereikt: het zijn er meer)' }
    if ($blocked -eq 0) {
        $blockedBefore = 0
        $blockedAfter = 0
        $groupCount = 0
        if ($auditCode -eq 'failure' -or $auditCode -eq 'both') { Add-Line 'BLOKKADES 5157: geen enkele gebeurtenis sinds dat moment: de controle stond aan en er werd niets geblokkeerd' }
        else { Add-Line 'BLOKKADES 5157: geen gebeurtenissen, maar de controle op mislukte verbindingen staat niet op Failure: er is NIETS gemeten' }
    }
    else {
        $keys = @()
        $times = @()
        $before = 0
        $after = 0
        foreach ($event in $eventList) {
            $keys += (Get-BlockedKey -Event $event)
            $times += $event.Time
            if (($null -ne $split) -and ($event.Time -is [datetime])) {
                if ($event.Time -lt $split) { $before = $before + 1 } else { $after = $after + 1 }
            }
        }
        if ($null -ne $split) { $blockedBefore = $before; $blockedAfter = $after }
        $groups = @($keys | Group-Object | Sort-Object Count -Descending)
        $groupCount = $groups.Count
        $splitText2 = ''
        if ($null -ne $split) { $splitText2 = '; voor de aanvalstest ' + $before + ', vanaf het begin ervan ' + $after }
        Add-Line ('BLOKKADES 5157: ' + $blocked + ' gebeurtenissen in ' + $groupCount + ' groepen' + $capText + $splitText2) -Max 200
        $shown = 0
        foreach ($group in $groups) {
            if ($shown -ge $script:MaxGroups) { break }
            $shown = $shown + 1
            $last = $null
            $groupBefore = 0
            $groupAfter = 0
            for ($i = 0; $i -lt $keys.Count; $i++) {
                if ([string] $keys[$i] -ne [string] $group.Name) { continue }
                if ($null -eq $last) { $last = $times[$i] }
                if (($null -ne $split) -and ($times[$i] -is [datetime])) {
                    if ($times[$i] -lt $split) { $groupBefore = $groupBefore + 1 } else { $groupAfter = $groupAfter + 1 }
                }
            }
            $when = ' (laatst ' + (Format-Clock $last) + ')'
            if ($null -ne $split) { $when = ' (voor ' + $groupBefore + ', vanaf ' + $groupAfter + '; laatst ' + (Format-Clock $last) + ')' }
            Add-Line ('BLOKKADE ' + $group.Count + 'x ' + $group.Name + $when) -Max 210
        }
        if ($groupCount -gt $shown) { Add-Line ('BLOKKADES nog ' + ($groupCount - $shown) + ' kleinere groepen niet getoond') }
    }
}

# Het besluit of de agent gezond is (dezelfde regels als runcommand\SafetyNet.ps1, Get-AgentVerdict): elke twijfel telt als ongezond.
$agent = 'unknown'
$forbidden = -1
$goalState = -1
$newestAge = -1
$heartbeatAge = -1
$reasons = @()
Add-Line ('AGENT venster: de laatste ' + $script:HealthWindowMinutes + ' minuten tot ' + (Format-Time $now) + '; de laatste heartbeat mag hoogstens ' + $script:HeartbeatMinutes + ' minuten oud zijn')
$scan = Get-Data -Name 'AgentHealth' -Arguments @($agentLog, $now, $script:HealthWindowMinutes, $script:HealthTailLines)
if (-not $scan.Ok) {
    $reasons += ('WaAppAgent.log is niet te lezen (' + $scan.Error + ')')
    Add-Line ('AGENT WaAppAgent.log: niet te lezen (' + $scan.Error + ')')
}
elseif (-not $scan.Value.Exists) {
    $reasons += 'WaAppAgent.log bestaat niet'
    Add-Line 'AGENT WaAppAgent.log: het bestand bestaat niet'
}
else {
    $v = $scan.Value
    $forbidden = [int] $v.Forbidden
    $goalState = [int] $v.GoalState
    Add-Line ('AGENT WaAppAgent.log: ' + $v.Read + ' regels gelezen (het einde), ' + $v.Dated + ' met een tijd, ' + $v.InWindow + ' in het venster')
    Add-Line ('AGENT regels met forbidden by its access permissions in het venster: ' + $v.Forbidden + '; met Unable to retrieve the Fabric goal state: ' + $v.GoalState)
    if ($v.Dated -eq 0) { $reasons += 'geen regel in WaAppAgent.log heeft een tijd die te lezen is' }
    else {
        $newestAge = [int] ($now - $v.Newest).TotalSeconds
        if ($newestAge -lt 0) { $newestAge = 0 }
        if ($newestAge -gt ($script:HealthWindowMinutes * 60)) { $reasons += ('de agent heeft ' + $newestAge + ' seconden niets gelogd (grens ' + $script:HealthWindowMinutes + ' minuten)') }
        if ($v.Forbidden -gt 0) { $reasons += ([string] $v.Forbidden + ' regels met forbidden by its access permissions in de laatste ' + $script:HealthWindowMinutes + ' minuten') }
        if ($v.GoalState -gt 0) { $reasons += ([string] $v.GoalState + ' regels met Unable to retrieve the Fabric goal state in de laatste ' + $script:HealthWindowMinutes + ' minuten') }
        if ($null -eq $v.Heartbeat) { $reasons += 'geen regel met heartbeat in het gelezen deel van WaAppAgent.log' }
        else {
            $heartbeatAge = [int] ($now - $v.Heartbeat).TotalSeconds
            if ($heartbeatAge -lt 0) { $heartbeatAge = 0 }
            if ($heartbeatAge -gt ($script:HeartbeatMinutes * 60)) { $reasons += ('de laatste heartbeat is ' + $heartbeatAge + ' seconden oud (grens ' + $script:HeartbeatMinutes + ' minuten)') }
        }
        $heartbeatText = 'geen heartbeat'
        if ($heartbeatAge -ge 0) { $heartbeatText = 'laatste heartbeat ' + $heartbeatAge + ' seconden oud' }
        Add-Line ('AGENT nieuwste regel ' + $newestAge + ' seconden oud; ' + $heartbeatText)
    }
}
if ($reasons.Count -eq 0) {
    $agent = 'healthy'
    Add-Line 'AGENT BESLUIT gezond: de agent logt, de heartbeat is vers en er zijn geen geweigerde verbindingen of mislukte opvragen van de goal state in het venster' -Max 220
}
else {
    $agent = 'unhealthy'
    Add-Line ('AGENT BESLUIT ongezond: ' + ($reasons -join '; ')) -Max 300
}

# De uitvoer bewaken: te lang geworden (Run Command geeft hoogstens 4096 tekens terug), dan vallen eerst de laatste groepen weg.
$total = 0
foreach ($line in $script:Lines) { $total = $total + $line.Length + 1 }
if ($total -gt $script:MaxChars) {
    $kept = @()
    $dropped = 0
    for ($i = $script:Lines.Count - 1; $i -ge 0; $i--) {
        $line = [string] $script:Lines[$i]
        if (($total -gt $script:MaxChars) -and ($line -like 'BLOKKADE *x *')) {
            $total = $total - $line.Length - 1
            $dropped = $dropped + 1
        }
        else { $kept = @($line) + $kept }
    }
    $script:Lines = $kept
    $script:Lines += ('BLOKKADES uitvoer begrensd: nog ' + $dropped + ' groepen niet getoond')
}
foreach ($line in $script:Lines) { Write-Output $line }

$capWord = 'false'
if ($capped) { $capWord = 'true' }
$json = '{"ok":true,"audit":"' + $auditCode + '","outbound":"' + $outbound + '","firewallOn":"' + $firewallOn + '","riseRules":' + $riseRules
$json = $json + ',"blocked":' + $blocked + ',"blockedBefore":' + $blockedBefore + ',"blockedAfter":' + $blockedAfter + ',"groups":' + $groupCount + ',"capped":' + $capWord
$json = $json + ',"agent":"' + $agent + '","forbidden":' + $forbidden + ',"goalState":' + $goalState + ',"newestAge":' + $newestAge + ',"heartbeatAge":' + $heartbeatAge + '}'
Write-Output ('RISE-ENDSTATE ' + $json)
exit 0
