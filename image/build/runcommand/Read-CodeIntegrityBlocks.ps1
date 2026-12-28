# Read-CodeIntegrityBlocks.ps1 - leest op de test-VM, ALLEEN LEZEN, de gebeurtenissen 3076, 3077 en 3089 van Microsoft-Windows-CodeIntegrity/Operational in een compact formaat dat ook werkt in Constrained Language Mode (Run Command, SYSTEM, Windows PowerShell 5.1, alleen ASCII).
# Aanleiding: onder een gehandhaafde toegestane lijst draait de tekst van een Run Command in Constrained Language Mode (gemeten in run 52303837102: 'Taalmodus van de Run Command op de VM: ConstrainedLanguage'). Export-CodeIntegrityEvents.ps1
# gebruikt daar gzip, base64, SHA256 en .NET-methoden (EventLogSession, ToXml, File.WriteAllText) en gaf er geen uitvoer. Dit script gebruikt alleen cmdlets, wevtutil.exe (de XML van de gebeurtenissen: ToXml() bestaat niet in Constrained Language Mode),
# reguliere expressies en gewone operators; de controlesom komt van Get-FileHash en zo niet van certutil.exe -hashfile. Het kan niet comprimeren en niet naar base64: het schrijft per bestand EEN regel in plaats van de volledige gebeurtenis.
# Het bestand (standaard C:\Windows\Temp\rise-ci-evidence.b64: dezelfde naam als bij Export-CodeIntegrityEvents.ps1, zodat Read-EvidenceChunk.ps1 het zonder parameter leest) is een tekst op een regel, zonder spaties of regeleinden:
#   RISE-CI-COMPACT/1<M|<hoogste recordnummer van alles wat is gelezen>|<aantal gebeurtenissen 3089><E|<ID>|<hoogste recordnummer>|<ActivityID>|<UserWriteable>|<PolicyName>|<aantal>|<pad>...<S|<ActivityID>|<eerste uitgever met een handtekening of leeg>...
# De records staan achter elkaar met < ertussen (een teken dat niet in een bestandsnaam kan staan), de velden met |, en een spatie is >. Een tekst die niet uit ASCII bestaat, krijgt een vraagteken. Een record E is een bestand met zijn aantal gebeurtenissen
# (dezelfde ID, hetzelfde pad, dezelfde UserWriteable en hetzelfde beleid); een record S hoort bij de ActivityID van een record E (de uitgever uit de gebeurtenissen 3089 met dezelfde Correlation ActivityID).
# Run Command geeft hoogstens 4 KB terug, dus de pipeline haalt het bestand daarna in stukken op (Read-EvidenceChunk.ps1). De uitvoer is een paar feitenregels (dezelfde als bij Export-CodeIntegrityEvents.ps1: RISE-EVIDENCE-LOG, -IDS, -READ, -DIR en -POLICY) en
# als LAATSTE regel de kopregel RISE-EVIDENCE met format=compact. Is het resultaat groter dan de grens, dan vallen de records met het laagste aantal weg (truncated=1), nooit een deel van een record.
# De tweede lezing (na de aanvalstest) vraagt de pipeline met twee variabelen vooraf: RiseEvidenceAfterRecordId (alleen gebeurtenissen met een hoger recordnummer) en RiseEvidencePathPrefixes (alleen bestanden waarvan het pad zonder volume met een van deze
# voorvoegsels begint, in kleine letters). De tests zetten ook RiseEvidenceSource (een XML-bestand met gebeurtenissen in plaats van het logboek), RiseEvidenceOutput, RiseEvidenceMaxChars, RiseEvidenceMaxRead, RiseEvidenceLog, RiseEvidenceIds,
# RiseEvidenceLogInfo, RiseEvidenceLogCounts en RiseEvidenceCountSeconds (0 slaat de telling van het hele logboek over).
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$logName = 'Microsoft-Windows-CodeIntegrity/Operational'
$eventIds = @(3076, 3077, 3089)
$outputFile = 'C:\Windows\Temp\rise-ci-evidence.b64'
$maxChars = 24000
$maxRead = 6000
$countMax = 20000
$countLog = $true
$sourceFile = ''
$logInfoLines = $null
$logCounts = $null
$afterRecordId = -1
$pathPrefixes = @()
if (Test-Path variable:RiseEvidenceAfterRecordId) { $afterRecordId = [long] $RiseEvidenceAfterRecordId }
if (Test-Path variable:RiseEvidencePathPrefixes) { $pathPrefixes = @($RiseEvidencePathPrefixes | ForEach-Object { ([string] $_).ToLowerInvariant() } | Where-Object { $_ -ne '' }) }
if (Test-Path variable:RiseEvidenceOutput) { $outputFile = [string] $RiseEvidenceOutput }
if (Test-Path variable:RiseEvidenceMaxChars) { $maxChars = [int] $RiseEvidenceMaxChars }
if (Test-Path variable:RiseEvidenceMaxRead) { $maxRead = [int] $RiseEvidenceMaxRead }
if (Test-Path variable:RiseEvidenceSource) { $sourceFile = [string] $RiseEvidenceSource }
if (Test-Path variable:RiseEvidenceLog) { $logName = [string] $RiseEvidenceLog }
if (Test-Path variable:RiseEvidenceIds) { $eventIds = @($RiseEvidenceIds) }
if (Test-Path variable:RiseEvidenceLogInfo) { $logInfoLines = @($RiseEvidenceLogInfo) }
if (Test-Path variable:RiseEvidenceLogCounts) { $logCounts = $RiseEvidenceLogCounts }
if (Test-Path variable:RiseEvidenceCountSeconds) { if ([int] $RiseEvidenceCountSeconds -le 0) { $countLog = $false } }

# De gebeurtenissen als XML-tekst, een element per gebeurtenis, de oudste eerst (wevtutil qe /rd:false). Uit een bestand als de test dat vraagt.
function Get-EventXmlText {
    if ($sourceFile -ne '') {
        $raw = Get-Content -LiteralPath $sourceFile -Raw -ErrorAction Stop
        return @([regex]::Matches([string] $raw, '(?s)<Event[ >].*?</Event>') | ForEach-Object { $_.Value })
    }
    $exe = Join-Path $env:SystemRoot 'System32\wevtutil.exe'
    $idText = (@($eventIds | ForEach-Object { 'EventID=' + $_ }) -join ' or ')
    $query = '*[System[(' + $idText + ')'
    if ($afterRecordId -ge 0) { $query = $query + ' and EventRecordID>' + $afterRecordId }
    $query = $query + ']]'
    $lines = @(& $exe qe $logName ('/q:' + $query) ('/c:' + $maxRead) '/rd:false' '/f:xml' 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { throw ('wevtutil qe mislukte (afsluitcode ' + $LASTEXITCODE + ')') }
    return @([regex]::Matches(($lines -join "`n"), '(?s)<Event[ >].*?</Event>') | ForEach-Object { $_.Value })
}

function ConvertFrom-XmlText {
    param([string] $Text)
    return ([string] $Text).Replace('&lt;', '<').Replace('&gt;', '>').Replace('&quot;', '"').Replace('&apos;', "'").Replace('&amp;', '&')
}

function Get-XmlData {
    param([string] $Event, [string] $Name)
    $match = [regex]::Match($Event, '(?s)<Data Name=[''"]' + [regex]::Escape($Name) + '[''"]>(.*?)</Data>')
    if ($match.Success) { return (ConvertFrom-XmlText -Text $match.Groups[1].Value).Trim() }
    return ''
}

# Een naam voor de feitenregels: alleen letters, cijfers en ._- (de rest wordt een streepje) en hoogstens $MaxLength tekens.
function ConvertTo-SafeLabel {
    param([string] $Text, [int] $MaxLength)
    $label = [regex]::Replace([string] $Text, '[^A-Za-z0-9._-]', '-')
    if ($label.Length -gt $MaxLength) { $label = $label.Substring(0, $MaxLength) }
    return $label
}

# Een veld van het bestand: ASCII, zonder | < > en spatie (een spatie is >), hoogstens $MaxLength tekens.
function ConvertTo-Field {
    param([string] $Text, [int] $MaxLength)
    $field = [regex]::Replace([string] $Text, '[^\x20-\x7E]', '?')
    $field = [regex]::Replace($field, '[|<>]', '?')
    if ($field.Length -gt $MaxLength) { $field = $field.Substring(0, $MaxLength) }
    return $field.Replace(' ', '>')
}

# Het pad van een gebeurtenis zonder \Device\HarddiskVolumeN en zonder de backslashes aan de rand: Windows\System32\x.dll.
function Get-VolumeRelativePath {
    param([string] $Path)
    $relative = [regex]::Replace($Path, '(?i)^\\Device\\HarddiskVolume[0-9]+', '')
    return $relative.Trim([char] 92)
}

# De eerste twee mappen van het pad (de bestandsnaam is geen map). Onder Users alleen Users, zonder de naam van de gebruiker. Een bestand direct op het volume heeft geen map: volume-root.
function Get-FolderLabel {
    param([string] $Path)
    $parts = @([regex]::Split((Get-VolumeRelativePath -Path $Path), '\\') | Where-Object { $_ -ne '' })
    if ($parts.Count -le 1) { return 'volume-root' }
    $label = [string] $parts[0]
    if ($label -ine 'Users' -and $parts.Count -gt 2) { $label = $label + '-' + [string] $parts[1] }
    return (ConvertTo-SafeLabel -Text $label -MaxLength 45)
}

# azure: de VM-agent en de extensies van Azure; avd: de agent van AVD.
function Get-PlatformKind {
    param([string] $Path)
    $rest = ('\' + (Get-VolumeRelativePath -Path $Path)).ToLowerInvariant()
    if ($rest -match '^\\(windowsazure|packages\\plugins)\\') { return 'azure' }
    if ($rest -match '^\\(program files\\microsoft rdinfra|deployagent)\\') { return 'avd' }
    return ''
}

# De grootste $Count items van een tabel naam -> aantal: het grootste aantal eerst, bij gelijk aantal op naam.
function Get-TopEntries {
    param([hashtable] $Table, [int] $Count)
    $list = @()
    foreach ($key in $Table.Keys) { $list += @{ Name = [string] $key; Number = [int] $Table[$key] } }
    return @($list | Sort-Object -Property @{ Expression = { $_.Number }; Descending = $true }, @{ Expression = { $_.Name }; Descending = $false } | Select-Object -First $Count)
}

# De controlesom: Get-FileHash, en zo niet (in een sessie die zichzelf met de hand in Constrained Language Mode zette, laadt die cmdlet niet: 'Only core types are supported in this language mode'; Windows PowerShell 5.1
# heeft er een functie voor), dan certutil.exe -hashfile (zoals Run-Acceptance.ps1). Beide geven SHA-256 als 64 hexadecimale tekens; certutil toont ze op sommige Windows-versies met spaties.
function Get-Sha256Text {
    param([string] $Path)
    try {
        $hash = [string] (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash
        if ($hash -match '^[0-9A-Fa-f]{64}$') { return $hash.ToLower() }
    }
    catch { $hash = '' }
    $exe = Join-Path $env:SystemRoot 'System32\certutil.exe'
    foreach ($line in @(& $exe -hashfile $Path SHA256 2>&1 | ForEach-Object { "$_" })) {
        $candidate = [regex]::Replace($line, '\s', '')
        if ($candidate -match '^[0-9A-Fa-f]{64}$') { return $candidate.ToLower() }
    }
    return ''
}

# wevtutil gli (informatie over het logboek) of gl (instellingen): de regels 'naam: waarde'.
function Get-WevtLine {
    param([string] $Command)
    $exe = Join-Path $env:SystemRoot 'System32\wevtutil.exe'
    $lines = @(& $exe $Command $logName 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { throw ('wevtutil ' + $Command + ' mislukte (afsluitcode ' + $LASTEXITCODE + ')') }
    return $lines
}

$texts = @(Get-EventXmlText)

$readCounts = @{}
$fileFacts = @{}
foreach ($fileId in '3076', '3077') {
    $fileFacts[$fileId] = @{ Events = 0; WithPath = 0; Azure = 0; Avd = 0; Named = 0; Folders = @{}; Policies = @{} }
}
$records = @{}
$signatures = @{}
$activities = @{}
$maxRecord = [long] 0
$count3089 = 0
$read = 0
foreach ($text in $texts) {
    $idMatch = [regex]::Match($text, '<EventID[^>]*>\s*([0-9]+)\s*</EventID>')
    if (-not $idMatch.Success) { continue }
    $identifier = $idMatch.Groups[1].Value
    $recordId = [long] 0
    $recordMatch = [regex]::Match($text, '<EventRecordID>\s*([0-9]{1,18})\s*</EventRecordID>')
    if ($recordMatch.Success) { $recordId = [long] $recordMatch.Groups[1].Value }
    # De tweede lezing: alleen wat na de eerste lezing is geschreven (een hoger recordnummer). Een gebeurtenis zonder leesbaar recordnummer valt weg: dan is niet te bewijzen dat ze nieuw is.
    if ($afterRecordId -ge 0 -and (-not $recordMatch.Success -or $recordId -le $afterRecordId)) { continue }
    $read++
    if ($recordId -gt $maxRecord) { $maxRecord = $recordId }
    $readCounts[$identifier] = 1 + [int] $readCounts[$identifier]
    $activity = ''
    $activityMatch = [regex]::Match($text, '<Correlation[^>]*ActivityID=[''"]\{?([^''"}]*)\}?[''"]')
    if ($activityMatch.Success) { $activity = $activityMatch.Groups[1].Value.Trim().ToLowerInvariant() }
    if ($activity -ne '') { $activities[$activity] = 1 }
    if ($identifier -eq '3089') {
        $count3089++
        $signature = Get-XmlData -Event $text -Name 'SignatureType'
        $publisher = Get-XmlData -Event $text -Name 'PublisherName'
        if (-not $signatures.ContainsKey($activity)) { $signatures[$activity] = '' }
        if ($signatures[$activity] -eq '' -and $signature -ne '0' -and $publisher -ne '' -and $publisher -ne 'Unknown') { $signatures[$activity] = $publisher }
        continue
    }
    if ($identifier -ne '3076' -and $identifier -ne '3077') { continue }
    $fileName = Get-XmlData -Event $text -Name 'File Name'
    if ($fileName -eq '') { $fileName = Get-XmlData -Event $text -Name 'FileNameBuffer' }
    $policyName = Get-XmlData -Event $text -Name 'PolicyName'
    if ($policyName -eq '') { $policyName = Get-XmlData -Event $text -Name 'PolicyNameBuffer' }
    $writeable = Get-XmlData -Event $text -Name 'UserWriteable'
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
    # Het filter op het pad (alleen met voorvoegsels): een gebeurtenis 3076 of 3077 telt mee als het bestand onder een van de voorvoegsels staat.
    if ($pathPrefixes.Count -gt 0) {
        $relativeLower = ([regex]::Replace($fileName, '^(\\\?\?\\)?([A-Za-z]:|\\Device\\HarddiskVolume[0-9]+)', '')).TrimStart([char] 92).ToLowerInvariant()
        $under = $false
        foreach ($prefix in $pathPrefixes) {
            if ($fileName -ne '' -and $relativeLower.StartsWith($prefix)) { $under = $true; break }
        }
        if (-not $under) { continue }
    }
    $key = $identifier + '|' + $fileName + '|' + $writeable + '|' + $policyName
    if (-not $records.ContainsKey($key)) {
        $records[$key] = @{ Id = $identifier; Record = [long] 0; Activities = @(); Writeable = $writeable; Policy = $policyName; File = $fileName; Number = 0 }
    }
    $item = $records[$key]
    $item.Number++
    if ($recordId -gt $item.Record) { $item.Record = $recordId }
    # Een bestand dat meer dan eens is geblokkeerd, heeft meer dan een ActivityID: de ondertekenaar komt van de eerste die een gebeurtenis 3089 heeft (hoogstens 6 onthouden).
    if ($activity -ne '' -and $item.Activities.Count -lt 6 -and $item.Activities -notcontains $activity) { $item.Activities += $activity }
}

# Het bestand: de kop en de records, de records met het hoogste aantal eerst; wat niet meer in de grens past, valt weg (truncated).
$ordered = @($records.Values | Sort-Object -Property @{ Expression = { $_.Number }; Descending = $true }, @{ Expression = { $_.File }; Descending = $false })
$parts = @('RISE-CI-COMPACT/1', ('M|' + $maxRecord + '|' + $count3089))
$length = $parts[0].Length + $parts[1].Length + 1
$emitted = @{}
$kept = 0
$truncated = 0
foreach ($item in $ordered) {
    $activity = ''
    foreach ($candidate in @($item.Activities)) {
        if ($activity -eq '') { $activity = [string] $candidate }
        if ($signatures.ContainsKey([string] $candidate)) { $activity = [string] $candidate; break }
    }
    $recordLine = 'E|' + $item.Id + '|' + $item.Record + '|' + $activity + '|' + (ConvertTo-Field -Text $item.Writeable -MaxLength 12) + '|' + (ConvertTo-Field -Text $item.Policy -MaxLength 60) + '|' + $item.Number + '|' + (ConvertTo-Field -Text $item.File -MaxLength 240)
    $signatureLine = ''
    if ($activity -ne '' -and $signatures.ContainsKey($activity) -and -not $emitted.ContainsKey($activity)) {
        $signatureLine = 'S|' + $activity + '|' + (ConvertTo-Field -Text $signatures[$activity] -MaxLength 60)
    }
    $needed = $recordLine.Length + 1
    if ($signatureLine -ne '') { $needed += $signatureLine.Length + 1 }
    if ($length + $needed -gt $maxChars) { $truncated = 1; break }
    $parts += $recordLine
    if ($signatureLine -ne '') { $parts += $signatureLine; $emitted[$activity] = 1 }
    $length += $needed
    $kept++
}
$encoded = $parts -join '<'
Set-Content -LiteralPath $outputFile -Value $encoded -Encoding ASCII -NoNewline -ErrorAction Stop
$hash = Get-Sha256Text -Path $outputFile

# De feitenregels. Elk deel vangt zijn eigen fout af: een logboek dat niet te lezen is, mag het bewijs en de kopregel niet in de weg zitten.
$factLines = @()

# Het logboek zelf: de gegevens van het logboek (aantal records, oudste recordnummer, grootte, tijden) en zijn configuratie (maximum).
try {
    $infoLines = @()
    if ($null -ne $logInfoLines) { $infoLines = @($logInfoLines) }
    else { $infoLines = @(Get-WevtLine -Command 'gli') + @(Get-WevtLine -Command 'gl') }
    $info = @{}
    foreach ($infoLine in $infoLines) {
        $pair = [regex]::Match([string] $infoLine, '^\s*([A-Za-z]+):\s*(.*?)\s*$')
        if ($pair.Success -and -not $info.ContainsKey($pair.Groups[1].Value)) { $info[$pair.Groups[1].Value] = $pair.Groups[2].Value }
    }
    $logTokens = @()
    foreach ($field in @(@('records', 'numberOfLogRecords'), @('oldest', 'oldestRecordNumber'), @('size', 'fileSize'), @('max', 'maxSize'))) {
        $value = ''
        if ($info.ContainsKey($field[1])) { $value = [string] $info[$field[1]] }
        if ($value -match '^[0-9]{1,15}$') { $logTokens += ($field[0] + '=' + $value) }
    }
    foreach ($field in @(@('created', 'creationTime'), @('written', 'lastWriteTime'))) {
        $value = ''
        if ($info.ContainsKey($field[1])) { $value = [string] $info[$field[1]] }
        if ($value -match '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}') { $logTokens += ($field[0] + '=' + $value.Substring(0, 19) + 'Z') }
    }
    if ($logTokens.Count -eq 0) { throw 'geen bruikbare velden' }
    $factLines += ('RISE-EVIDENCE-LOG ' + ($logTokens -join ' '))
}
catch {
    $factLines += ('RISE-EVIDENCE-LOG error=' + (ConvertTo-SafeLabel -Text $_.Exception.Message -MaxLength 45))
}

# De telling per ID van het logboek: de nieuwste $countMax gebeurtenissen (Get-WinEvent); is dat aantal bereikt, dan is partial=1 en is de telling niet volledig.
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
    elseif (-not $countLog) {
        $partial = 1
    }
    else {
        $found = @()
        try { $found = @(Get-WinEvent -LogName $logName -MaxEvents $countMax -ErrorAction Stop) }
        catch { if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { throw } }
        foreach ($group in @($found | Group-Object -Property Id)) {
            $idCounts[[string] $group.Name] = [int] $group.Count
            $counted += [int] $group.Count
        }
        if ($found.Count -ge $countMax) { $partial = 1 }
    }
    $idTokens = @(('counted=' + $counted), ('partial=' + $partial))
    $sortedIds = @($idCounts.Keys | Sort-Object { [int] $_ })
    foreach ($key in @($sortedIds | Select-Object -First 40)) { $idTokens += ($key + '=' + $idCounts[$key]) }
    if ($sortedIds.Count -gt 40) { $idTokens += ('more=' + ($sortedIds.Count - 40)) }
    $factLines += ('RISE-EVIDENCE-IDS ' + ($idTokens -join ' '))
}
catch {
    $factLines += ('RISE-EVIDENCE-IDS error=' + (ConvertTo-SafeLabel -Text $_.Exception.Message -MaxLength 45))
}

# Wat de export las, per ID. source=file: de bron was een bestand, niet het logboek.
$readSource = 'log'
if ($sourceFile -ne '') { $readSource = 'file' }
$readTokens = @(('source=' + $readSource))
foreach ($eventId in $eventIds) { $readTokens += (([string] $eventId) + '=' + [int] $readCounts[[string] $eventId]) }
$factLines += ('RISE-EVIDENCE-READ ' + ($readTokens -join ' '))

# De bestanden per map en het beleid, voor de gebeurtenissen 3076 en 3077.
foreach ($fileId in '3076', '3077') {
    $fact = $fileFacts[$fileId]
    $dirTokens = @(('id=' + $fileId), ('events=' + $fact.Events), ('paths=' + $fact.WithPath), ('azure=' + $fact.Azure), ('avd=' + $fact.Avd), ('folders=' + $fact.Folders.Count))
    $rank = 0
    foreach ($entry in @(Get-TopEntries -Table $fact.Folders -Count 8)) {
        $rank++
        $dirTokens += ('d' + $rank + '=' + $entry.Number + 'x-' + $entry.Name)
    }
    $factLines += ('RISE-EVIDENCE-DIR ' + ($dirTokens -join ' '))
    $policyTokens = @(('id=' + $fileId), ('events=' + $fact.Events), ('named=' + $fact.Named), ('names=' + $fact.Policies.Count))
    $rank = 0
    foreach ($entry in @(Get-TopEntries -Table $fact.Policies -Count 6)) {
        $rank++
        $policyTokens += ('p' + $rank + '=' + $entry.Number + 'x-' + $entry.Name)
    }
    $factLines += ('RISE-EVIDENCE-POLICY ' + ($policyTokens -join ' '))
}

foreach ($factLine in $factLines) { Write-Output $factLine }
Write-Output ('RISE-EVIDENCE read=' + $read + ' groups=' + $activities.Count + ' unique=' + $records.Count + ' kept=' + $kept + ' truncated=' + $truncated + ' length=' + $encoded.Length + ' sha256=' + $hash + ' format=compact')
