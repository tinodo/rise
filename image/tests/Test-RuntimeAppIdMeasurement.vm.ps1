Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Run-AppIdMeasurement.ps1: de METING voor de bewaking van AppLocker midden in een examen, zoals de VM het script draait (Windows PowerShell 5.1, FullLanguage), met nepbronnen ($RiseAppIdProviders) en een nepklok:
# de dienst appidsvc is een kleine toestandsmachine (RUNNING, STOP_PENDING, STOPPED, START_PENDING), sc.exe, tasklist en taskkill zijn nagemaakt en een poging van de student is geblokkeerd of toegestaan volgens een model
# dat de test kiest. Er wordt geen account gemaakt, geen proces gestart en niets aan deze machine veranderd. Het echte stoppen en starten van appidsvc, het echte oordeel van AppLocker bij een gestopte dienst en wat 'sc failure'
# en taskkill op een beschermd proces doen, zijn hier NIET gemeten: dat kan alleen op een VM (dat is het doel van het script).

$runcommand = Join-Path (Get-ImageRoot) 'build\runcommand'
$script:MeasureScript = Join-Path $runcommand 'Run-AppIdMeasurement.ps1'
$testSecret = 'Zq7!kP2#mW9@xR4_'
$studentSid = 'S-1-5-21-111-222-333-1007'
$userSddl = 'D:(A;;CCLCSWRPWPDTLOCRRC;;;SY)(A;;CCDCLCSWRPWPDTLOCRSDRCWDWO;;;BA)(A;;CCLCSWLOCRRC;;;IU)(A;;CCLCSWLOCRRC;;;SU)'
$openSddl = 'D:(A;;CCLCSWRPWPDTLOCRRC;;;SY)(A;;CCLCSWRPWPDTLOCRRC;;;BU)'

# De nepbronnen als tekst, zodat ze in dezelfde sessie als het script draaien. $Record is een hashtable van de test; Tick laat de dienst door zijn toestanden lopen als de klok vooruitgaat.
$providerText = @'
$RiseAppIdProviders = @{
    Now = { ([datetime] '2026-12-25T20:00:00Z').AddSeconds([double] $Record.Clock) }
    Sleep = { param($Seconds) $Record.Clock = [double] $Record.Clock + [double] $Seconds; & $Record.Tick }
    'Password' = { [string] $Record.Secret }
    LanguageMode = { [string] $Record.Language }
    ModuleExists = { param($Path) $Record.Calls = $Record.Calls + 'ModuleExists'; [bool] $Record.ModuleExists }
    LoadLauncher = {
        param($Path)
        $Record.Calls = $Record.Calls + 'LoadLauncher'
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
    ServicesInProcess = { param($ProcessId) $Record.Calls = $Record.Calls + 'ServicesInProcess'; @($Record.Services) }
    KillPid = {
        param($ProcessId)
        $Record.Kills = $Record.Kills + [int] $ProcessId
        if ([int] $Record.KillExit -ne 0) { return @{ Exit = [int] $Record.KillExit; Lines = @('ERROR: The process with PID 1234 could not be terminated.', 'Reason: Access is denied.') } }
        $Record.State = 'STOPPED'
        $Record.Pid = 0
        if ($Record.Recover -eq 'auto') { $Record.Transitions = @($Record.Transitions) + @(@{ At = [double] $Record.Clock + [double] $Record.RecoverDelay; State = 'RUNNING'; Pid = 5555; Fresh = $true }) }
        @{ Exit = 0; Lines = @('SUCCESS: The process with PID 1234 has been terminated.') }
    }
    StaleUsers = { $Record.Calls = $Record.Calls + 'StaleUsers'; @() }
    CreateUser = {
        param($Name, $Pw)
        $Record.Calls = $Record.Calls + ('CreateUser ' + $Name)
        $Record.Passwords = $Record.Passwords + [string] $Pw
        if ($Record.Failing -contains 'CreateUser') { throw 'New-LocalUser mislukte' }
        $Record.Created = $Record.Created + $Name
        [string] $Record.Sid
    }
    Launch = {
        param($LaunchName, $User, $Pw)
        $Record.Launches = $Record.Launches + $LaunchName
        $Record.Passwords = $Record.Passwords + [string] $Pw
        $Record.Verdicts = $Record.Verdicts + ([string] $Record.State)
        if ($Record.Failing -contains 'Launch') { throw 'de launcher gooide' }
        $allowed = $false
        if ($Record.EnforceBaseline -eq 'off') { $allowed = $true }
        elseif (@('STOPPED', 'STOP_PENDING') -contains [string] $Record.State) { $allowed = ($Record.EnforceStopped -eq 'open') }
        elseif (([double] $Record.FreshAt -ge 0) -and ([double] $Record.Clock -lt ([double] $Record.FreshAt + [double] $Record.DelayAfterStart))) { $allowed = $true }
        if ($allowed) { return @{ Started = $true; Stage = ''; Error = 0; Code = 0; LogonType = 'BATCH' } }
        @{ Started = $false; Stage = 'create'; Error = 1260; Code = 2147943660; LogonType = 'BATCH' }
    }
    ProcessInfo = { param($LaunchName) @{ State = 'Ready'; LastResult = 42 } }
    StopProcess = { param($LaunchName) $Record.Stopped = $Record.Stopped + $LaunchName }
    CloseProcess = { param($LaunchName) $Record.Closed = $Record.Closed + $LaunchName }
    KillProcesses = { param($Name) $Record.Killed = $Record.Killed + $Name }
    RemoveUser = { param($Name) $Record.Removed = $Record.Removed + $Name }
    UserExists = { param($Name) [bool] $Record.UserStays }
    RemoveProfile = { param($Sid) $Record.ProfilesRemoved = $Record.ProfilesRemoved + $Sid }
    ProfileExists = { param($Sid) $false }
}
'@

function New-World {
    param([hashtable] $Init = @{})
    $world = @{
        Calls = @(); Sc = @(); Kills = @(); Launches = @(); Verdicts = @(); Passwords = @(); Created = @(); Removed = @(); Killed = @(); ProfilesRemoved = @(); Stopped = @(); Closed = @(); Failing = @()
        Clock = 0.0; State = 'RUNNING'; Pid = 1234; Transitions = @(); FreshAt = -1.0
        StopExit = 0; StopDelay = 1.0; StartDelay = 2.0
        EnforceBaseline = 'on'; EnforceStopped = 'closed'; DelayAfterStart = 0
        Sddl = $userSddl; Services = @('AppIDSvc')
        KillExit = 0; Recover = 'auto'; RecoverDelay = 5.0
        FailureExit = 0; FailureReset = '0'; FailureActions = '(none)'; FailureFlag = 'FALSE'
        Language = 'FullLanguage'; ModuleExists = $true; Launcher = 'ok'; UserStays = $false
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

# Draait Run-AppIdMeasurement.ps1 met nepbronnen en het resultaatbestand in $Work. Geeft de uitvoerregels, de kopregel als object, het resultaatbestand (tekst en regels) en het Record van de bronnen.
function Invoke-Measurement {
    param([string] $Work, [hashtable] $World = @{}, [string] $Stages = '', [hashtable] $Variables = @{}, [hashtable] $Override = @{})
    $Record = New-World -Init $World
    $resultFile = Join-Path $Work 'pipeline-appid-measure.txt'
    if (Test-Path -LiteralPath $resultFile) { Remove-Item -LiteralPath $resultFile -Force }
    $RiseAppIdResult = $resultFile
    $RiseAppIdModule = Join-Path $Work 'RiseLaunch.psm1'
    if ($Stages) { $RiseAppIdStages = $Stages }
    foreach ($key in $Variables.Keys) { Set-Variable -Name $key -Value $Variables[$key] }
    $block = [scriptblock]::Create($providerText + "`n`$RiseAppIdProviders")
    $RiseAppIdProviders = & $block
    foreach ($key in $Override.Keys) { $RiseAppIdProviders[$key] = $Override[$key] }
    $output = @(& $script:MeasureScript)
    $last = [string] $output[$output.Count - 1]
    $header = $null
    if ($last -match '^RISE-APPID (\{.*\})$') { $header = $Matches[1] | ConvertFrom-Json }
    $resultText = $null
    if (Test-Path -LiteralPath $resultFile) { $resultText = [IO.File]::ReadAllText($resultFile) }
    return [pscustomobject]@{
        Output = $output; Text = ($output -join "`n"); Last = $last; Header = $header; Record = $Record
        ResultText = $resultText; ResultLines = $(if ($null -ne $resultText) { @($resultText -split '~NL~') } else { @() })
    }
}

function Get-TextSha256 {
    param([string] $Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::ASCII.GetBytes($Text))).Replace('-', '').ToLowerInvariant()) }
    finally { $sha.Dispose() }
}

$work = New-TestWorkspace
try {
    Invoke-ImageTest -Name 'Run-AppIdMeasurement.ps1: alleen ASCII, LF, begint met een toelichting, raakt alleen de dienst appidsvc (nooit sc config of een ander beleid) en laat het wachtwoord nergens naartoe' -Action {
        $name = Split-Path -Leaf $script:MeasureScript
        $bytes = [IO.File]::ReadAllBytes($script:MeasureScript)
        Assert-Equal 0 @($bytes | Where-Object { $_ -gt 127 }).Count "$name bevat alleen ASCII"
        Assert-Equal 0 @($bytes | Where-Object { $_ -eq 13 }).Count "$name heeft LF als regeleinde"
        Assert-Equal 0 @(Get-Content -LiteralPath $script:MeasureScript | Where-Object { $_ -match '^[@-]' }).Count "$name heeft geen regel die met @ of - begint (az --scripts @bestand)"
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:MeasureScript, [ref] $tokens, [ref] $errors)
        Assert-Equal 0 $errors.Count "$name parst zonder fouten ($(@($errors | ForEach-Object { $_.Message }) -join '; '))"
        Assert-True ((@(Get-Content -LiteralPath $script:MeasureScript | Select-Object -First 3) -join ' ') -match '^# ') "$name begint met een toelichting"
        $source = (@(Get-Content -LiteralPath $script:MeasureScript | Where-Object { $_ -notmatch '^\s*#' }) -join "`n")
        Assert-True ($source -notmatch 'Set-AppLocker|Set-Service|Set-NetFirewall|Set-ItemProperty|New-ItemProperty|Unregister-|Register-ScheduledTask|Restart-|Stop-Service|Start-Service|Set-ExecutionPolicy|Out-File|Add-Content|reg(\.exe)? add|CiTool|--(update|remove)-policy|auditpol|wevtutil') "$name verandert niets aan het beleid, de firewall, de logboeken of een andere dienst"
        $commands = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ } | Sort-Object -Unique)
        $forbidden = @('Invoke-Expression', 'iex', 'Start-Process', 'Invoke-WebRequest', 'Invoke-RestMethod', 'Add-Type', 'Add-Content', 'Out-File', 'Set-AppLocker', 'Set-Service', 'Stop-Service', 'Start-Service', 'Restart-Service', 'Restart-Computer', 'Set-ItemProperty', 'New-ItemProperty', 'Register-ScheduledTask', 'Unregister-ScheduledTask', 'Set-ExecutionPolicy')
        Assert-Equal 0 @($commands | Where-Object { $forbidden -contains $_ }).Count "$name start niets los van de launcher en compileert niets zelf: $(@($commands | Where-Object { $forbidden -contains $_ }) -join ', ')"
        Assert-Equal 1 ([regex]::Matches($source, 'New-LocalUser').Count) "$name maakt een account: het tijdelijke studentaccount"
        Assert-Equal 1 ([regex]::Matches($source, 'Remove-LocalUser').Count) "$name verwijdert alleen dat account"
        Assert-Equal 1 ([regex]::Matches($source, 'Set-Content').Count) "$name schrijft een bestand: het resultaat (in C:\RISE\state)"
        Assert-True ($source -match "\`$resultFile = 'C:\\RISE\\state\\pipeline-appid-measure\.txt'") "$name schrijft naar het bestand van de pipeline in C:\RISE\state"
        # sc.exe krijgt alleen opdrachten voor appidsvc (en voor het lezen van het stuurprogramma appid), nooit config of delete.
        $scCommands = @([regex]::Matches($source, "Invoke-Sc -Arguments @\('([a-z]+)', '([a-z]+)'") | ForEach-Object { $_.Groups[1].Value + ' ' + $_.Groups[2].Value } | Sort-Object -Unique)
        Assert-Equal 0 @($scCommands | Where-Object { $_ -notmatch '^(query|queryex|qc|qfailure|qfailureflag|qtriggerinfo|sdshow|start|stop|failure|failureflag) (appidsvc|appid)$' }).Count "sc.exe krijgt alleen toegestane opdrachten voor appidsvc of appid: $($scCommands -join ', ')"
        Assert-True ($source -notmatch "'config'|'delete'|'create'|'sdset'|'privs'") "$name geeft sc.exe nooit config, delete, create, sdset of privs"
        Assert-Equal 0 @(@($source -split "`n") | Where-Object { $_ -match '(Write-Output|Add-Report|Write-Failure|Set-Content|ConvertTo-Line|Set-Fact).*\$(script:)?logonSecret\b' }).Count "$name laat het wachtwoord nergens naartoe gaan"
        Assert-True ($source -match "Get-Data -Name 'Launch' -Arguments @\(\`$launchName, \`$script:UserName, \`$script:LogonSecret\)" -and $source -match "Get-Data -Name 'CreateUser' -Arguments @\(\`$script:UserName, \`$script:LogonSecret\)") "$name geeft het wachtwoord alleen aan het account en aan de launcher"
        $languageAt = $source.IndexOf("Get-Data -Name 'LanguageMode'")
        Assert-True ($languageAt -ge 0 -and $languageAt -lt $source.IndexOf("Get-Data -Name 'LoadLauncher'") -and $languageAt -lt $source.IndexOf("Get-Data -Name 'CreateUser'") -and $languageAt -lt $source.IndexOf("Get-Data -Name 'StaleUsers'")) "$name controleert de taalmodus voordat het iets laadt of maakt"
    }

    Invoke-ImageTest -Name 'Run-AppIdMeasurement.ps1: een gestopte dienst die AppLocker openzet en een herstart met een vertraging: de tellingen, de seconden tot de eerste blokkade, de kopregel, het resultaatbestand met lengte en SHA-256, en alles wordt opgeruimd' -Action {
        $run = Invoke-Measurement -Work $work -World @{ EnforceStopped = 'open'; DelayAfterStart = 100 }
        $h = $run.Header
        Assert-True ($null -ne $h -and $h.ok -and $h.action -eq 'appid-measure' -and $h.stages -eq 'query,baseline,stopped,restart' -and $h.cleanup -and -not $h.clipped) "de kopregel`n$($run.Last)"
        Assert-True ($h.baseline -eq 'blocked' -and $h.baselineAttempts -eq 1) 'de basislijn: de eerste poging is geblokkeerd'
        Assert-True ($h.stopExit -eq 0 -and $h.stopReached -and $h.stoppedBlocked -eq 0 -and $h.stoppedAllowed -gt 0 -and $h.stoppedFailed -eq 0) "gestopt: alle pogingen toegestaan (AppLocker staat open)`n$($run.Last)"
        Assert-Equal 13 $h.stoppedAttempts 'een poging bij het begin en elke 5 seconden tot 60 seconden'
        Assert-True ($h.startExit -eq 0 -and $h.startRunningAfter -ge 2 -and $h.startRunningAfter -le 5) "de dienst draait na de herstart binnen enkele seconden: $($h.startRunningAfter)"
        Assert-True ($h.restartAllowed -gt 0 -and $h.restartBlocked -gt 0 -and $h.restartFailed -eq 0 -and $h.restartEnd -eq 'geblokkeerd') "na de herstart eerst toegestaan en dan geblokkeerd`n$($run.Last)"
        Assert-True ($h.restartFirstBlock -ge 100 -and $h.restartFirstBlock -le 105 -and $h.restartLastAllowed -lt $h.restartFirstBlock) "de eerste blokkade na de vertraging van 100 seconden: $($h.restartFirstBlock)"
        Assert-True ($h.studentStop -eq $false -and $h.studentStart -eq $false -and $h.process -eq 'alleen') 'de ACL laat Users niet stoppen of starten en het proces is alleen van appidsvc'
        Assert-True ($h.lines -eq @($run.ResultLines).Count -and $h.length -eq $run.ResultText.Length -and $h.sha256 -eq (Get-TextSha256 -Text $run.ResultText)) 'de lengte, de SHA-256 en het aantal regels in de kopregel kloppen met het bestand'
        Assert-True ($run.ResultText -cnotmatch '[^\x20-\x7e]' -and @($run.ResultLines | Where-Object { $_.Length -gt 600 }).Count -eq 0) 'alleen ASCII en elke regel hoogstens 600 tekens'
        Assert-True ($run.Text.Contains('Meting van appidsvc: query,baseline,stopped,restart;') -and $run.Text.Length -lt 3000) 'de zin boven de kopregel en een uitvoer ruim onder de 4096 tekens van Run Command'
        $first = @($run.ResultLines | Where-Object { $_ -like 'POGING *' })[0]
        Assert-True ($first -match '^POGING 1 stap=baseline t=0 dienst=RUNNING pid=1234 uitkomst=geblokkeerd fout=create:1260$') "de eerste poging: $first"
        Assert-True (@($run.ResultLines | Where-Object { $_ -like 'STAGE stopped pogingen=13 *' }).Count -eq 1) 'een samenvatting van de stap stopped'
        $user = (@($run.Record.Created))[0]
        Assert-True ($user -match '^riseapp[0-9a-f]{6}$' -and @($run.Record.Removed) -contains $user -and @($run.Record.Killed) -contains $user -and @($run.Record.ProfilesRemoved) -contains $studentSid) 'het account, zijn processen en zijn profiel zijn weer opgeruimd'
        Assert-Equal @($run.Record.Launches).Count @($run.Record.Closed).Count 'elke start is gesloten'
        Assert-True (@($run.Record.Passwords | Where-Object { $_ -ne $testSecret }).Count -eq 0 -and -not $run.Text.Contains($testSecret) -and -not $run.ResultText.Contains($testSecret)) 'het wachtwoord ging alleen naar het account en de launcher en staat in geen uitvoer en in geen bestand'
        Assert-Equal 'stop appidsvc' (@($run.Record.Sc | Where-Object { $_ -like 'stop *' })[0]) 'sc stop appidsvc'
        Assert-True (@($run.Record.Sc | Where-Object { $_ -like 'start *' }).Count -eq 1 -and @($run.Record.Sc | Where-Object { $_ -match '^(config|delete|create|sdset|privs|triggerinfo) ' }).Count -eq 0) 'een sc start en geen opdracht die de configuratie wijzigt'
        Assert-Equal 'RUNNING' $run.Record.State 'de dienst draait aan het eind weer'
    }

    Invoke-ImageTest -Name 'Run-AppIdMeasurement.ps1: een gestopte dienst die AppLocker dicht laat en een herstart zonder vertraging geven geblokkeerde pogingen overal; een stop die wordt geweigerd laat de dienst met rust' -Action {
        $closed = Invoke-Measurement -Work $work
        $h = $closed.Header
        Assert-True ($h.ok -and $h.stoppedAllowed -eq 0 -and $h.stoppedBlocked -eq 13 -and $h.restartAllowed -eq 0 -and $h.restartFirstBlock -eq 0 -and $h.restartLastAllowed -eq -1 -and $h.restartEnd -eq 'geblokkeerd') "dicht bij een gestopte dienst en direct weer na de herstart`n$($closed.Last)"
        $denied = Invoke-Measurement -Work $work -World @{ StopExit = 5 }
        $d = $denied.Header
        Assert-True ($d.ok -and $d.stopExit -eq 5 -and -not $d.stopReached -and $d.stoppedAttempts -eq 0) "een geweigerde stop (afsluitcode 5): er is niets te observeren`n$($denied.Last)"
        Assert-Equal 'RUNNING' $denied.Record.State 'de dienst draait nog'
        Assert-True (@($denied.Record.Sc | Where-Object { $_ -like 'stop *' }).Count -eq 2 -and @($denied.Record.Sc | Where-Object { $_ -like 'start *' }).Count -eq 1) 'de herstart probeert zijn eigen stop en de start meldt dat de dienst al draait'
        Assert-True ($d.startExit -eq 1056 -and $d.restartBlocked -gt 0 -and $d.restartAllowed -eq 0) "de pogingen tijdens de herstart zijn geblokkeerd (de dienst bleef draaien)`n$($denied.Last)"
        Assert-True (@($denied.ResultLines | Where-Object { $_ -like 'INFO de dienst is niet gestopt*' }).Count -eq 1) 'de regel die zegt dat er niets te observeren was'
    }

    Invoke-ImageTest -Name 'Run-AppIdMeasurement.ps1: geen blokkade in de basislijn betekent dat AppLocker niet handhaaft: de stappen die de dienst aanraken worden overgeslagen en er wordt niets gestopt, gestart of gewijzigd' -Action {
        $run = Invoke-Measurement -Work $work -World @{ EnforceBaseline = 'off' } -Stages 'query,baseline,stopped,restart,crash,failure'
        $h = $run.Header
        Assert-True ($h.ok -and $h.baseline -eq 'allowed' -and $h.baselineAttempts -eq 8 -and $h.stages -eq 'query,baseline,failure') "de basislijn is toegestaan en de stappen stopped, restart en crash zijn overgeslagen`n$($run.Last)"
        Assert-Equal 0 @($run.Record.Sc | Where-Object { $_ -match '^(stop|start) ' }).Count 'er is geen sc stop of sc start gegeven'
        Assert-Equal 0 @($run.Record.Kills).Count 'er is geen proces gestopt'
        Assert-True (@($run.ResultLines | Where-Object { $_ -like 'INFO AppLocker handhaaft nu niet*' }).Count -eq 1 -and @($run.ResultLines | Where-Object { $_ -like 'INFO stap * overgeslagen: de basislijn gaf geen blokkade' }).Count -eq 3) 'de uitleg en de overgeslagen stappen staan in het rapport'
        Assert-True ($h.PSObject.Properties['failureSetExit'].Value -eq 0) 'de stap failure draait wel (hij raakt het beleid niet aan)'
        $none = Invoke-Measurement -Work $work -World @{ Failing = @('Launch') } -Stages 'baseline'
        Assert-True ($none.Header.ok -and $none.Header.baseline -eq 'failed' -and $none.Header.baselineAttempts -eq 8) "een launcher die faalt: de basislijn is 'failed' (geen oordeel over AppLocker)`n$($none.Last)"
    }

    Invoke-ImageTest -Name 'Run-AppIdMeasurement.ps1: de stap query leest alleen en meldt of gewone gebruikers de dienst mogen stoppen of starten en of het proces van appidsvc gedeeld is' -Action {
        $run = Invoke-Measurement -Work $work -Stages 'query'
        $h = $run.Header
        Assert-True ($h.ok -and $h.stages -eq 'query' -and $h.attempts -eq 0 -and $h.studentStop -eq $false -and $h.studentStart -eq $false -and $h.process -eq 'alleen') "alleen query: geen account, geen launcher, geen pogingen`n$($run.Last)"
        Assert-Equal 0 @($run.Record.Calls | Where-Object { $_ -match 'LoadLauncher|CreateUser|StaleUsers|ModuleExists' }).Count 'zonder student wordt de launcher niet geladen en geen account gemaakt'
        Assert-Equal 0 @($run.Record.Sc | Where-Object { $_ -match '^(stop|start|failure|failureflag) ' }).Count 'alleen leesopdrachten'
        Assert-True (@($run.Record.Sc | Where-Object { $_ -eq 'query appid' }).Count -eq 1 -and @($run.Record.Sc | Where-Object { $_ -eq 'sdshow appidsvc' }).Count -eq 1 -and @($run.Record.Sc | Where-Object { $_ -eq 'qfailure appidsvc' }).Count -eq 1) 'het stuurprogramma appid en sdshow, qfailure worden gelezen'
        $users = Invoke-Measurement -Work $work -World @{ Sddl = $openSddl } -Stages 'query'
        Assert-True ($users.Header.studentStop -eq $true -and $users.Header.studentStart -eq $true) "een ACE waarmee Users de dienst mogen stoppen en starten wordt gemeld`n$($users.Last)"
        Assert-True (@($users.ResultLines | Where-Object { $_ -match '^INFO sdshow: 2 ACE\(s\); gewone gebruikers: BU:stop/start$' }).Count -eq 1) "de regel over de ACE`n$($users.ResultText)"
        $shared = Invoke-Measurement -Work $work -World @{ Services = @('AppIDSvc', 'Dnscache') } -Stages 'query'
        Assert-Equal 'gedeeld' $shared.Header.process 'een proces met een andere dienst is gedeeld'
        $unknown = Invoke-Measurement -Work $work -World @{ Services = @() } -Stages 'query'
        Assert-Equal 'onbekend' $unknown.Header.process 'zonder antwoord is het onbekend'
    }

    Invoke-ImageTest -Name 'Run-AppIdMeasurement.ps1: de stap failure stelt de herstelacties in en leest ze terug; een geweigerde opdracht (afsluitcode 5) is een uitkomst en geen fout' -Action {
        $run = Invoke-Measurement -Work $work -Stages 'failure'
        $h = $run.Header
        Assert-True ($h.ok -and $h.failureSetExit -eq 0 -and $h.failureFlagExit -eq 0) "de herstelacties zijn ingesteld`n$($run.Last)"
        Assert-Equal 'failure appidsvc reset= 86400 actions= restart/5000/restart/5000/restart/30000' (@($run.Record.Sc | Where-Object { $_ -like 'failure *' })[0]) 'de opdracht: een herstart na 5, 5 en 30 seconden en een telling die na een dag wordt gewist'
        Assert-Equal 'failureflag appidsvc 1' (@($run.Record.Sc | Where-Object { $_ -like 'failureflag *' })[0]) 'de vlag voor een stop met een afsluitcode anders dan 0'
        Assert-True (@($run.ResultLines | Where-Object { $_ -like 'SC qfailure-na exit=0 *restart/5000/restart/5000/restart/30000*' }).Count -eq 1 -and @($run.ResultLines | Where-Object { $_ -like 'SC qfailureflag-na exit=0 *TRUE*' }).Count -eq 1) "het terugleze toont de nieuwe instelling`n$($run.ResultText)"
        $denied = Invoke-Measurement -Work $work -World @{ FailureExit = 5 } -Stages 'failure'
        Assert-True ($denied.Header.ok -and $denied.Header.failureSetExit -eq 5 -and $denied.Header.failureFlagExit -eq 5) "geweigerd: afsluitcode 5 en de uitvoer van sc.exe staat in het rapport`n$($denied.Last)"
        Assert-True (@($denied.ResultLines | Where-Object { $_ -like 'SC failure exit=5 *Access is denied*' }).Count -eq 1) 'de weigering staat in het rapport'
    }

    Invoke-ImageTest -Name 'Run-AppIdMeasurement.ps1: de stap crash stopt alleen een proces dat alleen van appidsvc is, meldt een geweigerde taskkill, een herstel door de dienst zelf en een start met de hand' -Action {
        $auto = Invoke-Measurement -Work $work -World @{ EnforceStopped = 'open'; DelayAfterStart = 10 } -Stages 'baseline,crash' -Variables @{ RiseAppIdCrashSeconds = 30 }
        $h = $auto.Header
        Assert-True ($h.ok -and $h.c1Kill -eq 'killed' -and $h.c1Exit -eq 0 -and $h.c1Manual -eq $false -and $h.c1Recovered -ge 5 -and $h.c1Recovered -le 10) "gestopt en de dienst herstelt zichzelf na 5 seconden`n$($auto.Last)"
        Assert-Equal '1234' ((@($auto.Record.Kills)) -join ',') 'taskkill kreeg het procesnummer van appidsvc'
        Assert-True ($h.c1Allowed -gt 0 -and $h.c1Blocked -gt 0) 'tijdens de uitval lukten pogingen niet te blokkeren (de dienst was weg) en daarna geblokkeerd'
        $manual = Invoke-Measurement -Work $work -World @{ Recover = 'never'; EnforceStopped = 'open' } -Stages 'baseline,crash' -Variables @{ RiseAppIdCrashSeconds = 20 }
        Assert-True ($manual.Header.c1Kill -eq 'killed' -and $manual.Header.c1Manual -eq $true -and $manual.Header.c1Recovered -eq -1 -and $manual.Header.endState -eq 'RUNNING') "de dienst kwam niet terug: het script start hem met de hand`n$($manual.Last)"
        Assert-Equal 1 @($manual.Record.Sc | Where-Object { $_ -like 'start *' }).Count 'een sc start met de hand'
        $denied = Invoke-Measurement -Work $work -World @{ KillExit = 1 } -Stages 'baseline,crash'
        Assert-True ($denied.Header.c1Kill -eq 'denied' -and $denied.Header.c1Exit -eq 1 -and $denied.Header.endState -eq 'RUNNING') "een beschermd proces laat zich niet stoppen: kill=denied`n$($denied.Last)"
        $shared = Invoke-Measurement -Work $work -World @{ Services = @('AppIDSvc', 'Dnscache') } -Stages 'baseline,crash'
        Assert-True ($shared.Header.c1Kill -eq 'skipped' -and @($shared.Record.Kills).Count -eq 0) 'een proces met een andere dienst wordt niet gestopt'
        $twice = Invoke-Measurement -Work $work -World @{ Recover = 'auto' } -Stages 'baseline,crash,failure,crash' -Variables @{ RiseAppIdCrashSeconds = 20 }
        Assert-True ($twice.Header.ok -and $twice.Header.c1Kill -eq 'killed' -and $twice.Header.c2Kill -eq 'killed' -and $twice.Header.failureSetExit -eq 0 -and $twice.Header.stages -eq 'baseline,crash,failure,crash') "twee keer crash, voor en na failure`n$($twice.Last)"
        Assert-True (@($twice.ResultLines | Where-Object { $_ -like 'SC crash1-qfailure exit=0 *(none)*' }).Count -eq 1 -and @($twice.ResultLines | Where-Object { $_ -like 'SC crash2-qfailure exit=0 *restart/5000*' }).Count -eq 1) 'de herstelacties voor elke crash staan in het rapport: eerst geen, dan de ingestelde'
    }

    Invoke-ImageTest -Name 'Run-AppIdMeasurement.ps1: voorwaarden en fouten: een onbekende stap, een sessie in Constrained Language Mode, een launcher die ontbreekt of niet werkt en een account dat niet te maken is geven een reden zonder iets te wijzigen' -Action {
        $unknown = Invoke-Measurement -Work $work -Stages 'query,reboot'
        Assert-True ($unknown.Header.ok -eq $false -and $unknown.Header.reason -eq 'stages-invalid' -and @($unknown.Record.Sc).Count -eq 0) "een onbekende stap: stages-invalid`n$($unknown.Last)"
        $double = Invoke-Measurement -Work $work -Stages 'query,query'
        Assert-Equal 'stages-invalid' $double.Header.reason 'dezelfde stap twee keer (behalve crash) is ongeldig'
        $language = Invoke-Measurement -Work $work -World @{ Language = 'ConstrainedLanguage' }
        Assert-True ($language.Header.reason -eq 'language-mode' -and @($language.Record.Sc).Count -eq 0 -and @($language.Record.Created).Count -eq 0) "Constrained Language Mode: language-mode, geen sc.exe, geen account`n$($language.Last)"
        $missing = Invoke-Measurement -Work $work -World @{ ModuleExists = $false }
        Assert-True ($missing.Header.reason -eq 'module-missing' -and @($missing.Record.Sc).Count -eq 0) 'de launcher ontbreekt: module-missing'
        $unavailable = Invoke-Measurement -Work $work -World @{ Launcher = 'unavailable' }
        Assert-True ($unavailable.Header.reason -eq 'launcher-unavailable' -and $unavailable.Header.detail -like 'add-type *' -and @($unavailable.Record.Sc).Count -eq 0) 'de launcher werkt niet: launcher-unavailable'
        $user = Invoke-Measurement -Work $work -World @{ Failing = @('CreateUser') }
        Assert-True ($user.Header.reason -eq 'user-failed' -and @($user.Record.Sc).Count -eq 0 -and @($user.Record.Removed).Count -eq 1) 'het account is niet te maken: user-failed, en wat er misschien half bestond wordt opgeruimd'
        $noStudent = Invoke-Measurement -Work $work -World @{ Language = 'ConstrainedLanguage' } -Stages 'query,failure'
        Assert-True ($noStudent.Header.ok -and $noStudent.Header.stages -eq 'query,failure') 'zonder student is de taalmodus geen voorwaarde'
        $broken = Invoke-Measurement -Work $work -Override @{ Sc = { param($ScArguments) throw 'sc.exe kapot' } } -Stages 'query,baseline'
        Assert-True ($broken.Header.ok -and $broken.Header.baseline -eq 'blocked') "een sc.exe die faalt breekt de meting niet af (afsluitcode -1 met de reden)`n$($broken.Last)"
        Assert-True (@($broken.ResultLines | Where-Object { $_ -like 'SC qc exit=-1 uitvoer=sc.exe kapot' }).Count -eq 1) 'de reden staat in het rapport'
        $cleanup = Invoke-Measurement -Work $work -World @{ UserStays = $true }
        Assert-True ($cleanup.Header.ok -and -not $cleanup.Header.cleanup -and @($cleanup.ResultLines | Where-Object { $_ -like 'EINDE *opruimen=het account bestaat nog*' }).Count -eq 1) 'een account dat blijft staan komt in het rapport en cleanup is false'
    }

    Invoke-ImageTest -Name 'Run-AppIdMeasurement.ps1: het rapport blijft onder de grens: een groot venster wordt afgekapt op 20000 tekens met de SHA-256 van wat er staat, het aantal pogingen is begrensd en de tijdslimiet slaat stappen over' -Action {
        $big = Invoke-Measurement -Work $work -Stages 'baseline,restart' -Variables @{ RiseAppIdRestartSeconds = 100000; RiseAppIdMaxMinutes = 100000 }
        Assert-True ($big.Header.ok -and $big.Header.clipped -and $big.Header.length -eq 20000 -and $big.ResultText.Length -eq 20000 -and $big.Header.sha256 -eq (Get-TextSha256 -Text $big.ResultText)) "afgekapt met clipped true en de SHA-256 van wat er staat`n$($big.Last)"
        Assert-Equal 260 $big.Header.attempts 'hoogstens 260 pogingen'
        Assert-True ($big.Last.Length -lt 3000 -and $big.Text.Length -lt 3500) 'de uitvoer van het script blijft ruim onder de 4096 tekens'
        $limit = Invoke-Measurement -Work $work -Stages 'baseline,stopped,restart' -Variables @{ RiseAppIdMaxMinutes = 1; RiseAppIdStoppedSeconds = 90 }
        Assert-True ($limit.Header.ok -and $limit.Header.stages -eq 'baseline,stopped' -and @($limit.ResultLines | Where-Object { $_ -like 'INFO stap restart overgeslagen: de tijdslimiet van 1 minuten is om' }).Count -eq 1) "de tijdslimiet slaat de volgende stap over`n$($limit.Last)"
        $fast = Invoke-Measurement -Work $work -Stages 'baseline,stopped' -Variables @{ RiseAppIdIntervalSeconds = 20; RiseAppIdStoppedSeconds = 60 }
        Assert-Equal 4 $fast.Header.stoppedAttempts 'een interval van 20 seconden geeft vier pogingen in 60 seconden'
    }
}
finally {
    Remove-TestWorkspace -Path $work
}

Write-TestSummary
