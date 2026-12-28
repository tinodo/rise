# Read-EvidenceChunk.ps1 - draait met Run Command op de test-VM van de auditronde en van de gehandhaafde ronde (SYSTEM, Windows PowerShell 5.1, alleen ASCII, ook in Constrained Language Mode: alleen cmdlets en tekstmethoden).
# Geeft een stuk van het bestand dat Export-CodeIntegrityEvents.ps1 of Read-CodeIntegrityBlocks.ps1 maakte. Run Command geeft hoogstens 4 KB terug,
# dus een stuk is hoogstens 3000 tekens. De pipeline zet voor dit script een regel met $RiseChunkIndex (het nummer van het stuk).
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$file = 'C:\Windows\Temp\rise-ci-evidence.b64'
$size = 3000
$index = 0
if (Test-Path variable:RiseChunkFile) { $file = [string] $RiseChunkFile }
if (Test-Path variable:RiseChunkSize) { $size = [int] $RiseChunkSize }
if (Test-Path variable:RiseChunkIndex) { $index = [int] $RiseChunkIndex }

$text = Get-Content -LiteralPath $file -Raw
if ($null -eq $text) { $text = '' }
$start = $index * $size
if ($start -ge $text.Length) {
    Write-Output ''
}
else {
    $length = $size
    if ($text.Length - $start -lt $length) { $length = $text.Length - $start }
    Write-Output $text.Substring($start, $length)
}
