# Draait met Run Command op de test-VM van de auditronde (SYSTEM, Windows PowerShell 5.1, alleen ASCII).
# Het script exporteert de gebeurtenissen 3076, 3077 en 3089 van Microsoft-Windows-CodeIntegrity/Operational als XML,
# comprimeert ze met gzip en schrijft het resultaat als base64 in een bestand. Run Command geeft hoogstens 4 KB terug,
# dus de pipeline haalt het bestand daarna in stukken op (Read-EvidenceChunk.ps1). De uitvoer is een kopregel.
# Een gebeurtenis 3089 hoort bij een gebeurtenis 3076 of 3077 met dezelfde Correlation ActivityID. Daarom blijven die
# gebeurtenissen samen: dubbele groepen vervallen, en is het resultaat te groot, dan valt het einde weg, nooit een deel van een groep.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$logName = 'Microsoft-Windows-CodeIntegrity/Operational'
$eventIds = @(3076, 3077, 3089)
$outputFile = 'C:\Windows\Temp\rise-ci-evidence.b64'
$maxChars = 120000
$sourceFile = ''
# De tests zetten deze variabelen vooraf. Op de VM bestaan ze niet en gelden de waarden hierboven.
if (Test-Path variable:RiseEvidenceOutput) { $outputFile = [string] $RiseEvidenceOutput }
if (Test-Path variable:RiseEvidenceMaxChars) { $maxChars = [int] $RiseEvidenceMaxChars }
if (Test-Path variable:RiseEvidenceSource) { $sourceFile = [string] $RiseEvidenceSource }
if (Test-Path variable:RiseEvidenceLog) { $logName = [string] $RiseEvidenceLog }
if (Test-Path variable:RiseEvidenceIds) { $eventIds = @($RiseEvidenceIds) }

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

$texts = @(Get-EventXmlText)

# Groepeer op Correlation ActivityID. Een gebeurtenis zonder ActivityID is een groep op zich.
$groupOrder = New-Object System.Collections.Generic.List[string]
$groups = @{}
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
    if ($null -ne $data) { $dataText = $data.InnerXml }
    $counter++
    $groupKey = $activity
    if ($groupKey -eq '') { $groupKey = 'zonder-' + $counter }
    if (-not $groups.ContainsKey($groupKey)) {
        $groups[$groupKey] = New-Object System.Collections.Generic.List[object]
        $groupOrder.Add($groupKey)
    }
    $groups[$groupKey].Add([pscustomobject]@{ Text = $text; Key = ($identifier + '|' + $dataText) })
}

$unique = New-Object System.Collections.Generic.List[object]
$seen = @{}
foreach ($groupKey in $groupOrder) {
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
Write-Output ('RISE-EVIDENCE read=' + $texts.Count + ' groups=' + $groupOrder.Count + ' unique=' + $unique.Count + ' kept=' + $eventCount + ' truncated=' + $truncated + ' length=' + $encoded.Length + ' sha256=' + (Get-Sha256Hex -Text $encoded))
