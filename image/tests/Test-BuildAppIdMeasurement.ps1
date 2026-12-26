Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Get-ImageRoot) 'build\PostBuild.Lib.ps1')

# De meting van de dienst Application Identity midden in een examen (postBuild.experiment = appid-meting), kant van de pipeline (AppIdMeasurement.Lib.ps1 en de regel in de tabel van Experiment.Lib.ps1): de kopregel en het
# resultaatbestand van runcommand\Run-AppIdMeasurement.ps1 strikt gelezen, de antwoorden op de vier vragen, het oordeel (applied of partial), de sectie met de tabel per stap, de aanroep met een nep-Run Command (de kopregel,
# de stukken van het bestand, de tijdlijn met de gebeurtenissen 8001) en de keten via de tabel (de haak Run, Effect, Outcome, Compare en Section). De uitvoer van het script komt van het ECHTE script, dat hier in dezelfde sessie
# draait met nepbronnen en een nepklok (de wereld is nagemaakt naar Test-RuntimeAppIdMeasurement.vm.ps1 van de eigenaar van de payload): dat vangt elke wijziging van het formaat van het script. NIET gemeten: het echte
# stoppen, starten en laten crashen van appidsvc op een VM, en de uitvoer van het script op een echte VM. De gegevens zijn gemaakt: de SID en het wachtwoord zijn synthetisch en wat een e-mailadres lijkt, wordt hier opgebouwd.

$measureScript = Join-Path (Get-ImageRoot) 'build\runcommand\Run-AppIdMeasurement.ps1'
$mail = 'jan.jansen' + '@' + 'example.com'
$testSecret = 'Zq7!kP2#mW9@xR4_'
$studentSid = 'S-1-5-21-111-222-333-1008'
$userSddl = 'D:(A;;CCLCSWRPWPDTLOCRRC;;;SY)(A;;CCDCLCSWRPWPDTLOCRSDRCWDWO;;;BA)(A;;CCLCSWLOCRRC;;;IU)(A;;CCLCSWLOCRRC;;;SU)'
$openSddl = 'D:(A;;CCLCSWRPWPDTLOCRRC;;;SY)(A;;CCLCSWRPWPDTLOCRRC;;;BU)'
$allStages = 'query,baseline,stopped,restart,crash,failure,crash'

# --- De wereld van het script (nagemaakt naar Test-RuntimeAppIdMeasurement.vm.ps1) ---

$providerText = @'
$RiseAppIdProviders = @{
    Now = { ([datetime] '2026-12-25T20:00:00Z').AddSeconds([double] $Record.Clock) }
    Sleep = { param($Seconds) $Record.Clock = [double] $Record.Clock + [double] $Seconds; & $Record.Tick }
    'Password' = { [string] $Record.Secret }
    LanguageMode = { [string] $Record.Language }
    ModuleExists = { param($Path) [bool] $Record.ModuleExists }
    LoadLauncher = {
        param($Path)
        if ($Record.Launcher -eq 'unavailable') { return @{ Available = $false; Code = 'add-type'; Detail = 'csc faalde' } }
        @{ Available = $true; Code = ''; Detail = 'language-mode=FullLanguage' }
    }
    Sc = {
        param($ScArguments)
        $a = @($ScArguments)
        $Record.Sc = $Record.Sc + ($a -join ' ')
        & $Record.Tick
        $codes = @{ RUNNING = 4; STOPPED = 1; STOP_PENDING = 3; START_PENDING = 2 }
        $command = [string] $a[0]
        if ($command -eq 'queryex' -or $command -eq 'query') {
            if ([string] $a[1] -eq 'appid') { return @{ Exit = 0; Lines = @('SERVICE_NAME: appid', '        TYPE               : 2  FILE_SYSTEM_DRIVER', '        STATE              : 4  RUNNING') } }
            $lines = @('SERVICE_NAME: appidsvc', '        TYPE               : 20  WIN32_SHARE_PROCESS', ('        STATE              : ' + $codes[[string] $Record.State] + '  ' + $Record.State), '        WIN32_EXIT_CODE    : 0  (0x0)')
            if ($command -eq 'queryex') { $lines = $lines + ('        PID                : ' + $Record.Pid) }
            return @{ Exit = 0; Lines = $lines }
        }
        if ($command -eq 'qc') { return @{ Exit = 0; Lines = @('[SC] QueryServiceConfig SUCCESS', '', 'SERVICE_NAME: appidsvc', '        START_TYPE         : 3   DEMAND_START', '        SERVICE_START_NAME : NT Authority\LocalService') } }
        if ($command -eq 'qfailure') { return @{ Exit = 0; Lines = @('[SC] QueryServiceConfig2 SUCCESS', '', 'SERVICE_NAME: appidsvc', ('        RESET_PERIOD (in seconds)    : ' + $Record.FailureReset), ('        FAILURE_ACTIONS              : ' + $Record.FailureActions)) } }
        if ($command -eq 'qfailureflag') { return @{ Exit = 0; Lines = @('[SC] QueryServiceConfig2 SUCCESS', '', 'SERVICE_NAME: appidsvc', ('        FAILURE_ACTIONS_ON_NONCRASH_FAILURES : ' + $Record.FailureFlag)) } }
        if ($command -eq 'qtriggerinfo') { return @{ Exit = 0; Lines = @('[SC] QueryServiceConfig2 SUCCESS', '', 'SERVICE_NAME: appidsvc', '        START SERVICE', '          DEVICE INTERFACE ARRIVAL') } }
        if ($command -eq 'sdshow') { return @{ Exit = 0; Lines = @([string] $Record.Sddl) } }
        if ($command -eq 'stop') {
            if ([int] $Record.StopExit -ne 0) { return @{ Exit = [int] $Record.StopExit; Lines = @('[SC] ControlService FAILED 5:', '', 'Access is denied.') } }
            if ($Record.State -ne 'RUNNING') { return @{ Exit = 1062; Lines = @('[SC] ControlService FAILED 1062:', '', 'The service has not been started.') } }
            $Record.State = 'STOP_PENDING'
            $Record.Transitions = @($Record.Transitions) + @(@{ At = [double] $Record.Clock + [double] $Record.StopDelay; State = 'STOPPED'; Pid = 0; Fresh = $false })
            return @{ Exit = 0; Lines = @('SERVICE_NAME: appidsvc', '        STATE              : 3  STOP_PENDING') }
        }
        if ($command -eq 'start') {
            if ($Record.State -ne 'STOPPED') { return @{ Exit = 1056; Lines = @('[SC] StartService FAILED 1056:', '', 'An instance of the service is already running.') } }
            $Record.State = 'START_PENDING'
            $Record.FreshAt = [double] $Record.Clock
            $Record.Transitions = @($Record.Transitions) + @(@{ At = [double] $Record.Clock + [double] $Record.StartDelay; State = 'RUNNING'; Pid = 4321; Fresh = $false })
            return @{ Exit = 0; Lines = @('SERVICE_NAME: appidsvc', '        STATE              : 2  START_PENDING') }
        }
        if ($command -eq 'failure') {
            if ([int] $Record.FailureExit -ne 0) { return @{ Exit = [int] $Record.FailureExit; Lines = @('[SC] ChangeServiceConfig2 FAILED 5:', '', 'Access is denied.') } }
            $Record.FailureReset = [string] $a[3]
            $Record.FailureActions = [string] $a[5]
            return @{ Exit = 0; Lines = @('[SC] ChangeServiceConfig2 SUCCESS') }
        }
        if ($command -eq 'failureflag') {
            if ([int] $Record.FailureExit -ne 0) { return @{ Exit = [int] $Record.FailureExit; Lines = @('[SC] ChangeServiceConfig2 FAILED 5:', '', 'Access is denied.') } }
            $Record.FailureFlag = $(if ([string] $a[2] -eq '1') { 'TRUE' } else { 'FALSE' })
            return @{ Exit = 0; Lines = @('[SC] ChangeServiceConfig2 SUCCESS') }
        }
        throw ('sc.exe kreeg een opdracht die het script niet hoort te geven: ' + ($a -join ' '))
    }
    ServicesInProcess = { param($ProcessId) @($Record.Services) }
    KillPid = {
        param($ProcessId)
        if ([int] $Record.KillExit -ne 0) { return @{ Exit = [int] $Record.KillExit; Lines = @('ERROR: The process with PID 1234 could not be terminated.', 'Reason: Access is denied.') } }
        $Record.State = 'STOPPED'
        $Record.Pid = 0
        if ($Record.Recover -eq 'auto') { $Record.Transitions = @($Record.Transitions) + @(@{ At = [double] $Record.Clock + [double] $Record.RecoverDelay; State = 'RUNNING'; Pid = 5555; Fresh = $true }) }
        @{ Exit = 0; Lines = @('SUCCESS: The process with PID 1234 has been terminated.') }
    }
    StaleUsers = { @() }
    CreateUser = {
        param($Name, $Pw)
        $Record.Created = $Record.Created + $Name
        [string] $Record.Sid
    }
    Launch = {
        param($LaunchName, $User, $Pw)
        $allowed = $false
        if ($Record.EnforceBaseline -eq 'off') { $allowed = $true }
        elseif (@('STOPPED', 'STOP_PENDING') -contains [string] $Record.State) { $allowed = ($Record.EnforceStopped -eq 'open') }
        elseif (([double] $Record.FreshAt -ge 0) -and ([double] $Record.Clock -lt ([double] $Record.FreshAt + [double] $Record.DelayAfterStart))) { $allowed = $true }
        if ($allowed) { return @{ Started = $true; Stage = ''; Error = 0; Code = 0; LogonType = 'BATCH' } }
        @{ Started = $false; Stage = 'create'; Error = 1260; Code = 2147943660; LogonType = 'BATCH' }
    }
    ProcessInfo = { param($LaunchName) @{ State = 'Ready'; LastResult = 42 } }
    StopProcess = { param($LaunchName) }
    CloseProcess = { param($LaunchName) }
    KillProcesses = { param($Name) }
    RemoveUser = { param($Name) }
    UserExists = { param($Name) $false }
    RemoveProfile = { param($Sid) }
    ProfileExists = { param($Sid) $false }
}
'@

function New-World {
    param([hashtable] $Init = @{})
    $world = @{
        Sc = @(); Created = @()
        Clock = 0.0; State = 'RUNNING'; Pid = 1234; Transitions = @(); FreshAt = -1.0
        StopExit = 0; StopDelay = 1.0; StartDelay = 2.0
        EnforceBaseline = 'on'; EnforceStopped = 'closed'; DelayAfterStart = 0
        Sddl = $userSddl; Services = @('AppIDSvc')
        KillExit = 0; Recover = 'auto'; RecoverDelay = 5.0
        FailureExit = 0; FailureReset = '0'; FailureActions = '(none)'; FailureFlag = 'FALSE'
        Language = 'FullLanguage'; ModuleExists = $true; Launcher = 'ok'
        Secret = $testSecret; Sid = $studentSid
    }
    foreach ($key in $Init.Keys) { $world[$key] = $Init[$key] }
    $world['Tick'] = {
        $remaining = @()
        foreach ($t in @($Record.Transitions)) {
            if ([double] $t.At -le [double] $Record.Clock) {
                $Record.State = [string] $t.State
                $Record.Pid = [int] $t.Pid
                if ($t.Fresh) { $Record.FreshAt = [double] $t.At }
            }
            else { $remaining += $t }
        }
        $Record.Transitions = $remaining
    }
    return $world
}

# Draait het ECHTE Run-AppIdMeasurement.ps1 met nepbronnen en het resultaatbestand in $Work, zoals de pipeline het aanroept (het voorvoegsel met de stappen en de tijdslimiet). Geeft de uitvoer (zoals Run Command hem
# teruggeeft), het resultaatbestand en de kopregel.
function Invoke-Measurement {
    param([string] $Work, [hashtable] $World = @{}, [string] $Stages = $allStages, [hashtable] $Variables = @{})
    $Record = New-World -Init $World
    $resultFile = Join-Path $Work 'pipeline-appid-measure.txt'
    if (Test-Path -LiteralPath $resultFile) { Remove-Item -LiteralPath $resultFile -Force }
    $RiseAppIdResult = $resultFile
    $RiseAppIdModule = Join-Path $Work 'RiseLaunch.psm1'
    $RiseAppIdStages = $Stages
    $RiseAppIdMaxMinutes = 20
    foreach ($key in $Variables.Keys) { Set-Variable -Name $key -Value $Variables[$key] }
    $block = [scriptblock]::Create($providerText + "`n`$RiseAppIdProviders")
    $RiseAppIdProviders = & $block
    $output = @(& $measureScript)
    $resultText = $null
    if (Test-Path -LiteralPath $resultFile) { $resultText = [IO.File]::ReadAllText($resultFile) }
    return [pscustomobject]@{ Output = ($output -join "`n"); ResultText = $resultText; Record = $Record }
}

# --- Een nep-Run Command voor de pipeline: het script, de stukken van het bestand en de tijdlijn ---

function New-Reply {
    param([string] $StdOut, [bool] $Success = $true, [bool] $Skipped = $false, [string] $Detail = '')
    return [pscustomobject]@{ Success = $Success; StdOut = $StdOut; StdErr = ''; Detail = $Detail; Reached = $Success; Skipped = $Skipped }
}

function Invoke-AzVmRunCommand {
    [CmdletBinding()]
    param([string] $ResourceGroup, [string] $VmName, [string] $ScriptText, [string] $WorkDirectory, [string] $Description = '', [int] $TimeoutSeconds = 0)
    $script:FakeCalls.Add([pscustomobject]@{ Text = $ScriptText; Description = $Description; Timeout = $TimeoutSeconds })
    $scenario = $script:Scenario
    if ($ScriptText -match '(?m)^# Run-AppIdMeasurement\.ps1 - ') {
        if ($scenario.Run -is [scriptblock]) { return (& $scenario.Run) }
        return (New-Reply -StdOut $scenario.Output)
    }
    if ($ScriptText -match '(?m)^# Read-AcceptanceChunk\.ps1 - ') {
        if ($scenario.Chunk -is [scriptblock]) { return (& $scenario.Chunk $ScriptText) }
        $offset = [int] [regex]::Match($ScriptText, '(?m)^\$RiseAcceptanceOffset = (\d+)').Groups[1].Value
        $size = [int] [regex]::Match($ScriptText, '(?m)^\$RiseAcceptanceSize = (\d+)').Groups[1].Value
        $total = $scenario.ResultText.Length
        $length = [Math]::Min($size, $total - $offset)
        return (New-Reply -StdOut "RISE-ACCEPTANCE-CHUNK offset=$offset length=$length total=$total data=[$($scenario.ResultText.Substring($offset, $length))]")
    }
    if ($ScriptText -match '(?m)^# Read-BootTimeline\.ps1 - ') {
        if ($scenario.Timeline -is [scriptblock]) { return (& $scenario.Timeline) }
        return (New-Reply -StdOut (@('LAGEN begin timeline') + @($scenario.Timeline) + 'RISE-LAYERS {"ok":true,"part":"timeline","boot":0,"appidstart":0,"events":3,"limited":false}' -join "`n"))
    }
    return (New-Reply -StdOut '')
}

function New-Session {
    return [pscustomobject]@{ ResourceGroup = 'rg-test'; VmName = 'vm-risetest-1'; WorkDirectory = (Join-Path ([IO.Path]::GetTempPath()) 'rise-meting-test'); Sleep = { param($s) $script:Slept.Add([int] $s) }; Clock = { [datetime]::UtcNow } }
}

# Een scenario: de uitvoer van het script en het bestand (uit een echte run), de tijdlijn met drie gebeurtenissen 8001 (een van voor de meting).
$defaultTimeline = @('TIJD nu=2026-12-25T20:20:00Z', 'OPSTART tijd=2026-12-25T19:00:00Z', 'POLICY log=EXE and DLL id=8001 aantal=3 tijden=2026-12-25T19:00:10Z,2026-12-25T20:04:35Z,2026-12-25T20:09:02Z', 'POLICY log=MSI and Script id=8001 geen')

function Set-Scenario {
    param([object] $Run, [hashtable] $Over = @{})
    $script:Scenario = @{ Output = $Run.Output; ResultText = [string] $Run.ResultText; Timeline = $defaultTimeline; Run = $null; Chunk = $null }
    foreach ($key in $Over.Keys) { $script:Scenario[$key] = $Over[$key] }
    $script:FakeCalls = [System.Collections.Generic.List[object]]::new()
    $script:Slept = [System.Collections.Generic.List[int]]::new()
}

# De uitkomst van Invoke-AppIdMeasurement voor een run van het script, zoals de pipeline hem doet.
function Get-Measurement {
    param([object] $Run, [hashtable] $Over = @{})
    Set-Scenario -Run $Run -Over $Over
    return (Invoke-AppIdMeasurement -Session (New-Session) -Name 'appid-meting')
}

$work = New-TestWorkspace
try {
    # De runs van het ECHTE script (een keer, daarna hergebruikt): AppLocker staat open bij een gestopte dienst met een venster na de herstart, AppLocker blijft dicht, geen blokkade in de basislijn, een geweigerde
    # taskkill en een geweigerde sc failure.
    $runOpen = Invoke-Measurement -Work $work -World @{ EnforceStopped = 'open'; DelayAfterStart = 100 }
    $runClosed = Invoke-Measurement -Work $work
    $runBaseline = Invoke-Measurement -Work $work -World @{ EnforceBaseline = 'off' }
    $runDenied = Invoke-Measurement -Work $work -World @{ KillExit = 1; FailureExit = 5; StopExit = 5 }
    $runShort = Invoke-Measurement -Work $work -World @{ EnforceStopped = 'open'; DelayAfterStart = 100 } -Stages 'query,baseline,stopped,restart'

    Invoke-ImageTest -Name 'De kopregel van het script: de velden van de meting als getallen, true of false en korte woorden, de lengte, het aantal regels en de SHA-256; elke afwijking is geen geldige kopregel en een reden van het script is een uitkomst' -Action {
        $head = ConvertFrom-AppIdMeasurementOutput -Text $runOpen.Output
        Assert-True ($head.Valid -and $head.Ok -and $head.Stages -eq $allStages -and -not $head.Clipped) "een echte run geeft een geldige kopregel`n$($runOpen.Output)"
        Assert-True ($head.Length -gt 1000 -and $head.Length -le 20000 -and $head.Lines -gt 10 -and $head.Sha256 -match '^[0-9a-f]{64}$') "de lengte, het aantal regels en de SHA-256 ($($head.Length) tekens, $($head.Lines) regels)"
        Assert-True ($head.Length -eq $runOpen.ResultText.Length -and $head.Sha256 -eq (Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($runOpen.ResultText)))) 'de lengte en de SHA-256 kloppen met het bestand van het script'
        $facts = $head.Facts
        Assert-True ($facts.baseline -ceq 'blocked' -and $facts.stopReached -eq $true -and $facts.stopExit -eq 0 -and $facts.restartEnd -ceq 'toegestaan' -or $facts.restartEnd -ceq 'geblokkeerd') 'de velden zijn typed: een woord, een bool en een getal'
        Assert-True ($facts.studentStop -eq $false -and $facts.process -ceq 'alleen' -and $facts.endState -ceq 'RUNNING' -and $facts.cleanup -eq $true) 'ook de rechten van de student, het proces, de toestand aan het eind en het opruimen'
        Assert-True ($null -eq (Get-OptionalProperty -InputObject $facts -Name 'sha256') -and $null -eq (Get-OptionalProperty -InputObject $facts -Name 'ok') -and $null -eq (Get-OptionalProperty -InputObject $facts -Name 'lines')) 'de velden van de kopregel zelf staan niet bij de feiten'
        $good = 'RISE-APPID {"ok":true,"action":"appid-measure","stages":"query","attempts":0,"scCalls":3,"endState":"RUNNING","cleanup":true,"lines":4,"length":100,"sha256":"' + ('a' * 64) + '","clipped":false}'
        Assert-True ((ConvertFrom-AppIdMeasurementOutput -Text $good).Ok) 'een kopregel van de vorm uit de beschrijving'
        Assert-True ((ConvertFrom-AppIdMeasurementOutput -Text ("De tekst voor de kopregel`r`n" + $good + "`r`n")).Ok) 'ook met een zin ervoor en regeleinden van Windows'
        foreach ($case in @(
                @{ Name = 'geen kopregel'; Text = 'Meting van appidsvc: query; 0 pogingen' }
                @{ Name = 'kapotte JSON'; Text = 'RISE-APPID {kapot' }
                @{ Name = 'een andere actie'; Text = $good.Replace('appid-measure', 'canary') }
                @{ Name = 'een kapotte SHA-256'; Text = $good.Replace(('a' * 64), 'xyz') }
                @{ Name = 'lengte als tekst'; Text = $good.Replace('"length":100', '"length":"veel"') }
                @{ Name = 'een negatieve lengte'; Text = $good.Replace('"length":100', '"length":-1') }
                @{ Name = 'rare tekens in de stappen'; Text = $good.Replace('"stages":"query"', '"stages":"query;rm"') }
                @{ Name = 'leeg'; Text = '' })) {
            Assert-True (-not (ConvertFrom-AppIdMeasurementOutput -Text $case.Text).Valid) "ongeldig: $($case.Name)"
        }
        $bad = ConvertFrom-AppIdMeasurementOutput -Text 'RISE-APPID {"ok":false,"action":"appid-measure","reason":"language-mode","detail":"language-mode=ConstrainedLanguage; the script needs FullLanguage"}'
        Assert-True ($bad.Valid -and -not $bad.Ok -and $bad.Reason -ceq 'language-mode' -and $bad.Detail -match 'ConstrainedLanguage') 'een reden van het script (ok false) is een geldige kopregel met de reden en de tekst'
        $odd = ConvertFrom-AppIdMeasurementOutput -Text 'RISE-APPID {"ok":false,"action":"appid-measure","reason":"Raar; rm -rf","detail":"x"}'
        Assert-True ($odd.Valid -and $odd.Reason -ceq 'onbekend') 'een reden met rare tekens wordt onbekend'
        $clipped = ConvertFrom-AppIdMeasurementOutput -Text $good.Replace('"clipped":false', '"clipped":true')
        Assert-True ($clipped.Ok -and $clipped.Clipped) 'clipped'
        $dirty = ConvertFrom-AppIdMeasurementOutput -Text ($good.Replace('"endState":"RUNNING"', ('"endState":"' + $mail + '","vreemd veld":1,"x":[1]')))
        Assert-True ($dirty.Ok -and $dirty.Facts.endState -ceq '<upn>' -and $null -eq (Get-OptionalProperty -InputObject $dirty.Facts -Name 'vreemd veld') -and $null -eq (Get-OptionalProperty -InputObject $dirty.Facts -Name 'x')) 'een tekst is gemaskeerd, een veld met een vreemde naam of een lijst telt niet'
    }

    Invoke-ImageTest -Name 'Het resultaatbestand: de regels zonder de pogingen, de antwoorden van sc.exe per label, de samenvattingen per stap, de pogingen als rijen, het begin op de klok van de VM en het einde; wat een e-mailadres lijkt, is gemaskeerd' -Action {
        $text = ConvertFrom-AppIdMeasurementText -Text $runOpen.ResultText
        $head = ConvertFrom-AppIdMeasurementOutput -Text $runOpen.Output
        Assert-Equal ([int] $head.Facts.attempts) @($text.Attempts).Count 'een rij per poging: evenveel als de kopregel meldt'
        Assert-True (@($text.Lines | Where-Object { $_.StartsWith('POGING ', [StringComparison]::Ordinal) }).Count -eq 0) 'de regels zonder de pogingen hebben er geen'
        Assert-True ($text.Begin -is [datetime] -and $text.Begin.ToString('yyyy-MM-ddTHH:mm:ssZ') -eq '2026-12-25T20:00:00Z') 'het begin van de meting op de klok van de VM (INFO nu=)'
        foreach ($label in 'query', 'qc', 'qfailure', 'qfailureflag', 'qtriggerinfo', 'queryex', 'query-appid-driver', 'sdshow', 'stop', 'start', 'failure', 'failureflag', 'qfailure-na', 'qfailureflag-na') {
            Assert-True ($null -ne $text.Sc.PSObject.Properties[$label]) "het antwoord van sc.exe voor $label staat erin"
        }
        Assert-True ($text.Sc.stop.Exit -eq 0 -and $text.Sc.query.Text -match 'RUNNING') 'de afsluitcode en de uitvoer als getal en tekst'
        Assert-Equal 5 @($text.Stages).Count 'een samenvatting per stap met pogingen (baseline, stopped, restart en de crash twee keer)'
        $stopped = @($text.Stages | Where-Object { $_.Name -ceq 'stopped' })[0]
        Assert-True ($null -ne $stopped -and $stopped.Fields.pogingen -eq '13') 'de samenvatting van stopped: het aantal pogingen'
        Assert-True ($text.End -match '^dienst=RUNNING ' -and $text.End -match 'opruimen=ok') "het einde: de toestand van de dienst en het opruimen`n$($text.End)"
        Assert-True (@($text.Other).Count -eq 0) "elke regel van het script heeft een bekende vorm`n$(@($text.Other) -join "`n")"

        $dirty = ConvertFrom-AppIdMeasurementText -Text ("INFO nu=2026-12-25T20:00:00Z stappen=query interval=5~NL~INFO een regel met $mail erin~NL~iets dat niemand kent~NL~POGING 1 stap=baseline t=0 dienst=RUNNING pid=1234 uitkomst=geblokkeerd fout=create:1260~NL~EINDE dienst=RUNNING pid=1 pogingen=1 sc-opdrachten=0 opruimen=ok")
        Assert-True (@($dirty.Info | Where-Object { $_ -match '<upn>' }).Count -eq 1 -and ($dirty.All -join "`n") -notmatch 'example\.com') 'een e-mailadres is gemaskeerd'
        Assert-True (@($dirty.Other).Count -eq 1 -and $dirty.Other[0] -eq 'iets dat niemand kent' -and @($dirty.Attempts).Count -eq 1 -and $dirty.Attempts[0].Verdict -ceq 'geblokkeerd' -and $dirty.Attempts[0].Detail -eq 'fout=create:1260') 'een regel zonder bekende vorm staat in Other en een poging is een rij'
        $empty = ConvertFrom-AppIdMeasurementText -Text ''
        Assert-True (@($empty.All).Count -eq 0 -and $null -eq $empty.Begin -and $empty.End -eq '') 'een leeg bestand geeft niets'
    }

    Invoke-ImageTest -Name 'De antwoorden op de vier vragen uit een echte run: AppLocker open bij een gestopte dienst met een venster na de herstart (de rechten, de herstelacties en de crash in dezelfde run), en dicht bij een gestopte dienst met de handhaving direct terug' -Action {
        $open = Get-Measurement -Run $runOpen
        Assert-True ($open.Ok -and $open.Skipped -eq $false -and $open.FileProblem -eq '' -and $open.Chunks -ge 1 -and $null -ne $open.Measurement -and $open.Begin -is [datetime]) "de meting is gelukt, het bestand is opgehaald en gecontroleerd`n$($open.Detail)"
        $a = Get-AppIdMeasurementAnswer -Experiment $open
        Assert-True ($a['Baseline'].Short -eq 'basislijn: blocked' -and $a['Baseline'].Long -match 'blokkeert de student nu') 'de basislijn: geblokkeerd'
        Assert-True ($a['Stopped'].Short -match '^gestopte dienst: OPEN \(13 pogingen: 0 geblokkeerd, 13 toegestaan, 0 mislukt\)$' -and $a['Stopped'].Long -match 'sc stop gaf afsluitcode 0' -and $a['Stopped'].Long -match 'OPEN: AppLocker blokkeert niets zolang de dienst gestopt is') "vraag 1: OPEN`n$($a['Stopped'].Short)"
        Assert-True ($a['Restart'].Short -match '^herstart: venster zonder blokkade, eerste blokkade na 10[0-9] s \(' -and $a['Restart'].Long -match 'er was een VENSTER zonder blokkade' -and $a['Restart'].Long -match 'sc start gaf afsluitcode 0') "vraag 2: een venster zonder blokkade`n$($a['Restart'].Short)`n$($a['Restart'].Long)"
        Assert-True ($a['Rights'].Short -eq 'gewone gebruiker mag stoppen: nee, starten: nee' -and $a['Rights'].Long -match 'het proces van appidsvc is alleen van appidsvc') "vraag 3: de rechten`n$($a['Rights'].Long)"
        Assert-True ($a['Failure'].Short -eq 'sc failure afsluitcode 0, sc failureflag afsluitcode 0' -and $a['Failure'].Long -match 'teruggelezen: acties restart/5000/restart/5000/restart/30000, de teller wordt na 86400 s gewist' -and $a['Failure'].Long -match 'vlag voor een stop met een afsluitcode anders dan 0: TRUE') "vraag 4: de herstelacties, teruggelezen`n$($a['Failure'].Long)"
        Assert-True ($a['Crash1'].Short -match '^crash 1: killed$' -and $a['Crash1'].Long -match 'het proces is gestopt \(afsluitcode 0\); de dienst draaide weer na \d+ s' -and $a['Crash2'].Short -match '^crash 2: killed$') "de twee crashes: gestopt en hersteld`n$($a['Crash1'].Long)"
        Assert-True ($a['Service'].Short -eq 'dienst RUNNING, stuurprogramma appid RUNNING' -and $a['Service'].Long -match 'starttype DEMAND_START') "de dienst en het stuurprogramma`n$($a['Service'].Long)"
        Assert-True ($a['Policy8001'].Short -eq '8001: 2 keer tijdens de meting' -and $a['Policy8001'].Long -match '^2 keer 8001 \(het beleid is toegepast\) van na het begin van de meting \(2026-12-25 20:00:00Z, klok van de VM\), na: \+275 s, \+542 s$') "8001 van na het begin: de van voor de meting telt niet`n$($a['Policy8001'].Long)"

        $closed = Get-Measurement -Run $runClosed
        $c = Get-AppIdMeasurementAnswer -Experiment $closed
        Assert-True ($c['Stopped'].Short -match '^gestopte dienst: DICHT \(13 pogingen: 13 geblokkeerd, 0 toegestaan, 0 mislukt\)$' -and $c['Stopped'].Long -match 'DICHT: AppLocker blokkeert ook zonder de dienst') "vraag 1: DICHT`n$($c['Stopped'].Short)"
        Assert-True ($c['Restart'].Short -match '^herstart: handhaving direct terug \(' -and $c['Restart'].Long -match 'de handhaving was direct terug') "vraag 2: direct terug`n$($c['Restart'].Short)"
    }

    Invoke-ImageTest -Name 'De antwoorden bij een meting die niet alles deed: geen blokkade in de basislijn (de stappen die de dienst aanraken zijn overgeslagen), een geweigerde taskkill, een geweigerde sc failure en een geweigerde stop: wat niet gemeten is, staat als NIET gemeten' -Action {
        $baseline = Get-Measurement -Run $runBaseline
        $b = Get-AppIdMeasurementAnswer -Experiment $baseline
        Assert-True ($baseline.Ok -and (Get-AppIdMeasurementEffect -Data $baseline.Data -Experiment $baseline) -eq 'partial') 'zonder blokkade in de basislijn is de meting DEELS'
        Assert-True ($b['Baseline'].Short -eq 'basislijn: allowed' -and $b['Baseline'].Long -match 'AppLocker blokkeert de student NIET \(8 pogingen toegestaan\)') "de basislijn: toegestaan`n$($b['Baseline'].Long)"
        Assert-True ($b['Stopped'].Short -eq 'gestopte dienst: NIET gemeten' -and $b['Stopped'].Long -eq 'NIET gemeten: de stap stopped is niet gedraaid' -and $b['Restart'].Short -eq 'herstart: NIET gemeten' -and $b['Crash1'].Short -eq 'crash 1: NIET gemeten' -and $b['Crash2'].Short -eq 'crash 2: NIET gemeten') 'de stappen die de dienst aanraken zijn NIET gemeten'
        Assert-True ($b['Failure'].Short -match '^sc failure afsluitcode 0' -and $b['Rights'].Short -match '^gewone gebruiker mag stoppen: nee') 'failure en query draaien wel'

        $denied = Get-Measurement -Run $runDenied
        $d = Get-AppIdMeasurementAnswer -Experiment $denied
        Assert-True ($d['Stopped'].Short -match '^gestopte dienst: NIET gemeten \(sc stop gaf afsluitcode 5\)$' -and $d['Stopped'].Long -match 'de dienst stopte niet \(sc stop gaf afsluitcode 5\)') "een geweigerde stop: er is niets te observeren`n$($d['Stopped'].Long)"
        Assert-True ($d['Crash1'].Short -eq 'crash 1: denied' -and $d['Crash1'].Long -match 'taskkill werd GEWEIGERD \(afsluitcode 1\)') "een geweigerde taskkill`n$($d['Crash1'].Long)"
        Assert-True ($d['Failure'].Short -eq 'sc failure afsluitcode 5, sc failureflag afsluitcode 5') "een geweigerde sc failure`n$($d['Failure'].Short)"

        $short = Get-Measurement -Run $runShort
        $s = Get-AppIdMeasurementAnswer -Experiment $short
        Assert-True ($short.Ok -and (Get-AppIdMeasurementEffect -Data $short.Data -Experiment $short) -eq 'partial' -and $s['Failure'].Short -eq 'herstelacties: NIET gemeten' -and $s['Crash1'].Short -eq 'crash 1: NIET gemeten') 'zonder de stappen crash en failure: DEELS en NIET gemeten'

        $none = Get-AppIdMeasurementAnswer -Experiment $null
        Assert-True ($none['Stopped'].Short -eq 'gestopte dienst: NIET gemeten' -and $none['Policy8001'].Short -eq '8001: NIET gelezen' -and $none['Service'].Short -eq 'dienst en stuurprogramma: NIET gemeten') 'zonder meting staat alles als NIET gemeten of NIET gelezen'
    }

    Invoke-ImageTest -Name 'Het oordeel en de zinnen: applied zonder bestandsprobleem, partial bij een overgeslagen stap of een bestand dat niet is opgehaald; de uitkomst is de rij korte antwoorden' -Action {
        $open = Get-Measurement -Run $runOpen
        $effect = Get-AppIdMeasurementEffect -Data $open.Data -Experiment $open
        Assert-Equal 'applied' $effect 'een volledige meting met het bestand: applied'
        $outcome = Get-AppIdMeasurementOutcome -Effect $effect -Data $open.Data -Experiment $open
        Assert-True ($outcome.StartsWith("uitgevoerd in $($open.Seconds) s (stappen $allStages): basislijn: blocked; gestopte dienst: OPEN (13 pogingen") -and $outcome.Contains('herstart: venster zonder blokkade') -and $outcome.Contains('gewone gebruiker mag stoppen: nee, starten: nee') -and $outcome.Contains('8001: 2 keer tijdens de meting')) "de uitkomst van een volledige meting`n$outcome"
        $partial = [pscustomobject]@{ Name = 'appid-meting'; Ok = $true; Data = $open.Data; FileProblem = 'het resultaat op de VM was langer dan het maximum van het script: het bestand is afgekapt'; Measurement = $null; Timeline = $null; Begin = $null; Seconds = 7; Chunks = 0 }
        Assert-Equal 'partial' (Get-AppIdMeasurementEffect -Data $open.Data -Experiment $partial) 'een bestand dat niet is opgehaald: partial'
        $partialText = Get-AppIdMeasurementOutcome -Effect 'partial' -Data $open.Data -Experiment $partial
        Assert-True ($partialText.StartsWith('DEELS: het bestand van de meting is niet volledig opgehaald (het resultaat op de VM was langer dan het maximum van het script: het bestand is afgekapt);') -and $partialText.Contains('8001: NIET gelezen')) "de uitkomst bij een bestand dat niet is opgehaald`n$partialText"
        $baseline = Get-Measurement -Run $runBaseline
        $baselineText = Get-AppIdMeasurementOutcome -Effect 'partial' -Data $baseline.Data -Experiment $baseline
        Assert-True ($baselineText.StartsWith('DEELS: niet alle gevraagde stappen draaiden (gedraaid: query,baseline,failure; gevraagd: ' + $allStages + ');')) "de uitkomst als een stap is overgeslagen`n$baselineText"
        Assert-Equal 'partial' (Get-AppIdMeasurementEffect -Data $null -Experiment $null) 'zonder gegevens is de meting niet volledig'
    }

    Invoke-ImageTest -Name 'De sectie: een tabel per stap met wat het script meldde, de regels van het script in een blok zonder de pogingen, de pogingen in een uitklapblok, geen | of backtick in een cel, geen wachtwoord en een bestand dat niet is opgehaald staat als NIET opgehaald' -Action {
        $open = Get-Measurement -Run $runOpen
        $result = [pscustomobject]@{ Index = 1; Gallery = 'galerij1'; Region = 'westeurope'; Experiment = $open; ExperimentName = 'appid-meting'; Stage = 'klaar' }
        $lines = @(Get-AppIdMeasurementSection -Result $result -Experiment $open)
        $text = $lines -join "`n"
        foreach ($needle in @(
                '| Stap | Wat het script meldde |',
                '| query: de dienst en het stuurprogramma | de dienst appidsvc: RUNNING, starttype DEMAND_START; het stuurprogramma appid: RUNNING |',
                '| query: wie de dienst mag stoppen of starten | een gewone gebruiker mag de dienst stoppen: nee, starten: nee',
                '| baseline: blokkeert AppLocker de student nu? | AppLocker blokkeert de student nu',
                '| stopped: staat AppLocker open zolang de dienst gestopt is? (vraag 1) | sc stop gaf afsluitcode 0; 13 pogingen: 0 geblokkeerd, 13 toegestaan, 0 mislukt; OPEN: ',
                '| restart: loopt de handhaving door na een herstart? (vraag 2) | sc start gaf afsluitcode 0;',
                '| crash 1: taskkill op het proces, voor sc failure | het proces is gestopt (afsluitcode 0)',
                '| failure: sc failure en sc failureflag (vraag 4) | sc failure gaf afsluitcode 0 en sc failureflag afsluitcode 0',
                '| crash 2: taskkill op het proces, na sc failure |',
                '| AppLocker 8001 (het beleid is toegepast) | 2 keer 8001',
                'C:\RISE\state\pipeline-appid-measure.txt, lengte en SHA-256 gecontroleerd',
                '```text',
                '<details><summary>De pogingen van de student (',
                '</details>')) {
            Assert-True ($text.Contains($needle)) "in de sectie: $needle`n$text"
        }
        $rows = @($lines | Where-Object { $_.StartsWith('| ') -and -not $_.StartsWith('| ---') })
        foreach ($row in $rows) { Assert-True ((@($row -split '\|').Count) -eq 4) "een rij heeft twee cellen: $row" }
        $beforeDetails = $text.Substring(0, $text.IndexOf('<details>'))
        Assert-True (-not ($beforeDetails -split "`n" | Where-Object { $_.StartsWith('POGING ') })) 'de pogingen staan alleen in het uitklapblok'
        Assert-True (-not $text.Contains($testSecret) -and $text -notmatch 'S-1-5-21-111') 'geen wachtwoord en geen SID in de sectie'

        $noFile = Get-Measurement -Run $runOpen -Over @{ Chunk = { param($t) New-Reply -StdOut '' -Success $false -Detail 'de VM antwoordt niet' } }
        $noFileLines = @(Get-AppIdMeasurementSection -Result $result -Experiment $noFile) -join "`n"
        Assert-True ($noFile.Ok -and $noFile.FileProblem -match 'het resultaat van de meting van AppIDSvc is onvolledig binnengekomen' -and $null -eq $noFile.Measurement) 'een bestand dat niet is opgehaald: de kopregel telt, het bestand niet'
        Assert-True ($noFileLines.Contains('- Het resultaatbestand van de meting is NIET opgehaald: ') -and $noFileLines.Contains('| stopped: staat AppLocker open zolang de dienst gestopt is? (vraag 1) | sc stop gaf afsluitcode 0; 13 pogingen') -and -not $noFileLines.Contains('<details>')) "de tabel komt dan uit de kopregel`n$noFileLines"
        Assert-Equal 0 @(Get-AppIdMeasurementSection -Result $result -Experiment ([pscustomobject]@{ Ok = $false })).Count 'zonder gelukte meting geen tabel'
        Assert-Equal 0 @(Get-AppIdMeasurementSection -Result $result -Experiment $null).Count 'zonder meting niets'
    }

    Invoke-ImageTest -Name 'Het draaien met Run Command: een aanroep met het script, de stappen en de tijdslimiet, de stukken van het bestand en de tijdlijn; te weinig tijd, een Run Command die mislukt, een bewaker die opgaf, een kopregel die ontbreekt of een reden van het script zijn een uitkomst en geen fout' -Action {
        $measurement = Get-Measurement -Run $runOpen
        $calls = @($script:FakeCalls)
        $run = @($calls | Where-Object { $_.Text -match '(?m)^# Run-AppIdMeasurement\.ps1 - ' })
        Assert-Equal 1 $run.Count 'een aanroep van het script: de meting is niet herhaalbaar'
        Assert-True ($run[0].Text.StartsWith("`$RiseAppIdStages = '$allStages'`n`$RiseAppIdMaxMinutes = 20`n# Run-AppIdMeasurement.ps1 - ") -and $run[0].Timeout -eq 1560 -and $run[0].Description -eq 'meting van de dienst Application Identity midden in een examen') 'het voorvoegsel met de stappen en de tijdslimiet van het script, en een eigen limiet van 26 minuten voor de Run Command'
        Assert-True ($run[0].Text.Length -lt 40000) "de scripttekst blijft onder de ongeveer 40 KB ($($run[0].Text.Length) tekens)"
        $chunks = @($calls | Where-Object { $_.Text -match '(?m)^# Read-AcceptanceChunk\.ps1 - ' })
        $expectedChunks = [int] [Math]::Ceiling($runOpen.ResultText.Length / 3000.0)
        Assert-True ($chunks.Count -eq $expectedChunks -and $measurement.Chunks -eq $expectedChunks -and $chunks[0].Text.Contains("`$RiseAcceptanceResult = 'C:\RISE\state\pipeline-appid-measure.txt'")) "het bestand komt in stukken van 3000 tekens ($expectedChunks) van het pad van de pipeline"
        $timeline = @($calls | Where-Object { $_.Text -match '(?m)^# Read-BootTimeline\.ps1 - ' })
        Assert-True ($timeline.Count -eq 1 -and $timeline[0].Text -match "(?m)^\`$RiseTimelinePart = 'timeline'" -and $timeline[0].Text -match "(?m)^\`$RiseTimelineSince = '2026-12-25T20:00:00Z'") 'daarna het deel timeline, vanaf het begin van de meting op de klok van de VM'
        Assert-Equal ($calls.Count) (1 + $chunks.Count + 1) 'verder niets'
        Assert-True ($measurement.Timeline.Ok -and $measurement.Seconds -ge 0 -and $measurement.StartedUtc -is [datetime] -and $measurement.FinishedUtc -is [datetime]) 'de tijdlijn is gelezen en de duur is bekend'

        Set-RunDeadline -Utc ([datetime]::UtcNow.AddMinutes(20))
        try { $short = Get-Measurement -Run $runOpen }
        finally { Set-RunDeadline -Utc $null }
        Assert-True ($short.Skipped -and -not $short.Ok -and $short.Detail -match 'nog maar \d+ minuten over in deze stap en de meting begint pas bij minstens 32' -and $script:FakeCalls.Count -eq 0) 'te weinig tijd: geen aanroep, met de reden'

        $failing = Get-Measurement -Run $runOpen -Over @{ Run = { New-Reply -StdOut '' -Success $false -Detail 'de VM antwoordt niet' } }
        Assert-True (-not $failing.Ok -and -not $failing.Skipped -and $failing.Detail -eq 'de Run Command mislukte: de VM antwoordt niet' -and @($script:FakeCalls | Where-Object { $_.Text -match 'Run-AppIdMeasurement' }).Count -eq 1) 'een Run Command die mislukt: een reden en geen tweede poging'
        $gaveUp = Get-Measurement -Run $runOpen -Over @{ Run = { New-Reply -StdOut '' -Success $false -Skipped $true -Detail 'agent onbereikbaar sinds 2026-12-25T20:00:00Z' } }
        Assert-True ($gaveUp.Skipped -and -not $gaveUp.Ok -and $gaveUp.Detail -match 'agent onbereikbaar') 'een bewaker die opgaf: Skipped'
        $truncated = Get-Measurement -Run $runOpen -Over @{ Output = ('x' * 4090) }
        Assert-True (-not $truncated.Ok -and $truncated.Detail -match 'de VM gaf geen kopregel van de meting terug' -and $truncated.Detail -match 'afgekapt' -and $truncated.Detail -notmatch 'xxxx') 'een kopregel die ontbreekt: een reden met alleen de omvang van de uitvoer'
        $language = Get-Measurement -Run $runOpen -Over @{ Output = 'RISE-APPID {"ok":false,"action":"appid-measure","reason":"language-mode","detail":"language-mode=ConstrainedLanguage; the script needs FullLanguage"}' }
        Assert-True (-not $language.Ok -and $language.Detail -match '^de meting draaide niet op de VM: de sessie draait niet in FullLanguage' -and $script:FakeCalls.Count -eq 1) 'een reden van het script: language-mode, en er is niets meer aangeroepen'
        foreach ($reason in 'stages-invalid', 'module-missing', 'module-not-loaded', 'launcher-unavailable', 'user-failed', 'write-failed', 'hash-failed', 'iets-nieuws') {
            $why = Get-Measurement -Run $runOpen -Over @{ Output = ('RISE-APPID {"ok":false,"action":"appid-measure","reason":"' + $reason + '","detail":"x"}') }
            Assert-True (-not $why.Ok -and $why.Detail.StartsWith('de meting draaide niet op de VM: ')) "de reden $reason is een uitkomst"
        }
        Assert-True ((Get-Measurement -Run $runOpen -Over @{ Output = 'RISE-APPID {"ok":false,"action":"appid-measure","reason":"iets-nieuws","detail":"x"}' }).Detail -match 'reden: iets-nieuws') 'een onbekende reden staat er zoals ze is'

        $clipped = Get-Measurement -Run $runOpen -Over @{ Output = $runOpen.Output.Replace('"clipped":false', '"clipped":true') }
        Assert-True ($clipped.Ok -and $clipped.FileProblem -match 'afgekapt' -and $null -eq $clipped.Measurement -and (Get-AppIdMeasurementEffect -Data $clipped.Data -Experiment $clipped) -eq 'partial') 'een bestand dat de VM afkapte: de kopregel telt en het effect is DEELS'
        $thrown = Get-Measurement -Run $runOpen -Over @{ Run = { throw 'onverwacht' } }
        Assert-True (-not $thrown.Ok -and $thrown.Detail -match '^de meting brak af: onverwacht') 'een uitzondering is een reden en geen fout'
        $bad = Get-Measurement -Run $runOpen -Over @{ Timeline = { New-Reply -StdOut '' -Success $false -Detail 'de VM antwoordt niet' } }
        $badAnswer = Get-AppIdMeasurementAnswer -Experiment $bad
        Assert-True ($bad.Ok -and $bad.Timeline.Ok -eq $false -and $badAnswer['Policy8001'].Short -eq '8001: NIET gelezen' -and $badAnswer['Policy8001'].Long -match 'NIET gelezen: ') 'een tijdlijn die niet te lezen is: 8001 NIET gelezen, de rest van de meting blijft staan'
    }

    Invoke-ImageTest -Name 'De keten via de tabel van de experimenten: de haak Run draait de meting, het effect, de tekst, de waarschuwing (de meting, niet de foutinjectie), de vergelijking (geen verwachting, een eigen oordeel) en de sectie met de slotregel; de test van de VM slaagt nooit' -Action {
        $definition = Get-ExperimentDefinition -Name 'appid-meting'
        Assert-True ($null -ne $definition -and $definition.Phase -ceq 'after-restart' -and $definition.Step -ceq 'experiment-meting' -and $definition.Script -ceq 'Run-AppIdMeasurement.ps1' -and $definition.Noun -ceq 'meting') 'de regel in de tabel: de fase after-restart, de stap experiment-meting en het script van de eigenaar van de payload'
        Assert-Equal 0 @(Test-ExperimentDefinition -Name 'appid-meting').Count 'de regel is volledig'
        Set-Scenario -Run $runOpen
        $experiment = Invoke-AppIdExperiment -Session (New-Session) -Name 'appid-meting'
        Assert-True ($experiment.Ok -and $experiment.Name -ceq 'appid-meting' -and $null -ne $experiment.Measurement -and @($script:FakeCalls | Where-Object { $_.Text -match 'Run-AppIdMeasurement' }).Count -eq 1) 'Invoke-AppIdExperiment draait de haak Run: een aanroep van het script en niet die van de foutinjecties'
        Assert-Equal 'applied' (Get-ExperimentEffect -Experiment $experiment) 'het effect via de tabel'
        Assert-True ((Get-ExperimentOutcomeText -Experiment $experiment).StartsWith('uitgevoerd in ')) 'de tekst via de tabel'
        Assert-Equal 0 @(Get-ExperimentWarning -Experiment $experiment).Count 'een volledige meting geeft geen waarschuwing'
        $skipped = [pscustomobject]@{ Name = 'appid-meting'; Attempted = $true; Ok = $false; Skipped = $true; Detail = 'er zijn nog maar 5 minuten over'; Data = $null; Lines = @(); Truncated = $false; StartedUtc = $null; FinishedUtc = $null; Seconds = 0 }
        $warning = @(Get-ExperimentWarning -Experiment ([pscustomobject]@{ Name = 'appid-meting'; Attempted = $true; Ok = $true; Skipped = $false; Detail = ''; Data = $experiment.Data; FileProblem = 'het bestand is afgekapt'; Measurement = $null; Timeline = $null; Begin = $null; Seconds = 3; Chunks = 0 }))
        Assert-True ($warning.Count -eq 1 -and $warning[0].StartsWith('De meting appid-meting deed niet wat ze moest (DEELS: ') -and $warning[0].EndsWith('de antwoorden op de vragen over AppIDSvc zijn NIET (volledig) gemeten.') -and $warning[0] -notmatch 'trage VM') "de waarschuwing noemt een meting en geen foutinjectie`n$($warning -join ' ')"
        Assert-True ((Get-ExperimentOutcomeText -Experiment $skipped).StartsWith('overgeslagen: ')) 'een overgeslagen meting'
        Assert-Equal 'EXPERIMENT: foutinjectie appid-meting; de test telt nooit als geslaagd' (Get-ExperimentBanner -Name 'appid-meting') 'het kader bovenaan'
        Assert-True ((Get-ExperimentProblem -Name 'appid-meting' -Experiment $experiment) -match '^postBuild\.experiment staat aan \(appid-meting\), dus de test telt niet mee: EXPERIMENT: foutinjectie appid-meting; de test telt nooit als geslaagd\. Uitkomst van de injectie: uitgevoerd in ') 'het probleem: de test slaagt nooit'

        $result = [pscustomobject]@{ Index = 1; Gallery = 'galerij1'; Region = 'westeurope'; Experiment = $experiment; ExperimentName = 'appid-meting'; Stage = 'klaar'; Early = $null; Probe = $null; Steps = @(); FirstCommand = $null; Layers = $null; StartEvidence = $null }
        $comparison = @(Get-ExperimentComparison -Result $result)
        Assert-True ($comparison.Count -eq 2 -and $comparison[0].StartsWith('Er is geen verwachting: dit is een meting.') -and $comparison[1].StartsWith('Gemeten: (1) gestopte dienst: OPEN') -and $comparison[1].Contains('(2) herstart: venster zonder blokkade') -and $comparison[1].Contains('Het oordeel: er is geen verwachting en dus geen oordeel: ') -and $comparison[1].EndsWith('en wat niet gemeten is, staat als NIET gemeten.')) "de vergelijking: geen verwachting, de antwoorden naast elkaar en een eigen oordeel`n$($comparison -join "`n")"
        $section = @(Get-ExperimentSectionLine -Result $result) -join "`n"
        foreach ($needle in @(
                '#### Test-VM 1 (gallery galerij1, regio westeurope)',
                '**EXPERIMENT: foutinjectie appid-meting; de test telt nooit als geslaagd.**',
                '- Wat: als laatste stap van de test (na de herstart, de probe, de aanvalstest, de lagen, de eindstand en de herstelladder) draaide de pipeline met Run Command `runcommand\Run-AppIdMeasurement.ps1`',
                '- Uitkomst van de injectie: uitgevoerd in ',
                '| Stap | Wat het script meldde |',
                '<details><summary>De pogingen van de student (',
                '- Er is geen verwachting: dit is een meting.',
                '- Gemeten: (1) gestopte dienst: OPEN',
                '- De antwoorden hierboven zijn voor het ontwerp van de bewaking (image/payload/README.md). De test van deze VM slaagt nooit')) {
            Assert-True ($section.Contains($needle)) "in de sectie van het experiment: $needle`n$section"
        }
        Assert-True ($section -notmatch 'De gevolgen voor AppLocker staan in de secties') 'de slotregel van de foutinjecties staat er niet (de meting heeft een eigen slotregel)'
        Assert-True ($section.IndexOf('| Stap | Wat het script meldde |') -lt $section.IndexOf('- Gemeten:')) 'de tabel staat voor de vergelijking'
        $skippedResult = [pscustomobject]@{ Index = 1; Gallery = 'galerij1'; Region = 'westeurope'; Experiment = $skipped; ExperimentName = 'appid-meting'; Stage = 'klaar'; Early = $null; Probe = $null; Steps = @(); FirstCommand = $null; Layers = $null; StartEvidence = $null }
        $skippedSection = @(Get-ExperimentSectionLine -Result $skippedResult) -join "`n"
        Assert-True ($skippedSection.Contains('- Uitkomst van de injectie: overgeslagen: er zijn nog maar 5 minuten over') -and -not $skippedSection.Contains('| Stap | Wat het script meldde |')) 'een overgeslagen meting heeft geen tabel, wel de uitkomst'
    }
}
finally {
    Remove-TestWorkspace -Path $work
}

Write-TestSummary
