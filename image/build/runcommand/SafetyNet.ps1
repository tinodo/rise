# SafetyNet.ps1 - het veiligheidsnet van een test-VM (alleen ASCII, Windows PowerShell 5.1, SYSTEM). Dit is NIET een onderdeel van het image: de pipeline
# (image/build/SafetyNet.Lib.ps1) zet het met Install-SafetyNet.ps1 op de wegwerp test-VM van een run, en nooit op een andere VM. Reden: een test-VM die na de
# eerste start zijn Azure VM-agent verliest (waarschijnlijk door de firewall met standaard dicht), is niet meer te lezen met Run Command, en dan weet niemand
# waarom. Het net is een eenmalige geplande taak (RISE-TestSafetyNet) die N minuten na de installatie dit script start:
#   1. het schrijft C:\RISE\state\safetynet.txt: ruw, afgekapt en gemaskeerd: de tijd, de firewallprofielen, het aantal ingeschakelde regels per richting
#      en actie en het aantal regels rise-*, de vier regels van de VM-agent, het type service-SID van de diensten van de VM-agent en van Remote Desktop
#      (sc.exe qsidtype), de geblokkeerde verbindingen (Security 5157, gegroepeerd op programma, adres, poort, protocol en filter), de gebeurtenissen van AppLocker
#      (8003, 8004, 8006, 8007, gegroepeerd op bestandspad), de diensten, WaAppAgent.log (het aantal regels met 'forbidden by its access permissions', de laatste
#      heartbeat en de laatste regels), de laatste regels van apply-profile.log met de vraag of de firewall is toegepast, de staat van de eerste start en de
#      laatste regels van de logboeken van RISE;
#   2. DAARNA stelt het vast of de VM-agent gezond is (WaAppAgent.log van de laatste 3 minuten: geen regel met 'forbidden by its access permissions' en geen regel met
#      'Unable to retrieve the Fabric goal state', de agent logt nog en de laatste heartbeat is niet ouder dan 5 minuten; elke twijfel, ook een log dat niet te lezen is,
#      telt als ongezond) en schrijft het besluit (regels BESLUIT) in het bestand:
#      - gezond: het net doet NIETS aan de firewall (regel GEEN HERSTEL): de test ziet de echte eindstand van het image. Het haalt alleen de taken weg;
#      - ongezond: het herstelt de verbinding: Set-NetFirewallProfile -Profile Domain,Private,Public -DefaultOutboundAction Allow (alleen de standaard voor
#        uitgaand verkeer; de regels blijven), noteert dat in het bestand (regels HERSTEL) en haalt de taken weg. De VM is daarna NIET representatief.
# Een tweede taak (RISE-TestSafetyNet-Restore) start 4 minuten later hetzelfde script met -RestoreOnly, voor het geval het verzamelen blijft hangen: de eerste
# taak heeft een tijdslimiet van 3 minuten en de tweede neemt dan het besluit alsnog (zelfde regels: gezond doet niets, ongezond herstelt). Is de eerste taak klaar
# (het bestand eindigt met EINDE), dan haalt de tweede alleen de taken weg. Het bestand wordt regel voor regel geschreven, dus een script dat afbreekt, laat toch iets achter.
# Het net kijkt een keer: wordt de agent pas na het besluit ongezond, dan herstelt niemand meer iets.
# Het script gebruikt alleen cmdlets en gewone operators, geen .NET-typen buiten de kern en geen [math], [pscustomobject] of generieke lijsten: zo werkt het
# ook in Constrained Language Mode. Een bron die ontbreekt of niet te lezen is, geeft een regel met de reden; het script breekt nooit af voor het besluit.
# De tests zetten $RiseSafetyNetRoot (in plaats van C:\RISE\state), $RiseSafetyNetRiseRoot, $RiseSafetyNetAgentLog, $RiseSafetyNetTaskName en
# $RiseSafetyNetProviders (een hashtable met scriptblokken per bron).
param(
    [int] $Minutes = 12,
    [switch] $RestoreOnly
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$root = 'C:\RISE\state'
if (Test-Path variable:RiseSafetyNetRoot) { $root = [string] $RiseSafetyNetRoot }
$riseRoot = 'C:\RISE'
if (Test-Path variable:RiseSafetyNetRiseRoot) { $riseRoot = [string] $RiseSafetyNetRiseRoot }
$agentLog = 'C:\WindowsAzure\Logs\WaAppAgent.log'
if (Test-Path variable:RiseSafetyNetAgentLog) { $agentLog = [string] $RiseSafetyNetAgentLog }
$mainName = 'RISE-TestSafetyNet'
if (Test-Path variable:RiseSafetyNetTaskName) { $mainName = [string] $RiseSafetyNetTaskName }
$restoreName = $mainName + '-Restore'
$override = @{}
if (Test-Path variable:RiseSafetyNetProviders) { $override = $RiseSafetyNetProviders }
$outFile = Join-Path $root 'safetynet.txt'

$script:Count = 0
$script:MaxLines = 260
$script:Full = $false
$script:BudgetSeconds = 150
$script:Started = $null
$script:NamedRules = @('rise-wireserver-guest-agent', 'rise-wireserver-rdagent', 'rise-imds-guest-agent', 'rise-azure-https-guest-agent')
$script:Services = @('WindowsAzureGuestAgent', 'RdAgent', 'AppIDSvc', 'Dnscache', 'Dhcp')
$script:SidTypeServices = @('WindowsAzureGuestAgent', 'RdAgent', 'RDAgentBootLoader', 'TermService')
# Het besluit of de agent gezond is: het venster (in minuten) waarin geweigerde verbindingen en mislukte opvragen van de goal state tellen, de hoogste leeftijd van de laatste
# heartbeat (in minuten) en het aantal regels dat van het einde van WaAppAgent.log wordt gelezen. De grenzen zijn een keuze van de pipeline, geen gegeven van Microsoft.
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
    param([AllowNull()][string] $Text, [int] $Max = 180)
    return (ConvertTo-Ascii -Text (Protect-Text -Text $Text) -Max $Max)
}

function Get-ErrorText {
    param($ErrorRecord)
    $message = ''
    try { $message = [string] $ErrorRecord.Exception.Message } catch { $message = 'onbekende fout' }
    return (Get-Excerpt -Text $message -Max 160)
}

function Format-Time {
    param($Time)
    if ($Time -is [datetime]) { return ($Time.ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss') + 'Z') }
    return 'onbekend'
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

# Een regel naar het bestand. Er gaat niets naar de uitvoer: functies die een waarde teruggeven roepen dit aan, en uitvoer zou die waarde vervuilen. Na de regelgrens komt er
# een melding en daarna alleen nog wat met -Force wordt gevraagd (het herstel).
function Add-Net {
    param([AllowNull()][string] $Text, [switch] $Force, [int] $Max = 180)
    if ($script:Full -and -not $Force) { return }
    $line = ''
    if (($script:Count -ge $script:MaxLines) -and -not $Force) {
        $script:Full = $true
        $line = '... afgekapt: de grens van ' + $script:MaxLines + ' regels is bereikt'
    }
    else { $line = Get-Excerpt -Text $Text -Max $Max }
    $script:Count = $script:Count + 1
    try { Add-Content -LiteralPath $outFile -Value $line -Encoding Ascii -ErrorAction Stop } catch { $null = $_ }
}

# Leest een bron en meldt een fout als regel met het label. Geeft $null bij een fout.
function Read-Value {
    param([string] $Label, [string] $Name, [object[]] $Arguments = @())
    $r = Get-Data -Name $Name -Arguments $Arguments
    if (-not $r.Ok) {
        Add-Net ($Label + ': niet te lezen (' + $r.Error + ')')
        return $null
    }
    return $r.Value
}

# Is de tijd voor het verzamelen op? Dan gaat het herstel voor: de pipeline wacht op een VM die zijn agent kwijt is.
function Test-OutOfTime {
    param([string] $What)
    $elapsed = ((Get-Now) - $script:Started).TotalSeconds
    if ($elapsed -gt $script:BudgetSeconds) {
        Add-Net ('SECTIE ' + $What + ' overgeslagen: de tijd voor het verzamelen (' + $script:BudgetSeconds + ' seconden) is op; het herstel gaat voor')
        return $true
    }
    return $false
}

# De standaardbronnen: alleen cmdlets en native opdrachten. Een bron geeft hashtables en tekst terug, nooit objecten van een type dat Constrained Language Mode
# niet toestaat.
$script:Default = @{}
$script:Default['Now'] = { Get-Date }
$script:Default['EnsureDirectory'] = {
    param($Path)
    if (-not (Test-Path -LiteralPath $Path)) { New-Item -ItemType Directory -Force -Path $Path | Out-Null }
}
$script:Default['Profiles'] = {
    @(Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction Stop | ForEach-Object {
            @{ Name = "$($_.Name)"; Enabled = "$($_.Enabled)"; In = "$($_.DefaultInboundAction)"; Out = "$($_.DefaultOutboundAction)" }
        })
}
$script:Default['RuleCounts'] = {
    $all = @(Get-NetFirewallRule -PolicyStore ActiveStore -ErrorAction Stop)
    $rules = @($all | Where-Object { "$($_.Enabled)" -eq 'True' })
    $groups = @($rules | Group-Object -Property Direction, Action | Sort-Object Name | ForEach-Object { @{ Name = "$($_.Name)"; Count = [int] $_.Count } })
    $rise = @($all | Where-Object { "$($_.Name)" -like 'rise-*' })
    $riseEnabled = @($rise | Where-Object { "$($_.Enabled)" -eq 'True' })
    @{ Total = [int] $rules.Count; All = [int] $all.Count; Groups = $groups; RiseTotal = [int] $rise.Count; RiseEnabled = [int] $riseEnabled.Count }
}
$script:Default['NamedRule'] = {
    param($Name)
    $rule = Get-NetFirewallRule -Name $Name -PolicyStore ActiveStore -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $rule) { return @{ Found = $false } }
    $service = ''
    try { $service = "$((Get-NetFirewallServiceFilter -AssociatedNetFirewallRule $rule -PolicyStore ActiveStore -ErrorAction Stop).Service)" } catch { $service = '' }
    @{ Found = $true; Enabled = "$($rule.Enabled)"; Action = "$($rule.Action)"; Direction = "$($rule.Direction)"; Service = $service }
}
$script:Default['Events'] = {
    param($Log, $Ids, $Since, $Max)
    @(Get-WinEvent -FilterHashtable @{ LogName = $Log; Id = $Ids; StartTime = $Since } -MaxEvents $Max -ErrorAction SilentlyContinue | ForEach-Object {
            @{ Time = $_.TimeCreated; Id = [int] $_.Id; Props = @($_.Properties | ForEach-Object { "$($_.Value)" }); Message = "$($_.Message)" }
        })
}
$script:Default['Service'] = {
    param($Name)
    $s = Get-Service -Name $Name -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $s) { return @{ Name = $Name; Found = $false } }
    @{ Name = $Name; Found = $true; Status = "$($s.Status)"; StartType = "$($s.StartType)" }
}
# Het type service-SID van een dienst (sc.exe qsidtype): de regels van de firewall met -Service matchen alleen als dat type niet NONE is.
$script:Default['SidType'] = {
    param($Name)
    $exe = Join-Path $env:SystemRoot 'System32\sc.exe'
    $lines = @(& $exe qsidtype $Name 2>&1 | ForEach-Object { "$_" })
    @{ Code = [int] $LASTEXITCODE; Lines = $lines }
}
# WaAppAgent.log doorzocht: het aantal regels met 'forbidden by its access permissions' (de Windows Sockets-melding bij een verbinding die de firewall weigert) en de laatste
# regel met 'heartbeat'. Een groot bestand wordt alleen over zijn laatste 100000 regels doorzocht.
$script:Default['AgentLogScan'] = {
    param($Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @{ Exists = $false } }
    $item = Get-Item -LiteralPath $Path -ErrorAction Stop
    $note = ''
    $lines = @()
    if ($item.Length -gt 31457280) {
        $lines = @(Get-Content -LiteralPath $Path -Tail 100000 -ErrorAction Stop)
        $note = 'het bestand is groter dan 30 MB: alleen de laatste 100000 regels zijn doorzocht'
    }
    else { $lines = @(Get-Content -LiteralPath $Path -ErrorAction Stop) }
    $forbidden = @($lines | Where-Object { "$_" -like '*forbidden by its access permissions*' })
    $heartbeat = @($lines | Where-Object { "$_" -match '(?i)heartbeat' })
    $lastForbidden = ''
    if ($forbidden.Count -gt 0) { $lastForbidden = [string] $forbidden[$forbidden.Count - 1] }
    $lastHeartbeat = ''
    if ($heartbeat.Count -gt 0) { $lastHeartbeat = [string] $heartbeat[$heartbeat.Count - 1] }
    @{ Exists = $true; Bytes = [int64] $item.Length; Lines = [int] $lines.Count; Forbidden = [int] $forbidden.Count; LastForbidden = $lastForbidden; Heartbeat = [int] $heartbeat.Count; LastHeartbeat = $lastHeartbeat; Note = $note }
}
# De gezondheid van de VM-agent volgens WaAppAgent.log: wat er in het venster van de laatste minuten in staat. Een regel heeft de vorm '[<proces-ID>] <tijd in ISO 8601 met Z>
# [<niveau>] <bericht>' (gemeten op de runner en op een test-VM; oudere versies van de agent schrijven '[<proces-ID>] [MM/dd/yyyy HH:mm:ss.ff] [<niveau>] <bericht>' in de lokale tijd). Een
# regel zonder tijd, de stacktrace en de ingesloten fouten van een uitzondering (gemeten in de test van 24 december 2026, run 51571818905, op een test-VM met een geblokkeerde agent),
# hoort bij de melding erboven en telt met haar tijd mee: daar staat 'forbidden by its access permissions' soms alleen in een regel zonder tijd. 'Unable to retrieve the Fabric goal state'
# staat in een melding op niveau ERROR of WARN (zelfde run). De bron geeft alleen tellingen en tijden; het besluit zelf staat in Get-AgentVerdict.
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
$script:Default['LogTail'] = { param($Path, $Count) @(Get-Content -LiteralPath $Path -Tail $Count -ErrorAction Stop) }
$script:Default['PathExists'] = { param($Path) [bool] (Test-Path -LiteralPath $Path) }
$script:Default['RiseFiles'] = {
    param($Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @{ Exists = $false; Items = @() } }
    $items = @(Get-ChildItem -LiteralPath $Path -Force -File -ErrorAction Stop | Sort-Object LastWriteTime -Descending | ForEach-Object {
            @{ Name = "$($_.Name)"; Bytes = [int64] $_.Length; Time = $_.LastWriteTime; Path = "$($_.FullName)" }
        })
    @{ Exists = $true; Items = $items }
}
$script:Default['StateFile'] = {
    param($Path)
    Set-StrictMode -Off
    if (-not (Test-Path -LiteralPath $Path)) { return @{ Exists = $false } }
    $state = $null
    $problem = ''
    try { $state = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json } catch { $problem = "$($_.Exception.Message)" }
    $steps = @()
    $fields = @{ Result = ''; Failure = ''; Attempts = ''; Pending = '' }
    if ($null -ne $state) {
        $fields = @{ Result = "$($state.result)"; Failure = "$($state.failure)"; Attempts = "$($state.attempts)"; Pending = "$($state.pendingReboot)" }
        foreach ($s in @($state.steps)) { $steps += @{ Name = "$($s.name)"; Status = "$($s.status)"; Code = "$($s.code)"; Time = "$($s.time)" } }
    }
    @{ Exists = $true; Fields = $fields; Steps = $steps; Problem = $problem }
}
$script:Default['SetOutboundAllow'] = { Set-NetFirewallProfile -Profile Domain, Private, Public -DefaultOutboundAction Allow -ErrorAction Stop }
$script:Default['RemoveTask'] = {
    param($Name)
    $found = $null
    try { $found = Get-ScheduledTask -TaskName $Name -ErrorAction Stop }
    catch {
        # Een taak die er niet is, is niets om weg te halen; een module die niet laadt (Constrained Language Mode) is dat niet: dan gaat de fout door naar de terugval met schtasks.exe.
        if ("$($_.Exception.Message)" -match 'could not be loaded|is not recognized|command was found in the module') { throw }
        $found = $null
    }
    if ($null -eq $found) { return 'bestond niet' }
    Unregister-ScheduledTask -TaskName $Name -Confirm:$false -ErrorAction Stop
    'verwijderd'
}
# De terugvallen voor een sessie waarin de modules NetSecurity en ScheduledTasks (CIM-cmdlets) niet laden. Gemeten op de werkplek: met de taalmodus met de hand op Constrained
# Language Mode laadt NetSecurity niet ('the module could not be loaded'), en dan zijn Get-NetFirewallProfile, Get-NetFirewallRule en Set-NetFirewallProfile weg, dus ook het
# herstel. Native opdrachten werken in elke taalmodus; het herstel mag daar niet aan mislukken.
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
# Het herstel met netsh: per profiel de standaard voor uitgaand verkeer op allowoutbound; de standaard voor inkomend verkeer blijft wat ze was (de pipeline geeft de gelezen
# waarden door, anders blockinbound, de standaard van Windows).
$script:Default['SetOutboundAllowNetsh'] = {
    param($Inbound)
    $exe = Join-Path $env:SystemRoot 'System32\netsh.exe'
    $profiles = @('domainprofile', 'privateprofile', 'publicprofile')
    $known = @($Inbound)
    $failed = @()
    for ($i = 0; $i -lt 3; $i++) {
        $in = 'blockinbound'
        if (($known.Count -gt $i) -and ([string] $known[$i] -match '^(allow|block)inbound(always)?$')) { $in = ([string] $known[$i]).ToLower() }
        $text = @(& $exe advfirewall set $profiles[$i] firewallpolicy ($in + ',allowoutbound') 2>&1 | ForEach-Object { "$_" })
        if ($LASTEXITCODE -ne 0) { $failed += ($profiles[$i] + ' (afsluitcode ' + $LASTEXITCODE + ')') }
    }
    if ($failed.Count -gt 0) { throw ('netsh advfirewall set mislukte voor ' + ($failed -join ', ')) }
    'gelukt'
}
$script:Default['RemoveTaskSchtasks'] = {
    param($Name)
    $exe = Join-Path $env:SystemRoot 'System32\schtasks.exe'
    $query = @(& $exe /Query /TN $Name 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { return 'bestond niet' }
    $delete = @(& $exe /Delete /TN $Name /F 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { throw ('schtasks /Delete mislukte (afsluitcode ' + $LASTEXITCODE + ')') }
    'verwijderd (schtasks.exe)'
}
# De regels van de firewall uit het register (reg.exe query): de PersistentStore, dus de regels die apply-profile maakte, niet de ActiveStore. Alleen als Get-NetFirewallRule niet laadt.
$script:Default['RulesRegistry'] = {
    $exe = Join-Path $env:SystemRoot 'System32\reg.exe'
    $lines = @(& $exe query 'HKLM\SYSTEM\CurrentControlSet\Services\SharedAccess\Parameters\FirewallPolicy\FirewallRules' 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { throw ('reg query mislukte (afsluitcode ' + $LASTEXITCODE + ')') }
    $rules = @()
    foreach ($line in $lines) {
        $m = [regex]::Match([string] $line, '^\s+(.+?)\s+REG_SZ\s+(.*)$')
        if ($m.Success) { $rules += @{ Name = $m.Groups[1].Value; Data = $m.Groups[2].Value } }
    }
    $rules
}

# --- De delen van het bestand ---

function Add-ProfileLine {
    Add-Net '== firewallprofielen (ActiveStore) =='
    $profiles = Get-Data -Name 'Profiles'
    $suffix = ''
    if (-not $profiles.Ok) {
        Add-Net ('PROFIELEN: netsh advfirewall is de terugval, want de cmdlet is niet te lezen (' + $profiles.Error + ')')
        $profiles = Get-Data -Name 'ProfilesNetsh'
        $suffix = ' (gelezen met netsh)'
        if (-not $profiles.Ok) { Add-Net ('PROFIELEN: niet te lezen (' + $profiles.Error + ')'); return }
    }
    foreach ($item in @($profiles.Value)) {
        Add-Net ('PROFIEL ' + $item.Name + ': Enabled=' + $item.Enabled + '; DefaultInboundAction=' + $item.In + '; DefaultOutboundAction=' + $item.Out + $suffix)
    }
}

# De regels uit het register, als de cmdlets niet laden: de PersistentStore. Het totaal, het aantal actieve regels per richting en actie, het aantal regels rise-* en de
# gegevens van de vier regels van de agent, zoals ze in het register staan (v2.xx|Action=...|Active=...|Dir=...|Svc=...|).
function Add-RegistryRuleLine {
    $reg = Get-Data -Name 'RulesRegistry'
    if (-not $reg.Ok) { Add-Net ('REGELS: ook het register is niet te lezen (' + $reg.Error + ')'); return }
    $rules = @($reg.Value)
    $active = @($rules | Where-Object { [string] $_.Data -like '*|Active=TRUE|*' })
    $rise = @($rules | Where-Object { [string] $_.Name -like 'rise-*' })
    $riseActive = @($rise | Where-Object { [string] $_.Data -like '*|Active=TRUE|*' })
    Add-Net ('REGELS in de PersistentStore (register; de ActiveStore is niet te lezen): ' + $rules.Count + ' in totaal, ' + $active.Count + ' actief')
    foreach ($direction in 'In', 'Out') {
        foreach ($action in 'Allow', 'Block') {
            $n = @($active | Where-Object { ([string] $_.Data -like ('*|Dir=' + $direction + '|*')) -and ([string] $_.Data -like ('*|Action=' + $action + '|*')) }).Count
            Add-Net ('REGELS actief Dir=' + $direction + ' Action=' + $action + ': ' + $n)
        }
    }
    Add-Net ('REGELS rise-*: ' + $rise.Count + ' in de PersistentStore (register), ' + $riseActive.Count + ' actief')
    foreach ($name in $script:NamedRules) {
        $found = @($rules | Where-Object { [string] $_.Name -eq $name } | Select-Object -First 1)
        if ($found.Count -eq 0) { Add-Net ('REGEL ' + $name + ': ONTBREEKT in de PersistentStore (register)'); continue }
        Add-Net ('REGEL ' + $name + ': bestaat (register): ' + (Get-Excerpt -Text ([string] $found[0].Data) -Max 150))
    }
}

function Add-RuleLine {
    Add-Net '== firewallregels in de ActiveStore =='
    if (Test-OutOfTime -What 'firewallregels') { return }
    $counts = Get-Data -Name 'RuleCounts'
    if (-not $counts.Ok) {
        Add-Net ('REGELS: het register is de terugval, want de cmdlet is niet te lezen (' + $counts.Error + ')')
        Add-RegistryRuleLine
        return
    }
    $counts = $counts.Value
    Add-Net ('REGELS in de ActiveStore: ' + $counts.All + ' in totaal, ' + $counts.Total + ' ingeschakeld')
    foreach ($group in @($counts.Groups)) { Add-Net ('REGELS ingeschakeld ' + $group.Name + ': ' + $group.Count) }
    Add-Net ('REGELS rise-*: ' + $counts.RiseTotal + ' in de ActiveStore, ' + $counts.RiseEnabled + ' ingeschakeld')
    foreach ($name in $script:NamedRules) {
        if (Test-OutOfTime -What ('regel ' + $name)) { return }
        $rule = Read-Value -Label ('REGEL ' + $name) -Name 'NamedRule' -Arguments @($name)
        if ($null -eq $rule) { continue }
        if (-not $rule.Found) { Add-Net ('REGEL ' + $name + ': ONTBREEKT in de ActiveStore'); continue }
        $service = '(geen binding gelezen)'
        if ($rule.Service) { $service = [string] $rule.Service }
        Add-Net ('REGEL ' + $name + ': bestaat; Enabled=' + $rule.Enabled + '; ' + $rule.Direction + ' ' + $rule.Action + '; service ' + $service)
    }
}

# De sleutel van een geblokkeerde verbinding: richting, programma, adres, poort, protocol en het nummer van het filter dat blokkeerde (FilterRTID). De volgorde van de
# eigenschappen van gebeurtenis 5157 volgt Learn (ProcessID, Application, Direction, SourceAddress, SourcePort, DestAddress, DestPort, Protocol, FilterRTID, LayerName,
# LayerRTID); zijn er te weinig eigenschappen, dan leest dit de tekst van de melding.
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
    return (Get-Excerpt -Text ($direction + ' ' + $app + ' -> ' + $dest + ':' + $port + ' ' + $protocol + ' filter ' + $filter) -Max 170)
}

function Add-BlockedLine {
    param([datetime] $Since)
    Add-Net ('== Security 5157: geblokkeerde verbindingen sinds ' + (Format-Time $Since) + ', gegroepeerd op programma, adres, poort, protocol en filter (de 25 grootste) ==')
    if (Test-OutOfTime -What 'Security 5157') { return }
    $events = Read-Value -Label 'BLOKKADES' -Name 'Events' -Arguments @('Security', @(5157), $Since, 3000)
    if ($null -eq $events) { return }
    $list = @($events)
    if ($list.Count -eq 0) {
        Add-Net 'BLOKKADES geen gebeurtenis 5157: er werd niets geblokkeerd dat wordt vastgelegd, de controle op mislukte verbindingen stond niet aan, of het logboek Security is niet te lezen'
        return
    }
    $limit = ''
    if ($list.Count -ge 3000) { $limit = ' (de grens van 3000 is bereikt: er kunnen er meer zijn)' }
    Add-Net ('BLOKKADES ' + $list.Count + ' gebeurtenissen' + $limit)
    $keys = @()
    foreach ($event in $list) { $keys += (Get-BlockedKey -Event $event) }
    foreach ($group in @($keys | Group-Object | Sort-Object Count -Descending | Select-Object -First 25)) {
        Add-Net ('BLOKKADE ' + $group.Count + 'x ' + $group.Name)
    }
    Add-Net ('VOORBEELD nieuwste 5157: ' + ([string] $list[0].Message))
}

function Get-AppLockerKey {
    param([string] $Short, $Event)
    $message = [string] $Event.Message
    $path = ''
    $m = [regex]::Match($message, '^\s*(?<p>.+?) was (?:allowed|prevented)')
    if ($m.Success) { $path = $m.Groups['p'].Value } else { $path = $message }
    return (Get-Excerpt -Text ($Short + ' ' + $Event.Id + ' ' + $path) -Max 150)
}

function Add-AppLockerLine {
    param([datetime] $Since)
    Add-Net ('== AppLocker 8003, 8004, 8006 en 8007 sinds ' + (Format-Time $Since) + ', gegroepeerd op bestandspad (de 25 grootste) ==')
    if (Test-OutOfTime -What 'AppLocker') { return }
    $logs = @(
        @{ Name = 'Microsoft-Windows-AppLocker/EXE and DLL'; Short = 'EXE/DLL'; Ids = @(8003, 8004) },
        @{ Name = 'Microsoft-Windows-AppLocker/MSI and Script'; Short = 'MSI/Script'; Ids = @(8006, 8007) }
    )
    $keys = @()
    $total = 0
    foreach ($log in $logs) {
        $events = Read-Value -Label ('APPLOCKER ' + $log.Short) -Name 'Events' -Arguments @($log.Name, $log.Ids, $Since, 3000)
        if ($null -eq $events) { continue }
        foreach ($event in @($events)) {
            $keys += (Get-AppLockerKey -Short $log.Short -Event $event)
            $total = $total + 1
        }
    }
    if ($total -eq 0) {
        Add-Net 'APPLOCKER geen gebeurtenissen 8003, 8004, 8006 of 8007 (geen beleid actief, niets gemeld, of de logboeken zijn niet te lezen)'
        return
    }
    Add-Net ('APPLOCKER ' + $total + ' gebeurtenissen')
    foreach ($group in @($keys | Group-Object | Sort-Object Count -Descending | Select-Object -First 25)) {
        Add-Net ('APPLOCKER ' + $group.Count + 'x ' + $group.Name)
    }
}

function Add-ServiceLine {
    Add-Net '== diensten =='
    foreach ($name in $script:Services) {
        $s = Read-Value -Label ('DIENST ' + $name) -Name 'Service' -Arguments @($name)
        if ($null -eq $s) { continue }
        if (-not $s.Found) { Add-Net ('DIENST ' + $name + ': bestaat niet'); continue }
        Add-Net ('DIENST ' + $name + ': ' + $s.Status + ' / starttype ' + $s.StartType)
    }
}

# Het type service-SID van de diensten van de VM-agent en van Remote Desktop (sc.exe qsidtype). Een regel van de firewall die aan een dienst is gebonden (-Service) matcht
# alleen verkeer van die dienst als het type niet NONE is: bij NONE heeft de dienst geen eigen SID en matcht zo'n regel nooit.
function Add-SidTypeLine {
    Add-Net '== type service-SID (sc.exe qsidtype) =='
    foreach ($name in $script:SidTypeServices) {
        if (Test-OutOfTime -What ('sc.exe qsidtype ' + $name)) { return }
        $r = Read-Value -Label ('SIDTYPE ' + $name) -Name 'SidType' -Arguments @($name)
        if ($null -eq $r) { continue }
        $type = ''
        foreach ($line in @($r.Lines)) {
            $m = [regex]::Match([string] $line, 'SERVICE_SID_TYPE:\s*(\S+)')
            if ($m.Success) { $type = $m.Groups[1].Value }
        }
        if ($type) { Add-Net ('SIDTYPE ' + $name + ': ' + $type); continue }
        $first = ''
        foreach ($line in @($r.Lines)) { if (([string] $line).Trim() -and -not $first) { $first = [string] $line } }
        Add-Net ('SIDTYPE ' + $name + ': geen type gelezen (afsluitcode ' + $r.Code + '): ' + $first)
    }
}

function Add-TailLine {
    param([string] $Label, [string] $Path, [int] $Count)
    $exists = Read-Value -Label $Label -Name 'PathExists' -Arguments @($Path)
    if ($null -eq $exists) { return }
    if (-not $exists) { Add-Net ($Label + ': het bestand bestaat niet'); return }
    $lines = Read-Value -Label $Label -Name 'LogTail' -Arguments @($Path, $Count)
    if ($null -eq $lines) { return }
    $all = @($lines)
    Add-Net ($Label + ': de laatste ' + $all.Count + ' regels')
    foreach ($line in $all) { Add-Net ('| ' + [string] $line) }
}

function Add-AgentLogLine {
    Add-Net '== WaAppAgent.log =='
    if (-not (Test-OutOfTime -What 'WaAppAgent.log (doorzoeken)')) {
        $scan = Read-Value -Label 'WAAPPAGENT' -Name 'AgentLogScan' -Arguments @($agentLog)
        if ($null -ne $scan) {
            if (-not $scan.Exists) { Add-Net 'WAAPPAGENT het bestand bestaat niet' }
            else {
                Add-Net ('WAAPPAGENT doorzocht: ' + $scan.Bytes + ' bytes, ' + $scan.Lines + ' regels' + $(if ($scan.Note) { '; ' + $scan.Note } else { '' }))
                Add-Net ('WAAPPAGENT regels met forbidden by its access permissions: ' + $scan.Forbidden)
                if ($scan.Forbidden -gt 0) { Add-Net ('WAAPPAGENT laatste daarvan: ' + $scan.LastForbidden) }
                Add-Net ('WAAPPAGENT regels met heartbeat: ' + $scan.Heartbeat)
                if ($scan.Heartbeat -gt 0) { Add-Net ('WAAPPAGENT laatste heartbeat: ' + $scan.LastHeartbeat) }
            }
        }
    }
    Add-TailLine -Label 'WAAPPAGENT' -Path $agentLog -Count 40
}

# De logboeken van apply-profile.ps1: is de firewall toegepast of mislukte de stap? De laatste regels staan er ruw bij.
function Add-ApplyProfileLine {
    Add-Net '== C:\RISE\logs\apply-profile.log: is de firewall toegepast? =='
    $path = Join-Path (Join-Path $riseRoot 'logs') 'apply-profile.log'
    $exists = Read-Value -Label 'APPLY-PROFILE' -Name 'PathExists' -Arguments @($path)
    if ($null -eq $exists) { return }
    if (-not $exists) { Add-Net 'APPLY-PROFILE het logboek bestaat niet: apply-profile.ps1 draaide niet, of het logboek staat ergens anders'; return }
    $tail = Read-Value -Label 'APPLY-PROFILE' -Name 'LogTail' -Arguments @($path, 400)
    if ($null -eq $tail) { return }
    $all = @($tail)
    $appliedAt = -1
    $failedAt = -1
    $appliedLine = ''
    $failedLine = ''
    $appliedCount = 0
    $failedCount = 0
    for ($i = 0; $i -lt $all.Count; $i++) {
        $text = [string] $all[$i]
        if ($text -like '*firewall toegepast*') { $appliedAt = $i; $appliedLine = $text; $appliedCount = $appliedCount + 1 }
        if ($text -like '*stap firewall mislukt*') { $failedAt = $i; $failedLine = $text; $failedCount = $failedCount + 1 }
    }
    Add-Net ('APPLY-PROFILE ' + $all.Count + ' regels gelezen (hoogstens de laatste 400)')
    Add-Net ('APPLY-PROFILE firewall toegepast: ' + $appliedCount + ' keer' + $(if ($appliedCount -gt 0) { '; laatste: ' + $appliedLine } else { '' }))
    Add-Net ('APPLY-PROFILE stap firewall mislukt: ' + $failedCount + ' keer' + $(if ($failedCount -gt 0) { '; laatste: ' + $failedLine } else { '' }))
    if (($appliedCount -gt 0) -and ($failedCount -gt 0)) {
        if ($appliedAt -gt $failedAt) { Add-Net 'APPLY-PROFILE het laatst gemelde is: firewall toegepast' } else { Add-Net 'APPLY-PROFILE het laatst gemelde is: stap firewall mislukt' }
    }
    Add-Net 'APPLY-PROFILE de laatste 25 regels:'
    foreach ($line in @($all | Select-Object -Last 25)) { Add-Net ('| ' + [string] $line) }
}

function Add-FirstBootLine {
    Add-Net '== de staat van de eerste start =='
    $state = Read-Value -Label 'EERSTE START' -Name 'StateFile' -Arguments @((Join-Path $root 'first-boot.json'))
    if ($null -eq $state) { return }
    if (-not $state.Exists) { Add-Net 'EERSTE START first-boot.json ontbreekt'; return }
    $f = $state.Fields
    Add-Net ('EERSTE START result=' + $f.Result + '; failure=' + $f.Failure + '; attempts=' + $f.Attempts + '; pendingReboot=' + $f.Pending)
    if ($state.Problem) { Add-Net ('EERSTE START het bestand is niet te lezen als JSON: ' + $state.Problem) }
    foreach ($step in @($state.Steps)) { Add-Net ('EERSTE START stap ' + $step.Name + '=' + $step.Status + ' (' + $step.Code + ') ' + $step.Time) }
}

function Add-RiseLogLine {
    Add-Net '== de logboeken van RISE (C:\RISE\logs) =='
    $dir = Join-Path $riseRoot 'logs'
    $files = Read-Value -Label 'LOGBOEKEN' -Name 'RiseFiles' -Arguments @($dir)
    if ($null -eq $files) { return }
    if (-not $files.Exists) { Add-Net 'LOGBOEKEN de map logs ontbreekt'; return }
    $items = @($files.Items)
    if ($items.Count -eq 0) { Add-Net 'LOGBOEKEN de map logs is leeg'; return }
    foreach ($item in @($items | Select-Object -First 3)) {
        Add-Net ('LOGBOEK ' + $item.Name + ': ' + $item.Bytes + ' bytes, laatst gewijzigd ' + (Format-Time ([datetime] $item.Time)))
        if ($item.Name -eq 'apply-profile.log') { continue }
        Add-TailLine -Label ('LOGBOEK ' + $item.Name) -Path ([string] $item.Path) -Count 12
    }
}

# Het herstel: de standaard voor uitgaand verkeer op Allow (alleen die; de regels blijven), met een lezing ervoor en erna, en de taken weg. Laadt NetSecurity niet (Constrained
# Language Mode), dan is netsh advfirewall de terugval, voor de lezing en voor het zetten; het herstel mag niet aan een taalmodus mislukken. Het herstel gebeurt alleen als de
# agent ongezond is (Get-AgentVerdict); is de agent gezond, dan doet Invoke-NoRestore niets aan de firewall.
function Read-Profile {
    $r = Get-Data -Name 'Profiles'
    if (-not $r.Ok) { $r = Get-Data -Name 'ProfilesNetsh' }
    return $r
}

# De taken van het net weghalen (met schtasks.exe als terugval) en daarvan een regel per taak schrijven, met het voorvoegsel van de lijn (HERSTEL of OPRUIMEN). Met -Quiet
# schrijft het niets: de tweede taak mag een bestand dat al met EINDE eindigt, niet meer verlengen.
function Remove-NetTask {
    param([string] $Prefix, [switch] $Quiet)
    foreach ($name in $mainName, $restoreName) {
        $removed = Get-Data -Name 'RemoveTask' -Arguments @($name)
        if (-not $removed.Ok) { $removed = Get-Data -Name 'RemoveTaskSchtasks' -Arguments @($name) }
        if ($Quiet) { continue }
        if ($removed.Ok) { Add-Net ($Prefix + ' taak ' + $name + ': ' + $removed.Value) -Force }
        else { Add-Net ($Prefix + ' taak ' + $name + ': niet te verwijderen (' + $removed.Error + ')') -Force }
    }
}

function Invoke-Restore {
    Add-Net '== herstel van de verbinding ==' -Force
    $before = Read-Profile
    if ($before.Ok) { Add-Net ('HERSTEL voor: ' + (@($before.Value | ForEach-Object { $_.Name + '=' + $_.Out }) -join ', ')) -Force }
    $set = Get-Data -Name 'SetOutboundAllow'
    if ($set.Ok) { Add-Net 'HERSTEL Set-NetFirewallProfile -Profile Domain,Private,Public -DefaultOutboundAction Allow: gelukt' -Force }
    else {
        Add-Net ('HERSTEL Set-NetFirewallProfile MISLUKT: ' + $set.Error) -Force
        Add-Net 'HERSTEL netsh advfirewall is de terugval' -Force
        $inbound = @()
        if ($before.Ok) { $inbound = @($before.Value | ForEach-Object { [string] $_.In }) }
        $alt = Get-Data -Name 'SetOutboundAllowNetsh' -Arguments @(, $inbound)
        if ($alt.Ok) { Add-Net 'HERSTEL netsh advfirewall set (domainprofile, privateprofile, publicprofile) firewallpolicy <inkomend zoals het was>,allowoutbound: gelukt' -Force }
        else { Add-Net ('HERSTEL netsh advfirewall set MISLUKT: ' + $alt.Error) -Force }
    }
    $after = Read-Profile
    if ($after.Ok) {
        $profiles = @($after.Value)
        $notAllow = @($profiles | Where-Object { $_.Out -ne 'Allow' })
        Add-Net ('HERSTEL erna: ' + (@($profiles | ForEach-Object { $_.Name + '=' + $_.Out }) -join ', ')) -Force
        if ($notAllow.Count -gt 0) { Add-Net 'HERSTEL NIET GELUKT: minstens een profiel blokkeert uitgaand nog' -Force }
    }
    else { Add-Net ('HERSTEL erna: niet te lezen (' + $after.Error + ')') -Force }
    Remove-NetTask -Prefix 'HERSTEL'
    Add-Net ('EINDE veiligheidsnet ' + (Format-Time (Get-Now))) -Force
}

# De agent is gezond: de firewall blijft zoals het image ze zette. Het net leest de profielen nog een keer (dat is de echte eindstand), haalt alleen zijn taken weg en sluit af.
function Invoke-NoRestore {
    Add-Net '== geen herstel: de agent is gezond ==' -Force
    Add-Net 'GEEN HERSTEL de standaard voor uitgaand verkeer is niet veranderd: het net deed niets aan de firewall' -Force
    $now = Read-Profile
    if ($now.Ok) { Add-Net ('GEEN HERSTEL profielen nu: ' + (@($now.Value | ForEach-Object { $_.Name + '=' + $_.Out }) -join ', ')) -Force }
    else { Add-Net ('GEEN HERSTEL profielen nu: niet te lezen (' + $now.Error + ')') -Force }
    Remove-NetTask -Prefix 'OPRUIMEN'
    Add-Net ('EINDE veiligheidsnet ' + (Format-Time (Get-Now))) -Force
}

# Het besluit: is de VM-agent gezond? Gezond is alleen: WaAppAgent.log is te lezen, heeft regels met een tijd, de nieuwste regel is hoogstens HealthWindowMinutes oud, in dat
# venster staat geen regel met 'forbidden by its access permissions' en geen regel met 'Unable to retrieve the Fabric goal state', en de laatste heartbeat is hoogstens
# HeartbeatMinutes oud. Elke twijfel telt als ongezond (dan herstelt het net, zodat de pipeline kan lezen). De feiten staan als regels BESLUIT in het bestand.
function Get-AgentVerdict {
    $now = Get-Now
    $reasons = @()
    Add-Net ('== besluit: is de VM-agent gezond? ==') -Force
    Add-Net ('BESLUIT venster: de laatste ' + $script:HealthWindowMinutes + ' minuten tot ' + (Format-Time $now) + '; de laatste heartbeat mag hoogstens ' + $script:HeartbeatMinutes + ' minuten oud zijn') -Force
    $scan = Get-Data -Name 'AgentHealth' -Arguments @($agentLog, $now, $script:HealthWindowMinutes, $script:HealthTailLines)
    if (-not $scan.Ok) {
        $reasons += ('WaAppAgent.log is niet te lezen (' + $scan.Error + ')')
        Add-Net ('BESLUIT WaAppAgent.log: niet te lezen (' + $scan.Error + ')') -Force
    }
    elseif (-not $scan.Value.Exists) {
        $reasons += 'WaAppAgent.log bestaat niet'
        Add-Net 'BESLUIT WaAppAgent.log: het bestand bestaat niet' -Force
    }
    else {
        $v = $scan.Value
        Add-Net ('BESLUIT WaAppAgent.log: ' + $v.Read + ' regels gelezen (het einde van het bestand), ' + $v.Dated + ' met een tijd, ' + $v.InWindow + ' in het venster') -Force
        Add-Net ('BESLUIT regels met forbidden by its access permissions in het venster: ' + $v.Forbidden) -Force
        Add-Net ('BESLUIT regels met Unable to retrieve the Fabric goal state in het venster: ' + $v.GoalState) -Force
        if ($v.Dated -eq 0) { $reasons += 'geen regel in WaAppAgent.log heeft een tijd die te lezen is' }
        else {
            $newestAge = [int] ($now - $v.Newest).TotalSeconds
            if ($newestAge -lt 0) { $newestAge = 0 }
            Add-Net ('BESLUIT nieuwste regel: ' + (Format-Time $v.Newest) + ' (' + $newestAge + ' seconden oud)') -Force
            if ($newestAge -gt ($script:HealthWindowMinutes * 60)) { $reasons += ('de agent heeft ' + $newestAge + ' seconden niets gelogd (grens ' + $script:HealthWindowMinutes + ' minuten)') }
            if ($v.Forbidden -gt 0) { $reasons += ([string] $v.Forbidden + ' regels met forbidden by its access permissions in de laatste ' + $script:HealthWindowMinutes + ' minuten') }
            if ($v.GoalState -gt 0) { $reasons += ([string] $v.GoalState + ' regels met Unable to retrieve the Fabric goal state in de laatste ' + $script:HealthWindowMinutes + ' minuten') }
            if ($null -eq $v.Heartbeat) { $reasons += 'geen regel met heartbeat in het gelezen deel van WaAppAgent.log' }
            else {
                $heartbeatAge = [int] ($now - $v.Heartbeat).TotalSeconds
                if ($heartbeatAge -lt 0) { $heartbeatAge = 0 }
                Add-Net ('BESLUIT laatste heartbeat: ' + (Format-Time $v.Heartbeat) + ' (' + $heartbeatAge + ' seconden oud)') -Force
                if ($heartbeatAge -gt ($script:HeartbeatMinutes * 60)) { $reasons += ('de laatste heartbeat is ' + $heartbeatAge + ' seconden oud (grens ' + $script:HeartbeatMinutes + ' minuten)') }
            }
        }
    }
    if ($reasons.Count -eq 0) {
        Add-Net 'BESLUIT gezond: de agent logt, de heartbeat is vers en er zijn geen geweigerde verbindingen of mislukte opvragen van de goal state in het venster; de verbinding wordt NIET hersteld' -Force -Max 330
    }
    else {
        Add-Net ('BESLUIT ongezond: ' + ($reasons -join '; ') + '; de standaard voor uitgaand verkeer gaat op Allow') -Force -Max 330
    }
    return @{ Healthy = ($reasons.Count -eq 0) }
}

# Het slot: eerst het besluit, dan alleen bij een ongezonde agent het herstel. Een besluit dat zelf mislukt, is ongezond: dan herstelt het net.
function Complete-Net {
    $healthy = $false
    try { $healthy = [bool] (Get-AgentVerdict).Healthy }
    catch {
        Add-Net ('BESLUIT ongezond: het besluit mislukte (' + (Get-ErrorText -ErrorRecord $_) + '); de standaard voor uitgaand verkeer gaat op Allow') -Force -Max 330
        $healthy = $false
    }
    if ($healthy) { Invoke-NoRestore } else { Invoke-Restore }
}

# --- Het script ---

$script:Started = Get-Now
$null = Get-Data -Name 'EnsureDirectory' -Arguments @($root)
if ($RestoreOnly) {
    $done = $false
    if (Test-Path -LiteralPath $outFile) {
        $last = @(Get-Content -LiteralPath $outFile -Tail 1 -ErrorAction SilentlyContinue)
        if (($last.Count -gt 0) -and ([string] $last[0]).StartsWith('EINDE')) { $done = $true }
    }
    if ($done) {
        Remove-NetTask -Prefix 'OPRUIMEN' -Quiet
        exit 0
    }
    Add-Net '== RISE veiligheidsnet: de tweede taak (neemt alleen het besluit); de eerste taak is niet klaar gekomen ==' -Force
}
else {
    try {
        $since = (Get-Now).AddMinutes(-1 * ($Minutes + 5))
        Add-Net '== RISE veiligheidsnet (alleen een test-VM; de pipeline zette dit neer) =='
        Add-Net ('TIJD nu ' + (Format-Time (Get-Now)) + '; het net ging af ' + $Minutes + ' minuten na de installatie; gebeurtenissen van de laatste ' + ($Minutes + 5) + ' minuten')
        Add-ProfileLine
        Add-RuleLine
        Add-SidTypeLine
        Add-BlockedLine -Since $since
        Add-AppLockerLine -Since $since
        Add-ServiceLine
        Add-AgentLogLine
        Add-ApplyProfileLine
        Add-FirstBootLine
        Add-RiseLogLine
    }
    catch {
        Add-Net ('FOUT in het veiligheidsnet: ' + (Get-ErrorText -ErrorRecord $_)) -Force
    }
}
Complete-Net
Write-Output ('veiligheidsnet: ' + $script:Count + ' regels in ' + $outFile)
exit 0
