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
    [scriptblock] $SfcRunner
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
    param([string] $PackDirectory, [int] $TimeoutMinutes)

    $powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $script = Join-Path $PackDirectory 'install.ps1'
    $stdout = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-pack-' + [guid]::NewGuid().ToString('N') + '.out')
    $stderr = $stdout + '.err'
    try {
        $arguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $script + '"'))
        $process = Start-Process -FilePath $powershell -ArgumentList $arguments -WorkingDirectory $PackDirectory `
            -RedirectStandardOutput $stdout -RedirectStandardError $stderr -PassThru -WindowStyle Hidden
        $finished = $process.WaitForExit($TimeoutMinutes * 60 * 1000)
        if (-not $finished) {
            & taskkill.exe /PID $process.Id /T /F | Out-Null
            throw "install.ps1 duurde langer dan $TimeoutMinutes minuten en is gestopt."
        }
        foreach ($file in $stdout, $stderr) {
            if (Test-Path -LiteralPath $file) {
                Get-Content -LiteralPath $file | ForEach-Object { Write-RiseLine "  | $_" }
            }
        }
        return $process.ExitCode
    }
    finally {
        foreach ($file in $stdout, $stderr) {
            if (Test-Path -LiteralPath $file) {
                Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
            }
        }
    }
}

function Invoke-RiseSfcVerify {
    $sfc = Join-Path $env:WINDIR 'System32\sfc.exe'
    $process = Start-Process -FilePath $sfc -ArgumentList '/verifyonly' -Wait -PassThru -WindowStyle Hidden
    return $process.ExitCode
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
    $runner = { param($PackDirectory, $TimeoutMinutes) Invoke-RisePackInstall -PackDirectory $PackDirectory -TimeoutMinutes $TimeoutMinutes }
}
$sfcRunner = $SfcRunner
if ($null -eq $sfcRunner) {
    $sfcRunner = { Invoke-RiseSfcVerify }
}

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
    $exitCode = [int] (& $runner $packDirectory $PackTimeoutMinutes)
    if ($exitCode -ne 0) {
        throw "install.ps1 van $name eindigde met exitcode $exitCode."
    }
    $after = Get-RiseInventory -Provider $Provider
    $declares = $null
    $declaresProperty = $pack.PSObject.Properties['declares']
    if ($null -ne $declaresProperty) {
        $declares = $declaresProperty.Value
    }
    $comparison = Compare-RiseInventory -Before $before -After $after -Declares $declares -IgnorePath $IgnorePath
    if (-not $comparison.Ok) {
        foreach ($message in $comparison.Messages) {
            Write-RiseLine "FOUT: $message"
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

$sfcExit = [int] (& $sfcRunner)
if ($sfcExit -ne 0) {
    throw "sfc /verifyonly meldt schendingen (exitcode $sfcExit). Dat kan door een pakket komen of door de basisimage zelf. Zie CBS.log in Windows\Logs\CBS."
}
Write-RiseLine 'OK: sfc /verifyonly vond geen schendingen.'

$packsStaging = Join-Path $StagingRoot 'packs'
if (Test-Path -LiteralPath $packsStaging) {
    Remove-Item -LiteralPath $packsStaging -Recurse -Force
    Write-RiseLine 'OK: de pakketbestanden onder de bouwmap zijn verwijderd.'
}
Write-RiseLine 'RISE pakketten klaar.'
