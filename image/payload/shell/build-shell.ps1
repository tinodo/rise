# build-shell.ps1 - bouwt de RISE-shell (RiseShell.cs) met de ingebouwde compiler van .NET Framework 4.
# Windows PowerShell 5.1. De standaarduitvoer is C:\Program Files\RISE\Shell\RiseShell.exe op de VM; een test
# geeft een andere map op. Er komt geen extra software op de VM: alleen csc.exe van Windows zelf.
# Zonder -Apply is dit een plan: het script toont de opdracht en bouwt niets.
# Het script geeft een object met Path en Sha256 terug. De build legt die hash vast in het manifest en in de
# AppLocker-regel van de shell.
[CmdletBinding()]
param(
    [string] $OutputDirectory = (Join-Path $(if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }) 'RISE\Shell'),
    [string] $SourcePath,
    [switch] $Apply
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Onder -File is $PSScriptRoot in Windows PowerShell 5.1 (in een script met [CmdletBinding()]) nog leeg in de standaardwaarden van param() (PowerShell/PowerShell #4688): de standaardwaarde van
# -SourcePath staat daarom hier. Zie image/payload/README.md, 'Geen $PSScriptRoot in param()'.
if ([string]::IsNullOrEmpty($SourcePath)) { $SourcePath = Join-Path $PSScriptRoot 'RiseShell.cs' }

$csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $csc)) { throw 'csc.exe van .NET Framework 4 ontbreekt.' }
if (-not (Test-Path -LiteralPath $SourcePath -PathType Leaf)) { throw ('Bronbestand ontbreekt: ' + $SourcePath) }

$output = Join-Path $OutputDirectory 'RiseShell.exe'
$arguments = @(
    '/nologo',
    '/target:winexe',
    '/optimize+',
    '/platform:anycpu',
    '/warnaserror+',
    ('/out:' + $output),
    '/reference:System.Windows.Forms.dll',
    '/reference:System.Drawing.dll',
    $SourcePath
)

if (-not $Apply) {
    Write-Output 'Plan (er wordt niets gebouwd). Met -Apply voert het script uit:'
    Write-Output ($csc + ' ' + ($arguments -join ' '))
    Write-Output ('Uitvoer: ' + $output)
    return
}

if (-not (Test-Path -LiteralPath $OutputDirectory)) {
    New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
}
$log = & $csc @arguments 2>&1
$exitCode = $LASTEXITCODE
if ($exitCode -ne 0) {
    $log | ForEach-Object { Write-Output $_.ToString() }
    throw ('csc.exe is mislukt met afsluitcode ' + $exitCode + '.')
}
if (-not (Test-Path -LiteralPath $output -PathType Leaf)) { throw 'RiseShell.exe is niet gemaakt.' }

$stream = [System.IO.File]::OpenRead($output)
try {
    $algorithm = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = (($algorithm.ComputeHash($stream) | ForEach-Object { $_.ToString('x2') }) -join '') } finally { $algorithm.Dispose() }
}
finally {
    $stream.Dispose()
}
[pscustomobject]@{ Path = $output; Sha256 = $hash }
