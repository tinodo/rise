Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Deze test draait in Windows PowerShell 5.1, zoals op de build-VM. Alles gebeurt in een tijdelijke map met een nepmachine:
# nepproviders voor apps, diensten, onderdelen, register en logboeken. Er komt niets op deze machine te staan.

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$lockdownScript = Join-Path (Get-ImageRoot) 'build\vm\Lockdown.ps1'
$dataFile = Join-Path (Get-ImageRoot) 'policy\lockdown.json'
$realData = Get-Content -LiteralPath $dataFile -Raw | ConvertFrom-Json

$expectedSteps = @(
    'appx-provisioned', 'appx-installed', 'onedrive', 'services', 'tasks', 'features', 'capabilities', 'audit', 'user-rights',
    'temp-files', 'logs', 'state-empty', 'event-logs', 'remove-staging'
)
$writeProviders = @(
    'RemoveProvisionedApp', 'RemoveInstalledApp', 'RunProgram', 'TestDefaultUserValue', 'RemoveDefaultUserValue',
    'DisableService', 'DisableScheduledTask', 'DisableFeature', 'RemoveCapability', 'ClearEventLog', 'ProtectDirectory', 'SetUserRights'
)

function Invoke-Script {
    param([string] $Script, [hashtable] $Parameters)

    $lines = New-Object System.Collections.Generic.List[string]
    $failure = ''
    try { & $Script @Parameters | ForEach-Object { $lines.Add([string] $_) } } catch { $failure = $_.Exception.Message }
    return [pscustomobject]@{ Output = ($lines.ToArray() -join "`n"); Error = $failure }
}

function Get-Sha256Hex {
    param([byte[]] $Bytes)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = $sha.ComputeHash($Bytes) } finally { $sha.Dispose() }
    return (($hash | ForEach-Object { $_.ToString('x2') }) -join '')
}

# De nepmachine. De nepproviders lezen en schrijven $global:LockdownWorld en noteren elke schrijfactie in Calls,
# samen met de vraag of C:\RISE-build op dat moment nog bestond.
function New-World {
    param([object] $Case, [switch] $Empty)

    $world = @{
        Staging = $Case.Staging
        Elevated = $true
        Provisioned = (New-Object System.Collections.ArrayList)
        Installed = (New-Object System.Collections.ArrayList)
        Services = @{}
        ServiceDisableFails = @()
        Tasks = [ordered]@{}
        TaskDisableFails = @()
        Features = @{}
        Capabilities = (New-Object System.Collections.ArrayList)
        Registry = @{}
        DefaultHive = @{}
        EventLogs = @()
        Calls = (New-Object System.Collections.ArrayList)
        FailRemove = @()
        KeepAfterRemove = $false
        OneDriveExit = 0
        ServiceStopFails = $false
        FeatureRestart = @()
        CapabilityRestart = @()
        ClearFails = @()
        AccessProtected = $true
        AccessSids = @('S-1-5-18', 'S-1-5-32-544')
        UserRights = @{
            SeShutdownPrivilege = @('*S-1-5-32-544', '*S-1-5-32-551', '*S-1-5-32-545')
            SeRemoteShutdownPrivilege = @('*S-1-5-32-544')
            SeUndockPrivilege = @('*S-1-5-32-544', '*S-1-5-32-545')
            SeTimeZonePrivilege = @('*S-1-5-32-544', '*S-1-5-19', '*S-1-5-32-545')
            SeBackupPrivilege = @('*S-1-5-32-544', '*S-1-5-32-551')
            SeNetworkLogonRight = @('*S-1-1-0', '*S-1-5-32-544', '*S-1-5-32-545', '*S-1-5-32-551')
            SeRemoteInteractiveLogonRight = @('*S-1-5-32-544', '*S-1-5-32-555')
            SeTcbPrivilege = @()
        }
        RightsReadFails = $false
        RightsIgnoreSet = $false
        RightsAlsoChange = ''
    }
    if (-not $Empty) {
        foreach ($name in 'Microsoft.Copilot', 'Microsoft.Todos', 'Microsoft.WindowsStore', 'Microsoft.WindowsCalculator', 'Microsoft.XboxGamingOverlay') {
            [void] $world.Provisioned.Add(@{ Name = $name; PackageName = $name + '_1.0.0.0_neutral_~_8wekyb3d8bbwe' })
        }
        [void] $world.Installed.Add(@{ Name = 'Microsoft.Copilot'; PackageFullName = 'Microsoft.Copilot_1.0.0.0_x64__8wekyb3d8bbwe'; NonRemovable = $false; IsFramework = $false })
        [void] $world.Installed.Add(@{ Name = 'Microsoft.todos'; PackageFullName = 'Microsoft.Todos_1.0.0.0_x64__8wekyb3d8bbwe'; NonRemovable = $false; IsFramework = $false })
        [void] $world.Installed.Add(@{ Name = 'Microsoft.WindowsCalculator'; PackageFullName = 'Microsoft.WindowsCalculator_1.0.0.0_x64__8wekyb3d8bbwe'; NonRemovable = $false; IsFramework = $false })
        [void] $world.Installed.Add(@{ Name = 'Microsoft.XboxGamingOverlay'; PackageFullName = 'Microsoft.XboxGamingOverlay_1.0.0.0_x64__8wekyb3d8bbwe'; NonRemovable = $true; IsFramework = $false })
        [void] $world.Installed.Add(@{ Name = 'Microsoft.Windows.Photos'; PackageFullName = 'Microsoft.Windows.Photos_1.0.0.0_x64__8wekyb3d8bbwe'; NonRemovable = $false; IsFramework = $true })
        $world.Services['WebClient'] = @{ Status = 'Running'; StartType = 'Manual' }
        $world.Services['WinRM'] = @{ Status = 'Running'; StartType = 'Automatic' }
        $world.Services['RdAgent'] = @{ Status = 'Running'; StartType = 'Automatic' }
        $world.Features['SMB1Protocol'] = 'Enabled'
        $world.Features['TelnetClient'] = 'Disabled'
        $world.Features['Printing-XPSServices-Features'] = 'Enabled'
        $world.Features['Microsoft-Hyper-V-All'] = 'Enabled'
        [void] $world.Capabilities.Add(@{ Name = 'App.Support.QuickAssist~~~~0.0.1.0'; State = 'Installed' })
        [void] $world.Capabilities.Add(@{ Name = 'App.StepsRecorder~~~~0.0.1.0'; State = 'NotPresent' })
        [void] $world.Capabilities.Add(@{ Name = 'Microsoft.Windows.Sense.Client~~~~'; State = 'Installed' })
        $world.DefaultHive['OneDriveSetup'] = $true
        $world.EventLogs = @(
            'Microsoft-Windows-CodeIntegrity/Operational', 'Microsoft-Windows-AppLocker/EXE and DLL',
            'Microsoft-Windows-AppLocker/MSI and Script', 'Microsoft-Windows-AppLocker/Packaged app-Deployment',
            'Microsoft-Windows-AppLocker/Packaged app-Execution', 'Windows PowerShell',
            'Microsoft-Windows-PowerShell/Operational', 'Security', 'System', 'Application'
        )
    }
    $global:LockdownWorld = $world
    return $world
}

function New-FakeProvider {
    $p = @{}
    $p.IsElevated = { return [bool] $global:LockdownWorld.Elevated }
    $p.GetProvisionedApps = {
        foreach ($item in @($global:LockdownWorld.Provisioned)) { [pscustomobject]@{ Name = [string] $item.Name; PackageName = [string] $item.PackageName } }
    }
    $p.RemoveProvisionedApp = {
        param([string] $PackageName)
        $w = $global:LockdownWorld
        [void] $w.Calls.Add('RemoveProvisionedApp ' + $PackageName + ' staging=' + (Test-Path -LiteralPath $w.Staging))
        if (@($w.FailRemove) -contains $PackageName) { throw 'nep: verwijderen mislukt' }
        if (-not $w.KeepAfterRemove) {
            $left = @($w.Provisioned | Where-Object { $_.PackageName -ne $PackageName })
            $w.Provisioned.Clear()
            foreach ($item in $left) { [void] $w.Provisioned.Add($item) }
        }
    }
    $p.GetInstalledApps = {
        foreach ($item in @($global:LockdownWorld.Installed)) {
            [pscustomobject]@{ Name = [string] $item.Name; PackageFullName = [string] $item.PackageFullName; NonRemovable = [bool] $item.NonRemovable; IsFramework = [bool] $item.IsFramework }
        }
    }
    $p.RemoveInstalledApp = {
        param([string] $PackageFullName)
        $w = $global:LockdownWorld
        [void] $w.Calls.Add('RemoveInstalledApp ' + $PackageFullName + ' staging=' + (Test-Path -LiteralPath $w.Staging))
        if (@($w.FailRemove) -contains $PackageFullName) { throw 'nep: verwijderen mislukt' }
        if (-not $w.KeepAfterRemove) {
            $left = @($w.Installed | Where-Object { $_.PackageFullName -ne $PackageFullName })
            $w.Installed.Clear()
            foreach ($item in $left) { [void] $w.Installed.Add($item) }
        }
    }
    $p.RunProgram = {
        param([string] $Path, [string] $Arguments)
        $w = $global:LockdownWorld
        [void] $w.Calls.Add('RunProgram ' + $Path + ' ' + $Arguments + ' staging=' + (Test-Path -LiteralPath $w.Staging))
        return [int] $w.OneDriveExit
    }
    $p.TestDefaultUserValue = {
        param([string] $Hive, [string] $Key, [string] $Name)
        $w = $global:LockdownWorld
        [void] $w.Calls.Add('TestDefaultUserValue ' + $Hive + ' ' + $Key + ' ' + $Name)
        return [bool] $w.DefaultHive.ContainsKey($Name)
    }
    $p.RemoveDefaultUserValue = {
        param([string] $Hive, [string] $Key, [string] $Name)
        $w = $global:LockdownWorld
        [void] $w.Calls.Add('RemoveDefaultUserValue ' + $Name + ' staging=' + (Test-Path -LiteralPath $w.Staging))
        if (-not $w.KeepAfterRemove) { $w.DefaultHive.Remove($Name) }
    }
    $p.GetService = {
        param([string] $Name)
        $w = $global:LockdownWorld
        if (-not $w.Services.ContainsKey($Name)) { return $null }
        return [pscustomobject]@{ Status = [string] $w.Services[$Name].Status; StartType = [string] $w.Services[$Name].StartType }
    }
    $p.DisableService = {
        param([string] $Name)
        $w = $global:LockdownWorld
        [void] $w.Calls.Add('DisableService ' + $Name + ' staging=' + (Test-Path -LiteralPath $w.Staging))
        if (@($w.ServiceDisableFails) -contains $Name) { throw 'nep: toegang geweigerd' }
        $w.Services[$Name].StartType = 'Disabled'
        if ($w.ServiceStopFails) { return $false }
        $w.Services[$Name].Status = 'Stopped'
        return $true
    }
    $p.GetScheduledTasks = {
        $w = $global:LockdownWorld
        foreach ($full in @($w.Tasks.Keys)) {
            $split = $full.LastIndexOf('\')
            [pscustomobject]@{ Path = $full.Substring(0, $split + 1); Name = $full.Substring($split + 1); State = [string] $w.Tasks[$full] }
        }
    }
    $p.DisableScheduledTask = {
        param([string] $Path, [string] $Name)
        $w = $global:LockdownWorld
        [void] $w.Calls.Add('DisableScheduledTask ' + $Path + $Name + ' staging=' + (Test-Path -LiteralPath $w.Staging))
        if (@($w.TaskDisableFails) -contains ($Path + $Name)) { throw 'nep: toegang geweigerd' }
        $w.Tasks[$Path + $Name] = 'Disabled'
        return 'Disabled'
    }
    $p.GetFeatures = {
        $w = $global:LockdownWorld
        foreach ($name in @($w.Features.Keys)) { [pscustomobject]@{ Name = [string] $name; State = [string] $w.Features[$name] } }
    }
    $p.DisableFeature = {
        param([string] $Name)
        $w = $global:LockdownWorld
        [void] $w.Calls.Add('DisableFeature ' + $Name + ' staging=' + (Test-Path -LiteralPath $w.Staging))
        $restart = (@($w.FeatureRestart) -contains $Name)
        if ($restart) { $w.Features[$Name] = 'DisablePending' } else { $w.Features[$Name] = 'Disabled' }
        return $restart
    }
    $p.GetCapabilities = {
        foreach ($item in @($global:LockdownWorld.Capabilities)) { [pscustomobject]@{ Name = [string] $item.Name; State = [string] $item.State } }
    }
    $p.RemoveCapability = {
        param([string] $Name)
        $w = $global:LockdownWorld
        [void] $w.Calls.Add('RemoveCapability ' + $Name + ' staging=' + (Test-Path -LiteralPath $w.Staging))
        foreach ($item in $w.Capabilities) { if ($item.Name -eq $Name) { $item.State = 'NotPresent' } }
        return (@($w.CapabilityRestart) -contains $Name)
    }
    $p.GetRegistryValue = {
        param([string] $Key, [string] $Name)
        $w = $global:LockdownWorld
        $id = $Key + '|' + $Name
        if (-not $w.Registry.ContainsKey($id)) { return $null }
        return $w.Registry[$id]
    }
    $p.ClearEventLog = {
        param([string] $Name)
        $w = $global:LockdownWorld
        [void] $w.Calls.Add('ClearEventLog ' + $Name + ' staging=' + (Test-Path -LiteralPath $w.Staging))
        if (@($w.ClearFails) -contains $Name) { throw 'nep: logboek is niet leeg te maken' }
        if (@($w.EventLogs) -contains $Name) { return 'cleared' }
        return 'absent'
    }
    $p.Sleep = {
        param([int] $Seconds)
        [void] $global:LockdownWorld.Calls.Add('Sleep ' + $Seconds)
    }
    $p.ProtectDirectory = {
        param([string] $Path)
        $w = $global:LockdownWorld
        [void] $w.Calls.Add('ProtectDirectory ' + $Path + ' staging=' + (Test-Path -LiteralPath $w.Staging))
    }
    $p.GetDirectoryAccess = {
        param([string] $Path)
        $w = $global:LockdownWorld
        return [pscustomobject]@{ Protected = [bool] $w.AccessProtected; Sids = [string[]] @($w.AccessSids) }
    }
    $p.GetUserRights = {
        $w = $global:LockdownWorld
        if ($w.RightsReadFails) { throw "nep: secedit /export mislukte (exitcode 1): Toegang geweigerd.`nTweede regel." }
        $copy = @{}
        foreach ($name in @($w.UserRights.Keys)) { $copy[$name] = [string[]] @($w.UserRights[$name]) }
        return $copy
    }
    $p.SetUserRights = {
        param([hashtable] $Rights)
        $w = $global:LockdownWorld
        $text = (@($Rights.Keys | Sort-Object) | ForEach-Object { $_ + '=' + (@($Rights[$_]) -join '+') }) -join ';'
        [void] $w.Calls.Add('SetUserRights ' + $text + ' staging=' + (Test-Path -LiteralPath $w.Staging))
        if ($w.RightsIgnoreSet) { return }
        foreach ($name in @($Rights.Keys)) { $w.UserRights[$name] = [string[]] @($Rights[$name]) }
        if ($w.RightsAlsoChange) { $w.UserRights[$w.RightsAlsoChange] = [string[]] @('*S-1-5-32-544') }
    }
    return $p
}

# Een provider waarbij elke schrijfactie een fout geeft: zo bewijst een plan dat het niets aanraakt.
function New-ReadOnlyProvider {
    $p = New-FakeProvider
    foreach ($name in $writeProviders) {
        $p[$name] = { throw 'SCHRIJVEN IN PLAN-MODUS' }
    }
    return $p
}

$workspace = New-TestWorkspace
try {
    function New-Case {
        param([string] $Name, [switch] $NoBuildInfo, [switch] $NoOneDriveSetup)

        $directory = Join-Path $workspace $Name
        $case = [pscustomobject]@{
            Directory = $directory
            Root = (Join-Path $directory 'RISE')
            Staging = (Join-Path $directory 'RISE-build')
            Windows = (Join-Path $directory 'Windows')
            Temp = (Join-Path $directory 'Temp')
            Data = (Join-Path (Join-Path (Join-Path $directory 'RISE-build') 'policy') 'lockdown.json')
        }
        foreach ($path in @(
                $case.Root, (Join-Path $case.Root 'state'), (Join-Path $case.Root 'logs'), (Join-Path $case.Root 'bin'),
                (Join-Path $case.Root 'packs'), (Join-Path $case.Staging 'policy'), (Join-Path $case.Staging 'shell'),
                (Join-Path $case.Windows 'Temp'), (Join-Path $case.Windows 'SysWOW64'), $case.Temp)) {
            New-Item -ItemType Directory -Path $path -Force | Out-Null
        }
        Copy-Item -LiteralPath $dataFile -Destination $case.Data
        Set-Content -LiteralPath (Join-Path $case.Staging 'shell\Program.cs') -Value 'class P {}'
        if (-not $NoBuildInfo) {
            Set-Content -LiteralPath (Join-Path $case.Root 'build-info.json') -Value '{}'
        }
        if (-not $NoOneDriveSetup) {
            Set-Content -LiteralPath (Join-Path $case.Windows 'SysWOW64\OneDriveSetup.exe') -Value 'nep'
        }
        # Bestanden die de opruiming moet verwijderen (rise-*, *.rise-tmp) en bestanden die moeten blijven.
        foreach ($name in 'rise-pack-aaaa.out', 'rise-pack-aaaa.out.err', 'rise-manifest-bbbb.json', 'packer-ps-env-vars-1.ps1', 'script-1.ps1') {
            Set-Content -LiteralPath (Join-Path (Join-Path $case.Windows 'Temp') $name) -Value 'x'
        }
        New-Item -ItemType Directory -Path (Join-Path (Join-Path $case.Windows 'Temp') 'rise-map') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $case.Temp 'download.rise-tmp') -Value 'x'
        Set-Content -LiteralPath (Join-Path $case.Temp 'blijft.txt') -Value 'x'
        Set-Content -LiteralPath (Join-Path $case.Root 'bin\half.rise-tmp') -Value 'x'
        Set-Content -LiteralPath (Join-Path $case.Root 'packs\rise-helper.exe') -Value 'x'
        Set-Content -LiteralPath (Join-Path $case.Root 'logs\first-boot.log') -Value 'x'
        New-Item -ItemType Directory -Path (Join-Path $case.Root 'logs\sub') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $case.Root 'logs\sub\a.txt') -Value 'x'
        return $case
    }

    function Get-Parameters {
        param([object] $Case, [hashtable] $Extra = @{}, [switch] $ReadOnly, [switch] $NoDataPath)

        $provider = New-FakeProvider
        if ($ReadOnly) { $provider = New-ReadOnlyProvider }
        $parameters = @{
            Root = $Case.Root
            StagingRoot = $Case.Staging
            WindowsDirectory = $Case.Windows
            TempDirectory = @($Case.Temp, (Join-Path $Case.Windows 'Temp'))
            Provider = $provider
        }
        if (-not $NoDataPath) { $parameters['DataPath'] = $Case.Data }
        foreach ($key in $Extra.Keys) { $parameters[$key] = $Extra[$key] }
        return $parameters
    }

    function Get-State {
        param([object] $Case)
        return (Get-Content -LiteralPath (Join-Path $Case.Root 'state\lockdown.json') -Raw | ConvertFrom-Json)
    }

    function Get-Step {
        param([object] $State, [string] $Name)
        return @($State.steps | Where-Object { $_.name -eq $Name })[0]
    }

    function Get-WorldCalls {
        param([string] $Pattern)
        return @($global:LockdownWorld.Calls | Where-Object { $_ -like $Pattern })
    }

    function New-TamperedData {
        param([object] $Case, [scriptblock] $Edit)
        $data = Get-Content -LiteralPath $dataFile -Raw | ConvertFrom-Json
        & $Edit $data
        $path = Join-Path $Case.Directory 'tampered.json'
        [System.IO.File]::WriteAllText($path, ($data | ConvertTo-Json -Depth 12), (New-Object System.Text.UTF8Encoding($false)))
        return $path
    }

    function New-DataItem {
        param([string] $Name, [string] $Evidence = 'BRON', [string] $Source = 'bron')
        return [pscustomobject]@{ name = $Name; reason = 'reden'; source = $Source; evidence = $Evidence }
    }

    Invoke-ImageTest -Name 'Plan: wijzigt niets, schrijft niets en noemt wat het zou doen' -Action {
        $case = New-Case 'plan'
        $world = New-World $case
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Plan = $true } -ReadOnly)
        Assert-Equal '' $result.Error 'plan-modus slaagt, ook als elke schrijfactie een fout geeft'
        Assert-True ($result.Output -match 'RISE lockdown \(PLAN\)') 'de modus staat in de uitvoer'
        Assert-True ($result.Output -match 'PLAN: provisioning: Microsoft\.Copilot verwijderen') 'plan: provisioning'
        Assert-True ($result.Output -match 'PLAN: alle gebruikers: Microsoft\.Todos verwijderen') 'plan: alle gebruikers, ook bij een andere hoofdletter'
        Assert-True ($result.Output -match 'AFWEZIG \(provisioning, \d+\): .*Microsoft\.BingNews') 'een naam die niet bestaat is geen fout'
        Assert-True ($result.Output -match 'OVERGESLAGEN: Microsoft\.XboxGamingOverlay \(NonRemovable\)') 'NonRemovable blijft staan'
        Assert-True ($result.Output -match 'OVERGESLAGEN: Microsoft\.Windows\.Photos \(IsFramework\)') 'een raamwerk blijft staan'
        Assert-True ($result.Output -match 'PLAN: dienst WebClient uitzetten') 'plan: WebClient'
        Assert-True ($result.Output -match 'PLAN: onderdeel SMB1Protocol uitzetten') 'plan: onderdeel'
        Assert-True ($result.Output -match 'AL KLAAR: TelnetClient') 'een onderdeel dat al uit staat'
        Assert-True ($result.Output -match 'PLAN: mogelijkheid App\.Support\.QuickAssist verwijderen') 'plan: mogelijkheid'
        Assert-True ($result.Output -match 'PLAN: logboek Windows PowerShell leegmaken') 'plan: logboek'
        Assert-True ($result.Output -match 'PLAN: tijdelijk bestand verwijderen: .*rise-pack-aaaa\.out') 'plan: tijdelijk bestand'
        Assert-True ($result.Output -match 'PLAN: .*RISE-build verwijderen') 'plan: de bouwmap'
        Assert-True ($result.Output -match 'er is niets gewijzigd') 'de slotregel zegt dat er niets is gewijzigd'
        Assert-Equal 0 $world.Calls.Count 'geen enkele schrijfactie'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Staging 'shell\Program.cs')) 'de bouwmap staat er nog'
        Assert-True (Test-Path -LiteralPath $case.Data) 'het gegevensbestand staat er nog'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $case.Root 'state\lockdown.json'))) 'geen staat geschreven'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Root 'logs\first-boot.log')) 'logs is niet leeggemaakt'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Windows 'Temp\rise-pack-aaaa.out')) 'tijdelijke bestanden zijn er nog'
        Assert-True (@($world.Provisioned | Where-Object { $_.Name -eq 'Microsoft.Copilot' }).Count -eq 1) 'de nepmachine is ongewijzigd'
    }

    Invoke-ImageTest -Name 'Plan: werkt ook zonder beheerdersrechten en zonder build-info.json (een werkplek)' -Action {
        $case = New-Case 'plan-workstation' -NoBuildInfo
        $world = New-World $case
        $world.Elevated = $false
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Plan = $true } -ReadOnly)
        Assert-Equal '' $result.Error 'plan-modus eist niets van de machine'
        Assert-Equal 0 $world.Calls.Count 'geen enkele schrijfactie'
    }

    Invoke-ImageTest -Name 'Plan: een lijst die niet te lezen is, geeft een plan en geen fout' -Action {
        $case = New-Case 'plan-unreadable'
        $world = New-World $case
        $parameters = Get-Parameters $case @{ Plan = $true } -ReadOnly
        $parameters.Provider['GetProvisionedApps'] = { throw "De bewerking vraagt beheerdersrechten.`nTweede regel." }
        $result = Invoke-Script -Script $lockdownScript -Parameters $parameters
        Assert-Equal '' $result.Error 'plan-modus slaagt'
        Assert-True ($result.Output -match 'niet gelezen \(De bewerking vraagt beheerdersrechten\. Tweede regel\.\)') 'een foutmelding is een regel'
        Assert-True ($result.Output -match 'PLAN: provisioning: Microsoft\.Copilot verwijderen als aanwezig') 'het plan noemt de naam toch'
    }

    Invoke-ImageTest -Name 'Modus: -Apply en -Plan samen en onbekende providers worden geweigerd' -Action {
        $case = New-Case 'modes'
        $world = New-World $case
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Plan = $true; Apply = $true })
        Assert-True ($result.Error -match 'niet allebei') 'beide switches'
        $parameters = Get-Parameters $case @{ Plan = $true } -ReadOnly
        $parameters.Provider['SetRegistryValue'] = { throw 'nee' }
        $result = Invoke-Script -Script $lockdownScript -Parameters $parameters
        Assert-True ($result.Error -match 'Onbekende provider: SetRegistryValue') 'een typefout in een providernaam is een fout; er is geen provider die het register schrijft'
        Assert-Equal 0 $world.Calls.Count 'niets gedaan'
    }

    Invoke-ImageTest -Name 'Auto: Image Builder start het script zonder parameters; met de data in C:\RISE-build voert het uit' -Action {
        $case = New-Case 'auto-apply'
        $world = New-World $case
        $parameters = Get-Parameters $case -NoDataPath
        $result = Invoke-Script -Script $lockdownScript -Parameters $parameters
        Assert-Equal '' $result.Error "auto-modus slaagt: $($result.Output)"
        Assert-True ($result.Output -match 'RISE lockdown \(UITVOEREN\)') 'auto-modus voert uit'
        Assert-True (-not (Test-Path -LiteralPath $case.Staging)) 'C:\RISE-build is weg'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Root 'state\lockdown.json')) 'de staat is geschreven'
    }

    Invoke-ImageTest -Name 'Auto: met -DataPath, zonder data in C:\RISE-build of zonder beheerder is het plan-modus of een fout' -Action {
        $case = New-Case 'auto-plan'
        $world = New-World $case
        $parameters = Get-Parameters $case -ReadOnly
        $result = Invoke-Script -Script $lockdownScript -Parameters $parameters
        Assert-Equal '' $result.Error 'met -DataPath en zonder schakelaar is het plan-modus'
        Assert-True ($result.Output -match 'RISE lockdown \(PLAN\)') 'plan'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Staging 'shell\Program.cs')) 'de bouwmap staat er nog'

        $case2 = New-Case 'auto-nodata'
        $world = New-World $case2
        Remove-Item -LiteralPath $case2.Data -Force
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case2 -NoDataPath)
        Assert-True ($result.Error -match 'gegevensbestand ontbreekt') 'zonder gegevens kan het script niets'
        Assert-Equal 0 $world.Calls.Count 'niets gedaan'
    }

    Invoke-ImageTest -Name 'Uitvoeren: weigert zonder build-info.json, zonder beheerder en met een verkeerde map' -Action {
        $case = New-Case 'guard-buildinfo' -NoBuildInfo
        $world = New-World $case
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-True ($result.Error -match 'Uitvoeren geweigerd.*build-info\.json ontbreekt') 'zonder build-info.json'
        Assert-Equal 0 $world.Calls.Count 'geen schrijfactie'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Staging 'shell\Program.cs')) 'de bouwmap staat er nog'

        $case = New-Case 'guard-admin'
        $world = New-World $case
        $world.Elevated = $false
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-True ($result.Error -match 'niet als beheerder') 'zonder beheerder'
        Assert-Equal 0 $world.Calls.Count 'geen schrijfactie'

        $case = New-Case 'guard-staging'
        $world = New-World $case
        $other = Join-Path $case.Directory 'Documenten'
        Copy-Item -LiteralPath $case.Staging -Destination $other -Recurse
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true; StagingRoot = $other })
        Assert-True ($result.Error -match '-StagingRoot moet een map RISE-build zijn') 'een andere map wordt nooit gewist'
        Assert-True (Test-Path -LiteralPath $other) 'de andere map staat er nog'

        $case = New-Case 'guard-root'
        $world = New-World $case
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true; Root = (Join-Path $case.Directory 'Anders') })
        Assert-True ($result.Error -match 'Uitvoeren geweigerd') 'verkeerde -Root'
        Assert-Equal 0 $world.Calls.Count 'geen schrijfactie'
    }

    Invoke-ImageTest -Name 'Apps: alleen genoemde en aanwezige namen gaan weg; wat niet in de lijst staat of niet te verwijderen is, blijft' -Action {
        $case = New-Case 'apps'
        $world = New-World $case
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error "uitvoeren slaagt: $($result.Output)"
        $removedProvisioned = @(Get-WorldCalls 'RemoveProvisionedApp *')
        Assert-Equal 2 $removedProvisioned.Count 'twee pakketten uit de provisioning'
        Assert-True ($removedProvisioned[0] -like 'RemoveProvisionedApp Microsoft.Copilot_*') 'eerst Copilot (volgorde van de lijst)'
        Assert-True ($removedProvisioned[1] -like 'RemoveProvisionedApp Microsoft.Todos_*') 'dan To Do'
        $removedInstalled = @(Get-WorldCalls 'RemoveInstalledApp *')
        Assert-Equal 2 $removedInstalled.Count 'twee pakketten per gebruiker'
        Assert-True ($removedInstalled[1] -like 'RemoveInstalledApp Microsoft.Todos_*') 'To Do ook met een andere hoofdletter'
        Assert-Equal 0 @(Get-WorldCalls '*WindowsCalculator*').Count 'Calculator staat niet in de lijst en blijft'
        Assert-Equal 0 @(Get-WorldCalls '*WindowsStore*').Count 'de Store blijft'
        Assert-Equal 0 @(Get-WorldCalls '*XboxGamingOverlay*').Count 'een NonRemovable pakket blijft, ook in de provisioning'
        Assert-Equal 0 @(Get-WorldCalls '*Photos*').Count 'een raamwerk blijft'
        $firstProvisioned = $result.Output.IndexOf('OK: provisioning: Microsoft.Copilot verwijderd')
        $firstInstalled = $result.Output.IndexOf('OK: alle gebruikers: Microsoft.Copilot verwijderd')
        Assert-True ($firstProvisioned -ge 0 -and $firstInstalled -gt $firstProvisioned) 'eerst de provisioning, dan alle gebruikers'
        $names = @($world.Provisioned | ForEach-Object { $_.Name })
        Assert-True (($names -contains 'Microsoft.WindowsStore') -and ($names -contains 'Microsoft.XboxGamingOverlay') -and ($names -notcontains 'Microsoft.Copilot')) 'de nepmachine heeft wat blijft'

        $state = Get-State $case
        $provisioned = Get-Step $state 'appx-provisioned'
        Assert-Equal 'Microsoft.Copilot,Microsoft.Todos' (@($provisioned.changed) -join ',') 'de staat noemt wat uit de provisioning ging'
        Assert-True (@($provisioned.absent) -contains 'Microsoft.BingNews') 'de staat noemt wat er niet was'
        Assert-Equal 'Microsoft.XboxGamingOverlay' @($provisioned.skipped | Where-Object { $_.reason -eq 'NonRemovable' })[0].name 'de staat noemt wat is overgeslagen'
        $installed = Get-Step $state 'appx-installed'
        Assert-Equal 'Microsoft.Copilot,Microsoft.Todos' (@($installed.changed) -join ',') 'de staat noemt wat per gebruiker ging'
    }

    Invoke-ImageTest -Name 'Apps: op een lege machine slaagt alles; niets is een fout' -Action {
        $case = New-Case 'apps-empty' -NoOneDriveSetup
        $world = New-World $case -Empty
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error "uitvoeren slaagt: $($result.Output)"
        Assert-Equal 0 @(Get-WorldCalls 'Remove*').Count 'geen verwijdering'
        $state = Get-State $case
        Assert-Equal 25 @((Get-Step $state 'appx-provisioned').absent).Count 'alle namen van de lijst zijn afwezig'
        Assert-Equal 'WebClient' @((Get-Step $state 'services').absent)[0] 'ook de dienst'
    }

    Invoke-ImageTest -Name 'Fouten: elke mislukte verwijdering telt, de rest draait door en er wordt niets afgesloten' -Action {
        $case = New-Case 'apps-failure'
        $world = New-World $case
        $world.FailRemove = @('Microsoft.Copilot_1.0.0.0_x64__8wekyb3d8bbwe')
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-True ($result.Error -match 'De lockdown is mislukt na de stappen die iets verwijderen') 'het script faalt'
        Assert-True ($result.Output -match 'FOUT: alle gebruikers: Microsoft\.Copilot verwijderen mislukte: nep: verwijderen mislukt') 'de uitvoer noemt de fout'
        Assert-Equal 2 @(Get-WorldCalls 'RemoveInstalledApp *').Count 'To Do is toch geprobeerd'
        Assert-True ($result.Output -match 'OK: provisioning: Microsoft\.Todos verwijderd') 'de rest draait door'
        Assert-Equal 0 @(Get-WorldCalls 'ClearEventLog *').Count 'er worden geen logboeken leeggemaakt na een fout'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Staging 'shell\Program.cs')) 'C:\RISE-build blijft staan'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $case.Root 'state\lockdown.json'))) 'er is geen staat na een mislukte lockdown'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Root 'logs\first-boot.log')) 'logs is niet leeggemaakt'
    }

    Invoke-ImageTest -Name 'Fouten: een pakket dat na het verwijderen nog in de lijst staat, laat het script falen' -Action {
        $case = New-Case 'apps-verify'
        $world = New-World $case
        $world.KeepAfterRemove = $true
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-True ($result.Output -match 'FOUT: Microsoft\.Copilot staat na het verwijderen nog in de lijst van Windows') 'controle na afloop'
        Assert-True ($result.Error -match 'De lockdown is mislukt') 'het script faalt'
    }

    Invoke-ImageTest -Name 'OneDrive: de deinstallatie draait en de Run-waarde in de Default-hive gaat weg' -Action {
        $case = New-Case 'onedrive'
        $world = New-World $case
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error "uitvoeren slaagt: $($result.Output)"
        $run = @(Get-WorldCalls 'RunProgram *')
        Assert-Equal 1 $run.Count 'een keer uitgevoerd'
        Assert-Equal ('RunProgram ' + (Join-Path $case.Windows 'SysWOW64\OneDriveSetup.exe') + ' /uninstall staging=True') $run[0] 'SysWOW64, met /uninstall'
        Assert-Equal 1 @(Get-WorldCalls 'RemoveDefaultUserValue OneDriveSetup *').Count 'de Run-waarde is verwijderd'
        Assert-True (-not $world.DefaultHive.ContainsKey('OneDriveSetup')) 'de nephive is leeg'
        Assert-Equal (Join-Path (Split-Path -Parent $case.Windows) 'Users\Default\NTUSER.DAT') (@(Get-WorldCalls 'TestDefaultUserValue *')[0] -split ' ')[1] 'de Default-hive, relatief aan de systeemschijf'
        $step = Get-Step (Get-State $case) 'onedrive'
        Assert-Equal 2 @($step.changed).Count 'twee wijzigingen in de staat'
    }

    Invoke-ImageTest -Name 'OneDrive: zonder OneDriveSetup.exe en zonder Run-waarde is er niets te doen; een exitcode is geen fout' -Action {
        $case = New-Case 'onedrive-absent' -NoOneDriveSetup
        $world = New-World $case
        $world.DefaultHive.Remove('OneDriveSetup')
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error "uitvoeren slaagt: $($result.Output)"
        Assert-Equal 0 @(Get-WorldCalls 'RunProgram *').Count 'geen uitvoering'
        Assert-Equal 2 @((Get-Step (Get-State $case) 'onedrive').absent).Count 'beide afwezig'

        $case = New-Case 'onedrive-exit'
        $world = New-World $case
        $world.OneDriveExit = 1
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error 'een exitcode die niet 0 is, laat de build niet falen'
        Assert-True ($result.Output -match 'WAARSCHUWING: .*OneDriveSetup\.exe gaf exitcode 1') 'wel een waarschuwing'
        Assert-True (@((Get-Step (Get-State $case) 'onedrive').notes) -contains 'OneDriveSetup /uninstall gaf exitcode 1') 'en een notitie in de staat'

        $case = New-Case 'onedrive-stays'
        $world = New-World $case
        $world.KeepAfterRemove = $true
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-True ($result.Output -match 'FOUT: OneDriveSetup uit de Default-hive verwijderen mislukte: de waarde staat er na het verwijderen nog') 'een waarde die blijft, is een fout'
    }

    Invoke-ImageTest -Name 'Diensten: WebClient gaat uit; WinRM en de Azure-agent worden nooit aangeraakt' -Action {
        $case = New-Case 'services'
        $world = New-World $case
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error "uitvoeren slaagt: $($result.Output)"
        $calls = @(Get-WorldCalls 'DisableService *')
        Assert-Equal 1 $calls.Count 'een dienst uitgezet'
        Assert-True ($calls[0] -like 'DisableService WebClient *') 'WebClient'
        Assert-Equal 'Disabled' $world.Services['WebClient'].StartType 'WebClient is Disabled'
        Assert-Equal 'Automatic' $world.Services['WinRM'].StartType 'WinRM is ongemoeid'
        Assert-Equal 'Running' $world.Services['RdAgent'].Status 'RdAgent is ongemoeid'
        Assert-Equal 'WebClient' @((Get-Step (Get-State $case) 'services').changed)[0] 'de staat noemt WebClient'

        $case = New-Case 'services-done'
        $world = New-World $case
        $world.Services['WebClient'] = @{ Status = 'Stopped'; StartType = 'Disabled' }
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-Equal 0 @(Get-WorldCalls 'DisableService *').Count 'een dienst die al uit staat, wordt niet aangeraakt'
        Assert-Equal 'WebClient' @((Get-Step (Get-State $case) 'services').unchanged)[0] 'de staat noemt hem onder unchanged'

        $case = New-Case 'services-nostop'
        $world = New-World $case
        $world.ServiceStopFails = $true
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error 'een dienst die niet stopt, maar wel Disabled is, is geen fout'
        Assert-True ($result.Output -match 'WAARSCHUWING: dienst WebClient is niet gestopt') 'wel een waarschuwing'
    }

    Invoke-ImageTest -Name 'Updates: de diensten en taken van Windows Update, Edge Update en Office gaan uit; BITS, Delivery Optimization en ClickToRunSvc blijven' -Action {
        $case = New-Case 'updates'
        $world = New-World $case
        $world.Services['wuauserv'] = @{ Status = 'Running'; StartType = 'Manual' }
        $world.Services['UsoSvc'] = @{ Status = 'Running'; StartType = 'Automatic' }
        $world.Services['edgeupdate'] = @{ Status = 'Stopped'; StartType = 'Automatic' }
        $world.Services['edgeupdatem'] = @{ Status = 'Stopped'; StartType = 'Disabled' }
        $world.Services['BITS'] = @{ Status = 'Stopped'; StartType = 'Manual' }
        $world.Services['DoSvc'] = @{ Status = 'Stopped'; StartType = 'Manual' }
        $world.Services['ClickToRunSvc'] = @{ Status = 'Running'; StartType = 'Automatic' }
        foreach ($full in '\MicrosoftEdgeUpdateTaskMachineCoreVoorbeeld', '\MicrosoftEdgeUpdateTaskMachineUAVoorbeeld', '\Microsoft\Office\Office Automatic Updates 2.0',
            '\Microsoft\Office\Office Feature Updates', '\Microsoft\Office\Office Feature Updates Logon', '\Microsoft\Office\Office ClickToRun Service Monitor',
            '\Microsoft\Windows\WindowsUpdate\Scheduled Start', '\Microsoft\Windows\UpdateOrchestrator\Schedule Scan', '\Microsoft\Windows\Defrag\ScheduledDefrag') {
            $world.Tasks[$full] = 'Ready'
        }
        $world.Tasks['\Microsoft\Windows\WaaSMedic\PerformRemediation'] = 'Disabled'
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error "uitvoeren slaagt: $($result.Output)"

        $services = @(Get-WorldCalls 'DisableService *' | ForEach-Object { (($_ -replace '^DisableService ', '') -split ' ')[0] })
        Assert-Equal 'WebClient,wuauserv,UsoSvc,edgeupdate' ($services -join ',') 'de diensten van de lijst die bestaan en nog niet uit stonden, in de volgorde van de lijst'
        Assert-Equal 'Manual' $world.Services['BITS'].StartType 'BITS blijft: Learn zegt dat hij niet op Disabled hoort'
        Assert-Equal 'Manual' $world.Services['DoSvc'].StartType 'Delivery Optimization gaat uit via beleid, niet via de dienst'
        Assert-Equal 'Automatic' $world.Services['ClickToRunSvc'].StartType 'ClickToRunSvc blijft'
        $step = Get-Step (Get-State $case) 'services'
        Assert-Equal 'WebClient,wuauserv,UsoSvc,edgeupdate' (@($step.changed) -join ',') 'de staat noemt wat uitging'
        Assert-Equal 'edgeupdatem' (@($step.unchanged) -join ',') 'en wat al uit stond'
        Assert-True (@($step.absent) -contains 'WaaSMedicSvc') 'en wat niet bestaat'

        $tasks = @(Get-WorldCalls 'DisableScheduledTask *' | ForEach-Object { ($_ -replace '^DisableScheduledTask ', '') -replace ' staging=True$', '' })
        Assert-Equal 7 $tasks.Count 'zeven taken uitgezet'
        foreach ($expected in '\MicrosoftEdgeUpdateTaskMachineCoreVoorbeeld', '\MicrosoftEdgeUpdateTaskMachineUAVoorbeeld', '\Microsoft\Office\Office Automatic Updates 2.0',
            '\Microsoft\Office\Office Feature Updates', '\Microsoft\Office\Office Feature Updates Logon', '\Microsoft\Windows\WindowsUpdate\Scheduled Start',
            '\Microsoft\Windows\UpdateOrchestrator\Schedule Scan') {
            Assert-True ($tasks -contains $expected) "taak uitgezet: $expected"
        }
        Assert-Equal 'Ready' $world.Tasks['\Microsoft\Office\Office ClickToRun Service Monitor'] 'de monitor van ClickToRun blijft'
        Assert-Equal 'Ready' $world.Tasks['\Microsoft\Windows\Defrag\ScheduledDefrag'] 'een taak buiten de lijst blijft'
        $taskStep = Get-Step (Get-State $case) 'tasks'
        Assert-Equal 7 @($taskStep.changed).Count 'de staat noemt zeven taken'
        Assert-Equal '\Microsoft\Windows\WaaSMedic\PerformRemediation' (@($taskStep.unchanged) -join ',') 'een taak die al uit stond'
        Assert-True (@($taskStep.absent) -notcontains '\Microsoft\Windows\WindowsUpdate\*') 'een patroon waar een taak bij past staat niet onder absent'
        Assert-Equal 0 @($taskStep.absent).Count 'elk patroon had een taak in deze nepmachine'

        $case = New-Case 'updates-done'
        $world = New-World $case
        $world.Services['wuauserv'] = @{ Status = 'Stopped'; StartType = 'Disabled' }
        $world.Tasks['\Microsoft\Office\Office Automatic Updates 2.0'] = 'Disabled'
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error "een tweede keer slaagt: $($result.Output)"
        Assert-Equal 0 @(Get-WorldCalls 'DisableScheduledTask *').Count 'een taak die al uit staat, wordt niet aangeraakt'
        $calls = @(Get-WorldCalls 'DisableService *')
        Assert-Equal 1 $calls.Count 'alleen een dienst is nog uitgezet'
        Assert-True ($calls[0] -like 'DisableService WebClient *') 'en dat is WebClient'
    }

    Invoke-ImageTest -Name 'Updates: een dienst of taak met optional die niet uit te zetten is, geeft een waarschuwing en een regel in skipped; zonder optional blijft het een fout' -Action {
        $case = New-Case 'updates-optional'
        $world = New-World $case
        $world.Services['wuauserv'] = @{ Status = 'Running'; StartType = 'Manual' }
        $world.Services['WaaSMedicSvc'] = @{ Status = 'Running'; StartType = 'Manual' }
        $world.ServiceDisableFails = @('WaaSMedicSvc')
        $world.Tasks['\Microsoft\Windows\WaaSMedic\PerformRemediation'] = 'Ready'
        $world.Tasks['\Microsoft\Windows\WindowsUpdate\Scheduled Start'] = 'Ready'
        $world.TaskDisableFails = @('\Microsoft\Windows\WaaSMedic\PerformRemediation')
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error "de lockdown slaagt: $($result.Output)"
        Assert-True ($result.Output -match 'WAARSCHUWING: dienst WaaSMedicSvc uitzetten mislukte: nep: toegang geweigerd \(optioneel: de lockdown gaat door\)') 'een waarschuwing voor de dienst'
        Assert-True ($result.Output -match 'WAARSCHUWING: taak \\Microsoft\\Windows\\WaaSMedic\\PerformRemediation uitzetten mislukte') 'een waarschuwing voor de taak'
        $state = Get-State $case
        $skipped = @((Get-Step $state 'services').skipped)
        Assert-Equal 'WaaSMedicSvc' $skipped[0].name 'de dienst staat onder skipped'
        Assert-True ($skipped[0].reason -match 'toegang geweigerd') 'met de reden'
        Assert-Equal '\Microsoft\Windows\WaaSMedic\PerformRemediation' @((Get-Step $state 'tasks').skipped)[0].name 'ook de taak'
        Assert-Equal 'wuauserv' (@((Get-Step $state 'services').changed) | Where-Object { $_ -eq 'wuauserv' }) 'de rest is wel uitgezet'
        Assert-True (@((Get-Step $state 'tasks').changed) -contains '\Microsoft\Windows\WindowsUpdate\Scheduled Start') 'ook de andere taak'

        $case = New-Case 'updates-required'
        $world = New-World $case
        $world.ServiceDisableFails = @('WebClient')
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-True ($result.Output -match 'FOUT: dienst WebClient uitzetten mislukte: nep: toegang geweigerd') 'een dienst zonder optional blijft een fout'
        Assert-True ($result.Error -match 'De lockdown is mislukt') 'het script faalt'
    }

    Invoke-ImageTest -Name 'Updates: het plan leest de taken en noemt wat het zou doen; een gegevensbestand zonder scheduledTasks slaat de stap over' -Action {
        $case = New-Case 'updates-plan'
        $world = New-World $case
        $world.Tasks['\Microsoft\Windows\UpdateOrchestrator\Schedule Scan'] = 'Ready'
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Plan = $true } -ReadOnly)
        Assert-Equal '' $result.Error 'plan-modus slaagt, ook als elke schrijfactie een fout geeft'
        Assert-True ($result.Output -match 'PLAN: taak \\Microsoft\\Windows\\UpdateOrchestrator\\Schedule Scan uitzetten \(nu Ready\)') 'plan: taak'
        Assert-True ($result.Output -match 'AFWEZIG: \\MicrosoftEdgeUpdate\* \(geen taak past\)') 'een patroon zonder taak is geen fout'
        Assert-Equal 0 $world.Calls.Count 'geen schrijfactie'

        $case = New-Case 'updates-nosection'
        $world = New-World $case
        $path = New-TamperedData $case { param($d) $d.PSObject.Properties.Remove('scheduledTasks') }
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true; DataPath = $path })
        Assert-Equal '' $result.Error "uitvoeren slaagt: $($result.Output)"
        Assert-True ($result.Output -notmatch 'Stap 3b') 'de stap voor taken ontbreekt'
        Assert-Equal 0 @((Get-State $case).steps | Where-Object { $_.name -eq 'tasks' }).Count 'en staat niet in de staat'
    }

    Invoke-ImageTest -Name 'Onderdelen: alleen wat aan staat gaat uit; Hyper-V blijft; een herstart wordt gemeld en niet uitgevoerd' -Action {
        $case = New-Case 'features'
        $world = New-World $case
        $world.FeatureRestart = @('SMB1Protocol')
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error "uitvoeren slaagt: $($result.Output)"
        $calls = @(Get-WorldCalls 'DisableFeature *')
        Assert-Equal 2 $calls.Count 'twee onderdelen uitgezet'
        Assert-True ($calls[0] -like 'DisableFeature SMB1Protocol *') 'SMB1Protocol (volgorde van de lijst)'
        Assert-True ($calls[1] -like 'DisableFeature Printing-XPSServices-Features *') 'XPS Document Writer'
        Assert-Equal 'Enabled' $world.Features['Microsoft-Hyper-V-All'] 'Hyper-V is ongemoeid'
        Assert-True ($result.Output -match 'WAARSCHUWING: onderdeel SMB1Protocol vraagt een herstart; de lockdown herstart niet') 'een herstart wordt gemeld'
        $step = Get-Step (Get-State $case) 'features'
        Assert-Equal 'SMB1Protocol,Printing-XPSServices-Features' (@($step.changed) -join ',') 'de staat noemt wat uitging'
        Assert-Equal 'TelnetClient' @($step.unchanged)[0] 'wat al uit stond'
        Assert-True (@($step.absent) -contains 'TFTP') 'wat niet bestaat'
        Assert-Equal $true $step.restartNeeded 'restartNeeded staat in de staat'
        Assert-Equal 'DisablePending' $world.Features['SMB1Protocol'] 'de nepmachine wacht op een herstart'
    }

    Invoke-ImageTest -Name 'Mogelijkheden: de naam voor de tildes telt; Defender-sensor en NetFX3 blijven' -Action {
        $case = New-Case 'capabilities'
        $world = New-World $case
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error "uitvoeren slaagt: $($result.Output)"
        $calls = @(Get-WorldCalls 'RemoveCapability *')
        Assert-Equal 1 $calls.Count 'een mogelijkheid verwijderd'
        Assert-True ($calls[0] -like 'RemoveCapability App.Support.QuickAssist~~~~0.0.1.0 *') 'Quick Assist, met de volledige naam'
        $step = Get-Step (Get-State $case) 'capabilities'
        Assert-Equal 'App.Support.QuickAssist' @($step.changed)[0] 'de staat noemt de naam zonder versie'
        Assert-Equal 'App.StepsRecorder' @($step.unchanged)[0] 'Steps Recorder was niet geinstalleerd'
        Assert-Equal 'Installed' (@($world.Capabilities | Where-Object { $_.Name -like 'Microsoft.Windows.Sense.Client*' })[0].State) 'de Defender-sensor is ongemoeid'
        Assert-Equal $false $step.restartNeeded 'geen herstart nodig'
    }

    Invoke-ImageTest -Name 'Audit: de opdrachtregel van procescreatie mag niet aan; de lockdown zet hem nooit aan' -Action {
        $key = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System\Audit'
        $id = $key + '|ProcessCreationIncludeCmdLine_Enabled'

        $case = New-Case 'audit-on'
        $world = New-World $case
        $world.Registry[$id] = 1
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-True ($result.Output -match 'FOUT: ProcessCreationIncludeCmdLine_Enabled staat op 1: .*4688.*registratietoken') 'waarde 1 is een fout'
        Assert-True ($result.Error -match 'De lockdown is mislukt') 'het script faalt'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Staging 'shell\Program.cs')) 'de bouwmap blijft staan'

        $case = New-Case 'audit-plan'
        $world = New-World $case
        $world.Registry[$id] = 1
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Plan = $true } -ReadOnly)
        Assert-Equal '' $result.Error 'in plan-modus is het een waarschuwing'
        Assert-True ($result.Output -match 'WAARSCHUWING: ProcessCreationIncludeCmdLine_Enabled staat op 1') 'de waarschuwing'

        foreach ($value in @($null, 0)) {
            $case = New-Case ('audit-ok-' + [string] $value)
            $world = New-World $case
            if ($null -ne $value) { $world.Registry[$id] = $value }
            $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
            Assert-Equal '' $result.Error "uitvoeren slaagt: $($result.Output)"
            $text = 'niet gezet'
            if ($null -ne $value) { $text = [string] $value }
            Assert-Equal ('ProcessCreationIncludeCmdLine_Enabled=' + $text) @((Get-Step (Get-State $case) 'audit').unchanged)[0] 'de staat noemt de waarde'
        }
    }

    Invoke-ImageTest -Name 'Gebruikersrechten: alleen het recht uit de lijst dat niet klopt wordt gezet, in een keer, en alle andere rechten blijven gelijk' -Action {
        $case = New-Case 'rights'
        $world = New-World $case
        $before = @{}
        foreach ($name in @($world.UserRights.Keys)) { $before[$name] = (@($world.UserRights[$name]) -join ',') }
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error "uitvoeren slaagt: $($result.Output)"
        $calls = @(Get-WorldCalls 'SetUserRights *')
        Assert-Equal 1 $calls.Count 'een keer geschreven'
        Assert-Equal 'SetUserRights SeShutdownPrivilege=*S-1-5-32-544;SeUndockPrivilege=*S-1-5-32-544 staging=True' $calls[0] 'alleen SeShutdownPrivilege en SeUndockPrivilege, alleen Administrators, voordat C:\RISE-build weggaat'
        Assert-Equal '*S-1-5-32-544' (@($world.UserRights['SeShutdownPrivilege']) -join ',') 'afsluiten alleen voor Administrators'
        Assert-Equal '*S-1-5-32-544' (@($world.UserRights['SeUndockPrivilege']) -join ',') 'uit een dockingstation halen alleen voor Administrators'
        Assert-Equal '*S-1-5-32-544,*S-1-5-19,*S-1-5-32-545' (@($world.UserRights['SeTimeZonePrivilege']) -join ',') 'de tijdzone blijft bij Users (niet gemeten of AVD of het automatisch instellen het recht nodig heeft)'
        foreach ($name in @($before.Keys)) {
            if ($name -eq 'SeShutdownPrivilege' -or $name -eq 'SeUndockPrivilege') { continue }
            Assert-Equal $before[$name] (@($world.UserRights[$name]) -join ',') "$name is ongemoeid"
        }
        Assert-True ($result.Output -match 'GELEZEN: SeShutdownPrivilege = \*S-1-5-32-544,\*S-1-5-32-551,\*S-1-5-32-545') 'de uitvoer noemt de oude waarde'
        Assert-True ($result.Output -match 'AL KLAAR: SeRemoteShutdownPrivilege is \*S-1-5-32-544') 'het tweede recht stond al goed'
        Assert-True ($result.Output -match 'OK: SeShutdownPrivilege is nu \*S-1-5-32-544') 'de uitvoer noemt de nieuwe waarde'
        Assert-True ($result.Output -match 'OK: SeUndockPrivilege is nu \*S-1-5-32-544') 'ook voor het recht om uit een dockingstation te halen'
        $step = Get-Step (Get-State $case) 'user-rights'
        Assert-Equal 'SeShutdownPrivilege,SeUndockPrivilege' (@($step.changed) -join ',') 'de staat noemt wat veranderde'
        Assert-Equal 'SeRemoteShutdownPrivilege' (@($step.unchanged) -join ',') 'en wat al goed was'
        Assert-Equal 'SeShutdownPrivilege: 3 account(s) voor, 1 erna,SeUndockPrivilege: 2 account(s) voor, 1 erna' (@($step.notes) -join ',') 'aantallen en geen SID''s van de VM'
        $json = Get-Content -LiteralPath (Join-Path $case.Root 'state\lockdown.json') -Raw
        Assert-True ($json -notmatch 'S-1-5-32-551|S-1-5-32-545') 'de staat bevat de oude accounts niet'
    }

    Invoke-ImageTest -Name 'Gebruikersrechten: wat al klopt wordt niet geschreven (ook bij een andere hoofdletter); een recht dat ontbreekt in de export wordt gezet' -Action {
        $case = New-Case 'rights-done'
        $world = New-World $case
        $world.UserRights['SeShutdownPrivilege'] = @('*s-1-5-32-544')
        $world.UserRights['SeUndockPrivilege'] = @('*S-1-5-32-544')
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error "uitvoeren slaagt: $($result.Output)"
        Assert-Equal 0 @(Get-WorldCalls 'SetUserRights *').Count 'niets geschreven'
        $step = Get-Step (Get-State $case) 'user-rights'
        Assert-Equal 'SeShutdownPrivilege,SeRemoteShutdownPrivilege,SeUndockPrivilege' (@($step.unchanged) -join ',') 'de staat noemt alle drie onder unchanged'
        Assert-Equal 0 @($step.changed).Count 'niets veranderd'

        $case = New-Case 'rights-missing'
        $world = New-World $case
        $world.UserRights.Remove('SeRemoteShutdownPrivilege')
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error "uitvoeren slaagt: $($result.Output)"
        Assert-Equal 'SetUserRights SeRemoteShutdownPrivilege=*S-1-5-32-544;SeShutdownPrivilege=*S-1-5-32-544;SeUndockPrivilege=*S-1-5-32-544 staging=True' @(Get-WorldCalls 'SetUserRights *')[0] 'alle drie in een aanroep'
        Assert-True ($result.Output -match 'GELEZEN: SeRemoteShutdownPrivilege = niemand') 'een ontbrekend recht heeft niemand'
    }

    Invoke-ImageTest -Name 'Gebruikersrechten: het plan leest en noemt wat het zou zetten, en schrijft niets; een export die niet te lezen is, geeft een plan en in uitvoeren een fout' -Action {
        $case = New-Case 'rights-plan'
        $world = New-World $case
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Plan = $true } -ReadOnly)
        Assert-Equal '' $result.Error 'plan-modus slaagt, ook als schrijven een fout geeft'
        Assert-True ($result.Output -match 'PLAN: recht SeShutdownPrivilege instellen op \*S-1-5-32-544 \(nu: \*S-1-5-32-544,\*S-1-5-32-551,\*S-1-5-32-545\)') 'het plan noemt oud en nieuw'
        Assert-True ($result.Output -match 'PLAN: recht SeUndockPrivilege instellen op \*S-1-5-32-544 \(nu: \*S-1-5-32-544,\*S-1-5-32-545\)') 'ook voor het recht om uit een dockingstation te halen'
        Assert-True ($result.Output -notmatch 'SeTimeZonePrivilege') 'de tijdzone staat niet in het plan: het recht blijft ongemoeid'
        Assert-True ($result.Output -match 'GELEZEN: \d+ rechten in de export van secedit') 'het plan leest de rechten'
        Assert-Equal 0 $world.Calls.Count 'geen schrijfactie'

        $case = New-Case 'rights-unreadable'
        $world = New-World $case
        $world.RightsReadFails = $true
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Plan = $true } -ReadOnly)
        Assert-Equal '' $result.Error 'plan-modus slaagt'
        Assert-True ($result.Output -match 'PLAN: de gebruikersrechten lezen \(secedit /export\) mislukte: nep: secedit /export mislukte \(exitcode 1\): Toegang geweigerd\. Tweede regel\.') 'de fout is een regel'
        Assert-True ($result.Output -match 'PLAN: recht SeRemoteShutdownPrivilege instellen op \*S-1-5-32-544 \(de huidige waarde is niet gelezen\)') 'het plan noemt de rechten toch'

        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-True ($result.Output -match 'FOUT: de gebruikersrechten lezen \(secedit /export\) mislukte') 'uitvoeren: een fout'
        Assert-True ($result.Error -match 'De lockdown is mislukt na de stappen die iets verwijderen') 'het script faalt'
        Assert-Equal 0 @(Get-WorldCalls 'SetUserRights *').Count 'niets geschreven'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Staging 'shell\Program.cs')) 'C:\RISE-build blijft staan'
    }

    Invoke-ImageTest -Name 'Gebruikersrechten: een schrijfactie die niet doet wat gevraagd is, of een ander recht verandert, laat het script falen' -Action {
        $case = New-Case 'rights-ignored'
        $world = New-World $case
        $world.RightsIgnoreSet = $true
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-True ($result.Output -match 'FOUT: de gebruikersrechten zetten mislukte: SeShutdownPrivilege is na het schrijven \*S-1-5-32-544,\*S-1-5-32-551,\*S-1-5-32-545 in plaats van \*S-1-5-32-544') 'een recht dat niet veranderde'
        Assert-True ($result.Error -match 'De lockdown is mislukt na de stappen die iets verwijderen') 'het script faalt'
        Assert-Equal 0 @(Get-WorldCalls 'ClearEventLog *').Count 'geen logboeken leeggemaakt na een fout'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Staging 'shell\Program.cs')) 'C:\RISE-build blijft staan'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $case.Root 'state\lockdown.json'))) 'er is geen staat'

        $case = New-Case 'rights-others'
        $world = New-World $case
        $world.RightsAlsoChange = 'SeNetworkLogonRight'
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-True ($result.Output -match 'FOUT: de gebruikersrechten zetten mislukte: andere rechten zijn veranderd: SeNetworkLogonRight') 'een ander recht dat veranderde'
        Assert-True ($result.Error -match 'De lockdown is mislukt') 'het script faalt'
    }

    Invoke-ImageTest -Name 'Gebruikersrechten: de echte functies lezen een export en schrijven een sjabloon met alleen de gevraagde rechten (met een nep-secedit)' -Action {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($lockdownScript, [ref] $tokens, [ref] $errors)
        $names = @('ConvertFrom-LockdownRightsInf', 'ConvertTo-LockdownRightsInf', 'Test-LockdownSameSet', 'Get-LockdownUserRights', 'Set-LockdownUserRights')
        $definitions = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $names -contains $node.Name }, $true))
        Assert-Equal 5 $definitions.Count 'alle vijf de functies staan in het script'
        foreach ($definition in $definitions) { . ([scriptblock]::Create($definition.Extent.Text)) }

        $export = @(
            '[Unicode]', 'Unicode=yes', '[System Access]', 'MinimumPasswordAge = 0', '[Version]', 'signature="$CHICAGO$"', 'Revision=1', '[Privilege Rights]',
            'SeNetworkLogonRight = *S-1-1-0,*S-1-5-32-544,*S-1-5-32-545', 'SeTcbPrivilege = ', 'SeShutdownPrivilege = *S-1-5-32-544,*S-1-5-32-545,*S-1-5-32-551',
            '[Registry Values]', 'MACHINE\Software\Voorbeeld=4,1'
        ) -join "`r`n"
        $rights = ConvertFrom-LockdownRightsInf -Text $export
        Assert-Equal 3 $rights.Count 'drie rechten; andere delen van de export tellen niet mee'
        Assert-Equal '*S-1-1-0,*S-1-5-32-544,*S-1-5-32-545' (@($rights['SeNetworkLogonRight']) -join ',') 'de accounts van een recht'
        Assert-Equal 0 @($rights['SeTcbPrivilege']).Count 'een recht zonder accounts'
        Assert-True (-not $rights.ContainsKey('MinimumPasswordAge')) 'een instelling uit een ander deel is geen recht'
        Assert-Throws -Action { ConvertFrom-LockdownRightsInf -Text "[Privilege Rights]`r`nSeX = a" } -Pattern 'ongeldige naam' -Message 'een ongeldige naam van een recht'
        Assert-Throws -Action { ConvertFrom-LockdownRightsInf -Text "[Privilege Rights]`r`nzonder gelijkteken" } -Pattern 'niet de vorm' -Message 'een regel zonder ='

        $one = ConvertTo-LockdownRightsInf -Rights @{ SeShutdownPrivilege = @('*S-1-5-32-544') }
        $head = @('[Unicode]', 'Unicode=yes', '[Version]', 'signature="$CHICAGO$"', 'Revision=1', '[Privilege Rights]')
        Assert-Equal ((@($head) + @('SeShutdownPrivilege = *S-1-5-32-544')) -join "`r`n") ($one.TrimEnd("`r", "`n")) 'het sjabloon heeft alleen het gevraagde recht'
        $two = ConvertTo-LockdownRightsInf -Rights @{ SeShutdownPrivilege = @('*S-1-5-32-544'); SeRemoteShutdownPrivilege = @('*S-1-5-32-544', '*S-1-5-18') }
        Assert-Equal ((@($head) + @('SeRemoteShutdownPrivilege = *S-1-5-32-544,*S-1-5-18', 'SeShutdownPrivilege = *S-1-5-32-544')) -join "`r`n") ($two.TrimEnd("`r", "`n")) 'op naam gesorteerd'
        Assert-Throws -Action { ConvertTo-LockdownRightsInf -Rights @{ SeShutdownPrivilege = @('Administrators') } } -Pattern 'ongeldige SID' -Message 'een naam in plaats van een SID'
        Assert-Throws -Action { ConvertTo-LockdownRightsInf -Rights @{ "SeShutdownPrivilege`r`n[Registry Values]" = @('*S-1-5-32-544') } } -Pattern 'ongeldige naam' -Message 'geen extra regel of deel in het sjabloon'

        $tempRoot = [System.IO.Path]::GetTempPath()
        $leftBefore = @(Get-ChildItem -LiteralPath $tempRoot -Directory -Filter 'rise-secedit-*' -ErrorAction SilentlyContinue).Count
        $calls = New-Object System.Collections.ArrayList
        $captured = @{}
        $fakeExport = {
            param([string[]] $Arguments)
            [void] $calls.Add($Arguments -join ' ')
            $cfg = $Arguments[[System.Array]::IndexOf($Arguments, '/cfg') + 1]
            [System.IO.File]::WriteAllText($cfg, $export, [System.Text.Encoding]::Unicode)
            return [pscustomobject]@{ ExitCode = 0; Output = @() }
        }.GetNewClosure()
        $read = Get-LockdownUserRights -Secedit $fakeExport
        Assert-Equal 3 $read.Count 'de export van een nep-secedit (UTF-16 met BOM) is gelezen'
        Assert-Equal 1 $calls.Count 'een aanroep'
        Assert-True ($calls[0] -match '^/export /cfg \S+export\.inf /areas user_rights /log \S+export\.log /quiet$') "de argumenten van /export: $($calls[0])"
        Assert-Throws -Action { Get-LockdownUserRights -Secedit { param($a) return [pscustomobject]@{ ExitCode = 5; Output = @('Toegang geweigerd.') } } } -Pattern 'secedit /export mislukte \(exitcode 5\): Toegang geweigerd' -Message 'een fout van secedit'
        Assert-Throws -Action { Get-LockdownUserRights -Secedit { param($a) return [pscustomobject]@{ ExitCode = 0; Output = @() } } } -Pattern 'secedit /export mislukte' -Message 'exitcode 0 maar geen bestand'

        $calls.Clear()
        $fakeConfigure = {
            param([string[]] $Arguments)
            [void] $calls.Add($Arguments -join ' ')
            $cfg = $Arguments[[System.Array]::IndexOf($Arguments, '/cfg') + 1]
            $bytes = [System.IO.File]::ReadAllBytes($cfg)
            $captured['bom'] = ('{0:X2}{1:X2}' -f $bytes[0], $bytes[1])
            $captured['text'] = [System.Text.Encoding]::Unicode.GetString($bytes, 2, $bytes.Length - 2)
            return [pscustomobject]@{ ExitCode = 0; Output = @() }
        }.GetNewClosure()
        Set-LockdownUserRights -Rights @{ SeShutdownPrivilege = @('*S-1-5-32-544') } -Secedit $fakeConfigure
        Assert-Equal 1 $calls.Count 'een aanroep'
        Assert-True ($calls[0] -match '^/configure /db \S+rights\.sdb /cfg \S+rights\.inf /areas user_rights /log \S+rights\.log /quiet$') "de argumenten van /configure: $($calls[0])"
        Assert-True ($calls[0] -notmatch '/overwrite|security\\database') 'een nieuwe tijdelijke database, niet die van het systeem, en niets overschrijven'
        Assert-Equal 'FFFE' $captured['bom'] 'het sjabloon is UTF-16 met BOM, zoals de exports van secedit'
        Assert-Equal $one $captured['text'] 'het sjabloon dat secedit leest'
        $failing = {
            param([string[]] $Arguments)
            $log = $Arguments[[System.Array]::IndexOf($Arguments, '/log') + 1]
            [System.IO.File]::WriteAllText($log, "regel een`r`nregel twee", [System.Text.Encoding]::Unicode)
            return [pscustomobject]@{ ExitCode = 3; Output = @('Een deel kon niet worden toegepast.') }
        }
        Assert-Throws -Action { Set-LockdownUserRights -Rights @{ SeShutdownPrivilege = @('*S-1-5-32-544') } -Secedit $failing } -Pattern 'secedit /configure mislukte \(exitcode 3\): Een deel kon niet worden toegepast\. regel een regel twee' -Message 'een fout van secedit, met het eind van het logboek'

        $leftAfter = @(Get-ChildItem -LiteralPath $tempRoot -Directory -Filter 'rise-secedit-*' -ErrorAction SilentlyContinue).Count
        Assert-Equal $leftBefore $leftAfter 'de tijdelijke mappen zijn opgeruimd, ook na een fout'
    }

    Invoke-ImageTest -Name 'Opruimen: alleen rise-bestanden en *.rise-tmp, logs leeg, state zonder profielgegevens' -Action {
        $case = New-Case 'cleanup'
        $world = New-World $case
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error "uitvoeren slaagt: $($result.Output)"
        $windowsTemp = Join-Path $case.Windows 'Temp'
        foreach ($gone in 'rise-pack-aaaa.out', 'rise-pack-aaaa.out.err', 'rise-manifest-bbbb.json') {
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $windowsTemp $gone))) "$gone is weg"
        }
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $case.Temp 'download.rise-tmp'))) 'een onvoltooide download is weg'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $case.Root 'bin\half.rise-tmp'))) 'ook onder C:\RISE'
        foreach ($stays in 'packer-ps-env-vars-1.ps1', 'script-1.ps1', 'rise-map') {
            Assert-True (Test-Path -LiteralPath (Join-Path $windowsTemp $stays)) "$stays blijft: de map Temp zelf wordt niet gewist"
        }
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Temp 'blijft.txt')) 'een ander bestand blijft'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Root 'packs\rise-helper.exe')) 'een echt bestand van RISE met rise- in de naam blijft'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Root 'logs')) 'de map logs blijft'
        Assert-Equal 0 @(Get-ChildItem -LiteralPath (Join-Path $case.Root 'logs') -Force).Count 'logs is leeg'
        $state = Get-State $case
        Assert-Equal '5 bestand(en)' @((Get-Step $state 'temp-files').changed)[0] 'de staat telt de bestanden, zonder namen'
        Assert-Equal '2 item(s) uit logs' @((Get-Step $state 'logs').changed)[0] 'de staat telt de logs'
        Assert-Equal 'lockdown.json' (@(Get-ChildItem -LiteralPath (Join-Path $case.Root 'state') -Force | ForEach-Object { $_.Name }) -join ',') 'state bevat alleen lockdown.json'
    }

    Invoke-ImageTest -Name 'State: een profiel van een eerdere VM laat de lockdown falen, zonder de inhoud te tonen' -Action {
        $case = New-Case 'state-profile'
        $world = New-World $case
        Set-Content -LiteralPath (Join-Path $case.Root 'state\profile.json') -Value 'GEHEIME-PROFIELINHOUD'
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-True ($result.Output -match 'FOUT: state bevat bestanden die er op een build-VM niet horen te staan: profile\.json') 'de fout noemt de naam'
        Assert-True ($result.Output -notmatch 'GEHEIME-PROFIELINHOUD') 'de inhoud staat nergens in de uitvoer'
        Assert-True ($result.Error -match 'De lockdown is mislukt na het opruimen') 'het script faalt'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Staging 'shell\Program.cs')) 'C:\RISE-build blijft staan'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Root 'state\profile.json')) 'het script verwijdert het profiel niet zelf'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $case.Root 'state\lockdown.json'))) 'er is geen staat'

        $case = New-Case 'state-plan'
        $world = New-World $case
        Set-Content -LiteralPath (Join-Path $case.Root 'state\first-boot.json') -Value '{}'
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Plan = $true } -ReadOnly)
        Assert-Equal '' $result.Error 'plan-modus waarschuwt alleen'
        Assert-True ($result.Output -match 'WAARSCHUWING: state bevat bestanden .*first-boot\.json') 'waarschuwing'
    }

    Invoke-ImageTest -Name 'Logboeken: de lijst wordt leeggemaakt, Security, System en Application niet; een logboek dat niet bestaat is geen fout' -Action {
        $case = New-Case 'eventlogs'
        $world = New-World $case
        $world.EventLogs = @($world.EventLogs | Where-Object { $_ -ne 'Microsoft-Windows-AppLocker/Packaged app-Execution' })
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error "uitvoeren slaagt: $($result.Output)"
        $cleared = @(Get-WorldCalls 'ClearEventLog *' | ForEach-Object { ($_ -replace '^ClearEventLog ', '') -replace ' staging=True$', '' })
        Assert-Equal 7 $cleared.Count 'zeven logboeken geprobeerd'
        Assert-Equal 'Microsoft-Windows-CodeIntegrity/Operational' $cleared[0] 'CodeIntegrity eerst (volgorde van de lijst)'
        foreach ($never in 'Security', 'System', 'Application') {
            Assert-True ($cleared -notcontains $never) "$never wordt nooit leeggemaakt"
        }
        $step = Get-Step (Get-State $case) 'event-logs'
        Assert-Equal 6 @($step.changed).Count 'zes leeggemaakt'
        Assert-Equal 'Microsoft-Windows-AppLocker/Packaged app-Execution' @($step.absent)[0] 'een van de vier AppLocker-logboeken bestond niet'

        $case = New-Case 'eventlogs-fail'
        $world = New-World $case
        $world.ClearFails = @('Windows PowerShell')
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-True ($result.Output -match 'FOUT: logboek Windows PowerShell leegmaken mislukte') 'een logboek dat blijft, is een fout'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Staging 'shell\Program.cs')) 'C:\RISE-build blijft staan'
    }

    Invoke-ImageTest -Name 'Volgorde en staat: C:\RISE-build gaat als laatste weg en de staat is het laatste dat wordt geschreven' -Action {
        $case = New-Case 'order'
        $world = New-World $case
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error "uitvoeren slaagt: $($result.Output)"
        Assert-True ($world.Calls.Count -gt 10) 'er zijn schrijfacties gedaan'
        foreach ($call in $world.Calls) {
            if ($call -like '* staging=*') {
                Assert-True ($call -like '* staging=True') "de bouwmap bestond nog tijdens: $call"
            }
        }
        Assert-True (-not (Test-Path -LiteralPath $case.Staging)) 'C:\RISE-build is daarna weg'
        $lines = @($result.Output -split "`n")
        $removeIndex = -1
        $stateIndex = -1
        for ($index = 0; $index -lt $lines.Count; $index++) {
            if ($lines[$index] -like 'OK: *RISE-build verwijderd') { $removeIndex = $index }
            if ($lines[$index] -like 'OK: *lockdown.json geschreven') { $stateIndex = $index }
        }
        Assert-True ($removeIndex -ge 0) 'de uitvoer meldt het verwijderen van C:\RISE-build'
        Assert-True ($stateIndex -gt $removeIndex) 'de staat wordt na het verwijderen van C:\RISE-build geschreven'
        Assert-Equal ($lines.Count - 1) ($stateIndex + 1) 'na de staat volgt alleen de slotregel'
        Assert-True ($lines[$lines.Count - 1] -like 'RISE lockdown klaar*') 'de slotregel'

        $bytes = [System.IO.File]::ReadAllBytes((Join-Path $case.Root 'state\lockdown.json'))
        Assert-True (-not ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB)) 'UTF-8 zonder BOM'
        Assert-Equal 0 @($bytes | Where-Object { $_ -eq 13 }).Count 'alleen LF'
        Assert-Equal 0 @($bytes | Where-Object { $_ -gt 127 }).Count 'alleen ASCII'
        $state = Get-State $case
        Assert-Equal 1 $state.schemaVersion 'schemaVersion'
        Assert-Equal 'apply' $state.mode 'mode'
        Assert-Equal (Get-Sha256Hex ([System.IO.File]::ReadAllBytes($dataFile))) $state.dataSha256 'de hash van het gegevensbestand'
        Assert-Equal ($expectedSteps -join ',') (@($state.steps | ForEach-Object { $_.name }) -join ',') 'de stappen in de volgorde van uitvoering'
        Assert-Equal 'remove-staging' @($state.steps)[-1].name 'de laatste stap is het verwijderen van C:\RISE-build'
        $json = [System.Text.Encoding]::ASCII.GetString($bytes)
        Assert-True ($json -notmatch '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}') 'geen GUID in de staat'
        Assert-True ($json -notmatch '(?i)profile|token|secret|password') 'geen profielgegevens in de staat'
        foreach ($step in $state.steps) {
            foreach ($property in 'changed', 'unchanged', 'absent', 'skipped', 'notes') {
                Assert-True ($null -ne $step.PSObject.Properties[$property]) "stap $($step.name) heeft $property"
            }
        }

        # Test-Json bestaat alleen in PowerShell 7: een kindproces controleert de staat tegen het schema.
        $pwsh = Get-Command -Name pwsh -ErrorAction SilentlyContinue
        if ($null -eq $pwsh) {
            'SKIP: pwsh ontbreekt; het schema van de staat is dan alleen in Test-LockdownData.ps1 gecontroleerd.' | Out-Host
        }
        else {
            $schema = Join-Path (Get-ImageRoot) 'schemas\lockdown-state.schema.json'
            $statePath = Join-Path $case.Root 'state\lockdown.json'
            $previous = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                $answer = @(& $pwsh.Source -NoProfile -Command ('Test-Json -Json (Get-Content -LiteralPath ''' + $statePath + ''' -Raw) -SchemaFile ''' + $schema + '''') 2>&1 | ForEach-Object { [string] $_ })
            }
            finally {
                $ErrorActionPreference = $previous
            }
            Assert-Equal 'True' ($answer -join '') 'de staat van Windows PowerShell 5.1 volgt het schema (gecontroleerd door PowerShell 7)'
        }
    }

    Invoke-ImageTest -Name 'Logs: de map wordt aangemaakt als hij ontbreekt en krijgt alleen SYSTEM en beheerders; elke andere toegang laat het script falen' -Action {
        $case = New-Case 'logs-acl'
        $world = New-World $case
        Remove-Item -LiteralPath (Join-Path $case.Root 'logs') -Recurse -Force
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error "uitvoeren slaagt: $($result.Output)"
        $logsPath = Join-Path $case.Root 'logs'
        Assert-Equal 1 @(Get-WorldCalls 'ProtectDirectory *').Count 'de rechten zijn een keer gezet'
        Assert-True (@(Get-WorldCalls 'ProtectDirectory *')[0] -eq ('ProtectDirectory ' + $logsPath + ' staging=True')) 'op C:\RISE\logs, voordat C:\RISE-build weggaat'
        Assert-True (Test-Path -LiteralPath $logsPath -PathType Container) 'de map logs is aangemaakt'
        $step = Get-Step (Get-State $case) 'logs'
        Assert-True (@($step.changed) -contains 'map logs aangemaakt') 'de staat noemt het aanmaken'
        Assert-True (@($step.changed) -contains 'rechten: alleen SYSTEM en beheerders') 'en de rechten'

        $case = New-Case 'logs-acl-users'
        $world = New-World $case
        $world.AccessSids = @('S-1-5-18', 'S-1-5-32-544', 'S-1-5-32-545')
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-True ($result.Output -match 'FOUT: de rechten van logs zetten mislukte: de rechten van logs zijn niet alleen SYSTEM en beheerders .*S-1-5-32-545') 'een gebruiker met toegang is een fout'
        Assert-True ($result.Error -match 'De lockdown is mislukt na het opruimen') 'het script faalt'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Staging 'shell\Program.cs')) 'C:\RISE-build blijft staan'

        $case = New-Case 'logs-acl-inherited'
        $world = New-World $case
        $world.AccessProtected = $false
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Apply = $true })
        Assert-True ($result.Output -match 'FOUT: de rechten van logs zetten mislukte: .*overerving aan') 'erfelijkheid die aan blijft, is een fout'

        $case = New-Case 'logs-acl-plan'
        $world = New-World $case
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Plan = $true } -ReadOnly)
        Assert-Equal '' $result.Error 'plan-modus slaagt'
        Assert-True ($result.Output -match 'PLAN: .*logs aanmaken als hij ontbreekt en de rechten zetten: alleen SYSTEM en beheerders') 'het plan noemt de rechten'
        Assert-Equal 0 @(Get-WorldCalls 'ProtectDirectory *').Count 'het plan zet niets'
    }

    Invoke-ImageTest -Name 'Logs: de echte functies voor de rechten werken op een map (alleen SYSTEM en beheerders, geen erfelijkheid)' -Action {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($lockdownScript, [ref] $tokens, [ref] $errors)
        $names = @('Set-LockdownDirectoryAcl', 'Get-LockdownDirectoryAccess')
        $definitions = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $names -contains $node.Name }, $true))
        Assert-Equal 2 $definitions.Count 'beide functies staan in het script'
        foreach ($definition in $definitions) { . ([scriptblock]::Create($definition.Extent.Text)) }

        $directory = Join-Path $workspace 'acl-echt'
        New-Item -ItemType Directory -Path $directory | Out-Null
        try {
            $before = Get-LockdownDirectoryAccess -Path $directory
            Assert-True (-not $before.Protected) 'een nieuwe map erft de rechten van zijn bovenliggende map'
            Set-LockdownDirectoryAcl -Path $directory
            $after = Get-LockdownDirectoryAccess -Path $directory
            Assert-True $after.Protected 'de erfelijkheid staat uit'
            Assert-Equal 'S-1-5-18,S-1-5-32-544' (@($after.Sids) -join ',') 'alleen SYSTEM en Administrators'
            $rules = @((New-Object System.IO.DirectoryInfo($directory)).GetAccessControl().GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
            Assert-True (@($rules | Where-Object { [string] $_.FileSystemRights -ne 'FullControl' }).Count -eq 0) 'beide met volledige controle'
        }
        finally {
            # De test ruimt de map op: de erfelijkheid gaat terug, zodat de gebruiker hem weer kan wissen.
            $acl = (New-Object System.IO.DirectoryInfo($directory)).GetAccessControl()
            $acl.SetAccessRuleProtection($false, $false)
            (New-Object System.IO.DirectoryInfo($directory)).SetAccessControl($acl)
        }
    }

    Invoke-ImageTest -Name 'Providers: de nepproviders van de test dekken precies de providers van het script' -Action {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($lockdownScript, [ref] $tokens, [ref] $errors)
        $assignments = @($ast.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                    $node.Left -is [System.Management.Automation.Language.MemberExpressionAst] -and
                    $node.Left.Expression.Extent.Text -eq '$provider'
                }, $true))
        $scriptNames = @($assignments | ForEach-Object { [string] $_.Left.Member.Value } | Sort-Object)
        Assert-True ($scriptNames.Count -ge 18) 'de providers van het script zijn gevonden'
        $fakeNames = @((New-FakeProvider).Keys | Sort-Object)
        Assert-Equal ($scriptNames -join ',') ($fakeNames -join ',') 'een provider die de test mist, zou op de echte machine draaien'
        foreach ($name in $writeProviders) {
            Assert-True ($scriptNames -contains $name) "$name is een provider van het script"
        }
    }

    Invoke-ImageTest -Name 'Gegevens: de lockdown weigert een bestand dat de lijst niet aanraken schendt of een punt zonder reden of bron heeft' -Action {
        $case = New-Case 'data'
        $world = New-World $case
        $tamper = {
            param([string] $Name, [scriptblock] $Edit, [string] $Pattern)
            $path = New-TamperedData $case $Edit
            $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Plan = $true; DataPath = $path } -ReadOnly)
            Assert-True ($result.Error -match $Pattern) "$Name geeft '$Pattern' (kreeg: '$($result.Error)')"
        }
        & $tamper 'een naam uit de lijst niet aanraken (appx)' { param($d) $d.appx.remove = @($d.appx.remove) + (New-DataItem 'Microsoft.VCLibs.140.00') } 'staat in de lijst niet aanraken \(Microsoft\.VCLibs'
        & $tamper 'WinRM uitzetten' { param($d) $d.services.disable = @($d.services.disable) + (New-DataItem 'WinRM') } 'WinRM wordt aangepakt in services'
        & $tamper 'RdAgent uitzetten' { param($d) $d.services.disable = @($d.services.disable) + (New-DataItem 'RdAgent') } 'RdAgent wordt aangepakt'
        & $tamper 'Hyper-V uitzetten' { param($d) $d.features.disable = @($d.features.disable) + (New-DataItem 'Microsoft-Hyper-V-All') } 'Microsoft-Hyper-V-All wordt aangepakt in features'
        & $tamper 'Security leegmaken' { param($d) $d.eventLogs.clear = @($d.eventLogs.clear) + (New-DataItem 'Security') } 'Security wordt aangepakt in eventLogs'
        & $tamper 'de Defender-sensor verwijderen' { param($d) $d.capabilities.remove = @($d.capabilities.remove) + (New-DataItem 'Microsoft.Windows.Sense.Client') } 'Microsoft\.Windows\.Sense\.Client wordt aangepakt'
        & $tamper 'een punt zonder reden' { param($d) $d.appx.remove[0].reason = '' } 'mist reason'
        & $tamper 'een onbekende bewijsstatus' { param($d) $d.appx.remove[0].evidence = 'ZEKER' } 'onbekende bewijsstatus: ZEKER'
        & $tamper 'een BRON zonder bron' { param($d) $d.appx.remove[0].source = '' } 'mist source'
        & $tamper 'een jokerteken in een naam om te verwijderen' { param($d) $d.appx.remove = @($d.appx.remove) + (New-DataItem 'Microsoft.*') } 'ongeldige naam: Microsoft\.\*'
        & $tamper 'een naam die twee keer staat' { param($d) $d.services.disable = @($d.services.disable) + (New-DataItem 'webclient') } 'staat dubbel in services'
        & $tamper 'een taak zonder beginnende backslash' { param($d) $d.scheduledTasks.disable = @($d.scheduledTasks.disable) + (New-DataItem 'Microsoft\Windows\Voorbeeld') } 'ongeldige naam: Microsoft\\Windows\\Voorbeeld'
        & $tamper 'een taak met een teken dat niet mag' { param($d) $d.scheduledTasks.disable = @($d.scheduledTasks.disable) + (New-DataItem '\Microsoft\Voorbeeld;calc') } 'ongeldige naam'
        & $tamper 'een taak die twee keer staat' { param($d) $d.scheduledTasks.disable = @($d.scheduledTasks.disable) + (New-DataItem '\MICROSOFTEDGEUPDATE*') } 'staat dubbel in scheduledTasks'
        & $tamper 'een taak in de lijst niet aanraken' { param($d) $d.scheduledTasks.keep = @(New-DataItem '\Microsoft\Windows\WindowsUpdate\Scheduled Start') } 'wordt aangepakt in scheduledTasks en staat in de lijst niet aanraken'
        & $tamper 'optional die geen boolean is' { param($d) $d.services.disable[1] | Add-Member -NotePropertyName optional -NotePropertyValue 'ja' -Force } 'heeft een optional die geen true of false is'
        & $tamper 'een ontbrekende lijst in scheduledTasks' { param($d) $d.scheduledTasks.PSObject.Properties.Remove('keep') } 'mist keep'
        & $tamper 'een tijdelijk bestand zonder rise in de naam' { param($d) $d.cleanup.tempFilePatterns = @($d.cleanup.tempFilePatterns) + (New-DataItem '*.tmp') } 'moet rise bevatten'
        & $tamper 'een onbekende schemaVersion' { param($d) $d.schemaVersion = 2 } 'onbekende schemaVersion'
        & $tamper 'een ontbrekende sectie' { param($d) $d.PSObject.Properties.Remove('audit') } 'mist audit'
        & $tamper 'een hive buiten de systeemschijf' { param($d) $d.oneDrive.defaultUser.hive = '..\Windows\config\SAM' } 'geen pad relatief aan de systeemschijf'
        $newRight = { param([string] $Right, [string[]] $Principals) [pscustomobject]@{ right = $Right; principals = $Principals; reason = 'reden'; source = 'bron'; evidence = 'BRON' } }
        & $tamper 'een recht dat ook in niet aanraken staat' { param($d) $d.userRights.set = @($d.userRights.set) + (& $newRight 'SeNetworkLogonRight' @('*S-1-5-32-544')) } 'SeNetworkLogonRight wordt gezet in userRights\.set en staat in de lijst niet aanraken'
        & $tamper 'een recht dat twee keer staat' { param($d) $d.userRights.set = @($d.userRights.set) + (& $newRight 'SeShutdownPrivilege' @('*S-1-5-32-544')) } 'SeShutdownPrivilege staat dubbel in userRights\.set'
        & $tamper 'een naam in plaats van een SID' { param($d) $d.userRights.set = @($d.userRights.set) + (& $newRight 'SeBackupPrivilege' @('Administrators')) } 'geen SID met voorloop-sterretje is: Administrators'
        & $tamper 'een recht zonder accounts' { param($d) $d.userRights.set = @($d.userRights.set) + (& $newRight 'SeBackupPrivilege' @()) } 'SeBackupPrivilege heeft geen principals'
        & $tamper 'een ongeldig recht' { param($d) $d.userRights.set = @($d.userRights.set) + (& $newRight 'Afsluiten' @('*S-1-5-32-544')) } 'ongeldig recht: Afsluiten'
        & $tamper 'een lege lijst met rechten' { param($d) $d.userRights.set = @() } 'userRights\.set is leeg'
        & $tamper 'een ontbrekende sectie userRights' { param($d) $d.PSObject.Properties.Remove('userRights') } 'mist userRights'

        $path = New-TamperedData $case { param($d) $d.appx.remove[0].source = ''; $d.appx.remove[0].evidence = 'AANNAME' }
        $result = Invoke-Script -Script $lockdownScript -Parameters (Get-Parameters $case @{ Plan = $true; DataPath = $path } -ReadOnly)
        Assert-Equal '' $result.Error 'een AANNAME mag zonder bron'
        Assert-Equal 0 $world.Calls.Count 'niets gedaan'
    }

    Invoke-ImageTest -Name 'Script: alleen ASCII, geldige syntaxis van Windows PowerShell 5.1 en geen opdrachten die de VM of de build breken' -Action {
        $bytes = [System.IO.File]::ReadAllBytes($lockdownScript)
        foreach ($byte in $bytes) {
            if ($byte -gt 127) { throw 'Lockdown.ps1 bevat een teken buiten ASCII; Windows PowerShell 5.1 leest dat verkeerd.' }
        }
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($lockdownScript, [ref] $tokens, [ref] $errors)
        Assert-True ($errors.Count -eq 0) "syntaxisfout: $($errors | Select-Object -First 1)"
        foreach ($token in $tokens) {
            Assert-True ($token.Text -notin '??', '??=', '?.', '?[') "operator van PowerShell 7: $($token.Text)"
        }
        $sevenOnly = @($ast.FindAll({
                    param($node)
                    $name = $node.GetType().Name
                    return ($name -eq 'TernaryExpressionAst' -or $name -eq 'PipelineChainAst')
                }, $true))
        Assert-Equal 0 $sevenOnly.Count 'geen syntaxis van PowerShell 7'
        Assert-True ($null -ne $ast.ParamBlock) 'het script heeft een param-blok'
        $parameters = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) -join ','
        Assert-Equal 'Apply,Plan,Root,StagingRoot,DataPath,WindowsDirectory,TempDirectory,Provider' $parameters 'de parameters van het script'

        $forbidden = @(
            'Restart-Computer', 'Stop-Computer', 'Disable-PSRemoting', 'Set-WSManQuickConfig', 'Disable-WSManCredSSP', 'Invoke-Expression',
            'Set-ExecutionPolicy', 'Set-ItemProperty', 'New-ItemProperty', 'Remove-ItemProperty', 'Add-Type', 'shutdown', 'shutdown.exe',
            'auditpol', 'auditpol.exe', 'bcdedit', 'bcdedit.exe', 'sysprep', 'sysprep.exe', 'netsh', 'netsh.exe',
            'Set-NetFirewallProfile', 'Remove-NetFirewallRule', 'Set-AppLockerPolicy', 'wevtutil', 'wevtutil.exe', 'sc.exe', 'Clear-EventLog'
        )
        $commands = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
        foreach ($command in $commands) {
            $name = $command.GetCommandName()
            if ($null -ne $name) {
                Assert-True ($forbidden -notcontains $name) "Lockdown.ps1 roept $name aan"
            }
        }
        $comObjects = @($commands | Where-Object { $_.GetCommandName() -eq 'New-Object' -and $_.Extent.Text -match '-ComObject' })
        Assert-Equal 0 $comObjects.Count 'geen COM-objecten (de verbodslijst van applicatiecontrole weigert ze)'

        $protected = @('WinRM', 'RdAgent', 'RDAgentBootLoader', 'WindowsAzureGuestAgent', 'WindowsAzureTelemetryService', 'seclogon', 'AppIDSvc', 'TermService')
        $strings = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true))
        foreach ($string in $strings) {
            Assert-True ($protected -notcontains $string.Value) "het script noemt de dienst $($string.Value) als tekst; die hoort alleen in het gegevensbestand bij 'niet aanraken'"
        }

        # secedit is er alleen voor de gebruikersrechten: een keer als programma, alleen /export en /configure, met /areas user_rights.
        Assert-Equal 1 @($strings | Where-Object { $_.Value -ceq 'secedit.exe' }).Count 'secedit.exe staat een keer in het script'
        Assert-Equal 2 @($strings | Where-Object { $_.Value -ceq 'user_rights' }).Count '/areas user_rights staat bij /export en bij /configure'
        foreach ($other in '/overwrite', '/import', '/analyze', '/generaterollback', '/validate', 'securitypolicy', 'group_mgmt', 'regkeys', 'filestore') {
            Assert-Equal 0 @($strings | Where-Object { $_.Value -ceq $other }).Count "Lockdown.ps1 noemt $other niet: secedit raakt alleen de gebruikersrechten"
        }
    }
}
finally {
    Remove-TestWorkspace -Path $workspace
    Remove-Variable -Name LockdownWorld -Scope Global -ErrorAction SilentlyContinue
}

Write-TestSummary
