# Write-OverlayChunk.ps1 - draait met Run Command op de test-VM (SYSTEM, Windows PowerShell 5.1, alleen ASCII), alleen voor de overlay van de payload (alleen in
# mode test, alleen met postBuild.payloadOverlay, alleen op de test-VM van de run: na een mislukte eerste start voor de diagnose en na een geslaagde eerste start voor de rest van
# de test). De pipeline zet voor dit script
# $RiseOverlayIndex (het nummer van het stuk, vanaf 0) en $RiseOverlayData (het stuk tekst, met ~ voor een regeleinde). Het script zet het stuk in een
# eigen bestand in een tijdelijke map (een stuk opnieuw sturen overschrijft hetzelfde bestand) en meldt de lengte. De laatste regel is
# RISE-OVERLAY-CHUNK {"ok":true,"index":0,"length":20000}
# De tests zetten $RiseOverlayStaging (de map) in plaats van C:\Windows\Temp\rise-overlay.
$ErrorActionPreference = 'Stop'
$final = ''
try {
    # .NET-typen mogen niet in Constrained Language Mode (gehandhaafde applicatiecontrole); dan zou dit script halverwege stranden.
    if ("$($ExecutionContext.SessionState.LanguageMode)" -ne 'FullLanguage') { throw 'language-mode' }
    $staging = Join-Path $env:SystemRoot 'Temp\rise-overlay'
    if (Test-Path variable:RiseOverlayStaging) { $staging = [string] $RiseOverlayStaging }
    $index = [int] $RiseOverlayIndex
    $data = [string] $RiseOverlayData
    if ($index -lt 0 -or $index -gt 999) { throw 'index' }
    if ($data -notmatch '^[A-Za-z0-9+/=|~._\\-]*$') { throw 'tekens' }
    if (-not (Test-Path -LiteralPath $staging)) { [void] [System.IO.Directory]::CreateDirectory($staging) }
    $file = Join-Path $staging ('chunk-{0:D4}.txt' -f $index)
    [System.IO.File]::WriteAllText($file, $data, [System.Text.Encoding]::ASCII)
    $final = 'RISE-OVERLAY-CHUNK {"ok":true,"index":' + $index + ',"length":' + $data.Length + '}'
}
catch {
    $reason = 'error'
    if ("$($_.Exception.Message)" -in 'index', 'tekens', 'language-mode') { $reason = "$($_.Exception.Message)" }
    $final = 'RISE-OVERLAY-CHUNK {"ok":false,"reason":"' + $reason + '"}'
}
Write-Output $final
