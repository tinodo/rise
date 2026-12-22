[CmdletBinding()]
param(
    [string] $RepositoryRoot,
    [string] $CommitSha,
    [string] $OutputPath,
    [string[]] $Packs = @(),
    [string] $GeneratedUtc,
    [string] $ConfigSource
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Schrijft manifest.json voor een commit: per bestand de bron, het doelpad op de VM en de SHA-256 (met LF).
# De functies staan in ImageManifest.Lib.ps1. Dit script heeft het param-blok, dus gebruik het niet met dot-sourcing
# in een script dat dezelfde parameternamen heeft. -ConfigSource is het pad van de gekozen configuratie
# (bijvoorbeeld image/config/rise-test.json); die komt als C:\RISE-build\config.json in het manifest.

. (Join-Path $PSScriptRoot 'ImageManifest.Lib.ps1')

if ($MyInvocation.InvocationName -eq '.') {
    return
}

if ([string]::IsNullOrWhiteSpace($CommitSha) -or [string]::IsNullOrWhiteSpace($OutputPath)) {
    throw 'Gebruik: New-ImageManifest.ps1 -CommitSha <sha> -OutputPath <pad> [-RepositoryRoot <pad>] [-Packs <namen>] [-GeneratedUtc <tijd>] [-ConfigSource <pad>]'
}
if ([string]::IsNullOrWhiteSpace($RepositoryRoot)) {
    $RepositoryRoot = Get-ImageRepositoryRoot
}
$generatedTime = if ([string]::IsNullOrWhiteSpace($GeneratedUtc)) {
    [DateTime]::UtcNow
}
else {
    [DateTime]::Parse($GeneratedUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal)
}
$manifest = New-ImageManifest -RepositoryRoot $RepositoryRoot -CommitSha $CommitSha -Packs $Packs -GeneratedUtc $generatedTime -ConfigSource $ConfigSource
$bytes = [Text.UTF8Encoding]::new($false).GetBytes($manifest.Json)
[IO.File]::WriteAllBytes($OutputPath, $bytes)
"Manifest: $($manifest.Files.Count) bestanden, sha256 $(Get-BytesSha256Hex -Bytes $bytes)"
