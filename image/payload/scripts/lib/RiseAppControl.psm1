# RiseAppControl.psm1
# Op de VM: applicatiecontrole (App Control for Business) en AppLocker.
# Windows PowerShell 5.1, alleen ASCII, geen extra modules. Plan-modus is de standaard: een functie die iets
# verandert, schrijft op wat ze zou doen en doet het alleen met -Apply. Alles wat het systeem raakt, loopt
# via een Runner die een test kan vervangen.
#
# De vaste beleids-ID's (Get-RiseAppControlPolicyId) moeten gelijk zijn aan die in
# policy\appcontrol\RiseAppControlPolicy.psm1; een test vergelijkt ze.

Set-StrictMode -Version Latest

#region Hulpfuncties

function Get-RiseValue {
    # Leest een eigenschap of sleutel, hoofdletterongevoelig, met een standaardwaarde.
    param(
        [AllowNull()] [object] $InputObject,
        [Parameter(Mandatory)] [string] $Name,
        [AllowNull()] [object] $Default = $null
    )
    if ($null -eq $InputObject) { return $Default }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
        return $Default
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $Default }
    return $property.Value
}

function Get-RiseNativeSystemPath {
    # Een 32-bits proces op 64-bits Windows ziet SysWOW64 als System32. SysNative geeft de echte map.
    param([Parameter(Mandatory)] [string] $Relative)
    $root = $env:SystemRoot
    if ([string]::IsNullOrEmpty($root)) { $root = $env:WINDIR }
    $folder = 'System32'
    if (-not [string]::IsNullOrEmpty($env:PROCESSOR_ARCHITEW6432)) { $folder = 'SysNative' }
    return (Join-Path (Join-Path $root $folder) $Relative)
}

function ConvertTo-RiseGuidKey {
    # Een GUID als kleine letters zonder accolades; wat geen GUID is blijft staan.
    param([AllowNull()] [string] $Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return '' }
    $parsed = [guid]::Empty
    if ([guid]::TryParse($Value.Trim(), [ref] $parsed)) { return $parsed.ToString('D').ToLowerInvariant() }
    return $Value.Trim().ToLowerInvariant()
}

function ConvertTo-RiseBool {
    param([AllowNull()] [object] $Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [bool]) { return [bool] $Value }
    $text = ([string] $Value).Trim()
    if ($text -ieq 'true') { return $true }
    if ($text -ieq 'false') { return $false }
    return $null
}

function Get-RiseNameGuid {
    # Een vaste GUID uit een naam (SHA-1, versie 5 en variant van RFC 4122).
    param([Parameter(Mandatory)] [string] $Name)
    $sha1 = [System.Security.Cryptography.SHA1]::Create()
    try {
        $hash = $sha1.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Name))
    }
    finally {
        $sha1.Dispose()
    }
    $bytes = New-Object byte[] 16
    [Array]::Copy($hash, 0, $bytes, 0, 16)
    $bytes[6] = [byte](($bytes[6] -band 0x0F) -bor 0x50)
    $bytes[8] = [byte](($bytes[8] -band 0x3F) -bor 0x80)
    $hex = -join ($bytes | ForEach-Object { $_.ToString('x2') })
    $text = '{0}-{1}-{2}-{3}-{4}' -f $hex.Substring(0, 8), $hex.Substring(8, 4), $hex.Substring(12, 4), $hex.Substring(16, 4), $hex.Substring(20, 12)
    return [guid]::Parse($text)
}

function Get-RiseAppControlPolicyId {
    <#
    .SYNOPSIS
    Vaste beleids-ID's van de basisbeleiden en van de aanvulling van een pakket.
    #>
    [CmdletBinding()]
    [OutputType([guid])]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('AllowBase', 'DenyBase', 'PackSupplemental')]
        [string] $Role,

        [string] $Name
    )
    switch ($Role) {
        'AllowBase' { $key = 'rise-appcontrol/allow-base' }
        'DenyBase' { $key = 'rise-appcontrol/deny-base' }
        'PackSupplemental' {
            if ([string]::IsNullOrWhiteSpace($Name)) { throw 'PackSupplemental vraagt de naam van het pakket.' }
            $key = 'rise-appcontrol/pack/' + $Name.Trim().ToLowerInvariant()
        }
    }
    return (Get-RiseNameGuid -Name $key)
}

#endregion

#region Applicatiecontrole activeren

function Invoke-RisePolicyCopy {
    param(
        [Parameter(Mandatory)] [string] $Kind,
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [guid] $PolicyId,
        [Parameter(Mandatory)] [string] $Source,
        [Parameter(Mandatory)] [string] $ActiveDirectory,
        [switch] $Apply
    )
    if (-not (Test-Path -LiteralPath $Source -PathType Leaf)) { throw "Het beleid staat niet klaar: $Source" }
    if ((Get-Item -LiteralPath $Source).Length -eq 0) { throw "Het beleidsbestand is leeg: $Source" }
    $destination = Join-Path $ActiveDirectory ('{' + $PolicyId.ToString('D').ToUpperInvariant() + '}.cip')
    $sourceHash = (Get-FileHash -LiteralPath $Source -Algorithm SHA256).Hash
    $destinationHash = $null
    $action = 'copy'
    if (Test-Path -LiteralPath $destination -PathType Leaf) {
        $destinationHash = (Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash
        if ($destinationHash -eq $sourceHash) { $action = 'none' } else { $action = 'replace' }
    }
    $mode = 'plan'
    if ($Apply -and $action -ne 'none') {
        if (-not (Test-Path -LiteralPath $ActiveDirectory)) { [void] (New-Item -ItemType Directory -Path $ActiveDirectory -Force) }
        Copy-Item -LiteralPath $Source -Destination $destination -Force
        $destinationHash = (Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash
        if ($destinationHash -ne $sourceHash) { throw "Na het kopieren wijkt $destination af van $Source." }
        $mode = 'applied'
    }
    elseif ($Apply) {
        $mode = 'applied'
    }
    return [pscustomobject]@{
        Kind = $Kind
        Name = $Name
        PolicyId = $PolicyId.ToString('D').ToLowerInvariant()
        Source = $Source
        Destination = $destination
        SourceSha256 = $sourceHash
        DestinationSha256 = $destinationHash
        Action = $action
        Mode = $mode
        RebootRequired = ($action -ne 'none')
        Note = 'Het beleid is actief na een herstart; de engine herstart de VM na de extensie. Of CiTool --update-policy een nieuw beleid zonder herstart activeert, staat niet in de documentatie (open punt, proef 2 en 16).'
    }
}

function Get-RiseActivePolicyDirectory {
    param([string] $ActivePolicyDirectory)
    if (-not [string]::IsNullOrEmpty($ActivePolicyDirectory)) { return $ActivePolicyDirectory }
    return (Get-RiseNativeSystemPath -Relative 'CodeIntegrity\CiPolicies\Active')
}

function Enable-RiseAppControlPack {
    <#
    .SYNOPSIS
    Activeert de aanvulling van een pakket: kopieert policy\appcontrol\packs\<pakket>.cip naar CiPolicies\Active\{id}.cip.
    .DESCRIPTION
    Standaard een plan: het object zegt wat er zou gebeuren. Met -Apply wordt het bestand gekopieerd en gecontroleerd.
    De naam van het doelbestand is het vaste beleids-ID van het pakket (zie Get-RiseAppControlPolicyId).
    -ActivePolicyDirectory bestaat voor tests.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $PolicyRoot,
        [switch] $Apply,
        [string] $ActivePolicyDirectory
    )
    if ($Name -notmatch '^[a-z][a-z0-9-]{1,38}[a-z0-9]$') { throw "Ongeldige pakketnaam: '$Name'" }
    $source = Join-Path $PolicyRoot ('appcontrol\packs\' + $Name + '.cip')
    $id = Get-RiseAppControlPolicyId -Role PackSupplemental -Name $Name
    return (Invoke-RisePolicyCopy -Kind 'PackSupplemental' -Name $Name -PolicyId $id -Source $source -ActiveDirectory (Get-RiseActivePolicyDirectory -ActivePolicyDirectory $ActivePolicyDirectory) -Apply:$Apply)
}

function Enable-RiseAppControlBase {
    <#
    .SYNOPSIS
    Activeert de twee basisbeleiden (base-allow.cip en base-deny.cip). Plan-modus tenzij -Apply.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $PolicyRoot,
        [ValidateSet('Both', 'Allow', 'Deny')] [string] $Which = 'Both',
        [switch] $Apply,
        [string] $ActivePolicyDirectory
    )
    $active = Get-RiseActivePolicyDirectory -ActivePolicyDirectory $ActivePolicyDirectory
    if ($Which -eq 'Both' -or $Which -eq 'Allow') {
        Invoke-RisePolicyCopy -Kind 'AllowBase' -Name 'base-allow' -PolicyId (Get-RiseAppControlPolicyId -Role AllowBase) -Source (Join-Path $PolicyRoot 'appcontrol\base-allow.cip') -ActiveDirectory $active -Apply:$Apply
    }
    if ($Which -eq 'Both' -or $Which -eq 'Deny') {
        Invoke-RisePolicyCopy -Kind 'DenyBase' -Name 'base-deny' -PolicyId (Get-RiseAppControlPolicyId -Role DenyBase) -Source (Join-Path $PolicyRoot 'appcontrol\base-deny.cip') -ActiveDirectory $active -Apply:$Apply
    }
}

#endregion

#region Staat van applicatiecontrole

# Bitnummers van het veld 'Options' in gebeurtenis 3099 en de optie die erbij hoort
# (Learn, operations/event-tag-explanations).
$script:CiOptionBits = @{
    2  = 'Enabled:UMCI'
    3  = 'Enabled:Boot Menu Protection'
    4  = 'Enabled:Intelligent Security Graph Authorization'
    5  = 'Enabled:Invalidate EAs on Reboot'
    7  = 'Required:WHQL'
    10 = 'Enabled:Allow Supplemental Policies'
    11 = 'Disabled:Runtime FilePath Rule Protection'
    13 = 'Enabled:Revoked Expired As Unsigned'
    16 = 'Enabled:Audit Mode'
    17 = 'Disabled:Flight Signing'
    18 = 'Enabled:Inherit Default Policy'
    19 = 'Enabled:Unsigned System Integrity Policy'
    20 = 'Enabled:Dynamic Code Security'
    21 = 'Required:EV Signers'
    22 = 'Enabled:Boot Audit On Failure'
    23 = 'Enabled:Advanced Boot Options Menu'
    24 = 'Disabled:Script Enforcement'
    25 = 'Required:Enforce Store Applications'
    27 = 'Enabled:Managed Installer'
    28 = 'Enabled:Update Policy No Reboot'
}

function ConvertFrom-RiseCiOptionsHex {
    <#
    .SYNOPSIS
    Zet het veld 'Options' van gebeurtenis 3099 (hex) om in de namen van de opties, volgens de bittabel van Learn.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)] [string] $Hex)
    $text = $Hex.Trim()
    if ($text -match '^0[xX]') { $text = $text.Substring(2) }
    if ($text -notmatch '^[0-9A-Fa-f]{1,8}$') { throw "Geen geldige hex-waarde voor de opties: $Hex" }
    $value = [Convert]::ToUInt32($text, 16)
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($bit in ($script:CiOptionBits.Keys | Sort-Object)) {
        if (($value -band ([uint32] 1 -shl [int] $bit)) -ne 0) { $names.Add([string] $script:CiOptionBits[$bit]) }
    }
    return $names.ToArray()
}

function Invoke-RiseCiTool {
    # Het echte CiTool. Een test geeft zijn eigen Runner mee.
    param([Parameter(Mandatory)] [string[]] $Arguments)
    $tool = Get-RiseNativeSystemPath -Relative 'CiTool.exe'
    if (-not (Test-Path -LiteralPath $tool -PathType Leaf)) { throw "CiTool.exe ontbreekt: $tool" }
    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        # De lege invoer voorkomt dat CiTool bij een fout wacht op een toetsaanslag.
        $output = @('' | & $tool @Arguments 2>&1)
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
    }
    $lines = @($output | ForEach-Object { $_.ToString() })
    if ($exitCode -ne 0) { throw ('CiTool gaf exitcode {0}: {1}' -f $exitCode, (($lines | Select-Object -First 3) -join ' | ')) }
    return $lines
}

function ConvertFrom-RiseCiToolOutput {
    # Leest de uitvoer van 'CiTool --list-policies' (tekst, zoals Learn die toont) of van 'CiTool -lp -json'.
    param([AllowEmptyCollection()] [string[]] $Lines)
    $text = (@($Lines) -join "`n").Trim()
    $records = New-Object System.Collections.Generic.List[object]
    if ($text.Length -eq 0) { return @() }

    if ($text.StartsWith('{') -or $text.StartsWith('[')) {
        $data = $text | ConvertFrom-Json
        $policies = @(Get-RiseValue $data 'Policies' @())
        if ($policies.Count -eq 0 -and $data -is [System.Array]) { $policies = @($data) }
        foreach ($policy in $policies) {
            $options = Get-RiseValue $policy 'PolicyOptions' $null
            if ($null -eq $options) { $options = Get-RiseValue $policy 'Options' $null }
            if ($null -ne $options -and $options -is [string]) { $options = @(([string] $options) -split '\s*[,;]\s*' | Where-Object { $_ }) }
            $version = Get-RiseValue $policy 'VersionString' $null
            if ($null -eq $version) { $version = Get-RiseValue $policy 'Version' $null }
            $records.Add([pscustomobject]@{
                    PolicyId = ConvertTo-RiseGuidKey ([string] (Get-RiseValue $policy 'PolicyID' (Get-RiseValue $policy 'PolicyId' '')))
                    BasePolicyId = ConvertTo-RiseGuidKey ([string] (Get-RiseValue $policy 'BasePolicyID' (Get-RiseValue $policy 'BasePolicyId' '')))
                    FriendlyName = [string] (Get-RiseValue $policy 'FriendlyName' '')
                    Version = $(if ($null -ne $version) { [string] $version } else { '' })
                    IsSystemPolicy = ConvertTo-RiseBool (Get-RiseValue $policy 'IsSystemPolicy' $null)
                    IsSigned = ConvertTo-RiseBool (Get-RiseValue $policy 'IsSignedPolicy' (Get-RiseValue $policy 'IsSigned' $null))
                    IsOnDisk = ConvertTo-RiseBool (Get-RiseValue $policy 'IsOnDisk' $null)
                    IsActive = ConvertTo-RiseBool (Get-RiseValue $policy 'IsEnforced' $null)
                    IsAuthorized = ConvertTo-RiseBool (Get-RiseValue $policy 'IsAuthorized' $null)
                    Status = [string] (Get-RiseValue $policy 'Status' '')
                    Options = $(if ($null -ne $options) { @($options | ForEach-Object { [string] $_ }) } else { $null })
                })
        }
        return $records.ToArray()
    }

    $current = $null
    foreach ($raw in ($text -split "`r?`n")) {
        $line = $raw.Trim()
        if ($line.Length -eq 0) { continue }
        $match = [regex]::Match($line, '^(?<key>[^:]+):\s*(?<value>.*)$')
        if (-not $match.Success) { continue }
        $key = $match.Groups['key'].Value.Trim()
        $value = $match.Groups['value'].Value.Trim()
        if ($key -eq 'Policy ID') {
            $current = @{}
            $records.Add($current)
        }
        if ($null -ne $current) { $current[$key] = $value }
    }
    $result = New-Object System.Collections.Generic.List[object]
    foreach ($block in $records) {
        $options = $null
        if ($block.ContainsKey('Policy Options') -and -not [string]::IsNullOrWhiteSpace($block['Policy Options'])) {
            $options = @(([string] $block['Policy Options']) -split '\s*,\s*' | Where-Object { $_ })
        }
        $result.Add([pscustomobject]@{
                PolicyId = ConvertTo-RiseGuidKey $block['Policy ID']
                BasePolicyId = ConvertTo-RiseGuidKey $(if ($block.ContainsKey('Base Policy ID')) { $block['Base Policy ID'] } else { '' })
                FriendlyName = $(if ($block.ContainsKey('Friendly Name')) { $block['Friendly Name'] } else { '' })
                Version = $(if ($block.ContainsKey('Version')) { $block['Version'] } else { '' })
                IsSystemPolicy = ConvertTo-RiseBool $(if ($block.ContainsKey('Platform Policy')) { $block['Platform Policy'] } else { $null })
                IsSigned = ConvertTo-RiseBool $(if ($block.ContainsKey('Policy is Signed')) { $block['Policy is Signed'] } else { $null })
                IsOnDisk = ConvertTo-RiseBool $(if ($block.ContainsKey('Has File on Disk')) { $block['Has File on Disk'] } else { $null })
                IsActive = ConvertTo-RiseBool $(if ($block.ContainsKey('Is Currently Enforced')) { $block['Is Currently Enforced'] } else { $null })
                IsAuthorized = ConvertTo-RiseBool $(if ($block.ContainsKey('Is Authorized')) { $block['Is Authorized'] } else { $null })
                Status = $(if ($block.ContainsKey('Status')) { $block['Status'] } else { '' })
                Options = $options
            })
    }
    return $result.ToArray()
}

function ConvertFrom-RiseCiPolicyEventXml {
    # Leest een gebeurtenis 3099 (beleid geladen). Gemeten op Windows Server 2025 (build 26100): de velden PolicyNameBuffer
    # (de naam van het beleid), PolicyIdBuffer (de Id uit de beleidsinformatie), PolicyGUID (met accolades), Status (hex),
    # Options (hex) en PolicyHash; OptionsV2 telt niet mee. Het tijdstip is TimeCreated (UTC). Een gebeurtenis zonder
    # GUID of zonder opties geeft $null.
    param([Parameter(Mandatory)] [string] $EventXml)
    $xml = New-Object System.Xml.XmlDocument
    $xml.LoadXml($EventXml)
    $namespace = New-Object System.Xml.XmlNamespaceManager($xml.NameTable)
    $namespace.AddNamespace('e', 'http://schemas.microsoft.com/win/2004/08/events/event')
    $id = $null
    $fallbackId = $null
    $hex = $null
    $name = ''
    $infoId = ''
    $status = $null
    foreach ($data in $xml.SelectNodes('//e:EventData/e:Data', $namespace)) {
        $field = $data.GetAttribute('Name')
        $value = $data.InnerText.Trim()
        $isGuid = ($value -match '^\{?[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\}?$')
        if ($field -eq 'PolicyGUID' -and $isGuid) { $id = ConvertTo-RiseGuidKey $value }
        elseif ($null -eq $fallbackId -and $isGuid) { $fallbackId = ConvertTo-RiseGuidKey $value }
        if ($field -match 'Options$' -and $value -match '^(0[xX])?[0-9A-Fa-f]{1,8}$') { $hex = $value }
        if ($field -eq 'PolicyNameBuffer') { $name = $value }
        if ($field -eq 'PolicyIdBuffer') { $infoId = $value }
        if ($field -eq 'Status' -and $value -match '^(0[xX])?[0-9A-Fa-f]{1,8}$') { $status = [Convert]::ToInt64(($value -replace '^0[xX]', ''), 16) }
    }
    if ($null -eq $id) { $id = $fallbackId }
    if ($null -eq $id -or $null -eq $hex) { return $null }
    $time = $null
    $created = $xml.SelectSingleNode('//e:System/e:TimeCreated', $namespace)
    if ($null -ne $created) {
        $parsedTime = [datetime]::MinValue
        $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
        if ([datetime]::TryParse($created.GetAttribute('SystemTime'), [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref] $parsedTime)) { $time = $parsedTime }
    }
    return [pscustomobject]@{
        PolicyId = $id
        Options = @(ConvertFrom-RiseCiOptionsHex -Hex $hex)
        Time = $time
        Name = $name
        InfoId = $infoId
        Status = $status
    }
}

function Get-RiseBootTime {
    # Het tijdstip waarop Windows is gestart (UTC), uit Win32_OperatingSystem. $null als het niet te lezen is.
    try {
        $system = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $boot = $system.LastBootUpTime
        if ($null -ne $boot) { return ([datetime] $boot).ToUniversalTime() }
    }
    catch {
        return $null
    }
    return $null
}

function ConvertTo-RiseCiEvidenceMap {
    # Zet gebeurtenissen 3099 (XML-tekst) om in een hashtable van beleids-ID naar het nieuwste bewijs. Een gebeurtenis
    # zonder tijdstip telt niet mee.
    param([AllowEmptyCollection()] [string[]] $EventXml)
    $result = @{}
    foreach ($text in @($EventXml)) {
        $parsed = ConvertFrom-RiseCiPolicyEventXml -EventXml $text
        if ($null -eq $parsed -or $null -eq $parsed.Time) { continue }
        if (-not $result.ContainsKey($parsed.PolicyId) -or $parsed.Time -gt $result[$parsed.PolicyId].Time) { $result[$parsed.PolicyId] = $parsed }
    }
    return $result
}

function Get-RiseCiPolicyEventEvidence {
    # Leest gebeurtenis 3099 sinds -Since (UTC) en geeft per beleids-ID het nieuwste bewijs terug (zie
    # ConvertFrom-RiseCiPolicyEventXml). Een auditversie en een gehandhaafde versie hebben hetzelfde beleids-ID; daarom
    # leest dit alleen de gebeurtenissen van de huidige start van Windows. Op de runner kwam er voor beleid dat met CiTool
    # was geladen geen gebeurtenis; PolicyOptions in de JSON van CiTool is daarom de eerste bron.
    param([Parameter(Mandatory)] [datetime] $Since)
    $filter = @{ LogName = 'Microsoft-Windows-CodeIntegrity/Operational'; Id = 3099; StartTime = $Since.ToLocalTime() }
    try {
        $events = @(Get-WinEvent -FilterHashtable $filter -ErrorAction Stop)
    }
    catch {
        if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') { return @{} }
        throw
    }
    return (ConvertTo-RiseCiEvidenceMap -EventXml @($events | ForEach-Object { $_.ToXml() }))
}

function Get-RiseExpectedPolicyInfoId {
    # De Id in de beleidsinformatie van de twee basisbeleiden van RISE is 'RISE-' en de versie (de generator in
    # policy\appcontrol\RiseAppControlPolicy.psm1 zet hem zo; een test vergelijkt ze). Voor een ander beleid is er geen
    # verwachte waarde.
    param([string] $Role, [string] $Version)
    if (($Role -eq 'AllowBase' -or $Role -eq 'DenyBase') -and -not [string]::IsNullOrWhiteSpace($Version)) { return ('RISE-' + $Version.Trim()) }
    return $null
}

function Test-RiseCiPolicyEvidence {
    # Beslist of een gebeurtenis 3099 de modus van het nu geladen beleid bewijst. Het beleids-ID is voor de auditversie en
    # de gehandhaafde versie gelijk, dus het ID alleen bewijst niets. Een gebeurtenis telt alleen als hij van de huidige
    # start van Windows is, het laden gelukt is en de naam (audit of gehandhaafd) en de versie die van het geladen beleid
    # zijn. Anders blijft de modus onbekend en telt het beleid niet als gehandhaafd.
    param(
        [Parameter(Mandatory)] [object] $Record,
        [Parameter(Mandatory)] [string] $Role,
        [AllowNull()] [object] $Evidence,
        [AllowNull()] [object] $BootTimeUtc
    )
    $reject = { param($Reason) [pscustomobject]@{ Accepted = $false; Reason = $Reason } }
    if ($null -eq $BootTimeUtc) { return (& $reject 'de starttijd van Windows is niet te lezen') }
    $time = Get-RiseValue $Evidence 'Time' $null
    $name = [string] (Get-RiseValue $Evidence 'Name' '')
    $infoId = [string] (Get-RiseValue $Evidence 'InfoId' '')
    $options = Get-RiseValue $Evidence 'Options' $null
    if ($null -eq $time -or $name -eq '' -or $infoId -eq '' -or $null -eq $options) { return (& $reject 'de gebeurtenis heeft geen tijd, naam, versie of opties') }
    if (([datetime] $time).ToUniversalTime() -lt ([datetime] $BootTimeUtc).ToUniversalTime()) { return (& $reject 'de gebeurtenis is van een eerdere start van Windows') }
    $status = Get-RiseValue $Evidence 'Status' $null
    if ($null -eq $status -or [int64] $status -ne 0) { return (& $reject 'het laden van het beleid is niet gelukt of de Status ontbreekt') }
    if (-not [string]::Equals($name, [string] $Record.FriendlyName, [StringComparison]::OrdinalIgnoreCase)) { return (& $reject 'de naam in de gebeurtenis is niet die van het geladen beleid') }
    $expected = Get-RiseExpectedPolicyInfoId -Role $Role -Version ([string] $Record.Version)
    if ($null -eq $expected) { return (& $reject 'de versie van dit beleid is niet aan een gebeurtenis te koppelen') }
    if (-not [string]::Equals($infoId, $expected, [StringComparison]::OrdinalIgnoreCase)) { return (& $reject 'de versie in de gebeurtenis is niet die van het geladen beleid') }
    return [pscustomobject]@{ Accepted = $true; Reason = '' }
}

function Get-RiseAppControlState {
    <#
    .SYNOPSIS
    Leest de actieve applicatiecontrole van de VM (CiTool) en geeft per beleid een object terug, voor de probe.
    .DESCRIPTION
    -Runner vervangt CiTool (een scriptblock met param($Arguments) dat de uitvoerregels teruggeeft). Mode is 'audit' of
    'enforced' als de opties van het beleid bekend zijn, anders 'unknown' (dat telt niet als gehandhaafd). De bron is
    PolicyOptions in de JSON van CiTool. Ontbreekt die, dan geldt alleen een gebeurtenis 3099 van de huidige start van
    Windows (na -BootTime, standaard LastBootUpTime) met dezelfde naam en versie als het geladen beleid. -EventReader
    vervangt het lezen van die gebeurtenissen: een scriptblock met param($Since) dat een hashtable teruggeeft van
    beleids-ID naar bewijs (Options, Time, Name, InfoId, Status). ModeNote zegt waarom een gebeurtenis niet is gebruikt.
    IsActive is 'Is Currently Enforced' van CiTool: het beleid is geladen. Dat zegt niets over de auditmodus.
    -PackNames laat de aanvulling van die pakketten bij hun naam herkennen.
    #>
    [CmdletBinding()]
    param(
        [scriptblock] $Runner,
        [scriptblock] $EventReader,
        [string[]] $PackNames = @(),
        [object] $BootTime = $null
    )
    if ($null -eq $Runner) { $Runner = { param($Arguments) Invoke-RiseCiTool -Arguments $Arguments } }
    $lines = @(& $Runner @('--list-policies', '-json'))
    $records = @(ConvertFrom-RiseCiToolOutput -Lines ([string[]] $lines))

    $allowId = (Get-RiseAppControlPolicyId -Role AllowBase).ToString('D').ToLowerInvariant()
    $denyId = (Get-RiseAppControlPolicyId -Role DenyBase).ToString('D').ToLowerInvariant()
    $packIds = @{}
    foreach ($pack in $PackNames) { $packIds[(Get-RiseAppControlPolicyId -Role PackSupplemental -Name $pack).ToString('D').ToLowerInvariant()] = $pack }

    $evidence = $null
    $bootUtc = $null
    $needEvents = @($records | Where-Object { $null -eq $_.Options -and $_.IsSystemPolicy -ne $true }).Count -gt 0
    if ($needEvents) {
        if ($null -ne $BootTime) { $bootUtc = ([datetime] $BootTime).ToUniversalTime() } else { $bootUtc = Get-RiseBootTime }
        if ($null -ne $bootUtc) {
            try {
                if ($null -eq $EventReader) { $EventReader = { param($Since) Get-RiseCiPolicyEventEvidence -Since $Since } }
                $evidence = & $EventReader $bootUtc
            }
            catch {
                $evidence = $null
            }
        }
    }

    foreach ($record in $records) {
        $type = 'Base'
        if ($record.BasePolicyId -ne '' -and $record.BasePolicyId -ne $record.PolicyId) { $type = 'Supplemental' }

        $role = 'Other'
        $packName = $null
        if ($record.IsSystemPolicy -eq $true) { $role = 'System' }
        elseif ($record.PolicyId -eq $allowId) { $role = 'AllowBase' }
        elseif ($record.PolicyId -eq $denyId) { $role = 'DenyBase' }
        elseif ($packIds.ContainsKey($record.PolicyId)) { $role = 'PackSupplemental'; $packName = $packIds[$record.PolicyId] }
        elseif ($type -eq 'Supplemental') { $role = 'Supplemental' }

        $options = $record.Options
        $source = 'citool-options'
        $note = ''
        if ($null -eq $options -and $type -eq 'Base' -and $record.IsSystemPolicy -ne $true) {
            if ($null -eq $bootUtc) {
                $note = 'geen gebeurtenis 3099 gebruikt: de starttijd van Windows is niet te lezen'
            }
            elseif ($null -ne $evidence -and $evidence.ContainsKey($record.PolicyId)) {
                $verdict = Test-RiseCiPolicyEvidence -Record $record -Role $role -Evidence $evidence[$record.PolicyId] -BootTimeUtc $bootUtc
                if ($verdict.Accepted) {
                    $options = @($evidence[$record.PolicyId].Options)
                    $source = 'event-3099'
                }
                else {
                    $note = 'gebeurtenis 3099 geweigerd: ' + $verdict.Reason
                }
            }
        }
        $mode = 'unknown'
        if ($null -ne $options) {
            $audit = @($options | Where-Object { ([string] $_).Trim() -ieq 'Enabled:Audit Mode' }).Count -gt 0
            $mode = $(if ($audit) { 'audit' } else { 'enforced' })
        }
        else {
            $source = 'none'
        }
        if ($type -eq 'Supplemental') { $mode = 'inherited' }

        [pscustomobject]@{
            PolicyId = $record.PolicyId
            BasePolicyId = $record.BasePolicyId
            Type = $type
            Role = $role
            PackName = $packName
            FriendlyName = $record.FriendlyName
            Version = $record.Version
            IsSystemPolicy = $record.IsSystemPolicy
            IsSigned = $record.IsSigned
            IsOnDisk = $record.IsOnDisk
            IsActive = $record.IsActive
            IsAuthorized = $record.IsAuthorized
            Status = $record.Status
            Options = $options
            Mode = $mode
            ModeSource = $source
            ModeNote = $note
        }
    }
}

function Get-RiseAppControlBaseStatus {
    <#
    .SYNOPSIS
    Vat de staat van de twee basisbeleiden samen: aanwezig, actief, modus en of het beleid handhaaft.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $State)
    foreach ($role in @('AllowBase', 'DenyBase')) {
        $policy = @($State | Where-Object { $_.Role -eq $role }) | Select-Object -First 1
        $present = ($null -ne $policy)
        $active = $false
        $mode = 'missing'
        $reason = 'het beleid is niet geladen'
        if ($present) {
            $active = ($policy.IsActive -eq $true)
            $mode = [string] $policy.Mode
            if (-not $active) { $reason = 'het beleid is niet actief' }
            elseif ($mode -eq 'audit') { $reason = 'het beleid staat in auditmodus' }
            elseif ($mode -eq 'unknown') { $reason = 'de modus van het beleid is niet te lezen' }
            else { $reason = '' }
        }
        [pscustomobject]@{
            Role = $role
            Present = $present
            Active = $active
            Mode = $mode
            Enforced = ($present -and $active -and $mode -eq 'enforced')
            Reason = $reason
        }
    }
}

#endregion

#region AppLocker: regels bouwen

function Read-RiseAppLockerData {
    param([Parameter(Mandatory)] [string] $PolicyRoot)
    $path = Join-Path $PolicyRoot 'applocker\applocker.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "De AppLocker-gegevens ontbreken: $path" }
    $data = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    if ([int] (Get-RiseValue $data 'schemaVersion' 0) -ne 1) { throw 'applocker.json: onbekende schemaVersion.' }
    $sids = Get-RiseValue $data 'sids' $null
    $tools = Get-RiseValue $data 'toolRules' $null
    $windows = Get-RiseValue $data 'windowsFolder' $null
    foreach ($required in @(@('sids.everyone', (Get-RiseValue $sids 'everyone' '')), @('sids.administrators', (Get-RiseValue $sids 'administrators' '')), @('sids.system', (Get-RiseValue $sids 'system' '')), @('windowsFolder.path', (Get-RiseValue $windows 'path' '')), @('toolRules.publisher', (Get-RiseValue $tools 'publisher' '')))) {
        if ([string]::IsNullOrWhiteSpace([string] $required[1])) { throw ('applocker.json: ' + $required[0] + ' ontbreekt.') }
    }
    $mode = [string] (Get-RiseValue $tools 'mode' '')
    if ($mode -ne 'exceptions' -and $mode -ne 'deny') { throw "applocker.json: toolRules.mode is '$mode'; verwacht exceptions of deny." }
    $list = @(Get-RiseValue $tools 'tools' @())
    if ($list.Count -eq 0) { throw 'applocker.json: de lijst met hulpprogramma''s is leeg.' }

    # Waar een gegeven vandaan komt: de sleutels in bronnen, en hoe het is vastgesteld.
    $sourceKeys = @()
    $sources = Get-RiseValue $data 'bronnen' $null
    if ($null -ne $sources) { $sourceKeys = @($sources.PSObject.Properties | ForEach-Object { [string] $_.Name }) }
    $evidenceKinds = @('gemeten', 'afgeleid', 'richtlijn', 'derde')
    $macroPattern = '^(%WINDIR%|%SYSTEM32%)\\'
    $accessibilityIds = @{}

    foreach ($tool in $list) {
        $file = [string] (Get-RiseValue $tool 'file' '')
        if ([string]::IsNullOrWhiteSpace($file)) { throw 'applocker.json: een hulpprogramma mist file.' }
        $toolPaths = @(Get-RiseValue $tool 'paths' @())
        $binaryName = [string] (Get-RiseValue $tool 'binaryName' '')
        if ($binaryName -eq '' -and $toolPaths.Count -eq 0) { throw "applocker.json: $file heeft geen binaryName en geen paths." }
        if ($binaryName -ne '' -and [string]::IsNullOrWhiteSpace([string] (Get-RiseValue $tool 'productName' ''))) { throw "applocker.json: $file mist productName." }
        if ($binaryName -match '\\|/') { throw "applocker.json: $file heeft een pad als binaryName; gebruik de originele bestandsnaam." }
        foreach ($toolPath in $toolPaths) {
            $text = [string] $toolPath
            # Een pad is volledig en zonder jokerteken. Alleen een bestand in een componentmap van WinSxS mag met een * voor die map.
            $winsxsPattern = ($text -match '^%WINDIR%\\WinSxS\\\*\\[^\\\*\?]+$')
            if (-not $winsxsPattern -and ($text -notmatch $macroPattern -or $text -match '[\*\?]|\.\.')) {
                throw "applocker.json: $file heeft het pad '$text'; verwacht een volledig pad onder %WINDIR% of %SYSTEM32%, zonder jokerteken (alleen %WINDIR%\WinSxS\*\<bestand> mag een *)."
            }
        }
        $origin = [string] (Get-RiseValue $tool 'origin' '')
        if ($sourceKeys.Count -gt 0 -and ($origin -eq '' -or $sourceKeys -notcontains $origin)) { throw "applocker.json: $file heeft origin '$origin', dat niet in bronnen staat." }
        $evidence = [string] (Get-RiseValue $tool 'evidence' '')
        if ($sourceKeys.Count -gt 0 -and $evidenceKinds -cnotcontains $evidence) { throw "applocker.json: $file heeft evidence '$evidence'; verwacht gemeten, afgeleid, richtlijn of derde." }
        # Een hulpmiddel dat een profiel kan aanzetten heeft een accessibilityId (osk, narrator of magnifier, dezelfde namen als het profielveld accessibility) en is een hulpmiddel voor toegankelijkheid.
        $accessibilityId = [string] (Get-RiseValue $tool 'accessibilityId' '')
        if ($accessibilityId -ne '') {
            if ($accessibilityId -cnotmatch '^(osk|narrator|magnifier)$') { throw "applocker.json: $file heeft accessibilityId '$accessibilityId'; verwacht osk, narrator of magnifier." }
            if ((Get-RiseValue $tool 'toegankelijkheid' $false) -ne $true) { throw "applocker.json: $file heeft een accessibilityId maar is niet gemarkeerd met toegankelijkheid true." }
            if ($accessibilityIds.ContainsKey($accessibilityId)) { throw "applocker.json: de accessibilityId $accessibilityId staat bij twee hulpprogramma's." }
            $accessibilityIds[$accessibilityId] = $file
        }
    }

    # Vaste onderdelen (platform): toestemmingsregels die niet van het profiel afhangen, voor Everyone of (account system) alleen voor SYSTEM.
    $platform = Get-RiseValue $data 'platform' $null
    $platformExe = @(Get-RiseValue $platform 'exe' @())
    $platformPackages = @(Get-RiseValue $platform 'packagedApps' @())
    $platformNames = @{}
    foreach ($entry in $platformExe) {
        $file = [string] (Get-RiseValue $entry 'file' '')
        if ([string]::IsNullOrWhiteSpace($file)) { throw 'applocker.json: een platformprogramma mist file.' }
        $binaryName = [string] (Get-RiseValue $entry 'binaryName' '')
        if ([string]::IsNullOrWhiteSpace($binaryName) -or $binaryName -match '[\*\?\\/]') { throw "applocker.json: platform $file heeft geen vaste binaryName (originele bestandsnaam, zonder pad en zonder jokerteken)." }
        $entryPublisher = [string] (Get-RiseValue $entry 'publisher' '')
        if ([string]::IsNullOrWhiteSpace($entryPublisher) -or $entryPublisher -match '[\*\?]') { throw "applocker.json: platform $file mist een vaste publisher." }
        if (@('everyone', 'system') -cnotcontains [string] (Get-RiseValue $entry 'account' '')) { throw "applocker.json: platform $file heeft geen account everyone of system." }
        if (@($list | Where-Object { ([string] $_.file) -ieq $file }).Count -gt 0) { throw "applocker.json: platform $file is een hulpprogramma dat studenten niet mogen starten." }
        $overlap = @(Find-RiseAlToolOverlap -Publisher $entryPublisher -Product '*' -Binary $binaryName -ToolPublisher ([string] $tools.publisher) -Tools $list)
        if ($overlap.Count -gt 0) { throw "applocker.json: platform $file staat ook het hulpprogramma $($overlap[0].file) toe." }
        if ($platformNames.ContainsKey('exe|' + $binaryName.ToLowerInvariant())) { throw "applocker.json: platform $binaryName staat er twee keer." }
        $platformNames['exe|' + $binaryName.ToLowerInvariant()] = $true
    }
    foreach ($entry in $platformPackages) {
        $packageName = [string] (Get-RiseValue $entry 'packageName' '')
        if ([string]::IsNullOrWhiteSpace($packageName) -or $packageName -match '[\*\?]') { throw 'applocker.json: een platformpakket mist een vaste packageName.' }
        $entryPublisher = [string] (Get-RiseValue $entry 'publisher' '')
        if ([string]::IsNullOrWhiteSpace($entryPublisher) -or $entryPublisher -match '[\*\?]') { throw "applocker.json: platform $packageName mist een vaste publisher." }
        if ($platformNames.ContainsKey('appx|' + $packageName.ToLowerInvariant())) { throw "applocker.json: platform $packageName staat er twee keer." }
        $platformNames['appx|' + $packageName.ToLowerInvariant()] = $true
    }
    foreach ($entry in @($platformExe + $platformPackages)) {
        $name = [string] (Get-RiseValue $entry 'packageName' (Get-RiseValue $entry 'file' ''))
        $origin = [string] (Get-RiseValue $entry 'origin' '')
        if ($sourceKeys.Count -gt 0 -and ($origin -eq '' -or $sourceKeys -notcontains $origin)) { throw "applocker.json: platform $name heeft origin '$origin', dat niet in bronnen staat." }
        $evidence = [string] (Get-RiseValue $entry 'evidence' '')
        if ($sourceKeys.Count -gt 0 -and $evidenceKinds -cnotcontains $evidence) { throw "applocker.json: platform $name heeft evidence '$evidence'; verwacht gemeten, afgeleid, richtlijn of derde." }
    }

    # Mappen onder de map Windows waarin gebruikers kunnen schrijven: uitzonderingen op de toestemmingsregel voor Windows.
    foreach ($folder in @(Get-RiseValue $windows 'pathExceptions' @())) {
        $folderPath = [string] (Get-RiseValue $folder 'path' '')
        if ($folderPath -notmatch $macroPattern -or $folderPath -match '\.\.' -or $folderPath -notmatch '\\\*$' -or $folderPath.TrimEnd('*') -match '[\*\?]') {
            throw "applocker.json: windowsFolder.pathExceptions heeft het pad '$folderPath'; verwacht een map onder %WINDIR% of %SYSTEM32% die op \* eindigt, zonder ander jokerteken."
        }
        $evidence = [string] (Get-RiseValue $folder 'evidence' '')
        if ($evidenceKinds -cnotcontains $evidence) { throw "applocker.json: de map $folderPath heeft evidence '$evidence'; verwacht gemeten, afgeleid, richtlijn of derde." }
        $folderSources = @(Get-RiseValue $folder 'source' @())
        if ($folderSources.Count -eq 0) { throw "applocker.json: de map $folderPath heeft geen source." }
        foreach ($source in $folderSources) {
            if ($sourceKeys -notcontains [string] $source) { throw "applocker.json: de map $folderPath noemt de bron '$source', die niet in bronnen staat." }
        }
    }
    return $data
}

function New-RiseAlRuleId {
    param([Parameter(Mandatory)] [string] $Key)
    return (Get-RiseNameGuid -Name ('rise-applocker/' + $Key)).ToString('D')
}

function Add-RiseAlElement {
    param(
        [Parameter(Mandatory)] [System.Xml.XmlNode] $Parent,
        [Parameter(Mandatory)] [string] $Name,
        [System.Collections.IDictionary] $Attributes
    )
    $doc = if ($Parent -is [System.Xml.XmlDocument]) { $Parent } else { $Parent.OwnerDocument }
    $element = $doc.CreateElement($Name)
    if ($null -ne $Attributes) {
        foreach ($key in $Attributes.Keys) { $element.SetAttribute([string] $key, [string] $Attributes[$key]) }
    }
    [void] $Parent.AppendChild($element)
    return $element
}

function Add-RiseAlPublisherCondition {
    param(
        [Parameter(Mandatory)] [System.Xml.XmlNode] $Parent,
        [Parameter(Mandatory)] [string] $Publisher,
        [Parameter(Mandatory)] [string] $Product,
        [Parameter(Mandatory)] [string] $Binary,
        [string] $Low = '*',
        [string] $High = '*'
    )
    $condition = Add-RiseAlElement -Parent $Parent -Name 'FilePublisherCondition' -Attributes ([ordered]@{ PublisherName = $Publisher; ProductName = $Product; BinaryName = $Binary })
    [void] (Add-RiseAlElement -Parent $condition -Name 'BinaryVersionRange' -Attributes ([ordered]@{ LowSection = $Low; HighSection = $High }))
}

function Add-RiseAlRule {
    # Een regel: Kind is Path, Publisher of Hash. $Exceptions is een lijst met objecten { Publisher; Product; Binary }
    # (een uitzondering op uitgever en originele bestandsnaam) of { Path } (een uitzondering op een pad of een map).
    param(
        [Parameter(Mandatory)] [System.Xml.XmlNode] $Collection,
        [Parameter(Mandatory)] [ValidateSet('Path', 'Publisher', 'Hash')] [string] $Kind,
        [Parameter(Mandatory)] [string] $Key,
        [Parameter(Mandatory)] [string] $Name,
        [string] $Description = '',
        [Parameter(Mandatory)] [string] $Sid,
        [Parameter(Mandatory)] [ValidateSet('Allow', 'Deny')] [string] $Action,
        [string] $Path,
        [string] $Publisher,
        [string] $Product = '*',
        [string] $Binary = '*',
        [string] $Low = '*',
        [string] $High = '*',
        [string] $HashData,
        [string] $HashFileName,
        [string] $HashLength,
        [object[]] $Exceptions = @()
    )
    $elementName = switch ($Kind) { 'Path' { 'FilePathRule' } 'Publisher' { 'FilePublisherRule' } 'Hash' { 'FileHashRule' } }
    $rule = Add-RiseAlElement -Parent $Collection -Name $elementName -Attributes ([ordered]@{
            Id = (New-RiseAlRuleId -Key $Key)
            Name = $Name
            Description = $Description
            UserOrGroupSid = $Sid
            Action = $Action
        })
    $conditions = Add-RiseAlElement -Parent $rule -Name 'Conditions'
    switch ($Kind) {
        'Path' { [void] (Add-RiseAlElement -Parent $conditions -Name 'FilePathCondition' -Attributes ([ordered]@{ Path = $Path })) }
        'Publisher' { Add-RiseAlPublisherCondition -Parent $conditions -Publisher $Publisher -Product $Product -Binary $Binary -Low $Low -High $High }
        'Hash' {
            $condition = Add-RiseAlElement -Parent $conditions -Name 'FileHashCondition'
            $attributes = [ordered]@{ Type = 'SHA256'; Data = $HashData; SourceFileName = $HashFileName }
            if (-not [string]::IsNullOrEmpty($HashLength)) { $attributes['SourceFileLength'] = $HashLength }
            [void] (Add-RiseAlElement -Parent $condition -Name 'FileHash' -Attributes $attributes)
        }
    }
    if (@($Exceptions).Count -gt 0) {
        $exceptionsElement = Add-RiseAlElement -Parent $rule -Name 'Exceptions'
        foreach ($exception in $Exceptions) {
            if ($null -ne $exception.PSObject.Properties['Path']) {
                [void] (Add-RiseAlElement -Parent $exceptionsElement -Name 'FilePathCondition' -Attributes ([ordered]@{ Path = [string] $exception.Path }))
            }
            else {
                Add-RiseAlPublisherCondition -Parent $exceptionsElement -Publisher $exception.Publisher -Product $exception.Product -Binary $exception.Binary
            }
        }
    }
}

function ConvertTo-RiseAlHashData {
    param([Parameter(Mandatory)] [string] $Hash)
    $text = $Hash.Trim()
    if ($text -match '^0[xX]') { $text = $text.Substring(2) }
    if ($text -notmatch '^[0-9A-Fa-f]{64}$') { throw "Een AppLocker-bestandshash is een SHA-256 van 64 hex-tekens: $Hash" }
    return ('0x' + $text.ToUpperInvariant())
}

function Expand-RiseAlMacro {
    # Vervangt de macro's %WINDIR% en %SYSTEM32% van AppLocker door het pad op deze machine. Een ander pad blijft staan.
    param([Parameter(Mandatory)] [string] $Path)
    $windows = $env:SystemRoot
    if ([string]::IsNullOrEmpty($windows)) { $windows = $env:WINDIR }
    if ([string]::IsNullOrEmpty($windows)) { $windows = 'C:\Windows' }
    $windows = $windows.TrimEnd('\')
    if ($Path.StartsWith('%WINDIR%', [System.StringComparison]::OrdinalIgnoreCase)) { return ($windows + $Path.Substring(8)) }
    if ($Path.StartsWith('%SYSTEM32%', [System.StringComparison]::OrdinalIgnoreCase)) { return ($windows + '\System32' + $Path.Substring(10)) }
    return $Path
}

function Test-RiseAlPathMatch {
    # Past dit pad op een padvoorwaarde van AppLocker? Het jokerteken * staat voor elke reeks tekens, ook over mappen heen
    # (gemeten met Test-AppLockerPolicy). Hoofdletters tellen niet.
    param([Parameter(Mandatory)] [string] $Path, [Parameter(Mandatory)] [string] $Pattern)
    $regex = '^' + ([regex]::Escape($Pattern) -replace '\\\*', '.*') + '$'
    return [regex]::IsMatch($Path, $regex, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
}

function Get-RiseWritableWindowsFolders {
    <#
    .SYNOPSIS
    Zoekt de mappen onder de map Windows waarin gewone gebruikers bestanden of mappen kunnen maken. Alleen lezen.
    .DESCRIPTION
    Leest de ACL van elke map onder -Root (standaard de map Windows). Een map telt als beschrijfbaar als Users, Authenticated
    Users, Everyone of INTERACTIVE het recht heeft om bestanden te maken of gegevens toe te voegen (CreateFiles of
    AppendData, dus ook Write, Modify en FullControl) in een toegangsregel die voor de map zelf geldt, en geen verbodsregel voor
    dezelfde groep dat recht weghaalt. Een regel die alleen voor wat eronder staat geldt (InheritOnly) telt niet voor de map zelf;
    de mappen eronder krijgen hem wel en worden zelf getoetst. Een koppelpunt wordt niet gevolgd. -Skip noemt mappen direct
    onder -Root die worden overgeslagen. Het resultaat heeft Root, Scanned, Unreadable (mappen waarvan de ACL of de inhoud niet
    te lezen was) en Folders (Path, Relative met %WINDIR%, Principals en Rights). Er wordt niets gewijzigd.
    #>
    [CmdletBinding()]
    param(
        [string] $Root,
        [string[]] $Skip = @()
    )
    if ([string]::IsNullOrEmpty($Root)) { $Root = $env:SystemRoot }
    if ([string]::IsNullOrEmpty($Root)) { $Root = $env:WINDIR }
    $Root = $Root.TrimEnd('\')
    $windows = $env:SystemRoot
    if ([string]::IsNullOrEmpty($windows)) { $windows = $env:WINDIR }

    $names = @{ 'S-1-5-32-545' = 'Users'; 'S-1-5-11' = 'Authenticated Users'; 'S-1-1-0' = 'Everyone'; 'S-1-5-4' = 'INTERACTIVE' }
    $writeBits = [int] ([System.Security.AccessControl.FileSystemRights]::CreateFiles -bor [System.Security.AccessControl.FileSystemRights]::AppendData)
    $inheritOnly = [System.Security.AccessControl.PropagationFlags]::InheritOnly
    $skipNames = @{}
    foreach ($name in $Skip) { $skipNames[([string] $name).ToLowerInvariant()] = $true }
    $accessSections = [System.Security.AccessControl.AccessControlSections]::Access
    $aclExtensions = 'System.IO.FileSystemAclExtensions' -as [type]

    # Een 32-bits proces op 64-bits Windows ziet SysWOW64 als System32. Voor de toegang tot schijf gaat System32 dan via SysNative;
    # in het resultaat blijft het pad System32.
    $nativePrefix = ''
    $displayPrefix = ''
    if ((-not [Environment]::Is64BitProcess) -and [Environment]::Is64BitOperatingSystem -and -not [string]::IsNullOrEmpty($windows)) {
        $displayPrefix = $windows.TrimEnd('\') + '\System32'
        $nativePrefix = $windows.TrimEnd('\') + '\SysNative'
    }

    $folders = New-Object System.Collections.Generic.List[object]
    $stack = New-Object 'System.Collections.Generic.Stack[string]'
    $stack.Push($Root)
    $scanned = 0
    $unreadable = 0
    while ($stack.Count -gt 0) {
        $current = $stack.Pop()
        $scanned++
        $disk = $current
        if ($displayPrefix -ne '' -and $current.StartsWith($displayPrefix, [System.StringComparison]::OrdinalIgnoreCase) -and ($current.Length -eq $displayPrefix.Length -or $current[$displayPrefix.Length] -eq '\')) {
            $disk = $nativePrefix + $current.Substring($displayPrefix.Length)
        }
        try {
            if ($PSVersionTable.PSEdition -eq 'Core') {
                if ($null -ne $aclExtensions) { $acl = $aclExtensions::GetAccessControl((New-Object System.IO.DirectoryInfo($disk)), $accessSections) }
                else { $acl = Get-Acl -LiteralPath $disk -ErrorAction Stop }
            }
            else {
                $acl = (New-Object System.IO.DirectoryInfo($disk)).GetAccessControl($accessSections)
            }
            $allowed = @{}
            $denied = @{}
            foreach ($rule in $acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])) {
                $sid = $rule.IdentityReference.Value
                if (-not $names.ContainsKey($sid)) { continue }
                if (($rule.PropagationFlags -band $inheritOnly) -ne 0) { continue }
                $bits = [int] $rule.FileSystemRights
                if ($rule.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Deny) {
                    $denied[$sid] = [int] $(if ($denied.ContainsKey($sid)) { $denied[$sid] } else { 0 }) -bor $bits
                }
                else {
                    $allowed[$sid] = [int] $(if ($allowed.ContainsKey($sid)) { $allowed[$sid] } else { 0 }) -bor $bits
                }
            }
            $hits = New-Object System.Collections.Generic.List[string]
            foreach ($sid in @($allowed.Keys | Sort-Object)) {
                $effective = $allowed[$sid]
                if ($denied.ContainsKey($sid)) { $effective = $effective -band (-bnot $denied[$sid]) }
                if (($effective -band $writeBits) -ne 0) {
                    $parts = New-Object System.Collections.Generic.List[string]
                    $full = [int] [System.Security.AccessControl.FileSystemRights]::FullControl
                    $modify = [int] [System.Security.AccessControl.FileSystemRights]::Modify
                    if (($effective -band $full) -eq $full) { $parts.Add('FullControl') }
                    elseif (($effective -band $modify) -eq $modify) { $parts.Add('Modify') }
                    else {
                        if (($effective -band [int] [System.Security.AccessControl.FileSystemRights]::CreateFiles) -ne 0) { $parts.Add('CreateFiles') }
                        if (($effective -band [int] [System.Security.AccessControl.FileSystemRights]::AppendData) -ne 0) { $parts.Add('AppendData') }
                    }
                    $hits.Add($names[$sid] + ': ' + ($parts -join '+'))
                }
            }
            if ($hits.Count -gt 0) {
                $relative = $current
                if (-not [string]::IsNullOrEmpty($windows) -and $current.StartsWith($windows, [System.StringComparison]::OrdinalIgnoreCase)) { $relative = '%WINDIR%' + $current.Substring($windows.Length) }
                $folders.Add([pscustomobject]@{ Path = $current; Relative = $relative; Principals = @($hits | ForEach-Object { ($_ -split ':')[0] }); Rights = ($hits -join ' ; ') })
            }
        }
        catch {
            $unreadable++
        }
        try {
            foreach ($child in [System.IO.Directory]::GetDirectories($disk)) {
                $attributes = [System.IO.File]::GetAttributes($child)
                if (($attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                $name = [System.IO.Path]::GetFileName($child)
                if ($current -eq $Root -and $skipNames.ContainsKey($name.ToLowerInvariant())) { continue }
                $stack.Push($current.TrimEnd('\') + '\' + $name)
            }
        }
        catch {
            $unreadable++
        }
    }
    return [pscustomobject]@{ Root = $Root; Scanned = $scanned; Unreadable = $unreadable; Folders = @($folders.ToArray() | Sort-Object Path) }
}

function Test-RiseAlNameMatch {
    # In de naamvelden van een uitgeversregel kent AppLocker het jokerteken *. Geeft $true als de twee namen (of patronen)
    # een bestand gemeen kunnen hebben: het ene past op het andere, hoofdletters tellen niet.
    param([string] $A, [string] $B)
    $toRegex = { param($Pattern) '^' + ([regex]::Escape($Pattern) -replace '\\\*', '.*') + '$' }
    return ([regex]::IsMatch($B, (& $toRegex $A), [System.Text.RegularExpressions.RegexOptions]::IgnoreCase) -or
        [regex]::IsMatch($A, (& $toRegex $B), [System.Text.RegularExpressions.RegexOptions]::IgnoreCase))
}

function Find-RiseAlToolOverlap {
    <#
    .SYNOPSIS
    Geeft de hulpprogramma's terug die een uitgeversregel voor een applicatie zou toestaan.
    .DESCRIPTION
    Een uitzondering op de toestemmingsregel voor de map Windows geldt alleen voor die ene regel. Een andere
    toestemmingsregel voor Everyone die hetzelfde programma noemt, laat het toch starten. Deze toets vergelijkt de regel
    van een applicatie (uitgever, productnaam, originele bestandsnaam) met elk hulpprogramma. Een hulpprogramma met
    BinaryName * (ssh.exe: alle programma's van een product) overlapt als de applicatie dat product noemt, of als de
    bestandsnaam van het hulpprogramma op de bestandsnaam van de applicatie past.
    #>
    param(
        [Parameter(Mandatory)] [string] $Publisher,
        [Parameter(Mandatory)] [string] $Product,
        [Parameter(Mandatory)] [string] $Binary,
        [Parameter(Mandatory)] [string] $ToolPublisher,
        [Parameter(Mandatory)] [object[]] $Tools
    )
    foreach ($tool in $Tools) {
        $toolBinary = [string] (Get-RiseValue $tool 'binaryName' '')
        if ($toolBinary -eq '') { continue }
        if (-not (Test-RiseAlNameMatch -A $Publisher -B $ToolPublisher)) { continue }
        $toolProduct = [string] (Get-RiseValue $tool 'productName' '*')
        $productMatches = ($toolProduct -eq '*') -or (Test-RiseAlNameMatch -A $Product -B $toolProduct)
        if ($toolBinary -eq '*') {
            $representative = ([string] $tool.file).ToUpperInvariant()
            if (($Product -ne '*' -and $productMatches) -or (Test-RiseAlNameMatch -A $Binary -B $representative)) { $tool }
        }
        elseif ($productMatches -and (Test-RiseAlNameMatch -A $Binary -B $toolBinary)) {
            $tool
        }
    }
}

function Get-RiseAppLockerFileHash {
    <#
    .SYNOPSIS
    De AppLocker-bestandshash van een bestand (Get-AppLockerFileInformation). Dat is de Authenticode-hash van een
    PE-bestand en niet de hash van Get-FileHash.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Bestand ontbreekt: $Path" }
    Import-Module AppLocker -ErrorAction Stop
    $information = Get-AppLockerFileInformation -Path $Path -ErrorAction Stop
    $hash = $information.Hash
    if ($null -eq $hash) { throw "Geen bestandshash voor $Path" }
    return [pscustomobject]@{
        Hash = [string] $hash.HashDataString
        Length = [string] $hash.SourceFileLength
        FileName = [string] $hash.SourceFileName
    }
}

function Get-RiseAppLockerXml {
    <#
    .SYNOPSIS
    Bouwt het AppLocker-beleid voor de studenten (bijlage C van het ontwerp), met alleen de applicaties van het profiel.
    .DESCRIPTION
    Exe: de map Windows voor Everyone (met als uitzondering de hulpprogramma's uit applocker.json, op uitgever en
    originele bestandsnaam, en de mappen onder Windows waarin gebruikers kunnen schrijven, op pad), alles voor beheerders,
    de vaste platformprogramma's (applocker.json, platform), en een toestemmingsregel per applicatie in -Apps (hash, anders
    uitgever, anders het volledige pad) en voor de RISE-shell op hash. De standaardregel voor Program Files ontbreekt.
    Script en Windows Installer: alleen beheerders. Packaged apps: beheerders, de vaste platformpakketten en de apps van
    het profiel; omdat de beheerdersregel er altijd staat is de collectie nooit leeg en geldt voor studenten: alleen wat
    een regel noemt.
    DLL-regels staan uit en de handhaving voor services staat uit (geen RuleCollectionExtensions).
    -Apps: objecten met Path en optioneel Hash (SHA-256, AppLocker-hash), Publisher (PublisherName van AppLocker),
    ProductName en BinaryName. Een packaged app heeft PackageName en Publisher. Neem ook de kindprocessen van de
    pakketten op: AppLocker beoordeelt elk programma dat een student start, ook als een applicatie het zelf start.
    -Accessibility: de id's (osk, narrator, magnifier) van de hulpmiddelen voor toegankelijkheid die het profiel aanzet.
    Voor die hulpmiddelen krijgt de regel voor de map Windows geen uitzondering, dus studenten mogen ze starten;
    de andere blijven geweigerd (standaard allemaal, ook utilman.exe en sethc.exe, die buiten het plafond staan).
    Een onbekend id is een fout. Dezelfde uitzondering staat maar een keer in de XML.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $PolicyRoot,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowNull()] [object[]] $Apps,
        [string] $ShellPath,
        [string] $ShellHash,
        [switch] $AuditOnly,
        [string] $StudentGroupSid,
        [AllowEmptyCollection()] [AllowNull()] [string[]] $Accessibility = @()
    )
    $data = Read-RiseAppLockerData -PolicyRoot $PolicyRoot
    $everyone = [string] $data.sids.everyone
    $administrators = [string] $data.sids.administrators
    $toolRules = $data.toolRules
    $publisher = [string] $toolRules.publisher
    $mode = [string] $toolRules.mode
    $tools = @($toolRules.tools)
    $enforcement = $(if ($AuditOnly) { 'AuditOnly' } else { 'Enabled' })

    # De hulpmiddelen voor toegankelijkheid die het profiel aanzet: elk id moet bij een hulpprogramma met een accessibilityId horen.
    $selectableIds = @($tools | Where-Object { $null -ne $_.PSObject.Properties['accessibilityId'] } | ForEach-Object { [string] $_.accessibilityId } | Select-Object -Unique)
    $enabledAccessibility = @{}
    foreach ($accessId in @($Accessibility | Where-Object { -not [string]::IsNullOrEmpty($_) })) {
        if ($selectableIds -cnotcontains $accessId) { throw ("Onbekend hulpmiddel voor toegankelijkheid '" + $accessId + "'; verwacht " + ($selectableIds -join ', ') + '. utilman.exe en sethc.exe staan buiten het plafond.') }
        $enabledAccessibility[$accessId] = $true
    }
    $isEnabledTool = {
        param($Tool)
        if ($null -eq $Tool.PSObject.Properties['accessibilityId']) { return $false }
        return $enabledAccessibility.ContainsKey([string] $Tool.accessibilityId)
    }

    $denySid = $StudentGroupSid
    if ([string]::IsNullOrWhiteSpace($denySid)) { $denySid = [string] (Get-RiseValue $toolRules 'studentGroupSid' '') }
    if ($mode -eq 'deny') {
        if ([string]::IsNullOrWhiteSpace($denySid)) { throw 'De vorm deny vraagt een studentengroep (studentGroupSid of -StudentGroupSid).' }
        if ($denySid -in @($everyone, 'S-1-5-32-545', 'S-1-5-11', $administrators)) {
            throw "De groep $denySid bevat ook beheerders; een verbod wint van de toestemming voor beheerders. Gebruik een groep zonder beheerders of de vorm exceptions."
        }
    }

    $toolFiles = @{}
    $toolExactPaths = New-Object System.Collections.Generic.List[string]
    foreach ($tool in $tools) {
        $toolFiles[([string] $tool.file).ToLowerInvariant()] = $true
        foreach ($toolPath in @(Get-RiseValue $tool 'paths' @())) { $toolExactPaths.Add((Expand-RiseAlMacro -Path ([string] $toolPath))) }
    }
    # De mappen onder Windows waarin gebruikers kunnen schrijven (uitzonderingen op de regel voor de map Windows), met een
    # backslash achteraan, zodat een pad ervan met een voorvoegsel te vergelijken is.
    $folderExceptionList = @(Get-RiseValue $data.windowsFolder 'pathExceptions' @())
    $folderPrefixes = @($folderExceptionList | ForEach-Object { (Expand-RiseAlMacro -Path ([string] $_.path)).TrimEnd('*') })

    $exeApps = New-Object System.Collections.Generic.List[object]
    $packagedApps = New-Object System.Collections.Generic.List[object]
    $seen = @{}
    foreach ($app in @($Apps)) {
        if ($null -eq $app) { continue }
        $packageName = [string] (Get-RiseValue $app 'PackageName' '')
        $path = [string] (Get-RiseValue $app 'Path' '')
        if ($packageName -ne '') {
            $appPublisher = [string] (Get-RiseValue $app 'Publisher' '')
            if ($appPublisher -eq '' -or $appPublisher -eq '*') { throw "Packaged app ${packageName}: een uitgever is verplicht." }
            $key = 'appx|' + $packageName.ToLowerInvariant() + '|' + $appPublisher.ToLowerInvariant()
            if (-not $seen.ContainsKey($key)) { $seen[$key] = $true; $packagedApps.Add([pscustomobject]@{ PackageName = $packageName; Publisher = $appPublisher }) }
            continue
        }
        if ($path -eq '') { throw 'Een applicatie heeft geen Path en geen PackageName.' }
        if ($path -match '[\*\?]' -or $path -match '\.\.') { throw "Een pad zonder jokerteken en zonder .. is verplicht: $path" }
        if ($path -notmatch '^([A-Za-z]:\\|%[A-Za-z]+%\\)') { throw "Een volledig pad is verplicht: $path" }
        if ($path -notmatch '(?i)\.(exe|com)$') { throw "Een toestemmingsregel voor programma's heeft een .exe of .com als doel: $path" }
        $leaf = [System.IO.Path]::GetFileName($path)
        if ($toolFiles.ContainsKey($leaf.ToLowerInvariant())) { throw "$leaf is een hulpprogramma dat studenten niet mogen starten; het kan geen applicatie van het profiel zijn." }
        # Een toestemmingsregel voor een pad in een uitgesloten map, of voor het pad van een hulpprogramma, omzeilt de uitzondering.
        $expandedPath = Expand-RiseAlMacro -Path $path
        foreach ($prefix in $folderPrefixes) {
            if ($prefix -ne '' -and $expandedPath.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "Applicatie ${path}: staat in $prefix, een map onder Windows waarin gebruikers kunnen schrijven. AppLocker sluit die map uit voor studenten; een regel voor dit pad zou dat omzeilen."
            }
        }
        if (@($toolExactPaths | Where-Object { Test-RiseAlPathMatch -Path $expandedPath -Pattern $_ }).Count -gt 0) {
            throw "Applicatie ${path}: dit pad is een hulpprogramma dat studenten niet mogen starten."
        }
        $appHash = [string] (Get-RiseValue $app 'Hash' '')
        $appPublisherName = [string] (Get-RiseValue $app 'Publisher' '')
        if ($appHash -eq '' -and $appPublisherName -ne '') {
            # Een regel op uitgever en bestandsnaam geldt voor elk bestand met die handtekening, waar het ook staat. Hij mag
            # geen hulpprogramma toestaan: een uitzondering op de regel voor de map Windows geldt alleen voor die regel.
            if ($appPublisherName.Trim() -eq '*') { throw "Applicatie ${path}: een uitgever is verplicht en mag geen * zijn." }
            $appBinaryName = [string] (Get-RiseValue $app 'BinaryName' '')
            if ($appBinaryName -eq '') { $appBinaryName = $leaf }
            if ($appBinaryName -match '[\*\?]') { throw "Applicatie ${path}: de originele bestandsnaam mag geen jokerteken hebben." }
            $overlap = @(Find-RiseAlToolOverlap -Publisher $appPublisherName -Product ([string] (Get-RiseValue $app 'ProductName' '*')) -Binary $appBinaryName -ToolPublisher $publisher -Tools $tools)
            if ($overlap.Count -gt 0) {
                throw "Applicatie ${path}: de regel op uitgever en bestandsnaam staat ook het hulpprogramma $($overlap[0].file) toe. Een uitzondering op de regel voor de map Windows geldt alleen voor die regel; een andere toestemmingsregel laat het programma toch starten."
            }
        }
        $key = 'exe|' + $path.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $exeApps.Add([pscustomobject]@{
                Path = $path
                Leaf = $leaf
                Hash = [string] (Get-RiseValue $app 'Hash' '')
                HashLength = [string] (Get-RiseValue $app 'HashLength' '')
                Publisher = [string] (Get-RiseValue $app 'Publisher' '')
                ProductName = [string] (Get-RiseValue $app 'ProductName' '*')
                BinaryName = [string] (Get-RiseValue $app 'BinaryName' '')
            })
    }

    $doc = New-Object System.Xml.XmlDocument
    $root = $doc.CreateElement('AppLockerPolicy')
    $root.SetAttribute('Version', '1')
    [void] $doc.AppendChild($root)

    # Packaged apps
    $appx = Add-RiseAlElement -Parent $root -Name 'RuleCollection' -Attributes ([ordered]@{ Type = 'Appx'; EnforcementMode = $enforcement })
    Add-RiseAlRule -Collection $appx -Kind Publisher -Key 'appx/administrators' -Name 'Beheerders: alle packaged apps' -Description 'Beheerders mogen alle packaged apps starten. Door deze regel is de collectie nooit leeg.' -Sid $administrators -Action Allow -Publisher '*' -Product '*' -Binary '*' -Low '0.0.0.0' -High '*'
    foreach ($packaged in @($packagedApps | Sort-Object PackageName, Publisher)) {
        Add-RiseAlRule -Collection $appx -Kind Publisher -Key ('appx/app/' + $packaged.PackageName.ToLowerInvariant() + '/' + $packaged.Publisher.ToLowerInvariant()) -Name ('Profiel: ' + $packaged.PackageName) -Description 'Packaged app van het profiel.' -Sid $everyone -Action Allow -Publisher $packaged.Publisher -Product $packaged.PackageName -Binary '*' -Low '0.0.0.0' -High '*'
    }
    $platform = Get-RiseValue $data 'platform' $null
    foreach ($packaged in @(Get-RiseValue $platform 'packagedApps' @())) {
        Add-RiseAlRule -Collection $appx -Kind Publisher -Key ('appx/platform/' + ([string] $packaged.packageName).ToLowerInvariant()) -Name ('Platform: ' + $packaged.packageName) -Description 'Vast onderdeel van elke studentsessie (applocker.json, platform).' -Sid $everyone -Action Allow -Publisher ([string] $packaged.publisher) -Product ([string] $packaged.packageName) -Binary '*' -Low '0.0.0.0' -High '*'
    }

    # DLL-regels staan uit: applicatiecontrole beoordeelt de DLL's.
    [void] (Add-RiseAlElement -Parent $root -Name 'RuleCollection' -Attributes ([ordered]@{ Type = 'Dll'; EnforcementMode = 'NotConfigured' }))

    # Programma's
    $exe = Add-RiseAlElement -Parent $root -Name 'RuleCollection' -Attributes ([ordered]@{ Type = 'Exe'; EnforcementMode = $enforcement })
    # Uitzonderingen op de regel voor de map Windows: de mappen waarin gebruikers kunnen schrijven (altijd) en de
    # hulpprogramma's (in de vorm exceptions), op uitgever en originele bestandsnaam of, zonder naam, op pad.
    $exceptions = @()
    $exceptionKeys = @{}
    if ($mode -eq 'exceptions') {
        foreach ($tool in $tools) {
            if (& $isEnabledTool $tool) { continue }
            $toolBinary = [string] (Get-RiseValue $tool 'binaryName' '')
            if ($toolBinary -ne '') {
                $toolProduct = [string] (Get-RiseValue $tool 'productName' '*')
                $exceptionKey = ($publisher + '|' + $toolProduct + '|' + $toolBinary).ToLowerInvariant()
                if (-not $exceptionKeys.ContainsKey($exceptionKey)) {
                    $exceptionKeys[$exceptionKey] = $true
                    $exceptions += [pscustomobject]@{ Publisher = $publisher; Product = $toolProduct; Binary = $toolBinary }
                }
            }
            foreach ($toolPath in @(Get-RiseValue $tool 'paths' @())) {
                $exceptionKey = ('path|' + [string] $toolPath).ToLowerInvariant()
                if (-not $exceptionKeys.ContainsKey($exceptionKey)) {
                    $exceptionKeys[$exceptionKey] = $true
                    $exceptions += [pscustomobject]@{ Path = [string] $toolPath }
                }
            }
        }
    }
    foreach ($folder in $folderExceptionList) { $exceptions += [pscustomobject]@{ Path = [string] $folder.path } }
    Add-RiseAlRule -Collection $exe -Kind Path -Key 'exe/windows' -Name ([string] (Get-RiseValue $data.windowsFolder 'naam' 'Standaardregel: alle bestanden in de map Windows')) -Description 'Everyone mag programma''s in de map Windows starten, behalve de hulpprogramma''s die studenten niet mogen gebruiken en de mappen onder Windows waarin gebruikers kunnen schrijven.' -Sid $everyone -Action Allow -Path ([string] $data.windowsFolder.path) -Exceptions $exceptions
    Add-RiseAlRule -Collection $exe -Kind Path -Key 'exe/administrators' -Name 'Standaardregel: alle bestanden voor beheerders' -Description 'Beheerders mogen alles starten.' -Sid $administrators -Action Allow -Path '*'

    foreach ($entry in @(Get-RiseValue $platform 'exe' @())) {
        $binary = ([string] $entry.binaryName).ToUpperInvariant()
        $platformSid = if ([string] $entry.account -ceq 'system') { [string] $data.sids.system } else { $everyone }
        Add-RiseAlRule -Collection $exe -Kind Publisher -Key ('exe/platform/' + $binary.ToLowerInvariant()) -Name ('Platform: ' + $entry.file) -Description 'Vast onderdeel, op uitgever en originele bestandsnaam (applocker.json, platform).' -Sid $platformSid -Action Allow -Publisher ([string] $entry.publisher) -Product '*' -Binary $binary
    }

    foreach ($app in @($exeApps | Sort-Object Path)) {
        $name = 'Profiel: ' + $app.Leaf
        if ($app.Hash -ne '') {
            Add-RiseAlRule -Collection $exe -Kind Hash -Key ('exe/app/' + $app.Path.ToLowerInvariant()) -Name $name -Description 'Applicatie van het profiel, op hash.' -Sid $everyone -Action Allow -HashData (ConvertTo-RiseAlHashData -Hash $app.Hash) -HashFileName $app.Leaf -HashLength $app.HashLength
        }
        elseif ($app.Publisher -ne '') {
            $binary = $(if ($app.BinaryName -ne '') { $app.BinaryName.ToUpperInvariant() } else { $app.Leaf.ToUpperInvariant() })
            Add-RiseAlRule -Collection $exe -Kind Publisher -Key ('exe/app/' + $app.Path.ToLowerInvariant()) -Name $name -Description 'Applicatie van het profiel, op uitgever en originele bestandsnaam.' -Sid $everyone -Action Allow -Publisher $app.Publisher -Product $app.ProductName -Binary $binary
        }
        else {
            Add-RiseAlRule -Collection $exe -Kind Path -Key ('exe/app/' + $app.Path.ToLowerInvariant()) -Name $name -Description 'Applicatie van het profiel, op volledig pad.' -Sid $everyone -Action Allow -Path $app.Path
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($ShellPath) -or -not [string]::IsNullOrWhiteSpace($ShellHash)) {
        $shellName = $(if (-not [string]::IsNullOrWhiteSpace($ShellPath)) { [System.IO.Path]::GetFileName($ShellPath) } else { 'RiseShell.exe' })
        $hash = $ShellHash
        $length = ''
        if ([string]::IsNullOrWhiteSpace($hash)) {
            $information = Get-RiseAppLockerFileHash -Path $ShellPath
            $hash = $information.Hash
            $length = $information.Length
        }
        Add-RiseAlRule -Collection $exe -Kind Hash -Key 'exe/shell' -Name 'RISE-shell' -Description 'De RISE-shell, op hash.' -Sid $everyone -Action Allow -HashData (ConvertTo-RiseAlHashData -Hash $hash) -HashFileName $shellName -HashLength $length
    }

    if ($mode -eq 'deny') {
        foreach ($tool in $tools) {
            if (& $isEnabledTool $tool) { continue }
            $toolBinary = [string] (Get-RiseValue $tool 'binaryName' '')
            if ($toolBinary -ne '') {
                Add-RiseAlRule -Collection $exe -Kind Publisher -Key ('exe/deny/' + ([string] $tool.file).ToLowerInvariant() + '/' + $toolBinary.ToLowerInvariant()) -Name ('Studenten: ' + $tool.file + ' niet toegestaan') -Description 'Verbod op uitgever en originele bestandsnaam.' -Sid $denySid -Action Deny -Publisher $publisher -Product ([string] (Get-RiseValue $tool 'productName' '*')) -Binary $toolBinary
            }
            foreach ($toolPath in @(Get-RiseValue $tool 'paths' @())) {
                Add-RiseAlRule -Collection $exe -Kind Path -Key ('exe/deny-path/' + ([string] $toolPath).ToLowerInvariant()) -Name ('Studenten: ' + $tool.file + ' niet toegestaan (pad)') -Description 'Verbod op het pad van een hulpprogramma zonder originele bestandsnaam.' -Sid $denySid -Action Deny -Path ([string] $toolPath)
            }
        }
    }

    # Windows Installer en scripts: alleen beheerders.
    $msi = Add-RiseAlElement -Parent $root -Name 'RuleCollection' -Attributes ([ordered]@{ Type = 'Msi'; EnforcementMode = $enforcement })
    Add-RiseAlRule -Collection $msi -Kind Path -Key 'msi/administrators' -Name 'Alleen beheerders: Windows Installer' -Description 'Voor studenten staat er geen toestemmingsregel.' -Sid $administrators -Action Allow -Path '*'
    $script = Add-RiseAlElement -Parent $root -Name 'RuleCollection' -Attributes ([ordered]@{ Type = 'Script'; EnforcementMode = $enforcement })
    Add-RiseAlRule -Collection $script -Kind Path -Key 'script/administrators' -Name 'Alleen beheerders: scripts' -Description 'Voor studenten staat er geen toestemmingsregel.' -Sid $administrators -Action Allow -Path '*'

    $settings = New-Object System.Xml.XmlWriterSettings
    $settings.OmitXmlDeclaration = $true
    $settings.Indent = $true
    $settings.IndentChars = '  '
    $settings.NewLineChars = "`r`n"
    $settings.NewLineHandling = [System.Xml.NewLineHandling]::Replace
    $writer = New-Object System.IO.StringWriter
    $xmlWriter = [System.Xml.XmlWriter]::Create($writer, $settings)
    try {
        $doc.Save($xmlWriter)
    }
    finally {
        $xmlWriter.Close()
    }
    return $writer.ToString()
}

#endregion

#region AppLocker: samenvatting, toepassen en staat

function Get-RiseAppLockerSummary {
    <#
    .SYNOPSIS
    Een samenvatting van een AppLocker-beleid (XML-tekst): per collectie de modus en de regels, plus een vingerafdruk.
    .DESCRIPTION
    De vingerafdruk is een SHA-256 over de collecties en regels (actie, groep en voorwaarden, zonder naam, beschrijving
    en ID). Dezelfde regels geven dezelfde vingerafdruk, ook als AppLocker de XML anders opmaakt.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Xml)
    $doc = New-Object System.Xml.XmlDocument
    $doc.LoadXml($Xml)
    $root = $doc.DocumentElement
    if ($root.LocalName -ne 'AppLockerPolicy') { throw 'Het hoofdelement is geen AppLockerPolicy.' }
    $collections = New-Object System.Collections.Generic.List[object]
    $lines = New-Object System.Collections.Generic.List[string]
    $servicesMode = 'NotConfigured'
    foreach ($collection in @($root.SelectNodes('RuleCollection') | Sort-Object { $_.GetAttribute('Type') })) {
        $type = $collection.GetAttribute('Type')
        $mode = $collection.GetAttribute('EnforcementMode')
        $services = $collection.SelectSingleNode('RuleCollectionExtensions/ThresholdExtensions/Services')
        if ($null -ne $services -and $services.GetAttribute('EnforcementMode') -eq 'Enabled') { $servicesMode = 'Enabled' }
        $rules = New-Object System.Collections.Generic.List[object]
        foreach ($rule in @($collection.SelectNodes('FilePathRule | FilePublisherRule | FileHashRule'))) {
            $kind = $rule.LocalName -replace '^File(.*)Rule$', '$1'
            $condition = ''
            $conditionNode = $rule.SelectSingleNode('Conditions/*')
            if ($null -ne $conditionNode) { $condition = ConvertTo-RiseAlConditionText -Node $conditionNode }
            $exceptionTexts = @($rule.SelectNodes('Exceptions/*') | ForEach-Object { ConvertTo-RiseAlConditionText -Node $_ } | Sort-Object)
            $rules.Add([pscustomobject]@{
                    Kind = $kind
                    Action = $rule.GetAttribute('Action')
                    Sid = $rule.GetAttribute('UserOrGroupSid')
                    Name = $rule.GetAttribute('Name')
                    Condition = $condition
                    Exceptions = $exceptionTexts
                })
        }
        $collections.Add([pscustomobject]@{ Type = $type; EnforcementMode = $mode; RuleCount = $rules.Count; Rules = $rules.ToArray() })
        $lines.Add('collection|' + $type + '|' + $mode)
        $ruleLines = @($rules | ForEach-Object { 'rule|' + $_.Action + '|' + $_.Sid + '|' + $_.Condition + '|' + ($_.Exceptions -join ';') } | Sort-Object)
        foreach ($line in $ruleLines) { $lines.Add($line) }
    }
    $lines.Add('services|' + $servicesMode)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes(($lines -join "`n")))
    }
    finally {
        $sha.Dispose()
    }
    return [pscustomobject]@{
        Collections = $collections.ToArray()
        ServicesEnforcement = $servicesMode
        Fingerprint = (-join ($bytes | ForEach-Object { $_.ToString('x2') }))
    }
}

function ConvertTo-RiseAlConditionText {
    param([Parameter(Mandatory)] [System.Xml.XmlNode] $Node)
    switch ($Node.LocalName) {
        'FilePathCondition' { return ('path:' + $Node.GetAttribute('Path').ToLowerInvariant()) }
        'FilePublisherCondition' {
            $range = $Node.SelectSingleNode('BinaryVersionRange')
            $rangeText = ''
            if ($null -ne $range) { $rangeText = $range.GetAttribute('LowSection') + '-' + $range.GetAttribute('HighSection') }
            return ('publisher:' + $Node.GetAttribute('PublisherName').ToLowerInvariant() + '|' + $Node.GetAttribute('ProductName').ToLowerInvariant() + '|' + $Node.GetAttribute('BinaryName').ToLowerInvariant() + '|' + $rangeText)
        }
        'FileHashCondition' {
            $hash = $Node.SelectSingleNode('FileHash')
            if ($null -eq $hash) { return 'hash:' }
            return ('hash:' + $hash.GetAttribute('Type').ToLowerInvariant() + ':' + $hash.GetAttribute('Data').ToLowerInvariant())
        }
        default { return ('onbekend:' + $Node.LocalName) }
    }
}

function Get-RiseAppLockerFingerprint {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [string] $Xml)
    return (Get-RiseAppLockerSummary -Xml $Xml).Fingerprint
}

function New-RiseTempPolicyFile {
    # AppLocker leest het beleid uit een bestand (-XmlPolicy). Dat is de gedocumenteerde weg en heeft het .NET-type
    # van AppLocker niet nodig: dat type is na Import-Module niet op elke machine al geladen.
    param([Parameter(Mandatory)] [string] $Xml)
    $path = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-applocker-' + [guid]::NewGuid().ToString('N') + '.xml')
    [System.IO.File]::WriteAllText($path, $Xml, (New-Object System.Text.UTF8Encoding($false)))
    return $path
}

function Invoke-RiseAppLocker {
    # De echte uitvoering. Een test geeft zijn eigen Runner mee met dezelfde vorm: param($Action, $Arguments).
    param(
        [Parameter(Mandatory)] [string] $Action,
        [hashtable] $Arguments = @{}
    )
    switch ($Action) {
        'validate-policy' {
            Import-Module AppLocker -ErrorAction Stop
            $file = New-RiseTempPolicyFile -Xml ([string] $Arguments['Xml'])
            try {
                # Test-AppLockerPolicy leest en controleert het beleid en geeft een fout bij ongeldige XML.
                $probe = Join-Path $env:WINDIR 'System32\cmd.exe'
                [void] (Test-AppLockerPolicy -XmlPolicy $file -Path $probe -User Everyone -ErrorAction Stop)
            }
            finally {
                Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
            }
            return 'ok'
        }
        'set-policy' {
            Import-Module AppLocker -ErrorAction Stop
            $file = New-RiseTempPolicyFile -Xml ([string] $Arguments['Xml'])
            try {
                Set-AppLockerPolicy -XmlPolicy $file -ErrorAction Stop
            }
            finally {
                Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
            }
            return 'ok'
        }
        'local-policy' {
            Import-Module AppLocker -ErrorAction Stop
            return [string] (Get-AppLockerPolicy -Local -Xml -ErrorAction Stop)
        }
        'effective-policy' {
            Import-Module AppLocker -ErrorAction Stop
            return [string] (Get-AppLockerPolicy -Effective -Xml -ErrorAction Stop)
        }
        'appid-auto' {
            # De service Application Identity is beschermd: Set-Service faalt, sc.exe werkt (Learn, configure-the-application-identity-service).
            $tool = Get-RiseNativeSystemPath -Relative 'sc.exe'
            $previous = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                $output = @(& $tool config appidsvc start= auto 2>&1)
                $exitCode = $LASTEXITCODE
            }
            finally {
                $ErrorActionPreference = $previous
            }
            if ($exitCode -ne 0) { throw ('sc.exe config appidsvc gaf exitcode {0}: {1}' -f $exitCode, (@($output | ForEach-Object { $_.ToString() }) -join ' ')) }
            return 'ok'
        }
        'service-state' {
            $service = Get-Service -Name 'appidsvc' -ErrorAction Stop
            return [pscustomobject]@{ StartType = [string] $service.StartType; Status = [string] $service.Status }
        }
        default { throw "Onbekende actie: $Action" }
    }
}

function Set-RiseAppLockerPolicy {
    <#
    .SYNOPSIS
    Zet het AppLocker-beleid van de machine. Standaard een plan; met -Apply wordt het beleid gezet.
    .DESCRIPTION
    De stappen: de XML controleren, de service Application Identity op automatisch zetten (sc.exe config appidsvc
    start= auto; Set-Service werkt niet op een beschermde service), het lokale beleid zetten en teruglezen. De
    service gaat eerst: een mislukking daarna laat een beleid achter dat nog niet handhaaft, nooit andersom.
    De service wordt niet gestart; de herstart na de eerste start doet dat.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Xml,
        [switch] $Apply,
        [scriptblock] $Runner
    )
    $summary = Get-RiseAppLockerSummary -Xml $Xml
    $validTypes = @('Appx', 'Dll', 'Exe', 'Msi', 'Script')
    foreach ($collection in $summary.Collections) {
        if ($validTypes -notcontains $collection.Type) { throw "Onbekende regelcollectie: $($collection.Type)" }
        if (@('NotConfigured', 'AuditOnly', 'Enabled') -notcontains $collection.EnforcementMode) { throw "Onbekende handhavingsmodus in $($collection.Type): $($collection.EnforcementMode)" }
    }
    $items = @(
        [pscustomobject]@{ Order = 1; Id = 'validate-policy'; Description = 'De XML laten controleren door AppLocker (Test-AppLockerPolicy leest en controleert het beleid).'; Command = 'Test-AppLockerPolicy -XmlPolicy <bestand> -Path <programma> -User Everyone' }
        [pscustomobject]@{ Order = 2; Id = 'appid-auto'; Description = 'De service Application Identity op automatisch zetten.'; Command = 'sc.exe config appidsvc start= auto' }
        [pscustomobject]@{ Order = 3; Id = 'set-policy'; Description = 'Het lokale AppLocker-beleid zetten.'; Command = 'Set-AppLockerPolicy -XmlPolicy <bestand>' }
        [pscustomobject]@{ Order = 4; Id = 'local-policy'; Description = 'Het lokale beleid teruglezen en de vingerafdruk vergelijken.'; Command = 'Get-AppLockerPolicy -Local -Xml' }
    )
    $mode = 'plan'
    if ($Apply) {
        if ($null -eq $Runner) { $Runner = { param($Action, $Arguments) Invoke-RiseAppLocker -Action $Action -Arguments $Arguments } }
        [void] (& $Runner 'validate-policy' @{ Xml = $Xml })
        [void] (& $Runner 'appid-auto' @{})
        [void] (& $Runner 'set-policy' @{ Xml = $Xml })
        $readBack = [string] (& $Runner 'local-policy' @{})
        $actual = (Get-RiseAppLockerSummary -Xml $readBack).Fingerprint
        if ($actual -ne $summary.Fingerprint) { throw 'Het teruggelezen AppLocker-beleid wijkt af van het beleid dat is gezet.' }
        $mode = 'applied'
    }
    return [pscustomobject]@{
        Mode = $mode
        Fingerprint = $summary.Fingerprint
        Collections = $summary.Collections
        ServicesEnforcement = $summary.ServicesEnforcement
        Items = $items
    }
}

function Get-RiseAppLockerState {
    <#
    .SYNOPSIS
    De staat van AppLocker op de VM: de service en een samenvatting van het effectieve beleid, voor de probe.
    .DESCRIPTION
    -Runner vervangt de echte aanroepen (param($Action, $Arguments); acties effective-policy en service-state).
    #>
    [CmdletBinding()]
    param([scriptblock] $Runner)
    if ($null -eq $Runner) { $Runner = { param($Action, $Arguments) Invoke-RiseAppLocker -Action $Action -Arguments $Arguments } }
    $service = $null
    try { $service = & $Runner 'service-state' @{} } catch { $service = $null }
    $xml = ''
    try { $xml = [string] (& $Runner 'effective-policy' @{}) } catch { $xml = '' }
    $startType = $(if ($null -ne $service) { [string] (Get-RiseValue $service 'StartType' '') } else { '' })
    $status = $(if ($null -ne $service) { [string] (Get-RiseValue $service 'Status' '') } else { '' })
    $summary = $null
    if (-not [string]::IsNullOrWhiteSpace($xml)) {
        try { $summary = Get-RiseAppLockerSummary -Xml $xml } catch { $summary = $null }
    }
    $collections = @()
    if ($null -ne $summary) { $collections = @($summary.Collections) }
    return [pscustomobject]@{
        ServiceStartType = $startType
        ServiceStatus = $status
        ServiceAutomatic = ($startType -eq 'Automatic')
        ServiceRunning = ($status -eq 'Running')
        PolicyPresent = ($null -ne $summary -and $collections.Count -gt 0)
        Collections = $collections
        EnforcedCollections = @($collections | Where-Object { $_.EnforcementMode -eq 'Enabled' } | ForEach-Object { $_.Type })
        ServicesEnforcement = $(if ($null -ne $summary) { $summary.ServicesEnforcement } else { 'NotConfigured' })
        Fingerprint = $(if ($null -ne $summary) { $summary.Fingerprint } else { '' })
    }
}

function Get-RiseAppLockerAccessibility {
    <#
    .SYNOPSIS
    Welke hulpmiddelen voor toegankelijkheid een student volgens het effectieve AppLocker-beleid kan starten, voor de probe.
    .DESCRIPTION
    Leest het effectieve beleid (Get-RiseAppLockerState) en zoekt de uitzonderingen op de regel voor de map Windows voor Everyone (collectie Exe).
    Een hulpprogramma met toegankelijkheid true in applocker.json dat daar geen uitzondering heeft, mag een student starten. Het resultaat heeft
    PolicyPresent (de regel voor de map Windows is gevonden), Open (de id's van de hulpmiddelen die een profiel kan aanzetten en die nu starten:
    osk, narrator en magnifier) en FixedOpen (de bestanden zonder id, utilman.exe en sethc.exe, die nu starten en dat nooit mogen). -State is een
    al gelezen Get-RiseAppLockerState; -Runner vervangt de echte aanroepen (zie Get-RiseAppLockerState).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $PolicyRoot,
        [scriptblock] $Runner,
        $State
    )
    $data = Read-RiseAppLockerData -PolicyRoot $PolicyRoot
    if ($null -eq $State) { $State = Get-RiseAppLockerState -Runner $Runner }
    $everyone = [string] $data.sids.everyone
    $publisher = ([string] $data.toolRules.publisher).ToLowerInvariant()
    $windowsCondition = 'path:' + ([string] $data.windowsFolder.path).ToLowerInvariant()
    $exceptions = $null
    foreach ($collection in @($State.Collections | Where-Object { $_.Type -ceq 'Exe' })) {
        foreach ($rule in @($collection.Rules)) {
            if ($rule.Kind -ceq 'Path' -and $rule.Action -ceq 'Allow' -and $rule.Sid -ceq $everyone -and $rule.Condition -ceq $windowsCondition) {
                $exceptions = @($rule.Exceptions | ForEach-Object { [string] $_ })
            }
        }
    }
    $open = New-Object System.Collections.Generic.List[string]
    $fixedOpen = New-Object System.Collections.Generic.List[string]
    if ($null -ne $exceptions) {
        foreach ($tool in @($data.toolRules.tools | Where-Object { $null -ne $_.PSObject.Properties['toegankelijkheid'] -and $_.toegankelijkheid -eq $true })) {
            $key = 'publisher:' + $publisher + '|' + ([string] (Get-RiseValue $tool 'productName' '*')).ToLowerInvariant() + '|' + ([string] (Get-RiseValue $tool 'binaryName' '')).ToLowerInvariant() + '|'
            $blocked = (@($exceptions | Where-Object { $_.StartsWith($key, [System.StringComparison]::Ordinal) }).Count -gt 0)
            if ($blocked) { continue }
            if ($null -ne $tool.PSObject.Properties['accessibilityId']) { $open.Add([string] $tool.accessibilityId) }
            else { $fixedOpen.Add(([string] $tool.file).ToLowerInvariant()) }
        }
    }
    return [pscustomobject]@{
        PolicyPresent = ($null -ne $exceptions)
        Open = [string[]] @($open.ToArray() | Sort-Object)
        FixedOpen = [string[]] @($fixedOpen.ToArray() | Sort-Object)
    }
}

#endregion

Export-ModuleMember -Function @(
    'Get-RiseAppControlPolicyId',
    'Enable-RiseAppControlPack',
    'Enable-RiseAppControlBase',
    'Get-RiseAppControlState',
    'Get-RiseAppControlBaseStatus',
    'ConvertFrom-RiseCiOptionsHex',
    'Get-RiseAppLockerXml',
    'Get-RiseWritableWindowsFolders',
    'Get-RiseAppLockerFileHash',
    'Get-RiseAppLockerSummary',
    'Get-RiseAppLockerFingerprint',
    'Set-RiseAppLockerPolicy',
    'Get-RiseAppLockerState',
    'Get-RiseAppLockerAccessibility'
)
