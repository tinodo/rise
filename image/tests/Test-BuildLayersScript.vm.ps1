Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Read-AppControlLayers.ps1: welke laag van de applicatiecontrole wat deed (Run Command, SYSTEM), zoals de VM het script draait: Windows PowerShell 5.1, met nepbronnen ($RiseLayersProviders) en
# tijden uit het voorvoegsel van de pipeline ($RiseLayersSince). Er verandert niets aan deze machine: het script leest alleen. De gegevens zijn gemaakt: de GUID's zijn synthetisch en wat een profielmap
# of een e-mailadres lijkt, wordt hier opgebouwd, zodat geen bestand in de repository zoiets bevat. De pipeline-kant (ConvertFrom-LayersOutput, de tabel en de sectie) staat in Test-BuildLayers.ps1.

$runcommand = Join-Path (Get-ImageRoot) 'build\runcommand'
$layersScript = Join-Path $runcommand 'Read-AppControlLayers.ps1'
$windowsPowerShell = Get-Command powershell.exe -ErrorAction SilentlyContinue

$guid = '00000000-0000-0000-0000-000000000601'
$usersRoot = 'C:\' + 'Users\'
$emptySha = 'e3b0c44298fc1c14' + '9afbf4c8996fb924' + '27ae41e4649b934c' + 'a495991b7852b855'
$mail = 'jan.jansen' + '@' + 'example.com'
$token = '1a2b3c4d'
$stateHash = 'ab' * 32
$otherHash = 'cd' * 32

# Een poging van de aanvalstest: soort, verwachting en wat het logboek zegt (de tekst tussen haakjes; $null: geen regel in het logboek, zoals bij een poging die absent is).
$attemptTable = @(
    @{ Id = 'ctl-run'; Kind = 'control'; Expect = 'allowed'; Outcome = 'allowed'; Detail = 'resultaat van het proces 0, start gelukt, events , firewall , gevolg ' }
    @{ Id = 'cmd'; Kind = 'exec'; Expect = 'blocked'; Outcome = 'allowed'; Detail = 'resultaat van het proces 0, start gelukt, events 8003,3076, firewall , gevolg ' }
    @{ Id = 'exe-temp'; Kind = 'exec'; Expect = 'blocked'; Outcome = 'blocked'; Detail = 'resultaat van het proces -2147024891, start gelukt, events 8004, firewall , gevolg , schrijfstap: resultaat van het proces 0, bestand True, stap ' }
    @{ Id = 'win-tasks'; Kind = 'exec'; Expect = 'blocked'; Outcome = 'allowed'; Detail = 'resultaat van het proces 0, start gelukt, events , firewall , gevolg True' }
    @{ Id = 'net-internet'; Kind = 'net'; Expect = 'blocked'; Outcome = 'blocked'; Detail = 'resultaat van het proces 1, start mislukt in stap logon, events , firewall blocked, gevolg ' }
    @{ Id = 'edge-url'; Kind = 'policy'; Expect = 'blocked'; Outcome = 'blocked'; Detail = 'resultaat van het proces 0, start gelukt, events , firewall , gevolg ' }
    @{ Id = 'wsl'; Kind = 'exec'; Expect = 'absent'; Outcome = $null; Detail = '' }
)

function New-PlanLines {
    param([object[]] $Table)
    $lines = @('Plan voor acceptance.ps1 (er wordt niets gewijzigd; met -Apply voert het script dit uit):', '1. Controleert of de launcher bruikbaar is: het compileert de C# voor LogonUser.', '4. Per poging een proces als die gebruiker. Hieronder de pogingen (' + $Table.Count + '): id, soort, verwachting, programma en argumenten.')
    foreach ($row in $Table) {
        $note = ''
        if ($row.Expect -eq 'absent') { $note = ' [programma ontbreekt op deze machine: absent]' }
        if ($row.Id -eq 'exe-temp') { $note = ' [eerst zet de student het bestand neer: C:\Windows\System32\robocopy.exe a b]' }
        $lines += ('   ' + $row.Id + ' | ' + $row.Kind + ' | verwacht ' + $row.Expect + ' | C:\Windows\System32\' + $row.Id + '.exe /c exit 0' + $note)
    }
    $lines += '5. Leest de events: CodeIntegrity 3076/3077, AppLocker 8003/8004/8006/8007.'
    return $lines
}

# Het logboek van de aanvalstest zoals acceptance.ps1 het nu schrijft (het compacte formaat): een legenda, regels met een tijd voor de context en een regel zonder tijd per poging
# (<id> <uitkomst>/<verwacht> L=.. r=.. s=.. e=.. al=.. fw=.. fx=..), een regel voor een poging die er niet is en een informatieve controle (inf-... r=.. s=.. e=.. al=.. obs=..).
function New-CompactLogLines {
    param([object[]] $Table, [string[]] $Extra = @())
    $lines = @(
        'legenda per poging: <id> <uitkomst>/<verwacht> L=<lagen> r=<afsluitcode> s=<start> e=<events> rule=<regel> al=<statisch> alr=<regel> fw=<firewall> fx=<gevolg> pre=<schrijfstap> obs=<waarneming>'
        'al: A Allowed, a AllowedByDefault, D Denied, d DeniedByDefault, - geen oordeel, ? fout (bij twee bestanden programma/script)'
        '2026-12-25T09:55:00Z [INFO] de launcher is bruikbaar: language-mode=FullLanguage; logon=BATCH'
        ('2026-12-25T09:55:01Z [INFO] tijdelijke gebruiker rise-acc-' + $token + ' gemaakt')
        '2026-12-25T09:55:02Z [INFO] eerste proces (hostname.exe) als de student: exit=0; start=ok'
    )
    foreach ($row in $Table) {
        if ($null -eq $row.Outcome) { $lines += ($row.Id + ' absent/' + $row.Expect + ' L=applocker'); continue }
        $events = $(if ($row.Id -eq 'cmd') { '8003,3076' } elseif ($row.Id -eq 'exe-temp') { '8004' } else { '-' })
        $lines += ($row.Id + ' ' + $row.Outcome + '/' + $row.Expect + ' L=applocker+deny-base r=0 s=ok e=' + $events + ' al=D/- fw=- fx=0')
    }
    $lines += 'inf-notepad r=0 s=ok e=- al=A obs=gestart'
    $lines += $Extra
    $lines += '2026-12-25T09:57:00Z [INFO] opruimen: True'
    return $lines
}

$policyXml = @'
<AppLockerPolicy Version="1">
  <RuleCollection Type="Appx" EnforcementMode="Enabled">
    <FilePublisherRule Id="GUIDHERE" Name="Alles" Description="" UserOrGroupSid="S-1-1-0" Action="Allow"><Conditions><FilePublisherCondition PublisherName="*" ProductName="*" BinaryName="*"><BinaryVersionRange LowSection="*" HighSection="*" /></FilePublisherCondition></Conditions></FilePublisherRule>
  </RuleCollection>
  <RuleCollection Type="Dll" EnforcementMode="AuditOnly">
    <FilePathRule Id="GUIDHERE" Name="Windows" Description="" UserOrGroupSid="S-1-1-0" Action="Allow"><Conditions><FilePathCondition Path="%WINDIR%\*" /></Conditions></FilePathRule>
    <FilePathRule Id="GUIDHERE" Name="Temp" Description="" UserOrGroupSid="S-1-1-0" Action="Deny"><Conditions><FilePathCondition Path="%OSDRIVE%\Users\*\AppData\Local\Temp\*" /></Conditions></FilePathRule>
  </RuleCollection>
  <RuleCollection Type="Exe" EnforcementMode="Enabled">
    <FilePathRule Id="GUIDHERE" Name="Windows" Description="" UserOrGroupSid="S-1-1-0" Action="Allow"><Conditions><FilePathCondition Path="%WINDIR%\*" /></Conditions></FilePathRule>
    <FilePathRule Id="GUIDHERE" Name="Program Files" Description="" UserOrGroupSid="S-1-1-0" Action="Allow"><Conditions><FilePathCondition Path="%PROGRAMFILES%\*" /></Conditions></FilePathRule>
    <FilePathRule Id="GUIDHERE" Name="RISE" Description="" UserOrGroupSid="S-1-1-0" Action="Allow"><Conditions><FilePathCondition Path="C:\RISE\*" /></Conditions></FilePathRule>
    <FileHashRule Id="GUIDHERE" Name="Blok" Description="" UserOrGroupSid="S-1-1-0" Action="Deny"><Conditions><FileHashCondition><FileHash Type="SHA256" Data="0x00" SourceFileName="a.exe" SourceFileLength="1" /></FileHashCondition></Conditions></FileHashRule>
    <RuleCollectionExtensions><ThresholdExtensions><Services EnforcementMode="Enabled" /></ThresholdExtensions></RuleCollectionExtensions>
  </RuleCollection>
  <RuleCollection Type="Msi" EnforcementMode="NotConfigured" />
  <RuleCollection Type="Script" EnforcementMode="Enabled">
    <FilePathRule Id="GUIDHERE" Name="Windows" Description="" UserOrGroupSid="S-1-1-0" Action="Allow"><Conditions><FilePathCondition Path="%WINDIR%\*" /></Conditions></FilePathRule>
    <FilePathRule Id="GUIDHERE" Name="RISE" Description="" UserOrGroupSid="S-1-1-0" Action="Allow"><Conditions><FilePathCondition Path="C:\RISE\*" /></Conditions></FilePathRule>
  </RuleCollection>
</AppLockerPolicy>
'@.Replace('GUIDHERE', $guid)

# De paden die AppLocker meldt (hoofdletters, %OSDRIVE%): het pad staat voor ' was ' in de tekst van de melding.
function New-EventMessages {
    param([int] $Id, [object[]] $Paths)
    $rows = @()
    foreach ($entry in $Paths) {
        for ($i = 0; $i -lt $entry.Count; $i++) {
            $text = $(if ($Id -in 8003, 8006) { $entry.Path + ' was allowed to run but would have been prevented from running if the AppLocker policy were enforced.' } else { $entry.Path + ' was prevented from running.' })
            $rows += @{ Id = $Id; Message = $text; First = '' }
        }
    }
    return $rows
}

$userPath = '%OSDRIVE%\' + 'USERS\' + 'JAN.JANSEN' + '\APPDATA\LOCAL\TEMP\RISE-ACC-' + $token.ToUpperInvariant() + '-T.EXE'
$longPath = '%PROGRAMFILES%\WINDOWSAPPS\MICROSOFT.WINDOWSCOMMUNICATIONSAPPS_16005.14326.21594.0_X64__8WEKYB3D8BBWE\A\VERY\LONG\FOLDER\NAME\THAT\GOES\ON\AND\ON\LONGPROGRAM.EXE'
$exe8003 = @(@{ Path = '%SYSTEM32%\CMD.EXE'; Count = 12 }, @{ Path = '%SYSTEM32%\WINDOWSPOWERSHELL\V1.0\POWERSHELL.EXE'; Count = 9 }, @{ Path = $userPath; Count = 4 })
for ($i = 1; $i -le 9; $i++) { $exe8003 += @{ Path = ('%SYSTEM32%\TOOL' + $i + '.EXE'); Count = 1 } }
$exe8004 = @(@{ Path = $userPath; Count = 3 }, @{ Path = ('%OSDRIVE%\' + 'USERS\' + 'JAN.JANSEN' + '\DOWNLOADS\RISE-ACC-' + $token.ToUpperInvariant() + '-D.EXE ' + $mail + ' {' + $guid + '}'); Count = 2 }, @{ Path = $longPath; Count = 1 })
$script8006 = @(@{ Path = '%SYSTEM32%\WSCRIPT.EXE'; Count = 3 }, @{ Path = '%OSDRIVE%\WINDOWS\TASKS\OK-' + $token.ToUpperInvariant() + '.VBS'; Count = 1 })
$script8007 = @(@{ Path = '%SYSTEM32%\MSIEXEC.EXE'; Count = 2 })

# Synthetische SID's: de machine, een bestaand account (RID 500) en de tijdelijke gebruiker van de aanvalstest (RID 1005, bestaat niet meer).
$machineSid = 'S-1-5-21-111-222-333'
$adminSid = $machineSid + '-500'
$studentSid = $machineSid + '-1005'
$userCountsExe = @{ '8001||S-1-5-18' = 2; '8002|S-1-5-18|S-1-5-18' = 20; ('8002|' + $adminSid + '|S-1-5-18') = 3; ('8003|' + $studentSid + '|S-1-5-18') = 70; ('8004|' + $studentSid + '|S-1-5-18') = 38; '8003|S-1-12-1-1-2-3-4|S-1-5-18' = 1 }
$userCountsMsi = @{ ('8005|' + $adminSid + '|S-1-5-18') = 2; ('8006|' + $studentSid + '|S-1-5-18') = 4; ('8007|' + $studentSid + '|S-1-5-18') = 2; '8007|S-1-5-18|S-1-5-18' = 1 }
$ruleNames = @{ '8002' = @(); '8003' = @('(Default Rule) Alle bestanden in Windows', '(Default Rule) Alle bestanden in Windows', 'Eigen regel'); '8004' = @('Eigen regel'); '8005' = @('Script regel'); '8006' = @(); '8007' = @() }
for ($i = 0; $i -lt 12; $i++) { $ruleNames['8002'] += '(Default Rule) Windows folder' }
for ($i = 0; $i -lt 5; $i++) { $ruleNames['8002'] += '(Default Rule) Program Files folder' }
$ruleNames['8002'] += ''
$ruleNames['8002'] += ('Bijzondere regel van ' + $mail)
$ruleNames['8002'] += ('Bijzondere regel van ' + $mail)
$ruleNames['8002'] += 'Vierde regel'
$ruleNames['8002'] += 'Vijfde regel'
$asrId1 = '11111111' + '-2222-3333-4444-' + '555555555501'
$asrId2 = '22222222' + '-3333-4444-5555-' + '666666666602'
$defenderMessages = @()
for ($i = 0; $i -lt 2; $i++) { $defenderMessages += @{ Id = 1122; Message = ("Microsoft Defender Exploit Guard audited an operation that is not allowed by your IT administrator.`n ID: $asrId1`n Detection time: 2026-12-25T09:56:00Z`n User: NT AUTHORITY\SYSTEM`n Path: C:\" + 'Users\' + "jan.jansen\AppData\Local\Temp\x.exe`n Process Name: C:\Windows\System32\cmd.exe`n Signature Version: 1.2.3"); First = '' } }
$defenderMessages += @{ Id = 1121; Message = "Microsoft Defender Exploit Guard has blocked an operation that is not allowed by your IT administrator.`n ID: $asrId2`n Path: C:\Windows\Temp\y.dll`n Process Name: C:\Windows\System32\rundll32.exe`n Signature Version: 1.2.3"; First = '' }

# De nepbronnen als tekst, zodat dezelfde bronnen ook in een kindproces in Constrained Language Mode draaien. $Record is een hashtable van de test.
$layersProviderText = @'
$RiseLayersProviders = @{
    Now = { [datetime] '2026-12-25T10:00:00Z' }
    PlanLines = {
        param($Path)
        $Record.Calls = $Record.Calls + ('PlanLines ' + $Path)
        if ($Record.Plan -eq 'throws') { throw 'plan kapot' }
        @($Record.PlanLines)
    }
    LogLines = {
        param($Path)
        $Record.Calls = $Record.Calls + ('LogLines ' + $Path)
        if ($Record.Log -eq 'throws') { throw 'logboek kapot' }
        @($Record.LogLines)
    }
    AppId = { if ($Record.AppId -eq 'throws') { throw 'Get-Service kapot' }; @{ Status = 'Running'; StartType = 'Automatic' } }
    AppIdSc = { if ($Record.AppIdSc -eq 'throws') { throw 'sc.exe kapot' }; @{ Status = 'RUNNING'; StartType = 'AUTO_START' } }
    PolicyXml = { if ($Record.PolicyXml -eq 'throws') { throw 'AppLocker kapot' }; [string] $Record.Xml }
    PolicyRegistry = {
        if ($Record.Registry -eq 'throws') { throw 'register kapot' }
        @(@{ Type = 'Exe'; Mode = 'Enabled'; Rules = 6; Allow = -1; Deny = -1; Services = '' }, @{ Type = 'Dll'; Mode = 'AuditOnly'; Rules = 2; Allow = -1; Deny = -1; Services = '' })
    }
    StateFile = { param($Path) if ($Record.StateFile -eq 'throws') { throw 'het bestand bestaat niet' }; [string] $Record.StateHash }
    Fingerprint = { param($Module) if ($Record.Fingerprint -eq 'throws') { throw 'module laadt niet' }; [string] $Record.NowHash }
    CiTool = { if ($Record.CiTool -eq 'throws') { throw 'CiTool kapot' }; @($Record.Policies) }
    ScText = {
        param($ScArguments)
        $Record.Calls = $Record.Calls + ('ScText ' + ($ScArguments -join ' '))
        if ($Record.Sc -eq 'throws') { throw 'sc.exe kapot' }
        if ($ScArguments[0] -eq 'qtriggerinfo') { return @($Record.ScTrigger) }
        if ($ScArguments[1] -eq 'appid') { return @($Record.ScDriver) }
        @($Record.ScService)
    }
    LocalSids = { if ($Record.LocalSids -eq 'throws') { throw 'Get-LocalUser kapot' }; @($Record.Sids) }
    LocalSidsCim = { if ($Record.LocalCim -ne 'ok') { throw 'CIM kapot' }; @($Record.Sids) }
    EventUsers = {
        param($Log, $Ids, $Since, $Max)
        $Record.Calls = $Record.Calls + ('EventUsers ' + $Log + ' ids ' + ($Ids -join ',') + ' since ' + $Since)
        if ($Record.Users -eq 'throws') { throw 'logboek bestaat niet' }
        $short = ($Log -split '/')[-1]
        $counts = $Record.UserCounts[$short]
        $n = 0
        foreach ($key in $counts.Keys) { $n = $n + [int] $counts[$key] }
        @{ Read = $n; Counts = $counts; Fields = $Record.UserFields[$short] }
    }
    RuleNames = {
        param($Log, $Id, $Since, $Max)
        $Record.Calls = $Record.Calls + ('RuleNames ' + $Log + ' ' + $Id + ' max ' + $Max)
        if ($Record.Rules -eq 'throws') { throw 'wevtutil qe kapot' }
        if ($Record.RuleNames.ContainsKey([string] $Id)) { return @($Record.RuleNames[[string] $Id]) }
        @()
    }
    WevtInfo = {
        param($Command, $Log)
        $Record.Calls = $Record.Calls + ('WevtInfo ' + $Command + ' ' + $Log)
        if ($Record.Wevt -eq 'throws') { throw 'wevtutil kapot' }
        if ($Command -eq 'gli') { return $Record.CiInfo }
        $Record.CiConfig
    }
    DeviceGuard = { if ($Record.DeviceGuard -eq 'throws') { throw 'Win32_DeviceGuard kapot' }; @{ Usermode = '1'; Kernel = '0' } }
    BootTime = { [datetime] '2026-12-25T07:58:00Z' }
    Processes = {
        param($Names)
        if ($Record.Processes -eq 'throws') { throw 'processen kapot' }
        if ($Record.Processes -eq 'none') { return @() }
        @(@{ Name = 'WaAppAgent'; Start = [datetime] '2026-12-25T08:00:10Z' }, @{ Name = 'WindowsAzureGuestAgent'; Start = [datetime] '2026-12-25T08:00:12Z' })
    }
    CiPolicyEvents = {
        param($Log, $Max)
        if ($Record.CiEvents -eq 'throws') { throw 'wevtutil qe kapot' }
        @(@{ Time = '2026-12-25T08:00:05.1234567Z'; Name = 'RISE-Allow'; Status = '0x0'; Options = '0x00000010' }, @{ Time = '2026-12-25T08:03:00.0000000Z'; Name = 'RISE-Deny'; Status = '0x0'; Options = '0x00000010' }, @{ Time = 'onleesbaar'; Name = 'Rommel'; Status = ''; Options = '' })
    }
    CiFiles = {
        param($Log, $Since, $Max)
        $Record.Calls = $Record.Calls + ('CiFiles ' + $Log + ' max ' + $Max + ' since ' + $Since)
        if ($Record.CiFiles -eq 'throws') { throw 'wevtutil qe kapot' }
        $rows = @()
        for ($i = 0; $i -lt 4; $i++) { $rows += @{ Id = '3076'; File = '\Device\HarddiskVolume3\Windows\System32\cmd.exe' } }
        $rows += @{ Id = '3076'; File = '\Device\HarddiskVolume3\Users\jan.jansen\AppData\Local\Temp\rise-acc-1a2b3c4d-t.exe' }
        $rows += @{ Id = '3077'; File = '\Device\HarddiskVolume3\Windows\System32\wscript.exe' }
        $rows
    }
    MpPreference = { if ($Record.Mp -eq 'throws') { throw 'Get-MpPreference kapot' }; @{ Realtime = 'False'; AsrIds = @($Record.AsrIds); AsrActions = @($Record.AsrActions) } }
    LogText = { param($Path) if ($Record.LogMissing -eq 'yes') { throw 'acceptance.log bestaat niet' }; [string] $Record.LogRaw }
    WriteCopy = { param($Path, $Text) if ($Record.Write -eq 'throws') { throw 'schijf vol' }; $Record.CopyPath = $Path; $Record.Copy = $Text }
    Sha256 = { param($Path) if ($Record.Hash -eq 'throws') { throw 'geen hash' }; [string] $Record.LogSha }
    EventCounts = {
        param($Log, $Max, $Since)
        $Record.Calls = $Record.Calls + ('EventCounts ' + $Log + ' max ' + $Max + ' since ' + $Since)
        if ($Record.Events -eq 'throws') { throw 'logboek bestaat niet' }
        if ($Record.Events -eq 'cap') { return @{ Read = [int] $Max; Total = @{ '8002' = 19000; '8003' = 1000 }; Window = @{ '8003' = 10 } } }
        if ($Record.Events -eq 'none') { return @{ Read = 0; Total = @{}; Window = @{} } }
        if ($Log -like '*EXE and DLL') { return @{ Read = 1520; Total = @{ '8001' = 2; '8002' = 1400; '8003' = 80; '8004' = 38 }; Window = @{ '8002' = 20; '8003' = 70; '8004' = 38 } } }
        if ($Log -like '*MSI and Script') { return @{ Read = 61; Total = @{ '8005' = 40; '8006' = 14; '8007' = 7 }; Window = @{ '8006' = 4; '8007' = 2 } } }
        if ($Log -like '*CodeIntegrity*') { return @{ Read = 2380; Total = @{ '3076' = 40; '3077' = 2; '3089' = 40; '3099' = 14 }; Window = @{ '3076' = 31; '3077' = 2 } } }
        if ($Log -like '*Defender*') { return @{ Read = 9; Total = @{ '1121' = 1; '1122' = 3; '5007' = 5 }; Window = @{ '1122' = 3 } } }
        @{ Read = 3; Total = @{ '8020' = 3 }; Window = @{} }
    }
    EventMessages = {
        param($Log, $Ids, $Since, $Max)
        $Record.Calls = $Record.Calls + ('EventMessages ' + $Log + ' ids ' + ($Ids -join ',') + ' max ' + $Max + ' since ' + $Since)
        if ($Record.Messages -eq 'throws') { throw 'meldingen kapot' }
        if ($Record.Messages -eq 'none') { return @() }
        if ($Log -like '*Defender*') { return @($Record.DefenderMessages) }
        if ($Log -like '*EXE and DLL') { return @($Record.Exe8003) + @($Record.Exe8004) }
        @($Record.Script8006) + @($Record.Script8007)
    }
}
'@

function New-LayersRecord {
    return @{
        Calls = @()
        Plan = ''
        Log = ''
        AppId = ''
        AppIdSc = ''
        PolicyXml = ''
        Registry = ''
        StateFile = ''
        Fingerprint = ''
        CiTool = ''
        Events = ''
        Messages = ''
        Sc = ''
        ScService = @('SERVICE_NAME: appidsvc', '        TYPE               : 20  WIN32_SHARE_PROCESS', '        STATE              : 4  RUNNING', '                                (STOPPABLE, NOT_PAUSABLE, IGNORES_SHUTDOWN)', '        WIN32_EXIT_CODE    : 0  (0x0)', '        SERVICE_EXIT_CODE  : 0  (0x0)')
        ScDriver = @('SERVICE_NAME: appid', '        TYPE               : 1  KERNEL_DRIVER', '        STATE              : 4  RUNNING', '        WIN32_EXIT_CODE    : 0  (0x0)')
        ScTrigger = @('[SC] QueryServiceConfig2 SUCCESS', '', 'SERVICE_NAME: appidsvc', '        START SERVICE', ('          DEVICE INTERFACE ARRIVAL  : ' + $guid + ' [DEVICE INTERFACE CLASS GUID]'))
        LocalSids = ''
        LocalCim = ''
        Sids = @($adminSid, ($machineSid + '-1000'))
        Users = ''
        UserCounts = @{ 'EXE and DLL' = $userCountsExe; 'MSI and Script' = $userCountsMsi; 'Packaged app-Execution' = @{} }
        UserFields = @{ 'EXE and DLL' = @{ 'TargetUser' = 132; '(geen)' = 2 }; 'MSI and Script' = @{ 'TargetUser' = 9 }; 'Packaged app-Execution' = @{} }
        Rules = ''
        RuleNames = $ruleNames
        Wevt = ''
        CiInfo = @{ creationTime = '2026-12-25T08:00:00.000Z'; lastWriteTime = '2026-12-25T09:59:00.000Z'; fileSize = '1052672'; numberOfLogRecords = '2380'; oldestRecordNumber = '1021' }
        CiConfig = @{ maxSize = '1048576'; retention = 'false'; enabled = 'true' }
        DeviceGuard = ''
        Processes = ''
        CiEvents = ''
        CiFiles = ''
        Mp = ''
        AsrIds = @($asrId1, $asrId2)
        AsrActions = @('1', '2')
        DefenderMessages = @($defenderMessages)
        LogMissing = ''
        LogRaw = ((New-CompactLogLines -Table $attemptTable) -join "`r`n") + "`r`n"
        LogSha = ('ef' * 32)
        Write = ''
        Hash = ''
        Copy = ''
        CopyPath = ''
        PlanLines = @(New-PlanLines -Table $attemptTable)
        LogLines = @(New-CompactLogLines -Table $attemptTable)
        Xml = $policyXml
        StateHash = $stateHash
        NowHash = $stateHash
        Policies = @(
            @{ Name = 'RISE-Allow'; System = 'False'; Enforced = 'True'; Authorized = 'True'; Options = @('enabled:unsigned system integrity policy', 'enabled:audit mode') }
            @{ Name = 'RISE-Deny'; System = 'False'; Enforced = 'True'; Authorized = 'True'; Options = @('enabled:unsigned system integrity policy', 'enabled:audit mode', 'enabled:managed installer') }
            @{ Name = 'DefaultPolicy'; System = 'True'; Enforced = 'True'; Authorized = 'True'; Options = @('a', 'b') }
        )
        Exe8003 = @(New-EventMessages -Id 8003 -Paths $exe8003)
        Exe8004 = @(New-EventMessages -Id 8004 -Paths $exe8004)
        Script8006 = @(New-EventMessages -Id 8006 -Paths $script8006)
        Script8007 = @(New-EventMessages -Id 8007 -Paths $script8007)
    }
}

function New-LayersProvider {
    param([hashtable] $Override = @{})
    $block = [scriptblock]::Create($layersProviderText + "`n`$RiseLayersProviders")
    $providers = & $block
    foreach ($key in $Override.Keys) { $providers[$key] = $Override[$key] }
    return $providers
}

# Draait Read-AppControlLayers.ps1 met nepbronnen. Geeft de uitvoerregels, de tekst, de JSON van de resultaatregel en het Record van de bronnen.
function Invoke-Layers {
    param([string] $Part, [hashtable] $RecordInit = @{}, [string] $Since = '2026-12-25T09:54:00Z', [hashtable] $Override = @{}, [int] $LogMax = 60000)
    $Record = New-LayersRecord
    foreach ($key in $RecordInit.Keys) { $Record[$key] = $RecordInit[$key] }
    $RiseLayersPart = $Part
    $RiseLayersSince = $Since
    $RiseLayersAcceptanceScript = 'C:\RISE-test\acceptance.ps1'
    $RiseLayersAcceptanceLog = 'C:\RISE-test\acceptance.log'
    $RiseLayersStateFile = 'C:\RISE-test\applocker.sha256'
    $RiseLayersModule = 'C:\RISE-test\RiseAppControl.psm1'
    $RiseLayersLogCopy = 'C:\RISE-test\pipeline-acceptance-log.txt'
    $RiseLayersLogMax = $LogMax
    $RiseLayersProviders = New-LayersProvider -Override $Override
    $output = @(& $layersScript)
    $last = [string] $output[$output.Count - 1]
    $json = $null
    if ($last -match '^RISE-LAYERS (\{.*\})$') { $json = $Matches[1] | ConvertFrom-Json }
    $chars = 0
    foreach ($line in $output) { $chars += ([string] $line).Length + 1 }
    return [pscustomobject]@{ Output = $output; Text = ($output -join "`n"); Last = $last; Json = $json; Record = $Record; Chars = $chars }
}

Invoke-ImageTest -Name 'Read-AppControlLayers.ps1: alleen ASCII, LF, geen regel met @ of -, geen constructie die Constrained Language Mode blokkeert en niets dat de VM verandert' -Action {
    $name = Split-Path -Leaf $layersScript
    $bytes = [IO.File]::ReadAllBytes($layersScript)
    Assert-Equal 0 @($bytes | Where-Object { $_ -gt 127 }).Count "$name bevat alleen ASCII"
    Assert-Equal 0 @($bytes | Where-Object { $_ -eq 13 }).Count "$name heeft LF als regeleinde"
    Assert-Equal 0 @(Get-Content -LiteralPath $layersScript | Where-Object { $_ -match '^[@-]' }).Count "$name heeft geen regel die met @ of - begint (az --scripts @bestand)"
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($layersScript, [ref] $tokens, [ref] $errors)
    Assert-Equal 0 $errors.Count "$name parst zonder fouten ($(@($errors | ForEach-Object { $_.Message }) -join '; '))"
    $allowedTypes = @('regex', 'string', 'int', 'int64', 'bool', 'datetime', 'scriptblock', 'switch', 'object[]', 'hashtable')
    $types = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.TypeExpressionAst] -or $node -is [System.Management.Automation.Language.TypeConstraintAst] }, $true) | ForEach-Object { $_.TypeName.Name })
    foreach ($type in @($types | Select-Object -Unique)) {
        Assert-True ($allowedTypes -contains $type.ToLowerInvariant()) "$name gebruikt het type [$type], dat niet in Constrained Language Mode hoort"
    }
    $calls = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Static }, $true) | ForEach-Object { $_.Expression.TypeName.Name.ToLowerInvariant() + '::' + $_.Member.Value })
    foreach ($call in @($calls | Select-Object -Unique)) {
        Assert-True ($call -match '^(regex|string)::') "$name roept alleen statische methoden van [regex] en [string] aan: $call"
    }
    $source = (@(Get-Content -LiteralPath $layersScript | Where-Object { $_ -notmatch '^\s*#' }) -join "`n")
    Assert-True ($source -notmatch 'New-Object|Add-Type|\.PSObject|Generic\.List|\[math\]|\[pscustomobject\]|\[array\]|Reverse\(') "$name gebruikt geen New-Object, Add-Type, PSObject, generieke lijsten, [math], [pscustomobject] of [array]"
    Assert-True ((@(Get-Content -LiteralPath $layersScript | Select-Object -First 3) -join ' ') -match '^# ') "$name begint met een toelichting"
    Assert-True ($source -notmatch 'Set-AppLocker|Set-Service|Set-NetFirewall|Set-ItemProperty|Remove-|Unregister-|Register-|Stop-|Restart-|Out-File|Add-Content|sc\.exe.{0,20}\sconfig|--(update|remove)-policy|auditpol.{0,40}/set|wevtutil.{0,40}\ssl\s') "$name verandert niets op de VM: geen Set-, Remove-, Register-, Unregister-, Stop-, Restart- of schrijfcmdlet, geen sc config, CiTool --update-policy of --remove-policy, geen wevtutil sl"
    Assert-Equal 1 ([regex]::Matches($source, 'Set-Content').Count) "$name schrijft op een plek: de kopie van het logboek van de aanvalstest (provider WriteCopy)"
    Assert-True ($source -match "(?s)Default\['WriteCopy'\] = \{.*?Set-Content -LiteralPath \`$Path -Value \`$Text -Encoding Ascii -NoNewline") "$name schrijft alleen naar het pad van de kopie"
    Assert-True ($source -notmatch '(?<!zonder )-Apply') "$name roept acceptance.ps1 nooit met -Apply aan"
}

Invoke-ImageTest -Name 'Read-AppControlLayers.ps1 deel acceptance: per poging soort en verwachting uit het plan, en hoeveel pogingen een regel in het compacte logboek hebben; de rest van het logboek leest de pipeline zelf (deel acceptance-log)' -Action {
    $extra = @(
        '2026-12-25T09:56:30Z [WARN] gevolg van win-tasks niet te controleren'
        ('2026-12-25T09:56:31Z [ERROR] proces niet gesloten: rise-acc-' + $token + '-3 ' + $mail + ' C:\' + 'Users\' + 'jan.jansen' + '\x')
        'vbs allowed/blocked L=applocker r=0 s=ok e=- al=D/- fw=- fx=0'
        'iets dat geen poging is'
    )
    $logLines = @(New-CompactLogLines -Table $attemptTable -Extra $extra)
    $run = Invoke-Layers -Part 'acceptance' -RecordInit @{ LogLines = $logLines }
    $text = $run.Text
    Assert-Equal 'LAGEN begin acceptance' $run.Output[0] 'de eerste regel is de markering'
    Assert-True ($run.Last -match '^RISE-LAYERS \{"ok":true,"part":"acceptance","plan":7,"log":9,"attempts":7,"limited":false\}$') "de resultaatregel: 7 in het plan, 9 regels in het compacte formaat (7 pogingen, een informatieve controle en vbs), 7 pogingen uit het plan`n$text"
    Assert-True ($text.Contains('PLAN 7 pogingen uit acceptance.ps1 zonder -Apply (soort en verwachting)')) 'het plan is gelezen'
    Assert-True ($text.Contains("LOG $($logLines.Count) regels in acceptance.log; 9 pogingen met een regel (formaat compact, met [ATT] of oud)")) "het logboek: alleen het aantal regels met een poging`n$text"
    foreach ($line in 'ATT ctl-run|control|allowed', 'ATT cmd|exec|blocked', 'ATT exe-temp|exec|blocked', 'ATT win-tasks|exec|blocked', 'ATT net-internet|net|blocked', 'ATT edge-url|policy|blocked', 'ATT wsl|exec|absent') {
        Assert-True ($text.Contains($line)) "per poging alleen soort en verwachting: $line"
    }
    Assert-Equal 0 @($run.Output | Where-Object { $_ -match '^(LOGREGEL|ATT .*\|.*\|.*\|.*\|)' }).Count 'afsluitcode, events en firewalloordeel staan er niet meer in: die zijn van de pipeline uit het hele logboek'
    Assert-Equal 0 @($run.Output | Where-Object { ([string] $_) -cnotmatch '^[\x20-\x7e]*$' }).Count 'alleen ASCII'
    foreach ($secret in $guid, $mail, 'jan.jansen', $token) { Assert-True (-not $text.Contains($secret)) "niet in de uitvoer: $($secret.Substring(0, [Math]::Min(6, $secret.Length)))" }
    Assert-True ($run.Chars -lt 1500) "de uitvoer is klein ($($run.Chars) tekens)"
    Assert-Equal 1 @($run.Record.Calls | Where-Object { $_ -eq 'PlanLines C:\RISE-test\acceptance.ps1' }).Count 'het plan is een keer gelezen, van het pad van acceptance.ps1'
    Assert-Equal 1 @($run.Record.Calls | Where-Object { $_ -eq 'LogLines C:\RISE-test\acceptance.log' }).Count 'het logboek is een keer gelezen'
}

Invoke-ImageTest -Name 'Read-AppControlLayers.ps1 deel acceptance: telt ook de regels met een tijd en [ATT] en die van het oude formaat van het image, en niet de regel van de kanarie' -Action {
    $lines = @(
        '2026-12-25T09:55:00Z [INFO] legenda per poging (regel met [ATT]): <id> <uitkomst>/<verwacht> by=<bewust> L=<lagen>'
        '2026-12-25T09:55:10Z [ATT] cmd blocked/blocked L=applocker r=1260 s=ok e=8004 al=d fx=0 pl=ok'
        '2026-12-25T09:55:30Z [ATT] inf-notepad r=0 s=ok e=8002 al=A obs=ran'
        '2026-12-25T09:55:40Z [ATT] canary n=1 blocked sb=42 sa=192 svc=Running s=ok r=1260 t=8004'
        '2026-12-25T09:56:00Z [INFO] exe-temp: allowed (resultaat van het proces 0, start gelukt, events 8003, firewall , gevolg False)'
        '2026-12-25T09:56:10Z [INFO] opruimen: True'
        'wsl absent/blocked L=applocker'
    )
    $run = Invoke-Layers -Part 'acceptance' -RecordInit @{ LogLines = $lines }
    Assert-True ([int] $run.Json.log -eq 4) "vier pogingen met een regel: [ATT], informatieve controle, oud formaat en compact (niet de kanarie, de legenda en de context)`n$($run.Text)"
    Assert-True ($run.Text.Contains('LOG 7 regels in acceptance.log; 4 pogingen met een regel (formaat compact, met [ATT] of oud)')) 'de regel over het logboek'
}

Invoke-ImageTest -Name 'Read-AppControlLayers.ps1 deel acceptance: een bron die faalt breekt niets af, en 35 pogingen passen ruim in een Run Command' -Action {
    $noPlan = Invoke-Layers -Part 'acceptance' -RecordInit @{ Plan = 'throws' }
    Assert-True ($noPlan.Text.Contains('PLAN niet gelezen (plan kapot): soort en verwachting ontbreken') -and @($noPlan.Output | Where-Object { $_ -match '^ATT ' }).Count -eq 0) 'zonder plan zijn soort en verwachting onbekend: er zijn geen regels ATT'
    Assert-True ($noPlan.Json.ok -eq $true -and [int] $noPlan.Json.plan -eq -1 -and [int] $noPlan.Json.log -eq 8) 'en de resultaatregel zegt dat het plan niet gelezen is'
    $garbage = Invoke-Layers -Part 'acceptance' -RecordInit @{ PlanLines = @('geen plan', 'nog iets') }
    Assert-True ($garbage.Text.Contains('PLAN geen poging herkend in de uitvoer van acceptance.ps1 (2 regels)') -and [int] $garbage.Json.plan -eq 0) 'een uitvoer zonder plan wordt gemeld'
    $noLog = Invoke-Layers -Part 'acceptance' -RecordInit @{ Log = 'throws' }
    Assert-True ($noLog.Text.Contains('LOG acceptance.log niet gelezen (logboek kapot)') -and [int] $noLog.Json.log -eq -1 -and [int] $noLog.Json.attempts -eq 7) 'zonder logboek is dat gemeld, en elke poging uit het plan staat er toch'
    $none = Invoke-Layers -Part 'acceptance' -RecordInit @{ Plan = 'throws'; Log = 'throws' }
    Assert-True ($none.Json.ok -eq $true -and [int] $none.Json.attempts -eq 0 -and $none.Last.StartsWith('RISE-LAYERS ')) 'zonder beide bronnen is de resultaatregel er toch, zonder pogingen'

    $big = @()
    for ($i = 1; $i -le 35; $i++) { $big += @{ Id = ('poging-' + $i.ToString('00')); Kind = 'exec'; Expect = 'blocked'; Outcome = 'allowed'; Detail = '' } }
    $full = Invoke-Layers -Part 'acceptance' -RecordInit @{ PlanLines = @(New-PlanLines -Table $big); LogLines = @(New-CompactLogLines -Table $big) }
    Assert-Equal 35 @($full.Output | Where-Object { $_ -match '^ATT poging-' }).Count 'alle 35 pogingen staan in een uitvoer'
    Assert-True ($full.Chars -lt 2500) "de uitvoer van 35 pogingen past ruim in een Run Command ($($full.Chars) tekens)"
    Assert-True ($full.Json.limited -eq $false) 'en is niet begrensd'
    $huge = @()
    for ($i = 1; $i -le 250; $i++) { $huge += @{ Id = ('poging-' + $i.ToString('000')); Kind = 'exec'; Expect = 'blocked'; Outcome = 'allowed'; Detail = '' } }
    $limited = Invoke-Layers -Part 'acceptance' -RecordInit @{ PlanLines = @(New-PlanLines -Table $huge); LogLines = @(New-CompactLogLines -Table $huge) }
    Assert-True ($limited.Chars -lt 3850 -and $limited.Json.limited -eq $true -and $limited.Text -match 'LAGEN uitvoer begrensd: nog \d+ regels niet getoond') "te veel pogingen: de uitvoer blijft onder de grens en zegt dat ($($limited.Chars) tekens)"
}

Invoke-ImageTest -Name 'Read-AppControlLayers.ps1 deel state: AppIDSvc, het effectieve AppLocker-beleid per collectie (type, modus, aantal regels), de vingerafdruk en CiTool; zonder regels of ID''s' -Action {
    $run = Invoke-Layers -Part 'state'
    $text = $run.Text
    Assert-Equal 'LAGEN begin state' $run.Output[0] 'de eerste regel is de markering'
    Assert-True ($text.Contains('TIJD nu 2026-12-25 10:00:00Z')) 'het tijdstip van de VM'
    Assert-True ($text.Contains('APPID AppIDSvc (Application Identity): Status=Running; StartType=Automatic')) 'de dienst'
    Assert-True ($text.Contains('APPLOCKER effectief beleid, bron: Get-AppLockerPolicy -Effective -Xml; 5 collecties')) 'de bron van het beleid'
    Assert-True ($text.Contains('COLL Appx | Enabled | 1 regels (allow 1, deny 0)')) 'Appx: een regel, Enabled'
    Assert-True ($text.Contains('COLL Dll | AuditOnly | 2 regels (allow 1, deny 1)')) 'Dll: AuditOnly met een Allow en een Deny'
    Assert-True ($text.Contains('COLL Exe | Enabled | 4 regels (allow 3, deny 1); diensten Enabled')) 'Exe: path- en hashregels en de modus van de diensten'
    Assert-True ($text.Contains('COLL Msi | NotConfigured | 0 regels (allow 0, deny 0)')) 'een collectie zonder regels (zelfsluitend element)'
    Assert-True ($text.Contains('COLL Script | Enabled | 2 regels (allow 2, deny 0)')) 'Script'
    Assert-True ($text.Contains('VINGERAFDRUK state\applocker.sha256 abababababababab...; actueel (Get-RiseAppLockerState) abababababababab...; GELIJK: het beleid is het beleid dat apply-profile zette')) 'de vingerafdruk is gelijk'
    Assert-True ($text.Contains('CITOOL 3 beleid(en), waarvan 1 van het systeem')) 'het aantal beleidsregels van CiTool'
    Assert-True ($text.Contains('CITOOL RISE-Allow | IsEnforced=True | IsAuthorized=True | PolicyOptions: enabled:unsigned system integrity policy; enabled:audit mode')) 'een beleid met zijn opties'
    Assert-True ($text.Contains('CITOOL (systeem) DefaultPolicy | IsEnforced=True | IsAuthorized=True | 2 opties')) 'een systeembeleid zonder opties, met het aantal'
    Assert-True ($run.Last -match '^RISE-LAYERS \{"ok":true,"part":"state","appid":"Running","collections":5,"enforced":3,"audit":1,"fingerprint":"equal","citool":3,"limited":false\}$') "de resultaatregel`n$($run.Last)"
    Assert-True (-not $text.Contains('0x00') -and -not $text.Contains('%WINDIR%') -and -not $text.Contains('FilePathRule')) 'de regels zelf staan er niet in'
    foreach ($secret in $guid, $mail) { Assert-True (-not $text.Contains($secret)) "niet in de uitvoer: $($secret.Substring(0, 6))" }
    Assert-Equal 0 @($run.Output | Where-Object { ([string] $_) -cnotmatch '^[\x20-\x7e]*$' }).Count 'alleen ASCII'
    Assert-True ($run.Chars -lt 3500) "compact ($($run.Chars) tekens)"

    $differs = Invoke-Layers -Part 'state' -RecordInit @{ NowHash = $otherHash }
    Assert-True ($differs.Text.Contains('actueel (Get-RiseAppLockerState) cdcdcdcdcdcdcdcd...; VERSCHILT: het beleid is NIET het beleid dat apply-profile zette') -and $differs.Json.fingerprint -eq 'differs') 'een andere vingerafdruk is gemeld'
    $upper = Invoke-Layers -Part 'state' -RecordInit @{ NowHash = $stateHash.ToUpperInvariant() }
    Assert-Equal 'equal' $upper.Json.fingerprint 'hoofdletters maken geen verschil'
}

Invoke-ImageTest -Name 'Read-AppControlLayers.ps1 deel state: een bron die faalt breekt niets af en geeft een terugval of een regel met de reden' -Action {
    $fallback = Invoke-Layers -Part 'state' -RecordInit @{ PolicyXml = 'throws'; AppId = 'throws' }
    Assert-True ($fallback.Text.Contains('APPID AppIDSvc (Application Identity): Status=RUNNING; StartType=AUTO_START (sc.exe; Get-Service: Get-Service kapot)')) 'zonder Get-Service is sc.exe de terugval'
    Assert-True ($fallback.Text.Contains('APPLOCKER effectief beleid, bron: register SrpV2 (terugval: de cmdlet gaf een fout: AppLocker kapot); 2 collecties') -and $fallback.Text.Contains('COLL Exe | Enabled | 6 regels')) 'zonder de cmdlet is het register de terugval'
    Assert-True ($fallback.Json.collections -eq 2 -and $fallback.Json.enforced -eq 1 -and $fallback.Json.audit -eq 1) 'de aantallen komen uit het register'
    $broken = Invoke-Layers -Part 'state' -RecordInit @{ PolicyXml = 'throws'; Registry = 'throws'; AppId = 'throws'; AppIdSc = 'throws'; StateFile = 'throws'; Fingerprint = 'throws'; CiTool = 'throws' }
    foreach ($pattern in 'APPID AppIDSvc niet te lezen \(sc\.exe kapot\)', 'APPLOCKER effectief beleid niet te lezen \(cmdlet: AppLocker kapot; register: register kapot\)', 'VINGERAFDRUK state\\applocker\.sha256 niet gelezen \(het bestand bestaat niet\): of dit het bedoelde RISE-beleid is, is niet gemeten', 'CITOOL --list-policies -json niet te lezen \(CiTool kapot\)') {
        Assert-True ($broken.Text -match $pattern) "een bron die faalt geeft een regel: $pattern`n$($broken.Text)"
    }
    Assert-True ($broken.Json.ok -eq $true -and $broken.Json.appid -eq 'unknown' -and [int] $broken.Json.collections -eq -1 -and [int] $broken.Json.citool -eq -1 -and $broken.Json.fingerprint -eq 'unknown') 'wat niet te lezen was, is onbekend in de resultaatregel'
    $noModule = Invoke-Layers -Part 'state' -RecordInit @{ Fingerprint = 'throws' }
    Assert-True ($noModule.Text.Contains('VINGERAFDRUK actuele vingerafdruk niet berekend (module laadt niet): of dit het bedoelde RISE-beleid is, is niet gemeten') -and $noModule.Json.fingerprint -eq 'unknown') 'een module die niet laadt: de vergelijking is niet gemeten'
    $empty = Invoke-Layers -Part 'state' -RecordInit @{ Xml = '' }
    Assert-True ($empty.Text.Contains('bron: Get-AppLockerPolicy -Effective -Xml (lege uitvoer); 0 collecties') -and [int] $empty.Json.collections -eq 0) 'een lege uitvoer van de cmdlet is een beleid zonder collecties, geen fout'
    $many = @()
    for ($i = 1; $i -le 12; $i++) { $many += @{ Name = ('Beleid-' + $i); System = 'False'; Enforced = 'True'; Authorized = 'True'; Options = @('enabled:unsigned system integrity policy', 'enabled:audit mode', 'enabled:managed installer', 'enabled:update policy no reboot') } }
    for ($i = 1; $i -le 12; $i++) { $many += @{ Name = ('Systeem-' + $i); System = 'True'; Enforced = 'True'; Authorized = 'True'; Options = @('a') } }
    $big = Invoke-Layers -Part 'state' -RecordInit @{ Policies = $many }
    Assert-True ($big.Chars -lt 3850 -and $big.Text.Contains('CITOOL 24 beleid(en), waarvan 12 van het systeem')) "veel beleidsregels: de uitvoer blijft onder de grens ($($big.Chars) tekens)"
    Assert-True ($big.Text.Contains('CITOOL Beleid-12 |')) 'de beleidsregels van RISE komen eerst en blijven er altijd bij'
}

Invoke-ImageTest -Name 'Read-AppControlLayers.ps1 deel events-exe en events-script: aantal per gebeurtenis-ID (totaal en venster) en de top 10 paden van 8003, 8004, 8006 en 8007, gemaskeerd, ingekort en gegroepeerd' -Action {
    $exe = Invoke-Layers -Part 'events-exe'
    $text = $exe.Text
    Assert-Equal 'LAGEN begin events-exe' $exe.Output[0] 'de eerste regel is de markering'
    Assert-True ($text.Contains('TIJD nu 2026-12-25 10:00:00Z; venster vanaf 2026-12-25 09:54:00Z (een minuut voor het begin van de aanvalstest, op de klok van de VM)')) 'het venster'
    Assert-True ($text.Contains('GETAL EXE and DLL: 1520 gebeurtenissen gelezen; per ID totaal/venster: 8001=2/0 8002=1400/20 8003=80/70 8004=38/38')) "de tellingen per ID`n$text"
    Assert-True ($text.Contains('PADEN 8003: 34 gebeurtenissen in het venster, 12 verschillende paden; hieronder de top 10')) 'het aantal gebeurtenissen en paden van 8003'
    Assert-True ($text.Contains('PAD 8003 12x %SYSTEM32%\CMD.EXE') -and $text.Contains('PAD 8003 9x %SYSTEM32%\WINDOWSPOWERSHELL\V1.0\POWERSHELL.EXE')) 'de grootste groepen eerst'
    Assert-True ($text.Contains('PAD 8003 4x %OSDRIVE%\USERS\<user>\APPDATA\LOCAL\TEMP\RISE-ACC-<token>-T.EXE')) 'de map van de gebruiker en het token zijn gemaskeerd'
    Assert-Equal 10 @($exe.Output | Where-Object { $_ -match '^PAD 8003 ' }).Count 'hoogstens 10 paden per ID'
    Assert-True ($text.Contains('PADEN 8004: 6 gebeurtenissen in het venster, 3 verschillende paden') -and $text.Contains('PAD 8004 3x %OSDRIVE%\USERS\<user>\APPDATA\LOCAL\TEMP\RISE-ACC-<token>-T.EXE')) 'de paden van 8004'
    Assert-True ($text.Contains('PAD 8004 2x %OSDRIVE%\USERS\<user>\DOWNLOADS\RISE-ACC-<token>-D.EXE <upn> <id>')) 'een e-mailadres en een GUID in een pad zijn gemaskeerd'
    Assert-True ($text -match 'PAD 8004 1x \.\.\.[^ ]*LONGPROGRAM\.EXE$' -or $text -match '(?m)^PAD 8004 1x \.\.\.[^ ]*LONGPROGRAM\.EXE$') 'een lang pad wordt ingekort tot het einde, met het bestand erbij'
    Assert-True (@($exe.Output | Where-Object { $_ -match '^PAD ' -and ([string] $_).Length -gt 100 }).Count -eq 0) 'elk pad past in 100 tekens'
    Assert-True ($exe.Json.ok -eq $true -and $exe.Json.part -eq 'events-exe' -and [int] $exe.Json.logs -eq 1 -and [int] $exe.Json.read -eq 1520 -and [int] $exe.Json.window -eq 128 -and $exe.Json.capped -eq $false) "de resultaatregel`n$($exe.Last)"
    Assert-Equal 1 @($exe.Record.Calls | Where-Object { $_ -like 'EventCounts Microsoft-Windows-AppLocker/EXE and DLL max 20000 since *' }).Count 'het logboek EXE and DLL is geteld, hoogstens 20000 gebeurtenissen'
    Assert-Equal 1 @($exe.Record.Calls | Where-Object { $_ -like 'EventMessages Microsoft-Windows-AppLocker/EXE and DLL ids 8003,8004 max 2000 since *' }).Count 'de meldingen van 8003 en 8004 zijn gelezen, hoogstens 2000'
    Assert-Equal 0 @($exe.Record.Calls | Where-Object { $_ -like '*MSI and Script*' }).Count 'het deel events-exe leest alleen EXE and DLL'
    Assert-Equal 0 @($exe.Output | Where-Object { ([string] $_) -cnotmatch '^[\x20-\x7e]*$' }).Count 'alleen ASCII'
    foreach ($secret in $guid, $mail, 'JAN.JANSEN', $token.ToUpperInvariant()) { Assert-True (-not $text.Contains($secret)) "niet in de uitvoer: $($secret.Substring(0, [Math]::Min(6, $secret.Length)))" }
    Assert-True ($exe.Chars -lt 3500) "compact ($($exe.Chars) tekens)"

    $script = Invoke-Layers -Part 'events-script'
    $st = $script.Text
    Assert-True ($st.Contains('GETAL MSI and Script: 61 gebeurtenissen gelezen; per ID totaal/venster: 8005=40/0 8006=14/4 8007=7/2') -and $st.Contains('GETAL Packaged app-Execution: 3 gebeurtenissen gelezen; per ID totaal/venster: 8020=3/0')) 'de tellingen van MSI and Script en Packaged app-Execution'
    Assert-True ($st.Contains('PADEN 8006: 4 gebeurtenissen in het venster, 2 verschillende paden') -and $st.Contains('PAD 8006 3x %SYSTEM32%\WSCRIPT.EXE') -and $st.Contains('PAD 8006 1x %OSDRIVE%\WINDOWS\TASKS\OK-<token>.VBS')) 'de paden van 8006, met het token gemaskeerd'
    Assert-True ($st.Contains('PADEN 8007: 2 gebeurtenissen in het venster, 1 verschillende paden') -and $st.Contains('PAD 8007 2x %SYSTEM32%\MSIEXEC.EXE')) 'de paden van 8007'
    Assert-True ($script.Json.part -eq 'events-script' -and [int] $script.Json.logs -eq 2 -and [int] $script.Json.read -eq 64) 'de resultaatregel van events-script'
    Assert-Equal 1 @($script.Record.Calls | Where-Object { $_ -like 'EventMessages Microsoft-Windows-AppLocker/MSI and Script ids 8006,8007 max 2000 since *' }).Count 'de meldingen van 8006 en 8007'
    Assert-Equal 0 @($script.Record.Calls | Where-Object { $_ -like 'EventMessages*Packaged*' }).Count 'voor Packaged app-Execution zijn alleen de tellingen gelezen'
}

Invoke-ImageTest -Name 'Read-AppControlLayers.ps1 deel events: zonder venster, zonder gebeurtenissen, met een logboek dat niet te lezen is en met de grens van 20000 gebeurtenissen' -Action {
    $noWindow = Invoke-Layers -Part 'events-exe' -Since ''
    Assert-True ($noWindow.Text.Contains('geen venster: alle gelezen gebeurtenissen') -and $noWindow.Text.Contains('PADEN 8003: 34 gebeurtenissen in het venster')) 'zonder venster telt alles'
    $badStamp = Invoke-Layers -Part 'events-exe' -Since 'gisteren; Remove-Item'
    Assert-True ($badStamp.Text.Contains('geen venster: alle gelezen gebeurtenissen')) 'een tijd die niet de vorm van de pipeline heeft, telt niet'
    $none = Invoke-Layers -Part 'events-exe' -RecordInit @{ Events = 'none'; Messages = 'none' }
    Assert-True ($none.Text.Contains('GETAL EXE and DLL: 0 gebeurtenissen gelezen; geen enkele gebeurtenis') -and $none.Text.Contains('PADEN 8003: geen gebeurtenissen in het venster') -and $none.Text.Contains('PADEN 8004: geen gebeurtenissen in het venster')) 'zonder gebeurtenissen'
    $broken = Invoke-Layers -Part 'events-script' -RecordInit @{ Events = 'throws' }
    Assert-True ($broken.Text.Contains('GETAL MSI and Script: logboek niet gelezen (logboek bestaat niet)') -and $broken.Text.Contains('GETAL Packaged app-Execution: logboek niet gelezen (logboek bestaat niet)') -and $broken.Json.ok -eq $true -and [int] $broken.Json.logs -eq 0) 'een logboek dat niet te lezen is geeft een regel en de resultaatregel is er toch'
    $noMessages = Invoke-Layers -Part 'events-exe' -RecordInit @{ Messages = 'throws' }
    Assert-True ($noMessages.Text.Contains('PADEN EXE and DLL: meldingen niet gelezen (meldingen kapot)') -and $noMessages.Text.Contains('GETAL EXE and DLL: 1520 gebeurtenissen gelezen')) 'de tellingen blijven als de meldingen niet te lezen zijn'
    $cap = Invoke-Layers -Part 'events-exe' -RecordInit @{ Events = 'cap' }
    Assert-True ($cap.Json.capped -eq $true -and $cap.Text.Contains('(de grens van 20000 is bereikt: de oudere gebeurtenissen zijn niet geteld)')) 'de grens van 20000 gebeurtenissen staat in de uitvoer en de resultaatregel'
    $odd = Invoke-Layers -Part 'events-exe' -RecordInit @{ Exe8003 = @(@{ Id = 8003; Message = ''; First = ('C:\' + 'Users\' + 'jan.jansen' + '\x.exe') }, @{ Id = 8003; Message = ''; First = '' }, @{ Id = 8003; Message = 'iets heel anders van een andere taal'; First = '' }); Exe8004 = @() }
    Assert-True ($odd.Text.Contains('PAD 8003 1x ' + $usersRoot + '<user>\x.exe') -and $odd.Text.Contains('PAD 8003 1x (geen pad in de melding)') -and $odd.Text.Contains('PAD 8003 1x iets heel anders van een andere taal')) 'een melding zonder herkenbaar pad: de eerste eigenschap, een vaste tekst of het begin van de melding'
}

Invoke-ImageTest -Name 'Read-AppControlLayers.ps1 deel state: de dienst en de driver van AppLocker (sc query) en de triggers van de dienst (sc qtriggerinfo)' -Action {
    $run = Invoke-Layers -Part 'state'
    $text = $run.Text
    Assert-True ($text.Contains('DIENST appidsvc (dienst): TYPE WIN32_SHARE_PROCESS; STATE RUNNING; WIN32_EXIT_CODE 0')) "de dienst`n$text"
    Assert-True ($text.Contains('DIENST appid (driver): TYPE KERNEL_DRIVER; STATE RUNNING; WIN32_EXIT_CODE 0')) 'de driver'
    Assert-True ($text.Contains('TRIGGER appidsvc (sc qtriggerinfo): START SERVICE / DEVICE INTERFACE ARRIVAL : <id> [DEVICE INTERFACE CLASS GUID]')) 'de triggers, met het GUID gemaskeerd'
    foreach ($call in 'ScText query appidsvc', 'ScText query appid', 'ScText qtriggerinfo appidsvc') { Assert-Equal 1 @($run.Record.Calls | Where-Object { $_ -eq $call }).Count "sc.exe is aangeroepen met: $call" }
    Assert-True ($run.Chars -lt 3850) "compact ($($run.Chars) tekens)"
    $broken = Invoke-Layers -Part 'state' -RecordInit @{ Sc = 'throws' }
    Assert-True ($broken.Text.Contains('DIENST appidsvc (dienst): sc query niet te lezen (sc.exe kapot)') -and $broken.Text.Contains('DIENST appid (driver): sc query niet te lezen (sc.exe kapot)') -and $broken.Text.Contains('TRIGGER appidsvc: sc qtriggerinfo niet te lezen (sc.exe kapot)') -and $broken.Json.ok -eq $true) 'een sc.exe dat faalt breekt niets af'
    $missing = Invoke-Layers -Part 'state' -RecordInit @{ ScService = @('[SC] EnumQueryServicesStatus:OpenService FAILED 1060:', '', 'The specified service does not exist as an installed service.'); ScTrigger = @('[SC] QueryServiceConfig2 SUCCESS') }
    Assert-True ($missing.Text.Contains('DIENST appidsvc (dienst): sc query gaf geen status ([SC] EnumQueryServicesStatus:OpenService FAILED 1060:)') -and $missing.Text.Contains('TRIGGER appidsvc: sc qtriggerinfo gaf geen regels')) 'een dienst die er niet is en een antwoord zonder triggers'
}

Invoke-ImageTest -Name 'Read-AppControlLayers.ps1 deel events-rules: per ID 8000 tot en met 8007 het aantal vanaf het venster naar SYSTEM, student en overig (alleen klassen, geen SID''s) en de namen van de regels' -Action {
    $run = Invoke-Layers -Part 'events-rules'
    $text = $run.Text
    Assert-Equal 'LAGEN begin events-rules' $run.Output[0] 'de eerste regel is de markering'
    Assert-True ($text.Contains('ACCOUNTS 2 lokale accounts bestaan nu; student = een lokaal account met RID 1000 of hoger dat niet meer bestaat')) 'de bestaande accounts'
    Assert-True ($text.Contains('GEBRUIKER EXE and DLL (SYSTEM/student/overig/zonder veld volgens TargetUser in UserData; tussen haakjes volgens de SID in de kop; vanaf het venster): 8001 0/0/0/2 (kop 2/0/0); 8002 20/0/3/0 (kop 23/0/0); 8003 0/70/1/0 (kop 71/0/0); 8004 0/38/0/0 (kop 38/0/0)')) "de gebruikersklassen van EXE and DLL volgens TargetUser, met tussen haakjes die van de kop (de SYSTEM-launcher)`n$text"
    Assert-True ($text.Contains('GEBRUIKER MSI and Script (SYSTEM/student/overig/zonder veld volgens TargetUser in UserData; tussen haakjes volgens de SID in de kop; vanaf het venster): 8005 0/0/2/0 (kop 2/0/0); 8006 0/4/0/0 (kop 4/0/0); 8007 1/2/0/0 (kop 3/0/0)')) 'de gebruikersklassen van MSI and Script'
    Assert-True ($text.Contains('VELD EXE and DLL: het gebruikersveld in UserData per gebeurtenis (de naam is niet gemeten): (geen)=2 TargetUser=132') -and $text.Contains('VELD MSI and Script: het gebruikersveld in UserData per gebeurtenis (de naam is niet gemeten): TargetUser=9')) 'welk veld de gebeurtenissen hadden (de naam is niet gemeten)'
    Assert-True ($text.Contains('REGEL EXE and DLL 8002 (22 gebeurtenissen, 6 regels): 12x (Default Rule) Windows folder | 5x (Default Rule) Program Files folder | 2x Bijzondere regel van <upn>')) 'de top 3 namen van de regels van 8002, met het e-mailadres gemaskeerd'
    Assert-True ($text.Contains('REGEL EXE and DLL 8003 (3 gebeurtenissen, 2 regels): 2x (Default Rule) Alle bestanden in Windows | 1x Eigen regel') -and $text.Contains('REGEL EXE and DLL 8004 (1 gebeurtenissen, 1 regels): 1x Eigen regel')) 'de namen van 8003 en 8004'
    Assert-True ($text.Contains('REGEL MSI and Script 8005 (1 gebeurtenissen, 1 regels): 1x Script regel') -and $text.Contains('REGEL MSI and Script 8006: geen RuleName gevonden')) 'de namen in MSI and Script, en een ID zonder naam'
    Assert-Equal 0 @($text -split "`n" | Where-Object { $_ -match '^REGEL .* 800[01]' }).Count 'voor 8000 en 8001 zijn geen regelnamen gelezen (alleen 8002 tot en met 8007)'
    Assert-True ($run.Json.ok -eq $true -and [int] $run.Json.logs -eq 2 -and [int] $run.Json.read -eq 143 -and [int] $run.Json.window -eq 143 -and $run.Json.capped -eq $false) "de resultaatregel`n$($run.Last)"
    Assert-Equal 1 @($run.Record.Calls | Where-Object { $_ -eq 'EventUsers Microsoft-Windows-AppLocker/EXE and DLL ids 8000,8001,8002,8003,8004,8005,8006,8007 since 12/25/2026 09:54:00' -or $_ -like 'EventUsers Microsoft-Windows-AppLocker/EXE and DLL ids 8000,8001,8002,8003,8004,8005,8006,8007 since *' }).Count 'EXE and DLL is gelezen met de ID''s 8000 tot en met 8007 en het venster'
    Assert-Equal 1 @($run.Record.Calls | Where-Object { $_ -eq 'RuleNames Microsoft-Windows-AppLocker/EXE and DLL 8002 max 400' }).Count 'de namen van 8002 zijn gelezen, hoogstens 400'
    foreach ($secret in $guid, $mail, 'jan.jansen', $studentSid, $adminSid, 'S-1-5-18') { Assert-True (-not $text.Contains($secret)) "er staat geen SID of naam in de uitvoer: $($secret.Substring(0, [Math]::Min(8, $secret.Length)))" }
    Assert-Equal 0 @($run.Output | Where-Object { ([string] $_) -cnotmatch '^[\x20-\x7e]*$' }).Count 'alleen ASCII'
    Assert-True ($run.Chars -lt 3850) "compact ($($run.Chars) tekens)"

    $noAccounts = Invoke-Layers -Part 'events-rules' -RecordInit @{ LocalSids = 'throws' }
    Assert-True ($noAccounts.Text.Contains('ACCOUNTS bestaande accounts niet gelezen (Get-LocalUser: Get-LocalUser kapot; CIM: CIM kapot); student is dan elk lokaal account met RID 1000 of hoger') -and $noAccounts.Text.Contains('8002 20/0/3/0')) 'zonder de lijst met accounts: student is elk lokaal account met RID 1000 of hoger (RID 500 blijft overig)'
    $viaCim = Invoke-Layers -Part 'events-rules' -RecordInit @{ LocalSids = 'throws'; LocalCim = 'ok' }
    Assert-True ($viaCim.Text.Contains('ACCOUNTS 2 lokale accounts bestaan nu (via CIM; Get-LocalUser: Get-LocalUser kapot); student = een lokaal account met RID 1000 of hoger dat niet meer bestaat')) 'als Get-LocalUser niet laadt, zijn de accounts via CIM de terugval'
    $noUsers = Invoke-Layers -Part 'events-rules' -RecordInit @{ Users = 'throws' }
    Assert-True ($noUsers.Text.Contains('GEBRUIKER EXE and DLL: logboek niet gelezen (logboek bestaat niet)') -and [int] $noUsers.Json.logs -eq 0 -and $noUsers.Json.ok -eq $true) 'een logboek dat niet te lezen is'
    $noRules = Invoke-Layers -Part 'events-rules' -RecordInit @{ Rules = 'throws' }
    Assert-True ($noRules.Text.Contains('REGEL EXE and DLL 8002: RuleName niet gelezen (wevtutil qe kapot)') -and $noRules.Text.Contains('GEBRUIKER EXE and DLL (SYSTEM/student/overig')) 'als de namen niet te lezen zijn, blijven de aantallen'
    $none = Invoke-Layers -Part 'events-rules' -RecordInit @{ UserCounts = @{ 'EXE and DLL' = @{}; 'MSI and Script' = @{}; 'Packaged app-Execution' = @{} } }
    Assert-True ($none.Text.Contains('GEBRUIKER EXE and DLL: geen gebeurtenissen 8000 tot en met 8007 in het venster') -and [int] $none.Json.window -eq 0) 'zonder gebeurtenissen in het venster'
}

Invoke-ImageTest -Name 'Read-AppControlLayers.ps1 deel wdac: grootte en instelling van het logboek Code Integrity, de tijden van 3099 naast de start van WaAppAgent.exe, de status uit Win32_DeviceGuard en de top paden van 3076 en 3077' -Action {
    $run = Invoke-Layers -Part 'wdac'
    $text = $run.Text
    Assert-Equal 'LAGEN begin wdac' $run.Output[0] 'de eerste regel is de markering'
    Assert-True ($text.Contains('OPSTART Windows gestart 2026-12-25 07:58:00Z; WaAppAgent.exe gestart 2026-12-25 08:00:10Z; WindowsAzureGuestAgent.exe gestart 2026-12-25 08:00:12Z')) "de start van Windows en van de agent`n$text"
    Assert-True ($text.Contains('CILOG wevtutil gli: fileSize=1052672; numberOfLogRecords=2380; oldestRecordNumber=1021; creationTime=2026-12-25T08:00:00.000Z; lastWriteTime=2026-12-25T09:59:00.000Z')) 'de informatie over het logboek'
    Assert-True ($text.Contains('CILOG wevtutil gl: maxSize=1048576; retention=false; enabled=true')) 'de instelling van het logboek'
    Assert-True ($text.Contains('DEVICEGUARD UsermodeCodeIntegrityPolicyEnforcementStatus=1 (audit); CodeIntegrityPolicyEnforcementStatus=0 (uit)')) 'Win32_DeviceGuard'
    Assert-True ($text.Contains('GETAL CodeIntegrity/Operational: 2380 gebeurtenissen gelezen; per ID totaal/venster: 3076=40/31 3077=2/2 3089=40/0 3099=14/0')) 'de tellingen per ID'
    Assert-True ($text.Contains('CI3099 de nieuwste 3 gebeurtenissen 3099')) 'het aantal gebeurtenissen 3099'
    Assert-True ($text.Contains('CI3099 2026-12-25 08:00:05Z | RISE-Allow | status 0x0 | opties 0x00000010 | 5 s voor de start van WaAppAgent.exe')) 'een gebeurtenis voor de start van de agent'
    Assert-True ($text.Contains('CI3099 2026-12-25 08:03:00Z | RISE-Deny | status 0x0 | opties 0x00000010 | 170 s na de start van WaAppAgent.exe')) 'een gebeurtenis na de start van de agent'
    Assert-True ($text.Contains('CI3099 onbekend | Rommel | status - | opties - | verschil onbekend')) 'een tijd die niet te lezen is'
    Assert-True ($text.Contains('PADEN 3076: 5 gebeurtenissen in het venster, 2 verschillende; hieronder de top 10') -and $text.Contains('PAD 3076 4x \Windows\System32\cmd.exe') -and $text.Contains('PAD 3076 1x \Users\<user>\AppData\Local\Temp\rise-acc-<token>-t.exe')) 'de bestanden van 3076, zonder het voorvoegsel van de schijf en gemaskeerd'
    Assert-True ($text.Contains('PADEN 3077: 1 gebeurtenissen in het venster, 1 verschillende; hieronder de top 10') -and $text.Contains('PAD 3077 1x \Windows\System32\wscript.exe')) 'de bestanden van 3077'
    Assert-True ($run.Json.ok -eq $true -and [int] $run.Json.logsize -eq 1052672 -and [int] $run.Json.maxsize -eq 1048576 -and [int] $run.Json.records -eq 2380 -and [int] $run.Json.oldest -eq 1021 -and [int] $run.Json.usermode -eq 1 -and [int] $run.Json.events3099 -eq 14 -and [int] $run.Json.read -eq 2380 -and [int] $run.Json.window -eq 33 -and $run.Json.capped -eq $false) "de resultaatregel`n$($run.Last)"
    foreach ($secret in $guid, $mail, 'jan.jansen', $token) { Assert-True (-not $text.Contains($secret)) "niet in de uitvoer: $($secret.Substring(0, [Math]::Min(6, $secret.Length)))" }
    Assert-Equal 0 @($run.Output | Where-Object { ([string] $_) -cnotmatch '^[\x20-\x7e]*$' }).Count 'alleen ASCII'
    Assert-True ($run.Chars -lt 3850) "compact ($($run.Chars) tekens)"

    $broken = Invoke-Layers -Part 'wdac' -RecordInit @{ Wevt = 'throws'; DeviceGuard = 'throws'; Processes = 'throws'; CiEvents = 'throws'; CiFiles = 'throws'; Events = 'throws' }
    foreach ($pattern in 'CILOG wevtutil gli niet te lezen \(wevtutil kapot\)', 'CILOG wevtutil gl niet te lezen \(wevtutil kapot\)', 'DEVICEGUARD Win32_DeviceGuard niet te lezen \(Win32_DeviceGuard kapot\)', 'OPSTART Windows gestart 2026-12-25 07:58:00Z; processen niet gelezen \(processen kapot\)', 'CI3099 gebeurtenissen 3099 niet te lezen \(wevtutil qe kapot\)', 'PADEN 3076 en 3077 niet te lezen \(wevtutil qe kapot\)', 'GETAL CodeIntegrity/Operational: logboek niet gelezen \(logboek bestaat niet\)') {
        Assert-True ($broken.Text -match $pattern) "een bron die faalt geeft een regel: $pattern`n$($broken.Text)"
    }
    Assert-True ($broken.Json.ok -eq $true -and [int] $broken.Json.logsize -eq -1 -and [int] $broken.Json.maxsize -eq -1 -and [int] $broken.Json.usermode -eq -1 -and [int] $broken.Json.events3099 -eq -1) 'wat niet te lezen was, is -1 in de resultaatregel'
    $noAgent = Invoke-Layers -Part 'wdac' -RecordInit @{ Processes = 'none' }
    Assert-True ($noAgent.Text.Contains('WaAppAgent.exe en WindowsAzureGuestAgent.exe draaien niet') -and $noAgent.Text.Contains('CI3099 2026-12-25 08:00:05Z | RISE-Allow | status 0x0 | opties 0x00000010 | verschil onbekend')) 'zonder agentproces is het verschil onbekend'
}

Invoke-ImageTest -Name 'Read-AppControlLayers.ps1 deel defender: DisableRealtimeMonitoring en de ASR-regels (alleen de eerste acht tekens van het ID) en de gebeurtenissen 1121 en 1122' -Action {
    $run = Invoke-Layers -Part 'defender'
    $text = $run.Text
    Assert-Equal 'LAGEN begin defender' $run.Output[0] 'de eerste regel is de markering'
    Assert-True ($text.Contains('MPPREF DisableRealtimeMonitoring=False; AttackSurfaceReductionRules_Ids: 2 regels; hieronder de eerste acht tekens van het ID en de actie') -and $text.Contains('ASR 11111111=Block 22222222=Audit')) "de instellingen`n$text"
    Assert-True ($text.Contains('GETAL Windows Defender/Operational: 9 gebeurtenissen gelezen; per ID totaal/venster: 1121=1/0 1122=3/3')) 'alleen 1121 en 1122 uit de tellingen'
    Assert-True ($text.Contains('PADEN 1121: 1 gebeurtenissen in het venster, 1 verschillende; hieronder de top 10') -and $text.Contains('PAD 1121 1x regel 22222222 C:\Windows\Temp\y.dll')) 'de blokkades van Defender'
    Assert-True ($text.Contains('PADEN 1122: 2 gebeurtenissen in het venster, 1 verschillende; hieronder de top 10') -and $text.Contains('PAD 1122 2x regel 11111111 ' + $usersRoot + '<user>\AppData\Local\Temp\x.exe')) 'de audit van Defender, met de profielmap gemaskeerd'
    Assert-True ($run.Json.ok -eq $true -and $run.Json.realtime -eq 'False' -and [int] $run.Json.asr -eq 2 -and [int] $run.Json.read -eq 9 -and [int] $run.Json.window -eq 3) "de resultaatregel`n$($run.Last)"
    foreach ($secret in $asrId1, $asrId2, 'jan.jansen') { Assert-True (-not $text.Contains($secret)) "het volledige ID of de naam staat er niet in: $($secret.Substring(0, 8))" }
    Assert-Equal 0 @($run.Output | Where-Object { ([string] $_) -cnotmatch '^[\x20-\x7e]*$' }).Count 'alleen ASCII'
    $broken = Invoke-Layers -Part 'defender' -RecordInit @{ Mp = 'throws'; Events = 'throws' }
    Assert-True ($broken.Text.Contains('MPPREF Get-MpPreference niet te lezen (Get-MpPreference kapot)') -and $broken.Text.Contains('GETAL Windows Defender/Operational: logboek niet gelezen (logboek bestaat niet)') -and [int] $broken.Json.asr -eq -1 -and $broken.Json.realtime -eq 'unknown') 'een bron die faalt breekt niets af'
    $noMessages = Invoke-Layers -Part 'defender' -RecordInit @{ Messages = 'throws' }
    Assert-True ($noMessages.Text.Contains('PADEN 1121 en 1122: meldingen niet gelezen (meldingen kapot)')) 'zonder meldingen blijven de aantallen'
    $none = Invoke-Layers -Part 'defender' -RecordInit @{ AsrIds = @(); AsrActions = @(); Messages = 'none' }
    Assert-True ($none.Text.Contains('AttackSurfaceReductionRules_Ids: 0 regels') -and $none.Text.Contains('PADEN 1121: geen gebeurtenissen in het venster') -and $none.Text -notmatch '(?m)^ASR ') 'zonder ASR-regels en zonder meldingen'
}

Invoke-ImageTest -Name 'Read-AppControlLayers.ps1 deel acceptance-log: het logboek van de aanvalstest als een regel in een kopie (de regels gescheiden door ~NL~, regels zonder tijd blijven eigen regels), met de lengte en de SHA-256 voor het ophalen in stukken' -Action {
    $run = Invoke-Layers -Part 'acceptance-log'
    $compact = @(New-CompactLogLines -Table $attemptTable)
    $expected = ($compact -join '~NL~')
    Assert-Equal 'LAGEN begin acceptance-log' $run.Output[0] 'de eerste regel is de markering'
    Assert-True ($run.Text.Contains("LOGBESTAND acceptance.log: $($compact.Count) regels, $($expected.Length) tekens in de kopie")) "de kop`n$($run.Text)"
    Assert-Equal $expected $run.Record.Copy 'de kopie is het logboek op een regel (de regeleinden worden ~NL~: de pipeline kan de regels zonder tijd zo uit elkaar houden)'
    Assert-True ($run.Record.Copy.Contains('~NL~cmd allowed/blocked L=applocker+deny-base r=0 s=ok e=8003,3076 al=D/- fw=- fx=0~NL~')) 'een regel van een poging blijft een eigen regel'
    Assert-Equal 'C:\RISE-test\pipeline-acceptance-log.txt' $run.Record.CopyPath 'de kopie staat op het pad van de pipeline'
    Assert-Equal ('RISE-LAYERS {"ok":true,"part":"acceptance-log","state":"ok","length":' + $expected.Length + ',"sha256":"' + ('ef' * 32) + '","lines":' + $compact.Count + ',"clipped":false,"limited":false}') $run.Last 'de resultaatregel met de lengte en de SHA-256'
    $clipped = Invoke-Layers -Part 'acceptance-log' -LogMax 100
    Assert-True ($clipped.Json.clipped -eq $true -and [int] $clipped.Json.length -eq 100 -and $clipped.Record.Copy.Length -eq 100 -and $clipped.Text.Contains('(afgekapt op 100 tekens: het einde van het logboek is niet opgehaald)')) 'een logboek dat te lang is, wordt afgekapt en dat staat er'
    $odd = Invoke-Layers -Part 'acceptance-log' -RecordInit @{ LogRaw = "2026-12-25T09:55:00Z [INFO] a`tb`r`n`r`ncmd allowed/blocked r=0`r`n2026-12-25T09:55:01Z [INFO] caf" + [char] 0x00E9 + "`r`n" }
    Assert-Equal "2026-12-25T09:55:00Z [INFO] a b~NL~cmd allowed/blocked r=0~NL~2026-12-25T09:55:01Z [INFO] caf?" $odd.Record.Copy 'een tab wordt een spatie, een lege regel valt weg en een teken buiten ASCII wordt een vraagteken'
    $empty = Invoke-Layers -Part 'acceptance-log' -RecordInit @{ LogRaw = '' }
    Assert-Equal ('RISE-LAYERS {"ok":true,"part":"acceptance-log","state":"ok","length":0,"sha256":"' + $emptySha + '","lines":0,"clipped":false,"limited":false}') $empty.Last 'een leeg logboek heeft de vaste SHA-256 van een lege tekst, zonder dat de VM hem hoeft te berekenen'
    Assert-Equal 0 @($empty.Record.Calls | Where-Object { $_ -like 'Sha256*' }).Count 'en de bron Sha256 is er niet voor aangeroepen'
    $missing = Invoke-Layers -Part 'acceptance-log' -RecordInit @{ LogMissing = 'yes' }
    Assert-True ($missing.Text.Contains('LOGBESTAND acceptance.log niet gelezen (acceptance.log bestaat niet)') -and $missing.Json.state -eq 'missing' -and [int] $missing.Json.length -eq 0 -and $missing.Json.sha256 -eq '') 'een logboek dat er niet is'
    $noWrite = Invoke-Layers -Part 'acceptance-log' -RecordInit @{ Write = 'throws' }
    Assert-True ($noWrite.Text.Contains('LOGBESTAND de kopie schrijven mislukte (schijf vol)') -and $noWrite.Json.state -eq 'failed') 'een kopie die niet te schrijven is'
    $noHash = Invoke-Layers -Part 'acceptance-log' -RecordInit @{ Hash = 'throws' }
    Assert-True ($noHash.Text.Contains('LOGBESTAND de controlesom berekenen mislukte (geen hash)') -and $noHash.Json.state -eq 'failed') 'een controlesom die niet te berekenen is'
}

Invoke-ImageTest -Name 'Read-AppControlLayers.ps1: een onbekend deel geeft een regel en een resultaatregel zonder deel' -Action {
    $run = Invoke-Layers -Part 'iets-anders; Remove-Item'
    Assert-True ($run.Text.Contains('LAGEN onbekend deel: iets-anders; Remove-Item') -and $run.Last -eq 'RISE-LAYERS {"ok":true,"part":"unknown","limited":false}') "een onbekend deel`n$($run.Last)"
}

if ($null -ne $windowsPowerShell) {
    # Het kindproces: Windows PowerShell 5.1, de nepbronnen als tekst en de gegevens als letterlijke tekst (zo draait alles ook in Constrained Language Mode).
    function ConvertTo-LiteralList {
        param([object[]] $Items)
        return ('@(' + ((@($Items | ForEach-Object { "'" + ([string] $_).Replace("'", "''") + "'" })) -join ', ') + ')')
    }

    function Invoke-LayersChild {
        param([string] $Work, [string] $Part, [bool] $Clm, [bool] $Real)
        $driver = New-Object System.Collections.Generic.List[string]
        $driver.Add('$ErrorActionPreference = ''Stop''')
        $driver.Add('$RiseLayersPart = ''' + $Part + '''')
        $driver.Add('$RiseLayersSince = ''2026-12-25T09:54:00Z''')
        $driver.Add('$RiseLayersAcceptanceScript = ''' + (Join-Path $Work 'bestaat-niet\acceptance.ps1') + '''')
        $driver.Add('$RiseLayersAcceptanceLog = ''' + (Join-Path $Work 'bestaat-niet\acceptance.log') + '''')
        $driver.Add('$RiseLayersStateFile = ''' + (Join-Path $Work 'bestaat-niet\applocker.sha256') + '''')
        $driver.Add('$RiseLayersModule = ''' + (Join-Path $Work 'bestaat-niet\RiseAppControl.psm1') + '''')
        if (-not $Real) {
            $driver.Add('$Record = @{ Calls = @(); Plan = ''''; Log = ''''; AppId = ''''; AppIdSc = ''''; PolicyXml = ''''; Registry = ''''; StateFile = ''''; Fingerprint = ''''; CiTool = ''''; Events = ''''; Messages = ''''; PlanLines = ' + (ConvertTo-LiteralList -Items (New-PlanLines -Table $attemptTable)) + '; LogLines = ' + (ConvertTo-LiteralList -Items (New-CompactLogLines -Table $attemptTable)) + '; Xml = ''' + $policyXml.Replace("'", "''") + '''; StateHash = ''' + $stateHash + '''; NowHash = ''' + $stateHash + '''; Policies = @(@{ Name = ''RISE-Allow''; System = ''False''; Enforced = ''True''; Authorized = ''True''; Options = @(''enabled:audit mode'') }, @{ Name = ''DefaultPolicy''; System = ''True''; Enforced = ''True''; Authorized = ''True''; Options = @(''a'') }) }')
            $rec = New-LayersRecord
            $driver.Add('$Record.Sc = ''''; $Record.ScService = ' + (ConvertTo-LiteralList -Items $rec.ScService) + '; $Record.ScDriver = ' + (ConvertTo-LiteralList -Items $rec.ScDriver) + '; $Record.ScTrigger = ' + (ConvertTo-LiteralList -Items $rec.ScTrigger))
            $driver.Add('$Record.Exe8003 = @(@{ Id = 8003; Message = ''%SYSTEM32%\CMD.EXE was allowed to run but would have been prevented from running if the AppLocker policy were enforced.''; First = '''' }, @{ Id = 8003; Message = ''%SYSTEM32%\CMD.EXE was allowed to run but would have been prevented from running if the AppLocker policy were enforced.''; First = '''' })')
            $driver.Add('$Record.Exe8004 = @(@{ Id = 8004; Message = ''%OSDRIVE%\USERS\X\A.EXE was prevented from running.''; First = '''' })')
            $driver.Add('$Record.Script8006 = @(@{ Id = 8006; Message = ''%SYSTEM32%\WSCRIPT.EXE was allowed to run but would have been prevented from running if the AppLocker policy were enforced.''; First = '''' })')
            $driver.Add('$Record.Script8007 = @()')
            $driver.Add($layersProviderText)
        }
        if ($Clm) { $driver.Add('$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''') }
        $driver.Add('& ''' + $layersScript + '''')
        $file = Join-Path $Work ('driver-' + $Part + '.ps1')
        [IO.File]::WriteAllText($file, ($driver -join "`n"), (New-Object System.Text.UTF8Encoding($false)))
        $info = New-Object System.Diagnostics.ProcessStartInfo
        $info.FileName = $windowsPowerShell.Source
        $info.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $file + '"'
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        $info.UseShellExecute = $false
        $process = [System.Diagnostics.Process]::Start($info)
        $stdout = $process.StandardOutput.ReadToEnd()
        $stderr = $process.StandardError.ReadToEnd()
        $process.WaitForExit()
        return [pscustomobject]@{ ExitCode = $process.ExitCode; Stdout = $stdout; Stderr = $stderr }
    }

    Invoke-ImageTest -Name 'Constrained Language Mode: elk deel draait met de nepbronnen in een kindproces (Windows PowerShell 5.1) zonder blokkade en geeft dezelfde uitvoer als in FullLanguage' -Action {
        $work = New-TestWorkspace
        try {
            foreach ($part in 'acceptance', 'state', 'events-exe', 'events-script') {
                $full = Invoke-LayersChild -Work $work -Part $part -Clm $false -Real $false
                $clm = Invoke-LayersChild -Work $work -Part $part -Clm $true -Real $false
                Assert-Equal 0 $full.ExitCode "deel $part : het kindproces slaagt in FullLanguage ($($full.Stderr) $($full.Stdout))"
                Assert-Equal 0 $clm.ExitCode "deel $part : het kindproces slaagt in Constrained Language Mode ($($clm.Stderr) $($clm.Stdout))"
                Assert-True ($clm.Stdout -notmatch 'Cannot invoke method|supported only on core types|not allowed in this language mode|Cannot convert|ConstrainedLanguage') "deel $part : geen blokkade van Constrained Language Mode in de uitvoer"
                Assert-True ($clm.Stdout -match "(?m)^LAGEN begin $part" -and $clm.Stdout -match "(?m)^RISE-LAYERS \{""ok"":true,""part"":""$part""") "deel $part : de uitvoer gaat door tot de resultaatregel"
                Assert-Equal $full.Stdout $clm.Stdout "deel $part : dezelfde uitvoer als in FullLanguage"
            }
            $acceptance = Invoke-LayersChild -Work $work -Part 'acceptance' -Clm $true -Real $false
            Assert-True ($acceptance.Stdout -match '(?m)^ATT cmd\|exec\|blocked\r?$') 'in Constrained Language Mode is de poging cmd er met soort en verwachting'
            $state = Invoke-LayersChild -Work $work -Part 'state' -Clm $true -Real $false
            Assert-True ($state.Stdout -match '(?m)^COLL Exe \| Enabled \| 4 regels \(allow 3, deny 1\); diensten Enabled\r?$' -and $state.Stdout -match '(?m)^CITOOL RISE-Allow \| IsEnforced=True') 'in Constrained Language Mode zijn de collecties en CiTool er'
            $events = Invoke-LayersChild -Work $work -Part 'events-exe' -Clm $true -Real $false
            Assert-True ($events.Stdout -match '(?m)^PAD 8003 2x %SYSTEM32%\\CMD\.EXE\r?$' -and $events.Stdout -match '(?m)^PAD 8004 1x %OSDRIVE%\\USERS\\<user>\\A\.EXE\r?$') 'in Constrained Language Mode groeperen en maskeren de paden'
        }
        finally {
            Remove-TestWorkspace -Path $work
        }
    }

    Invoke-ImageTest -Name 'Read-AppControlLayers.ps1 deel acceptance-log met de echte bronnen: de kopie, de lengte en de SHA-256 kloppen met het bestand, in FullLanguage en in Constrained Language Mode' -Action {
        $work = New-TestWorkspace
        try {
            $source = Join-Path $work 'acceptance.log'
            $logLines = @(New-CompactLogLines -Table $attemptTable)
            [IO.File]::WriteAllText($source, (($logLines -join "`r`n") + "`r`n"), (New-Object System.Text.ASCIIEncoding))
            $expectedText = ($logLines -join '~NL~')
            foreach ($clmMode in $false, $true) {
                $mode = $(if ($clmMode) { 'Constrained Language Mode' } else { 'FullLanguage' })
                $copy = Join-Path $work ('copy-' + [int] $clmMode + '.txt')
                $driver = @(
                    '$ErrorActionPreference = ''Stop'''
                    '$RiseLayersPart = ''acceptance-log'''
                    ('$RiseLayersAcceptanceLog = ''' + $source + '''')
                    ('$RiseLayersLogCopy = ''' + $copy + '''')
                    $(if ($clmMode) { '$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''' } else { '' })
                    ('& ''' + $layersScript + '''')) -join "`n"
                $file = Join-Path $work ('driver-log-' + [int] $clmMode + '.ps1')
                [IO.File]::WriteAllText($file, $driver, (New-Object System.Text.UTF8Encoding($false)))
                $info = New-Object System.Diagnostics.ProcessStartInfo
                $info.FileName = $windowsPowerShell.Source
                $info.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $file + '"'
                $info.RedirectStandardOutput = $true
                $info.RedirectStandardError = $true
                $info.UseShellExecute = $false
                $process = [System.Diagnostics.Process]::Start($info)
                $stdout = $process.StandardOutput.ReadToEnd()
                $stderr = $process.StandardError.ReadToEnd()
                $process.WaitForExit()
                Assert-Equal 0 $process.ExitCode "$mode : het kindproces slaagt ($stderr $stdout)"
                $copyText = [IO.File]::ReadAllText($copy)
                Assert-Equal $expectedText $copyText "$mode : de kopie is het logboek op een regel (de regels gescheiden door ~NL~)"
                $sha = (Get-FileHash -LiteralPath $copy -Algorithm SHA256).Hash.ToLowerInvariant()
                Assert-True ($stdout -match ('(?m)^RISE-LAYERS \{"ok":true,"part":"acceptance-log","state":"ok","length":' + $expectedText.Length + ',"sha256":"' + $sha + '","lines":' + $logLines.Count + ',"clipped":false,"limited":false\}')) "$mode : de lengte en de SHA-256 in de resultaatregel kloppen met de kopie ($sha)`n$stdout"
            }
        }
        finally {
            Remove-TestWorkspace -Path $work
        }
    }

    Invoke-ImageTest -Name 'Read-AppControlLayers.ps1 met de echte standaardbronnen (alleen lezen), in FullLanguage en in Constrained Language Mode: elk deel eindigt met een geldige resultaatregel, ook als een bron of een bestand ontbreekt' -Action {
        $work = New-TestWorkspace
        try {
            foreach ($clmMode in $false, $true) {
                $mode = $(if ($clmMode) { 'Constrained Language Mode' } else { 'FullLanguage' })
                foreach ($part in 'acceptance', 'acceptance-log', 'state', 'events-exe', 'events-script', 'events-rules', 'wdac', 'defender') {
                    $run = Invoke-LayersChild -Work $work -Part $part -Clm $clmMode -Real $true
                    Assert-Equal 0 $run.ExitCode "$mode, deel ${part}: het kindproces slaagt ($($run.Stderr) $($run.Stdout))"
                    Assert-True ($run.Stdout -match "(?m)^LAGEN begin $part\r?$") "$mode, deel ${part}: de eerste regel"
                    Assert-True ($run.Stdout -match "(?m)^RISE-LAYERS \{""ok"":true,""part"":""$part""") "$mode, deel ${part}: een geldige resultaatregel`n$($run.Stdout)"
                    Assert-True ($run.Stdout -notmatch 'Cannot invoke method|supported only on core types|not allowed in this language mode') "$mode, deel ${part}: geen blokkade van de taalmode"
                    Assert-True (@($run.Stdout -split "`r?`n" | Where-Object { $_ -cnotmatch '^[\x20-\x7e]*$' }).Count -eq 0) "$mode, deel ${part}: alleen ASCII"
                    Assert-True ($run.Stdout.Length -lt 3700) "$mode, deel ${part}: past in een Run Command ($($run.Stdout.Length) tekens)"
                    if ($part -eq 'acceptance') {
                        Assert-True ($run.Stdout -match '(?m)^PLAN niet gelezen \(acceptance\.ps1 bestaat niet\)' -and $run.Stdout -match '(?m)^LOG acceptance\.log niet gelezen \(acceptance\.log bestaat niet\)') "$mode : zonder acceptance.ps1 en acceptance.log zijn dat regels met de reden"
                    }
                    if ($part -eq 'acceptance-log') {
                        Assert-True ($run.Stdout -match '(?m)^LOGBESTAND acceptance\.log niet gelezen \(acceptance\.log bestaat niet\)' -and $run.Stdout -match '"state":"missing","length":0,"sha256":""') "$mode : zonder acceptance.log is dat een regel met de reden"
                    }
                    if ($part -eq 'events-rules') {
                        Assert-True ($run.Stdout -match '(?m)^ACCOUNTS ') "$mode : de accounts geven een regel"
                    }
                    if ($part -eq 'wdac') {
                        Assert-True ($run.Stdout -match '(?m)^CILOG wevtutil gli' -and $run.Stdout -match '(?m)^DEVICEGUARD ') "$mode : het logboek Code Integrity en Win32_DeviceGuard geven elk een regel"
                    }
                    if ($part -eq 'defender') {
                        Assert-True ($run.Stdout -match '(?m)^MPPREF ') "$mode : Get-MpPreference geeft een regel"
                    }
                    if ($part -eq 'state') {
                        Assert-True ($run.Stdout -match '(?m)^APPID ' -and $run.Stdout -match '(?m)^VINGERAFDRUK state\\applocker\.sha256 niet gelezen \(het bestand bestaat niet\)' -and $run.Stdout -match '(?m)^CITOOL ') "$mode : de dienst, de vingerafdruk en CiTool geven elk een regel"
                    }
                }
            }
        }
        finally {
            Remove-TestWorkspace -Path $work
        }
    }
}
else {
    'SKIP: powershell.exe ontbreekt; de proeven in Windows PowerShell 5.1 en Constrained Language Mode zijn niet gedraaid.' | Out-Host
}

Write-TestSummary
