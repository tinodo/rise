Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Deze toets maakt de beleidsbestanden van App Control met de generators en leest ze met een eigen
# XML-lezer terug. Hij heeft ConfigCI niet nodig; de toets met ConfigCI staat in Test-AppControlConfigCi.ps1.
$policyRoot = Join-Path (Get-ImageRoot) 'policy\appcontrol'
Import-Module (Join-Path $policyRoot 'RiseAppControlPolicy.psm1') -Force
$workspace = New-TestWorkspace

$ciNamespace = 'urn:schemas-microsoft-com:sipolicy'

# Optienummers volgens Microsoft Learn (select-types-of-rules-to-create), los van de module.
$optionNumbers = @{
    'Enabled:UMCI' = 0
    'Enabled:Boot Menu Protection' = 1
    'Required:WHQL' = 2
    'Enabled:Audit Mode' = 3
    'Disabled:Flight Signing' = 4
    'Enabled:Inherit Default Policy' = 5
    'Enabled:Unsigned System Integrity Policy' = 6
    'Allowed:Debug Policy Augmented' = 7
    'Required:EV Signers' = 8
    'Enabled:Advanced Boot Options Menu' = 9
    'Enabled:Boot Audit On Failure' = 10
    'Disabled:Script Enforcement' = 11
    'Required:Enforce Store Applications' = 12
    'Enabled:Managed Installer' = 13
    'Enabled:Intelligent Security Graph Authorization' = 14
    'Enabled:Invalidate EAs on Reboot' = 15
    'Enabled:Update Policy No Reboot' = 16
    'Enabled:Allow Supplemental Policies' = 17
    'Disabled:Runtime FilePath Rule Protection' = 18
    'Enabled:Dynamic Code Security' = 19
    'Enabled:Revoked Expired As Unsigned' = 20
}
$optionNames = @{}
foreach ($key in $optionNumbers.Keys) { $optionNames[[int] $optionNumbers[$key]] = [string] $key }

function Get-PolicyDocument {
    param([Parameter(Mandatory)] [string] $Path)
    $doc = New-Object System.Xml.XmlDocument
    $doc.Load($Path)
    return $doc
}

function Select-PolicyNodes {
    # Geeft de knopen een voor een terug; wikkel de aanroep in @() voor een array.
    param(
        [Parameter(Mandatory)] [System.Xml.XmlDocument] $Doc,
        [Parameter(Mandatory)] [string] $XPath
    )
    $manager = New-Object System.Xml.XmlNamespaceManager($Doc.NameTable)
    $manager.AddNamespace('ci', $ciNamespace)
    foreach ($node in $Doc.SelectNodes($XPath, $manager)) { $node }
}

function Get-PolicyText {
    param(
        [Parameter(Mandatory)] [System.Xml.XmlDocument] $Doc,
        [Parameter(Mandatory)] [string] $XPath
    )
    $nodes = @(Select-PolicyNodes -Doc $Doc -XPath $XPath)
    if ($nodes.Count -ne 1) { throw "Verwachtte een knoop voor $XPath en kreeg er $($nodes.Count)." }
    return $nodes[0].InnerText.Trim().Trim('{', '}').ToLowerInvariant()
}

function Add-PolicyElement {
    param(
        [Parameter(Mandatory)] [System.Xml.XmlDocument] $Doc,
        [Parameter(Mandatory)] [string] $ParentXPath,
        [Parameter(Mandatory)] [string] $Name,
        [hashtable] $Attributes = @{},
        [string] $Text
    )
    $parent = @(Select-PolicyNodes -Doc $Doc -XPath $ParentXPath)[0]
    $element = $Doc.CreateElement($Name, $ciNamespace)
    foreach ($key in $Attributes.Keys) { $element.SetAttribute([string] $key, [string] $Attributes[$key]) }
    if ($Text) { $element.InnerText = $Text }
    [void] $parent.AppendChild($element)
    return $element
}

$userRefsPath = "/ci:SiPolicy/ci:SigningScenarios/ci:SigningScenario[@Value='12']/ci:ProductSigners/ci:FileRulesRef"

function Add-PolicyOption {
    param([System.Xml.XmlDocument] $Doc, [string] $Name)
    $rule = Add-PolicyElement -Doc $Doc -ParentXPath '/ci:SiPolicy/ci:Rules' -Name 'Rule'
    $option = $Doc.CreateElement('Option', $ciNamespace)
    $option.InnerText = $Name
    [void] $rule.AppendChild($option)
}

function Add-PolicyFileRule {
    # Voegt een Allow- of Deny-regel toe en verwijst ernaar in het scenario voor gebruikersmodus.
    param([System.Xml.XmlDocument] $Doc, [string] $Kind, [hashtable] $Attributes)
    [void] (Add-PolicyElement -Doc $Doc -ParentXPath '/ci:SiPolicy/ci:FileRules' -Name $Kind -Attributes $Attributes)
    [void] (Add-PolicyElement -Doc $Doc -ParentXPath $userRefsPath -Name 'FileRuleRef' -Attributes @{ RuleID = $Attributes['ID'] })
}

function Add-PolicyComSetting {
    param([System.Xml.XmlDocument] $Doc, [string] $Provider, [string] $Key, [string] $Value)
    $setting = Add-PolicyElement -Doc $Doc -ParentXPath '/ci:SiPolicy/ci:Settings' -Name 'Setting' -Attributes @{ Provider = $Provider; Key = $Key; ValueName = 'EnterpriseDefinedClsId' }
    $valueElement = $Doc.CreateElement('Value', $ciNamespace)
    $boolean = $Doc.CreateElement('Boolean', $ciNamespace)
    $boolean.InnerText = $Value
    [void] $valueElement.AppendChild($boolean)
    [void] $setting.AppendChild($valueElement)
}

function Remove-PolicyNodes {
    param([System.Xml.XmlDocument] $Doc, [string] $XPath)
    foreach ($node in @(Select-PolicyNodes -Doc $Doc -XPath $XPath)) { [void] $node.ParentNode.RemoveChild($node) }
}

function Set-PolicyAttribute {
    param([System.Xml.XmlDocument] $Doc, [string] $XPath, [string] $Name, [string] $Value)
    foreach ($node in @(Select-PolicyNodes -Doc $Doc -XPath $XPath)) { $node.SetAttribute($Name, $Value) }
}

function Add-PolicyKernelReference {
    # Een verwijzing naar een bestaande regel in het scenario voor kernelmodus (131).
    param([System.Xml.XmlDocument] $Doc)
    $ruleId = @(Select-PolicyNodes -Doc $Doc -XPath '//ci:FileRules/ci:Allow[@Hash]')[0].GetAttribute('ID')
    $kernelPath = "/ci:SiPolicy/ci:SigningScenarios/ci:SigningScenario[@Value='131']/ci:ProductSigners"
    [void] (Add-PolicyElement -Doc $Doc -ParentXPath $kernelPath -Name 'FileRulesRef')
    [void] (Add-PolicyElement -Doc $Doc -ParentXPath ($kernelPath + '/ci:FileRulesRef') -Name 'FileRuleRef' -Attributes @{ RuleID = $ruleId })
}

function Get-PolicyOptions {
    param([Parameter(Mandatory)] [string] $Path)
    $doc = Get-PolicyDocument -Path $Path
    $numbers = @()
    foreach ($node in (Select-PolicyNodes -Doc $doc -XPath '/ci:SiPolicy/ci:Rules/ci:Rule/ci:Option')) {
        $name = $node.InnerText.Trim()
        if (-not $optionNumbers.ContainsKey($name)) { throw "Onbekende optie in het beleid: $name" }
        $numbers += [int] $optionNumbers[$name]
    }
    return (@($numbers | Sort-Object) -join ',')
}

function New-TemplateFile {
    # Een zelf geschreven sjabloon, met bewust te veel opties, zodat de toets ziet dat de generator ze weghaalt.
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [int[]] $Options,
        [switch] $AllowAll
    )
    $rules = (($Options | ForEach-Object { '    <Rule><Option>' + $optionNames[[int] $_] + '</Option></Rule>' }) -join "`n")
    $fileRules = ''
    $signers = ''
    $user = ''
    $kernel = ''
    $settings = '<Settings />'
    if ($AllowAll) {
        $fileRules = '<Allow ID="ID_ALLOW_A_1" FileName="*" /><Allow ID="ID_ALLOW_A_2" FileName="*" />'
        $kernel = '<FileRulesRef><FileRuleRef RuleID="ID_ALLOW_A_1" /></FileRulesRef>'
        $user = '<FileRulesRef><FileRuleRef RuleID="ID_ALLOW_A_2" /></FileRulesRef>'
        $settings = '<Settings><Setting Provider="AllHostIds" Key="AllKeys" ValueName="EnterpriseDefinedClsId"><Value><Boolean>true</Boolean></Value></Setting></Settings>'
    }
    else {
        $signers = '<Signer ID="ID_SIGNER_TEMPLATE_1" Name="Ondertekenaar uit het sjabloon"><CertRoot Type="TBS" Value="' + ('EF' * 32) + '" /><CertPublisher Value="Sjabloon" /></Signer>'
        $user = '<AllowedSigners><AllowedSigner SignerId="ID_SIGNER_TEMPLATE_1" /></AllowedSigners>'
    }
    $text = @'
<?xml version="1.0" encoding="utf-8"?>
<SiPolicy xmlns="urn:schemas-microsoft-com:sipolicy" PolicyType="Base Policy">
  <VersionEx>10.0.0.0</VersionEx>
  <PlatformID>{2E07F7E4-194C-4D20-B7C9-6F44A6C5A234}</PlatformID>
  <Rules>
@RULES@
  </Rules>
  <EKUs />
  <FileRules>@FILERULES@</FileRules>
  <Signers>@SIGNERS@</Signers>
  <SigningScenarios>
    <SigningScenario Value="131" ID="ID_SIGNINGSCENARIO_DRIVERS_1" FriendlyName="Kernel"><ProductSigners>@KERNEL@</ProductSigners></SigningScenario>
    <SigningScenario Value="12" ID="ID_SIGNINGSCENARIO_WINDOWS" FriendlyName="User"><ProductSigners>@USER@</ProductSigners></SigningScenario>
  </SigningScenarios>
  <UpdatePolicySigners />
  <CiSigners />
  <HvciOptions>0</HvciOptions>
  @SETTINGS@
</SiPolicy>
'@
    $text = $text.Replace('@RULES@', $rules).Replace('@FILERULES@', $fileRules).Replace('@SIGNERS@', $signers)
    $text = $text.Replace('@KERNEL@', $kernel).Replace('@USER@', $user).Replace('@SETTINGS@', $settings)
    Set-Content -LiteralPath $Path -Value $text -Encoding UTF8
}

function Get-FileSha256 {
    param([Parameter(Mandatory)] [string] $Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Get-NameGuid {
    # Een eigen uitwerking van een GUID op naam (SHA-1, versie 5), om de module te controleren.
    param([Parameter(Mandatory)] [string] $Name)
    $sha1 = [System.Security.Cryptography.SHA1]::Create()
    $hash = $sha1.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Name))
    $sha1.Dispose()
    $bytes = New-Object byte[] 16
    [Array]::Copy($hash, 0, $bytes, 0, 16)
    $bytes[6] = [byte](($bytes[6] -band 0x0F) -bor 0x50)
    $bytes[8] = [byte](($bytes[8] -band 0x3F) -bor 0x80)
    $hex = -join ($bytes | ForEach-Object { $_.ToString('x2') })
    return [guid]::Parse(('{0}-{1}-{2}-{3}-{4}' -f $hex.Substring(0, 8), $hex.Substring(8, 4), $hex.Substring(12, 4), $hex.Substring(16, 4), $hex.Substring(20, 12)))
}

# Sjablonen die we zelf schrijven: precies de vorm van DefaultWindows_Enforced en AllowAll, met extra opties.
$defaultTemplate = Join-Path $workspace 'default-template.xml'
$allowAllTemplate = Join-Path $workspace 'allowall-template.xml'
New-TemplateFile -Path $defaultTemplate -Options @(0, 3, 5, 6, 9, 11, 13, 14, 16, 17, 18, 19, 20)
New-TemplateFile -Path $allowAllTemplate -Options @(3, 6, 11, 17, 18) -AllowAll

# Een RISE-inventaris en een inventaris voor een pakket, zonder ConfigCI.
$riseHash = ('AB' * 32)
$riseInventory = New-RiseCiInventory -Hashes @(
    [pscustomobject]@{ Name = 'rise-check.ps1 Hash Sha256'; Hash = $riseHash; Source = 'rise-check.ps1' }
    [pscustomobject]@{ Name = 'RiseShell.exe Hash Sha256'; Hash = ('CD' * 32); Source = 'RiseShell.exe' }
)
$packInventory = New-RiseCiInventory -Hashes @(
    [pscustomobject]@{ Name = 'app.exe Hash Sha256'; Hash = ('12' * 32); Source = 'app.exe' }
    [pscustomobject]@{ Name = 'helper.exe Hash Sha256'; Hash = ('34' * 32); Source = 'bin\helper.exe' }
) -Signers @(
    [pscustomobject]@{
        Name = 'Test CA'; RootType = 'TBS'; RootValue = ('56' * 32); Publisher = 'CN=Test Uitgever, O=Test, C=NL'
        Issuer = ''; Ekus = @(); Source = ''
        Files = @([pscustomobject]@{ FileName = 'lib.dll'; MinimumFileVersion = '1.0.0.0'; ProductName = 'Test Product'; Source = 'lib.dll' })
    }
)
$demoPack = @{
    name = 'demo-pack'
    version = '1.0.0'
    installDir = 'C:\Program Files\Demo'
    startFiles = @(@{ path = 'app.exe' })
    children = @(@{ path = 'bin\helper.exe' })
}

try {
    Invoke-ImageTest -Name 'Toegestane lijst: precies de opties van bijlage C, ook als het sjabloon er meer heeft' -Action {
        $path = Join-Path $workspace 'allow-enforced.xml'
        $result = New-RiseAppControlAllowPolicy -OutputPath $path -TemplatePath $defaultTemplate `
            -AllowUnresolvedPlatformSigners -RiseFileInventory $riseInventory
        Assert-Equal '0,4,6,10,12,16,17,19,20' (Get-PolicyOptions -Path $path) 'opties van de toegestane lijst'
        Assert-Equal 'enforced' $result.Mode 'modus'
        $options = (Get-PolicyOptions -Path $path) -split ','
        foreach ($forbidden in '3', '11', '13', '14', '18') {
            Assert-True ($options -notcontains $forbidden) "optie $forbidden hoort er niet in"
        }
        $doc = Get-PolicyDocument -Path $path
        Assert-Equal 'Base Policy' $doc.DocumentElement.GetAttribute('PolicyType') 'basisbeleid'
        Assert-Equal 1 @(Select-PolicyNodes -Doc $doc -XPath "//ci:Signer[@ID='ID_SIGNER_TEMPLATE_1']").Count 'de regels van het sjabloon blijven staan'
    }

    Invoke-ImageTest -Name 'Verbodsbasis: precies de opties van bijlage C, zonder 11 en zonder 17' -Action {
        $path = Join-Path $workspace 'deny-enforced.xml'
        $result = New-RiseAppControlDenyPolicy -OutputPath $path -TemplatePath $allowAllTemplate
        Assert-Equal '0,4,6,19,20' (Get-PolicyOptions -Path $path) 'opties van de verbodsbasis'
        $options = (Get-PolicyOptions -Path $path) -split ','
        foreach ($forbidden in '3', '11', '17', '18') {
            Assert-True ($options -notcontains $forbidden) "optie $forbidden hoort er niet in"
        }
        Assert-Equal 'enforced' $result.Mode 'modus'
    }

    Invoke-ImageTest -Name 'Auditvariant: optie 3 komt alleen in de auditversies en verder blijft alles gelijk' -Action {
        $allowAudit = Join-Path $workspace 'allow-audit.xml'
        $denyAudit = Join-Path $workspace 'deny-audit.xml'
        $allowEnforced = Join-Path $workspace 'allow-enforced.xml'
        $denyEnforced = Join-Path $workspace 'deny-enforced.xml'
        $null = New-RiseAppControlAllowPolicy -OutputPath $allowAudit -TemplatePath $defaultTemplate -Audit
        $null = New-RiseAppControlDenyPolicy -OutputPath $denyAudit -TemplatePath $allowAllTemplate -Audit
        Assert-Equal '0,3,4,6,10,12,16,17,19,20' (Get-PolicyOptions -Path $allowAudit) 'auditversie van de toegestane lijst'
        Assert-Equal '0,3,4,6,19,20' (Get-PolicyOptions -Path $denyAudit) 'auditversie van de verbodsbasis'
        Assert-True (((Get-PolicyOptions -Path $allowEnforced) -split ',') -notcontains '3') 'gehandhaafde toegestane lijst zonder optie 3'
        Assert-True (((Get-PolicyOptions -Path $denyEnforced) -split ',') -notcontains '3') 'gehandhaafde verbodsbasis zonder optie 3'
    }

    Invoke-ImageTest -Name 'Test-RiseAppControlPolicyMode meldt enforced of audit per basisbeleid en weigert audit in een productiebouw' -Action {
        $modes = @(Test-RiseAppControlPolicyMode -Path @(
                (Join-Path $workspace 'allow-enforced.xml'), (Join-Path $workspace 'deny-enforced.xml'),
                (Join-Path $workspace 'allow-audit.xml'), (Join-Path $workspace 'deny-audit.xml')))
        Assert-Equal 'enforced,enforced,audit,audit' (($modes | ForEach-Object { $_.Mode }) -join ',') 'modus per beleid'
        $production = @(Test-RiseAppControlPolicyMode -Path @((Join-Path $workspace 'allow-enforced.xml'), (Join-Path $workspace 'deny-enforced.xml')) -RequireEnforced)
        Assert-Equal 2 $production.Count 'een productiebouw zonder optie 3 slaagt'
        Assert-Throws -Action { Test-RiseAppControlPolicyMode -Path (Join-Path $workspace 'allow-audit.xml') -RequireEnforced } `
            -Pattern 'optie 3' -Message 'audit in een productiebouw (toegestane lijst)'
        Assert-Throws -Action { Test-RiseAppControlPolicyMode -Path (Join-Path $workspace 'deny-audit.xml') -RequireEnforced } `
            -Pattern 'optie 3' -Message 'audit in een productiebouw (verbodsbasis)'
    }

    Invoke-ImageTest -Name 'Een gehandhaafde toegestane lijst weigert zonder platformonderdelen of RISE-bestanden; de auditversie niet' -Action {
        $path = Join-Path $workspace 'allow-refused.xml'
        # Een bestand waarin elk onderdeel nog niet vastgesteld is (de toestand van voor de auditronde).
        $unresolvedFile = Join-Path $workspace 'signers-unresolved.json'
        $document = [System.IO.File]::ReadAllText((Join-Path $policyRoot 'platform-signers.json')) | ConvertFrom-Json
        foreach ($entry in $document.entries) { $entry.status = 'niet vastgesteld; test' }
        Set-Content -LiteralPath $unresolvedFile -Value ($document | ConvertTo-Json -Depth 10) -Encoding UTF8
        Assert-Throws -Action { New-RiseAppControlAllowPolicy -OutputPath $path -TemplatePath $defaultTemplate -RiseFileInventory $riseInventory -PlatformSignersPath $unresolvedFile } `
            -Pattern 'proef 2' -Message 'onopgeloste platformonderdelen'
        Assert-Throws -Action { New-RiseAppControlAllowPolicy -OutputPath $path -TemplatePath $defaultTemplate -AllowUnresolvedPlatformSigners } `
            -Pattern 'RISE' -Message 'zonder RISE-bestanden'
        Assert-True (-not (Test-Path -LiteralPath $path)) 'een geweigerd beleid laat geen bestand achter'
        $audit = New-RiseAppControlAllowPolicy -OutputPath $path -TemplatePath $defaultTemplate -Audit -PlatformSignersPath $unresolvedFile
        Assert-Equal 'audit' $audit.Mode 'een auditversie mag zonder'
        Assert-Equal 9 $audit.PlatformSignersUnresolved.Count 'de onopgeloste onderdelen worden gemeld'
        Assert-Equal 0 $audit.PathRules 'een onderdeel dat niet vastgesteld is, geeft geen pad-regel'
        # Met de echte gegevens is niets onopgelost: een gehandhaafde bouw slaagt.
        $real = New-RiseAppControlAllowPolicy -OutputPath $path -TemplatePath $defaultTemplate -RiseFileInventory $riseInventory
        Assert-Equal 'enforced' $real.Mode 'met de vastgestelde platformonderdelen slaagt een gehandhaafde bouw'
        Assert-Equal 0 $real.PlatformSignersUnresolved.Count 'niets onopgelost'
    }

    Invoke-ImageTest -Name 'Platformonderdelen: de echte gegevens (vastgesteld, gedekt) en een vastgesteld onderdeel wordt een regel; een ondertekenaar zonder bestanden en een gedekt onderdeel met een regel worden geweigerd' -Action {
        $signers = @(Get-RiseAppControlPlatformSigners)
        Assert-Equal 'azure-guest-agent,azure-extension-handlers,azure-extension-handlers-libraries,azure-run-command-v1,windows-installer-custom-actions,avd-agent,avd-boot-loader,avd-sxs-network-stack,avd-geneva-agent' (@($signers | ForEach-Object { $_.Id }) -join ',') 'de onderdelen van het gegevensbestand'
        foreach ($signer in $signers) {
            Assert-True $signer.IsResolved "$($signer.Id) is opgelost"
            if ($signer.Id -like 'avd-*') {
                Assert-True ($signer.IsCovered -and $signer.Status -like 'gedekt*' -and $null -eq $signer.Signer -and @($signer.Paths).Count -eq 0) "$($signer.Id) is gedekt: DefaultWindows staat het al toe, dus geen regel"
            }
            else {
                Assert-True ((-not $signer.IsCovered) -and $signer.Status -like 'vastgesteld*') "$($signer.Id) is vastgesteld"
            }
            if ($null -ne $signer.Signer) { Assert-True (@($signer.Signer.Files).Count -ge 1) "$($signer.Id): een ondertekenaar heeft bestanden (nooit de hele uitgever)" }
        }
        $handlers = $signers | Where-Object { $_.Id -eq 'azure-extension-handlers' }
        Assert-Equal 'Microsoft Code Signing PCA 2024' $handlers.Signer.Name 'de CA van de Run Command-handler'
        Assert-Equal 'ExtensionEventLogger.dll,RunCommandHandler.Common.dll,RunCommandHandler.exe,Utils.dll' (@($handlers.Signer.Files | ForEach-Object { $_.FileName }) -join ',') 'de bestanden van de Run Command-handler'
        Assert-True (@($handlers.Signer.Files | Where-Object { $_.MinimumFileVersion -ne '2.8.6.542' -or $_.ProductName -ne '' }).Count -eq 0) 'minimumversie 2.8.6.542 en geen productnaam'
        $libraries = $signers | Where-Object { $_.Id -eq 'azure-extension-handlers-libraries' }
        Assert-Equal 'Azure RSA Public Services Code Signing PCA' $libraries.Signer.Name 'de tweede CA'
        Assert-Equal 'Microsoft.Azure.Storage.Blob.dll,Microsoft.Azure.Storage.Common.dll,Newtonsoft.Json.dll' (@($libraries.Signer.Files | ForEach-Object { $_.FileName }) -join ',') 'de bibliotheken van de handler'
        Assert-Equal 8 @($signers | Where-Object { @($_.Paths).Count -gt 0 } | ForEach-Object { @($_.Paths) }).Count 'acht pad-regels'
        # De aangepaste acties van Windows Installer (de MSI's van de AVD-agent): twee smalle pad-regels onder Windows\Installer, geen ondertekenaar en nooit de hele map.
        $installerActions = $signers | Where-Object { $_.Id -eq 'windows-installer-custom-actions' }
        Assert-Equal '%OSDRIVE%\Windows\Installer\MSI*.tmp|%OSDRIVE%\Windows\Installer\MSI*.tmp-*\*' (@($installerActions.Paths) -join '|') 'MSI*.tmp en de mappen MSI*.tmp-N met alles eronder, niet Windows\Installer\*'
        Assert-True ($null -eq $installerActions.Signer -and $installerActions.Status -like 'vastgesteld*' -and $installerActions.Status -match 'NIET gemeten') 'vastgesteld, zonder ondertekenaar, en de status zegt wat niet gemeten is'
        # De oorspronkelijke Run Command-extensie: drie ongetekende bestanden op pad, per bestandsnaam (nooit de hele map) en zonder ondertekenaar. Status vastgesteld (anders maakt de generator geen regel), de zekerheid staat in de tekst.
        $runCommandV1 = $signers | Where-Object { $_.Id -eq 'azure-run-command-v1' }
        Assert-Equal 'ExtensionEventLogger.dll,Newtonsoft.Json.dll,RunCommandExtension.exe' (@($runCommandV1.Paths | ForEach-Object { ($_ -split '\\')[-1] }) -join ',') 'de drie bestanden van de oorspronkelijke Run Command-extensie'
        Assert-True ($null -eq $runCommandV1.Signer -and (@($runCommandV1.Paths | Where-Object { $_ -cnotmatch '^%OSDRIVE%\\Packages\\Plugins\\Microsoft\.CPlat\.Core\.RunCommandWindows\\\*\\[A-Za-z.]+$' }).Count -eq 0)) 'per bestandsnaam onder RunCommandWindows (niet RunCommandHandlerWindows) met een jokerteken voor de versiemap, geen hele map'
        Assert-True ($runCommandV1.Status -match 'AFGELEID' -and $runCommandV1.Status -match 'auditronde met deze lijst') 'de status zegt dat het afgeleid is en wat het bevestigt'

        $json = @{
            schemaVersion = 1
            entries = @(
                @{
                    id = 'test-agent'; onderdeel = 'Testagent'; status = 'vastgesteld: test'
                    signer = @{
                        name = 'Test CA'; publisher = 'CN=Test Agent, O=Test, C=NL'
                        certRoot = @{ type = 'TBS'; value = ('78' * 32) }
                        files = @(@{ fileName = 'agent.exe'; minimumFileVersion = '2.0.0.0' })
                    }
                }
                @{ id = 'test-gedekt'; onderdeel = 'Testonderdeel dat Windows al toestaat'; status = 'gedekt: test' }
            )
        } | ConvertTo-Json -Depth 8
        $signersPath = Join-Path $workspace 'signers-test.json'
        Set-Content -LiteralPath $signersPath -Value $json -Encoding UTF8
        $resolved = @(Get-RiseAppControlPlatformSigners -Path $signersPath)
        Assert-Equal 2 @($resolved | Where-Object { $_.IsResolved }).Count 'beide onderdelen zijn opgelost'

        $path = Join-Path $workspace 'allow-signers.xml'
        $result = New-RiseAppControlAllowPolicy -OutputPath $path -TemplatePath $defaultTemplate -PlatformSignersPath $signersPath -RiseFileInventory $riseInventory
        Assert-Equal 'enforced' $result.Mode 'met alle onderdelen opgelost mag een gehandhaafde bouw'
        Assert-Equal 'test-agent' ($result.PlatformSignersApplied -join ',') 'alleen het vastgestelde onderdeel krijgt een regel'
        Assert-Equal 'test-gedekt' ($result.PlatformSignersCovered -join ',') 'het gedekte onderdeel staat apart'
        $doc = Get-PolicyDocument -Path $path
        $agent = @(Select-PolicyNodes -Doc $doc -XPath "//ci:Signer[@Name='Test CA']")
        Assert-Equal 1 $agent.Count 'de ondertekenaar van de agent staat in het beleid'
        Assert-Equal 1 @(Select-PolicyNodes -Doc $doc -XPath "//ci:Signer[@Name='Test CA']/ci:FileAttribRef").Count 'de agent heeft een regel op bestandsnaam'
        Assert-Equal 1 @(Select-PolicyNodes -Doc $doc -XPath '//ci:CiSigners/ci:CiSigner').Count 'elke ondertekenaar van gebruikersmodus staat ook in CiSigners'
        $hashes = @(Select-PolicyNodes -Doc $doc -XPath '//ci:FileRules/ci:Allow[@Hash]' | ForEach-Object { $_.GetAttribute('Hash') })
        Assert-True ($hashes -contains $riseHash.ToUpperInvariant()) 'het RISE-script staat op hash in het beleid'

        $incomplete = Join-Path $workspace 'signers-incomplete.json'
        Set-Content -LiteralPath $incomplete -Encoding UTF8 -Value (@{
                schemaVersion = 1
                entries = @(@{ id = 'half'; status = 'vastgesteld: test'; signer = @{ name = 'X'; publisher = ''; certRoot = @{ type = 'TBS'; value = 'AB' }; files = @() } })
            } | ConvertTo-Json -Depth 8)
        Assert-Throws -Action { Get-RiseAppControlPlatformSigners -Path $incomplete } -Pattern 'onvolledig' -Message 'een onvolledige ondertekenaar'
        # Een ondertekenaar zonder bestanden zou de hele uitgever toestaan (Microsoft Code Signing PCA 2024 tekent ook PsExec en ProcDump): geweigerd.
        $whole = Join-Path $workspace 'signers-whole.json'
        Set-Content -LiteralPath $whole -Encoding UTF8 -Value (@{
                schemaVersion = 1
                entries = @(@{ id = 'heel'; status = 'vastgesteld: test'; signer = @{ name = 'Test CA 2'; publisher = 'CN=Test Updater, O=Test, C=NL'; certRoot = @{ type = 'TBS'; value = ('9A' * 32) }; files = @() } })
            } | ConvertTo-Json -Depth 8)
        Assert-Throws -Action { Get-RiseAppControlPlatformSigners -Path $whole } -Pattern 'zonder files.*PsExec' -Message 'een ondertekenaar zonder bestanden'
        $coveredWithRule = Join-Path $workspace 'signers-covered-rule.json'
        Set-Content -LiteralPath $coveredWithRule -Encoding UTF8 -Value (@{
                schemaVersion = 1
                entries = @(@{ id = 'dubbel'; status = 'gedekt: test'; paths = @('%OSDRIVE%\WindowsAzure\GuestAgent_*\*') })
            } | ConvertTo-Json -Depth 8)
        Assert-Throws -Action { Get-RiseAppControlPlatformSigners -Path $coveredWithRule } -Pattern 'gedekt.*geen regel' -Message 'een gedekt onderdeel met een pad-regel'
    }

    Invoke-ImageTest -Name 'Pad-regels in de toegestane lijst: een Allow met FilePath per patroon voor gebruikersmodus, vaste volgorde en bytes, nooit optie 18, alleen onder WindowsAzure, Packages\Plugins en Windows\Installer' -Action {
        $path = Join-Path $workspace 'allow-paths.xml'
        $result = New-RiseAppControlAllowPolicy -OutputPath $path -TemplatePath $defaultTemplate -RiseFileInventory $riseInventory
        Assert-Equal 8 $result.PathRules 'acht pad-regels: de agent (2), de Entra-extensie (1), de oorspronkelijke Run Command-extensie (3) en de aangepaste acties van Windows Installer (2)'
        Assert-Equal 2 $result.SignerRules 'twee ondertekenaarsregels: de Run Command-handler en zijn bibliotheken'
        Assert-Equal 'avd-agent,avd-boot-loader,avd-sxs-network-stack,avd-geneva-agent' ($result.PlatformSignersCovered -join ',') 'de gedekte onderdelen krijgen geen regel'
        Assert-Equal '0,4,6,10,12,16,17,19,20' (Get-PolicyOptions -Path $path) 'de opties blijven die van bijlage C: optie 18 (Runtime FilePath Rule Protection uit) staat er nooit bij'
        $doc = Get-PolicyDocument -Path $path
        $rules = @(Select-PolicyNodes -Doc $doc -XPath '//ci:FileRules/ci:Allow[@FilePath]')
        Assert-Equal '%OSDRIVE%\Packages\Plugins\Microsoft.Azure.ActiveDirectory.AADLoginForWindows\*\AADLoginForWindowsHandler.exe|%OSDRIVE%\Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows\*\ExtensionEventLogger.dll|%OSDRIVE%\Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows\*\Newtonsoft.Json.dll|%OSDRIVE%\Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows\*\RunCommandExtension.exe|%OSDRIVE%\Windows\Installer\MSI*.tmp|%OSDRIVE%\Windows\Installer\MSI*.tmp-*\*|%OSDRIVE%\WindowsAzure\GuestAgent_*\*|%OSDRIVE%\WindowsAzure\SecAgent\WaSecAgentProv.exe' (@($rules | ForEach-Object { $_.GetAttribute('FilePath') }) -join '|') 'de patronen, gesorteerd'
        Assert-Equal 'ID_ALLOW_RISE_PATH_1,ID_ALLOW_RISE_PATH_2,ID_ALLOW_RISE_PATH_3,ID_ALLOW_RISE_PATH_4,ID_ALLOW_RISE_PATH_5,ID_ALLOW_RISE_PATH_6,ID_ALLOW_RISE_PATH_7,ID_ALLOW_RISE_PATH_8' (@($rules | ForEach-Object { $_.GetAttribute('ID') }) -join ',') 'vaste id''s'
        foreach ($rule in $rules) {
            $id = $rule.GetAttribute('ID')
            Assert-Equal 1 @(Select-PolicyNodes -Doc $doc -XPath ("//ci:SigningScenario[@Value='12']/ci:ProductSigners/ci:FileRulesRef/ci:FileRuleRef[@RuleID='" + $id + "']")).Count "$id staat in het scenario voor gebruikersmodus (12)"
            Assert-Equal 0 @(Select-PolicyNodes -Doc $doc -XPath ("//ci:SigningScenario[@Value='131']//ci:FileRuleRef[@RuleID='" + $id + "']")).Count "$id staat niet in het scenario voor kernelmodus (131): FilePath geldt alleen voor gebruikersmodus"
        }
        foreach ($rule in $rules) { Assert-True ($rule.GetAttribute('FilePath') -cmatch '^%OSDRIVE%\\(WindowsAzure\\|Packages\\Plugins\\|Windows\\Installer\\MSI)') 'alleen onder WindowsAzure, Packages\Plugins en Windows\Installer\MSI*' }
        # De platformondertekenaars zijn FilePublisher-regels: elke heeft bestanden en geen enkele staat voor de hele uitgever.
        $platformSigners = @(Select-PolicyNodes -Doc $doc -XPath "//ci:Signer[@Name='Microsoft Code Signing PCA 2024' or @Name='Azure RSA Public Services Code Signing PCA']")
        Assert-Equal 2 $platformSigners.Count 'de twee CA''s van de Run Command-handler'
        foreach ($signer in $platformSigners) {
            Assert-True (@(Select-PolicyNodes -Doc $doc -XPath ("//ci:Signer[@ID='" + $signer.GetAttribute('ID') + "']/ci:FileAttribRef")).Count -ge 3) ($signer.GetAttribute('Name') + ': een regel op bestandsnaam per bestand')
        }
        $attributes = @(Select-PolicyNodes -Doc $doc -XPath '//ci:FileRules/ci:FileAttrib')
        Assert-Equal 7 $attributes.Count 'zeven bestanden: vier van de handler en drie bibliotheken'
        Assert-True (@($attributes | Where-Object { $_.GetAttribute('MinimumFileVersion') -eq '' -or $_.HasAttribute('ProductName') }).Count -eq 0) 'elke regel heeft een minimumversie en geen productnaam'
        Assert-True (@(Select-PolicyNodes -Doc $doc -XPath '//ci:Signer/ci:CertPublisher' | Where-Object { $_.GetAttribute('Value') -in 'Microsoft Corporation', 'Azure Public Services RSA 3P Code Sign' }).Count -ge 2) 'de uitgever staat in elke platformregel'
        # Dezelfde invoer geeft dezelfde bytes.
        $again = Join-Path $workspace 'allow-paths-again.xml'
        $null = New-RiseAppControlAllowPolicy -OutputPath $again -TemplatePath $defaultTemplate -RiseFileInventory $riseInventory
        Assert-Equal (Get-FileSha256 -Path $path) (Get-FileSha256 -Path $again) 'dezelfde bytes'

        # Een patroon buiten de toegestane mappen of te algemeen kan de generator niet bereiken: het bestand wordt geweigerd.
        $bad = Join-Path $workspace 'signers-bad-path.json'
        foreach ($pattern in '%OSDRIVE%\Windows\System32\*', '%OSDRIVE%\WindowsAzure\*', '%OSDRIVE%\Windows\Installer\*', '%OSDRIVE%\Windows\Installer\*.exe', '%OSDRIVE%\Users\*\x.exe', '%OSDRIVE%\WindowsAzure\..\Users\x.exe') {
            Set-Content -LiteralPath $bad -Encoding UTF8 -Value (@{ schemaVersion = 1; entries = @(@{ id = 'slecht'; status = 'vastgesteld: test'; paths = @($pattern) }) } | ConvertTo-Json -Depth 6)
            Assert-Throws -Action { New-RiseAppControlAllowPolicy -OutputPath (Join-Path $workspace 'allow-bad.xml') -TemplatePath $defaultTemplate -RiseFileInventory $riseInventory -PlatformSignersPath $bad } -Pattern 'ongeldig pad' -Message "geweigerd: $pattern"
        }
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $workspace 'allow-bad.xml'))) 'een geweigerd beleid laat geen bestand achter'
        Assert-Throws -Action { & (Get-Module RiseAppControlPolicy) { Add-RiseCiPlatformPathRules -Doc (New-RiseCiSkeletonDocument -Kind Base) -Patterns @('%OSDRIVE%\Windows\*') } } -Pattern 'smal zijn' -Message 'ook de functie die de regels schrijft weigert een patroon buiten de mappen'
        # Een pad-regel in een auditversie is dezelfde regel.
        $audit = Join-Path $workspace 'allow-paths-audit.xml'
        $auditResult = New-RiseAppControlAllowPolicy -OutputPath $audit -TemplatePath $defaultTemplate -Audit
        Assert-Equal 8 $auditResult.PathRules 'ook in de auditversie'
        Assert-Equal '0,3,4,6,10,12,16,17,19,20' (Get-PolicyOptions -Path $audit) 'de auditversie heeft optie 3 en nog steeds geen optie 18'
    }

    Invoke-ImageTest -Name 'Platformpaden: de pad-regels van platform-signers.json en de weigering van een patroon buiten WindowsAzure, Packages\Plugins en Windows\Installer, te algemeen, met een omweg of te veel jokertekens' -Action {
        $paths = @(Get-RiseAppControlPlatformPaths)
        Assert-Equal '%OSDRIVE%\WindowsAzure\GuestAgent_*\*|%OSDRIVE%\WindowsAzure\SecAgent\WaSecAgentProv.exe|%OSDRIVE%\Packages\Plugins\Microsoft.Azure.ActiveDirectory.AADLoginForWindows\*\AADLoginForWindowsHandler.exe|%OSDRIVE%\Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows\*\ExtensionEventLogger.dll|%OSDRIVE%\Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows\*\Newtonsoft.Json.dll|%OSDRIVE%\Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows\*\RunCommandExtension.exe|%OSDRIVE%\Windows\Installer\MSI*.tmp|%OSDRIVE%\Windows\Installer\MSI*.tmp-*\*' (@($paths | ForEach-Object { $_.Pattern }) -join '|') 'de acht pad-regels van de auditrondes'
        Assert-Equal 'azure-guest-agent,azure-guest-agent,azure-extension-handlers,azure-run-command-v1,azure-run-command-v1,azure-run-command-v1,windows-installer-custom-actions,windows-installer-custom-actions' (@($paths | ForEach-Object { $_.Id }) -join ',') 'bij het onderdeel waar ze bij horen'
        foreach ($path in $paths) {
            Assert-True $path.IsResolved "$($path.Id): de status is vastgesteld"
            Assert-True ((Test-RiseAppControlPlatformPath -Pattern $path.Pattern).Valid) "$($path.Pattern) is geldig"
        }
        $cases = @(
            @('%OSDRIVE%\WindowsAzure\*', 'first-segment-too-general'),
            @('%OSDRIVE%\WindowsAzure\Sec*', 'first-segment-too-general'),
            @('%OSDRIVE%\WindowsAzure\*\WaSecAgentProv.exe', 'first-segment-too-general'),
            @('%OSDRIVE%\Windows\Installer\*', 'first-segment-too-general'),
            @('%OSDRIVE%\Windows\Installer\*.exe', 'first-segment-too-general'),
            @('%OSDRIVE%\Windows\Installer\*.tmp', 'first-segment-too-general'),
            @('%OSDRIVE%\Windows\Installer', 'outside-allowed-folders'),
            @('%OSDRIVE%\Windows\Installer\..\System32\x.dll', 'segments'),
            @('%OSDRIVE%\Windows\Installer\{3D5F7B5A}\x.exe', 'characters'),
            @('%OSDRIVE%\Windows\Installer\MSI*.tmp-*\*\*\*', 'too-many-wildcards'),
            @('%OSDRIVE%\Windows\System32\*', 'outside-allowed-folders'),
            @('%OSDRIVE%\Windows\*', 'outside-allowed-folders'),
            @('%OSDRIVE%\Packages\*', 'outside-allowed-folders'),
            @('C:\WindowsAzure\GuestAgent_*\*', 'outside-allowed-folders'),
            @('%OSDRIVE%\WindowsAzure\..\Users\Public\*', 'segments'),
            @('%OSDRIVE%\WindowsAzure\GuestAgent_*\..\..\x', 'segments'),
            @('%OSDRIVE%\WindowsAzure\GuestAgent_*\\x.exe', 'segments'),
            @('%OSDRIVE%\WindowsAzure\GuestAgent_*\', 'segments'),
            @('%OSDRIVE%\WindowsAzure\GuestAgent_*\*\*\*\*', 'too-many-wildcards'),
            @('%OSDRIVE%\WindowsAzure\Guest Agent_*\*', 'characters'),
            @('%OSDRIVE%\WindowsAzure\GuestAgent_*\%TEMP%\x.exe', 'characters'),
            @('%OSDRIVE%\WindowsAzure\GuestAgent_*\x.exe:stream', 'characters'),
            @('%OSDRIVE%\WindowsAzure\', 'characters'),
            @('', 'empty')
        )
        foreach ($case in $cases) {
            $check = Test-RiseAppControlPlatformPath -Pattern $case[0]
            Assert-True (-not $check.Valid) "geweigerd: '$($case[0])'"
            Assert-True ($check.Reasons -contains $case[1]) "'$($case[0])' geeft $($case[1]) (kreeg $($check.Reasons -join ','))"
        }
        Assert-True ((Test-RiseAppControlPlatformPath -Pattern ('%OSDRIVE%\WindowsAzure\GuestAgent_' + ('x' * 200))).Reasons -contains 'too-long') 'een te lang patroon'
        Assert-True ((Test-RiseAppControlPlatformPath -Pattern '%osdrive%\windowsazure\GuestAgent_*\*').Valid) 'hoofdletters tellen niet'

        $file = Join-Path $workspace 'paths-test.json'
        $write = { param($Entries, $Version = 1) Set-Content -LiteralPath $file -Encoding UTF8 -Value (@{ schemaVersion = $Version; entries = $Entries } | ConvertTo-Json -Depth 6) }
        & $write @(@{ id = 'a'; status = 'vastgesteld: test'; paths = @('%OSDRIVE%\WindowsAzure\GuestAgent_*\*') }, @{ id = 'b'; status = 'niet vastgesteld'; paths = @('%OSDRIVE%\Packages\Plugins\Test.Handler\*\h.exe') }, @{ id = 'c'; status = 'niet vastgesteld'; signer = $null })
        $read = @(Get-RiseAppControlPlatformPaths -Path $file)
        Assert-Equal 'a,b' (@($read | ForEach-Object { $_.Id }) -join ',') 'een regel zonder paths geeft niets'
        Assert-True ($read[0].IsResolved -and -not $read[1].IsResolved) 'IsResolved volgt de status'
        & $write @(@{ id = 'a'; status = 'x'; paths = @('%OSDRIVE%\WindowsAzure\GuestAgent_*\*') }, @{ id = 'b'; status = 'x'; paths = @('%OSDRIVE%\WINDOWSAZURE\guestagent_*\*') })
        Assert-Throws -Action { Get-RiseAppControlPlatformPaths -Path $file } -Pattern 'dubbel' -Message 'hetzelfde patroon twee keer (hoofdletters tellen niet)'
        & $write @(@{ id = 'a'; status = 'x'; paths = @('%OSDRIVE%\WindowsAzure\*') })
        Assert-Throws -Action { Get-RiseAppControlPlatformPaths -Path $file } -Pattern 'ongeldig pad.*first-segment-too-general' -Message 'een te algemeen patroon in het bestand'
        & $write @(1..11 | ForEach-Object { @{ id = "p$_"; status = 'x'; paths = @("%OSDRIVE%\WindowsAzure\Agent$_\x.exe") } })
        Assert-Throws -Action { Get-RiseAppControlPlatformPaths -Path $file } -Pattern 'meer dan 10' -Message 'meer dan 10 paden'
        & $write @(@{ id = 'a'; status = 'x'; paths = @('%OSDRIVE%\WindowsAzure\GuestAgent_*\*') }) 2
        Assert-Throws -Action { Get-RiseAppControlPlatformPaths -Path $file } -Pattern 'schemaVersion' -Message 'een onbekende schemaVersion'
        & $write @(@{ status = 'x'; paths = @('%OSDRIVE%\WindowsAzure\GuestAgent_*\*') })
        Assert-Throws -Action { Get-RiseAppControlPlatformPaths -Path $file } -Pattern 'zonder id' -Message 'een regel zonder id'
        & $write @(@{ id = 'a'; status = 'x' })
        Assert-Equal 0 @(Get-RiseAppControlPlatformPaths -Path $file).Count 'zonder paden is de lijst leeg (er is dan niets te controleren)'
    }

    Invoke-ImageTest -Name 'Verbodslijst: bron, geen versiegrens, niet cmd, powershell, pwsh of de compilers csc, vbc en jsc, en de bekende omzeilprogramma''s' -Action {
        $list = Get-RiseAppControlBlockList
        Assert-True ($list.SourceUrl -like 'https://learn.microsoft.com/*applications-that-can-bypass-appcontrol') 'de bron is de pagina van Learn'
        Assert-True ($list.SourceDate -match '^\d{4}-\d{2}-\d{2}$') 'de leesdatum staat erbij'
        $names = @($list.FileNames | ForEach-Object { $_.ToLowerInvariant() })
        # De bouw en de aanvalstest gebruiken csc, vbc en jsc als SYSTEM; voor studenten staan ze in applocker.json.
        foreach ($forbidden in 'cmd.exe', 'powershell.exe', 'pwsh.exe', 'pwsh.dll', 'csc.exe', 'vbc.exe', 'jsc.exe') {
            Assert-True ($names -notcontains $forbidden) "$forbidden hoort niet in de verbodslijst van het apparaat"
        }
        foreach ($expected in 'msbuild.exe', 'mshta.exe', 'wscript.exe', 'cscript.exe', 'bash.exe', 'wsl.exe', 'installutil.exe', '.net host', 'wmic.exe', 'onedrivesetup.exe', 'onedrive.exe', 'onedrivestandaloneupdater.exe', 'groove.exe') {
            Assert-True ($names -contains $expected) "$expected staat op de verbodslijst"
        }
        # Elke vermelding heeft een bron: de 46 van de pagina van Microsoft en de eigen toevoegingen van RISE (OneDrive: OneDriveSetup.exe liep in run 52424835005 als student, ondertekend door Microsoft Windows en dus toegestaan door de lijst en door AppLocker).
        $riseNames = @($list.Entries | Where-Object { $_.source -ceq 'rise' } | ForEach-Object { [string] $_.fileName })
        $expectedRise = @('FileCoAuth.exe', 'FileSyncConfig.exe', 'FileSyncHelper.exe', 'Groove.exe', 'OneDrive.App.exe', 'OneDrive.exe', 'OneDrive.Sync.Service.exe', 'OneDriveLauncher.exe', 'OneDriveSetup.exe', 'OneDriveStandaloneUpdater.exe', 'OneDriveUpdaterService.exe')
        Assert-Equal $expectedRise.Count $riseNames.Count 'het aantal eigen toevoegingen van RISE'
        foreach ($name in $expectedRise) { Assert-True ($riseNames -contains $name) "$name is een eigen toevoeging van RISE" }
        Assert-Equal 46 @($list.Entries | Where-Object { $_.source -ceq 'microsoft' }).Count 'de lijst van Microsoft is niet aangeraakt'
        Assert-Equal @($list.Entries).Count (46 + $riseNames.Count) 'alleen de bronnen microsoft en rise'
        foreach ($entry in @($list.Entries | Where-Object { $_.source -ceq 'rise' })) {
            Assert-True ([string] $entry.note -cmatch '\[(BRON|GEMETEN|AFGELEID)') "$($entry.fileName): een note met een bewijslabel"
            Assert-True ([string] $entry.note -cmatch '\A[\x20-\x7e]+\z') "$($entry.fileName): de note is ASCII"
        }
        $raw = Get-Content -LiteralPath (Join-Path $policyRoot 'block-list.json') -Raw | ConvertFrom-Json
        foreach ($entry in $raw.entries) {
            foreach ($property in $entry.PSObject.Properties.Name) {
                Assert-True ($property -in 'fileName', 'source', 'note') "onverwachte eigenschap $property bij $($entry.fileName)"
                Assert-True ($property -notmatch '(?i)version|versie|max|min') "versiegrens bij $($entry.fileName)"
            }
        }
        $bad = Join-Path $workspace 'block-bad.json'
        Set-Content -LiteralPath $bad -Encoding UTF8 -Value '{ "schemaVersion": 1, "entries": [ { "fileName": "x.exe", "maximumFileVersion": "1.0.0.0" } ] }'
        Assert-Throws -Action { Get-RiseAppControlBlockList -Path $bad } -Pattern 'versiegrens' -Message 'een versiegrens'
        $shell = Join-Path $workspace 'block-shell.json'
        Set-Content -LiteralPath $shell -Encoding UTF8 -Value '{ "schemaVersion": 1, "entries": [ { "fileName": "PowerShell.exe" } ] }'
        Assert-Throws -Action { Get-RiseAppControlBlockList -Path $shell } -Pattern 'hoort niet in de verbodslijst' -Message 'powershell in de lijst'
        $listWith = { param($Name, $Entry) $path = Join-Path $workspace $Name; Set-Content -LiteralPath $path -Encoding UTF8 -Value ('{ "schemaVersion": 1, "entries": [ ' + $Entry + ' ] }'); return $path }
        Assert-Throws -Action { Get-RiseAppControlBlockList -Path (& $listWith 'block-nosource.json' '{ "fileName": "x.exe" }') } -Pattern 'geen bekende bron' -Message 'een vermelding zonder bron'
        Assert-Throws -Action { Get-RiseAppControlBlockList -Path (& $listWith 'block-badsource.json' '{ "fileName": "x.exe", "source": "iemand" }') } -Pattern 'geen bekende bron' -Message 'een onbekende bron'
        Assert-Throws -Action { Get-RiseAppControlBlockList -Path (& $listWith 'block-rise-nonote.json' '{ "fileName": "x.exe", "source": "rise" }') } -Pattern 'geen note' -Message 'een eigen toevoeging zonder note'
        Assert-Throws -Action { Get-RiseAppControlBlockList -Path (& $listWith 'block-rise-blank.json' '{ "fileName": "x.exe", "source": "rise", "note": "  " }') } -Pattern 'geen note' -Message 'een eigen toevoeging met een lege note'
        $riseOk = Get-RiseAppControlBlockList -Path (& $listWith 'block-rise-ok.json' '{ "fileName": "x.exe", "source": "rise", "note": "[GEMETEN test]" }, { "fileName": "y.exe", "source": "microsoft" }')
        Assert-Equal 'x.exe,y.exe' (@($riseOk.FileNames) -join ',') 'een eigen toevoeging met een note en een van Microsoft zijn geldig'
        foreach ($compiler in 'csc.exe', 'VBC.EXE', 'jsc.exe') {
            $compilerList = Join-Path $workspace ('block-' + $compiler + '.json')
            Set-Content -LiteralPath $compilerList -Encoding UTF8 -Value ('{ "schemaVersion": 1, "entries": [ { "fileName": "' + $compiler + '" } ] }')
            Assert-Throws -Action { Get-RiseAppControlBlockList -Path $compilerList } -Pattern 'hoort niet in de verbodslijst' -Message "$compiler in de lijst"
        }
    }

    Invoke-ImageTest -Name 'Verbodsbasis: een Deny-regel per programma, voor alle versies en alleen voor gebruikersmodus' -Action {
        $list = Get-RiseAppControlBlockList
        $doc = Get-PolicyDocument -Path (Join-Path $workspace 'deny-enforced.xml')
        $denies = @(Select-PolicyNodes -Doc $doc -XPath '//ci:FileRules/ci:Deny')
        Assert-Equal @($list.FileNames).Count $denies.Count 'een regel per vermelding'
        $ids = @{}
        foreach ($deny in $denies) {
            Assert-True ($list.FileNames -contains $deny.GetAttribute('FileName')) "onbekende regel $($deny.GetAttribute('FileName'))"
            Assert-Equal '0.0.0.0' $deny.GetAttribute('MinimumFileVersion') "ondergrens van $($deny.GetAttribute('FileName'))"
            Assert-Equal '65535.65535.65535.65535' $deny.GetAttribute('MaximumFileVersion') "bovengrens van $($deny.GetAttribute('FileName'))"
            Assert-True (-not $ids.ContainsKey($deny.GetAttribute('ID'))) 'regel-ID is uniek'
            $ids[$deny.GetAttribute('ID')] = $true
        }
        foreach ($oneDriveName in 'OneDriveSetup.exe', 'OneDrive.exe') {
            Assert-Equal 1 @($denies | Where-Object { $_.GetAttribute('FileName') -ceq $oneDriveName }).Count "$oneDriveName heeft een Deny-regel op de originele bestandsnaam"
        }
        $userRefs = @(Select-PolicyNodes -Doc $doc -XPath "//ci:SigningScenario[@Value='12']//ci:FileRuleRef" | ForEach-Object { $_.GetAttribute('RuleID') })
        foreach ($id in $ids.Keys) { Assert-True ($userRefs -contains $id) "regel $id hoort bij het scenario voor gebruikersmodus" }
        $kernelRefs = @(Select-PolicyNodes -Doc $doc -XPath "//ci:SigningScenario[@Value='131']//ci:FileRuleRef" | ForEach-Object { $_.GetAttribute('RuleID') })
        foreach ($id in $ids.Keys) { Assert-True ($kernelRefs -notcontains $id) "regel $id hoort niet bij kernelmodus" }
    }

    Invoke-ImageTest -Name 'COM: de objecten van scrrun.dll worden geweigerd, in de volgorde van ASCII' -Action {
        $doc = Get-PolicyDocument -Path (Join-Path $workspace 'deny-enforced.xml')
        $settings = @(Select-PolicyNodes -Doc $doc -XPath '//ci:Settings/ci:Setting')
        $keys = @($settings | ForEach-Object { $_.GetAttribute('Provider') + [char] 0 + $_.GetAttribute('Key') + [char] 0 + $_.GetAttribute('ValueName') })
        $sorted = [string[]] $keys.Clone()
        [Array]::Sort($sorted, [System.StringComparer]::Ordinal)
        Assert-Equal ($sorted -join '|') ($keys -join '|') 'de instellingen staan op ASCII-volgorde'
        foreach ($clsid in '{0D43FE01-F093-11CF-8940-00A0C9054228}', '{EE09B103-97E0-11CF-978F-00A02463E06F}') {
            $denied = @($settings | Where-Object { $_.GetAttribute('Key') -eq $clsid -and $_.GetAttribute('ValueName') -eq 'EnterpriseDefinedClsId' })
            Assert-True ($denied.Count -ge 6) "COM-object $clsid is voor elke provider geweigerd"
            foreach ($setting in $denied) {
                Assert-Equal 'false' $setting.SelectSingleNode('*[local-name()=''Value'']/*[local-name()=''Boolean'']').InnerText.Trim() "waarde van $clsid"
            }
        }
        $providers = @($settings | Where-Object { $_.GetAttribute('Key') -eq '{0D43FE01-F093-11CF-8940-00A0C9054228}' } | ForEach-Object { $_.GetAttribute('Provider') })
        foreach ($provider in 'AllHostIds', 'IE', 'MSI', 'PowerShell', 'VBA', 'WSH') {
            Assert-True ($providers -contains $provider) "provider $provider ontbreekt"
        }
        $allowDoc = Get-PolicyDocument -Path (Join-Path $workspace 'allow-enforced.xml')
        $allowCom = @(Select-PolicyNodes -Doc $allowDoc -XPath "//ci:Settings/ci:Setting[@ValueName='EnterpriseDefinedClsId']")
        Assert-Equal 0 $allowCom.Count 'de toegestane lijst bevat geen COM-instellingen'
    }

    Invoke-ImageTest -Name 'Beleids-ID''s zijn vast, verschillend en gelijk voor audit en gehandhaafd' -Action {
        $allowId = (Get-RiseAppControlPolicyId -Role AllowBase).ToString('D')
        $denyId = (Get-RiseAppControlPolicyId -Role DenyBase).ToString('D')
        Assert-Equal (Get-NameGuid -Name 'rise-appcontrol/allow-base').ToString('D') $allowId 'ID van de toegestane lijst'
        Assert-Equal (Get-NameGuid -Name 'rise-appcontrol/deny-base').ToString('D') $denyId 'ID van de verbodsbasis'
        Assert-True ($allowId -ne $denyId) 'de twee basisbeleiden hebben een verschillend ID'
        Assert-Equal (Get-NameGuid -Name 'rise-appcontrol/pack/demo-pack').ToString('D') (Get-RiseAppControlPolicyId -Role PackSupplemental -Name 'Demo-Pack').ToString('D') 'ID van een pakket (hoofdletters tellen niet)'
        Assert-True ((Get-RiseAppControlPolicyId -Role PackSupplemental -Name 'a-pack') -ne (Get-RiseAppControlPolicyId -Role PackSupplemental -Name 'b-pack')) 'pakketten hebben elk een eigen ID'
        Assert-Throws -Action { Get-RiseAppControlPolicyId -Role PackSupplemental } -Pattern 'naam' -Message 'een pakket zonder naam'
        foreach ($file in 'allow-enforced.xml', 'allow-audit.xml') {
            $doc = Get-PolicyDocument -Path (Join-Path $workspace $file)
            Assert-Equal $allowId (Get-PolicyText -Doc $doc -XPath '/ci:SiPolicy/ci:PolicyID') "PolicyID in $file"
            Assert-Equal $allowId (Get-PolicyText -Doc $doc -XPath '/ci:SiPolicy/ci:BasePolicyID') "BasePolicyID in $file"
        }
        foreach ($file in 'deny-enforced.xml', 'deny-audit.xml') {
            $doc = Get-PolicyDocument -Path (Join-Path $workspace $file)
            Assert-Equal $denyId (Get-PolicyText -Doc $doc -XPath '/ci:SiPolicy/ci:PolicyID') "PolicyID in $file"
        }
    }

    Invoke-ImageTest -Name 'Dezelfde invoer geeft dezelfde bytes' -Action {
        $first = Join-Path $workspace 'det-allow-1.xml'
        $second = Join-Path $workspace 'det-allow-2.xml'
        $null = New-RiseAppControlAllowPolicy -OutputPath $first -TemplatePath $defaultTemplate -AllowUnresolvedPlatformSigners -RiseFileInventory $riseInventory
        $null = New-RiseAppControlAllowPolicy -OutputPath $second -TemplatePath $defaultTemplate -AllowUnresolvedPlatformSigners -RiseFileInventory $riseInventory
        Assert-Equal (Get-FileSha256 $first) (Get-FileSha256 $second) 'toegestane lijst'
        $firstDeny = Join-Path $workspace 'det-deny-1.xml'
        $secondDeny = Join-Path $workspace 'det-deny-2.xml'
        $null = New-RiseAppControlDenyPolicy -OutputPath $firstDeny -TemplatePath $allowAllTemplate
        $null = New-RiseAppControlDenyPolicy -OutputPath $secondDeny -TemplatePath $allowAllTemplate
        Assert-Equal (Get-FileSha256 $firstDeny) (Get-FileSha256 $secondDeny) 'verbodsbasis'
        $firstPack = Join-Path $workspace 'det-pack-1.xml'
        $secondPack = Join-Path $workspace 'det-pack-2.xml'
        $baseId = (Get-RiseAppControlPolicyId -Role AllowBase).ToString('B')
        $null = New-RisePackSupplemental -Pack $demoPack -BasePolicyId $baseId -OutputPath $firstPack -Inventory $packInventory
        $null = New-RisePackSupplemental -Pack $demoPack -BasePolicyId $baseId -OutputPath $secondPack -Inventory $packInventory
        Assert-Equal (Get-FileSha256 $firstPack) (Get-FileSha256 $secondPack) 'aanvulling'
    }

    $supplementalPath = Join-Path $workspace 'pack-demo.xml'
    $baseGuid = (Get-RiseAppControlPolicyId -Role AllowBase).ToString('B')
    $comObject = '{00000000-0000-0000-0000-000000000201}'

    Invoke-ImageTest -Name 'Aanvulling: opties, basis-ID en regels op bestand (FilePublisher of hash, nooit de hele uitgever)' -Action {
        $pack = @{} + $demoPack
        $pack['comObjects'] = @($comObject)
        $result = New-RisePackSupplemental -Pack $pack -BasePolicyId $baseGuid -OutputPath $supplementalPath -Inventory $packInventory -AllowedComObjects @($comObject)
        Assert-Equal 'demo-pack' $result.Pack 'pakketnaam'
        Assert-Equal '6' (Get-PolicyOptions -Path $supplementalPath) 'alleen optie 6'
        $doc = Get-PolicyDocument -Path $supplementalPath
        Assert-Equal 'Supplemental Policy' $doc.DocumentElement.GetAttribute('PolicyType') 'type'
        $expectedBase = Get-PolicyText -Doc $doc -XPath '/ci:SiPolicy/ci:BasePolicyID'
        Assert-Equal (Get-RiseAppControlPolicyId -Role AllowBase).ToString('D') $expectedBase 'de aanvulling hoort bij de toegestane lijst'
        Assert-Equal 2 @(Select-PolicyNodes -Doc $doc -XPath '//ci:FileRules/ci:Allow[@Hash]').Count 'twee hash-regels'
        Assert-Equal 1 @(Select-PolicyNodes -Doc $doc -XPath '//ci:Signers/ci:Signer').Count 'een ondertekenaar'
        Assert-Equal 1 @(Select-PolicyNodes -Doc $doc -XPath '//ci:Signers/ci:Signer/ci:FileAttribRef').Count 'de ondertekenaar heeft een regel op bestandsnaam'
        $attrib = @(Select-PolicyNodes -Doc $doc -XPath '//ci:FileRules/ci:FileAttrib')
        Assert-Equal 1 $attrib.Count 'een bestandsattribuut'
        Assert-Equal 'lib.dll' $attrib[0].GetAttribute('FileName') 'bestandsnaam'
        Assert-Equal 'Test Product' $attrib[0].GetAttribute('ProductName') 'productnaam'
        Assert-Equal 0 @(Select-PolicyNodes -Doc $doc -XPath '//ci:FileRules/ci:Deny').Count 'geen Deny in een aanvulling'
        $com = @(Select-PolicyNodes -Doc $doc -XPath "//ci:Settings/ci:Setting[@ValueName='EnterpriseDefinedClsId']")
        Assert-True ($com.Count -ge 1) 'het toegestane COM-object staat erin'
        foreach ($setting in $com) { Assert-Equal $comObject $setting.GetAttribute('Key') 'alleen het genoemde COM-object' }
        Assert-Equal 0 @(Select-PolicyNodes -Doc $doc -XPath "//ci:Setting[@Key='AllKeys']").Count 'geen COM voor alle objecten'
        $lint = Test-RiseAppControlSupplemental -Path $supplementalPath -AllowedComObjects @($comObject) -ExpectedBasePolicyId $baseGuid
        Assert-True $lint.IsValid ('de toets accepteert een schone aanvulling: ' + ($lint.Errors -join '; '))
        Assert-Equal 0 $lint.Errors.Count 'geen fouten'
    }

    Invoke-ImageTest -Name 'Aanvulling: de toets weigert elk verboden geval' -Action {
        $cleanXml = Get-Content -LiteralPath $supplementalPath -Raw
        $userFolder = 'C:\' + 'Users\student'
        $cases = @(
            @{ Code = 'optie-13'; Edit = { param($d) Add-PolicyOption $d 'Enabled:Managed Installer' } }
            @{ Code = 'optie-14'; Edit = { param($d) Add-PolicyOption $d 'Enabled:Intelligent Security Graph Authorization' } }
            @{ Code = 'optie-18'; Edit = { param($d) Add-PolicyOption $d 'Disabled:Runtime FilePath Rule Protection' } }
            @{ Code = 'optie-niet-toegestaan'; Edit = { param($d) Add-PolicyOption $d 'Enabled:Audit Mode' } }
            @{ Code = 'optie-niet-toegestaan'; Edit = { param($d) Add-PolicyOption $d 'Enabled:Allow Supplemental Policies' } }
            @{ Code = 'com-alles'; Edit = { param($d) Add-PolicyComSetting $d 'AllHostIds' 'AllKeys' 'true' } }
            @{ Code = 'com-niet-in-lijst'; Edit = { param($d) Add-PolicyComSetting $d 'WSH' '{00000000-0000-0000-0000-000000000202}' 'true' } }
            @{ Code = 'com-onbekende-sleutel'; Edit = { param($d) Add-PolicyComSetting $d 'WSH' 'Scripting.FileSystemObject' 'true' } }
            @{ Code = 'com-onbekende-provider'; Edit = { param($d) Add-PolicyComSetting $d 'Onbekend' '{00000000-0000-0000-0000-000000000201}' 'true' } }
            @{ Code = 'com-onbekende-provider'; Edit = { param($d) Add-PolicyComSetting $d 'powershell' '{00000000-0000-0000-0000-000000000201}' 'true' } }
            @{ Code = 'com-onbekende-provider'; Edit = { param($d) Add-PolicyComSetting $d 'PolicyInfoX' 'AllKeys' 'true' } }
            @{ Code = 'pad-schrijfbaar'; Edit = { param($d) Add-PolicyFileRule $d 'Allow' @{ ID = 'ID_ALLOW_T1'; FilePath = ($userFolder + '\tool.exe') } } }
            @{ Code = 'pad-schrijfbaar'; Edit = { param($d) Add-PolicyFileRule $d 'Allow' @{ ID = 'ID_ALLOW_T1'; FilePath = 'C:\Temp\tool.exe' } } }
            @{ Code = 'pad-schrijfbaar'; Edit = { param($d) Add-PolicyFileRule $d 'Allow' @{ ID = 'ID_ALLOW_T1'; FilePath = 'C:\ProgramData\Demo\*' } } }
            @{ Code = 'pad-schrijfbaar'; Edit = { param($d) Add-PolicyFileRule $d 'Allow' @{ ID = 'ID_ALLOW_T1'; FilePath = '*\tool.exe' } } }
            @{ Code = 'pad-schrijfbaar'; Edit = { param($d) Add-PolicyFileRule $d 'Allow' @{ ID = 'ID_ALLOW_T1'; FilePath = 'C:\Program Files\..\Temp\tool.exe' } } }
            @{ Code = 'allow-alles'; Edit = { param($d) Add-PolicyFileRule $d 'Allow' @{ ID = 'ID_ALLOW_T1'; FileName = '*' } } }
            @{ Code = 'regel-op-naam'; Edit = { param($d) Add-PolicyFileRule $d 'Allow' @{ ID = 'ID_ALLOW_T1'; FileName = 'tool.exe' } } }
            @{ Code = 'verboden-programma'; Edit = { param($d) Add-PolicyFileRule $d 'Allow' @{ ID = 'ID_ALLOW_T1'; FileName = 'cmd.exe' } } }
            @{ Code = 'verboden-programma'; Edit = { param($d) Add-PolicyFileRule $d 'Allow' @{ ID = 'ID_ALLOW_T1'; FileName = 'MSBuild.exe' } } }
            @{ Code = 'hash-ongeldig'; Edit = { param($d) Add-PolicyFileRule $d 'Allow' @{ ID = 'ID_ALLOW_T1'; Hash = 'ABCD' } } }
            @{ Code = 'hele-uitgever'; Edit = { param($d) Remove-PolicyNodes $d '//ci:Signer/ci:FileAttribRef' } }
            @{ Code = 'uitgever-ontbreekt'; Edit = { param($d) Remove-PolicyNodes $d '//ci:Signer/ci:CertPublisher' } }
            @{ Code = 'bestandsattribuut-zonder-naam'; Edit = { param($d) Set-PolicyAttribute $d '//ci:FileRules/ci:FileAttrib' 'FileName' '*.dll' } }
            @{ Code = 'bestandsattribuut-zonder-naam'; Edit = { param($d) Set-PolicyAttribute $d '//ci:FileRules/ci:FileAttrib' 'FileName' 'SignedScript' } }
            @{ Code = 'deny-in-aanvulling'; Edit = { param($d) Add-PolicyFileRule $d 'Deny' @{ ID = 'ID_DENY_T1'; FileName = 'tool.exe' } } }
            @{ Code = 'kernel-scenario'; Edit = { param($d) Add-PolicyKernelReference $d } }
            @{ Code = 'verkeerde-basis'; Edit = { param($d) @(Select-PolicyNodes -Doc $d -XPath '/ci:SiPolicy/ci:BasePolicyID')[0].InnerText = '{00000000-0000-0000-0000-000000000101}' } }
            @{ Code = 'geen-aanvulling'; Edit = { param($d) $d.DocumentElement.SetAttribute('PolicyType', 'Base Policy') } }
            @{ Code = 'beleidsondertekenaar'; Edit = { param($d) [void] (Add-PolicyElement -Doc $d -ParentXPath '/ci:SiPolicy/ci:UpdatePolicySigners' -Name 'UpdatePolicySigner' -Attributes @{ SignerId = 'ID_SIGNER_RISE_1' }) } }
            @{ Code = 'ref-onbekend'; Edit = { param($d) Set-PolicyAttribute $d '//ci:AllowedSigner' 'SignerId' 'ID_SIGNER_BESTAAT_NIET' } }
        )
        foreach ($case in $cases) {
            $doc = New-Object System.Xml.XmlDocument
            $doc.LoadXml($cleanXml)
            & $case.Edit $doc
            $result = Test-RiseAppControlSupplemental -Xml $doc.OuterXml -AllowedComObjects @($comObject) -ExpectedBasePolicyId $baseGuid
            Assert-True (-not $result.IsValid) "de toets moet het geval '$($case.Code)' weigeren"
            $codes = @($result.Errors | ForEach-Object { ($_ -split ':', 2)[0] })
            Assert-True ($codes -contains $case.Code) ("verwachte code '$($case.Code)', kreeg: " + ($codes -join ', '))
        }
        Assert-Throws -Action { Test-RiseAppControlSupplemental -Xml '<nietxml' -ThrowOnError } -Pattern 'geweigerd' -Message 'ongeldige XML met -ThrowOnError'
        $broken = Test-RiseAppControlSupplemental -Xml '<nietxml'
        Assert-True (-not $broken.IsValid) 'ongeldige XML wordt geweigerd'
    }

    Invoke-ImageTest -Name 'COM in een aanvulling: zonder lijst geldt "geen COM-object" en alleen de providers van Learn zijn toegestaan' -Action {
        # De vaste lijst van de module is leeg; een aanroeper die geen lijst meegeeft, krijgt dus geen COM.
        $comPack = @{} + $demoPack
        $comPack['comObjects'] = @($comObject)
        $output = Join-Path $workspace 'pack-com-default.xml'
        Assert-Throws -Action { New-RisePackSupplemental -Pack $comPack -BasePolicyId $baseGuid -OutputPath $output -Inventory $packInventory } `
            -Pattern 'niet in de vaste lijst' -Message 'een pakket met comObjects en zonder lijst wordt geweigerd'
        Assert-True (-not (Test-Path -LiteralPath $output)) 'er blijft geen bestand achter'
        Assert-Throws -Action { New-RisePackSupplemental -Pack $comPack -BasePolicyId $baseGuid -OutputPath $output -Inventory $packInventory -AllowedComObjects @() } `
            -Pattern 'niet in de vaste lijst' -Message 'ook met een lege lijst'
        $emptyList = & (Get-Module RiseAppControlPolicy) { $script:AllowedComObjects }
        Assert-Equal 0 @($emptyList).Count 'de vaste lijst van de module is leeg'

        # De toets op een aanvulling die COM toestaat, zonder lijst en met een lege lijst.
        $withCom = Test-RiseAppControlSupplemental -Path $supplementalPath -ExpectedBasePolicyId $baseGuid
        Assert-True (-not $withCom.IsValid) 'zonder lijst geweigerd'
        Assert-True (@($withCom.Errors | Where-Object { $_ -like 'com-niet-in-lijst:*' }).Count -ge 1) 'met de code com-niet-in-lijst'
        $emptyListLint = Test-RiseAppControlSupplemental -Path $supplementalPath -AllowedComObjects @() -ExpectedBasePolicyId $baseGuid
        Assert-True (-not $emptyListLint.IsValid) 'met een lege lijst geweigerd'
        $listed = Test-RiseAppControlSupplemental -Path $supplementalPath -AllowedComObjects @($comObject) -ExpectedBasePolicyId $baseGuid
        Assert-True $listed.IsValid ('met het object in de lijst geaccepteerd: ' + ($listed.Errors -join '; '))

        # Een aanvulling zonder COM is zonder lijst geldig.
        $plain = New-RisePackSupplemental -Pack $demoPack -BasePolicyId $baseGuid -OutputPath (Join-Path $workspace 'pack-plain.xml') -Inventory $packInventory
        Assert-True (Test-RiseAppControlSupplemental -Path $plain.Path -ExpectedBasePolicyId $baseGuid).IsValid 'een aanvulling zonder COM is geldig, zonder lijst'

        # Providers: elke provider van Learn mag, een andere schrijfwijze of een andere naam niet.
        $providers = & (Get-Module RiseAppControlPolicy) { $script:ComProviders }
        Assert-Equal 'AllHostIds,IE,MSI,PowerShell,VBA,WSH' ($providers -join ',') 'de providers van Learn, op ASCII-volgorde'
        foreach ($provider in $providers) {
            $doc = New-Object System.Xml.XmlDocument
            $doc.LoadXml((Get-Content -LiteralPath $plain.Path -Raw))
            Add-PolicyComSetting $doc $provider $comObject 'true'
            $result = Test-RiseAppControlSupplemental -Xml $doc.OuterXml -AllowedComObjects @($comObject)
            Assert-True $result.IsValid ("provider $provider met een object uit de lijst: " + ($result.Errors -join '; '))
        }
        foreach ($provider in 'allhostids', 'Powershell', 'WScript', 'Registry', '') {
            $doc = New-Object System.Xml.XmlDocument
            $doc.LoadXml((Get-Content -LiteralPath $plain.Path -Raw))
            Add-PolicyComSetting $doc $provider $comObject 'true'
            $result = Test-RiseAppControlSupplemental -Xml $doc.OuterXml -AllowedComObjects @($comObject)
            Assert-True (-not $result.IsValid) "provider '$provider' wordt geweigerd"
            Assert-True (@($result.Errors | Where-Object { $_ -like 'com-onbekende-provider:*' }).Count -ge 1) "provider '$provider' geeft com-onbekende-provider"
        }
    }

    Invoke-ImageTest -Name 'Aanvulling: de toets staat een pad onder Program Files toe en een COM-verbod is alleen een waarschuwing' -Action {
        $doc = New-Object System.Xml.XmlDocument
        $doc.LoadXml((Get-Content -LiteralPath $supplementalPath -Raw))
        Add-PolicyFileRule $doc 'Allow' @{ ID = 'ID_ALLOW_T1'; FilePath = 'C:\Program Files\Demo\*' }
        $result = Test-RiseAppControlSupplemental -Xml $doc.OuterXml -AllowedComObjects @($comObject)
        Assert-True $result.IsValid ('een pad onder Program Files mag: ' + ($result.Errors -join '; '))

        @(Select-PolicyNodes -Doc $doc -XPath "//ci:Setting[@ValueName='EnterpriseDefinedClsId']/ci:Value/ci:Boolean") | ForEach-Object { $_.InnerText = 'false' }
        $denied = Test-RiseAppControlSupplemental -Xml $doc.OuterXml -AllowedComObjects @($comObject)
        Assert-True $denied.IsValid 'een COM-verbod in een aanvulling is geen fout'
        Assert-True (@($denied.Warnings | Where-Object { $_ -like 'com-verbod-in-aanvulling:*' }).Count -ge 1) 'maar wel een waarschuwing'
    }

    Invoke-ImageTest -Name 'Aanvulling: een pakket zonder regel voor het startbestand, met een vreemd kind of met een onbekend COM-object wordt geweigerd' -Action {
        $output = Join-Path $workspace 'pack-refused.xml'
        $noStart = @{} + $demoPack
        $noStart['startFiles'] = @(@{ path = 'ontbreekt.exe' })
        Assert-Throws -Action { New-RisePackSupplemental -Pack $noStart -BasePolicyId $baseGuid -OutputPath $output -Inventory $packInventory } `
            -Pattern 'geen regel voor het startbestand' -Message 'startbestand zonder regel'
        $outside = @{} + $demoPack
        $outside['children'] = @(@{ path = 'C:\Program Files\Ander\helper.exe' })
        Assert-Throws -Action { New-RisePackSupplemental -Pack $outside -BasePolicyId $baseGuid -OutputPath $output -Inventory $packInventory } `
            -Pattern 'buiten de installatiemap' -Message 'kindproces buiten de installatiemap'
        $com = @{} + $demoPack
        $com['comObjects'] = @($comObject)
        Assert-Throws -Action { New-RisePackSupplemental -Pack $com -BasePolicyId $baseGuid -OutputPath $output -Inventory $packInventory -AllowedComObjects @('{00000000-0000-0000-0000-000000000203}') } `
            -Pattern 'niet in de vaste lijst' -Message 'COM-object buiten de vaste lijst'
        $badName = @{} + $demoPack
        $badName['name'] = 'Ongeldig Pakket'
        Assert-Throws -Action { New-RisePackSupplemental -Pack $badName -BasePolicyId $baseGuid -OutputPath $output -Inventory $packInventory } `
            -Pattern 'Ongeldige pakketnaam' -Message 'ongeldige pakketnaam'
        $publisherLevel = New-RiseCiInventory -Hashes @($packInventory.Hashes) -Signers @(
            [pscustomobject]@{ Name = 'Test CA'; RootType = 'TBS'; RootValue = ('56' * 32); Publisher = 'CN=Test Uitgever, O=Test, C=NL'; Issuer = ''; Ekus = @(); Source = ''; Files = @() })
        Assert-Throws -Action { New-RisePackSupplemental -Pack $demoPack -BasePolicyId $baseGuid -OutputPath $output -Inventory $publisherLevel } `
            -Pattern 'hele uitgever' -Message 'een regel op de hele uitgever'
        Assert-True (-not (Test-Path -LiteralPath $output)) 'een geweigerde aanvulling laat geen bestand achter'
    }

    Invoke-ImageTest -Name 'Aanvulling: de scan bewaart van gelijke bestanden een pad; een identiek bestand (naam en SHA-256) dekt het startbestand, een ander bestand met dezelfde naam niet' -Action {
        # Een Office-achtige map: het startbestand staat in root\Office16 en een klaargezette update heeft er een identieke kopie van.
        $scan = Join-Path $workspace 'dubbel'
        $original = Join-Path $scan 'root\Office16\app.exe'
        $copy = Join-Path $scan 'Updates\Download\root\Office16\app.exe'
        New-Item -ItemType Directory -Path (Split-Path -Parent $original), (Split-Path -Parent $copy) -Force | Out-Null
        [System.IO.File]::WriteAllText($original, 'dezelfde inhoud')
        [System.IO.File]::WriteAllText($copy, 'dezelfde inhoud')
        # New-CIPolicy gaf een regel en bewaarde het pad van de kopie.
        $deduplicated = New-RiseCiInventory -Hashes @([pscustomobject]@{ Name = 'app.exe Hash Sha256'; Hash = ('12' * 32); Source = 'Updates\Download\root\Office16\app.exe' })
        $pack = @{ name = 'demo-pack'; version = '1.0.0'; installDir = 'C:\Program Files\Demo'; startFiles = @(@{ path = 'root\Office16\app.exe' }); children = @() }
        $output = Join-Path $workspace 'pack-dubbel.xml'
        Assert-Throws -Action { New-RisePackSupplemental -Pack $pack -BasePolicyId $baseGuid -OutputPath $output -Inventory $deduplicated } `
            -Pattern 'geen regel voor het startbestand' -Message 'zonder de scanmap telt alleen het pad zelf (zoals voorheen)'
        $result = New-RisePackSupplemental -Pack $pack -BasePolicyId $baseGuid -OutputPath $output -Inventory $deduplicated -ScanRoot $scan
        Assert-Equal 'demo-pack' $result.Pack 'met de scanmap dekt de identieke kopie het startbestand'

        # Een kindproces met een identieke kopie telt net zo.
        $withChild = @{} + $pack
        $withChild['children'] = @(@{ path = 'C:\Program Files\Demo\root\Office16\app.exe' })
        $result = New-RisePackSupplemental -Pack $withChild -BasePolicyId $baseGuid -OutputPath $output -Inventory $deduplicated -ScanRoot $scan
        Assert-Equal 'demo-pack' $result.Pack 'ook een kindproces'

        # Dezelfde naam met andere inhoud, of een kopie die er niet meer staat, dekt niet.
        [System.IO.File]::WriteAllText($copy, 'andere inhoud')
        Assert-Throws -Action { New-RisePackSupplemental -Pack $pack -BasePolicyId $baseGuid -OutputPath $output -Inventory $deduplicated -ScanRoot $scan } `
            -Pattern 'geen regel voor het startbestand' -Message 'een ander bestand met dezelfde naam dekt niet'
        Remove-Item -LiteralPath $copy -Force
        Assert-Throws -Action { New-RisePackSupplemental -Pack $pack -BasePolicyId $baseGuid -OutputPath $output -Inventory $deduplicated -ScanRoot $scan } `
            -Pattern 'geen regel voor het startbestand' -Message 'een kopie die niet bestaat dekt niet'
        # Staat het startbestand zelf niet op schijf, dan valt de controle terug op het pad.
        Remove-Item -LiteralPath $original -Force
        Assert-Throws -Action { New-RisePackSupplemental -Pack $pack -BasePolicyId $baseGuid -OutputPath $output -Inventory $deduplicated -ScanRoot $scan } `
            -Pattern 'geen regel voor het startbestand' -Message 'zonder startbestand op schijf telt alleen het pad'
    }

    Invoke-ImageTest -Name 'Aanvulling: begeleidende mappen buiten installDir (pack-companions.json) krijgen regels; hun bronnen dekken nooit een startbestand, een ontbrekende map wordt overgeslagen en een ongeldig bestand wordt geweigerd' -Action {
        # De echte gegevens: rise-office noemt de client van Click-to-Run, een ander pakket niets.
        $real = @(Get-RiseAppControlPackCompanions -PackName 'rise-office')
        Assert-Equal 1 $real.Count 'rise-office heeft een begeleidende map'
        Assert-Equal 'C:\Program Files\Common Files\Microsoft Shared\ClickToRun' $real[0].Path 'de map van de Click-to-Run-client'
        Assert-Equal 'AFGELEID' $real[0].Evidence 'de herkomst is afgeleid, niet gemeten'
        Assert-Equal 0 @(Get-RiseAppControlPackCompanions -PackName 'rise-testapp').Count 'een ander pakket heeft er geen'

        # Een eigen bestand: een map die op elke Windows-machine bestaat en een map die er niet is. De scan is een nep.
        $existing = 'C:\Program Files\Common Files\Microsoft Shared'
        $absent = 'C:\Program Files\Rise Proef Niet Aanwezig\Map'
        $file = Join-Path $workspace 'pack-companions-test.json'
        $document = @{ schemaVersion = 1; packs = @(@{ pack = 'demo-pack'; directories = @(@{ path = $existing; reason = 'proef'; evidence = 'AFGELEID' }, @{ path = $absent; reason = 'proef'; evidence = 'AFGELEID' }) }) }
        [System.IO.File]::WriteAllText($file, ($document | ConvertTo-Json -Depth 6))
        $script:ScannedCompanions = New-Object System.Collections.Generic.List[string]
        $scanner = {
            param($Directory)
            $script:ScannedCompanions.Add([string] $Directory)
            New-RiseCiInventory -Hashes @([pscustomobject]@{ Name = 'client.exe Hash Sha256'; Hash = ('9A' * 32); Source = 'client.exe' }) -Signers @(
                [pscustomobject]@{
                    Name = 'Test CA'; RootType = 'TBS'; RootValue = ('56' * 32); Publisher = 'CN=Test Uitgever, O=Test, C=NL'
                    Issuer = ''; Ekus = @(); Source = ''
                    Files = @([pscustomobject]@{ FileName = 'client.dll'; MinimumFileVersion = '2.0.0.0'; ProductName = 'Test Client'; Source = 'client.dll' })
                })
        }
        $output = Join-Path $workspace 'pack-begeleidend.xml'
        $result = New-RisePackSupplemental -Pack $demoPack -BasePolicyId $baseGuid -OutputPath $output -Inventory $packInventory -CompanionsPath $file -CompanionScanner $scanner
        Assert-Equal 1 $script:ScannedCompanions.Count 'alleen de map die er is wordt gescand'
        Assert-Equal $existing $script:ScannedCompanions[0] 'de map die gescand is'
        Assert-Equal 2 @($result.Companions).Count 'beide mappen staan in het resultaat'
        Assert-True ($result.Companions[0].Present -and -not $result.Companions[1].Present) 'de aanwezige map en de ontbrekende map'
        Assert-Equal 3 $result.HashRules 'de hash-regels van het pakket en van de begeleidende map'
        $doc = Get-PolicyDocument -Path $output
        Assert-Equal 1 @(Select-PolicyNodes -Doc $doc -XPath ("//ci:FileRules/ci:Allow[@Hash='" + ('9A' * 32) + "']")).Count 'de hash uit de begeleidende map staat in de aanvulling'
        Assert-Equal 1 @(Select-PolicyNodes -Doc $doc -XPath "//ci:FileRules/ci:FileAttrib[@FileName='client.dll']").Count 'de bestandsregel uit de begeleidende map'
        $lint = Test-RiseAppControlSupplemental -Path $output -ExpectedBasePolicyId $baseGuid
        Assert-True $lint.IsValid ('de toets accepteert de aanvulling: ' + ($lint.Errors -join '; '))

        # Een bestand uit een begeleidende map dekt nooit een startbestand van het pakket, ook niet met dezelfde naam.
        $other = @{ name = 'demo-pack'; version = '1.0.0'; installDir = 'C:\Program Files\Demo'; startFiles = @(@{ path = 'client.exe' }); children = @() }
        Assert-Throws -Action { New-RisePackSupplemental -Pack $other -BasePolicyId $baseGuid -OutputPath $output -Inventory $packInventory -CompanionsPath $file -CompanionScanner $scanner } `
            -Pattern 'geen regel voor het startbestand' -Message 'de bron van een begeleidende map is geen startbestand'

        # Ongeldige gegevens worden geweigerd, met de reden.
        $cases = @(
            @{ Path = 'C:\Program Files\Common Files\*'; Pattern = 'wildcard' }
            @{ Path = 'C:\Program Files\Common Files'; Pattern = 'too-shallow' }
            @{ Path = 'C:\Temp\Map\Onder'; Pattern = 'outside-program-files' }
            @{ Path = 'C:\Program Files\Common Files\..\Windows'; Pattern = 'dotdot' }
            @{ Path = 'C:\ProgramData\Microsoft\ClickToRun'; Pattern = 'outside-program-files' }
        )
        foreach ($case in $cases) {
            $bad = Join-Path $workspace 'pack-companions-slecht.json'
            $document = @{ schemaVersion = 1; packs = @(@{ pack = 'demo-pack'; directories = @(@{ path = $case.Path; reason = 'proef'; evidence = 'AFGELEID' }) }) }
            [System.IO.File]::WriteAllText($bad, ($document | ConvertTo-Json -Depth 6))
            $pattern = $case.Pattern
            Assert-Throws -Action { @(Get-RiseAppControlPackCompanions -PackName 'demo-pack' -Path $bad) } -Pattern $pattern -Message ('een ongeldige map wordt geweigerd: ' + $case.Path)
        }
        [System.IO.File]::WriteAllText($bad, '{"schemaVersion":2,"packs":[]}')
        Assert-Throws -Action { @(Get-RiseAppControlPackCompanions -PackName 'demo-pack' -Path $bad) } -Pattern 'schemaVersion' -Message 'een onbekende schemaVersion'
        Assert-Throws -Action { @(Get-RiseAppControlPackCompanions -PackName 'demo-pack' -Path (Join-Path $workspace 'bestaat-niet.json')) } -Pattern 'ontbreekt' -Message 'een bestand dat er niet is, met een pad dat de aanroeper koos'
    }

    $schemaPath = Join-Path $env:WINDIR 'schemas\CodeIntegrity\cipolicy.xsd'
    function Get-SchemaMessages {
        param([Parameter(Mandatory)] [string] $PolicyPath)
        $messages = New-Object System.Collections.Generic.List[string]
        $settings = New-Object System.Xml.XmlReaderSettings
        $settings.ValidationType = [System.Xml.ValidationType]::Schema
        [void] $settings.Schemas.Add($ciNamespace, $schemaPath)
        $settings.add_ValidationEventHandler([System.Xml.Schema.ValidationEventHandler] { param($sender, $e) $messages.Add($e.Message) })
        $reader = [System.Xml.XmlReader]::Create($PolicyPath, $settings)
        try {
            while ($reader.Read()) { }
        }
        finally {
            $reader.Close()
        }
        return , @($messages)
    }

    Invoke-ImageTest -Name 'Schema: de beleidsbestanden voldoen aan cipolicy.xsd van Windows' -Action {
        if (-not (Test-Path -LiteralPath $schemaPath)) {
            'SKIP: cipolicy.xsd ontbreekt' | Out-Host
            return
        }
        foreach ($file in 'allow-enforced.xml', 'allow-audit.xml', 'allow-paths.xml', 'allow-paths-audit.xml', 'deny-enforced.xml', 'deny-audit.xml', 'pack-demo.xml') {
            $messages = Get-SchemaMessages -PolicyPath (Join-Path $workspace $file)
            Assert-Equal 0 $messages.Count ("$file voldoet aan het schema: " + ($messages -join '; '))
        }
    }

    Invoke-ImageTest -Name 'Sjablonen van Windows (als ze er zijn): dezelfde opties en een geldig schema' -Action {
        $default = Get-RiseCiTemplatePath -Name DefaultWindows_Enforced
        $allowAll = Get-RiseCiTemplatePath -Name AllowAll
        if ($null -eq $default -or $null -eq $allowAll) {
            'SKIP: de voorbeeldbeleiden van Windows ontbreken' | Out-Host
            return
        }
        $allow = Join-Path $workspace 'windows-allow.xml'
        $deny = Join-Path $workspace 'windows-deny.xml'
        $allowResult = New-RiseAppControlAllowPolicy -OutputPath $allow -AllowUnresolvedPlatformSigners -RiseFileInventory $riseInventory
        $denyResult = New-RiseAppControlDenyPolicy -OutputPath $deny
        Assert-Equal 'windows' $allowResult.TemplateSource 'het sjabloon van Windows is gebruikt'
        Assert-Equal 'windows' $denyResult.TemplateSource 'het sjabloon van Windows is gebruikt'
        Assert-Equal '0,4,6,10,12,16,17,19,20' (Get-PolicyOptions -Path $allow) 'opties van de toegestane lijst'
        Assert-Equal '0,4,6,19,20' (Get-PolicyOptions -Path $deny) 'opties van de verbodsbasis'
        $templateDoc = Get-PolicyDocument -Path $allowAll
        Assert-True (@(Select-PolicyNodes -Doc $templateDoc -XPath '//ci:Rules/ci:Rule/ci:Option' | Where-Object { $_.InnerText.Trim() -eq 'Disabled:Script Enforcement' }).Count -ge 1) 'AllowAll zet zelf optie 11; de generator haalt die weg'
        if (Test-Path -LiteralPath $schemaPath) {
            foreach ($file in $allow, $deny) {
                $messages = Get-SchemaMessages -PolicyPath $file
                Assert-Equal 0 $messages.Count ("$file voldoet aan het schema: " + ($messages -join '; '))
            }
        }
    }
}
finally {
    Remove-TestWorkspace -Path $workspace
}

Write-TestSummary
