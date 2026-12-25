Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'LiveSystem.ps1')

# Live toets op de wegwerp-runner van GitHub, in Windows PowerShell 5.1: de hulp-exe van de launcher (RiseLaunchHelper.exe) start echt een proces als een echte, tijdelijke
# standaardgebruiker, vanuit SYSTEM, via de route van RiseLaunch.psm1 voor een gehandhaafde toegestane lijst (Mode helper: de bestanden request.txt en status.txt en de vlaggen stop.flag en close.flag
# in een map van SYSTEM en beheerders alleen). De toets bouwt de exe zelf (Build-LaunchHelper.ps1 met csc.exe in een tijdelijke RISE-map) en draait dezelfde meting als Live-StudentLauncher.vm.ps1:
# de gebruiker, zijn profiel en de processen zijn aan het eind weg.
#
# Wat hij toetst (de eisen) en meldt (METING):
#   - Build-LaunchHelper.ps1 bouwt de exe en zijn zelftest slaagt; de route is de exe (Test-RiseLauncherAvailable -Mode helper);
#   - de map boven de uitwisselmappen (run\launch) is beschermd: alleen SYSTEM en beheerders, erfelijkheid uit (de student mag de bestanden niet lezen of schrijven);
#   - hetzelfde als de route met Add-Type: hostname.exe eindigt met 0 en het profiel ontstaat; cmd.exe /c exit 42 geeft 42; het proces draait als de student met een standaardtoken; een .bat geeft 42;
#     een draaiend proces blijft Running en Stop-RiseStudentProcess stopt het (267014); een programma dat niet bestaat geeft stap create met fout 2; een verkeerd wachtwoord stap logon met fout 1326;
#   - na alle Close-aanroepen draait er geen exe meer en blijft er geen uitwisselmap over;
#   - een aanroeper die verdwijnt zonder Close (zijn proces wordt gestopt): de exe stopt het proces van de student en zichzelf binnen enkele seconden (METING: hoe lang, en dat de map achterblijft tot de opruiming van twee uur);
#   - het wachtwoord staat in geen enkel bestand van de uitwisselmap;
#   - twintig korte processen achter elkaar (cmd.exe /c exit 0) starten zonder te wachten: de exe meldt phase=started en direct daarna phase=exited en de aanroeper mag die uitkomst niet missen
#     (de fout van 25 december: hij wachtte dan 315 seconden, stopte de exe en liet het profiel geladen achter; de volle live ronden 51820979613 en 51821486691 faalden zo, de eerste start of de start van whoami);
#   - de opruiming wacht tot 60 seconden op het profiel en meldt wat er staat (METING profile.*) en hoe lang elk deel duurde (METING t.*, seconden sinds het begin van het meetscript).
# Niet gemeten op de runner (Windows Server 2025): wat dit onder een gehandhaafde toegestane lijst op een Azure-VM met Windows 11 doet (de exe op hash op de lijst, Defender, Constrained Language Mode).
$moduleFile = Join-Path (Get-ImageRoot) 'payload\scripts\lib\RiseLaunch.psm1'
$sourceFile = Join-Path (Get-ImageRoot) 'payload\src\RiseLaunchHelper.cs'
$builderFile = Join-Path (Get-ImageRoot) 'payload\scripts\Build-LaunchHelper.ps1'

$measureTemplate = @'
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$out = '@@OUT@@'
$rise = '@@RISE@@'
function Write-OutLine {
    param([string] $Text)
    $line = [string] ($Text -replace '[^\x20-\x7E]', '?')
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try { [System.IO.File]::AppendAllText($out, $line + "`r`n"); break }
        catch [System.IO.IOException] { if ($attempt -ge 5) { throw }; Start-Sleep -Milliseconds 100 }
    }
}
function Write-Fact {
    param([string] $Key, $Value)
    Write-OutLine ('RESULT ' + $Key + '=' + ([string] $Value -replace '\s+', ' '))
}
function Write-Meting {
    param([string] $Text)
    Write-OutLine ('METING: ' + $Text)
}
function New-Secret {
    $sets = @('ABCDEFGHJKLMNPQRSTUVWXYZ', 'abcdefghijkmnopqrstuvwxyz', '23456789', '!#%+=?@_')
    $generator = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $chars = New-Object System.Collections.Generic.List[char]
    foreach ($set in $sets) {
        for ($i = 0; $i -lt 6; $i++) {
            $bytes = New-Object byte[] 4
            $generator.GetBytes($bytes)
            [void] $chars.Add($set[[int] ([BitConverter]::ToUInt32($bytes, 0) % $set.Length)])
        }
    }
    $generator.Dispose()
    return (-join $chars)
}
function Wait-Ready {
    param([string] $Name, [int] $Seconds = 30)
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalSeconds -lt $Seconds) {
        $info = Get-RiseStudentProcessInfo -Name $Name
        if ($info.State -eq 'Ready') { return $info }
        Start-Sleep -Milliseconds 250
    }
    return (Get-RiseStudentProcessInfo -Name $Name)
}
function Invoke-Step {
    param([string] $Step, [string] $Program, [string] $Arguments = '')
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $summary = Start-RiseStudentProcess -Name $Step -Program $Program -Arguments $Arguments -User $script:UserName -Password $script:Secret
    Write-Fact ($Step + '.startMs') ([int] $watch.Elapsed.TotalMilliseconds)
    Write-Fact ($Step + '.started') $summary.Started
    Write-Fact ($Step + '.stage') $summary.Stage
    Write-Fact ($Step + '.error') $summary.Error
    Write-Fact ($Step + '.logonType') $summary.LogonType
    Write-Fact ($Step + '.token') $summary.TokenInfo
    Write-Meting ($Step + ': ' + $summary.Note)
    $info = Wait-Ready -Name $Step
    Write-Fact ($Step + '.state') $info.State
    $result = 'null'
    if ($null -ne $info.LastResult) { $result = [string] $info.LastResult }
    Write-Fact ($Step + '.result') $result
    $unload = Close-RiseStudentProcess -Name $Step
    Write-Fact ($Step + '.closeNote') $unload
    return $info
}
function Get-HelperProcess {
    # Een lege lijst komt als niets uit de functie: de aanroeper zet er @() omheen (onder StrictMode heeft $null geen Count).
    param([string] $Path)
    return @(Get-Process -Name 'RiseLaunchHelper' -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $Path })
}
$clock = [System.Diagnostics.Stopwatch]::StartNew()
function Write-Time {
    param([string] $Label)
    Write-Fact ('t.' + $Label) ([int] [Math]::Ceiling($clock.Elapsed.TotalSeconds))
}
$script:UserName = 'rise-lih-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
$script:Secret = New-Secret
$sid = $null
$profilePath = $null
try {
    $version = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
    Write-Meting ('windows ' + [string] $version.CurrentBuildNumber + '.' + [string] $version.UBR + ' ' + [string] $version.ProductName)
    Write-Fact 'whoamiSystem' ([System.Security.Principal.WindowsIdentity]::GetCurrent().IsSystem)

    # 1. De exe bouwen in een tijdelijke RISE-map, zoals de stap launchhelper doet.
    foreach ($directory in 'bin\src', 'bin\lib') { [void] [System.IO.Directory]::CreateDirectory((Join-Path $rise $directory)) }
    Copy-Item -LiteralPath '@@SOURCE@@' -Destination (Join-Path $rise 'bin\src\RiseLaunchHelper.cs')
    Copy-Item -LiteralPath '@@MODULE@@' -Destination (Join-Path $rise 'bin\lib\RiseLaunch.psm1')
    $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $buildLines = @(& $powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File '@@BUILDER@@' -Root $rise -Apply -SelfTest 2>&1 | ForEach-Object { [string] $_ })
    Write-Fact 'build.exitCode' $LASTEXITCODE
    foreach ($line in $buildLines) { Write-Meting ('build: ' + $line) }
    $exe = Join-Path $rise 'bin\RiseLaunchHelper.exe'
    Write-Fact 'build.exeExists' ([System.IO.File]::Exists($exe))
    Write-Fact 'build.selftest' ([bool] ($buildLines -match '"selftest":"ok"'))
    Write-Time 'build'

    # 2. De route is de exe; de uitwisselmappen zijn beschermd.
    Import-Module -Name (Join-Path $rise 'bin\lib\RiseLaunch.psm1') -Force -DisableNameChecking
    $check = Test-RiseLauncherAvailable -Mode helper
    Write-Fact 'available' $check.Available
    Write-Meting ('launcher: ' + $check.Detail)
    Write-Fact 'mode' (Get-RiseLauncherMode)
    Write-Fact 'helperPath' ((Get-RiseLaunchHelperPath) -eq $exe)
    if (-not $check.Available) { throw 'launcher-unavailable' }

    [void] (New-LocalUser -Name $script:UserName -Password (ConvertTo-SecureString -String $script:Secret -AsPlainText -Force) -AccountNeverExpires -PasswordNeverExpires -UserMayNotChangePassword -Description 'RISE live test (tijdelijk)')
    Add-LocalGroupMember -SID 'S-1-5-32-545' -Member $script:UserName
    $sid = (Get-LocalUser -Name $script:UserName).SID.Value
    $system32 = Join-Path $env:SystemRoot 'System32'

    $info = Invoke-Step -Step 'hostname' -Program (Join-Path $system32 'hostname.exe')
    $userProfile = Get-CimInstance -ClassName Win32_UserProfile -Filter ("SID='" + $sid + "'") -ErrorAction SilentlyContinue
    Write-Fact 'hostname.profileExists' ($null -ne $userProfile)
    if ($null -ne $userProfile) { $profilePath = [string] $userProfile.LocalPath }
    if (-not $profilePath) { throw 'profile-missing' }

    $runRoot = Get-RiseLaunchRunRoot
    $acl = (New-Object System.IO.DirectoryInfo($runRoot)).GetAccessControl()
    $sids = @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]) | ForEach-Object { [string] $_.IdentityReference.Value } | Sort-Object -Unique)
    Write-Fact 'runRoot.protected' ([bool] $acl.AreAccessRulesProtected)
    Write-Fact 'runRoot.sids' ($sids -join ',')

    $info = Invoke-Step -Step 'exit42' -Program (Join-Path $system32 'cmd.exe') -Arguments '/c exit 42'
    $whoFile = Join-Path $profilePath 'who.txt'
    $info = Invoke-Step -Step 'whoami' -Program (Join-Path $system32 'cmd.exe') -Arguments ('/c whoami > ' + $whoFile)
    $who = ''
    if ([System.IO.File]::Exists($whoFile)) { $who = ([System.IO.File]::ReadAllText($whoFile)).Trim() }
    Write-Fact 'whoami.isStudent' ($who.ToLowerInvariant().EndsWith('\' + $script:UserName))
    $groupsFile = Join-Path $profilePath 'groups.txt'
    $info = Invoke-Step -Step 'groups' -Program (Join-Path $system32 'cmd.exe') -Arguments ('/c whoami /groups > ' + $groupsFile)
    if ([System.IO.File]::Exists($groupsFile)) {
        $groups = [System.IO.File]::ReadAllText($groupsFile)
        Write-Fact 'groups.administrators' ([regex]::IsMatch($groups, 'BUILTIN\\Administrators\s+Alias\s+S-1-5-32-544\s+Mandatory group, Enabled by default, Enabled group'))
        Write-Fact 'groups.users' ([regex]::IsMatch($groups, 'BUILTIN\\Users\s+Alias'))
    }
    else { Write-Fact 'groups.file' 'ontbreekt' }
    $batFile = Join-Path $profilePath 'rise.bat'
    [System.IO.File]::WriteAllText($batFile, "@echo off`r`nexit /b 42`r`n", [System.Text.Encoding]::ASCII)
    $info = Invoke-Step -Step 'bat' -Program $batFile

    $summary = Start-RiseStudentProcess -Name 'long' -Program (Join-Path $system32 'ping.exe') -Arguments '-n 60 127.0.0.1' -User $script:UserName -Password $script:Secret
    Write-Meting ('long: ' + $summary.Note)
    Start-Sleep -Seconds 1
    $info = Get-RiseStudentProcessInfo -Name 'long'
    Write-Fact 'long.stateBefore' $info.State
    Write-Fact 'long.resultBefore' $info.LastResult
    $runDirs = @(Get-ChildItem -LiteralPath $runRoot -Directory -ErrorAction SilentlyContinue)
    Write-Fact 'long.runDirs' $runDirs.Count
    if ($runDirs.Count -ge 1) {
        $files = @(Get-ChildItem -LiteralPath $runDirs[0].FullName -File | ForEach-Object { $_.Name } | Sort-Object)
        Write-Fact 'long.runFiles' ($files -join ',')
        $leak = $false
        foreach ($file in Get-ChildItem -LiteralPath $runDirs[0].FullName -File) { if ([System.IO.File]::ReadAllText($file.FullName).Contains($script:Secret)) { $leak = $true } }
        Write-Fact 'long.secretInFiles' $leak
    }
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    Stop-RiseStudentProcess -Name 'long'
    $info = Wait-Ready -Name 'long' -Seconds 10
    Write-Fact 'long.stopSeconds' ([int] [Math]::Ceiling($watch.Elapsed.TotalSeconds))
    Write-Fact 'long.stateAfter' $info.State
    Write-Fact 'long.resultAfter' $info.LastResult
    $left = @(Get-Process -Name 'ping' -IncludeUserName -ErrorAction SilentlyContinue | Where-Object { $_.UserName -like ('*\' + $script:UserName) })
    Write-Fact 'long.processesLeft' $left.Count
    [void] (Close-RiseStudentProcess -Name 'long')

    $info = Invoke-Step -Step 'missing' -Program (Join-Path $system32 'rise-bestaat-niet.exe')
    $summary = Start-RiseStudentProcess -Name 'wrong' -Program (Join-Path $system32 'hostname.exe') -User $script:UserName -Password 'Verkeerd-Wachtwoord-1!'
    Write-Fact 'wrong.started' $summary.Started
    Write-Fact 'wrong.stage' $summary.Stage
    Write-Fact 'wrong.error' $summary.Error
    Write-Fact 'wrong.result' (Get-RiseStudentProcessInfo -Name 'wrong').LastResult
    Write-Meting ('wrong: ' + $summary.Note)
    [void] (Close-RiseStudentProcess -Name 'wrong')
    Write-Fact 'envSecretAbsent' (-not (Test-Path 'Env:\RISE_LAUNCH_SECRET'))
    Write-Fact 'helpersLeft' @(Get-HelperProcess -Path $exe).Count
    Write-Fact 'runDirsLeft' @(Get-ChildItem -LiteralPath $runRoot -Directory -ErrorAction SilentlyContinue).Count

    # 2b. Korte processen achter elkaar. De exe meldt phase=started en minstens 100 milliseconden later phase=exited; de aanroeper moet de uitkomst van de start ook zien als hij alleen
    # phase=exited leest. Een start die de 315 seconden haalt, is de fout (de lus stopt dan bij de eerste mislukking, zodat een terugval de toets niet een uur laat duren).
    $rapidFailed = 0
    $rapidMax = 0
    $rapidDone = 0
    for ($index = 1; $index -le 20; $index++) {
        $rapidName = 'rapid' + $index
        $rapidWatch = [System.Diagnostics.Stopwatch]::StartNew()
        $rapid = Start-RiseStudentProcess -Name $rapidName -Program (Join-Path $system32 'cmd.exe') -Arguments '/c exit 0' -User $script:UserName -Password $script:Secret
        $rapidMs = [int] $rapidWatch.Elapsed.TotalMilliseconds
        if ($rapidMs -gt $rapidMax) { $rapidMax = $rapidMs }
        $rapidInfo = Wait-Ready -Name $rapidName -Seconds 10
        [void] (Close-RiseStudentProcess -Name $rapidName)
        $rapidDone = $index
        if (-not $rapid.Started -or $rapidInfo.State -ne 'Ready' -or [string] $rapidInfo.LastResult -ne '0') {
            $rapidFailed++
            Write-Meting ('rapid' + $index + ': ' + $rapid.Note)
            break
        }
    }
    Write-Fact 'rapid.done' $rapidDone
    Write-Fact 'rapid.failed' $rapidFailed
    Write-Fact 'rapid.maxStartMs' $rapidMax
    Write-Time 'steps'

    # 3. Een aanroeper die verdwijnt zonder Close: een kind-PowerShell (als SYSTEM) start een lang proces via de exe en wordt dan hard gestopt. De exe ziet dat zijn aanroeper weg is,
    # stopt het proces van de student en sluit zichzelf; de map blijft achter (de opruiming van twee uur haalt hem weg).
    $childFile = Join-Path (Split-Path -Parent $out) 'orphan.ps1'
    $pidFile = Join-Path (Split-Path -Parent $out) 'orphan.pid'
    $childText = @(
        '$ErrorActionPreference = ''Stop''',
        ('Import-Module -Name ''' + (Join-Path $rise 'bin\lib\RiseLaunch.psm1') + ''' -Force -DisableNameChecking'),
        '[void] (Test-RiseLauncherAvailable -Mode helper)',
        ('$summary = Start-RiseStudentProcess -Name ''orphan'' -Program ''' + (Join-Path $system32 'ping.exe') + ''' -Arguments ''-n 120 127.0.0.1'' -User $env:RISE_LIVE_USER -Password $env:RISE_LIVE_SECRET'),
        ('[System.IO.File]::WriteAllText(''' + $pidFile + ''', [string] $summary.Note)'),
        'Start-Sleep -Seconds 1',
        'Stop-Process -Id $PID -Force'
    ) -join "`r`n"
    [System.IO.File]::WriteAllText($childFile, $childText)
    $env:RISE_LIVE_USER = $script:UserName
    $env:RISE_LIVE_SECRET = $script:Secret
    try {
        $child = Start-Process -FilePath $powershell -ArgumentList ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $childFile + '"') -PassThru -WindowStyle Hidden
        $null = $child.Handle
        [void] $child.WaitForExit(60000)
    }
    finally {
        Remove-Item -LiteralPath 'Env:\RISE_LIVE_USER' -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath 'Env:\RISE_LIVE_SECRET' -ErrorAction SilentlyContinue
    }
    $note = ''
    if ([System.IO.File]::Exists($pidFile)) { $note = [System.IO.File]::ReadAllText($pidFile) }
    Write-Meting ('orphan: ' + $note)
    $orphanPid = 0
    $match = [regex]::Match($note, 'pid=([0-9]+)')
    if ($match.Success) { $orphanPid = [int] $match.Groups[1].Value }
    Write-Fact 'orphan.started' ($orphanPid -gt 0)
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $pingGone = $false
    $helperGone = $false
    while ($watch.Elapsed.TotalSeconds -lt 30) {
        $pingGone = ($orphanPid -le 0) -or ($null -eq (Get-Process -Id $orphanPid -ErrorAction SilentlyContinue))
        $helperGone = (@(Get-HelperProcess -Path $exe).Count -eq 0)
        if ($pingGone -and $helperGone) { break }
        Start-Sleep -Milliseconds 250
    }
    Write-Fact 'orphan.pingGone' $pingGone
    Write-Fact 'orphan.helperGone' $helperGone
    Write-Fact 'orphan.seconds' ([int] [Math]::Ceiling($watch.Elapsed.TotalSeconds))
    Write-Fact 'orphan.runDirLeft' @(Get-ChildItem -LiteralPath $runRoot -Directory -ErrorAction SilentlyContinue).Count
    foreach ($leftover in @(Get-ChildItem -LiteralPath $runRoot -Directory -ErrorAction SilentlyContinue)) { Remove-Item -LiteralPath $leftover.FullName -Recurse -Force -ErrorAction SilentlyContinue }
    Write-Time 'orphan'
}
catch {
    Write-Fact 'error' ([string] $_.Exception.Message)
}
finally {
    try {
        foreach ($process in @(Get-Process -IncludeUserName -ErrorAction SilentlyContinue | Where-Object { $_.UserName -like ('*\' + $script:UserName) })) {
            try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { $null = $_ }
        }
        foreach ($process in @(Get-Process -Name 'RiseLaunchHelper' -ErrorAction SilentlyContinue | Where-Object { $_.Path -like ($rise + '\*') })) {
            try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { $null = $_ }
        }
        # Het profiel kan pas weg als geen proces (ook de exe zelf) het meer open heeft.
        $settle = [System.Diagnostics.Stopwatch]::StartNew()
        while ($settle.Elapsed.TotalSeconds -lt 15 -and (@(Get-Process -Name 'RiseLaunchHelper' -ErrorAction SilentlyContinue | Where-Object { $_.Path -like ($rise + '\*') }).Count -gt 0 -or @(Get-Process -IncludeUserName -ErrorAction SilentlyContinue | Where-Object { $_.UserName -like ('*\' + $script:UserName) }).Count -gt 0)) { Start-Sleep -Milliseconds 250 }
    }
    catch { Write-Fact 'cleanupError.processes' ([string] $_.Exception.Message) }
    if ($sid) {
        # Een profiel dat net is ontladen blijft nog even in gebruik: tot 60 seconden proberen.
        try {
            $removeError = ''
            $rounds = 0
            while ($rounds -lt 30) {
                $rounds++
                try {
                    Get-CimInstance -ClassName Win32_UserProfile -Filter ("SID='" + $sid + "'") -ErrorAction SilentlyContinue | Remove-CimInstance -ErrorAction Stop
                    $removeError = ''
                    break
                }
                catch {
                    $removeError = [string] $_.Exception.Message
                    Start-Sleep -Seconds 2
                }
            }
            Write-Fact 'profile.removeRounds' $rounds
            if ($removeError) { Write-Fact 'profile.removeError' $removeError.Substring(0, [Math]::Min(160, $removeError.Length)) }
        }
        catch { Write-Fact 'cleanupError.profile' ([string] $_.Exception.Message) }
    }
    try { if (Get-LocalUser -Name $script:UserName -ErrorAction SilentlyContinue) { Remove-LocalUser -Name $script:UserName -ErrorAction Stop } }
    catch { Write-Fact 'cleanupError.user' ([string] $_.Exception.Message) }
    try {
        Write-Fact 'userGone' (-not [bool] (Get-LocalUser -Name $script:UserName -ErrorAction SilentlyContinue))
        $cimLeft = $false
        if ($sid) { $cimLeft = [bool] (Get-CimInstance -ClassName Win32_UserProfile -Filter ("SID='" + $sid + "'") -ErrorAction SilentlyContinue) }
        $dirLeft = [bool] ($profilePath -and [System.IO.Directory]::Exists($profilePath))
        Write-Fact 'profile.cimLeft' $cimLeft
        Write-Fact 'profile.dirLeft' $dirLeft
        Write-Fact 'profileGone' (-not ($cimLeft -or $dirLeft))
        Write-Time 'cleanup'
    }
    catch { Write-Fact 'finalError' ([string] $_.Exception.Message) }
    Write-OutLine 'KLAAR'
}
'@

Invoke-ImageTest -Name 'Live: de hulp-exe van de launcher start als SYSTEM echt een proces als een tijdelijke standaardgebruiker, via bestanden in een beschermde map, en ruimt alles op' -Action {
    $directory = Join-Path $env:WINDIR ('Temp\rise-live-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    try {
        $outPath = Join-Path $directory 'out.txt'
        $rise = Join-Path $directory 'RISE'
        $text = $measureTemplate.Replace('@@OUT@@', $outPath).Replace('@@RISE@@', $rise).Replace('@@MODULE@@', $moduleFile).Replace('@@SOURCE@@', $sourceFile).Replace('@@BUILDER@@', $builderFile)
        $run = Invoke-AsSystem -ScriptText $text -Directory $directory -TimeoutSeconds 480 -TaskName 'RISE LiveLauncherHelper' -LimitMinutes 12
        $facts = @{}
        foreach ($line in $run.Lines) {
            if ($line.StartsWith('METING: ')) { $line | Out-Host }
            $match = [regex]::Match($line, '^RESULT ([A-Za-z0-9.-]+)=(.*)$')
            if ($match.Success) { $facts[$match.Groups[1].Value] = $match.Groups[2].Value; ('METING: ' + $match.Groups[1].Value + ' = ' + $match.Groups[2].Value) | Out-Host }
        }
        Assert-True $run.Finished ('het meetscript kwam klaar (KLAAR): ' + (@($run.Lines | Select-Object -Last 3) -join ' | '))
        Assert-True (-not $facts.ContainsKey('error')) ('geen fout in het meetscript: ' + $(if ($facts.ContainsKey('error')) { $facts['error'] } else { '' }))
        Assert-Equal 'True' $facts['whoamiSystem'] 'de meting draait als SYSTEM'
        Assert-Equal '0' $facts['build.exitCode'] 'Build-LaunchHelper.ps1 slaagt (csc.exe van .NET Framework 4)'
        Assert-Equal 'True' $facts['build.exeExists'] 'de exe staat er'
        Assert-Equal 'True' $facts['build.selftest'] 'de zelftest van de exe slaagt'
        Assert-Equal 'True' $facts['available'] 'de route is bruikbaar'
        Assert-Equal 'helper' $facts['mode'] 'de route is de exe'
        Assert-Equal 'True' $facts['helperPath'] 'het pad van de exe volgt uit de plek van de module'

        Assert-Equal 'True' $facts['runRoot.protected'] 'de map boven de uitwisselmappen heeft geen erfelijkheid'
        Assert-Equal 'S-1-5-18,S-1-5-32-544' $facts['runRoot.sids'] 'en alleen SYSTEM en beheerders hebben toegang'

        Assert-Equal 'True' $facts['hostname.started'] 'het eerste proces start als de student'
        Assert-Equal '' $facts['hostname.stage'] 'geen mislukte stap'
        Assert-Equal '0' $facts['hostname.result'] 'hostname.exe eindigt met afsluitcode 0'
        Assert-Equal 'True' $facts['hostname.profileExists'] 'het profiel van de nieuwe gebruiker bestaat daarna (door LoadUserProfile)'
        $tokenText = [string] $facts['hostname.token']
        Assert-True ($tokenText -cmatch '\Asess=[0-9]+ il=[a-z]+ elev=(yes|no) grp=(none|[A-Z]+(\+[A-Z]+)*) psess=[0-9]+\z') ('het token van de student is beschreven: ' + $tokenText)
        Assert-True ($tokenText.Contains('elev=no')) ('een standaardgebruiker is niet verhoogd: ' + $tokenText)

        Assert-Equal '42' $facts['exit42.result'] 'de afsluitcode 42 komt terug'
        Assert-Equal 'True' $facts['whoami.isStudent'] 'het proces draait als de student (whoami)'
        Assert-Equal 'False' $facts['groups.administrators'] 'het token van de student heeft de groep Administrators niet'
        Assert-Equal 'True' $facts['groups.users'] 'maar wel de groep Users'
        Assert-Equal '42' $facts['bat.result'] 'een .bat start zonder cmd.exe op de opdrachtregel en geeft 42'

        Assert-Equal 'Running' $facts['long.stateBefore'] 'een draaiend proces is Running'
        Assert-Equal '267009' $facts['long.resultBefore'] 'met het resultaat van een taak die loopt'
        Assert-Equal '1' $facts['long.runDirs'] 'er is een uitwisselmap voor de lopende start'
        Assert-Equal 'request.txt,status.txt' $facts['long.runFiles'] 'met alleen request.txt en status.txt'
        Assert-Equal 'False' $facts['long.secretInFiles'] 'het wachtwoord staat in geen bestand'
        Assert-Equal 'Ready' $facts['long.stateAfter'] 'na Stop is het klaar'
        Assert-Equal '267014' $facts['long.resultAfter'] 'met het resultaat van een gestopte taak'
        Assert-Equal '0' $facts['long.processesLeft'] 'er is geen ping.exe van de student over'

        Assert-Equal 'False' $facts['missing.started'] 'een programma dat niet bestaat start niet'
        Assert-Equal 'create' $facts['missing.stage'] 'stap create'
        Assert-Equal '2' $facts['missing.error'] 'Win32-fout 2'
        Assert-Equal 'False' $facts['wrong.started'] 'met een verkeerd wachtwoord start niets'
        Assert-Equal 'logon' $facts['wrong.stage'] 'stap logon'
        Assert-Equal '1326' $facts['wrong.error'] 'Win32-fout 1326'
        Assert-Equal '2147943726' $facts['wrong.result'] 'het HRESULT 0x8007052E'

        Assert-Equal 'True' $facts['envSecretAbsent'] 'het wachtwoord staat niet in de omgeving van de aanroeper'
        Assert-Equal '0' $facts['helpersLeft'] 'na alle Close-aanroepen draait er geen exe meer'
        Assert-Equal '0' $facts['runDirsLeft'] 'en blijft er geen uitwisselmap over'

        Assert-Equal '0' $facts['rapid.failed'] ('korte processen achter elkaar: geen start loopt af omdat de aanroeper phase=exited mist (gestart: ' + $facts['rapid.done'] + ')')
        Assert-Equal '20' $facts['rapid.done'] 'alle twintig korte processen zijn gestart en klaar'
        Assert-True ([int] $facts['rapid.maxStartMs'] -lt 30000) ('en geen start duurde 30 seconden of langer: ' + $facts['rapid.maxStartMs'] + ' milliseconden')

        Assert-Equal 'True' $facts['orphan.started'] 'het proces van de verdwijnende aanroeper startte'
        Assert-Equal 'True' $facts['orphan.pingGone'] 'een aanroeper die verdwijnt zonder Close: de exe stopt het proces van de student'
        Assert-Equal 'True' $facts['orphan.helperGone'] 'en sluit zichzelf'

        Assert-Equal 'True' $facts['userGone'] 'de tijdelijke gebruiker is weg'
        Assert-Equal 'True' $facts['profileGone'] 'en zijn profiel'
    }
    finally {
        if (Test-Path -LiteralPath $directory) { Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Write-TestSummary
