Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Read-EndState.ps1: de eindstand van de firewall op de test-VM (Run Command, SYSTEM), zoals de VM het script draait: Windows PowerShell 5.1, met nepbronnen ($RiseEndStateProviders)
# en tijden uit de voorvoegsels van de pipeline ($RiseEndStateSince en $RiseEndStateSplit). Er verandert niets aan deze machine: het script leest alleen. De proeven met de echte bronnen
# (alleen lezen) staan hier waar dat veilig is (netsh, het register, een WaAppAgent.log in een tijdelijke map). De gegevens zijn gemaakt: de GUID's zijn synthetisch en wat een profielmap
# of een e-mailadres lijkt, wordt hier opgebouwd, zodat geen bestand in de repository zoiets bevat. De pipeline-kant (ConvertFrom-EndStateOutput en de sectie) staat in Test-BuildEndState.ps1.

$runcommand = Join-Path (Get-ImageRoot) 'build\runcommand'
$endScript = Join-Path $runcommand 'Read-EndState.ps1'
$netScript = Join-Path $runcommand 'SafetyNet.ps1'
$windowsPowerShell = Get-Command powershell.exe -ErrorAction SilentlyContinue

$guid = '00000000-0000-0000-0000-000000000501'
$mail = 'jan.jansen' + '@' + 'example.com'
$userFolder = 'C:\' + 'Users\' + 'jan.jansen' + '\AppData'

# De nepbronnen als tekst, zodat dezelfde bronnen ook in een kindproces in Constrained Language Mode draaien. $Record is een hashtable van de test.
$endProviderText = @'
$RiseEndStateProviders = @{
    Now = { [datetime] '2026-12-24T16:40:00Z' }
    AuditGet = { if ($Record.ContainsKey('Audit')) { [string] $Record['Audit'] } else { 'Failure' } }
    Profiles = { @(@{ Name = 'Domain'; Enabled = 'True'; In = 'Block'; Out = 'Block' }, @{ Name = 'Private'; Enabled = 'True'; In = 'Block'; Out = 'Block' }, @{ Name = 'Public'; Enabled = 'True'; In = 'Block'; Out = 'Block' }) }
    ProfilesNetsh = { throw 'terugval ProfilesNetsh niet verwacht' }
    RiseRules = { @{ Total = 14; Enabled = 14 } }
    RiseRulesRegistry = { throw 'terugval RiseRulesRegistry niet verwacht' }
    Events = {
        param($Log, $Ids, $Since, $Max)
        $Record.Calls = $Record.Calls + ('Events ' + $Log + ' ' + ($Ids -join ',') + ' max ' + $Max)
        $Record.EventsSince = $Since
        $mode = 'groups'
        if ($Record.ContainsKey('EventMode')) { $mode = [string] $Record['EventMode'] }
        if ($mode -eq 'throws') { throw 'logboek Security kapot' }
        if ($mode -eq 'none') { return @() }
        $agentApp = '\device\harddiskvolume4\windowsazure\guestagent_2.7.41491.1180_2026-12-24_150210\waappagent.exe'
        $svc = '\device\harddiskvolume4\windows\system32\svchost.exe'
        $r = @()
        if ($mode -eq 'many') {
            for ($i = 1; $i -le 40; $i++) { $r += @{ Time = ([datetime] '2026-12-24T16:35:00Z').AddSeconds(-1 * $i); Id = 5157; Props = @('1234', $svc, '%%14593', '10.0.0.4', '49152', ('203.0.113.' + $i), '443', '6', '9', '%%14610', '48'); Message = '' } }
            return $r
        }
        if ($mode -eq 'cap') {
            for ($i = 1; $i -le 3000; $i++) { $r += @{ Time = [datetime] '2026-12-24T16:35:00Z'; Id = 5157; Props = @('1234', $svc, '%%14593', '10.0.0.4', '49152', '203.0.113.7', '443', '6', '9', '%%14610', '48'); Message = '' } }
            return $r
        }
        for ($i = 0; $i -lt 5; $i++) { $r += @{ Time = ([datetime] '2026-12-24T16:35:00Z').AddSeconds(-1 * $i); Id = 5157; Props = @('1234', $agentApp, '%%14593', '10.0.0.4', '49152', '168.63.129.16', '80', '6', '7', '%%14610', '48'); Message = '' } }
        for ($i = 0; $i -lt 3; $i++) { $r += @{ Time = ([datetime] '2026-12-24T16:20:00Z').AddSeconds(-1 * $i); Id = 5157; Props = @('1234', $svc, '%%14593', '10.0.0.4', '49152', '203.0.113.7', '443', '17', '9', '%%14610', '48'); Message = '' } }
        $r += @{ Time = [datetime] '2026-12-24T16:10:00Z'; Id = 5157; Props = @('77', '\device\harddiskvolume4\users\jan.jansen\appdata\GUIDHERE\x.exe', '%%14592', '10.0.0.4', '49154', '203.0.113.8', '445', '99', '12', '%%14609', '44'); Message = 'MAILHERE' }
        $r += @{ Time = [datetime] '2026-12-24T16:09:00Z'; Id = 5157; Props = @('1'); Message = 'The Windows Filtering Platform has blocked a connection. Application Name: \device\x\z.exe Direction: Outbound Destination Address: 203.0.113.9 Destination Port: 53 Protocol: 6 Filter Run-Time ID: 777' }
        $r += @{ Time = [datetime] '2026-12-24T16:08:00Z'; Id = 5157; Props = @('1234', '\device\harddiskvolume4\program files\windowsapps\microsoft.windowscommunicationsapps_16005.14326.21594.0_x64__8wekyb3d8bbwe\a\very\long\folder\name\that\goes\on\and\on\for\a\while\longprogram.exe', '%%14593', '10.0.0.4', '49152', '198.51.100.5', '8080', '6', '15', '%%14610', '48'); Message = '' }
        $r
    }
    AgentHealth = {
        param($Path, $Now, $WindowMinutes, $TailLines)
        $mode = 'healthy'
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
}
'@

function New-EndProvider {
    param([hashtable] $Override = @{})
    $text = $endProviderText.Replace('GUIDHERE', $guid).Replace('MAILHERE', $mail)
    $block = [scriptblock]::Create($text + "`n`$RiseEndStateProviders")
    $providers = & $block
    foreach ($key in $Override.Keys) { $providers[$key] = $Override[$key] }
    return $providers
}

# Draait Read-EndState.ps1 met nepbronnen. Geeft de uitvoerregels, de tekst, de JSON van de resultaatregel en het Record van de bronnen.
function Invoke-End {
    param([hashtable] $Override = @{}, [hashtable] $RecordInit = @{}, [string] $Since = '2026-12-24T16:03:53Z', [string] $Split = '2026-12-24T16:30:00Z')
    $Record = @{ Calls = @() }
    foreach ($key in $RecordInit.Keys) { $Record[$key] = $RecordInit[$key] }
    $RiseEndStateSince = $Since
    $RiseEndStateSplit = $Split
    $RiseEndStateAgentLog = 'C:\RISE-test\WaAppAgent.log'
    $RiseEndStateProviders = New-EndProvider -Override $Override
    $output = @(& $endScript)
    $last = [string] $output[$output.Count - 1]
    $json = $null
    if ($last -match '^RISE-ENDSTATE (\{.*\})$') { $json = $Matches[1] | ConvertFrom-Json }
    $chars = 0
    foreach ($line in $output) { $chars += ([string] $line).Length + 1 }
    return [pscustomobject]@{ Output = $output; Text = ($output -join "`n"); Last = $last; Json = $json; Record = $Record; Chars = $chars }
}

Invoke-ImageTest -Name 'Read-EndState.ps1: alleen ASCII, LF, geen regel met @ of -, geen constructie die Constrained Language Mode blokkeert' -Action {
    $name = Split-Path -Leaf $endScript
    $bytes = [IO.File]::ReadAllBytes($endScript)
    Assert-Equal 0 @($bytes | Where-Object { $_ -gt 127 }).Count "$name bevat alleen ASCII"
    Assert-Equal 0 @($bytes | Where-Object { $_ -eq 13 }).Count "$name heeft LF als regeleinde"
    Assert-Equal 0 @(Get-Content -LiteralPath $endScript | Where-Object { $_ -match '^[@-]' }).Count "$name heeft geen regel die met @ of - begint (az --scripts @bestand)"
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($endScript, [ref] $tokens, [ref] $errors)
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
    $source = (@(Get-Content -LiteralPath $endScript | Where-Object { $_ -notmatch '^\s*#' }) -join "`n")
    Assert-True ($source -notmatch 'New-Object|Add-Type|\.PSObject|Generic\.List|\[math\]|\[pscustomobject\]|\[array\]|Reverse\(') "$name gebruikt geen New-Object, Add-Type, PSObject, generieke lijsten, [math], [pscustomobject] of [array]"
    Assert-True ((@(Get-Content -LiteralPath $endScript | Select-Object -First 3) -join ' ') -match '^# ') "$name begint met een toelichting"
    Assert-True ($source -notmatch 'Set-NetFirewall|Remove-|Unregister-|Register-|Stop-|Restart-|auditpol.{0,40}/set|netsh.{0,40}\sset\s') "$name verandert niets op de VM: geen Set-, Remove-, Register-, Unregister-, Stop- of Restart-cmdlet en geen auditpol /set of netsh set"
}

Invoke-ImageTest -Name 'Read-EndState.ps1: alle delen, groepen op programma, adres, poort, protocol en filter met het aantal voor en vanaf het begin van de aanvalstest, het besluit en de resultaatregel; compact en gemaskeerd' -Action {
    $run = Invoke-End
    $text = $run.Text
    Assert-Equal 'ENDSTATE begin' $run.Output[0] 'de eerste regel is de markering waaraan de pipeline een afgekapt begin ziet'
    Assert-True ($run.Last -match '^RISE-ENDSTATE \{"ok":true,') 'de laatste regel is de resultaatregel'
    Assert-True ($run.Chars -lt 3700) "de uitvoer past ruim in de 4096 tekens van Run Command ($($run.Chars) tekens)"
    Assert-True ($text.Contains('TIJD nu 2026-12-24 16:40:00Z; 5157 gelezen sinds 2026-12-24 16:03:53Z; de aanvalstest begon om 16:30:00Z')) 'de tijden: nu, het begin van het venster en het begin van de aanvalstest'
    Assert-True ($text.Contains('AUDIT Filtering Platform Connection: Failure')) 'de controle op mislukte verbindingen staat aan'
    Assert-Equal 3 @($run.Output | Where-Object { $_ -match '^PROFIEL (Domain|Private|Public): Enabled=True; In=Block; Out=Block$' }).Count 'de drie profielen, uitgaand Block'
    Assert-True ($text.Contains('REGELS rise-*: 14 ingeschakeld van 14')) 'het aantal regels rise-*'
    Assert-True ($text.Contains('BLOKKADES 5157: 11 gebeurtenissen in 5 groepen; voor de aanvalstest 6, vanaf het begin ervan 5')) "het totaal en de verdeling voor en vanaf het begin van de aanvalstest`n$text"
    Assert-True ($text.Contains('BLOKKADE 5x uit \windowsazure\guestagent_2.7.41491.1180_2026-12-24_150210\waappagent.exe -> 168.63.129.16:80 TCP filter 7 (voor 0, vanaf 5; laatst 16:35:00Z)')) 'de grootste groep: zonder het voorvoegsel van de schijf, met het aantal voor en vanaf het begin van de aanvalstest en de laatste keer'
    Assert-True ($text.Contains('BLOKKADE 3x uit \windows\system32\svchost.exe -> 203.0.113.7:443 UDP filter 9 (voor 3, vanaf 0; laatst 16:20:00Z)')) 'protocol 17 is UDP'
    Assert-True ($text.Contains('BLOKKADE 1x in ') -and $text.Contains('203.0.113.8:445 protocol 99 filter 12')) 'de richting in en een protocol dat geen naam heeft'
    Assert-True ($text.Contains('BLOKKADE 1x uit \device\x\z.exe -> 203.0.113.9:53 TCP filter 777')) 'zonder eigenschappen leest het de tekst van de melding'
    Assert-True ($text -match 'BLOKKADE 1x uit \.\.\.[^ ]*longprogram\.exe -> 198\.51\.100\.5:8080 TCP filter 15') 'een lang pad wordt ingekort tot het einde, met het bestand erbij'
    Assert-True ($text.Contains('\users\<user>\appdata\<id>\x.exe')) 'de map van een gebruiker en een ID zijn gemaskeerd'
    Assert-Equal 5 @($run.Output | Where-Object { $_ -match '^BLOKKADE \d+x ' }).Count 'alle vijf de groepen'
    Assert-True ($text.Contains('AGENT BESLUIT gezond: de agent logt, de heartbeat is vers')) 'het besluit over de agent: gezond'
    Assert-True ($text.Contains('AGENT nieuwste regel 3 seconden oud; laatste heartbeat 40 seconden oud')) 'de leeftijd van de nieuwste regel en van de heartbeat'
    Assert-True ($text.Contains('AGENT venster: de laatste 3 minuten tot 2026-12-24 16:40:00Z; de laatste heartbeat mag hoogstens 5 minuten oud zijn')) 'het venster van het besluit (dezelfde grenzen als het veiligheidsnet)'
    Assert-Equal 'failure' $run.Json.audit 'resultaatregel: audit'
    Assert-True ($run.Json.outbound -eq 'Block' -and $run.Json.firewallOn -eq 'true' -and [int] $run.Json.riseRules -eq 14) 'resultaatregel: uitgaand Block, firewall aan, 14 regels'
    Assert-True ([int] $run.Json.blocked -eq 11 -and [int] $run.Json.blockedBefore -eq 6 -and [int] $run.Json.blockedAfter -eq 5 -and [int] $run.Json.groups -eq 5 -and $run.Json.capped -eq $false) 'resultaatregel: de aantallen'
    Assert-True ($run.Json.agent -eq 'healthy' -and [int] $run.Json.forbidden -eq 0 -and [int] $run.Json.goalState -eq 0 -and [int] $run.Json.newestAge -eq 3 -and [int] $run.Json.heartbeatAge -eq 40) 'resultaatregel: de agent'
    Assert-Equal 1 @($run.Record.Calls | Where-Object { $_ -eq 'Events Security 5157 max 3000' }).Count 'Security 5157 is een keer gelezen, hoogstens 3000 gebeurtenissen'
    Assert-Equal ([datetime] '2026-12-24T16:03:53Z') $run.Record.EventsSince 'vanaf het moment uit het voorvoegsel'
    Assert-Equal 0 @($run.Output | Where-Object { ([string] $_) -cnotmatch '^[\x20-\x7e]*$' }).Count 'alleen ASCII'
    foreach ($secret in $guid, $mail, 'jan.jansen') { Assert-True (-not $text.Contains($secret)) "niet in de uitvoer: $($secret.Substring(0, [Math]::Min(6, $secret.Length)))" }
    Assert-True (@($run.Output | Where-Object { $_ -notlike 'RISE-ENDSTATE *' -and ([string] $_).Length -gt 230 }).Count -eq 0) 'elke regel hoogstens 230 tekens (de resultaatregel niet meegerekend: de pipeline leest haar als JSON)'
}

Invoke-ImageTest -Name 'Read-EndState.ps1: zonder begin van de aanvalstest, met de controle uit en zonder gebeurtenissen, en de grenzen (hoogstens 10 groepen, 3000 gebeurtenissen)' -Action {
    $noSplit = Invoke-End -Split ''
    Assert-True ($noSplit.Json.blockedBefore -eq -1 -and $noSplit.Json.blockedAfter -eq -1 -and [int] $noSplit.Json.blocked -eq 11) 'zonder moment van de aanvalstest is er geen verdeling'
    Assert-True ($noSplit.Text.Contains('BLOKKADE 5x ') -and $noSplit.Text.Contains('(laatst 16:35:00Z)') -and $noSplit.Text -notmatch '\(voor \d+, vanaf') 'en de groepen noemen alleen de laatste keer'
    Assert-True ($noSplit.Text -notmatch 'de aanvalstest begon om') 'het begin van de aanvalstest staat er dan niet'
    $badStamp = Invoke-End -Since 'gisteren; Remove-Item' -Split 'morgen'
    Assert-True ($badStamp.Text.Contains('5157 gelezen sinds 2026-12-24 15:40:00Z') -and $badStamp.Json.blockedBefore -eq -1) 'een tijd die niet de vorm van de pipeline heeft, telt niet: het venster is dan het laatste uur'

    $off = Invoke-End -RecordInit @{ Audit = 'No Auditing'; EventMode = 'none' }
    Assert-True ($off.Json.audit -eq 'none' -and [int] $off.Json.blocked -eq 0 -and [int] $off.Json.groups -eq 0) 'de controle staat uit: geen gebeurtenissen'
    Assert-True ($off.Text.Contains('AUDIT Filtering Platform Connection: No Auditing') -and $off.Text.Contains('BLOKKADES 5157: geen gebeurtenissen, maar de controle op mislukte verbindingen staat niet op Failure: er is NIETS gemeten')) 'en dat zegt de uitvoer: niets gemeten'
    $on = Invoke-End -RecordInit @{ Audit = 'Failure'; EventMode = 'none' }
    Assert-True ($on.Text.Contains('BLOKKADES 5157: geen enkele gebeurtenis sinds dat moment: de controle stond aan en er werd niets geblokkeerd') -and $on.Json.audit -eq 'failure') 'met de controle aan en zonder gebeurtenissen: er werd niets geblokkeerd'
    foreach ($case in @(@{ Setting = 'Success and Failure'; Code = 'both' }, @{ Setting = 'Success'; Code = 'success' }, @{ Setting = 'Geen controle'; Code = 'unknown' })) {
        $variant = Invoke-End -RecordInit @{ Audit = $case.Setting; EventMode = 'none' }
        Assert-Equal $case.Code $variant.Json.audit "de instelling '$($case.Setting)' is code $($case.Code)"
    }
    Assert-True ((Invoke-End -RecordInit @{ Audit = 'Geen controle'; EventMode = 'none' }).Text.Contains('de tekst van de instelling is niet herkend')) 'een instelling in een andere taal wordt gemeld'

    $many = Invoke-End -RecordInit @{ EventMode = 'many' }
    Assert-Equal 10 @($many.Output | Where-Object { $_ -match '^BLOKKADE \d+x ' }).Count 'hoogstens 10 groepen'
    Assert-True ($many.Text.Contains('BLOKKADES 5157: 40 gebeurtenissen in 40 groepen') -and $many.Text.Contains('BLOKKADES nog 30 kleinere groepen niet getoond')) 'het totaal blijft 40 en de rest is genoemd'
    Assert-True ($many.Json.groups -eq 40 -and $many.Chars -lt 3700) "de uitvoer blijft klein ($($many.Chars) tekens)"
    $cap = Invoke-End -RecordInit @{ EventMode = 'cap' }
    Assert-True ($cap.Json.capped -eq $true -and [int] $cap.Json.blocked -eq 3000 -and [int] $cap.Json.groups -eq 1) 'de grens van 3000 gebeurtenissen is bereikt en staat in de resultaatregel'
    Assert-True ($cap.Text.Contains('(de grens van 3000 is bereikt: het zijn er meer)')) 'en in de uitvoer'
    Assert-True ($cap.Text.Contains('BLOKKADE 3000x uit \windows\system32\svchost.exe -> 203.0.113.7:443 TCP filter 9 (voor 0, vanaf 3000;')) 'een groep van 3000 gebeurtenissen'
}

Invoke-ImageTest -Name 'Read-EndState.ps1: een bron die faalt breekt niets af; de resultaatregel is er altijd en elke twijfel over de agent is ongezond' -Action {
    $broken = Invoke-End -Override @{
        AuditGet = { throw 'auditpol kapot' }
        Profiles = { throw 'profielen kapot' }
        ProfilesNetsh = { throw 'netsh kapot' }
        RiseRules = { throw 'regels kapot' }
        RiseRulesRegistry = { throw 'register kapot' }
        Events = { param($Log, $Ids, $Since, $Max) throw 'logboek kapot' }
        AgentHealth = { param($Path, $Now, $WindowMinutes, $TailLines) throw 'WaAppAgent.log kapot' }
    }
    $text = $broken.Text
    foreach ($pattern in 'AUDIT Filtering Platform Connection: niet te lezen \(auditpol kapot\)', 'PROFIELEN niet te lezen \(netsh kapot\)', 'REGELS rise-\*: niet te lezen \(register kapot\)', 'BLOKKADES niet te lezen \(logboek kapot\)', 'AGENT WaAppAgent\.log: niet te lezen \(WaAppAgent\.log kapot\)', 'AGENT BESLUIT ongezond: WaAppAgent\.log is niet te lezen') {
        Assert-True ($text -match $pattern) "een bron die faalt geeft een regel: $pattern`n$text"
    }
    Assert-True ($broken.Json.ok -eq $true -and $broken.Json.audit -eq 'unknown' -and $broken.Json.outbound -eq 'unknown' -and $broken.Json.firewallOn -eq 'unknown' -and [int] $broken.Json.riseRules -eq -1 -and [int] $broken.Json.blocked -eq -1 -and [int] $broken.Json.groups -eq -1) 'wat niet te lezen was, is onbekend (-1 of unknown) in de resultaatregel'
    Assert-True ($broken.Json.agent -eq 'unhealthy' -and [int] $broken.Json.newestAge -eq -1 -and [int] $broken.Json.heartbeatAge -eq -1) 'een log dat niet te lezen is, is een ongezonde agent'
    Assert-True ($broken.Last.StartsWith('RISE-ENDSTATE ')) 'de laatste regel is de resultaatregel'

    $missing = Invoke-End -RecordInit @{ Health = 'missing' }
    Assert-True ($missing.Json.agent -eq 'unhealthy' -and $missing.Text.Contains('AGENT BESLUIT ongezond: WaAppAgent.log bestaat niet')) 'zonder WaAppAgent.log: ongezond'
    $netshOnly = Invoke-End -Override @{
        Profiles = { throw 'The Get-NetFirewallProfile command was found in the module NetSecurity, but the module could not be loaded.' }
        ProfilesNetsh = { @(@{ Name = 'Domain'; Enabled = 'True'; In = 'BlockInbound'; Out = 'Block' }, @{ Name = 'Private'; Enabled = 'True'; In = 'BlockInboundAlways'; Out = 'Block' }, @{ Name = 'Public'; Enabled = 'False'; In = 'AllowInbound'; Out = 'Block' }) }
        RiseRules = { throw 'The Get-NetFirewallRule command was found in the module NetSecurity, but the module could not be loaded.' }
        RiseRulesRegistry = { @{ Total = 5; Enabled = 3 } }
    }
    Assert-True ($netshOnly.Text.Contains('PROFIEL Domain: Enabled=True; In=BlockInbound; Out=Block (netsh)') -and $netshOnly.Text.Contains('PROFIEL Public: Enabled=False; In=AllowInbound; Out=Block (netsh)')) 'zonder NetSecurity zijn de profielen van netsh de terugval'
    Assert-True ($netshOnly.Json.firewallOn -eq 'false' -and $netshOnly.Json.outbound -eq 'Block') 'een profiel dat uit staat, maakt firewallOn false; uitgaand is overal Block'
    Assert-True ($netshOnly.Text.Contains('REGELS rise-*: 3 ingeschakeld van 5 (register)') -and [int] $netshOnly.Json.riseRules -eq 3) 'en het register is de terugval voor de regels'
    $allow = Invoke-End -Override @{ Profiles = { @(@{ Name = 'Domain'; Enabled = 'True'; In = 'Block'; Out = 'Allow' }, @{ Name = 'Private'; Enabled = 'True'; In = 'Block'; Out = 'Block' }) } }
    Assert-Equal 'mixed' $allow.Json.outbound 'uitgaand dat per profiel verschilt, is mixed'
    $open = Invoke-End -Override @{ Profiles = { @(@{ Name = 'Domain'; Enabled = 'True'; In = 'Block'; Out = 'Allow' }) } }
    Assert-Equal 'Allow' $open.Json.outbound 'uitgaand Allow op elk profiel is Allow'
}

Invoke-ImageTest -Name 'Read-EndState.ps1: de grenzen en de bron van het besluit over de agent zijn die van het veiligheidsnet (SafetyNet.ps1)' -Action {
    $endSource = Get-Content -LiteralPath $endScript -Raw
    $netSource = Get-Content -LiteralPath $netScript -Raw
    foreach ($constant in 'HealthWindowMinutes = 3', 'HeartbeatMinutes = 5', 'HealthTailLines = 20000') {
        Assert-True ($endSource.Contains('$script:' + $constant) -and $netSource.Contains('$script:' + $constant)) "beide scripts hebben `$script:$constant"
    }
    $pattern = '(?s)\$script:Default\[''AgentHealth''\] = \{.*?\r?\n\}\r?\n'
    $endProvider = [regex]::Match($endSource, $pattern).Value
    $netProvider = [regex]::Match($netSource, $pattern).Value
    Assert-True ($endProvider.Length -gt 800 -and $netProvider.Length -gt 800) 'de bron AgentHealth is in beide scripts gevonden'
    Assert-Equal $netProvider $endProvider 'de bron AgentHealth is in beide scripts dezelfde tekst: zo is het besluit over de agent aan het einde hetzelfde als dat van het net'
    foreach ($reason in 'forbidden by its access permissions', 'Unable to retrieve the Fabric goal state', 'de agent heeft', 'geen regel met heartbeat in het gelezen deel van WaAppAgent.log', 'de laatste heartbeat is', 'geen regel in WaAppAgent.log heeft een tijd die te lezen is', 'WaAppAgent.log bestaat niet') {
        Assert-True ($endSource.Contains($reason) -and $netSource.Contains($reason)) "beide scripts kennen de reden: $reason"
    }
}

if ($null -ne $windowsPowerShell) {
    Invoke-ImageTest -Name 'Read-EndState.ps1: het besluit met de echte bron (WaAppAgent.log van een tijdelijk bestand), in FullLanguage en in Constrained Language Mode, hetzelfde als het veiligheidsnet' -Action {
        $work = New-TestWorkspace
        try {
            $text = $endProviderText.Replace('GUIDHERE', $guid).Replace('MAILHERE', $mail)
            $log = Join-Path $work 'WaAppAgent.log'
            # De tijden worden hier gemaakt (FullLanguage): de stuurscripts zetten ze als tekst in het kindproces, ook in Constrained Language Mode.
            $base = [datetime] '2026-12-24T16:40:00Z'
            $iso = { param($seconds) '[00000005] ' + $base.AddSeconds(-1 * $seconds).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fff', [Globalization.CultureInfo]::InvariantCulture) + 'Z' }
            $old = { param($seconds) '[00000011] [' + $base.AddSeconds(-1 * $seconds).ToString('MM/dd/yyyy HH:mm:ss.ff', [Globalization.CultureInfo]::InvariantCulture) + ']' }
            $fresh = @(((& $iso 150) + ' [INFO]  Beginning goal state'), ((& $iso 60) + ' [TRACE] saving value Heartbeat to the registry'), ((& $iso 5) + ' [INFO]  Goal state fetched'))
            # De vorm van een geblokkeerde agent zoals de test van 24 december 2026 (run 51571818905) hem op een echte test-VM liet zien: een melding met een tijd, daarna regels zonder tijd
            # (de stacktrace en de ingesloten fouten, waarvan een de tekst 'forbidden by its access permissions' heeft).
            $blockTail = @('   at System.Net.Sockets.Socket.InternalEndConnect(IAsyncResult asyncResult)', '---> (Inner Exception #0) System.Net.Http.HttpRequestException: An error occurred while sending the request. ---> System.Net.WebException: Unable to connect to the remote server ---> System.Net.Sockets.SocketException: An attempt was made to access a socket in a way forbidden by its access permissions 168.63.129.16:80', '   --- End of inner exception stack trace ---')
            $blockHead = { param($seconds) (& $iso $seconds) + ' [WARN]  GetMachineGoalState() failed with exception: System.AggregateException: One or more errors occurred.' }
            $cases = @(
                @{ Name = 'gezond-iso'; Lines = $fresh; Agent = 'healthy' },
                @{ Name = 'gezond-oud'; Lines = @(((& $old 150) + ' [INFO] Beginning goal state'), ((& $old 60) + ' [INFO] Heartbeat: sent'), ((& $old 5) + ' [INFO] Goal state fetched')); Agent = 'healthy' },
                @{ Name = 'forbidden'; Lines = $fresh + ((& $iso 60) + ' [ERROR] An attempt was made to access a socket in a way forbidden by its access permissions 168.63.129.16:80'); Agent = 'unhealthy'; Forbidden = 1 },
                @{ Name = 'forbidden-oud'; Lines = $fresh + ((& $iso 600) + ' [ERROR] An attempt was made to access a socket in a way forbidden by its access permissions 168.63.129.16:80'); Agent = 'healthy' },
                @{ Name = 'goal'; Lines = $fresh + ((& $iso 30) + ' [WARN]  Unable to retrieve the Fabric goal state: de verbinding is geweigerd'); Agent = 'unhealthy'; GoalState = 1 },
                @{ Name = 'echt-blokkade'; Lines = @(((& $iso 150) + ' [INFO]  Beginning goal state'), ((& $iso 60) + ' [TRACE] saving value Heartbeat to the registry'), (& $blockHead 20)) + $blockTail; Agent = 'unhealthy'; Forbidden = 1 },
                @{ Name = 'echt-blokkade-oud'; Lines = @((& $blockHead 600)) + $blockTail + @(((& $iso 150) + ' [INFO]  Beginning goal state'), ((& $iso 60) + ' [TRACE] saving value Heartbeat to the registry'), ((& $iso 5) + ' [INFO]  Goal state fetched')); Agent = 'healthy' },
                @{ Name = 'echt-goal'; Lines = $fresh + ((& $iso 12) + ' [WARN]  [RemoteAccessRequestExecutor] Unable to retrieve the Fabric goal state. Will retry in the next interval.') + ((& $iso 8) + ' [ERROR] Unable to retrieve the Fabric goal state. Will retry in the next interval.'); Agent = 'unhealthy'; GoalState = 2 },
                @{ Name = 'stil'; Lines = @(((& $iso 700) + ' [INFO]  Beginning goal state'), ((& $iso 650) + ' [TRACE] saving value Heartbeat')); Agent = 'unhealthy'; NewestAge = 650 },
                @{ Name = 'heartbeat-oud'; Lines = @(((& $iso 420) + ' [TRACE] saving value Heartbeat'), ((& $iso 5) + ' [INFO]  Goal state fetched')); Agent = 'unhealthy'; HeartbeatAge = 420 },
                @{ Name = 'geen-heartbeat'; Lines = @(((& $iso 60) + ' [INFO]  Beginning goal state'), ((& $iso 5) + ' [INFO]  Goal state fetched')); Agent = 'unhealthy' },
                @{ Name = 'zonder-tijd'; Lines = @('rommel zonder tijd', 'nog meer rommel met heartbeat'); Agent = 'unhealthy' },
                @{ Name = 'ontbreekt'; Lines = $null; Agent = 'unhealthy' }
            )
            $driver = New-Object System.Collections.Generic.List[string]
            $driver.Add('$ErrorActionPreference = ''Stop''')
            $driver.Add('$Record = @{ Calls = @(); EventMode = ''none'' }')
            $driver.Add($text)
            $driver.Add('$RiseEndStateProviders.Remove(''AgentHealth'')')
            $driver.Add('$RiseEndStateAgentLog = ''' + $log + '''')
            $driver.Add('$RiseEndStateSince = ''2026-12-24T16:03:53Z''')
            $driver.Add('$RiseEndStateSplit = ''''')
            $driver.Add('$RiseEndStateResults = $env:RISE_TEST_RESULTS')
            $driver.Add('if ($env:RISE_TEST_CLM -eq ''1'') { $ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage'' }')
            foreach ($case in $cases) {
                if ($null -eq $case.Lines) { $driver.Add('if (Test-Path -LiteralPath $RiseEndStateAgentLog) { Remove-Item -LiteralPath $RiseEndStateAgentLog -Force }') }
                else {
                    $lineText = (@($case.Lines | ForEach-Object { "'" + ([string] $_).Replace("'", "''") + "'" }) -join ', ')
                    $driver.Add('Set-Content -LiteralPath $RiseEndStateAgentLog -Value @(' + $lineText + ') -Encoding Ascii')
                }
                $driver.Add('Add-Content -LiteralPath $RiseEndStateResults -Value ''CASE ' + $case.Name + ''' -Encoding Ascii')
                $driver.Add('@(& ''' + $endScript + ''') | Where-Object { $_ -like ''AGENT BESLUIT*'' -or $_ -like ''RISE-ENDSTATE *'' } | Add-Content -LiteralPath $RiseEndStateResults -Encoding Ascii')
            }
            $file = Join-Path $work 'driver.ps1'
            [IO.File]::WriteAllText($file, ($driver -join "`n"), (New-Object System.Text.UTF8Encoding($false)))
            foreach ($clm in '0', '1') {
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
                    $jsonLine = @($lines | Where-Object { $_ -like 'RISE-ENDSTATE *' })
                    Assert-Equal 1 $jsonLine.Count "$mode, $($case.Name): een resultaatregel"
                    $json = ($jsonLine[0] -replace '^RISE-ENDSTATE ', '') | ConvertFrom-Json
                    Assert-Equal $case.Agent $json.agent "$mode, $($case.Name): het besluit klopt (${lines})"
                    $verdictLine = @($lines | Where-Object { $_ -like 'AGENT BESLUIT*' })
                    Assert-True ($verdictLine.Count -eq 1 -and $verdictLine[0] -match $(if ($case.Agent -eq 'healthy') { '^AGENT BESLUIT gezond: ' } else { '^AGENT BESLUIT ongezond: ' })) "$mode, $($case.Name): de regel van het besluit ($($verdictLine -join ' | '))"
                    if ($case.ContainsKey('Forbidden')) { Assert-Equal $case.Forbidden ([int] $json.forbidden) "$mode, $($case.Name): het aantal regels met forbidden by its access permissions" }
                    if ($case.ContainsKey('GoalState')) { Assert-Equal $case.GoalState ([int] $json.goalState) "$mode, $($case.Name): het aantal regels met Unable to retrieve the Fabric goal state" }
                    if ($case.ContainsKey('NewestAge')) { Assert-Equal $case.NewestAge ([int] $json.newestAge) "$mode, $($case.Name): de leeftijd van de nieuwste regel" }
                    if ($case.ContainsKey('HeartbeatAge')) { Assert-Equal $case.HeartbeatAge ([int] $json.heartbeatAge) "$mode, $($case.Name): de leeftijd van de heartbeat" }
                }
            }
        }
        finally {
            Remove-TestWorkspace -Path $work
        }
    }

    Invoke-ImageTest -Name 'Constrained Language Mode: de eindstand draait met de nepbronnen in een kindproces zonder blokkade en geeft dezelfde uitvoer als in FullLanguage' -Action {
        $work = New-TestWorkspace
        try {
            $text = $endProviderText.Replace('GUIDHERE', $guid).Replace('MAILHERE', $mail)
            $driver = New-Object System.Collections.Generic.List[string]
            $driver.Add('$ErrorActionPreference = ''Stop''')
            $driver.Add('$Record = @{ Calls = @() }')
            $driver.Add($text)
            $driver.Add('$RiseEndStateAgentLog = ''' + (Join-Path $work 'WaAppAgent.log') + '''')
            $driver.Add('$RiseEndStateSince = ''2026-12-24T16:03:53Z''')
            $driver.Add('$RiseEndStateSplit = ''2026-12-24T16:30:00Z''')
            $driver.Add('if ($env:RISE_TEST_CLM -eq ''1'') { $ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage'' }')
            $driver.Add('& ''' + $endScript + '''')
            $file = Join-Path $work 'driver.ps1'
            [IO.File]::WriteAllText($file, ($driver -join "`n"), (New-Object System.Text.UTF8Encoding($false)))
            $outputs = @{}
            foreach ($clm in '0', '1') {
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
            Assert-True ($outputs['1'] -match '(?m)^ENDSTATE begin' -and $outputs['1'] -match '(?m)^RISE-ENDSTATE \{"ok":true,"audit":"failure"') 'de eindstand ging door tot de resultaatregel'
            Assert-True ($outputs['1'] -match '(?m)^BLOKKADE 5x uit ') 'ook de groepen zijn er'
            Assert-Equal $outputs['0'] $outputs['1'] 'dezelfde uitvoer als in FullLanguage'
        }
        finally {
            Remove-TestWorkspace -Path $work
        }
    }

    Invoke-ImageTest -Name 'Read-EndState.ps1 met de echte terugvallen (alleen lezen): netsh en het register geven drie profielen en een aantal regels, en een log dat er niet is, is ongezond' -Action {
        # Alleen de lezende terugvallen zijn echt (de standaardbronnen van het script); de cmdlets zijn uitgezet. De controle op mislukte verbindingen en Security vragen beheerdersrechten:
        # zonder die rechten geven ze een regel met de reden, en dat mag het script niet laten afbreken.
        $provider = New-EndProvider -Override @{}
        foreach ($name in 'ProfilesNetsh', 'RiseRulesRegistry', 'AgentHealth', 'AuditGet', 'Events', 'Now') { $provider.Remove($name) }
        $provider['Profiles'] = { throw 'cmdlet niet gebruikt in deze toets' }
        $provider['RiseRules'] = { throw 'cmdlet niet gebruikt in deze toets' }
        $work = New-TestWorkspace
        try {
            $Record = @{ Calls = @() }
            $RiseEndStateProviders = $provider
            $RiseEndStateAgentLog = Join-Path $work 'bestaat-niet\WaAppAgent.log'
            $RiseEndStateSince = '2026-12-24T16:03:53Z'
            $RiseEndStateSplit = ''
            $output = @(& $endScript)
            $profileLines = @($output | Where-Object { $_ -match '^PROFIEL ' })
            Assert-Equal 3 $profileLines.Count 'drie profielen van netsh'
            foreach ($line in $profileLines) {
                Assert-True ($line -match '^PROFIEL (Domain|Private|Public): Enabled=(True|False|onbekend); In=(Allow|Block)Inbound(Always)?; Out=(Allow|Block) \(netsh\)$') "een profiel met de woorden van netsh: $line"
            }
            Assert-Equal 1 @($output | Where-Object { $_ -match '^REGELS rise-\*: \d+ ingeschakeld van \d+ \(register\)$' }).Count 'het aantal regels rise-* komt uit het register'
            Assert-True ($output -contains 'AGENT BESLUIT ongezond: WaAppAgent.log bestaat niet') 'een WaAppAgent.log dat er niet is, is ongezond'
            Assert-True ($output[$output.Count - 1] -match '^RISE-ENDSTATE \{"ok":true,"audit":"(none|success|failure|both|unknown)","outbound":"(Block|Allow|mixed)","firewallOn":"(true|false|unknown)","riseRules":\d+,') 'de resultaatregel is geldig, ook zonder beheerdersrechten'
            Assert-Equal 0 @($output | Where-Object { ([string] $_) -cnotmatch '^[\x20-\x7e]*$' }).Count 'alleen ASCII'
            Assert-True (@($output | Where-Object { $_ -notlike 'RISE-ENDSTATE *' -and ([string] $_).Length -gt 230 }).Count -eq 0) 'elke regel hoogstens 230 tekens'
        }
        finally { Remove-TestWorkspace -Path $work }
    }
}
else {
    'SKIP: powershell.exe ontbreekt; de proeven in Constrained Language Mode zijn niet gedraaid.' | Out-Host
}

Write-TestSummary
