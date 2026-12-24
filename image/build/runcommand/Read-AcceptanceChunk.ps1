# Read-AcceptanceChunk.ps1 - leest een stuk van het resultaatbestand van Run-Acceptance.ps1 (Run Command, SYSTEM, Windows PowerShell 5.1, alleen ASCII, alleen cmdlets en
# gewone operators: het draait ook in Constrained Language Mode). Run Command geeft hoogstens de laatste 4096 tekens terug, dus een stuk is hoogstens 3000 tekens. De pipeline
# zet voor dit script regels met $RiseAcceptanceOffset (het eerste teken van het stuk, standaard 0) en $RiseAcceptanceSize (de lengte van een stuk, standaard 3000). De
# uitvoer is een regel
# RISE-ACCEPTANCE-CHUNK offset=<o> length=<n> total=<t> data=[<het stuk>]
# of RISE-ACCEPTANCE-CHUNK missing (het bestand bestaat niet), RISE-ACCEPTANCE-CHUNK unreadable of RISE-ACCEPTANCE-CHUNK range total=<t> (de offset ligt buiten het bestand).
# De haken om het stuk beschermen spaties aan het begin en het einde, die Run Command wegsnijdt. De pipeline voegt de stukken samen en controleert de lengte en de
# controlesom uit de kopregel van Run-Acceptance.ps1; dit script leest alleen. De tests zetten $RiseAcceptanceResult.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$file = 'C:\RISE\state\pipeline-acceptance.txt'
$offset = 0
$size = 3000
if (Test-Path variable:RiseAcceptanceResult) { $file = [string] $RiseAcceptanceResult }
if (Test-Path variable:RiseAcceptanceOffset) { $offset = [int] $RiseAcceptanceOffset }
if (Test-Path variable:RiseAcceptanceSize) { $size = [int] $RiseAcceptanceSize }

if (-not (Test-Path -LiteralPath $file)) {
    Write-Output 'RISE-ACCEPTANCE-CHUNK missing'
    exit 0
}
$text = ''
try {
    $raw = Get-Content -LiteralPath $file -Raw -ErrorAction Stop
    if ($null -ne $raw) { $text = [string] $raw }
}
catch {
    Write-Output 'RISE-ACCEPTANCE-CHUNK unreadable'
    exit 0
}
if (($offset -lt 0) -or ($offset -gt $text.Length) -or ($size -lt 1)) {
    Write-Output ('RISE-ACCEPTANCE-CHUNK range total=' + $text.Length)
    exit 0
}
$length = $text.Length - $offset
if ($length -gt $size) { $length = $size }
$chunk = $text.Substring($offset, $length)
Write-Output ('RISE-ACCEPTANCE-CHUNK offset=' + $offset + ' length=' + $length + ' total=' + $text.Length + ' data=[' + $chunk + ']')
exit 0
