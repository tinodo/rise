Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')

# De toets van de hulp-exe van de launcher (RiseLaunchHelper.exe), in Windows PowerShell 5.1: de bron (image/payload/src/RiseLaunchHelper.cs), de route in RiseLaunch.psm1 (Test-RiseLauncherAvailable
# kiest Add-Type of de exe; de bestanden request.txt, status.txt, stop.flag en close.flag) en de bouwscripts (Build-LaunchHelper.ps1 en de stap Build-LaunchHelperStep.ps1).
# De route draait met een nep van de exe: de haken van de module (Set-RiseLaunchHelperHook) vervangen alles wat iets met de machine doet, en de nep schrijft status.txt in de stappen van de
# echte exe en reageert op de vlaggen telkens als de module wacht. De echte exe wordt gebouwd met de csc.exe van .NET Framework 4 en draait tegen een gebruiker die niet bestaat (LogonUser geeft
# dan fout 1326, zonder gevolgen) en tegen foute aanroepen. Een echt proces als een echte gebruiker starten kan alleen vanuit SYSTEM: dat doet live\Live-StudentLauncher.vm.ps1 op de wegwerp-runner.
Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RiseLaunch.psm1')

$secret = 'Zq7!kP2#mW9@xR4_'
$script:BuilderScript = Join-Path $script:RuntimePayload 'scripts\Build-LaunchHelper.ps1'
$script:StepScript = Join-Path $script:RuntimeRepositoryRoot 'image\build\vm\Build-LaunchHelperStep.ps1'
$script:HelperSource = Join-Path $script:RuntimePayload 'src\RiseLaunchHelper.cs'

# Een nep van de exe en de machine. Scenario: ok (start en blijft draaien), fast-exit (het proces is al klaar voor de eerste lezing: status.txt heeft phase=started en direct daarna phase=exited), logon-failed (de aanmelding mislukt met 1326), died (de exe verdwijnt zonder iets te melden), silent (de exe leeft en meldt niets),
# hang-on-close (de exe sluit niet na close.flag) en unload-failed (het profiel is niet te ontladen). Step is de toestandsmachine van de exe; ze loopt bij elke wachttijd van de module.
function New-HelperWorld {
    param([string] $Scenario = 'ok', [Parameter(Mandatory)][string] $Root)
    $world = [pscustomobject]@{
        Scenario = $Scenario; Root = $Root; RunRoot = (Join-Path $Root 'run\launch'); Clock = [datetime]::SpecifyKind([datetime] '2026-12-25T10:00:00', [DateTimeKind]::Utc)
        Starts = (New-Object System.Collections.Generic.List[object]); Protected = (New-Object System.Collections.Generic.List[string]); Killed = (New-Object System.Collections.Generic.List[string])
        StopHelpers = 0; Sleeps = 0; Alive = $false; ExitCode = $null; Directory = ''; Phase = ''; RequestText = ''; ThrowOnStart = ''; StopSeen = $false; SelfTest = 'ok'; Step = $null
    }
    $world.Step = {
        param($w)
        if ([string]::IsNullOrEmpty($w.Directory) -or -not (Test-Path -LiteralPath $w.Directory)) { return }
        $status = Join-Path $w.Directory 'status.txt'
        if ($w.Alive -and $w.Phase -eq 'started' -and (Test-Path -LiteralPath (Join-Path $w.Directory 'stop.flag'))) {
            $w.StopSeen = $true
            Add-Content -LiteralPath $status -Value "terminated=1`nexitknown=1`nexitcode=1`nphase=exited" -Encoding ASCII
            $w.Phase = 'exited'
        }
        if ($w.Alive -and $w.Scenario -ne 'hang-on-close' -and (Test-Path -LiteralPath (Join-Path $w.Directory 'close.flag'))) {
            if ($w.Phase -eq 'started') { Add-Content -LiteralPath $status -Value "terminated=1`nexitknown=1`nexitcode=1`nphase=exited" -Encoding ASCII }
            $unload = 'ok'
            if ($w.Scenario -eq 'unload-failed') { $unload = 'unload-failed:5' }
            Add-Content -LiteralPath $status -Value ("unload=" + $unload + "`nphase=done") -Encoding ASCII
            $w.Alive = $false
            $w.ExitCode = 0
            $w.Phase = 'done'
        }
    }
    return $world
}

function Install-HelperWorld {
    param([Parameter(Mandatory)] $World, [switch] $RealClock)
    $w = $World
    Set-RiseLaunchHelperLocation -HelperPath (Join-Path $w.Root 'bin\RiseLaunchHelper.exe') -RunRoot $w.RunRoot
    Set-RiseLaunchHelperHook -Name Sleep -Script { param($Milliseconds) $w.Clock = $w.Clock.AddMilliseconds([double] $Milliseconds); $w.Sleeps++; & $w.Step $w }.GetNewClosure()
    if (-not $RealClock) { Set-RiseLaunchHelperHook -Name UtcNow -Script { $w.Clock }.GetNewClosure() }
    Set-RiseLaunchHelperHook -Name ParentInfo -Script { [pscustomobject]@{ Id = 1234; Start = [int64] 132000000000000000 } }.GetNewClosure()
    Set-RiseLaunchHelperHook -Name ProtectDirectory -Script { param($Path) [void] $w.Protected.Add([string] $Path) }.GetNewClosure()
    Set-RiseLaunchHelperHook -Name SelfTest -Script { param($Path) $w.SelfTest }.GetNewClosure()
    Set-RiseLaunchHelperHook -Name HelperExited -Script { param($Handle) -not $w.Alive }.GetNewClosure()
    Set-RiseLaunchHelperHook -Name HelperExitCode -Script { param($Handle) $w.ExitCode }.GetNewClosure()
    Set-RiseLaunchHelperHook -Name StopHelper -Script { param($Handle) $w.StopHelpers++; $w.Alive = $false; $w.ExitCode = -1 }.GetNewClosure()
    Set-RiseLaunchHelperHook -Name KillProcess -Script { param($ProcessId, $Name) [void] $w.Killed.Add(([string] $ProcessId) + '|' + $Name) }.GetNewClosure()
    Set-RiseLaunchHelperHook -Name WaitHelper -Script {
        param($Handle, $Milliseconds)
        $spent = 0
        while ($w.Alive -and $spent -lt [int] $Milliseconds) {
            & $w.Step $w
            if (-not $w.Alive) { break }
            $w.Clock = $w.Clock.AddMilliseconds(100)
            $spent += 100
        }
        return (-not $w.Alive)
    }.GetNewClosure()
    Set-RiseLaunchHelperHook -Name StartHelper -Script {
        param($Path, $Arguments, $Secret)
        [void] $w.Starts.Add([pscustomobject]@{ Path = $Path; Arguments = $Arguments; Secret = $Secret })
        if ($w.ThrowOnStart) { throw $w.ThrowOnStart.Replace('@@SECRET@@', $Secret) }
        $directory = ([regex]::Match([string] $Arguments, '^run "(.+)"$')).Groups[1].Value
        $w.Directory = $directory
        $w.RequestText = [IO.File]::ReadAllText((Join-Path $directory 'request.txt'))
        $status = Join-Path $directory 'status.txt'
        switch ($w.Scenario) {
            'logon-failed' {
                Set-Content -LiteralPath $status -Value "started=0`nstage=logon`nerror=1326`nlogontype=`nlogon=BATCH:1326`nprofile=`nenv=`npid=0`ntokeninfo=`nnotes=`nphase=failed`nunload=`nphase=done" -Encoding ASCII
                $w.Alive = $false; $w.ExitCode = 0; $w.Phase = 'done'
            }
            'died' { $w.Alive = $false; $w.ExitCode = 3 }
            'silent' { $w.Alive = $true }
            'fast-exit' {
                Set-Content -LiteralPath $status -Value "started=1`nstage=`nerror=0`nlogontype=INTERACTIVE`nlogon=BATCH:1385 INTERACTIVE:ok`nprofile=loaded`nenv=ok`npid=4242`ntokeninfo=sess=0 il=medium elev=no grp=INTERACTIVE psess=0`nnotes=`nphase=started`nexitknown=1`nexitcode=0`nphase=exited" -Encoding ASCII
                $w.Alive = $true; $w.Phase = 'exited'
            }
            default {
                Set-Content -LiteralPath $status -Value "started=1`nstage=`nerror=0`nlogontype=BATCH`nlogon=BATCH:ok`nprofile=loaded`nenv=ok`npid=4242`ntokeninfo=sess=0 il=medium elev=no grp=BATCH+LOCAL psess=0`nnotes=`nphase=started" -Encoding ASCII
                $w.Alive = $true; $w.Phase = 'started'
            }
        }
        return [pscustomobject]@{ Id = 7777 }
    }.GetNewClosure()
}

# Een testmap met de nep-exe op de plek die Get-RiseLaunchHelperPath in de proef gebruikt.
function New-HelperRoot {
    $root = New-RuntimeWorkspace
    New-Item -ItemType Directory -Path (Join-Path $root 'bin') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $root 'bin\RiseLaunchHelper.exe'), 'nep-exe', [Text.Encoding]::ASCII)
    return $root
}

function Start-HelperProcess {
    param([string] $Name, [string] $Arguments = '/x', [string] $User = 'rise-acc-1a2b3c4d')
    return (Start-RiseStudentProcess -Name $Name -Program 'C:\Windows\System32\hostname.exe' -Arguments $Arguments -User $User -Password $secret)
}

# Alle tekst van alle bestanden in een map, om te zien dat het wachtwoord er nergens in staat.
function Read-AllFileText {
    param([string] $Directory)
    $text = ''
    foreach ($file in @(Get-ChildItem -LiteralPath $Directory -Recurse -File -ErrorAction SilentlyContinue)) { $text += [IO.File]::ReadAllText($file.FullName) }
    return $text
}

Invoke-ImageTest -Name 'hulp-exe: het request en de status zijn kleine tekstformaten: geen wachtwoord, geen stuurtekens, de laatste waarde telt en een halve regel niet' -Action {
    $request = ConvertTo-RiseLaunchHelperRequest -User 'rise-acc-1' -Domain '.' -Program 'C:\Windows\System32\cmd.exe' -Arguments '/c exit 42' -Directory 'C:\Windows\System32' -LogonTypes @(4, 2) -LogonSeconds 15 -MaxSeconds 600 -ParentId 1234 -ParentStart 132000000000000000
    Assert-Equal "user=rise-acc-1`ndomain=.`nfile=C:\Windows\System32\cmd.exe`narguments=/c exit 42`ndirectory=C:\Windows\System32`ntypes=4,2`nlogonMs=15000`nmaxSeconds=600`nparent=1234`nparentStart=132000000000000000`n" $request 'het request: een regel per veld, LF'
    $plain = ConvertTo-RiseLaunchHelperRequest -User 'u' -Domain 'D' -Program 'p.exe' -Arguments '/a=b' -LogonTypes @(2)
    Assert-True ($plain.Contains("arguments=/a=b`n") -and $plain.Contains("types=2`n") -and -not $plain.Contains('parent=')) 'een = in de argumenten blijft; zonder ouder geen regel parent'
    foreach ($bad in @(@{ User = "u`nx"; Arguments = '' }, @{ User = 'u'; Arguments = "a`r`nuser=ander" }, @{ User = 'u'; Arguments = "a`0b" })) {
        Assert-Throws { ConvertTo-RiseLaunchHelperRequest -User $bad.User -Domain '.' -Program 'p.exe' -Arguments $bad.Arguments } 'launch-request-invalid' 'een stuurteken (ook een regeleinde) is een ongeldig request'
    }

    $text = "started=1`nstage=`nerror=0`nlogontype=BATCH`nlogon=BATCH:ok`nprofile=loaded`nenv=ok`npid=4242`ntokeninfo=sess=0 il=medium`nnotes=`nphase=started`nphase=exited`nexitknown=1`nexitcode=3221225794`nphase=do"
    $status = ConvertFrom-RiseLaunchHelperStatus -Text $text
    Assert-Equal 'exited' $status.Phase 'de laatste complete phase telt; de halve regel phase=do niet'
    Assert-True ($status.Started -and $status.ProcessId -eq 4242 -and $status.LogonType -eq 'BATCH' -and $status.Logon -eq 'BATCH:ok' -and $status.TokenInfo -eq 'sess=0 il=medium') 'de velden van de start (ook een waarde met =)'
    Assert-True ($status.ExitReported -and $status.ExitCodeKnown -and $status.ExitCode -is [int64] -and $status.ExitCode -eq 3221225794L -and -not $status.Done) 'de afsluitcode is een UInt32 als getal en de exe is nog niet klaar'
    $done = ConvertFrom-RiseLaunchHelperStatus -Text "started=0`r`nstage=logon`r`nerror=1326`r`nphase=failed`r`nunload=`r`nphase=done`r`n"
    Assert-True ($done.Done -and $done.Phase -eq 'done' -and $done.Stage -eq 'logon' -and $done.Error -eq 1326 -and -not $done.Started -and -not $done.ExitReported) 'CRLF-regels en phase=done'
    Assert-Equal '' (ConvertFrom-RiseLaunchHelperStatus -Text "phase=bogus`n").Phase 'een onbekende phase is geen phase'
    $empty = ConvertFrom-RiseLaunchHelperStatus -Text $null
    Assert-True ($empty.Phase -eq '' -and -not $empty.Started -and $empty.Error -eq 0 -and $empty.ProcessId -eq 0) 'geen tekst: niets gemeld'
    Assert-Equal 'x' (ConvertFrom-RiseLaunchHelperStatus -Text "notes=a`nnotes=x`n").Notes 'per sleutel telt de laatste'
}

Invoke-ImageTest -Name 'hulp-exe: een status die in twee stukken wordt gelezen (een bestand dat tijdens het lezen groeit) is een status' -Action {
    $root = New-RuntimeWorkspace
    $module = Get-Module -Name RiseLaunch
    try {
        [IO.File]::WriteAllText((Join-Path $root 'status.txt'), "started=1`nphase=started`n")
        & $module { function script:Get-Content { "started=1`nphase=sta"; "rted`n" } }
        $status = & $module { param($Directory) Read-LaunchHelperStatus -Directory $Directory } $root
        Assert-True ($status.Started -and $status.Phase -eq 'started') 'de stukken sluiten zonder scheidingsteken op elkaar aan'
    }
    finally {
        & $module { Remove-Item -LiteralPath 'Function:\Get-Content' -ErrorAction SilentlyContinue }
        Remove-RuntimeWorkspace -Path $root
    }
}

Invoke-ImageTest -Name 'hulp-exe: Test-RiseLauncherAvailable kiest Add-Type en anders de exe; de exe moet bestaan en zijn zelftest moet slagen; Mode dwingt een route af' -Action {
    $root = New-HelperRoot
    try {
        Reset-RiseLaunchState
        $world = New-HelperWorld -Root $root
        Install-HelperWorld -World $world
        $exe = Join-Path $root 'bin\RiseLaunchHelper.exe'
        $sha12 = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash.ToLowerInvariant().Substring(0, 12)
        $blocked = { throw 'Cannot add type. Definition of new types is not supported in this language mode.' }

        $native = Test-RiseLauncherAvailable -Compiler { } -LanguageMode 'FullLanguage'
        Assert-True ($native.Available -and $native.Code -eq 'ok') 'Add-Type werkt'
        Assert-Equal 'language-mode=FullLanguage' $native.Detail 'de uitkomst van Add-Type is zoals vroeger'
        Assert-Equal 'native' (Get-RiseLauncherMode) 'de route is Add-Type'

        $helper = Test-RiseLauncherAvailable -Compiler $blocked -LanguageMode 'ConstrainedLanguage'
        Assert-True ($helper.Available -and $helper.Code -eq 'ok') 'Add-Type mislukt, de exe is er: bruikbaar'
        Assert-True ($helper.Detail -cmatch ('\Alanguage-mode=ConstrainedLanguage; launcher=helper; helper=' + $sha12 + '; add-type-failed: Cannot add type')) ('de route en de hash staan in Detail: ' + $helper.Detail)
        Assert-True ($helper.Detail.Length -le 200 -and $helper.Detail -cmatch '\A[\x20-\x7e]+\z') 'korte ASCII'
        Assert-Equal 'helper' (Get-RiseLauncherMode) 'de route is de exe'

        $forced = Test-RiseLauncherAvailable -Mode helper -Compiler { throw 'Add-Type hoort niet te worden geprobeerd' } -LanguageMode 'FullLanguage'
        Assert-True $forced.Available 'Mode helper: de exe, ook als Add-Type werkt'
        Assert-Equal ('language-mode=FullLanguage; launcher=helper; helper=' + $sha12 + '; forced') $forced.Detail 'Detail noemt dat de route is afgedwongen'
        Assert-Equal 'helper' (Get-RiseLauncherMode) 'de route is de exe'

        $only = Test-RiseLauncherAvailable -Mode native -Compiler $blocked -LanguageMode 'ConstrainedLanguage'
        Assert-True (-not $only.Available -and $only.Code -eq 'launcher-unavailable') 'Mode native valt niet terug op de exe'
        Assert-True (-not $only.Detail.Contains('launcher=helper') -and $only.Detail.Contains('add-type-failed: Cannot add type')) 'en Detail is zoals vroeger'
        Assert-Equal '' (Get-RiseLauncherMode) 'geen route gekozen'

        $world.SelfTest = 'exit-5'
        $bad = Test-RiseLauncherAvailable -Compiler $blocked -LanguageMode 'ConstrainedLanguage'
        Assert-True (-not $bad.Available -and $bad.Code -eq 'launcher-unavailable') 'een exe waarvan de zelftest mislukt is niet bruikbaar'
        Assert-True ($bad.Detail.Contains('helper=' + $sha12) -and $bad.Detail.Contains('selftest-failed: exit-5') -and $bad.Detail.Length -le 200) ('de reden staat in Detail: ' + $bad.Detail)
        Assert-Equal '' (Get-RiseLauncherMode) 'geen route gekozen'
        Set-RiseLaunchHelperHook -Name SelfTest -Script { throw 'Program RiseLaunchHelper.exe failed to run: An Application Control policy has blocked this file' }
        $blockedExe = Test-RiseLauncherAvailable -Mode helper -LanguageMode 'FullLanguage'
        Assert-True (-not $blockedExe.Available -and $blockedExe.Detail.Contains('selftest-failed: start-failed: Program RiseLaunchHelper.exe failed to run')) ('een exe die het beleid weigert: ' + $blockedExe.Detail)

        Remove-Item -LiteralPath $exe
        $missing = Test-RiseLauncherAvailable -Compiler $blocked -LanguageMode 'ConstrainedLanguage'
        Assert-True (-not $missing.Available -and $missing.Detail.EndsWith('; helper=missing') -and $missing.Detail.Length -le 200) ('zonder exe: ' + $missing.Detail)
        $forcedMissing = Test-RiseLauncherAvailable -Mode helper -LanguageMode 'FullLanguage'
        Assert-True (-not $forcedMissing.Available -and $forcedMissing.Detail -eq 'language-mode=FullLanguage; launcher=helper; helper=missing') ('Mode helper zonder exe: ' + $forcedMissing.Detail)

        Reset-RiseLaunchState
        Assert-Equal '' (Get-RiseLauncherMode) 'Reset-RiseLaunchState wist de route'
        Assert-True ((Get-RiseLaunchHelperPath).EndsWith('\scripts\RiseLaunchHelper.exe')) ('zonder vervanging ligt de exe naast de map lib van de module (C:\RISE\bin): ' + (Get-RiseLaunchHelperPath))
        Assert-True ((Get-RiseLaunchRunRoot).EndsWith('\payload\run\launch')) ('en de uitwisselmappen onder run\launch van de RISE-map: ' + (Get-RiseLaunchRunRoot))
    }
    finally { Reset-RiseLaunchState; Remove-RuntimeWorkspace -Path $root }
}

Invoke-ImageTest -Name 'hulp-exe: een start via de exe geeft dezelfde uitkomsten als de C#; het wachtwoord staat in geen bestand; Stop en Close lopen via vlaggen; de map verdwijnt' -Action {
    $root = New-HelperRoot
    try {
        Reset-RiseLaunchState
        $world = New-HelperWorld -Root $root
        Install-HelperWorld -World $world
        $check = Test-RiseLauncherAvailable -Mode helper -LanguageMode 'FullLanguage'
        Assert-True $check.Available ('de nep-exe is bruikbaar: ' + $check.Detail)

        $summary = Start-HelperProcess -Name 'a'
        Assert-True $summary.Started 'gestart'
        Assert-Equal '' $summary.Stage 'geen mislukte stap'
        Assert-Equal 'BATCH' $summary.LogonType 'het aanmeldtype dat werkte'
        Assert-True ($null -eq $summary.Code) 'geen foutcode'
        Assert-True ($summary.Note -cmatch '\Alogon=BATCH:ok profile=loaded env=ok pid=4242\z') ('dezelfde aantekening als de C#: ' + $summary.Note)
        Assert-Equal 'sess=0 il=medium elev=no grp=BATCH+LOCAL psess=0' $summary.TokenInfo 'het token van de student'
        Assert-Equal 1 $world.Starts.Count 'een exe gestart'
        Assert-Equal (Join-Path $root 'bin\RiseLaunchHelper.exe') $world.Starts[0].Path 'het pad van de exe'
        Assert-True ($world.Starts[0].Arguments -cmatch ('\Arun "' + [regex]::Escape($world.RunRoot) + '\\[0-9a-f]{32}"\z')) ('de opdrachtregel is run en de map, zonder wachtwoord: ' + $world.Starts[0].Arguments)
        Assert-Equal $secret $world.Starts[0].Secret 'het wachtwoord gaat alleen naar de haak die de exe start (de omgeving van de exe)'
        Assert-Equal 1 $world.Protected.Count 'de map voor de uitwisselmappen is een keer beschermd'
        Assert-Equal $world.RunRoot $world.Protected[0] 'en dat is de map boven de uitwisselmappen'
        $request = [string] $world.RequestText
        Assert-Equal ("user=rise-acc-1a2b3c4d`ndomain=.`nfile=C:\Windows\System32\hostname.exe`narguments=/x`ndirectory=" + (Join-Path $env:SystemRoot 'System32') + "`ntypes=4,2`nlogonMs=15000`nmaxSeconds=600`nparent=1234`nparentStart=132000000000000000`n") $request 'het request'
        Assert-True (-not (Read-AllFileText -Directory $world.RunRoot).Contains($secret)) 'het wachtwoord staat in geen enkel bestand van de uitwisselmap'
        Assert-True (-not (($summary | ConvertTo-Json -Depth 4 -Compress)).Contains($secret)) 'en niet in de samenvatting'

        $info = Get-RiseStudentProcessInfo -Name 'a'
        Assert-Equal 'Running' $info.State 'het proces draait'
        Assert-Equal 267009L $info.LastResult 'zoals een taak die loopt'
        Add-Content -LiteralPath (Join-Path $world.Directory 'status.txt') -Value "exitknown=1`nexitcode=3221225794`nphase=exited" -Encoding ASCII
        $info = Get-RiseStudentProcessInfo -Name 'a'
        Assert-Equal 'Ready' $info.State 'het proces is klaar'
        Assert-True ($info.LastResult -is [int64] -and $info.LastResult -eq 3221225794L) 'de afsluitcode is een positief getal (UInt32 als getal)'

        Assert-Equal '' (Close-RiseStudentProcess -Name 'a') 'sluiten geeft niets terug als het ontladen slaagde'
        Assert-True (-not (Test-Path -LiteralPath $world.Directory)) 'de map van de start is weg'
        Assert-Throws { Get-RiseStudentProcessInfo -Name 'a' } 'launch-unknown' 'na sluiten is het proces onbekend'
        Assert-Equal '' (Close-RiseStudentProcess -Name 'a') 'nog een keer sluiten is niets doen'

        # De tweede start onthoudt het aanmeldtype dat werkte (alleen BATCH), zoals de C#-route.
        $world.Phase = ''
        $second = Start-HelperProcess -Name 'b'
        Assert-True $second.Started 'de tweede start'
        Assert-True ($world.RequestText.Contains("`ntypes=4`n")) 'na een geslaagde aanmelding blijft alleen dat type over'

        # Stop: stop.flag, de exe meldt het einde, 267014 zoals een gestopte taak.
        Stop-RiseStudentProcess -Name 'b'
        Assert-True $world.StopSeen 'de exe zag stop.flag'
        $info = Get-RiseStudentProcessInfo -Name 'b'
        Assert-True ($info.State -eq 'Ready' -and $info.LastResult -eq 267014L) 'een gestopt proces is 267014'
        Assert-Equal '' (Close-RiseStudentProcess -Name 'b') 'sluiten na stoppen'
        Assert-True (-not (Test-Path -LiteralPath $world.Directory)) 'de map is weg'
        Assert-Equal 0 @(Get-ChildItem -LiteralPath $world.RunRoot -Directory).Count 'er blijft niets over in de uitwisselmap'
        Assert-Equal 0 $world.StopHelpers 'er is geen exe gestopt: ze sloten zelf'
        Assert-Equal 0 $world.Killed.Count 'en geen proces'

        # Een proces dat nog draait bij Close: de exe stopt het zelf en meldt het einde.
        $third = Start-HelperProcess -Name 'c'
        Assert-True $third.Started 'de derde start'
        Assert-Equal '' (Close-RiseStudentProcess -Name 'c') 'sluiten van een lopend proces'
        Assert-True (-not (Test-Path -LiteralPath $world.Directory)) 'de map is weg'
        Assert-True (-not (Test-Path 'Env:\RISE_LAUNCH_SECRET')) 'het wachtwoord staat niet in de omgeving van deze sessie'
    }
    finally { Reset-RiseLaunchState; Remove-RuntimeWorkspace -Path $root }
}

Invoke-ImageTest -Name 'hulp-exe: een mislukte aanmelding geeft Stage logon, Error en het HRESULT; een mislukt ontladen komt terug als aantekening' -Action {
    $root = New-HelperRoot
    try {
        Reset-RiseLaunchState
        $world = New-HelperWorld -Scenario 'logon-failed' -Root $root
        Install-HelperWorld -World $world
        [void] (Test-RiseLauncherAvailable -Mode helper -LanguageMode 'FullLanguage')
        $summary = Start-HelperProcess -Name 'x'
        Assert-True (-not $summary.Started) 'niet gestart'
        Assert-Equal 'logon' $summary.Stage 'de stap die mislukte'
        Assert-Equal 1326 $summary.Error 'de Win32-foutcode'
        Assert-Equal 2147943726L $summary.Code 'het HRESULT 0x8007052E zoals de Taakplanner het gaf'
        Assert-True ($summary.Note.Contains('logon=BATCH:1326') -and $summary.Note.Contains('fail=logon:1326(0x52e)')) ('de aantekening: ' + $summary.Note)
        $info = Get-RiseStudentProcessInfo -Name 'x'
        Assert-True ($info.State -eq 'Ready' -and $info.LastResult -eq 2147943726L) 'het resultaat van een mislukte start is het HRESULT'
        Assert-Equal '' (Close-RiseStudentProcess -Name 'x') 'er was geen profiel om te ontladen'
        Assert-True (-not (Test-Path -LiteralPath $world.Directory)) 'de map is weg'

        Reset-RiseLaunchState
        $world = New-HelperWorld -Scenario 'unload-failed' -Root $root
        Install-HelperWorld -World $world
        [void] (Test-RiseLauncherAvailable -Mode helper -LanguageMode 'FullLanguage')
        [void] (Start-HelperProcess -Name 'u')
        Assert-Equal 'unload=unload-failed:5' (Close-RiseStudentProcess -Name 'u') 'een mislukt ontladen van het profiel komt terug zoals bij de C#'
    }
    finally { Reset-RiseLaunchState; Remove-RuntimeWorkspace -Path $root }
}

Invoke-ImageTest -Name 'hulp-exe: een proces dat al klaar is voor de eerste lezing (phase=started en direct phase=exited) is een geslaagde start en geen time-out van 315 seconden' -Action {
    $root = New-HelperRoot
    try {
        Reset-RiseLaunchState
        $world = New-HelperWorld -Scenario 'fast-exit' -Root $root
        Install-HelperWorld -World $world
        [void] (Test-RiseLauncherAvailable -Mode helper -LanguageMode 'FullLanguage')
        $clock = $world.Clock
        $summary = Start-HelperProcess -Name 'fast'
        Assert-True $summary.Started ('de start is gelukt, ook als de eerste lezing al phase=exited ziet: ' + $summary.Note)
        Assert-Equal '' $summary.Stage 'geen mislukte stap'
        Assert-True ($summary.Note -cmatch '\Alogon=BATCH:1385 INTERACTIVE:ok profile=loaded env=ok pid=4242\z') ('de velden van de start staan in de samenvatting: ' + $summary.Note)
        Assert-True (($world.Clock - $clock).TotalSeconds -lt 1) ('de aanroeper wacht niet: ' + ($world.Clock - $clock).TotalSeconds + ' seconden')
        Assert-Equal 0 $world.StopHelpers 'de exe wordt niet gestopt'
        $info = Get-RiseStudentProcessInfo -Name 'fast'
        Assert-True ($info.State -eq 'Ready' -and $info.LastResult -eq 0) 'het einde van het proces is al bekend: klaar met afsluitcode 0'
        Assert-Equal '' (Close-RiseStudentProcess -Name 'fast') 'sluiten: het profiel is ontladen'
        Assert-Equal 0 $world.StopHelpers 'ook bij het sluiten is er geen exe gestopt'
        Assert-Equal 0 @(Get-ChildItem -LiteralPath $world.RunRoot -Directory).Count 'de map is weg'
    }
    finally { Reset-RiseLaunchState; Remove-RuntimeWorkspace -Path $root }
}

Invoke-ImageTest -Name 'hulp-exe: een exe die niet start, verdwijnt of niet antwoordt is een mislukte start met een reden, zonder het wachtwoord, en geen uitzondering' -Action {
    $root = New-HelperRoot
    try {
        Reset-RiseLaunchState
        $world = New-HelperWorld -Root $root
        Install-HelperWorld -World $world
        [void] (Test-RiseLauncherAvailable -Mode helper -LanguageMode 'FullLanguage')

        $world.ThrowOnStart = "Program 'RiseLaunchHelper.exe' failed to run: An Application Control policy has blocked this file (wachtwoord @@SECRET@@)"
        $blocked = Start-HelperProcess -Name 'blocked'
        Assert-True (-not $blocked.Started -and $blocked.Stage -eq 'native' -and $null -eq $blocked.Code) 'niet gestart, stap native, geen code'
        Assert-True ($blocked.Note.Contains('helper-start-failed: Program') -and -not $blocked.Note.Contains($secret)) ('de reden zonder wachtwoord: ' + $blocked.Note)
        Assert-Equal '' (Close-RiseStudentProcess -Name 'blocked') 'sluiten geeft geen aantekening over het profiel'
        Assert-Equal 0 @(Get-ChildItem -LiteralPath $world.RunRoot -Directory).Count 'de map is weg'
        $world.ThrowOnStart = ''

        $before = $world.Starts.Count
        $invalid = Start-HelperProcess -Name 'invalid' -Arguments "a`r`nuser=ander"
        Assert-True (-not $invalid.Started -and $invalid.Note.Contains('launch-request-invalid')) 'een stuurteken in de argumenten: een ongeldig request'
        Assert-Equal $before $world.Starts.Count 'en de exe is niet gestart'
        [void] (Close-RiseStudentProcess -Name 'invalid')

        $world.Scenario = 'died'
        $died = Start-HelperProcess -Name 'died'
        Assert-True (-not $died.Started -and $died.Note.Contains('helper-died:3')) ('een exe die verdwijnt zonder te melden: ' + $died.Note)
        Assert-Equal '' (Close-RiseStudentProcess -Name 'died') 'sluiten'

        $world.Scenario = 'silent'
        $clock = $world.Clock
        $stops = $world.StopHelpers
        $silent = Start-HelperProcess -Name 'silent'
        Assert-True (-not $silent.Started -and $silent.Note.Contains('helper-timeout:phase=none')) ('een exe die niet antwoordt (en nog geen phase meldde): ' + $silent.Note)
        Assert-True (($world.Clock - $clock).TotalSeconds -ge 315 -and ($world.Clock - $clock).TotalSeconds -lt 320) 'na twee aanmeldtijden plus 45 seconden plus 240 seconden voor het profiel'
        Assert-Equal ($stops + 1) $world.StopHelpers 'de exe die niet antwoordt wordt gestopt'
        Assert-Equal '' (Close-RiseStudentProcess -Name 'silent') 'sluiten'
        Assert-Equal 0 @(Get-ChildItem -LiteralPath $world.RunRoot -Directory).Count 'alle mappen zijn weg'

        # Een exe die niet sluit na close.flag: de exe en het proces worden gestopt (het proces alleen op nummer en naam).
        Reset-RiseLaunchState
        $world = New-HelperWorld -Scenario 'hang-on-close' -Root $root
        Install-HelperWorld -World $world
        [void] (Test-RiseLauncherAvailable -Mode helper -LanguageMode 'FullLanguage')
        $hung = Start-HelperProcess -Name 'hung'
        Assert-True $hung.Started 'gestart'
        Assert-Equal 'unload=helper-killed' (Close-RiseStudentProcess -Name 'hung') 'een exe die niet sluit: de aantekening zegt dat hij is gestopt'
        Assert-Equal 1 $world.StopHelpers 'de exe is gestopt'
        Assert-Equal 'hostname' (($world.Killed[0] -split '\|')[1]) 'het proces is gestopt op nummer en naam'
        Assert-Equal '4242' (($world.Killed[0] -split '\|')[0]) 'met het nummer uit de status'

        # Een exe die verdwijnt terwijl het proces draait: de afsluitcode is onbekend en Close meldt dat er geen resultaat was.
        Reset-RiseLaunchState
        $world = New-HelperWorld -Root $root
        Install-HelperWorld -World $world
        [void] (Test-RiseLauncherAvailable -Mode helper -LanguageMode 'FullLanguage')
        [void] (Start-HelperProcess -Name 'gone')
        $world.Alive = $false
        $info = Get-RiseStudentProcessInfo -Name 'gone'
        Assert-True ($info.State -eq 'Ready' -and $null -eq $info.LastResult) 'zonder gemeld einde is de afsluitcode onbekend (geen bewijs)'
        Assert-Equal 'unload=helper-no-result' (Close-RiseStudentProcess -Name 'gone') 'en Close zegt dat de exe niets meer meldde'
    }
    finally { Reset-RiseLaunchState; Remove-RuntimeWorkspace -Path $root }
}

Invoke-ImageTest -Name 'hulp-exe: oude mappen (meer dan twee uur) worden opgeruimd, een nep-Native gaat voor op de route en de route is Add-Type als er geen gekozen is' -Action {
    $root = New-HelperRoot
    try {
        Reset-RiseLaunchState
        $world = New-HelperWorld -Root $root
        Install-HelperWorld -World $world -RealClock
        [void] (Test-RiseLauncherAvailable -Mode helper -LanguageMode 'FullLanguage')
        New-Item -ItemType Directory -Path $world.RunRoot -Force | Out-Null
        $old = New-Item -ItemType Directory -Path (Join-Path $world.RunRoot 'oud') -Force
        $recent = New-Item -ItemType Directory -Path (Join-Path $world.RunRoot 'recent') -Force
        $old.LastWriteTimeUtc = [datetime]::UtcNow.AddHours(-3)
        $recent.LastWriteTimeUtc = [datetime]::UtcNow.AddMinutes(-10)
        $summary = Start-HelperProcess -Name 's'
        Assert-True $summary.Started 'gestart'
        Assert-True (-not (Test-Path -LiteralPath $old.FullName) -and (Test-Path -LiteralPath $recent.FullName)) 'de map van drie uur oud is weg, die van tien minuten blijft'
        Assert-Equal 0 $world.Protected.Count 'een bestaande uitwisselmap wordt niet opnieuw beschermd'
        [void] (Close-RiseStudentProcess -Name 's')

        # Een nep-Native (de tests van de C#-route) gaat voor, ook als de route de exe is.
        $fake = [pscustomobject]@{ Calls = 0 }
        Add-Member -InputObject $fake -MemberType ScriptMethod -Name Start -Value {
            param($User, $Domain, $Secret, $File, $Arguments, $Directory, $Types, $TimeoutMs)
            $this.Calls++
            $process = [pscustomobject]@{ Started = $false; Stage = 'logon'; Error = 1326; ProcessId = 0; LogonType = ''; Logon = 'BATCH:1326'; Profile = ''; EnvBlock = ''; Unload = ''; Notes = ''; ExitCodeKnown = $false; ExitCode = 0 }
            Add-Member -InputObject $process -MemberType ScriptMethod -Name HasExited -Value { $true }
            Add-Member -InputObject $process -MemberType ScriptMethod -Name Terminate -Value { $false }
            Add-Member -InputObject $process -MemberType ScriptMethod -Name Dispose -Value { }
            return $process
        }
        $before = $world.Starts.Count
        $viaNative = Start-RiseStudentProcess -Name 'n' -Program 'C:\Windows\System32\hostname.exe' -User 'rise-acc-1a2b3c4d' -Password $secret -Native $fake
        Assert-True ($fake.Calls -eq 1 -and $world.Starts.Count -eq $before -and $viaNative.Error -eq 1326) 'Native gaat voor op de exe'
        [void] (Close-RiseStudentProcess -Name 'n')
        Assert-Throws { Start-RiseStudentProcess -Name 'z' -Program 'x.exe' -User 'u' -Password $secret -LifetimeSeconds 1 } 'LifetimeSeconds|1' 'de levensduur van de exe is 5 tot 3600 seconden'
    }
    finally { Reset-RiseLaunchState; Remove-RuntimeWorkspace -Path $root }
}

Invoke-ImageTest -Name 'hulp-exe: de bron is ASCII en C# 5, leest het wachtwoord alleen uit de omgeving en schrijft het nergens' -Action {
    $bytes = [IO.File]::ReadAllBytes($script:HelperSource)
    Assert-True (@($bytes | Where-Object { $_ -gt 127 }).Count -eq 0) 'alleen ASCII'
    $lines = [IO.File]::ReadAllLines($script:HelperSource)
    $code = @($lines | Where-Object { $_.TrimStart() -notlike '//*' })
    Assert-True (@($code | Where-Object { $_ -match 'Reflection\.Emit|Assembly\.Load|CSharpCodeProvider|Add-Type' }).Count -eq 0) 'geen dynamische code (Dynamic Code Security)'
    Assert-True (@($code | Where-Object { $_ -match '\$"|\?\.|\bnameof\(|\bout var\b|=>' }).Count -eq 0) 'alleen C# 5: geen $"..." , ?. , nameof, out var of =>'
    Assert-True (@($code | Where-Object { $_ -match 'SetEnvironmentVariable\(SecretVariable, null\)' }).Count -eq 1) 'het wachtwoord wordt direct uit de omgeving van de exe gehaald'
    Assert-True (@($code | Where-Object { $_ -match 'Field\([^)]*\b(secret|Secret)\b|Console\.|File\.(Write|Append)[A-Za-z]*\([^)]*\bsecret\b' }).Count -eq 0) 'het wachtwoord gaat in geen enkel veld van status.txt en niet naar een bestand'
    Assert-True (@($code | Where-Object { $_ -match 'RiseStudentLaunch\.Start\(user, domain, secret' }).Count -eq 1) 'de exe gebruikt de klassen van RiseLaunch.psm1 (RiseStudentLaunch.Start), niet een eigen kopie'
    $module = [IO.File]::ReadAllText((Join-Path $script:RuntimeLib 'RiseLaunch.psm1'))
    Assert-True ($module -match 'public static class RiseStudentLaunch' -and $module -match 'public sealed class RiseStudentProcess') 'de klassen staan in de module (Get-RiseLauncherSource)'
}

Invoke-ImageTest -Name 'hulp-exe: Build-LaunchHelper.ps1 plant zonder te bouwen, bouwt met csc.exe en meldt het pad en de SHA-256; fouten geven afsluitcode 1 en een reden' -Action {
    $root = New-RuntimeWorkspace
    try {
        $rise = Join-Path $root 'RISE'
        foreach ($directory in 'bin\src', 'bin\lib') { New-Item -ItemType Directory -Path (Join-Path $rise $directory) -Force | Out-Null }
        Copy-Item -LiteralPath $script:HelperSource -Destination (Join-Path $rise 'bin\src\RiseLaunchHelper.cs')
        Copy-Item -LiteralPath (Join-Path $script:RuntimeLib 'RiseLaunch.psm1') -Destination (Join-Path $rise 'bin\lib\RiseLaunch.psm1')
        $exe = Join-Path $rise 'bin\RiseLaunchHelper.exe'

        $plan = Invoke-RuntimeChildScript -Script $script:BuilderScript -Arguments @('-Root', $rise)
        Assert-Equal 0 $plan.ExitCode ('het plan slaagt: ' + $plan.Stdout + $plan.Stderr)
        Assert-True ($plan.Stdout.Contains('Build-LaunchHelper.ps1 (plan)') -and $plan.Stdout.Contains('PLAN:')) 'het is een plan'
        Assert-True ($plan.Stdout -match 'RISE-LAUNCHHELPER \{"ok":true,"plan":true,"path":"') 'met een resultaatregel'
        Assert-True (-not (Test-Path -LiteralPath $exe) -and -not (Test-Path -LiteralPath (Join-Path $rise 'bin\src\RiseStudentLaunch.generated.cs'))) 'een plan bouwt en schrijft niets'

        $apply = Invoke-RuntimeChildScript -Script $script:BuilderScript -Arguments @('-Root', $rise, '-Apply', '-SelfTest') -TimeoutSeconds 300
        Assert-Equal 0 $apply.ExitCode ('-Apply slaagt: ' + $apply.Stdout + $apply.Stderr)
        Assert-True (Test-Path -LiteralPath $exe -PathType Leaf) 'de exe staat er'
        $sha = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash.ToLowerInvariant()
        Assert-True ($apply.Stdout.Contains('RiseLaunchHelper.exe: ' + $exe + ' sha256 ' + $sha)) 'de uitvoer noemt het pad en de SHA-256 van het bestand'
        Assert-True ($apply.Stdout -match ('RISE-LAUNCHHELPER \{"ok":true,"path":"[^"]+","sha256":"' + $sha + '","bytes":\d+,"selftest":"ok"\}')) ('het resultaat: ' + $apply.Stdout)
        Assert-True ($apply.Stdout.Length -lt 2500 -and $apply.Stdout -cmatch '\A[\x09\x0a\x0d\x20-\x7e]+\z') 'kort en ASCII (een Run Command bewaart de laatste 3500 bytes)'
        $generated = [IO.File]::ReadAllText((Join-Path $rise 'bin\src\RiseStudentLaunch.generated.cs'))
        Assert-True ($generated -ceq (Get-RiseLauncherSource)) 'de samengestelde bron is Get-RiseLauncherSource van de module'
        Assert-Equal 0 @(Get-ChildItem -LiteralPath (Join-Path $rise 'bin') -Filter '*.rise-tmp').Count 'geen tijdelijk bestand over'

        # Een fout in de bron: afsluitcode 1, de reden compile-failed en geen exe (ook de oude is dan niet vervangen door een half bestand).
        $source = Join-Path $rise 'bin\src\RiseLaunchHelper.cs'
        [IO.File]::AppendAllText($source, "`npublic class Kapot { int x = ; }`n")
        $broken = Invoke-RuntimeChildScript -Script $script:BuilderScript -Arguments @('-Root', $rise, '-Apply') -TimeoutSeconds 300
        Assert-Equal 1 $broken.ExitCode 'een bron die niet compileert: afsluitcode 1'
        Assert-True ($broken.Stdout.Contains('FOUT: compile-failed: csc.exe gaf afsluitcode') -and $broken.Stdout -match 'RISE-LAUNCHHELPER \{"ok":false,"reason":"compile-failed"') ('met de reden: ' + $broken.Stdout)
        Assert-Equal $sha (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash.ToLowerInvariant() 'de eerdere exe is niet aangeraakt'
        Assert-Equal 0 @(Get-ChildItem -LiteralPath (Join-Path $rise 'bin') -Filter '*.rise-tmp').Count 'geen tijdelijk bestand over'
        Copy-Item -LiteralPath $script:HelperSource -Destination $source -Force

        # Zonder -SelfTest start het script de exe niet en meldt het selftest skipped. Een lokale variabele $selftest verborg ooit de schakelaar -SelfTest (PowerShell kent geen hoofdletters in
        # variabelennamen): de zelftest draaide dan altijd, ook in de bouwketen waar het beleid de exe nog niet toestaat.
        $skipped = Invoke-RuntimeChildScript -Script $script:BuilderScript -Arguments @('-Root', $rise, '-Apply') -TimeoutSeconds 300
        Assert-Equal 0 $skipped.ExitCode ('-Apply zonder -SelfTest slaagt: ' + $skipped.Stdout + $skipped.Stderr)
        Assert-True ($skipped.Stdout -match '"selftest":"skipped"') ('zonder -SelfTest is het resultaat selftest skipped: ' + $skipped.Stdout)
        foreach ($case in @(
                @{ Name = 'de bron ontbreekt'; Reason = 'input-missing'; Prepare = { Remove-Item -LiteralPath (Join-Path $rise 'bin\src\RiseLaunchHelper.cs') } }
                @{ Name = 'RiseLaunch.psm1 ontbreekt'; Reason = 'input-missing'; Prepare = { Remove-Item -LiteralPath (Join-Path $rise 'bin\lib\RiseLaunch.psm1') } }
            )) {
            & $case.Prepare
            foreach ($mode in @(@(), @('-Apply'))) {
                $failed = Invoke-RuntimeChildScript -Script $script:BuilderScript -Arguments (@('-Root', $rise) + $mode)
                Assert-Equal 1 $failed.ExitCode ($case.Name + ': afsluitcode 1')
                Assert-True ($failed.Stdout.Contains('FOUT: ' + $case.Reason) -and $failed.Stdout.Contains('"reason":"' + $case.Reason + '"')) ($case.Name + ': ' + $failed.Stdout)
            }
            Copy-Item -LiteralPath $script:HelperSource -Destination (Join-Path $rise 'bin\src\RiseLaunchHelper.cs') -Force
            Copy-Item -LiteralPath (Join-Path $script:RuntimeLib 'RiseLaunch.psm1') -Destination (Join-Path $rise 'bin\lib\RiseLaunch.psm1') -Force
        }
        $noCompiler = Invoke-RuntimeChildScript -Script $script:BuilderScript -Arguments @('-Root', $rise, '-CompilerPath', (Join-Path $root 'csc-bestaat-niet.exe'))
        Assert-True ($noCompiler.ExitCode -eq 1 -and $noCompiler.Stdout.Contains('"reason":"compiler-missing"')) 'zonder compiler: compiler-missing'

        # De stap van de bouwketen roept het script aan en geeft uitvoer en afsluitcode door (de payload zet het script op C:\RISE\bin).
        Copy-Item -LiteralPath $script:BuilderScript -Destination (Join-Path $rise 'bin\Build-LaunchHelper.ps1')
        $stepPlan = Invoke-RuntimeChildScript -Script $script:StepScript -Arguments @('-Root', $rise)
        Assert-True ($stepPlan.ExitCode -eq 0 -and $stepPlan.Stdout.Contains('Build-LaunchHelper.ps1 (plan)')) ('de stap zonder -Apply is een plan: ' + $stepPlan.Stdout)
        Remove-Item -LiteralPath $exe
        $stepApply = Invoke-RuntimeChildScript -Script $script:StepScript -Arguments @('-Root', $rise, '-Apply') -TimeoutSeconds 300
        Assert-True ($stepApply.ExitCode -eq 0 -and (Test-Path -LiteralPath $exe -PathType Leaf) -and $stepApply.Stdout.Contains('RiseLaunchHelper.exe: ')) ('de stap met -Apply bouwt de exe: ' + $stepApply.Stdout)
        $fakeBuilder = Join-Path $root 'fake-builder.ps1'
        [IO.File]::WriteAllText($fakeBuilder, "param([switch] `$Apply, [string] `$Root)`nWrite-Output 'regel van het nepscript'`nexit 1`n", [Text.Encoding]::ASCII)
        $stepFail = Invoke-RuntimeChildScript -Script $script:StepScript -Arguments @('-Root', $rise, '-Apply', '-BuilderPath', $fakeBuilder)
        Assert-True ($stepFail.ExitCode -eq 1 -and $stepFail.Stdout.Contains('regel van het nepscript')) 'een mislukt script laat de stap mislukken en zijn uitvoer blijft zichtbaar'
        $stepMissing = Invoke-RuntimeChildScript -Script $script:StepScript -Arguments @('-Root', (Join-Path $root 'leeg'), '-Apply')
        Assert-True ($stepMissing.ExitCode -eq 1 -and $stepMissing.Stdout.Contains('FOUT: input-missing')) 'zonder Build-LaunchHelper.ps1 in de payload: input-missing'
    }
    finally { Remove-RuntimeWorkspace -Path $root }
}

Invoke-ImageTest -Name 'hulp-exe: de echte exe weigert foute aanroepen met een eigen afsluitcode en meldt een aanmelding die mislukt volgens het protocol, zonder iets achter te laten' -Action {
    $root = New-RuntimeWorkspace
    try {
        $rise = Join-Path $root 'RISE'
        foreach ($directory in 'bin\src', 'bin\lib') { New-Item -ItemType Directory -Path (Join-Path $rise $directory) -Force | Out-Null }
        Copy-Item -LiteralPath $script:HelperSource -Destination (Join-Path $rise 'bin\src\RiseLaunchHelper.cs')
        Copy-Item -LiteralPath (Join-Path $script:RuntimeLib 'RiseLaunch.psm1') -Destination (Join-Path $rise 'bin\lib\RiseLaunch.psm1')
        $build = Invoke-RuntimeChildScript -Script $script:BuilderScript -Arguments @('-Root', $rise, '-Apply') -TimeoutSeconds 300
        Assert-Equal 0 $build.ExitCode ('de bouw slaagt: ' + $build.Stdout + $build.Stderr)
        $exe = Join-Path $rise 'bin\RiseLaunchHelper.exe'

        $invoke = {
            param([string[]] $Arguments, [string] $Secret)
            if ($Secret) { Set-Item -LiteralPath 'Env:\RISE_LAUNCH_SECRET' -Value $Secret }
            try {
                if (@($Arguments).Count -gt 0) { $process = Start-Process -FilePath $exe -ArgumentList $Arguments -WindowStyle Hidden -PassThru }
                else { $process = Start-Process -FilePath $exe -WindowStyle Hidden -PassThru }
            }
            finally { Remove-Item -LiteralPath 'Env:\RISE_LAUNCH_SECRET' -ErrorAction SilentlyContinue }
            $null = $process.Handle
            if (-not $process.WaitForExit(60000)) { $process.Kill(); throw 'de exe antwoordt niet' }
            return [int] $process.ExitCode
        }
        $newRun = { param([string[]] $Lines) $run = Join-Path $root ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $run | Out-Null; [IO.File]::WriteAllText((Join-Path $run 'request.txt'), (($Lines -join "`n") + "`n")); return $run }
        $good = @('user=rise-nobody-test', 'domain=.', 'file=C:\Windows\System32\hostname.exe', 'arguments=', 'directory=C:\Windows\System32', 'types=4,2', 'logonMs=15000', 'maxSeconds=30')

        Assert-Equal 0 (& $invoke @('selftest') '') 'selftest: 0'
        Assert-Equal 2 (& $invoke @() '') 'zonder argumenten: 2'
        Assert-Equal 2 (& $invoke @('run', ('"' + (Join-Path $root 'bestaat-niet') + '"')) 'x') 'een map die niet bestaat: 2'
        Assert-Equal 2 (& $invoke @('stop', 'x') '') 'een onbekend commando: 2'

        $run = & $newRun $good
        Assert-Equal 4 (& $invoke @('run', ('"' + $run + '"')) '') 'zonder wachtwoord in de omgeving: 4'
        Assert-True ([IO.File]::ReadAllText((Join-Path $run 'status.txt')) -match "notes=secret-missing`r?`nphase=failed`r?`nunload=`r?`nphase=done") 'de status zegt secret-missing en sluit af'

        $run = & $newRun @('user=x', 'regel zonder gelijkteken')
        Assert-Equal 3 (& $invoke @('run', ('"' + $run + '"')) 'x') 'een request dat niet leesbaar is: 3'
        Assert-True ([IO.File]::ReadAllText((Join-Path $run 'status.txt')).Contains('notes=request-unreadable')) 'met een reden'
        $run = & $newRun @('user=x', 'domain=.')
        Assert-Equal 3 (& $invoke @('run', ('"' + $run + '"')) 'x') 'een request zonder bestand: 3'
        $run = & $newRun ($good + @('types=7'))
        Assert-Equal 3 (& $invoke @('run', ('"' + $run + '"')) 'x') 'een onbekend aanmeldtype: 3'
        $run = & $newRun ($good + @('maxSeconds=1'))
        Assert-Equal 3 (& $invoke @('run', ('"' + $run + '"')) 'x') 'een levensduur buiten 5 tot 86400 seconden: 3'

        $run = & $newRun ($good + @('parent=2147483000'))
        Assert-Equal 6 (& $invoke @('run', ('"' + $run + '"')) 'x') 'een aanroeper die niet bestaat: 6'
        Assert-True ([IO.File]::ReadAllText((Join-Path $run 'status.txt')).Contains('notes=parent-gone')) 'met de reden parent-gone'
        $run = & $newRun ($good + @(('parent=' + $PID), 'parentStart=1'))
        Assert-Equal 6 (& $invoke @('run', ('"' + $run + '"')) 'x') 'een nummer met een andere starttijd is een ander proces: 6'
        $run = & $newRun ($good + @('parent=geen-getal'))
        Assert-Equal 3 (& $invoke @('run', ('"' + $run + '"')) 'x') 'een parent die geen nummer is: 3 (geen toezicht dat stilzwijgend ontbreekt)'
        $run = & $newRun ($good + @(('parent=' + $PID), 'parentStart=geen-getal'))
        Assert-Equal 3 (& $invoke @('run', ('"' + $run + '"')) 'x') 'een parentStart die geen getal is: 3'

        # De route zelf met de echte exe: de modules en paden van de testmap, een gebruiker die niet bestaat.
        Import-RuntimeModule -Path (Join-Path $rise 'bin\lib\RiseLaunch.psm1')
        Reset-RiseLaunchState
        Set-RiseLaunchHelperHook -Name ProtectDirectory -Script { param($Path) $null = $Path }
        $check = Test-RiseLauncherAvailable -Mode helper -LanguageMode 'FullLanguage'
        Assert-True ($check.Available -and $check.Detail -cmatch '\Alanguage-mode=FullLanguage; launcher=helper; helper=[0-9a-f]{12}; forced\z') ('de echte exe en zijn zelftest: ' + $check.Detail)
        Assert-Equal $exe (Get-RiseLaunchHelperPath) 'de exe ligt naast de map lib van de module'
        Assert-Equal (Join-Path $rise 'run\launch') (Get-RiseLaunchRunRoot) 'en de uitwisselmappen onder run\launch van de RISE-map'
        $user = 'rise-nobody-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
        $summary = Start-RiseStudentProcess -Name 'real' -Program 'C:\Windows\System32\hostname.exe' -User $user -Password 'Geen-Wachtwoord-1!'
        Assert-True (-not $summary.Started -and $summary.Stage -eq 'logon' -and $summary.Error -eq 1326) ('LogonUser geeft 1326 voor een gebruiker die niet bestaat: ' + $summary.Note)
        Assert-Equal 2147943726L $summary.Code 'het HRESULT van die stap'
        Assert-True ($summary.Note.Contains('logon=BATCH:1326')) ('de aantekening van de C#: ' + $summary.Note)
        Assert-True (-not (Test-Path 'Env:\RISE_LAUNCH_SECRET')) 'het wachtwoord staat niet in de omgeving van deze sessie'
        Assert-Equal '' (Close-RiseStudentProcess -Name 'real') 'sluiten: er was geen profiel'
        Assert-Equal 0 @(Get-ChildItem -LiteralPath (Join-Path $rise 'run\launch') -Directory).Count 'de map van de start is weg'
        Assert-Equal 0 @(Get-Process -Name 'RiseLaunchHelper' -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $exe }).Count 'er draait geen exe meer'
        Assert-True ((Read-AllFileText -Directory $root) -notmatch 'Geen-Wachtwoord-1') 'het wachtwoord staat in geen enkel bestand'
    }
    finally { Reset-RiseLaunchState; Remove-RuntimeWorkspace -Path $root }
}

Write-TestSummary
