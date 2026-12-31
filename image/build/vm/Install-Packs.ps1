[CmdletBinding()]
param(
    [string[]] $Packs = @(),
    [switch] $Apply,
    [string] $Root = 'C:\RISE',
    [string] $StagingRoot = 'C:\RISE-build',
    [int] $PackTimeoutMinutes = 90,
    [string[]] $IgnorePath = @(),
    [hashtable] $Provider,
    [scriptblock] $PackRunner,
    [scriptblock] $Downloader,
    [scriptblock] $SfcRunner,
    [scriptblock] $SfcEvidence,
    [int] $SfcAttempts = 3,
    [int] $SfcRetrySeconds = 300
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Installeert de pakketten als beheerder, met een inventaris vooraf en achteraf. De build mislukt als er iets nieuws is
# dat het pakket niet noemt in declares van pack.json. Daarna controleert sfc /verifyonly de beschermde systeembestanden.
# Zonder -Apply doet dit script niets en toont het wat het zou doen (plan-modus).
#
# De inventaris is een vangnet tegen vergissingen. Een pakket draait als beheerder en kan haar omzeilen.
# De RISE-stappen die hierna komen (Install-Payload.ps1 met -Class runtime, beleid, lockdown) overschrijven
# alles wat RISE bezit.

. (Join-Path $PSScriptRoot 'Inventory.ps1')

function Write-RiseLine {
    param([string] $Text)
    Write-Output $Text
}

function Get-RiseFileSha256 {
    param([string] $Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash([System.IO.File]::ReadAllBytes($Path))
    }
    finally {
        $sha.Dispose()
    }
    return (($hash | ForEach-Object { $_.ToString('x2') }) -join '')
}

function Invoke-RiseDownload {
    param([string] $Uri, [string] $OutFile)
    $ProgressPreference = 'SilentlyContinue'
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $attempt = 0
    while ($true) {
        $attempt++
        try {
            Invoke-WebRequest -Uri $Uri -OutFile $OutFile -UseBasicParsing -TimeoutSec 600
            return
        }
        catch {
            if ($attempt -ge 3) {
                throw
            }
            Start-Sleep -Seconds (10 * $attempt)
        }
    }
}

function Invoke-RisePackInstall {
    # Geeft alleen de afsluitcode van install.ps1 terug (een getal) en schrijft niets naar de uitvoer: alles wat een functie naar
    # de uitvoer schrijft, wordt onderdeel van wat ze teruggeeft. De regels van install.ps1 komen in $Lines; de aanroeper schrijft ze.
    param([string] $PackDirectory, [int] $TimeoutMinutes, [System.Collections.Generic.List[string]] $Lines)

    $powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $script = Join-Path $PackDirectory 'install.ps1'
    $stdout = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-pack-' + [guid]::NewGuid().ToString('N') + '.out')
    $stderr = $stdout + '.err'
    try {
        $arguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $script + '"'))
        $process = Start-Process -FilePath $powershell -ArgumentList $arguments -WorkingDirectory $PackDirectory `
            -RedirectStandardOutput $stdout -RedirectStandardError $stderr -PassThru -WindowStyle Hidden
        # Windows PowerShell 5.1 geeft bij omleiding naar een bestand een $null als ExitCode, tenzij de handle van het proces meteen
        # is vastgelegd. Zonder die regel leest de aanroeper een mislukte installatie als een geslaagde.
        $null = $process.Handle
        $finished = $process.WaitForExit($TimeoutMinutes * 60 * 1000)
        if (-not $finished) {
            & taskkill.exe /PID $process.Id /T /F | Out-Null
            $process.WaitForExit(30000) | Out-Null
        }
        foreach ($file in $stdout, $stderr) {
            if (Test-Path -LiteralPath $file) {
                foreach ($line in @(Get-Content -LiteralPath $file -ErrorAction SilentlyContinue)) {
                    if ($null -ne $Lines) { $Lines.Add("  | $line") }
                }
            }
        }
        if (-not $finished) {
            throw "install.ps1 duurde langer dan $TimeoutMinutes minuten en is gestopt."
        }
        $code = $process.ExitCode
        if ($null -eq $code) {
            throw 'install.ps1 is klaar, maar het proces gaf geen afsluitcode.'
        }
        return [int] $code
    }
    finally {
        foreach ($file in $stdout, $stderr) {
            if (Test-Path -LiteralPath $file) {
                Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
            }
        }
    }
}

function ConvertFrom-RiseSfcOutput {
    # sfc schrijft bij omleiding naar een bestand UTF-16LE.
    param([byte[]] $Bytes)
    if ($null -eq $Bytes -or $Bytes.Length -eq 0) {
        return
    }
    $encoding = [System.Text.Encoding]::Default
    if ($Bytes.Length -ge 2 -and ($Bytes[1] -eq 0 -or ($Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE))) {
        $encoding = [System.Text.Encoding]::Unicode
    }
    foreach ($line in ($encoding.GetString($Bytes) -split "\r\n|\r|\n")) {
        $text = $line.Trim([char[]] @([char] 0xFEFF, [char] 0, ' ', "`t"))
        if ($text) { $text }
    }
}

function Invoke-RiseSfcVerify {
    # Net als Invoke-RisePackInstall: alleen de afsluitcode, een getal, en niets naar de uitvoer. De regels van sfc komen in $Lines.
    param([System.Collections.Generic.List[string]] $Lines)
    $sfc = Join-Path $env:WINDIR 'System32\sfc.exe'
    $stdout = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-sfc-' + [guid]::NewGuid().ToString('N') + '.out')
    try {
        $process = Start-Process -FilePath $sfc -ArgumentList '/verifyonly' -RedirectStandardOutput $stdout -PassThru -WindowStyle Hidden
        $null = $process.Handle
        $process.WaitForExit()
        if ($null -ne $Lines -and (Test-Path -LiteralPath $stdout)) {
            foreach ($line in @(ConvertFrom-RiseSfcOutput -Bytes ([System.IO.File]::ReadAllBytes($stdout)))) { $Lines.Add($line) }
        }
        $code = $process.ExitCode
        if ($null -eq $code) {
            throw 'sfc.exe is klaar, maar het proces gaf geen afsluitcode.'
        }
        return [int] $code
    }
    finally {
        if (Test-Path -LiteralPath $stdout) {
            Remove-Item -LiteralPath $stdout -Force -ErrorAction SilentlyContinue
        }
    }
}

# Zo noemt CBS.log een bestand dat niet klopt (Microsoft Learn, KB928228). Bij /verifyonly staat er ook "Repairing", zonder dat er iets wordt hersteld.
$script:RiseSfcViolation = '\[SR\] (Cannot repair member file|Repairing corrupted file|Repaired file|Could not reproject)|Hashes for file member .* do not match'

function Get-RiseSfcEvidence {
    # Wat CBS.log sinds $Since over sfc zegt, en of Windows op een herstart wacht of met onderhoud bezig is. TrustedInstaller houdt het logboek open.
    param([datetime] $Since, [string] $Windows = $env:WINDIR)

    $lines = New-Object System.Collections.Generic.List[string]
    try {
        $stream = [System.IO.File]::Open((Join-Path $Windows 'Logs\CBS\CBS.log'), [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read, [System.IO.FileShare] 'ReadWrite, Delete')
        $reader = New-Object System.IO.StreamReader($stream)
        try {
            $from = $Since.ToString('yyyy-MM-dd HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture)
            while ($null -ne ($line = $reader.ReadLine())) {
                if (($line.IndexOf('[SR]') -ge 0 -or $line.IndexOf('Hashes for file member') -ge 0) -and
                    $line.Length -ge 19 -and [string]::CompareOrdinal($line.Substring(0, 19), $from) -ge 0) {
                    $lines.Add($line)
                }
            }
        }
        finally {
            $reader.Dispose()
        }
    }
    catch {
        $lines.Add("CBS.log niet gelezen: $($_.Exception.Message)")
    }
    $servicing = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing'
    $checks = [ordered]@{}
    foreach ($name in 'RebootPending', 'RebootInProgress', 'PackagesPending') {
        $checks[$name] = Test-Path -LiteralPath (Join-Path $servicing $name)
    }
    $checks['pending.xml'] = Test-Path -LiteralPath (Join-Path $Windows 'WinSxS\pending.xml')
    $checks['TiWorker'] = $null -ne (Get-Process -Name 'TiWorker' -ErrorAction SilentlyContinue)
    $state = (@($checks.Keys) | ForEach-Object { "$_ $(if ($checks[$_]) { 'ja' } else { 'nee' })" }) -join ', '
    return [pscustomobject]@{ Log = $lines.ToArray(); State = $state }
}

function Get-RiseSfcReport {
    # Hoogstens zes regels: van een mislukte stap toont de pijplijn de laatste 12, waarvan zes van het omhulsel. De samenvatting staat onderaan.
    param([string[]] $Output, [object] $Evidence, [string[]] $Violations)

    foreach ($line in @($Output | Where-Object { $_ -and $_ -notmatch '^Verification \d+% complete' } | Select-Object -Last 2)) {
        "SFC: sfc zei: $($line.Substring(0, [Math]::Min(200, $line.Length)))"
    }
    foreach ($line in @($Violations | Select-Object -First 3)) {
        $short = $line -replace '^.*?(\[SR\]|Hashes for file member)', '$1' -replace '\[(ml|l):[^\]]*\]', ''
        "SFC: $($short.Substring(0, [Math]::Min(200, $short.Length)))"
    }
    $complete = @($Evidence.Log | Where-Object { $_ -match '\[SR\] Verify complete' }).Count
    "SFC: CBS.log: $complete keer [SR] Verify complete, $(@($Violations).Count) regel(s) over een bestand; onderhoud: $($Evidence.State)"
}

# Het contract van een uitvoerder (de haken PackRunner en SfcRunner en hun standaardwaarden): ze geven precies een afsluitcode terug,
# een getal, en niets anders. Het script pakt niet het laatste element van wat er terugkomt en zet geen tekst om in een getal: een
# uitvoerder die ook tekst teruggeeft, of niets, of geen getal, is een fout en laat de build stoppen, in plaats van dat een fout in de
# uitvoerder als een afsluitcode 0 doorgaat.
function Get-RiseExitCode {
    param([object[]] $Result, [string] $What)

    $values = @($Result)
    if ($values.Count -ne 1) {
        throw "$What gaf $($values.Count) waarden terug in plaats van precies een afsluitcode (een getal). Een uitvoerder schrijft niets naar de uitvoer."
    }
    $value = $values[0]
    if ($value -isnot [int]) {
        $kind = if ($null -eq $value) { 'niets' } else { $value.GetType().Name }
        throw "$What gaf $kind terug in plaats van een afsluitcode (een getal)."
    }
    return [int] $value
}

function Test-RisePackFileName {
    param([string] $Name)
    if ($Name -notmatch '^[A-Za-z0-9_-]([A-Za-z0-9._-]*[A-Za-z0-9_-])?$') {
        return $false
    }
    return $true
}

function Initialize-RisePackFiles {
    param([string] $PackDirectory, [object] $Pack, [switch] $Apply, [scriptblock] $Download)

    $files = @()
    $property = $Pack.PSObject.Properties['files']
    if ($null -ne $property -and $null -ne $property.Value) {
        $files = @($property.Value)
    }
    foreach ($file in $files) {
        if (-not (Test-RisePackFileName -Name ([string] $file.name))) {
            throw "Ongeldige bestandsnaam in pack.json: $($file.name)"
        }
        if ([string] $file.sha256 -notmatch '^[0-9a-f]{64}$') {
            throw "Bestand $($file.name) heeft geen geldige SHA-256 in pack.json."
        }
        $path = Join-Path (Join-Path $PackDirectory 'files') $file.name
        $url = $null
        $urlProperty = $file.PSObject.Properties['url']
        if ($null -ne $urlProperty) {
            $url = [string] $urlProperty.Value
        }
        if ($url) {
            if ($url -notmatch '^https://[^\s]+$') {
                throw "De download van $($file.name) gebruikt geen https."
            }
            if (-not $Apply) {
                Write-RiseLine "PLAN: $($file.name) ophalen van $url en de SHA-256 controleren"
                continue
            }
            $directory = Split-Path -Parent $path
            if (-not (Test-Path -LiteralPath $directory)) {
                New-Item -ItemType Directory -Path $directory | Out-Null
            }
            & $Download $url $path
        }
        elseif (-not $Apply) {
            Write-RiseLine "PLAN: SHA-256 van $($file.name) controleren"
            continue
        }
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Het installatiebestand ontbreekt: $($file.name)"
        }
        if ((Get-RiseFileSha256 -Path $path) -ne $file.sha256) {
            if ($url) {
                Remove-Item -LiteralPath $path -Force
            }
            throw "De SHA-256 klopt niet voor $($file.name). De build stopt."
        }
        Write-RiseLine "OK: $($file.name) heeft de goede SHA-256"
    }
}

$mode = if ($Apply) { 'UITVOEREN' } else { 'PLAN' }
Write-RiseLine "RISE pakketten ($mode): $(@($Packs).Count) pakket(ten)"
if (@($Packs).Count -eq 0) {
    Write-RiseLine 'Geen pakketten opgegeven. Er is niets te doen.'
    return
}

$download = $Downloader
if ($null -eq $download) {
    $download = { param($Uri, $OutFile) Invoke-RiseDownload -Uri $Uri -OutFile $OutFile }
}
$runner = $PackRunner
if ($null -eq $runner) {
    # De standaarduitvoerder geeft alleen de afsluitcode terug; de regels van install.ps1 gaan via $script:RunnerLines naar de uitvoer.
    $runner = {
        param($PackDirectory, $TimeoutMinutes)
        return (Invoke-RisePackInstall -PackDirectory $PackDirectory -TimeoutMinutes $TimeoutMinutes -Lines $script:RunnerLines)
    }
}
$sfcRunner = $SfcRunner
if ($null -eq $sfcRunner) {
    $sfcRunner = { Invoke-RiseSfcVerify -Lines $script:SfcLines }
}
if ($null -eq $SfcEvidence) {
    $SfcEvidence = { param($Since) Get-RiseSfcEvidence -Since $Since }
}
# De haak voor de rechten van bestanden in de Package Cache (declares.packageCache) zit in -Provider onder PackageCacheAcl; zonder haak leest Inventory.ps1 de echte rechten.
$packageCacheAcl = $null
if ($null -ne $Provider -and $Provider.ContainsKey('PackageCacheAcl')) {
    $packageCacheAcl = $Provider['PackageCacheAcl']
}

# Werk van Windows zelf dat de inventaris toestaat (Inventory.ps1, $script:RiseOsServiceDrift): geen fout, wel een WAARSCHUWING.
$osDriftWarnings = New-Object System.Collections.Generic.List[string]

foreach ($name in $Packs) {
    if ($name -notmatch '^[a-z][a-z0-9-]{1,38}[a-z0-9]$') {
        throw "Ongeldige pakketnaam: $name"
    }
    $packDirectory = Join-Path (Join-Path $StagingRoot 'packs') $name
    Write-RiseLine "--- pakket $name"

    if (-not (Test-Path -LiteralPath (Join-Path $packDirectory 'pack.json') -PathType Leaf) -or
        -not (Test-Path -LiteralPath (Join-Path $packDirectory 'install.ps1') -PathType Leaf)) {
        if ($Apply) {
            throw "Pakket $name ontbreekt in $packDirectory (pack.json of install.ps1). Install-Payload.ps1 zet de bestanden neer."
        }
        Write-RiseLine "PLAN: pakket $name staat nog niet in $packDirectory; Install-Payload.ps1 zet het neer. Daarna volgen de stappen hieronder."
        $pack = $null
    }
    else {
        $pack = [System.IO.File]::ReadAllText((Join-Path $packDirectory 'pack.json')) | ConvertFrom-Json
        if ($pack.name -ne $name) {
            throw "pack.json van $name noemt een andere naam: $($pack.name)"
        }
        if ($pack.installDir -notmatch '^C:\\Program Files( \(x86\))?\\[^\\]') {
            throw "Pakket $name installeert buiten Program Files: $($pack.installDir)"
        }
        Initialize-RisePackFiles -PackDirectory $packDirectory -Pack $pack -Apply:$Apply -Download $download
    }

    if (-not $Apply) {
        Write-RiseLine 'PLAN: inventaris vooraf vastleggen'
        Write-RiseLine "PLAN: install.ps1 uitvoeren als beheerder (Windows PowerShell 5.1, hoogstens $PackTimeoutMinutes minuten)"
        Write-RiseLine 'PLAN: inventaris achteraf vastleggen en vergelijken met declares van pack.json'
        continue
    }

    $before = Get-RiseInventory -Provider $Provider
    Write-RiseLine 'Inventaris vooraf vastgelegd.'
    $script:RunnerLines = New-Object System.Collections.Generic.List[string]
    try {
        $runnerResult = @(& $runner $packDirectory $PackTimeoutMinutes)
    }
    finally {
        # De uitvoer van install.ps1 blijft zichtbaar in de uitvoer van de stap, ook als de uitvoerder een fout geeft.
        foreach ($line in $script:RunnerLines) { Write-RiseLine $line }
    }
    $exitCode = Get-RiseExitCode -Result $runnerResult -What "De uitvoerder van install.ps1 van $name"
    if ($exitCode -ne 0) {
        throw "install.ps1 van $name eindigde met exitcode $exitCode."
    }
    $after = Get-RiseInventory -Provider $Provider
    $declares = $null
    $declaresProperty = $pack.PSObject.Properties['declares']
    if ($null -ne $declaresProperty) {
        $declares = $declaresProperty.Value
    }
    $comparison = Compare-RiseInventory -Before $before -After $after -Declares $declares -IgnorePath $IgnorePath -PackageCacheAcl $packageCacheAcl
    # Werk van Windows zelf dat exact bij een regel van Inventory.ps1 past, telt niet mee. Het staat wel in de uitvoer, met de ruwe
    # tekst van voor en na, zodat te zien is wat er is genegeerd, en als WAARSCHUWING met de naam en de overgang (ook in de samenvatting).
    foreach ($driftLine in @($comparison.Allowed)) {
        Write-RiseLine "INFO: $($driftLine.Text)"
        $driftWarning = "WAARSCHUWING: Windows zelf wijzigde $($driftLine.Summary) tijdens pakket $name; toegestaan door een exacte regel van Inventory.ps1, geen werk van het pakket"
        $osDriftWarnings.Add($driftWarning)
        Write-RiseLine $driftWarning
    }
    if (-not $comparison.Ok) {
        foreach ($message in $comparison.Messages) {
            Write-RiseLine "FOUT: $message"
        }
        # Het overzicht staat als laatste, vlak voor de fout: de pijplijn toont van een mislukte stap alleen de laatste regels (Run Command: hoogstens 4 KB).
        foreach ($summaryLine in @(Get-RiseUndeclaredSummary -Undeclared $comparison.Undeclared)) {
            Write-RiseLine $summaryLine
        }
        throw "Pakket $name heeft wijzigingen gedaan die het niet noemt: $(@($comparison.Undeclared).Count) stuks. De build stopt."
    }
    Write-RiseLine "OK: pakket $name heeft alleen genoemde wijzigingen gedaan ($(@($comparison.Changes).Count) genoemd)."
}

if (-not $Apply) {
    Write-RiseLine 'PLAN: sfc /verifyonly uitvoeren (beschermde systeembestanden ongewijzigd)'
    Write-RiseLine 'PLAN: de map met pakketbestanden onder de bouwmap verwijderen'
    return
}

# sfc kan ook eindigen zonder te controleren (ander onderhoud bezig). Noemt Windows een bestand, dan stopt de build meteen; anders opnieuw.
$sfcAttempt = 0
$sfcExit = 0
do {
    if ($sfcAttempt -gt 0) {
        Write-RiseLine "sfc /verifyonly eindigde met $sfcExit zonder een bestand te noemen (poging $sfcAttempt van $SfcAttempts); over $SfcRetrySeconds seconden opnieuw."
        Start-Sleep -Seconds $SfcRetrySeconds
    }
    $sfcAttempt++
    $script:SfcLines = New-Object System.Collections.Generic.List[string]
    $since = Get-Date
    $sfcExit = Get-RiseExitCode -Result @(& $sfcRunner) -What 'De uitvoerder van sfc /verifyonly'
    if ($sfcExit -eq 0) {
        break
    }
    $evidence = & $SfcEvidence $since
    $violations = @($evidence.Log | Where-Object { $_ -match $script:RiseSfcViolation })
    $found = $violations.Count -gt 0 -or @($script:SfcLines | Where-Object { $_ -match 'found integrity violations' }).Count -gt 0
} while (-not $found -and $sfcAttempt -lt $SfcAttempts)

if ($sfcExit -ne 0) {
    foreach ($line in @(Get-RiseSfcReport -Output $script:SfcLines -Evidence $evidence -Violations $violations)) {
        Write-RiseLine $line
    }
    if ($found -or @($evidence.Log | Where-Object { $_ -match '\[SR\] Verify complete' }).Count -gt 0) {
        throw "sfc /verifyonly meldt schendingen (exitcode $sfcExit). Dat kan door een pakket komen of door de basisimage zelf. Zie CBS.log in Windows\Logs\CBS."
    }
    throw "sfc /verifyonly kon de systeembestanden niet controleren (exitcode $sfcExit, $sfcAttempt keer geprobeerd). Zie de regels SFC hierboven."
}
if ($sfcAttempt -gt 1) {
    $sfcWarning = "WAARSCHUWING: sfc /verifyonly slaagde pas bij poging $sfcAttempt; de poging(en) daarvoor eindigden zonder een bestand te noemen"
    $osDriftWarnings.Add($sfcWarning)
    Write-RiseLine $sfcWarning
}
Write-RiseLine 'OK: sfc /verifyonly vond geen schendingen.'

$packsStaging = Join-Path $StagingRoot 'packs'
if (Test-Path -LiteralPath $packsStaging) {
    Remove-Item -LiteralPath $packsStaging -Recurse -Force
    Write-RiseLine 'OK: de pakketbestanden onder de bouwmap zijn verwijderd.'
}
# Nog een keer aan het eind: de pijplijn leest van een geslaagde stap alleen de regels WAARSCHUWING uit de laatste 4 KB, en de uitvoer van
# een later pakket kan de eerdere wegduwen.
foreach ($osDriftWarning in $osDriftWarnings) { Write-RiseLine $osDriftWarning }
Write-RiseLine 'RISE pakketten klaar.'
