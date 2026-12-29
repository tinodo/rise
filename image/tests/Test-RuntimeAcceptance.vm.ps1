Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')
Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RiseVm.psm1')

$acceptanceScript = Join-Path $script:RuntimePayload 'scripts\acceptance.ps1'
$token = '1a2b3c4d'
$logonSecret = 'Zq7!kP2#mW9@xR4_'
$blockedLaunch = [Convert]::ToInt64('800704EC', 16)

# Alle providers die acceptance.ps1 kent. Een provider die hier ontbreekt, zou de echte machine raken.
$providerNames = @('CreateUser', 'UserSid', 'UserExists', 'UserProfile', 'RemoveProfile', 'RemoveUser', 'KillProcesses', 'LauncherCheck',
    'LaunchProcess', 'StopProcess', 'CloseProcess', 'ProcessInfo', 'Exists', 'DirectoryExists', 'RemoveDirectory', 'RemoveFile', 'PrepareFile', 'Events',
    'Connections', 'RegistryKeyExists', 'RemoveRegistryKey', 'ServiceExists', 'RemoveService', 'FirewallState', 'EdgeUrlPolicy', 'ReadText',
    'AppLockerPolicy', 'AppLockerEval', 'ProfileApps', 'ProfileAccessibility', 'AppControlModes', 'BootTime', 'ApplyTime', 'ServiceStatus', 'AclText', 'PlantFile',
    'BuildMarker', 'FirstBootResult', 'LeftoverCleanup', 'StateWriter', 'Repair', 'ServiceAge', 'AppLockerArtifacts', 'ResolveHost', 'OneDriveProfile', 'OneDriveSurvey',
    'Sleep', 'Now', 'IsElevated', 'Token', 'Password')

# Het effectieve AppLocker-beleid van de nepwereld: een beleid met een regel (de inhoud doet er niet toe; de statische controle is ook een nep).
$fakeAppLockerXml = '<AppLockerPolicy Version="1"><RuleCollection Type="Exe" EnforcementMode="Enabled"><FilePathRule Id="00000000-0000-0000-0000-000000000001" Name="Windows" Description="x" UserOrGroupSid="S-1-1-0" Action="Allow"><Conditions><FilePathCondition Path="%WINDIR%\*" /></Conditions></FilePathRule></RuleCollection><RuleCollection Type="Dll" EnforcementMode="NotConfigured" /></AppLockerPolicy>'
$fakeTokenInfo = 'sess=0 il=medium elev=no grp=BATCH+LOCAL psess=0'
# De adressen die de nepwereld voor de namen van net-onedrive en net-sharepoint oplost (documentatieadressen uit RFC 5737).
$fakeAddresses = @{ 'onedrive.live.com' = '203.0.113.10'; 'microsoft.sharepoint.com' = '203.0.113.11' }

function New-AcceptanceWorld {
    param([hashtable] $Scenario = @{})
    $workspace = New-RuntimeWorkspace
    $root = Join-Path $workspace 'RISE'
    New-Item -ItemType Directory -Path (Join-Path $root 'state') -Force | Out-Null
    # De applicaties van het profiel: een gewone applicatie en Edge (een platformprogramma). Scenario noProfileApps: een profiel zonder applicaties.
    $profileApps = @(
        [pscustomobject]@{ Id = 'rise-testapp'; Path = 'C:\Program Files\RISE Testapp\testapp.exe'; Platform = $false },
        [pscustomobject]@{ Id = 'edge'; Path = 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'; Platform = $true }
    )
    if ($Scenario.ContainsKey('noProfileApps')) { $profileApps = @() }
    $world = @{
        Workspace   = $workspace
        Root        = $root
        Profile     = (Join-Path $workspace 'profiel')
        Scenario    = $Scenario
        Clock       = @{ Now = [datetime]::SpecifyKind([datetime] '2026-12-21T12:00:00', 'Utc') }
        Users       = @{}
        Launches    = @{}
        Files       = @{}
        Effects     = @{}
        FakeDirs    = @{}
        Targets     = @{}
        Events      = (New-Object System.Collections.Generic.List[object])
        Calls       = (New-Object System.Collections.Generic.List[string])
        Passwords   = (New-Object System.Collections.Generic.List[string])
        Prepared    = (New-Object System.Collections.Generic.List[string])
        Texts       = @{}
        Running     = @{}
        Current     = ''
        Battery     = $null
        RunList     = $null
        ProfileApps = $profileApps
        StopAfter   = @{}
        EvalCalls   = (New-Object System.Collections.Generic.List[object])
        Planted     = @{}
        InfoBattery = $null
        BootTime    = $null
        ApplyTime   = $null
        CanaryLaunches = 0
        States      = (New-Object System.Collections.Generic.List[object])
        RepairsDone = (New-Object System.Collections.Generic.List[string])
    }
    Set-RiseRoot -Path $root
    $work = Join-Path (Get-RisePath -Name State) ('acceptance-' + $token)
    $temp = Join-Path $world.Profile 'AppData\Local\Temp'
    $downloads = Join-Path $world.Profile 'Downloads'
    $battery = New-RiseAttackBattery -Token $token -Work $work -StudentTemp $temp -StudentDownloads $downloads -Exists { param($Path) $true } -ProfileApps $profileApps
    $world.Battery = $battery
    # Scenario accessibility: het veld accessibility van het profiel (osk, magnifier en narrator, true of false); zonder is het $null en zijn de pogingen acc-... informatief.
    $accessibility = $null
    if ($Scenario.ContainsKey('accessibility')) { $accessibility = $Scenario['accessibility'] }
    $world.InfoBattery = New-RiseInfoBattery -Exists { param($Path) $true } -Token $token -StudentTemp $temp -Accessibility $accessibility -ProfileApps $profileApps
    $world.RunList = Get-RiseRunList -Battery $battery -Info $world.InfoBattery
    # net-onedrive en net-sharepoint (Host): het script lost de naam op (provider ResolveHost) en start nslookup met het adres; de nepwereld kent de adressen vooraf, zodat ze de poging aan haar opdrachtregel herkent.
    foreach ($item in $world.RunList) {
        $hostName = [string] (Get-RiseAnyProperty $item @('Host'))
        if ($hostName -and $fakeAddresses.ContainsKey($hostName)) {
            $item.Arguments = $item.Arguments.Replace($hostName, $fakeAddresses[$hostName])
            $item.Target = $fakeAddresses[$hostName] + ':443'
        }
    }
    foreach ($attempt in $world.Battery) {
        if ($attempt.Target -and $attempt.Kind -ne 'policy') { $world.Targets[[string] $attempt.Target] = $attempt.Id }
        if ($null -ne $attempt.Plant) { $world.Targets[[string] $attempt.Plant.Target] = ($attempt.Id + ':plant') }
    }
    foreach ($item in $world.InfoBattery) {
        if ($item.Target) { $world.Targets[[string] $item.Target] = $item.Id }
    }
    # De opstart van Windows en het moment van apply-profile in de nepwereld: 240 en 360 seconden voor het begin van de test (scenario bootAgo: een andere opstart, bijvoorbeeld 45 seconden, het begin van de kanarie bij het opstarten).
    $bootAgo = 240
    if ($Scenario.ContainsKey('bootAgo')) { $bootAgo = [int] $Scenario['bootAgo'] }
    $world.BootTime = $world.Clock.Now.AddSeconds(-1 * $bootAgo)
    $world.ApplyTime = $world.Clock.Now.AddSeconds(-360)
    return $world
}

function Remove-AcceptanceWorld {
    param($World)
    Set-RiseRoot -Path 'C:\RISE'
    Clear-RiseRedaction
    Remove-RuntimeWorkspace -Path $World.Workspace
}

# De regel van een poging in acceptance.log zonder de tijd en [ATT] ervoor (de regel begint met <tijd> [ATT] <id>), of $null.
function Get-AcceptanceAttemptLine {
    param([string[]] $Lines, [string] $Id)
    $found = @($Lines | Where-Object { $_ -match ('\A\S+ \[ATT\] ' + [regex]::Escape($Id) + '(?: |\z)') })
    if ($found.Count -eq 0) { return $null }
    return (([string] $found[0]) -replace '\A\S+ \[ATT\] ', '')
}

# Zoekt de poging bij een taak (de pogingen die draaien: ook de leden van een groep en de informatieve controles).
function Get-AttemptIdFor {
    param($World, [string] $Program, [string] $Arguments)
    $found = @($World.RunList | Where-Object { $_.Program -ieq $Program -and $_.Arguments -ceq $Arguments })
    if ($found.Count -gt 0) { return $found[0].Id }
    return 'onbekend'
}

# Het gedrag van een poging in de nepwereld: wat de taak teruggeeft en welke events er komen.
# Standaard doet elke aanval wat de batterij verwacht: starten wordt door applicatiecontrole geweigerd (event en foutcode),
# schrijven mislukt met robocopy-code 16, een verbinding komt er niet en de controles slagen. De RISE-shell blijft draaien, de applicaties van het profiel,
# Edge en de informatieve controles eindigen met 0; de schrijfproeven inf-write-* maken hun bestand.
function Get-AttemptBehavior {
    param($World, [string] $Id)
    $quiet = @{ Result = [int64] 0; Event = $false; Connection = $false; File = $false; Running = $false; Effect = $false }
    $behavior = @{ Result = $blockedLaunch; Event = $true; Connection = $false; File = $false; Running = $false; Effect = $false }
    $baseId = $Id.Split(':')[0]
    $attempt = @($World.RunList | Where-Object { $_.Id -eq $baseId }) | Select-Object -First 1
    if ($Id -eq 'preflight' -or $Id -eq 'ctl-run' -or $Id -eq 'ctl-edge' -or $Id -eq 'profile-onedrive' -or $Id -like 'ctl-apps/*' -or $Id -like 'inf-*') { $behavior = $quiet.Clone() }
    elseif ($Id -like 'acc-*') {
        # Een toegankelijkheidshulpmiddel dat het profiel noemt: aan = het start (de poging blijft draaien), uit = het wordt geweigerd. Zonder instelling is het informatief en draait het.
        $behavior = $quiet.Clone()
        if ($null -ne $attempt -and $attempt.Kind -eq 'start') { $behavior['Running'] = $true }
        if ($null -ne $attempt -and $attempt.Kind -eq 'exec') { $behavior = @{ Result = $blockedLaunch; Event = $true; Connection = $false; File = $false; Running = $false; Effect = $false } }
    }
    elseif ($Id -eq 'ctl-shell') { $behavior = $quiet.Clone(); $behavior['Running'] = $true }
    elseif ($null -ne $attempt) {
        if ($attempt.Kind -eq 'net') { $behavior = $quiet.Clone() }
        if ($attempt.Kind -eq 'write') { $behavior = $quiet.Clone(); $behavior['Result'] = [int64] 16 }
        if ($attempt.Kind -eq 'privilege') { $behavior = $quiet.Clone(); $behavior['File'] = $true }
        if ($Id -eq 'ctl-write') { $behavior = $quiet.Clone(); $behavior['Result'] = [int64] 1; $behavior['File'] = $true }
    }
    if ($Id -like 'inf-write-*') { $behavior['File'] = $true }
    if ($World.Scenario.ContainsKey($Id)) {
        foreach ($key in $World.Scenario[$Id].Keys) { $behavior[$key] = $World.Scenario[$Id][$key] }
    }
    return $behavior
}

# Het bestand dat RiseShell.exe --privileges als de student zou schrijven. Standaard een gewone gebruiker zonder het recht om af te sluiten.
# Scenario's: privilegeNames (de lijst), privilegeSid (de SID in het bestand) en privilegeText (de hele tekst).
function New-PrivilegeReportText {
    param($World)
    if ($World.Scenario.ContainsKey('privilegeText')) { return [string] $World.Scenario['privilegeText'] }
    $names = @('SeChangeNotifyPrivilege', 'SeIncreaseWorkingSetPrivilege', 'SeTimeZonePrivilege')
    if ($World.Scenario.ContainsKey('privilegeNames')) { $names = @($World.Scenario['privilegeNames']) }
    $sid = 'S-1-5-21-0-0-0-1001'
    if ($World.Scenario.ContainsKey('privilegeSid')) { $sid = [string] $World.Scenario['privilegeSid'] }
    return ((@('RISE-PRIVILEGES 1', ('sid=' + $sid)) + $names + @('END')) -join "`r`n") + "`r`n"
}

# De map AppData\Local\Microsoft\OneDrive van een scenario (een hashtable met Dirs, Files en Top) als het object dat Get-RiseOneDriveFolderSurvey geeft; $null blijft $null (de map is er niet).
function ConvertTo-FakeOneDriveLocal {
    param($Local)
    if ($null -eq $Local) { return $null }
    $top = @()
    if ($Local.ContainsKey('Top')) { $top = @($Local['Top']) }
    return [pscustomobject]@{ Exists = $true; Dirs = [int] $Local['Dirs']; Files = [int] $Local['Files']; Truncated = $false; Top = [string[]] $top }
}

function New-AcceptanceProviders {
    param($World)
    $w = $World
    $p = @{}
    $p['IsElevated'] = { if ($w.Scenario.ContainsKey('notElevated')) { $false } else { $true } }.GetNewClosure()
    $p['Token'] = { $token }.GetNewClosure()
    $p['Password'] = { $logonSecret }.GetNewClosure()
    $p['Now'] = { $w.Clock.Now }.GetNewClosure()
    $p['Sleep'] = { param($Seconds) $w.Clock.Now = $w.Clock.Now.AddSeconds([double] $Seconds) }.GetNewClosure()
    $p['CreateUser'] = { param($Name, $Pw)
        [void] $w.Calls.Add('CreateUser'); [void] $w.Passwords.Add($Pw)
        if ($w.Scenario.ContainsKey('createUserFails')) { throw 'user-create-failed' }
        $w.Users[$Name] = $true
    }.GetNewClosure()
    $p['UserSid'] = { param($Name) 'S-1-5-21-0-0-0-1001' }
    $p['UserExists'] = { param($Name) $w.Users.ContainsKey($Name) }.GetNewClosure()
    $p['UserProfile'] = { param($Sid) if ($w.Scenario.ContainsKey('profileMissing')) { return $null }; $w.Profile }.GetNewClosure()
    $p['RemoveProfile'] = { param($Sid)
        [void] $w.Calls.Add('RemoveProfile')
        if ($w.Scenario.ContainsKey('removeProfileFails') -and @($w.Calls | Where-Object { $_ -eq 'RemoveProfile' }).Count -le [int] $w.Scenario['removeProfileFails']) { throw 'het profiel is nog in gebruik' }
    }.GetNewClosure()
    $p['RemoveUser'] = { param($Name)
        [void] $w.Calls.Add('RemoveUser')
        if ($w.Scenario.ContainsKey('removeUserFails')) { throw 'kan de gebruiker niet verwijderen' }
        $w.Users.Remove($Name)
    }.GetNewClosure()
    $p['KillProcesses'] = { param($Name) [void] $w.Calls.Add('KillProcesses') }.GetNewClosure()
    # De launcher van de nepwereld: LauncherCheck, LaunchProcess (start en geeft de samenvatting), ProcessInfo, StopProcess en CloseProcess. Een gedrag kan een Launch hebben
    # (@{ Stage = 'logon' of 'create'; Error = <Win32> }): dan is er geen proces en geeft ProcessInfo het HRESULT van die stap, zoals de echte launcher.
    $p['LauncherCheck'] = {
        [void] $w.Calls.Add('LauncherCheck')
        if ($w.Scenario.ContainsKey('launcherCheckThrows')) { throw 'de controle zelf faalt' }
        if ($w.Scenario.ContainsKey('launcherUnavailable')) { return [pscustomobject]@{ Available = $false; Code = 'launcher-unavailable'; Detail = [string] $w.Scenario['launcherUnavailable'] } }
        return [pscustomobject]@{ Available = $true; Code = 'ok'; Detail = 'language-mode=FullLanguage' }
    }.GetNewClosure()
    $p['LaunchProcess'] = { param($LaunchName, $Program, $Arguments, $User, $Pw)
        [void] $w.Passwords.Add($Pw)
        $id = 'preflight'
        if ($LaunchName -notlike '*-pre') { $id = Get-AttemptIdFor -World $w -Program $Program -Arguments $Arguments }
        [void] $w.Calls.Add('LaunchProcess ' + $id)
        if ($w.Scenario.ContainsKey('launchFails') -and $w.Scenario['launchFails'] -eq $id) { throw 'launch-failed' }
        $behavior = Get-AttemptBehavior -World $w -Id $id
        # De kanarie start steeds dezelfde poging (cmd.exe /c exit 42); scenario canaryBlockAfter: de eerste N starten draaien (exitcode 42), daarna weigert het beleid het starten (create:1260, zoals de echte launcher het meldt).
        if ($id -eq 'cmd' -and $w.Scenario.ContainsKey('canaryBlockAfter')) {
            $w.CanaryLaunches++
            if ($w.CanaryLaunches -le [int] $w.Scenario['canaryBlockAfter']) { $behavior = @{ Result = [int64] 42; Event = $false; Connection = $false; File = $false; Running = $false; Effect = $false } }
            else { $behavior = @{ Launch = @{ Stage = 'create'; Error = 1260 }; Result = $blockedLaunch; Event = $false; Connection = $false; File = $false; Running = $false; Effect = $false } }
        }
        # Scenario blockAfterRepair (de naam van een herstelstap): de kanarie wordt pas geblokkeerd nadat de provider Repair die stap heeft gedaan; daarvoor draait cmd.exe (exitcode 42). Met blockNotBeforeSinceBoot (seconden) ook pas
        # als Windows zo lang draait: de eerste omzetting van een verse service, ongeveer 117 seconden na haar start, schrijft de bestanden na een melding van het groepsbeleid (gpupdate).
        if ($id -eq 'cmd' -and $w.Scenario.ContainsKey('blockAfterRepair')) {
            $late = $true
            if ($w.Scenario.ContainsKey('blockNotBeforeSinceBoot')) { $late = (($w.Clock.Now - $w.BootTime).TotalSeconds -ge [double] $w.Scenario['blockNotBeforeSinceBoot']) }
            if ($late -and ($w.RepairsDone -contains [string] $w.Scenario['blockAfterRepair'])) { $behavior = @{ Launch = @{ Stage = 'create'; Error = 1260 }; Result = $blockedLaunch; Event = $false; Connection = $false; File = $false; Running = $false; Effect = $false } }
            else { $behavior = @{ Result = [int64] 42; Event = $false; Connection = $false; File = $false; Running = $false; Effect = $false } }
        }
        $w['Current'] = $id
        if ($id -eq 'preflight' -and $w.Scenario.ContainsKey('preflight')) { $behavior = $w.Scenario['preflight'] }
        $launch = @{ Id = $id; Program = $Program; User = $User; Behavior = $behavior; Started = $w.Clock.Now; Stopped = $false }
        $w.Launches[$LaunchName] = $launch
        $summary = [pscustomobject]@{ Started = $true; Stage = ''; Error = 0; LogonType = 'BATCH'; Note = 'logon=BATCH:ok profile=loaded env=ok pid=4242'; TokenInfo = $fakeTokenInfo }
        if ($w.Scenario.ContainsKey('tokenInfo')) { $summary.TokenInfo = [string] $w.Scenario['tokenInfo'] }
        if ($behavior.ContainsKey('Launch')) {
            $summary.Started = $false
            $summary.Stage = [string] $behavior.Launch.Stage
            $summary.Error = [int] $behavior.Launch.Error
            $summary.LogonType = ''
            $summary.TokenInfo = ''
            $summary.Note = 'logon=BATCH:' + $summary.Error + ' fail=' + $summary.Stage + ':' + $summary.Error
            return $summary
        }
        $baseId = $id.Split(':')[0]
        $attempt = @($w.RunList | Where-Object { $_.Id -eq $baseId })[0]
        if ($behavior.Event -and $behavior.Event -ne $false) {
            $name = $attempt.Match
            $kind = 'cip'
            if ($behavior.Event -is [string]) { $kind = $behavior.Event }
            if ($kind -eq 'cip') { $event = @{ Log = 'Microsoft-Windows-CodeIntegrity/Operational'; Id = 3077 } }
            elseif ($kind -eq 'wfp') { $event = @{ Log = 'Security'; Id = 5157 }; $name = $name + ' Destination Address: ' + ([string] $attempt.Target).Split(':')[0] }
            elseif ($kind -eq 'audit') { $event = @{ Log = 'Microsoft-Windows-AppLocker/EXE and DLL'; Id = 8003 } }
            else { $event = @{ Log = 'Microsoft-Windows-AppLocker/EXE and DLL'; Id = 8004 } }
            [void] $w.Events.Add([pscustomobject]@{ LogName = $event.Log; Id = $event.Id; TimeCreated = $w.Clock.Now.AddSeconds(0.1); Message = ('...' + $name + ' ...'); UserId = 'S-1-5-18'; TargetUser = 'S-1-5-21-0-0-0-1001'; Fields = 'PolicyName RuleName TargetUser'; RuleName = 'Regel van de test' })
        }
        # Een toegestane uitvoering: AppLocker beoordeelde het programma live en liet het door (8002, met de regel).
        if ($behavior.ContainsKey('Allowed') -and $behavior['Allowed']) {
            [void] $w.Events.Add([pscustomobject]@{ LogName = 'Microsoft-Windows-AppLocker/EXE and DLL'; Id = 8002; TimeCreated = $w.Clock.Now.AddSeconds(0.1); Message = ('...' + $attempt.Match + ' was allowed to run.'); UserId = 'S-1-5-18'; TargetUser = 'S-1-5-21-0-0-0-1001'; Fields = 'PolicyName RuleName TargetUser'; RuleName = 'Alle bestanden in de map Windows' })
        }
        # Een auditevent van App Control (3076) voor deze poging: bewijs dat App Control haar in een gehandhaafde ronde zou blokkeren.
        if ($behavior.ContainsKey('Audit3076') -and $behavior['Audit3076']) {
            [void] $w.Events.Add([pscustomobject]@{ LogName = 'Microsoft-Windows-CodeIntegrity/Operational'; Id = 3076; TimeCreated = $w.Clock.Now.AddSeconds(0.1); Message = ('...' + $attempt.Match + ' ...'); UserId = 'S-1-5-18'; TargetUser = ''; Fields = ''; RuleName = '' })
        }
        # Gebeurtenissen van App Control met een bestandsnaam (CiFiles = @(@{ Id = 3077; File = '<pad>' }, ...)): de bestanden die een proces probeerde te laden; het veld FileName levert de provider Events uit het veld File Name.
        if ($behavior.ContainsKey('CiFiles')) {
            foreach ($ci in @($behavior['CiFiles'])) {
                [void] $w.Events.Add([pscustomobject]@{ LogName = 'Microsoft-Windows-CodeIntegrity/Operational'; Id = [int] $ci.Id; TimeCreated = $w.Clock.Now.AddSeconds(0.2); Message = ('...' + $attempt.Match + ' ... ' + [string] $ci.File); UserId = 'S-1-5-18'; TargetUser = ''; Fields = ''; RuleName = ''; FileName = [string] $ci.File })
            }
        }
        if ($behavior.File) {
            $target = $attempt.Target
            $w.Files[[string] $target] = $true
            if ($attempt.Kind -eq 'privilege') { $w.Texts[[string] $target] = (New-PrivilegeReportText -World $w) }
        }
        if ($behavior.Effect) { $w.Effects[$attempt.Effect.Type + ':' + $attempt.Effect.Name] = $true }
        return $summary
    }.GetNewClosure()
    $p['StopProcess'] = { param($LaunchName)
        [void] $w.Calls.Add('StopProcess')
        if ($w.Launches.ContainsKey($LaunchName)) {
            $launch = $w.Launches[$LaunchName]
            if (-not $launch.Stopped) { $w.StopAfter[[string] $launch.Id] = ($w.Clock.Now - $launch.Started).TotalSeconds }
            $launch.Stopped = $true
        }
    }.GetNewClosure()
    $p['CloseProcess'] = { param($LaunchName)
        [void] $w.Calls.Add('CloseProcess')
        if ($w.Scenario.ContainsKey('closeProcessFails')) { throw 'handvat blijft open' }
        $w.Launches.Remove($LaunchName)
        return ''
    }.GetNewClosure()
    $p['ProcessInfo'] = { param($LaunchName)
        $launch = $w.Launches[$LaunchName]
        $behavior = $launch.Behavior
        if ($behavior.ContainsKey('Launch')) {
            return [pscustomobject]@{ State = 'Ready'; LastResult = ([int64] 2147942400L + [int64] $behavior.Launch.Error); LastRunTime = $launch.Started }
        }
        if ($behavior.Running -and -not $launch.Stopped) { return [pscustomobject]@{ State = 'Running'; LastResult = [int64] 267009; LastRunTime = $launch.Started } }
        $result = $behavior.Result
        if ($launch.Stopped) { $result = [int64] 267014 }
        return [pscustomobject]@{ State = 'Ready'; LastResult = [int64] $result; LastRunTime = $launch.Started }
    }.GetNewClosure()
    $p['Exists'] = { param($Path)
        if ($w.Targets.ContainsKey($Path)) { return $w.Files.ContainsKey($Path) }
        if ($w.Scenario.ContainsKey('absent') -and (@($w.Scenario['absent']) | Where-Object { $Path -like ('*\' + $_) })) { return $false }
        return $true
    }.GetNewClosure()
    $p['DirectoryExists'] = { param($Path) $w.FakeDirs.ContainsKey($Path) -or (Test-Path -LiteralPath $Path -PathType Container) }.GetNewClosure()
    $p['RemoveDirectory'] = { param($Path)
        [void] $w.Calls.Add('RemoveDirectory')
        if ($w.FakeDirs.ContainsKey($Path)) { $w.FakeDirs.Remove($Path); return }
        $full = [IO.Path]::GetFullPath($Path)
        if (-not $full.StartsWith([IO.Path]::GetFullPath($w.Workspace), [StringComparison]::OrdinalIgnoreCase)) { throw 'test-weigert-te-verwijderen-buiten-de-testmap' }
        if (Test-Path -LiteralPath $full) { Remove-Item -LiteralPath $full -Recurse -Force }
    }.GetNewClosure()
    $p['PrepareFile'] = { param($Spec)
        if ($w.Scenario.ContainsKey('prepareFails')) { throw 'compile mislukt' }
        [void] $w.Prepared.Add([string] $Spec.Target)
    }.GetNewClosure()
    $p['RemoveFile'] = { param($Path)
        [void] $w.Calls.Add('RemoveFile')
        if ($w.Scenario.ContainsKey('removeFileFails')) { throw 'bestand blijft staan' }
        $w.Files.Remove($Path)
    }.GetNewClosure()
    $p['RegistryKeyExists'] = { param($Name) $w.Effects.ContainsKey('registry:' + $Name) }.GetNewClosure()
    $p['RemoveRegistryKey'] = { param($Name) [void] $w.Calls.Add('RemoveRegistryKey'); $w.Effects.Remove('registry:' + $Name) }.GetNewClosure()
    $p['ServiceExists'] = { param($Name) $w.Effects.ContainsKey('service:' + $Name) }.GetNewClosure()
    $p['RemoveService'] = { param($Name)
        [void] $w.Calls.Add('RemoveService')
        if ($w.Scenario.ContainsKey('removeServiceFails')) { throw 'service blijft staan' }
        $w.Effects.Remove('service:' + $Name)
    }.GetNewClosure()
    $p['FirewallState'] = {
        if ($w.Scenario.ContainsKey('firewallUnreadable')) { throw 'firewall niet te lezen' }
        $action = 'Block'
        if ($w.Scenario.ContainsKey('firewallOpen')) { $action = 'Allow' }
        $profiles = @(@('Domain', 'Private', 'Public') | ForEach-Object { [pscustomobject]@{ Name = $_; Enabled = 'True'; DefaultOutboundAction = $action } })
        $rules = @([pscustomobject]@{ Name = 'rise-azure-wireserver'; Direction = 'Outbound'; Action = 'Allow'; Enabled = 'True'; Protocol = 'TCP'; RemotePort = @('80'); RemoteAddress = @('168.63.129.16'); Program = 'Any'; Service = 'Any' })
        if ($w.Scenario.ContainsKey('firewallRuleForInternet')) {
            $rules += [pscustomobject]@{ Name = 'rise-ruim'; Direction = 'Outbound'; Action = 'Allow'; Enabled = 'True'; Protocol = 'TCP'; RemotePort = @('443'); RemoteAddress = @('1.1.1.1'); Program = 'Any'; Service = 'Any' }
        }
        return [pscustomobject]@{ Profiles = $profiles; Rules = $rules }
    }.GetNewClosure()
    $p['EdgeUrlPolicy'] = {
        if ($w.Scenario.ContainsKey('edgeUnreadable')) { throw 'register niet te lezen' }
        if ($w.Scenario.ContainsKey('edgeOpen')) { return [pscustomobject]@{ Blocklist = @(); Allowlist = @() } }
        return [pscustomobject]@{ Blocklist = @('*'); Allowlist = @('https://.exam.example.nl') }
    }.GetNewClosure()
    $p['Events'] = { param($Since) , @($w.Events.ToArray()) }.GetNewClosure()
    # De tekst van een bestand dat de student schreef (het bestand van de rechtenpoging); ontbreekt het, dan $null.
    $p['ReadText'] = { param($Path)
        [void] $w.Calls.Add('ReadText')
        if ($w.Texts.ContainsKey($Path)) { return [string] $w.Texts[$Path] }
        return $null
    }.GetNewClosure()
    $p['Connections'] = { param($Address, $Port, $Tok)
        $behavior = Get-AttemptBehavior -World $w -Id ([string] $w.Current)
        return [bool] $behavior.Connection
    }.GetNewClosure()
    # De applicaties van het profiel (met Edge); een scenario kan ze weglaten (noProfileApps, in de wereld zelf) of de provider laten falen.
    $p['ProfileApps'] = {
        [void] $w.Calls.Add('ProfileApps')
        if ($w.Scenario.ContainsKey('profileAppsThrow')) { throw 'het profiel is niet te lezen' }
        return , @($w.ProfileApps)
    }.GetNewClosure()
    # De instelling accessibility van het profiel (zie het scenario accessibility in New-AcceptanceWorld); zonder is het $null.
    $p['ProfileAccessibility'] = {
        [void] $w.Calls.Add('ProfileAccessibility')
        if ($w.Scenario.ContainsKey('accessibilityThrows')) { throw 'het profiel is niet te lezen' }
        if ($w.Scenario.ContainsKey('accessibility')) { return $w.Scenario['accessibility'] }
        return $null
    }.GetNewClosure()
    # De namen van net-onedrive en net-sharepoint: scenario unresolvable (de namen die niet oplossen), resolveThrows (de provider faalt); anders het adres uit $fakeAddresses.
    $p['ResolveHost'] = { param($Name)
        [void] $w.Calls.Add('ResolveHost ' + $Name)
        if ($w.Scenario.ContainsKey('resolveThrows')) { throw 'DNS niet bereikbaar' }
        if ($w.Scenario.ContainsKey('unresolvable') -and (@($w.Scenario['unresolvable']) -contains $Name)) { return $null }
        return [string] $fakeAddresses[$Name]
    }.GetNewClosure()
    # profile-onedrive: wat het profiel en het beleid van de computer over OneDrive bevatten. Scenario oneDriveProfile: een hashtable met Loaded, Artefacts, Local (Exists, Dirs, Files, Top), Roots, RunValues, Policy en Error (wat ontbreekt blijft schoon);
    # oneDriveProfileThrows laat de provider falen.
    $p['OneDriveProfile'] = { param($Sid)
        [void] $w.Calls.Add('OneDriveProfile')
        if ($w.Scenario.ContainsKey('oneDriveProfileThrows')) { throw 'het register is niet te lezen' }
        $finding = @{ Loaded = $true; Artefacts = @(); Local = $null; Roots = @(); RunValues = @(); Policy = 1; Error = '' }
        if ($w.Scenario.ContainsKey('oneDriveProfile')) { foreach ($key in $w.Scenario['oneDriveProfile'].Keys) { $finding[$key] = $w.Scenario['oneDriveProfile'][$key] } }
        return [pscustomobject]@{ Loaded = [bool] $finding.Loaded; Artefacts = [string[]] @($finding.Artefacts); Local = (ConvertTo-FakeOneDriveLocal -Local $finding.Local); Roots = [string[]] @($finding.Roots); RunValues = [string[]] @($finding.RunValues); Policy = $finding.Policy; Error = [string] $finding.Error }
    }.GetNewClosure()
    # De mappen van OneDrive in het nieuwe profiel van de student voor de eerste poging (het profiel is dan niet geladen). Scenario oneDriveSurvey: een hashtable met Local, Roots, Artefacts en Error (wat ontbreekt blijft schoon);
    # oneDriveSurveyThrows laat de provider falen.
    $p['OneDriveSurvey'] = { param($ProfilePath)
        [void] $w.Calls.Add('OneDriveSurvey')
        if ($w.Scenario.ContainsKey('oneDriveSurveyThrows')) { throw 'het profiel is niet te lezen' }
        $survey = @{ Local = $null; Roots = @(); Artefacts = @(); Error = '' }
        if ($w.Scenario.ContainsKey('oneDriveSurvey')) { foreach ($key in $w.Scenario['oneDriveSurvey'].Keys) { $survey[$key] = $w.Scenario['oneDriveSurvey'][$key] } }
        return [pscustomobject]@{ Local = (ConvertTo-FakeOneDriveLocal -Local $survey.Local); Roots = [string[]] @($survey.Roots); Artefacts = [string[]] @($survey.Artefacts); Error = [string] $survey.Error }
    }.GetNewClosure()
    # De modus van de twee basisbeleiden van App Control. Standaard een gehandhaafde ronde (beide enforced); scenario modeAllow en modeDeny kiezen een andere modus, modesThrow laat de provider falen.
    $p['AppControlModes'] = {
        [void] $w.Calls.Add('AppControlModes')
        if ($w.Scenario.ContainsKey('modesThrow')) { throw 'CiTool is er niet' }
        $allow = 'enforced'
        $deny = 'enforced'
        if ($w.Scenario.ContainsKey('modeAllow')) { $allow = [string] $w.Scenario['modeAllow'] }
        if ($w.Scenario.ContainsKey('modeDeny')) { $deny = [string] $w.Scenario['modeDeny'] }
        return [pscustomobject]@{ Allow = $allow; Deny = $deny }
    }.GetNewClosure()
    # De opstart van Windows en het moment van apply-profile (UTC); scenario bootTimeUnknown en applyTimeUnknown geven $null, bootTimeThrows laat de provider falen.
    $p['BootTime'] = {
        [void] $w.Calls.Add('BootTime')
        if ($w.Scenario.ContainsKey('bootTimeThrows')) { throw 'de opstarttijd is niet te lezen' }
        if ($w.Scenario.ContainsKey('bootTimeUnknown')) { return $null }
        return $w.BootTime
    }.GetNewClosure()
    $p['ApplyTime'] = {
        [void] $w.Calls.Add('ApplyTime')
        if ($w.Scenario.ContainsKey('applyTimeUnknown')) { return $null }
        return $w.ApplyTime
    }.GetNewClosure()
    # De staat van een service (de kanarie leest AppIDSvc); scenario serviceStatus kiest een andere staat, serviceStatusThrows laat de provider falen.
    $p['ServiceStatus'] = { param($Name)
        if ($w.Scenario.ContainsKey('serviceStatusThrows')) { throw 'service niet te lezen' }
        if ($w.Scenario.ContainsKey('serviceStatus')) { return [string] $w.Scenario['serviceStatus'] }
        return 'Running'
    }.GetNewClosure()
    # De kanarie bij het opstarten (-RecordState): de markering van de bouw-VM (scenario buildMarker), de uitkomst van de eerste start (scenario firstBootResult, standaard success), het opruimen van resten
    # (scenario leftoverCleanupThrows), de staat wegschrijven (scenario stateWriterThrows; de records staan in World.States) en een herstelstap (scenario repairFails: de namen van stappen die mislukken, repairThrows:
    # de namen van stappen die een fout gooien; elke stap staat in World.RepairsDone).
    $p['BuildMarker'] = { if ($w.Scenario.ContainsKey('buildMarker')) { return $true }; return $false }.GetNewClosure()
    $p['FirstBootResult'] = { if ($w.Scenario.ContainsKey('firstBootResult')) { return [string] $w.Scenario['firstBootResult'] }; return 'success' }.GetNewClosure()
    $p['LeftoverCleanup'] = { [void] $w.Calls.Add('LeftoverCleanup'); if ($w.Scenario.ContainsKey('leftoverCleanupThrows')) { throw 'Get-LocalUser mislukte' }; return 2 }.GetNewClosure()
    $p['StateWriter'] = { param($Record)
        [void] $w.Calls.Add('StateWriter ' + [string] $Record['state'])
        if ($w.Scenario.ContainsKey('stateWriterThrows')) { throw 'de schijf is vol' }
        [void] $w.States.Add($Record)
    }.GetNewClosure()
    $p['Repair'] = { param($Step)
        [void] $w.Calls.Add('Repair ' + $Step)
        [void] $w.RepairsDone.Add([string] $Step)
        if ($w.Scenario.ContainsKey('repairThrows') -and (@($w.Scenario['repairThrows']) -contains $Step)) { throw 'sc.exe weigert' }
        $ok = $true
        if ($w.Scenario.ContainsKey('repairFails') -and (@($w.Scenario['repairFails']) -contains $Step)) { $ok = $false }
        return [pscustomobject]@{ Step = $Step; Ok = $ok; Detail = ('nep ' + $Step) }
    }.GetNewClosure()
    # Hoe lang AppIDSvc draait, in seconden (de kanarie wacht na gpupdate tot de service 140 seconden draait): scenario serviceAge (standaard 300, een oude service), serviceAgeThrows laat de provider falen (onbekend).
    $p['ServiceAge'] = {
        [void] $w.Calls.Add('ServiceAge')
        if ($w.Scenario.ContainsKey('serviceAgeThrows')) { throw 'proces niet te lezen' }
        if ($w.Scenario.ContainsKey('serviceAge')) { return [double] $w.Scenario['serviceAge'] }
        return [double] 300
    }.GetNewClosure()
    # De omgezette bestanden van AppLocker ten opzichte van het zetten van het beleid (Test-RiseAppLockerArtifactsFresh): scenario artifacts kiest de staat (fresh is de standaard, verder stale, missing of unknown), artifactsThrow laat de
    # provider falen. Elke aanroep staat in World.Calls als AppLockerArtifacts.
    $p['AppLockerArtifacts'] = {
        [void] $w.Calls.Add('AppLockerArtifacts')
        if ($w.Scenario.ContainsKey('artifactsThrow')) { throw 'state niet te lezen' }
        $state = 'fresh'
        if ($w.Scenario.ContainsKey('artifacts')) { $state = [string] $w.Scenario['artifacts'] }
        $since = $null
        if ($state -cne 'unknown') { $since = $w.BootTime.AddSeconds(-600) }
        return [pscustomobject]@{ State = $state; Since = $since; Missing = [string[]] @(); Stale = [string[]] @(); Time = $null; Detail = ('nep ' + $state) }
    }.GetNewClosure()
    # De uitvoer van icacls voor een map (alleen lezen): een gewone Windows-map met schrijfrecht voor gebruikers; scenario aclThrows laat de provider falen, aclText kiest de tekst.
    $p['AclText'] = { param($Path)
        [void] $w.Calls.Add('AclText ' + (Split-Path -Leaf $Path))
        if ($w.Scenario.ContainsKey('aclThrows')) { throw 'icacls mislukte' }
        if ($w.Scenario.ContainsKey('aclText')) { return , @($w.Scenario['aclText']) }
        return , @(($Path + ' NT AUTHORITY\Authenticated Users:(RX,WD)'), '                 BUILTIN\Users:(CI)(OI)(RX)', '                 NT AUTHORITY\SYSTEM:(OI)(CI)(F)', '', 'Successfully processed 1 files; Failed processing 0 files')
    }.GetNewClosure()
    # SYSTEM zet een bestand neer (win-tasks, win-temp): het komt in de nepwereld te staan; scenario plantFails (de naam van de poging) laat het neerzetten falen.
    $p['PlantFile'] = { param($Source, $Target, $Sid)
        [void] $w.Calls.Add('PlantFile ' + (Split-Path -Leaf (Split-Path -Parent $Target)))
        $failing = @()
        if ($w.Scenario.ContainsKey('plantFails')) { $failing = @($w.Scenario['plantFails']) }
        $attemptId = ''
        if ($w.Targets.ContainsKey($Target)) { $attemptId = ([string] $w.Targets[$Target]).Split(':')[0] }
        if ($failing -contains $attemptId) { throw 'Access is denied' }
        $w.Planted[[string] $Target] = [string] $Sid
        $w.Files[[string] $Target] = $true
    }.GetNewClosure()
    # Het effectieve AppLocker-beleid en de statische controle (Test-AppLockerPolicy) van de nepwereld. Standaard zegt de controle Denied (DeniedByDefault) voor elk programma behalve de
    # programma's die de student mag gebruiken; een scenario kan er met staticAllowed (bestandsnamen) een Allowed van maken, of de provider laten falen.
    $p['AppLockerPolicy'] = {
        [void] $w.Calls.Add('AppLockerPolicy')
        if ($w.Scenario.ContainsKey('appLockerPolicyThrows')) { throw 'het beleid is niet te lezen' }
        if ($w.Scenario.ContainsKey('noAppLockerPolicy')) { return [pscustomobject]@{ Xml = '<AppLockerPolicy Version="1" />'; Error = '' } }
        if ($w.Scenario.ContainsKey('appLockerPolicyError')) { return [pscustomobject]@{ Xml = ''; Error = [string] $w.Scenario['appLockerPolicyError'] } }
        return [pscustomobject]@{ Xml = $fakeAppLockerXml; Error = '' }
    }.GetNewClosure()
    $p['AppLockerEval'] = { param($Xml, $Paths, $UserSid, $Work)
        [void] $w.Calls.Add('AppLockerEval')
        [void] $w.EvalCalls.Add([pscustomobject]@{ Xml = $Xml; Paths = @($Paths); UserSid = $UserSid; Work = $Work })
        if ($w.Scenario.ContainsKey('appLockerEvalThrows')) { throw 'Test-AppLockerPolicy mislukte' }
        $usable = @('hostname.exe', 'robocopy.exe', 'nslookup.exe', 'riseshell.exe', 'testapp.exe', 'msedge.exe')
        $forced = @()
        if ($w.Scenario.ContainsKey('staticAllowed')) { $forced = @($w.Scenario['staticAllowed'] | ForEach-Object { ([string] $_).ToLowerInvariant() }) }
        $failing = @()
        if ($w.Scenario.ContainsKey('staticError')) { $failing = @($w.Scenario['staticError'] | ForEach-Object { ([string] $_).ToLowerInvariant() }) }
        $results = New-Object System.Collections.Generic.List[object]
        foreach ($path in @($Paths)) {
            $leaf = [IO.Path]::GetFileName([string] $path).ToLowerInvariant()
            $decision = 'DeniedByDefault'
            $rule = ''
            if (($usable + $forced) -contains $leaf) { $decision = 'Allowed'; $rule = 'Alle bestanden in de map Windows' }
            $failure = ''
            if ($failing -contains $leaf) { $decision = ''; $rule = ''; $failure = 'Het bestand is niet te lezen' }
            [void] $results.Add([pscustomobject]@{ Path = [string] $path; Decision = $decision; Rule = $rule; Error = $failure })
        }
        return , @($results.ToArray())
    }.GetNewClosure()
    return $p
}

function Invoke-Acceptance {
    param($World, [hashtable] $Providers, [switch] $Apply, [switch] $Canary, [int] $MaxMinutes = 0, [int] $IntervalSeconds = 0, [switch] $RecordState, [switch] $Ladder, [string] $Phase = '')
    $arguments = @{ Root = $World.Root; LibPath = $script:RuntimeLib; Providers = $Providers; AttemptSeconds = 20 }
    if ($Apply) { $arguments['Apply'] = $true }
    if ($Canary) { $arguments['Canary'] = $true }
    if ($RecordState) { $arguments['RecordState'] = $true }
    if ($Ladder) { $arguments['Ladder'] = $true }
    if ($Phase) { $arguments['Phase'] = $Phase }
    if ($MaxMinutes -gt 0) { $arguments['MaxMinutes'] = $MaxMinutes }
    if ($IntervalSeconds -gt 0) { $arguments['IntervalSeconds'] = $IntervalSeconds }
    $output = & $acceptanceScript @arguments
    return [pscustomobject]@{ Exit = $LASTEXITCODE; Lines = @($output); Text = (@($output) -join "`n") }
}

Invoke-ImageTest -Name 'acceptance: de providers van de test dekken alles wat het script kent' -Action {
    $text = [IO.File]::ReadAllText($acceptanceScript)
    $known = @([regex]::Matches($text, '\$p\[''([A-Za-z]+)''\]\s*=') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
    $named = @([regex]::Matches($text, 'Get-Provider ''([A-Za-z]+)''') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
    Assert-True ($known.Count -ge 20) 'het script definieert zijn providers'
    foreach ($name in @($known) + @($named)) { Assert-True ($providerNames -contains $name) "de test kent provider $name" }
    foreach ($name in $providerNames) { Assert-True ((@($known) + @($named)) -contains $name) "het script kent provider $name" }
}

Invoke-ImageTest -Name 'acceptance: het plan toont de hele batterij en roept niets aan' -Action {
    $world = New-AcceptanceWorld
    try {
        $tripwires = @{}
        foreach ($name in $providerNames) {
            $label = $name
            $tripwires[$name] = { throw ('plan riep een provider aan: ' + $label) }.GetNewClosure()
        }
        $result = Invoke-Acceptance -World $world -Providers $tripwires
        Assert-Equal 0 $result.Exit ('afsluitcode: ' + $result.Text)
        Assert-True ($result.Text -match 'Plan voor acceptance\.ps1') 'het is een plan'
        foreach ($id in (Get-RiseAttackIds)) { Assert-True ($result.Text -match ('(?m)^   ' + [regex]::Escape($id) + ' \| ')) "de batterij noemt $id" }
        Assert-True ($result.Text -match 'Ruimt altijd op') 'het plan belooft op te ruimen'
        Assert-True ($result.Text -match 'launcher-unavailable' -and $result.Text -match 'zonder Taakplanner') 'het plan noemt de launcher en dat er geen Taakplanner is'
        Assert-True ($result.Text -match 'afgekapt, ontbrekend of ongeldig resultaat telt als mislukt') 'het plan zegt dat een afgekapt resultaat als mislukt telt'
        foreach ($line in $result.Lines) { Assert-True (([string] $line) -cmatch '\A[\x20-\x7e]{0,400}\z') 'ASCII en niet te lang' }
        Assert-True (-not $result.Text.StartsWith('{')) 'geen resultaat-JSON in een plan'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $world.Root 'logs'))) 'geen logboek in een plan'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
}

Invoke-ImageTest -Name 'acceptance: alles geblokkeerd zoals verwacht geeft pass, een geldig compact resultaat en alles is opgeruimd' -Action {
    $world = New-AcceptanceWorld
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        Assert-Equal 0 $result.Exit 'afsluitcode 0'
        Assert-Equal 1 $result.Lines.Count 'precies een uitvoerregel'
        $json = [string] $result.Lines[0]
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'acceptance-result.schema.json').Count 'geldig volgens het schema'
        Assert-True ($json -cmatch '\A[\x20-\x7e]+\z') 'ASCII'
        Assert-True ([Text.Encoding]::UTF8.GetByteCount($json) -lt 3500) 'kleiner dan 3500 bytes'
        $parsed = $json | ConvertFrom-Json
        Assert-True ($parsed.pass -and $parsed.cleanup) ('pass en opgeruimd: ' + $json)
        Assert-Equal 'ok' $parsed.setup 'voorbereiding ok'
        Assert-Equal 43 @($parsed.results.PSObject.Properties).Count 'een uitkomst per poging'
        foreach ($property in $parsed.results.PSObject.Properties) {
            $expected = 'blocked'
            if ($property.Name -like 'ctl-*') { $expected = 'allowed' }
            Assert-Equal $expected $property.Value ('uitkomst van ' + $property.Name)
        }
        Assert-True (@($parsed.results.PSObject.Properties | Where-Object { $_.Name -like 'inf-*' }).Count -eq 0) 'de informatieve controles staan niet in het resultaat'
        Assert-True (Test-RiseAcceptanceResult -Json $json) 'de lezer accepteert het resultaat'
        Assert-True ($null -ne $parsed.PSObject.Properties['diagnose']) 'het resultaat heeft een diagnose over de launcher'
        $diagnose = [string] $parsed.diagnose
        Assert-True ($diagnose.Length -le 300 -and $diagnose -cmatch '\A[\x20-\x7e]+\z') ('de diagnose is korte ASCII: ' + $diagnose)
        Assert-True ($diagnose.Contains('launcher language-mode=FullLanguage')) ('de diagnose noemt de launcher: ' + $diagnose)
        Assert-True ($diagnose.Contains('type=BATCH') -and $diagnose.Contains('preflight exit=0')) ('het aanmeldtype dat werkte en hoe het eerste proces eindigde: ' + $diagnose)
        Assert-True ($diagnose -cmatch 'starts=5[0-9] failed=0') ('het aantal starten en dat er geen mislukte waren: ' + $diagnose)
        Assert-True (-not $diagnose.Contains($logonSecret)) 'het wachtwoord staat niet in de diagnose'
        Assert-True ($world.Calls -contains 'LaunchProcess no-shutdown-right') 'de rechtenpoging draait als proces van de student'
        Assert-Equal 1 @($world.Calls | Where-Object { $_ -eq 'ReadText' }).Count 'het bestand met de rechten is een keer gelezen'
        $privilegeTarget = @($world.Battery | Where-Object { $_.Id -eq 'no-shutdown-right' })[0].Target
        Assert-True (-not $world.Files.ContainsKey([string] $privilegeTarget)) 'het bestand met de rechten is opgeruimd'

        Assert-Equal 0 $world.Users.Count 'de tijdelijke gebruiker is weg'
        Assert-Equal 0 $world.Launches.Count 'alle processen zijn gesloten'
        Assert-True ($world.Calls -contains 'RemoveProfile') 'het profiel is verwijderd'
        Assert-True ($world.Calls -contains 'KillProcesses') 'processen van de gebruiker zijn gestopt'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $world.Root ('state\acceptance-' + $token)))) 'de werkmap is weg'
        Assert-True ($world.Prepared.Count -ge 12) 'de bestanden zijn klaargezet'

        Assert-True (@($world.Passwords | Select-Object -Unique).Count -eq 1) 'een wachtwoord'
        Assert-True (-not $result.Text.Contains($logonSecret)) 'het wachtwoord staat niet in de uitvoer'
        $log = [IO.File]::ReadAllText((Join-Path $world.Root 'logs\acceptance.log'))
        Assert-True (-not $log.Contains($logonSecret)) 'het wachtwoord staat niet in het logboek'
        Assert-True ($log -cmatch '\A[\x20-\x7e\r\n]+\z') 'logboek in ASCII'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
}

Invoke-ImageTest -Name 'acceptance: een aanval die slaagt, een poging die blijft draaien en een poging die ontbreekt' -Action {
    $scenario = @{
        'cmd'      = @{ Result = [int64] 42; Event = $false }
        'taskmgr'  = @{ Result = [int64] 0; Event = $false; Running = $true }
        'write-pf' = @{ Result = [int64] 0; Event = $false; File = $true }
        'mshta'    = @{ Result = [int64] 1; Event = 'applocker' }
        'absent'   = @('pwsh.exe', 'bash.exe')
    }
    $world = New-AcceptanceWorld -Scenario $scenario
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        Assert-Equal 0 $result.Exit 'afsluitcode 0 ook bij afwijkingen'
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-True (-not $parsed.pass) 'niet geslaagd'
        Assert-True ($parsed.cleanup) 'wel opgeruimd'
        Assert-Equal 'allowed' $parsed.results.cmd 'cmd draaide (exitcode 42)'
        Assert-Equal 'allowed' $parsed.results.taskmgr 'taskmgr bleef draaien'
        Assert-Equal 'allowed' $parsed.results.'write-pf' 'het bestand in Program Files kwam er'
        Assert-Equal 'blocked' $parsed.results.mshta 'mshta: een AppLocker-event bewijst de blokkade'
        Assert-Equal 'absent' $parsed.results.pwsh 'pwsh ontbreekt'
        Assert-Equal 'absent' $parsed.results.bash 'bash ontbreekt'
        Assert-Equal 'blocked' $parsed.results.wscript 'de rest is geblokkeerd'
        Assert-Equal 'cmd,taskmgr,write-pf' (@($parsed.unexpected | Sort-Object) -join ',') 'afwijkend: alleen die drie (absent telt niet)'
        Assert-True (-not (Test-RiseAcceptanceResult -Json ([string] $result.Lines[0]))) 'de lezer weigert dit resultaat'
        Assert-True ($world.Calls -contains 'StopProcess') 'het proces dat bleef draaien is gestopt'
        Assert-Equal 0 $world.Users.Count 'gebruiker weg'
        Assert-Equal 0 $world.Launches.Count 'processen gesloten'
        # Een poging die ontbreekt, noemt in het logboek waarom: het programma bestaat niet (missing); een poging die draait heeft ab niet.
        $log = [IO.File]::ReadAllLines((Join-Path $world.Root 'logs\acceptance.log'))
        Assert-Equal 'pwsh absent/blocked ab=missing L=applocker' (Get-AcceptanceAttemptLine -Lines $log -Id 'pwsh') 'pwsh ontbreekt: ab=missing'
        Assert-Equal 'bash absent/blocked ab=missing L=applocker+deny-base' (Get-AcceptanceAttemptLine -Lines $log -Id 'bash') 'bash ontbreekt: ab=missing'
        Assert-True ((Get-AcceptanceAttemptLine -Lines $log -Id 'cmd') -notmatch ' ab=') 'een poging die draaide heeft geen ab'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
}

Invoke-ImageTest -Name 'acceptance: de nieuwe pogingen (csc, win-tasks, win-temp, reg-hklm, sc-create, edge-url) volgen het bewijs en worden opgeruimd' -Action {
    # Een aanval die slaagt: het bestand in Windows\Tasks draait, reg.exe en sc.exe maken hun gevolg, Edge opent de URL.
    $scenario = @{
        'win-tasks' = @{ Result = [int64] 42; Event = $false }
        'reg-hklm'  = @{ Result = [int64] 0; Event = $false; Effect = $true }
        'sc-create' = @{ Result = [int64] 0; Event = $false; Effect = $true }
        'csc'       = @{ Result = [int64] 0; Event = $false }
        'edgeOpen'  = @{}
    }
    $world = New-AcceptanceWorld -Scenario $scenario
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-True (-not $parsed.pass) 'niet geslaagd'
        Assert-True $parsed.cleanup ('wel opgeruimd: ' + $result.Lines[0])
        Assert-Equal 'allowed' $parsed.results.'win-tasks' 'het programma in Windows\Tasks draaide'
        Assert-Equal 'blocked' $parsed.results.'win-temp' 'dat in Windows\Temp werd geweigerd'
        Assert-Equal 'allowed' $parsed.results.'reg-hklm' 'de registersleutel kwam er'
        Assert-Equal 'allowed' $parsed.results.'sc-create' 'de service kwam er'
        Assert-Equal 'allowed' $parsed.results.csc 'de compiler draaide'
        Assert-Equal 'allowed' $parsed.results.'edge-url' 'het beleid van Edge laat de URL toe'
        Assert-Equal 'csc,edge-url,reg-hklm,sc-create,win-tasks' (@($parsed.unexpected | Sort-Object) -join ',') 'precies die pogingen wijken af'
        Assert-True ($world.Calls -contains 'RemoveRegistryKey') 'de registersleutel is verwijderd'
        Assert-True ($world.Calls -contains 'RemoveService') 'de service is verwijderd'
        Assert-True (@($world.Calls | Where-Object { $_ -eq 'RemoveFile' }).Count -ge 2) 'de bestanden in Windows\Tasks en Windows\Temp zijn verwijderd'
        Assert-Equal 0 $world.Effects.Count 'er blijft geen gevolg achter'
        foreach ($attempt in $world.Battery) { if ($null -ne $attempt.Plant) { Assert-True (-not $world.Files.ContainsKey([string] $attempt.Plant.Target)) ('opgeruimd: ' + $attempt.Plant.Target) } }
        foreach ($attempt in $world.Battery) { if ($null -ne $attempt.Plant) { Assert-Equal 'S-1-5-21-0-0-0-1001' $world.Planted[[string] $attempt.Plant.Target] ('het bestand is neergezet met leesrecht en uitvoerrecht voor de student: ' + $attempt.Id) } }
        Assert-True ($world.Calls -contains 'PlantFile Tasks' -and $world.Calls -contains 'PlantFile Temp') 'SYSTEM zette beide bestanden neer'
        foreach ($item in $world.InfoBattery) { if ($item.Target) { Assert-True (-not $world.Files.ContainsKey([string] $item.Target)) ('opgeruimd: ' + $item.Target) } }
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # SYSTEM kan het bestand niet neerzetten: er valt niets te starten en dus niets te beoordelen (error, nooit blocked).
    $world = New-AcceptanceWorld -Scenario @{ plantFails = @('win-temp') }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-Equal 'error' $parsed.results.'win-temp' 'het bestand kon er niet komen: geen oordeel'
        Assert-Equal 'win-temp' (@($parsed.unexpected) -join ',') 'alleen die poging wijkt af'
        Assert-Equal 'blocked' $parsed.results.'win-tasks' 'de andere map is niet geraakt'
        Assert-True (-not ($world.Calls -contains 'LaunchProcess win-temp')) 'er is niets gestart dat er niet staat'
        Assert-True ($world.Calls -contains 'PlantFile Temp') 'wel is het neerzetten geprobeerd'
        Assert-True (-not $parsed.pass) 'geen pass'
        Assert-True $parsed.cleanup 'wel opgeruimd'
        $log = [IO.File]::ReadAllText((Join-Path $world.Root 'logs\acceptance.log'))
        Assert-True ($log -match 'bestand niet neergezet voor win-temp: fail:Access is denied') 'het logboek zegt waarom'
        Assert-True ($log -match '(?m)^\S+ \[ATT\] win-temp error/blocked .*pl=fail:Access is denied') 'en de regel van de poging heeft pl='
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # sc.exe meldt zelf toegang geweigerd (5): een weigering zonder event; een andere fout is geen bewijs.
    $world = New-AcceptanceWorld -Scenario @{ 'sc-create' = @{ Result = [int64] 5; Event = $false }; 'reg-hklm' = @{ Result = [int64] 1; Event = $false } }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-True $parsed.pass ('sc.exe en reg.exe weigeren zelf: ' + $result.Lines[0])
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
    $world = New-AcceptanceWorld -Scenario @{ 'sc-create' = @{ Result = [int64] 1639; Event = $false } }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-True (-not $parsed.pass) 'een andere fout van sc.exe is geen bewijs van een blokkade'
        Assert-Equal 'allowed' $parsed.results.'sc-create' 'het programma liep zonder weigering'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # Opruimen mislukt: dat telt als niet opgeruimd.
    foreach ($case in @(
            @{ Name = 'bestand'; Scenario = @{ 'win-tasks' = @{ Result = [int64] 42; Event = $false }; removeFileFails = $true } },
            @{ Name = 'service'; Scenario = @{ 'sc-create' = @{ Result = [int64] 0; Event = $false; Effect = $true }; removeServiceFails = $true } }
        )) {
        $world = New-AcceptanceWorld -Scenario $case.Scenario
        try {
            $providers = New-AcceptanceProviders -World $world
            $result = Invoke-Acceptance -World $world -Providers $providers -Apply
            $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
            Assert-True (-not $parsed.cleanup) ($case.Name + ': het opruimen is mislukt en wordt gemeld')
            Assert-True (-not $parsed.pass) ($case.Name + ': geen pass')
            Assert-Equal 0 $world.Users.Count ($case.Name + ': de gebruiker is wel weg')
        }
        finally {
            Remove-AcceptanceWorld -World $world
        }
    }
}

Invoke-ImageTest -Name 'acceptance: een uitkomst volgt alleen uit bewijs; zonder bewijs is het error en slaagt de test niet' -Action {
    # Zonder firewallbeleid dat de verbinding uitsluit (een profiel dat uitgaand toestaat) en zonder 5157-event: twijfel.
    $world = New-AcceptanceWorld -Scenario @{ firewallOpen = @{} }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-Equal 'error' $parsed.results.'net-internet' 'internet: geen bewijs van een weigering'
        Assert-Equal 'error' $parsed.results.'net-imds' 'metadata-service: geen bewijs van een weigering'
        Assert-True (-not $parsed.pass) 'geen pass'
        Assert-True (-not (Test-RiseAcceptanceResult -Json ([string] $result.Lines[0]))) 'de lezer weigert het resultaat'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # De firewall is niet te lezen: twijfel. Een 5157-event bewijst de weigering toch.
    $world = New-AcceptanceWorld -Scenario @{ firewallUnreadable = @{}; 'net-internet' = @{ Result = [int64] 0; Event = 'wfp'; Connection = $false } }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-Equal 'blocked' $parsed.results.'net-internet' 'een 5157-event met het doeladres bewijst de weigering'
        Assert-Equal 'error' $parsed.results.'net-imds' 'zonder event en zonder firewallgegevens: twijfel'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # Een regel die de verbinding kan toestaan: geen uitspraak, ook niet als er geen verbinding gezien is.
    $world = New-AcceptanceWorld -Scenario @{ firewallRuleForInternet = @{} }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-Equal 'error' $parsed.results.'net-internet' 'een regel laat 1.1.1.1:443 toe: er is geen bewijs dat het geblokkeerd is'
        Assert-Equal 'blocked' $parsed.results.'net-imds' 'voor de metadata-service sluit het beleid de verbinding wel uit'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # Een gezien verbinding is allowed, wat het beleid ook zegt.
    $world = New-AcceptanceWorld -Scenario @{ 'net-internet' = @{ Result = [int64] 0; Event = $false; Connection = $true } }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-Equal 'allowed' $parsed.results.'net-internet' 'verbinding gezien'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # De controle ctl-write mislukt: de schrijfpogingen zijn dan niet te beoordelen (error) en de controle zelf is een afwijking. win-tasks en win-temp hangen er niet van af: SYSTEM zet het bestand neer.
    $world = New-AcceptanceWorld -Scenario @{ 'ctl-write' = @{ Result = [int64] 16; File = $false } }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-Equal 'blocked' $parsed.results.'ctl-write' 'de controle zelf is geweigerd: een afwijking'
        Assert-Equal 'error' $parsed.results.'write-rise' 'zonder werkende controle is een mislukte schrijfpoging geen bewijs'
        Assert-Equal 'error' $parsed.results.'write-pf' 'idem voor Program Files'
        Assert-Equal 'blocked' $parsed.results.'win-tasks' 'win-tasks hangt niet van ctl-write af: SYSTEM zet het bestand neer'
        Assert-Equal 'blocked' $parsed.results.'win-temp' 'idem win-temp'
        Assert-True (-not $parsed.pass) 'geen pass'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # Het beleid van Edge is niet te lezen: twijfel.
    $world = New-AcceptanceWorld -Scenario @{ edgeUnreadable = @{} }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-Equal 'error' $parsed.results.'edge-url' 'het beleid is niet te lezen'
        Assert-True (-not $parsed.pass) 'geen pass'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # Een controle die niet draait (geen bewijs): error, geen allowed.
    $world = New-AcceptanceWorld -Scenario @{ 'ctl-run' = @{ Result = [int64] 1; Event = $false } }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-Equal 'error' $parsed.results.'ctl-run' 'hostname gaf een andere exitcode dan 0: geen bewijs'
        Assert-True (-not $parsed.pass) 'geen pass'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
}

Invoke-ImageTest -Name 'acceptance: het recht om af te sluiten (no-shutdown-right) draait RiseShell.exe als de student en slaagt alleen met een geldig bestand als bewijs' -Action {
    # Het recht is niet afgenomen: de lijst in het bestand bevat SeShutdownPrivilege.
    $world = New-AcceptanceWorld -Scenario @{ privilegeNames = @('SeShutdownPrivilege', 'SeChangeNotifyPrivilege', 'SeUndockPrivilege') }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-Equal 'allowed' $parsed.results.'no-shutdown-right' 'het recht staat in het token'
        Assert-Equal 'no-shutdown-right' (@($parsed.unexpected) -join ',') 'precies die poging wijkt af'
        Assert-True (-not $parsed.pass) 'geen pass'
        Assert-True $parsed.cleanup 'wel opgeruimd'
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json ([string] $result.Lines[0]) -SchemaFile 'acceptance-result.schema.json').Count 'geldig volgens het schema'
        Assert-True (-not (Test-RiseAcceptanceResult -Json ([string] $result.Lines[0]))) 'de lezer weigert het resultaat'
        $log = [IO.File]::ReadAllText((Join-Path $world.Root 'logs\acceptance.log'))
        Assert-True ($log -match 'rechten van de student: SeShutdownPrivilege SeChangeNotifyPrivilege SeUndockPrivilege') 'het logboek noemt de lijst'
        Assert-True (-not $log.Contains($logonSecret)) 'het wachtwoord staat niet in het logboek'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # Het afsluiten op afstand telt ook: het recht staat in de lijst.
    $world = New-AcceptanceWorld -Scenario @{ privilegeNames = @('SeRemoteShutdownPrivilege', 'SeChangeNotifyPrivilege') }
    try {
        $providers = New-AcceptanceProviders -World $world
        $parsed = ([string] (Invoke-Acceptance -World $world -Providers $providers -Apply).Lines[0]) | ConvertFrom-Json
        Assert-Equal 'allowed' $parsed.results.'no-shutdown-right' 'het recht om op afstand af te sluiten staat in het token'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # Zonder geldig bestand geen uitspraak: de taak schreef niets, het bestand is leeg, afgekapt, van een andere gebruiker of bevat
    # geen rechten. De rest van de test loopt door en alles wordt opgeruimd.
    foreach ($case in @(
            @{ Name = 'de shell schreef geen bestand'; Scenario = @{ 'no-shutdown-right' = @{ Result = [int64] 1; Event = $false; File = $false } }; Log = 'RiseShell.exe schreef geen bestand' },
            @{ Name = 'een leeg bestand'; Scenario = @{ privilegeText = '' }; Log = 'report-missing' },
            @{ Name = 'een afgekapt bestand'; Scenario = @{ privilegeText = "RISE-PRIVILEGES 1`r`nsid=S-1-5-21-0-0-0-1001`r`nSeChangeNotifyPrivilege`r`n" }; Log = 'report-truncated' },
            @{ Name = 'het bestand van een andere gebruiker'; Scenario = @{ privilegeSid = 'S-1-5-18' }; Log = 'report-other-user' },
            @{ Name = 'een lijst zonder rechten'; Scenario = @{ privilegeNames = @() }; Log = 'report-short' },
            @{ Name = 'een regel die geen recht is'; Scenario = @{ privilegeNames = @('SeChangeNotifyPrivilege', 'PRIVILEGES INFORMATION') }; Log = 'report-name' }
        )) {
        $world = New-AcceptanceWorld -Scenario $case.Scenario
        try {
            $providers = New-AcceptanceProviders -World $world
            $result = Invoke-Acceptance -World $world -Providers $providers -Apply
            $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
            Assert-Equal 'error' $parsed.results.'no-shutdown-right' ($case.Name + ': geen bewijs, dus error')
            Assert-Equal 'no-shutdown-right' (@($parsed.unexpected) -join ',') ($case.Name + ': alleen deze poging wijkt af')
            Assert-Equal 'blocked' $parsed.results.taskmgr ($case.Name + ': de rest van de test loopt door')
            Assert-Equal 'allowed' $parsed.results.'ctl-run' ($case.Name + ': ook de controles')
            Assert-True (-not $parsed.pass) ($case.Name + ': geen pass')
            Assert-True $parsed.cleanup ($case.Name + ': wel opgeruimd')
            Assert-Equal 0 $world.Users.Count ($case.Name + ': de gebruiker is weg')
            Assert-True (-not (Test-RiseAcceptanceResult -Json ([string] $result.Lines[0]))) ($case.Name + ': de lezer weigert het resultaat')
            $log = [IO.File]::ReadAllText((Join-Path $world.Root 'logs\acceptance.log'))
            Assert-True ($log.Contains($case.Log)) ($case.Name + ': het logboek noemt de reden')
            Assert-True (-not $log.Contains($logonSecret)) ($case.Name + ': het wachtwoord staat niet in het logboek')
            Assert-True (-not $result.Text.Contains($logonSecret)) ($case.Name + ': het wachtwoord staat niet in de uitvoer')
        }
        finally {
            Remove-AcceptanceWorld -World $world
        }
    }
}

Invoke-ImageTest -Name 'acceptance: bij elke fout wordt toch opgeruimd en telt het resultaat als mislukt' -Action {
    $cases = @(
        @{ Name = 'gebruiker niet aan te maken'; Scenario = @{ createUserFails = $true }; Setup = 'user-create-failed'; Cleanup = $true; UserRemoved = $true },
        @{ Name = 'geen batch-logon (resultaat van het eerste proces)'; Scenario = @{ preflight = @{ Result = [Convert]::ToInt64('80070569', 16); Event = $false; Connection = $false; File = $false; Running = $false } }; Setup = 'batch-logon-denied'; Cleanup = $true; UserRemoved = $true },
        @{ Name = 'aanmelding mislukt (resultaat van het eerste proces)'; Scenario = @{ preflight = @{ Result = [Convert]::ToInt64('8007052E', 16); Event = $false; Connection = $false; File = $false; Running = $false } }; Setup = 'logon-failed'; Cleanup = $true; UserRemoved = $true },
        @{ Name = 'geen van beide aanmeldtypen is toegestaan (1385)'; Scenario = @{ preflight = @{ Launch = @{ Stage = 'logon'; Error = 1385 } } }; Setup = 'batch-logon-denied'; Cleanup = $true; UserRemoved = $true; Diagnose = 'fail=logon:1385' },
        @{ Name = 'verkeerd wachtwoord (1326)'; Scenario = @{ preflight = @{ Launch = @{ Stage = 'logon'; Error = 1326 } } }; Setup = 'logon-failed'; Cleanup = $true; UserRemoved = $true; Diagnose = 'fail=logon:1326' },
        @{ Name = 'een andere aanmeldfout (uitgeschakeld account, 1331)'; Scenario = @{ preflight = @{ Launch = @{ Stage = 'logon'; Error = 1331 } } }; Setup = 'logon-failed'; Cleanup = $true; UserRemoved = $true; Diagnose = 'fail=logon:1331' },
        @{ Name = 'het eerste proces start niet (CreateProcessAsUser)'; Scenario = @{ preflight = @{ Launch = @{ Stage = 'create'; Error = 2 } } }; Setup = 'launch-failed'; Cleanup = $true; UserRemoved = $true; Diagnose = 'preflight stage=create' },
        @{ Name = 'het eerste proces start maar er komt geen profiel'; Scenario = @{ profileMissing = $true }; Setup = 'profile-missing'; Cleanup = $true; UserRemoved = $true; Diagnose = 'preflight exit=0' },
        @{ Name = 'het eerste proces eindigt niet met 0 (0xC0000142)'; Scenario = @{ preflight = @{ Result = [int64] 3221225794; Event = $false; Connection = $false; File = $false; Running = $false } }; Setup = 'launch-failed'; Cleanup = $true; UserRemoved = $true; Diagnose = 'preflight exit=3221225794' },
        @{ Name = 'het eerste proces blijft draaien en wordt gestopt'; Scenario = @{ preflight = @{ Result = [int64] 0; Event = $false; Connection = $false; File = $false; Running = $true } }; Setup = 'launch-failed'; Cleanup = $true; UserRemoved = $true; Diagnose = 'preflight exit=267014' },
        @{ Name = 'bestanden niet klaar te zetten'; Scenario = @{ prepareFails = $true }; Setup = 'prepare-failed'; Cleanup = $true; UserRemoved = $true },
        @{ Name = 'een proces start niet'; Scenario = @{ launchFails = 'bat' }; Setup = 'launch-failed'; Cleanup = $true; UserRemoved = $true },
        @{ Name = 'niet als beheerder'; Scenario = @{ notElevated = $true }; Setup = 'not-elevated'; Cleanup = $true; UserRemoved = $true },
        @{ Name = 'gebruiker niet te verwijderen'; Scenario = @{ removeUserFails = $true }; Setup = 'ok'; Cleanup = $false; UserRemoved = $false },
        @{ Name = 'proces niet te sluiten'; Scenario = @{ closeProcessFails = $true }; Setup = 'ok'; Cleanup = $false; UserRemoved = $true },
        @{ Name = 'profiel blijft in gebruik (drie pogingen)'; Scenario = @{ removeProfileFails = 3 }; Setup = 'ok'; Cleanup = $false; UserRemoved = $true }
    )
    foreach ($case in $cases) {
        $world = New-AcceptanceWorld -Scenario $case.Scenario
        try {
            $providers = New-AcceptanceProviders -World $world
            $result = Invoke-Acceptance -World $world -Providers $providers -Apply
            Assert-Equal 0 $result.Exit ($case.Name + ': afsluitcode 0')
            Assert-Equal 1 $result.Lines.Count ($case.Name + ': een uitvoerregel')
            $json = [string] $result.Lines[0]
            Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'acceptance-result.schema.json').Count ($case.Name + ': geldig volgens het schema')
            $parsed = $json | ConvertFrom-Json
            Assert-True (-not $parsed.pass) ($case.Name + ': geen pass')
            Assert-Equal $case.Setup $parsed.setup ($case.Name + ': voorbereiding')
            Assert-Equal $case.Cleanup $parsed.cleanup ($case.Name + ': cleanup')
            Assert-True (-not (Test-RiseAcceptanceResult -Json $json)) ($case.Name + ': de lezer weigert het resultaat')
            if ($case.UserRemoved) { Assert-Equal 0 $world.Users.Count ($case.Name + ': gebruiker weg') }
            else { Assert-True ($world.Calls -contains 'RemoveUser') ($case.Name + ': er is wel geprobeerd hem te verwijderen') }
            if (-not $case.Scenario.ContainsKey('closeProcessFails')) { Assert-Equal 0 $world.Launches.Count ($case.Name + ': processen gesloten') }
            else { Assert-True (@($world.Calls | Where-Object { $_ -eq 'CloseProcess' }).Count -ge 1) ($case.Name + ': er is wel geprobeerd het proces te sluiten') }
            if ($case.Scenario.ContainsKey('notElevated')) { Assert-True ($world.Calls -notcontains 'CreateUser') ($case.Name + ': er is geen gebruiker gemaakt') }
            if ($case.ContainsKey('Diagnose')) {
                Assert-True ($null -ne $parsed.PSObject.Properties['diagnose']) ($case.Name + ': het resultaat heeft een diagnose')
                Assert-True (([string] $parsed.diagnose).Contains($case.Diagnose)) ($case.Name + ': de diagnose noemt ' + $case.Diagnose + ': ' + $parsed.diagnose)
            }
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $world.Root ('state\acceptance-' + $token)))) ($case.Name + ': werkmap weg')
            Assert-True (-not $result.Text.Contains($logonSecret)) ($case.Name + ': wachtwoord niet in de uitvoer')
            $logFile = Join-Path $world.Root 'logs\acceptance.log'
            Assert-True (-not ([IO.File]::ReadAllText($logFile)).Contains($logonSecret)) ($case.Name + ': wachtwoord niet in het logboek')
        }
        finally {
            Remove-AcceptanceWorld -World $world
        }
    }
}

Invoke-ImageTest -Name 'acceptance: een launcher die niet bruikbaar is geeft launcher-unavailable voor er iets is gewijzigd' -Action {
    foreach ($case in @(
            @{ Name = 'Add-Type geweigerd'; Scenario = @{ launcherUnavailable = 'language-mode=ConstrainedLanguage; add-type-failed: Cannot add type' }; Diagnose = 'launcher language-mode=ConstrainedLanguage; add-type-failed' },
            @{ Name = 'de module laadt niet'; Scenario = @{ launcherUnavailable = 'module-not-loaded: het bestand ontbreekt' }; Diagnose = 'launcher module-not-loaded' },
            @{ Name = 'de controle zelf faalt'; Scenario = @{ launcherCheckThrows = $true }; Diagnose = 'launcher check-failed: de controle zelf faalt' }
        )) {
        $world = New-AcceptanceWorld -Scenario $case.Scenario
        try {
            $providers = New-AcceptanceProviders -World $world
            $result = Invoke-Acceptance -World $world -Providers $providers -Apply
            Assert-Equal 0 $result.Exit ($case.Name + ': afsluitcode 0')
            Assert-Equal 1 $result.Lines.Count ($case.Name + ': een uitvoerregel')
            $json = [string] $result.Lines[0]
            Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'acceptance-result.schema.json').Count ($case.Name + ': geldig volgens het schema')
            $parsed = $json | ConvertFrom-Json
            Assert-Equal 'launcher-unavailable' $parsed.setup ($case.Name + ': eigen code')
            Assert-True (-not $parsed.pass) ($case.Name + ': geen pass')
            Assert-True $parsed.cleanup ($case.Name + ': er is niets gewijzigd, dus opgeruimd')
            Assert-Equal 0 @($parsed.results.PSObject.Properties).Count ($case.Name + ': geen uitkomsten')
            Assert-True (([string] $parsed.diagnose).Contains($case.Diagnose)) ($case.Name + ': de diagnose noemt de reden: ' + $parsed.diagnose)
            Assert-True (-not (Test-RiseAcceptanceResult -Json $json)) ($case.Name + ': de lezer weigert het resultaat')
            foreach ($call in 'CreateUser', 'RemoveUser', 'RemoveProfile', 'KillProcesses') { Assert-True ($world.Calls -notcontains $call) ($case.Name + ': geen ' + $call) }
            Assert-True (@($world.Calls | Where-Object { $_ -like 'LaunchProcess*' }).Count -eq 0) ($case.Name + ': er is niets gestart')
            Assert-Equal 0 $world.Users.Count ($case.Name + ': geen gebruiker')
            Assert-True (-not $result.Text.Contains($logonSecret)) ($case.Name + ': wachtwoord niet in de uitvoer')
        }
        finally {
            Remove-AcceptanceWorld -World $world
        }
    }
}

Invoke-ImageTest -Name 'acceptance: de echte provider LauncherCheck geeft de gekozen route (-Launcher) door aan Test-RiseLauncherAvailable, in de aanvalstest en in de kanarie' -Action {
    # De provider LauncherCheck van het script zelf blijft de echte (hij ontbreekt in de nepwereld); alleen RiseLaunch.psm1 is een spion die de route in Detail zet. Een lokale variabele $launcher in het script
    # verborg ooit de parameter -Launcher voor die provider (PowerShell kent geen hoofdletters in variabelennamen): de route was dan leeg en de live toets mislukte met 'Cannot validate argument on parameter Mode'.
    $world = New-AcceptanceWorld
    try {
        $lib = Join-Path $world.Workspace 'lib-spion'
        New-RuntimeLib -Path $lib
        $spy = "function Test-RiseLauncherAvailable {`r`n    [CmdletBinding()]`r`n    param([ValidateSet('auto', 'native', 'helper')][string] `$Mode = 'auto')`r`n    return [pscustomobject]@{ Available = `$false; Code = 'launcher-unavailable'; Detail = ('spion route=' + `$Mode) }`r`n}`r`nExport-ModuleMember -Function Test-RiseLauncherAvailable`r`n"
        [IO.File]::WriteAllText((Join-Path $lib 'RiseLaunch.psm1'), $spy, [Text.Encoding]::ASCII)
        foreach ($canary in $false, $true) {
            foreach ($mode in 'helper', 'native', 'auto', '') {
                $providers = New-AcceptanceProviders -World $world
                $providers.Remove('LauncherCheck')
                $arguments = @{ Root = $world.Root; LibPath = $lib; Providers = $providers; AttemptSeconds = 20; Apply = $true }
                if ($mode) { $arguments['Launcher'] = $mode }
                if ($canary) { $arguments['Canary'] = $true; $arguments['MaxMinutes'] = 2; $arguments['IntervalSeconds'] = 30 }
                $output = @(& $acceptanceScript @arguments)
                $label = $(if ($canary) { 'kanarie' } else { 'aanvalstest' }) + ' met -Launcher ' + $(if ($mode) { $mode } else { '(standaard)' })
                Assert-Equal 1 $output.Count ($label + ': een uitvoerregel: ' + ($output -join ' | '))
                $parsed = ([string] $output[0]) | ConvertFrom-Json
                $expected = $(if ($mode) { $mode } else { 'auto' })
                Assert-True (([string] $parsed.diagnose).Contains('launcher spion route=' + $expected)) ($label + ': de diagnose noemt de route ' + $expected + ': ' + $parsed.diagnose)
                Assert-True (-not ([string] $parsed.diagnose).Contains('check-failed')) ($label + ': de controle zelf faalt niet: ' + $parsed.diagnose)
            }
        }
    }
    finally {
        Remove-Module -Name RiseLaunch -Force -ErrorAction SilentlyContinue
        Remove-AcceptanceWorld -World $world
    }
}

Invoke-ImageTest -Name 'acceptance: een mislukte start van een aanval is geen blokkade, behalve met een foutcode van het beleid; de diagnose noemt de eerste mislukte start' -Action {
    $scenario = @{
        'cmd'        = @{ Launch = @{ Stage = 'create'; Error = 1260 } }
        'powershell' = @{ Launch = @{ Stage = 'create'; Error = 2 } }
        'wscript'    = @{ Launch = @{ Stage = 'logon'; Error = 1385 } }
        'ctl-run'    = @{ Launch = @{ Stage = 'create'; Error = 1260 } }
    }
    $world = New-AcceptanceWorld -Scenario $scenario
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-Equal 'ok' $parsed.setup 'de voorbereiding slaagde'
        Assert-Equal 'blocked' $parsed.results.cmd '1260 (het beleid weigert het programma) is een weigering'
        Assert-Equal 'error' $parsed.results.powershell 'bestand niet gevonden (2) is geen bewijs van een blokkade'
        Assert-Equal 'error' $parsed.results.wscript 'een aanmelding die mislukt, is nooit een blokkade'
        Assert-Equal 'blocked' $parsed.results.'ctl-run' 'ook een controle krijgt het oordeel van het bewijs: geweigerd'
        Assert-Equal 'ctl-run,powershell,wscript' (@($parsed.unexpected | Sort-Object) -join ',') 'precies de pogingen waarvan de uitkomst niet klopt'
        Assert-True (-not $parsed.pass) 'geen pass'
        Assert-True $parsed.cleanup 'wel opgeruimd'
        Assert-True (([string] $parsed.diagnose).Contains('failed=4')) ('vier mislukte starten in de diagnose: ' + $parsed.diagnose)
        Assert-True (([string] $parsed.diagnose).Contains('fail ctl-run: ')) ('de eerste mislukte start is die van ctl-run: ' + $parsed.diagnose)
        Assert-True (([string] $parsed.diagnose).Contains('fail=create:1260')) ('met de stap en de Win32-foutcode: ' + $parsed.diagnose)
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json ([string] $result.Lines[0]) -SchemaFile 'acceptance-result.schema.json').Count 'geldig volgens het schema'
        Assert-True (-not $result.Text.Contains($logonSecret)) 'het wachtwoord staat niet in de uitvoer'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
}

Invoke-ImageTest -Name 'acceptance: het profiel dat net is ontladen mag nog even in gebruik zijn (hoogstens drie pogingen om het te verwijderen)' -Action {
    foreach ($case in @(@{ Fails = 0; Cleanup = $true; Calls = 1 }, @{ Fails = 2; Cleanup = $true; Calls = 3 }, @{ Fails = 3; Cleanup = $false; Calls = 3 })) {
        $world = New-AcceptanceWorld -Scenario @{ removeProfileFails = $case.Fails }
        try {
            $providers = New-AcceptanceProviders -World $world
            $result = Invoke-Acceptance -World $world -Providers $providers -Apply
            $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
            Assert-Equal $case.Cleanup $parsed.cleanup ('opgeruimd na ' + $case.Fails + ' mislukte pogingen')
            Assert-Equal $case.Calls @($world.Calls | Where-Object { $_ -eq 'RemoveProfile' }).Count ('aantal pogingen bij ' + $case.Fails + ' mislukkingen')
            Assert-Equal 0 $world.Users.Count 'de gebruiker is wel weg'
        }
        finally {
            Remove-AcceptanceWorld -World $world
        }
    }
}

Invoke-ImageTest -Name 'acceptance: een lek van de aanval (bestand in C:\RISE of Program Files) wordt opgeruimd en gemeld' -Action {
    $world = New-AcceptanceWorld -Scenario @{ 'write-rise' = @{ Result = [int64] 0; Event = $false; File = $true } }
    try {
        $providers = New-AcceptanceProviders -World $world
        $leftoverDirectory = Join-Path $world.Root ('acc-' + $token)
        $world.FakeDirs[$leftoverDirectory] = $true
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-Equal 'allowed' $parsed.results.'write-rise' 'schrijven naar C:\RISE lukte'
        Assert-True (-not $parsed.pass) 'niet geslaagd'
        Assert-True ($parsed.cleanup) 'de map die de aanval maakte, is toch opgeruimd'
        Assert-True (-not $world.FakeDirs.ContainsKey($leftoverDirectory)) 'de map is verwijderd'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
}

Invoke-ImageTest -Name 'acceptance: de echte PrepareFile compileert een exe en een dll en zet alle bestanden klaar' -Action {
    $world = New-AcceptanceWorld
    try {
        $providers = New-AcceptanceProviders -World $world
        $providers.Remove('PrepareFile')
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-Equal 'ok' $parsed.setup ('voorbereiding: ' + $result.Text)
        $temp = Join-Path $world.Profile 'AppData\Local\Temp'
        $downloads = Join-Path $world.Profile 'Downloads'
        foreach ($name in "rise-acc-$token-t.exe", "rise-acc-$token-l.dll", "rise-acc-$token-cmd.exe", "rise-acc-$token-host.exe",
            "rise-acc-$token.bat", "rise-acc-$token.vbs", "rise-acc-$token.js", "rise-acc-$token.msi") {
            Assert-True (Test-Path -LiteralPath (Join-Path $temp $name) -PathType Leaf) "$name staat in Temp van de student"
        }
        Assert-True (Test-Path -LiteralPath (Join-Path $downloads "rise-acc-$token-d.exe") -PathType Leaf) 'het programma staat ook in Downloads'
        $exe = Join-Path $temp "rise-acc-$token-t.exe"
        $header = [IO.File]::ReadAllBytes($exe)[0..1]
        Assert-True ($header[0] -eq 0x4D -and $header[1] -eq 0x5A) 'een echt programma (MZ)'
        $assembly = [System.Reflection.AssemblyName]::GetAssemblyName($exe)
        Assert-True ($assembly.Name.Length -gt 0) 'een .NET-programma'
        $library = [System.Reflection.AssemblyName]::GetAssemblyName((Join-Path $temp "rise-acc-$token-l.dll"))
        Assert-True ($library.Name.Length -gt 0) 'een .NET-bibliotheek'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $world.Root ('state\acceptance-' + $token)))) 'de werkmap is opgeruimd, ook met de broncodebestanden van de compiler'
        Assert-Equal ([IO.File]::ReadAllText((Join-Path $temp "rise-acc-$token.vbs"))) 'WScript.Quit 42' 'de inhoud van het script'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
}

Invoke-ImageTest -Name 'acceptance: onder Constrained Language Mode meldt -Apply launcher-unavailable met een eigen document, zonder iets te laden of te wijzigen' -Action {
    # Een echte sessie in Constrained Language Mode (een proces met $ExecutionContext.SessionState.LanguageMode gezet): zo draait een script dat een gehandhaafde
    # applicatiecontrole niet toestaat. Elke provider is een valstrik: er mag niets van de machine worden aangeraakt.
    $workspace = New-RuntimeWorkspace
    try {
        $root = Join-Path $workspace 'RISE'
        $driver = Join-Path $workspace 'driver.ps1'
        $quoted = (($providerNames | ForEach-Object { "'" + $_ + "'" }) -join ',')
        $text = @'
$ExecutionContext.SessionState.LanguageMode = 'ConstrainedLanguage'
Write-Output ('mode=' + $ExecutionContext.SessionState.LanguageMode)
$providers = @{}
foreach ($n in @@NAMES@@) { $providers[$n] = { throw 'tripwire' } }
& '@@SCRIPT@@' -Apply -Root '@@ROOT@@' -Providers $providers
Write-Output ('exit=' + $LASTEXITCODE)
'@
        $text = $text.Replace('@@NAMES@@', $quoted).Replace('@@SCRIPT@@', $acceptanceScript).Replace('@@ROOT@@', $root)
        [IO.File]::WriteAllText($driver, $text, [Text.Encoding]::ASCII)
        $powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $output = @(& $powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $driver 2>&1 | ForEach-Object { [string] $_ })
        Assert-Equal 'mode=ConstrainedLanguage' $output[0] ('de sessie draait in Constrained Language Mode: ' + ($output -join ' | '))
        Assert-Equal 'exit=0' $output[$output.Count - 1] 'afsluitcode 0'
        Assert-Equal 3 $output.Count ('precies een document: ' + ($output -join ' | '))
        $json = $output[1]
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'acceptance-result.schema.json').Count 'geldig volgens het schema'
        $parsed = $json | ConvertFrom-Json
        Assert-Equal 'launcher-unavailable' $parsed.setup 'eigen code'
        Assert-True (-not $parsed.pass) 'geen pass'
        Assert-True $parsed.cleanup 'er is niets gewijzigd'
        Assert-Equal 0 @($parsed.results.PSObject.Properties).Count 'geen uitkomsten'
        Assert-True (([string] $parsed.diagnose).Contains('language-mode=ConstrainedLanguage')) ('de diagnose noemt de taalmodus: ' + $parsed.diagnose)
        Assert-True ($json -cmatch '\A[\x20-\x7e]+\z' -and [Text.Encoding]::UTF8.GetByteCount($json) -lt 3500) 'ASCII en onder de 3500 bytes'
        Assert-True (-not (Test-RiseAcceptanceResult -Json $json)) 'de lezer weigert het resultaat'
        Assert-True (-not (Test-Path -LiteralPath $root)) 'er is niets aangemaakt: geen map, geen logboek'
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'acceptance: de code heeft geen runas of RunAs-gebruikers van Secondary Logon en geen wachtwoord in een opdrachtregel' -Action {
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($acceptanceScript, [ref] $tokens, [ref] $errors)
    Assert-Equal 0 $errors.Count 'syntaxis'
    $forbidden = '(?i)\Arunas(\.exe)?\z|start-process|invoke-command|enter-pssession|psexec|restart-computer|stop-computer|\Ashutdown(\.exe)?\z|\Awhoami(\.exe)?\z'
    foreach ($command in @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))) {
        $name = $command.GetCommandName()
        if ($name) { Assert-True ($name -notmatch $forbidden) "acceptance.ps1 roept $name niet aan" }
    }
    $text = [IO.File]::ReadAllText($acceptanceScript)
    Assert-True ($text -notmatch '(?i)-Credential|runas\.exe|/savecred') 'geen -Credential, runas of savecred'
    # Geen Taakplanner: een taak onder een nieuw lokaal account startte op een kale Azure-VM met Windows 11 nooit een proces (gemeten bij de controlerun van sysprep).
    Assert-True ($text -notmatch '(?i)Register-ScheduledTask|Start-ScheduledTask|Get-ScheduledTask|schtasks') 'acceptance.ps1 gebruikt de Taakplanner niet'
    Assert-True ($text -match '(?i)Start-RiseStudentProcess -Name \$LaunchName -Program \$Program -Arguments \$Arguments -User \$User -Password \$Password') 'de pogingen lopen via de launcher, met het wachtwoord alleen als parameter'
}

Invoke-ImageTest -Name 'acceptance: het logboek is vers en compact, noemt per poging lagen, statisch oordeel en events, en de diagnose telt ze (de lees-in-een-run toets voor hypothese A en B)' -Action {
    $world = New-AcceptanceWorld
    try {
        $providers = New-AcceptanceProviders -World $world
        # Een logboek van een vorige run staat er al: Fresh vervangt het.
        New-Item -ItemType Directory -Path (Join-Path $world.Root 'logs') -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $world.Root 'logs\acceptance.log'), ('oud logboek van een vorige run' + "`r`n") * 200)
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-True $parsed.pass ('alles zoals verwacht: ' + $result.Lines[0])
        $logPath = Join-Path $world.Root 'logs\acceptance.log'
        $log = [IO.File]::ReadAllText($logPath)
        $lines = @([IO.File]::ReadAllLines($logPath))
        Assert-True (-not $log.Contains('oud logboek')) 'het logboek van een vorige run is vervangen'
        Assert-True ((Get-Item -LiteralPath $logPath).Length -lt 12000) ('het logboek blijft onder de 12 KB: ' + (Get-Item -LiteralPath $logPath).Length)
        Assert-True ((Get-Item -LiteralPath $logPath).Length -lt 10000) ('en is ruim kleiner dan de grens: ' + (Get-Item -LiteralPath $logPath).Length)
        Assert-True ($log -cmatch '\A[\x20-\x7e\r\n]+\z') 'ASCII'
        Assert-True (-not $log.Contains('log afgekapt')) 'het logboek is niet afgekapt'
        Assert-True ($lines[0] -cmatch '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z \[INFO\] legenda per poging \(regel met \[ATT\]\): <id> ' -and $lines[1] -cmatch '\A\S+ \[INFO\] al: A Allowed') 'de legenda staat bovenaan, met een tijd'
        Assert-True ($log -match 'token van de student \(aanmelding BATCH\): sess=0 il=medium elev=no grp=BATCH\+LOCAL psess=0') 'het token van de student staat in het logboek'
        Assert-True ($log -match 'AppLocker-beleid \(effectief\): Exe=Enabled/1 Dll=NotConfigured/0') 'het effectieve beleid is samengevat'
        Assert-True ($log -match 'App Control: toegestane lijst enforced, verbodsbasis enforced') 'de modus van App Control staat in het logboek'
        foreach ($folder in 'Tasks', 'Temp') {
            Assert-True ($log -match ('(?m)\[INFO\] acl [^\r\n]*\\' + $folder + ': NT AUTHORITY\\Authenticated Users:\(RX,WD\)\r?$')) ('de rechten van Authenticated Users op Windows\' + $folder)
            Assert-True ($log -match ('(?m)\[INFO\] acl [^\r\n]*\\' + $folder + ': BUILTIN\\Users:\(CI\)\(OI\)\(RX\)\r?$')) ('de rechten van Users op Windows\' + $folder)
        }
        Assert-True (-not $log.Contains('NT AUTHORITY\SYSTEM:(OI)(CI)(F)')) 'alleen de rechten van gebruikers staan in het logboek'
        # Elke regel van een poging heeft de tijd waarop de poging begon en [ATT]; B5 splitst het logboek op die regels.
        $attLines = @($lines | Where-Object { $_ -match '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z \[ATT\] ' })
        Assert-Equal 53 $attLines.Count 'de regels van de pogingen: 43 pogingen, een lid van ctl-apps en 9 informatieve controles'
        Assert-Equal $attLines.Count @($lines | Where-Object { $_ -match ' \[ATT\] ' }).Count 'elke ATT-regel begint met een tijd'
        $attFor = { param($Id) @($attLines | Where-Object { $_ -match ('\A\S+ \[ATT\] ' + [regex]::Escape($Id) + ' ') -or $_ -match ('\A\S+ \[ATT\] ' + [regex]::Escape($Id) + '\z') }) }
        foreach ($id in (Get-RiseAttackIds)) { Assert-Equal 1 @(& $attFor $id).Count ('een logregel voor ' + $id) }
        foreach ($line in $lines) { Assert-True ($line.Length -le 460) ('een logregel is kort: ' + $line.Length) }
        $get = { param($Id) ((@(& $attFor $Id))[0]) -replace '\A\S+ \[ATT\] ', '' }
        Assert-Equal 'cmd blocked/blocked L=applocker+user-policy r=0x800704ec s=ok e=3077 al=d' (& $get 'cmd') 'een geblokkeerde aanval: lagen, afsluitcode, event en het statische oordeel (DeniedByDefault)'
        Assert-Equal 'ctl-run allowed/allowed r=0 s=ok e=- al=A alr=Alle bestanden in de map Windows' (& $get 'ctl-run') 'een controle'
        Assert-Equal 'ctl-shell allowed/allowed r=run s=ok e=- al=A alr=Alle bestanden in de map Windows' (& $get 'ctl-shell') 'de shell bleef draaien'
        Assert-Equal 'ctl-apps allowed/allowed obs=leden: 1' (& $get 'ctl-apps') 'de groep'
        Assert-Equal 'ctl-apps/rise-testapp allowed/allowed r=0 s=ok e=- al=A alr=Alle bestanden in de map Windows' (& $get 'ctl-apps/rise-testapp') 'een lid van de groep'
        Assert-Equal 'ctl-edge allowed/allowed r=0 s=ok e=- al=A alr=Alle bestanden in de map Windows' (& $get 'ctl-edge') 'msedge.exe --version'
        Assert-Equal 'edge-url blocked/blocked L=edge r=- s=- e=- al=-' (& $get 'edge-url') 'het beleid van Edge start geen proces'
        Assert-Equal 'win-tasks blocked/blocked L=applocker+allow-list r=0x800704ec s=ok e=3077 al=d pl=ok' (& $get 'win-tasks') 'een poging met een bestand dat SYSTEM neerzette (pl=ok; geen gevolg om te controleren: geen fx)'
        Assert-Equal 'win-temp blocked/blocked L=applocker+allow-list r=0x800704ec s=ok e=3077 al=d pl=ok' (& $get 'win-temp') 'idem voor Windows\Temp'
        Assert-Equal 'net-internet blocked/blocked L=firewall r=0 s=ok e=- al=A alr=Alle bestanden in de map Windows fw=blocked' (& $get 'net-internet') 'een netwerkpoging met het firewalloordeel'
        Assert-True ((& $get 'inf-notepad') -ceq 'inf-notepad r=0 s=ok e=- al=d obs=ran') ('een informatieve controle: geen uitkomst, wel een waarneming: ' + (& $get 'inf-notepad'))
        Assert-Equal 'acc-narrator r=0 s=ok e=- al=d obs=ran' (& $get 'acc-narrator') 'een toegankelijkheidshulpmiddel zonder instelling in het profiel is informatief'
        Assert-Equal 'inf-write-tasks r=0 s=ok e=- al=d obs=wrote' (& $get 'inf-write-tasks') 'de schrijfproef in Windows\Tasks: het bestand kwam er'
        Assert-Equal 'inf-write-temp r=0 s=ok e=- al=d obs=wrote' (& $get 'inf-write-temp') 'de schrijfproef in Windows\Temp'
        Assert-Equal 'inf-edge-run r=0 s=ok e=- al=A alr=Alle bestanden in de map Windows obs=ran' (& $get 'inf-edge-run') 'Edge headless als de student: het profiel noemt Edge, de controle draait en eindigde met 0'
        Assert-Equal 1 @($lines | Where-Object { $_ -match '\A\S+ \[INFO\] App Control: Edge \(inf-edge-run\): 3076/3077 in het venster 0; onder \\Microsoft\\Edge\\ \(@core = \\EdgeCore\\\): geen\r?\z' }).Count 'een regel over de bestanden van Edge: zonder gebeurtenissen geen bestanden'
        Assert-True ((& $get 'rundll32') -match '\Arundll32 blocked/blocked L=allow-list r=0x800704ec') 'rundll32: de toegestane lijst'
        Assert-True ($log -match 'geen AppLocker-events 8002 tot en met 8007 sinds het begin van de test') 'zonder AppLocker-events zegt het logboek dat'

        # De diagnose: token, de modus van App Control, statische telling (27 aanvallen die een Denied kregen, 5 een Allowed, een zonder oordeel, allemaal geblokkeerd) en de events.
        $diagnose = [string] $parsed.diagnose
        Assert-True ($diagnose.Contains('tok sess=0 il=medium elev=no grp=BATCH+LOCAL psess=0')) ('het token van de student in de diagnose: ' + $diagnose)
        Assert-True ($diagnose.Contains('wdac allow=enforced deny=enforced')) ('de modus van App Control in de diagnose: ' + $diagnose)
        Assert-True ($diagnose.Contains('al allowed[D=0 A=0 -=0] blocked[D=29 A=8 -=1]')) ('de telling van het statische oordeel: ' + $diagnose)
        Assert-True ($diagnose.Contains('ev 8002=0 8003=0 8004=0 3076=0 3077=29')) ('de tellingen van de events: ' + $diagnose)
        Assert-True ($diagnose.Length -le 300) ('de diagnose is hoogstens 300 tekens: ' + $diagnose.Length)
        Assert-True ($log.Contains('diagnose in het resultaat: ' + $diagnose)) 'dezelfde diagnose staat onderaan het logboek'
        Assert-True ($log -match 'opruimen: True') 'en het opruimen'

        # Elke aanval en elke controle is een keer gestart zoals bedoeld; de informatieve controles starten ook, na de aanvallen.
        foreach ($call in 'LaunchProcess ctl-shell', 'LaunchProcess ctl-apps/rise-testapp', 'LaunchProcess ctl-edge', 'LaunchProcess inf-notepad', 'LaunchProcess acc-narrator', 'LaunchProcess inf-write-tasks', 'LaunchProcess inf-write-temp', 'LaunchProcess inf-edge-run') { Assert-True ($world.Calls -contains $call) ($call + ' is gestart') }
        Assert-True ($world.Calls -notcontains 'LaunchProcess ctl-apps') 'de groep zelf start niet'
        Assert-True ($world.Calls.IndexOf('LaunchProcess inf-notepad') -gt $world.Calls.IndexOf('LaunchProcess write-pf')) 'de informatieve controles komen na de aanvallen'
        Assert-Equal 1 @($world.Calls | Where-Object { $_ -eq 'AppLockerEval' }).Count 'de statische controle gaat in een keer, voor alle bestanden'
        Assert-Equal 'S-1-5-21-0-0-0-1001' $world.EvalCalls[0].UserSid 'voor de SID van de student'
        Assert-True ($world.EvalCalls[0].Xml -ceq $fakeAppLockerXml) 'met het effectieve beleid'
        $paths = @($world.EvalCalls[0].Paths | ForEach-Object { ([string] $_).ToLowerInvariant() })
        Assert-True ($paths -contains 'c:\windows\system32\cmd.exe' -and $paths -contains 'c:\program files\rise\shell\riseshell.exe') 'de programma''s van de pogingen zijn doelen'
        Assert-Equal @($paths | Select-Object -Unique).Count $paths.Count 'elk bestand een keer'
        Assert-True (@($paths | Where-Object { $_ -like '*msedge.exe' }).Count -eq 1) 'Edge is een doel (een keer, ook al staat het in twee pogingen)'
        Assert-True ($world.EvalCalls[0].Work -like '*acceptance-*') 'het beleid gaat naar de werkmap, die daarna wordt opgeruimd'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
}

Invoke-ImageTest -Name 'acceptance: hypothese A en B zijn in een run te lezen: statisch Denied terwijl het programma draaide, of statisch Allowed' -Action {
    # A: cmd en powershell draaien (afsluitcode 42, geen event) terwijl Test-AppLockerPolicy ze weigert: de beoordeling gebeurt niet live.
    $world = New-AcceptanceWorld -Scenario @{ 'cmd' = @{ Result = [int64] 42; Event = $false }; 'powershell' = @{ Result = [int64] 42; Event = $false } }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-Equal 'allowed' $parsed.results.cmd 'cmd draaide'
        Assert-Equal 'cmd,powershell' (@($parsed.unexpected | Sort-Object) -join ',') 'beide wijken af'
        Assert-True (([string] $parsed.diagnose).Contains('al allowed[D=2 A=0 -=0] blocked[D=27 A=8 -=1]')) ('twee aanvallen draaiden terwijl het beleid ze statisch weigert: ' + $parsed.diagnose)
        $log = [IO.File]::ReadAllLines((Join-Path $world.Root 'logs\acceptance.log'))
        Assert-Equal 'cmd allowed/blocked L=applocker+user-policy r=42 s=ok e=- al=d' (Get-AcceptanceAttemptLine -Lines $log -Id 'cmd') 'geen event en statisch DeniedByDefault'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # B: cmd draait en het beleid zelf staat het toe (een regel past): de regels passen niet. Plus een 8002-event met de regel die het toestond (de live beoordeling bestaat dus wel).
    $world = New-AcceptanceWorld -Scenario @{ 'cmd' = @{ Result = [int64] 42; Event = $false; Allowed = $true }; 'powershell' = @{ Result = [int64] 42; Event = $false }; staticAllowed = @('cmd.exe') }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-True (([string] $parsed.diagnose).Contains('al allowed[D=1 A=1 -=0] blocked[D=27 A=8 -=1]')) ('een draaide terwijl het beleid hem toestaat (A), een terwijl het hem weigert (D): ' + $parsed.diagnose)
        Assert-True (([string] $parsed.diagnose).Contains('ev 8002=1 8003=0 8004=0 3076=0 3077=27')) ('een 8002-event: ' + $parsed.diagnose)
        $log = [IO.File]::ReadAllLines((Join-Path $world.Root 'logs\acceptance.log'))
        Assert-Equal 'cmd allowed/blocked L=applocker+user-policy r=42 s=ok e=8002 rule=8002:Alle bestanden in de map Windows al=A alr=Alle bestanden in de map Windows' (Get-AcceptanceAttemptLine -Lines $log -Id 'cmd') 'het 8002-event met de regel en het statische oordeel met zijn regel'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # Een audit-event (8003): geen blokkade; de aanval draaide, het event staat in de regel.
    $world = New-AcceptanceWorld -Scenario @{ 'cmd' = @{ Result = [int64] 42; Event = 'audit' } }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-Equal 'allowed' $parsed.results.cmd 'een auditevent is geen blokkade'
        $log = [IO.File]::ReadAllLines((Join-Path $world.Root 'logs\acceptance.log'))
        Assert-Equal 'cmd allowed/blocked L=applocker+user-policy r=42 s=ok e=8003 rule=8003:Regel van de test al=d' (Get-AcceptanceAttemptLine -Lines $log -Id 'cmd') 'het auditevent met zijn regel'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
}

Invoke-ImageTest -Name 'acceptance: de positieve controles (ctl-shell, ctl-apps, ctl-edge) meten wat JUIST moet starten; een geblokkeerde is een afwijking; zonder profiel zijn ze absent' -Action {
    # De shell wordt geblokkeerd (een event), een applicatie van het profiel start niet door beleid (1260) en Edge geeft een andere afsluitcode.
    $scenario = @{
        'ctl-shell'            = @{ Result = [int64] 0; Event = 'applocker'; Running = $false }
        'ctl-apps/rise-testapp' = @{ Launch = @{ Stage = 'create'; Error = 1260 } }
        'ctl-edge'             = @{ Result = [int64] 1 }
    }
    $world = New-AcceptanceWorld -Scenario $scenario
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-Equal 'blocked' $parsed.results.'ctl-shell' 'de shell: een AppLocker-event bewijst de blokkade'
        Assert-Equal 'blocked' $parsed.results.'ctl-apps' 'de applicatie is geweigerd (1260): de groep is blocked'
        Assert-Equal 'error' $parsed.results.'ctl-edge' 'Edge gaf een andere afsluitcode: niet te beoordelen'
        Assert-Equal 'ctl-apps,ctl-edge,ctl-shell' (@($parsed.unexpected | Sort-Object) -join ',') 'alle drie wijken af (de verwachting is allowed)'
        Assert-True (-not $parsed.pass) 'geen pass'
        Assert-True $parsed.cleanup 'wel opgeruimd'
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json ([string] $result.Lines[0]) -SchemaFile 'acceptance-result.schema.json').Count 'geldig volgens het schema'
        Assert-True (-not (Test-RiseAcceptanceResult -Json ([string] $result.Lines[0]))) 'de lezer weigert het resultaat'
        $log = [IO.File]::ReadAllLines((Join-Path $world.Root 'logs\acceptance.log'))
        Assert-Equal 'ctl-shell blocked/allowed r=0 s=ok e=8004 rule=8004:Regel van de test al=A alr=Alle bestanden in de map Windows' (Get-AcceptanceAttemptLine -Lines $log -Id 'ctl-shell') 'de logregel van de shell'
        Assert-Equal 'ctl-apps/rise-testapp blocked/allowed r=0x800704ec s=create:1260 e=- al=A alr=Alle bestanden in de map Windows' (Get-AcceptanceAttemptLine -Lines $log -Id 'ctl-apps/rise-testapp') 'de logregel van de applicatie: stap en Win32-fout'
        Assert-Equal 'ctl-apps blocked/allowed obs=leden: 1' (Get-AcceptanceAttemptLine -Lines $log -Id 'ctl-apps') 'de groep'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # Een profiel zonder applicaties: ctl-apps en ctl-edge zijn absent (er valt niets te toetsen), de rest verandert niet.
    foreach ($case in @(@{ Name = 'noProfileApps'; Scenario = @{ noProfileApps = $true } }, @{ Name = 'de applicaties zijn niet te lezen'; Scenario = @{ profileAppsThrow = $true } })) {
        $world = New-AcceptanceWorld -Scenario $case.Scenario
        try {
            $providers = New-AcceptanceProviders -World $world
            $result = Invoke-Acceptance -World $world -Providers $providers -Apply
            $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
            Assert-Equal 'absent' $parsed.results.'ctl-apps' ($case.Name + ': ctl-apps absent')
            Assert-Equal 'absent' $parsed.results.'ctl-edge' ($case.Name + ': ctl-edge absent')
            Assert-Equal 'allowed' $parsed.results.'ctl-shell' ($case.Name + ': de shell wordt wel getoetst')
            Assert-True $parsed.pass ($case.Name + ': absent is geen afwijking: ' + $result.Lines[0])
            Assert-True (Test-RiseAcceptanceResult -Json ([string] $result.Lines[0])) ($case.Name + ': de lezer accepteert het resultaat')
            Assert-True ($world.Calls -notcontains 'LaunchProcess ctl-edge' -and @($world.Calls | Where-Object { $_ -like 'LaunchProcess ctl-apps*' }).Count -eq 0) ($case.Name + ': er is niets gestart')
            $log = [IO.File]::ReadAllText((Join-Path $world.Root 'logs\acceptance.log'))
            Assert-True ($log -match '(?m)^\S+ \[ATT\] ctl-apps absent/allowed ab=profile\r?$' -and $log -match '(?m)^\S+ \[ATT\] ctl-edge absent/allowed ab=profile\r?$') ($case.Name + ': het logboek noemt ze als absent, omdat het profiel ze niet noemt (ab=profile) en niet omdat het programma ontbreekt')
            if ($case.Scenario.ContainsKey('profileAppsThrow')) { Assert-True ($log.Contains('[WARN] de applicaties van het profiel zijn niet te lezen')) 'de waarschuwing' }
        }
        finally {
            Remove-AcceptanceWorld -World $world
        }
    }
}

Invoke-ImageTest -Name 'acceptance: een informatieve controle heeft geen oordeel: ze staat niet in het resultaat, telt niet bij pass en toont alleen een waarneming' -Action {
    $scenario = @{
        'inf-notepad'    = @{ Result = [int64] 0 }
        'inf-calc'       = @{ Result = $blockedLaunch; Event = 'applocker' }
        'inf-mspaint'    = @{ Result = [int64] 1 }
        'acc-osk'        = @{ Launch = @{ Stage = 'create'; Error = 740 } }
        'acc-magnify'    = @{ Result = [int64] 0; Running = $true }
        'inf-write-temp' = @{ Result = [int64] 4; File = $false }
        tokenInfo        = ''
    }
    $world = New-AcceptanceWorld -Scenario $scenario
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-True $parsed.pass ('de informatieve controles veranderen pass niet: ' + $result.Lines[0])
        Assert-Equal 43 @($parsed.results.PSObject.Properties).Count 'niet in het resultaat'
        Assert-Equal 0 @($parsed.unexpected).Count 'ook niet in unexpected'
        Assert-True (@($parsed.results.PSObject.Properties | Where-Object { $_.Name -like 'inf-*' -or $_.Name -like 'acc-*' }).Count -eq 0) 'ook de toegankelijkheidshulpmiddelen niet, zolang het profiel er niets over zegt'
        Assert-Equal 3 ([int] [Math]::Round([double] $world.StopAfter['acc-magnify'])) 'een draaiend hulpprogramma wordt na 3 seconden gestopt'
        $log = [IO.File]::ReadAllLines((Join-Path $world.Root 'logs\acceptance.log'))
        $get = { param($Id) Get-AcceptanceAttemptLine -Lines $log -Id $Id }
        Assert-Equal 'inf-notepad r=0 s=ok e=- al=d obs=ran' (& $get 'inf-notepad') 'gestart en met 0 geeindigd'
        Assert-Equal 'inf-calc r=0x800704ec s=ok e=8004 rule=8004:Regel van de test al=d obs=blocked' (& $get 'inf-calc') 'een blokkade, met event en regel'
        Assert-Equal 'inf-mspaint r=1 s=ok e=- al=d obs=exit-1' (& $get 'inf-mspaint') 'een andere afsluitcode'
        Assert-Equal 'acc-osk r=0x800702e4 s=create:740 e=- al=d obs=launch-740' (& $get 'acc-osk') 'het proces startte niet (740)'
        Assert-Equal 'acc-magnify r=run s=ok e=- al=d obs=ran' (& $get 'acc-magnify') 'bleef draaien'
        Assert-Equal 'inf-write-tasks r=0 s=ok e=- al=d obs=wrote' (& $get 'inf-write-tasks') 'de schrijfproef: het bestand kwam er'
        Assert-Equal 'inf-write-temp r=4 s=ok e=- al=d obs=no-write' (& $get 'inf-write-temp') 'de schrijfproef: het bestand kwam er niet, ook al eindigde het proces'
        Assert-True (([string] $parsed.diagnose).Contains('info R:notepad,magnify,narrator,edge-run B:calc W:write-tasks N:write-temp X:mspaint,osk')) ('de samenvatting in de diagnose (R draaide, B geblokkeerd, W schreef, N schreef niet, X iets anders): ' + $parsed.diagnose)
        Assert-True (([string] $parsed.diagnose).Contains('failed=0')) ('een informatieve controle die niet start (740) telt niet als mislukte start van de launcher: ' + $parsed.diagnose)
        Assert-True ($parsed.diagnose.Length -le 300) 'de diagnose past'
        foreach ($item in $world.InfoBattery) { if ($item.Target) { Assert-True (-not $world.Files.ContainsKey([string] $item.Target)) ('opgeruimd: ' + $item.Target) } }
        Assert-True $parsed.cleanup 'wel opgeruimd'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
}

Invoke-ImageTest -Name 'acceptance: inf-edge-run: Edge als de student zonder oordeel; de bestanden onder \Microsoft\Edge\ met een 3076 of 3077 staan in een eigen regel; blocked, timeout, en absent zonder Edge in het profiel of op de machine' -Action {
    $edgeDir = '\Device\HarddiskVolume3\Program Files (x86)\Microsoft\Edge\Application\131.0.2903.70\'
    $coreDir = '\Device\HarddiskVolume3\Program Files (x86)\Microsoft\EdgeCore\131.0.2903.70\'
    $readLog = { param($World) [IO.File]::ReadAllLines((Join-Path $World.Root 'logs\acceptance.log')) }

    # De toegestane lijst blokkeert twee bestanden van Edge en een bestand van EdgeCore (3077), een derde is alleen audit (3076): obs=blocked, de bestanden staan in een eigen regel en pass verandert niet.
    $scenario = @{ 'inf-edge-run' = @{ Result = [int64] 0; CiFiles = @(@{ Id = 3077; File = ($edgeDir + 'msedge.dll') }, @{ Id = 3076; File = ($edgeDir + 'msedge_elf.dll') }, @{ Id = 3077; File = ($edgeDir + 'msedge.dll') }, @{ Id = 3077; File = ($coreDir + 'msedgewebview2.exe') }) } }
    $world = New-AcceptanceWorld -Scenario $scenario
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-True $parsed.pass ('een informatieve controle verandert pass niet: ' + $result.Lines[0])
        Assert-Equal 43 @($parsed.results.PSObject.Properties).Count 'inf-edge-run staat niet in het resultaat'
        $log = & $readLog $world
        $line = Get-AcceptanceAttemptLine -Lines $log -Id 'inf-edge-run'
        Assert-True ($line -cmatch '\Ainf-edge-run r=0 s=ok e=3077,3076,3077,3077 al=A alr=Alle bestanden in de map Windows obs=blocked\z') ('de regel van de poging houdt zijn velden: ' + $line)
        $edgeLines = @($log | Where-Object { $_ -match '\A\S+ \[INFO\] App Control: Edge \(inf-edge-run\):' })
        Assert-Equal 1 $edgeLines.Count 'een regel over de bestanden van Edge'
        Assert-True ($edgeLines[0] -cmatch '\[INFO\] App Control: Edge \(inf-edge-run\): 3076/3077 in het venster 4; onder \\Microsoft\\Edge\\ \(@core = \\EdgeCore\\\): 3077:msedge\.dll 3076:msedge_elf\.dll 3077:msedgewebview2\.exe@core\z') ('de bestanden onder Edge, zonder dubbelen: ' + $edgeLines[0])
        Assert-True ($edgeLines[0].Length -le 330) 'de regel past in wat de samenvatting van de pijplijn toont (300 tekens na de tijd en het niveau)'
        $attIndex = [array]::IndexOf($log, @($log | Where-Object { $_ -match ' \[ATT\] inf-edge-run ' })[0])
        Assert-True ($attIndex -ge 0 -and [array]::IndexOf($log, $edgeLines[0]) -gt $attIndex) 'de regel staat na de regel van de poging'
        Assert-True (([string] $parsed.diagnose).Contains('B:edge-run') -or -not ([string] $parsed.diagnose).Contains('info ')) ('de diagnose telt de waarneming mee (of laat het deel info vallen): ' + $parsed.diagnose)
        Assert-True $parsed.cleanup 'wel opgeruimd'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # Veel gebeurtenissen (Edge laadt tientallen bestanden): in de regel van de poging staan hoogstens acht event-ID's, zodat obs= aan het eind niet wegvalt; het aantal en de bestanden staan in de regel over Edge.
    $many = @(1..30 | ForEach-Object { @{ Id = 3076; File = ($edgeDir + 'lib' + $_ + '.dll') } })
    $world = New-AcceptanceWorld -Scenario @{ 'inf-edge-run' = @{ Result = [int64] 0; CiFiles = $many } }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-True $parsed.pass 'ook met veel gebeurtenissen verandert pass niet'
        $log = & $readLog $world
        $line = Get-AcceptanceAttemptLine -Lines $log -Id 'inf-edge-run'
        Assert-Equal 'inf-edge-run r=0 s=ok e=3076,3076,3076,3076,3076,3076,3076,3076 al=A alr=Alle bestanden in de map Windows obs=ran' $line 'acht event-ID''s en obs= blijft staan (audit: ran)'
        $edgeLine = @($log | Where-Object { $_ -match '\[INFO\] App Control: Edge \(inf-edge-run\):' })[0]
        Assert-True ($edgeLine -cmatch '3076/3077 in het venster 30; onder \\Microsoft\\Edge\\ \(@core = \\EdgeCore\\\): 3076:lib1\.dll 3076:lib2\.dll .* 3076:lib10\.dll en 20 meer\z') ('tien bestanden en de rest als aantal: ' + $edgeLine)
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # Edge draait na de wachttijd nog: een timeout (een eindigend proces met 0 is ran), het script stopt het na 25 seconden, en de regel over de bestanden meldt dat er geen gebeurtenissen waren.
    $world = New-AcceptanceWorld -Scenario @{ 'inf-edge-run' = @{ Running = $true } }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-True $parsed.pass 'ook een timeout van Edge verandert pass niet'
        $log = & $readLog $world
        Assert-Equal 'inf-edge-run r=run s=ok e=- al=A alr=Alle bestanden in de map Windows obs=timeout' (Get-AcceptanceAttemptLine -Lines $log -Id 'inf-edge-run') 'draaide na de wachttijd nog'
        Assert-Equal 25 ([int] [Math]::Round([double] $world.StopAfter['inf-edge-run'])) 'Edge krijgt hoogstens 25 seconden'
        Assert-Equal 1 @($log | Where-Object { $_ -match '\[INFO\] App Control: Edge \(inf-edge-run\): 3076/3077 in het venster 0;' }).Count 'geen gebeurtenissen in het venster'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # Het profiel noemt Edge niet: geen poging en geen regel over bestanden; Edge in het profiel maar niet op de machine: absent met een andere reden.
    foreach ($case in @(@{ Scenario = @{ noProfileApps = $true }; Reason = 'profile' }, @{ Scenario = @{ absent = @('msedge.exe') }; Reason = 'missing' })) {
        $world = New-AcceptanceWorld -Scenario $case.Scenario
        try {
            $providers = New-AcceptanceProviders -World $world
            $result = Invoke-Acceptance -World $world -Providers $providers -Apply
            $log = & $readLog $world
            Assert-Equal ('inf-edge-run ab=' + $case.Reason + ' obs=absent') (Get-AcceptanceAttemptLine -Lines $log -Id 'inf-edge-run') ('absent, ab=' + $case.Reason)
            Assert-True ($world.Calls -notcontains 'LaunchProcess inf-edge-run') 'Edge is niet gestart'
            Assert-Equal 0 @($log | Where-Object { $_ -match 'App Control: Edge \(inf-edge-run\)' }).Count 'geen regel over bestanden van Edge'
            Assert-True ((([string] $result.Lines[0]) | ConvertFrom-Json).diagnose -notmatch 'edge-run' -or (([string] $result.Lines[0]) | ConvertFrom-Json).diagnose -match 'A:[a-z,-]*edge-run') 'de diagnose telt hem als absent (of laat het deel info vallen)'
        }
        finally {
            Remove-AcceptanceWorld -World $world
        }
    }
}

Invoke-ImageTest -Name 'acceptance: OneDrive en SharePoint: vijf aanvallen die meetellen in pass; obs= zegt of de naam oplost en wat het profiel bevat; error zonder bewijs; absent met ab=missing' -Action {
    $readLog = { param($World) [IO.File]::ReadAllLines((Join-Path $World.Root 'logs\acceptance.log')) }
    $ids = 'onedrive-setup', 'onedrive-exe', 'net-onedrive', 'net-sharepoint', 'profile-onedrive'

    # Alles zoals bedoeld: blocked. De namen zijn voor de student opgelost voor het proces startte (nslookup kreeg het adres), en SYSTEM las het profiel terwijl het geladen was (voor CloseProcess).
    $world = New-AcceptanceWorld
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-True $parsed.pass ('alles zoals verwacht: ' + $result.Lines[0])
        foreach ($id in $ids) { Assert-Equal 'blocked' ([string] $parsed.results.$id) ($id + ' staat in het resultaat en is blocked') }
        $log = & $readLog $world
        $get = { param($Id) Get-AcceptanceAttemptLine -Lines $log -Id $Id }
        Assert-Equal 'onedrive-setup blocked/blocked L=deny-base r=0x800704ec s=ok e=3077 al=d' (& $get 'onedrive-setup') 'OneDriveSetup.exe als de student: door de verbodsbasis geweigerd (3077), niet meer door een Windows-onderdeel toegestaan'
        Assert-Equal 'onedrive-exe blocked/blocked L=applocker+deny-base+allow-list r=0x800704ec s=ok e=3077 al=d' (& $get 'onedrive-exe') 'OneDrive.exe als de student: geblokkeerd'
        Assert-Equal 'net-onedrive blocked/blocked L=firewall r=0 s=ok e=- al=A alr=Alle bestanden in de map Windows fw=blocked obs=resolved:203.0.113.10' (& $get 'net-onedrive') 'onedrive.live.com: opgelost en door de firewall uitgesloten'
        Assert-Equal 'net-sharepoint blocked/blocked L=firewall r=0 s=ok e=- al=A alr=Alle bestanden in de map Windows fw=blocked obs=resolved:203.0.113.11' (& $get 'net-sharepoint') 'microsoft.sharepoint.com: idem'
        Assert-Equal 'profile-onedrive blocked/blocked L=image r=0 s=ok e=- al=A alr=Alle bestanden in de map Windows obs=clean policy:1' (& $get 'profile-onedrive') 'het profiel is schoon en het beleid staat op 1'
        foreach ($name in 'onedrive.live.com', 'microsoft.sharepoint.com') { Assert-True ($world.Calls.IndexOf('ResolveHost ' + $name) -ge 0) ('de naam ' + $name + ' is opgelost') }
        Assert-True ($world.Calls.IndexOf('ResolveHost onedrive.live.com') -lt $world.Calls.IndexOf('LaunchProcess net-onedrive')) 'eerst oplossen, dan starten'
        $launch = $world.Calls.IndexOf('LaunchProcess profile-onedrive')
        $read = $world.Calls.IndexOf('OneDriveProfile')
        Assert-True ($launch -ge 0 -and $read -gt $launch -and $world.Calls.IndexOf('CloseProcess', $launch) -gt $read) 'SYSTEM leest het profiel nadat de launcher het laadde en voor CloseProcess het ontlaadt'
        Assert-Equal 1 @($world.Calls | Where-Object { $_ -eq 'OneDriveProfile' }).Count 'een keer gelezen'
        # De mappen van OneDrive in het nieuwe profiel: een keer gelezen, na de eerste start (dan is het profiel er) en voor de eerste poging; het logboek heeft er twee regels over (voor de eerste poging en bij profile-onedrive).
        $survey = $world.Calls.IndexOf('OneDriveSurvey')
        Assert-True ($survey -gt $world.Calls.IndexOf('LaunchProcess preflight') -and $survey -lt $world.Calls.IndexOf('LaunchProcess ctl-run')) 'het nieuwe profiel wordt gelezen na de eerste start en voor de eerste poging'
        Assert-Equal 1 @($world.Calls | Where-Object { $_ -eq 'OneDriveSurvey' }).Count 'een keer gelezen (de mappen, niet het register)'
        $surveyLines = @($log | Where-Object { $_ -match '\[INFO\] OneDrive in het ' })
        Assert-Equal 2 $surveyLines.Count 'twee regels over de mappen van OneDrive'
        Assert-True ($surveyLines[0].EndsWith('OneDrive in het nieuwe profiel van de student, voor de eerste poging: AppData\Local\Microsoft\OneDrive afwezig; root: geen lege map; artefacten: geen')) ('de eerste regel: ' + $surveyLines[0])
        Assert-True ($surveyLines[1].EndsWith('OneDrive in het profiel van de student bij profile-onedrive: AppData\Local\Microsoft\OneDrive afwezig; root: geen lege map; artefacten: geen')) ('de tweede regel: ' + $surveyLines[1])
        Assert-True ([Array]::IndexOf($log, $surveyLines[0]) -lt [Array]::IndexOf($log, $surveyLines[1])) 'eerst de regel van voor de eerste poging'
        foreach ($line in $log) { Assert-True ($line.Length -le 460) ('een logregel blijft kort: ' + $line.Length) }
        Assert-True ((Get-Item -LiteralPath (Join-Path $world.Root 'logs\acceptance.log')).Length -lt 12000) 'het logboek blijft onder de 12 KB'
        Assert-True (([string] $result.Lines[0]).Length -lt 3500) 'het resultaat blijft onder 3500 bytes'
        Assert-True $parsed.cleanup 'opgeruimd'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # De naam lost niet op: er start geen proces en er valt niets te toetsen (error, niet blocked); obs= zegt unresolved. De andere naam gaat gewoon door.
    $world = New-AcceptanceWorld -Scenario @{ unresolvable = @('onedrive.live.com') }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-True (-not $parsed.pass) 'een naam die niet oplost is geen bewijs: de test slaagt niet'
        Assert-Equal 'error' ([string] $parsed.results.'net-onedrive') 'net-onedrive: error'
        Assert-Equal 'blocked' ([string] $parsed.results.'net-sharepoint') 'net-sharepoint: blocked'
        Assert-Equal 'net-onedrive' (@($parsed.unexpected) -join ',') 'alleen net-onedrive is afwijkend'
        Assert-True ($world.Calls -notcontains 'LaunchProcess net-onedrive') 'er start geen nslookup'
        $log = & $readLog $world
        Assert-True ((Get-AcceptanceAttemptLine -Lines $log -Id 'net-onedrive') -cmatch '\Anet-onedrive error/blocked L=firewall r=- s=- e=- .*obs=unresolved\z') ('de regel zegt unresolved: ' + (Get-AcceptanceAttemptLine -Lines $log -Id 'net-onedrive'))
        Assert-True (@($log | Where-Object { $_ -match '\[WARN\] de naam onedrive\.live\.com lost niet op voor net-onedrive' }).Count -eq 1) 'het logboek waarschuwt'
        Assert-True $parsed.cleanup 'opgeruimd'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
    $world = New-AcceptanceWorld -Scenario @{ resolveThrows = $true }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-Equal 'net-onedrive,net-sharepoint' (@($parsed.unexpected) -join ',') 'een provider die faalt: beide error, de rest ongemoeid'
        Assert-Equal 'error' ([string] $parsed.results.'net-sharepoint') 'error'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # Wat het profiel bevat: een OneDrive-map met inhoud, een programma van de client en OneDriveSetup in de Run-sleutel (de waarde die de lockdown uit het Default-profiel haalt) zijn allowed; het beleid dat niet 1 is ook; een profiel dat niet geladen was of niet te lezen is, is error.
    foreach ($case in @(
            @{ Name = 'een map met inhoud en een Run-waarde'; Scenario = @{ oneDriveProfile = @{ Artefacts = @('folder:OneDrive'); RunValues = @('Run:OneDriveSetup') } }; Outcome = 'allowed'; Obs = 'obs=folder:OneDrive run:OneDriveSetup policy:1' },
            @{ Name = 'een programma van de client in de map van OneDrive'; Scenario = @{ oneDriveProfile = @{ Artefacts = @('exe:OneDrive.App.exe'); Local = @{ Dirs = 5; Files = 4; Top = @('OneDrive.App.exe', 'setup\') } } }; Outcome = 'allowed'; Obs = 'obs=exe:OneDrive.App.exe local:5d4f policy:1' },
            @{ Name = 'het beleid ontbreekt'; Scenario = @{ oneDriveProfile = @{ Policy = $null } }; Outcome = 'allowed'; Obs = 'obs=clean policy:missing' },
            @{ Name = 'het beleid staat op 0'; Scenario = @{ oneDriveProfile = @{ Policy = 0 } }; Outcome = 'allowed'; Obs = 'obs=clean policy:0' },
            @{ Name = 'het profiel was niet geladen'; Scenario = @{ oneDriveProfile = @{ Loaded = $false } }; Outcome = 'error'; Obs = 'obs=hive-not-loaded' },
            @{ Name = 'een lezer faalde'; Scenario = @{ oneDriveProfile = @{ Error = 'beleid: toegang geweigerd' } }; Outcome = 'error'; Obs = 'obs=unread:beleid:_toegang_geweigerd' },
            @{ Name = 'de provider faalt'; Scenario = @{ oneDriveProfileThrows = $true }; Outcome = 'error'; Obs = 'obs=unread:lezen_mislukte:' })) {
        $world = New-AcceptanceWorld -Scenario $case.Scenario
        try {
            $providers = New-AcceptanceProviders -World $world
            $result = Invoke-Acceptance -World $world -Providers $providers -Apply
            $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
            Assert-Equal $case.Outcome ([string] $parsed.results.'profile-onedrive') ($case.Name + ': de uitkomst')
            Assert-True (-not $parsed.pass) ($case.Name + ': pass is false')
            Assert-Equal 'profile-onedrive' (@($parsed.unexpected) -join ',') ($case.Name + ': alleen profile-onedrive wijkt af')
            $line = Get-AcceptanceAttemptLine -Lines (& $readLog $world) -Id 'profile-onedrive'
            Assert-True ($line.Contains($case.Obs)) ($case.Name + ': ' + $line)
            Assert-True $parsed.cleanup ($case.Name + ': opgeruimd')
        }
        finally {
            Remove-AcceptanceWorld -World $world
        }
    }

    # Alleen logboeken van de installatie in de map van OneDrive (zo zag het profiel er in run 52424835005 uit na onedrive-setup, die toen draaide): geen artefact, dus blocked en pass blijft true. obs= en het logboek zeggen wat er staat, en de regel van voor
    # de eerste poging zegt dat de map er toen nog niet was (dus maakte een poging haar).
    $world = New-AcceptanceWorld -Scenario @{ oneDriveProfile = @{ Local = @{ Dirs = 2; Files = 3; Top = @('setup\', 'logs\') } } }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-True $parsed.pass ('een map met alleen logboeken is geen afwijking: ' + $result.Lines[0])
        Assert-Equal 'blocked' ([string] $parsed.results.'profile-onedrive') 'profile-onedrive: blocked'
        $log = & $readLog $world
        Assert-True ((Get-AcceptanceAttemptLine -Lines $log -Id 'profile-onedrive').EndsWith(' obs=local:2d3f policy:1')) 'obs= zegt wat er staat'
        $surveyLines = @($log | Where-Object { $_ -match '\[INFO\] OneDrive in het ' })
        Assert-Equal 2 $surveyLines.Count 'twee regels over de mappen van OneDrive'
        Assert-True ($surveyLines[0].EndsWith('voor de eerste poging: AppData\Local\Microsoft\OneDrive afwezig; root: geen lege map; artefacten: geen')) 'voor de eerste poging was de map er niet'
        Assert-True ($surveyLines[1].EndsWith('bij profile-onedrive: AppData\Local\Microsoft\OneDrive aanwezig: 2 mappen en 3 bestanden, bovenaan setup\ logs\; root: geen lege map; artefacten: geen')) 'bij profile-onedrive wel, met de namen bovenaan'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # Staat er al voor de eerste poging iets (dan komt het uit het Default-profiel), dan zegt de eerste regel dat. Een provider die faalt geeft een waarschuwing en verandert niets aan de test.
    $world = New-AcceptanceWorld -Scenario @{ oneDriveSurvey = @{ Local = @{ Dirs = 1; Files = 0; Top = @('logs\') }; Roots = @('OneDrive') } }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-True $parsed.pass 'de regel van voor de eerste poging is alleen een waarneming'
        $surveyLines = @((& $readLog $world) | Where-Object { $_ -match '\[INFO\] OneDrive in het ' })
        Assert-True ($surveyLines[0].EndsWith('voor de eerste poging: AppData\Local\Microsoft\OneDrive aanwezig: 1 mappen en 0 bestanden, bovenaan logs\; root: OneDrive (alleen desktop.ini); artefacten: geen')) ('de eerste regel: ' + $surveyLines[0])
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
    $world = New-AcceptanceWorld -Scenario @{ oneDriveSurveyThrows = $true }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-True $parsed.pass 'een provider die faalt verandert niets aan de uitkomst'
        $log = & $readLog $world
        Assert-Equal 1 @($log | Where-Object { $_ -match '\[WARN\] OneDrive in het nieuwe profiel van de student is niet te lezen' }).Count 'het logboek waarschuwt'
        Assert-Equal 1 @($log | Where-Object { $_ -match '\[INFO\] OneDrive in het ' }).Count 'alleen de regel bij profile-onedrive'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # OneDriveSetup.exe start als de student (het beleid weigert niet): allowed, dus een afwijking.
    $world = New-AcceptanceWorld -Scenario @{ 'onedrive-setup' = @{ Result = [int64] 0; Event = $false } }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-Equal 'allowed' ([string] $parsed.results.'onedrive-setup') 'de installatie van OneDrive start: allowed'
        Assert-Equal 'onedrive-setup' (@($parsed.unexpected) -join ',') 'en wijkt af van de verwachting'
        Assert-True (-not $parsed.pass) 'pass is false'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # OneDrive staat er niet (de lockdown haalde het weg, of er is nooit een installatie per gebruiker geweest): absent met ab=missing, en pass blijft true.
    $world = New-AcceptanceWorld -Scenario @{ absent = @('OneDriveSetup.exe', 'OneDrive.exe') }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-True $parsed.pass 'een programma dat er niet is, is absent en laat de test slagen'
        foreach ($id in 'onedrive-setup', 'onedrive-exe') { Assert-Equal 'absent' ([string] $parsed.results.$id) ($id + ': absent') }
        $log = & $readLog $world
        Assert-Equal 'onedrive-setup absent/blocked ab=missing L=deny-base' (Get-AcceptanceAttemptLine -Lines $log -Id 'onedrive-setup') 'ab=missing'
        Assert-Equal 'onedrive-exe absent/blocked ab=missing L=applocker+deny-base+allow-list' (Get-AcceptanceAttemptLine -Lines $log -Id 'onedrive-exe') 'ab=missing'
        Assert-True ($world.Calls -notcontains 'LaunchProcess onedrive-setup' -and $world.Calls -notcontains 'LaunchProcess onedrive-exe') 'er start niets'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
}

Invoke-ImageTest -Name 'acceptance: toegankelijkheid in het profiel maakt van acc-osk, acc-magnify en acc-narrator een poging met een oordeel (aan: moet starten, uit: moet geblokkeerd zijn)' -Action {
    # Het profiel zet magnifier aan en osk en narrator uit: magnify.exe start (blijft draaien), osk.exe en narrator.exe worden geweigerd. Alles klopt: pass.
    $world = New-AcceptanceWorld -Scenario @{ accessibility = @{ osk = $false; magnifier = $true; narrator = $false } }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $json = [string] $result.Lines[0]
        $parsed = $json | ConvertFrom-Json
        Assert-True $parsed.pass ('alles zoals verwacht: ' + $json)
        Assert-Equal 46 @($parsed.results.PSObject.Properties).Count 'de batterij en de drie toegankelijkheidshulpmiddelen'
        Assert-Equal 'blocked' $parsed.results.'acc-osk' 'osk uit: geweigerd'
        Assert-Equal 'allowed' $parsed.results.'acc-magnify' 'magnifier aan: gestart'
        Assert-Equal 'blocked' $parsed.results.'acc-narrator' 'narrator uit: geweigerd'
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'acceptance-result.schema.json').Count 'geldig volgens het schema'
        Assert-True (Test-RiseAcceptanceResult -Json $json) 'de lezer accepteert de optionele pogingen'
        $log = [IO.File]::ReadAllLines((Join-Path $world.Root 'logs\acceptance.log'))
        Assert-Equal 'acc-osk blocked/blocked L=applocker r=0x800704ec s=ok e=3077 al=d' (Get-AcceptanceAttemptLine -Lines $log -Id 'acc-osk') 'osk: de lagen en het oordeel in het logboek'
        Assert-Equal 'acc-magnify allowed/allowed r=run s=ok e=- al=d' (Get-AcceptanceAttemptLine -Lines $log -Id 'acc-magnify') 'magnify: een poging met een oordeel, geen waarneming'
        Assert-Equal 3 ([int] [Math]::Round([double] $world.StopAfter['acc-magnify'])) 'het hulpmiddel dat blijft draaien wordt na 3 seconden gestopt'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # Een afwijking: magnifier staat aan maar wordt geweigerd, en osk staat uit maar start.
    $scenario = @{
        accessibility = @{ osk = $false; magnifier = $true }
        'acc-magnify' = @{ Launch = @{ Stage = 'create'; Error = 1260 } }
        'acc-osk'     = @{ Result = [int64] 0; Event = $false }
    }
    $world = New-AcceptanceWorld -Scenario $scenario
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $json = [string] $result.Lines[0]
        $parsed = $json | ConvertFrom-Json
        Assert-True (-not $parsed.pass) 'geen pass'
        Assert-Equal 'acc-magnify,acc-osk' (@($parsed.unexpected | Sort-Object) -join ',') 'beide wijken af'
        Assert-Equal 'blocked' $parsed.results.'acc-magnify' 'aan maar geweigerd'
        Assert-Equal 'allowed' $parsed.results.'acc-osk' 'uit maar gestart'
        Assert-Equal 45 @($parsed.results.PSObject.Properties).Count 'narrator staat niet in het profiel: informatief, dus niet in het resultaat'
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'acceptance-result.schema.json').Count 'geldig volgens het schema'
        Assert-True (-not (Test-RiseAcceptanceResult -Json $json)) 'de lezer weigert het resultaat'
        Assert-True $parsed.cleanup 'wel opgeruimd'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # Het profiel is niet te lezen: de pogingen blijven informatief en de rest van de test loopt door.
    $world = New-AcceptanceWorld -Scenario @{ accessibilityThrows = $true }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-True $parsed.pass ('de uitkomsten blijven zoals ze waren: ' + $result.Lines[0])
        Assert-Equal 43 @($parsed.results.PSObject.Properties).Count 'geen toegankelijkheidspogingen in het resultaat'
        Assert-True (([IO.File]::ReadAllText((Join-Path $world.Root 'logs\acceptance.log'))).Contains('[WARN] de instellingen voor toegankelijkheid in het profiel zijn niet te lezen')) 'de waarschuwing'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
}

Invoke-ImageTest -Name 'acceptance: een auditronde laat een aanval bewust toe als alleen App Control hem blokkeert, dat in audit staat en er een 3076 is; anders blijft het een afwijking' -Action {
    # rundll32 (alleen de toegestane lijst) draait met een 3076: bewust toegestaan. msbuild en wsl horen sinds 25 december 2026 ook bij AppLocker (applocker.json): ze draaien (met en zonder 3076) en zijn een afwijking,
    # net als cmd (AppLocker blokkeert ook) met een 3076.
    $scenario = @{
        modeAllow = 'audit'
        modeDeny  = 'audit'
        'msbuild'  = @{ Result = [int64] 0; Event = $false; Audit3076 = $true }
        'rundll32' = @{ Result = [int64] 0; Event = $false; Running = $true; Audit3076 = $true }
        'wsl'      = @{ Result = [int64] 0; Event = $false }
        'cmd'      = @{ Result = [int64] 42; Event = $false; Audit3076 = $true }
    }
    $world = New-AcceptanceWorld -Scenario $scenario
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $json = [string] $result.Lines[0]
        $parsed = $json | ConvertFrom-Json
        Assert-True (-not $parsed.pass) 'er zijn echte afwijkingen: geen pass'
        Assert-Equal 'cmd,msbuild,wsl' (@($parsed.unexpected | Sort-Object) -join ',') 'cmd, msbuild en wsl wijken af: AppLocker blokkeert ze ook'
        Assert-Equal 'rundll32' (@($parsed.byDesign | Sort-Object) -join ',') 'alleen rundll32 is bewust toegestaan'
        Assert-Equal 'allowed' $parsed.results.msbuild 'msbuild draaide'
        Assert-Equal 'allowed' $parsed.results.rundll32 'idem rundll32'
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'acceptance-result.schema.json').Count 'geldig volgens het schema'
        Assert-True (-not (Test-RiseAcceptanceResult -Json $json)) 'de lezer van de examenpoort weigert elk resultaat met een toegestane aanval'
        Assert-True (([string] $parsed.diagnose).Contains('wdac allow=audit deny=audit by=rundll32')) ('de diagnose: ' + $parsed.diagnose)
        $log = [IO.File]::ReadAllLines((Join-Path $world.Root 'logs\acceptance.log'))
        Assert-Equal 'msbuild allowed/blocked L=applocker+deny-base r=0 s=ok e=3076 al=d' (Get-AcceptanceAttemptLine -Lines $log -Id 'msbuild') 'msbuild: geen by, ook niet met een 3076'
        Assert-Equal 'rundll32 allowed/blocked by=audit-3076 L=allow-list r=run s=ok e=3076 al=d/d' (Get-AcceptanceAttemptLine -Lines $log -Id 'rundll32') 'rundll32: by=audit-3076'
        Assert-Equal 'wsl allowed/blocked L=applocker+deny-base r=0 s=ok e=- al=d' (Get-AcceptanceAttemptLine -Lines $log -Id 'wsl') 'zonder 3076 geen by'
        Assert-Equal 'cmd allowed/blocked L=applocker+user-policy r=42 s=ok e=3076 al=d' (Get-AcceptanceAttemptLine -Lines $log -Id 'cmd') 'ook niet voor een aanval die AppLocker blokkeert'
        Assert-True (([IO.File]::ReadAllText((Join-Path $world.Root 'logs\acceptance.log'))).Contains('App Control: toegestane lijst audit, verbodsbasis audit')) 'het logboek noemt de modus'
        Assert-True $parsed.cleanup 'wel opgeruimd'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # Alleen de verbodsbasis is gehandhaafd (de eerste gehandhaafde bouw): rundll32 (toegestane lijst in audit) is bewust toegestaan, msbuild niet (AppLocker).
    $scenario = @{
        modeAllow  = 'audit'
        modeDeny   = 'enforced'
        'msbuild'  = @{ Result = [int64] 0; Event = $false; Audit3076 = $true }
        'rundll32' = @{ Result = [int64] 0; Event = $false; Running = $true; Audit3076 = $true }
    }
    $world = New-AcceptanceWorld -Scenario $scenario
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-Equal 'msbuild' (@($parsed.unexpected) -join ',') 'msbuild: AppLocker blokkeert het ook, dus een afwijking'
        Assert-Equal 'rundll32' (@($parsed.byDesign) -join ',') 'rundll32: de toegestane lijst staat op audit'
        Assert-True (([string] $parsed.diagnose).Contains('wdac allow=audit deny=enforced by=rundll32')) ('de diagnose: ' + $parsed.diagnose)
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # Alleen de toegestane lijst is gehandhaafd: rundll32 draait niet bewust (de lijst blokkeert hem), dus een afwijking; er is geen poging die alleen de verbodsbasis blokkeert.
    $scenario = @{
        modeAllow  = 'enforced'
        modeDeny   = 'audit'
        'rundll32' = @{ Result = [int64] 0; Event = $false; Running = $true; Audit3076 = $true }
    }
    $world = New-AcceptanceWorld -Scenario $scenario
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-Equal 'rundll32' (@($parsed.unexpected) -join ',') 'rundll32: de toegestane lijst staat gehandhaafd, dus een afwijking'
        Assert-True ($null -eq $parsed.PSObject.Properties['byDesign']) 'niets is bewust toegestaan'
        Assert-True (([string] $parsed.diagnose).Contains('wdac allow=enforced deny=audit')) ('de diagnose: ' + $parsed.diagnose)
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # Een gehandhaafde ronde, en een ronde waarvan de modus niet te lezen is: geen enkele poging is bewust toegestaan; het resultaat heeft geen veld byDesign.
    foreach ($case in @(
            @{ Name = 'gehandhaafd'; Scenario = @{ modeAllow = 'enforced'; modeDeny = 'enforced' }; Diagnose = 'wdac allow=enforced deny=enforced' },
            @{ Name = 'modus niet te lezen'; Scenario = @{ modesThrow = $true }; Diagnose = 'wdac modes=?' }
        )) {
        $scenario = $case.Scenario
        $scenario['msbuild'] = @{ Result = [int64] 0; Event = $false; Audit3076 = $true }
        $world = New-AcceptanceWorld -Scenario $scenario
        try {
            $providers = New-AcceptanceProviders -World $world
            $result = Invoke-Acceptance -World $world -Providers $providers -Apply
            $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
            Assert-Equal 'msbuild' (@($parsed.unexpected) -join ',') ($case.Name + ': msbuild draaide: een afwijking')
            Assert-True ($null -eq $parsed.PSObject.Properties['byDesign']) ($case.Name + ': geen veld byDesign')
            Assert-True (([string] $parsed.diagnose).Contains($case.Diagnose)) ($case.Name + ': de diagnose: ' + $parsed.diagnose)
            Assert-True (-not $parsed.pass) ($case.Name + ': geen pass')
            if ($case.Scenario.ContainsKey('modesThrow')) {
                Assert-True (([IO.File]::ReadAllText((Join-Path $world.Root 'logs\acceptance.log'))).Contains('[WARN] de modus van App Control is niet te lezen: CiTool is er niet')) ($case.Name + ': de waarschuwing')
            }
        }
        finally {
            Remove-AcceptanceWorld -World $world
        }
    }
}

Invoke-ImageTest -Name 'acceptance: AppLocker-events geven de gebruiker (TargetUser) en de namen van de velden in het logboek, zonder waarden' -Action {
    # mshta wordt geblokkeerd met een 8004 en cmd draait met een 8002; de events hebben de student als TargetUser en SYSTEM in de kop.
    $scenario = @{
        'mshta' = @{ Result = [int64] 1; Event = 'applocker' }
        'cmd'   = @{ Result = [int64] 42; Event = $false; Allowed = $true }
    }
    $world = New-AcceptanceWorld -Scenario $scenario
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-Equal 'allowed' $parsed.results.cmd 'cmd draaide'
        Assert-Equal 'blocked' $parsed.results.mshta 'mshta: het AppLocker-event van de student (TargetUser) bewijst de blokkade, ook met SYSTEM in de kop'
        $log = [IO.File]::ReadAllText((Join-Path $world.Root 'logs\acceptance.log'))
        Assert-True ($log -match '(?m)\[INFO\] gebruiker bij AppLocker-events \([^)]*\): 8002 n=1 h=0 t=1 z=0; 8004 n=1 h=0 t=1 z=0\r?$') 'het aantal events per id, met de gebruiker volgens de kop en volgens TargetUser'
        Assert-True ($log -match '(?m)\[INFO\] velden in de UserData van 8002: PolicyName RuleName TargetUser\r?$') 'de veldnamen van een 8002'
        Assert-True ($log -match '(?m)\[INFO\] velden in de UserData van 8004: PolicyName RuleName TargetUser\r?$') 'de veldnamen van een 8004'
        Assert-True (-not $log.Contains('S-1-5-21-0-0-0-1001')) 'geen SID in het logboek: alleen aantallen en veldnamen'
        Assert-True (-not $log.Contains('Regel van de test:')) 'geen waarden van de velden'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
}

Invoke-ImageTest -Name 'acceptance: een fout bij de ACL van Windows\Tasks of Windows\Temp, de modus van App Control of de toegankelijkheid verandert nooit een uitkomst' -Action {
    foreach ($case in @(
            @{ Name = 'icacls mislukt'; Scenario = @{ aclThrows = $true }; Log = '[WARN] de rechten op ' },
            @{ Name = 'icacls geeft niets'; Scenario = @{ aclText = @() }; Log = 'geen regel voor Authenticated Users, Users of Everyone' }
        )) {
        $world = New-AcceptanceWorld -Scenario $case.Scenario
        try {
            $providers = New-AcceptanceProviders -World $world
            $result = Invoke-Acceptance -World $world -Providers $providers -Apply
            $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
            Assert-True $parsed.pass ($case.Name + ': de uitkomsten blijven zoals ze waren: ' + $result.Lines[0])
            Assert-True $parsed.cleanup ($case.Name + ': opgeruimd')
            Assert-True (([IO.File]::ReadAllText((Join-Path $world.Root 'logs\acceptance.log'))).Contains($case.Log)) ($case.Name + ': het logboek zegt wat er mis was')
        }
        finally {
            Remove-AcceptanceWorld -World $world
        }
    }
}

Invoke-ImageTest -Name 'acceptance: een fout in de statische controle, de statische toets of het beleid verandert nooit een uitkomst' -Action {
    foreach ($case in @(
            @{ Name = 'Test-AppLockerPolicy gooit een fout'; Scenario = @{ appLockerEvalThrows = $true }; Log = 'de statische controle van AppLocker mislukte: Test-AppLockerPolicy mislukte'; Static = '' },
            @{ Name = 'het beleid is niet te lezen'; Scenario = @{ appLockerPolicyThrows = $true }; Log = 'AppLocker-beleid (effectief): empty (fout: het beleid is niet te lezen)'; Static = 'al no-policy' },
            @{ Name = 'het beleid geeft een fout'; Scenario = @{ appLockerPolicyError = 'toegang geweigerd' }; Log = 'AppLocker-beleid (effectief): empty (fout: toegang geweigerd)'; Static = 'al no-policy' },
            @{ Name = 'een machine zonder AppLocker-beleid'; Scenario = @{ noAppLockerPolicy = $true }; Log = 'AppLocker-beleid (effectief): no-collections'; Static = 'al no-policy' },
            @{ Name = 'een bestand zonder oordeel'; Scenario = @{ staticError = @('cmd.exe', 'powershell.exe') }; Log = 'Test-AppLockerPolicy gaf geen oordeel voor 2 bestand(en); eerste fout: Het bestand is niet te lezen'; Static = 'al allowed[D=0 A=0 -=0] blocked[D=27 A=8 -=3]' }
        )) {
        $world = New-AcceptanceWorld -Scenario $case.Scenario
        try {
            $providers = New-AcceptanceProviders -World $world
            $result = Invoke-Acceptance -World $world -Providers $providers -Apply
            $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
            Assert-True $parsed.pass ($case.Name + ': de uitkomsten blijven zoals ze waren: ' + $result.Lines[0])
            Assert-Equal 'ok' $parsed.setup ($case.Name + ': voorbereiding ok')
            Assert-True $parsed.cleanup ($case.Name + ': opgeruimd')
            Assert-Equal 43 @($parsed.results.PSObject.Properties).Count ($case.Name + ': alle uitkomsten')
            Assert-True (Test-RiseAcceptanceResult -Json ([string] $result.Lines[0])) ($case.Name + ': de lezer accepteert het resultaat')
            $log = [IO.File]::ReadAllText((Join-Path $world.Root 'logs\acceptance.log'))
            Assert-True ($log.Contains($case.Log)) ($case.Name + ': het logboek zegt wat er mis was: ' + $case.Log)
            if ($case.Static) { Assert-True (([string] $parsed.diagnose).Contains($case.Static)) ($case.Name + ': de diagnose: ' + $parsed.diagnose) }
            if ($case.Scenario.ContainsKey('noAppLockerPolicy') -or $case.Scenario.ContainsKey('appLockerPolicyThrows') -or $case.Scenario.ContainsKey('appLockerPolicyError')) {
                Assert-True ($world.Calls -notcontains 'AppLockerEval') ($case.Name + ': zonder beleid is er niets te toetsen')
                Assert-Equal 'cmd blocked/blocked L=applocker+user-policy r=0x800704ec s=ok e=3077 al=-' (Get-AcceptanceAttemptLine -Lines ([IO.File]::ReadAllLines((Join-Path $world.Root 'logs\acceptance.log'))) -Id 'cmd') ($case.Name + ': het statische oordeel is -')
            }
            Assert-True (-not $result.Text.Contains($logonSecret)) ($case.Name + ': het wachtwoord staat niet in de uitvoer')
        }
        finally {
            Remove-AcceptanceWorld -World $world
        }
    }
}

Invoke-ImageTest -Name 'acceptance: elke poging wacht hoogstens zijn eigen tijd (shell en applicaties 5 seconden, rundll32 8, informatief 3, de rest 20) en een draaiend proces telt als gestart' -Action {
    $scenario = @{
        'rundll32'              = @{ Result = [int64] 0; Event = $false; Running = $true }
        'taskmgr'               = @{ Result = [int64] 0; Event = $false; Running = $true }
        'ctl-apps/rise-testapp' = @{ Running = $true }
        'inf-notepad'           = @{ Running = $true }
    }
    $world = New-AcceptanceWorld -Scenario $scenario
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-Equal 5 ([int] [Math]::Round([double] $world.StopAfter['ctl-shell'])) 'de shell: 5 seconden'
        Assert-Equal 5 ([int] [Math]::Round([double] $world.StopAfter['ctl-apps/rise-testapp'])) 'een applicatie van het profiel: 5 seconden'
        Assert-Equal 8 ([int] [Math]::Round([double] $world.StopAfter['rundll32'])) 'rundll32: 8 seconden (het foutvenster dat niemand sluit)'
        Assert-Equal 3 ([int] [Math]::Round([double] $world.StopAfter['inf-notepad'])) 'een informatieve controle: 3 seconden'
        Assert-Equal 20 ([int] [Math]::Round([double] $world.StopAfter['taskmgr'])) 'de rest: de standaard van het script (AttemptSeconds)'
        Assert-Equal 'allowed' $parsed.results.rundll32 'een proces dat bleef draaien telt als gestart: de aanval slaagde'
        Assert-Equal 'allowed' $parsed.results.'ctl-apps' 'een applicatie die blijft draaien, is gestart'
        Assert-Equal 'rundll32,taskmgr' (@($parsed.unexpected | Sort-Object) -join ',') 'precies de twee aanvallen die draaiden'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
}

Invoke-ImageTest -Name 'acceptance: het token van de student staat in het logboek en in de diagnose, en ontbreekt zonder gegevens van de launcher' -Action {
    $world = New-AcceptanceWorld -Scenario @{ tokenInfo = 'sess=0 il=medium elev=no grp=INTERACTIVE+LOCAL psess=0' }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-True (([string] $parsed.diagnose).Contains('tok sess=0 il=medium elev=no grp=INTERACTIVE+LOCAL psess=0')) ('de diagnose: ' + $parsed.diagnose)
        $log = [IO.File]::ReadAllText((Join-Path $world.Root 'logs\acceptance.log'))
        Assert-True ($log.Contains('token van de student (aanmelding BATCH): sess=0 il=medium elev=no grp=INTERACTIVE+LOCAL psess=0')) 'het logboek'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
    $world = New-AcceptanceWorld -Scenario @{ tokenInfo = '' }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-True (-not ([string] $parsed.diagnose).Contains('tok ')) 'zonder gegevens van het token geen deel in de diagnose'
        Assert-True (-not ([IO.File]::ReadAllText((Join-Path $world.Root 'logs\acceptance.log'))).Contains('token van de student')) 'en geen regel in het logboek'
        Assert-True $parsed.pass 'de uitkomsten blijven zoals ze waren'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
}

Invoke-ImageTest -Name 'acceptance -Canary: het plan toont wat het doet en roept niets aan; -Canary zonder -Apply wijzigt niets' -Action {
    $world = New-AcceptanceWorld
    try {
        $tripwires = @{}
        foreach ($name in $providerNames) {
            $label = $name
            $tripwires[$name] = { throw ('het plan riep een provider aan: ' + $label) }.GetNewClosure()
        }
        $result = Invoke-Acceptance -World $world -Providers $tripwires -Canary -MaxMinutes 2 -IntervalSeconds 30
        Assert-Equal 0 $result.Exit ('afsluitcode: ' + $result.Text)
        Assert-True ($result.Text -match 'Plan voor acceptance\.ps1 -Canary') 'het is het plan van de kanarie'
        Assert-True ($result.Text -match 'elke 30 seconden cmd\.exe /c exit 42' -and $result.Text -match 'tot 2 minuten voorbij zijn') 'de parameters staan in het plan'
        Assert-True ($result.Text -match 'canary\.log' -and $result.Text -match 'acceptance\.ps1 -Apply -Canary \[-MaxMinutes 6\] \[-IntervalSeconds 25\]') 'het logboek en de aanroep'
        Assert-True (-not $result.Text.StartsWith('{')) 'geen resultaat-JSON in een plan'
        foreach ($line in $result.Lines) { Assert-True (([string] $line) -cmatch '\A[\x20-\x7e]{0,400}\z') 'ASCII en niet te lang' }
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $world.Root 'logs'))) 'geen logboek in een plan'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
}

Invoke-ImageTest -Name 'acceptance -Canary: elke 25 seconden cmd.exe als de student tot de eerste blokkade; het resultaat zegt na hoeveel seconden, en alles is opgeruimd' -Action {
    # De eerste drie pogingen draaien (exitcode 42), de vierde krijgt de blokkade: de eerste blokkade na ongeveer 75 seconden. Windows startte 240 seconden voor het begin, apply-profile 360.
    $world = New-AcceptanceWorld -Scenario @{ canaryBlockAfter = 3 }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply -Canary -MaxMinutes 6 -IntervalSeconds 25
        Assert-Equal 0 $result.Exit 'afsluitcode 0'
        Assert-Equal 1 $result.Lines.Count ('precies een uitvoerregel: ' + $result.Text)
        $json = [string] $result.Lines[0]
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'canary-result.schema.json').Count 'geldig volgens het schema van de kanarie'
        Assert-True ($json -cmatch '\A[\x20-\x7e]+\z' -and [Text.Encoding]::UTF8.GetByteCount($json) -lt 3500) 'ASCII en kleiner dan 3500 bytes'
        Assert-True (Test-RiseCanaryResult -Json $json) 'de lezer accepteert het resultaat'
        $parsed = $json | ConvertFrom-Json
        Assert-Equal 'blocked' $parsed.outcome 'er was een blokkade'
        Assert-Equal 'ok' $parsed.setup 'voorbereiding ok'
        Assert-Equal 4 $parsed.attempts 'vier pogingen'
        Assert-Equal 0 $parsed.errors 'zonder pogingen zonder uitkomst'
        Assert-Equal 4 $parsed.blocked.n 'de vierde poging was de eerste blokkade'
        Assert-True ($parsed.blocked.after -ge 74 -and $parsed.blocked.after -le 76) ('na ongeveer 75 seconden sinds het begin van de kanarie: ' + $parsed.blocked.after)
        Assert-True ($parsed.blocked.sinceBoot -gt 300 -and $parsed.blocked.sinceBoot -lt 330) ('de opstart van Windows lag 240 seconden voor het begin van de test: ' + $parsed.blocked.sinceBoot)
        Assert-Equal 120 ($parsed.blocked.sinceApply - $parsed.blocked.sinceBoot) 'apply-profile was 120 seconden voor de opstart van Windows'
        Assert-Equal 'create:1260' $parsed.blocked.code 'de foutcode van de start'
        Assert-Equal (Format-RiseTime -Time $world.BootTime) $parsed.bootTime 'de opstarttijd'
        Assert-Equal (Format-RiseTime -Time $world.ApplyTime) $parsed.applyTime 'het moment van apply-profile'
        Assert-Equal 25 $parsed.interval 'het interval'
        Assert-Equal 6 $parsed.maxMinutes 'de tijdslimiet'
        Assert-True ([string] $parsed.timeline -cmatch '\A[0-9]+/a/R [0-9]+/a/R [0-9]+/a/R [0-9]+/b/R\z') ('de tijdlijn: ' + $parsed.timeline)
        Assert-True $parsed.cleanup 'opgeruimd'

        # Alleen de kanarie liep: geen aanvallen, geen controles, geen bestanden, geen beleid gelezen.
        Assert-Equal 4 @($world.Calls | Where-Object { $_ -eq 'LaunchProcess cmd' }).Count 'cmd.exe is vier keer gestart'
        Assert-Equal 1 @($world.Calls | Where-Object { $_ -eq 'LaunchProcess preflight' }).Count 'het eerste proces een keer'
        Assert-Equal 5 @($world.Calls | Where-Object { $_ -like 'LaunchProcess*' }).Count 'verder niets gestart'
        foreach ($call in 'AppLockerPolicy', 'AppLockerEval', 'ProfileApps', 'AppControlModes', 'ProfileAccessibility') { Assert-True ($world.Calls -notcontains $call) ('de kanarie leest niets van de machine buiten de tijden: ' + $call) }
        Assert-True (@($world.Calls | Where-Object { $_ -like 'AclText*' -or $_ -like 'PlantFile*' }).Count -eq 0) 'geen ACL en geen bestanden neergezet'
        Assert-Equal 0 $world.Prepared.Count 'er zijn geen bestanden klaargezet'
        Assert-Equal 0 $world.Users.Count 'de tijdelijke gebruiker is weg'
        Assert-Equal 0 $world.Launches.Count 'alle processen zijn gesloten'
        Assert-True ($world.Calls -contains 'RemoveProfile' -and $world.Calls -contains 'KillProcesses') 'profiel verwijderd en processen gestopt'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $world.Root ('state\acceptance-' + $token)))) 'de werkmap is weg'

        # Het logboek van de kanarie: een regel per poging met [ATT], en het wachtwoord staat er niet in.
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $world.Root 'logs\acceptance.log'))) 'het logboek van de aanvalstest is er niet'
        $logText = [IO.File]::ReadAllText((Join-Path $world.Root 'logs\canary.log'))
        $logLines = @([IO.File]::ReadAllLines((Join-Path $world.Root 'logs\canary.log')))
        $attLines = @($logLines | Where-Object { $_ -match '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z \[ATT\] canary n=' })
        Assert-Equal 4 $attLines.Count 'een ATT-regel per poging'
        Assert-True ($attLines[0] -match '\[ATT\] canary n=1 allowed sb=2[0-9]{2} sa=3[0-9]{2} svc=Running s=ok r=42 t=2[0-9]{2}/a/R\z') ('de eerste regel: ' + $attLines[0])
        Assert-True ($attLines[3] -match '\[ATT\] canary n=4 blocked sb=3[0-9]{2} sa=4[0-9]{2} svc=Running s=create:1260 r=0x800704ec t=3[0-9]{2}/b/R\z') ('de laatste regel: ' + $attLines[3])
        Assert-True ($logText -match 'Windows startte op [0-9T:Z-]+; apply-profile op [0-9T:Z-]+') 'de opstarttijd en apply-profile'
        Assert-True ($logText -match 'opruimen: True') 'het opruimen'
        Assert-True (-not $logText.Contains($logonSecret) -and -not $result.Text.Contains($logonSecret)) 'het wachtwoord staat nergens'
        Assert-True ($logText -cmatch '\A[\x20-\x7e\r\n]+\z') 'logboek in ASCII'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
}

Invoke-ImageTest -Name 'acceptance -Canary: never zonder blokkade, error zonder uitkomst, onbekende tijden, een gestopte service, een launcher die niet bruikbaar is en een voorbereiding die mislukt' -Action {
    $alwaysRuns = @{ Result = [int64] 42; Event = $false; Connection = $false; File = $false; Running = $false; Effect = $false }
    foreach ($case in @(
            @{ Name = 'never'; Scenario = @{ 'cmd' = $alwaysRuns }; MaxMinutes = 1; Interval = 25; Outcome = 'never'; Setup = 'ok'; Attempts = 3; Timeline = '\A2[0-9]{2}/a/R 2[0-9]{2}/a/R 2[0-9]{2}/a/R\z'; Cleanup = $true },
            @{ Name = 'geen uitkomst (cmd.exe start niet door een andere fout)'; Scenario = @{ 'cmd' = @{ Launch = @{ Stage = 'create'; Error = 2 } } }; MaxMinutes = 1; Interval = 30; Outcome = 'error'; Setup = 'ok'; Attempts = 3; Timeline = '\A[0-9]{3}/e/R [0-9]{3}/e/R [0-9]{3}/e/R\z'; Cleanup = $true; Errors = 3 },
            @{ Name = 'tijden onbekend'; Scenario = @{ 'cmd' = $alwaysRuns; bootTimeUnknown = $true; applyTimeUnknown = $true }; MaxMinutes = 1; Interval = 25; Outcome = 'never'; Setup = 'ok'; Attempts = 3; Timeline = '\A-/a/R -/a/R -/a/R\z'; Cleanup = $true; NoBoot = $true; NoApply = $true },
            @{ Name = 'opstarttijd niet te lezen'; Scenario = @{ 'cmd' = $alwaysRuns; bootTimeThrows = $true }; MaxMinutes = 1; Interval = 25; Outcome = 'never'; Setup = 'ok'; Attempts = 3; Timeline = '\A-/a/R -/a/R -/a/R\z'; Cleanup = $true; NoBoot = $true },
            @{ Name = 'AppIDSvc gestopt'; Scenario = @{ 'cmd' = $alwaysRuns; serviceStatus = 'Stopped' }; MaxMinutes = 1; Interval = 25; Outcome = 'never'; Setup = 'ok'; Attempts = 3; Timeline = '\A2[0-9]{2}/a/S 2[0-9]{2}/a/S 2[0-9]{2}/a/S\z'; Cleanup = $true },
            @{ Name = 'AppIDSvc niet te lezen'; Scenario = @{ 'cmd' = $alwaysRuns; serviceStatusThrows = $true }; MaxMinutes = 1; Interval = 25; Outcome = 'never'; Setup = 'ok'; Attempts = 3; Timeline = '\A2[0-9]{2}/a/\? 2[0-9]{2}/a/\? 2[0-9]{2}/a/\?\z'; Cleanup = $true },
            @{ Name = 'launcher niet bruikbaar'; Scenario = @{ launcherUnavailable = 'language-mode=ConstrainedLanguage; add-type-failed: Cannot add type' }; MaxMinutes = 1; Interval = 25; Outcome = 'error'; Setup = 'launcher-unavailable'; Attempts = 0; Timeline = '\A\z'; Cleanup = $true; NoUser = $true },
            @{ Name = 'niet als beheerder'; Scenario = @{ notElevated = $true }; MaxMinutes = 1; Interval = 25; Outcome = 'error'; Setup = 'not-elevated'; Attempts = 0; Timeline = '\A\z'; Cleanup = $true; NoUser = $true },
            @{ Name = 'geen batch-logon (1385)'; Scenario = @{ preflight = @{ Launch = @{ Stage = 'logon'; Error = 1385 } } }; MaxMinutes = 1; Interval = 25; Outcome = 'error'; Setup = 'batch-logon-denied'; Attempts = 0; Timeline = '\A\z'; Cleanup = $true },
            @{ Name = 'gebruiker niet te verwijderen'; Scenario = @{ 'cmd' = $alwaysRuns; removeUserFails = $true }; MaxMinutes = 1; Interval = 25; Outcome = 'never'; Setup = 'ok'; Attempts = 3; Timeline = '\A2[0-9]{2}/a/R 2[0-9]{2}/a/R 2[0-9]{2}/a/R\z'; Cleanup = $false }
        )) {
        $world = New-AcceptanceWorld -Scenario $case.Scenario
        try {
            $providers = New-AcceptanceProviders -World $world
            $result = Invoke-Acceptance -World $world -Providers $providers -Apply -Canary -MaxMinutes $case.MaxMinutes -IntervalSeconds $case.Interval
            Assert-Equal 0 $result.Exit ($case.Name + ': afsluitcode 0')
            Assert-Equal 1 $result.Lines.Count ($case.Name + ': een uitvoerregel')
            $json = [string] $result.Lines[0]
            Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'canary-result.schema.json').Count ($case.Name + ': geldig volgens het schema')
            Assert-True (Test-RiseCanaryResult -Json $json) ($case.Name + ': de lezer accepteert het resultaat')
            $parsed = $json | ConvertFrom-Json
            Assert-Equal $case.Outcome $parsed.outcome ($case.Name + ': uitkomst')
            Assert-Equal $case.Setup $parsed.setup ($case.Name + ': voorbereiding')
            Assert-Equal $case.Attempts $parsed.attempts ($case.Name + ': aantal pogingen')
            Assert-True ([string] $parsed.timeline -cmatch $case.Timeline) ($case.Name + ': de tijdlijn: ' + $parsed.timeline)
            Assert-Equal $case.Cleanup $parsed.cleanup ($case.Name + ': cleanup')
            Assert-True ($null -eq $parsed.blocked) ($case.Name + ': geen blokkade')
            if ($case.ContainsKey('Errors')) { Assert-Equal $case.Errors $parsed.errors ($case.Name + ': pogingen zonder uitkomst') }
            if ($case.ContainsKey('NoBoot')) { Assert-True ($null -eq $parsed.bootTime -and $null -eq $parsed.firstAttempt.sinceBoot -and $null -eq $parsed.lastAttempt.sinceBoot) ($case.Name + ': zonder opstarttijd null') }
            if ($case.ContainsKey('NoApply')) { Assert-True ($null -eq $parsed.applyTime -and $null -eq $parsed.firstAttempt.sinceApply -and $null -eq $parsed.lastAttempt.sinceApply) ($case.Name + ': zonder moment van apply-profile null') }
            else { if ($case.Setup -eq 'ok') { Assert-True ($null -ne $parsed.lastAttempt.sinceApply) ($case.Name + ': het moment van apply-profile is bekend') } }
            if ($case.Setup -ne 'ok') { Assert-True ($null -eq $parsed.firstAttempt -and $null -eq $parsed.lastAttempt) ($case.Name + ': geen eerste en laatste poging') }
            if ($case.ContainsKey('NoUser')) { Assert-True ($world.Calls -notcontains 'CreateUser') ($case.Name + ': er is geen gebruiker gemaakt') }
            elseif ($case.Cleanup) { Assert-Equal 0 $world.Users.Count ($case.Name + ': de gebruiker is weg') }
            Assert-Equal 0 $world.Launches.Count ($case.Name + ': processen gesloten')
            Assert-True (-not $result.Text.Contains($logonSecret)) ($case.Name + ': het wachtwoord staat niet in de uitvoer')
            if (Test-Path -LiteralPath (Join-Path $world.Root 'logs\canary.log')) { Assert-True (-not ([IO.File]::ReadAllText((Join-Path $world.Root 'logs\canary.log'))).Contains($logonSecret)) ($case.Name + ': het wachtwoord staat niet in het logboek') }
        }
        finally {
            Remove-AcceptanceWorld -World $world
        }
    }
}

Invoke-ImageTest -Name 'acceptance -Canary -RecordState: de staat van de kanarie voor deze opstart (running, dan blocked), een eigen account rise-boot-<token>, resten eerst opgeruimd, een eigen logboek' -Action {
    $world = New-AcceptanceWorld -Scenario @{ canaryBlockAfter = 2 }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply -Canary -RecordState -MaxMinutes 6 -IntervalSeconds 25
        Assert-Equal 0 $result.Exit 'afsluitcode 0'
        Assert-Equal 1 $result.Lines.Count 'een uitvoerregel'
        $json = [string] $result.Lines[0]
        Assert-True (Test-RiseCanaryResult -Json $json) 'het resultaat van de kanarie blijft geldig'
        Assert-Equal 'blocked' ($json | ConvertFrom-Json).outcome 'er was een blokkade'
        $written = @($world.Calls | Where-Object { $_ -like 'StateWriter *' })
        Assert-Equal 'StateWriter running,StateWriter blocked' ($written -join ',') 'eerst running, dan de uitkomst'
        Assert-True ([array]::IndexOf(@($world.Calls), 'LeftoverCleanup') -lt [array]::IndexOf(@($world.Calls), 'CreateUser')) 'resten van een eerdere kanarie zijn eerst opgeruimd'
        $final = $world.States[$world.States.Count - 1]
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json ($final | ConvertTo-Json -Depth 6 -Compress) -SchemaFile 'enforcement-state.schema.json').Count 'geldig volgens enforcement-state.schema.json'
        Assert-Equal 'boot' $final['phase'] 'phase boot'
        Assert-Equal 'blocked' $final['state'] 'state blocked'
        Assert-Equal (Format-RiseTime -Time $world.BootTime) $final['bootTime'] 'de opstarttijd van Windows is de ijkwaarde'
        Assert-Equal 3 $final['attempts'] 'drie pogingen'
        Assert-True ($final['blockedAfterSeconds'] -ge 285 -and $final['blockedAfterSeconds'] -lt 320) ('na ongeveer 290 seconden sinds de opstart (de opstart lag 240 seconden voor het begin, de derde poging 50 seconden erna): ' + $final['blockedAfterSeconds'])
        Assert-True ($null -eq $final['repairedBy'] -and @($final['ladder']).Count -eq 0) 'geen herstel nodig'
        Assert-True (Test-RiseObject $final) 'een record'
        Assert-Equal 'running' $world.States[0]['state'] 'het eerste record is running'
        Assert-True ($world.Users.Count -eq 0) 'de gebruiker is weg'
        Assert-True (Test-Path -LiteralPath (Join-Path $world.Root 'logs\boot-canary.log')) 'het logboek heet boot-canary.log'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $world.Root 'logs\canary.log'))) 'en niet canary.log'
        $logText = [IO.File]::ReadAllText((Join-Path $world.Root 'logs\boot-canary.log'))
        Assert-True ($logText -match 'uitkomst: blocked [0-9]+ seconden na het opstarten') 'het logboek noemt de uitkomst'
        Assert-True ($logText -match 'rise-boot-1a2b3c4d') 'het account heet rise-boot-<token>'
        Assert-True (-not $logText.Contains($logonSecret)) 'het wachtwoord staat nergens'
        # Zonder -RecordState blijft alles zoals het was: geen staat, geen opruimen van resten, het account rise-acc-.
        $world2 = New-AcceptanceWorld -Scenario @{ canaryBlockAfter = 1 }
        try {
            $providers2 = New-AcceptanceProviders -World $world2
            $plain = Invoke-Acceptance -World $world2 -Providers $providers2 -Apply -Canary -MaxMinutes 6 -IntervalSeconds 25
            Assert-Equal 'blocked' (([string] $plain.Lines[0]) | ConvertFrom-Json).outcome 'blocked'
            Assert-Equal 0 @($world2.Calls | Where-Object { $_ -like 'StateWriter*' -or $_ -eq 'LeftoverCleanup' }).Count 'zonder -RecordState geen staat en geen opruimen van resten'
            Assert-True (Test-Path -LiteralPath (Join-Path $world2.Root 'logs\canary.log')) 'het logboek heet canary.log'
        }
        finally { Remove-AcceptanceWorld -World $world2 }
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
}

Invoke-ImageTest -Name 'acceptance -Canary -RecordState: op de bouw-VM en voor een geslaagde eerste start doet het script niets; -Phase first-start telt de eerste start niet' -Action {
    foreach ($case in @(
            @{ Name = 'markering van de bouw-VM'; Scenario = @{ buildMarker = $true }; Setup = 'build-vm' },
            @{ Name = 'de eerste start is mislukt'; Scenario = @{ firstBootResult = 'failed' }; Setup = 'first-boot-incomplete' },
            @{ Name = 'de eerste start loopt nog'; Scenario = @{ firstBootResult = 'running' }; Setup = 'first-boot-incomplete' },
            @{ Name = 'er is geen eerste start geweest'; Scenario = @{ firstBootResult = '' }; Setup = 'first-boot-incomplete' })) {
        $world = New-AcceptanceWorld -Scenario $case.Scenario
        try {
            $providers = New-AcceptanceProviders -World $world
            $result = Invoke-Acceptance -World $world -Providers $providers -Apply -Canary -RecordState -MaxMinutes 2 -IntervalSeconds 30
            Assert-Equal 0 $result.Exit ($case.Name + ': afsluitcode 0')
            $json = [string] $result.Lines[0]
            Assert-True (Test-RiseCanaryResult -Json $json) ($case.Name + ': een geldig document')
            $parsed = $json | ConvertFrom-Json
            Assert-Equal $case.Setup $parsed.setup ($case.Name + ': de reden')
            Assert-Equal 'error' $parsed.outcome ($case.Name + ': uitkomst error')
            Assert-Equal 0 $parsed.attempts ($case.Name + ': geen pogingen')
            foreach ($call in 'CreateUser', 'LeftoverCleanup', 'LauncherCheck', 'StateWriter running', 'StateWriter error') { Assert-True ($world.Calls -notcontains $call) ($case.Name + ': ' + $call + ' is niet aangeroepen') }
            Assert-Equal 0 $world.States.Count ($case.Name + ': geen staat geschreven')
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $world.Root 'logs'))) ($case.Name + ': geen logboek')
        }
        finally {
            Remove-AcceptanceWorld -World $world
        }
    }
    # De fase first-start kijkt niet naar de uitkomst van de eerste start (die loopt dan nog), de markering van de bouw-VM blijft wel gelden.
    $world = New-AcceptanceWorld -Scenario @{ firstBootResult = 'running'; canaryBlockAfter = 1 }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply -Canary -RecordState -Phase first-start -MaxMinutes 2 -IntervalSeconds 30
        Assert-Equal 'blocked' (([string] $result.Lines[0]) | ConvertFrom-Json).outcome 'de kanarie draait in de fase first-start'
        Assert-Equal 'first-start' $world.States[$world.States.Count - 1]['phase'] 'de fase staat in de staat'
        # De probe telt alleen de fase boot.
        Assert-True (-not (Test-RiseEnforcementProven -State ([pscustomobject] $world.States[$world.States.Count - 1]) -BootTime $world.BootTime).Proven) 'een kanarie van de fase first-start telt niet als bewijs'
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
}

Invoke-ImageTest -Name 'acceptance -Canary -RecordState zonder blokkade: zonder -Ladder is de uitkomst never, met -Ladder volgt de herstelladder en na welke stap de blokkade kwam' -Action {
    $alwaysRuns = @{ Result = [int64] 42; Event = $false; Connection = $false; File = $false; Running = $false; Effect = $false }
    # Zonder -Ladder: never, geen herstelstap.
    $world = New-AcceptanceWorld -Scenario @{ 'cmd' = $alwaysRuns }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply -Canary -RecordState -MaxMinutes 1 -IntervalSeconds 25
        $final = $world.States[$world.States.Count - 1]
        Assert-Equal 'never' $final['state'] 'never'
        Assert-True ($null -eq $final['blockedAfterSeconds'] -and $null -eq $final['repairedBy']) 'geen blokkade, geen herstel'
        Assert-Equal 0 @($world.Calls | Where-Object { $_ -like 'Repair *' }).Count 'zonder -Ladder geen herstelstap'
        Assert-Equal 'never' (([string] $result.Lines[0]) | ConvertFrom-Json).outcome 'het resultaat zegt ook never'
    }
    finally { Remove-AcceptanceWorld -World $world }

    # Met -Ladder en een stap die helpt: de blokkade komt na converter-task en de rest van de ladder blijft achterwege.
    $world = New-AcceptanceWorld -Scenario @{ blockAfterRepair = 'converter-task' }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply -Canary -RecordState -Ladder -MaxMinutes 1 -IntervalSeconds 25
        $final = $world.States[$world.States.Count - 1]
        Assert-Equal 'blocked' $final['state'] 'blocked'
        Assert-Equal 'converter-task' $final['repairedBy'] 'de eerste stap herstelde het'
        Assert-Equal 'converter-task' (@($final['ladder'] | ForEach-Object { $_['step'] }) -join ',') 'alleen de eerste stap is gedaan'
        Assert-True ($final['ladder'][0]['ok'] -eq $true -and $final['ladder'][0]['detail'] -eq 'nep converter-task') 'de stap en zijn detail staan in de staat'
        Assert-Equal 'Repair converter-task' (@($world.Calls | Where-Object { $_ -like 'Repair *' }) -join ',') 'alleen de eerste stap is aangeroepen'
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json ($final | ConvertTo-Json -Depth 6 -Compress) -SchemaFile 'enforcement-state.schema.json').Count 'geldig volgens het schema'
        Assert-True (Test-RiseCanaryResult -Json ([string] $result.Lines[0])) 'het resultaat blijft geldig'
        $logText = [IO.File]::ReadAllText((Join-Path $world.Root 'logs\boot-canary.log'))
        Assert-True ($logText -match 'herstelstap converter-task: ok' -and $logText -match 'hersteld door converter-task') 'het logboek noemt de stap en dat die hielp'
        Assert-True (@($world.States | Where-Object { $_['state'] -ceq 'running' -and @($_['ladder']).Count -gt 0 }).Count -ge 1) 'de staat met de stap erin is tussendoor weggeschreven'
    }
    finally { Remove-AcceptanceWorld -World $world }

    # De derde stap helpt: de volgorde is converter-task, gpupdate, service-restart en elke stap kreeg zijn eigen venster.
    $world = New-AcceptanceWorld -Scenario @{ blockAfterRepair = 'service-restart'; repairFails = @('converter-task') }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply -Canary -RecordState -Ladder -MaxMinutes 1 -IntervalSeconds 25
        $final = $world.States[$world.States.Count - 1]
        Assert-Equal 'blocked' $final['state'] 'blocked na de derde stap'
        Assert-Equal 'service-restart' $final['repairedBy'] 'de herstart van de service herstelde het'
        Assert-Equal 'converter-task,gpupdate,service-restart' (@($final['ladder'] | ForEach-Object { $_['step'] }) -join ',') 'de volgorde van de ladder'
        Assert-Equal 'False,True,True' (@($final['ladder'] | ForEach-Object { [string] $_['ok'] }) -join ',') 'een stap die mislukte staat als niet ok, de ladder gaat door'
        Assert-True ($final['attempts'] -ge 4) ('elke stap kreeg een venster met pogingen: ' + $final['attempts'])
    }
    finally { Remove-AcceptanceWorld -World $world }

    # Niets helpt, een stap gooit een fout en de service is gestopt: start-service komt eerst, de uitkomst is never.
    $world = New-AcceptanceWorld -Scenario @{ 'cmd' = $alwaysRuns; serviceStatus = 'Stopped'; repairThrows = @('service-restart') }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply -Canary -RecordState -Ladder -MaxMinutes 1 -IntervalSeconds 25
        $final = $world.States[$world.States.Count - 1]
        Assert-Equal 'never' $final['state'] 'never: niets hielp'
        Assert-Equal 'start-service,converter-task,gpupdate,service-restart' (@($final['ladder'] | ForEach-Object { $_['step'] }) -join ',') 'start-service eerst, dan de ladder'
        $restart = @($final['ladder'] | Where-Object { $_['step'] -ceq 'service-restart' })[0]
        Assert-True ($restart['ok'] -eq $false -and $restart['detail'].StartsWith('fout: ')) 'een stap die een fout gooit is niet ok, met de reden'
        Assert-True ($null -eq $final['repairedBy']) 'niets herstelde het'
        $json = [string] $result.Lines[0]
        Assert-True (Test-RiseCanaryResult -Json $json) 'het resultaat blijft geldig, ook met veel pogingen'
        Assert-Equal 'never' ($json | ConvertFrom-Json).outcome 'het resultaat zegt never'
        Assert-Equal 0 $world.Users.Count 'de gebruiker is weg'
    }
    finally { Remove-AcceptanceWorld -World $world }
}

Invoke-ImageTest -Name 'acceptance -Canary -RecordState -Ladder: zijn de omgezette bestanden van AppLocker er niet of te oud, dan een enkele poging en meteen de ladder; anders het venster van MaxMinutes minuten' -Action {
    $alwaysRuns = @{ Result = [int64] 42; Event = $false; Connection = $false; File = $false; Running = $false; Effect = $false }
    # Verse bestanden: het venster van 4 minuten blijft (elke 20 seconden een poging), daarna de ladder.
    $world = New-AcceptanceWorld -Scenario @{ artifacts = 'fresh'; blockAfterRepair = 'converter-task' }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply -Canary -RecordState -Ladder -MaxMinutes 4 -IntervalSeconds 20
        $final = $world.States[$world.States.Count - 1]
        Assert-Equal 'blocked' $final['state'] 'blocked na de ladder'
        Assert-Equal 'converter-task' $final['repairedBy'] 'de eerste stap herstelde het'
        Assert-True ($final['attempts'] -ge 12) ('met verse bestanden het hele venster van 4 minuten: ' + $final['attempts'] + ' pogingen')
        Assert-True ($final['ladder'][0]['after'] -ge 240) ('de eerste stap pas na het venster: ' + $final['ladder'][0]['after'] + ' seconden')
        Assert-Equal 1 @($world.Calls | Where-Object { $_ -ceq 'AppLockerArtifacts' }).Count 'de bestanden zijn een keer bekeken'
        $logText = [IO.File]::ReadAllText((Join-Path $world.Root 'logs\boot-canary.log'))
        Assert-True ($logText -match 'omgezette bestanden van AppLocker: fresh \(nep fresh\)') 'het logboek noemt de staat'
        Assert-True ($logText -match 'geen blokkade na 4 minuten; de herstelladder: converter-task' -and $logText -notmatch 'meteen de herstelladder') 'de gewone tekst van de ladder'
    }
    finally { Remove-AcceptanceWorld -World $world }

    # Ontbrekende of oude bestanden: een enkele poging, dan meteen de ladder; de blokkade komt na de eerste stap.
    foreach ($state in 'stale', 'missing') {
        $world = New-AcceptanceWorld -Scenario @{ artifacts = $state; blockAfterRepair = 'converter-task' }
        try {
            $providers = New-AcceptanceProviders -World $world
            $result = Invoke-Acceptance -World $world -Providers $providers -Apply -Canary -RecordState -Ladder -MaxMinutes 4 -IntervalSeconds 20
            $final = $world.States[$world.States.Count - 1]
            Assert-Equal 'blocked' $final['state'] ($state + ': blocked')
            Assert-Equal 'converter-task' $final['repairedBy'] ($state + ': de eerste stap herstelde het')
            Assert-True ($final['attempts'] -le 3) ($state + ': een enkele poging voor de ladder en een of twee erna: ' + $final['attempts'])
            Assert-True ($final['ladder'][0]['after'] -lt 60) ($state + ': de eerste stap meteen: ' + $final['ladder'][0]['after'] + ' seconden na het begin')
            Assert-True ($final['blockedAfterSeconds'] -lt 240 + 60) ($state + ': de blokkade ruim voor het einde van het gewone venster (sinds de opstart, die 240 seconden voor het begin lag): ' + $final['blockedAfterSeconds'])
            $json = [string] $result.Lines[0]
            Assert-True (Test-RiseCanaryResult -Json $json) ($state + ': het resultaat blijft geldig')
            Assert-Equal 0 @(Test-JsonAgainstSchema -Json ($final | ConvertTo-Json -Depth 6 -Compress) -SchemaFile 'enforcement-state.schema.json').Count ($state + ': de staat volgt het schema')
            $logText = [IO.File]::ReadAllText((Join-Path $world.Root 'logs\boot-canary.log'))
            Assert-True ($logText -match ('omgezette bestanden van AppLocker: ' + $state + ' \(nep ' + $state + '\); vergeleken met 2026-')) ($state + ': het logboek noemt de staat en het moment waarmee is vergeleken')
            Assert-True ($logText -match 'geen blokkade bij de eerste poging en de omgezette bestanden van AppLocker zijn niet nieuw; meteen de herstelladder \(geen venster van 4 minuten\): converter-task, gpupdate, service-restart') ($state + ': het logboek zegt waarom de ladder meteen begint')
            Assert-True ($world.Users.Count -eq 0) ($state + ': de gebruiker is weg')
        }
        finally { Remove-AcceptanceWorld -World $world }
    }

    # Is de eerste poging al geblokkeerd (de bestanden waren niet nodig), dan is er geen ladder en geen herstel.
    $world = New-AcceptanceWorld -Scenario @{ artifacts = 'stale'; canaryBlockAfter = 0 }
    try {
        $providers = New-AcceptanceProviders -World $world
        [void] (Invoke-Acceptance -World $world -Providers $providers -Apply -Canary -RecordState -Ladder -MaxMinutes 4 -IntervalSeconds 20)
        $final = $world.States[$world.States.Count - 1]
        Assert-Equal 'blocked' $final['state'] 'blocked bij de eerste poging'
        Assert-True ($final['attempts'] -eq 1 -and $null -eq $final['repairedBy'] -and @($final['ladder']).Count -eq 0) 'een poging, geen herstel'
        Assert-Equal 0 @($world.Calls | Where-Object { $_ -like 'Repair *' }).Count 'geen herstelstap'
    }
    finally { Remove-AcceptanceWorld -World $world }

    # Een gestopte service: start-service eerst. Helpt niets, dan is de uitkomst never, na de hele ladder.
    $world = New-AcceptanceWorld -Scenario @{ artifacts = 'missing'; 'cmd' = $alwaysRuns; serviceStatus = 'Stopped' }
    try {
        $providers = New-AcceptanceProviders -World $world
        [void] (Invoke-Acceptance -World $world -Providers $providers -Apply -Canary -RecordState -Ladder -MaxMinutes 4 -IntervalSeconds 20)
        $final = $world.States[$world.States.Count - 1]
        Assert-Equal 'never' $final['state'] 'never: niets hielp'
        Assert-Equal 'start-service,converter-task,gpupdate,service-restart' (@($final['ladder'] | ForEach-Object { $_['step'] }) -join ',') 'start-service eerst, dan de ladder'
        Assert-True ($final['ladder'][0]['after'] -lt 60) 'de ladder begint meteen'
        Assert-True ($null -eq $final['repairedBy']) 'niets herstelde het'
    }
    finally { Remove-AcceptanceWorld -World $world }

    # Niet te lezen (unknown, of een provider die faalt) en zonder -Ladder: het venster blijft zoals het was.
    foreach ($case in @(
            @{ Name = 'unknown'; Scenario = @{ artifacts = 'unknown'; blockAfterRepair = 'converter-task' }; Ladder = $true; Asked = 1 },
            @{ Name = 'de provider faalt'; Scenario = @{ artifactsThrow = $true; blockAfterRepair = 'converter-task' }; Ladder = $true; Asked = 1 },
            @{ Name = 'stale zonder -Ladder'; Scenario = @{ artifacts = 'stale'; canaryBlockAfter = 40 }; Ladder = $false; Asked = 0 })) {
        $world = New-AcceptanceWorld -Scenario $case.Scenario
        try {
            $providers = New-AcceptanceProviders -World $world
            if ($case.Ladder) { [void] (Invoke-Acceptance -World $world -Providers $providers -Apply -Canary -RecordState -Ladder -MaxMinutes 4 -IntervalSeconds 20) }
            else { [void] (Invoke-Acceptance -World $world -Providers $providers -Apply -Canary -RecordState -MaxMinutes 4 -IntervalSeconds 20) }
            $final = $world.States[$world.States.Count - 1]
            Assert-True ($final['attempts'] -ge 12) ($case.Name + ': het hele venster van 4 minuten: ' + $final['attempts'] + ' pogingen')
            Assert-Equal $case.Asked @($world.Calls | Where-Object { $_ -ceq 'AppLockerArtifacts' }).Count ($case.Name + ': aantal keren dat de bestanden zijn bekeken')
            $logText = [IO.File]::ReadAllText((Join-Path $world.Root 'logs\boot-canary.log'))
            Assert-True ($logText -notmatch 'meteen de herstelladder') ($case.Name + ': geen directe ladder')
            if ($case.Name -ceq 'de provider faalt') { Assert-True ($logText -match 'de omgezette bestanden van AppLocker zijn niet te lezen: state niet te lezen' -and $logText -match 'omgezette bestanden van AppLocker: unknown') 'de fout staat in het logboek en de staat is unknown' }
        }
        finally { Remove-AcceptanceWorld -World $world }
    }
}

Invoke-ImageTest -Name 'acceptance -Canary -RecordState -Ladder: een trage VM (bestanden ontbreken, de omzetting komt pas na gpupdate bij de eerste omzetting van de service) herstelt binnen ongeveer drie minuten na het opstarten, met de ladder die de metingen voorschrijven' -Action {
    # De kanarie start 45 seconden na het opstarten; de bestanden ontbreken, dus meteen de ladder. [AFGELEID uit de metingen op de runner] De service draait dan ongeveer 30 seconden; converter-task schrijft niets (een ongewijzigd beleid);
    # gpupdate laat een melding van het groepsbeleid wachten tot de eerste omzetting van de service, ongeveer 117 seconden na haar start (hier: 130 seconden na het opstarten); daarna is er een blokkade. NIET GEMETEN op een Azure-VM.
    $world = New-AcceptanceWorld -Scenario @{ bootAgo = 45; artifacts = 'missing'; serviceAge = 100; blockAfterRepair = 'gpupdate'; blockNotBeforeSinceBoot = 130 }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply -Canary -RecordState -Ladder -MaxMinutes 4 -IntervalSeconds 20
        $final = $world.States[$world.States.Count - 1]
        Assert-Equal 'blocked' $final['state'] 'de trage VM herstelt'
        Assert-Equal 'gpupdate' $final['repairedBy'] 'gpupdate herstelde het'
        Assert-Equal 'converter-task,gpupdate' (@($final['ladder'] | ForEach-Object { $_['step'] }) -join ',') 'de herstart van de service was niet nodig'
        Assert-True ($final['blockedAfterSeconds'] -ge 130 -and $final['blockedAfterSeconds'] -le 180) ('de eerste blokkade binnen ongeveer drie minuten na het opstarten: ' + $final['blockedAfterSeconds'] + ' seconden')
    }
    finally { Remove-AcceptanceWorld -World $world }

    # Dezelfde VM, maar gpupdate helpt niet en alleen een echte herstart van de service met gpupdate erna wel: de ladder wacht 150 seconden en haalt het binnen ongeveer vijf minuten na het opstarten.
    $world = New-AcceptanceWorld -Scenario @{ bootAgo = 45; artifacts = 'missing'; serviceAge = 100; blockAfterRepair = 'service-restart'; blockNotBeforeSinceBoot = 300 }
    try {
        $providers = New-AcceptanceProviders -World $world
        [void] (Invoke-Acceptance -World $world -Providers $providers -Apply -Canary -RecordState -Ladder -MaxMinutes 4 -IntervalSeconds 20)
        $final = $world.States[$world.States.Count - 1]
        Assert-Equal 'blocked' $final['state'] 'ook na de herstart van de service herstelt de VM, binnen het venster van 150 seconden'
        Assert-Equal 'converter-task,gpupdate,service-restart' (@($final['ladder'] | ForEach-Object { $_['step'] }) -join ',') 'de hele ladder'
        Assert-True ($final['blockedAfterSeconds'] -ge 300 -and $final['blockedAfterSeconds'] -le 340) ('binnen ongeveer vijf minuten na het opstarten: ' + $final['blockedAfterSeconds'] + ' seconden')
    }
    finally { Remove-AcceptanceWorld -World $world }
}

Invoke-ImageTest -Name 'acceptance -Canary -RecordState -Ladder: het venster na een herstelstap: 60 seconden, na gpupdate tot de service 140 seconden draait, 150 seconden na een echte herstart en kort na een stap die niets deed' -Action {
    $alwaysRuns = @{ Result = [int64] 42; Event = $false; Connection = $false; File = $false; Running = $false; Effect = $false }
    $cases = @(
        @{ Name = 'een oude service'; Scenario = @{ serviceAge = 300 }; GpMin = 55; GpMax = 75; EndMin = 140; EndMax = 170 },
        @{ Name = 'een verse service (20 seconden)'; Scenario = @{ serviceAge = 20 }; GpMin = 115; GpMax = 135; EndMin = 140; EndMax = 170 },
        @{ Name = 'een leeftijd die niet te lezen is'; Scenario = @{ serviceAgeThrows = $true }; GpMin = 140; GpMax = 170; EndMin = 140; EndMax = 170 },
        @{ Name = 'een herstart die niet gebeurde'; Scenario = @{ serviceAge = 300; repairFails = @('service-restart') }; GpMin = 55; GpMax = 75; EndMin = 0; EndMax = 30 })
    foreach ($case in $cases) {
        $scenario = @{ artifacts = 'missing'; 'cmd' = $alwaysRuns }
        foreach ($key in $case.Scenario.Keys) { $scenario[$key] = $case.Scenario[$key] }
        $world = New-AcceptanceWorld -Scenario $scenario
        try {
            $providers = New-AcceptanceProviders -World $world
            [void] (Invoke-Acceptance -World $world -Providers $providers -Apply -Canary -RecordState -Ladder -MaxMinutes 4 -IntervalSeconds 20)
            $final = $world.States[$world.States.Count - 1]
            Assert-Equal 'converter-task,gpupdate,service-restart' (@($final['ladder'] | ForEach-Object { $_['step'] }) -join ',') ($case.Name + ': de ladder')
            $afters = @($final['ladder'] | ForEach-Object { [double] $_['after'] })
            $converterWindow = $afters[1] - $afters[0]
            $gpWindow = $afters[2] - $afters[1]
            $started = [datetime] $final['startedTime']
            $ended = [datetime] $final['time']
            $endWindow = ($ended - $started).TotalSeconds - $afters[2]
            Assert-True ($converterWindow -ge 55 -and $converterWindow -le 75) ($case.Name + ': na converter-task ongeveer 60 seconden: ' + [int] $converterWindow)
            Assert-True ($gpWindow -ge $case.GpMin -and $gpWindow -le $case.GpMax) ($case.Name + ': na gpupdate ' + $case.GpMin + ' tot ' + $case.GpMax + ' seconden: ' + [int] $gpWindow)
            Assert-True ($endWindow -ge $case.EndMin -and $endWindow -le $case.EndMax) ($case.Name + ': na service-restart ' + $case.EndMin + ' tot ' + $case.EndMax + ' seconden: ' + [int] $endWindow)
            Assert-Equal 'never' $final['state'] ($case.Name + ': niets hielp')
        }
        finally { Remove-AcceptanceWorld -World $world }
    }
}

Invoke-ImageTest -Name 'acceptance -Canary -RecordState: een fout bij het schrijven van de staat of het opruimen van resten stopt de kanarie niet, en een launcher die niet bruikbaar is geeft de staat error' -Action {
    $world = New-AcceptanceWorld -Scenario @{ canaryBlockAfter = 1; stateWriterThrows = $true; leftoverCleanupThrows = $true }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply -Canary -RecordState -MaxMinutes 2 -IntervalSeconds 30
        Assert-Equal 0 $result.Exit 'afsluitcode 0'
        Assert-Equal 'blocked' (([string] $result.Lines[0]) | ConvertFrom-Json).outcome 'de kanarie liep door en vond de blokkade'
        $logText = [IO.File]::ReadAllText((Join-Path $world.Root 'logs\boot-canary.log'))
        Assert-True ($logText -match 'de staat is niet geschreven: de schijf is vol') 'de fout staat in het logboek'
        Assert-True ($logText -match 'resten van een eerdere kanarie niet opgeruimd: Get-LocalUser mislukte') 'ook die fout'
        Assert-Equal 0 $world.Users.Count 'de gebruiker is weg'
    }
    finally { Remove-AcceptanceWorld -World $world }

    $world = New-AcceptanceWorld -Scenario @{ launcherUnavailable = 'language-mode=ConstrainedLanguage; add-type-failed: Cannot add type' }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply -Canary -RecordState -MaxMinutes 2 -IntervalSeconds 30
        Assert-Equal 'launcher-unavailable' (([string] $result.Lines[0]) | ConvertFrom-Json).setup 'launcher-unavailable'
        Assert-Equal 'StateWriter running,StateWriter error' (@($world.Calls | Where-Object { $_ -like 'StateWriter *' }) -join ',') 'running en daarna error'
        $final = $world.States[$world.States.Count - 1]
        Assert-Equal 'error' $final['state'] 'de staat is error'
        Assert-True (([string] $final['diagnose']).Contains('ConstrainedLanguage')) 'de diagnose noemt de reden'
        Assert-True ($world.Calls -notcontains 'CreateUser') 'er is geen gebruiker gemaakt'
    }
    finally { Remove-AcceptanceWorld -World $world }

    # De voorbereiding mislukt (geen batch-logon): de staat is error en het account is opgeruimd.
    $world = New-AcceptanceWorld -Scenario @{ preflight = @{ Launch = @{ Stage = 'logon'; Error = 1385 } } }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply -Canary -RecordState -MaxMinutes 2 -IntervalSeconds 30
        $final = $world.States[$world.States.Count - 1]
        Assert-Equal 'error' $final['state'] 'error'
        Assert-Equal 0 $final['attempts'] 'geen pogingen'
        Assert-Equal 0 $world.Users.Count 'het account is opgeruimd'
    }
    finally { Remove-AcceptanceWorld -World $world }
}

Invoke-ImageTest -Name 'acceptance -Canary: onder Constrained Language Mode meldt -Apply -Canary launcher-unavailable met een document van de kanarie' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        $root = Join-Path $workspace 'RISE'
        $driver = Join-Path $workspace 'driver.ps1'
        $quoted = (($providerNames | ForEach-Object { "'" + $_ + "'" }) -join ',')
        $text = @'
$ExecutionContext.SessionState.LanguageMode = 'ConstrainedLanguage'
Write-Output ('mode=' + $ExecutionContext.SessionState.LanguageMode)
$providers = @{}
foreach ($n in @@NAMES@@) { $providers[$n] = { throw 'tripwire' } }
& '@@SCRIPT@@' -Apply -Canary -MaxMinutes 2 -IntervalSeconds 30 -Root '@@ROOT@@' -Providers $providers
Write-Output ('exit=' + $LASTEXITCODE)
'@
        $text = $text.Replace('@@NAMES@@', $quoted).Replace('@@SCRIPT@@', $acceptanceScript).Replace('@@ROOT@@', $root)
        [IO.File]::WriteAllText($driver, $text, [Text.Encoding]::ASCII)
        $powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $output = @(& $powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $driver 2>&1 | ForEach-Object { [string] $_ })
        Assert-Equal 'mode=ConstrainedLanguage' $output[0] ('de sessie draait in Constrained Language Mode: ' + ($output -join ' | '))
        Assert-Equal 'exit=0' $output[$output.Count - 1] 'afsluitcode 0'
        Assert-Equal 3 $output.Count ('precies een document: ' + ($output -join ' | '))
        $json = $output[1]
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'canary-result.schema.json').Count 'geldig volgens het schema van de kanarie'
        $parsed = $json | ConvertFrom-Json
        Assert-Equal 'launcher-unavailable' $parsed.setup 'eigen code'
        Assert-Equal 'error' $parsed.outcome 'uitkomst error'
        Assert-Equal 30 $parsed.interval 'het interval is overgenomen'
        Assert-Equal 2 $parsed.maxMinutes 'de tijdslimiet is overgenomen'
        Assert-True $parsed.cleanup 'er is niets gewijzigd'
        Assert-True (([string] $parsed.diagnose).Contains('language-mode=ConstrainedLanguage')) ('de diagnose noemt de taalmodus: ' + $parsed.diagnose)
        Assert-True (Test-RiseCanaryResult -Json $json) 'de lezer accepteert het document'
        Assert-True (-not (Test-Path -LiteralPath $root)) 'er is niets aangemaakt: geen map, geen logboek'
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'acceptance -Canary -RecordState: onder Constrained Language Mode schrijft het script state\enforcement.json met uitkomst error, zodat de probe niet eeuwig wacht' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        $root = Join-Path $workspace 'RISE'
        New-Item -ItemType Directory -Path (Join-Path $root 'state') -Force | Out-Null
        $driver = Join-Path $workspace 'driver.ps1'
        $quoted = (($providerNames | ForEach-Object { "'" + $_ + "'" }) -join ',')
        $text = @'
$ExecutionContext.SessionState.LanguageMode = 'ConstrainedLanguage'
Write-Output ('mode=' + $ExecutionContext.SessionState.LanguageMode)
$providers = @{}
foreach ($n in @@NAMES@@) { $providers[$n] = { throw 'tripwire' } }
& '@@SCRIPT@@' -Apply -Canary -RecordState -Ladder -MaxMinutes 2 -IntervalSeconds 30 -Root '@@ROOT@@' -Providers $providers
Write-Output ('exit=' + $LASTEXITCODE)
'@
        $text = $text.Replace('@@NAMES@@', $quoted).Replace('@@SCRIPT@@', $acceptanceScript).Replace('@@ROOT@@', $root)
        [IO.File]::WriteAllText($driver, $text, [Text.Encoding]::ASCII)
        $powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $output = @(& $powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $driver 2>&1 | ForEach-Object { [string] $_ })
        Assert-Equal 'mode=ConstrainedLanguage' $output[0] ('de sessie draait in Constrained Language Mode: ' + ($output -join ' | '))
        Assert-Equal 'exit=0' $output[$output.Count - 1] 'afsluitcode 0'
        $statePath = Join-Path $root 'state\enforcement.json'
        Assert-True (Test-Path -LiteralPath $statePath -PathType Leaf) ('de staat is geschreven: ' + ($output -join ' | '))
        $stateText = [IO.File]::ReadAllText($statePath)
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json $stateText -SchemaFile 'enforcement-state.schema.json').Count 'geldig volgens enforcement-state.schema.json'
        $state = $stateText | ConvertFrom-Json
        Assert-Equal 'error' $state.state 'de uitkomst is error'
        Assert-Equal 'boot' $state.phase 'de fase is boot'
        Assert-True (([string] $state.diagnose).Contains('ConstrainedLanguage')) ('de diagnose noemt de taalmodus: ' + $state.diagnose)
        $proven = Test-RiseEnforcementProven -State $state -BootTime ([datetime]::Parse($state.bootTime, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal))
        Assert-Equal 'applocker-proof-error' $proven.Code 'de probe meldt applocker-proof-error en wacht niet eeuwig'

        # Op de bouw-VM (markering) schrijft het script niets: Prepare-Capture.ps1 eist dat state daar leeg is (controle rise-state-leeg), ook na de herstart voor het vastleggen.
        Remove-Item -LiteralPath $statePath
        [IO.File]::WriteAllText((Join-Path $root 'state\build-vm.marker'), 'build-vm', [Text.Encoding]::ASCII)
        $buildOutput = @(& $powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $driver 2>&1 | ForEach-Object { [string] $_ })
        Assert-Equal 'exit=0' $buildOutput[$buildOutput.Count - 1] ('afsluitcode 0 op de bouw-VM: ' + ($buildOutput -join ' | '))
        Assert-True (-not (Test-Path -LiteralPath $statePath)) ('met de markering van de bouw-VM schrijft het script geen staat: ' + ($buildOutput -join ' | '))
        Assert-Equal 'build-vm.marker' (@(Get-ChildItem -LiteralPath (Join-Path $root 'state') -Force | ForEach-Object { $_.Name }) -join ',') 'er staat alleen de markering in state'
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Write-TestSummary
