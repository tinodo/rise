[CmdletBinding()]
param(
    [string] $InstallDir = 'C:\Program Files\RISE Testapp'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $csc)) {
    throw 'csc.exe van .NET Framework 4 ontbreekt.'
}

$source = Join-Path $PSScriptRoot 'files\TestApp.cs'
if (-not (Test-Path -LiteralPath $source)) {
    throw 'files\TestApp.cs ontbreekt.'
}

if (-not (Test-Path -LiteralPath $InstallDir)) {
    New-Item -ItemType Directory -Path $InstallDir | Out-Null
}

$output = Join-Path $InstallDir 'testapp.exe'
$arguments = @(
    '/nologo',
    '/target:winexe',
    '/optimize+',
    '/platform:anycpu',
    "/out:$output",
    '/reference:System.Windows.Forms.dll',
    '/reference:System.Drawing.dll',
    $source
)
$log = & $csc @arguments 2>&1
if ($LASTEXITCODE -ne 0) {
    $log | ForEach-Object { $_.ToString() } | Out-Host
    throw "csc.exe is mislukt met exitcode $LASTEXITCODE."
}
if (-not (Test-Path -LiteralPath $output)) {
    throw 'testapp.exe is niet gemaakt.'
}
"testapp.exe is gemaakt in $InstallDir" | Out-Host
