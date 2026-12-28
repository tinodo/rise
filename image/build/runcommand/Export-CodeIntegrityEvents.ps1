# Draait met Run Command op de test-VM van de auditronde (SYSTEM, Windows PowerShell 5.1, alleen ASCII).
# Het script exporteert de gebeurtenissen 3076, 3077 en 3089 van Microsoft-Windows-CodeIntegrity/Operational als XML,
# comprimeert ze met gzip en schrijft het resultaat als base64 in een bestand. Run Command geeft hoogstens 4 KB terug,
# dus de pipeline haalt het bestand daarna in stukken op (Read-EvidenceChunk.ps1). De uitvoer is een paar feitenregels en als
# LAATSTE regel de kopregel RISE-EVIDENCE (die moet in de laatste 4 KB blijven).
# Een gebeurtenis 3089 hoort bij een gebeurtenis 3076 of 3077 met dezelfde Correlation ActivityID. Daarom blijven die
# gebeurtenissen samen: dubbele groepen vervallen, en is het resultaat te groot, dan valt het einde weg, nooit een deel van een groep.
#
# De feitenregels (alleen lezen) laten zien wat het logboek zelf heeft en wat de export las, zodat te zien is of de VM de bestanden van de
# platformonderdelen logt en of de export iets wegliet. Alle namen zijn teruggebracht tot letters, cijfers en ._- (hoogstens 45 tekens).
#   RISE-EVIDENCE-LOG    de gegevens van het logboek zelf (EventLogSession.GetLogInformation): records, oudste recordnummer, grootte, maximum, gemaakt, laatst beschreven
#   RISE-EVIDENCE-IDS    de telling per ID van het HELE logboek (ook de ID's die de export niet leest), met een tijdslimiet
#   RISE-EVIDENCE-READ   de gebeurtenissen die de export las, per ID, voor het weglaten van dubbele groepen
#   RISE-EVIDENCE-DIR    per ID (3076 en 3077): de bestanden per map (de eerste twee mappen van het pad zonder het volume; onder Users alleen
#                        Users) en hoeveel onder de Azure- en de AVD-mappen staan; de 8 grootste mappen
#   RISE-EVIDENCE-POLICY per ID (3076 en 3077): het beleid (PolicyName) dat de gebeurtenis schreef; de 6 grootste
# Een fout bij het lezen van het logboek zelf laat het bewijs niet mislukken: de regel meldt dan error=.
#
# Een TWEEDE lezing (na de aanvalstest; CodeIntegrityBlocks.Lib.ps1, Invoke-CiAfterRead) vraagt de pipeline met twee variabelen vooraf: RiseEvidenceAfterRecordId (alleen gebeurtenissen met een recordnummer
# BOVEN dat van de eerste lezing) en RiseEvidencePathPrefixes (alleen groepen met een 3076 of 3077 voor een bestand waarvan het pad zonder volume met een van deze voorvoegsels begint, in kleine letters; de
# gebeurtenissen 3089 van zo'n groep blijven mee). Zonder die variabelen is dit de eerste lezing: alles.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$logName = 'Microsoft-Windows-CodeIntegrity/Operational'
$eventIds = @(3076, 3077, 3089)
$outputFile = 'C:\Windows\Temp\rise-ci-evidence.b64'
$maxChars = 120000
$sourceFile = ''
$logInfoLines = $null
$logCounts = $null
$countSeconds = 120
$afterRecordId = -1
$pathPrefixes = @()
# De tests (en voor de tweede lezing de pipeline) zetten deze variabelen vooraf. Op de VM bestaan ze anders niet en gelden de waarden hierboven.
if (Test-Path variable:RiseEvidenceAfterRecordId) { $afterRecordId = [long] $RiseEvidenceAfterRecordId }
if (Test-Path variable:RiseEvidencePathPrefixes) { $pathPrefixes = @($RiseEvidencePathPrefixes | ForEach-Object { ([string] $_).ToLowerInvariant() } | Where-Object { $_ -ne '' }) }
if (Test-Path variable:RiseEvidenceOutput) { $outputFile = [string] $RiseEvidenceOutput }
if (Test-Path variable:RiseEvidenceMaxChars) { $maxChars = [int] $RiseEvidenceMaxChars }
if (Test-Path variable:RiseEvidenceSource) { $sourceFile = [string] $RiseEvidenceSource }
if (Test-Path variable:RiseEvidenceLog) { $logName = [string] $RiseEvidenceLog }
if (Test-Path variable:RiseEvidenceIds) { $eventIds = @($RiseEvidenceIds) }
if (Test-Path variable:RiseEvidenceLogInfo) { $logInfoLines = @($RiseEvidenceLogInfo) }
if (Test-Path variable:RiseEvidenceLogCounts) { $logCounts = $RiseEvidenceLogCounts }
if (Test-Path variable:RiseEvidenceCountSeconds) { $countSeconds = [int] $RiseEvidenceCountSeconds }

function Get-EventXmlText {
    if ($sourceFile -ne '') {
        $document = New-Object System.Xml.XmlDocument
        $document.XmlResolver = $null
        $document.Load($sourceFile)
        return @($document.DocumentElement.ChildNodes | ForEach-Object { $_.OuterXml })
    }
    try {
        $found = @(Get-WinEvent -FilterHashtable @{ LogName = $logName; Id = $eventIds } -Oldest -ErrorAction Stop)
    }
    catch {
        if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') {
            return @()
        }
        throw
    }
    return @($found | ForEach-Object { $_.ToXml() })
}

function ConvertTo-Base64Gzip {
    param([string] $Text)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
    $stream = New-Object System.IO.MemoryStream
    $gzip = New-Object System.IO.Compression.GZipStream($stream, [System.IO.Compression.CompressionMode]::Compress)
    $gzip.Write($bytes, 0, $bytes.Length)
    $gzip.Close()
    return [Convert]::ToBase64String($stream.ToArray())
}

function Get-Sha256Hex {
    param([string] $Text)
    $hash = [System.Security.Cryptography.SHA256]::Create().ComputeHash([System.Text.Encoding]::ASCII.GetBytes($Text))
    return (($hash | ForEach-Object { $_.ToString('x2') }) -join '')
}

# Een naam voor de feitenregels: alleen letters, cijfers en ._- (de rest wordt een streepje) en hoogstens $MaxLength tekens.
function ConvertTo-SafeLabel {
    param([string] $Text, [int] $MaxLength)
    $label = [regex]::Replace($Text, '[^A-Za-z0-9._-]', '-')
    if ($label.Length -gt $MaxLength) { $label = $label.Substring(0, $MaxLength) }
    return $label
}

# Het pad van een gebeurtenis zonder \Device\HarddiskVolumeN en zonder de backslashes aan de rand: Windows\System32\x.dll.
function Get-VolumeRelativePath {
    param([string] $Path)
    $relative = [regex]::Replace($Path, '^\\Device\\HarddiskVolume[0-9]+', '', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    return $relative.Trim([char] 92)
}

# De eerste twee mappen van het pad (de bestandsnaam is geen map). Onder Users alleen Users, zonder de naam van de gebruiker. Een bestand direct
# op het volume heeft geen map: volume-root.
function Get-FolderLabel {
    param([string] $Path)
    $parts = @([regex]::Split((Get-VolumeRelativePath -Path $Path), '\\') | Where-Object { $_ -ne '' })
    if ($parts.Count -le 1) { return 'volume-root' }
    $label = [string] $parts[0]
    if ($label -ine 'Users' -and $parts.Count -gt 2) { $label = $label + '-' + [string] $parts[1] }
    return (ConvertTo-SafeLabel -Text $label -MaxLength 45)
}

# azure: de VM-agent en de extensies van Azure; avd: de agent van AVD. Dezelfde mappen als image/tools/Get-AppControlAuditSigners.ps1 platform noemt.
function Get-PlatformKind {
    param([string] $Path)
    $rest = ('\' + (Get-VolumeRelativePath -Path $Path)).ToLowerInvariant()
    $ordinal = [System.StringComparison]::Ordinal
    if ($rest.StartsWith('\windowsazure\', $ordinal) -or $rest.StartsWith('\packages\plugins\', $ordinal)) { return 'azure' }
    if ($rest.StartsWith('\program files\microsoft rdinfra\', $ordinal) -or $rest.StartsWith('\deployagent\', $ordinal)) { return 'avd' }
    return ''
}

# De grootste $Count items van een tabel naam -> aantal: het grootste aantal eerst, bij gelijk aantal op naam (ordinaal, dus onafhankelijk van de taal).
function Get-TopEntries {
    param([hashtable] $Table, [int] $Count)
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($key in $Table.Keys) { $list.Add([pscustomobject]@{ Name = [string] $key; Number = [int] $Table[$key] }) }
    $list.Sort([System.Comparison[object]] {
            param($left, $right)
            if ($left.Number -ne $right.Number) { return $right.Number.CompareTo($left.Number) }
            return [string]::CompareOrdinal($left.Name, $right.Name)
        })
    return @($list | Select-Object -First $Count)
}

$texts = @(Get-EventXmlText)
# De tweede lezing: alleen wat na de eerste lezing is geschreven (een hoger recordnummer). Een gebeurtenis zonder leesbaar recordnummer valt weg: dan is niet te bewijzen dat ze nieuw is.
if ($afterRecordId -ge 0) {
    $texts = @($texts | Where-Object {
            $recordMatch = [regex]::Match([string] $_, '<EventRecordID>([0-9]{1,18})</EventRecordID>')
            $recordMatch.Success -and ([long] $recordMatch.Groups[1].Value) -gt $afterRecordId
        })
}

# Wat de export las, per ID, en van de gebeurtenissen over een bestand (3076 en 3077): de mappen, de Azure- en AVD-mappen en het beleid.
$readCounts = @{}
$fileFacts = @{}
foreach ($fileId in '3076', '3077') {
    $fileFacts[$fileId] = [pscustomobject]@{ Events = 0; WithPath = 0; Azure = 0; Avd = 0; Named = 0; Folders = @{}; Policies = @{} }
}

# Groepeer op Correlation ActivityID. Een gebeurtenis zonder ActivityID is een groep op zich.
$groupOrder = New-Object System.Collections.Generic.List[string]
$groups = @{}
$pathHits = @{}
$counter = 0
foreach ($text in $texts) {
    $document = New-Object System.Xml.XmlDocument
    $document.XmlResolver = $null
    $document.LoadXml($text)
    $root = $document.DocumentElement
    $activity = ''
    $correlation = $root.SelectSingleNode("*[local-name()='System']/*[local-name()='Correlation']")
    if ($null -ne $correlation) { $activity = $correlation.GetAttribute('ActivityID') }
    $identifier = $root.SelectSingleNode("*[local-name()='System']/*[local-name()='EventID']").InnerText.Trim()
    $data = $root.SelectSingleNode("*[local-name()='EventData']")
    $dataText = ''
    $fileName = ''
    $policyName = ''
    if ($null -ne $data) {
        $dataText = $data.InnerXml
        foreach ($item in $data.ChildNodes) {
            if ($item.NodeType -ne [System.Xml.XmlNodeType]::Element) { continue }
            $attribute = $item.Attributes['Name']
            if ($null -eq $attribute) { continue }
            $fieldName = ([regex]::Replace($attribute.Value, '[\s_]', '')).ToLowerInvariant()
            if ($fileName -eq '' -and ($fieldName -eq 'filename' -or $fieldName -eq 'filenamebuffer')) { $fileName = $item.InnerText.Trim() }
            elseif ($policyName -eq '' -and ($fieldName -eq 'policyname' -or $fieldName -eq 'policynamebuffer')) { $policyName = $item.InnerText.Trim() }
        }
    }
    $readCounts[$identifier] = 1 + [int] $readCounts[$identifier]
    if ($fileFacts.ContainsKey($identifier)) {
        $fact = $fileFacts[$identifier]
        $fact.Events++
        if ($fileName -ne '') {
            $fact.WithPath++
            $folder = Get-FolderLabel -Path $fileName
            $fact.Folders[$folder] = 1 + [int] $fact.Folders[$folder]
            $kind = Get-PlatformKind -Path $fileName
            if ($kind -eq 'azure') { $fact.Azure++ }
            elseif ($kind -eq 'avd') { $fact.Avd++ }
        }
        if ($policyName -ne '') {
            $policy = ConvertTo-SafeLabel -Text $policyName -MaxLength 45
            $fact.Named++
            $fact.Policies[$policy] = 1 + [int] $fact.Policies[$policy]
        }
    }
    $counter++
    $groupKey = $activity
    if ($groupKey -eq '') { $groupKey = 'zonder-' + $counter }
    # Het filter op het pad (alleen met voorvoegsels): een groep telt mee als een van haar gebeurtenissen 3076 of 3077 een bestand onder een van de voorvoegsels noemt.
    if ($pathPrefixes.Count -gt 0 -and $fileName -ne '' -and ($identifier -eq '3076' -or $identifier -eq '3077')) {
        $relativeLower = ([regex]::Replace($fileName, '^(\\\?\?\\)?([A-Za-z]:|\\Device\\HarddiskVolume[0-9]+)', '')).TrimStart([char] 92).ToLowerInvariant()
        foreach ($prefix in $pathPrefixes) {
            if ($relativeLower.StartsWith($prefix, [System.StringComparison]::Ordinal)) { $pathHits[$groupKey] = $true; break }
        }
    }
    if (-not $groups.ContainsKey($groupKey)) {
        $groups[$groupKey] = New-Object System.Collections.Generic.List[object]
        $groupOrder.Add($groupKey)
    }
    $groups[$groupKey].Add([pscustomobject]@{ Text = $text; Key = ($identifier + '|' + $dataText) })
}

$unique = New-Object System.Collections.Generic.List[object]
$seen = @{}
foreach ($groupKey in $groupOrder) {
    if ($pathPrefixes.Count -gt 0 -and -not $pathHits.ContainsKey($groupKey)) { continue }
    $keys = @($groups[$groupKey] | ForEach-Object { $_.Key })
    $signature = Get-Sha256Hex -Text ($keys -join "`n")
    if ($seen.ContainsKey($signature)) { continue }
    $seen[$signature] = $true
    $groupTexts = New-Object System.Collections.Generic.List[string]
    foreach ($member in $groups[$groupKey]) { $groupTexts.Add([string] $member.Text) }
    $unique.Add([pscustomobject]@{ Texts = $groupTexts })
}

$keep = $unique.Count
$encoded = ''
$eventCount = 0
while ($true) {
    $parts = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt $keep; $i++) {
        foreach ($item in $unique[$i].Texts) { $parts.Add($item) }
    }
    $eventCount = $parts.Count
    if ($parts.Count -eq 0) { $encoded = ''; break }
    $encoded = ConvertTo-Base64Gzip -Text ('<Events>' + ($parts -join '') + '</Events>')
    if ($encoded.Length -le $maxChars -or $keep -le 1) { break }
    $keep = [int] [Math]::Floor($keep * 0.8)
    if ($keep -lt 1) { $keep = 1 }
}

[System.IO.File]::WriteAllText($outputFile, $encoded, (New-Object System.Text.ASCIIEncoding))
$truncated = 0
if ($keep -lt $unique.Count -or $encoded.Length -gt $maxChars) { $truncated = 1 }

# De feitenregels. Elk deel vangt zijn eigen fout af: een logboek dat niet te lezen is, mag het bewijs en de kopregel niet in de weg zitten.
$factLines = New-Object System.Collections.Generic.List[string]

# Het logboek zelf: de gegevens van het logboek (aantal records, oudste recordnummer, grootte, tijden) en zijn configuratie (maximum). De waarden krijgen de vorm 'naam: waarde', zodat de tests dezelfde invoer kunnen geven.
try {
    $infoLines = @()
    if ($null -ne $logInfoLines) { $infoLines = @($logInfoLines) }
    else {
        $information = [System.Diagnostics.Eventing.Reader.EventLogSession]::GlobalSession.GetLogInformation($logName, [System.Diagnostics.Eventing.Reader.PathType]::LogName)
        $configuration = New-Object System.Diagnostics.Eventing.Reader.EventLogConfiguration($logName)
        try {
            $infoLines += ('numberOfLogRecords: ' + $information.RecordCount)
            $infoLines += ('oldestRecordNumber: ' + $information.OldestRecordNumber)
            $infoLines += ('fileSize: ' + $information.FileSize)
            if ($null -ne $information.CreationTime) { $infoLines += ('creationTime: ' + $information.CreationTime.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss') + 'Z') }
            if ($null -ne $information.LastWriteTime) { $infoLines += ('lastWriteTime: ' + $information.LastWriteTime.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss') + 'Z') }
            $infoLines += ('maxSize: ' + $configuration.MaximumSizeInBytes)
        }
        finally {
            $configuration.Dispose()
        }
    }
    $info = @{}
    foreach ($infoLine in $infoLines) {
        $pair = [regex]::Match([string] $infoLine, '^\s*([A-Za-z]+):\s*(.*?)\s*$')
        if ($pair.Success -and -not $info.ContainsKey($pair.Groups[1].Value)) { $info[$pair.Groups[1].Value] = $pair.Groups[2].Value }
    }
    $logTokens = New-Object System.Collections.Generic.List[string]
    foreach ($field in @(@('records', 'numberOfLogRecords'), @('oldest', 'oldestRecordNumber'), @('size', 'fileSize'), @('max', 'maxSize'))) {
        $value = ''
        if ($info.ContainsKey($field[1])) { $value = [string] $info[$field[1]] }
        if ($value -match '^[0-9]{1,15}$') { $logTokens.Add($field[0] + '=' + $value) }
    }
    foreach ($field in @(@('created', 'creationTime'), @('written', 'lastWriteTime'))) {
        $value = ''
        if ($info.ContainsKey($field[1])) { $value = [string] $info[$field[1]] }
        if ($value -match '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}') { $logTokens.Add($field[0] + '=' + $value.Substring(0, 19) + 'Z') }
    }
    if ($logTokens.Count -eq 0) { throw 'geen bruikbare velden' }
    $factLines.Add('RISE-EVIDENCE-LOG ' + ($logTokens -join ' '))
}
catch {
    $factLines.Add('RISE-EVIDENCE-LOG error=' + (ConvertTo-SafeLabel -Text $_.Exception.Message -MaxLength 45))
}

# De telling per ID van het hele logboek, met een tijdslimiet ($countSeconds): dan is partial=1 en is de telling niet volledig.
try {
    $idCounts = @{}
    $counted = 0
    $partial = 0
    if ($null -ne $logCounts) {
        foreach ($key in $logCounts.Keys) {
            $idCounts[[string] $key] = [int] $logCounts[$key]
            $counted += [int] $logCounts[$key]
        }
    }
    else {
        $query = New-Object System.Diagnostics.Eventing.Reader.EventLogQuery($logName, [System.Diagnostics.Eventing.Reader.PathType]::LogName)
        $reader = New-Object System.Diagnostics.Eventing.Reader.EventLogReader($query)
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            while ($true) {
                $record = $reader.ReadEvent()
                if ($null -eq $record) { break }
                $recordKey = [string] $record.Id
                $idCounts[$recordKey] = 1 + [int] $idCounts[$recordKey]
                $counted++
                $record.Dispose()
                if (($counted % 200) -eq 0 -and $clock.Elapsed.TotalSeconds -gt $countSeconds) { $partial = 1; break }
            }
        }
        finally {
            $reader.Dispose()
        }
    }
    $idTokens = New-Object System.Collections.Generic.List[string]
    $idTokens.Add('counted=' + $counted)
    $idTokens.Add('partial=' + $partial)
    $sortedIds = @($idCounts.Keys | Sort-Object { [int] $_ })
    foreach ($key in @($sortedIds | Select-Object -First 40)) { $idTokens.Add($key + '=' + $idCounts[$key]) }
    if ($sortedIds.Count -gt 40) { $idTokens.Add('more=' + ($sortedIds.Count - 40)) }
    $factLines.Add('RISE-EVIDENCE-IDS ' + ($idTokens -join ' '))
}
catch {
    $factLines.Add('RISE-EVIDENCE-IDS error=' + (ConvertTo-SafeLabel -Text $_.Exception.Message -MaxLength 45))
}

# Wat de export las, per ID, voor het weglaten van dubbele groepen. source=file: de bron was een bestand (een filter van een ander script), niet het logboek.
$readSource = 'log'
if ($sourceFile -ne '') { $readSource = 'file' }
$readTokens = New-Object System.Collections.Generic.List[string]
$readTokens.Add('source=' + $readSource)
foreach ($eventId in $eventIds) { $readTokens.Add(([string] $eventId) + '=' + [int] $readCounts[[string] $eventId]) }
$factLines.Add('RISE-EVIDENCE-READ ' + ($readTokens -join ' '))

# De bestanden per map en het beleid, voor de gebeurtenissen 3076 en 3077.
foreach ($fileId in '3076', '3077') {
    $fact = $fileFacts[$fileId]
    $dirTokens = New-Object System.Collections.Generic.List[string]
    foreach ($pair in @(@('id', $fileId), @('events', $fact.Events), @('paths', $fact.WithPath), @('azure', $fact.Azure), @('avd', $fact.Avd), @('folders', $fact.Folders.Count))) {
        $dirTokens.Add($pair[0] + '=' + $pair[1])
    }
    $rank = 0
    foreach ($entry in @(Get-TopEntries -Table $fact.Folders -Count 8)) {
        $rank++
        $dirTokens.Add('d' + $rank + '=' + $entry.Number + 'x-' + $entry.Name)
    }
    $factLines.Add('RISE-EVIDENCE-DIR ' + ($dirTokens -join ' '))
    $policyTokens = New-Object System.Collections.Generic.List[string]
    foreach ($pair in @(@('id', $fileId), @('events', $fact.Events), @('named', $fact.Named), @('names', $fact.Policies.Count))) {
        $policyTokens.Add($pair[0] + '=' + $pair[1])
    }
    $rank = 0
    foreach ($entry in @(Get-TopEntries -Table $fact.Policies -Count 6)) {
        $rank++
        $policyTokens.Add('p' + $rank + '=' + $entry.Number + 'x-' + $entry.Name)
    }
    $factLines.Add('RISE-EVIDENCE-POLICY ' + ($policyTokens -join ' '))
}

foreach ($factLine in $factLines) { Write-Output $factLine }
Write-Output ('RISE-EVIDENCE read=' + $texts.Count + ' groups=' + $groupOrder.Count + ' unique=' + $unique.Count + ' kept=' + $eventCount + ' truncated=' + $truncated + ' length=' + $encoded.Length + ' sha256=' + (Get-Sha256Hex -Text $encoded))
