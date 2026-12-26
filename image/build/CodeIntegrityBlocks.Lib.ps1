Set-StrictMode -Version Latest

# Wat de toegestane lijst in de auditronde nog blokkeert: de gebeurtenissen 3076 (auditmodus) en 3077 (gehandhaafd) van Microsoft-Windows-CodeIntegrity/Operational, uit het bewijs van de auditronde
# (Receive-VmEvidence haalt het XML-bestand van runcommand\Export-CodeIntegrityEvents.ps1 in stukken met controlesom op; het staat alleen in de werkmap van de run). Aanleiding: de toegestane lijst v2 (#131)
# dekt de Azure-platformonderdelen met pad-regels (de gastagent, SecAgent, de Entra-extensie) en een FilePublisher (de Run Command-handler). Een auditronde moet laten zien of er dan nog 3076 voor die
# onderdelen is. Per gebeurtenis meldt de sectie alleen de map (de eerste twee delen van het pad, zonder het volume; onder Users alleen Users), de bestandsnaam, de ondertekenaar in het kort (uit de
# gebeurtenis 3089 met dezelfde Correlation ActivityID) en UserWriteable, en daarnaast het totaal en het aantal per gebeurtenis-ID. Alles wordt tot letters, cijfers en gewone leestekens teruggebracht: het
# zijn gegevens van een VM in het subscription. De sectie beoordeelt niets en laat de test nooit mislukken; de verwachting van de eigenaar van de payload staat naast de meting.
# NIET gemeten: een auditronde met deze lijst op een echte VM; of de gebeurtenissen in het bewijs van na het opstarten ook de aanvalstest bevatten (het bewijs wordt voor de aanvalstest gelezen).

$script:CiBlockMaxRows = 40
$script:CiBlockPartChars = 45
$script:CiBlockSignerChars = 30

# De verwachting van de eigenaar van de payload (image/policy/appcontrol/README.md, 'De auditronde met deze lijst'; platform-signers.json): geen gebeurtenis meer voor deze onderdelen. Prefix is het pad
# zonder volume en zonder hoofdletters. De zeven bestanden van de Run Command-handler: vier met de uitgever Microsoft Corporation (CA Microsoft Code Signing PCA 2024) en drie bibliotheken met de CA
# Azure RSA Public Services Code Signing PCA.
$script:CiBlockExpectedFolders = @(
    [pscustomobject]@{ Text = 'WindowsAzure\GuestAgent_* (de gastagent, pad-regel)'; Prefix = 'windowsazure\guestagent_' }
    [pscustomobject]@{ Text = 'WindowsAzure\SecAgent (pad-regel)'; Prefix = 'windowsazure\secagent\' }
    [pscustomobject]@{ Text = 'Packages\Plugins\Microsoft.Azure.ActiveDirectory.AADLoginForWindows (de Entra-extensie, pad-regel)'; Prefix = 'packages\plugins\microsoft.azure.activedirectory.aadloginforwindows\' }
)
$script:CiBlockRunCommandFolder = 'packages\plugins\microsoft.cplat.core.runcommandhandlerwindows\'
$script:CiBlockRunCommandFiles = @('runcommandhandler.exe', 'runcommandhandler.common.dll', 'utils.dll', 'extensioneventlogger.dll', 'microsoft.azure.storage.blob.dll', 'microsoft.azure.storage.common.dll', 'newtonsoft.json.dll')

# Het pad van een gebeurtenis zonder het volume: \Device\HarddiskVolume3\Windows\x.exe, C:\Windows\x.exe en \??\C:\Windows\x.exe worden Windows\x.exe. Leeg als er niets overblijft.
function ConvertTo-CiRelativePath {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Path
    )

    $text = ([string] $Path).Trim()
    $text = [regex]::Replace($text, '^\\\?\?\\', '')
    $text = [regex]::Replace($text, '^\\Device\\HarddiskVolume[0-9]+\\', '', 'IgnoreCase')
    $text = [regex]::Replace($text, '^[A-Za-z]:\\', '')
    return $text.TrimStart('\')
}

# Een deel van een pad voor de samenvatting: letters, cijfers en ._- (hoogstens CiBlockPartChars tekens); anders (een GUID of een naam met rare tekens) staat er (niet getoond).
function ConvertTo-CiPartLabel {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Part
    )

    $text = [string] $Part
    if ([string]::IsNullOrEmpty($text)) { return '(leeg)' }
    if ($text.Length -le $script:CiBlockPartChars -and $text -match '^[A-Za-z0-9._ ()+-]+$' -and -not (Test-TextContainsGuid -Text $text)) { return $text }
    return '(niet getoond)'
}

# De map van een bestand: de eerste twee delen van het pad zonder het volume (hoogstens een deel als het bestand direct in een map staat); onder Users alleen Users (profielmappen horen niet in de samenvatting).
function Get-CiFolderLabel {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $RelativePath
    )

    $parts = @(([string] $RelativePath) -split '\\' | Where-Object { $_ -ne '' })
    if ($parts.Count -le 1) { return '(wortel)' }
    if ($parts[0] -ieq 'Users') { return 'Users' }
    $folders = @($parts | Select-Object -First ([Math]::Min(2, $parts.Count - 1)))
    return (@($folders | ForEach-Object { ConvertTo-CiPartLabel -Part $_ }) -join '\')
}

# De bestandsnaam: het laatste deel van het pad, tot letters, cijfers en gewone leestekens (anders (niet getoond)).
function Get-CiFileLabel {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $RelativePath
    )

    $parts = @(([string] $RelativePath) -split '\\' | Where-Object { $_ -ne '' })
    if ($parts.Count -eq 0) { return '(leeg)' }
    $name = [string] $parts[$parts.Count - 1]
    if ($name.Length -le 60 -and $name -match '^[A-Za-z0-9._ ()+,-]+$') { return $name }
    return '(niet getoond)'
}

# Een patroon uit platform-signers.json (%OSDRIVE%\WindowsAzure\GuestAgent_*\*) als reguliere expressie voor het pad zonder volume (hoofdletters tellen niet mee; een jokerteken is elk aantal tekens).
function ConvertTo-CiPatternRegex {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Pattern
    )

    $text = [regex]::Replace(([string] $Pattern), '^%OSDRIVE%\\', '', 'IgnoreCase')
    $escaped = [regex]::Escape($text).Replace('\*', '.*').Replace('\?', '.')
    return "^$escaped$"
}

# De gebeurtenissen 3076, 3077 en 3089 uit het bestand (XML-fragmenten achter elkaar, of onder een wortelelement). Geeft Blocks (3076 en 3077: Id, Activity, Relative, UserWriteable, Policy), Signatures (per
# Correlation ActivityID de uitgevers uit de gebeurtenissen 3089, ongetekend: Unknown), de aantallen per ID en Problem (leeg als het bestand te lezen was). Gooit niet.
function Read-CiBlockEvent {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $EventsFile
    )

    $result = [pscustomobject]@{ Blocks = [System.Collections.Generic.List[object]]::new(); Signatures = @{}; Counts = @{ '3076' = 0; '3077' = 0; '3089' = 0 }; Problem = '' }
    if (-not (Test-Path -LiteralPath $EventsFile -PathType Leaf)) {
        $result.Problem = 'het bestand met de gebeurtenissen bestaat niet'
        return $result
    }
    try {
        $settings = [System.Xml.XmlReaderSettings]::new()
        $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
        $settings.XmlResolver = $null
        $settings.ConformanceLevel = [System.Xml.ConformanceLevel]::Fragment
        $stream = [System.IO.File]::OpenRead($EventsFile)
        try {
            $reader = [System.Xml.XmlReader]::Create($stream, $settings)
            try {
                while (-not $reader.EOF) {
                    if ($reader.NodeType -eq [System.Xml.XmlNodeType]::Element -and $reader.LocalName -eq 'Event') {
                        $document = [System.Xml.XmlDocument]::new()
                        $document.XmlResolver = $null
                        $document.LoadXml($reader.ReadOuterXml())
                        $root = $document.DocumentElement
                        $idNode = $root.SelectSingleNode("*[local-name()='System']/*[local-name()='EventID']")
                        $id = 0
                        if ($null -eq $idNode -or -not [int]::TryParse($idNode.InnerText.Trim(), [ref] $id)) { continue }
                        if ($id -notin 3076, 3077, 3089) { continue }
                        $result.Counts[[string] $id] = [int] $result.Counts[[string] $id] + 1
                        $activity = ''
                        $correlation = $root.SelectSingleNode("*[local-name()='System']/*[local-name()='Correlation']")
                        if ($null -ne $correlation) { $activity = $correlation.GetAttribute('ActivityID').Trim().Trim('{', '}').ToLowerInvariant() }
                        $data = @{}
                        foreach ($item in $root.SelectNodes("*[local-name()='EventData']/*[local-name()='Data']")) {
                            $name = $item.GetAttribute('Name')
                            if (-not [string]::IsNullOrEmpty($name) -and -not $data.ContainsKey($name)) { $data[$name] = $item.InnerText.Trim() }
                        }
                        if ($id -eq 3089) {
                            $type = [string] $(if ($data.ContainsKey('SignatureType')) { $data['SignatureType'] } else { '' })
                            $publisher = [string] $(if ($data.ContainsKey('PublisherName')) { $data['PublisherName'] } else { '' })
                            if (-not $result.Signatures.ContainsKey($activity)) { $result.Signatures[$activity] = [System.Collections.Generic.List[string]]::new() }
                            if ($type -ne '0' -and $publisher -and $publisher -ne 'Unknown') { $result.Signatures[$activity].Add($publisher) }
                            else { $result.Signatures[$activity].Add('') }
                            continue
                        }
                        $path = [string] $(if ($data.ContainsKey('File Name')) { $data['File Name'] } elseif ($data.ContainsKey('FileNameBuffer')) { $data['FileNameBuffer'] } else { '' })
                        $writeable = [string] $(if ($data.ContainsKey('UserWriteable')) { $data['UserWriteable'] } else { '' })
                        $writeableWord = '-'
                        if ($writeable -match '^(?i:true|1)$') { $writeableWord = 'true' }
                        elseif ($writeable -match '^(?i:false|0)$') { $writeableWord = 'false' }
                        $policy = [string] $(if ($data.ContainsKey('PolicyName')) { $data['PolicyName'] } else { '' })
                        $result.Blocks.Add([pscustomobject]@{ Id = $id; Activity = $activity; Relative = (ConvertTo-CiRelativePath -Path $path); UserWriteable = $writeableWord; Policy = $policy })
                    }
                    else {
                        [void] $reader.Read()
                    }
                }
            }
            finally {
                $reader.Dispose()
            }
        }
        finally {
            $stream.Dispose()
        }
    }
    catch {
        $result.Problem = "het bestand met de gebeurtenissen is niet te lezen: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 200)"
    }
    return $result
}

# De ondertekenaar van een gebeurtenis in het kort: de eerste uitgever met een handtekening uit de gebeurtenissen 3089 met dezelfde Correlation ActivityID; ongetekend als alle handtekeningen Unknown zijn;
# onbekend als er geen gebeurtenis 3089 bij hoort.
function Get-CiSignerLabel {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Activity,

        [Parameter(Mandatory)]
        [hashtable] $Signatures
    )

    if (-not $Activity -or -not $Signatures.ContainsKey($Activity)) { return 'onbekend (geen 3089)' }
    $named = @($Signatures[$Activity] | Where-Object { $_ })
    if ($named.Count -eq 0) { return 'ongetekend' }
    $label = [string] $named[0]
    if ($label.Length -le $script:CiBlockSignerChars -and $label -match "^[A-Za-z0-9 .,&'()_+-]+$") { return $label }
    return '(niet getoond)'
}

# De samenvatting van de blokkades: Totals (per ID en in totaal, het aantal verschillende bestanden), Policies (de naam van het beleid per aantal), Rows (per ID, map, bestand, ondertekenaar en UserWriteable het
# aantal, het meeste eerst; hoogstens CiBlockMaxRows), RowsOmitted, Expectations (de verwachting naast de meting) en PathRuleEvents (de gebeurtenissen voor bestanden die een pad-regel van PathPatterns dekt, met
# hoeveel UserWriteable true hebben). Gooit niet: Ok is onwaar als het bestand niet te lezen was (Problem zegt waarom).
function Get-CiBlockSummary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $EventsFile,

        [AllowNull()]
        [string[]] $PathPatterns = @()
    )

    # Een leeg pad is een bewijs zonder gebeurtenissen (de VM had er geen): de aantallen zijn dan nul en de verwachting klopt.
    $read = $(if ($EventsFile) { Read-CiBlockEvent -EventsFile $EventsFile } else { [pscustomobject]@{ Blocks = [System.Collections.Generic.List[object]]::new(); Signatures = @{}; Counts = @{ '3076' = 0; '3077' = 0; '3089' = 0 }; Problem = '' } })
    $summary = [pscustomobject]@{
        Ok = ([string] $read.Problem -eq ''); Problem = [string] $read.Problem; Counts = $read.Counts
        Total = 0; Files = 0; Policies = @(); Rows = @(); RowsOmitted = 0; Expectations = @(); PathRuleEvents = 0; PathRuleWriteable = 0; PathRuleWriteableKnown = 0
    }
    if (-not $summary.Ok) { return $summary }
    $blocks = @($read.Blocks)
    $summary.Total = $blocks.Count
    $unique = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $groups = @{}
    $policies = @{}
    foreach ($block in $blocks) {
        [void] $unique.Add([string] $block.Relative)
        $folder = Get-CiFolderLabel -RelativePath $block.Relative
        $file = Get-CiFileLabel -RelativePath $block.Relative
        $signer = Get-CiSignerLabel -Activity $block.Activity -Signatures $read.Signatures
        $key = "$($block.Id)|$folder|$file|$signer|$($block.UserWriteable)"
        if (-not $groups.ContainsKey($key)) { $groups[$key] = [pscustomobject]@{ Id = [int] $block.Id; Folder = $folder; File = $file; Signer = $signer; UserWriteable = [string] $block.UserWriteable; Count = 0 } }
        $groups[$key].Count++
        $policy = Get-SafeLabel -Value $block.Policy -MaxLength 50
        if (-not $policies.ContainsKey($policy)) { $policies[$policy] = 0 }
        $policies[$policy]++
    }
    $summary.Files = $unique.Count
    $ordered = @($groups.Values | Sort-Object -Property @{ Expression = 'Count'; Descending = $true }, @{ Expression = 'Id' }, @{ Expression = 'Folder' }, @{ Expression = 'File' })
    $summary.Rows = @($ordered | Select-Object -First $script:CiBlockMaxRows)
    $summary.RowsOmitted = [Math]::Max(0, $ordered.Count - $script:CiBlockMaxRows)
    $summary.Policies = @($policies.Keys | Sort-Object | ForEach-Object { [pscustomobject]@{ Name = [string] $_; Count = [int] $policies[$_] } })

    $expectations = [System.Collections.Generic.List[object]]::new()
    foreach ($expected in $script:CiBlockExpectedFolders) {
        $hits = @($blocks | Where-Object { ([string] $_.Relative).ToLowerInvariant().StartsWith($expected.Prefix, [StringComparison]::Ordinal) })
        $expectations.Add([pscustomobject]@{ Text = "geen 3076 voor $($expected.Text)"; Count = $hits.Count; Files = @($hits | ForEach-Object { $_.Relative } | Sort-Object -Unique).Count })
    }
    $handler = @($blocks | Where-Object { ([string] $_.Relative).ToLowerInvariant().StartsWith($script:CiBlockRunCommandFolder, [StringComparison]::Ordinal) })
    $known = @($handler | Where-Object { $script:CiBlockRunCommandFiles -contains (Split-Path -Leaf ([string] $_.Relative)).ToLowerInvariant() })
    $extra = @($handler | Where-Object { $script:CiBlockRunCommandFiles -notcontains (Split-Path -Leaf ([string] $_.Relative)).ToLowerInvariant() })
    $expectations.Add([pscustomobject]@{ Text = 'geen 3076 voor de zeven bestanden van de Run Command-handler (Packages\Plugins\Microsoft.CPlat.Core.RunCommandHandlerWindows, FilePublisher)'; Count = $known.Count; Files = @($known | ForEach-Object { $_.Relative } | Sort-Object -Unique).Count })
    $expectations.Add([pscustomobject]@{ Text = 'geen 3076 voor een ander bestand in de map van de Run Command-handler (anders heeft de handlerversie extra bestanden die de lijst niet kent)'; Count = $extra.Count; Files = @($extra | ForEach-Object { $_.Relative } | Sort-Object -Unique).Count })
    $summary.Expectations = @($expectations)

    $regexes = @(@($PathPatterns | Where-Object { $_ }) | ForEach-Object { ConvertTo-CiPatternRegex -Pattern $_ })
    foreach ($block in $blocks) {
        $covered = $false
        foreach ($regex in $regexes) { if ([regex]::IsMatch(([string] $block.Relative), $regex, 'IgnoreCase')) { $covered = $true; break } }
        if (-not $covered) { continue }
        $summary.PathRuleEvents++
        if ($block.UserWriteable -eq 'true') { $summary.PathRuleWriteable++ }
        if ($block.UserWriteable -ne '-') { $summary.PathRuleWriteableKnown++ }
    }
    return $summary
}

# De regels van de sectie voor een test-VM (zonder kop): de aantallen, de verwachting naast de meting, de tabel en wat dit wel en niet zegt. Een samenvatting die niet te maken was, staat als NIET gelezen.
function Get-CiBlockSectionLine {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Summary
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $Summary) {
        $lines.Add('- NIET gelezen: het bewijs van de auditronde (de gebeurtenissen 3076, 3077 en 3089) is er niet voor deze test-VM.')
        return @($lines)
    }
    if (-not $Summary.Ok) {
        $lines.Add("- NIET gelezen: $($Summary.Problem).")
        return @($lines)
    }
    $counts = $Summary.Counts
    $lines.Add("- Gebeurtenissen in het bewijs (alleen lezen; het bewijs wordt voor de aanvalstest gelezen): 3076 (auditmodus): $($counts['3076']), 3077 (gehandhaafd): $($counts['3077']), samen $($Summary.Total) voor $($Summary.Files) verschillende bestanden; 3089 (handtekeningen, voor de ondertekenaar): $($counts['3089']).")
    if (@($Summary.Policies).Count -gt 0) {
        $lines.Add("- Beleid dat de gebeurtenissen schreef (PolicyName): $(@($Summary.Policies | ForEach-Object { "$($_.Name) ($($_.Count))" }) -join ', ').")
    }
    $lines.Add('- De verwachting van de eigenaar van de payload voor de toegestane lijst v2 (#131, image/policy/appcontrol/README.md, De auditronde met deze lijst) naast de meting. Ze geldt alleen voor een image met die lijst: op een oudere versie zijn deze gebeurtenissen juist verwacht, en de pipeline kan de versie van de lijst niet uit de gebeurtenissen halen.')
    $lines.Add('')
    $lines.Add('| Verwachting | Gemeten | Uitkomst |')
    $lines.Add('|---|---|---|')
    foreach ($row in @($Summary.Expectations)) {
        $word = $(if ($row.Count -eq 0) { 'klopt' } else { 'AFWIJKING' })
        $lines.Add("| $(ConvertTo-RoundCell $row.Text 150) | $($row.Count) gebeurtenissen, $($row.Files) bestanden | $word |")
    }
    $pathText = $(if ($Summary.PathRuleEvents -eq 0) { 'geen 3076 voor een bestand dat een pad-regel dekt: niets te beoordelen' } else { "$($Summary.PathRuleEvents) gebeurtenissen voor bestanden die een pad-regel dekt, daarvan $($Summary.PathRuleWriteable) met UserWriteable true ($($Summary.PathRuleWriteableKnown) met een bekende waarde)" })
    $pathWord = $(if ($Summary.PathRuleEvents -eq 0) { '-' } elseif ($Summary.PathRuleWriteable -gt 0) { 'AFWIJKING: een pad-regel geldt gehandhaafd niet voor een bestand dat een gebruiker kan schrijven' } else { 'klopt' })
    $lines.Add("| bij de 3076 voor bestanden die een pad-regel van platform-signers.json dekt is UserWriteable false | $(ConvertTo-RoundCell $pathText 150) | $pathWord |")
    $lines.Add('')
    if ($Summary.Total -eq 0) {
        $lines.Add('- Geen gebeurtenis 3076 of 3077 in het bewijs: de lijst blokkeerde (in audit) niets, of het beleid was niet actief.')
        return @($lines)
    }
    $lines.Add('| ID | Map (eerste twee delen) | Bestand | Ondertekenaar | UserWriteable | Aantal |')
    $lines.Add('|---|---|---|---|---|---|')
    foreach ($row in @($Summary.Rows)) {
        $lines.Add("| $($row.Id) | $(ConvertTo-RoundCell $row.Folder 80) | $(ConvertTo-RoundCell $row.File 70) | $(ConvertTo-RoundCell $row.Signer 40) | $($row.UserWriteable) | $($row.Count) |")
    }
    if ($Summary.RowsOmitted -gt 0) { $lines.Add("- Nog $($Summary.RowsOmitted) rijen niet getoond (de tabel toont de $($script:CiBlockMaxRows) met het hoogste aantal).") }
    $lines.Add('- UserWriteable is het veld van de gebeurtenis (true: een gebruiker kan op die plek schrijven); een - betekent dat de gebeurtenis het veld niet had. Een pad-regel van App Control geldt alleen als alleen beheerders er kunnen schrijven (zie de ACL-meting hieronder). Een ondertekenaar komt uit de gebeurtenis 3089 met dezelfde Correlation ActivityID: zonder die gebeurtenis staat er onbekend (geen 3089).')
    return @($lines)
}
