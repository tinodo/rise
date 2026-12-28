[CmdletBinding()]
param(
    # Alleen voor tests: de map waarin de Office Deployment Tool wordt uitgepakt. Standaard C:\Windows\Temp.
    [string] $WorkRoot = '',

    # Controleert alles wat zonder internet kan (bestand, controlesom, handtekening, configuratie) en toont het plan. Installeert niets.
    [switch] $Plan
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Installeert Microsoft 365 Apps for enterprise (alleen Word, Excel en PowerPoint) met de Office Deployment Tool (ODT).
# Windows PowerShell 5.1, alleen ASCII. Install-Packs.ps1 draait dit script als beheerder op de build-VM, zonder argumenten (hoogstens 90 minuten).
# De ODT staat als bestand met SHA-256 in pack.json (Install-Packs.ps1 haalt het op en controleert de som). De keuzes (kanaal, uitgesloten
# onderdelen, gedeelde computeractivering) en hun bronnen staan in README.md in deze map; de installatie zelf is configuration.xml.

$script:RequiredExcludedApps = @('Access', 'Groove', 'Lync', 'OneDrive', 'OneNote', 'Outlook', 'OutlookForWindows', 'Publisher', 'Teams')
$script:WantedApps = @('WINWORD.EXE', 'EXCEL.EXE', 'POWERPNT.EXE')
$script:UnwantedOfficeFiles = @('OUTLOOK.EXE', 'ONENOTE.EXE', 'MSACCESS.EXE', 'MSPUB.EXE', 'LYNC.EXE', 'GROOVE.EXE')
$script:UnwantedOtherFiles = @('C:\Program Files\Microsoft OneDrive\OneDrive.exe', 'C:\Program Files (x86)\Microsoft OneDrive\OneDrive.exe')
$script:ClickToRunKey = 'HKLM:\SOFTWARE\Microsoft\Office\ClickToRun\Configuration'
$script:OfficeLines = New-Object System.Collections.Generic.List[string]

function Write-OfficeLine {
    param([string] $Text)
    $script:OfficeLines.Add($Text)
    $Text | Out-Host
}

function Get-OfficeOdtFile {
    # Het ene bestand officedeploymenttool_<nummer>-<nummer>.exe uit pack.json: zo is een nieuwe versie van de ODT een wijziging van pack.json en niet van dit script.
    param([Parameter(Mandatory)] [string] $PackDirectory)
    $packFile = Join-Path $PackDirectory 'pack.json'
    if (-not (Test-Path -LiteralPath $packFile -PathType Leaf)) { throw 'pack.json ontbreekt naast install.ps1.' }
    $pack = [System.IO.File]::ReadAllText($packFile) | ConvertFrom-Json
    $entries = @($pack.files | Where-Object { [string] $_.name -match '^officedeploymenttool_[0-9]+-[0-9]+\.exe$' })
    if ($entries.Count -ne 1) { throw ('pack.json moet precies een bestand officedeploymenttool_<nummer>-<nummer>.exe noemen; gevonden: ' + $entries.Count) }
    return [pscustomobject]@{
        Name = [string] $entries[0].name
        Sha256 = ([string] $entries[0].sha256).ToLowerInvariant()
        Path = Join-Path (Join-Path $PackDirectory 'files') ([string] $entries[0].name)
    }
}

function Test-OfficeConfiguration {
    # Geeft een lijst met problemen (leeg = goed). De toets draait voor de download, zodat een fout in de configuratie de build niet na een uur stopt.
    param([Parameter(Mandatory)] [string] $Path)
    $problems = New-Object System.Collections.Generic.List[string]
    $doc = New-Object System.Xml.XmlDocument
    $doc.XmlResolver = $null
    try { $doc.Load($Path) }
    catch { return @('configuration.xml is geen geldige XML: ' + $_.Exception.Message) }

    $root = $doc.DocumentElement
    if ($root.LocalName -cne 'Configuration') { $problems.Add('Het hoofdelement is niet Configuration.') }
    $allowed = @('Add', 'Updates', 'Display', 'Property', 'Logging')
    foreach ($child in $root.ChildNodes) {
        # LocalName en niet Name: de XML-adapter van PowerShell geeft bij .Name de waarde van een attribuut Name (Property heeft er een).
        if ($child.NodeType -eq [System.Xml.XmlNodeType]::Element -and $allowed -cnotcontains $child.LocalName) {
            $problems.Add('Onbekend of niet toegestaan element: ' + $child.LocalName + '.')
        }
    }

    $adds = @($root.SelectNodes('Add'))
    if ($adds.Count -ne 1) { $problems.Add('Er moet precies een Add-element zijn.') }
    else {
        $add = $adds[0]
        if ($add.GetAttribute('OfficeClientEdition') -ne '64') { $problems.Add('OfficeClientEdition moet 64 zijn.') }
        if ([string]::IsNullOrWhiteSpace($add.GetAttribute('Channel'))) { $problems.Add('Channel ontbreekt (bij een Version hoort een Channel).') }
        foreach ($name in 'SourcePath', 'DownloadPath', 'AllowCdnFallback') {
            if ($add.HasAttribute($name)) { $problems.Add("Add heeft $name : dit pakket installeert van de Office-CDN.") }
        }
        if ($add.HasAttribute('Version') -and $add.GetAttribute('Version') -notmatch '^16\.0\.[0-9]+\.[0-9]+$') { $problems.Add('Version is geen buildnummer van de vorm 16.0.<getal>.<getal>.') }
        $products = @($add.SelectNodes('Product'))
        if ($products.Count -ne 1) { $problems.Add('Er moet precies een Product zijn.') }
        else {
            $product = $products[0]
            if ($product.GetAttribute('ID') -cne 'O365ProPlusRetail') { $problems.Add('Het product moet O365ProPlusRetail zijn (Microsoft 365 Apps for enterprise).') }
            if (@($product.SelectNodes('Language')).Count -lt 1) { $problems.Add('Er is geen Language.') }
            $excluded = @($product.SelectNodes('ExcludeApp') | ForEach-Object { $_.GetAttribute('ID') })
            foreach ($app in $script:RequiredExcludedApps) {
                if ($excluded -cnotcontains $app) { $problems.Add("ExcludeApp $app ontbreekt.") }
            }
            foreach ($app in 'Word', 'Excel', 'PowerPoint') {
                if ($excluded -ccontains $app) { $problems.Add("ExcludeApp $app hoort niet: dit pakket levert Word, Excel en PowerPoint.") }
            }
        }
    }

    $updates = @($root.SelectNodes('Updates'))
    if ($updates.Count -ne 1 -or $updates[0].GetAttribute('Enabled') -ne 'FALSE') { $problems.Add('Updates Enabled moet FALSE zijn.') }
    $display = @($root.SelectNodes('Display'))
    if ($display.Count -ne 1 -or $display[0].GetAttribute('Level') -ne 'None' -or $display[0].GetAttribute('AcceptEULA') -ne 'TRUE') { $problems.Add('Display moet Level None en AcceptEULA TRUE hebben.') }
    $properties = @{}
    foreach ($node in $root.SelectNodes('Property')) { $properties[$node.GetAttribute('Name')] = $node.GetAttribute('Value') }
    if (-not $properties.ContainsKey('SharedComputerLicensing') -or $properties['SharedComputerLicensing'] -ne '1') { $problems.Add('Property SharedComputerLicensing moet 1 zijn.') }
    if ($properties.ContainsKey('DeviceBasedLicensing') -and $properties['DeviceBasedLicensing'] -eq '1') { $problems.Add('DeviceBasedLicensing en SharedComputerLicensing sluiten elkaar uit.') }
    return $problems.ToArray()
}

function Test-OfficeSignature {
    # Een geldige Authenticode-handtekening van Microsoft Corporation. Een andere ondertekenaar of een ongeldige handtekening is een fout.
    param([Parameter(Mandatory)] [string] $Path)
    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    if ($signature.Status -ne 'Valid') { return $false }
    if ($null -eq $signature.SignerCertificate) { return $false }
    return ([string] $signature.SignerCertificate.Subject -match '(^|, )O=Microsoft Corporation(,|$)')
}

function Invoke-OfficeProcess {
    # Start een programma en wacht hoogstens TimeoutSeconds. Bij een time-out stopt het de hele boom van processen. Geeft alleen de afsluitcode terug.
    param([string] $FilePath, [string] $Arguments, [string] $WorkingDirectory, [int] $TimeoutSeconds)
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = $FilePath
    $info.Arguments = $Arguments
    $info.WorkingDirectory = $WorkingDirectory
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $process = [System.Diagnostics.Process]::Start($info)
    try {
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            & taskkill.exe /PID $process.Id /T /F | Out-Null
            $process.WaitForExit(30000) | Out-Null
            throw ((Split-Path -Leaf $FilePath) + ' duurde langer dan ' + $TimeoutSeconds + ' seconden en is gestopt.')
        }
        return [int] $process.ExitCode
    }
    finally {
        $process.Dispose()
    }
}

function Get-OfficeLogTail {
    # De laatste regels van het nieuwste logboek van de ODT (alleen ASCII, hoogstens 200 tekens per regel). De ODT schrijft zijn logboek naar %TEMP%.
    param([datetime] $Since, [string[]] $Directory, [int] $Lines = 60)
    $files = @()
    foreach ($path in $Directory) {
        if ($path -and (Test-Path -LiteralPath $path -PathType Container)) {
            $files += @(Get-ChildItem -LiteralPath $path -Filter '*.log' -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $Since -and $_.Length -gt 0 })
        }
    }
    if ($files.Count -eq 0) { return @() }
    $newest = $files | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    $text = @(Get-Content -LiteralPath $newest.FullName -Tail $Lines -ErrorAction SilentlyContinue)
    $result = @('logboek ' + $newest.Name + ':')
    foreach ($line in $text) {
        $clean = [regex]::Replace([string] $line, '[^\x20-\x7E]', '?')
        if ($clean.Length -gt 200) { $clean = $clean.Substring(0, 200) }
        $result += $clean
    }
    return $result
}

function Get-OfficeClickToRunValue {
    # De waarden van HKLM\SOFTWARE\Microsoft\Office\ClickToRun\Configuration als tekst, of $null als de sleutel ontbreekt.
    if (-not (Test-Path -LiteralPath $script:ClickToRunKey)) { return $null }
    $item = Get-ItemProperty -LiteralPath $script:ClickToRunKey
    $values = @{}
    foreach ($property in $item.PSObject.Properties) {
        if ($property.Name -notmatch '^PS') { $values[[string] $property.Name] = [string] $property.Value }
    }
    return $values
}

function Get-OfficeFilePresence {
    # Welke van de genoemde bestanden bestaan (namen onder root\Office16 en volledige paden).
    param([string] $InstallDir, [string[]] $OfficeName, [string[]] $FullPath)
    $found = New-Object System.Collections.Generic.List[string]
    foreach ($name in $OfficeName) {
        $path = Join-Path (Join-Path (Join-Path $InstallDir 'root') 'Office16') $name
        if (Test-Path -LiteralPath $path -PathType Leaf) { $found.Add($path) }
    }
    foreach ($path in $FullPath) {
        if (Test-Path -LiteralPath $path -PathType Leaf) { $found.Add($path) }
    }
    return $found.ToArray()
}

function Invoke-OfficePackInstall {
    param(
        [Parameter(Mandatory)] [string] $PackDirectory,
        [string] $WorkRoot = '',
        [string] $InstallDir = 'C:\Program Files\Microsoft Office',
        [switch] $Plan,
        [hashtable] $Provider = @{}
    )

    $runProcess = { param($File, $Arguments, $WorkingDirectory, $TimeoutSeconds) Invoke-OfficeProcess -FilePath $File -Arguments $Arguments -WorkingDirectory $WorkingDirectory -TimeoutSeconds $TimeoutSeconds }
    $checkSignature = { param($Path) Test-OfficeSignature -Path $Path }
    $readRegistry = { Get-OfficeClickToRunValue }
    if ($Provider.ContainsKey('Process')) { $runProcess = $Provider['Process'] }
    if ($Provider.ContainsKey('Signature')) { $checkSignature = $Provider['Signature'] }
    if ($Provider.ContainsKey('Registry')) { $readRegistry = $Provider['Registry'] }
    if ([string]::IsNullOrEmpty($WorkRoot)) { $WorkRoot = Join-Path $env:SystemRoot 'Temp' }

    # 1. Wat zonder internet te controleren is.
    $odt = Get-OfficeOdtFile -PackDirectory $PackDirectory
    if (-not (Test-Path -LiteralPath $odt.Path -PathType Leaf)) { throw ('De Office Deployment Tool ontbreekt: ' + $odt.Path + ' (Install-Packs.ps1 haalt hem op volgens pack.json).') }
    $actual = (Get-FileHash -LiteralPath $odt.Path -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $odt.Sha256) { throw ('De SHA-256 van ' + $odt.Name + ' klopt niet met pack.json.') }
    if (-not (& $checkSignature $odt.Path)) { throw ($odt.Name + ' heeft geen geldige handtekening van Microsoft Corporation.') }
    $configuration = Join-Path $PackDirectory 'configuration.xml'
    if (-not (Test-Path -LiteralPath $configuration -PathType Leaf)) { throw 'configuration.xml ontbreekt naast install.ps1.' }
    $problems = @(Test-OfficeConfiguration -Path $configuration)
    if ($problems.Count -gt 0) { throw ('configuration.xml is niet goed: ' + ($problems -join ' ')) }
    Write-OfficeLine ('OK: ' + $odt.Name + ' heeft de goede SHA-256 en een geldige handtekening van Microsoft Corporation; configuration.xml is goed.')

    $installedBefore = @(Get-OfficeFilePresence -InstallDir $InstallDir -OfficeName $script:WantedApps -FullPath @())
    $registryBefore = & $readRegistry
    if ($installedBefore.Count -gt 0 -or $null -ne $registryBefore) {
        throw 'Er is al een installatie van Office op deze VM (bestanden of de sleutel ClickToRun). Dit pakket installeert op een schone VM.'
    }
    $unwantedBefore = @(Get-OfficeFilePresence -InstallDir $InstallDir -OfficeName $script:UnwantedOfficeFiles -FullPath $script:UnwantedOtherFiles)

    if ($Plan) {
        Write-OfficeLine ('PLAN: ' + $odt.Name + ' uitpakken met /quiet /extract:<map>, daarna setup.exe /configure configuration.xml (hoogstens 80 minuten); Word, Excel en PowerPoint blijven, de rest is uitgesloten; ClickToRun en de licentie worden gecontroleerd.')
        return
    }

    # 2. Uitpakken en installeren.
    $started = Get-Date
    $work = Join-Path $WorkRoot ('rise-odt-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $work -Force | Out-Null
    try {
        $extract = '/extract:' + $work
        if ($work -match '\s') { $extract = '/extract:"' + $work + '"' }
        $exit = & $runProcess $odt.Path ('/quiet ' + $extract) $PackDirectory 180
        $setup = Join-Path $work 'setup.exe'
        if ($exit -ne 0 -or -not (Test-Path -LiteralPath $setup -PathType Leaf)) {
            throw ('Het uitpakken van de Office Deployment Tool mislukte (afsluitcode ' + $exit + '; setup.exe aanwezig: ' + (Test-Path -LiteralPath $setup -PathType Leaf) + ').')
        }
        if (-not (& $checkSignature $setup)) { throw 'setup.exe uit de Office Deployment Tool heeft geen geldige handtekening van Microsoft Corporation.' }
        Write-OfficeLine 'OK: setup.exe is uitgepakt en heeft een geldige handtekening van Microsoft Corporation.'
        Copy-Item -LiteralPath $configuration -Destination (Join-Path $work 'configuration.xml') -Force

        Write-OfficeLine 'Microsoft 365 Apps wordt geinstalleerd (setup.exe /configure, vanaf de Office-CDN). Dit duurt enkele minuten tot ruim een half uur.'
        $exit = & $runProcess $setup '/configure configuration.xml' $work 4800
        if ($exit -ne 0) {
            foreach ($line in @(Get-OfficeLogTail -Since $started.AddMinutes(-1) -Directory @($env:TEMP, (Join-Path $env:SystemRoot 'Temp')))) { Write-OfficeLine ('  ' + $line) }
            throw ('setup.exe /configure eindigde met afsluitcode ' + $exit + '.')
        }
    }
    finally {
        if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }

    # 3. Wat er moet staan en wat niet.
    $present = @(Get-OfficeFilePresence -InstallDir $InstallDir -OfficeName $script:WantedApps -FullPath @())
    $missing = @($script:WantedApps | Where-Object { $present -notcontains (Join-Path (Join-Path (Join-Path $InstallDir 'root') 'Office16') $_) })
    if ($missing.Count -gt 0) { throw ('Na de installatie ontbreekt: ' + ($missing -join ', ') + '.') }
    $unwantedAfter = @(Get-OfficeFilePresence -InstallDir $InstallDir -OfficeName $script:UnwantedOfficeFiles -FullPath $script:UnwantedOtherFiles)
    $unwantedNew = @($unwantedAfter | Where-Object { $unwantedBefore -notcontains $_ })
    if ($unwantedNew.Count -gt 0) { throw ('De installatie zette programma''s neer die zijn uitgesloten: ' + ($unwantedNew -join ', ') + '.') }

    $values = & $readRegistry
    if ($null -eq $values) { throw 'De sleutel HKLM\SOFTWARE\Microsoft\Office\ClickToRun\Configuration ontbreekt na de installatie.' }
    if (-not $values.ContainsKey('SharedComputerLicensing') -or $values['SharedComputerLicensing'] -ne '1') {
        throw 'SharedComputerLicensing staat niet op 1 in HKLM\SOFTWARE\Microsoft\Office\ClickToRun\Configuration: zonder gedeelde activering telt elke VM als een apparaat van de student.'
    }

    # 4. Leg de geinstalleerde versie vast in de uitvoer van de stap (en dus in het logboek van de build).
    $wordPath = Join-Path (Join-Path (Join-Path $InstallDir 'root') 'Office16') 'WINWORD.EXE'
    $fileVersion = ''
    if (Test-Path -LiteralPath $wordPath -PathType Leaf) { $fileVersion = [string] [System.Diagnostics.FileVersionInfo]::GetVersionInfo($wordPath).ProductVersion }
    $report = @()
    foreach ($name in 'VersionToReport', 'Platform', 'ProductReleaseIds', 'UpdateChannel', 'CDNBaseUrl', 'ClientCulture', 'SharedComputerLicensing') {
        if ($values.ContainsKey($name)) { $report += ($name + '=' + $values[$name]) }
    }
    Write-OfficeLine ('RISE-OFFICE odt=' + $odt.Name + ' word=' + $fileVersion + ' ' + ($report -join ' '))
    Write-OfficeLine 'OK: Word, Excel en PowerPoint staan er, de uitgesloten onderdelen niet, en gedeelde activering staat aan.'
}

# Dot-source (tests): alleen de functies laden.
if ($MyInvocation.InvocationName -eq '.') { return }

Invoke-OfficePackInstall -PackDirectory $PSScriptRoot -WorkRoot $WorkRoot -Plan:$Plan
