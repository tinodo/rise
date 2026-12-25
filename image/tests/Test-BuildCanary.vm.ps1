Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Run-EnforcementCanary.ps1: de KANARIE (hoe snel na het opstarten handhaaft AppLocker?), zoals de VM het script draait: Windows PowerShell 5.1, FullLanguage, met nepbronnen ($RiseCanaryProviders) en een nepklok (Now en
# Sleep), zodat 12 minuten in een fractie van een seconde voorbij zijn. De bestanden van het script (de meting van het beleid en het resultaat) staan in een tijdelijke map; de controlesom is de echte. Er wordt geen
# account gemaakt, geen proces gestart en niets aan deze machine veranderd: elke bron die dat zou doen, is nagemaakt. Het echte starten van een proces als een tijdelijke student (LogonUser, CreateProcessAsUser) en het
# echte blokkeren door AppLocker zijn hier NIET gemeten: dat kan alleen op een VM. De pipeline-kant (de kopregel, de stukken, de uitkomst en de sectie) staat in Test-BuildRounds.ps1.

$runcommand = Join-Path (Get-ImageRoot) 'build\runcommand'
$canaryScript = Join-Path $runcommand 'Run-EnforcementCanary.ps1'
$windowsPowerShell = Get-Command powershell.exe -ErrorAction SilentlyContinue

$studentSid = 'S-1-5-21-111-222-333-1005'
$testSecret = 'Aa1!' + ('x' * 20)
$policyA = '<AppLockerPolicy Version="1"><RuleCollection Type="Exe" EnforcementMode="Enabled"><FilePathRule Id="a" Name="Windows" Action="Allow"><Conditions /></FilePathRule><FilePathRule Id="b" Name="Temp" Action="Deny"><Conditions /></FilePathRule></RuleCollection></AppLockerPolicy>'
$policyB = $policyA.Replace('Name="Temp"', 'Name="Temp2"') + '<FileHashRule Id="c" Name="Hash" Action="Deny"><Conditions /></FileHashRule>'

# De nepbronnen als tekst, zodat dezelfde bronnen ook in een kindproces draaien. $Record is een hashtable van de test. De klok loopt alleen vooruit als het script slaapt: 30 seconden na het opstarten bij de eerste poging.
$canaryProviderText = @'
$RiseCanaryProviders = @{
    Now = { ([datetime] '2026-12-25T02:00:30Z').AddSeconds([double] $Record.Elapsed) }
    Sleep = { param($Seconds) $Record.Sleeps = $Record.Sleeps + [double] $Seconds; $Record.Elapsed = $Record.Elapsed + [double] $Seconds }
    Random = { param($Max) [int] $Record.Jitter }
    LanguageMode = { [string] $Record.Language }
    BootTime = { if ($Record.Failing -contains 'BootTime') { throw 'CIM kapot' }; [datetime] '2026-12-25T02:00:00Z' }
    FirstBoot = { param($Path) if ($Record.Failing -contains 'FirstBoot') { throw 'first-boot.json bestaat niet' }; @{ Result = 'success'; Apply = '2026-12-25T01:52:20Z'; ApplyStatus = 'ok'; Finished = '2026-12-25T01:52:30Z' } }
    AppId = { if ($Record.Failing -contains 'AppId') { throw 'Get-Service kapot' }; 'Running' }
    Policy = {
        if ($Record.Failing -contains 'Policy') { throw 'AppLocker kapot' }
        $n = [int] $Record.PolicyCalls
        $Record.PolicyCalls = $n + 1
        if (([int] $Record.PolicyChangeAt -ge 0) -and ($n -ge [int] $Record.PolicyChangeAt)) { return [string] $Record.XmlB }
        [string] $Record.XmlA
    }
    Static = { param($XmlFile, $Path, $Sid, $Name) $Record.Calls = $Record.Calls + 'Static'; if ($Record.Failing -contains 'Static') { throw 'Test-AppLockerPolicy kapot' }; 'Denied' }
    ModuleExists = { param($Path) $Record.Calls = $Record.Calls + ('ModuleExists ' + $Path); [bool] $Record.ModuleExists }
    LoadLauncher = {
        param($Path)
        $Record.Calls = $Record.Calls + 'LoadLauncher'
        if ($Record.Failing -contains 'LoadLauncher') { throw 'Import-Module mislukte' }
        if ($Record.Launcher -eq 'unavailable') { return @{ Available = $false; Code = 'add-type'; Detail = 'csc faalde' } }
        @{ Available = $true; Code = ''; Detail = 'language-mode=FullLanguage' }
    }
    StaleUsers = { $Record.Calls = $Record.Calls + 'StaleUsers'; @($Record.Stale) }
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
        $Record.Calls = $Record.Calls + ('Launch ' + $LaunchName)
        $Record.Launches = $Record.Launches + $LaunchName
        $Record.Passwords = $Record.Passwords + [string] $Pw
        $k = @($Record.Launches).Count
        if ($Record.Launch -eq 'throws') { throw 'de launcher gooide' }
        if ($Record.Launch -eq 'fails') { return @{ Started = $false; Stage = 'logon'; Error = 1385; Code = 2147943785; LogonType = 'BATCH' } }
        if (($Record.Launch -eq 'blocked') -and ($k -ge [int] $Record.BlockAt)) { return @{ Started = $false; Stage = 'create'; Error = 1260; Code = 2147943660; LogonType = 'BATCH' } }
        if (($Record.Launch -eq 'blockedhr') -and ($k -ge [int] $Record.BlockAt)) { return @{ Started = $false; Stage = 'create'; Error = 5; Code = 2147943660; LogonType = 'INTERACTIVE' } }
        @{ Started = $true; Stage = 'done'; Error = 0; Code = 0; LogonType = 'BATCH' }
    }
    ProcessInfo = {
        param($LaunchName)
        if ($Record.Process -eq 'running') { return @{ State = 'Running'; LastResult = 267009 } }
        @{ State = 'Ready'; LastResult = 42 }
    }
    StopProcess = { param($LaunchName) $Record.Stopped = $Record.Stopped + $LaunchName }
    CloseProcess = { param($LaunchName) $Record.Closed = $Record.Closed + $LaunchName }
    KillProcesses = { param($Name) $Record.Calls = $Record.Calls + ('KillProcesses ' + $Name); $Record.Killed = $Record.Killed + $Name }
    RemoveUser = { param($Name) $Record.Calls = $Record.Calls + ('RemoveUser ' + $Name); $Record.Removed = $Record.Removed + $Name; if ($Record.Failing -contains 'RemoveUser') { throw 'Remove-LocalUser mislukte' } }
    UserExists = { param($Name) [bool] $Record.UserStays }
    RemoveProfile = { param($Sid) $Record.ProfilesRemoved = $Record.ProfilesRemoved + $Sid }
    ProfileExists = { param($Sid) [bool] $Record.ProfileStays }
}
'@

function New-CanaryRecord {
    return @{
        Calls = @()
        Failing = @()
        Elapsed = 0
        Sleeps = @()
        Jitter = 5
        Language = 'FullLanguage'
        ModuleExists = $true
        Launcher = 'ok'
        Stale = @()
        Created = @()
        Passwords = @()
        Launches = @()
        Stopped = @()
        Closed = @()
        Killed = @()
        Removed = @()
        ProfilesRemoved = @()
        UserStays = $false
        ProfileStays = $false
        Launch = 'allowed'
        BlockAt = 3
        Process = 'ready'
        PolicyCalls = 0
        PolicyChangeAt = -1
        XmlA = $policyA
        XmlB = $policyB
        Sid = $studentSid
        Secret = $testSecret
    }
}

function New-CanaryProvider {
    param([hashtable] $Override = @{})
    $block = [scriptblock]::Create($canaryProviderText + "`n`$RiseCanaryProviders")
    $providers = & $block
    foreach ($key in $Override.Keys) { $providers[$key] = $Override[$key] }
    return $providers
}

# Draait Run-EnforcementCanary.ps1 met nepbronnen en de bestanden in $Work. Geeft de uitvoerregels, de kopregel als object, het resultaatbestand (de regels, de lengte, de SHA-256) en het Record van de bronnen.
function Invoke-Canary {
    param([string] $Work, [hashtable] $RecordInit = @{}, [hashtable] $Override = @{}, [object] $Minutes = $null, [object] $Seconds = $null, [object] $Interval = $null, [object] $Jitter = $null, [string] $ResultFile = '', [switch] $OwnPassword, [switch] $KeepFiles)
    $Record = New-CanaryRecord
    foreach ($key in $RecordInit.Keys) { $Record[$key] = $RecordInit[$key] }
    if (-not $ResultFile) { $ResultFile = Join-Path $Work 'pipeline-canary.txt' }
    $policyFile = Join-Path $Work 'pipeline-canary-policy.xml'
    if (-not $KeepFiles) {
        foreach ($old in @($ResultFile, $policyFile)) { if (Test-Path -LiteralPath $old) { Remove-Item -LiteralPath $old -Force } }
    }
    $RiseCanaryResult = $ResultFile
    $RiseCanaryPolicyFile = $policyFile
    $RiseCanaryFirstBoot = Join-Path $Work 'first-boot.json'
    $RiseCanaryModule = Join-Path $Work 'RiseLaunch.psm1'
    if ($null -ne $Minutes) { $RiseCanaryMinutes = [int] $Minutes }
    if ($null -ne $Seconds) { $RiseCanarySeconds = [int] $Seconds }
    if ($null -ne $Interval) { $RiseCanaryInterval = [int] $Interval }
    if ($null -ne $Jitter) { $RiseCanaryJitter = [int] $Jitter }
    $RiseCanaryProviders = New-CanaryProvider -Override $Override
    if (-not $OwnPassword) { $RiseCanaryProviders['Password'] = { [string] $Record.Secret } }
    $output = @(& $canaryScript)
    $last = [string] $output[$output.Count - 1]
    $header = $null
    if ($last -match '^RISE-CANARY (\{.*\})$') { $header = $Matches[1] | ConvertFrom-Json }
    $resultText = $null
    if (Test-Path -LiteralPath $ResultFile) { $resultText = [IO.File]::ReadAllText($ResultFile) }
    return [pscustomobject]@{
        Output = $output; Text = ($output -join "`n"); Last = $last; Header = $header; Record = $Record
        ResultText = $resultText; ResultLines = $(if ($null -ne $resultText) { @($resultText -split '~NL~') } else { @() }); ResultFile = $ResultFile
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
    Invoke-ImageTest -Name 'Run-EnforcementCanary.ps1: alleen ASCII, LF, geen regel met @ of -, begint met een toelichting, wijzigt niets buiten het eigen account en de bestanden van de pipeline en laat het wachtwoord nergens naartoe' -Action {
        $name = Split-Path -Leaf $canaryScript
        $bytes = [IO.File]::ReadAllBytes($canaryScript)
        Assert-Equal 0 @($bytes | Where-Object { $_ -gt 127 }).Count "$name bevat alleen ASCII"
        Assert-Equal 0 @($bytes | Where-Object { $_ -eq 13 }).Count "$name heeft LF als regeleinde"
        Assert-Equal 0 @(Get-Content -LiteralPath $canaryScript | Where-Object { $_ -match '^[@-]' }).Count "$name heeft geen regel die met @ of - begint (az --scripts @bestand)"
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($canaryScript, [ref] $tokens, [ref] $errors)
        Assert-Equal 0 $errors.Count "$name parst zonder fouten ($(@($errors | ForEach-Object { $_.Message }) -join '; '))"
        Assert-True ((@(Get-Content -LiteralPath $canaryScript | Select-Object -First 3) -join ' ') -match '^# ') "$name begint met een toelichting"
        $source = (@(Get-Content -LiteralPath $canaryScript | Where-Object { $_ -notmatch '^\s*#' }) -join "`n")
        Assert-True ($source -notmatch 'Set-AppLocker|Set-Service|Set-NetFirewall|Set-ItemProperty|New-ItemProperty|Unregister-|Register-ScheduledTask|Restart-|Stop-Service|Set-ExecutionPolicy|Out-File|Add-Content|reg(\.exe)? add|sc\.exe.{0,20}\sconfig|CiTool|--(update|remove)-policy|auditpol|wevtutil.{0,40}\ssl\s') "$name verandert niets aan het beleid, de diensten, de firewall of de logboeken"
        $commands = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ } | Sort-Object -Unique)
        $forbidden = @('Invoke-Expression', 'iex', 'Start-Process', 'Invoke-WebRequest', 'Invoke-RestMethod', 'Add-Type', 'Add-Content', 'Out-File', 'Set-AppLocker', 'Set-Service', 'Stop-Service', 'Restart-Service', 'Restart-Computer', 'Set-NetFirewallProfile', 'Set-ItemProperty', 'New-ItemProperty', 'Register-ScheduledTask', 'Unregister-ScheduledTask', 'Set-ExecutionPolicy')
        Assert-Equal 0 @($commands | Where-Object { $forbidden -contains $_ }).Count "$name start niets los van de launcher, haalt niets op en compileert niets zelf (dat doet de launcher van het image): $(@($commands | Where-Object { $forbidden -contains $_ }) -join ', ')"
        Assert-Equal 1 ([regex]::Matches($source, 'New-LocalUser').Count) "$name maakt een account: het tijdelijke studentaccount"
        Assert-Equal 1 ([regex]::Matches($source, 'Remove-LocalUser').Count) "$name verwijdert alleen dat account"
        Assert-Equal 2 ([regex]::Matches($source, 'Set-Content').Count) "$name schrijft twee bestanden: het beleid van de meting en het resultaat (in C:\RISE\state)"
        Assert-True ($source -match "\`$resultFile = 'C:\\RISE\\state\\pipeline-canary\.txt'" -and $source -match "\`$policyFile = 'C:\\RISE\\state\\pipeline-canary-policy\.xml'") "$name schrijft naar de bestanden van de pipeline in C:\RISE\state"
        # Het wachtwoord gaat alleen naar het maken van het account en naar de launcher, nooit naar de uitvoer, het rapport of een bestand.
        Assert-Equal 0 @(@($source -split "`n") | Where-Object { $_ -match '(Write-Output|\$report|Write-Failure|Set-Content|ConvertTo-Line).*\$logonSecret\b' }).Count "$name laat het wachtwoord nergens naartoe gaan"
        Assert-True ($source -match "Get-Data -Name 'Launch' -Arguments @\(\`$launchName, \`$userName, \`$logonSecret\)" -and $source -match "Get-Data -Name 'CreateUser' -Arguments @\(\`$userName, \`$logonSecret\)") "$name geeft het wachtwoord alleen aan het account en aan de launcher"
        $languageAt = $source.IndexOf("Get-Data -Name 'LanguageMode'")
        Assert-True ($languageAt -ge 0 -and $languageAt -lt $source.IndexOf("Get-Data -Name 'LoadLauncher'") -and $languageAt -lt $source.IndexOf("Get-Data -Name 'CreateUser'") -and $languageAt -lt $source.IndexOf("Get-Data -Name 'StaleUsers'")) "$name controleert de taalmodus voordat het iets laadt of maakt"
    }

    Invoke-ImageTest -Name 'Run-EnforcementCanary.ps1: de eerste blokkade na N seconden stopt de meting; de seconden sinds het opstarten en sinds apply-profile, de kopregel, het resultaatbestand met lengte en SHA-256, en alles wordt opgeruimd' -Action {
        $run = Invoke-Canary -Work $work -RecordInit @{ Launch = 'blocked'; BlockAt = 3 }
        $h = $run.Header
        Assert-True ($null -ne $h -and $h.ok -and $h.action -eq 'canary' -and $h.enforced -and $h.stop -eq 'blocked' -and $h.attempts -eq 3 -and $h.failed -eq 0 -and $h.first -eq 30 -and $h.last -eq 80 -and $h.blockedAt -eq 80 -and $h.blockedApply -eq 540 -and $h.minutes -eq 12 -and $h.cleanup -and -not $h.clipped) "de kopregel`n$($run.Last)"
        Assert-True ($run.Text.Contains('Kanarie: blocked na 3 pogingen; AppLocker blokkeerde na 80 s sinds het opstarten')) 'de zin boven de kopregel'
        $shaA = Get-TextSha256 -Text $policyA
        $expected = @(
            'INFO nu=2026-12-25T02:00:30Z opstart=2026-12-25T02:00:00Z eerstestart=success apply-profile=2026-12-25T01:52:20Z (ok) taalmodus=FullLanguage launcher=language-mode=FullLanguage'
            "SAMPLE time=2026-12-25T02:00:30Z sha256=$shaA rules=2"
            'INFO statisch oordeel van Test-AppLockerPolicy voor cmd.exe en de student: Denied'
            'POGING 1 tijd=2026-12-25T02:00:30Z opstart=30 profiel=490 uitkomst=toegestaan afsluitcode=42 type=BATCH appidsvc=Running'
            "SAMPLE time=2026-12-25T02:00:55Z sha256=$shaA rules=2"
            'POGING 2 tijd=2026-12-25T02:00:55Z opstart=55 profiel=515 uitkomst=toegestaan afsluitcode=42 type=BATCH appidsvc=Running'
            "SAMPLE time=2026-12-25T02:01:20Z sha256=$shaA rules=2"
            'POGING 3 tijd=2026-12-25T02:01:20Z opstart=80 profiel=540 uitkomst=geblokkeerd fout=create:1260 type=BATCH appidsvc=Running'
            "SAMPLE time=2026-12-25T02:01:20Z sha256=$shaA rules=2"
            'EINDE stop=blocked pogingen=3 mislukt=0 opruimen=ok')
        Assert-Equal ($expected -join "`n") ($run.ResultLines -join "`n") 'het resultaatbestand: de regels INFO, SAMPLE, POGING en EINDE in volgorde'
        Assert-True ($h.lines -eq 10 -and $h.length -eq $run.ResultText.Length -and $h.sha256 -eq (Get-TextSha256 -Text $run.ResultText)) 'de lengte, de SHA-256 en het aantal regels in de kopregel kloppen met het bestand'
        Assert-True ($run.ResultText -cnotmatch '[^\x20-\x7e]' -and @($run.ResultLines | Where-Object { $_.Length -gt 400 }).Count -eq 0) 'alleen ASCII en elke regel hoogstens 400 tekens'
        Assert-Equal '25,25' ((@($run.Record.Sleeps) | ForEach-Object { [string] [int] $_ }) -join ',') 'de pauzes: 20 seconden plus de spreiding van 5'
        $calls = @($run.Record.Calls)
        Assert-True ($calls[0] -like 'ModuleExists *' -and $calls[1] -eq 'LoadLauncher' -and $calls[2] -eq 'StaleUsers' -and $calls[3] -match '^CreateUser risecan[0-9a-f]{6}$' -and $calls[4] -eq 'Static') "de volgorde: de launcher, de resten van eerdere metingen, het account en het statische oordeel`n$($calls -join ' | ')"
        $user = $calls[3].Substring('CreateUser '.Length)
        Assert-True (@($run.Record.Created) -contains $user -and @($run.Record.Removed) -contains $user -and @($run.Record.Killed) -contains $user -and @($run.Record.ProfilesRemoved) -contains $studentSid) 'het account, zijn processen en zijn profiel zijn weer opgeruimd'
        Assert-Equal 'canary1,canary2,canary3' (@($run.Record.Launches) -join ',') 'drie starten'
        Assert-Equal 'canary1,canary2,canary3' (@($run.Record.Closed) -join ',') 'elke start is gesloten'
        Assert-True (@($run.Record.Passwords).Count -eq 4 -and @($run.Record.Passwords | Where-Object { $_ -ne $testSecret }).Count -eq 0) 'het wachtwoord ging naar het account en naar de launcher (een keer voor het account en drie keer voor de starten)'
        Assert-True (-not $run.Text.Contains($testSecret) -and -not $run.ResultText.Contains($testSecret)) 'het wachtwoord staat in geen uitvoer en in geen bestand'
        Assert-True (Test-Path -LiteralPath (Join-Path $work 'pipeline-canary-policy.xml')) 'het beleid van de meting is naar een bestand geschreven om te hashen'
    }

    Invoke-ImageTest -Name 'Run-EnforcementCanary.ps1: zonder blokkade stopt de meting na 12 minuten (30 pogingen, een meting van het beleid per poging), blijft het resultaat onder de grens en wordt een groter resultaat afgekapt' -Action {
        $run = Invoke-Canary -Work $work
        $h = $run.Header
        Assert-True ($h.ok -and -not $h.enforced -and $h.stop -eq 'limit' -and $h.attempts -eq 30 -and $h.failed -eq 0 -and $h.first -eq 30 -and $h.last -eq 750 -and $h.blockedAt -eq -1 -and $h.blockedApply -eq -1 -and $h.minutes -eq 12 -and $h.cleanup -and -not $h.clipped) "nooit geblokkeerd: AppLocker handhaaft niet`n$($run.Last)"
        Assert-True ($run.Text.Contains('Kanarie: limit na 30 pogingen; AppLocker blokkeerde niet')) 'de zin boven de kopregel'
        Assert-Equal 30 @($run.ResultLines | Where-Object { $_ -like 'POGING *' }).Count 'dertig pogingen'
        Assert-Equal 31 @($run.ResultLines | Where-Object { $_ -like 'SAMPLE *' }).Count 'een meting van het beleid voor de eerste poging, bij elke volgende poging en na het einde'
        Assert-True ($h.length -lt 20000 -and $h.length -eq $run.ResultText.Length) "het resultaat blijft onder de grens ($($h.length) tekens)"
        $sleeps = @($run.Record.Sleeps)
        Assert-True ($sleeps.Count -eq 29 -and (($sleeps | Measure-Object -Sum).Sum -eq 720) -and $sleeps[28] -eq 20) 'de pauzes tellen op tot 12 minuten en de laatste is ingekort tot het einde van het venster'
        $oneMinute = Invoke-Canary -Work $work -Minutes 1
        Assert-True ($oneMinute.Header.minutes -eq 1 -and $oneMinute.Header.attempts -eq 4 -and $oneMinute.Header.first -eq 30 -and $oneMinute.Header.last -eq 90 -and -not $oneMinute.Header.enforced) 'het venster volgt de minuten uit het voorvoegsel van de pipeline'

        $big = Invoke-Canary -Work $work -Minutes 60
        Assert-True ($big.Header.ok -and $big.Header.clipped -and $big.Header.length -eq 20000 -and $big.ResultText.Length -eq 20000 -and $big.Header.sha256 -eq (Get-TextSha256 -Text $big.ResultText)) "een resultaat van meer dan 20000 tekens wordt afgekapt, met clipped true en de SHA-256 van wat er staat`n$($big.Last)"
        Assert-True ($h.seconds -eq 720 -and $oneMinute.Header.seconds -eq 60) 'de kopregel heeft seconds: het venster in seconden (minutes maal 60 zonder voorvoegsel voor seconden)'
    }

    Invoke-ImageTest -Name 'Run-EnforcementCanary.ps1: een venster in seconden met een eigen interval zonder uitloop (de korte kanaries van de herstelladder): 90 seconden is 7 pogingen van 15 seconden, een blokkade stopt de meting, en zonder voorvoegsel verandert er niets' -Action {
        $short = Invoke-Canary -Work $work -Seconds 90 -Interval 15 -Jitter 0
        $h = $short.Header
        Assert-True ($h.ok -and -not $h.enforced -and $h.stop -eq 'limit' -and $h.attempts -eq 7 -and $h.seconds -eq 90 -and $h.minutes -eq 12 -and $h.first -eq 30 -and $h.last -eq 120 -and $h.cleanup) "90 seconden met een poging elke 15 seconden`n$($short.Last)"
        Assert-Equal '15,15,15,15,15,15' ((@($short.Record.Sleeps) | ForEach-Object { [string] [int] $_ }) -join ',') 'de pauzes zijn 15 seconden, zonder spreiding'
        $blocked = Invoke-Canary -Work $work -Seconds 90 -Interval 15 -Jitter 0 -RecordInit @{ Launch = 'blocked'; BlockAt = 3 }
        Assert-True ($blocked.Header.enforced -and $blocked.Header.stop -eq 'blocked' -and $blocked.Header.attempts -eq 3 -and $blocked.Header.blockedAt -eq 60 -and $blocked.Header.seconds -eq 90) "een blokkade bij poging 3 na 60 seconden`n$($blocked.Last)"
        $odd = Invoke-Canary -Work $work -Seconds 100 -Interval 15 -Jitter 0
        Assert-True ($odd.Header.attempts -eq 8 -and (($odd.Record.Sleeps | Measure-Object -Sum).Sum -eq 100) -and $odd.Header.seconds -eq 100) 'de laatste pauze is ingekort tot het einde van het venster'
    }

    Invoke-ImageTest -Name 'Run-EnforcementCanary.ps1: het effectieve beleid wordt bij elke poging gehasht (gelijk zolang het gelijk blijft, een andere SHA-256 zodra het verandert) en een bron die faalt breekt de meting niet af' -Action {
        $shaA = Get-TextSha256 -Text $policyA
        $shaB = Get-TextSha256 -Text $policyB
        Assert-True ($shaA -ne $shaB) 'de twee beleidstekst zijn verschillend'
        $run = Invoke-Canary -Work $work -RecordInit @{ Launch = 'blocked'; BlockAt = 3; PolicyChangeAt = 2 }
        $samples = @($run.ResultLines | Where-Object { $_ -like 'SAMPLE *' })
        Assert-Equal 4 $samples.Count 'vier metingen: voor de eerste poging, bij poging 2 en 3 en na het einde'
        Assert-True ($samples[0].EndsWith("sha256=$shaA rules=2") -and $samples[1].EndsWith("sha256=$shaA rules=2") -and $samples[2].EndsWith("sha256=$shaB rules=3") -and $samples[3].EndsWith("sha256=$shaB rules=3")) "de SHA-256 en het aantal regels per meting`n$($samples -join "`n")"

        $broken = Invoke-Canary -Work $work -RecordInit @{ Launch = 'blocked'; BlockAt = 2; Failing = @('Policy', 'Static', 'AppId') }
        Assert-True ($broken.Header.ok -and $broken.Header.enforced -and $broken.Header.blockedAt -eq 55 -and $broken.Header.blockedApply -eq 515) 'zonder beleid, statisch oordeel en toestand van AppIDSvc blijft de meting geldig'
        Assert-True ($broken.ResultText.Contains('SAMPLE time=2026-12-25T02:00:30Z fout=AppLocker kapot') -and $broken.ResultText.Contains('INFO statisch oordeel van Test-AppLockerPolicy voor cmd.exe en de student: niet gelezen: Test-AppLockerPolicy kapot') -and $broken.ResultText.Contains('appidsvc=onbekend')) 'de reden staat in het resultaat'

        $unknown = Invoke-Canary -Work $work -RecordInit @{ Launch = 'blocked'; BlockAt = 2; Failing = @('BootTime', 'FirstBoot') }
        $h = $unknown.Header
        Assert-True ($h.ok -and $h.enforced -and $h.stop -eq 'blocked' -and $h.first -eq -1 -and $h.last -eq -1 -and $h.blockedAt -eq -1 -and $h.blockedApply -eq -1) "zonder opstarttijd en zonder first-boot.json zijn de seconden -1, de blokkade blijft een blokkade`n$($unknown.Last)"
        Assert-True ($unknown.ResultText.Contains('opstart=onbekend eerstestart=onbekend apply-profile=- (-)') -and $unknown.ResultText.Contains('opstart=-1 profiel=-1')) 'de regels INFO en POGING zeggen dat de tijd onbekend is'
    }

    Invoke-ImageTest -Name 'Run-EnforcementCanary.ps1: een start die mislukt met een andere fout dan 1260 is geen oordeel over AppLocker (drie achter elkaar stoppen de meting), de blokkade via de HRESULT, een start die een uitzondering geeft en een proces dat blijft draaien' -Action {
        $fails = Invoke-Canary -Work $work -RecordInit @{ Launch = 'fails' }
        $h = $fails.Header
        Assert-True ($h.ok -and -not $h.enforced -and $h.stop -eq 'fails' -and $h.attempts -eq 3 -and $h.failed -eq 3 -and $h.blockedAt -eq -1 -and $h.cleanup) "drie mislukte starten: geen oordeel`n$($fails.Last)"
        Assert-True ($fails.ResultText.Contains('uitkomst=mislukt fout=logon:1385 type=BATCH') -and $fails.ResultText.Contains('EINDE stop=fails pogingen=3 mislukt=3 opruimen=ok')) 'de fout van de aanmelding staat erbij'
        $throws = Invoke-Canary -Work $work -RecordInit @{ Launch = 'throws' }
        Assert-True ($throws.Header.stop -eq 'fails' -and $throws.ResultText.Contains('uitkomst=mislukt uitzondering=de launcher gooide')) 'een start die een uitzondering geeft telt als mislukt'
        $hr = Invoke-Canary -Work $work -RecordInit @{ Launch = 'blockedhr'; BlockAt = 2 }
        Assert-True ($hr.Header.enforced -and $hr.Header.stop -eq 'blocked' -and $hr.Header.attempts -eq 2 -and $hr.ResultText.Contains('uitkomst=geblokkeerd fout=create:5 type=INTERACTIVE')) 'de HRESULT 0x800704ec is ook een blokkade'
        $mixed = Invoke-Canary -Work $work -RecordInit @{ Launch = 'blocked'; BlockAt = 4; Failing = @() }
        Assert-True ($mixed.Header.attempts -eq 4 -and $mixed.Header.failed -eq 0) 'een blokkade bij poging 4'
        $running = Invoke-Canary -Work $work -RecordInit @{ Process = 'running' } -Minutes 1
        Assert-True ($running.Header.attempts -eq 3 -and $running.ResultText.Contains('afsluitcode=draait nog') -and @($running.Record.Stopped).Count -eq 3) 'een proces dat na 15 seconden nog draait, wordt gestopt en gemeld'
    }

    Invoke-ImageTest -Name 'Run-EnforcementCanary.ps1: een taalmodus die geen FullLanguage is, een launcher die ontbreekt, niet laadt of niet bruikbaar is en een account dat niet te maken is geven een reden en niets gemeten, zonder resultaatbestand' -Action {
        $cases = @(
            @{ Reason = 'language-mode'; Init = @{ Language = 'ConstrainedLanguage' }; Detail = 'ConstrainedLanguage'; Touched = $false }
            @{ Reason = 'module-missing'; Init = @{ ModuleExists = $false }; Detail = 'RiseLaunch.psm1 ontbreekt op de VM'; Touched = $false }
            @{ Reason = 'module-not-loaded'; Init = @{ Failing = @('LoadLauncher') }; Detail = 'Import-Module mislukte'; Touched = $false }
            @{ Reason = 'launcher-unavailable'; Init = @{ Launcher = 'unavailable' }; Detail = 'add-type csc faalde'; Touched = $false }
            @{ Reason = 'user-failed'; Init = @{ Failing = @('CreateUser') }; Detail = 'New-LocalUser mislukte'; Touched = $true }
        )
        foreach ($case in $cases) {
            $run = Invoke-Canary -Work $work -RecordInit $case.Init
            $h = $run.Header
            Assert-True ($null -ne $h -and -not $h.ok -and $h.action -eq 'canary' -and $h.reason -eq $case.Reason -and ([string] $h.detail).Contains($case.Detail)) "$($case.Reason): een reden en een uitleg`n$($run.Last)"
            Assert-True ($run.Text.StartsWith('De kanarie draaide niet: ' + $case.Reason + ': ')) "$($case.Reason): de zin boven de kopregel"
            Assert-True (@($run.Record.Launches).Count -eq 0 -and @($run.Record.Created).Count -eq 0 -and $null -eq $run.ResultText) "$($case.Reason): er is niets gestart, geen account gemaakt en geen resultaatbestand geschreven"
            if (-not $case.Touched) { Assert-True (@($run.Record.Calls | Where-Object { $_ -like 'StaleUsers' -or $_ -like 'CreateUser*' -or $_ -like 'RemoveUser*' }).Count -eq 0) "$($case.Reason): geen account aangeraakt" }
            if ($case.Reason -eq 'language-mode') { Assert-Equal 0 @($run.Record.Calls).Count 'language-mode: niets is aangeroepen, ook de launcher niet' }
        }
        $touched = Invoke-Canary -Work $work -RecordInit @{ Failing = @('CreateUser') }
        Assert-True (@($touched.Record.Removed).Count -eq 1 -and @($touched.Record.Removed)[0] -match '^risecan[0-9a-f]{6}$') 'een account dat niet te maken is, wordt toch opgeruimd (een halve aanmaak)'
        $noPassword = Invoke-Canary -Work $work -OwnPassword -Override @{ 'Password' = { throw 'geen generator' } }
        Assert-True ($noPassword.Header.reason -eq 'user-failed' -and ([string] $noPassword.Header.detail).Contains('het wachtwoord kon niet worden gemaakt: geen generator') -and @($noPassword.Record.Created).Count -eq 0) 'een wachtwoord dat niet te maken is'
    }

    Invoke-ImageTest -Name 'Run-EnforcementCanary.ps1: resten van een eerdere meting (accounts risecan en het resultaatbestand) worden eerst opgeruimd, en een opruiming die niet lukt staat in het resultaat' -Action {
        $resultFile = Join-Path $work 'pipeline-canary.txt'
        [IO.File]::WriteAllText($resultFile, 'oud resultaat', (New-Object System.Text.ASCIIEncoding))
        $stale = @(@{ Name = 'risecanaaaaaa'; Sid = 'S-1-5-21-111-222-333-1100' }, @{ Name = 'risecanbbbbbb'; Sid = 'S-1-5-21-111-222-333-1101' })
        $run = Invoke-Canary -Work $work -KeepFiles -RecordInit @{ Stale = $stale; Failing = @('CreateUser') }
        Assert-True ($null -eq $run.ResultText -and -not (Test-Path -LiteralPath $resultFile)) 'het resultaatbestand van een eerdere meting is weg'
        $calls = @($run.Record.Calls)
        $first = [array]::IndexOf($calls, 'RemoveUser risecanaaaaaa')
        $second = [array]::IndexOf($calls, 'RemoveUser risecanbbbbbb')
        $create = @($calls | Where-Object { $_ -like 'CreateUser *' })[0]
        Assert-True ($first -ge 0 -and $second -gt $first -and [array]::IndexOf($calls, $create) -gt $second) "de resten worden verwijderd voor het nieuwe account wordt gemaakt`n$($calls -join ' | ')"
        Assert-True (@($run.Record.ProfilesRemoved) -contains 'S-1-5-21-111-222-333-1100' -and @($run.Record.ProfilesRemoved) -contains 'S-1-5-21-111-222-333-1101') 'ook hun profielen'

        $stays = Invoke-Canary -Work $work -RecordInit @{ Launch = 'blocked'; BlockAt = 2; UserStays = $true; ProfileStays = $true; Failing = @('RemoveUser') }
        Assert-True ($stays.Header.ok -and $stays.Header.enforced -and -not $stays.Header.cleanup) 'de meting blijft geldig, de opruiming staat op false'
        Assert-True ($stays.ResultText.Contains('opruimen=het account is niet verwijderd: Remove-LocalUser mislukte; het account bestaat nog; het profiel bestaat nog')) "de opruiming die niet lukte, staat in de slotregel`n$($stays.ResultLines[-1])"
    }

    Invoke-ImageTest -Name 'Run-EnforcementCanary.ps1: het wachtwoord uit de eigen generator is sterk (24 tekens, vier soorten), per run anders, gaat naar het account en de launcher en staat nergens in de uitvoer of in een bestand' -Action {
        $first = Invoke-Canary -Work $work -OwnPassword -RecordInit @{ Launch = 'blocked'; BlockAt = 2 }
        $second = Invoke-Canary -Work $work -OwnPassword -RecordInit @{ Launch = 'blocked'; BlockAt = 2 }
        $pw = [string] @($first.Record.Passwords)[0]
        Assert-True ($pw.Length -eq 24 -and $pw -cmatch '[A-Z]' -and $pw -cmatch '[a-z]' -and $pw -match '[0-9]' -and $pw -match '[!#%+=?@_]') 'het wachtwoord is 24 tekens met hoofdletters, kleine letters, cijfers en tekens'
        Assert-True (@($first.Record.Passwords | Select-Object -Unique).Count -eq 1 -and @($first.Record.Passwords).Count -eq 3) 'hetzelfde wachtwoord voor het account en de starten'
        Assert-True ([string] @($second.Record.Passwords)[0] -ne $pw) 'per run een ander wachtwoord'
        Assert-True (-not $first.Text.Contains($pw) -and -not $first.ResultText.Contains($pw) -and -not (Get-Content -LiteralPath (Join-Path $work 'pipeline-canary-policy.xml') -Raw).Contains($pw)) 'het wachtwoord staat in geen uitvoer en in geen bestand'
    }

    Invoke-ImageTest -Name 'Run-EnforcementCanary.ps1: een resultaat dat niet te schrijven is en een controlesom die niet te berekenen is geven een reden (write-failed en hash-failed), nadat het account is opgeruimd' -Action {
        $blocker = Join-Path $work 'blocker.txt'
        [IO.File]::WriteAllText($blocker, 'geen map', (New-Object System.Text.ASCIIEncoding))
        $write = Invoke-Canary -Work $work -ResultFile (Join-Path $blocker 'sub\pipeline-canary.txt') -RecordInit @{ Launch = 'blocked'; BlockAt = 2 }
        Assert-True ($write.Header.reason -eq 'write-failed' -and -not $write.Header.ok) "write-failed`n$($write.Last)"
        Assert-Equal 1 @($write.Record.Removed).Count 'het account is opgeruimd voor het resultaat werd geschreven'
        $hash = Invoke-Canary -Work $work -RecordInit @{ Launch = 'blocked'; BlockAt = 2 } -Override @{ Hash = { '' } }
        Assert-True ($hash.Header.reason -eq 'hash-failed' -and $hash.ResultText.Contains('fout=de controlesom kon niet worden berekend')) "hash-failed`n$($hash.Last)"
    }
}
finally {
    Remove-TestWorkspace -Path $work
}

if ($null -ne $windowsPowerShell) {
    function Invoke-CanaryChild {
        param([string] $Folder, [bool] $Clm)
        $driver = @(
            '$ErrorActionPreference = ''Stop'''
            ('$RiseCanaryModule = ''' + (Join-Path $Folder 'bestaat-niet\RiseLaunch.psm1') + '''')
            ('$RiseCanaryResult = ''' + (Join-Path $Folder 'child-result.txt') + '''')
            ('$RiseCanaryPolicyFile = ''' + (Join-Path $Folder 'child-policy.xml') + '''')
            $(if ($Clm) { '$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''' } else { '' })
            ('& ''' + $canaryScript + '''')) -join "`n"
        $file = Join-Path $Folder ('driver-' + [int] $Clm + '.ps1')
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

    Invoke-ImageTest -Name 'Run-EnforcementCanary.ps1 met de echte standaardbronnen (alleen de voorwaarden): onder Constrained Language Mode meldt het script language-mode zonder iets te laden of te maken, en in FullLanguage zonder launcher module-missing' -Action {
        $folder = New-TestWorkspace
        try {
            $clm = Invoke-CanaryChild -Folder $folder -Clm $true
            Assert-Equal 0 $clm.ExitCode "het kindproces slaagt in Constrained Language Mode ($($clm.Stderr) $($clm.Stdout))"
            Assert-True ($clm.Stdout -match '(?m)^De kanarie draaide niet: language-mode: ' -and $clm.Stdout -match '(?m)^RISE-CANARY \{"ok":false,"action":"canary","reason":"language-mode","detail":"de sessie draait in ConstrainedLanguage') "language-mode in Constrained Language Mode`n$($clm.Stdout)"
            Assert-True ($clm.Stdout -notmatch 'Cannot invoke method|supported only on core types|not allowed in this language mode|Cannot convert') 'geen blokkade van Constrained Language Mode in de uitvoer'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $folder 'child-result.txt')) -and -not (Test-Path -LiteralPath (Join-Path $folder 'child-policy.xml'))) 'er is niets geschreven'
            $full = Invoke-CanaryChild -Folder $folder -Clm $false
            Assert-Equal 0 $full.ExitCode "het kindproces slaagt in FullLanguage ($($full.Stderr) $($full.Stdout))"
            Assert-True ($full.Stdout -match '(?m)^RISE-CANARY \{"ok":false,"action":"canary","reason":"(module-missing|language-mode)"') "zonder launcher geen meting (module-missing, of language-mode als deze machine FullLanguage niet geeft)`n$($full.Stdout)"
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $folder 'child-result.txt'))) 'er is niets geschreven'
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
