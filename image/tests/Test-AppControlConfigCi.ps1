Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# De toets met ConfigCI: compileren met ConvertFrom-CIPolicy en bestanden scannen met New-CIPolicy. Waar ConfigCI
# ontbreekt (Windows PowerShell 5.1 met de module), drukt elke toets een regel 'SKIP: ConfigCI ontbreekt' af en
# telt hij als geslaagd. In de CI op de runner van GitHub draaien ze echt.
$policyRoot = Join-Path (Get-ImageRoot) 'policy\appcontrol'
$module = Import-Module (Join-Path $policyRoot 'RiseAppControlPolicy.psm1') -Force -PassThru
$workspace = New-TestWorkspace
$configCi = Test-RiseConfigCiAvailable
$ciNamespace = 'urn:schemas-microsoft-com:sipolicy'

function Get-PolicyDocument {
    param([Parameter(Mandatory)] [string] $Path)
    $doc = New-Object System.Xml.XmlDocument
    $doc.Load($Path)
    return $doc
}

function Select-PolicyNodes {
    param(
        [Parameter(Mandatory)] [System.Xml.XmlDocument] $Doc,
        [Parameter(Mandatory)] [string] $XPath
    )
    $manager = New-Object System.Xml.XmlNamespaceManager($Doc.NameTable)
    $manager.AddNamespace('ci', $ciNamespace)
    foreach ($node in $Doc.SelectNodes($XPath, $manager)) { $node }
}

function Get-TemplateArguments {
    # Zonder voorbeeldbeleid van Windows valt de generator terug op het eigen skelet.
    $arguments = @{}
    if ($null -eq (Get-RiseCiTemplatePath -Name DefaultWindows_Enforced) -or $null -eq (Get-RiseCiTemplatePath -Name AllowAll)) {
        $arguments['AllowSkeleton'] = $true
    }
    return $arguments
}

function Get-SignedSampleFile {
    # Een bestand met een ingebouwde handtekening: de eigen System.Management.Automation.dll van deze PowerShell.
    foreach ($name in 'System.Management.Automation.dll', 'Microsoft.PowerShell.Commands.Utility.dll') {
        $candidate = Join-Path $PSHOME $name
        if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }
        $signature = Get-AuthenticodeSignature -LiteralPath $candidate
        if ($null -ne $signature.SignerCertificate) { return $candidate }
    }
    return $null
}

try {
    Invoke-ImageTest -Name 'ConfigCI: zonder de module weigeren de functies met een duidelijke melding' -Action {
        & $module { $script:ConfigCiAvailable = $false }
        try {
            Assert-True (-not (Test-RiseConfigCiAvailable)) 'het antwoord blijft in het geheugen'
            Assert-Throws -Action { ConvertTo-RiseCip -XmlPath (Join-Path $workspace 'x.xml') -CipPath (Join-Path $workspace 'x.cip') } `
                -Pattern 'ConfigCI ontbreekt' -Message 'compileren zonder ConfigCI'
            Assert-Throws -Action { Get-RiseCiFileInventory -Directory $workspace } `
                -Pattern 'ConfigCI ontbreekt' -Message 'scannen zonder ConfigCI'
        }
        finally {
            $null = Test-RiseConfigCiAvailable -Refresh
        }
        if (-not $configCi) { 'SKIP: ConfigCI ontbreekt' | Out-Host }
    }

    Invoke-ImageTest -Name 'ConfigCI: de vier basisbeleiden compileren met ConvertFrom-CIPolicy' -Action {
        if (-not $configCi) { 'SKIP: ConfigCI ontbreekt' | Out-Host; return }
        $arguments = Get-TemplateArguments
        $riseInventory = New-RiseCiInventory -Hashes @(
            [pscustomobject]@{ Name = 'rise-check.ps1 Hash Sha256'; Hash = ('AB' * 32); Source = 'rise-check.ps1' })
        $cips = @{}
        $allowAudit = Join-Path $workspace 'allow-audit.xml'
        $allowEnforced = Join-Path $workspace 'allow-enforced.xml'
        $denyAudit = Join-Path $workspace 'deny-audit.xml'
        $denyEnforced = Join-Path $workspace 'deny-enforced.xml'
        $null = New-RiseAppControlAllowPolicy -OutputPath $allowAudit -Audit -RiseFileInventory $riseInventory @arguments
        $null = New-RiseAppControlAllowPolicy -OutputPath $allowEnforced -AllowUnresolvedPlatformSigners -RiseFileInventory $riseInventory @arguments
        $null = New-RiseAppControlDenyPolicy -OutputPath $denyAudit -Audit @arguments
        $null = New-RiseAppControlDenyPolicy -OutputPath $denyEnforced @arguments
        foreach ($name in 'allow-audit', 'allow-enforced', 'deny-audit', 'deny-enforced') {
            $result = ConvertTo-RiseCip -XmlPath (Join-Path $workspace ($name + '.xml')) -CipPath (Join-Path $workspace ($name + '.cip'))
            Assert-True ($result.Length -gt 0) "$name.cip is niet leeg"
            Assert-Equal 64 $result.Sha256.Length 'er is een SHA-256 van het bestand'
            $cips[$name] = $result.Sha256
        }
        Assert-True ($cips['deny-audit'] -ne $cips['deny-enforced']) 'de audit- en de gehandhaafde verbodsbasis verschillen'
        Assert-True ($cips['allow-audit'] -ne $cips['allow-enforced']) 'de audit- en de gehandhaafde toegestane lijst verschillen'
        Assert-Throws -Action { ConvertTo-RiseCip -XmlPath (Join-Path $workspace 'bestaat-niet.xml') -CipPath (Join-Path $workspace 'x.cip') } `
            -Pattern 'ontbreekt' -Message 'een beleidsbestand dat niet bestaat'
    }

    Invoke-ImageTest -Name 'ConfigCI: een scan geeft hash-regels, FilePublisher-regels en de aanvulling van een pakket compileert' -Action {
        if (-not $configCi) { 'SKIP: ConfigCI ontbreekt' | Out-Host; return }
        $signedFile = Get-SignedSampleFile
        $unsignedSource = Join-Path $env:WINDIR 'System32\whoami.exe'
        Assert-True (Test-Path -LiteralPath $unsignedSource) 'whoami.exe is er op elke Windows'
        $installDir = Join-Path $workspace 'install'
        New-Item -ItemType Directory -Path $installDir | Out-Null
        Copy-Item -LiteralPath $unsignedSource -Destination (Join-Path $installDir 'app.exe')
        if ($null -ne $signedFile) { Copy-Item -LiteralPath $signedFile -Destination (Join-Path $installDir 'lib.dll') }
        $pack = @{
            name = 'ci-test'
            version = '1.0.0'
            installDir = 'C:\Program Files\RISE CI Test'
            startFiles = @(@{ path = 'app.exe' })
            children = @()
        }
        $baseId = (Get-RiseAppControlPolicyId -Role AllowBase).ToString('B')
        $path = Join-Path $workspace 'pack-ci-test.xml'
        $result = New-RisePackSupplemental -Pack $pack -BasePolicyId $baseId -OutputPath $path -InstallDir $installDir
        Assert-True ($result.HashRules -ge 1) 'het bestand zonder handtekening krijgt hash-regels'
        $doc = Get-PolicyDocument -Path $path
        $sources = @(Select-PolicyNodes -Doc $doc -XPath '//ci:FileRules/ci:Allow[@Hash]')
        Assert-True ($sources.Count -ge 1) 'de hash-regels staan in het beleid'
        if ($null -ne $signedFile) {
            Assert-True ($result.SignerRules -ge 1) 'het ondertekende bestand krijgt een regel op ondertekenaar'
            Assert-True ($result.FileRules -ge 1) 'de regel noemt het bestand'
            Assert-Equal 0 @(Select-PolicyNodes -Doc $doc -XPath '//ci:Signers/ci:Signer[not(ci:FileAttribRef)]').Count 'geen regel op de hele uitgever'
            $info = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($signedFile)
            $attrib = @(Select-PolicyNodes -Doc $doc -XPath '//ci:FileRules/ci:FileAttrib')[0]
            Assert-Equal $info.OriginalFilename $attrib.GetAttribute('FileName') 'de regel volgt de originele bestandsnaam'
            Assert-Equal $info.ProductName $attrib.GetAttribute('ProductName') 'de regel volgt de productnaam'
        }
        else {
            'SKIP: er is geen ondertekend bestand om te scannen' | Out-Host
        }
        $lint = Test-RiseAppControlSupplemental -Path $path -ExpectedBasePolicyId $baseId
        Assert-True $lint.IsValid ('de toets accepteert de aanvulling: ' + ($lint.Errors -join '; '))
        $compiled = ConvertTo-RiseCip -XmlPath $path -CipPath (Join-Path $workspace 'pack-ci-test.cip')
        Assert-True ($compiled.Length -gt 0) 'de aanvulling compileert'
    }

    Invoke-ImageTest -Name 'ConfigCI: bestanden op pad (-Files) geven een aanvulling, en het script van RISE staat op hash' -Action {
        if (-not $configCi) { 'SKIP: ConfigCI ontbreekt' | Out-Host; return }
        $unsignedSource = Join-Path $env:WINDIR 'System32\whoami.exe'
        $pack = @{
            name = 'ci-files'
            version = '1.0.0'
            installDir = 'C:\Program Files\RISE CI Files'
            startFiles = @(@{ path = 'whoami.exe' })
            children = @()
        }
        $baseId = (Get-RiseAppControlPolicyId -Role AllowBase).ToString('B')
        $path = Join-Path $workspace 'pack-ci-files.xml'
        $files = @($unsignedSource)
        $signedFile = Get-SignedSampleFile
        if ($null -ne $signedFile) { $files += $signedFile }
        $result = New-RisePackSupplemental -Pack $pack -BasePolicyId $baseId -OutputPath $path -Files $files
        Assert-True ($result.HashRules -ge 1) 'het bestand krijgt hash-regels'
        if ($null -ne $signedFile) {
            $doc = Get-PolicyDocument -Path $path
            $info = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($signedFile)
            $attrib = @(Select-PolicyNodes -Doc $doc -XPath '//ci:FileRules/ci:FileAttrib')[0]
            Assert-Equal $info.OriginalFilename $attrib.GetAttribute('FileName') 'de regel volgt de originele bestandsnaam'
            Assert-Equal $info.ProductName $attrib.GetAttribute('ProductName') 'de productnaam wordt ook in de modus -Files gelezen'
        }

        $script = Join-Path $workspace 'rise-check.ps1'
        Set-Content -LiteralPath $script -Value 'Write-Output ''RISE''' -Encoding Ascii
        $inventory = Get-RiseCiFileInventory -Files @($script) -Level Hash -IncludeScripts
        $flat = (Get-FileHash -LiteralPath $script -Algorithm SHA256).Hash
        $hashes = @($inventory.Hashes | ForEach-Object { $_.Hash })
        Assert-True ($hashes -contains $flat) 'de gewone SHA-256 van het script staat als regel in de inventaris'
        Assert-Equal 0 @($inventory.Signers).Count 'een script zonder handtekening heeft geen ondertekenaar'
        foreach ($entry in $inventory.Hashes) {
            Assert-True ($entry.Source -eq 'rise-check.ps1') 'de bron is de bestandsnaam en geen pad van deze machine'
            Assert-True ($entry.Name -notmatch '[A-Za-z]:\\') 'de naam van de regel bevat geen pad'
        }
        $allow = Join-Path $workspace 'allow-rise.xml'
        $arguments = Get-TemplateArguments
        $null = New-RiseAppControlAllowPolicy -OutputPath $allow -Audit -RiseFiles @($script) @arguments
        $doc = Get-PolicyDocument -Path $allow
        $inPolicy = @(Select-PolicyNodes -Doc $doc -XPath '//ci:FileRules/ci:Allow[@Hash]' | ForEach-Object { $_.GetAttribute('Hash') })
        Assert-True ($inPolicy -contains $flat) 'het script van RISE staat op hash in de toegestane lijst'
    }
}
finally {
    Remove-TestWorkspace -Path $workspace
}

Write-TestSummary
