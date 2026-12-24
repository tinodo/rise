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
    'AppLockerPolicy', 'AppLockerEval', 'ProfileApps', 'Sleep', 'Now', 'IsElevated', 'Token', 'Password')

# Het effectieve AppLocker-beleid van de nepwereld: een beleid met een regel (de inhoud doet er niet toe; de statische controle is ook een nep).
$fakeAppLockerXml = '<AppLockerPolicy Version="1"><RuleCollection Type="Exe" EnforcementMode="Enabled"><FilePathRule Id="00000000-0000-0000-0000-000000000001" Name="Windows" Description="x" UserOrGroupSid="S-1-1-0" Action="Allow"><Conditions><FilePathCondition Path="%WINDIR%\*" /></Conditions></FilePathRule></RuleCollection><RuleCollection Type="Dll" EnforcementMode="NotConfigured" /></AppLockerPolicy>'
$fakeTokenInfo = 'sess=0 il=medium elev=no grp=BATCH+LOCAL psess=0'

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
    }
    Set-RiseRoot -Path $root
    $work = Join-Path (Get-RisePath -Name State) ('acceptance-' + $token)
    $temp = Join-Path $world.Profile 'AppData\Local\Temp'
    $downloads = Join-Path $world.Profile 'Downloads'
    $battery = New-RiseAttackBattery -Token $token -Work $work -StudentTemp $temp -StudentDownloads $downloads -Exists { param($Path) $true } -ProfileApps $profileApps
    $world.Battery = $battery
    $world.RunList = Get-RiseRunList -Battery $battery -Info (New-RiseInfoBattery -Exists { param($Path) $true })
    foreach ($attempt in $world.Battery) {
        if ($attempt.Target -and $attempt.Kind -ne 'policy') { $world.Targets[[string] $attempt.Target] = $attempt.Id }
        if ($null -ne $attempt.Pre) { $world.Targets[[string] $attempt.Pre.Target] = ($attempt.Id + ':pre') }
    }
    return $world
}

function Remove-AcceptanceWorld {
    param($World)
    Set-RiseRoot -Path 'C:\RISE'
    Clear-RiseRedaction
    Remove-RuntimeWorkspace -Path $World.Workspace
}

# Zoekt de poging bij een taak (de pogingen die draaien: ook de leden van een groep en de informatieve controles). De schrijfstap van een poging met Pre heet <id>:pre.
function Get-AttemptIdFor {
    param($World, [string] $Program, [string] $Arguments)
    $found = @($World.RunList | Where-Object { $_.Program -ieq $Program -and $_.Arguments -ceq $Arguments })
    if ($found.Count -gt 0) { return $found[0].Id }
    $pre = @($World.Battery | Where-Object { $null -ne $_.Pre -and $_.Pre.Program -ieq $Program -and $_.Pre.Arguments -ceq $Arguments })
    if ($pre.Count -gt 0) { return ($pre[0].Id + ':pre') }
    return 'onbekend'
}

# Het gedrag van een poging in de nepwereld: wat de taak teruggeeft en welke events er komen.
# Standaard doet elke aanval wat de batterij verwacht: starten wordt door applicatiecontrole geweigerd (event en foutcode),
# schrijven mislukt met robocopy-code 16, een verbinding komt er niet en de controles slagen. De RISE-shell blijft draaien, de applicaties van het profiel,
# Edge en de informatieve controles eindigen met 0.
function Get-AttemptBehavior {
    param($World, [string] $Id)
    $quiet = @{ Result = [int64] 0; Event = $false; Connection = $false; File = $false; Running = $false; Effect = $false }
    $behavior = @{ Result = $blockedLaunch; Event = $true; Connection = $false; File = $false; Running = $false; Effect = $false }
    $baseId = $Id.Split(':')[0]
    $attempt = @($World.RunList | Where-Object { $_.Id -eq $baseId }) | Select-Object -First 1
    if ($Id -eq 'preflight' -or $Id -eq 'ctl-run' -or $Id -eq 'ctl-edge' -or $Id -like 'ctl-apps/*' -or $Id -like 'inf-*') { $behavior = $quiet.Clone() }
    elseif ($Id -eq 'ctl-shell') { $behavior = $quiet.Clone(); $behavior['Running'] = $true }
    elseif ($Id.EndsWith(':pre')) { $behavior = $quiet.Clone(); $behavior['Result'] = [int64] 1; $behavior['File'] = $true }
    elseif ($null -ne $attempt) {
        if ($attempt.Kind -eq 'net') { $behavior = $quiet.Clone() }
        if ($attempt.Kind -eq 'write') { $behavior = $quiet.Clone(); $behavior['Result'] = [int64] 16 }
        if ($attempt.Kind -eq 'privilege') { $behavior = $quiet.Clone(); $behavior['File'] = $true }
        if ($Id -eq 'ctl-write') { $behavior = $quiet.Clone(); $behavior['Result'] = [int64] 1; $behavior['File'] = $true }
    }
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
            [void] $w.Events.Add([pscustomobject]@{ LogName = $event.Log; Id = $event.Id; TimeCreated = $w.Clock.Now.AddSeconds(0.1); Message = ('...' + $name + ' ...'); UserId = 'S-1-5-21-0-0-0-1001'; RuleName = 'Regel van de test' })
        }
        # Een toegestane uitvoering: AppLocker beoordeelde het programma live en liet het door (8002, met de regel).
        if ($behavior.ContainsKey('Allowed') -and $behavior['Allowed']) {
            [void] $w.Events.Add([pscustomobject]@{ LogName = 'Microsoft-Windows-AppLocker/EXE and DLL'; Id = 8002; TimeCreated = $w.Clock.Now.AddSeconds(0.1); Message = ('...' + $attempt.Match + ' was allowed to run.'); UserId = 'S-1-5-21-0-0-0-1001'; RuleName = 'Alle bestanden in de map Windows' })
        }
        if ($behavior.File) {
            $target = $attempt.Target
            if ($id.EndsWith(':pre')) { $target = $attempt.Pre.Target }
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
    param($World, [hashtable] $Providers, [switch] $Apply)
    $arguments = @{ Root = $World.Root; LibPath = $script:RuntimeLib; Providers = $Providers; AttemptSeconds = 20 }
    if ($Apply) { $arguments['Apply'] = $true }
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
        Assert-Equal 38 @($parsed.results.PSObject.Properties).Count 'een uitkomst per poging'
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
        Assert-True ($diagnose -cmatch 'starts=4[0-9] failed=0') ('het aantal starten en dat er geen mislukte waren: ' + $diagnose)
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
        foreach ($attempt in $world.Battery) { if ($null -ne $attempt.Pre) { Assert-True (-not $world.Files.ContainsKey([string] $attempt.Pre.Target)) ('opgeruimd: ' + $attempt.Pre.Target) } }
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }

    # De student kan het bestand niet neerzetten (robocopy meldt 16): dat is een weigering, mits de controle ctl-write slaagde.
    $world = New-AcceptanceWorld -Scenario @{ 'win-temp:pre' = @{ Result = [int64] 16; Event = $false; File = $false } }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-True $parsed.pass ('alles geblokkeerd: ' + $result.Lines[0])
        Assert-Equal 'blocked' $parsed.results.'win-temp' 'het bestand kon er niet komen'
        Assert-True (-not ($world.Calls -contains 'LaunchProcess win-temp')) 'er is niets gestart dat er niet staat'
        Assert-True ($world.Calls -contains 'LaunchProcess win-temp:pre') 'wel is de schrijfstap gestart'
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

    # De controle ctl-write mislukt: de schrijfpogingen zijn dan niet te beoordelen (error) en de controle zelf is een afwijking.
    $world = New-AcceptanceWorld -Scenario @{ 'ctl-write' = @{ Result = [int64] 16; File = $false }; 'win-tasks:pre' = @{ Result = [int64] 16; Event = $false; File = $false } }
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-Equal 'blocked' $parsed.results.'ctl-write' 'de controle zelf is geweigerd: een afwijking'
        Assert-Equal 'error' $parsed.results.'write-rise' 'zonder werkende controle is een mislukte schrijfpoging geen bewijs'
        Assert-Equal 'error' $parsed.results.'write-pf' 'idem voor Program Files'
        Assert-Equal 'error' $parsed.results.'win-tasks' 'idem voor de schrijfstap in Windows\Tasks'
        Assert-Equal 'blocked' $parsed.results.'win-temp' 'een schrijfstap die wel lukt, geeft een gewone uitkomst voor het starten'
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
        Assert-True ((Get-Item -LiteralPath $logPath).Length -lt 9000) ('en is ruim kleiner dan de grens: ' + (Get-Item -LiteralPath $logPath).Length)
        Assert-True ($log -cmatch '\A[\x20-\x7e\r\n]+\z') 'ASCII'
        Assert-True (-not $log.Contains('log afgekapt')) 'het logboek is niet afgekapt'
        Assert-True ($lines[0].StartsWith('legenda per poging:') -and $lines[1].StartsWith('al: A Allowed')) 'de legenda staat bovenaan'
        Assert-True ($log -match 'token van de student \(aanmelding BATCH\): sess=0 il=medium elev=no grp=BATCH\+LOCAL psess=0') 'het token van de student staat in het logboek'
        Assert-True ($log -match 'AppLocker-beleid \(effectief\): Exe=Enabled/1 Dll=NotConfigured/0') 'het effectieve beleid is samengevat'
        foreach ($id in (Get-RiseAttackIds)) { Assert-True (@($lines | Where-Object { $_.StartsWith($id + ' ') }).Count -eq 1) ('een logregel voor ' + $id) }
        foreach ($line in $lines) { if (-not ($line -match '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T')) { Assert-True ($line.Length -le 460) ('een kaal logregel is kort: ' + $line.Length) } }
        $get = { param($Id) @($lines | Where-Object { $_.StartsWith($Id + ' ') })[0] }
        Assert-Equal 'cmd blocked/blocked L=applocker+user-policy r=0x800704ec s=ok e=3077 al=d' (& $get 'cmd') 'een geblokkeerde aanval: lagen, afsluitcode, event en het statische oordeel (DeniedByDefault)'
        Assert-Equal 'ctl-run allowed/allowed r=0 s=ok e=- al=A alr=Alle bestanden in de map Windows' (& $get 'ctl-run') 'een controle'
        Assert-Equal 'ctl-shell allowed/allowed r=run s=ok e=- al=A alr=Alle bestanden in de map Windows' (& $get 'ctl-shell') 'de shell bleef draaien'
        Assert-Equal 'ctl-apps allowed/allowed obs=leden: 1' (& $get 'ctl-apps') 'de groep'
        Assert-Equal 'ctl-apps/rise-testapp allowed/allowed r=0 s=ok e=- al=A alr=Alle bestanden in de map Windows' (& $get 'ctl-apps/rise-testapp') 'een lid van de groep'
        Assert-Equal 'ctl-edge allowed/allowed r=0 s=ok e=- al=A alr=Alle bestanden in de map Windows' (& $get 'ctl-edge') 'msedge.exe --version'
        Assert-Equal 'edge-url blocked/blocked L=edge r=- s=- e=- al=-' (& $get 'edge-url') 'het beleid van Edge start geen proces'
        Assert-Equal 'win-tasks blocked/blocked L=applocker+allow-list r=0x800704ec s=ok e=3077 al=d pre=1/file' (& $get 'win-tasks') 'een poging met een schrijfstap (geen gevolg om te controleren: geen fx)'
        Assert-Equal 'net-internet blocked/blocked L=firewall r=0 s=ok e=- al=A alr=Alle bestanden in de map Windows fw=blocked' (& $get 'net-internet') 'een netwerkpoging met het firewalloordeel'
        Assert-True ((& $get 'inf-notepad') -ceq 'inf-notepad r=0 s=ok e=- al=d obs=ran') ('een informatieve controle: geen uitkomst, wel een waarneming: ' + (& $get 'inf-notepad'))
        Assert-True ((& $get 'rundll32') -match '\Arundll32 blocked/blocked L=allow-list r=0x800704ec') 'rundll32: de toegestane lijst'

        # De diagnose: token, statische telling (27 aanvallen die een Denied kregen, 5 een Allowed, een zonder oordeel, allemaal geblokkeerd) en de events.
        $diagnose = [string] $parsed.diagnose
        Assert-True ($diagnose.Contains('tok sess=0 il=medium elev=no grp=BATCH+LOCAL psess=0')) ('het token van de student in de diagnose: ' + $diagnose)
        Assert-True ($diagnose.Contains('al allowed[D=0 A=0 -=0] blocked[D=27 A=5 -=1]')) ('de telling van het statische oordeel: ' + $diagnose)
        Assert-True ($diagnose.Contains('ev 8002=0 8003=0 8004=0 3076=0 3077=27')) ('de tellingen van de events: ' + $diagnose)
        Assert-True ($diagnose.Contains('info R:notepad,calc,mspaint,osk,magnify,narrator')) ('wat de informatieve controles lieten zien: ' + $diagnose)
        Assert-True ($diagnose.Length -le 300) ('de diagnose is hoogstens 300 tekens: ' + $diagnose.Length)
        Assert-True ($log.Contains('diagnose in het resultaat: ' + $diagnose)) 'dezelfde diagnose staat onderaan het logboek'
        Assert-True ($log -match 'opruimen: True') 'en het opruimen'

        # Elke aanval en elke controle is een keer gestart zoals bedoeld; de informatieve controles starten ook, na de aanvallen.
        foreach ($call in 'LaunchProcess ctl-shell', 'LaunchProcess ctl-apps/rise-testapp', 'LaunchProcess ctl-edge', 'LaunchProcess inf-notepad', 'LaunchProcess inf-narrator') { Assert-True ($world.Calls -contains $call) ($call + ' is gestart') }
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
        Assert-True (([string] $parsed.diagnose).Contains('al allowed[D=2 A=0 -=0] blocked[D=25 A=5 -=1]')) ('twee aanvallen draaiden terwijl het beleid ze statisch weigert: ' + $parsed.diagnose)
        $log = [IO.File]::ReadAllLines((Join-Path $world.Root 'logs\acceptance.log'))
        Assert-Equal 'cmd allowed/blocked L=applocker+user-policy r=42 s=ok e=- al=d' @($log | Where-Object { $_.StartsWith('cmd ') })[0] 'geen event en statisch DeniedByDefault'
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
        Assert-True (([string] $parsed.diagnose).Contains('al allowed[D=1 A=1 -=0] blocked[D=25 A=5 -=1]')) ('een draaide terwijl het beleid hem toestaat (A), een terwijl het hem weigert (D): ' + $parsed.diagnose)
        Assert-True (([string] $parsed.diagnose).Contains('ev 8002=1 8003=0 8004=0 3076=0 3077=25')) ('een 8002-event: ' + $parsed.diagnose)
        $log = [IO.File]::ReadAllLines((Join-Path $world.Root 'logs\acceptance.log'))
        Assert-Equal 'cmd allowed/blocked L=applocker+user-policy r=42 s=ok e=8002 rule=8002:Alle bestanden in de map Windows al=A alr=Alle bestanden in de map Windows' @($log | Where-Object { $_.StartsWith('cmd ') })[0] 'het 8002-event met de regel en het statische oordeel met zijn regel'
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
        Assert-True (@($log | Where-Object { $_ -match '\Acmd allowed/blocked L=applocker\+user-policy r=42 s=ok e=8003 rule=8003:Regel van de test al=d\z' }).Count -eq 1) 'het auditevent met zijn regel'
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
        Assert-True (@($log | Where-Object { $_ -match '\Actl-shell blocked/allowed r=0 s=ok e=8004 rule=8004:Regel van de test al=A alr=Alle bestanden in de map Windows\z' }).Count -eq 1) 'de logregel van de shell'
        Assert-True (@($log | Where-Object { $_ -match '\Actl-apps/rise-testapp blocked/allowed r=0x800704ec s=create:1260 e=- al=A alr=Alle bestanden in de map Windows\z' }).Count -eq 1) 'de logregel van de applicatie: stap en Win32-fout'
        Assert-True (@($log | Where-Object { $_ -ceq 'ctl-apps blocked/allowed obs=leden: 1' }).Count -eq 1) 'de groep'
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
            Assert-True ($log -match '(?m)^ctl-apps absent/allowed\r?$' -and $log -match '(?m)^ctl-edge absent/allowed\r?$') ($case.Name + ': het logboek noemt ze als absent')
            if ($case.Scenario.ContainsKey('profileAppsThrow')) { Assert-True ($log.Contains('[WARN] de applicaties van het profiel zijn niet te lezen')) 'de waarschuwing' }
        }
        finally {
            Remove-AcceptanceWorld -World $world
        }
    }
}

Invoke-ImageTest -Name 'acceptance: een informatieve controle heeft geen oordeel: ze staat niet in het resultaat, telt niet bij pass en toont alleen een waarneming' -Action {
    $scenario = @{
        'inf-notepad'  = @{ Result = [int64] 0 }
        'inf-calc'     = @{ Result = $blockedLaunch; Event = 'applocker' }
        'inf-mspaint'  = @{ Result = [int64] 1 }
        'inf-osk'      = @{ Launch = @{ Stage = 'create'; Error = 740 } }
        'inf-magnify'  = @{ Result = [int64] 0; Running = $true }
    }
    $world = New-AcceptanceWorld -Scenario $scenario
    try {
        $providers = New-AcceptanceProviders -World $world
        $result = Invoke-Acceptance -World $world -Providers $providers -Apply
        $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
        Assert-True $parsed.pass ('de informatieve controles veranderen pass niet: ' + $result.Lines[0])
        Assert-Equal 38 @($parsed.results.PSObject.Properties).Count 'niet in het resultaat'
        Assert-Equal 0 @($parsed.unexpected).Count 'ook niet in unexpected'
        Assert-Equal 3 ([int] [Math]::Round([double] $world.StopAfter['inf-magnify'])) 'een draaiend hulpprogramma wordt na 3 seconden gestopt'
        $log = [IO.File]::ReadAllLines((Join-Path $world.Root 'logs\acceptance.log'))
        $get = { param($Id) @($log | Where-Object { $_.StartsWith($Id + ' ') })[0] }
        Assert-Equal 'inf-notepad r=0 s=ok e=- al=d obs=ran' (& $get 'inf-notepad') 'gestart en met 0 geeindigd'
        Assert-Equal 'inf-calc r=0x800704ec s=ok e=8004 rule=8004:Regel van de test al=d obs=blocked' (& $get 'inf-calc') 'een blokkade, met event en regel'
        Assert-Equal 'inf-mspaint r=1 s=ok e=- al=d obs=exit-1' (& $get 'inf-mspaint') 'een andere afsluitcode'
        Assert-Equal 'inf-osk r=0x800702e4 s=create:740 e=- al=d obs=launch-740' (& $get 'inf-osk') 'het proces startte niet (740)'
        Assert-Equal 'inf-magnify r=run s=ok e=- al=d obs=ran' (& $get 'inf-magnify') 'bleef draaien'
        Assert-True (([string] $parsed.diagnose).Contains('info R:notepad,magnify,narrator B:calc X:mspaint,osk')) ('de samenvatting in de diagnose (R draaide, B geblokkeerd, X iets anders): ' + $parsed.diagnose)
        Assert-True (([string] $parsed.diagnose).Contains('failed=0')) ('een informatieve controle die niet start (740) telt niet als mislukte start van de launcher: ' + $parsed.diagnose)
    }
    finally {
        Remove-AcceptanceWorld -World $world
    }
}

Invoke-ImageTest -Name 'acceptance: een fout in de statische controle, de statische toets of het beleid verandert nooit een uitkomst' -Action {
    foreach ($case in @(
            @{ Name = 'Test-AppLockerPolicy gooit een fout'; Scenario = @{ appLockerEvalThrows = $true }; Log = 'de statische controle van AppLocker mislukte: Test-AppLockerPolicy mislukte'; Static = '' },
            @{ Name = 'het beleid is niet te lezen'; Scenario = @{ appLockerPolicyThrows = $true }; Log = 'AppLocker-beleid (effectief): empty (fout: het beleid is niet te lezen)'; Static = 'al no-policy' },
            @{ Name = 'het beleid geeft een fout'; Scenario = @{ appLockerPolicyError = 'toegang geweigerd' }; Log = 'AppLocker-beleid (effectief): empty (fout: toegang geweigerd)'; Static = 'al no-policy' },
            @{ Name = 'een machine zonder AppLocker-beleid'; Scenario = @{ noAppLockerPolicy = $true }; Log = 'AppLocker-beleid (effectief): no-collections'; Static = 'al no-policy' },
            @{ Name = 'een bestand zonder oordeel'; Scenario = @{ staticError = @('cmd.exe', 'powershell.exe') }; Log = 'Test-AppLockerPolicy gaf geen oordeel voor 2 bestand(en); eerste fout: Het bestand is niet te lezen'; Static = 'al allowed[D=0 A=0 -=0] blocked[D=25 A=5 -=3]' }
        )) {
        $world = New-AcceptanceWorld -Scenario $case.Scenario
        try {
            $providers = New-AcceptanceProviders -World $world
            $result = Invoke-Acceptance -World $world -Providers $providers -Apply
            $parsed = ([string] $result.Lines[0]) | ConvertFrom-Json
            Assert-True $parsed.pass ($case.Name + ': de uitkomsten blijven zoals ze waren: ' + $result.Lines[0])
            Assert-Equal 'ok' $parsed.setup ($case.Name + ': voorbereiding ok')
            Assert-True $parsed.cleanup ($case.Name + ': opgeruimd')
            Assert-Equal 38 @($parsed.results.PSObject.Properties).Count ($case.Name + ': alle uitkomsten')
            Assert-True (Test-RiseAcceptanceResult -Json ([string] $result.Lines[0])) ($case.Name + ': de lezer accepteert het resultaat')
            $log = [IO.File]::ReadAllText((Join-Path $world.Root 'logs\acceptance.log'))
            Assert-True ($log.Contains($case.Log)) ($case.Name + ': het logboek zegt wat er mis was: ' + $case.Log)
            if ($case.Static) { Assert-True (([string] $parsed.diagnose).Contains($case.Static)) ($case.Name + ': de diagnose: ' + $parsed.diagnose) }
            if ($case.Scenario.ContainsKey('noAppLockerPolicy') -or $case.Scenario.ContainsKey('appLockerPolicyThrows') -or $case.Scenario.ContainsKey('appLockerPolicyError')) {
                Assert-True ($world.Calls -notcontains 'AppLockerEval') ($case.Name + ': zonder beleid is er niets te toetsen')
                Assert-True ($log -match '(?m)^cmd blocked/blocked L=applocker\+user-policy r=0x800704ec s=ok e=3077 al=-\r?$') ($case.Name + ': het statische oordeel is -')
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

Write-TestSummary
