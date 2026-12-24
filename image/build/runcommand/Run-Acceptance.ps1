# Run-Acceptance.ps1 - draait de aanvalstest op de test-VM en bewaart de uitvoer in een bestand (Run Command, SYSTEM, Windows PowerShell 5.1, alleen ASCII).
# Het script start C:\RISE\bin\acceptance.ps1 MET -Apply: zonder -Apply is acceptance.ps1 een plan (het toont de pogingen en voert er geen uit) en geeft het geen resultaat.
# Run Command geeft hoogstens de laatste 4096 tekens van de uitvoer terug en een afgekapt document is voor de pipeline niet van een volledig te onderscheiden. Daarom
# schrijft dit script de uitvoer als een regel (regeleinden en tabs worden spaties, tekens buiten ASCII een vraagteken) naar C:\RISE\state\pipeline-acceptance.txt en
# geeft het alleen een kopregel:
# RISE-ACCEPTANCE {"ok":true,"action":"run","exit":0,"error":"","lines":1,"length":N,"sha256":"<64 hexadecimale tekens>","clipped":false}
# of RISE-ACCEPTANCE {"ok":false,"action":"run","reason":"script-missing|write-failed|hash-failed"}. De pipeline leest het bestand daarna in stukken met
# Read-AcceptanceChunk.ps1 en controleert de lengte en de controlesom (image/build/AcceptanceRun.Lib.ps1). exit is de afsluitcode van acceptance.ps1 (-1 als die ontbreekt),
# error de (afgekapte, ASCII) tekst van een fout die het script gooide, lines het aantal regels van de uitvoer en clipped waar als de uitvoer langer was dan het maximum
# en is afgekapt (dan is het resultaat niet bruikbaar). Het script gebruikt alleen cmdlets en gewone operators, zodat het ook in Constrained Language Mode draait (de
# gehandhaafde ronde van de test-VM laat Run Command daarin draaien); voor de controlesom is certutil.exe de terugval als Get-FileHash niet laadt (een lege uitvoer heeft de vaste
# SHA-256 van een lege tekst). De tests zetten $RiseAcceptanceScript, $RiseAcceptanceResult en $RiseAcceptanceMaxChars.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$acceptanceScript = 'C:\RISE\bin\acceptance.ps1'
$resultFile = 'C:\RISE\state\pipeline-acceptance.txt'
$maxChars = 100000
if (Test-Path variable:RiseAcceptanceScript) { $acceptanceScript = [string] $RiseAcceptanceScript }
if (Test-Path variable:RiseAcceptanceResult) { $resultFile = [string] $RiseAcceptanceResult }
if (Test-Path variable:RiseAcceptanceMaxChars) { $maxChars = [int] $RiseAcceptanceMaxChars }

function ConvertTo-JsonText {
    param([AllowNull()][string] $Text, [int] $Max = 160)
    if ($null -eq $Text) { return '' }
    $t = [regex]::Replace($Text, '[\r\n\t]+', ' ')
    $t = [regex]::Replace($t, '[^\x20-\x7E]', '?')
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max - 3) + '...' }
    return [regex]::Replace($t, '(["\\])', '\$1')
}

function Write-Header {
    param([string] $Json)
    Write-Output ('RISE-ACCEPTANCE ' + $Json)
}

# De controlesom: Get-FileHash, en zo niet (in een sessie die zichzelf met de hand in Constrained Language Mode zette, laadt die cmdlet niet: 'Only core types are
# supported in this language mode'), dan certutil.exe -hashfile. Beide geven SHA-256 als 64 hexadecimale tekens; certutil toont ze op sommige Windows-versies met spaties.
function Get-Sha256Text {
    param([string] $Path)
    try {
        $hash = [string] (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash
        if ($hash -match '^[0-9A-Fa-f]{64}$') { return $hash.ToLower() }
    }
    catch { $hash = '' }
    $exe = Join-Path $env:SystemRoot 'System32\certutil.exe'
    foreach ($line in @(& $exe -hashfile $Path SHA256 2>&1 | ForEach-Object { "$_" })) {
        $candidate = [regex]::Replace($line, '\s', '')
        if ($candidate -match '^[0-9A-Fa-f]{64}$') { return $candidate.ToLower() }
    }
    return ''
}

if (-not (Test-Path -LiteralPath $acceptanceScript)) {
    Write-Output 'acceptance.ps1 ontbreekt op de VM.'
    Write-Header '{"ok":false,"action":"run","reason":"script-missing"}'
    exit 0
}
if (Test-Path -LiteralPath $resultFile) { Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue }

$lines = @()
$errorText = ''
try { $lines = @(& $acceptanceScript -Apply) }
catch { $errorText = ConvertTo-JsonText -Text ([string] $_.Exception.Message) }
$exitCode = -1
if (Test-Path variable:LASTEXITCODE) { $exitCode = [int] $LASTEXITCODE }

$parts = @()
foreach ($line in $lines) { $parts += [string] $line }
$text = [regex]::Replace(($parts -join ' '), '[\r\n\t]+', ' ')
$text = [regex]::Replace($text, '[^\x20-\x7E]', '?').Trim()
$clipped = 'false'
if ($text.Length -gt $maxChars) {
    $text = $text.Substring(0, $maxChars)
    $clipped = 'true'
}

try {
    $directory = Split-Path -Parent $resultFile
    if ($directory -and -not (Test-Path -LiteralPath $directory)) { New-Item -ItemType Directory -Force -Path $directory | Out-Null }
    Set-Content -LiteralPath $resultFile -Value $text -Encoding Ascii -NoNewline -ErrorAction Stop
}
catch {
    Write-Output ('Het resultaat is niet naar het bestand te schrijven: ' + (ConvertTo-JsonText -Text ([string] $_.Exception.Message)))
    Write-Header '{"ok":false,"action":"run","reason":"write-failed"}'
    exit 0
}

$sha = ''
if ($text.Length -eq 0) {
    # De SHA-256 van een lege tekst is een vaste waarde, en certutil.exe kan een leeg bestand niet hashen (ERROR_FILE_INVALID): een lege uitvoer heeft de terugval niet nodig.
    $sha = 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855'
}
else {
    $sha = Get-Sha256Text -Path $resultFile
}
if (-not $sha) {
    Write-Header '{"ok":false,"action":"run","reason":"hash-failed"}'
    exit 0
}

Write-Header ('{"ok":true,"action":"run","exit":' + $exitCode + ',"error":"' + $errorText + '","lines":' + @($lines).Count + ',"length":' + $text.Length + ',"sha256":"' + $sha + '","clipped":' + $clipped + '}')
exit 0
