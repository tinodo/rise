Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Meet de lagen van het lokale groepsbeleid voor gebruikers (map GroupPolicyUsers). RISE zet het
# beleid voor studenten in de laag Niet-beheerders (S-1-5-32-545). De runner heeft alleen een
# beheerder. Daarom bewijst de laag Beheerders (S-1-5-32-544) het mechanisme, moet de laag
# Niet-beheerders een beheerder met rust laten en meet een tijdelijke gewone gebruiker, aangemeld
# via Remote Desktop op dezelfde machine, de laag voor studenten. Er wordt alleen de testsleutel
# HKCU\Software\Policies\RiseLiveTest gezet, nooit een echte instelling van RISE.
Import-Module (Join-Path (Get-ImageRoot) 'payload\scripts\lib\RisePolicy.psm1') -Force

$testKey = 'Software\Policies\RiseLiveTest'
# Een testsleutel buiten Policies: Office zet zijn waarden voor studenten ook buiten Policies.
$outsideKey = 'Software\RiseLiveTestOutside'
# Een testsleutel onder het oude beleidspad van Windows: de beperkingen van de shell (Taakbeheer,
# Uitvoeren, registertools) staan onder Software\Microsoft\Windows\CurrentVersion\Policies.
$legacyKey = 'Software\Microsoft\Windows\CurrentVersion\Policies\RiseLiveTest'
$layerRoot = Join-Path $env:SystemRoot 'System32\GroupPolicyUsers'
$adminSid = 'S-1-5-32-544'
$usersSid = 'S-1-5-32-545'
# De Registry-extensie en de beheerextensie voor de gebruiker (MS-GPREG, Standards Assignments).
$gptText = "[General]`r`ngPCUserExtensionNames=[{35378EAC-683F-11D2-A89A-00C04FBBCFA2}{D02B1F73-3407-48AE-BA88-E8213C6761F1}]`r`nVersion=65536`r`n"
$studentName = 'risestudent'
$terminalPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
$clientPath = 'HKCU:\Software\Microsoft\Terminal Server Client'
$rdpTarget = '127.0.0.1'
$rdpCredential = 'TERMSRV/' + $rdpTarget
$script:UserPolicyWorks = $true
$script:GptNeeded = $false

function Write-Measurement {
    param([string] $Text)
    ('METING: ' + $Text) | Out-Host
}

function Save-FileState {
    param([string] $Path)
    $state = @{ Path = $Path; Existed = $false; Bytes = $null; Attributes = $null }
    if (Test-Path -LiteralPath $Path) {
        $state.Existed = $true
        $state.Bytes = [System.IO.File]::ReadAllBytes($Path)
        $state.Attributes = (Get-Item -LiteralPath $Path -Force).Attributes
    }
    return $state
}

function Restore-FileState {
    param($State)
    $path = $State.Path
    if (Test-Path -LiteralPath $path) {
        (Get-Item -LiteralPath $path -Force).Attributes = 'Normal'
        Remove-Item -LiteralPath $path -Force
    }
    if ($State.Existed) {
        [System.IO.File]::WriteAllBytes($path, $State.Bytes)
        (Get-Item -LiteralPath $path -Force).Attributes = $State.Attributes
    }
}

function Get-LayerPath {
    param([string] $Sid)
    $root = Join-Path $layerRoot $Sid
    $user = Join-Path $root 'User'
    return @{ Sid = $Sid; Root = $root; User = $user; Pol = (Join-Path $user 'Registry.pol'); Gpt = (Join-Path $root 'gpt.ini') }
}

function Save-LayerState {
    param([string] $Sid)
    $path = Get-LayerPath -Sid $Sid
    return @{
        Path = $path
        ParentExisted = (Test-Path -LiteralPath $layerRoot)
        RootExisted = (Test-Path -LiteralPath $path.Root)
        UserExisted = (Test-Path -LiteralPath $path.User)
        Pol = (Save-FileState -Path $path.Pol)
        Gpt = (Save-FileState -Path $path.Gpt)
    }
}

function Restore-LayerState {
    param($State)
    Restore-FileState -State $State.Pol
    Restore-FileState -State $State.Gpt
    if (-not $State.UserExisted -and (Test-Path -LiteralPath $State.Path.User)) { Remove-Item -LiteralPath $State.Path.User -Recurse -Force }
    if (-not $State.RootExisted -and (Test-Path -LiteralPath $State.Path.Root)) { Remove-Item -LiteralPath $State.Path.Root -Recurse -Force }
    if (-not $State.ParentExisted -and (Test-Path -LiteralPath $layerRoot) -and @(Get-ChildItem -LiteralPath $layerRoot -Force).Count -eq 0) {
        Remove-Item -LiteralPath $layerRoot -Force
    }
}

function Invoke-UserGpUpdate {
    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(& (Join-Path $env:SystemRoot 'System32\gpupdate.exe') /target:user /force /wait:120 2>&1 |
                ForEach-Object { $_.ToString().Trim() } | Where-Object { $_ })
        $exitCode = [int] $global:LASTEXITCODE
    }
    finally { $ErrorActionPreference = $previous }
    foreach ($line in $output) { ('gpupdate: ' + $line) | Out-Host }
    ('gpupdate: exitcode ' + $exitCode) | Out-Host
    return [pscustomobject]@{ ExitCode = $exitCode; Output = $output }
}

function New-LayerSetting {
    param([string] $Key, [string] $Name, [string] $Type, $Value)
    return [pscustomobject]@{ scope = 'nonadmin'; key = $Key; name = $Name; type = $Type; value = $Value }
}

function Get-LayerSettings {
    return @(
        (New-LayerSetting $testKey 'LayerString' 'String' 'RISE laag'),
        (New-LayerSetting $testKey 'LayerDword' 'DWord' 4321),
        (New-LayerSetting ($testKey + '\LayerList') '1' 'String' 'https://.a.example.nl'),
        (New-LayerSetting ($testKey + '\LayerList') '2' 'String' 'https://.b.example.nl'),
        (New-LayerSetting $outsideKey 'LayerOutside' 'DWord' 77),
        (New-LayerSetting $legacyKey 'LayerLegacy' 'DWord' 88)
    )
}

# Het Registry.pol van de laag wordt met de functie van RISE gemaakt (scope nonadmin) en met
# Merge-RiseRegistryPol achter een bestaand Registry.pol van de laag gezet. Elke aanroep begint
# weer bij het bestaande bestand.
function Write-LayerPolicy {
    param($Path, $Settings, $State)
    Restore-FileState -State $State.Pol
    $block = Join-Path ([System.IO.Path]::GetTempPath()) 'rise-live-layer.pol'
    try {
        $written = ConvertTo-RiseRegistryPol -Settings $Settings -Scope nonadmin -Path $block
        $null = Merge-RiseRegistryPol -Path $Path.Pol -Source $block
        return $written
    }
    finally { if (Test-Path -LiteralPath $block) { Remove-Item -LiteralPath $block -Force } }
}

function Get-RegistryText {
    param($Root, [string] $KeyPath, [string] $Name)
    $key = $Root.OpenSubKey($KeyPath)
    if ($null -eq $key) { return $null }
    try {
        if (@($key.GetValueNames()) -notcontains $Name) { return $null }
        $raw = $key.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        if ([string] $key.GetValueKind($Name) -ceq 'DWord') {
            return [string] [System.BitConverter]::ToUInt32([System.BitConverter]::GetBytes([int] $raw), 0)
        }
        return [string] $raw
    }
    finally { $key.Close() }
}

# Met -Sid leest de functie de waarden van een andere gebruiker in HKEY_USERS (een aangemelde student).
function Get-LayerProblem {
    param($Settings, [string] $Sid)
    $problems = New-Object System.Collections.Generic.List[string]
    foreach ($setting in $Settings) {
        if ($Sid) { $actual = Get-RegistryText -Root ([Microsoft.Win32.Registry]::Users) -KeyPath ($Sid + '\' + $setting.key) -Name $setting.name }
        else { $actual = Get-RegistryText -Root ([Microsoft.Win32.Registry]::CurrentUser) -KeyPath $setting.key -Name $setting.name }
        if ($null -eq $actual) { $problems.Add('ontbreekt: ' + $setting.key + '\' + $setting.name) }
        elseif ($actual -cne [string] $setting.value) { $problems.Add('andere waarde: ' + $setting.key + '\' + $setting.name + ' = ' + $actual) }
    }
    return $problems.ToArray()
}

function Remove-UserKey {
    $root = [Microsoft.Win32.Registry]::CurrentUser
    foreach ($path in @($testKey, $outsideKey, $legacyKey)) {
        $probe = $root.OpenSubKey($path)
        if ($null -ne $probe) {
            $probe.Close()
            $root.DeleteSubKeyTree($path)
        }
    }
}

function Write-EventDiagnostics {
    param([string] $LogName, [string] $Pattern, [int] $Minutes = 15, [int] $Max = 20, [int] $Length = 300)
    ('DIAGNOSE: gebeurtenissen in ' + $LogName) | Out-Host
    try {
        $events = @(Get-WinEvent -FilterHashtable @{ LogName = $LogName; StartTime = (Get-Date).AddMinutes(-$Minutes) } -ErrorAction Stop)
        if ($Pattern) { $events = @($events | Where-Object { $_.Message -match $Pattern }) }
        foreach ($event in ($events | Select-Object -First $Max)) {
            $message = ($event.Message -replace '\s+', ' ')
            if ($message.Length -gt $Length) { $message = $message.Substring(0, $Length) }
            ('DIAGNOSE: {0} id={1} {2}' -f $event.TimeCreated.ToString('HH:mm:ss'), $event.Id, $message) | Out-Host
        }
        if ($events.Count -eq 0) { 'DIAGNOSE: geen gebeurtenissen' | Out-Host }
    }
    catch { ('DIAGNOSE: geen gebeurtenissen gelezen: ' + $_.Exception.Message) | Out-Host }
}

function Write-LiveDiagnostics {
    Write-EventDiagnostics -LogName 'Microsoft-Windows-GroupPolicy/Operational' -Minutes 10 -Max 30 -Length 200
}

function Invoke-NativeLines {
    param([string] $FileName, [string[]] $Arguments)
    $path = Join-Path $env:SystemRoot ('System32\' + $FileName)
    if (-not (Test-Path -LiteralPath $path)) { return @('(' + $FileName + ' bestaat niet op deze machine)') }
    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        return @(& $path @Arguments 2>&1 | ForEach-Object { $_.ToString().TrimEnd() } | Where-Object { $_ })
    }
    finally { $ErrorActionPreference = $previous }
}

function New-StudentAccount {
    $plain = [guid]::NewGuid().ToString('N') + 'aA1!'
    $secure = ConvertTo-SecureString $plain -AsPlainText -Force
    New-LocalUser -Name $studentName -Password $secure -AccountNeverExpires -PasswordNeverExpires -UserMayNotChangePassword | Out-Null
    Add-LocalGroupMember -Group 'Users' -Member $studentName
    return New-Object System.Management.Automation.PSCredential(($env:COMPUTERNAME + '\' + $studentName), $secure)
}

function Remove-StudentAccount {
    if ($null -ne (Get-LocalUser -Name $studentName -ErrorAction SilentlyContinue)) { Remove-LocalUser -Name $studentName -ErrorAction SilentlyContinue }
    foreach ($profile in @(Get-CimInstance -ClassName Win32_UserProfile -ErrorAction SilentlyContinue | Where-Object { $_.LocalPath -like ('*\' + $studentName + '*') })) {
        try { Remove-CimInstance -InputObject $profile -ErrorAction Stop } catch { ('opruimen: profiel niet verwijderd: ' + $_.Exception.Message) | Out-Host }
    }
}

function Get-StudentSessionId {
    $found = @(Get-Process -IncludeUserName -ErrorAction SilentlyContinue | Where-Object { $_.UserName -like ('*\' + $studentName) })
    if ($found.Count -eq 0) { return $null }
    return [int] $found[0].SessionId
}

# Een gewone gebruiker kan alleen in een eigen sessie worden gemeten: gpupdate voor een proces met
# andere gegevens in de sessie van de beheerder geeft 'User Policy Update Failed'. De aanmelding
# loopt daarom via Remote Desktop naar dezelfde machine (127.0.0.1) met een tijdelijk account. De
# functie zet Remote Desktop aan, meldt de student aan en geeft het resultaat terug. Ze gooit nooit
# een fout: de reden staat in Reason. Stop-StudentLogon zet alles terug.
function Start-StudentLogon {
    $logon = @{
        Credential = $null; Sid = $null; SessionId = $null; Reason = $null; Mstsc = $null
        Deny = $null; StartMode = $null; Override = $null; CmdKey = $false
    }
    try {
        $logon.Credential = New-StudentAccount
        Add-LocalGroupMember -SID 'S-1-5-32-555' -Member $studentName
        $logon.Sid = (Get-LocalUser -Name $studentName).SID.Value

        $logon.Deny = Get-ItemPropertyValue -Path $terminalPath -Name 'fDenyTSConnections' -ErrorAction SilentlyContinue
        $nla = Get-ItemPropertyValue -Path ($terminalPath + '\WinStations\RDP-Tcp') -Name 'UserAuthentication' -ErrorAction SilentlyContinue
        $service = Get-CimInstance -ClassName Win32_Service -Filter "Name='TermService'"
        $logon.StartMode = $service.StartMode
        Write-Measurement ("Remote Desktop op de runner: fDenyTSConnections={0}; UserAuthentication={1}; TermService is {2} ({3}); sessie van deze test: {4}" -f $logon.Deny, $nla, $service.State, $service.StartMode, (Get-Process -Id $PID).SessionId)
        Invoke-NativeLines -FileName 'quser.exe' -Arguments @() | ForEach-Object { ('METING: quser: ' + $_) | Out-Host }

        Set-ItemProperty -Path $terminalPath -Name 'fDenyTSConnections' -Value 0 -Type DWord
        if ($service.StartMode -eq 'Disabled') { Set-Service -Name 'TermService' -StartupType Manual }
        if ($service.State -ne 'Running') { Start-Service -Name 'TermService' }
        $listening = $false
        $end = (Get-Date).AddSeconds(30)
        while (-not $listening -and (Get-Date) -lt $end) {
            $listening = @(Get-NetTCPConnection -LocalPort 3389 -State Listen -ErrorAction SilentlyContinue).Count -gt 0
            if (-not $listening) { Start-Sleep -Seconds 2 }
        }
        Write-Measurement ('poort 3389 luistert: ' + $listening)

        $logon.Override = Get-ItemPropertyValue -Path $clientPath -Name 'AuthenticationLevelOverride' -ErrorAction SilentlyContinue
        if (-not (Test-Path -LiteralPath $clientPath)) { New-Item -Path $clientPath -Force | Out-Null }
        Set-ItemProperty -Path $clientPath -Name 'AuthenticationLevelOverride' -Value 0 -Type DWord
        $logon.CmdKey = $true
        $saved = Invoke-NativeLines -FileName 'cmdkey.exe' -Arguments @(
            ('/generic:' + $rdpCredential),
            ('/user:' + $logon.Credential.UserName),
            ('/pass:' + $logon.Credential.GetNetworkCredential().Password))
        foreach ($line in $saved) { ('METING: cmdkey: ' + $line) | Out-Host }

        $logon.Mstsc = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\mstsc.exe') -ArgumentList @(('/v:' + $rdpTarget)) -PassThru
        $end = (Get-Date).AddSeconds(150)
        while ($null -eq $logon.SessionId -and $null -eq $logon.Reason -and (Get-Date) -lt $end) {
            $logon.SessionId = Get-StudentSessionId
            if ($null -ne $logon.SessionId) { break }
            if ($logon.Mstsc.HasExited) { $logon.Reason = ('mstsc is gestopt met exitcode ' + $logon.Mstsc.ExitCode) }
            else { Start-Sleep -Seconds 3 }
        }
        if ($null -eq $logon.SessionId -and $null -eq $logon.Reason) { $logon.Reason = 'na 150 seconden is er geen sessie van de student' }
    }
    catch { $logon.Reason = 'fout bij het voorbereiden: ' + $_.Exception.Message }
    return $logon
}

function Invoke-AsStudent {
    param($Credential, [string] $FileName, [string[]] $Arguments)
    $directory = Join-Path $env:ProgramData 'RiseLiveTest'
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
    $out = Join-Path $directory 'student-out.txt'
    $err = Join-Path $directory 'student-err.txt'
    try {
        $process = Start-Process -FilePath (Join-Path $env:SystemRoot ('System32\' + $FileName)) -ArgumentList $Arguments `
            -Credential $Credential -LoadUserProfile -WorkingDirectory $env:SystemRoot `
            -RedirectStandardOutput $out -RedirectStandardError $err -Wait -PassThru -WindowStyle Hidden
        $lines = @(@(Get-Content -LiteralPath $out -ErrorAction SilentlyContinue) + @(Get-Content -LiteralPath $err -ErrorAction SilentlyContinue))
        $text = @($lines | Where-Object { $_ -and $_.Trim() } | ForEach-Object { $_.Trim() })
        return [pscustomobject]@{ ExitCode = [int] $process.ExitCode; Text = ($text -join ' | ') }
    }
    catch { return [pscustomobject]@{ ExitCode = -1; Text = ('niet gestart: ' + $_.Exception.Message) } }
    finally { Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue }
}

function Write-RegistryAcl {
    param([string] $Sid, [string] $RelativePath)
    $key = $null
    try {
        $key = [Microsoft.Win32.Registry]::Users.OpenSubKey(($Sid + '\' + $RelativePath), [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadSubTree, [System.Security.AccessControl.RegistryRights]::ReadPermissions)
        if ($null -eq $key) { Write-Measurement ('ACL: de sleutel van de student bestaat niet: ' + $RelativePath); return }
        $sections = [System.Security.AccessControl.AccessControlSections]::Access -bor [System.Security.AccessControl.AccessControlSections]::Owner
        $security = $key.GetAccessControl($sections)
        Write-Measurement ('ACL van HKCU van de student, sleutel {0}: eigenaar {1}' -f $RelativePath, $security.GetOwner([System.Security.Principal.NTAccount]))
        foreach ($rule in $security.GetAccessRules($true, $true, [System.Security.Principal.NTAccount])) {
            Write-Measurement ('ACL: {0} {1} {2} (geerfd: {3})' -f $rule.IdentityReference, $rule.AccessControlType, $rule.RegistryRights, $rule.IsInherited)
        }
    }
    catch { Write-Measurement ('ACL van ' + $RelativePath + ' niet te lezen: ' + $_.Exception.Message) }
    finally { if ($null -ne $key) { $key.Close() } }
}

function Write-RdpDiagnostics {
    param($Logon)
    if ($null -ne $Logon.Mstsc) {
        $Logon.Mstsc.Refresh()
        if ($Logon.Mstsc.HasExited) { ('DIAGNOSE: mstsc is gestopt met exitcode {0}' -f $Logon.Mstsc.ExitCode) | Out-Host }
        else { ("DIAGNOSE: mstsc draait; venstertitel '{0}'" -f $Logon.Mstsc.MainWindowTitle) | Out-Host }
    }
    foreach ($line in (Invoke-NativeLines -FileName 'quser.exe' -Arguments @())) { ('DIAGNOSE: quser: ' + $line) | Out-Host }
    foreach ($connection in @(Get-NetTCPConnection -LocalPort 3389 -ErrorAction SilentlyContinue)) {
        ('DIAGNOSE: poort 3389: {0} {1}:{2} -> {3}:{4}' -f $connection.State, $connection.LocalAddress, $connection.LocalPort, $connection.RemoteAddress, $connection.RemotePort) | Out-Host
    }
    Write-EventDiagnostics -LogName 'Microsoft-Windows-TerminalServices-RemoteConnectionManager/Operational'
    Write-EventDiagnostics -LogName 'Microsoft-Windows-TerminalServices-LocalSessionManager/Operational'
    Write-EventDiagnostics -LogName 'Security' -Pattern $studentName -Max 8 -Length 700
    Write-LiveDiagnostics
}

function Stop-StudentLogon {
    param($Logon)
    $session = Get-StudentSessionId
    if ($null -ne $session) {
        $null = Invoke-NativeLines -FileName 'logoff.exe' -Arguments @([string] $session)
        $end = (Get-Date).AddSeconds(60)
        while ($null -ne (Get-StudentSessionId) -and (Get-Date) -lt $end) { Start-Sleep -Seconds 2 }
    }
    if ($null -ne $Logon.Mstsc) {
        try { if (-not $Logon.Mstsc.HasExited) { Stop-Process -Id $Logon.Mstsc.Id -Force } } catch { ('opruimen: mstsc niet gestopt: ' + $_.Exception.Message) | Out-Host }
    }
    if ($Logon.CmdKey) {
        $null = Invoke-NativeLines -FileName 'cmdkey.exe' -Arguments @(('/delete:' + $rdpCredential))
        if ($null -eq $Logon.Override) { Remove-ItemProperty -Path $clientPath -Name 'AuthenticationLevelOverride' -ErrorAction SilentlyContinue }
        else { Set-ItemProperty -Path $clientPath -Name 'AuthenticationLevelOverride' -Value $Logon.Override -Type DWord }
    }
    if ($null -ne $Logon.Deny) { Set-ItemProperty -Path $terminalPath -Name 'fDenyTSConnections' -Value $Logon.Deny -Type DWord }
    if ($Logon.StartMode -eq 'Disabled') { Set-Service -Name 'TermService' -StartupType Disabled }
    Remove-StudentAccount
}

$adminLayer = Get-LayerPath -Sid $adminSid
$usersLayer = Get-LayerPath -Sid $usersSid
$adminState = Save-LayerState -Sid $adminSid
$usersState = Save-LayerState -Sid $usersSid
Write-Measurement ("start: GroupPolicyUsers bestond {0}; laag Beheerders bestond {1}; laag Niet-beheerders bestond {2}" -f $adminState.ParentExisted, $adminState.RootExisted, $usersState.RootExisted)
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$isAdmin = (New-Object Security.Principal.WindowsPrincipal($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Write-Measurement ("start: de gebruiker is {0}; is lid van Beheerders: {1}" -f $identity.Name, $isAdmin)

try {
    Invoke-ImageTest -Name 'Live: de laag Beheerders van het lokale beleid (S-1-5-32-544) geeft een beheerder het beleid van RISE' -Action {
        Assert-True ($null -eq [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($testKey)) 'de testsleutel bestaat nog niet'
        Assert-True ($null -eq [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($outsideKey)) 'de testsleutel buiten Policies bestaat nog niet'
        Assert-True ($null -eq [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($legacyKey)) 'de testsleutel onder CurrentVersion\Policies bestaat nog niet'
        $settings = @(Get-LayerSettings)
        $written = Write-LayerPolicy -Path $adminLayer -Settings $settings -State $adminState
        Write-Measurement ("Registry.pol van de laag: {0} regels, {1} bytes" -f $written.Entries, $written.Bytes)
        $first = Invoke-UserGpUpdate
        if ($first.ExitCode -ne 0) {
            $script:UserPolicyWorks = $false
            Write-Measurement 'gpupdate voor de gebruiker mislukt op de runner: de lagen zijn hier niet te meten'
            Write-LiveDiagnostics
            return
        }
        $problems = @(Get-LayerProblem -Settings $settings)
        Write-Measurement ("laag Beheerders zonder gpt.ini: {0} van {1} waarden kloppen" -f ($settings.Count - $problems.Count), $settings.Count)
        if ($problems.Count -gt 0) {
            $script:GptNeeded = $true
            [System.IO.File]::WriteAllText($adminLayer.Gpt, $gptText, [System.Text.Encoding]::ASCII)
            $second = Invoke-UserGpUpdate
            Assert-Equal 0 $second.ExitCode 'gpupdate met gpt.ini'
            $problems = @(Get-LayerProblem -Settings $settings)
            Write-Measurement ("laag Beheerders met gpt.ini: {0} van {1} waarden kloppen" -f ($settings.Count - $problems.Count), $settings.Count)
        }
        else {
            Write-Measurement 'voor de laag is geen gpt.ini nodig'
        }
        if ($problems.Count -gt 0) {
            foreach ($problem in $problems) { ('MISMATCH: ' + $problem) | Out-Host }
            Write-LiveDiagnostics
            throw "$($problems.Count) verschillen in HKCU na de laag Beheerders."
        }
    }

    Invoke-ImageTest -Name 'Live: zonder de laag ruimt de engine de waarden voor de gebruiker op' -Action {
        if (-not $script:UserPolicyWorks) { Write-Measurement 'overgeslagen: gpupdate voor de gebruiker werkt niet op de runner'; return }
        Restore-LayerState -State $adminState
        $result = Invoke-UserGpUpdate
        Assert-Equal 0 $result.ExitCode 'gpupdate zonder de laag'
        $all = @(Get-LayerSettings)
        $groups = @(
            @{ Label = 'onder Policies'; Items = @($all | Where-Object { $_.key -like 'Software\Policies\*' }) },
            @{ Label = 'onder CurrentVersion\Policies'; Items = @($all | Where-Object { $_.key -like 'Software\Microsoft\Windows\CurrentVersion\Policies\*' }) },
            @{ Label = 'buiten Policies'; Items = @($all | Where-Object { $_.key -like 'Software\RiseLiveTestOutside*' }) }
        )
        $summary = foreach ($group in $groups) {
            $left = $group.Items.Count - @(Get-LayerProblem -Settings $group.Items).Count
            '{0} van {1} waarden {2}' -f $left, $group.Items.Count, $group.Label
        }
        Write-Measurement ('zonder de laag Beheerders blijven staan: ' + ($summary -join '; '))
        Remove-UserKey
    }

    Invoke-ImageTest -Name 'Live: de laag Niet-beheerders (S-1-5-32-545) laat een beheerder met rust' -Action {
        if (-not $script:UserPolicyWorks) { Write-Measurement 'overgeslagen: gpupdate voor de gebruiker werkt niet op de runner'; return }
        $settings = @(Get-LayerSettings)
        $null = Write-LayerPolicy -Path $usersLayer -Settings $settings -State $usersState
        if ($script:GptNeeded) { [System.IO.File]::WriteAllText($usersLayer.Gpt, $gptText, [System.Text.Encoding]::ASCII) }
        $result = Invoke-UserGpUpdate
        Assert-Equal 0 $result.ExitCode 'gpupdate met de laag Niet-beheerders'
        $problems = @(Get-LayerProblem -Settings $settings)
        $applied = $settings.Count - $problems.Count
        Write-Measurement ("laag Niet-beheerders op een beheerder: {0} van {1} waarden staan in HKCU (verwacht 0)" -f $applied, $settings.Count)
        Assert-Equal 0 $applied 'de laag Niet-beheerders raakt een beheerder niet aan'
    }

    Invoke-ImageTest -Name 'Live: de laag Niet-beheerders geeft een echte student het beleid (aanmelding via Remote Desktop op dezelfde machine, meting)' -Action {
        if (-not $script:UserPolicyWorks) { Write-Measurement 'overgeslagen: gpupdate voor de gebruiker werkt niet op de runner'; return }
        $settings = @(Get-LayerSettings)
        $null = Write-LayerPolicy -Path $usersLayer -Settings $settings -State $usersState
        [System.IO.File]::WriteAllText($usersLayer.Gpt, $gptText, [System.Text.Encoding]::ASCII)
        $logon = Start-StudentLogon
        try {
            if ($null -eq $logon.SessionId) {
                Write-Measurement ('de aanmelding van een student is niet te meten op de runner: ' + $logon.Reason)
                Write-RdpDiagnostics -Logon $logon
                return
            }
            Write-Measurement ('de student is aangemeld in sessie {0}' -f $logon.SessionId)
            $problems = @(Get-LayerProblem -Settings $settings -Sid $logon.Sid)
            $end = (Get-Date).AddSeconds(120)
            while ($problems.Count -gt 0 -and (Get-Date) -lt $end) {
                Start-Sleep -Seconds 3
                $problems = @(Get-LayerProblem -Settings $settings -Sid $logon.Sid)
            }
            Write-Measurement ("laag Niet-beheerders op een student bij het aanmelden: {0} van {1} waarden kloppen" -f ($settings.Count - $problems.Count), $settings.Count)
            Write-RegistryAcl -Sid $logon.Sid -RelativePath $testKey
            Write-RegistryAcl -Sid $logon.Sid -RelativePath 'Software\Policies'
            Write-RegistryAcl -Sid $logon.Sid -RelativePath 'Software\Microsoft\Windows\CurrentVersion\Policies'
            Write-RegistryAcl -Sid $logon.Sid -RelativePath $legacyKey
            # Meting: kan de student zijn eigen waarden wijzigen? Een proces met zijn gegevens past het register
            # van zijn lopende sessie aan (zijn hive is geladen).
            $attempts = @(
                @{ Label = 'een waarde buiten Policies'; Path = $outsideKey; Name = 'LayerOutside' },
                @{ Label = 'een waarde onder Policies'; Path = $testKey; Name = 'LayerDword' },
                @{ Label = 'een waarde onder CurrentVersion\Policies'; Path = $legacyKey; Name = 'LayerLegacy' }
            )
            foreach ($attempt in $attempts) {
                $change = Invoke-AsStudent -Credential $logon.Credential -FileName 'reg.exe' -Arguments @('add', ('HKCU\' + $attempt.Path), '/v', $attempt.Name, '/t', 'REG_DWORD', '/d', '1', '/f')
                $after = Get-RegistryText -Root ([Microsoft.Win32.Registry]::Users) -KeyPath ($logon.Sid + '\' + $attempt.Path) -Name $attempt.Name
                Write-Measurement ("de student wijzigt {0}: reg.exe exitcode {1} ({2}); de waarde is daarna {3}" -f $attempt.Label, $change.ExitCode, $change.Text, $after)
            }
            if ($problems.Count -gt 0) {
                foreach ($problem in $problems) { ('MISMATCH: ' + $problem) | Out-Host }
                Write-RdpDiagnostics -Logon $logon
                throw "$($problems.Count) verschillen in HKEY_USERS van de student na de laag Niet-beheerders."
            }
        }
        finally { Stop-StudentLogon -Logon $logon }
    }
}
finally {
    Restore-LayerState -State $adminState
    Restore-LayerState -State $usersState
    try { $null = Invoke-UserGpUpdate } catch { ('opruimen: gpupdate mislukt: ' + $_.Exception.Message) | Out-Host }
    Remove-UserKey
    Remove-StudentAccount
}

Invoke-ImageTest -Name 'Live: na het opruimen staan de lagen zoals ze waren en zijn de testsleutel en het tijdelijke account weg' -Action {
    Assert-True ($null -eq [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($testKey)) 'de testsleutel is weg'
    Assert-True ($null -eq [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($outsideKey)) 'de testsleutel buiten Policies is weg'
    Assert-True ($null -eq [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($legacyKey)) 'de testsleutel onder CurrentVersion\Policies is weg'
    Assert-True ($null -eq (Get-LocalUser -Name $studentName -ErrorAction SilentlyContinue)) 'het tijdelijke account is weg'
    foreach ($layer in @($adminState, $usersState)) {
        foreach ($file in @($layer.Pol, $layer.Gpt)) {
            Assert-Equal $file.Existed (Test-Path -LiteralPath $file.Path) "bestaat $($file.Path) zoals voor de test"
            if ($file.Existed) {
                Assert-Equal ([System.BitConverter]::ToString($file.Bytes)) ([System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($file.Path))) "inhoud van $($file.Path)"
            }
        }
        Assert-Equal $layer.RootExisted (Test-Path -LiteralPath $layer.Path.Root) "de map van de laag $($layer.Path.Sid)"
    }
}

Write-TestSummary
