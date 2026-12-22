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
