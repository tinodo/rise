Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'LiveSystem.ps1')

# Live toets op de wegwerp-runner van GitHub, in Windows PowerShell 5.1: de launcher van de aanvalstest (RiseLaunch.psm1) start echt een proces als een echte,
# tijdelijke standaardgebruiker, vanuit SYSTEM en zonder de Taakplanner: LogonUser, LoadUserProfile en CreateProcessAsUser. Dat kan alleen als SYSTEM
# (CreateProcessAsUser vraagt SeAssignPrimaryTokenPrivilege): de meting draait als SYSTEM met een eenmalige taak, zoals Run Command op de VM. Er draait geen sysprep,
# er wordt niets afgesloten en wat de meting maakt (de gebruiker, zijn profiel, de processen) is aan het eind weg; de toets controleert dat ook.
#
# Wat hij toetst (de eisen) en meldt (METING):
#   - de C# compileert in een SYSTEM-proces en de launcher is bruikbaar (Test-RiseLauncherAvailable);
#   - het eerste proces (hostname.exe) als de student start, eindigt met afsluitcode 0 en het profiel van de nieuwe gebruiker bestaat daarna (het ontstaat door LoadUserProfile);
#   - de afsluitcode komt terug als UInt32 (cmd.exe /c exit 42 geeft 42), ook van een .bat die zonder cmd.exe op de opdrachtregel start;
#   - het proces draait echt als de student (whoami naar een bestand in zijn profiel) met een standaardtoken (niet in Administrators);
#   - een draaiend proces blijft Running en Stop-RiseStudentProcess stopt het (resultaat 267014);
#   - een programma dat niet bestaat geeft stap create met Win32-fout 2, een verkeerd wachtwoord stap logon met fout 1326, en beide zijn geen uitzondering;
#   - de handvatten zijn na Close allemaal dicht (OpenHandles 0) en de gebruiker en zijn profiel zijn na het opruimen weg.
# Niet gemeten op de runner (Windows Server 2025): wat dit op een Azure-VM met Windows 11 en de lockdown van het image doet. Welk aanmeldtype werkt voor een standaardgebruiker
# (BATCH of INTERACTIVE) staat als METING in de uitvoer; de toets eist alleen dat een van beide werkt.
$moduleFile = Join-Path (Get-ImageRoot) 'payload\scripts\lib\RiseLaunch.psm1'
$liveTestFile = $PSCommandPath

# Het meetscript voor SYSTEM. Elke stap schrijft RESULT <sleutel>=<waarde> en METING-regels; het eindigt altijd met KLAAR, ook na een fout.
$measureTemplate = @'
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$out = '@@OUT@@'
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
# Een proces starten, wachten tot het klaar is en alles vastleggen onder de naam van de stap.
function Invoke-Step {
    param([string] $Step, [string] $Program, [string] $Arguments = '')
    $summary = Start-RiseStudentProcess -Name $Step -Program $Program -Arguments $Arguments -User $script:UserName -Password $script:Secret
    Write-Fact ($Step + '.started') $summary.Started
    Write-Fact ($Step + '.stage') $summary.Stage
    Write-Fact ($Step + '.error') $summary.Error
    Write-Fact ($Step + '.logonType') $summary.LogonType
    Write-Fact ($Step + '.token') $summary.TokenInfo
    Write-Meting ($Step + ': ' + $summary.Note)
    Write-Meting ($Step + ' token: ' + $summary.TokenInfo)
    $info = Wait-Ready -Name $Step
    Write-Fact ($Step + '.state') $info.State
    $result = 'null'
    if ($null -ne $info.LastResult) { $result = [string] $info.LastResult }
    Write-Fact ($Step + '.result') $result
    [void] (Close-RiseStudentProcess -Name $Step)
    return $info
}
$script:UserName = 'rise-liv-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
$script:Secret = New-Secret
$sid = $null
$profilePath = $null
try {
    $version = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
    Write-Meting ('windows ' + [string] $version.CurrentBuildNumber + '.' + [string] $version.UBR + ' ' + [string] $version.ProductName)
    Write-Fact 'whoamiSystem' ([System.Security.Principal.WindowsIdentity]::GetCurrent().IsSystem)
    Import-Module -Name '@@MODULE@@' -Force -DisableNameChecking
    $check = Test-RiseLauncherAvailable
    Write-Fact 'available' $check.Available
    Write-Meting ('launcher: ' + $check.Detail)
    if (-not $check.Available) { throw 'launcher-unavailable' }
    Write-Fact 'openHandles.start' ([RiseStudentLaunch]::OpenHandles)

    [void] (New-LocalUser -Name $script:UserName -Password (ConvertTo-SecureString -String $script:Secret -AsPlainText -Force) -AccountNeverExpires -PasswordNeverExpires -UserMayNotChangePassword -Description 'RISE live test (tijdelijk)')
    Add-LocalGroupMember -SID 'S-1-5-32-545' -Member $script:UserName
    $sid = (Get-LocalUser -Name $script:UserName).SID.Value
    Write-Fact 'profileBefore' ([bool] (Get-CimInstance -ClassName Win32_UserProfile -Filter ("SID='" + $sid + "'") -ErrorAction SilentlyContinue))
    $system32 = Join-Path $env:SystemRoot 'System32'

    # 1. Het eerste proces: daardoor ontstaat het profiel.
    $info = Invoke-Step -Step 'hostname' -Program (Join-Path $system32 'hostname.exe')
    $userProfile = Get-CimInstance -ClassName Win32_UserProfile -Filter ("SID='" + $sid + "'") -ErrorAction SilentlyContinue
    Write-Fact 'hostname.profileExists' ($null -ne $userProfile)
    if ($null -ne $userProfile) {
        $profilePath = [string] $userProfile.LocalPath
        Write-Fact 'hostname.profileDirectory' ([System.IO.Directory]::Exists($profilePath))
        Write-Fact 'hostname.profileLoadedAfterClose' ([bool] $userProfile.Loaded)
    }
    if (-not $profilePath) { throw 'profile-missing' }

    # 2. De afsluitcode komt terug.
    $info = Invoke-Step -Step 'exit42' -Program (Join-Path $system32 'cmd.exe') -Arguments '/c exit 42'

    # 3. Het proces draait echt als de student: whoami naar een bestand in zijn profiel (cmd.exe voor de omleiding).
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
        Write-Fact 'groups.batch' ($groups.Contains('NT AUTHORITY\BATCH'))
        Write-Fact 'groups.interactive' ($groups.Contains('NT AUTHORITY\INTERACTIVE'))
        Write-Fact 'groups.users' ([regex]::IsMatch($groups, 'BUILTIN\\Users\s+Alias'))
    }
    else { Write-Fact 'groups.file' 'ontbreekt' }
    $privFile = Join-Path $profilePath 'priv.txt'
    $info = Invoke-Step -Step 'privileges' -Program (Join-Path $system32 'cmd.exe') -Arguments ('/c whoami /priv > ' + $privFile)
    if ([System.IO.File]::Exists($privFile)) {
        $names = @([regex]::Matches([System.IO.File]::ReadAllText($privFile), 'Se[A-Za-z]+Privilege') | ForEach-Object { $_.Value } | Select-Object -Unique)
        Write-Meting ('rechten van het token van de student: ' + ($names -join ' '))
        Write-Fact 'privileges.count' $names.Count
        Write-Fact 'privileges.shutdown' ($names -contains 'SeShutdownPrivilege')
    }

    # 4. Een .bat start zonder cmd.exe op de opdrachtregel (Windows start cmd.exe zelf).
    $batFile = Join-Path $profilePath 'rise.bat'
    [System.IO.File]::WriteAllText($batFile, "@echo off`r`nexit /b 42`r`n", [System.Text.Encoding]::ASCII)
    $info = Invoke-Step -Step 'bat' -Program $batFile

    # 5. Een draaiend proces: Running, dan stoppen met Stop-RiseStudentProcess.
    $summary = Start-RiseStudentProcess -Name 'long' -Program (Join-Path $system32 'ping.exe') -Arguments '-n 60 127.0.0.1' -User $script:UserName -Password $script:Secret
    Write-Meting ('long: ' + $summary.Note)
    Start-Sleep -Seconds 1
    $info = Get-RiseStudentProcessInfo -Name 'long'
    Write-Fact 'long.stateBefore' $info.State
    Write-Fact 'long.resultBefore' $info.LastResult
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    Stop-RiseStudentProcess -Name 'long'
    $info = Wait-Ready -Name 'long' -Seconds 10
    Write-Fact 'long.stopSeconds' ([int] [Math]::Ceiling($watch.Elapsed.TotalSeconds))
    Write-Fact 'long.stateAfter' $info.State
    Write-Fact 'long.resultAfter' $info.LastResult
    $left = @(Get-Process -Name 'ping' -IncludeUserName -ErrorAction SilentlyContinue | Where-Object { $_.UserName -like ('*\' + $script:UserName) })
    Write-Fact 'long.processesLeft' $left.Count
    [void] (Close-RiseStudentProcess -Name 'long')

    # 6. Een programma dat niet bestaat: stap create, fout 2, geen uitzondering.
    $info = Invoke-Step -Step 'missing' -Program (Join-Path $system32 'rise-bestaat-niet.exe')

    # 6b. Alleen een METING, geen eis: wat geeft robocopy als de student een bestand in C:\Windows\Tasks en C:\Windows\Temp neerzet? De aanvalstest zette zo eerst win-tasks en win-temp neer en kreeg op de runner voor
    # win-tasks afsluitcode 0 zonder bestand. Nu zet SYSTEM die bestanden neer (Plant) en meten de informatieve controles inf-write-tasks en inf-write-temp met xcopy.exe (dat de doelmap niet hoeft te lezen) of de student er kan schrijven:
    # daarom meet deze toets beide, robocopy en xcopy.
    try {
        $robocopy = Join-Path $system32 'robocopy.exe'
        $xcopy = Join-Path $system32 'xcopy.exe'
        [System.IO.File]::WriteAllText((Join-Path $profilePath 'rise-live-sample.txt'), 'rise', [System.Text.Encoding]::ASCII)
        Copy-Item -LiteralPath (Join-Path $system32 'hostname.exe') -Destination (Join-Path $profilePath 'rise-live-sample.exe') -Force
        foreach ($folder in 'Tasks', 'Temp') {
            $target = Join-Path $env:SystemRoot $folder
            foreach ($name in 'rise-live-sample.txt', 'rise-live-sample.exe') {
                $step = 'robocopy-' + $folder.ToLowerInvariant() + '-' + $name.Substring($name.LastIndexOf('.') + 1)
                $null = Invoke-Step -Step $step -Program $robocopy -Arguments ('"' + $profilePath + '" "' + $target + '" ' + $name + ' /R:0 /W:0 /NJH /NJS /NP')
                $arrived = [System.IO.File]::Exists((Join-Path $target $name))
                Write-Fact ($step + '.fileExists') $arrived
                if ($arrived) { Remove-Item -LiteralPath (Join-Path $target $name) -Force -ErrorAction SilentlyContinue }
            }
            $step = 'xcopy-' + $folder.ToLowerInvariant() + '-txt'
            $null = Invoke-Step -Step $step -Program $xcopy -Arguments ('"' + (Join-Path $profilePath 'rise-live-sample.txt') + '" "' + $target + '\" /Y /Q /R')
            $arrived = [System.IO.File]::Exists((Join-Path $target 'rise-live-sample.txt'))
            Write-Fact ($step + '.fileExists') $arrived
            if ($arrived) { Remove-Item -LiteralPath (Join-Path $target 'rise-live-sample.txt') -Force -ErrorAction SilentlyContinue }
            $acl = (@(& (Join-Path $system32 'icacls.exe') $target 2>&1 | ForEach-Object { [string] $_ }) -join ' | ')
            Write-Meting ('icacls ' + $target + ': ' + $acl)
        }
    }
    catch { Write-Meting ('de meting van robocopy en xcopy mislukte: ' + [string] $_.Exception.Message) }

    # 7. Een verkeerd wachtwoord: stap logon, fout 1326 (en geen terugval naar een ander aanmeldtype).
    $summary = Start-RiseStudentProcess -Name 'wrong' -Program (Join-Path $system32 'hostname.exe') -User $script:UserName -Password 'Verkeerd-Wachtwoord-1!'
    Write-Fact 'wrong.started' $summary.Started
    Write-Fact 'wrong.stage' $summary.Stage
    Write-Fact 'wrong.error' $summary.Error
    Write-Fact 'wrong.result' (Get-RiseStudentProcessInfo -Name 'wrong').LastResult
    Write-Meting ('wrong: ' + $summary.Note)
    [void] (Close-RiseStudentProcess -Name 'wrong')
    Write-Fact 'openHandles.end' ([RiseStudentLaunch]::OpenHandles)
}
catch {
    Write-Fact 'error' ([string] $_.Exception.Message)
}
finally {
    # Opruimen: processen van de gebruiker, het profiel (een profiel dat net is ontladen kan nog even in gebruik zijn), de gebruiker.
    try {
        foreach ($process in @(Get-Process -IncludeUserName -ErrorAction SilentlyContinue | Where-Object { $_.UserName -like ('*\' + $script:UserName) })) {
            try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { $null = $_ }
        }
        if ($sid) {
            for ($round = 1; $round -le 3; $round++) {
                try {
                    Get-CimInstance -ClassName Win32_UserProfile -Filter ("SID='" + $sid + "'") -ErrorAction SilentlyContinue | Remove-CimInstance -ErrorAction Stop
                    break
                }
                catch { Start-Sleep -Seconds 2 }
            }
        }
        if (Get-LocalUser -Name $script:UserName -ErrorAction SilentlyContinue) { Remove-LocalUser -Name $script:UserName -ErrorAction Stop }
    }
    catch { Write-Fact 'cleanupError' ([string] $_.Exception.Message) }
    try {
        Write-Fact 'userGone' (-not [bool] (Get-LocalUser -Name $script:UserName -ErrorAction SilentlyContinue))
        $profileLeft = $false
        if ($sid) { $profileLeft = [bool] (Get-CimInstance -ClassName Win32_UserProfile -Filter ("SID='" + $sid + "'") -ErrorAction SilentlyContinue) }
        if ($profilePath -and [System.IO.Directory]::Exists($profilePath)) { $profileLeft = $true }
        Write-Fact 'profileGone' (-not $profileLeft)
        if ('RiseStudentLaunch' -as [type]) { Write-Fact 'openHandles.cleanup' ([RiseStudentLaunch]::OpenHandles) }
    }
    catch { Write-Fact 'finalError' ([string] $_.Exception.Message) }
    Write-OutLine 'KLAAR'
}
'@

$workspace = $null
try {
    Invoke-ImageTest -Name 'Live: de launcher start als SYSTEM echt een proces als een tijdelijke standaardgebruiker, zonder Taakplanner, en ruimt alles op' -Action {
        $directory = Join-Path $env:WINDIR ('Temp\rise-live-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        try {
            $outPath = Join-Path $directory 'out.txt'
            $text = $measureTemplate.Replace('@@OUT@@', $outPath).Replace('@@MODULE@@', $moduleFile)
            $run = Invoke-AsSystem -ScriptText $text -Directory $directory -TimeoutSeconds 360 -TaskName 'RISE LiveLauncher'
            $facts = @{}
            foreach ($line in $run.Lines) {
                if ($line.StartsWith('METING: ')) { $line | Out-Host }
                $match = [regex]::Match($line, '^RESULT ([A-Za-z0-9.-]+)=(.*)$')
                if ($match.Success) { $facts[$match.Groups[1].Value] = $match.Groups[2].Value; ('METING: ' + $match.Groups[1].Value + ' = ' + $match.Groups[2].Value) | Out-Host }
            }
            Assert-True $run.Finished ('het meetscript kwam klaar (KLAAR): ' + (@($run.Lines | Select-Object -Last 3) -join ' | '))
            Assert-True (-not $facts.ContainsKey('error')) ('geen fout in het meetscript: ' + $(if ($facts.ContainsKey('error')) { $facts['error'] } else { '' }))
            Assert-Equal 'True' $facts['whoamiSystem'] 'de meting draait als SYSTEM'
            Assert-Equal 'True' $facts['available'] 'de C# compileert en de launcher is bruikbaar'
            Assert-Equal '0' $facts['openHandles.start'] 'geen open handvatten bij het begin'
            Assert-Equal 'False' $facts['profileBefore'] 'de nieuwe gebruiker heeft nog geen profiel'

            Assert-Equal 'True' $facts['hostname.started'] 'het eerste proces start als de student'
            Assert-Equal '' $facts['hostname.stage'] 'geen mislukte stap'
            Assert-Equal 'Ready' $facts['hostname.state'] 'en het eindigt'
            Assert-Equal '0' $facts['hostname.result'] 'hostname.exe eindigt met afsluitcode 0'
            Assert-Equal 'True' $facts['hostname.profileExists'] 'het profiel van de nieuwe gebruiker bestaat daarna (door LoadUserProfile)'
            Assert-Equal 'True' $facts['hostname.profileDirectory'] 'met zijn map'

            # Het token van de student (RiseStudentLaunch.DescribeToken): sessie, integriteit, verhoogd en de groepen INTERACTIVE, BATCH, SERVICE, LOCAL en NETWORK. De eis: het is beschreven,
            # een standaardgebruiker is niet verhoogd, en de groep past bij het aanmeldtype dat werkte (INTERACTIVE heeft INTERACTIVE en niet BATCH; BATCH heeft BATCH). De rest is een METING.
            $tokenText = [string] $facts['hostname.token']
            Assert-True ($tokenText -cmatch '\Asess=[0-9]+ il=[a-z]+ elev=(yes|no) grp=(none|[A-Z]+(\+[A-Z]+)*) psess=[0-9]+\z') ('het token van de student is beschreven: ' + $tokenText)
            Assert-True ($tokenText.Contains('elev=no')) ('een standaardgebruiker is niet verhoogd: ' + $tokenText)
            $logonType = [string] $facts['hostname.logonType']
            if ($logonType -ceq 'INTERACTIVE') { Assert-True ($tokenText.Contains('INTERACTIVE') -and -not $tokenText.Contains('BATCH')) ('een INTERACTIVE-aanmelding geeft een token met INTERACTIVE en zonder BATCH: ' + $tokenText) }
            elseif ($logonType -ceq 'BATCH') { Assert-True ($tokenText.Contains('BATCH')) ('een BATCH-aanmelding geeft een token met BATCH: ' + $tokenText) }
            else { throw ('onbekend aanmeldtype: ' + $logonType) }

            Assert-Equal '42' $facts['exit42.result'] 'de afsluitcode 42 komt terug'
            Assert-Equal 'True' $facts['whoami.isStudent'] 'het proces draait als de student (whoami)'
            Assert-Equal 'False' $facts['groups.administrators'] 'het token van de student heeft de groep Administrators niet'
            Assert-Equal 'True' $facts['groups.users'] 'maar wel de groep Users'
            Assert-Equal '42' $facts['bat.result'] 'een .bat start zonder cmd.exe op de opdrachtregel en geeft 42'

            Assert-Equal 'Running' $facts['long.stateBefore'] 'een draaiend proces is Running'
            Assert-Equal '267009' $facts['long.resultBefore'] 'met het resultaat van een taak die loopt'
            Assert-Equal 'Ready' $facts['long.stateAfter'] 'na Stop is het klaar'
            Assert-Equal '267014' $facts['long.resultAfter'] 'met het resultaat van een gestopte taak'
            Assert-Equal '0' $facts['long.processesLeft'] 'er is geen ping.exe van de student over'

            Assert-Equal 'False' $facts['missing.started'] 'een programma dat niet bestaat start niet'
            Assert-Equal 'create' $facts['missing.stage'] 'stap create'
            Assert-Equal '2' $facts['missing.error'] 'Win32-fout 2'
            Assert-Equal '2147942402' $facts['missing.result'] 'het HRESULT 0x80070002'
            Assert-Equal 'False' $facts['wrong.started'] 'met een verkeerd wachtwoord start niets'
            Assert-Equal 'logon' $facts['wrong.stage'] 'stap logon'
            Assert-Equal '1326' $facts['wrong.error'] 'Win32-fout 1326'
            Assert-Equal '2147943726' $facts['wrong.result'] 'het HRESULT 0x8007052E'

            Assert-Equal '0' $facts['openHandles.end'] 'alle handvatten zijn na Close dicht'
            Assert-Equal 'True' $facts['userGone'] 'de tijdelijke gebruiker is weg'
            Assert-Equal 'True' $facts['profileGone'] 'en zijn profiel'
            Assert-Equal '0' $facts['openHandles.cleanup'] 'ook na het opruimen zijn er geen open handvatten'
        }
        finally {
            if (Test-Path -LiteralPath $directory) { Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
}
finally {
    if ($workspace) { Remove-TestWorkspace -Path $workspace }
}

Write-TestSummary
