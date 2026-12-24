# Apply-PayloadOverlay.ps1 - draait met Run Command op de test-VM (SYSTEM, Windows PowerShell 5.1, alleen ASCII), alleen voor de overlay van de payload (alleen in
# mode test, alleen met postBuild.payloadOverlay, alleen op de test-VM van de run: na een mislukte eerste start voor de diagnose en na een geslaagde eerste start voor de rest van de test).
# Het script voegt de stukken van Write-OverlayChunk.ps1 samen, controleert de lengte en de SHA-256 van het geheel (de pipeline zet $RiseOverlayChunks,
# $RiseOverlayLength en $RiseOverlaySha256) en pakt elk bestand uit (base64, gzip) en controleert zijn lengte en SHA-256. Pas als alles klopt, zet het
# de bestanden neer onder C:\RISE (alleen probe.ps1 en bin\...): een bestaand bestand wordt ter plekke overschreven, zodat het zijn rechten houdt; een nieuw
# bestand erft de rechten van de map (SYSTEM en beheerders volledig, gebruikers lezen en uitvoeren, zoals Install-Payload.ps1 ze zet). De tijdelijke
# map gaat daarna weg. Het script maakt niets anders; het start de taak niet.
# De uitvoer is een regel OVERLAY <pad> <nieuw|gewijzigd|ongewijzigd> <bytes> bytes sha256 <12 tekens> per bestand en de laatste regel
# RISE-OVERLAY {"ok":true,"files":9,"changed":2,"bytes":123456} of RISE-OVERLAY {"ok":false,"reason":"sha256"} (en dan is er niets neergezet). Het script
# gebruikt .NET-typen (SHA-256, gzip) en weigert daarom in Constrained Language Mode (reason language-mode): de overlay werkt alleen op een image in auditmodus.
# De tests zetten $RiseOverlayRoot en $RiseOverlayStaging (in plaats van C:\RISE en C:\Windows\Temp\rise-overlay).
$ErrorActionPreference = 'Stop'
$out = @()
$final = ''
$known = @('param', 'chunk-missing', 'length', 'sha256', 'format', 'target', 'dubbel', 'file-sha256', 'empty', 'language-mode')

function Get-Sha256Text {
    param([byte[]] $Bytes)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = $sha.ComputeHash($Bytes) } finally { $sha.Dispose() }
    return (($hash | ForEach-Object { $_.ToString('x2') }) -join '')
}

try {
    # .NET-typen mogen niet in Constrained Language Mode (gehandhaafde applicatiecontrole); dan zou dit script halverwege stranden.
    if ("$($ExecutionContext.SessionState.LanguageMode)" -ne 'FullLanguage') { throw 'language-mode' }
    $root = 'C:\RISE'
    if (Test-Path variable:RiseOverlayRoot) { $root = [string] $RiseOverlayRoot }
    $staging = Join-Path $env:SystemRoot 'Temp\rise-overlay'
    if (Test-Path variable:RiseOverlayStaging) { $staging = [string] $RiseOverlayStaging }
    $count = [int] $RiseOverlayChunks
    $expectedLength = [int] $RiseOverlayLength
    $expectedSha = [string] $RiseOverlaySha256
    if ($count -lt 1 -or $count -gt 999 -or $expectedSha -notmatch '^[0-9a-f]{64}$') { throw 'param' }

    $builder = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $count; $i++) {
        $chunkFile = Join-Path $staging ('chunk-{0:D4}.txt' -f $i)
        if (-not (Test-Path -LiteralPath $chunkFile)) { throw 'chunk-missing' }
        [void] $builder.Append([System.IO.File]::ReadAllText($chunkFile, [System.Text.Encoding]::ASCII))
    }
    $text = $builder.ToString()
    if ($text.Length -ne $expectedLength) { throw 'length' }
    if ((Get-Sha256Text -Bytes ([System.Text.Encoding]::ASCII.GetBytes($text))) -ne $expectedSha) { throw 'sha256' }

    # Eerst alles uitpakken en controleren, dan pas schrijven.
    $items = New-Object System.Collections.Generic.List[object]
    $seen = @{}
    $rootFull = [System.IO.Path]::GetFullPath($root).TrimEnd('\') + '\'
    foreach ($entry in $text.Split('~')) {
        if ($entry.Length -eq 0) { continue }
        $fields = $entry.Split('|')
        if ($fields.Count -ne 4) { throw 'format' }
        $relative = $fields[0]
        if ($relative -notmatch '^(probe\.ps1|bin(\\[A-Za-z0-9._-]+)+)$') { throw 'target' }
        foreach ($segment in $relative.Split('\')) {
            if ($segment -match '^\.+$') { throw 'target' }
        }
        $key = $relative.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { throw 'dubbel' }
        $seen[$key] = $true
        if ($fields[1] -notmatch '^[0-9a-f]{64}$' -or $fields[2] -notmatch '^[0-9]{1,8}$') { throw 'format' }
        $compressed = [System.Convert]::FromBase64String($fields[3])
        $memory = New-Object System.IO.MemoryStream(, $compressed)
        $gzip = New-Object System.IO.Compression.GZipStream($memory, [System.IO.Compression.CompressionMode]::Decompress)
        $decoded = New-Object System.IO.MemoryStream
        try { $gzip.CopyTo($decoded) } finally { $gzip.Dispose(); $memory.Dispose() }
        $bytes = $decoded.ToArray()
        if ($bytes.Length -ne [int] $fields[2] -or (Get-Sha256Text -Bytes $bytes) -ne $fields[1]) { throw 'file-sha256' }
        $target = [System.IO.Path]::GetFullPath((Join-Path $root $relative))
        if (-not $target.StartsWith($rootFull, [StringComparison]::OrdinalIgnoreCase)) { throw 'target' }
        $items.Add(@{ Relative = $relative; Bytes = $bytes; Sha = $fields[1]; Target = $target })
    }
    if ($items.Count -eq 0) { throw 'empty' }

    $changed = 0
    $total = 0
    foreach ($item in $items) {
        $parent = Split-Path -Parent $item.Target
        if (-not (Test-Path -LiteralPath $parent)) { [void] [System.IO.Directory]::CreateDirectory($parent) }
        $status = 'nieuw'
        if (Test-Path -LiteralPath $item.Target -PathType Leaf) {
            if ((Get-Sha256Text -Bytes ([System.IO.File]::ReadAllBytes($item.Target))) -eq $item.Sha) { $status = 'ongewijzigd' } else { $status = 'gewijzigd' }
        }
        if ($status -ne 'ongewijzigd') {
            $stream = [System.IO.File]::Open($item.Target, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            try { $stream.SetLength(0); $stream.Write($item.Bytes, 0, $item.Bytes.Length) } finally { $stream.Dispose() }
            $changed++
        }
        $total += $item.Bytes.Length
        $out += ('OVERLAY ' + $item.Relative + ' ' + $status + ' ' + $item.Bytes.Length + ' bytes sha256 ' + $item.Sha.Substring(0, 12))
    }
    Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
    $final = 'RISE-OVERLAY {"ok":true,"files":' + $items.Count + ',"changed":' + $changed + ',"bytes":' + $total + '}'
}
catch {
    $reason = 'error'
    if ($known -contains "$($_.Exception.Message)") { $reason = "$($_.Exception.Message)" }
    $final = 'RISE-OVERLAY {"ok":false,"reason":"' + $reason + '"}'
}
foreach ($line in $out) { Write-Output $line }
Write-Output $final
