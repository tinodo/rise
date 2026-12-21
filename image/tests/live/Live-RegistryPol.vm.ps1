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
# Een tweede testsleutel buiten Policies: meet of de engine zulke waarden ook opruimt.
$outsideKey = 'SOFTWARE\RiseLiveTestOutside'
# Een derde testsleutel onder het oude beleidspad van Windows (CurrentVersion\Policies), waar de
# beperkingen van de shell en een deel van de Windows-instellingen van RISE staan.
$legacyKey = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\RiseLiveTest'
$groupPolicyRoot = Join-Path $env:SystemRoot 'System32\GroupPolicy'
$machineDirectory = Join-Path $groupPolicyRoot 'Machine'
$polPath = Join-Path $machineDirectory 'Registry.pol'
$gptPath = Join-Path $groupPolicyRoot 'gpt.ini'
# De Registry-extensie en de beheerextensie voor de computer staan in Update-RiseGptIni.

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

# De testregels komen achter het bestaande Registry.pol van de runner (Merge-RiseRegistryPol,
# de route die ook de eerste start zou nemen). Dat blijft ongewijzigd, zodat de engine tijdens de
# test niets van het bestaande beleid terugdraait. Elke aanroep begint weer bij het bestaande
# bestand. Met -Before komt er eerst een blok met andere regels: zo ziet de engine een conflict
# tussen twee blokken.
function Add-LiveBlock {
    param($Settings)
    $block = Join-Path ([System.IO.Path]::GetTempPath()) 'rise-live-block.pol'
    try {
        $written = ConvertTo-RiseRegistryPol -Settings $Settings -Scope machine -Path $block
        $null = Merge-RiseRegistryPol -Path $polPath -Source $block
        return $written
    }
    finally { if (Test-Path -LiteralPath $block) { Remove-Item -LiteralPath $block -Force } }
}

function Remove-PolicyFile {
    param([string] $Path)
    if (Test-Path -LiteralPath $Path) {
        (Get-Item -LiteralPath $Path -Force).Attributes = 'Normal'
        Remove-Item -LiteralPath $Path -Force
    }
}

# Met -Clean begint de functie niet bij het bestaande Registry.pol van de runner maar bij een
# computer zonder lokaal beleid.
function Write-LivePolicy {
    param($Settings, $Before, [switch] $Clean)
    if ($Clean) { Remove-PolicyFile -Path $polPath }
    else { Restore-FileState -State $state.Pol }
    if ($null -ne $Before) { $null = Add-LiveBlock -Settings $Before }
    return Add-LiveBlock -Settings $Settings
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
        (New-LiveSetting ($testKey + '\Sub Key') 'Update{00000000-0000-0000-0000-000000000000}' 'DWord' 0),
        (New-LiveSetting $outsideKey 'TestOutsideDropped' 'DWord' 11),
        (New-LiveSetting $outsideKey 'TestOutsideKept' 'DWord' 22),
        (New-LiveSetting $legacyKey 'TestLegacyDropped' 'DWord' 33),
        (New-LiveSetting $legacyKey 'TestLegacyKept' 'DWord' 44)
    )
}

function Get-SecondRound {
    $settings = New-Object System.Collections.Generic.List[object]
    foreach ($setting in (Get-FirstRound)) {
        if ($setting.name -ceq 'TestLong') { continue }
        if ($setting.name -ceq 'TestOutsideDropped') { continue }
        if ($setting.name -ceq 'TestLegacyDropped') { continue }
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
        foreach ($line in @(Get-LiveDump -KeyPath $outsideKey)) { ('DUMP: ' + $line) | Out-Host }
        foreach ($line in @(Get-LiveDump -KeyPath $legacyKey)) { ('DUMP: ' + $line) | Out-Host }
        Write-LiveDiagnostics
        throw "${Message}: $($problems.Count) verschillen in het register."
    }
}

function Remove-LiveKey {
    param([string] $Path)
    $root = [Microsoft.Win32.Registry]::LocalMachine
    $probe = $root.OpenSubKey($Path)
    if ($null -ne $probe) {
        $probe.Close()
        $root.DeleteSubKeyTree($Path)
    }
}

function Remove-LiveKeys {
    foreach ($path in @($testKey, $outsideKey, $legacyKey)) { Remove-LiveKey -Path $path }
}

function Get-LiveText {
    param([string] $KeyPath, [string] $Name)
    $value = Get-LiveValue -KeyPath $KeyPath -Name $Name
    if ($null -eq $value) { return '(ontbreekt)' }
    return $value.Text
}

$state = Save-LiveState
Write-Measurement ("start: GroupPolicy bestond {0}; Registry.pol bestond {1}; gpt.ini bestond {2}" -f $state.RootExisted, $state.Pol.Existed, $state.Gpt.Existed)
Write-Measurement ("start: de service gpsvc is {0}" -f (@(Get-Service -Name 'gpsvc' -ErrorAction SilentlyContinue | ForEach-Object { [string] $_.Status }) -join ','))
if ($state.Gpt.Existed) {
    foreach ($line in ([System.Text.Encoding]::ASCII.GetString($state.Gpt.Bytes) -split "\r?\n")) {
        if ($line.Trim()) { Write-Measurement ('gpt.ini van de runner: ' + $line.Trim()) }
    }
}
if ($state.Pol.Existed) {
    try {
        $existing = @(ConvertFrom-RiseRegistryPolBytes -Bytes $state.Pol.Bytes)
        $prefixes = @($existing | ForEach-Object { (($_.key -split '\\') | Select-Object -First 3) -join '\' } | Sort-Object -Unique)
        Write-Measurement ("Registry.pol van de runner: {0} regels, {1} bytes; sleutels: {2}" -f $existing.Count, $state.Pol.Bytes.Length, (($prefixes | Select-Object -First 15) -join ' | '))
    }
    catch { Write-Measurement ('Registry.pol van de runner is niet met onze lezer te lezen: ' + $_.Exception.Message) }
}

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
            $null = Update-RiseGptIni -Path $gptPath -Scope machine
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
            # De route van de eerste start op een computer die al een lokaal beleid heeft (hier van AppLocker).
            $gpt = Update-RiseGptIni -Path $gptPath -Scope machine
            Write-Measurement ("gpt.ini bestond al; Update-RiseGptIni: lijst gewijzigd {0}; versie {1} naar {2}" -f $gpt.ListChanged, $gpt.OldVersion, $gpt.NewVersion)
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
        $outsideLeft = $null -ne (Get-LiveValue -KeyPath $outsideKey -Name 'TestOutsideDropped')
        $legacyLeft = $null -ne (Get-LiveValue -KeyPath $legacyKey -Name 'TestLegacyDropped')
        Write-Measurement ("tweede toepassing met een kortere lijst: de oude lijstregel 3 {0}" -f $(if ($thirdLeft) { 'BLIJFT STAAN' } else { 'is verwijderd' }))
        Write-Measurement ("tweede toepassing zonder TestLong: de oude waarde {0}" -f $(if ($longLeft) { 'BLIJFT STAAN' } else { 'is verwijderd' }))
        Write-Measurement ("tweede toepassing zonder TestOutsideDropped (sleutel buiten Policies): de oude waarde {0}" -f $(if ($outsideLeft) { 'BLIJFT STAAN' } else { 'is verwijderd' }))
        Write-Measurement ("tweede toepassing zonder TestLegacyDropped (sleutel onder CurrentVersion\Policies): de oude waarde {0}" -f $(if ($legacyLeft) { 'BLIJFT STAAN' } else { 'is verwijderd' }))
    }

    Invoke-ImageTest -Name 'Live: regels van RISE achter andere regels in een Registry.pol: de engine leest beide blokken (meting bij een conflict)' -Action {
        $before = @(
            (New-LiveSetting $testKey 'TestDword' 'DWord' 1111),
            (New-LiveSetting $testKey 'TestString' 'String' 'eerste blok'),
            (New-LiveSetting $testKey 'TestOnlyFirst' 'String' 'alleen in het eerste blok')
        )
        $ours = @(Get-SecondRound | ForEach-Object { if ($_.name -ceq 'TestDword') { New-LiveSetting $_.key $_.name $_.type 2222 } else { $_ } })
        $null = Write-LivePolicy -Settings $ours -Before $before
        $result = Invoke-GpUpdate
        Assert-Equal 0 $result.ExitCode 'gpupdate met twee blokken'
        Assert-Equal 'alleen in het eerste blok' (Get-LiveText -KeyPath $testKey -Name 'TestOnlyFirst') 'een waarde die alleen in het eerste blok staat, wordt ook gezet'
        $dword = Get-LiveText -KeyPath $testKey -Name 'TestDword'
        $string = Get-LiveText -KeyPath $testKey -Name 'TestString'
        $winner = 'ONVERWACHT'
        if ($dword -ceq '2222') { $winner = 'het LAATSTE blok wint' }
        if ($dword -ceq '1111') { $winner = 'het EERSTE blok wint' }
        Write-Measurement ("conflict tussen twee blokken in een Registry.pol: {0} (TestDword is {1}: eerste blok 1111, laatste blok 2222; TestString is '{2}')" -f $winner, $dword, $string)
    }

    Invoke-ImageTest -Name 'Live: Registry.pol zonder de extensielijst voor de computer in gpt.ini (meting)' -Action {
        if (-not $state.Gpt.Existed) {
            Write-Measurement 'overgeslagen: er was geen gpt.ini; de eerste test heeft dat gemeten'
            return
        }
        $original = [System.Text.Encoding]::ASCII.GetString($state.Gpt.Bytes)
        if ($original -notmatch '(?im)^gPCMachineExtensionNames=') {
            Write-Measurement 'gpt.ini van de runner noemde al geen extensielijst voor de computer: de engine las Registry.pol toch'
            return
        }
        $stripped = [regex]::Replace($original, '(?im)^gPCMachineExtensionNames=[^\r\n]*(\r?\n|$)', '')
        $third = @(Get-SecondRound | ForEach-Object { if ($_.name -ceq 'TestDword') { New-LiveSetting $_.key $_.name $_.type 9999 } else { $_ } })
        $null = Write-LivePolicy -Settings $third
        (Get-Item -LiteralPath $gptPath -Force).Attributes = 'Normal'
        [System.IO.File]::WriteAllText($gptPath, $stripped, [System.Text.Encoding]::ASCII)
        $result = Invoke-GpUpdate
        Assert-Equal 0 $result.ExitCode 'gpupdate zonder extensielijst'
        $dword = Get-LiveText -KeyPath $testKey -Name 'TestDword'
        $verdict = 'ONVERWACHT'
        if ($dword -ceq '9999') { $verdict = 'Registry.pol is gelezen: de extensielijst is niet nodig' }
        elseif ($dword -ceq '(ontbreekt)') { $verdict = 'de engine behandelde het beleid als afwezig: de extensielijst is nodig' }
        else { $verdict = 'Registry.pol is niet opnieuw gelezen: de extensielijst is nodig' }
        Write-Measurement ("gpt.ini zonder extensielijst voor de computer: TestDword is {0}; {1}" -f $dword, $verdict)
        Restore-FileState -State $state.Gpt
        $back = Invoke-GpUpdate
        Assert-Equal 0 $back.ExitCode 'gpupdate met het gpt.ini van de runner terug'
    }

    Invoke-ImageTest -Name 'Live: zonder het beleid is gpupdate nog steeds in orde' -Action {
        Restore-LiveState -State $state
        $result = Invoke-GpUpdate
        Assert-Equal 0 $result.ExitCode 'gpupdate zonder beleid'
        $left = @(Get-LiveDump -KeyPath $testKey)
        Write-Measurement ("zonder het beleid ruimt de engine de testwaarden onder Policies {0}" -f $(if ($left.Count -eq 1 -and $left[0] -like '(de sleutel*') { 'zelf op' } else { 'NIET op: ' + $left.Count + ' regels blijven staan' }))
        $keptLeft = $null -ne (Get-LiveValue -KeyPath $outsideKey -Name 'TestOutsideKept')
        Write-Measurement ("zonder het beleid blijft de waarde in de sleutel buiten Policies {0}" -f $(if ($keptLeft) { 'STAAN (de engine ruimt die niet op)' } else { 'niet staan (de engine ruimt ook die op)' }))
        $legacyKept = $null -ne (Get-LiveValue -KeyPath $legacyKey -Name 'TestLegacyKept')
        Write-Measurement ("zonder het beleid blijft de waarde in de sleutel onder CurrentVersion\Policies {0}" -f $(if ($legacyKept) { 'STAAN (de engine ruimt die niet op)' } else { 'niet staan (de engine ruimt die op)' }))
    }

    Invoke-ImageTest -Name 'Live: een computer zonder lokaal beleid (Registry.pol en gpt.ini tijdelijk weg): eerst zonder en dan met gpt.ini (meting)' -Action {
        $settings = @(Get-FirstRound)
        try {
            # Eerdere tests laten in de sleutels buiten Policies waarden staan: die zouden het resultaat vertekenen.
            Remove-LiveKeys
            Remove-PolicyFile -Path $gptPath
            $null = Write-LivePolicy -Settings $settings -Clean
            $first = Invoke-GpUpdate
            Assert-Equal 0 $first.ExitCode 'gpupdate zonder gpt.ini'
            $problems = @(Test-LiveSettings -Settings $settings)
            Write-Measurement ("computer zonder lokaal beleid, Registry.pol zonder gpt.ini: {0} van {1} waarden kloppen" -f ($settings.Count - $problems.Count), $settings.Count)
            $gpt = Update-RiseGptIni -Path $gptPath -Scope machine
            Write-Measurement ("computer zonder lokaal beleid; Update-RiseGptIni: lijst gewijzigd {0}; versie {1} naar {2}" -f $gpt.ListChanged, $gpt.OldVersion, $gpt.NewVersion)
            $second = Invoke-GpUpdate
            Assert-Equal 0 $second.ExitCode 'gpupdate met gpt.ini'
            $problems = @(Test-LiveSettings -Settings $settings)
            Write-Measurement ("computer zonder lokaal beleid, Registry.pol met gpt.ini van Update-RiseGptIni: {0} van {1} waarden kloppen" -f ($settings.Count - $problems.Count), $settings.Count)
            Assert-LiveSettings -Settings $settings -Message 'op een computer zonder lokaal beleid, met gpt.ini'
        }
        finally {
            Restore-FileState -State $state.Pol
            Restore-FileState -State $state.Gpt
            $null = Invoke-GpUpdate
            Remove-LiveKeys
        }
    }

    # AppLocker schrijft in hetzelfde lokale Registry.pol als RISE. De eerste start moet dus weten of
    # Set-AppLockerPolicy de regels van RISE laat staan. Er gaat alleen een leeg AppLocker-beleid in.
    Invoke-ImageTest -Name 'Live: Set-AppLockerPolicy na de regels van RISE in Registry.pol: blijven die staan en blijft het beleid werken (meting)' -Action {
        $settings = @(Get-FirstRound)
        $empty = Join-Path ([System.IO.Path]::GetTempPath()) 'rise-live-applocker-leeg.xml'
        try {
            Remove-LiveKeys
            $null = Write-LivePolicy -Settings $settings
            $first = Invoke-GpUpdate
            Assert-Equal 0 $first.ExitCode 'gpupdate voor Set-AppLockerPolicy'
            Assert-LiveSettings -Settings $settings -Message 'voor Set-AppLockerPolicy'
            $before = @(Read-RiseRegistryPol -Path $polPath)
            $gptBefore = [System.IO.File]::ReadAllText($gptPath)

            Set-Content -LiteralPath $empty -Value '<AppLockerPolicy Version="1" />' -Encoding UTF8
            Import-Module AppLocker
            $failure = $null
            try { Set-AppLockerPolicy -XmlPolicy $empty }
            catch { $failure = $_.Exception.Message }
            if ($null -ne $failure) { Write-Measurement ('Set-AppLockerPolicy mislukte: ' + $failure) }

            $after = @(Read-RiseRegistryPol -Path $polPath)
            $ours = @($after | Where-Object { $_.key -like 'SOFTWARE\Policies\RiseLiveTest*' -or $_.key -like 'SOFTWARE\RiseLiveTestOutside*' -or $_.key -like 'SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\RiseLiveTest*' })
            $gptAfter = [System.IO.File]::ReadAllText($gptPath)
            Write-Measurement ("Registry.pol na Set-AppLockerPolicy: {0} regels (voor: {1}); daarvan van RISE: {2} van {3}" -f $after.Count, $before.Count, $ours.Count, $settings.Count)
            if ($gptAfter -ceq $gptBefore) { Write-Measurement 'gpt.ini na Set-AppLockerPolicy: ongewijzigd' }
            else {
                Write-Measurement 'gpt.ini na Set-AppLockerPolicy: GEWIJZIGD'
                foreach ($line in ($gptBefore -split "\r?\n")) { if ($line.Trim()) { Write-Measurement ('gpt.ini voor Set-AppLockerPolicy: ' + $line.Trim()) } }
                foreach ($line in ($gptAfter -split "\r?\n")) { if ($line.Trim()) { Write-Measurement ('gpt.ini na Set-AppLockerPolicy: ' + $line.Trim()) } }
            }
            $second = Invoke-GpUpdate
            Assert-Equal 0 $second.ExitCode 'gpupdate na Set-AppLockerPolicy'
            $problems = @(Test-LiveSettings -Settings $settings)
            Write-Measurement ("na Set-AppLockerPolicy kloppen {0} van {1} waarden van RISE in het register" -f ($settings.Count - $problems.Count), $settings.Count)
        }
        finally {
            if (Test-Path -LiteralPath $empty) { Remove-Item -LiteralPath $empty -Force }
            Restore-FileState -State $state.Pol
            Restore-FileState -State $state.Gpt
            $null = Invoke-GpUpdate
            Remove-LiveKeys
        }
    }
}
finally {
    Restore-LiveState -State $state
    try { $null = Invoke-GpUpdate } catch { ('opruimen: gpupdate mislukt: ' + $_.Exception.Message) | Out-Host }
    Remove-LiveKeys
}

Invoke-ImageTest -Name 'Live: na het opruimen staat het lokale beleid weer zoals het was en zijn de testsleutels weg' -Action {
    Assert-True ($null -eq [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($testKey)) 'de testsleutel is weg'
    Assert-True ($null -eq [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($outsideKey)) 'de testsleutel buiten Policies is weg'
    Assert-True ($null -eq [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($legacyKey)) 'de testsleutel onder CurrentVersion\Policies is weg'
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
