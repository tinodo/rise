Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Het veiligheidsnet van een test-VM (SafetyNet.ps1) en de drie scripts eromheen (Install-, Disarm- en Read-SafetyNet.ps1), zoals Run Command en de geplande taak ze op de
# VM draaien: Windows PowerShell 5.1, met nepbronnen ($RiseSafetyNetProviders) en een nepmap in plaats van C:\RISE\state. Er verandert niets aan deze machine: het herstel
# (Set-NetFirewallProfile), de taken en de auditinstelling zijn nepbronnen die alleen opschrijven wat ze zouden doen. De proeven met de echte bronnen (alleen lezen) staan hier
# waar dat veilig is (Disarm en Read op een tijdelijke map, een taak die niet bestaat) en in de live-test op de runner. De gegevens zijn gemaakt: de GUID's zijn synthetisch en
# wat een profielmap, een SID of een e-mailadres lijkt, wordt hier opgebouwd, zodat geen bestand in de repository zoiets bevat.

$runcommand = Join-Path (Get-ImageRoot) 'build\runcommand'
$netScript = Join-Path $runcommand 'SafetyNet.ps1'
$installScript = Join-Path $runcommand 'Install-SafetyNet.ps1'
$disarmScript = Join-Path $runcommand 'Disarm-SafetyNet.ps1'
$readScript = Join-Path $runcommand 'Read-SafetyNet.ps1'
$allScripts = @($netScript, $installScript, $disarmScript, $readScript)
$windowsPowerShell = (Get-Command powershell.exe -ErrorAction SilentlyContinue)

$guid = '00000000-0000-0000-0000-000000000401'
$mail = 'jan.jansen' + '@' + 'example.com'
$userFolder = 'C:\' + 'Users\' + 'jan.jansen' + '\AppData'
$sid = 'S-1-5-' + '21-1111111111-2222222222-3333333333-1001'

# De nepbronnen van SafetyNet.ps1 als tekst, zodat dezelfde bronnen ook in een kindproces in Constrained Language Mode draaien. $Record is een hashtable van de test.
$netProviderText = @'
$RiseSafetyNetProviders = @{
    Now = { ([datetime] '2026-12-24T09:12:00Z').AddSeconds([int] $Record.Tick) }
    EnsureDirectory = { param($Path) if (-not (Test-Path -LiteralPath $Path)) { New-Item -ItemType Directory -Force -Path $Path | Out-Null } }
    Profiles = {
        $out = 'Block'
        if ($Record.Allowed) { $out = 'Allow' }
        @(@{ Name = 'Domain'; Enabled = 'True'; In = 'Block'; Out = $out }, @{ Name = 'Private'; Enabled = 'True'; In = 'Block'; Out = $out }, @{ Name = 'Public'; Enabled = 'True'; In = 'Block'; Out = $out })
    }
    RuleCounts = { @{ Total = 41; All = 52; Groups = @(@{ Name = 'Inbound, Allow'; Count = 2 }, @{ Name = 'Outbound, Allow'; Count = 37 }, @{ Name = 'Outbound, Block'; Count = 2 }); RiseTotal = 14; RiseEnabled = 12 } }
    SidType = {
        param($Name)
        if ($Name -eq 'WindowsAzureGuestAgent' -or $Name -eq 'RdAgent') { return @{ Code = 0; Lines = @('[SC] QueryServiceConfig2 SUCCESS', '', ('SERVICE_NAME: ' + $Name), '        SERVICE_SID_TYPE:  NONE') } }
        if ($Name -eq 'TermService') { return @{ Code = 0; Lines = @('[SC] QueryServiceConfig2 SUCCESS', '', 'SERVICE_NAME: TermService', '        SERVICE_SID_TYPE:  UNRESTRICTED') } }
        @{ Code = 1060; Lines = @('[SC] OpenService FAILED 1060:', '', 'The specified service does not exist as an installed service.') }
    }
    AgentLogScan = {
        param($Path)
        @{ Exists = $true; Bytes = 2048000; Lines = 9100; Forbidden = 7; LastForbidden = '[00000010] [12/24/2026 09:08:59.12] [ERROR] An attempt was made to access a socket in a way forbidden by its access permissions 168.63.129.16:80 GUIDHERE'
            Heartbeat = 31; LastHeartbeat = '[00000011] [12/24/2026 09:03:01.55] [INFO] Heartbeat: sent'; Note = '' }
    }
    AgentHealth = {
        param($Path, $Now, $WindowMinutes, $TailLines)
        $Record.Calls = $Record.Calls + 'AgentHealth'
        $mode = 'forbidden'
        if ($Record.ContainsKey('Health')) { $mode = [string] $Record['Health'] }
        if ($mode -eq 'throws') { throw 'WaAppAgent.log kapot' }
        if ($mode -eq 'missing') { return @{ Exists = $false } }
        $h = @{ Exists = $true; Read = 4000; Dated = 3990; InWindow = 41; Forbidden = 0; GoalState = 0; Newest = $Now.AddSeconds(-3); Heartbeat = $Now.AddSeconds(-40) }
        if ($mode -eq 'forbidden') { $h.Forbidden = 7 }
        if ($mode -eq 'goal') { $h.GoalState = 2 }
        if ($mode -eq 'silent') { $h.Newest = $Now.AddMinutes(-10); $h.InWindow = 0 }
        if ($mode -eq 'stale') { $h.Heartbeat = $Now.AddMinutes(-9) }
        if ($mode -eq 'noheartbeat') { $h.Heartbeat = $null }
        if ($mode -eq 'undated') { $h.Dated = 0; $h.Newest = $null; $h.Heartbeat = $null }
        $h
    }
    NamedRule = {
        param($Name)
        if ($Name -eq 'rise-azure-https-guest-agent') { return @{ Found = $false } }
        if ($Name -eq 'rise-imds-guest-agent') { return @{ Found = $true; Enabled = 'False'; Action = 'Allow'; Direction = 'Outbound'; Service = 'WindowsAzureGuestAgent' } }
        if ($Name -eq 'rise-wireserver-rdagent') { return @{ Found = $true; Enabled = 'True'; Action = 'Allow'; Direction = 'Outbound'; Service = '' } }
        @{ Found = $true; Enabled = 'True'; Action = 'Allow'; Direction = 'Outbound'; Service = 'WindowsAzureGuestAgent' }
    }
    Events = {
        param($Log, $Ids, $Since, $Max)
        $Record.Calls = $Record.Calls + ('Events ' + $Log + ' ' + ($Ids -join ','))
        $app = '\device\harddiskvolume3\windows\system32\svchost.exe'
        if ($Log -eq 'Security') {
            $blocked = @()
            if ($Record.ManyBlocked) {
                for ($i = 1; $i -le 40; $i++) { $blocked += @{ Time = [datetime] '2026-12-24T09:10:00Z'; Id = 5157; Props = @('1234', $app, '%%14593', '10.0.0.4', '49152', ('10.1.1.' + $i), '443', '6', '12345', '%%14610', '48'); Message = 'blocked' } }
                return $blocked
            }
            for ($i = 1; $i -le 3; $i++) { $blocked += @{ Time = [datetime] '2026-12-24T09:10:00Z'; Id = 5157; Props = @('1234', $app, '%%14593', '10.0.0.4', '49152', '168.63.129.16', '80', '6', '12345', '%%14610', '48'); Message = 'The Windows Filtering Platform has blocked a connection.' } }
            $blocked += @{ Time = [datetime] '2026-12-24T09:09:00Z'; Id = 5157; Props = @('1234', $app, '%%14593', '10.0.0.4', '49153', '169.254.169.254', '80', '6', '12346', '%%14610', '48'); Message = 'm' }
            $blocked += @{ Time = [datetime] '2026-12-24T09:08:00Z'; Id = 5157; Props = @('77', '\device\harddiskvolume3\users\jan.jansen\appdata\x.exe', '%%14593', '10.0.0.4', '49154', '203.0.113.7', '443', '17', '12345', '%%14610', '48'); Message = 'm' }
            $blocked += @{ Time = [datetime] '2026-12-24T09:07:00Z'; Id = 5157; Props = @('78', '\device\harddiskvolume3\programdata\GUIDHERE\y.exe', '%%14592', '10.0.0.4', '49155', '203.0.113.8', '445', '99', '12347', '%%14609', '44'); Message = 'm' }
            $blocked += @{ Time = [datetime] '2026-12-24T09:06:00Z'; Id = 5157; Props = @('1'); Message = 'The Windows Filtering Platform has blocked a connection. Application Name: \device\x\z.exe Direction: Outbound Destination Address: 203.0.113.9 Destination Port: 53 Protocol: 6 Filter Run-Time ID: 777' }
            return $blocked
        }
        if ($Log -like '*EXE and DLL') {
            return @(
                @{ Time = [datetime] '2026-12-24T09:10:00Z'; Id = 8003; Props = @(); Message = '%OSDRIVE%\USERS\PUBLIC\TOOL.EXE was allowed to run but would have been prevented from running if the AppLocker policy were enforced.' },
                @{ Time = [datetime] '2026-12-24T09:10:01Z'; Id = 8003; Props = @(); Message = '%OSDRIVE%\USERS\PUBLIC\TOOL.EXE was allowed to run but would have been prevented from running if the AppLocker policy were enforced.' },
                @{ Time = [datetime] '2026-12-24T09:10:02Z'; Id = 8004; Props = @(); Message = '%OSDRIVE%\TEMP\BLOCKED.EXE was prevented from running.' }
            )
        }
        if ($Log -like '*MSI and Script') {
            return @(@{ Time = [datetime] '2026-12-24T09:10:03Z'; Id = 8006; Props = @(); Message = 'C:\RISE\STATE\SAFETYNET.PS1 was allowed to run but would have been prevented from running if the AppLocker policy were enforced.' })
        }
        @()
    }
    Service = {
        param($Name)
        if ($Name -eq 'AppIDSvc') { return @{ Name = $Name; Found = $false } }
        @{ Name = $Name; Found = $true; Status = 'Running'; StartType = 'Automatic' }
    }
    PathExists = { param($Path) $true }
    LogTail = {
        param($Path, $Count)
        if ($Path -like '*apply-profile.log') {
            $a = @()
            for ($i = 1; $i -le 30; $i++) { $a += ('2026-12-24T09:07:' + ('{0:D2}' -f $i) + 'Z apply-profile regel ' + $i) }
            $a += '2026-12-24T09:08:00Z firewall toegepast: 41 stappen'
            $a += '2026-12-24T09:08:30Z stap firewall mislukt: regel rise-test-1'
            $a += '2026-12-24T09:08:45Z firewall toegepast: 41 stappen (tweede poging)'
            return $a
        }
        $r = @()
        for ($i = 1; $i -le $Count; $i++) { $r += ('2026-12-24T09:11:' + ('{0:D2}' -f $i) + 'Z regel ' + $i + ' id GUIDHERE mail MAILHERE') }
        $r
    }
    RiseFiles = {
        param($Path)
        @{ Exists = $true; Items = @(
                @{ Name = 'first-boot.log'; Bytes = 900; Time = [datetime] '2026-12-24T09:11:00Z'; Path = 'p1' },
                @{ Name = 'apply-profile.log'; Bytes = 700; Time = [datetime] '2026-12-24T09:10:00Z'; Path = 'p2' },
                @{ Name = 'a.log'; Bytes = 10; Time = [datetime] '2026-12-24T09:09:00Z'; Path = 'p3' },
                @{ Name = 'b.log'; Bytes = 10; Time = [datetime] '2026-12-24T09:08:00Z'; Path = 'p4' }) }
    }
    StateFile = {
        param($Path)
        @{ Exists = $true; Fields = @{ Result = 'failed'; Failure = 'apply-profile-failed'; Attempts = '1'; Pending = 'False' }; Problem = ''
            Steps = @(@{ Name = 'entra-join'; Status = 'success'; Code = 'joined'; Time = '2026-12-24T09:05:00Z' }, @{ Name = 'apply-profile'; Status = 'failed'; Code = 'apply-profile-failed'; Time = '2026-12-24T09:09:00Z' }) }
    }
    SetOutboundAllow = {
        $Record.Calls = $Record.Calls + 'SetOutboundAllow'
        if ($Record.SetFails) { throw 'Set-NetFirewallProfile kapot' }
        $Record.Allowed = $true
    }
    RemoveTask = { param($Name) $Record.Removed = $Record.Removed + $Name; 'verwijderd' }
    ProfilesNetsh = { $Record.Calls = $Record.Calls + 'ProfilesNetsh'; throw 'terugval ProfilesNetsh niet verwacht' }
    SetOutboundAllowNetsh = { param($Inbound) $Record.Calls = $Record.Calls + 'SetOutboundAllowNetsh'; throw 'terugval SetOutboundAllowNetsh niet verwacht' }
    RemoveTaskSchtasks = { param($Name) $Record.Calls = $Record.Calls + ('RemoveTaskSchtasks ' + $Name); throw 'terugval RemoveTaskSchtasks niet verwacht' }
    RulesRegistry = { $Record.Calls = $Record.Calls + 'RulesRegistry'; throw 'terugval RulesRegistry niet verwacht' }
}
'@

# Zet $RiseSafetyNetProviders in de aanroeper, met de nepbronnen van $netProviderText en de GUID en het e-mailadres uit de test op de plaats van de plaatsaanduidingen.
function New-NetProvider {
    param([hashtable] $Override = @{})
    $text = $netProviderText.Replace('GUIDHERE', $guid).Replace('MAILHERE', $mail)
    $block = [scriptblock]::Create($text + "`n`$RiseSafetyNetProviders")
    $providers = & $block
    foreach ($key in $Override.Keys) { $providers[$key] = $Override[$key] }
    return $providers
}

function Invoke-Net {
    param([hashtable] $Override = @{}, [hashtable] $RecordInit = @{}, [int] $Minutes = 12, [switch] $RestoreOnly, [string] $Seed = '')
    $work = New-TestWorkspace
    try {
        $Record = @{ Allowed = $false; Calls = @(); Removed = @(); Tick = 0; ManyBlocked = $false; SetFails = $false }
        foreach ($key in $RecordInit.Keys) { $Record[$key] = $RecordInit[$key] }
        $RiseSafetyNetRoot = Join-Path $work 'state'
        New-Item -ItemType Directory -Force -Path $RiseSafetyNetRoot | Out-Null
        if ($Seed) { [IO.File]::WriteAllText((Join-Path $RiseSafetyNetRoot 'safetynet.txt'), $Seed, (New-Object System.Text.UTF8Encoding($false))) }
        $RiseSafetyNetRiseRoot = Join-Path $work 'rise'
        $RiseSafetyNetAgentLog = Join-Path $work 'WaAppAgent.log'
        $RiseSafetyNetProviders = New-NetProvider -Override $Override
        if ($RestoreOnly) { $output = @(& $netScript -Minutes $Minutes -RestoreOnly) } else { $output = @(& $netScript -Minutes $Minutes) }
        $file = Join-Path $RiseSafetyNetRoot 'safetynet.txt'
        $lines = @()
        if (Test-Path -LiteralPath $file) { $lines = @(Get-Content -LiteralPath $file) }
        $bytes = @()
        if (Test-Path -LiteralPath $file) { $bytes = [IO.File]::ReadAllBytes($file) }
        return [pscustomobject]@{ Output = $output; Lines = $lines; Text = ($lines -join "`n"); Record = $Record; Bytes = $bytes }
    }
    finally { Remove-TestWorkspace -Path $work }
}

function Get-LineIndex {
    param([string[]] $Lines, [string] $Pattern)
    for ($i = 0; $i -lt $Lines.Count; $i++) { if ($Lines[$i] -match $Pattern) { return $i } }
    return -1
}

Invoke-ImageTest -Name 'Scripts van het veiligheidsnet: alleen ASCII, LF, geen regel met @ of -, geen constructie die Constrained Language Mode blokkeert, en het net past in een here-string' -Action {
    # De controle op mislukte verbindingen gaat op GUID, niet op naam: de naam is per taal anders (Install- en Disarm-SafetyNet.ps1).
    foreach ($file in $installScript, $disarmScript) {
        $source = [IO.File]::ReadAllText($file)
        Assert-True ($source.Contains('{0CCE9226-69AE-11D9-BED3-505054503030}')) "$(Split-Path -Leaf $file) noemt de GUID van de subcategorie Filtering Platform Connection"
        Assert-True ($source -match '"/subcategory:\$subcategoryGuid"') "$(Split-Path -Leaf $file) geeft auditpol de GUID mee"
        Assert-True ($source -notmatch '/subcategory:\$subcategory[^G]') "$(Split-Path -Leaf $file) geeft auditpol de naam van de subcategorie niet mee"
    }
    foreach ($file in $allScripts) {
        $name = Split-Path -Leaf $file
        $bytes = [IO.File]::ReadAllBytes($file)
        Assert-Equal 0 @($bytes | Where-Object { $_ -gt 127 }).Count "$name bevat alleen ASCII"
        Assert-Equal 0 @($bytes | Where-Object { $_ -eq 13 }).Count "$name heeft LF als regeleinde"
        Assert-Equal 0 @(Get-Content -LiteralPath $file | Where-Object { $_ -match '^[@-]' }).Count "$name heeft geen regel die met @ of - begint (az --scripts @bestand)"
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref] $tokens, [ref] $errors)
        Assert-Equal 0 $errors.Count "$name parst zonder fouten ($(@($errors | ForEach-Object { $_.Message }) -join '; '))"
        $allowedTypes = @('regex', 'string', 'int', 'int64', 'bool', 'datetime', 'scriptblock', 'switch', 'object[]')
        $types = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.TypeExpressionAst] -or $node -is [System.Management.Automation.Language.TypeConstraintAst] }, $true) | ForEach-Object { $_.TypeName.Name })
        foreach ($type in @($types | Select-Object -Unique)) {
            Assert-True ($allowedTypes -contains $type.ToLowerInvariant()) "$name gebruikt het type [$type], dat niet in Constrained Language Mode hoort"
        }
        $calls = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Static }, $true) | ForEach-Object { $_.Expression.TypeName.Name.ToLowerInvariant() + '::' + $_.Member.Value })
        foreach ($call in @($calls | Select-Object -Unique)) {
            Assert-True ($call -match '^(regex|string)::') "$name roept alleen statische methoden van [regex] en [string] aan: $call"
        }
        $source = (@(Get-Content -LiteralPath $file | Where-Object { $_ -notmatch '^\s*#' }) -join "`n")
        Assert-True ($source -notmatch 'New-Object|Add-Type|\.PSObject|Generic\.List|\[math\]|\[pscustomobject\]') "$name gebruikt geen New-Object, Add-Type, PSObject, generieke lijsten, [math] of [pscustomobject]"
        $header = (@(Get-Content -LiteralPath $file | Select-Object -First 3) -join ' ')
        Assert-True ($header -match '^# ') "$name begint met een toelichting"
    }
    # De installatie schrijft het net uit een here-string met enkele aanhalingstekens: een regel die met '@ begint, zou hem afsluiten.
    Assert-Equal 0 @(Get-Content -LiteralPath $netScript | Where-Object { $_ -match "^'@" }).Count 'SafetyNet.ps1 heeft geen regel die met ''@ begint'
}

Invoke-ImageTest -Name 'SafetyNet.ps1: het bestand heeft alle delen in volgorde, groepeert op programma, adres en poort, maskeert en herstelt pas daarna de verbinding' -Action {
    $run = Invoke-Net
    $text = $run.Text
    $order = @('== RISE veiligheidsnet', '== firewallprofielen', '== firewallregels', '== type service-SID', '== Security 5157', '== AppLocker', '== diensten', '== WaAppAgent.log', '== C:\\RISE\\logs\\apply-profile.log', '== de staat van de eerste start', '== de logboeken van RISE', '== besluit: is de VM-agent gezond\?', '== herstel van de verbinding', '^EINDE veiligheidsnet')
    $previous = -1
    foreach ($pattern in $order) {
        $index = Get-LineIndex -Lines $run.Lines -Pattern $pattern
        Assert-True ($index -gt $previous) "het deel $pattern staat er, na het vorige (regel $index na $previous)"
        $previous = $index
    }
    Assert-True ($text.Contains('PROFIEL Domain: Enabled=True; DefaultInboundAction=Block; DefaultOutboundAction=Block')) 'de profielen voor het herstel: uitgaand Block'
    Assert-True ($text.Contains('REGELS in de ActiveStore: 52 in totaal, 41 ingeschakeld') -and $text.Contains('REGELS ingeschakeld Outbound, Allow: 37')) 'het aantal regels per richting en actie'
    Assert-True ($text.Contains('REGELS rise-*: 14 in de ActiveStore, 12 ingeschakeld')) 'het aantal regels rise-*'
    Assert-True ($text.Contains('SIDTYPE WindowsAzureGuestAgent: NONE') -and $text.Contains('SIDTYPE RdAgent: NONE')) 'het type service-SID van de VM-agent: NONE'
    Assert-True ($text.Contains('SIDTYPE TermService: UNRESTRICTED')) 'een ander type'
    Assert-True ($text.Contains('SIDTYPE RDAgentBootLoader: geen type gelezen (afsluitcode 1060): [SC] OpenService FAILED 1060:')) 'een dienst die niet bestaat: de reden'
    Assert-True ($text.Contains('REGEL rise-wireserver-guest-agent: bestaat; Enabled=True; Outbound Allow; service WindowsAzureGuestAgent')) 'een regel van de VM-agent met zijn service'
    Assert-True ($text.Contains('REGEL rise-imds-guest-agent: bestaat; Enabled=False; Outbound Allow; service WindowsAzureGuestAgent')) 'een uitgezette regel'
    Assert-True ($text.Contains('REGEL rise-wireserver-rdagent: bestaat; Enabled=True; Outbound Allow; service (geen binding gelezen)')) 'een regel zonder gelezen binding'
    Assert-True ($text.Contains('REGEL rise-azure-https-guest-agent: ONTBREEKT in de ActiveStore')) 'een regel die ontbreekt'
    Assert-True ($text.Contains('BLOKKADES 7 gebeurtenissen')) 'het aantal gebeurtenissen 5157'
    Assert-True ($text.Contains('gegroepeerd op programma, adres, poort, protocol en filter')) 'de titel noemt wat er gegroepeerd wordt'
    Assert-True ($text.Contains('BLOKKADE 3x uit \device\harddiskvolume3\windows\system32\svchost.exe -> 168.63.129.16:80 TCP filter 12345')) 'gegroepeerd op richting, programma, adres, poort, protocol en filter, met het aantal'
    Assert-True ($text.Contains('BLOKKADE 1x uit \device\harddiskvolume3\windows\system32\svchost.exe -> 169.254.169.254:80 TCP filter 12346')) 'een ander adres en filter is een eigen groep'
    Assert-True ($text.Contains('203.0.113.7:443 UDP filter 12345')) 'protocol 17 is UDP'
    Assert-True ($text.Contains('BLOKKADE 1x in ') -and $text.Contains('203.0.113.8:445 protocol 99 filter 12347')) 'de richting in en een protocol dat geen naam heeft'
    Assert-True ($text.Contains('BLOKKADE 1x uit \device\x\z.exe -> 203.0.113.9:53 TCP filter 777')) 'zonder eigenschappen leest het de tekst van de melding, ook het protocol en het filter'
    Assert-True ($text.Contains('VOORBEELD nieuwste 5157: The Windows Filtering Platform has blocked a connection.')) 'een voorbeeld van de melding, voor als de volgorde van de eigenschappen anders blijkt'
    Assert-True ($text.Contains('APPLOCKER 4 gebeurtenissen') -and $text.Contains('APPLOCKER 2x EXE/DLL 8003 %OSDRIVE%\USERS\PUBLIC\TOOL.EXE')) 'AppLocker gegroepeerd op bestandspad'
    Assert-True ($text.Contains('APPLOCKER 1x EXE/DLL 8004 %OSDRIVE%\TEMP\BLOCKED.EXE') -and $text.Contains('APPLOCKER 1x MSI/Script 8006 C:\RISE\STATE\SAFETYNET.PS1')) 'ook 8004 en het script'
    foreach ($service in 'WindowsAzureGuestAgent', 'RdAgent', 'Dnscache', 'Dhcp') { Assert-True ($text.Contains("DIENST ${service}: Running / starttype Automatic")) "de dienst $service" }
    Assert-True ($text.Contains('DIENST AppIDSvc: bestaat niet')) 'een dienst die ontbreekt'
    Assert-True ($text.Contains('WAAPPAGENT doorzocht: 2048000 bytes, 9100 regels')) 'WaAppAgent.log doorzocht'
    Assert-True ($text.Contains('WAAPPAGENT regels met forbidden by its access permissions: 7')) 'het aantal regels met forbidden by its access permissions'
    Assert-True ($text.Contains('WAAPPAGENT laatste daarvan: [00000010] [12/24/2026 09:08:59.12] [ERROR] An attempt was made to access a socket in a way forbidden by its access permissions 168.63.129.16:80 <id>')) 'de laatste daarvan, gemaskeerd'
    Assert-True ($text.Contains('WAAPPAGENT regels met heartbeat: 31') -and $text.Contains('WAAPPAGENT laatste heartbeat: [00000011] [12/24/2026 09:03:01.55] [INFO] Heartbeat: sent')) 'de laatste heartbeat'
    Assert-True ($text.Contains('WAAPPAGENT: de laatste 40 regels')) 'de laatste 40 regels van WaAppAgent.log'
    Assert-True ($text.Contains('APPLY-PROFILE 33 regels gelezen (hoogstens de laatste 400)')) 'apply-profile.log gelezen'
    Assert-True ($text.Contains('APPLY-PROFILE firewall toegepast: 2 keer; laatste: 2026-12-24T09:08:45Z firewall toegepast: 41 stappen (tweede poging)')) 'firewall toegepast, met het aantal en de laatste regel'
    Assert-True ($text.Contains('APPLY-PROFILE stap firewall mislukt: 1 keer; laatste: 2026-12-24T09:08:30Z stap firewall mislukt: regel rise-test-1')) 'stap firewall mislukt, met het aantal en de laatste regel'
    Assert-True ($text.Contains('APPLY-PROFILE het laatst gemelde is: firewall toegepast')) 'welke van de twee het laatst kwam'
    Assert-True ($text.Contains('APPLY-PROFILE de laatste 25 regels:') -and $text.Contains('| 2026-12-24T09:07:30Z apply-profile regel 30')) 'de laatste 25 regels'
    Assert-True ($run.Lines -notcontains '| 2026-12-24T09:07:05Z apply-profile regel 5') 'alleen de laatste 25 van de 33 regels'
    Assert-True ($text.Contains('EERSTE START result=failed; failure=apply-profile-failed; attempts=1; pendingReboot=False')) 'de staat van de eerste start'
    Assert-True ($text.Contains('EERSTE START stap apply-profile=failed (apply-profile-failed) 2026-12-24T09:09:00Z')) 'de stappen'
    Assert-True ($text.Contains('LOGBOEK first-boot.log: 900 bytes') -and $text.Contains('LOGBOEK apply-profile.log: 700 bytes')) 'de nieuwste logboeken'
    Assert-True (-not $text.Contains('LOGBOEK b.log')) 'hoogstens de drie nieuwste logboeken'
    Assert-Equal 3 @($run.Lines | Where-Object { $_ -match '^\| 2026-12-24T09:11:12Z regel 12 ' }).Count 'de laatste 12 regels van de twee andere logboeken van RISE (apply-profile.log heeft zijn eigen deel) en de regels van het logboek van de VM-agent (40)'
    # Het besluit (de agent is ongezond: 7 regels met forbidden by its access permissions in het venster) staat voor het herstel, met de feiten.
    Assert-True ($text.Contains('BESLUIT venster: de laatste 3 minuten tot 2026-12-24 09:12:00Z; de laatste heartbeat mag hoogstens 5 minuten oud zijn')) 'het venster van het besluit'
    Assert-True ($text.Contains('BESLUIT WaAppAgent.log: 4000 regels gelezen (het einde van het bestand), 3990 met een tijd, 41 in het venster')) 'wat er gelezen is'
    Assert-True ($text.Contains('BESLUIT regels met forbidden by its access permissions in het venster: 7') -and $text.Contains('BESLUIT regels met Unable to retrieve the Fabric goal state in het venster: 0')) 'de twee tellingen'
    Assert-True ($text.Contains('BESLUIT nieuwste regel: 2026-12-24 09:11:57Z (3 seconden oud)') -and $text.Contains('BESLUIT laatste heartbeat: 2026-12-24 09:11:20Z (40 seconden oud)')) 'de leeftijd van de nieuwste regel en van de heartbeat'
    Assert-True ($text.Contains('BESLUIT ongezond: 7 regels met forbidden by its access permissions in de laatste 3 minuten; de standaard voor uitgaand verkeer gaat op Allow')) 'het besluit: ongezond, met de reden'
    Assert-True ((Get-LineIndex -Lines $run.Lines -Pattern '^BESLUIT ongezond: ') -lt (Get-LineIndex -Lines $run.Lines -Pattern '^HERSTEL Set-NetFirewallProfile')) 'het besluit komt voor het herstel'
    Assert-Equal 0 @($run.Lines | Where-Object { $_ -match '^(GEEN HERSTEL|OPRUIMEN) ' }).Count 'en er staan geen regels van een net dat niets deed'
    # Het herstel: een keer, alleen de standaard voor uitgaand, na alle delen, met een lezing ervoor en erna, en beide taken weg.
    Assert-Equal 1 @($run.Record.Calls | Where-Object { $_ -eq 'SetOutboundAllow' }).Count 'het herstel draait een keer'
    Assert-Equal 'RISE-TestSafetyNet,RISE-TestSafetyNet-Restore' ($run.Record.Removed -join ',') 'beide taken zijn weggehaald'
    Assert-True ($text.Contains('HERSTEL voor: Domain=Block, Private=Block, Public=Block')) 'de lezing voor het herstel'
    Assert-True ($text.Contains('HERSTEL Set-NetFirewallProfile -Profile Domain,Private,Public -DefaultOutboundAction Allow: gelukt')) 'het herstel is genoteerd'
    Assert-True ($text.Contains('HERSTEL erna: Domain=Allow, Private=Allow, Public=Allow')) 'de lezing erna'
    Assert-True ($text.Contains('HERSTEL taak RISE-TestSafetyNet: verwijderd') -and $text.Contains('HERSTEL taak RISE-TestSafetyNet-Restore: verwijderd')) 'de taken zijn genoteerd'
    $lastData = Get-LineIndex -Lines $run.Lines -Pattern '^LOGBOEK apply-profile.log'
    $setIndex = Get-LineIndex -Lines $run.Lines -Pattern '^HERSTEL Set-NetFirewallProfile'
    Assert-True ($setIndex -gt $lastData) 'het herstel komt na alle gegevens'
    # De vensters van de gebeurtenissen: N + 5 minuten.
    Assert-True ($text.Contains('gebeurtenissen van de laatste 17 minuten')) 'het venster is N + 5 minuten'
    # Er gaat niets naar de uitvoer behalve een slotregel: functies die een waarde teruggeven schrijven regels in het bestand en een melding in de uitvoer zou hun waarde vervuilen.
    Assert-Equal 1 @($run.Output).Count 'de uitvoer van het script is alleen de slotregel'
    Assert-True (@($run.Output)[0] -match '^veiligheidsnet: \d+ regels in ') 'met het aantal regels'
    Assert-Equal 0 @($run.Bytes | Where-Object { $_ -gt 127 }).Count 'alleen ASCII'
    Assert-True (@($run.Lines | Where-Object { $_.Length -gt 180 }).Count -eq 0) 'elke regel hoogstens 180 tekens'
    foreach ($secret in $guid, $mail, 'jan.jansen') { Assert-True (-not $text.Contains($secret)) "niet in het bestand: $($secret.Substring(0, [Math]::Min(6, $secret.Length)))" }
    Assert-True ($text.Contains('\users\<user>\appdata\x.exe')) 'de map van een gebruiker is gemaskeerd'
    Assert-True ($text.Contains('<id>') -and $text.Contains('<upn>')) 'de plaatsaanduidingen voor een ID en een e-mailadres'
}

Invoke-ImageTest -Name 'SafetyNet.ps1: een groep telt hoogstens 25 regels en wat meer dan de regelgrens is, wordt afgekapt zonder het herstel te missen' -Action {
    $many = Invoke-Net -RecordInit @{ ManyBlocked = $true }
    Assert-Equal 25 @($many.Lines | Where-Object { $_ -match '^BLOKKADE \d+x ' }).Count 'de 25 grootste groepen van 40'
    Assert-True ($many.Text.Contains('BLOKKADES 40 gebeurtenissen')) 'het totaal blijft 40'
    $long = Invoke-Net -Override @{ LogTail = { param($Path, $Count) @(1..400 | ForEach-Object { 'regel ' + $_ }) } }
    Assert-Equal 1 @($long.Lines | Where-Object { $_ -match '^\.\.\. afgekapt: de grens van 260 regels is bereikt' }).Count 'een melding over de regelgrens, een keer'
    Assert-True ($long.Lines.Count -le 290) "het bestand blijft klein ($($long.Lines.Count) regels)"
    Assert-True ($long.Text.Contains('HERSTEL Set-NetFirewallProfile -Profile Domain,Private,Public -DefaultOutboundAction Allow: gelukt') -and $long.Lines[$long.Lines.Count - 1].StartsWith('EINDE veiligheidsnet')) 'het herstel en het einde staan er toch'
}

Invoke-ImageTest -Name 'SafetyNet.ps1: een bron die faalt breekt niets af, een tijdsbudget dat op is slaat de zware delen over, en het herstel draait altijd' -Action {
    $broken = Invoke-Net -Override @{
        Profiles = { throw 'profielen kapot' }
        ProfilesNetsh = { throw 'netsh kapot' }
        RuleCounts = { throw 'regels kapot' }
        RulesRegistry = { throw 'register kapot' }
        Events = { param($Log, $Ids, $Since, $Max) throw 'logboek kapot' }
        Service = { param($Name) throw 'diensten kapot' }
        StateFile = { param($Path) throw 'staat kapot' }
    }
    foreach ($pattern in 'PROFIELEN: netsh advfirewall is de terugval, want de cmdlet is niet te lezen \(profielen kapot\)', 'PROFIELEN: niet te lezen \(netsh kapot\)', 'REGELS: het register is de terugval, want de cmdlet is niet te lezen \(regels kapot\)', 'REGELS: ook het register is niet te lezen \(register kapot\)', 'BLOKKADES: niet te lezen \(logboek kapot\)', 'DIENST WindowsAzureGuestAgent: niet te lezen \(diensten kapot\)', 'EERSTE START: niet te lezen \(staat kapot\)', 'HERSTEL erna: niet te lezen \(netsh kapot\)') {
        Assert-True ($broken.Text -match $pattern) "een bron die faalt geeft een regel: $pattern`n$($broken.Text.Substring(0, [Math]::Min(1800, $broken.Text.Length)))"
    }
    Assert-Equal 1 @($broken.Record.Calls | Where-Object { $_ -eq 'SetOutboundAllow' }).Count 'het herstel draait toch'
    Assert-True ($broken.Lines[$broken.Lines.Count - 1].StartsWith('EINDE')) 'het bestand eindigt met EINDE'

    $refused = Invoke-Net -RecordInit @{ SetFails = $true }
    Assert-True ($refused.Text.Contains('HERSTEL Set-NetFirewallProfile MISLUKT: Set-NetFirewallProfile kapot')) 'een herstel dat mislukt staat erin'
    Assert-True ($refused.Text.Contains('HERSTEL NIET GELUKT: minstens een profiel blokkeert uitgaand nog')) 'en dat het profiel nog blokkeert'
    Assert-Equal 'RISE-TestSafetyNet,RISE-TestSafetyNet-Restore' ($refused.Record.Removed -join ',') 'de taken gaan weg, ook als het herstel mislukte'

    # Elke aanroep van de tijd duurt 100 seconden (nep): na het budget van 150 seconden gaat het herstel voor.
    $late = Invoke-Net -RecordInit @{ Tick = 0 } -Override @{ Now = { $Record.Tick = [int] $Record.Tick + 100; ([datetime] '2026-12-24T09:12:00Z').AddSeconds([int] $Record.Tick) } }
    Assert-True ($late.Text -match 'SECTIE .* overgeslagen: de tijd voor het verzamelen \(150 seconden\) is op; het herstel gaat voor') 'een deel dat te laat komt, wordt overgeslagen'
    Assert-True ($late.Text.Contains('-DefaultOutboundAction Allow: gelukt')) 'het herstel draait'
}

Invoke-ImageTest -Name 'SafetyNet.ps1 zonder NetSecurity en ScheduledTasks (Constrained Language Mode): netsh, het register en schtasks.exe zijn de terugval, ook voor het herstel' -Action {
    $registry = {
        @(
            @{ Name = 'rise-wireserver-guest-agent'; Data = 'v2.31|Action=Allow|Active=TRUE|Dir=Out|Protocol=6|RPort=80|RA4=168.63.129.16|Svc=WindowsAzureGuestAgent|Name=rise|' },
            @{ Name = 'rise-wireserver-rdagent'; Data = 'v2.31|Action=Allow|Active=FALSE|Dir=Out|Protocol=6|RPort=80|Svc=RdAgent|Name=rise|' },
            @{ Name = 'rise-edge-sites-1'; Data = 'v2.31|Action=Allow|Active=TRUE|Dir=Out|Protocol=6|RPort=443|Name=rise|' },
            @{ Name = 'CoreNet-DHCP-In'; Data = 'v2.31|Action=Allow|Active=TRUE|Dir=In|Protocol=17|LPort=68|Name=dhcp|' },
            @{ Name = 'Block Telemetry'; Data = 'v2.31|Action=Block|Active=TRUE|Dir=Out|Name=x|' }
        )
    }
    $netsh = {
        $out = 'Block'
        if ($Record.Allowed) { $out = 'Allow' }
        @(@{ Name = 'Domain'; Enabled = 'True'; In = 'BlockInbound'; Out = $out }, @{ Name = 'Private'; Enabled = 'True'; In = 'BlockInboundAlways'; Out = $out }, @{ Name = 'Public'; Enabled = 'False'; In = 'AllowInbound'; Out = $out })
    }
    $override = @{
        Profiles = { throw 'The Get-NetFirewallProfile command was found in the module NetSecurity, but the module could not be loaded.' }
        RuleCounts = { throw 'The Get-NetFirewallRule command was found in the module NetSecurity, but the module could not be loaded.' }
        SetOutboundAllow = { $Record.Calls = $Record.Calls + 'SetOutboundAllow'; throw 'The Set-NetFirewallProfile command was found in the module NetSecurity, but the module could not be loaded.' }
        RemoveTask = { param($Name) throw 'ScheduledTasks laadt niet' }
        ProfilesNetsh = $netsh
        RulesRegistry = $registry
        SetOutboundAllowNetsh = { param($Inbound) $Record.Calls = $Record.Calls + 'SetOutboundAllowNetsh'; $Record.NetshInbound = @($Inbound) -join ','; $Record.Allowed = $true; 'gelukt' }
        RemoveTaskSchtasks = { param($Name) $Record.Removed = $Record.Removed + $Name; 'verwijderd (schtasks.exe)' }
    }
    $run = Invoke-Net -Override $override
    $text = $run.Text
    Assert-True ($text -match 'PROFIELEN: netsh advfirewall is de terugval, want de cmdlet is niet te lezen \(The Get-NetFirewallProfile command was found in the module NetSecurity') 'de reden dat de cmdlet niet laadt staat erin'
    Assert-True ($text.Contains('PROFIEL Domain: Enabled=True; DefaultInboundAction=BlockInbound; DefaultOutboundAction=Block (gelezen met netsh)')) 'de profielen komen van netsh'
    Assert-True ($text.Contains('PROFIEL Public: Enabled=False; DefaultInboundAction=AllowInbound; DefaultOutboundAction=Block (gelezen met netsh)')) 'met het eigen inkomende beleid per profiel'
    Assert-True ($text.Contains('REGELS in de PersistentStore (register; de ActiveStore is niet te lezen): 5 in totaal, 4 actief')) 'de regels komen uit het register'
    Assert-True ($text.Contains('REGELS actief Dir=Out Action=Allow: 2') -and $text.Contains('REGELS actief Dir=In Action=Allow: 1') -and $text.Contains('REGELS actief Dir=Out Action=Block: 1')) 'per richting en actie'
    Assert-True ($text.Contains('REGELS rise-*: 3 in de PersistentStore (register), 2 actief')) 'het aantal regels rise-*'
    Assert-True ($text -match 'REGEL rise-wireserver-guest-agent: bestaat \(register\): v2\.31\|Action=Allow\|Active=TRUE\|Dir=Out\|Protocol=6\|RPort=80\|RA4=168\.63\.129\.16\|Svc=WindowsAzureGuestAgent') 'de regel van de agent met zijn gegevens uit het register'
    Assert-True ($text.Contains('REGEL rise-imds-guest-agent: ONTBREEKT in de PersistentStore (register)')) 'een regel die er niet is'
    Assert-True ($text.Contains('HERSTEL voor: Domain=Block, Private=Block, Public=Block')) 'het herstel leest de profielen met netsh'
    Assert-True ($text -match 'HERSTEL Set-NetFirewallProfile MISLUKT: The Set-NetFirewallProfile command was found in the module NetSecurity') 'de cmdlet mislukte'
    Assert-True ($text.Contains('HERSTEL netsh advfirewall is de terugval')) 'en netsh is de terugval'
    Assert-True ($text.Contains('HERSTEL netsh advfirewall set (domainprofile, privateprofile, publicprofile) firewallpolicy <inkomend zoals het was>,allowoutbound: gelukt')) 'en netsh herstelde'
    Assert-Equal 'BlockInbound,BlockInboundAlways,AllowInbound' $run.Record.NetshInbound 'het inkomende beleid van elk profiel blijft zoals het was'
    Assert-True ($text.Contains('HERSTEL erna: Domain=Allow, Private=Allow, Public=Allow')) 'de lezing erna'
    Assert-True ($text -notmatch 'HERSTEL NIET GELUKT') 'geen melding dat het niet gelukt is'
    Assert-True ($text.Contains('HERSTEL taak RISE-TestSafetyNet: verwijderd (schtasks.exe)') -and $text.Contains('HERSTEL taak RISE-TestSafetyNet-Restore: verwijderd (schtasks.exe)')) 'de taken gaan weg met schtasks.exe'
    Assert-True ($run.Lines[$run.Lines.Count - 1].StartsWith('EINDE veiligheidsnet')) 'het bestand eindigt met EINDE'

    # Mislukt ook netsh, dan staat dat erin en blijft het bestand compleet.
    $override['SetOutboundAllowNetsh'] = { param($Inbound) $Record.Calls = $Record.Calls + 'SetOutboundAllowNetsh'; throw 'netsh advfirewall set mislukte voor domainprofile (afsluitcode 1)' }
    $both = Invoke-Net -Override $override
    Assert-True ($both.Text.Contains('HERSTEL netsh advfirewall set MISLUKT: netsh advfirewall set mislukte voor domainprofile (afsluitcode 1)')) 'het mislukken van netsh staat erin'
    Assert-True ($both.Text.Contains('HERSTEL NIET GELUKT: minstens een profiel blokkeert uitgaand nog')) 'en dat het profiel nog blokkeert'
    Assert-True ($both.Lines[$both.Lines.Count - 1].StartsWith('EINDE veiligheidsnet')) 'het bestand is toch compleet'
}

Invoke-ImageTest -Name 'SafetyNet.ps1 met de echte terugvallen (alleen lezen): netsh en het register geven drie profielen en regels, en het herstel zelf blijft een nepbron' -Action {
    # Alleen de lezende terugvallen zijn echt (de standaardbronnen van het script); de cmdlets zijn uitgezet en het herstel is een nepbron.
    $provider = New-NetProvider -Override @{}
    $provider.Remove('ProfilesNetsh')
    $provider.Remove('RulesRegistry')
    $provider['Profiles'] = { throw 'cmdlet niet gebruikt in deze toets' }
    $provider['RuleCounts'] = { throw 'cmdlet niet gebruikt in deze toets' }
    $work = New-TestWorkspace
    try {
        $Record = @{ Allowed = $false; Calls = @(); Removed = @(); Tick = 0; ManyBlocked = $false; SetFails = $false }
        $RiseSafetyNetRoot = Join-Path $work 'state'
        New-Item -ItemType Directory -Force -Path $RiseSafetyNetRoot | Out-Null
        $RiseSafetyNetRiseRoot = Join-Path $work 'rise'
        $RiseSafetyNetAgentLog = Join-Path $work 'WaAppAgent.log'
        $RiseSafetyNetProviders = $provider
        $null = @(& $netScript -Minutes 12)
        $lines = @(Get-Content -LiteralPath (Join-Path $RiseSafetyNetRoot 'safetynet.txt'))
        $profileLines = @($lines | Where-Object { $_ -match '^PROFIEL ' })
        Assert-Equal 3 $profileLines.Count 'drie profielen van netsh'
        foreach ($line in $profileLines) {
            Assert-True ($line -match '^PROFIEL (Domain|Private|Public): Enabled=(True|False|onbekend); DefaultInboundAction=(Allow|Block)Inbound(Always)?; DefaultOutboundAction=(Allow|Block) \(gelezen met netsh\)$') "een profiel met de woorden van netsh: $line"
        }
        $ruleLine = @($lines | Where-Object { $_ -match '^REGELS in de PersistentStore \(register' })
        Assert-Equal 1 $ruleLine.Count 'de regels komen uit het register'
        Assert-True ($ruleLine[0] -match ': (\d+) in totaal, (\d+) actief$' -and [int] $Matches[1] -gt 0) "het register heeft regels ($($ruleLine[0]))"
        Assert-Equal 4 @($lines | Where-Object { $_ -match '^REGEL rise-(wireserver-guest-agent|wireserver-rdagent|imds-guest-agent|azure-https-guest-agent): ' }).Count 'de vier regels van de agent hebben een regel'
        Assert-True ($lines[$lines.Count - 1].StartsWith('EINDE veiligheidsnet')) 'het bestand is compleet'
        Assert-True (@($lines | Where-Object { $_ -cnotmatch '^[\x20-\x7e]*$' }).Count -eq 0) 'alleen ASCII'
    }
    finally { Remove-TestWorkspace -Path $work }
}

Invoke-ImageTest -Name 'SafetyNet.ps1 -RestoreOnly: de tweede taak doet niets als de eerste klaar is, en neemt anders alsnog het besluit (ongezond herstelt, gezond doet niets)' -Action {
    $done = Invoke-Net -RestoreOnly -Seed "== RISE veiligheidsnet`nEINDE veiligheidsnet 2026-12-24 09:12:00Z`n"
    Assert-Equal 0 @($done.Record.Calls | Where-Object { $_ -eq 'SetOutboundAllow' }).Count 'een klaar bestand: geen herstel'
    Assert-Equal 0 @($done.Record.Calls | Where-Object { $_ -eq 'AgentHealth' }).Count 'en geen besluit'
    Assert-Equal 'RISE-TestSafetyNet,RISE-TestSafetyNet-Restore' ($done.Record.Removed -join ',') 'maar de taken gaan wel weg'
    Assert-Equal 2 $done.Lines.Count 'het bestand blijft zoals het was'

    $partial = Invoke-Net -RestoreOnly -Seed "== RISE veiligheidsnet`nPROFIEL Domain: Enabled=True; DefaultInboundAction=Block; DefaultOutboundAction=Block`n"
    Assert-Equal 1 @($partial.Record.Calls | Where-Object { $_ -eq 'SetOutboundAllow' }).Count 'een bestand zonder EINDE en een ongezonde agent: de verbinding wordt alsnog hersteld'
    Assert-True ($partial.Text.Contains('de tweede taak (neemt alleen het besluit); de eerste taak is niet klaar gekomen')) 'met een regel die zegt waarom'
    Assert-True ($partial.Text.Contains('PROFIEL Domain: Enabled=True') -and $partial.Lines[$partial.Lines.Count - 1].StartsWith('EINDE')) 'wat er al stond blijft, met EINDE erachter'
    Assert-True ($partial.Text.Contains('BESLUIT ongezond: ')) 'met het besluit'
    Assert-Equal 0 @($partial.Record.Calls | Where-Object { $_ -like 'Events *' }).Count 'er wordt niets meer verzameld'

    $none = Invoke-Net -RestoreOnly
    Assert-Equal 1 @($none.Record.Calls | Where-Object { $_ -eq 'SetOutboundAllow' }).Count 'zonder bestand en met een ongezonde agent: ook herstellen'
    Assert-True ($none.Lines[0] -match '^== RISE veiligheidsnet: de tweede taak') 'het bestand begint met de tweede taak'

    # Een gezonde agent: ook de tweede taak laat de firewall met rust.
    $healthy = Invoke-Net -RestoreOnly -RecordInit @{ Health = 'healthy' } -Seed "== RISE veiligheidsnet`nPROFIEL Domain: Enabled=True; DefaultInboundAction=Block; DefaultOutboundAction=Block`n"
    Assert-Equal 0 @($healthy.Record.Calls | Where-Object { $_ -eq 'SetOutboundAllow' }).Count 'de tweede taak herstelt niets als de agent gezond is'
    Assert-True ($healthy.Text.Contains('BESLUIT gezond: ') -and $healthy.Text.Contains('GEEN HERSTEL de standaard voor uitgaand verkeer is niet veranderd') -and $healthy.Lines[$healthy.Lines.Count - 1].StartsWith('EINDE')) 'met het besluit en een slot'
    Assert-Equal 'RISE-TestSafetyNet,RISE-TestSafetyNet-Restore' ($healthy.Record.Removed -join ',') 'en de taken gaan weg'
}

Invoke-ImageTest -Name 'SafetyNet.ps1: het besluit. Een gezonde agent laat de firewall met rust, elke twijfel en elke aanwijzing voor een ongezonde agent herstelt' -Action {
    $healthy = Invoke-Net -RecordInit @{ Health = 'healthy' }
    $text = $healthy.Text
    Assert-True ($text.Contains('BESLUIT gezond: de agent logt, de heartbeat is vers en er zijn geen geweigerde verbindingen of mislukte opvragen van de goal state in het venster; de verbinding wordt NIET hersteld')) 'het besluit: gezond'
    Assert-Equal 0 @($healthy.Record.Calls | Where-Object { $_ -in 'SetOutboundAllow', 'SetOutboundAllowNetsh' }).Count 'de standaard voor uitgaand verkeer is niet aangeraakt'
    Assert-Equal 0 @($healthy.Lines | Where-Object { $_ -match '^HERSTEL ' }).Count 'geen enkele regel HERSTEL'
    Assert-True ($text.Contains('== geen herstel: de agent is gezond ==') -and $text.Contains('GEEN HERSTEL de standaard voor uitgaand verkeer is niet veranderd: het net deed niets aan de firewall')) 'de regels van een net dat niets deed'
    Assert-True ($text.Contains('GEEN HERSTEL profielen nu: Domain=Block, Private=Block, Public=Block')) 'de eindstand: uitgaand blijft Block'
    Assert-Equal 'RISE-TestSafetyNet,RISE-TestSafetyNet-Restore' ($healthy.Record.Removed -join ',') 'alleen de taken gaan weg'
    Assert-True ($text.Contains('OPRUIMEN taak RISE-TestSafetyNet: verwijderd') -and $text.Contains('OPRUIMEN taak RISE-TestSafetyNet-Restore: verwijderd')) 'en dat staat erin'
    Assert-True ($healthy.Lines[$healthy.Lines.Count - 1] -match '^EINDE veiligheidsnet \d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}Z$') 'het bestand eindigt met EINDE'
    Assert-True ((Get-LineIndex -Lines $healthy.Lines -Pattern '^PROFIEL Domain: ') -lt (Get-LineIndex -Lines $healthy.Lines -Pattern '^BESLUIT gezond: ')) 'alle gegevens zijn voor het besluit verzameld'

    $cases = @(
        @{ Health = 'forbidden'; Pattern = 'BESLUIT ongezond: 7 regels met forbidden by its access permissions in de laatste 3 minuten; ' }
        @{ Health = 'goal'; Pattern = 'BESLUIT ongezond: 2 regels met Unable to retrieve the Fabric goal state in de laatste 3 minuten; ' }
        @{ Health = 'silent'; Pattern = 'BESLUIT ongezond: de agent heeft 600 seconden niets gelogd \(grens 3 minuten\)' }
        @{ Health = 'stale'; Pattern = 'BESLUIT ongezond: de laatste heartbeat is 540 seconden oud \(grens 5 minuten\)' }
        @{ Health = 'noheartbeat'; Pattern = 'BESLUIT ongezond: geen regel met heartbeat in het gelezen deel van WaAppAgent.log' }
        @{ Health = 'undated'; Pattern = 'BESLUIT ongezond: geen regel in WaAppAgent.log heeft een tijd die te lezen is' }
        @{ Health = 'missing'; Pattern = 'BESLUIT ongezond: WaAppAgent.log bestaat niet' }
        @{ Health = 'throws'; Pattern = 'BESLUIT ongezond: WaAppAgent.log is niet te lezen \(WaAppAgent.log kapot\)' }
    )
    foreach ($case in $cases) {
        $run = Invoke-Net -RecordInit @{ Health = $case.Health }
        Assert-True ($run.Text -match $case.Pattern) "$($case.Health): het besluit en de reden`n$(@($run.Lines | Where-Object { $_ -like 'BESLUIT*' }) -join "`n")"
        Assert-Equal 1 @($run.Record.Calls | Where-Object { $_ -eq 'SetOutboundAllow' }).Count "$($case.Health): de verbinding is hersteld"
        Assert-True ($run.Text.Contains('HERSTEL Set-NetFirewallProfile -Profile Domain,Private,Public -DefaultOutboundAction Allow: gelukt') -and $run.Text.Contains('; de standaard voor uitgaand verkeer gaat op Allow')) "$($case.Health): met de regels van het herstel"
        Assert-Equal 0 @($run.Lines | Where-Object { $_ -match '^(GEEN HERSTEL|OPRUIMEN) ' }).Count "$($case.Health): zonder regels van een net dat niets deed"
        Assert-True ($run.Lines[$run.Lines.Count - 1].StartsWith('EINDE veiligheidsnet')) "$($case.Health): het bestand eindigt met EINDE"
    }
    # Meer dan een aanwijzing: ze staan alle in een besluit.
    $multi = Invoke-Net -RecordInit @{ Health = 'forbidden' } -Override @{ AgentHealth = { param($Path, $Now, $WindowMinutes, $TailLines) @{ Exists = $true; Read = 10; Dated = 10; InWindow = 2; Forbidden = 1; GoalState = 1; Newest = $Now.AddSeconds(-1); Heartbeat = $null } } }
    Assert-True ($multi.Text -match 'BESLUIT ongezond: 1 regels met forbidden by its access permissions in de laatste 3 minuten; 1 regels met Unable to retrieve the Fabric goal state in de laatste 3 minuten; geen regel met heartbeat') 'alle aanwijzingen staan in een besluit'

    # De grenzen: precies 180 seconden zonder een regel en precies 300 seconden zonder heartbeat zijn nog gezond, een seconde meer niet.
    $edge = { param($newest, $heartbeat) @{ AgentHealth = [scriptblock]::Create('param($Path, $Now, $WindowMinutes, $TailLines) @{ Exists = $true; Read = 10; Dated = 10; InWindow = 2; Forbidden = 0; GoalState = 0; Newest = $Now.AddSeconds(-' + $newest + '); Heartbeat = $Now.AddSeconds(-' + $heartbeat + ') }') } }
    Assert-True ((Invoke-Net -Override (& $edge 180 300)).Text.Contains('BESLUIT gezond: ')) 'precies op de grenzen: gezond'
    Assert-True ((Invoke-Net -Override (& $edge 181 300)).Text.Contains('BESLUIT ongezond: de agent heeft 181 seconden niets gelogd')) 'een seconde langer zonder regel: ongezond'
    Assert-True ((Invoke-Net -Override (& $edge 10 301)).Text.Contains('BESLUIT ongezond: de laatste heartbeat is 301 seconden oud')) 'een seconde langer zonder heartbeat: ongezond'

    # Een besluit dat zelf mislukt (een fout in de bron die niet door Get-Data wordt opgevangen) is ongezond: dan herstelt het net.
    $broken = Invoke-Net -RecordInit @{ Health = 'healthy' } -Override @{ AgentHealth = { param($Path, $Now, $WindowMinutes, $TailLines) @{ Exists = $true; Read = 1; Dated = 1; InWindow = 1; Forbidden = 0; GoalState = 0; Newest = 'geen datum'; Heartbeat = $Now } } }
    Assert-True ($broken.Text -match 'BESLUIT ongezond: het besluit mislukte \(') 'een besluit dat mislukt, is ongezond'
    Assert-Equal 1 @($broken.Record.Calls | Where-Object { $_ -eq 'SetOutboundAllow' }).Count 'en het net herstelt'
    Assert-True ($broken.Lines[$broken.Lines.Count - 1].StartsWith('EINDE veiligheidsnet')) 'het bestand blijft compleet'
}

# De nepbronnen van Install-SafetyNet.ps1 en Disarm-SafetyNet.ps1: ze schrijven op wat ze zouden doen.
$installProviderText = @'
$RiseSafetyNetProviders = @{
    Now = { [datetime] '2026-12-24T09:00:00' }
    EnsureDirectory = { param($Path) $Record.Calls = $Record.Calls + 'EnsureDirectory'; if (-not (Test-Path -LiteralPath $Path)) { New-Item -ItemType Directory -Force -Path $Path | Out-Null } }
    WriteScript = { param($Path, $Text) $Record.Calls = $Record.Calls + 'WriteScript'; $Record.Written = $Text; $Record.WrittenPath = $Path; if ($Record.WriteFails) { throw 'schrijven kapot' } }
    AuditGet = { if ($Record.AuditThrows) { throw 'auditpol kapot' }; $Record.AuditBefore }
    AuditSet = { param($Success, $Failure) $Record.Calls = $Record.Calls + 'AuditSet'; $Record.AuditSet = @($Success, $Failure); if ($Record.AuditSetFails) { throw 'auditpol /set kapot' } }
    CiLogSize = {
        param($Log, $Bytes)
        $Record.Calls = $Record.Calls + 'CiLogSize'
        $Record.CiLog = @($Log, $Bytes)
        if ($Record.CiLogFails) { throw 'wevtutil sl kapot' }
        if ($Record.CiLogReadBack -ne '') { return $Record.CiLogReadBack }
        [string] $Bytes
    }
    RegisterTask = {
        param($Name, $When, $Argument, $LimitMinutes)
        $Record.Calls = $Record.Calls + ('RegisterTask ' + $Name)
        if ($Record.RegisterFails -contains $Name) { throw 'registreren kapot' }
        $Record.Tasks = $Record.Tasks + @(@{ Name = $Name; When = $When; Argument = $Argument; Limit = $LimitMinutes })
    }
    TaskInfo = { param($Name) @{ Found = $true; State = 'Ready'; Next = ([datetime] '2026-12-24T09:12:00') } }
}
'@

function Invoke-Install {
    param([hashtable] $RecordInit = @{}, [object] $Minutes = 12, [object] $Body = $null)
    $work = New-TestWorkspace
    try {
        $Record = @{ Calls = @(); Tasks = @(); Written = ''; WrittenPath = ''; AuditBefore = 'No Auditing'; AuditThrows = $false; AuditSet = $null; AuditSetFails = $false; RegisterFails = @(); WriteFails = $false; CiLog = $null; CiLogFails = $false; CiLogReadBack = '' }
        foreach ($key in $RecordInit.Keys) { $Record[$key] = $RecordInit[$key] }
        $RiseSafetyNetRoot = Join-Path $work 'state'
        $RiseSafetyNetMinutes = $Minutes
        if ($null -eq $Body) { $Body = [IO.File]::ReadAllText($netScript) }
        $RiseSafetyNetBody = $Body
        $RiseSafetyNetProviders = (& ([scriptblock]::Create($installProviderText + "`n`$RiseSafetyNetProviders")))
        $output = @(& $installScript)
        $last = [string] $output[$output.Count - 1]
        $json = $null
        if ($last -match '^RISE-SAFETYNET (\{.*\})$') { $json = $Matches[1] | ConvertFrom-Json }
        return [pscustomobject]@{ Output = $output; Text = ($output -join "`n"); Last = $last; Json = $json; Record = $Record }
    }
    finally { Remove-TestWorkspace -Path $work }
}

Invoke-ImageTest -Name 'Install-SafetyNet.ps1: de controle op mislukte verbindingen, het script en twee eenmalige taken (N minuten en 4 minuten later), en de resultaatregel' -Action {
    $run = Invoke-Install
    Assert-True ($null -ne $run.Json -and $run.Json.ok -eq $true -and $run.Json.action -eq 'install') "een geldige resultaatregel ($($run.Last))"
    Assert-Equal 12 ([int] $run.Json.minutes) 'het aantal minuten'
    Assert-Equal 'No Auditing' $run.Json.auditBefore 'wat de instelling was'
    Assert-Equal 'set' $run.Json.audit 'de controle is aangezet'
    Assert-True ($run.Json.restoreTask -eq $true) 'de tweede taak bestaat'
    Assert-Equal 'set' $run.Json.ciLog 'het logboek Code Integrity is op 64 MB gezet en teruggelezen'
    Assert-Equal 'Microsoft-Windows-CodeIntegrity/Operational,67108864' ($run.Record.CiLog -join ',') 'wevtutil sl kreeg het logboek en 64 MB in bytes'
    Assert-True ($run.Text.Contains('CILOG Microsoft-Windows-CodeIntegrity/Operational: maximale grootte gezet op 67108864 bytes (daarna gelezen: 67108864); resultaat set')) 'de uitvoer noemt het logboek'
    Assert-True (@($run.Record.Calls).IndexOf('CiLogSize') -lt @($run.Record.Calls).IndexOf('WriteScript')) 'het logboek gaat voor het script en de taken: ook als daarna iets mislukt, is de grootte gezet'
    Assert-Equal 'False,True' ($run.Record.AuditSet -join ',') 'alleen failure aan, success uit zoals het was'
    Assert-Equal ([IO.File]::ReadAllText($netScript)) $run.Record.Written 'het script is de tekst van SafetyNet.ps1'
    Assert-True ($run.Record.WrittenPath -like '*\state\safetynet.ps1') 'het script staat in de map state'
    Assert-Equal 2 @($run.Record.Tasks).Count 'twee taken'
    $main = $run.Record.Tasks[0]
    $restore = $run.Record.Tasks[1]
    Assert-Equal 'RISE-TestSafetyNet' $main.Name 'de eerste taak'
    Assert-Equal 'RISE-TestSafetyNet-Restore' $restore.Name 'de tweede taak'
    Assert-Equal ([datetime] '2026-12-24T09:12:00') $main.When 'de eerste taak gaat 12 minuten na de installatie af'
    Assert-Equal ([datetime] '2026-12-24T09:16:00') $restore.When 'de tweede taak 4 minuten later'
    $callStart = '^-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "try \{ & ''.*\\state\\safetynet\.ps1'' '
    $callEnd = '; exit \$LASTEXITCODE \} catch \{ .* exit 1 \}"$'
    Assert-True ($main.Argument -match ($callStart + '-Minutes 12' + $callEnd)) "de opdracht van de eerste taak: $($main.Argument)"
    Assert-True ($restore.Argument -match ($callStart + '-RestoreOnly' + $callEnd)) "de opdracht van de tweede taak: $($restore.Argument)"
    Assert-True ($main.Argument -notmatch '-File' -and $restore.Argument -notmatch '-File') 'de taken starten het script met de call-operator, niet met -File'
    Assert-Equal 3 ([int] $main.Limit) 'een tijdslimiet van 3 minuten, korter dan de tweede taak (die 4 minuten later start)'
    Assert-True ($run.Text -match 'AUDIT Filtering Platform Connection: voor No Auditing; resultaat set') 'de uitvoer noemt de controle'
    Assert-True ($run.Text -match 'TAAK RISE-TestSafetyNet: geregistreerd; gaat af om 2026-12-24 09:12:00') 'en de taak'
    Assert-True ($run.Text -cmatch '\A[\x20-\x7e\r\n]+\z') 'alleen ASCII'

    # De instelling was al failure: niets te veranderen. Success alleen: success blijft aan.
    foreach ($case in @(@{ Before = 'Failure'; Audit = 'already'; Set = $null }, @{ Before = 'Success and Failure'; Audit = 'already'; Set = $null }, @{ Before = 'Success'; Audit = 'set'; Set = 'True,True' })) {
        $each = Invoke-Install -RecordInit @{ AuditBefore = $case.Before }
        Assert-Equal $case.Audit $each.Json.audit "de controle bij $($case.Before)"
        Assert-Equal $case.Before $each.Json.auditBefore "de oorspronkelijke instelling bij $($case.Before)"
        $setText = if ($null -eq $each.Record.AuditSet) { $null } else { $each.Record.AuditSet -join ',' }
        Assert-Equal $case.Set $setText "wat auditpol kreeg bij $($case.Before)"
    }
}

Invoke-ImageTest -Name 'Install-SafetyNet.ps1: weigeringen en fouten (minuten buiten 5 tot 30, een tekst die niet klopt, een script dat niet te schrijven is, een taak die niet te registreren is)' -Action {
    foreach ($minutes in 4, 31, 0) {
        $run = Invoke-Install -Minutes $minutes
        Assert-True ($run.Last -eq 'RISE-SAFETYNET {"ok":false,"reason":"minutes-out-of-range"}') "$minutes minuten: $($run.Last)"
        Assert-Equal 0 @($run.Record.Calls).Count "$minutes minuten: er is niets aangeraakt"
    }
    foreach ($minutes in 5, 30) {
        Assert-True ((Invoke-Install -Minutes $minutes).Json.ok -eq $true) "$minutes minuten is toegestaan"
    }
    $empty = Invoke-Install -Body ''
    Assert-True ($empty.Last -match '"reason":"body-invalid"') 'zonder tekst van het net'
    $nonAscii = Invoke-Install -Body ('regel met ' + [string] [char] 233)
    Assert-True ($nonAscii.Last -match '"reason":"body-invalid"') 'een tekst die niet ASCII is'
    Assert-Equal 0 @($nonAscii.Record.Calls).Count 'er is niets aangeraakt'
    $write = Invoke-Install -RecordInit @{ WriteFails = $true }
    Assert-True ($write.Last -match '"reason":"script-write-failed"') 'het script is niet te schrijven'
    Assert-Equal 0 @($write.Record.Calls | Where-Object { $_ -like 'RegisterTask*' }).Count 'dan komt er geen taak'
    $register = Invoke-Install -RecordInit @{ RegisterFails = @('RISE-TestSafetyNet') }
    Assert-True ($register.Last -match '"reason":"task-register-failed"') 'de eerste taak is niet te registreren'
    $second = Invoke-Install -RecordInit @{ RegisterFails = @('RISE-TestSafetyNet-Restore') }
    Assert-True ($second.Json.ok -eq $true -and $second.Json.restoreTask -eq $false) 'zonder de tweede taak is het net er nog wel, met een melding'
    Assert-True ($second.Text -match 'zonder die taak neemt alleen de eerste taak het besluit') 'en de uitvoer zegt wat dat betekent'
    $audit = Invoke-Install -RecordInit @{ AuditSetFails = $true }
    Assert-True ($audit.Json.ok -eq $true -and $audit.Json.audit -eq 'failed') 'een auditpol die mislukt laat het net bestaan'
    $unreadable = Invoke-Install -RecordInit @{ AuditBefore = 'Geen controle' }
    Assert-True ($unreadable.Json.ok -eq $true -and $unreadable.Json.audit -eq 'unreadable' -and $unreadable.Json.auditBefore -eq 'onbekend') 'een tekst in een andere taal laat de instelling ongemoeid'
    Assert-Equal 0 @($unreadable.Record.Calls | Where-Object { $_ -eq 'AuditSet' }).Count 'er is niets gezet'
    $throws = Invoke-Install -RecordInit @{ AuditThrows = $true }
    Assert-True ($throws.Json.ok -eq $true -and $throws.Json.audit -eq 'unreadable') 'auditpol /get die mislukt'
    $ciFails = Invoke-Install -RecordInit @{ CiLogFails = $true }
    Assert-True ($ciFails.Json.ok -eq $true -and $ciFails.Json.ciLog -eq 'failed' -and $ciFails.Text.Contains('CILOG Microsoft-Windows-CodeIntegrity/Operational: de maximale grootte zetten mislukte (wevtutil sl kapot)')) 'een logboek dat niet te vergroten is, laat het net bestaan en staat in de resultaatregel'
    $ciOther = Invoke-Install -RecordInit @{ CiLogReadBack = '1052672' }
    Assert-True ($ciOther.Json.ok -eq $true -and $ciOther.Json.ciLog -eq 'unverified' -and $ciOther.Text.Contains('(daarna gelezen: 1052672); resultaat unverified')) 'een grootte die na het zetten anders is, is niet bevestigd'
}

$disarmProviderText = @'
$RiseSafetyNetProviders = @{
    PathExists = { param($Path) ($Record.Existing -contains (Split-Path -Leaf $Path)) }
    TaskState = { param($Name) if ($Record.TaskStateThrows) { throw 'The Get-ScheduledTask command was found in the module ScheduledTasks, but the module could not be loaded.' }; if ($Record.States.ContainsKey($Name)) { $Record.States[$Name] } else { 'ontbreekt' } }
    RemoveTask = { param($Name) $Record.Calls = $Record.Calls + ('RemoveTask ' + $Name); if ($Record.RemoveFails -contains $Name) { throw 'verwijderen kapot' } }
    TaskStateSchtasks = { param($Name) $Record.Calls = $Record.Calls + ('TaskStateSchtasks ' + $Name); if ($Record.SchtasksStates.ContainsKey($Name)) { $Record.SchtasksStates[$Name] } else { throw 'terugval TaskStateSchtasks niet verwacht' } }
    RemoveTaskSchtasks = { param($Name) $Record.Calls = $Record.Calls + ('RemoveTaskSchtasks ' + $Name); if ($Record.SchtasksRemoveFails -contains $Name) { throw 'schtasks /Delete mislukte (afsluitcode 1)' } }
    RemoveFile = { param($Path) $Record.Calls = $Record.Calls + ('RemoveFile ' + (Split-Path -Leaf $Path)) }
    AuditSet = { param($Success, $Failure) $Record.Calls = $Record.Calls + 'AuditSet'; $Record.AuditSet = @($Success, $Failure); if ($Record.AuditSetFails) { throw 'auditpol /set kapot' } }
}
'@

function Invoke-Disarm {
    param([hashtable] $RecordInit = @{}, [string] $AuditBefore = 'No Auditing', [string] $Keep = '')
    $Record = @{ Calls = @(); Existing = @('safetynet.ps1'); States = @{ 'RISE-TestSafetyNet' = 'Ready'; 'RISE-TestSafetyNet-Restore' = 'Ready' }; RemoveFails = @(); AuditSet = $null; AuditSetFails = $false; TaskStateThrows = $false; SchtasksStates = @{}; SchtasksRemoveFails = @() }
    foreach ($key in $RecordInit.Keys) { $Record[$key] = $RecordInit[$key] }
    $RiseSafetyNetRoot = 'C:\RISE-test\state'
    if ($AuditBefore) { $RiseSafetyNetAuditBefore = $AuditBefore }
    if ($Keep) { $RiseSafetyNetKeepAudit = $Keep }
    $RiseSafetyNetProviders = (& ([scriptblock]::Create($disarmProviderText + "`n`$RiseSafetyNetProviders")))
    $output = @(& $disarmScript)
    $last = [string] $output[$output.Count - 1]
    $json = $null
    if ($last -match '^RISE-SAFETYNET (\{.*\})$') { $json = $Matches[1] | ConvertFrom-Json }
    return [pscustomobject]@{ Output = $output; Text = ($output -join "`n"); Last = $last; Json = $json; Record = $Record }
}

Invoke-ImageTest -Name 'Disarm-SafetyNet.ps1: haalt de taken en het script weg en zet de controle terug; een net dat al afging of nu draait blijft met rust' -Action {
    $run = Invoke-Disarm
    Assert-True ($run.Json.ok -eq $true -and $run.Json.fired -eq $false -and [int] $run.Json.removed -eq 2 -and $run.Json.audit -eq 'restored') "weggehaald ($($run.Last))"
    Assert-Equal 'RemoveTask RISE-TestSafetyNet,RemoveTask RISE-TestSafetyNet-Restore,RemoveFile safetynet.ps1,AuditSet' ($run.Record.Calls -join ',') 'beide taken, het script en de controle'
    Assert-Equal 'False,False' ($run.Record.AuditSet -join ',') 'de controle gaat terug naar No Auditing'
    $success = Invoke-Disarm -AuditBefore 'Success'
    Assert-Equal 'True,False' ($success.Record.AuditSet -join ',') 'bij Success blijft success aan en gaat failure uit'
    foreach ($before in 'Failure', 'Success and Failure') {
        $keep = Invoke-Disarm -AuditBefore $before
        Assert-True ($keep.Json.audit -eq 'unchanged' -and $null -eq $keep.Record.AuditSet) "bij $before is er niets terug te zetten"
    }
    $unknown = Invoke-Disarm -AuditBefore ''
    Assert-Equal 'skipped' $unknown.Json.audit 'zonder oorspronkelijke instelling blijft de controle ongemoeid'

    # Met $RiseSafetyNetKeepAudit = 'true' blijft de controle op mislukte verbindingen aan (de VM wordt toch verwijderd; de pipeline leest er na de aanvalstest de eindstand uit).
    foreach ($before in 'No Auditing', 'Success') {
        $kept = Invoke-Disarm -Keep 'true' -AuditBefore $before
        Assert-True ($kept.Json.ok -eq $true -and $kept.Json.fired -eq $false -and [int] $kept.Json.removed -eq 2 -and $kept.Json.audit -eq 'kept') "met KeepAudit blijft de controle aan, bij $before ($($kept.Last))"
        Assert-Equal 'RemoveTask RISE-TestSafetyNet,RemoveTask RISE-TestSafetyNet-Restore,RemoveFile safetynet.ps1' ($kept.Record.Calls -join ',') 'de taken en het script gaan weg en auditpol /set wordt niet aangeroepen'
        Assert-True ($null -eq $kept.Record.AuditSet -and $kept.Text.Contains('AUDIT Filtering Platform Connection: blijft aan tot de VM wordt verwijderd')) 'en de uitvoer zegt het'
    }
    foreach ($notTrue in 'false', 'ja', 'True ') {
        $restored = Invoke-Disarm -Keep $notTrue
        Assert-True ($restored.Json.audit -eq 'restored' -and $null -ne $restored.Record.AuditSet) "alleen 'true' houdt de controle aan; '$notTrue' zet ze terug"
    }
    $keptFired = Invoke-Disarm -Keep 'true' -RecordInit @{ Existing = @('safetynet.ps1', 'safetynet.txt') }
    Assert-True ($keptFired.Json.fired -eq $true -and $keptFired.Json.audit -eq 'skipped') 'een net dat al afging blijft met rust, ook met KeepAudit'

    $fired = Invoke-Disarm -RecordInit @{ Existing = @('safetynet.ps1', 'safetynet.txt') }
    Assert-True ($fired.Json.fired -eq $true -and [int] $fired.Json.removed -eq 0) "safetynet.txt bestaat: het net ging af ($($fired.Last))"
    Assert-Equal 0 @($fired.Record.Calls).Count 'er is niets aangeraakt'
    $running = Invoke-Disarm -RecordInit @{ States = @{ 'RISE-TestSafetyNet' = 'Running'; 'RISE-TestSafetyNet-Restore' = 'Ready' } }
    Assert-True ($running.Json.fired -eq $true) 'de taak draait nu: het net gaat nu af'
    Assert-Equal 0 @($running.Record.Calls).Count 'ook dan is er niets aangeraakt'

    $gone = Invoke-Disarm -RecordInit @{ States = @{}; Existing = @() }
    Assert-True ($gone.Json.ok -eq $true -and [int] $gone.Json.removed -eq 0) 'taken die al weg zijn, zijn geen fout'
    $failed = Invoke-Disarm -RecordInit @{ RemoveFails = @('RISE-TestSafetyNet'); SchtasksRemoveFails = @('RISE-TestSafetyNet') }
    Assert-True ($failed.Json.ok -eq $false -and [int] $failed.Json.removed -eq 1) 'een taak die niet weggaat is een fout, de andere gaat toch weg'
    $auditFailed = Invoke-Disarm -RecordInit @{ AuditSetFails = $true }
    Assert-Equal 'failed' $auditFailed.Json.audit 'een controle die niet terug wil staat in de resultaatregel'

    # Laadt de module ScheduledTasks niet (Constrained Language Mode), dan is schtasks.exe de terugval, voor de staat en voor het weghalen.
    $clm = Invoke-Disarm -RecordInit @{ TaskStateThrows = $true; RemoveFails = @('RISE-TestSafetyNet', 'RISE-TestSafetyNet-Restore'); SchtasksStates = @{ 'RISE-TestSafetyNet' = 'Ready'; 'RISE-TestSafetyNet-Restore' = 'Ready' } }
    Assert-True ($clm.Json.ok -eq $true -and [int] $clm.Json.removed -eq 2 -and $clm.Json.fired -eq $false) "met schtasks.exe weggehaald ($($clm.Last))"
    Assert-True ($clm.Text.Contains('TAAK RISE-TestSafetyNet: verwijderd') -and $clm.Record.Calls -contains 'RemoveTaskSchtasks RISE-TestSafetyNet-Restore') 'beide taken, met de terugval'
    $clmRunning = Invoke-Disarm -RecordInit @{ TaskStateThrows = $true; SchtasksStates = @{ 'RISE-TestSafetyNet' = 'Running'; 'RISE-TestSafetyNet-Restore' = 'Ready' } }
    Assert-True ($clmRunning.Json.fired -eq $true -and [int] $clmRunning.Json.removed -eq 0) 'ook met schtasks.exe geldt: de taak draait nu, het net gaat nu af'
    Assert-Equal 'TaskStateSchtasks RISE-TestSafetyNet' ($clmRunning.Record.Calls -join ',') 'en er is niets aangeraakt'
    $clmMissing = Invoke-Disarm -RecordInit @{ TaskStateThrows = $true; SchtasksStates = @{ 'RISE-TestSafetyNet' = 'ontbreekt'; 'RISE-TestSafetyNet-Restore' = 'ontbreekt' }; Existing = @() }
    Assert-True ($clmMissing.Json.ok -eq $true -and [int] $clmMissing.Json.removed -eq 0) 'taken die schtasks.exe niet kent, zijn geen fout'
    # Een staat die nergens te lezen is (ook schtasks.exe faalt) en een taak die niet weggaat: dat is een fout en geen 'bestond niet'.
    $unreadable = Invoke-Disarm -RecordInit @{ TaskStateThrows = $true; RemoveFails = @('RISE-TestSafetyNet', 'RISE-TestSafetyNet-Restore'); SchtasksRemoveFails = @('RISE-TestSafetyNet', 'RISE-TestSafetyNet-Restore') }
    Assert-True ($unreadable.Json.ok -eq $false -and [int] $unreadable.Json.removed -eq 0) 'een net dat niet weggaat, meldt ok false'
}

Invoke-ImageTest -Name 'Disarm-SafetyNet.ps1 met de echte bronnen (alleen lezen): een taak die niet bestaat is niets om weg te halen en er verandert niets' -Action {
    $RiseSafetyNetRoot = Join-Path ([IO.Path]::GetTempPath()) ('rise-net-' + [guid]::NewGuid().ToString('N'))
    $RiseSafetyNetTaskName = 'RISE-test-bestaat-niet-' + [guid]::NewGuid().ToString('N')
    $lines = @(& $disarmScript)
    Assert-True ($lines[$lines.Count - 1] -eq 'RISE-SAFETYNET {"ok":true,"action":"disarm","fired":false,"removed":0,"audit":"skipped"}') "de resultaatregel ($($lines[$lines.Count - 1]))"
    Assert-True (-not (Test-Path -LiteralPath $RiseSafetyNetRoot)) 'de map is niet gemaakt'
}

function Invoke-Read {
    param([object] $FileLines = $null, [int] $Skip = 0, [int] $Budget = 3000, [hashtable] $Tasks = @{})
    $Record = @{ Tasks = $Tasks }
    $RiseSafetyNetRoot = 'C:\RISE-test\state'
    $RiseSafetyNetSkip = $Skip
    $RiseSafetyNetBudget = $Budget
    $fileLines = $FileLines
    $RiseSafetyNetProviders = @{
        Now = { [datetime] '2026-12-24T09:30:00Z' }
        File = {
            param($Path)
            if ($null -eq $fileLines) { return @{ Exists = $false } }
            @{ Exists = $true; Time = [datetime] '2026-12-24T09:29:20Z'; Lines = @($fileLines) }
        }
        Task = {
            param($Name)
            if ($Record.Tasks.ContainsKey($Name)) { return $Record.Tasks[$Name] }
            @{ Found = $false }
        }
    }
    $output = @(& $readScript)
    $last = [string] $output[$output.Count - 1]
    $json = $null
    if ($last -match '^RISE-SAFETYNET (\{.*\})$') { $json = $Matches[1] | ConvertFrom-Json }
    return [pscustomobject]@{ Output = $output; Body = @($output | Select-Object -First ($output.Count - 1)); Last = $last; Json = $json }
}

Invoke-ImageTest -Name 'Read-SafetyNet.ps1: leest het bestand in stukken binnen het budget, meldt of het klaar is en hoe oud het is, en toont bij een ontbrekend bestand de staat van de taken' -Action {
    $fileLines = @(1..60 | ForEach-Object { 'REGEL ' + $_ + ' ' + ('x' * 60) }) + 'EINDE veiligheidsnet 2026-12-24 09:29:20Z'
    $collected = @()
    $skip = 0
    $parts = 0
    while ($true) {
        $part = Invoke-Read -FileLines $fileLines -Skip $skip -Budget 1000
        $parts++
        Assert-True ($part.Json.ok -eq $true -and $part.Json.exists -eq $true) "stuk ${parts}: de resultaatregel ($($part.Last))"
        Assert-True ((($part.Body -join "`r`n").Length + 2 + $part.Last.Length) -le 1200) "stuk ${parts}: binnen het budget"
        Assert-True ($part.Body.Count -ge 1) "stuk ${parts}: minstens een regel, dus er is altijd voortgang"
        $collected += $part.Body
        Assert-Equal 61 ([int] $part.Json.total) "stuk ${parts}: het totaal"
        Assert-Equal 40 ([int] $part.Json.age) "stuk ${parts}: de leeftijd in seconden"
        if ([int] $part.Json.next -ge [int] $part.Json.total) { Assert-True ($part.Json.complete -eq $true) 'het laatste stuk meldt dat het bestand klaar is (EINDE)'; break }
        Assert-True ($parts -lt 40) 'de lus stopt'
        $skip = [int] $part.Json.next
    }
    Assert-True ($parts -ge 3) "het bestand komt in meer dan twee stukken ($parts)"
    Assert-Equal ($fileLines -join "`n") ($collected -join "`n") 'de stukken samen zijn het bestand'
    $open = Invoke-Read -FileLines @('REGEL 1', 'REGEL 2') -Skip 0
    Assert-True ($open.Json.complete -eq $false -and [int] $open.Json.total -eq 2 -and [int] $open.Json.next -eq 2) 'zonder EINDE is het bestand niet klaar'
    $dirty = Invoke-Read -FileLines @(('REGEL met ' + [string] [char] 233 + ' en ' + ('y' * 400)))
    Assert-True ($dirty.Body[0] -cmatch '^[\x20-\x7e]+$' -and $dirty.Body[0].Length -le 340) 'een regel is ASCII en hoogstens 340 tekens'

    $tasks = @{
        'RISE-TestSafetyNet' = @{ Found = $true; State = 'Ready'; Last = [datetime] '1999-11-30T00:00:00Z'; Next = [datetime] '2026-12-24T09:40:00Z'; Result = '0x00041303' }
        'RISE-TestSafetyNet-Restore' = @{ Found = $false }
    }
    $missing = Invoke-Read -FileLines $null -Tasks $tasks
    Assert-True ($missing.Json.ok -eq $true -and $missing.Json.exists -eq $false) 'een ontbrekend bestand'
    Assert-True (($missing.Body -join "`n").Contains('TAAK RISE-TestSafetyNet: staat Ready; laatste uitvoering 1999-11-30 00:00:00Z; laatste resultaat 0x00041303; volgende uitvoering 2026-12-24 09:40:00Z')) 'de staat van de taak: waarom het net niet afging'
    Assert-True (($missing.Body -join "`n").Contains('TAAK RISE-TestSafetyNet-Restore: bestaat niet')) 'een taak die ontbreekt'
    $later = Invoke-Read -FileLines $null -Tasks $tasks -Skip 5
    Assert-Equal 0 $later.Body.Count 'de taken staan alleen bij het eerste stuk'
}

Invoke-ImageTest -Name 'Read-SafetyNet.ps1 met de echte bronnen: een tijdelijk bestand wordt gelezen, een ontbrekend bestand meldt exists false' -Action {
    $work = New-TestWorkspace
    try {
        $RiseSafetyNetRoot = Join-Path $work 'state'
        $RiseSafetyNetTaskName = 'RISE-test-bestaat-niet-' + [guid]::NewGuid().ToString('N')
        $RiseSafetyNetSkip = 0
        $none = @(& $readScript)
        Assert-True ($none[$none.Count - 1] -eq 'RISE-SAFETYNET {"ok":true,"action":"read","exists":false}') "een ontbrekend bestand ($($none[$none.Count - 1]))"
        Assert-Equal 2 @($none | Where-Object { $_ -match '^TAAK .*: bestaat niet' }).Count 'beide taken bestaan niet'
        New-Item -ItemType Directory -Force -Path $RiseSafetyNetRoot | Out-Null
        [IO.File]::WriteAllText((Join-Path $RiseSafetyNetRoot 'safetynet.txt'), "REGEL 1`nREGEL 2`nEINDE veiligheidsnet`n", (New-Object System.Text.UTF8Encoding($false)))
        $lines = @(& $readScript)
        Assert-Equal 'REGEL 1,REGEL 2,EINDE veiligheidsnet' (($lines | Select-Object -First 3) -join ',') 'de regels van het bestand'
        Assert-True ($lines[$lines.Count - 1] -match '^RISE-SAFETYNET \{"ok":true,"action":"read","exists":true,"complete":true,"total":3,"next":3,"age":\d+\}$') "de resultaatregel ($($lines[$lines.Count - 1]))"
    }
    finally { Remove-TestWorkspace -Path $work }
}

if ($null -ne $windowsPowerShell) {
    # Een ruwe opdrachtregel, zoals de Taakplanner powershell.exe start: de argumenten van de taak zoals Install-SafetyNet.ps1 ze registreert.
    function Invoke-TaskCommandLine {
        param([string] $Argument)
        $info = New-Object System.Diagnostics.ProcessStartInfo
        $info.FileName = $windowsPowerShell.Source
        $info.Arguments = $Argument
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        $info.UseShellExecute = $false
        $process = [System.Diagnostics.Process]::Start($info)
        $stdout = $process.StandardOutput.ReadToEnd()
        $stderr = $process.StandardError.ReadToEnd()
        $process.WaitForExit()
        return [pscustomobject]@{ Code = $process.ExitCode; Lines = @($stdout -split "`r?`n" | Where-Object { $_ -ne '' }); Error = $stderr }
    }

    Invoke-ImageTest -Name 'Install-SafetyNet.ps1: de opdracht van de taken start het script met de call-operator als ruwe opdrachtregel (zoals de Taakplanner): afsluitcode en argumenten komen door, een fout geeft 1 met een regel FOUT, ook bij een pad met een spatie en een apostrof' -Action {
        $work = New-TestWorkspace
        try {
            $state = Join-Path $work ('sta te' + [string] [char] 39 + 's')
            $Record = @{ Calls = @(); Tasks = @(); Written = ''; WrittenPath = ''; AuditBefore = 'Failure'; AuditThrows = $false; AuditSet = $null; AuditSetFails = $false; RegisterFails = @(); WriteFails = $false; CiLog = $null; CiLogFails = $false; CiLogReadBack = '' }
            $RiseSafetyNetRoot = $state
            $RiseSafetyNetMinutes = 12
            $RiseSafetyNetBody = "param([int] `$Minutes = 99, [switch] `$RestoreOnly)`nWrite-Output ('Minutes=' + `$Minutes + ' RestoreOnly=' + `$RestoreOnly.IsPresent)`nexit 7`n"
            $RiseSafetyNetProviders = (& ([scriptblock]::Create($installProviderText + "`n`$RiseSafetyNetProviders")))
            $RiseSafetyNetProviders['WriteScript'] = { param($Path, $Text) [IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false))) }
            $installed = @(& $installScript)
            Assert-True ([string] $installed[$installed.Count - 1] -match '^RISE-SAFETYNET \{"ok":true,"action":"install"') "het net is geplaatst ($($installed[$installed.Count - 1]))"
            $script1 = Join-Path $state 'safetynet.ps1'
            Assert-True (Test-Path -LiteralPath $script1) 'het script staat in de map met een spatie en een apostrof'
            Assert-Equal 2 @($Record.Tasks).Count 'twee taken'
            $mainArgument = [string] $Record.Tasks[0].Argument
            $restoreArgument = [string] $Record.Tasks[1].Argument

            $main = Invoke-TaskCommandLine -Argument $mainArgument
            Assert-Equal 7 $main.Code "de afsluitcode van het script komt terug, niet 0 of 1 ($($main.Error))"
            Assert-Equal 'Minutes=12 RestoreOnly=False' ($main.Lines -join '|') 'de eerste taak geeft -Minutes 12 mee'
            $restore = Invoke-TaskCommandLine -Argument $restoreArgument
            Assert-Equal 7 $restore.Code 'ook de tweede taak'
            Assert-Equal 'Minutes=99 RestoreOnly=True' ($restore.Lines -join '|') 'de tweede taak geeft -RestoreOnly mee'

            [IO.File]::WriteAllText($script1, "throw 'kapot'`nexit 0`n", (New-Object System.Text.UTF8Encoding($false)))
            $thrown = Invoke-TaskCommandLine -Argument $mainArgument
            Assert-Equal 1 $thrown.Code 'een uitzondering in het script is afsluitcode 1'
            Assert-True (@($thrown.Lines | Where-Object { $_ -eq 'FOUT: kapot' }).Count -eq 1) "met een regel FOUT en het bericht ($($thrown.Lines -join '|'))"

            Remove-Item -LiteralPath $script1 -Force
            $missing = Invoke-TaskCommandLine -Argument $restoreArgument
            Assert-Equal 1 $missing.Code 'een script dat ontbreekt is afsluitcode 1'
            Assert-True (@($missing.Lines | Where-Object { $_ -match '^FOUT: .*safetynet\.ps1' }).Count -eq 1 -and ($missing.Lines -join '') -cmatch '^[\x20-\x7e]+$') 'met een regel FOUT die de naam van het script noemt, alleen ASCII'
        }
        finally {
            Remove-TestWorkspace -Path $work
        }
    }

    Invoke-ImageTest -Name 'SafetyNet.ps1: het besluit met de echte bron (WaAppAgent.log van een tijdelijk bestand), in FullLanguage en in Constrained Language Mode, voor beide vormen van de tijd in het logboek' -Action {
        $work = New-TestWorkspace
        try {
            $text = $netProviderText.Replace('GUIDHERE', $guid).Replace('MAILHERE', $mail)
            $log = Join-Path $work 'WaAppAgent.log'
            # De tijden worden hier gemaakt (FullLanguage): de stuurscripts zetten ze als tekst in het kindproces, ook in Constrained Language Mode.
            $base = [datetime] '2026-12-24T09:12:00Z'
            $iso = { param($seconds) '[00000005] ' + $base.AddSeconds(-1 * $seconds).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fff', [Globalization.CultureInfo]::InvariantCulture) + 'Z' }
            $old = { param($seconds) '[00000011] [' + $base.AddSeconds(-1 * $seconds).ToString('MM/dd/yyyy HH:mm:ss.ff', [Globalization.CultureInfo]::InvariantCulture) + ']' }
            $fresh = @(((& $iso 150) + ' [INFO]  Beginning goal state'), ((& $iso 60) + ' [TRACE] saving value Heartbeat to the registry'), ((& $iso 5) + ' [INFO]  Goal state fetched'))
            # De vorm van een geblokkeerde agent zoals de test van 24 december 2026 (run 51571818905) hem op een echte test-VM liet zien: een melding met een tijd, daarna regels zonder tijd (de stacktrace en
            # de ingesloten fouten, waarvan een de tekst 'forbidden by its access permissions' heeft), en de melding 'Unable to retrieve the Fabric goal state' op niveau ERROR en WARN.
            $blockTail = @('   at System.Net.Sockets.Socket.InternalEndConnect(IAsyncResult asyncResult)', '---> (Inner Exception #0) System.Net.Http.HttpRequestException: An error occurred while sending the request. ---> System.Net.WebException: Unable to connect to the remote server ---> System.Net.Sockets.SocketException: An attempt was made to access a socket in a way forbidden by its access permissions 168.63.129.16:80', '   --- End of inner exception stack trace ---')
            $blockHead = { param($seconds) (& $iso $seconds) + ' [WARN]  GetMachineGoalState() failed with exception: System.AggregateException: One or more errors occurred.' }
            $cases = @(
                @{ Name = 'gezond-iso'; Lines = $fresh; Expect = '^BESLUIT gezond: ' },
                @{ Name = 'gezond-oud'; Lines = @(((& $old 150) + ' [INFO] Beginning goal state'), ((& $old 60) + ' [INFO] Heartbeat: sent'), ((& $old 5) + ' [INFO] Goal state fetched')); Expect = '^BESLUIT gezond: ' },
                @{ Name = 'forbidden'; Lines = $fresh + ((& $iso 60) + ' [ERROR] An attempt was made to access a socket in a way forbidden by its access permissions 168.63.129.16:80'); Expect = '^BESLUIT ongezond: 1 regels met forbidden by its access permissions in de laatste 3 minuten' },
                @{ Name = 'forbidden-oud'; Lines = $fresh + ((& $iso 600) + ' [ERROR] An attempt was made to access a socket in a way forbidden by its access permissions 168.63.129.16:80'); Expect = '^BESLUIT gezond: ' },
                @{ Name = 'goal'; Lines = $fresh + ((& $iso 30) + ' [WARN]  Unable to retrieve the Fabric goal state: de verbinding is geweigerd'); Expect = '^BESLUIT ongezond: 1 regels met Unable to retrieve the Fabric goal state in de laatste 3 minuten' },
                @{ Name = 'echt-blokkade'; Lines = @(((& $iso 150) + ' [INFO]  Beginning goal state'), ((& $iso 60) + ' [TRACE] saving value Heartbeat to the registry'), (& $blockHead 20)) + $blockTail; Expect = '^BESLUIT ongezond: 1 regels met forbidden by its access permissions in de laatste 3 minuten' },
                @{ Name = 'echt-blokkade-oud'; Lines = @((& $blockHead 600)) + $blockTail + @(((& $iso 150) + ' [INFO]  Beginning goal state'), ((& $iso 60) + ' [TRACE] saving value Heartbeat to the registry'), ((& $iso 5) + ' [INFO]  Goal state fetched')); Expect = '^BESLUIT gezond: ' },
                @{ Name = 'echt-goal'; Lines = $fresh + ((& $iso 12) + ' [WARN]  [RemoteAccessRequestExecutor] Unable to retrieve the Fabric goal state. Will retry in the next interval.') + ((& $iso 8) + ' [ERROR] Unable to retrieve the Fabric goal state. Will retry in the next interval.'); Expect = '^BESLUIT ongezond: 2 regels met Unable to retrieve the Fabric goal state in de laatste 3 minuten' },
                @{ Name = 'stil'; Lines = @(((& $iso 700) + ' [INFO]  Beginning goal state'), ((& $iso 650) + ' [TRACE] saving value Heartbeat')); Expect = '^BESLUIT ongezond: de agent heeft 650 seconden niets gelogd' },
                @{ Name = 'heartbeat-oud'; Lines = @(((& $iso 420) + ' [TRACE] saving value Heartbeat'), ((& $iso 5) + ' [INFO]  Goal state fetched')); Expect = '^BESLUIT ongezond: de laatste heartbeat is 420 seconden oud' },
                @{ Name = 'geen-heartbeat'; Lines = @(((& $iso 60) + ' [INFO]  Beginning goal state'), ((& $iso 5) + ' [INFO]  Goal state fetched')); Expect = '^BESLUIT ongezond: geen regel met heartbeat' },
                @{ Name = 'zonder-tijd'; Lines = @('rommel zonder tijd', 'nog meer rommel met heartbeat'); Expect = '^BESLUIT ongezond: geen regel in WaAppAgent.log heeft een tijd die te lezen is' },
                @{ Name = 'ontbreekt'; Lines = $null; Expect = '^BESLUIT ongezond: WaAppAgent.log bestaat niet' }
            )
            $driver = New-Object System.Collections.Generic.List[string]
            $driver.Add('$ErrorActionPreference = ''Stop''')
            $driver.Add('$Record = @{ Allowed = $false; Calls = @(); Removed = @(); Tick = 0; ManyBlocked = $false; SetFails = $false; Tasks = @{}; Existing = @(); States = @{}; Health = ''forbidden'' }')
            $driver.Add($text)
            $driver.Add('$RiseSafetyNetProviders.Remove(''AgentHealth'')')
            $driver.Add('$RiseSafetyNetAgentLog = ''' + $log + '''')
            $driver.Add('$RiseSafetyNetRiseRoot = ''' + (Join-Path $work 'rise') + '''')
            $driver.Add('$RiseSafetyNetTaskName = ''RISE-test-bestaat-niet-clm''')
            $driver.Add('$RiseSafetyNetResults = $env:RISE_TEST_RESULTS')
            $index = 0
            $driver.Add('if ($env:RISE_TEST_CLM -eq ''1'') { $ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage'' }')
            foreach ($case in $cases) {
                $index++
                $stateDir = Join-Path $work ('state-' + $index)
                $driver.Add('$RiseSafetyNetRoot = ''' + $stateDir + '''')
                if ($null -eq $case.Lines) { $driver.Add('if (Test-Path -LiteralPath $RiseSafetyNetAgentLog) { Remove-Item -LiteralPath $RiseSafetyNetAgentLog -Force }') }
                else {
                    $lineText = (@($case.Lines | ForEach-Object { "'" + ([string] $_).Replace("'", "''") + "'" }) -join ', ')
                    $driver.Add('Set-Content -LiteralPath $RiseSafetyNetAgentLog -Value @(' + $lineText + ') -Encoding Ascii')
                }
                $driver.Add('$null = @(& ''' + $netScript + ''' -Minutes 12)')
                $driver.Add('Add-Content -LiteralPath $RiseSafetyNetResults -Value ''CASE ' + $case.Name + ''' -Encoding Ascii')
                $driver.Add('Get-Content -LiteralPath (Join-Path $RiseSafetyNetRoot ''safetynet.txt'') | Where-Object { $_ -like ''BESLUIT*'' -or $_ -like ''GEEN HERSTEL *'' -or $_ -like ''HERSTEL Set-*'' } | Add-Content -LiteralPath $RiseSafetyNetResults -Encoding Ascii')
            }
            $file = Join-Path $work 'driver.ps1'
            [IO.File]::WriteAllText($file, ($driver -join "`n"), (New-Object System.Text.UTF8Encoding($false)))
            foreach ($clm in '0', '1') {
                # Het net voegt regels toe aan een bestaand safetynet.txt: begin elke ronde met lege mappen.
                foreach ($old in @(Get-ChildItem -LiteralPath $work -Directory -Filter 'state-*')) { Remove-Item -LiteralPath $old.FullName -Recurse -Force }
                $results = Join-Path $work ('results-' + $clm + '.txt')
                $info = New-Object System.Diagnostics.ProcessStartInfo
                $info.FileName = $windowsPowerShell.Source
                $info.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $file + '"'
                $info.RedirectStandardOutput = $true
                $info.RedirectStandardError = $true
                $info.UseShellExecute = $false
                $info.EnvironmentVariables['RISE_TEST_CLM'] = $clm
                $info.EnvironmentVariables['RISE_TEST_RESULTS'] = $results
                $process = [System.Diagnostics.Process]::Start($info)
                $stdout = $process.StandardOutput.ReadToEnd()
                $stderr = $process.StandardError.ReadToEnd()
                $process.WaitForExit()
                Assert-Equal 0 $process.ExitCode "het kindproces slaagt (CLM $clm): $stderr $stdout"
                $mode = if ($clm -eq '1') { 'Constrained Language Mode' } else { 'FullLanguage' }
                Assert-True ($stdout -notmatch 'Cannot invoke method|supported only on core types|not allowed in this language mode|Cannot convert') "$mode : geen blokkade van de taalmode"
                $blocks = @{}
                $current = ''
                foreach ($line in @(Get-Content -LiteralPath $results)) {
                    if ($line -match '^CASE (.+)$') { $current = $Matches[1]; $blocks[$current] = @(); continue }
                    if ($current -and $line.Trim()) { $blocks[$current] += $line }
                }
                foreach ($case in $cases) {
                    $lines = @($blocks[$case.Name])
                    Assert-True (@($lines | Where-Object { $_ -match $case.Expect }).Count -eq 1) "$mode, $($case.Name): het besluit klopt`n$($lines -join "`n")"
                    if ($case.Expect -match '^\^BESLUIT gezond') {
                        Assert-True (@($lines | Where-Object { $_ -like 'GEEN HERSTEL de standaard voor uitgaand verkeer is niet veranderd*' }).Count -eq 1 -and @($lines | Where-Object { $_ -like 'HERSTEL Set-*' }).Count -eq 0) "$mode, $($case.Name): zonder herstel"
                    }
                    else {
                        Assert-True (@($lines | Where-Object { $_ -like 'HERSTEL Set-*' }).Count -ge 1 -and @($lines | Where-Object { $_ -like 'GEEN HERSTEL *' }).Count -eq 0) "$mode, $($case.Name): met herstel"
                    }
                }
            }
        }
        finally {
            Remove-TestWorkspace -Path $work
        }
    }

    Invoke-ImageTest -Name 'Constrained Language Mode: het net, het lezen en het weghalen draaien met de nepbronnen in een kindproces zonder blokkade en geven dezelfde uitvoer' -Action {
        $work = New-TestWorkspace
        try {
            $state = Join-Path $work 'state'
            $text = $netProviderText.Replace('GUIDHERE', $guid).Replace('MAILHERE', $mail)
            $driver = New-Object System.Collections.Generic.List[string]
            $driver.Add('$ErrorActionPreference = ''Stop''')
            $driver.Add('$Record = @{ Allowed = $false; Calls = @(); Removed = @(); Tick = 0; ManyBlocked = $false; SetFails = $false; Tasks = @{}; Existing = @(); States = @{} }')
            $driver.Add($text)
            $driver.Add('$RiseSafetyNetRoot = ''' + $state + '''')
            $driver.Add('$RiseSafetyNetRiseRoot = ''' + (Join-Path $work 'rise') + '''')
            $driver.Add('$RiseSafetyNetAgentLog = ''' + (Join-Path $work 'WaAppAgent.log') + '''')
            $driver.Add('$RiseSafetyNetTaskName = ''RISE-test-bestaat-niet-clm''')
            $driver.Add('if ($env:RISE_TEST_CLM -eq ''1'') { $ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage'' }')
            $driver.Add('& ''' + $netScript + ''' -Minutes 12')
            $driver.Add('$RiseSafetyNetSkip = 0')
            $driver.Add('$RiseSafetyNetBudget = 100000')
            $driver.Add('$RiseSafetyNetProviders = @{}')
            $driver.Add('& ''' + $readScript + '''')
            $driver.Add('& ''' + $disarmScript + '''')
            $file = Join-Path $work 'driver.ps1'
            [IO.File]::WriteAllText($file, ($driver -join "`n"), (New-Object System.Text.UTF8Encoding($false)))
            $outputs = @{}
            foreach ($clm in '0', '1') {
                if (Test-Path -LiteralPath $state) { Remove-Item -LiteralPath $state -Recurse -Force }
                $info = New-Object System.Diagnostics.ProcessStartInfo
                $info.FileName = $windowsPowerShell.Source
                $info.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $file + '"'
                $info.RedirectStandardOutput = $true
                $info.RedirectStandardError = $true
                $info.UseShellExecute = $false
                $info.EnvironmentVariables['RISE_TEST_CLM'] = $clm
                $process = [System.Diagnostics.Process]::Start($info)
                $stdout = $process.StandardOutput.ReadToEnd()
                $stderr = $process.StandardError.ReadToEnd()
                $process.WaitForExit()
                Assert-Equal 0 $process.ExitCode "het kindproces slaagt (CLM $clm): $stderr $stdout"
                $outputs[$clm] = $stdout
            }
            Assert-True ($outputs['1'] -notmatch 'Cannot invoke method|supported only on core types|not allowed in this language mode|Cannot convert|ConstrainedLanguage') 'geen blokkade van Constrained Language Mode in de uitvoer'
            Assert-True ($outputs['1'] -match '(?m)^EINDE veiligheidsnet ') 'het net ging door tot het einde'
            Assert-True ($outputs['1'] -match '(?m)^RISE-SAFETYNET \{"ok":true,"action":"read","exists":true,"complete":true') 'het lezen gaf het bestand'
            Assert-True ($outputs['1'] -match '(?m)^RISE-SAFETYNET \{"ok":true,"action":"disarm","fired":true') 'het weghalen zag dat het net al afging (safetynet.txt bestaat)'
            Assert-Equal ([regex]::Replace($outputs['0'], '"age":\d+', '"age":N')) ([regex]::Replace($outputs['1'], '"age":\d+', '"age":N')) 'dezelfde uitvoer als in FullLanguage (op de leeftijd van het bestand na)'
        }
        finally {
            Remove-TestWorkspace -Path $work
        }
    }
}
else {
    'SKIP: powershell.exe ontbreekt; de proef in Constrained Language Mode is niet gedraaid.' | Out-Host
}

Write-TestSummary
