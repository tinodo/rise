Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Run-CanaryLadder.ps1: de HERSTEL- EN DIAGNOSELADDER van de kanarie (Run Command, SYSTEM), zoals de VM het script draait: Windows PowerShell 5.1, met nepbronnen ($RiseLadderProviders) en een nepklok (Now en Sleep), zodat
# het wachten op een dienst in een fractie van een seconde voorbij is. Er wordt geen dienst gestopt of gestart, geen gpupdate gedraaid en niets aan deze machine veranderd: elke bron die dat zou doen, is nagemaakt. De
# gegevens zijn gemaakt: de GUID's en de SID's zijn synthetisch en wat een profielmap of een e-mailadres lijkt, wordt hier opgebouwd, zodat geen bestand in de repository zoiets bevat. Wat de echte dienst Application Identity
# doet bij sc stop en sc start, wat gpupdate met AppLocker doet en of Windows het stoppen toestaat, is hier NIET gemeten: dat kan alleen op een VM. De pipeline-kant (de uitvoer, de stappen en de sectie) staat in Test-BuildLadder.ps1.

$runcommand = Join-Path (Get-ImageRoot) 'build\runcommand'
$ladderScript = Join-Path $runcommand 'Run-CanaryLadder.ps1'
$windowsPowerShell = Get-Command powershell.exe -ErrorAction SilentlyContinue

$guid = '00000000-0000-0000-0000-000000000801'
$usersRoot = 'C:\' + 'Users\'
$mail = 'jan.jansen' + '@' + 'example.com'
$studentSid = 'S-1-5-21-111-222-333-1005'
$exeLog = 'EXE and DLL'
$msiLog = 'MSI and Script'
$appIdLog = 'AppID'
$gpLog = 'GroupPolicy'

# De bouwstenen van een Registry.pol als tekst: de kop PReg (de eerste twee UTF-16-tekens zijn 0x5250 en 0x6765), de versie en per ingang [sleutel;waarde;type;grootte;gegevens]. De GUID's worden hier opgebouwd (geen GUID-tekst in dit bestand).
function New-PolEntry {
    param([string] $Key, [string] $Value)
    $nul = [string] [char] 0
    return ('[' + $Key + $nul + ';' + $Value + $nul + ';' + [string] [char] 4 + $nul + ';' + [string] [char] 4 + $nul + ';' + [string] [char] 1 + $nul + ']')
}
function New-TestGuid {
    param([string] $Prefix, [int] $Number)
    return ('{' + $Prefix + '-0000-0000-0000-' + ('{0:D12}' -f $Number) + '}')
}
function New-PolBody {
    $srp = 'Software\Policies\Microsoft\Windows\SrpV2'
    $edge = 'Software\Policies\Microsoft\Edge'
    $body = (New-PolEntry ($srp + '\Exe') 'EnforcementMode')
    foreach ($i in 1..3) { $body += (New-PolEntry ($srp + '\Exe\' + (New-TestGuid 'BBBB0001' $i)) 'Value') }
    $body += (New-PolEntry ($srp + '\Script') 'EnforcementMode')
    $body += (New-PolEntry ($srp + '\Script\' + (New-TestGuid 'BBBB0002' 1)) 'Value')
    $body += (New-PolEntry $edge 'HomepageLocation')
    $body += (New-PolEntry $edge 'InPrivateModeAvailability')
    foreach ($i in 1..3) { $body += (New-PolEntry ($edge + '\URLAllowlist') ([string] $i)) }
    $body += (New-PolEntry ($edge + '\URLBlocklist') '1')
    $body += (New-PolEntry 'Software\Policies\Microsoft\Windows\Safer' '**DelVals')
    return $body
}
$polHeaderText = ([string] [char] 0x5250) + ([string] [char] 0x6765) + ([string] [char] 1) + ([string] [char] 0)
function New-IniLines {
    return @('[General]', ('gPCMachineExtensionNames=[' + (New-TestGuid 'AAAA0001' 1) + (New-TestGuid 'AAAA0002' 2) + '][' + (New-TestGuid 'AAAA0003' 3) + (New-TestGuid 'AAAA0004' 4) + ']'), 'Version=65537', 'Options=0', ('gPCUserExtensionNames=[' + (New-TestGuid 'AAAA0005' 5) + ']'))
}

# Een gebeurtenis zoals wevtutil qe /f:xml hem geeft (gemaakt): de kop met ID en tijd en de velden van UserData.
function New-LadderEvent {
    param([string] $Log, [int] $Id, [string] $Time, [string[]] $Fields = @())
    $data = ''
    if ($Fields.Count -gt 0) { $data = '<UserData><AppLockerEvent xmlns="http://schemas.microsoft.com/schemas/event/applocker">' + ($Fields -join '') + '</AppLockerEvent></UserData>' }
    $xml = '<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System><Provider Name="Microsoft-Windows-AppLocker"/><EventID>' + $Id + '</EventID><TimeCreated SystemTime="' + $Time + '"/></System>' + $data + '</Event>'
    return @{ Log = $Log; Id = $Id; Time = $Time; Xml = $xml }
}

function New-LadderEventStore {
    return @(
        (New-LadderEvent -Log $exeLog -Id 8001 -Time '2026-12-25T09:35:08.1000000Z')
        (New-LadderEvent -Log $exeLog -Id 8001 -Time '2026-12-25T10:00:11.1234567Z')
        (New-LadderEvent -Log $exeLog -Id 8001 -Time '2026-12-25T10:08:08.7654321Z')
        (New-LadderEvent -Log $exeLog -Id 8000 -Time '2026-12-25T10:00:12.0000000Z' -Fields @('<ErrorCode>0x80070057</ErrorCode>', ('<Detail>' + $usersRoot + 'jan.jansen\x {' + $guid + '} ' + $mail + ' ' + $studentSid + '</Detail>')))
        (New-LadderEvent -Log $exeLog -Id 8002 -Time '2026-12-25T10:01:00.0000000Z')
        (New-LadderEvent -Log $exeLog -Id 8002 -Time '2026-12-25T10:02:00.0000000Z')
        (New-LadderEvent -Log $exeLog -Id 8004 -Time '2026-12-25T10:03:00.0000000Z')
        (New-LadderEvent -Log $msiLog -Id 8005 -Time '2026-12-25T10:04:00.0000000Z')
        (New-LadderEvent -Log $appIdLog -Id 4002 -Time '2026-12-25T10:00:13.0000000Z' -Fields @('<Reason>policy</Reason>', '<Code>5</Code>'))
        (New-LadderEvent -Log $appIdLog -Id 4003 -Time '2026-12-25T10:00:14.0000000Z')
        (New-LadderEvent -Log $appIdLog -Id 4003 -Time '2026-12-25T10:00:15.0000000Z')
        (New-LadderEvent -Log $gpLog -Id 4001 -Time '2026-12-25T10:00:20.0000000Z')
        (New-LadderEvent -Log $gpLog -Id 4004 -Time '2026-12-25T10:00:22.0000000Z')
        (New-LadderEvent -Log $gpLog -Id 8004 -Time '2026-12-25T10:00:40.0000000Z')
        (New-LadderEvent -Log $gpLog -Id 8004 -Time '2026-12-25T10:08:30.0000000Z'))
}

$policyXml = '<AppLockerPolicy Version="1"><RuleCollection Type="Appx" EnforcementMode="NotConfigured" /><RuleCollection Type="Dll" EnforcementMode="NotConfigured" /><RuleCollection Type="Exe" EnforcementMode="Enabled"><FilePathRule Id="a" Name="Windows" Action="Allow"><Conditions /></FilePathRule><FilePathRule Id="b" Name="Temp" Action="Deny"><Conditions /></FilePathRule><FileHashRule Id="c" Name="Hash" Action="Deny"><Conditions /></FileHashRule></RuleCollection><RuleCollection Type="Msi" EnforcementMode="Enabled" /><RuleCollection Type="Script" EnforcementMode="Enabled"><FilePathRule Id="d" Name="S" Action="Allow"><Conditions /></FilePathRule></RuleCollection></AppLockerPolicy>'

# De nepbronnen als tekst, zodat dezelfde bronnen ook in een kindproces kunnen draaien. $Record is een hashtable van de test. De klok loopt alleen vooruit als het script slaapt of een nepopdracht tijd kost.
$ladderProviderText = @'
$RiseLadderProviders = @{
    Now = { ([datetime] '2026-12-25T10:30:00Z').AddSeconds([double] $Record.Elapsed) }
    Sleep = { param($Seconds) $Record.Sleeps = $Record.Sleeps + [double] $Seconds; $Record.Elapsed = $Record.Elapsed + [double] $Seconds }
    BootTime = { if ($Record.Failing -contains 'BootTime') { throw 'CIM kapot' }; [datetime] '2026-12-25T10:00:00Z' }
    ProcessStart = {
        param($ProcessId)
        if ($Record.Failing -contains 'ProcessStart') { throw 'Get-Process kapot' }
        if ([int] $ProcessId -eq 1234) { return [datetime] '2026-12-25T10:00:03Z' }
        if ([int] $ProcessId -eq 980) { return [datetime] '2026-12-25T10:00:02Z' }
        [datetime] '2026-12-25T10:30:09Z'
    }
    Sc = {
        param($ScArguments)
        $verb = [string] $ScArguments[0]
        $name = [string] $ScArguments[1]
        $Record.Calls = $Record.Calls + ('sc ' + $verb + ' ' + $name)
        if ($Record.Failing -contains 'Sc') { throw 'sc.exe kapot' }
        if (-not $Record.Services.ContainsKey($name)) { return @{ Lines = @('[SC] EnumQueryServicesStatus:OpenService FAILED 1060:', 'The specified service does not exist as an installed service.'); Exit = 1060 } }
        $svc = $Record.Services[$name]
        $numbers = @{ RUNNING = 4; STOPPED = 1; STOP_PENDING = 3; START_PENDING = 2 }
        if ($verb -eq 'queryex' -or $verb -eq 'query') {
            $state = [string] $svc.State
            if (@($svc.Queue).Count -gt 0) { $state = [string] @($svc.Queue)[0]; $svc.Queue = @(@($svc.Queue) | Select-Object -Skip 1) }
            $processId = 0
            if ($state -eq 'RUNNING') { $processId = [int] $svc.Pid }
            return @{ Lines = @(('SERVICE_NAME: ' + $name), '        TYPE               : 20  WIN32_SHARE_PROCESS', ('        STATE              : ' + $numbers[$state] + '  ' + $state), '                                (STOPPABLE, NOT_PAUSABLE, IGNORES_SHUTDOWN)', '        WIN32_EXIT_CODE    : 0  (0x0)', '        SERVICE_EXIT_CODE  : 0  (0x0)', '        CHECKPOINT         : 0x0', '        WAIT_HINT          : 0x0', ('        PID                : ' + $processId), '        FLAGS              :'); Exit = 0 }
        }
        if ($verb -eq 'qc') {
            return @{ Lines = @('[SC] QueryServiceConfig SUCCESS', '', ('SERVICE_NAME: ' + $name), '        TYPE               : 20  WIN32_SHARE_PROCESS', '        START_TYPE         : 3   DEMAND_START', '        ERROR_CONTROL      : 1   NORMAL', '        BINARY_PATH_NAME   : C:\Windows\system32\svchost.exe -k LocalServiceNetworkRestricted -p', '        DISPLAY_NAME       : Application Identity', '        SERVICE_START_NAME : NT AUTHORITY\LocalService'); Exit = 0 }
        }
        if ($verb -eq 'qprotection') { return @{ Lines = @('[SC] QueryServiceConfig2 SUCCESS', '', ('SERVICE ' + $name + ' PROTECTION LEVEL: NONE')); Exit = 0 } }
        if ($verb -eq 'sdshow') { return @{ Lines = @('D:(A;;CCLCSWRPWPDTLOCRRC;;;SY)(A;;CCDCLCSWRPWPDTLOCRSDRCWDWO;;;BA)(A;;CCLCSWLOCRRC;;;IU)(A;;CCLCSWLOCRRC;;;SU)', ''); Exit = 0 } }
        if ($verb -eq 'stop') {
            if ([int] $Record.StopExit -ne 0) { return @{ Lines = @('[SC] ControlService FAILED 5:', '', 'Access is denied.'); Exit = [int] $Record.StopExit } }
            $svc.State = 'STOPPED'
            $svc.Queue = @('STOP_PENDING', 'STOP_PENDING')
            return @{ Lines = @(('SERVICE_NAME: ' + $name), '        STATE              : 3  STOP_PENDING'); Exit = 0 }
        }
        if ($verb -eq 'start') {
            if ($svc.State -eq 'RUNNING') { return @{ Lines = @('[SC] StartService FAILED 1056:', '', 'An instance of the service is already running.'); Exit = 1056 } }
            if ([int] $Record.StartExit -ne 0) { return @{ Lines = @('[SC] StartService FAILED 1053:', '', 'The service did not respond to the start or control request in a timely fashion.'); Exit = [int] $Record.StartExit } }
            $svc.State = 'RUNNING'
            $svc.Pid = [int] $Record.NewPid
            $svc.Queue = @('START_PENDING')
            $Record.Events = @($Record.Events) + @(@{ Log = 'EXE and DLL'; Id = 8001; Time = '2026-12-25T10:30:07.0000000Z'; Xml = '<Event><System><EventID>8001</EventID><TimeCreated SystemTime="2026-12-25T10:30:07.0000000Z"/></System></Event>' })
            return @{ Lines = @(('SERVICE_NAME: ' + $name), '        STATE              : 2  START_PENDING'); Exit = 0 }
        }
        @{ Lines = @('onbekende opdracht'); Exit = 1 }
    }
    Gpupdate = {
        param($GpArguments)
        $Record.Calls = $Record.Calls + ('gpupdate ' + ($GpArguments -join ' '))
        if ($Record.Failing -contains 'Gpupdate') { throw 'gpupdate.exe kapot' }
        $Record.Elapsed = $Record.Elapsed + 12
        @{ Lines = @($Record.GpLines); Exit = [int] $Record.GpExit }
    }
    Events = {
        param($Log, $Ids, $Since, $Max, $Oldest)
        $short = ($Log -split '/')[-1]
        if ($Log -like '*AppID*') { $short = 'AppID' } elseif ($Log -like '*GroupPolicy*') { $short = 'GroupPolicy' }
        $Record.Calls = $Record.Calls + ('events ' + $short + ' ' + (@($Ids) -join ','))
        if ($Record.Failing -contains ('Events:' + $short)) { throw ('logboek ' + $short + ' kapot') }
        $rows = @($Record.Events | Where-Object { $_.Log -eq $short })
        if (@($Ids).Count -gt 0) { $rows = @($rows | Where-Object { @($Ids) -contains $_.Id }) }
        if ($null -ne $Since) { $rows = @($rows | Where-Object { ([datetime] $_.Time) -ge $Since }) }
        $rows = @($rows | Sort-Object -Property { $_.Time })
        @($rows | Select-Object -First $Max | ForEach-Object { $_.Xml })
    }
    RegKey = {
        param($Path)
        if ($Record.Failing -contains 'RegKey') { throw 'register kapot' }
        if (-not $Record.Registry.ContainsKey($Path)) { return @{ Exists = $false; Vals = 0; Sub = 0; Children = @() } }
        $Record.Registry[$Path]
    }
    RegValue = {
        param($Path, $Name)
        $key = $Path + '|' + $Name
        if (-not $Record.RegValues.ContainsKey($key)) { throw 'de waarde bestaat niet' }
        [string] $Record.RegValues[$key]
    }
    FileInfo = {
        param($Path)
        if ($Record.Failing -contains 'FileInfo') { throw 'bestand kapot' }
        $n = [int] $Record.FileCalls
        $Record.FileCalls = $n + 1
        @{ Exists = $true; Length = (1024 + $n); Time = [datetime] $Record.PolTimes[[int] [math]::Min($n, @($Record.PolTimes).Count - 1)] }
    }
    DirList = {
        param($Path, $Max)
        if ($Record.Failing -contains 'DirList') { throw 'map kapot' }
        @{ Exists = $true; Items = @(@{ Name = 'Exe.AppLocker'; Length = 3400; Time = [datetime] '2026-12-25T09:52:20Z' }, @{ Name = 'Script.AppLocker'; Length = 900; Time = [datetime] '2026-12-25T09:52:21Z' }) }
    }
    EffectivePolicy = {
        if ($Record.Failing -contains 'EffectivePolicy') { throw 'AppLocker kapot' }
        [string] $Record.PolicyXml
    }
    PolText = {
        param($Path)
        if ($Record.Failing -contains 'PolText') { throw 'Registry.pol kapot' }
        [string] $Record.PolText
    }
    IniLines = {
        param($Path)
        if ($Record.Failing -contains 'IniLines') { throw 'gpt.ini kapot' }
        @($Record.IniLines)
    }
}
'@

function New-LadderRecord {
    $gp = 'HKLM:\SYSTEM\CurrentControlSet\Control\Srp\Gp'
    $v2 = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\SrpV2'
    return @{
        Calls = @()
        Failing = @()
        Elapsed = 0
        Sleeps = @()
        StopExit = 0
        StartExit = 0
        NewPid = 5678
        Services = @{
            appidsvc = @{ State = 'RUNNING'; Pid = 1234; Queue = @() }
            appid = @{ State = 'RUNNING'; Pid = 0; Queue = @() }
            gpsvc = @{ State = 'RUNNING'; Pid = 980; Queue = @() }
        }
        Events = (New-LadderEventStore)
        Registry = @{
            $gp = @{ Exists = $true; Vals = 0; Sub = 2; Children = @(@{ Name = 'Exe'; Vals = 1; Sub = 3 }, @{ Name = 'Script'; Vals = 1; Sub = 1 }) }
            $v2 = @{ Exists = $true; Vals = 0; Sub = 2; Children = @(@{ Name = 'Exe'; Vals = 1; Sub = 45 }, @{ Name = 'Script'; Vals = 1; Sub = 7 }) }
        }
        RegValues = @{ ($v2 + '\Exe|EnforcementMode') = 1; ($v2 + '\Script|EnforcementMode') = 1 }
        PolicyXml = $policyXml
        PolText = ($polHeaderText + (New-PolBody))
        IniLines = (New-IniLines)
        PolTimes = @('2026-12-25T09:52:19Z', '2026-12-25T10:30:10Z')
        FileCalls = 0
        GpLines = @('Updating policy...', '', 'Computer Policy update has completed successfully.')
        GpExit = 0
    }
}

function New-LadderProvider {
    param([hashtable] $Override = @{})
    $block = [scriptblock]::Create($ladderProviderText + "`n`$RiseLadderProviders")
    $providers = & $block
    foreach ($key in $Override.Keys) { $providers[$key] = $Override[$key] }
    return $providers
}

# Draait Run-CanaryLadder.ps1 met nepbronnen voor een deel. Geeft de uitvoerregels, de kopregel als object en het Record van de bronnen.
function Invoke-Ladder {
    param([string] $Part, [hashtable] $RecordInit = @{}, [hashtable] $Override = @{}, [string] $GpFolder = '', [string[]] $Remove = @())
    $Record = New-LadderRecord
    foreach ($key in $RecordInit.Keys) { $Record[$key] = $RecordInit[$key] }
    $RiseLadderPart = $Part
    if ($GpFolder) { $RiseLadderGpFolder = $GpFolder }
    $RiseLadderProviders = New-LadderProvider -Override $Override
    foreach ($name in $Remove) { $RiseLadderProviders.Remove($name) }
    $output = @(& $ladderScript)
    $last = [string] $output[$output.Count - 1]
    $header = $null
    if ($last -match '^RISE-LADDER (\{.*\})$') { $header = $Matches[1] | ConvertFrom-Json }
    return [pscustomobject]@{ Output = $output; Text = ($output -join "`n"); Last = $last; Header = $header; Record = $Record; Lines = @($output | Select-Object -SkipLast 1) }
}

Invoke-ImageTest -Name 'Run-CanaryLadder.ps1: alleen ASCII, LF, geen regel met @ of -, begint met een toelichting, en het enige dat het wijzigt zijn sc stop en sc start van appidsvc en gpupdate (nooit het beleid)' -Action {
    $name = Split-Path -Leaf $ladderScript
    $bytes = [IO.File]::ReadAllBytes($ladderScript)
    Assert-Equal 0 @($bytes | Where-Object { $_ -gt 127 }).Count "$name bevat alleen ASCII"
    Assert-Equal 0 @($bytes | Where-Object { $_ -eq 13 }).Count "$name heeft LF als regeleinde"
    Assert-Equal 0 @(Get-Content -LiteralPath $ladderScript | Where-Object { $_ -match '^[@-]' }).Count "$name heeft geen regel die met @ of - begint (az --scripts @bestand)"
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($ladderScript, [ref] $tokens, [ref] $errors)
    Assert-Equal 0 $errors.Count "$name parst zonder fouten ($(@($errors | ForEach-Object { $_.Message }) -join '; '))"
    Assert-True ((@(Get-Content -LiteralPath $ladderScript | Select-Object -First 3) -join ' ') -match '^# ') "$name begint met een toelichting"
    $source = (@(Get-Content -LiteralPath $ladderScript | Where-Object { $_ -notmatch '^\s*#' }) -join "`n")
    Assert-True ($source -notmatch 'Set-AppLocker|Set-Service|Set-NetFirewall|Set-ItemProperty|New-ItemProperty|Remove-ItemProperty|Remove-Item|Unregister-|Register-ScheduledTask|Restart-|Stop-Service|Start-Service|Set-ExecutionPolicy|Out-File|Add-Content|Set-Content|reg(\.exe)? (add|delete)|sc\.exe.{0,20}\s(config|delete|create)|CiTool|--(update|remove)-policy|auditpol|wevtutil.{0,40}\ssl\s') "$name verandert niets aan het beleid, de diensten (behalve stop en start van appidsvc), de firewall of de logboeken"
    $commands = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ } | Sort-Object -Unique)
    $forbidden = @('Invoke-Expression', 'iex', 'Start-Process', 'Invoke-WebRequest', 'Invoke-RestMethod', 'Add-Type', 'Add-Content', 'Out-File', 'Set-Content', 'Set-AppLocker', 'Set-Service', 'Stop-Service', 'Start-Service', 'Restart-Service', 'Restart-Computer', 'Set-NetFirewallProfile', 'Set-ItemProperty', 'New-ItemProperty', 'Remove-Item', 'Register-ScheduledTask', 'Unregister-ScheduledTask', 'Set-ExecutionPolicy', 'New-LocalUser', 'Remove-LocalUser')
    Assert-Equal 0 @($commands | Where-Object { $forbidden -contains $_ }).Count "$name gebruikt geen opdracht die iets verandert of compileert: $(@($commands | Where-Object { $forbidden -contains $_ }) -join ', ')"
    $scVerbs = @([regex]::Matches($source, "@\(, @\('([a-z]+)'") | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
    Assert-Equal 'qc,qprotection,queryex,sdshow,start,stop' ($scVerbs -join ',') "$name gebruikt van sc.exe alleen lezen (queryex, qc, qprotection, sdshow) en stop en start"
    Assert-True ($source -match "'stop', 'appidsvc'" -and $source -match "'start', 'appidsvc'") "$name stopt en start alleen appidsvc"
    Assert-Equal 1 ([regex]::Matches($source, "'/target:computer', '/force', '/wait:60'").Count) "$name draait gpupdate een keer, alleen voor de computer"
    Assert-True ($source -match "foreach \(\`$line in \`$script:Lines\) \{ Write-Output") "$name schrijft alle regels pas aan het einde (de lengte is bewaakt)"
    Assert-Equal 0 @($tokens | Where-Object { $_.Kind -eq 'HereStringExpandable' -or $_.Kind -eq 'HereStringLiteral' }).Count "$name heeft geen here-strings"
    Assert-Equal 0 @($tokens | Where-Object { $_.Kind -eq 'Comment' -and $_.Text.StartsWith('<#') }).Count "$name heeft geen blokcommentaar"
}

Invoke-ImageTest -Name 'Run-CanaryLadder.ps1, deel service: de dienst en de driver (sc.exe queryex en qc, alleen lezen), de AppLocker-gebeurtenissen sinds het opstarten per ID met eerste en laatste tijd, alle 8001, de velden van 8000 en 4002, en alles gemaskeerd' -Action {
    $run = Invoke-Ladder -Part 'service'
    $h = $run.Header
    Assert-True ($null -ne $h -and $h.ok -and $h.part -eq 'service' -and $h.boot -eq 1 -and $h.services -eq 2 -and $h.events -eq 3 -and -not $h.limited) "de kopregel`n$($run.Last)"
    Assert-Equal 'LADDER begin service' $run.Lines[0] 'de uitvoer begint met LADDER begin service'
    $text = $run.Text
    Assert-True ($text.Contains('OPSTART tijd=2026-12-25T10:00:00Z')) 'de opstarttijd'
    Assert-True ($text.Contains('SERVICE appidsvc sc=0 toestand=RUNNING win32=0 pid=1234 procstart=2026-12-25T10:00:03Z vlaggen=STOPPABLE,NOT_PAUSABLE,IGNORES_SHUTDOWN')) "de toestand van de dienst met de PID en de starttijd van het proces`n$text"
    Assert-True ($text.Contains('CONFIG appidsvc starttype=DEMAND_START account=NT AUTHORITY\LocalService programma=C:\Windows\system32\svchost.exe -k LocalServiceNetworkRestricted -p')) 'de configuratie van de dienst'
    Assert-True ($text.Contains('BESCHERMING appidsvc [SC] QueryServiceConfig2 SUCCESS SERVICE appidsvc PROTECTION LEVEL: NONE') -and $text.Contains('RECHTEN appidsvc D:(A;;CCLCSWRPWPDTLOCRRC;;;SY)')) 'het beveiligingsniveau en de rechten van de dienst'
    Assert-True ($text.Contains('SERVICE appid sc=0 toestand=RUNNING win32=0 pid=0 procstart=-') -and $text.Contains('CONFIG appid ') -and -not $text.Contains('BESCHERMING appid ')) 'de driver appid: toestand en configuratie'
    Assert-True ($text.Contains('EVENTS EXE and DLL gelezen=') -and $text.Contains('8001=2[2026-12-25T10:00:11Z(+11s) .. 2026-12-25T10:08:08Z(+488s)]') -and $text.Contains('8002=2[2026-12-25T10:01:00Z(+60s) .. 2026-12-25T10:02:00Z(+120s)]') -and $text.Contains('8004=1[') -and $text.Contains('zonder=8003,8005,8006,8007,4001,4002,4003,4004')) "de aantallen per ID met eerste en laatste tijd en de seconden na het opstarten`n$text"
    Assert-True ($text.Contains('POLICY EXE and DLL 8001 aantal=2 tijden=2026-12-25T10:00:11Z(+11s),2026-12-25T10:08:08Z(+488s)') -and -not $text.Contains('09:35:08')) 'alle tijden van 8001 sinds het opstarten (de 8001 van de bouw-VM van voor het opstarten telt niet)'
    Assert-True ($text.Contains('EVENTS MSI and Script gelezen=1 8005=1[')) 'het logboek MSI and Script'
    Assert-True ($text.Contains('EVENTS AppID/Operational gelezen=3 4002=1[2026-12-25T10:00:13Z(+13s) .. 2026-12-25T10:00:13Z(+13s)] 4003=2[2026-12-25T10:00:14Z(+14s) .. 2026-12-25T10:00:15Z(+15s)]')) "het logboek AppID/Operational: alle gebeurtenissen per ID`n$text"
    Assert-True ($text.Contains('VELDEN EXE and DLL 8000 eerste=2026-12-25T10:00:12Z ErrorCode=0x80070057; Detail=') -and $text.Contains('VELDEN AppID/Operational 4002 Reason=policy; Code=5')) "de ruwe velden van de eerste 8000 en van 4002`n$text"
    Assert-True ($text -cnotmatch '[^\x20-\x7e\n]' -and -not $text.Contains($guid) -and -not $text.Contains($mail) -and -not $text.Contains($studentSid) -and -not $text.Contains($usersRoot + 'jan.jansen') -and $text.Contains('S-1-<sid>') -and $text.Contains('<id>') -and $text.Contains('<upn>') -and $text.Contains($usersRoot + '<user>')) "alleen ASCII en gemaskeerd: geen GUID, e-mailadres, SID of profielmap`n$text"
    Assert-True ($text.Length -lt 3700) "de uitvoer blijft onder de grens van Run Command ($($text.Length) tekens)"
    $calls = @($run.Record.Calls)
    Assert-True (@($calls | Where-Object { $_ -match '^sc (stop|start|config|delete|create) ' }).Count -eq 0 -and $calls -contains 'sc queryex appidsvc' -and $calls -contains 'sc qprotection appidsvc' -and $calls -contains 'sc sdshow appidsvc') "het deel service leest alleen`n$($calls -join ' | ')"
    Assert-Equal 'running' ((@($run.Record.Services.appidsvc.State) -join '').ToLower()) 'de dienst is niet aangeraakt'
}

Invoke-ImageTest -Name 'Run-CanaryLadder.ps1, deel service: een bron die faalt breekt het deel niet af (de reden staat erbij) en te veel regels worden begrensd met limited true' -Action {
    $broken = Invoke-Ladder -Part 'service' -RecordInit @{ Failing = @('Sc', 'BootTime', 'Events:AppID') }
    $h = $broken.Header
    Assert-True ($h.ok -and $h.boot -eq 0 -and $h.services -eq 0 -and $h.events -eq 2) "het deel blijft geldig zonder sc.exe, opstarttijd en het logboek AppID`n$($broken.Last)"
    Assert-True ($broken.Text.Contains('SERVICE appidsvc niet gelezen (sc.exe kapot)') -and $broken.Text.Contains('OPSTART niet gelezen') -and $broken.Text.Contains('EVENTS AppID/Operational niet gelezen (logboek AppID kapot)')) "de reden per bron`n$($broken.Text)"
    Assert-True ($broken.Text.Contains('EVENTS EXE and DLL gelezen=') -and -not $broken.Text.Contains('(+')) 'zonder opstarttijd geen seconden na het opstarten, maar de gebeurtenissen blijven'
    $missing = Invoke-Ladder -Part 'service' -RecordInit @{ Services = @{} }
    Assert-True ($missing.Header.ok -and $missing.Header.services -eq 0 -and $missing.Text.Contains('SERVICE appidsvc niet gelezen (sc queryex gaf geen toestand (afsluitcode 1060))')) 'een dienst die niet bestaat: sc.exe geeft 1060 en het deel zegt dat'
    $many = @()
    $v2 = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\SrpV2'
    $children = @(1..70 | ForEach-Object { @{ Name = ('Collectie' + $_); Vals = 1; Sub = 1 } })
    $big = Invoke-Ladder -Part 'policy' -RecordInit @{ Registry = @{ $v2 = @{ Exists = $true; Vals = 0; Sub = 70; Children = $children } }; RegValues = @{} }
    Assert-True ($big.Header.ok -and $big.Header.limited -and $big.Text.Contains('LADDER uitvoer begrensd: nog ')) "te veel regels: begrensd`n$($big.Last)"
    Assert-True ($big.Text.Length -lt 3900) "ook dan onder de grens van Run Command ($($big.Text.Length) tekens)"
}

Invoke-ImageTest -Name 'Run-CanaryLadder.ps1, deel policy: Srp\Gp (alleen namen en aantallen), SrpV2 per collectie (EnforcementMode en aantal regels), het effectieve beleid per collectie, Registry.pol en de map AppLocker (alleen namen, groottes en datums)' -Action {
    $run = Invoke-Ladder -Part 'policy'
    $h = $run.Header
    Assert-True ($h.ok -and $h.part -eq 'policy' -and $h.keys -eq 2 -and $h.files -eq 2 -and $h.effective -eq 5 -and -not $h.limited) "de kopregel`n$($run.Last)"
    $text = $run.Text
    Assert-True ($text.Contains('REGISTER Srp\Gp waarden=0 sleutels=2 onderliggende=Exe(sleutels=3,waarden=1),Script(sleutels=1,waarden=1)')) "de sleutel Srp\Gp: alleen namen en aantallen`n$text"
    Assert-True ($text.Contains('REGISTER SrpV2 waarden=0 collecties=2') -and $text.Contains('REGISTER SrpV2\Exe EnforcementMode=1 regels=45 waarden=1') -and $text.Contains('REGISTER SrpV2\Script EnforcementMode=1 regels=7 waarden=1')) 'SrpV2 per collectie: EnforcementMode en aantal regels'
    Assert-True ($text.Contains('EFFECTIEF Exe EnforcementMode=Enabled regels=3') -and $text.Contains('EFFECTIEF Appx EnforcementMode=NotConfigured regels=0') -and $text.Contains('EFFECTIEF Script EnforcementMode=Enabled regels=1')) 'het effectieve beleid per collectie: type, EnforcementMode en aantal regels'
    Assert-True ($text.Contains('BESTAND Registry.pol grootte=1024 gewijzigd=2026-12-25T09:52:19Z') -and $text.Contains('BESTAND AppLocker-map bestanden=2 Exe.AppLocker(3400,2026-12-25T09:52:20Z) Script.AppLocker(900,2026-12-25T09:52:21Z)')) "de bestanden: namen, groottes en datums`n$text"
    Assert-True (-not $text.Contains('Temp') -and -not $text.Contains('Windows') -and $text.Length -lt 3000) 'geen regels of paden uit het beleid in de uitvoer, alleen aantallen'
    Assert-Equal 0 @(@($run.Record.Calls) | Where-Object { $_ -match '^sc ' }).Count 'het deel policy roept sc.exe niet aan'
    $missing = Invoke-Ladder -Part 'policy' -RecordInit @{ Registry = @{}; Failing = @('EffectivePolicy', 'FileInfo', 'DirList') }
    Assert-True ($missing.Header.ok -and $missing.Text.Contains('REGISTER Srp\Gp bestaat niet') -and $missing.Text.Contains('REGISTER SrpV2 bestaat niet') -and $missing.Text.Contains('EFFECTIEF niet gelezen (AppLocker kapot)') -and $missing.Text.Contains('BESTAND Registry.pol niet gelezen (bestand kapot)') -and $missing.Text.Contains('BESTAND AppLocker-map niet gelezen (map kapot)')) "ontbrekende sleutels en bronnen die falen: de reden staat erbij`n$($missing.Text)"
    $broken = Invoke-Ladder -Part 'policy' -RecordInit @{ Failing = @('RegKey') }
    Assert-True ($broken.Header.ok -and $broken.Text.Contains('REGISTER Srp\Gp niet gelezen (register kapot)')) 'een registerbron die faalt breekt het deel niet af'
}

Invoke-ImageTest -Name 'Run-CanaryLadder.ps1, deel appidsvc: sc stop en sc start met wachten, de afsluitcodes, de PID voor en na en een nieuwe 8001; een geweigerd stoppen en een dienst die niet meer start worden gemeld' -Action {
    $run = Invoke-Ladder -Part 'appidsvc'
    $h = $run.Header
    Assert-True ($h.ok -and $h.part -eq 'appidsvc' -and $h.stopExit -eq 0 -and $h.startExit -eq 0 -and $h.stopped -eq $true -and $h.running -eq $true -and $h.pidBefore -eq 1234 -and $h.pidAfter -eq 5678 -and $h.reloads -eq 1 -and -not $h.limited) "de kopregel`n$($run.Last)"
    $text = $run.Text
    Assert-True ($text.Contains('VOOR toestand=RUNNING pid=1234 procstart=2026-12-25T10:00:03Z') -and $text.Contains('ACTIE sc stop appidsvc afsluitcode=0 tekst=SERVICE_NAME: appidsvc / STATE : 3 STOP_PENDING') -and $text.Contains('WACHT gestopt=true na 2 s laatste toestand=STOPPED')) "stoppen en wachten tot de dienst gestopt is`n$text"
    Assert-True ($text.Contains('ACTIE sc start appidsvc afsluitcode=0') -and $text.Contains('WACHT running=true na 1 s laatste toestand=RUNNING') -and $text.Contains('NA toestand=RUNNING pid=5678 procstart=2026-12-25T10:30:09Z pid-veranderd=ja')) 'starten en wachten tot de dienst draait'
    Assert-True ($text.Contains('EVENTS-NA EXE and DLL sinds=') -and $text.Contains('8001=1[2026-12-25T10:30:07Z .. 2026-12-25T10:30:07Z]')) "een nieuwe 8001 vanaf het begin van de stap: het beleid is opnieuw geladen`n$text"
    $calls = @($run.Record.Calls | Where-Object { $_ -match '^sc (stop|start) ' })
    Assert-Equal 'sc stop appidsvc,sc start appidsvc' ($calls -join ',') 'stop en daarna start, alleen van appidsvc'
    Assert-Equal 3 @($run.Record.Sleeps | Where-Object { $_ -eq 1 }).Count 'het wachten gebeurt per seconde: twee keer bij het stoppen en een keer bij het starten'
    Assert-Equal 1 @($run.Record.Sleeps | Where-Object { $_ -eq 5 }).Count 'en een pauze van 5 seconden na het starten, voor het lezen van de gebeurtenissen'
}

Invoke-ImageTest -Name 'Run-CanaryLadder.ps1, deel appidsvc: stoppen geweigerd (afsluitcode 5) wacht niet op het stoppen en start toch (1056), en een dienst die niet start wordt na 30 seconden gemeld' -Action {
    $denied = Invoke-Ladder -Part 'appidsvc' -RecordInit @{ StopExit = 5 }
    $h = $denied.Header
    Assert-True ($h.ok -and $h.stopExit -eq 5 -and $h.startExit -eq 1056 -and $h.stopped -eq $false -and $h.running -eq $true -and $h.pidBefore -eq 1234 -and $h.pidAfter -eq 1234 -and $h.reloads -eq 0) "geweigerd stoppen: niets gewijzigd`n$($denied.Last)"
    Assert-True ($denied.Text.Contains('ACTIE sc stop appidsvc afsluitcode=5 tekst=[SC] ControlService FAILED 5: / Access is denied.') -and $denied.Text.Contains('WACHT niet op het stoppen') -and $denied.Text.Contains('ACTIE sc start appidsvc afsluitcode=1056') -and $denied.Text.Contains('pid-veranderd=nee') -and $denied.Text.Contains('EVENTS-NA EXE and DLL sinds=') -and $denied.Text.Contains('geen gebeurtenissen')) "de uitvoer zegt wat er gebeurde`n$($denied.Text)"
    $stuck = Invoke-Ladder -Part 'appidsvc' -RecordInit @{ StartExit = 1053 }
    $s = $stuck.Header
    Assert-True ($s.ok -and $s.stopExit -eq 0 -and $s.startExit -eq 1053 -and $s.stopped -eq $true -and $s.running -eq $false -and $s.pidAfter -eq 0) "een dienst die niet meer start`n$($stuck.Last)"
    Assert-True ($stuck.Text.Contains('WACHT running=false na 30 s laatste toestand=STOPPED') -and (($stuck.Record.Sleeps | Measure-Object -Sum).Sum -eq 37)) 'na 30 seconden opgegeven; de pauze na de start (5 s) en het wachten bij het stoppen (2 s) tellen mee'
    $broken = Invoke-Ladder -Part 'appidsvc' -RecordInit @{ Failing = @('Sc') }
    Assert-True ($broken.Header.ok -and $broken.Header.stopExit -eq -1 -and $broken.Header.startExit -eq -1 -and $broken.Text.Contains('ACTIE sc stop appidsvc niet gestart (sc.exe kapot)')) 'sc.exe dat niet te starten is: de reden staat erbij en de afsluitcodes zijn -1'
}

Invoke-ImageTest -Name 'Run-CanaryLadder.ps1, deel grouppolicy: gpsvc, de gebeurtenissen van het groepsbeleid, de INHOUD van Registry.pol (alleen sleutels, namen en aantallen onder SrpV2 en Edge) en gpt.ini (versie en de extensielijst als de eerste 8 tekens van elke GUID), nooit de gegevens' -Action {
    $run = Invoke-Ladder -Part 'grouppolicy'
    $h = $run.Header
    Assert-True ($h.ok -and $h.part -eq 'grouppolicy' -and $h.entries -eq 13 -and $h.srpv2 -eq 6 -and $h.edge -eq 6 -and $h.gptVersion -eq 65537 -and $h.extensions -eq 4 -and -not $h.limited) "de kopregel`n$($run.Last)"
    $text = $run.Text
    Assert-True ($text.Contains('SERVICE gpsvc sc=0 toestand=RUNNING win32=0 pid=980 procstart=2026-12-25T10:00:02Z') -and $text.Contains('CONFIG gpsvc starttype=DEMAND_START')) "de dienst gpsvc`n$text"
    Assert-True ($text.Contains('EVENTS GroupPolicy/Operational gelezen=4 4001=1[2026-12-25T10:00:20Z(+20s) .. 2026-12-25T10:00:20Z(+20s)] 4004=1[2026-12-25T10:00:22Z(+22s) .. 2026-12-25T10:00:22Z(+22s)] 8004=2[2026-12-25T10:00:40Z(+40s) .. 2026-12-25T10:08:30Z(+510s)]') -and -not $text.Contains('VELDEN GroupPolicy')) "de gebeurtenissen van het groepsbeleid per ID met de seconden na het opstarten, zonder ruwe velden`n$text"
    Assert-True ($text.Contains('POL Registry.pol kop=PReg versie=1 ingangen=13 sleutels=10 aanwijzingen=1')) "de kop, het aantal ingangen, de verschillende sleutels en de aanwijzingen met **`n$text"
    Assert-True ($text.Contains('POL SrpV2 waarden=6 sleutels=6 namen-direct=-') -and $text.Contains('POL SrpV2\Exe waarden=4 sleutels=4 namen=EnforcementMode(1),Value(3)') -and $text.Contains('POL SrpV2\Script waarden=2 sleutels=2 namen=EnforcementMode(1),Value(1)')) 'SrpV2 per collectie: het aantal waarden, de sleutels en de namen'
    Assert-True ($text.Contains('POL Edge waarden=6 sleutels=3 namen-direct=HomepageLocation(1),InPrivateModeAvailability(1)') -and $text.Contains('POL Edge onderliggende sleutels (waarden) URLAllowlist(3),URLBlocklist(1)')) 'Edge: de namen en de onderliggende sleutels met hun aantal waarden'
    Assert-True ($text.Contains('GPT gpt.ini versie=65537 computer=1 gebruiker=1 overige-velden=Options') -and $text.Contains('GPT computer-extensies groepen=2 guids=4 (eerste 8 tekens van elke GUID) [AAAA0001+AAAA0002][AAAA0003+AAAA0004]') -and $text.Contains('GPT gebruiker-extensies groepen=1 guids=1 [AAAA0005]')) "gpt.ini: de versie (computer en gebruiker), de extensielijst en de namen van de overige velden`n$text"
    Assert-True ($text.Contains('BESTAND Registry.pol grootte=') -and $text.Contains('BESTAND gpt.ini grootte=') -and $text.Contains('BESTAND GroupPolicy-map bestanden=2') -and $text.Contains('BESTAND GroupPolicy-Machine-map bestanden=2')) 'de bestanden en de mappen'
    Assert-True (-not $text.Contains('AAAA0001-') -and -not $text.Contains('BBBB0001') -and -not $text.Contains('BBBB0002') -and $text -cnotmatch '[^\x20-\x7e\n]') 'geen volledige GUID, geen naam van een regel en geen gegevens in de uitvoer: alleen ASCII'
    Assert-True ($text.Length -lt 3700) "de uitvoer blijft onder de grens van Run Command ($($text.Length) tekens)"
    Assert-Equal 'sc queryex gpsvc,sc qc gpsvc' ((@($run.Record.Calls | Where-Object { $_ -match '^sc ' })) -join ',') 'het deel grouppolicy leest alleen de dienst gpsvc (queryex en qc)'

    $broken = Invoke-Ladder -Part 'grouppolicy' -RecordInit @{ Failing = @('PolText', 'IniLines', 'Events:GroupPolicy', 'Sc', 'FileInfo', 'DirList', 'BootTime') }
    Assert-True ($broken.Header.ok -and $broken.Header.entries -eq 0 -and $broken.Header.gptVersion -eq -1 -and $broken.Text.Contains('POL Registry.pol niet gelezen (Registry.pol kapot)') -and $broken.Text.Contains('GPT gpt.ini niet gelezen (gpt.ini kapot)') -and $broken.Text.Contains('EVENTS GroupPolicy/Operational niet gelezen (logboek GroupPolicy kapot)') -and $broken.Text.Contains('SERVICE gpsvc niet gelezen (sc.exe kapot)') -and $broken.Text.Contains('BESTAND GroupPolicy-map niet gelezen (map kapot)')) "bronnen die falen: de reden staat erbij en het deel blijft geldig`n$($broken.Text)"
    $corrupt = Invoke-Ladder -Part 'grouppolicy' -RecordInit @{ PolText = 'dit is geen Registry.pol'; IniLines = @('[General]') }
    Assert-True ($corrupt.Header.ok -and $corrupt.Text.Contains('POL Registry.pol kop=onbekend versie=-1 ingangen=0 sleutels=0 aanwijzingen=0') -and $corrupt.Text.Contains('GPT gpt.ini zonder Version overige-velden=geen') -and $corrupt.Text.Contains('GPT computer-extensies groepen=0 guids=0')) "een bestand zonder de kop PReg en een gpt.ini zonder velden`n$($corrupt.Text)"
    $empty = Invoke-Ladder -Part 'grouppolicy' -RecordInit @{ PolText = '' }
    Assert-True ($empty.Header.ok -and $empty.Text.Contains('POL Registry.pol kop=onbekend versie=-1 ingangen=0')) 'een leeg bestand'
}

Invoke-ImageTest -Name 'Run-CanaryLadder.ps1, deel grouppolicy met de standaardbronnen op een ECHT bestand Registry.pol (bytes: PReg, versie en UTF-16) en gpt.ini in een tijdelijke map: Get-Content leest ze zoals de ladder ze op de VM leest' -Action {
    $folder = New-TestWorkspace
    try {
        $machine = Join-Path $folder 'Machine'
        New-Item -ItemType Directory -Force -Path $machine | Out-Null
        $bytes = [byte[]] @(0x50, 0x52, 0x65, 0x67, 1, 0, 0, 0) + [System.Text.Encoding]::Unicode.GetBytes((New-PolBody))
        [IO.File]::WriteAllBytes((Join-Path $machine 'Registry.pol'), $bytes)
        [IO.File]::WriteAllText((Join-Path $folder 'gpt.ini'), ((New-IniLines) -join "`r`n"))
        $run = Invoke-Ladder -Part 'grouppolicy' -GpFolder $folder -Remove @('PolText', 'IniLines', 'FileInfo', 'DirList')
        $h = $run.Header
        $text = $run.Text
        Assert-True ($h.ok -and $h.entries -eq 13 -and $h.srpv2 -eq 6 -and $h.edge -eq 6 -and $h.gptVersion -eq 65537 -and $h.extensions -eq 4) "de kopregel met de echte bestanden`n$($run.Last)`n$text"
        Assert-True ($text.Contains('POL Registry.pol kop=PReg versie=1 ingangen=13 sleutels=10 aanwijzingen=1') -and $text.Contains('POL SrpV2\Exe waarden=4 sleutels=4 namen=EnforcementMode(1),Value(3)') -and $text.Contains('POL Edge onderliggende sleutels (waarden) URLAllowlist(3),URLBlocklist(1)')) "de inhoud van het echte bestand`n$text"
        Assert-True ($text.Contains('GPT gpt.ini versie=65537 computer=1 gebruiker=1 overige-velden=Options') -and $text.Contains('[AAAA0001+AAAA0002][AAAA0003+AAAA0004]')) 'de echte gpt.ini (met regeleinden CRLF)'
        Assert-True ($text.Contains("BESTAND Registry.pol grootte=$($bytes.Length) gewijzigd=") -and $text -match 'BESTAND GroupPolicy-map bestanden=2 ' -and $text -match 'BESTAND GroupPolicy-Machine-map bestanden=1 Registry\.pol\(') 'de echte bestanden en mappen: grootte, datum en namen'
        $none = Invoke-Ladder -Part 'grouppolicy' -GpFolder (Join-Path $folder 'bestaat-niet') -Remove @('PolText', 'IniLines', 'FileInfo', 'DirList')
        Assert-True ($none.Header.ok -and $none.Text.Contains('POL Registry.pol niet gelezen (Registry.pol bestaat niet)') -and $none.Text.Contains('GPT gpt.ini niet gelezen (gpt.ini bestaat niet)') -and $none.Text.Contains('BESTAND GroupPolicy-map bestaat niet')) 'een map die er niet is: de reden staat erbij'
    }
    finally {
        Remove-TestWorkspace -Path $folder
    }
}

Invoke-ImageTest -Name 'Run-CanaryLadder.ps1, deel gpupdate: gpupdate /target:computer /force /wait:60 met de afsluitcode, de duur, de datums van Registry.pol voor en na en een nieuwe 8001' -Action {
    $run = Invoke-Ladder -Part 'gpupdate'
    $h = $run.Header
    Assert-True ($h.ok -and $h.part -eq 'gpupdate' -and $h.exit -eq 0 -and $h.seconds -eq 12 -and $h.reloads -eq 0 -and -not $h.limited) "de kopregel`n$($run.Last)"
    $text = $run.Text
    Assert-True ($text.Contains('ACTIE gpupdate /target:computer /force /wait:60 afsluitcode=0 tekst=Updating policy... / Computer Policy update has completed successfully. seconden=12')) "de afsluitcode, de eerste regels en de duur`n$text"
    Assert-True ($text.Contains('BESTAND Registry.pol voor grootte=1024 gewijzigd=2026-12-25T09:52:19Z') -and $text.Contains('BESTAND Registry.pol na grootte=1025 gewijzigd=2026-12-25T10:30:10Z')) 'de datum van Registry.pol voor en na'
    Assert-Equal 'gpupdate /target:computer /force /wait:60' (@($run.Record.Calls | Where-Object { $_ -like 'gpupdate *' }) -join ',') 'gpupdate draait een keer en alleen voor de computer'
    Assert-Equal 0 @(@($run.Record.Calls) | Where-Object { $_ -match '^sc ' }).Count 'het deel gpupdate raakt de dienst niet aan'
    $failed = Invoke-Ladder -Part 'gpupdate' -RecordInit @{ GpExit = 1; GpLines = @('Er is een fout opgetreden: toegang geweigerd') }
    Assert-True ($failed.Header.ok -and $failed.Header.exit -eq 1 -and $failed.Text.Contains('afsluitcode=1 tekst=Er is een fout opgetreden: toegang geweigerd')) 'een afsluitcode die niet 0 is, staat erbij'
    $broken = Invoke-Ladder -Part 'gpupdate' -RecordInit @{ Failing = @('Gpupdate') }
    Assert-True ($broken.Header.ok -and $broken.Header.exit -eq -1 -and $broken.Text.Contains('niet gestart (gpupdate.exe kapot)')) 'gpupdate.exe dat niet te starten is'
    $unknown = Invoke-Ladder -Part 'iets'
    Assert-True ($unknown.Header.ok -and $unknown.Header.part -eq 'unknown' -and $unknown.Text.Contains('LADDER onbekend deel: iets')) 'een onbekend deel doet niets en meldt dat'
}

if ($null -ne $windowsPowerShell) {
    function Invoke-LadderChild {
        param([string] $Folder, [string] $Part, [bool] $Clm)
        $driver = @(
            '$ErrorActionPreference = ''Stop'''
            ('$RiseLadderPart = ''' + $Part + '''')
            $(if ($Clm) { '$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''' } else { '' })
            ('& ''' + $ladderScript + '''')) -join "`n"
        $file = Join-Path $Folder ('driver-' + $Part + '-' + [int] $Clm + '.ps1')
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
        return [pscustomobject]@{ ExitCode = $process.ExitCode; Stdout = $stdout; Stderr = $stderr }
    }

    Invoke-ImageTest -Name 'Run-CanaryLadder.ps1 met de echte standaardbronnen, alleen de delen die lezen (service en policy), in Constrained Language Mode: geen blokkade van de taalmodus, een geldige kopregel en onder de grens van Run Command' -Action {
        $folder = New-TestWorkspace
        try {
            foreach ($part in 'service', 'policy', 'grouppolicy') {
                foreach ($clm in $true, $false) {
                    $child = Invoke-LadderChild -Folder $folder -Part $part -Clm $clm
                    $mode = $(if ($clm) { 'Constrained Language Mode' } else { 'FullLanguage' })
                    Assert-Equal 0 $child.ExitCode "het kindproces voor het deel $part slaagt in $mode ($($child.Stderr))"
                    Assert-True ($child.Stdout -match "(?m)^RISE-LADDER \{`"ok`":true,`"part`":`"$part`"") "een geldige kopregel voor het deel $part in $mode"
                    Assert-True ($child.Stdout -notmatch 'Cannot invoke method|supported only on core types|not allowed in this language mode|Cannot convert|is not recognized') "geen blokkade van de taalmodus voor het deel $part in $mode"
                    Assert-True ($child.Stdout.Length -lt 4000 -and $child.Stdout -cnotmatch '[^\x20-\x7e\r\n]') "het deel $part blijft onder 4000 tekens en is ASCII ($($child.Stdout.Length) tekens)"
                }
            }
        }
        finally {
            Remove-TestWorkspace -Path $folder
        }
    }
}
else {
    'SKIP: powershell.exe ontbreekt; de proeven in Windows PowerShell 5.1 en Constrained Language Mode zijn niet gedraaid.' | Out-Host
}

Write-TestSummary
