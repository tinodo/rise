Set-StrictMode -Version Latest

# Experiment D van mode test: de payload uit de repository over het image heen zetten op de test-VM van de run, zodat een fout in de scripts van de eerste
# start in ongeveer 30 minuten blijkt in plaats van na een bouw van ruim 90 minuten. Alleen in mode test, alleen met postBuild.payloadOverlay in een eigen
# configuratie, alleen als de eerste start niet klaar kwam en alleen op de test-VM van de run (Assert-ExperimentTarget). Dit bewijst de scripts, NIET het
# image: de test van de versie blijft mislukt, ook als de overlay slaagt.
#
# Wat erover gaat, is wat Install-Payload.ps1 op de bouw-VM zou neerzetten (runtime, uit het manifest van de run): C:\RISE\probe.ps1 en C:\RISE\bin\...
# (dus ook bin\lib). De test-VM heeft geen toegang tot het internet die de pipeline kan gebruiken (de firewall van het image staat standaard dicht), dus
# de bestanden gaan met Run Command: per bestand gzip en base64, in stukken van OverlayChunkChars tekens. De SHA-256 van elk bestand komt uit het manifest
# (over de inhoud met LF) en wordt op de runner en op de VM gecontroleerd. De scripts op de VM (runcommand\Write-OverlayChunk.ps1 en
# runcommand\Apply-PayloadOverlay.ps1) zetten pas neer als alles klopt, en houden de rechten van het bestaande bestand.

$script:OverlayChunkChars = 20000
$script:OverlayChunkRetries = 3
$script:OverlayRetryWaitSeconds = 15
$script:OverlayWriteScriptName = 'Write-OverlayChunk.ps1'
$script:OverlayApplyScriptName = 'Apply-PayloadOverlay.ps1'
$script:OverlayTargetPattern = '^C:\\RISE\\(?<relative>probe\.ps1|bin(?:\\[A-Za-z0-9._-]+)+)$'
$script:OverlayBanner = 'experiment: payload uit de repository over het image gezet; dit bewijst de scripts, NIET het image'

# Het pakket van de overlay uit de bestanden van het manifest (source, target, sha256 en class per bestand): alleen runtime-bestanden onder
# C:\RISE\bin en C:\RISE\probe.ps1. Elk bestand wordt van de schijf gelezen, naar LF omgezet en gecontroleerd tegen de SHA-256 van het manifest.
function New-PayloadOverlayPackage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RepositoryRoot,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $File,

        [int] $ChunkChars = $script:OverlayChunkChars
    )

    $selected = [System.Collections.Generic.List[object]]::new()
    foreach ($record in $File) {
        if ([string] $record.class -ne 'runtime') { continue }
        $match = [regex]::Match([string] $record.target, $script:OverlayTargetPattern)
        if ($match.Success) {
            $selected.Add([pscustomobject]@{ Record = $record; Relative = $match.Groups['relative'].Value })
        }
    }
    if ($selected.Count -eq 0) {
        throw 'Er is geen bestand van de payload om over het image te zetten (C:\RISE\probe.ps1 en C:\RISE\bin\...).'
    }
    $rootFull = [System.IO.Path]::GetFullPath($RepositoryRoot).TrimEnd('\') + '\'
    $lines = [System.Collections.Generic.List[string]]::new()
    $files = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @($selected | Sort-Object { $_.Relative })) {
        $source = [string] $item.Record.source
        $sourceName = Get-SafeName -Value (Split-Path -Leaf $source) -MaxLength 80
        $path = [System.IO.Path]::GetFullPath((Join-Path $RepositoryRoot ($source -replace '/', '\')))
        if (-not $path.StartsWith($rootFull, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Het bronpad van het bestand $sourceName valt buiten de repository."
        }
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Het bronbestand $sourceName van de overlay bestaat niet in de checkout."
        }
        $bytes = ConvertTo-LfBytes -Bytes ([System.IO.File]::ReadAllBytes($path))
        $sha = Get-BytesSha256Hex -Bytes $bytes
        if ($sha -ne [string] $item.Record.sha256) {
            throw "De SHA-256 van $sourceName in de checkout komt niet overeen met het manifest van de run. De overlay gebruikt alleen wat het manifest noemt."
        }
        $memory = [System.IO.MemoryStream]::new()
        $gzip = [System.IO.Compression.GZipStream]::new($memory, [System.IO.Compression.CompressionLevel]::Optimal)
        try { $gzip.Write($bytes, 0, $bytes.Length) } finally { $gzip.Dispose() }
        $compressed = $memory.ToArray()
        $lines.Add($item.Relative + '|' + $sha + '|' + $bytes.Length + '|' + [Convert]::ToBase64String($compressed))
        $files.Add([pscustomobject]@{ Relative = $item.Relative; Bytes = $bytes.Length; Sha256 = $sha; CompressedBytes = $compressed.Length })
    }
    $text = $lines -join '~'
    $chunks = [System.Collections.Generic.List[string]]::new()
    for ($offset = 0; $offset -lt $text.Length; $offset += $ChunkChars) {
        $chunks.Add($text.Substring($offset, [math]::Min($ChunkChars, $text.Length - $offset)))
    }
    return [pscustomobject]@{
        Files = @($files)
        Text = $text
        Length = $text.Length
        Sha256 = (Get-BytesSha256Hex -Bytes ([System.Text.Encoding]::ASCII.GetBytes($text)))
        Chunks = @($chunks)
        TotalBytes = [int] (@($files | Measure-Object -Property Bytes -Sum).Sum)
    }
}

# De reden van een weigering door een VM-script (de VM antwoordde, het script zei nee), in woorden.
function Get-OverlayRefusalText {
    [CmdletBinding()]
    param(
        [AllowEmptyString()]
        [string] $Reason
    )

    if ($Reason -eq 'language-mode') {
        return 'de VM draait in Constrained Language Mode (gehandhaafde applicatiecontrole): de overlay werkt alleen op een image in auditmodus'
    }
    return "reden: $(Get-SafeName -Value $Reason -MaxLength 30)"
}

# Een stuk naar de VM: tot OverlayChunkRetries keer (een Run Command die tijdelijk mislukt), met controle van het antwoord.
function Send-OverlayChunk {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [int] $Index,

        [Parameter(Mandatory)]
        [string] $Data
    )

    $body = Get-RunCommandScriptText -Name $script:OverlayWriteScriptName
    $text = "`$RiseOverlayIndex = $Index`n`$RiseOverlayData = '$Data'`n" + $body
    $detail = ''
    for ($attempt = 1; $attempt -le $script:OverlayChunkRetries; $attempt++) {
        if ($attempt -gt 1) {
            # Een Run Command die nog loopt, laat een volgende met een Conflict weigeren; even wachten helpt dan.
            & $Session.Sleep $script:OverlayRetryWaitSeconds
        }
        $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
            -ScriptText $text -Description "overlay: stuk $Index naar de VM"
        if (-not $run.Success) {
            $detail = "de Run Command mislukte: $($run.Detail)"
            continue
        }
        $match = [regex]::Match([string] $run.StdOut, '(?m)^RISE-OVERLAY-CHUNK (\{.*\})\s*$')
        $result = $null
        if ($match.Success) {
            try { $result = $match.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop } catch { $result = $null }
        }
        if ($null -eq $result) {
            $detail = "geen geldige resultaatregel RISE-OVERLAY-CHUNK (uitvoer: $(Get-OutputShape -Text $run.StdOut))"
            continue
        }
        if (([string] (Get-OptionalProperty -InputObject $result -Name 'ok' -Default $false)) -ne 'True') {
            return [pscustomobject]@{ Ok = $false; Detail = "de VM weigerde het stuk ($(Get-OverlayRefusalText -Reason ([string] (Get-OptionalProperty -InputObject $result -Name 'reason' -Default 'onbekend'))))" }
        }
        if ([int] (Get-OptionalProperty -InputObject $result -Name 'length' -Default -1) -ne $Data.Length) {
            $detail = 'de VM meldt een andere lengte dan het stuk dat is gestuurd'
            continue
        }
        return [pscustomobject]@{ Ok = $true; Detail = '' }
    }
    return [pscustomobject]@{ Ok = $false; Detail = "$detail (na $($script:OverlayChunkRetries) pogingen)" }
}

# Het pakket naar de VM en neerzetten: de stukken, dan het neerzetten met de controles van lengte en SHA-256. Gooit niet: Ok en Detail zeggen hoe het ging.
function Send-PayloadOverlay {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Package
    )

    $answer = [ordered]@{ Ok = $false; Reason = ''; Detail = ''; Lines = @(); Files = 0; Changed = 0; Bytes = 0; Chunks = @($Package.Chunks).Count }
    for ($index = 0; $index -lt @($Package.Chunks).Count; $index++) {
        $sent = Send-OverlayChunk -Session $Session -Index $index -Data ([string] $Package.Chunks[$index])
        if (-not $sent.Ok) {
            $answer.Reason = 'chunk'
            $answer.Detail = "stuk $index van $(@($Package.Chunks).Count): $($sent.Detail)"
            return [pscustomobject]$answer
        }
    }
    $body = Get-RunCommandScriptText -Name $script:OverlayApplyScriptName
    $text = "`$RiseOverlayChunks = $(@($Package.Chunks).Count)`n`$RiseOverlayLength = $($Package.Length)`n`$RiseOverlaySha256 = '$($Package.Sha256)'`n" + $body
    # Alleen een Run Command die zelf mislukt, wordt opnieuw geprobeerd; een antwoord van het script (ook een weigering) is definitief.
    $run = $null
    for ($attempt = 1; $attempt -le $script:OverlayChunkRetries; $attempt++) {
        if ($attempt -gt 1) { & $Session.Sleep $script:OverlayRetryWaitSeconds }
        $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
            -ScriptText $text -Description 'overlay: de payload neerzetten'
        if ($run.Success) { break }
    }
    if (-not $run.Success) {
        $answer.Reason = 'run-command'
        $answer.Detail = "de Run Command mislukte: $($run.Detail) (na $($script:OverlayChunkRetries) pogingen)"
        return [pscustomobject]$answer
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $result = $null
    foreach ($line in @([string] $run.StdOut -split "`r?`n")) {
        $match = [regex]::Match($line, '^RISE-OVERLAY (\{.*\})\s*$')
        if ($match.Success) {
            try { $result = $match.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop } catch { $result = $null }
        }
        elseif ($line.StartsWith('OVERLAY ', [StringComparison]::Ordinal) -and $lines.Count -lt 40) {
            $lines.Add((ConvertTo-DiagnoseLine -Text $line))
        }
    }
    $answer.Lines = @($lines)
    if ($null -eq $result) {
        $answer.Reason = 'no-result-line'
        $answer.Detail = "geen geldige resultaatregel RISE-OVERLAY (uitvoer: $(Get-OutputShape -Text $run.StdOut))"
        return [pscustomobject]$answer
    }
    if (([string] (Get-OptionalProperty -InputObject $result -Name 'ok' -Default $false)) -ne 'True') {
        $answer.Reason = 'apply'
        $answer.Detail = "de VM zette niets neer ($(Get-OverlayRefusalText -Reason ([string] (Get-OptionalProperty -InputObject $result -Name 'reason' -Default 'onbekend'))))"
        return [pscustomobject]$answer
    }
    $answer.Ok = $true
    $answer.Files = [int] (Get-OptionalProperty -InputObject $result -Name 'files' -Default 0)
    $answer.Changed = [int] (Get-OptionalProperty -InputObject $result -Name 'changed' -Default 0)
    $answer.Bytes = [int] (Get-OptionalProperty -InputObject $result -Name 'bytes' -Default 0)
    return [pscustomobject]$answer
}
