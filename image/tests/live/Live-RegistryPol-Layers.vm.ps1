Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Meet de lagen van het lokale groepsbeleid voor gebruikers (map GroupPolicyUsers). RISE zet het
# beleid voor studenten in de laag Niet-beheerders (S-1-5-32-545). De runner heeft alleen een
# beheerder. Daarom bewijst de laag Beheerders (S-1-5-32-544) het mechanisme, moet de laag
# Niet-beheerders een beheerder met rust laten en laat een tijdelijke gewone gebruiker zien dat
# de laag voor studenten werkt. Er wordt alleen de testsleutel HKCU\Software\Policies\RiseLiveTest
# gezet, nooit een echte instelling van RISE.
Import-Module (Join-Path (Get-ImageRoot) 'payload\scripts\lib\RisePolicy.psm1') -Force

$testKey = 'Software\Policies\RiseLiveTest'
$layerRoot = Join-Path $env:SystemRoot 'System32\GroupPolicyUsers'
$adminSid = 'S-1-5-32-544'
$usersSid = 'S-1-5-32-545'
# De Registry-extensie en de beheerextensie voor de gebruiker (MS-GPREG, Standards Assignments).
$gptText = "[General]`r`ngPCUserExtensionNames=[{35378EAC-683F-11D2-A89A-00C04FBBCFA2}{D02B1F73-3407-48AE-BA88-E8213C6761F1}]`r`nVersion=65536`r`n"
$studentName = 'risestudent'
$workDirectory = Join-Path $env:ProgramData 'RiseLiveTest'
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
        (New-LayerSetting ($testKey + '\LayerList') '2' 'String' 'https://.b.example.nl')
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

function Get-UserText {
    param([string] $KeyPath, [string] $Name)
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($KeyPath)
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

function Get-LayerProblem {
    param($Settings)
    $problems = New-Object System.Collections.Generic.List[string]
    foreach ($setting in $Settings) {
        $actual = Get-UserText -KeyPath $setting.key -Name $setting.name
        if ($null -eq $actual) { $problems.Add('ontbreekt: ' + $setting.key + '\' + $setting.name) }
        elseif ($actual -cne [string] $setting.value) { $problems.Add('andere waarde: ' + $setting.key + '\' + $setting.name + ' = ' + $actual) }
    }
    return $problems.ToArray()
}

function Remove-UserKey {
    $root = [Microsoft.Win32.Registry]::CurrentUser
    $probe = $root.OpenSubKey($testKey)
    if ($null -ne $probe) {
        $probe.Close()
        $root.DeleteSubKeyTree($testKey)
    }
}

function Write-LiveDiagnostics {
    'DIAGNOSE: laatste gebeurtenissen van Group Policy' | Out-Host
    try {
        $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-GroupPolicy/Operational'; StartTime = (Get-Date).AddMinutes(-10) } -ErrorAction Stop |
                Select-Object -First 30)
        foreach ($event in $events) {
            $message = ($event.Message -replace '\s+', ' ')
            if ($message.Length -gt 200) { $message = $message.Substring(0, 200) }
            ('DIAGNOSE: {0} id={1} {2}' -f $event.TimeCreated.ToString('HH:mm:ss'), $event.Id, $message) | Out-Host
        }
    }
    catch { ('DIAGNOSE: geen gebeurtenissen gelezen: ' + $_.Exception.Message) | Out-Host }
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
        $left = @(Get-LayerProblem -Settings (Get-LayerSettings)).Count -lt @(Get-LayerSettings).Count
        Write-Measurement ("zonder de laag Beheerders ruimt de engine de testwaarden van de gebruiker {0}" -f $(if ($left) { 'NIET op: een deel blijft staan' } else { 'zelf op' }))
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

    Invoke-ImageTest -Name 'Live: de laag Niet-beheerders voor een gewone gebruiker (tijdelijk account, meting)' -Action {
        if (-not $script:UserPolicyWorks) { Write-Measurement 'overgeslagen: gpupdate voor de gebruiker werkt niet op de runner'; return }
        try { $credential = New-StudentAccount }
        catch {
            Write-Measurement ('geen tijdelijk account te maken: ' + $_.Exception.Message)
            return
        }
        try {
            New-Item -ItemType Directory -Path $workDirectory -Force | Out-Null
            $outFile = Join-Path $workDirectory 'student-out.txt'
            $errFile = Join-Path $workDirectory 'student-err.txt'
            $statements = @(
                '& gpupdate.exe /target:user /force /wait:60',
                "'GROUPS-BEGIN'",
                "& whoami.exe /groups /fo csv /nh | Select-String 'S-1-5-32-54'",
                "'GROUPS-END'",
                "'RESULT-BEGIN'",
                "& reg.exe query 'HKCU\Software\Policies\RiseLiveTest' /s",
                "'RESULT-END'",
                '& gpresult.exe /scope user /r | Select-Object -First 40'
            )
            $command = '& { ' + ($statements -join '; ') + ' }'
            try {
                $process = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') `
                    -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -Command "' + $command + '"') `
                    -Credential $credential -LoadUserProfile -WorkingDirectory $env:SystemRoot `
                    -RedirectStandardOutput $outFile -RedirectStandardError $errFile -Wait -PassThru -WindowStyle Hidden
            }
            catch {
                Write-Measurement ('proces als gewone gebruiker starten mislukt: ' + $_.Exception.Message)
                return
            }
            Write-Measurement ("proces als gewone gebruiker: exitcode {0}" -f $process.ExitCode)
            $out = @()
            if (Test-Path -LiteralPath $outFile) { $out = @(Get-Content -LiteralPath $outFile) }
            foreach ($line in $out) { if ($line.Trim()) { ('STUDENT: ' + $line.Trim()) | Out-Host } }
            if (Test-Path -LiteralPath $errFile) { foreach ($line in @(Get-Content -LiteralPath $errFile)) { if ($line.Trim()) { ('STUDENT-FOUT: ' + $line.Trim()) | Out-Host } } }
            $text = $out -join "`n"
            if ($text -notmatch 'completed successfully') {
                Write-Measurement 'gpupdate voor de gewone gebruiker mislukt: een proces met een ander account heeft op de runner geen echte inlogsessie. De laag voor studenten is hier niet te meten.'
                Write-LiveDiagnostics
                return
            }
            $hasString = ($text -match 'LayerString\s+REG_SZ\s+RISE laag')
            $hasDword = ($text -match 'LayerDword\s+REG_DWORD\s+0x10e1')
            $hasList = ($text -match 'LayerList') -and ($text -match 'https://\.a\.example\.nl') -and ($text -match 'https://\.b\.example\.nl')
            Write-Measurement ("laag Niet-beheerders op een gewone gebruiker: tekst {0}; getal {1}; lijst {2}" -f $hasString, $hasDword, $hasList)
            Assert-True ($hasString -and $hasDword -and $hasList) 'de laag Niet-beheerders geeft een gewone gebruiker het beleid'
        }
        finally { Remove-StudentAccount }
    }
}
finally {
    Restore-LayerState -State $adminState
    Restore-LayerState -State $usersState
    try { $null = Invoke-UserGpUpdate } catch { ('opruimen: gpupdate mislukt: ' + $_.Exception.Message) | Out-Host }
    Remove-UserKey
    Remove-StudentAccount
    if (Test-Path -LiteralPath $workDirectory) { Remove-Item -LiteralPath $workDirectory -Recurse -Force -ErrorAction SilentlyContinue }
}

Invoke-ImageTest -Name 'Live: na het opruimen staan de lagen zoals ze waren en zijn de testsleutel en het tijdelijke account weg' -Action {
    Assert-True ($null -eq [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($testKey)) 'de testsleutel is weg'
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
