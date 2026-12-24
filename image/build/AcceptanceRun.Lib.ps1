Set-StrictMode -Version Latest

# De aanvalstest ophalen van de test-VM, volledig en gecontroleerd. Aanleiding: in de test van 24 december 2026 (run 51571818905) meldde de pipeline 'de uitvoer van de
# aanvalstest bevat geen JSON-document (uitvoer: 4096 tekens in 26 regel(s))'. Run Command geeft hoogstens de laatste 4096 tekens terug, maar dat was hier niet de oorzaak: de
# pipeline startte C:\RISE\bin\acceptance.ps1 zonder -Apply, en zonder -Apply toont dat script alleen zijn plan (tientallen regels tekst zonder een accolade) en voert het
# geen aanval uit. Het resultaat van de aanvalstest zelf (een JSON-document van minder dan 3500 bytes) paste dus wel. Er is nu:
#   1. de juiste aanroep: runcommand\Run-Acceptance.ps1 start acceptance.ps1 met -Apply en schrijft de uitvoer als een regel naar C:\RISE\state\pipeline-acceptance.txt;
#   2. de overdracht in stukken: het script geeft alleen een kopregel (lengte en SHA-256); de pipeline leest het bestand in stukken van hoogstens 3000 tekens
#      (runcommand\Read-AcceptanceChunk.ps1, een Run Command per stuk), voegt ze samen op volgorde van de offset en controleert elk stuk, de totale lengte en de controlesom.
#      Een stuk dat te kort is, een afgekapte uitvoer, een stuk dat niet binnenkomt of een controlesom die niet klopt, is een duidelijke fout en nooit 'geen JSON-document'.
# De uitvoer van de VM is vrije tekst van een VM in het subscription: ze komt niet in het log, alleen de omvang en tellingen.

$script:AcceptanceRunScriptName = 'Run-Acceptance.ps1'
$script:AcceptanceChunkScriptName = 'Read-AcceptanceChunk.ps1'
$script:AcceptanceResultPath = 'C:\RISE\state\pipeline-acceptance.txt'
# Run Command geeft hoogstens 4096 tekens terug; een stuk is dus hoogstens 3000 tekens (de regel eromheen is ongeveer 80 tekens).
$script:AcceptanceChunkChars = 3000
# Het resultaat van acceptance.ps1 is kleiner dan 3500 bytes (acceptance-result.schema.json); wat veel langer is, is geen resultaat.
$script:AcceptanceMaxChars = 20000
$script:AcceptanceChunkRetries = 3
$script:AcceptanceRetrySeconds = 5

# De kopregel van Run-Acceptance.ps1: RISE-ACCEPTANCE {...}. Geldig is een regel met een JSON-object; ok zegt of het script het resultaat schreef.
function ConvertFrom-AcceptanceRunOutput {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $document = $null
    foreach ($line in @([string] $Text -split "`r?`n")) {
        $match = [regex]::Match($line, '^RISE-ACCEPTANCE (\{.*\})\s*$')
        if ($match.Success) {
            try { $document = $match.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop } catch { $document = $null }
        }
    }
    $invalid = [pscustomobject]@{ Valid = $false; Ok = $false; Reason = ''; ExitCode = -1; Error = ''; Lines = 0; Length = 0; Sha256 = ''; Clipped = $false }
    if ($null -eq $document -or (Get-OptionalProperty -InputObject $document -Name 'action') -ne 'run') {
        return $invalid
    }
    $ok = (Get-OptionalProperty -InputObject $document -Name 'ok' -Default $false) -eq $true
    if (-not $ok) {
        $reason = [string] (Get-OptionalProperty -InputObject $document -Name 'reason' -Default '')
        return [pscustomobject]@{ Valid = $true; Ok = $false; Reason = $(if ($reason -match '^[a-z-]{1,32}$') { $reason } else { 'onbekend' }); ExitCode = -1; Error = ''; Lines = 0; Length = 0; Sha256 = ''; Clipped = $false }
    }
    $length = [int64] 0
    $lineCount = [int64] 0
    $exitCode = [int64] 0
    $sha = [string] (Get-OptionalProperty -InputObject $document -Name 'sha256' -Default '')
    if (-not [int64]::TryParse([string] (Get-OptionalProperty -InputObject $document -Name 'length' -Default ''), [ref] $length) -or $length -lt 0 -or
        -not [int64]::TryParse([string] (Get-OptionalProperty -InputObject $document -Name 'lines' -Default ''), [ref] $lineCount) -or $lineCount -lt 0 -or
        -not [int64]::TryParse([string] (Get-OptionalProperty -InputObject $document -Name 'exit' -Default ''), [ref] $exitCode) -or
        $sha -notmatch '^[0-9a-f]{64}$') {
        return $invalid
    }
    return [pscustomobject]@{
        Valid = $true
        Ok = $true
        Reason = ''
        ExitCode = [int] $exitCode
        Error = [string] (Get-OptionalProperty -InputObject $document -Name 'error' -Default '')
        Lines = [int] $lineCount
        Length = [int] [math]::Min($length, [int]::MaxValue)
        Sha256 = $sha
        Clipped = ((Get-OptionalProperty -InputObject $document -Name 'clipped' -Default $false) -eq $true)
    }
}

# Het antwoord van Read-AcceptanceChunk.ps1: een stuk (Kind chunk, met Offset, Length, Total en Data), of missing, unreadable, range, of none als er geen regel RISE-ACCEPTANCE-CHUNK
# in de uitvoer staat (bijvoorbeeld omdat Run Command de uitvoer afkapte).
function ConvertFrom-AcceptanceChunkOutput {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $result = [pscustomobject]@{ Kind = 'none'; Offset = -1; Length = -1; Total = -1; Data = '' }
    foreach ($line in @([string] $Text -split "`r?`n")) {
        $match = [regex]::Match($line, '^RISE-ACCEPTANCE-CHUNK offset=(?<o>\d{1,9}) length=(?<n>\d{1,9}) total=(?<t>\d{1,9}) data=\[(?<d>.*)\]\s*$')
        if ($match.Success) {
            $result = [pscustomobject]@{ Kind = 'chunk'; Offset = [int] $match.Groups['o'].Value; Length = [int] $match.Groups['n'].Value; Total = [int] $match.Groups['t'].Value; Data = $match.Groups['d'].Value }
            continue
        }
        $match = [regex]::Match($line, '^RISE-ACCEPTANCE-CHUNK (?<k>missing|unreadable)\s*$')
        if ($match.Success) {
            $result = [pscustomobject]@{ Kind = $match.Groups['k'].Value; Offset = -1; Length = -1; Total = -1; Data = '' }
            continue
        }
        $match = [regex]::Match($line, '^RISE-ACCEPTANCE-CHUNK range total=(?<t>\d{1,9})\s*$')
        if ($match.Success) {
            $result = [pscustomobject]@{ Kind = 'range'; Offset = -1; Length = -1; Total = [int] $match.Groups['t'].Value; Data = '' }
        }
    }
    return $result
}

function New-AcceptanceReceipt {
    [CmdletBinding()]
    param(
        [string] $Problem = '',

        [AllowNull()]
        [string] $Text = $null,

        [int] $Chunks = 0,

        [AllowNull()]
        [object] $Header = $null
    )

    return [pscustomobject]@{ Ok = ($Problem -eq ''); Problem = $Problem; Text = $Text; Chunks = $Chunks; Header = $Header }
}

# Een stuk van het resultaatbestand ophalen en controleren (met nieuwe pogingen). Geeft het stuk, of de reden waarom het niet lukte (Permanent: opnieuw proberen helpt niet).
function Read-AcceptanceChunk {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [int] $Index,

        [Parameter(Mandatory)]
        [int] $Count,

        [Parameter(Mandatory)]
        [object] $Header,

        [string] $Path = '',

        [string] $What = 'de aanvalstest'
    )

    $offset = $Index * $script:AcceptanceChunkChars
    $expected = [int] [math]::Min($script:AcceptanceChunkChars, $Header.Length - $offset)
    $detail = ''
    for ($attempt = 1; $attempt -le $script:AcceptanceChunkRetries; $attempt++) {
        $prefix = "`$RiseAcceptanceOffset = $offset`n`$RiseAcceptanceSize = $($script:AcceptanceChunkChars)`n"
        if ($Path) { $prefix = "`$RiseAcceptanceResult = '$Path'`n" + $prefix }
        $text = $prefix + (Get-RunCommandScriptText -Name $script:AcceptanceChunkScriptName)
        $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
            -ScriptText $text -Description "stuk $($Index + 1) van $Count van $What ophalen"
        if (-not $run.Success) {
            $detail = "Run Command gaf geen antwoord: $($run.Detail)"
        }
        else {
            $parsed = ConvertFrom-AcceptanceChunkOutput -Text $run.StdOut
            if ($parsed.Kind -eq 'chunk' -and $parsed.Offset -eq $offset -and $parsed.Length -eq $expected -and $parsed.Data.Length -eq $expected -and $parsed.Total -eq $Header.Length) {
                return [pscustomobject]@{ Ok = $true; Data = $parsed.Data; Detail = ''; Permanent = $false }
            }
            switch ($parsed.Kind) {
                'chunk' {
                    $detail = "het stuk klopt niet: verwacht $expected tekens vanaf teken $offset van $($Header.Length); de VM gaf $($parsed.Data.Length) tekens (gemeld: $($parsed.Length)) vanaf teken $($parsed.Offset) van $($parsed.Total)"
                    if ($parsed.Total -ne $Header.Length) {
                        return [pscustomobject]@{ Ok = $false; Data = ''; Detail = "het resultaatbestand op de VM veranderde tijdens het lezen: de lengte was $($Header.Length) tekens en is nu $($parsed.Total)"; Permanent = $true }
                    }
                }
                'missing' {
                    return [pscustomobject]@{ Ok = $false; Data = ''; Detail = "het resultaatbestand ontbreekt op de VM ($(if ($Path) { $Path } else { $script:AcceptanceResultPath })), terwijl het script het net schreef"; Permanent = $true }
                }
                'unreadable' { $detail = 'het resultaatbestand op de VM is niet te lezen' }
                'range' { $detail = "de VM meldt dat teken $offset buiten het bestand valt (lengte $($parsed.Total))" }
                default { $detail = "geen regel RISE-ACCEPTANCE-CHUNK in de uitvoer (uitvoer: $(Get-OutputShape -Text $run.StdOut); foutuitvoer: $(Get-OutputShape -Text $run.StdErr)); Run Command geeft hoogstens 4096 tekens terug en heeft de uitvoer misschien afgekapt" }
            }
        }
        if ($attempt -lt $script:AcceptanceChunkRetries) {
            & $Session.Sleep $script:AcceptanceRetrySeconds
        }
    }
    return [pscustomobject]@{ Ok = $false; Data = ''; Detail = $detail; Permanent = $false }
}

# Draait de aanvalstest op de test-VM (acceptance.ps1 -Apply, via Run-Acceptance.ps1) en haalt het resultaat in stukken op. Ok is alleen waar als alle stukken er zijn en de
# lengte en de SHA-256 kloppen met de kopregel van de VM; Text is dan de volledige uitvoer van acceptance.ps1 (op een regel). Anders staat in Problem wat er mis ging.
function Receive-VmAcceptanceResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
        -ScriptText (Get-RunCommandScriptText -Name $script:AcceptanceRunScriptName) -Description 'aanvalstest uitvoeren'
    if (-not $run.Success) {
        return New-AcceptanceReceipt -Problem "Run Command gaf geen antwoord: $($run.Detail)"
    }
    $header = ConvertFrom-AcceptanceRunOutput -Text $run.StdOut
    if (-not $header.Valid) {
        return New-AcceptanceReceipt -Problem "de VM gaf geen kopregel van de aanvalstest terug: Run-Acceptance.ps1 draaide niet of Run Command heeft de uitvoer afgekapt (uitvoer: $(Get-OutputShape -Text $run.StdOut); foutuitvoer: $(Get-OutputShape -Text $run.StdErr); de tekst zelf wordt niet getoond)"
    }
    if (-not $header.Ok) {
        $why = switch ($header.Reason) {
            'script-missing' { 'C:\RISE\bin\acceptance.ps1 ontbreekt op de VM' }
            'write-failed' { 'het resultaat kon niet naar C:\RISE\state worden geschreven' }
            'hash-failed' { 'de controlesom van het resultaat kon op de VM niet worden berekend (Get-FileHash en certutil.exe faalden)' }
            default { "reden: $($header.Reason)" }
        }
        return New-AcceptanceReceipt -Problem "de aanvalstest draaide niet op de VM: $why" -Header $header
    }
    if ($header.Clipped) {
        return New-AcceptanceReceipt -Problem "de uitvoer van acceptance.ps1 was zo lang dat de VM hem heeft afgekapt (afgesproken is een document van minder dan 3500 bytes): er is geen volledig resultaat" -Header $header
    }
    if ($header.Length -gt $script:AcceptanceMaxChars) {
        return New-AcceptanceReceipt -Problem "de uitvoer van acceptance.ps1 is $($header.Length) tekens lang; een resultaat is minder dan 3500 bytes en de pipeline leest hoogstens $($script:AcceptanceMaxChars) tekens: dit is geen resultaat" -Header $header
    }
    if ($header.Length -eq 0) {
        return New-AcceptanceReceipt -Text '' -Chunks 0 -Header $header
    }
    return (Receive-VmChunkedText -Session $Session -Header $header)
}

# Een tekstbestand op de VM in stukken van hoogstens 3000 tekens ophalen (Read-AcceptanceChunk.ps1, een Run Command per stuk) en controleren: elk stuk, de totale lengte en de SHA-256 uit de kopregel
# (Header.Length en Header.Sha256). Path is het bestand op de VM (leeg: het resultaatbestand van de aanvalstest) en What zegt waar het om gaat, voor de meldingen. Ok is alleen waar als alles klopt.
function Receive-VmChunkedText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Header,

        [string] $Path = '',

        [string] $What = 'de aanvalstest'
    )

    $header = $Header
    $count = [int] [math]::Ceiling($header.Length / [double] $script:AcceptanceChunkChars)
    $parts = [System.Collections.Generic.List[string]]::new()
    $received = 0
    for ($index = 0; $index -lt $count; $index++) {
        $chunk = Read-AcceptanceChunk -Session $Session -Index $index -Count $count -Header $header -Path $Path -What $What
        if (-not $chunk.Ok) {
            $tries = $(if ($chunk.Permanent) { '' } else { " na $($script:AcceptanceChunkRetries) pogingen" })
            return New-AcceptanceReceipt -Problem "het resultaat van $What is onvolledig binnengekomen: stuk $($index + 1) van $count ontbreekt$tries ($($chunk.Detail)); $received van $($header.Length) tekens zijn binnen" -Chunks $index -Header $header
        }
        $parts.Add($chunk.Data)
        $received += $chunk.Data.Length
    }
    $text = $parts -join ''
    if ($text.Length -ne $header.Length) {
        return New-AcceptanceReceipt -Problem "het resultaat van $What is afgekapt: $($text.Length) van $($header.Length) tekens" -Chunks $count -Header $header
    }
    if ((Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($text))) -ne $header.Sha256) {
        return New-AcceptanceReceipt -Problem "de controlesom van het resultaat van $What klopt niet: een stuk is onderweg veranderd of verloren gegaan" -Chunks $count -Header $header
    }
    return New-AcceptanceReceipt -Text $text -Chunks $count -Header $header
}
