Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Read-EnforcementEvidence.ps1: wat de kanarie bij het opstarten (state\enforcement.json) en het AppLocker-bewijs van de eerste start (first-boot.json) zeggen (Run Command, SYSTEM),
# zoals de VM het script draait: Windows PowerShell 5.1, met nepbronnen ($RiseStartProviders), een deel uit het voorvoegsel van de pipeline ($RiseStartPart) en, voor first-boot.json, een nepbron. Er verandert niets aan deze
# machine: het script leest alleen. De gegevens zijn gemaakt: de GUID's en de SID's zijn synthetisch en wat een profielmap of een e-mailadres lijkt, wordt hier opgebouwd, zodat geen bestand in de repository zoiets bevat. De
# pipeline-kant (de sectie met de tabellen) staat in Test-BuildStartEvidence.ps1; de logboeken (boot-canary.log en first-boot.log) leest Read-LogPage.ps1 (Test-BuildLogPageScript.vm.ps1).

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
}
'@

function New-EnforcementRecord {
    return @{
        Calls = @()
        Failing = @()
        StateText = $stateOld
        FirstBoot = @{ Started = '2026-12-25T23:55:00Z'; Finished = '2026-12-25T23:59:20Z'; BootTime = '2026-12-25T23:54:00Z'; Apply = '2026-12-25T23:57:00Z'; Previous = '2026-12-25T23:56:00Z'
            Steps = @(@{ Name = 'join'; Status = 'success'; Code = 'joined'; Time = '2026-12-25T23:55:30Z' }, @{ Name = 'apply-profile'; Status = 'success'; Code = 'applied'; Time = '2026-12-25T23:57:00Z' }, @{ Name = 'applocker-proof'; Status = 'success'; Code = 'repaired-converter-task'; Time = '2026-12-25T23:59:10Z' }) }
        Files = @{ 'enforcement.json' = @{ Length = '612'; Time = '2026-12-26T00:22:09Z' }; 'boot-canary.log' = @{ Length = '4096'; Time = '2026-12-26T00:22:10Z' }; 'first-boot.log' = @{ Length = '22000'; Time = '2026-12-25T23:59:20Z' } }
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
}

Invoke-ImageTest -Name 'Read-EnforcementEvidence.ps1 deel enforcement: het bewijs van stap 4b uit first-boot.json (appLockerProof): result, code, via, seconden, tijden en de herstelstappen, voor de stappen van de eerste start; ontbreekt de eigenschap of is ze null, dan zegt een regel dat; ook met het echte bestand' -Action {
    $steps = @(
        @{ Step = 'converter-task'; Ok = 'True'; After = '25'; Detail = 'aanzetten ok; starten ok' }
        @{ Step = 'gpupdate'; Ok = 'True'; After = '70'; Detail = 'gpupdate 0; wachten tot AppIDSvc 140 s draait' }
        @{ Step = 'service-restart'; Ok = 'False'; After = '225'; Detail = 'NIET uitgevoerd: pid 4812 gelijk' })
    $first = (New-EnforcementRecord).FirstBoot
    $first['Proof'] = @{ Result = 'pending-after-restart'; Code = 'applocker-conversion-failed'; Via = 'ladder'; Since = '2026-12-25T23:57:05Z'; Finished = '2026-12-26T00:03:25Z'; Converted = ''; Seconds = '380'; Steps = $steps }
    $run = Invoke-Enforcement -Part 'enforcement' -RecordInit @{ FirstBoot = $first }
    foreach ($needle in @(
            'BEWIJS4B result=pending-after-restart code=applocker-conversion-failed via=ladder seconden=380 sinds=2026-12-25T23:57:05Z klaar=2026-12-26T00:03:25Z omgezet=- stappen=3',
            'BEWIJS4B-STAP 1 stap=converter-task ok=ja na=25 detail=aanzetten ok; starten ok',
            'BEWIJS4B-STAP 2 stap=gpupdate ok=ja na=70 detail=gpupdate 0; wachten tot AppIDSvc 140 s draait',
            'BEWIJS4B-STAP 3 stap=service-restart ok=nee na=225 detail=NIET uitgevoerd: pid 4812 gelijk')) {
        Assert-True ($run.Text.Contains($needle)) "in de uitvoer: $needle`n$($run.Text)"
    }
    Assert-True ($run.Text.IndexOf('BEWIJS4B result=') -lt $run.Text.IndexOf('EERSTESTAP naam=join')) 'het bewijs staat voor de stappen van de eerste start: valt er iets weg, dan zijn dat de stappen'
    Assert-True ($run.Json.ok -and $run.Json.steps -eq 3 -and -not $run.Json.limited -and $run.Chars -lt 3700 -and @($run.Output | Where-Object { ([string] $_) -cnotmatch '^[\x20-\x7e]*$' }).Count -eq 0) "de resultaatregel, de lengte en alleen ASCII ($($run.Chars) tekens)"

    $many = (New-EnforcementRecord).FirstBoot
    $many['Proof'] = @{ Result = 'proven'; Code = 'applied'; Via = 'files'; Since = '2026-12-25T23:57:05Z'; Finished = '2026-12-25T23:57:30Z'; Converted = '2026-12-25T23:57:20Z'; Seconds = '25'; Steps = @(1..9 | ForEach-Object { @{ Step = 'gpupdate'; Ok = 'True'; After = [string] $_; Detail = 'x' } }) }
    $long = Invoke-Enforcement -Part 'enforcement' -RecordInit @{ FirstBoot = $many }
    Assert-True ($long.Text.Contains('BEWIJS4B result=proven code=applied via=files seconden=25 sinds=2026-12-25T23:57:05Z klaar=2026-12-25T23:57:30Z omgezet=2026-12-25T23:57:20Z stappen=9') -and $long.Text.Contains('BEWIJS4B-STAP 6 ') -and -not $long.Text.Contains('BEWIJS4B-STAP 7 ') -and $long.Text.Contains('BEWIJS4B-STAP nog 3 stappen niet getoond')) "negen stappen: zes getoond, drie geteld`n$($long.Text)"

    $absent = Invoke-Enforcement -Part 'enforcement'
    Assert-True ($absent.Text.Contains('BEWIJS4B ontbreekt: first-boot.json heeft geen appLockerProof (de stap is nog niet gedaan, of het image is van voor deze eigenschap)') -and -not $absent.Text.Contains('BEWIJS4B result=')) "zonder het bewijs een regel die dat zegt`n$($absent.Text)"

    # Het echte bestand, met de standaardbron FirstBootFile (Windows PowerShell 5.1 leest de tijden als tekst).
    $work = New-TestWorkspace
    try {
        $withProof = '{"startedTime":"2026-12-25T23:55:00Z","finishedTime":"2026-12-25T23:59:20Z","bootTime":"2026-12-25T23:54:00Z","steps":[{"name":"apply-profile","status":"success","code":"applied","time":"2026-12-25T23:57:00Z"}],"appLockerProof":{"result":"proven","code":"repaired-converter-task","via":"ladder","since":"2026-12-25T23:57:05Z","finished":"2026-12-25T23:57:50Z","convertedTime":"2026-12-25T23:57:30Z","seconds":45,"steps":[{"step":"converter-task","ok":true,"after":25,"detail":"aanzetten ok"}]}}'
        $withNull = '{"startedTime":"2026-12-25T23:55:00Z","steps":[],"appLockerProof":null}'
        $without = '{"startedTime":"2026-12-25T23:55:00Z","steps":[]}'
        $cases = @(@{ Name = 'met'; Json = $withProof; Needles = @('BEWIJS4B result=proven code=repaired-converter-task via=ladder seconden=45 sinds=2026-12-25T23:57:05Z klaar=2026-12-25T23:57:50Z omgezet=2026-12-25T23:57:30Z stappen=1', 'BEWIJS4B-STAP 1 stap=converter-task ok=ja na=25 detail=aanzetten ok') }, @{ Name = 'null'; Json = $withNull; Needles = @('BEWIJS4B ontbreekt') }, @{ Name = 'zonder'; Json = $without; Needles = @('BEWIJS4B ontbreekt') })
        foreach ($case in $cases) {
            $file = Join-Path $work ('first-boot-' + $case.Name + '.json')
            [IO.File]::WriteAllText($file, $case.Json, (New-Object System.Text.UTF8Encoding($false)))
            $Record = New-EnforcementRecord
            $RiseStartPart = 'enforcement'
            $RiseStartSince = ''
            $RiseStartFirstBoot = $file
            $RiseStartProviders = New-EnforcementProvider
            $RiseStartProviders.Remove('FirstBootFile')
            $text = (@(& $enforcementScript) -join "`n")
            foreach ($needle in $case.Needles) { Assert-True ($text.Contains($needle)) "het echte bestand ($($case.Name)): $needle`n$text" }
        }
    }
    finally {
        Remove-TestWorkspace -Path $work
    }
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

Invoke-ImageTest -Name 'Read-EnforcementEvidence.ps1: wat een GUID, een SID, een profielmap, een e-mailadres of een computernaam lijkt, wordt gemaskeerd in de staat, en een onbekend deel (ook een logboek: dat leest Read-LogPage.ps1) geeft een regel en een geldige resultaatregel' -Action {
    $dirty = $usersRoot + 'jan.jansen\x ' + $mail + ' {' + $guid + '} ' + $studentSid
    $state = '{"state":"blocked","diagnose":' + (ConvertTo-Json -InputObject $dirty) + ',"ladder":[{"step":"x","ok":true,"after":1,"detail":' + (ConvertTo-Json -InputObject $dirty) + '}]}'
    $run = Invoke-Enforcement -Part 'enforcement' -RecordInit @{ StateText = $state }
    Assert-True ($run.Text -notmatch [regex]::Escape($guid) -and $run.Text -notmatch 'S-1-5-21-111' -and $run.Text -notmatch 'jan\.jansen' -and $run.Text -notmatch 'example\.com') "niets lekt in de staat`n$($run.Text)"
    Assert-True ($run.Text -match ('STAAT diagnose=' + [regex]::Escape($usersRoot) + '<user>\\x <upn> <id> S-1-<sid>')) "de maskers staan erin`n$($run.Text)"
    $unknown = Invoke-Enforcement -Part 'onbekend'
    Assert-True ($unknown.Text.Contains('START onbekend deel: onbekend') -and $unknown.Json.part -eq 'unknown' -and $unknown.Json.ok) 'een onbekend deel geeft een regel en een geldige resultaatregel'
    $log = Invoke-Enforcement -Part 'canary-log'
    Assert-True ($log.Text.Contains('START onbekend deel: canary-log') -and $log.Json.part -eq 'unknown' -and $log.Json.ok) 'de logboeken zijn geen deel meer van dit script (Read-LogPage.ps1 leest ze)'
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

    Invoke-ImageTest -Name 'Constrained Language Mode: het deel enforcement draait met de nepbronnen in een kindproces (Windows PowerShell 5.1) zonder blokkade en geeft dezelfde uitvoer als in FullLanguage' -Action {
        $work = New-TestWorkspace
        try {
            foreach ($part in 'enforcement') {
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

    Invoke-ImageTest -Name 'Read-EnforcementEvidence.ps1 met de echte standaardbronnen (alleen lezen), in FullLanguage en in Constrained Language Mode: het deel eindigt met een geldige resultaatregel, ook als de bestanden ontbreken' -Action {
        $work = New-TestWorkspace
        try {
            foreach ($clmMode in $false, $true) {
                $mode = $(if ($clmMode) { 'Constrained Language Mode' } else { 'FullLanguage' })
                foreach ($part in 'enforcement') {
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
