#Requires -Version 7.1
[CmdletBinding()]
param(
    # Een XML-bestand met gebeurtenissen, of een map met zulke bestanden (ook in submappen).
    [Parameter(Mandatory)]
    [string] $Path,

    # platform-signers.json. Alleen om te melden wat er al in staat. Het bestand wordt nooit gewijzigd.
    [string] $ExistingSigners,

    # Eén regel JSON in plaats van ingesprongen JSON.
    [switch] $Compress
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Haalt de kandidaat-ondertekenaars van de platformonderdelen uit de gebeurtenissen 3076, 3077 en 3089 van
# Microsoft-Windows-CodeIntegrity/Operational (proef 2). Een test-VM draait de toegestane lijst in auditmodus
# zonder deze ondertekenaars; elk bestand dat het beleid zou weigeren, geeft een gebeurtenis 3076 (audit) of
# 3077 (gehandhaafd). Gebeurtenis 3089 hoort bij zo'n gebeurtenis (zelfde Correlation ActivityID) en heeft per
# handtekening de uitgever, de CA en de TBS-hashes. Het resultaat is JSON op de uitvoer.
#
# De tool beslist niets. Een mens leest de lijst en zet de gekozen ondertekenaar met de hand in platform-signers.json
# met status 'vastgesteld'. De uitvoer heeft geen paden van de machine waarop de tool draait en geen computernaam.

$script:FileEventIds = @(3076, 3077)
$script:SignatureEventId = 3089
$script:ClassOrder = @{ 'platform' = 0; 'gemengd' = 1; 'RISE' = 2; 'onbekend' = 3 }

# Paden (zonder het volume) die bij de platformonderdelen horen. De component is alleen een aanwijzing.
$script:PlatformPaths = @(
    [pscustomobject]@{ Pattern = '^\\windowsazure\\guestagent_'; Component = 'azure-guest-agent' }
    [pscustomobject]@{ Pattern = '^\\windowsazure\\'; Component = $null }
    [pscustomobject]@{ Pattern = '^\\packages\\plugins\\'; Component = 'azure-extension-handlers' }
    [pscustomobject]@{ Pattern = '^\\program files\\microsoft rdinfra\\'; Component = 'avd' }
    [pscustomobject]@{ Pattern = '^\\deployagent\\'; Component = 'avd' }
)
$script:RisePaths = @('^\\rise\\', '^\\program files\\rise\\')
# Mappen die op het besturingssysteemvolume staan; daarmee zoeken we de schijf die als C: wordt getoond.
$script:SystemFolderPattern = '^(windows|program files|program files \(x86\)|programdata|users|windowsazure|packages|rise)\\'

function ConvertTo-FieldKey {
    param([string] $Name)
    return (($Name -replace '[\s_]', '').ToLowerInvariant())
}

function Get-Field {
    # Zoekt een veld op naam; spaties en hoofdletters tellen niet mee. Geeft '' als het veld ontbreekt.
    param(
        [Parameter(Mandatory)] [hashtable] $Data,
        [Parameter(Mandatory)] [string[]] $Names
    )
    foreach ($name in $Names) {
        $key = ConvertTo-FieldKey $name
        if ($Data.ContainsKey($key)) { return [string] $Data[$key] }
    }
    return ''
}

function Get-OptionalProperty {
    param([AllowNull()] [object] $InputObject, [Parameter(Mandatory)] [string] $Name, [AllowNull()] [object] $Default = $null)
    if ($null -eq $InputObject) { return $Default }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $Default }
    return $property.Value
}

function Sort-ByKey {
    # Sorteert op een tekstsleutel met een vaste volgorde (ordinaal), onafhankelijk van de taalinstelling.
    # Array.Sort(sleutels, items, vergelijker) sorteert in PowerShell de items niet mee; daarom een SortedDictionary.
    param([AllowEmptyCollection()] [object[]] $Items, [Parameter(Mandatory)] [scriptblock] $Key)
    $list = @($Items)
    if ($list.Count -le 1) { return $list }
    $sorted = [System.Collections.Generic.SortedDictionary[string, object]]::new([System.StringComparer]::Ordinal)
    for ($i = 0; $i -lt $list.Count; $i++) {
        $sorted.Add(([string] (& $Key $list[$i])) + [char] 0 + $i.ToString('D9'), $list[$i])
    }
    return @($sorted.Values)
}

function Get-MostCommon {
    # De meest voorkomende waarde; bij gelijk aantal de eerste in ordinale volgorde.
    param([AllowEmptyCollection()] [string[]] $Values)
    $counts = @{}
    foreach ($value in $Values) {
        if ([string]::IsNullOrEmpty($value)) { continue }
        if (-not $counts.ContainsKey($value)) { $counts[$value] = 0 }
        $counts[$value]++
    }
    $best = ''
    foreach ($value in (Sort-ByKey -Items @($counts.Keys) -Key { param($v) $v })) {
        if ($best -eq '' -or $counts[$value] -gt $counts[$best]) { $best = $value }
    }
    return $best
}

function Get-DistinctSorted {
    param([AllowEmptyCollection()] [string[]] $Values)
    $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($value in $Values) { if (-not [string]::IsNullOrEmpty($value)) { [void] $set.Add($value) } }
    return @(Sort-ByKey -Items @($set) -Key { param($v) $v })
}

function Get-InputFiles {
    param([Parameter(Mandatory)] [string] $Item)
    $full = [System.IO.Path]::GetFullPath($Item)
    if (Test-Path -LiteralPath $full -PathType Leaf) { return @($full) }
    if (-not (Test-Path -LiteralPath $full -PathType Container)) {
        throw ('Het pad bestaat niet: ' + (Split-Path -Leaf $full))
    }
    $root = $full.TrimEnd('\', '/')
    $found = @(Get-ChildItem -LiteralPath $full -Recurse -File -Filter '*.xml')
    return @(Sort-ByKey -Items $found -Key { param($f) $f.FullName.Substring($root.Length).ToLowerInvariant() } | ForEach-Object { $_.FullName })
}

function ConvertFrom-AuditEventXml {
    param([Parameter(Mandatory)] [string] $Xml)
    $doc = [System.Xml.XmlDocument]::new()
    $doc.XmlResolver = $null
    $doc.LoadXml($Xml)
    $root = $doc.DocumentElement
    $system = $root.SelectSingleNode("*[local-name()='System']")
    if ($null -eq $system) { return $null }
    $idNode = $system.SelectSingleNode("*[local-name()='EventID']")
    if ($null -eq $idNode) { return $null }
    $id = 0
    if (-not [int]::TryParse($idNode.InnerText.Trim(), [ref] $id)) { return $null }

    $version = ''
    $recordId = ''
    $time = ''
    $activity = ''
    $node = $system.SelectSingleNode("*[local-name()='Version']")
    if ($null -ne $node) { $version = $node.InnerText.Trim() }
    $node = $system.SelectSingleNode("*[local-name()='EventRecordID']")
    if ($null -ne $node) { $recordId = $node.InnerText.Trim() }
    $node = $system.SelectSingleNode("*[local-name()='TimeCreated']")
    if ($null -ne $node) { $time = $node.GetAttribute('SystemTime') }
    $node = $system.SelectSingleNode("*[local-name()='Correlation']")
    if ($null -ne $node) { $activity = $node.GetAttribute('ActivityID').Trim().Trim('{', '}').ToLowerInvariant() }

    $data = @{}
    foreach ($item in $root.SelectNodes("*[local-name()='EventData']/*[local-name()='Data']")) {
        $name = $item.GetAttribute('Name')
        if ([string]::IsNullOrEmpty($name)) { continue }
        $key = ConvertTo-FieldKey $name
        if (-not $data.ContainsKey($key)) { $data[$key] = $item.InnerText.Trim() }
    }
    return [pscustomobject]@{ Id = $id; Version = $version; RecordId = $recordId; Time = $time; Activity = $activity; Data = $data }
}

function Read-AuditEvents {
    # Leest alle <Event>-elementen uit de bestanden. Een bestand mag één gebeurtenis hebben, meerdere achter
    # elkaar (zoals wevtutil ze schrijft) of een wortelelement zoals <Events> eromheen.
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $Files)
    $events = [System.Collections.Generic.List[object]]::new()
    foreach ($file in $Files) {
        $settings = [System.Xml.XmlReaderSettings]::new()
        $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
        $settings.XmlResolver = $null
        $settings.ConformanceLevel = [System.Xml.ConformanceLevel]::Fragment
        $settings.IgnoreComments = $true
        $stream = [System.IO.File]::OpenRead($file)
        try {
            $reader = [System.Xml.XmlReader]::Create($stream, $settings)
            try {
                while (-not $reader.EOF) {
                    if ($reader.NodeType -eq [System.Xml.XmlNodeType]::Element -and $reader.LocalName -eq 'Event') {
                        $parsed = ConvertFrom-AuditEventXml -Xml $reader.ReadOuterXml()
                        if ($null -ne $parsed) { $events.Add($parsed) }
                    }
                    else {
                        [void] $reader.Read()
                    }
                }
            }
            catch [System.Xml.XmlException] {
                throw ('Geen geldige XML in ' + (Split-Path -Leaf $file) + ': ' + $_.Exception.Message)
            }
            finally {
                $reader.Dispose()
            }
        }
        finally {
            $stream.Dispose()
        }
    }
    return , $events
}

function ConvertFrom-OidBytes {
    param([Parameter(Mandatory)] [byte[]] $Bytes)
    if ($Bytes.Length -eq 0) { return '' }
    $first = [int] $Bytes[0]
    $arcs = [System.Collections.Generic.List[string]]::new()
    if ($first -ge 80) { $arcs.Add('2'); $arcs.Add([string] ($first - 80)) }
    else { $arcs.Add([string] [int] [Math]::Floor($first / 40)); $arcs.Add([string] ($first % 40)) }
    $value = [long] 0
    for ($i = 1; $i -lt $Bytes.Length; $i++) {
        $value = ($value -shl 7) -bor ([long] ($Bytes[$i] -band 0x7F))
        if (($Bytes[$i] -band 0x80) -eq 0) { $arcs.Add([string] $value); $value = 0 }
    }
    return ($arcs -join '.')
}

function ConvertFrom-EkuBlob {
    # Het veld EKUs van gebeurtenis 3089: eerst het aantal (1 byte), daarna per EKU de lengte (1 byte) en de
    # bytes van de OID. Per EKU geeft dit dezelfde waarde als het attribuut Value van een EKU in een beleidsbestand.
    param([AllowEmptyString()] [string] $Hex)
    $result = [System.Collections.Generic.List[object]]::new()
    $text = $Hex.Trim()
    if ($text.Length -lt 4 -or ($text.Length % 2) -ne 0 -or $text -notmatch '^[0-9A-Fa-f]+$') { return @() }
    $bytes = [byte[]]::new($text.Length / 2)
    for ($i = 0; $i -lt $bytes.Length; $i++) { $bytes[$i] = [Convert]::ToByte($text.Substring(2 * $i, 2), 16) }
    $count = [int] $bytes[0]
    $position = 1
    for ($n = 0; $n -lt $count -and $position -lt $bytes.Length; $n++) {
        $length = [int] $bytes[$position]
        $position++
        if ($length -eq 0 -or $position + $length -gt $bytes.Length) { break }
        $oidBytes = [byte[]] $bytes[$position..($position + $length - 1)]
        $position += $length
        $result.Add([pscustomobject]@{
                oid = (ConvertFrom-OidBytes -Bytes $oidBytes)
                value = ('01' + $length.ToString('X2') + (($oidBytes | ForEach-Object { $_.ToString('X2') }) -join ''))
            })
    }
    return @($result)
}

function ConvertTo-NormalizedVersion {
    # '10.0.26100.1 (WinBuild.160101.0800)' wordt [version]'10.0.26100.1'; ontbrekende delen worden 0. Geeft $null als er geen versie is.
    param([AllowEmptyString()] [string] $Text)
    $match = [regex]::Match($Text.Trim(), '^\d+(\.\d+){0,3}')
    if (-not $match.Success) { return $null }
    $parts = @($match.Value.Split('.') | ForEach-Object { [long] $_ })
    while ($parts.Count -lt 4) { $parts += 0 }
    foreach ($part in $parts) { if ($part -gt 65535) { return $null } }
    return [version]::new([int] $parts[0], [int] $parts[1], [int] $parts[2], [int] $parts[3])
}

function Get-SystemVolume {
    # De schijf met de mappen van Windows als C: tonen. Een gebeurtenis geeft het pad als \Device\HarddiskVolumeN\...
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $Paths)
    $votes = @{}
    foreach ($path in $Paths) {
        $match = [regex]::Match($path, '^\\Device\\HarddiskVolume(?<n>\d+)\\(?<rest>.*)$', 'IgnoreCase')
        if (-not $match.Success) { continue }
        if ($match.Groups['rest'].Value.ToLowerInvariant() -match $script:SystemFolderPattern) {
            $number = [int] $match.Groups['n'].Value
            if (-not $votes.ContainsKey($number)) { $votes[$number] = 0 }
            $votes[$number]++
        }
    }
    if ($votes.Count -eq 0) { return $null }
    $best = $null
    foreach ($number in ($votes.Keys | Sort-Object)) {
        if ($null -eq $best -or $votes[$number] -gt $votes[$best]) { $best = $number }
    }
    return [int] $best
}

function ConvertTo-DisplayPath {
    param([AllowEmptyString()] [string] $Path, [AllowNull()] [object] $SystemVolume)
    $match = [regex]::Match($Path, '^\\Device\\HarddiskVolume(?<n>\d+)(?<rest>\\.*)?$', 'IgnoreCase')
    if ($match.Success -and $null -ne $SystemVolume -and [int] $match.Groups['n'].Value -eq [int] $SystemVolume) {
        return ('C:' + $match.Groups['rest'].Value)
    }
    return $Path
}

function Get-PathClass {
    # Werkt op het pad zonder volume: \windowsazure\...
    param([AllowEmptyString()] [string] $Path)
    $rest = $Path
    $match = [regex]::Match($Path, '^\\Device\\HarddiskVolume\d+(?<rest>\\.*)?$', 'IgnoreCase')
    if ($match.Success) { $rest = $match.Groups['rest'].Value }
    else {
        $match = [regex]::Match($Path, '^[A-Za-z]:(?<rest>\\.*)?$')
        if ($match.Success) { $rest = $match.Groups['rest'].Value }
    }
    $rest = $rest.ToLowerInvariant()
    foreach ($entry in $script:PlatformPaths) {
        if ($rest -match $entry.Pattern) { return [pscustomobject]@{ Class = 'platform'; Component = $entry.Component } }
    }
    foreach ($pattern in $script:RisePaths) {
        if ($rest -match $pattern) { return [pscustomobject]@{ Class = 'RISE'; Component = $null } }
    }
    return [pscustomobject]@{ Class = 'onbekend'; Component = $null }
}

function Read-ExistingSigners {
    # Alleen regels met status 'vastgesteld' en een ondertekenaar tellen als bekend.
    param([string] $File)
    $known = [System.Collections.Generic.List[object]]::new()
    if ([string]::IsNullOrEmpty($File)) { return , $known }
    if (-not (Test-Path -LiteralPath $File -PathType Leaf)) {
        throw ('Het bestand met de bekende ondertekenaars bestaat niet: ' + (Split-Path -Leaf $File))
    }
    $data = Get-Content -LiteralPath $File -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($entry in @(Get-OptionalProperty $data 'entries' @())) {
        $status = [string] (Get-OptionalProperty $entry 'status' '')
        $signer = Get-OptionalProperty $entry 'signer' $null
        if (-not $status.StartsWith('vastgesteld', [System.StringComparison]::OrdinalIgnoreCase) -or $null -eq $signer) { continue }
        $root = Get-OptionalProperty $signer 'certRoot' $null
        $names = [System.Collections.Generic.List[string]]::new()
        foreach ($item in @(Get-OptionalProperty $signer 'files' @())) {
            $name = [string] (Get-OptionalProperty $item 'fileName' '')
            if ($name -ne '') { $names.Add($name) }
        }
        $known.Add([pscustomobject]@{
                Id = [string] (Get-OptionalProperty $entry 'id' '')
                Root = ([string] (Get-OptionalProperty $root 'value' '')).ToUpperInvariant()
                Publisher = [string] (Get-OptionalProperty $signer 'publisher' '')
                Files = @($names)
            })
    }
    return , $known
}

function ConvertTo-Signature {
    param([Parameter(Mandatory)] [object] $AuditEvent)
    $data = $AuditEvent.Data
    $total = 0
    [void] [int]::TryParse((Get-Field -Data $data -Names @('TotalSignatureCount')), [ref] $total)
    return [pscustomobject]@{
        Total = $total
        Publisher = Get-Field -Data $data -Names @('PublisherName')
        Issuer = Get-Field -Data $data -Names @('IssuerName')
        PublisherTbs = (Get-Field -Data $data -Names @('PublisherTBSHash')).ToUpperInvariant()
        IssuerTbs = (Get-Field -Data $data -Names @('IssuerTBSHash')).ToUpperInvariant()
        Ekus = @(ConvertFrom-EkuBlob -Hex (Get-Field -Data $data -Names @('EKUs')))
        VerificationError = Get-Field -Data $data -Names @('VerificationError')
        SignatureType = Get-Field -Data $data -Names @('SignatureType')
        NotBefore = Get-Field -Data $data -Names @('NotValidBefore')
        NotAfter = Get-Field -Data $data -Names @('NotValidAfter')
        KnownRoot = Get-Field -Data $data -Names @('KnownRoot')
    }
}

function Get-FileSummary {
    param([Parameter(Mandatory)] [object] $Record)
    $fileName = Get-MostCommon -Values @($Record.Originals)
    $source = 'original'
    if ($fileName -eq '') { $fileName = $Record.Leaf; $source = 'path' }
    $versions = @($Record.Versions | ForEach-Object { ConvertTo-NormalizedVersion -Text $_ } | Where-Object { $null -ne $_ })
    $minimum = ''
    if ($versions.Count -gt 0) { $minimum = [string] (($versions | Sort-Object)[0]) }
    return [pscustomobject]@{
        FileName = $fileName
        FileNameSource = $source
        Path = Get-MostCommon -Values @($Record.Paths)
        Count = $Record.Count
        Enforced = $Record.Enforced
        Class = $Record.Class
        Component = $Record.Component
        MinimumFileVersion = $minimum
        ProductName = Get-MostCommon -Values @($Record.Products)
        Policies = @(Get-DistinctSorted -Values @($Record.Policies))
        Hashes = @(Get-DistinctSorted -Values @($Record.Hashes))
        FlatHashes = @(Get-DistinctSorted -Values @($Record.FlatHashes))
        UserWriteable = @(Get-DistinctSorted -Values @($Record.UserWriteable))
    }
}

function Get-Coverage {
    param(
        [Parameter(Mandatory)] [object] $Signer,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Known
    )
    $ids = [System.Collections.Generic.List[string]]::new()
    $knownFiles = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $all = $false
    foreach ($entry in $Known) {
        if ($entry.Root -ne $Signer.IssuerTbs -or $entry.Publisher -ine $Signer.Publisher) { continue }
        $ids.Add($entry.Id)
        if (@($entry.Files).Count -eq 0) { $all = $true }
        else { foreach ($name in $entry.Files) { [void] $knownFiles.Add($name) } }
    }
    return [pscustomobject]@{ Ids = @(Get-DistinctSorted -Values @($ids)); All = $all; Files = $knownFiles; Matched = ($ids.Count -gt 0) }
}

function ConvertTo-FileOutput {
    param([Parameter(Mandatory)] [object] $Summary, [bool] $Known)
    return [ordered]@{
        fileName = $Summary.FileName
        fileNameSource = $Summary.FileNameSource
        path = $Summary.Path
        count = $Summary.Count
        enforced = $Summary.Enforced
        classification = $Summary.Class
        component = $Summary.Component
        minimumFileVersion = $Summary.MinimumFileVersion
        productName = $Summary.ProductName
        policies = @($Summary.Policies)
        known = $Known
    }
}

# --- Lezen ---------------------------------------------------------------------------------------------------

$inputFiles = @(Get-InputFiles -Item $Path)
$allEvents = Read-AuditEvents -Files $inputFiles
$knownSigners = Read-ExistingSigners -File $ExistingSigners

$counts = [ordered]@{ read = $allEvents.Count; duplicates = 0; skipped = 0; audit3076 = 0; block3077 = 0; signature3089 = 0; unlinked3089 = 0 }
$eventVersions = @{ '3076' = [System.Collections.Generic.List[string]]::new(); '3077' = [System.Collections.Generic.List[string]]::new(); '3089' = [System.Collections.Generic.List[string]]::new() }

$seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
$fileEvents = [System.Collections.Generic.List[object]]::new()
$signatureEvents = [System.Collections.Generic.List[object]]::new()
foreach ($auditEvent in $allEvents) {
    if ($auditEvent.Id -notin $script:FileEventIds -and $auditEvent.Id -ne $script:SignatureEventId) { $counts.skipped++; continue }
    if ($auditEvent.RecordId -ne '') {
        $eventKey = [string] $auditEvent.Id + '|' + $auditEvent.RecordId + '|' + $auditEvent.Time + '|' + $auditEvent.Activity
        if (-not $seen.Add($eventKey)) { $counts.duplicates++; continue }
    }
    if ($auditEvent.Version -ne '') { $eventVersions[[string] $auditEvent.Id].Add($auditEvent.Version) }
    if ($auditEvent.Id -eq $script:SignatureEventId) {
        $signatureEvents.Add($auditEvent)
        $counts.signature3089++
    }
    else {
        $fileEvents.Add($auditEvent)
        if ($auditEvent.Id -eq 3076) { $counts.audit3076++ } else { $counts.block3077++ }
    }
}

$signaturesByActivity = @{}
foreach ($auditEvent in $signatureEvents) {
    if ($auditEvent.Activity -eq '') { continue }
    if (-not $signaturesByActivity.ContainsKey($auditEvent.Activity)) { $signaturesByActivity[$auditEvent.Activity] = [System.Collections.Generic.List[object]]::new() }
    $signaturesByActivity[$auditEvent.Activity].Add($auditEvent)
}
$fileActivities = @{}
foreach ($auditEvent in $fileEvents) {
    if ($auditEvent.Activity -eq '') { continue }
    if (-not $fileActivities.ContainsKey($auditEvent.Activity)) { $fileActivities[$auditEvent.Activity] = 0 }
    $fileActivities[$auditEvent.Activity]++
}
foreach ($auditEvent in $signatureEvents) {
    if ($auditEvent.Activity -eq '' -or -not $fileActivities.ContainsKey($auditEvent.Activity)) { $counts.unlinked3089++ }
}
$sharedActivities = @($fileActivities.Keys | Where-Object { $fileActivities[$_] -gt 1 }).Count

$systemVolume = Get-SystemVolume -Paths @($fileEvents | ForEach-Object { Get-Field -Data $_.Data -Names @('File Name', 'FileNameBuffer', 'FileName') })

# --- Bestanden -----------------------------------------------------------------------------------------------

$files = @{}
foreach ($auditEvent in $fileEvents) {
    $data = $auditEvent.Data
    $path = Get-Field -Data $data -Names @('File Name', 'FileNameBuffer', 'FileName')
    if ($path -eq '') { continue }
    $displayPath = ConvertTo-DisplayPath -Path $path -SystemVolume $systemVolume
    $fileKey = $displayPath.ToLowerInvariant()
    if (-not $files.ContainsKey($fileKey)) {
        $class = Get-PathClass -Path $path
        $files[$fileKey] = [pscustomobject]@{
            Class = $class.Class
            Component = $class.Component
            Leaf = $displayPath.Substring($displayPath.LastIndexOf('\') + 1)
            Count = 0
            Enforced = 0
            Paths = [System.Collections.Generic.List[string]]::new()
            Policies = [System.Collections.Generic.List[string]]::new()
            Originals = [System.Collections.Generic.List[string]]::new()
            Products = [System.Collections.Generic.List[string]]::new()
            Versions = [System.Collections.Generic.List[string]]::new()
            Hashes = [System.Collections.Generic.List[string]]::new()
            FlatHashes = [System.Collections.Generic.List[string]]::new()
            UserWriteable = [System.Collections.Generic.List[string]]::new()
            Signatures = [System.Collections.Generic.List[object]]::new()
            SignatureEvents = 0
        }
    }
    $record = $files[$fileKey]
    $record.Count++
    if ($auditEvent.Id -eq 3077) { $record.Enforced++ }
    $record.Paths.Add($displayPath)
    $record.Policies.Add((Get-Field -Data $data -Names @('PolicyName', 'PolicyNameBuffer')))
    $record.Originals.Add((Get-Field -Data $data -Names @('OriginalFileName', 'OriginalFileNameBuffer')))
    $record.Products.Add((Get-Field -Data $data -Names @('ProductName', 'ProductNameBuffer')))
    $record.Versions.Add((Get-Field -Data $data -Names @('FileVersion')))
    $record.Hashes.Add((Get-Field -Data $data -Names @('SHA256 Hash', 'SHA256Hash')).ToUpperInvariant())
    $record.FlatHashes.Add((Get-Field -Data $data -Names @('SHA256 Flat Hash', 'SHA256FlatHash')).ToUpperInvariant())
    $record.UserWriteable.Add((Get-Field -Data $data -Names @('UserWriteable')))
    if ($auditEvent.Activity -ne '' -and $signaturesByActivity.ContainsKey($auditEvent.Activity)) {
        foreach ($signatureEvent in $signaturesByActivity[$auditEvent.Activity]) {
            $record.SignatureEvents++
            $record.Signatures.Add((ConvertTo-Signature -AuditEvent $signatureEvent))
        }
    }
}

# --- Ondertekenaars en bestanden zonder handtekening ---------------------------------------------------------

$signers = @{}
$unsigned = [System.Collections.Generic.List[object]]::new()
foreach ($record in $files.Values) {
    $summary = Get-FileSummary -Record $record
    # Een ondertekenaar met een CA heeft een TBS-hash van de CA (IssuerTBSHash). Een ongetekend bestand heeft in
    # gebeurtenis 3089 een handtekening zonder certificaat (SignatureType 0, naam 'Unknown', lege TBS-hashes).
    # Een zelf ondertekend bestand heeft wel de TBS-hash van het eigen certificaat maar geen die van een CA.
    $usable = @($record.Signatures | Where-Object { $_.IssuerTbs -ne '' -and $_.Publisher -ne '' })
    if ($usable.Count -eq 0) {
        $reason = 'no-signature-event'
        $signatureInfo = $null
        if ($record.SignatureEvents -gt 0) { $reason = 'unsigned' }
        $selfSigned = @($record.Signatures | Where-Object { $_.PublisherTbs -ne '' })
        if ($selfSigned.Count -gt 0) {
            $reason = 'self-signed'
            $signatureInfo = [ordered]@{
                publisher = Get-MostCommon -Values @($selfSigned | ForEach-Object { [string] $_.Publisher })
                publisherTbs = Get-MostCommon -Values @($selfSigned | ForEach-Object { [string] $_.PublisherTbs })
                knownRoot = Get-MostCommon -Values @($selfSigned | ForEach-Object { [string] $_.KnownRoot })
            }
        }
        $unsigned.Add([pscustomobject]@{ Summary = $summary; Reason = $reason; Signature = $signatureInfo })
        continue
    }
    $seenForFile = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($signature in $usable) {
        $signerKey = $signature.IssuerTbs + '|' + $signature.Publisher.ToLowerInvariant()
        if (-not $signers.ContainsKey($signerKey)) {
            $signers[$signerKey] = [pscustomobject]@{
                IssuerTbs = $signature.IssuerTbs
                Publishers = [System.Collections.Generic.List[string]]::new()
                Issuers = [System.Collections.Generic.List[string]]::new()
                Ekus = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
                Files = [System.Collections.Generic.List[object]]::new()
                Errors = [System.Collections.Generic.List[string]]::new()
                Types = [System.Collections.Generic.List[string]]::new()
                Roots = [System.Collections.Generic.List[string]]::new()
                NotBefore = [System.Collections.Generic.List[string]]::new()
                NotAfter = [System.Collections.Generic.List[string]]::new()
                Events = 0
            }
        }
        $signer = $signers[$signerKey]
        $signer.Publishers.Add($signature.Publisher)
        $signer.Issuers.Add($signature.Issuer)
        foreach ($eku in $signature.Ekus) { $signer.Ekus[[string] $eku.value] = $eku }
        $signer.Errors.Add($signature.VerificationError)
        $signer.Types.Add($signature.SignatureType)
        $signer.Roots.Add($signature.KnownRoot)
        $signer.NotBefore.Add($signature.NotBefore)
        $signer.NotAfter.Add($signature.NotAfter)
        if ($seenForFile.Add($signerKey)) {
            $signer.Files.Add($summary)
            $signer.Events += $summary.Count
        }
    }
}

# --- Uitvoer: ondertekenaars ---------------------------------------------------------------------------------

$knownList = @($knownSigners)
$candidates = [System.Collections.Generic.List[object]]::new()
foreach ($signer in $signers.Values) {
    $publisher = Get-MostCommon -Values @($signer.Publishers)
    $issuer = Get-MostCommon -Values @($signer.Issuers)
    $coverage = Get-Coverage -Signer ([pscustomobject]@{ IssuerTbs = $signer.IssuerTbs; Publisher = $publisher }) -Known $knownList
    $sortedFiles = @(Sort-ByKey -Items @($signer.Files) -Key { param($f) $f.FileName.ToLowerInvariant() + [char] 1 + $f.Path.ToLowerInvariant() })
    $platformFiles = @($sortedFiles | Where-Object { $_.Class -eq 'platform' })
    $riseFiles = @($sortedFiles | Where-Object { $_.Class -eq 'RISE' })
    $otherFiles = @($sortedFiles | Where-Object { $_.Class -eq 'onbekend' })
    $class = 'onbekend'
    if ($platformFiles.Count -gt 0) {
        $class = 'gemengd'
        if ($otherFiles.Count -eq 0 -and $riseFiles.Count -eq 0) { $class = 'platform' }
    }
    elseif ($riseFiles.Count -gt 0 -and $otherFiles.Count -eq 0) { $class = 'RISE' }

    $components = @(Get-DistinctSorted -Values @($platformFiles | ForEach-Object { [string] $_.Component }))
    $component = $null
    if ($components.Count -eq 1) { $component = $components[0] }

    # Het deel voor platform-signers.json: bij een ondertekenaar met platformbestanden alleen die bestanden.
    $suggested = $sortedFiles
    if ($platformFiles.Count -gt 0) { $suggested = $platformFiles }
    $byName = [ordered]@{}
    foreach ($file in $suggested) {
        $nameKey = $file.FileName.ToLowerInvariant()
        if (-not $byName.Contains($nameKey)) { $byName[$nameKey] = [System.Collections.Generic.List[object]]::new() }
        $byName[$nameKey].Add($file)
    }
    $signerFiles = [System.Collections.Generic.List[object]]::new()
    foreach ($nameKey in $byName.Keys) {
        $group = @($byName[$nameKey])
        $groupVersions = @($group | ForEach-Object { ConvertTo-NormalizedVersion -Text $_.MinimumFileVersion } | Where-Object { $null -ne $_ })
        $minimum = ''
        if ($groupVersions.Count -gt 0) { $minimum = [string] (($groupVersions | Sort-Object)[0]) }
        $signerFiles.Add([ordered]@{
                fileName = $group[0].FileName
                minimumFileVersion = $minimum
                productName = Get-MostCommon -Values @($group | ForEach-Object { [string] $_.ProductName })
            })
    }

    $knownCount = 0
    $observedFiles = [System.Collections.Generic.List[object]]::new()
    foreach ($file in $sortedFiles) {
        $isKnown = $coverage.Matched -and ($coverage.All -or $coverage.Files.Contains($file.FileName))
        if ($isKnown) { $knownCount++ }
        $observedFiles.Add((ConvertTo-FileOutput -Summary $file -Known $isKnown))
    }
    $coverageText = 'none'
    if ($knownCount -gt 0) {
        $coverageText = 'partial'
        if ($knownCount -eq $sortedFiles.Count) { $coverageText = 'full' }
    }

    $notBefore = @(Get-DistinctSorted -Values @($signer.NotBefore))
    $notAfter = @(Get-DistinctSorted -Values @($signer.NotAfter))
    $ekus = @(Sort-ByKey -Items @($signer.Ekus.Values) -Key { param($e) [string] $e.value })
    $policies = [System.Collections.Generic.List[string]]::new()
    foreach ($file in $sortedFiles) { foreach ($policy in $file.Policies) { $policies.Add($policy) } }
    $candidates.Add([pscustomobject]@{
            Sort = ([string] $script:ClassOrder[$class]) + [char] 1 + $publisher.ToLowerInvariant() + [char] 1 + $signer.IssuerTbs
            Value = [ordered]@{
                classification = $class
                component = $component
                coverage = $coverageText
                knownBy = @($coverage.Ids)
                signer = [ordered]@{
                    name = $issuer
                    publisher = $publisher
                    certRoot = [ordered]@{ type = 'TBS'; value = $signer.IssuerTbs }
                    issuer = $issuer
                    ekus = @($ekus)
                    files = @($signerFiles)
                }
                observed = [ordered]@{
                    events = $signer.Events
                    policies = @(Get-DistinctSorted -Values @($policies))
                    validFrom = $(if ($notBefore.Count -gt 0) { $notBefore[0] } else { '' })
                    validTo = $(if ($notAfter.Count -gt 0) { $notAfter[$notAfter.Count - 1] } else { '' })
                    verificationErrors = @(Get-DistinctSorted -Values @($signer.Errors))
                    signatureProblems = @(Get-DistinctSorted -Values @($signer.Errors | Where-Object { $_ -notin '0', '21', '26' }))
                    signatureTypes = @(Get-DistinctSorted -Values @($signer.Types))
                    knownRoot = @(Get-DistinctSorted -Values @($signer.Roots))
                    files = @($observedFiles)
                }
            }
        })
}
$sortedCandidates = @(Sort-ByKey -Items @($candidates) -Key { param($c) $c.Sort } | ForEach-Object { $_.Value })

# --- Uitvoer: bestanden zonder handtekening ------------------------------------------------------------------

$unsignedOutput = [System.Collections.Generic.List[object]]::new()
$sortedUnsigned = Sort-ByKey -Items @($unsigned) -Key { param($u) ([string] $script:ClassOrder[$u.Summary.Class]) + [char] 1 + $u.Summary.Path.ToLowerInvariant() }
foreach ($item in $sortedUnsigned) {
    $summary = $item.Summary
    $unsignedOutput.Add([ordered]@{
            fileName = $summary.FileName
            fileNameSource = $summary.FileNameSource
            path = $summary.Path
            count = $summary.Count
            enforced = $summary.Enforced
            classification = $summary.Class
            component = $summary.Component
            reason = $item.Reason
            signature = $item.Signature
            minimumFileVersion = $summary.MinimumFileVersion
            productName = $summary.ProductName
            sha256 = @($summary.Hashes)
            flatSha256 = @($summary.FlatHashes)
            userWriteable = @($summary.UserWriteable)
            policies = @($summary.Policies)
        })
}

$notes = [System.Collections.Generic.List[string]]::new()
if ($allEvents.Count -eq 0) { $notes.Add('Er zijn geen gebeurtenissen gelezen.') }
elseif ($fileEvents.Count -eq 0) { $notes.Add('Er zijn geen gebeurtenissen 3076 of 3077 gelezen: de toegestane lijst heeft niets geweigerd of de gebeurtenissen ontbreken.') }
if ($null -ne $systemVolume) { $notes.Add('De schijf met de mappen van Windows (HarddiskVolume' + $systemVolume + ') is als C: getoond. Andere schijven staan als \Device\HarddiskVolumeN.') }
if ($counts.unlinked3089 -gt 0) { $notes.Add('Gebeurtenissen 3089 zonder bijbehorende 3076 of 3077 zijn genegeerd: ' + $counts.unlinked3089 + '.') }
if ($sharedActivities -gt 0) { $notes.Add('Een Correlation ActivityID hoort bij meer dan een bestand (' + $sharedActivities + '); de handtekeningen kunnen dan bij het verkeerde bestand staan.') }
if ($counts.block3077 -gt 0) { $notes.Add('Er zijn gebeurtenissen 3077 (gehandhaafd): de bouw was niet in auditmodus.') }
if (@($sortedCandidates | Where-Object { @($_.signer.ekus).Count -eq 0 }).Count -gt 0) { $notes.Add('Bij sommige ondertekenaars ontbreken de EKU''s in de gebeurtenis.') }

$versionOutput = [ordered]@{}
foreach ($id in '3076', '3077', '3089') { $versionOutput[$id] = @(Get-DistinctSorted -Values @($eventVersions[$id])) }

$allPolicies = [System.Collections.Generic.List[string]]::new()
foreach ($record in $files.Values) { foreach ($policy in $record.Policies) { $allPolicies.Add($policy) } }

$result = [ordered]@{
    schemaVersion = 1
    tool = 'Get-AppControlAuditSigners'
    events = [ordered]@{
        read = $counts.read
        duplicates = $counts.duplicates
        skipped = $counts.skipped
        audit3076 = $counts.audit3076
        block3077 = $counts.block3077
        signature3089 = $counts.signature3089
        unlinked3089 = $counts.unlinked3089
        versions = $versionOutput
    }
    policies = @(Get-DistinctSorted -Values @($allPolicies))
    candidates = @($sortedCandidates)
    unsigned = @($unsignedOutput)
    notes = @($notes)
}

if ($Compress) { $json = ConvertTo-Json -InputObject $result -Depth 10 -Compress -EscapeHandling EscapeNonAscii }
else { $json = ConvertTo-Json -InputObject $result -Depth 10 -EscapeHandling EscapeNonAscii }
# De uitvoer is zuiver ASCII (tekens als het registered-teken worden \uXXXX): een omleiding met > verandert dan niets,
# wat de codepagina van de console ook is. ConvertFrom-Json en JSON-bestanden lezen \uXXXX weer als het teken.
Write-Output ($json -replace "`r`n", "`n")
