Set-StrictMode -Version Latest

# Wat de toegestane lijst in de auditronde nog blokkeert: de gebeurtenissen 3076 (auditmodus) en 3077 (gehandhaafd) van Microsoft-Windows-CodeIntegrity/Operational, uit het bewijs van de auditronde
# (Receive-VmEvidence haalt het XML-bestand van runcommand\Export-CodeIntegrityEvents.ps1 in stukken met controlesom op; het staat alleen in de werkmap van de run). Aanleiding: de toegestane lijst v2 (#131)
# dekt de Azure-platformonderdelen met pad-regels (de gastagent, SecAgent, de Entra-extensie) en een FilePublisher (de Run Command-handler). Een auditronde moet laten zien of er dan nog 3076 voor die
# onderdelen is. Per gebeurtenis meldt de sectie alleen de map (de eerste twee delen van het pad, zonder het volume; onder Users alleen Users), de bestandsnaam, de ondertekenaar in het kort (uit de
# gebeurtenis 3089 met dezelfde Correlation ActivityID) en UserWriteable, en daarnaast het totaal en het aantal per gebeurtenis-ID. Alles wordt tot letters, cijfers en gewone leestekens teruggebracht: het
# zijn gegevens van een VM in het subscription. De sectie beoordeelt niets en laat de test nooit mislukken; de verwachting van de eigenaar van de payload staat naast de meting.
# Onder Packages\Plugins is de eerste-twee-delen-regel te grof (alle plugins zouden 'Packages\Plugins' heten): daar toont de map de pluginmap (het derde deel, zonder versie), want welke plugin blokkeert, is de vraag.
# Een TWEEDE lezing na de aanvalstest (Invoke-CiAfterRead) toont alleen wat NIEUW is ten opzichte van de eerste lezing en onder Program Files, Program Files (x86), ProgramData of Windows\Installer staat: of de basis
# van Windows (DefaultWindows) Edge dekt, kan het bewijs van voor de aanvalstest niet laten zien (Edge start pas in de aanvalstest).
# NIET gemeten: een auditronde met deze lijst op een echte VM; of de gebeurtenissen in het bewijs van na het opstarten ook de aanvalstest bevatten (het bewijs wordt voor de aanvalstest gelezen); de duur van de tweede lezing.

$script:CiBlockMaxRows = 40
$script:CiBlockPartChars = 45
$script:CiBlockSignerChars = 30
# De tweede lezing: de voorvoegsels van het pad zonder volume (kleine letters) waaronder een nieuwe gebeurtenis meetelt (programma's buiten Windows; de profielmappen en Windows\Temp zijn van de aanvallen), de mappen van
# Edge waarvoor de vraag 'dekt DefaultWindows Edge?' geldt, en het aantal minuten dat er minstens nog moet zijn om te beginnen (een export, het lezen van het logboek en een of twee stukken).
$script:CiAfterPathPrefixes = @('program files\', 'program files (x86)\', 'programdata\', 'windows\installer\')
$script:CiEdgePrefixes = @('program files (x86)\microsoft\edge\application\', 'program files\microsoft\edge\application\')
$script:CiAfterMinimumMinutes = 8

# De verwachting van de eigenaar van de payload (image/policy/appcontrol/README.md, 'De auditronde met deze lijst'; platform-signers.json): geen gebeurtenis meer voor deze onderdelen. Prefix is het pad
# zonder volume en zonder hoofdletters. De zeven bestanden van de Run Command-handler: vier met de uitgever Microsoft Corporation (CA Microsoft Code Signing PCA 2024) en drie bibliotheken met de CA
# Azure RSA Public Services Code Signing PCA. De originele Run Command-extensie (Microsoft.CPlat.Core.RunCommandWindows) is de plugin die de test-VM zelf gebruikt (az vm run-command invoke): in run 51945388371
# stonden drie ongetekende bestanden onder 'Packages\Plugins' (RunCommandExtension.exe, ExtensionEventLogger.dll, Newtonsoft.Json.dll) en de vermoede plugin is deze; de eigenaar van de payload voegt er een pad-regel voor toe.
$script:CiBlockExpectedFolders = @(
    [pscustomobject]@{ Text = 'WindowsAzure\GuestAgent_* (de gastagent, pad-regel)'; Prefix = 'windowsazure\guestagent_' }
    [pscustomobject]@{ Text = 'WindowsAzure\SecAgent (pad-regel)'; Prefix = 'windowsazure\secagent\' }
    [pscustomobject]@{ Text = 'Packages\Plugins\Microsoft.Azure.ActiveDirectory.AADLoginForWindows (de Entra-extensie, pad-regel)'; Prefix = 'packages\plugins\microsoft.azure.activedirectory.aadloginforwindows\' }
    [pscustomobject]@{ Text = 'Microsoft.CPlat.Core.RunCommandWindows (de originele Run Command-extensie van onze test-VM, pad-regel)'; Prefix = 'packages\plugins\microsoft.cplat.core.runcommandwindows\' }
    [pscustomobject]@{ Text = 'Windows\Installer\MSI*.tmp (de aangepaste acties van de MSI''s van de AVD-agent, pad-regels)'; Prefix = 'windows\installer\msi' }
)
$script:CiBlockRunCommandFolder = 'packages\plugins\microsoft.cplat.core.runcommandhandlerwindows\'
$script:CiBlockRunCommandFiles = @('runcommandhandler.exe', 'runcommandhandler.common.dll', 'utils.dll', 'extensioneventlogger.dll', 'microsoft.azure.storage.blob.dll', 'microsoft.azure.storage.common.dll', 'newtonsoft.json.dll')
# De pluginmappen waarvoor de lijst een eigen regel heeft (kleine letters); een bestand in een andere pluginmap onder Packages\Plugins is een afwijking.
$script:CiBlockKnownPlugins = @('microsoft.azure.activedirectory.aadloginforwindows', 'microsoft.cplat.core.runcommandhandlerwindows', 'microsoft.cplat.core.runcommandwindows')
$script:CiBlockMaxPluginRows = 10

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
# Onder Packages\Plugins het derde deel erbij (de pluginmap; geen versienummer en geen verdere delen; alleen letters, cijfers, punt, streepje en underscore, hoogstens 60 tekens, anders (niet getoond)).
# Depth is het aantal delen (standaard twee; de tabel na de aanvalstest gebruikt drie).
function Get-CiFolderLabel {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $RelativePath,

        [int] $Depth = 2
    )

    $parts = @(([string] $RelativePath) -split '\\' | Where-Object { $_ -ne '' })
    if ($parts.Count -le 1) { return '(wortel)' }
    if ($parts[0] -ieq 'Users') { return 'Users' }
    if ($Depth -eq 2 -and $parts.Count -ge 4 -and $parts[0] -ieq 'Packages' -and $parts[1] -ieq 'Plugins') {
        $plugin = [string] $parts[2]
        $label = $(if ($plugin -match '^[A-Za-z0-9._-]{1,60}$' -and -not (Test-TextContainsGuid -Text $plugin)) { $plugin } else { '(niet getoond)' })
        return "Packages\Plugins\$label"
    }
    $folders = @($parts | Select-Object -First ([Math]::Min($Depth, $parts.Count - 1)))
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

# Is het bestand het compacte bewijs van Read-CodeIntegrityBlocks.ps1 (de lezing in Constrained Language Mode)? De eerste tekens zijn RISE-CI-COMPACT/.
function Test-CiCompactFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    try {
        $stream = [System.IO.File]::OpenRead($Path)
        try {
            $buffer = [byte[]]::new(16)
            $count = $stream.Read($buffer, 0, $buffer.Length)
            return ([System.Text.Encoding]::ASCII.GetString($buffer, 0, $count) -ceq 'RISE-CI-COMPACT/')
        }
        finally {
            $stream.Dispose()
        }
    }
    catch {
        return $false
    }
}

# Het compacte bewijs (Read-CodeIntegrityBlocks.ps1): records achter elkaar met < ertussen, de velden met | en een spatie als >. Een record M heeft het hoogste recordnummer van alles wat de VM las en het aantal
# gebeurtenissen 3089, een record E een bestand met zijn aantal gebeurtenissen (ID, hoogste recordnummer, ActivityID, UserWriteable, beleid, aantal, pad) en een record S de eerste uitgever met een handtekening
# bij een ActivityID (leeg: ongetekend). Geeft hetzelfde als Read-CiBlockEvent: elk bestand telt zoveel keer als zijn aantal. Gooit niet.
function Read-CiBlockCompact {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $EventsFile
    )

    $result = [pscustomobject]@{ Blocks = [System.Collections.Generic.List[object]]::new(); Signatures = @{}; Counts = @{ '3076' = 0; '3077' = 0; '3089' = 0 }; MaxRecordId = [long] 0; Problem = '' }
    try {
        $text = [System.IO.File]::ReadAllText($EventsFile, [System.Text.Encoding]::ASCII)
        $records = @($text.Trim() -split '<')
        if ($records.Count -lt 2 -or $records[0] -cne 'RISE-CI-COMPACT/1') {
            $result.Problem = 'het bestand met de gebeurtenissen heeft het compacte formaat (RISE-CI-COMPACT/1) niet'
            return $result
        }
        foreach ($record in @($records | Select-Object -Skip 1)) {
            $fields = @(([string] $record) -split '\|')
            if ($fields.Count -lt 2) { continue }
            if ($fields[0] -ceq 'M' -and $fields.Count -ge 3) {
                $result.MaxRecordId = [long] $fields[1]
                $result.Counts['3089'] = [int] $fields[2]
            }
            elseif ($fields[0] -ceq 'S' -and $fields.Count -ge 3) {
                $activity = $fields[1].ToLowerInvariant()
                if (-not $result.Signatures.ContainsKey($activity)) { $result.Signatures[$activity] = [System.Collections.Generic.List[string]]::new() }
                $result.Signatures[$activity].Add($fields[2].Replace('>', ' '))
            }
            elseif ($fields[0] -ceq 'E' -and $fields.Count -ge 8) {
                $id = [int] $fields[1]
                if ($id -notin 3076, 3077) { continue }
                $writeable = $fields[4]
                $writeableWord = '-'
                if ($writeable -match '^(?i:true|1)$') { $writeableWord = 'true' }
                elseif ($writeable -match '^(?i:false|0)$') { $writeableWord = 'false' }
                $number = [int] $fields[6]
                $relative = ConvertTo-CiRelativePath -Path (($fields[7..($fields.Count - 1)] -join '|').Replace('>', ' '))
                for ($index = 0; $index -lt $number; $index++) {
                    $result.Blocks.Add([pscustomobject]@{ Id = $id; Activity = $fields[3].ToLowerInvariant(); RecordId = [long] $fields[2]; Relative = $relative; UserWriteable = $writeableWord; Policy = $fields[5].Replace('>', ' ') })
                }
                $result.Counts[[string] $id] = [int] $result.Counts[[string] $id] + $number
            }
        }
    }
    catch {
        $result.Problem = "het bestand met de gebeurtenissen is niet te lezen: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 200)"
    }
    return $result
}

# De gebeurtenissen 3076, 3077 en 3089 uit het bestand (XML-fragmenten achter elkaar, of onder een wortelelement). Geeft Blocks (3076 en 3077: Id, Activity, RecordId, Relative, UserWriteable, Policy), Signatures (per
# Correlation ActivityID de uitgevers uit de gebeurtenissen 3089, ongetekend: Unknown), de aantallen per ID, MaxRecordId (het hoogste recordnummer van alle drie; 0 zonder gebeurtenissen of zonder nummers) en Problem
# (leeg als het bestand te lezen was). Gooit niet. Het compacte bewijs van een lezing in Constrained Language Mode (Test-CiCompactFile) leest Read-CiBlockCompact.
function Read-CiBlockEvent {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $EventsFile
    )

    $result = [pscustomobject]@{ Blocks = [System.Collections.Generic.List[object]]::new(); Signatures = @{}; Counts = @{ '3076' = 0; '3077' = 0; '3089' = 0 }; MaxRecordId = [long] 0; Problem = '' }
    if (-not (Test-Path -LiteralPath $EventsFile -PathType Leaf)) {
        $result.Problem = 'het bestand met de gebeurtenissen bestaat niet'
        return $result
    }
    if (Test-CiCompactFile -Path $EventsFile) {
        return (Read-CiBlockCompact -EventsFile $EventsFile)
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
                        $recordId = [long] 0
                        $recordNode = $root.SelectSingleNode("*[local-name()='System']/*[local-name()='EventRecordID']")
                        if ($null -ne $recordNode) { [void] [long]::TryParse($recordNode.InnerText.Trim(), [ref] $recordId) }
                        if ($recordId -gt $result.MaxRecordId) { $result.MaxRecordId = $recordId }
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
                        $result.Blocks.Add([pscustomobject]@{ Id = $id; Activity = $activity; RecordId = $recordId; Relative = (ConvertTo-CiRelativePath -Path $path); UserWriteable = $writeableWord; Policy = $policy })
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
        [string[]] $PathPatterns = @(),

        # Het gebeurtenis-ID dat in de verwachtingen staat: 3076 (de auditronde: de lijst blokkeert in audit) of 3077 (een gehandhaafde bouw: de lijst blokkeert echt). De teller telt beide.
        [ValidateSet('3076', '3077')]
        [string] $EventLabel = '3076'
    )

    # Een leeg pad is een bewijs zonder gebeurtenissen (de VM had er geen): de aantallen zijn dan nul en de verwachting klopt.
    $read = $(if ($EventsFile) { Read-CiBlockEvent -EventsFile $EventsFile } else { [pscustomobject]@{ Blocks = [System.Collections.Generic.List[object]]::new(); Signatures = @{}; Counts = @{ '3076' = 0; '3077' = 0; '3089' = 0 }; MaxRecordId = [long] 0; Problem = '' } })
    $summary = [pscustomobject]@{
        Ok = ([string] $read.Problem -eq ''); Problem = [string] $read.Problem; Counts = $read.Counts; MaxRecordId = [long] $read.MaxRecordId; EventLabel = $EventLabel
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
        $expectations.Add([pscustomobject]@{ Text = "geen $EventLabel voor $($expected.Text)"; Count = $hits.Count; Files = @($hits | ForEach-Object { $_.Relative } | Sort-Object -Unique).Count })
    }
    $handler = @($blocks | Where-Object { ([string] $_.Relative).ToLowerInvariant().StartsWith($script:CiBlockRunCommandFolder, [StringComparison]::Ordinal) })
    $known = @($handler | Where-Object { $script:CiBlockRunCommandFiles -contains (Split-Path -Leaf ([string] $_.Relative)).ToLowerInvariant() })
    $extra = @($handler | Where-Object { $script:CiBlockRunCommandFiles -notcontains (Split-Path -Leaf ([string] $_.Relative)).ToLowerInvariant() })
    $expectations.Add([pscustomobject]@{ Text = "geen $EventLabel voor de zeven bestanden van de Run Command-handler (Packages\Plugins\Microsoft.CPlat.Core.RunCommandHandlerWindows, FilePublisher)"; Count = $known.Count; Files = @($known | ForEach-Object { $_.Relative } | Sort-Object -Unique).Count })
    $expectations.Add([pscustomobject]@{ Text = "geen $EventLabel voor een ander bestand in de map van de Run Command-handler (anders heeft de handlerversie extra bestanden die de lijst niet kent)"; Count = $extra.Count; Files = @($extra | ForEach-Object { $_.Relative } | Sort-Object -Unique).Count })
    # Een bestand in een ANDERE pluginmap onder Packages\Plugins dan de drie die de lijst dekt is een afwijking, met zijn pluginmap erbij (de eerste tien; de rest als een regel).
    $otherPlugins = @{}
    foreach ($block in $blocks) {
        $lower = ([string] $block.Relative).ToLowerInvariant()
        if (-not $lower.StartsWith('packages\plugins\', [StringComparison]::Ordinal)) { continue }
        $pluginPart = @($lower -split '\\')[2]
        if ($script:CiBlockKnownPlugins -contains $pluginPart) { continue }
        $folder = Get-CiFolderLabel -RelativePath $block.Relative
        $file = Get-CiFileLabel -RelativePath $block.Relative
        $key = "$folder|$file"
        if (-not $otherPlugins.ContainsKey($key)) { $otherPlugins[$key] = [pscustomobject]@{ Folder = $folder; File = $file; Count = 0; Paths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase) } }
        $otherPlugins[$key].Count++
        [void] $otherPlugins[$key].Paths.Add([string] $block.Relative)
    }
    if ($otherPlugins.Count -eq 0) {
        $expectations.Add([pscustomobject]@{ Text = "geen $EventLabel voor een bestand in een andere pluginmap onder Packages\Plugins (een andere plugin dan de drie die de lijst kent)"; Count = 0; Files = 0 })
    }
    else {
        $orderedPlugins = @($otherPlugins.Values | Sort-Object -Property @{ Expression = 'Count'; Descending = $true }, @{ Expression = 'Folder' }, @{ Expression = 'File' })
        foreach ($item in @($orderedPlugins | Select-Object -First $script:CiBlockMaxPluginRows)) {
            $expectations.Add([pscustomobject]@{ Text = "geen $EventLabel voor $($item.File) in $($item.Folder) (een andere plugin dan die de lijst kent)"; Count = $item.Count; Files = $item.Paths.Count })
        }
        $rest = @($orderedPlugins | Select-Object -Skip $script:CiBlockMaxPluginRows)
        if ($rest.Count -gt 0) {
            $restFiles = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($item in $rest) { foreach ($path in $item.Paths) { [void] $restFiles.Add($path) } }
            $expectations.Add([pscustomobject]@{ Text = "geen $EventLabel voor nog $($rest.Count) andere bestanden in een andere pluginmap onder Packages\Plugins"; Count = [int] ($rest | Measure-Object -Property Count -Sum).Sum; Files = $restFiles.Count })
        }
    }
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
    $enforcedRun = ([string] (Get-OptionalProperty -InputObject $Summary -Name 'EventLabel' -Default '3076') -ceq '3077')
    $label = $(if ($enforcedRun) { '3077' } else { '3076' })
    $counts = $Summary.Counts
    $lines.Add("- Gebeurtenissen in het bewijs (alleen lezen; het bewijs wordt voor de aanvalstest gelezen): 3076 (auditmodus): $($counts['3076']), 3077 (gehandhaafd): $($counts['3077']), samen $($Summary.Total) voor $($Summary.Files) verschillende bestanden; 3089 (handtekeningen, voor de ondertekenaar): $($counts['3089']).")
    if (@($Summary.Policies).Count -gt 0) {
        $lines.Add("- Beleid dat de gebeurtenissen schreef (PolicyName): $(@($Summary.Policies | ForEach-Object { "$($_.Name) ($($_.Count))" }) -join ', ').")
    }
    if ($enforcedRun) {
        $lines.Add('- GEHANDHAAFDE BOUW: de verwachting van de eigenaar van de payload voor de toegestane lijst v2 (#131, image/policy/appcontrol/README.md) is hier een VOORWAARDE van het oordeel: een 3077 voor een van deze platformonderdelen maakt de test van deze VM mislukt (de lijst blokkeert dan een onderdeel van het platform). Wat hieronder AFWIJKING zegt, is dus een fout; de tabel daaronder (3077 per map, bestand, ondertekenaar en UserWriteable) is de invoer voor platform-signers.json.')
    }
    else {
        $lines.Add('- De verwachting van de eigenaar van de payload voor de toegestane lijst v2 (#131, image/policy/appcontrol/README.md, De auditronde met deze lijst) naast de meting. Ze geldt alleen voor een image met die lijst: op een oudere versie zijn deze gebeurtenissen juist verwacht, en de pipeline kan de versie van de lijst niet uit de gebeurtenissen halen.')
    }
    $lines.Add('')
    $lines.Add('| Verwachting | Gemeten | Uitkomst |')
    $lines.Add('|---|---|---|')
    foreach ($row in @($Summary.Expectations)) {
        $word = $(if ($row.Count -eq 0) { 'klopt' } else { 'AFWIJKING' })
        $lines.Add("| $(ConvertTo-RoundCell $row.Text 150) | $($row.Count) gebeurtenissen, $($row.Files) bestanden | $word |")
    }
    $pathText = $(if ($Summary.PathRuleEvents -eq 0) { "geen $label voor een bestand dat een pad-regel dekt: niets te beoordelen" } else { "$($Summary.PathRuleEvents) gebeurtenissen voor bestanden die een pad-regel dekt, daarvan $($Summary.PathRuleWriteable) met UserWriteable true ($($Summary.PathRuleWriteableKnown) met een bekende waarde)" })
    $pathWord = $(if ($Summary.PathRuleEvents -eq 0) { '-' } elseif ($Summary.PathRuleWriteable -gt 0) { 'AFWIJKING: een pad-regel geldt gehandhaafd niet voor een bestand dat een gebruiker kan schrijven' } else { 'klopt' })
    $lines.Add("| bij de $label voor bestanden die een pad-regel van platform-signers.json dekt is UserWriteable false | $(ConvertTo-RoundCell $pathText 150) | $pathWord |")
    $lines.Add('')
    if ($Summary.Total -eq 0) {
        $lines.Add($(if ($enforcedRun) { '- Geen gebeurtenis 3076 of 3077 in het bewijs: de gehandhaafde lijst blokkeerde tot nu toe niets (of het logboek had niets van deze ID''s). Dat het beleid actief is, bewijzen de probe en de kanarie van het image, niet dit bewijs.' } else { '- Geen gebeurtenis 3076 of 3077 in het bewijs: de lijst blokkeerde (in audit) niets, of het beleid was niet actief.' }))
        return @($lines)
    }
    $lines.Add('| ID | Map (eerste twee delen; onder Packages\Plugins de pluginmap) | Bestand | Ondertekenaar | UserWriteable | Aantal |')
    $lines.Add('|---|---|---|---|---|---|')
    foreach ($row in @($Summary.Rows)) {
        $lines.Add("| $($row.Id) | $(ConvertTo-RoundCell $row.Folder 80) | $(ConvertTo-RoundCell $row.File 70) | $(ConvertTo-RoundCell $row.Signer 40) | $($row.UserWriteable) | $($row.Count) |")
    }
    if ($Summary.RowsOmitted -gt 0) { $lines.Add("- Nog $($Summary.RowsOmitted) rijen niet getoond (de tabel toont de $($script:CiBlockMaxRows) met het hoogste aantal).") }
    $lines.Add('- UserWriteable is het veld van de gebeurtenis (true: een gebruiker kan op die plek schrijven); een - betekent dat de gebeurtenis het veld niet had. Een pad-regel van App Control geldt alleen als alleen beheerders er kunnen schrijven (zie de ACL-meting hieronder). Een ondertekenaar komt uit de gebeurtenis 3089 met dezelfde Correlation ActivityID: zonder die gebeurtenis staat er onbekend (geen 3089).')
    return @($lines)
}

# De fouten voor het oordeel van een GEHANDHAAFDE bouw (Get-TestVmVerdict): elke verwachting voor een platformonderdeel waar toch een gebeurtenis voor is (een 3077 voor een bestand van het platform: de gehandhaafde lijst blokkeert
# dan het platform), een pad-regel die gehandhaafd niet geldt (UserWriteable true) en een bewijs dat niet gelezen is (dan is niet vastgesteld dat er geen 3077 is). Leeg als alles klopt. Gooit niet.
function Get-CiBlockProblem {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Summary
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $Summary) {
        $problems.Add('Het bewijs van de gebeurtenissen 3076, 3077 en 3089 is niet gelezen: dat de gehandhaafde lijst geen onderdeel van het platform blokkeert, is niet vastgesteld.')
        return @($problems)
    }
    if (-not $Summary.Ok) {
        $problems.Add("Het bewijs van de gebeurtenissen 3076, 3077 en 3089 is niet te lezen ($($Summary.Problem)): dat de gehandhaafde lijst geen onderdeel van het platform blokkeert, is niet vastgesteld.")
        return @($problems)
    }
    $bad = @(@($Summary.Expectations) | Where-Object { $_.Count -gt 0 })
    if ($bad.Count -gt 0) {
        $items = @($bad | Select-Object -First 4 | ForEach-Object { "$(([string] $_.Text) -replace '^geen 30[0-9]{2} voor ', '') ($($_.Count) gebeurtenissen, $($_.Files) bestanden)" })
        $more = $(if ($bad.Count -gt 4) { "; en nog $($bad.Count - 4) andere" } else { '' })
        $problems.Add("De gehandhaafde lijst blokkeert onderdelen van het platform (gebeurtenis 3077): $($items -join '; ')$more. De sectie 'Platformonderdelen onder de toegestane lijst' toont ze per map, bestand en ondertekenaar: dat is de invoer voor platform-signers.json.")
    }
    if ($Summary.PathRuleWriteable -gt 0) {
        $problems.Add("Voor $($Summary.PathRuleWriteable) gebeurtenissen van bestanden die een pad-regel van platform-signers.json dekt is UserWriteable true: een pad-regel geldt gehandhaafd niet voor een plek waar een gebruiker kan schrijven.")
    }
    return @($problems)
}

# De samenvatting van de tweede lezing (na de aanvalstest): alleen de gebeurtenissen 3076 en 3077 die NIEUW zijn (een recordnummer boven AfterRecordId, het hoogste van de eerste lezing) en waarvan het pad onder
# een van de voorvoegsels van CiAfterPathPrefixes valt. De VM past dat filter al toe; de pipeline doet het nog eens (Dropped telt wat buiten het filter viel: normaal 0). Rows: per ID, map (de eerste drie delen),
# bestand, ondertekenaar en UserWriteable het aantal, het meeste eerst (hoogstens CiBlockMaxRows). De Edge-velden tellen ALLE nieuwe gebeurtenissen onder de mappen van Edge, ook die niet in de getoonde rijen
# staan. Gooit niet: Ok is onwaar als het bestand niet te lezen was (Problem zegt waarom).
function Get-CiAfterSummary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $EventsFile,

        [long] $AfterRecordId = 0
    )

    $read = $(if ($EventsFile) { Read-CiBlockEvent -EventsFile $EventsFile } else { [pscustomobject]@{ Blocks = [System.Collections.Generic.List[object]]::new(); Signatures = @{}; Counts = @{ '3076' = 0; '3077' = 0; '3089' = 0 }; MaxRecordId = [long] 0; Problem = '' } })
    $summary = [pscustomobject]@{
        Ok = ([string] $read.Problem -eq ''); Problem = [string] $read.Problem; AfterRecordId = $AfterRecordId; Counts = @{ '3076' = 0; '3077' = 0 }
        Total = 0; Files = 0; Rows = @(); RowsOmitted = 0; Dropped = 0; EdgeEvents = 0; EdgeFiles = 0; MsedgeEvents = 0
    }
    if (-not $summary.Ok) { return $summary }
    $unique = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $edgeFiles = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $groups = @{}
    foreach ($block in @($read.Blocks)) {
        $lower = ([string] $block.Relative).ToLowerInvariant()
        $inScope = $false
        foreach ($prefix in $script:CiAfterPathPrefixes) {
            if ($lower.StartsWith($prefix, [StringComparison]::Ordinal)) { $inScope = $true; break }
        }
        if (-not $inScope -or [long] $block.RecordId -le $AfterRecordId) {
            $summary.Dropped++
            continue
        }
        $summary.Total++
        $summary.Counts[[string] $block.Id]++
        [void] $unique.Add([string] $block.Relative)
        foreach ($edge in $script:CiEdgePrefixes) {
            if ($lower.StartsWith($edge, [StringComparison]::Ordinal)) {
                $summary.EdgeEvents++
                [void] $edgeFiles.Add([string] $block.Relative)
                if ((Split-Path -Leaf $lower) -eq 'msedge.exe') { $summary.MsedgeEvents++ }
                break
            }
        }
        $folder = Get-CiFolderLabel -RelativePath $block.Relative -Depth 3
        $file = Get-CiFileLabel -RelativePath $block.Relative
        $signer = Get-CiSignerLabel -Activity $block.Activity -Signatures $read.Signatures
        $key = "$($block.Id)|$folder|$file|$signer|$($block.UserWriteable)"
        if (-not $groups.ContainsKey($key)) { $groups[$key] = [pscustomobject]@{ Id = [int] $block.Id; Folder = $folder; File = $file; Signer = $signer; UserWriteable = [string] $block.UserWriteable; Count = 0 } }
        $groups[$key].Count++
    }
    $summary.Files = $unique.Count
    $summary.EdgeFiles = $edgeFiles.Count
    $ordered = @($groups.Values | Sort-Object -Property @{ Expression = 'Count'; Descending = $true }, @{ Expression = 'Id' }, @{ Expression = 'Folder' }, @{ Expression = 'File' })
    $summary.Rows = @($ordered | Select-Object -First $script:CiBlockMaxRows)
    $summary.RowsOmitted = [Math]::Max(0, $ordered.Count - $script:CiBlockMaxRows)
    return $summary
}

# Het antwoord op de vraag 'dekt de basis van Windows (DefaultWindows) Edge?' uit de tweede lezing en de uitkomst van ctl-edge (de positieve controle van de aanvalstest: msedge.exe --version; allowed, blocked, absent,
# error of leeg als de aanvalstest er niets over zei). Geen gebeurtenis voor Edge is alleen een antwoord als Edge ook startte; wat gemeten is en wat afgeleid, staat erbij.
function Get-CiEdgeAnswerText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Summary,

        [AllowNull()]
        [string] $EdgeOutcome = '',

        # Een gehandhaafde bouw: een gebeurtenis voor Edge is een 3077 (de lijst blokkeerde het bestand echt) en geen 3076 (audit: de lijst zou blokkeren).
        [switch] $Enforced
    )

    $folder = 'Program Files (x86)\Microsoft\Edge\Application'
    $id = $(if ($Enforced) { '3077' } else { '3076' })
    if ($Summary.EdgeEvents -gt 0) {
        $basis = $(if ($Enforced) { "een 3077 zegt dat de gehandhaafde lijst het bestand blokkeerde" } else { "een 3076 zegt dat het bestand volgens de lijst niet is toegestaan; in audit wordt het toch uitgevoerd" })
        return "NEE, niet helemaal: de lezing heeft $($Summary.EdgeEvents) gebeurtenissen voor $($Summary.EdgeFiles) bestanden onder $folder (msedge.exe zelf: $($Summary.MsedgeEvents) gebeurtenissen; alle nieuwe gebeurtenissen zijn geteld, ook als de rij hierboven niet getoond is). De lijst staat Edge dus niet (helemaal) toe [AFGELEID: $basis]."
    }
    switch ([string] $EdgeOutcome) {
        'allowed' { return "geen gebeurtenis voor msedge.exe of een ander bestand onder $folder, en Edge startte (ctl-edge, msedge.exe --version: allowed): de basis van Windows dekt msedge.exe [AFGELEID: geen $id voor een programma dat startte]. Alleen dat ene programma is gestart: de hulpprocessen en een echte browsersessie niet (NIET gemeten)." }
        'absent' { return 'NIET te zeggen: Edge startte in deze ronde niet (ctl-edge: absent; het testprofiel noemt Edge niet, of msedge.exe ontbreekt). Zet postBuild.platformApps op edge.' }
        '' { return 'NIET te zeggen: de aanvalstest gaf geen uitkomst voor ctl-edge, dus is niet bekend of Edge startte.' }
        default { return "NIET te zeggen: ctl-edge gaf $([string] $EdgeOutcome) (Edge startte niet zoals verwacht), dus een lezing zonder gebeurtenis voor Edge zegt niets." }
    }
}

# Een korte zin over de tweede lezing voor de regels van de test-VM.
function Get-CiAfterOutcomeText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $State
    )

    if ($null -eq $State) { return 'niet gelezen.' }
    if ($State.Skipped -or -not $State.Ok) { return "NIET gelezen: $($State.Detail)." }
    $summary = $State.Summary
    return "$($summary.Total) nieuwe gebeurtenissen (3076: $($summary.Counts['3076']), 3077: $($summary.Counts['3077'])) voor $($summary.Files) bestanden buiten Windows; msedge.exe: $($summary.MsedgeEvents) gebeurtenissen, andere bestanden onder Edge\Application: $($summary.EdgeEvents - $summary.MsedgeEvents)."
}

# De regels van de tabel 'Na de aanvalstest (programma's buiten Windows)' voor een test-VM (zonder kop): wat de tweede lezing deed, het totaal, de tabel, het antwoord over Edge en wat niet gemeten is. Een lezing die er
# niet was of niet lukte, staat als NIET gelezen met de reden. EdgeOutcome is de uitkomst van ctl-edge in de aanvalstest.
function Get-CiAfterSectionLine {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $State,

        [AllowNull()]
        [string] $EdgeOutcome = ''
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $State) {
        $lines.Add('- NIET gelezen: de tweede lezing van het bewijs (na de aanvalstest) is er niet voor deze test-VM.')
        return @($lines)
    }
    if ($State.Skipped -or -not $State.Ok) {
        $lines.Add("- NIET gelezen: $($State.Detail).")
        return @($lines)
    }
    $summary = $State.Summary
    $lines.Add("- Tweede lezing van het bewijs (alleen lezen), na de aanvalstest en voor de eindstand: alleen de gebeurtenissen 3076 en 3077 die NIEUW zijn ten opzichte van de eerste lezing (een recordnummer boven $($State.AfterRecordId)) en waarvan het pad onder Program Files, Program Files (x86), ProgramData of Windows\Installer valt; paden in gebruikersprofielen en Windows\Temp zijn van de aanvallen en staan er niet in. De VM vond $($State.Read) nieuwe gebeurtenissen (3076, 3077 en 3089) en bewaarde er $($State.Kept) na het filter op het pad, in $($State.Chunks) stukken; de lezing duurde $($State.Seconds) seconden (klok van de runner).$(if ($State.Truncated) { ' De lezing is ingekort tot wat in de grens past: het einde ontbreekt.' })$(if ($summary.Dropped -gt 0) { " De pipeline liet nog $($summary.Dropped) gebeurtenissen weg die buiten het filter vielen (de VM paste het filter niet helemaal toe)." })")
    $lines.Add("- Totaal: 3076 (auditmodus): $($summary.Counts['3076']), 3077 (gehandhaafd): $($summary.Counts['3077']), samen $($summary.Total) voor $($summary.Files) verschillende bestanden.")
    $lines.Add('')
    if ($summary.Total -eq 0) {
        $lines.Add("- Geen nieuwe gebeurtenis 3076 of 3077 voor programma's buiten Windows na de aanvalstest.")
    }
    else {
        $lines.Add('| ID | Map (eerste drie delen) | Bestand | Ondertekenaar | UserWriteable | Aantal |')
        $lines.Add('|---|---|---|---|---|---|')
        foreach ($row in @($summary.Rows)) {
            $lines.Add("| $($row.Id) | $(ConvertTo-RoundCell $row.Folder 80) | $(ConvertTo-RoundCell $row.File 70) | $(ConvertTo-RoundCell $row.Signer 40) | $($row.UserWriteable) | $($row.Count) |")
        }
        if ($summary.RowsOmitted -gt 0) { $lines.Add("- Nog $($summary.RowsOmitted) rijen niet getoond (de tabel toont de $($script:CiBlockMaxRows) met het hoogste aantal).") }
    }
    $lines.Add('')
    $lines.Add("- Dekt de basis van Windows (DefaultWindows) Edge? $(Get-CiEdgeAnswerText -Summary $summary -EdgeOutcome $EdgeOutcome -Enforced:([bool] (Get-OptionalProperty -InputObject $State -Name 'Enforced' -Default $false)))")
    $deduped = $(if ([string] (Get-OptionalProperty -InputObject $State -Name 'Format' -Default '') -ceq 'compact') { 'De lezing in Constrained Language Mode (het compacte formaat van Read-CodeIntegrityBlocks.ps1) telt elke gebeurtenis: een aantal is het aantal gebeurtenissen per bestand, er vervalt niets als dubbel.' } else { 'Een gebeurtenis die in alle velden gelijk is aan een eerdere, laat de export weg (dubbele groepen): een aantal is het aantal verschillende gebeurtenissen en geen aantal uitvoeringen.' })
    $lines.Add("- $deduped NIET gemeten: de duur van deze lezing buiten de tijd hierboven (een export die het hele logboek leest, plus een Run Command per stuk), en of een nieuw recordnummer altijd na de eerste lezing is geschreven (afgeleid: recordnummers in een logboek lopen op).")
    return @($lines)
}

# De tweede lezing van het bewijs na de aanvalstest en voor de eindstand (Export-CodeIntegrityEvents.ps1 met RiseEvidenceAfterRecordId en RiseEvidencePathPrefixes, in stukken met controlesom opgehaald zoals de eerste lezing).
# Evidence is het resultaat van de eerste lezing (de stap bewijs): haar hoogste recordnummer (Blocks.MaxRecordId) is de grens voor nieuw. Is de eerste lezing er niet, of was ze ingekort (het einde van het logboek ontbreekt
# dan en de grens klopt niet), of is er te weinig tijd over, dan staat Skipped met de reden; er gaat niets naar de VM. Gooit nooit een fout: wat misgaat, staat in Detail.
function Invoke-CiAfterRead {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [AllowNull()]
        [object] $Evidence,

        [Parameter(Mandatory)]
        [string] $OutputFile,

        # De VM draait de tekst van een Run Command in Constrained Language Mode (een gehandhaafde toegestane lijst): dan Read-CodeIntegrityBlocks.ps1 (Receive-VmEvidence).
        [switch] $Clm,

        # Een gehandhaafde bouw: de gebeurtenissen zijn 3077 en de tekst van de sectie zegt dat.
        [switch] $Enforced
    )

    $state = [pscustomobject]@{ Attempted = $false; Ok = $false; Skipped = $false; Detail = ''; AfterRecordId = [long] -1; Read = 0; Kept = 0; Chunks = 0; Truncated = $false; Seconds = 0; Summary = $null; Format = ''; Enforced = [bool] $Enforced }
    try {
        $blocks = Get-OptionalProperty -InputObject $Evidence -Name 'Blocks' -Default $null
        if ($null -eq $blocks -or (Get-OptionalProperty -InputObject $blocks -Name 'Ok' -Default $false) -ne $true) {
            $state.Skipped = $true
            $state.Detail = 'de eerste lezing van het bewijs is er niet (of was niet te lezen): zonder haar is niet vast te stellen wat nieuw is'
            return $state
        }
        if ((Get-OptionalProperty -InputObject $Evidence -Name 'Truncated' -Default $false) -eq $true) {
            $state.Skipped = $true
            $state.Detail = 'de eerste lezing van het bewijs was ingekort (het einde van het logboek ontbreekt daarin): het recordnummer waarboven nieuw begint, is dan niet vast te stellen'
            return $state
        }
        $remaining = Get-RunRemainingMinutes -Clock $Session.Clock
        if ($null -ne $remaining -and $remaining -lt $script:CiAfterMinimumMinutes) {
            $state.Skipped = $true
            $state.Detail = "er zijn nog maar $([int] [math]::Floor([math]::Max(0, $remaining))) minuten over in deze stap en de tweede lezing begint pas bij minstens $($script:CiAfterMinimumMinutes)"
            return $state
        }
        $state.AfterRecordId = [long] (Get-OptionalProperty -InputObject $blocks -Name 'MaxRecordId' -Default 0)
        $state.Attempted = $true
        $started = & $Session.Clock
        $list = (@($script:CiAfterPathPrefixes | ForEach-Object { "'$_'" }) -join ',')
        $prefix = "`$RiseEvidenceAfterRecordId = $($state.AfterRecordId)`n`$RiseEvidencePathPrefixes = @($list)`n`$RiseEvidenceCountSeconds = 0`n"
        $received = Receive-VmEvidence -Session $Session -OutputFile $OutputFile -ScriptPrefix $prefix -Purpose 'na de aanvalstest' -Clm:$Clm
        $state.Read = [int] $received.Header.Read
        $state.Kept = [int] $received.Events
        $state.Chunks = [int] $received.Chunks
        $state.Truncated = [bool] $received.Header.Truncated
        $state.Format = [string] (Get-OptionalProperty -InputObject $received -Name 'Format' -Default 'gzip-base64')
        $summary = Get-CiAfterSummary -EventsFile $(if ($received.File) { [string] $received.File } else { '' }) -AfterRecordId $state.AfterRecordId
        $state.Summary = $summary
        $state.Ok = [bool] $summary.Ok
        if (-not $summary.Ok) { $state.Detail = $summary.Problem }
        $state.Seconds = [int] ((& $Session.Clock) - $started).TotalSeconds
    }
    catch {
        $state.Ok = $false
        $state.Detail = "de tweede lezing van het bewijs is mislukt: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)"
    }
    return $state
}

# Een waarschuwing als de tweede lezing is geprobeerd en niet lukte (een overgeslagen lezing heeft haar reden in de sectie). Leeg als alles goed ging.
function Get-CiAfterWarning {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $State
    )

    if ($null -eq $State -or $State.Skipped -or $State.Ok) { return @() }
    return @("De tweede lezing van het bewijs na de aanvalstest is niet gelukt ($($State.Detail)): wat Edge en andere programma's buiten Windows na de aanvalstest deden, is NIET gemeten.")
}
