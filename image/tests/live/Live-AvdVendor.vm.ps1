Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')
. (Join-Path $PSScriptRoot '..\BuildPolicyHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub, in Windows PowerShell 5.1: de bouwstap Add-AvdVendor.ps1 (image/build/vm) met de ECHTE adressen van Microsoft uit image/policy/vendor/avd-installers.json,
# de echte Get-AuthenticodeSignature en de echte msi.dll, in een tijdelijke map (nooit C:\RISE). De runner heeft internet, net als de build-VM.
#
# Wat hij eist: het plan gebruikt het netwerk niet en schrijft niets; -Apply geeft afsluitcode 0 en een regel RISE-AVDVENDOR met ok true en twee bestanden; in de map vendor staan precies twee
# bestanden met de namen die het gegevensbestand verwacht, binnen de grenzen van de grootte, met een Authenticode-handtekening Valid van Microsoft Corporation (de toets leest die zelf opnieuw), de SHA-256
# uit de resultaatregel en een versie in de bestandsnaam die in de uitvoer terugkomt; er blijft niets achter in de werkmap. Wat hij alleen meldt (METING): naam, versie, grootte en SHA-256 naast de waarden
# van de laatste meting in het gegevensbestand (Microsoft publiceert nieuwe versies onder dezelfde link: een andere versie is geen fout), en hoe lang het duurde.
# Niet gemeten: de build-VM zelf (Windows 11), gehandhaafde applicatiecontrole voor Get-AuthenticodeSignature, en de grootte van de MSI's in de gallery-versie. De derde toets meet wel de handtekening zonder netwerk (de
# servers voor het intrekken van certificaten zijn dan onbereikbaar, zoals op een VM van een student met een dichte firewall): de runner is Windows Server 2025, de VM Windows 11, maar de controle van de keten is dezelfde.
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

# De VM van een student heeft een dichte firewall: register-host.ps1 controleert de handtekening dan zonder de servers voor het intrekken van certificaten (CRL, OCSP). Deze toets legt een uitgaande blokkade op het
# programma powershell.exe (Windows PowerShell 5.1: dit proces en zijn kinderen bereiken het netwerk niet meer; de runner-agent loopt via andere programma's), maakt de cache van certificaten leeg en laat een
# eigen, koud proces de echte MSI's controleren met Test-RiseVendorMsi, dezelfde functie als register-host.ps1 voor een expliciet pad gebruikt (zonder manifest, met de handtekening en de uitgever). De blokkade
# wordt eerst bewezen (voor de regel lukt een verbinding met go.microsoft.com, erna niet) en in finally verwijderd.
Invoke-ImageTest -Name 'Live: de handtekening van de echte MSI''s is Valid als het netwerk dicht is en de cache van certificaten leeg (zoals op een VM met een dichte firewall), gemeten met Test-RiseVendorMsi in een eigen proces' -Action {
    Import-Module (Join-Path $imageRoot 'payload\scripts\lib\RiseVm.psm1') -Force -DisableNameChecking
    $workspace = New-TestWorkspace
    $program = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $ruleName = 'rise-live-vendor-offline'
    $cacheRoot = Join-Path $env:USERPROFILE 'AppData\LocalLow\Microsoft\CryptnetUrlCache'
    $countCache = { if (Test-Path -LiteralPath $cacheRoot) { @(Get-ChildItem -LiteralPath $cacheRoot -Recurse -Force -File -ErrorAction SilentlyContinue).Count } else { 0 } }
    $canConnect = {
        $client = New-Object System.Net.Sockets.TcpClient
        try { return [bool] ($client.ConnectAsync('go.microsoft.com', 443).Wait(15000) -and $client.Connected) }
        catch { return $false }
        finally { $client.Close() }
    }
    $ruleAdded = $false
    try {
        $root = Join-Path $workspace 'RISE'
        $global:LASTEXITCODE = 0
        $output = @(& $step -Apply -Root $root -BuildRoot (Join-Path $workspace 'RISE-build') -DataPath $dataPath 2>&1 | ForEach-Object { [string] $_ })
        Assert-Equal 0 $global:LASTEXITCODE ('-Apply: afsluitcode 0: ' + (@($output | Select-Object -Last 3) -join ' | '))
        $files = @(Get-ChildItem -LiteralPath (Join-Path $root 'vendor') -Filter '*.msi' -File | Sort-Object Name)
        Assert-Equal 2 $files.Count 'twee installatiebestanden'

        Assert-True (& $canConnect) 'voor de blokkade bereikt dit proces go.microsoft.com (anders zegt de meting niets)'
        New-NetFirewallRule -Name $ruleName -DisplayName $ruleName -Direction Outbound -Action Block -Program $program -Profile Any | Out-Null
        $ruleAdded = $true
        Assert-True (-not (& $canConnect)) 'na de blokkade bereikt dit proces go.microsoft.com niet meer: de servers voor het intrekken van certificaten zijn onbereikbaar'

        # De eerste controle moet koud zijn, zoals op een VM die net uit het image komt: de cache van certificaten van deze gebruiker leeg.
        $previous = $ErrorActionPreference
        try { $ErrorActionPreference = 'Continue'; $null = & (Join-Path $env:WINDIR 'System32\certutil.exe') -urlcache '*' delete 2>&1 }
        finally { $ErrorActionPreference = $previous }
        if (Test-Path -LiteralPath $cacheRoot) { Get-ChildItem -LiteralPath $cacheRoot -Recurse -Force -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue }
        ('METING: bestanden in de cache van certificaten voor de controle: ' + (& $countCache)) | Out-Host

        $libModule = Join-Path $imageRoot 'payload\scripts\lib\RiseVm.psm1'
        $elsewhere = Join-Path $workspace 'andere-map'
        $quoted = (@($files | ForEach-Object { '''' + $_.FullName + '''' }) -join ',')
        $command = '$ErrorActionPreference = ''Stop''; Import-Module ''' + $libModule + ''' -Force -DisableNameChecking; ' +
            'foreach ($path in @(' + $quoted + ')) { $watch = [System.Diagnostics.Stopwatch]::StartNew(); ' +
            '$result = Test-RiseVendorMsi -Path $path -VendorDirectory ''' + $elsewhere + ''' -ManifestPath ''''; $watch.Stop(); ' +
            '[pscustomobject]@{ name = [System.IO.Path]::GetFileName($path); ok = $result.Ok; code = $result.Code; detail = $result.Detail; ms = [int] $watch.Elapsed.TotalMilliseconds } | ConvertTo-Json -Compress }'
        $lines = @()
        try {
            $ErrorActionPreference = 'Continue'
            $global:LASTEXITCODE = 0
            $lines = @(& $program -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $command 2>&1 | ForEach-Object { [string] $_ })
        }
        finally { $ErrorActionPreference = $previous }
        $childExit = [int] $global:LASTEXITCODE
        foreach ($line in $lines) { ('METING: eigen proces: ' + $line) | Out-Host }
        ('METING: bestanden in de cache van certificaten na de controle: ' + (& $countCache) + ' (0: er is niets opgehaald)') | Out-Host
        Assert-Equal 0 $childExit ('het eigen proces eindigt met afsluitcode 0: ' + ($lines -join ' | '))
        $parsed = @($lines | Where-Object { $_.StartsWith('{') } | ForEach-Object { $_ | ConvertFrom-Json })
        Assert-Equal 2 $parsed.Count ('twee uitkomsten van het eigen proces: ' + ($lines -join ' | '))
        foreach ($item in $parsed) {
            ('METING: ' + $item.detail + ' zonder netwerk en met een lege cache, ' + $item.ms + ' ms') | Out-Host
            Assert-True ($item.ok -eq $true) ($item.name + ': de controle slaagt zonder netwerk: code ' + $item.code + ', ' + $item.detail)
        }
    }
    finally {
        if ($ruleAdded) {
            Remove-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue
            if ($null -ne (Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue)) { & (Join-Path $env:WINDIR 'System32\netsh.exe') advfirewall firewall delete rule name=$ruleName | Out-Null }
        }
        Remove-TestWorkspace -Path $workspace
    }
    Assert-True ($null -eq (Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue)) 'de blokkade is weer weg'
}

# De hele keten met de echte bestanden, zoals de bouw hem straks draait: Add-AvdVendor.ps1 haalt de MSI's op (in de scratchmap van een nagemaakte build-VM), Build-Policy.ps1 zet ze met de echte scan van ConfigCI
# en de echte compiler op hash op de toegestane lijst en legt ze vast in manifest.json, en Test-RiseVendorMsi (register-host.ps1) controleert ze daartegen. De scan van het testpakket, van de map Windows, het zetten
# van de grootte van het logboek en de controle van de platformpaden zijn nep: Live-BuildPolicy.vm.ps1 meet de eerste drie echt en Live-PlatformPaths.vm.ps1 de laatste.
Invoke-ImageTest -Name 'Live: de echte MSI''s gaan door de bouw: Add-AvdVendor.ps1, Build-Policy.ps1 met de echte scan en compiler (hashregels en manifest.json) en Test-RiseVendorMsi leest ze daartegen' -Action {
    Import-Module (Join-Path $imageRoot 'payload\scripts\lib\RiseAppControl.psm1') -Force -DisableNameChecking
    Import-Module (Join-Path $imageRoot 'policy\appcontrol\RiseAppControlPolicy.psm1') -Force -DisableNameChecking
    Assert-True (Test-RiseConfigCiAvailable) 'ConfigCI hoort op de runner te staan'
    $environment = New-BuildPolicyEnvironment -ConfigMode 'audit' -NoVendor
    try {
        $global:LASTEXITCODE = 0
        $vendorOutput = @(& $step -Apply -Root $environment.Root -BuildRoot $environment.BuildRoot 2>&1 | ForEach-Object { [string] $_ })
        Assert-Equal 0 $global:LASTEXITCODE ('Add-AvdVendor.ps1 -Apply in de scratchmap: ' + (@($vendorOutput | Select-Object -Last 3) -join ' | '))
        $vendor = Join-Path $environment.Root 'vendor'
        $files = @(Get-ChildItem -LiteralPath $vendor -Filter '*.msi' -File | Sort-Object Name)
        Assert-Equal 2 $files.Count 'twee installatiebestanden in de vendor-map'

        $hooks = New-BuildPolicyHooks
        $scanner = {
            param($Kind, $Files, $Directory)
            if ($Kind -eq 'pack') { return (New-RiseCiInventory -Hashes @([pscustomobject]@{ Name = 'testapp.exe Hash Sha256'; Hash = ('1' * 64); Source = 'testapp.exe' })) }
            return (Get-RiseCiFileInventory -Files $Files -Level Hash -IncludeScripts)
        }
        $arguments = @{ Root = $environment.Root; BuildRoot = $environment.BuildRoot; ShellDirectory = $environment.Shell; LibPath = $environment.Lib; AllowSkeleton = $true; Apply = $true; Scanner = $scanner; FolderScanner = $hooks.FolderScanner; LogResizer = $hooks.LogResizer; PlatformPathChecker = $hooks.PlatformPathChecker }
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $global:LASTEXITCODE = 0
        $policyOutput = @(& (Join-Path $imageRoot 'build\vm\Build-Policy.ps1') @arguments 2>&1 | ForEach-Object { [string] $_ })
        $watch.Stop()
        $policyOutput | Out-Host
        Assert-Equal 0 ([int] $global:LASTEXITCODE) ('Build-Policy.ps1 -Apply met de echte MSI''s: ' + (@($policyOutput | Select-Object -Last 4) -join ' | '))
        ('METING: Build-Policy.ps1 met de echte MSI''s duurde ' + [int] $watch.Elapsed.TotalSeconds + ' seconden') | Out-Host
        foreach ($file in $files) {
            Assert-True (@($policyOutput | Where-Object { $_ -like ('- AVD-installatiebestand: ' + $file.Name + ' (versie *, ' + $file.Length + ' bytes)') }).Count -eq 1) ($file.Name + ': de bouw meldt het installatiebestand')
        }

        # De hashregels op de toegestane lijst: per MSI drie (Authenticode SIP Sha256, Sha1 en Sha256), en een ervan is de SHA-256 van het bestand zelf.
        $allowText = [System.IO.File]::ReadAllText((Join-Path $environment.BuildRoot 'work\appcontrol\base-allow.xml'))
        foreach ($file in $files) {
            $rules = @([regex]::Matches($allowText, '<Allow ID="[^"]+" FriendlyName="' + [regex]::Escape($file.Name) + ' Hash[^"]*" Hash="([0-9A-Fa-f]+)"'))
            Assert-Equal 3 $rules.Count ($file.Name + ': drie hashregels op de toegestane lijst')
            $sha = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
            Assert-Equal 1 @($rules | Where-Object { $_.Groups[1].Value -ieq $sha }).Count ($file.Name + ': een regel is de SHA-256 van het bestand')
        }
        foreach ($relative in 'appcontrol\base-allow.cip', 'appcontrol\base-deny.cip') {
            $path = Join-Path $environment.Policy $relative
            Assert-True ((Test-Path -LiteralPath $path -PathType Leaf) -and (Get-Item -LiteralPath $path).Length -gt 0) "bestaat: $relative"
            Assert-True ([System.Text.Encoding]::ASCII.GetString([System.IO.File]::ReadAllBytes($path), 0, 7) -cne 'nep-cip') "$relative is een echte binaire compilatie"
        }

        # manifest.json en de controle van register-host.ps1 met de echte functie: hash tegen het manifest, handtekening en uitgever.
        Import-Module (Join-Path $imageRoot 'payload\scripts\lib\RiseVm.psm1') -Force -Global -DisableNameChecking
        $manifest = Join-Path $environment.Policy 'manifest.json'
        foreach ($file in $files) {
            $sha = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
            Assert-Equal $sha (Get-RiseManifestHash -FileName $file.Name -Path $manifest) ($file.Name + ': manifest.json heeft de SHA-256 van het bestand')
            $check = Test-RiseVendorMsi -Path $file.FullName -VendorDirectory $vendor -ManifestPath $manifest
            Assert-True ($check.Ok -eq $true -and $check.InVendor -eq $true) ($file.Name + ': Test-RiseVendorMsi: ' + $check.Code + ' ' + $check.Detail)
        }

        # Een byte erbij: de hash is niet meer die van de bouw.
        $stream = [System.IO.File]::Open($files[0].FullName, [System.IO.FileMode]::Append)
        try { $stream.WriteByte(0) } finally { $stream.Dispose() }
        $tampered = Test-RiseVendorMsi -Path $files[0].FullName -VendorDirectory $vendor -ManifestPath $manifest
        Assert-True ($tampered.Ok -eq $false -and $tampered.Code -ceq 'msi-hash-mismatch') ('een gewijzigd bestand geeft msi-hash-mismatch: ' + $tampered.Code + ' ' + $tampered.Detail)
    }
    finally {
        Remove-Environment -Environment $environment
    }
}

Write-TestSummary
