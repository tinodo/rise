Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Read-StartEvidence.ps1: wat helpt bij de vraag waarom AppLocker op sommige test-VM's niet handhaaft (Run Command, SYSTEM), zoals de VM het script draait: Windows PowerShell 5.1, met nepbronnen ($RiseStartProviders),
# een deel uit het voorvoegsel van de pipeline ($RiseStartPart) en, voor first-boot.json, een nepbron. Er verandert niets aan deze machine: het script leest alleen. De gegevens zijn gemaakt: de GUID's en de SID's zijn
# synthetisch en wat een profielmap of een e-mailadres lijkt, wordt hier opgebouwd, zodat geen bestand in de repository zoiets bevat. De pipeline-kant (de sectie met de tabel) staat in Test-BuildStartEvidence.ps1.

$runcommand = Join-Path (Get-ImageRoot) 'build\runcommand'
$startScript = Join-Path $runcommand 'Read-StartEvidence.ps1'
$windowsPowerShell = Get-Command powershell.exe -ErrorAction SilentlyContinue

$guid = '00000000-0000-0000-0000-000000000801'
$usersRoot = 'C:\' + 'Users\'
$mail = 'jan.jansen' + '@' + 'example.com'
$studentSid = 'S-1-5-21-111-222-333-1005'

# Een melding van de dienstenbeheerder zoals wevtutil qe /f:xml hem geeft: param1 tot en met param4 in EventData.
function New-ScmXml {
    param([int] $Id, [string] $Time, [string[]] $Params)
    $data = ''
    for ($i = 0; $i -lt $Params.Count; $i++) { $data = $data + '<Data Name="param' + ($i + 1) + '">' + $Params[$i] + '</Data>' }
    return ('<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System><Provider Name="Service Control Manager"/><EventID Qualifiers="16384">' + $Id + '</EventID><TimeCreated SystemTime="' + $Time + '"/></System><EventData>' + $data + '</EventData></Event>')
}

# Een gebeurtenis van de opstartprestatie: de velden als naam en waarde.
function New-PerfXml {
    param([int] $Id, [string] $Time, [hashtable] $Fields)
    $data = ''
    foreach ($key in @($Fields.Keys | Sort-Object)) { $data = $data + '<Data Name="' + $key + '">' + $Fields[$key] + '</Data>' }
    return ('<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System><Provider Name="Microsoft-Windows-Diagnostics-Performance"/><EventID>' + $Id + '</EventID><TimeCreated SystemTime="' + $Time + '"/></System><EventData>' + $data + '</EventData></Event>')
}

function New-EventRow {
    param([string] $Time, [string] $Xml)
    return @{ Time = $Time; Xml = $Xml }
}

# De nepbronnen als tekst, zodat dezelfde bronnen ook in een kindproces in Constrained Language Mode draaien. $Record is een hashtable van de test.
$startProviderText = @'
$RiseStartProviders = @{
    Now = { [datetime] '2026-12-25T02:08:00Z' }
    BootTime = { if ($Record.Failing -contains 'BootTime') { throw 'CIM kapot' }; [datetime] '2026-12-25T02:00:00Z' }
    FirstBootFile = { param($Path) if ($Record.Failing -contains 'FirstBootFile') { throw 'first-boot.json bestaat niet' }; $Record.FirstBoot }
    ScText = {
        param($ScArguments)
        $Record.Calls = $Record.Calls + ('ScText ' + ($ScArguments -join ' '))
        if ($Record.Failing -contains 'ScText') { throw 'sc.exe kapot' }
        if ($ScArguments[0] -eq 'qc') { return @($Record.ScQc[$ScArguments[1]]) }
        if ($ScArguments[0] -eq 'qprotection') { return @($Record.ScProtection) }
        if ($ScArguments[0] -eq 'qtriggerinfo') { return @($Record.ScTrigger) }
        @()
    }
    TimeZone = { if ($Record.Failing -contains 'TimeZone') { throw 'tzutil kapot' }; @($Record.TimeZone) }
    Events = {
        param($Log, $Ids, $Since, $Max, $Oldest, $Provider)
        $short = ($Log -split '/')[-1]
        $Record.Calls = $Record.Calls + ($short + ' ' + ($Ids -join ',') + ' max ' + $Max + $(if ($null -eq $Since) { ' zonder venster' } else { ' venster' }) + $(if ($Provider) { ' bron ' + $Provider } else { '' }))
        if ($Record.Failing -contains ('Events:' + $short + ':' + ($Ids -join ','))) { throw ('logboek ' + $short + ' kapot') }
        $rows = @()
        foreach ($id in $Ids) {
            $key = $short + '|' + $id
            if ($Record.Events.ContainsKey($key)) { $rows = $rows + @($Record.Events[$key]) }
        }
        $rows = @($rows | Sort-Object -Property { $_.Time } -Descending)
        @($rows | Select-Object -First $Max | ForEach-Object { $_.Xml })
    }
    ScmEvents = {
        param($Names, $Since, $Max)
        $Record.Calls = $Record.Calls + ('ScmEvents ' + ($Names -join '+') + ' ' + $Max + $(if ($null -eq $Since) { ' zonder venster' } else { ' venster' }))
        if ($Record.Failing -contains 'ScmEvents') { throw 'wevtutil kapot' }
        @($Record.Scm)
    }
    AppLockerFiles = {
        if ($Record.Failing -contains 'AppLockerFiles') { throw 'de map bestaat niet' }
        @($Record.Files | ForEach-Object { @{ Name = $_.Name; Length = $_.Length; Time = [datetime] $_.Time } })
    }
    Srpv2 = { if ($Record.Failing -contains 'Srpv2') { throw 'de sleutel SrpV2 bestaat niet' }; @($Record.Collections) }
    ServiceKey = { if ($Record.Failing -contains 'ServiceKey') { throw 'de sleutel van de dienst bestaat niet' }; $Record.ServiceKey }
    Cpu = { if ($Record.Failing -contains 'Cpu') { throw 'CIM kapot' }; $Record.Cpu }
    GuestNames = { if ($Record.Failing -contains 'GuestNames') { throw 'de sleutel bestaat niet' }; @($Record.GuestNames) }
}
'@

function New-StartRecord {
    $scm = @(
        (New-ScmXml -Id 7036 -Time '2026-12-25T02:00:40.5000000Z' -Params @('Application Identity', 'running'))
        (New-ScmXml -Id 7036 -Time '2026-12-25T02:00:39.2000000Z' -Params @('AppID Driver', 'running'))
        (New-ScmXml -Id 7036 -Time '2026-12-25T01:52:00.0000000Z' -Params @('Application Identity', 'stopped'))
        (New-ScmXml -Id 7040 -Time '2026-12-25T01:50:30.0000000Z' -Params @('Application Identity', 'demand start', 'auto start', 'AppIDSvc'))
        (New-ScmXml -Id 7034 -Time '2026-12-25T01:50:10.0000000Z' -Params @('Application Identity', '1')))
    $events = @{}
    $events['Operational|100'] = @(
        (New-EventRow '2026-12-25T01:50:50.0000000Z' (New-PerfXml -Id 100 -Time '2026-12-25T01:50:50.0000000Z' -Fields @{ BootTime = '91000'; MainPathBootTime = '60000'; BootPostBootTime = '31000'; BootNumStartupApps = '3' }))
        (New-EventRow '2026-12-25T02:01:20.0000000Z' (New-PerfXml -Id 100 -Time '2026-12-25T02:01:20.0000000Z' -Fields @{ BootTime = '48210'; MainPathBootTime = '31000'; BootPostBootTime = '17210' })))
    $events['Operational|103'] = @(
        (New-EventRow '2026-12-25T02:01:21.0000000Z' (New-PerfXml -Id 103 -Time '2026-12-25T02:01:21.0000000Z' -Fields @{ Name = 'SlowSvc'; FriendlyName = 'Slow Service'; TotalTime = '12000'; DegradationTime = '4000' }))
        (New-EventRow '2026-12-25T01:50:51.0000000Z' (New-PerfXml -Id 103 -Time '2026-12-25T01:50:51.0000000Z' -Fields @{ Name = 'WorstSvc'; FriendlyName = 'Worst Service'; TotalTime = '30000'; DegradationTime = '15000' })))
    $events['Operational|102'] = @(
        (New-EventRow '2026-12-25T01:50:52.0000000Z' (New-PerfXml -Id 102 -Time '2026-12-25T01:50:52.0000000Z' -Fields @{ Name = 'drv.sys'; FriendlyName = 'Some Driver' })))
    $events['System|7009'] = @(
        (New-EventRow '2026-12-25T01:50:25.0000000Z' (New-ScmXml -Id 7009 -Time '2026-12-25T01:50:25.0000000Z' -Params @('30000', 'Slow Service'))))
    $events['System|7000'] = @(
        (New-EventRow '2026-12-25T01:50:26.0000000Z' (New-ScmXml -Id 7000 -Time '2026-12-25T01:50:26.0000000Z' -Params @('Other Service', 'The service did not respond in a timely fashion'))))
    return @{
        Calls = @()
        Failing = @()
        FirstBoot = @{ Started = '2026-12-25T01:50:00Z'; Finished = '2026-12-25T01:52:30Z'; BootTime = '2026-12-25T01:49:00Z'; Apply = '2026-12-25T01:52:20Z'; Previous = '2026-12-25T01:51:00Z' }
        ScQc = @{ appidsvc = '        DISPLAY_NAME       : Application Identity'; appid = '        DISPLAY_NAME       : AppID Driver' }
        ScProtection = @('[SC] QueryServiceConfig2 SUCCESS', '', 'SERVICE_NAME: appidsvc', '        PROTECTION LEVEL: WINDOWS_LIGHT')
        ScTrigger = @('[SC] QueryServiceConfig2 SUCCESS', '', 'SERVICE_NAME: appidsvc', '        START SERVICE', '          DATA_NOTIFICATION   : 00000000-0000-0000-0000-000000000802 [CUSTOM]', '          DATA                : x')
        TimeZone = @('W. Europe Standard Time')
        Scm = $scm
        Events = $events
        Files = @(@{ Name = 'AppCache.dat'; Length = '10240'; Time = '2026-12-25T01:52:19Z' }, @{ Name = 'Appx'; Length = '0'; Time = '2026-12-25T01:52:19Z' })
        Collections = @(@{ Collection = 'Exe'; Mode = '1'; Rules = 12 }, @{ Collection = 'Script'; Mode = '1'; Rules = 4 }, @{ Collection = 'Dll'; Mode = ''; Rules = 0 })
        ServiceKey = @{ Start = '2'; DelayedAutostart = '0'; Type = '32' }
        Cpu = @{ Name = 'Intel(R) Xeon(R) Platinum 8272CL CPU @ 2.60GHz'; Logical = 4; Sockets = 1 }
        GuestNames = @('HostName', 'VirtualMachineName', 'PhysicalHostName', 'HostingSystemEditionId')
    }
}

function New-StartProvider {
    param([hashtable] $Override = @{})
    $block = [scriptblock]::Create($startProviderText + "`n`$RiseStartProviders")
    $providers = & $block
    foreach ($key in $Override.Keys) { $providers[$key] = $Override[$key] }
    return $providers
}

# Draait Read-StartEvidence.ps1 met nepbronnen. Geeft de uitvoerregels, de tekst, de JSON van de resultaatregel en het Record van de bronnen.
function Invoke-Start {
    param([string] $Part = 'scm', [hashtable] $RecordInit = @{}, [string] $Since = '', [hashtable] $Override = @{}, [string] $FirstBoot = 'C:\RISE-test\bestaat-niet\first-boot.json')
    $Record = New-StartRecord
    foreach ($key in $RecordInit.Keys) { $Record[$key] = $RecordInit[$key] }
    $RiseStartPart = $Part
    $RiseStartSince = $Since
    $RiseStartFirstBoot = $FirstBoot
    $RiseStartProviders = New-StartProvider -Override $Override
    $output = @(& $startScript)
    $last = [string] $output[$output.Count - 1]
    $json = $null
    if ($last -match '^RISE-START (\{.*\})$') { $json = $Matches[1] | ConvertFrom-Json }
    $chars = 0
    foreach ($line in $output) { $chars += ([string] $line).Length + 1 }
    return [pscustomobject]@{ Output = $output; Text = ($output -join "`n"); Last = $last; Json = $json; Record = $Record; Chars = $chars }
}

Invoke-ImageTest -Name 'Read-StartEvidence.ps1: alleen ASCII, LF, geen regel met @ of -, geen constructie die Constrained Language Mode blokkeert, niets dat de VM verandert en een scripttekst die ruim onder de grens van Run Command blijft' -Action {
    $name = Split-Path -Leaf $startScript
    $bytes = [IO.File]::ReadAllBytes($startScript)
    Assert-Equal 0 @($bytes | Where-Object { $_ -gt 127 }).Count "$name bevat alleen ASCII"
    Assert-Equal 0 @($bytes | Where-Object { $_ -eq 13 }).Count "$name heeft LF als regeleinde"
    Assert-Equal 0 @(Get-Content -LiteralPath $startScript | Where-Object { $_ -match '^[@-]' }).Count "$name heeft geen regel die met @ of - begint (az --scripts @bestand)"
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($startScript, [ref] $tokens, [ref] $errors)
    Assert-Equal 0 $errors.Count "$name parst zonder fouten ($(@($errors | ForEach-Object { $_.Message }) -join '; '))"
    $allowedTypes = @('regex', 'string', 'string[]', 'int', 'int64', 'bool', 'datetime', 'scriptblock', 'switch', 'object[]', 'hashtable')
    $types = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.TypeExpressionAst] -or $node -is [System.Management.Automation.Language.TypeConstraintAst] }, $true) | ForEach-Object { $_.TypeName.Name })
    foreach ($type in @($types | Select-Object -Unique)) {
        Assert-True ($allowedTypes -contains $type.ToLowerInvariant()) "$name gebruikt het type [$type], dat niet in Constrained Language Mode hoort"
    }
    $calls = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Static }, $true) | ForEach-Object { $_.Expression.TypeName.Name.ToLowerInvariant() + '::' + $_.Member.Value })
    foreach ($call in @($calls | Select-Object -Unique)) {
        Assert-True ($call -match '^(regex|string)::') "$name roept alleen statische methoden van [regex] en [string] aan: $call"
    }
    $source = (@(Get-Content -LiteralPath $startScript | Where-Object { $_ -notmatch '^\s*#' }) -join "`n")
    Assert-True ($source -notmatch 'New-Object|Add-Type|\.PSObject|Generic\.List|\[math\]|\[pscustomobject\]|\[array\]|Reverse\(|ToXml\(') "$name gebruikt geen New-Object, Add-Type, PSObject, generieke lijsten, [math], [pscustomobject], [array] of ToXml()"
    Assert-True ((@(Get-Content -LiteralPath $startScript | Select-Object -First 3) -join ' ') -match '^# ') "$name begint met een toelichting"
    Assert-True ($source -notmatch 'Set-AppLocker|Set-Service|Set-NetFirewall|Set-ItemProperty|Remove-|Unregister-|Register-|Stop-|Restart-|Out-File|Add-Content|Set-Content|sc\.exe.{0,20}\sconfig|--(update|remove)-policy|auditpol.{0,40}/set|wevtutil.{0,40}\ssl\s') "$name verandert niets op de VM: geen Set-, Remove-, Register-, Unregister-, Stop-, Restart- of schrijfcmdlet, geen sc config, CiTool --update-policy of --remove-policy, geen wevtutil sl"
    Assert-True ($source -notmatch 'Invoke-Expression|Start-Process|Invoke-WebRequest|Invoke-RestMethod|DownloadString') "$name start niets en haalt niets op"
    Assert-True ($source -notmatch '\sstop\s+(appidsvc|appid)|\sstart\s+(appidsvc|appid)') "$name start of stopt de dienst niet"
    Assert-True ($source.Length -lt 36000) "de scripttekst zonder commentaar blijft ruim onder de ongeveer 40 KB van een Run Command ($($source.Length) tekens)"
}

Invoke-ImageTest -Name 'Read-StartEvidence.ps1 deel scm: de referentietijden, de weergavenamen en de meldingen over AppIDSvc en het stuurprogramma appid op volgorde van de tijd, met een telling, zonder tijdvenster' -Action {
    $run = Invoke-Start -Part 'scm'
    Assert-True ($null -ne $run.Json -and $run.Json.ok -and $run.Json.part -eq 'scm' -and $run.Json.events -eq 5 -and -not $run.Json.limited) "de resultaatregel`n$($run.Last)"
    foreach ($needle in @(
            'START begin scm',
            'TIJD nu=2026-12-25T02:08:00Z',
            'OPSTART tijd=2026-12-25T02:00:00Z',
            'EERSTESTART begon=2026-12-25T01:50:00Z klaar=2026-12-25T01:52:30Z apply=2026-12-25T01:52:20Z vorige=2026-12-25T01:51:00Z opstart=2026-12-25T01:49:00Z',
            'NAAM bron=dienst kort=appidsvc weergave=Application Identity',
            'NAAM bron=stuurprogramma kort=appid weergave=AppID Driver',
            'SCM tijd=2026-12-25T01:50:10Z id=7034 bron=dienst aantal=1',
            'SCM tijd=2026-12-25T01:50:30Z id=7040 bron=dienst wijziging=demandstart>autostart',
            'SCM tijd=2026-12-25T01:52:00Z id=7036 bron=dienst toestand=stopped',
            'SCM tijd=2026-12-25T02:00:39Z id=7036 bron=stuurprogramma toestand=running',
            'SCM tijd=2026-12-25T02:00:40Z id=7036 bron=dienst toestand=running',
            'SCMTEL dienst:7034=1 dienst:7036=2 dienst:7040=1 stuurprogramma:7036=1',
            'RISE-START {"ok":true,"part":"scm","events":5,"limited":false}')) {
        Assert-True ($run.Text.Contains($needle)) "in de uitvoer: $needle`n$($run.Text)"
    }
    $order = @($run.Output | Where-Object { ([string] $_).StartsWith('SCM tijd=') } | ForEach-Object { ([string] $_).Substring(9, 20) })
    Assert-Equal (@($order | Sort-Object) -join ',') ($order -join ',') 'de meldingen staan op volgorde van de tijd (de oudste eerst)'
    Assert-True ($run.Chars -lt 3700) "de uitvoer past in een Run Command ($($run.Chars) tekens)"
    Assert-True (@($run.Output | Where-Object { ([string] $_) -cnotmatch '^[\x20-\x7e]*$' }).Count -eq 0) 'alleen ASCII'
    $calls = $run.Record.Calls -join "`n"
    Assert-True ($calls.Contains('ScmEvents Application Identity+AppID Driver 60 zonder venster')) "de meldingen: de weergavenamen uit sc qc, de nieuwste 60, zonder venster`n$calls"
    Assert-True ($calls.Contains('ScText qc appidsvc') -and $calls.Contains('ScText qc appid')) 'de weergavenamen komen van sc qc'

    $windowed = Invoke-Start -Part 'scm' -Since '2026-12-25T01:59:00Z'
    Assert-True ($windowed.Record.Calls -join "`n" -match 'ScmEvents Application Identity\+AppID Driver 60 venster') 'met een begintijd van de pipeline vraagt het script een venster'
}

Invoke-ImageTest -Name 'Read-StartEvidence.ps1 deel scm: elke bron die faalt breekt niets af en geeft een regel met de reden; zonder meldingen staat dat er' -Action {
    $cases = @(
        @{ Fail = 'BootTime'; Needle = 'OPSTART niet gelezen (CIM kapot)' }
        @{ Fail = 'FirstBootFile'; Needle = 'EERSTESTART niet gelezen (first-boot.json bestaat niet)' }
        @{ Fail = 'ScmEvents'; Needle = 'SCM niet gelezen (wevtutil kapot)' }
        @{ Fail = 'ScText'; Needle = 'NAAM bron=dienst kort=appidsvc weergave=Application Identity' }
    )
    foreach ($case in $cases) {
        $run = Invoke-Start -Part 'scm' -RecordInit @{ Failing = @($case.Fail) }
        Assert-True ($run.Text.Contains($case.Needle)) "bron $($case.Fail): $($case.Needle)`n$($run.Text)"
        Assert-True ($run.Json.ok -and $run.Json.part -eq 'scm') "bron $($case.Fail): de resultaatregel blijft geldig`n$($run.Last)"
    }
    $none = Invoke-Start -Part 'scm' -RecordInit @{ Scm = @() }
    Assert-True ($none.Text.Contains('SCM geen meldingen over de dienst of het stuurprogramma') -and $none.Json.events -eq 0) 'zonder meldingen staat dat er, met nul'
    $unknown = Invoke-Start -Part 'onbekend'
    Assert-True ($unknown.Text.Contains('START onbekend deel: onbekend') -and $unknown.Json.part -eq 'unknown') 'een onbekend deel geeft een regel en een geldige resultaatregel'
}

Invoke-ImageTest -Name 'Read-StartEvidence.ps1 deel applocker: alleen metadata van de bestanden, per collectie de EnforcementMode en het aantal regels, de dienstsleutel, sc qprotection en sc qtriggerinfo (GUID''s ingekort)' -Action {
    $run = Invoke-Start -Part 'applocker'
    Assert-True ($null -ne $run.Json -and $run.Json.ok -and $run.Json.part -eq 'applocker' -and $run.Json.files -eq 2 -and $run.Json.collections -eq 3 -and -not $run.Json.limited) "de resultaatregel`n$($run.Last)"
    foreach ($needle in @(
            'START begin applocker',
            'MAP C:\Windows\System32\AppLocker aantal=2',
            'BESTAND naam=AppCache.dat grootte=10240 tijd=2026-12-25T01:52:19Z',
            'BESTAND naam=Appx grootte=0 tijd=2026-12-25T01:52:19Z',
            'SRPV2 collectie=Exe enforcementmode=1 regels=12',
            'SRPV2 collectie=Script enforcementmode=1 regels=4',
            'SRPV2 collectie=Dll enforcementmode=afwezig regels=0',
            'DIENSTSLEUTEL appidsvc start=2 delayedautostart=0 type=32',
            'BESCHERMING PROTECTION LEVEL: WINDOWS_LIGHT',
            'TRIGGER START SERVICE',
            'RISE-START {"ok":true,"part":"applocker","collections":3,"files":2,"limited":false}')) {
        Assert-True ($run.Text.Contains($needle)) "in de uitvoer: $needle`n$($run.Text)"
    }
    Assert-True ($run.Text.Contains('00000000~') -and $run.Text -notmatch '00000000-0000-0000-0000-000000000802') 'een GUID in de uitvoer van sc is tot zijn eerste acht tekens ingekort'
    Assert-True ($run.Chars -lt 3700) "de uitvoer past in een Run Command ($($run.Chars) tekens)"

    foreach ($case in @(
            @{ Fail = 'AppLockerFiles'; Needle = 'MAP C:\Windows\System32\AppLocker niet gelezen (de map bestaat niet)' }
            @{ Fail = 'Srpv2'; Needle = 'SRPV2 niet gelezen (de sleutel SrpV2 bestaat niet)' }
            @{ Fail = 'ServiceKey'; Needle = 'DIENSTSLEUTEL appidsvc niet gelezen (de sleutel van de dienst bestaat niet)' }
            @{ Fail = 'ScText'; Needle = 'BESCHERMING appidsvc niet gelezen (sc.exe kapot)' })) {
        $failed = Invoke-Start -Part 'applocker' -RecordInit @{ Failing = @($case.Fail) }
        Assert-True ($failed.Text.Contains($case.Needle) -and $failed.Json.ok) "bron $($case.Fail): een regel met de reden en een geldige resultaatregel`n$($failed.Text)"
    }
    $many = @(1..40 | ForEach-Object { @{ Name = ('bestand' + $_ + '.dat'); Length = '1'; Time = '2026-12-25T01:52:19Z' } })
    $limited = Invoke-Start -Part 'applocker' -RecordInit @{ Files = $many }
    Assert-True ($limited.Text.Contains('BESTAND nog 28 bestanden niet getoond') -and $limited.Json.files -eq 40) 'meer dan 12 bestanden: er staat hoeveel er niet getoond zijn'
}

Invoke-ImageTest -Name 'Read-StartEvidence.ps1 deel host: de processor, het aantal logische processors, de tijdzone en ALLEEN de namen van de waarden van Guest\Parameters' -Action {
    $run = Invoke-Start -Part 'host'
    Assert-True ($null -ne $run.Json -and $run.Json.ok -and $run.Json.part -eq 'host' -and $run.Json.cpu -eq 1 -and $run.Json.names -eq 4 -and -not $run.Json.limited) "de resultaatregel`n$($run.Last)"
    foreach ($needle in @(
            'START begin host',
            'CPU naam=Intel(R) Xeon(R) Platinum 8272CL CPU @ 2.60GHz logisch=4 sockets=1',
            'TIJDZONE id=W. Europe Standard Time',
            'GASTPARAMETERS aantal=4 namen=HostingSystemEditionId,HostName,PhysicalHostName,VirtualMachineName')) {
        Assert-True ($run.Text.Contains($needle)) "in de uitvoer: $needle`n$($run.Text)"
    }
    foreach ($case in @(
            @{ Fail = 'Cpu'; Needle = 'CPU niet gelezen (CIM kapot)' }
            @{ Fail = 'TimeZone'; Needle = 'TIJDZONE niet gelezen (tzutil kapot)' }
            @{ Fail = 'GuestNames'; Needle = 'GASTPARAMETERS niet gelezen (de sleutel bestaat niet)' })) {
        $failed = Invoke-Start -Part 'host' -RecordInit @{ Failing = @($case.Fail) }
        Assert-True ($failed.Text.Contains($case.Needle) -and $failed.Json.ok) "bron $($case.Fail): een regel met de reden`n$($failed.Text)"
    }
    # De waarden van Guest\Parameters bevatten de naam van de host en ID's: het script leest ze niet. Dat staat in de bron: alleen Get-Member op de eigenschappen.
    $source = (@(Get-Content -LiteralPath $startScript | Where-Object { $_ -notmatch '^\s*#' }) -join "`n")
    Assert-True ($source -match 'Get-Member -MemberType NoteProperty' -and $source -notmatch 'Get-ItemPropertyValue') 'de gastparameters worden alleen op naam gelezen'
}

Invoke-ImageTest -Name 'Read-StartEvidence.ps1 deel boot: de opstarttijden (100), de degradaties met de langste vertraging (101 tot en met 110) en de start-timeouts (7000, 7009, 7011) van de eerste en de tweede opstart' -Action {
    $run = Invoke-Start -Part 'boot'
    Assert-True ($null -ne $run.Json -and $run.Json.ok -and $run.Json.part -eq 'boot' -and $run.Json.boot -eq 2 -and $run.Json.degradation -eq 3 -and $run.Json.timeouts -eq 2 -and -not $run.Json.limited) "de resultaatregel`n$($run.Last)"
    foreach ($needle in @(
            'START begin boot',
            'PRESTATIE gelezen: opstarttijden=2 degradaties=3 scm-timeouts=2 (de nieuwste, zonder venster)',
            'OPSTARTTIJD tijd=2026-12-25T01:50:50Z id=100 BootTime=91000 MainPathBootTime=60000 BootPostBootTime=31000 BootNumStartupApps=3',
            'OPSTARTTIJD tijd=2026-12-25T02:01:20Z id=100 BootTime=48210 MainPathBootTime=31000 BootPostBootTime=17210',
            'SCMTIMEOUT tijd=2026-12-25T01:50:25Z id=7009 dienst=Slow_Service timeout=30000',
            'SCMTIMEOUT tijd=2026-12-25T01:50:26Z id=7000 dienst=Other_Service fout=The service did not respond in a timely fashion',
            'DEGRADATIE tijd=2026-12-25T01:50:51Z id=103 Name=WorstSvc FriendlyName=Worst_Service TotalTime=30000 DegradationTime=15000',
            'DEGRADATIE tijd=2026-12-25T02:01:21Z id=103 Name=SlowSvc FriendlyName=Slow_Service TotalTime=12000 DegradationTime=4000',
            'DEGRADATIE tijd=2026-12-25T01:50:52Z id=102 Name=drv.sys FriendlyName=Some_Driver')) {
        Assert-True ($run.Text.Contains($needle)) "in de uitvoer: $needle`n$($run.Text)"
    }
    $calls = $run.Record.Calls -join "`n"
    Assert-True ($calls.Contains('Operational 100 max 6 zonder venster') -and $calls.Contains('Operational 101,102,103,104,105,106,107,108,109,110 max 80 zonder venster') -and $calls.Contains('System 7000,7009,7011 max 30 zonder venster bron Service Control Manager')) "drie aparte vragen, de nieuwste, zonder venster`n$calls"
    Assert-True ($run.Chars -lt 3700) "de uitvoer past in een Run Command ($($run.Chars) tekens)"

    $first = @($run.Output | Where-Object { ([string] $_).StartsWith('DEGRADATIE tijd=') })
    Assert-True ($first.Count -eq 3) 'alle drie de degradaties staan er (minder dan 10)'

    $unknownFields = Invoke-Start -Part 'boot' -RecordInit @{ Events = @{ 'Operational|100' = @((New-EventRow '2026-12-25T02:01:20.0000000Z' (New-PerfXml -Id 100 -Time '2026-12-25T02:01:20.0000000Z' -Fields @{ AndereVeld = '1'; NogEen = '2' }))) } }
    Assert-True ($unknownFields.Text.Contains('OPSTARTTIJD tijd=2026-12-25T02:01:20Z id=100 geen bekend veld; velden=AndereVeld,NogEen')) "zonder bekend veld staan de namen van de velden erin`n$($unknownFields.Text)"

    $many = @()
    for ($i = 0; $i -lt 30; $i++) { $many += (New-EventRow ('2026-12-25T02:01:{0:D2}.0000000Z' -f $i) (New-PerfXml -Id 103 -Time ('2026-12-25T02:01:{0:D2}.0000000Z' -f $i) -Fields @{ Name = ('Svc' + $i); FriendlyName = ('Service ' + $i); TotalTime = [string] (1000 + $i); DegradationTime = [string] (100 * $i) })) }
    $capped = Invoke-Start -Part 'boot' -RecordInit @{ Events = @{ 'Operational|103' = $many } }
    $shown = @($capped.Output | Where-Object { ([string] $_).StartsWith('DEGRADATIE tijd=') })
    Assert-Equal 10 $shown.Count 'hoogstens 10 degradaties, de 10 met de langste vertraging'
    Assert-True ($capped.Text.Contains('DegradationTime=2900') -and $capped.Text.Contains('DegradationTime=2000') -and -not $capped.Text.Contains('DegradationTime=1900')) 'de langste vertragingen blijven, de rest valt weg'
    Assert-True ($capped.Text.Contains('DEGRADATIE nog 20 gebeurtenissen niet getoond') -and $capped.Json.degradation -eq 30) 'er staat hoeveel er niet zijn getoond'
    Assert-True ($capped.Chars -lt 3700) "ook met veel degradaties past de uitvoer ($($capped.Chars) tekens)"

    foreach ($case in @(
            @{ Fail = 'Events:Operational:100'; Needle = 'OPSTARTTIJD niet gelezen (logboek Operational kapot)' }
            @{ Fail = 'Events:Operational:101,102,103,104,105,106,107,108,109,110'; Needle = 'DEGRADATIE niet gelezen (logboek Operational kapot)' }
            @{ Fail = 'Events:System:7000,7009,7011'; Needle = 'SCMTIMEOUT niet gelezen (logboek System kapot)' })) {
        $failed = Invoke-Start -Part 'boot' -RecordInit @{ Failing = @($case.Fail) }
        Assert-True ($failed.Text.Contains($case.Needle) -and $failed.Json.ok) "bron $($case.Fail): een regel met de reden en een geldige resultaatregel`n$($failed.Text)"
    }
    $empty = Invoke-Start -Part 'boot' -RecordInit @{ Events = @{} }
    Assert-True ($empty.Text.Contains('OPSTARTTIJD geen gebeurtenis 100 in het logboek') -and $empty.Text.Contains('SCMTIMEOUT geen meldingen 7000, 7009 of 7011 in het logboek') -and $empty.Text.Contains('DEGRADATIE geen gebeurtenissen 101 tot en met 110 in het logboek')) 'zonder gebeurtenissen staat dat er'
}

Invoke-ImageTest -Name 'Read-StartEvidence.ps1: wat een GUID, een SID, een profielmap, een e-mailadres of een computernaam lijkt, wordt gemaskeerd, en te lange uitvoer wordt begrensd met een melding' -Action {
    $dirty = '{' + $guid + '} ' + $studentSid + ' ' + $usersRoot + 'jan.jansen\x ' + $mail
    $scm = @(
        (New-ScmXml -Id 7000 -Time '2026-12-25T02:00:41.0000000Z' -Params @('Application Identity', $dirty))
        (New-ScmXml -Id 7036 -Time '2026-12-25T02:00:40.5000000Z' -Params @('Application Identity', 'running')))
    $run = Invoke-Start -Part 'scm' -RecordInit @{ Scm = $scm }
    Assert-True ($run.Text -notmatch [regex]::Escape($guid) -and $run.Text -notmatch 'S-1-5-21-111' -and $run.Text -notmatch 'jan\.jansen' -and $run.Text -notmatch 'example\.com') "niets lekt in de uitvoer`n$($run.Text)"
    Assert-True ($run.Text -match 'id=7000 bron=dienst fout=<id> S-1-<sid>') "de GUID en de SID zijn vervangen`n$($run.Text)"

    $names = @(1..60 | ForEach-Object { 'Naam' + ('x' * 40) + $_ })
    $limited = Invoke-Start -Part 'host' -RecordInit @{ GuestNames = $names }
    Assert-True ($limited.Chars -lt 3700 -and $limited.Json.ok) "ook met veel gastparameters past de uitvoer ($($limited.Chars) tekens)"
    $many = @()
    for ($i = 0; $i -lt 100; $i++) { $many += (New-ScmXml -Id 7036 -Time ('2026-12-25T02:{0:D2}:{1:D2}.0000000Z' -f [int] [math]::Floor($i / 60), [int] ($i % 60)) -Params @('Application Identity', ('toestand' + $i))) }
    $big = Invoke-Start -Part 'scm' -RecordInit @{ Scm = $many }
    $shownScm = @($big.Output | Where-Object { ([string] $_).StartsWith('SCM tijd=') })
    Assert-True ($big.Chars -le 3700 -and $big.Json.ok -and $shownScm.Count -eq 28) "ook met 100 meldingen blijven er 28 over en blijft de uitvoer onder de grens ($($big.Chars) tekens, $($shownScm.Count) meldingen)"
    Assert-True ($big.Text.Contains('SCM nog 72 oudere meldingen niet getoond') -and $big.Text.Contains('toestand99') -and -not $big.Text.Contains('toestand71') -and $big.Json.events -eq 100) 'het script toont de NIEUWSTE meldingen en zegt hoeveel oudere het weglaat'

    $longLines = @(1..40 | ForEach-Object { '        LANGE REGEL ' + $_ + ' ' + ('x' * 100) })
    $budget = Invoke-Start -Part 'applocker' -RecordInit @{ ScTrigger = $longLines; ScProtection = $longLines }
    Assert-True ($budget.Chars -lt 4000 -and $budget.Json.ok -and $budget.Json.limited -and $budget.Text.Contains('START uitvoer begrensd: nog ')) "te veel regels: het script zegt dat het er weglaat en de resultaatregel zegt limited; de uitvoer blijft onder de 4096 tekens van Run Command ($($budget.Chars) tekens)"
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

    function Invoke-StartChild {
        param([string] $Work, [string] $Part, [bool] $Clm, [bool] $Real)
        $driver = New-Object System.Collections.Generic.List[string]
        $driver.Add('$ErrorActionPreference = ''Stop''')
        $driver.Add('$RiseStartPart = ''' + $Part + '''')
        $driver.Add('$RiseStartSince = ''''')
        $driver.Add('$RiseStartFirstBoot = ''' + (Join-Path $Work 'bestaat-niet\first-boot.json') + '''')
        if (-not $Real) {
            $driver.Add('$Record = ' + (ConvertTo-Literal -Value (New-StartRecord)))
            $driver.Add($startProviderText)
        }
        if ($Clm) { $driver.Add('$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''') }
        $driver.Add('& ''' + $startScript + '''')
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

    Invoke-ImageTest -Name 'Constrained Language Mode: alle vier de delen draaien met de nepbronnen in een kindproces (Windows PowerShell 5.1) zonder blokkade en geven dezelfde uitvoer als in FullLanguage' -Action {
        $work = New-TestWorkspace
        try {
            foreach ($part in 'scm', 'applocker', 'host', 'boot') {
                $full = Invoke-StartChild -Work $work -Part $part -Clm $false -Real $false
                $clm = Invoke-StartChild -Work $work -Part $part -Clm $true -Real $false
                Assert-Equal 0 $full.ExitCode "deel $part : het kindproces slaagt in FullLanguage ($($full.Stderr) $($full.Stdout))"
                Assert-Equal 0 $clm.ExitCode "deel $part : het kindproces slaagt in Constrained Language Mode ($($clm.Stderr) $($clm.Stdout))"
                Assert-True ($clm.Stdout -notmatch 'Cannot invoke method|supported only on core types|not allowed in this language mode|Cannot convert|ConstrainedLanguage') "deel $part : geen blokkade van Constrained Language Mode in de uitvoer"
                Assert-True ($clm.Stdout -match "(?m)^START begin $part" -and $clm.Stdout -match "(?m)^RISE-START \{""ok"":true,""part"":""$part""") "deel $part : de uitvoer gaat door tot de resultaatregel`n$($clm.Stdout)"
                Assert-Equal $full.Stdout $clm.Stdout "deel $part : dezelfde uitvoer als in FullLanguage"
            }
            $scm = Invoke-StartChild -Work $work -Part 'scm' -Clm $true -Real $false
            Assert-True ($scm.Stdout -match '(?m)^SCM tijd=2026-12-25T02:00:40Z id=7036 bron=dienst toestand=running\r?$') 'in Constrained Language Mode staan de meldingen van de dienstenbeheerder erin'
            $boot = Invoke-StartChild -Work $work -Part 'boot' -Clm $true -Real $false
            Assert-True ($boot.Stdout -match '(?m)^DEGRADATIE tijd=2026-12-25T01:50:51Z id=103 Name=WorstSvc') 'in Constrained Language Mode staan de degradaties erin, op de langste vertraging gekozen'
        }
        finally {
            Remove-TestWorkspace -Path $work
        }
    }

    Invoke-ImageTest -Name 'Read-StartEvidence.ps1 met de echte standaardbronnen (alleen lezen), in FullLanguage en in Constrained Language Mode: elk deel eindigt met een geldige resultaatregel, ook als een bron ontbreekt of niet toegankelijk is' -Action {
        $work = New-TestWorkspace
        try {
            foreach ($clmMode in $false, $true) {
                $mode = $(if ($clmMode) { 'Constrained Language Mode' } else { 'FullLanguage' })
                foreach ($part in 'scm', 'applocker', 'host', 'boot') {
                    $run = Invoke-StartChild -Work $work -Part $part -Clm $clmMode -Real $true
                    Assert-Equal 0 $run.ExitCode "$mode, deel ${part}: het kindproces slaagt ($($run.Stderr) $($run.Stdout))"
                    Assert-True ($run.Stdout -match "(?m)^START begin $part\r?$") "$mode, deel ${part}: de eerste regel"
                    Assert-True ($run.Stdout -match "(?m)^RISE-START \{""ok"":true,""part"":""$part""") "$mode, deel ${part}: een geldige resultaatregel`n$($run.Stdout)"
                    Assert-True ($run.Stdout -notmatch 'Cannot invoke method|supported only on core types|not allowed in this language mode') "$mode, deel ${part}: geen blokkade van de taalmode"
                    Assert-True (@($run.Stdout -split "`r?`n" | Where-Object { $_ -cnotmatch '^[\x20-\x7e]*$' }).Count -eq 0) "$mode, deel ${part}: alleen ASCII"
                    Assert-True ($run.Stdout.Length -lt 3700) "$mode, deel ${part}: past in een Run Command ($($run.Stdout.Length) tekens)"
                    if ($part -eq 'scm') {
                        Assert-True ($run.Stdout -match '(?m)^OPSTART ' -and $run.Stdout -match '(?m)^EERSTESTART niet gelezen \(first-boot\.json bestaat niet\)' -and $run.Stdout -match '(?m)^NAAM bron=dienst ') "$mode : de opstarttijd, de eerste start en de naam van de dienst geven elk een regel"
                    }
                    if ($part -eq 'host') {
                        Assert-True ($run.Stdout -match '(?m)^TIJDZONE ' -and $run.Stdout -match '(?m)^GASTPARAMETERS ') "$mode : de tijdzone en de gastparameters geven elk een regel"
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
