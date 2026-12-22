# Draait met Run Command op de test-VM van de auditronde (SYSTEM, Windows PowerShell 5.1, alleen ASCII).
# Geeft een stuk van het bestand dat Export-CodeIntegrityEvents.ps1 maakte. Run Command geeft hoogstens 4 KB terug,
# dus een stuk is hoogstens 3000 tekens. De pipeline zet voor dit script een regel met $RiseChunkIndex (het nummer van het stuk).
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$file = 'C:\Windows\Temp\rise-ci-evidence.b64'
$size = 3000
$index = 0
if (Test-Path variable:RiseChunkFile) { $file = [string] $RiseChunkFile }
if (Test-Path variable:RiseChunkSize) { $size = [int] $RiseChunkSize }
if (Test-Path variable:RiseChunkIndex) { $index = [int] $RiseChunkIndex }

$text = [System.IO.File]::ReadAllText($file)
$start = $index * $size
if ($start -ge $text.Length) {
    Write-Output ''
}
else {
    $length = [Math]::Min($size, $text.Length - $start)
    Write-Output $text.Substring($start, $length)
}
