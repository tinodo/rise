Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Read-BootTimeline.ps1: WANNEER het opstarten, de eerste start, AppIDSvc en AppLocker iets deden (Run Command, SYSTEM), zoals de VM het script draait: Windows PowerShell 5.1, met nepbronnen
# ($RiseTimelineProviders), een venster uit het voorvoegsel van de pipeline ($RiseTimelineSince) en, voor first-boot.json, een echt bestand. Er verandert niets aan deze machine: het script leest alleen. De gegevens
# zijn gemaakt: de GUID's en de SID's zijn synthetisch en wat een profielmap of een e-mailadres lijkt, wordt hier opgebouwd, zodat geen bestand in de repository zoiets bevat. De pipeline-kant (de tabel met de
# tijden) staat in Test-BuildRounds.ps1.

$runcommand = Join-Path (Get-ImageRoot) 'build\runcommand'
$timelineScript = Join-Path $runcommand 'Read-BootTimeline.ps1'
$windowsPowerShell = Get-Command powershell.exe -ErrorAction SilentlyContinue

$guid = '00000000-0000-0000-0000-000000000701'
$usersRoot = 'C:\' + 'Users\'
$mail = 'jan.jansen' + '@' + 'example.com'
# Synthetische SID's: de machine, een bestaand account (RID 500 en 1000) en de tijdelijke gebruiker van de aanvalstest (RID 1005, bestaat niet meer).
$machineSid = 'S-1-5-21-111-222-333'
$adminSid = $machineSid + '-500'
$studentSid = $machineSid + '-1005'
$sinceText = '2026-12-25T01:59:00Z'

# Een gebeurtenis zoals wevtutil qe /f:xml hem geeft (gemaakt, de veldnamen van UserData zijn NIET gemeten): Security UserID in de kop en TargetUser en de overige velden in UserData.
function New-EventXml {
    param([int] $Id, [string] $UserId = 'S-1-5-18', [string] $TargetUser = '', [string[]] $Fields = @())
    $data = ''
    if ($TargetUser -or $Fields.Count -gt 0) {
        $inner = ''
        if ($TargetUser) { $inner = '<TargetUser>' + $TargetUser + '</TargetUser>' }
        foreach ($field in $Fields) { $inner = $inner + $field }
        $data = '<UserData><RuleAndFileData xmlns="http://schemas.microsoft.com/schemas/event/applocker">' + $inner + '</RuleAndFileData></UserData>'
    }
    return ('<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System><Provider Name="Microsoft-Windows-AppLocker"/><EventID>' + $Id + '</EventID><TimeCreated SystemTime="TIJD"/><Security UserID="' + $UserId + '"/></System>' + $data + '</Event>')
}

# Een rij voor de nepbron: de tijd (zoals een gebeurtenis hem geeft, met een deel van een seconde) en het XML met die tijd erin.
function New-EventRow {
    param([string] $Time, [string] $Xml)
    return @{ Time = $Time; Xml = $Xml.Replace('SystemTime="TIJD"', 'SystemTime="' + $Time + '"') }
}

function New-EventStore {
    $store = @{}
    $store['EXE and DLL|8001'] = @(
        (New-EventRow '2026-12-25T01:52:25.1234567Z' (New-EventXml -Id 8001))
        (New-EventRow '2026-12-25T02:00:45.7654321Z' (New-EventXml -Id 8001)))
    $store['EXE and DLL|8002'] = @(
        (New-EventRow '2026-12-25T01:30:00.0000000Z' (New-EventXml -Id 8002 -TargetUser 'S-1-5-18'))
        (New-EventRow '2026-12-25T02:01:10.0000000Z' (New-EventXml -Id 8002 -TargetUser 'S-1-5-18'))
        (New-EventRow '2026-12-25T02:02:00.0000000Z' (New-EventXml -Id 8002 -TargetUser $studentSid -Fields @('<PolicyName>EXE</PolicyName>', '<RuleName>(Default Rule) Windows folder</RuleName>', '<FilePath>%SYSTEM32%\CMD.EXE</FilePath>')))
        (New-EventRow '2026-12-25T02:07:50.0000000Z' (New-EventXml -Id 8002 -TargetUser $studentSid -Fields @('<PolicyName>EXE</PolicyName>', '<RuleName>(Default Rule) Windows folder</RuleName>', ('<FilePath>%SYSTEM32%\CMD.EXE ' + $mail + ' {' + $guid + '} ' + $usersRoot + 'jan.jansen\x</FilePath>')))))
    $store['EXE and DLL|8004'] = @(
        (New-EventRow '2026-12-25T02:03:05.0000000Z' (New-EventXml -Id 8004 -UserId 'S-1-5-18' -TargetUser $studentSid -Fields @('<PolicyName>EXE</PolicyName>')))
        (New-EventRow '2026-12-25T02:07:55.0000000Z' (New-EventXml -Id 8004 -UserId 'S-1-5-18' -TargetUser $studentSid -Fields @('<PolicyName>EXE</PolicyName>', '<FilePath>%OSDRIVE%\USERS\X\A.EXE</FilePath>'))))
    $store['Operational|3099'] = @(
        (New-EventRow '2026-12-25T01:49:50.1000000Z' '<Event><System><EventID>3099</EventID><TimeCreated SystemTime="TIJD"/></System></Event>')
        (New-EventRow '2026-12-25T02:00:30.2000000Z' '<Event><System><EventID>3099</EventID><TimeCreated SystemTime="TIJD"/></System></Event>')
        (New-EventRow '2026-12-25T02:00:31.3000000Z' '<Event><System><EventID>3099</EventID><TimeCreated SystemTime="TIJD"/></System></Event>'))
    return $store
}

# De nepbronnen als tekst, zodat dezelfde bronnen ook in een kindproces in Constrained Language Mode draaien. $Record is een hashtable van de test.
$timelineProviderText = @'
$RiseTimelineProviders = @{
    Now = { [datetime] '2026-12-25T02:08:00Z' }
    BootTime = { if ($Record.Failing -contains 'BootTime') { throw 'CIM kapot' }; if ($Record.Failing -contains 'BootTimeText') { return 'geen tijd' }; [datetime] '2026-12-25T02:00:00Z' }
    FirstBootFile = { param($Path) if ($Record.Failing -contains 'FirstBootFile') { throw 'first-boot.json bestaat niet' }; $Record.FirstBoot }
    AppId = { if ($Record.Failing -contains 'AppId') { throw 'Get-Service kapot' }; $Record.AppId }
    ScText = {
        param($ScArguments)
        $Record.Calls = $Record.Calls + ('ScText ' + ($ScArguments -join ' '))
        if ($Record.Failing -contains 'ScText') { throw 'sc.exe kapot' }
        @($Record.ScDriver)
    }
    ServiceStateEvents = {
        param($DisplayName, $Max)
        $Record.Calls = $Record.Calls + ('ServiceStateEvents ' + $DisplayName + ' ' + $Max)
        if ($Record.Failing -contains 'ServiceStateEvents') { throw 'wevtutil kapot' }
        @($Record.ServiceEvents)
    }
    ServiceProcess = {
        param($Name)
        if ($Record.Failing -contains 'ServiceProcess') { throw 'de dienst draait niet (geen PID)' }
        @{ Start = [datetime] $Record.ProcessStart }
    }
    Events = {
        param($Log, $Ids, $Since, $Max, $Oldest)
        $short = ($Log -split '/')[-1]
        $Record.Calls = $Record.Calls + ($short + ' ' + ($Ids -join ',') + ' max ' + $Max + $(if ($Oldest) { ' oudste' } else { ' nieuwste' }) + $(if ($null -eq $Since) { ' zonder venster' } else { ' venster' }))
        if ($Record.Failing -contains ('Events:' + $short)) { throw ('logboek ' + $short + ' kapot') }
        $rows = @()
        foreach ($id in $Ids) {
            $key = $short + '|' + $id
            if ($Record.Events.ContainsKey($key)) { $rows = $rows + @($Record.Events[$key]) }
        }
        if ($null -ne $Since) { $rows = @($rows | Where-Object { ([datetime] $_.Time) -ge $Since }) }
        if ($Oldest) { $rows = @($rows | Sort-Object -Property { $_.Time }) } else { $rows = @($rows | Sort-Object -Property { $_.Time } -Descending) }
        @($rows | Select-Object -First $Max | ForEach-Object { $_.Xml })
    }
    LocalSids = { if ($Record.Failing -contains 'LocalSids') { throw 'Get-LocalUser kapot' }; @($Record.Sids) }
    LocalSidsCim = { if ($Record.Failing -contains 'LocalSidsCim') { throw 'CIM kapot' }; @($Record.Sids) }
}
'@

function New-TimelineRecord {
    return @{
        Calls = @()
        Failing = @()
        FirstBoot = @{ Result = 'success'; Attempts = '1'; Started = '2026-12-25T01:50:00Z'; Finished = '2026-12-25T01:52:30Z'; BootTime = '2026-12-25T01:49:00Z'; PendingReboot = 'True'; Apply = '2026-12-25T01:52:20Z'; Previous = '2026-12-25T01:51:00Z' }
        AppId = @{ Status = 'Running'; StartType = 'Automatic'; DisplayName = 'Application Identity' }
        ScDriver = @('SERVICE_NAME: appid', '        TYPE               : 1  KERNEL_DRIVER', '        STATE              : 4  RUNNING', '        WIN32_EXIT_CODE    : 0  (0x0)')
        ServiceEvents = @(@{ Time = '2026-12-25T02:00:40.5000000Z'; State = 'running' }, @{ Time = '2026-12-25T01:52:00.0000000Z'; State = 'stopped' })
        ProcessStart = '2026-12-25T02:00:38Z'
        Sids = @($adminSid, ($machineSid + '-1000'))
        Events = (New-EventStore)
    }
}

function New-TimelineProvider {
    param([hashtable] $Override = @{})
    $block = [scriptblock]::Create($timelineProviderText + "`n`$RiseTimelineProviders")
    $providers = & $block
    foreach ($key in $Override.Keys) { $providers[$key] = $Override[$key] }
    return $providers
}

# Draait Read-BootTimeline.ps1 met nepbronnen. Geeft de uitvoerregels, de tekst, de JSON van de resultaatregel en het Record van de bronnen.
function Invoke-Timeline {
    param([string] $Part = 'timeline', [hashtable] $RecordInit = @{}, [string] $Since = $sinceText, [hashtable] $Override = @{}, [string] $FirstBoot = 'C:\RISE-test\bestaat-niet\first-boot.json')
    $Record = New-TimelineRecord
    foreach ($key in $RecordInit.Keys) { $Record[$key] = $RecordInit[$key] }
    $RiseTimelinePart = $Part
    $RiseTimelineSince = $Since
    $RiseTimelineFirstBoot = $FirstBoot
    $RiseTimelineProviders = New-TimelineProvider -Override $Override
    $output = @(& $timelineScript)
    $last = [string] $output[$output.Count - 1]
    $json = $null
    if ($last -match '^RISE-LAYERS (\{.*\})$') { $json = $Matches[1] | ConvertFrom-Json }
    $chars = 0
    foreach ($line in $output) { $chars += ([string] $line).Length + 1 }
    return [pscustomobject]@{ Output = $output; Text = ($output -join "`n"); Last = $last; Json = $json; Record = $Record; Chars = $chars }
}

Invoke-ImageTest -Name 'Read-BootTimeline.ps1: alleen ASCII, LF, geen regel met @ of -, geen constructie die Constrained Language Mode blokkeert en niets dat de VM verandert' -Action {
    $name = Split-Path -Leaf $timelineScript
    $bytes = [IO.File]::ReadAllBytes($timelineScript)
    Assert-Equal 0 @($bytes | Where-Object { $_ -gt 127 }).Count "$name bevat alleen ASCII"
    Assert-Equal 0 @($bytes | Where-Object { $_ -eq 13 }).Count "$name heeft LF als regeleinde"
    Assert-Equal 0 @(Get-Content -LiteralPath $timelineScript | Where-Object { $_ -match '^[@-]' }).Count "$name heeft geen regel die met @ of - begint (az --scripts @bestand)"
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($timelineScript, [ref] $tokens, [ref] $errors)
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
    $source = (@(Get-Content -LiteralPath $timelineScript | Where-Object { $_ -notmatch '^\s*#' }) -join "`n")
    Assert-True ($source -notmatch 'New-Object|Add-Type|\.PSObject|Generic\.List|\[math\]|\[pscustomobject\]|\[array\]|Reverse\(|ToXml\(') "$name gebruikt geen New-Object, Add-Type, PSObject, generieke lijsten, [math], [pscustomobject], [array] of ToXml()"
    Assert-True ((@(Get-Content -LiteralPath $timelineScript | Select-Object -First 3) -join ' ') -match '^# ') "$name begint met een toelichting"
    Assert-True ($source -notmatch 'Set-AppLocker|Set-Service|Set-NetFirewall|Set-ItemProperty|Remove-|Unregister-|Register-|Stop-|Restart-|Out-File|Add-Content|Set-Content|sc\.exe.{0,20}\sconfig|--(update|remove)-policy|auditpol.{0,40}/set|wevtutil.{0,40}\ssl\s') "$name verandert niets op de VM: geen Set-, Remove-, Register-, Unregister-, Stop-, Restart- of schrijfcmdlet, geen sc config, CiTool --update-policy of --remove-policy, geen wevtutil sl"
    Assert-True ($source -notmatch 'Invoke-Expression|Start-Process|Invoke-WebRequest|Invoke-RestMethod|DownloadString') "$name start niets en haalt niets op"
}

Invoke-ImageTest -Name 'Read-BootTimeline.ps1 deel timeline: de opstarttijd, de eerste start met apply-profile, AppIDSvc en zijn start, ALLE gebeurtenissen 8001, de eerste 8002 en 8004 van SYSTEM en student, en 3099, op de seconde en op de klok van de VM' -Action {
    $run = Invoke-Timeline
    Assert-True ($null -ne $run.Json -and $run.Json.ok -and $run.Json.part -eq 'timeline' -and $run.Json.boot -eq 1 -and $run.Json.appidstart -eq 1 -and $run.Json.events -eq 3 -and -not $run.Json.limited) "de resultaatregel`n$($run.Last)"
    foreach ($needle in @(
            'LAGEN begin timeline',
            'TIJD nu=2026-12-25T02:08:00Z',
            'OPSTART tijd=2026-12-25T02:00:00Z',
            'EERSTESTART result=success poging=1 begon=2026-12-25T01:50:00Z klaar=2026-12-25T01:52:30Z opstart=2026-12-25T01:49:00Z herstart=True apply=2026-12-25T01:52:20Z vorige=2026-12-25T01:51:00Z',
            'APPIDSVC status=Running starttype=Automatic',
            'DRIVER appid status=RUNNING',
            'APPIDSVC-START tijd=2026-12-25T02:00:40Z melding=running aantal=1',
            'POLICY log=EXE and DLL id=8001 aantal=2 tijden=2026-12-25T01:52:25Z,2026-12-25T02:00:45Z',
            'POLICY log=MSI and Script id=8001 geen',
            'EVENT log=EXE and DLL id=8000 geen',
            'EVENT log=EXE and DLL id=8002 eerste=2026-12-25T01:30:00Z laatste=2026-12-25T02:07:50Z',
            'EVENT log=EXE and DLL id=8004 eerste=2026-12-25T02:03:05Z laatste=2026-12-25T02:07:55Z',
            'EVENT log=MSI and Script id=8006 geen',
            'EERSTE log=EXE and DLL id=8002 SYSTEEM=2026-12-25T01:30:00Z STUDENT=2026-12-25T02:02:00Z',
            'EERSTE log=EXE and DLL id=8004 SYSTEEM=- (niet in de eerste 2 gebeurtenissen) STUDENT=2026-12-25T02:03:05Z',
            'CI3099 aantal=3 tijden=2026-12-25T01:49:50Z,2026-12-25T02:00:30Z,2026-12-25T02:00:31Z')) {
        Assert-True ($run.Text.Contains($needle)) "in de uitvoer: $needle`n$($run.Text)"
    }
    Assert-True ($run.Text.Contains('APPIDSVC-PROCES') -eq $false) 'de terugval via het proces is niet nodig als 7036 de start geeft'
    Assert-True ($run.Chars -lt 3700) "de uitvoer past in een Run Command ($($run.Chars) tekens)"
    Assert-True (@($run.Output | Where-Object { ([string] $_) -cnotmatch '^[\x20-\x7e]*$' }).Count -eq 0) 'alleen ASCII'
    $calls = $run.Record.Calls -join "`n"
    Assert-True ($calls.Contains('EXE and DLL 8001 max 20 nieuwste zonder venster') -and $calls.Contains('EXE and DLL 8002 max 40 oudste zonder venster') -and $calls.Contains('EXE and DLL 8002 max 600 oudste venster')) "de aanroepen: alle 8001 zonder venster, SYSTEM uit het hele logboek en de student vanaf het venster`n$calls"
    Assert-True ($calls.Contains('ScText query appid') -and $calls.Contains('ServiceStateEvents Application Identity 1000')) 'de driver met sc query en de meldingen 7036 voor de weergavenaam van de dienst'

    $noWindow = Invoke-Timeline -Since ''
    Assert-True ($noWindow.Text.Contains('EERSTE log=EXE and DLL id=8002 SYSTEEM=2026-12-25T01:30:00Z STUDENT=- (geen venster)')) "zonder venster geen student-gebeurtenissen om te zoeken`n$($noWindow.Text)"
    $afterWindow = Invoke-Timeline -Since '2026-12-25T03:00:00Z'
    Assert-True ($afterWindow.Text.Contains('STUDENT=- (geen in de 0 gebeurtenissen van het venster)')) 'een venster zonder gebeurtenissen'
}

Invoke-ImageTest -Name 'Read-BootTimeline.ps1 deel timeline: elke bron die faalt breekt niets af en geeft een regel met de reden; de terugval voor de start van AppIDSvc via het proces' -Action {
    $cases = @(
        @{ Fail = 'BootTime'; Needle = 'OPSTART niet gelezen (CIM kapot)'; Boot = 0 }
        @{ Fail = 'BootTimeText'; Needle = 'OPSTART niet gelezen (de bron gaf geen tijd)'; Boot = 0 }
        @{ Fail = 'FirstBootFile'; Needle = 'EERSTESTART niet gelezen (first-boot.json bestaat niet)'; Boot = 1 }
        @{ Fail = 'AppId'; Needle = 'APPIDSVC niet te lezen (Get-Service kapot)'; Boot = 1 }
        @{ Fail = 'ScText'; Needle = 'DRIVER appid niet te lezen (sc.exe kapot)'; Boot = 1 }
        @{ Fail = 'Events:EXE and DLL'; Needle = 'POLICY log=EXE and DLL niet gelezen (logboek EXE and DLL kapot)'; Boot = 1 }
        @{ Fail = 'Events:Operational'; Needle = 'CI3099 niet gelezen (logboek Operational kapot)'; Boot = 1 }
    )
    foreach ($case in $cases) {
        $run = Invoke-Timeline -RecordInit @{ Failing = @($case.Fail) }
        Assert-True ($run.Text.Contains($case.Needle)) "bron $($case.Fail): een regel met de reden`n$($run.Text)"
        Assert-True ($run.Json.ok -and $run.Json.part -eq 'timeline' -and $run.Json.boot -eq $case.Boot) "bron $($case.Fail): de resultaatregel blijft geldig`n$($run.Last)"
    }
    $logs = Invoke-Timeline -RecordInit @{ Failing = @('Events:EXE and DLL') }
    Assert-True ($logs.Text.Contains('EVENT log=EXE and DLL id=8002 niet gelezen (logboek EXE and DLL kapot)') -and $logs.Text.Contains('EERSTE log=EXE and DLL id=8002 niet gelezen (logboek EXE and DLL kapot)') -and $logs.Text.Contains('POLICY log=MSI and Script id=8001 geen')) 'een logboek dat niet te lezen is, raakt het andere logboek niet'

    $fallback = Invoke-Timeline -RecordInit @{ ServiceEvents = @(@{ Time = '2026-12-25T01:52:00.0000000Z'; State = 'stopped' }) }
    Assert-True ($fallback.Text.Contains('APPIDSVC-START niet vastgesteld: de nieuwste melding 7036 over de dienst zegt stopped om 2026-12-25T01:52:00Z') -and $fallback.Text.Contains('APPIDSVC-PROCES tijd=2026-12-25T02:00:38Z (het proces dat de dienst draait') -and $fallback.Json.appidstart -eq 2) "zonder melding running: de starttijd van het proces, met de beperking`n$($fallback.Text)"
    $none = Invoke-Timeline -RecordInit @{ ServiceEvents = @(); Failing = @('ServiceProcess') }
    Assert-True ($none.Text.Contains('APPIDSVC-START geen melding 7036 over de dienst in de laatste 1000 meldingen') -and $none.Text.Contains('APPIDSVC-PROCES niet gelezen (de dienst draait niet (geen PID))') -and $none.Json.appidstart -eq 0) 'zonder melding en zonder proces: twee regels met de reden'
    $failedStart = Invoke-Timeline -RecordInit @{ Failing = @('ServiceStateEvents') }
    Assert-True ($failedStart.Text.Contains('APPIDSVC-START niet gelezen (wevtutil kapot)') -and $failedStart.Text.Contains('APPIDSVC-PROCES tijd=') -and $failedStart.Json.appidstart -eq 2) 'een bron voor 7036 die faalt: de terugval via het proces'

    $accounts = Invoke-Timeline -RecordInit @{ Failing = @('LocalSids', 'LocalSidsCim') }
    Assert-True ($accounts.Json.ok -and $accounts.Text.Contains('EERSTE log=EXE and DLL id=8002 SYSTEEM=')) 'zonder de lijst met accounts blijft de uitvoer geldig (de student is dan afgeleid van de SID)'
    $cim = Invoke-Timeline -RecordInit @{ Failing = @('LocalSids') }
    Assert-True ($cim.Text.Contains('STUDENT=2026-12-25T02:02:00Z')) 'zonder Get-LocalUser komt de lijst van CIM'
}

Invoke-ImageTest -Name 'Read-BootTimeline.ps1 deel timeline: alle 20 gebeurtenissen 8001 en 12 van 3099 passen in de regel, de uitvoer blijft onder 3700 tekens en waarden zijn gemaskeerd' -Action {
    $store = New-EventStore
    $rows = @()
    for ($i = 0; $i -lt 25; $i++) { $rows += (New-EventRow ('2026-12-25T01:{0:D2}:10.0000000Z' -f (10 + $i)) (New-EventXml -Id 8001)) }
    $store['EXE and DLL|8001'] = $rows
    $ci = @()
    for ($i = 0; $i -lt 15; $i++) { $ci += (New-EventRow ('2026-12-25T01:{0:D2}:20.0000000Z' -f (10 + $i)) '<Event><System><EventID>3099</EventID><TimeCreated SystemTime="TIJD"/></System></Event>') }
    $store['Operational|3099'] = $ci
    $run = Invoke-Timeline -RecordInit @{ Events = $store }
    $policy = @($run.Output | Where-Object { ([string] $_).StartsWith('POLICY log=EXE and DLL id=8001') })[0]
    Assert-True ($policy -match 'aantal=20 tijden=' -and ([regex]::Matches($policy, 'Z(,|$)').Count -eq 20) -and -not $policy.EndsWith('...')) "alle 20 tijden staan er, niet afgekapt ($($policy.Length) tekens)`n$policy"
    Assert-True ($policy.Contains('2026-12-25T01:30:10Z') -and -not $policy.Contains('2026-12-25T01:10:10Z')) 'de nieuwste 20 (de oudste vijf vallen weg), in volgorde van de tijd'
    $ciLine = @($run.Output | Where-Object { ([string] $_).StartsWith('CI3099 ') })[0]
    Assert-True ($ciLine -match 'aantal=12 tijden=' -and ([regex]::Matches($ciLine, 'Z(,|$)').Count -eq 12)) 'de nieuwste 12 van 3099'
    Assert-True ($run.Chars -lt 3700 -and $run.Json.ok -and -not $run.Json.limited) "de uitvoer past in een Run Command ($($run.Chars) tekens)"

    $masked = Invoke-Timeline -RecordInit @{ FirstBoot = @{ Result = 'success'; Attempts = '1'; Started = ('x ' + $mail); Finished = '2026-12-25T01:52:30Z'; BootTime = ''; PendingReboot = 'False'; Apply = '' } }
    Assert-True (-not $masked.Text.Contains('jan.jansen') -and $masked.Text.Contains('begon=-') -and $masked.Text.Contains('apply=-') -and $masked.Text.Contains('vorige=-')) 'een veld dat geen tijd is, wordt een streepje en niets lekt (ook zonder de tijd van de stap ervoor)'
}

Invoke-ImageTest -Name 'Read-BootTimeline.ps1 deel userdata: een ruwe, gemaskeerde UserData van een 8002 en een 8004 (de nieuwste van een student), met veldnamen en zonder namen en SID''s; zonder student de nieuwste' -Action {
    $run = Invoke-Timeline -Part 'userdata'
    Assert-True ($run.Json.ok -and $run.Json.part -eq 'userdata' -and $run.Json.events -eq 2 -and -not $run.Json.limited) "de resultaatregel`n$($run.Last)"
    foreach ($needle in @(
            'LAGEN begin userdata',
            'TIJD nu=2026-12-25T02:08:00Z',
            'USERDATA id=8002 nieuwste van een student tijd=2026-12-25T02:07:50Z gebruikersveld uit TargetUser, klasse student',
            'VELD id=8002 TargetUser=S-1-<sid>',
            'VELD id=8002 PolicyName=EXE',
            'VELD id=8002 RuleName=(Default Rule) Windows folder',
            ('VELD id=8002 FilePath=%SYSTEM32%\CMD.EXE <upn> <id> ' + $usersRoot + '<user>\x'),
            'USERDATA id=8004 nieuwste van een student tijd=2026-12-25T02:07:55Z gebruikersveld uit TargetUser, klasse student',
            'VELD id=8004 FilePath=%OSDRIVE%\USERS\<user>\A.EXE')) {
        Assert-True ($run.Text.Contains($needle)) "in de uitvoer: $needle`n$($run.Text)"
    }
    Assert-True (-not $run.Text.Contains($mail) -and -not $run.Text.Contains($guid) -and -not $run.Text.Contains($studentSid) -and -not $run.Text.Contains('jan.jansen')) 'geen e-mailadres, GUID, SID of gebruikersnaam'
    Assert-True ($run.Record.Calls -join "`n" -match 'EXE and DLL 8002 max 300 nieuwste venster') 'de nieuwste gebeurtenissen vanaf het venster'

    $noStudent = Invoke-Timeline -Part 'userdata' -Since '2026-12-25T02:07:52Z'
    Assert-True ($noStudent.Text.Contains('USERDATA id=8002 geen gebeurtenissen in het venster') -and $noStudent.Text.Contains('USERDATA id=8004 nieuwste van een student tijd=2026-12-25T02:07:55Z') -and $noStudent.Json.events -eq 1) 'zonder gebeurtenissen in het venster staat dat er, de rest gaat door'
    $store = New-EventStore
    $store['EXE and DLL|8002'] = @((New-EventRow '2026-12-25T02:07:50.0000000Z' (New-EventXml -Id 8002 -UserId 'S-1-5-18' -TargetUser 'S-1-5-18' -Fields @('<PolicyName>EXE</PolicyName>'))))
    $system = Invoke-Timeline -Part 'userdata' -RecordInit @{ Events = $store }
    Assert-True ($system.Text.Contains('USERDATA id=8002 nieuwste tijd=2026-12-25T02:07:50Z gebruikersveld uit TargetUser, klasse SYSTEM')) "zonder student de nieuwste, met zijn klasse`n$($system.Text)"
    $store['EXE and DLL|8002'] = @((New-EventRow '2026-12-25T02:07:50.0000000Z' (New-EventXml -Id 8002 -UserId $studentSid)))
    $header = Invoke-Timeline -Part 'userdata' -RecordInit @{ Events = $store }
    Assert-True ($header.Text.Contains('USERDATA id=8002 nieuwste van een student tijd=2026-12-25T02:07:50Z gebruikersveld uit kop, klasse student') -and $header.Text.Contains('VELD id=8002 de gebeurtenis heeft geen UserData met velden')) 'zonder UserData komt de gebruiker uit de kop en staat daar dat er geen velden zijn'

    $many = @()
    for ($i = 1; $i -le 20; $i++) { $many += ('<Veld' + $i + '>waarde ' + $i + '</Veld' + $i + '>') }
    $store['EXE and DLL|8002'] = @((New-EventRow '2026-12-25T02:07:50.0000000Z' (New-EventXml -Id 8002 -TargetUser $studentSid -Fields $many)))
    $big = Invoke-Timeline -Part 'userdata' -RecordInit @{ Events = $store }
    Assert-True ($big.Text.Contains('VELD id=8002 Veld17=waarde 17') -and -not $big.Text.Contains('VELD id=8002 Veld18=') -and $big.Text.Contains('VELD id=8002 nog 3 velden niet getoond') -and $big.Chars -lt 3700) "hoogstens 18 velden per gebeurtenis (TargetUser telt mee), de rest als aantal`n$($big.Text)"

    $unread = Invoke-Timeline -Part 'userdata' -RecordInit @{ Failing = @('Events:EXE and DLL') }
    Assert-True ($unread.Text.Contains('USERDATA id=8002 niet gelezen (logboek EXE and DLL kapot)') -and $unread.Json.ok -and $unread.Json.events -eq 0) 'een logboek dat niet te lezen is'
}

Invoke-ImageTest -Name 'Read-BootTimeline.ps1: een onbekend deel geeft een regel en een resultaatregel zonder deel' -Action {
    $run = Invoke-Timeline -Part 'iets-anders; Remove-Item'
    Assert-True ($run.Text.Contains('LAGEN onbekend deel: iets-anders; Remove-Item') -and $run.Last -eq 'RISE-LAYERS {"ok":true,"part":"unknown","limited":false}') "een onbekend deel`n$($run.Last)"
}

Invoke-ImageTest -Name 'Read-BootTimeline.ps1 met een echt first-boot.json: de uitkomst, de poging, de tijden en de tijd van de stap apply-profile (zoals Windows PowerShell 5.1 het JSON leest)' -Action {
    $work = New-TestWorkspace
    try {
        $file = Join-Path $work 'first-boot.json'
        $json = '{"schema":1,"result":"success","attempts":2,"startedTime":"2026-12-25T01:50:00Z","finishedTime":"2026-12-25T01:52:30Z","bootTime":"2026-12-25T01:49:00Z","pendingReboot":false,"steps":[{"name":"entra-join","status":"ok","time":"2026-12-25T01:50:10Z","code":""},{"name":"profile","status":"ok","time":"2026-12-25T01:51:00Z","code":""},{"name":"apply-profile","status":"ok","time":"2026-12-25T01:52:20Z","code":""},{"name":"self-check","status":"ok","time":"2026-12-25T01:52:29Z","code":""}]}'
        [IO.File]::WriteAllText($file, $json, (New-Object System.Text.UTF8Encoding($false)))
        $RiseTimelineProviders = New-TimelineProvider
        $RiseTimelineProviders.Remove('FirstBootFile')
        $Record = New-TimelineRecord
        $RiseTimelinePart = 'timeline'
        $RiseTimelineSince = $sinceText
        $RiseTimelineFirstBoot = $file
        $output = @(& $timelineScript)
        $text = $output -join "`n"
        Assert-True ($text.Contains('EERSTESTART result=success poging=2 begon=2026-12-25T01:50:00Z klaar=2026-12-25T01:52:30Z opstart=2026-12-25T01:49:00Z herstart=False apply=2026-12-25T01:52:20Z vorige=2026-12-25T01:51:00Z')) "het echte bestand, met de tijd van apply-profile en die van de stap ervoor (het begin van apply-profile)`n$text"
        $RiseTimelineFirstBoot = Join-Path $work 'bestaat-niet.json'
        $text = (@(& $timelineScript) -join "`n")
        Assert-True ($text.Contains('EERSTESTART niet gelezen (first-boot.json bestaat niet)')) 'een bestand dat er niet is'
        [IO.File]::WriteAllText($file, 'geen json', (New-Object System.Text.UTF8Encoding($false)))
        $RiseTimelineFirstBoot = $file
        $text = (@(& $timelineScript) -join "`n")
        Assert-True ($text -match '(?m)^EERSTESTART niet gelezen \(' -and $text -match '(?m)^RISE-LAYERS \{"ok":true,"part":"timeline"') 'een bestand dat geen JSON is, breekt niets af'
    }
    finally {
        Remove-TestWorkspace -Path $work
    }
}

if ($null -ne $windowsPowerShell) {
    # Een waarde als letterlijke tekst voor het kindproces (zo draait alles ook in Constrained Language Mode): hashtables, lijsten, tekst, getallen en true of false.
    function ConvertTo-Literal {
        param($Value)
        if ($null -eq $Value) { return '$null' }
        if ($Value -is [hashtable]) { return ('@{ ' + ((@($Value.Keys | ForEach-Object { "'" + ([string] $_).Replace("'", "''") + "' = " + (ConvertTo-Literal -Value $Value[$_]) })) -join '; ') + ' }') }
        if ($Value -is [array]) { return ('@(' + ((@($Value | ForEach-Object { ConvertTo-Literal -Value $_ })) -join ', ') + ')') }
        if ($Value -is [bool]) { return $(if ($Value) { '$true' } else { '$false' }) }
        if ($Value -is [int] -or $Value -is [long]) { return [string] $Value }
        return ("'" + ([string] $Value).Replace("'", "''") + "'")
    }

    function Invoke-TimelineChild {
        param([string] $Work, [string] $Part, [bool] $Clm, [bool] $Real)
        $driver = New-Object System.Collections.Generic.List[string]
        $driver.Add('$ErrorActionPreference = ''Stop''')
        $driver.Add('$RiseTimelinePart = ''' + $Part + '''')
        $driver.Add('$RiseTimelineSince = ''' + $sinceText + '''')
        $driver.Add('$RiseTimelineFirstBoot = ''' + (Join-Path $Work 'bestaat-niet\first-boot.json') + '''')
        if (-not $Real) {
            $driver.Add('$Record = ' + (ConvertTo-Literal -Value (New-TimelineRecord)))
            $driver.Add($timelineProviderText)
        }
        if ($Clm) { $driver.Add('$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''') }
        $driver.Add('& ''' + $timelineScript + '''')
        $file = Join-Path $Work ('driver-' + $Part + '-' + [int] $Clm + [int] $Real + '.ps1')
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

    Invoke-ImageTest -Name 'Constrained Language Mode: de delen timeline en userdata draaien met de nepbronnen in een kindproces (Windows PowerShell 5.1) zonder blokkade en geven dezelfde uitvoer als in FullLanguage' -Action {
        $work = New-TestWorkspace
        try {
            foreach ($part in 'timeline', 'userdata') {
                $full = Invoke-TimelineChild -Work $work -Part $part -Clm $false -Real $false
                $clm = Invoke-TimelineChild -Work $work -Part $part -Clm $true -Real $false
                Assert-Equal 0 $full.ExitCode "deel $part : het kindproces slaagt in FullLanguage ($($full.Stderr) $($full.Stdout))"
                Assert-Equal 0 $clm.ExitCode "deel $part : het kindproces slaagt in Constrained Language Mode ($($clm.Stderr) $($clm.Stdout))"
                Assert-True ($clm.Stdout -notmatch 'Cannot invoke method|supported only on core types|not allowed in this language mode|Cannot convert|ConstrainedLanguage') "deel $part : geen blokkade van Constrained Language Mode in de uitvoer"
                Assert-True ($clm.Stdout -match "(?m)^LAGEN begin $part" -and $clm.Stdout -match "(?m)^RISE-LAYERS \{""ok"":true,""part"":""$part""") "deel $part : de uitvoer gaat door tot de resultaatregel`n$($clm.Stdout)"
                Assert-Equal $full.Stdout $clm.Stdout "deel $part : dezelfde uitvoer als in FullLanguage"
            }
            $timeline = Invoke-TimelineChild -Work $work -Part 'timeline' -Clm $true -Real $false
            Assert-True ($timeline.Stdout -match '(?m)^POLICY log=EXE and DLL id=8001 aantal=2 tijden=2026-12-25T01:52:25Z,2026-12-25T02:00:45Z\r?$' -and $timeline.Stdout -match '(?m)^EERSTE log=EXE and DLL id=8002 SYSTEEM=2026-12-25T01:30:00Z STUDENT=2026-12-25T02:02:00Z\r?$') 'in Constrained Language Mode zijn de gebeurtenissen 8001 en de eerste 8002 er'
            $userdata = Invoke-TimelineChild -Work $work -Part 'userdata' -Clm $true -Real $false
            Assert-True ($userdata.Stdout -match '(?m)^VELD id=8002 TargetUser=S-1-<sid>\r?$') 'in Constrained Language Mode is het veld TargetUser er, gemaskeerd'
        }
        finally {
            Remove-TestWorkspace -Path $work
        }
    }

    Invoke-ImageTest -Name 'Read-BootTimeline.ps1 met de echte standaardbronnen (alleen lezen), in FullLanguage en in Constrained Language Mode: elk deel eindigt met een geldige resultaatregel, ook als een bron ontbreekt' -Action {
        $work = New-TestWorkspace
        try {
            foreach ($clmMode in $false, $true) {
                $mode = $(if ($clmMode) { 'Constrained Language Mode' } else { 'FullLanguage' })
                foreach ($part in 'timeline', 'userdata') {
                    $run = Invoke-TimelineChild -Work $work -Part $part -Clm $clmMode -Real $true
                    Assert-Equal 0 $run.ExitCode "$mode, deel ${part}: het kindproces slaagt ($($run.Stderr) $($run.Stdout))"
                    Assert-True ($run.Stdout -match "(?m)^LAGEN begin $part\r?$") "$mode, deel ${part}: de eerste regel"
                    Assert-True ($run.Stdout -match "(?m)^RISE-LAYERS \{""ok"":true,""part"":""$part""") "$mode, deel ${part}: een geldige resultaatregel`n$($run.Stdout)"
                    Assert-True ($run.Stdout -notmatch 'Cannot invoke method|supported only on core types|not allowed in this language mode') "$mode, deel ${part}: geen blokkade van de taalmode"
                    Assert-True (@($run.Stdout -split "`r?`n" | Where-Object { $_ -cnotmatch '^[\x20-\x7e]*$' }).Count -eq 0) "$mode, deel ${part}: alleen ASCII"
                    Assert-True ($run.Stdout.Length -lt 3700) "$mode, deel ${part}: past in een Run Command ($($run.Stdout.Length) tekens)"
                    Assert-True ($run.Stdout -match '(?m)^TIJD nu=\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\r?$') "$mode, deel ${part}: de tijd van de VM"
                    if ($part -eq 'timeline') {
                        Assert-True ($run.Stdout -match '(?m)^OPSTART ' -and $run.Stdout -match '(?m)^EERSTESTART niet gelezen \(first-boot\.json bestaat niet\)' -and $run.Stdout -match '(?m)^APPIDSVC ') "$mode : de opstarttijd, de eerste start en de dienst geven elk een regel"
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
