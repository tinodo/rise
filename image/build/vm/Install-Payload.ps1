[CmdletBinding()]
param(
    [switch] $Apply,
    [string] $Repository,
    [string] $CommitSha,
    [string] $ManifestPath,
    [string] $ManifestUri,
    [string] $ManifestSha256,
    [string] $ImageVersion = '',
    [ValidateSet('all', 'runtime', 'build')]
    [string] $Class = 'all',
    [string] $Root = 'C:\RISE',
    [string] $StagingRoot = 'C:\RISE-build',
    [string[]] $SkipBuildFolder = @(),
    [switch] $Clean,
    [switch] $RemoveBuildScripts,
    [switch] $SkipAcl,
    [scriptblock] $Downloader
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Zet de bestanden van de build op de VM. Zonder -Apply schrijft dit script niets en haalt het niets op:
# het toont wat het zou doen (plan-modus). Elk bestand komt uit raw.githubusercontent.com bij een vaste commit
# en moet de SHA-256 uit het manifest hebben. Bij elk verschil stopt het script.
#
# De doelpaden in het manifest beginnen met C:\RISE\ of C:\RISE-build\. -Root en -StagingRoot verleggen die
# mappen, voor de tests.
#
# -SkipBuildFolder slaat mappen onder de bouwmap over (de bestanden eronder komen niet in de selectie), bijvoorbeeld vm en packs.
# -Clean verwijdert eerst, voor elk gekozen doelpad, de eerste map of het eerste bestand onder de doelmap (bin, probe.ps1, packs,
# shell, policy, config.json) en haalt daarna alles opnieuw op. Zo blijft er niets staan wat een pakket heeft toegevoegd of
# aangepast. -RemoveBuildScripts verwijdert de mappen vm en packs onder de bouwmap; het sjabloon gebruikt het niet meer, want de
# bouwmap gaat pas weg in de lockdown.

function Write-RiseLine {
    param([string] $Text)
    Write-Output $Text
}

function Get-RiseSha256 {
    param([byte[]] $Bytes)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash($Bytes)
    }
    finally {
        $sha.Dispose()
    }
    return (($hash | ForEach-Object { $_.ToString('x2') }) -join '')
}

function Get-RiseFileSha256 {
    param([string] $Path)
    return Get-RiseSha256 -Bytes ([System.IO.File]::ReadAllBytes($Path))
}

function Invoke-RiseDownload {
    param([string] $Uri, [string] $OutFile)
    $ProgressPreference = 'SilentlyContinue'
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $attempt = 0
    while ($true) {
        $attempt++
        try {
            Invoke-WebRequest -Uri $Uri -OutFile $OutFile -UseBasicParsing -TimeoutSec 120
            return
        }
        catch {
            if ($attempt -ge 3) {
                throw
            }
            Start-Sleep -Seconds (5 * $attempt)
        }
    }
}

function Test-RiseTargetSegment {
    param([string] $Segment)
    if ($Segment -notmatch '^[A-Za-z0-9_-]([A-Za-z0-9._-]*[A-Za-z0-9_-])?$') {
        return $false
    }
    if ($Segment -match '^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(\..*)?$') {
        return $false
    }
    return $true
}

function Resolve-RiseTarget {
    param([string] $Target, [string] $RuntimeRoot, [string] $BuildRoot)

    if ($Target -notmatch '^C:\\RISE(-build)?\\.+$') {
        throw "Het doelpad ligt niet onder C:\RISE of C:\RISE-build: $Target"
    }
    $isBuild = $Target -match '^C:\\RISE-build\\'
    $prefixLength = if ($isBuild) { 'C:\RISE-build\'.Length } else { 'C:\RISE\'.Length }
    $relative = $Target.Substring($prefixLength)
    foreach ($segment in $relative.Split('\')) {
        if (-not (Test-RiseTargetSegment -Segment $segment)) {
            throw "Het doelpad bevat een niet toegestane naam: $Target"
        }
    }
    $base = if ($isBuild) { $BuildRoot } else { $RuntimeRoot }
    $full = [System.IO.Path]::GetFullPath((Join-Path $base $relative))
    $baseFull = [System.IO.Path]::GetFullPath($base).TrimEnd('\') + '\'
    if (-not $full.StartsWith($baseFull, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Het doelpad valt buiten de doelmap: $Target"
    }
    return $full
}

function Assert-RiseManifest {
    param([object] $Manifest, [string] $ExpectedCommit)

    if ($null -eq $Manifest.PSObject.Properties['schemaVersion'] -or $Manifest.schemaVersion -ne 1) {
        throw 'Het manifest heeft een onbekende schemaVersion.'
    }
    if ($Manifest.commit -ne $ExpectedCommit) {
        throw 'Het manifest hoort bij een andere commit dan de build.'
    }
    $files = @($Manifest.files)
    if ($files.Count -gt 2000) {
        throw 'Het manifest heeft te veel bestanden.'
    }
    $seen = @{}
    foreach ($file in $files) {
        if ($file.source -notmatch '^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$' -or $file.source -match '(^|/)\.\.?(/|$)') {
            throw "Ongeldig bronpad in het manifest: $($file.source)"
        }
        if ($file.sha256 -notmatch '^[0-9a-f]{64}$') {
            throw "Ongeldige SHA-256 in het manifest voor $($file.source)"
        }
        if ($file.class -notin 'runtime', 'build') {
            throw "Onbekende class in het manifest voor $($file.source)"
        }
        $key = ([string] $file.target).ToLowerInvariant()
        if ($seen.ContainsKey($key)) {
            throw "Twee regels in het manifest hebben hetzelfde doelpad: $($file.target)"
        }
        $seen[$key] = $true
    }
}

function Set-RiseDirectoryAcl {
    param([string] $Path, [bool] $UsersCanRead)

    $inherit = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    $propagation = [System.Security.AccessControl.PropagationFlags]::None
    $allow = [System.Security.AccessControl.AccessControlType]::Allow
    $acl = New-Object System.Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    $rules = @(
        @{ Sid = 'S-1-5-18'; Rights = 'FullControl' },
        @{ Sid = 'S-1-5-32-544'; Rights = 'FullControl' }
    )
    if ($UsersCanRead) {
        $rules += @{ Sid = 'S-1-5-32-545'; Rights = 'ReadAndExecute' }
    }
    foreach ($rule in $rules) {
        $sid = New-Object System.Security.Principal.SecurityIdentifier($rule.Sid)
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sid, $rule.Rights, $inherit, $propagation, $allow)))
    }
    # SetAccessControl schrijft alleen de lijst met toegangsregels. Set-Acl vraagt ook het recht voor het auditlogboek.
    (New-Object System.IO.DirectoryInfo($Path)).SetAccessControl($acl)
}

function Get-RiseWindowsBuild {
    $key = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $build = [string] $key.CurrentBuildNumber
    $revision = ''
    if ($null -ne $key.PSObject.Properties['UBR']) {
        $revision = '.' + [string] $key.UBR
    }
    return $build + $revision
}

# Een doelpad onder C:\RISE-build in een map die -SkipBuildFolder noemt?
function Test-RiseSkippedTarget {
    param([string] $Target, [string[]] $Folder)

    if ($Target -notmatch '^C:\\RISE-build\\') {
        return $false
    }
    $first = $Target.Substring('C:\RISE-build\'.Length).Split('\')[0]
    foreach ($name in $Folder) {
        if ($first -ieq $name) {
            return $true
        }
    }
    return $false
}

# De eerste map of het eerste bestand onder de doelmap waarin een doelpad ligt (volledig pad).
function Get-RiseCleanRoot {
    param([string] $FullTarget, [string] $Base)

    $baseFull = [System.IO.Path]::GetFullPath($Base).TrimEnd('\')
    $relative = $FullTarget.Substring($baseFull.Length + 1)
    return Join-Path $baseFull $relative.Split('\')[0]
}

if ([string]::IsNullOrWhiteSpace($CommitSha) -or $CommitSha -notmatch '^[0-9a-f]{40}$') {
    throw 'Geef -CommitSha mee: een volledige commit-SHA van 40 kleine hexadecimale tekens, geen branchnaam.'
}
if ([string]::IsNullOrWhiteSpace($Repository) -or $Repository -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') {
    throw 'Geef -Repository mee in de vorm eigenaar/naam.'
}
if ([string]::IsNullOrWhiteSpace($ManifestSha256) -or $ManifestSha256 -notmatch '^[0-9a-f]{64}$') {
    throw 'Geef -ManifestSha256 mee: 64 kleine hexadecimale tekens.'
}
if ([string]::IsNullOrWhiteSpace($ManifestPath) -eq [string]::IsNullOrWhiteSpace($ManifestUri)) {
    throw 'Geef precies een van -ManifestPath en -ManifestUri mee.'
}
if ($ImageVersion -ne '' -and $ImageVersion -notmatch '^[0-9]{4}\.[0-9]{1,2}\.[0-9]+$') {
    throw 'De imageversie heeft de vorm jjjj.m.n.'
}
foreach ($folderName in $SkipBuildFolder) {
    if ($folderName -notmatch '^[A-Za-z0-9_-]+$') {
        throw "Ongeldige mapnaam bij -SkipBuildFolder: $folderName"
    }
}

$download = $Downloader
if ($null -eq $download) {
    $download = { param($Uri, $OutFile) Invoke-RiseDownload -Uri $Uri -OutFile $OutFile }
}

$mode = if ($Apply) { 'UITVOEREN' } else { 'PLAN' }
Write-RiseLine "RISE payload ($mode): class $Class, commit $($CommitSha.Substring(0, 12))"

$manifestFile = $ManifestPath
$temporaryManifest = $null
if (-not [string]::IsNullOrWhiteSpace($ManifestUri)) {
    if ($ManifestUri -notmatch '^https://') {
        throw 'Het manifest komt alleen via https.'
    }
    if (-not $Apply) {
        Write-RiseLine "PLAN: manifest ophalen van $ManifestUri"
        Write-RiseLine 'PLAN: de rest hangt af van de inhoud; zonder -Apply volgt hier niets meer.'
        return
    }
    $temporaryManifest = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-manifest-' + [guid]::NewGuid().ToString('N') + '.json')
    & $download $ManifestUri $temporaryManifest
    $manifestFile = $temporaryManifest
}
try {
    if (-not (Test-Path -LiteralPath $manifestFile -PathType Leaf)) {
        throw "Het manifest ontbreekt: $manifestFile"
    }
    $manifestBytes = [System.IO.File]::ReadAllBytes($manifestFile)
    $actual = Get-RiseSha256 -Bytes $manifestBytes
    if ($actual -ne $ManifestSha256) {
        throw 'De SHA-256 van het manifest klopt niet. Het script stopt.'
    }
    $manifest = [System.Text.Encoding]::UTF8.GetString($manifestBytes) | ConvertFrom-Json
}
finally {
    if ($null -ne $temporaryManifest -and (Test-Path -LiteralPath $temporaryManifest)) {
        Remove-Item -LiteralPath $temporaryManifest -Force
    }
}
Assert-RiseManifest -Manifest $manifest -ExpectedCommit $CommitSha

$selected = @($manifest.files | Where-Object { $Class -eq 'all' -or $_.class -eq $Class })
if ($SkipBuildFolder.Count -gt 0) {
    $selected = @($selected | Where-Object { -not (Test-RiseSkippedTarget -Target $_.target -Folder $SkipBuildFolder) })
}
Write-RiseLine "Manifest: $(@($manifest.files).Count) bestanden, $($selected.Count) voor class $Class$(if ($SkipBuildFolder.Count -gt 0) { ', zonder de mappen ' + ($SkipBuildFolder -join ', ') + ' onder de bouwmap' })."

$plan = @()
foreach ($file in $selected) {
    $target = Resolve-RiseTarget -Target $file.target -RuntimeRoot $Root -BuildRoot $StagingRoot
    $url = "https://raw.githubusercontent.com/$Repository/$CommitSha/$($file.source)"
    $isBuild = $file.target -match '^C:\\RISE-build\\'
    $plan += [pscustomobject]@{ Source = $file.source; Url = $url; Target = $target; Sha256 = $file.sha256; IsBuild = $isBuild }
}

$cleanPaths = @()
if ($Clean) {
    foreach ($item in $plan) {
        $base = if ($item.IsBuild) { $StagingRoot } else { $Root }
        $cleanPaths += Get-RiseCleanRoot -FullTarget $item.Target -Base $base
    }
    $cleanPaths = @($cleanPaths | Select-Object -Unique)
}

if (-not $Apply) {
    foreach ($path in $cleanPaths) {
        Write-RiseLine "PLAN: $path verwijderen en opnieuw ophalen (-Clean)"
    }
    foreach ($item in $plan) {
        Write-RiseLine "PLAN: $($item.Source) -> $($item.Target)"
    }
    Write-RiseLine 'PLAN: rechten zetten op de mappen, build-info.json schrijven.'
    if ($RemoveBuildScripts) {
        Write-RiseLine 'PLAN: de mappen vm en packs onder de bouwmap verwijderen.'
    }
    return
}

foreach ($directory in @($Root, $StagingRoot)) {
    if (-not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory | Out-Null
    }
}

foreach ($path in $cleanPaths) {
    if (Test-Path -LiteralPath $path) {
        Remove-Item -LiteralPath $path -Recurse -Force
        Write-RiseLine "OK: $path verwijderd (-Clean)"
    }
}

foreach ($item in $plan) {
    $parent = Split-Path -Parent $item.Target
    if (-not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $temporary = $item.Target + '.rise-tmp'
    & $download $item.Url $temporary
    $actualHash = Get-RiseFileSha256 -Path $temporary
    if ($actualHash -ne $item.Sha256) {
        Remove-Item -LiteralPath $temporary -Force
        throw "De SHA-256 klopt niet voor $($item.Source). Het script stopt."
    }
    Move-Item -LiteralPath $temporary -Destination $item.Target -Force
    Write-RiseLine "OK: $($item.Source)"
}

if ($Class -ne 'build') {
    $info = [ordered]@{
        schemaVersion = 1
        imageVersion = $ImageVersion
        windowsBuild = Get-RiseWindowsBuild
        commit = $CommitSha
        builtUtc = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
    }
    $infoText = ($info | ConvertTo-Json) + "`n"
    [System.IO.File]::WriteAllBytes((Join-Path $Root 'build-info.json'), (New-Object System.Text.UTF8Encoding($false)).GetBytes($infoText))
    Write-RiseLine "OK: build-info.json (Windows-build $($info.windowsBuild))"
}

if ($RemoveBuildScripts) {
    foreach ($name in 'vm', 'packs') {
        $path = Join-Path $StagingRoot $name
        if (Test-Path -LiteralPath $path) {
            Remove-Item -LiteralPath $path -Recurse -Force
            Write-RiseLine "OK: $path verwijderd"
        }
    }
}

if (-not $SkipAcl) {
    Set-RiseDirectoryAcl -Path $Root -UsersCanRead $true
    Set-RiseDirectoryAcl -Path $StagingRoot -UsersCanRead $false
    Write-RiseLine 'OK: rechten gezet (SYSTEM en beheerders volledig, gebruikers lezen en uitvoeren op de RISE-map).'
}
Write-RiseLine 'RISE payload klaar.'
