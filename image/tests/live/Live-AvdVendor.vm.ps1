Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub, in Windows PowerShell 5.1: de bouwstap Add-AvdVendor.ps1 (image/build/vm) met de ECHTE adressen van Microsoft uit image/policy/vendor/avd-installers.json,
# de echte Get-AuthenticodeSignature en de echte msi.dll, in een tijdelijke map (nooit C:\RISE). De runner heeft internet, net als de build-VM.
#
# Wat hij eist: het plan gebruikt het netwerk niet en schrijft niets; -Apply geeft afsluitcode 0 en een regel RISE-AVDVENDOR met ok true en twee bestanden; in de map vendor staan precies twee
# bestanden met de namen die het gegevensbestand verwacht, binnen de grenzen van de grootte, met een Authenticode-handtekening Valid van Microsoft Corporation (de toets leest die zelf opnieuw), de SHA-256
# uit de resultaatregel en een versie in de bestandsnaam die in de uitvoer terugkomt; er blijft niets achter in de werkmap. Wat hij alleen meldt (METING): naam, versie, grootte en SHA-256 naast de waarden
# van de laatste meting in het gegevensbestand (Microsoft publiceert nieuwe versies onder dezelfde link: een andere versie is geen fout), en hoe lang het duurde.
# Niet gemeten: de build-VM zelf (Windows 11), een dichte firewall of gehandhaafde applicatiecontrole voor Get-AuthenticodeSignature, en de grootte van de MSI's in de gallery-versie.
$imageRoot = Get-ImageRoot
$step = Join-Path $imageRoot 'build\vm\Add-AvdVendor.ps1'
$dataPath = Join-Path $imageRoot 'policy\vendor\avd-installers.json'
$data = [IO.File]::ReadAllText($dataPath) | ConvertFrom-Json

Invoke-ImageTest -Name 'Live: Add-AvdVendor.ps1 zonder -Apply gebruikt het netwerk niet en schrijft niets' -Action {
    $workspace = New-TestWorkspace
    try {
        $global:LASTEXITCODE = 0
        $output = @(& $step -Root (Join-Path $workspace 'RISE') -BuildRoot (Join-Path $workspace 'RISE-build') -DataPath $dataPath 2>&1 | ForEach-Object { [string] $_ })
        Assert-Equal 0 $global:LASTEXITCODE ('plan: afsluitcode 0: ' + ($output -join ' | '))
        Assert-True ($output[$output.Count - 1] -ceq 'RISE-AVDVENDOR {"ok":true,"plan":true}') 'de resultaatregel van het plan'
        Assert-Equal 0 @(Get-ChildItem -LiteralPath $workspace -Recurse -Force -ErrorAction SilentlyContinue).Count 'er is niets geschreven'
    }
    finally {
        Remove-TestWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Live: Add-AvdVendor.ps1 -Apply haalt de agent en de boot loader op, controleert de handtekening en de eigenschappen van het MSI en zet ze in de vendor-map' -Action {
    $workspace = New-TestWorkspace
    try {
        $root = Join-Path $workspace 'RISE'
        $buildRoot = Join-Path $workspace 'RISE-build'
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $global:LASTEXITCODE = 0
        $output = @(& $step -Apply -Root $root -BuildRoot $buildRoot -DataPath $dataPath 2>&1 | ForEach-Object { [string] $_ })
        $exit = $global:LASTEXITCODE
        $watch.Stop()
        foreach ($line in $output) { ('METING: ' + $line) | Out-Host }
        ('METING: duur van de stap (twee downloads met controles): ' + [int] $watch.Elapsed.TotalSeconds + ' seconden') | Out-Host
        Assert-Equal 0 $exit ('-Apply: afsluitcode 0: ' + (@($output | Select-Object -Last 3) -join ' | '))
        Assert-Equal 0 @($output | Where-Object { $_ -cnotmatch '\A[\x20-\x7e]*\z' }).Count 'de uitvoer is ASCII'
        $resultLine = [string] $output[$output.Count - 1]
        Assert-True ($resultLine.StartsWith('RISE-AVDVENDOR ')) ('de laatste regel is de resultaatregel: ' + $resultLine)
        $result = $resultLine.Substring('RISE-AVDVENDOR '.Length) | ConvertFrom-Json
        Assert-True ($result.ok -eq $true) 'ok is waar'
        Assert-Equal 2 @($result.files).Count 'twee bestanden in het resultaat'

        $vendor = Join-Path $root 'vendor'
        $names = @(Get-ChildItem -LiteralPath $vendor -File | ForEach-Object { $_.Name } | Sort-Object)
        Assert-Equal 2 $names.Count ('precies twee bestanden in de vendor-map: ' + ($names -join ', '))
        foreach ($installer in @($data.installers)) {
            $regex = New-Object System.Text.RegularExpressions.Regex([string] $installer.fileNamePattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
            $matching = @($names | Where-Object { $regex.IsMatch($_) })
            Assert-Equal 1 $matching.Count ($installer.id + ': een bestand dat past op het patroon van het gegevensbestand')
            $path = Join-Path $vendor $matching[0]
            $length = (Get-Item -LiteralPath $path).Length
            Assert-True ($length -ge [int64] $installer.minBytes -and $length -le [int64] $installer.maxBytes) ($installer.id + ': de grootte ligt binnen de grenzen: ' + $length)

            # De toets leest de handtekening zelf opnieuw: dezelfde eis als die van register-host.ps1 straks.
            $signature = Get-AuthenticodeSignature -LiteralPath $path
            Assert-Equal 'Valid' ([string] $signature.Status) ($installer.id + ': Authenticode-handtekening Valid (' + $signature.StatusMessage + ')')
            Assert-True ([string] $signature.SignerCertificate.Subject -match '(^|, )CN=Microsoft Corporation(,|$)') ($installer.id + ': de uitgever is Microsoft Corporation: ' + $signature.SignerCertificate.Subject)

            $entry = @($result.files | Where-Object { $_.id -ceq $installer.id })
            Assert-Equal 1 $entry.Count ($installer.id + ': een regel in het resultaat')
            Assert-Equal $matching[0] ([string] $entry[0].name) ($installer.id + ': de naam in het resultaat')
            $sha = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
            Assert-Equal $sha ([string] $entry[0].sha256) ($installer.id + ': de SHA-256 in het resultaat is die van het bestand')
            Assert-True ($matching[0] -match ('-' + [regex]::Escape([string] $entry[0].version) + '\.msi$')) ($installer.id + ': de versie in het resultaat staat in de bestandsnaam')
            Assert-True (@($output | Where-Object { $_ -like ('*' + $matching[0] + '*versie ' + $entry[0].version + '*SHA-256 ' + $sha + '*') }).Count -eq 1) ($installer.id + ': de uitvoer noemt naam, versie en SHA-256')
            $measured = $installer.measured
            if ([string] $measured.sha256 -ceq $sha) { ('METING: ' + $installer.id + ': gelijk aan de laatste meting (' + $measured.on + ', versie ' + $measured.version + ')') | Out-Host }
            else { ('METING: ' + $installer.id + ': ANDERS dan de laatste meting van ' + $measured.on + ' (toen ' + $measured.version + ' met SHA-256 ' + $measured.sha256 + '; nu ' + $entry[0].version + ' met ' + $sha + ', ' + $length + ' bytes)') | Out-Host }
        }
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $buildRoot 'work\vendor'))) 'de werkmap is opgeruimd'

        # Een tweede keer met -Apply vervangt hetzelfde bestand en laat er nog steeds twee staan.
        $global:LASTEXITCODE = 0
        $again = @(& $step -Apply -Root $root -BuildRoot $buildRoot -DataPath $dataPath 2>&1 | ForEach-Object { [string] $_ })
        Assert-Equal 0 $global:LASTEXITCODE ('een tweede keer: afsluitcode 0: ' + (@($again | Select-Object -Last 3) -join ' | '))
        Assert-Equal 2 @(Get-ChildItem -LiteralPath $vendor -File).Count 'na een tweede keer staan er nog steeds twee bestanden'
    }
    finally {
        Remove-TestWorkspace -Path $workspace
    }
}

Write-TestSummary
