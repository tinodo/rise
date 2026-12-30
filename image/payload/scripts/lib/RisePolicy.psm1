# RisePolicy.psm1
#
# Schrijvers en planners voor het beleid van het RISE-image:
#   - Registry.pol (PReg) schrijven en lezen
#   - registerinstellingen laden uit JSON, controleren en samenvoegen
#   - de instellingen van Edge (websitelijst en startpagina)
#   - het firewallplan en het toepassen ervan
#
# Windows PowerShell 5.1, alleen ASCII, geen extra modules.
# Alles wat de machine kan veranderen is standaard een plan. Alleen
# Invoke-RiseFirewallPlan met -Apply verandert iets aan de machine. De functies die een bestand
# schrijven (ConvertTo-RiseRegistryPol, Merge-RiseRegistryPol, Update-RiseGptIni) schrijven
# alleen waar de aanroeper naartoe wijst en kennen -WhatIf.

Set-StrictMode -Version Latest

$script:RiseScopes = @('machine', 'nonadmin')
$script:RiseValueTypes = @('String', 'ExpandString', 'MultiString', 'DWord', 'QWord')
$script:RisePregTypeCodes = @{ String = 1; ExpandString = 2; DWord = 4; MultiString = 7; QWord = 11 }
$script:RisePregMaxDataBytes = 65535
$script:RiseStrictUtf16 = New-Object System.Text.UnicodeEncoding($false, $false, $true)
$script:RiseEdgePolicyKey = 'SOFTWARE\Policies\Microsoft\Edge'
$script:RiseEdgeProgram = 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
$script:RiseRefusedPrograms = @(
    'svchost.exe', 'cmd.exe', 'powershell.exe', 'pwsh.exe', 'wscript.exe', 'cscript.exe',
    'mshta.exe', 'rundll32.exe', 'regsvr32.exe', 'msiexec.exe', 'certutil.exe'
)
# De SDDL van SYSTEM. De platformregels van base.json (WireServer, metadata-service, TCP 443 van de agent) binden hieraan
# met -LocalUser: de services van de Azure-agent hebben service-SID-type NONE (gemeten op de runner), dus een regel per
# service past er nooit op. Een toestemming met localUser is alleen voor base.json en alleen met deze waarde.
$script:RiseSystemSddl = 'D:(A;;CC;;;S-1-5-18)'
# Alleen base.json mag het platform van Azure en de machine zelf noemen. Een regel van een pakket of van Edge die een
# van deze bereiken raakt, wordt geweigerd. De IPv6-bereiken zijn afgeleid: dezelfde betekenis als in IPv4. Het
# IPv4-in-IPv6-bereik staat er omdat die schrijfwijze hetzelfde doel kan bereiken als het IPv4-adres.
$script:RisePlatformRanges = @(
    @{ Cidr = '169.254.169.254/32'; Reason = 'de metadata-service van Azure' },
    @{ Cidr = '168.63.129.16/32'; Reason = 'de WireServer van Azure' },
    @{ Cidr = '169.254.0.0/16'; Reason = 'het link-local-bereik (169.254.0.0/16)' },
    @{ Cidr = '127.0.0.0/8'; Reason = 'het loopback-bereik (127.0.0.0/8)' },
    @{ Cidr = '::1/128'; Reason = 'het IPv6-loopbackadres (::1)' },
    @{ Cidr = 'fe80::/10'; Reason = 'het IPv6-link-local-bereik (fe80::/10)' },
    @{ Cidr = '::ffff:0:0/96'; Reason = 'een IPv4-adres in IPv6-schrijfwijze (::ffff:0:0/96)' }
)
$script:RisePlatformRangeCache = $null
# Bereiken die geen publiek internet zijn. De eindpunten van het profiel (rise-net-*) mogen er nooit naartoe wijzen, ook niet
# via een host die later naar zo'n adres wijst; de regels van base.json, van pakketten en van Edge kennen alleen de
# platformbereiken hierboven (een pakket of een examensite op een privenetwerk blijft mogelijk).
$script:RiseNonPublicRanges = @(
    @{ Cidr = '0.0.0.0/8'; Reason = 'het bereik 0.0.0.0/8' },
    @{ Cidr = '10.0.0.0/8'; Reason = 'het privenetwerk 10.0.0.0/8' },
    @{ Cidr = '100.64.0.0/10'; Reason = 'het gedeelde bereik 100.64.0.0/10' },
    @{ Cidr = '172.16.0.0/12'; Reason = 'het privenetwerk 172.16.0.0/12' },
    @{ Cidr = '192.0.0.0/24'; Reason = 'het bereik 192.0.0.0/24' },
    @{ Cidr = '192.0.2.0/24'; Reason = 'het documentatiebereik 192.0.2.0/24' },
    @{ Cidr = '192.88.99.0/24'; Reason = 'het bereik 192.88.99.0/24' },
    @{ Cidr = '192.168.0.0/16'; Reason = 'het privenetwerk 192.168.0.0/16' },
    @{ Cidr = '198.18.0.0/15'; Reason = 'het testbereik 198.18.0.0/15' },
    @{ Cidr = '198.51.100.0/24'; Reason = 'het documentatiebereik 198.51.100.0/24' },
    @{ Cidr = '203.0.113.0/24'; Reason = 'het documentatiebereik 203.0.113.0/24' },
    @{ Cidr = '224.0.0.0/4'; Reason = 'het multicastbereik 224.0.0.0/4' },
    @{ Cidr = '240.0.0.0/4'; Reason = 'het gereserveerde bereik 240.0.0.0/4' },
    @{ Cidr = '::/128'; Reason = 'het IPv6-adres :: (niet gespecificeerd)' },
    @{ Cidr = 'fc00::/7'; Reason = 'het IPv6-privebereik fc00::/7' },
    @{ Cidr = 'ff00::/8'; Reason = 'het IPv6-multicastbereik ff00::/8' },
    @{ Cidr = '2001:db8::/32'; Reason = 'het IPv6-documentatiebereik 2001:db8::/32' }
)
$script:RiseNonPublicRangeCache = $null
# Het ID van een trefwoord: een GUID tussen accolades, in hoofdletters (zie Get-RiseKeywordId).
$script:RiseKeywordIdPattern = '^\{[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}\}\z'

# ---------------------------------------------------------------------------
# Hulpfuncties: eigenschappen van objecten en hashtables
# ---------------------------------------------------------------------------

function Get-RiseMemberName {
    param([AllowNull()] [object] $InputObject)

    $names = New-Object System.Collections.Generic.List[string]
    if ($null -eq $InputObject) { return $names.ToArray() }
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($key in $InputObject.Keys) { $names.Add([string] $key) }
    }
    else {
        foreach ($property in $InputObject.PSObject.Properties) { $names.Add($property.Name) }
    }
    return $names.ToArray()
}

function Get-RiseMemberValue {
    param(
        [Parameter(Mandatory)] [object] $InputObject,
        [Parameter(Mandatory)] [string] $Name
    )

    # De komma houdt een lijst in een enkel object, zodat PowerShell hem niet uitpakt.
    if ($InputObject -is [System.Collections.IDictionary]) { return , $InputObject[$Name] }
    return , $InputObject.PSObject.Properties[$Name].Value
}

function Read-RiseJsonFile {
    param([Parameter(Mandatory)] [string] $Path)

    $fileName = [System.IO.Path]::GetFileName($Path)
    $text = [System.IO.File]::ReadAllText($Path, (New-Object System.Text.UTF8Encoding($false)))
    try {
        $parsed = $text | ConvertFrom-Json
    }
    catch {
        throw "Ongeldige JSON in ${fileName}: $($_.Exception.Message)"
    }
    if ($null -eq $parsed -or $parsed -isnot [System.Management.Automation.PSCustomObject]) {
        throw "${fileName}: de bovenste laag moet een object zijn."
    }
    return $parsed
}

# ---------------------------------------------------------------------------
# Controles op tekst en getallen
# ---------------------------------------------------------------------------

function Get-RiseAsciiError {
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Text,
        [Parameter(Mandatory)] [string] $What
    )

    foreach ($character in $Text.ToCharArray()) {
        $code = [int] $character
        if ($code -lt 32 -or $code -gt 126) {
            return "$What mag alleen zichtbare ASCII-tekens bevatten."
        }
    }
    return $null
}

function Get-RiseKeyError {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Key)

    if ($Key.Length -lt 1 -or $Key.Length -gt 255) { return 'key moet 1 tot 255 tekens lang zijn.' }
    $ascii = Get-RiseAsciiError -Text $Key -What 'key'
    if ($ascii) { return $ascii }
    if ($Key.IndexOfAny([char[]] ';[]') -ge 0) { return 'key mag geen ;, [ of ] bevatten.' }
    if ($Key -ne $Key.Trim()) { return 'key mag niet met een spatie beginnen of eindigen.' }
    if ($Key.StartsWith('\') -or $Key.EndsWith('\') -or $Key.Contains('\\')) {
        return 'key heeft een leeg onderdeel: gebruik een enkele backslash tussen de onderdelen.'
    }
    $first = $Key.Split('\')[0]
    if ($first -match '^(?i:HKLM|HKCU|HKU|HKCR|HKCC|HKEY_[A-Z_]+)\z') {
        return 'key mag geen hive bevatten: laat HKLM of HKCU weg.'
    }
    return $null
}

function Get-RiseNameError {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Name)

    if ($Name.Length -lt 1 -or $Name.Length -gt 255) { return 'name moet 1 tot 255 tekens lang zijn.' }
    $ascii = Get-RiseAsciiError -Text $Name -What 'name'
    if ($ascii) { return $ascii }
    if ($Name.IndexOfAny([char[]] ';[]\') -ge 0) { return 'name mag geen ;, [, ] of backslash bevatten.' }
    if ($Name -ne $Name.Trim()) { return 'name mag niet met een spatie beginnen of eindigen.' }
    if ($Name.StartsWith('**')) {
        return 'name mag niet met ** beginnen: dat is gereserveerd voor opdrachten in Registry.pol.'
    }
    return $null
}

function ConvertTo-RiseIntegerValue {
    param(
        [AllowNull()] [object] $Value,
        [Parameter(Mandatory)] [decimal] $Max,
        [Parameter(Mandatory)] [string] $What
    )

    $isNumber = ($Value -is [byte]) -or ($Value -is [sbyte]) -or ($Value -is [int16]) -or
        ($Value -is [uint16]) -or ($Value -is [int32]) -or ($Value -is [uint32]) -or
        ($Value -is [int64]) -or ($Value -is [uint64]) -or ($Value -is [decimal]) -or
        ($Value -is [double]) -or ($Value -is [single]) -or
        (($null -ne $Value) -and ($Value.GetType().FullName -eq 'System.Numerics.BigInteger'))
    if (-not $isNumber) { throw "$What moet een geheel getal zijn." }
    if (($Value -is [double] -or $Value -is [single]) -and [math]::Abs([double] $Value) -gt 9007199254740992) {
        throw "$What is te groot om als kommagetal nauwkeurig te zijn."
    }

    $invariant = [System.Globalization.CultureInfo]::InvariantCulture
    $text = [string]::Format($invariant, '{0}', $Value)
    $number = [decimal] 0
    if (-not [decimal]::TryParse($text, [System.Globalization.NumberStyles]::Float, $invariant, [ref] $number)) {
        throw "$What moet een geheel getal zijn."
    }
    if ($number -ne [decimal]::Truncate($number)) { throw "$What moet een geheel getal zijn." }
    if ($number -lt 0 -or $number -gt $Max) { throw "$What valt buiten het bereik 0 tot $Max." }
    return $number
}

function Assert-RiseText {
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Text,
        [Parameter(Mandatory)] [string] $What
    )

    if ($Text.IndexOf([char] 0) -ge 0) { throw "$What mag geen NUL-teken bevatten." }
    try {
        $null = $script:RiseStrictUtf16.GetBytes($Text)
    }
    catch {
        throw "$What bevat een ongeldig teken (een losse surrogaat)."
    }
}

# ---------------------------------------------------------------------------
# Een registerinstelling controleren en normaliseren
# ---------------------------------------------------------------------------

function ConvertTo-RiseSetting {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowNull()] [object] $InputObject,
        [Parameter(Mandatory)] [string] $Context,
        [switch] $Strict
    )

    if ($null -eq $InputObject) { throw "${Context}: de instelling is leeg." }
    $names = @(Get-RiseMemberName -InputObject $InputObject)
    if ($Strict) {
        foreach ($member in $names) {
            if (@('scope', 'key', 'name', 'type', 'value', 'note', 'group') -cnotcontains $member) {
                throw "${Context}: onbekende eigenschap '$member'."
            }
        }
    }
    foreach ($required in @('scope', 'key', 'name', 'type', 'value')) {
        if ($names -cnotcontains $required) { throw "${Context}: de eigenschap '$required' ontbreekt." }
    }

    $scope = Get-RiseMemberValue -InputObject $InputObject -Name 'scope'
    if ($scope -isnot [string] -or $script:RiseScopes -cnotcontains $scope) {
        throw "${Context}: scope moet machine of nonadmin zijn."
    }
    $key = Get-RiseMemberValue -InputObject $InputObject -Name 'key'
    if ($key -isnot [string]) { throw "${Context}: key moet een tekenreeks zijn." }
    $problem = Get-RiseKeyError -Key $key
    if ($problem) { throw "${Context}: $problem" }
    $name = Get-RiseMemberValue -InputObject $InputObject -Name 'name'
    if ($name -isnot [string]) { throw "${Context}: name moet een tekenreeks zijn." }
    $problem = Get-RiseNameError -Name $name
    if ($problem) { throw "${Context}: $problem" }
    $type = Get-RiseMemberValue -InputObject $InputObject -Name 'type'
    if ($type -isnot [string] -or $script:RiseValueTypes -cnotcontains $type) {
        throw "${Context}: type moet String, ExpandString, MultiString, DWord of QWord zijn."
    }

    $what = "${Context}: value"
    $raw = Get-RiseMemberValue -InputObject $InputObject -Name 'value'
    $value = $null
    switch -CaseSensitive ($type) {
        'DWord' {
            $value = [int64] (ConvertTo-RiseIntegerValue -Value $raw -Max ([decimal] 4294967295) -What $what)
        }
        'QWord' {
            $value = [uint64] (ConvertTo-RiseIntegerValue -Value $raw -Max ([decimal] 18446744073709551615) -What $what)
        }
        'MultiString' {
            if ($raw -isnot [System.Array]) { throw "$what moet voor MultiString een lijst met tekenreeksen zijn." }
            $items = New-Object System.Collections.Generic.List[string]
            $bytes = 2
            foreach ($item in $raw) {
                if ($item -isnot [string] -or $item.Length -eq 0) {
                    throw "$what mag alleen tekenreeksen bevatten die niet leeg zijn."
                }
                Assert-RiseText -Text $item -What $what
                $bytes += ($item.Length + 1) * 2
                $items.Add($item)
            }
            if ($bytes -gt $script:RisePregMaxDataBytes) { throw "$what is groter dan 65535 bytes." }
            $value = $items.ToArray()
        }
        default {
            if ($raw -is [datetime]) {
                throw "$what lijkt op een datum en wordt door PowerShell als datum gelezen. Gebruik een tekst die er niet als datum uitziet."
            }
            if ($raw -isnot [string]) { throw "$what moet een tekenreeks zijn." }
            Assert-RiseText -Text $raw -What $what
            if (($raw.Length + 1) * 2 -gt $script:RisePregMaxDataBytes) { throw "$what is groter dan 65535 bytes." }
            $value = $raw
        }
    }

    $note = $null
    if ($names -ccontains 'note') {
        $noteValue = Get-RiseMemberValue -InputObject $InputObject -Name 'note'
        if ($null -ne $noteValue) {
            if ($noteValue -isnot [string]) { throw "${Context}: note moet een tekenreeks zijn." }
            if ($noteValue.Length -gt 300) { throw "${Context}: note is langer dan 300 tekens." }
            $note = $noteValue
        }
    }

    $group = $null
    if ($names -ccontains 'group') {
        $groupValue = Get-RiseMemberValue -InputObject $InputObject -Name 'group'
        if ($null -ne $groupValue) {
            if ($groupValue -isnot [string] -or $groupValue -cnotmatch '^[a-z][a-z0-9-]{1,40}\z') { throw "${Context}: group is een korte naam met kleine letters, cijfers en streepjes." }
            $group = $groupValue
        }
    }

    return [pscustomobject]@{
        scope = $scope
        key = $key
        name = $name
        type = $type
        value = $value
        note = $note
        group = $group
    }
}

function Get-RiseSettingId {
    param([Parameter(Mandatory)] [object] $Setting)

    return ($Setting.scope + '|' + $Setting.key.ToUpperInvariant() + '|' + $Setting.name.ToUpperInvariant())
}

function Format-RiseSettingValue {
    param([Parameter(Mandatory)] [object] $Setting)

    if ($Setting.type -ceq 'MultiString') {
        $joined = @($Setting.value) -join '|'
        return "MultiString [$joined]"
    }
    if ($Setting.type -ceq 'String' -or $Setting.type -ceq 'ExpandString') {
        return "$($Setting.type) '$($Setting.value)'"
    }
    return "$($Setting.type) $($Setting.value)"
}

function Test-RiseSettingValueEqual {
    param(
        [Parameter(Mandatory)] [object] $First,
        [Parameter(Mandatory)] [object] $Second
    )

    if ($First.type -cne $Second.type) { return $false }
    if ($First.type -ceq 'MultiString') {
        $left = @($First.value)
        $right = @($Second.value)
        if ($left.Count -ne $right.Count) { return $false }
        for ($i = 0; $i -lt $left.Count; $i++) {
            if (-not [string]::Equals($left[$i], $right[$i], [System.StringComparison]::Ordinal)) { return $false }
        }
        return $true
    }
    if ($First.type -ceq 'String' -or $First.type -ceq 'ExpandString') {
        return [string]::Equals($First.value, $Second.value, [System.StringComparison]::Ordinal)
    }
    return ([decimal] $First.value) -eq ([decimal] $Second.value)
}

function Merge-RiseSetting {
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Settings)

    $seen = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::Ordinal)
    $merged = New-Object System.Collections.Generic.List[object]
    foreach ($setting in $Settings) {
        $id = Get-RiseSettingId -Setting $setting
        $existing = $null
        if ($seen.TryGetValue($id, [ref] $existing)) {
            if (-not (Test-RiseSettingValueEqual -First $existing -Second $setting)) {
                $firstSource = ''
                $secondSource = ''
                if (@(Get-RiseMemberName -InputObject $existing) -contains 'source') { $firstSource = " (in $($existing.source))" }
                if (@(Get-RiseMemberName -InputObject $setting) -contains 'source') { $secondSource = " (in $($setting.source))" }
                throw ("Conflict voor $($setting.scope) $($setting.key)\$($setting.name): " +
                    "eerst $(Format-RiseSettingValue -Setting $existing)$firstSource, " +
                    "daarna $(Format-RiseSettingValue -Setting $setting)$secondSource.")
            }
            continue
        }
        $seen.Add($id, $setting)
        $merged.Add($setting)
    }
    return $merged.ToArray()
}

# ---------------------------------------------------------------------------
# Registry.pol schrijven (PReg, zie MS-GPREG)
#
# Opbouw: kop PReg + versie 1, daarna per instelling
#   [ key ; naam ; type ; grootte ; data ]
# Alle tekens en tekst zijn UTF-16LE, key en naam eindigen op een NUL, type en
# grootte zijn 32 bits little-endian. De volgorde is vast (key, dan naam, zonder
# letterkast), zodat dezelfde invoer altijd dezelfde bytes geeft.
# ---------------------------------------------------------------------------

function ConvertTo-RiseLittleEndian {
    param(
        [Parameter(Mandatory)] [object] $Value,
        [Parameter(Mandatory)] [int] $Size
    )

    if ($Size -eq 4) { $bytes = [System.BitConverter]::GetBytes([uint32] $Value) }
    else { $bytes = [System.BitConverter]::GetBytes([uint64] $Value) }
    if (-not [System.BitConverter]::IsLittleEndian) { [System.Array]::Reverse($bytes) }
    return , $bytes
}

function ConvertFrom-RiseLittleEndian {
    param(
        # Bewust niet Mandatory: in Windows PowerShell 5.1 is dat traag bij een grote byte[].
        [byte[]] $Bytes,
        [Parameter(Mandatory)] [int] $Offset,
        [Parameter(Mandatory)] [int] $Size,
        [switch] $BigEndian
    )

    $slice = New-Object byte[] $Size
    [System.Array]::Copy($Bytes, $Offset, $slice, 0, $Size)
    $dataIsLittleEndian = -not $BigEndian.IsPresent
    if ([System.BitConverter]::IsLittleEndian -ne $dataIsLittleEndian) { [System.Array]::Reverse($slice) }
    if ($Size -eq 4) { return [uint64] [System.BitConverter]::ToUInt32($slice, 0) }
    return [uint64] [System.BitConverter]::ToUInt64($slice, 0)
}

function Get-RiseUtf16Terminated {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Text)

    $encoded = $script:RiseStrictUtf16.GetBytes($Text)
    $result = New-Object byte[] ($encoded.Length + 2)
    [System.Buffer]::BlockCopy($encoded, 0, $result, 0, $encoded.Length)
    return , $result
}

function Get-RisePregData {
    param([Parameter(Mandatory)] [object] $Setting)

    switch -CaseSensitive ($Setting.type) {
        'DWord' { return , (ConvertTo-RiseLittleEndian -Value $Setting.value -Size 4) }
        'QWord' { return , (ConvertTo-RiseLittleEndian -Value $Setting.value -Size 8) }
        'MultiString' {
            $stream = New-Object System.IO.MemoryStream
            try {
                $items = @($Setting.value)
                foreach ($item in $items) {
                    $bytes = Get-RiseUtf16Terminated -Text $item
                    $stream.Write($bytes, 0, $bytes.Length)
                }
                # De lijst eindigt met twee NUL-tekens; een lege lijst bestaat alleen daaruit.
                if ($items.Count -eq 0) { $stream.Write([byte[]] @(0, 0, 0, 0), 0, 4) }
                else { $stream.Write([byte[]] @(0, 0), 0, 2) }
                return , $stream.ToArray()
            }
            finally { $stream.Dispose() }
        }
        default { return , (Get-RiseUtf16Terminated -Text $Setting.value) }
    }
}

function Write-RisePregEntry {
    param(
        [Parameter(Mandatory)] [System.IO.MemoryStream] $Stream,
        [Parameter(Mandatory)] [object] $Setting
    )

    $open = [byte[]] @(0x5B, 0x00)
    $separator = [byte[]] @(0x3B, 0x00)
    $close = [byte[]] @(0x5D, 0x00)
    $data = Get-RisePregData -Setting $Setting
    if ($data.Length -gt $script:RisePregMaxDataBytes) {
        throw "De waarde van $($Setting.key)\$($Setting.name) is groter dan 65535 bytes."
    }
    $typeCode = [int] $script:RisePregTypeCodes[[string] $Setting.type]

    $parts = New-Object System.Collections.Generic.List[byte[]]
    $parts.Add($open)
    $parts.Add((Get-RiseUtf16Terminated -Text $Setting.key))
    $parts.Add($separator)
    $parts.Add((Get-RiseUtf16Terminated -Text $Setting.name))
    $parts.Add($separator)
    $parts.Add((ConvertTo-RiseLittleEndian -Value $typeCode -Size 4))
    $parts.Add($separator)
    $parts.Add((ConvertTo-RiseLittleEndian -Value $data.Length -Size 4))
    $parts.Add($separator)
    $parts.Add($data)
    $parts.Add($close)
    foreach ($part in $parts) { $Stream.Write($part, 0, $part.Length) }
}

function Get-RiseRegistryPolContent {
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Settings,
        [Parameter(Mandatory)] [string] $Scope
    )

    $selected = New-Object System.Collections.Generic.List[object]
    $index = 0
    foreach ($item in $Settings) {
        $index++
        $setting = ConvertTo-RiseSetting -InputObject $item -Context "instelling $index"
        if ($setting.scope -ceq $Scope) { $selected.Add($setting) }
    }
    $merged = @(Merge-RiseSetting -Settings $selected.ToArray())

    # Een SortedDictionary geeft een vaste volgorde, ook als de invoer anders is gesorteerd.
    $ordered = New-Object 'System.Collections.Generic.SortedDictionary[string,object]' ([System.StringComparer]::Ordinal)
    foreach ($setting in $merged) {
        $ordered.Add($setting.key.ToUpperInvariant() + [string] [char] 0 + $setting.name.ToUpperInvariant(), $setting)
    }

    $stream = New-Object System.IO.MemoryStream
    try {
        $header = [byte[]] @(0x50, 0x52, 0x65, 0x67, 0x01, 0x00, 0x00, 0x00)
        $stream.Write($header, 0, $header.Length)
        foreach ($setting in $ordered.Values) { Write-RisePregEntry -Stream $stream -Setting $setting }
        return [pscustomobject]@{ Bytes = $stream.ToArray(); Count = $ordered.Count }
    }
    finally { $stream.Dispose() }
}

function ConvertTo-RiseRegistryPolBytes {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Settings,
        [Parameter(Mandatory)] [ValidateSet('machine', 'nonadmin')] [string] $Scope
    )

    $content = Get-RiseRegistryPolContent -Settings $Settings -Scope $Scope.ToLowerInvariant()
    return , $content.Bytes
}

function ConvertTo-RiseRegistryPol {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Settings,
        [Parameter(Mandatory)] [ValidateSet('machine', 'nonadmin')] [string] $Scope,
        [Parameter(Mandatory)] [string] $Path
    )

    $scopeName = $Scope.ToLowerInvariant()
    $content = Get-RiseRegistryPolContent -Settings $Settings -Scope $scopeName
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = $sha.ComputeHash($content.Bytes) }
    finally { $sha.Dispose() }

    if ($PSCmdlet.ShouldProcess($full, 'Registry.pol schrijven')) {
        $directory = [System.IO.Path]::GetDirectoryName($full)
        if (-not [System.IO.Directory]::Exists($directory)) { [void] [System.IO.Directory]::CreateDirectory($directory) }
        [System.IO.File]::WriteAllBytes($full, $content.Bytes)
    }
    return [pscustomobject]@{
        Path = $full
        Scope = $scopeName
        Entries = $content.Count
        Bytes = $content.Bytes.Length
        Sha256 = ([System.BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
    }
}

# ---------------------------------------------------------------------------
# Registry.pol lezen
# ---------------------------------------------------------------------------

function Read-RisePregString {
    # De bytes zitten in $State.Bytes: een grote byte[] als parameter is traag in Windows PowerShell 5.1.
    param(
        [Parameter(Mandatory)] [hashtable] $State,
        [Parameter(Mandatory)] [string] $What
    )

    $bytes = $State.Bytes
    $start = [int] $State.Position
    $position = $start
    while ($true) {
        if ($position + 1 -ge $bytes.Length) { throw "Registry.pol is afgekapt in $What (positie $start)." }
        if ($bytes[$position] -eq 0 -and $bytes[$position + 1] -eq 0) { break }
        $position += 2
    }
    try {
        $text = $script:RiseStrictUtf16.GetString($bytes, $start, $position - $start)
    }
    catch {
        throw "Registry.pol heeft een ongeldig tekenpaar in $What (positie $start)."
    }
    $State.Position = $position + 2
    return $text
}

function Assert-RisePregChar {
    param(
        [Parameter(Mandatory)] [hashtable] $State,
        [Parameter(Mandatory)] [byte] $Expected,
        [Parameter(Mandatory)] [string] $What
    )

    $bytes = $State.Bytes
    $position = [int] $State.Position
    if ($position + 1 -ge $bytes.Length -or $bytes[$position] -ne $Expected -or $bytes[$position + 1] -ne 0) {
        throw "Registry.pol is ongeldig: verwacht '$([char] $Expected)' bij $What (positie $position)."
    }
    $State.Position = $position + 2
}

function Read-RisePregNumber {
    param(
        [Parameter(Mandatory)] [hashtable] $State,
        [Parameter(Mandatory)] [string] $What
    )

    $bytes = $State.Bytes
    $position = [int] $State.Position
    if ($position + 4 -gt $bytes.Length) { throw "Registry.pol is afgekapt in $What (positie $position)." }
    $slice = New-Object byte[] 4
    [System.Array]::Copy($bytes, $position, $slice, 0, 4)
    $State.Position = $position + 4
    return [uint64] (ConvertFrom-RiseLittleEndian -Bytes $slice -Offset 0 -Size 4)
}

function ConvertFrom-RisePregText {
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [byte[]] $Data, [Parameter(Mandatory)] [string] $Where)

    if ($Data.Length % 2 -ne 0) { throw "Registry.pol: de tekst bij $Where heeft een oneven aantal bytes." }
    try { return $script:RiseStrictUtf16.GetString($Data, 0, $Data.Length) }
    catch { throw "Registry.pol: de tekst bij $Where bevat een ongeldig tekenpaar." }
}

function ConvertFrom-RisePregData {
    param(
        [Parameter(Mandatory)] [uint64] $TypeCode,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [byte[]] $Data,
        [Parameter(Mandatory)] [string] $Where
    )

    switch ([int] $TypeCode) {
        0 { return @{ Type = 'None'; Value = $Data } }
        { $_ -eq 1 -or $_ -eq 2 } {
            $text = ConvertFrom-RisePregText -Data $Data -Where $Where
            $end = $text.IndexOf([char] 0)
            if ($end -ge 0) { $text = $text.Substring(0, $end) }
            $typeName = 'String'
            if ($TypeCode -eq 2) { $typeName = 'ExpandString' }
            return @{ Type = $typeName; Value = $text }
        }
        3 { return @{ Type = 'Binary'; Value = $Data } }
        { $_ -eq 4 -or $_ -eq 5 } {
            if ($Data.Length -ne 4) { throw "Registry.pol: een DWORD bij $Where moet 4 bytes zijn." }
            $big = ($TypeCode -eq 5)
            $number = ConvertFrom-RiseLittleEndian -Bytes $Data -Offset 0 -Size 4 -BigEndian:$big
            $typeName = 'DWord'
            if ($big) { $typeName = 'DWordBigEndian' }
            return @{ Type = $typeName; Value = [int64] $number }
        }
        7 {
            $text = ConvertFrom-RisePregText -Data $Data -Where $Where
            $items = New-Object System.Collections.Generic.List[string]
            foreach ($part in $text.Split([char] 0)) {
                if ($part.Length -eq 0) { break }
                $items.Add($part)
            }
            return @{ Type = 'MultiString'; Value = $items.ToArray() }
        }
        { $_ -eq 6 -or $_ -eq 8 -or $_ -eq 9 -or $_ -eq 10 } {
            $typeNames = @{ 6 = 'Link'; 8 = 'ResourceList'; 9 = 'FullResourceDescriptor'; 10 = 'ResourceRequirementsList' }
            return @{ Type = $typeNames[[int] $TypeCode]; Value = $Data }
        }
        11 {
            if ($Data.Length -ne 8) { throw "Registry.pol: een QWORD bij $Where moet 8 bytes zijn." }
            return @{ Type = 'QWord'; Value = [uint64] (ConvertFrom-RiseLittleEndian -Bytes $Data -Offset 0 -Size 8) }
        }
        default { throw "Registry.pol: onbekend type $TypeCode bij $Where." }
    }
}

function ConvertFrom-RiseRegistryPolBytes {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [byte[]] $Bytes,
        [ValidateSet('machine', 'nonadmin')] [string] $Scope
    )

    if ($Bytes.Length -lt 8) { throw 'Registry.pol is te kort: de kop van 8 bytes ontbreekt.' }
    if ($Bytes[0] -ne 0x50 -or $Bytes[1] -ne 0x52 -or $Bytes[2] -ne 0x65 -or $Bytes[3] -ne 0x67) {
        throw 'Registry.pol heeft niet de kop PReg.'
    }
    $version = ConvertFrom-RiseLittleEndian -Bytes $Bytes -Offset 4 -Size 4
    if ($version -ne 1) { throw "Registry.pol heeft versie $version; alleen versie 1 wordt gelezen." }
    $scopeName = $null
    if ($PSBoundParameters.ContainsKey('Scope')) { $scopeName = $Scope.ToLowerInvariant() }

    $state = @{ Bytes = $Bytes; Position = 8 }
    $results = New-Object System.Collections.Generic.List[object]
    while ([int] $state.Position -lt $Bytes.Length) {
        Assert-RisePregChar -State $state -Expected 0x5B -What 'het begin van een regel'
        $key = Read-RisePregString -State $state -What 'de key'
        Assert-RisePregChar -State $state -Expected 0x3B -What "de scheiding na key '$key'"
        $name = Read-RisePregString -State $state -What "de naam in key '$key'"
        Assert-RisePregChar -State $state -Expected 0x3B -What "de scheiding na naam '$name'"
        $typeCode = Read-RisePregNumber -State $state -What "het type van '$name'"
        Assert-RisePregChar -State $state -Expected 0x3B -What "de scheiding na het type van '$name'"
        $size = Read-RisePregNumber -State $state -What "de grootte van '$name'"
        Assert-RisePregChar -State $state -Expected 0x3B -What "de scheiding na de grootte van '$name'"

        $position = [int] $state.Position
        if ($size -gt [uint64] ($Bytes.Length - $position)) { throw "Registry.pol is afgekapt in de data van '$name'." }
        $data = New-Object byte[] ([int] $size)
        [System.Array]::Copy($Bytes, $position, $data, 0, [int] $size)
        $state.Position = $position + [int] $size
        Assert-RisePregChar -State $state -Expected 0x5D -What "het einde van '$name'"

        $decoded = ConvertFrom-RisePregData -TypeCode $typeCode -Data $data -Where "'$key\$name'"
        $results.Add([pscustomobject]@{
                scope = $scopeName
                key = $key
                name = $name
                type = $decoded.Type
                value = $decoded.Value
            })
    }
    return $results.ToArray()
}

function Read-RiseRegistryPol {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [ValidateSet('machine', 'nonadmin')] [string] $Scope
    )

    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    if (-not [System.IO.File]::Exists($full)) { throw "Registry.pol niet gevonden: $Path" }
    $bytes = [System.IO.File]::ReadAllBytes($full)
    if ($PSBoundParameters.ContainsKey('Scope')) {
        return ConvertFrom-RiseRegistryPolBytes -Bytes $bytes -Scope $Scope
    }
    return ConvertFrom-RiseRegistryPolBytes -Bytes $bytes
}

# Zet de regels van een Registry.pol achter die van een bestaand Registry.pol, bijvoorbeeld het
# lokale beleid met de basislijn. Het bestaande blijft ongewijzigd. Bij een conflict wint het
# laatste blok (gemeten met de Group Policy-engine op de runner van GitHub).
function Merge-RiseRegistryPol {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $Source
    )

    $targetFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $sourceFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Source)
    if ($targetFull -ieq $sourceFull) { throw 'De bron en het doel zijn hetzelfde bestand.' }
    if (-not [System.IO.File]::Exists($sourceFull)) { throw "Registry.pol niet gevonden: $Source" }
    $sourceBytes = [System.IO.File]::ReadAllBytes($sourceFull)
    $added = @(ConvertFrom-RiseRegistryPolBytes -Bytes $sourceBytes)

    $existing = $null
    if ([System.IO.File]::Exists($targetFull)) { $existing = [System.IO.File]::ReadAllBytes($targetFull) }
    $combined = New-Object System.Collections.Generic.List[byte]
    if ($null -eq $existing -or $existing.Length -eq 0) {
        $combined.AddRange($sourceBytes)
    }
    else {
        if ($existing.Length -lt 8 -or $existing[0] -ne 0x50 -or $existing[1] -ne 0x52 -or $existing[2] -ne 0x65 -or $existing[3] -ne 0x67) {
            throw "Het doelbestand is geen Registry.pol: $Path"
        }
        if ((ConvertFrom-RiseLittleEndian -Bytes $existing -Offset 4 -Size 4) -ne 1) {
            throw "Het doelbestand is geen Registry.pol van versie 1: $Path"
        }
        $combined.AddRange($existing)
        $tail = New-Object byte[] ($sourceBytes.Length - 8)
        [System.Array]::Copy($sourceBytes, 8, $tail, 0, $tail.Length)
        $combined.AddRange($tail)
    }
    $bytes = $combined.ToArray()

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = $sha.ComputeHash($bytes) }
    finally { $sha.Dispose() }

    if ($PSCmdlet.ShouldProcess($targetFull, 'Registry.pol samenvoegen')) {
        $directory = [System.IO.Path]::GetDirectoryName($targetFull)
        if (-not [System.IO.Directory]::Exists($directory)) { [void] [System.IO.Directory]::CreateDirectory($directory) }
        $attributes = $null
        if ($null -ne $existing) {
            $attributes = [System.IO.File]::GetAttributes($targetFull)
            [System.IO.File]::SetAttributes($targetFull, [System.IO.FileAttributes]::Normal)
        }
        try { [System.IO.File]::WriteAllBytes($targetFull, $bytes) }
        finally {
            if ($null -ne $attributes) { [System.IO.File]::SetAttributes($targetFull, $attributes) }
        }
    }
    return [pscustomobject]@{
        Path = $targetFull
        Added = $added.Count
        Bytes = $bytes.Length
        Sha256 = ([System.BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
    }
}

# ---------------------------------------------------------------------------
# gpt.ini van het lokale beleid
# ---------------------------------------------------------------------------

# Zonder de Registry-extensie in de lijst van gpt.ini past de Group Policy-engine een Registry.pol
# niet toe (gemeten op de runner van GitHub, zowel voor de computer als voor een laag voor
# gebruikers). De beheerextensie staat in de lijst zoals Windows hem zelf schrijft (MS-GPREG,
# Standards Assignments).
$script:RiseRegistryExtensionGuid = '{35378EAC-683F-11D2-A89A-00C04FBBCFA2}'
$script:RiseRegistryToolGuid = @{
    machine = '{D02B1F72-3407-48AE-BA88-E8213C6761F1}'
    nonadmin = '{D02B1F73-3407-48AE-BA88-E8213C6761F1}'
}

# Zorgt dat gpt.ini de Registry-extensie noemt en verhoogt het versienummer van de scope. De scope
# machine gebruikt gPCMachineExtensionNames en de lage helft van Version. De scope nonadmin is de
# lijst voor een laag voor gebruikers: gPCUserExtensionNames en de hoge helft van Version. Een
# bestaande lijst blijft zoals ze is: AppLocker (Set-AppLockerPolicy) schrijft er ook in. Alleen als
# de Registry-extensie ontbreekt, komt er een groep bij, op volgorde van GUID.
function Update-RiseGptIni {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [ValidateSet('machine', 'nonadmin')] [string] $Scope
    )

    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $encoding = [System.Text.Encoding]::GetEncoding('iso-8859-1')
    $listKey = 'gPCMachineExtensionNames'
    $step = [uint64] 1
    if ($Scope -eq 'nonadmin') {
        $listKey = 'gPCUserExtensionNames'
        $step = [uint64] 65536
    }
    $registryGuid = $script:RiseRegistryExtensionGuid
    $toolGuid = [string] $script:RiseRegistryToolGuid[$Scope]

    $lines = New-Object System.Collections.Generic.List[string]
    $existed = [System.IO.File]::Exists($full)
    if ($existed) {
        $original = $encoding.GetString([System.IO.File]::ReadAllBytes($full))
        foreach ($line in ($original -split "\r?\n")) { $lines.Add($line) }
        while ($lines.Count -gt 0 -and $lines[$lines.Count - 1].Trim().Length -eq 0) { $lines.RemoveAt($lines.Count - 1) }
    }

    $general = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i].Trim() -ieq '[General]') { $general = $i; break }
    }
    if ($general -lt 0) {
        $lines.Insert(0, '[General]')
        $general = 0
    }
    $sectionEnd = $lines.Count
    for ($i = $general + 1; $i -lt $lines.Count; $i++) {
        if ($lines[$i].TrimStart().StartsWith('[')) { $sectionEnd = $i; break }
    }
    $listIndex = -1
    $versionIndex = -1
    for ($i = $general + 1; $i -lt $sectionEnd; $i++) {
        $separator = $lines[$i].IndexOf('=')
        if ($separator -lt 0) { continue }
        $keyName = $lines[$i].Substring(0, $separator).Trim()
        if ($keyName -ieq $listKey) { $listIndex = $i }
        elseif ($keyName -ieq 'Version') { $versionIndex = $i }
    }

    $guidPattern = '\{[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\}'
    $groupPattern = '\[(?:' + $guidPattern + ')+\]'
    $listText = ''
    if ($listIndex -ge 0) { $listText = $lines[$listIndex].Substring($lines[$listIndex].IndexOf('=') + 1).Trim() }
    if ($listText.Length -gt 0 -and $listText -notmatch ('^(?:' + $groupPattern + ')+$')) {
        throw "gpt.ini: de waarde van $listKey heeft niet de vorm [{GUID}{GUID}][{GUID}]: $listText"
    }
    $groups = New-Object System.Collections.Generic.List[string]
    foreach ($match in [regex]::Matches($listText, $groupPattern)) { $groups.Add($match.Value) }
    $listChanged = $true
    foreach ($group in $groups) {
        if ($group.Substring(1, 38) -ieq $registryGuid) { $listChanged = $false }
    }
    if ($listChanged) {
        $position = $groups.Count
        for ($i = 0; $i -lt $groups.Count; $i++) {
            if ([string]::CompareOrdinal($groups[$i].Substring(1, 38).ToUpperInvariant(), $registryGuid) -gt 0) { $position = $i; break }
        }
        $groups.Insert($position, '[' + $registryGuid + $toolGuid + ']')
    }

    $oldVersion = [uint64] 0
    if ($versionIndex -ge 0) {
        $versionText = $lines[$versionIndex].Substring($lines[$versionIndex].IndexOf('=') + 1).Trim()
        if ($versionText -notmatch '^[0-9]{1,10}$') { throw "gpt.ini: de versie '$versionText' is geen getal." }
        $oldVersion = [uint64] $versionText
    }
    $newVersion = $oldVersion + $step
    if ($newVersion -gt [uint64] [uint32]::MaxValue) { throw 'gpt.ini: het versienummer is vol.' }

    # Een bestaande regel houdt zijn eigen naam en notatie: alleen de waarde verandert.
    if ($versionIndex -ge 0) {
        $prefix = $lines[$versionIndex].Substring(0, $lines[$versionIndex].IndexOf('=') + 1)
        $lines[$versionIndex] = $prefix + $newVersion
    }
    else { $lines.Insert($sectionEnd, 'Version=' + $newVersion) }
    $joined = $groups.ToArray() -join ''
    if ($listIndex -ge 0) {
        if ($listChanged) {
            $prefix = $lines[$listIndex].Substring(0, $lines[$listIndex].IndexOf('=') + 1)
            $lines[$listIndex] = $prefix + $joined
        }
    }
    else { $lines.Insert($general + 1, $listKey + '=' + $joined) }
    $text = ($lines.ToArray() -join "`r`n") + "`r`n"

    if ($PSCmdlet.ShouldProcess($full, 'gpt.ini bijwerken')) {
        $directory = [System.IO.Path]::GetDirectoryName($full)
        if (-not [System.IO.Directory]::Exists($directory)) { [void] [System.IO.Directory]::CreateDirectory($directory) }
        $attributes = $null
        if ($existed) {
            $attributes = [System.IO.File]::GetAttributes($full)
            [System.IO.File]::SetAttributes($full, [System.IO.FileAttributes]::Normal)
        }
        try { [System.IO.File]::WriteAllBytes($full, $encoding.GetBytes($text)) }
        finally {
            if ($null -ne $attributes) { [System.IO.File]::SetAttributes($full, $attributes) }
        }
    }
    return [pscustomobject]@{
        Path = $full
        Scope = $Scope
        ListChanged = $listChanged
        OldVersion = [uint32] $oldVersion
        NewVersion = [uint32] $newVersion
        Text = $text
    }
}

# ---------------------------------------------------------------------------
# Registerinstellingen laden uit JSON (image/policy/registry)
# ---------------------------------------------------------------------------

function Get-RiseJsonFileList {
    param([Parameter(Mandatory)] [string] $Directory)

    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Directory)
    if (-not [System.IO.Directory]::Exists($full)) { throw "Map niet gevonden: $Directory" }
    $files = New-Object System.Collections.Generic.List[string]
    foreach ($file in [System.IO.Directory]::GetFiles($full)) {
        if ([System.IO.Path]::GetExtension($file) -ieq '.json') { $files.Add($file) }
    }
    $sorted = $files.ToArray()
    [System.Array]::Sort($sorted, [System.StringComparer]::OrdinalIgnoreCase)
    return , $sorted
}

function Get-RiseRegistrySettings {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Directory,
        # Groepen instellingen (eigenschap group) die worden weggelaten, bijvoorbeeld defender-definitions-off.
        [string[]] $SkipGroup = @()
    )

    $all = New-Object System.Collections.Generic.List[object]
    foreach ($file in (Get-RiseJsonFileList -Directory $Directory)) {
        $fileName = [System.IO.Path]::GetFileName($file)
        $document = Read-RiseJsonFile -Path $file
        $members = @(Get-RiseMemberName -InputObject $document)
        foreach ($member in $members) {
            if (@('schemaVersion', 'settings') -cnotcontains $member) {
                throw "${fileName}: onbekende eigenschap '$member'."
            }
        }
        foreach ($required in @('schemaVersion', 'settings')) {
            if ($members -cnotcontains $required) { throw "${fileName}: de eigenschap '$required' ontbreekt." }
        }
        $version = $document.schemaVersion
        if (-not (($version -is [int] -or $version -is [long]) -and $version -eq 1)) {
            throw "${fileName}: schemaVersion moet 1 zijn."
        }
        $settings = $document.settings
        if ($settings -isnot [System.Array]) { throw "${fileName}: settings moet een lijst zijn." }
        if ($settings.Count -gt 2000) { throw "${fileName}: er staan meer dan 2000 instellingen in." }

        $index = 0
        foreach ($item in $settings) {
            $index++
            $setting = ConvertTo-RiseSetting -InputObject $item -Context "${fileName}, instelling $index" -Strict
            if ($null -ne $setting.group -and @($SkipGroup) -ccontains [string] $setting.group) { continue }
            Add-Member -InputObject $setting -NotePropertyName source -NotePropertyValue $fileName
            $all.Add($setting)
        }
    }
    return Merge-RiseSetting -Settings $all.ToArray()
}

# ---------------------------------------------------------------------------
# Edge: websitelijst en startpagina (het dynamische deel van het beleid)
#
# Edge-beleid staat op machineniveau (besluit 9). De lijsten zijn subsleutels
# met genummerde waarden van het type String. Een voorloop-punt voor de host
# sluit subdomeinen uit (Learn: Edge URL-filterformaat).
# ---------------------------------------------------------------------------

function ConvertTo-RiseSiteHost {
    param([AllowNull()] [object] $Site)

    if ($Site -isnot [string] -or $Site.Length -eq 0) { throw 'Een site moet een hostnaam zijn.' }
    if ($Site.Length -gt 253) { throw "Site '$Site' is langer dan 253 tekens." }
    if ($Site -cnotmatch '^[A-Za-z0-9.-]+\z') {
        throw "Site '$Site' moet een gewone hostnaam zijn: geen schema, jokerteken, poort, pad of spatie."
    }
    $hostName = $Site.ToLowerInvariant()
    $labels = $hostName.Split('.')
    foreach ($label in $labels) {
        if ($label.Length -eq 0 -or $label.Length -gt 63) { throw "Site '$Site' heeft een leeg of te lang onderdeel." }
        if ($label.StartsWith('-') -or $label.EndsWith('-')) {
            throw "Site '$Site' heeft een onderdeel dat met een streepje begint of eindigt."
        }
    }
    if ($labels[$labels.Length - 1] -cmatch '^[0-9]+\z') {
        throw "Site '$Site' lijkt op een IP-adres of eindigt op een getal. Dat wordt niet gebruikt."
    }
    return $hostName
}

function Get-RiseSiteHostList {
    param([AllowNull()] [AllowEmptyCollection()] [string[]] $Sites)

    if ($null -eq $Sites) { $Sites = @() }
    $hosts = New-Object 'System.Collections.Generic.SortedSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($site in $Sites) { [void] $hosts.Add((ConvertTo-RiseSiteHost -Site $site)) }
    return , @($hosts)
}

function Get-RiseStartPageHost {
    param(
        [Parameter(Mandatory)] [string] $StartPage,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Hosts
    )

    if ($StartPage.Length -gt 2048) { throw 'De startpagina is langer dan 2048 tekens.' }
    if ($StartPage -cmatch '[\s\x00-\x1F\x7F]') { throw 'De startpagina mag geen spaties of stuurtekens bevatten.' }
    $uri = $null
    if (-not [System.Uri]::TryCreate($StartPage, [System.UriKind]::Absolute, [ref] $uri)) {
        throw "De startpagina is geen geldige URL: $StartPage"
    }
    if ($uri.Scheme -cne 'https') { throw 'De startpagina moet een https-adres zijn.' }
    if (-not [string]::IsNullOrEmpty($uri.UserInfo)) { throw 'De startpagina mag geen gebruikersnaam bevatten.' }
    if (-not $uri.IsDefaultPort) { throw 'De startpagina gebruikt de standaardpoort van https.' }
    if ($uri.HostNameType -ne [System.UriHostNameType]::Dns) { throw 'De startpagina moet een hostnaam hebben, geen IP-adres.' }
    $startHost = $uri.DnsSafeHost.ToLowerInvariant()
    if ($Hosts -cnotcontains $startHost) {
        throw "De host van de startpagina ($startHost) staat niet in de lijst met sites; Edge zou hem blokkeren."
    }
    return $startHost
}

function New-RiseEdgeSetting {
    param(
        [Parameter(Mandatory)] [string] $Key,
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $Type,
        [Parameter(Mandatory)] [object] $Value,
        [Parameter(Mandatory)] [string] $Note
    )

    $raw = [pscustomobject]@{ scope = 'machine'; key = $Key; name = $Name; type = $Type; value = $Value; note = $Note }
    $setting = ConvertTo-RiseSetting -InputObject $raw -Context "Edge-instelling $Name"
    Add-Member -InputObject $setting -NotePropertyName source -NotePropertyValue 'Get-RiseEdgeRegistrySettings'
    return $setting
}

function Get-RiseEdgeRegistrySettings {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyCollection()] [string[]] $Sites,
        [AllowNull()] [AllowEmptyString()] [string] $StartPage
    )

    $hostList = Get-RiseSiteHostList -Sites $Sites
    if ($hostList.Count -gt 1000) { throw 'Edge leest hoogstens 1000 regels in de lijst met toegestane sites.' }
    $hasStartPage = -not [string]::IsNullOrEmpty($StartPage)
    if ($hasStartPage) { $null = Get-RiseStartPageHost -StartPage $StartPage -Hosts $hostList }

    $base = $script:RiseEdgePolicyKey
    $invariant = [System.Globalization.CultureInfo]::InvariantCulture
    $settings = New-Object System.Collections.Generic.List[object]
    $settings.Add((New-RiseEdgeSetting -Key "$base\URLBlocklist" -Name '1' -Type 'String' -Value '*' `
                -Note 'Alles blokkeren (besluit 9). Lijstbeleid: subsleutel met genummerde waarden. De toegestane sites staan in URLAllowlist.'))
    $number = 0
    foreach ($hostName in $hostList) {
        $number++
        $settings.Add((New-RiseEdgeSetting -Key "$base\URLAllowlist" -Name $number.ToString($invariant) -Type 'String' `
                    -Value ('https://.' + $hostName) `
                    -Note 'Alleen deze https-host, zonder subdomeinen (voorloop-punt). Bron: Edge URL-filterformaat, besluit 9.'))
    }
    if ($hasStartPage) {
        $settings.Add((New-RiseEdgeSetting -Key $base -Name 'HomepageLocation' -Type 'String' -Value $StartPage `
                    -Note 'Startpagina van het examen (Learn: HomepageLocation).'))
        $settings.Add((New-RiseEdgeSetting -Key $base -Name 'HomepageIsNewTabPage' -Type 'DWord' -Value 0 `
                    -Note '0 laat de Home-knop de ingestelde URL gebruiken (Learn: HomepageLocation).'))
        $settings.Add((New-RiseEdgeSetting -Key $base -Name 'NewTabPageLocation' -Type 'String' -Value $StartPage `
                    -Note 'Een nieuw tabblad opent de startpagina van het examen (Learn: NewTabPageLocation).'))
        $settings.Add((New-RiseEdgeSetting -Key $base -Name 'RestoreOnStartup' -Type 'DWord' -Value 4 `
                    -Note '4 = een lijst met URL''s openen bij het starten (Learn: RestoreOnStartup).'))
        $settings.Add((New-RiseEdgeSetting -Key "$base\RestoreOnStartupURLs" -Name '1' -Type 'String' -Value $StartPage `
                    -Note 'De startpagina bij het starten; werkt alleen met RestoreOnStartup 4 (Learn: RestoreOnStartupURLs).'))
    }
    return $settings.ToArray()
}

# ---------------------------------------------------------------------------
# Firewallregels laden en controleren (image/policy/firewall)
# ---------------------------------------------------------------------------

function ConvertTo-RiseAddressText {
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Text,
        [switch] $AllowPrefix
    )

    $parts = $Text.Split('/')
    if ($parts.Length -gt 2) { return $null }
    if ($parts.Length -eq 2 -and -not $AllowPrefix) { return $null }
    $addressText = $parts[0]
    $ip = $null
    if ($addressText.Contains(':')) {
        if ($addressText -cnotmatch '^[0-9A-Fa-f:.]+\z') { return $null }
        if (-not [System.Net.IPAddress]::TryParse($addressText, [ref] $ip)) { return $null }
        if ($ip.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetworkV6) { return $null }
        $maxPrefix = 128
    }
    else {
        if ($addressText -cnotmatch '^[0-9]{1,3}(\.[0-9]{1,3}){3}\z') { return $null }
        if (-not [System.Net.IPAddress]::TryParse($addressText, [ref] $ip)) { return $null }
        $maxPrefix = 32
    }
    $normalized = $ip.ToString()
    if ($parts.Length -eq 2) {
        $prefix = 0
        if ($parts[1] -cnotmatch '^[0-9]{1,3}\z') { return $null }
        if (-not [int]::TryParse($parts[1], [ref] $prefix)) { return $null }
        if ($prefix -gt $maxPrefix) { return $null }
        $normalized = $normalized + '/' + [string] $prefix
    }
    return $normalized
}

function Get-RiseOptionalMember {
    param(
        [Parameter(Mandatory)] [object] $InputObject,
        [Parameter(Mandatory)] [string[]] $Names,
        [Parameter(Mandatory)] [string] $Name
    )

    if ($Names -cnotcontains $Name) { return , $null }
    return , (Get-RiseMemberValue -InputObject $InputObject -Name $Name)
}

function Get-RiseOptionalList {
    param(
        [Parameter(Mandatory)] [object] $InputObject,
        [Parameter(Mandatory)] [string[]] $Names,
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [int] $Max,
        [Parameter(Mandatory)] [string] $Where
    )

    $value = Get-RiseOptionalMember -InputObject $InputObject -Names $Names -Name $Name
    if ($null -eq $value) { return , @() }
    if ($value -isnot [System.Array]) { throw "${Where}: $Name moet een lijst zijn." }
    if ($value.Count -gt $Max) { throw "${Where}: $Name heeft meer dan $Max onderdelen." }
    return , $value
}

# Het bereik van een adres of CIDR-blok (zoals ConvertTo-RiseAddressText het teruggeeft) als begin en eind in bytes.
function Get-RiseAddressRange {
    param([Parameter(Mandatory)] [string] $Text)

    $parts = $Text.Split('/')
    $bytes = [System.Net.IPAddress]::Parse($parts[0]).GetAddressBytes()
    $prefix = $bytes.Length * 8
    if ($parts.Length -eq 2) { $prefix = [int] $parts[1] }
    $start = New-Object 'byte[]' $bytes.Length
    $end = New-Object 'byte[]' $bytes.Length
    for ($i = 0; $i -lt $bytes.Length; $i++) {
        $fixedBits = [math]::Max(0, [math]::Min(8, $prefix - (8 * $i)))
        $mask = (0xFF -shl (8 - $fixedBits)) -band 0xFF
        $start[$i] = [byte] ($bytes[$i] -band $mask)
        $end[$i] = [byte] ($bytes[$i] -bor (0xFF -bxor $mask))
    }
    return [pscustomobject]@{ Length = $bytes.Length; Start = $start; End = $end }
}

function Compare-RiseAddressBytes {
    param([byte[]] $Left, [byte[]] $Right)

    for ($i = 0; $i -lt $Left.Length; $i++) {
        if ($Left[$i] -lt $Right[$i]) { return -1 }
        if ($Left[$i] -gt $Right[$i]) { return 1 }
    }
    return 0
}

# Geeft de reden als het adres of blok een bereik van het platform raakt (ook gedeeltelijk), anders $null.
function Get-RisePlatformConflict {
    param([Parameter(Mandatory)] [string] $Address)

    if ($null -eq $script:RisePlatformRangeCache) {
        $cache = New-Object System.Collections.Generic.List[object]
        foreach ($entry in $script:RisePlatformRanges) {
            $range = Get-RiseAddressRange -Text $entry.Cidr
            $cache.Add([pscustomobject]@{ Length = $range.Length; Start = $range.Start; End = $range.End; Reason = $entry.Reason })
        }
        $script:RisePlatformRangeCache = $cache.ToArray()
    }
    $candidate = Get-RiseAddressRange -Text $Address
    foreach ($platform in $script:RisePlatformRangeCache) {
        if ($platform.Length -ne $candidate.Length) { continue }
        if ((Compare-RiseAddressBytes -Left $candidate.Start -Right $platform.End) -le 0 -and
            (Compare-RiseAddressBytes -Left $platform.Start -Right $candidate.End) -le 0) {
            return $platform.Reason
        }
    }
    return $null
}

# Geeft de reden als het adres (of blok) een bereik van het platform raakt, of -Strict: ook een bereik dat geen publiek
# internet is (prive, gedeeld, multicast, documentatie). Een adres dat niet te lezen is, telt als conflict. Zonder conflict $null.
function Get-RiseAddressConflict {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Address,
        [switch] $Strict
    )

    $text = ConvertTo-RiseAddressText -Text $Address -AllowPrefix
    if ($null -eq $text) { return "het adres '$Address' is niet te lezen" }
    $reason = Get-RisePlatformConflict -Address $text
    if ($null -ne $reason) { return $reason }
    if (-not $Strict) { return $null }

    if ($null -eq $script:RiseNonPublicRangeCache) {
        $cache = New-Object System.Collections.Generic.List[object]
        foreach ($entry in $script:RiseNonPublicRanges) {
            $range = Get-RiseAddressRange -Text $entry.Cidr
            $cache.Add([pscustomobject]@{ Length = $range.Length; Start = $range.Start; End = $range.End; Reason = $entry.Reason })
        }
        $script:RiseNonPublicRangeCache = $cache.ToArray()
    }
    $candidate = Get-RiseAddressRange -Text $text
    foreach ($range in $script:RiseNonPublicRangeCache) {
        if ($range.Length -ne $candidate.Length) { continue }
        if ((Compare-RiseAddressBytes -Left $candidate.Start -Right $range.End) -le 0 -and
            (Compare-RiseAddressBytes -Left $range.Start -Right $candidate.End) -le 0) {
            return $range.Reason
        }
    }
    return $null
}

# Het ID van het trefwoord van een host: een vaste GUID tussen accolades (de cmdlet eist accolades), afgeleid van de
# hostnaam. Dezelfde host geeft altijd hetzelfde ID, dus een tweede keer toepassen maakt geen tweede trefwoord en de probe
# kan het ID uit state\firewall-expected.json terugvinden. Het ID is geen geheim en geen echt GUID-versienummer.
function Get-RiseKeywordId {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $HostName)

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = $sha.ComputeHash([System.Text.Encoding]::ASCII.GetBytes('rise-keyword:' + $HostName.ToLowerInvariant())) }
    finally { $sha.Dispose() }
    $bytes = New-Object 'byte[]' 16
    [System.Array]::Copy($hash, 0, $bytes, 0, 16)
    $guid = New-Object System.Guid -ArgumentList (, $bytes)
    return ('{' + $guid.ToString('D').ToUpperInvariant() + '}')
}

# base.json is het enige bestand dat het platform mag noemen. Een bestand met die naam in een map packs telt niet mee.
function Test-RiseBaseFirewallRule {
    param([Parameter(Mandatory)] [object] $Rule)

    return ($Rule.source -ceq 'base.json' -and [string]::IsNullOrEmpty([string] $Rule.pack))
}

# Standaard dicht beschermt niet tegen een expliciete toestemming. Daarom mag een regel buiten base.json het platform
# nooit noemen, en ook niet zo ruim zijn dat ze het platform insluit.
function Assert-RiseRuleAvoidsPlatform {
    param(
        [Parameter(Mandatory)] [object] $Rule,
        [Parameter(Mandatory)] [string] $Context
    )

    if (Test-RiseBaseFirewallRule -Rule $Rule) { return }
    $where = "$Context ($($Rule.name))"
    foreach ($literal in $Rule.remoteAddresses) {
        $reason = Get-RisePlatformConflict -Address $literal
        if ($null -ne $reason) {
            throw "${where}: het adres $literal raakt $reason. Alleen base.json noemt het platform; een regel van een pakket of van Edge mag dat nooit."
        }
    }
    if ($Rule.action -ceq 'Allow' -and $Rule.remoteAddresses.Count -eq 0 -and $Rule.hosts.Count -eq 0) {
        throw "${where}: een toestemming van een pakket of van Edge noemt hosts of adressen. Zonder die lijst geldt ze voor elk adres en dus ook voor de metadata-service en de WireServer."
    }
}

# Een toestemming voor SYSTEM (localUser) is alleen voor base.json. Een pakket of Edge bindt een toestemming aan een
# service of aan het eigen programma: een toestemming voor SYSTEM zou ook de services van Windows laten passen.
function Assert-RiseRuleBinding {
    param(
        [Parameter(Mandatory)] [object] $Rule,
        [Parameter(Mandatory)] [string] $Context
    )

    if ($Rule.action -cne 'Allow' -or $null -eq $Rule.localUser) { return }
    if (Test-RiseBaseFirewallRule -Rule $Rule) { return }
    throw "$Context ($($Rule.name)): localUser bij een toestemming is alleen voor base.json; een regel van een pakket of van Edge noemt een service of het eigen programma."
}

function ConvertTo-RiseFirewallRule {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowNull()] [object] $InputObject,
        [Parameter(Mandatory)] [string] $Context,
        [switch] $Strict
    )

    if ($null -eq $InputObject) { throw "${Context}: de regel is leeg." }
    $names = @(Get-RiseMemberName -InputObject $InputObject)
    if ($Strict) {
        $known = @('name', 'description', 'action', 'direction', 'protocol', 'remoteAddresses', 'hosts', 'remotePorts', 'service', 'program', 'localUser')
        foreach ($member in $names) {
            if ($known -cnotcontains $member) { throw "${Context}: onbekende eigenschap '$member'." }
        }
    }
    foreach ($required in @('name', 'action', 'direction', 'protocol')) {
        if ($names -cnotcontains $required) { throw "${Context}: de eigenschap '$required' ontbreekt." }
    }

    $ruleName = Get-RiseMemberValue -InputObject $InputObject -Name 'name'
    if ($ruleName -isnot [string] -or $ruleName -cnotmatch '^rise-[a-z0-9-]{1,100}\z') {
        throw "${Context}: een regelnaam begint met rise- en bestaat daarna uit kleine letters, cijfers en streepjes (1 tot 100 tekens)."
    }
    $where = "$Context ($ruleName)"

    $description = Get-RiseOptionalMember -InputObject $InputObject -Names $names -Name 'description'
    if ($null -ne $description) {
        if ($description -isnot [string] -or $description.Length -gt 200) { throw "${where}: description is een tekst van hoogstens 200 tekens." }
    }
    $action = Get-RiseMemberValue -InputObject $InputObject -Name 'action'
    if ($action -isnot [string] -or @('Allow', 'Block') -cnotcontains $action) { throw "${where}: action is Allow of Block." }
    $direction = Get-RiseMemberValue -InputObject $InputObject -Name 'direction'
    if ($direction -isnot [string] -or @('Outbound', 'Inbound') -cnotcontains $direction) { throw "${where}: direction is Outbound of Inbound." }
    $protocol = Get-RiseMemberValue -InputObject $InputObject -Name 'protocol'
    if ($protocol -isnot [string] -or @('TCP', 'UDP', 'Any') -cnotcontains $protocol) { throw "${where}: protocol is TCP, UDP of Any." }

    $addressItems = Get-RiseOptionalList -InputObject $InputObject -Names $names -Name 'remoteAddresses' -Max 50 -Where $where
    $addresses = New-Object System.Collections.Generic.List[string]
    foreach ($item in $addressItems) {
        $text = $null
        if ($item -is [string]) { $text = ConvertTo-RiseAddressText -Text $item -AllowPrefix }
        if ($null -eq $text) { throw "${where}: '$item' is geen IP-adres of CIDR-blok." }
        $addresses.Add($text)
    }
    $hostItems = Get-RiseOptionalList -InputObject $InputObject -Names $names -Name 'hosts' -Max 50 -Where $where
    $hostList = New-Object System.Collections.Generic.List[string]
    foreach ($item in $hostItems) {
        try { $hostList.Add((ConvertTo-RiseSiteHost -Site $item)) }
        catch { throw "${where}: hosts: $($_.Exception.Message)" }
    }
    $portItems = Get-RiseOptionalList -InputObject $InputObject -Names $names -Name 'remotePorts' -Max 20 -Where $where
    $ports = New-Object System.Collections.Generic.List[int]
    foreach ($item in $portItems) {
        $port = [int] (ConvertTo-RiseIntegerValue -Value $item -Max ([decimal] 65535) -What "${where}: remotePorts")
        if ($port -lt 1) { throw "${where}: een poort ligt tussen 1 en 65535." }
        $ports.Add($port)
    }
    if ($ports.Count -gt 0 -and $protocol -ceq 'Any') { throw "${where}: poorten horen bij TCP of UDP, niet bij Any." }

    $service = Get-RiseOptionalMember -InputObject $InputObject -Names $names -Name 'service'
    if ($null -ne $service) {
        if ($service -isnot [string] -or $service -cnotmatch '^[^\s\\/*?"<>|]{1,100}\z') {
            throw "${where}: service is de korte naam van een Windows-service, of null."
        }
    }
    $program = Get-RiseOptionalMember -InputObject $InputObject -Names $names -Name 'program'
    if ($null -ne $program) {
        if ($program -isnot [string] -or $program.Length -gt 260 -or
            $program -cnotmatch '^([A-Za-z]:\\|%[A-Za-z0-9_()]+%\\)[^*?"<>|]+\z') {
            throw "${where}: program is een volledig pad zonder jokertekens, of null."
        }
        if ($program -cmatch '(^|\\)\.\.(\\|\z)') { throw "${where}: program mag geen .. bevatten." }
        $leaf = [System.IO.Path]::GetFileName($program).ToLowerInvariant()
        if ($script:RiseRefusedPrograms -contains $leaf) {
            throw "${where}: een regel voor $leaf is niet toegestaan. Bind aan een service of aan het eigen programma."
        }
    }
    $localUser = Get-RiseOptionalMember -InputObject $InputObject -Names $names -Name 'localUser'
    if ($null -ne $localUser) {
        if ($localUser -isnot [string] -or $localUser.Length -lt 1 -or $localUser.Length -gt 100) {
            throw "${where}: localUser is een tekst van 1 tot 100 tekens, of null."
        }
        if ($action -ceq 'Allow' -and $localUser -cne $script:RiseSystemSddl) {
            throw "${where}: localUser bij een toestemming is alleen de SDDL van SYSTEM ($($script:RiseSystemSddl)); een andere waarde hoort alleen bij een blokregel."
        }
    }

    if ($null -ne $service -and $null -ne $program) { throw "${where}: kies een service of een programma, niet allebei." }
    if ($action -ceq 'Allow' -and $null -ne $localUser -and ($null -ne $service -or $null -ne $program)) {
        throw "${where}: een toestemming voor SYSTEM (localUser) noemt geen service en geen programma."
    }
    if ($action -ceq 'Allow' -and $null -eq $service -and $null -eq $program -and $null -eq $localUser) {
        throw "${where}: een toestemming noemt een service of een programma (of, alleen in base.json, SYSTEM via localUser). Zonder die binding geldt ze voor elk programma, ook voor dat van een student."
    }

    $packName = $null
    $sourceName = $null
    if ($names -ccontains 'pack') { $packName = Get-RiseMemberValue -InputObject $InputObject -Name 'pack' }
    if ($names -ccontains 'source') { $sourceName = Get-RiseMemberValue -InputObject $InputObject -Name 'source' }
    # strict: alleen voor de regels die RISE zelf maakt uit het profiel (rise-net-*); een regelbestand kent het niet (-Strict
    # weigert het als onbekende eigenschap). Het adres van zo'n regel mag nooit een prive- of platformadres zijn.
    $isStrict = $false
    if ($names -ccontains 'strict') {
        $strictValue = Get-RiseMemberValue -InputObject $InputObject -Name 'strict'
        if ($strictValue -isnot [bool]) { throw "${where}: strict is true of false." }
        $isStrict = [bool] $strictValue
    }
    $descriptionText = ''
    if ($null -ne $description) { $descriptionText = $description }

    return [pscustomobject]@{
        name = $ruleName
        description = $descriptionText
        action = $action
        direction = $direction
        protocol = $protocol
        remoteAddresses = $addresses.ToArray()
        hosts = $hostList.ToArray()
        remotePorts = $ports.ToArray()
        service = $service
        program = $program
        localUser = $localUser
        pack = $packName
        source = $sourceName
        strict = $isStrict
    }
}

function Get-RiseFirewallRules {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Directory,
        [string[]] $Name
    )

    $directoryFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Directory)
    $files = Get-RiseJsonFileList -Directory $Directory
    $isPackFolder = ([System.IO.Path]::GetFileName($directoryFull.TrimEnd('\')) -ieq 'packs')

    if ($PSBoundParameters.ContainsKey('Name')) {
        $selected = New-Object System.Collections.Generic.List[string]
        foreach ($wanted in $Name) {
            $match = $null
            foreach ($file in $files) {
                if ([System.IO.Path]::GetFileNameWithoutExtension($file) -ieq $wanted) { $match = $file }
            }
            if ($null -eq $match) { throw "Geen regelbestand met de naam '$wanted' in $Directory." }
            if (-not $selected.Contains($match)) { $selected.Add($match) }
        }
        $files = $selected.ToArray()
    }

    $all = New-Object System.Collections.Generic.List[object]
    $seen = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($file in $files) {
        $fileName = [System.IO.Path]::GetFileName($file)
        $document = Read-RiseJsonFile -Path $file
        $members = @(Get-RiseMemberName -InputObject $document)
        foreach ($member in $members) {
            if (@('schemaVersion', 'rules') -cnotcontains $member) { throw "${fileName}: onbekende eigenschap '$member'." }
        }
        foreach ($required in @('schemaVersion', 'rules')) {
            if ($members -cnotcontains $required) { throw "${fileName}: de eigenschap '$required' ontbreekt." }
        }
        $version = $document.schemaVersion
        if (-not (($version -is [int] -or $version -is [long]) -and $version -eq 1)) { throw "${fileName}: schemaVersion moet 1 zijn." }
        $rules = $document.rules
        if ($rules -isnot [System.Array]) { throw "${fileName}: rules moet een lijst zijn." }
        if ($rules.Count -gt 500) { throw "${fileName}: er staan meer dan 500 regels in." }

        $packName = $null
        if ($isPackFolder) { $packName = [System.IO.Path]::GetFileNameWithoutExtension($file) }
        $index = 0
        foreach ($item in $rules) {
            $index++
            $rule = ConvertTo-RiseFirewallRule -InputObject $item -Context "${fileName}, regel $index" -Strict
            if ($seen.ContainsKey($rule.name)) {
                throw "De regelnaam $($rule.name) staat in $($seen[$rule.name]) en in $fileName."
            }
            $seen.Add($rule.name, $fileName)
            $rule.pack = $packName
            $rule.source = $fileName
            Assert-RiseRuleAvoidsPlatform -Rule $rule -Context "${fileName}, regel $index"
            Assert-RiseRuleBinding -Rule $rule -Context "${fileName}, regel $index"
            $all.Add($rule)
        }
    }
    return $all.ToArray()
}

function Get-RiseEdgeFirewallRules {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyCollection()] [string[]] $Sites,
        [string] $Program = $script:RiseEdgeProgram
    )

    $hostList = Get-RiseSiteHostList -Sites $Sites
    $rules = New-Object System.Collections.Generic.List[object]
    $number = 0
    for ($start = 0; $start -lt $hostList.Count; $start += 50) {
        $number++
        $count = [math]::Min(50, $hostList.Count - $start)
        $chunk = New-Object 'string[]' $count
        [System.Array]::Copy($hostList, $start, $chunk, 0, $count)
        $raw = [pscustomobject]@{
            name = "rise-edge-sites-$number"
            description = 'Edge mag de websites van het profiel bereiken (https).'
            action = 'Allow'
            direction = 'Outbound'
            protocol = 'TCP'
            hosts = $chunk
            remotePorts = @(443)
            program = $Program
        }
        $rules.Add((ConvertTo-RiseFirewallRule -InputObject $raw -Context "Edge-regel $number"))
    }
    return $rules.ToArray()
}

# ---------------------------------------------------------------------------
# Firewallplan: een geordende lijst met stappen die niet van de machine afhangt
# ---------------------------------------------------------------------------

function Resolve-RiseHostAddress {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $HostName)

    $result = New-Object System.Collections.Generic.List[string]
    foreach ($address in [System.Net.Dns]::GetHostAddresses($HostName)) {
        if ($address.IsIPv6LinkLocal -or $address.IsIPv6SiteLocal) { continue }
        $result.Add($address.ToString())
    }
    return $result.ToArray()
}

function Resolve-RiseHostForPlan {
    param(
        [Parameter(Mandatory)] [string] $HostName,
        [Parameter(Mandatory)] [scriptblock] $Resolver,
        [Parameter(Mandatory)] [hashtable] $Cache
    )

    if ($Cache.ContainsKey($HostName)) { return $Cache[$HostName] }
    $reason = $null
    $raw = @()
    try { $raw = @(& $Resolver $HostName) }
    catch { $reason = $_.Exception.Message }

    $addresses = New-Object System.Collections.Generic.List[string]
    foreach ($item in $raw) {
        if ($null -eq $item) { continue }
        $text = ConvertTo-RiseAddressText -Text ([string] $item)
        if ($null -eq $text) { throw "De resolver gaf voor '$HostName' geen geldig adres: '$item'." }
        $ip = [System.Net.IPAddress]::Parse($text)
        if ($ip.Equals([System.Net.IPAddress]::Any) -or $ip.Equals([System.Net.IPAddress]::IPv6Any)) { continue }
        if (-not $addresses.Contains($text)) { $addresses.Add($text) }
    }
    if ($addresses.Count -eq 0 -and $null -eq $reason) { $reason = 'de resolver gaf geen adres' }
    $result = [pscustomobject]@{ Addresses = $addresses.ToArray(); Reason = $reason }
    $Cache[$HostName] = $result
    return $result
}

function Get-RiseFirewallPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Rules,
        [scriptblock] $Resolver,
        [Alias('Packs')] [string[]] $ProfileApps,
        [switch] $SkipUnresolved
    )

    $normalized = New-Object System.Collections.Generic.List[object]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $index = 0
    foreach ($item in $Rules) {
        $index++
        $rule = ConvertTo-RiseFirewallRule -InputObject $item -Context "regel $index"
        if (-not $seen.Add($rule.name)) { throw "De regelnaam $($rule.name) komt twee keer voor." }
        Assert-RiseRuleAvoidsPlatform -Rule $rule -Context "regel $index"
        Assert-RiseRuleBinding -Rule $rule -Context "regel $index"
        if ($PSBoundParameters.ContainsKey('ProfileApps') -and -not [string]::IsNullOrEmpty($rule.pack)) {
            if (@($ProfileApps) -notcontains $rule.pack) { continue }
        }
        $normalized.Add($rule)
    }
    # Een vaste volgorde op naam, ongeacht de volgorde van de invoer.
    $sorted = New-Object 'System.Collections.Generic.SortedDictionary[string,object]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($rule in $normalized) { $sorted.Add($rule.name, $rule) }

    # De volgorde is vast en veilig: eerst de eigen regels (er is dan nog geen standaard dicht), dan de vreemde regels weg en
    # pas als laatste uitgaand en inkomend standaard dicht. Een fout of een mislukte controle daarna draait alles terug
    # (Invoke-RiseFirewallPlan met een momentopname); de VM blijft dan bereikbaar.
    $plan = New-Object System.Collections.Generic.List[object]
    $plan.Add([pscustomobject]@{ Operation = 'RemoveRiseRules'; Name = 'rise-*' })

    $cache = @{}
    $invariant = [System.Globalization.CultureInfo]::InvariantCulture
    # Een host wordt een trefwoord (Windows Firewall dynamic keyword met AutoResolve): Windows zet de naam zelf om naar de adressen
    # die het DNS-antwoord geeft, ook als die later wisselen (een site achter een CDN). De omzetting hierboven (Resolver) blijft
    # alleen een controle vooraf: een host zonder adres of met een adres dat niet mag, stopt het plan.
    $keywordHosts = New-Object 'System.Collections.Generic.SortedDictionary[string,bool]' ([System.StringComparer]::Ordinal)
    $ruleSteps = New-Object System.Collections.Generic.List[object]
    foreach ($rule in $sorted.Values) {
        $addresses = New-Object 'System.Collections.Generic.SortedSet[string]' ([System.StringComparer]::Ordinal)
        foreach ($literal in $rule.remoteAddresses) {
            if ($rule.strict) {
                $reason = Get-RiseAddressConflict -Address $literal -Strict
                if ($null -ne $reason) {
                    throw "Regel $($rule.name): het adres $literal is $reason. Een eindpunt van het profiel mag geen prive- of platformadres bereiken. Er is niets toegepast."
                }
            }
            [void] $addresses.Add($literal)
        }
        $problems = New-Object System.Collections.Generic.List[string]
        $usableHosts = New-Object 'System.Collections.Generic.SortedSet[string]' ([System.StringComparer]::Ordinal)
        if ($rule.hosts.Count -gt 0) {
            if ($null -eq $Resolver) { throw "Regel $($rule.name) heeft hosts, maar er is geen resolver opgegeven." }
            foreach ($hostName in $rule.hosts) {
                $resolved = Resolve-RiseHostForPlan -HostName $hostName -Resolver $Resolver -Cache $cache
                foreach ($address in $resolved.Addresses) {
                    if (-not (Test-RiseBaseFirewallRule -Rule $rule)) {
                        $reason = Get-RisePlatformConflict -Address $address
                        if ($null -ne $reason) {
                            throw "Regel $($rule.name): de host $hostName is omgezet naar $address en dat raakt $reason. Een regel van een pakket of van Edge mag het platform nooit noemen. Er is niets toegepast."
                        }
                    }
                    if ($rule.strict) {
                        $reason = Get-RiseAddressConflict -Address $address -Strict
                        if ($null -ne $reason) {
                            throw "Regel $($rule.name): de host $hostName is omgezet naar $address en dat is $reason. Een eindpunt van het profiel mag geen prive- of platformadres bereiken. Er is niets toegepast."
                        }
                    }
                }
                if ($resolved.Addresses.Count -eq 0) { $problems.Add("host $hostName ($($resolved.Reason))") }
                else { [void] $usableHosts.Add($hostName) }
            }
        }
        if ($problems.Count -gt 0 -and -not $SkipUnresolved) {
            throw "Regel $($rule.name): geen adres voor $($problems -join ', '). Gebruik -SkipUnresolved om zulke hosts over te slaan."
        }
        foreach ($problem in $problems) {
            $ruleSteps.Add([pscustomobject]@{ Operation = 'Warning'; Name = $rule.name; Message = "Geen adres voor $problem." })
        }
        if ($rule.hosts.Count -gt 0 -and $usableHosts.Count -eq 0 -and $addresses.Count -eq 0) {
            $ruleSteps.Add([pscustomobject]@{ Operation = 'SkipRule'; Name = $rule.name; Reason = 'geen adres voor de hosts' })
            continue
        }

        $ports = New-Object System.Collections.Generic.List[string]
        foreach ($port in @($rule.remotePorts | Sort-Object)) { $ports.Add(([int] $port).ToString($invariant)) }
        $keywordIds = New-Object 'System.Collections.Generic.SortedSet[string]' ([System.StringComparer]::Ordinal)
        foreach ($hostName in $usableHosts) {
            [void] $keywordIds.Add((Get-RiseKeywordId -HostName $hostName))
            if (-not $keywordHosts.ContainsKey($hostName)) { $keywordHosts[$hostName] = $false }
            if ($rule.strict) { $keywordHosts[$hostName] = $true }
        }
        $ruleSteps.Add([pscustomobject]@{
                Operation = 'CreateRule'
                Name = $rule.name
                DisplayName = $rule.name
                Description = $rule.description
                Direction = $rule.direction
                Action = $rule.action
                Protocol = $rule.protocol
                RemoteAddress = [string[]] @($addresses)
                RemoteKeywordId = [string[]] @($keywordIds)
                RemotePort = $ports.ToArray()
                Service = $rule.service
                Program = $rule.program
                LocalUser = $rule.localUser
                Hosts = [string[]] @($usableHosts)
                Profile = 'Any'
                Enabled = 'True'
            })
    }
    foreach ($keywordHost in $keywordHosts.Keys) {
        $plan.Add([pscustomobject]@{
                Operation = 'CreateKeyword'
                Name = $keywordHost
                Keyword = $keywordHost
                Id = (Get-RiseKeywordId -HostName $keywordHost)
                AutoResolve = 'True'
                Strict = [bool] $keywordHosts[$keywordHost]
            })
    }
    foreach ($ruleStep in $ruleSteps) { $plan.Add($ruleStep) }
    $plan.Add([pscustomobject]@{ Operation = 'RemoveForeignRules'; Name = '*'; Except = 'rise-*' })
    foreach ($profileName in @('Domain', 'Private', 'Public')) {
        $plan.Add([pscustomobject]@{
                Operation = 'SetProfile'
                Name = $profileName
                Enabled = 'True'
                DefaultInboundAction = 'Block'
                DefaultOutboundAction = 'Block'
            })
    }
    return $plan.ToArray()
}

# ---------------------------------------------------------------------------
# Een plan tonen of toepassen
# ---------------------------------------------------------------------------

# Een eigenschap van een stap als lijst met teksten; leeg als de stap haar niet heeft (een plan van een oudere aanroeper kent
# RemoteKeywordId niet).
function Get-RiseStepList {
    param(
        [Parameter(Mandatory)] [object] $Step,
        [Parameter(Mandatory)] [string] $Name
    )

    $items = New-Object System.Collections.Generic.List[string]
    if (@(Get-RiseMemberName -InputObject $Step) -ccontains $Name) {
        $value = Get-RiseMemberValue -InputObject $Step -Name $Name
        if ($null -ne $value) {
            foreach ($item in @($value)) {
                if ($null -ne $item) { $items.Add([string] $item) }
            }
        }
    }
    return , $items.ToArray()
}

function Test-RiseFirewallStep {
    param([Parameter(Mandatory)] [AllowNull()] [object] $Step)

    if ($null -eq $Step) { throw 'Het plan bevat een lege stap.' }
    $names = @(Get-RiseMemberName -InputObject $Step)
    if ($names -cnotcontains 'Operation') { throw 'Een stap in het plan heeft geen Operation.' }
    $operation = [string] (Get-RiseMemberValue -InputObject $Step -Name 'Operation')
    $needed = @()
    switch -CaseSensitive ($operation) {
        'SetProfile' { $needed = @('Name', 'Enabled', 'DefaultInboundAction', 'DefaultOutboundAction') }
        'RemoveForeignRules' { $needed = @('Name', 'Except') }
        'RemoveRiseRules' { $needed = @('Name') }
        'CreateKeyword' { $needed = @('Name', 'Keyword', 'Id', 'AutoResolve', 'Strict') }
        'CreateRule' {
            $needed = @('Name', 'DisplayName', 'Description', 'Direction', 'Action', 'Protocol',
                'RemoteAddress', 'RemotePort', 'Service', 'Program', 'LocalUser', 'Profile', 'Enabled')
        }
        'SkipRule' { $needed = @('Name', 'Reason') }
        'Warning' { $needed = @('Name', 'Message') }
        default { throw "Onbekende stap in het plan: '$operation'." }
    }
    foreach ($member in $needed) {
        if ($names -cnotcontains $member) { throw "De stap $operation mist de eigenschap $member." }
    }

    if ($operation -ceq 'CreateKeyword') {
        if ([string] $Step.Id -cnotmatch $script:RiseKeywordIdPattern) { throw "CreateKeyword: het ID '$($Step.Id)' is geen GUID tussen accolades." }
        if ([string] $Step.Keyword -cnotmatch '^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?\z') { throw "CreateKeyword: het trefwoord '$($Step.Keyword)' is geen hostnaam zonder jokerteken." }
        if ([string] $Step.Name -cne [string] $Step.Keyword) { throw 'CreateKeyword: Name is het trefwoord zelf.' }
        if ([string] $Step.AutoResolve -cne 'True') { throw 'CreateKeyword: AutoResolve is True (een host is een naam die Windows zelf omzet).' }
        if ($Step.Strict -isnot [bool]) { throw 'CreateKeyword: Strict is true of false.' }
    }
    if ($operation -ceq 'CreateRule' -and $names -ccontains 'RemoteKeywordId') {
        $keywordIds = @($Step.RemoteKeywordId)
        if ($keywordIds.Count -gt 50) { throw 'CreateRule: een regel noemt hoogstens 50 trefwoorden.' }
        foreach ($keywordId in $keywordIds) {
            if ([string] $keywordId -cnotmatch $script:RiseKeywordIdPattern) { throw "CreateRule: het trefwoord-ID '$keywordId' is geen GUID tussen accolades." }
        }
    }
    if ($operation -ceq 'SetProfile') {
        if (@('Domain', 'Private', 'Public') -cnotcontains [string] $Step.Name) { throw 'SetProfile: Name is Domain, Private of Public.' }
        if (@('True', 'False') -cnotcontains [string] $Step.Enabled) { throw 'SetProfile: Enabled is True of False.' }
        foreach ($member in @('DefaultInboundAction', 'DefaultOutboundAction')) {
            if (@('Block', 'Allow', 'NotConfigured') -cnotcontains [string] $Step.$member) {
                throw "SetProfile: $member is Block, Allow of NotConfigured."
            }
        }
    }
    if ($operation -ceq 'CreateRule') {
        if ([string] $Step.Name -cnotmatch '^rise-[a-z0-9-]{1,100}\z') { throw "CreateRule: de regelnaam '$($Step.Name)' begint niet met rise-." }
        if (@('Outbound', 'Inbound') -cnotcontains [string] $Step.Direction) { throw 'CreateRule: Direction is Outbound of Inbound.' }
        if (@('Allow', 'Block') -cnotcontains [string] $Step.Action) { throw 'CreateRule: Action is Allow of Block.' }
        if (@('TCP', 'UDP', 'Any') -cnotcontains [string] $Step.Protocol) { throw 'CreateRule: Protocol is TCP, UDP of Any.' }
        if ([string] $Step.Action -ceq 'Allow' -and -not [string]::IsNullOrEmpty([string] $Step.LocalUser)) {
            if ([string] $Step.LocalUser -cne $script:RiseSystemSddl) { throw 'CreateRule: LocalUser bij een toestemming is alleen de SDDL van SYSTEM.' }
            if (-not [string]::IsNullOrEmpty([string] $Step.Service) -or -not [string]::IsNullOrEmpty([string] $Step.Program)) {
                throw 'CreateRule: een toestemming voor SYSTEM noemt geen service en geen programma.'
            }
        }
    }
}

function Assert-RiseFirewallPlanAllowed {
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Plan,
        [string[]] $OnlySteps
    )

    foreach ($step in $Plan) {
        Test-RiseFirewallStep -Step $step
        if ($null -ne $OnlySteps -and $OnlySteps -notcontains [string] $step.Operation) {
            throw ("Het plan bevat de stap $($step.Operation) ($($step.Name)), en -OnlySteps staat alleen toe: " +
                ($OnlySteps -join ', ') + '. Er is niets toegepast.')
        }
    }
}

function Get-RiseFirewallStepText {
    param([Parameter(Mandatory)] [object] $Step)

    switch -CaseSensitive ([string] $Step.Operation) {
        'SetProfile' {
            return "Profiel $($Step.Name): Enabled=$($Step.Enabled), DefaultInboundAction=$($Step.DefaultInboundAction), DefaultOutboundAction=$($Step.DefaultOutboundAction)"
        }
        'RemoveForeignRules' {
            return "Verwijder (of zet uit) elke firewallregel waarvan de naam niet met 'rise-' begint"
        }
        'RemoveRiseRules' {
            return "Verwijder bestaande regels die met 'rise-' beginnen, zodat ze opnieuw worden gemaakt"
        }
        'CreateKeyword' {
            return "Maak trefwoord $($Step.Keyword) ($($Step.Id)): Windows zet de naam zelf om naar adressen (AutoResolve)"
        }
        'CreateRule' {
            $remote = 'naar elk adres'
            $remoteParts = New-Object System.Collections.Generic.List[string]
            if (@($Step.RemoteAddress).Count -gt 0) { $remoteParts.Add((@($Step.RemoteAddress) -join ',')) }
            $hostNames = Get-RiseStepList -Step $Step -Name 'Hosts'
            if ((Get-RiseStepList -Step $Step -Name 'RemoteKeywordId').Count -gt 0) {
                $keywordText = 'trefwoord'
                if ($hostNames.Count -gt 0) { $keywordText = 'trefwoord ' + ($hostNames -join ',') }
                $remoteParts.Add($keywordText)
            }
            if ($remoteParts.Count -gt 0) { $remote = 'naar ' + ($remoteParts -join ' en ') }
            $ports = 'op elke poort'
            if (@($Step.RemotePort).Count -gt 0) { $ports = 'op poort ' + (@($Step.RemotePort) -join ',') }
            $binding = 'voor elk programma'
            if ($Step.Service) { $binding = "voor service $($Step.Service)" }
            elseif ($Step.Program) { $binding = "voor programma $($Step.Program)" }
            elseif ($Step.LocalUser -ceq $script:RiseSystemSddl) { $binding = 'voor SYSTEM' }
            elseif ($Step.LocalUser) { $binding = "voor gebruiker $($Step.LocalUser)" }
            return "Maak regel $($Step.Name): $($Step.Action) $($Step.Direction) $($Step.Protocol) $remote $ports $binding"
        }
        'SkipRule' { return "Sla regel $($Step.Name) over: $($Step.Reason)" }
        'Warning' { return "Waarschuwing bij regel $($Step.Name): $($Step.Message)" }
        default { throw "Onbekende stap in het plan: '$($Step.Operation)'." }
    }
}

function New-RiseFirewallBackend {
    # De enige plek waar de NetSecurity-cmdlets en netsh worden aangeroepen.
    return @{
        SetProfile = { param([hashtable] $Parameters) Set-NetFirewallProfile @Parameters -ErrorAction Stop }
        GetProfiles = {
            Get-NetFirewallProfile -PolicyStore PersistentStore -ErrorAction Stop | ForEach-Object {
                [pscustomobject]@{
                    Name = [string] $_.Name
                    Enabled = [string] $_.Enabled
                    DefaultInboundAction = [string] $_.DefaultInboundAction
                    DefaultOutboundAction = [string] $_.DefaultOutboundAction
                }
            }
        }
        GetRules = { Get-NetFirewallRule -ErrorAction Stop }
        RemoveRule = { param($Rule) $Rule | Remove-NetFirewallRule -ErrorAction Stop }
        DisableRule = { param($Rule) $Rule | Disable-NetFirewallRule -ErrorAction Stop }
        NewRule = { param([hashtable] $Parameters) New-NetFirewallRule @Parameters -ErrorAction Stop | Out-Null }
        GetKeywords = {
            Get-NetFirewallDynamicKeywordAddress -All -ErrorAction Stop | ForEach-Object {
                [pscustomobject]@{ Id = [string] $_.Id; Keyword = [string] $_.Keyword; AutoResolve = [bool] $_.AutoResolve }
            }
        }
        NewKeyword = {
            param([string] $Id, [string] $Keyword)
            New-NetFirewallDynamicKeywordAddress -Id $Id -Keyword $Keyword -AutoResolve $true -ErrorAction Stop | Out-Null
        }
        RemoveKeyword = { param([string] $Id) Remove-NetFirewallDynamicKeywordAddress -Id $Id -ErrorAction Stop }
        Export = { param([string] $Path) Invoke-RiseNetsh -Arguments @('advfirewall', 'export', $Path) }
        Import = { param([string] $Path) Invoke-RiseNetsh -Arguments @('advfirewall', 'import', $Path) }
        Discard = { param([string] $Path) if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force -ErrorAction Stop } }
    }
}

# netsh advfirewall export en import (Learn: netsh advfirewall): de momentopname van het beleid van de firewall en het
# terugzetten ervan. Alleen de backend roept dit aan.
function Invoke-RiseNetsh {
    param([Parameter(Mandatory)] [string[]] $Arguments)

    $folder = 'System32'
    if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) { $folder = 'Sysnative' }
    $netsh = Join-Path (Join-Path $env:SystemRoot $folder) 'netsh.exe'
    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(& $netsh @Arguments 2>&1)
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
    }
    if ($exitCode -ne 0) {
        $text = (@($output | ForEach-Object { ([string] $_).Trim() }) -join ' ')
        if ($text.Length -gt 120) { $text = $text.Substring(0, 120) }
        throw ('netsh ' + ($Arguments[0..1] -join ' ') + ' gaf code ' + $exitCode + ': ' + $text)
    }
}

function Invoke-RiseFirewallStep {
    param(
        [Parameter(Mandatory)] [object] $Step,
        [Parameter(Mandatory)] [hashtable] $Backend
    )

    switch -CaseSensitive ([string] $Step.Operation) {
        'SetProfile' {
            $parameters = @{
                Name = [string] $Step.Name
                Enabled = [string] $Step.Enabled
                DefaultInboundAction = [string] $Step.DefaultInboundAction
                DefaultOutboundAction = [string] $Step.DefaultOutboundAction
            }
            & $Backend.SetProfile $parameters
        }
        'RemoveForeignRules' {
            $failed = New-Object System.Collections.Generic.List[string]
            foreach ($rule in @(& $Backend.GetRules)) {
                if ($rule.Name -like 'rise-*') { continue }
                try { & $Backend.RemoveRule $rule }
                catch {
                    try { & $Backend.DisableRule $rule }
                    catch { $failed.Add([string] $rule.Name) }
                }
            }
            if ($failed.Count -gt 0) {
                $first = @($failed | Select-Object -First 5) -join ', '
                throw "Er blijven $($failed.Count) regels staan die niet met rise- beginnen en niet uit te zetten waren, bijvoorbeeld: $first"
            }
        }
        'RemoveRiseRules' {
            foreach ($rule in @(& $Backend.GetRules)) {
                if ($rule.Name -like 'rise-*') { & $Backend.RemoveRule $rule }
            }
        }
        'CreateKeyword' {
            # Idempotent: een trefwoord met hetzelfde ID (een tweede keer toepassen) wordt eerst weggehaald.
            $existing = @(& $Backend.GetKeywords | Where-Object { [string] $_.Id -ieq [string] $Step.Id })
            foreach ($keyword in $existing) { & $Backend.RemoveKeyword ([string] $keyword.Id) }
            & $Backend.NewKeyword ([string] $Step.Id) ([string] $Step.Keyword)
        }
        'CreateRule' {
            $parameters = @{
                Name = [string] $Step.Name
                DisplayName = [string] $Step.DisplayName
                Direction = [string] $Step.Direction
                Action = [string] $Step.Action
                Protocol = [string] $Step.Protocol
                Profile = [string] $Step.Profile
                Enabled = [string] $Step.Enabled
            }
            if (-not [string]::IsNullOrEmpty([string] $Step.Description)) { $parameters.Description = [string] $Step.Description }
            if (@($Step.RemoteAddress).Count -gt 0) { $parameters.RemoteAddress = [string[]] @($Step.RemoteAddress) }
            $keywordIds = Get-RiseStepList -Step $Step -Name 'RemoteKeywordId'
            if ($keywordIds.Count -gt 0) { $parameters.RemoteDynamicKeywordAddresses = [string[]] $keywordIds }
            if (@($Step.RemotePort).Count -gt 0) { $parameters.RemotePort = [string[]] @($Step.RemotePort) }
            if (-not [string]::IsNullOrEmpty([string] $Step.Service)) { $parameters.Service = [string] $Step.Service }
            if (-not [string]::IsNullOrEmpty([string] $Step.Program)) { $parameters.Program = [string] $Step.Program }
            if (-not [string]::IsNullOrEmpty([string] $Step.LocalUser)) { $parameters.LocalUser = [string] $Step.LocalUser }
            & $Backend.NewRule $parameters
        }
        default { }
    }
}

# De codes van een mislukt toepassen van het plan. Ze komen als begin van de foutmelding terug ('code: uitleg'), zodat
# apply-profile.ps1 er een afsluitcode van maakt en first-boot.ps1 een duidelijke reden in de staat zet.
$script:RiseFirewallFailureCodes = @('firewall-agent-unreachable', 'firewall-dns-unreachable', 'firewall-apply-failed', 'firewall-rollback-failed', 'firewall-keyword-empty')

function Get-RiseFirewallFailureCode {
    param([AllowNull()] [string] $Message)

    $text = [string] $Message
    foreach ($code in $script:RiseFirewallFailureCodes) {
        if ($text -ceq $code -or $text.StartsWith($code + ': ', [System.StringComparison]::Ordinal)) { return $code }
    }
    return 'firewall-apply-failed'
}

function ConvertTo-RiseFirewallShortText {
    param([AllowNull()] [string] $Text, [int] $MaxLength = 200)

    $builder = New-Object System.Text.StringBuilder
    foreach ($character in ([string] $Text).ToCharArray()) {
        $code = [int] $character
        if ($code -ge 32 -and $code -le 126) { [void] $builder.Append($character) } else { [void] $builder.Append(' ') }
    }
    $result = $builder.ToString().Trim()
    if ($result.Length -gt $MaxLength) { $result = $result.Substring(0, $MaxLength) }
    return $result
}

# De uitkomst van de controle na het dichtzetten (-Verify) als {Ok, Code, Detail}. Een kale boolean of een leeg antwoord
# telt ook: alleen een uitkomst met Ok gelijk aan true laat de firewall dicht.
function ConvertTo-RiseFirewallVerdict {
    param([AllowNull()] $Result)

    if ($null -eq $Result) {
        return [pscustomobject]@{ Ok = $false; Code = 'firewall-apply-failed'; Detail = 'de controle gaf geen uitkomst' }
    }
    if ($Result -is [bool]) {
        if ($Result) { return [pscustomobject]@{ Ok = $true; Code = $null; Detail = 'ok' } }
        return [pscustomobject]@{ Ok = $false; Code = 'firewall-agent-unreachable'; Detail = 'de controle gaf onwaar' }
    }
    $read = {
        param([string] $Name)
        if ($Result -is [System.Collections.IDictionary]) { return $Result[$Name] }
        $property = $Result.PSObject.Properties[$Name]
        if ($null -eq $property) { return $null }
        return $property.Value
    }
    $ok = ((& $read 'Ok') -is [bool]) -and [bool] (& $read 'Ok')
    $detail = ConvertTo-RiseFirewallShortText -Text ([string] (& $read 'Detail')) -MaxLength 300
    if ($ok) { return [pscustomobject]@{ Ok = $true; Code = $null; Detail = $detail } }
    $code = [string] (& $read 'Code')
    if ($script:RiseFirewallFailureCodes -cnotcontains $code) { $code = 'firewall-agent-unreachable' }
    if ($detail.Length -eq 0) { $detail = 'de controle mislukte' }
    return [pscustomobject]@{ Ok = $false; Code = $code; Detail = $detail }
}

# Zet de firewall terug zoals de momentopname hem had: het beleid terugzetten (netsh import), wat van RISE is en er voor de
# momentopname niet was weghalen (een import kan samenvoegen in plaats van vervangen) en de standaardacties herstellen.
# Geeft de problemen terug; een lege lijst betekent dat alles is teruggezet.
function Restore-RiseFirewallSnapshot {
    param(
        [Parameter(Mandatory)] [hashtable] $Backend,
        [Parameter(Mandatory)] [string] $SnapshotPath,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $NamesBefore,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $ProfilesBefore,
        [AllowEmptyCollection()] [string[]] $CreatedKeywordIds = @(),
        [AllowEmptyCollection()] [string[]] $KeywordIdsBefore = @()
    )

    $problems = New-Object System.Collections.Generic.List[string]
    try { & $Backend.Import $SnapshotPath }
    catch { $problems.Add('terugzetten: ' + (ConvertTo-RiseFirewallShortText -Text $_.Exception.Message -MaxLength 120)) }
    try {
        foreach ($rule in @(& $Backend.GetRules)) {
            $name = [string] $rule.Name
            if ($name -like 'rise-*' -and $NamesBefore -notcontains $name) { & $Backend.RemoveRule $rule }
        }
    }
    catch { $problems.Add('opruimen: ' + (ConvertTo-RiseFirewallShortText -Text $_.Exception.Message -MaxLength 120)) }
    # De trefwoorden die dit plan maakte en er voor de momentopname niet waren. Een trefwoord dat blijft staan is onschadelijk
    # (geen regel verwijst er nog naar), dus een mislukte opruiming telt niet als een mislukt terugdraaien.
    if ($CreatedKeywordIds.Count -gt 0 -and $Backend.ContainsKey('GetKeywords') -and $Backend.ContainsKey('RemoveKeyword')) {
        try {
            foreach ($keyword in @(& $Backend.GetKeywords)) {
                $keywordId = ([string] $keyword.Id).ToUpperInvariant()
                if ($CreatedKeywordIds -contains $keywordId -and $KeywordIdsBefore -notcontains $keywordId) { & $Backend.RemoveKeyword ([string] $keyword.Id) }
            }
        }
        catch { Write-Verbose 'trefwoorden niet opgeruimd' }
    }
    try {
        $now = @(& $Backend.GetProfiles)
        foreach ($before in $ProfilesBefore) {
            $found = @($now | Where-Object { [string] $_.Name -ieq [string] $before.Name })
            $same = ($found.Count -eq 1 -and
                [string] $found[0].Enabled -ieq [string] $before.Enabled -and
                [string] $found[0].DefaultInboundAction -ieq [string] $before.DefaultInboundAction -and
                [string] $found[0].DefaultOutboundAction -ieq [string] $before.DefaultOutboundAction)
            if (-not $same) {
                & $Backend.SetProfile @{
                    Name = [string] $before.Name
                    Enabled = [string] $before.Enabled
                    DefaultInboundAction = [string] $before.DefaultInboundAction
                    DefaultOutboundAction = [string] $before.DefaultOutboundAction
                }
            }
        }
    }
    catch { $problems.Add('profielen: ' + (ConvertTo-RiseFirewallShortText -Text $_.Exception.Message -MaxLength 120)) }
    return $problems.ToArray()
}

# De laatste redding als het terugzetten mislukt: uitgaand weer open op elk profiel, zodat de VM bereikbaar blijft. Geeft het
# aantal profielen terug waarvoor dat niet lukte.
function Open-RiseFirewallOutbound {
    param([Parameter(Mandatory)] [hashtable] $Backend)

    $failed = 0
    foreach ($name in @('Domain', 'Private', 'Public')) {
        try { & $Backend.SetProfile @{ Name = $name; DefaultOutboundAction = 'Allow' } }
        catch { $failed++ }
    }
    return $failed
}

# Past een plan toe dat de firewall dichtzet, als een transactie: eerst een momentopname (netsh export), dan de stappen en
# daarna de controle (-Verify: kan de agent de WireServer nog bereiken?). Een fout in een stap of een mislukte controle zet
# alles terug. De VM mag nooit onbereikbaar achterblijven. Blijft er na het terugzetten iets staan dat niet klopt, dan
# gaat uitgaand toch open (Open-RiseFirewallOutbound) en is de fout firewall-rollback-failed. De foutmelding begint met een
# code uit $script:RiseFirewallFailureCodes.
function Invoke-RiseFirewallTransaction {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Plan,
        [Parameter(Mandatory)] [hashtable] $Backend,
        [Parameter(Mandatory)] [scriptblock] $Verify,
        [Parameter(Mandatory)] [string] $SnapshotPath
    )

    $lines = New-Object System.Collections.Generic.List[string]
    $profilesBefore = @()
    $namesBefore = @()
    $keywordIdsBefore = @()
    $createdKeywordIds = @(@($Plan | Where-Object { [string] $_.Operation -ceq 'CreateKeyword' }) | ForEach-Object { ([string] $_.Id).ToUpperInvariant() })
    try {
        $profilesBefore = @(& $Backend.GetProfiles)
        $namesBefore = @(@(& $Backend.GetRules) | ForEach-Object { [string] $_.Name })
        if ($createdKeywordIds.Count -gt 0 -and $Backend.ContainsKey('GetKeywords')) {
            $keywordIdsBefore = @(@(& $Backend.GetKeywords) | ForEach-Object { ([string] $_.Id).ToUpperInvariant() })
        }
        & $Backend.Export $SnapshotPath
    }
    catch {
        try { & $Backend.Discard $SnapshotPath } catch { Write-Verbose 'momentopname niet verwijderd' }
        throw ('firewall-apply-failed: de momentopname van de firewall mislukte: ' + (ConvertTo-RiseFirewallShortText -Text $_.Exception.Message -MaxLength 150))
    }
    $lines.Add('momentopname: ' + $namesBefore.Count + ' regels en ' + $profilesBefore.Count + ' profielen vastgelegd')

    $code = $null
    $detail = $null
    try {
        foreach ($step in $Plan) {
            $text = Get-RiseFirewallStepText -Step $step
            Invoke-RiseFirewallStep -Step $step -Backend $Backend
            $lines.Add('gedaan: ' + $text)
        }
        $verdict = ConvertTo-RiseFirewallVerdict -Result (& $Verify)
        if (-not $verdict.Ok) {
            $code = $verdict.Code
            $detail = $verdict.Detail
        }
        else {
            $lines.Add('controle: ' + $verdict.Detail)
        }
    }
    catch {
        $message = $_.Exception.Message
        $code = Get-RiseFirewallFailureCode -Message $message
        $detail = ConvertTo-RiseFirewallShortText -Text $message -MaxLength 250
        if ($detail.StartsWith($code + ': ', [System.StringComparison]::Ordinal)) { $detail = $detail.Substring($code.Length + 2) }
    }

    if ($null -eq $code) {
        try { & $Backend.Discard $SnapshotPath } catch { Write-Verbose 'momentopname niet verwijderd' }
        return $lines.ToArray()
    }

    $problems = @(Restore-RiseFirewallSnapshot -Backend $Backend -SnapshotPath $SnapshotPath -NamesBefore $namesBefore -ProfilesBefore $profilesBefore -CreatedKeywordIds $createdKeywordIds -KeywordIdsBefore $keywordIdsBefore)
    if ($problems.Count -gt 0) {
        $failedProfiles = Open-RiseFirewallOutbound -Backend $Backend
        $reopened = 'uitgaand weer open'
        if ($failedProfiles -gt 0) { $reopened = 'uitgaand openzetten mislukte voor ' + $failedProfiles + ' profielen' }
        throw ('firewall-rollback-failed: ' + $code + ' (' + $detail + '); terugdraaien gaf problemen (' + ($problems -join '; ') + '); ' + $reopened)
    }
    try { & $Backend.Discard $SnapshotPath } catch { Write-Verbose 'momentopname niet verwijderd' }
    throw ($code + ': ' + $detail + ' (de firewall is teruggedraaid)')
}

# -OnlySteps is de veilige route voor machines die open moeten blijven, zoals de
# wegwerp-runner van de live tests. Het plan mag dan alleen de genoemde stappen
# bevatten. Bevat het een andere stap, dan faalt de functie voordat iets wordt
# toegepast, ook zonder -Apply. De waarden SetProfile en RemoveForeignRules
# (het dichtzetten van de profielen en het weghalen van vreemde regels) kun je
# daar niet opgeven.
# Een plan dat wel een van die twee stappen heeft, wordt met -Apply altijd als transactie toegepast
# (Invoke-RiseFirewallTransaction) en vraagt dan -Verify (de controle erna) en -SnapshotPath (waar de momentopname komt).
function Invoke-RiseFirewallPlan {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Plan,
        [switch] $Apply,
        [ValidateSet('RemoveRiseRules', 'CreateKeyword', 'CreateRule', 'SkipRule', 'Warning')]
        [ValidateCount(1, 5)]
        [string[]] $OnlySteps,
        [scriptblock] $Verify,
        [string] $SnapshotPath
    )

    $allowedSteps = $null
    if ($PSBoundParameters.ContainsKey('OnlySteps')) { $allowedSteps = $OnlySteps }
    Assert-RiseFirewallPlanAllowed -Plan $Plan -OnlySteps $allowedSteps

    $lines = New-Object System.Collections.Generic.List[string]
    if (-not $Apply) {
        foreach ($step in $Plan) { $lines.Add('plan: ' + (Get-RiseFirewallStepText -Step $step)) }
        return $lines.ToArray()
    }

    $backend = New-RiseFirewallBackend
    $closing = (@($Plan | Where-Object { @('SetProfile', 'RemoveForeignRules') -ccontains [string] $_.Operation }).Count -gt 0)
    if ($closing) {
        if ($null -eq $Verify -or [string]::IsNullOrEmpty($SnapshotPath)) {
            throw 'firewall-apply-failed: een plan dat de firewall dichtzet vraagt -Verify en -SnapshotPath. Er is niets toegepast.'
        }
        $summary = 'de firewall: momentopname, ' + @($Plan).Count + ' stappen, controle en terugdraaien bij een fout'
        if ($PSCmdlet.ShouldProcess($summary, 'Firewall toepassen')) {
            return (Invoke-RiseFirewallTransaction -Plan $Plan -Backend $backend -Verify $Verify -SnapshotPath $SnapshotPath)
        }
        foreach ($step in $Plan) { $lines.Add('overgeslagen: ' + (Get-RiseFirewallStepText -Step $step)) }
        return $lines.ToArray()
    }
    foreach ($step in $Plan) {
        $text = Get-RiseFirewallStepText -Step $step
        if ($PSCmdlet.ShouldProcess($text, 'Firewall toepassen')) {
            Invoke-RiseFirewallStep -Step $step -Backend $backend
            $lines.Add('gedaan: ' + $text)
        }
        else {
            $lines.Add('overgeslagen: ' + $text)
        }
    }
    return $lines.ToArray()
}

Export-ModuleMember -Function @(
    'ConvertTo-RiseRegistryPol',
    'ConvertTo-RiseRegistryPolBytes',
    'ConvertFrom-RiseRegistryPolBytes',
    'Read-RiseRegistryPol',
    'Merge-RiseRegistryPol',
    'Update-RiseGptIni',
    'Get-RiseRegistrySettings',
    'Get-RiseEdgeRegistrySettings',
    'Get-RiseFirewallRules',
    'Get-RiseEdgeFirewallRules',
    'Get-RiseFirewallPlan',
    'Invoke-RiseFirewallPlan',
    'Get-RiseKeywordId',
    'Get-RiseAddressConflict',
    'Resolve-RiseHostAddress'
)
