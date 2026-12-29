# RiseAppControlPolicy.psm1
# Generators, toets en hulpfuncties voor de App Control-beleidsbestanden van het RISE-examenimage.
# Windows PowerShell 5.1 en PowerShell 7, alleen ASCII. De XML-bewerking is zuiver (System.Xml) en
# werkt overal. Alleen de functies onder 'ConfigCI' roepen de cmdlets van ConfigCI aan, in een
# kindproces van 64-bits Windows PowerShell 5.1.

Set-StrictMode -Version Latest

$script:CiNamespace = 'urn:schemas-microsoft-com:sipolicy'
$script:CiPlatformId = '{2E07F7E4-194C-4D20-B7C9-6F44A6C5A234}'
$script:ModuleDirectory = $PSScriptRoot
$script:ConfigCiAvailable = $null

# Namen van de opties zoals het schema (cipolicy.xsd) ze schrijft. De nummers komen van Learn
# (select-types-of-rules-to-create). Het schema schrijft 'Boot Audit On Failure' met een hoofdletter O.
$script:CiOptionNames = @{
    0  = 'Enabled:UMCI'
    1  = 'Enabled:Boot Menu Protection'
    2  = 'Required:WHQL'
    3  = 'Enabled:Audit Mode'
    4  = 'Disabled:Flight Signing'
    5  = 'Enabled:Inherit Default Policy'
    6  = 'Enabled:Unsigned System Integrity Policy'
    7  = 'Allowed:Debug Policy Augmented'
    8  = 'Required:EV Signers'
    9  = 'Enabled:Advanced Boot Options Menu'
    10 = 'Enabled:Boot Audit On Failure'
    11 = 'Disabled:Script Enforcement'
    12 = 'Required:Enforce Store Applications'
    13 = 'Enabled:Managed Installer'
    14 = 'Enabled:Intelligent Security Graph Authorization'
    15 = 'Enabled:Invalidate EAs on Reboot'
    16 = 'Enabled:Update Policy No Reboot'
    17 = 'Enabled:Allow Supplemental Policies'
    18 = 'Disabled:Runtime FilePath Rule Protection'
    19 = 'Enabled:Dynamic Code Security'
    20 = 'Enabled:Revoked Expired As Unsigned'
}

# Bijlage C van het ontwerp.
$script:AllowBaseOptions = @(0, 4, 6, 10, 12, 16, 17, 19, 20)
$script:DenyBaseOptions = @(0, 4, 6, 19, 20)
$script:SupplementalOptions = @(6)
$script:AuditOption = 3

# De twee objecten van scrrun.dll uit de standaardlijst van Learn (allow-com-object-registration-in-appcontrol-policy).
$script:ScrrunObjects = @(
    [pscustomobject]@{ Name = 'Scripting.FileSystemObject'; Clsid = '{0D43FE01-F093-11CF-8940-00A0C9054228}' }
    [pscustomobject]@{ Name = 'Scripting.Dictionary'; Clsid = '{EE09B103-97E0-11CF-978F-00A02463E06F}' }
)
# Providers zoals Learn ze noemt, in de volgorde van de ASCII-waarden.
$script:ComProviders = @('AllHostIds', 'IE', 'MSI', 'PowerShell', 'VBA', 'WSH')

# De vaste lijst met COM-objecten die een pakket mag vragen (pack.comObjects). De lijst is leeg: een pakket mag geen
# COM-object toestaan. Een object komt hier pas na een besluit en met een bron. Een aanroeper kan een andere lijst
# meegeven met -AllowedComObjects (de tests doen dat); zonder die parameter geldt deze lijst.
$script:AllowedComObjects = @()

# Programma's die een pakket nooit mag toestaan (ontwerp, par. 6), naast de verbodslijst.
$script:ShellAndScriptHostNames = @(
    'cmd.exe', 'powershell.exe', 'pwsh.exe', 'pwsh.dll', 'powershell_ise.exe', 'wscript.exe', 'cscript.exe',
    'mshta.exe', 'msiexec.exe', 'regsvr32.exe', 'rundll32.exe', 'certutil.exe', 'curl.exe', 'ssh.exe', 'mstsc.exe'
)

#region Hulpfuncties

function Get-RiseOptionalProperty {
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

function ConvertTo-RiseGuidText {
    # Geeft een GUID in de schrijfwijze van de beleidsbestanden: {HOOFDLETTERS}.
    param([Parameter(Mandatory)] [string] $Value)
    $parsed = [guid]::Empty
    if (-not [guid]::TryParse($Value.Trim(), [ref] $parsed)) {
        throw "Geen geldige GUID: $Value"
    }
    return $parsed.ToString('B').ToUpperInvariant()
}

function Get-RiseNameGuid {
    # Een vaste GUID uit een naam (SHA-1, versie 5 en variant van RFC 4122). Zo hoeft er geen GUID in de code te staan.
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
    Vaste beleids-ID's: de bouw en de VM komen zonder opzoeken op dezelfde GUID uit. Een auditversie heeft
    hetzelfde ID als de gehandhaafde versie; de opties verschillen.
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

function Get-RiseCiOptionName {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [int] $Number)
    if (-not $script:CiOptionNames.ContainsKey($Number)) { throw "Onbekend optienummer: $Number" }
    return [string] $script:CiOptionNames[$Number]
}

function ConvertTo-RiseCiOptionNumber {
    # Geeft -1 als de naam niet bekend is. De vergelijking is hoofdletterongevoelig:
    # Learn schrijft 'Boot Audit on Failure', het schema 'Boot Audit On Failure'.
    param([Parameter(Mandatory)] [string] $Name)
    foreach ($key in $script:CiOptionNames.Keys) {
        if ([string]::Equals([string] $script:CiOptionNames[$key], $Name.Trim(), [StringComparison]::OrdinalIgnoreCase)) {
            return [int] $key
        }
    }
    return -1
}

function Read-RiseJsonFile {
    param([Parameter(Mandatory)] [string] $Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Bestand ontbreekt: $Path" }
    return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json)
}

#endregion

#region XML-hulpfuncties

function Read-RiseCiXml {
    param([Parameter(Mandatory)] [string] $Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Beleidsbestand ontbreekt: $Path" }
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $false
    $doc.Load($Path)
    return $doc
}

function Read-RiseCiXmlText {
    param([Parameter(Mandatory)] [string] $Xml)
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $false
    $doc.LoadXml($Xml)
    return $doc
}

function Get-RiseCiNamespaceManager {
    param([Parameter(Mandatory)] [System.Xml.XmlDocument] $Doc)
    $manager = New-Object System.Xml.XmlNamespaceManager($Doc.NameTable)
    $manager.AddNamespace('ci', $script:CiNamespace)
    # De komma voorkomt dat PowerShell de manager als lijst met voorvoegsels uitpakt.
    return , $manager
}

function Get-RiseCiNode {
    param(
        [Parameter(Mandatory)] [System.Xml.XmlNode] $Context,
        [Parameter(Mandatory)] [string] $XPath
    )
    $doc = if ($Context -is [System.Xml.XmlDocument]) { $Context } else { $Context.OwnerDocument }
    return $Context.SelectSingleNode($XPath, (Get-RiseCiNamespaceManager -Doc $doc))
}

function Get-RiseCiNodes {
    # Geeft de knopen een voor een terug. Gebruik @() om er een array van te maken.
    param(
        [Parameter(Mandatory)] [System.Xml.XmlNode] $Context,
        [Parameter(Mandatory)] [string] $XPath
    )
    $doc = if ($Context -is [System.Xml.XmlDocument]) { $Context } else { $Context.OwnerDocument }
    $list = $Context.SelectNodes($XPath, (Get-RiseCiNamespaceManager -Doc $doc))
    foreach ($node in $list) { $node }
}

function Add-RiseCiElement {
    param(
        [Parameter(Mandatory)] [System.Xml.XmlNode] $Parent,
        [Parameter(Mandatory)] [string] $Name,
        [System.Collections.IDictionary] $Attributes,
        [string] $Text
    )
    $doc = if ($Parent -is [System.Xml.XmlDocument]) { $Parent } else { $Parent.OwnerDocument }
    $element = $doc.CreateElement($Name, $script:CiNamespace)
    if ($null -ne $Attributes) {
        foreach ($key in $Attributes.Keys) { $element.SetAttribute([string] $key, [string] $Attributes[$key]) }
    }
    if ($PSBoundParameters.ContainsKey('Text')) { $element.InnerText = $Text }
    [void] $Parent.AppendChild($element)
    return $element
}

function Confirm-RiseCiChild {
    # Geeft het kind met deze naam terug en maakt het aan als het ontbreekt.
    param(
        [Parameter(Mandatory)] [System.Xml.XmlNode] $Parent,
        [Parameter(Mandatory)] [string] $Name
    )
    $existing = Get-RiseCiNode -Context $Parent -XPath ('ci:' + $Name)
    if ($null -ne $existing) { return $existing }
    return (Add-RiseCiElement -Parent $Parent -Name $Name)
}

function Save-RiseCiXml {
    param(
        [Parameter(Mandatory)] [System.Xml.XmlDocument] $Doc,
        [Parameter(Mandatory)] [string] $Path
    )
    $full = [System.IO.Path]::GetFullPath($Path)
    $directory = [System.IO.Path]::GetDirectoryName($full)
    if (-not (Test-Path -LiteralPath $directory)) { [void] (New-Item -ItemType Directory -Path $directory -Force) }
    $settings = New-Object System.Xml.XmlWriterSettings
    $settings.Encoding = New-Object System.Text.UTF8Encoding($false)
    $settings.Indent = $true
    $settings.IndentChars = '  '
    $settings.NewLineChars = "`r`n"
    $settings.NewLineHandling = [System.Xml.NewLineHandling]::Replace
    $writer = [System.Xml.XmlWriter]::Create($full, $settings)
    try {
        $Doc.Save($writer)
    }
    finally {
        $writer.Close()
    }
    return $full
}

#endregion

#region Beleidsbestand opbouwen

function Get-RiseCiTemplatePath {
    <#
    .SYNOPSIS
    Pad naar een voorbeeldbeleid dat met Windows meekomt, of $null als het ontbreekt.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('DefaultWindows_Enforced', 'AllowAll')]
        [string] $Name
    )
    $windowsDirectory = $env:SystemRoot
    if ([string]::IsNullOrEmpty($windowsDirectory)) { $windowsDirectory = $env:WINDIR }
    if ([string]::IsNullOrEmpty($windowsDirectory)) { return $null }
    $path = Join-Path $windowsDirectory ('schemas\CodeIntegrity\ExamplePolicies\' + $Name + '.xml')
    if (Test-Path -LiteralPath $path -PathType Leaf) { return $path }
    return $null
}

function New-RiseCiSkeletonDocument {
    # Een minimaal, zelf geschreven SiPolicy. Alleen voor aanvullingen en voor tests zonder sjabloon van Windows:
    # een toestemmingslijst zonder de ondertekenaars van Windows laat Windows zelf niet starten.
    param(
        [Parameter(Mandatory)] [ValidateSet('Base', 'Supplemental')] [string] $Kind,
        [switch] $AllowAllFiles
    )
    $policyType = if ($Kind -eq 'Base') { 'Base Policy' } else { 'Supplemental Policy' }
    $text = @'
<?xml version="1.0" encoding="utf-8"?>
<SiPolicy xmlns="urn:schemas-microsoft-com:sipolicy" PolicyType="@TYPE@">
  <VersionEx>1.0.0.0</VersionEx>
  <PlatformID>@PLATFORM@</PlatformID>
  <Rules />
  <EKUs />
  <FileRules />
  <Signers />
  <SigningScenarios>
    <SigningScenario Value="131" ID="ID_SIGNINGSCENARIO_DRIVERS_1" FriendlyName="Kernel Mode Signing Scenario">
      <ProductSigners />
    </SigningScenario>
    <SigningScenario Value="12" ID="ID_SIGNINGSCENARIO_WINDOWS" FriendlyName="User Mode Signing Scenario">
      <ProductSigners />
    </SigningScenario>
  </SigningScenarios>
  <UpdatePolicySigners />
  <CiSigners />
  <HvciOptions>0</HvciOptions>
  <Settings />
</SiPolicy>
'@
    $text = $text.Replace('@TYPE@', $policyType).Replace('@PLATFORM@', $script:CiPlatformId)
    $doc = Read-RiseCiXmlText -Xml $text
    $root = $doc.DocumentElement

    if ($AllowAllFiles) {
        $fileRules = Get-RiseCiNode -Context $root -XPath 'ci:FileRules'
        [void] (Add-RiseCiElement -Parent $fileRules -Name 'Allow' -Attributes ([ordered]@{ ID = 'ID_ALLOW_A_1'; FileName = '*' }))
        [void] (Add-RiseCiElement -Parent $fileRules -Name 'Allow' -Attributes ([ordered]@{ ID = 'ID_ALLOW_A_2'; FileName = '*' }))
        foreach ($pair in @(@('131', 'ID_ALLOW_A_1'), @('12', 'ID_ALLOW_A_2'))) {
            $signers = Get-RiseCiNode -Context $root -XPath ("ci:SigningScenarios/ci:SigningScenario[@Value='" + $pair[0] + "']/ci:ProductSigners")
            $refs = Add-RiseCiElement -Parent $signers -Name 'FileRulesRef'
            [void] (Add-RiseCiElement -Parent $refs -Name 'FileRuleRef' -Attributes ([ordered]@{ RuleID = $pair[1] }))
        }
        # Net als het sjabloon AllowAll: alle COM-objecten toegestaan, zodat dit beleid niets extra beperkt.
        Set-RiseCiSetting -Doc $doc -Provider 'AllHostIds' -Key 'AllKeys' -ValueName 'EnterpriseDefinedClsId' -Type Boolean -Value 'true'
    }
    return $doc
}

function Set-RiseCiPolicyOptions {
    <#
    .SYNOPSIS
    Zet precies deze opties, op nummer gesorteerd. Alles wat het sjabloon zette, verdwijnt.
    #>
    param(
        [Parameter(Mandatory)] [System.Xml.XmlDocument] $Doc,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [int[]] $Options
    )
    $root = $Doc.DocumentElement
    $rules = Get-RiseCiNode -Context $root -XPath 'ci:Rules'
    if ($null -eq $rules) {
        $rules = $Doc.CreateElement('Rules', $script:CiNamespace)
        $anchor = Get-RiseCiNode -Context $root -XPath 'ci:BasePolicyID'
        if ($null -eq $anchor) { $anchor = Get-RiseCiNode -Context $root -XPath 'ci:PlatformID' }
        if ($null -ne $anchor) { [void] $root.InsertAfter($rules, $anchor) } else { [void] $root.AppendChild($rules) }
    }
    $rules.RemoveAll()
    foreach ($number in ($Options | Sort-Object -Unique)) {
        $rule = Add-RiseCiElement -Parent $rules -Name 'Rule'
        [void] (Add-RiseCiElement -Parent $rule -Name 'Option' -Text (Get-RiseCiOptionName -Number ([int] $number)))
    }
}

function Set-RiseCiSetting {
    # Voegt een Setting toe of werkt hem bij en zet alle settings in de volgorde van de ASCII-waarden
    # (eerst Provider, dan Key, dan ValueName), zoals Learn dat voor COM-objecten eist.
    param(
        [Parameter(Mandatory)] [System.Xml.XmlDocument] $Doc,
        [Parameter(Mandatory)] [string] $Provider,
        [Parameter(Mandatory)] [string] $Key,
        [Parameter(Mandatory)] [string] $ValueName,
        [Parameter(Mandatory)] [ValidateSet('Boolean', 'String', 'DWord')] [string] $Type,
        [Parameter(Mandatory)] [string] $Value
    )
    $root = $Doc.DocumentElement
    $settings = Confirm-RiseCiChild -Parent $root -Name 'Settings'
    $target = $null
    foreach ($candidate in (Get-RiseCiNodes -Context $settings -XPath 'ci:Setting')) {
        if ($candidate.GetAttribute('Provider') -ceq $Provider -and $candidate.GetAttribute('Key') -ceq $Key -and $candidate.GetAttribute('ValueName') -ceq $ValueName) {
            $target = $candidate
        }
    }
    if ($null -eq $target) {
        $target = Add-RiseCiElement -Parent $settings -Name 'Setting' -Attributes ([ordered]@{ Provider = $Provider; Key = $Key; ValueName = $ValueName })
    }
    $target.RemoveAll()
    $target.SetAttribute('Provider', $Provider)
    $target.SetAttribute('Key', $Key)
    $target.SetAttribute('ValueName', $ValueName)
    $valueElement = Add-RiseCiElement -Parent $target -Name 'Value'
    [void] (Add-RiseCiElement -Parent $valueElement -Name $Type -Text $Value)

    $items = @(Get-RiseCiNodes -Context $settings -XPath 'ci:Setting')
    $byKey = @{}
    $keys = New-Object System.Collections.Generic.List[string]
    foreach ($item in $items) {
        $sortKey = $item.GetAttribute('Provider') + [char] 0 + $item.GetAttribute('Key') + [char] 0 + $item.GetAttribute('ValueName')
        $byKey[$sortKey] = $item
        $keys.Add($sortKey)
    }
    $keys.Sort([System.StringComparer]::Ordinal)
    foreach ($item in $items) { [void] $settings.RemoveChild($item) }
    foreach ($sortKey in $keys) { [void] $settings.AppendChild($byKey[$sortKey]) }
}

function Set-RiseCiPolicyIdentity {
    param(
        [Parameter(Mandatory)] [System.Xml.XmlDocument] $Doc,
        [Parameter(Mandatory)] [ValidateSet('Base Policy', 'Supplemental Policy')] [string] $PolicyType,
        [Parameter(Mandatory)] [string] $PolicyId,
        [Parameter(Mandatory)] [string] $BasePolicyId,
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $InfoId,
        [Parameter(Mandatory)] [string] $Version
    )
    $root = $Doc.DocumentElement
    $root.SetAttribute('PolicyType', $PolicyType)

    $versionNode = Confirm-RiseCiChild -Parent $root -Name 'VersionEx'
    $versionNode.InnerText = $Version

    $platform = Confirm-RiseCiChild -Parent $root -Name 'PlatformID'
    if ([string]::IsNullOrWhiteSpace($platform.InnerText)) { $platform.InnerText = $script:CiPlatformId }

    foreach ($pair in @(@('PolicyID', $PolicyId), @('BasePolicyID', $BasePolicyId))) {
        $node = Get-RiseCiNode -Context $root -XPath ('ci:' + $pair[0])
        if ($null -eq $node) {
            $node = $Doc.CreateElement($pair[0], $script:CiNamespace)
            $anchor = Get-RiseCiNode -Context $root -XPath 'ci:HvciOptions'
            if ($null -ne $anchor) { [void] $root.InsertAfter($node, $anchor) } else { [void] $root.AppendChild($node) }
        }
        $node.InnerText = $pair[1]
    }

    Set-RiseCiSetting -Doc $Doc -Provider 'PolicyInfo' -Key 'Information' -ValueName 'Name' -Type String -Value $Name
    Set-RiseCiSetting -Doc $Doc -Provider 'PolicyInfo' -Key 'Information' -ValueName 'Id' -Type String -Value $InfoId
}

function Get-RiseCiScenarioSigners {
    # ProductSigners van het scenario voor gebruikersmodus (12) of kernelmodus (131).
    param(
        [Parameter(Mandatory)] [System.Xml.XmlDocument] $Doc,
        [Parameter(Mandatory)] [ValidateSet(12, 131)] [int] $Value
    )
    $root = $Doc.DocumentElement
    $scenarios = Confirm-RiseCiChild -Parent $root -Name 'SigningScenarios'
    $scenario = Get-RiseCiNode -Context $scenarios -XPath ("ci:SigningScenario[@Value='" + $Value + "']")
    if ($null -eq $scenario) {
        $id = if ($Value -eq 12) { 'ID_SIGNINGSCENARIO_WINDOWS' } else { 'ID_SIGNINGSCENARIO_DRIVERS_1' }
        $scenario = Add-RiseCiElement -Parent $scenarios -Name 'SigningScenario' -Attributes ([ordered]@{ Value = [string] $Value; ID = $id })
    }
    return (Confirm-RiseCiChild -Parent $scenario -Name 'ProductSigners')
}

function Add-RiseCiFileRuleRef {
    param(
        [Parameter(Mandatory)] [System.Xml.XmlDocument] $Doc,
        [Parameter(Mandatory)] [string] $RuleId
    )
    $productSigners = Get-RiseCiScenarioSigners -Doc $Doc -Value 12
    $refs = Confirm-RiseCiChild -Parent $productSigners -Name 'FileRulesRef'
    [void] (Add-RiseCiElement -Parent $refs -Name 'FileRuleRef' -Attributes ([ordered]@{ RuleID = $RuleId }))
}

function Add-RiseCiAllowedSigner {
    param(
        [Parameter(Mandatory)] [System.Xml.XmlDocument] $Doc,
        [Parameter(Mandatory)] [string] $SignerId
    )
    $productSigners = Get-RiseCiScenarioSigners -Doc $Doc -Value 12
    $allowed = Confirm-RiseCiChild -Parent $productSigners -Name 'AllowedSigners'
    [void] (Add-RiseCiElement -Parent $allowed -Name 'AllowedSigner' -Attributes ([ordered]@{ SignerId = $SignerId }))
    # Een ondertekenaar van gebruikersmodus moet ook in CiSigners staan, anders faalt de handtekening met
    # VerificationError 18 (Learn, event-tag-explanations). ConfigCI doet dit zelf ook.
    $ciSigners = Confirm-RiseCiChild -Parent $Doc.DocumentElement -Name 'CiSigners'
    [void] (Add-RiseCiElement -Parent $ciSigners -Name 'CiSigner' -Attributes ([ordered]@{ SignerId = $SignerId }))
}

function Add-RiseCiDenyFileRule {
    # Een Deny-regel op de originele bestandsnaam, voor alle versies (Min 0.0.0.0, Max 65535.65535.65535.65535).
    # Zo schrijft Microsoft zelf een verbod zonder versiegrens (Learn, applications-that-can-bypass-appcontrol).
    param(
        [Parameter(Mandatory)] [System.Xml.XmlDocument] $Doc,
        [Parameter(Mandatory)] [string] $FileName,
        [Parameter(Mandatory)] [string] $RuleId
    )
    $fileRules = Confirm-RiseCiChild -Parent $Doc.DocumentElement -Name 'FileRules'
    [void] (Add-RiseCiElement -Parent $fileRules -Name 'Deny' -Attributes ([ordered]@{
                ID = $RuleId
                FriendlyName = $FileName
                FileName = $FileName
                MinimumFileVersion = '0.0.0.0'
                MaximumFileVersion = '65535.65535.65535.65535'
            }))
    Add-RiseCiFileRuleRef -Doc $Doc -RuleId $RuleId
}

function ConvertTo-RiseCiDenyId {
    param(
        [Parameter(Mandatory)] [string] $FileName,
        [Parameter(Mandatory)] [hashtable] $Used
    )
    $core = [regex]::Replace($FileName.ToUpperInvariant(), '[^A-Z0-9]', '_')
    $id = 'ID_DENY_RISE_' + $core
    $counter = 1
    while ($Used.ContainsKey($id)) {
        $counter++
        $id = 'ID_DENY_RISE_' + $core + '_' + $counter
    }
    $Used[$id] = $true
    return $id
}

function Add-RiseCiComSetting {
    # Zet voor elk object een instelling per provider. Value 'true' = toestaan, 'false' = weigeren
    # (weigeren werkt alleen in een basisbeleid).
    param(
        [Parameter(Mandatory)] [System.Xml.XmlDocument] $Doc,
        [Parameter(Mandatory)] [string[]] $Clsids,
        [Parameter(Mandatory)] [ValidateSet('true', 'false')] [string] $Value
    )
    foreach ($clsid in $Clsids) {
        $key = ConvertTo-RiseGuidText -Value $clsid
        foreach ($provider in $script:ComProviders) {
            Set-RiseCiSetting -Doc $Doc -Provider $provider -Key $key -ValueName 'EnterpriseDefinedClsId' -Type Boolean -Value $Value
        }
    }
}

#endregion

#region Gegevensbestanden

function Get-RiseAppControlBlockList {
    <#
    .SYNOPSIS
    Leest block-list.json en controleert de afspraken: geen versiegrens, geen jokertekens, niet cmd, powershell, pwsh, csc, vbc of jsc, en elke vermelding heeft een bron (microsoft of rise; rise heeft altijd een note).
    .DESCRIPTION
    cmd.exe, powershell.exe en pwsh.exe zijn nodig voor SYSTEM, Run Command en de extensies. csc.exe, vbc.exe en jsc.exe (de
    compilers van .NET Framework) zijn nodig voor de bouw en voor de aanvalstest, die ze als SYSTEM gebruiken. Studenten worden
    voor al deze programma's door AppLocker geweigerd (applocker.json). Een vermelding met bron 'rise' is een eigen toevoeging van
    RISE (geen omzeilprogramma van de pagina van Microsoft) en heeft een note met de bron of de meting.
    #>
    [CmdletBinding()]
    param([string] $Path)
    if ([string]::IsNullOrEmpty($Path)) { $Path = Join-Path $script:ModuleDirectory 'block-list.json' }
    $data = Read-RiseJsonFile -Path $Path
    if ([int] (Get-RiseOptionalProperty $data 'schemaVersion' 0) -ne 1) { throw 'block-list.json: onbekende schemaVersion.' }
    $entries = @(Get-RiseOptionalProperty $data 'entries' @())
    if ($entries.Count -eq 0) { throw 'block-list.json: de lijst is leeg.' }
    $keepOut = @('cmd.exe', 'powershell.exe', 'pwsh.exe', 'pwsh.dll', 'csc.exe', 'vbc.exe', 'jsc.exe')
    $seen = @{}
    foreach ($entry in $entries) {
        $name = [string] (Get-RiseOptionalProperty $entry 'fileName' '')
        if ([string]::IsNullOrWhiteSpace($name)) { throw 'block-list.json: een regel zonder fileName.' }
        if ($name -match '[\*\?]') { throw "block-list.json: jokerteken in $name" }
        if ($keepOut -contains $name.ToLowerInvariant()) { throw "block-list.json: $name hoort niet in de verbodslijst van het apparaat (het systeem, de bouw of de aanvalstest heeft het nodig; studenten worden door AppLocker geweigerd)." }
        foreach ($property in $entry.PSObject.Properties) {
            if ($property.Name -match '(?i)version|versie|max|min') { throw "block-list.json: $name heeft een versiegrens ($($property.Name))." }
        }
        if ($seen.ContainsKey($name.ToLowerInvariant())) { throw "block-list.json: $name staat dubbel." }
        $seen[$name.ToLowerInvariant()] = $true
        $source = [string] (Get-RiseOptionalProperty $entry 'source' '')
        if ($source -cne 'microsoft' -and $source -cne 'rise') { throw "block-list.json: $name heeft geen bekende bron ('$source'); toegestaan zijn microsoft en rise." }
        if ($source -ceq 'rise' -and [string]::IsNullOrWhiteSpace([string] (Get-RiseOptionalProperty $entry 'note' ''))) { throw "block-list.json: $name is een eigen toevoeging van RISE en heeft geen note met de bron of de meting." }
    }
    return [pscustomobject]@{
        Path = $Path
        SourceUrl = [string] (Get-RiseOptionalProperty $data 'sourceUrl' '')
        SourceDate = [string] (Get-RiseOptionalProperty $data 'sourceDate' '')
        Entries = $entries
        FileNames = @($entries | ForEach-Object { [string] $_.fileName })
    }
}

function Get-RiseAppControlPlatformSigners {
    <#
    .SYNOPSIS
    Leest platform-signers.json. Een regel telt als opgelost met status 'vastgesteld' (en een ondertekenaar of paden) of status 'gedekt'.
    .DESCRIPTION
    Een mens zet de status op 'vastgesteld' nadat hij het resultaat van image\tools\Get-AppControlAuditSigners.ps1 heeft
    gelezen. De velden issuer en ekus van een ondertekenaar zijn informatie voor de lezer en komen niet in het beleid.
    Een vastgestelde ondertekenaar heeft altijd bestanden: een regel zonder bestanden staat alles toe wat die CA en uitgever tekenen (ook
    PsExec en ProcDump bij Microsoft Code Signing PCA 2024), en dat is geen platformonderdeel. Het veld paths (pad-regels, FilePath) telt bij
    status 'vastgesteld'. Status 'gedekt' betekent dat DefaultWindows het onderdeel al toestaat: geen regel, geen ondertekenaar en geen paden.
    #>
    [CmdletBinding()]
    param([string] $Path)
    if ([string]::IsNullOrEmpty($Path)) { $Path = Join-Path $script:ModuleDirectory 'platform-signers.json' }
    $data = Read-RiseJsonFile -Path $Path
    if ([int] (Get-RiseOptionalProperty $data 'schemaVersion' 0) -ne 1) { throw 'platform-signers.json: onbekende schemaVersion.' }
    foreach ($entry in @(Get-RiseOptionalProperty $data 'entries' @())) {
        $id = [string] (Get-RiseOptionalProperty $entry 'id' '')
        if ([string]::IsNullOrWhiteSpace($id)) { throw 'platform-signers.json: een regel zonder id.' }
        $status = [string] (Get-RiseOptionalProperty $entry 'status' '')
        $signer = Get-RiseOptionalProperty $entry 'signer' $null
        $established = $status.StartsWith('vastgesteld', [StringComparison]::OrdinalIgnoreCase)
        $covered = $status.StartsWith('gedekt', [StringComparison]::OrdinalIgnoreCase)
        $patterns = @()
        foreach ($pattern in @(Get-RiseOptionalProperty $entry 'paths' @())) {
            $check = Test-RiseAppControlPlatformPath -Pattern ([string] $pattern)
            if (-not $check.Valid) { throw ("platform-signers.json: $id heeft een ongeldig pad '$pattern' (" + ($check.Reasons -join ', ') + ').') }
            $patterns += [string] $pattern
        }
        if ($covered -and ($null -ne $signer -or $patterns.Count -gt 0)) {
            throw "platform-signers.json: $id is 'gedekt' (DefaultWindows staat het al toe) maar heeft een signer of paths: een gedekt onderdeel krijgt geen regel."
        }
        $resolved = $covered
        $inventorySigner = $null
        $activePaths = @()
        if ($established -and $patterns.Count -gt 0) {
            $resolved = $true
            $activePaths = $patterns
        }
        if ($established -and $null -ne $signer) {
            $root = Get-RiseOptionalProperty $signer 'certRoot' $null
            $rootType = [string] (Get-RiseOptionalProperty $root 'type' '')
            $rootValue = [string] (Get-RiseOptionalProperty $root 'value' '')
            $publisher = [string] (Get-RiseOptionalProperty $signer 'publisher' '')
            $name = [string] (Get-RiseOptionalProperty $signer 'name' '')
            if (($rootType -ne 'TBS' -and $rootType -ne 'Wellknown') -or $rootValue -notmatch '^[0-9A-Fa-f]+$' -or [string]::IsNullOrWhiteSpace($publisher) -or [string]::IsNullOrWhiteSpace($name)) {
                throw "platform-signers.json: $id is 'vastgesteld' maar de ondertekenaar is onvolledig."
            }
            $files = @()
            foreach ($file in @(Get-RiseOptionalProperty $signer 'files' @())) {
                $fileName = [string] (Get-RiseOptionalProperty $file 'fileName' '')
                if ([string]::IsNullOrWhiteSpace($fileName)) { throw "platform-signers.json: $id heeft een bestand zonder fileName." }
                $files += [pscustomobject]@{
                    FileName = $fileName
                    MinimumFileVersion = [string] (Get-RiseOptionalProperty $file 'minimumFileVersion' '')
                    ProductName = [string] (Get-RiseOptionalProperty $file 'productName' '')
                    Source = $id
                }
            }
            if ($files.Count -eq 0) {
                throw "platform-signers.json: $id is 'vastgesteld' zonder files: dat staat alle software van deze CA en uitgever toe (Microsoft Code Signing PCA 2024 tekent ook PsExec en ProcDump). Noem de bestanden (FilePublisher), of kies een pad-regel."
            }
            $inventorySigner = [pscustomobject]@{
                Name = $name
                RootType = $rootType
                RootValue = $rootValue.ToUpperInvariant()
                Publisher = $publisher
                Issuer = ''
                Ekus = @()
                Files = $files
                Source = $id
            }
            $resolved = $true
        }
        [pscustomobject]@{
            Id = $id
            Component = [string] (Get-RiseOptionalProperty $entry 'onderdeel' '')
            Status = $status
            IsResolved = $resolved
            IsCovered = $covered
            Signer = $inventorySigner
            Paths = [string[]] $activePaths
        }
    }
}

# De plekken waar de toegestane lijst een pad-regel (FilePath) mag hebben: de mappen van de Azure-platformonderdelen en de map waar Windows Installer de aangepaste acties (custom actions) van een installatie
# uitpakt (de AVD-agent en zijn monitoringagent; run 52403369086). Een pad-regel vertrouwt elk bestand dat op dat pad staat; buiten deze drie mappen is dat nooit nodig en meestal niet veilig.
$script:PlatformPathPrefixes = @('%OSDRIVE%\WindowsAzure\', '%OSDRIVE%\Packages\Plugins\', '%OSDRIVE%\Windows\Installer\')

function Test-RiseAppControlPlatformPath {
    <#
    .SYNOPSIS
    Controleert het patroon van een pad-regel voor een platformonderdeel. Geeft Valid en Reasons (korte codes).
    .DESCRIPTION
    Het patroon begint met %OSDRIVE%\WindowsAzure\, %OSDRIVE%\Packages\Plugins\ of %OSDRIVE%\Windows\Installer\ en gebruikt daarna alleen letters, cijfers, punt, min, underscore, backslash en de jokertekens
    * en ?. Het eerste deel na die map heeft minstens vijf vaste tekens (dus geen X\* voor alles onder WindowsAzure en geen * voor alles onder Windows\Installer), er is geen leeg deel, geen . of .. en hoogstens drie
    jokertekens. Jokertekens midden in een pad werken alleen op Windows 11 en Windows Server 2025 (Learn, 'Select the types of rules to create').
    #>
    [CmdletBinding()]
    param([AllowNull()] [string] $Pattern)
    if ([string]::IsNullOrEmpty($Pattern)) { return [pscustomobject]@{ Valid = $false; Reasons = [string[]] @('empty') } }
    $reasons = New-Object System.Collections.Generic.List[string]
    if ($Pattern.Length -gt 200) { [void] $reasons.Add('too-long') }
    $prefix = $null
    foreach ($candidate in $script:PlatformPathPrefixes) {
        if ($Pattern.StartsWith($candidate, [StringComparison]::OrdinalIgnoreCase)) { $prefix = $candidate; break }
    }
    if ($null -eq $prefix) {
        [void] $reasons.Add('outside-allowed-folders')
        return [pscustomobject]@{ Valid = $false; Reasons = [string[]] $reasons.ToArray() }
    }
    $rest = $Pattern.Substring($prefix.Length)
    if ($rest -cnotmatch '\A[A-Za-z0-9_.*?\\-]+\z') { [void] $reasons.Add('characters') }
    $segments = @($rest.Split('\'))
    if (@($segments | Where-Object { $_ -ceq '' -or $_ -ceq '.' -or $_ -ceq '..' }).Count -gt 0) { [void] $reasons.Add('segments') }
    if ((([string] $segments[0]) -replace '[*?]', '').Length -lt 5) { [void] $reasons.Add('first-segment-too-general') }
    if ([regex]::Matches($rest, '[*?]').Count -gt 3) { [void] $reasons.Add('too-many-wildcards') }
    return [pscustomobject]@{ Valid = ($reasons.Count -eq 0); Reasons = [string[]] $reasons.ToArray() }
}

function Get-RiseAppControlPlatformPaths {
    <#
    .SYNOPSIS
    Leest de pad-regels (veld paths) uit platform-signers.json: een object per patroon met het id van de regel. Een ongeldig of dubbel patroon is een fout.
    .DESCRIPTION
    Dit is de lijst die Build-Policy.ps1 (stap 4b) en de Run Command-meting van de schrijfrechten controleren. De status telt hier niet: een pad dat nog niet 'vastgesteld' is, wordt
    toch gecontroleerd. IsResolved zegt of de status met 'vastgesteld' begint.
    #>
    [CmdletBinding()]
    param([string] $Path)
    if ([string]::IsNullOrEmpty($Path)) { $Path = Join-Path $script:ModuleDirectory 'platform-signers.json' }
    $data = Read-RiseJsonFile -Path $Path
    if ([int] (Get-RiseOptionalProperty $data 'schemaVersion' 0) -ne 1) { throw 'platform-signers.json: onbekende schemaVersion.' }
    $seen = @{}
    foreach ($entry in @(Get-RiseOptionalProperty $data 'entries' @())) {
        $id = [string] (Get-RiseOptionalProperty $entry 'id' '')
        if ([string]::IsNullOrWhiteSpace($id)) { throw 'platform-signers.json: een regel zonder id.' }
        $status = [string] (Get-RiseOptionalProperty $entry 'status' '')
        foreach ($pattern in @(Get-RiseOptionalProperty $entry 'paths' @())) {
            $text = [string] $pattern
            $check = Test-RiseAppControlPlatformPath -Pattern $text
            if (-not $check.Valid) { throw ("platform-signers.json: $id heeft een ongeldig pad '$text' (" + ($check.Reasons -join ', ') + ').') }
            if ($seen.ContainsKey($text.ToLowerInvariant())) { throw "platform-signers.json: het pad '$text' staat dubbel." }
            $seen[$text.ToLowerInvariant()] = $true
            if ($seen.Count -gt 10) { throw 'platform-signers.json: meer dan 10 paden; een pad-regel vertrouwt alles op dat pad, dus de lijst blijft klein.' }
            [pscustomobject]@{
                Id = $id
                Component = [string] (Get-RiseOptionalProperty $entry 'onderdeel' '')
                Status = $status
                IsResolved = $status.StartsWith('vastgesteld', [StringComparison]::OrdinalIgnoreCase)
                Pattern = $text
            }
        }
    }
}

#endregion

#region Inventaris: de regels voor bestanden

# Een inventaris is een gewoon object met deze vorm. Het wordt gemaakt door Get-RiseCiFileInventory
# (echte bestanden, ConfigCI) en kan ook met de hand of in een test worden opgebouwd:
#   Hashes  : { Name; Hash; Source }                   een Hash-regel (hex), Source is het pad relatief aan de scanmap
#   Signers : { Name; RootType; RootValue; Publisher; Issuer; Ekus; Files; Source }
#             Files: { FileName; MinimumFileVersion; ProductName; Source }; leeg = regel op uitgeversniveau
#   Sources : lijst met alle bestanden die een regel hebben gekregen (voor de controle op startbestanden)

function New-RiseCiInventory {
    [CmdletBinding()]
    param(
        [object[]] $Hashes = @(),
        [object[]] $Signers = @(),
        [string[]] $Notes = @()
    )
    $sources = New-Object System.Collections.Generic.List[string]
    foreach ($hash in $Hashes) { $sources.Add([string] $hash.Source) }
    foreach ($signer in $Signers) {
        foreach ($file in @($signer.Files)) { $sources.Add([string] $file.Source) }
    }
    return [pscustomobject]@{
        SchemaVersion = 1
        Hashes = @($Hashes)
        Signers = @($Signers)
        Sources = @($sources | Where-Object { $_ } | Sort-Object -Unique)
        Notes = @($Notes)
    }
}

function Merge-RiseCiInventory {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [object[]] $Inventory)
    $hashes = @()
    $signers = @()
    $notes = @()
    foreach ($item in $Inventory) {
        $hashes += @($item.Hashes)
        $signers += @($item.Signers)
        $notes += @(Get-RiseOptionalProperty $item 'Notes' @())
    }
    return (New-RiseCiInventory -Hashes $hashes -Signers $signers -Notes $notes)
}

function Get-RiseRelativeSource {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [string] $ScanRoot
    )
    if (-not [string]::IsNullOrEmpty($ScanRoot)) {
        $root = $ScanRoot.TrimEnd('\') + '\'
        if ($Path.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { return $Path.Substring($root.Length) }
    }
    return ($Path -replace '^.*\\', '')
}

function ConvertFrom-RiseCiScanXml {
    <#
    .SYNOPSIS
    Zet de uitvoer van New-CIPolicy (een scan) om in een inventaris van regels voor gebruikersmodus.
    .DESCRIPTION
    Neemt alleen wat het scenario voor gebruikersmodus (12) gebruikt. De FriendlyName van ConfigCI bevat het volledige
    pad van het bestand; dat pad komt niet in de inventaris, alleen het pad relatief aan de scanmap.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [string] $ScanRoot,
        [hashtable] $SourceMap,
        [switch] $NoProductName
    )
    $doc = Read-RiseCiXml -Path $Path
    $root = $doc.DocumentElement
    $notes = New-Object System.Collections.Generic.List[string]

    $attribById = @{}
    foreach ($node in (Get-RiseCiNodes -Context $root -XPath 'ci:FileRules/ci:FileAttrib')) { $attribById[$node.GetAttribute('ID')] = $node }
    $allowById = @{}
    foreach ($node in (Get-RiseCiNodes -Context $root -XPath 'ci:FileRules/ci:Allow')) { $allowById[$node.GetAttribute('ID')] = $node }
    $signerById = @{}
    foreach ($node in (Get-RiseCiNodes -Context $root -XPath 'ci:Signers/ci:Signer')) { $signerById[$node.GetAttribute('ID')] = $node }
    $ekuById = @{}
    foreach ($node in (Get-RiseCiNodes -Context $root -XPath 'ci:EKUs/ci:EKU')) { $ekuById[$node.GetAttribute('ID')] = $node }

    $resolveSource = {
        param([string] $FullPath)
        if ($null -ne $SourceMap -and $SourceMap.ContainsKey($FullPath)) { return [string] $SourceMap[$FullPath] }
        return (Get-RiseRelativeSource -Path $FullPath -ScanRoot $ScanRoot)
    }

    $userRefs = @(Get-RiseCiNodes -Context $root -XPath "ci:SigningScenarios/ci:SigningScenario[@Value='12']/ci:ProductSigners/ci:FileRulesRef/ci:FileRuleRef")
    $userSigners = @(Get-RiseCiNodes -Context $root -XPath "ci:SigningScenarios/ci:SigningScenario[@Value='12']/ci:ProductSigners/ci:AllowedSigners/ci:AllowedSigner")
    $kernelCount = @(Get-RiseCiNodes -Context $root -XPath "ci:SigningScenarios/ci:SigningScenario[@Value='131']/ci:ProductSigners//*[@RuleID or @SignerId]").Count
    if ($kernelCount -gt 0) { $notes.Add("De scan gaf $kernelCount regel(s) voor kernelmodus; die zijn overgeslagen.") }

    $hashes = New-Object System.Collections.Generic.List[object]
    $seenHashes = @{}
    foreach ($ref in $userRefs) {
        $node = $allowById[$ref.GetAttribute('RuleID')]
        if ($null -eq $node) { continue }
        $hash = $node.GetAttribute('Hash')
        if ([string]::IsNullOrEmpty($hash)) { continue }
        $friendly = $node.GetAttribute('FriendlyName')
        $filePath = $friendly
        $kind = 'Hash'
        $match = [regex]::Match($friendly, '^(?<path>.+) Hash (?<kind>(?:Page )?(?:Authenticode SIP )?Sha\d+)$')
        if ($match.Success) { $filePath = $match.Groups['path'].Value; $kind = 'Hash ' + $match.Groups['kind'].Value }
        $source = & $resolveSource $filePath
        $key = $hash.ToUpperInvariant()
        if ($seenHashes.ContainsKey($key)) { continue }
        $seenHashes[$key] = $true
        $hashes.Add([pscustomobject]@{
                Name = (($source -replace '^.*\\', '') + ' ' + $kind)
                Hash = $key
                Source = $source
            })
    }

    $signers = New-Object System.Collections.Generic.List[object]
    foreach ($ref in $userSigners) {
        $node = $signerById[$ref.GetAttribute('SignerId')]
        if ($null -eq $node) { continue }
        $certRoot = Get-RiseCiNode -Context $node -XPath 'ci:CertRoot'
        $publisherNode = Get-RiseCiNode -Context $node -XPath 'ci:CertPublisher'
        $issuerNode = Get-RiseCiNode -Context $node -XPath 'ci:CertIssuer'
        $ekus = @()
        foreach ($ekuRef in (Get-RiseCiNodes -Context $node -XPath 'ci:CertEKU')) {
            $ekuId = $ekuRef.GetAttribute('ID')
            $ekuNode = $ekuById[$ekuId]
            if ($null -eq $ekuNode) { throw "Scan: EKU $ekuId ontbreekt in de EKUs van het scanbestand." }
            $ekus += [pscustomobject]@{ Id = $ekuId; Value = $ekuNode.GetAttribute('Value'); FriendlyName = $ekuNode.GetAttribute('FriendlyName') }
        }
        $attribRefs = @(Get-RiseCiNodes -Context $node -XPath 'ci:FileAttribRef')
        $files = @()
        foreach ($attribRef in $attribRefs) {
            $attrib = $attribById[$attribRef.GetAttribute('RuleID')]
            if ($null -eq $attrib) { continue }
            $fileName = $attrib.GetAttribute('FileName')
            if ($fileName -ceq 'SignedScript') {
                $notes.Add('Een plaatsvervanger voor ondertekende scripts (SignedScript) is overgeslagen: die regel is niet bestandsspecifiek.')
                continue
            }
            $friendly = $attrib.GetAttribute('FriendlyName')
            $filePath = ($friendly -replace ' FileAttribute$', '')
            $source = & $resolveSource $filePath
            $product = ''
            if (-not $NoProductName) {
                # FriendlyName van ConfigCI bevat het pad van het gescande bestand; dat bestand bestaat nog.
                $physical = $filePath
                if (-not (Test-Path -LiteralPath $physical -PathType Leaf) -and -not [string]::IsNullOrEmpty($ScanRoot)) {
                    $physical = Join-Path $ScanRoot $source
                }
                if (Test-Path -LiteralPath $physical -PathType Leaf) {
                    try { $product = [string] [System.Diagnostics.FileVersionInfo]::GetVersionInfo($physical).ProductName } catch { $product = '' }
                }
            }
            $files += [pscustomobject]@{
                FileName = $fileName
                MinimumFileVersion = $attrib.GetAttribute('MinimumFileVersion')
                ProductName = $product
                Source = $source
            }
        }
        if ($attribRefs.Count -gt 0 -and $files.Count -eq 0) {
            # Alleen plaatsvervangers: de ondertekenaar zonder bestanden zou een regel op de hele uitgever worden.
            continue
        }
        $signers.Add([pscustomobject]@{
                Name = $node.GetAttribute('Name')
                RootType = $(if ($null -ne $certRoot) { $certRoot.GetAttribute('Type') } else { '' })
                RootValue = $(if ($null -ne $certRoot) { $certRoot.GetAttribute('Value').ToUpperInvariant() } else { '' })
                Publisher = $(if ($null -ne $publisherNode) { $publisherNode.GetAttribute('Value') } else { '' })
                Issuer = $(if ($null -ne $issuerNode) { $issuerNode.GetAttribute('Value') } else { '' })
                Ekus = $ekus
                Files = $files
                Source = ''
            })
    }

    return (New-RiseCiInventory -Hashes @($hashes | Sort-Object Source, Name) -Signers @($signers | Sort-Object Publisher, RootValue, Name) -Notes $notes.ToArray())
}

function Add-RiseCiInventoryRules {
    <#
    .SYNOPSIS
    Zet de regels van een inventaris in een beleid: Allow-regels voor hashes en ondertekenaars (FilePublisher of,
    zonder bestanden, uitgeversniveau).
    #>
    param(
        [Parameter(Mandatory)] [System.Xml.XmlDocument] $Doc,
        [Parameter(Mandatory)] [object] $Inventory,
        [switch] $DisallowPublisherLevel,
        [switch] $NoProductName
    )
    $root = $Doc.DocumentElement
    $fileRules = Confirm-RiseCiChild -Parent $root -Name 'FileRules'
    $signersElement = Confirm-RiseCiChild -Parent $root -Name 'Signers'
    $counters = @{ Allow = 0; Attrib = 0; Signer = 0 }
    $summary = [pscustomobject]@{ HashRules = 0; SignerRules = 0; FileRules = 0; PublisherLevelRules = 0 }

    foreach ($hash in @($Inventory.Hashes | Sort-Object Source, Name)) {
        if ([string] $hash.Hash -notmatch '^[0-9A-Fa-f]{40}$|^[0-9A-Fa-f]{64}$') { throw "Hash heeft geen geldige lengte (40 of 64 hex-tekens): $($hash.Name)" }
        $counters.Allow++
        $id = 'ID_ALLOW_RISE_' + $counters.Allow
        [void] (Add-RiseCiElement -Parent $fileRules -Name 'Allow' -Attributes ([ordered]@{
                    ID = $id
                    FriendlyName = [string] $hash.Name
                    Hash = ([string] $hash.Hash).ToUpperInvariant()
                }))
        Add-RiseCiFileRuleRef -Doc $Doc -RuleId $id
        $summary.HashRules++
    }

    $ekus = Confirm-RiseCiChild -Parent $root -Name 'EKUs'
    foreach ($signer in @($Inventory.Signers | Sort-Object Publisher, RootValue, Name)) {
        $files = @($signer.Files | Sort-Object FileName, MinimumFileVersion)
        if ($files.Count -eq 0 -and $DisallowPublisherLevel) {
            throw "Ondertekenaar '$($signer.Name)' ($($signer.Publisher)) heeft geen bestanden: dat is een regel op de hele uitgever en die staat een pakket niet toe."
        }
        $counters.Signer++
        $signerId = 'ID_SIGNER_RISE_' + $counters.Signer
        $element = Add-RiseCiElement -Parent $signersElement -Name 'Signer' -Attributes ([ordered]@{ ID = $signerId; Name = [string] $signer.Name })
        [void] (Add-RiseCiElement -Parent $element -Name 'CertRoot' -Attributes ([ordered]@{ Type = [string] $signer.RootType; Value = [string] $signer.RootValue }))
        foreach ($eku in @(Get-RiseOptionalProperty $signer 'Ekus' @())) {
            $existing = Get-RiseCiNode -Context $ekus -XPath ("ci:EKU[@ID='" + $eku.Id + "']")
            if ($null -eq $existing) {
                $attributes = [ordered]@{ ID = [string] $eku.Id; Value = [string] $eku.Value }
                if (-not [string]::IsNullOrEmpty([string] $eku.FriendlyName)) { $attributes['FriendlyName'] = [string] $eku.FriendlyName }
                [void] (Add-RiseCiElement -Parent $ekus -Name 'EKU' -Attributes $attributes)
            }
            elseif ($existing.GetAttribute('Value') -ne [string] $eku.Value) {
                throw "EKU $($eku.Id) bestaat al met een andere waarde."
            }
            [void] (Add-RiseCiElement -Parent $element -Name 'CertEKU' -Attributes ([ordered]@{ ID = [string] $eku.Id }))
        }
        $issuer = [string] (Get-RiseOptionalProperty $signer 'Issuer' '')
        if (-not [string]::IsNullOrEmpty($issuer)) { [void] (Add-RiseCiElement -Parent $element -Name 'CertIssuer' -Attributes ([ordered]@{ Value = $issuer })) }
        if (-not [string]::IsNullOrEmpty([string] $signer.Publisher)) {
            [void] (Add-RiseCiElement -Parent $element -Name 'CertPublisher' -Attributes ([ordered]@{ Value = [string] $signer.Publisher }))
        }

        $seenFiles = @{}
        foreach ($file in $files) {
            $product = if ($NoProductName) { '' } else { [string] (Get-RiseOptionalProperty $file 'ProductName' '') }
            $key = ([string] $file.FileName).ToLowerInvariant() + '|' + [string] $file.MinimumFileVersion + '|' + $product.ToLowerInvariant()
            if ($seenFiles.ContainsKey($key)) { continue }
            $seenFiles[$key] = $true
            $counters.Attrib++
            $attributeId = 'ID_FILEATTRIB_RISE_' + $counters.Attrib
            $attributes = [ordered]@{
                ID = $attributeId
                FriendlyName = ([string] $file.FileName) + ' FileAttribute'
                FileName = [string] $file.FileName
            }
            if (-not [string]::IsNullOrEmpty($product)) { $attributes['ProductName'] = $product }
            if (-not [string]::IsNullOrEmpty([string] $file.MinimumFileVersion)) { $attributes['MinimumFileVersion'] = [string] $file.MinimumFileVersion }
            [void] (Add-RiseCiElement -Parent $fileRules -Name 'FileAttrib' -Attributes $attributes)
            [void] (Add-RiseCiElement -Parent $element -Name 'FileAttribRef' -Attributes ([ordered]@{ RuleID = $attributeId }))
            $summary.FileRules++
        }
        Add-RiseCiAllowedSigner -Doc $Doc -SignerId $signerId
        $summary.SignerRules++
        if ($files.Count -eq 0) { $summary.PublisherLevelRules++ }
    }
    return $summary
}

function Add-RiseCiPlatformPathRules {
    <#
    .SYNOPSIS
    Zet pad-regels (FilePath) voor platformonderdelen in een beleid: een Allow-regel per patroon, voor gebruikersmodus (scenario 12).
    .DESCRIPTION
    Een pad-regel vertrouwt elk bestand dat op dat pad staat. Daarom weigert de functie elk patroon dat Test-RiseAppControlPlatformPath
    niet goedkeurt (alleen %OSDRIVE%\WindowsAzure\, %OSDRIVE%\Packages\Plugins\ en %OSDRIVE%\Windows\Installer\, met een eerste deel van minstens vijf vaste tekens),
    en zet ze de optie 'Disabled:Runtime FilePath Rule Protection' (18) nooit aan: App Control controleert dan bij het draaien zelf dat
    alleen beheerders in het pad kunnen schrijven [BRON, Learn: Select the types of rules to create]. De volgorde is vast (op patroon).
    #>
    param(
        [Parameter(Mandatory)] [System.Xml.XmlDocument] $Doc,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $Patterns
    )
    $root = $Doc.DocumentElement
    $fileRules = Confirm-RiseCiChild -Parent $root -Name 'FileRules'
    $count = 0
    foreach ($pattern in @($Patterns | Sort-Object { $_.ToLowerInvariant() } -Unique)) {
        $check = Test-RiseAppControlPlatformPath -Pattern $pattern
        if (-not $check.Valid) { throw ("Een pad-regel voor een platformonderdeel moet onder %OSDRIVE%\WindowsAzure\, %OSDRIVE%\Packages\Plugins\ of %OSDRIVE%\Windows\Installer\ blijven en smal zijn: '" + $pattern + "' (" + ($check.Reasons -join ', ') + ').') }
        $count++
        $id = 'ID_ALLOW_RISE_PATH_' + $count
        [void] (Add-RiseCiElement -Parent $fileRules -Name 'Allow' -Attributes ([ordered]@{
                    ID = $id
                    FriendlyName = 'RISE platformpad ' + $pattern
                    FilePath = $pattern
                }))
        Add-RiseCiFileRuleRef -Doc $Doc -RuleId $id
    }
    return $count
}

#endregion

#region Basisbeleid: toegestane lijst en verbodslijst

function Get-RiseCiTemplateDocument {
    param(
        [Parameter(Mandatory)] [ValidateSet('DefaultWindows_Enforced', 'AllowAll')] [string] $Name,
        [string] $TemplatePath,
        [switch] $AllowSkeleton
    )
    if ([string]::IsNullOrEmpty($TemplatePath)) { $TemplatePath = Get-RiseCiTemplatePath -Name $Name }
    if (-not [string]::IsNullOrEmpty($TemplatePath)) {
        return [pscustomobject]@{ Document = (Read-RiseCiXml -Path $TemplatePath); Source = 'windows' }
    }
    if (-not $AllowSkeleton) {
        throw "Het voorbeeldbeleid $Name.xml van Windows ontbreekt (schemas\CodeIntegrity\ExamplePolicies). Geef -TemplatePath mee. Alleen voor tests bestaat -AllowSkeleton."
    }
    return [pscustomobject]@{ Document = (New-RiseCiSkeletonDocument -Kind Base -AllowAllFiles:($Name -eq 'AllowAll')); Source = 'skeleton' }
}

function New-RiseAppControlAllowPolicy {
    <#
    .SYNOPSIS
    Maakt het eerste basisbeleid: de toegestane lijst (DefaultWindows_Enforced plus de platformonderdelen en de RISE-bestanden).
    .DESCRIPTION
    Bijlage C van het ontwerp: opties 0, 4, 6, 10, 12, 16, 17, 19 en 20 aan; 13, 14 en 18 niet; 11 nooit.
    Met -Audit komt optie 3 erbij. Een gehandhaafd beleid weigert zolang platformonderdelen in platform-signers.json
    'niet vastgesteld' zijn (de eerste bouw is een auditbouw) en zolang er geen RISE-bestanden zijn opgegeven.
    Per platformonderdeel: een ondertekenaar met bestanden geeft FilePublisher-regels, het veld paths geeft pad-regels (FilePath, alleen onder
    WindowsAzure, Packages\Plugins en Windows\Installer) en een onderdeel met status 'gedekt' (DefaultWindows staat het al toe) geeft geen regel.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $OutputPath,
        [switch] $Audit,
        [string[]] $RiseFiles,
        [object] $RiseFileInventory,
        [string] $PlatformSignersPath,
        [switch] $AllowUnresolvedPlatformSigners,
        [switch] $AllowNoRiseFiles,
        [string] $TemplatePath,
        [switch] $AllowSkeleton,
        [string] $Version = '1.0.0.0'
    )
    $template = Get-RiseCiTemplateDocument -Name DefaultWindows_Enforced -TemplatePath $TemplatePath -AllowSkeleton:$AllowSkeleton
    $doc = $template.Document

    $options = @($script:AllowBaseOptions)
    if ($Audit) { $options += $script:AuditOption }
    Set-RiseCiPolicyOptions -Doc $doc -Options $options

    $policyId = (Get-RiseAppControlPolicyId -Role AllowBase).ToString('B').ToUpperInvariant()
    $name = if ($Audit) { 'RISE-AppControl-Allow-Audit' } else { 'RISE-AppControl-Allow' }
    Set-RiseCiPolicyIdentity -Doc $doc -PolicyType 'Base Policy' -PolicyId $policyId -BasePolicyId $policyId -Name $name -InfoId ('RISE-' + $Version) -Version $Version

    $signers = @(Get-RiseAppControlPlatformSigners -Path $PlatformSignersPath)
    $unresolved = @($signers | Where-Object { -not $_.IsResolved } | ForEach-Object { $_.Id })
    if ($unresolved.Count -gt 0 -and -not $Audit -and -not $AllowUnresolvedPlatformSigners) {
        throw ('Een gehandhaafd beleid zonder de ondertekenaars van deze platformonderdelen laat de VM bij de eerste start vastlopen: ' + ($unresolved -join ', ') + '. Bouw eerst een auditversie en vul platform-signers.json (proef 2).')
    }

    $inventories = New-Object System.Collections.Generic.List[object]
    $inventories.Add((New-RiseCiInventory -Signers @($signers | Where-Object { $_.IsResolved -and $null -ne $_.Signer } | ForEach-Object { $_.Signer })))
    $hasRise = ($null -ne $RiseFiles -and $RiseFiles.Count -gt 0) -or ($null -ne $RiseFileInventory)
    if ($null -ne $RiseFiles -and $RiseFiles.Count -gt 0) {
        $inventories.Add((Get-RiseCiFileInventory -Files $RiseFiles -Level Hash -IncludeScripts))
    }
    if ($null -ne $RiseFileInventory) { $inventories.Add($RiseFileInventory) }
    if (-not $hasRise -and -not $Audit -and -not $AllowNoRiseFiles) {
        throw 'Een gehandhaafd beleid zonder de RISE-scripts en de RISE-shell (op hash) laat het controlescript in Constrained Language Mode draaien. Geef -RiseFiles of -RiseFileInventory mee.'
    }
    $summary = Add-RiseCiInventoryRules -Doc $doc -Inventory (Merge-RiseCiInventory -Inventory $inventories.ToArray())
    # De pad-regels van de platformonderdelen (veld paths): elk pad verschijnt een keer, ook als twee onderdelen het noemen.
    $pathPatterns = @($signers | Where-Object { $_.IsResolved } | ForEach-Object { @($_.Paths) } | Where-Object { $_ })
    $pathRules = Add-RiseCiPlatformPathRules -Doc $doc -Patterns ([string[]] $pathPatterns)

    $path = Save-RiseCiXml -Doc $doc -Path $OutputPath
    return [pscustomobject]@{
        Path = $path
        PolicyId = $policyId
        BasePolicyId = $policyId
        Name = $name
        Mode = $(if ($Audit) { 'audit' } else { 'enforced' })
        Options = @($options | Sort-Object -Unique)
        TemplateSource = $template.Source
        PlatformSignersApplied = @($signers | Where-Object { $_.IsResolved -and -not $_.IsCovered } | ForEach-Object { $_.Id })
        PlatformSignersCovered = @($signers | Where-Object { $_.IsCovered } | ForEach-Object { $_.Id })
        PlatformSignersUnresolved = $unresolved
        HashRules = $summary.HashRules
        SignerRules = $summary.SignerRules
        PathRules = $pathRules
    }
}

function New-RiseAppControlDenyPolicy {
    <#
    .SYNOPSIS
    Maakt het tweede basisbeleid: alles toestaan behalve de verbodslijst (AllowAll plus Deny-regels en een COM-verbod).
    .DESCRIPTION
    Bijlage C van het ontwerp: opties 0, 4, 6, 19 en 20 aan. Optie 11 (die AllowAll zet) wordt weggehaald, anders
    verdwijnt Constrained Language Mode. Optie 17 staat uit, zodat niemand dit beleid kan aanvullen.
    Met -Audit komt optie 3 erbij.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $OutputPath,
        [switch] $Audit,
        [string] $BlockListPath,
        [string] $TemplatePath,
        [switch] $AllowSkeleton,
        [string] $Version = '1.0.0.0'
    )
    $template = Get-RiseCiTemplateDocument -Name AllowAll -TemplatePath $TemplatePath -AllowSkeleton:$AllowSkeleton
    $doc = $template.Document
    $blockList = Get-RiseAppControlBlockList -Path $BlockListPath

    $options = @($script:DenyBaseOptions)
    if ($Audit) { $options += $script:AuditOption }
    Set-RiseCiPolicyOptions -Doc $doc -Options $options

    $policyId = (Get-RiseAppControlPolicyId -Role DenyBase).ToString('B').ToUpperInvariant()
    $name = if ($Audit) { 'RISE-AppControl-Deny-Audit' } else { 'RISE-AppControl-Deny' }
    Set-RiseCiPolicyIdentity -Doc $doc -PolicyType 'Base Policy' -PolicyId $policyId -BasePolicyId $policyId -Name $name -InfoId ('RISE-' + $Version) -Version $Version

    $used = @{}
    foreach ($fileName in $blockList.FileNames) {
        Add-RiseCiDenyFileRule -Doc $doc -FileName $fileName -RuleId (ConvertTo-RiseCiDenyId -FileName $fileName -Used $used)
    }
    # Een verbod op COM werkt alleen in een basisbeleid (Learn). De objecten van scrrun.dll staan in de standaardlijst
    # van App Control en kunnen alleen met een expliciet verbod worden geweigerd.
    Add-RiseCiComSetting -Doc $doc -Clsids @($script:ScrrunObjects | ForEach-Object { $_.Clsid }) -Value 'false'

    $path = Save-RiseCiXml -Doc $doc -Path $OutputPath
    return [pscustomobject]@{
        Path = $path
        PolicyId = $policyId
        BasePolicyId = $policyId
        Name = $name
        Mode = $(if ($Audit) { 'audit' } else { 'enforced' })
        Options = @($options | Sort-Object -Unique)
        TemplateSource = $template.Source
        DenyRules = @($blockList.FileNames).Count
        ComDenied = @($script:ScrrunObjects | ForEach-Object { $_.Name })
    }
}

#endregion

#region Aanvulling per pakket

function Test-RiseCoveredByIdenticalFile {
    # De scan (New-CIPolicy) voegt gelijke bestanden samen tot een regel en bewaart van die regel maar een pad. Een startbestand
    # dat een identieke kopie elders in de scan heeft (bijvoorbeeld een klaargezette update in dezelfde map) staat dan niet
    # in Sources, terwijl de regel het bestand wel toestaat: de regel is op uitgever, bestandsnaam en versie, of op hash, en niet
    # op pad. Gedekt is daarom een bestand waarvoor in Sources een bestand met dezelfde naam en dezelfde SHA-256 staat. Een ander
    # bestand met dezelfde naam dekt niet.
    param(
        [Parameter(Mandatory)] [string] $ScanRoot,
        [Parameter(Mandatory)] [string] $RequiredPath,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $Sources
    )
    $root = $ScanRoot.TrimEnd('\')
    $requiredFull = Join-Path $root $RequiredPath.Replace('/', '\')
    if (-not (Test-Path -LiteralPath $requiredFull -PathType Leaf)) { return $false }
    $leaf = [System.IO.Path]::GetFileName($requiredFull)
    $requiredHash = $null
    foreach ($source in $Sources) {
        if (-not [System.IO.Path]::GetFileName($source).Equals($leaf, [StringComparison]::OrdinalIgnoreCase)) { continue }
        $sourceFull = Join-Path $root $source
        if (-not (Test-Path -LiteralPath $sourceFull -PathType Leaf)) { continue }
        if ($null -eq $requiredHash) { $requiredHash = (Get-FileHash -LiteralPath $requiredFull -Algorithm SHA256).Hash }
        if ((Get-FileHash -LiteralPath $sourceFull -Algorithm SHA256).Hash -eq $requiredHash) { return $true }
    }
    return $false
}

function Test-RiseCoverage {
    # Geeft de startbestanden en kindprocessen terug die geen regel hebben gekregen. Met -ScanRoot (de map die de scan las)
    # telt ook een identiek bestand elders in die map (zelfde naam, zelfde SHA-256); zonder -ScanRoot of als het bestand er niet
    # staat, telt alleen het pad zelf.
    param(
        [Parameter(Mandatory)] [object] $Pack,
        [Parameter(Mandatory)] [object] $Inventory,
        [Parameter(Mandatory)] [bool] $ByLeafName,
        [string] $ScanRoot = ''
    )
    $installDir = ([string] (Get-RiseOptionalProperty $Pack 'installDir' '')).TrimEnd('\')
    $required = New-Object System.Collections.Generic.List[string]
    foreach ($start in @(Get-RiseOptionalProperty $Pack 'startFiles' @())) { $required.Add([string] $start.path) }
    foreach ($child in @(Get-RiseOptionalProperty $Pack 'children' @())) {
        $path = [string] $child.path
        if ($path -match '^[A-Za-z]:\\') {
            if (-not [string]::IsNullOrEmpty($installDir) -and $path.StartsWith($installDir + '\', [StringComparison]::OrdinalIgnoreCase)) {
                $path = $path.Substring($installDir.Length + 1)
            }
            else {
                throw "Het kindproces $path staat buiten de installatiemap van het pakket."
            }
        }
        $required.Add($path)
    }
    $covered = @{}
    foreach ($source in @($Inventory.Sources)) {
        $key = if ($ByLeafName) { ([string] $source -replace '^.*\\', '').ToLowerInvariant() } else { ([string] $source).ToLowerInvariant() }
        $covered[$key] = $true
    }
    foreach ($path in $required) {
        $key = if ($ByLeafName) { ($path -replace '^.*\\', '').ToLowerInvariant() } else { $path.Replace('/', '\').ToLowerInvariant() }
        if ($covered.ContainsKey($key)) { continue }
        if (-not $ByLeafName -and -not [string]::IsNullOrEmpty($ScanRoot) -and (Test-RiseCoveredByIdenticalFile -ScanRoot $ScanRoot -RequiredPath $path -Sources @($Inventory.Sources | ForEach-Object { [string] $_ }))) { continue }
        $path
    }
}

function Test-RiseCompanionDirectory {
    # Een map die bij een pakket hoort maar buiten installDir staat: alleen onder Program Files, een echte map (geen jokerteken, geen ..) en minstens twee niveaus
    # diep, zodat 'Common Files' zelf niet kan. Geeft een korte code, of een lege tekst als de map goed is.
    param([AllowNull()] [string] $Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return 'empty' }
    if ($Path -match '[*?]') { return 'wildcard' }
    if ($Path -match '(^|\\)\.\.(\\|$)') { return 'dotdot' }
    if ($Path -cnotmatch '\A[A-Za-z0-9 _.()+\\:-]+\z') { return 'characters' }
    $rest = $null
    foreach ($root in @('C:\Program Files\', 'C:\Program Files (x86)\')) {
        if ($Path.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { $rest = $Path.Substring($root.Length).TrimEnd('\'); break }
    }
    if ($null -eq $rest) { return 'outside-program-files' }
    $segments = @($rest.Split('\'))
    if (@($segments | Where-Object { $_ -ceq '' -or $_ -ceq '.' }).Count -gt 0) { return 'segments' }
    if ($segments.Count -lt 2) { return 'too-shallow' }
    return ''
}

function Get-RiseAppControlPackCompanions {
    <#
    .SYNOPSIS
    Leest uit pack-companions.json de mappen buiten installDir die bij een pakket horen (voor het pakket -PackName). Een ongeldige regel is een fout.
    .DESCRIPTION
    Sommige programma's laden bestanden die buiten hun eigen map staan: Microsoft 365 Apps (Click-to-Run) heeft zijn client onder
    C:\Program Files\Common Files\Microsoft Shared\ClickToRun. App Control beoordeelt elke geladen DLL, dus die bestanden hebben een regel nodig in
    de aanvulling van het pakket. New-RisePackSupplemental scant de mappen die hier staan en voegt de regels toe (FilePublisher of hash, nooit de hele uitgever).
    Zonder -Path geldt pack-companions.json naast de module; ontbreekt dat bestand, dan zijn er geen mappen.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $PackName,
        [string] $Path
    )
    if ([string]::IsNullOrEmpty($Path)) {
        $Path = Join-Path $script:ModuleDirectory 'pack-companions.json'
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
    }
    $data = Read-RiseJsonFile -Path $Path
    if ([int] (Get-RiseOptionalProperty $data 'schemaVersion' 0) -ne 1) { throw 'pack-companions.json: onbekende schemaVersion.' }
    $seen = @{}
    foreach ($entry in @(Get-RiseOptionalProperty $data 'packs' @())) {
        $name = [string] (Get-RiseOptionalProperty $entry 'pack' '')
        if ($name -cnotmatch '\A[a-z][a-z0-9-]{1,38}[a-z0-9]\z') { throw "pack-companions.json: ongeldige pakketnaam '$name'." }
        $directories = @(Get-RiseOptionalProperty $entry 'directories' @())
        if ($directories.Count -gt 5) { throw "pack-companions.json: $name heeft meer dan 5 mappen." }
        foreach ($directory in $directories) {
            $text = [string] (Get-RiseOptionalProperty $directory 'path' '')
            $problem = Test-RiseCompanionDirectory -Path $text
            if ($problem) { throw "pack-companions.json: $name heeft een ongeldige map '$text' ($problem)." }
            $key = $name + '|' + $text.TrimEnd('\').ToLowerInvariant()
            if ($seen.ContainsKey($key)) { throw "pack-companions.json: de map '$text' staat dubbel bij $name." }
            $seen[$key] = $true
            if ($name -ceq $PackName) {
                [pscustomobject]@{
                    Pack = $name
                    Path = $text.TrimEnd('\')
                    Reason = [string] (Get-RiseOptionalProperty $directory 'reason' '')
                    Evidence = [string] (Get-RiseOptionalProperty $directory 'evidence' '')
                }
            }
        }
    }
}

function ConvertTo-RiseCompanionInventory {
    # Zet de bronnen (paden relatief aan de scanmap) van een inventaris om in 'companion<n>\<pad>', zodat een bestand uit een begeleidende map nooit een startbestand of
    # kindproces van het pakket (een pad relatief aan installDir) kan dekken. De regels zelf (hash, uitgever en bestandsnaam) blijven gelijk.
    param([Parameter(Mandatory)] [object] $Inventory, [Parameter(Mandatory)] [int] $Index)
    $prefix = 'companion' + $Index + '\'
    $hashes = @(@($Inventory.Hashes) | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Hash = $_.Hash; Source = $prefix + [string] $_.Source } })
    $signers = @()
    foreach ($signer in @($Inventory.Signers)) {
        $files = @(@($signer.Files) | ForEach-Object {
                [pscustomobject]@{
                    FileName = $_.FileName
                    MinimumFileVersion = $_.MinimumFileVersion
                    ProductName = [string] (Get-RiseOptionalProperty $_ 'ProductName' '')
                    Source = $prefix + [string] $_.Source
                }
            })
        $signers += [pscustomobject]@{
            Name = $signer.Name
            RootType = $signer.RootType
            RootValue = $signer.RootValue
            Publisher = $signer.Publisher
            Issuer = [string] (Get-RiseOptionalProperty $signer 'Issuer' '')
            Ekus = @(Get-RiseOptionalProperty $signer 'Ekus' @())
            Files = $files
            Source = ''
        }
    }
    return (New-RiseCiInventory -Hashes $hashes -Signers $signers -Notes @(Get-RiseOptionalProperty $Inventory 'Notes' @()))
}

function New-RisePackSupplemental {
    <#
    .SYNOPSIS
    Maakt de aanvulling van een pakket op de toegestane lijst.
    .DESCRIPTION
    Een aanvulling kan alleen toestaan. De regels volgen de bestanden van het pakket: FilePublisher (uitgever en
    bestandsnaam) waar het bestand is ondertekend, anders Hash. Nooit een regel op de hele uitgever. Elke DLL
    van een applicatie krijgt een regel, want applicatiecontrole beoordeelt elke geladen DLL. De startbestanden
    en kindprocessen van het pakket moeten een regel hebben. De scan bewaart van gelijke bestanden maar een pad; met -ScanRoot
    (bij -InstallDir die map) telt daarom ook een identiek bestand elders in de scan (zelfde naam, zelfde SHA-256) als gedekt.
    Staat het pakket in pack-companions.json, dan krijgen ook de bestanden van de daar genoemde mappen buiten installDir een regel
    (-CompanionsPath wijst een ander bestand aan; -CompanionScanner vervangt de scan, voor tests). Een map die er niet is, wordt overgeslagen
    en staat in Companions met Present false.
    COM alleen voor de objecten in pack.comObjects, en
    alleen als ze in de vaste lijst staan (-AllowedComObjects; zonder die parameter de lijst van de module, en die is
    leeg: een pakket met comObjects wordt dan geweigerd).
    Het resultaat gaat door Test-RiseAppControlSupplemental; een weigering is een fout.
    #>
    [CmdletBinding(DefaultParameterSetName = 'InstallDir')]
    param(
        [Parameter(Mandatory)] [object] $Pack,
        [Parameter(Mandatory)] [string] $BasePolicyId,
        [Parameter(Mandatory)] [string] $OutputPath,
        [Parameter(Mandatory, ParameterSetName = 'InstallDir')] [string] $InstallDir,
        [Parameter(Mandatory, ParameterSetName = 'Files')] [string[]] $Files,
        [Parameter(Mandatory, ParameterSetName = 'Inventory')] [object] $Inventory,
        [string] $ScanRoot = '',
        [string[]] $AllowedComObjects,
        [switch] $NoProductName,
        [string] $Version = '1.0.0.0',
        [string] $CompanionsPath = '',
        [scriptblock] $CompanionScanner
    )
    $packName = [string] (Get-RiseOptionalProperty $Pack 'name' '')
    if ($packName -notmatch '^[a-z][a-z0-9-]{1,38}[a-z0-9]$') { throw "Ongeldige pakketnaam: '$packName'" }
    if (@(Get-RiseOptionalProperty $Pack 'startFiles' @()).Count -eq 0) { throw "Pakket $packName heeft geen startbestanden." }
    $base = ConvertTo-RiseGuidText -Value $BasePolicyId

    $byLeaf = $false
    switch ($PSCmdlet.ParameterSetName) {
        'InstallDir' { $inventoryObject = Get-RiseCiFileInventory -Directory $InstallDir -Level FilePublisher -NoProductName:$NoProductName; $ScanRoot = $InstallDir }
        'Files' { $inventoryObject = Get-RiseCiFileInventory -Files $Files -Level FilePublisher -NoProductName:$NoProductName; $byLeaf = $true }
        'Inventory' { $inventoryObject = $Inventory }
    }
    $companionSummary = New-Object System.Collections.Generic.List[object]
    $companionIndex = 0
    foreach ($companion in @(Get-RiseAppControlPackCompanions -PackName $packName -Path $CompanionsPath)) {
        $companionIndex++
        if (-not (Test-Path -LiteralPath $companion.Path -PathType Container)) {
            [void] $companionSummary.Add([pscustomobject]@{ Path = $companion.Path; Present = $false; HashRules = 0; SignerRules = 0 })
            continue
        }
        if ($null -ne $CompanionScanner) { $extra = & $CompanionScanner $companion.Path }
        else { $extra = Get-RiseCiFileInventory -Directory $companion.Path -Level FilePublisher -NoProductName:$NoProductName }
        $extra = ConvertTo-RiseCompanionInventory -Inventory $extra -Index $companionIndex
        $inventoryObject = Merge-RiseCiInventory -Inventory @($inventoryObject, $extra)
        [void] $companionSummary.Add([pscustomobject]@{ Path = $companion.Path; Present = $true; HashRules = @($extra.Hashes).Count; SignerRules = @($extra.Signers).Count })
    }
    if (@($inventoryObject.Hashes).Count -eq 0 -and @($inventoryObject.Signers).Count -eq 0) { throw "Pakket ${packName}: geen enkel bestand kreeg een regel." }
    $missing = @(Test-RiseCoverage -Pack $Pack -Inventory $inventoryObject -ByLeafName $byLeaf -ScanRoot $ScanRoot)
    if ($missing.Count -gt 0) { throw "Pakket ${packName}: geen regel voor het startbestand of kindproces: $($missing -join ', ')" }

    $comObjects = @(Get-RiseOptionalProperty $Pack 'comObjects' @())
    # Zonder -AllowedComObjects geldt de vaste lijst van de module; die is leeg.
    if ($null -eq $AllowedComObjects) { $AllowedComObjects = @($script:AllowedComObjects) }
    $allowedList = @($AllowedComObjects | ForEach-Object { ConvertTo-RiseGuidText -Value $_ })
    foreach ($com in $comObjects) {
        $normalized = ConvertTo-RiseGuidText -Value ([string] $com)
        if ($allowedList -notcontains $normalized) { throw "Pakket ${packName}: COM-object $normalized staat niet in de vaste lijst." }
    }

    $doc = New-RiseCiSkeletonDocument -Kind Supplemental
    Set-RiseCiPolicyOptions -Doc $doc -Options $script:SupplementalOptions
    $policyId = (Get-RiseAppControlPolicyId -Role PackSupplemental -Name $packName).ToString('B').ToUpperInvariant()
    Set-RiseCiPolicyIdentity -Doc $doc -PolicyType 'Supplemental Policy' -PolicyId $policyId -BasePolicyId $base -Name ('RISE-AppControl-Pack-' + $packName) -InfoId ([string] (Get-RiseOptionalProperty $Pack 'version' $Version)) -Version $Version
    $summary = Add-RiseCiInventoryRules -Doc $doc -Inventory $inventoryObject -DisallowPublisherLevel -NoProductName:$NoProductName
    if ($comObjects.Count -gt 0) { Add-RiseCiComSetting -Doc $doc -Clsids @($comObjects | ForEach-Object { [string] $_ }) -Value 'true' }

    $path = Save-RiseCiXml -Doc $doc -Path $OutputPath
    $lint = Test-RiseAppControlSupplemental -Path $path -AllowedComObjects $AllowedComObjects -ExpectedBasePolicyId $base
    if (-not $lint.IsValid) {
        throw ("De aanvulling van pakket $packName is geweigerd door de toets:`n" + ($lint.Errors -join "`n"))
    }
    return [pscustomobject]@{
        Path = $path
        Pack = $packName
        PolicyId = $policyId
        BasePolicyId = $base
        HashRules = $summary.HashRules
        SignerRules = $summary.SignerRules
        FileRules = $summary.FileRules
        ComObjects = @($comObjects)
        Companions = $companionSummary.ToArray()
        Warnings = @($lint.Warnings)
    }
}

function Test-RiseAllowedPath {
    # Een FilePath-regel is alleen toegestaan onder Program Files. App Control kent daarnaast alleen de macro's
    # %OSDRIVE%, %WINDIR% en %SYSTEM32%; elk ander pad kan een map zijn waar een student schrijft.
    param([Parameter(Mandatory)] [string] $Path)
    $value = $Path.Trim()
    if ($value -match '\.\.') { return $false }
    if ($value -match '^[\*\?]') { return $false }
    $roots = @('C:\Program Files\', 'C:\Program Files (x86)\', '%OSDRIVE%\Program Files\', '%OSDRIVE%\Program Files (x86)\')
    foreach ($root in $roots) {
        if ($value.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
            $rest = $value.Substring($root.Length)
            return ($rest.Length -gt 0 -and $rest -notmatch '^[\*\?]')
        }
    }
    return $false
}

function Test-RiseAppControlSupplemental {
    <#
    .SYNOPSIS
    Weigert een aanvulling die de grens van de toegestane lijst verzwakt.
    .DESCRIPTION
    Geeft een object met IsValid, Errors en Warnings terug (elke regel begint met een code). Geweigerd worden: de
    opties 13, 14 en 18 en elke andere optie die een aanvulling niet kent, COM voor alle objecten (AllKeys),
    een COM-object dat niet in de vaste lijst staat (-AllowedComObjects; zonder die parameter de lijst van de module,
    en die is leeg), een COM-instelling met een provider die Learn niet noemt, een pad buiten Program Files, een regel
    op de hele uitgever, een regel op alleen een bestandsnaam of met een jokerteken, een verboden programma (shell,
    scripthost, verbodslijst), regels voor kernelmodus, een Deny-regel (een aanvulling kan alleen toestaan),
    AppSettings en ondertekenaars van beleid.
    Met -ExpectedBasePolicyId moet de aanvulling bij dat basisbeleid horen.
    #>
    [CmdletBinding(DefaultParameterSetName = 'Path')]
    param(
        [Parameter(Mandatory, Position = 0, ParameterSetName = 'Path')] [string] $Path,
        [Parameter(Mandatory, ParameterSetName = 'Xml')] [string] $Xml,
        [string[]] $AllowedComObjects,
        [string] $ExpectedBasePolicyId,
        [string] $BlockListPath,
        [switch] $ThrowOnError
    )
    $errors = New-Object System.Collections.Generic.List[string]
    $warnings = New-Object System.Collections.Generic.List[string]
    $policyId = ''
    $baseId = ''
    $policyName = ''
    $doc = $null
    try {
        if ($PSCmdlet.ParameterSetName -eq 'Path') { $doc = Read-RiseCiXml -Path $Path } else { $doc = Read-RiseCiXmlText -Xml $Xml }
    }
    catch {
        $errors.Add('xml-ongeldig: ' + $_.Exception.Message)
    }

    if ($null -ne $doc) {
        $root = $doc.DocumentElement
        if ($root.LocalName -ne 'SiPolicy' -or $root.NamespaceURI -ne $script:CiNamespace) {
            $errors.Add('xml-ongeldig: het hoofdelement is geen SiPolicy van urn:schemas-microsoft-com:sipolicy.')
        }
        else {
            if ($root.GetAttribute('PolicyType') -ne 'Supplemental Policy') { $errors.Add("geen-aanvulling: PolicyType is '$($root.GetAttribute('PolicyType'))' en niet 'Supplemental Policy'.") }
            $idNode = Get-RiseCiNode -Context $root -XPath 'ci:PolicyID'
            $baseNode = Get-RiseCiNode -Context $root -XPath 'ci:BasePolicyID'
            if ($null -ne $idNode) { $policyId = $idNode.InnerText.Trim() }
            if ($null -ne $baseNode) { $baseId = $baseNode.InnerText.Trim() }
            if ([string]::IsNullOrWhiteSpace($baseId)) { $errors.Add('geen-basis-id: BasePolicyID ontbreekt; een aanvulling hoort bij een basisbeleid.') }
            elseif ($baseId -eq $policyId) { $errors.Add('zelfde-id: PolicyID en BasePolicyID zijn gelijk.') }
            if (-not [string]::IsNullOrWhiteSpace($ExpectedBasePolicyId) -and -not [string]::IsNullOrWhiteSpace($baseId)) {
                if ((ConvertTo-RiseGuidText -Value $ExpectedBasePolicyId) -ne (ConvertTo-RiseGuidText -Value $baseId)) {
                    $errors.Add("verkeerde-basis: de aanvulling hoort bij $baseId en niet bij het verwachte basisbeleid.")
                }
            }

            foreach ($setting in (Get-RiseCiNodes -Context $root -XPath "ci:Settings/ci:Setting[@Provider='PolicyInfo'][@ValueName='Name']")) {
                $policyName = $setting.InnerText.Trim()
            }

            foreach ($option in (Get-RiseCiNodes -Context $root -XPath 'ci:Rules/ci:Rule/ci:Option')) {
                $number = ConvertTo-RiseCiOptionNumber -Name $option.InnerText
                if ($number -in 13, 14, 18) {
                    $errors.Add("optie-${number}: optie $number ($($option.InnerText.Trim())) verzwakt de grens en staat een aanvulling niet toe.")
                }
                elseif ($number -eq -1) {
                    $errors.Add("optie-onbekend: onbekende optie '$($option.InnerText.Trim())'.")
                }
                elseif ($number -notin 5, 6) {
                    $errors.Add("optie-niet-toegestaan: optie $number ($($option.InnerText.Trim())) hoort niet in een aanvulling.")
                }
            }

            # Zonder -AllowedComObjects geldt de vaste lijst van de module; die is leeg, dus geen enkel COM-object.
            if ($null -eq $AllowedComObjects) { $AllowedComObjects = @($script:AllowedComObjects) }
            $allowedCom = @($AllowedComObjects | ForEach-Object { ConvertTo-RiseGuidText -Value $_ })
            foreach ($setting in (Get-RiseCiNodes -Context $root -XPath 'ci:Settings/ci:Setting')) {
                $provider = $setting.GetAttribute('Provider')
                $key = $setting.GetAttribute('Key')
                $valueName = $setting.GetAttribute('ValueName')
                if ($provider -eq 'PolicyInfo') { continue }
                if ($valueName -ne 'EnterpriseDefinedClsId') { $errors.Add("instelling-onbekend: onbekende instelling $provider/$key/$valueName."); continue }
                if ($script:ComProviders -cnotcontains $provider) {
                    $errors.Add("com-onbekende-provider: de COM-instelling $key heeft de provider '$provider'; Learn kent alleen " + ($script:ComProviders -join ', ') + '.')
                }
                $valueNode = Get-RiseCiNode -Context $setting -XPath 'ci:Value/ci:Boolean'
                $valueText = if ($null -ne $valueNode) { $valueNode.InnerText.Trim().ToLowerInvariant() } else { '' }
                if ($key -eq 'AllKeys') {
                    $errors.Add("com-alles: COM voor alle objecten ($provider/$key) is niet toegestaan.")
                }
                elseif ($key -notmatch '^\{[0-9A-Fa-f-]{36}\}$') {
                    $errors.Add("com-onbekende-sleutel: een COM-instelling noemt geen object ($key).")
                }
                elseif ($valueText -eq 'false') {
                    $warnings.Add("com-verbod-in-aanvulling: een verbod op COM werkt alleen in een basisbeleid ($key).")
                }
                elseif ($valueText -ne 'true') {
                    $errors.Add("com-waarde: de waarde van $key is niet true of false.")
                }
                elseif ($allowedCom -notcontains (ConvertTo-RiseGuidText -Value $key)) {
                    $errors.Add("com-niet-in-lijst: COM-object $key staat niet in de vaste lijst.")
                }
            }

            $blockNames = @($script:ShellAndScriptHostNames)
            try { $blockNames += @((Get-RiseAppControlBlockList -Path $BlockListPath).FileNames) } catch { $warnings.Add('verbodslijst-niet-gelezen: ' + $_.Exception.Message) }
            $blocked = @{}
            foreach ($blockName in $blockNames) { $blocked[$blockName.ToLowerInvariant()] = $true }

            foreach ($deny in (Get-RiseCiNodes -Context $root -XPath 'ci:FileRules/ci:Deny')) {
                $errors.Add("deny-in-aanvulling: Deny-regel $($deny.GetAttribute('ID')) in een aanvulling; een aanvulling kan alleen toestaan en het effect van een Deny is niet gedocumenteerd.")
            }
            $nameAttributes = @('FileName', 'InternalName', 'FileDescription', 'ProductName', 'PackageFamilyName')
            foreach ($allow in (Get-RiseCiNodes -Context $root -XPath 'ci:FileRules/ci:Allow')) {
                $id = $allow.GetAttribute('ID')
                $hash = $allow.GetAttribute('Hash')
                $filePath = $allow.GetAttribute('FilePath')
                foreach ($attribute in $allow.Attributes) {
                    if ($attribute.Value -eq '*') { $errors.Add("allow-alles: regel $id heeft een jokerteken in $($attribute.Name)."); break }
                }
                if (-not [string]::IsNullOrEmpty($filePath)) {
                    if (-not (Test-RiseAllowedPath -Path $filePath)) { $errors.Add("pad-schrijfbaar: regel $id staat het pad '$filePath' toe; alleen paden onder Program Files zonder jokerteken aan het begin zijn toegestaan.") }
                }
                elseif (-not [string]::IsNullOrEmpty($hash)) {
                    if ($hash -notmatch '^[0-9A-Fa-f]{40}$|^[0-9A-Fa-f]{64}$') { $errors.Add("hash-ongeldig: regel $id heeft een hash van de verkeerde lengte.") }
                }
                else {
                    $hasName = $false
                    foreach ($attribute in $nameAttributes) { if (-not [string]::IsNullOrEmpty($allow.GetAttribute($attribute))) { $hasName = $true } }
                    if ($hasName) { $errors.Add("regel-op-naam: regel $id staat een bestand toe op alleen een naam, zonder hash of ondertekenaar.") }
                    else { $errors.Add("regel-leeg: regel $id heeft geen voorwaarde.") }
                }
                $fileName = $allow.GetAttribute('FileName')
                if (-not [string]::IsNullOrEmpty($fileName) -and $blocked.ContainsKey($fileName.ToLowerInvariant())) {
                    $errors.Add("verboden-programma: regel $id staat $fileName toe; dat programma staat op de verbodslijst of is een shell of scripthost.")
                }
            }

            $attribById = @{}
            foreach ($node in (Get-RiseCiNodes -Context $root -XPath 'ci:FileRules/ci:FileAttrib')) { $attribById[$node.GetAttribute('ID')] = $node }
            $signerById = @{}
            foreach ($node in (Get-RiseCiNodes -Context $root -XPath 'ci:Signers/ci:Signer')) { $signerById[$node.GetAttribute('ID')] = $node }
            $allowById = @{}
            foreach ($node in (Get-RiseCiNodes -Context $root -XPath 'ci:FileRules/ci:Allow')) { $allowById[$node.GetAttribute('ID')] = $node }

            $usedSigners = @{}
            foreach ($scenario in (Get-RiseCiNodes -Context $root -XPath 'ci:SigningScenarios/ci:SigningScenario')) {
                $scenarioValue = $scenario.GetAttribute('Value')
                $refs = @(Get-RiseCiNodes -Context $scenario -XPath 'ci:ProductSigners/ci:FileRulesRef/ci:FileRuleRef')
                $allowedSigners = @(Get-RiseCiNodes -Context $scenario -XPath 'ci:ProductSigners/ci:AllowedSigners/ci:AllowedSigner')
                $deniedSigners = @(Get-RiseCiNodes -Context $scenario -XPath 'ci:ProductSigners/ci:DeniedSigners/ci:DeniedSigner')
                if ($scenarioValue -eq '131' -and ($refs.Count -gt 0 -or $allowedSigners.Count -gt 0)) {
                    $errors.Add('kernel-scenario: regels voor kernelmodus (scenario 131) horen niet in een pakketaanvulling; een driver komt via WHQL van de basis.')
                }
                if ($deniedSigners.Count -gt 0) { $errors.Add('deny-in-aanvulling: DeniedSigners in een aanvulling.') }
                foreach ($ref in $refs) {
                    $refId = $ref.GetAttribute('RuleID')
                    if (-not $allowById.ContainsKey($refId) -and -not $attribById.ContainsKey($refId)) { $errors.Add("ref-onbekend: FileRuleRef verwijst naar $refId, dat niet bestaat.") }
                }
                foreach ($signerRef in $allowedSigners) {
                    $signerId = $signerRef.GetAttribute('SignerId')
                    $usedSigners[$signerId] = $true
                    if (-not $signerById.ContainsKey($signerId)) { $errors.Add("ref-onbekend: AllowedSigner verwijst naar $signerId, dat niet bestaat.") }
                }
            }

            foreach ($signerId in $signerById.Keys) {
                $signer = $signerById[$signerId]
                $attribRefs = @(Get-RiseCiNodes -Context $signer -XPath 'ci:FileAttribRef')
                $publisher = Get-RiseCiNode -Context $signer -XPath 'ci:CertPublisher'
                $displayName = $signer.GetAttribute('Name')
                if (-not $usedSigners.ContainsKey($signerId)) { $warnings.Add("signer-ongebruikt: ondertekenaar $signerId ($displayName) wordt nergens toegestaan.") }
                if ($attribRefs.Count -eq 0) {
                    $errors.Add("hele-uitgever: ondertekenaar $signerId ($displayName) heeft geen bestandsregel; dat staat alles van die uitgever toe.")
                }
                if ($null -eq $publisher -or [string]::IsNullOrWhiteSpace($publisher.GetAttribute('Value')) -or $publisher.GetAttribute('Value') -eq '*') {
                    $errors.Add("uitgever-ontbreekt: ondertekenaar $signerId ($displayName) heeft geen CertPublisher; dan telt elk certificaat onder dezelfde CA.")
                }
                foreach ($attribRef in $attribRefs) {
                    $attribId = $attribRef.GetAttribute('RuleID')
                    if (-not $attribById.ContainsKey($attribId)) { $errors.Add("ref-onbekend: FileAttribRef verwijst naar $attribId, dat niet bestaat."); continue }
                    $attrib = $attribById[$attribId]
                    $fileName = $attrib.GetAttribute('FileName')
                    if ([string]::IsNullOrWhiteSpace($fileName) -or $fileName -match '[\*\?]') {
                        $errors.Add("bestandsattribuut-zonder-naam: $attribId heeft geen vaste bestandsnaam; dan staat de regel meer toe dan een bestand.")
                    }
                    elseif ($fileName -ceq 'SignedScript') {
                        $errors.Add("bestandsattribuut-zonder-naam: $attribId is de plaatsvervanger voor alle ondertekende scripts van de uitgever.")
                    }
                    elseif ($blocked.ContainsKey($fileName.ToLowerInvariant())) {
                        $errors.Add("verboden-programma: $attribId staat $fileName toe; dat programma staat op de verbodslijst of is een shell of scripthost.")
                    }
                    foreach ($attribute in $attrib.Attributes) {
                        if ($attribute.Value -eq '*') { $errors.Add("allow-alles: $attribId heeft een jokerteken in $($attribute.Name)."); break }
                    }
                }
            }
            foreach ($ciSigner in (Get-RiseCiNodes -Context $root -XPath 'ci:CiSigners/ci:CiSigner')) {
                $signerId = $ciSigner.GetAttribute('SignerId')
                if (-not $signerById.ContainsKey($signerId)) { $errors.Add("ref-onbekend: CiSigner verwijst naar $signerId, dat niet bestaat.") }
            }
            if (@(Get-RiseCiNodes -Context $root -XPath 'ci:UpdatePolicySigners/ci:UpdatePolicySigner').Count -gt 0 -or @(Get-RiseCiNodes -Context $root -XPath 'ci:SupplementalPolicySigners/ci:SupplementalPolicySigner').Count -gt 0) {
                $errors.Add('beleidsondertekenaar: ondertekenaars van beleid horen niet in een aanvulling; het beleid is niet ondertekend (besluit 4).')
            }
            if ($null -ne (Get-RiseCiNode -Context $root -XPath 'ci:AppSettings')) { $errors.Add('appsettings: AppSettings horen niet in een aanvulling.') }
        }
    }

    $result = [pscustomobject]@{
        IsValid = ($errors.Count -eq 0)
        Errors = $errors.ToArray()
        Warnings = $warnings.ToArray()
        PolicyId = $policyId
        BasePolicyId = $baseId
        Name = $policyName
    }
    if ($ThrowOnError -and -not $result.IsValid) { throw ("Aanvulling geweigerd:`n" + ($result.Errors -join "`n")) }
    return $result
}

#endregion

#region Auditmodus

function Test-RiseAppControlPolicyMode {
    <#
    .SYNOPSIS
    Leest beleidsbestanden (XML) en meldt per basisbeleid 'enforced' of 'audit' (optie 3 = audit).
    .DESCRIPTION
    Een aanvulling volgt de modus van haar basisbeleid; daarvoor staat Mode op 'inherited'. Met -RequireEnforced
    faalt de functie als een beleid optie 3 heeft: een productiebouw mag optie 3 in geen van beide basisbeleiden
    hebben, en een aanvulling hoort die optie niet te kennen.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, ValueFromPipeline = $true, Position = 0)] [string[]] $Path,
        [switch] $RequireEnforced
    )
    process {
        foreach ($item in $Path) {
            $doc = Read-RiseCiXml -Path $item
            $root = $doc.DocumentElement
            $type = $root.GetAttribute('PolicyType')
            $audit = $false
            $numbers = New-Object System.Collections.Generic.List[int]
            foreach ($option in (Get-RiseCiNodes -Context $root -XPath 'ci:Rules/ci:Rule/ci:Option')) {
                $number = ConvertTo-RiseCiOptionNumber -Name $option.InnerText
                if ($number -ge 0) { $numbers.Add($number) }
                if ($number -eq $script:AuditOption) { $audit = $true }
            }
            $isBase = ($type -ne 'Supplemental Policy')
            $name = ''
            foreach ($setting in (Get-RiseCiNodes -Context $root -XPath "ci:Settings/ci:Setting[@Provider='PolicyInfo'][@ValueName='Name']")) { $name = $setting.InnerText.Trim() }
            $idNode = Get-RiseCiNode -Context $root -XPath 'ci:PolicyID'
            $mode = 'inherited'
            if ($isBase) { $mode = $(if ($audit) { 'audit' } else { 'enforced' }) }
            if ($RequireEnforced -and $audit) {
                throw "Beleid $item heeft optie 3 (auditmodus); een productiebouw mag dat niet."
            }
            [pscustomobject]@{
                Path = $item
                PolicyType = $type
                PolicyId = $(if ($null -ne $idNode) { $idNode.InnerText.Trim() } else { '' })
                Name = $name
                Mode = $mode
                Options = @($numbers | Sort-Object -Unique)
            }
        }
    }
}

#endregion

#region ConfigCI (alleen deze functies roepen de cmdlets van ConfigCI aan)

function Get-RiseWindowsPowerShellPath {
    # ConfigCI draait alleen in 64-bits Windows PowerShell 5.1. Een 32-bits proces ziet SysWOW64 en moet via SysNative.
    $windowsDirectory = $env:SystemRoot
    if ([string]::IsNullOrEmpty($windowsDirectory)) { $windowsDirectory = $env:WINDIR }
    if ([string]::IsNullOrEmpty($windowsDirectory)) { return $null }
    foreach ($relative in @('SysNative\WindowsPowerShell\v1.0\powershell.exe', 'System32\WindowsPowerShell\v1.0\powershell.exe')) {
        $candidate = Join-Path $windowsDirectory $relative
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    return $null
}

function Invoke-RiseWindowsPowerShell {
    # Voert een script uit in een kindproces van Windows PowerShell 5.1 en geeft de uitvoerregels terug.
    param([Parameter(Mandatory)] [string] $Script)
    $powershell = Get-RiseWindowsPowerShellPath
    if ($null -eq $powershell) { throw 'Windows PowerShell 5.1 is niet gevonden.' }
    $wrapped = '$ErrorActionPreference = ''Stop''; try { ' + $Script + ' } catch { [Console]::Error.WriteLine(''RISE-FOUT: '' + $_.Exception.Message); exit 1 }'
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($wrapped))
    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(& $powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded 2>&1)
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
    }
    $lines = @($output | ForEach-Object { $_.ToString() })
    if ($exitCode -ne 0) { throw ('Windows PowerShell 5.1 gaf exitcode {0}: {1}' -f $exitCode, (($lines | Select-Object -Last 5) -join ' | ')) }
    return $lines
}

function ConvertTo-RiseSingleQuoted {
    param([Parameter(Mandatory)] [string] $Value)
    return ("'" + $Value.Replace("'", "''") + "'")
}

function Test-RiseConfigCiAvailable {
    <#
    .SYNOPSIS
    $true als de module ConfigCI in (64-bits) Windows PowerShell 5.1 staat. Het antwoord blijft in het geheugen.
    #>
    [CmdletBinding()]
    param([switch] $Refresh)
    if ($null -ne $script:ConfigCiAvailable -and -not $Refresh) { return [bool] $script:ConfigCiAvailable }
    $available = $false
    if ($null -ne (Get-RiseWindowsPowerShellPath)) {
        try {
            $lines = Invoke-RiseWindowsPowerShell -Script 'if (Get-Module -ListAvailable -Name ConfigCI) { Write-Output ''RISE-CONFIGCI-AANWEZIG'' }'
            $available = (@($lines) -contains 'RISE-CONFIGCI-AANWEZIG')
        }
        catch {
            $available = $false
        }
    }
    $script:ConfigCiAvailable = $available
    return $available
}

function ConvertTo-RiseCip {
    <#
    .SYNOPSIS
    Compileert een beleidsbestand (XML) naar het binaire .cip met ConvertFrom-CIPolicy.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $XmlPath,
        [Parameter(Mandatory)] [string] $CipPath
    )
    if (-not (Test-RiseConfigCiAvailable)) { throw 'ConfigCI ontbreekt; het beleid kan hier niet worden gecompileerd.' }
    $xmlFull = [System.IO.Path]::GetFullPath($XmlPath)
    $cipFull = [System.IO.Path]::GetFullPath($CipPath)
    if (-not (Test-Path -LiteralPath $xmlFull -PathType Leaf)) { throw "Beleidsbestand ontbreekt: $xmlFull" }
    $directory = [System.IO.Path]::GetDirectoryName($cipFull)
    if (-not (Test-Path -LiteralPath $directory)) { [void] (New-Item -ItemType Directory -Path $directory -Force) }
    if (Test-Path -LiteralPath $cipFull) { Remove-Item -LiteralPath $cipFull -Force }
    [void] (Invoke-RiseWindowsPowerShell -Script ('ConvertFrom-CIPolicy -XmlFilePath ' + (ConvertTo-RiseSingleQuoted $xmlFull) + ' -BinaryFilePath ' + (ConvertTo-RiseSingleQuoted $cipFull) + ' | Out-Null'))
    if (-not (Test-Path -LiteralPath $cipFull -PathType Leaf) -or (Get-Item -LiteralPath $cipFull).Length -eq 0) { throw "Compileren gaf geen bestand: $cipFull" }
    $hash = (Get-FileHash -LiteralPath $cipFull -Algorithm SHA256).Hash
    return [pscustomobject]@{ XmlPath = $xmlFull; CipPath = $cipFull; Length = (Get-Item -LiteralPath $cipFull).Length; Sha256 = $hash }
}

function Get-RiseCiFileInventory {
    <#
    .SYNOPSIS
    Scant echte bestanden met New-CIPolicy en geeft een inventaris terug (zie New-RiseCiInventory).
    .DESCRIPTION
    -Directory scant een map. -Files kopieert de bestanden naar een tijdelijke map en scant die. Level FilePublisher
    maakt regels op uitgever en bestandsnaam waar het bestand is ondertekend en op hash waar niet. Level Hash
    maakt alleen hash-regels (voor de RISE-scripts en de RISE-shell).
    De scan gebruikt een lege catroot: dat scheelt minuten per aanroep. Een bestand dat alleen met een catalogus
    is ondertekend, krijgt daardoor hash-regels (strenger, niet losser).
    #>
    [CmdletBinding(DefaultParameterSetName = 'Directory')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Directory')] [string] $Directory,
        [Parameter(Mandatory, ParameterSetName = 'Files')] [string[]] $Files,
        [ValidateSet('FilePublisher', 'Hash')] [string] $Level = 'FilePublisher',
        [switch] $IncludeScripts,
        [switch] $NoProductName
    )
    if (-not (Test-RiseConfigCiAvailable)) { throw 'ConfigCI ontbreekt; zonder ConfigCI kunnen hashes en handtekeningen niet worden gelezen. Geef een inventaris mee.' }
    $work = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-ci-' + [guid]::NewGuid().ToString('N'))
    [void] (New-Item -ItemType Directory -Path $work)
    try {
        $emptyCatroot = Join-Path $work 'catroot'
        [void] (New-Item -ItemType Directory -Path $emptyCatroot)
        $sourceMap = $null
        if ($PSCmdlet.ParameterSetName -eq 'Directory') {
            $scanRoot = [System.IO.Path]::GetFullPath($Directory)
            if (-not (Test-Path -LiteralPath $scanRoot -PathType Container)) { throw "Map ontbreekt: $scanRoot" }
        }
        else {
            $scanRoot = Join-Path $work 'files'
            [void] (New-Item -ItemType Directory -Path $scanRoot)
            $sourceMap = @{}
            $index = 0
            foreach ($file in $Files) {
                $full = [System.IO.Path]::GetFullPath($file)
                if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { throw "Bestand ontbreekt: $full" }
                $index++
                $folder = Join-Path $scanRoot ('f{0:D3}' -f $index)
                [void] (New-Item -ItemType Directory -Path $folder)
                $copy = Join-Path $folder ([System.IO.Path]::GetFileName($full))
                Copy-Item -LiteralPath $full -Destination $copy
                # In de inventaris komt alleen de bestandsnaam, geen pad van deze machine.
                $sourceMap[$copy] = [System.IO.Path]::GetFileName($full)
            }
        }
        $xmlPath = Join-Path $work 'scan.xml'
        $parts = @(
            'New-CIPolicy', '-FilePath', (ConvertTo-RiseSingleQuoted $xmlPath), '-ScanPath', (ConvertTo-RiseSingleQuoted $scanRoot),
            '-Level', $Level
        )
        if ($Level -eq 'FilePublisher') { $parts += @('-Fallback', 'Hash') }
        $parts += @('-UserPEs', '-NoShadowCopy', '-PathToCatroot', (ConvertTo-RiseSingleQuoted $emptyCatroot), '-MultiplePolicyFormat')
        if ($IncludeScripts) { $parts += '-ScriptFileNames' } else { $parts += '-NoScript' }
        [void] (Invoke-RiseWindowsPowerShell -Script (($parts -join ' ') + ' | Out-Null'))
        if (-not (Test-Path -LiteralPath $xmlPath -PathType Leaf)) { throw 'De scan gaf geen beleidsbestand.' }
        return (ConvertFrom-RiseCiScanXml -Path $xmlPath -ScanRoot $scanRoot -SourceMap $sourceMap -NoProductName:$NoProductName)
    }
    finally {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}

#endregion

Export-ModuleMember -Function @(
    'Get-RiseAppControlPolicyId',
    'Get-RiseCiOptionName',
    'ConvertTo-RiseCiOptionNumber',
    'Get-RiseCiTemplatePath',
    'Get-RiseAppControlBlockList',
    'Get-RiseAppControlPlatformSigners',
    'Test-RiseAppControlPlatformPath',
    'Get-RiseAppControlPlatformPaths',
    'New-RiseCiInventory',
    'Merge-RiseCiInventory',
    'ConvertFrom-RiseCiScanXml',
    'New-RiseAppControlAllowPolicy',
    'New-RiseAppControlDenyPolicy',
    'New-RisePackSupplemental',
    'Get-RiseAppControlPackCompanions',
    'Test-RiseAppControlSupplemental',
    'Test-RiseAppControlPolicyMode',
    'Test-RiseConfigCiAvailable',
    'ConvertTo-RiseCip',
    'Get-RiseCiFileInventory'
)
