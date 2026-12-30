Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Deze test draait in Windows PowerShell 5.1, zoals op de build-VM. Prepare-Capture.ps1 draait hier in dit proces op een
# nagemaakte machine in een tijdelijke map: echte mappen en bestanden (Panther, Temp, de mappen van de VM-agent), maar nepdiensten,
# een nepregister, een nep-Taakplanner, een nep lokaal account en een nepsysprep (een tijdlijn op een nepklok). Er verandert niets
# aan deze machine, er wordt geen account gemaakt en er wordt geen sysprep gestart.

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$captureScript = Join-Path (Get-ImageRoot) 'build\vm\Prepare-Capture.ps1'
$workspace = New-TestWorkspace
$stateJson = '{"schemaVersion":1,"mode":"apply","dataSha256":"' + ('a' * 64) + '","steps":[{"name":"logs","changed":[],"unchanged":[],"absent":[],"skipped":[],"notes":[]},{"name":"remove-staging","changed":[],"unchanged":[],"absent":[],"skipped":[],"notes":[]}]}'
$targetState = 'IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE'
$accountName = 'rise-sysprep'
$fullAccount = $env:COMPUTERNAME + '\' + $accountName
$accountSid = 'S-1-5-21-1111111111-2222222222-3333333333-1001'
# De map van het profiel, opgebouwd tijdens de run: de hygienetoets weigert een vast pad onder Users in een bestand.
$profileFolder = Join-Path (Join-Path 'C:\' 'Users') $accountName

function Write-TestFile {
    param([string] $Path, [string] $Text = 'x', [int] $AgeSeconds = 0)
    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) { New-Item -ItemType Directory -Path $directory -Force | Out-Null }
    [IO.File]::WriteAllText($Path, $Text)
    if ($AgeSeconds -gt 0) { [IO.File]::SetLastWriteTimeUtc($Path, [DateTime]::UtcNow.AddSeconds(-1 * $AgeSeconds)) }
}

# Een gezonde machine vlak voor sysprep: lockdown klaar, niets openstaand, wel vuil om te wissen.
function New-Case {
    param([string] $Name)
    $directory = Join-Path $workspace $Name
    $case = [pscustomobject]@{
        Directory = $directory
        Root = (Join-Path $directory 'RISE')
        Staging = (Join-Path $directory 'RISE-build')
        Windows = (Join-Path $directory 'Windows')
        Packages = (Join-Path $directory 'Packages')
        AzureLogs = (Join-Path $directory 'WindowsAzure\Logs')
        UserTemp = (Join-Path $directory 'Temp')
    }
    $runCommand = Join-Path $case.Packages 'Plugins\Microsoft.CPlat.Core.RunCommandWindows\1.1.1'
    $hour = 3600
    Write-TestFile (Join-Path $case.Root 'state\lockdown.json') $stateJson
    Write-TestFile (Join-Path $case.Root 'state\build-vm.marker') 'RISE-BUILD-VM 1'
    Write-TestFile (Join-Path $case.Root 'bin\first-boot.ps1') 'script'
    New-Item -ItemType Directory -Path (Join-Path $case.Root 'logs') -Force | Out-Null
    Write-TestFile (Join-Path $case.Windows 'System32\Sysprep\sysprep.exe') 'nep'
    Write-TestFile (Join-Path $case.Windows 'System32\Sysprep\Panther\setuperr.log') 'oud' $hour
    Write-TestFile (Join-Path $case.Windows 'Panther\setupact.log') 'oud' $hour
    Write-TestFile (Join-Path $case.Windows 'Panther\unattend.xml') 'oud' $hour
    Write-TestFile (Join-Path $case.Windows 'Panther\Unattend\unattend.xml') 'oud' $hour
    Write-TestFile (Join-Path $case.Windows 'SoftwareDistribution\Download\a.cab') 'oud' $hour
    Write-TestFile (Join-Path $case.Windows 'SoftwareDistribution\Download\sub\b.cab') 'oud' $hour
    Write-TestFile (Join-Path $case.Windows 'Temp\a.tmp') 'oud'
    Write-TestFile (Join-Path $case.Windows 'Temp\sub\b.tmp') 'oud'
    Write-TestFile (Join-Path $case.Windows 'System32\config\systemprofile\AppData\Local\Temp\c.tmp') 'oud'
    Write-TestFile (Join-Path $case.UserTemp 'd.tmp') 'oud'
    Write-TestFile (Join-Path $runCommand 'Downloads\script-oud.ps1') 'oud' $hour
    Write-TestFile (Join-Path $runCommand 'Downloads\script-nu.ps1') 'nu'
    Write-TestFile (Join-Path $runCommand 'Status\0.status') 'status'
    Write-TestFile (Join-Path $runCommand 'RuntimeSettings\0.settings') 'instellingen'
    Write-TestFile (Join-Path $runCommand 'bin\handler.dll') 'dll'
    Write-TestFile (Join-Path $case.AzureLogs 'WaAppAgent.log') 'oud' $hour
    Write-TestFile (Join-Path $case.AzureLogs 'Plugins\Microsoft.CPlat.Core.RunCommandWindows\RunCommandExtension.log') 'oud' $hour
    Write-TestFile (Join-Path $case.Packages 'Plugins\Microsoft.CPlat.Core.RunCommandWindows\HandlerManifest.json') '{}'
    return $case
}

function New-World {
    param([hashtable] $Override = @{})
    $world = @{
        Elevated = $true
        Is64Bit = $true
        Services = @{ wuauserv = 'Running'; usosvc = 'Running'; WindowsAzureGuestAgent = 'Running'; RdAgent = 'Running' }
        StopFails = @()
        StopIgnored = @()
        Tasks = @{ 'RISE First Boot' = 'Ready' }
        TaskResults = @{}
        CbsRebootPending = $false
        CbsRebootInProgress = $false
        CbsPackagesPending = $false
        CbsPackageNames = @()
        WuKey = $false
        WuValues = @{}
        DiagReadThrows = @()
        Renames = $null
        TiWorker = $false
        TiWorkerBusySeconds = 0
        SysprepRunning = $false
        Volumes = @([pscustomobject]@{ Volume = 'C:'; ConversionStatus = 0 }, [pscustomobject]@{ Volume = 'D:'; ConversionStatus = 0 })
        VolumesThrow = $false
        CdromStart = 1
        ImageState = 'IMAGE_STATE_COMPLETE'
        Rights = @{ SeBatchLogonRight = @('*S-1-5-32-559', '*S-1-5-32-551', '*S-1-5-32-544') }
        RightsThrow = $false
        RightsThrowAfter = -1
        RightsCalls = 0
        StoreValue = $null
        StoreFails = $false
        StoreIgnored = $false
        WinHttpFails = $false
        Account = $null
        AccountCreateFails = $false
        AccountGroupFails = $false
        AccountRemoveFails = $false
        AccountRemoveIgnored = $false
        Profile = $null
        ProfileRemoveFailures = 0
        ProfilePath = $profileFolder
        CreatesProfile = $false
        ExtraAccounts = @()
        ExtraProfiles = @()
        OtherAccountAfterCleanup = $false
        ProfileFolderAfterStart = $false
        RiseListThrows = $false
        BreakStateOnCleanup = $false
        RdpHash = $null
        RdpRemoveFails = $false
        RdpRemoveIgnored = $false
        RegisterFails = $false
        RegisterIgnored = $false
        StartFails = $false
        StartIgnored = $false
        UnregisterFails = $false
        Outcome = 'ok'
        RunSeconds = 30
        RunLeft = 0
        EndSeconds = 0
        FinalResult = 0
        ProcessSeconds = 0
        ProcessLeft = 0
        ResultUnreadable = $false
        SetupErr = @()
        SetupAct = @()
        ThrowOnGetTask = $false
        BootTimeUnreadable = $false
        BootAgeSeconds = 3600
        MarkerWriteFails = $false
        MarkerWriteIgnored = $false
        MarkerRemoveFails = $false
        MarkerRemoveIgnored = $false
        MarkerReappears = $false
        StateFileAfterStart = $false
        LogFileAfterStart = $false
        MarkerTexts = (New-Object System.Collections.ArrayList)
        CreatePasswords = (New-Object System.Collections.ArrayList)
        RegisterPasswords = (New-Object System.Collections.ArrayList)
        RegisterLogonTypes = (New-Object System.Collections.ArrayList)
        Registered = @{}
        Calls = (New-Object System.Collections.ArrayList)
        Processes = @()
        Sessions = @()
        ProcessesThrow = $false
        OwnerThrows = $false
        ThreadsThrow = $false
        SessionsThrow = $false
        StatusWriteFails = $false
        PantherAtStart = @{}
        LabLogAtStart = @()
        Events = @{}
        EventLogs = @{}
        EventsThrow = @()
        TaskInfos = @()
        TaskInfosThrow = $false
        QueuedForever = $false
        FailResult = 1
        LastLogonType = ''
        LastRegisterAccount = ''
        TaskDetailThrows = $false
        SchtasksLines = $null
        AccountFlags = @{}
        BuiltinAdmin = $null
        BuiltinPasswords = (New-Object System.Collections.ArrayList)
        BuiltinSetFails = $false
        GroupMembers = @('TESTPC\Administrator')
        GroupMembersThrow = $false
        SidNames = @{ 'S-1-5-32-544' = 'BUILTIN\Administrators'; 'S-1-5-32-551' = 'BUILTIN\Backup Operators'; 'S-1-5-32-559' = 'BUILTIN\Performance Log Users'; 'S-1-1-0' = 'Everyone'; 'S-1-5-11' = 'NT AUTHORITY\Authenticated Users' }
        SecurityLogons = @()
        SecurityThrows = $false
        SecurityCalls = (New-Object System.Collections.ArrayList)
        Audit = @{ Success = $true; Failure = $true; Text = 'Success and Failure' }
        AuditThrows = $false
        AuditSetFails = $false
        EventLogSetFails = $false
        DeviceGuard = $null
        DeviceGuardThrows = $false
        RegistryValues = @{}
        Started = $null
        StartedClosed = $false
        StartProcessFails = $false
        StartProcessInvisible = $false
        NativeThrows = $false
        NativePrepared = 0
        StartPasswords = (New-Object System.Collections.ArrayList)
        StartNotes = @('LogonUser BATCH gelukt in 5 ms', 'token: verhoogd ja (type Full), integriteit High (12288)', 'profiel geladen (LoadUserProfile)', 'poging 1 (CreateProcessAsUser met lpDesktop leeg): proces 4242 gestart', 'poging 1: het proces draait na 3 s nog')
        CloseNotes = @('profiel ontladen (UnloadUserProfile)')
        ProbeResults = $null
        ProbeThrows = $false
        ProbeCalls = (New-Object System.Collections.ArrayList)
        ProbeCountAtRegister = -1
        ProbeCountAtStart = -1
        StopSysprepStops = $true
        StopSysprepCode = 0
        StatusLines = (New-Object System.Collections.ArrayList)
        Removed = (New-Object System.Collections.ArrayList)
        WrittenFiles = @{}
        EventCalls = (New-Object System.Collections.ArrayList)
        LockPath = $null
        Lock = $null
        Sleeps = 0
        Now = [DateTimeOffset]::Parse('2026-12-22T12:00:00+01:00')
    }
    foreach ($key in $Override.Keys) { $world[$key] = $Override[$key] }
    # Het moment van opstarten: standaard een uur geleden. BootAgeSeconds zegt hoe lang de VM draait op het begin van de run.
    if (-not $world.ContainsKey('BootTime')) { $world['BootTime'] = $world.Now.AddSeconds(-1 * [double] $world.BootAgeSeconds) }
    # TiWorker.exe draait nog TiWorkerBusySeconds seconden (nepklok) na het begin van de run, behalve als TiWorker waar is: dan altijd.
    if (-not $world.ContainsKey('TiWorkerUntil')) { $world['TiWorkerUntil'] = $world.Now.AddSeconds([double] $world.TiWorkerBusySeconds) }
    return $world
}

# De nepmachine. Calls bevat alleen wat de machine verandert, in de volgorde waarin het gebeurt; wat alleen leest staat er niet
# in. Sleep zet de nepklok vooruit en laat de nepsysprep verder lopen. Outcome: ok (ImageState bereikt na RunSeconds en de taak
# eindigt EndSeconds later met FinalResult), fail (de taak eindigt zonder ImageState en schrijft setuperr.log), hang (de taak
# blijft draaien) of still-running (ImageState is bereikt maar de taak blijft draaien).
function New-Provider {
    param($World, $Case)
    $w = $World
    $c = $Case
    $targetImageState = 'IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE'
    $p = @{}
    $p['IsElevated'] = { return [bool] $w.Elevated }.GetNewClosure()
    $p['Is64BitProcess'] = { return [bool] $w.Is64Bit }.GetNewClosure()
    $p['GetService'] = {
        param($Name)
        if (-not $w.Services.ContainsKey($Name)) { return [pscustomobject]@{ Exists = $false; Status = ''; StartType = '' } }
        return [pscustomobject]@{ Exists = $true; Status = $w.Services[$Name]; StartType = 'Manual' }
    }.GetNewClosure()
    $p['StopService'] = {
        param($Name)
        [void] $w.Calls.Add('StopService ' + $Name)
        if ($w.StopFails -contains $Name) { throw 'stoppen mislukt' }
        if ($w.StopIgnored -notcontains $Name) { $w.Services[$Name] = 'Stopped' }
    }.GetNewClosure()
    $p['ProcessRunning'] = {
        param($Name)
        if ($Name -eq 'TiWorker') { return ([bool] $w.TiWorker -or $w.TiWorkerUntil -gt $w.Now) }
        if ($Name -eq 'sysprep') { return [bool] $w.SysprepRunning }
        return $false
    }.GetNewClosure()
    $p['GetTask'] = {
        param($Name)
        if ($w.ThrowOnGetTask -and $w.CreatePasswords.Count -gt 0) { throw ('onverwacht: ' + $w.CreatePasswords[0]) }
        if (-not $w.Tasks.ContainsKey($Name)) { return $null }
        $result = [int64] 0
        if ($w.TaskResults.ContainsKey($Name)) { $result = [int64] $w.TaskResults[$Name] }
        if ($w.ResultUnreadable -and $Name -eq 'RISE Sysprep' -and $w.Tasks[$Name] -eq 'Ready' -and $w.ImageState -eq $targetImageState) { $result = $null }
        return [pscustomobject]@{ State = $w.Tasks[$Name]; LastTaskResult = $result }
    }.GetNewClosure()
    $p['RegisterTask'] = {
        param($Name, $Xml, $Account, $Password, $LogonType)
        [void] $w.Calls.Add('RegisterTask ' + $Name + ' ' + $Account)
        $w.ProbeCountAtRegister = $w.ProbeCalls.Count
        [void] $w.RegisterPasswords.Add($Password)
        [void] $w.RegisterLogonTypes.Add($LogonType)
        if ($w.RegisterFails) { throw 'registreren mislukt' }
        $w.LastLogonType = $LogonType
        $w.LastRegisterAccount = $Account
        if (-not $w.RegisterIgnored) { $w.Tasks[$Name] = 'Ready'; $w.TaskResults[$Name] = 267011 }
        $w.Registered[$Name] = $Xml
    }.GetNewClosure()
    $p['StartTask'] = {
        param($Name)
        [void] $w.Calls.Add('StartTask ' + $Name)
        if ($w.StartFails) { throw 'starten mislukt' }
        if ($w.StartIgnored) { return }
        $w.Tasks[$Name] = 'Running'
        # De Taakplanner houdt de taak vast zonder iets te starten (de control-run op een kale VM): Queued met resultaat 0, nooit een proces.
        if ($w.QueuedForever) { $w.Tasks[$Name] = 'Queued'; $w.TaskResults[$Name] = 0 }
        $w.RunLeft = $w.RunSeconds
        if ($w.ProcessSeconds -gt 0) { $w.SysprepRunning = $true; $w.ProcessLeft = $w.RunSeconds + $w.ProcessSeconds }
        if ($w.CreatesProfile) { $w.Profile = [pscustomobject]@{ LocalPath = $w.ProfilePath; Loaded = $true } }
        if ($w.ProfileFolderAfterStart) { $w.ExtraProfiles = @($w.ExtraProfiles) + @($w.ProfilePath) }
        if ($w.MarkerReappears) { [System.IO.File]::WriteAllText((Join-Path (Join-Path $c.Root 'state') 'build-vm.marker'), 'terug') }
        if ($w.StateFileAfterStart) { [System.IO.File]::WriteAllText((Join-Path (Join-Path $c.Root 'state') 'first-boot.json'), '{}') }
        if ($w.LogFileAfterStart) { [void] [System.IO.Directory]::CreateDirectory((Join-Path $c.Root 'logs')); [System.IO.File]::WriteAllText((Join-Path (Join-Path $c.Root 'logs') 'first-boot.log'), 'x') }
        foreach ($name in @($w.PantherAtStart.Keys)) {
            $directory = Join-Path $c.Windows 'System32\Sysprep\Panther'
            [void] [System.IO.Directory]::CreateDirectory($directory)
            [System.IO.File]::WriteAllText((Join-Path $directory $name), [string] $w.PantherAtStart[$name])
        }
        if (@($w.LabLogAtStart).Count -gt 0) {
            $temp = Join-Path $c.Windows 'Temp'
            [void] [System.IO.Directory]::CreateDirectory($temp)
            [System.IO.File]::WriteAllText((Join-Path $temp 'rise-sysprep-lab.log'), ((@($w.LabLogAtStart) -join "`r`n") + "`r`n"))
        }
    }.GetNewClosure()
    $p['StopTask'] = {
        param($Name)
        [void] $w.Calls.Add('StopTask ' + $Name)
        $w.Tasks[$Name] = 'Ready'
    }.GetNewClosure()
    $p['UnregisterTask'] = {
        param($Name)
        [void] $w.Calls.Add('UnregisterTask ' + $Name)
        if ($w.UnregisterFails) { throw 'verwijderen mislukt' }
        $w.Tasks.Remove($Name)
        if ($w.BreakStateOnCleanup) { $w.ImageState = 'IMAGE_STATE_UNDEPLOYABLE' }
    }.GetNewClosure()
    $p['RegistryKeyExists'] = {
        param($Path)
        if ($Path -like '*Component Based Servicing\RebootPending') { return [bool] $w.CbsRebootPending }
        if ($Path -like '*Component Based Servicing\RebootInProgress') { return [bool] $w.CbsRebootInProgress }
        if ($Path -like '*Component Based Servicing\PackagesPending') { return [bool] $w.CbsPackagesPending }
        if ($Path -like '*Auto Update\RebootRequired') { return [bool] $w.WuKey }
        return $false
    }.GetNewClosure()
    $p['GetRegistryValue'] = {
        param($Key, $Name)
        if ($w.RegistryValues.ContainsKey($Key + '|' + $Name)) { return $w.RegistryValues[$Key + '|' + $Name] }
        if ($Key -like '*Auto Update\RebootRequired') {
            if ($w.WuValues.ContainsKey($Name)) { return $w.WuValues[$Name] }
            return $null
        }
        if ($Name -eq 'AutoDownload') { return $w.StoreValue }
        if ($Name -eq 'Start') { return $w.CdromStart }
        if ($Name -eq 'SSLCertificateSHA1Hash') { return $w.RdpHash }
        if ($Name -eq 'PendingFileRenameOperations') {
            if ($null -ne $w.Renames) { return , $w.Renames }
            return $null
        }
        return $null
    }.GetNewClosure()
    $p['GetRegistrySubKeyNames'] = {
        param($Path)
        if ($w.DiagReadThrows -contains 'subkeys') { throw 'sleutel onleesbaar' }
        if ($Path -like '*Component Based Servicing\PackagesPending') { return , @($w.CbsPackageNames) }
        return , @()
    }.GetNewClosure()
    $p['GetRegistryValueNames'] = {
        param($Path)
        if ($w.DiagReadThrows -contains 'valuenames') { throw 'sleutel onleesbaar' }
        if ($Path -like '*Auto Update\RebootRequired') { return , @($w.WuValues.Keys | Sort-Object) }
        return , @()
    }.GetNewClosure()
    $p['SetRegistryValue'] = {
        param($Key, $Name, $Value)
        [void] $w.Calls.Add('SetRegistryValue ' + $Name + '=' + $Value)
        if ($w.StoreFails) { throw 'schrijven mislukt' }
        if (-not $w.StoreIgnored) { $w.StoreValue = $Value }
    }.GetNewClosure()
    $p['RemoveRegistryValue'] = {
        param($Key, $Name)
        [void] $w.Calls.Add('RemoveRegistryValue ' + $Name)
        if ($w.RdpRemoveFails) { throw 'verwijderen mislukt' }
        if (-not $w.RdpRemoveIgnored) { $w.RdpHash = $null }
    }.GetNewClosure()
    $p['GetImageState'] = { return [string] $w.ImageState }.GetNewClosure()
    $p['MarkerExists'] = { param($Path) return ([System.IO.File]::Exists($Path) -or [System.IO.Directory]::Exists($Path)) }
    $p['WriteMarker'] = {
        param($Path, $Text)
        [void] $w.Calls.Add('WriteMarker')
        [void] $w.MarkerTexts.Add($Text)
        if ($w.MarkerWriteFails) { throw 'schrijven mislukt' }
        if (-not $w.MarkerWriteIgnored) { [System.IO.File]::WriteAllText($Path, $Text) }
    }.GetNewClosure()
    $p['RemoveMarker'] = {
        param($Path)
        [void] $w.Calls.Add('RemoveMarker')
        if ($w.MarkerRemoveFails) { throw 'verwijderen mislukt' }
        if (-not $w.MarkerRemoveIgnored -and [System.IO.File]::Exists($Path)) { [System.IO.File]::Delete($Path) }
    }.GetNewClosure()
    $p['GetBootTime'] = {
        if ($w.BootTimeUnreadable) { throw 'WMI kapot' }
        return $w.BootTime
    }.GetNewClosure()
    $p['GetEncryptedVolumes'] = {
        if ($w.VolumesThrow) { throw 'WMI kapot' }
        return , @($w.Volumes)
    }.GetNewClosure()
    $p['GetUserRights'] = {
        $w.RightsCalls = $w.RightsCalls + 1
        if ($w.RightsThrow -or ($w.RightsThrowAfter -ge 0 -and $w.RightsCalls -gt $w.RightsThrowAfter)) { throw 'secedit kapot' }
        return $w.Rights
    }.GetNewClosure()
    $p['ResetWinHttpProxy'] = {
        [void] $w.Calls.Add('ResetWinHttpProxy')
        if ($w.WinHttpFails) { throw 'netsh mislukt' }
    }.GetNewClosure()
    $p['GetAccount'] = {
        param($Name)
        if ($null -ne $w.BuiltinAdmin -and $Name -eq $w.BuiltinAdmin.Name) { return [pscustomobject]@{ Name = [string] $w.BuiltinAdmin.Name; Sid = [string] $w.BuiltinAdmin.Sid } }
        if ($null -eq $w.Account) { return $null }
        return [pscustomobject]@{ Name = $w.Account.Name; Sid = $w.Account.Sid }
    }.GetNewClosure()
    $p['CreateAccount'] = {
        param($Name, $Password)
        [void] $w.Calls.Add('CreateAccount ' + $Name)
        [void] $w.CreatePasswords.Add($Password)
        if ($w.AccountCreateFails) { throw 'maken mislukt' }
        $w.Account = @{ Name = $Name; Sid = 'S-1-5-21-1111111111-2222222222-3333333333-1001' }
        if ($w.AccountGroupFails) { throw 'lid maken van Administrators mislukt' }
    }.GetNewClosure()
    $p['RemoveAccount'] = {
        param($Name)
        [void] $w.Calls.Add('RemoveAccount ' + $Name)
        if ($w.AccountRemoveFails) { throw 'verwijderen mislukt' }
        if (-not $w.AccountRemoveIgnored) { $w.Account = $null }
        if ($w.OtherAccountAfterCleanup) { $w.ExtraAccounts = @('rise-student') }
    }.GetNewClosure()
    $p['GetProfile'] = { param($Sid) return $w.Profile }.GetNewClosure()
    $p['RemoveProfile'] = {
        param($Sid)
        [void] $w.Calls.Add('RemoveProfile ' + $Sid)
        if ($w.ProfileRemoveFailures -gt 0) { $w.ProfileRemoveFailures = $w.ProfileRemoveFailures - 1; throw 'profiel is in gebruik' }
        $w.Profile = $null
    }.GetNewClosure()
    $p['GetRiseAccounts'] = {
        if ($w.RiseListThrows) { throw 'lijst kapot' }
        $names = New-Object System.Collections.Generic.List[string]
        if ($null -ne $w.Account) { [void] $names.Add([string] $w.Account.Name) }
        foreach ($name in @($w.ExtraAccounts)) { [void] $names.Add([string] $name) }
        return , $names.ToArray()
    }.GetNewClosure()
    $p['GetRiseProfileLeftovers'] = {
        if ($w.RiseListThrows) { throw 'lijst kapot' }
        $paths = New-Object System.Collections.Generic.List[string]
        if ($null -ne $w.Profile) { [void] $paths.Add([string] $w.Profile.LocalPath) }
        foreach ($path in @($w.ExtraProfiles)) { [void] $paths.Add([string] $path) }
        # Zoals de echte provider: alleen profielen en mappen die met rise- beginnen (het profiel van het ingebouwde beheerdersaccount telt niet).
        return , @($paths.ToArray() | Where-Object { ([System.IO.Path]::GetFileName(([string] $_).TrimEnd('\'))) -like 'rise-*' })
    }.GetNewClosure()
    $p['Sleep'] = {
        param($Seconds)
        $w.Sleeps = $w.Sleeps + 1
        $w.Now = $w.Now.AddSeconds([double] $Seconds)
        # Een logboek dat sysprep exclusief vasthoudt (delen niet toegestaan): de eerste keer dat de klok loopt.
        if ($null -ne $w.LockPath -and $null -eq $w.Lock) {
            $w.Lock = New-Object System.IO.FileStream($w.LockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        }
        $name = 'RISE Sysprep'
        $taskRunning = ($w.Tasks.ContainsKey($name) -and $w.Tasks[$name] -eq 'Running')
        $procRunning = ($null -ne $w.Started -and -not $w.Started.Exited)
        if ($w.Outcome -ne 'hang' -and ($taskRunning -or $procRunning)) {
            $w.RunLeft = $w.RunLeft - $Seconds
            if ($w.Outcome -eq 'fail') {
                if ($w.RunLeft -le 0) {
                    if ($taskRunning) { $w.Tasks[$name] = 'Ready'; $w.TaskResults[$name] = $w.FailResult }
                    if ($procRunning) { $w.Started.Exited = $true; $w.Started.Code = $w.FailResult; $w.SysprepRunning = $false }
                    $directory = Join-Path $c.Windows 'System32\Sysprep\Panther'
                    [void] [System.IO.Directory]::CreateDirectory($directory)
                    [System.IO.File]::WriteAllText((Join-Path $directory 'setuperr.log'), (@($w.SetupErr) -join "`r`n"))
                    [System.IO.File]::WriteAllText((Join-Path $directory 'setupact.log'), (@($w.SetupAct) -join "`r`n"))
                }
            }
            else {
                if ($w.RunLeft -le 0) { $w.ImageState = $targetImageState }
                if ($w.Outcome -ne 'still-running' -and $w.RunLeft -le (-1 * $w.EndSeconds)) {
                    if ($taskRunning) { $w.Tasks[$name] = 'Ready'; $w.TaskResults[$name] = $w.FinalResult }
                    if ($procRunning) { $w.Started.Exited = $true; $w.Started.Code = $w.FinalResult; $w.SysprepRunning = $false }
                }
            }
        }
        if ($w.SysprepRunning) {
            $w.ProcessLeft = $w.ProcessLeft - $Seconds
            if ($w.ProcessLeft -le 0) { $w.SysprepRunning = $false }
        }
    }.GetNewClosure()
    $p['Now'] = { return $w.Now }.GetNewClosure()

    # De waarneming (statusbestand, processen, sessies, gebeurtenissen). Het statusbestand en het meetscript worden echt geschreven in de nepmap en in de wereld
    # bijgehouden; wat het alleen leest, staat niet in Calls.
    $p['AppendStatusLine'] = {
        param($Path, $Text)
        if ($w.StatusWriteFails) { throw 'schrijven mislukt' }
        [void] $w.StatusLines.Add($Text)
        [System.IO.File]::AppendAllText($Path, $Text + "`r`n")
    }.GetNewClosure()
    $p['RemoveFile'] = {
        param($Path)
        [void] $w.Removed.Add($Path)
        if ([System.IO.File]::Exists($Path)) { [System.IO.File]::Delete($Path) }
    }.GetNewClosure()
    $p['WriteTextFile'] = {
        param($Path, $Text)
        $w.WrittenFiles[$Path] = $Text
        [System.IO.File]::WriteAllText($Path, $Text)
    }.GetNewClosure()
    $p['GetProcesses'] = {
        if ($w.ProcessesThrow) { throw 'WMI kapot' }
        $list = New-Object System.Collections.Generic.List[object]
        if ($w.SysprepRunning) {
            [void] $list.Add([pscustomobject]@{ Name = 'sysprep'; ProcessId = 4242; ParentProcessId = 1000; SessionId = 0; ThreadCount = 14; StartTime = $w.Now.DateTime.AddSeconds(-30); CpuSeconds = 12.5; WorkingSetMB = 31 })
        }
        foreach ($item in @($w.Processes)) { [void] $list.Add($item) }
        return , $list.ToArray()
    }.GetNewClosure()
    $p['GetProcessOwner'] = {
        param($ProcessId)
        if ($w.OwnerThrows) { throw 'toegang geweigerd' }
        if ($ProcessId -eq 4242) { return 'NT AUTHORITY\SYSTEM' }
        return 'TESTPC\rise-sysprep'
    }.GetNewClosure()
    $p['GetThreadStates'] = {
        param($ProcessId)
        if ($w.ThreadsThrow) { throw 'toegang geweigerd' }
        return , @('Wait:UserRequest', 'Wait:UserRequest', 'Wait:Executive', 'Running')
    }.GetNewClosure()
    $p['GetLogonSessions'] = {
        if ($w.SessionsThrow) { throw 'WMI kapot' }
        return , @($w.Sessions)
    }.GetNewClosure()
    $p['GetEvents'] = {
        param($LogNames, $Max, $Levels, $SinceUtc)
        $key = (@($LogNames) -join '+')
        [void] $w.EventCalls.Add([pscustomobject]@{ Key = $key; Max = $Max; Levels = $Levels; SinceUtc = $SinceUtc })
        if ($w.EventsThrow -contains $key) { throw 'logboek kapot' }
        if ($w.Events.ContainsKey($key)) { return , @($w.Events[$key]) }
        return , @()
    }.GetNewClosure()
    $p['FindEventLog'] = {
        param($Pattern)
        if ($w.EventLogs.ContainsKey($Pattern)) { return $w.EventLogs[$Pattern] }
        return $null
    }.GetNewClosure()
    $p['GetTaskInfos'] = {
        param($Pattern)
        if ($w.TaskInfosThrow) { throw 'Taakplanner kapot' }
        return , @($w.TaskInfos)
    }.GetNewClosure()
    $p['StopSysprepProcesses'] = {
        [void] $w.Calls.Add('StopSysprepProcesses')
        if ($w.StopSysprepStops) { $w.SysprepRunning = $false; $w.ProcessLeft = 0 }
        return [int] $w.StopSysprepCode
    }.GetNewClosure()

    # De aanmelding: de taak, de accounts, de rechten, de controle op aanmelden, Security, Device Guard, en de providers van de nieuwe strategieen.
    $p['GetTaskDetail'] = {
        param($Name)
        if ($w.TaskDetailThrows) { throw 'Taakplanner kapot' }
        if (-not $w.Tasks.ContainsKey($Name)) { return $null }
        return [pscustomobject]@{ LogonType = [string] $w.LastLogonType; RunLevel = 'Highest'; UserId = [string] $w.LastRegisterAccount; IdleSettings = 'PT10M/PT1H/stop True/restart False'; Priority = '5'; MultipleInstances = 'IgnoreNew' }
    }.GetNewClosure()
    $p['GetSchtasksLines'] = {
        param($Name)
        if ($null -ne $w.SchtasksLines) { return , @($w.SchtasksLines) }
        $state = 'Ready'
        if ($w.Tasks.ContainsKey($Name)) { $state = [string] $w.Tasks[$Name] }
        $result = 267011
        if ($w.TaskResults.ContainsKey($Name)) { $result = [int64] $w.TaskResults[$Name] }
        return , @(
            'HostName:                             TESTPC',
            ('TaskName:                             \' + $Name),
            'Next Run Time:                        N/A',
            ('Status:                               ' + $state),
            'Logon Mode:                           Interactive/Background',
            'Last Run Time:                        11/30/1999 12:00:00 AM',
            ('Last Result:                          ' + $result),
            'Author:                               TESTPC\beheerder',
            'Task To Run:                          C:\Windows\System32\Sysprep\sysprep.exe /oobe /generalize /quiet /quit',
            'Scheduled Task State:                 Enabled',
            ('Run As User:                          ' + $w.LastRegisterAccount),
            'Schedule:                             Scheduling data is not available in this format.',
            'Schedule Type:                        On demand only')
    }.GetNewClosure()
    $p['GetAccountFlags'] = {
        param($Name)
        if ($w.AccountFlags.ContainsKey($Name)) { return $w.AccountFlags[$Name] }
        if ($null -ne $w.Account -and $Name -eq $w.Account.Name) {
            return [pscustomobject]@{ Name = $Name; Enabled = $true; PasswordExpires = $null; PasswordRequired = $true; UserMayChangePassword = $false; AccountExpires = $null; PasswordLastSet = [DateTime]::Parse('2026-12-22T11:59:00') }
        }
        if ($null -ne $w.BuiltinAdmin -and $Name -eq $w.BuiltinAdmin.Name) {
            return [pscustomobject]@{ Name = $Name; Enabled = [bool] $w.BuiltinAdmin.Enabled; PasswordExpires = [DateTime]::Parse('2027-02-01T10:00:00'); PasswordRequired = $true; UserMayChangePassword = $true; AccountExpires = $null; PasswordLastSet = [DateTime]::Parse('2026-12-01T09:30:00') }
        }
        return $null
    }.GetNewClosure()
    $p['GetBuiltinAdmin'] = {
        if ($null -eq $w.BuiltinAdmin) { return $null }
        return [pscustomobject]@{ Name = [string] $w.BuiltinAdmin.Name; Sid = [string] $w.BuiltinAdmin.Sid; Enabled = [bool] $w.BuiltinAdmin.Enabled }
    }.GetNewClosure()
    $p['SetAccountPassword'] = {
        param($Name, $Password)
        [void] $w.Calls.Add('SetAccountPassword ' + $Name)
        [void] $w.BuiltinPasswords.Add($Password)
        if ($w.BuiltinSetFails) { throw 'wachtwoord zetten mislukt' }
    }.GetNewClosure()
    $p['EnableAccount'] = {
        param($Name)
        [void] $w.Calls.Add('EnableAccount ' + $Name)
        $w.BuiltinAdmin.Enabled = $true
    }.GetNewClosure()
    $p['GetGroupMembers'] = {
        param($GroupSid)
        if ($w.GroupMembersThrow) { throw 'net kapot' }
        return , @($w.GroupMembers)
    }.GetNewClosure()
    $p['ConvertSidToName'] = {
        param($Sid)
        if ($w.SidNames.ContainsKey($Sid)) { return $w.SidNames[$Sid] }
        return $null
    }.GetNewClosure()
    $p['GetSecurityLogons'] = {
        param($Users, $SinceUtc, $Max)
        [void] $w.SecurityCalls.Add([pscustomobject]@{ Users = @($Users); SinceUtc = $SinceUtc; Max = $Max })
        if ($w.SecurityThrows) { throw 'Security-logboek kapot' }
        $found = @($w.SecurityLogons | Where-Object { @($Users) -contains $_.User })
        return , @($found | Select-Object -First $Max)
    }.GetNewClosure()
    $p['GetAuditLogon'] = {
        if ($w.AuditThrows) { throw 'auditpol kapot' }
        if ($null -eq $w.Audit) { return $null }
        return [pscustomobject]@{ Success = $w.Audit.Success; Failure = $w.Audit.Failure; Text = [string] $w.Audit.Text }
    }.GetNewClosure()
    $p['SetAuditLogon'] = {
        param($Success, $Failure)
        [void] $w.Calls.Add('SetAuditLogon ' + $Success + ' ' + $Failure)
        if ($w.AuditSetFails) { throw 'auditpol /set mislukt' }
        $text = 'No Auditing'
        if ($Success -and $Failure) { $text = 'Success and Failure' } elseif ($Success) { $text = 'Success' } elseif ($Failure) { $text = 'Failure' }
        $w.Audit = @{ Success = [bool] $Success; Failure = [bool] $Failure; Text = $text }
    }.GetNewClosure()
    $p['SetEventLogEnabled'] = {
        param($Name, $Enabled)
        [void] $w.Calls.Add('SetEventLogEnabled ' + $Name + ' ' + $Enabled)
        if ($w.EventLogSetFails) { throw 'wevtutil mislukt' }
        foreach ($entry in @($w.EventLogs.Values)) { foreach ($log in @($entry)) { if ($log.Name -eq $Name) { $log.Enabled = [bool] $Enabled } } }
    }.GetNewClosure()
    $p['GetDeviceGuard'] = {
        if ($w.DeviceGuardThrows) { throw 'WMI kapot' }
        return $w.DeviceGuard
    }.GetNewClosure()
    $p['PrepareNative'] = {
        $w.NativePrepared = $w.NativePrepared + 1
        if ($w.NativeThrows) { throw (New-Object System.InvalidOperationException('de native hulpklasse is niet te compileren met Add-Type: Add-Type is geblokkeerd (nep)')) }
    }.GetNewClosure()
    $p['StartProcessAs'] = {
        param($FilePath, $Arguments, $UserName, $Secret, $WorkingDirectory)
        [void] $w.Calls.Add('StartProcessAs ' + $UserName)
        $w.ProbeCountAtStart = $w.ProbeCalls.Count
        [void] $w.StartPasswords.Add($Secret)
        if ($w.StartProcessFails) {
            # Een fout zoals LogonUser of CreateProcessAsUser die geeft: een Win32Exception met de foutcode (1385: het gevraagde aanmeldtype is niet toegekend), ook met het geheim erin.
            $w.StartNotes = @('LogonUser BATCH mislukte: 1385 (0x569) na 8 ms: Logon failure: the user has not been granted the requested logon type at this machine', 'LogonUser INTERACTIVE mislukte: 1385 (0x569) na 7 ms: Logon failure: the user has not been granted the requested logon type at this machine')
            $inner = New-Object System.ComponentModel.Win32Exception(1385, ('LogonUser mislukte voor BATCH en INTERACTIVE: Logon failure: the user has not been granted the requested logon type at this machine ' + $Secret))
            throw (New-Object System.InvalidOperationException('de aanmelding mislukte', $inner))
        }
        $w.Started = @{ Id = 4242; Exited = $false; Code = 0; FilePath = $FilePath; Arguments = $Arguments; UserName = $UserName; WorkingDirectory = $WorkingDirectory }
        $w.RunLeft = $w.RunSeconds
        if ($w.CreatesProfile) { $w.Profile = [pscustomobject]@{ LocalPath = $w.ProfilePath; Loaded = $true } }
        if (-not $w.StartProcessInvisible) { $w.SysprepRunning = $true; $w.ProcessLeft = 999999 }
        return 4242
    }.GetNewClosure()
    $p['GetStartNotes'] = { return , @($w.StartNotes) }.GetNewClosure()
    $p['CloseStartedProcess'] = {
        [void] $w.Calls.Add('CloseStartedProcess')
        $w.StartedClosed = $true
        # Het profiel dat het proces laadde, wordt bij het sluiten ontladen: daarna is het te verwijderen.
        if ($null -ne $w.Profile) { $w.Profile.Loaded = $false }
        return , @($w.CloseNotes)
    }.GetNewClosure()
    $p['LogonProbe'] = {
        param($UserName, $Secret)
        [void] $w.ProbeCalls.Add([pscustomobject]@{ UserName = $UserName; Secret = $Secret })
        if ($w.ProbeThrows) { throw 'Add-Type is geblokkeerd (nep)' }
        if ($null -ne $w.ProbeResults) { return , @($w.ProbeResults) }
        return , @(
            [pscustomobject]@{ Type = 'BATCH'; Ok = $true; Error = 0; Ms = 12; Text = '' },
            [pscustomobject]@{ Type = 'INTERACTIVE'; Ok = $true; Error = 0; Ms = 9; Text = '' },
            [pscustomobject]@{ Type = 'NETWORK'; Ok = $true; Error = 0; Ms = 8; Text = '' })
    }.GetNewClosure()
    $p['GetStartedProcess'] = {
        if ($null -eq $w.Started) { return $null }
        # Een code die $null is, is een afsluitcode die Windows niet geeft.
        $code = $null
        if ($null -ne $w.Started.Code) { $code = [int64] $w.Started.Code }
        return [pscustomobject]@{ ProcessId = 4242; HasExited = [bool] $w.Started.Exited; ExitCode = $code }
    }.GetNewClosure()
    return $p
}

function Invoke-Capture {
    param($Case, $World, [switch] $Apply, [hashtable] $Extra = @{}, [string] $Script = $captureScript)
    $arguments = @{
        Root = $Case.Root
        StagingRoot = $Case.Staging
        WindowsDirectory = $Case.Windows
        PackagesRoot = $Case.Packages
        TempDirectory = @((Join-Path $Case.Windows 'Temp'), (Join-Path $Case.Windows 'System32\config\systemprofile\AppData\Local\Temp'), $Case.UserTemp)
        Providers = (New-Provider -World $World -Case $Case)
    }
    if ($Apply) { $arguments['Apply'] = $true }
    foreach ($key in $Extra.Keys) { $arguments[$key] = $Extra[$key] }
    $global:LASTEXITCODE = $null
    $lines = @(& $Script @arguments | ForEach-Object { [string] $_ })
    return [pscustomobject]@{ Lines = $lines; Last = $lines[$lines.Count - 1]; Exit = $global:LASTEXITCODE; Text = ($lines -join "`n") }
}

# Alleen bestanden tellen mee met hun tijdstip: het tijdstip van een map volgt bij NTFS pas later in de lijst van de bovenliggende map.
function Get-Tree {
    param([string] $Path)
    $base = $Path.TrimEnd('\') + '\'
    $entries = @(Get-ChildItem -LiteralPath $Path -Recurse -Force | ForEach-Object {
            $kind = 'd'
            $length = 0
            $ticks = 0
            if (-not $_.PSIsContainer) { $kind = 'f'; $length = $_.Length; $ticks = $_.LastWriteTimeUtc.Ticks }
            $_.FullName.Substring($base.Length) + '|' + $kind + '|' + $length + '|' + $ticks
        })
    return ($entries | Sort-Object) -join "`n"
}

# Vergelijkt de boom met de momentopname van daarvoor en toont bij een verschil alleen de afwijkende regels.
function Assert-TreeUnchanged {
    param([string] $Before, [string] $Path, [string] $Message)
    $after = Get-Tree $Path
    if ($Before -ceq $after) { return }
    $differences = @(Compare-Object -ReferenceObject @($Before -split "`n") -DifferenceObject @($after -split "`n") | Select-Object -First 8 | ForEach-Object { $_.SideIndicator + ' ' + $_.InputObject })
    Assert-True $false ($Message + ': de boom is veranderd: ' + ($differences -join ' ; '))
}

function Get-Calls {
    param($World, [string] $Pattern)
    return @($World.Calls | Where-Object { $_ -like $Pattern })
}

function Get-OutputBytes {
    param($Run)
    $bytes = 0
    foreach ($line in $Run.Lines) { $bytes += $line.Length + 2 }
    return $bytes
}

function Assert-Failure {
    param($Run, [string] $Reason, [string] $Message, [string] $Strategy = 'Account')
    Assert-Equal 1 $Run.Exit ($Message + ': afsluitcode 1')
    Assert-Equal ('RISE-CAPTURE {"ok":false,"reason":"' + $Reason + '","strategy":"' + $Strategy + '"}') $Run.Last ($Message + ': de foutregel is de laatste regel, met de strategie')
    Assert-Equal 1 @($Run.Lines | Where-Object { $_.StartsWith('RISE-CAPTURE ') }).Count ($Message + ': precies een resultaatregel')
    foreach ($line in $Run.Lines) { Assert-True ($line -cmatch '\A[\x20-\x7E]*\z') ($Message + ': ASCII: ' + $line) }
    Assert-True ((Get-OutputBytes $Run) -lt 3500) ($Message + ': de uitvoer is korter dan 3500 bytes')
}

# Hetzelfde voor de fase Mark: de resultaatregel heeft het voorvoegsel RISE-MARK.
function Assert-MarkFailure {
    param($Run, [string] $Reason, [string] $Message)
    Assert-Equal 1 $Run.Exit ($Message + ': afsluitcode 1')
    Assert-Equal ('RISE-MARK {"ok":false,"reason":"' + $Reason + '"}') $Run.Last ($Message + ': de foutregel is de laatste regel')
    Assert-Equal 1 @($Run.Lines | Where-Object { $_.StartsWith('RISE-') }).Count ($Message + ': precies een resultaatregel')
    foreach ($line in $Run.Lines) { Assert-True ($line -cmatch '\A[\x20-\x7E]*\z') ($Message + ': ASCII: ' + $line) }
    Assert-True ((Get-OutputBytes $Run) -lt 3500) ($Message + ': de uitvoer is korter dan 3500 bytes')
}

# De plek van een regel in de uitvoer die met een tekst begint (of -1).
function Get-LineIndex {
    param($Run, [string] $Prefix)
    for ($i = 0; $i -lt $Run.Lines.Count; $i++) { if ($Run.Lines[$i].StartsWith($Prefix)) { return $i } }
    return -1
}

# Een wachtwoord dat voldoet: minstens 24 tekens met een hoofdletter, een kleine letter, een cijfer en een teken, en alleen tekens die
# geen opdrachtregel of XML storen.
function Assert-StrongPassword {
    param([string] $Password, [string] $Message)
    Assert-True ($Password.Length -ge 24) ($Message + ': minstens 24 tekens')
    Assert-True ($Password -cmatch '[A-Z]') ($Message + ': een hoofdletter')
    Assert-True ($Password -cmatch '[a-z]') ($Message + ': een kleine letter')
    Assert-True ($Password -cmatch '[0-9]') ($Message + ': een cijfer')
    Assert-True ($Password -cmatch '[!#*+=?@_-]') ($Message + ': een teken')
    Assert-True ($Password -cmatch '\A[A-Za-z0-9!#*+=?@_-]+\z') ($Message + ': alleen veilige tekens')
}

# Geen enkel wachtwoord van een run (gemaakt, bij het registreren, voor het ingebouwde account, bij het starten van een proces of bij de LOGONPROBE) staat in de uitvoer, de
# statusregels, een geschreven bestand, een taak (XML) of een bestand in de nepmap van de case.
function Assert-NoSecret {
    param($Run, $World, $Case, [string] $Message)
    $probeSecrets = @($World.ProbeCalls | ForEach-Object { $_.Secret })
    $secrets = @(@($World.CreatePasswords) + @($World.RegisterPasswords) + @($World.BuiltinPasswords) + @($World.StartPasswords) + $probeSecrets | Where-Object { $null -ne $_ } | ForEach-Object { [string] $_ } | Select-Object -Unique)
    Assert-True ($secrets.Count -ge 1) ($Message + ': er is een wachtwoord om op te zoeken')
    foreach ($secret in $secrets) {
        Assert-True ($secret.Length -ge 24) ($Message + ': een sterk wachtwoord')
        Assert-True (-not $Run.Text.Contains($secret)) ($Message + ': niet in de uitvoer')
        foreach ($line in $World.StatusLines) { Assert-True (-not ([string] $line).Contains($secret)) ($Message + ': niet in de statusregels') }
        foreach ($text in $World.WrittenFiles.Values) { Assert-True (-not ([string] $text).Contains($secret)) ($Message + ': niet in een geschreven bestand') }
        foreach ($xml in $World.Registered.Values) { Assert-True (-not ([string] $xml).Contains($secret)) ($Message + ': niet in de taak') }
        foreach ($file in @(Get-ChildItem -LiteralPath $Case.Directory -Recurse -File -Force -ErrorAction SilentlyContinue)) {
            Assert-True (-not ([IO.File]::ReadAllText($file.FullName)).Contains($secret)) ($Message + ': niet in het bestand ' + $file.Name)
        }
    }
}

# Een mislukking van het laboratorium: de resultaatregel heeft er "strategy" en "lab" bij.
function Assert-LabFailure {
    param($Run, [string] $Reason, [string] $Strategy, [string] $Message, [string] $Prefix = 'RISE-CAPTURE')
    Assert-Equal 1 $Run.Exit ($Message + ': afsluitcode 1')
    Assert-Equal ($Prefix + ' {"ok":false,"reason":"' + $Reason + '","strategy":"' + $Strategy + '","lab":true}') $Run.Last ($Message + ': de foutregel is de laatste regel')
    Assert-Equal 1 @($Run.Lines | Where-Object { $_.StartsWith('RISE-') }).Count ($Message + ': precies een resultaatregel')
    foreach ($line in $Run.Lines) { Assert-True ($line -cmatch '\A[\x20-\x7E]*\z') ($Message + ': ASCII: ' + $line) }
    Assert-True ((Get-OutputBytes $Run) -lt 3500) ($Message + ': de uitvoer is korter dan 3500 bytes')
}

# De statusregels van het wachten in een uitvoer.
function Get-StatusLine {
    param($Run)
    return @($Run.Lines | Where-Object { $_ -cmatch '^WACHT: [0-9]+ s, ImageState ' })
}

# De bestanden voor de fase Diagnose: het statusbestand, de logboeken van sysprep en CBS.log, in de nepmap van de case.
function New-DiagnoseFile {
    param($Case, [int] $StatusCount = 60)
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $status = @(1..$StatusCount | ForEach-Object { 'WACHT: ' + (($_ - 1) * 30) + ' s, ImageState IMAGE_STATE_COMPLETE, taak Running/0x41301, sysprep-proces 1 (CPU ' + ([double] $_ * 0.4).ToString('0.0', $inv) + ' s, threads 14, start 12:00:05), kinderen dism, setupact ' + (1000 * $_) + '/' + $_ + ', setuperr 0/30' })
    $panther = Join-Path $case.Windows 'System32\Sysprep\Panther'
    Write-TestFile (Join-Path $case.Windows 'Temp\rise-capture-status.log') (($status -join "`r`n") + "`r`n")
    $usersFolder = 'C:\' + 'Users'
    $act = @(1..400 | ForEach-Object { '2026-12-22 12:00:00, Info                  SYSPRP regel-' + $_.ToString('000') + ' {00000000-0000-0000-0000-000000000042} S-1-5-21-1111111111-2222222222-3333333333-1001 ' + $usersFolder + '\jan.jansen\x caf' + [char] 0x00E9 + ' ' + ('x' * 60) })
    Write-TestFile (Join-Path $panther 'setupact.log') (($act -join "`r`n") + "`r`n")
    $err = @(1..30 | ForEach-Object { '2026-12-22 12:00:01, Error                 SYSPRP fout-' + $_.ToString('000') + ' 0x80073cf2 ' + ('y' * 80) })
    Write-TestFile (Join-Path $panther 'setuperr.log') (($err -join "`r`n") + "`r`n")
    $cbs = @(1..25 | ForEach-Object { '2026-12-22 12:00:02, Info                  CBS    cbs-' + $_.ToString('000') + ' Exec: Processing complete. ' + ('z' * 100) })
    Write-TestFile (Join-Path $case.Windows 'Logs\CBS\CBS.log') (($cbs -join "`r`n") + "`r`n")
}

function Invoke-DiagnoseRun {
    param($Case, $World, [int] $Part, [switch] $Apply)
    $extra = @{ Phase = 'Diagnose' }
    if ($Part -gt 0) { $extra['Part'] = $Part }
    if ($Apply) { return (Invoke-Capture -Case $Case -World $World -Apply -Extra $extra) }
    return (Invoke-Capture -Case $Case -World $World -Extra $extra)
}

try {
    Invoke-ImageTest -Name 'Prepare-Capture: geen dynamische code, geen herstart, SYSTEM alleen in het laboratorium; sysprep met /oobe /generalize /quiet /quit; het wachtwoord gaat nergens heen behalve naar de providers' -Action {
        $text = [IO.File]::ReadAllText($captureScript)
        $codeLines = @(($text -split "`n") | Where-Object { $_.TrimStart() -notlike '#*' -and $_.TrimStart() -notlike '//*' })
        $code = $codeLines -join "`n"
        Assert-True ($code -notmatch '(?i)Reflection\.Emit|DefineDynamic|Invoke-Expression|\biex\b|\baz\s') 'geen Reflection.Emit, geen andere dynamische code en geen az'
        # Add-Type staat alleen in Initialize-RiseNative (de native hulpklasse van het laboratorium en van de LOGONPROBE), en alleen de providers StartProcessAs en LogonProbe roepen die functie
        # aan. De standaardloop van een geslaagde Capture raakt het dus niet.
        $nativeFunction = [regex]::Match($code, '(?ms)^function Initialize-RiseNative \{.*?^\}')
        Assert-True $nativeFunction.Success 'Initialize-RiseNative bestaat'
        Assert-True ($nativeFunction.Value -match '(?i)\bAdd-Type -TypeDefinition\b') 'Add-Type staat in Initialize-RiseNative'
        Assert-Equal 0 ([regex]::Matches($code.Replace($nativeFunction.Value, ''), '(?i)\bAdd-Type\b').Count) 'en nergens anders'
        Assert-Equal 2 @($codeLines | Where-Object { $_.Trim() -eq 'Initialize-RiseNative' }).Count 'twee aanroepen in de providers StartProcessAs en LogonProbe'
        Assert-Equal 1 @($codeLines | Where-Object { $_.Trim() -eq '$p[''PrepareNative''] = { Initialize-RiseNative }' }).Count 'en een in de provider PrepareNative (de controle native-hulpklasse, alleen met -Apply en een strategie met een proces)'
        Assert-True ($code -match 'LogonUser' -and $code -match 'CreateProcessAsUser' -and $code -match 'CreateEnvironmentBlock') 'het gedocumenteerde pad voor een proces als SYSTEM: LogonUser, CreateEnvironmentBlock en CreateProcessAsUser'
        $parseErrors = $null
        $parseTokens = $null
        $scriptAst = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref] $parseTokens, [ref] $parseErrors)
        $commandNames = @($scriptAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
        Assert-Equal 0 @($commandNames | Where-Object { $_ -eq 'Start-Process' }).Count 'geen Start-Process: -Credential gebruikt CreateProcessWithLogonW en dat werkt niet vanuit SYSTEM'
        Assert-True ($code -notmatch '(?i)CreateProcessWithLogon|PSCredential') 'geen CreateProcessWithLogonW en geen PSCredential: dat werkt niet vanuit SYSTEM'
        Assert-True ($code -notmatch '(?i)Restart-Computer|Stop-Computer|shutdown\.exe|\bshutdown\s') 'geen herstart en geen afsluiten'
        Assert-True ($code -notmatch '(?i)Read-Host|Get-Credential') 'niets dat een vraag kan stellen'
        $comObjects = @([regex]::Matches($code, '(?i)-ComObject\s+(\S+)') | ForEach-Object { $_.Groups[1].Value.Trim() })
        Assert-True ($comObjects.Count -ge 1) 'de Taakplanner via COM, voor het logontype'
        foreach ($comObject in $comObjects) { Assert-Equal "'Schedule.Service'" $comObject 'COM alleen voor de Taakplanner' }
        Assert-True ($text -match "\[string\] \`$TaskLogonType = 'Password'") 'het standaard logontype is Password (S4U is gemeten en geeft hetzelfde profiel; zie de README)'
        Assert-True ($text.Contains("'/oobe /generalize /quiet /quit'")) 'het sysprep-commando'
        Assert-True ($code -notmatch '/shutdown|/mode:vm|/reboot') 'geen /shutdown, /mode:vm of /reboot in de code'
        $systemLines = @($codeLines | Where-Object { $_ -match 'S-1-5-18\b' })
        foreach ($line in $systemLines) {
            Assert-True ($line -match "^\`$script:SystemSid = |foreach \(\`$sid in 'S-1-5-18', 'S-1-5-32-544'\)") ('SYSTEM komt alleen voor als constante van de strategie System van het laboratorium en in de rechten van het statusbestand: ' + $line.Trim())
        }
        Assert-True ($systemLines.Count -ge 1) 'de strategie System van het laboratorium kent SYSTEM'
        Assert-True ($code -notmatch '(?i)Remove-Item[^\r\n]*Packages|Remove-Item[^\r\n]*WindowsAzure') 'geen Remove-Item op de mappen van de VM-agent'
        Assert-True ($code -match 'RNGCryptoServiceProvider') 'het wachtwoord komt uit RNGCryptoServiceProvider'
        $description = [regex]::Match($code, "New-LocalUser[^\r\n]*-Description\s+'([^']*)'")
        Assert-True $description.Success 'het account heeft een omschrijving'
        Assert-True ($description.Groups[1].Value.Length -le 48) ('Learn (New-LocalUser): de omschrijving is hoogstens 48 tekens, hier ' + $description.Groups[1].Value.Length)
        Assert-True ($code -notmatch '(?i)Get-Random|System\.Random|\[Random\]') 'geen voorspelbare generator'
        Assert-True ($code -match '\$script:PasswordLength = (\d+)' -and [int] $Matches[1] -ge 24) 'het wachtwoord is minstens 24 tekens'
        foreach ($line in @($codeLines | Where-Object { $_ -cmatch '\$tempSecret\b' })) {
            Assert-True ($line -match 'New-RandomPassword|Secrets\.Add|\$P\[''CreateAccount''\]|\$P\[''RegisterTask''\]|\$P\[''SetAccountPassword''\]|\$P\[''StartProcessAs''\]|Get-LogonProbeLine|\$tempSecret = \$null') ('het wachtwoord komt alleen bij de generator, de lijst met geheimen, de vier providers en de LOGONPROBE (die het alleen aan de provider geeft): ' + $line.Trim())
        }
        foreach ($provider in 'IsElevated', 'Is64BitProcess', 'GetService', 'StopService', 'ProcessRunning', 'GetTask', 'RegisterTask', 'StartTask', 'StopTask', 'UnregisterTask', 'RegistryKeyExists',
            'GetRegistryValue', 'GetRegistrySubKeyNames', 'GetRegistryValueNames', 'SetRegistryValue', 'RemoveRegistryValue', 'GetImageState', 'GetEncryptedVolumes', 'GetUserRights', 'ResetWinHttpProxy', 'GetAccount', 'CreateAccount', 'RemoveAccount',
            'GetProfile', 'RemoveProfile', 'GetRiseAccounts', 'GetRiseProfileLeftovers', 'GetSysprepCommand', 'MarkerExists', 'WriteMarker', 'RemoveMarker', 'GetBootTime', 'Sleep', 'Now',
            'AppendStatusLine', 'RemoveFile', 'WriteTextFile', 'GetProcesses', 'GetProcessOwner', 'GetThreadStates', 'GetLogonSessions', 'GetEvents', 'FindEventLog', 'GetTaskInfos', 'StopSysprepProcesses',
            'GetTaskDetail', 'GetSchtasksLines', 'GetAccountFlags', 'GetBuiltinAdmin', 'SetAccountPassword', 'EnableAccount', 'GetGroupMembers', 'ConvertSidToName', 'GetSecurityLogons', 'GetAuditLogon', 'SetAuditLogon',
            'SetEventLogEnabled', 'GetDeviceGuard', 'PrepareNative', 'StartProcessAs', 'GetStartedProcess', 'GetStartNotes', 'CloseStartedProcess', 'LogonProbe') {
            Assert-True ($text -match ("\`$p\['" + $provider + "'\]")) "provider $provider bestaat"
        }
    }

    Invoke-ImageTest -Name 'Prepare-Capture: een plan wijzigt niets, telt wat het zou wissen en toont de taak als geldige XML voor het tijdelijke account' -Action {
        $case = New-Case 'plan'
        $world = New-World
        $before = Get-Tree $case.Directory
        $run = Invoke-Capture -Case $case -World $world
        Assert-Equal 0 $run.Exit 'afsluitcode 0'
        Assert-Equal 'RISE-CAPTURE {"ok":true,"plan":true,"strategy":"Account"}' $run.Last 'de laatste regel van een plan'
        Assert-TreeUnchanged $before $case.Directory 'plan'
        Assert-Equal 0 @($world.Calls).Count 'niets veranderd: geen dienst, register, proxy, account of taak'
        Assert-True ($run.Text -match 'RISE capture-voorbereiding \(PLAN, strategie Account\)') 'het is een plan, met de strategie'
        Assert-True ($run.Text -match 'PLAN: dienst wuauserv stoppen \(nu Running\)') 'het plan noemt de diensten'
        Assert-True ($run.Text -match 'PLAN: Store-autoupdate uitzetten: .*AutoDownload = 2 \(nu afwezig\)') 'het plan noemt de Store-autoupdate'
        Assert-True ($run.Text -match 'PLAN: WinHTTP-proxy terugzetten: netsh.exe winhttp reset proxy') 'het plan noemt de proxy'
        Assert-True ($run.Text -match 'PLAN: Panther: 3 bestand\(en\) wissen, 0 blijven') 'het plan telt de bestanden in Panther'
        Assert-True ($run.Text -notmatch 'Run Command|VM-agent logboeken') 'het plan wist niets van de VM-agent of Run Command'
        Assert-True ($run.Text -match 'PLAN: account rise-sysprep maken \(lid van Administrators, willekeurig wachtwoord van 32 tekens, nergens getoond\)') 'het plan noemt het account'
        Assert-True ($run.Text -match 'PLAN: taak starten en wachten tot ImageState IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE is en tot taak en sysprep zijn geeindigd \(hoogstens 20 minuten\)') 'het plan noemt het doel en de tijd'
        Assert-True ($run.Text -match 'PLAN: wachten tot de VM 120 seconden draait, zodat de taak RISE First Boot \(start 30 seconden na het opstarten\) niet meer kan beginnen \(nu 3600 seconden\)') 'het plan noemt het wachten na het opstarten'
        Assert-True ($run.Text -match 'PLAN: als laatste actie voor de taak start de markering verwijderen \(nu aanwezig\): ') 'het plan noemt de markering'
        Assert-True ($run.Text -match 'CONTROLE bouw-markering: OK') 'het plan controleert de markering'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Root 'state\build-vm.marker')) 'een plan laat de markering staan'
        Assert-True ($run.Text -match 'PLAN: de waarde SSLCertificateSHA1Hash onder .*RDP-Tcp verwijderen als ze bestaat \(nu ontbreekt\)') 'het plan noemt de RDP-certificaatverwijzing'
        Assert-True ($run.Text -match 'PLAN: taak RISE Sysprep registreren als dat account met de hoogste rechten en logontype Password: ') 'het plan noemt het logontype'
        Assert-True ($run.Text -match 'de VM wordt niet afgesloten en niet herstart') 'het plan zegt dat de VM blijft draaien'
        Assert-True ($run.Text -match 'CONTROLE geen-rise-resten: OK') 'het plan toont de controle op resten van rise-'
        foreach ($line in $run.Lines) { Assert-True ($line -cmatch '\A[\x20-\x7E]*\z') ('ASCII: ' + $line); Assert-True ($line.Length -le 200) 'hoogstens 200 tekens' }

        $xmlText = (($run.Lines | Where-Object { $_.StartsWith('XML: ') } | ForEach-Object { $_.Substring(5) }) -join "`r`n")
        $xml = [xml] ($xmlText -replace 'encoding="UTF-16"', 'encoding="UTF-8"')
        $ns = New-Object System.Xml.XmlNamespaceManager($xml.NameTable)
        $ns.AddNamespace('t', 'http://schemas.microsoft.com/windows/2004/02/mit/task')
        Assert-Equal (Join-Path $case.Windows 'System32\Sysprep\sysprep.exe') $xml.SelectSingleNode('//t:Exec/t:Command', $ns).InnerText 'het programma'
        Assert-Equal '/oobe /generalize /quiet /quit' $xml.SelectSingleNode('//t:Exec/t:Arguments', $ns).InnerText 'de argumenten'
        Assert-Equal $fullAccount $xml.SelectSingleNode('//t:Principal/t:UserId', $ns).InnerText 'als het tijdelijke account, niet als SYSTEM'
        Assert-Equal 'Password' $xml.SelectSingleNode('//t:Principal/t:LogonType', $ns).InnerText 'met het logontype Password (S4U kan met -TaskLogonType)'
        Assert-Equal 'HighestAvailable' $xml.SelectSingleNode('//t:Principal/t:RunLevel', $ns).InnerText 'met de hoogste rechten'
        Assert-Equal (Join-Path $case.Windows 'System32\Sysprep') $xml.SelectSingleNode('//t:Exec/t:WorkingDirectory', $ns).InnerText 'de werkmap is de Sysprep-map'
        Assert-True ($null -eq $xml.SelectSingleNode('//t:Triggers', $ns)) 'geen trigger: de taak wordt met de hand gestart'
        Assert-Equal 'PT30M' $xml.SelectSingleNode('//t:Settings/t:ExecutionTimeLimit', $ns).InnerText 'de taak stopt na 30 minuten'
        Assert-Equal 'false' $xml.SelectSingleNode('//t:Settings/t:StartWhenAvailable', $ns).InnerText 'een gemiste start haalt de taak nooit in'
        Assert-True ($xmlText -notmatch '(?i)password>|<Password') 'geen wachtwoord in de XML'

        $failing = New-Case 'plan-faalt'
        Remove-Item -LiteralPath (Join-Path $failing.Root 'state\lockdown.json')
        $plan = Invoke-Capture -Case $failing -World (New-World)
        Assert-Equal 0 $plan.Exit 'een plan faalt nooit: afsluitcode 0'
        Assert-Equal 'RISE-CAPTURE {"ok":false,"reason":"lockdown-state-missing","plan":true,"strategy":"Account"}' $plan.Last 'het plan meldt wat er niet klopt'

        $several = New-Case 'plan-meer'
        Remove-Item -LiteralPath (Join-Path $several.Root 'state\lockdown.json')
        $severalWorld = New-World @{ CbsRebootPending = $true; TiWorker = $true }
        $severalPlan = Invoke-Capture -Case $several -World $severalWorld
        Assert-Equal 0 $severalPlan.Exit 'meer fouten in een plan: afsluitcode 0'
        Assert-Equal 'RISE-CAPTURE {"ok":false,"reason":"lockdown-state-missing","plan":true,"strategy":"Account"}' $severalPlan.Last 'de eerste reden staat in de resultaatregel'
        Assert-Equal 18 @($severalPlan.Lines | Where-Object { $_ -cmatch '^CONTROLE [a-z0-9-]+: (OK|FOUT )' }).Count 'een plan toont alle 18 controles, ook na de eerste die faalt (proces-64-bit heeft cijfers in de naam)'
        Assert-True ($severalPlan.Text -match 'CONTROLE proces-64-bit: OK') 'de controle met cijfers in de naam staat erbij'
        Assert-True ($severalPlan.Text -match 'CONTROLE geen-herstart-nodig: FOUT reboot-pending \(CBS RebootPending\)') 'een latere fout: een herstart wacht'
        Assert-True ($severalPlan.Text -match 'CONTROLE geen-openstaande-servicing: FOUT servicing-pending \(TiWorker draait\)') 'een latere fout: servicing loopt'
        Assert-Equal 0 @($severalWorld.Calls).Count 'ook dan verandert het plan niets'

        $leftover = New-Case 'plan-oud'
        $oldWorld = New-World @{ Account = @{ Name = $accountName; Sid = $accountSid }; Profile = [pscustomobject]@{ LocalPath = $profileFolder; Loaded = $false }; Tasks = @{ 'RISE First Boot' = 'Ready'; 'RISE Sysprep' = 'Ready' } }
        $old = Invoke-Capture -Case $leftover -World $oldWorld
        Assert-True ($old.Text -match 'PLAN: een oude taak RISE Sysprep wordt eerst verwijderd') 'het plan meldt een oude taak'
        Assert-True ($old.Text -match 'PLAN: een oud account rise-sysprep wordt eerst verwijderd') 'het plan meldt een oud account'
        Assert-Equal 0 @($oldWorld.Calls).Count 'ook dan verandert het plan niets'
        Assert-True ($old.Text -match 'CONTROLE geen-rise-resten: OK') 'het eigen account en profiel van een vorige run blokkeren niet'

        $fallback = New-Case 'plan-s4u'
        $fallbackWorld = New-World @{ RdpHash = 'aanwezig' }
        $fallbackPlan = Invoke-Capture -Case $fallback -World $fallbackWorld -Extra @{ TaskLogonType = 'S4U' }
        Assert-Equal 'RISE-CAPTURE {"ok":true,"plan":true,"strategy":"Account"}' $fallbackPlan.Last 'een plan met S4U'
        Assert-True ($fallbackPlan.Text -match 'registreren als dat account met de hoogste rechten en logontype S4U: ') 'het plan noemt het logontype S4U'
        Assert-True ($fallbackPlan.Text -match 'XML: +<LogonType>S4U</LogonType>') 'de XML heeft het logontype S4U'
        Assert-True ($fallbackPlan.Text -match 'RDP-Tcp verwijderen als ze bestaat \(nu aanwezig\)') 'het plan ziet dat de RDP-certificaatverwijzing er is'
        Assert-Equal 0 @($fallbackWorld.Calls).Count 'ook dan verandert het plan niets'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: -Apply bereidt voor, draait sysprep als het tijdelijke account, ruimt alles op en laat de VM-agent en Run Command ongemoeid' -Action {
        $case = New-Case 'apply'
        $world = New-World
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Equal 0 $run.Exit ('afsluitcode 0: ' + $run.Text)
        Assert-Equal ('RISE-CAPTURE {"ok":true,"state":"' + $targetState + '","strategy":"Account"}') $run.Last 'de laatste regel: ImageState is bereikt, met de strategie'
        $expected = @(
            'StopService wuauserv', 'StopService usosvc', 'SetRegistryValue AutoDownload=2', 'ResetWinHttpProxy', 'CreateAccount rise-sysprep',
            ('RegisterTask RISE Sysprep ' + $fullAccount), 'RemoveMarker', 'StartTask RISE Sysprep', 'UnregisterTask RISE Sysprep', 'RemoveAccount rise-sysprep')
        Assert-Equal ($expected -join ',') ($world.Calls -join ',') 'de volgorde: diensten, Store, proxy, account, taak, de markering weg als laatste voor de start, start, en dan opruimen (de nepwereld maakt hier geen profiel)'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $case.Root 'state\build-vm.marker'))) 'de markering van de bouw-VM is weg'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Root 'state\lockdown.json')) 'lockdown.json blijft'
        Assert-True ($run.Text -match 'OK: de VM draait al 3600 seconden; de taak RISE First Boot is dan al gestart') 'de VM draait al lang genoeg: er is niet gewacht'
        Assert-True ($run.Text -match 'OK: de markering is verwijderd, als laatste voor de start van sysprep: ') 'de uitvoer meldt dat de markering weg is'
        Assert-Equal 'Password' ([string] $world.RegisterLogonTypes[0]) 'de taak is met het logontype Password geregistreerd'
        Assert-Equal 2 $world.StoreValue 'de Store-autoupdate staat uit'
        Assert-True ($null -eq $world.Account) 'het account is weg'
        Assert-True ($null -eq $world.Profile) 'het profiel is weg'
        Assert-True (-not $world.Tasks.ContainsKey('RISE Sysprep')) 'de taak is weg'
        Assert-True ($world.Tasks.ContainsKey('RISE First Boot')) 'de taak RISE First Boot blijft'
        Assert-True ($world.Sleeps -gt 0 -and $world.Sleeps -lt 20) 'er is gewacht, maar niet lang (nepklok)'
        Assert-Equal 0 @(Get-Calls $world 'Restart*').Count 'geen herstart'
        Assert-True ($run.Text -match 'OK: de waarde SSLCertificateSHA1Hash onder RDP-Tcp bestond niet') 'de RDP-certificaatverwijzing was er niet'
        Assert-True ($run.Text -match ('OK: na het opruimen is ImageState nog ' + $targetState + ', markering weg, state en logs schoon, geen rise-account of -profiel')) 'de eindcontrole staat in de uitvoer'
        foreach ($line in $run.Lines) { Assert-True ($line -cmatch '\A[\x20-\x7E]*\z') ('ASCII: ' + $line) }
        Assert-True ((Get-OutputBytes $run) -lt 3500) 'de uitvoer is korter dan 3500 bytes'

        $xml = [string] $world.Registered['RISE Sysprep']
        Assert-True ($xml.Contains('<UserId>' + $fullAccount + '</UserId>') -and $xml.Contains('<LogonType>Password</LogonType>')) 'de geregistreerde taak is van het account met een wachtwoord'
        Assert-True ($xml.Contains('<Arguments>/oobe /generalize /quiet /quit</Arguments>')) 'met de afgesproken argumenten'
        Assert-True ($xml.Contains('<WorkingDirectory>' + (Join-Path $case.Windows 'System32\Sysprep') + '</WorkingDirectory>')) 'met de Sysprep-map als werkmap'

        Assert-Equal 1 $world.CreatePasswords.Count 'een wachtwoord gemaakt'
        Assert-Equal $world.CreatePasswords[0] $world.RegisterPasswords[0] 'hetzelfde wachtwoord voor het account en de taak'
        Assert-StrongPassword ([string] $world.CreatePasswords[0]) 'het wachtwoord'
        Assert-True (-not $run.Text.Contains([string] $world.CreatePasswords[0])) 'het wachtwoord staat niet in de uitvoer'
        Assert-True (-not $xml.Contains([string] $world.CreatePasswords[0])) 'het wachtwoord staat niet in de taak'

        foreach ($gone in 'Windows\Panther\setupact.log', 'Windows\Panther\unattend.xml', 'Windows\Panther\Unattend', 'Windows\System32\Sysprep\Panther\setuperr.log',
            'Windows\SoftwareDistribution\Download\a.cab', 'Windows\SoftwareDistribution\Download\sub', 'Windows\Temp\a.tmp', 'Windows\Temp\sub',
            'Windows\System32\config\systemprofile\AppData\Local\Temp\c.tmp', 'Temp\d.tmp') {
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $case.Directory $gone))) "gewist: $gone"
        }
        foreach ($kept in 'Windows\Panther', 'Windows\System32\Sysprep\Panther', 'Windows\SoftwareDistribution\Download', 'Windows\Temp', 'Windows\System32\Sysprep\sysprep.exe',
            'WindowsAzure\Logs\WaAppAgent.log', 'WindowsAzure\Logs\Plugins\Microsoft.CPlat.Core.RunCommandWindows\RunCommandExtension.log',
            'Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows\HandlerManifest.json',
            'Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows\1.1.1\Downloads\script-oud.ps1',
            'Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows\1.1.1\Downloads\script-nu.ps1',
            'Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows\1.1.1\Status\0.status',
            'Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows\1.1.1\RuntimeSettings\0.settings',
            'Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows\1.1.1\bin\handler.dll',
            'RISE\state\lockdown.json', 'RISE\bin\first-boot.ps1') {
            Assert-True (Test-Path -LiteralPath (Join-Path $case.Directory $kept)) "blijft staan: $kept"
        }
    }

    Invoke-ImageTest -Name 'Prepare-Capture: elke uitvoering maakt een ander, sterk wachtwoord en een lopend account of een oude taak wordt eerst opgeruimd' -Action {
        $seen = @{}
        foreach ($number in 1..12) {
            $case = New-Case ('wachtwoord-' + $number)
            $world = New-World
            $run = Invoke-Capture -Case $case -World $world -Apply
            Assert-Equal 0 $run.Exit ('uitvoering ' + $number)
            $generated = [string] $world.CreatePasswords[0]
            Assert-StrongPassword $generated ('uitvoering ' + $number)
            Assert-True (-not $seen.ContainsKey($generated)) 'elk wachtwoord is anders'
            $seen[$generated] = $true
        }

        $case = New-Case 'oud'
        $world = New-World @{ Account = @{ Name = $accountName; Sid = $accountSid }; Profile = [pscustomobject]@{ LocalPath = $profileFolder; Loaded = $false }; Tasks = @{ 'RISE First Boot' = 'Ready'; 'RISE Sysprep' = 'Ready' } }
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Equal 0 $run.Exit ('een oude taak en een oud account: ' + $run.Text)
        $order = @($world.Calls | Where-Object { $_ -like 'UnregisterTask*' -or $_ -like 'RemoveAccount*' -or $_ -like 'CreateAccount*' })
        Assert-Equal 'UnregisterTask RISE Sysprep,RemoveAccount rise-sysprep,CreateAccount rise-sysprep,UnregisterTask RISE Sysprep,RemoveAccount rise-sysprep' ($order -join ',') 'eerst de resten van de vorige run, dan een nieuw account, dan weer opruimen'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: het script wist zichzelf niet en volgt geen koppeling naar buiten de map' -Action {
        $case = New-Case 'zelf'
        $own = Join-Path $case.Windows 'Temp\Prepare-Capture.ps1'
        Copy-Item -LiteralPath $captureScript -Destination $own
        $outside = Join-Path $case.Directory 'buiten'
        Write-TestFile (Join-Path $outside 'belangrijk.txt') 'blijft'
        $junction = Join-Path $case.Windows 'Temp\koppeling'
        $madeJunction = $true
        try { New-Item -ItemType Junction -Path $junction -Target $outside | Out-Null } catch { $madeJunction = $false }
        $world = New-World
        $run = Invoke-Capture -Case $case -World $world -Apply -Script $own
        Assert-Equal 0 $run.Exit ('afsluitcode 0: ' + $run.Text)
        Assert-True (Test-Path -LiteralPath $own) 'het lopende script staat er nog'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $case.Windows 'Temp\a.tmp'))) 'de rest van Temp is gewist'
        Assert-True (Test-Path -LiteralPath (Join-Path $outside 'belangrijk.txt')) 'wat achter een koppeling staat, blijft'
        if ($madeJunction) { Assert-True (-not (Test-Path -LiteralPath $junction)) 'de koppeling zelf is verwijderd' } else { 'SKIP: een koppeling maken lukte niet op deze machine' | Out-Host }
    }

    Invoke-ImageTest -Name 'Prepare-Capture: elke controle die faalt, geeft exit 1 met een code en wijzigt niets' -Action {
        $badVolume = [pscustomobject]@{ Volume = 'C:'; ConversionStatus = 1 }
        $unknownVolume = [pscustomobject]@{ Volume = 'D:'; ConversionStatus = $null }
        $cases = @(
            @{ Reason = 'lockdown-state-missing'; Change = { param($c, $w) Remove-Item -LiteralPath (Join-Path $c.Root 'state\lockdown.json') } },
            @{ Reason = 'lockdown-state-invalid'; Change = { param($c, $w) Write-TestFile (Join-Path $c.Root 'state\lockdown.json') 'geen json' } },
            @{ Reason = 'lockdown-state-invalid'; Change = { param($c, $w) Write-TestFile (Join-Path $c.Root 'state\lockdown.json') 'null' } },
            @{ Reason = 'lockdown-state-invalid'; Change = { param($c, $w) Write-TestFile (Join-Path $c.Root 'state\lockdown.json') $stateJson.Replace('"schemaVersion":1', '"schemaVersion":2') } },
            @{ Reason = 'lockdown-state-invalid'; Change = { param($c, $w) Write-TestFile (Join-Path $c.Root 'state\lockdown.json') $stateJson.Replace('"mode":"apply"', '"mode":"plan"') } },
            @{ Reason = 'lockdown-state-invalid'; Change = { param($c, $w) Write-TestFile (Join-Path $c.Root 'state\lockdown.json') $stateJson.Replace(('a' * 64), 'xyz') } },
            @{ Reason = 'lockdown-state-invalid'; Change = { param($c, $w) Write-TestFile (Join-Path $c.Root 'state\lockdown.json') $stateJson.Replace('{"name":"remove-staging"', '{"name":"logs"') } },
            @{ Reason = 'lockdown-state-invalid'; Change = { param($c, $w) Write-TestFile (Join-Path $c.Root 'state\lockdown.json') ('{"schemaVersion":1,"mode":"apply","dataSha256":"' + ('a' * 64) + '","steps":[]}') } },
            @{ Reason = 'build-marker-missing'; Change = { param($c, $w) Remove-Item -LiteralPath (Join-Path $c.Root 'state\build-vm.marker') } },
            @{ Reason = 'state-not-empty'; Change = { param($c, $w) Write-TestFile (Join-Path $c.Root 'state\first-boot.json') '{}' } },
            @{ Reason = 'rise-logs-not-empty'; Change = { param($c, $w) Write-TestFile (Join-Path $c.Root 'logs\first-boot.log') 'x' } },
            @{ Reason = 'rise-temp-files'; Change = { param($c, $w) Write-TestFile (Join-Path $c.Root 'bin\half.rise-tmp') 'x' } },
            @{ Reason = 'first-boot-task-missing'; Change = { param($c, $w) $w.Tasks.Remove('RISE First Boot') } },
            @{ Reason = 'first-boot-task-disabled'; Change = { param($c, $w) $w.Tasks['RISE First Boot'] = 'Disabled' } },
            @{ Reason = 'first-boot-task-running'; Change = { param($c, $w) $w.Tasks['RISE First Boot'] = 'Running' } },
            @{ Reason = 'staging-present'; Change = { param($c, $w) New-Item -ItemType Directory -Path $c.Staging | Out-Null } },
            @{ Reason = 'reboot-pending'; Change = { param($c, $w) $w.CbsRebootPending = $true } },
            @{ Reason = 'reboot-pending'; Change = { param($c, $w) $w.WuKey = $true } },
            @{ Reason = 'reboot-pending'; Change = { param($c, $w) $w.Renames = @('\??\C:\x.tmp', '') } },
            @{ Reason = 'servicing-pending'; Change = { param($c, $w) $w.CbsRebootInProgress = $true } },
            @{ Reason = 'servicing-pending'; Change = { param($c, $w) $w.CbsPackagesPending = $true } },
            @{ Reason = 'servicing-pending'; Change = { param($c, $w) $w.TiWorker = $true } },
            @{ Reason = 'extensions-present'; Change = { param($c, $w) New-Item -ItemType Directory -Path (Join-Path $c.Packages 'Plugins\Microsoft.Compute.CustomScriptExtension\1.10.1') -Force | Out-Null } },
            @{ Reason = 'bitlocker-not-decrypted'; Change = { param($c, $w) $w.Volumes = @($badVolume) } },
            @{ Reason = 'bitlocker-not-decrypted'; Change = { param($c, $w) $w.Volumes = @($unknownVolume) } },
            @{ Reason = 'bitlocker-unknown'; Change = { param($c, $w) $w.VolumesThrow = $true } },
            @{ Reason = 'cdrom-disabled'; Change = { param($c, $w) $w.CdromStart = 4 } },
            @{ Reason = 'cdrom-disabled'; Change = { param($c, $w) $w.CdromStart = $null } },
            @{ Reason = 'vm-agent-missing'; Change = { param($c, $w) $w.Services.Remove('WindowsAzureGuestAgent') } },
            @{ Reason = 'vm-agent-missing'; Change = { param($c, $w) $w.Services.Remove('RdAgent') } },
            @{ Reason = 'image-state-unexpected'; Change = { param($c, $w) $w.ImageState = 'IMAGE_STATE_UNDEPLOYABLE' } },
            @{ Reason = 'image-state-unexpected'; Change = { param($c, $w) $w.ImageState = 'IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE' } },
            @{ Reason = 'image-state-unexpected'; Change = { param($c, $w) $w.ImageState = '' } },
            @{ Reason = 'rise-leftovers-present'; Change = { param($c, $w) $w.ExtraAccounts = @('rise-student') } },
            @{ Reason = 'rise-leftovers-present'; Change = { param($c, $w) $w.ExtraProfiles = @((Join-Path (Join-Path 'C:\' 'Users') 'rise-student')) } },
            @{ Reason = 'rise-leftovers-unknown'; Change = { param($c, $w) $w.RiseListThrows = $true } },
            @{ Reason = 'batch-logon-right-missing'; Change = { param($c, $w) $w.Rights = @{ SeBatchLogonRight = @('*S-1-5-32-559', '*S-1-5-32-551') } } },
            @{ Reason = 'batch-logon-right-missing'; Change = { param($c, $w) $w.Rights = @{} } },
            @{ Reason = 'batch-logon-right-denied'; Change = { param($c, $w) $w.Rights['SeDenyBatchLogonRight'] = @('*S-1-5-32-545') } },
            @{ Reason = 'batch-logon-right-denied'; Change = { param($c, $w) $w.Rights['SeDenyBatchLogonRight'] = @('*S-1-5-32-544') } },
            @{ Reason = 'user-rights-unreadable'; Change = { param($c, $w) $w.RightsThrow = $true } },
            @{ Reason = 'sysprep-missing'; Change = { param($c, $w) Remove-Item -LiteralPath (Join-Path $c.Windows 'System32\Sysprep\sysprep.exe') } },
            @{ Reason = 'sysprep-running'; Change = { param($c, $w) $w.SysprepRunning = $true } },
            @{ Reason = 'process-not-64-bit'; Change = { param($c, $w) $w.Is64Bit = $false } },
            @{ Reason = 'not-elevated'; Change = { param($c, $w) $w.Elevated = $false } }
        )
        $index = 0
        foreach ($entry in $cases) {
            $index++
            $case = New-Case ('controle-' + $index)
            $world = New-World
            & $entry.Change $case $world
            $before = Get-Tree $case.Directory
            $run = Invoke-Capture -Case $case -World $world -Apply
            Assert-Failure $run $entry.Reason ('geval ' + $index + ' (' + $entry.Reason + ')')
            Assert-TreeUnchanged $before $case.Directory ('geval ' + $index)
            Assert-Equal 0 @($world.Calls).Count ('geval ' + $index + ': niets veranderd, geen account en geen taak')
            Assert-True ($run.Text -match 'Gestopt: er is niets gewijzigd') ('geval ' + $index + ': de uitvoer zegt dat er niets is gewijzigd')
        }

        $none = New-Case 'leeg-renames'
        Assert-Equal 0 (Invoke-Capture -Case $none -World (New-World @{ Renames = @() }) -Apply).Exit 'een lege lijst PendingFileRenameOperations wacht op niets'
        $empty = New-Case 'lege-renames'
        Assert-Equal 0 (Invoke-Capture -Case $empty -World (New-World @{ Renames = @('', '') }) -Apply).Exit 'alleen lege regels wachten op niets'
        $noVolumes = New-Case 'geen-volumes'
        Assert-Equal 0 (Invoke-Capture -Case $noVolumes -World (New-World @{ Volumes = @() }) -Apply).Exit 'zonder BitLocker-volumes is er niets versleuteld'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: de eerste controle die faalt geeft de reden; extensies worden bij naam gemeld en niet verwijderd' -Action {
        $case = New-Case 'meer'
        $world = New-World @{ CbsRebootPending = $true }
        Write-TestFile (Join-Path $case.Root 'state\first-boot.json') '{}'
        $plugins = Join-Path $case.Packages 'Plugins'
        foreach ($name in 'Microsoft.Compute.CustomScriptExtension', 'Microsoft.GuestConfiguration.ConfigurationforWindows', 'Microsoft.Azure.Monitor.AzureMonitorWindowsAgent') {
            New-Item -ItemType Directory -Path (Join-Path $plugins ($name + '\1.0.0')) -Force | Out-Null
        }
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Failure $run 'state-not-empty' 'de eerste reden in de vaste volgorde'
        Assert-True ($run.Text -match 'CONTROLE geen-herstart-nodig: FOUT reboot-pending \(CBS RebootPending\)') 'de andere controles lopen toch door en staan in de uitvoer'
        foreach ($name in 'Microsoft.Compute.CustomScriptExtension', 'Microsoft.GuestConfiguration.ConfigurationforWindows', 'Microsoft.Azure.Monitor.AzureMonitorWindowsAgent') {
            Assert-True ($run.Text -match [regex]::Escape('EXTENSIE: ' + $name)) "de extensie $name wordt gemeld"
            Assert-True (Test-Path -LiteralPath (Join-Path $plugins $name)) "de extensie $name is niet verwijderd"
        }
        Assert-True ($run.Text -notmatch 'EXTENSIE: Microsoft.CPlat.Core') 'Run Command zelf is geen extensie om te verwijderen'

        $many = New-Case 'veel-extensies'
        foreach ($number in 1..40) { New-Item -ItemType Directory -Path (Join-Path $many.Packages ('Plugins\Vendor.Extensie' + $number + '\1.0')) -Force | Out-Null }
        $long = Invoke-Capture -Case $many -World (New-World) -Apply
        Assert-Failure $long 'extensions-present' 'veel extensies'
        Assert-True ($long.Text -match '\.\.\. en 30 extensie\(s\) meer') 'de lijst is op tien na ingekort'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: een openstaande herstart of servicing toont wat openstaat (CBS, Windows Update, PendingFileRenameOperations), kort, in ASCII, zonder gebruikersnamen en zonder ID''s' -Action {
        $usersFolder = 'C:\' + 'Users'
        $user = 'jan.jansen'
        $renames = New-Object System.Collections.Generic.List[string]
        foreach ($number in 1..14) { [void] $renames.Add('\??\C:\Windows\Temp\rise-test-' + $number + '.tmp'); [void] $renames.Add('') }
        $renames[3] = '\??\C:\Windows\Temp\TARGET-ONLY.tmp'
        $renames[4] = '\??\' + $usersFolder + '\' + $user + '\AppData\Local\Temp\{00000000-0000-0000-0000-000000000007}\x.tmp'
        $renames[6] = '\??\C:\Windows\' + ('lang\' * 40) + 'x.tmp'
        $renames[8] = '\??\C:\Windows\Temp\sid-S-1-5-21-1111111111-2222222222-3333333333-1001.tmp'
        $packages = @('Package_for_RollupFix~31bf3856ad364e35~amd64~~26100.2894.1.7', 'Package_2_for_KB5000000~31bf3856ad364e35~amd64~~26100.1.1.0')
        $world = New-World @{ CbsRebootPending = $true; CbsPackagesPending = $true; CbsPackageNames = $packages; WuKey = $true; WuValues = @{ Reason = 'RebootNeeded' }; Renames = $renames.ToArray() }
        $case = New-Case 'diagnose'
        $before = Get-Tree $case.Directory
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Failure $run 'reboot-pending' 'de herstart staat open'
        Assert-TreeUnchanged $before $case.Directory 'diagnose'
        Assert-Equal 0 @($world.Calls).Count 'de diagnose verandert niets'
        $diag = @($run.Lines | Where-Object { $_.StartsWith('DIAGNOSE herstart: ') })
        Assert-Equal 'DIAGNOSE herstart: CBS RebootPending ja, RebootInProgress nee, PackagesPending ja (2 pakket(ten))' $diag[0] 'de CBS-sleutels'
        Assert-Equal 'DIAGNOSE herstart: Windows Update RebootRequired ja (waarden: Reason=RebootNeeded)' $diag[1] 'de sleutel van Windows Update'
        Assert-Equal 'DIAGNOSE herstart: PendingFileRenameOperations: 14 vermelding(en), de eerste 10 (alleen het bronpad)' $diag[2] 'het aantal vermeldingen'
        foreach ($number in 1..10) {
            $line = [string] $diag[2 + $number]
            Assert-True ($line -cmatch ('^DIAGNOSE herstart:   ' + $number + '\. (.+)$')) ('vermelding ' + $number + ' staat genummerd in de lijst: ' + $line)
            Assert-True ($Matches[1].Length -le 120) ('het pad van vermelding ' + $number + ' is hoogstens 120 tekens')
        }
        Assert-Equal 'DIAGNOSE herstart: PackagesPending: de eerste 2 van 2' $diag[13] 'de pakketten van PackagesPending'
        Assert-Equal 16 $diag.Count 'drie regels, tien vermeldingen, de kop van de pakketten en twee pakketten'
        $text = $diag -join "`n"
        Assert-True ($text -match 'Users\\<naam>\\AppData\\Local\\Temp\\<guid>\\x\.tmp') 'de gebruikersnaam en de GUID zijn vervangen'
        Assert-True ($text -notmatch 'jan\.jansen') 'geen gebruikersnaam'
        Assert-True ($text -notmatch '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-') 'geen GUID'
        Assert-True ($text -match 'sid-<sid>\.tmp') 'de SID is vervangen'
        Assert-True ($text -notmatch 'S-1-5-21') 'geen SID'
        Assert-True ($text -notmatch 'TARGET-ONLY') 'alleen het bronpad, nooit het doel'
        Assert-True ($text -notmatch '\\\?\?\\') 'het voorvoegsel van het register is weg'
        $longLine = @($diag | Where-Object { $_ -match 'lang\\lang\\' })
        Assert-Equal 1 $longLine.Count 'een lang pad'
        Assert-True ($longLine[0].EndsWith('...')) 'het lange pad is ingekort met puntjes'
        Assert-True ($text -match 'Package_for_RollupFix~31bf3856ad364e35~amd64~~26100\.2894\.1\.7') 'een pakket van PackagesPending staat erbij'
        $chars = 0
        foreach ($line in $diag) { $chars += $line.Length + 2 }
        Assert-True ($chars -le 1900 + 40) ('de diagnose is kort: ' + $chars + ' tekens')
        Assert-True ($run.Lines.IndexOf($diag[0]) -lt $run.Lines.IndexOf('Gestopt: er is niets gewijzigd (reboot-pending)')) 'de diagnose staat voor de melding dat er niets is gewijzigd'

        $planCase = New-Case 'diagnose-plan'
        $planWorld = New-World @{ CbsRebootPending = $true; Renames = @('\??\C:\Windows\Temp\a.tmp', '') }
        $plan = Invoke-Capture -Case $planCase -World $planWorld
        Assert-Equal 0 $plan.Exit 'een plan faalt nooit: afsluitcode 0'
        Assert-Equal 'RISE-CAPTURE {"ok":false,"reason":"reboot-pending","plan":true,"strategy":"Account"}' $plan.Last 'het plan meldt de herstart'
        $planDiag = @($plan.Lines | Where-Object { $_.StartsWith('DIAGNOSE herstart: ') })
        Assert-Equal 'DIAGNOSE herstart: CBS RebootPending ja, RebootInProgress nee, PackagesPending nee' $planDiag[0] 'het plan toont de diagnose ook'
        Assert-Equal 'DIAGNOSE herstart: Windows Update RebootRequired nee' $planDiag[1] 'zonder sleutel van Windows Update'
        Assert-Equal 'DIAGNOSE herstart: PendingFileRenameOperations: 1 vermelding(en) (alleen het bronpad)' $planDiag[2] 'een vermelding'
        Assert-Equal 'DIAGNOSE herstart:   1. C:\Windows\Temp\a.tmp' $planDiag[3] 'het bronpad zonder voorvoegsel'

        $servicing = Invoke-Capture -Case (New-Case 'diagnose-servicing') -World (New-World @{ CbsRebootInProgress = $true }) -Apply
        Assert-Failure $servicing 'servicing-pending' 'servicing loopt'
        Assert-True ($servicing.Text -match 'DIAGNOSE herstart: CBS RebootPending nee, RebootInProgress ja, PackagesPending nee') 'ook servicing toont de diagnose'
        Assert-True ($servicing.Text -match 'DIAGNOSE herstart: PendingFileRenameOperations: geen') 'zonder vermeldingen'

        $healthy = Invoke-Capture -Case (New-Case 'diagnose-gezond') -World (New-World) -Apply
        Assert-Equal 0 $healthy.Exit ('een gezonde machine: ' + $healthy.Text)
        Assert-Equal 0 @($healthy.Lines | Where-Object { $_ -like 'DIAGNOSE*' }).Count 'zonder openstaande herstart geen diagnose'

        $unreadableWorld = New-World @{ CbsRebootPending = $true; CbsPackagesPending = $true; CbsPackageNames = @('x'); WuKey = $true; DiagReadThrows = @('subkeys', 'valuenames') }
        $unreadable = Invoke-Capture -Case (New-Case 'diagnose-onleesbaar') -World $unreadableWorld -Apply
        Assert-Failure $unreadable 'reboot-pending' 'een bron van de diagnose die niet te lezen is, breekt de run niet af'
        Assert-True ($unreadable.Text -match 'DIAGNOSE herstart: Windows Update RebootRequired ja \(geen waarden\)') 'zonder waarden'
        Assert-True ($unreadable.Text -match 'DIAGNOSE herstart: niet te lezen: CBS PackagesPending \(pakketten\), Windows Update RebootRequired \(waarden\)') 'wat niet te lezen was, staat erbij'

        $longPackages = @(1..5 | ForEach-Object { 'Package_' + $_ + '_' + ('x' * 150) })
        $longRenames = New-Object System.Collections.Generic.List[string]
        foreach ($number in 1..14) { [void] $longRenames.Add('\??\C:\Windows\' + ('lang\' * 40) + $number + '.tmp'); [void] $longRenames.Add('') }
        $bigWorld = New-World @{ CbsRebootPending = $true; CbsPackagesPending = $true; CbsPackageNames = $longPackages; WuKey = $true; Renames = $longRenames.ToArray() }
        $big = Invoke-Capture -Case (New-Case 'diagnose-groot') -World $bigWorld -Apply
        Assert-Failure $big 'reboot-pending' 'de grootste diagnose'
        $bigDiag = @($big.Lines | Where-Object { $_.StartsWith('DIAGNOSE herstart: ') })
        Assert-Equal 'DIAGNOSE herstart: ... (ingekort)' $bigDiag[$bigDiag.Count - 1] 'wat niet past, wordt als ingekort gemeld'
        $bigChars = 0
        foreach ($line in $bigDiag) { $bigChars += $line.Length + 2 }
        Assert-True ($bigChars -le 1900 + 40) ('de grootste diagnose blijft kort: ' + $bigChars + ' tekens')
    }

    Invoke-ImageTest -Name 'Prepare-Capture: de fase Mark schrijft de markering van de bouw-VM voor de herstart, na de controles, en toont wat er openstaat' -Action {
        $case = New-Case 'mark'
        $markerPath = Join-Path $case.Root 'state\build-vm.marker'
        Remove-Item -LiteralPath $markerPath
        $world = New-World @{ CbsRebootPending = $true; Renames = @('\??\C:\Windows\Temp\a.tmp', '') }
        $before = Get-Tree $case.Directory
        $plan = Invoke-Capture -Case $case -World $world -Extra @{ Phase = 'Mark' }
        Assert-Equal 0 $plan.Exit 'het plan: afsluitcode 0'
        Assert-Equal 'RISE-MARK {"ok":true,"plan":true}' $plan.Last 'de laatste regel van een plan'
        Assert-TreeUnchanged $before $case.Directory 'plan van Mark'
        Assert-Equal 0 @($world.Calls).Count 'een plan schrijft de markering niet'
        Assert-Equal 6 @($plan.Lines | Where-Object { $_ -cmatch '^CONTROLE [a-z0-9-]+: (OK|FOUT )' }).Count 'zes controles in een plan: 64-bit, lockdown, state, logs, tijdelijke bestanden en de taak'
        Assert-True ($plan.Text -notmatch 'CONTROLE bouw-markering') 'de fase Mark eist de markering niet: ze schrijft haar'
        Assert-True ($plan.Text -notmatch 'CONTROLE geen-herstart-nodig') 'en keurt de herstart niet af: die komt nu juist'
        Assert-True ($plan.Text -match 'DIAGNOSE herstart: CBS RebootPending ja') 'wat er openstaat, staat erbij'
        Assert-True ($plan.Text -match 'PLAN: de markering schrijven \(nu afwezig\)') 'het plan noemt de markering'
        Assert-True ($plan.Text -match 'RISE bouw-VM markeren \(PLAN\): er is niets gewijzigd\.') 'het is een plan'

        $run = Invoke-Capture -Case $case -World $world -Apply -Extra @{ Phase = 'Mark' }
        Assert-Equal 0 $run.Exit ('afsluitcode 0: ' + $run.Text)
        Assert-Equal 'RISE-MARK {"ok":true,"marked":true}' $run.Last 'de laatste regel: de markering staat'
        Assert-Equal 'WriteMarker' ($world.Calls -join ',') 'alleen de markering is geschreven: geen dienst, account of taak'
        Assert-True (Test-Path -LiteralPath $markerPath -PathType Leaf) 'de markering bestaat'
        $markerText = [IO.File]::ReadAllText($markerPath)
        Assert-True ($markerText -cmatch '\A[\x20-\x7E\r\n]+\z') 'de markering is ASCII'
        Assert-True ($markerText.StartsWith('RISE-BUILD-VM 1' + "`r`n")) 'de eerste regel van de markering'
        Assert-True ($markerText -match 'geschreven: 2026-12-22T11:00:00Z') 'het moment van schrijven, in UTC'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Root 'state\lockdown.json')) 'lockdown.json blijft'
        Assert-True ($run.Text -match 'DIAGNOSE herstart: PendingFileRenameOperations: 1 vermelding') 'de diagnose staat in de uitvoer van de fase Mark'
        Assert-True ($run.Text -match 'OK: de markering staat er \(first-boot\.ps1 doet niets op deze VM tot Prepare-Capture\.ps1 haar weghaalt\)') 'de uitvoer meldt de markering'
        Assert-Equal 1 @($run.Lines | Where-Object { $_.StartsWith('RISE-') }).Count 'een resultaatregel'
        foreach ($line in $run.Lines) { Assert-True ($line -cmatch '\A[\x20-\x7E]*\z') ('ASCII: ' + $line) }
        Assert-True ((Get-OutputBytes $run) -lt 3500) 'de uitvoer is korter dan 3500 bytes'

        $again = Invoke-Capture -Case $case -World $world -Apply -Extra @{ Phase = 'Mark' }
        Assert-Equal 0 $again.Exit 'een tweede keer is geen fout: de markering mag al bestaan'
        Assert-Equal 'RISE-MARK {"ok":true,"marked":true}' $again.Last 'idem'
        $planAgain = Invoke-Capture -Case $case -World $world -Extra @{ Phase = 'Mark' }
        Assert-True ($planAgain.Text -match 'schrijven \(nu aanwezig\)') 'het plan ziet dat de markering er al is'

        $short = New-Case 'mark-zonder-herstart'
        $quiet = Invoke-Capture -Case $short -World (New-World) -Apply -Extra @{ Phase = 'Mark' }
        Assert-Equal 0 $quiet.Exit 'zonder openstaande herstart kan de fase Mark ook'
        Assert-True ($quiet.Text -match 'DIAGNOSE herstart: PendingFileRenameOperations: geen') 'dan staat er niets open'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: de fase Mark weigert als er al iets van een eerste start is of de taak niet klopt, en schrijft dan niets' -Action {
        $cases = @(
            @{ Reason = 'lockdown-state-missing'; Change = { param($c, $w) Remove-Item -LiteralPath (Join-Path $c.Root 'state\lockdown.json') } },
            @{ Reason = 'state-not-empty'; Change = { param($c, $w) Write-TestFile (Join-Path $c.Root 'state\first-boot.json') '{}' } },
            @{ Reason = 'state-not-empty'; Change = { param($c, $w) Write-TestFile (Join-Path $c.Root 'state\profile.json') '{}' } },
            @{ Reason = 'rise-logs-not-empty'; Change = { param($c, $w) Write-TestFile (Join-Path $c.Root 'logs\first-boot.log') 'x' } },
            @{ Reason = 'rise-temp-files'; Change = { param($c, $w) Write-TestFile (Join-Path $c.Root 'bin\half.rise-tmp') 'x' } },
            @{ Reason = 'first-boot-task-missing'; Change = { param($c, $w) $w.Tasks.Remove('RISE First Boot') } },
            @{ Reason = 'first-boot-task-disabled'; Change = { param($c, $w) $w.Tasks['RISE First Boot'] = 'Disabled' } },
            @{ Reason = 'first-boot-task-running'; Change = { param($c, $w) $w.Tasks['RISE First Boot'] = 'Running' } },
            @{ Reason = 'not-elevated'; Change = { param($c, $w) $w.Elevated = $false } },
            @{ Reason = 'process-not-64-bit'; Change = { param($c, $w) $w.Is64Bit = $false } }
        )
        $index = 0
        foreach ($entry in $cases) {
            $index++
            $case = New-Case ('mark-controle-' + $index)
            Remove-Item -LiteralPath (Join-Path $case.Root 'state\build-vm.marker')
            $world = New-World
            & $entry.Change $case $world
            $before = Get-Tree $case.Directory
            $run = Invoke-Capture -Case $case -World $world -Apply -Extra @{ Phase = 'Mark' }
            Assert-MarkFailure $run $entry.Reason ('geval ' + $index + ' (' + $entry.Reason + ')')
            Assert-TreeUnchanged $before $case.Directory ('geval ' + $index)
            Assert-Equal 0 @($world.Calls).Count ('geval ' + $index + ': niets geschreven')
            Assert-True ($run.Text -match 'Gestopt: er is niets gewijzigd') ('geval ' + $index + ': de uitvoer zegt dat er niets is gewijzigd')
        }

        $failing = New-Case 'mark-schrijven-mislukt'
        Remove-Item -LiteralPath (Join-Path $failing.Root 'state\build-vm.marker')
        $failWorld = New-World @{ MarkerWriteFails = $true }
        $fail = Invoke-Capture -Case $failing -World $failWorld -Apply -Extra @{ Phase = 'Mark' }
        Assert-MarkFailure $fail 'marker-write-failed' 'het schrijven van de markering mislukt'
        Assert-True ($fail.Text -match 'FOUT: de markering schrijven mislukte: schrijven mislukt') 'de uitvoer noemt de fout'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $failing.Root 'state\build-vm.marker'))) 'er is geen markering'

        $ignored = New-Case 'mark-schrijven-genegeerd'
        Remove-Item -LiteralPath (Join-Path $ignored.Root 'state\build-vm.marker')
        Assert-MarkFailure (Invoke-Capture -Case $ignored -World (New-World @{ MarkerWriteIgnored = $true }) -Apply -Extra @{ Phase = 'Mark' }) 'marker-write-failed' 'de markering staat er na het schrijven niet'

        $threw = $false
        try { [void] (Invoke-Capture -Case (New-Case 'mark-fase') -World (New-World) -Apply -Extra @{ Phase = 'Onbekend' }) } catch { $threw = $true }
        Assert-True $threw 'een onbekende fase wordt bij het binden van de parameters geweigerd'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: de levenscyclus van de markering: Mark voor de herstart, na de herstart wacht Capture, haalt de markering als laatste weg en eist haar' -Action {
        $case = New-Case 'cyclus'
        $markerPath = Join-Path $case.Root 'state\build-vm.marker'
        Remove-Item -LiteralPath $markerPath
        $beforeRestart = New-World @{ CbsRebootPending = $true; CbsPackagesPending = $true; CbsPackageNames = @('Package_for_X'); Renames = @('\??\C:\Windows\Temp\a.tmp', '') }
        $mark = Invoke-Capture -Case $case -World $beforeRestart -Apply -Extra @{ Phase = 'Mark' }
        Assert-Equal 'RISE-MARK {"ok":true,"marked":true}' $mark.Last 'voor de herstart staat de markering'
        Assert-True (Test-Path -LiteralPath $markerPath) 'de markering bestaat na de fase Mark'

        # Zonder herstart weigert Capture (reboot-pending) en haalt de markering niet weg.
        $noRestart = New-Case 'cyclus-zonder-herstart'
        $stuckWorld = New-World @{ CbsRebootPending = $true }
        $stuck = Invoke-Capture -Case $noRestart -World $stuckWorld -Apply
        Assert-Failure $stuck 'reboot-pending' 'zonder herstart weigert Capture'
        Assert-True (Test-Path -LiteralPath (Join-Path $noRestart.Root 'state\build-vm.marker')) 'de markering blijft staan als Capture weigert'
        Assert-Equal 0 @($stuckWorld.Calls).Count 'en er is niets veranderd'

        # Na de herstart: de VM draait 30 seconden, de taak RISE First Boot heeft (met de markering) niets gedaan.
        $afterRestart = New-World @{ BootAgeSeconds = 30 }
        $start = $afterRestart.Now
        $run = Invoke-Capture -Case $case -World $afterRestart -Apply
        Assert-Equal 0 $run.Exit ('Capture slaagt na de herstart: ' + $run.Text)
        Assert-Equal ('RISE-CAPTURE {"ok":true,"state":"' + $targetState + '","strategy":"Account"}') $run.Last 'sysprep is klaar'
        $waiting = Get-LineIndex $run 'WACHT: de VM draait pas 30 seconden; het script wacht tot 120 seconden na het opstarten'
        $settled = Get-LineIndex $run 'OK: de VM draait nu 120 seconden'
        $removed = Get-LineIndex $run 'OK: de markering '
        $started = Get-LineIndex $run 'OK: taak gestart: '
        Assert-True ($waiting -ge 0 -and $waiting -lt $settled -and $settled -lt $removed -and $removed -lt $started) ('eerst wachten (' + $waiting + '), dan de markering weg (' + $removed + ') en dan sysprep (' + $started + ')')
        Assert-True (($afterRestart.Now - $start).TotalSeconds -ge 90) 'de nepklok is minstens 90 seconden opgeschoven (van 30 naar 120)'
        Assert-True (-not (Test-Path -LiteralPath $markerPath)) 'de markering is weg'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Root 'state\lockdown.json')) 'lockdown.json blijft'
        $calls = @($afterRestart.Calls)
        Assert-Equal 'RemoveMarker' $calls[[array]::IndexOf($calls, 'StartTask RISE Sysprep') - 1] 'de markering weghalen is de laatste actie voor de start van de taak'
        Assert-Equal 1 @($calls | Where-Object { $_ -eq 'RemoveMarker' }).Count 'een keer'
        Assert-True ($afterRestart.Sleeps -ge 18) 'er is gewacht op het opstarten'

        # Een tweede keer, zonder markering, weigert Capture: de markering is niet terug te halen en first-boot.ps1 zou nu draaien.
        $second = Invoke-Capture -Case $case -World (New-World) -Apply
        Assert-Failure $second 'build-marker-missing' 'zonder markering weigert Capture'
        Assert-True ($second.Text -match 'CONTROLE bouw-markering: FOUT build-marker-missing') 'de controle heet bouw-markering'

        # first-boot.ps1 heeft op de bouw-VM gedraaid (de markering ontbrak): Capture noemt eerst de markering, en toont de resten.
        $ran = New-Case 'cyclus-first-boot-gelopen'
        Remove-Item -LiteralPath (Join-Path $ran.Root 'state\build-vm.marker')
        Write-TestFile (Join-Path $ran.Root 'state\first-boot.json') '{}'
        Write-TestFile (Join-Path $ran.Root 'logs\first-boot.log') 'x'
        $ranRun = Invoke-Capture -Case $ran -World (New-World) -Apply
        Assert-Failure $ranRun 'build-marker-missing' 'de eerste reden is de ontbrekende markering'
        Assert-True ($ranRun.Text -match 'CONTROLE rise-state-leeg: FOUT state-not-empty \(first-boot\.json\)') 'de state van first-boot staat erbij'
        Assert-True ($ranRun.Text -match 'CONTROLE rise-logs-leeg: FOUT rise-logs-not-empty \(first-boot\.log\)') 'het logboek van first-boot staat erbij'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: faalt het weghalen van de markering, dan start sysprep niet; komt ze terug of staat er iets van een eerste start, dan faalt de eindcontrole' -Action {
        $case = New-Case 'marker-weg-mislukt'
        $world = New-World @{ MarkerRemoveFails = $true }
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Failure $run 'marker-remove-failed' 'het weghalen van de markering mislukt'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Root 'state\build-vm.marker')) 'de markering blijft staan'
        Assert-Equal 0 @(Get-Calls $world 'StartTask*').Count 'sysprep is niet gestart'
        Assert-Equal 1 @(Get-Calls $world 'UnregisterTask*').Count 'de taak is opgeruimd'
        Assert-Equal 1 @(Get-Calls $world 'RemoveAccount*').Count 'het account is opgeruimd'
        Assert-True ($null -eq $world.Account) 'het account is weg'

        $silent = New-Case 'marker-weg-genegeerd'
        $silentWorld = New-World @{ MarkerRemoveIgnored = $true }
        $silentRun = Invoke-Capture -Case $silent -World $silentWorld -Apply
        Assert-Failure $silentRun 'marker-remove-failed' 'de markering staat er na het weghalen nog'
        Assert-Equal 0 @(Get-Calls $silentWorld 'StartTask*').Count 'ook dan start sysprep niet'

        $back = New-Case 'marker-terug'
        $backWorld = New-World @{ MarkerReappears = $true }
        $backRun = Invoke-Capture -Case $back -World $backWorld -Apply
        Assert-Failure $backRun 'build-marker-left' 'de markering is na de start terug'
        Assert-True ($backRun.Text -match 'FOUT: de markering staat er nog: ') 'de uitvoer noemt de markering'
        Assert-Equal 1 @(Get-Calls $backWorld 'UnregisterTask*').Count 'taak en account zijn toch opgeruimd'

        $late = New-Case 'first-boot-laat'
        $lateWorld = New-World @{ StateFileAfterStart = $true }
        $lateRun = Invoke-Capture -Case $late -World $lateWorld -Apply
        Assert-Failure $lateRun 'rise-state-left' 'er staat iets van een eerste start in state'
        Assert-True ($lateRun.Text -match 'FOUT: er staat iets van een eerste start in state of logs: first-boot\.json') 'de uitvoer noemt het bestand'

        $log = New-Case 'logboek-laat'
        $logWorld = New-World @{ LogFileAfterStart = $true }
        $logRun = Invoke-Capture -Case $log -World $logWorld -Apply
        Assert-Failure $logRun 'rise-state-left' 'ook een logboek van een eerste start telt'
        Assert-True ($logRun.Text -match 'FOUT: er staat iets van een eerste start in state of logs: first-boot\.log') 'de uitvoer noemt het logboek'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: na het opstarten wacht Capture tot de VM 120 seconden draait, begrensd, en alleen met -Apply; een opstarttijd die niet te lezen is, is een waarschuwing' -Action {
        $young = New-Case 'opstarten-119'
        $youngWorld = New-World @{ BootAgeSeconds = 119 }
        $youngRun = Invoke-Capture -Case $young -World $youngWorld -Apply
        Assert-Equal 0 $youngRun.Exit ('119 seconden: ' + $youngRun.Text)
        Assert-True ($youngRun.Text -match 'WACHT: de VM draait pas 119 seconden') '119 seconden is te jong'
        Assert-True ($youngWorld.Sleeps -ge 1) 'er is gewacht'

        $enough = New-Case 'opstarten-120'
        $enoughWorld = New-World @{ BootAgeSeconds = 120 }
        $enoughRun = Invoke-Capture -Case $enough -World $enoughWorld -Apply
        Assert-Equal 0 $enoughRun.Exit ('120 seconden: ' + $enoughRun.Text)
        Assert-True ($enoughRun.Text -notmatch 'WACHT: de VM draait pas') '120 seconden is genoeg: niet gewacht'
        Assert-True ($enoughRun.Text -match 'OK: de VM draait al 120 seconden') 'de uitvoer noemt de tijd'

        $future = New-Case 'opstarten-toekomst'
        $futureWorld = New-World @{ BootAgeSeconds = -50 }
        $futureRun = Invoke-Capture -Case $future -World $futureWorld -Apply
        Assert-Equal 0 $futureRun.Exit ('een opstarttijd in de toekomst (klokverschil): ' + $futureRun.Text)
        Assert-True ($futureWorld.Sleeps -le 60) 'het wachten is begrensd'

        $unreadable = New-Case 'opstarten-onleesbaar'
        $unreadableWorld = New-World @{ BootTimeUnreadable = $true }
        $unreadableRun = Invoke-Capture -Case $unreadable -World $unreadableWorld -Apply
        Assert-Equal 0 $unreadableRun.Exit ('een opstarttijd die niet te lezen is, stopt niets: ' + $unreadableRun.Text)
        Assert-True ($unreadableRun.Text -match 'WAARSCHUWING: de opstarttijd is niet te lezen; het script wacht niet tot de taak RISE First Boot is gestart') 'een waarschuwing'
        Assert-True ($unreadableRun.Text -notmatch 'WACHT: de VM draait pas') 'en geen wachttijd'

        $plan = New-Case 'opstarten-plan'
        $planWorld = New-World @{ BootAgeSeconds = 30 }
        $planRun = Invoke-Capture -Case $plan -World $planWorld
        Assert-Equal 0 $planRun.Exit 'het plan: afsluitcode 0'
        Assert-Equal 0 $planWorld.Sleeps 'een plan wacht niet'
        Assert-True ($planRun.Text -match 'PLAN: wachten tot de VM 120 seconden draait, .* \(nu 30 seconden\)') 'het plan noemt hoe lang de VM draait'
        Assert-True ($planRun.Text -notmatch 'WACHT: ') 'een plan wacht niet'

        $planUnknown = New-Case 'opstarten-plan-onleesbaar'
        $planUnknownRun = Invoke-Capture -Case $planUnknown -World (New-World @{ BootTimeUnreadable = $true })
        Assert-True ($planUnknownRun.Text -match '\(nu onbekend seconden\)') 'het plan met een opstarttijd die niet te lezen is'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: na de herstart wacht Capture hoogstens 300 seconden tot TiWorker.exe stilstaat; blijft hij draaien, dan beslist de controle' -Action {
        $busy = New-Case 'tiworker-bezig'
        $busyWorld = New-World @{ TiWorkerBusySeconds = 60 }
        $busyRun = Invoke-Capture -Case $busy -World $busyWorld -Apply
        Assert-Equal 0 $busyRun.Exit ('TiWorker die nog even bezig is: ' + $busyRun.Text)
        Assert-True ($busyRun.Text -match 'WACHT: TiWorker\.exe \(servicing\) draait; het script wacht hoogstens 300 seconden tot hij stilstaat') 'het script meldt dat het wacht'
        Assert-True ($busyRun.Text -match 'OK: TiWorker\.exe staat stil') 'en dat hij stilstaat'
        Assert-True ($busyRun.Text -match 'CONTROLE geen-openstaande-servicing: OK') 'de controle slaagt daarna'
        Assert-True ($busyWorld.Sleeps -ge 12) 'er is minstens 60 seconden (nepklok) gewacht'
        Assert-True ((Get-LineIndex $busyRun 'WACHT: TiWorker') -lt (Get-LineIndex $busyRun 'CONTROLE proces-64-bit')) 'het wachten gaat aan de controles vooraf'

        $stuck = New-Case 'tiworker-blijft'
        $stuckWorld = New-World @{ TiWorker = $true }
        $stuckRun = Invoke-Capture -Case $stuck -World $stuckWorld -Apply
        Assert-Failure $stuckRun 'servicing-pending' 'TiWorker blijft draaien'
        Assert-True ($stuckRun.Text -match 'WAARSCHUWING: TiWorker\.exe draait nog; de controle geen-openstaande-servicing beslist') 'na de wachttijd een waarschuwing'
        Assert-True ($stuckWorld.Sleeps -ge 60) 'de wachttijd is 60 keer 5 seconden'
        Assert-Equal 0 @($stuckWorld.Calls).Count 'er is niets veranderd'

        $plan = New-Case 'tiworker-plan'
        $planWorld = New-World @{ TiWorkerBusySeconds = 60 }
        $planRun = Invoke-Capture -Case $plan -World $planWorld
        Assert-Equal 0 $planWorld.Sleeps 'een plan wacht niet'
        Assert-True ($planRun.Text -match 'CONTROLE geen-openstaande-servicing: FOUT servicing-pending \(TiWorker draait\)') 'het plan meldt de servicing'

        $none = New-Case 'tiworker-stil'
        $noneRun = Invoke-Capture -Case $none -World (New-World) -Apply
        Assert-True ($noneRun.Text -notmatch 'TiWorker\.exe \(servicing\)') 'zonder TiWorker geen melding'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: de echte haken van de markering (schrijven, bestaan, weghalen) en van de opstarttijd werken op een tijdelijke map' -Action {
        # De standaardhaken van het script zelf, zonder het script te draaien: de functie New-DefaultProvider uit de tekst van het script.
        $tokens = $null
        $parseErrors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($captureScript, [ref] $tokens, [ref] $parseErrors)
        $definition = $tree.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'New-DefaultProvider' }, $true)
        Assert-True ($null -ne $definition) 'New-DefaultProvider staat in het script'
        . ([scriptblock]::Create($definition.Extent.Text))
        $defaults = New-DefaultProvider

        $directory = Join-Path $workspace 'echte-haken'
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
        $path = Join-Path $directory 'build-vm.marker'
        Assert-True (-not [bool] (& $defaults['MarkerExists'] $path)) 'eerst is er geen markering'
        & $defaults['WriteMarker'] $path ("RISE-BUILD-VM 1`r`nregel`r`n")
        Assert-True ([bool] (& $defaults['MarkerExists'] $path)) 'na het schrijven bestaat ze'
        Assert-Equal ("RISE-BUILD-VM 1`r`nregel`r`n") ([IO.File]::ReadAllText($path)) 'met de tekst die is meegegeven'
        Assert-True (@([IO.File]::ReadAllBytes($path) | Where-Object { $_ -gt 127 }).Count -eq 0) 'ASCII, zonder BOM'
        & $defaults['WriteMarker'] $path 'nieuw'
        Assert-Equal 'nieuw' ([IO.File]::ReadAllText($path)) 'een tweede keer schrijven overschrijft'
        & $defaults['RemoveMarker'] $path
        Assert-True (-not [bool] (& $defaults['MarkerExists'] $path)) 'na het weghalen is ze weg'
        & $defaults['RemoveMarker'] $path
        Assert-True $true 'weghalen zonder markering is geen fout'

        New-Item -ItemType Directory -Path $path | Out-Null
        Assert-True ([bool] (& $defaults['MarkerExists'] $path)) 'een map met die naam telt ook als markering'
        & $defaults['RemoveMarker'] $path
        Assert-True (-not [bool] (& $defaults['MarkerExists'] $path)) 'een lege map wordt weggehaald'
        New-Item -ItemType Directory -Path $path | Out-Null
        [IO.File]::WriteAllText((Join-Path $path 'x.txt'), 'x')
        Assert-Throws { & $defaults['RemoveMarker'] $path } '.' 'een map met inhoud wordt niet recursief verwijderd'
        Assert-True ([bool] (& $defaults['MarkerExists'] $path)) 'en blijft staan'

        $boot = & $defaults['GetBootTime']
        Assert-True ($boot -is [DateTimeOffset]) 'de opstarttijd is een DateTimeOffset'
        $age = ([DateTimeOffset]::Now - $boot).TotalSeconds
        Assert-True ($age -gt 0 -and $age -lt (3650 * 86400)) 'en ligt in het verleden'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: een stap vooraf die mislukt (dienst, Store, proxy, Panther) geeft een fout voordat er een account is' -Action {
        $case = New-Case 'dienst'
        $world = New-World @{ StopFails = @('wuauserv') }
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Failure $run 'service-stop-wuauserv' 'wuauserv stopt niet'
        Assert-Equal 0 @(Get-Calls $world 'CreateAccount*').Count 'geen account'
        Assert-Equal 0 @(Get-Calls $world 'RegisterTask*').Count 'geen taak'

        $case = New-Case 'dienst-stil'
        $world = New-World @{ StopIgnored = @('usosvc') }
        Assert-Failure (Invoke-Capture -Case $case -World $world -Apply) 'service-stop-usosvc' 'usosvc blijft draaien na de stop'

        $case = New-Case 'store'
        $world = New-World @{ StoreFails = $true }
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Failure $run 'store-policy-failed' 'het schrijven van de Store-autoupdate mislukt'
        Assert-Equal 0 @(Get-Calls $world 'CreateAccount*').Count 'geen account na een fout in de Store-stap'
        Assert-Failure (Invoke-Capture -Case (New-Case 'store-stil') -World (New-World @{ StoreIgnored = $true }) -Apply) 'store-policy-failed' 'de waarde blijft niet staan'

        $case = New-Case 'proxy'
        $world = New-World @{ WinHttpFails = $true }
        Assert-Failure (Invoke-Capture -Case $case -World $world -Apply) 'winhttp-reset-failed' 'netsh mislukt'
        Assert-Equal 0 @(Get-Calls $world 'CreateAccount*').Count 'geen account na een fout in de proxystap'

        $case = New-Case 'panther'
        $world = New-World
        $locked = [System.IO.File]::Open((Join-Path $case.Windows 'Panther\setupact.log'), [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
        try { $run = Invoke-Capture -Case $case -World $world -Apply } finally { $locked.Dispose() }
        Assert-Failure $run 'cleanup-panther' 'een bestand in Panther is in gebruik'
        Assert-Equal 0 @(Get-Calls $world 'CreateAccount*').Count 'geen account als Panther blijft staan'

        $case = New-Case 'temp-in-gebruik'
        $world = New-World
        $locked = [System.IO.File]::Open((Join-Path $case.Windows 'Temp\a.tmp'), [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
        try { $run = Invoke-Capture -Case $case -World $world -Apply } finally { $locked.Dispose() }
        Assert-Equal 0 $run.Exit ('een bestand in Temp dat in gebruik is, is geen fout: ' + $run.Text)
        Assert-True ($run.Text -match 'OK: Temp: 1 gewist, 1 in gebruik') 'het wordt geteld'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: een fout bij het account, de taak of sysprep geeft een code en ruimt taak, profiel en account toch op' -Action {
        $account = New-Case 'account'
        $world = New-World @{ AccountCreateFails = $true }
        $run = Invoke-Capture -Case $account -World $world -Apply
        Assert-Failure $run 'account-create-failed' 'het account maken mislukt'
        Assert-Equal 0 @(Get-Calls $world 'RegisterTask*').Count 'dan ook geen taak'

        $group = New-Case 'groep'
        $world = New-World @{ AccountGroupFails = $true }
        $run = Invoke-Capture -Case $group -World $world -Apply
        Assert-Failure $run 'account-create-failed' 'het account is gemaakt maar geen beheerder'
        Assert-True ($null -eq $world.Account) 'het half gemaakte account is opgeruimd'
        Assert-Equal 1 @(Get-Calls $world 'RemoveAccount*').Count 'het account is verwijderd'

        $register = New-Case 'registreren'
        $world = New-World @{ RegisterFails = $true }
        Assert-Failure (Invoke-Capture -Case $register -World $world -Apply) 'task-register-failed' 'registreren mislukt'
        Assert-True ($null -eq $world.Account) 'het account is opgeruimd na een mislukte taak'
        Assert-Failure (Invoke-Capture -Case (New-Case 'registreren-stil') -World (New-World @{ RegisterIgnored = $true }) -Apply) 'task-register-failed' 'de taak staat er na het registreren niet'

        $start = New-Case 'starten'
        $world = New-World @{ StartFails = $true }
        Assert-Failure (Invoke-Capture -Case $start -World $world -Apply) 'task-start-failed' 'starten mislukt'
        Assert-True ($null -eq $world.Account -and -not $world.Tasks.ContainsKey('RISE Sysprep')) 'account en taak zijn opgeruimd na een mislukte start'

        $never = New-Case 'nooit-gestart'
        $world = New-World @{ StartIgnored = $true }
        $before = $world.Now
        $run = Invoke-Capture -Case $never -World $world -Apply
        Assert-Failure $run 'task-not-started' 'de taak start niet'
        $waited = ($world.Now - $before).TotalSeconds
        Assert-True ($waited -ge 90 -and $waited -le 100) ('na 90 seconden opgegeven (nepklok): ' + $waited)
        Assert-True ($null -eq $world.Account -and -not $world.Tasks.ContainsKey('RISE Sysprep')) 'account en taak zijn opgeruimd'

        $failed = New-Case 'sysprep-faalt'
        $lines = @(1..40 | ForEach-Object { '2026-12-22 12:00:' + $_.ToString('00') + ', Error SYSPRP regel ' + $_ + ' ' + ('x' * 150) })
        $lines += '2026-12-22 12:01:00, Error SYSPRP Package Microsoft.Example_1.0_x64__8wekyb3d8bbwe was installed for a user, but not provisioned for all users. Failed 0x80073cf2 caf' + [char] 0x00E9
        $lines += '2026-12-22 12:01:01, Error SYSPRP Package Contoso.Voorbeeld_2.1.0.0_neutral_~_8wekyb3d8bbwe: 0x80073cf2'
        $actLines = @(1..30 | ForEach-Object { '2026-12-22 12:00:' + $_.ToString('00') + ', Info SYSPRP activiteit ' + $_ + ' ' + ('y' * 120) })
        $actLines += '2026-12-22 12:01:02, Info SYSPRP Sysprep klaar met fout'
        $world = New-World @{ Outcome = 'fail'; SetupErr = $lines; SetupAct = $actLines }
        $run = Invoke-Capture -Case $failed -World $world -Apply
        Assert-Failure $run 'sysprep-failed' 'sysprep eindigt zonder ImageState'
        $tail = @($run.Lines | Where-Object { $_.StartsWith('SETUPERR: ') })
        Assert-True ($tail.Count -ge 1) 'de laatste regels van setuperr.log staan in de uitvoer'
        $tailChars = 0
        foreach ($line in $tail) { $tailChars += $line.Length }
        Assert-True ($tailChars -le 600) ('hoogstens 600 tekens: ' + $tailChars)
        Assert-True ($tail[$tail.Count - 1] -match '0x80073cf2$') 'de laatste regel van het logboek staat er als laatste'
        $act = @($run.Lines | Where-Object { $_.StartsWith('SETUPACT: ') })
        $actChars = 0
        foreach ($line in $act) { $actChars += $line.Length }
        Assert-True ($act.Count -ge 1 -and $actChars -le 600) ('de staart van setupact.log: hoogstens 600 tekens, nu ' + $actChars)
        Assert-True ($act[$act.Count - 1] -match 'Sysprep klaar met fout$') 'de laatste regel van setupact.log staat er als laatste'
        Assert-True ($run.Lines -contains 'APPX: Microsoft.Example_1.0_x64__8wekyb3d8bbwe') 'het pakket uit de regel met 0x80073cf2 staat in de uitvoer'
        Assert-True ($run.Lines -contains 'APPX: Contoso.Voorbeeld_2.1.0.0_neutral_~_8wekyb3d8bbwe') 'ook een pakket met een resource-id met een tilde'
        Assert-True ($run.Lines[$run.Lines.Count - 2].StartsWith('SETUPACT: ') -or $run.Lines[$run.Lines.Count - 2].StartsWith('APPX: ')) 'de logboeken staan vlak voor de resultaatregel, dus ze blijven bij een ingekorte uitvoer'
        Assert-True ($run.Text -match 'SYSPREP: de taak is geeindigd met resultaat 0x1') 'het resultaat van de taak staat erbij'
        Assert-True ($null -eq $world.Account -and $null -eq $world.Profile -and -not $world.Tasks.ContainsKey('RISE Sysprep')) 'account, profiel en taak zijn opgeruimd'

        $quiet = New-Case 'sysprep-faalt-zonder-logboek'
        $noLog = New-World @{ Outcome = 'fail' }
        $quietRun = Invoke-Capture -Case $quiet -World $noLog -Apply
        Assert-Failure $quietRun 'sysprep-failed' 'sysprep faalt zonder iets in de logboeken'
        Assert-Equal 0 @($quietRun.Lines | Where-Object { $_.StartsWith('APPX: ') }).Count 'geen pakketten zonder regels met 0x80073cf2'

        $hang = New-Case 'sysprep-hangt'
        $world = New-World @{ Outcome = 'hang'; ProcessSeconds = 5000; SetupErr = @('Error SYSPRP hangt') }
        $before = $world.Now
        $run = Invoke-Capture -Case $hang -World $world -Apply
        Assert-Failure $run 'sysprep-timeout' 'sysprep hangt'
        $waited = ($world.Now - $before).TotalSeconds
        Assert-True ($waited -ge 1200 -and $waited -le 1300) ('na 20 minuten opgegeven (nepklok): ' + $waited)
        Assert-Equal 1 @(Get-Calls $world 'StopTask*').Count 'de taak die nog draait is gestopt'
        Assert-True ($null -eq $world.Account -and $null -eq $world.Profile -and -not $world.Tasks.ContainsKey('RISE Sysprep')) 'account, profiel en taak zijn opgeruimd'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: een opruimfout geeft ok:false, ook als sysprep slaagde; het profiel wordt opnieuw geprobeerd' -Action {
        $case = New-Case 'opruimen-account'
        $world = New-World @{ AccountRemoveFails = $true }
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Failure $run 'cleanup-account' 'het account verdwijnt niet'
        Assert-Equal $targetState $world.ImageState 'sysprep zelf was gelukt'
        Assert-True ($run.Text -match 'FOUT: het account verwijderen mislukte') 'de uitvoer zegt wat er niet lukte'

        $case = New-Case 'opruimen-stil'
        $world = New-World @{ AccountRemoveIgnored = $true }
        Assert-Failure (Invoke-Capture -Case $case -World $world -Apply) 'cleanup-account' 'het account staat er na het verwijderen nog'

        $case = New-Case 'opruimen-taak'
        $world = New-World @{ UnregisterFails = $true }
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Failure $run 'cleanup-task' 'de taak verdwijnt niet'
        Assert-True ($null -eq $world.Account) 'het account wordt toch verwijderd'

        $case = New-Case 'profiel-later'
        $world = New-World @{ CreatesProfile = $true; ProfileRemoveFailures = 2 }
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Equal 0 $run.Exit ('het profiel is bij de derde poging weg: ' + $run.Text)
        Assert-Equal 3 @(Get-Calls $world 'RemoveProfile S-*').Count 'drie pogingen'
        Assert-True ($run.Text -match 'OK: profiel van het tijdelijke account verwijderd \(poging 3 van 3\)') 'de uitvoer zegt hoe het ging'
        Assert-True ($null -eq $world.Profile -and $null -eq $world.Account) 'profiel en account zijn weg'

        # Gemeten op de runner (ook als SYSTEM, met een opgeslagen wachtwoord en met S4U): het profiel blijft geladen en is niet te verwijderen.
        # Dat is een WAARSCHUWING: account, taak en ImageState zijn goed; de eerste start van de examen-VM verwijdert het verweesde profiel.
        $case = New-Case 'profiel-nooit'
        $world = New-World @{ CreatesProfile = $true; ProfileRemoveFailures = 99 }
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Equal 0 $run.Exit ('een profiel dat blijft staan is een waarschuwing, geen mislukking: ' + $run.Text)
        Assert-Equal ('RISE-CAPTURE {"ok":true,"state":"' + $targetState + '","strategy":"Account"}') $run.Last 'de laatste regel is een succes'
        Assert-Equal 3 @(Get-Calls $world 'RemoveProfile S-*').Count 'drie pogingen'
        Assert-True ($run.Text -match ('Het profiel van het tijdelijke account staat er nog: ' + [regex]::Escape($profileFolder) + ' \(geladen True; Delete: profiel is in gebruik\)')) 'de uitvoer noemt de map en de foutmelding'
        Assert-True ($run.Text -match 'WAARSCHUWING: het profiel van rise-sysprep blijft als losse map in het image staan; de eerste start van de examen-VM verwijdert het en de probe controleert dat \(captureLeftoverProfile\)') 'een duidelijke waarschuwing met de vervolgstap'
        Assert-True ($run.Text -match 'OK: na het opruimen is ImageState nog IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE, markering weg, state en logs schoon, geen rise-account; profiel van rise-sysprep blijft staan \(eerste start ruimt het op\)') 'de eindcontrole noemt het profiel dat blijft staan'
        Assert-True ($null -eq $world.Account -and -not $world.Tasks.ContainsKey('RISE Sysprep')) 'account en taak zijn toch verwijderd'
        Assert-True ($null -ne $world.Profile) 'het profiel staat er nog (de nepwereld laat het niet los)'

        # Met -RequireProfileRemoval is hetzelfde een mislukking.
        $case = New-Case 'profiel-nooit-streng'
        $world = New-World @{ CreatesProfile = $true; ProfileRemoveFailures = 99 }
        $run = Invoke-Capture -Case $case -World $world -Apply -Extra @{ RequireProfileRemoval = $true }
        Assert-Failure $run 'cleanup-profile' 'met -RequireProfileRemoval is een profiel dat blijft staan een mislukking'
        Assert-True ($run.Text -match 'FOUT: het profiel van rise-sysprep staat er nog') 'de uitvoer zegt het'
        Assert-True ($run.Text -notmatch 'WAARSCHUWING') 'dan geen waarschuwing'
        Assert-True ($null -eq $world.Account -and -not $world.Tasks.ContainsKey('RISE Sysprep')) 'account en taak zijn toch verwijderd'

        # S4U is een gemeten alternatief voor het logontype: de taak wordt met S4U geregistreerd (het wachtwoord gaat mee) en de rest is gelijk.
        $case = New-Case 'logontype-s4u'
        $world = New-World @{ CreatesProfile = $true }
        $run = Invoke-Capture -Case $case -World $world -Apply -Extra @{ TaskLogonType = 'S4U' }
        Assert-Equal 0 $run.Exit ('S4U: ' + $run.Text)
        Assert-Equal 'S4U' ([string] $world.RegisterLogonTypes[0]) 'de taak is met het logontype S4U geregistreerd'
        Assert-True (([string] $world.Registered['RISE Sysprep']).Contains('<LogonType>S4U</LogonType>')) 'de XML heeft het logontype S4U'
        Assert-Equal $world.CreatePasswords[0] $world.RegisterPasswords[0] 'het wachtwoord gaat ook bij S4U mee (Learn: voor een ander account vraagt de Taakplanner erom)'
        Assert-Equal 1 @(Get-Calls $world 'RemoveProfile S-*').Count 'het profiel is verwijderd'
        Assert-True ($null -eq $world.Profile -and $null -eq $world.Account) 'profiel en account zijn weg'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: sysprep dat na ImageState nog draait, is een mislukking (sysprep-still-running); een late afloop, een resultaat dat niet 0 is of niet te lezen is, ook' -Action {
        # ImageState is bereikt maar de taak blijft draaien: nooit een succes, en er wordt niets gestopt of verwijderd.
        $case = New-Case 'nog-bezig'
        $world = New-World @{ Outcome = 'still-running' }
        $before = $world.Now
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Failure $run 'sysprep-still-running' 'sysprep draait nog na ImageState'
        $waited = ($world.Now - $before).TotalSeconds
        Assert-True ($waited -ge 140 -and $waited -le 170) ('30 seconden sysprep en 120 seconden respijt (nepklok): ' + $waited)
        Assert-Equal 0 @(Get-Calls $world 'StopTask*').Count 'de taak is niet gestopt'
        Assert-Equal 0 @(Get-Calls $world 'UnregisterTask*').Count 'de taak is niet verwijderd'
        Assert-Equal 0 @(Get-Calls $world 'RemoveAccount*').Count 'het account is niet verwijderd'
        Assert-True ($null -ne $world.Account -and $world.Tasks.ContainsKey('RISE Sysprep')) 'account en taak staan er nog'
        Assert-True ($run.Text -match 'SYSPREP: ImageState is bereikt maar de taak of sysprep draait na 120 seconden nog; er wordt niets gestopt') 'de uitvoer zegt wat er aan de hand is'
        Assert-True ($run.Text -match 'WAARSCHUWING: de taak RISE Sysprep en het account rise-sysprep blijven staan; leg deze VM niet vast') 'de uitvoer waarschuwt'

        # Het proces sysprep draait nog nadat de taak klaar is (en ImageState bereikt is).
        $case = New-Case 'proces-blijft'
        $world = New-World @{ ProcessSeconds = 600 }
        Assert-Failure (Invoke-Capture -Case $case -World $world -Apply) 'sysprep-still-running' 'het proces sysprep blijft draaien'
        Assert-Equal 0 @(Get-Calls $world 'RemoveAccount*').Count 'ook dan niets verwijderd'

        # Een late afloop binnen de respijt is gewoon een succes.
        $case = New-Case 'late-afloop'
        $world = New-World @{ EndSeconds = 45; ProcessSeconds = 60 }
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Equal 0 $run.Exit ('de taak en het proces eindigen binnen de respijt: ' + $run.Text)
        Assert-Equal ('RISE-CAPTURE {"ok":true,"state":"' + $targetState + '","strategy":"Account"}') $run.Last 'een succes'
        Assert-Equal 0 @(Get-Calls $world 'StopTask*').Count 'er is niets gestopt'

        # Het resultaat van de taak moet leesbaar 0 zijn.
        $case = New-Case 'resultaat-niet-nul'
        $world = New-World @{ FinalResult = 5 }
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Failure $run 'sysprep-failed' 'ImageState is bereikt maar het resultaat van de taak is 5'
        Assert-True ($run.Text -match 'SYSPREP: ImageState is bereikt maar de taak is geeindigd met resultaat 0x5') 'het resultaat staat in de uitvoer'
        Assert-True ($null -eq $world.Account -and -not $world.Tasks.ContainsKey('RISE Sysprep')) 'account en taak zijn dan wel opgeruimd'

        $case = New-Case 'resultaat-onleesbaar'
        $world = New-World @{ ResultUnreadable = $true }
        $before = $world.Now
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Failure $run 'task-result-unreadable' 'het resultaat van de taak is niet te lezen'
        Assert-True ((($world.Now - $before).TotalSeconds) -lt 200) 'het wachten op een resultaat is begrensd'
        Assert-True ($run.Text -match 'SYSPREP: het resultaat van de taak is niet te lezen \(onleesbaar\)') 'de uitvoer zegt het'
        Assert-True ($null -eq $world.Account) 'het account is opgeruimd'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: de waarde SSLCertificateSHA1Hash onder RDP-Tcp gaat vlak voor sysprep weg, alleen als ze bestaat' -Action {
        $case = New-Case 'rdp'
        $world = New-World @{ RdpHash = 'aanwezig' }
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Equal 0 $run.Exit ('de waarde is verwijderd: ' + $run.Text)
        Assert-Equal 1 @(Get-Calls $world 'RemoveRegistryValue*').Count 'een keer verwijderd'
        Assert-Equal 'RemoveRegistryValue SSLCertificateSHA1Hash' @(Get-Calls $world 'RemoveRegistryValue*')[0] 'de goede waarde'
        Assert-True ($null -eq $world.RdpHash) 'de waarde is weg'
        Assert-True ($run.Text -match 'OK: de waarde SSLCertificateSHA1Hash onder RDP-Tcp is verwijderd') 'de uitvoer meldt het'
        $order = @($world.Calls | Where-Object { $_ -like 'RemoveRegistryValue*' -or $_ -like 'CreateAccount*' -or $_ -like 'ResetWinHttpProxy' })
        Assert-Equal 'ResetWinHttpProxy,RemoveRegistryValue SSLCertificateSHA1Hash,CreateAccount rise-sysprep' ($order -join ',') 'na de proxy en vlak voor het account en sysprep'

        $absent = New-Case 'rdp-afwezig'
        $absentWorld = New-World
        $absentRun = Invoke-Capture -Case $absent -World $absentWorld -Apply
        Assert-Equal 0 $absentRun.Exit 'zonder waarde is er niets te verwijderen'
        Assert-Equal 0 @(Get-Calls $absentWorld 'RemoveRegistryValue*').Count 'dan wordt er niets verwijderd'
        Assert-True ($absentRun.Text -match 'OK: de waarde SSLCertificateSHA1Hash onder RDP-Tcp bestond niet') 'de uitvoer meldt dat ze er niet was'

        $fails = New-Case 'rdp-fout'
        $failsWorld = New-World @{ RdpHash = 'aanwezig'; RdpRemoveFails = $true }
        Assert-Failure (Invoke-Capture -Case $fails -World $failsWorld -Apply) 'rdp-certificate-failed' 'het verwijderen mislukt'
        Assert-Equal 0 @(Get-Calls $failsWorld 'CreateAccount*').Count 'dan is er geen account gemaakt'

        $stays = New-Case 'rdp-blijft'
        $staysWorld = New-World @{ RdpHash = 'aanwezig'; RdpRemoveIgnored = $true }
        Assert-Failure (Invoke-Capture -Case $stays -World $staysWorld -Apply) 'rdp-certificate-failed' 'de waarde staat er na het verwijderen nog'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: na het opruimen moet ImageState nog kloppen en mag er geen rise-account of -profiel bestaan; resten van een eerdere run blokkeren vooraf' -Action {
        $case = New-Case 'eind-state'
        $world = New-World @{ BreakStateOnCleanup = $true }
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Failure $run 'image-state-changed' 'ImageState is na het opruimen anders'
        Assert-True ($run.Text -match 'FOUT: na het opruimen is ImageState IMAGE_STATE_UNDEPLOYABLE') 'de uitvoer noemt de staat'

        $case = New-Case 'eind-account'
        $world = New-World @{ OtherAccountAfterCleanup = $true }
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Failure $run 'rise-account-left' 'er staat na het opruimen nog een rise-account'
        Assert-True ($run.Text -match 'FOUT: er staat nog een account: rise-student') 'de uitvoer noemt het account'

        $case = New-Case 'eind-profiel-eigen'
        $world = New-World @{ ProfileFolderAfterStart = $true }
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Equal 0 $run.Exit ('een profielmap van het eigen account blijft toegestaan: ' + $run.Text)
        Assert-True ($run.Text -match 'profiel van rise-sysprep blijft staan \(eerste start ruimt het op\)') 'de eindcontrole noemt het'
        Assert-True ($null -eq $world.Account) 'het account is wel verwijderd'

        $case = New-Case 'eind-profiel-vreemd'
        $foreignFolder = Join-Path (Join-Path 'C:\' 'Users') 'rise-student'
        $world = New-World @{ ProfileFolderAfterStart = $true; ProfilePath = $foreignFolder }
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Failure $run 'rise-profile-left' 'er staat na het opruimen nog de profielmap van een ander rise-account'
        Assert-True ($run.Text -match ('FOUT: er staat nog een profiel: ' + [regex]::Escape($foreignFolder))) 'de uitvoer noemt de map'
        Assert-True ($null -eq $world.Account) 'het account is wel verwijderd'

        $case = New-Case 'eind-profiel-streng'
        $world = New-World @{ ProfileFolderAfterStart = $true }
        $run = Invoke-Capture -Case $case -World $world -Apply -Extra @{ RequireProfileRemoval = $true }
        Assert-Failure $run 'rise-profile-left' 'met -RequireProfileRemoval telt ook de profielmap van het eigen account'
        Assert-True ($run.Text -match ('FOUT: er staat nog een profiel: ' + [regex]::Escape($profileFolder))) 'de uitvoer noemt de map'

        $case = New-Case 'eind-lijst'
        $world = New-World @{ RiseListThrows = $true }
        $before = Get-Tree $case.Directory
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Failure $run 'rise-leftovers-unknown' 'de lijst met rise-accounts is niet te lezen: dat blokkeert vooraf'
        Assert-TreeUnchanged $before $case.Directory 'de lijst is niet te lezen'
        Assert-Equal 0 @($world.Calls).Count 'er is niets veranderd'

        # Resten van een andere run of van een student blokkeren voordat er iets verandert; het eigen account en profiel van een vorige run niet.
        $case = New-Case 'rest-account'
        $world = New-World @{ ExtraAccounts = @('rise-student') }
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Failure $run 'rise-leftovers-present' 'een ander rise-account blokkeert'
        Assert-True ($run.Text -match 'CONTROLE geen-rise-resten: FOUT rise-leftovers-present \(account rise-student\)') 'de controle noemt het account'
        Assert-Equal 0 @($world.Calls).Count 'er is niets veranderd'

        $case = New-Case 'rest-profiel'
        $world = New-World @{ ExtraProfiles = @((Join-Path (Join-Path 'C:\' 'Users') 'rise-student.TESTPC')) }
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Failure $run 'rise-leftovers-present' 'een profielmap van een ander rise-account blokkeert'
        Assert-True ($run.Text -match 'profiel rise-student.TESTPC') 'de controle noemt het profiel'

        $case = New-Case 'rest-eigen-profiel-zonder-account'
        $world = New-World @{ ExtraProfiles = @($profileFolder) }
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Failure $run 'rise-leftovers-present' 'de profielmap van het eigen account zonder dat het account bestaat, blokkeert'

        $case = New-Case 'rest-eigen'
        $world = New-World @{ Account = @{ Name = $accountName; Sid = $accountSid }; Profile = [pscustomobject]@{ LocalPath = ($profileFolder + '.TESTPC'); Loaded = $false } }
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Equal 0 $run.Exit ('het eigen account en een eigen profiel met een achtervoegsel van een vorige run blokkeren niet: ' + $run.Text)
        Assert-True ($null -eq $world.Profile -and $null -eq $world.Account) 'ze worden bij het begin opgeruimd'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: een onverwachte fout toont het wachtwoord nooit' -Action {
        $case = New-Case 'geheim'
        $world = New-World @{ ThrowOnGetTask = $true }
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Equal 1 $run.Exit 'afsluitcode 1'
        Assert-True ($run.Text -match 'FOUT: .*\*\*\*') 'de foutmelding staat er, met *** voor het wachtwoord'
        Assert-True ($world.CreatePasswords.Count -eq 1 -and -not $run.Text.Contains([string] $world.CreatePasswords[0])) 'het wachtwoord staat nergens in de uitvoer'
        Assert-True ($run.Last -match '^RISE-CAPTURE \{"ok":false,"reason":"[a-z0-9-]{1,48}","strategy":"Account"\}$') 'de laatste regel is een foutregel, met de strategie'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: ongeldige parameters en een onbekende provider geven een foutregel en wijzigen niets' -Action {
        $cases = @(
            @{ Reason = 'invalid-task-name'; Extra = @{ TaskName = 'a;b' } },
            @{ Reason = 'invalid-task-name'; Extra = @{ TaskName = 'RISE First Boot' } },
            @{ Reason = 'invalid-task-name'; Extra = @{ TaskName = 'Sysprep' } },
            @{ Reason = 'invalid-account-name'; Extra = @{ AccountName = 'Administrator' } },
            @{ Reason = 'invalid-account-name'; Extra = @{ AccountName = 'rise-' } },
            @{ Reason = 'invalid-account-name'; Extra = @{ AccountName = 'rise-Sysprep' } },
            @{ Reason = 'invalid-account-name'; Extra = @{ AccountName = 'rise-sysprepsysprep1' } },
            @{ Reason = 'invalid-root'; Extra = @{ Root = (Join-Path $workspace 'ergens') } },
            @{ Reason = 'invalid-staging-root'; Extra = @{ StagingRoot = (Join-Path $workspace 'ergens') } },
            @{ Reason = 'invalid-temp-directory'; Extra = @{ TempDirectory = @('C:\') } },
            @{ Reason = 'provider-unknown'; Extra = @{ Providers = @{ Onbekend = { } } } }
        )
        $index = 0
        foreach ($entry in $cases) {
            $index++
            $case = New-Case ('ongeldig-' + $index)
            $world = New-World
            $before = Get-Tree $case.Directory
            $run = Invoke-Capture -Case $case -World $world -Apply -Extra $entry.Extra
            Assert-Failure $run $entry.Reason $entry.Reason
            Assert-TreeUnchanged $before $case.Directory $entry.Reason
            Assert-Equal 0 @($world.Calls).Count ($entry.Reason + ': niets veranderd')
        }
        $case = New-Case 'ongeldig-temp-windows'
        $run = Invoke-Capture -Case $case -World (New-World) -Apply -Extra @{ TempDirectory = @($case.Windows) }
        Assert-Failure $run 'invalid-temp-directory' 'de Windows-map is geen tijdelijke map'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: tijdens het wachten komt elke 30 seconden een statusregel in de uitvoer en in het statusbestand; het bestand gaat weg bij een geslaagde capture en blijft bij een mislukking' -Action {
        $pattern = '^WACHT: ([0-9]+) s, ImageState (\S+), taak (\S+)/(\S+), sysprep-proces ([0-9]+|onleesbaar)( \(CPU [0-9.]+ s, threads [0-9]+, start [0-9]{2}:[0-9]{2}:[0-9]{2}\))?, kinderen (\S+), setupact (-|[0-9]+/[0-9]+), setuperr (-|[0-9]+/[0-9]+)$'
        $case = New-Case 'status-ok'
        $statusPath = Join-Path $case.Windows 'Temp\rise-capture-status.log'
        $world = New-World @{ RunSeconds = 100; EndSeconds = 10 }
        $run = Invoke-Capture -Case $case -World $world -Apply -Extra @{ StartGraceSeconds = 300 }
        Assert-Equal 0 $run.Exit ('afsluitcode 0: ' + $run.Text)
        $status = @(Get-StatusLine $run)
        Assert-Equal '0,30,60,90' (($status | ForEach-Object { [regex]::Match($_, '^WACHT: ([0-9]+) s').Groups[1].Value }) -join ',') 'de eerste statusregel meteen, dan elke 30 seconden'
        foreach ($line in $status) {
            Assert-True ($line -cmatch $pattern) ('het formaat van de statusregel: ' + $line)
            Assert-True ($line.Length -le 230) 'hoogstens 230 tekens'
            Assert-True ($line -cmatch '\A[\x20-\x7E]*\z') 'ASCII'
        }
        Assert-True ($status[0].StartsWith('WACHT: 0 s, ImageState IMAGE_STATE_COMPLETE, taak Running/0x41303, sysprep-proces 0, kinderen -, setupact -, setuperr -')) ('de eerste regel: ' + $status[0])
        Assert-Equal ($status -join "`n") (@($world.StatusLines) -join "`n") 'dezelfde regels gaan naar het statusbestand'
        Assert-True (-not (Test-Path -LiteralPath $statusPath)) 'het statusbestand is weg na een geslaagde capture'
        Assert-True ($world.Removed -contains $statusPath) 'het statusbestand is via de provider verwijderd'
        Assert-True ($run.Text -notmatch 'STATUSBESTAND:') 'bij een succes geen verwijzing naar het statusbestand'

        # Een hangende sysprep: het statusbestand heeft alle regels (de uitvoer is in het midden ingekort) en blijft staan.
        $hangCase = New-Case 'status-hangt'
        $hangPath = Join-Path $hangCase.Windows 'Temp\rise-capture-status.log'
        $hangWorld = New-World @{ Outcome = 'hang'; ProcessSeconds = 5000 }
        $hang = Invoke-Capture -Case $hangCase -World $hangWorld -Apply
        Assert-Failure $hang 'sysprep-timeout' 'sysprep hangt'
        $fileLines = @([IO.File]::ReadAllLines($hangPath))
        Assert-True ($fileLines.Count -ge 40) ('het statusbestand heeft de regels van 20 minuten: ' + $fileLines.Count)
        Assert-Equal $hangWorld.StatusLines.Count $fileLines.Count 'het bestand heeft elke statusregel'
        Assert-True ((Get-StatusLine $hang).Count -lt $fileLines.Count) 'de uitvoer is in het midden ingekort, het bestand niet'
        Assert-True ($hang.Text -match 'STATUSBESTAND: .*rise-capture-status\.log \(blijft staan') 'de uitvoer noemt het statusbestand'
        Assert-True ($hang.Text -match '\.\.\. \(uitvoer ingekort\)') 'de uitvoer is ingekort'
        $early = Invoke-Capture -Case (New-Case 'status-vroeg') -World (New-World @{ RegisterFails = $true }) -Apply
        Assert-Failure $early 'task-register-failed' 'de taak registreren mislukt'
        Assert-True ($early.Text -notmatch 'STATUSBESTAND:') 'zonder wachtlus geen verwijzing naar een statusbestand'

        # Wat de statusregel laat zien: het proces, zijn kinderen en de logboeken.
        $detail = New-Case 'status-details'
        $child = [pscustomobject]@{ Name = 'dism'; ProcessId = 5000; ParentProcessId = 4242; SessionId = 0; ThreadCount = 4; StartTime = [DateTime]::Parse('2026-12-22T11:59:00'); CpuSeconds = 1.0; WorkingSetMB = 20 }
        $detailWorld = New-World @{ RunSeconds = 100; ProcessSeconds = 40; Processes = @($child); PantherAtStart = @{ 'setupact.log' = ('x' * 500); 'setuperr.log' = '' } }
        $detailRun = Invoke-Capture -Case $detail -World $detailWorld -Apply
        Assert-Equal 0 $detailRun.Exit ('met een proces en logboeken: ' + $detailRun.Text)
        $busy = @(Get-StatusLine $detailRun | Where-Object { $_ -cmatch 'sysprep-proces 1 \(CPU 12\.5 s, threads 14, start [0-9:]{8}\), kinderen dism, setupact 500/[0-9]+, setuperr 0/[0-9]+$' })
        Assert-True ($busy.Count -ge 3) ('de statusregels met het proces, het kind en de logboeken: ' + $busy.Count)

        # Een bron die niet te lezen is, stopt de wachtlus niet; een statusbestand dat niet te schrijven is, geeft een waarschuwing (een keer).
        $broken = New-Case 'status-onleesbaar'
        $brokenWorld = New-World @{ ProcessesThrow = $true; StatusWriteFails = $true; RunSeconds = 70 }
        $brokenRun = Invoke-Capture -Case $broken -World $brokenWorld -Apply -Extra @{ StartGraceSeconds = 300 }
        Assert-Equal 0 $brokenRun.Exit ('bronnen die niet te lezen zijn: ' + $brokenRun.Text)
        $brokenStatus = @(Get-StatusLine $brokenRun)
        Assert-True ($brokenStatus.Count -ge 3) 'de statusregels komen toch'
        foreach ($line in $brokenStatus) { Assert-True ($line -match 'sysprep-proces onleesbaar, kinderen -,') ('een proceslijst die niet te lezen is: ' + $line) }
        Assert-Equal 1 @($brokenRun.Lines | Where-Object { $_ -like 'WAARSCHUWING: het statusbestand schrijven mislukte*' }).Count 'een waarschuwing, een keer'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: -SysprepTimeoutSeconds bepaalt de wachttijd (standaard 20 minuten, toegestaan 120 tot 3000 seconden) en de uitvoertijd van de taak' -Action {
        $case = New-Case 'timeout-300'
        $world = New-World @{ Outcome = 'hang'; ProcessSeconds = 5000 }
        $before = $world.Now
        $run = Invoke-Capture -Case $case -World $world -Apply -Extra @{ SysprepTimeoutSeconds = 300 }
        Assert-Failure $run 'sysprep-timeout' 'sysprep hangt'
        $waited = ($world.Now - $before).TotalSeconds
        Assert-True ($waited -ge 300 -and $waited -le 360) ('na 300 seconden opgegeven (nepklok): ' + $waited)
        Assert-True ($run.Text -match 'SYSPREP: na 300 seconden is ImageState niet bereikt') 'de uitvoer noemt de wachttijd'
        Assert-True (([string] $world.Registered['RISE Sysprep']).Contains('<ExecutionTimeLimit>PT15M</ExecutionTimeLimit>')) 'de taak mag 10 minuten langer dan de wachttijd'

        $expected = @(@(300, '5 minuten', 'PT15M'), @(125, '125 seconden', 'PT13M'), @(3000, '50 minuten', 'PT60M'), @(120, '2 minuten', 'PT12M'), @(1200, '20 minuten', 'PT30M'))
        foreach ($entry in $expected) {
            $plan = Invoke-Capture -Case (New-Case ('timeout-plan-' + $entry[0])) -World (New-World) -Extra @{ SysprepTimeoutSeconds = $entry[0] }
            Assert-Equal 0 $plan.Exit ('het plan met ' + $entry[0] + ' seconden')
            Assert-True ($plan.Text -match ('is en tot taak en sysprep zijn geeindigd \(hoogstens ' + $entry[1] + '\)')) ('het plan noemt de wachttijd ' + $entry[1])
            Assert-True ($plan.Text -match ('XML: +<ExecutionTimeLimit>' + $entry[2] + '</ExecutionTimeLimit>')) ('de XML van het plan heeft ' + $entry[2])
            Assert-True ($plan.Text -match 'PLAN: tijdens het wachten elke 30 seconden een statusregel WACHT, ook in het statusbestand \(alleen SYSTEM en Administrators; weg bij een geslaagde capture\): ') 'het plan noemt het statusbestand'
            foreach ($line in $plan.Lines) { Assert-True ($line.Length -le 200) ('hoogstens 200 tekens: ' + $line) }
        }

        foreach ($bad in 0, 119, 3001, -5) {
            $threw = $false
            try { [void] (Invoke-Capture -Case (New-Case ('timeout-fout-' + $bad)) -World (New-World) -Extra @{ SysprepTimeoutSeconds = $bad }) } catch { $threw = $true }
            Assert-True $threw ('een wachttijd van ' + $bad + ' seconden wordt bij het binden van de parameters geweigerd')
        }
    }

    Invoke-ImageTest -Name 'Prepare-Capture: bij een wachttijd die mislukt staat de diagnose (processen, threads, sessies, profiel, logboeken) in de uitvoer, verzameld voor de opruiming en in hoogstens 1800 tekens' -Action {
        $child = [pscustomobject]@{ Name = 'dism'; ProcessId = 5000; ParentProcessId = 4242; SessionId = 0; ThreadCount = 4; StartTime = [DateTime]::Parse('2026-12-22T11:59:00'); CpuSeconds = 1.0; WorkingSetMB = 20 }
        $busyProcess = [pscustomobject]@{ Name = 'TiWorker'; ProcessId = 6000; ParentProcessId = 700; SessionId = 0; ThreadCount = 6; StartTime = [DateTime]::Parse('2026-12-22T11:58:00'); CpuSeconds = 55.5; WorkingSetMB = 90 }
        $unrelated = [pscustomobject]@{ Name = 'notepad'; ProcessId = 7000; ParentProcessId = 700; SessionId = 1; ThreadCount = 2; StartTime = [DateTime]::Parse('2026-12-22T11:58:00'); CpuSeconds = 0.1; WorkingSetMB = 5 }
        $sessions = @([pscustomobject]@{ LogonId = '1'; LogonType = 4; Account = 'TESTPC\rise-sysprep' }, [pscustomobject]@{ LogonId = '2'; LogonType = 5; Account = '' }, [pscustomobject]@{ LogonId = '3'; LogonType = 2; Account = 'TESTPC\beheerder' })
        $case = New-Case 'diag-hangt'
        $world = New-World @{ Outcome = 'hang'; ProcessSeconds = 5000; Processes = @($child, $busyProcess, $unrelated); Sessions = $sessions; CreatesProfile = $true }
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Failure $run 'sysprep-timeout' 'sysprep hangt'
        $diag = @($run.Lines | Where-Object { $_ -cmatch '^(DIAG: |PROC[ :]|THREADS |SESSIES: |PROFIEL |LOG )' })
        Assert-Equal 'DIAG: PROC naam#id pOuder sSessie eigenaar cpu(s) tThreads start werkset' $diag[0] 'de legenda'
        Assert-True ($diag[1] -cmatch '^PROC sysprep#4242 p1000 s0 NT AUTHORITY\\SYSTEM cpu12\.5 t14 [0-9]{2}:[0-9]{2}:[0-9]{2} 31M$') ('sysprep staat eerst, met eigenaar, CPU, threads, start en werkset: ' + $diag[1])
        Assert-True ($diag[2] -cmatch '^PROC TiWorker#6000 p700 s0 TESTPC\\rise-sysprep cpu55\.5 t6 11:58:00 90M$') ('daarna op CPU-tijd: ' + $diag[2])
        Assert-True ($diag[3] -cmatch '^PROC dism#5000 p4242 s0 ') 'het kind van sysprep'
        Assert-Equal 0 @($diag | Where-Object { $_ -like 'PROC notepad*' }).Count 'een proces dat niet op de lijst staat, ontbreekt'
        Assert-True ($diag -contains 'THREADS sysprep#4242: 4 (Wait:UserRequest=2, Running=1, Wait:Executive=1)') 'de thread-staten met het aantal per WaitReason'
        Assert-True ($diag -contains 'SESSIES: 3 logonsessie(s), batch 1, van rise-sysprep 1') 'de aanmeldsessies'
        Assert-True ($diag -contains ('PROFIEL rise-sysprep: geladen ja, pad ' + $profileFolder)) 'het geladen profiel van het tijdelijke account'
        Assert-True ($diag -contains 'LOG setupact.log: ontbreekt (FileNotFoundException 0x80070002)') 'waarom setupact.log ontbreekt'
        Assert-True ($diag -contains 'LOG setuperr.log: ontbreekt (FileNotFoundException 0x80070002)') 'waarom setuperr.log ontbreekt'
        $chars = 0
        foreach ($line in $diag) { $chars += $line.Length + 2 }
        Assert-True ($chars -le 1800) ('de diagnose is hoogstens 1800 tekens: ' + $chars)
        Assert-True ($null -eq $world.Profile -and $null -eq $world.Account) 'het profiel en het account zijn daarna opgeruimd: de diagnose is dus voor de opruiming verzameld'
        Assert-True ((Get-LineIndex $run 'OK: account rise-sysprep verwijderd') -lt (Get-LineIndex $run 'DIAG: PROC naam#id')) 'de diagnose staat na de opruiming, zodat ze bij een ingekorte uitvoer blijft'

        # Bij sysprep-failed staat de diagnose voor de logboeken van sysprep, die vlak voor de resultaatregel blijven.
        $failed = New-Case 'diag-faalt'
        $failedWorld = New-World @{ Outcome = 'fail'; SetupErr = @('Error SYSPRP fout 0x80073cf2'); SetupAct = @('Info SYSPRP klaar met fout') }
        $failedRun = Invoke-Capture -Case $failed -World $failedWorld -Apply
        Assert-Failure $failedRun 'sysprep-failed' 'sysprep eindigt met een fout'
        Assert-True ((Get-LineIndex $failedRun 'DIAG: PROC naam#id') -ge 0 -and (Get-LineIndex $failedRun 'DIAG: PROC naam#id') -lt (Get-LineIndex $failedRun 'SETUPERR: ')) 'de diagnose staat voor de logboeken'
        Assert-True ($failedRun.Lines[$failedRun.Lines.Count - 2].StartsWith('SETUPACT: ') -or $failedRun.Lines[$failedRun.Lines.Count - 2].StartsWith('APPX: ')) 'de logboeken blijven vlak voor de resultaatregel'
        Assert-True ($failedRun.Text -match 'LOG setuperr\.log: bestaat, [0-9]+ bytes, laatst geschreven [0-9]{2}:[0-9]{2}:[0-9]{2} \([0-9]+ s geleden\)') 'een logboek dat er is, met grootte en schrijftijd'

        # Ook bij een taak die niet start, een resultaat dat niet 0 is en sysprep dat na ImageState blijft draaien.
        $never = Invoke-Capture -Case (New-Case 'diag-niet-gestart') -World (New-World @{ StartIgnored = $true }) -Apply
        Assert-Failure $never 'task-not-started' 'de taak start niet'
        Assert-True ($never.Text -match 'DIAG: PROC naam#id') 'de diagnose staat er ook bij task-not-started'
        $notZero = Invoke-Capture -Case (New-Case 'diag-resultaat') -World (New-World @{ FinalResult = 5 }) -Apply
        Assert-Failure $notZero 'sysprep-failed' 'het resultaat van de taak is niet 0'
        Assert-True ($notZero.Text -match 'DIAG: PROC naam#id') 'de diagnose staat er ook bij een resultaat dat niet 0 is'
        $still = Invoke-Capture -Case (New-Case 'diag-nog-bezig') -World (New-World @{ Outcome = 'still-running' }) -Apply
        Assert-Failure $still 'sysprep-still-running' 'sysprep draait nog'
        Assert-True ($still.Text -match 'DIAG: PROC naam#id') 'de diagnose staat er ook bij sysprep-still-running'

        # Bij een succes staat er geen diagnose.
        $ok = Invoke-Capture -Case (New-Case 'diag-succes') -World (New-World) -Apply
        Assert-Equal 0 $ok.Exit 'een succes'
        Assert-Equal 0 @($ok.Lines | Where-Object { $_ -cmatch '^(DIAG: |PROC[ :]|THREADS |SESSIES: |PROFIEL |LOG )' }).Count 'bij een succes geen diagnose'

        # Een bron die niet te lezen is, geeft een regel met de reden en breekt de run niet af.
        $brokenWorld = New-World @{ Outcome = 'hang'; ProcessSeconds = 5000; ProcessesThrow = $true; SessionsThrow = $true }
        $broken = Invoke-Capture -Case (New-Case 'diag-bronnen-1') -World $brokenWorld -Apply
        Assert-Failure $broken 'sysprep-timeout' 'processen en sessies niet te lezen'
        Assert-True ($broken.Text -match 'DIAG: processen niet te lezen \(RuntimeException\)') 'de proceslijst'
        Assert-True ($broken.Text -match 'SESSIES: niet te lezen \(RuntimeException\)') 'de sessies'
        Assert-True ($broken.Text -match 'LOG setupact\.log: ') 'de logboeken staan er toch'
        $ownerWorld = New-World @{ Outcome = 'hang'; ProcessSeconds = 5000; OwnerThrows = $true; ThreadsThrow = $true }
        $owner = Invoke-Capture -Case (New-Case 'diag-bronnen-2') -World $ownerWorld -Apply
        Assert-Failure $owner 'sysprep-timeout' 'eigenaar en threads niet te lezen'
        Assert-True ($owner.Text -match 'PROC sysprep#4242 p1000 s0 \? cpu12\.5') 'een eigenaar die niet te lezen is, geeft een vraagteken'
        Assert-True ($owner.Text -match 'THREADS sysprep#4242: niet te lezen \(RuntimeException\)') 'de threads'

        # Waarom een logboek ontbreekt in de uitvoer: sysprep houdt het exclusief vast (sharing violation), dan is het er wel maar niet te lezen.
        $locked = New-Case 'diag-vergrendeld'
        $lockedWorld = New-World @{ Outcome = 'hang'; LockPath = (Join-Path $locked.Windows 'System32\Sysprep\Panther\setupact.log') }
        try {
            $lockedRun = Invoke-Capture -Case $locked -World $lockedWorld -Apply
            Assert-Failure $lockedRun 'sysprep-timeout' 'een logboek dat vastgehouden wordt'
            Assert-True ($lockedRun.Text -match 'LOG setupact\.log: bestaat, 0 bytes, laatst geschreven [0-9:]{8} \([0-9]+ s geleden\), niet te lezen \(IOException 0x80070020\)') 'het logboek is er, maar niet te lezen (sharing violation)'
        }
        finally {
            if ($null -ne $lockedWorld.Lock) { $lockedWorld.Lock.Dispose() }
        }
    }

    Invoke-ImageTest -Name 'Prepare-Capture: de fase Diagnose deel 1 toont het statusbestand (de eerste 6 en de laatste 20 regels) en het logboek van het laboratorium, alleen lezen en binnen 3300 bytes' -Action {
        $case = New-Case 'diagnose-1'
        New-DiagnoseFile $case
        $labLines = @(1..20 | ForEach-Object { '12:00:' + $_.ToString('00') + '.000 [' + $_ + ' s] lab-' + $_.ToString('000') + ' stap' })
        Write-TestFile (Join-Path $case.Windows 'Temp\rise-sysprep-lab.log') (($labLines -join "`r`n") + "`r`n")
        $before = Get-Tree $case.Directory
        $world = New-World
        $run = Invoke-DiagnoseRun $case $world 1
        Assert-Equal 0 $run.Exit ('afsluitcode 0: ' + $run.Text)
        Assert-Equal 'RISE-DIAGNOSE {"ok":true,"part":1}' $run.Last 'de resultaatregel'
        Assert-TreeUnchanged $before $case.Directory 'deel 1'
        Assert-Equal 0 @($world.Calls).Count 'de fase Diagnose wijzigt niets'
        Assert-True ((Get-OutputBytes $run) -le 3300) ('hoogstens 3300 bytes: ' + (Get-OutputBytes $run))
        foreach ($line in $run.Lines) { Assert-True ($line -cmatch '\A[\x20-\x7E]*\z') ('ASCII: ' + $line) }
        Assert-True ($run.Lines[0] -cmatch '^DEEL 1/6: rise-capture-status\.log: bestaat, [0-9]+ bytes, laatst geschreven [0-9]{2}:[0-9]{2}:[0-9]{2} \([0-9]+ s geleden\)$') ('de kop: ' + $run.Lines[0])
        Assert-True ($run.Lines[1].StartsWith('LEGENDA: ')) 'de regels passen niet volledig: de legenda staat erbij'
        $statusLines = @($run.Lines | Where-Object { $_ -cmatch '^W[0-9]+s IS=' })
        Assert-Equal 26 $statusLines.Count 'de eerste 6 en de laatste 20 regels'
        Assert-True ($statusLines[0].StartsWith('W0s IS=COMPLETE T=Running/0x41301 P=1(c0.4 t14 12:00:05) K=dism A=1000/1 E=0/30')) ('de eerste regel, korter: ' + $statusLines[0])
        Assert-True ($statusLines[5].StartsWith('W150s ')) 'de zesde regel'
        Assert-True ($statusLines[6].StartsWith('W1200s ')) 'de eerste van de laatste 20'
        Assert-True ($statusLines[25].StartsWith('W1770s ')) 'de laatste regel'
        Assert-True ($run.Lines -contains '  ... (34 regel(s) overgeslagen)') 'het aantal regels ertussen'
        Assert-True ($run.Text -match 'LABLOG rise-sysprep-lab\.log: bestaat, ') 'het logboek van het laboratorium'
        Assert-True ($run.Text -match 'lab-020 stap') 'de laatste regel van dat logboek'
        Assert-True ($run.Text -notmatch 'lab-005 stap') 'alleen de laatste 12 regels'

        # Een kort statusbestand past ongewijzigd: geen legenda en de volle regels.
        $short = New-Case 'diagnose-1-kort'
        New-DiagnoseFile $short -StatusCount 3
        $shortRun = Invoke-DiagnoseRun $short (New-World) 1
        Assert-Equal 'RISE-DIAGNOSE {"ok":true,"part":1}' $shortRun.Last 'een kort bestand'
        Assert-Equal 3 @(Get-StatusLine $shortRun).Count 'alle drie de regels, ongewijzigd'
        Assert-Equal 0 @($shortRun.Lines | Where-Object { $_.StartsWith('LEGENDA: ') }).Count 'zonder legenda'

        # Een bestand dat er niet is, geeft de reden en breekt niet af; ook met -Apply is het alleen lezen.
        $none = New-Case 'diagnose-1-leeg'
        $noneWorld = New-World
        $noneRun = Invoke-DiagnoseRun $none $noneWorld 1 -Apply
        Assert-Equal 0 $noneRun.Exit 'zonder statusbestand'
        Assert-True ($noneRun.Lines[0] -match 'rise-capture-status\.log: ontbreekt \(FileNotFoundException 0x80070002\)$') ('de reden: ' + $noneRun.Lines[0])
        Assert-Equal 'RISE-DIAGNOSE {"ok":true,"part":1}' $noneRun.Last 'de resultaatregel'
        Assert-Equal 0 @($noneWorld.Calls).Count 'ook met -Apply verandert deel 1 niets'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: de fase Diagnose deel 2 en 3 tonen setupact.log (15 en 25 regels), setuperr.log (20) en CBS.log (10) zonder GUID, SID en gebruikersnaam, en zeggen waarom een logboek ontbreekt' -Action {
        $case = New-Case 'diagnose-2'
        New-DiagnoseFile $case
        $before = Get-Tree $case.Directory
        $world = New-World
        $two = Invoke-DiagnoseRun $case $world 2
        Assert-Equal 0 $two.Exit ('deel 2: ' + $two.Text)
        Assert-Equal 'RISE-DIAGNOSE {"ok":true,"part":2}' $two.Last 'de resultaatregel van deel 2'
        Assert-True ((Get-OutputBytes $two) -le 3300) ('deel 2 is hoogstens 3300 bytes: ' + (Get-OutputBytes $two))
        foreach ($line in $two.Lines) { Assert-True ($line -cmatch '\A[\x20-\x7E]*\z') ('ASCII: ' + $line) }
        Assert-True ($two.Lines[0] -cmatch '^DEEL 2/6: setupact\.log: bestaat, [0-9]+ bytes, laatst geschreven ') ('de kop met grootte en tijd: ' + $two.Lines[0])
        $first = @($two.Lines | Where-Object { $_ -match 'regel-0(0[1-9]|1[0-5]) ' })
        $last = @($two.Lines | Where-Object { $_ -match 'regel-(37[6-9]|3[89][0-9]|400) ' })
        Assert-Equal 15 $first.Count 'de eerste 15 regels'
        Assert-Equal 25 $last.Count 'de laatste 25 regels'
        Assert-Equal 0 @($two.Lines | Where-Object { $_ -match 'regel-016 |regel-375 ' }).Count 'niet de regels ertussen'
        Assert-True ($two.Lines -contains '  ... (360 regel(s) overgeslagen)') 'het aantal regels ertussen'
        Assert-True ($two.Text -match '<guid>' -and $two.Text -match '<sid>') 'GUID en SID zijn vervangen'
        Assert-True ($two.Text -notmatch '000000000042|S-1-5-21|jan\.jansen') 'geen GUID, SID of gebruikersnaam'
        Assert-True ($two.Text -match 'caf\?') 'een teken buiten ASCII is een vraagteken'
        Assert-True ($two.Text -notmatch '2026-12-22') 'de datum vooraan is weg (de kop heeft de schrijftijd)'
        Assert-Equal 0 @($world.Calls).Count 'alleen lezen'

        $three = Invoke-DiagnoseRun $case $world 3
        Assert-Equal 'RISE-DIAGNOSE {"ok":true,"part":3}' $three.Last 'de resultaatregel van deel 3'
        Assert-True ((Get-OutputBytes $three) -le 3300) ('deel 3 is hoogstens 3300 bytes: ' + (Get-OutputBytes $three))
        Assert-True ($three.Lines[0] -cmatch '^DEEL 3/6: setuperr\.log: bestaat, ') 'de kop van setuperr.log'
        Assert-Equal 20 @($three.Lines | Where-Object { $_ -match 'fout-0(1[1-9]|2[0-9]|30) ' }).Count 'de laatste 20 regels van setuperr.log'
        Assert-Equal 0 @($three.Lines | Where-Object { $_ -match 'fout-010 ' }).Count 'niet de regel daarvoor'
        Assert-Equal 1 @($three.Lines | Where-Object { $_ -cmatch '^CBS\.log: bestaat, ' }).Count 'de kop van CBS.log'
        Assert-Equal 10 @($three.Lines | Where-Object { $_ -match 'cbs-0(1[6-9]|2[0-5]) ' }).Count 'de laatste 10 regels van CBS.log'
        Assert-Equal 0 @($three.Lines | Where-Object { $_ -match 'cbs-015 ' }).Count 'niet de regel daarvoor'
        Assert-TreeUnchanged $before $case.Directory 'deel 2 en 3'

        # Een logboek dat ontbreekt, is geen fout: de reden staat in de kop en de rest blijft.
        $bare = New-Case 'diagnose-3-kaal'
        Remove-Item -LiteralPath (Join-Path $bare.Windows 'System32\Sysprep\Panther\setuperr.log')
        $bareRun = Invoke-DiagnoseRun $bare (New-World) 3
        Assert-Equal 0 $bareRun.Exit 'zonder logboeken'
        Assert-True ($bareRun.Text -match 'DEEL 3/6: setuperr\.log: ontbreekt \(FileNotFoundException 0x80070002\)') 'de reden voor setuperr.log'
        Assert-True ($bareRun.Text -match 'CBS\.log: ontbreekt \(DirectoryNotFoundException 0x80070003\)') 'de reden voor CBS.log: de map ontbreekt'
        Assert-Equal 'RISE-DIAGNOSE {"ok":true,"part":3}' $bareRun.Last 'de resultaatregel'

        # Een logboek dat sysprep exclusief vasthoudt: de reden is de sharing violation.
        $lockedCase = New-Case 'diagnose-2-vergrendeld'
        New-DiagnoseFile $lockedCase
        $lockStream = New-Object System.IO.FileStream((Join-Path $lockedCase.Windows 'System32\Sysprep\Panther\setupact.log'), [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        try { $lockedRun = Invoke-DiagnoseRun $lockedCase (New-World) 2 } finally { $lockStream.Dispose() }
        Assert-Equal 0 $lockedRun.Exit 'een vergrendeld logboek stopt de fase niet'
        Assert-True ($lockedRun.Text -match 'niet te lezen \(IOException 0x80070020\)') 'de reden: een sharing violation'

        # Een bestand van meer dan 128 KB: alleen het begin en het eind worden gelezen.
        $big = New-Case 'diagnose-2-groot'
        $bigLines = @(1..2500 | ForEach-Object { '2026-12-22 12:00:00, Info SYSPRP groot-' + $_.ToString('0000') + ' ' + ('q' * 60) })
        Write-TestFile (Join-Path $big.Windows 'System32\Sysprep\Panther\setupact.log') (($bigLines -join "`r`n") + "`r`n")
        $bigRun = Invoke-DiagnoseRun $big (New-World) 2
        Assert-Equal 'RISE-DIAGNOSE {"ok":true,"part":2}' $bigRun.Last 'een groot bestand'
        Assert-True ($bigRun.Text -match 'groot-0001 ' -and $bigRun.Text -match 'groot-2500 ') 'het begin en het eind'
        Assert-True ($bigRun.Text -match 'meer dan 128 KB') 'het aantal regels ertussen is niet bekend'
        Assert-True ((Get-OutputBytes $bigRun) -le 3300) 'ook dan hoogstens 3300 bytes'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: de fase Diagnose deel 4 toont de processen, de threads, de taken met RISE en de diensten, en deel 5 de gebeurtenissen van de laatste 30 minuten' -Action {
        $child = [pscustomobject]@{ Name = 'dism'; ProcessId = 5000; ParentProcessId = 4242; SessionId = 0; ThreadCount = 4; StartTime = [DateTime]::Parse('2026-12-22T11:59:00'); CpuSeconds = 1.0; WorkingSetMB = 20 }
        $tasks = @(
            [pscustomobject]@{ Name = 'RISE First Boot'; State = 'Ready'; LastResult = 0; LastRun = [DateTime]::Parse('2026-12-22T11:00:00') },
            [pscustomobject]@{ Name = 'RISE Sysprep'; State = 'Running'; LastResult = 267009; LastRun = $null })
        $services = @{ AppXSvc = 'Running'; ClipSVC = 'Stopped'; StateRepository = 'Running'; wuauserv = 'Stopped'; WindowsAzureGuestAgent = 'Running'; RdAgent = 'Running' }
        $case = New-Case 'diagnose-4'
        $before = Get-Tree $case.Directory
        $world = New-World @{ SysprepRunning = $true; ProcessLeft = 99999; Processes = @($child); TaskInfos = $tasks; Services = $services; Sessions = @([pscustomobject]@{ LogonId = '1'; LogonType = 4; Account = 'TESTPC\rise-sysprep' }) }
        $four = Invoke-DiagnoseRun $case $world 4
        Assert-Equal 0 $four.Exit ('deel 4: ' + $four.Text)
        Assert-Equal 'RISE-DIAGNOSE {"ok":true,"part":4}' $four.Last 'de resultaatregel van deel 4'
        Assert-True ((Get-OutputBytes $four) -le 3300) ('deel 4 is hoogstens 3300 bytes: ' + (Get-OutputBytes $four))
        foreach ($line in $four.Lines) { Assert-True ($line -cmatch '\A[\x20-\x7E]*\z') ('ASCII: ' + $line) }
        Assert-True ($four.Lines[0] -cmatch '^DEEL 4/6: processen, taken en diensten \([0-9]{2}:[0-9]{2}:[0-9]{2}\)$') 'de kop'
        Assert-True ($four.Text -match 'PROC sysprep#4242 p1000 s0 NT AUTHORITY\\SYSTEM cpu12\.5 t14 ' -and $four.Text -match 'PROC dism#5000 p4242 ') 'de processen'
        Assert-True ($four.Lines -contains 'THREADS sysprep#4242: 4 (Wait:UserRequest=2, Running=1, Wait:Executive=1)') 'de thread-staten'
        Assert-True ($four.Lines -contains 'TAAK RISE First Boot: Ready, resultaat 0x0, laatste start 11:00:00') 'de taak RISE First Boot'
        Assert-True ($four.Lines -contains 'TAAK RISE Sysprep: Running, resultaat 0x41301, laatste start -') 'de taak RISE Sysprep'
        $serviceText = (@($four.Lines | Where-Object { $_.StartsWith('DIENSTEN:') }) -join ' ')
        foreach ($entry in 'AppXSvc Running/Manual;', 'ClipSVC Stopped/Manual;', 'StateRepository Running/Manual;', 'TrustedInstaller ontbreekt;', 'wuauserv Stopped/Manual;', 'UsoSvc ontbreekt;', 'CryptSvc ontbreekt;', 'Winmgmt ontbreekt;', 'ProfSvc ontbreekt;', 'Schedule ontbreekt;') {
            Assert-True ($serviceText.Contains($entry)) ('de dienst: ' + $entry)
        }
        Assert-TreeUnchanged $before $case.Directory 'deel 4'
        Assert-Equal 0 @($world.Calls).Count 'alleen lezen'

        $noTasks = Invoke-DiagnoseRun (New-Case 'diagnose-4-zonder') (New-World @{ TaskInfosThrow = $true; ProcessesThrow = $true }) 4
        Assert-Equal 0 $noTasks.Exit 'bronnen die niet te lezen zijn stoppen deel 4 niet'
        Assert-True ($noTasks.Text -match 'TAKEN: niet te lezen \(RuntimeException\)' -and $noTasks.Text -match 'DIAG: processen niet te lezen \(RuntimeException\)') 'de redenen staan erbij'
        Assert-Equal 'RISE-DIAGNOSE {"ok":true,"part":4}' $noTasks.Last 'de resultaatregel'

        # Deel 5: de gebeurtenissen.
        $guid = '00000000-0000-0000-0000-000000000042'
        $now = (New-World).Now
        $mixed = New-Object System.Collections.Generic.List[object]
        [void] $mixed.Add([pscustomobject]@{ Time = $now.DateTime.AddMinutes(-5); Id = 1000; Source = 'Application Error'; Log = 'Application'; Text = ('Faulting application sysprep.exe ' + $guid + ' ' + ('lang ' * 80)) })
        [void] $mixed.Add([pscustomobject]@{ Time = $now.DateTime.AddMinutes(-2); Id = 7000; Source = 'Service Control Manager'; Log = 'System'; Text = 'De dienst AppXSvc is mislukt' })
        foreach ($number in 1..10) { [void] $mixed.Add([pscustomobject]@{ Time = $now.DateTime.AddMinutes(-10 - $number); Id = 2000 + $number; Source = 'Oud'; Log = 'Application'; Text = ('oude gebeurtenis ' + $number) }) }
        $events = @{
            'Application+System' = $mixed.ToArray()
            'Setup' = @([pscustomobject]@{ Time = $now.DateTime.AddMinutes(-1); Id = 2; Source = 'Microsoft-Windows-Servicing'; Log = 'Setup'; Text = 'Windows Update is klaar S-1-5-21-1111111111-2222222222-3333333333-1001' })
            'Microsoft-Windows-AppXDeploymentServer/Operational' = @([pscustomobject]@{ Time = $now.DateTime.AddMinutes(-3); Id = 404; Source = 'Microsoft-Windows-AppXDeployment-Server'; Log = 'AppX'; Text = 'AppX-implementatie mislukt met 0x80073cf2' })
            'Microsoft-Windows-User Profile Service/Operational' = @([pscustomobject]@{ Time = $now.DateTime.AddMinutes(-4); Id = 1531; Source = 'Microsoft-Windows-User Profile Service'; Log = 'Profiel'; Text = 'Het profiel is geladen' })
        }
        $logs = @{
            '*AppXDeployment*Server*Operational' = [pscustomobject]@{ Name = 'Microsoft-Windows-AppXDeploymentServer/Operational'; Enabled = $true }
            'Microsoft-Windows-User Profile Service/Operational' = [pscustomobject]@{ Name = 'Microsoft-Windows-User Profile Service/Operational'; Enabled = $true }
            'Microsoft-Windows-TaskScheduler/Operational' = [pscustomobject]@{ Name = 'Microsoft-Windows-TaskScheduler/Operational'; Enabled = $false }
        }
        $eventCase = New-Case 'diagnose-5'
        $eventWorld = New-World @{ Events = $events; EventLogs = $logs }
        $eventBefore = Get-Tree $eventCase.Directory
        $five = Invoke-DiagnoseRun $eventCase $eventWorld 5
        Assert-Equal 0 $five.Exit ('deel 5: ' + $five.Text)
        Assert-Equal 'RISE-DIAGNOSE {"ok":true,"part":5}' $five.Last 'de resultaatregel van deel 5'
        Assert-True ((Get-OutputBytes $five) -le 3300) ('deel 5 is hoogstens 3300 bytes: ' + (Get-OutputBytes $five))
        foreach ($line in $five.Lines) { Assert-True ($line -cmatch '\A[\x20-\x7E]*\z') ('ASCII: ' + $line) }
        Assert-True ($five.Lines[0] -cmatch '^DEEL 5/6: gebeurtenissen van de laatste 30 minuten \(vanaf 11:30:00\)$') ('de kop: ' + $five.Lines[0])
        $appSys = @($five.Lines | Where-Object { $_ -cmatch '^EV (Application|System) ' })
        Assert-Equal 8 $appSys.Count 'Application en System samen: hoogstens 8'
        Assert-Equal 'EV System 11:58:00 7000 Service Control Manager: De dienst AppXSvc is mislukt' $appSys[0] 'de nieuwste eerst, met ID, bron en tekst'
        Assert-True ($appSys[1] -cmatch '^EV Application 11:55:00 1000 Application Error: Faulting application sysprep\.exe <guid> lang ') 'de GUID is vervangen'
        Assert-True ($appSys[1].EndsWith('...') -and $appSys[1].Length -le 200) 'een lange tekst is ingekort'
        Assert-Equal 0 @($appSys | Where-Object { $_ -match 'oude gebeurtenis (9|10) ' }).Count 'de oudste vallen af'
        Assert-True ($five.Lines -contains 'EV Setup 11:59:00 2 Servicing: Windows Update is klaar <sid>') 'Setup, met de SID vervangen en zonder het voorvoegsel Microsoft-Windows- bij de bron'
        Assert-True ($five.Lines -contains 'EV AppX 11:57:00 404 AppXDeployment-Server: AppX-implementatie mislukt met 0x80073cf2') 'het AppX-logboek, gevonden op naam'
        Assert-True ($five.Lines -contains 'EV Profiel 11:56:00 1531 User Profile Service: Het profiel is geladen') 'de User Profile Service'
        Assert-True ($five.Text -notmatch 'EV Taken' -and $five.Text -notmatch 'TaskScheduler') 'de gebeurtenissen van de Taakplanner staan niet meer in deel 5 maar in deel 6'
        $calls = @($eventWorld.EventCalls)
        Assert-Equal 4 $calls.Count 'vier logboeken gelezen'
        Assert-Equal 'Application+System|8|1,2,3' ($calls[0].Key + '|' + $calls[0].Max + '|' + ($calls[0].Levels -join ',')) 'Application en System: niveau 3 of lager, hoogstens 8'
        Assert-True ($calls[1].Key -eq 'Setup' -and $calls[1].Max -eq 5 -and $null -eq $calls[1].Levels) 'Setup: hoogstens 5, alle niveaus'
        Assert-Equal 'Microsoft-Windows-AppXDeploymentServer/Operational|6|1,2,3' ($calls[2].Key + '|' + $calls[2].Max + '|' + ($calls[2].Levels -join ',')) 'AppX: niveau 3 of lager, hoogstens 6'
        Assert-True ($calls[3].Key -eq 'Microsoft-Windows-User Profile Service/Operational' -and $calls[3].Max -eq 6 -and $null -eq $calls[3].Levels) 'User Profile Service: hoogstens 6'
        foreach ($call in $calls) { Assert-Equal 30 ([int] ($eventWorld.Now.UtcDateTime - [DateTime] $call.SinceUtc).TotalMinutes) 'de laatste 30 minuten' }
        Assert-TreeUnchanged $eventBefore $eventCase.Directory 'deel 5'
        Assert-Equal 0 @($eventWorld.Calls).Count 'alleen lezen'

        # Heeft de deployment-server meer dan een logboek, dan worden ze samen gelezen (ook een dat uit staat). Een logboek dat ontbreekt of niet te lezen is,
        # geeft een regel en breekt niets af.
        $logs['*AppXDeployment*Server*Operational'] = @([pscustomobject]@{ Name = 'Microsoft-Windows-AppXDeployment-Server/Operational'; Enabled = $true }, [pscustomobject]@{ Name = 'Microsoft-Windows-AppXDeploymentServer/Operational'; Enabled = $false })
        $on = New-World @{ Events = $events; EventLogs = $logs; EventsThrow = @('Setup') }
        $onRun = Invoke-DiagnoseRun (New-Case 'diagnose-5-aan') $on 5
        Assert-Equal 0 $onRun.Exit 'met twee logboeken van de deployment-server'
        Assert-Equal 4 @($on.EventCalls).Count 'nog steeds vier leesacties'
        Assert-Equal 'Microsoft-Windows-AppXDeployment-Server/Operational+Microsoft-Windows-AppXDeploymentServer/Operational' @($on.EventCalls)[2].Key 'alle gevonden logboeken van de deployment-server, ook een dat uit staat, samen'
        Assert-True ($onRun.Text -match 'EV Setup: niet te lezen \(RuntimeException\)') 'een logboek dat niet te lezen is'
        $missing = Invoke-DiagnoseRun (New-Case 'diagnose-5-kaal') (New-World) 5
        Assert-Equal 0 $missing.Exit 'zonder logboeken'
        Assert-True ($missing.Text -match 'EV AppX: het logboek \*AppXDeployment\*Server\*Operational bestaat niet') 'het AppX-logboek bestaat niet'
        Assert-True ($missing.Text -match 'EV App/Sys: geen gebeurtenissen') 'geen gebeurtenissen'
        Assert-Equal 'RISE-DIAGNOSE {"ok":true,"part":5}' $missing.Last 'de resultaatregel'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: de fase Diagnose vraagt een deel van 1 tot 6' -Action {
        $case = New-Case 'diagnose-zonder-deel'
        $world = New-World
        $before = Get-Tree $case.Directory
        $run = Invoke-DiagnoseRun $case $world 0
        Assert-Equal 1 $run.Exit 'zonder -Part: afsluitcode 1'
        Assert-Equal 'RISE-DIAGNOSE {"ok":false,"reason":"part-required"}' $run.Last 'part-required'
        Assert-TreeUnchanged $before $case.Directory 'zonder deel'
        Assert-Equal 0 @($world.Calls).Count 'niets veranderd'
        foreach ($bad in 0, 7, -1) {
            $threw = $false
            try { [void] (Invoke-Capture -Case (New-Case ('diagnose-deel-' + $bad)) -World (New-World) -Extra @{ Phase = 'Diagnose'; Part = $bad }) } catch { $threw = $true }
            Assert-True $threw ('deel ' + $bad + ' wordt bij het binden van de parameters geweigerd')
        }
    }

    Invoke-ImageTest -Name 'Prepare-Capture: het laboratorium weigert zonder -Apply, zonder -WeggegooideVm, buiten de fase Capture en met een strategie zonder -Lab, en wijzigt dan niets' -Action {
        $cases = @(
            @{ Reason = 'lab-needs-apply'; Apply = $false; Extra = @{ Lab = $true; WeggegooideVm = $true }; Strategy = 'Account'; Prefix = 'RISE-CAPTURE' },
            @{ Reason = 'lab-needs-apply'; Apply = $false; Extra = @{ Lab = $true; WeggegooideVm = $true; Strategy = 'System' }; Strategy = 'System'; Prefix = 'RISE-CAPTURE' },
            @{ Reason = 'lab-needs-disposable-vm'; Apply = $true; Extra = @{ Lab = $true }; Strategy = 'Account'; Prefix = 'RISE-CAPTURE' },
            @{ Reason = 'lab-needs-disposable-vm'; Apply = $true; Extra = @{ Lab = $true; Strategy = 'AccountXaml' }; Strategy = 'AccountXaml'; Prefix = 'RISE-CAPTURE' },
            @{ Reason = 'lab-needs-capture-phase'; Apply = $true; Extra = @{ Lab = $true; WeggegooideVm = $true; Phase = 'Mark' }; Strategy = 'Account'; Prefix = 'RISE-MARK' },
            @{ Reason = 'lab-needs-capture-phase'; Apply = $true; Extra = @{ Lab = $true; WeggegooideVm = $true; Phase = 'Diagnose'; Part = 1 }; Strategy = 'Account'; Prefix = 'RISE-DIAGNOSE' }
        )
        $index = 0
        foreach ($entry in $cases) {
            $index++
            $case = New-Case ('lab-weigert-' + $index)
            $world = New-World
            $before = Get-Tree $case.Directory
            if ($entry.Apply) { $run = Invoke-Capture -Case $case -World $world -Apply -Extra $entry.Extra } else { $run = Invoke-Capture -Case $case -World $world -Extra $entry.Extra }
            Assert-LabFailure $run $entry.Reason $entry.Strategy ('weigering ' + $index + ' (' + $entry.Reason + ')') $entry.Prefix
            Assert-TreeUnchanged $before $case.Directory ('weigering ' + $index)
            Assert-Equal 0 @($world.Calls).Count ('weigering ' + $index + ': niets veranderd')
            Assert-Equal 0 @($run.Lines | Where-Object { $_.StartsWith('CONTROLE') }).Count ('weigering ' + $index + ': geen controle gedaan')
        }
        foreach ($strategy in 'System', 'AccountXaml') {
            $case = New-Case ('lab-strategie-zonder-lab-' + $strategy)
            $world = New-World
            $before = Get-Tree $case.Directory
            $run = Invoke-Capture -Case $case -World $world -Apply -Extra @{ Strategy = $strategy }
            Assert-Failure $run 'strategy-needs-lab' ('de strategie ' + $strategy + ' zonder -Lab') $strategy
            Assert-TreeUnchanged $before $case.Directory ('strategie ' + $strategy)
            Assert-Equal 0 @($world.Calls).Count ('strategie ' + $strategy + ': niets veranderd')
        }
        $threw = $false
        try { [void] (Invoke-Capture -Case (New-Case 'lab-strategie-onbekend') -World (New-World) -Apply -Extra @{ Lab = $true; WeggegooideVm = $true; Strategy = 'Onbekend' }) } catch { $threw = $true }
        Assert-True $threw 'een onbekende strategie wordt bij het binden van de parameters geweigerd'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: laboratorium, strategie Account: slaat de RISE-controles over, stopt een sysprep van een eerdere poging en ruimt resten op; de rest is zoals de standaard' -Action {
        $case = New-Case 'lab-account'
        Remove-Item -LiteralPath (Join-Path $case.Root 'state\lockdown.json')
        Remove-Item -LiteralPath (Join-Path $case.Root 'state\build-vm.marker')
        Write-TestFile (Join-Path $case.Root 'state\first-boot.json') '{}'
        Write-TestFile (Join-Path $case.Root 'logs\first-boot.log') 'x'
        New-Item -ItemType Directory -Path $case.Staging | Out-Null
        $statusPath = Join-Path $case.Windows 'Temp\rise-capture-status.log'
        $world = New-World @{ Tasks = @{ 'RISE Sysprep' = 'Running' }; Account = @{ Name = $accountName; Sid = $accountSid }; Profile = [pscustomobject]@{ LocalPath = $profileFolder; Loaded = $false }; SysprepRunning = $true; ProcessLeft = 99999; BootAgeSeconds = 30 }
        $run = Invoke-Capture -Case $case -World $world -Apply -Extra @{ Lab = $true; WeggegooideVm = $true }
        Assert-Equal 0 $run.Exit ('laboratorium: ' + $run.Text)
        Assert-Equal ('RISE-CAPTURE {"ok":true,"state":"' + $targetState + '","strategy":"Account","lab":true}') $run.Last 'de laatste regel heeft strategy en lab'
        Assert-Equal 'RISE capture-laboratorium (UITVOEREN, strategie Account)' $run.Lines[0] 'de eerste regel'
        Assert-True ($run.Lines[1].StartsWith('LAB: alleen voor een weggegooide VM')) 'de tweede regel'
        foreach ($skipped in 'lockdown-klaar', 'bouw-markering', 'rise-state-leeg', 'rise-logs-leeg', 'rise-tijdelijke-bestanden', 'eerste-start-taak', 'bouwmap-weg') {
            Assert-True ($run.Text -notmatch ('CONTROLE ' + $skipped + ':')) ('de RISE-controle ' + $skipped + ' is overgeslagen')
        }
        # De uitvoer van een geslaagd laboratorium is langer dan 3300 bytes (de aanmelding staat erbij) en wordt in het midden ingekort: de platformcontroles blijven
        # dus alleen zichtbaar in een run die bij de controles stopt. Daarom stopt deze run op het aanmeldrecht, de een-na-laatste controle.
        $checksCase = New-Case 'lab-account-controles'
        $checksWorld = New-World @{ Rights = @{ SeBatchLogonRight = @('*S-1-5-32-559') } }
        $checksRun = Invoke-Capture -Case $checksCase -World $checksWorld -Apply -Extra @{ Lab = $true; WeggegooideVm = $true }
        Assert-LabFailure $checksRun 'batch-logon-right-missing' 'Account' 'het aanmeldrecht ontbreekt in het laboratorium'
        foreach ($skipped in 'lockdown-klaar', 'bouw-markering', 'rise-state-leeg', 'rise-logs-leeg', 'rise-tijdelijke-bestanden', 'eerste-start-taak', 'bouwmap-weg') {
            Assert-True ($checksRun.Text -notmatch ('CONTROLE ' + $skipped + ':')) ('de RISE-controle ' + $skipped + ' is overgeslagen (stoppende run)')
        }
        foreach ($kept in 'proces-64-bit', 'beheerder', 'geen-herstart-nodig', 'geen-openstaande-servicing', 'geen-extensies', 'bitlocker-ontsleuteld', 'dvd-driver-aan', 'vm-agent-aanwezig', 'image-state-klaar', 'geen-rise-resten', 'sysprep') {
            Assert-True ($checksRun.Text -match ('CONTROLE ' + $kept + ': OK')) ('de platformcontrole ' + $kept + ' blijft')
        }
        Assert-True ($checksRun.Text -match 'CONTROLE aanmeldrecht-batchtaak: FOUT batch-logon-right-missing') 'de controle op het aanmeldrecht blijft ook (en faalt hier)'
        $calls = @($world.Calls | Where-Object { $_ -notlike 'RemoveProfile*' })
        $expected = @('StopTask RISE Sysprep', 'StopSysprepProcesses', 'UnregisterTask RISE Sysprep', 'RemoveAccount rise-sysprep', 'StopService wuauserv', 'StopService usosvc', 'SetRegistryValue AutoDownload=2', 'ResetWinHttpProxy',
            'CreateAccount rise-sysprep', ('RegisterTask RISE Sysprep ' + $fullAccount), 'StartTask RISE Sysprep', 'UnregisterTask RISE Sysprep', 'RemoveAccount rise-sysprep')
        Assert-Equal ($expected -join ',') ($calls -join ',') 'de volgorde: de eerdere poging stoppen en opruimen, voorbereiden, account, taak, start, opruimen; geen markering'
        Assert-True ($run.Text -notmatch 'WACHT: de VM draait pas') 'het laboratorium wacht niet op de opstarttijd'
        Assert-True (Test-Path -LiteralPath $statusPath) 'in het laboratorium blijft het statusbestand ook na een succes staan (de VM wordt weggegooid)'
        Assert-True ($null -eq $world.Account -and -not $world.Tasks.ContainsKey('RISE Sysprep')) 'account en taak zijn opgeruimd'
        Assert-True ($run.Text -match 'OK: na het opruimen is ImageState nog IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE, geen rise-account') 'de eindcontrole van het laboratorium'
        Assert-True ((Get-OutputBytes $run) -lt 3500) 'de uitvoer is korter dan 3500 bytes'

        # Een sysprep die na taskkill nog draait: een duidelijke code, en er is nog niets gewijzigd behalve het stoppen.
        $stuck = New-Case 'lab-niet-gestopt'
        $stuckWorld = New-World @{ SysprepRunning = $true; ProcessLeft = 99999; StopSysprepStops = $false; StopSysprepCode = 1 }
        $stuckRun = Invoke-Capture -Case $stuck -World $stuckWorld -Apply -Extra @{ Lab = $true; WeggegooideVm = $true }
        Assert-LabFailure $stuckRun 'lab-sysprep-not-stopped' 'Account' 'sysprep.exe blijft draaien'
        Assert-Equal 'StopSysprepProcesses' ($stuckWorld.Calls -join ',') 'alleen het stoppen is geprobeerd'
        Assert-True ($stuckRun.Text -match 'FOUT: sysprep.exe van een eerdere poging draait nog na taskkill /F /T \(afsluitcode 1\)') 'de uitvoer zegt het'

        # Met het laboratorium en een mislukte sysprep: de resultaatregel heeft strategy en lab, en de diagnose staat erbij.
        $hang = New-Case 'lab-hangt'
        $hangWorld = New-World @{ Outcome = 'hang'; ProcessSeconds = 5000 }
        $hangRun = Invoke-Capture -Case $hang -World $hangWorld -Apply -Extra @{ Lab = $true; WeggegooideVm = $true; SysprepTimeoutSeconds = 120 }
        Assert-LabFailure $hangRun 'sysprep-timeout' 'Account' 'sysprep hangt in het laboratorium'
        Assert-True ($hangRun.Text -match 'DIAG: PROC naam#id') 'de diagnose staat erbij'
        Assert-True ($hangRun.Text -match 'SYSPREP: na 120 seconden is ImageState niet bereikt') 'de korte wachttijd'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: laboratorium, strategie AccountXaml: de taak start een meetscript als het tijdelijke account, dat daarna sysprep start; het script is geldig, bevat geen geheim en wordt verwijderd' -Action {
        $case = New-Case 'lab-xaml'
        $scriptPath = Join-Path $case.Windows 'Temp\rise-sysprep-lab.ps1'
        $labLog = Join-Path $case.Windows 'Temp\rise-sysprep-lab.log'
        $world = New-World @{ RunSeconds = 60 }
        $run = Invoke-Capture -Case $case -World $world -Apply -Extra @{ Lab = $true; WeggegooideVm = $true; Strategy = 'AccountXaml' }
        Assert-Equal 0 $run.Exit ('AccountXaml: ' + $run.Text)
        Assert-Equal ('RISE-CAPTURE {"ok":true,"state":"' + $targetState + '","strategy":"AccountXaml","lab":true}') $run.Last 'de laatste regel'
        Assert-Equal 'RISE capture-laboratorium (UITVOEREN, strategie AccountXaml)' $run.Lines[0] 'de eerste regel'
        Assert-True ($world.WrittenFiles.ContainsKey($scriptPath)) 'het meetscript is geschreven'
        Assert-True (-not (Test-Path -LiteralPath $scriptPath)) 'en na afloop verwijderd'
        Assert-True ($run.Text -match 'OK: het meetscript is verwijderd: ') 'de uitvoer meldt dat'
        $labScript = [string] $world.WrittenFiles[$scriptPath]
        $tokens = $null
        $errors = $null
        [void] [System.Management.Automation.Language.Parser]::ParseInput($labScript, [ref] $tokens, [ref] $errors)
        Assert-Equal 0 @($errors).Count ('het meetscript is geldige PowerShell: ' + (@($errors | ForEach-Object { $_.Message }) -join '; '))
        Assert-True ($labScript -cmatch '\A[\x09\x0A\x0D\x20-\x7E]+\z') 'het meetscript is ASCII'
        Assert-True ($labScript -notmatch '@@') 'er zijn geen placeholders over'
        Assert-True ($labScript -notmatch '(?i)Remove-Item|&&|\|\||Add-Type|Invoke-Expression|Restart-Computer|shutdown') 'geen verboden constructies'
        foreach ($pair in @('MicrosoftWindows.Client.CBS', 'MicrosoftWindows.Client.CBS_cw5n1h2txyewy'), @('Microsoft.UI.Xaml.CBS', 'Microsoft.UI.Xaml.CBS_8wekyb3d8bbwe'), @('MicrosoftWindows.Client.Core', 'MicrosoftWindows.Client.Core_cw5n1h2txyewy')) {
            Assert-True ($labScript.Contains("'" + $pair[0] + "', '" + $pair[1] + "'")) ('het pakket en de map: ' + $pair[1])
        }
        foreach ($needle in 'Get-AppxPackage', 'Add-AppxPackage -Register -Path', '-DisableDevelopmentMode', 'AppX-registratie hangt',         'whoami.exe', 'S-1-16-', 'SessionId', 'appxmanifest.xml', '-NoProfile -NonInteractive -ExecutionPolicy Bypass -OutputFormat Text -EncodedCommand',
            (Join-Path $case.Windows 'System32\Sysprep\sysprep.exe'), '/oobe /generalize /quiet /quit', $labLog, (Join-Path $case.Windows 'SystemApps')) {
            Assert-True ($labScript.Contains($needle)) ('het meetscript bevat ' + $needle)
        }
        Assert-True ($labScript -match '\$appxSeconds = 120' -and $labScript -match '\$querySeconds = 60') 'de limieten van 120 en 60 seconden'
        $xml = [string] $world.Registered['RISE Sysprep']
        Assert-True ($xml.Contains('<Command>' + (Join-Path $case.Windows 'System32\WindowsPowerShell\v1.0\powershell.exe') + '</Command>')) 'de taak start powershell.exe'
        Assert-True ($xml -match ('<Arguments>-NoProfile -NonInteractive -ExecutionPolicy Bypass -File (&quot;)?' + [regex]::Escape($scriptPath) + '(&quot;)?</Arguments>')) 'met het meetscript als bestand'
        Assert-True ($xml.Contains('<WorkingDirectory>' + (Join-Path $case.Windows 'System32\Sysprep') + '</WorkingDirectory>')) 'met de Sysprep-map als werkmap'
        Assert-True ($xml.Contains('<UserId>' + $fullAccount + '</UserId>') -and $xml.Contains('<LogonType>Password</LogonType>') -and $xml.Contains('<RunLevel>HighestAvailable</RunLevel>')) 'als het tijdelijke account met de hoogste rechten'
        $generated = [string] $world.CreatePasswords[0]
        Assert-True (-not $labScript.Contains($generated) -and -not $xml.Contains($generated) -and -not $run.Text.Contains($generated)) 'het wachtwoord staat nergens: niet in het meetscript, de taak of de uitvoer'
        foreach ($line in $world.StatusLines) { Assert-True (-not ([string] $line).Contains($generated)) 'en niet in de statusregels' }
        Assert-True ($labScript -notmatch '(?i)wachtwoord|password') 'het meetscript kent geen wachtwoord'

        # Een mislukking: het logboek van het meetscript staat in de uitvoer, het script is toch verwijderd en het logboek en het statusbestand blijven.
        $failed = New-Case 'lab-xaml-hangt'
        $failedScript = Join-Path $failed.Windows 'Temp\rise-sysprep-lab.ps1'
        $labLines = @('11:59:01.000 [1 s] meetscript gestart', '11:59:02.000 [2 s] integriteitsniveau: S-1-16-12288 (hoog)', '11:59:50.000 [50 s] Get-AppxPackage MicrosoftWindows.Client.CBS: deze gebruiker: aantal 0, Status ; alle gebruikers: aantal 1',
            '12:01:50.000 [170 s] AppX-registratie hangt: Add-AppxPackage Microsoft.UI.Xaml.CBS (na 120 s; het kindproces is beeindigd)')
        $failedWorld = New-World @{ Outcome = 'hang'; ProcessSeconds = 5000; LabLogAtStart = $labLines }
        $failedRun = Invoke-Capture -Case $failed -World $failedWorld -Apply -Extra @{ Lab = $true; WeggegooideVm = $true; Strategy = 'AccountXaml'; SysprepTimeoutSeconds = 120 }
        Assert-LabFailure $failedRun 'sysprep-timeout' 'AccountXaml' 'het meetscript hangt'
        Assert-True ($failedRun.Text -match 'LABLOG: .*AppX-registratie hangt: Add-AppxPackage Microsoft\.UI\.Xaml\.CBS') 'het logboek van het meetscript staat in de uitvoer'
        Assert-True ($failedRun.Text -match 'STATUSBESTAND: ') 'en de verwijzing naar het statusbestand'
        Assert-True ($failedWorld.Removed -contains $failedScript -and -not (Test-Path -LiteralPath $failedScript)) 'het meetscript is ook na een mislukking verwijderd'
        Assert-True (Test-Path -LiteralPath (Join-Path $failed.Windows 'Temp\rise-sysprep-lab.log')) 'het logboek van het meetscript blijft staan'
        Assert-True (Test-Path -LiteralPath (Join-Path $failed.Windows 'Temp\rise-capture-status.log')) 'het statusbestand blijft staan'
        Assert-True ((Get-LineIndex $failedRun 'LABLOG: ') -lt (Get-LineIndex $failedRun 'DIAG: PROC naam#id')) 'het logboek van het meetscript staat voor de diagnose'

        # sysprep dat blijft draaien: alles blijft staan, ook het meetscript.
        $still = New-Case 'lab-xaml-nog-bezig'
        $stillScript = Join-Path $still.Windows 'Temp\rise-sysprep-lab.ps1'
        $stillRun = Invoke-Capture -Case $still -World (New-World @{ Outcome = 'still-running' }) -Apply -Extra @{ Lab = $true; WeggegooideVm = $true; Strategy = 'AccountXaml' }
        Assert-LabFailure $stillRun 'sysprep-still-running' 'AccountXaml' 'sysprep draait nog'
        Assert-True (Test-Path -LiteralPath $stillScript) 'het meetscript blijft staan zolang taak en account blijven staan'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: laboratorium, strategie System: de taak draait als SYSTEM zonder account en zonder wachtwoord, met de melding dat dit niet wordt ondersteund' -Action {
        $case = New-Case 'lab-system'
        $world = New-World @{ Rights = @{} }
        $run = Invoke-Capture -Case $case -World $world -Apply -Extra @{ Lab = $true; WeggegooideVm = $true; Strategy = 'System' }
        Assert-Equal 0 $run.Exit ('System: ' + $run.Text)
        Assert-Equal ('RISE-CAPTURE {"ok":true,"state":"' + $targetState + '","strategy":"System","lab":true}') $run.Last 'de laatste regel'
        Assert-Equal 'RISE capture-laboratorium (UITVOEREN, strategie System)' $run.Lines[0] 'de eerste regel'
        Assert-True ($run.Lines[0..3] -contains 'ONDERSTEUND: nee (Learn: Sysprep onder SYSTEM niet ondersteund; alleen om te meten)') 'de melding staat vooraan, zodat ze bij een ingekorte uitvoer blijft'
        Assert-True ($run.Text -match 'OK: er is geen account nodig: de taak draait als SYSTEM') 'geen account'
        Assert-True ($run.Text -notmatch 'CONTROLE aanmeldrecht-batchtaak') 'het recht Aanmelden als batchtaak is niet nodig'
        $expected = @('StopService wuauserv', 'StopService usosvc', 'SetRegistryValue AutoDownload=2', 'ResetWinHttpProxy', 'RegisterTask RISE Sysprep SYSTEM', 'StartTask RISE Sysprep', 'UnregisterTask RISE Sysprep')
        Assert-Equal ($expected -join ',') ($world.Calls -join ',') 'geen account gemaakt of verwijderd'
        Assert-Equal 0 $world.CreatePasswords.Count 'geen wachtwoord gemaakt'
        Assert-True ($null -eq $world.RegisterPasswords[0]) 'de taak is zonder wachtwoord geregistreerd'
        Assert-Equal 'ServiceAccount' ([string] $world.RegisterLogonTypes[0]) 'met het logontype ServiceAccount'
        $xml = [string] $world.Registered['RISE Sysprep']
        Assert-True ($xml.Contains('<UserId>S-1-5-18</UserId>') -and $xml.Contains('<RunLevel>HighestAvailable</RunLevel>')) 'de XML: SYSTEM en de hoogste rechten'
        Assert-True ($xml -notmatch '<LogonType>') 'zonder LogonType in de XML: het schema van de Taakplanner kent ServiceAccount niet (gemeten op de runner); RegisterTask krijgt het via COM'
        Assert-True ($xml.Contains('<Command>' + (Join-Path $case.Windows 'System32\Sysprep\sysprep.exe') + '</Command>') -and $xml.Contains('<Arguments>/oobe /generalize /quiet /quit</Arguments>')) 'de taak start sysprep zelf'
        Assert-True ($xml -notmatch '(?i)<Password') 'geen wachtwoord in de XML'
        Assert-True ($run.Text -notmatch 'wachtwoord wordt niet getoond') 'geen wachtwoord in de uitvoer'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: staat de taak na -StartGraceSeconds nog op Queued, of is er dan geen sysprep, dan stopt het wachten met sysprep-not-started (Queued telt niet als actief), met de diagnose, de aanmelding en de opruiming' -Action {
        # De control-run op een kale VM: de taak blijft Queued, er komt nooit een proces.
        $case = New-Case 'queued'
        $world = New-World @{ QueuedForever = $true }
        $before = $world.Now
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Failure $run 'sysprep-not-started' 'de taak blijft Queued'
        $waited = ($world.Now - $before).TotalSeconds
        Assert-True ($waited -ge 60 -and $waited -le 70) ('na 60 seconden opgegeven (nepklok), niet na 90 of 1200: ' + $waited)
        Assert-True ($run.Text -match 'SYSPREP: sysprep is niet gestart: na 60 seconden staat de taak op Queued \(resultaat 0x0\) zonder sysprep-proces en zonder setupact\.log of setuperr\.log') 'de uitvoer zegt waarom'
        Assert-Equal '0,30,60' (@($world.StatusLines | ForEach-Object { [regex]::Match($_, '^WACHT: ([0-9]+) s').Groups[1].Value }) -join ',') 'de statusregels tot en met de grens'
        foreach ($line in $world.StatusLines) { Assert-True ($line -match ', taak Queued/0x0, sysprep-proces 0, kinderen -, setupact -, setuperr -$') ('Queued zonder proces en zonder logboeken: ' + $line) }
        Assert-Equal 1 @(Get-Calls $world 'StopTask*').Count 'de taak die op Queued staat, is gestopt'
        Assert-True ($null -eq $world.Account -and -not $world.Tasks.ContainsKey('RISE Sysprep')) 'account en taak zijn opgeruimd'
        Assert-True ($run.Text -match 'STATUSBESTAND: ') 'het statusbestand blijft staan'
        Assert-True ($run.Text -notmatch 'SETUPERR:|SETUPACT:') 'er zijn geen logboeken van sysprep om te tonen'
        $aanmelding = Get-LineIndex $run 'AANMELDING (in het kort; de rest staat in de diagnose, deel 6):'
        Assert-True ($aanmelding -ge 0) 'de aanmelding staat erbij'
        Assert-True ($aanmelding -gt (Get-LineIndex $run 'LOG setuperr.log: ontbreekt')) 'bij sysprep-not-started staat de aanmelding achter de processen (de aanmelding is wat telt)'
        Assert-True ($run.Text.Contains('TAAKINFO RISE Sysprep: LogonType=Password RunLevel=Highest UserId=' + $fullAccount + ' Priority=5 MultipleInstances=IgnoreNew IdleSettings=PT10M/PT1H/stop True/restart False')) 'de gegevens van de taak volgens de Taakplanner, voor de opruiming'
        Assert-True ($run.Text -match 'SCHTASKS Status=Queued; Last Run Time=11/30/1999 12:00:00 AM; Last Result=0; Scheduled Task State=Enabled') 'schtasks: de staat Queued'
        Assert-True ($run.Text.Contains('SCHTASKS Logon Mode=Interactive/Background; Run As User=' + $fullAccount + '; Schedule Type=On demand only')) 'schtasks: het logontype en het account'
        Assert-True ($run.Text -match 'ACCOUNT rise-sysprep: Enabled ja, PasswordExpires nooit, PasswordRequired ja, UserMayChangePassword nee, AccountExpires nooit, PasswordLastSet 2026-12-22 11:59') 'de vlaggen van het account'
        Assert-True ($run.Text -match 'LSA: DisableDomainCreds=afwezig LsaCfgFlags=afwezig RunAsPPL=afwezig RunAsPPLBoot=afwezig LimitBlankPasswordUse=afwezig NoLMHash=afwezig ForceGuest=afwezig') 'de LSA-instellingen staan in de uitvoer'
        Assert-True ($run.Text -match 'DEVICEGUARD: EnableVirtualizationBasedSecurity=afwezig RequirePlatformSecurityFeatures=afwezig CredentialGuard\.Enabled=afwezig') 'de Device Guard-instellingen'
        Assert-True ($run.Text -match 'Win32_DeviceGuard: afwezig') 'Win32_DeviceGuard'
        Assert-Equal 0 @(Get-Calls $world 'SetEventLogEnabled*').Count 'zonder -Lab en zonder -TaskEventLog gaat er geen logboek aan'
        Assert-Equal 0 @(Get-Calls $world 'SetAuditLogon*').Count 'en de controle op aanmelden blijft zoals ze was'
        foreach ($secret in @($world.CreatePasswords) + @($world.RegisterPasswords)) {
            Assert-True ($secret.Length -ge 24 -and -not $run.Text.Contains($secret)) 'het wachtwoord staat nergens in de uitvoer'
        }

        # Het begin van de grens: 30 seconden (het minimum), en een grens boven de wachttijd geeft de wachttijd. Buiten 30 tot 300 wordt het geweigerd.
        $short = New-World @{ QueuedForever = $true }
        $shortBefore = $short.Now
        $shortRun = Invoke-Capture -Case (New-Case 'queued-30') -World $short -Apply -Extra @{ StartGraceSeconds = 30 }
        Assert-Failure $shortRun 'sysprep-not-started' 'na 30 seconden'
        Assert-True ((($short.Now - $shortBefore).TotalSeconds) -ge 30 -and (($short.Now - $shortBefore).TotalSeconds) -le 40) 'de grens is 30 seconden'
        $long = New-World @{ QueuedForever = $true }
        $longBefore = $long.Now
        $longRun = Invoke-Capture -Case (New-Case 'queued-300') -World $long -Apply -Extra @{ StartGraceSeconds = 300; SysprepTimeoutSeconds = 120 }
        Assert-Failure $longRun 'sysprep-timeout' 'de wachttijd is korter dan de grens'
        Assert-True ((($long.Now - $longBefore).TotalSeconds) -ge 120 -and (($long.Now - $longBefore).TotalSeconds) -le 130) 'de wachttijd telt eerst'
        foreach ($bad in 29, 301, 0, -1) {
            $threw = $false
            try { [void] (Invoke-Capture -Case (New-Case ('queued-fout-' + $bad)) -World (New-World) -Apply -Extra @{ StartGraceSeconds = $bad }) } catch { $threw = $true }
            Assert-True $threw ('een grens van ' + $bad + ' seconden wordt bij het binden van de parameters geweigerd')
        }
        $plan = Invoke-Capture -Case (New-Case 'queued-plan') -World (New-World) -Extra @{ StartGraceSeconds = 45 }
        Assert-Equal 0 $plan.Exit 'het plan'
        Assert-True ($plan.Text -match 'PLAN: staat de taak na 45 seconden nog op Queued, of draait er dan geen sysprep en is er geen setupact\.log of setuperr\.log: sysprep-not-started') 'het plan noemt de grens'

        # Een taak die Running staat zonder sysprep-proces en zonder logboeken is ook niet gestart; met een proces of een logboek geldt de gewone wachttijd.
        $running = New-World @{ Outcome = 'hang' }
        $runningBefore = $running.Now
        $runningRun = Invoke-Capture -Case (New-Case 'running-zonder-proces') -World $running -Apply
        Assert-Failure $runningRun 'sysprep-not-started' 'Running zonder proces'
        Assert-True ($runningRun.Text -match 'staat de taak op Running \(resultaat 0x41303\) zonder sysprep-proces') 'de uitvoer noemt Running'
        Assert-True ((($running.Now - $runningBefore).TotalSeconds) -le 70) 'na 60 seconden'
        $withProcess = New-World @{ Outcome = 'hang'; ProcessSeconds = 5000 }
        $withProcessBefore = $withProcess.Now
        $withProcessRun = Invoke-Capture -Case (New-Case 'running-met-proces') -World $withProcess -Apply -Extra @{ SysprepTimeoutSeconds = 120 }
        Assert-Failure $withProcessRun 'sysprep-timeout' 'een sysprep-proces is gezien: de gewone wachttijd'
        Assert-True ((($withProcess.Now - $withProcessBefore).TotalSeconds) -ge 120) 'de hele wachttijd'
        $withLog = New-World @{ Outcome = 'hang'; PantherAtStart = @{ 'setuperr.log' = '' } }
        $withLogRun = Invoke-Capture -Case (New-Case 'running-met-logboek') -World $withLog -Apply -Extra @{ SysprepTimeoutSeconds = 120 }
        Assert-Failure $withLogRun 'sysprep-timeout' 'een logboek van sysprep is er: de gewone wachttijd'
        Assert-True ($withLogRun.Text -notmatch 'LOG setuperr.log: ontbreekt') 'het logboek bestaat'
        # De aanmelding staat bij een timeout voor de processen: sysprep liep, dus de aanmelding werkte.
        Assert-True ((Get-LineIndex $withProcessRun 'AANMELDING (in het kort') -lt (Get-LineIndex $withProcessRun 'PROC sysprep#4242')) 'bij sysprep-timeout staat de aanmelding voor de processen'
        # De bestaande code task-not-started blijft voor een taak die nooit liep (Ready, nooit gestart).
        $never = New-World @{ StartIgnored = $true }
        Assert-Failure (Invoke-Capture -Case (New-Case 'queued-nooit') -World $never -Apply) 'task-not-started' 'een taak die nooit liep, blijft task-not-started'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: een taak die geeindigd is met een resultaat anders dan 0, 0x41301 en 0x41303 is direct sysprep-failed, met het resultaat in hex; resultaat 0 zonder ImageState houdt het respijt van 15 seconden' -Action {
        $case = New-Case 'resultaat-hex'
        $world = New-World @{ Outcome = 'fail'; RunSeconds = 5; FailResult = 2147943726; SetupErr = @('Error SYSPRP aanmelding mislukt') }
        $before = $world.Now
        $run = Invoke-Capture -Case $case -World $world -Apply
        Assert-Failure $run 'sysprep-failed' 'de taak eindigt met 0x8007052e'
        Assert-True ($run.Text -match 'SYSPREP: de taak is geeindigd met resultaat 0x8007052e zonder dat ImageState is bereikt') 'het resultaat staat in hex in de uitvoer'
        $waited = ($world.Now - $before).TotalSeconds
        Assert-True ($waited -ge 5 -and $waited -lt 15) ('direct, zonder het respijt van 15 seconden: ' + $waited)
        Assert-True ($run.Text -match 'AANMELDING \(in het kort') 'bij sysprep-failed staat ook de aanmelding in de uitvoer'

        $zero = New-World @{ Outcome = 'fail'; RunSeconds = 5; FailResult = 0 }
        $zeroBefore = $zero.Now
        $zeroRun = Invoke-Capture -Case (New-Case 'resultaat-nul') -World $zero -Apply
        Assert-Failure $zeroRun 'sysprep-failed' 'resultaat 0 zonder ImageState'
        Assert-True ($zeroRun.Text -match 'SYSPREP: de taak is geeindigd met resultaat 0x0 zonder dat ImageState is bereikt') 'resultaat 0x0'
        Assert-True ((($zero.Now - $zeroBefore).TotalSeconds) -ge 15) 'na het respijt van 15 seconden voor het register'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: het logboek van de Taakplanner en de controle op aanmelden gaan tijdelijk aan voor de taak wordt geregistreerd (laboratorium en -TaskEventLog) en in een finally terug naar de oorspronkelijke stand' -Action {
        $logName = 'Microsoft-Windows-TaskScheduler/Operational'
        $enable = "SetEventLogEnabled $logName True"
        $disable = "SetEventLogEnabled $logName False"
        $logs = { @{ 'Microsoft-Windows-TaskScheduler/Operational' = [pscustomobject]@{ Name = 'Microsoft-Windows-TaskScheduler/Operational'; Enabled = $false } } }
        $lab = @{ Lab = $true; WeggegooideVm = $true }

        # Het laboratorium, geslaagd: aan voor de eerste wijziging van het account en de taak, na afloop terug (audit: was alleen Success).
        $case = New-Case 'logboek-lab'
        $world = New-World @{ EventLogs = (& $logs); Audit = @{ Success = $true; Failure = $false; Text = 'Success' } }
        $run = Invoke-Capture -Case $case -World $world -Apply -Extra $lab
        Assert-Equal 0 $run.Exit ('laboratorium: ' + $run.Text)
        $calls = @($world.Calls | Where-Object { $_ -notlike 'RemoveProfile*' })
        $expected = @('StopService wuauserv', 'StopService usosvc', 'SetRegistryValue AutoDownload=2', 'ResetWinHttpProxy', $enable, 'SetAuditLogon True True', 'CreateAccount rise-sysprep', ('RegisterTask RISE Sysprep ' + $fullAccount), 'StartTask RISE Sysprep',
            'UnregisterTask RISE Sysprep', 'RemoveAccount rise-sysprep', $disable, 'SetAuditLogon True False')
        Assert-Equal ($expected -join ',') ($calls -join ',') 'aan voor de taak wordt geregistreerd, terug na het opruimen'
        Assert-True (-not $world.EventLogs[$logName].Enabled) 'het logboek staat weer uit'
        Assert-True ($world.Audit.Success -and -not $world.Audit.Failure -and $world.Audit.Text -eq 'Success') 'de controle op aanmelden is weer alleen Success'

        # De uitvoer van een lab-run die vroeg stopt (zo blijft ze onder de 3300 bytes en wordt er niets ingekort).
        $early = New-Case 'logboek-lab-vroeg'
        $earlyWorld = New-World @{ EventLogs = (& $logs); Audit = @{ Success = $false; Failure = $false; Text = 'No Auditing' }; RegisterFails = $true }
        $earlyRun = Invoke-Capture -Case $early -World $earlyWorld -Apply -Extra $lab
        Assert-LabFailure $earlyRun 'task-register-failed' 'Account' 'registreren mislukt'
        Assert-True ($earlyRun.Text -match "LOGBOEK: $logName staat tijdelijk aan \(wevtutil\.exe sl $logName /e:true\); het wordt na afloop teruggezet") 'de uitvoer meldt dat het logboek tijdelijk aan staat'
        Assert-True ($earlyRun.Text -match 'AUDIT: de controle op aanmelden \(Logon\) staat tijdelijk op Success en Failure \(was No Auditing\); ze wordt na afloop teruggezet') 'en de controle op aanmelden'
        Assert-True ($earlyRun.Text -match "LOGBOEK: $logName is teruggezet op uit") 'en dat het logboek is teruggezet'
        Assert-True ($earlyRun.Text -match 'AUDIT: de controle op aanmelden \(Logon\) is teruggezet op de oorspronkelijke stand') 'en de controle op aanmelden ook'
        Assert-True (-not $earlyWorld.EventLogs[$logName].Enabled -and -not $earlyWorld.Audit.Success -and -not $earlyWorld.Audit.Failure) 'na een mislukking is alles terug'
        Assert-True (@($earlyWorld.Calls).IndexOf($enable) -lt @($earlyWorld.Calls).IndexOf(('RegisterTask RISE Sysprep ' + $fullAccount))) 'aan voor het registreren'

        # Na een timeout en na sysprep-still-running ook: de finally zet terug.
        $hang = New-World @{ EventLogs = (& $logs); Outcome = 'hang'; ProcessSeconds = 5000 }
        $hangRun = Invoke-Capture -Case (New-Case 'logboek-timeout') -World $hang -Apply -Extra @{ Lab = $true; WeggegooideVm = $true; SysprepTimeoutSeconds = 120 }
        Assert-LabFailure $hangRun 'sysprep-timeout' 'Account' 'sysprep hangt'
        Assert-True ($hang.Calls -contains $enable -and $hang.Calls -contains $disable -and -not $hang.EventLogs[$logName].Enabled) 'na een timeout is het logboek terug'
        $still = New-World @{ EventLogs = (& $logs); Outcome = 'still-running' }
        $stillRun = Invoke-Capture -Case (New-Case 'logboek-nog-bezig') -World $still -Apply -Extra $lab
        Assert-LabFailure $stillRun 'sysprep-still-running' 'Account' 'sysprep draait nog'
        Assert-True ($still.Calls -contains $disable -and -not $still.EventLogs[$logName].Enabled) 'ook bij sysprep-still-running (waar de rest blijft staan) is het logboek terug'

        # Zonder het laboratorium en zonder -TaskEventLog verandert er niets; met -TaskEventLog in Capture wel, en dan ook terug.
        $plain = New-World @{ EventLogs = (& $logs); Audit = @{ Success = $true; Failure = $false; Text = 'Success' } }
        Assert-Equal 0 (Invoke-Capture -Case (New-Case 'logboek-gewoon') -World $plain -Apply).Exit 'gewone Capture'
        Assert-Equal 0 @(Get-Calls $plain 'SetEventLogEnabled*').Count 'geen logboek aan zonder -TaskEventLog'
        Assert-Equal 0 @(Get-Calls $plain 'SetAuditLogon*').Count 'en de controle op aanmelden blijft'
        $switch = New-World @{ EventLogs = (& $logs); Audit = @{ Success = $true; Failure = $false; Text = 'Success' } }
        Assert-Equal 0 (Invoke-Capture -Case (New-Case 'logboek-schakelaar') -World $switch -Apply -Extra @{ TaskEventLog = $true }).Exit 'Capture met -TaskEventLog'
        $switchCalls = @($switch.Calls | Where-Object { $_ -like 'SetEventLogEnabled*' -or $_ -like 'SetAuditLogon*' })
        Assert-Equal ($enable + ',SetAuditLogon True True,' + $disable + ',SetAuditLogon True False') ($switchCalls -join ',') 'met -TaskEventLog: aan en weer terug'
        $planWorld = New-World
        $planRun = Invoke-Capture -Case (New-Case 'logboek-plan') -World $planWorld -Extra @{ TaskEventLog = $true }
        Assert-Equal 0 $planRun.Exit 'het plan met -TaskEventLog'
        Assert-True ($planRun.Text -match 'PLAN: voor de taak wordt geregistreerd staan Microsoft-Windows-TaskScheduler/Operational en de controle op aanmelden \(auditpol, Logon\) tijdelijk aan; ze gaan in een finally terug') 'het plan noemt het'
        Assert-Equal 0 @($planWorld.Calls).Count 'een plan wijzigt niets'

        # Staat alles al aan, dan verandert er niets. Faalt het aanzetten, dan is dat een waarschuwing en gaat de run door; een controle op aanmelden die niet te lezen is, blijft ongemoeid.
        $already = New-World @{ EventLogs = @{ 'Microsoft-Windows-TaskScheduler/Operational' = [pscustomobject]@{ Name = 'Microsoft-Windows-TaskScheduler/Operational'; Enabled = $true } } }
        $alreadyRun = Invoke-Capture -Case (New-Case 'logboek-al-aan') -World $already -Apply -Extra $lab
        Assert-Equal 0 $alreadyRun.Exit 'alles stond al aan'
        Assert-Equal 0 @($already.Calls | Where-Object { $_ -like 'SetEventLogEnabled*' -or $_ -like 'SetAuditLogon*' }).Count 'dan verandert er niets'
        $fails = New-World @{ EventLogs = (& $logs); EventLogSetFails = $true; Audit = @{ Success = $false; Failure = $false; Text = 'No Auditing' }; AuditSetFails = $true }
        $failsRun = Invoke-Capture -Case (New-Case 'logboek-mislukt') -World $fails -Apply -Extra $lab
        Assert-Equal 0 $failsRun.Exit ('het aanzetten mislukt: de run gaat door: ' + $failsRun.Text)
        $unreadable = New-World @{ EventLogs = (& $logs); AuditThrows = $true }
        $unreadableRun = Invoke-Capture -Case (New-Case 'logboek-audit-onleesbaar') -World $unreadable -Apply -Extra $lab
        Assert-Equal 0 $unreadableRun.Exit 'een controle op aanmelden die niet te lezen is, stopt de run niet'
        Assert-Equal 0 @(Get-Calls $unreadable 'SetAuditLogon*').Count 'en wordt niet gewijzigd'
        $unparsed = New-World @{ Audit = @{ Success = $null; Failure = $null; Text = 'Geslaagd en mislukt' } }
        $unparsedRun = Invoke-Capture -Case (New-Case 'logboek-audit-taal') -World $unparsed -Apply -Extra $lab
        Assert-Equal 0 $unparsedRun.Exit 'een tekst die niet wordt herkend'
        Assert-Equal 0 @(Get-Calls $unparsed 'SetAuditLogon*').Count 'laat de instelling ongemoeid'

        # -TaskEventLog hoort bij de fase Capture.
        $mark = Invoke-Capture -Case (New-Case 'logboek-mark') -World (New-World) -Apply -Extra @{ Phase = 'Mark'; TaskEventLog = $true }
        Assert-MarkFailure $mark 'task-event-log-needs-capture' '-TaskEventLog bij de fase Mark'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: de fase Diagnose deel 6 toont de aanmelding en de taak (taak, accounts, LSA en Device Guard, rechten met namen, Administrators, auditpol, gebeurtenissen van de taak en Security) alleen lezen, zonder ID''s en binnen 3300 bytes' -Action {
        $logName = 'Microsoft-Windows-TaskScheduler/Operational'
        $now = (New-World).Now
        $guid = '00000000-0000-0000-0000-000000000042'
        $taskEvents = New-Object System.Collections.Generic.List[object]
        foreach ($n in 1..14) {
            [void] $taskEvents.Add([pscustomobject]@{ Time = $now.DateTime.AddMinutes(-1 * $n); Id = 100 + $n; Source = 'Microsoft-Windows-TaskScheduler'; Log = $logName; Level = 4; Text = ('Task Scheduler started "' + $guid + '" instance of the "\RISE Sysprep" task for user "TESTPC\rise-sysprep" gebeurtenis ' + $n + ' ' + ('x' * 150)) })
        }
        [void] $taskEvents.Add([pscustomobject]@{ Time = $now.DateTime.AddSeconds(-5); Id = 200; Source = 'Microsoft-Windows-TaskScheduler'; Log = $logName; Level = 4; Text = 'Task Scheduler launched action in instance of "\Microsoft\Windows\Defrag\ScheduledDefrag"' })
        $builtinSid = 'S-1-5-21-1111111111-2222222222-3333333333-500'
        $security = @(
            [pscustomobject]@{ Time = $now.DateTime.AddMinutes(-2); Id = 4625; User = $accountName; LogonType = '4'; Status = '0xc000006d'; SubStatus = '0xc000006a'; FailureReason = '%%2313' },
            [pscustomobject]@{ Time = $now.DateTime.AddMinutes(-3); Id = 4624; User = $accountName; LogonType = '5'; Status = ''; SubStatus = ''; FailureReason = '' },
            [pscustomobject]@{ Time = $now.DateTime.AddMinutes(-4); Id = 4648; User = 'anderegebruiker'; LogonType = ''; Status = ''; SubStatus = ''; FailureReason = '' })
        $lsa = 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa|'
        $guard = 'HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard|'
        $world = New-World @{
            Events = @{ $logName = $taskEvents.ToArray() }
            EventLogs = @{ $logName = [pscustomobject]@{ Name = $logName; Enabled = $false } }
            SecurityLogons = $security
            Audit = @{ Success = $true; Failure = $false; Text = 'Success' }
            Rights = @{ SeBatchLogonRight = @('*S-1-5-32-544', '*S-1-5-32-551', '*S-1-5-32-559'); SeInteractiveLogonRight = @('*S-1-5-32-544', 'Guest'); SeDenyInteractiveLogonRight = @('*S-1-5-21-1111111111-2222222222-3333333333-501'); SeNetworkLogonRight = @('*S-1-1-0', '*S-1-5-11') }
            Account = @{ Name = $accountName; Sid = $accountSid }
            BuiltinAdmin = @{ Name = 'beheerder-xyz'; Sid = $builtinSid; Enabled = $true }
            GroupMembers = @('TESTPC\Administrator', 'TESTPC\beheerder-xyz')
            RegistryValues = @{ ($lsa + 'DisableDomainCreds') = 1; ($lsa + 'RunAsPPL') = 2; ($guard + 'EnableVirtualizationBasedSecurity') = 1; 'HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\CredentialGuard|Enabled' = 1 }
            DeviceGuard = [pscustomobject]@{ Configured = @(1, 2); Running = @(1); Status = 2 }
        }
        $case = New-Case 'diagnose-6'
        $before = Get-Tree $case.Directory
        $six = Invoke-DiagnoseRun $case $world 6
        Assert-Equal 0 $six.Exit ('deel 6: ' + $six.Text)
        Assert-Equal 'RISE-DIAGNOSE {"ok":true,"part":6}' $six.Last 'de resultaatregel van deel 6'
        Assert-True ((Get-OutputBytes $six) -le 3300) ('deel 6 is hoogstens 3300 bytes: ' + (Get-OutputBytes $six))
        foreach ($line in $six.Lines) { Assert-True ($line -cmatch '\A[\x20-\x7E]*\z') ('ASCII: ' + $line) }
        Assert-True ($six.Lines[0] -cmatch '^DEEL 6/6: aanmelding en taak \([0-9]{2}:[0-9]{2}:[0-9]{2}\)$') ('de kop: ' + $six.Lines[0])
        Assert-True ($six.Lines -contains 'TAAKINFO: de taak RISE Sysprep bestaat niet (meer)') 'de taak is er niet meer in een latere diagnose'
        Assert-True ($six.Lines -contains 'ACCOUNT rise-sysprep: Enabled ja, PasswordExpires nooit, PasswordRequired ja, UserMayChangePassword nee, AccountExpires nooit, PasswordLastSet 2026-12-22 11:59') 'de vlaggen van het tijdelijke account'
        Assert-True ($six.Lines -contains 'ACCOUNT beheerder-xyz: Enabled ja, PasswordExpires 2027-02-01 10:00, PasswordRequired ja, UserMayChangePassword ja, AccountExpires nooit, PasswordLastSet 2026-12-01 09:30') 'en van het ingebouwde beheerdersaccount (op de SID gevonden)'
        Assert-True ($six.Lines -contains 'LSA: DisableDomainCreds=1 LsaCfgFlags=afwezig RunAsPPL=2 RunAsPPLBoot=afwezig LimitBlankPasswordUse=afwezig NoLMHash=afwezig ForceGuest=afwezig') 'de waarden onder Control\Lsa, als naam=waarde of afwezig'
        Assert-True ($six.Lines -contains 'DEVICEGUARD: EnableVirtualizationBasedSecurity=1 RequirePlatformSecurityFeatures=afwezig CredentialGuard.Enabled=1') 'de waarden onder DeviceGuard en Scenarios\CredentialGuard'
        Assert-True ($six.Lines -contains 'Win32_DeviceGuard: SecurityServicesConfigured=1,2 SecurityServicesRunning=1 VirtualizationBasedSecurityStatus=2') 'Win32_DeviceGuard'
        Assert-True ($six.Lines -contains 'RECHT Batch: Administrators, Backup Operators, Performance Log Users') 'het recht SeBatchLogonRight met namen in plaats van SID''s'
        Assert-True ($six.Lines -contains 'RECHT DenyBatch: -') 'een recht zonder leden'
        Assert-True ($six.Lines -contains 'RECHT Interactive: Administrators, Guest') 'een naam blijft een naam'
        Assert-True ($six.Lines -contains 'RECHT DenyInteractive: <sid>') 'een SID die Windows niet kent, is gemaskeerd'
        Assert-True ($six.Lines -contains 'RECHT Network: Everyone, Authenticated Users') 'het voorvoegsel NT AUTHORITY valt weg'
        Assert-True ($six.Lines -contains 'RECHT DenyNetwork: -') 'ook het weigerrecht voor het netwerk staat erbij'
        Assert-True ($six.Lines -contains 'LOGONPROBE: niet uitgevoerd in de fase Diagnose (alleen lezen: geen wachtwoord, geen account); de proef staat in de uitvoer van het laboratorium en van een mislukte Capture') 'de LOGONPROBE kan in deze fase niet en zegt waarom'
        Assert-Equal 0 @($world.ProbeCalls).Count 'er is geen LogonUser gedaan: de fase wijzigt niets en heeft geen wachtwoord'
        Assert-True ($six.Lines -contains 'ADMINS: TESTPC\Administrator, TESTPC\beheerder-xyz') 'de leden van Administrators'
        Assert-True ($six.Lines -contains 'AUDIT Logon: Success') 'de controle op aanmelden'
        Assert-True ($six.Text -match 'LOGBOEK Taken: Microsoft-Windows-TaskScheduler/Operational staat uit; de laatste 10 gebeurtenissen van de taak RISE Sysprep \(laatste 60 minuten\)') 'het logboek van de Taakplanner (uit, maar wel gelezen)'
        $taskLines = @($six.Lines | Where-Object { $_.StartsWith('TAAKEV ') })
        Assert-Equal 10 $taskLines.Count 'de laatste 10 gebeurtenissen van de taak, de ene van een andere taak niet'
        Assert-True ($taskLines[0] -cmatch '^TAAKEV 11:59:00 101 n4: Task Scheduler started "<guid>" instance of the "\\RISE Sysprep" task for user "TESTPC\\rise-sysprep" gebeurtenis 1 ') ('de nieuwste eerst, met ID en niveau, GUID gemaskeerd: ' + $taskLines[0])
        foreach ($line in $taskLines) { Assert-True ($line.Length -ge 80 -and $line.Length -le 175) ('een gebeurtenis is niet korter dan 80 en niet langer dan 140 tekens tekst: ' + $line.Length) }
        Assert-True ($six.Text -notmatch 'ScheduledDefrag') 'een gebeurtenis van een andere taak telt niet'
        Assert-True ($six.Lines -contains ('SEC: Security 4624, 4625 en 4648 van de laatste 10 minuten voor ' + $accountName + ', beheerder-xyz: 2 gebeurtenis(sen)')) ('Security: voor de twee accounts, de gebeurtenis van een andere gebruiker niet: ' + (@($six.Lines | Where-Object { $_.StartsWith('SEC') }) -join ' | '))
        Assert-True ($six.Lines -contains 'SEC 11:58:00 4625 rise-sysprep LogonType=4 Status=0xc000006d SubStatus=0xc000006a FailureReason=%%2313') 'een mislukte aanmelding met LogonType, Status, SubStatus en FailureReason'
        Assert-True ($six.Lines -contains 'SEC 11:57:00 4624 rise-sysprep LogonType=5') 'een geslaagde aanmelding met alleen de velden die er zijn'
        Assert-True ($six.Text -notmatch 'anderegebruiker') 'de gebeurtenis van een andere gebruiker is niet getoond'
        Assert-True ($six.Text -notmatch 'S-1-5-21|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}') 'geen SID en geen GUID in de uitvoer'
        $securityCall = @($world.SecurityCalls)[0]
        Assert-Equal 'rise-sysprep,beheerder-xyz' (@($securityCall.Users) -join ',') 'de gebruikers: het tijdelijke account en het ingebouwde beheerdersaccount'
        Assert-Equal 10 ([int] ($world.Now.UtcDateTime - [DateTime] $securityCall.SinceUtc).TotalMinutes) 'Security: de laatste 10 minuten'
        Assert-Equal 6 $securityCall.Max 'Security: hoogstens 6'
        $taskCall = @($world.EventCalls | Where-Object { $_.Key -eq $logName })[0]
        Assert-Equal 60 ([int] ($world.Now.UtcDateTime - [DateTime] $taskCall.SinceUtc).TotalMinutes) 'de Taakplanner: de laatste 60 minuten'
        Assert-TreeUnchanged $before $case.Directory 'deel 6'
        Assert-Equal 0 @($world.Calls).Count 'alleen lezen: geen logboek aangezet, niets gewijzigd'

        # Elke bron die niet te lezen is, geeft een regel en het deel gaat door.
        $broken = New-World @{ TaskDetailThrows = $true; AuditThrows = $true; SecurityThrows = $true; GroupMembersThrow = $true; RightsThrow = $true; DeviceGuardThrows = $true; EventsThrow = @($logName)
            EventLogs = @{ $logName = [pscustomobject]@{ Name = $logName; Enabled = $true } }; Tasks = @{ 'RISE Sysprep' = 'Ready'; 'RISE First Boot' = 'Ready' } }
        $brokenRun = Invoke-DiagnoseRun (New-Case 'diagnose-6-kapot') $broken 6
        Assert-Equal 0 $brokenRun.Exit ('bronnen die niet te lezen zijn stoppen deel 6 niet: ' + $brokenRun.Text)
        Assert-Equal 'RISE-DIAGNOSE {"ok":true,"part":6}' $brokenRun.Last 'de resultaatregel'
        foreach ($pattern in 'TAAKINFO: niet te lezen \(RuntimeException: Taakplanner kapot\)', 'RECHTEN: niet te lezen \(RuntimeException: secedit kapot\)', 'ADMINS: niet te lezen \(RuntimeException: net kapot\)', 'AUDIT Logon: niet te lezen \(RuntimeException: auditpol kapot\)', 'SEC: niet te lezen \(RuntimeException: Security-logboek kapot\)',
            'Win32_DeviceGuard: niet te lezen \(RuntimeException: WMI kapot\)', 'TAAKEV: niet te lezen \(RuntimeException: logboek kapot\)') {
            Assert-True ($brokenRun.Text -match $pattern) ('de reden staat erbij, met het type en de melding: ' + $pattern)
        }
        Assert-True ($brokenRun.Text -match 'LSA: DisableDomainCreds=afwezig') 'de registerwaarden zijn er wel'

        # Alles lang: het deel blijft onder 3300 bytes en de vaste regels blijven staan.
        $members = @(1..40 | ForEach-Object { 'TESTPC\gebruiker-met-een-lange-naam-' + $_ })
        $many = New-World @{
            Events = @{ $logName = $taskEvents.ToArray() }; EventLogs = @{ $logName = [pscustomobject]@{ Name = $logName; Enabled = $true } }
            SecurityLogons = @(1..9 | ForEach-Object { [pscustomobject]@{ Time = $now.DateTime.AddMinutes(-1 * $_); Id = 4625; User = $accountName; LogonType = '4'; Status = '0xc000006d'; SubStatus = '0xc000006a'; FailureReason = '%%2313' } })
            Rights = @{ SeBatchLogonRight = $members; SeDenyBatchLogonRight = $members; SeInteractiveLogonRight = $members; SeDenyInteractiveLogonRight = $members; SeNetworkLogonRight = $members; SeDenyNetworkLogonRight = $members }
            Account = @{ Name = $accountName; Sid = $accountSid }; BuiltinAdmin = @{ Name = 'beheerder-xyz'; Sid = $builtinSid; Enabled = $true }; GroupMembers = $members
        }
        $manyRun = Invoke-DiagnoseRun (New-Case 'diagnose-6-veel') $many 6
        Assert-Equal 0 $manyRun.Exit 'veel en lange regels'
        Assert-True ((Get-OutputBytes $manyRun) -le 3300) ('toch hoogstens 3300 bytes: ' + (Get-OutputBytes $manyRun))
        Assert-Equal 'RISE-DIAGNOSE {"ok":true,"part":6}' $manyRun.Last 'de resultaatregel'
        Assert-True ($manyRun.Text -match 'RECHT Batch: ' -and $manyRun.Text -match 'ADMINS: ') 'de vaste regels blijven staan'
        Assert-True (@($manyRun.Lines | Where-Object { $_.StartsWith('TAAKEV ') }).Count -ge 3) 'en zoveel gebeurtenissen als passen'
        foreach ($line in $manyRun.Lines) { Assert-True ($line.Length -le 240) ('hoogstens 240 tekens per regel: ' + $line.Length) }
    }

    Invoke-ImageTest -Name 'Prepare-Capture: strategie TaskS4U: een taak als het tijdelijke account met logontype S4U, het wachtwoord gaat bij het registreren mee en staat nergens in de uitvoer' -Action {
        $case = New-Case 'lab-s4u'
        $world = New-World
        $run = Invoke-Capture -Case $case -World $world -Apply -Extra @{ Lab = $true; WeggegooideVm = $true; Strategy = 'TaskS4U' }
        Assert-Equal 0 $run.Exit ('TaskS4U: ' + $run.Text)
        Assert-Equal ('RISE-CAPTURE {"ok":true,"state":"' + $targetState + '","strategy":"TaskS4U","lab":true}') $run.Last 'de laatste regel noemt de strategie'
        Assert-Equal 'RISE capture-laboratorium (UITVOEREN, strategie TaskS4U)' $run.Lines[0] 'de eerste regel'
        Assert-True ($run.Text -match 'STRATEGIE TaskS4U: een taak als het tijdelijke account met logontype S4U') 'de strategie wordt toegelicht'
        Assert-Equal 'S4U' ([string] $world.RegisterLogonTypes[0]) 'de taak is met logontype S4U geregistreerd'
        Assert-True (([string] $world.Registered['RISE Sysprep']).Contains('<LogonType>S4U</LogonType>')) 'ook in de XML'
        Assert-True ($world.RegisterPasswords[0] -ceq $world.CreatePasswords[0]) 'het wachtwoord gaat bij het registreren mee (de Taakplanner vraagt erom voor een ander account)'
        $calls = @($world.Calls | Where-Object { $_ -notlike 'RemoveProfile*' })
        Assert-Equal 'StopService wuauserv,StopService usosvc,SetRegistryValue AutoDownload=2,ResetWinHttpProxy,CreateAccount rise-sysprep,RegisterTask RISE Sysprep TESTPC,StartTask RISE Sysprep,UnregisterTask RISE Sysprep,RemoveAccount rise-sysprep'.Replace('TESTPC', $fullAccount) ($calls -join ',') 'de volgorde van een taakstrategie'
        Assert-True ($run.Text -match 'TAAKINFO RISE Sysprep: LogonType=S4U RunLevel=Highest') 'het laboratorium toont de gegevens van de taak, ook na een succes'
        Assert-True ($run.Text -match 'PROFIEL rise-sysprep: ') 'en het profiel van het account'
        Assert-Equal 0 @(Get-Calls $world 'StartProcessAs*').Count 'geen proces gestart'
        Assert-NoSecret $run $world $case 'TaskS4U'
        # De LOGONPROBE staat bij het begin van de strategie (voor de taak wordt geregistreerd), voor het account van de run, met het wachtwoord van dat account (alleen naar de
        # provider). Per type: gelukt, de foutcode decimaal en hex, en de duur; de rechten staan in dezelfde melding.
        Assert-Equal 1 @($world.ProbeCalls).Count 'een LogonUser-proef'
        Assert-Equal $fullAccount ([string] $world.ProbeCalls[0].UserName) 'voor het tijdelijke account'
        Assert-True ($world.ProbeCalls[0].Secret -ceq $world.CreatePasswords[0]) 'met het wachtwoord van het account'
        Assert-Equal 1 $world.ProbeCountAtRegister 'de proef is gedaan voor de taak werd geregistreerd'
        Assert-True ($run.Lines -contains 'LOGONPROBE rise-sysprep: BATCH ja 0/0x0 12 ms, INTERACTIVE ja 0/0x0 9 ms, NETWORK ja 0/0x0 8 ms') 'per type: gelukt, foutcode (decimaal en hex) en duur'
        Assert-True ($run.Lines -contains 'LOGONPROBE rechten (secedit): Batch=Performance Log Users,Backup Operators,Administrators; Interactive=-') 'de rechten Batch en Interactive in dezelfde melding'
        Assert-True ($run.Lines -contains 'LOGONPROBE rechten (secedit): DenyBatch=-; DenyInteractive=-; DenyNetwork=-; rise-sysprep lid van Administrators: nee') 'en de weigerrechten en het lidmaatschap van Administrators'
        # Zonder -Strategy TaskS4U geeft -TaskLogonType het logontype; de strategie wint van -TaskLogonType.
        $override = New-World
        [void] (Invoke-Capture -Case (New-Case 'lab-s4u-voorrang') -World $override -Apply -Extra @{ Lab = $true; WeggegooideVm = $true; Strategy = 'TaskS4U'; TaskLogonType = 'Password' })
        Assert-Equal 'S4U' ([string] $override.RegisterLogonTypes[0]) 'de strategie bepaalt het logontype'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: strategie StartProcess: zonder taak, LogonUser en CreateProcessAsUser als het tijdelijke account vanuit deze sessie, alles van het proces gesloten voor het account weg gaat; een fout (de Win32-foutcode) staat volledig bij de resultaatregel, zonder wachtwoord' -Action {
        $profilePath = Join-Path (Join-Path 'C:\' 'Users') $accountName
        $case = New-Case 'lab-startprocess'
        $world = New-World @{ RunSeconds = 40; EndSeconds = 10; CreatesProfile = $true; ProfilePath = $profilePath; CloseNotes = @('profiel ontladen (UnloadUserProfile)', 'handvatten en token gesloten') }
        $run = Invoke-Capture -Case $case -World $world -Apply -Extra @{ Lab = $true; WeggegooideVm = $true; Strategy = 'StartProcess' }
        Assert-Equal 0 $run.Exit ('StartProcess: ' + $run.Text)
        Assert-Equal ('RISE-CAPTURE {"ok":true,"state":"' + $targetState + '","strategy":"StartProcess","lab":true}') $run.Last 'de laatste regel'
        $calls = @($world.Calls | Where-Object { $_ -notlike 'RemoveProfile*' })
        Assert-Equal ('StopService wuauserv,StopService usosvc,SetRegistryValue AutoDownload=2,ResetWinHttpProxy,CreateAccount rise-sysprep,StartProcessAs ' + $fullAccount + ',CloseStartedProcess,RemoveAccount rise-sysprep') ($calls -join ',') 'geen taak: alleen het proces, daarna alles van het proces gesloten voor het account verdwijnt'
        Assert-Equal 0 @(Get-Calls $world 'RegisterTask*').Count 'er is geen taak geregistreerd'
        Assert-True $world.StartedClosed 'het proces, het geladen profiel en het token zijn gesloten'
        Assert-Equal (Join-Path $case.Windows 'System32\Sysprep\sysprep.exe') $world.Started.FilePath 'het programma'
        Assert-Equal '/oobe /generalize /quiet /quit' $world.Started.Arguments 'dezelfde argumenten als de andere strategieen'
        Assert-Equal (Join-Path $case.Windows 'System32\Sysprep') $world.Started.WorkingDirectory 'de werkmap is de Sysprep-map'
        Assert-Equal $fullAccount $world.Started.UserName 'als het tijdelijke account'
        Assert-True ($world.StartPasswords[0] -ceq $world.CreatePasswords[0]) 'met het wachtwoord van het account'
        Assert-Equal 1 $world.ProbeCountAtStart 'de LOGONPROBE is gedaan voor het proces werd gestart'
        Assert-Equal $fullAccount ([string] $world.ProbeCalls[0].UserName) 'voor het account dat het proces gebruikt'
        Assert-True ($run.Text -match 'OK: sysprep gestart met LogonUser en CreateProcessAsUser als .* \(werkmap ') 'de uitvoer noemt de aanroep (niet Start-Process -Credential)'
        Assert-True ($run.Text -notmatch 'Start-Process -Credential .* -LoadUserProfile') 'er staat geen Start-Process -Credential in de uitvoer van de aanroep'
        Assert-True ($run.Text -match 'OK: ImageState is IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE en het proces en sysprep zijn geeindigd met resultaat 0') 'het proces is geeindigd met 0'
        Assert-True (@($world.StatusLines | Where-Object { $_ -match ', taak Running/-, sysprep-proces 1 ' }).Count -ge 1 -and @($world.StatusLines | Where-Object { $_ -match ', taak Exited/0x0, ' }).Count -ge 0) 'de statusregel toont het gestarte proces als taak Running'
        # De aantekeningen van de start (welk logontype, het token, het profiel, poging 1) en wat het sluiten opleverde, staan bij de resultaatregel: na de aanmelding, voor de rest.
        foreach ($note in 'LogonUser BATCH gelukt in 5 ms', 'token: verhoogd ja (type Full), integriteit High (12288)', 'profiel geladen (LoadUserProfile)', 'poging 1 (CreateProcessAsUser met lpDesktop leeg): proces 4242 gestart', 'profiel ontladen (UnloadUserProfile)', 'handvatten en token gesloten') {
            Assert-True ($run.Lines -contains ('STARTPROC: ' + $note)) ('de aantekening: ' + $note)
        }
        Assert-True ((Get-LineIndex $run 'AANMELDING (in het kort') -lt (Get-LineIndex $run 'STARTPROC: LogonUser BATCH gelukt') -and (Get-LineIndex $run 'STARTPROC: profiel ontladen') -lt ($run.Lines.Count - 1)) 'de aantekeningen staan na de aanmelding en voor de resultaatregel'
        Assert-NoSecret $run $world $case 'StartProcess'

        # Een fout van Windows: LogonUser weigert beide logontypes met 1385. De volledige tekst met de Win32-foutcode staat erin, het wachtwoord niet, en account en profiel zijn opgeruimd.
        $failCase = New-Case 'lab-startprocess-1385'
        $failWorld = New-World @{ StartProcessFails = $true }
        $failRun = Invoke-Capture -Case $failCase -World $failWorld -Apply -Extra @{ Lab = $true; WeggegooideVm = $true; Strategy = 'StartProcess' }
        Assert-LabFailure $failRun 'process-start-failed' 'StartProcess' 'het starten van het proces mislukt'
        $errorText = (@($failRun.Lines | Where-Object { $_.StartsWith('STARTFOUT: ') } | ForEach-Object { $_.Substring(11) }) -join '')
        Assert-True ($errorText.Contains('InvalidOperationException: de aanmelding mislukte') -and $errorText.Contains('Win32Exception: LogonUser mislukte voor BATCH en INTERACTIVE') -and $errorText.Contains('(NativeErrorCode 1385)')) ('de volledige tekst, met de NativeErrorCode: ' + $errorText)
        Assert-True ($errorText.Contains('***')) 'het wachtwoord in de foutmelding is vervangen'
        Assert-True ($failRun.Text -match 'FOUT: het proces als .* starten \(LogonUser en CreateProcessAsUser\) mislukte, de volledige tekst:') 'de kop'
        Assert-True ($failRun.Lines -contains 'STARTPROC: LogonUser BATCH mislukte: 1385 (0x569) na 8 ms: Logon failure: the user has not been granted the requested logon type at this machine') 'de aantekening noemt het logontype dat mislukte, met de foutcode decimaal en hex'
        Assert-True ($failRun.Text -match 'LOGONPROBE rise-sysprep: BATCH ja') 'de LOGONPROBE staat in de uitvoer (de proef zelf is hier gelukt)'
        Assert-True ($null -eq $failWorld.Account) 'het account is opgeruimd'
        Assert-True ($failRun.Text -match 'AANMELDING \(in het kort') 'ook bij een mislukte start staat de aanmelding in de uitvoer'
        Assert-Equal 0 @(Get-Calls $failWorld 'StartTask*').Count 'er is geen taak gestart'
        Assert-Equal 1 @(Get-Calls $failWorld 'CloseStartedProcess').Count 'ook na een mislukte start wordt er opgeruimd (de provider sluit wat er open was)'
        Assert-True ((Get-LineIndex $failRun 'STARTFOUT: ') -gt (Get-LineIndex $failRun 'AANMELDING (in het kort')) 'de foutmelding staat na de aanmelding, bij de resultaatregel'
        Assert-NoSecret $failRun $failWorld $failCase 'StartProcess (fout)'

        # Een proces dat eindigt met een foutcode (hier 0xC0000142): direct sysprep-failed, met de code in hex. Een proces dat blijft draaien: timeout, en het wordt gestopt.
        $exit = New-World @{ Outcome = 'fail'; RunSeconds = 5; FailResult = 3221225794 }
        $exitRun = Invoke-Capture -Case (New-Case 'lab-startprocess-exit') -World $exit -Apply -Extra @{ Lab = $true; WeggegooideVm = $true; Strategy = 'StartProcess' }
        Assert-LabFailure $exitRun 'sysprep-failed' 'StartProcess' 'het proces eindigt met een foutcode'
        Assert-True ($exitRun.Text -match 'SYSPREP: het gestarte proces is geeindigd met resultaat 0xc0000142 zonder dat ImageState is bereikt') 'de afsluitcode in hex'
        # Een afsluitcode die Windows niet geeft (GetExitCodeProcess faalt): het proces is wel geeindigd, dus sysprep-failed met onleesbaar, geen stilzwijgende 0.
        $unreadable = New-World @{ Outcome = 'fail'; RunSeconds = 5; FailResult = $null }
        $unreadableRun = Invoke-Capture -Case (New-Case 'lab-startprocess-onleesbaar') -World $unreadable -Apply -Extra @{ Lab = $true; WeggegooideVm = $true; Strategy = 'StartProcess' }
        Assert-LabFailure $unreadableRun 'sysprep-failed' 'StartProcess' 'een afsluitcode die niet te lezen is'
        Assert-True ($unreadableRun.Text -match 'SYSPREP: het gestarte proces is geeindigd met resultaat onleesbaar zonder dat ImageState is bereikt') 'onleesbaar en niet 0'
        $hang = New-World @{ Outcome = 'hang' }
        $hangRun = Invoke-Capture -Case (New-Case 'lab-startprocess-hangt') -World $hang -Apply -Extra @{ Lab = $true; WeggegooideVm = $true; Strategy = 'StartProcess'; SysprepTimeoutSeconds = 120 }
        Assert-LabFailure $hangRun 'sysprep-timeout' 'StartProcess' 'het proces hangt'
        Assert-Equal 1 @(Get-Calls $hang 'StopSysprepProcesses*').Count 'het proces dat nog draait, is gestopt voor het account verdwijnt'
        Assert-True ($hangRun.Text -match 'LAB: het gestarte sysprep-proces draaide nog en is gestopt met taskkill /F /T') 'de uitvoer meldt het'
        # Een proces dat er niet is (geen sysprep-proces en geen logboeken) is niet gestart.
        $invisible = New-World @{ Outcome = 'hang'; StartProcessInvisible = $true }
        $invisibleBefore = $invisible.Now
        $invisibleRun = Invoke-Capture -Case (New-Case 'lab-startprocess-onzichtbaar') -World $invisible -Apply -Extra @{ Lab = $true; WeggegooideVm = $true; Strategy = 'StartProcess' }
        Assert-LabFailure $invisibleRun 'sysprep-not-started' 'StartProcess' 'er is geen sysprep-proces'
        Assert-True ($invisibleRun.Text -match 'staat het gestarte proces op Running \(resultaat onleesbaar\) zonder sysprep-proces') 'de uitvoer noemt het proces'
        Assert-True ((($invisible.Now - $invisibleBefore).TotalSeconds) -le 70) 'na de grens van 60 seconden'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: de strategieen TaskBuiltinAdmin en StartProcessBuiltinAdmin gebruiken het ingebouwde beheerdersaccount (RID 500, op de SID gevonden), zetten een nieuw wachtwoord, schakelen het zo nodig in en laten het staan' -Action {
        $builtinSid = 'S-1-5-21-1111111111-2222222222-3333333333-500'
        $builtinName = 'beheerder-xyz'
        $builtinAccount = $env:COMPUTERNAME + '\' + $builtinName
        $profilePath = Join-Path (Join-Path 'C:\' 'Users') $builtinName
        $lab = @{ Lab = $true; WeggegooideVm = $true }

        $case = New-Case 'lab-builtin-taak'
        $world = New-World @{ BuiltinAdmin = @{ Name = $builtinName; Sid = $builtinSid; Enabled = $false }; CreatesProfile = $true; ProfilePath = $profilePath }
        $run = Invoke-Capture -Case $case -World $world -Apply -Extra ($lab + @{ Strategy = 'TaskBuiltinAdmin' })
        Assert-Equal 0 $run.Exit ('TaskBuiltinAdmin: ' + $run.Text)
        Assert-Equal ('RISE-CAPTURE {"ok":true,"state":"' + $targetState + '","strategy":"TaskBuiltinAdmin","lab":true}') $run.Last 'de laatste regel'
        $calls = @($world.Calls | Where-Object { $_ -notlike 'RemoveProfile*' })
        Assert-Equal ('StopService wuauserv,StopService usosvc,SetRegistryValue AutoDownload=2,ResetWinHttpProxy,SetAccountPassword ' + $builtinName + ',EnableAccount ' + $builtinName + ',RegisterTask RISE Sysprep ' + $builtinAccount + ',StartTask RISE Sysprep,UnregisterTask RISE Sysprep') ($calls -join ',') 'nieuw wachtwoord, ingeschakeld omdat het uit stond, taak als dat account, geen account gemaakt of verwijderd'
        Assert-Equal 'Password' ([string] $world.RegisterLogonTypes[0]) 'met logontype Password'
        Assert-True ($world.RegisterPasswords[0] -ceq $world.BuiltinPasswords[0]) 'het nieuwe wachtwoord gaat naar de taak'
        Assert-Equal 0 $world.CreatePasswords.Count 'er is geen tijdelijk account gemaakt'
        Assert-True ($null -ne $world.BuiltinAdmin -and $world.BuiltinAdmin.Enabled) 'het account blijft staan, nu ingeschakeld'
        Assert-True ($run.Text.Contains('OK: het ingebouwde beheerdersaccount (RID 500) is ' + $builtinName + ' (was ingeschakeld: nee); nieuw willekeurig wachtwoord gezet, niet getoond; het account blijft staan')) 'de uitvoer noemt het account (op de SID gevonden) en dat het blijft'
        Assert-True ($run.Text.Contains('PROFIEL ' + $builtinName + ': geladen')) 'het profiel dat ontstond, staat in de uitvoer'
        Assert-True ($run.Text.Contains($profilePath)) 'met het pad'
        Assert-True ($run.Text -match ('ACCOUNT ' + [regex]::Escape($builtinName) + ': Enabled ja')) 'en de vlaggen van dat account'
        Assert-NoSecret $run $world $case 'TaskBuiltinAdmin'
        # De LOGONPROBE is voor het ingebouwde account, met het nieuwe wachtwoord, en gedaan voor de taak werd geregistreerd.
        Assert-Equal 1 @($world.ProbeCalls).Count 'een LogonUser-proef'
        Assert-Equal $builtinAccount ([string] $world.ProbeCalls[0].UserName) 'voor het ingebouwde beheerdersaccount'
        Assert-True ($world.ProbeCalls[0].Secret -ceq $world.BuiltinPasswords[0]) 'met het nieuwe wachtwoord'
        Assert-Equal 1 $world.ProbeCountAtRegister 'voor de taak werd geregistreerd'
        Assert-True ($run.Text -match ('LOGONPROBE ' + [regex]::Escape($builtinName) + ': BATCH ja 0/0x0 12 ms')) 'de regel noemt het account (op de SID gevonden)'

        # Staat het account al aan, dan wordt het niet opnieuw ingeschakeld.
        $enabled = New-World @{ BuiltinAdmin = @{ Name = $builtinName; Sid = $builtinSid; Enabled = $true } }
        Assert-Equal 0 (Invoke-Capture -Case (New-Case 'lab-builtin-aan') -World $enabled -Apply -Extra ($lab + @{ Strategy = 'TaskBuiltinAdmin' })).Exit 'een account dat al aan staat'
        Assert-Equal 0 @(Get-Calls $enabled 'EnableAccount*').Count 'wordt niet opnieuw ingeschakeld'

        # Zonder taak: LogonUser en CreateProcessAsUser als het ingebouwde account.
        $processCase = New-Case 'lab-builtin-proces'
        $processWorld = New-World @{ BuiltinAdmin = @{ Name = $builtinName; Sid = $builtinSid; Enabled = $true }; RunSeconds = 40; EndSeconds = 10 }
        $processRun = Invoke-Capture -Case $processCase -World $processWorld -Apply -Extra ($lab + @{ Strategy = 'StartProcessBuiltinAdmin' })
        Assert-Equal 0 $processRun.Exit ('StartProcessBuiltinAdmin: ' + $processRun.Text)
        Assert-Equal ('RISE-CAPTURE {"ok":true,"state":"' + $targetState + '","strategy":"StartProcessBuiltinAdmin","lab":true}') $processRun.Last 'de laatste regel'
        $processCalls = @($processWorld.Calls | Where-Object { $_ -notlike 'RemoveProfile*' })
        Assert-Equal ('StopService wuauserv,StopService usosvc,SetRegistryValue AutoDownload=2,ResetWinHttpProxy,SetAccountPassword ' + $builtinName + ',StartProcessAs ' + $builtinAccount + ',CloseStartedProcess') ($processCalls -join ',') 'geen taak, geen account gemaakt of verwijderd, wel alles van het proces gesloten'
        Assert-Equal $builtinAccount $processWorld.Started.UserName 'het proces draait als het ingebouwde account'
        Assert-True ($processWorld.StartPasswords[0] -ceq $processWorld.BuiltinPasswords[0]) 'met het nieuwe wachtwoord'
        Assert-Equal 1 $processWorld.ProbeCountAtStart 'de LOGONPROBE is gedaan voor het proces werd gestart'
        Assert-Equal $builtinAccount ([string] $processWorld.ProbeCalls[0].UserName) 'voor het ingebouwde account'
        Assert-NoSecret $processRun $processWorld $processCase 'StartProcessBuiltinAdmin'

        # Geen account met RID 500, een account dat niet te wijzigen is: duidelijke codes, niets gemaakt.
        $missing = New-World
        $missingRun = Invoke-Capture -Case (New-Case 'lab-builtin-weg') -World $missing -Apply -Extra ($lab + @{ Strategy = 'TaskBuiltinAdmin' })
        Assert-LabFailure $missingRun 'builtin-admin-missing' 'TaskBuiltinAdmin' 'er is geen account met RID 500'
        Assert-Equal 0 @(Get-Calls $missing 'RegisterTask*').Count 'dan ook geen taak'
        $locked = New-World @{ BuiltinAdmin = @{ Name = $builtinName; Sid = $builtinSid; Enabled = $true }; BuiltinSetFails = $true }
        Assert-LabFailure (Invoke-Capture -Case (New-Case 'lab-builtin-vast') -World $locked -Apply -Extra ($lab + @{ Strategy = 'StartProcessBuiltinAdmin' })) 'builtin-admin-failed' 'StartProcessBuiltinAdmin' 'het wachtwoord zetten mislukt'
        Assert-Equal 0 @(Get-Calls $locked 'StartProcessAs*').Count 'dan start er geen proces'

        # Het ingebouwde account wordt op de SID gevonden en nooit op de naam: de code kent het patroon van de SID en geen vaste naam.
        $source = [IO.File]::ReadAllText($captureScript)
        Assert-True ($source.Contains("-cmatch '^S-1-5-21-[0-9-]+-500$'")) 'de provider zoekt op de SID (RID 500)'
        Assert-True ($source -notmatch '(?i)risebuilder|Get-LocalUser\s+-Name\s+[''"]?Administrator') 'en kent geen vaste naam'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: de LOGONPROBE (LogonUser met BATCH, INTERACTIVE en NETWORK) wordt bij het begin van elke strategie met een account gedaan en staat bij de resultaatregel; in Capture alleen bij een mislukking (niet bij sysprep-still-running); elke foutcode, een hangende aanmelding en een proef die niet kan, geven een regel; nooit in de fase Diagnose' -Action {
        $lab = @{ Lab = $true; WeggegooideVm = $true }

        # Productie: een geslaagde Capture doet geen LogonUser en laadt de native hulpklasse dus niet.
        $okCase = New-Case 'probe-productie-ok'
        $okWorld = New-World
        $okRun = Invoke-Capture -Case $okCase -World $okWorld -Apply
        Assert-Equal 0 $okRun.Exit ('een geslaagde Capture: ' + $okRun.Text)
        Assert-Equal 0 @($okWorld.ProbeCalls).Count 'geen LOGONPROBE bij een geslaagde Capture'
        Assert-True ($okRun.Text -notmatch 'LOGONPROBE') 'ook niet in de uitvoer'

        # Productie: bij een mislukking (sysprep hangt) staat de proef in de uitvoer, gedaan voor de opruiming (het account en het wachtwoord bestaan nog).
        $hangCase = New-Case 'probe-productie-hangt'
        $hangWorld = New-World @{ Outcome = 'hang'; ProcessSeconds = 5000; GroupMembers = @('TESTPC\Administrator', ('TESTPC\' + $accountName)) }
        $hangRun = Invoke-Capture -Case $hangCase -World $hangWorld -Apply -Extra @{ SysprepTimeoutSeconds = 120 }
        Assert-Failure $hangRun 'sysprep-timeout' 'sysprep hangt'
        Assert-Equal 1 @($hangWorld.ProbeCalls).Count 'een LOGONPROBE bij de mislukking'
        Assert-Equal $fullAccount ([string] $hangWorld.ProbeCalls[0].UserName) 'voor het tijdelijke account'
        Assert-True ($hangWorld.ProbeCalls[0].Secret -ceq $hangWorld.CreatePasswords[0]) 'met het wachtwoord dat het script maakte'
        Assert-True ($hangRun.Lines -contains 'LOGONPROBE rise-sysprep: BATCH ja 0/0x0 12 ms, INTERACTIVE ja 0/0x0 9 ms, NETWORK ja 0/0x0 8 ms') 'de regel staat in de uitvoer'
        Assert-True ($hangRun.Text -match 'rise-sysprep lid van Administrators: ja') 'het account is lid van Administrators (net localgroup)'
        Assert-True ((Get-LineIndex $hangRun 'LOGONPROBE rise-sysprep:') -gt (Get-LineIndex $hangRun 'DIAG: PROC naam#id') -and (Get-LineIndex $hangRun 'LOGONPROBE rise-sysprep:') -lt ($hangRun.Lines.Count - 1)) 'de proef staat bij de resultaatregel, na de diagnose'
        Assert-True ($null -eq $hangWorld.Account) 'het account is daarna opgeruimd: de proef is dus voor de opruiming gedaan'
        Assert-NoSecret $hangRun $hangWorld $hangCase 'productie hangt'

        # Productie: sysprep dat nog draait na ImageState wordt niet gestoord door aanmeldingen: geen proef.
        $stillWorld = New-World @{ Outcome = 'still-running'; ProcessSeconds = 5000 }
        $stillRun = Invoke-Capture -Case (New-Case 'probe-productie-still') -World $stillWorld -Apply
        Assert-Failure $stillRun 'sysprep-still-running' 'sysprep draait nog'
        Assert-Equal 0 @($stillWorld.ProbeCalls).Count 'geen proef terwijl sysprep nog draait'

        # Laboratorium: elke foutcode staat erbij, decimaal en hex, met de tekst van Windows op een eigen regel; de run gaat door.
        $failResults = @(
            [pscustomobject]@{ Type = 'BATCH'; Ok = $false; Error = 1385; Ms = 31; Text = 'Logon failure: the user has not been granted the requested logon type at this machine' },
            [pscustomobject]@{ Type = 'INTERACTIVE'; Ok = $true; Error = 0; Ms = 12; Text = '' },
            [pscustomobject]@{ Type = 'NETWORK'; Ok = $false; Error = 1326; Ms = 15000; Text = 'The user name or password is incorrect.' })
        $failProbe = New-World @{ ProbeResults = $failResults }
        $failProbeRun = Invoke-Capture -Case (New-Case 'probe-fouten') -World $failProbe -Apply -Extra ($lab + @{ Strategy = 'TaskS4U' })
        Assert-Equal 0 $failProbeRun.Exit ('een proef met fouten stopt de run niet: ' + $failProbeRun.Text)
        Assert-True ($failProbeRun.Lines -contains 'LOGONPROBE rise-sysprep: BATCH nee 1385/0x569 31 ms, INTERACTIVE ja 0/0x0 12 ms, NETWORK nee 1326/0x52e 15000 ms') 'per type: ja of nee, de foutcode decimaal en hex en de duur'
        Assert-True ($failProbeRun.Lines -contains 'LOGONPROBE BATCH 1385: Logon failure: the user has not been granted the requested logon type at this machine') 'de tekst van Windows bij een mislukt type'
        Assert-True ($failProbeRun.Lines -contains 'LOGONPROBE NETWORK 1326: The user name or password is incorrect.') 'ook voor het tweede mislukte type'
        Assert-Equal 0 @($failProbeRun.Lines | Where-Object { $_.StartsWith('LOGONPROBE INTERACTIVE') }).Count 'een type dat slaagt, krijgt geen foutregel'

        # Een aanmelding die hangt (de time-out van de hulpklasse): de foutcode 1460 en de tekst.
        $hanging = @('BATCH', 'INTERACTIVE', 'NETWORK') | ForEach-Object { [pscustomobject]@{ Type = $_; Ok = $false; Error = 1460; Ms = 15000; Text = 'time-out: LogonUser hangt' } }
        $hangingRun = Invoke-Capture -Case (New-Case 'probe-hangt') -World (New-World @{ ProbeResults = $hanging }) -Apply -Extra ($lab + @{ Strategy = 'Account' })
        Assert-Equal 0 $hangingRun.Exit 'een LogonUser die hangt, stopt de run niet'
        Assert-True ($hangingRun.Text -match 'LOGONPROBE BATCH 1460: time-out: LogonUser hangt') 'de time-out staat erbij'

        # Een proef die niet kan (Add-Type geblokkeerd): een regel, geen fout, en de rechten staan er toch.
        $blocked = New-World @{ ProbeThrows = $true }
        $blockedRun = Invoke-Capture -Case (New-Case 'probe-geblokkeerd') -World $blocked -Apply -Extra ($lab + @{ Strategy = 'TaskS4U' })
        Assert-Equal 0 $blockedRun.Exit ('de run gaat door: ' + $blockedRun.Text)
        Assert-True ($blockedRun.Lines -contains 'LOGONPROBE rise-sysprep: niet uitgevoerd (RuntimeException: Add-Type is geblokkeerd (nep))') 'de reden staat in de uitvoer'
        Assert-True ($blockedRun.Text -match 'LOGONPROBE rechten \(secedit\): Batch=') 'de rechten staan er toch'
        # Secedit die faalt na de controle van het aanmeldrecht (die slaagde): een regel met de reden.
        $noRights = New-World @{ RightsThrowAfter = 1 }
        $noRightsRun = Invoke-Capture -Case (New-Case 'probe-rechten') -World $noRights -Apply -Extra ($lab + @{ Strategy = 'TaskS4U' })
        Assert-True ($noRightsRun.Text -match 'LOGONPROBE rechten: niet te lezen \(RuntimeException: secedit kapot\)') 'secedit die faalt, staat erbij'

        # Elke strategie met een account doet de proef voor het account dat zij gebruikt; System heeft geen account en doet geen LogonUser.
        $systemWorld = New-World @{ Rights = @{} }
        $systemRun = Invoke-Capture -Case (New-Case 'probe-system') -World $systemWorld -Apply -Extra ($lab + @{ Strategy = 'System' })
        Assert-Equal 0 @($systemWorld.ProbeCalls).Count 'System: geen LogonUser'
        Assert-True ($systemRun.Lines -contains 'LOGONPROBE: geen account (de taak draait als SYSTEM)') 'System: een regel met de reden'
        foreach ($strategy in 'Account', 'AccountXaml', 'TaskS4U', 'StartProcess') {
            $strategyWorld = New-World
            $strategyRun = Invoke-Capture -Case (New-Case ('probe-' + $strategy)) -World $strategyWorld -Apply -Extra ($lab + @{ Strategy = $strategy })
            Assert-Equal 0 $strategyRun.Exit ($strategy + ': ' + $strategyRun.Text)
            Assert-Equal 1 @($strategyWorld.ProbeCalls).Count ($strategy + ': een proef')
            Assert-Equal $fullAccount ([string] $strategyWorld.ProbeCalls[0].UserName) ($strategy + ': voor het tijdelijke account')
        }
        # Een plan en de fase Diagnose doen nooit een proef (zie deel 6), ook de fase Diagnose met -Apply niet.
        $planWorld = New-World
        [void] (Invoke-Capture -Case (New-Case 'probe-plan') -World $planWorld)
        Assert-Equal 0 @($planWorld.ProbeCalls).Count 'een plan doet geen LogonUser'
        $diagnoseWorld = New-World
        [void] (Invoke-DiagnoseRun (New-Case 'probe-diagnose') $diagnoseWorld 6 -Apply)
        Assert-Equal 0 @($diagnoseWorld.ProbeCalls).Count 'de fase Diagnose doet geen LogonUser, ook niet met -Apply'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: de strategieen die alleen voor het laboratorium zijn, weigeren zonder -Lab; het laboratorium weigert elke strategie zonder -Apply of zonder -WeggegooideVm; een strategie buiten de fase Capture bestaat niet' -Action {
        foreach ($strategy in 'AccountXaml', 'System', 'TaskBuiltinAdmin', 'StartProcessBuiltinAdmin') {
            $case = New-Case ('productie-' + $strategy)
            $world = New-World
            $before = Get-Tree $case.Directory
            $run = Invoke-Capture -Case $case -World $world -Apply -Extra @{ Strategy = $strategy }
            Assert-Failure $run 'strategy-needs-lab' ('de strategie ' + $strategy + ' in productie (zonder -Lab)') $strategy
            Assert-TreeUnchanged $before $case.Directory ('productie ' + $strategy)
            Assert-Equal 0 @($world.Calls).Count ('productie ' + $strategy + ': niets veranderd')
            Assert-Equal 0 @($run.Lines | Where-Object { $_.StartsWith('CONTROLE') }).Count ('productie ' + $strategy + ': geen controle gedaan')
        }
        foreach ($strategy in 'TaskS4U', 'StartProcess', 'TaskBuiltinAdmin', 'StartProcessBuiltinAdmin') {
            $planWorld = New-World
            $planRun = Invoke-Capture -Case (New-Case ('lab-plan-' + $strategy)) -World $planWorld -Extra @{ Lab = $true; WeggegooideVm = $true; Strategy = $strategy }
            Assert-LabFailure $planRun 'lab-needs-apply' $strategy ('de strategie ' + $strategy + ' zonder -Apply')
            Assert-Equal 0 @($planWorld.Calls).Count ('plan ' + $strategy + ': niets veranderd')
            $vmWorld = New-World
            $vmRun = Invoke-Capture -Case (New-Case ('lab-vm-' + $strategy)) -World $vmWorld -Apply -Extra @{ Lab = $true; Strategy = $strategy }
            Assert-LabFailure $vmRun 'lab-needs-disposable-vm' $strategy ('de strategie ' + $strategy + ' zonder -WeggegooideVm')
            Assert-Equal 0 @($vmWorld.Calls).Count ('zonder -WeggegooideVm ' + $strategy + ': niets veranderd')
        }
        # Zonder -Lab is -Strategy er alleen voor de productieset van de fase Capture: in de fase Mark of Diagnose is het een vergissing.
        foreach ($strategy in 'Account', 'TaskS4U', 'StartProcess') {
            $markCase = New-Case ('mark-strategie-' + $strategy)
            $markWorld = New-World
            $markBefore = Get-Tree $markCase.Directory
            $markRun = Invoke-Capture -Case $markCase -World $markWorld -Apply -Extra @{ Phase = 'Mark'; Strategy = $strategy }
            Assert-MarkFailure $markRun 'strategy-needs-capture-phase' ('de strategie ' + $strategy + ' in de fase Mark')
            Assert-TreeUnchanged $markBefore $markCase.Directory ('Mark ' + $strategy)
            Assert-Equal 0 @($markWorld.Calls).Count ('Mark ' + $strategy + ': niets veranderd')
            $diagnoseWorld = New-World
            $diagnoseRun = Invoke-Capture -Case (New-Case ('diagnose-strategie-' + $strategy)) -World $diagnoseWorld -Extra @{ Phase = 'Diagnose'; Part = 1; Strategy = $strategy }
            Assert-Equal 1 $diagnoseRun.Exit ('Diagnose ' + $strategy + ': afsluitcode 1')
            Assert-Equal 'RISE-DIAGNOSE {"ok":false,"reason":"strategy-needs-capture-phase"}' $diagnoseRun.Last ('Diagnose ' + $strategy + ': de foutregel')
            Assert-Equal 0 @($diagnoseWorld.Calls).Count ('Diagnose ' + $strategy + ': niets veranderd')
        }
    }

    Invoke-ImageTest -Name 'Prepare-Capture: de gewone Capture kent de productieset Account, TaskS4U en StartProcess: een strategie zonder -Lab, met alle controles, het tijdelijke account, dezelfde wachtlus en de strategie in de resultaatregel' -Action {
        $seen = @{}
        $cases = @{}
        foreach ($strategy in 'Account', 'TaskS4U', 'StartProcess') {
            $profilePath = Join-Path (Join-Path 'C:\' 'Users') $accountName
            $case = New-Case ('productie-ok-' + $strategy)
            $cases[$strategy] = $case
            $world = New-World @{ CreatesProfile = ($strategy -eq 'StartProcess'); ProfilePath = $profilePath; RunSeconds = 40; EndSeconds = 10 }
            $run = Invoke-Capture -Case $case -World $world -Apply -Extra @{ Strategy = $strategy }
            Assert-Equal 0 $run.Exit ($strategy + ': ' + $run.Text)
            Assert-Equal ('RISE-CAPTURE {"ok":true,"state":"' + $targetState + '","strategy":"' + $strategy + '"}') $run.Last ($strategy + ': de resultaatregel noemt de strategie en niet het laboratorium')
            Assert-Equal ('RISE capture-voorbereiding (UITVOEREN, strategie ' + $strategy + ')') $run.Lines[0] ($strategy + ': de eerste regel')
            Assert-True ($run.Text -notmatch 'LAB:|capture-laboratorium') ($strategy + ': geen laboratorium')
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $case.Root 'state\build-vm.marker'))) ($strategy + ': de markering is weg (als laatste voor sysprep start)')
            Assert-True (Test-Path -LiteralPath (Join-Path $case.Root 'state\lockdown.json')) ($strategy + ': lockdown.json blijft')
            Assert-True ($run.Text -match ('OK: na het opruimen is ImageState nog ' + $targetState + ', markering weg, state en logs schoon')) ($strategy + ': de eindcontrole van de productie')
            Assert-True ($null -eq $world.Account) ($strategy + ': het account is weg')
            Assert-True ($null -eq $world.Profile) ($strategy + ': het profiel is weg')
            Assert-Equal 1 @($world.CreatePasswords).Count ($strategy + ': een tijdelijk account met een eigen wachtwoord')
            Assert-StrongPassword ([string] $world.CreatePasswords[0]) ($strategy + ': het wachtwoord')
            Assert-NoSecret $run $world $case $strategy
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $case.Windows 'Temp\rise-capture-status.log'))) ($strategy + ': het statusbestand gaat weg bij een succes')
            Assert-Equal 0 @($run.Lines | Where-Object { $_.StartsWith('LOGONPROBE') }).Count ($strategy + ': de LOGONPROBE hoort bij het laboratorium en bij een mislukking, niet bij een succes')
            Assert-Equal 0 @($world.ProbeCalls).Count ($strategy + ': geen LogonUser-proef bij een succes')
            Assert-True ((Get-OutputBytes $run) -lt 3500) ($strategy + ': de uitvoer is korter dan 3500 bytes')
            $seen[$strategy] = $world
        }
        # Account en TaskS4U: een taak; het logontype volgt de strategie. StartProcess: geen taak en geen Add-Type bij een succes buiten de controle native-hulpklasse.
        Assert-Equal 'Password' ([string] $seen['Account'].RegisterLogonTypes[0]) 'Account: logontype Password'
        Assert-Equal 'S4U' ([string] $seen['TaskS4U'].RegisterLogonTypes[0]) 'TaskS4U: logontype S4U'
        Assert-True ($seen['TaskS4U'].RegisterPasswords[0] -ceq $seen['TaskS4U'].CreatePasswords[0]) 'TaskS4U: het wachtwoord gaat bij het registreren mee'
        Assert-Equal 0 $seen['Account'].NativePrepared 'Account: de native hulpklasse wordt niet gecompileerd'
        Assert-Equal 0 $seen['TaskS4U'].NativePrepared 'TaskS4U: de native hulpklasse wordt niet gecompileerd'
        $process = $seen['StartProcess']
        Assert-Equal 1 $process.NativePrepared 'StartProcess: de native hulpklasse is een keer vooraf gecompileerd (de controle native-hulpklasse)'
        Assert-Equal 0 @(Get-Calls $process 'RegisterTask*').Count 'StartProcess: geen taak'
        Assert-Equal 0 @(Get-Calls $process 'StartTask*').Count 'StartProcess: geen taak gestart'
        $expected = @('StopService wuauserv', 'StopService usosvc', 'SetRegistryValue AutoDownload=2', 'ResetWinHttpProxy', 'CreateAccount rise-sysprep', 'RemoveMarker', ('StartProcessAs ' + $fullAccount), 'CloseStartedProcess', 'RemoveAccount rise-sysprep')
        Assert-Equal ($expected -join ',') (@($process.Calls | Where-Object { $_ -notlike 'RemoveProfile*' }) -join ',') 'StartProcess: de volgorde: voorbereiden, account, de markering weg als laatste voor het proces start, proces, alles van het proces sluiten (UnloadUserProfile) voor het account weg gaat'
        Assert-Equal '/oobe /generalize /quiet /quit' $process.Started.Arguments 'StartProcess: dezelfde argumenten'
        Assert-Equal (Join-Path $cases['StartProcess'].Windows 'System32\Sysprep') $process.Started.WorkingDirectory 'StartProcess: de werkmap is de Sysprep-map'
        Assert-True $process.StartedClosed 'StartProcess: het proces, het token en het geladen profiel zijn gesloten'
        Assert-True ($process.StartPasswords[0] -ceq $process.CreatePasswords[0]) 'StartProcess: met het wachtwoord van het account'

        # Alle productiecontroles blijven, voor elke strategie van de productieset. Een geslaagde run is te lang voor de grens van Run Command en wordt in het midden ingekort,
        # dus de controles staan in een run die bij de controles stopt: hier op het aanmeldrecht, de een-na-laatste controle (die voor StartProcess ook geldt).
        foreach ($strategy in 'Account', 'TaskS4U', 'StartProcess') {
            $checksWorld = New-World @{ Rights = @{ SeBatchLogonRight = @('*S-1-5-32-559') } }
            $checksRun = Invoke-Capture -Case (New-Case ('productie-controles-' + $strategy)) -World $checksWorld -Apply -Extra @{ Strategy = $strategy }
            Assert-Failure $checksRun 'batch-logon-right-missing' ($strategy + ': het aanmeldrecht ontbreekt') $strategy
            Assert-Equal 0 @($checksWorld.Calls).Count ($strategy + ': de controles wijzigen niets')
            foreach ($check in 'proces-64-bit', 'beheerder', 'lockdown-klaar', 'bouw-markering', 'rise-state-leeg', 'rise-logs-leeg', 'rise-tijdelijke-bestanden', 'eerste-start-taak', 'bouwmap-weg', 'geen-herstart-nodig', 'geen-openstaande-servicing', 'geen-extensies', 'bitlocker-ontsleuteld', 'dvd-driver-aan', 'vm-agent-aanwezig', 'image-state-klaar', 'geen-rise-resten', 'sysprep') {
                Assert-True ($checksRun.Text -match ('CONTROLE ' + $check + ': OK')) ($strategy + ': de productiecontrole ' + $check + ' staat erin en slaagt')
            }
            Assert-True ($checksRun.Text -match 'CONTROLE aanmeldrecht-batchtaak: FOUT batch-logon-right-missing') ($strategy + ': de controle op het aanmeldrecht geldt ook (en faalt hier)')
            Assert-True ($checksRun.Text -match 'OK: de VM draait al 3600 seconden') ($strategy + ': het script wacht tot de VM 120 seconden draait (het laboratorium slaat dat over)')
            if ($strategy -eq 'StartProcess') { Assert-True ($checksRun.Text -match 'CONTROLE native-hulpklasse: OK') 'StartProcess: ook de controle native-hulpklasse' }
            else { Assert-True ($checksRun.Text -notmatch 'native-hulpklasse') ($strategy + ': geen controle native-hulpklasse') }
        }
        # Elke productiecontrole die faalt, stopt de gewone Capture met een strategie zonder iets te wijzigen: de markering blijft, er is geen account en er start niets.
        foreach ($case in @(
                @{ Name = 'markering ontbreekt'; Reason = 'build-marker-missing'; Prepare = { param($c) Remove-Item -LiteralPath (Join-Path $c.Root 'state\build-vm.marker') } },
                @{ Name = 'lockdown niet klaar'; Reason = 'lockdown-state-missing'; Prepare = { param($c) Remove-Item -LiteralPath (Join-Path $c.Root 'state\lockdown.json') } },
                @{ Name = 'bouwmap staat er nog'; Reason = 'staging-present'; Prepare = { param($c) New-Item -ItemType Directory -Path $c.Staging | Out-Null } })) {
            $stopCase = New-Case ('productie-stopt-' + ($case.Reason))
            & $case.Prepare $stopCase
            $stopWorld = New-World
            $stopRun = Invoke-Capture -Case $stopCase -World $stopWorld -Apply -Extra @{ Strategy = 'StartProcess' }
            Assert-Failure $stopRun $case.Reason ('StartProcess: ' + $case.Name) 'StartProcess'
            Assert-Equal 0 @($stopWorld.Calls).Count ('StartProcess: ' + $case.Name + ': niets gewijzigd')
        }

        # De opruimvolgorde zoals op een kale Azure-VM gemeten (control-run): eerst het proces en het geladen profiel sluiten (UnloadUserProfile), dan het profiel verwijderen
        # (hoogstens drie pogingen) en dan het account. Een profiel dat blijft staan is ook bij StartProcess een waarschuwing en geen mislukking.
        $accountSid = 'S-1-5-21-1111111111-2222222222-3333333333-1001'
        foreach ($failures in 0, 2) {
            $tries = $failures + 1
            $orderWorld = New-World @{ CreatesProfile = $true; ProfilePath = (Join-Path (Join-Path 'C:\' 'Users') $accountName); ProfileRemoveFailures = $failures }
            $orderRun = Invoke-Capture -Case (New-Case ('productie-opruimen-' + $failures)) -World $orderWorld -Apply -Extra @{ Strategy = 'StartProcess' }
            Assert-Equal 0 $orderRun.Exit ('StartProcess met ' + $failures + ' mislukte pogingen: ' + $orderRun.Text)
            $orderCalls = @($orderWorld.Calls | Where-Object { $_ -like 'StartProcessAs*' -or $_ -eq 'CloseStartedProcess' -or $_ -like 'RemoveProfile*' -or $_ -like 'RemoveAccount*' })
            $expectedOrder = @(('StartProcessAs ' + $fullAccount), 'CloseStartedProcess') + @(1..$tries | ForEach-Object { 'RemoveProfile ' + $accountSid }) + @('RemoveAccount rise-sysprep')
            Assert-Equal ($expectedOrder -join ',') ($orderCalls -join ',') ('StartProcess: het proces sluiten (UnloadUserProfile), dan het profiel verwijderen (poging ' + $tries + '), dan het account')
            Assert-True ($orderRun.Text -match ('OK: profiel van het tijdelijke account verwijderd \(poging ' + $tries + ' van 3\)')) ('de uitvoer zegt: poging ' + $tries + ' van 3')
            Assert-True ($null -eq $orderWorld.Profile -and $null -eq $orderWorld.Account) 'profiel en account zijn weg'
        }
        $staysWorld = New-World @{ CreatesProfile = $true; ProfilePath = (Join-Path (Join-Path 'C:\' 'Users') $accountName); ProfileRemoveFailures = 99 }
        $staysRun = Invoke-Capture -Case (New-Case 'productie-profiel-blijft') -World $staysWorld -Apply -Extra @{ Strategy = 'StartProcess' }
        Assert-Equal 0 $staysRun.Exit ('StartProcess: een profiel dat blijft staan is een waarschuwing: ' + $staysRun.Text)
        Assert-Equal ('RISE-CAPTURE {"ok":true,"state":"' + $targetState + '","strategy":"StartProcess"}') $staysRun.Last 'en de laatste regel is een succes met de strategie'
        Assert-Equal 3 @(Get-Calls $staysWorld 'RemoveProfile S-*').Count 'hoogstens drie pogingen'
        Assert-True ($staysRun.Text -match 'WAARSCHUWING: het profiel van rise-sysprep blijft als losse map in het image staan') 'met de waarschuwing'
        Assert-True ($null -eq $staysWorld.Account) 'het account is toch verwijderd'
        $staysCalls = @($staysWorld.Calls)
        Assert-True ($staysCalls.IndexOf('CloseStartedProcess') -ge 0 -and $staysCalls.IndexOf('CloseStartedProcess') -lt $staysCalls.IndexOf(('RemoveProfile ' + $accountSid)) -and $staysCalls.IndexOf(('RemoveProfile ' + $accountSid)) -lt $staysCalls.IndexOf('RemoveAccount rise-sysprep')) 'de volgorde blijft: sluiten, profiel, account'
    }

    Invoke-ImageTest -Name 'Prepare-Capture: de gewone Capture met StartProcess: elke mislukking geeft een code en de strategie, ruimt het proces, het profiel en het account op, en probeert nooit een tweede strategie' -Action {
        $profilePath = Join-Path (Join-Path 'C:\' 'Users') $accountName

        # De native hulpklasse is niet te compileren: een controle, voor er iets is gewijzigd (de markering staat er nog, er is geen account).
        $nativeCase = New-Case 'productie-native'
        $nativeWorld = New-World @{ NativeThrows = $true }
        $nativeBefore = Get-Tree $nativeCase.Directory
        $nativeRun = Invoke-Capture -Case $nativeCase -World $nativeWorld -Apply -Extra @{ Strategy = 'StartProcess' }
        Assert-Failure $nativeRun 'native-compile-failed' 'Add-Type faalt' 'StartProcess'
        Assert-True ($nativeRun.Text -match 'CONTROLE native-hulpklasse: FOUT native-compile-failed \(zie NATIVEFOUT\)') 'de controle noemt de reden'
        Assert-True ($nativeRun.Text -match 'NATIVEFOUT: InvalidOperationException: de native hulpklasse is niet te compileren met Add-Type: Add-Type is geblokkeerd \(nep\)') 'de volledige tekst staat erin'
        Assert-TreeUnchanged $nativeBefore $nativeCase.Directory 'Add-Type faalt'
        Assert-Equal 0 @($nativeWorld.Calls).Count 'er is niets gewijzigd: geen dienst, account, markering of proces'
        Assert-Equal 1 $nativeWorld.NativePrepared 'een keer geprobeerd'
        # Een plan compileert niets: het zegt alleen dat de controle het met -Apply doet.
        $planWorld = New-World @{ NativeThrows = $true }
        $planRun = Invoke-Capture -Case (New-Case 'productie-native-plan') -World $planWorld -Extra @{ Strategy = 'StartProcess' }
        Assert-Equal 0 $planWorld.NativePrepared 'een plan compileert niet'
        Assert-Equal 'RISE-CAPTURE {"ok":true,"plan":true,"strategy":"StartProcess"}' $planRun.Last 'een plan met StartProcess'
        Assert-True ($planRun.Text -match 'PLAN: zonder taak: sysprep starten als dat account met LogonUser \(BATCH, anders INTERACTIVE\), LoadUserProfile en CreateProcessAsUser met een lege lpDesktop: ') 'het plan noemt het proces'
        Assert-True ($planRun.Text -match 'PLAN: als laatste actie voor het proces start de markering verwijderen \(nu aanwezig\)') 'en de markering'
        Assert-True ($planRun.Text -notmatch 'PLAN: taak RISE Sysprep registreren|XML: ') 'geen taak en geen XML in het plan'
        Assert-Equal 0 @($planWorld.Calls).Count 'het plan wijzigt niets'

        # Het weghalen van de markering faalt: het proces start niet en de markering blijft staan.
        $markerCase = New-Case 'productie-marker'
        $markerWorld = New-World @{ MarkerRemoveFails = $true }
        $markerRun = Invoke-Capture -Case $markerCase -World $markerWorld -Apply -Extra @{ Strategy = 'StartProcess' }
        Assert-Failure $markerRun 'marker-remove-failed' 'de markering kan niet weg' 'StartProcess'
        Assert-Equal 0 @(Get-Calls $markerWorld 'StartProcessAs*').Count 'het proces is niet gestart'
        Assert-True (Test-Path -LiteralPath (Join-Path $markerCase.Root 'state\build-vm.marker')) 'de markering staat er nog'
        Assert-True ($null -eq $markerWorld.Account) 'het account is opgeruimd'

        # LogonUser of CreateProcessAsUser faalt: de volledige tekst met de Win32-foutcode, de LOGONPROBE (alleen bij een mislukking), alles opgeruimd, geen tweede strategie.
        $startCase = New-Case 'productie-start-faalt'
        $startWorld = New-World @{ StartProcessFails = $true }
        $startRun = Invoke-Capture -Case $startCase -World $startWorld -Apply -Extra @{ Strategy = 'StartProcess' }
        Assert-Failure $startRun 'process-start-failed' 'het starten van het proces mislukt' 'StartProcess'
        $errorText = (@($startRun.Lines | Where-Object { $_.StartsWith('STARTFOUT: ') } | ForEach-Object { $_.Substring(11) }) -join '')
        Assert-True ($errorText.Contains('(NativeErrorCode 1385)')) 'de Win32-foutcode staat erin'
        Assert-True ($startRun.Text -match 'LOGONPROBE rise-sysprep: BATCH ja') 'de LOGONPROBE staat er bij een mislukking'
        Assert-Equal 1 @($startWorld.ProbeCalls).Count 'een LogonUser-proef'
        Assert-True ($null -eq $startWorld.Account) 'het account is opgeruimd'
        Assert-Equal 1 @(Get-Calls $startWorld 'CloseStartedProcess').Count 'alles van het proces is gesloten'
        Assert-Equal 0 @(Get-Calls $startWorld 'RegisterTask*').Count 'er is geen tweede strategie geprobeerd (geen taak)'
        Assert-Equal 1 @(Get-Calls $startWorld 'StartProcessAs*').Count 'het proces is een keer gestart'
        Assert-NoSecret $startRun $startWorld $startCase 'StartProcess (start faalt)'

        # Sysprep eindigt met een foutcode: direct sysprep-failed, met de code in hex, de LOGONPROBE bij de resultaatregel.
        $exitWorld = New-World @{ Outcome = 'fail'; RunSeconds = 5; FailResult = 3221225794; CreatesProfile = $true; ProfilePath = $profilePath }
        $exitRun = Invoke-Capture -Case (New-Case 'productie-exit') -World $exitWorld -Apply -Extra @{ Strategy = 'StartProcess' }
        Assert-Failure $exitRun 'sysprep-failed' 'het proces eindigt met een foutcode' 'StartProcess'
        Assert-True ($exitRun.Text -match 'SYSPREP: het gestarte proces is geeindigd met resultaat 0xc0000142 zonder dat ImageState is bereikt') 'de afsluitcode in hex'
        Assert-True ($exitRun.Text -match 'LOGONPROBE rise-sysprep: BATCH ja') 'de LOGONPROBE'
        Assert-True ($null -eq $exitWorld.Account -and $null -eq $exitWorld.Profile) 'account en profiel zijn opgeruimd'
        Assert-True $exitWorld.StartedClosed 'het proces is gesloten voor het account verdween'

        # Het proces draait niet (sysprep-not-started) en het proces dat blijft hangen (sysprep-timeout): met de diagnose, het proces gestopt en alles opgeruimd.
        $invisible = New-World @{ Outcome = 'hang'; StartProcessInvisible = $true }
        $invisibleRun = Invoke-Capture -Case (New-Case 'productie-onzichtbaar') -World $invisible -Apply -Extra @{ Strategy = 'StartProcess' }
        Assert-Failure $invisibleRun 'sysprep-not-started' 'er is geen sysprep-proces' 'StartProcess'
        Assert-True ($invisibleRun.Text -match 'staat het gestarte proces op Running \(resultaat onleesbaar\) zonder sysprep-proces') 'de uitvoer noemt het proces'
        Assert-True ($null -eq $invisible.Account) 'het account is opgeruimd'
        $hang = New-World @{ Outcome = 'hang' }
        $hangRun = Invoke-Capture -Case (New-Case 'productie-hangt') -World $hang -Apply -Extra @{ Strategy = 'StartProcess'; SysprepTimeoutSeconds = 120 }
        Assert-Failure $hangRun 'sysprep-timeout' 'het proces hangt' 'StartProcess'
        Assert-Equal 1 @(Get-Calls $hang 'StopSysprepProcesses*').Count 'het proces dat nog draait, is gestopt voor het account verdwijnt (zoals Remove-TempAccount de taak stopt)'
        Assert-True ($hangRun.Text -match 'het gestarte sysprep-proces draaide nog en is gestopt met taskkill /F /T' -and $hangRun.Text -notmatch 'LAB: het gestarte sysprep-proces') 'de uitvoer meldt het, zonder LAB: in de gewone Capture'
        Assert-True ($null -eq $hang.Account) 'het account is opgeruimd'
        Assert-Equal 0 @(Get-Calls $hang 'RegisterTask*').Count 'ook na een time-out komt er geen tweede strategie'

        # Sysprep draait nog na ImageState: alles blijft staan (de VM mag niet worden vastgelegd) en de waarschuwing noemt het proces.
        $still = New-World @{ Outcome = 'still-running'; RunSeconds = 5 }
        $stillRun = Invoke-Capture -Case (New-Case 'productie-blijft-draaien') -World $still -Apply -Extra @{ Strategy = 'StartProcess' }
        Assert-Failure $stillRun 'sysprep-still-running' 'sysprep draait nog' 'StartProcess'
        Assert-True ($stillRun.Text -match 'WAARSCHUWING: het gestarte sysprep-proces en het account rise-sysprep blijven staan; leg deze VM niet vast') 'de waarschuwing'
        Assert-True ($null -ne $still.Account) 'het account blijft staan'
        Assert-Equal 0 @(Get-Calls $still 'CloseStartedProcess').Count 'het proces wordt niet gesloten'
        Assert-Equal 0 @($still.ProbeCalls).Count 'bij sysprep-still-running geen aanmelding (het script blijft eraf)'
    }
}
finally {
    Remove-TestWorkspace -Path $workspace
}

Write-TestSummary
