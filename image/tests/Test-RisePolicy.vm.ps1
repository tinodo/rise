Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Dit bestand draait in Windows PowerShell 5.1, zoals op de VM. Test-SettingsHosts.ps1 draait
# het ook in PowerShell 7. Dezelfde invoer moet op beide hosts dezelfde bytes geven.
Import-Module (Join-Path (Get-ImageRoot) 'payload\scripts\lib\RisePolicy.psm1') -Force

function New-Setting {
    param($Scope, $Key, $Name, $Type, $Value)
    return [pscustomobject]@{ scope = $Scope; key = $Key; name = $Name; type = $Type; value = $Value }
}

function Get-Sha256Hex {
    param([byte[]] $Bytes)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([System.BitConverter]::ToString($sha.ComputeHash($Bytes)) -replace '-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Join-Bytes {
    $list = New-Object System.Collections.Generic.List[byte]
    foreach ($part in $args) { foreach ($b in $part) { $list.Add([byte] $b) } }
    return , $list.ToArray()
}

function Get-Utf16 {
    param([string] $Text)
    return , [System.Text.Encoding]::Unicode.GetBytes($Text)
}

# Een regel in Registry.pol, met de hand opgebouwd volgens MS-GPREG: [key;naam;type;grootte;data]
function Get-ExpectedEntry {
    param([string] $Key, [string] $Name, [int] $Type, [byte[]] $Data)
    $zero = [byte[]] @(0, 0)
    return , (Join-Bytes ([byte[]] @(0x5B, 0)) (Get-Utf16 $Key) $zero ([byte[]] @(0x3B, 0)) (Get-Utf16 $Name) $zero `
            ([byte[]] @(0x3B, 0)) ([byte[]] @($Type, 0, 0, 0)) ([byte[]] @(0x3B, 0)) `
            ([byte[]] @(($Data.Length -band 255), ([math]::Floor($Data.Length / 256)), 0, 0)) ([byte[]] @(0x3B, 0)) `
            $Data ([byte[]] @(0x5D, 0)))
}

$header = [byte[]] @(0x50, 0x52, 0x65, 0x67, 1, 0, 0, 0)

function Get-GoldenSettings {
    $accent = [string] [char] 0x00E9
    $emoji = [string] [char] 0xD83D + [string] [char] 0xDE00
    return @(
        (New-Setting 'machine' 'SOFTWARE\Policies\Microsoft\Edge' 'DownloadRestrictions' 'DWord' 3),
        (New-Setting 'machine' 'SOFTWARE\Policies\Microsoft\Edge\URLBlocklist' '1' 'String' '*'),
        (New-Setting 'machine' 'SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' 'MaxIdleTime' 'DWord' 4294967295),
        (New-Setting 'machine' 'SOFTWARE\Test' 'Multi' 'MultiString' @('a', 'bc')),
        (New-Setting 'machine' 'SOFTWARE\Test' 'Empty' 'MultiString' @()),
        (New-Setting 'machine' 'SOFTWARE\Test' 'Expand' 'ExpandString' '%SystemRoot%\x'),
        (New-Setting 'machine' 'SOFTWARE\Test' 'Big' 'QWord' ([uint64]::MaxValue)),
        (New-Setting 'machine' 'SOFTWARE\Test' 'Unicode' 'String' ('caf' + $accent + ' ' + $emoji)),
        (New-Setting 'nonadmin' 'Software\Policies\Microsoft\Office\16.0\common\privacy' 'disconnectedstate' 'DWord' 2)
    )
}

Invoke-ImageTest -Name 'PReg: een DWORD-regel heeft precies de bytes van MS-GPREG' -Action {
    $bytes = ConvertTo-RiseRegistryPolBytes -Settings @(New-Setting 'machine' 'SOFTWARE\A' 'B' 'DWord' 1) -Scope machine
    $expected = Join-Bytes $header (Get-ExpectedEntry 'SOFTWARE\A' 'B' 4 ([byte[]] @(1, 0, 0, 0)))
    Assert-Equal ([System.BitConverter]::ToString($expected)) ([System.BitConverter]::ToString($bytes)) 'bytes van een DWORD'
}

Invoke-ImageTest -Name 'PReg: String, ExpandString, MultiString en QWord hebben de verwachte bytes' -Action {
    $settings = @(
        (New-Setting 'machine' 'SOFTWARE\A' 'Q' 'QWord' 258),
        (New-Setting 'machine' 'SOFTWARE\A' 'S' 'String' 'ab'),
        (New-Setting 'machine' 'SOFTWARE\A' 'M' 'MultiString' @('a', 'bc')),
        (New-Setting 'machine' 'SOFTWARE\A' 'N' 'MultiString' @()),
        (New-Setting 'machine' 'SOFTWARE\A' 'E' 'ExpandString' '%X%'),
        (New-Setting 'machine' 'SOFTWARE\A' 'T' 'String' '')
    )
    $bytes = ConvertTo-RiseRegistryPolBytes -Settings $settings -Scope machine
    # De volgorde is op naam: E, M, N, Q, S, T
    $expected = Join-Bytes $header `
    (Get-ExpectedEntry 'SOFTWARE\A' 'E' 2 (Join-Bytes (Get-Utf16 '%X%') ([byte[]] @(0, 0)))) `
    (Get-ExpectedEntry 'SOFTWARE\A' 'M' 7 (Join-Bytes (Get-Utf16 'a') ([byte[]] @(0, 0)) (Get-Utf16 'bc') ([byte[]] @(0, 0, 0, 0)))) `
    (Get-ExpectedEntry 'SOFTWARE\A' 'N' 7 ([byte[]] @(0, 0, 0, 0))) `
    (Get-ExpectedEntry 'SOFTWARE\A' 'Q' 11 ([byte[]] @(2, 1, 0, 0, 0, 0, 0, 0))) `
    (Get-ExpectedEntry 'SOFTWARE\A' 'S' 1 (Join-Bytes (Get-Utf16 'ab') ([byte[]] @(0, 0)))) `
    (Get-ExpectedEntry 'SOFTWARE\A' 'T' 1 ([byte[]] @(0, 0)))
    Assert-Equal ([System.BitConverter]::ToString($expected)) ([System.BitConverter]::ToString($bytes)) 'bytes van alle typen'
}

Invoke-ImageTest -Name 'PReg: reproduceerbaar, onafhankelijk van de volgorde van de invoer, en dezelfde hash op elke host' -Action {
    $settings = @(Get-GoldenSettings)
    $first = ConvertTo-RiseRegistryPolBytes -Settings $settings -Scope machine
    $reversed = @($settings.Clone())
    [System.Array]::Reverse($reversed)
    $second = ConvertTo-RiseRegistryPolBytes -Settings $reversed -Scope machine
    Assert-Equal (Get-Sha256Hex $first) (Get-Sha256Hex $second) 'andere volgorde, dezelfde bytes'
    Assert-Equal (Get-Sha256Hex $first) (Get-Sha256Hex (ConvertTo-RiseRegistryPolBytes -Settings $settings -Scope machine)) 'twee keer dezelfde bytes'
    Assert-Equal 794 $first.Length 'lengte van de vaste invoer'
    # Vastgelegd op Windows PowerShell 5.1 en PowerShell 7: beide geven dit.
    Assert-Equal '8498959809629617874dbf2a00342bc8b19f4d78f6d40999f377098190403b5a' (Get-Sha256Hex $first) 'hash van de vaste invoer'
}

Invoke-ImageTest -Name 'PReg: de taalinstelling van de machine verandert de bytes niet (ook niet de Turkse i)' -Action {
    $settings = @(Get-GoldenSettings)
    $tricky = @((New-Setting 'machine' 'SOFTWARE\INFO' 'ISO' 'DWord' 1), (New-Setting 'machine' 'software\info' 'iso' 'DWord' 1))
    $original = [System.Threading.Thread]::CurrentThread.CurrentCulture
    try {
        foreach ($culture in @('tr-TR', 'nl-NL', 'en-US', 'de-DE')) {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo($culture)
            $bytes = ConvertTo-RiseRegistryPolBytes -Settings $settings -Scope machine
            Assert-Equal '8498959809629617874dbf2a00342bc8b19f4d78f6d40999f377098190403b5a' (Get-Sha256Hex $bytes) "hash bij cultuur $culture"
            $merged = @(ConvertFrom-RiseRegistryPolBytes -Bytes (ConvertTo-RiseRegistryPolBytes -Settings $tricky -Scope machine))
            Assert-Equal 1 $merged.Count "dezelfde key in twee schrijfwijzen is een instelling (cultuur $culture)"
        }
    }
    finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $original }
}

Invoke-ImageTest -Name 'PReg: het resultaat van de sortering is op key en dan op naam, zonder letterkast' -Action {
    $settings = @(
        (New-Setting 'machine' 'SOFTWARE\b' 'z' 'DWord' 1),
        (New-Setting 'machine' 'SOFTWARE\A' 'y' 'DWord' 2),
        (New-Setting 'machine' 'software\a' 'X' 'DWord' 3),
        (New-Setting 'machine' 'SOFTWARE\A\sub' 'a' 'DWord' 4)
    )
    $read = @(ConvertFrom-RiseRegistryPolBytes -Bytes (ConvertTo-RiseRegistryPolBytes -Settings $settings -Scope machine))
    $order = ($read | ForEach-Object { $_.key + '|' + $_.name }) -join ';'
    Assert-Equal 'software\a|X;SOFTWARE\A|y;SOFTWARE\A\sub|a;SOFTWARE\b|z' $order 'volgorde'
}

Invoke-ImageTest -Name 'PReg: schrijven en terug lezen geeft dezelfde instellingen' -Action {
    $workspace = New-TestWorkspace
    try {
        $settings = @(Get-GoldenSettings)
        $path = Join-Path $workspace 'sub\machine\Registry.pol'
        $result = ConvertTo-RiseRegistryPol -Settings $settings -Scope machine -Path $path
        Assert-True (Test-Path -LiteralPath $path) 'bestand is geschreven (ook in een nieuwe map)'
        Assert-Equal 8 $result.Entries 'aantal regels van scope machine'
        Assert-Equal 794 $result.Bytes 'aantal bytes'
        Assert-Equal (Get-Sha256Hex ([System.IO.File]::ReadAllBytes($path))) $result.Sha256 'hash in het resultaat'

        $read = @(Read-RiseRegistryPol -Path $path -Scope machine)
        Assert-Equal 8 $read.Count 'aantal gelezen regels'
        foreach ($setting in $settings) {
            if ($setting.scope -ne 'machine') { continue }
            $hit = @($read | Where-Object { $_.key -eq $setting.key -and $_.name -eq $setting.name })
            Assert-Equal 1 $hit.Count "regel $($setting.name) is er een keer"
            Assert-Equal $setting.type $hit[0].type "type van $($setting.name)"
            Assert-Equal 'machine' $hit[0].scope 'scope'
            if ($setting.type -eq 'MultiString') {
                Assert-Equal (@($setting.value) -join '|') (@($hit[0].value) -join '|') "waarde van $($setting.name)"
            }
            else {
                Assert-Equal ([string] $setting.value) ([string] $hit[0].value) "waarde van $($setting.name)"
            }
        }
        $noScope = @(Read-RiseRegistryPol -Path $path)
        Assert-True ($null -eq $noScope[0].scope) 'zonder -Scope is scope leeg'
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'PReg: -WhatIf schrijft niets' -Action {
    $workspace = New-TestWorkspace
    try {
        $path = Join-Path $workspace 'Registry.pol'
        $null = ConvertTo-RiseRegistryPol -Settings @(New-Setting 'machine' 'SOFTWARE\A' 'B' 'DWord' 1) -Scope machine -Path $path -WhatIf
        Assert-True (-not (Test-Path -LiteralPath $path)) 'met -WhatIf komt er geen bestand'
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'PReg: een relatief pad wordt vanaf de huidige map gelezen' -Action {
    $workspace = New-TestWorkspace
    Push-Location -LiteralPath $workspace
    try {
        $null = ConvertTo-RiseRegistryPol -Settings @(New-Setting 'machine' 'SOFTWARE\A' 'B' 'DWord' 1) -Scope machine -Path '.\rel\Registry.pol'
        Assert-True (Test-Path -LiteralPath (Join-Path $workspace 'rel\Registry.pol')) 'relatief pad schrijft in de huidige map'
        Assert-Equal 1 @(Read-RiseRegistryPol -Path '.\rel\Registry.pol').Count 'relatief pad lezen'
    }
    finally {
        Pop-Location
        Remove-TestWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'PReg: elke scope gaat in een eigen bestand; een lege lijst geeft alleen de kop' -Action {
    $settings = @(Get-GoldenSettings)
    $nonadmin = @(ConvertFrom-RiseRegistryPolBytes -Bytes (ConvertTo-RiseRegistryPolBytes -Settings $settings -Scope nonadmin))
    Assert-Equal 1 $nonadmin.Count 'een regel in nonadmin'
    Assert-Equal 'disconnectedstate' $nonadmin[0].name 'de juiste regel'
    $empty = ConvertTo-RiseRegistryPolBytes -Settings @() -Scope machine
    Assert-Equal ([System.BitConverter]::ToString($header)) ([System.BitConverter]::ToString($empty)) 'alleen de kop'
    Assert-Equal 0 @(ConvertFrom-RiseRegistryPolBytes -Bytes $empty).Count 'niets te lezen'
}

Invoke-ImageTest -Name 'PReg: ongeldige invoer geeft een fout' -Action {
    $big = 'x' * 40000
    $cases = @(
        @{ n = 'onbekend type'; s = (New-Setting 'machine' 'A' 'B' 'Binary' 1); p = 'type moet' },
        @{ n = 'DWord te groot'; s = (New-Setting 'machine' 'A' 'B' 'DWord' 4294967296); p = 'bereik' },
        @{ n = 'DWord negatief'; s = (New-Setting 'machine' 'A' 'B' 'DWord' (-1)); p = 'bereik' },
        @{ n = 'DWord als tekst'; s = (New-Setting 'machine' 'A' 'B' 'DWord' '1'); p = 'geheel getal' },
        @{ n = 'DWord als boolean'; s = (New-Setting 'machine' 'A' 'B' 'DWord' $true); p = 'geheel getal' },
        @{ n = 'DWord met breuk'; s = (New-Setting 'machine' 'A' 'B' 'DWord' 1.5); p = 'geheel getal' },
        @{ n = 'QWord negatief'; s = (New-Setting 'machine' 'A' 'B' 'QWord' (-1)); p = 'bereik' },
        @{ n = 'String als getal'; s = (New-Setting 'machine' 'A' 'B' 'String' 5); p = 'tekenreeks' },
        @{ n = 'String met NUL'; s = (New-Setting 'machine' 'A' 'B' 'String' ('a' + [char] 0 + 'b')); p = 'NUL' },
        @{ n = 'String te groot'; s = (New-Setting 'machine' 'A' 'B' 'String' $big); p = '65535' },
        @{ n = 'MultiString als tekst'; s = (New-Setting 'machine' 'A' 'B' 'MultiString' 'a'); p = 'lijst' },
        @{ n = 'MultiString met lege tekst'; s = (New-Setting 'machine' 'A' 'B' 'MultiString' @('a', '')); p = 'niet leeg' },
        @{ n = 'scope onbekend'; s = (New-Setting 'user' 'A' 'B' 'DWord' 1); p = 'scope' },
        @{ n = 'key met hive'; s = (New-Setting 'machine' 'HKLM\SOFTWARE\A' 'B' 'DWord' 1); p = 'hive' },
        @{ n = 'key met HKEY_'; s = (New-Setting 'machine' 'HKEY_CURRENT_USER\A' 'B' 'DWord' 1); p = 'hive' },
        @{ n = 'key eindigt op backslash'; s = (New-Setting 'machine' 'A\' 'B' 'DWord' 1); p = 'leeg onderdeel' },
        @{ n = 'key met dubbele backslash'; s = (New-Setting 'machine' 'A\\B' 'B' 'DWord' 1); p = 'leeg onderdeel' },
        @{ n = 'key leeg'; s = (New-Setting 'machine' '' 'B' 'DWord' 1); p = 'key' },
        @{ n = 'key met teken buiten ASCII'; s = (New-Setting 'machine' ('A' + [char] 0x00E9) 'B' 'DWord' 1); p = 'ASCII' },
        @{ n = 'key met puntkomma'; s = (New-Setting 'machine' 'A;B' 'B' 'DWord' 1); p = 'bevatten' },
        @{ n = 'naam leeg'; s = (New-Setting 'machine' 'A' '' 'DWord' 1); p = 'name' },
        @{ n = 'naam met backslash'; s = (New-Setting 'machine' 'A' 'B\C' 'DWord' 1); p = 'backslash' },
        @{ n = 'naam met **'; s = (New-Setting 'machine' 'A' '**DelVals' 'DWord' 1); p = 'gereserveerd' },
        @{ n = 'ontbrekende eigenschap'; s = [pscustomobject]@{ scope = 'machine'; key = 'A'; name = 'B'; type = 'DWord' }; p = "'value' ontbreekt" },
        @{ n = 'leeg object'; s = $null; p = 'null|leeg' }
    )
    foreach ($case in $cases) {
        $settings = @($case.s)
        if ($null -eq $case.s) { $settings = @($null) }
        Assert-Throws -Action { ConvertTo-RiseRegistryPolBytes -Settings $settings -Scope machine } `
            -Pattern $case.p -Message $case.n
    }
}

Invoke-ImageTest -Name 'PReg: een conflict geeft een fout; dezelfde waarde twee keer en andere letterkast zijn geen conflict' -Action {
    $a = New-Setting 'machine' 'SOFTWARE\A' 'B' 'DWord' 1
    Assert-Throws -Action { ConvertTo-RiseRegistryPolBytes -Settings @($a, (New-Setting 'machine' 'SOFTWARE\A' 'B' 'DWord' 2)) -Scope machine } `
        -Pattern 'Conflict' -Message 'andere waarde'
    Assert-Throws -Action { ConvertTo-RiseRegistryPolBytes -Settings @($a, (New-Setting 'machine' 'software\a' 'b' 'String' '1')) -Scope machine } `
        -Pattern 'Conflict' -Message 'ander type, andere letterkast'
    Assert-Throws -Action { ConvertTo-RiseRegistryPolBytes -Settings @(
            (New-Setting 'machine' 'SOFTWARE\A' 'M' 'MultiString' @('a', 'b')),
            (New-Setting 'machine' 'SOFTWARE\A' 'M' 'MultiString' @('b', 'a'))) -Scope machine } `
        -Pattern 'Conflict' -Message 'andere volgorde in een lijst'
    $same = ConvertTo-RiseRegistryPolBytes -Settings @($a, (New-Setting 'machine' 'software\A' 'b' 'DWord' 1)) -Scope machine
    Assert-Equal 1 @(ConvertFrom-RiseRegistryPolBytes -Bytes $same).Count 'dezelfde waarde wordt een regel'
    $other = ConvertTo-RiseRegistryPolBytes -Settings @($a, (New-Setting 'nonadmin' 'SOFTWARE\A' 'B' 'DWord' 2)) -Scope machine
    Assert-Equal 1 @(ConvertFrom-RiseRegistryPolBytes -Bytes $other).Count 'dezelfde key in een andere scope is geen conflict'
}

Invoke-ImageTest -Name 'Lezer: afgekapte of ongeldige bestanden worden geweigerd' -Action {
    $good = ConvertTo-RiseRegistryPolBytes -Settings @(New-Setting 'machine' 'SOFTWARE\A' 'B' 'String' 'tekst') -Scope machine
    Assert-Throws -Action { ConvertFrom-RiseRegistryPolBytes -Bytes ([byte[]] @(1, 2, 3)) } -Pattern 'te kort' -Message 'te kort'
    $bad = $good.Clone(); $bad[0] = 0x51
    Assert-Throws -Action { ConvertFrom-RiseRegistryPolBytes -Bytes $bad } -Pattern 'PReg' -Message 'handtekening'
    $bad = $good.Clone(); $bad[4] = 2
    Assert-Throws -Action { ConvertFrom-RiseRegistryPolBytes -Bytes $bad } -Pattern 'versie 2' -Message 'versie'
    foreach ($cut in 9, 12, 30, ($good.Length - 3), ($good.Length - 1)) {
        $short = New-Object byte[] $cut
        [System.Array]::Copy($good, $short, $cut)
        Assert-Throws -Action { ConvertFrom-RiseRegistryPolBytes -Bytes $short } -Pattern 'afgekapt|verwacht' -Message "afgekapt op $cut"
    }
    $unknown = Join-Bytes $header (Get-ExpectedEntry 'SOFTWARE\A' 'B' 12 ([byte[]] @(1, 2)))
    Assert-Throws -Action { ConvertFrom-RiseRegistryPolBytes -Bytes $unknown } -Pattern 'onbekend type' -Message 'onbekend type'
    $dword = Join-Bytes $header (Get-ExpectedEntry 'SOFTWARE\A' 'B' 4 ([byte[]] @(1, 2)))
    Assert-Throws -Action { ConvertFrom-RiseRegistryPolBytes -Bytes $dword } -Pattern '4 bytes' -Message 'DWORD van 2 bytes'
    $missing = $good.Clone(); $missing[$good.Length - 2] = 0x5B
    Assert-Throws -Action { ConvertFrom-RiseRegistryPolBytes -Bytes $missing } -Pattern 'verwacht' -Message 'sluitteken ontbreekt'
    Assert-Throws -Action { Read-RiseRegistryPol -Path (Join-Path (New-Guid).ToString() 'nietbestaand.pol') } -Pattern 'niet gevonden' -Message 'bestand ontbreekt'
}

Invoke-ImageTest -Name 'Lezer: bestanden van een andere schrijver worden gelezen (big-endian, binair, tekst zonder NUL)' -Action {
    $entries = Join-Bytes $header `
    (Get-ExpectedEntry 'SOFTWARE\A' 'Big' 5 ([byte[]] @(0, 0, 1, 2))) `
    (Get-ExpectedEntry 'SOFTWARE\A' 'Bin' 3 ([byte[]] @(9, 8, 7))) `
    (Get-ExpectedEntry 'SOFTWARE\A' 'Txt' 1 (Get-Utf16 'zonder')) `
    (Get-ExpectedEntry 'SOFTWARE\A' 'Multi' 7 (Join-Bytes (Get-Utf16 'x') ([byte[]] @(0, 0, 0, 0)))) `
    (Get-ExpectedEntry 'SOFTWARE\A' 'Multi2' 7 ([byte[]] @(0, 0)))
    $read = @(ConvertFrom-RiseRegistryPolBytes -Bytes $entries)
    Assert-Equal 5 $read.Count 'aantal'
    Assert-Equal 258 ([int] $read[0].value) 'big-endian waarde'
    Assert-Equal 'DWordBigEndian' $read[0].type 'type big-endian'
    Assert-Equal '9,8,7' ($read[1].value -join ',') 'binaire data'
    Assert-Equal 'zonder' $read[2].value 'tekst zonder NUL'
    Assert-Equal 'x' (@($read[3].value) -join '|') 'multi-sz'
    Assert-Equal 0 @($read[4].value).Count 'lege multi-sz van twee bytes'
}

Invoke-ImageTest -Name 'Lezer: REG_NONE en de andere zeldzame types uit echte bestanden worden gelezen, ook met een lege naam' -Action {
    # De runner van GitHub had een lokaal Registry.pol met zo'n regel onder SrpV2 (AppLocker).
    $entries = Join-Bytes $header `
    (Get-ExpectedEntry 'Software\Policies\Microsoft\Windows\SrpV2' '' 0 ([byte[]] @())) `
    (Get-ExpectedEntry 'SOFTWARE\A' 'None' 0 ([byte[]] @(1, 2))) `
    (Get-ExpectedEntry 'SOFTWARE\A' 'Link' 6 (Get-Utf16 'x')) `
    (Get-ExpectedEntry 'SOFTWARE\A' 'Res' 8 ([byte[]] @(5))) `
    (Get-ExpectedEntry 'SOFTWARE\A' 'Full' 9 ([byte[]] @(6))) `
    (Get-ExpectedEntry 'SOFTWARE\A' 'Req' 10 ([byte[]] @(7)))
    $read = @(ConvertFrom-RiseRegistryPolBytes -Bytes $entries)
    Assert-Equal 6 $read.Count 'aantal'
    Assert-Equal 'None,None,Link,ResourceList,FullResourceDescriptor,ResourceRequirementsList' (($read | ForEach-Object { $_.type }) -join ',') 'typen'
    Assert-Equal '' $read[0].name 'lege naam'
    Assert-Equal 'Software\Policies\Microsoft\Windows\SrpV2' $read[0].key 'key'
    Assert-Equal 0 @($read[0].value).Count 'geen data'
    Assert-Equal '1,2' ($read[1].value -join ',') 'data van REG_NONE'
    Assert-Equal '5' ($read[3].value -join ',') 'data van een resourcelijst'
}

Invoke-ImageTest -Name 'Merge: de regels komen achter een bestaand Registry.pol en het bestaande blijft ongewijzigd' -Action {
    $workspace = New-TestWorkspace
    try {
        $target = Join-Path $workspace 'lokaal\Registry.pol'
        $sourceA = Join-Path $workspace 'a.pol'
        $sourceB = Join-Path $workspace 'b.pol'
        $null = ConvertTo-RiseRegistryPol -Settings @((New-Setting 'machine' 'SOFTWARE\A' 'X' 'DWord' 1), (New-Setting 'machine' 'SOFTWARE\A' 'Y' 'String' 'a')) -Scope machine -Path $sourceA
        $null = ConvertTo-RiseRegistryPol -Settings @((New-Setting 'machine' 'SOFTWARE\A' 'X' 'DWord' 2), (New-Setting 'machine' 'SOFTWARE\B' 'Z' 'DWord' 3)) -Scope machine -Path $sourceB
        $a = [System.IO.File]::ReadAllBytes($sourceA)
        $b = [System.IO.File]::ReadAllBytes($sourceB)

        $first = Merge-RiseRegistryPol -Path $target -Source $sourceA
        Assert-Equal 2 $first.Added 'twee regels erbij'
        Assert-Equal ([System.BitConverter]::ToString($a)) ([System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($target))) 'zonder bestaand doel is het resultaat een kopie'

        $second = Merge-RiseRegistryPol -Path $target -Source $sourceB
        Assert-Equal 2 $second.Added 'twee regels erbij'
        $merged = [System.IO.File]::ReadAllBytes($target)
        Assert-Equal ($a.Length + $b.Length - 8) $merged.Length 'een kop, de regels van beide'
        Assert-Equal $second.Bytes $merged.Length 'de uitkomst noemt de lengte'
        $prefix = New-Object byte[] $a.Length
        [System.Array]::Copy($merged, $prefix, $a.Length)
        Assert-Equal ([System.BitConverter]::ToString($a)) ([System.BitConverter]::ToString($prefix)) 'het bestaande blijft ongewijzigd vooraan'
        $tail = New-Object byte[] ($b.Length - 8)
        [System.Array]::Copy($merged, $a.Length, $tail, 0, $tail.Length)
        $bTail = New-Object byte[] ($b.Length - 8)
        [System.Array]::Copy($b, 8, $bTail, 0, $bTail.Length)
        Assert-Equal ([System.BitConverter]::ToString($bTail)) ([System.BitConverter]::ToString($tail)) 'de nieuwe regels staan erachter, zonder tweede kop'
        $read = @(ConvertFrom-RiseRegistryPolBytes -Bytes $merged)
        Assert-Equal 'X=1,Y=a,X=2,Z=3' (($read | ForEach-Object { $_.name + '=' + $_.value }) -join ',') 'volgorde van de regels: eerst het bestaande, dan het nieuwe'
        Assert-Equal ($second.Sha256) (Get-Sha256Hex $merged) 'hash van de uitkomst'
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'Merge: een leeg doel, een doel met rare regels, kenmerken en -WhatIf' -Action {
    $workspace = New-TestWorkspace
    try {
        $source = Join-Path $workspace 's.pol'
        $null = ConvertTo-RiseRegistryPol -Settings @(New-Setting 'machine' 'SOFTWARE\A' 'X' 'DWord' 1) -Scope machine -Path $source
        $sourceBytes = [System.IO.File]::ReadAllBytes($source)

        $empty = Join-Path $workspace 'leeg.pol'
        [System.IO.File]::WriteAllBytes($empty, [byte[]] @())
        $null = Merge-RiseRegistryPol -Path $empty -Source $source
        Assert-Equal ([System.BitConverter]::ToString($sourceBytes)) ([System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($empty))) 'een leeg doel wordt een kopie'

        $odd = Join-Path $workspace 'echt.pol'
        $oddBytes = Join-Bytes $header (Get-ExpectedEntry 'Software\Policies\Microsoft\Windows\SrpV2' '' 0 ([byte[]] @())) (Get-ExpectedEntry 'SOFTWARE\A' '**del.Oud' 1 (Get-Utf16 ' '))
        [System.IO.File]::WriteAllBytes($odd, $oddBytes)
        [System.IO.File]::SetAttributes($odd, [System.IO.FileAttributes]::Hidden)
        $result = Merge-RiseRegistryPol -Path $odd -Source $source
        Assert-Equal 1 $result.Added 'een regel erbij'
        Assert-Equal 3 @(Read-RiseRegistryPol -Path $odd).Count 'twee bestaande en een nieuwe regel'
        Assert-Equal 'Hidden' ([string] [System.IO.File]::GetAttributes($odd)) 'de kenmerken blijven zoals ze waren'

        $before = [System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($odd))
        $null = Merge-RiseRegistryPol -Path $odd -Source $source -WhatIf
        Assert-Equal $before ([System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($odd))) '-WhatIf schrijft niets'
        $nowhere = Join-Path $workspace 'nieuw\Registry.pol'
        $planned = Merge-RiseRegistryPol -Path $nowhere -Source $source -WhatIf
        Assert-True (-not (Test-Path -LiteralPath $nowhere)) '-WhatIf maakt het bestand niet'
        Assert-Equal 1 $planned.Added '-WhatIf meldt wat er bij zou komen'
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'Merge: een ongeldig doel of een ongeldige bron wordt geweigerd en laat het doel ongewijzigd' -Action {
    $workspace = New-TestWorkspace
    try {
        $source = Join-Path $workspace 's.pol'
        $null = ConvertTo-RiseRegistryPol -Settings @(New-Setting 'machine' 'SOFTWARE\A' 'X' 'DWord' 1) -Scope machine -Path $source
        $target = Join-Path $workspace 't.pol'
        [System.IO.File]::WriteAllBytes($target, [byte[]] @(1, 2, 3, 4, 5, 6, 7, 8, 9))
        $before = [System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($target))
        Assert-Throws -Action { Merge-RiseRegistryPol -Path $target -Source $source } -Pattern 'geen Registry.pol' -Message 'doel zonder kop'
        $short = Join-Path $workspace 'kort.pol'
        [System.IO.File]::WriteAllBytes($short, [byte[]] @(0x50, 0x52))
        Assert-Throws -Action { Merge-RiseRegistryPol -Path $short -Source $source } -Pattern 'geen Registry.pol' -Message 'doel dat te kort is'
        $version2 = Join-Path $workspace 'v2.pol'
        [System.IO.File]::WriteAllBytes($version2, [byte[]] @(0x50, 0x52, 0x65, 0x67, 2, 0, 0, 0))
        Assert-Throws -Action { Merge-RiseRegistryPol -Path $version2 -Source $source } -Pattern 'versie 1' -Message 'doel van versie 2'
        Assert-Equal $before ([System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($target))) 'het doel is niet veranderd'

        $broken = Join-Path $workspace 'kapot.pol'
        $good = [System.IO.File]::ReadAllBytes($source)
        $cut = New-Object byte[] ($good.Length - 3)
        [System.Array]::Copy($good, $cut, $cut.Length)
        [System.IO.File]::WriteAllBytes($broken, $cut)
        $fresh = Join-Path $workspace 'nieuw.pol'
        Assert-Throws -Action { Merge-RiseRegistryPol -Path $fresh -Source $broken } -Pattern 'afgekapt|verwacht' -Message 'afgekapte bron'
        Assert-True (-not (Test-Path -LiteralPath $fresh)) 'er is niets geschreven'
        Assert-Throws -Action { Merge-RiseRegistryPol -Path $fresh -Source (Join-Path $workspace 'bestaat-niet.pol') } -Pattern 'niet gevonden' -Message 'bron ontbreekt'
        Assert-Throws -Action { Merge-RiseRegistryPol -Path $source -Source $source } -Pattern 'hetzelfde bestand' -Message 'bron en doel zijn gelijk'
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Write-TestSummary
