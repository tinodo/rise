Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Read-EnforcementEvidence.ps1: wat de kanarie bij het opstarten (state\enforcement.json en logs\boot-canary.log) en het AppLocker-bewijs van de eerste start (logs\first-boot.log, first-boot.json) zeggen (Run Command, SYSTEM),
# zoals de VM het script draait: Windows PowerShell 5.1, met nepbronnen ($RiseStartProviders), een deel uit het voorvoegsel van de pipeline ($RiseStartPart) en, voor first-boot.json, een nepbron. Er verandert niets aan deze
# machine: het script leest alleen. De gegevens zijn gemaakt: de GUID's en de SID's zijn synthetisch en wat een profielmap of een e-mailadres lijkt, wordt hier opgebouwd, zodat geen bestand in de repository zoiets bevat. De
# pipeline-kant (de sectie met de tabellen) staat in Test-BuildStartEvidence.ps1.

$runcommand = Join-Path (Get-ImageRoot) 'build\runcommand'
$enforcementScript = Join-Path $runcommand 'Read-EnforcementEvidence.ps1'
$windowsPowerShell = Get-Command powershell.exe -ErrorAction SilentlyContinue

$guid = '00000000-0000-0000-0000-000000000811'
$usersRoot = 'C:\' + 'Users\'
$mail = 'jan.jansen' + '@' + 'example.com'
$studentSid = 'S-1-5-21-111-222-333-1006'

$stateOld = '{"schemaVersion":1,"phase":"boot","state":"blocked","bootTime":"2026-12-26T00:15:00Z","startedTime":"2026-12-26T00:15:47Z","time":"2026-12-26T00:22:09Z","attempts":26,"blockedAfterSeconds":414,"repairedBy":"service-restart","ladder":[{"step":"converter-task","ok":true,"after":300,"detail":"aanzetten ok; starten ok"},{"step":"service-restart","ok":true,"after":372,"detail":"sc stop 0; gestopt ja; sc start 0; dienst Running; taak ok"}],"diagnose":"canary n=26 blocked"}'

# De nepbronnen als tekst, zodat dezelfde bronnen ook in een kindproces in Constrained Language Mode draaien. $Record is een hashtable van de test.
$providerText = @'
$RiseStartProviders = @{
    Now = { [datetime] '2026-12-26T00:30:00Z' }
    BootTime = { if ($Record.Failing -contains 'BootTime') { throw 'CIM kapot' }; [datetime] '2026-12-26T00:15:00Z' }
    FirstBootFile = { param($Path) if ($Record.Failing -contains 'FirstBootFile') { throw 'first-boot.json bestaat niet' }; $Record.FirstBoot }
    StateJson = {
        param($Path)
        $Record.Calls = $Record.Calls + ('StateJson ' + ($Path -split '\\')[-1])
        if ($Record.Failing -contains 'StateJson') { throw 'het bestand bestaat niet' }
        $Record.StateText | ConvertFrom-Json
    }
    FileInfo = {
        param($Path)
        $leaf = ($Path -split '\\')[-1]
        if ($Record.Failing -contains ('FileInfo:' + $leaf)) { throw 'het bestand bestaat niet' }
        $found = $Record.Files[$leaf]
        if ($null -eq $found) { throw 'het bestand bestaat niet' }
        @{ Length = $found.Length; Time = [datetime] $found.Time }
    }
    LogLines = {
        param($Path)
        $leaf = ($Path -split '\\')[-1]
        $Record.Calls = $Record.Calls + ('LogLines ' + $leaf)
        if ($Record.Failing -contains ('LogLines:' + $leaf)) { throw 'het bestand bestaat niet' }
        if ($leaf -eq 'boot-canary.log') { return @($Record.CanaryLog) }
        @($Record.FirstBootLog)
    }
}
'@

function New-EnforcementRecord {
    $canary = @(
        '2026-12-26T00:15:47Z [INFO] kanarie: elke 20 seconden cmd.exe /c exit 42 als de student'
        '2026-12-26T00:16:10Z [INFO] de launcher is bruikbaar: helper'
        '2026-12-26T00:16:20Z [ATT] canary n=1 allowed sb=80 sa=500 svc=Running s=ok r=42 t=80 allowed Running'
        '2026-12-26T00:20:10Z [WARN] geen blokkade na 4 minuten; de herstelladder: converter-task, service-restart, gpupdate'
        '2026-12-26T00:20:20Z [INFO] herstelstap converter-task: ok (aanzetten ok; starten ok)'
        '2026-12-26T00:22:09Z [ATT] canary n=26 blocked sb=414 sa=800 svc=Running s=1260 r=- t=414 blocked Running'
        '2026-12-26T00:22:10Z [ERROR] iets mislukte')
    $firstBoot = @(
        '2026-12-25T23:55:00Z [INFO] eerste start, poging 1'
        '2026-12-25T23:55:10Z [INFO] profiel abc vastgelegd'
        '2026-12-25T23:58:00Z [INFO] applocker: bewijs van de omzetting sinds 2026-12-25T23:57:00Z'
        '2026-12-25T23:58:01Z [INFO] applocker: momentopname begin (+1 s na het begin van de stap)'
        '2026-12-25T23:58:01Z [INFO] applocker:   dienst: AppIDSvc Running/Automatic, proces 1234 gestart +0 s; stuurprogramma appid Running'
        '2026-12-25T23:58:01Z [INFO] applocker:   Srp\Gp: geen waarden; RuleCount 0'
        '2026-12-25T23:58:30Z [WARN] applocker: geen omzetting na 25 seconden; de herstelladder: converter-task, service-restart, gpupdate'
        '2026-12-25T23:58:35Z [INFO] applocker: stap converter-task: ok (aanzetten ok; starten ok)'
        '2026-12-25T23:59:10Z [INFO] applocker: bewijs geleverd: repaired-converter-task na 70 seconden (omgezet via Exe.AppLocker +40 s)'
        '2026-12-25T23:59:20Z [INFO] eerste start geslaagd; pas na de herstart actief: x')
    return @{
        Calls = @()
        Failing = @()
        StateText = $stateOld
        FirstBoot = @{ Started = '2026-12-25T23:55:00Z'; Finished = '2026-12-25T23:59:20Z'; BootTime = '2026-12-25T23:54:00Z'; Apply = '2026-12-25T23:57:00Z'; Previous = '2026-12-25T23:56:00Z'
            Steps = @(@{ Name = 'join'; Status = 'success'; Code = 'joined'; Time = '2026-12-25T23:55:30Z' }, @{ Name = 'apply-profile'; Status = 'success'; Code = 'applied'; Time = '2026-12-25T23:57:00Z' }, @{ Name = 'applocker-proof'; Status = 'success'; Code = 'repaired-converter-task'; Time = '2026-12-25T23:59:10Z' }) }
        Files = @{ 'enforcement.json' = @{ Length = '612'; Time = '2026-12-26T00:22:09Z' }; 'boot-canary.log' = @{ Length = '4096'; Time = '2026-12-26T00:22:10Z' }; 'first-boot.log' = @{ Length = '22000'; Time = '2026-12-25T23:59:20Z' } }
        CanaryLog = $canary
        FirstBootLog = $firstBoot
    }
}

function New-EnforcementProvider {
    $block = [scriptblock]::Create($providerText + "`n`$RiseStartProviders")
    return (& $block)
}

# Draait Read-EnforcementEvidence.ps1 met nepbronnen. Geeft de uitvoerregels, de tekst, de JSON van de resultaatregel en het Record van de bronnen.
function Invoke-Enforcement {
    param([string] $Part = 'enforcement', [hashtable] $RecordInit = @{}, [string] $FirstBoot = 'C:\RISE-test\bestaat-niet\first-boot.json')
    $Record = New-EnforcementRecord
    foreach ($key in $RecordInit.Keys) { $Record[$key] = $RecordInit[$key] }
    $RiseStartPart = $Part
    $RiseStartSince = ''
    $RiseStartFirstBoot = $FirstBoot
    $RiseStartProviders = New-EnforcementProvider
    $output = @(& $enforcementScript)
    $last = [string] $output[$output.Count - 1]
    $json = $null
    if ($last -match '^RISE-START (\{.*\})$') { $json = $Matches[1] | ConvertFrom-Json }
    $chars = 0
    foreach ($line in $output) { $chars += ([string] $line).Length + 1 }
    return [pscustomobject]@{ Output = $output; Text = ($output -join "`n"); Last = $last; Json = $json; Record = $Record; Chars = $chars }
}

Invoke-ImageTest -Name 'Read-EnforcementEvidence.ps1: alleen ASCII, LF, geen regel met @ of -, geen constructie die Constrained Language Mode blokkeert, niets dat de VM verandert en een scripttekst die ruim onder de grens van Run Command blijft' -Action {
    $name = Split-Path -Leaf $enforcementScript
    $bytes = [IO.File]::ReadAllBytes($enforcementScript)
    Assert-Equal 0 @($bytes | Where-Object { $_ -gt 127 }).Count "$name bevat alleen ASCII"
    Assert-Equal 0 @($bytes | Where-Object { $_ -eq 13 }).Count "$name heeft LF als regeleinde"
    Assert-Equal 0 @(Get-Content -LiteralPath $enforcementScript | Where-Object { $_ -match '^[@-]' }).Count "$name heeft geen regel die met @ of - begint (az --scripts @bestand)"
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($enforcementScript, [ref] $tokens, [ref] $errors)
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
    $source = (@(Get-Content -LiteralPath $enforcementScript | Where-Object { $_ -notmatch '^\s*#' }) -join "`n")
    Assert-True ($source -notmatch 'New-Object|Add-Type|\.PSObject|Generic\.List|\[math\]|\[pscustomobject\]|\[array\]|Reverse\(|ToXml\(') "$name gebruikt geen New-Object, Add-Type, PSObject, generieke lijsten, [math], [pscustomobject], [array] of ToXml()"
    Assert-True ((@(Get-Content -LiteralPath $enforcementScript | Select-Object -First 3) -join ' ') -match '^# ') "$name begint met een toelichting"
    Assert-True ($source -cnotmatch 'Set-AppLocker|Set-Service|Set-NetFirewall|Set-ItemProperty|Remove-|Unregister-|Register-|Stop-|Restart-|Start-|Out-File|Add-Content|Set-Content|New-Item|Clear-|Invoke-Expression|Invoke-WebRequest|Invoke-RestMethod|CiTool|\.exe') "$name verandert niets op de VM en start niets: geen Set-, Remove-, Register-, Unregister-, Stop-, Restart-, Start-, New-Item of schrijfcmdlet en geen native opdracht (.exe)"
    Assert-True ($source -match 'Get-Member -InputObject \$Object -MemberType NoteProperty' -and $source -match 'Get-Content -LiteralPath') 'de velden van de staat worden met Get-Member gelezen (zonder .PSObject) en de bestanden met Get-Content'
    Assert-True ($source.Length -lt 36000) "de scripttekst zonder commentaar blijft ruim onder de ongeveer 40 KB van een Run Command ($($source.Length) tekens)"
}

Invoke-ImageTest -Name 'Read-EnforcementEvidence.ps1 deel enforcement: de referentietijden, elk veld van de staat in de volgorde van het schema, de ladder als een regel per element, de metadata van de bestanden en de stappen van first-boot.json' -Action {
    $run = Invoke-Enforcement -Part 'enforcement'
    Assert-True ($null -ne $run.Json -and $run.Json.ok -and $run.Json.part -eq 'enforcement' -and $run.Json.fields -eq 10 -and $run.Json.items -eq 2 -and $run.Json.files -eq 3 -and $run.Json.steps -eq 3 -and -not $run.Json.limited) "de resultaatregel`n$($run.Last)"
    foreach ($needle in @(
            'START begin enforcement',
            'TIJD nu=2026-12-26T00:30:00Z',
            'OPSTART tijd=2026-12-26T00:15:00Z',
            'EERSTESTART begon=2026-12-25T23:55:00Z klaar=2026-12-25T23:59:20Z apply=2026-12-25T23:57:00Z vorige=2026-12-25T23:56:00Z opstart=2026-12-25T23:54:00Z',
            'STAAT schemaVersion=1',
            'STAAT phase=boot',
            'STAAT state=blocked',
            'STAAT bootTime=2026-12-26T00:15:00Z',
            'STAAT startedTime=2026-12-26T00:15:47Z',
            'STAAT time=2026-12-26T00:22:09Z',
            'STAAT attempts=26',
            'STAAT blockedAfterSeconds=414',
            'STAAT repairedBy=service-restart',
            'STAAT diagnose=canary n=26 blocked',
            'LIJST ladder 1 step=converter-task ok=true after=300 detail=aanzetten_ok;_starten_ok',
            'LIJST ladder 2 step=service-restart ok=true after=372 detail=sc_stop_0;_gestopt_ja;_sc_start_0;_dienst_Running;_taak_ok',
            'BESTAND naam=enforcement.json map=state grootte=612 tijd=2026-12-26T00:22:09Z',
            'BESTAND naam=boot-canary.log map=logs grootte=4096 tijd=2026-12-26T00:22:10Z',
            'BESTAND naam=first-boot.log map=logs grootte=22000 tijd=2026-12-25T23:59:20Z',
            'EERSTESTAP naam=join status=success code=joined tijd=2026-12-25T23:55:30Z',
            'EERSTESTAP naam=apply-profile status=success code=applied tijd=2026-12-25T23:57:00Z',
            'EERSTESTAP naam=applocker-proof status=success code=repaired-converter-task tijd=2026-12-25T23:59:10Z',
            'RISE-START {"ok":true,"part":"enforcement","fields":10,"files":3,"items":2,"steps":3,"limited":false}')) {
        Assert-True ($run.Text.Contains($needle)) "in de uitvoer: $needle`n$($run.Text)"
    }
    $order = @($run.Output | Where-Object { ([string] $_).StartsWith('STAAT ') } | ForEach-Object { ([string] $_).Substring(6).Split('=')[0] })
    Assert-Equal 'schemaVersion,phase,state,bootTime,startedTime,time,attempts,blockedAfterSeconds,repairedBy,diagnose' ($order -join ',') 'de velden staan in de volgorde van het schema'
    Assert-True ($run.Text.IndexOf('STAAT diagnose=') -lt $run.Text.IndexOf('LIJST ladder 1')) 'de ladder komt na de gewone velden, zodat een lange ladder geen veld verdringt'
    Assert-True ($run.Chars -lt 3700) "de uitvoer past in een Run Command ($($run.Chars) tekens)"
    Assert-True (@($run.Output | Where-Object { ([string] $_) -cnotmatch '^[\x20-\x7e]*$' }).Count -eq 0) 'alleen ASCII'
    $calls = $run.Record.Calls -join "`n"
    Assert-True ($calls.Contains('StateJson enforcement.json')) 'de staat komt uit enforcement.json'
    Assert-True (-not $calls.Contains('LogLines')) 'het deel leest de logboeken niet'
}

Invoke-ImageTest -Name 'Read-EnforcementEvidence.ps1 deel enforcement: een ander formaat van enforcement.json (een nieuw veld, null, een lege tekst, een lege ladder, een geneste waarde, een lijst van tekst, een lijst van andere objecten) breekt niets: elk veld staat erin' -Action {
    $stateNew = '{"schemaVersion":2,"phase":"boot","state":"blocked","bootTime":"2026-12-26T00:15:00Z","startedTime":"2026-12-26T00:15:47Z","time":"2026-12-26T00:16:00Z","attempts":3,"blockedAfterSeconds":61,"repairedBy":null,"ladder":[],"diagnose":"","filesFresh":true,"proof":{"via":"files","seconds":12,"detail":{"deep":1}},"tags":["a","b"],"freshness":[{"file":"Exe.AppLocker","ageSeconds":12,"verdict":"fresh"},{"file":"Dll.AppLocker","ageSeconds":13,"verdict":"fresh"}],"volgorde":3,"zzz":"laatste"}'
    $run = Invoke-Enforcement -Part 'enforcement' -RecordInit @{ StateText = $stateNew }
    Assert-True ($run.Json.ok -and $run.Json.fields -eq 18 -and $run.Json.items -eq 2) "de resultaatregel`n$($run.Last)"
    foreach ($needle in @(
            'STAAT schemaVersion=2',
            'STAAT repairedBy=null',
            'STAAT diagnose=(leeg)',
            'STAAT ladder=(lege lijst)',
            'STAAT filesFresh=true',
            'STAAT proof.via=files',
            'STAAT proof.seconds=12',
            'STAAT proof.detail=(object)',
            'STAAT tags=a,b',
            'LIJST freshness 1 ageSeconds=12 file=Exe.AppLocker verdict=fresh',
            'LIJST freshness 2 ageSeconds=13 file=Dll.AppLocker verdict=fresh',
            'STAAT volgorde=3',
            'STAAT zzz=laatste')) {
        Assert-True ($run.Text.Contains($needle)) "in de uitvoer: $needle`n$($run.Text)"
    }
    $order = @($run.Output | Where-Object { ([string] $_).StartsWith('STAAT ') } | ForEach-Object { ([string] $_).Substring(6).Split('=')[0] })
    Assert-Equal 'schemaVersion,phase,state,bootTime,startedTime,time,attempts,blockedAfterSeconds,repairedBy,diagnose,ladder,filesFresh,proof.detail,proof.seconds,proof.via,tags,volgorde,zzz' ($order -join ',') 'de genoemde velden eerst, daarna de overige op alfabet (een lijst van objecten staat als LIJST-regels)'
}

Invoke-ImageTest -Name 'Read-EnforcementEvidence.ps1 deel enforcement: elke bron die faalt breekt niets af en geeft een regel met de reden; een bestand dat geen object is of leeg is, staat als niet gelezen' -Action {
    $cases = @(
        @{ Fail = 'BootTime'; Needle = 'OPSTART niet gelezen (CIM kapot)' }
        @{ Fail = 'FirstBootFile'; Needle = 'EERSTESTART niet gelezen (first-boot.json bestaat niet)' }
        @{ Fail = 'StateJson'; Needle = 'STAAT niet gelezen (het bestand bestaat niet)' }
        @{ Fail = 'FileInfo:enforcement.json'; Needle = 'BESTAND naam=enforcement.json map=state niet gelezen (het bestand bestaat niet)' }
        @{ Fail = 'FileInfo:boot-canary.log'; Needle = 'BESTAND naam=boot-canary.log map=logs niet gelezen (het bestand bestaat niet)' }
    )
    foreach ($case in $cases) {
        $run = Invoke-Enforcement -Part 'enforcement' -RecordInit @{ Failing = @($case.Fail) }
        Assert-True ($run.Text.Contains($case.Needle)) "bron $($case.Fail): $($case.Needle)`n$($run.Text)"
        Assert-True ($run.Json.ok -and $run.Json.part -eq 'enforcement') "bron $($case.Fail): de resultaatregel blijft geldig`n$($run.Last)"
    }
    $noSteps = Invoke-Enforcement -Part 'enforcement' -RecordInit @{ Failing = @('FirstBootFile') }
    Assert-True ($noSteps.Json.steps -eq 0 -and -not $noSteps.Text.Contains('EERSTESTAP ')) 'zonder first-boot.json geen stappen'
    $array = Invoke-Enforcement -Part 'enforcement' -RecordInit @{ StateText = '[1,2]' }
    Assert-True ($array.Json.ok -and $array.Json.fields -eq 0 -and $array.Text.Contains('STAAT niet gelezen (het bestand is geen JSON-object)')) "een JSON-lijst is geen staat`n$($array.Text)"
    $empty = Invoke-Enforcement -Part 'enforcement' -RecordInit @{ StateText = '' }
    Assert-True ($empty.Json.ok -and $empty.Text.Contains('STAAT niet gelezen (')) 'een lege tekst geeft een regel met de reden (de bron gooit)'
    $many = @(@{ Name = 's1'; Status = 'success'; Code = 'x'; Time = '2026-12-25T23:55:30Z' }) * 20
    $long = Invoke-Enforcement -Part 'enforcement' -RecordInit @{ FirstBoot = @{ Started = '2026-12-25T23:55:00Z'; Finished = ''; BootTime = ''; Apply = ''; Previous = ''; Steps = $many } }
    Assert-True ($long.Text.Contains('EERSTESTAP nog 6 stappen niet getoond') -and $long.Json.steps -eq 20 -and @($long.Output | Where-Object { ([string] $_).StartsWith('EERSTESTAP naam=') }).Count -eq 14) 'hoogstens 14 stappen, met hoeveel er niet staan'
}

Invoke-ImageTest -Name 'Read-EnforcementEvidence.ps1 deel enforcement: een staat met veel velden en een lange ladder past in een Run Command, met een melding dat er regels wegvielen' -Action {
    $items = @(1..8 | ForEach-Object { '{"step":"stap-' + $_ + '","ok":false,"after":' + (100 * $_) + ',"detail":"' + ('d' * 160) + '"}' }) -join ','
    $fields = @(1..40 | ForEach-Object { '"veld' + $_ + '":"' + ('w' * 60) + '"' }) -join ','
    $text = '{"schemaVersion":1,"state":"never","ladder":[' + $items + '],' + $fields + '}'
    $run = Invoke-Enforcement -Part 'enforcement' -RecordInit @{ StateText = $text }
    Assert-True ($run.Json.ok -and $run.Json.limited -and $run.Text.Contains('START uitvoer begrensd: nog ')) "te veel regels: het script zegt dat het er weglaat en de resultaatregel zegt limited`n$($run.Last)"
    Assert-True ($run.Chars -lt 4000) "de uitvoer blijft onder de 4096 tekens van Run Command ($($run.Chars) tekens)"
    Assert-True ($run.Text.Contains('STAAT state=never') -and $run.Text.Contains('LIJST ladder 1 step=stap-1')) 'de belangrijkste regels staan er wel'
}

Invoke-ImageTest -Name 'Read-EnforcementEvidence.ps1 deel canary-log: de laatste 60 regels met tijd, het niveau alleen bij WARN en ERROR, een regel zonder tijd, en bij te weinig ruimte de nieuwste regels met het aantal weggelaten' -Action {
    $run = Invoke-Enforcement -Part 'canary-log'
    Assert-True ($run.Json.ok -and $run.Json.part -eq 'canary-log' -and $run.Json.lines -eq 7 -and $run.Json.shown -eq 7 -and -not $run.Json.limited) "de resultaatregel`n$($run.Last)"
    foreach ($needle in @(
            'START begin canary-log',
            'KANARIELOG regels=7 getoond=7 weggelaten=0 (de nieuwste regels van de laatste 60)',
            'L 2026-12-26T00:15:47Z kanarie: elke 20 seconden cmd.exe /c exit 42 als de student',
            'L 2026-12-26T00:16:20Z canary n=1 allowed sb=80 sa=500 svc=Running s=ok r=42 t=80 allowed Running',
            'L 2026-12-26T00:20:10Z [WARN] geen blokkade na 4 minuten; de herstelladder: converter-task, service-restart, gpupdate',
            'L 2026-12-26T00:22:09Z canary n=26 blocked sb=414 sa=800 svc=Running s=1260 r=- t=414 blocked Running',
            'L 2026-12-26T00:22:10Z [ERROR] iets mislukte')) {
        Assert-True ($run.Text.Contains($needle)) "in de uitvoer: $needle`n$($run.Text)"
    }
    $times = @($run.Output | Where-Object { ([string] $_).StartsWith('L ') } | ForEach-Object { ([string] $_).Substring(2, 20) })
    Assert-Equal (@($times | Sort-Object) -join ',') ($times -join ',') 'de regels staan op volgorde van de tijd'

    $plain = Invoke-Enforcement -Part 'canary-log' -RecordInit @{ CanaryLog = @('een regel zonder tijd', '', '2026-12-26T00:22:09.1234567Z [INFO] met fracties') }
    Assert-True ($plain.Text.Contains('L - een regel zonder tijd') -and $plain.Text.Contains('L 2026-12-26T00:22:09Z met fracties') -and $plain.Json.lines -eq 2) 'een regel zonder tijd krijgt een streepje, fracties van seconden vallen weg en lege regels tellen niet'

    # Meer dan 60 regels: de laatste 60; en met lange regels alleen de nieuwste die in het budget passen.
    $eighty = @(1..80 | ForEach-Object { '2026-12-26T00:{0:D2}:00Z [ATT] canary n={1} allowed' -f ($_ % 60), $_ })
    $window = Invoke-Enforcement -Part 'canary-log' -RecordInit @{ CanaryLog = $eighty }
    Assert-True ($window.Json.lines -eq 80 -and $window.Json.shown -eq 60 -and $window.Text.Contains('KANARIELOG regels=80 getoond=60 weggelaten=20') -and $window.Text.Contains('canary n=80 allowed') -and $window.Text.Contains('canary n=21 allowed') -and -not $window.Text.Contains('canary n=20 allowed')) 'meer dan 60 regels: de laatste 60'
    $longLines = @(1..60 | ForEach-Object { '2026-12-26T00:{0:D2}:00Z [INFO] regel {1} {2}' -f ($_ % 60), $_, ('x' * 200) })
    $budget = Invoke-Enforcement -Part 'canary-log' -RecordInit @{ CanaryLog = $longLines }
    Assert-True ($budget.Json.ok -and $budget.Json.shown -lt 60 -and $budget.Json.shown -gt 10 -and $budget.Chars -lt 3700 -and $budget.Text.Contains(' regel 60 ') -and -not $budget.Text.Contains(' regel 1 x')) "te weinig ruimte: de nieuwste regels blijven, de oudste vallen weg ($($budget.Json.shown) van 60 regels, $($budget.Chars) tekens)"
    Assert-True ($budget.Text.Contains('weggelaten=' + (60 - [int] $budget.Json.shown))) 'de kop zegt hoeveel er weggelaten zijn'

    foreach ($case in @(
            @{ Init = @{ Failing = @('LogLines:boot-canary.log') }; Needle = 'KANARIELOG niet gelezen (het bestand bestaat niet)' }
            @{ Init = @{ CanaryLog = @() }; Needle = 'KANARIELOG het logboek is leeg' })) {
        $failed = Invoke-Enforcement -Part 'canary-log' -RecordInit $case.Init
        Assert-True ($failed.Text.Contains($case.Needle) -and $failed.Json.ok -and $failed.Json.lines -eq 0) "$($case.Needle)`n$($failed.Text)"
    }
}

Invoke-ImageTest -Name 'Read-EnforcementEvidence.ps1 deel first-boot-log: de regels over AppLocker en stap 4b op volgorde van de tijd; de conclusies en de stappen gaan voor de momentopnamen als er te veel regels zijn' -Action {
    $run = Invoke-Enforcement -Part 'first-boot-log'
    Assert-True ($run.Json.ok -and $run.Json.part -eq 'first-boot-log' -and $run.Json.lines -eq 10 -and $run.Json.matched -eq 9 -and $run.Json.shown -eq 9 -and -not $run.Json.limited) "de resultaatregel`n$($run.Last)"
    foreach ($needle in @(
            'START begin first-boot-log',
            'EERSTESTARTLOG regels=10 kandidaten=9 getoond=9 weggelaten=0 (de conclusies en de stappen eerst)',
            'L 2026-12-25T23:55:00Z eerste start, poging 1',
            'L 2026-12-25T23:58:00Z applocker: bewijs van de omzetting sinds 2026-12-25T23:57:00Z',
            'L 2026-12-25T23:58:01Z applocker: momentopname begin (+1 s na het begin van de stap)',
            'L 2026-12-25T23:58:30Z [WARN] applocker: geen omzetting na 25 seconden; de herstelladder: converter-task, service-restart, gpupdate',
            'L 2026-12-25T23:58:35Z applocker: stap converter-task: ok (aanzetten ok; starten ok)',
            'L 2026-12-25T23:59:10Z applocker: bewijs geleverd: repaired-converter-task na 70 seconden (omgezet via Exe.AppLocker +40 s)',
            'L 2026-12-25T23:59:20Z eerste start geslaagd; pas na de herstart actief: x')) {
        Assert-True ($run.Text.Contains($needle)) "in de uitvoer: $needle`n$($run.Text)"
    }
    Assert-True (-not $run.Text.Contains('profiel abc vastgelegd')) 'een regel die er niet over gaat, staat er niet'
    $times = @($run.Output | Where-Object { ([string] $_).StartsWith('L ') } | ForEach-Object { ([string] $_).Substring(2, 20) })
    Assert-Equal (@($times | Sort-Object) -join ',') ($times -join ',') 'de regels staan op volgorde van de tijd'

    # Het logboek van een trage VM: veel momentopnamen (elk met tien regels) en een paar conclusies. De conclusies en de stappen staan er altijd.
    $big = @('2026-12-25T23:55:00Z [INFO] eerste start, poging 1')
    for ($i = 0; $i -lt 40; $i++) {
        $stamp = '2026-12-25T23:58:{0:D2}Z' -f ($i % 60)
        $big += ($stamp + ' [INFO] applocker: momentopname stap' + $i + ' (+1 s na het begin van de stap)')
        foreach ($detail in 'dienst: AppIDSvc Running/Automatic, proces 1234 gestart +0 s', 'meldingen 7036 van Application Identity: geen', 'AppLocker 8001 (omgezet): geen; 8000 (niet omgezet): geen', 'omgezette bestanden: Exe.AppLocker 123 B +12 s ; Dll.AppLocker 99 B +12 s', 'taak PolicyConverter: Ready, laatste run onbekend, resultaat 0', 'Srp\Gp: geen waarden; RuleCount 0', 'SrpV2: Exe 1 5 12 ; Dll 1 4 9', 'Registry.pol (machine): 2048 B, gewijzigd +1 s, 12 regels', 'gpt.ini (machine): versie 5, 2 extensies') {
            $big += ($stamp + ' [INFO] applocker:   ' + $detail)
        }
    }
    $big += '2026-12-25T23:59:30Z [WARN] applocker: geen omzetting na 25 seconden; de herstelladder: converter-task, service-restart, gpupdate'
    $big += '2026-12-25T23:59:35Z [INFO] applocker: stap converter-task: ok (aanzetten ok; starten ok)'
    $big += '2026-12-25T23:59:50Z [INFO] applocker: stap service-restart: ok (sc stop 0; gestopt ja)'
    $big += '2026-12-25T23:59:59Z [INFO] applocker: bewijs geleverd: repaired-service-restart na 120 seconden (omgezet via 8001 +100 s)'
    $busy = Invoke-Enforcement -Part 'first-boot-log' -RecordInit @{ FirstBootLog = $big }
    Assert-True ($busy.Json.ok -and $busy.Json.lines -eq $big.Count -and $busy.Json.matched -eq $big.Count -and $busy.Json.shown -lt $busy.Json.matched -and $busy.Chars -lt 3700) "te veel regels: een deel past ($($busy.Json.shown) van $($busy.Json.matched), $($busy.Chars) tekens)"
    foreach ($needle in @('applocker: geen omzetting na 25 seconden', 'applocker: stap converter-task: ok', 'applocker: stap service-restart: ok', 'applocker: bewijs geleverd: repaired-service-restart na 120 seconden (omgezet via 8001 +100 s)', 'eerste start, poging 1')) {
        Assert-True ($busy.Text.Contains($needle)) "de conclusies en de stappen staan er altijd: $needle"
    }
    $busyTimes = @($busy.Output | Where-Object { ([string] $_).StartsWith('L ') } | ForEach-Object { ([string] $_).Substring(2, 20) })
    Assert-Equal (@($busyTimes | Sort-Object) -join ',') ($busyTimes -join ',') 'ook dan op volgorde van de tijd'
    Assert-True ($busy.Text.Contains('weggelaten=' + ([int] $busy.Json.matched - [int] $busy.Json.shown))) 'de kop zegt hoeveel er weggelaten zijn'

    # Een ander formaat van het bewijs (de bestanden in plaats van een 8001) wordt gewoon getoond.
    $newFormat = Invoke-Enforcement -Part 'first-boot-log' -RecordInit @{ FirstBootLog = @('2026-12-25T23:58:10Z [INFO] applocker: bewijs: bestanden vers (Exe.AppLocker +4 s na het begin van stap 4)', '2026-12-25T23:58:11Z [INFO] iets anders') }
    Assert-True ($newFormat.Text.Contains('L 2026-12-25T23:58:10Z applocker: bewijs: bestanden vers (Exe.AppLocker +4 s na het begin van stap 4)') -and $newFormat.Json.matched -eq 1) 'een andere tekst van het bewijs staat er ook'

    foreach ($case in @(
            @{ Init = @{ Failing = @('LogLines:first-boot.log') }; Needle = 'EERSTESTARTLOG niet gelezen (het bestand bestaat niet)' }
            @{ Init = @{ FirstBootLog = @('geen belangrijke regel', 'nog een regel') }; Needle = 'EERSTESTARTLOG regels=2 geen regel over AppLocker of het bewijs' })) {
        $failed = Invoke-Enforcement -Part 'first-boot-log' -RecordInit $case.Init
        Assert-True ($failed.Text.Contains($case.Needle) -and $failed.Json.ok) "$($case.Needle)`n$($failed.Text)"
    }
}

Invoke-ImageTest -Name 'Read-EnforcementEvidence.ps1: wat een GUID, een SID, een profielmap, een e-mailadres of een computernaam lijkt, wordt gemaskeerd in de staat en in de logboeken, en een onbekend deel geeft een regel en een geldige resultaatregel' -Action {
    $dirty = $usersRoot + 'jan.jansen\x ' + $mail + ' {' + $guid + '} ' + $studentSid
    $state = '{"state":"blocked","diagnose":' + (ConvertTo-Json -InputObject $dirty) + ',"ladder":[{"step":"x","ok":true,"after":1,"detail":' + (ConvertTo-Json -InputObject $dirty) + '}]}'
    $run = Invoke-Enforcement -Part 'enforcement' -RecordInit @{ StateText = $state }
    Assert-True ($run.Text -notmatch [regex]::Escape($guid) -and $run.Text -notmatch 'S-1-5-21-111' -and $run.Text -notmatch 'jan\.jansen' -and $run.Text -notmatch 'example\.com') "niets lekt in de staat`n$($run.Text)"
    Assert-True ($run.Text -match ('STAAT diagnose=' + [regex]::Escape($usersRoot) + '<user>\\x <upn> <id> S-1-<sid>')) "de maskers staan erin`n$($run.Text)"
    $logLine = '2026-12-26T00:22:09Z [INFO] ' + $dirty
    $canary = Invoke-Enforcement -Part 'canary-log' -RecordInit @{ CanaryLog = @($logLine) }
    $first = Invoke-Enforcement -Part 'first-boot-log' -RecordInit @{ FirstBootLog = @(('2026-12-25T23:58:10Z [INFO] applocker: ' + $dirty)) }
    foreach ($item in $canary, $first) {
        Assert-True ($item.Text -notmatch [regex]::Escape($guid) -and $item.Text -notmatch 'S-1-5-21-111' -and $item.Text -notmatch 'jan\.jansen' -and $item.Text -notmatch 'example\.com') "niets lekt in een logboek`n$($item.Text)"
    }
    $unknown = Invoke-Enforcement -Part 'onbekend'
    Assert-True ($unknown.Text.Contains('START onbekend deel: onbekend') -and $unknown.Json.part -eq 'unknown' -and $unknown.Json.ok) 'een onbekend deel geeft een regel en een geldige resultaatregel'
}

if ($null -ne $windowsPowerShell) {
    # Een waarde als letterlijke tekst voor het kindproces (zo draait alles ook in Constrained Language Mode): hashtables, lijsten, tekst, getallen en true of false.
    function ConvertTo-Literal {
        param($Value)
        if ($null -eq $Value) { return '$null' }
        if ($Value -is [hashtable]) { return ('@{ ' + ((@($Value.Keys | ForEach-Object { "'" + ([string] $_).Replace("'", "''") + "' = " + (ConvertTo-Literal -Value $Value[$_] ) })) -join '; ') + ' }') }
        if ($Value -is [array]) { return ('@(' + ((@($Value | ForEach-Object { ConvertTo-Literal -Value $_ })) -join ', ') + ')') }
        if ($Value -is [bool]) { return $(if ($Value) { '$true' } else { '$false' }) }
        if ($Value -is [int] -or $Value -is [long]) { return [string] $Value }
        return ("'" + ([string] $Value).Replace("'", "''") + "'")
    }

    function Invoke-EnforcementChild {
        param([string] $Work, [string] $Part, [bool] $Clm, [bool] $Real)
        $driver = New-Object System.Collections.Generic.List[string]
        $driver.Add('$ErrorActionPreference = ''Stop''')
        $driver.Add('$RiseStartPart = ''' + $Part + '''')
        $driver.Add('$RiseStartSince = ''''')
        $driver.Add('$RiseStartFirstBoot = ''' + (Join-Path $Work 'bestaat-niet\first-boot.json') + '''')
        if (-not $Real) {
            $driver.Add('$Record = ' + (ConvertTo-Literal -Value (New-EnforcementRecord)))
            $driver.Add($providerText)
        }
        if ($Clm) { $driver.Add('$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''') }
        $driver.Add('& ''' + $enforcementScript + '''')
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

    Invoke-ImageTest -Name 'Constrained Language Mode: alle drie de delen draaien met de nepbronnen in een kindproces (Windows PowerShell 5.1) zonder blokkade en geven dezelfde uitvoer als in FullLanguage' -Action {
        $work = New-TestWorkspace
        try {
            foreach ($part in 'enforcement', 'canary-log', 'first-boot-log') {
                $full = Invoke-EnforcementChild -Work $work -Part $part -Clm $false -Real $false
                $clm = Invoke-EnforcementChild -Work $work -Part $part -Clm $true -Real $false
                Assert-Equal 0 $full.ExitCode "deel $part : het kindproces slaagt in FullLanguage ($($full.Stderr) $($full.Stdout))"
                Assert-Equal 0 $clm.ExitCode "deel $part : het kindproces slaagt in Constrained Language Mode ($($clm.Stderr) $($clm.Stdout))"
                Assert-True ($clm.Stdout -notmatch 'Cannot invoke method|supported only on core types|not allowed in this language mode|Cannot convert|ConstrainedLanguage') "deel $part : geen blokkade van Constrained Language Mode in de uitvoer"
                Assert-True ($clm.Stdout -match "(?m)^START begin $part" -and $clm.Stdout -match "(?m)^RISE-START \{""ok"":true,""part"":""$part""") "deel $part : de uitvoer gaat door tot de resultaatregel`n$($clm.Stdout)"
                Assert-Equal $full.Stdout $clm.Stdout "deel $part : dezelfde uitvoer als in FullLanguage"
            }
            $state = Invoke-EnforcementChild -Work $work -Part 'enforcement' -Clm $true -Real $false
            Assert-True ($state.Stdout -match '(?m)^STAAT blockedAfterSeconds=414\r?$' -and $state.Stdout -match '(?m)^LIJST ladder 2 step=service-restart ok=true after=372 ') 'in Constrained Language Mode staan de velden en de ladder erin'
        }
        finally {
            Remove-TestWorkspace -Path $work
        }
    }

    Invoke-ImageTest -Name 'Read-EnforcementEvidence.ps1 met de echte standaardbronnen (alleen lezen), in FullLanguage en in Constrained Language Mode: elk deel eindigt met een geldige resultaatregel, ook als de bestanden ontbreken' -Action {
        $work = New-TestWorkspace
        try {
            foreach ($clmMode in $false, $true) {
                $mode = $(if ($clmMode) { 'Constrained Language Mode' } else { 'FullLanguage' })
                foreach ($part in 'enforcement', 'canary-log', 'first-boot-log') {
                    $run = Invoke-EnforcementChild -Work $work -Part $part -Clm $clmMode -Real $true
                    Assert-Equal 0 $run.ExitCode "$mode, deel ${part}: het kindproces slaagt ($($run.Stderr) $($run.Stdout))"
                    Assert-True ($run.Stdout -match "(?m)^START begin $part\r?$") "$mode, deel ${part}: de eerste regel"
                    Assert-True ($run.Stdout -match "(?m)^RISE-START \{""ok"":true,""part"":""$part""") "$mode, deel ${part}: een geldige resultaatregel`n$($run.Stdout)"
                    Assert-True ($run.Stdout -notmatch 'Cannot invoke method|supported only on core types|not allowed in this language mode') "$mode, deel ${part}: geen blokkade van de taalmode"
                    Assert-True (@($run.Stdout -split "`r?`n" | Where-Object { $_ -cnotmatch '^[\x20-\x7e]*$' }).Count -eq 0) "$mode, deel ${part}: alleen ASCII"
                    Assert-True ($run.Stdout.Length -lt 3700) "$mode, deel ${part}: past in een Run Command ($($run.Stdout.Length) tekens)"
                }
            }
        }
        finally {
            Remove-TestWorkspace -Path $work
        }
    }
}
else {
    "SKIP: powershell.exe (Windows PowerShell 5.1) ontbreekt; de tests in een kindproces en in Constrained Language Mode zijn niet gedraaid." | Out-Host
}

Write-TestSummary
