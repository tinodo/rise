Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Live meting op de wegwerp-runner van GitHub, zonder VM: de ondertekenaars van de installatiebestanden van de
# AVD-agent en de boot loader. De toets downloadt de twee MSI's van de links op Learn (Add session hosts to a host
# pool), controleert de Authenticode-handtekening van elk MSI, pakt ze uit met msiexec /a (een beheerdersinstallatie
# naar een map: er draait geen installatie en er komt niets op de machine) en laat ConfigCI de ondertekenaars van de
# bestanden lezen. Het logboek toont per ondertekenaar de uitgever, de CA, de TBS-hash die ConfigCI in een regel zet
# en de bestanden met hun originele naam en versie. Dat levert de waarden voor platform-signers.json; een mens zet de
# status. Alles staat in een tijdelijke map die de toets verwijdert. Er wordt niets in de repository opgeslagen.
$imageRoot = Get-ImageRoot
Import-Module (Join-Path $imageRoot 'policy\appcontrol\RiseAppControlPolicy.psm1') -Force

$sources = @(
    @{ Name = 'agent'; Title = 'Azure Virtual Desktop Agent'; Url = 'https://go.microsoft.com/fwlink/?linkid=2310011' }
    @{ Name = 'bootloader'; Title = 'Azure Virtual Desktop Agent Bootloader'; Url = 'https://go.microsoft.com/fwlink/?linkid=2311028' }
)

function Get-SimpleName {
    param([System.Security.Cryptography.X509Certificates.X509Certificate2] $Certificate, [bool] $Issuer)
    return $Certificate.GetNameInfo([System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $Issuer)
}

function Get-CertificateEkus {
    param([System.Security.Cryptography.X509Certificates.X509Certificate2] $Certificate)
    $ekus = @()
    foreach ($extension in $Certificate.Extensions) {
        if ($extension -is [System.Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]) {
            foreach ($oid in $extension.EnhancedKeyUsages) { $ekus += ($oid.Value + ' ' + $oid.FriendlyName) }
        }
    }
    return @($ekus)
}

function ConvertFrom-PolicyEkuValue {
    # In een beleid is een EKU een hexwaarde: type (01), lengte en de DER-bytes van de OID, zoals 010A2B0601040182370A0306.
    param([Parameter(Mandatory)] [string] $Hex)
    $bytes = New-Object byte[] ($Hex.Length / 2)
    for ($i = 0; $i -lt $bytes.Length; $i++) { $bytes[$i] = [Convert]::ToByte($Hex.Substring(2 * $i, 2), 16) }
    if ($bytes.Length -lt 3) { return $Hex }
    $first = [int] $bytes[2]
    $parts = New-Object System.Collections.Generic.List[string]
    $parts.Add([string] [int] [Math]::Floor($first / 40))
    $parts.Add([string] ($first % 40))
    $value = 0
    for ($i = 3; $i -lt $bytes.Length; $i++) {
        $value = ($value -shl 7) -bor ([int] $bytes[$i] -band 0x7F)
        if (([int] $bytes[$i] -band 0x80) -eq 0) {
            $parts.Add([string] $value)
            $value = 0
        }
    }
    return ($parts -join '.')
}

function Measure-Msi {
    param([Parameter(Mandatory)] [hashtable] $Source, [Parameter(Mandatory)] [string] $Work)

    $prefix = 'AVD-MSI ' + $Source.Name + ': '
    $msi = Join-Path $Work ($Source.Name + '.msi')
    $response = Invoke-WebRequest -Uri $Source.Url -OutFile $msi -PassThru -MaximumRedirection 10
    $finalUri = $response.BaseResponse.RequestMessage.RequestUri
    ($prefix + $Source.Title + ' | download van ' + $finalUri.Host + ' | ' + (Get-Item -LiteralPath $msi).Length + ' bytes | SHA-256 ' + (Get-FileHash -LiteralPath $msi -Algorithm SHA256).Hash) | Out-Host

    $header = [System.IO.File]::ReadAllBytes($msi)[0..7]
    Assert-Equal 'D0CF11E0A1B11AE1' (($header | ForEach-Object { $_.ToString('X2') }) -join '') "$($Source.Name) is een MSI (OLE-kop)"

    # De handtekening van het MSI zelf.
    $signature = Get-AuthenticodeSignature -LiteralPath $msi
    Assert-True ($null -ne $signature.SignerCertificate) "$($Source.Name): het MSI heeft een handtekening"
    $chain = New-Object System.Security.Cryptography.X509Certificates.X509Chain
    $chain.ChainPolicy.RevocationMode = [System.Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
    $null = $chain.Build($signature.SignerCertificate)
    $names = @($chain.ChainElements | ForEach-Object { Get-SimpleName -Certificate $_.Certificate -Issuer $false })
    ($prefix + 'handtekening van het MSI: status ' + $signature.Status + ' | uitgever ' + (Get-SimpleName -Certificate $signature.SignerCertificate -Issuer $false) +
        ' | CA ' + (Get-SimpleName -Certificate $signature.SignerCertificate -Issuer $true) + ' | keten (blad eerst): ' + ($names -join ' > ')) | Out-Host
    Assert-Equal 'Valid' ([string] $signature.Status) "$($Source.Name): de handtekening van het MSI is geldig"

    # Uitpakken met msiexec /a: een beheerdersinstallatie naar een map.
    $target = Join-Path $Work ($Source.Name + '-files')
    New-Item -ItemType Directory -Path $target | Out-Null
    $arguments = @('/a', ('"' + $msi + '"'), '/qn', ('TARGETDIR="' + $target + '"'))
    $process = Start-Process -FilePath (Join-Path $env:WINDIR 'System32\msiexec.exe') -ArgumentList $arguments -Wait -PassThru -NoNewWindow
    Assert-Equal 0 $process.ExitCode "$($Source.Name): msiexec /a pakt het MSI uit (exitcode)"
    $files = @(Get-ChildItem -LiteralPath $target -Recurse -File | Where-Object { $_.Extension -in '.exe', '.dll', '.sys', '.ps1', '.psm1' })
    ($prefix + 'uitgepakt: ' + @(Get-ChildItem -LiteralPath $target -Recurse -File).Count + ' bestanden, waarvan ' + $files.Count + ' programma''s, bibliotheken en scripts') | Out-Host
    Assert-True ($files.Count -gt 0) "$($Source.Name): het MSI bevat programma's of bibliotheken"

    # De ondertekenaars van de bestanden, zoals ConfigCI ze in een regel zet.
    $inventory = Get-RiseCiFileInventory -Directory $target -Level FilePublisher
    $signers = @($inventory.Signers)
    ($prefix + 'ConfigCI: ' + $signers.Count + ' ondertekenaar(s), ' + @($inventory.Hashes).Count + ' hashregel(s) voor bestanden zonder bruikbare handtekening') | Out-Host
    foreach ($signer in ($signers | Sort-Object Publisher, RootValue)) {
        $signerFiles = @($signer.Files | Sort-Object FileName)
        $programs = @($signerFiles | Where-Object { $_.FileName -like '*.exe' } | ForEach-Object { $_.FileName + ' ' + $_.MinimumFileVersion })
        ($prefix + 'ondertekenaar | uitgever ' + $signer.Publisher + ' | CA ' + $signer.Name + ' | CertRoot ' + $signer.RootType + ' ' + $signer.RootValue + ' | ' + $signerFiles.Count + ' bestand(en), waarvan ' + $programs.Count + ' programma''s: ' + ($programs -join '; ')) | Out-Host
        $products = @($signerFiles | ForEach-Object { $_.ProductName } | Where-Object { $_ } | Sort-Object -Unique)
        if ($products.Count -gt 0) { ($prefix + '  producten: ' + ($products -join '; ')) | Out-Host }
        $ruleEkus = @($signer.Ekus | ForEach-Object { $_.Value + ' ' + $_.FriendlyName })
        ($prefix + '  EKU''s in de regel van ConfigCI: ' + $(if ($ruleEkus.Count -gt 0) { $ruleEkus -join '; ' } else { 'geen' })) | Out-Host
        $example = @($signerFiles | Where-Object { $_.FileName -like '*.exe' -and $_.Source } | Select-Object -First 1)
        if ($example.Count -eq 0) { $example = @($signerFiles | Where-Object { $_.Source } | Select-Object -First 1) }
        if ($example.Count -eq 1) {
            $examplePath = Join-Path $target $example[0].Source
            if (Test-Path -LiteralPath $examplePath -PathType Leaf) {
                $exampleSignature = Get-AuthenticodeSignature -LiteralPath $examplePath
                if ($null -ne $exampleSignature.SignerCertificate) {
                    ($prefix + '  EKU''s van het bladcertificaat van ' + $example[0].FileName + ': ' + ((Get-CertificateEkus -Certificate $exampleSignature.SignerCertificate) -join '; ')) | Out-Host
                    $exampleChain = New-Object System.Security.Cryptography.X509Certificates.X509Chain
                    $exampleChain.ChainPolicy.RevocationMode = [System.Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
                    $null = $exampleChain.Build($exampleSignature.SignerCertificate)
                    $exampleNames = @($exampleChain.ChainElements | ForEach-Object { Get-SimpleName -Certificate $_.Certificate -Issuer $false })
                    ($prefix + '  keten van ' + $example[0].FileName + ' (blad eerst): ' + ($exampleNames -join ' > ')) | Out-Host
                }
            }
        }
    }
    $unsigned = @($inventory.Hashes | ForEach-Object { $_.Source } | Sort-Object -Unique)
    if ($unsigned.Count -gt 0) {
        $byExtension = @($unsigned | Group-Object { [System.IO.Path]::GetExtension($_).ToLowerInvariant() } | Sort-Object Name | ForEach-Object { $_.Name + '=' + $_.Count })
        ($prefix + 'zonder bruikbare handtekening (hash): ' + $unsigned.Count + ' bestand(en), ' + @($inventory.Hashes).Count + ' hashregel(s); per soort: ' + ($byExtension -join ', ')) | Out-Host
        $libraries = @($unsigned | Where-Object { $_ -match '\.(exe|dll)$' })
        if ($libraries.Count -gt 0) { ($prefix + '  programma''s en bibliotheken zonder handtekening: ' + ($libraries -join '; ')) | Out-Host }
    }
    return [pscustomobject]@{ Signers = $signers.Count; Unsigned = $unsigned.Count; Files = $files.Count }
}

Invoke-ImageTest -Name 'Live: de ondertekenaars die DefaultWindows_Enforced in gebruikersmodus toestaat (statisch, er wordt geen beleid geladen)' -Action {
    $path = Get-RiseCiTemplatePath -Name DefaultWindows_Enforced
    Assert-True ($null -ne $path) 'DefaultWindows_Enforced.xml staat op de runner'
    ('Windows op de runner: ' + [Environment]::OSVersion.Version.ToString() + '; sjabloon ' + (Split-Path -Leaf $path)) | Out-Host
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load($path)
    $ns = New-Object System.Xml.XmlNamespaceManager($xml.NameTable)
    $ns.AddNamespace('si', 'urn:schemas-microsoft-com:sipolicy')
    $ekuValues = @{}
    foreach ($eku in @($xml.SelectNodes('//si:EKUs/si:EKU', $ns))) { $ekuValues[$eku.GetAttribute('ID')] = $eku.GetAttribute('Value') }
    $scenario = $xml.SelectSingleNode('//si:SigningScenario[@Value="12"]', $ns)
    Assert-True ($null -ne $scenario) 'het sjabloon heeft een gebruikersmodus (signing scenario 12)'
    $allowed = @($scenario.SelectNodes('.//si:AllowedSigner', $ns) | ForEach-Object { $_.GetAttribute('SignerId') })
    ('Sjabloon: ' + $allowed.Count + ' toegestane ondertekenaars in gebruikersmodus') | Out-Host
    foreach ($id in $allowed) {
        $signer = $xml.SelectSingleNode('//si:Signer[@ID="' + $id + '"]', $ns)
        if ($null -eq $signer) { "Sjabloon: $id | ondertekenaar niet gevonden" | Out-Host; continue }
        $root = $signer.SelectSingleNode('si:CertRoot', $ns)
        $publisher = $signer.SelectSingleNode('si:CertPublisher', $ns)
        $ekus = @($signer.SelectNodes('si:CertEKU', $ns) | ForEach-Object { $ekuId = $_.GetAttribute('ID'); if ($ekuValues.ContainsKey($ekuId)) { ConvertFrom-PolicyEkuValue -Hex $ekuValues[$ekuId] } else { $ekuId } })
        $limits = @($signer.SelectNodes('si:FileAttribRef', $ns) | ForEach-Object { $_.GetAttribute('RuleID') })
        ('Sjabloon: ' + $id + ' | ' + $signer.GetAttribute('Name') + ' | CertRoot ' + $root.GetAttribute('Type') + ' ' + $root.GetAttribute('Value') +
            $(if ($null -ne $publisher) { ' | uitgever ' + $publisher.GetAttribute('Value') } else { '' }) +
            $(if ($ekus.Count -gt 0) { ' | EKU ' + ($ekus -join ', ') } else { '' }) +
            $(if ($limits.Count -gt 0) { ' | beperkt tot ' + ($limits -join ', ') } else { '' })) | Out-Host
    }
    Assert-Equal '1.3.6.1.4.1.311.10.3.6' (ConvertFrom-PolicyEkuValue -Hex '010A2B0601040182370A0306') 'de decoder geeft de OID van Windows System Component Verification'
}

Invoke-ImageTest -Name 'Live: de ondertekenaars van de AVD-agent en de boot loader uit hun MSI (download, handtekening, uitpakken, ConfigCI)' -Action {
    Assert-True (Test-RiseConfigCiAvailable) 'ConfigCI hoort op de runner te staan'
    $work = New-TestWorkspace
    try {
        foreach ($source in $sources) {
            $measured = Measure-Msi -Source $source -Work $work
            Assert-True ($measured.Signers -ge 1) "$($source.Name): minstens een ondertekenaar in de bestanden"
        }
    }
    finally {
        Remove-TestWorkspace -Path $work
    }
}

Write-TestSummary
