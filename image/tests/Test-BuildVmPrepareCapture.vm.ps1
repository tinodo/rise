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
        StopSysprepStops = $true
        StopSysprepCode = 0
        StatusLines = (New-Object System.Collections.ArrayList)
        Removed = (New-Object System.Collections.ArrayList)
        WrittenFiles = @{}
        EventCalls = (New-Object System.Collections.ArrayList)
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
        [void] $w.RegisterPasswords.Add($Password)
        [void] $w.RegisterLogonTypes.Add($LogonType)
        if ($w.RegisterFails) { throw 'registreren mislukt' }
        if (-not $w.RegisterIgnored) { $w.Tasks[$Name] = 'Ready'; $w.TaskResults[$Name] = 267011 }
        $w.Registered[$Name] = $Xml
    }.GetNewClosure()
    $p['StartTask'] = {
        param($Name)
        [void] $w.Calls.Add('StartTask ' + $Name)
        if ($w.StartFails) { throw 'starten mislukt' }
        if ($w.StartIgnored) { return }
        $w.Tasks[$Name] = 'Running'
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
        if ($w.RightsThrow) { throw 'secedit kapot' }
        return $w.Rights
    }.GetNewClosure()
    $p['ResetWinHttpProxy'] = {
        [void] $w.Calls.Add('ResetWinHttpProxy')
        if ($w.WinHttpFails) { throw 'netsh mislukt' }
    }.GetNewClosure()
    $p['GetAccount'] = {
        param($Name)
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
        return , $paths.ToArray()
    }.GetNewClosure()
    $p['Sleep'] = {
        param($Seconds)
        $w.Sleeps = $w.Sleeps + 1
        $w.Now = $w.Now.AddSeconds([double] $Seconds)
        $name = 'RISE Sysprep'
        if ($w.Outcome -ne 'hang' -and $w.Tasks.ContainsKey($name) -and $w.Tasks[$name] -eq 'Running') {
            $w.RunLeft = $w.RunLeft - $Seconds
            if ($w.Outcome -eq 'fail') {
                if ($w.RunLeft -le 0) {
                    $w.Tasks[$name] = 'Ready'
                    $w.TaskResults[$name] = 1
                    $directory = Join-Path $c.Windows 'System32\Sysprep\Panther'
                    [void] [System.IO.Directory]::CreateDirectory($directory)
                    [System.IO.File]::WriteAllText((Join-Path $directory 'setuperr.log'), (@($w.SetupErr) -join "`r`n"))
                    [System.IO.File]::WriteAllText((Join-Path $directory 'setupact.log'), (@($w.SetupAct) -join "`r`n"))
                }
            }
            else {
                if ($w.RunLeft -le 0) { $w.ImageState = $targetImageState }
                if ($w.Outcome -ne 'still-running' -and $w.RunLeft -le (-1 * $w.EndSeconds)) {
                    $w.Tasks[$name] = 'Ready'
                    $w.TaskResults[$name] = $w.FinalResult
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
    param($Run, [string] $Reason, [string] $Message)
    Assert-Equal 1 $Run.Exit ($Message + ': afsluitcode 1')
    Assert-Equal ('RISE-CAPTURE {"ok":false,"reason":"' + $Reason + '"}') $Run.Last ($Message + ': de foutregel is de laatste regel')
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

try {
    Invoke-ImageTest -Name 'Prepare-Capture: geen dynamische code, geen herstart, geen SYSTEM; sysprep met /oobe /generalize /quiet /quit; het wachtwoord gaat nergens heen behalve naar de providers' -Action {
        $text = [IO.File]::ReadAllText($captureScript)
        $codeLines = @(($text -split "`n") | Where-Object { $_.TrimStart() -notlike '#*' })
        $code = $codeLines -join "`n"
        Assert-True ($code -notmatch '(?i)\bAdd-Type\b|Reflection\.Emit|DefineDynamic|Invoke-Expression|\biex\b|\baz\s') 'geen dynamische code en geen az'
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
            Assert-True ($line -match 'New-RandomPassword|Secrets\.Add|\$P\[''CreateAccount''\]|\$P\[''RegisterTask''\]|\$tempSecret = \$null') ('het wachtwoord komt alleen bij de generator, de lijst met geheimen en de twee providers: ' + $line.Trim())
        }
        foreach ($provider in 'IsElevated', 'Is64BitProcess', 'GetService', 'StopService', 'ProcessRunning', 'GetTask', 'RegisterTask', 'StartTask', 'StopTask', 'UnregisterTask', 'RegistryKeyExists',
            'GetRegistryValue', 'GetRegistrySubKeyNames', 'GetRegistryValueNames', 'SetRegistryValue', 'RemoveRegistryValue', 'GetImageState', 'GetEncryptedVolumes', 'GetUserRights', 'ResetWinHttpProxy', 'GetAccount', 'CreateAccount', 'RemoveAccount',
            'GetProfile', 'RemoveProfile', 'GetRiseAccounts', 'GetRiseProfileLeftovers', 'GetSysprepCommand', 'MarkerExists', 'WriteMarker', 'RemoveMarker', 'GetBootTime', 'Sleep', 'Now',
            'AppendStatusLine', 'RemoveFile', 'WriteTextFile', 'GetProcesses', 'GetProcessOwner', 'GetThreadStates', 'GetLogonSessions', 'GetEvents', 'FindEventLog', 'GetTaskInfos', 'StopSysprepProcesses') {
            Assert-True ($text -match ("\`$p\['" + $provider + "'\]")) "provider $provider bestaat"
        }
    }

    Invoke-ImageTest -Name 'Prepare-Capture: een plan wijzigt niets, telt wat het zou wissen en toont de taak als geldige XML voor het tijdelijke account' -Action {
        $case = New-Case 'plan'
        $world = New-World
        $before = Get-Tree $case.Directory
        $run = Invoke-Capture -Case $case -World $world
        Assert-Equal 0 $run.Exit 'afsluitcode 0'
        Assert-Equal 'RISE-CAPTURE {"ok":true,"plan":true}' $run.Last 'de laatste regel van een plan'
        Assert-TreeUnchanged $before $case.Directory 'plan'
        Assert-Equal 0 @($world.Calls).Count 'niets veranderd: geen dienst, register, proxy, account of taak'
        Assert-True ($run.Text -match 'RISE capture-voorbereiding \(PLAN\)') 'het is een plan'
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
        Assert-Equal 'RISE-CAPTURE {"ok":false,"reason":"lockdown-state-missing","plan":true}' $plan.Last 'het plan meldt wat er niet klopt'

        $several = New-Case 'plan-meer'
        Remove-Item -LiteralPath (Join-Path $several.Root 'state\lockdown.json')
        $severalWorld = New-World @{ CbsRebootPending = $true; TiWorker = $true }
        $severalPlan = Invoke-Capture -Case $several -World $severalWorld
        Assert-Equal 0 $severalPlan.Exit 'meer fouten in een plan: afsluitcode 0'
        Assert-Equal 'RISE-CAPTURE {"ok":false,"reason":"lockdown-state-missing","plan":true}' $severalPlan.Last 'de eerste reden staat in de resultaatregel'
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
        Assert-Equal 'RISE-CAPTURE {"ok":true,"plan":true}' $fallbackPlan.Last 'een plan met S4U'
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
        Assert-Equal ('RISE-CAPTURE {"ok":true,"state":"' + $targetState + '"}') $run.Last 'de laatste regel: ImageState is bereikt'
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
        Assert-Equal 'RISE-CAPTURE {"ok":false,"reason":"reboot-pending","plan":true}' $plan.Last 'het plan meldt de herstart'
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
        Assert-Equal ('RISE-CAPTURE {"ok":true,"state":"' + $targetState + '"}') $run.Last 'sysprep is klaar'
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
        $world = New-World @{ Outcome = 'hang'; SetupErr = @('Error SYSPRP hangt') }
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
        Assert-Equal ('RISE-CAPTURE {"ok":true,"state":"' + $targetState + '"}') $run.Last 'de laatste regel is een succes'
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
        Assert-Equal ('RISE-CAPTURE {"ok":true,"state":"' + $targetState + '"}') $run.Last 'een succes'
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
        Assert-True ($run.Last -match '^RISE-CAPTURE \{"ok":false,"reason":"[a-z0-9-]{1,48}"\}$') 'de laatste regel is een foutregel'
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
}
finally {
    Remove-TestWorkspace -Path $workspace
}

Write-TestSummary
