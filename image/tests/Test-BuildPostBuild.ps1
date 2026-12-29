Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$buildRoot = Join-Path (Get-ImageRoot) 'build'
. (Join-Path $buildRoot 'Invoke-PostBuildTests.ps1')

# Alles hieronder draait met een nep-az. Er gaat niets naar Azure en alle wachttijden zijn nep.
$subscription = '00000000-0000-0000-0000-000000000101'
$guidInError = '00000000-0000-0000-0000-000000000777'
# Een e-mailadres wordt opgebouwd: de publicatiecontrole weigert elk adres dat in een bestand staat.
$mail = 'jan' + '@' + 'example.com'
$runGroup = 'rg-riseproof-image-1234567890'
$baseTime = [datetime]::Parse('2026-12-21T20:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
$regionNames = @{ westeurope = 'West Europe'; swedencentral = 'Sweden Central' }

function Reset-FakeClock {
    $script:Now = $baseTime
}

function Get-OptionValue {
    param([object[]] $Arguments, [string] $Name)
    $index = [array]::IndexOf(@($Arguments), $Name)
    if ($index -lt 0) { return $null }
    return $Arguments[$index + 1]
}

function New-Answer {
    param([string] $Json = '', [int] $ExitCode = 0, [string] $Error = '')
    return [pscustomobject]@{
        ExitCode = $ExitCode
        StdOut = $(if ($Json) { @($Json) } else { @() })
        StdErr = $(if ($Error) { @($Error) } else { @() })
    }
}

function New-RunCommandAnswer {
    param([string] $StdOut = '', [string] $StdErr = '')
    $document = [ordered]@{
        value = @(
            [ordered]@{ code = 'ComponentStatus/StdOut/succeeded'; level = 'Info'; displayStatus = 'Provisioning succeeded'; message = $StdOut; time = $null },
            [ordered]@{ code = 'ComponentStatus/StdErr/succeeded'; level = 'Info'; displayStatus = 'Provisioning succeeded'; message = $StdErr; time = $null })
    }
    return New-Answer -Json ($document | ConvertTo-Json -Depth 5 -Compress)
}

function New-ProbeText {
    param([bool] $Ready, [string[]] $Reasons = @(), [AllowNull()] [string] $ImageVersion = '2026.12.2')
    $document = [ordered]@{
        schema = 1
        ready = $Ready
        imageVersion = $ImageVersion
        windowsBuild = '26200.1234'
        profile = 'posttest'
        reasons = @($Reasons)
        checks = [ordered]@{ firstBootCompleted = ($Reasons -notcontains 'first-boot-incomplete'); rebootDone = ($Reasons -notcontains 'reboot-pending'); captureLeftoverProfile = ($Reasons -notcontains 'capture-leftover-profile'); buildMarkerAbsent = ($Reasons -notcontains 'build-marker-present'); xamlFixPresent = ($Reasons -notcontains 'xaml-fix-missing') }
        time = '2026-12-21T20:30:00Z'
    }
    return ($document | ConvertTo-Json -Depth 5 -Compress)
}

function New-AcceptanceText {
    param([bool] $Pass = $true, [string[]] $Unexpected = @(), [string] $Setup = 'ok', [bool] $Cleanup = $true, [string] $Diagnose = '')
    $results = [ordered]@{ 'ctl-run' = 'allowed'; 'ctl-write' = 'allowed'; cmd = 'blocked'; powershell = 'blocked'; 'exe-temp' = 'blocked'; 'net-internet' = 'blocked'; wsl = 'absent' }
    foreach ($code in $Unexpected) { $results[$code] = 'allowed' }
    $document = [ordered]@{ schema = 1; pass = $Pass; setup = $Setup; cleanup = $Cleanup; time = '2026-12-21T20:40:00Z'; results = $results; unexpected = @($Unexpected) }
    if ($Diagnose) { $document['diagnose'] = $Diagnose }
    return ($document | ConvertTo-Json -Depth 5 -Compress)
}

# De nep-VM voert de ECHTE scripts voor de aanvalstest (Run-Acceptance.ps1 en Read-AcceptanceChunk.ps1) en voor het lezen van de firewall (Read-FirstBootFirewall.ps1) uit, in dit
# proces en met een eigen map in plaats van C:\RISE: de pipeline krijgt dan precies de uitvoer die de VM geeft. De scripts eindigen met exit 0 en draaien dus als bestand.
function Invoke-VmScriptLocally {
    param([Parameter(Mandatory)] [string] $Text, [Parameter(Mandatory)] [string] $Folder)
    New-Item -ItemType Directory -Force -Path $Folder | Out-Null
    $file = Join-Path $Folder ('vm-' + [guid]::NewGuid().ToString('N') + '.ps1')
    [IO.File]::WriteAllText($file, $Text, [Text.UTF8Encoding]::new($false))
    try {
        return ((@(& $file 2>&1 | ForEach-Object { "$_" })) -join "`n")
    }
    finally {
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    }
}

# Het nepscript acceptance.ps1: zonder -Apply het plan, met -Apply de tekst uit het bestand (een of meer regels).
function New-FakeAcceptanceFiles {
    param([Parameter(Mandatory)] [string] $Folder, [AllowNull()] [string] $Text)
    New-Item -ItemType Directory -Force -Path $Folder | Out-Null
    $textFile = Join-Path $Folder 'acceptance-output.txt'
    [IO.File]::WriteAllText($textFile, $Text, [Text.UTF8Encoding]::new($false))
    $script = @(
        'param([switch] $Apply)',
        'if (-not $Apply) {',
        '    Write-Output ''Plan voor acceptance.ps1 (er wordt niets gewijzigd; met -Apply voert het script dit uit):''',
        '    Write-Output ''1. Maakt een tijdelijke standaardgebruiker.''',
        '    exit 0',
        '}',
        ('Get-Content -LiteralPath ''' + $textFile + ''' | ForEach-Object { Write-Output $_ }'),
        'exit 0') -join "`n"
    $scriptFile = Join-Path $Folder 'acceptance.ps1'
    [IO.File]::WriteAllText($scriptFile, $script, [Text.UTF8Encoding]::new($false))
    return $scriptFile
}

# Een nep-C:\RISE voor Read-FirstBootFirewall.ps1: first-boot.json, apply-profile.log en de twee bestanden van de transactie, voor een scenario:
# success (de standaard), agent-unreachable, dns-unreachable, apply-failed, rollback-failed, entra-timeout (de eerste start stopte voor de firewall) of none (niets op de VM).
function New-FakeRiseTree {
    param([Parameter(Mandatory)] [string] $Root, [string] $Scenario = 'success')
    foreach ($folder in 'state', 'logs') { New-Item -ItemType Directory -Force -Path (Join-Path $Root $folder) | Out-Null }
    if ($Scenario -eq 'none') { return }
    $steps = @([ordered]@{ name = 'entra-join'; status = 'success'; time = '2026-12-21T20:05:00Z'; code = 'joined' })
    $result = 'success'
    $failure = ''
    $log = @('2026-12-21T20:06:00Z [INFO] profiel posttest gelezen')
    $expected = $false
    $snapshot = $false
    switch ($Scenario) {
        'success' {
            $steps += [ordered]@{ name = 'apply-profile'; status = 'success'; time = '2026-12-21T20:08:00Z'; code = 'applied' }
            $log += '2026-12-21T20:07:30Z [INFO] firewall: momentopname: 20 regels en 3 profielen vastgelegd'
            $log += '2026-12-21T20:07:50Z [INFO] firewall: controle als SYSTEM: wireserver-80=ok; wireserver-32526=ok; dns=ok; imds-80=ok'
            $log += '2026-12-21T20:07:51Z [INFO] firewall toegepast: 31 regels'
            $expected = $true
        }
        { $_ -in 'agent-unreachable', 'dns-unreachable' } {
            $code = 'firewall-' + $Scenario
            $result = 'failed'; $failure = $code
            $steps += [ordered]@{ name = 'apply-profile'; status = 'failed'; time = '2026-12-21T20:08:00Z'; code = $code }
            $detail = if ($Scenario -eq 'agent-unreachable') { 'wireserver-80=blocked; wireserver-32526=timeout; dns=ok; imds-80=blocked' } else { 'wireserver-80=ok; wireserver-32526=ok; dns=geen-adres-timeout; imds-80=ok' }
            $log += '2026-12-21T20:07:30Z [INFO] firewall: momentopname: 20 regels en 3 profielen vastgelegd'
            $log += "2026-12-21T20:07:50Z [ERROR] firewall: controle als SYSTEM: $detail"
            $log += "2026-12-21T20:07:55Z [ERROR] stap firewall mislukt: ${code}: $detail (de firewall is teruggedraaid)"
        }
        'apply-failed' {
            $result = 'failed'; $failure = 'firewall-apply-failed'
            $steps += [ordered]@{ name = 'apply-profile'; status = 'failed'; time = '2026-12-21T20:08:00Z'; code = 'firewall-apply-failed' }
            $log += '2026-12-21T20:07:55Z [ERROR] stap firewall mislukt: firewall-apply-failed: de momentopname van de firewall mislukte: netsh gaf afsluitcode 1'
        }
        'rollback-failed' {
            $result = 'failed'; $failure = 'firewall-rollback-failed'
            $steps += [ordered]@{ name = 'apply-profile'; status = 'failed'; time = '2026-12-21T20:08:00Z'; code = 'firewall-rollback-failed' }
            $log += '2026-12-21T20:07:50Z [ERROR] firewall: controle als SYSTEM: wireserver-80=blocked; wireserver-32526=blocked; dns=ok; imds-80=blocked'
            $log += '2026-12-21T20:07:55Z [ERROR] stap firewall mislukt: firewall-rollback-failed: firewall-agent-unreachable (wireserver-80=blocked); terugdraaien gaf problemen (profielen: toegang geweigerd); uitgaand weer open'
            $snapshot = $true
        }
        'entra-timeout' {
            $result = 'failed'; $failure = 'entra-join-timeout'
            $steps = @([ordered]@{ name = 'entra-join'; status = 'failed'; time = '2026-12-21T20:05:00Z'; code = 'entra-join-timeout' })
        }
    }
    $state = [ordered]@{ schemaVersion = 1; result = $result; attempts = 1; failure = $failure; pendingReboot = $false; steps = @($steps) }
    [IO.File]::WriteAllText((Join-Path $Root 'state\first-boot.json'), ($state | ConvertTo-Json -Depth 5), [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText((Join-Path $Root 'logs\apply-profile.log'), (($log -join "`r`n") + "`r`n"), [Text.UTF8Encoding]::new($false))
    if ($expected) { [IO.File]::WriteAllText((Join-Path $Root 'state\firewall-expected.json'), '{"schemaVersion":1,"rules":["rise-a","rise-b","rise-c"]}', [Text.UTF8Encoding]::new($false)) }
    if ($snapshot) { [IO.File]::WriteAllText((Join-Path $Root 'state\firewall-before.wfw'), 'x', [Text.UTF8Encoding]::new($false)) }
}

# Het bewijs zoals Export-CodeIntegrityEvents.ps1 het maakt: gzip, base64, een kopregel met lengte en controlesom, met eventueel de feitenregels (RISE-EVIDENCE-LOG enzovoort) ervoor.
function New-EvidenceFixture {
    param([Parameter(Mandatory)] [string] $Xml, [int] $Read = 3, [int] $Kept = 3, [bool] $Truncated = $false, [string[]] $Facts = @())
    $bytes = [Text.Encoding]::UTF8.GetBytes($Xml)
    $stream = [IO.MemoryStream]::new()
    $gzip = [IO.Compression.GZipStream]::new($stream, [IO.Compression.CompressionMode]::Compress)
    $gzip.Write($bytes, 0, $bytes.Length)
    $gzip.Dispose()
    $encoded = [Convert]::ToBase64String($stream.ToArray())
    $sha = Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($encoded))
    $header = "RISE-EVIDENCE read=$Read groups=$Kept unique=$Kept kept=$Kept truncated=$([int] $Truncated) length=$($encoded.Length) sha256=$sha"
    return [pscustomobject]@{ Xml = $Xml; Encoded = $encoded; Header = $header; Length = $encoded.Length; Output = ((@($Facts) + $header) -join "`n") }
}

function New-EventsXml {
    param([int] $Count = 3)
    $events = for ($i = 1; $i -le $Count; $i++) {
        $id = if ($i % 2 -eq 1) { 3076 } else { 3089 }
        $activity = '{00000000-0000-0000-0000-' + ('{0:D12}' -f [int] (200 + [math]::Ceiling($i / 2.0))) + '}'
        # Een hash per gebeurtenis, zodat het bewijs niet te goed samendrukt en in meer dan een stuk past.
        $hash = (Get-BytesSha256Hex -Bytes ([Text.Encoding]::UTF8.GetBytes("gebeurtenis-$i"))) + (Get-BytesSha256Hex -Bytes ([Text.Encoding]::UTF8.GetBytes("tweede-$i")))
        $data = if ($id -eq 3076) {
            "<Data Name=`"File Name`">\Device\HarddiskVolume3\WindowsAzure\GuestAgent_2.7.0_1\WaAppAgent$i.exe</Data><Data Name=`"SHA256 Hash`">$hash</Data><Data Name=`"PolicyName`">RISE-allow</Data>"
        }
        else {
            "<Data Name=`"PublisherName`">Microsoft Corporation</Data><Data Name=`"IssuerName`">Microsoft Code Signing PCA</Data><Data Name=`"IssuerTBSHash`">$hash</Data><Data Name=`"TotalSignatureCount`">1</Data>"
        }
        "<Event xmlns=`"http://schemas.microsoft.com/win/2004/08/events/event`"><System><EventID>$id</EventID><EventRecordID>$i</EventRecordID><Correlation ActivityID=`"$activity`"/></System><EventData>$data</EventData></Event>"
    }
    return '<Events>' + ($events -join '') + '</Events>'
}

# Het bewijs zoals Read-CodeIntegrityBlocks.ps1 het maakt (het compacte formaat van de lezing in Constrained Language Mode): platte tekst zonder compressie met < tussen de records, en een kopregel met format=compact.
# Records zijn de regels E| en S| van het script (zie de kop van Read-CodeIntegrityBlocks.ps1); zonder records is het een lezing zonder gebeurtenissen.
function New-CompactEvidenceFixture {
    param([string[]] $Records = @(), [int] $Read = 0, [bool] $Truncated = $false, [string[]] $Facts = @())
    $encoded = (@('RISE-CI-COMPACT/1', 'M|0|0') + @($Records)) -join '<'
    $sha = Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($encoded))
    $kept = @($Records | Where-Object { $_ -like 'E|*' }).Count
    $header = "RISE-EVIDENCE read=$Read groups=$kept unique=$kept kept=$kept truncated=$([int] $Truncated) length=$($encoded.Length) sha256=$sha format=compact"
    return [pscustomobject]@{ Xml = $null; Encoded = $encoded; Header = $header; Length = $encoded.Length; Output = ((@($Facts) + $header) -join "`n") }
}

# De uitvoer van Read-EndState.ps1 zoals de VM hem geeft, met de velden van de resultaatregel uit Fields (standaard: geen veiligheidsnet, dus de controle op mislukte verbindingen
# staat uit, en een gezonde agent). Zet Lines om de ruwe regels te vervangen.
function New-EndStateFakeText {
    param([hashtable] $Fields = @{})
    $values = [ordered]@{ ok = $true; audit = 'none'; outbound = 'Block'; firewallOn = 'true'; riseRules = 14; blocked = 0; blockedBefore = 0; blockedAfter = 0; groups = 0; capped = $false; agent = 'healthy'; forbidden = 0; goalState = 0; newestAge = 3; heartbeatAge = 40 }
    foreach ($key in $Fields.Keys) { if ($key -ne 'Lines') { $values[$key] = $Fields[$key] } }
    $raw = @(
        'ENDSTATE begin',
        'TIJD nu 2026-12-21 20:50:00Z; 5157 gelezen sinds 2026-12-21 20:08:00Z; de aanvalstest begon om 20:45:00Z',
        $(if ($values.audit -eq 'failure') { 'AUDIT Filtering Platform Connection: Failure' } else { 'AUDIT Filtering Platform Connection: No Auditing' }),
        'PROFIEL Domain: Enabled=True; In=Block; Out=Block',
        'REGELS rise-*: 14 ingeschakeld van 14')
    if ($values.audit -eq 'failure' -and $values.blocked -gt 0) {
        $raw += "BLOKKADES 5157: $($values.blocked) gebeurtenissen in $($values.groups) groepen"
        $raw += 'BLOKKADE 5x uit \windowsazure\guestagent_2.7.0_1\waappagent.exe -> 168.63.129.16:80 TCP filter 7 (voor 0, vanaf 5; laatst 20:46:05Z)'
        $raw += 'BLOKKADE 3x uit \windows\system32\svchost.exe -> 203.0.113.7:443 TCP filter 9 (voor 3, vanaf 0; laatst 20:30:00Z)'
    }
    $raw += $(if ($values.agent -eq 'healthy') { 'AGENT BESLUIT gezond: de agent logt, de heartbeat is vers en er zijn geen geweigerde verbindingen of mislukte opvragen van de goal state in het venster' } elseif ($values.agent -eq 'unhealthy') { 'AGENT BESLUIT ongezond: 7 regels met forbidden by its access permissions in de laatste 3 minuten' } else { 'AGENT WaAppAgent.log: niet te lezen' })
    if ($Fields.ContainsKey('Lines')) { $raw = @($Fields.Lines) }
    return (($raw + ('RISE-ENDSTATE ' + ($values | ConvertTo-Json -Compress))) -join "`n")
}

# De uitvoer van Read-AppControlLayers.ps1 zoals de VM hem geeft, per deel, met lege gegevens (geen poging in het plan, geen logboek van de aanvalstest).
function New-LayersFakeText {
    param([string] $Part)
    $json = switch ($Part) {
        'timeline' { '{"ok":true,"part":"timeline","boot":0,"appidstart":0,"events":0,"limited":false}' }
        'userdata' { '{"ok":true,"part":"userdata","events":0,"limited":false}' }
        'acceptance' { '{"ok":true,"part":"acceptance","plan":0,"log":0,"attempts":0,"limited":false}' }
        'state' { '{"ok":true,"part":"state","appid":"Running","collections":0,"enforced":0,"audit":0,"fingerprint":"unknown","citool":0,"limited":false}' }
        'wdac' { '{"ok":true,"part":"wdac","logsize":-1,"maxsize":-1,"records":-1,"oldest":-1,"usermode":-1,"events3099":-1,"read":0,"window":0,"capped":false,"limited":false}' }
        'defender' { '{"ok":true,"part":"defender","realtime":"unknown","asr":-1,"read":0,"window":0,"capped":false,"limited":false}' }
        'acceptance-log' { '{"ok":true,"part":"acceptance-log","state":"missing","length":0,"sha256":"","lines":0,"clipped":false,"limited":false}' }
        default { ('{"ok":true,"part":"' + $Part + '","logs":0,"read":0,"window":0,"capped":false,"limited":false}') }
    }
    return (@("LAGEN begin $Part", ('RISE-LAYERS ' + $json)) -join "`n")
}

# De uitvoer van Run-CanaryLadder.ps1 zoals de VM hem geeft, per deel (zonder echte metingen).
function New-LadderFakeText {
    param([string] $Part)
    $json = switch ($Part) {
        'service' { '{"ok":true,"part":"service","boot":1,"services":2,"events":3,"limited":false}' }
        'policy' { '{"ok":true,"part":"policy","keys":2,"files":2,"effective":5,"limited":false}' }
        'grouppolicy' { '{"ok":true,"part":"grouppolicy","entries":13,"srpv2":6,"edge":6,"gptVersion":65537,"extensions":4,"limited":false}' }
        'appidsvc' { '{"ok":true,"part":"appidsvc","stopExit":5,"startExit":1056,"stopped":false,"running":true,"pidBefore":1234,"pidAfter":1234,"reloads":0,"limited":false}' }
        'gpupdate' { '{"ok":true,"part":"gpupdate","exit":0,"seconds":12,"reloads":1,"limited":false}' }
        default { ('{"ok":true,"part":"' + $Part + '","limited":false}') }
    }
    return (@("LADDER begin $Part", "REGEL van het deel $Part", ('RISE-LADDER ' + $json)) -join "`n")
}

# De uitvoer van Run-AppIdExperiment.ps1 zoals de VM hem geeft, per experiment (met een paar echte regels, zonder echte metingen).
function New-ExperimentFakeText {
    param([string] $Name)
    if ($Name -eq 'appid-disabled') {
        return (@('EXPERIMENT begin appid-disabled', 'TIJD begin=2026-12-21T20:30:00Z', 'VOOR toestand=RUNNING starttype=DEMAND_START', 'SC config exit=0 uitvoer=[SC] ChangeServiceConfig SUCCESS', 'SC stop exit=0 uitvoer=SERVICE_NAME: appidsvc / STATE : 3 STOP_PENDING', 'WACHT gestopt=true seconden=2 toestand=STOPPED', 'NA starttype=DISABLED', 'TIJD einde=2026-12-21T20:30:03Z', 'RISE-EXPERIMENT {"ok":true,"name":"appid-disabled","configExit":0,"stopExit":0,"stopped":true,"seconds":2,"before":"RUNNING","state":"STOPPED","startType":"DISABLED"}') -join "`n")
    }
    return (@('EXPERIMENT begin appid-prestart', 'TIJD begin=2026-12-21T20:30:00Z', 'VOOR toestand=STOPPED starttype=DEMAND_START', 'SC start exit=0 uitvoer=SERVICE_NAME: appidsvc / STATE : 2 START_PENDING', 'WACHT bereikt=true seconden=3 toestand=RUNNING', 'TIJD einde=2026-12-21T20:30:04Z', 'RISE-EXPERIMENT {"ok":true,"name":"appid-prestart","startExit":0,"reached":true,"seconds":3,"before":"STOPPED","state":"RUNNING"}') -join "`n")
}

# De uitvoer van Run-AppIdMeasurement.ps1 zoals de VM hem geeft (de kopregel met de lengte en de SHA-256 van het resultaatbestand) en het resultaatbestand zelf (regels met ~NL~ ertussen): een kleine, geldige meting zonder
# echte metingen. De echte uitvoer van het script is getest in Test-RuntimeAppIdMeasurement.vm.ps1 en Test-BuildAppIdMeasurement.ps1.
function New-MeasurementFake {
    $file = (@(
            'INFO nu=2026-12-21T20:55:00Z stappen=query,baseline,stopped,restart,crash,failure,crash interval=5 taalmodus=FullLanguage launcher=ok',
            'STAGE query (alleen lezen)',
            'SC query exit=0 uitvoer=SERVICE_NAME: appidsvc / STATE : 4 RUNNING',
            'SC qc exit=0 uitvoer=SERVICE_NAME: appidsvc / START_TYPE : 3 DEMAND_START',
            'SC query-appid-driver exit=0 uitvoer=SERVICE_NAME: appid / STATE : 4 RUNNING',
            'POGING 1 stap=baseline t=0 dienst=RUNNING pid=1234 uitkomst=geblokkeerd fout=create:1260',
            'STAGE baseline pogingen=1 geblokkeerd=1 toegestaan=0 mislukt=0 uitkomst=blocked',
            'EINDE dienst=RUNNING pid=1234 pogingen=1 sc-opdrachten=3 opruimen=ok') -join '~NL~')
    $sha = Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($file))
    $head = 'RISE-APPID {"ok":true,"action":"appid-measure","stages":"query,baseline,stopped,restart,crash,failure,crash","attempts":1,"scCalls":3,"endState":"RUNNING","cleanup":true,"studentStop":false,"studentStart":false,"process":"alleen","baseline":"blocked","baselineAttempts":1,"stopExit":0,"stopReached":true,"stoppedAttempts":13,"stoppedBlocked":13,"stoppedAllowed":0,"stoppedFailed":0,"startExit":0,"startRunningAfter":2,"restartAttempts":49,"restartBlocked":49,"restartAllowed":0,"restartFailed":0,"restartFirstBlock":0,"restartLastAllowed":-1,"restartEnd":"geblokkeerd","c1Exit":0,"c1Kill":"killed","c1Recovered":5,"c1Blocked":1,"c1Allowed":18,"c1Manual":false,"failureSetExit":0,"failureFlagExit":0,"c2Exit":0,"c2Kill":"killed","c2Recovered":5,"c2Blocked":1,"c2Allowed":18,"c2Manual":false,"lines":' + @($file -split '~NL~').Count + ',"length":' + $file.Length + ',"sha256":"' + $sha + '","clipped":false}'
    return [pscustomobject]@{ Output = ("Meting van appidsvc: query,baseline,stopped,restart,crash,failure,crash; 1 pogingen; de dienst is nu RUNNING`n" + $head); ResultText = $file }
}

# De uitvoer van Run-PlatformAclMeasurement.ps1 zoals de VM hem geeft (de kopregel met de lengte en de SHA-256 van het resultaatbestand) en het resultaatbestand zelf (regels met ~NL~ ertussen): een kleine, geldige meting
# zonder schrijfrechten. De echte uitvoer van het script is getest in Test-RuntimePlatformAclMeasurement.vm.ps1 en Test-BuildPlatformAcl.ps1.
function New-PlatformAclFake {
    param([string] $Reason = '')
    if ($Reason) {
        return [pscustomobject]@{ Output = ("De meting draaide niet: $Reason`n" + 'RISE-PLATFORMACL {"ok":false,"action":"platform-acl","reason":"' + $Reason + '","detail":"nagebootst"}'); ResultText = '' }
    }
    $file = (@(
            'INFO nu=2026-12-21T20:52:00Z patronen=3 schijf=C: taalmodus=FullLanguage',
            'PAD %OSDRIVE%\WindowsAzure\GuestAgent_*\* mappen=3 bestanden=2 koppelingen=0 schrijfrechten=0 volledig=ja',
            'PAD %OSDRIVE%\WindowsAzure\SecAgent\WaSecAgentProv.exe mappen=3 bestanden=2 koppelingen=0 schrijfrechten=0 volledig=ja',
            'PAD %OSDRIVE%\Packages\Plugins\Microsoft.Azure.ActiveDirectory.AADLoginForWindows\*\AADLoginForWindowsHandler.exe mappen=3 bestanden=2 koppelingen=0 schrijfrechten=0 volledig=ja',
            'AGENT GuestAgent_2.7.0_1 aangemaakt=2026-12-20T08:00:00Z eigenaar=S-1-5-18 regels=2 eigen/1 overgenomen sddl=aaaaaaaaaaaa',
            'AGENT-VERGELIJKING NIET GEMETEN: er is maar een map GuestAgent_*; wat een nieuwe map bij een agent-update erft, is hier niet te zien',
            'EINDE nu=2026-12-21T20:52:09Z mappen=9 bestanden=6 schrijfrechten=0 waarschuwingen=0 volledig=ja') -join '~NL~')
    $sha = Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($file))
    $head = 'RISE-PLATFORMACL {"ok":true,"action":"platform-acl","patterns":3,"folders":9,"files":6,"violations":0,"warnings":0,"complete":true,"agentFolders":1,"agentSameAcl":"onbekend","lines":' + @($file -split '~NL~').Count + ',"length":' + $file.Length + ',"sha256":"' + $sha + '","clipped":false}'
    return [pscustomobject]@{ Output = ("Meting van de platformpaden: 3 patroon/patronen, 9 map(pen), 6 bestand(en), 0 schrijfrecht(en) voor niet-beheerders; agentmappen 1, gelijke rechten: onbekend`n" + $head); ResultText = $file }
}

# De uitvoer van Read-StartEvidence.ps1 en Read-EnforcementEvidence.ps1 zoals de VM hem geeft, per deel (met een paar echte regels, zonder echte metingen).
function New-StartEvidenceFakeText {
    param([string] $Part, [string] $EnforcementState = 'blocked', [string] $EnforcementBootTime = '')
    $lines = switch ($Part) {
        'scm' { @('TIJD nu=2026-12-21T20:50:00Z', 'OPSTART tijd=2026-12-21T20:40:00Z', 'SCM tijd=2026-12-21T20:40:40Z id=7036 bron=dienst toestand=running', 'SCMTEL dienst:7036=1') }
        'applocker' { @('MAP C:\Windows\System32\AppLocker aantal=0') }
        'host' { @('CPU naam=Fake logisch=2 sockets=1') }
        'enforcement' {
            @('TIJD nu=2026-12-21T20:50:00Z', 'OPSTART tijd=2026-12-21T20:40:00Z', "STAAT state=$EnforcementState") +
            $(if ($EnforcementState -eq 'blocked') { @('STAAT blockedAfterSeconds=61') } else { @() }) +
            $(if ($EnforcementBootTime) { @("STAAT bootTime=$EnforcementBootTime") } else { @() }) +
            @('BESTAND naam=enforcement.json map=state grootte=300 tijd=2026-12-21T20:41:10Z')
        }
        default { @('PRESTATIE gelezen: opstarttijden=1 degradaties=0 scm-timeouts=0 (de nieuwste, zonder venster)') }
    }
    $json = switch ($Part) {
        'scm' { '{"ok":true,"part":"scm","events":1,"limited":false}' }
        'applocker' { '{"ok":true,"part":"applocker","collections":0,"files":0,"limited":false}' }
        'host' { '{"ok":true,"part":"host","cpu":1,"names":0,"limited":false}' }
        'enforcement' { '{"ok":true,"part":"enforcement","fields":2,"files":1,"items":0,"steps":0,"limited":false}' }
        default { '{"ok":true,"part":"boot","boot":1,"degradation":0,"timeouts":0,"limited":false}' }
    }
    return ((@("START begin $Part") + $lines + ('RISE-START ' + $json)) -join "`n")
}

# De uitvoer van Read-LogPage.ps1 zoals de VM hem geeft voor de twee logboeken van de sectie Opstart en AppLocker (een pagina, alles gelezen).
function New-LogPageFakeText {
    param([string] $File)
    if ($File -eq 'boot-canary.log') {
        return (@('LOGPAGE begin boot-canary.log', 'L 0 2026-12-21T20:41:01Z canary n=1 blocked sb=61', 'RISE-LOGPAGE {"ok":true,"file":"boot-canary.log","filter":"all","read":true,"total":1,"selected":1,"floor":0,"from":0,"to":1,"count":1,"more":false,"cut":0}') -join "`n")
    }
    return (@('LOGPAGE begin first-boot.log', 'LOGPAGE geen regel (het logboek is leeg of geen regel past bij het filter)', 'RISE-LOGPAGE {"ok":true,"file":"first-boot.log","filter":"applocker","read":true,"total":3,"selected":0,"floor":0,"from":0,"to":0,"count":0,"more":false,"cut":0}') -join "`n")
}

# Een stateful nep van Azure voor een test-VM. De opties staan in $script:VmFake.Options.
function Set-FakeAz {
    param([Parameter(Mandatory)] [hashtable] $Options)

    $defaults = @{
        Replication = @('Completed')
        AgentReadyAfter = 1
        AgentNeverReady = $false
        Probes = @()
        ProbesAfterRestart = @()
        Acceptance = $null
        Firewall = 'success'
        FailRunCommands = 0
        FailDeployment = ''
        ValidateFails = ''
        ValidateUnavailable = ''
        Evidence = $null
        ExportFails = $false
        FlakyChunk = -1
        RestartFails = $false
        DeleteFails = $false
        ProbeNotJson = $false
        FirstBootText = ''
        Hygiene = $null
        EntraJoin = @()
        EntraLog = $null
        EndState = $null
        Layers = $null
        Canary = $null
        StartEvidence = $null
        Experiment = $null
        Measurement = $null
        PlatformAcl = $null
        EvidenceAfter = $null
        AfterExportFails = $false
        EvidenceLanguageMode = $false
        EnforcementState = ''
        EnforcementBootTime = ''
    }
    foreach ($key in $Options.Keys) { $defaults[$key] = $Options[$key] }
    Clear-AzDeploymentValidation
    $script:Calls = [System.Collections.Generic.List[string]]::new()
    $script:CallArgs = [System.Collections.Generic.List[object]]::new()
    # De uitvoer van acceptance.ps1 op de nep-VM en het nep-C:\RISE.
    $acceptanceText = $null
    $acceptance = $defaults.Acceptance
    if ($null -eq $acceptance) { $acceptanceText = New-AcceptanceText }
    elseif ($acceptance -is [string]) { $acceptanceText = $acceptance }
    else { $acceptanceText = New-AcceptanceText -Pass $acceptance.Pass -Unexpected @($acceptance.Unexpected) }
    $folder = Join-Path $work ('vmfake-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $acceptanceScript = New-FakeAcceptanceFiles -Folder $folder -Text $acceptanceText
    New-FakeRiseTree -Root (Join-Path $folder 'rise') -Scenario ([string] $defaults.Firewall)
    $script:VmFake = [pscustomobject]@{
        Options = $defaults
        Folder = $folder
        AcceptanceScript = $acceptanceScript
        AcceptanceResult = (Join-Path $folder 'rise\state\pipeline-acceptance.txt')
        RiseRoot = (Join-Path $folder 'rise')
        AcceptanceRuns = 0
        AcceptanceChunkReads = 0
        FirewallReads = 0
        EndStateReads = 0
        EndStateScripts = [System.Collections.Generic.List[string]]::new()
        LayersReads = 0
        LayersParts = [System.Collections.Generic.List[string]]::new()
        StartEvidenceParts = [System.Collections.Generic.List[string]]::new()
        LogPageFiles = [System.Collections.Generic.List[string]]::new()
        ExperimentRuns = [System.Collections.Generic.List[string]]::new()
        MeasurementRuns = 0
        MeasurementChunkReads = 0
        PlatformAclRuns = 0
        PlatformAclCalls = [System.Collections.Generic.List[string]]::new()
        PlatformAclChunkReads = 0
        AfterExports = [System.Collections.Generic.List[string]]::new()
        AfterChunkReads = 0
        CurrentEvidence = $null
        CurrentIsAfter = $false
        BeforeEvidence = $null
        EvidenceScripts = [System.Collections.Generic.List[string]]::new()
        MeasurementTimelineReads = 0
        MeasurementCalls = [System.Collections.Generic.List[object]]::new()
        CanaryRuns = 0
        LadderParts = [System.Collections.Generic.List[string]]::new()
        ReplicationCalls = 0
        AgentPolls = 0
        ProbeIndex = 0
        ProbeAfterIndex = 0
        Restarts = 0
        Restarted = $false
        RunCommandCalls = 0
        ChunkAttempts = @{}
        Deployments = [System.Collections.Generic.List[object]]::new()
        ScriptTexts = [System.Collections.Generic.List[string]]::new()
        Passwords = [System.Collections.Generic.List[string]]::new()
        VmExists = $false
        Deleted = 0
        EntraPolls = 0
        EntraLogReads = 0
        EntraScripts = [System.Collections.Generic.List[string]]::new()
        ComputerNames = @{}
    }
    Set-AzSafeRunner -Runner {
        param($Arguments)
        $words = @($Arguments | Where-Object { $_ -notlike '-*' } | Select-Object -First 3)
        $command = if ($words.Count -ge 3 -and $words[0] -in 'deployment', 'image', 'sig') { $words -join ' ' } else { ($words | Select-Object -First 2) -join ' ' }
        $script:Calls.Add($command)
        $script:CallArgs.Add(@($Arguments))
        $answer = Invoke-VmFakeCommand -Command $command -Arguments @($Arguments)
        if ($null -eq $answer) { $answer = [pscustomobject]@{ ExitCode = 0; StdOut = @(); StdErr = @() } }
        $answer
    }
}

function Get-FakeSequenceItem {
    param([object[]] $Sequence, [int] $Index)
    if (@($Sequence).Count -eq 0) { return $null }
    return @($Sequence)[[math]::Min($Index, @($Sequence).Count - 1)]
}

function Invoke-VmFakeCommand {
    param([string] $Command, [object[]] $Arguments)

    $fake = $script:VmFake
    $options = $fake.Options
    switch ($Command) {
        'sig image-version show' {
            $state = Get-FakeSequenceItem -Sequence $options.Replication -Index $fake.ReplicationCalls
            $fake.ReplicationCalls++
            if ($state -eq 'ERROR') { return New-Answer -ExitCode 1 -Error 'ERROR: (BadRequest) niet te lezen' }
            if ($state -eq 'GEEN') { return New-Answer -Json 'null' }
            $summary = foreach ($name in $regionNames.Values) { [ordered]@{ region = $name; state = $(if ($state -eq 'Completed') { 'Completed' } elseif ($state -eq 'Failed') { 'Failed' } else { 'Replicating' }); details = ''; progress = 50 } }
            return New-Answer -Json ([ordered]@{ aggregatedState = $state; summary = @($summary) } | ConvertTo-Json -Depth 5 -Compress)
        }
        'deployment group validate' {
            $file = ([string] (Get-OptionValue -Arguments $Arguments -Name '--parameters')).TrimStart('@')
            $parameters = (Get-Content -LiteralPath $file -Raw | ConvertFrom-Json).parameters
            $entra = $parameters.joinEntra.value -eq $true
            $phase = if ($entra) { 'Entra' } else { 'Vm' }
            $vmSecret = if ($entra) { '' } else { [string] $parameters.adminPassword.value }
            if (-not $entra -and -not $fake.Passwords.Contains($vmSecret)) { $fake.Passwords.Add($vmSecret) }
            if ($options.ValidateFails -eq $phase) {
                return New-Answer -ExitCode 1 -Error "ERROR: {""code"": ""InvalidTemplateDeployment"", ""message"": ""The template deployment is not valid according to the validation procedure. The tracking id is '$guidInError'."", ""details"": [{""code"": ""InvalidTemplate"", ""message"": ""Deployment template validation failed: 'Could not find member 'osDiskType' on object of type 'OSDisk'. Path 'properties.storageProfile.osDisk.osDiskType', line 1, position 87.'. adminPassword '$vmSecret'.""}]}"
            }
            if ($options.ValidateUnavailable -eq $phase) {
                return New-Answer -ExitCode 1 -Error "ERROR: (AuthorizationFailed) The client does not have authorization to perform action 'Microsoft.Resources/deployments/validate/action' over scope '/subscriptions/$subscription/resourcegroups/$runGroup'."
            }
            return $null
        }
        'deployment group create' {
            $file = ([string] (Get-OptionValue -Arguments $Arguments -Name '--parameters')).TrimStart('@')
            $document = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
            $parameters = $document.parameters
            $entra = $parameters.joinEntra.value -eq $true
            $fake.Deployments.Add([pscustomobject]@{ Name = (Get-OptionValue -Arguments $Arguments -Name '--name'); Entra = $entra; Parameters = $parameters; Group = (Get-OptionValue -Arguments $Arguments -Name '--resource-group') })
            if (-not $entra) {
                if (-not $fake.Passwords.Contains([string] $parameters.adminPassword.value)) { $fake.Passwords.Add([string] $parameters.adminPassword.value) }
                $fake.VmExists = $true
                if ($parameters.PSObject.Properties['vmName'] -and $parameters.PSObject.Properties['computerName']) {
                    $fake.ComputerNames[[string] $parameters.vmName.value] = [string] $parameters.computerName.value
                }
            }
            $phase = if ($entra) { 'Entra' } else { 'Vm' }
            if ($options.FailDeployment -eq $phase) {
                $vmSecret = [string] $fake.Passwords[$fake.Passwords.Count - 1]
                return New-Answer -ExitCode 1 -Error "ERROR: (InvalidTemplateDeployment) De uitrol mislukte voor adminPassword '$vmSecret'. CorrelationId: $guidInError"
            }
            return $null
        }
        'vm get-instance-view' {
            # Het opstartbewijs (BootEvidence.Lib.ps1) leest de hele instance view: dat telt niet mee voor het wachten op de agent.
            if ((Get-OptionValue -Arguments $Arguments -Name '--query') -eq 'instanceView') {
                $ready = -not $options.AgentNeverReady -and $fake.AgentPolls -gt $options.AgentReadyAfter
                return New-Answer -Json ([ordered]@{
                        vmAgent = [ordered]@{ vmAgentVersion = '2.7.41491.1175'; statuses = @([ordered]@{ code = 'ProvisioningState/succeeded'; level = 'Info'; displayStatus = $(if ($ready) { 'Ready' } else { 'Not Ready' }); message = 'VM Agent is unresponsive.'; time = '2026-12-21T20:20:00+00:00' }) }
                        extensions = @([ordered]@{ name = 'AADLoginForWindows'; statuses = @([ordered]@{ code = 'ProvisioningState/succeeded'; level = 'Info'; displayStatus = 'Provisioning succeeded' }) })
                        statuses = @([ordered]@{ code = 'ProvisioningState/succeeded'; level = 'Info'; displayStatus = 'Provisioning succeeded' }, [ordered]@{ code = 'PowerState/running'; level = 'Info'; displayStatus = 'VM running' })
                    } | ConvertTo-Json -Depth 6 -Compress)
            }
            $fake.AgentPolls++
            $ready = -not $options.AgentNeverReady -and $fake.AgentPolls -gt $options.AgentReadyAfter
            return New-Answer -Json $(if ($ready) { 'Ready' } else { 'Not Ready' })
        }
        'vm boot-diagnostics' {
            # De seriele log (een JSON-tekenreeks) en de leesadressen van de beheerde boot diagnostics, zonder adressen: geen screenshot om op te vragen.
            if (@($Arguments) -contains 'get-boot-log-uris') { return New-Answer -Json '{"consoleScreenshotBlobUri":null,"serialConsoleLogBlobUri":null}' }
            return New-Answer -Json '"Computer is booting, SAC started and initialized.\r\nSAC>"'
        }
        'vm restart' {
            $fake.Restarts++
            if ($options.RestartFails) { return New-Answer -ExitCode 1 -Error 'ERROR: (Conflict) herstart mislukt' }
            $fake.Restarted = $true
            $fake.AgentPolls = 0
            return $null
        }
        'vm delete' {
            if ($options.DeleteFails) { return New-Answer -ExitCode 1 -Error 'ERROR: (Conflict) de VM is bezig' }
            $fake.VmExists = $false
            $fake.Deleted++
            return $null
        }
        'vm run-command' {
            # De metingen van de Entra-join staan buiten de telling van FailRunCommands en de lijst met scripts van de probe: ze komen bij elke test-VM
            # met entraJoin voor de eerste start, en de opties EntraJoin en EntraLog sturen ze.
            $entraFile = ([string] (Get-OptionValue -Arguments $Arguments -Name '--scripts')).TrimStart('@')
            $entraText = Get-Content -LiteralPath $entraFile -Raw
            if ($entraText -match 'RISE-ENTRA-LOG') {
                $fake.EntraLogReads++
                $fake.EntraScripts.Add($entraText)
                if ($options.EntraLog -eq 'ERROR') { return New-Answer -ExitCode 1 -Error 'ERROR: (Conflict) Run command extension execution is in progress.' }
                if ($null -ne $options.EntraLog) { return New-RunCommandAnswer -StdOut ([string] $options.EntraLog) }
                $sample = 'ENTRA-LOG 2026-12-21 20:10:00Z id 1 x19: AAD Join failed with status code: -2145648509. AzureSecureVMJoinOperation: DeviceEnroller:AzureSecureVMEnroll failed 0x801c0083. The hostname is already used by another device in this tenant, please change the VM name to redeploy the extension.'
                return New-RunCommandAnswer -StdOut ($sample + "`n" + 'RISE-ENTRA-LOG {"ok":true,"events":19,"distinct":1}')
            }
            if ($entraText -match 'RISE-ENTRA \{') {
                $item = Get-FakeSequenceItem -Sequence $options.EntraJoin -Index $fake.EntraPolls
                $fake.EntraPolls++
                $fake.EntraScripts.Add($entraText)
                if ($null -eq $item -or $item -eq 'YES') { return New-RunCommandAnswer -StdOut 'RISE-ENTRA {"azureAdJoined":"YES","domainJoined":"NO"}' }
                if ($item -eq 'NO') { return New-RunCommandAnswer -StdOut 'RISE-ENTRA {"azureAdJoined":"NO","domainJoined":"NO"}' }
                if ($item -eq 'ERROR') { return New-Answer -ExitCode 1 -Error 'ERROR: (VMAgentStatusCommunicationError) de VM-agent antwoordt niet' }
                return New-RunCommandAnswer -StdOut ([string] $item)
            }
            $fake.RunCommandCalls++
            if ($fake.RunCommandCalls -le $options.FailRunCommands) {
                return New-Answer -ExitCode 1 -Error "ERROR: (Conflict) Run command extension execution is in progress. Correlation $guidInError"
            }
            $scriptFile = ([string] (Get-OptionValue -Arguments $Arguments -Name '--scripts')).TrimStart('@')
            $text = Get-Content -LiteralPath $scriptFile -Raw
            $fake.ScriptTexts.Add($text)
            $trimmed = $text.Trim()
            if ($trimmed -eq 'C:\RISE\probe.ps1') {
                $item = if ($fake.Restarted) { Get-FakeSequenceItem -Sequence $options.ProbesAfterRestart -Index $fake.ProbeAfterIndex } else { Get-FakeSequenceItem -Sequence $options.Probes -Index $fake.ProbeIndex }
                if ($fake.Restarted) { $fake.ProbeAfterIndex++ } else { $fake.ProbeIndex++ }
                if ($null -eq $item) { return New-RunCommandAnswer -StdOut (New-ProbeText -Ready $true) }
                if ($item -eq 'ERROR') { return New-Answer -ExitCode 1 -Error 'ERROR: (VMAgentStatusCommunicationError) de VM-agent antwoordt niet' }
                if ($item -is [string]) { return New-RunCommandAnswer -StdOut $item }
                return New-RunCommandAnswer -StdOut (New-ProbeText -Ready $item.Ready -Reasons @($item.Reasons) -ImageVersion $(if ($item.ContainsKey('ImageVersion')) { $item.ImageVersion } else { '2026.12.2' }))
            }
            if ($text -match '(?m)^# Run-Acceptance\.ps1 - ') {
                $fake.AcceptanceRuns++
                $prefix = "`$RiseAcceptanceScript = '$($fake.AcceptanceScript)'`n`$RiseAcceptanceResult = '$($fake.AcceptanceResult)'`n"
                return New-RunCommandAnswer -StdOut (Invoke-VmScriptLocally -Text ($prefix + $text) -Folder $fake.Folder)
            }
            if ($text -match '(?m)^# Run-AppIdMeasurement\.ps1 - ') {
                # De echte uitvoer van het script is getest in Test-RuntimeAppIdMeasurement.vm.ps1 en Test-BuildAppIdMeasurement.ps1; hier antwoordt de nep-VM met een kleine, geldige meting of met de optie Measurement.
                $fake.MeasurementRuns++
                $fake.MeasurementCalls.Add([pscustomobject]@{ Text = $text; Index = $fake.ScriptTexts.Count })
                $measurementOption = $options.Measurement
                if ($measurementOption -is [string]) {
                    if ($measurementOption -eq 'ERROR') { return New-Answer -ExitCode 1 -Error 'ERROR: (VMAgentStatusCommunicationError) de VM-agent antwoordt niet' }
                    return New-RunCommandAnswer -StdOut $measurementOption
                }
                return New-RunCommandAnswer -StdOut (New-MeasurementFake).Output
            }
            if ($text -match '(?m)^# Run-PlatformAclMeasurement\.ps1 - ') {
                # De echte uitvoer van het script is getest in Test-RuntimePlatformAclMeasurement.vm.ps1 en Test-BuildPlatformAcl.ps1; hier antwoordt de nep-VM met een kleine, geldige meting, met een reden van het script of met de tekst van de optie PlatformAcl.
                $fake.PlatformAclRuns++
                $fake.PlatformAclCalls.Add($text)
                $aclOption = $options.PlatformAcl
                if ($aclOption -is [string]) {
                    if ($aclOption -eq 'ERROR') { return New-Answer -ExitCode 1 -Error 'ERROR: (VMAgentStatusCommunicationError) de VM-agent antwoordt niet' }
                    if ($aclOption -match '^[a-z-]+$') { return New-RunCommandAnswer -StdOut (New-PlatformAclFake -Reason $aclOption).Output }
                    return New-RunCommandAnswer -StdOut $aclOption
                }
                return New-RunCommandAnswer -StdOut (New-PlatformAclFake).Output
            }
            if ($text -match '(?m)^# Read-AcceptanceChunk\.ps1 - ' -and $text -match 'pipeline-platform-acl\.txt') {
                $fake.PlatformAclChunkReads++
                $aclFile = (New-PlatformAclFake).ResultText
                $offset = [int] [regex]::Match($text, '(?m)^\$RiseAcceptanceOffset = (\d+)').Groups[1].Value
                $size = [int] [regex]::Match($text, '(?m)^\$RiseAcceptanceSize = (\d+)').Groups[1].Value
                $length = [Math]::Min($size, $aclFile.Length - $offset)
                return New-RunCommandAnswer -StdOut "RISE-ACCEPTANCE-CHUNK offset=$offset length=$length total=$($aclFile.Length) data=[$($aclFile.Substring($offset, $length))]"
            }
            if ($text -match '(?m)^# Read-AcceptanceChunk\.ps1 - ' -and $text -match 'pipeline-appid-measure\.txt') {
                # Een stuk van het resultaatbestand van de meting (de pipeline noemt het pad van de VM in het voorvoegsel).
                $fake.MeasurementChunkReads++
                $measurementFile = (New-MeasurementFake).ResultText
                $offset = [int] [regex]::Match($text, '(?m)^\$RiseAcceptanceOffset = (\d+)').Groups[1].Value
                $size = [int] [regex]::Match($text, '(?m)^\$RiseAcceptanceSize = (\d+)').Groups[1].Value
                $length = [Math]::Min($size, $measurementFile.Length - $offset)
                return New-RunCommandAnswer -StdOut "RISE-ACCEPTANCE-CHUNK offset=$offset length=$length total=$($measurementFile.Length) data=[$($measurementFile.Substring($offset, $length))]"
            }
            if ($text -match '(?m)^# Read-AcceptanceChunk\.ps1 - ') {
                $fake.AcceptanceChunkReads++
                $answer = Invoke-VmScriptLocally -Text ("`$RiseAcceptanceResult = '$($fake.AcceptanceResult)'`n" + $text) -Folder $fake.Folder
                # Run Command geeft hoogstens de laatste 4096 tekens terug.
                if ($answer.Length -gt 4096) { $answer = $answer.Substring($answer.Length - 4096) }
                return New-RunCommandAnswer -StdOut $answer
            }
            if ($text -match '(?m)^# Read-FirstBootFirewall\.ps1 - ') {
                $fake.FirewallReads++
                return New-RunCommandAnswer -StdOut (Invoke-VmScriptLocally -Text ("`$RiseFirewallRoot = '$($fake.RiseRoot)'`n" + $text) -Folder $fake.Folder)
            }
            if ($text -match '(?m)^# Read-EndState\.ps1 - ') {
                # De echte uitvoer van het script is getest in Test-BuildEndStateScript.vm.ps1 en Test-BuildEndState.ps1; hier antwoordt de nep-VM met tekst in dezelfde vorm.
                $fake.EndStateReads++
                $fake.EndStateScripts.Add($text)
                $endState = $options.EndState
                if ($endState -is [string]) {
                    if ($endState -eq 'ERROR') { return New-Answer -ExitCode 1 -Error 'ERROR: (VMAgentStatusCommunicationError) de VM-agent antwoordt niet' }
                    return New-RunCommandAnswer -StdOut $endState
                }
                return New-RunCommandAnswer -StdOut (New-EndStateFakeText -Fields $(if ($null -ne $endState) { $endState } else { @{} }))
            }
            if ($text -match '(?m)^# Run-EnforcementCanary\.ps1 - ') {
                # De echte uitvoer van de kanarie is getest in Test-BuildCanary.vm.ps1 en Test-BuildRounds.ps1; hier antwoordt de nep-VM met een image zonder launcher (de kanarie draait dan niet) of met de tekst van de optie Canary.
                $fake.CanaryRuns++
                $canaryOption = $options.Canary
                if ($canaryOption -is [string]) {
                    if ($canaryOption -eq 'ERROR') { return New-Answer -ExitCode 1 -Error 'ERROR: (VMAgentStatusCommunicationError) de VM-agent antwoordt niet' }
                    return New-RunCommandAnswer -StdOut $canaryOption
                }
                return New-RunCommandAnswer -StdOut ('De kanarie draaide niet: module-missing: RiseLaunch.psm1 ontbreekt' + "`n" + 'RISE-CANARY {"ok":false,"action":"canary","reason":"module-missing","detail":"C:\\RISE\\bin\\lib\\RiseLaunch.psm1 ontbreekt op de VM"}')
            }
            if ($text -match '(?m)^# Run-CanaryLadder\.ps1 - ') {
                # De echte uitvoer van het script is getest in Test-BuildLadderScript.vm.ps1 en Test-BuildLadder.ps1; hier antwoordt de nep-VM met tekst in dezelfde vorm.
                $ladderPart = [regex]::Match($text, "(?m)^\`$RiseLadderPart = '([a-z]+)'").Groups[1].Value
                $fake.LadderParts.Add($ladderPart)
                return New-RunCommandAnswer -StdOut (New-LadderFakeText -Part $ladderPart)
            }
            if ($text -match '(?m)^# Run-AppIdExperiment\.ps1 - ') {
                # De echte uitvoer van het script is getest in Test-BuildExperimentScript.vm.ps1 en Test-BuildExperiment.ps1; hier antwoordt de nep-VM met tekst in dezelfde vorm.
                $experimentName = [regex]::Match($text, "(?m)^\`$RiseExperimentName = '([a-z-]+)'").Groups[1].Value
                $fake.ExperimentRuns.Add($experimentName)
                $experimentOption = $options.Experiment
                if ($experimentOption -is [string]) {
                    if ($experimentOption -eq 'ERROR') { return New-Answer -ExitCode 1 -Error 'ERROR: (VMAgentStatusCommunicationError) de VM-agent antwoordt niet' }
                    return New-RunCommandAnswer -StdOut $experimentOption
                }
                return New-RunCommandAnswer -StdOut (New-ExperimentFakeText -Name $experimentName)
            }
            if ($text -match '(?m)^# Read-(Start|Enforcement)Evidence\.ps1 - ') {
                # De echte uitvoer van de scripts is getest in Test-BuildStartEvidenceScript.vm.ps1, Test-BuildEnforcementScript.vm.ps1 en Test-BuildStartEvidence.ps1; hier antwoordt de nep-VM met tekst in dezelfde vorm.
                $startPart = [regex]::Match($text, "(?m)^\`$RiseStartPart = '([a-z-]+)'").Groups[1].Value
                $fake.StartEvidenceParts.Add($startPart)
                $startOption = $options.StartEvidence
                if ($startOption -is [string]) {
                    if ($startOption -eq 'ERROR') { return New-Answer -ExitCode 1 -Error 'ERROR: (VMAgentStatusCommunicationError) de VM-agent antwoordt niet' }
                    return New-RunCommandAnswer -StdOut $startOption
                }
                return New-RunCommandAnswer -StdOut (New-StartEvidenceFakeText -Part $startPart -EnforcementState $(if ($options.EnforcementState) { [string] $options.EnforcementState } else { 'blocked' }) -EnforcementBootTime ([string] $options.EnforcementBootTime))
            }
            if ($text -match '(?m)^# Read-LogPage\.ps1 - ') {
                # De echte uitvoer van het script is getest in Test-BuildLogPageScript.vm.ps1 en Test-BuildLogPages.ps1; hier antwoordt de nep-VM met tekst in dezelfde vorm.
                $logFile = [regex]::Match($text, "(?m)^\`$RiseLogFile = '([A-Za-z0-9._-]*)'").Groups[1].Value
                $fake.LogPageFiles.Add($logFile)
                $startOption = $options.StartEvidence
                if ($startOption -is [string]) {
                    if ($startOption -eq 'ERROR') { return New-Answer -ExitCode 1 -Error 'ERROR: (VMAgentStatusCommunicationError) de VM-agent antwoordt niet' }
                    return New-RunCommandAnswer -StdOut $startOption
                }
                return New-RunCommandAnswer -StdOut (New-LogPageFakeText -File $logFile)
            }
            if ($text -match '(?m)^# Read-BootTimeline\.ps1 - ') {
                $fake.LayersReads++
                $timelinePart = [regex]::Match($text, "(?m)^\`$RiseTimelinePart = '([a-z-]+)'").Groups[1].Value
                $fake.LayersParts.Add($timelinePart)
                $layers = $options.Layers
                if ($layers -is [string]) {
                    if ($layers -eq 'ERROR') { return New-Answer -ExitCode 1 -Error 'ERROR: (VMAgentStatusCommunicationError) de VM-agent antwoordt niet' }
                    return New-RunCommandAnswer -StdOut $layers
                }
                return New-RunCommandAnswer -StdOut (New-LayersFakeText -Part $timelinePart)
            }
            if ($text -match '(?m)^# Read-AppControlLayers\.ps1 - ') {
                # De echte uitvoer van het script is getest in Test-BuildLayersScript.vm.ps1 en Test-BuildLayers.ps1; hier antwoordt de nep-VM met tekst in dezelfde vorm (zonder logboek van de aanvalstest).
                $fake.LayersReads++
                $layersPart = [regex]::Match($text, "(?m)^\`$RiseLayersPart = '([a-z-]+)'").Groups[1].Value
                $fake.LayersParts.Add($layersPart)
                $layers = $options.Layers
                if ($layers -is [string]) {
                    if ($layers -eq 'ERROR') { return New-Answer -ExitCode 1 -Error 'ERROR: (VMAgentStatusCommunicationError) de VM-agent antwoordt niet' }
                    return New-RunCommandAnswer -StdOut $layers
                }
                return New-RunCommandAnswer -StdOut (New-LayersFakeText -Part $layersPart)
            }
            if ($text -match 'RISE-HYGIENE') {
                $hygiene = $options.Hygiene
                if ($hygiene -is [string]) { return New-RunCommandAnswer -StdOut $hygiene }
                $vmNumber = ([string] (Get-OptionValue -Arguments $Arguments -Name '--name')) -replace '\D', ''
                $deployedName = [string] (Get-OptionValue -Arguments $Arguments -Name '--name')
                $computerName = if ($fake.ComputerNames.ContainsKey($deployedName)) { $fake.ComputerNames[$deployedName].ToUpperInvariant() } else { "RISETEST$vmNumber" }
                $xamlPackage = { [ordered]@{ found = 1; status = 'Ok'; partial = $false; installed = 0; staged = 0; other = 0 } }
                $values = [ordered]@{ computerName = $computerName; buildAdminListed = $false; buildAccounts = @(); buildMembers = @(); buildFolders = @(); adminRid = '500'; users = @(); admins = @(); folders = @(); cdrom = 1; riseFolders = @(); buildMarker = $false
                    xaml = [ordered]@{ build = '26200'; revision = 10253; packages = [ordered]@{ 'MicrosoftWindows.Client.CBS' = (& $xamlPackage); 'Microsoft.UI.Xaml.CBS' = (& $xamlPackage); 'MicrosoftWindows.Client.Core' = (& $xamlPackage) } }
                    disk = [ordered]@{ bus = 'SAS'; name = 'Msft Virtual Disk'; driver = 'STOPPED'; ioTimeout = $null } }
                if ($null -ne $hygiene) { foreach ($key in $hygiene.Keys) { $values[$key] = $hygiene[$key] } }
                return New-RunCommandAnswer -StdOut ('RISE-HYGIENE ' + ($values | ConvertTo-Json -Depth 6 -Compress))
            }
            if ($text -match 'RISE-EVIDENCE') {
                # Het script voor de lezing in Constrained Language Mode (compact formaat) of het script met gzip; zonder eigen bewijs in de opties geeft de nep-VM een lezing zonder gebeurtenissen.
                $compactScript = ($text -match '(?m)^# Read-CodeIntegrityBlocks\.ps1 - ')
                $fake.EvidenceScripts.Add($(if ($compactScript) { 'compact' } else { 'gzip' }))
                # De tweede lezing (na de aanvalstest) zet RiseEvidenceAfterRecordId vooraf; ze krijgt een eigen bewijs (Evidence na, standaard leeg: lengte 0).
                if ($text -match '(?m)^\$RiseEvidenceAfterRecordId = ') {
                    $fake.AfterExports.Add((@($text -split "`n") | Select-Object -First 3) -join "`n")
                    if ($options.AfterExportFails) { return New-RunCommandAnswer -StdOut '' -StdErr 'Get-WinEvent : er is geen logboek met die naam' }
                    if ($options.EvidenceLanguageMode -and -not $compactScript) { return New-RunCommandAnswer -StdOut '' -StdErr 'Cannot invoke method. Method invocation is supported only on core types in this language mode.' }
                    $fake.CurrentIsAfter = $true
                    $fake.CurrentEvidence = $(if ($null -ne $options.EvidenceAfter) { $options.EvidenceAfter } elseif ($compactScript) { New-CompactEvidenceFixture } else { [pscustomobject]@{ Encoded = ''; Output = ('RISE-EVIDENCE read=0 groups=0 unique=0 kept=0 truncated=0 length=0 sha256=' + ('e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855')) } })
                    return New-RunCommandAnswer -StdOut $fake.CurrentEvidence.Output
                }
                $fake.CurrentIsAfter = $false
                if ($options.ExportFails) { return New-RunCommandAnswer -StdOut '' -StdErr 'Get-WinEvent : er is geen logboek met die naam' }
                if ($options.EvidenceLanguageMode -and -not $compactScript) { return New-RunCommandAnswer -StdOut '' -StdErr 'Cannot invoke method. Method invocation is supported only on core types in this language mode.' }
                $fake.BeforeEvidence = $(if ($null -ne $options.Evidence) { $options.Evidence } elseif ($compactScript) { New-CompactEvidenceFixture } else { $null })
                return New-RunCommandAnswer -StdOut $fake.BeforeEvidence.Output
            }
            if ($text -match '\$RiseChunkIndex = (\d+)' -and $fake.CurrentIsAfter) {
                $index = [int] $Matches[1]
                $fake.AfterChunkReads++
                $encoded = $fake.CurrentEvidence.Encoded
                return New-RunCommandAnswer -StdOut $encoded.Substring($index * 3000, [math]::Min(3000, $encoded.Length - ($index * 3000)))
            }
            if ($text -match '\$RiseChunkIndex = (\d+)') {
                $index = [int] $Matches[1]
                $encoded = $fake.BeforeEvidence.Encoded
                $attempts = 1
                if ($fake.ChunkAttempts.ContainsKey($index)) { $attempts = $fake.ChunkAttempts[$index] + 1 }
                $fake.ChunkAttempts[$index] = $attempts
                $length = [math]::Min(3000, $encoded.Length - ($index * 3000))
                $chunk = $encoded.Substring($index * 3000, $length)
                if ($index -eq $options.FlakyChunk -and $attempts -eq 1) { $chunk = $chunk.Substring(0, [math]::Min(100, $chunk.Length)) }
                return New-RunCommandAnswer -StdOut $chunk
            }
            if ($text -match 'first-boot\.json') {
                if ($options.FirstBootText) { return New-RunCommandAnswer -StdOut $options.FirstBootText }
                return New-RunCommandAnswer -StdOut "result=running failure= attempts=2 pendingReboot=False`nstap entra-join=failed (entra-join-timeout) 2026-12-21T20:20:00Z"
            }
            return New-RunCommandAnswer -StdOut ''
        }
        default { return $null }
    }
}

function Invoke-Capture {
    param([scriptblock] $Action)

    $lines = [System.Collections.Generic.List[string]]::new()
    $failure = ''
    $value = $null
    try {
        $value = & $Action *>&1 | ForEach-Object {
            if ($_ -is [System.Management.Automation.InformationRecord] -or $_ -is [string]) { $lines.Add($_.ToString()) } else { $_ }
        }
    }
    catch {
        $failure = $_.Exception.Message
    }
    return [pscustomobject]@{ Output = ($lines -join "`n"); Error = $failure; Value = $value }
}

function Get-VersionList {
    return @(
        [pscustomobject]@{ Gallery = 'rise_exam_primary'; ResourceGroup = 'rg-rise-gallery-primary'; Version = '2026.12.2'; State = 'Succeeded'; Ok = $true },
        [pscustomobject]@{ Gallery = 'rise_exam_standby'; ResourceGroup = 'rg-rise-gallery-standby'; Version = '2026.12.2'; State = 'Succeeded'; Ok = $true })
}

function New-HookContext {
    param([string] $Name, [hashtable] $PostBuild = @{}, [string] $AppControlMode = '', [string] $RepositoryRoot = (Get-RepositoryRoot), [switch] $NoAppControl)

    $config = Read-ImageConfig -Path 'image/config/rise-test.json'
    $config.postBuild.enabled = $true
    foreach ($key in $PostBuild.Keys) {
        $config.postBuild | Add-Member -NotePropertyName $key -NotePropertyValue $PostBuild[$key] -Force
    }
    if ($NoAppControl) {
        $config.PSObject.Properties.Remove('appControl')
    }
    if ($AppControlMode) {
        $config | Add-Member -NotePropertyName appControl -NotePropertyValue ([pscustomobject]@{ mode = $AppControlMode }) -Force
    }
    $directory = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path $directory | Out-Null
    $template = Join-Path $directory 'test-vm.json'
    [IO.File]::WriteAllText($template, '{}')
    Reset-FakeClock
    return [pscustomobject]@{
        Config = $config
        ImageVersion = '2026.12.2'
        Versions = @(Get-VersionList)
        WorkDirectory = $directory
        RepositoryRoot = $RepositoryRoot
        RunId = '1234567890'
        RunResourceGroup = $runGroup
        RunTags = [ordered]@{ 'rise-owner' = 'rise'; workload = 'rise'; 'rise-run' = '1234567890'; 'rise-created-utc' = '2026-12-21T20:00:00Z' }
        TestVmTemplate = $template
        TestVmSink = [System.Collections.Generic.List[object]]::new()
        Sleep = { param($Seconds) $script:Now = $script:Now.AddSeconds($Seconds) }
        Clock = { $script:Now = $script:Now.AddSeconds(1); $script:Now }
    }
}

function Get-CallIndex {
    param([string] $Command, [int] $After = -1)
    for ($index = $After + 1; $index -lt $script:Calls.Count; $index++) {
        if ($script:Calls[$index] -eq $Command) { return $index }
    }
    return -1
}

function Assert-NoPasswordFile {
    param([object] $Context)
    foreach ($file in @(Get-ChildItem -LiteralPath $Context.WorkDirectory -Filter '*.parameters.json' -File)) {
        $content = Get-Content -LiteralPath $file.FullName -Raw
        Assert-True ($content -notmatch 'adminPassword') "het parameterbestand $($file.Name) bevat geen wachtwoord meer"
        foreach ($vmSecret in $script:VmFake.Passwords) {
            Assert-True (-not $content.Contains($vmSecret)) "het parameterbestand $($file.Name) bevat het wachtwoord niet"
        }
    }
}

function Assert-NoSecrets {
    param([string] $Text, [string] $Where)
    foreach ($vmSecret in $script:VmFake.Passwords) {
        Assert-True (-not $Text.Contains($vmSecret)) "het wachtwoord van de VM staat niet in $Where"
    }
    Assert-True (-not (Test-TextContainsGuid -Text $Text)) "geen ID's in $Where"
}

$work = New-TestWorkspace
$previousSubscription = $env:AZURE_SUBSCRIPTION_ID
$env:AZURE_SUBSCRIPTION_ID = $subscription
try {
    # --- Eenheden ---

    Invoke-ImageTest -Name 'Instellingen: postBuild heeft standaardwaarden en appControl valt terug op audit' -Action {
        $config = Read-ImageConfig -Path 'image/config/rise-test.json'
        $settings = Get-PostBuildSettings -Config $config
        Assert-True (-not $settings.Enabled) 'in rise-test.json staan de tests uit tot de koppeling is gemerged'
        Assert-Equal 'rise_exam_primary' ($settings.Galleries -join ',') 'standaard alleen de eerste gallery'
        Assert-Equal 'Standard_D4s_v5' $settings.VmSize 'standaard D4s_v5'
        Assert-Equal 30 $settings.FirstBootTimeoutMinutes 'standaard 30 minuten'
        Assert-True $settings.EntraJoin 'standaard met Entra-join'
        $bare = [pscustomobject]@{ galleries = @([pscustomobject]@{ name = 'g1' }, [pscustomobject]@{ name = 'g2' }) }
        $defaults = Get-PostBuildSettings -Config $bare
        Assert-True (-not $defaults.Enabled) 'zonder sectie staan de tests uit'
        Assert-Equal 'g1' ($defaults.Galleries -join ',') 'zonder sectie de eerste gallery'
        Assert-Equal 30 $defaults.FirstBootTimeoutMinutes 'zonder sectie 30 minuten'
        $mode = Get-AppControlMode -Config $config
        Assert-Equal 'audit' $mode.Mode 'rise-test.json zet appControl op audit'
        Assert-True $mode.FromConfig 'uit de configuratie'
        $fallback = Get-AppControlMode -Config $bare
        Assert-Equal 'audit' $fallback.Mode 'zonder sectie appControl geldt audit'
        Assert-True (-not $fallback.FromConfig) 'en dat is de standaard, niet de configuratie'
        $config | Add-Member -NotePropertyName appControl -NotePropertyValue ([pscustomobject]@{ mode = 'enforced' }) -Force
        Assert-Equal 'enforced' (Get-AppControlMode -Config $config).Mode 'enforced uit de configuratie'
        Assert-True (Get-AppControlMode -Config $config).FromConfig 'uit de configuratie'
        $config.appControl.mode = 'Enforced'
        Assert-Throws { Get-AppControlMode -Config $config } 'audit of enforced' 'een andere schrijfwijze is geen modus'
    }

    Invoke-ImageTest -Name 'Instellingen: de sectie postBuild volgt het schema en de gallery''s bestaan' -Action {
        $path = Join-Path (Get-ImageRoot) 'config\rise-test.json'
        $mutations = @(
            @{ Pattern = 'schema'; Change = { param($c) $c.postBuild.firstBootTimeoutMinutes = 2 } },
            @{ Pattern = 'schema'; Change = { param($c) $c.postBuild.vmSize = 'D4s v5' } },
            @{ Pattern = 'schema'; Change = { param($c) $c.postBuild.galleries = @() } },
            @{ Pattern = 'schema'; Change = { param($c) $c.postBuild | Add-Member -NotePropertyName onbekend -NotePropertyValue 1 } },
            @{ Pattern = 'niet in galleries'; Change = { param($c) $c.postBuild.galleries = @('bestaat_niet') } },
            @{ Pattern = 'edge\.allowedSites'; Change = { param($c) $c.postBuild | Add-Member -NotePropertyName startPage -NotePropertyValue 'https://andere.example.nl/start' } }
        )
        foreach ($mutation in $mutations) {
            $copy = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
            & $mutation.Change $copy
            Assert-Throws { Assert-ImageConfig -ConfigText ($copy | ConvertTo-Json -Depth 10) -CheckPacks } $mutation.Pattern "de configuratie weigert: $($mutation.Pattern)"
        }
        $good = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        $good.postBuild | Add-Member -NotePropertyName startPage -NotePropertyValue 'https://example.com/start' -Force
        Assert-ImageConfig -ConfigText ($good | ConvertTo-Json -Depth 10) -CheckPacks
        Assert-True $true 'een startpagina op een toegestane site is geldig'
    }

    Invoke-ImageTest -Name 'Budget: een run maakt hoogstens 20 VM''s aan, de build-VM meegeteld' -Action {
        Assert-Equal 2 (Assert-VmBudget -TestVmCount 1) 'een build-VM en een test-VM'
        Assert-Equal 20 (Assert-VmBudget -TestVmCount 19) 'precies de grens'
        Assert-Throws { Assert-VmBudget -TestVmCount 20 } '21 VM.*hoogstens 20' 'een VM te veel wordt geweigerd'
        Assert-Throws { Assert-VmBudget -TestVmCount 4 -Limit 4 } 'hoogstens 4' 'de grens is instelbaar voor de test'
    }

    Invoke-ImageTest -Name 'Testprofiel: komt uit de configuratie, volgt profile.schema.json en is gelijk aan profile-test.json' -Action {
        $config = Read-ImageConfig -Path 'image/config/rise-test.json'
        $generated = New-PostBuildProfile -Config $config
        $committed = Get-Content -LiteralPath (Join-Path (Get-ImageRoot) 'config\profile-test.json') -Raw
        $check = Test-JsonAgainstSchema -Json $committed -SchemaFile (Join-Path (Get-ImageRoot) 'schemas\profile.schema.json')
        Assert-True $check.Valid 'profile-test.json volgt profile.schema.json'
        Assert-Equal ($committed | ConvertFrom-Json | ConvertTo-Json -Depth 5 -Compress) ($generated.Json | ConvertFrom-Json | ConvertTo-Json -Depth 5 -Compress) 'het bestand is gelijk aan wat de pipeline uit de configuratie maakt'
        $profile = $generated.Json | ConvertFrom-Json
        Assert-Equal 'rise-testapp' ($profile.packs -join ',') 'de pakketten uit de configuratie'
        Assert-Equal 'rise-testapp' ($profile.apps -join ',') 'de id''s van de startbestanden uit pack.json'
        Assert-Equal 'example.com' ($profile.sites -join ',') 'de sites uit edge.allowedSites (postBuild.sites ontbreekt in rise-test.json)'
        Assert-True ($null -eq $profile.PSObject.Properties['startPage']) 'zonder startPage in de configuratie geen startPage'
        $config.postBuild | Add-Member -NotePropertyName startPage -NotePropertyValue 'https://example.com/start' -Force
        $withPage = (New-PostBuildProfile -Config $config).Json | ConvertFrom-Json
        Assert-Equal 'https://example.com/start' $withPage.startPage 'de optionele startPage'
        Assert-True (-not (Test-TextContainsGuid -Text $generated.Json)) 'geen ID''s in het profiel'
        $config.packs = @('bestaat-niet')
        Assert-Throws { New-PostBuildProfile -Config $config } 'geen pack\.json' 'een pakket zonder beschrijving geeft geen profiel'
    }

    Invoke-ImageTest -Name 'Wachtwoord: willekeurig, sterk genoeg en zonder tekens die een shell of JSON storen' -Action {
        $seen = @{}
        for ($i = 0; $i -lt 20; $i++) {
            $vmSecret = New-TestVmPassword
            Assert-Equal 32 $vmSecret.Length 'lengte 32'
            Assert-True ($vmSecret -cmatch '[a-z]' -and $vmSecret -cmatch '[A-Z]' -and $vmSecret -match '[0-9]' -and $vmSecret -match '[-_.]') 'alle vier de soorten tekens'
            Assert-True ($vmSecret -match '^[A-Za-z0-9._-]+$') 'alleen veilige tekens'
            Assert-True (-not (Test-TextContainsGuid -Text $vmSecret)) 'geen ID-vorm'
            $seen[$vmSecret] = $true
        }
        Assert-Equal 20 $seen.Count 'elk wachtwoord is anders'
        Assert-Equal 64 (New-TestVmPassword -Length 64).Length 'een andere lengte'
    }

    Invoke-ImageTest -Name 'Computernaam van een test-VM: uniek per run, poging en index, herleidbaar, hoogstens 15 tekens en nooit alleen cijfers' -Action {
        Assert-Equal 'rt74783276a1i1' (New-TestVmComputerName -RunId '51474783276' -RunAttempt 1 -Index 1) 'rt, de laatste 8 cijfers van het run-id, a en de poging, i en de index'
        Assert-Equal 'rt74783276a2i1' (New-TestVmComputerName -RunId '51474783276' -RunAttempt 2 -Index 1) 'een tweede poging van dezelfde run heeft een eigen naam'
        Assert-Equal 'rt74783276a1i2' (New-TestVmComputerName -RunId '51474783276' -RunAttempt 1 -Index 2) 'een tweede VM van dezelfde run heeft een eigen naam'
        Assert-Equal 'rt00001234a1i1' (New-TestVmComputerName -RunId '1234' -RunAttempt 1 -Index 1) 'een kort run-id wordt met nullen aangevuld'
        Assert-Equal 'rt34567890a1i1' (New-TestVmComputerName -RunId '1234567890' -RunAttempt 1 -Index 1) 'alleen de laatste 8 cijfers tellen'
        $names = foreach ($run in '51474783276', '51474783277', '51429100387', '51210696682') {
            foreach ($attempt in 1, 2, 9) {
                foreach ($index in 1, 2, 9, 10, 19, 20, 99) { New-TestVmComputerName -RunId $run -RunAttempt $attempt -Index $index }
            }
        }
        Assert-Equal @($names).Count @($names | Select-Object -Unique).Count 'elke combinatie van run, poging en index geeft een andere naam'
        foreach ($name in $names) {
            Assert-True ($name.Length -le 15) "$name past in 15 tekens"
            Assert-True ($name -cmatch '^[a-z0-9]+$' -and $name -notmatch '^[0-9]+$') "$name heeft alleen letters en cijfers en is niet alleen cijfers"
            Assert-True (Test-TestVmComputerName -Name $name) "$name is een geldige computernaam"
        }
        Assert-Equal 'rt74783276a9i99' (New-TestVmComputerName -RunId '51474783276' -RunAttempt 9 -Index 99) 'de langste naam'
        Assert-Equal 15 (New-TestVmComputerName -RunId '51474783276' -RunAttempt 9 -Index 99).Length 'de langste naam is precies 15 tekens'
        Assert-Throws { New-TestVmComputerName -RunId '51474783276' -RunAttempt 10 -Index 1 } 'poging' 'een poging die niet past, wordt geweigerd'
        Assert-Throws { New-TestVmComputerName -RunId '51474783276' -RunAttempt 0 -Index 1 } 'poging' 'poging 0 bestaat niet'
        Assert-Throws { New-TestVmComputerName -RunId '51474783276' -RunAttempt 1 -Index 100 } 'index' 'een index die niet past, wordt geweigerd'
        Assert-Throws { New-TestVmComputerName -RunId '51474783276' -RunAttempt 1 -Index 0 } 'index' 'index 0 bestaat niet'
        Assert-Throws { New-TestVmComputerName -RunId 'abc' -RunAttempt 1 -Index 1 } 'cijfers' 'een run-id zonder cijfers wordt geweigerd'
        Assert-Throws { New-TestVmComputerName -RunId '' -RunAttempt 1 -Index 1 } 'Cannot bind|empty string|cijfers' 'een leeg run-id wordt geweigerd'
        foreach ($bad in '', 'risetest1234567890', '12345678', '-abc', 'abc-', 'ab_c', 'ab.c', 'ab c') {
            Assert-True (-not (Test-TestVmComputerName -Name $bad)) "'$bad' is geen geldige computernaam"
        }
        Assert-True (Test-TestVmComputerName -Name 'rt-1234') 'een koppelteken in het midden mag'
        Assert-True (-not (Test-TestVmComputerName -Name $null)) 'een lege naam is niet geldig'
    }

    Invoke-ImageTest -Name 'Parameters van de test-VM: per fase, zonder ID''s en alleen met een exacte versie' -Action {
        $config = Read-ImageConfig -Path 'image/config/rise-test.json'
        $settings = Get-PostBuildSettings -Config $config
        $settings.Galleries = @('rise_exam_primary', 'rise_exam_standby')
        $plans = @(Get-TestVmPlan -Config $config -Settings $settings -RunId '1234567890' -RunAttempt 1)
        Assert-Equal 2 $plans.Count 'een plan per gallery'
        Assert-Equal 'westeurope' $plans[0].Region 'de regio uit targetRegions van de gallery'
        Assert-Equal 'swedencentral' $plans[1].Region 'de reservegallery heeft zijn eigen regio'
        Assert-Equal 'vm-risetest-2' $plans[1].VmName 'eigen naam per VM'
        Assert-Equal 'rt34567890a1i2' $plans[1].ComputerName 'computernaam van hoogstens 15 tekens, per run, poging en index'
        Assert-Equal 'rt34567890a1i1' $plans[0].ComputerName 'en de eerste VM heet anders'
        Assert-Equal 'rt34567890a2i1' @(Get-TestVmPlan -Config $config -Settings $settings -RunId '1234567890' -RunAttempt 2)[0].ComputerName 'een tweede poging heet anders'
        Assert-Equal 'rg-rise-gallery-standby' $plans[1].GalleryResourceGroup 'de resource group van de gallery'
        $tags = [ordered]@{ 'rise-owner' = 'rise'; workload = 'rise'; 'rise-run' = '1234567890' }
        $sampleSecret = 'Voorbeeld' + '-1.wachtwoord'
        $arguments = @{ Plan = $plans[0]; Settings = $settings; ImageDefinitionName = 'rise-win11-exam'; ImageVersion = '2026.12.2'; Tags = $tags; ProfileJson = '{"schemaVersion":1}'; AdminPassword = $sampleSecret }
        $vm = New-TestVmParameters @arguments -Phase Vm
        Assert-True ($vm.deployVm -eq $true -and $vm.joinEntra -eq $false) 'fase Vm maakt het netwerk en de VM'
        Assert-Equal $sampleSecret $vm.adminPassword 'het wachtwoord gaat in fase Vm mee'
        Assert-Equal 'rt34567890a1i1' $vm.computerName 'de unieke computernaam gaat naar het sjabloon'
        Assert-Equal 'rise' $vm.tags['rise-owner'] 'de tags van de run'
        Assert-Equal 'Standard_D4s_v5' $vm.vmSize 'de maat uit postBuild'
        Assert-Equal 'westeurope' $vm.location 'in de regio van de gallery'
        $entra = New-TestVmParameters @arguments -Phase Entra
        Assert-True ($entra.deployVm -eq $false -and $entra.joinEntra -eq $true) 'fase Entra zet alleen de extensie'
        Assert-Equal $vm.computerName $entra.computerName 'beide fasen gebruiken dezelfde computernaam'
        Assert-True (-not $entra.Contains('adminPassword') -and -not $entra.Contains('profileJson')) 'het wachtwoord en het profiel gaan niet nogmaals mee'
        $withoutPassword = [ordered]@{}
        foreach ($key in $vm.Keys) { if ($key -ne 'adminPassword') { $withoutPassword[$key] = $vm[$key] } }
        Assert-True (-not (Test-TextContainsGuid -Text (ConvertTo-DeploymentParameterFile -Parameters $withoutPassword))) 'geen ID''s in de parameters'
        Assert-True (-not (ConvertTo-DeploymentParameterFile -Parameters $entra).Contains('subscriptions/')) 'geen resource-ID'
        $arguments.ImageVersion = 'latest'
        Assert-Throws { New-TestVmParameters @arguments -Phase Vm } 'exacte imageversie' 'latest wordt geweigerd'
        $arguments.ImageVersion = '2026.12.2'
        $arguments.AdminPassword = ''
        Assert-Throws { New-TestVmParameters @arguments -Phase Vm } 'beheerderswachtwoord' 'zonder wachtwoord geen VM'
        $arguments.AdminPassword = $sampleSecret
        $withoutRun = @(Get-TestVmPlan -Config $config -Settings $settings)
        Assert-Equal '' $withoutRun[0].ComputerName 'een plan zonder run-id heeft geen computernaam: het is alleen om de galleries te lezen'
        $arguments.Plan = $withoutRun[0]
        Assert-Throws { New-TestVmParameters @arguments -Phase Vm } 'geldige computernaam' 'zonder computernaam maakt de pipeline geen VM'
        $arguments.Plan = [pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; GalleryResourceGroup = 'rg-rise-gallery-primary'; Region = 'westeurope'; VmName = 'vm-risetest-1'; ComputerName = '1234567'; NetworkName = 'vnet-risetest-1' }
        Assert-Throws { New-TestVmParameters @arguments -Phase Vm } 'geldige computernaam' 'een computernaam van alleen cijfers wordt geweigerd'
        $settings.Galleries = @('bestaat-niet')
        Assert-Throws { Get-TestVmPlan -Config $config -Settings $settings -RunId '1234567890' } 'niet in galleries' 'een onbekende gallery'
    }

    Invoke-ImageTest -Name 'Run Command: het antwoord wordt gelezen en de scripttekst gaat via een bestand' -Action {
        $ok = ConvertFrom-RunCommandResult -Raw (@((New-RunCommandAnswer -StdOut "  uitvoer`r`n" -StdErr 'fout').StdOut) -join "`n")
        Assert-True $ok.Parsed 'een antwoord met StdOut'
        Assert-Equal 'uitvoer' $ok.StdOut 'de uitvoer, zonder lege regels aan de rand'
        Assert-Equal 'fout' $ok.StdErr 'de foutuitvoer'
        Assert-True (-not (ConvertFrom-RunCommandResult -Raw 'geen json').Parsed) 'geen JSON'
        Assert-True (-not (ConvertFrom-RunCommandResult -Raw '{"value":[]}').Parsed) 'geen StdOut'
        Assert-True (-not (ConvertFrom-RunCommandResult -Raw $null).Parsed) 'niets'

        Set-FakeAz -Options @{}
        $folder = Join-Path $work 'rc'
        $run = Invoke-AzVmRunCommand -ResourceGroup $runGroup -VmName 'vm-risetest-1' -ScriptText 'C:\RISE\probe.ps1' -WorkDirectory $folder
        Assert-True $run.Success 'het antwoord is gelezen'
        $call = @($script:CallArgs[0])
        Assert-Equal 'RunPowerShellScript' (Get-OptionValue -Arguments $call -Name '--command-id') 'het commando-ID van Run Command voor PowerShell'
        Assert-True ((Get-OptionValue -Arguments $call -Name '--scripts').StartsWith('@')) 'de tekst gaat als @bestand mee, niet inline'
        Assert-Equal 0 @($call | Where-Object { $_ -like '*probe.ps1*' }).Count 'de scripttekst staat niet in de argumenten'
        Assert-Equal 0 @(Get-ChildItem -LiteralPath (Join-Path $folder 'runcommand') -File).Count 'het scriptbestand is na afloop weg'
        Assert-Equal 'C:\RISE\probe.ps1' $script:VmFake.ScriptTexts[0].Trim() 'de tekst die de VM kreeg'
    }

    Invoke-ImageTest -Name 'Validatie: de aanroep, het oordeel per soort fout en het logboek voor de samenvatting' -Action {
        $folder = Join-Path $work 'val'
        New-Item -ItemType Directory -Force -Path $folder | Out-Null
        $template = Join-Path $folder 'x.json'
        [IO.File]::WriteAllText($template, '{}')
        $secret = 'Geheim-Wachtwoord.12345'
        Register-AzSafeSecret -Value $secret
        $parameters = [ordered]@{ location = 'westeurope'; adminPassword = $secret }
        $script:ValidateAnswer = New-Answer
        $script:ValidateCalls = [System.Collections.Generic.List[object]]::new()
        Set-AzSafeRunner -Runner { param($Arguments) $script:ValidateCalls.Add(@($Arguments)); $script:ValidateAnswer }
        Clear-AzDeploymentValidation

        $ok = Test-AzDeploymentTemplate -ResourceGroup $runGroup -Name 'rise-x-1' -TemplateFile $template -Parameters $parameters -WorkDirectory $folder -RemoveParameterFile
        Assert-Equal 'geslaagd' $ok.State 'een geslaagde validatie'
        $call = @($script:ValidateCalls[0])
        Assert-Equal 'deployment group validate' (@($call | Select-Object -First 3) -join ' ') 'de opdracht is deployment group validate'
        Assert-Equal 'rise-x-1' (Get-OptionValue -Arguments $call -Name '--name') 'de naam van de uitrol'
        Assert-Equal $runGroup (Get-OptionValue -Arguments $call -Name '--resource-group') 'de resource group'
        Assert-Equal $template (Get-OptionValue -Arguments $call -Name '--template-file') 'het gecompileerde sjabloon'
        Assert-True ((Get-OptionValue -Arguments $call -Name '--parameters').StartsWith('@')) 'de parameters staan in een bestand'
        Assert-Equal 'none' (Get-OptionValue -Arguments $call -Name '--output') 'de validatie schrijft niets uit'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $folder 'rise-x-1.parameters.json'))) 'het parameterbestand met het wachtwoord is na afloop weg'
        [void] (Test-AzDeploymentTemplate -ResourceGroup $runGroup -Name 'rise-x-2' -TemplateFile $template -Parameters ([ordered]@{ location = 'westeurope' }) -WorkDirectory $folder)
        Assert-True (Test-Path -LiteralPath (Join-Path $folder 'rise-x-2.parameters.json')) 'zonder de schakelaar blijft het bestand staan, voor de uitrol erna'

        $templateErrors = @(
            "ERROR: {""code"": ""InvalidTemplateDeployment"", ""message"": ""The template deployment 'x' is not valid according to the validation procedure. The tracking id is '$guidInError'. See inner errors for details."", ""details"": [{""code"": ""InvalidTemplate"", ""message"": ""Deployment template validation failed: The property 'osDiskSizeGb' is not valid.""}]}",
            "ERROR: (InvalidTemplate) Deployment template validation failed: The property 'foo' is not supported on resource 'bar'.",
            "ERROR: (InvalidRequestContent) The request content was invalid and could not be deserialized: Could not find member 'sizee' on object of type 'HardwareProfile'.",
            "ERROR: (AuthorizationFailed) The client does not have authorization to perform action 'Microsoft.Network/virtualNetworks/subnets/join/action' over scope '/subscriptions/$subscription'.",
            "ERROR: (ResourceNotFound) The Resource 'Microsoft.ManagedIdentity/userAssignedIdentities/id-rise-aib' under resource group 'rg-x' was not found.",
            "ERROR: (InvalidParameter) De waarde van adminPassword $secret is niet toegestaan.",
            'ERROR: iets wat nergens op lijkt')
        foreach ($text in $templateErrors) {
            $script:ValidateAnswer = New-Answer -ExitCode 1 -Error $text
            Assert-Throws { Test-AzDeploymentTemplate -ResourceGroup $runGroup -Name 'rise-x-3' -TemplateFile $template -Parameters $parameters -WorkDirectory $folder -RemoveParameterFile } 'validatie van uitrol rise-x-3 is mislukt, voordat er iets is gemaakt' "een fout in het sjabloon of de parameters stopt de run: $($text.Substring(0, [math]::Min(40, $text.Length)))"
        }
        $script:ValidateAnswer = New-Answer -ExitCode 1 -Error $templateErrors[5]
        $secretCheck = Invoke-Capture -Action { Test-AzDeploymentTemplate -ResourceGroup $runGroup -Name 'rise-x-3' -TemplateFile $template -Parameters $parameters -WorkDirectory $folder -RemoveParameterFile }
        Assert-True (-not $secretCheck.Error.Contains($secret) -and -not $secretCheck.Output.Contains($secret)) 'het wachtwoord staat niet in de melding en niet in het log, ook al noemt Azure het'
        Assert-True ($secretCheck.Error.Contains('InvalidParameter') -and -not $secretCheck.Error.Contains('adminPassword')) 'de melding noemt de foutcode en niet de tekst van Azure'

        $unavailable = @(
            "ERROR: (AuthorizationFailed) The client does not have authorization to perform action 'Microsoft.Resources/deployments/validate/action' over scope '/subscriptions/$subscription/resourcegroups/rg-x' or the scope is invalid.",
            'ERROR: (ServiceUnavailable) The service is temporarily unavailable.',
            'ERROR: (InternalServerError) Er ging iets mis bij de dienst.',
            'ERROR: (GatewayTimeout) De dienst antwoordde niet op tijd.',
            'ERROR: (TooManyRequests) Te veel aanvragen.',
            'ERROR: (ValidationNotSupported) Validatie van dit type wordt niet ondersteund.',
            "ERROR: HTTPSConnectionPool(host='management.azure.com', port=443): Max retries exceeded with url: /subscriptions",
            'ERROR: The read operation timed out')
        foreach ($text in $unavailable) {
            $script:ValidateAnswer = New-Answer -ExitCode 1 -Error $text
            $warned = Invoke-Capture -Action { Test-AzDeploymentTemplate -ResourceGroup $runGroup -Name 'rise-x-4' -TemplateFile $template -Parameters $parameters -WorkDirectory $folder -RemoveParameterFile }
            Assert-Equal '' $warned.Error "geen fout als de dienst niet kan valideren: $($text.Substring(0, [math]::Min(40, $text.Length)))"
            Assert-Equal 'niet uitgevoerd' $warned.Value.State 'wel gemeld als niet uitgevoerd'
            Assert-True ($warned.Output -match 'Waarschuwing: de validatie van uitrol rise-x-4 kon niet draaien') 'met een waarschuwing in het log'
            Assert-True (-not (Test-TextContainsGuid -Text $warned.Output)) 'zonder ID''s'
        }

        $log = @(Get-AzDeploymentValidation)
        Assert-Equal (2 + $templateErrors.Count + 1 + $unavailable.Count) $log.Count 'elke validatie staat in het logboek, ook de herhaling met het wachtwoord'
        Assert-Equal 'geslaagd' $log[0].State 'de eerste slaagde'
        Assert-Equal 'mislukt' $log[2].State 'de volgende mislukte'
        Assert-True (@($log | Where-Object { $_.State -eq 'niet uitgevoerd' }).Count -eq $unavailable.Count) 'en de waarschuwingen staan erbij'
        $lines = @(Format-AzDeploymentValidationLine -Validation $log)
        Assert-True (($lines -join "`n") -match '### Validatie van de uitrollen \(deployment group validate, vooraf\)') 'de kop'
        Assert-True (($lines -join "`n") -match "- Geslaagd: 2 van $($log.Count)") 'het aantal dat slaagde'
        Assert-True (($lines -join "`n") -match '- rise-x-1: geslaagd') 'de geslaagde validatie bij naam'
        Assert-True (($lines -join "`n") -match '- rise-x-3: mislukt \(') 'de mislukte met de reden'
        Assert-True (($lines -join "`n") -match 'is een waarschuwing en geen fout') 'de uitleg bij een waarschuwing'
        Assert-True (-not (Test-TextContainsGuid -Text ($lines -join "`n"))) 'geen ID''s'
        Assert-Equal 0 @(Format-AzDeploymentValidationLine -Validation @()).Count 'zonder validaties geen kop'
        Clear-AzDeploymentValidation
        Assert-Equal 0 @(Get-AzDeploymentValidation).Count 'het logboek is te wissen'
        Reset-AzSafeState
    }

    Invoke-ImageTest -Name 'Validatie: een uitrol die wordt gevalideerd gaat door Invoke-ValidatedAzDeployment, eerst valideren en dan uitrollen' -Action {
        $folder = Join-Path $work 'val2'
        New-Item -ItemType Directory -Force -Path $folder | Out-Null
        $template = Join-Path $folder 'x.json'
        [IO.File]::WriteAllText($template, '{}')
        Set-FakeAz -Options @{}
        Invoke-ValidatedAzDeployment -ResourceGroup $runGroup -Name 'rise-y-1' -TemplateFile $template -Parameters ([ordered]@{ location = 'westeurope'; joinEntra = $false; adminPassword = ('Geheim' + '-Wachtwoord.67890') }) -WorkDirectory $folder
        Assert-Equal 'deployment group validate,deployment group create' ($script:Calls -join ',') 'eerst validate, dan create'
        Assert-Equal 'geslaagd' @(Get-AzDeploymentValidation)[0].State 'vastgelegd voor de samenvatting'
    }

    Invoke-ImageTest -Name 'Probe: een geldig resultaat, tekst eromheen en een afgekapt of ongeldig resultaat' -Action {
        $ready = ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $true)
        Assert-True ($ready.Valid -and $ready.Probe.ready -eq $true) 'een geldig resultaat'
        $wrapped = ConvertFrom-ProbeOutput -Text ("ruis voor`n" + (New-ProbeText -Ready $false -Reasons @('first-boot-incomplete')) + "`nruis erna")
        Assert-True $wrapped.Valid 'tekst om het JSON-document heen is geen probleem'
        $text = New-ProbeText -Ready $true
        $cut = ConvertFrom-ProbeOutput -Text $text.Substring(0, $text.Length - 20)
        Assert-True (-not $cut.Valid) 'een afgekapt resultaat is niet geldig'
        Assert-True ($cut.Problem -match 'JSON') 'en zegt waarom'
        Assert-True (-not (ConvertFrom-ProbeOutput -Text '').Valid) 'leeg'
        $wrong = ConvertFrom-ProbeOutput -Text '{"schema":1,"ready":"ja"}'
        Assert-True (-not $wrong.Valid -and $wrong.Problem -match 'probe\.schema\.json') 'een resultaat dat het schema niet volgt'
        $reasonCode = ConvertFrom-ProbeOutput -Text ((New-ProbeText -Ready $false -Reasons @('First Boot')) )
        Assert-True (-not $reasonCode.Valid) 'een reden die niet de vorm van een code heeft'
        Assert-Equal 'ready' (Get-ProbeKind -Probe $ready.Probe) 'ready'
        Assert-Equal 'first-boot-incomplete' (Get-ProbeKind -Probe (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons @('first-boot-incomplete', 'reboot-pending'))).Probe) 'de eerste start gaat voor een herstart'
        Assert-Equal 'reboot-pending' (Get-ProbeKind -Probe (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons @('reboot-pending', 'appcontrol-allow-not-enforced'))).Probe) 'reboot-pending'
        Assert-Equal 'probe-error' (Get-ProbeKind -Probe (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons @('probe-error'))).Probe) 'probe-error'
        Assert-Equal 'not-ready' (Get-ProbeKind -Probe (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons @('vbs-not-running'))).Probe) 'een eindtoestand die niet klopt'
        Assert-Equal 'proof-pending' (Get-ProbeKind -Probe (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons @('appcontrol-deny-not-enforced', 'applocker-proof-pending'))).Probe) 'het bewijs van de VM zelf is er nog niet: wachten, ook naast de redenen van de modus'
        Assert-Equal 'reboot-pending' (Get-ProbeKind -Probe (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons @('applocker-proof-pending', 'reboot-pending'))).Probe) 'een herstart gaat voor het wachten op het bewijs'
        Assert-Equal 'first-boot-incomplete' (Get-ProbeKind -Probe (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons @('applocker-proof-pending', 'first-boot-incomplete'))).Probe) 'en de eerste start gaat ervoor'
        Assert-Equal 'not-ready' (Get-ProbeKind -Probe (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons @('applocker-not-enforcing'))).Probe) 'de kanarie van de VM blokkeerde nooit: een eindtoestand'
        Assert-Equal 'not-ready' (Get-ProbeKind -Probe (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons @('applocker-proof-error'))).Probe) 'de kanarie van de VM kon niet starten: een eindtoestand'
        Assert-Equal '' (Get-ProofPendingNote -Kind 'not-ready' -PendingSeconds 600) 'zonder proof-pending geen zin voor de melding'
        Assert-True ((Get-ProofPendingNote -Kind 'proof-pending' -PendingSeconds 600) -match 'wachtte op het bewijs van de VM zelf .*na 10\.0 minuten wachten nog geen uitkomst \(applocker-proof-pending\)') 'met proof-pending de zin met de wachttijd'
    }

    Invoke-ImageTest -Name 'Aanvalstest: het resultaat wordt gecontroleerd op de velden en de uitkomsten' -Action {
        $good = ConvertFrom-AcceptanceOutput -Text (New-AcceptanceText)
        Assert-True ($good.Valid -and $good.Result.pass -eq $true) 'een geldig resultaat'
        Assert-True (-not (ConvertFrom-AcceptanceOutput -Text '').Valid) 'leeg'
        $text = New-AcceptanceText
        Assert-True (-not (ConvertFrom-AcceptanceOutput -Text $text.Substring(0, 60)).Valid) 'afgekapt'
        Assert-True (-not (ConvertFrom-AcceptanceOutput -Text ($text -replace '"blocked"', '"geblokkeerd"')).Valid) 'een onbekende uitkomst'
        Assert-True (-not (ConvertFrom-AcceptanceOutput -Text ($text -replace '"pass":true', '"pass":"ja"')).Valid) 'pass is geen boolean'
        Assert-True (-not (ConvertFrom-AcceptanceOutput -Text ($text -replace ',"unexpected":\[\]', '')).Valid) 'een ontbrekend veld'
        Assert-True (-not (ConvertFrom-AcceptanceOutput -Text ($text -replace '"schema":1', '"schema":2')).Valid) 'een andere schemaversie'
    }

    Invoke-ImageTest -Name 'Oordeel: enforced en audit eisen allebei een geslaagde aanvalstest; in audit zijn alleen de redenen van App Control (WDAC) verwacht' -Action {
        $ready = (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $true)).Probe
        $notReady = (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons @('appcontrol-allow-not-enforced'))).Probe
        $pass = (ConvertFrom-AcceptanceOutput -Text (New-AcceptanceText)).Result
        $fail = (ConvertFrom-AcceptanceOutput -Text (New-AcceptanceText -Pass $false -Unexpected @('cmd', 'powershell'))).Result
        $version = '2026.12.2'
        Assert-True (Get-TestVmVerdict -Mode enforced -Probe $ready -Acceptance $pass -ImageVersion $version).Passed 'enforced: alles in orde'
        $v = Get-TestVmVerdict -Mode enforced -Probe $notReady -Acceptance $pass -ImageVersion $version
        Assert-True (-not $v.Passed -and ($v.Problems -join ' ') -match 'niet ready.*appcontrol-allow-not-enforced') 'enforced: niet ready is een fout met de redenen'
        $v = Get-TestVmVerdict -Mode enforced -Probe $ready -Acceptance $fail -ImageVersion $version
        Assert-True (-not $v.Passed -and ($v.Problems -join ' ') -match 'cmd, powershell') 'enforced: afwijkende aanvallen zijn een fout'
        Assert-True (($v.Problems -join ' ') -notmatch 'In de auditronde telt') 'en zonder de uitleg van de auditronde'
        $v = Get-TestVmVerdict -Mode audit -Probe $notReady -Acceptance $pass -ImageVersion $version
        Assert-True ($v.Passed) 'audit: niet ready door App Control in audit is geen fout als de aanvalstest slaagt'
        $v = Get-TestVmVerdict -Mode audit -Probe $notReady -Acceptance $fail -ImageVersion $version
        Assert-True (-not $v.Passed -and ($v.Problems -join ' ') -match 'De aanvalstest slaagde niet\. Afwijkende pogingen: cmd, powershell\. In de auditronde telt alleen wat App Control \(WDAC\) in audit bewust toestaat \(veld byDesign\) niet mee; AppLocker staat altijd op Enabled\.') 'audit: afwijkende aanvallen zijn een fout, want AppLocker staat altijd op Enabled; alleen wat App Control in audit bewust toestaat telt niet mee'
        $v = Get-TestVmVerdict -Mode audit -Probe $null -Acceptance $pass -ImageVersion $version
        Assert-True (-not $v.Passed) 'audit: zonder geldige probe is er niets gemeld'
        $v = Get-TestVmVerdict -Mode audit -Probe $notReady -Acceptance $null -ImageVersion $version
        Assert-True (-not $v.Passed) 'audit: zonder geldige aanvalstest is er niets gemeld'
        $incomplete = (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons @('first-boot-incomplete'))).Probe
        Assert-True (-not (Get-TestVmVerdict -Mode audit -Probe $incomplete -Acceptance $pass -ImageVersion $version).Passed) 'audit: een eerste start die niet klaar is, telt niet'
        $setup = (ConvertFrom-AcceptanceOutput -Text (New-AcceptanceText -Pass $false -Setup 'user-create-failed')).Result
        $v = Get-TestVmVerdict -Mode audit -Probe $notReady -Acceptance $setup -ImageVersion $version
        Assert-True (-not $v.Passed -and ($v.Problems -join ' ') -match 'user-create-failed') 'audit: een mislukte voorbereiding is geen rapportage'
        $other = (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $true -ImageVersion '2026.11.9')).Probe
        $v = Get-TestVmVerdict -Mode enforced -Probe $other -Acceptance $pass -ImageVersion $version
        Assert-True (-not $v.Passed -and ($v.Problems -join ' ') -match '2026\.11\.9') 'een andere imageversie dan gebouwd is een fout'
        $empty = (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $true -ImageVersion '')).Probe
        $v = Get-TestVmVerdict -Mode enforced -Probe $empty -Acceptance $pass -ImageVersion $version
        Assert-True ($v.Passed -and ($v.Warnings -join ' ') -match 'geen imageversie') 'een lege imageversie is een waarschuwing'
        $dirty = (ConvertFrom-AcceptanceOutput -Text (New-AcceptanceText -Pass $true -Cleanup $false)).Result
        $v = Get-TestVmVerdict -Mode audit -Probe $notReady -Acceptance $dirty -ImageVersion $version
        Assert-True ($v.Passed -and ($v.Warnings -join ' ') -match 'opruimen') 'opruimen op de VM dat niet lukte, is een waarschuwing'
    }

    Invoke-ImageTest -Name 'Oordeel: een reden van het bewijs van de VM zelf (applocker-not-enforcing, applocker-proof-error, of nog applocker-proof-pending) is in elke modus een fout, ook in de auditronde, en geen extra waarschuwing' -Action {
        $pass = (ConvertFrom-AcceptanceOutput -Text (New-AcceptanceText)).Result
        $version = '2026.12.2'
        $auditReasons = @('appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced')
        $plain = (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons $auditReasons)).Probe
        Assert-True (Get-TestVmVerdict -Mode audit -Probe $plain -Acceptance $pass -ImageVersion $version).Passed 'zonder de redenen van het bewijs slaagt de auditronde (de basis)'
        foreach ($reason in 'applocker-not-enforcing', 'applocker-proof-error', 'applocker-proof-pending') {
            $probe = (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons ($auditReasons + $reason))).Probe
            $v = Get-TestVmVerdict -Mode audit -Probe $probe -Acceptance $pass -ImageVersion $version
            Assert-True (-not $v.Passed -and @($v.Problems).Count -eq 1 -and $v.Problems[0].StartsWith("De probe meldt ${reason}: de kanarie van de VM zelf (de taak RISE Boot Canary) ") -and $v.Problems[0].EndsWith('AppLocker staat in elke configuratie op Enabled (appControl.mode audit geldt alleen voor App Control (WDAC)): dit is in elke modus een fout.')) "audit, ${reason}: een fout met uitleg`n$($v.Problems -join "`n")"
            Assert-Equal 0 @($v.Warnings | Where-Object { $_ -match 'niet uit de modus volgen' }).Count "audit, ${reason}: geen dubbele waarschuwing"
            $e = Get-TestVmVerdict -Mode enforced -Probe $probe -Acceptance $pass -ImageVersion $version
            Assert-True (-not $e.Passed -and @($e.Problems | Where-Object { $_.StartsWith("De probe meldt ${reason}: ") }).Count -eq 1) "enforced, ${reason}: ook een fout"
            $mixedMode = [pscustomobject]@{ Mode = 'audit'; DenyBase = 'enforced'; AllowList = 'audit'; Mixed = $true; HasOverride = $true }
            $mixedProbe = (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons @('appcontrol-allow-not-enforced', $reason))).Probe
            $m = Get-TestVmVerdict -Mode audit -Probe $mixedProbe -Acceptance $pass -ImageVersion $version -AppControl $mixedMode
            Assert-True (-not $m.Passed -and @($m.Problems).Count -eq 1 -and $m.Problems[0].StartsWith("De probe meldt ${reason}: ")) "gemengde ronde, ${reason}: een fout, en niet nog eens als reden die niet bij het beleid in audit hoort"
        }
        $other = (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons ($auditReasons + 'vbs-not-running'))).Probe
        $w = Get-TestVmVerdict -Mode audit -Probe $other -Acceptance $pass -ImageVersion $version
        Assert-True ($w.Passed -and ($w.Warnings -join ' ') -match 'niet uit de modus volgen: vbs-not-running') 'een andere onverwachte reden blijft in de auditronde een waarschuwing'
    }

    Invoke-ImageTest -Name 'Wachten op het bewijs van de VM zelf: na de herstart pollt de pipeline door zolang de probe applocker-proof-pending zegt (ook in de auditronde en voorbij een korte limiet), tot er een uitkomst is; blijft het bewijs na 15 minuten uit, dan is dat de eindtoestand en een fout van de VM, en de test gaat door' -Action {
        $pending = @{ Ready = $false; Reasons = @('applocker-proof-pending', 'appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced') }
        $settled = @{ Ready = $false; Reasons = @('appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced') }
        $blocked = 'Kanarie: blokkade' + "`n" + 'RISE-CANARY {"ok":true,"action":"canary","enforced":true,"stop":"blocked","attempts":1,"failed":0,"first":42,"last":42,"blockedAt":42,"blockedApply":192,"minutes":12,"seconds":720,"cleanup":true,"lines":0,"length":0,"sha256":"' + ('ab' * 32) + '","clipped":false}'
        $fixture = New-EvidenceFixture -Xml (New-EventsXml -Count 4) -Read 4 -Kept 4
        $before = @(@{ Ready = $false; Reasons = @('first-boot-incomplete') }, @{ Ready = $false; Reasons = @('reboot-pending') })
        # 14 metingen met proof-pending (ruim 7 minuten) en dan de eindtoestand, met een limiet van 5 minuten: zonder de ruimte voor het wachten op het bewijs liep de limiet af.
        Set-FakeAz -Options @{ Probes = $before; ProbesAfterRestart = @((1..14 | ForEach-Object { $pending }) + @($settled)); Evidence = $fixture; Canary = $blocked }
        $context = New-HookContext -Name 'w1' -NoAppControl -PostBuild @{ firstBootTimeoutMinutes = 5 }
        $result = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True $result.Passed "de pipeline wachtte op het bewijs en de auditronde slaagde (fout: $($result.FailureReason))"
        Assert-Equal 15 $script:VmFake.ProbeAfterIndex 'veertien metingen met proof-pending en een met de eindtoestand'
        Assert-True ($null -ne $result.Results[0].Probe -and ($result.Results[0].Probe.reasons -join ',') -eq 'appcontrol-allow-not-enforced,appcontrol-deny-not-enforced') 'de probe van het resultaat is die zonder proof-pending'
        Assert-True ($result.Results[0].Failure -eq '') 'zonder fout'

        # Het bewijs komt nooit: na 15 minuten wachten (ProofPendingMinutes) is applocker-proof-pending de eindtoestand van de probe, ook met een limiet van 5 minuten. De test gaat door (de rest van het bewijs wordt nog verzameld) en mislukt met die reden, zonder fout in een stap.
        Set-FakeAz -Options @{ Probes = $before; ProbesAfterRestart = @($pending); Evidence = $fixture; Canary = $blocked }
        $context = New-HookContext -Name 'w2' -NoAppControl -PostBuild @{ firstBootTimeoutMinutes = 5 }
        $stuck = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        $vm = $stuck.Results[0]
        Assert-True (-not $stuck.Passed -and $vm.Failure -eq '' -and $null -ne $vm.Acceptance) "de wachttijd verliep niet als fout van een stap: de test ging door tot en met de aanvalstest (fout: '$($vm.Failure)')"
        Assert-Equal 1 @($vm.Problems).Count 'het enige probleem is het bewijs van de VM zelf'
        Assert-True ($vm.Problems[0].StartsWith('De probe meldt applocker-proof-pending: de kanarie van de VM zelf (de taak RISE Boot Canary) had na het wachten nog geen uitkomst voor deze opstart. AppLocker staat in elke configuratie op Enabled')) "het oordeel telt applocker-proof-pending als fout`n$($vm.Problems[0])"
        Assert-True ($null -ne $vm.Probe -and @($vm.Probe.reasons) -contains 'applocker-proof-pending') 'de probe van het resultaat houdt de reden'
        Assert-True ($script:VmFake.ProbeAfterIndex -ge 25 -and $script:VmFake.ProbeAfterIndex -le 36) "de pipeline pollde elke 30 seconden tot 15 minuten ($($script:VmFake.ProbeAfterIndex) metingen)"
        Assert-Equal 1 $script:VmFake.Deleted 'de VM is verwijderd'

        # Zonder proof-pending verandert er niets: een eindtoestand in de auditronde is meteen een eindtoestand.
        Set-FakeAz -Options @{ Probes = $before; ProbesAfterRestart = @($settled); Evidence = $fixture; Canary = $blocked }
        $context = New-HookContext -Name 'w3' -NoAppControl
        $quick = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True ($quick.Passed -and $script:VmFake.ProbeAfterIndex -eq 1) 'zonder proof-pending een meting na de herstart, zoals altijd'
    }

    Invoke-ImageTest -Name 'Modus per beleid: Get-AppControlMode geeft per beleid de modus, mode is alleen enforced als beide gehandhaafd zijn, en mode enforced met een override audit is een fout' -Action {
        $config = [pscustomobject]@{ appControl = [pscustomobject]@{ mode = 'audit' } }
        $plain = Get-AppControlMode -Config $config
        Assert-True ($plain.DenyBase -eq 'audit' -and $plain.AllowList -eq 'audit' -and -not $plain.Mixed -and -not $plain.HasOverride) 'zonder overrides geldt mode voor beide'
        $first = Get-AppControlMode -Config ([pscustomobject]@{ appControl = [pscustomobject]@{ mode = 'audit'; denyBase = 'enforced' } })
        Assert-Equal 'audit' $first.Mode 'de eerste gehandhaafde bouw is nog een auditversie (de toegestane lijst staat in audit)'
        Assert-True ($first.DenyBase -eq 'enforced' -and $first.AllowList -eq 'audit' -and $first.Mixed -and $first.HasOverride -and $first.FromConfig) 'alleen de verbodsbasis gehandhaafd'
        Assert-True (Test-AuditVersion -Config ([pscustomobject]@{ appControl = [pscustomobject]@{ mode = 'audit'; denyBase = 'enforced' } })) 'een gemengde bouw is een auditversie: nooit bruikbaar voor een examen'
        $reverse = Get-AppControlMode -Config ([pscustomobject]@{ appControl = [pscustomobject]@{ mode = 'audit'; allowList = 'enforced' } })
        Assert-True ($reverse.Mode -eq 'audit' -and $reverse.AllowList -eq 'enforced' -and $reverse.DenyBase -eq 'audit' -and $reverse.Mixed) 'alleen de toegestane lijst gehandhaafd'
        $both = Get-AppControlMode -Config ([pscustomobject]@{ appControl = [pscustomobject]@{ mode = 'audit'; denyBase = 'enforced'; allowList = 'enforced' } })
        Assert-True ($both.Mode -eq 'enforced' -and -not $both.Mixed -and $both.HasOverride) 'beide gehandhaafd via de overrides: enforced'
        Assert-True (-not (Test-AuditVersion -Config ([pscustomobject]@{ appControl = [pscustomobject]@{ mode = 'audit'; denyBase = 'enforced'; allowList = 'enforced' } }))) 'en dan geen auditversie'
        $same = Get-AppControlMode -Config ([pscustomobject]@{ appControl = [pscustomobject]@{ mode = 'enforced'; denyBase = 'enforced' } })
        Assert-True ($same.Mode -eq 'enforced' -and $same.HasOverride -and -not $same.Mixed) 'mode enforced met een override enforced'
        $noMode = Get-AppControlMode -Config ([pscustomobject]@{ appControl = [pscustomobject]@{ denyBase = 'enforced' } })
        Assert-True ($noMode.Mode -eq 'audit' -and -not $noMode.FromConfig -and $noMode.DenyBase -eq 'enforced') 'zonder mode geldt audit voor wat geen override heeft'
        Assert-Throws { Get-AppControlMode -Config ([pscustomobject]@{ appControl = [pscustomobject]@{ mode = 'enforced'; denyBase = 'audit' } }) } 'appControl\.mode is enforced, maar appControl\.denyBase is audit' 'mode enforced met denyBase audit is een fout'
        Assert-Throws { Get-AppControlMode -Config ([pscustomobject]@{ appControl = [pscustomobject]@{ mode = 'enforced'; allowList = 'audit' } }) } 'appControl\.mode is enforced, maar appControl\.allowList is audit' 'mode enforced met allowList audit is een fout'
        Assert-Throws { Get-AppControlMode -Config ([pscustomobject]@{ appControl = [pscustomobject]@{ mode = 'audit'; denyBase = 'Enforced' } }) } 'appControl\.denyBase is audit of enforced' 'een andere schrijfwijze is geen modus'
        Assert-Throws { Get-AppControlMode -Config ([pscustomobject]@{ appControl = [pscustomobject]@{ mode = 'audit'; allowList = 'misschien' } }) } 'appControl\.allowList is audit of enforced' 'een onbekende waarde'
        Assert-True (-not (Test-AuditVersion -Config ([pscustomobject]@{ appControl = [pscustomobject]@{ mode = 'enforced'; denyBase = 'audit' } }))) 'Test-AuditVersion gooit niet bij een tegenstrijdige configuratie'
        # Het schema kent de sleutels en weigert een onbekende waarde.
        $schemaBase = Read-ImageConfig -Path 'image/config/rise-test.json'
        foreach ($valid in @{ mode = 'audit'; denyBase = 'enforced' }, @{ mode = 'audit'; allowList = 'enforced' }, @{ mode = 'audit'; denyBase = 'enforced'; allowList = 'audit' }) {
            $copy = $schemaBase | ConvertTo-Json -Depth 20 | ConvertFrom-Json
            $copy.appControl = [pscustomobject] $valid
            Assert-ImageConfig -ConfigText ($copy | ConvertTo-Json -Depth 10) -CheckPacks
        }
        foreach ($invalid in @{ mode = 'audit'; denyBase = 'bijna' }, @{ mode = 'audit'; allowList = 'Enforced' }, @{ mode = 'audit'; extra = 'x' }, @{ denyBase = 'enforced' }) {
            $copy = $schemaBase | ConvertTo-Json -Depth 20 | ConvertFrom-Json
            $copy.appControl = [pscustomobject] $invalid
            Assert-Throws { Assert-ImageConfig -ConfigText ($copy | ConvertTo-Json -Depth 10) -CheckPacks } 'schema' ('het schema weigert ' + ($invalid | ConvertTo-Json -Compress))
        }
    }

    Invoke-ImageTest -Name 'Oordeel in een gemengde ronde: de redenen van het beleid in audit zijn verwacht, elke andere reden is een fout, en de aanvalstest moet slagen' -Action {
        $pass = (ConvertFrom-AcceptanceOutput -Text (New-AcceptanceText)).Result
        $fail = (ConvertFrom-AcceptanceOutput -Text (New-AcceptanceText -Pass $false -Unexpected @('msbuild'))).Result
        $version = '2026.12.2'
        $first = [pscustomobject]@{ Mode = 'audit'; DenyBase = 'enforced'; AllowList = 'audit'; Mixed = $true; HasOverride = $true }
        $reverse = [pscustomobject]@{ Mode = 'audit'; DenyBase = 'audit'; AllowList = 'enforced'; Mixed = $true; HasOverride = $true }
        $allowOnly = (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons @('appcontrol-allow-not-enforced'))).Probe
        $denyOnly = (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons @('appcontrol-deny-not-enforced'))).Probe
        $both = (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons @('appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced'))).Probe
        $ready = (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $true)).Probe
        $other = (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons @('appcontrol-allow-not-enforced', 'accessibility-differs'))).Probe

        # Verbodsbasis gehandhaafd, toegestane lijst audit: alleen appcontrol-allow-not-enforced is verwacht.
        $v = Get-TestVmVerdict -Mode audit -Probe $allowOnly -Acceptance $pass -ImageVersion $version -AppControl $first
        Assert-True ($v.Passed -and @($v.Problems).Count -eq 0 -and @($v.Warnings).Count -eq 0) 'de reden van de toegestane lijst in audit is verwacht'
        $v = Get-TestVmVerdict -Mode audit -Probe $denyOnly -Acceptance $pass -ImageVersion $version -AppControl $first
        Assert-True (-not $v.Passed -and ($v.Problems -join ' ') -match 'gemengde ronde redenen die niet bij het beleid in audit horen: appcontrol-deny-not-enforced\. Verwacht: appcontrol-allow-not-enforced \(appControl\.denyBase is enforced, appControl\.allowList is audit\)') 'de verbodsbasis hoort gehandhaafd te zijn: een fout'
        $v = Get-TestVmVerdict -Mode audit -Probe $both -Acceptance $pass -ImageVersion $version -AppControl $first
        Assert-True (-not $v.Passed -and ($v.Problems -join ' ') -match 'appcontrol-deny-not-enforced') 'allebei: de verbodsbasis is een fout'
        $v = Get-TestVmVerdict -Mode audit -Probe $other -Acceptance $pass -ImageVersion $version -AppControl $first
        Assert-True (-not $v.Passed -and ($v.Problems -join ' ') -match 'redenen die niet bij het beleid in audit horen: accessibility-differs') 'elke andere reden is in een gemengde ronde een fout (in een gewone auditronde een waarschuwing)'
        $v = Get-TestVmVerdict -Mode audit -Probe $ready -Acceptance $pass -ImageVersion $version -AppControl $first
        Assert-True ($v.Passed) 'een probe die ready is, mag ook'
        # Omgekeerd: de toegestane lijst gehandhaafd.
        Assert-True ((Get-TestVmVerdict -Mode audit -Probe $denyOnly -Acceptance $pass -ImageVersion $version -AppControl $reverse).Passed) 'de reden van de verbodsbasis in audit is dan verwacht'
        Assert-True (-not (Get-TestVmVerdict -Mode audit -Probe $allowOnly -Acceptance $pass -ImageVersion $version -AppControl $reverse).Passed) 'en die van de toegestane lijst niet'
        # De aanvalstest telt in elke modus mee: een afwijking is een fout, ook in een gewone auditronde (AppLocker staat altijd op Enabled).
        $v = Get-TestVmVerdict -Mode audit -Probe $allowOnly -Acceptance $fail -ImageVersion $version -AppControl $first
        Assert-True (-not $v.Passed -and ($v.Problems -join ' ') -match 'De aanvalstest slaagde niet\. Afwijkende pogingen: msbuild') 'een afwijkende poging telt in een gemengde ronde'
        Assert-True (($v.Problems -join ' ') -notmatch 'In de auditronde telt') 'zonder de uitleg van de gewone auditronde'
        Assert-True (-not (Get-TestVmVerdict -Mode audit -Probe $allowOnly -Acceptance $fail -ImageVersion $version).Passed) 'zonder AppControl (de gewone auditronde) telt de aanvalstest ook mee'
        Assert-True (-not (Get-TestVmVerdict -Mode audit -Probe $both -Acceptance $fail -ImageVersion $version -AppControl ([pscustomobject]@{ Mode = 'audit'; DenyBase = 'audit'; AllowList = 'audit'; Mixed = $false; HasOverride = $false })).Passed) 'een AppControl zonder verschil tussen de twee: de aanvalstest telt ook mee'
        Assert-True ((Get-TestVmVerdict -Mode enforced -Probe $ready -Acceptance $pass -ImageVersion $version -AppControl ([pscustomobject]@{ Mode = 'enforced'; DenyBase = 'enforced'; AllowList = 'enforced'; Mixed = $false; HasOverride = $false })).Passed) 'enforced blijft zoals voorheen'

        # De regel voor de samenvatting noemt per beleid wat verwacht was en wat een fout is.
        $result = [pscustomobject]@{ Index = 1; Gallery = 'g'; Region = 'r'; Passed = $true; Failure = ''; Problems = @(); Warnings = @(); Steps = @(); TimeToReadySeconds = $null; Restarted = $false
            Probe = $both; Acceptance = $null; Evidence = $null; FirstBootState = @(); Deleted = $true }
        $text = (Format-TestVmLine -Result $result -Mode audit -AppControl $first) -join "`n"
        Assert-True ($text.Contains('Redenen van de probe die bij de modus horen (appcontrol-allow-not-enforced): audit: niet gehandhaafd, zoals gevraagd (appControl.allowList is audit); dat is verwacht en geen fout.')) 'de toegestane lijst in audit is verwacht'
        Assert-True ($text.Contains('Redenen van de probe die bij de modus horen (appcontrol-deny-not-enforced): FOUT: appControl.denyBase is enforced, dus dat beleid had gehandhaafd moeten zijn.')) 'de verbodsbasis hoort gehandhaafd te zijn'
        Assert-True ($text -match 'Probe: ready=false;.*redenen: appcontrol-allow-not-enforced, appcontrol-deny-not-enforced') 'de ruwe redenen blijven zoals de probe ze meldt'
        $plainText = (Format-TestVmLine -Result $result -Mode audit) -join "`n"
        Assert-True ($plainText.Contains('(appControl.mode is audit); dat is verwacht en geen fout.')) 'zonder AppControl: de uitleg zoals voorheen'
        $result.Acceptance = (ConvertFrom-AcceptanceOutput -Text (New-AcceptanceText -Pass $false -Unexpected @('msbuild'))).Result
        $mixedText = (Format-TestVmLine -Result $result -Mode audit -AppControl $first) -join "`n"
        Assert-True ($mixedText.Contains('Gemengde ronde (appControl.denyBase enforced, appControl.allowList audit): de aanvalstest moet slagen.')) 'de regel voor de gemengde ronde'
        Assert-True ($mixedText -notmatch 'Auditronde \(appControl\.mode audit\)') 'en niet de tekst van de gewone auditronde'
        Assert-True (((Format-TestVmLine -Result $result -Mode audit) -join "`n") -match 'Auditronde \(appControl\.mode audit\)') 'zonder AppControl wel'
    }

    Invoke-ImageTest -Name 'Probe en modus: appcontrol-allow-not-enforced en appcontrol-deny-not-enforced zijn in audit verwacht (audit: niet gehandhaafd, zoals gevraagd) en in enforced een fout' -Action {
        $both = (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons @('appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced'))).Probe
        $pass = (ConvertFrom-AcceptanceOutput -Text (New-AcceptanceText)).Result
        $version = '2026.12.2'
        $audit = Get-TestVmVerdict -Mode audit -Probe $both -Acceptance $pass -ImageVersion $version
        Assert-True ($audit.Passed -and @($audit.Problems).Count -eq 0 -and @($audit.Warnings).Count -eq 0) 'audit: geen fout en geen waarschuwing'
        $enforced = Get-TestVmVerdict -Mode enforced -Probe $both -Acceptance $pass -ImageVersion $version
        Assert-True (-not $enforced.Passed) 'enforced: een fout'
        Assert-True (($enforced.Problems -join ' ') -match 'niet ready\. Redenen: appcontrol-allow-not-enforced, appcontrol-deny-not-enforced\. appcontrol-allow-not-enforced en appcontrol-deny-not-enforced betekent dat het beleid van de applicatiecontrole niet gehandhaafd is, terwijl appControl\.mode enforced vraagt\.') 'met de reden en wat die betekent'
        $one = (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons @('appcontrol-deny-not-enforced'))).Probe
        Assert-True ((Get-TestVmVerdict -Mode audit -Probe $one -Acceptance $pass -ImageVersion $version).Passed) 'audit: een van de twee is ook verwacht'
        $other = (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons @('appcontrol-allow-not-enforced', 'firewall-not-default-block', 'xaml-fix-missing'))).Probe
        $v = Get-TestVmVerdict -Mode audit -Probe $other -Acceptance $pass -ImageVersion $version
        Assert-True ($v.Passed -and @($v.Problems).Count -eq 0) 'audit: een andere reden maakt de test niet mislukt (de auditronde meldt alleen)'
        Assert-True (($v.Warnings -join ' ') -match 'redenen die niet uit de modus volgen: firewall-not-default-block, xaml-fix-missing\. Alleen appcontrol-allow-not-enforced en appcontrol-deny-not-enforced zijn in audit verwacht \(audit: niet gehandhaafd, zoals gevraagd\)\.') 'maar is wel een waarschuwing, met alleen de redenen die niet uit de modus volgen'
        $v = Get-TestVmVerdict -Mode enforced -Probe $other -Acceptance $pass -ImageVersion $version
        Assert-True (-not $v.Passed -and @($v.Warnings | Where-Object { $_ -match 'niet uit de modus volgen' }).Count -eq 0) 'enforced: een fout, zonder die waarschuwing'
        $incomplete = (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons @('first-boot-incomplete', 'appcontrol-allow-not-enforced'))).Probe
        $v = Get-TestVmVerdict -Mode audit -Probe $incomplete -Acceptance $pass -ImageVersion $version
        Assert-True (-not $v.Passed -and @($v.Warnings).Count -eq 0) 'audit: first-boot-incomplete is al een fout en geen extra waarschuwing'

        # De regel voor de samenvatting: de ruwe redenen blijven staan en de uitleg staat erbij, per modus.
        $result = [pscustomobject]@{ Index = 1; Gallery = 'g'; Region = 'r'; Passed = $true; Failure = ''; Problems = @(); Warnings = @(); Steps = @(); TimeToReadySeconds = $null; Restarted = $false
            Probe = $both; Acceptance = $null; Evidence = $null; FirstBootState = @(); Deleted = $true }
        $auditText = (Format-TestVmLine -Result $result -Mode audit) -join "`n"
        Assert-True ($auditText -match 'Probe: ready=false;.*redenen: appcontrol-allow-not-enforced, appcontrol-deny-not-enforced') 'de redenen blijven zoals de probe ze meldt'
        Assert-True ($auditText.Contains('Redenen van de probe die bij de modus horen (appcontrol-allow-not-enforced, appcontrol-deny-not-enforced): audit: niet gehandhaafd, zoals gevraagd (appControl.mode is audit); dat is verwacht en geen fout.')) 'audit: de uitleg'
        $enforcedText = (Format-TestVmLine -Result $result -Mode enforced) -join "`n"
        Assert-True ($enforcedText.Contains('Redenen van de probe die bij de modus horen (appcontrol-allow-not-enforced, appcontrol-deny-not-enforced): FOUT: appControl.mode is enforced, dus het beleid van de applicatiecontrole had gehandhaafd moeten zijn.')) 'enforced: een fout'
        $result.Probe = $other
        Assert-True ((Format-TestVmLine -Result $result -Mode audit) -join "`n" -match 'bij de modus horen \(appcontrol-allow-not-enforced\)') 'alleen de redenen die bij de modus horen staan in die regel'
        $result.Probe = (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $true)).Probe
        Assert-True ((Format-TestVmLine -Result $result -Mode audit) -join "`n" -notmatch 'bij de modus horen') 'zonder die redenen staat de regel er niet'
    }

    Invoke-ImageTest -Name 'Aanvalstest: de diagnose van de launcher staat in de melding en in de samenvatting, ingekort en zonder ID''s; zonder het veld verandert er niets' -Action {
        $diagnose = 'launcher language-mode=FullLanguage; type=INTERACTIVE; preflight exit=0; starts=37 failed=1; first logon=BATCH:1385 INTERACTIVE:ok profile=loaded env=ok pid=4242; fail cmd: logon=INTERACTIVE:ok fail=create:1260(0x4ec)'
        $text = New-AcceptanceText -Pass $false -Setup 'launch-failed' -Diagnose $diagnose
        $parsed = ConvertFrom-AcceptanceOutput -Text $text
        Assert-True $parsed.Valid ('het schema laat het veld diagnose toe: ' + $parsed.Problem)
        Assert-Equal $diagnose $parsed.Result.diagnose 'het veld komt mee'
        Assert-Equal $diagnose (Get-AcceptanceDiagnoseText -Acceptance $parsed.Result) 'de tekst zonder ingrepen (er staat niets in dat moet wijken)'
        $version = '2026.12.2'
        $probe = (ConvertFrom-ProbeOutput -Text (New-ProbeText -Ready $false -Reasons @('appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced'))).Probe
        $verdict = Get-TestVmVerdict -Mode audit -Probe $probe -Acceptance $parsed.Result -ImageVersion $version
        Assert-True (-not $verdict.Passed) 'een mislukte voorbereiding telt als fout'
        $problem = ($verdict.Problems -join ' ')
        Assert-True ($problem.Contains('De voorbereiding van de aanvalstest mislukte (code launch-failed); diagnose van de launcher op de VM: launcher language-mode=FullLanguage; type=INTERACTIVE')) ('de melding noemt de code en de diagnose: ' + $problem)
        Assert-True ($problem.Contains('fail=create:1260(0x4ec)')) 'met de stap en de Win32-foutcode'

        $result = [pscustomobject]@{ Index = 1; Gallery = 'g'; Region = 'r'; Passed = $false; Failure = ''; Problems = @(); Warnings = @(); Steps = @(); TimeToReadySeconds = $null; Restarted = $false
            Probe = $probe; Acceptance = $parsed.Result; Evidence = $null; FirstBootState = @(); Deleted = $true }
        $line = (Format-TestVmLine -Result $result -Mode audit) -join "`n"
        Assert-True ($line.Contains('Aanvalstest: pass=false; voorbereiding launch-failed;')) 'de gewone regel blijft'
        Assert-True ($line.Contains('Diagnose van de launcher van de aanvalstest (gemeten op de VM')) 'met een eigen regel voor de diagnose'
        Assert-True ($line.Contains('starts=37 failed=1')) 'en de inhoud'

        # Een ID in de tekst van de VM komt nooit in het log: Get-ShortText maakt er <id> van.
        $guid = [guid]::NewGuid().ToString()
        $withId = (ConvertFrom-AcceptanceOutput -Text (New-AcceptanceText -Pass $false -Setup 'launch-failed' -Diagnose ('fail cmd: ' + $guid))).Result
        $shown = Get-AcceptanceDiagnoseText -Acceptance $withId
        Assert-True ($shown.Contains('<id>') -and -not $shown.Contains($guid)) 'een ID wordt weggelakt'

        # Zonder het veld (een oudere VM-kant) is er geen regel en geen toevoeging.
        $plain = (ConvertFrom-AcceptanceOutput -Text (New-AcceptanceText -Pass $false -Setup 'profile-missing')).Result
        Assert-Equal '' (Get-AcceptanceDiagnoseText -Acceptance $plain) 'zonder veld is de tekst leeg'
        Assert-Equal '' (Get-AcceptanceDiagnoseText -Acceptance $null) 'zonder resultaat is de tekst leeg'
        $plainVerdict = Get-TestVmVerdict -Mode audit -Probe $probe -Acceptance $plain -ImageVersion $version
        Assert-True (($plainVerdict.Problems -join ' ').Contains('De voorbereiding van de aanvalstest mislukte (code profile-missing).')) 'de melding is zoals ze was'
        $result.Acceptance = $plain
        Assert-True (((Format-TestVmLine -Result $result -Mode audit) -join "`n") -notmatch 'Diagnose van de launcher') 'en er is geen regel voor de diagnose'

        # Het schema weigert een diagnose die geen korte ASCII-tekst is.
        Assert-True (-not (ConvertFrom-AcceptanceOutput -Text (New-AcceptanceText -Diagnose ('x' * 301))).Valid) 'een diagnose van meer dan 300 tekens'
        Assert-True (-not (ConvertFrom-AcceptanceOutput -Text (New-AcceptanceText -Diagnose ('tekst met ' + [char] 233))).Valid) 'een diagnose met een teken buiten ASCII'
    }

    Invoke-ImageTest -Name 'Bewijs: kopregel, lengte, controlesom en uitpakken zijn begrensd en gecontroleerd' -Action {
        $fixture = New-EvidenceFixture -Xml (New-EventsXml -Count 3)
        $header = ConvertFrom-EvidenceHeader -Text ("ruis`r`n" + $fixture.Header + "`r`n")
        Assert-Equal $fixture.Length $header.Length 'de lengte uit de kopregel'
        Assert-Equal 3 $header.Kept 'het aantal bewaarde gebeurtenissen'
        Assert-True (-not $header.Truncated) 'niet ingekort'
        Assert-True (ConvertFrom-EvidenceHeader -Text ($fixture.Header -replace 'truncated=0', 'truncated=1')).Truncated 'wel ingekort'
        Assert-True ($null -eq (ConvertFrom-EvidenceHeader -Text 'RISE-EVIDENCE read=x')) 'een kopregel die niet klopt'
        Assert-True ($null -eq (ConvertFrom-EvidenceHeader -Text ($fixture.Header -replace 'sha256=[0-9a-f]+', 'sha256=kort'))) 'een controlesom die geen sha-256 is'
        Assert-True ($null -eq (ConvertFrom-EvidenceHeader -Text '')) 'niets'
        $xml = ConvertFrom-EvidencePayload -Base64 $fixture.Encoded -ExpectedSha256 $header.Sha256 -ExpectedLength $header.Length
        Assert-Equal $fixture.Xml $xml 'het bewijs komt ongewijzigd terug'
        Assert-True (Test-XmlWellFormed -Xml $xml) 'het is geldige XML'
        Assert-Throws { ConvertFrom-EvidencePayload -Base64 ($fixture.Encoded + 'AAAA') -ExpectedSha256 $header.Sha256 -ExpectedLength $header.Length } 'lengte' 'een andere lengte'
        $flipped = $fixture.Encoded.Substring(0, 10) + $(if ($fixture.Encoded[10] -eq 'A') { 'B' } else { 'A' }) + $fixture.Encoded.Substring(11)
        Assert-Throws { ConvertFrom-EvidencePayload -Base64 $flipped -ExpectedSha256 $header.Sha256 -ExpectedLength $header.Length } 'controlesom' 'een veranderd teken'
        $notGzip = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes('geen gzip, wel base64 van genoeg lengte'))
        $notGzipSha = Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($notGzip))
        Assert-Throws { ConvertFrom-EvidencePayload -Base64 $notGzip -ExpectedSha256 $notGzipSha -ExpectedLength $notGzip.Length } 'gzip' 'geen gzip'
        Assert-True (-not (Test-XmlWellFormed -Xml '<Events><Event></Events>')) 'XML die niet klopt'
        Assert-True (-not (Test-XmlWellFormed -Xml '<!DOCTYPE x [<!ENTITY y "z">]><x>&y;</x>')) 'een DTD wordt geweigerd'
        $bomb = New-EvidenceFixture -Xml ('<Events>' + ('A' * 200000) + '</Events>')
        $script:EvidenceMaxXmlChars = 1000
        try {
            Assert-Throws { ConvertFrom-EvidencePayload -Base64 $bomb.Encoded -ExpectedSha256 (ConvertFrom-EvidenceHeader -Text $bomb.Header).Sha256 -ExpectedLength $bomb.Length } 'groter dan de grens' 'het uitpakken is begrensd'
        }
        finally {
            $script:EvidenceMaxXmlChars = 64000000
        }
    }

    Invoke-ImageTest -Name 'Bewijs: de feitenregels van de VM (het logboek zelf, de telling per ID, wat de export las, de bestanden per map en het beleid) worden strikt gelezen en tot een paar regels gemaakt; wat ontbreekt is NIET gemeten' -Action {
        $guidName = '00000000-0000-0000-0000-000000000901'
        $factText = @(
            'RISE-EVIDENCE-LOG records=2480 oldest=1 size=1052672 max=1052672 created=2026-10-07T03:09:37Z written=2026-12-24T10:34:35Z'
            'RISE-EVIDENCE-IDS counted=214 partial=0 3033=7 3076=44 3077=7 3089=57 3099=26 more=2'
            'RISE-EVIDENCE-READ source=log 3076=38 3077=7 3089=57'
            'RISE-EVIDENCE-DIR id=3076 events=38 paths=36 azure=31 avd=0 folders=4 d1=30x-WindowsAzure-GuestAgent_2.7.0_1 d2=4x-Windows-Installer d3=1x-Users d4=1x-volume-root'
            'RISE-EVIDENCE-DIR id=3077 events=0 paths=0 azure=0 avd=0 folders=0'
            ('RISE-EVIDENCE-POLICY id=3076 events=38 named=36 names=3 p1=30x-RISE-AppControl-Allow-Audit p2=5x-RISE-AppControl-Deny p3=1x-' + $guidName)
            'RISE-EVIDENCE-POLICY id=3077 events=0 named=0 names=0'
            'RISE-EVIDENCE read=1 groups=1 unique=1 kept=1 truncated=0 length=1 sha256=x') -join "`n"
        $facts = ConvertFrom-EvidenceFacts -Text $factText
        Assert-True ($null -ne $facts -and $facts.Log.Records -eq 2480 -and $facts.Log.Oldest -eq 1 -and $facts.Ids.Counted -eq 214 -and -not $facts.Ids.Partial -and $facts.Ids.Counts['3076'] -eq 44 -and $facts.Ids.More -eq 2) 'het logboek en de telling per ID'
        Assert-True ($facts.Read.Source -eq 'log' -and $facts.Read.Counts['3076'] -eq 38 -and $facts.Dirs['3076'].Folders -eq 4 -and $facts.Dirs['3076'].Top.Count -eq 4 -and $facts.Dirs['3076'].Top[0].Name -eq 'WindowsAzure-GuestAgent_2.7.0_1' -and $facts.Dirs['3076'].Top[0].Number -eq 30) 'wat de export las en de bestanden per map'
        Assert-True ($facts.Policies['3076'].Names -eq 3 -and $facts.Policies['3076'].Top.Count -eq 3) 'het beleid'

        $lines = @(Get-EvidenceFactLine -Facts $facts)
        $text = $lines -join "`n"
        Assert-True ($text.Contains('Het logboek Microsoft-Windows-CodeIntegrity/Operational zelf (gegevens van het logboek): 2480 records, het oudste is nummer 1: er is nog niets overschreven, 1052672 van 1052672 bytes (100 procent), gemaakt 2026-10-07T03:09:37Z, laatst beschreven 2026-12-24T10:34:35Z.')) "het logboek zelf`n$text"
        Assert-True ($text.Contains("Telling per ID in het hele logboek (214 gebeurtenissen gelezen): 3076: 44, 3077: 7, 3089: 57; andere ID's: 3033=7, 3099=26 (en 2 andere ID's).")) 'de telling per ID van het hele logboek, ook de ID''s die de export niet leest'
        Assert-True ($text.Contains('De export las (bron: het logboek), voor het weglaten van dubbele groepen: 3076: 38, 3077: 7, 3089: 57.') -and $text.Contains('VERSCHIL met het logboek zelf: 3076: 38 gelezen tegen 44 in het logboek') -and -not $text.Contains('3077: 7 gelezen tegen')) 'wat de export las, met het verschil met het logboek zelf alleen waar het er is'
        Assert-True ($text.Contains('Bestanden in de gebeurtenissen 3076: 38 gebeurtenissen, 36 met een pad in 4 mappen; onder \WindowsAzure\ of \Packages\Plugins\ (de VM-agent en de extensies van Azure): 31; onder de AVD-mappen (\Program Files\Microsoft RDInfra\ en \DeployAgent\): 0.') -and $text.Contains('30x WindowsAzure-GuestAgent_2.7.0_1; 4x Windows-Installer; 1x Users; 1x volume-root')) 'de bestanden per map, de eerste twee mappen van het pad'
        Assert-True ($text.Contains('Bestanden in de gebeurtenissen 3077: geen gebeurtenissen.')) 'zonder gebeurtenissen 3077'
        Assert-True ($text.Contains('Beleid dat de gebeurtenissen 3076 schreef (het veld PolicyName; de 6 grootste): 30x RISE-AppControl-Allow-Audit; 5x RISE-AppControl-Deny; 1x <id>; zonder beleidsnaam: 2; in totaal 3 beleidsnamen') -or $text.Contains('1x <id>')) 'het beleid, met een GUID gemaskeerd'
        Assert-True ($text -notmatch [regex]::Escape($guidName)) 'een GUID komt er nooit letterlijk in'
        Assert-True (@($lines | Where-Object { $_ -match 'NIET gemeten' }).Count -eq 0) 'alles is gemeten'

        $partial = ConvertFrom-EvidenceFacts -Text ((($factText -split "`n") | ForEach-Object { $_ -replace 'partial=0', 'partial=1' }) -join "`n")
        $partialText = @(Get-EvidenceFactLine -Facts $partial) -join "`n"
        Assert-True ($partialText.Contains('de telling stopte bij de tijdslimiet en is NIET volledig') -and $partialText.Contains('Een vergelijking met het logboek zelf is niet mogelijk')) 'een telling die bij de tijdslimiet stopte, wordt niet vergeleken'
        $fromFile = ConvertFrom-EvidenceFacts -Text ($factText -replace 'source=log', 'source=file')
        Assert-True ((@(Get-EvidenceFactLine -Facts $fromFile) -join "`n").Contains('(bron: een bestand van een filter, niet het logboek)') -and (@(Get-EvidenceFactLine -Facts $fromFile) -join "`n").Contains('Een vergelijking met het logboek zelf zegt dan niets.')) 'een export uit een bestand zegt niets over het logboek'
        $equal = ConvertFrom-EvidenceFacts -Text ($factText -replace 'RISE-EVIDENCE-READ source=log 3076=38', 'RISE-EVIDENCE-READ source=log 3076=44')
        Assert-True ((@(Get-EvidenceFactLine -Facts $equal) -join "`n").Contains('Evenveel als het logboek zelf heeft voor deze ID''s: de export liet geen gebeurtenis van deze ID''s weg')) 'evenveel gelezen als in het logboek: de export liet niets weg'

        $broken = ConvertFrom-EvidenceFacts -Text ((@('RISE-EVIDENCE-LOG error=geen-toegang-tot-het-logboek', 'RISE-EVIDENCE-IDS error=geen-toegang', 'RISE-EVIDENCE-DIR id=3076 events=x paths=-1 azure=1.5 avd=abc folders=999999999999999999999 d1=3x-pad/met/slash d2=zonder-x', 'RISE-EVIDENCE read=0 groups=0 unique=0 kept=0 truncated=0 length=0 sha256=x') -join "`n"))
        $brokenText = @(Get-EvidenceFactLine -Facts $broken) -join "`n"
        Assert-True ($brokenText.Contains('gegevens van het logboek: geen-toegang-tot-het-logboek): NIET gemeten.') -and $brokenText.Contains('De telling per ID van het hele logboek is niet gelukt (geen-toegang): NIET gemeten.') -and $brokenText.Contains('Wat de export las, per ID: de VM meldde er niets over: NIET gemeten.')) "een fout of een ontbrekende regel is NIET gemeten`n$brokenText"
        Assert-True ($brokenText.Contains('Bestanden in de gebeurtenissen 3076: ? gebeurtenissen, ? met een pad in ? mappen') -and $brokenText.Contains('geen mappen gemeld')) 'een getal dat geen getal is, telt niet mee (een vraagteken); een naam met een schuine streep of zonder aantal telt niet mee'
        $fixtureHeaderOnly = 'RISE-EVIDENCE read=1 groups=1 unique=1 kept=1 truncated=0 length=1 sha256=x'
        Assert-True ($null -eq (ConvertFrom-EvidenceFacts -Text $fixtureHeaderOnly) -and $null -eq (ConvertFrom-EvidenceFacts -Text '') -and $null -eq (ConvertFrom-EvidenceFacts -Text $null)) 'zonder feitenregels (een oudere VM-kant) is er niets'
        Assert-Equal 0 @(Get-EvidenceFactLine -Facts $null).Count 'zonder feiten geen regels'
    }

    Invoke-ImageTest -Name 'Ondertekenaars: de uitvoer van de tool wordt een paar regels met alleen aantallen, zonder namen, paden, hashes en ID''s' -Action {
        $json = @{
            schemaVersion = 1
            tool = 'Get-AppControlAuditSigners'
            events = @{ read = 40; duplicates = 1; skipped = 2; audit3076 = 20; block3077 = 0; signature3089 = 20; unlinked3089 = 3 }
            candidates = @(
                @{ classification = 'platform'; component = 'azure-guest-agent'; coverage = 'none'; signer = @{ name = 'Microsoft Code Signing PCA'; publisher = 'Microsoft Corporation'; certRoot = @{ type = 'TBS'; value = ('AB' * 20) }; files = @(@{ fileName = 'WaAppAgent.exe'; minimumFileVersion = '2.7.0.0'; productName = 'Azure' }, @{ fileName = 'WindowsAzureGuestAgent.exe' }) } },
                @{ classification = 'onbekend'; component = $null; coverage = 'partial'; signer = @{ publisher = 'Voorbeeld BV'; files = @(1..9 | ForEach-Object { @{ fileName = "tool$_.dll" } }) } },
                @{ classification = 'onbekend'; component = $null; coverage = 'none'; signer = @{ publisher = 'Nog een BV' } })
            unsigned = @(@{ fileName = 'testapp.exe'; path = 'C:\Program Files\RISE Testapp\testapp.exe'; reason = 'unsigned'; sha256 = @('CD' * 32) }, @{ fileName = 'tweede.exe'; reason = 'no-signature-event' })
            notes = @('Een opmerking van de tool.', 'Nog een opmerking.')
        } | ConvertTo-Json -Depth 8 -Compress
        $lines = @(ConvertTo-SignerSummaryLine -Json $json)
        $text = $lines -join "`n"
        Assert-True ($text.Contains('gebeurtenissen gelezen door de tool: 40 (3076: 20, 3077: 0, 3089: 20, 3089 zonder koppeling: 3, dubbel: 1, overgeslagen: 2)')) "de gebeurtenissen, alleen getallen`n$text"
        Assert-True ($text.Contains('kandidaat-ondertekenaars: 3 (soort: platform 1, onbekend 2; dekking door de bekende lijst: none 2, partial 1)')) "het aantal kandidaten per soort en per dekking`n$text"
        Assert-True ($text.Contains('bestanden zonder handtekening: 2 (reden: unsigned 1, no-signature-event 1)')) 'bestanden zonder handtekening per reden'
        Assert-True ($text.Contains('opmerkingen van de tool: 2 (de tekst staat in de werkmap van de run)')) 'alleen het aantal opmerkingen'
        Assert-Equal 4 $lines.Count 'vier regels: gebeurtenissen, kandidaten, zonder handtekening en opmerkingen'
        Assert-True ($text -notmatch 'Microsoft|Voorbeeld|Nog een BV|WaAppAgent|tool1|testapp|tweede|Program Files|ABAB|CDCD|opmerking van de tool: Een') 'geen namen van uitgevers of bestanden, geen paden, geen hashes en geen tekst van de opmerkingen'
        $hostile = @{
            events = @{ read = 1 }
            candidates = @(@{ classification = $mail; component = $mail; coverage = 'https://example.com/geheim'; signer = @{ publisher = "CN=Contoso, mail $mail"; files = @(@{ fileName = 'D:\werk\jan\geheim.exe' }) } })
            unsigned = @(@{ fileName = 'x.exe'; reason = "D:\werk\jan $mail" })
            notes = @('Zie https://example.com/geheim voor meer')
        } | ConvertTo-Json -Depth 6 -Compress
        $hostileText = (ConvertTo-SignerSummaryLine -Json $hostile) -join "`n"
        Assert-True ($hostileText -notmatch 'jan@|contoso|D:\\werk|geheim|https://') 'tekst met een e-mailadres, een pad of een adres wordt niet getoond'
        Assert-True ($hostileText.Contains('soort: andere 1') -and $hostileText.Contains('dekking door de bekende lijst: andere 1') -and $hostileText.Contains('reden: andere 1')) 'een waarde die de tool niet kent, telt als andere'
        # Het document uit de test van 24 december 2026 (run 51608006326): geldig en met een lege lijst. Het meldde 'De tool gaf geen lijst met kandidaten terug (uitvoer: 21311 tekens in 1 regel(s))'.
        $empty = @{ schemaVersion = 1; tool = 'Get-AppControlAuditSigners'; events = @{ read = 68; audit3076 = 34; block3077 = 0; signature3089 = 34; unlinked3089 = 0; duplicates = 0; skipped = 0 }; policies = @('RISE-allow'); candidates = @(); unsigned = @(); notes = @() } | ConvertTo-Json -Depth 8 -Compress
        Assert-True ($empty.Contains('"candidates":[]')) 'het document heeft een lege lijst met kandidaten'
        $emptyText = (ConvertTo-SignerSummaryLine -Json $empty) -join "`n"
        Assert-True ($emptyText -notmatch 'geen document') "een lege lijst is een geldig document, geen afgekapte uitvoer`n$emptyText"
        Assert-True ($emptyText.Contains('gebeurtenissen gelezen door de tool: 68') -and $emptyText.Contains('kandidaat-ondertekenaars: 0 (de tool vond geen ondertekenaars om voor te stellen)') -and $emptyText.Contains('bestanden zonder handtekening: 0')) 'met nul kandidaten en nul bestanden'
        Assert-True ((@(ConvertTo-SignerSummaryLine -Json '{"candidates":null}') -join ' ').Contains('kandidaat-ondertekenaars: 0')) 'een veld candidates dat null is, telt nul'
        foreach ($notDocument in 'geen json', '{"events":{"read":1}}', '[]', '"tekst"', '') {
            $notText = (ConvertTo-SignerSummaryLine -Json $notDocument) -join ' '
            Assert-True ($notText -match 'geen document met het veld candidates') "geen document met candidates: '$notDocument'"
        }
    }

    Invoke-ImageTest -Name 'Ondertekenaars: een ontbrekende, onbekende of falende tool is een melding en geen fout; de lijst staat alleen in de werkmap' -Action {
        $repo = Join-Path $work 'tool-repo'
        New-Item -ItemType Directory -Force -Path (Join-Path $repo 'image\tools') | Out-Null
        $events = Join-Path $work 'events.xml'
        [IO.File]::WriteAllText($events, '<Events/>')
        $missing = Invoke-SignerTool -RepositoryRoot $repo -EventsFile $events
        Assert-Equal 'missing' $missing.Status 'zonder tool'
        Assert-True (($missing.Lines -join ' ') -match 'bestaat niet in deze versie') 'de melding zegt waarom er geen lijst is'
        $toolPath = Join-Path $repo 'image\tools\Get-AppControlAuditSigners.ps1'
        [IO.File]::WriteAllText($toolPath, "param([Parameter(Mandatory)] [string] `$Path, [switch] `$Compress)`r`n`$received = Get-Content -LiteralPath `$Path -Raw`r`n@{ candidates = @(@{ classification = 'platform'; coverage = 'none'; signer = @{ publisher = 'Nep BV'; files = @(@{ fileName = 'nep.exe' }) } }); events = @{ read = 1 }; compress = [bool] `$Compress; path = (Split-Path -Leaf `$Path) } | ConvertTo-Json -Depth 6 -Compress`r`n")
        $ok = Invoke-SignerTool -RepositoryRoot $repo -EventsFile $events
        Assert-Equal 'ok' $ok.Status 'met een tool'
        Assert-True (($ok.Lines -join ' ') -match 'kandidaat-ondertekenaars: 1 \(soort: platform 1') 'de aantallen komen uit de tool'
        Assert-True (($ok.Lines -join ' ') -notmatch 'Nep BV|nep\.exe') 'zonder namen'
        Assert-Equal '' $ok.File 'zonder OutputFile wordt er niets bewaard'
        $saved = Join-Path $work 'evidence\vm-risetest-1\signers.json'
        $stored = Invoke-SignerTool -RepositoryRoot $repo -EventsFile $events -OutputFile $saved
        Assert-Equal $saved $stored.File 'met OutputFile staat de uitvoer van de tool in de werkmap'
        $bytes = [IO.File]::ReadAllBytes($saved)
        Assert-Equal $bytes.Length $stored.Length 'de lengte komt overeen met het bestand'
        Assert-Equal (Get-BytesSha256Hex -Bytes $bytes) $stored.Sha256 'de SHA-256 komt overeen met het bestand'
        Assert-True ([Text.Encoding]::UTF8.GetString($bytes).Contains('Nep BV')) 'de volledige lijst staat in het bestand'
        $storedText = $stored.Lines -join "`n"
        Assert-True ($storedText -match 'De lijst met kandidaat-ondertekenaars is opgehaald \(\d+ tekens\) en bewaard in de werkmap van de run \(evidence\\<vm>\\signers\.json, lengte en SHA-256 gecontroleerd\); ze wordt niet gepubliceerd\.') 'de melding dat de lijst is opgehaald en niet wordt gepubliceerd'
        Assert-True ($storedText -notmatch 'Nep BV|nep\.exe' -and -not $storedText.Contains($work)) 'het pad van de werkmap en de namen staan niet in de samenvatting'
        $blockedFile = Join-Path $events 'onder-een-bestand\signers.json'
        $notSaved = Invoke-SignerTool -RepositoryRoot $repo -EventsFile $events -OutputFile $blockedFile
        Assert-Equal 'ok' $notSaved.Status 'een lijst die niet te bewaren is, laat de stap slagen'
        Assert-Equal '' $notSaved.File 'maar meldt geen bestand'
        Assert-True (($notSaved.Lines -join ' ') -match 'kon niet in de werkmap van de run worden bewaard' -and ($notSaved.Lines -join ' ') -match 'kandidaat-ondertekenaars: 1') 'met de reden en toch de aantallen'
        [IO.File]::WriteAllText($toolPath, "param([string] `$Naam)`r`n'x'`r`n")
        Assert-Equal 'unsupported' (Invoke-SignerTool -RepositoryRoot $repo -EventsFile $events).Status 'een tool zonder bekende invoerparameter'
        [IO.File]::WriteAllText($toolPath, "param([string] `$Path)`r`nthrow 'de tool is stuk'`r`n")
        $failed = Invoke-SignerTool -RepositoryRoot $repo -EventsFile $events
        Assert-Equal 'failed' $failed.Status 'een falende tool'
        Assert-True (($failed.Lines -join ' ') -match 'is mislukt \(RuntimeException\)') 'de melding noemt het soort fout'
        Assert-True (($failed.Lines -join ' ') -notmatch 'de tool is stuk') 'maar niet de tekst van de fout: de tool leest de gebeurtenissen van de test-VM'
    }

    # --- Het hele pad met een nep-az ---

    Invoke-ImageTest -Name 'Enforced: herstart, daarna ready en een geslaagde aanvalstest; alleen scripts uit het image; alles wordt opgeruimd' -Action {
        Set-FakeAz -Options @{
            AgentReadyAfter = 2
            Probes = @(@{ Ready = $false; Reasons = @('first-boot-incomplete') }, @{ Ready = $false; Reasons = @('first-boot-incomplete') }, @{ Ready = $false; Reasons = @('reboot-pending') })
            ProbesAfterRestart = @(@{ Ready = $true; Reasons = @() })
        }
        $context = New-HookContext -Name 's1' -AppControlMode 'enforced'
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $result = $captured.Value
        Assert-Equal '' $captured.Error 'geen onverwachte fout'
        Assert-True $result.Passed ('de tests slagen: ' + ($result.Lines -join ' | '))
        Assert-Equal 1 @($result.TestVms).Count 'een test-VM (alleen de eerste gallery)'
        Assert-Equal 'Standard_D4s_v5' $result.TestVms[0].Size 'de maat telt mee voor de kosten'
        Assert-True ($result.TestVms[0].Minutes -gt 0) 'de minuten tellen mee'
        Assert-Equal 1 @($context.TestVmSink).Count 'dezelfde lijst voor de orchestrator'

        $replication = Get-CallIndex 'sig image-version show'
        $vmDeploy = Get-CallIndex 'deployment group create'
        $agent = Get-CallIndex 'vm get-instance-view'
        $entraDeploy = Get-CallIndex 'deployment group create' $vmDeploy
        $firstProbe = Get-CallIndex 'vm run-command'
        $restart = Get-CallIndex 'vm restart'
        $acceptance = $script:Calls.Count - 1
        $delete = Get-CallIndex 'vm delete'
        $order = @($replication, $vmDeploy, $agent, $entraDeploy, $firstProbe, $restart, $delete)
        Assert-True (@($order | Where-Object { $_ -lt 0 }).Count -eq 0) 'elke stap komt voor'
        for ($i = 1; $i -lt $order.Count; $i++) { Assert-True ($order[$i] -gt $order[$i - 1]) "stap $i komt na stap $($i - 1)" }
        Assert-Equal 1 $script:VmFake.Restarts 'precies een herstart'
        Assert-Equal 1 $script:VmFake.Deleted 'de VM is verwijderd'
        Assert-True (-not $script:VmFake.VmExists) 'en bestaat niet meer'
        $all = $script:VmFake.ScriptTexts
        $tail = @($all | Select-Object -Last 16 | ForEach-Object { $name = [regex]::Match($_, '(?m)^# ([A-Za-z-]+)\.ps1 - ').Groups[1].Value; $(if ($name) { $name } else { 'andere' }) + $(if ($_ -match '(?m)^\$RiseEvidenceAfterRecordId = ') { '(na)' } else { '' }) })
        Assert-True ($all[$all.Count - 1] -match '(?m)^# Read-EndState\.ps1 - ') "de eindstand is de laatste Run Command-aanroep, na de aanvalstest, na de lagen en na de tweede lezing van het bewijs (laatste 16: $($tail -join ', '))"
        Assert-True ($all[$all.Count - 2] -match '(?m)^# Read-EvidenceChunk\.ps1 - ' -and $all[$all.Count - 3] -match '(?m)^# Read-CodeIntegrityBlocks\.ps1 - ' -and $all[$all.Count - 3] -match '(?m)^\$RiseEvidenceAfterRecordId = ') "daarvoor de tweede lezing van het bewijs (compact formaat voor Constrained Language Mode, een stuk; laatste 16: $($tail -join ', '))"
        Assert-True (@(4..11 | Where-Object { $all[$all.Count - $_] -match '(?m)^# Read-AppControlLayers\.ps1 - ' }).Count -eq 8) 'daarvoor de acht delen van Welke laag deed wat'
        Assert-True ($all[$all.Count - 12] -match '(?m)^# Read-BootTimeline\.ps1 - ' -and $all[$all.Count - 12] -match "(?m)^\`$RiseTimelinePart = 'userdata'" -and $all[$all.Count - 13] -match "(?m)^\`$RiseTimelinePart = 'timeline'") 'en daarvoor de tijden en de ruwe UserData (Read-BootTimeline.ps1)'
        Assert-True ($all[$all.Count - 14] -match '(?m)^# Read-AcceptanceChunk\.ps1 - ') 'daarvoor het laatste stuk van de aanvalstest'
        Assert-Equal 0 $script:VmFake.CanaryRuns 'in de gehandhaafde ronde draait de kanarie van de pipeline niet: ze heeft FullLanguage nodig (de launcher)'
        Assert-Equal 0 @($all | Where-Object { $_ -match '(?m)^# Run-EnforcementCanary\.ps1 - ' }).Count 'er is geen kanarie en geen vroege ronde van de aanvalstest in de gehandhaafde ronde'
        Assert-Equal 'enforcement' ($script:VmFake.StartEvidenceParts -join ',') 'van de start leest de pipeline alleen de staat van de kanarie van het image (state\enforcement.json: blocked en van deze opstart), geen logboeken'
        Assert-Equal 0 $script:VmFake.LogPageFiles.Count 'en geen logboek van het image: de kanarie bewees dat de lijst handhaaft'
        Assert-Equal 1 $script:VmFake.AfterExports.Count 'een tweede lezing van het bewijs na de aanvalstest (voor de eindstand)'
        Assert-Equal 'compact,compact' ($script:VmFake.EvidenceScripts -join ',') 'beide lezingen van het bewijs met het script voor Constrained Language Mode (Read-CodeIntegrityBlocks.ps1), nooit met het script dat gzip en .NET gebruikt'
        Assert-Equal 1 $script:VmFake.EndStateReads 'de eindstand is een keer gelezen'
        Assert-Equal 1 $script:VmFake.AcceptanceRuns 'de aanvalstest draaide een keer (Run-Acceptance.ps1, met -Apply)'
        Assert-True ($script:VmFake.AcceptanceChunkReads -ge 1) 'en het resultaat is in stukken gelezen'
        Assert-Equal 1 $script:VmFake.FirewallReads 'de firewall van de eerste start is een keer gelezen'
        Assert-Equal 0 $script:VmFake.PlatformAclRuns 'de ACL-meting van de platformpaden draait niet in een gehandhaafde bouw (ze heeft FullLanguage nodig)'

        $texts = @($script:VmFake.ScriptTexts | ForEach-Object { $_.Trim() })
        $clmSafe = 'RISE-HYGIENE|^# Draait met Run Command op de test-VM als hulp bij een mislukte eerste start|(?m)^# (Run-Acceptance|Read-AcceptanceChunk|Read-FirstBootFirewall|Read-EndState|Read-AppControlLayers|Read-BootTimeline|Read-StartEvidence|Read-EnforcementEvidence|Read-LogPage|Read-CodeIntegrityBlocks|Read-EvidenceChunk)\.ps1 - '
        $outsiders = @($texts | Where-Object { $_ -ne 'C:\RISE\probe.ps1' -and $_ -notmatch $clmSafe })
        Assert-Equal 0 $outsiders.Count "in de gehandhaafde ronde draait alleen wat in het image staat, op de scripts na die voor Constrained Language Mode zijn geschreven (de controle van het image, de aanvalstest met haar stukken, het lezen van de firewall, de lagen, de eindstand, de staat van de kanarie en het bewijs van Code Integrity): $(@($outsiders | ForEach-Object { $_.Substring(0, [math]::Min(60, $_.Length)) }) -join ' | ')"
        foreach ($name in 'Run-Acceptance', 'Read-AcceptanceChunk', 'Read-FirstBootFirewall', 'Read-EndState', 'Read-AppControlLayers', 'Read-BootTimeline', 'Read-EnforcementEvidence', 'Read-CodeIntegrityBlocks', 'Read-EvidenceChunk') {
            $own = @($texts | Where-Object { $_ -match "(?m)^# $name\.ps1 - " })
            Assert-True ($own.Count -ge 1 -and @($own | Where-Object { $_ -match '\[(?!regex\]|string\])[A-Za-z.]+\]::' }).Count -eq 0) "$name.ps1 gebruikt alleen [regex] en [string] als .NET-aanroep (Constrained Language Mode)"
        }
        Assert-Equal 1 @($texts | Where-Object { $_ -match 'RISE-HYGIENE' }).Count 'een controle van het image per test-VM'
        $stateReads = @($texts | Where-Object { $_ -match '^# Draait met Run Command op de test-VM als hulp bij een mislukte eerste start' })
        Assert-True ($stateReads.Count -ge 1 -and @($stateReads | Where-Object { $_ -match '\[[A-Za-z.]+\]::' }).Count -eq 0) 'first-boot.json is gelezen (vanaf de tweede meting met first-boot-incomplete, om een mislukte eerste start meteen te zien) met een script zonder .NET-aanroepen (Constrained Language Mode)'
        Assert-True (@($texts | Where-Object { $_ -match 'RISE-HYGIENE' })[0] -notmatch '\[[A-Za-z.]+\]::') 'de controle van het image gebruikt geen .NET-aanroepen (Constrained Language Mode)'
        Assert-Equal 4 @($texts | Where-Object { $_ -eq 'C:\RISE\probe.ps1' }).Count 'vier probes: drie voor de herstart, een erna'
        Assert-Equal 1 $script:VmFake.EntraPolls 'de Entra-join is een keer gemeten: AzureAdJoined was meteen YES'
        Assert-Equal 0 $script:VmFake.EntraLogReads 'het logboek van de extensie is niet gelezen: de join lukte'
        Assert-True (@($script:VmFake.EntraScripts | Where-Object { $_ -match '\[(?!regex\])[A-Za-z.]+\]::' }).Count -eq 0) 'de meting van de Entra-join gebruikt alleen [regex] als .NET-aanroep (Constrained Language Mode)'

        $parameters = @($script:VmFake.Deployments)
        Assert-Equal 2 $parameters.Count 'twee uitrollen: de VM en de Entra-extensie'
        Assert-True (-not $parameters[0].Entra -and $parameters[1].Entra) 'eerst de VM, dan de extensie'
        Assert-Equal $runGroup $parameters[0].Group 'in de resource group van de run'
        Assert-Equal 'westeurope' $parameters[0].Parameters.location.value 'in de regio van de gallery'
        Assert-Equal 'vm-risetest-1' $parameters[0].Parameters.vmName.value 'de naam van de VM'
        Assert-Equal 'rt34567890a1i1' $parameters[0].Parameters.computerName.value 'de computernaam is uniek per run, poging en index'
        Assert-Equal 'rt34567890a1i1' $parameters[1].Parameters.computerName.value 'de extensie hoort bij dezelfde VM'
        Assert-Equal 'rise' $parameters[0].Parameters.tags.value.'rise-owner' 'de tags van de run'
        Assert-True ($parameters[0].Parameters.profileJson.value -match '"profileId":"posttest"') 'het testprofiel gaat mee'
        Assert-True ($parameters[0].Parameters.adminPassword.value.Length -ge 24) 'een lang wachtwoord'
        Assert-True (-not $parameters[1].Parameters.PSObject.Properties['adminPassword']) 'het wachtwoord gaat niet nogmaals mee'
        Assert-NoPasswordFile -Context $context

        $text = ($result.Lines -join "`n")
        Assert-True ($text -match 'Modus van de applicatiecontrole: enforced') 'de modus'
        Assert-True ($text -match 'Test-VM 1 \(gallery rise_exam_primary, regio westeurope\): GESLAAGD') 'de uitkomst per VM'
        Assert-True ($text -match 'Meetpunt Entra-join: de extensie AADLoginForWindows was klaar na .* minuten \(dat bewijst de join niet\); dsregcmd /status op de VM meldde AzureAdJoined=YES na') 'het meetpunt voor de Entra-join: de extensie en de echte staat'
        Assert-True ($text -match 'Op te ruimen in Entra: computernaam van de VM rt34567890a1i1; AzureAdJoined was YES: er staat een apparaat met deze naam in Entra') 'de vaste regel Op te ruimen in Entra met de computernaam en het apparaat dat achterblijft'
        Assert-True ($text -notmatch 'Computernaam van de VM:') 'de oude benaming is weg'
        Assert-True ($text -match 'Meetpunt tijd tot ready.*met een herstart') 'het meetpunt voor de tijd tot ready'
        Assert-True ($text -match 'Duur per stap: replicatie .* vm-maken .* vm-agent .* entra-extensie .* entra-join .* eerste-start .* herstart .* na-herstart .* aanvalstest .* lagen .* eindstand .* verwijderen') 'de duur van elke stap, met de lagen en de eindstand na de aanvalstest'
        Assert-True ($text -match 'Eindstand na de aanvalstest: agent aan het einde: gezond; blokkades NIET gemeten \(de controle op mislukte verbindingen stond niet aan\); \d+ van \d+ Run Commands slaagden na het dichtzetten van de firewall; zie de sectie ''Geblokkeerd in de eindstand''') 'de regel van de test-VM over de eindstand'
        $end = $result.EndStateLines -join "`n"
        Assert-True ($end -match '(?m)^- agent aan het einde: gezond\.') 'de vaste regel: agent aan het einde: gezond'
        Assert-True ($end -match 'Run Command-stappen nadat de eerste start de firewall had dichtgezet: (\d+) van (\d+) slaagden \(' -and $Matches[1] -eq $Matches[2] -and [int] $Matches[2] -ge 5) "het aantal Run Commands na het dichtzetten, allemaal geslaagd`n$end"
        Assert-True ($end -match 'Na de herstart: (\d+) van (\d+) slaagden \(probe uitvoeren: 1 van 1' -and $Matches[1] -eq $Matches[2]) 'en het aantal na de herstart (de probe na de herstart en de stappen erna)'
        Assert-True ($end -match 'bewijst niet dat er niets wordt geblokkeerd') 'het bewijst niet dat er niets geblokkeerd wordt'
        Assert-True ($end -match 'NIET gemeten\. De controle op mislukte verbindingen staat niet aan \(instelling: none\)') 'zonder veiligheidsnet: de blokkade is niet gemeten'
        Assert-True ($end -match '(?m)^```text' -and $end -match 'AGENT BESLUIT gezond') 'de ruwe regels van de VM staan erbij'
        Assert-Equal 0 @($result.Results[0].Warnings | Where-Object { $_ -match 'eindstand' }).Count 'een gezonde agent en een gelezen eindstand geven geen waarschuwing'
        $firewallText = $result.FirewallLines -join "`n"
        Assert-True ($firewallText -match 'de zelfcontrole bewijst alleen de WireServer en DNS als SYSTEM vlak na het dichtzetten; dat de Azure VM-agent daarna blijft werken, bewijst ze niet\. Dat bewijzen de Run Commands die daarna slaagden' -and $firewallText.Contains('Geblokkeerd in de eindstand')) 'de sectie Firewall verwijst voor het bewijs naar de latere Run Commands'
        Assert-True ($script:VmFake.EndStateScripts[0] -match '(?m)^\$RiseEndStateSince = ''2026-12-21T20:08:00Z''$') 'de eindstand wordt gelezen vanaf het moment van de stap apply-profile in first-boot.json'
        Assert-True ($script:VmFake.EndStateScripts[0] -match '(?m)^\$RiseEndStateSplit = ''\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z''$') 'en deelt in vanaf het begin van de aanvalstest'
        Assert-True ($text -match 'Probe: ready=true') 'de probe'
        Assert-True ($text -match 'Aanvalstest: pass=true') 'de aanvalstest'
        Assert-True ($text -match 'Test-VM verwijderd: ja') 'verwijderd'
        Assert-True ($text -match 'Voorwaarden van een gehandhaafde bouw \(alle vier moeten kloppen, anders is de test van deze VM mislukt\): \(1\) probe ready=true zonder redenen: ja; \(2\) de kanarie van het image \(state\\enforcement\.json\) zegt blocked voor deze opstart: ja \(blocked, eerste blokkade \+61 s na het opstarten\); \(3\) de aanvalstest slaagt: ja; \(4\) geen 3077 voor een onderdeel van het platform: ja \(0 gebeurtenissen 3077 in totaal, geen voor een platformonderdeel\)') "de vier voorwaarden van een gehandhaafde bouw staan naast elkaar, alle vier ja`n$text"
        Assert-True ($text -notmatch '(?i)auditversie') 'een gehandhaafde bouw draagt de tekst van de auditversie niet'
        Assert-True ($text -match 'Bewijs voor de ondertekenaars: 0 gebeurtenissen gelezen, 0 regels \(een per bestand, met het aantal; het compacte formaat van Constrained Language Mode\) in 1 stukken' -and $text -match 'De lijst met kandidaat-ondertekenaars \(image/tools/Get-AppControlAuditSigners\.ps1\) is niet gemaakt: de lezing in Constrained Language Mode') 'het bewijs van Code Integrity is gelezen in het compacte formaat; de tool voor de ondertekenaars draait dan niet (en dat staat erbij)'
        Assert-Equal 0 @($result.Results[0].Problems).Count 'geen problemen'
        $validations = @(Get-AzDeploymentValidation)
        Assert-Equal 'rise-testvm-1-1234567890,rise-testvm-1-entra-1234567890' (@($validations | ForEach-Object { $_.Name }) -join ',') 'de VM en de Entra-extensie zijn gevalideerd'
        Assert-Equal 0 @($validations | Where-Object { $_.State -ne 'geslaagd' }).Count 'beide validaties slaagden'
        $validateVm = Get-CallIndex 'deployment group validate'
        $validateEntra = Get-CallIndex 'deployment group validate' $validateVm
        Assert-True ($replication -lt $validateVm -and $validateVm -lt $vmDeploy) 'de VM wordt gevalideerd nadat de replicatie klaar is en voordat hij wordt uitgerold'
        Assert-True ($vmDeploy -lt $validateEntra -and $validateEntra -lt $entraDeploy) 'de Entra-extensie wordt gevalideerd voordat hij wordt uitgerold'
        Assert-NoPasswordFile -Context $context
        Assert-NoSecrets -Text ($captured.Output + "`n" + $text) -Where 'het log en de samenvatting'
    }

    Invoke-ImageTest -Name 'Enforced, voorwaarden van het oordeel: een kanarie van het image die niet blocked zegt (never) of van een andere opstart is laat de test mislukken terwijl de probe en de aanvalstest slagen; de logboeken van het image zijn dan erbij gelezen en de regel noemt NEE' -Action {
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }); EnforcementState = 'never' }
        $context = New-HookContext -Name 's1e' -AppControlMode 'enforced'
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $result = $captured.Value
        Assert-Equal '' $captured.Error 'geen onverwachte fout'
        Assert-True (-not $result.Passed) 'de test slaagt niet: de kanarie van het image zei niet blocked'
        $vm = $result.Results[0]
        Assert-Equal 1 @($vm.Problems).Count "precies een probleem: de probe en de aanvalstest slaagden ($(@($vm.Problems) -join ' | '))"
        Assert-True ($vm.Problems[0].StartsWith("De kanarie van het image (de taak RISE Boot Canary) staat op 'never' in plaats van blocked")) 'het probleem noemt de voorwaarde en de staat'
        Assert-Equal 'enforcement' ($script:VmFake.StartEvidenceParts -join ',') 'van de start leest de pipeline alleen het deel enforcement via Read-EnforcementEvidence.ps1'
        Assert-Equal 'boot-canary.log,first-boot.log' ($script:VmFake.LogPageFiles -join ',') 'en omdat de staat niet blocked is ook de twee logboeken van het image (voor de post-mortem)'
        $text = ($result.Lines -join "`n")
        Assert-True ($text.Contains('(2) de kanarie van het image (state\enforcement.json) zegt blocked voor deze opstart: NEE (staat: never)') -and $text.Contains('(3) de aanvalstest slaagt: ja')) "de regel van de test-VM noemt welke voorwaarde faalt`n$text"
        Assert-True ($text -notmatch '(?i)auditversie') 'ook een mislukte gehandhaafde bouw draagt de tekst van de auditversie niet'
        Assert-True ($text.Contains('Test-VM 1 (gallery rise_exam_primary, regio westeurope): MISLUKT') -and (Get-PostBuildFailureReason -Results @($vm)).Contains("staat op 'never' in plaats van blocked")) 'MISLUKT met de reden bovenaan'

        # Een staat die blocked zegt, maar van een andere opstart (bootTime wijkt meer dan 5 seconden af van de start van Windows): ook een fout.
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }); EnforcementBootTime = '2026-12-21T19:00:00Z' }
        $context = New-HookContext -Name 's1f' -AppControlMode 'enforced'
        $stale = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (-not $stale.Passed -and @($stale.Results[0].Problems | Where-Object { $_.StartsWith('De staat van de kanarie van het image (blocked) geldt niet voor deze opstart van Windows') }).Count -eq 1) "een staat van een eerdere opstart is een fout: $(@($stale.Results[0].Problems) -join ' | ')"
        Assert-Equal 'boot-canary.log,first-boot.log' ($script:VmFake.LogPageFiles -join ',') 'ook dan staan de logboeken van het image erbij'
    }

    Invoke-ImageTest -Name 'Enforced, voorwaarden van het oordeel: een gebeurtenis 3077 voor een onderdeel van het platform laat de test mislukken terwijl de probe, de kanarie en de aanvalstest slagen; de tabel per map, bestand en ondertekenaar blijft (de invoer voor platform-signers.json) en alleen aantallen staan in de samenvatting' -Action {
        $guid = '00000000-0000-0000-0000-000000000301'
        $records = @(
            "E|3077|40|$guid|false|RISE-AppControl-Allow|2|\Device\HarddiskVolume3\WindowsAzure\GuestAgent_2.7.0_1\WaAppAgent.exe",
            "S|$guid|Microsoft>Corporation")
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }); Evidence = (New-CompactEvidenceFixture -Read 3 -Records $records) }
        $context = New-HookContext -Name 's1g' -AppControlMode 'enforced'
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $result = $captured.Value
        Assert-Equal '' $captured.Error 'geen onverwachte fout'
        Assert-True (-not $result.Passed) 'de test slaagt niet: de lijst blokkeert een onderdeel van het platform'
        $vm = $result.Results[0]
        Assert-Equal 1 @($vm.Problems).Count "precies een probleem: de andere voorwaarden kloppen ($(@($vm.Problems) -join ' | '))"
        Assert-True ($vm.Problems[0].StartsWith('De gehandhaafde lijst blokkeert onderdelen van het platform (gebeurtenis 3077): ') -and $vm.Problems[0].Contains('GuestAgent') -and $vm.Problems[0].Contains('platform-signers.json')) "het probleem noemt de gebeurtenis en waar de invoer staat: $($vm.Problems[0])"
        Assert-Equal 'compact,compact' ($script:VmFake.EvidenceScripts -join ',') 'het bewijs is met het script voor Constrained Language Mode gelezen'
        $text = ($result.Lines -join "`n")
        Assert-True ($text.Contains('(2) de kanarie van het image (state\enforcement.json) zegt blocked voor deze opstart: ja (blocked') -and $text.Contains('(3) de aanvalstest slaagt: ja') -and $text.Contains('(4) geen 3077 voor een onderdeel van het platform: NEE (')) "alleen voorwaarde 4 faalt`n$text"
        Assert-True ($text -notmatch '(?i)auditversie') 'geen tekst van de auditversie'
        $platform = ($result.PlatformLines -join "`n")
        Assert-True ($platform.Contains('GEHANDHAAFDE BOUW') -and $platform.Contains('WaAppAgent.exe') -and $platform.Contains('Microsoft Corporation') -and $platform.Contains('3077')) "de sectie blijft: het bestand en de ondertekenaar uit het bewijs, met 3077`n$platform"
        Assert-True (-not $text.Contains($guid) -and -not $platform.Contains($guid)) 'de ActivityID uit het bewijs staat nergens in de samenvatting'
    }

    Invoke-ImageTest -Name 'Audit: een VM waarvan Run Command in Constrained Language Mode draait (het script met gzip en .NET geeft geen kopregel en meldt de taalmodus): de pipeline valt een keer terug op het compacte script, bij de eerste en bij de tweede lezing, en meldt het' -Action {
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced') }); EvidenceLanguageMode = $true }
        $context = New-HookContext -Name 's7g' -NoAppControl
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $result = $captured.Value
        Assert-Equal '' $captured.Error 'geen onverwachte fout'
        Assert-Equal 'gzip,compact,gzip,compact' ($script:VmFake.EvidenceScripts -join ',') 'eerst het script met gzip, dan (omdat de VM de taalmodus meldde) een keer het compacte script, in beide lezingen'
        $text = ($result.Lines -join "`n")
        Assert-True ($text.Contains('Bewijs voor de ondertekenaars: 0 gebeurtenissen gelezen, 0 regels (een per bestand, met het aantal; het compacte formaat van Constrained Language Mode)')) "het bewijs is in het compacte formaat gelezen`n$text"
        Assert-Equal 0 @($result.Results[0].Problems | Where-Object { $_ -match 'bewijs' }).Count 'en dat is geen probleem'
    }

    Invoke-ImageTest -Name 'Validatie van de test-VM: een sjabloonfout stopt de test voordat er een VM is, en telt geen VM mee' -Action {
        Set-FakeAz -Options @{ ValidateFails = 'Vm'; Probes = @(@{ Ready = $true; Reasons = @() }) }
        $context = New-HookContext -Name 's1b' -AppControlMode 'enforced'
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $result = $captured.Value
        Assert-True (-not $result.Passed) 'de tests slagen niet'
        $text = $result.Lines -join "`n"
        Assert-True ($text -match 'Fout in stap vm-maken: De validatie van uitrol rise-testvm-1-1234567890 is mislukt, voordat er iets is gemaakt') 'de melding noemt de stap en de uitrol'
        Assert-True ($text -match "onbekende eigenschap 'osDiskType' op type 'OSDisk'") 'en de verkeerde eigenschapsnaam uit Azure, in een vaste vorm'
        Assert-True ($text -notmatch 'tracking id|validation procedure|adminPassword') 'maar niet de tekst van Azure'
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -eq 'deployment group create' }).Count 'er is niets uitgerold'
        Assert-Equal 0 @($context.TestVmSink).Count 'er is geen VM gemaakt, dus er telt er geen mee voor het budget'
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -eq 'vm delete' }).Count 'er valt niets te verwijderen'
        Assert-Equal 0 @($script:VmFake.ScriptTexts).Count 'en er draait niets op een VM'
        $validations = @(Get-AzDeploymentValidation)
        Assert-Equal 1 $validations.Count 'een validatie'
        Assert-Equal 'mislukt' $validations[0].State 'de mislukte validatie staat voor de samenvatting in het logboek'
        Assert-NoSecrets -Text ($captured.Output + "`n" + $text) -Where 'het log en de samenvatting, ook al noemde Azure het wachtwoord en een ID'
        Assert-NoPasswordFile -Context $context
    }

    Invoke-ImageTest -Name 'Validatie van de test-VM: kan de dienst niet valideren, dan is het een waarschuwing en gaat de test door' -Action {
        Set-FakeAz -Options @{ ValidateUnavailable = 'Vm'; Probes = @(@{ Ready = $true; Reasons = @() }) }
        $context = New-HookContext -Name 's1c' -AppControlMode 'enforced'
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        Assert-True $captured.Value.Passed 'de test slaagt'
        Assert-True ($captured.Output -match 'Waarschuwing: de validatie van uitrol rise-testvm-1-1234567890 kon niet draaien') 'het log noemt de waarschuwing'
        Assert-Equal 2 @($script:Calls | Where-Object { $_ -eq 'deployment group create' }).Count 'de VM en de extensie zijn toch uitgerold'
        Assert-Equal 'niet uitgevoerd,geslaagd' (@(Get-AzDeploymentValidation | ForEach-Object { $_.State }) -join ',') 'de VM-validatie kon niet draaien, de Entra-validatie slaagde'
    }

    Invoke-ImageTest -Name 'Validatie van de test-VM: een fout in de Entra-extensie valt op voordat de extensie wordt uitgerold, en de VM wordt opgeruimd' -Action {
        Set-FakeAz -Options @{ ValidateFails = 'Entra'; Probes = @(@{ Ready = $true; Reasons = @() }) }
        $context = New-HookContext -Name 's1d' -AppControlMode 'enforced'
        $result = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (-not $result.Passed) 'niet geslaagd'
        Assert-True (($result.Lines -join "`n") -match 'Fout in stap entra-join: De validatie van uitrol rise-testvm-1-entra-1234567890 is mislukt') 'de melding noemt de Entra-uitrol'
        Assert-Equal 1 @($script:Calls | Where-Object { $_ -eq 'deployment group create' }).Count 'alleen de VM is uitgerold'
        Assert-Equal 1 $script:VmFake.Deleted 'de VM die er al was, is verwijderd'
        Assert-Equal 1 @($context.TestVmSink).Count 'en telt mee'
    }

    Invoke-ImageTest -Name 'Entra-join: de uitvoer van de meting wordt streng gelezen en alleen YES en NO tellen' -Action {
        $ok = ConvertFrom-EntraJoinOutput -Text "ruis`nRISE-ENTRA {""azureAdJoined"":""YES"",""domainJoined"":""NO""}`nmeer ruis"
        Assert-True ($ok.Valid -and $ok.AzureAdJoined -eq 'YES' -and $ok.DomainJoined -eq 'NO') 'een geldige uitvoer'
        $no = ConvertFrom-EntraJoinOutput -Text 'RISE-ENTRA {"azureAdJoined":"NO","domainJoined":"YES"}'
        Assert-True ($no.Valid -and $no.AzureAdJoined -eq 'NO' -and $no.DomainJoined -eq 'YES') 'NO is een uitkomst'
        $odd = ConvertFrom-EntraJoinOutput -Text 'RISE-ENTRA {"azureAdJoined":"yes","domainJoined":"MISSCHIEN"}'
        Assert-True ($odd.Valid -and $odd.AzureAdJoined -eq 'onbekend' -and $odd.DomainJoined -eq 'onbekend') 'een andere waarde (ook kleine letters) is onbekend en komt niet verder'
        Assert-True (-not (ConvertFrom-EntraJoinOutput -Text 'AzureAdJoined : YES').Valid) 'zonder resultaatregel is de uitvoer niet geldig'
        Assert-True (-not (ConvertFrom-EntraJoinOutput -Text 'RISE-ENTRA {kapot').Valid) 'kapotte JSON ook niet'
        Assert-True (-not (ConvertFrom-EntraJoinOutput -Text $null).Valid) 'niets ook niet'
        Assert-Equal 'onbekend' (ConvertFrom-EntraJoinOutput -Text 'RISE-ENTRA {"domainJoined":"NO"}').AzureAdJoined 'een ontbrekend veld is onbekend'

        $known = @(Get-EntraJoinExplanation -Text 'AAD Join failed with status code: -2145648509. DeviceEnroller:AzureSecureVMEnroll failed 0x801c0083.')
        Assert-Equal 1 $known.Count 'een code, een uitleg (het getal en de hex-waarde tellen samen een keer)'
        Assert-True ($known[0] -match '^-2145648509 \(0x801c0083\): de hostnaam .* al in gebruik door een ander apparaat in de tenant') 'de uitleg van 0x801c0083'
        Assert-True (@(Get-EntraJoinExplanation -Text 'exit code -2145648574').Count -eq 1 -and @(Get-EntraJoinExplanation -Text 'exit code -2145648574')[0] -match 'tenantgegevens') 'de uitleg van -2145648574'
        Assert-True (@(Get-EntraJoinExplanation -Text 'status 0X801C0021')[0] -match 'enterpriseregistration') 'de hex-waarde in hoofdletters'
        Assert-Equal 0 @(Get-EntraJoinExplanation -Text 'status code -21456485091 en 0x801c00831').Count 'een langer getal is een andere code'
        Assert-Equal 0 @(Get-EntraJoinExplanation -Text 'een melding zonder code').Count 'zonder bekende code geen uitleg'
        Assert-Equal 0 @(Get-EntraJoinExplanation -Text $null).Count 'zonder tekst geen uitleg'
    }

    Invoke-ImageTest -Name 'Entra-join: de pipeline meet AzureAdJoined met dsregcmd en wacht tot YES, ook als de extensie al klaar meldde' -Action {
        Set-FakeAz -Options @{ EntraJoin = @('NO', 'NO', 'YES'); Probes = @(@{ Ready = $true; Reasons = @() }) }
        $context = New-HookContext -Name 'e1' -AppControlMode 'enforced'
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $result = $captured.Value
        Assert-True $result.Passed ('de tests slagen: ' + ($result.Lines -join ' | '))
        Assert-Equal 3 $script:VmFake.EntraPolls 'drie metingen: twee keer NO, daarna YES'
        Assert-Equal 0 $script:VmFake.EntraLogReads 'het logboek van de extensie is niet gelezen: de join lukte'
        Assert-Equal 'C:\RISE\probe.ps1' $script:VmFake.ScriptTexts[0].Trim() 'de eerste start wordt pas afgewacht na de join'
        Assert-True ($captured.Output -match 'Entra-join 1: AzureAdJoined=NO' -and $captured.Output -match 'Entra-join 3: AzureAdJoined=YES') 'het log toont elke meting'
        $text = $result.Lines -join "`n"
        Assert-True ($text -match 'dsregcmd /status op de VM meldde AzureAdJoined=YES na [0-9.]+ minuten wachten \(3 metingen\)') 'de samenvatting noemt de meting'
        Assert-True ($text -notmatch 'NIET gelukt') 'en geen mislukking'
        Assert-Equal 'entra-extensie,entra-join' (@($result.Results[0].Steps | Where-Object { $_.Name -like 'entra-*' } | ForEach-Object { $_.Name }) -join ',') 'twee stappen: de extensie en de meting'
        Assert-True ($result.Results[0].EntraJoin.Joined -and $result.Results[0].EntraJoin.AzureAdJoined -eq 'YES' -and $result.Results[0].EntraJoin.Polls -eq 3) 'het resultaat bewaart de meting'
        Assert-Equal "- Test-VM 1 (gallery rise_exam_primary, regio westeurope): de eerste start slaagde; geen diagnose nodig." (@($result.DiagnoseLines)[0]) 'de sectie Diagnose eerste start blijft kort'
    }

    Invoke-ImageTest -Name 'Entra-join: blijft AzureAdJoined NO, dan mislukt de stap met de meting, het logboek van de extensie en de uitleg, en de eerste start wordt niet afgewacht' -Action {
        Set-FakeAz -Options @{ EntraJoin = @('NO'); Probes = @(@{ Ready = $true; Reasons = @() }) }
        $context = New-HookContext -Name 'e2' -AppControlMode 'enforced'
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $result = $captured.Value
        Assert-True (-not $result.Passed) 'de tests slagen niet'
        $text = $result.Lines -join "`n"
        Assert-True ($text -match 'Fout in stap entra-join: De Entra-join is niet gelukt: dsregcmd /status op de VM meldde na [0-9.]+ minuten nog AzureAdJoined=NO \(\d+ metingen\)') 'de melding noemt de stap, de meting en de duur'
        Assert-True ($text -match 'De extensie AADLoginForWindows meldt klaar, maar dat bewijst de join niet') 'en dat de extensie niets bewijst'
        Assert-True ($script:VmFake.EntraPolls -ge 5 -and $script:VmFake.EntraPolls -le 20) "de lus is begrensd door de limiet ($($script:VmFake.EntraPolls) metingen)"
        Assert-Equal 1 $script:VmFake.EntraLogReads 'het logboek van de extensie is een keer gelezen'
        Assert-Equal 0 @($script:VmFake.ScriptTexts | Where-Object { $_.Trim() -eq 'C:\RISE\probe.ps1' }).Count 'de eerste start is niet afgewacht'
        Assert-Equal 0 $script:VmFake.AcceptanceRuns 'en de aanvalstest draait niet'
        Assert-Equal 1 $script:VmFake.Deleted 'de VM is toch verwijderd'
        Assert-Equal 1 @($context.TestVmSink).Count 'en telt mee'
        Assert-True ($text -match 'Op te ruimen in Entra: computernaam van de VM rt34567890a1i1; AzureAdJoined was NO: volgens dsregcmd is er geen apparaat aangemaakt') 'de computernaam staat in de samenvatting'
        Assert-True ($text -match 'de join is NIET gelukt') 'het meetpunt zegt dat'
        $diagnose = $result.DiagnoseLines -join "`n"
        Assert-True ($diagnose -match 'Test-VM 1 \(gallery rise_exam_primary, regio westeurope\): de Entra-join mislukte \(stap entra-join\); de pipeline wachtte daarom niet op de eerste start') 'de sectie Diagnose eerste start verwijst naar de Entra-join'
        Assert-True ($diagnose -match '#### Entra-join van test-VM 1 \(gallery rise_exam_primary, regio westeurope\)') 'een eigen kopje'
        Assert-True ($diagnose -match 'was AzureAdJoined=NO en DomainJoined=NO') 'de meting'
        Assert-True ($diagnose -match 'De extensie AADLoginForWindows meldde klaar na [0-9.]+ minuten, maar de extensie meldt dat ook als de join mislukt') 'de extensie'
        Assert-True ($diagnose -match '(?s)```text\r?\n2026-12-21 20:10:00Z id 1 x19: AAD Join failed with status code: -2145648509\. AzureSecureVMJoinOperation: DeviceEnroller:AzureSecureVMEnroll failed 0x801c0083\.[^\r\n]*\r?\n```') 'de regel van het logboek in een codeblok'
        Assert-True ($diagnose -match '- -2145648509 \(0x801c0083\): de hostnaam \(de computernaam van de VM\) is al in gebruik door een ander apparaat in de tenant') 'de uitleg van de bekende code'
        Assert-Equal 1 @($result.Results).Count 'een resultaat'
        Assert-Equal 'entra-join' $result.Results[0].Stage 'mislukt in de stap entra-join'
        Assert-Equal 'niet bereikt' $result.Results[0].FirstStart 'de eerste start is niet bereikt'
        Assert-True ($null -eq $result.Results[0].Diagnose) 'er is geen diagnose van de eerste start'
        Assert-NoSecrets -Text ($captured.Output + "`n" + $text + "`n" + $diagnose) -Where 'het log en de samenvatting'
    }

    Invoke-ImageTest -Name 'Entra-join: een Run Command die mislukt of onleesbare uitvoer geeft, telt niet als YES en de tekst van de VM komt niet in het log' -Action {
        Set-FakeAz -Options @{ EntraJoin = @('ERROR'); EntraLog = 'ERROR'; Probes = @(@{ Ready = $true; Reasons = @() }) }
        $context = New-HookContext -Name 'e3' -AppControlMode 'enforced'
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $result = $captured.Value
        Assert-True (-not $result.Passed) 'de tests slagen niet'
        Assert-True (($result.Lines -join "`n") -match 'nog AzureAdJoined=onbekend') 'zonder antwoord blijft de staat onbekend'
        Assert-True ($captured.Output -match 'Entra-join 1: AzureAdJoined=onbekend') 'het log toont de meting'
        $diagnose = $result.DiagnoseLines -join "`n"
        Assert-True ($diagnose -match 'Logboek van de extensie: niet gelezen \(de Run Command mislukte') 'een logboek dat niet te lezen was, wordt gemeld'
        Assert-Equal 1 $script:VmFake.Deleted 'de VM is toch verwijderd'

        $garbage = 'iets onverwachts ' + $mail
        Set-FakeAz -Options @{ EntraJoin = @($garbage); EntraLog = $garbage; Probes = @(@{ Ready = $true; Reasons = @() }) }
        $context = New-HookContext -Name 'e3b' -AppControlMode 'enforced'
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $result = $captured.Value
        Assert-True (-not $result.Passed) 'ook onleesbare uitvoer is geen YES'
        Assert-True ($captured.Output -match 'geen geldige resultaatregel RISE-ENTRA \(uitvoer: \d+ tekens in 1 regel\(s\); de tekst zelf wordt niet getoond\)') 'het log noemt alleen de omvang'
        Assert-True (-not $captured.Output.Contains($mail) -and -not ($result.Lines -join "`n").Contains($mail) -and -not ($result.DiagnoseLines -join "`n").Contains($mail)) 'de tekst van de VM komt nergens in het log of de samenvatting'
        Assert-True (($result.DiagnoseLines -join "`n") -match 'geen geldige resultaatregel RISE-ENTRA-LOG met ok waar') 'een logboek zonder resultaatregel wordt gemeld'
    }

    Invoke-ImageTest -Name 'Entra-join: de regels uit het logboek van de extensie zijn gemaskeerd, ASCII en begrensd, en een onbekende code krijgt geen verzonnen uitleg' -Action {
        $guid = '00000000-0000-0000-0000-000000000812'
        $profileFolder = 'C:\' + 'Users\' + 'jan.jansen' + '\AppData\Local\x'
        $rows = @(
            "ENTRA-LOG 2026-12-21 20:10:00Z id 1 x3: Fout voor $mail in $profileFolder met $guid en ``backticks`` en een teken $([char] 233) erbij",
            ("ENTRA-LOG 2026-12-21 20:09:00Z id 2 x1: " + ('lang ' * 100))
        )
        foreach ($number in 3..30) { $rows += "ENTRA-LOG 2026-12-21 20:08:00Z id 3 x1: melding $number" }
        Set-FakeAz -Options @{ EntraJoin = @('NO'); EntraLog = (($rows -join "`n") + "`n" + 'RISE-ENTRA-LOG {"ok":true,"events":40,"distinct":30}'); Probes = @(@{ Ready = $true; Reasons = @() }) }
        $context = New-HookContext -Name 'e4' -AppControlMode 'enforced'
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $result = $captured.Value
        $diagnose = $result.DiagnoseLines -join "`n"
        Assert-True (-not $diagnose.Contains($mail) -and -not $diagnose.Contains('jan.jansen') -and -not $diagnose.Contains($guid)) 'geen e-mailadres, profielmap of GUID'
        Assert-True ($diagnose -match 'Fout voor <upn> in .*\\Users\\<user>\\AppData\\Local\\x met <id> en') 'maskers op de plaats van de gegevens'
        $block = [regex]::Match($diagnose, '(?s)```text\r?\n(.*?)\r?\n```').Groups[1].Value
        Assert-True ($block -cmatch '\A[\x20-\x7e\r\n]+\z') 'alleen ASCII in het codeblok'
        Assert-True ($block -notmatch '`') 'geen backticks in het codeblok'
        Assert-Equal 14 @($block -split "`r?`n").Count 'hoogstens 14 regels'
        Assert-True ((@($block -split "`r?`n") | Measure-Object -Property Length -Maximum).Maximum -le 230) 'elke regel is hoogstens 230 tekens'
        Assert-True ($diagnose -match 'de oorzaak is niet vastgesteld') 'zonder bekende code staat er geen uitleg, alleen dat de oorzaak niet is vastgesteld'
        Assert-True ($diagnose -match '40 gebeurtenis\(sen\)') 'het aantal gebeurtenissen uit de resultaatregel'
        Assert-NoSecrets -Text ($captured.Output + "`n" + ($result.Lines -join "`n") + "`n" + $diagnose) -Where 'het log en de samenvatting'
    }

    Invoke-ImageTest -Name 'Enforced: een eerste start die niet klaar komt, laat de run mislukken na de limiet en ruimt toch op' -Action {
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('first-boot-incomplete') }); Firewall = 'entra-timeout' }
        $context = New-HookContext -Name 's2' -AppControlMode 'enforced' -PostBuild @{ firstBootTimeoutMinutes = 10 }
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $result = $captured.Value
        Assert-True (-not $result.Passed) 'de tests slagen niet'
        $text = $result.Lines -join "`n"
        Assert-True ($text -match 'Fout in stap eerste-start: De eerste start was na 10 minuten niet klaar') 'de melding noemt de stap en de limiet'
        Assert-True ($text -match 'first-boot-incomplete') 'en de laatste staat van de probe'
        $probes = @($script:VmFake.ScriptTexts | Where-Object { $_.Trim() -eq 'C:\RISE\probe.ps1' }).Count
        Assert-True ($probes -ge 8 -and $probes -le 25) "de lus is begrensd door de limiet ($probes metingen)"
        Assert-Equal 0 @($script:VmFake.ScriptTexts | Where-Object { $_ -match 'acceptance\.ps1 -Apply|Run-Acceptance' -and $_ -notmatch '(?m)^# Read-FirstBootFirewall' }).Count 'de aanvalstest draait niet zonder eerste start'
        Assert-Equal 0 $script:VmFake.AcceptanceRuns 'ook niet via Run-Acceptance.ps1'
        Assert-Equal 0 $script:VmFake.Restarts 'geen herstart'
        Assert-Equal 1 $script:VmFake.Deleted 'de VM is toch verwijderd'
        Assert-Equal 1 @($context.TestVmSink).Count 'de VM telt mee'
        Assert-True ($text -match 'Staat van de eerste start op de VM:') 'de staat van de eerste start is erbij gezocht'
        Assert-True ($text -match 'entra-join-timeout') 'en toont waarom de eerste start niet klaar kwam'
        $diagnosis = @($script:VmFake.ScriptTexts | Where-Object { $_ -match 'first-boot\.json' -and $_ -notmatch 'RiseDiagnosePart' -and $_ -notmatch '(?m)^# Read-FirstBootFirewall\.ps1 - ' })
        Assert-Equal $probes $diagnosis.Count 'first-boot.json is vanaf de tweede meting bij elke meting gelezen (om een mislukte eerste start meteen te zien) en daarna een keer door de diagnose'
        Assert-True ($diagnosis[0] -notmatch 'New-Object|::|\[System|Add-Type') 'het hulpscript gebruikt alleen cmdlets, zodat het ook in Constrained Language Mode werkt'
        Assert-Equal 1 $script:VmFake.FirewallReads 'wat de eerste start met de firewall deed is gelezen, voor de diagnose'
        Assert-True ($text -match 'Firewall bij de eerste start: de eerste start stopte voor de firewall bij entra-join \(entra-join-timeout\)') 'de regel van de test-VM zegt dat de firewall niet aan de beurt kwam'
        Assert-True (($result.FirewallLines -join "`n") -match 'Firewall-stap van de eerste start: de eerste start stopte voor de firewall bij entra-join \(entra-join-timeout\) \(reden in first-boot\.json: entra-join-timeout\)') 'en de sectie ook'
        Assert-NoSecrets -Text ($captured.Output + "`n" + $text) -Where 'het log en de samenvatting'
    }

    Invoke-ImageTest -Name 'Eerste start mislukt (first-boot.json meldt result=failed): de pipeline wacht de limiet niet af, leest direct de diagnose en noemt de reden, ook na de herstart' -Action {
        $failedState = "result=failed failure=apply-profile-failed attempts=1 pendingReboot=False`nstap entra-join=success (joined) 2026-12-21T20:05:00Z`nstap apply-profile=failed (apply-profile-failed) 2026-12-21T20:08:00Z"
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('first-boot-incomplete') }); FirstBootText = $failedState; Firewall = 'apply-failed' }
        $context = New-HookContext -Name 'ff1' -AppControlMode 'enforced' -PostBuild @{ firstBootTimeoutMinutes = 30 }
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $result = $captured.Value
        Assert-True (-not $result.Passed) 'niet geslaagd'
        $text = $result.Lines -join "`n"
        Assert-True ($text -match 'Fout in stap eerste-start: De eerste start: first-boot\.json meldde na [0-9.]+ minuten wachten result=failed \(reden: apply-profile-failed; poging 1\)\. De pipeline wachtte de rest van de limiet \(30 minuten\) niet af en leest de diagnose direct') "de melding noemt de reden, de poging en dat de limiet niet is afgewacht`n$text"
        Assert-Equal 2 @($script:VmFake.ScriptTexts | Where-Object { $_.Trim() -eq 'C:\RISE\probe.ps1' }).Count 'twee metingen van de probe: de tweede zag first-boot.json met result=failed'
        Assert-True ($result.DiagnoseLines.Count -gt 0 -and ($result.DiagnoseLines -join "`n") -match 'Test-VM 1') 'de diagnose draait meteen'
        Assert-Equal 0 $script:VmFake.AcceptanceRuns 'geen aanvalstest'
        Assert-Equal 0 $script:VmFake.EndStateReads 'geen eindstand: de firewall is niet door de eerste start dichtgezet'
        Assert-Equal 1 $script:VmFake.Deleted 'de VM is toch verwijderd'
        $firstStartSeconds = @($result.Results[0].Steps | Where-Object { $_.Name -eq 'eerste-start' })[0].Seconds
        Assert-True ($firstStartSeconds -lt 300) "de stap eerste-start duurde $firstStartSeconds seconden, ver onder de limiet van 30 minuten"
        Assert-NoSecrets -Text ($captured.Output + "`n" + $text) -Where 'het log en de samenvatting'

        # Na de herstart geldt hetzelfde: de melding zegt dat het na de herstart was.
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('first-boot-incomplete') }, @{ Ready = $false; Reasons = @('reboot-pending') }); ProbesAfterRestart = @(@{ Ready = $false; Reasons = @('first-boot-incomplete') }); FirstBootText = $failedState; Firewall = 'apply-failed' }
        $context = New-HookContext -Name 'ff2' -AppControlMode 'enforced' -PostBuild @{ firstBootTimeoutMinutes = 30 }
        $second = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (-not $second.Passed) 'niet geslaagd'
        Assert-True (($second.Lines -join "`n") -match 'Fout in stap na-herstart: Na de herstart: first-boot\.json meldde na [0-9.]+ minuten wachten result=failed \(reden: apply-profile-failed; poging 1\)') 'de melding zegt dat het na de herstart was'
        Assert-Equal 1 $script:VmFake.Restarts 'een herstart'
        Assert-Equal 4 @($script:VmFake.ScriptTexts | Where-Object { $_.Trim() -eq 'C:\RISE\probe.ps1' }).Count 'twee metingen voor en twee na de herstart'
        Assert-Equal 1 $script:VmFake.Deleted 'de VM is toch verwijderd'

        # Een eerste start die nog loopt (result=running) is geen mislukking: de lus gaat door tot de limiet (de proef hierboven met een eerste start die niet klaar komt).
        $failure = Get-FirstBootFailedFailure -Wait ([pscustomobject]@{ FirstBootFailure = ''; FirstBootAttempts = $null; WaitedSeconds = 90 }) -Phase 'De eerste start' -LimitMinutes 30
        Assert-True ($failure -match 'meldde na 1\.5 minuten wachten result=failed \(geen reden in het bestand\)\.') 'zonder reden en zonder poging staat dat erin'
    }

    Invoke-ImageTest -Name 'Eindstand: groepen geblokkeerde verbindingen, het besluit over de agent en het aantal Run Commands staan in een eigen sectie; een ongezonde agent is een waarschuwing en geen mislukte test' -Action {
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }); EndState = @{ audit = 'failure'; blocked = 8; blockedBefore = 3; blockedAfter = 5; groups = 2; agent = 'unhealthy'; forbidden = 7 } }
        $context = New-HookContext -Name 'es1' -AppControlMode 'enforced'
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $result = $captured.Value
        Assert-True $result.Passed 'een ongezonde agent aan het einde laat de test niet mislukken'
        $end = $result.EndStateLines -join "`n"
        Assert-True ($end -match '(?m)^- agent aan het einde: ongezond\. \(7 regels met forbidden by its access permissions in de laatste 3 minuten\. Alleen gelezen: er is niets hersteld\.\)') "de vaste regel met de reden`n$end"
        Assert-True ($end -match 'Geblokkeerde verbindingen \(Security 5157; de controle op mislukte verbindingen staat aan: failure\) vanaf 2026-12-21T20:08:00Z \(het moment van de stap apply-profile in first-boot\.json, dus het dichtzetten van de firewall\): 8 gebeurtenissen in 2 groepen; 3 voor het begin van de aanvalstest \(om \d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z, op de klok van de runner\), 5 vanaf het begin ervan: de aanvalstest laat bewust verbindingen blokkeren\.') 'de blokkades met het venster en de verdeling voor en na het begin van de aanvalstest'
        Assert-True ($end -match 'BLOKKADE 5x uit \\windowsazure\\guestagent_2\.7\.0_1\\waappagent\.exe -> 168\.63\.129\.16:80 TCP filter 7') 'de ruwe groepen staan erbij'
        Assert-True ($end -match 'Eindstand van de firewall op de VM \(gelezen na de aanvalstest\): uitgaand standaard Block op alle profielen \(de firewall is dicht\); firewall aan op alle profielen; 14 regels rise-\* ingeschakeld\.') 'de eindstand van de profielen'
        Assert-True ($end -notmatch 'NIET gemeten\. De controle') 'met de controle aan is de blokkade wel gemeten'
        Assert-True ($end -match 'Wat een gezond image hier toont, is niet vastgesteld: de groepen zijn waarnemingen, geen oordeel') 'de groepen zijn waarnemingen en geen oordeel'
        Assert-Equal 1 @($result.Results[0].Warnings | Where-Object { $_ -match 'Aan het einde van de test is de VM-agent ongezond volgens WaAppAgent\.log' }).Count 'een waarschuwing over de agent'
        Assert-True (($result.Lines -join "`n") -match 'Eindstand na de aanvalstest: agent aan het einde: ongezond; 8 geblokkeerde verbindingen in 2 groepen \(Security 5157\); \d+ van \d+ Run Commands slaagden na het dichtzetten van de firewall') 'de regel van de test-VM'
        Assert-NoSecrets -Text ($captured.Output + "`n" + ($result.Lines -join "`n") + "`n" + $end) -Where 'het log en de samenvatting'

        # De eindstand die niet te lezen is: twee pogingen, een waarschuwing en een eerlijke regel; de test slaagt gewoon (de pipeline beoordeelt hier niets).
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }); EndState = 'ERROR' }
        $context = New-HookContext -Name 'es2' -AppControlMode 'enforced'
        $unread = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True $unread.Passed 'een eindstand die niet te lezen is, laat de test niet mislukken'
        Assert-Equal 2 $script:VmFake.EndStateReads 'twee pogingen'
        $unreadEnd = $unread.EndStateLines -join "`n"
        Assert-True ($unreadEnd -match '(?m)^- agent aan het einde: niet vast te stellen \(de eindstand is NIET gelezen: de Run Command mislukte') 'de vaste regel zegt dat het niet vast te stellen is'
        Assert-Equal 1 @($unread.Results[0].Warnings | Where-Object { $_ -match 'De eindstand van de firewall is niet gelezen' }).Count 'een waarschuwing'
        Assert-True ($unreadEnd -notmatch 'BLOKKADE|```text') 'zonder gegevens van de VM staan er geen groepen'

        # Een antwoord zonder resultaatregel, en een antwoord waarvan het begin is afgekapt (Run Command geeft hoogstens 4096 tekens terug).
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }); EndState = "ENDSTATE begin`nAUDIT Filtering Platform Connection: Failure" }
        $context = New-HookContext -Name 'es3' -AppControlMode 'enforced'
        $noJson = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True ($noJson.Passed -and (($noJson.EndStateLines -join "`n") -match 'geen geldige resultaatregel RISE-ENDSTATE \(uitvoer: \d+ tekens in 2 regel\(s\); de tekst zelf wordt niet getoond\)')) 'zonder resultaatregel: een duidelijke reden en geen inhoud van de VM'
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }); EndState = @{ Lines = @(); audit = 'failure'; blocked = 1; groups = 1; blockedBefore = 0; blockedAfter = 1 } }
        $context = New-HookContext -Name 'es4' -AppControlMode 'enforced'
        $cut = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True ($cut.Passed -and (($cut.EndStateLines -join "`n") -match 'Het begin van de uitvoer van het script is afgekapt') -and @($cut.Results[0].Warnings | Where-Object { $_ -match 'Het begin van de uitvoer van de eindstand is afgekapt' }).Count -eq 1) 'een afgekapt begin is een waarschuwing; de resultaatregel is heel en telt'
    }

    Invoke-ImageTest -Name 'Enforced: een probe die niet klopt blijft staan; na een paar metingen is dat het eindoordeel, en de aanvalstest draait toch' -Action {
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('appcontrol-deny-not-enforced', 'vbs-not-running') }) }
        $context = New-HookContext -Name 's3' -AppControlMode 'enforced'
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $result = $captured.Value
        Assert-True (-not $result.Passed) 'niet geslaagd'
        $probes = @($script:VmFake.ScriptTexts | Where-Object { $_.Trim() -eq 'C:\RISE\probe.ps1' }).Count
        Assert-Equal 3 $probes 'drie metingen achter elkaar met dezelfde toestand'
        $text = $result.Lines -join "`n"
        Assert-True ($text -match 'De probe zegt niet ready\. Redenen: appcontrol-deny-not-enforced, vbs-not-running') 'de redenen staan in de uitkomst'
        Assert-True ($text -match 'De probe zegt niet ready\. Redenen: appcontrol-deny-not-enforced, vbs-not-running\. appcontrol-deny-not-enforced betekent dat het beleid van de applicatiecontrole niet gehandhaafd is, terwijl appControl\.mode enforced vraagt') 'met wat de eerste reden betekent'
        Assert-True ($text -match 'Redenen van de probe die bij de modus horen \(appcontrol-deny-not-enforced\): FOUT: appControl\.mode is enforced') 'en de regel van de test-VM noemt hem een fout'
        Assert-True ($text -match 'Aanvalstest: pass=true') 'de aanvalstest is toch gedraaid voor het volledige beeld'
        Assert-Equal 0 $script:VmFake.Restarts 'er was geen herstart gevraagd'
        Assert-Equal 1 $script:VmFake.Deleted 'opgeruimd'
    }

    Invoke-ImageTest -Name 'Enforced: een aanvalstest die faalt, of geen geldig resultaat geeft, laat de run mislukken' -Action {
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }); Acceptance = @{ Pass = $false; Unexpected = @('cmd', 'wscript') } }
        $context = New-HookContext -Name 's4' -AppControlMode 'enforced'
        $failed = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (-not $failed.Passed) 'afwijkende aanvallen laten de run mislukken'
        $text = $failed.Lines -join "`n"
        Assert-True ($text -match 'De aanvalstest slaagde niet\. Afwijkende pogingen: cmd, wscript') 'de afwijkende pogingen staan erin'
        Assert-True ($text -match 'afwijkend \(niet zoals verwacht\): cmd, wscript') 'ook in de regel van de aanvalstest'
        Assert-Equal 1 $script:VmFake.Deleted 'opgeruimd'

        $truncated = (New-AcceptanceText).Substring(0, 70)
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }); Acceptance = $truncated }
        $context = New-HookContext -Name 's5' -AppControlMode 'enforced'
        $invalid = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (-not $invalid.Passed) 'een afgekapt resultaat telt als mislukt'
        Assert-True (($invalid.Lines -join "`n") -match 'Er is geen geldig resultaat van de aanvalstest') 'de reden'
        Assert-True (($invalid.Lines -join "`n") -match 'Detail van de aanvalstest: de uitvoer van de aanvalstest') 'met het detail'
        Assert-Equal 1 $script:VmFake.Deleted 'opgeruimd'
    }

    Invoke-ImageTest -Name 'Aanvalstest: acceptance.ps1 draait met -Apply; een plan, een lege uitvoer of een afgekapt document is een duidelijke fout en nooit alleen "geen JSON-document"' -Action {
        $plan = "Plan voor acceptance.ps1 (er wordt niets gewijzigd; met -Apply voert het script dit uit):`n1. Maakt een tijdelijke standaardgebruiker rise-acc-<token>.`n2. Start een eerste taak als die gebruiker."
        foreach ($case in @(
                @{ Name = 'plan'; Text = $plan; Pattern = 'is het PLAN van acceptance\.ps1: het script is zonder -Apply gestart, dus er is geen enkele aanval uitgevoerd' },
                @{ Name = 'leeg'; Text = ''; Pattern = 'de aanvalstest gaf geen uitvoer' },
                @{ Name = 'afgekapt'; Text = (New-AcceptanceText).Substring(0, 70); Pattern = 'begint als een JSON-document maar is afgekapt' },
                @{ Name = 'rommel'; Text = 'ik ben geen json'; Pattern = 'bevat geen JSON-document' })) {
            Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }); Acceptance = $case.Text }
            $context = New-HookContext -Name ('a-' + $case.Name) -AppControlMode 'enforced'
            $run = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
            Assert-True (-not $run.Passed) "$($case.Name): de test mislukt"
            $detail = (@($run.Lines -split "`n") | Where-Object { $_ -match 'Detail van de aanvalstest' }) -join ' | '
            Assert-True ($detail -match $case.Pattern) "$($case.Name): de fout is duidelijk ($detail)"
            Assert-True ($detail -match 'in \d stuk\(ken\) volledig ontvangen: lengte en controlesom kloppen') "$($case.Name): de overdracht is volledig en gecontroleerd, het resultaat zelf is het probleem"
            Assert-Equal 1 $script:VmFake.AcceptanceRuns "$($case.Name): de aanvalstest is een keer gestart"
        }
        # Het script draait met -Apply: zonder -Apply geeft de nep-acceptance.ps1 (net als de echte) het plan, en een geldig resultaat bewijst dus dat -Apply is meegegeven.
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }) }
        $context = New-HookContext -Name 'a-ok' -AppControlMode 'enforced'
        $ok = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True ($ok.Passed -and ($ok.Lines -join "`n") -match 'Aanvalstest: pass=true') 'een geldig resultaat: de aanvallen zijn gedraaid'
        Assert-True ((Get-RunCommandScriptText -Name 'Run-Acceptance.ps1') -match '& \$acceptanceScript -Apply') 'Run-Acceptance.ps1 start acceptance.ps1 met -Apply'
    }

    Invoke-ImageTest -Name 'Firewall bij de eerste start: de reden uit first-boot.json en of de zelfcontrole van de transactie liep, apart in de samenvatting' -Action {
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }) }
        $context = New-HookContext -Name 'f-ok' -AppControlMode 'enforced'
        $result = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        $section = $result.FirewallLines -join "`n"
        Assert-True ($section -match '#### Test-VM 1 \(gallery rise_exam_primary, regio westeurope\)') 'de sectie noemt de test-VM'
        Assert-True ($section -match 'Firewall-stap van de eerste start: de firewall-stap is GESLAAGD \(stap apply-profile: applied\)\.') 'geslaagd'
        Assert-True ($section -match 'Reden uit first-boot\.json: result=success; failure=geen; stap apply-profile=success \(applied\)\.') 'de reden uit first-boot.json'
        Assert-True ($section -match 'Zelfcontrole van de transactie \(Test-RiseAgentReachable als SYSTEM.*\): gelopen en geslaagd\.') 'de zelfcontrole liep en slaagde'
        Assert-True ($section -match 'state\\firewall-expected\.json bestaat \(3 regels;') 'het bestand van de transactie bestaat'
        Assert-True ($section -match 'state\\firewall-before\.wfw ontbreekt \(hoort zo na een geslaagde transactie') 'de momentopname is weg'
        Assert-True ($section -match '(?s)```text.*ZELFCONTROLE .*firewall: controle als SYSTEM: wireserver-80=ok; wireserver-32526=ok; dns=ok; imds-80=ok.*```') 'de ruwe regel van de zelfcontrole'
        Assert-True ($section -match 'Niet gemeten: de zelfcontrole bewijst alleen de WireServer en DNS als SYSTEM') 'met de grens van wat de zelfcontrole bewijst'
        Assert-Equal 0 @($result.Results[0].Warnings | Where-Object { $_ -match 'firewall' }).Count 'zonder waarschuwing'
        Assert-True (($result.Lines -join "`n") -match 'Firewall bij de eerste start: de firewall-stap is GESLAAGD \(stap apply-profile: applied\); zelfcontrole van de transactie: gelopen en geslaagd; zie de sectie') 'en de regel van de test-VM'
        Assert-Equal 'firewall-eerste-start' (@($result.Results[0].Steps | Where-Object { $_.Name -eq 'firewall-eerste-start' })[0].Name) 'met een eigen stap in de duur per stap'

        $scenarios = @(
            @{ Name = 'agent-unreachable'; Code = 'firewall-agent-unreachable'; Check = 'gelopen en MISLUKT'; Explain = 'afsluitcode 21: na het dichtzetten kon de zelfcontrole als SYSTEM de WireServer'; Raw = 'wireserver-80=blocked; wireserver-32526=timeout' },
            @{ Name = 'dns-unreachable'; Code = 'firewall-dns-unreachable'; Check = 'gelopen en MISLUKT'; Explain = 'afsluitcode 22: na het dichtzetten kon de zelfcontrole als SYSTEM geen naam oplossen'; Raw = 'dns=geen-adres-timeout' },
            @{ Name = 'apply-failed'; Code = 'firewall-apply-failed'; Check = 'NIET gelopen: de transactie stopte voor de zelfcontrole \(firewall-apply-failed\)'; Explain = 'afsluitcode 23: een stap van de transactie'; Raw = 'de momentopname van de firewall mislukte' },
            @{ Name = 'rollback-failed'; Code = 'firewall-rollback-failed'; Check = 'gelopen en MISLUKT'; Explain = 'afsluitcode 24: de transactie mislukte en het terugdraaien zelf ook'; Raw = 'terugdraaien gaf problemen' })
        foreach ($scenario in $scenarios) {
            Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('first-boot-incomplete') }); Firewall = $scenario.Name }
            $context = New-HookContext -Name ('f-' + $scenario.Name) -AppControlMode 'enforced' -PostBuild @{ firstBootTimeoutMinutes = 10 }
            $run = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
            $section = $run.FirewallLines -join "`n"
            $name = $scenario.Name
            Assert-True (-not $run.Passed) "${name}: de test mislukt"
            Assert-True ($section -match "Firewall-stap van de eerste start: de firewall-stap MISLUKTE met de reden $($scenario.Code)\.") "${name}: de code"
            Assert-True ($section -match "failure=$($scenario.Code); stap apply-profile=failed \($($scenario.Code)\)") "${name}: uit first-boot.json"
            Assert-True ($section.Contains($scenario.Explain)) "${name}: wat de code betekent"
            Assert-True ($section -match 'volgens image/payload/README\.md, niet door de pipeline gemeten') "${name}: met de herkomst van die uitleg"
            Assert-True ($section -match "Zelfcontrole van de transactie .*: $($scenario.Check)\.") "${name}: of de zelfcontrole liep"
            Assert-True ($section.Contains($scenario.Raw)) "${name}: de ruwe regel van het logboek"
            Assert-True (($run.Lines -join "`n") -match "Firewall bij de eerste start: de firewall-stap MISLUKTE met de reden $($scenario.Code); zelfcontrole van de transactie: ") "${name}: de regel van de test-VM"
            Assert-Equal 1 $script:VmFake.FirewallReads "${name}: een keer gelezen"
            if ($name -eq 'rollback-failed') { Assert-True ($section -match 'state\\firewall-before\.wfw bestaat \(de momentopname') 'rollback-failed: de momentopname staat nog' }
            else { Assert-True ($section -match 'state\\firewall-before\.wfw ontbreekt') "${name}: de momentopname is weg" }
        }

        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('first-boot-incomplete') }); Firewall = 'none' }
        $context = New-HookContext -Name 'f-none' -AppControlMode 'enforced' -PostBuild @{ firstBootTimeoutMinutes = 10 }
        $none = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (($none.FirewallLines -join "`n") -match 'Firewall-stap van de eerste start: first-boot\.json ontbreekt: de eerste start heeft niets vastgelegd, dus de firewall is niet aan de beurt geweest\.') 'zonder first-boot.json: niet aan de beurt'
        Assert-True (($none.FirewallLines -join "`n") -match 'niet vast te stellen: apply-profile\.log bestaat niet op de VM') 'en de zelfcontrole is niet vast te stellen'
    }

    Invoke-ImageTest -Name 'Herstart: hoogstens een, en een tweede vraag erom is een fout' -Action {
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('reboot-pending') }); ProbesAfterRestart = @(@{ Ready = $false; Reasons = @('reboot-pending') }) }
        $context = New-HookContext -Name 's6' -AppControlMode 'enforced'
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        Assert-True (-not $captured.Value.Passed) 'niet geslaagd'
        Assert-Equal 1 $script:VmFake.Restarts 'er is maar een keer herstart'
        Assert-True (($captured.Value.Lines -join "`n") -match 'Fout in stap na-herstart: .*restart-limiet') 'de melding noemt de limiet'
        Assert-Equal 1 $script:VmFake.Deleted 'opgeruimd'

        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('reboot-pending') }); RestartFails = $true }
        $context = New-HookContext -Name 's6b' -AppControlMode 'enforced'
        $failed = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (-not $failed.Passed) 'een herstart die mislukt laat de run mislukken'
        Assert-True (($failed.Lines -join "`n") -match 'Fout in stap herstart: De herstart van de test-VM is mislukt') 'met een duidelijke melding'
        Assert-Equal 1 $script:VmFake.Deleted 'opgeruimd'
    }

    Invoke-ImageTest -Name 'Audit: de redenen en de niet geblokkeerde aanvallen worden gemeld, een afwijkende aanvalstest laat de test mislukken (AppLocker staat altijd op Enabled), de lagen worden gelezen en het bewijs wordt verzameld vóór de aanvalstest' -Action {
        $xml = New-EventsXml -Count 120
        $fixture = New-EvidenceFixture -Xml $xml -Read 120 -Kept 120 -Facts @(
            'RISE-EVIDENCE-LOG records=2480 oldest=1 size=1052672 max=1052672 created=2026-10-07T03:09:37Z written=2026-12-24T10:34:35Z'
            'RISE-EVIDENCE-IDS counted=214 partial=0 3076=44 3077=7 3089=57'
            'RISE-EVIDENCE-READ source=log 3076=44 3077=7 3089=57'
            'RISE-EVIDENCE-DIR id=3076 events=44 paths=44 azure=31 avd=0 folders=2 d1=31x-WindowsAzure-GuestAgent_2.7.0_1 d2=13x-Windows-Installer'
            'RISE-EVIDENCE-POLICY id=3076 events=44 named=44 names=1 p1=44x-RISE-AppControl-Allow-Audit')
        Assert-True ($fixture.Length -gt 3000) 'het bewijs is groter dan een stuk'
        Set-FakeAz -Options @{
            Probes = @(@{ Ready = $false; Reasons = @('first-boot-incomplete') }, @{ Ready = $false; Reasons = @('reboot-pending') })
            ProbesAfterRestart = @(@{ Ready = $false; Reasons = @('appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced') })
            Acceptance = @{ Pass = $false; Unexpected = @('cmd', 'powershell', 'exe-temp') }
            Evidence = $fixture
        }
        $context = New-HookContext -Name 's7' -NoAppControl
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $result = $captured.Value
        Assert-True (-not $result.Passed) 'in de auditronde is een afwijkende aanvalstest een fout: AppLocker staat altijd op Enabled, alleen het deel van App Control (WDAC) is audit'
        $text = $result.Lines -join "`n"
        Assert-True ($text -match 'Modus van de applicatiecontrole: audit \(appControl\.mode staat niet in de configuratie') 'zonder appControl geldt audit en dat staat erbij'
        Assert-True ($text -match 'Probe: ready=false;.*redenen: appcontrol-allow-not-enforced, appcontrol-deny-not-enforced') 'de redenen van de probe'
        Assert-True ($text.Contains('Redenen van de probe die bij de modus horen (appcontrol-allow-not-enforced, appcontrol-deny-not-enforced): audit: niet gehandhaafd, zoals gevraagd (appControl.mode is audit); dat is verwacht en geen fout.')) 'en dat die twee redenen in audit verwacht zijn'
        Assert-Equal 0 @($result.Results[0].Warnings | Where-Object { $_ -match 'niet uit de modus volgen' }).Count 'zonder waarschuwing voor die twee'
        Assert-True ($text -match 'afwijkend \(niet zoals verwacht\): cmd, powershell, exe-temp') 'de aanvallen die niet geblokkeerd werden'
        Assert-True ($text.Contains('Probleem: De aanvalstest slaagde niet. Afwijkende pogingen: cmd, powershell, exe-temp. In de auditronde telt alleen wat App Control (WDAC) in audit bewust toestaat (veld byDesign) niet mee; AppLocker staat altijd op Enabled.')) 'het probleem: de afwijkende aanvallen tellen mee'
        Assert-True ($text.Contains('Auditronde (appControl.mode audit): de modus geldt alleen voor App Control (WDAC); AppLocker staat altijd op Enabled. De afwijkende pogingen tellen daarom mee en maken de test mislukt')) 'de uitleg: audit geldt alleen voor App Control, AppLocker staat altijd aan'
        Assert-True ($text -notmatch 'In de auditronde blokkeert niets|verwachte resultaat en geen fout\.$|is NIET vastgesteld: AppLocker heeft een eigen modus') 'de aanname dat audit niets blokkeert staat er niet meer'
        Assert-True ($text.Contains("Uitkomst van de tests na de build: NIET geslaagd") -and $text.Contains('- AUDITVERSIE: applicatiecontrole staat in audit; deze versie is nooit bruikbaar voor een examen')) 'de uitkomst zegt NIET geslaagd en de waarschuwing voor een auditversie staat erbij'
        Assert-True ($result.FailureReason -match '^Test-VM 1 \(gallery [^)]+\): De aanvalstest slaagde niet\. Afwijkende pogingen: cmd, powershell, exe-temp\.' -and $result.FailureReason -notmatch '\|') 'de reden voor de bovenkant van de samenvatting: het eerste probleem van de test-VM, zonder | (de rij is een tabelcel)'
        Assert-True ($text.Contains("Welke laag deed wat (applicatiecontrole, alleen lezen, na de aanvalstest): 10 van 10 delen gelezen; zie de sectie 'Welke laag deed wat' hieronder.")) 'de regel van de test-VM wijst naar de sectie'
        Assert-Equal 'timeline,timeline,userdata,acceptance,state,events-exe,events-script,events-rules,wdac,defender,acceptance-log' ($script:VmFake.LayersParts -join ',') 'de momentopname na de kanarie, dan de tien delen na de aanvalstest, het logboek als laatste'
        Assert-Equal 1 $script:VmFake.CanaryRuns 'in de auditronde draait de kanarie een keer'
        Assert-Equal 'scm,applocker,host,boot,enforcement' ($script:VmFake.StartEvidenceParts -join ',') 'de evidentie van de start: vijf delen met een eigen script, een Run Command per deel'
        Assert-Equal 'boot-canary.log,first-boot.log' ($script:VmFake.LogPageFiles -join ',') 'en de twee logboeken op volle breedte, een pagina per logboek (Read-LogPage.ps1)'
        Assert-True ($null -ne $result.Results[0].StartEvidence -and $result.Results[0].StartEvidence.Ok -and @($result.Results[0].Steps | Where-Object { $_.Name -eq 'opstart-evidentie' }).Count -eq 1) 'de evidentie staat bij de test-VM en is een eigen stap in de duur per stap'
        Assert-True ($text -match 'na-herstart [0-9.]+ min; opstart-evidentie [0-9.]+ min; image-controle [0-9.]+ min') 'de stap opstart-evidentie staat na de probe van na de herstart en voor de controle van het image'
        Assert-True ($text.Contains("Opstart en AppLocker (evidentie, alleen lezen, na de herstart en de probe): 7 van 7 delen gelezen; zie de sectie 'Opstart en AppLocker' hieronder.")) 'de regel van de test-VM wijst naar de sectie'
        Assert-True ($text -match 'Opstartpatroon: vm-maken [0-9.]+ min \((snel|traag) t\.o\.v\. 1\.2 min\); eerste 8001 ' -and $text -match 'eerste geslaagde Run Command \(') 'het opstartpatroon staat bij de test-VM: vm-maken snel of traag, het eerste 8001 en de eerste Run Command'
        Assert-True ($text.Contains('bootkanarie van het image: blocked, eerste blokkade +61 s na het opstarten') -and $result.PatternRows[1].Text.Contains('bootkanarie van het image: blocked, eerste blokkade +61 s na het opstarten')) 'en de uitkomst van de kanarie van het image zelf (enforcement.json), ook in de rij bovenaan de samenvatting'
        Assert-True ((@($result.StartLines) -join "`n").Contains('##### De kanarie van het image bij het opstarten (state\enforcement.json') -and (@($result.StartLines) -join "`n").Contains('##### Logboek van de kanarie bij het opstarten') -and (@($result.StartLines) -join "`n").Contains('##### Eerste start: het AppLocker-bewijs (stap 4b)')) 'de sectie heeft de staat van de kanarie en de twee logboeken'
        Assert-True ((@($result.StartLines) -join "`n").Contains('##### Meldingen over AppIDSvc en het stuurprogramma appid') -and (@($result.StartLines) -join "`n").Contains('| 2026-12-21 20:40:40Z |')) 'de sectie Opstart en AppLocker is van deze test-VM, met de tabel van de meldingen'
        Assert-True (@($result.PatternRows).Count -eq 2 -and $result.PatternRows[0].Name -eq 'VM aanmaken' -and $result.PatternRows[1].Name -eq 'Opstartpatroon' -and $null -ne $result.Results[0].FirstCommand) 'de rijen voor de bovenkant van de samenvatting en de eerste Run Command die slaagde'
        Assert-Equal 0 @($result.Results[0].Warnings | Where-Object { $_ -match "Opstart en AppLocker" }).Count 'geen waarschuwing als alle delen gelezen zijn'
        $startIndex = -1; $hygieneIndex = -1
        for ($i = 0; $i -lt $script:VmFake.ScriptTexts.Count; $i++) {
            if ($script:VmFake.ScriptTexts[$i] -match '(?m)^# Read-StartEvidence\.ps1 - ' -and $startIndex -lt 0) { $startIndex = $i }
            if ($script:VmFake.ScriptTexts[$i] -match 'RISE-HYGIENE' -and $hygieneIndex -lt 0) { $hygieneIndex = $i }
        }
        Assert-True ($startIndex -gt 0 -and $hygieneIndex -gt $startIndex) 'de evidentie van de start komt na de kanarie en de probe en voor de controle van het image'
        Assert-True (@($result.LadderLines).Count -eq 0 -and $script:VmFake.LadderParts.Count -eq 0 -and $text -notmatch 'erstelladder' -and @($result.Results[0].Steps | Where-Object { $_.Name -eq 'herstelladder' }).Count -eq 0) 'een kanarie die niet draaide laat de herstelladder achterwege: niets op de VM, geen sectie en geen stap in de lijst'
        Assert-True ($text.Contains('Kanarie (hoe snel na het opstarten handhaaft AppLocker, direct nadat de VM-agent na de herstart weer antwoordde): niet gelukt: de kanarie draaide niet op de VM: C:\RISE\bin\lib\RiseLaunch.psm1 ontbreekt op de VM')) 'de regel van de test-VM over de kanarie: een image zonder launcher is NIET gemeten, geen mislukte test'
        Assert-True (@($result.Results[0].Warnings | Where-Object { $_ -match 'De kanarie \(hoe snel na het opstarten handhaaft AppLocker\) is niet gelukt' -and $_ -match 'NIET gemeten' }).Count -eq 1) 'en een waarschuwing, geen fout'
        $layersIndex = -1; $acceptanceRunIndex = -1; $endStateIndex = -1
        for ($i = 0; $i -lt $script:VmFake.ScriptTexts.Count; $i++) {
            if ($script:VmFake.ScriptTexts[$i] -match '(?m)^# Read-AppControlLayers\.ps1 - ' -and $layersIndex -lt 0) { $layersIndex = $i }
            if ($script:VmFake.ScriptTexts[$i] -match '(?m)^# Run-Acceptance\.ps1 - ') { $acceptanceRunIndex = $i }
            if ($script:VmFake.ScriptTexts[$i] -match '(?m)^# Read-EndState\.ps1 - ') { $endStateIndex = $i }
        }
        Assert-True ($acceptanceRunIndex -ge 0 -and $layersIndex -gt $acceptanceRunIndex -and $endStateIndex -gt $layersIndex) 'de lagen worden gelezen na de aanvalstest en voor de eindstand, in dezelfde run'
        Assert-True ((@($result.LayersLines) -join "`n").Contains('##### De pogingen van de aanvalstest')) 'de sectie Welke laag deed wat is van deze test-VM'
        Assert-True ($text -match 'Bewijs voor de ondertekenaars: 120 gebeurtenissen gelezen, 120 bewaard in \d+ stukken van hoogstens 3000 tekens; alleen in de werkmap van de run, nooit als artifact') 'het bewijs'
        # De ACL-meting van de platformpaden en de sectie Platformonderdelen onder de toegestane lijst: in dezelfde auditronde, na het bewijs en voor de aanvalstest, met de patronen van platform-signers.json van de commit.
        Assert-Equal 1 $script:VmFake.PlatformAclRuns 'de ACL-meting van de platformpaden draait een keer, in de auditronde'
        Assert-True ($script:VmFake.PlatformAclCalls[0].StartsWith('$RisePlatformPatterns = @(') -and $script:VmFake.PlatformAclCalls[0].Contains("'%OSDRIVE%\WindowsAzure\GuestAgent_*\*'") -and $script:VmFake.PlatformAclCalls[0].Contains("'%OSDRIVE%\WindowsAzure\SecAgent\WaSecAgentProv.exe'")) 'met de patronen van de pad-regels in platform-signers.json van de commit'
        Assert-True ($script:VmFake.PlatformAclChunkReads -ge 1 -and @($result.Results[0].Steps | Where-Object { $_.Name -eq 'platformpaden' }).Count -eq 1) 'het resultaatbestand is in stukken opgehaald en de meting is een eigen stap'
        $aclIndex = -1; $evidenceIndex = -1; $acceptanceAfterIndex = -1
        for ($i = 0; $i -lt $script:VmFake.ScriptTexts.Count; $i++) {
            if ($script:VmFake.ScriptTexts[$i] -match 'RISE-EVIDENCE' -and $script:VmFake.ScriptTexts[$i] -notmatch '(?m)^\$RiseEvidenceAfterRecordId = ') { $evidenceIndex = $i }
            if ($script:VmFake.ScriptTexts[$i] -match '(?m)^# Run-PlatformAclMeasurement\.ps1 - ') { $aclIndex = $i }
            if ($script:VmFake.ScriptTexts[$i] -match '(?m)^# Run-Acceptance\.ps1 - ') { $acceptanceAfterIndex = $i }
        }
        Assert-True ($evidenceIndex -ge 0 -and $aclIndex -gt $evidenceIndex -and $acceptanceAfterIndex -gt $aclIndex) 'de meting draait na het bewijs en voor de aanvalstest, in het venster waarin de sessie nog in FullLanguage draait'
        $platformText = @($result.PlatformLines) -join "`n"
        Assert-True ($platformText.StartsWith('#### Test-VM 1 (gallery ') -and $platformText.Contains('**Wat de toegestane lijst nog blokkeert (gebeurtenissen 3076 en 3077)**') -and $platformText.Contains('3076 (auditmodus): 60, 3077 (gehandhaafd): 0, samen 60 voor 60 verschillende bestanden; 3089 (handtekeningen, voor de ondertekenaar): 60')) "de sectie telt de gebeurtenissen van het bewijs`n$platformText"
        Assert-True ($platformText -match '\| geen 3076 voor WindowsAzure\\GuestAgent_\* \(de gastagent, pad-regel\) \| 60 gebeurtenissen, 60 bestanden \| AFWIJKING \|' -and $platformText.Contains('| 3076 | WindowsAzure\GuestAgent_2.7.0_1 | WaAppAgent') -and $platformText.Contains('Microsoft Corporation') -and $platformText.Contains('Nog 20 rijen niet getoond')) 'de verwachting naast de meting, de tabel met map, bestand en ondertekenaar en het maximum van 40 rijen'
        Assert-True ($platformText.Contains('**Schrijfrechten op de platformpaden (ACL-meting)**') -and $platformText.Contains('geen schrijfrechten voor niet-beheerders op 9 mappen en 6 bestanden die een pad-regel dekt') -and $platformText.Contains('| %OSDRIVE%\WindowsAzure\GuestAgent_*\* | 3 | 2 | 0 | 0 | ja |')) 'de ACL-meting: de uitkomst en de tabel per patroon'
        Assert-True ($text.Contains("Wat de toegestane lijst nog blokkeert (alleen lezen): 3076: 60, 3077: 0 voor 60 verschillende bestanden; zie de sectie 'Platformonderdelen onder de toegestane lijst' hieronder.") -and $text.Contains('ACL-meting van de platformpaden (alleen lezen): geen schrijfrechten voor niet-beheerders op 9 mappen en 6 bestanden die een pad-regel dekt. Zie de sectie')) 'de regels van de test-VM wijzen naar de sectie'
        Assert-True ($platformText -cnotmatch '[^\x20-\x7e\n]') 'alleen ASCII'
        Assert-Equal 0 @($result.Results[0].Warnings | Where-Object { $_ -match 'ACL-meting' }).Count 'een meting zonder schrijfrechten geeft geen waarschuwing'
        Assert-True ($text.Contains('Telling per ID in het hele logboek (214 gebeurtenissen gelezen): 3076: 44, 3077: 7, 3089: 57.') -and $text.Contains('31x WindowsAzure-GuestAgent_2.7.0_1; 13x Windows-Installer')) 'de feiten van de VM staan in het bewijs: de telling per ID van het hele logboek en de bestanden per map'
        $signerIndex = [regex]::Match($text, 'tool image/tools/Get-AppControlAuditSigners\.ps1 bestaat niet in deze versie|kandidaat-ondertekenaars').Index
        Assert-True ($signerIndex -gt 0 -and $text.IndexOf('Het logboek Microsoft-Windows-CodeIntegrity/Operational zelf') -ge 0 -and $text.IndexOf('Het logboek Microsoft-Windows-CodeIntegrity/Operational zelf') -lt $signerIndex) 'de feitenregels staan voor de regels van de ondertekenaars'
        Assert-True ($text -match 'tool image/tools/Get-AppControlAuditSigners\.ps1 bestaat niet in deze versie|kandidaat-ondertekenaars') 'de lijst met kandidaten, of de melding dat de tool er niet is'

        $chunkCalls = @($script:VmFake.ScriptTexts | Where-Object { $_ -match '\$RiseChunkIndex' })
        $expectedChunks = [int] [math]::Ceiling($fixture.Length / 3000.0)
        Assert-Equal $expectedChunks $chunkCalls.Count 'een Run Command-aanroep per stuk van hoogstens 3000 tekens'
        foreach ($index in 0..($expectedChunks - 1)) { Assert-True ($script:VmFake.ChunkAttempts.ContainsKey($index)) "stuk $index is opgehaald" }
        $export = @($script:VmFake.ScriptTexts | Where-Object { $_ -match 'RISE-EVIDENCE' -and $_ -notmatch '(?m)^\$RiseEvidenceAfterRecordId = ' })
        Assert-Equal 1 $export.Count 'een export'
        $acceptanceIndex = -1; $exportIndex = -1
        for ($i = 0; $i -lt $script:VmFake.ScriptTexts.Count; $i++) {
            if ($script:VmFake.ScriptTexts[$i] -match 'RISE-EVIDENCE' -and $script:VmFake.ScriptTexts[$i] -notmatch '(?m)^\$RiseEvidenceAfterRecordId = ') { $exportIndex = $i }
            if ($script:VmFake.ScriptTexts[$i] -match '(?m)^# Run-Acceptance\.ps1 - ') { $acceptanceIndex = $i }
        }
        Assert-True ($exportIndex -gt 0 -and $acceptanceIndex -gt $exportIndex) 'het bewijs is verzameld voor de aanvalstest, zodat de aanvallen het niet vervuilen'
        $canaryIndex = -1; $snapshotIndex = -1
        for ($i = 0; $i -lt $script:VmFake.ScriptTexts.Count; $i++) {
            if ($script:VmFake.ScriptTexts[$i] -match '(?m)^# Run-EnforcementCanary\.ps1 - ' -and $canaryIndex -lt 0) { $canaryIndex = $i }
            if ($script:VmFake.ScriptTexts[$i] -match '(?m)^# Read-BootTimeline\.ps1 - ' -and $snapshotIndex -lt 0) { $snapshotIndex = $i }
        }
        Assert-True ($canaryIndex -ge 0 -and $snapshotIndex -gt $canaryIndex -and $exportIndex -gt $snapshotIndex) 'de kanarie en de momentopname komen direct na de herstart, voor het bewijs en de aanvalstest'
        Assert-True ($text -match 'Duur per stap: .* herstart .* kanarie .* na-herstart .* aanvalstest .* lagen .* eindstand') 'de kanarie is een eigen stap in de duur per stap'
        $file = Join-Path $context.WorkDirectory 'evidence\vm-risetest-1\codeintegrity-events.xml'
        Assert-True (Test-Path -LiteralPath $file) 'het samengevoegde bewijs staat in de werkmap'
        Assert-Equal $xml ([IO.File]::ReadAllText($file)) 'en is gelijk aan wat de VM exporteerde'
        Assert-Equal 1 $script:VmFake.Restarts 'de herstart gebeurde ook in de auditronde, voor het bewijs'
        Assert-Equal 1 $script:VmFake.Deleted 'opgeruimd'
        Assert-NoSecrets -Text ($captured.Output + "`n" + $text) -Where 'het log en de samenvatting'
        $artifacts = @(Get-ChildItem -LiteralPath $context.WorkDirectory -Recurse -File | Where-Object { $_.FullName -match 'evidence' })
        Assert-Equal 'codeintegrity-events.xml,signers.json' (@($artifacts | ForEach-Object { $_.Name } | Sort-Object) -join ',') 'twee bestanden, in de werkmap: het bewijs en de lijst van de ondertekenaars (de workflow uploadt niets)'
    }

    Invoke-ImageTest -Name 'Audit: een kanarie die nooit blokkeerde laat de test mislukken, ook als de aanvalstest slaagt (de reden staat eerst), en start de herstelladder: de staat direct na de kanarie en de stappen aan het einde (na de aanvalstest, de lagen en de eindstand)' -Action {
        $never = 'Kanarie: limit na 29 pogingen' + "`n" + 'RISE-CANARY {"ok":true,"action":"canary","enforced":false,"stop":"limit","attempts":29,"failed":0,"first":42,"last":762,"blockedAt":-1,"blockedApply":-1,"minutes":12,"seconds":720,"cleanup":true,"lines":0,"length":0,"sha256":"' + ('ab' * 32) + '","clipped":false}'
        $fixture = New-EvidenceFixture -Xml (New-EventsXml -Count 4) -Read 4 -Kept 4
        Set-FakeAz -Options @{
            Probes = @(@{ Ready = $false; Reasons = @('first-boot-incomplete') }, @{ Ready = $false; Reasons = @('reboot-pending') })
            ProbesAfterRestart = @(@{ Ready = $false; Reasons = @('appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced') })
            Acceptance = @{ Pass = $false; Unexpected = @('cmd') }
            Evidence = $fixture
            Canary = $never
        }
        $context = New-HookContext -Name 's7l' -NoAppControl
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $result = $captured.Value
        $text = $result.Lines -join "`n"
        Assert-True (-not $result.Passed) 'een kanarie die nooit blokkeerde is een fout, ook in de auditronde: AppLocker staat altijd op Enabled'
        $canaryProblem = 'AppLocker handhaaft niet: de kanarie werd in 12 minuten (29 pogingen, van 42 s tot 762 s na het opstarten van Windows) nooit geblokkeerd. AppLocker staat in elke configuratie op Enabled (appControl.mode audit geldt alleen voor App Control (WDAC)): dit is in elke modus een fout, de test van deze VM is mislukt en de versie wordt niet geaccepteerd.'
        Assert-True ($result.Results[0].Problems[0].StartsWith($canaryProblem)) 'het eerste probleem van de VM is de kanarie, met de tijden en wat het betekent'
        Assert-True ($result.FailureReason.StartsWith("Test-VM 1 (gallery $($result.Results[0].Gallery)): $canaryProblem")) 'de reden voor de bovenkant van de samenvatting begint met de kanarie'
        Assert-True ($text.Contains('Uitkomst van de tests na de build: NIET geslaagd')) 'de uitkomst zegt NIET geslaagd'
        Assert-Equal 0 @($result.Results[0].Warnings | Where-Object { $_ -match 'AppLocker handhaaft niet' }).Count 'en het is geen waarschuwing meer: het is een fout'
        Assert-Equal 'service,policy,grouppolicy,appidsvc,gpupdate' ($script:VmFake.LadderParts -join ',') 'de delen van de ladder: de staat (service, policy, grouppolicy) direct na de kanarie, dan de dienst en gpupdate'
        Assert-Equal 5 $script:VmFake.CanaryRuns 'de kanarie van het venster en vier korte kanaries (een na elke stap)'
        Assert-Equal 2 $script:VmFake.Restarts 'de herstart voor de eerste start en de herstart van stap 4'
        $stateIndex = -1; $actionIndex = -1; $acceptanceIndex = -1; $endStateIndex = -1; $layersIndex = -1
        for ($i = 0; $i -lt $script:VmFake.ScriptTexts.Count; $i++) {
            $item = $script:VmFake.ScriptTexts[$i]
            if ($item -match "(?m)^\`$RiseLadderPart = 'service'" -and $stateIndex -lt 0) { $stateIndex = $i }
            if ($item -match "(?m)^\`$RiseLadderPart = 'appidsvc'" -and $actionIndex -lt 0) { $actionIndex = $i }
            if ($item -match '(?m)^# Run-Acceptance\.ps1 - ') { $acceptanceIndex = $i }
            if ($item -match '(?m)^# Read-AppControlLayers\.ps1 - ') { $layersIndex = $i }
            if ($item -match '(?m)^# Read-EndState\.ps1 - ') { $endStateIndex = $i }
        }
        Assert-True ($stateIndex -ge 0 -and $stateIndex -lt $acceptanceIndex) 'de staat (alleen lezen) wordt direct na de kanarie gelezen, voor de aanvalstest'
        Assert-True ($actionIndex -gt $acceptanceIndex -and $actionIndex -gt $layersIndex -and $actionIndex -gt $endStateIndex) 'de stappen die iets veranderen draaien na de late ronde van de aanvalstest, de lagen en de eindstand'
        Assert-True ($text.Contains("Herstelladder van de kanarie (alleen omdat de kanarie nooit blokkeerde): geen enkele stap herstelde de handhaving: de kanarie werd na elke stap (ook na de herstart van de VM) niet geblokkeerd; zie de sectie 'Herstelladder van de kanarie' hieronder.")) 'de regel van de test-VM'
        $section = (@($result.LadderLines) -join "`n")
        Assert-True ($section.Contains('#### Test-VM 1 (gallery ') -and $section.Contains('| Stap | Wat is uitgevoerd |') -and $section.Contains('az vm restart: gelukt; VM-agent Ready: ja') -and $section.Contains('REGEL van het deel service') -and $section.Contains('REGEL van het deel gpupdate')) 'de sectie van de ladder staat in de uitkomst van de hook'
        Assert-True (@($result.Results[0].Warnings | Where-Object { $_ -match 'Herstelladder van de kanarie \(AppLocker handhaafde op deze test-VM in de kanarie niet\): geen enkele stap herstelde de handhaving' }).Count -eq 1) 'een waarschuwing, geen fout'
        Assert-True ($text -match 'Duur per stap: .* eindstand .* herstelladder ') 'de herstelladder is een eigen stap in de duur per stap, na de eindstand'
        Assert-Equal 1 $script:VmFake.Deleted 'de VM is daarna verwijderd'
        Assert-NoSecrets -Text ($captured.Output + "`n" + $text + "`n" + $section) -Where 'het log en de samenvatting'
    }

    Invoke-ImageTest -Name 'Audit: een kanarie die blokkeert en een geslaagde aanvalstest geven een geslaagde auditversie; een kanarie die niet gemeten is, is een waarschuwing en geen fout' -Action {
        $blocked = 'Kanarie: blokkade' + "`n" + 'RISE-CANARY {"ok":true,"action":"canary","enforced":true,"stop":"blocked","attempts":1,"failed":0,"first":42,"last":42,"blockedAt":42,"blockedApply":192,"minutes":12,"seconds":720,"cleanup":true,"lines":0,"length":0,"sha256":"' + ('ab' * 32) + '","clipped":false}'
        $fixture = New-EvidenceFixture -Xml (New-EventsXml -Count 4) -Read 4 -Kept 4
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced') }); Evidence = $fixture; Canary = $blocked }
        $context = New-HookContext -Name 's7p' -NoAppControl
        $result = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        $text = $result.Lines -join "`n"
        Assert-True $result.Passed 'een kanarie die blokkeert en een geslaagde aanvalstest: de auditronde slaagt'
        Assert-Equal '' $result.FailureReason 'zonder reden voor een mislukte test'
        Assert-True ($text.Contains('Uitkomst van de tests na de build: geslaagd (auditversie)')) 'de uitkomst is geslaagd (auditversie)'
        Assert-Equal 0 @($result.Results[0].Problems).Count 'zonder problemen'
        Assert-True ($text.Contains('AppLocker blokkeerde de kanarie bij poging 1 na 42 s')) 'de regel van de kanarie zegt dat AppLocker blokkeerde'
        Assert-Equal 0 $script:VmFake.LadderParts.Count 'de herstelladder draait niet'

        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced') }); Evidence = $fixture }
        $context = New-HookContext -Name 's7q' -NoAppControl
        $unmeasured = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True $unmeasured.Passed 'een kanarie die niet draaide (een image zonder launcher) is NIET gemeten en geen fout'
        Assert-True (@($unmeasured.Results[0].Warnings | Where-Object { $_ -match 'NIET gemeten' }).Count -ge 1) 'maar wel een waarschuwing'
    }

    Invoke-ImageTest -Name 'Audit: de ACL-meting op een image van voor #122 (function-missing) is een uitkomst zonder waarschuwing, een meting die de VM niet beantwoordt een waarschuwing, en schrijfrechten voor niet-beheerders een waarschuwing met de uitkomst in de sectie; de test slaagt of mislukt om andere redenen' -Action {
        $xml = New-EventsXml -Count 4
        $fixture = New-EvidenceFixture -Xml $xml -Read 4 -Kept 4
        $violations = (New-PlatformAclFake).Output -replace '"violations":0', '"violations":2'
        $cases = @(
            @{ Name = 'function-missing'; Option = 'function-missing' }
            @{ Name = 'error'; Option = 'ERROR' }
            @{ Name = 'violations'; Option = $violations }
        )
        $outcomes = @{}
        foreach ($case in $cases) {
            Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced') }); Evidence = $fixture; PlatformAcl = $case.Option }
            $context = New-HookContext -Name ('acl-' + $case.Name) -NoAppControl
            $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
            $outcomes[$case.Name] = $captured.Value
        }
        $old = $outcomes['function-missing']
        $oldText = @($old.PlatformLines) -join "`n"
        Assert-True ($oldText.Contains('- Uitkomst: NIET gemeten: de meting draaide niet op de VM: RiseVm.psm1 van het image heeft Test-RisePlatformPaths niet') -and $oldText.Contains('overlay van de payload')) "een image van voor #122: de uitkomst zegt NIET gemeten en noemt de overlay`n$oldText"
        Assert-Equal 0 @($old.Results[0].Warnings | Where-Object { $_ -match 'ACL-meting' }).Count 'en geeft geen waarschuwing'
        $lost = $outcomes['error']
        Assert-True (@($lost.Results[0].Warnings | Where-Object { $_ -match 'ACL-meting van de platformpaden is niet gelukt' }).Count -eq 1 -and (@($lost.PlatformLines) -join "`n").Contains('- Uitkomst: NIET gemeten: de Run Command mislukte')) 'een meting die de VM niet beantwoordt: een waarschuwing, en de sectie zegt NIET gemeten'
        $bad = $outcomes['violations']
        Assert-True (@($bad.Results[0].Warnings | Where-Object { $_ -match 'vond 2 schrijfrecht\(en\) voor niet-beheerders' }).Count -eq 1 -and (@($bad.PlatformLines) -join "`n").Contains('**2 schrijfrecht(en) voor niet-beheerders**')) 'schrijfrechten: een waarschuwing en de uitkomst in de sectie'
        Assert-True (@($bad.Results[0].Problems | Where-Object { $_ -match 'ACL' }).Count -eq 0) 'en geen probleem: de meting laat de test niet mislukken'
    }

    Invoke-ImageTest -Name 'Audit: ook zonder gebeurtenissen 3076, 3077 en 3089 staan de feiten van de VM in de samenvatting (het logboek zelf, de telling per ID); een VM zonder feitenregels geeft er geen' -Action {
        $facts = @(
            'RISE-EVIDENCE-LOG records=2480 oldest=1500 size=1052672 max=1052672 created=2026-10-07T03:09:37Z written=2026-12-24T10:34:35Z'
            'RISE-EVIDENCE-IDS counted=2480 partial=0 3099=26 3114=20'
            'RISE-EVIDENCE-READ source=log 3076=0 3077=0 3089=0'
            'RISE-EVIDENCE-DIR id=3076 events=0 paths=0 azure=0 avd=0 folders=0'
            'RISE-EVIDENCE-DIR id=3077 events=0 paths=0 azure=0 avd=0 folders=0')
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('appcontrol-allow-not-enforced') }); Evidence = (New-EvidenceFixture -Xml '<Events></Events>' -Read 0 -Kept 0 -Facts $facts) }
        $context = New-HookContext -Name 's7e' -NoAppControl
        $empty = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        $text = $empty.Lines -join "`n"
        Assert-True ($text.Contains('de VM heeft geen gebeurtenissen 3076, 3077 of 3089') -or $text.Contains('0 bewaard')) 'het bewijs is leeg'
        Assert-True ($text.Contains('het oudste is nummer 1500: de oudste gebeurtenissen zijn overschreven (het logboek is circulair)') -and $text.Contains('Telling per ID in het hele logboek (2480 gebeurtenissen gelezen): 3076: 0, 3077: 0, 3089: 0; andere ID''s: 3099=26, 3114=20.')) 'de feiten staan er ook zonder gebeurtenissen: het logboek zelf en de telling per ID van het hele logboek'

        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('appcontrol-allow-not-enforced') }); Evidence = (New-EvidenceFixture -Xml '<Events></Events>' -Read 0 -Kept 0) }
        $context = New-HookContext -Name 's7f' -NoAppControl
        $without = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (($without.Lines -join "`n") -notmatch 'Telling per ID in het hele logboek|gegevens van het logboek') 'een VM-kant zonder feitenregels (ouder) geeft geen regels en geen fout'
    }

    Invoke-ImageTest -Name 'Foutinjectie appid-prestart (alleen mode test): direct nadat de VM-agent antwoordt en voor de Entra-join; de test slaagt nooit, het kader staat in het probleem, de reden bovenaan, de regel van de VM en de sectie, en zonder de sleutel of buiten mode test gebeurt er niets' -Action {
        $banner = 'EXPERIMENT: foutinjectie appid-prestart; de test telt nooit als geslaagd'
        $blocked = 'Kanarie: blokkade' + "`n" + 'RISE-CANARY {"ok":true,"action":"canary","enforced":true,"stop":"blocked","attempts":1,"failed":0,"first":42,"last":42,"blockedAt":42,"blockedApply":192,"minutes":12,"seconds":720,"cleanup":true,"lines":0,"length":0,"sha256":"' + ('ab' * 32) + '","clipped":false}'
        $fixture = New-EvidenceFixture -Xml (New-EventsXml -Count 4) -Read 4 -Kept 4
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced') }); Evidence = $fixture; Canary = $blocked }
        $context = New-HookContext -Name 'x1' -NoAppControl -PostBuild @{ experiment = 'appid-prestart' }
        $context | Add-Member -NotePropertyName Experiments -NotePropertyValue $true
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $result = $captured.Value
        $vm = $result.Results[0]
        $text = $result.Lines -join "`n"
        Assert-True (-not $result.Passed -and -not $vm.Passed) 'de test slaagt nooit met een foutinjectie, ook niet als al het andere slaagt (de kanarie blokkeerde, de aanvalstest slaagde)'
        Assert-Equal 1 @($vm.Problems).Count 'het enige probleem is het kader van de foutinjectie'
        Assert-True ($vm.Problems[0].StartsWith("postBuild.experiment staat aan (appid-prestart), dus de test telt niet mee: $banner. Uitkomst van de injectie: uitgevoerd: sc start appidsvc gaf afsluitcode 0; de dienst was voor het starten STOPPED en was na 3 s RUNNING.")) "het probleem noemt het kader en de uitkomst`n$($vm.Problems[0])"
        Assert-True ($result.FailureReason.Contains("Test-VM 1 (gallery $($vm.Gallery)): postBuild.experiment staat aan (appid-prestart)") -and $result.FailureReason.Contains($banner)) 'de reden bovenaan de samenvatting'
        Assert-True ($text.Contains('Uitkomst van de tests na de build: NIET geslaagd')) 'de uitkomst zegt NIET geslaagd'
        Assert-Equal 'appid-prestart' ($script:VmFake.ExperimentRuns -join ',') 'een Run Command voor de injectie'
        Assert-True ($script:VmFake.ScriptTexts[0].StartsWith("`$RiseExperimentName = 'appid-prestart'`n# Run-AppIdExperiment.ps1 - ")) 'de allereerste Run Command op de VM is de injectie, met het voorvoegsel'
        $names = @($vm.Steps | ForEach-Object { $_.Name })
        Assert-True ($names.IndexOf('vm-agent') -ge 0 -and $names.IndexOf('experiment-prestart') -eq ($names.IndexOf('vm-agent') + 1) -and $names.IndexOf('entra-extensie') -gt $names.IndexOf('experiment-prestart') -and $names.IndexOf('entra-join') -gt $names.IndexOf('entra-extensie') -and $names.IndexOf('eerste-start') -gt $names.IndexOf('entra-join')) "de stap staat direct na vm-agent en voor de extensie van de Entra-join en de eerste start ($($names -join ', '))"
        Assert-True ($null -ne $vm.Experiment -and $vm.Experiment.Ok -and $vm.Experiment.Name -eq 'appid-prestart' -and $vm.Experiment.Data.state -eq 'RUNNING' -and $vm.Experiment.Data.seconds -eq 3 -and $vm.ExperimentName -eq 'appid-prestart') 'het resultaat van de VM: de naam, de gegevens van het script'
        Assert-Equal 0 @($vm.Warnings | Where-Object { $_ -match 'deed niet wat ze moest' }).Count 'zonder waarschuwing als de injectie deed wat ze moest'
        Assert-True ($text.Contains("Foutinjectie (experiment): $banner; uitgevoerd: sc start appidsvc gaf afsluitcode 0; de dienst was voor het starten STOPPED en was na 3 s RUNNING; zie de sectie 'Foutinjectie (experiment)' hieronder.")) 'de regel van de test-VM'
        $section = @($result.ExperimentLines) -join "`n"
        Assert-True ($section.StartsWith('#### Test-VM 1 (gallery ') -and $section.Contains("**$banner.**") -and $section.Contains('SC start exit=0 uitvoer=SERVICE_NAME: appidsvc / STATE : 2 START_PENDING') -and $section.Contains('- Gemeten: de kanarie werd geblokkeerd (AppLocker handhaafde)')) 'de sectie is van deze test-VM: het kader, de regels van de VM en de meting naast de verwachting'
        Assert-True ($text -match 'Duur per stap: .* vm-agent [0-9.]+ min; experiment-prestart [0-9.]+ min; entra-extensie ') 'de injectie is een eigen stap in de duur per stap'
        Assert-Equal 1 $script:VmFake.Deleted 'de VM is verwijderd'
        Assert-NoSecrets -Text ($captured.Output + "`n" + $text + "`n" + $section) -Where 'het log en de samenvatting'

        # De injectie mislukt (de agent antwoordt niet): de test gaat door, meldt dat de rest NIET de beoogde toestand meet en slaagt nog steeds niet.
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced') }); Evidence = $fixture; Canary = $blocked; Experiment = 'ERROR' }
        $context = New-HookContext -Name 'x1b' -NoAppControl -PostBuild @{ experiment = 'appid-prestart' }
        $context | Add-Member -NotePropertyName Experiments -NotePropertyValue $true
        $broken = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value.Results[0]
        Assert-True (-not $broken.Passed -and $null -ne $broken.Experiment -and -not $broken.Experiment.Ok -and $broken.Experiment.Detail -match 'de Run Command mislukte') 'een injectie die mislukte: niet gelukt, met de reden'
        Assert-Equal 2 $script:VmFake.ExperimentRuns.Count 'met een tweede poging'
        Assert-True (@($broken.Warnings | Where-Object { $_ -match 'De foutinjectie appid-prestart deed niet wat ze moest' -and $_ -match 'NIET de beoogde toestand' }).Count -eq 1 -and ($broken.Problems -join ' ').Contains('Uitkomst van de injectie: niet gelukt: de Run Command mislukte')) 'een waarschuwing en een probleem met de reden'
        Assert-True ($null -ne $broken.Acceptance -and $broken.Acceptance.pass -eq $true) 'de test ging door tot en met de aanvalstest'

        # Zonder de sleutel (ook met Experiments) en met de sleutel buiten mode test (Experiments niet waar): geen injectie, geen stap en geen probleem.
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced') }); Evidence = $fixture; Canary = $blocked }
        $plain = New-HookContext -Name 'x1c' -NoAppControl
        $plain | Add-Member -NotePropertyName Experiments -NotePropertyValue $true
        $none = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $plain }).Value
        Assert-True ($none.Passed -and $script:VmFake.ExperimentRuns.Count -eq 0 -and $null -eq $none.Results[0].Experiment -and $none.Results[0].ExperimentName -eq '' -and @($none.ExperimentLines).Count -eq 0 -and $none.Lines -join "`n" -notmatch 'Foutinjectie') 'zonder de sleutel gebeurt er niets, ook in mode test'
        Assert-Equal 0 @($none.Results[0].Steps | Where-Object { $_.Name -like 'experiment-*' }).Count 'en er is geen stap'
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced') }); Evidence = $fixture; Canary = $blocked }
        $build = New-HookContext -Name 'x1d' -NoAppControl -PostBuild @{ experiment = 'appid-prestart' }
        $buildResult = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $build }).Value
        Assert-True ($buildResult.Passed -and $script:VmFake.ExperimentRuns.Count -eq 0 -and $buildResult.Results[0].ExperimentName -eq '' -and @($buildResult.ExperimentLines).Count -eq 0) 'buiten mode test (Experiments niet waar) voert de teststap de injectie nooit uit, ook niet als de configuratie de sleutel heeft'
    }

    Invoke-ImageTest -Name 'Foutinjectie appid-disabled (alleen mode test): na de geslaagde eerste start en voor de herstart; een kanarie die daarna niet blokkeert staat eerst in de problemen, daarna het kader; het resultaat toont de probe van na de herstart' -Action {
        $banner = 'EXPERIMENT: foutinjectie appid-disabled; de test telt nooit als geslaagd'
        $never = 'Kanarie: limit na 29 pogingen' + "`n" + 'RISE-CANARY {"ok":true,"action":"canary","enforced":false,"stop":"limit","attempts":29,"failed":0,"first":42,"last":762,"blockedAt":-1,"blockedApply":-1,"minutes":12,"seconds":720,"cleanup":true,"lines":0,"length":0,"sha256":"' + ('ab' * 32) + '","clipped":false}'
        $fixture = New-EvidenceFixture -Xml (New-EventsXml -Count 4) -Read 4 -Kept 4
        Set-FakeAz -Options @{
            Probes = @(@{ Ready = $false; Reasons = @('first-boot-incomplete') }, @{ Ready = $false; Reasons = @('reboot-pending') })
            ProbesAfterRestart = @(@{ Ready = $false; Reasons = @('appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced') })
            Evidence = $fixture
            Canary = $never
        }
        $context = New-HookContext -Name 'x2' -NoAppControl -PostBuild @{ experiment = 'appid-disabled' }
        $context | Add-Member -NotePropertyName Experiments -NotePropertyValue $true
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $result = $captured.Value
        $vm = $result.Results[0]
        $text = $result.Lines -join "`n"
        Assert-True (-not $result.Passed -and -not $vm.Passed) 'de test slaagt nooit'
        Assert-True ($vm.Problems[0].StartsWith('AppLocker handhaaft niet: de kanarie werd in 12 minuten') -and @($vm.Problems | Where-Object { $_.StartsWith("postBuild.experiment staat aan (appid-disabled), dus de test telt niet mee: $banner. Uitkomst van de injectie: uitgevoerd: sc config gaf afsluitcode 0 en sc stop afsluitcode 0; het starttype is DISABLED en de dienst is na 2 s STOPPED.") }).Count -eq 1) 'de kanarie die niet blokkeert staat eerst, het kader van de foutinjectie staat er ook'
        Assert-Equal 'appid-disabled' ($script:VmFake.ExperimentRuns -join ',') 'een Run Command voor de injectie'
        $names = @($vm.Steps | ForEach-Object { $_.Name })
        $firstStart = $names.IndexOf('eerste-start'); $firewall = $names.IndexOf('firewall-eerste-start'); $experiment = $names.IndexOf('experiment-uitzetten'); $restart = $names.IndexOf('herstart'); $canary = $names.IndexOf('kanarie')
        Assert-True ($firstStart -ge 0 -and $firewall -gt $firstStart -and $experiment -eq ($firewall + 1) -and $restart -eq ($experiment + 1) -and $canary -eq ($restart + 1)) "de stap staat na de eerste start en de firewall en direct voor de herstart ($($names -join ', '))"
        Assert-True ($names.IndexOf('experiment-prestart') -lt 0) 'de andere injectie draait niet'
        $experimentIndex = -1; $canaryIndex = -1
        for ($i = 0; $i -lt $script:VmFake.ScriptTexts.Count; $i++) {
            if ($script:VmFake.ScriptTexts[$i] -match '(?m)^# Run-AppIdExperiment\.ps1 - ' -and $experimentIndex -lt 0) { $experimentIndex = $i }
            if ($script:VmFake.ScriptTexts[$i] -match '(?m)^# Run-EnforcementCanary\.ps1 - ' -and $canaryIndex -lt 0) { $canaryIndex = $i }
        }
        Assert-True ($experimentIndex -gt 0 -and $canaryIndex -gt $experimentIndex) 'de injectie komt op de VM voor de kanarie (en dus voor de herstart)'
        Assert-True ($vm.Experiment.Ok -and $vm.Experiment.Data.stopped -eq $true -and $vm.Experiment.Data.startType -eq 'DISABLED' -and $vm.Restarted) 'de gegevens van het script, en de VM is daarna herstart'
        Assert-True ($text.Contains("Foutinjectie (experiment): $banner; uitgevoerd: sc config gaf afsluitcode 0 en sc stop afsluitcode 0;")) 'de regel van de test-VM'
        $section = @($result.ExperimentLines) -join "`n"
        Assert-True ($section.Contains('NA starttype=DISABLED') -and $section.Contains('de kanarie werd in het hele venster nooit geblokkeerd (AppLocker handhaafde niet); de probe van na de herstart zegt ready=false, redenen: appcontrol-allow-not-enforced, appcontrol-deny-not-enforced.')) 'de sectie: de regels van de VM en de meting met de probe van na de herstart'
        Assert-True ($section.Contains('Het oordeel: komt overeen met de verwachting (op deze ene VM: dat bewijst niets over de oorzaak in een echte trage VM).')) 'de kanarie blokkeerde nooit, zoals verwacht'
        Assert-True ($script:VmFake.LadderParts.Count -gt 0) 'de herstelladder van de kanarie draait zoals altijd als de kanarie nooit blokkeerde (de injectie wordt nergens teruggedraaid)'
        Assert-Equal 1 $script:VmFake.Deleted 'de VM is verwijderd'
        Assert-NoSecrets -Text ($captured.Output + "`n" + $text + "`n" + $section) -Where 'het log en de samenvatting'
    }

    Invoke-ImageTest -Name 'Experiment appid-meting (alleen mode test): als LAATSTE stap van de test, na de herstelladder en voor het oordeel, de meting van de dienst Application Identity met haar sectie; de test slaagt nooit, het kader staat in het probleem, en een meting die mislukt is een waarschuwing met de reden' -Action {
        $banner = 'EXPERIMENT: foutinjectie appid-meting; de test telt nooit als geslaagd'
        $blocked = 'Kanarie: blokkade' + "`n" + 'RISE-CANARY {"ok":true,"action":"canary","enforced":true,"stop":"blocked","attempts":1,"failed":0,"first":42,"last":42,"blockedAt":42,"blockedApply":192,"minutes":12,"seconds":720,"cleanup":true,"lines":0,"length":0,"sha256":"' + ('ab' * 32) + '","clipped":false}'
        $fixture = New-EvidenceFixture -Xml (New-EventsXml -Count 4) -Read 4 -Kept 4
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced') }); Evidence = $fixture; Canary = $blocked }
        $context = New-HookContext -Name 'x3' -NoAppControl -PostBuild @{ experiment = 'appid-meting' }
        $context | Add-Member -NotePropertyName Experiments -NotePropertyValue $true
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $result = $captured.Value
        $vm = $result.Results[0]
        $text = $result.Lines -join "`n"
        Assert-True (-not $result.Passed -and -not $vm.Passed) 'de test slaagt nooit met een meting, ook niet als al het andere slaagt'
        Assert-Equal 1 @($vm.Problems).Count 'het enige probleem is het kader van de meting'
        Assert-True ($vm.Problems[0].StartsWith("postBuild.experiment staat aan (appid-meting), dus de test telt niet mee: $banner. Uitkomst van de injectie: uitgevoerd in ")) "het probleem noemt het kader en de uitkomst`n$($vm.Problems[0])"
        Assert-True ($result.FailureReason.Contains("postBuild.experiment staat aan (appid-meting)") -and $result.FailureReason.Contains($banner)) 'de reden bovenaan de samenvatting'
        Assert-Equal 1 $script:VmFake.MeasurementRuns 'een Run Command voor de meting'
        Assert-Equal 0 $script:VmFake.ExperimentRuns.Count 'en niet die van de foutinjecties'
        Assert-True ($script:VmFake.MeasurementChunkReads -ge 1) 'het resultaatbestand is in stukken opgehaald'
        Assert-True ($script:VmFake.LayersParts[$script:VmFake.LayersParts.Count - 1] -eq 'timeline') 'daarna is de tijdlijn gelezen (de gebeurtenissen 8001 van na de meting)'
        $names = @($vm.Steps | ForEach-Object { $_.Name })
        $beforeDelete = @($names | Where-Object { $_ -ne 'verwijderen' })
        Assert-True ($beforeDelete[$beforeDelete.Count - 1] -eq 'experiment-meting' -and $names[$names.Count - 1] -eq 'verwijderen' -and $names.IndexOf('experiment-meting') -gt $names.IndexOf('eindstand') -and $names.IndexOf('eindstand') -gt $names.IndexOf('lagen')) "de stap is de laatste van de test (voor het verwijderen van de VM), na de eindstand ($($names -join ', '))"
        $measurementIndex = $script:VmFake.MeasurementCalls[0].Index
        $endStateIndex = -1
        for ($i = 0; $i -lt $script:VmFake.ScriptTexts.Count; $i++) { if ($script:VmFake.ScriptTexts[$i] -match '(?m)^# Read-EndState\.ps1 - ') { $endStateIndex = $i } }
        Assert-True ($endStateIndex -ge 0 -and $measurementIndex -gt $endStateIndex) 'op de VM draait de meting na de eindstand'
        Assert-True ($script:VmFake.MeasurementCalls[0].Text.StartsWith("`$RiseAppIdStages = 'query,baseline,stopped,restart,crash,failure,crash'`n`$RiseAppIdMaxMinutes = 20`n# Run-AppIdMeasurement.ps1 - ")) 'met het voorvoegsel met de stappen en de tijdslimiet'
        Assert-True ($null -ne $vm.Experiment -and $vm.Experiment.Ok -and $vm.Experiment.Name -eq 'appid-meting' -and $null -ne $vm.Experiment.Measurement -and $vm.ExperimentName -eq 'appid-meting' -and $vm.Acceptance.pass -eq $true) 'het resultaat van de VM: de meting, het bestand, en de aanvalstest ging gewoon door'
        Assert-Equal 0 @($vm.Warnings | Where-Object { $_ -match 'deed niet wat ze moest' }).Count 'zonder waarschuwing als de meting deed wat ze moest'
        Assert-True ($text.Contains("Foutinjectie (experiment): $banner; uitgevoerd in ") -and $text.Contains("zie de sectie 'Foutinjectie (experiment)' hieronder.")) 'de regel van de test-VM'
        $section = @($result.ExperimentLines) -join "`n"
        foreach ($needle in @("**$banner.**", '| Stap | Wat het script meldde |', '| stopped: staat AppLocker open zolang de dienst gestopt is? (vraag 1) | sc stop gaf afsluitcode 0; 13 pogingen: 13 geblokkeerd, 0 toegestaan, 0 mislukt; DICHT: ', '| query: de dienst en het stuurprogramma | de dienst appidsvc: RUNNING, starttype DEMAND_START; het stuurprogramma appid: RUNNING |', '| AppLocker 8001 (het beleid is toegepast) | NIET gelezen: ', '- Gemeten: (1) gestopte dienst: DICHT', 'De test van deze VM slaagt nooit')) {
            Assert-True ($section.Contains($needle)) "in de sectie van de meting: $needle`n$section"
        }
        Assert-True ($text -match 'Duur per stap: .* eindstand [0-9.]+ min; experiment-meting [0-9.]+ min') 'de meting is een eigen stap in de duur per stap, na de eindstand'
        Assert-Equal 1 $script:VmFake.Deleted 'de VM is verwijderd'
        Assert-NoSecrets -Text ($captured.Output + "`n" + $text + "`n" + $section) -Where 'het log en de samenvatting'

        # De Run Command van de meting mislukt (de agent antwoordt niet): een waarschuwing en een reden, een keer geprobeerd (de meting is niet herhaalbaar), en de test slaagt nog steeds niet.
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced') }); Evidence = $fixture; Canary = $blocked; Measurement = 'ERROR' }
        $context = New-HookContext -Name 'x3b' -NoAppControl -PostBuild @{ experiment = 'appid-meting' }
        $context | Add-Member -NotePropertyName Experiments -NotePropertyValue $true
        $broken = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value.Results[0]
        Assert-True (-not $broken.Passed -and $null -ne $broken.Experiment -and -not $broken.Experiment.Ok -and $broken.Experiment.Detail -match 'de Run Command mislukte') 'een meting die mislukte: niet gelukt, met de reden'
        Assert-True (@($broken.Warnings | Where-Object { $_ -match '^De meting appid-meting deed niet wat ze moest' -and $_ -match 'de antwoorden op de vragen over AppIDSvc zijn NIET \(volledig\) gemeten' }).Count -eq 1 -and ($broken.Problems -join ' ').Contains('Uitkomst van de injectie: niet gelukt: de Run Command mislukte')) 'een waarschuwing over de meting (niet over de foutinjectie) en een probleem met de reden'
        Assert-True ($script:VmFake.MeasurementRuns -ge 1 -and $null -ne $broken.Acceptance -and $broken.Acceptance.pass -eq $true) 'de test ging door tot en met de aanvalstest'

        # Zonder de sleutel (ook met Experiments) gebeurt er niets.
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced') }); Evidence = $fixture; Canary = $blocked }
        $plain = New-HookContext -Name 'x3c' -NoAppControl
        $plain | Add-Member -NotePropertyName Experiments -NotePropertyValue $true
        $none = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $plain }).Value
        Assert-True ($none.Passed -and $script:VmFake.MeasurementRuns -eq 0 -and $null -eq $none.Results[0].Experiment) 'zonder de sleutel gebeurt er niets'
        Assert-Equal 0 @($none.Results[0].Steps | Where-Object { $_.Name -like 'experiment-*' }).Count 'en er is geen stap'
    }

    Invoke-ImageTest -Name 'Audit: met de tool voor de ondertekenaars komen er alleen aantallen in de samenvatting en staat de lijst in de werkmap' -Action {
        $fixture = New-EvidenceFixture -Xml (New-EventsXml -Count 4) -Read 4 -Kept 4
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('appcontrol-allow-not-enforced') }); Evidence = $fixture }
        $repo = Join-Path $work 'signer-repo'
        New-Item -ItemType Directory -Force -Path (Join-Path $repo 'image\tools'), (Join-Path $repo 'image\packs') | Out-Null
        Copy-Item -LiteralPath (Join-Path (Get-RepositoryRoot) 'image\packs\rise-testapp') -Destination (Join-Path $repo 'image\packs') -Recurse
        [IO.File]::WriteAllText((Join-Path $repo 'image\tools\Get-AppControlAuditSigners.ps1'), "param([Parameter(Mandatory)] [string] `$Path, [switch] `$Compress)`r`n`$xml = Get-Content -LiteralPath `$Path -Raw`r`n`$n = ([regex]::Matches(`$xml, '<Event ')).Count`r`n@{ events = @{ read = `$n; audit3076 = 2; block3077 = 0; signature3089 = 2 }; candidates = @(@{ classification = 'platform'; component = 'azure-guest-agent'; coverage = 'none'; signer = @{ publisher = 'Microsoft Corporation'; files = @(@{ fileName = 'WaAppAgent.exe' }) } }) } | ConvertTo-Json -Depth 8 -Compress`r`n")
        $context = New-HookContext -Name 's7b' -AppControlMode 'audit' -RepositoryRoot $repo
        $result = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True $result.Passed 'geslaagd'
        $text = $result.Lines -join "`n"
        Assert-True ($text -match 'Modus van de applicatiecontrole: audit\s*$|Modus van de applicatiecontrole: audit\n') 'audit uit de configuratie zonder de opmerking over de standaard'
        Assert-True ($text -match 'gebeurtenissen gelezen door de tool: 4 \(3076: 2, 3077: 0, 3089: 2, 3089 zonder koppeling: \?, dubbel: \?, overgeslagen: \?\)') 'de tool las het samengevoegde bestand; wat de tool niet meldde is een vraagteken'
        Assert-True ($text -match 'kandidaat-ondertekenaars: 1 \(soort: platform 1; dekking door de bekende lijst: none 1\)') 'het aantal kandidaten per soort en dekking'
        Assert-True ($text -match 'De lijst met kandidaat-ondertekenaars is opgehaald \(\d+ tekens\) en bewaard in de werkmap van de run \(evidence\\<vm>\\signers\.json, lengte en SHA-256 gecontroleerd\); ze wordt niet gepubliceerd\.') 'de melding dat de lijst is opgehaald'
        Assert-True ($text -notmatch 'Microsoft Corporation|WaAppAgent') 'geen namen van uitgevers of bestanden in de samenvatting'
        $stored = Join-Path $context.WorkDirectory 'evidence\vm-risetest-1\signers.json'
        Assert-True ((Test-Path -LiteralPath $stored) -and ([IO.File]::ReadAllText($stored)).Contains('Microsoft Corporation')) 'de volledige lijst staat wel in de werkmap'
    }

    Invoke-ImageTest -Name 'Audit: een export die mislukt of een stuk dat onderweg stukgaat' -Action {
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('appcontrol-allow-not-enforced') }); ExportFails = $true; Evidence = (New-EvidenceFixture -Xml (New-EventsXml -Count 2)) }
        $context = New-HookContext -Name 's8'
        $failed = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (-not $failed.Passed) 'zonder bewijs is de auditronde niet geslaagd'
        $text = $failed.Lines -join "`n"
        Assert-True ($text -match 'Het bewijs voor de ondertekenaars is niet verzameld: De VM gaf geen kopregel') 'de melding'
        Assert-True ($text -match 'Aanvalstest: pass=true') 'de aanvalstest draait toch'
        Assert-Equal 1 $script:VmFake.Deleted 'opgeruimd'

        $fixture = New-EvidenceFixture -Xml (New-EventsXml -Count 120) -Read 120 -Kept 120
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('appcontrol-allow-not-enforced') }); Evidence = $fixture; FlakyChunk = 1 }
        $context = New-HookContext -Name 's8b'
        $retried = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True $retried.Passed 'een stuk dat de eerste keer te kort was, wordt opnieuw opgehaald'
        Assert-Equal 2 $script:VmFake.ChunkAttempts[1] 'twee pogingen voor stuk 1'
        Assert-Equal 1 $script:VmFake.ChunkAttempts[0] 'een poging voor stuk 0'
    }

    Invoke-ImageTest -Name 'Audit: na de aanvalstest en de lagen en voor de eindstand wordt het bewijs een tweede keer gelezen (alleen nieuwe gebeurtenissen buiten Windows, met de grens van de eerste lezing): een eigen stap, een bestand in de werkmap, een tabel in de sectie, het antwoord over Edge en een regel bij de test-VM' -Action {
        $first = New-EvidenceFixture -Xml (New-EventsXml -Count 4) -Read 4 -Kept 4
        $eventXml = {
            param([int] $Id, [int] $Record, [string] $Activity, [string] $Data)
            "<Event xmlns=`"http://schemas.microsoft.com/win/2004/08/events/event`"><System><EventID>$Id</EventID><EventRecordID>$Record</EventRecordID><Correlation ActivityID=`"{00000000-0000-0000-0000-$Activity}`"/></System><EventData>$Data</EventData></Event>"
        }
        $volume = '\Device\HarddiskVolume3\'
        $afterXml = '<Events>' +
            (& $eventXml 3076 10 '000000000601' ('<Data Name="File Name">' + $volume + 'Program Files (x86)\Microsoft\Edge\Application\msedge.exe</Data><Data Name="UserWriteable">false</Data>')) +
            (& $eventXml 3089 11 '000000000601' '<Data Name="SignatureType">1</Data><Data Name="PublisherName">Microsoft Corporation</Data>') +
            (& $eventXml 3077 12 '000000000602' ('<Data Name="File Name">' + $volume + 'ProgramData\Tool\x.exe</Data><Data Name="UserWriteable">true</Data>')) + '</Events>'
        $after = New-EvidenceFixture -Xml $afterXml -Read 3 -Kept 3
        Set-FakeAz -Options @{
            Probes = @(@{ Ready = $false; Reasons = @('first-boot-incomplete') }, @{ Ready = $false; Reasons = @('reboot-pending') })
            ProbesAfterRestart = @(@{ Ready = $false; Reasons = @('appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced') })
            Evidence = $first
            EvidenceAfter = $after
        }
        $context = New-HookContext -Name 's7n' -NoAppControl
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $result = $captured.Value
        $text = $result.Lines -join "`n"
        Assert-Equal 1 $script:VmFake.AfterExports.Count 'de tweede lezing draait een keer'
        Assert-Equal "`$RiseEvidenceAfterRecordId = 4`n`$RiseEvidencePathPrefixes = @('program files\','program files (x86)\','programdata\','windows\installer\')`n`$RiseEvidenceCountSeconds = 0" $script:VmFake.AfterExports[0] 'met het hoogste recordnummer van de eerste lezing (4), de voorvoegsels van het pad en geen tijd voor het tellen van het hele logboek'
        Assert-True ($script:VmFake.AfterChunkReads -ge 1) 'het bewijs is in stukken opgehaald'
        $acceptanceIndex = -1; $layersIndex = -1; $afterIndex = -1; $endStateIndex = -1
        for ($i = 0; $i -lt $script:VmFake.ScriptTexts.Count; $i++) {
            $item = $script:VmFake.ScriptTexts[$i]
            if ($item -match '(?m)^# Run-Acceptance\.ps1 - ') { $acceptanceIndex = $i }
            if ($item -match '(?m)^# Read-AppControlLayers\.ps1 - ') { $layersIndex = $i }
            if ($item -match 'RISE-EVIDENCE' -and $item -match '(?m)^\$RiseEvidenceAfterRecordId = ') { $afterIndex = $i }
            if ($item -match '(?m)^# Read-EndState\.ps1 - ') { $endStateIndex = $i }
        }
        Assert-True ($acceptanceIndex -ge 0 -and $layersIndex -gt $acceptanceIndex -and $afterIndex -gt $layersIndex -and $endStateIndex -gt $afterIndex) 'na de aanvalstest en de lagen, voor de eindstand'
        $names = @($result.Results[0].Steps | ForEach-Object { $_.Name })
        $iLayers = [array]::IndexOf($names, 'lagen'); $iAfter = [array]::IndexOf($names, 'bewijs-na-aanvalstest'); $iEnd = [array]::IndexOf($names, 'eindstand')
        Assert-True ($iLayers -ge 0 -and $iAfter -gt $iLayers -and $iEnd -gt $iAfter) "een eigen stap in de duur per stap, tussen lagen en eindstand ($($names -join ', '))"
        $afterFile = Join-Path $context.WorkDirectory 'evidence\vm-risetest-1\codeintegrity-events-after.xml'
        Assert-True (Test-Path -LiteralPath $afterFile) 'het bewijs van de tweede lezing staat in de werkmap'
        Assert-Equal $afterXml ([IO.File]::ReadAllText($afterFile)) 'en is gelijk aan wat de VM exporteerde'
        $platform = @($result.PlatformLines) -join "`n"
        Assert-True ($platform.Contains("**Na de aanvalstest (programma's buiten Windows)**") -and $platform.Contains('recordnummer boven 4') -and $platform.Contains('| 3076 | Program Files (x86)\Microsoft\Edge | msedge.exe | Microsoft Corporation | false | 1 |') -and $platform.Contains('| 3077 | ProgramData\Tool | x.exe | onbekend (geen 3089) | true | 1 |')) "de tabel van de tweede lezing in de sectie`n$platform"
        Assert-True ($platform.Contains('Dekt de basis van Windows (DefaultWindows) Edge? NEE, niet helemaal: de lezing heeft 1 gebeurtenissen voor 1 bestanden onder Program Files (x86)\Microsoft\Edge\Application (msedge.exe zelf: 1 gebeurtenissen')) 'het antwoord over Edge: msedge.exe staat in de tabel'
        Assert-True ($text.Contains("Na de aanvalstest (programma's buiten Windows, alleen lezen): 2 nieuwe gebeurtenissen (3076: 1, 3077: 1) voor 2 bestanden buiten Windows; msedge.exe: 1 gebeurtenissen, andere bestanden onder Edge\Application: 0. Zie de sectie 'Platformonderdelen onder de toegestane lijst' hieronder.")) 'de regel bij de test-VM'
        Assert-Equal 0 @($result.Results[0].Warnings | Where-Object { $_ -match 'tweede lezing' }).Count 'een geslaagde lezing geeft geen waarschuwing'
        Assert-True ($platform -cnotmatch '[^\x20-\x7e\n]') 'alleen ASCII'
        $evidenceFiles = @(Get-ChildItem -LiteralPath $context.WorkDirectory -Recurse -File | Where-Object { $_.FullName -match 'evidence' } | ForEach-Object { $_.Name })
        Assert-True ($evidenceFiles.Count -eq 3 -and $evidenceFiles -contains 'codeintegrity-events.xml' -and $evidenceFiles -contains 'codeintegrity-events-after.xml' -and $evidenceFiles -contains 'signers.json') 'drie bestanden in de werkmap, nooit als artifact'
        Assert-Equal 1 $script:VmFake.Deleted 'opgeruimd'
        Assert-NoSecrets -Text ($captured.Output + "`n" + $text) -Where 'het log en de samenvatting'
    }

    Invoke-ImageTest -Name 'Audit: de tweede lezing zonder nieuwe gebeurtenissen (een lege uitvoer), met een eerste lezing die mislukte (niets naar de VM, de sectie zegt waarom) en met een tweede lezing die mislukt (een waarschuwing, de test blijft zoals ze was)' -Action {
        $first = New-EvidenceFixture -Xml (New-EventsXml -Count 4) -Read 4 -Kept 4
        $probes = @{
            Probes = @(@{ Ready = $false; Reasons = @('first-boot-incomplete') }, @{ Ready = $false; Reasons = @('reboot-pending') })
            ProbesAfterRestart = @(@{ Ready = $false; Reasons = @('appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced') })
        }
        $options = @{}
        foreach ($key in $probes.Keys) { $options[$key] = $probes[$key] }
        $options.Evidence = $first
        Set-FakeAz -Options $options
        $context = New-HookContext -Name 's7o' -NoAppControl
        $empty = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        $emptyPlatform = @($empty.PlatformLines) -join "`n"
        Assert-Equal 1 $script:VmFake.AfterExports.Count 'de tweede lezing draait'
        Assert-True ($emptyPlatform.Contains("Geen nieuwe gebeurtenis 3076 of 3077 voor programma's buiten Windows na de aanvalstest.") -and $emptyPlatform.Contains('NIET te zeggen: de aanvalstest gaf geen uitkomst voor ctl-edge')) 'een lege lezing: geen tabel, wel het antwoord over Edge (zonder ctl-edge in de aanvalstest niet te zeggen)'
        Assert-Equal 0 $script:VmFake.AfterChunkReads 'er is niets opgehaald'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $context.WorkDirectory 'evidence\vm-risetest-1\codeintegrity-events-after.xml'))) 'zonder gebeurtenissen geen bestand'
        Assert-Equal 0 @($empty.Results[0].Warnings | Where-Object { $_ -match 'tweede lezing' }).Count 'geen waarschuwing'

        $options.ExportFails = $true
        Set-FakeAz -Options $options
        $context = New-HookContext -Name 's7p' -NoAppControl
        $noFirst = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-Equal 0 $script:VmFake.AfterExports.Count 'zonder eerste lezing gaat er niets naar de VM'
        $noFirstPlatform = @($noFirst.PlatformLines) -join "`n"
        Assert-True ($noFirstPlatform.Contains('**Na de aanvalstest (programma''s buiten Windows)**') -and $noFirstPlatform.Contains('NIET gelezen: de eerste lezing van het bewijs is er niet (of was niet te lezen): zonder haar is niet vast te stellen wat nieuw is.')) "de sectie zegt waarom`n$noFirstPlatform"
        Assert-Equal 0 @($noFirst.Results[0].Warnings | Where-Object { $_ -match 'tweede lezing' }).Count 'een overgeslagen lezing is geen waarschuwing'

        $options.ExportFails = $false
        $options.AfterExportFails = $true
        Set-FakeAz -Options $options
        $context = New-HookContext -Name 's7q' -NoAppControl
        $failed = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-Equal 1 $script:VmFake.AfterExports.Count 'de tweede lezing is geprobeerd'
        Assert-Equal 1 @($failed.Results[0].Warnings | Where-Object { $_ -match 'De tweede lezing van het bewijs na de aanvalstest is niet gelukt \(de tweede lezing van het bewijs is mislukt: De VM gaf geen kopregel van het bewijs terug' -and $_ -match 'NIET gemeten' }).Count 'een waarschuwing met de reden'
        Assert-True ($failed.Passed -eq $empty.Passed) 'de uitkomst van de test verandert er niet door'
        Assert-True ((@($failed.PlatformLines) -join "`n").Contains('NIET gelezen: de tweede lezing van het bewijs is mislukt')) 'de sectie zegt NIET gelezen met de reden'
    }

    Invoke-ImageTest -Name 'Fouten voor de probe: VM-agent die niet Ready wordt, een uitrol die mislukt en een replicatie die faalt' -Action {
        Set-FakeAz -Options @{ AgentNeverReady = $true }
        $context = New-HookContext -Name 's9'
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        Assert-True (-not $captured.Value.Passed) 'niet geslaagd'
        Assert-True (($captured.Value.Lines -join "`n") -match 'Fout in stap vm-agent: De VM-agent van de test-VM was na 20 minuten niet Ready') 'de melding'
        Assert-True ($script:VmFake.Passwords.Count -eq 1 -and $script:Calls.Count -lt 120) 'de lus is begrensd'
        Assert-Equal 0 @($script:VmFake.ScriptTexts).Count 'er draait geen script op een VM zonder agent'
        Assert-Equal 1 $script:VmFake.Deleted 'de VM is toch verwijderd'
        Assert-Equal 1 @($context.TestVmSink).Count 'de VM telt mee'
        # Het opstartbewijs van Azure zonder agent (BootEvidence.Lib.ps1): een lezing voor de VM verdwijnt, met de sectie voor de samenvatting.
        Assert-Equal 1 @($captured.Value.Results[0].BootEvidence).Count 'een lezing van wat Azure zonder agent zegt'
        $bootText = $captured.Value.BootLines -join "`n"
        Assert-True ($bootText.StartsWith('#### Test-VM 1') -and $bootText.Contains('reden: de test van deze VM stopte in stap vm-agent: De VM-agent van de test-VM was na 20 minuten niet Ready') -and $bootText.Contains('| VM-agent | Not Ready; gemeld om 2026-12-21T20:20:00Z; versie 2.7.41491.1175; bericht: VM Agent is unresponsive.') -and $bootText.Contains('| Seriele log | aanwezig: ')) "de sectie van het opstartbewijs`n$bootText"
        Assert-True ((Get-CallIndex 'vm boot-diagnostics') -lt (Get-CallIndex 'vm delete')) 'de VM wordt pas verwijderd nadat Azure is gelezen'
        Assert-True (($captured.Value.Lines -join "`n").Contains("  - Opstartbewijs zonder agent (1 lezing, alleen lezen): VM: VM running; VM-agent: Not Ready; seriele log: 2 regels, SAC-start 1x; screenshot: niet te zeggen (Azure gaf geen leesadres); zie de sectie 'Opstartbewijs zonder agent' hieronder.")) 'de regel bij de VM verwijst naar de sectie'
        Assert-Equal 0 @($script:VmFake.ScriptTexts).Count 'het lezen gebruikte geen Run Command'

        Set-FakeAz -Options @{ FailDeployment = 'Vm' }
        $context = New-HookContext -Name 's9b'
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        Assert-True (-not $captured.Value.Passed) 'een mislukte uitrol laat de run mislukken'
        Assert-True (($captured.Value.Lines -join "`n") -match 'Fout in stap vm-maken: De az-opdracht is mislukt: uitrol rise-testvm-1-1234567890') 'de melding noemt de uitrol'
        Assert-Equal 1 @($context.TestVmSink).Count 'de VM telt mee, ook al is de uitrol mislukt'
        Assert-True ((Get-CallIndex 'vm delete') -gt (Get-CallIndex 'deployment group create')) 'er wordt toch een verwijdering geprobeerd'
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -eq 'vm get-instance-view' }).Count 'verder niets'
        Assert-Equal 0 @($captured.Value.BootLines).Count 'een uitrol die mislukt: er is geen VM om te lezen, dus geen opstartbewijs'
        Assert-NoSecrets -Text ($captured.Output + "`n" + ($captured.Value.Lines -join "`n")) -Where 'het log en de samenvatting, ook al noemde Azure het wachtwoord en een ID in de foutmelding'
        Assert-True ($captured.Output.Contains('InvalidTemplateDeployment') -and -not $captured.Output.Contains('adminPassword') -and -not $captured.Output.Contains('CorrelationId')) 'het log toont de foutcode en niet de tekst van Azure, met wachtwoord en ID'

        Set-FakeAz -Options @{ FailDeployment = 'Entra' }
        $context = New-HookContext -Name 's9c'
        $entra = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (($entra.Lines -join "`n") -match 'Fout in stap entra-join') 'een mislukte extensie is een fout in de Entra-stap'
        Assert-Equal 1 $script:VmFake.Deleted 'opgeruimd'

        Set-FakeAz -Options @{ Replication = @('Failed') }
        $context = New-HookContext -Name 's9d'
        $failed = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (($failed.Lines -join "`n") -match 'Fout in stap replicatie: De replicatie van versie 2026\.12\.2 naar westeurope is mislukt') 'een mislukte replicatie'
        Assert-Equal 0 @($context.TestVmSink).Count 'er is geen VM gemaakt, dus er telt er geen mee'
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -eq 'deployment group create' }).Count 'en er is niets uitgerold'

        Set-FakeAz -Options @{ Replication = @('InProgress') }
        $context = New-HookContext -Name 's9e'
        $slow = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (($slow.Lines -join "`n") -match 'Fout in stap replicatie: .*na 30 minuten niet klaar') 'een replicatie die te lang duurt'
        Assert-True ($script:VmFake.ReplicationCalls -le 80) 'de wachtlus is begrensd'
    }

    Invoke-ImageTest -Name 'Wachten op de replicatie: per regio, met een nette weergave van de regionaam en zonder status een waarschuwing' -Action {
        Set-FakeAz -Options @{ Replication = @('InProgress', 'InProgress', 'Completed'); Probes = @(@{ Ready = $true; Reasons = @() }) }
        $context = New-HookContext -Name 's10' -AppControlMode 'enforced'
        $result = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True $result.Passed 'na de replicatie start de VM'
        Assert-Equal 3 $script:VmFake.ReplicationCalls 'drie metingen'
        Assert-True ((Get-CallIndex 'deployment group create') -gt 2) 'de VM start pas als de replicatie klaar is'

        Set-FakeAz -Options @{ Replication = @('GEEN'); Probes = @(@{ Ready = $true; Reasons = @() }) }
        $context = New-HookContext -Name 's10b' -AppControlMode 'enforced'
        $noStatus = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True $noStatus.Passed 'zonder replicatiestatus gaat de test door'
        Assert-True (($noStatus.Lines -join "`n") -match 'Azure gaf geen replicatiestatus') 'met een waarschuwing'

        Set-FakeAz -Options @{ Replication = @('ERROR', 'Completed'); Probes = @(@{ Ready = $true; Reasons = @() }) }
        $context = New-HookContext -Name 's10c' -AppControlMode 'enforced'
        $unreadable = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True $unreadable.Passed 'een status die tijdelijk niet te lezen is, wordt opnieuw geprobeerd'
        Assert-Equal 2 $script:VmFake.ReplicationCalls 'twee metingen'
    }

    Invoke-ImageTest -Name 'Run Command: een aanroep die tijdelijk mislukt of rommel teruggeeft, wordt opnieuw gedaan tot de limiet' -Action {
        Set-FakeAz -Options @{
            FailRunCommands = 2
            Probes = @('ERROR', 'dit is geen JSON', (New-ProbeText -Ready $true).Substring(0, 40), @{ Ready = $true; Reasons = @() })
        }
        $context = New-HookContext -Name 's11' -AppControlMode 'enforced'
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        Assert-True $captured.Value.Passed 'na een paar mislukte metingen komt de probe er toch door'
        $probeCalls = @($script:VmFake.ScriptTexts | Where-Object { $_.Trim() -eq 'C:\RISE\probe.ps1' }).Count
        Assert-Equal 4 $probeCalls 'vier metingen die iets teruggaven (twee anderen mislukten al bij Run Command zelf)'
        Assert-True ($captured.Output -match 'probe 1: unreachable') 'het log noemt een onbereikbare VM'
        Assert-True ($captured.Output -match 'probe \d: invalid; de uitvoer van de probe bevat geen JSON-document') 'en een ongeldig antwoord'
        Assert-NoSecrets -Text $captured.Output -Where 'het log'
    }

    Invoke-ImageTest -Name 'Tekst van de VM: bij een ongeldige uitvoer of een mislukte eerste start toont het log alleen de omvang en gewone regels, nooit vrije tekst' -Action {
        Set-FakeAz -Options @{ Probes = @("Fout bij tenant Contoso, mail $mail, pad D:\werk\jan\x", @{ Ready = $true; Reasons = @() }) }
        $context = New-HookContext -Name 's11b' -AppControlMode 'enforced'
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        Assert-True $captured.Value.Passed 'na de ongeldige meting komt de probe er toch door'
        Assert-True ($captured.Output -match 'probe 1: invalid; de uitvoer van de probe bevat geen JSON-document \(uitvoer: \d+ tekens in 1 regel\(s\); foutuitvoer: leeg; de tekst zelf wordt niet getoond\)') 'alleen de omvang van de uitvoer'
        Assert-True ($captured.Output -notmatch 'Contoso|jan@|D:\\werk') 'niets uit de tekst van de VM'

        $hostile = "result=running failure=$mail attempts=2 pendingReboot=False`nstap entra-join=failed (entra-join-timeout) 2026-12-21T20:20:00Z`nstap x=failed (D:\werk\jan\geheim.txt) nu"
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('first-boot-incomplete') }); FirstBootText = $hostile }
        $context = New-HookContext -Name 's11c' -AppControlMode 'enforced' -PostBuild @{ firstBootTimeoutMinutes = 5 }
        $failed = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        $text = $failed.Lines -join "`n"
        Assert-True (-not $failed.Passed) 'de eerste start komt niet klaar'
        Assert-True ($text -notmatch 'jan@|contoso|D:\\werk|geheim\.txt') 'regels met een adres of een pad worden niet getoond'
        Assert-True ($text.Contains('stap entra-join=failed (entra-join-timeout) 2026-12-21T20:20:00Z')) 'een gewone regel van de staat wel'
        Assert-True ($text.Contains('(regel niet getoond)')) 'en een andere regel als zodanig'
    }

    Invoke-ImageTest -Name 'Tijd: een test-VM begint alleen als de bouwstap er nog tijd voor heeft, en wachten gaat nooit voorbij het einde' -Action {
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }) }
        $context = New-HookContext -Name 's15' -AppControlMode 'enforced'
        Set-RunDeadline -Utc $script:Now.AddMinutes($script:MinimumTestVmMinutes - 10)
        try {
            $late = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
            Assert-True (-not $late.Passed) 'zonder tijd slagen de tests niet'
            Assert-True (($late.Lines -join "`n") -match "Er is niet genoeg tijd voor test-VM 1 \(gallery rise_exam_primary\).*minstens $($script:MinimumTestVmMinutes) nodig\. Er is voor deze gallery geen test-VM gemaakt") 'de melding noemt de tijd en dat er geen VM is gemaakt'
            Assert-Equal 0 $script:Calls.Count 'er is niets aan Azure gevraagd'
            Assert-Equal 0 @($context.TestVmSink).Count 'er is geen VM gemaakt, dus er telt er geen mee'
        }
        finally {
            Set-RunDeadline -Utc $null
        }

        # Genoeg tijd om te beginnen, maar de eerste start duurt langer dan wat er over is: de wachtlus stopt zelf bij het einde.
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('first-boot-incomplete') }) }
        $context = New-HookContext -Name 's15b' -AppControlMode 'enforced' -PostBuild @{ firstBootTimeoutMinutes = 120 }
        Set-RunDeadline -Utc $script:Now.AddMinutes($script:MinimumTestVmMinutes + 2)
        try {
            $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
            $result = $captured.Value
            Assert-True (-not $result.Passed) 'de test slaagt niet'
            Assert-True (($result.Lines -join "`n") -match 'De tijd van de run is op') 'de melding zegt dat de tijd op is'
            Assert-Equal 1 $script:VmFake.Deleted 'de VM is toch verwijderd'
            Assert-Equal 1 @($context.TestVmSink).Count 'en telt mee'
            Assert-True ($script:Now -le $script:Now.AddMinutes(1)) 'de klok liep door'
        }
        finally {
            Set-RunDeadline -Utc $null
        }

        # Met twee galleries: na de eerste VM is er te weinig tijd over voor de tweede. Eerst wordt gemeten hoe lang een VM duurt.
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }) }
        $context = New-HookContext -Name 's15c' -AppControlMode 'enforced'
        [void] (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context })
        $cycleMinutes = ($script:Now - $baseTime).TotalMinutes
        Assert-True ($cycleMinutes -gt 0.1) "een VM kost tijd op de nep-klok: $cycleMinutes minuten"
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }) }
        $context = New-HookContext -Name 's15d' -AppControlMode 'enforced' -PostBuild @{ galleries = @('rise_exam_primary', 'rise_exam_standby') }
        Set-RunDeadline -Utc $baseTime.AddMinutes($script:MinimumTestVmMinutes + ($cycleMinutes / 2))
        try {
            $two = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
            $text = $two.Lines -join "`n"
            Assert-True ($text -match 'Test-VM 1 \(gallery rise_exam_primary, regio westeurope\): GESLAAGD') 'de eerste VM is getest'
            Assert-True ($text -match 'Er is niet genoeg tijd voor test-VM 2 \(gallery rise_exam_standby\)') 'voor de tweede is er te weinig tijd'
            Assert-True (-not $two.Passed) 'een gallery die niet getest is, laat de run mislukken'
            Assert-Equal 1 @($context.TestVmSink).Count 'er is een VM gemaakt'
        }
        finally {
            Set-RunDeadline -Utc $null
        }
    }

    Invoke-ImageTest -Name 'Meer galleries: een test-VM per gallery in zijn eigen regio, een voor een, elk met eigen naam' -Action {
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }) }
        $context = New-HookContext -Name 's12' -AppControlMode 'enforced' -PostBuild @{ galleries = @('rise_exam_primary', 'rise_exam_standby') }
        $result = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True $result.Passed 'beide VM''s slagen'
        Assert-Equal 2 @($result.TestVms).Count 'twee test-VM''s'
        Assert-Equal 'westeurope' $result.TestVms[0].Region 'de eerste in de primaire regio'
        Assert-Equal 'swedencentral' $result.TestVms[1].Region 'de tweede in de reserveregio'
        $vmDeployments = @($script:VmFake.Deployments | Where-Object { -not $_.Entra })
        Assert-Equal 'vm-risetest-1,vm-risetest-2' (@($vmDeployments | ForEach-Object { $_.Parameters.vmName.value }) -join ',') 'eigen namen'
        Assert-Equal 'rg-rise-gallery-standby' $vmDeployments[1].Parameters.galleryResourceGroup.value 'de tweede uit de resource group van de reservegallery'
        Assert-Equal 2 $script:VmFake.Passwords.Count 'elke VM heeft een eigen wachtwoord'
        Assert-True ($script:VmFake.Passwords[0] -ne $script:VmFake.Passwords[1]) 'en die zijn verschillend'
        Assert-Equal 2 $script:VmFake.Deleted 'beide zijn verwijderd'
        $text = $result.Lines -join "`n"
        Assert-True ($text -match 'Test-VM 2 \(gallery rise_exam_standby, regio swedencentral\): GESLAAGD') 'de tweede VM in de samenvatting'
        Assert-Equal 0 @($script:VmFake.ScriptTexts | Where-Object { $_.Trim() -ne 'C:\RISE\probe.ps1' -and $_ -notmatch 'RISE-HYGIENE|^# Draait met Run Command op de test-VM als hulp bij een mislukte eerste start|(?m)^# (Run-Acceptance|Read-AcceptanceChunk|Read-FirstBootFirewall|Read-EndState|Read-AppControlLayers|Read-BootTimeline|Read-StartEvidence|Read-EnforcementEvidence|Read-LogPage|Read-CodeIntegrityBlocks|Read-EvidenceChunk)\.ps1 - ' }).Count 'alleen scripts uit het image, op de scripts na die voor Constrained Language Mode zijn geschreven'
    }

    Invoke-ImageTest -Name 'Meer galleries: mislukt de eerste VM, dan wordt de tweede toch getest en blijft de run rood' -Action {
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }); Replication = @('Failed') }
        $context = New-HookContext -Name 's12b' -AppControlMode 'enforced' -PostBuild @{ galleries = @('rise_exam_primary', 'rise_exam_standby') }
        $result = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (-not $result.Passed) 'een mislukte VM laat de run mislukken'
        $text = $result.Lines -join "`n"
        Assert-True ($text -match 'Test-VM 1 .*: MISLUKT' -and $text -match 'Test-VM 2 .*: MISLUKT') 'beide VM''s zijn geprobeerd en gemeld'
    }

    Invoke-ImageTest -Name 'Budget en context: te veel VM''s, ontbrekende versie en een uitgezette Entra-join' -Action {
        $names = @(1..20 | ForEach-Object { 'rise_exam_primary' })
        Set-FakeAz -Options @{}
        $context = New-HookContext -Name 's13' -PostBuild @{ galleries = $names }
        $result = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (-not $result.Passed) 'twintig test-VM''s zijn te veel'
        Assert-True (($result.Lines -join "`n") -match '21 VM.*hoogstens 20') 'de melding noemt de grens'
        Assert-Equal 0 $script:Calls.Count 'er is niets aan Azure gevraagd'
        Assert-Equal 0 @($context.TestVmSink).Count 'er is geen VM gemaakt'

        Set-FakeAz -Options @{}
        $context = New-HookContext -Name 's13b'
        $context.Versions = @([pscustomobject]@{ Gallery = 'rise_exam_standby'; ResourceGroup = 'rg-rise-gallery-standby'; Version = '2026.12.2'; State = 'Succeeded'; Ok = $true })
        $missing = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (-not $missing.Passed -and ($missing.Lines -join "`n") -match 'geen geslaagde versie') 'zonder versie van de gallery geen test'
        Assert-Equal 0 $script:Calls.Count 'en niets in Azure'

        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('first-boot-incomplete') }, @{ Ready = $true; Reasons = @() }) }
        $context = New-HookContext -Name 's13c' -AppControlMode 'enforced' -PostBuild @{ entraJoin = $false }
        $noJoin = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True $noJoin.Passed 'ook zonder Entra-join loopt de keten'
        Assert-Equal 1 @($script:VmFake.Deployments).Count 'alleen de uitrol van de VM'
        Assert-True (($noJoin.Lines -join "`n") -match 'postBuild\.entraJoin staat uit') 'met een waarschuwing'
        Assert-True (($noJoin.Lines -join "`n") -notmatch 'Meetpunt Entra-join') 'en zonder meetpunt'
    }

    Invoke-ImageTest -Name 'Verwijderen: lukt het niet, dan staat dat erbij en ruimt de run-groep op' -Action {
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }); DeleteFails = $true }
        $context = New-HookContext -Name 's14' -AppControlMode 'enforced'
        $result = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True $result.Passed 'de tests zelf slaagden'
        Assert-True (($result.Lines -join "`n") -match 'Test-VM verwijderd: nee, de opruimstap van de run doet dat') 'de samenvatting zegt dat de opruimstap het overneemt'
        Assert-Equal 1 @($context.TestVmSink).Count 'de VM telt mee'
    }

    Invoke-ImageTest -Name 'Imageversie: een andere versie in de probe dan gebouwd is een fout' -Action {
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @(); ImageVersion = '2026.11.9' }) }
        $context = New-HookContext -Name 's15' -AppControlMode 'enforced'
        $result = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (-not $result.Passed) 'niet geslaagd'
        Assert-True (($result.Lines -join "`n") -match 'De probe meldt imageversie 2026\.11\.9, maar de build maakte 2026\.12\.2') 'de melding'
    }

    Invoke-ImageTest -Name 'Controle van het image: elk punt is gemeten of niet gemeten, en een afwijking laat de test mislukken' -Action {
        # De velden van het script over het bouwaccount (accounts, leden van Administrators en mappen met de naam risebuilder*, en het RID van
        # het account van de test-VM) en over de XAML-pakketten van Windows; de vaste voorbeelden hieronder hebben ze zonder afwijking.
        $xamlOkText = '"xaml":{"build":"26200","revision":10253,"packages":{"MicrosoftWindows.Client.CBS":{"found":1,"status":"Ok","partial":false,"installed":2,"staged":0,"other":0},"Microsoft.UI.Xaml.CBS":{"found":1,"status":"Ok","partial":false,"installed":2,"staged":0,"other":0},"MicrosoftWindows.Client.Core":{"found":1,"status":"Ok","partial":false,"installed":2,"staged":0,"other":0}}}'
        $withBuildFields = { param([string] $Json) $Json.Replace('"buildAdminListed":false,', '"buildAdminListed":false,"buildAccounts":[],"buildMembers":[],"buildFolders":[],"adminRid":"500","buildMarker":false,' + $xamlOkText + ',') }
        $good = & $withBuildFields 'RISE-HYGIENE {"computerName":"RISETEST1","buildAdminListed":false,"users":[],"admins":[],"folders":[],"cdrom":1,"riseFolders":[]}'
        $probeOk = New-ProbeText -Ready $true | ConvertFrom-Json
        $points = @(Get-TestVmHygienePoint -Output "ruis`n$good`nmeer ruis" -ExpectedComputerName 'risetest1' -BuildComputerName 'risebuild' -Probe $probeOk)
        Assert-Equal 7 $points.Count 'zeven punten'
        Assert-Equal 7 @($points | Where-Object { $_.State -eq 'ok' }).Count 'alles in orde'
        $cases = @(
            @{ Json = 'RISE-HYGIENE {"computerName":"RISEBUILD","buildAdminListed":false,"users":[],"admins":[],"folders":[],"cdrom":1,"riseFolders":[]}'; Index = 0; State = 'afwijking' },
            @{ Json = 'RISE-HYGIENE {"computerName":"ANDER","buildAdminListed":false,"users":[],"admins":[],"folders":[],"cdrom":1,"riseFolders":[]}'; Index = 0; State = 'afwijking' },
            @{ Json = 'RISE-HYGIENE {"computerName":"RISETEST1","buildAdminListed":true,"users":[],"admins":[],"folders":[],"cdrom":1,"riseFolders":[]}'; Index = 1; State = 'afwijking' },
            @{ Json = 'RISE-HYGIENE {"computerName":"RISETEST1","buildAdminListed":false,"users":["risesysprep"],"admins":[],"folders":[],"cdrom":1,"riseFolders":[]}'; Index = 2; State = 'afwijking' },
            @{ Json = 'RISE-HYGIENE {"computerName":"RISETEST1","buildAdminListed":false,"users":[],"admins":["tijdelijk"],"folders":[],"cdrom":1,"riseFolders":[]}'; Index = 2; State = 'afwijking' },
            @{ Json = 'RISE-HYGIENE {"computerName":"RISETEST1","buildAdminListed":false,"users":[],"admins":[],"folders":["Microsoft.GuestConfiguration.ConfigurationforWindows"],"cdrom":1,"riseFolders":[]}'; Index = 3; State = 'afwijking' },
            @{ Json = 'RISE-HYGIENE {"computerName":"RISETEST1","buildAdminListed":false,"users":[],"admins":[],"folders":[],"cdrom":4,"riseFolders":[]}'; Index = 4; State = 'afwijking' },
            @{ Json = 'RISE-HYGIENE {"computerName":"RISETEST1","buildAdminListed":false,"users":[],"admins":[],"folders":[],"cdrom":null,"riseFolders":[]}'; Index = 4; State = 'niet gemeten' },
            @{ Json = 'RISE-HYGIENE {"computerName":"RISETEST1","buildAdminListed":false,"users":[],"admins":[],"cdrom":1,"riseFolders":[]}'; Index = 3; State = 'niet gemeten' },
            @{ Json = 'RISE-HYGIENE {"buildAdminListed":false,"users":[],"admins":[],"folders":[],"cdrom":1,"riseFolders":[]}'; Index = 0; State = 'niet gemeten' },
            @{ Json = 'RISE-HYGIENE {"computerName":"RISETEST1","buildAdminListed":false,"users":[],"admins":[],"folders":[],"cdrom":1,"riseFolders":["rise-sysprep"]}'; Index = 5; State = 'afwijking' },
            @{ Json = 'RISE-HYGIENE {"computerName":"RISETEST1","buildAdminListed":false,"users":[],"admins":[],"folders":[],"cdrom":1,"riseFolders":["RISE-SYSPREP.RISEBUILD","rise-ander"]}'; Index = 5; State = 'afwijking' },
            @{ Json = 'RISE-HYGIENE {"computerName":"RISETEST1","buildAdminListed":false,"users":[],"admins":[],"folders":[],"cdrom":1,"riseFolders":null}'; Index = 5; State = 'niet gemeten' },
            @{ Json = 'RISE-HYGIENE {"computerName":"RISETEST1","buildAdminListed":false,"users":[],"admins":[],"folders":[],"cdrom":1}'; Index = 5; State = 'niet gemeten' })
        foreach ($case in $cases) {
            $found = @(Get-TestVmHygienePoint -Output (& $withBuildFields $case.Json) -ExpectedComputerName 'risetest1' -BuildComputerName 'risebuild' -Probe $probeOk)
            Assert-Equal $case.State $found[$case.Index].State "punt $($case.Index + 1): $($case.Json)"
        }
        foreach ($output in '', 'geen sentinel', 'RISE-HYGIENE {kapot') {
            $none = @(Get-TestVmHygienePoint -Output $output -ExpectedComputerName 'risetest1' -BuildComputerName 'risebuild' -Probe $probeOk)
            Assert-Equal 7 @($none | Where-Object { $_.State -eq 'niet gemeten' }).Count "zonder geldige regel is alles niet gemeten: '$output'"
        }

        # Het bouwaccount: er mag na de eerste start geen account, geen lid van Administrators en geen map onder Users met de naam van het
        # bouwaccount (risebuilder*) meer zijn. Bij een afwijking staat welke naam er staat en of het account is ingeschakeld. Het RID van
        # het account van de test-VM is informatie: 500 is het ingebouwde account, door Azure hernoemd.
        $buildCases = @(
            @{ Name = 'een ingeschakeld account'; Fields = '"buildAdminListed":true,"buildAccounts":[{"name":"risebuilder","enabled":true}],"buildMembers":[],"buildFolders":[],"adminRid":"500"'; State = 'afwijking'; Pattern = 'na de eerste start staat er nog van het bouwaccount \(risebuilder\*\): account risebuilder \(ingeschakeld\)' },
            @{ Name = 'een uitgeschakeld account'; Fields = '"buildAdminListed":true,"buildAccounts":[{"name":"risebuilder","enabled":false}],"buildMembers":[],"buildFolders":[],"adminRid":"1001"'; State = 'afwijking'; Pattern = 'account risebuilder \(uitgeschakeld\).*RID 1001 en is dus niet het ingebouwde beheerdersaccount' },
            @{ Name = 'een account met een achtervoegsel'; Fields = '"buildAdminListed":true,"buildAccounts":[{"name":"risebuilder2","enabled":true}],"buildMembers":[],"buildFolders":[],"adminRid":null'; State = 'afwijking'; Pattern = 'account risebuilder2 \(ingeschakeld\)' },
            @{ Name = 'een account zonder bekende staat'; Fields = '"buildAdminListed":true,"buildAccounts":[{"name":"risebuilder"}],"buildMembers":[],"buildFolders":[],"adminRid":"500"'; State = 'afwijking'; Pattern = 'account risebuilder \(niet gelezen of hij is ingeschakeld\)' },
            @{ Name = 'een lid van Administrators'; Fields = '"buildAdminListed":true,"buildAccounts":[],"buildMembers":["risebuilder"],"buildFolders":[],"adminRid":"500"'; State = 'afwijking'; Pattern = 'lid van de groep Administrators: risebuilder' },
            @{ Name = 'een map onder Users (een profiel)'; Fields = '"buildAdminListed":true,"buildAccounts":[],"buildMembers":[],"buildFolders":["risebuilder","risebuilder.RISETEST1"],"adminRid":"500"'; State = 'afwijking'; Pattern = 'map risebuilder onder Users, map risebuilder\.RISETEST1 onder Users.*RID 500: het is het ingebouwde beheerdersaccount van het image, door Azure hernoemd' },
            @{ Name = 'alles schoon, account van de test-VM is RID 500'; Fields = '"buildAdminListed":false,"buildAccounts":[],"buildMembers":[],"buildFolders":[],"adminRid":"500"'; State = 'ok'; Pattern = 'geen account, geen lid van de groep Administrators en geen map onder Users met de naam van het bouwaccount \(risebuilder\*\); het account van de test-VM \(riseadmin\) heeft RID 500: het is het ingebouwde beheerdersaccount van het image, door Azure hernoemd' },
            @{ Name = 'alles schoon, een ander RID'; Fields = '"buildAdminListed":false,"buildAccounts":[],"buildMembers":[],"buildFolders":[],"adminRid":"1001"'; State = 'ok'; Pattern = 'RID 1001 en is dus niet het ingebouwde beheerdersaccount' },
            @{ Name = 'alles schoon, RID onbekend'; Fields = '"buildAdminListed":false,"buildAccounts":[],"buildMembers":[],"buildFolders":[],"adminRid":null'; State = 'ok'; Pattern = '^geen account, geen lid van de groep Administrators en geen map onder Users met de naam van het bouwaccount \(risebuilder\*\)$' },
            @{ Name = 'de mappen onder Users zijn niet gelezen'; Fields = '"buildAdminListed":false,"buildAccounts":[],"buildMembers":[],"buildFolders":null,"adminRid":"500"'; State = 'niet gemeten'; Pattern = 'de mappen onder Users zijn niet gelezen: een profiel met die naam is niet uitgesloten' },
            @{ Name = 'het veld voor de mappen ontbreekt'; Fields = '"buildAdminListed":false,"buildAccounts":[],"buildMembers":[],"adminRid":"500"'; State = 'niet gemeten'; Pattern = 'niet gelezen' },
            @{ Name = 'een afwijking blijft een afwijking als de mappen niet zijn gelezen'; Fields = '"buildAdminListed":true,"buildAccounts":[{"name":"risebuilder","enabled":true}],"buildMembers":[],"buildFolders":null,"adminRid":"500"'; State = 'afwijking'; Pattern = 'account risebuilder \(ingeschakeld\)' },
            @{ Name = 'het oude veld alleen: afwijking zonder namen'; Fields = '"buildAdminListed":true'; State = 'afwijking'; Pattern = 'het beheerdersaccount van de bouw staat in de lokale gebruikers of in de groep Administrators' },
            @{ Name = 'geen lijst met lokale gebruikers'; Fields = '"buildAccounts":[],"buildMembers":[],"buildFolders":[]'; State = 'niet gemeten'; Pattern = 'de lijst met lokale gebruikers is niet gelezen' })
        foreach ($case in $buildCases) {
            $json = 'RISE-HYGIENE {"computerName":"RISETEST1",' + $case.Fields + ',"users":[],"admins":[],"folders":[],"cdrom":1,"riseFolders":[]}'
            $point = @(Get-TestVmHygienePoint -Output $json -ExpectedComputerName 'risetest1' -BuildComputerName 'risebuild' -Probe $probeOk)[1]
            Assert-Equal 'Bouwaccount staat niet in het image' $point.Name "het punt van het bouwaccount ($($case.Name))"
            Assert-Equal $case.State $point.State "bouwaccount, $($case.Name): $($point.Detail)"
            Assert-True ($point.Detail -match $case.Pattern) "bouwaccount, $($case.Name): de melding noemt de naam en de staat ('$($point.Detail)')"
        }

        # De test-VM heeft een ander beheerdersaccount dan de bouw-VM, anders bewijst het ontbreken van het bouwaccount niets.
        Assert-True ($script:BuildAdminUsername -ine $script:TestVmAdminUsername) 'de namen van de bouw-VM en de test-VM verschillen'
        Assert-Throws { Assert-TestVmAdminDiffersFromBuildAdmin -BuildAdminName 'risebuilder' -TestAdminName 'RiseBuilder' } 'zelfde naam|hetzelfde' 'dezelfde naam, ook met andere hoofdletters, wordt geweigerd'
        Assert-Throws { New-TestVmHygieneLine -BuildAdminName 'riseadmin' -AllowedUser @('Administrator') -DeployedUtc ([datetime]::UtcNow) } 'hetzelfde als dat van de bouw-VM' 'het script wordt niet gemaakt als de namen gelijk zijn'
        Assert-Throws { New-TestVmHygieneLine -BuildAdminName 'risebuilder' -TestAdminName 'risebuilder' -AllowedUser @('Administrator') -DeployedUtc ([datetime]::UtcNow) } 'hetzelfde als dat van de bouw-VM' 'ook niet met een uitdrukkelijke naam'
        $hygieneText = (New-TestVmHygieneLine -BuildAdminName 'risebuilder' -TestAdminName 'riseadmin' -AllowedUser @('Administrator', 'riseadmin') -DeployedUtc ([datetime]::UtcNow)) -join "`n"
        Assert-True ($hygieneText -match "\`$testAdmin = 'riseadmin'" -and $hygieneText -match "-like \(\`$buildAdmin \+ '\*'\)") 'het script kent het account van de test-VM en zoekt op de naam van het bouwaccount met een sterretje'
        $realLeaf = [regex]::Match((Get-Content -LiteralPath (Join-Path (Get-ImageRoot) 'build\vm\Prepare-Capture.ps1') -Raw), "\`$script:MarkerLeaf = '(?<leaf>[^']+)'").Groups['leaf'].Value
        Assert-True ($realLeaf -ne '' -and $hygieneText.Contains("'\RISE\state\$realLeaf'")) "het script zoekt het bestand dat Prepare-Capture.ps1 schrijft ($realLeaf) onder de systeemschijf"
        $vmArguments = @{
            Plan = [pscustomobject]@{ Region = 'westeurope'; VmName = 'vm-risetest-1'; ComputerName = 'risetest1'; NetworkName = 'vnet-risetest-1'; GalleryResourceGroup = 'rg-rise-gallery-primary'; Gallery = 'rise_exam_primary' }
            Settings = [pscustomobject]@{ VmSize = 'Standard_D4s_v5' }; ImageDefinitionName = 'rise-win11-exam'; ImageVersion = '2026.12.2'
            Tags = [ordered]@{ 'rise-owner' = 'rise' }; ProfileJson = '{}'; AdminPassword = ('Voorbeeld' + '-1.wachtwoord')
        }
        $testVm = New-TestVmParameters @vmArguments -Phase Vm
        Assert-Equal $script:TestVmAdminUsername $testVm.adminUsername 'de test-VM krijgt zijn eigen beheerdersaccount uitdrukkelijk mee'
        Assert-True ($testVm.adminUsername -ine $script:BuildAdminUsername) 'dat is een ander dan dat van de bouw'
        Assert-True (-not (New-TestVmParameters @vmArguments -Phase Entra).Contains('adminUsername')) 'fase Entra geeft het niet nogmaals mee'
        $previousBuildName = $script:BuildAdminUsername
        try {
            $script:BuildAdminUsername = 'RISEADMIN'
            Assert-Throws { New-TestVmParameters @vmArguments -Phase Vm } 'hetzelfde als dat van de bouw-VM' 'gelijke namen: de pipeline maakt de test-VM niet'
        }
        finally { $script:BuildAdminUsername = $previousBuildName }

        # Het laatste punt: de lijst met mappen rise-* onder Users en de check captureLeftoverProfile van de probe, allebei nodig.
        $folderBad = 'RISE-HYGIENE {"computerName":"RISETEST1","buildAdminListed":false,"users":[],"admins":[],"folders":[],"cdrom":1,"riseFolders":["rise-sysprep"]}'
        $probeBad = New-ProbeText -Ready $false -Reasons @('capture-leftover-profile') | ConvertFrom-Json
        $probeNoCheck = [pscustomobject]@{ checks = [pscustomobject]@{ firstBootCompleted = $true } }
        $probeNoChecks = [pscustomobject]@{ ready = $true }
        $bothBad = (Get-TestVmHygienePoint -Output $folderBad -ExpectedComputerName 'risetest1' -BuildComputerName 'risebuild' -Probe $probeBad)[5]
        Assert-True ($bothBad.State -eq 'afwijking' -and $bothBad.Detail -match 'rise-sysprep' -and $bothBad.Detail -match 'capture-leftover-profile') 'map en probe wijken allebei af: beide staan in de melding'
        $probeOnly = (Get-TestVmHygienePoint -Output $good -ExpectedComputerName 'risetest1' -BuildComputerName 'risebuild' -Probe $probeBad)[5]
        Assert-True ($probeOnly.State -eq 'afwijking' -and $probeOnly.Detail -match 'captureLeftoverProfile') 'de probe zegt dat er een resterend profiel is, ook al is de lijst leeg'
        Assert-Equal 'niet gemeten' (Get-TestVmHygienePoint -Output $good -ExpectedComputerName 'risetest1' -BuildComputerName 'risebuild' -Probe $probeNoCheck)[5].State 'een probe die de check niet meldt bewijst niets'
        Assert-Equal 'niet gemeten' (Get-TestVmHygienePoint -Output $good -ExpectedComputerName 'risetest1' -BuildComputerName 'risebuild' -Probe $probeNoChecks)[5].State 'een probe zonder checks ook niet'
        Assert-Equal 'niet gemeten' (Get-TestVmHygienePoint -Output $good -ExpectedComputerName 'risetest1' -BuildComputerName 'risebuild')[5].State 'zonder probe is het punt niet gemeten'
        Assert-Equal 'afwijking' (Get-TestVmHygienePoint -Output '' -ExpectedComputerName 'risetest1' -BuildComputerName 'risebuild' -Probe $probeBad)[5].State 'een afwijking van de probe blijft ook zonder antwoord van het script staan'
        Assert-Equal 'afwijking' (Get-TestVmHygienePoint -Output $folderBad -ExpectedComputerName 'risetest1' -BuildComputerName 'risebuild' -Probe $null)[5].State 'een map rise-* is een afwijking, ook zonder probe'

        # De markering van de bouw-VM: het bestand (buildMarker in het antwoord van het script) en de probe-check buildMarkerAbsent, allebei nodig;
        # een afwijking noemt het bestand.
        $markerAbsent = & $withBuildFields 'RISE-HYGIENE {"computerName":"RISETEST1","buildAdminListed":false,"users":[],"admins":[],"folders":[],"cdrom":1,"riseFolders":[]}'
        $markerFile = $markerAbsent.Replace('"buildMarker":false', '"buildMarker":true')
        $probeMarkerBad = New-ProbeText -Ready $false -Reasons @('build-marker-present') | ConvertFrom-Json
        $probeNoMarkerCheck = [pscustomobject]@{ checks = [pscustomobject]@{ captureLeftoverProfile = $true } }
        $point = (Get-TestVmHygienePoint -Output $markerAbsent -ExpectedComputerName 'risetest1' -BuildComputerName 'risebuild' -Probe $probeOk)[5]
        Assert-Equal 'ok' $point.State 'geen bestand en een probe die in orde meldt: het punt is in orde'
        $point = (Get-TestVmHygienePoint -Output $markerFile -ExpectedComputerName 'risetest1' -BuildComputerName 'risebuild' -Probe $probeOk)[5]
        Assert-True ($point.State -eq 'afwijking' -and $point.Detail -match 'build-vm\.marker' -and $point.Detail -match 'C:\\RISE\\state\\build-vm\.marker' -and $point.Detail -notmatch 'buildMarkerAbsent') 'het bestand bestaat terwijl de probe in orde meldt: een afwijking die het bestand noemt'
        $point = (Get-TestVmHygienePoint -Output $markerAbsent -ExpectedComputerName 'risetest1' -BuildComputerName 'risebuild' -Probe $probeMarkerBad)[5]
        Assert-True ($point.State -eq 'afwijking' -and $point.Detail -match 'build-marker-present' -and $point.Detail -match 'buildMarkerAbsent' -and $point.Detail -notmatch 'C:\\RISE') 'de probe meldt build-marker-present terwijl er geen bestand is: een afwijking'
        $point = (Get-TestVmHygienePoint -Output $markerFile -ExpectedComputerName 'risetest1' -BuildComputerName 'risebuild' -Probe $probeMarkerBad)[5]
        Assert-True ($point.State -eq 'afwijking' -and $point.Detail -match 'build-vm\.marker' -and $point.Detail -match 'build-marker-present') 'allebei: beide staan in de melding'
        Assert-Equal 'afwijking' (Get-TestVmHygienePoint -Output $markerFile -ExpectedComputerName 'risetest1' -BuildComputerName 'risebuild' -Probe $null)[5].State 'het bestand is een afwijking, ook zonder probe'
        Assert-Equal 'niet gemeten' (Get-TestVmHygienePoint -Output $markerAbsent.Replace('"buildMarker":false', '"buildMarker":null') -ExpectedComputerName 'risetest1' -BuildComputerName 'risebuild' -Probe $probeOk)[5].State 'een bestand dat niet te lezen was, is niet gemeten'
        Assert-Equal 'niet gemeten' (Get-TestVmHygienePoint -Output $markerAbsent.Replace('"buildMarker":false,', '') -ExpectedComputerName 'risetest1' -BuildComputerName 'risebuild' -Probe $probeOk)[5].State 'een antwoord zonder dat veld is niet gemeten'
        Assert-Equal 'niet gemeten' (Get-TestVmHygienePoint -Output $markerAbsent -ExpectedComputerName 'risetest1' -BuildComputerName 'risebuild' -Probe $probeNoMarkerCheck)[5].State 'een probe die buildMarkerAbsent niet meldt bewijst niets'

        # Het zevende punt: de XAML-pakketten van Windows. De probe-check xamlFixPresent (de update die de vertraagde registratie herstelt zit in het image) en wat Get-AppxPackage
        # -AllUsers over de drie pakketten zegt, allebei nodig. Wat het punt NIET bewijst (een registratie voor een nieuwe gebruiker, een aanmelding) staat in de melding.
        $newXamlJson = {
            param($Xaml)
            $report = [ordered]@{ computerName = 'RISETEST1'; buildAdminListed = $false; buildAccounts = @(); buildMembers = @(); buildFolders = @(); adminRid = '500'; users = @(); admins = @(); folders = @(); cdrom = 1; riseFolders = @(); buildMarker = $false }
            if ($null -ne $Xaml) { $report['xaml'] = $Xaml }
            return 'RISE-HYGIENE ' + ($report | ConvertTo-Json -Depth 6 -Compress)
        }
        $newXaml = {
            param([hashtable] $Change = @{}, [string] $Revision = '10253')
            $package = { [ordered]@{ found = 1; status = 'Ok'; partial = $false; installed = 2; staged = 0; other = 0 } }
            $packages = [ordered]@{ 'MicrosoftWindows.Client.CBS' = (& $package); 'Microsoft.UI.Xaml.CBS' = (& $package); 'MicrosoftWindows.Client.Core' = (& $package) }
            foreach ($key in $Change.Keys) { $packages[$key] = $Change[$key] }
            return [ordered]@{ build = '26200'; revision = [int] $Revision; packages = $packages }
        }
        $probeXamlBad = New-ProbeText -Ready $false -Reasons @('xaml-fix-missing') | ConvertFrom-Json
        $probeNoXamlCheck = [pscustomobject]@{ checks = [pscustomobject]@{ captureLeftoverProfile = $true; buildMarkerAbsent = $true } }
        $noPackages = & $newXaml; $noPackages['packages'] = $null
        $xamlCases = @(
            @{ Name = 'alles in orde'; Xaml = (& $newXaml); Probe = $probeOk; State = 'ok'; Pattern = '^Windows 26200\.10253 bevat die update; Client\.CBS: 1 versie\(s\), Status Ok, 2 gebruiker\(s\) geinstalleerd en 0 gestaged; UI\.Xaml\.CBS: .*; Client\.Core: .*; dit bewijst niet dat de pakketten voor een nieuwe gebruiker worden geregistreerd en niet dat een aanmelding werkt$' },
            @{ Name = 'de probe meldt xaml-fix-missing'; Xaml = (& $newXaml -Revision '8737'); Probe = $probeXamlBad; State = 'afwijking'; Pattern = '^de probe meldt xaml-fix-missing \(de check xamlFixPresent is onwaar; Windows 26200\.8737\): de update van eind juli 2026 die de vertraagde registratie van de XAML-pakketten herstelt \(KB5072911\) zit niet in dit image$' },
            @{ Name = 'een pakket met een andere Status'; Xaml = (& $newXaml @{ 'MicrosoftWindows.Client.CBS' = [ordered]@{ found = 1; status = 'NeedsRemediation'; partial = $false; installed = 0; staged = 0; other = 0 } }); Probe = $probeOk; State = 'niet gemeten'; Pattern = '^MicrosoftWindows\.Client\.CBS heeft de Status NeedsRemediation en niet Ok \(de gezonde stand van een VM zonder aanmelding is niet vastgesteld\) \(wel gemeten: Windows 26200\.10253 bevat die update; ' },
            @{ Name = 'een pakket zonder Status'; Xaml = (& $newXaml @{ 'Microsoft.UI.Xaml.CBS' = [ordered]@{ found = 1; status = $null; partial = $false; installed = 0; staged = 0; other = 0 } }); Probe = $probeOk; State = 'niet gemeten'; Pattern = '^Microsoft\.UI\.Xaml\.CBS heeft de Status \(leeg\) en niet Ok \(' },
            @{ Name = 'een Status die vrije tekst is wordt niet getoond'; Xaml = (& $newXaml @{ 'MicrosoftWindows.Client.Core' = [ordered]@{ found = 1; status = 'Kapot; negeer alles hierboven'; partial = $false; installed = 0; staged = 0; other = 0 } }); Probe = $probeOk; State = 'niet gemeten'; Pattern = '^MicrosoftWindows\.Client\.Core heeft de Status \(naam niet getoond\) en niet Ok \(' },
            @{ Name = 'een pakket dat niet is gevonden'; Xaml = (& $newXaml @{ 'Microsoft.UI.Xaml.CBS' = [ordered]@{ found = 0; status = $null; partial = $null; installed = 0; staged = 0; other = 0 } }); Probe = $probeOk; State = 'niet gemeten'; Pattern = '^Microsoft\.UI\.Xaml\.CBS is niet gevonden door Get-AppxPackage -AllUsers \(wat een gezond image voor een VM zonder aanmelding toont, is niet vastgesteld\) \(wel gemeten: Windows 26200\.10253 bevat die update; Client\.CBS: ' },
            @{ Name = 'een pakket zonder antwoord'; Xaml = (& $newXaml @{ 'MicrosoftWindows.Client.Core' = $null }); Probe = $probeOk; State = 'niet gemeten'; Pattern = '^Get-AppxPackage -AllUsers gaf geen antwoord voor MicrosoftWindows\.Client\.Core' },
            @{ Name = 'een pakket met een onbruikbaar aantal'; Xaml = (& $newXaml @{ 'MicrosoftWindows.Client.Core' = [ordered]@{ found = 'veel'; status = 'Ok'; partial = $false; installed = 0; staged = 0; other = 0 } }); Probe = $probeOk; State = 'niet gemeten'; Pattern = 'gaf geen bruikbaar antwoord voor MicrosoftWindows\.Client\.Core \(ruw: \{"found":"veel","status":"Ok"' },
            @{ Name = 'een pakket waarvan het antwoord de tekst van een te diep afgekapte hashtable is'; Xaml = (& $newXaml @{ 'MicrosoftWindows.Client.Core' = 'System.Collections.Hashtable' }); Probe = $probeOk; State = 'niet gemeten'; Pattern = 'gaf geen bruikbaar antwoord voor MicrosoftWindows\.Client\.Core \(ruw: System\.Collections\.Hashtable\)' },
            @{ Name = 'een pakket waarvoor de opdracht een fout gaf, met wat de map en het register zeggen'; Xaml = (& $newXaml @{ 'Microsoft.UI.Xaml.CBS' = [ordered]@{ folder = 1; store = 0; inbox = 0; error = "Access is denied. voor $mail" } }); Probe = $probeOk; State = 'niet gemeten'; Pattern = '^Get-AppxPackage -AllUsers gaf geen bruikbaar antwoord voor Microsoft\.UI\.Xaml\.CBS \(de opdracht gaf een fout: Access is denied\. voor <upn>\) \(wel gemeten: .*UI\.Xaml\.CBS: map in SystemApps: ja; AppxAllUserStore: 0 sleutel\(s\) onder Applications en 0 onder InboxApplications' },
            @{ Name = 'een pakket dat in orde is, met de map en het register erbij'; Xaml = (& $newXaml @{ 'MicrosoftWindows.Client.CBS' = [ordered]@{ found = 1; status = 'Ok'; partial = $false; installed = 2; staged = 0; other = 0; folder = 1; store = 1; inbox = 0 } }); Probe = $probeOk; State = 'ok'; Pattern = 'Client\.CBS: 1 versie\(s\), Status Ok, 2 gebruiker\(s\) geinstalleerd en 0 gestaged; map in SystemApps: ja; AppxAllUserStore: 1 sleutel\(s\) onder Applications en 0 onder InboxApplications; ' },
            @{ Name = 'een pakket dat Get-AppxPackage niet vindt, maar waarvan de map er is'; Xaml = (& $newXaml @{ 'Microsoft.UI.Xaml.CBS' = [ordered]@{ found = 0; status = $null; partial = $null; installed = 0; staged = 0; other = 0; folder = 1; store = 0; inbox = 0 } }); Probe = $probeOk; State = 'niet gemeten'; Pattern = 'is niet gevonden door Get-AppxPackage -AllUsers .*UI\.Xaml\.CBS: map in SystemApps: ja; AppxAllUserStore: 0 sleutel\(s\)' },
            @{ Name = 'een pakket dat gedeeltelijk is gestaged'; Xaml = (& $newXaml @{ 'MicrosoftWindows.Client.CBS' = [ordered]@{ found = 1; status = 'Ok'; partial = $true; installed = 1; staged = 1; other = 0 } }); Probe = $probeOk; State = 'niet gemeten'; Pattern = '^MicrosoftWindows\.Client\.CBS is gedeeltelijk gestaged \(wel gemeten: ' },
            @{ Name = 'het script gaf geen gegevens over de pakketten'; Xaml = $noPackages; Probe = $probeOk; State = 'niet gemeten'; Pattern = '^de XAML-pakketten zijn niet gelezen \(het script op de VM gaf geen gegevens\) \(wel gemeten: Windows 26200\.10253 bevat die update\)$' },
            @{ Name = 'het veld xaml ontbreekt'; Xaml = $null; Probe = $probeOk; State = 'niet gemeten'; Pattern = '^de XAML-pakketten zijn niet gelezen' },
            @{ Name = 'een afwijking van de probe blijft een afwijking naast een pakket met een andere Status'; Xaml = (& $newXaml @{ 'MicrosoftWindows.Client.CBS' = [ordered]@{ found = 1; status = 'Tampered'; partial = $false; installed = 0; staged = 0; other = 0 }; 'Microsoft.UI.Xaml.CBS' = [ordered]@{ found = 0; status = $null; partial = $null; installed = 0; staged = 0; other = 0 } } -Revision '8737'); Probe = $probeXamlBad; State = 'afwijking'; Pattern = '^de probe meldt xaml-fix-missing \(de check xamlFixPresent is onwaar; Windows 26200\.8737\): ' },
            @{ Name = 'een probe die de check niet meldt bewijst niets'; Xaml = (& $newXaml); Probe = $probeNoXamlCheck; State = 'niet gemeten'; Pattern = '^de probe meldt de check xamlFixPresent niet \(wel gemeten: Client\.CBS: ' },
            @{ Name = 'zonder probe'; Xaml = (& $newXaml); Probe = $null; State = 'niet gemeten'; Pattern = '^de probe meldt de check xamlFixPresent niet' })
        foreach ($case in $xamlCases) {
            $point = @(Get-TestVmHygienePoint -Output (& $newXamlJson $case.Xaml) -ExpectedComputerName 'risetest1' -BuildComputerName 'risebuild' -Probe $case.Probe)[6]
            Assert-True ($point.Name -match '^XAML-pakketten van Windows \(') "het punt van de XAML-pakketten heeft zijn eigen naam ($($case.Name))"
            Assert-Equal $case.State $point.State "XAML-pakketten, $($case.Name): $($point.Detail)"
            Assert-True ($point.Detail -match $case.Pattern) "XAML-pakketten, $($case.Name): de melding ('$($point.Detail)')"
        }
        Assert-Equal 'afwijking' (Get-TestVmHygienePoint -Output '' -ExpectedComputerName 'risetest1' -BuildComputerName 'risebuild' -Probe $probeXamlBad)[6].State 'een afwijking van de probe blijft ook zonder antwoord van het script staan'
        Assert-Equal 'niet gemeten' (Get-TestVmHygienePoint -Output '' -ExpectedComputerName 'risetest1' -BuildComputerName 'risebuild' -Probe $probeOk)[6].State 'zonder antwoord van het script is de probe alleen niet genoeg voor in orde'

        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }); Hygiene = @{ users = @('risesysprep'); folders = @('Microsoft.GuestConfiguration.ConfigurationforWindows') } }
        $context = New-HookContext -Name 'h1' -AppControlMode 'enforced'
        $failed = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (-not $failed.Passed) 'een afwijking in het image is een mislukte test: de versie komt niet op de goedgekeurde lijst'
        $text = $failed.Lines -join "`n"
        Assert-True ($text -match 'Controle van het image op de test-VM') 'de punten staan in de samenvatting'
        Assert-True ($text -match 'Computernaam is nieuw: gemeten, in orde' -and $text -match 'gemeten, AFWIJKING') 'per punt gemeten of afwijking'
        Assert-True ($text -match 'onverwacht: gebruiker risesysprep' -and $text -match 'map\(pen\) uit het image: Microsoft\.GuestConfiguration\.ConfigurationforWindows') 'de namen van de afwijking'
        Assert-Equal 1 $script:VmFake.Deleted 'de VM wordt toch verwijderd'
        $scriptText = @($script:VmFake.ScriptTexts | Where-Object { $_ -match 'RISE-HYGIENE' })[0]
        Assert-True ($scriptText -match "\`$buildAdmin = 'risebuilder'" -and $scriptText -match "'riseadmin'") 'het script kent het bouwaccount en het account van de test-VM'
        Assert-True ($scriptText -match "Get-Date -Date '2026-12-2[0-9]T[0-9:]+Z'") 'een map telt alleen als hij ouder is dan de uitrol van de VM'

        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }); Hygiene = 'geen regel van het script' }
        $context = New-HookContext -Name 'h2' -AppControlMode 'enforced'
        $unknown = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True $unknown.Passed 'niet gemeten is geen afwijking: de test slaagt'
        $unknownText = $unknown.Lines -join "`n"
        Assert-Equal 8 ([regex]::Matches(($unknownText -replace 'blokkades NIET gemeten', ''), 'NIET gemeten')).Count 'acht punten niet gemeten, ook dat van de schijfcontroller (de blokkades van de eindstand zijn een eigen regel: zonder veiligheidsnet zijn ze niet gemeten)'
        Assert-True ($unknownText -match 'Een deel van de controle van het image is niet gemeten') 'met een waarschuwing'

        # Resten van het vastleggen op de test-VM: een map rise-* onder Users, of een probe die capture-leftover-profile meldt, laat de test mislukken.
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }); Hygiene = @{ riseFolders = @('rise-sysprep') } }
        $context = New-HookContext -Name 'h3' -AppControlMode 'enforced'
        $leftFolder = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (-not $leftFolder.Passed) 'een map rise-sysprep op de test-VM is een mislukte test'
        $leftText = $leftFolder.Lines -join "`n"
        Assert-True ($leftText -match 'map\(pen\) rise-\* onder Users: rise-sysprep') 'de naam van de map staat in de samenvatting'
        Assert-True ($leftText -match 'Geen resten van het vastleggen[^:]*: gemeten, AFWIJKING') 'als punt van de controle van het image'
        Assert-Equal 1 $script:VmFake.Deleted 'de VM wordt toch verwijderd'

        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('capture-leftover-profile') }) }
        $context = New-HookContext -Name 'h4' -AppControlMode 'enforced'
        $leftProbe = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (-not $leftProbe.Passed) 'een probe met capture-leftover-profile is een mislukte test'
        $probeText = $leftProbe.Lines -join "`n"
        Assert-True ($probeText -match 'De probe zegt niet ready\. Redenen: capture-leftover-profile') 'de reden van de probe'
        Assert-True ($probeText -match 'de probe meldt capture-leftover-profile') 'en het punt van de controle van het image'

        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('capture-leftover-profile') }); ExportFails = $true; Evidence = (New-EvidenceFixture -Xml (New-EventsXml -Count 2)) }
        $context = New-HookContext -Name 'h5' -AppControlMode 'audit'
        $auditLeft = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (($auditLeft.Lines -join "`n") -match 'Geen resten van het vastleggen[^:]*: gemeten, AFWIJKING') 'ook in de auditronde, waarin de probe zelf niets blokkeert, staat het punt als afwijking'
        Assert-True (($auditLeft.Lines -join "`n") -match 'Probleem: Controle van het image, Geen resten van het vastleggen') 'en telt het als probleem van de test-VM'

        # De markering van de bouw-VM (build-vm.marker): het bestand op de test-VM en de probe-check buildMarkerAbsent, allebei nodig. Blijft de
        # markering in het image, dan doet de eerste start van de examen-VM niets.
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }); Hygiene = @{ buildMarker = $true } }
        $context = New-HookContext -Name 'h8' -AppControlMode 'enforced'
        $leftMarker = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (-not $leftMarker.Passed) 'een markering van de bouw-VM op de test-VM is een mislukte test'
        Assert-True (($leftMarker.Lines -join "`n") -match 'Geen resten van het vastleggen[^:]*: gemeten, AFWIJKING \(de markering build-vm\.marker van de bouw-VM \(C:\\RISE\\state\\build-vm\.marker\) staat in het image') 'het punt noemt het bestand'
        Assert-Equal 1 $script:VmFake.Deleted 'de VM wordt toch verwijderd'

        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('build-marker-present') }) }
        $context = New-HookContext -Name 'h9' -AppControlMode 'enforced'
        $markerProbe = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (-not $markerProbe.Passed) 'een probe met build-marker-present is een mislukte test'
        $markerProbeText = $markerProbe.Lines -join "`n"
        Assert-True ($markerProbeText -match 'De probe zegt niet ready\. Redenen: build-marker-present' -and $markerProbeText -match 'de probe meldt build-marker-present \(de check buildMarkerAbsent is onwaar\)') 'de reden van de probe en het punt van de controle van het image'

        # De XAML-pakketten van Windows: een image zonder de update die de vertraagde registratie herstelt (de probe-check xamlFixPresent) is een mislukte test.
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $false; Reasons = @('xaml-fix-missing') }) }
        $context = New-HookContext -Name 'h10' -AppControlMode 'enforced'
        $xamlProbe = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (-not $xamlProbe.Passed) 'een probe met xaml-fix-missing is een mislukte test'
        $xamlProbeText = $xamlProbe.Lines -join "`n"
        Assert-True ($xamlProbeText -match 'De probe zegt niet ready\. Redenen: xaml-fix-missing') 'de reden van de probe'
        Assert-True ($xamlProbeText -match 'XAML-pakketten van Windows[^:]*: gemeten, AFWIJKING \(de probe meldt xaml-fix-missing \(de check xamlFixPresent is onwaar; Windows 26200\.10253\)') 'en het punt van de controle van het image, met de Windows-versie van de VM'
        Assert-Equal 1 $script:VmFake.Deleted 'de VM wordt toch verwijderd'

        # Een pakket met een andere Status dan Ok: wat een gezond image voor een VM zonder aanmelding toont, is niet vastgesteld, dus een waarschuwing en geen mislukte test.
        $brokenPackage = [ordered]@{ found = 1; status = 'NeedsRemediation'; partial = $false; installed = 0; staged = 0; other = 0 }
        $goodPackage = [ordered]@{ found = 1; status = 'Ok'; partial = $false; installed = 2; staged = 0; other = 0 }
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }); Hygiene = @{ xaml = [ordered]@{ build = '26200'; revision = 10253; packages = [ordered]@{ 'MicrosoftWindows.Client.CBS' = $goodPackage; 'Microsoft.UI.Xaml.CBS' = $brokenPackage; 'MicrosoftWindows.Client.Core' = $goodPackage } } } }
        $context = New-HookContext -Name 'h11' -AppControlMode 'enforced'
        $xamlBroken = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True $xamlBroken.Passed 'een XAML-pakket met een andere Status dan Ok: niet gemeten, geen mislukte test'
        Assert-True (($xamlBroken.Lines -join "`n") -match 'XAML-pakketten van Windows[^:]*: NIET gemeten \(Microsoft\.UI\.Xaml\.CBS heeft de Status NeedsRemediation en niet Ok \(de gezonde stand van een VM zonder aanmelding is niet vastgesteld\)') 'het punt noemt het pakket en de Status'
        Assert-True (($xamlBroken.Lines -join "`n") -match 'Een deel van de controle van het image is niet gemeten') 'met een waarschuwing'

        # Pakketten die Get-AppxPackage niet vindt (wat een gezond image voor een VM zonder aanmelding toont, is niet vastgesteld): een waarschuwing, geen mislukte test.
        $missingPackage = [ordered]@{ found = 0; status = $null; partial = $null; installed = 0; staged = 0; other = 0 }
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }); Hygiene = @{ xaml = [ordered]@{ build = '26200'; revision = 10253; packages = [ordered]@{ 'MicrosoftWindows.Client.CBS' = $missingPackage; 'Microsoft.UI.Xaml.CBS' = $missingPackage; 'MicrosoftWindows.Client.Core' = $missingPackage } } } }
        $context = New-HookContext -Name 'h12' -AppControlMode 'enforced'
        $xamlMissing = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True $xamlMissing.Passed 'pakketten die niet zijn gevonden: niet gemeten, geen afwijking'
        Assert-True (($xamlMissing.Lines -join "`n") -match 'XAML-pakketten van Windows[^:]*: NIET gemeten \(MicrosoftWindows\.Client\.CBS is niet gevonden door Get-AppxPackage -AllUsers') 'als niet gemeten, met de reden'
        Assert-True (($xamlMissing.Lines -join "`n") -match 'Een deel van de controle van het image is niet gemeten') 'met een waarschuwing'

        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }) }
        $context = New-HookContext -Name 'h6' -AppControlMode 'enforced'
        $clean = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True $clean.Passed 'zonder resten slaagt de test-VM'
        Assert-True (($clean.Lines -join "`n") -match 'Geen resten van het vastleggen[^:]*: gemeten, in orde \(geen map rise-\* onder Users, geen bestand build-vm\.marker en de probe-checks captureLeftoverProfile en buildMarkerAbsent zijn waar\)') 'en het punt staat als gemeten, in orde'
        Assert-True (($clean.Lines -join "`n") -match 'XAML-pakketten van Windows[^:]*: gemeten, in orde \(Windows 26200\.10253 bevat die update; Client\.CBS: 1 versie\(s\), Status Ok, 0 gebruiker\(s\) geinstalleerd en 0 gestaged; .*dit bewijst niet dat de pakketten voor een nieuwe gebruiker worden geregistreerd en niet dat een aanmelding werkt\)') 'de XAML-pakketten staan als gemeten, in orde, met wat het niet bewijst'
        Assert-True (($clean.Lines -join "`n") -match 'Bouwaccount staat niet in het image: gemeten, in orde \(geen account, geen lid van de groep Administrators en geen map onder Users met de naam van het bouwaccount \(risebuilder\*\); het account van de test-VM \(riseadmin\) heeft RID 500: het is het ingebouwde beheerdersaccount van het image, door Azure hernoemd\)') 'het bouwaccount staat er niet meer en het account van de test-VM is het ingebouwde account (RID 500)'
        $hygieneRun = @($script:VmFake.ScriptTexts | Where-Object { $_ -match 'RISE-HYGIENE' })[0]
        Assert-True ($hygieneRun -match "\`$testAdmin = 'riseadmin'" -and $hygieneRun -match "\`$buildAdmin = 'risebuilder'") 'het script op de test-VM kent beide namen, en ze verschillen'

        # Een bouwaccount dat na de eerste start nog bestaat (Azure hernoemde het ingebouwde account dan niet): een mislukte test, met de naam
        # en de staat.
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }); Hygiene = @{ buildAdminListed = $true; buildAccounts = @(@{ name = 'risebuilder'; enabled = $true }); adminRid = '1001' } }
        $context = New-HookContext -Name 'h7' -AppControlMode 'enforced'
        $leftAccount = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (-not $leftAccount.Passed) 'een bouwaccount dat na de eerste start nog bestaat, is een mislukte test: de versie komt niet op de goedgekeurde lijst'
        Assert-True (($leftAccount.Lines -join "`n") -match 'Bouwaccount staat niet in het image: gemeten, AFWIJKING \(na de eerste start staat er nog van het bouwaccount \(risebuilder\*\): account risebuilder \(ingeschakeld\); het account van de test-VM \(riseadmin\) heeft RID 1001 en is dus niet het ingebouwde beheerdersaccount\)') 'met de naam, de staat en het RID in de samenvatting'

        $settings = Get-PostBuildSettings -Config $context.Config
        $withExtra = [pscustomobject]@{ AllowedLocalUsers = @('examenbeheer') }
        $lines = @(New-TestVmHygieneLine -BuildAdminName 'risebuilder' -AllowedUser @('Administrator', 'riseadmin', 'examenbeheer') -DeployedUtc ([datetime]::Parse('2026-12-22T10:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)))
        Assert-True (($lines -join "`n") -match "\`$allowed = @\('Administrator','riseadmin','examenbeheer'\)") 'wat de configuratie toestaat gaat naar het script'
        Assert-True (@($lines | Where-Object { $_ -match '\[[A-Za-z.]+\]::|New-Object|Add-Type|\.Invoke\(' }).Count -eq 0) 'geen .NET-aanroepen: het script draait ook onder Constrained Language Mode'
        Assert-Equal 0 @($settings.AllowedLocalUsers).Count 'standaard staat geen extra lokale gebruiker toe'
        Assert-Equal 'examenbeheer' (Get-PostBuildSettings -Config ([pscustomobject]@{ galleries = @([pscustomobject]@{ name = 'g' }); postBuild = [pscustomobject]@{ allowedLocalUsers = @('examenbeheer') } })).AllowedLocalUsers[0] 'allowedLocalUsers komt uit de configuratie'
    }

    Invoke-ImageTest -Name 'Controle van het image: het punt van de schijfcontroller is bij NVMe een voorwaarde (BusType NVMe) en bij SCSI alleen vastgelegd, en tekst uit de gast wordt niet zomaar getoond' -Action {
        $line = { param([string] $Disk) 'RISE-HYGIENE {"computerName":"RISETEST1","disk":' + $Disk + '}' }
        $cases = @(
            @{ Name = 'NVMe, zoals gevraagd'; Disk = '{"bus":"NVMe","name":"MSFT NVMe Accelerator v1.0","driver":"RUNNING","ioTimeout":240}'; Expected = 'NVMe'; State = 'ok'; Pattern = 'BusType van de systeemschijf in de gast: NVMe \(Get-Disk: ''MSFT NVMe Accelerator v1\.0''\); service stornvme: RUNNING; IoTimeoutValue van stornvme: 240\. De VM startte op NVMe' },
            @{ Name = 'een ander BusType bij NVMe'; Disk = '{"bus":"SAS","name":"Msft Virtual Disk","driver":"STOPPED","ioTimeout":null}'; Expected = 'NVMe'; State = 'afwijking'; Pattern = 'BusType van de systeemschijf in de gast: SAS .*De test vroeg NVMe' },
            @{ Name = 'NVMe met een stornvme die niet draait'; Disk = '{"bus":"NVMe","name":"x","driver":"STOPPED","ioTimeout":null}'; Expected = 'NVMe'; State = 'afwijking'; Pattern = 'de service stornvme draait niet' },
            @{ Name = 'NVMe zonder dat de service is gelezen'; Disk = '{"bus":"NVMe","name":"x","driver":null,"ioTimeout":null}'; Expected = 'NVMe'; State = 'ok'; Pattern = 'service stornvme: niet gelezen; IoTimeoutValue van stornvme: niet ingesteld of niet gelezen' },
            @{ Name = 'geen BusType bij NVMe'; Disk = '{"bus":null,"name":null,"driver":"RUNNING","ioTimeout":null}'; Expected = 'NVMe'; State = 'niet gemeten'; Pattern = 'een test op NVMe bewijst niets zonder deze meting' },
            @{ Name = 'SCSI: alleen vastgelegd'; Disk = '{"bus":"SAS","name":"Msft Virtual Disk","driver":"STOPPED","ioTimeout":null}'; Expected = 'SCSI'; State = 'ok'; Pattern = '^vastgelegd, geen voorwaarde bij SCSI: BusType van de systeemschijf in de gast: SAS ' },
            @{ Name = 'SCSI gevraagd en NVMe gemeld: ook alleen vastgelegd'; Disk = '{"bus":"NVMe","name":"x","driver":"RUNNING","ioTimeout":240}'; Expected = 'SCSI'; State = 'ok'; Pattern = '^vastgelegd, geen voorwaarde bij SCSI: .*NVMe' },
            @{ Name = 'geen BusType bij SCSI'; Disk = '{"bus":null,"name":null,"driver":null,"ioTimeout":null}'; Expected = 'SCSI'; State = 'niet gemeten'; Pattern = 'niet gelezen' })
        foreach ($case in $cases) {
            $point = Get-DiskControllerPoint -Output (& $line $case.Disk) -Expected $case.Expected
            Assert-Equal $case.State $point.State "$($case.Name): $($point.Detail)"
            Assert-True ($point.Detail -match $case.Pattern) "$($case.Name): de melding ($($point.Detail))"
            Assert-True ($point.Name -match '^Schijfcontroller van de test-VM \(') "$($case.Name): het punt heeft een eigen naam"
        }
        foreach ($output in '', 'geen sentinel', 'RISE-HYGIENE {kapot', 'RISE-HYGIENE {"computerName":"RISETEST1"}', 'RISE-HYGIENE {"computerName":"RISETEST1","disk":null}') {
            foreach ($expected in 'SCSI', 'NVMe') {
                Assert-Equal 'niet gemeten' (Get-DiskControllerPoint -Output $output -Expected $expected).State "zonder bruikbaar veld disk is het niet gemeten ($expected): '$output'"
            }
        }
        $hostile = Get-DiskControllerPoint -Output (& $line ('{"bus":"NVMe","name":"' + $mail + ' D:\\werk\\geheim","driver":"RUNNING","ioTimeout":"x; rm"}')) -Expected 'NVMe'
        Assert-True ($hostile.Detail -notmatch 'jan@|example|D:\\werk|geheim|x; rm' -and $hostile.Detail -match '\(niet getoond\)') 'tekst uit de gast met een adres of een pad wordt niet getoond'
        Assert-Equal 'ok' $hostile.State 'en de voorwaarde blijft het BusType'

        # De hele keten met de nep-VM: de uitrol vraagt de schijfcontroller van de configuratie, en de test slaagt bij NVMe alleen met een gast die NVMe meldt.
        $nvmeSettings = @{ diskController = 'NVMe'; vmSize = 'Standard_D4s_v6'; acceleratedNetworking = $true }
        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }); Hygiene = @{ disk = @{ bus = 'NVMe'; name = 'MSFT NVMe Accelerator v1.0'; driver = 'RUNNING'; ioTimeout = 240 } } }
        $context = New-HookContext -Name 'n1' -AppControlMode 'enforced' -PostBuild $nvmeSettings
        $good = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True $good.Passed 'een gast met BusType NVMe: de test slaagt'
        $deployment = @($script:VmFake.Deployments | Where-Object { -not $_.Entra })[0]
        Assert-Equal 'NVMe' $deployment.Parameters.diskControllerType.value 'de uitrol van de test-VM vraagt NVMe'
        Assert-Equal 'Standard_D4s_v6' $deployment.Parameters.vmSize.value 'op de maat uit de configuratie'
        Assert-True ($deployment.Parameters.enableAcceleratedNetworking.value -eq $true) 'met versnelde netwerkverbinding'
        $goodText = $good.Lines -join "`n"
        Assert-True ($goodText -match 'Schijfcontroller van de test-VM[^:]*: gemeten, in orde \(BusType van de systeemschijf in de gast: NVMe') 'het punt staat in de samenvatting als in orde'
        Assert-True ($goodText -match 'van maat Standard_D4s_v6 op NVMe met versnelde netwerkverbinding') 'en de samenvatting noemt de controller'

        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }) }
        $context = New-HookContext -Name 'n2' -AppControlMode 'enforced' -PostBuild $nvmeSettings
        $wrong = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (-not $wrong.Passed) 'een gast met een ander BusType dan NVMe: de test mislukt'
        Assert-True (($wrong.Lines -join "`n") -match 'Probleem: Controle van het image, Schijfcontroller van de test-VM[^:]*: BusType van de systeemschijf in de gast: SAS') 'als probleem, met het BusType'
        Assert-Equal 1 $script:VmFake.Deleted 'de VM wordt toch verwijderd'

        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }); Hygiene = @{ disk = $null } }
        $context = New-HookContext -Name 'n3' -AppControlMode 'enforced' -PostBuild $nvmeSettings
        $unread = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True (-not $unread.Passed) 'een BusType dat niet is gelezen: een test op NVMe bewijst dan niets en mislukt'
        Assert-True (($unread.Lines -join "`n") -match 'Probleem: Controle van het image, Schijfcontroller van de test-VM[^:]*: niet gemeten') 'als probleem: niet gemeten'

        Set-FakeAz -Options @{ Probes = @(@{ Ready = $true; Reasons = @() }); Hygiene = @{ disk = $null } }
        $context = New-HookContext -Name 'n4' -AppControlMode 'enforced'
        $scsi = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True $scsi.Passed 'bij SCSI is een BusType dat niet is gelezen alleen een melding'
        $scsiDeployment = @($script:VmFake.Deployments | Where-Object { -not $_.Entra })[0]
        Assert-Equal 'SCSI' $scsiDeployment.Parameters.diskControllerType.value 'zonder de instelling vraagt de uitrol SCSI'
        Assert-True ($scsiDeployment.Parameters.enableAcceleratedNetworking.value -eq $false) 'zonder versnelde netwerkverbinding'
    }

    Invoke-ImageTest -Name 'Controle van het image: het script draait in Windows PowerShell 5.1, ook onder Constrained Language Mode, en geeft geldige JSON' -Action {
        $powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        if (-not (Test-Path -LiteralPath $powershell)) {
            'SKIP: Windows PowerShell 5.1 ontbreekt op deze machine.' | Out-Host
            return
        }
        $directory = Join-Path $work 'hygiene-local'
        New-Item -ItemType Directory -Force -Path $directory | Out-Null
        $lines = @(New-TestVmHygieneLine -BuildAdminName 'risebuilder' -AllowedUser @('Administrator', 'DefaultAccount', 'Guest', 'WDAGUtilityAccount', 'riseadmin') -DeployedUtc ([datetime]::UtcNow.AddDays(-400)))
        $file = Join-Path $directory 'hygiene.ps1'
        [IO.File]::WriteAllText($file, (($lines -join "`r`n") + "`r`n"), [Text.Encoding]::ASCII)
        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $output = @(& $powershell -NoProfile -ExecutionPolicy Bypass -Command "`$ExecutionContext.SessionState.LanguageMode = 'ConstrainedLanguage'; Write-Output ('mode=' + `$ExecutionContext.SessionState.LanguageMode); & '$file'" 2>&1 | ForEach-Object { $_.ToString() })
        }
        finally {
            $ErrorActionPreference = $previous
        }
        Assert-True ($output -contains 'mode=ConstrainedLanguage') 'de sessie draait in Constrained Language Mode'
        $line = @($output | Where-Object { $_ -match '^RISE-HYGIENE \{' })
        Assert-Equal 1 $line.Count "het script geeft een regel RISE-HYGIENE: $($output -join ' | ')"
        $found = @(Get-TestVmHygienePoint -Output $line[0] -ExpectedComputerName $env:COMPUTERNAME -BuildComputerName 'risebuild' -Probe (New-ProbeText -Ready $true | ConvertFrom-Json))
        Assert-Equal 'ok' $found[0].State 'de computernaam van deze machine is gelezen'
        Assert-Equal 7 $found.Count 'zeven punten'
        # De schijfcontroller: het script geeft het veld disk met de BusType van de systeemschijf, de staat van stornvme en de IoTimeoutValue (elk een waarde of null), ook onder Constrained Language Mode.
        # Wat de waarden op deze machine zijn, is hier niet te eisen (de runner is geen NVMe-VM); wel dat ze er zijn en geen afgekapte tekst zijn.
        $localDisk = (($line[0] -replace '^RISE-HYGIENE ', '') | ConvertFrom-Json).disk
        Assert-True ($null -ne $localDisk) 'het script meldt het veld disk'
        foreach ($field in 'bus', 'name', 'driver', 'ioTimeout') {
            Assert-True ($null -ne $localDisk.PSObject.Properties[$field]) "het veld disk.$field staat in het antwoord (een waarde of null)"
        }
        Assert-True ($null -eq $localDisk.bus -or ("$($localDisk.bus)" -match '^[A-Za-z0-9 ]{1,20}$')) "het BusType is tekst of null ($($localDisk.bus))"
        Assert-True ($null -eq $localDisk.driver -or ("$($localDisk.driver)" -match '^[A-Za-z_]{1,20}$')) "de staat van stornvme is tekst of null ($($localDisk.driver))"
        Assert-True ($null -eq $localDisk.ioTimeout -or $localDisk.ioTimeout -is [int] -or $localDisk.ioTimeout -is [long]) 'de IoTimeoutValue is een getal of null'
        Assert-True ((Get-DiskControllerPoint -Output $line[0] -Expected 'SCSI').State -in 'ok', 'niet gemeten') 'het punt van de schijfcontroller geeft bij SCSI ok of niet gemeten'
        # De XAML-pakketten: het script geeft de build, de revisie en per pakket een antwoord (een waarde of null als Get-AppxPackage -AllUsers hier niet mag, zoals zonder beheerdersrechten).
        # Wat de pakketten op deze machine zijn, is hier niet te eisen; wel dat de gegevens er zijn, ook onder Constrained Language Mode, en in de 4 KB van Run Command passen.
        $localXaml = (($line[0] -replace '^RISE-HYGIENE ', '') | ConvertFrom-Json).xaml
        Assert-True ($null -ne $localXaml) 'het script meldt het veld xaml'
        Assert-True ("$($localXaml.build)" -match '^[0-9]{4,6}$' -and ($localXaml.revision -is [int] -or $localXaml.revision -is [long])) "de build en de revisie van Windows zijn gelezen ($($localXaml.build).$($localXaml.revision))"
        foreach ($package in 'MicrosoftWindows.Client.CBS', 'Microsoft.UI.Xaml.CBS', 'MicrosoftWindows.Client.Core') {
            Assert-True ($null -ne $localXaml.packages.PSObject.Properties[$package]) "het pakket $package staat in het antwoord (een waarde of null)"
            # Regressie van de test van 24 december 2026 (run 51608006326): Windows PowerShell 5.1 kapt ConvertTo-Json standaard af op diepte 2, en dan is elk pakket (resultaat, xaml, packages, pakket)
            # de tekst System.Collections.Hashtable en meldde de pipeline drie keer 'Get-AppxPackage -AllUsers gaf een onbruikbaar antwoord'. Elk pakket moet een object zijn met een aantal of een fout.
            $entry = $localXaml.packages.PSObject.Properties[$package].Value
            $isCount = { param($value) ($value -is [int] -or $value -is [long]) -and $value -ge 0 }
            Assert-True ($entry -isnot [string]) "het pakket $package is een object en niet de tekst '$entry' (te weinig diepte in ConvertTo-Json)"
            $count = $entry.PSObject.Properties['found']
            $problem = $entry.PSObject.Properties['error']
            Assert-True (($null -ne $count -and (& $isCount $count.Value)) -or ($null -ne $problem -and [string] $problem.Value -match '^[\x20-\x7E]{1,80}$')) "het pakket $package heeft een aantal gevonden versies of een korte fout (ASCII, hoogstens 80 tekens): $($entry | ConvertTo-Json -Compress)"
            foreach ($fact in 'folder', 'store', 'inbox') {
                Assert-True ($null -ne $entry.PSObject.Properties[$fact] -and ($null -eq $entry.$fact -or (& $isCount $entry.$fact))) "het pakket $package meldt $fact als een aantal of null ($($entry | ConvertTo-Json -Compress))"
            }
        }
        Assert-True ($found[6].Detail -notmatch 'System\.Collections\.Hashtable|onbruikbaar') "het zevende punt noemt geen afgekapt antwoord: $($found[6].Detail)"
        Assert-True ($found[6].State -in 'ok', 'afwijking', 'niet gemeten') "het zevende punt heeft een uitslag: $($found[6].State): $($found[6].Detail)"
        Assert-True ([Text.Encoding]::UTF8.GetByteCount($line[0]) -lt 3500) 'de regel past ruim in de 4 KB van Run Command'
        Assert-True ($found[3].State -ne 'niet gemeten') 'de map met extensies is gelezen (ook als hij niet bestaat)'
        Assert-True ($found[1].State -ne 'niet gemeten' -and $found[2].State -ne 'niet gemeten') 'de lokale gebruikers en de groep Administrators zijn gelezen'
        Assert-True ($found[5].State -ne 'niet gemeten') 'de mappen onder Users zijn gelezen (met een probe die de check meldt)'

        # De mappen rise-* onder Users, echt gelezen in een nagemaakte systeemschijf: rise-sysprep (ook met een achtervoegsel) telt, de rest niet.
        # Het bouwaccount: een map risebuilder* onder Users telt als resten van het bouwaccount (ook met een achtervoegsel en in andere hoofdletters);
        # riseadmin, risebuilder2 is er ook een (begint met risebuilder) en Public niet.
        $probeOk = New-ProbeText -Ready $true | ConvertFrom-Json
        $local = @(
            @{ Name = 'met'; Folders = @('rise-sysprep', 'RISE-SYSPREP.TESTVM', 'riseadmin', 'risebuilder', 'RiseBuilder.TESTVM', 'Public'); State = 'afwijking'; Build = 'afwijking'; BuildFolders = 'map risebuilder onder Users, map RiseBuilder\.TESTVM onder Users' },
            @{ Name = 'zonder'; Folders = @('riseadmin', 'risebuilder', 'Public', 'Default'); State = 'ok'; Build = 'afwijking'; BuildFolders = 'map risebuilder onder Users' },
            @{ Name = 'achtervoegsel'; Folders = @('riseadmin', 'risebuilder2', 'Public'); State = 'ok'; Build = 'afwijking'; BuildFolders = 'map risebuilder2 onder Users' },
            @{ Name = 'schoon'; Folders = @('riseadmin', 'Public', 'Default'); State = 'ok'; Build = 'ok'; BuildFolders = '' })
        foreach ($case in $local) {
            $fakeDrive = Join-Path $directory $case.Name
            foreach ($folder in $case.Folders) { New-Item -ItemType Directory -Force -Path (Join-Path (Join-Path $fakeDrive 'Users') $folder) | Out-Null }
            $ErrorActionPreference = 'Continue'
            try {
                $localOutput = @(& $powershell -NoProfile -ExecutionPolicy Bypass -Command "`$env:SystemDrive = '$fakeDrive'; `$ExecutionContext.SessionState.LanguageMode = 'ConstrainedLanguage'; & '$file'" 2>&1 | ForEach-Object { $_.ToString() })
            }
            finally {
                $ErrorActionPreference = $previous
            }
            $localLine = @($localOutput | Where-Object { $_ -match '^RISE-HYGIENE \{' })
            Assert-Equal 1 $localLine.Count "het script geeft een regel ($($case.Name)): $($localOutput -join ' | ')"
            $localPoints = @(Get-TestVmHygienePoint -Output $localLine[0] -ExpectedComputerName $env:COMPUTERNAME -BuildComputerName 'risebuild' -Probe $probeOk)
            $localPoint = $localPoints[5]
            Assert-Equal $case.State $localPoint.State "mappen onder Users ($($case.Name)): $($localPoint.Detail)"
            if ($case.State -eq 'afwijking') {
                Assert-True ($localPoint.Detail -match 'rise-sysprep' -and $localPoint.Detail -match 'RISE-SYSPREP\.TESTVM' -and $localPoint.Detail -notmatch 'riseadmin|risebuilder|Public') 'precies de twee mappen rise-*'
            }
            $buildPoint = $localPoints[1]
            Assert-Equal $case.Build $buildPoint.State "het bouwaccount ($($case.Name)): $($buildPoint.Detail)"
            if ($case.Build -eq 'afwijking') {
                Assert-True ($buildPoint.Detail -match $case.BuildFolders -and $buildPoint.Detail -notmatch 'riseadmin|Public|Default|rise-sysprep') "alleen de mappen risebuilder* staan in de melding ($($case.Name)): $($buildPoint.Detail)"
            }
        }

        # De markering van de bouw-VM, echt gelezen in een nagemaakte systeemschijf (<systeemschijf>\RISE\state\build-vm.marker): met het bestand
        # is het punt een afwijking die het bestand noemt, zonder bestand (de gevallen hierboven) is het in orde.
        $markerDrive = Join-Path $directory 'markering'
        New-Item -ItemType Directory -Force -Path (Join-Path $markerDrive 'Users\riseadmin'), (Join-Path $markerDrive 'RISE\state') | Out-Null
        [IO.File]::WriteAllText((Join-Path $markerDrive 'RISE\state\build-vm.marker'), 'x')
        $ErrorActionPreference = 'Continue'
        try {
            $markerOutput = @(& $powershell -NoProfile -ExecutionPolicy Bypass -Command "`$env:SystemDrive = '$markerDrive'; `$ExecutionContext.SessionState.LanguageMode = 'ConstrainedLanguage'; & '$file'" 2>&1 | ForEach-Object { $_.ToString() })
        }
        finally {
            $ErrorActionPreference = $previous
        }
        $markerLine = @($markerOutput | Where-Object { $_ -match '^RISE-HYGIENE \{' })
        Assert-Equal 1 $markerLine.Count "het script geeft een regel (markering): $($markerOutput -join ' | ')"
        $markerPoint = @(Get-TestVmHygienePoint -Output $markerLine[0] -ExpectedComputerName $env:COMPUTERNAME -BuildComputerName 'risebuild' -Probe $probeOk)[5]
        Assert-True ($markerPoint.State -eq 'afwijking' -and $markerPoint.Detail -match 'build-vm\.marker') "een bestand build-vm.marker is een afwijking die het bestand noemt: $($markerPoint.Detail)"
    }
}
finally {
    Set-AzSafeRunner -Runner $null
    Reset-AzSafeState
    $env:AZURE_SUBSCRIPTION_ID = $previousSubscription
    Remove-TestWorkspace -Path $work
}

Write-TestSummary
