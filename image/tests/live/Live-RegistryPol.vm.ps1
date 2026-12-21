Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Meet of de echte Group Policy-engine het Registry.pol van RISE leest. Er wordt alleen de
# testsleutel HKLM\SOFTWARE\Policies\RiseLiveTest gezet, nooit een echte instelling van RISE
# (geen Defender, ASR, AI, zoeken of Edge). Het lokale machinebeleid wordt eerst bewaard en
# komt in finally terug.
Import-Module (Join-Path (Get-ImageRoot) 'payload\scripts\lib\RisePolicy.psm1') -Force

$testKey = 'SOFTWARE\Policies\RiseLiveTest'
$groupPolicyRoot = Join-Path $env:SystemRoot 'System32\GroupPolicy'
$machineDirectory = Join-Path $groupPolicyRoot 'Machine'
$polPath = Join-Path $machineDirectory 'Registry.pol'
$gptPath = Join-Path $groupPolicyRoot 'gpt.ini'
# De Registry-extensie en de beheerextensie voor de computer (MS-GPREG, Standards Assignments).
$gptText = "[General]`r`ngPCMachineExtensionNames=[{35378EAC-683F-11D2-A89A-00C04FBBCFA2}{D02B1F72-3407-48AE-BA88-E8213C6761F1}]`r`nVersion=1`r`n"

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

function Save-LiveState {
    return @{
        RootExisted = (Test-Path -LiteralPath $groupPolicyRoot)
        MachineExisted = (Test-Path -LiteralPath $machineDirectory)
        Pol = (Save-FileState -Path $polPath)
        Gpt = (Save-FileState -Path $gptPath)
    }
}

function Restore-LiveState {
    param($State)
    Restore-FileState -State $State.Pol
    Restore-FileState -State $State.Gpt
    if (-not $State.MachineExisted -and (Test-Path -LiteralPath $machineDirectory)) {
        Remove-Item -LiteralPath $machineDirectory -Recurse -Force
    }
    if (-not $State.RootExisted -and (Test-Path -LiteralPath $groupPolicyRoot)) {
        Remove-Item -LiteralPath $groupPolicyRoot -Recurse -Force
    }
}

function Invoke-GpUpdate {
    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(& (Join-Path $env:SystemRoot 'System32\gpupdate.exe') /target:computer /force /wait:180 2>&1 |
                ForEach-Object { $_.ToString().Trim() } | Where-Object { $_ })
        $exitCode = [int] $global:LASTEXITCODE
    }
    finally { $ErrorActionPreference = $previous }
    foreach ($line in $output) { ('gpupdate: ' + $line) | Out-Host }
    ('gpupdate: exitcode ' + $exitCode) | Out-Host
    return [pscustomobject]@{ ExitCode = $exitCode; Output = $output }
}

function Write-LiveDiagnostics {
    'DIAGNOSE: laatste gebeurtenissen van Group Policy' | Out-Host
    try {
        $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-GroupPolicy/Operational'; StartTime = (Get-Date).AddMinutes(-15) } -ErrorAction Stop |
                Select-Object -First 40)
        foreach ($event in $events) {
            $message = ($event.Message -replace '\s+', ' ')
            if ($message.Length -gt 220) { $message = $message.Substring(0, 220) }
            ('DIAGNOSE: {0} id={1} {2}' -f $event.TimeCreated.ToString('HH:mm:ss'), $event.Id, $message) | Out-Host
        }
    }
    catch { ('DIAGNOSE: geen gebeurtenissen gelezen: ' + $_.Exception.Message) | Out-Host }
    if (Test-Path -LiteralPath $polPath) {
        try {
            $read = @(Read-RiseRegistryPol -Path $polPath)
            ('DIAGNOSE: Registry.pol heeft {0} regels en is {1} bytes' -f $read.Count, (Get-Item -LiteralPath $polPath -Force).Length) | Out-Host
        }
        catch { ('DIAGNOSE: Registry.pol is niet te lezen: ' + $_.Exception.Message) | Out-Host }
    }
    else { 'DIAGNOSE: Registry.pol bestaat niet' | Out-Host }
}

function New-LiveSetting {
    param([string] $Key, [string] $Name, [string] $Type, $Value)
    return [pscustomobject]@{ scope = 'machine'; key = $Key; name = $Name; type = $Type; value = $Value }
}

# De testregels komen na een eventueel bestaand Registry.pol. Dat blijft ongewijzigd, zodat de
# engine tijdens de test niets van het bestaande beleid terugdraait.
function Write-LivePolicy {
    param($Settings)
    if (Test-Path -LiteralPath $polPath) { (Get-Item -LiteralPath $polPath -Force).Attributes = 'Normal' }
    $written = ConvertTo-RiseRegistryPol -Settings $Settings -Scope machine -Path $polPath
    if ($state.Pol.Existed -and $state.Pol.Bytes.Length -gt 8) {
        $ours = [System.IO.File]::ReadAllBytes($polPath)
        $combined = New-Object System.Collections.Generic.List[byte]
        $combined.AddRange([byte[]] $state.Pol.Bytes)
        $combined.AddRange([byte[]] @($ours | Select-Object -Skip 8))
        [System.IO.File]::WriteAllBytes($polPath, $combined.ToArray())
    }
    return $written
}

function Get-FirstRound {
    $accent = [string] [char] 0x00E9
    $euro = [string] [char] 0x20AC
    return @(
        (New-LiveSetting $testKey 'TestString' 'String' 'RISE live test'),
        (New-LiveSetting $testKey 'TestUnicode' 'String' ('caf' + $accent + ' ' + $euro)),
        (New-LiveSetting $testKey 'TestLong' 'String' ('x' * 1000)),
        (New-LiveSetting $testKey 'TestExpand' 'ExpandString' '%SystemRoot%\RiseLiveTest'),
        (New-LiveSetting $testKey 'TestDword' 'DWord' 1234),
        (New-LiveSetting $testKey 'TestDwordMax' 'DWord' 4294967295),
        (New-LiveSetting $testKey 'TestQword' 'QWord' ([uint64]::MaxValue)),
        (New-LiveSetting $testKey 'TestMulti' 'MultiString' @('een', 'twee')),
        (New-LiveSetting $testKey 'TestEmptyMulti' 'MultiString' @()),
        (New-LiveSetting ($testKey + '\TestList') '1' 'String' 'https://.a.example.nl'),
        (New-LiveSetting ($testKey + '\TestList') '2' 'String' 'https://.b.example.nl'),
        (New-LiveSetting ($testKey + '\TestList') '3' 'String' 'https://.c.example.nl'),
        (New-LiveSetting ($testKey + '\Sub Key') 'Update{00000000-0000-0000-0000-000000000000}' 'DWord' 0)
    )
}

function Get-SecondRound {
    $settings = New-Object System.Collections.Generic.List[object]
    foreach ($setting in (Get-FirstRound)) {
        if ($setting.name -ceq 'TestLong') { continue }
        if ($setting.key -ceq ($testKey + '\TestList') -and $setting.name -ceq '3') { continue }
        if ($setting.name -ceq 'TestDword') { $setting = New-LiveSetting $setting.key $setting.name $setting.type 5678 }
        $settings.Add($setting)
    }
    $settings.Add((New-LiveSetting $testKey 'TestNew' 'String' 'nieuw in de tweede ronde'))
    return $settings.ToArray()
}

function Format-ExpectedText {
    param($Setting)
    switch ($Setting.type) {
        'MultiString' { return '[' + (@($Setting.value) -join '|') + ']' }
        'DWord' { return [string] $Setting.value }
        'QWord' { return [string] $Setting.value }
        default { return [string] $Setting.value }
    }
}

function Get-LiveValue {
    param([string] $KeyPath, [string] $Name)
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($KeyPath)
    if ($null -eq $key) { return $null }
    try {
        if (@($key.GetValueNames()) -notcontains $Name) { return $null }
        $kind = [string] $key.GetValueKind($Name)
        $raw = $key.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        switch ($kind) {
            'DWord' { $text = [string] [System.BitConverter]::ToUInt32([System.BitConverter]::GetBytes([int] $raw), 0) }
            'QWord' { $text = [string] [System.BitConverter]::ToUInt64([System.BitConverter]::GetBytes([int64] $raw), 0) }
            'MultiString' { $text = '[' + (@($raw) -join '|') + ']' }
            default { $text = [string] $raw }
        }
        return [pscustomobject]@{ Kind = $kind; Text = $text }
    }
    finally { $key.Close() }
}

function Get-LiveDump {
    param([string] $KeyPath)
    $lines = New-Object System.Collections.Generic.List[string]
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($KeyPath)
    if ($null -eq $key) { return @('(de sleutel bestaat niet)') }
    try {
        foreach ($name in $key.GetValueNames()) {
            $value = Get-LiveValue -KeyPath $KeyPath -Name $name
            $text = [regex]::Replace($value.Text, '[^\x20-\x7E]', { param($m) '\u{0:X4}' -f [int] [char] $m.Value })
            if ($text.Length -gt 60) { $text = '<' + $text.Length + ' tekens>' }
            $lines.Add(('{0}\{1} = {2} {3}' -f $KeyPath, $name, $value.Kind, $text))
        }
        foreach ($subKey in $key.GetSubKeyNames()) {
            foreach ($line in @(Get-LiveDump -KeyPath ($KeyPath + '\' + $subKey))) { $lines.Add($line) }
        }
    }
    finally { $key.Close() }
    return $lines.ToArray()
}

function Test-LiveSettings {
    param($Settings)
    $problems = New-Object System.Collections.Generic.List[string]
    foreach ($setting in $Settings) {
        $actual = Get-LiveValue -KeyPath $setting.key -Name $setting.name
        $where = $setting.key + '\' + $setting.name
        if ($null -eq $actual) { $problems.Add("ontbreekt: $where"); continue }
        if ($actual.Kind -cne $setting.type) {
            $problems.Add("$where heeft type $($actual.Kind), verwacht $($setting.type)")
            continue
        }
        $expected = Format-ExpectedText -Setting $setting
        if ($actual.Text -cne $expected) {
            $shown = $actual.Text
            if ($shown.Length -gt 60) { $shown = '<' + $shown.Length + ' tekens>' }
            $problems.Add("$where heeft een andere waarde ($shown)")
        }
    }
    return $problems.ToArray()
}

function Assert-LiveSettings {
    param($Settings, [string] $Message)
    $problems = @(Test-LiveSettings -Settings $Settings)
    if ($problems.Count -gt 0) {
        foreach ($problem in $problems) { ('MISMATCH: ' + $problem) | Out-Host }
        foreach ($line in @(Get-LiveDump -KeyPath $testKey)) { ('DUMP: ' + $line) | Out-Host }
        Write-LiveDiagnostics
        throw "${Message}: $($problems.Count) verschillen in het register."
    }
}

function Remove-LiveKey {
    $root = [Microsoft.Win32.Registry]::LocalMachine
    $probe = $root.OpenSubKey($testKey)
    if ($null -ne $probe) {
        $probe.Close()
        $root.DeleteSubKeyTree($testKey)
    }
}

$state = Save-LiveState
Write-Measurement ("start: GroupPolicy bestond {0}; Registry.pol bestond {1}; gpt.ini bestond {2}" -f $state.RootExisted, $state.Pol.Existed, $state.Gpt.Existed)
Write-Measurement ("start: de service gpsvc is {0}" -f (@(Get-Service -Name 'gpsvc' -ErrorAction SilentlyContinue | ForEach-Object { [string] $_.Status }) -join ','))

try {
    Invoke-ImageTest -Name 'Live: de Group Policy-engine leest het Registry.pol van RISE (alle typen, een genummerde lijst en een lege lijst)' -Action {
        Assert-True ([Environment]::Is64BitProcess) 'het proces is 64 bits: System32 is de echte map'
        Assert-True ($null -eq [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($testKey)) 'de testsleutel bestaat nog niet'
        $settings = @(Get-FirstRound)
        $written = Write-LivePolicy -Settings $settings
        Write-Measurement ("Registry.pol van RISE: {0} regels, {1} bytes" -f $written.Entries, $written.Bytes)

        if (-not $state.Gpt.Existed) {
            $first = Invoke-GpUpdate
            Assert-Equal 0 $first.ExitCode 'gpupdate zonder gpt.ini'
            $problems = @(Test-LiveSettings -Settings $settings)
            Write-Measurement ("Registry.pol zonder gpt.ini: {0} van {1} waarden kloppen" -f ($settings.Count - $problems.Count), $settings.Count)
            [System.IO.File]::WriteAllText($gptPath, $gptText, [System.Text.Encoding]::ASCII)
            if ($problems.Count -gt 0) {
                $second = Invoke-GpUpdate
                Assert-Equal 0 $second.ExitCode 'gpupdate met gpt.ini'
                $problems = @(Test-LiveSettings -Settings $settings)
                Write-Measurement ("Registry.pol met gpt.ini: {0} van {1} waarden kloppen" -f ($settings.Count - $problems.Count), $settings.Count)
            }
            else {
                Write-Measurement 'gpt.ini is niet nodig: de engine leest Registry.pol ook zonder'
            }
        }
        else {
            Write-Measurement 'gpt.ini bestond al en wordt niet aangepast'
            $only = Invoke-GpUpdate
            Assert-Equal 0 $only.ExitCode 'gpupdate'
        }
        foreach ($line in @(Get-LiveDump -KeyPath $testKey)) { ('DUMP: ' + $line) | Out-Host }
        Assert-LiveSettings -Settings $settings -Message 'na de eerste toepassing'
    }

    Invoke-ImageTest -Name 'Live: een tweede toepassing met een andere waarde, een kortere lijst en een weggelaten waarde' -Action {
        $second = @(Get-SecondRound)
        $null = Write-LivePolicy -Settings $second
        $result = Invoke-GpUpdate
        Assert-Equal 0 $result.ExitCode 'gpupdate na de tweede ronde'
        Assert-LiveSettings -Settings $second -Message 'na de tweede toepassing'
        foreach ($line in @(Get-LiveDump -KeyPath $testKey)) { ('DUMP: ' + $line) | Out-Host }

        $longLeft = $null -ne (Get-LiveValue -KeyPath $testKey -Name 'TestLong')
        $thirdLeft = $null -ne (Get-LiveValue -KeyPath ($testKey + '\TestList') -Name '3')
        Write-Measurement ("tweede toepassing met een kortere lijst: de oude lijstregel 3 {0}" -f $(if ($thirdLeft) { 'BLIJFT STAAN' } else { 'is verwijderd' }))
        Write-Measurement ("tweede toepassing zonder TestLong: de oude waarde {0}" -f $(if ($longLeft) { 'BLIJFT STAAN' } else { 'is verwijderd' }))
    }

    Invoke-ImageTest -Name 'Live: zonder het beleid is gpupdate nog steeds in orde' -Action {
        Restore-LiveState -State $state
        $result = Invoke-GpUpdate
        Assert-Equal 0 $result.ExitCode 'gpupdate zonder beleid'
        $left = @(Get-LiveDump -KeyPath $testKey)
        Write-Measurement ("zonder het beleid ruimt de engine de testwaarden {0}" -f $(if ($left.Count -eq 1 -and $left[0] -like '(de sleutel*') { 'zelf op' } else { 'NIET op: ' + $left.Count + ' regels blijven staan' }))
    }
}
finally {
    Restore-LiveState -State $state
    try { $null = Invoke-GpUpdate } catch { ('opruimen: gpupdate mislukt: ' + $_.Exception.Message) | Out-Host }
    Remove-LiveKey
}

Invoke-ImageTest -Name 'Live: na het opruimen staat het lokale beleid weer zoals het was en is de testsleutel weg' -Action {
    Assert-True ($null -eq [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($testKey)) 'de testsleutel is weg'
    foreach ($file in @($state.Pol, $state.Gpt)) {
        $exists = Test-Path -LiteralPath $file.Path
        Assert-Equal $file.Existed $exists "bestaat $($file.Path) zoals voor de test"
        if ($file.Existed) {
            $now = [System.IO.File]::ReadAllBytes($file.Path)
            Assert-Equal ([System.BitConverter]::ToString($file.Bytes)) ([System.BitConverter]::ToString($now)) "inhoud van $($file.Path)"
        }
    }
    Assert-Equal $state.RootExisted (Test-Path -LiteralPath $groupPolicyRoot) 'de map GroupPolicy'
}

Write-TestSummary
