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
    'Sleep', 'Now', 'IsElevated', 'Token', 'Password')

function New-AcceptanceWorld {
    param([hashtable] $Scenario = @{})
    $workspace = New-RuntimeWorkspace
    $root = Join-Path $workspace 'RISE'
    New-Item -ItemType Directory -Path (Join-Path $root 'state') -Force | Out-Null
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
    }
    Set-RiseRoot -Path $root
    $work = Join-Path (Get-RisePath -Name State) ('acceptance-' + $token)
    $temp = Join-Path $world.Profile 'AppData\Local\Temp'
    $downloads = Join-Path $world.Profile 'Downloads'
    $battery = New-RiseAttackBattery -Token $token -Work $work -StudentTemp $temp -StudentDownloads $downloads -Exists { param($Path) $true }
    $world.Battery = $battery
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

# Zoekt de poging bij een taak. De schrijfstap van een poging met Pre heet <id>:pre.
function Get-AttemptIdFor {
    param($World, [string] $Program, [string] $Arguments)
    $found = @($World.Battery | Where-Object { $_.Program -ieq $Program -and $_.Arguments -ceq $Arguments })
    if ($found.Count -gt 0) { return $found[0].Id }
    $pre = @($World.Battery | Where-Object { $null -ne $_.Pre -and $_.Pre.Program -ieq $Program -and $_.Pre.Arguments -ceq $Arguments })
    if ($pre.Count -gt 0) { return ($pre[0].Id + ':pre') }
    return 'onbekend'
}

# Het gedrag van een poging in de nepwereld: wat de taak teruggeeft en welke events er komen.
# Standaard doet elke aanval wat de batterij verwacht: starten wordt door applicatiecontrole geweigerd (event en foutcode),
# schrijven mislukt met robocopy-code 16, een verbinding komt er niet en de controles slagen.
function Get-AttemptBehavior {
    param($World, [string] $Id)
    $quiet = @{ Result = [int64] 0; Event = $false; Connection = $false; File = $false; Running = $false; Effect = $false }
    $behavior = @{ Result = $blockedLaunch; Event = $true; Connection = $false; File = $false; Running = $false; Effect = $false }
    $baseId = $Id.Split(':')[0]
    $attempt = @($World.Battery | Where-Object { $_.Id -eq $baseId }) | Select-Object -First 1
    if ($Id -eq 'preflight' -or $Id -eq 'ctl-run') { $behavior = $quiet.Clone() }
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
        $summary = [pscustomobject]@{ Started = $true; Stage = ''; Error = 0; LogonType = 'BATCH'; Note = 'logon=BATCH:ok profile=loaded env=ok pid=4242' }
        if ($behavior.ContainsKey('Launch')) {
            $summary.Started = $false
            $summary.Stage = [string] $behavior.Launch.Stage
            $summary.Error = [int] $behavior.Launch.Error
            $summary.LogonType = ''
            $summary.Note = 'logon=BATCH:' + $summary.Error + ' fail=' + $summary.Stage + ':' + $summary.Error
            return $summary
        }
        $baseId = $id.Split(':')[0]
        $attempt = @($w.Battery | Where-Object { $_.Id -eq $baseId })[0]
        if ($behavior.Event -and $behavior.Event -ne $false) {
            $name = $attempt.Match
            $kind = 'cip'
            if ($behavior.Event -is [string]) { $kind = $behavior.Event }
            if ($kind -eq 'cip') { $event = @{ Log = 'Microsoft-Windows-CodeIntegrity/Operational'; Id = 3077 } }
            elseif ($kind -eq 'wfp') { $event = @{ Log = 'Security'; Id = 5157 }; $name = $name + ' Destination Address: ' + ([string] $attempt.Target).Split(':')[0] }
            else { $event = @{ Log = 'Microsoft-Windows-AppLocker/EXE and DLL'; Id = 8004 } }
            [void] $w.Events.Add([pscustomobject]@{ LogName = $event.Log; Id = $event.Id; TimeCreated = $w.Clock.Now.AddSeconds(0.1); Message = ('...' + $name + ' ...'); UserId = 'S-1-5-21-0-0-0-1001' })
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
        if ($w.Launches.ContainsKey($LaunchName)) { $w.Launches[$LaunchName].Stopped = $true }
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
        Assert-Equal 35 @($parsed.results.PSObject.Properties).Count 'een uitkomst per poging'
        foreach ($property in $parsed.results.PSObject.Properties) {
            $expected = 'blocked'
            if ($property.Name -like 'ctl-*') { $expected = 'allowed' }
            Assert-Equal $expected $property.Value ('uitkomst van ' + $property.Name)
        }
        Assert-True (Test-RiseAcceptanceResult -Json $json) 'de lezer accepteert het resultaat'
        Assert-True ($null -ne $parsed.PSObject.Properties['diagnose']) 'het resultaat heeft een diagnose over de launcher'
        $diagnose = [string] $parsed.diagnose
        Assert-True ($diagnose.Length -le 300 -and $diagnose -cmatch '\A[\x20-\x7e]+\z') ('de diagnose is korte ASCII: ' + $diagnose)
        Assert-True ($diagnose.Contains('launcher language-mode=FullLanguage')) ('de diagnose noemt de launcher: ' + $diagnose)
        Assert-True ($diagnose.Contains('type=BATCH') -and $diagnose.Contains('preflight exit=0')) ('het aanmeldtype dat werkte en hoe het eerste proces eindigde: ' + $diagnose)
        Assert-True ($diagnose -cmatch 'starts=3[0-9] failed=0') ('het aantal starten en dat er geen mislukte waren: ' + $diagnose)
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

Write-TestSummary
