Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Get-ImageRoot) 'build\PostBuild.Lib.ps1')

# Het opstartpatroon en de evidentie van de start van een test-VM, kant van de pipeline (StartEvidence.Lib.ps1 en de feiten in BootTimeline.Lib.ps1): de resultaatregel van elk deel van Read-StartEvidence.ps1, het lezen met
# Run Command (een nepfunctie voor de aanroep zelf), de tabel met de meldingen van de dienstenbeheerder en de seconden na het opstarten, na het begin van de eerste-start-taak en na apply-profile, de feiten over de
# gebeurtenissen 8001 in de eerste start, het patroon snel of traag, de rijen bovenaan de samenvatting en de waarschuwingen. Het script voor de VM staat in Test-BuildStartEvidenceScript.vm.ps1. De gegevens zijn gemaakt:
# de tijden zijn verzonnen en wat een profielmap of een e-mailadres lijkt, wordt hier opgebouwd.

$mail = 'jan.jansen' + '@' + 'example.com'
$usersRoot = 'C:\' + 'Users\'
$utc = [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal

# De uitvoer van een deel zoals de VM hem geeft: de markering, de regels en de resultaatregel.
function New-StartPartText {
    param([string] $Part, [string[]] $Lines = @(), [string] $Json = '')
    if (-not $Json) {
        $Json = switch ($Part) {
            'scm' { '{"ok":true,"part":"scm","events":3,"limited":false}' }
            'applocker' { '{"ok":true,"part":"applocker","collections":3,"files":3,"limited":false}' }
            'host' { '{"ok":true,"part":"host","cpu":1,"names":3,"limited":false}' }
            'enforcement' { '{"ok":true,"part":"enforcement","fields":10,"files":2,"items":2,"steps":3,"limited":false}' }
            default { '{"ok":true,"part":"boot","boot":2,"degradation":1,"timeouts":1,"limited":false}' }
        }
    }
    return ((@("START begin $Part") + @($Lines) + ('RISE-START ' + $Json)) -join "`n")
}

$scmLines = @(
    'TIJD nu=2026-12-25T10:00:00Z'
    'OPSTART tijd=2026-12-25T09:45:00Z'
    'EERSTESTART begon=2026-12-25T09:35:00Z klaar=2026-12-25T09:37:30Z apply=2026-12-25T09:37:20Z vorige=2026-12-25T09:36:30Z opstart=2026-12-25T09:34:00Z'
    'NAAM bron=dienst kort=appidsvc weergave=Application Identity'
    'NAAM bron=stuurprogramma kort=appid weergave=AppID Driver'
    'SCM tijd=2026-12-25T09:35:30Z id=7040 bron=dienst wijziging=demandstart>autostart'
    'SCM tijd=2026-12-25T09:45:39Z id=7036 bron=stuurprogramma toestand=running'
    'SCM tijd=2026-12-25T09:45:40Z id=7036 bron=dienst toestand=running'
    'SCM nog 3 oudere meldingen niet getoond'
    'SCMTEL dienst:7036=1 dienst:7040=1 stuurprogramma:7036=1')
$appLockerLines = @(
    'TIJD nu=2026-12-25T10:00:00Z'
    'MAP C:\Windows\System32\AppLocker aantal=3'
    'BESTAND naam=AppCache.dat grootte=10240 tijd=2026-12-25T09:37:19Z'
    'BESTAND naam=Appx grootte=0 tijd=2026-12-25T09:37:19Z'
    'BESTAND naam=Exe.AppLocker grootte=2048 tijd=2026-12-25T09:51:54Z'
    'SRPV2 collectie=Exe enforcementmode=1 regels=12'
    'SRPV2 collectie=Script enforcementmode=1 regels=4'
    'SRPV2 collectie=Dll enforcementmode=afwezig regels=0'
    'DIENSTSLEUTEL appidsvc start=2 delayedautostart=0 type=32'
    'BESCHERMING PROTECTION LEVEL: WINDOWS_LIGHT'
    'TRIGGER START SERVICE')
$hostLines = @(
    'TIJD nu=2026-12-25T10:00:00Z'
    'CPU naam=Intel(R) Xeon(R) Platinum 8272CL CPU @ 2.60GHz logisch=4 sockets=1'
    'TIJDZONE id=UTC'
    'GASTPARAMETERS aantal=3 namen=HostName,PhysicalHostName,VirtualMachineName')
$bootLines = @(
    'TIJD nu=2026-12-25T10:00:00Z'
    'OPSTART tijd=2026-12-25T09:45:00Z'
    'EERSTESTART begon=2026-12-25T09:35:00Z klaar=2026-12-25T09:37:30Z apply=2026-12-25T09:37:20Z vorige=2026-12-25T09:36:30Z opstart=2026-12-25T09:34:00Z'
    'PRESTATIE gelezen: opstarttijden=2 degradaties=1 scm-timeouts=1 (de nieuwste, zonder venster)'
    'OPSTARTTIJD tijd=2026-12-25T09:36:00Z id=100 BootTime=91000 MainPathBootTime=60000 BootPostBootTime=31000'
    'OPSTARTTIJD tijd=2026-12-25T09:46:00Z id=100 BootTime=48210 MainPathBootTime=31000 BootPostBootTime=17210'
    'SCMTIMEOUT tijd=2026-12-25T09:34:25Z id=7009 dienst=Slow_Service timeout=30000'
    'DEGRADATIE tijd=2026-12-25T09:36:01Z id=103 Name=WorstSvc FriendlyName=Worst_Service TotalTime=30000 DegradationTime=15000')

# De kanarie bij het opstarten en het bewijs van de eerste start, in het formaat van nu (enforcement.json met schemaVersion 1; first-boot.log met 'omgezet via 8001'): Windows startte op 09:45:00, de kanarie begon 47 s later,
# blokkeerde pas na 414 s en herstelde met de stap service-restart (de bestanden .AppLocker zijn 409 s na het opstarten herschreven).
$enforcementLines = @(
    'TIJD nu=2026-12-25T10:00:00Z'
    'OPSTART tijd=2026-12-25T09:45:00Z'
    'EERSTESTART begon=2026-12-25T09:35:00Z klaar=2026-12-25T09:37:30Z apply=2026-12-25T09:37:20Z vorige=2026-12-25T09:36:30Z opstart=2026-12-25T09:34:00Z'
    'STAAT schemaVersion=1'
    'STAAT phase=boot'
    'STAAT state=blocked'
    'STAAT bootTime=2026-12-25T09:45:00Z'
    'STAAT startedTime=2026-12-25T09:45:47Z'
    'STAAT time=2026-12-25T09:52:09Z'
    'STAAT attempts=26'
    'STAAT blockedAfterSeconds=414'
    'STAAT repairedBy=service-restart'
    'STAAT diagnose=canary n=26 blocked'
    'LIJST ladder 1 step=converter-task ok=true after=300 detail=aanzetten_ok;_starten_ok'
    'LIJST ladder 2 step=service-restart ok=true after=372 detail=sc_stop_0;_gestopt_ja;_sc_start_0;_dienst_Running;_taak_ok'
    'BESTAND naam=enforcement.json map=state grootte=612 tijd=2026-12-25T09:52:09Z'
    'BESTAND naam=boot-canary.log map=logs grootte=4096 tijd=2026-12-25T09:52:10Z'
    'BESTAND naam=first-boot.log map=logs niet gelezen (het bestand bestaat niet)'
    'EERSTESTAP naam=join status=success code=joined tijd=2026-12-25T09:35:30Z'
    'EERSTESTAP naam=apply-profile status=success code=applied tijd=2026-12-25T09:37:20Z'
    'EERSTESTAP naam=applocker-proof status=success code=repaired-converter-task tijd=2026-12-25T09:37:28Z')
$canaryLogRows = @(
    'L 0 2026-12-25T09:45:47Z kanarie: elke 20 seconden cmd.exe /c exit 42 als de student'
    'L 1 2026-12-25T09:46:20Z canary n=1 allowed sb=80 sa=500 svc=Running s=ok r=42 t=80 allowed Running'
    'L 2 2026-12-25T09:49:50Z [WARN] geen blokkade na 4 minuten; de herstelladder: converter-task, service-restart, gpupdate'
    'L 3 2026-12-25T09:51:00Z herstelstap service-restart: ok (sc stop 0; gestopt ja; sc start 0; dienst Running; taak ok)'
    'L 4 2026-12-25T09:51:54Z canary n=26 blocked sb=414 sa=800 svc=Running s=1260 r=- t=414 blocked Running'
    'L 5 2026-12-25T09:52:09Z uitkomst: blocked 414 seconden na het opstarten; hersteld door service-restart')
$firstBootLogRows = @(
    'L 0 2026-12-25T09:35:00Z eerste start, poging 1'
    'L 1 2026-12-25T09:37:21Z applocker: bewijs van de omzetting sinds 2026-12-25T09:36:30Z'
    'L 2 2026-12-25T09:37:27Z applocker: stap converter-task: ok (aanzetten ok; starten ok)'
    'L 3 2026-12-25T09:37:28Z applocker: bewijs geleverd: repaired-converter-task na 7 seconden (omgezet via 8001 +6 s)')

# De uitvoer van een pagina van Read-LogPage.ps1 zoals de VM hem geeft (alles in een pagina): de markering, de meldingen, de regels en de resultaatregel.
function New-LogPageAnswer {
    param([string] $Name, [string[]] $Rows = @(), [int] $Total = -1, [string] $Filter = 'all', [string[]] $Notes = @(), [bool] $Read = $true)
    $count = @($Rows).Count
    if ($Total -lt 0) { $Total = $count }
    $readWord = $(if ($Read) { 'true' } else { 'false' })
    $json = '{"ok":true,"file":"' + $Name + '","filter":"' + $Filter + '","read":' + $readWord + ',"total":' + $Total + ',"selected":' + $count + ',"floor":0,"from":0,"to":' + $count + ',"count":' + $count + ',"more":false,"cut":0}'
    return ((@('LOGPAGE begin ' + $Name) + @($Notes | ForEach-Object { 'LOGPAGE ' + $_ }) + @($Rows) + ('RISE-LOGPAGE ' + $json)) -join "`n")
}

function New-AllStartParts {
    return @{
        'scm' = New-StartPartText -Part 'scm' -Lines $scmLines
        'applocker' = New-StartPartText -Part 'applocker' -Lines $appLockerLines
        'host' = New-StartPartText -Part 'host' -Lines $hostLines
        'boot' = New-StartPartText -Part 'boot' -Lines $bootLines
        'enforcement' = New-StartPartText -Part 'enforcement' -Lines $enforcementLines
        'canary-log' = New-LogPageAnswer -Name 'boot-canary.log' -Rows $canaryLogRows
        'first-boot-log' = New-LogPageAnswer -Name 'first-boot.log' -Filter 'applocker' -Total 40 -Rows $firstBootLogRows
    }
}

function New-Reply {
    param([string] $StdOut, [bool] $Success = $true, [bool] $Skipped = $false, [string] $Detail = '')
    return [pscustomobject]@{ Success = $Success; StdOut = $StdOut; StdErr = ''; Detail = $Detail; Reached = $Success; Skipped = $Skipped }
}

# Een nepvervanger voor Invoke-AzVmRunCommand: een deel krijgt zijn antwoord uit $script:PartAnswers (het deel staat in het voorvoegsel $RiseStartPart).
function Invoke-AzVmRunCommand {
    [CmdletBinding()]
    param([string] $ResourceGroup, [string] $VmName, [string] $ScriptText, [string] $WorkDirectory, [string] $Description = '', [int] $TimeoutSeconds = 0)
    $script:FakeCalls.Add([pscustomobject]@{ Text = $ScriptText; Description = $Description; Timeout = $TimeoutSeconds })
    $part = [regex]::Match($ScriptText, "(?m)^\`$RiseStartPart = '([a-z-]+)'").Groups[1].Value
    # De logboeken van de sectie gaan via Read-LogPage.ps1: het bestand staat in het voorvoegsel $RiseLogFile.
    $logFile = [regex]::Match($ScriptText, "(?m)^\`$RiseLogFile = '([A-Za-z0-9._-]+)'").Groups[1].Value
    if ($logFile -eq 'boot-canary.log') { $part = 'canary-log' }
    elseif ($logFile -eq 'first-boot.log') { $part = 'first-boot-log' }
    if ($part) {
        if ($script:SkipFrom -gt 0 -and $script:FakeCalls.Count -ge $script:SkipFrom) {
            return New-Reply -StdOut '' -Success $false -Skipped $true -Detail 'agent onbereikbaar sinds 2026-12-25T09:50:00Z'
        }
        $answer = $script:PartAnswers[$part]
        if ($answer -is [scriptblock]) { return (& $answer) }
        if ($answer -is [string]) { return (New-Reply -StdOut $answer) }
        return $answer
    }
    return (New-Reply -StdOut '')
}

function Reset-Fake {
    param([hashtable] $Parts = $null)
    $script:FakeCalls = [System.Collections.Generic.List[object]]::new()
    $script:PartAnswers = $(if ($null -ne $Parts) { $Parts } else { New-AllStartParts })
    $script:SkipFrom = 0
    $script:Slept = [System.Collections.Generic.List[int]]::new()
}

function New-Session {
    return [pscustomobject]@{ ResourceGroup = 'rg-test'; VmName = 'vm-risetest-1'; WorkDirectory = (Join-Path ([IO.Path]::GetTempPath()) 'rise-start-test'); Sleep = { param($s) $script:Slept.Add([int] $s) }; Clock = { [datetime]::UtcNow } }
}

Invoke-ImageTest -Name 'Uitvoer van een deel: de resultaatregel per deel, de regels ingekort en gemaskeerd, een afgekapt begin is te zien en een ongeldige resultaatregel telt niet' -Action {
    foreach ($part in 'scm', 'applocker', 'host', 'boot', 'enforcement') {
        $parsed = ConvertFrom-StartEvidenceOutput -Text (New-StartPartText -Part $part -Lines @("REGEL zonder belang van $part")) -Part $part
        Assert-True ($parsed.Valid -and -not $parsed.Truncated -and $parsed.Lines.Count -eq 1) "een geldig deel: $part"
        Assert-True (-not (Test-StartEvidenceData -Data $parsed.Data -Part 'iets-anders')) "het deel moet het gevraagde deel zijn: $part"
    }
    $secret = ConvertFrom-StartEvidenceOutput -Text (New-StartPartText -Part 'applocker' -Lines @(('BESTAND naam=' + $usersRoot + 'jan.jansen\x ' + $mail), ('x' * 600))) -Part 'applocker'
    Assert-True ($secret.Lines[0] -eq ('BESTAND naam=' + $usersRoot + '<user>\x <upn>')) "de map van een gebruiker en een e-mailadres zijn gemaskeerd ($($secret.Lines[0]))"
    Assert-True ($secret.Lines[1].Length -le 260 -and $secret.Lines[1].EndsWith('...')) 'een lange regel is ingekort'
    $names = ConvertFrom-StartEvidenceOutput -Text (New-StartPartText -Part 'host' -Lines @('GASTPARAMETERS aantal=40 namen=' + ((1..40 | ForEach-Object { 'Naam' + $_ }) -join ','))) -Part 'host'
    Assert-True ($names.Lines[0].Length -gt 260 -and $names.Lines[0].EndsWith('Naam40')) 'de regel met de namen van de gastparameters mag langer zijn en past er helemaal in'
    $list = ConvertFrom-StartEvidenceOutput -Text (New-StartPartText -Part 'enforcement' -Lines @('LIJST ladder 1 step=x ok=true after=1 detail=' + ('d' * 300))) -Part 'enforcement'
    Assert-True ($list.Lines[0].Length -gt 260 -and $list.Lines[0].EndsWith('d' * 300)) 'een regel LIJST (een element van de ladder) mag langer zijn: de detail van een herstelstap past er helemaal in'
    $cut = ConvertFrom-StartEvidenceOutput -Text ("SCM tijd=x`n" + 'RISE-START {"ok":true,"part":"scm","events":1,"limited":false}') -Part 'scm'
    Assert-True ($cut.Valid -and $cut.Truncated) 'zonder de markering is het begin afgekapt, maar de resultaatregel is heel'
    foreach ($case in @(
            @{ Name = 'kapotte JSON'; Part = 'scm'; Text = "START begin scm`nRISE-START {kapot" },
            @{ Name = 'ok onwaar'; Part = 'scm'; Text = (New-StartPartText -Part 'scm' -Json '{"ok":false,"part":"scm","events":1,"limited":false}') },
            @{ Name = 'ander deel'; Part = 'host'; Text = (New-StartPartText -Part 'host' -Json '{"ok":true,"part":"scm","events":1,"limited":false}') },
            @{ Name = 'aantal als tekst'; Part = 'scm'; Text = (New-StartPartText -Part 'scm' -Json '{"ok":true,"part":"scm","events":"veel","limited":false}') },
            @{ Name = 'negatief aantal'; Part = 'boot'; Text = (New-StartPartText -Part 'boot' -Json '{"ok":true,"part":"boot","boot":-1,"degradation":0,"timeouts":0,"limited":false}') },
            @{ Name = 'limited ontbreekt'; Part = 'applocker'; Text = (New-StartPartText -Part 'applocker' -Json '{"ok":true,"part":"applocker","collections":1,"files":1}') },
            @{ Name = 'teller ontbreekt'; Part = 'applocker'; Text = (New-StartPartText -Part 'applocker' -Json '{"ok":true,"part":"applocker","files":1,"limited":false}') },
            @{ Name = 'teller van de staat ontbreekt'; Part = 'enforcement'; Text = (New-StartPartText -Part 'enforcement' -Json '{"ok":true,"part":"enforcement","fields":1,"files":1,"items":0,"limited":false}') },
            @{ Name = 'de logboeken zijn geen deel van Read-StartEvidence.ps1 of Read-EnforcementEvidence.ps1'; Part = 'canary-log'; Text = (New-StartPartText -Part 'canary-log' -Json '{"ok":true,"part":"canary-log","lines":3,"shown":3,"limited":false}') },
            @{ Name = 'onbekend deel'; Part = 'iets'; Text = (New-StartPartText -Part 'iets' -Json '{"ok":true,"part":"iets","limited":false}') })) {
        Assert-True (-not (ConvertFrom-StartEvidenceOutput -Text $case.Text -Part $case.Part).Valid) "ongeldig: $($case.Name)"
    }
}

Invoke-ImageTest -Name 'De scripttekst voor Run Command: het voorvoegsel met het deel en een lege begintijd, daarna het script van het deel zonder commentaarregels (op de eerste na), met dezelfde tokens en ruim onder de ongeveer 40 KB' -Action {
    $text = Get-StartEvidenceScriptText -Part 'boot'
    Assert-True ($text -match "(?s)\A\`$RiseStartPart = 'boot'\n\`$RiseStartSince = ''\n# Read-StartEvidence\.ps1 - ") 'het voorvoegsel met het deel en een lege begintijd, en daarna het script'
    $since = [datetime]::Parse('2026-12-25T09:54:00Z', [Globalization.CultureInfo]::InvariantCulture, $utc)
    Assert-True ((Get-StartEvidenceScriptText -Part 'scm' -Since $since) -match "(?m)^\`$RiseStartSince = '2026-12-25T09:54:00Z'\r?$") 'met een begintijd staat die erin'
    Assert-True ($text.Length -lt 36000) "de scripttekst blijft ruim onder de ongeveer 40 KB ($($text.Length) tekens)"
    $raw = Get-RunCommandScriptText -Name 'Read-StartEvidence.ps1'
    Assert-True ($text.Length -lt $raw.Length) 'de commentaarregels zijn weg'
    $stripped = ($text -split "`n" | Select-Object -Skip 2) -join "`n"
    Assert-Equal (@($raw -split "`n").Count) (@($stripped -split "`n").Count) 'dezelfde regels (een commentaarregel wordt een lege regel)'
    $tokenize = {
        param([string] $Source)
        $errors = $null
        $tokens = [System.Management.Automation.PSParser]::Tokenize($Source, [ref] $errors)
        Assert-Equal 0 @($errors).Count 'de tekst is geldig PowerShell'
        return @($tokens | Where-Object { $_.Type -ne 'Comment' -and $_.Type -ne 'NewLine' } | ForEach-Object { "$($_.Type)|$($_.Content)" })
    }
    Assert-Equal ((& $tokenize $raw) -join "`n") ((& $tokenize $stripped) -join "`n") 'dezelfde tokens als het bestand'

    # Alleen het deel enforcement komt van het script van de kanarie; de logboeken (canary-log en first-boot-log) lezen Read-LogPage.ps1 (LogPages.Lib.ps1, zie Test-BuildLogPages.ps1).
    foreach ($part in 'enforcement') {
        Assert-Equal 'Read-EnforcementEvidence.ps1' (Get-StartEvidenceScriptName -Part $part) "het script van het deel $part"
        $enforcementText = Get-StartEvidenceScriptText -Part $part
        Assert-True ($enforcementText -match "(?s)\A\`$RiseStartPart = '$part'\n\`$RiseStartSince = ''\n# Read-EnforcementEvidence\.ps1 - ") "het voorvoegsel en het script van het deel $part"
        Assert-True ($enforcementText.Length -lt 36000) "de scripttekst van het deel $part blijft ruim onder de ongeveer 40 KB ($($enforcementText.Length) tekens)"
    }
    foreach ($part in 'scm', 'applocker', 'host', 'boot') { Assert-Equal 'Read-StartEvidence.ps1' (Get-StartEvidenceScriptName -Part $part) "het script van het deel $part" }
    $rawEnforcement = Get-RunCommandScriptText -Name 'Read-EnforcementEvidence.ps1'
    $strippedEnforcement = ((Get-StartEvidenceScriptText -Part 'enforcement') -split "`n" | Select-Object -Skip 2) -join "`n"
    Assert-Equal (@($rawEnforcement -split "`n").Count) (@($strippedEnforcement -split "`n").Count) 'het script van de kanarie: dezelfde regels'
    Assert-Equal ((& $tokenize $rawEnforcement) -join "`n") ((& $tokenize $strippedEnforcement) -join "`n") 'het script van de kanarie: dezelfde tokens als het bestand'
}

Invoke-ImageTest -Name 'Een deel lezen: het script krijgt het deel als voorvoegsel, een mislukte aanroep wordt herhaald, een bewaker die opgaf niet, en wat misgaat is een reden en geen fout' -Action {
    Reset-Fake
    $part = Read-StartEvidencePart -Session (New-Session) -Part 'scm'
    Assert-True ($part.Ok -and $part.Detail -eq '' -and $part.Data.events -eq 3 -and $part.Lines.Count -eq $scmLines.Count) "een geldig deel ($($part.Detail))"
    $call = $script:FakeCalls[0]
    Assert-Equal 'opstart-evidentie lezen (scm)' $call.Description 'met een omschrijving'
    Assert-Equal 300 $call.Timeout 'en een eigen tijdslimiet van 5 minuten'
    Assert-True ($call.Text -match "(?m)^\`$RiseStartPart = 'scm'\r?$") 'met het deel in het voorvoegsel'

    Reset-Fake -Parts @{ 'scm' = { New-Reply -StdOut '' -Success $false -Detail 'de VM antwoordt niet' } }
    $failing = Read-StartEvidencePart -Session (New-Session) -Part 'scm'
    Assert-True (-not $failing.Ok -and $script:FakeCalls.Count -eq 2 -and $failing.Detail -eq 'de Run Command mislukte: de VM antwoordt niet') 'twee pogingen en de reden'
    Assert-Equal '10' (($script:Slept | ForEach-Object { [string] $_ }) -join ',') 'met 10 seconden pauze'

    Reset-Fake -Parts @{ 'scm' = { New-Reply -StdOut '' -Success $false -Skipped $true -Detail 'agent onbereikbaar sinds 2026-12-25T09:50:00Z' } }
    $skipped = Read-StartEvidencePart -Session (New-Session) -Part 'scm'
    Assert-True ($skipped.Skipped -and -not $skipped.Ok -and $script:FakeCalls.Count -eq 1) 'een VM die de pipeline opgaf, wordt niet nog eens geprobeerd'

    $invalidText = "START begin scm`nSCM geheim"
    Reset-Fake -Parts @{ 'scm' = $invalidText }
    $invalid = Read-StartEvidencePart -Session (New-Session) -Part 'scm'
    Assert-True (-not $invalid.Ok -and $script:FakeCalls.Count -eq 2) 'twee pogingen'
    Assert-True ($invalid.Detail -eq "geen geldige resultaatregel RISE-START voor het deel scm (uitvoer: $($invalidText.Length) tekens in 2 regel(s); de tekst zelf wordt niet getoond)") "alleen de omvang van de uitvoer ($($invalid.Detail))"
    Reset-Fake -Parts @{ 'scm' = ('x' * 4090) }
    Assert-True ((Read-StartEvidencePart -Session (New-Session) -Part 'scm').Detail -match 'Run Command geeft hoogstens 4096 tekens terug en de uitvoer was afgekapt') 'een uitvoer van bijna 4096 tekens zonder resultaatregel: de reden noemt de grens'

    Reset-Fake -Parts @{ 'scm' = { throw 'onverwacht' } }
    $thrown = Read-StartEvidencePart -Session (New-Session) -Part 'scm'
    Assert-True (-not $thrown.Ok -and $thrown.Detail -match 'het lezen brak af: onverwacht') 'een uitzondering is een reden en geen fout'
}

Invoke-ImageTest -Name 'Alle delen lezen: zeven delen in volgorde; zodra de bewaker opgeeft worden de overige overgeslagen; te weinig tijd in de stap geeft geen aanroep; de status en de waarschuwing zeggen wat niet gelezen is' -Action {
    Reset-Fake
    $evidence = Invoke-StartEvidenceRead -Session (New-Session)
    Assert-True ($evidence.Ok -and -not $evidence.Skipped -and @($evidence.Parts).Count -eq 7) 'alle zeven gelezen'
    Assert-Equal 'scm,applocker,host,boot,enforcement,canary-log,first-boot-log' (@($evidence.Parts | ForEach-Object { $_.Part }) -join ',') 'in deze volgorde'
    Assert-Equal 7 $script:FakeCalls.Count 'een Run Command per deel (de logboeken: een pagina)'
    Assert-Equal 1 @($script:FakeCalls | Where-Object { $_.Text -match '(?m)^# Read-EnforcementEvidence\.ps1 - ' }).Count 'een deel met het script van de kanarie'
    Assert-Equal 4 @($script:FakeCalls | Where-Object { $_.Text -match '(?m)^# Read-StartEvidence\.ps1 - ' }).Count 'vier delen met het script van de start'
    Assert-Equal 2 @($script:FakeCalls | Where-Object { $_.Text -match '(?m)^# Read-LogPage\.ps1 - ' }).Count 'twee delen met het script van de logboeken'
    Assert-Equal '7 van 7 delen gelezen' (Get-StartEvidenceStatusText -Evidence $evidence) 'de status'
    Assert-Equal 0 @(Get-StartEvidenceWarning -Evidence $evidence).Count 'geen waarschuwing'

    Reset-Fake
    $script:SkipFrom = 3
    $gaveUp = Invoke-StartEvidenceRead -Session (New-Session)
    Assert-True (-not $gaveUp.Ok -and @($gaveUp.Parts | Where-Object { $_.Skipped }).Count -eq 5 -and $script:FakeCalls.Count -eq 3) "na het opgeven van de bewaker geen Run Command meer ($($script:FakeCalls.Count) aanroepen)"
    Assert-Equal '2 van 7 delen gelezen (NIET gelezen: host, boot, enforcement, canary-log, first-boot-log)' (Get-StartEvidenceStatusText -Evidence $gaveUp) 'de status noemt wat niet gelezen is'
    $warning = @(Get-StartEvidenceWarning -Evidence $gaveUp)
    Assert-True ($warning.Count -eq 1 -and $warning[0] -match "niet compleet" -and $warning[0] -match 'NIET gemeten' -and $warning[0] -match 'boot \(overgeslagen: ' -and $warning[0] -match 'first-boot-log \(overgeslagen: ') 'een waarschuwing met de reden en NIET gemeten'

    Reset-Fake
    Set-RunDeadline -Utc ([datetime]::UtcNow.AddMinutes(10))
    try {
        $short = Invoke-StartEvidenceRead -Session (New-Session)
    }
    finally {
        Set-RunDeadline -Utc $null
    }
    Assert-True ($short.Skipped -and $script:FakeCalls.Count -eq 0 -and $short.Detail -match 'nog maar \d+ minuten over') 'te weinig tijd: geen aanroep, met de reden'
    Assert-True ((Get-StartEvidenceStatusText -Evidence $short) -match '^overgeslagen: ' -and @(Get-StartEvidenceWarning -Evidence $short)[0] -match 'is niet gelezen') 'de status en de waarschuwing'
    Assert-Equal 'niet gelezen' (Get-StartEvidenceStatusText -Evidence $null) 'zonder evidentie'
    Assert-Equal 0 @(Get-StartEvidenceWarning -Evidence $null).Count 'zonder evidentie geen waarschuwing'
}

# --- De tijdlijn: het eerste 8001 en de 8001 tijdens apply-profile ---

function New-TimelinePart {
    param([string[]] $Lines)
    return [pscustomobject]@{ Part = 'timeline'; Ok = $true; Lines = @($Lines) }
}

# Een momentopname van een snelle VM (het beleid is in de eerste start toegepast: twee 8001 tijdens apply-profile) en van een trage (maar een 8001 aan het begin en na de herstart).
$fastTimeline = @(
    'TIJD nu=2026-12-25T14:26:11Z'
    'OPSTART tijd=2026-12-25T14:23:50Z'
    'EERSTESTART result=success poging=1 begon=2026-12-25T14:17:25Z klaar=2026-12-25T14:21:26Z opstart=2026-12-25T14:16:00Z herstart=True apply=2026-12-25T14:21:22Z vorige=2026-12-25T14:20:50Z'
    'POLICY log=EXE and DLL id=8001 aantal=5 tijden=2026-12-25T09:35:08Z,2026-12-25T14:18:29Z,2026-12-25T14:20:59Z,2026-12-25T14:21:03Z,2026-12-25T14:25:54Z'
    'POLICY log=MSI and Script id=8001 geen')
$slowTimeline = @(
    'TIJD nu=2026-12-25T10:20:00Z'
    'OPSTART tijd=2026-12-25T10:05:30Z'
    'EERSTESTART result=success poging=1 begon=2026-12-25T10:00:05Z klaar=2026-12-25T10:03:40Z opstart=2026-12-25T09:59:00Z herstart=True apply=2026-12-25T10:03:20Z vorige=2026-12-25T10:02:50Z'
    'POLICY log=EXE and DLL id=8001 aantal=3 tijden=2026-12-25T09:35:08Z,2026-12-25T10:00:11Z,2026-12-25T10:07:34Z'
    'POLICY log=MSI and Script id=8001 geen')

Invoke-ImageTest -Name 'Feiten over de gebeurtenissen 8001 in de eerste start: het eerste 8001 vanaf de opstart van de eerste start, na het begin van de eerste-start-taak, en het aantal tijdens apply-profile' -Action {
    $fast = Get-LayersStartFact -Timeline (ConvertFrom-LayersTimeline -Part (New-TimelinePart -Lines $fastTimeline))
    Assert-True ($fast.FirstState -eq 'read' -and $fast.FirstSeconds -eq 64 -and $fast.FirstTime.ToString('HH:mm:ss') -eq '14:18:29') 'snel: het eerste 8001 na de opstart van de eerste start is +64 s na het begin van de taak; dat van de bouw-VM telt niet'
    Assert-True ($fast.ApplyState -eq 'read' -and $fast.ApplyCount -eq 2) 'snel: twee 8001 tijdens apply-profile (van het einde van de stap ervoor tot 10 s na het einde van apply-profile)'
    $slow = Get-LayersStartFact -Timeline (ConvertFrom-LayersTimeline -Part (New-TimelinePart -Lines $slowTimeline))
    Assert-True ($slow.FirstState -eq 'read' -and $slow.FirstSeconds -eq 6) 'traag: het eerste 8001 is +6 s na het begin van de taak'
    Assert-True ($slow.ApplyState -eq 'none' -and $slow.ApplyCount -eq 0) 'traag: geen 8001 tijdens apply-profile (de 8001 na de herstart telt niet mee)'

    $noEvent = Get-LayersStartFact -Timeline (ConvertFrom-LayersTimeline -Part (New-TimelinePart -Lines @($fastTimeline[0..2] + 'POLICY log=EXE and DLL id=8001 aantal=1 tijden=2026-12-25T09:35:08Z')))
    Assert-True ($noEvent.FirstState -eq 'none' -and $noEvent.ApplyState -eq 'none' -and $noEvent.ApplyCount -eq 0) 'alleen een 8001 van de bouw-VM: geen 8001 in de eerste start (gelezen, dus gemeten)'
    $none = Get-LayersStartFact -Timeline (ConvertFrom-LayersTimeline -Part (New-TimelinePart -Lines @($fastTimeline[0..2] + 'POLICY log=EXE and DLL id=8001 geen')))
    Assert-True ($none.FirstState -eq 'none' -and $none.ApplyState -eq 'none') 'geen enkel 8001'

    $noPrevious = Get-LayersStartFact -Timeline (ConvertFrom-LayersTimeline -Part (New-TimelinePart -Lines @(($fastTimeline | ForEach-Object { $_ -replace ' vorige=\S+', '' }))))
    Assert-True ($noPrevious.FirstState -eq 'read' -and $noPrevious.ApplyState -eq 'unknown' -and $noPrevious.ApplyReason -match 'de stap voor apply-profile') 'zonder vorige= is het aantal tijdens apply-profile NIET vast te stellen, met de reden; het eerste 8001 blijft gemeten'
    $noBootField = Get-LayersStartFact -Timeline (ConvertFrom-LayersTimeline -Part (New-TimelinePart -Lines @(($fastTimeline | ForEach-Object { $_ -replace ' opstart=\S+', '' }))))
    Assert-True ($noBootField.FirstState -eq 'read' -and $noBootField.FirstSeconds -eq 64) 'zonder de opstarttijd van de eerste start geldt het begin van de taak als ondergrens'
    $noFirstBoot = Get-LayersStartFact -Timeline (ConvertFrom-LayersTimeline -Part (New-TimelinePart -Lines @(($fastTimeline | Where-Object { -not $_.StartsWith('EERSTESTART ') }))))
    Assert-True ($noFirstBoot.FirstState -eq 'unknown' -and $noFirstBoot.FirstReason -match 'first-boot.json' -and $noFirstBoot.ApplyState -eq 'unknown') 'zonder first-boot.json: NIET vast te stellen'
    $unreadLog = Get-LayersStartFact -Timeline (ConvertFrom-LayersTimeline -Part (New-TimelinePart -Lines @($fastTimeline[0..2] + 'POLICY log=EXE and DLL niet gelezen (logboek kapot)')))
    Assert-True ($unreadLog.FirstState -eq 'unknown' -and $unreadLog.FirstReason -match 'niet gelezen') 'een logboek dat niet te lezen was: NIET vast te stellen'
    $nothing = Get-LayersStartFact -Timeline $null
    Assert-True ($nothing.FirstState -eq 'unknown' -and $nothing.ApplyState -eq 'unknown' -and $nothing.FirstReason -match 'niet gelezen') 'zonder tijdlijn: NIET vast te stellen'

    Assert-Equal '+64 s na het begin van de eerste-start-taak (14:18:29)' (Format-LayersStartFirstCell -Timeline (ConvertFrom-LayersTimeline -Part (New-TimelinePart -Lines $fastTimeline))) 'de cel van het eerste 8001'
    Assert-True ((Format-LayersStartApplyCell -Timeline (ConvertFrom-LayersTimeline -Part (New-TimelinePart -Lines $fastTimeline))) -match '^2 keer: 14:20:59 \(-171 s\); 14:21:03 \(-167 s\)$') 'de cel van de 8001 tijdens apply-profile, met de seconden na het opstarten'
    Assert-Equal '0 keer: geen gebeurtenis 8001 tijdens apply-profile' (Format-LayersStartApplyCell -Timeline (ConvertFrom-LayersTimeline -Part (New-TimelinePart -Lines $slowTimeline))) 'de cel bij nul'
    Assert-Equal 'NIET gelezen' (Format-LayersStartFirstCell -Timeline $null) 'zonder tijdlijn'

    $section = @(Get-LayersTimelineSection -Early (ConvertFrom-LayersTimeline -Part (New-TimelinePart -Lines $fastTimeline)) -Late (ConvertFrom-LayersTimeline -Part (New-TimelinePart -Lines $slowTimeline)) -LateRound $null)
    $first = @($section | Where-Object { $_ -like '| AppLocker EXE and DLL: eerste 8001 vanaf de opstart van de eerste start*' })
    $apply = @($section | Where-Object { $_ -like '| AppLocker EXE and DLL: 8001 tijdens apply-profile*' })
    Assert-True ($first.Count -eq 1 -and $first[0].Contains('+64 s na het begin van de eerste-start-taak (14:18:29)') -and $first[0].Contains('+6 s na het begin van de eerste-start-taak (10:00:11)')) "de tabel van de tijden heeft de rij van het eerste 8001, voor beide momentopnamen`n$($first -join "`n")"
    Assert-True ($apply.Count -eq 1 -and $apply[0].Contains('2 keer: 14:20:59') -and $apply[0].Contains('0 keer: geen gebeurtenis 8001 tijdens apply-profile')) "en die van de 8001 tijdens apply-profile`n$($apply -join "`n")"
    Assert-True (-not ($first[0] -match '\.\.\.\s*\|')) 'het label van de rij is niet ingekort'
}

# --- Het patroon per VM ---

function New-CanaryObject {
    param([string] $Kind)
    if ($Kind -eq 'blocked') { return [pscustomobject]@{ Ok = $true; Attempts = 1; Enforced = $true; BlockedAt = 44; BlockedApply = 300; First = 44; Last = 44; Minutes = 12; Seconds = 720; Stop = 'blocked'; Samples = @() } }
    return [pscustomobject]@{ Ok = $true; Attempts = 29; Enforced = $false; BlockedAt = -1; BlockedApply = -1; First = 42; Last = 762; Minutes = 12; Seconds = 720; Stop = ''; Samples = @() }
}

function New-PatternResult {
    param([int] $Index = 1, [object] $CreateSeconds = 72, [string[]] $TimelineLines = $fastTimeline, [string] $Canary = 'blocked', [object] $FirstCommand = $null, [bool] $WithEarly = $true)
    $steps = @()
    if ($null -ne $CreateSeconds) { $steps += [pscustomobject]@{ Name = 'vm-maken'; Seconds = [int] $CreateSeconds } }
    $steps += [pscustomobject]@{ Name = 'vm-agent'; Seconds = 95 }
    $early = $null
    if ($WithEarly) {
        $early = [pscustomobject]@{ Attempted = $true; When = 'direct na de herstart'; Detail = ''; Timeline = (New-TimelinePart -Lines $TimelineLines); SnapshotUtc = $null; Canary = (New-CanaryObject -Kind $Canary); Ladder = $null }
    }
    return [pscustomobject]@{ Index = $Index; Gallery = "galerij$Index"; Region = 'westeurope'; Steps = $steps; Early = $early; Layers = $null; FirstCommand = $FirstCommand; StartEvidence = $null }
}

Invoke-ImageTest -Name 'Het patroon van een test-VM: vm-maken snel of traag, de feiten uit de tijdlijn, de eerste Run Command en de kanarie, in een regel; wat niet gemeten is, staat er als NIET gemeten' -Action {
    $first = [pscustomobject]@{ Description = 'veiligheidsnet plaatsen'; AfterSeconds = 190; DurationSeconds = 61.4 }
    $fast = Get-StartPattern -Result (New-PatternResult -CreateSeconds 72 -FirstCommand $first)
    Assert-True ($fast.Speed -eq 'fast' -and $fast.CreateSeconds -eq 72 -and $fast.AgentSeconds -eq 95 -and $fast.CanaryKind -eq 'blocked' -and $fast.FactSource -eq 'direct na de kanarie') 'een snelle VM'
    $text = Get-StartPatternText -Pattern $fast
    Assert-Equal 'vm-maken 1.2 min (snel t.o.v. 1.2 min); eerste 8001 +64 s na start eerste-start-taak; 8001 tijdens apply-profile: 2; VM-agent Ready na 1.6 min; eerste geslaagde Run Command (veiligheidsnet plaatsen) 3.2 min na het begin van de uitrol, de aanroep duurde 61 s; kanarie: geblokkeerd' $text 'de regel van een snelle VM'

    $slow = Get-StartPattern -Result (New-PatternResult -CreateSeconds 126 -TimelineLines $slowTimeline -Canary 'never')
    Assert-True ($slow.Speed -eq 'slow') 'een trage VM'
    $slowText = Get-StartPatternText -Pattern $slow
    Assert-True ($slowText.StartsWith('vm-maken 2.1 min (traag t.o.v. 1.2 min); eerste 8001 +6 s na start eerste-start-taak; 8001 tijdens apply-profile: 0;') -and $slowText.Contains('eerste geslaagde Run Command NIET gemeten') -and $slowText.EndsWith('kanarie: handhaaft NIET (nooit geblokkeerd)')) "de regel van een trage VM`n$slowText"

    Assert-True ((Get-StartPattern -Result (New-PatternResult -CreateSeconds 100)).Speed -eq 'fast' -and (Get-StartPattern -Result (New-PatternResult -CreateSeconds 101)).Speed -eq 'slow') 'de grens ligt bij 100 seconden: 100 is snel en 101 is traag'
    Assert-True ((Get-StartPattern -Result (New-PatternResult -CreateSeconds 66)).Speed -eq 'fast' -and (Get-StartPattern -Result (New-PatternResult -CreateSeconds 162)).Speed -eq 'slow') 'de snelle (66 s) en de trage (162 s) van eerdere runs vallen aan de goede kant'

    $unknown = Get-StartPattern -Result (New-PatternResult -CreateSeconds $null -WithEarly $false)
    $unknownText = Get-StartPatternText -Pattern $unknown
    Assert-True ($unknown.Speed -eq 'unknown' -and $unknownText.StartsWith('vm-maken NIET gemeten; eerste 8001 NIET vast te stellen (') -and $unknownText.Contains('8001 tijdens apply-profile NIET vast te stellen (') -and $unknownText.EndsWith('kanarie: NIET gemeten')) "zonder vm-maken, tijdlijn en kanarie`n$unknownText"
    $late = New-PatternResult -CreateSeconds 72 -WithEarly $false
    $late.Layers = [pscustomobject]@{ Attempted = $true; Parts = @([pscustomobject]@{ Part = 'timeline'; Ok = $true; Lines = @($fastTimeline) }) }
    $lateText = Get-StartPatternText -Pattern (Get-StartPattern -Result $late)
    Assert-True ($lateText.Contains('eerste 8001 +64 s na start eerste-start-taak') -and (Get-StartPattern -Result $late).FactSource -eq 'na de late ronde') 'zonder de momentopname na de kanarie komt de tijdlijn van na de late ronde'
    $minimal = Get-StartPattern -Result ([pscustomobject]@{ Index = 1 })
    Assert-True ($minimal.Speed -eq 'unknown' -and $null -eq $minimal.CreateSeconds) 'een resultaat zonder stappen gooit niet'
    $enforced = New-PatternResult -CreateSeconds 72 -WithEarly $false
    $enforced | Add-Member -NotePropertyName 'AppControlMode' -NotePropertyValue 'enforced'
    $enforcedText = Get-StartPatternText -Pattern (Get-StartPattern -Result $enforced)
    Assert-True ($enforcedText.EndsWith('kanarie: niet van toepassing (de kanarie draait alleen in de auditronde)') -and -not $enforcedText.EndsWith('NIET gemeten')) 'in een gehandhaafde ronde draait de kanarie niet: dat is geen NIET gemeten'
}

Invoke-ImageTest -Name 'De rijen bovenaan de samenvatting: VM aanmaken (snel of traag, met de referentie) en Opstartpatroon, een regel per VM met <br>, geen | in de tekst en geen rijen zonder test-VM' -Action {
    $results = @((New-PatternResult -Index 1 -CreateSeconds 72), (New-PatternResult -Index 2 -CreateSeconds 138 -TimelineLines $slowTimeline -Canary 'never'))
    $rows = @(Get-StartPatternRow -Results $results)
    Assert-Equal 2 $rows.Count 'twee rijen'
    Assert-Equal 'VM aanmaken' $rows[0].Name 'de eerste rij'
    Assert-Equal 'Opstartpatroon' $rows[1].Name 'de tweede rij'
    Assert-True ($rows[0].Text.StartsWith('VM 1 (gallery galerij1) 1.2 min: snel t.o.v. 1.2 min<br>VM 2 (gallery galerij2) 2.3 min: traag t.o.v. 1.2 min<br>(') -and $rows[0].Text.Contains('1.1 tot 1.2 min') -and $rows[0].Text.Contains('2.1 tot 2.7 min') -and $rows[0].Text.Contains('NIET vastgesteld')) "VM aanmaken: per VM de duur en het oordeel, met de referentie en zonder een oorzaak te claimen`n$($rows[0].Text)"
    Assert-True ($rows[1].Text.StartsWith('VM 1 (gallery galerij1): vm-maken 1.2 min (snel t.o.v. 1.2 min); eerste 8001 +64 s') -and $rows[1].Text.Contains('<br>VM 2 (gallery galerij2): vm-maken 2.3 min (traag t.o.v. 1.2 min); eerste 8001 +6 s') -and $rows[1].Text.EndsWith('kanarie: handhaaft NIET (nooit geblokkeerd)')) "Opstartpatroon: een regel per VM`n$($rows[1].Text)"
    foreach ($row in $rows) { Assert-True (-not $row.Text.Contains('|') -and -not $row.Text.Contains("`n")) "rij $($row.Name): geen | en geen regeleinde in de tekst van een tabelcel" }
    $notReached = @(Get-StartPatternRow -Results @((New-PatternResult -CreateSeconds $null -WithEarly $false)))
    Assert-True ($notReached[0].Text.Contains('NIET gemeten (de VM bereikte vm-maken niet)')) 'een VM zonder vm-maken: NIET gemeten'
    Assert-Equal 0 @(Get-StartPatternRow -Results @()).Count 'zonder test-VM geen rijen'
    Assert-Equal 0 @(Get-StartPatternRow -Results $null).Count 'zonder resultaten geen rijen'
}

Invoke-ImageTest -Name 'De bewaker houdt de duur van een Run Command bij en geeft de eerste die slaagde: wat het was, wanneer (seconden na het begin van de uitrol) en hoe lang de aanroep duurde' -Action {
    $clockValue = [datetime]::Parse('2026-12-25T09:00:00Z', [Globalization.CultureInfo]::InvariantCulture, $utc)
    $guard = New-VmGuard -Session ([pscustomobject]@{ ResourceGroup = 'rg-test'; VmName = 'vm-test'; Clock = { $clockValue }; Sleep = { param($s) } })
    $started = $clockValue.AddSeconds(-300)
    Assert-True ($null -eq (Get-VmGuardFirstSuccess -Guard $guard -DeployStarted $started)) 'zonder aanroepen is er geen eerste'
    Add-VmGuardJournal -Guard $guard -Description 'een mislukte aanroep' -Success $false -Seconds 12
    Assert-True ($null -eq (Get-VmGuardFirstSuccess -Guard $guard -DeployStarted $started)) 'een mislukte aanroep telt niet'
    $clockValue = $clockValue.AddSeconds(40)
    Add-VmGuardJournal -Guard $guard -Description 'probe uitvoeren' -Success $true -Seconds 35.5
    Add-VmGuardJournal -Guard $guard -Description 'later' -Success $true
    $first = Get-VmGuardFirstSuccess -Guard $guard -DeployStarted $started
    Assert-True ($first.Description -eq 'probe uitvoeren' -and $first.AfterSeconds -eq 340 -and $first.DurationSeconds -eq 35.5) "de eerste die slaagde ($($first.Description), $($first.AfterSeconds) s, $($first.DurationSeconds) s)"
    Assert-True ([double] $guard.Journal[2].Seconds -eq -1) 'zonder duur is Seconds -1'
    Assert-True ($null -eq (Get-VmGuardFirstSuccess -Guard $null -DeployStarted $started) -and $null -eq (Get-VmGuardFirstSuccess -Guard $guard -DeployStarted $null)) 'zonder bewaker of zonder begin van de uitrol: $null'
}

# --- De sectie ---

function New-EvidenceFrom {
    param([hashtable] $Parts, [string[]] $Names = @('scm', 'applocker', 'host', 'boot', 'enforcement', 'canary-log', 'first-boot-log'))
    Reset-Fake -Parts $Parts
    return (Invoke-StartEvidenceRead -Session (New-Session) -Parts $Names)
}

Invoke-ImageTest -Name 'De sectie Opstart en AppLocker: de referentietijden, de tabel van de meldingen met de seconden na het opstarten, na het begin van de eerste-start-taak en na apply-profile, de blokken met metadata, de host en de opstartprestatie' -Action {
    $evidence = New-EvidenceFrom -Parts (New-AllStartParts)
    $result = New-PatternResult -CreateSeconds 126 -TimelineLines $slowTimeline -Canary 'never' -FirstCommand ([pscustomobject]@{ Description = 'probe uitvoeren'; AfterSeconds = 200; DurationSeconds = 30 })
    $result.StartEvidence = $evidence
    $text = @(Get-StartEvidenceSectionLine -Result $result) -join "`n"
    foreach ($needle in @(
            '#### Test-VM 1 (gallery galerij1, regio westeurope)',
            'De werkhypothese van de eigenaar (een trage of koude schijf of host laat AppIDSvc het beleid niet oppikken) is NIET gemeten.',
            'Het patroon van deze VM: vm-maken 2.1 min (traag t.o.v. 1.2 min); eerste 8001 +6 s na start eerste-start-taak',
            '(de 8001 uit de momentopname direct na de kanarie)',
            '7 van 7 delen gelezen.',
            '##### Meldingen over AppIDSvc en het stuurprogramma appid (System-logboek, Service Control Manager)',
            'Windows opgestart 2026-12-25 09:45:00Z; eerste start begon 2026-12-25 09:35:00Z; stap voor apply-profile klaar 2026-12-25 09:36:30Z; apply-profile klaar 2026-12-25 09:37:20Z; eerste start klaar 2026-12-25 09:37:30Z',
            '| Tijd (UTC) | Na opstarten | Na begin eerste-start-taak | Na apply-profile klaar | ID | Bron | Wat |',
            '| 2026-12-25 09:35:30Z | -570 s | +30 s | -110 s | 7040 | dienst | het starttype is gewijzigd; wijziging=demandstart>autostart |',
            '| 2026-12-25 09:45:39Z | +39 s | +639 s | +499 s | 7036 | stuurprogramma | de dienst of het stuurprogramma kwam in een andere toestand; toestand=running |',
            '| 2026-12-25 09:45:40Z | +40 s | +640 s | +500 s | 7036 | dienst | de dienst of het stuurprogramma kwam in een andere toestand; toestand=running |',
            '- nog 3 oudere meldingen niet getoond',
            '- Aantal per bron en ID: dienst:7036=1 dienst:7040=1 stuurprogramma:7036=1.',
            '##### AppLocker op schijf en in het register (alleen metadata)',
            'SRPV2 collectie=Exe enforcementmode=1 regels=12',
            'MAP C:\Windows\System32\AppLocker aantal=3',
            '##### Host-vingerafdruk (geen hostnamen of ID''s)',
            '- Pipeline: vm-maken 2.1 min (traag t.o.v. 1.2 min); wachten op de VM-agent 1.6 min; eerste geslaagde Run Command 3.3 min na het begin van de uitrol.',
            'CPU naam=Intel(R) Xeon(R) Platinum 8272CL CPU @ 2.60GHz logisch=4 sockets=1',
            'GASTPARAMETERS aantal=3 namen=HostName,PhysicalHostName,VirtualMachineName',
            '##### Opstartprestatie van Windows (eerste en tweede opstart)',
            'OPSTARTTIJD tijd=2026-12-25T09:46:00Z id=100 BootTime=48210',
            'SCMTIMEOUT tijd=2026-12-25T09:34:25Z id=7009 dienst=Slow_Service timeout=30000',
            'DEGRADATIE tijd=2026-12-25T09:36:01Z id=103 Name=WorstSvc')) {
        Assert-True ($text.Contains($needle)) "in de sectie: $needle`n$text"
    }
    Assert-True (-not $text.Contains('TIJD nu=') -and -not $text.Contains('EERSTESTART begon=')) 'de referentieregels staan niet dubbel in de blokken'
    Assert-True ($text.Contains('```text')) 'de blokken staan in een codeblok'

    $result.StartEvidence = $null
    Assert-Equal 0 @(Get-StartEvidenceSectionLine -Result $result).Count 'zonder evidentie (de VM bereikte de stap niet of het was geen auditronde) geen sectie'
}

Invoke-ImageTest -Name 'De sectie Opstart en AppLocker: de bestanden .AppLocker als tabel met de seconden na het opstarten, na het begin van de eerste-start-taak en na apply-profile klaar en voor, tijdens of na apply-profile' -Action {
    $result = New-PatternResult
    $result.StartEvidence = New-EvidenceFrom -Parts (New-AllStartParts)
    $text = @(Get-StartEvidenceSectionLine -Result $result) -join "`n"
    foreach ($needle in @(
            '| Bestand | Grootte (bytes) | LastWriteTime (UTC) | Na opstarten | Na begin eerste-start-taak | Na apply-profile klaar | Voor of na apply-profile |',
            '| AppCache.dat | 10240 | 2026-12-25 09:37:19Z | -461 s | +139 s | -1 s | tijdens apply-profile |',
            '| Appx | 0 | 2026-12-25 09:37:19Z | -461 s | +139 s | -1 s | tijdens apply-profile |',
            '| Exe.AppLocker | 2048 | 2026-12-25 09:51:54Z | +414 s | +1014 s | +874 s | na apply-profile |',
            'De bestanden .AppLocker zijn volgens de payload (stap 4b van de eerste start, image/payload/README.md) de omgezette regels van het beleid')) {
        Assert-True ($text.Contains($needle)) "in de tabel van de bestanden: $needle`n$text"
    }
    Assert-True (-not $text.Contains('BESTAND naam=') -and $text.Contains('MAP C:\Windows\System32\AppLocker aantal=3')) 'de bestanden staan niet ook in het blok, de rest van het deel wel'

    $reference = Get-StartEvidenceReference -Evidence $result.StartEvidence
    $at = { param([string] $Stamp) [datetime]::Parse($Stamp, [Globalization.CultureInfo]::InvariantCulture, $utc) }
    Assert-Equal 'voor de eerste start' (Get-StartApplyPhase -Time (& $at '2026-12-25T09:30:00Z') -Reference $reference) 'van voor het begin van de eerste-start-taak: van het vastleggen van het image'
    Assert-Equal 'voor apply-profile' (Get-StartApplyPhase -Time (& $at '2026-12-25T09:36:00Z') -Reference $reference) 'in de eerste start, voor apply-profile'
    Assert-Equal 'tijdens apply-profile' (Get-StartApplyPhase -Time (& $at '2026-12-25T09:37:20Z') -Reference $reference) 'precies op het einde van apply-profile telt als tijdens'
    Assert-Equal 'na apply-profile' (Get-StartApplyPhase -Time (& $at '2026-12-25T09:37:21Z') -Reference $reference) 'een seconde later: na'
    Assert-Equal 'onbekend' (Get-StartApplyPhase -Time $null -Reference $reference) 'zonder tijd'
    Assert-True ((Get-StartApplyPhase -Time (& $at '2026-12-25T09:37:21Z') -Reference $null) -match '^NIET vast te stellen \(de tijd van apply-profile is niet gelezen\)$') 'zonder referentie: NIET vast te stellen, met de reden'

    # Zonder het deel scm komen de referentietijden uit het deel boot of enforcement; zonder die alle drie zijn de tijden niet vast te stellen, maar de tabel staat er.
    $withoutScm = New-AllStartParts
    $withoutScm['scm'] = { New-Reply -StdOut '' -Success $false -Detail 'de VM antwoordt niet' }
    $viaBoot = New-PatternResult
    $viaBoot.StartEvidence = New-EvidenceFrom -Parts $withoutScm
    $viaBootText = @(Get-StartEvidenceSectionLine -Result $viaBoot) -join "`n"
    Assert-True ($viaBootText.Contains('| Exe.AppLocker | 2048 | 2026-12-25 09:51:54Z | +414 s | +1014 s | +874 s | na apply-profile |')) 'zonder scm: de referentietijden komen uit het deel boot'
    $noReference = New-AllStartParts
    foreach ($name in 'scm', 'boot', 'enforcement') { $noReference[$name] = { New-Reply -StdOut '' -Success $false -Detail 'de VM antwoordt niet' } }
    $none = New-PatternResult
    $none.StartEvidence = New-EvidenceFrom -Parts $noReference
    $noneText = @(Get-StartEvidenceSectionLine -Result $none) -join "`n"
    Assert-True ($noneText.Contains('| Exe.AppLocker | 2048 | 2026-12-25 09:51:54Z | - | - | - | NIET vast te stellen (de tijd van apply-profile is niet gelezen) |')) "zonder referentietijden: streepjes en NIET vast te stellen`n$noneText"
}

Invoke-ImageTest -Name 'De sectie Opstart en AppLocker: de staat van de kanarie (elk veld, de ladder, de bestanden en de stappen van de eerste start) met de seconden na het opstarten en een samenvatting van wat de kanarie zegt' -Action {
    $result = New-PatternResult
    $result.StartEvidence = New-EvidenceFrom -Parts (New-AllStartParts)
    $text = @(Get-StartEvidenceSectionLine -Result $result) -join "`n"
    foreach ($needle in @(
            '##### De kanarie van het image bij het opstarten (state\enforcement.json, het bewijs van de eerste start en de bestanden; alleen lezen)',
            '- Samengevat: de staat is blocked; 26 pogingen; de eerste blokkade kwam 414 s na het opstarten van Windows; hersteld na de stap service-restart; de staat geldt voor de huidige opstart (bootTime is gelijk aan de start van Windows, op 5 seconden).',
            '| Veld | Waarde | Na opstarten |',
            '| schemaVersion | 1 | - |',
            '| state | blocked | - |',
            '| bootTime | 2026-12-25T09:45:00Z | +0 s |',
            '| startedTime | 2026-12-25T09:45:47Z | +47 s |',
            '| time | 2026-12-25T09:52:09Z | +429 s |',
            '| blockedAfterSeconds | 414 | - |',
            '| repairedBy | service-restart | - |',
            '| diagnose | canary n=26 blocked | - |',
            '**ladder** (2 elementen):',
            '| Nr | step | ok | after | detail |',
            '| 1 | converter-task | true | 300 | aanzetten_ok;_starten_ok |',
            '| 2 | service-restart | true | 372 | sc_stop_0;_gestopt_ja;_sc_start_0;_dienst_Running;_taak_ok |',
            '| Bestand | Map | Grootte (bytes) | LastWriteTime (UTC) | Na opstarten | Na begin eerste-start-taak | Na apply-profile klaar |',
            '| enforcement.json | state | 612 | 2026-12-25 09:52:09Z | +429 s | +1029 s | +889 s |',
            '| boot-canary.log | logs | 4096 | 2026-12-25 09:52:10Z | +430 s | +1030 s | +890 s |',
            '| first-boot.log | logs | - | NIET gelezen: het bestand bestaat niet | - | - | - |',
            'De stappen van de eerste start (first-boot.json; de stap applocker-proof is het bewijs van de omzetting, stap 4b):',
            '| Stap | Status | Code | Tijd (UTC) | Na begin eerste-start-taak | Na apply-profile klaar |',
            '| join | success | joined | 2026-12-25 09:35:30Z | +30 s | -110 s |',
            '| applocker-proof | success | repaired-converter-task | 2026-12-25 09:37:28Z | +148 s | +8 s |')) {
        Assert-True ($text.Contains($needle)) "in de sectie van de kanarie: $needle`n$text"
    }
    Assert-True ($text.Contains('after is het aantal seconden sinds het begin van de pogingen van de kanarie (niet sinds het opstarten)')) 'de uitleg van after: niet sinds het opstarten'
}

Invoke-ImageTest -Name 'Het opstartpatroon: de uitkomst van de kanarie van het image zelf (state\enforcement.json: de staat, de eerste blokkade en de herstelstap) staat erin als de evidentie er is, ook in de rij bovenaan de samenvatting; zonder evidentie of zonder staat niets' -Action {
    $result = New-PatternResult -CreateSeconds 126 -TimelineLines $slowTimeline -Canary 'never'
    $without = Get-StartPatternText -Pattern (Get-StartPattern -Result $result)
    Assert-True ($without.EndsWith('kanarie: handhaaft NIET (nooit geblokkeerd)') -and -not $without.Contains('bootkanarie')) 'zonder evidentie: geen bootkanarie'
    $result.StartEvidence = New-EvidenceFrom -Parts (New-AllStartParts)
    $text = Get-StartPatternText -Pattern (Get-StartPattern -Result $result)
    Assert-True ($text.EndsWith('kanarie: handhaaft NIET (nooit geblokkeerd); bootkanarie van het image: blocked, eerste blokkade +414 s na het opstarten, hersteld na stap service-restart')) "de bootkanarie staat achter de kanarie van de pipeline`n$text"
    $rows = @(Get-StartPatternRow -Results @($result))
    Assert-True ($rows[1].Text.Contains('bootkanarie van het image: blocked, eerste blokkade +414 s na het opstarten, hersteld na stap service-restart') -and -not $rows[1].Text.Contains('|')) 'ook in de rij Opstartpatroon bovenaan de samenvatting, zonder | in de tekst'
    Assert-Equal 'blocked, eerste blokkade +414 s na het opstarten, hersteld na stap service-restart' (Get-StartImageCanaryText -Evidence $result.StartEvidence) 'de korte tekst'
    Assert-Equal '' (Get-StartImageCanaryText -Evidence $null) 'zonder evidentie leeg'

    $reference = $enforcementLines[0..2]
    $never = New-AllStartParts
    $never['enforcement'] = New-StartPartText -Part 'enforcement' -Lines @($reference + @('STAAT state=never', 'STAAT bootTime=2026-12-25T09:45:00Z', 'STAAT blockedAfterSeconds=null', 'STAAT repairedBy=null'))
    Assert-Equal 'never, nooit geblokkeerd' (Get-StartImageCanaryText -Evidence (New-EvidenceFrom -Parts $never)) 'de staat never: nooit geblokkeerd, geen herstelstap'
    $fast = New-AllStartParts
    $fast['enforcement'] = New-StartPartText -Part 'enforcement' -Lines @($reference + @('STAAT state=blocked', 'STAAT bootTime=2026-12-25T09:45:00Z', 'STAAT blockedAfterSeconds=61', 'STAAT repairedBy=null'))
    Assert-Equal 'blocked, eerste blokkade +61 s na het opstarten' (Get-StartImageCanaryText -Evidence (New-EvidenceFrom -Parts $fast)) 'een snelle VM: geblokkeerd zonder herstelstap'
    $other = New-AllStartParts
    $other['enforcement'] = New-StartPartText -Part 'enforcement' -Lines @($reference + @('STAAT state=blocked', 'STAAT bootTime=2026-12-25T08:00:00Z', 'STAAT blockedAfterSeconds=61'))
    Assert-Equal 'blocked, eerste blokkade +61 s na het opstarten, NIET van deze opstart' (Get-StartImageCanaryText -Evidence (New-EvidenceFrom -Parts $other)) 'een staat van een andere opstart staat er als NIET van deze opstart'
    $noState = New-AllStartParts
    $noState['enforcement'] = New-StartPartText -Part 'enforcement' -Lines @('STAAT niet gelezen (het bestand bestaat niet)')
    Assert-Equal '' (Get-StartImageCanaryText -Evidence (New-EvidenceFrom -Parts $noState)) 'zonder staat (een image zonder kanarie bij het opstarten) niets'
    $unread = New-AllStartParts
    $unread['enforcement'] = { New-Reply -StdOut '' -Success $false -Detail 'de VM antwoordt niet' }
    Assert-Equal '' (Get-StartImageCanaryText -Evidence (New-EvidenceFrom -Parts $unread)) 'zonder het deel niets'
}

Invoke-ImageTest -Name 'De sectie Opstart en AppLocker: het logboek van de kanarie en het AppLocker-bewijs uit first-boot.log op volle breedte in een codeblok (geen tabel), met het nummer, de tijd en de seconden na het opstarten en na het begin van de eerste-start-taak en apply-profile klaar' -Action {
    $result = New-PatternResult
    $result.StartEvidence = New-EvidenceFrom -Parts (New-AllStartParts)
    $text = @(Get-StartEvidenceSectionLine -Result $result) -join "`n"
    foreach ($needle in @(
            '##### Logboek van de kanarie bij het opstarten (logs\boot-canary.log, de laatste regels, op volle breedte)',
            '- boot-canary.log, de laatste regels: 6 regels in het logboek; hieronder 6 regels op volle breedte (regel 0 tot en met 5 van 6), gelezen in 1 aanroep(en)',
            '0 2026-12-25 09:45:47Z [opstart +47 s] kanarie: elke 20 seconden cmd.exe /c exit 42 als de student',
            '2 2026-12-25 09:49:50Z [opstart +290 s] [WARN] geen blokkade na 4 minuten; de herstelladder: converter-task, service-restart, gpupdate',
            '3 2026-12-25 09:51:00Z [opstart +360 s] herstelstap service-restart: ok (sc stop 0; gestopt ja; sc start 0; dienst Running; taak ok)',
            '4 2026-12-25 09:51:54Z [opstart +414 s] canary n=26 blocked sb=414 sa=800 svc=Running s=1260 r=- t=414 blocked Running',
            '##### Eerste start: het AppLocker-bewijs (stap 4b) in logs\first-boot.log, op volle breedte',
            '- first-boot.log, de regels over AppLocker en stap 4b: 40 regels in het logboek; na het filter op AppLocker en het bewijs van de omzetting',
            '4 regels; hieronder 4 regels op volle breedte (regel 0 tot en met 3 van 4)',
            '2 2026-12-25 09:37:27Z [eerste-start-taak +147 s; apply-profile klaar +7 s] applocker: stap converter-task: ok (aanzetten ok; starten ok)',
            '3 2026-12-25 09:37:28Z [eerste-start-taak +148 s; apply-profile klaar +8 s] applocker: bewijs geleverd: repaired-converter-task na 7 seconden (omgezet via 8001 +6 s)')) {
        Assert-True ($text.Contains($needle)) "in de logboeken: $needle`n$text"
    }
    Assert-True ($text -notmatch '\| Tijd \(UTC\) \| Na opstarten \| Regel \|' -and $text -notmatch '\| Tijd \(UTC\) \| Na begin eerste-start-taak \| Na apply-profile klaar \| Regel \|') 'de logboeken zijn geen tabel meer'
    Assert-True ($text -match '(?s)##### Logboek van de kanarie bij het opstarten.*```text\r?\n0 2026-12-25 09:45:47Z.*```.*##### Eerste start: het AppLocker-bewijs.*```text\r?\n0 2026-12-25 09:35:00Z') 'elk logboek staat in een codeblok'
    $order = @('Meldingen over AppIDSvc', 'AppLocker op schijf en in het register', 'De kanarie van het image bij het opstarten', 'Logboek van de kanarie bij het opstarten', 'Eerste start: het AppLocker-bewijs', 'Host-vingerafdruk', 'Opstartprestatie van Windows') | ForEach-Object { $text.IndexOf($_) }
    Assert-True (@($order | Where-Object { $_ -lt 0 }).Count -eq 0 -and (($order | Sort-Object) -join ',') -eq ($order -join ',')) "de secties staan in deze volgorde: de meldingen, AppLocker op schijf, de staat van de kanarie, het logboek van de kanarie, het bewijs van de eerste start, de host, de opstartprestatie ($($order -join ','))"

    # Een lange regel staat er helemaal in (ruim boven de 200 tekens van de tabelcel van eerder), ook met een | erin.
    $longText = 'applocker: stap converter-task: ok; Srp\Gp: geen waarden; SrpV2: Exe 1 5 12 | Registry.pol (machine): 2048 B; gpt.ini (machine): versie 5, 2 extensies; ' + ('rest van de regel ' * 25) + 'EINDE-VAN-DE-REGEL'
    $answers = New-AllStartParts
    $answers['first-boot-log'] = New-LogPageAnswer -Name 'first-boot.log' -Filter 'applocker' -Total 40 -Rows @(('L 7 2026-12-25T09:37:27Z ' + $longText))
    $wide = New-PatternResult
    $wide.StartEvidence = New-EvidenceFrom -Parts $answers
    $wideText = @(Get-StartEvidenceSectionLine -Result $wide) -join "`n"
    $wideLine = @($wideText -split "`n" | Where-Object { $_.Contains('EINDE-VAN-DE-REGEL') })
    Assert-True ($wideLine.Count -eq 1 -and $wideLine[0].Length -gt 500 -and $wideLine[0].Contains($longText) -and -not $wideLine[0].EndsWith('...')) "een lange regel staat er helemaal in, met de | en zonder inkorten ($(@($wideLine | ForEach-Object { $_.Length }) -join ','))"
}

Invoke-ImageTest -Name 'De sectie Opstart en AppLocker: een ander formaat van enforcement.json en first-boot.log (een nieuw veld, een geneste waarde, een andere tekst van het bewijs, geen ladder) breekt niets: elk veld en elke regel staat er' -Action {
    $answers = New-AllStartParts
    $answers['enforcement'] = New-StartPartText -Part 'enforcement' -Lines @(
        'TIJD nu=2026-12-25T10:00:00Z'
        'OPSTART tijd=2026-12-25T09:45:00Z'
        'EERSTESTART begon=2026-12-25T09:35:00Z klaar=2026-12-25T09:37:30Z apply=2026-12-25T09:37:20Z vorige=2026-12-25T09:36:30Z opstart=2026-12-25T09:34:00Z'
        'STAAT schemaVersion=2'
        'STAAT phase=boot'
        'STAAT state=blocked'
        'STAAT bootTime=2026-12-25T09:45:00Z'
        'STAAT attempts=3'
        'STAAT blockedAfterSeconds=61'
        'STAAT repairedBy=null'
        'STAAT diagnose=(leeg)'
        'STAAT ladder=(lege lijst)'
        'STAAT filesFresh=true'
        'STAAT proof.via=files'
        'STAAT proof.detail=(object)'
        'STAAT tags=a,b'
        'LIJST freshness 1 file=Exe.AppLocker ageSeconds=12 verdict=fresh'
        'BESTAND naam=enforcement.json map=state grootte=700 tijd=2026-12-25T09:46:10Z') -Json '{"ok":true,"part":"enforcement","fields":11,"files":1,"items":1,"steps":0,"limited":false}'
    $answers['first-boot-log'] = New-LogPageAnswer -Name 'first-boot.log' -Filter 'applocker' -Total 12 -Rows @(
        'L 0 2026-12-25T09:37:25Z applocker: bewijs: bestanden vers (Exe.AppLocker +4 s na het begin van stap 4)'
        'L 1 - een regel zonder tijd over AppLocker')
    $result = New-PatternResult
    $result.StartEvidence = New-EvidenceFrom -Parts $answers
    Assert-True ($result.StartEvidence.Ok) 'alle delen zijn geldig'
    $text = @(Get-StartEvidenceSectionLine -Result $result) -join "`n"
    foreach ($needle in @(
            '- Samengevat: de staat is blocked; 3 pogingen; de eerste blokkade kwam 61 s na het opstarten van Windows; zonder herstelstap; de staat geldt voor de huidige opstart',
            '| schemaVersion | 2 | - |',
            '| repairedBy | null | - |',
            '| ladder | (lege lijst) | - |',
            '| filesFresh | true | - |',
            '| proof.via | files | - |',
            '| proof.detail | (object) | - |',
            '| tags | a,b | - |',
            '**freshness** (1 elementen):',
            '| Nr | file | ageSeconds | verdict |',
            '| 1 | Exe.AppLocker | 12 | fresh |',
            '0 2026-12-25 09:37:25Z [eerste-start-taak +145 s; apply-profile klaar +5 s] applocker: bewijs: bestanden vers (Exe.AppLocker +4 s na het begin van stap 4)',
            '1 - een regel zonder tijd over AppLocker')) {
        Assert-True ($text.Contains($needle)) "in het andere formaat: $needle`n$text"
    }
    Assert-True (-not $text.Contains('hersteld na de stap')) 'zonder herstelstap staat er geen herstelstap'

    # Een staat die niet voor de huidige opstart geldt (een andere bootTime) staat er als NIET van deze opstart.
    $other = New-AllStartParts
    $other['enforcement'] = New-StartPartText -Part 'enforcement' -Lines @(($enforcementLines | ForEach-Object { $_ -replace '^STAAT bootTime=.*$', 'STAAT bootTime=2026-12-25T08:00:00Z' })) -Json '{"ok":true,"part":"enforcement","fields":10,"files":2,"items":2,"steps":3,"limited":false}'
    $stale = New-PatternResult
    $stale.StartEvidence = New-EvidenceFrom -Parts $other
    $staleText = @(Get-StartEvidenceSectionLine -Result $stale) -join "`n"
    Assert-True ($staleText.Contains('de staat geldt NIET voor de huidige opstart (bootTime 2026-12-25 08:00:00Z, Windows startte op 2026-12-25 09:45:00Z)')) "een andere opstart: de staat geldt er niet voor`n$staleText"
}

Invoke-ImageTest -Name 'De sectie Opstart en AppLocker: het bewijs van stap 4b uit first-boot.json (appLockerProof): result, code, via, seconds, since, finished, convertedTime en de herstelstappen, met de seconden ten opzichte van de opstart; ontbreekt het veld (een oudere versie) dan zegt de sectie dat, en zonder regel van het script staat het als NIET gelezen' -Action {
    $withProof = @(($enforcementLines | Where-Object { $_ -notlike 'EERSTESTAP *' }) + @(
            'BEWIJS4B result=pending-after-restart code=applocker-conversion-failed via=ladder seconden=380 sinds=2026-12-25T09:36:30Z klaar=2026-12-25T09:42:50Z omgezet=- stappen=3'
            'BEWIJS4B-STAP 1 stap=converter-task ok=ja na=25 detail=aanzetten ok; starten ok'
            'BEWIJS4B-STAP 2 stap=gpupdate ok=ja na=70 detail=gpupdate 0; wachten tot AppIDSvc 140 s draait'
            'BEWIJS4B-STAP 3 stap=service-restart ok=nee na=225 detail=NIET uitgevoerd: pid 4812 gelijk'
            'EERSTESTAP naam=applocker-proof status=success code=applocker-conversion-failed tijd=2026-12-25T09:42:50Z'))
    $answers = New-AllStartParts
    $answers['enforcement'] = New-StartPartText -Part 'enforcement' -Lines $withProof
    $result = New-PatternResult
    $result.StartEvidence = New-EvidenceFrom -Parts $answers
    $text = @(Get-StartEvidenceSectionLine -Result $result) -join "`n"
    foreach ($needle in @(
            'Het bewijs van stap 4b (appLockerProof in first-boot.json)',
            'pending-after-restart dat de omzetting binnen de ladder niet is gezien',
            '| result | pending-after-restart | - | - |',
            '| code | applocker-conversion-failed | - | - |',
            '| via | ladder | - | - |',
            '| seconds | 380 | - | - |',
            '| since | 2026-12-25 09:36:30Z |',
            '| finished | 2026-12-25 09:42:50Z |',
            '| convertedTime | null: geen omgezet bestand gezien | - | - |',
            '| Nr | Stap | Gelukt | Na (s) | Detail |',
            '| 1 | converter-task | ja | 25 | aanzetten ok; starten ok |',
            '| 2 | gpupdate | ja | 70 | gpupdate 0; wachten tot AppIDSvc 140 s draait |',
            '| 3 | service-restart | nee | 225 | NIET uitgevoerd: pid 4812 gelijk |')) {
        Assert-True ($text.Contains($needle)) "het bewijs van stap 4b: $needle`n$text"
    }
    Assert-True ($text.IndexOf('Het bewijs van stap 4b (appLockerProof') -lt $text.IndexOf('De stappen van de eerste start (first-boot.json')) 'het bewijs staat voor de stappen van de eerste start'

    $proven = New-AllStartParts
    $proven['enforcement'] = New-StartPartText -Part 'enforcement' -Lines @(($enforcementLines | Where-Object { $_ -notlike 'EERSTESTAP *' }) + @('BEWIJS4B result=proven code=applied via=files seconden=6 sinds=2026-12-25T09:37:20Z klaar=2026-12-25T09:37:26Z omgezet=2026-12-25T09:37:25Z stappen=0'))
    $provenResult = New-PatternResult
    $provenResult.StartEvidence = New-EvidenceFrom -Parts $proven
    $provenText = @(Get-StartEvidenceSectionLine -Result $provenResult) -join "`n"
    Assert-True ($provenText.Contains('| result | proven | - | - |') -and $provenText -match '\| convertedTime \| 2026-12-25 09:37:25Z \|' -and $provenText.Contains('Het bewijs had geen herstelstappen')) "proven zonder stappen`n$provenText"

    $older = New-AllStartParts
    $older['enforcement'] = New-StartPartText -Part 'enforcement' -Lines @(($enforcementLines | Where-Object { $_ -notlike 'EERSTESTAP *' }) + @('BEWIJS4B ontbreekt: first-boot.json heeft geen appLockerProof (de stap is nog niet gedaan, of het image is van voor deze eigenschap)'))
    $olderResult = New-PatternResult
    $olderResult.StartEvidence = New-EvidenceFrom -Parts $older
    $olderText = @(Get-StartEvidenceSectionLine -Result $olderResult) -join "`n"
    Assert-True ($olderText.Contains('Het bewijs van stap 4b (appLockerProof in first-boot.json): ontbreekt: first-boot.json heeft geen appLockerProof') -and -not $olderText.Contains('| result |')) "een oudere versie: de sectie zegt dat het veld ontbreekt`n$olderText"

    $none = New-AllStartParts
    $noneResult = New-PatternResult
    $noneResult.StartEvidence = New-EvidenceFrom -Parts $none
    $noneText = @(Get-StartEvidenceSectionLine -Result $noneResult) -join "`n"
    Assert-True ($noneText.Contains('Het bewijs van stap 4b (appLockerProof in first-boot.json): NIET gelezen: het script gaf er geen regel over')) "zonder regel van het script: NIET gelezen`n$noneText"
}

Invoke-ImageTest -Name 'De sectie Opstart en AppLocker: de kanarie of het logboek dat er niet is (een image zonder kanarie bij het opstarten) staat als NIET gelezen met de reden, ook zonder geslaagde eerste start' -Action {
    $answers = New-AllStartParts
    $answers['enforcement'] = New-StartPartText -Part 'enforcement' -Lines @('TIJD nu=2026-12-25T10:00:00Z', 'OPSTART tijd=2026-12-25T09:45:00Z', 'EERSTESTART niet gelezen (first-boot.json bestaat niet)', 'STAAT niet gelezen (het bestand bestaat niet)', 'BESTAND naam=enforcement.json map=state niet gelezen (het bestand bestaat niet)') -Json '{"ok":true,"part":"enforcement","fields":0,"files":0,"items":0,"steps":0,"limited":false}'
    $answers['canary-log'] = New-LogPageAnswer -Name 'boot-canary.log' -Total 0 -Read $false -Notes @('niet gelezen (het bestand bestaat niet)')
    $answers['first-boot-log'] = New-LogPageAnswer -Name 'first-boot.log' -Filter 'applocker' -Total 9 -Notes @('geen regel (het logboek is leeg of geen regel past bij het filter)')
    $result = New-PatternResult
    $result.StartEvidence = New-EvidenceFrom -Parts $answers
    $text = @(Get-StartEvidenceSectionLine -Result $result) -join "`n"
    foreach ($needle in @(
            '- NIET gelezen: state\enforcement.json: het bestand bestaat niet.',
            '| enforcement.json | state | - | NIET gelezen: het bestand bestaat niet | - | - | - |',
            '- NIET gelezen (boot-canary.log, de laatste regels): het bestand bestaat niet. Een image zonder dit logboek (of een eerste start die nog niet liep) heeft het niet.',
            '- first-boot.log, de regels over AppLocker en stap 4b: 9 regels in het logboek; na het filter op AppLocker en het bewijs van de omzetting',
            '0 regels; hieronder 0 regels op volle breedte (geen regels)',
            '- geen regel (het logboek is leeg of geen regel past bij het filter).')) {
        Assert-True ($text.Contains($needle)) "zonder kanarie: $needle`n$text"
    }
    Assert-Equal 0 @(Get-StartEvidenceWarning -Evidence $result.StartEvidence).Count 'een bestand dat er niet is, is geen mislukt deel: er is geen waarschuwing'

    $unread = New-AllStartParts
    foreach ($name in 'enforcement', 'canary-log', 'first-boot-log') { $unread[$name] = { New-Reply -StdOut '' -Success $false -Detail 'de VM antwoordt niet' } }
    $none = New-PatternResult
    $none.StartEvidence = New-EvidenceFrom -Parts $unread
    $noneText = @(Get-StartEvidenceSectionLine -Result $none) -join "`n"
    Assert-True ($noneText -match '(?s)##### De kanarie van het image bij het opstarten.*- NIET gelezen: de Run Command mislukte: de VM antwoordt niet\..*##### Logboek van de kanarie bij het opstarten.*- NIET gelezen: de Run Command mislukte: de VM antwoordt niet\..*##### Eerste start: het AppLocker-bewijs.*- NIET gelezen: de Run Command mislukte: de VM antwoordt niet\.') 'drie delen die niet te lezen waren: elk NIET gelezen met de reden'
    $warning = @(Get-StartEvidenceWarning -Evidence $none.StartEvidence)
    Assert-True ($warning.Count -eq 1 -and $warning[0].Contains('enforcement (de Run Command mislukte: de VM antwoordt niet)') -and $warning[0].Contains('canary-log (') -and $warning[0].Contains('first-boot-log (')) 'de waarschuwing noemt de drie delen'
    Assert-Equal '4 van 7 delen gelezen (NIET gelezen: enforcement, canary-log, first-boot-log)' (Get-StartEvidenceStatusText -Evidence $none.StartEvidence) 'de status'
}

Invoke-ImageTest -Name 'De sectie Opstart en AppLocker: een deel dat niet gelezen is staat als NIET gelezen met de reden, een melding van meer dan een ID krijgt een uitleg en wat een e-mailadres lijkt is gemaskeerd' -Action {
    $answers = New-AllStartParts
    $answers['scm'] = { New-Reply -StdOut '' -Success $false -Detail 'de VM antwoordt niet' }
    $answers['boot'] = New-StartPartText -Part 'boot' -Lines @('TIJD nu=2026-12-25T10:00:00Z', ('PRESTATIE gelezen: opstarttijden=0 ' + $mail)) -Json '{"ok":true,"part":"boot","boot":0,"degradation":0,"timeouts":0,"limited":true}'
    $evidence = New-EvidenceFrom -Parts $answers
    $result = New-PatternResult
    $result.StartEvidence = $evidence
    $text = @(Get-StartEvidenceSectionLine -Result $result) -join "`n"
    Assert-True ($text.Contains('6 van 7 delen gelezen') -and $text.Contains('NIET gelezen: scm')) "de status noemt het deel dat niet gelezen is`n$text"
    Assert-True ($text -match "(?s)##### Meldingen over AppIDSvc.*- NIET gelezen: de Run Command mislukte: de VM antwoordt niet\. Er zijn dus geen tijden") 'het deel scm: NIET gelezen met de reden en wat er dus ontbreekt'
    Assert-True ($text.Contains('<upn>') -and -not $text.Contains('jan.jansen')) 'een e-mailadres is gemaskeerd'
    Assert-True ($text.Contains('het script heeft regels weggelaten')) 'een deel met limited zegt dat het regels wegliet'
    $warning = @(Get-StartEvidenceWarning -Evidence $evidence)
    Assert-True ($warning.Count -eq 1 -and $warning[0].Contains('scm (de Run Command mislukte: de VM antwoordt niet)') -and $warning[0].Contains('NIET gemeten')) 'de waarschuwing noemt scm'

    $scm = ConvertFrom-StartEvidenceScm -Part (Get-StartEvidencePart -Evidence (New-EvidenceFrom -Parts (New-AllStartParts)) -Name 'scm')
    Assert-True ($scm.Read -and $scm.Rows.Count -eq 3 -and $scm.Boot -is [datetime] -and $scm.Started -is [datetime] -and $scm.Previous -is [datetime]) 'het deel scm als object'
    Assert-True (-not (ConvertFrom-StartEvidenceScm -Part $null).Read -and -not (ConvertFrom-StartEvidenceScm -Part ([pscustomobject]@{ Ok = $false; Lines = @() })).Read) 'zonder deel of met een mislukt deel is het niet gelezen'
    Assert-Equal '+45 s' (Format-StartOffset -Time ([datetime]::Parse('2026-12-25T10:00:45Z', [Globalization.CultureInfo]::InvariantCulture, $utc)) -Reference ([datetime]::Parse('2026-12-25T10:00:00Z', [Globalization.CultureInfo]::InvariantCulture, $utc))) 'een offset'
    Assert-Equal '-' (Format-StartOffset -Time $null -Reference $null) 'zonder tijd een streepje'
    Assert-Equal 'onbekend ID' (Get-StartScmMeaning -Id '1') 'een onbekend ID'
}

Invoke-ImageTest -Name 'De sectie Opstart en AppLocker: wat een e-mailadres, een GUID of een profielmap lijkt in de staat of de logboeken van de kanarie is gemaskeerd en een | in een regel van een logboek blijft staan (codeblok, geen tabel)' -Action {
    $answers = New-AllStartParts
    $dirty = 'STAAT diagnose=' + $usersRoot + 'jan.jansen\x ' + $mail + ' | 00000000-0000-0000-0000-000000000803'
    $answers['enforcement'] = New-StartPartText -Part 'enforcement' -Lines @($dirty, 'LIJST ladder 1 step=x ok=true after=1 detail=' + $mail) -Json '{"ok":true,"part":"enforcement","fields":1,"files":0,"items":1,"steps":0,"limited":false}'
    $answers['canary-log'] = New-LogPageAnswer -Name 'boot-canary.log' -Rows @(('L 0 2026-12-25T09:46:00Z regel met een pijp | en ' + $mail + ' en ' + $usersRoot + 'jan.jansen\y'))
    $result = New-PatternResult
    $result.StartEvidence = New-EvidenceFrom -Parts $answers
    $text = @(Get-StartEvidenceSectionLine -Result $result) -join "`n"
    Assert-True ($text -notmatch 'jan\.jansen' -and $text -notmatch 'example\.com' -and $text -notmatch '00000000-0000-0000-0000-000000000803') "niets lekt in de sectie`n$text"
    Assert-True ($text.Contains('<upn>') -and $text.Contains('<id>')) 'de maskers staan erin'
    Assert-True ($text.Contains('0 2026-12-25 09:46:00Z [opstart +60 s] regel met een pijp | en <upn> en ' + $usersRoot + '<user>\y')) "een | in de regel van het logboek blijft staan en de rest is gemaskeerd (het is een codeblok, geen tabel)`n$text"
}

Invoke-ImageTest -Name 'De kanarie van het image in een gehandhaafde bouw (Read-ImageCanaryEvidence, Get-ImageCanaryState, Get-ImageCanaryProblem): alleen het deel enforcement bij een staat blocked van deze opstart, anders ook de twee logboeken; never, een andere opstart en een deel dat niet gelezen is zijn een probleem; de sectie toont alleen wat gelezen is en zegt waarom de rest ontbreekt' -Action {
    # Goed: blocked, van deze opstart (bootTime gelijk aan de start van Windows).
    Reset-Fake
    $good = Read-ImageCanaryEvidence -Session (New-Session)
    Assert-Equal 1 $script:FakeCalls.Count 'een Run Command: alleen het deel enforcement'
    Assert-True ($good.Subset -eq $true -and $good.Ok -and @($good.Parts).Count -eq 1 -and $good.Parts[0].Part -eq 'enforcement') 'een deelverzameling met alleen dat deel'
    $state = Get-ImageCanaryState -Evidence $good
    Assert-True ($state.Read -and $state.Blocked -and $state.Current -eq $true -and $state.State -eq 'blocked' -and $state.Seconds -eq '414') "blocked, van deze opstart, 414 seconden na het opstarten ($($state | ConvertTo-Json -Compress))"
    Assert-Equal 0 @(Get-ImageCanaryProblem -Canary $state).Count 'dan is er geen probleem'
    $result = New-PatternResult
    $result.StartEvidence = $good
    $text = @(Get-StartEvidenceSectionLine -Result $result) -join "`n"
    Assert-True ($text.Contains('GEHANDHAAFDE BOUW: de pipeline leest hier alleen wat de kanarie van het IMAGE zelf bij het opstarten bewees') -and $text.Contains('##### De kanarie van het image bij het opstarten') -and -not $text.Contains('Meldingen over AppIDSvc') -and -not $text.Contains('Host-vingerafdruk') -and -not $text.Contains('AppLocker op schijf en in het register') -and -not $text.Contains('Opstartprestatie van Windows')) "de sectie toont alleen het gelezen deel en laat de delen van de auditronde weg (geen sectie met NIET gelezen)`n$text"
    Assert-True ((Get-StartEvidenceStatusText -Evidence $good) -eq '1 van 1 delen gelezen') 'de status telt alleen wat is gevraagd'

    # never: de staat is niet blocked; de twee logboeken worden erbij gelezen (de Run Command voor elk een pagina).
    $never = New-AllStartParts
    $neverLines = @($enforcementLines | Where-Object { $_ -notmatch '^STAAT (state|blockedAfterSeconds|repairedBy)=' }) + 'STAAT state=never'
    $never['enforcement'] = New-StartPartText -Part 'enforcement' -Lines $neverLines
    Reset-Fake -Parts $never
    $bad = Read-ImageCanaryEvidence -Session (New-Session)
    Assert-Equal 3 $script:FakeCalls.Count 'drie Run Commands: het deel enforcement en de twee logboeken'
    Assert-Equal 'enforcement,canary-log,first-boot-log' (@($bad.Parts | ForEach-Object { $_.Part }) -join ',') 'de delen in volgorde'
    $badState = Get-ImageCanaryState -Evidence $bad
    Assert-True ($badState.Read -and -not $badState.Blocked -and $badState.State -eq 'never') 'de staat is never'
    $problem = @(Get-ImageCanaryProblem -Canary $badState)
    Assert-True ($problem.Count -eq 1 -and $problem[0].StartsWith("De kanarie van het image (de taak RISE Boot Canary) staat op 'never' in plaats van blocked")) "een probleem met de staat: $($problem -join ' | ')"

    # Een staat van een andere opstart: blocked, maar bootTime wijkt meer dan 5 seconden af van de start van Windows.
    $stale = New-AllStartParts
    $stale['enforcement'] = New-StartPartText -Part 'enforcement' -Lines @($enforcementLines | ForEach-Object { $_ -replace '^STAAT bootTime=.*$', 'STAAT bootTime=2026-12-25T08:00:00Z' })
    Reset-Fake -Parts $stale
    $old = Read-ImageCanaryEvidence -Session (New-Session)
    Assert-Equal 3 $script:FakeCalls.Count 'ook dan de twee logboeken erbij'
    $oldState = Get-ImageCanaryState -Evidence $old
    Assert-True ($oldState.Blocked -and $oldState.Current -eq $false) 'blocked maar niet van deze opstart'
    Assert-True (@(Get-ImageCanaryProblem -Canary $oldState)[0].StartsWith('De staat van de kanarie van het image (blocked) geldt niet voor deze opstart van Windows')) 'een probleem met de reden'

    # Niet gelezen: het deel enforcement gaf geen geldig antwoord, of er is geen evidentie.
    $missing = New-AllStartParts
    $missing['enforcement'] = 'geen resultaatregel'
    Reset-Fake -Parts $missing
    $unread = Read-ImageCanaryEvidence -Session (New-Session)
    $unreadState = Get-ImageCanaryState -Evidence $unread
    Assert-True (-not $unreadState.Read -and $unreadState.Detail) 'niet gelezen, met de reden'
    Assert-True (@(Get-ImageCanaryProblem -Canary $unreadState)[0].Contains('is niet gelezen')) 'een probleem: niet gelezen'
    Assert-True (@(Get-ImageCanaryProblem -Canary (Get-ImageCanaryState -Evidence $null))[0].Contains('is niet gelezen (de kanarie van het image is niet gelezen)')) 'zonder evidentie ook'
}

Write-TestSummary
