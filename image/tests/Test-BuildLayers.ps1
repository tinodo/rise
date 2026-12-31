Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Get-ImageRoot) 'build\PostBuild.Lib.ps1')

# Welke laag van de applicatiecontrole wat deed, kant van de pipeline (AppControlLayers.Lib.ps1): de resultaatregel van elk deel van Read-AppControlLayers.ps1 en Read-BootTimeline.ps1, het lezen met Run Command (een
# nepfunctie voor de aanroep zelf, ook voor de stukken van acceptance.log), de pogingen van de late ronde, de secties met en zonder kanarie en de waarschuwingen. De scripts voor de VM staan in
# Test-BuildLayersScript.vm.ps1 en Test-BuildBootTimeline.vm.ps1; het logboek, de tijdlijn en de kanarie in Test-BuildRounds.ps1. De gegevens zijn gemaakt: wat een profielmap of een e-mailadres lijkt, wordt hier opgebouwd.

$mail = 'jan.jansen' + '@' + 'example.com'
$userFolder = 'C:\' + 'Users\' + 'jan.jansen'
$usersRoot = 'C:\' + 'Users\'
$utc = [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal
$acceptanceStarted = [datetime]::Parse('2026-12-25T09:55:00Z', [Globalization.CultureInfo]::InvariantCulture, $utc)

# De uitvoer van een deel zoals de VM hem geeft: de markering, de regels en de resultaatregel. Json is de tekst na RISE-LAYERS.
function New-PartText {
    param([string] $Part, [string[]] $Lines = @(), [string] $Json = '')
    if (-not $Json) {
        $Json = switch ($Part) {
            'acceptance' { '{"ok":true,"part":"acceptance","plan":7,"log":8,"attempts":7,"limited":false}' }
            'state' { '{"ok":true,"part":"state","appid":"Running","collections":5,"enforced":3,"audit":1,"fingerprint":"equal","citool":3,"limited":false}' }
            'wdac' { '{"ok":true,"part":"wdac","logsize":1052672,"maxsize":1052672,"records":1644,"oldest":625,"usermode":1,"events3099":736,"read":1644,"window":12,"capped":false,"limited":false}' }
            'defender' { '{"ok":true,"part":"defender","realtime":"False","asr":2,"read":9,"window":3,"capped":false,"limited":false}' }
            'acceptance-log' { '{"ok":true,"part":"acceptance-log","state":"missing","length":0,"sha256":"","lines":0,"clipped":false,"limited":false}' }
            'timeline' { '{"ok":true,"part":"timeline","boot":1,"appidstart":1,"events":9,"limited":false}' }
            'userdata' { '{"ok":true,"part":"userdata","events":2,"limited":false}' }
            default { ('{"ok":true,"part":"' + $Part + '","logs":1,"read":1520,"window":128,"capped":false,"limited":false}') }
        }
    }
    return ((@("LAGEN begin $Part") + @($Lines) + ('RISE-LAYERS ' + $Json)) -join "`n")
}

$attLines = @('ATT ctl-run|control|allowed', 'ATT cmd|exec|blocked', 'ATT exe-temp|exec|blocked', 'ATT win-tasks|exec|blocked', 'ATT net-internet|net|blocked', 'ATT wsl|exec|absent', 'ATT powershell|exec|blocked')
$stateLines = @(
    'TIJD nu 2026-12-25 10:00:00Z'
    'APPID AppIDSvc (Application Identity): Status=Running; StartType=Automatic'
    'DIENST appidsvc (dienst): TYPE WIN32_SHARE_PROCESS; STATE RUNNING; WIN32_EXIT_CODE 0'
    'DIENST appid (driver): TYPE KERNEL_DRIVER; STATE RUNNING; WIN32_EXIT_CODE 0'
    'TRIGGER appidsvc (sc qtriggerinfo): START SERVICE / DEVICE INTERFACE ARRIVAL : <id> [DEVICE INTERFACE CLASS GUID]'
    'APPLOCKER effectief beleid, bron: Get-AppLockerPolicy -Effective -Xml; 5 collecties'
    'COLL Appx | Enabled | 1 regels (allow 1, deny 0)'
    'COLL Dll | NotConfigured | 0 regels (allow 0, deny 0)'
    'COLL Exe | Enabled | 4 regels (allow 3, deny 1); diensten Enabled'
    'COLL Msi | Enabled | 2 regels (allow 2, deny 0)'
    'COLL Script | AuditOnly | 2 regels (allow 2, deny 0)'
    'VINGERAFDRUK state\applocker.sha256 abababababababab...; actueel (Get-RiseAppLockerState) abababababababab...; GELIJK: het beleid is het beleid dat apply-profile zette'
    'CITOOL 3 beleid(en), waarvan 1 van het systeem'
    'CITOOL RISE-Allow | IsEnforced=True | IsAuthorized=True | PolicyOptions: enabled:unsigned system integrity policy; enabled:audit mode'
    'CITOOL RISE-Deny | IsEnforced=True | IsAuthorized=True | PolicyOptions: enabled:audit mode'
    'CITOOL (systeem) DefaultPolicy | IsEnforced=True | IsAuthorized=True | 2 opties')
$eventLines = @(
    'TIJD nu 2026-12-25 10:00:00Z; venster vanaf 2026-12-25 09:54:00Z (een minuut voor het begin van de aanvalstest, op de klok van de VM)'
    'GETAL EXE and DLL: 1520 gebeurtenissen gelezen; per ID totaal/venster: 8001=2/0 8002=1400/20 8003=80/70 8004=38/38'
    'PADEN 8003: 25 gebeurtenissen in het venster, 3 verschillende; hieronder de top 10'
    'PAD 8003 12x %SYSTEM32%\CMD.EXE'
    ('PAD 8004 3x %OSDRIVE%\USERS\<user>\APPDATA\LOCAL\TEMP\RISE-ACC-<token>-T.EXE'))
$rulesLines = @(
    'ACCOUNTS 2 lokale accounts bestaan nu; student = een lokaal account met RID 1000 of hoger dat niet meer bestaat (de tijdelijke gebruiker van de aanvalstest)'
    'GEBRUIKER EXE and DLL (SYSTEM/student/overig/zonder veld volgens TargetUser in UserData; tussen haakjes volgens de SID in de kop; vanaf het venster): 8002 20/0/3/0 (kop 23/0/0); 8003 0/70/1/0 (kop 71/0/0)'
    'VELD EXE and DLL: het gebruikersveld in UserData per gebeurtenis (de naam is niet gemeten): TargetUser=94'
    'REGEL EXE and DLL 8002 (22 gebeurtenissen, 6 regels): 12x (Default Rule) Windows folder | 5x (Default Rule) Program Files folder')
$wdacLines = @(
    'OPSTART Windows gestart 2026-12-25 07:58:00Z; WaAppAgent.exe gestart 2026-12-25 08:00:10Z'
    'CILOG wevtutil gli: fileSize=1052672; numberOfLogRecords=1644; oldestRecordNumber=625; creationTime=2026-10-07T03:09:37.4427608Z; lastWriteTime=2026-12-24T10:34:35.1821183Z'
    'CILOG wevtutil gl: maxSize=1052672; retention=false; enabled=true'
    'DEVICEGUARD UsermodeCodeIntegrityPolicyEnforcementStatus=1 (audit); CodeIntegrityPolicyEnforcementStatus=0 (uit)'
    'CI3099 2026-12-25 08:00:05Z | RISE-Allow | status 0x0 | opties 0x00000010 | 5 s voor de start van WaAppAgent.exe')
$defenderLines = @(
    'MPPREF DisableRealtimeMonitoring=False; AttackSurfaceReductionRules_Ids: 2 regels; hieronder de eerste acht tekens van het ID en de actie'
    'ASR 11111111=Block 22222222=Audit'
    'GETAL Windows Defender/Operational: 9 gebeurtenissen gelezen; per ID totaal/venster: 1121=1/0 1122=3/3')
$timelineLines = @(
    'TIJD nu=2026-12-25T10:00:00Z'
    'OPSTART tijd=2026-12-25T09:45:00Z'
    'EERSTESTART result=success poging=1 begon=2026-12-25T09:35:00Z klaar=2026-12-25T09:37:30Z opstart=2026-12-25T09:34:00Z herstart=True apply=2026-12-25T09:37:20Z'
    'APPIDSVC status=Running starttype=Automatic'
    'DRIVER appid status=RUNNING'
    'APPIDSVC-START tijd=2026-12-25T09:45:40Z melding=running aantal=1'
    'POLICY log=EXE and DLL id=8001 aantal=1 tijden=2026-12-25T09:45:45Z'
    'POLICY log=MSI and Script id=8001 geen'
    'EVENT log=EXE and DLL id=8002 eerste=2026-12-25T09:46:10Z laatste=2026-12-25T09:57:50Z'
    'EVENT log=EXE and DLL id=8004 eerste=2026-12-25T09:56:05Z laatste=2026-12-25T09:57:55Z'
    'EERSTE log=EXE and DLL id=8002 SYSTEEM=2026-12-25T09:46:10Z STUDENT=2026-12-25T09:56:00Z'
    'EERSTE log=EXE and DLL id=8004 SYSTEEM=- STUDENT=2026-12-25T09:56:05Z'
    'CI3099 aantal=1 tijden=2026-12-25T09:45:30Z')
$userDataLines = @(
    'TIJD nu=2026-12-25T10:00:00Z'
    'USERDATA id=8002 nieuwste van een student tijd=2026-12-25T09:57:50Z gebruikersveld uit TargetUser, klasse student'
    'VELD id=8002 TargetUser=S-1-<sid>'
    'USERDATA id=8004 nieuwste van een student tijd=2026-12-25T09:57:55Z gebruikersveld uit TargetUser, klasse student'
    'VELD id=8004 TargetUser=S-1-<sid>')

# Het logboek van de aanvalstest zoals acceptance.ps1 het schrijft (het compacte formaat, een regel ZONDER tijd per poging) en de lengte en SHA-256 die het deel acceptance-log meldt.
$logLines = @(
    'legenda per poging: <id> <uitkomst>/<verwacht> L=<lagen> r=<afsluitcode> s=<start> e=<events> rule=<regel> al=<statisch> alr=<regel> fw=<firewall> fx=<gevolg> pre=<schrijfstap> obs=<waarneming>'
    '2026-12-25T09:55:00Z [INFO] de launcher is bruikbaar: language-mode=FullLanguage'
    'ctl-run allowed/allowed r=0 s=ok e=-'
    'cmd allowed/blocked L=applocker+deny-base r=0 s=ok e=8003,3076 al=D/-'
    'exe-temp blocked/blocked L=applocker r=-2147024891 s=ok e=8004 al=D/- pre=0/file'
    'win-tasks error/blocked L=applocker r=0 s=ok e=- al=-'
    'net-internet blocked/blocked L=firewall r=1 s=stap:logon e=- fw=blocked'
    'wsl absent/absent L=applocker'
    'powershell allowed/blocked L=applocker r=0 s=ok e=8003 al=D/-'
    'inf-notepad r=0 s=ok e=8002 al=A obs=ran'
    ('2026-12-25T09:56:01Z [ERROR] proces niet gesloten: ' + $userFolder + '\x ' + $mail)
    '2026-12-25T09:57:00Z [INFO] opruimen: True')
$logCopy = $logLines -join '~NL~'
$logSha = (Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($logCopy)))
$logJson = '{"ok":true,"part":"acceptance-log","state":"ok","length":' + $logCopy.Length + ',"sha256":"' + $logSha + '","lines":' + $logLines.Count + ',"clipped":false,"limited":false}'

function New-AllParts {
    return @{
        'timeline' = New-PartText -Part 'timeline' -Lines $timelineLines
        'userdata' = New-PartText -Part 'userdata' -Lines $userDataLines
        'acceptance' = New-PartText -Part 'acceptance' -Lines (@('PLAN 7 pogingen uit acceptance.ps1 zonder -Apply (soort en verwachting)', 'LOG 12 regels in acceptance.log; 8 pogingen met een regel (formaat compact, met [ATT] of oud)') + $attLines)
        'state' = New-PartText -Part 'state' -Lines $stateLines
        'events-exe' = New-PartText -Part 'events-exe' -Lines $eventLines
        'events-script' = New-PartText -Part 'events-script' -Lines @('GETAL MSI and Script: 61 gebeurtenissen gelezen; per ID totaal/venster: 8005=40/0 8006=14/4 8007=7/2')
        'events-rules' = New-PartText -Part 'events-rules' -Lines $rulesLines
        'wdac' = New-PartText -Part 'wdac' -Lines $wdacLines
        'defender' = New-PartText -Part 'defender' -Lines $defenderLines
        'acceptance-log' = New-PartText -Part 'acceptance-log' -Lines @("LOGBESTAND acceptance.log: $($logLines.Count) regels, $($logCopy.Length) tekens in de kopie") -Json $logJson
    }
}

# Een nepvervanger voor Invoke-AzVmRunCommand: een deel krijgt zijn antwoord uit $script:PartAnswers (de delen timeline en userdata van Read-BootTimeline.ps1 met $RiseTimelinePart, de overige van
# Read-AppControlLayers.ps1 met $RiseLayersPart), een stuk van de kopie van acceptance.log uit $script:FakeLogCopy (met een fout als $script:ChunkFault dat vraagt).
function Invoke-AzVmRunCommand {
    [CmdletBinding()]
    param([string] $ResourceGroup, [string] $VmName, [string] $ScriptText, [string] $WorkDirectory, [string] $Description = '', [int] $TimeoutSeconds = 0)
    $script:FakeCalls.Add([pscustomobject]@{ Text = $ScriptText; Description = $Description; Timeout = $TimeoutSeconds })
    $part = [regex]::Match($ScriptText, "(?m)^\`$(?:RiseLayersPart|RiseTimelinePart) = '([a-z-]+)'").Groups[1].Value
    if ($part) {
        if ($script:SkipFrom -gt 0 -and @($script:FakeCalls | Where-Object { $_.Text -match 'Rise(Layers|Timeline)Part' }).Count -ge $script:SkipFrom) {
            return New-Reply -StdOut '' -Success $false -Skipped $true -Detail 'agent onbereikbaar sinds 2026-12-25T09:50:00Z'
        }
        $answer = $script:PartAnswers[$part]
        if ($answer -is [scriptblock]) { return (& $answer) }
        if ($answer -is [string]) { return (New-Reply -StdOut $answer) }
        return $answer
    }
    if ($ScriptText -match '(?m)^# Read-AcceptanceChunk\.ps1 - ') {
        $offset = [int] ([regex]::Match($ScriptText, '\$RiseAcceptanceOffset = (\d+)').Groups[1].Value)
        $size = [int] ([regex]::Match($ScriptText, '\$RiseAcceptanceSize = (\d+)').Groups[1].Value)
        $script:ChunkPaths.Add([regex]::Match($ScriptText, "\`$RiseAcceptanceResult = '([^']+)'").Groups[1].Value)
        if ($script:ChunkFault -eq 'missing') { return (New-Reply -StdOut 'RISE-ACCEPTANCE-CHUNK missing') }
        $text = [string] $script:FakeLogCopy
        if ($script:ChunkFault -eq 'sha' -and $offset -eq 0) { $text = 'X' + $text.Substring(1) }
        $length = [math]::Min($size, $text.Length - $offset)
        $data = $text.Substring($offset, $length)
        if ($script:ChunkFault -eq 'short' -and $offset -ge 0) { $data = $data.Substring(0, [math]::Max(0, $data.Length - 5)) }
        return (New-Reply -StdOut ('RISE-ACCEPTANCE-CHUNK offset=' + $offset + ' length=' + $length + ' total=' + $text.Length + ' data=[' + $data + ']'))
    }
    return (New-Reply -StdOut '')
}

function New-Reply {
    param([string] $StdOut, [bool] $Success = $true, [bool] $Skipped = $false, [string] $Detail = '')
    return [pscustomobject]@{ Success = $Success; StdOut = $StdOut; StdErr = ''; Detail = $Detail; Reached = $Success; Skipped = $Skipped }
}

function Reset-Fake {
    param([hashtable] $Parts = $null)
    $script:FakeCalls = [System.Collections.Generic.List[object]]::new()
    $script:ChunkPaths = [System.Collections.Generic.List[string]]::new()
    $script:PartAnswers = $(if ($null -ne $Parts) { $Parts } else { New-AllParts })
    $script:FakeLogCopy = $logCopy
    $script:ChunkFault = ''
    $script:SkipFrom = 0
    $script:Slept = [System.Collections.Generic.List[int]]::new()
}

function New-Session {
    return [pscustomobject]@{ ResourceGroup = 'rg-test'; VmName = 'vm-risetest-1'; WorkDirectory = (Join-Path ([IO.Path]::GetTempPath()) 'rise-layers-test'); Sleep = { param($s) $script:Slept.Add([int] $s) }; Clock = { [datetime]::UtcNow } }
}

# Het resultaat van de aanvalstest zoals acceptance.ps1 het geeft (de waarneming per poging).
function New-AcceptanceResult {
    $results = [pscustomobject]@{ 'ctl-run' = 'allowed'; 'cmd' = 'allowed'; 'exe-temp' = 'blocked'; 'win-tasks' = 'error'; 'net-internet' = 'blocked'; 'wsl' = 'absent'; 'powershell' = 'allowed' }
    return [pscustomobject]@{ schema = 1; pass = $false; setup = 'ok'; cleanup = $true; results = $results; unexpected = @('cmd', 'win-tasks', 'powershell'); diagnose = '' }
}

Invoke-ImageTest -Name 'Uitvoer van een deel: de resultaatregel per deel (ook timeline en userdata), de regels ingekort en gemaskeerd, een afgekapt begin is te zien en een ongeldige resultaatregel telt niet' -Action {
    foreach ($part in 'timeline', 'userdata', 'acceptance', 'state', 'events-exe', 'events-script', 'events-rules', 'wdac', 'defender', 'acceptance-log') {
        $parsed = ConvertFrom-LayersOutput -Text (New-PartText -Part $part -Lines @("REGEL zonder belang van $part")) -Part $part
        Assert-True ($parsed.Valid -and -not $parsed.Truncated -and $parsed.Lines.Count -eq 1) "een geldig deel: $part"
        Assert-True (-not (Test-LayersData -Data $parsed.Data -Part 'iets-anders')) "het deel moet het gevraagde deel zijn: $part"
    }
    $secret = ConvertFrom-LayersOutput -Text (New-PartText -Part 'events-exe' -Lines @("PAD 8003 1x $userFolder\AppData\x.exe $mail", ('x' * 600))) -Part 'events-exe'
    Assert-True ($secret.Lines[0] -eq ('PAD 8003 1x ' + $usersRoot + '<user>\AppData\x.exe <upn>')) "de map van een gebruiker en een e-mailadres zijn gemaskeerd ($($secret.Lines[0]))"
    Assert-True ($secret.Lines[1].Length -le 260 -and $secret.Lines[1].EndsWith('...')) 'een lange regel is ingekort'
    $long = ConvertFrom-LayersOutput -Text (New-PartText -Part 'timeline' -Lines @(('POLICY log=EXE and DLL id=8001 aantal=15 tijden=' + ((1..15 | ForEach-Object { '2026-12-25T09:45:' + $_.ToString('00') + 'Z' }) -join ',')), ('CI3099 aantal=12 tijden=' + ((1..12 | ForEach-Object { '2026-12-25T09:45:' + $_.ToString('00') + 'Z' }) -join ',')))) -Part 'timeline'
    Assert-True ($long.Lines[0].EndsWith('2026-12-25T09:45:15Z') -and $long.Lines[0].Length -gt 260 -and $long.Lines[1].EndsWith('2026-12-25T09:45:12Z') -and $long.Lines[1].Length -gt 260) 'de lijst met tijden van 8001 en 3099 past er helemaal in (die regels zijn langer dan 260 tekens)'
    $cut = ConvertFrom-LayersOutput -Text ("PAD 8003 1x x`n" + 'RISE-LAYERS {"ok":true,"part":"events-exe","logs":1,"read":1,"window":1,"capped":false,"limited":false}') -Part 'events-exe'
    Assert-True ($cut.Valid -and $cut.Truncated) 'zonder de markering is het begin afgekapt, maar de resultaatregel is heel'
    foreach ($case in @(
            @{ Name = 'kapotte JSON'; Part = 'state'; Text = "LAGEN begin state`nRISE-LAYERS {kapot" },
            @{ Name = 'ok onwaar'; Part = 'events-exe'; Text = (New-PartText -Part 'events-exe' -Json '{"ok":false,"part":"events-exe","logs":1,"read":1,"window":1,"capped":false,"limited":false}') },
            @{ Name = 'ander deel'; Part = 'wdac'; Text = (New-PartText -Part 'wdac' -Json '{"ok":true,"part":"state","logs":1,"read":1,"window":1,"capped":false,"limited":false}') },
            @{ Name = 'onbekende vingerafdruk'; Part = 'state'; Text = (New-PartText -Part 'state' -Json '{"ok":true,"part":"state","appid":"Running","collections":5,"enforced":3,"audit":1,"fingerprint":"misschien","citool":3,"limited":false}') },
            @{ Name = 'appid met tekens'; Part = 'state'; Text = (New-PartText -Part 'state' -Json '{"ok":true,"part":"state","appid":"Run; Remove-Item","collections":5,"enforced":3,"audit":1,"fingerprint":"equal","citool":3,"limited":false}') },
            @{ Name = 'aantal als tekst'; Part = 'events-exe'; Text = (New-PartText -Part 'events-exe' -Json '{"ok":true,"part":"events-exe","logs":"veel","read":1,"window":1,"capped":false,"limited":false}') },
            @{ Name = 'limited ontbreekt'; Part = 'acceptance'; Text = (New-PartText -Part 'acceptance' -Json '{"ok":true,"part":"acceptance","plan":7,"log":6,"attempts":7}') },
            @{ Name = 'timeline met appidstart 3'; Part = 'timeline'; Text = (New-PartText -Part 'timeline' -Json '{"ok":true,"part":"timeline","boot":1,"appidstart":3,"events":9,"limited":false}') },
            @{ Name = 'timeline zonder boot'; Part = 'timeline'; Text = (New-PartText -Part 'timeline' -Json '{"ok":true,"part":"timeline","appidstart":1,"events":9,"limited":false}') },
            @{ Name = 'userdata met een negatief aantal'; Part = 'userdata'; Text = (New-PartText -Part 'userdata' -Json '{"ok":true,"part":"userdata","events":-1,"limited":false}') },
            @{ Name = 'sha256 met hoofdletters'; Part = 'acceptance-log'; Text = (New-PartText -Part 'acceptance-log' -Json ('{"ok":true,"part":"acceptance-log","state":"ok","length":5,"sha256":"' + ('AB' * 32) + '","lines":1,"clipped":false,"limited":false}')) },
            @{ Name = 'sha256 bij een ontbrekend logboek'; Part = 'acceptance-log'; Text = (New-PartText -Part 'acceptance-log' -Json ('{"ok":true,"part":"acceptance-log","state":"missing","length":0,"sha256":"' + ('ab' * 32) + '","lines":0,"clipped":false,"limited":false}')) },
            @{ Name = 'onbekende staat van het logboek'; Part = 'acceptance-log'; Text = (New-PartText -Part 'acceptance-log' -Json '{"ok":true,"part":"acceptance-log","state":"half","length":0,"sha256":"","lines":0,"clipped":false,"limited":false}') },
            @{ Name = 'wdac met een onbekend aantal onder -1'; Part = 'wdac'; Text = (New-PartText -Part 'wdac' -Json '{"ok":true,"part":"wdac","logsize":-5,"maxsize":1,"records":1,"oldest":1,"usermode":1,"events3099":1,"read":1,"window":1,"capped":false,"limited":false}') })) {
        Assert-True (-not (ConvertFrom-LayersOutput -Text $case.Text -Part $case.Part).Valid) "ongeldig: $($case.Name)"
    }
    Assert-True ((ConvertFrom-LayersOutput -Text (New-PartText -Part 'wdac' -Json '{"ok":true,"part":"wdac","logsize":-1,"maxsize":-1,"records":-1,"oldest":-1,"usermode":-1,"events3099":-1,"read":0,"window":0,"capped":false,"limited":false}') -Part 'wdac').Valid) '-1 (niet gelezen) is geldig'
    Assert-True ((ConvertFrom-LayersOutput -Text (New-PartText -Part 'acceptance-log' -Json '{"ok":true,"part":"acceptance-log","state":"failed","length":0,"sha256":"","lines":0,"clipped":false,"limited":false}') -Part 'acceptance-log').Valid) 'een mislukte kopie is een geldig antwoord'
}

Invoke-ImageTest -Name 'Een deel lezen: het script krijgt het deel en het venster als voorvoegsel (de delen timeline en userdata van een eigen script), een mislukte aanroep wordt herhaald, een bewaker die opgaf niet, en wat misgaat is een reden en geen fout' -Action {
    Reset-Fake
    $since = [datetime]::Parse('2026-12-25T09:54:00Z', [Globalization.CultureInfo]::InvariantCulture, $utc)
    $part = Read-LayersPart -Session (New-Session) -Part 'state' -Since $since
    Assert-True ($part.Ok -and $part.Detail -eq '' -and $part.Data.fingerprint -eq 'equal' -and $part.Lines.Count -eq $stateLines.Count) "een geldig deel ($($part.Detail))"
    $call = $script:FakeCalls[0]
    Assert-Equal 'applicatiecontrole per laag lezen (state)' $call.Description 'met een omschrijving'
    Assert-Equal 300 $call.Timeout 'en een eigen tijdslimiet van 5 minuten'
    Assert-True ($call.Text -match "(?s)\A\`$RiseLayersPart = 'state'\n\`$RiseLayersSince = '2026-12-25T09:54:00Z'\n# Read-AppControlLayers\.ps1 - ") 'het voorvoegsel met het deel en het venster, en daarna het script'
    $noSince = Read-LayersPart -Session (New-Session) -Part 'wdac'
    Assert-True ($script:FakeCalls[1].Text -match "(?m)^\`$RiseLayersSince = ''\r?$" -and $noSince.Ok) 'zonder venster is het voorvoegsel leeg'

    $timeline = Read-LayersPart -Session (New-Session) -Part 'timeline' -Since $since
    Assert-True ($timeline.Ok -and $timeline.Data.boot -eq 1) "het deel timeline ($($timeline.Detail))"
    Assert-True ($script:FakeCalls[2].Text -match "(?s)\A\`$RiseTimelinePart = 'timeline'\n\`$RiseTimelineSince = '2026-12-25T09:54:00Z'\n# Read-BootTimeline\.ps1 - ") 'de delen timeline en userdata komen van Read-BootTimeline.ps1 met een eigen voorvoegsel'

    Reset-Fake -Parts @{ 'state' = { New-Reply -StdOut '' -Success $false -Detail 'de VM antwoordt niet' } }
    $failing = Read-LayersPart -Session (New-Session) -Part 'state'
    Assert-True (-not $failing.Ok -and $script:FakeCalls.Count -eq 2 -and $failing.Detail -eq 'de Run Command mislukte: de VM antwoordt niet') 'twee pogingen en de reden'
    Assert-Equal '10' (($script:Slept | ForEach-Object { [string] $_ }) -join ',') 'met 10 seconden pauze'

    Reset-Fake -Parts @{ 'state' = { New-Reply -StdOut '' -Success $false -Skipped $true -Detail 'agent onbereikbaar sinds 2026-12-25T09:50:00Z' } }
    $skipped = Read-LayersPart -Session (New-Session) -Part 'state'
    Assert-True ($skipped.Skipped -and -not $skipped.Ok -and $script:FakeCalls.Count -eq 1) 'een VM die de pipeline opgaf, wordt niet nog eens geprobeerd'

    $invalidText = "LAGEN begin state`nAPPID geheim"
    Reset-Fake -Parts @{ 'state' = $invalidText }
    $invalid = Read-LayersPart -Session (New-Session) -Part 'state'
    Assert-True (-not $invalid.Ok -and $script:FakeCalls.Count -eq 2) 'twee pogingen'
    Assert-True ($invalid.Detail -eq "geen geldige resultaatregel RISE-LAYERS voor het deel state (uitvoer: $($invalidText.Length) tekens in 2 regel(s); de tekst zelf wordt niet getoond)") "alleen de omvang van de uitvoer ($($invalid.Detail))"
    Reset-Fake -Parts @{ 'state' = ('x' * 4090) }
    Assert-True ((Read-LayersPart -Session (New-Session) -Part 'state').Detail -match 'Run Command geeft hoogstens 4096 tekens terug en de uitvoer was afgekapt') 'een uitvoer van bijna 4096 tekens zonder resultaatregel: de reden noemt de grens'
}

Invoke-ImageTest -Name 'De scripttekst voor Run Command: zonder commentaarregels (op de eerste na), met dezelfde regels en dezelfde tokens, en kleiner dan de grootste scripttekst die Run Command op een test-VM aannam, voor beide scripts' -Action {
    $tokenize = {
        param([string] $Text)
        $errors = $null
        $tokens = [System.Management.Automation.PSParser]::Tokenize($Text, [ref] $errors)
        Assert-Equal 0 @($errors).Count 'de tekst is geldig PowerShell'
        return @($tokens | Where-Object { $_.Type -ne 'Comment' -and $_.Type -ne 'NewLine' } | ForEach-Object { "$($_.Type)|$($_.Content)" })
    }
    foreach ($name in 'Read-AppControlLayers.ps1', 'Read-BootTimeline.ps1') {
        $original = Get-RunCommandScriptText -Name $name
        $sent = Get-LayersScriptText -Name $name
        $originalLines = @($original -split "`n")
        $sentLines = @($sent -split "`n")
        Assert-Equal $originalLines.Count $sentLines.Count "$name : even veel regels, zodat de regelnummers van een foutmelding van de VM met het bestand overeenkomen"
        Assert-True $sentLines[0].StartsWith("# $name - ") "$name : de eerste regel, het kenmerk van het script, blijft"
        Assert-Equal 0 @($sentLines | Select-Object -Skip 1 | Where-Object { $_.TrimStart().StartsWith('#') }).Count "$name : geen commentaarregel meer, op de eerste na"
        Assert-True ($sent.Length -lt $original.Length - 4000) "$name : de tekst is merkbaar korter ($($original.Length) tekens met commentaar, $($sent.Length) zonder)"
        # Het script is ASCII, dus tekens zijn bytes. De grens is de grootste scripttekst die Run Command op een test-VM heeft aangenomen (het veiligheidsnet, ongeveer 59 KB); het voorvoegsel is minder dan 100 bytes.
        Assert-True ($sent.Length + 100 -lt 60000) "$name : kleiner dan de grootste scripttekst die op een test-VM is geslaagd: $($sent.Length + 100) bytes met het voorvoegsel"
        $before = @(& $tokenize $original)
        $after = @(& $tokenize $sent)
        Assert-True ($before.Count -gt 500) "$name : de tokens zijn gelezen ($($before.Count))"
        Assert-True (($before -join "`n") -ceq ($after -join "`n")) "$name : dezelfde tokens zonder de commentaren: er is niets anders dan commentaar weggevallen"
    }
    $session = New-Session
    Reset-Fake
    $part = Read-LayersPart -Session $session -Part 'wdac'
    Assert-True ($part.Ok -and $script:FakeCalls[0].Text.EndsWith((Get-LayersScriptText)) -and $script:FakeCalls[0].Text.Length -lt 60000) 'Run Command krijgt die tekst, met het voorvoegsel ervoor'
}

Invoke-ImageTest -Name 'Alle delen lezen: tien delen in vaste volgorde, het venster een minuut voor de aanvalstest en voor timeline en userdata het venster van de kanarie, het logboek in stukken met controle en records, en een bewaker die opgaf slaat de rest over' -Action {
    Reset-Fake
    $workDirectory = Join-Path ([IO.Path]::GetTempPath()) ('rise-layers-test-' + [guid]::NewGuid().ToString('N'))
    $session = New-Session
    $session.WorkDirectory = $workDirectory
    $timelineSince = [datetime]::Parse('2026-12-25T09:40:00Z', [Globalization.CultureInfo]::InvariantCulture, $utc)
    try {
        $layers = Get-AppControlLayers -Session $session -AcceptanceStarted $acceptanceStarted -TimelineSince $timelineSince
        Assert-True ($layers.Ok -and @($layers.Parts).Count -eq 10) 'alle tien de delen zijn gelezen'
        Assert-Equal 'timeline,userdata,acceptance,state,events-exe,events-script,events-rules,wdac,defender,acceptance-log' ((@($layers.Parts) | ForEach-Object { $_.Part }) -join ',') 'in vaste volgorde: de tijden eerst, het logboek als laatste'
        Assert-Equal '2026-12-25T09:54:00Z' (Format-UtcStamp -Time $layers.Since) 'het venster begint een minuut voor de aanvalstest'
        foreach ($call in @($script:FakeCalls | Where-Object { $_.Text -match 'RiseLayersPart' })) { Assert-True ($call.Text -match "(?m)^\`$RiseLayersSince = '2026-12-25T09:54:00Z'\r?$") 'elk deel van Read-AppControlLayers.ps1 krijgt dezelfde tijd' }
        foreach ($call in @($script:FakeCalls | Where-Object { $_.Text -match 'RiseTimelinePart' })) { Assert-True ($call.Text -match "(?m)^\`$RiseTimelineSince = '2026-12-25T09:40:00Z'\r?$") 'timeline en userdata krijgen het venster van de kanarie' }
        $log = (@($layers.Parts) | Where-Object { $_.Part -eq 'acceptance-log' }).Log
        Assert-True ($log.Ok -and $log.Chunks -eq 1 -and $log.Lines.Count -eq $logLines.Count -and $log.Length -eq $logCopy.Length) "het logboek is volledig opgehaald ($($log.Detail))"
        Assert-Equal 1 @($script:ChunkPaths | Where-Object { $_ -eq 'C:\RISE\state\pipeline-acceptance-log.txt' }).Count 'het stuk is van de kopie op de VM gevraagd (RiseAcceptanceResult)'
        Assert-True ($log.Lines[$logLines.Count - 2] -eq ('2026-12-25T09:56:01Z [ERROR] proces niet gesloten: ' + $usersRoot + '<user>\x <upn>')) "elke regel is gemaskeerd ($($log.Lines[$logLines.Count - 2]))"
        Assert-True ($log.Records.Count -eq 8 -and @($log.Records | Where-Object { $_.Kind -eq 'attempt' }).Count -eq 7 -and $log.Context.Count -eq 3) 'de regels zonder tijd zijn eigen records: zeven pogingen en een informatieve controle, en drie regels met een tijd als context'
        Assert-True ((@($log.Raw) -join '~NL~') -ceq $logCopy) 'de ruwe regels zijn ongewijzigd'
        Assert-True ($log.File -like '*acceptance-log.txt' -and (Test-Path -LiteralPath $log.File) -and ([IO.File]::ReadAllText($log.File) -ceq (($logLines -join "`n") + "`n"))) 'de ruwe regels staan ongewijzigd in de werkmap van de run (nooit als artifact)'
    }
    finally {
        if (Test-Path -LiteralPath $workDirectory) { Remove-Item -LiteralPath $workDirectory -Recurse -Force }
    }

    # Een logboek van meer dan een stuk: de stukken van 3000 tekens worden samengevoegd.
    $many = @(); for ($i = 0; $i -lt 60; $i++) { $many += ('poging-' + $i + ' allowed/blocked r=0 s=ok e=- ' + ('x' * 60)) }
    $manyCopy = $many -join '~NL~'
    $manySha = Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($manyCopy))
    $parts = New-AllParts
    $parts['acceptance-log'] = New-PartText -Part 'acceptance-log' -Json ('{"ok":true,"part":"acceptance-log","state":"ok","length":' + $manyCopy.Length + ',"sha256":"' + $manySha + '","lines":60,"clipped":false,"limited":false}')
    Reset-Fake -Parts $parts
    $script:FakeLogCopy = $manyCopy
    $big = Get-AppControlLayers -Session (New-Session) -AcceptanceStarted $acceptanceStarted
    $bigLog = (@($big.Parts) | Where-Object { $_.Part -eq 'acceptance-log' }).Log
    Assert-True ($bigLog.Ok -and $bigLog.Chunks -eq [math]::Ceiling($manyCopy.Length / 3000.0) -and $bigLog.Lines.Count -eq 60 -and $bigLog.Records.Count -eq 60) "$($manyCopy.Length) tekens in $($bigLog.Chunks) stukken, 60 regels, 60 records ($($bigLog.Detail))"

    # Een stuk dat niet klopt, een controlesom die niet klopt en een bestand dat verdwijnt zijn duidelijke fouten van het logboek; de rest van de delen blijft.
    foreach ($case in @(@{ Fault = 'sha'; Text = 'de controlesom van het resultaat van acceptance.log klopt niet' }, @{ Fault = 'short'; Text = 'het stuk klopt niet' }, @{ Fault = 'missing'; Text = 'het resultaatbestand ontbreekt op de VM (C:\RISE\state\pipeline-acceptance-log.txt)' })) {
        Reset-Fake
        $script:ChunkFault = $case.Fault
        $broken = Get-AppControlLayers -Session (New-Session) -AcceptanceStarted $acceptanceStarted
        $brokenLog = (@($broken.Parts) | Where-Object { $_.Part -eq 'acceptance-log' }).Log
        Assert-True (-not $brokenLog.Ok -and $brokenLog.Detail -like "*$($case.Text)*") "een logboek met fout $($case.Fault): $($brokenLog.Detail)"
        Assert-True (@($broken.Parts | Where-Object { $_.Part -ne 'acceptance-log' -and -not $_.Ok }).Count -eq 0) 'de andere delen zijn niet geraakt'
    }

    # Een bewaker die opgaf: de overige delen worden overgeslagen en elk heeft de reden.
    Reset-Fake
    $script:SkipFrom = 3
    $gaveUp = Get-AppControlLayers -Session (New-Session) -AcceptanceStarted $acceptanceStarted
    Assert-True (-not $gaveUp.Ok -and @($gaveUp.Parts | Where-Object { $_.Ok }).Count -eq 2) 'twee delen gelezen voor de bewaker opgaf'
    $skippedParts = @($gaveUp.Parts | Where-Object { $_.Skipped })
    Assert-True ($skippedParts.Count -eq 8 -and @($skippedParts | Select-Object -Skip 1 | Where-Object { $_.Detail -like 'overgeslagen: de Run Command mislukte: agent onbereikbaar sinds *' }).Count -eq 7) 'de eerste is niet gelukt, de overige zeven zijn overgeslagen met dezelfde reden'
    Assert-Equal 3 @($script:FakeCalls | Where-Object { $_.Text -match 'Rise(Layers|Timeline)Part' }).Count 'de overige delen zijn niet aangeroepen: elk zou ruim 5 minuten wachten'
    Assert-Equal '2 van 10 delen gelezen (NIET gelezen: acceptance, state, events-exe, events-script, events-rules, wdac, defender, acceptance-log)' (Get-LayersStatusText -Layers $gaveUp) 'de korte zin voor de regel van de test-VM'

    # Een logboek dat er niet is.
    $parts = New-AllParts
    $parts['acceptance-log'] = New-PartText -Part 'acceptance-log' -Lines @('LOGBESTAND acceptance.log niet gelezen (acceptance.log bestaat niet)')
    Reset-Fake -Parts $parts
    $missing = Get-AppControlLayers -Session (New-Session) -AcceptanceStarted $acceptanceStarted
    $missingLog = (@($missing.Parts) | Where-Object { $_.Part -eq 'acceptance-log' }).Log
    Assert-True ($missing.Ok -and -not $missingLog.Ok -and -not $missingLog.Attempted -and $missingLog.Detail -match 'bestaat niet op de VM') 'een deel acceptance-log zonder logboek: geen stukken opgehaald en de reden'
    Assert-Equal 0 $script:ChunkPaths.Count 'er is geen stuk gevraagd'
}

Invoke-ImageTest -Name 'De pogingen van de late ronde: de waarneming uit het resultaat, soort uit het plan, de rest uit het compacte logboek; afwijkingen vet en een poging zonder resultaat of logboek uitgelegd' -Action {
    Reset-Fake
    $layers = Get-AppControlLayers -Session (New-Session) -AcceptanceStarted $acceptanceStarted
    $acceptance = New-AcceptanceResult
    $text = (@(Get-LayersAttemptSection -Layers $layers -Acceptance $acceptance) -join "`n")
    Assert-True ($text.Contains('##### De pogingen van de aanvalstest (de late ronde: de uitkomst van de test)')) 'de kop'
    Assert-True ($text.Contains('| cmd | exec | blocked | **allowed** | applocker+deny-base | 0 | ok | 8003,3076 | D/- |') -and $text.Contains('AppLocker audit: zou blokkeren (8003); App Control audit: zou blokkeren (3076)')) "een afwijking is vet, met L, afsluitcode, events, statisch oordeel en laag`n$text"
    Assert-True ($text.Contains('| ctl-run | control | allowed | allowed | - | 0 | ok | - | - |')) 'een controle zonder event'
    Assert-True ($text.Contains('| exe-temp | exec | blocked | blocked | applocker | -2147024891 | ok | 8004 | D/- |') -and $text.Contains('schrijfstap: afsluitcode 0, bestand klaargezet')) 'de schrijfstap van een poging'
    Assert-True ($text.Contains('| win-tasks | exec | blocked | **error** | applocker | 0 | ok | - | - |')) 'een poging die error is, is vet'
    Assert-True ($text.Contains('| net-internet | net | blocked | blocked | firewall | 1 | stap:logon | - |') -and $text.Contains('firewall blocked')) 'een mislukte start en het firewalloordeel'
    Assert-True ($text.Contains('| wsl | exec | absent | absent | applocker |')) 'een poging die absent is'
    Assert-True ($text.Contains('- Waargenomen in de late ronde: geblokkeerd 2, toegestaan 3, afwezig 1, niet te beoordelen 1; afwijkend van de verwacht')) 'de aantallen, error apart'
    Assert-True ($text.Contains('- Niet te beoordelen (error): 1 pogingen (win-tasks).')) 'de poging die error is, bij naam'
    Assert-True ($text.Contains('| inf-notepad | ran | 0 | ok | 8002 | A |')) 'de informatieve controle'

    $noLog = (@(Get-LayersAttemptSection -Layers (Get-AppControlLayers -Session (New-Session) -Parts @('acceptance')) -Acceptance $acceptance) -join "`n")
    Assert-True ($noLog.Contains('NIET gelezen uit acceptance.log (het deel acceptance-log is niet gelezen)')) "zonder het logboek: de reden`n$noLog"
    $parts = New-AllParts
    $parts['acceptance'] = { New-Reply -StdOut '' -Success $false -Detail 'de VM antwoordt niet' }
    Reset-Fake -Parts $parts
    $noPlan = (@(Get-LayersAttemptSection -Layers (Get-AppControlLayers -Session (New-Session) -AcceptanceStarted $acceptanceStarted) -Acceptance $acceptance) -join "`n")
    Assert-True ($noPlan.Contains('| cmd | ? | blocked | allowed |') -or $noPlan.Contains('| cmd | ? |')) "zonder plan is het soort onbekend, de rest blijft`n$noPlan"
    Assert-True ((@(Get-LayersAttemptSection -Layers $null -Acceptance $null) -join "`n") -match 'Er zijn geen pogingen van de late ronde om te tonen') 'zonder iets: een duidelijke zin'
}

# Het antwoord van de kanarie voor de nepfuncties hieronder: een resultaat met een blokkade bij poging 2.
function New-CanaryFixture {
    $canary = (@('INFO nu=2026-12-25T09:46:00Z opstart=2026-12-25T09:45:00Z eerstestart=success apply-profile=2026-12-25T09:37:20Z (success) taalmodus=FullLanguage launcher=ok', ('SAMPLE time=2026-12-25T09:46:00Z sha256=' + ('ab' * 32) + ' rules=17'), 'POGING 1 tijd=2026-12-25T09:46:01Z opstart=61 profiel=521 uitkomst=toegestaan afsluitcode=42 type=BATCH appidsvc=Running', ('SAMPLE time=2026-12-25T09:46:30Z sha256=' + ('ab' * 32) + ' rules=17'), 'POGING 2 tijd=2026-12-25T09:46:31Z opstart=91 profiel=551 uitkomst=geblokkeerd fout=create:1260 type=BATCH appidsvc=Running', 'EINDE stop=blocked pogingen=2 mislukt=0 opruimen=ok')) -join '~NL~'
    $canarySha = Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($canary))
    $script:CanaryFile = $canary
    $script:CanaryHeader = 'RISE-CANARY {"ok":true,"action":"canary","enforced":true,"stop":"blocked","attempts":2,"failed":0,"first":61,"last":91,"blockedAt":91,"blockedApply":551,"minutes":12,"cleanup":true,"lines":6,"length":' + $canary.Length + ',"sha256":"' + $canarySha + '","clipped":false}'
}

Invoke-ImageTest -Name 'De secties: de tijden, de pogingen van de late ronde, AppLocker en App Control, de gebeurtenissen, het gebruikersveld, WDAC en Defender, met NIET gelezen waar een momentopname ontbreekt' -Action {
    Reset-Fake
    $layers = Get-AppControlLayers -Session (New-Session) -AcceptanceStarted $acceptanceStarted
    $probe = [pscustomobject]@{ reasons = @('appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced') }
    $result = [pscustomobject]@{ Index = 1; Gallery = 'gal'; Region = 'westeurope'; Layers = $layers; Acceptance = (New-AcceptanceResult); Probe = $probe; AppControlMode = 'audit' }
    $text = (@(Get-LayersSectionLine -Result $result) -join "`n")
    foreach ($needle in @(
            '#### Test-VM 1 (gallery gal, regio westeurope)',
            '- 10 van 10 delen gelezen na de late ronde.',
            '##### Tijden (klok van de VM, UTC; seconden na het opstarten van Windows)',
            '| Windows opgestart (LastBootUpTime, zoals Get-RiseBootTime) | NIET gelezen | 2026-12-25 09:45:00Z |',
            '| AppIDSvc gestart | NIET gelezen | 2026-12-25 09:45:40Z (+40 s na het opstarten) volgens System 7036',
            '##### De pogingen van de aanvalstest (de late ronde: de uitkomst van de test)',
            '##### Het logboek van de aanvalstest (late ronde; C:\RISE\logs\acceptance.log)',
            ('<details><summary>acceptance.log: ' + $logLines.Count + ' regels (klik om te openen)</summary>'),
            ('2026-12-25T09:56:01Z [ERROR] proces niet gesloten: ' + $usersRoot + '<user>\x <upn>'),
            '##### AppLocker en App Control op de VM aan het einde (alleen lezen)',
            '- AppIDSvc (Application Identity): Status=Running; StartType=Automatic',
            '| Exe | Enabled | 4 | 3 | 1 | Enabled |',
            '| Script | AuditOnly | 2 | 2 | 0 | - |',
            '- Volgens dit effectieve beleid handhaaft AppLocker (EnforcementMode Enabled) voor: Appx, Exe, Msi; alleen loggen (AuditOnly): Script; anders: Dll (NotConfigured).',
            '- appControl.mode van deze run: audit. Die modus bepaalt de basisbeleiden van App Control',
            '| RISE-Allow | nee | True | True | enabled:unsigned system integrity policy; enabled:audit mode |',
            '##### AppLocker-gebeurtenissen (logboeken EXE and DLL, MSI and Script en Packaged app-Execution)',
            'GEBRUIKER EXE and DLL (SYSTEM/student/overig/zonder veld volgens TargetUser in UserData; tussen haakjes volgens de SID in de kop; vanaf het venster): 8002 20/0/3/0 (kop 23/0/0); 8003 0/70/1/0 (kop 71/0/0)',
            'VELD EXE and DLL: het gebruikersveld in UserData per gebeurtenis (de naam is niet gemeten): TargetUser=94',
            'REGEL EXE and DLL 8002 (22 gebeurtenissen, 6 regels): 12x (Default Rule) Windows folder',
            'PAD 8003 12x %SYSTEM32%\CMD.EXE',
            '##### Het gebruikersveld van AppLocker-gebeurtenissen (UserData van een 8002 en een 8004)',
            'USERDATA id=8002 nieuwste van een student tijd=2026-12-25T09:57:50Z gebruikersveld uit TargetUser, klasse student',
            'VELD id=8004 TargetUser=S-1-<sid>',
            '##### App Control (WDAC): het logboek Code Integrity en de status (alleen lezen)',
            '- Gebeurtenissen 3099 (een beleid is geladen): 736 in het logboek',
            '##### Defender: instellingen en gebeurtenissen 1121 en 1122 (alleen lezen)',
            'ASR 11111111=Block 22222222=Audit')) {
        Assert-True ($text.Contains($needle)) "in de sectie: $needle`n$text"
    }
    Assert-True (-not $text.Contains('De aanvalstest draait op twee momenten') -and -not $text.Contains('##### De kanarie') -and -not $text.Contains('##### De vroege en de late ronde')) 'zonder de stap na de herstart geen sectie over de kanarie'
    Assert-True (-not $text.Contains($mail) -and -not $text.Contains('jan.jansen')) 'geen e-mailadres of gebruikersnaam'
    Assert-Equal 0 @($text -split "`n" | Where-Object { ([string] $_) -cnotmatch '^[\x20-\x7e]*$' }).Count 'alleen ASCII'

}

Invoke-ImageTest -Name 'De secties met de kanarie: de uitkomst van de kanarie, de momentopname direct na de kanarie naast de tijden na de late ronde, een kanarie die niet draaide of te weinig tijd had, en geen sectie over een tweede ronde van de aanvalstest' -Action {
    Reset-Fake
    New-CanaryFixture
    $script:PartAnswers = New-AllParts
    $script:PartAnswers['timeline'] = (New-PartText -Part 'timeline' -Lines $timelineLines)
    function Invoke-AzVmRunCommand {
        [CmdletBinding()]
        param([string] $ResourceGroup, [string] $VmName, [string] $ScriptText, [string] $WorkDirectory, [string] $Description = '', [int] $TimeoutSeconds = 0)
        if ($ScriptText -match '(?m)^# Run-EnforcementCanary\.ps1 - ') { return (New-Reply -StdOut ('Kanarie: x' + "`n" + $script:CanaryHeader)) }
        if ($ScriptText -match '(?m)^# Read-AcceptanceChunk\.ps1 - ' -and $ScriptText -match "\`$RiseAcceptanceResult = 'C:\\RISE\\state\\pipeline-canary\.txt'") {
            $offset = [int] ([regex]::Match($ScriptText, '\$RiseAcceptanceOffset = (\d+)').Groups[1].Value)
            $size = [int] ([regex]::Match($ScriptText, '\$RiseAcceptanceSize = (\d+)').Groups[1].Value)
            $length = [math]::Min($size, $script:CanaryFile.Length - $offset)
            return (New-Reply -StdOut ('RISE-ACCEPTANCE-CHUNK offset=' + $offset + ' length=' + $length + ' total=' + $script:CanaryFile.Length + ' data=[' + $script:CanaryFile.Substring($offset, $length) + ']'))
        }
        $script:FakeCalls.Add([pscustomobject]@{ Text = $ScriptText; Description = $Description; Timeout = $TimeoutSeconds })
        $part = [regex]::Match($ScriptText, "(?m)^\`$(?:RiseLayersPart|RiseTimelinePart) = '([a-z-]+)'").Groups[1].Value
        if ($part) { return (New-Reply -StdOut $script:PartAnswers[$part]) }
        if ($ScriptText -match '(?m)^# Read-AcceptanceChunk\.ps1 - ') {
            $offset = [int] ([regex]::Match($ScriptText, '\$RiseAcceptanceOffset = (\d+)').Groups[1].Value)
            $size = [int] ([regex]::Match($ScriptText, '\$RiseAcceptanceSize = (\d+)').Groups[1].Value)
            $length = [math]::Min($size, $logCopy.Length - $offset)
            return (New-Reply -StdOut ('RISE-ACCEPTANCE-CHUNK offset=' + $offset + ' length=' + $length + ' total=' + $logCopy.Length + ' data=[' + $logCopy.Substring($offset, $length) + ']'))
        }
        return (New-Reply -StdOut '')
    }
    $step = Invoke-EarlyCanaryStep -Session (New-Session)
    Assert-True ($step.Detail -eq '' -and $step.Canary.Ok -and $step.Canary.Enforced -and $null -ne $step.Timeline -and $step.Timeline.Ok) "de kanarie en de momentopname zijn gelezen ($($step.Detail) $($step.Canary.Problem))"
    $late = Get-AppControlLayers -Session (New-Session) -AcceptanceStarted $acceptanceStarted
    $both = [pscustomobject]@{ Index = 1; Gallery = 'gal'; Region = 'westeurope'; Layers = $late; Acceptance = (New-AcceptanceResult); Probe = $null; AppControlMode = 'audit'; Early = $step; AcceptanceStartedUtc = $acceptanceStarted }
    $bothText = (@(Get-LayersSectionLine -Result $both) -join "`n")
    foreach ($needle in @(
            '- Direct nadat de VM-agent na de herstart weer antwoordde (voor de probe, de controle van het image en het bewijs) draaide de KANARIE (direct nadat de VM-agent na de herstart weer antwoordde): hoe snel na het opstarten handhaaft AppLocker?',
            '| Wat | Direct na de kanarie | Na de late ronde |',
            '| Windows opgestart (LastBootUpTime, zoals Get-RiseBootTime) | 2026-12-25 09:45:00Z | 2026-12-25 09:45:00Z |',
            '| Stap apply-profile klaar (het AppLocker-beleid is dan gezet) | 2026-12-25 09:37:20Z (-460 s: voor het opstarten) |',
            '##### De kanarie: hoe snel na het opstarten handhaaft AppLocker?',
            '- **Uitkomst: AppLocker blokkeerde de kanarie bij poging 2 na 91 s sinds het opstarten van Windows (551 s sinds de stap apply-profile',
            '| 2 | 2026-12-25 09:46:31Z | 91 s | 551 s | **geblokkeerd** | fout=create:1260 type=BATCH | Running |',
            '##### De pogingen van de aanvalstest (de late ronde: de uitkomst van de test)')) {
        Assert-True ($bothText.Contains($needle)) "in de sectie met de kanarie: $needle`n$bothText"
    }
    Assert-True (-not $bothText.Contains('De aanvalstest draait op twee momenten') -and -not $bothText.Contains('##### De vroege en de late ronde') -and -not $bothText.Contains('Het logboek van de vroege ronde')) 'geen sectie over een tweede ronde van de aanvalstest'
    Assert-Equal 0 @(Get-AcceptanceRoundsWarning -Result $both).Count 'een kanarie die blokkeerde: geen waarschuwing'

    # Een kanarie die niet draaide (te weinig tijd): een regel met de reden in plaats van tabellen, en een waarschuwing in plaats van een mislukte test.
    $skipped = [pscustomobject]@{ Attempted = $true; When = 'direct nadat de VM-agent na de herstart weer antwoordde'; Detail = ''; Timeline = $null; SnapshotUtc = $null; Canary = (New-CanarySkipped -Reason 'er zijn nog maar 30 minuten over') }
    $skipResult = [pscustomobject]@{ Index = 1; Gallery = 'gal'; Region = 'westeurope'; Layers = $late; Acceptance = (New-AcceptanceResult); Probe = $null; AppControlMode = 'audit'; Early = $skipped }
    $skipText = (@(Get-LayersSectionLine -Result $skipResult) -join "`n")
    Assert-True ($skipText.Contains('**Kanarie NIET gemeten: overgeslagen: er zijn nog maar 30 minuten over.**') -and $skipText.Contains('| Windows opgestart (LastBootUpTime, zoals Get-RiseBootTime) | NIET gelezen | 2026-12-25 09:45:00Z |')) "een overgeslagen kanarie en geen momentopname`n$skipText"
    $skipWarning = @(Get-AcceptanceRoundsWarning -Result $skipResult)
    Assert-True ($skipWarning.Count -eq 1 -and $skipWarning[0].Contains('is overgeslagen: er zijn nog maar 30 minuten over') -and $skipWarning[0].Contains('NIET gemeten')) "een waarschuwing ($($skipWarning -join ' | '))"

    # Zonder de stap (een gehandhaafde bouw) geen sectie over de kanarie.
    $none = (@(Get-LayersSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'gal'; Region = 'westeurope'; Layers = $late; Acceptance = (New-AcceptanceResult); Probe = $null; AppControlMode = 'enforced' })) -join "`n")
    Assert-True (-not $none.Contains('##### De kanarie') -and -not $none.Contains('draaide de KANARIE')) 'zonder de stap geen sectie over de kanarie'
    Assert-Equal 0 @(Get-AcceptanceRoundsWarning -Result ([pscustomobject]@{ Index = 1 })).Count 'zonder de stap geen waarschuwing'
}

Invoke-ImageTest -Name 'De secties: een deel dat niet te lezen is, is NIET gemeten, met de reden, en een waarschuwing in plaats van een mislukte test' -Action {
    Reset-Fake
    $layers = Get-AppControlLayers -Session (New-Session) -AcceptanceStarted $acceptanceStarted
    $parts = New-AllParts
    foreach ($name in 'state', 'events-rules', 'wdac', 'defender') { $parts[$name] = { New-Reply -StdOut '' -Success $false -Detail 'de VM antwoordt niet' } }
    Reset-Fake -Parts $parts
    $partial = Get-AppControlLayers -Session (New-Session) -AcceptanceStarted $acceptanceStarted
    $partialText = (@(Get-LayersSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'gal'; Region = 'westeurope'; Layers = $partial; Acceptance = (New-AcceptanceResult); Probe = $null; AppControlMode = 'audit' })) -join "`n")
    Assert-True ($partialText.Contains('- 6 van 10 delen gelezen na de late ronde; wat niet gelezen is, staat bij zijn onderdeel als NIET gemeten.') -and $partialText.Contains('- NIET gemeten: de staat van AppLocker en App Control is niet gelezen (de Run Command mislukte: de VM antwoordt niet).') -and $partialText.Contains('- NIET gemeten: deel events-rules (de Run Command mislukte: de VM antwoordt niet).')) "wat niet te lezen was, is NIET gemeten`n$((@($partialText -split "`n") | Where-Object { $_ -match 'NIET gemeten|delen gelezen' }) -join "`n")"
    $warning = @(Get-LayersWarning -Layers $partial)
    Assert-True ($warning.Count -eq 1 -and $warning[0] -match "De sectie 'Welke laag deed wat' is niet compleet: state \(de Run Command mislukte: de VM antwoordt niet\); events-rules .* Wat die delen meten, is NIET gemeten\.") "een waarschuwing, geen fout ($($warning -join ' | '))"
    Assert-Equal 0 @(Get-LayersWarning -Layers $layers).Count 'zonder problemen geen waarschuwing'
    Assert-Equal 0 @(Get-LayersSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'gal'; Region = 'westeurope' })).Count 'zonder lagen (de test-VM bereikte de stap niet) geen sectie'
    Assert-Equal '' (Get-LayersStatusText -Layers $null) 'zonder lagen geen zin'
}

Remove-Item -LiteralPath (New-Session).WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
Write-TestSummary
