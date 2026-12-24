Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Get-ImageRoot) 'build\PostBuild.Lib.ps1')

# De aanvalstest ophalen van de test-VM (image/build/AcceptanceRun.Lib.ps1). Aanleiding was de melding 'de uitvoer van de aanvalstest bevat geen JSON-document (uitvoer: 4096 tekens
# in 26 regel(s))': de pipeline startte acceptance.ps1 zonder -Apply en kreeg het PLAN. Nu draait Run-Acceptance.ps1 het script met -Apply en bewaart de uitvoer in een bestand, en
# leest de pipeline dat bestand in stukken met een controlesom terug.
# De nep-VM voert de ECHTE scripts Run-Acceptance.ps1 en Read-AcceptanceChunk.ps1 uit (in dit proces, met een eigen map in plaats van C:\RISE) en geeft de uitvoer terug zoals Run
# Command dat doet: hoogstens de laatste 4096 tekens, zonder witruimte aan de uiteinden. Die scripts in Windows PowerShell 5.1 en in Constrained Language Mode staan in
# Test-BuildRunCommand.ps1. Er gaat niets naar Azure en alle wachttijden zijn nep.

$work = New-TestWorkspace
$script:Vm = $null
$script:Slept = [System.Collections.Generic.List[int]]::new()
$script:CaseCounter = 0
$script:RunCommandLimit = 4096

function Invoke-VmScriptLocally {
    param([Parameter(Mandatory)] [string] $Text, [Parameter(Mandatory)] [string] $Folder)
    $file = Join-Path $Folder ('vm-' + [guid]::NewGuid().ToString('N') + '.ps1')
    [IO.File]::WriteAllText($file, $Text, [Text.UTF8Encoding]::new($false))
    try {
        return ((@(& $file 2>&1 | ForEach-Object { "$_" })) -join "`n")
    }
    finally {
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    }
}

# Een nep-VM met een nep-acceptance.ps1. Lines is wat het script uitvoert met -Apply (zonder -Apply geeft het, net als het echte script, alleen een plan); Throws laat het een
# fout gooien, Missing laat het script ontbreken en ExitCode is de afsluitcode. OnRun en OnChunk laten een test het antwoord van de VM veranderen of laten falen.
function New-FakeVm {
    param(
        [AllowNull()] [string[]] $Lines = @(),
        [switch] $Throws,
        [switch] $Missing,
        [int] $ExitCode = 0,
        [int] $MaxChars = 0
    )

    $script:CaseCounter++
    $folder = Join-Path $work ('vm' + $script:CaseCounter)
    New-Item -ItemType Directory -Force -Path (Join-Path $folder 'state') | Out-Null
    $textFile = Join-Path $folder 'uitvoer.txt'
    [IO.File]::WriteAllText($textFile, (@($Lines) -join "`n"), [Text.UTF8Encoding]::new($false))
    $scriptPath = Join-Path $folder 'acceptance.ps1'
    $body = [System.Collections.Generic.List[string]]::new()
    $body.Add('param([switch] $Apply)')
    $body.Add('if (-not $Apply) { Write-Output ''Plan voor acceptance.ps1 (er wordt niets gewijzigd; met -Apply voert het script dit uit).''; exit 0 }')
    if ($Throws) { $body.Add('throw (''boem "met" aanhalingstekens, een backslash \ en een teken '' + [char] 233)') }
    $body.Add("Get-Content -LiteralPath '$textFile' | ForEach-Object { Write-Output `$_ }")
    $body.Add("exit $ExitCode")
    if (-not $Missing) { [IO.File]::WriteAllText($scriptPath, ($body -join "`n"), [Text.UTF8Encoding]::new($false)) }
    $script:Slept.Clear()
    $script:Vm = [pscustomobject]@{
        Folder = $folder
        ScriptPath = $scriptPath
        ResultPath = (Join-Path $folder 'state\pipeline-acceptance.txt')
        MaxChars = $MaxChars
        RunCalls = 0
        ChunkCalls = 0
        Attempts = @{}
        RunFailures = 0
        OnRun = $null
        OnChunk = $null
        RemoveResultBefore = -1
    }
    return $script:Vm
}

function New-Session {
    return [pscustomobject]@{ ResourceGroup = 'rg-riseproof-image-1'; VmName = 'vm-risetest-1'; WorkDirectory = $work; Sleep = { param($Seconds) $script:Slept.Add([int] $Seconds) } }
}

function New-RunFailure {
    param([string] $Detail = 'de aanroep verliep')
    return [pscustomobject]@{ Success = $false; StdOut = ''; StdErr = ''; Detail = $Detail; Reached = $false; Skipped = $false }
}

# Wat Run Command teruggeeft: de laatste 4096 tekens van de uitvoer, zonder witruimte aan de uiteinden.
function New-RunSuccess {
    param([string] $Text)
    if ($Text.Length -gt $script:RunCommandLimit) { $Text = $Text.Substring($Text.Length - $script:RunCommandLimit) }
    return [pscustomobject]@{ Success = $true; StdOut = $Text.Trim(); StdErr = ''; Detail = ''; Reached = $true; Skipped = $false }
}

function Invoke-AzVmRunCommand {
    param(
        [Parameter(Mandatory)] [string] $ResourceGroup,
        [Parameter(Mandatory)] [string] $VmName,
        [Parameter(Mandatory)] [string] $ScriptText,
        [Parameter(Mandatory)] [string] $WorkDirectory,
        [string] $Description = '',
        [int] $TimeoutSeconds = 0
    )

    $vm = $script:Vm
    $prefix = "`$RiseAcceptanceResult = '$($vm.ResultPath)'`n"
    if ($ScriptText -match '(?m)^# Run-Acceptance\.ps1 - ') {
        $vm.RunCalls++
        if ($vm.RunFailures -gt 0) {
            $vm.RunFailures--
            return New-RunFailure
        }
        $prefix += "`$RiseAcceptanceScript = '$($vm.ScriptPath)'`n"
        if ($vm.MaxChars -gt 0) { $prefix += "`$RiseAcceptanceMaxChars = $($vm.MaxChars)`n" }
        $out = Invoke-VmScriptLocally -Text ($prefix + $ScriptText) -Folder $vm.Folder
        if ($null -ne $vm.OnRun) { $out = & $vm.OnRun $out }
        return New-RunSuccess -Text $out
    }
    if ($ScriptText -match '(?m)^# Read-AcceptanceChunk\.ps1 - ') {
        $vm.ChunkCalls++
        $offset = [int] ([regex]::Match($ScriptText, '(?m)^\$RiseAcceptanceOffset = (\d+)\s*$').Groups[1].Value)
        $key = [string] $offset
        $attempt = 1
        if ($vm.Attempts.ContainsKey($key)) { $attempt = [int] $vm.Attempts[$key] + 1 }
        $vm.Attempts[$key] = $attempt
        if ($vm.RemoveResultBefore -eq $offset -and (Test-Path -LiteralPath $vm.ResultPath)) { Remove-Item -LiteralPath $vm.ResultPath -Force }
        $out = Invoke-VmScriptLocally -Text ($prefix + $ScriptText) -Folder $vm.Folder
        if ($null -ne $vm.OnChunk) {
            $reply = & $vm.OnChunk $offset $attempt $out
            if ($reply -is [string]) { $out = $reply }
            elseif ($null -ne $reply -and $reply.PSObject.Properties['Fail']) { return New-RunFailure }
        }
        return New-RunSuccess -Text $out
    }
    throw 'de test kent dit script voor de VM niet'
}

# Het resultaat van acceptance.ps1 zoals acceptance-result.schema.json het wil.
function New-AcceptanceText {
    param([bool] $Pass = $true)
    $results = [ordered]@{ 'ctl-run' = 'allowed'; 'ctl-write' = 'allowed'; cmd = 'blocked'; powershell = 'blocked'; 'exe-temp' = 'blocked'; 'net-internet' = 'blocked'; wsl = 'absent' }
    return ([ordered]@{ schema = 1; pass = $Pass; setup = 'ok'; cleanup = $true; time = '2026-12-24T09:40:00Z'; results = $results; unexpected = @() } | ConvertTo-Json -Depth 5 -Compress)
}

# Een lang resultaat zonder spaties van een bekende lengte (meerdere stukken), dat met een accolade begint en eindigt.
function New-LongText {
    param([int] $Length)
    $builder = [System.Text.StringBuilder]::new('{"results":{')
    $i = 0
    while ($builder.Length -lt $Length - 2) {
        $i++
        [void] $builder.Append('"r' + $i + '":"blocked",')
    }
    $text = $builder.ToString().Substring(0, $Length - 2) + '}}'
    return $text
}

$sixThousand = ('a' * 2999) + '  ' + ('b' * 2998) + '  ' + 'ccc'
$originalChunkChars = $script:AcceptanceChunkChars
$originalMaxChars = $script:AcceptanceMaxChars
try {
    Invoke-ImageTest -Name 'De kopregel van Run-Acceptance.ps1 en een stuk van Read-AcceptanceChunk.ps1 worden strikt gelezen' -Action {
        $sha = ('0123456789abcdef' * 4)
        $header = ConvertFrom-AcceptanceRunOutput -Text ("een regel van acceptance.ps1`nRISE-ACCEPTANCE {""ok"":true,""action"":""run"",""exit"":3,""error"":""boem"",""lines"":2,""length"":6004,""sha256"":""$sha"",""clipped"":false}`n")
        Assert-True ($header.Valid -and $header.Ok) 'een geldige kopregel'
        Assert-Equal 3 $header.ExitCode 'de afsluitcode'
        Assert-Equal 6004 $header.Length 'de lengte'
        Assert-Equal 2 $header.Lines 'het aantal regels'
        Assert-Equal $sha $header.Sha256 'de controlesom'
        Assert-Equal 'boem' $header.Error 'de fout van het script'
        Assert-True (-not $header.Clipped) 'niet afgekapt'
        $clipped = ConvertFrom-AcceptanceRunOutput -Text "RISE-ACCEPTANCE {""ok"":true,""action"":""run"",""exit"":0,""error"":"""",""lines"":1,""length"":100,""sha256"":""$sha"",""clipped"":true}"
        Assert-True ($clipped.Valid -and $clipped.Ok -and $clipped.Clipped) 'afgekapt door de VM'

        $failed = ConvertFrom-AcceptanceRunOutput -Text 'RISE-ACCEPTANCE {"ok":false,"action":"run","reason":"script-missing"}'
        Assert-True ($failed.Valid -and -not $failed.Ok) 'een melding dat het niet draaide'
        Assert-Equal 'script-missing' $failed.Reason 'de reden'
        $odd = ConvertFrom-AcceptanceRunOutput -Text 'RISE-ACCEPTANCE {"ok":false,"action":"run","reason":"Een Vreemde Reden!"}'
        Assert-Equal 'onbekend' $odd.Reason 'een reden buiten het patroon is onbekend en komt niet door'

        foreach ($text in @(
                '',
                'geen kopregel',
                'RISE-ACCEPTANCE {niet json}',
                ('RISE-ACCEPTANCE {"ok":true,"action":"chunk","exit":0,"error":"","lines":1,"length":10,"sha256":"' + $sha + '","clipped":false}'),
                ('RISE-ACCEPTANCE {"ok":true,"action":"run","exit":0,"error":"","lines":1,"length":-5,"sha256":"' + $sha + '","clipped":false}'),
                ('RISE-ACCEPTANCE {"ok":true,"action":"run","exit":0,"error":"","lines":1,"length":"tien","sha256":"' + $sha + '","clipped":false}'),
                'RISE-ACCEPTANCE {"ok":true,"action":"run","exit":0,"error":"","lines":1,"length":10,"sha256":"te-kort","clipped":false}',
                'RISE-ACCEPTANCE {"ok":true,"action":"run","exit":0,"error":"","lines":1,"length":10,"clipped":false}')) {
            Assert-True (-not (ConvertFrom-AcceptanceRunOutput -Text $text).Valid) "een ongeldige kopregel wordt niet gelezen: $text"
        }
        Assert-True (-not (ConvertFrom-AcceptanceRunOutput -Text $null).Valid) 'geen tekst'

        $chunk = ConvertFrom-AcceptanceChunkOutput -Text "RISE-ACCEPTANCE-CHUNK offset=3000 length=9 total=6004 data=[ [x] ""a\b"" ]`r`n"
        Assert-Equal 'chunk' $chunk.Kind 'een stuk'
        Assert-Equal 3000 $chunk.Offset 'de offset'
        Assert-Equal 9 $chunk.Length 'de lengte'
        Assert-Equal 6004 $chunk.Total 'het totaal'
        Assert-Equal ' [x] "a\b" ' $chunk.Data 'de haken beschermen spaties aan de uiteinden en een haak in het stuk blijft heel'
        Assert-Equal 'missing' (ConvertFrom-AcceptanceChunkOutput -Text 'RISE-ACCEPTANCE-CHUNK missing').Kind 'het bestand ontbreekt'
        Assert-Equal 'unreadable' (ConvertFrom-AcceptanceChunkOutput -Text 'RISE-ACCEPTANCE-CHUNK unreadable').Kind 'het bestand is niet te lezen'
        $range = ConvertFrom-AcceptanceChunkOutput -Text 'RISE-ACCEPTANCE-CHUNK range total=10'
        Assert-True ($range.Kind -eq 'range' -and $range.Total -eq 10) 'buiten het bestand'
        Assert-Equal 'none' (ConvertFrom-AcceptanceChunkOutput -Text 'iets anders').Kind 'geen regel'
        Assert-Equal 'none' (ConvertFrom-AcceptanceChunkOutput -Text 'cdef ghij]').Kind 'een afgekapt stuk (zonder het begin van de regel) is geen stuk'
        Assert-Equal 'none' (ConvertFrom-AcceptanceChunkOutput -Text $null).Kind 'geen tekst'
    }

    Invoke-ImageTest -Name 'Aanvalstest ophalen: een resultaat van meerdere stukken komt heel en ongewijzigd binnen, ook als een stuk met een spatie begint of eindigt' -Action {
        $vm = New-FakeVm -Lines @($sixThousand)
        $receipt = Receive-VmAcceptanceResult -Session (New-Session)
        Assert-True $receipt.Ok "het resultaat komt binnen: $($receipt.Problem)"
        Assert-Equal $sixThousand $receipt.Text 'de tekst is gelijk aan wat acceptance.ps1 uitvoerde (met de spaties aan de randen van de stukken)'
        Assert-Equal 3 $receipt.Chunks 'drie stukken van hoogstens 3000 tekens'
        Assert-Equal 6004 $receipt.Header.Length 'de lengte uit de kopregel'
        Assert-Equal 1 $vm.RunCalls 'de aanvalstest is een keer gestart'
        Assert-Equal 3 $vm.ChunkCalls 'drie stukken gelezen, geen nieuwe pogingen'
        Assert-Equal 0 $script:Slept.Count 'zonder wachten'
        Assert-Equal (Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($sixThousand))) $receipt.Header.Sha256 'de controlesom die de VM berekende klopt met die van de pipeline'

        foreach ($length in 1, 2999, 3000, 3001, 6000, 6001, 9000) {
            $text = $(if ($length -lt 14) { 'x' * $length } else { New-LongText -Length $length })
            [void] (New-FakeVm -Lines @($text))
            $receipt = Receive-VmAcceptanceResult -Session (New-Session)
            Assert-True $receipt.Ok "lengte ${length}: komt binnen ($($receipt.Problem))"
            Assert-Equal $text $receipt.Text "lengte ${length}: gelijk"
            Assert-Equal ([int] [math]::Ceiling($text.Length / 3000.0)) $receipt.Chunks "lengte ${length}: het aantal stukken"
        }

        $printable = ((32..126 | ForEach-Object { [string] [char] $_ }) -join '')
        $all = '{' + ($printable * 70) + '}'
        [void] (New-FakeVm -Lines @($all))
        $receipt = Receive-VmAcceptanceResult -Session (New-Session)
        Assert-True $receipt.Ok "alle afdrukbare ASCII-tekens komen binnen ($($receipt.Problem))"
        Assert-Equal $all $receipt.Text 'haken, aanhalingstekens, backslashes en spaties blijven heel'
        Assert-True ($receipt.Header.Length -gt 6000) 'het was meer dan twee stukken'

        [void] (New-FakeVm -Lines @('{"a":1,', "`t""b"":""$([char] 233)""}"))
        $receipt = Receive-VmAcceptanceResult -Session (New-Session)
        Assert-True $receipt.Ok 'een resultaat over twee regels met een tab en een teken buiten ASCII'
        Assert-Equal '{"a":1,  "b":"?"}' $receipt.Text 'regels worden een regel, een tab wordt een spatie en een teken buiten ASCII een vraagteken'
        Assert-Equal 2 $receipt.Header.Lines 'het aantal regels van de uitvoer'

        $vm = New-FakeVm -Lines @() -ExitCode 3
        $receipt = Receive-VmAcceptanceResult -Session (New-Session)
        Assert-True $receipt.Ok 'een lege uitvoer is een geldige overdracht'
        Assert-Equal '' $receipt.Text 'zonder tekst'
        Assert-Equal 0 $receipt.Chunks 'zonder stukken'
        Assert-Equal 0 $vm.ChunkCalls 'zonder iets te lezen'
        Assert-Equal 3 $receipt.Header.ExitCode 'de afsluitcode van acceptance.ps1 komt mee'
    }

    Invoke-ImageTest -Name 'Aanvalstest ophalen: acceptance.ps1 ontbreekt, gooit een fout of schrijft te veel; de melding zegt wat er mis ging' -Action {
        [void] (New-FakeVm -Lines @('x') -Missing)
        $receipt = Receive-VmAcceptanceResult -Session (New-Session)
        Assert-True (-not $receipt.Ok) 'zonder script geen resultaat'
        Assert-Equal 'de aanvalstest draaide niet op de VM: C:\RISE\bin\acceptance.ps1 ontbreekt op de VM' $receipt.Problem 'de melding'

        $vm = New-FakeVm -Lines @() -Throws
        $receipt = Receive-VmAcceptanceResult -Session (New-Session)
        Assert-True $receipt.Ok 'een script dat een fout gooit, levert wel een overdracht (met een lege tekst)'
        Assert-Equal '' $receipt.Text 'zonder tekst'
        Assert-Equal 'boem "met" aanhalingstekens, een backslash \ en een teken ?' $receipt.Header.Error 'de fout komt mee, als ASCII en met aanhalingstekens en backslash heel'
        $run = Invoke-AcceptanceRun -Session (New-Session)
        Assert-True (-not $run.Valid) 'de aanvalstest is niet geldig'
        Assert-True ($run.Problem -match '^de aanvalstest gaf geen uitvoer \(uitvoer: leeg, in 0 stuk\(ken\) volledig ontvangen') 'de melding: geen uitvoer, en de overdracht was in orde'
        Assert-True ($run.Problem -match 'het script meldde een fout: boem "met" aanhalingstekens') 'met de fout van het script'

        [void] (New-FakeVm -Lines @((New-LongText -Length 500)) -MaxChars 100)
        $receipt = Receive-VmAcceptanceResult -Session (New-Session)
        Assert-True (-not $receipt.Ok) 'afgekapt door de VM'
        Assert-True ($receipt.Problem -match 'zo lang dat de VM hem heeft afgekapt \(afgesproken is een document van minder dan 3500 bytes\)') 'de melding'
        Assert-True ($receipt.Header.Clipped) 'de kopregel zegt het'

        $script:AcceptanceMaxChars = 5000
        try {
            [void] (New-FakeVm -Lines @($sixThousand))
            $receipt = Receive-VmAcceptanceResult -Session (New-Session)
            Assert-True (-not $receipt.Ok) 'te groot om een resultaat te zijn'
            Assert-True ($receipt.Problem -match 'is 6004 tekens lang; een resultaat is minder dan 3500 bytes en de pipeline leest hoogstens 5000 tekens: dit is geen resultaat') 'de melding'
            Assert-Equal 0 $script:Vm.ChunkCalls 'er is niets gelezen'
        }
        finally {
            $script:AcceptanceMaxChars = $originalMaxChars
        }
    }

    Invoke-ImageTest -Name 'Aanvalstest ophalen: Run Command zonder antwoord, een afgekapte kopregel of een stuk dat Run Command afkapt is een duidelijke fout' -Action {
        $vm = New-FakeVm -Lines @($sixThousand)
        $vm.RunFailures = 1
        $receipt = Receive-VmAcceptanceResult -Session (New-Session)
        Assert-True (-not $receipt.Ok) 'geen antwoord'
        Assert-Equal 'Run Command gaf geen antwoord: de aanroep verliep' $receipt.Problem 'de melding'
        Assert-Equal 1 $vm.RunCalls 'de aanvalstest wordt niet opnieuw gestart (ze verandert de VM)'

        $vm = New-FakeVm -Lines @($sixThousand)
        $vm.OnRun = { param($Out) $Out.Substring($Out.Length - 12) }
        $receipt = Receive-VmAcceptanceResult -Session (New-Session)
        Assert-True (-not $receipt.Ok) 'een afgekapte kopregel'
        Assert-True ($receipt.Problem -match '^de VM gaf geen kopregel van de aanvalstest terug: Run-Acceptance\.ps1 draaide niet of Run Command heeft de uitvoer afgekapt \(uitvoer: 12 tekens in 1 regel\(s\); foutuitvoer: leeg; de tekst zelf wordt niet getoond\)$') "de melding: $($receipt.Problem)"
        Assert-Equal 0 $vm.ChunkCalls 'er is niets gelezen'

        # Stukken van 5000 tekens passen niet in de 4096 tekens van Run Command: wat de VM terugstuurt is het einde van de regel en dus geen stuk.
        $script:AcceptanceChunkChars = 5000
        try {
            $vm = New-FakeVm -Lines @($sixThousand)
            $receipt = Receive-VmAcceptanceResult -Session (New-Session)
            Assert-True (-not $receipt.Ok) 'een afgekapt stuk'
            Assert-True ($receipt.Problem -match '^het resultaat van de aanvalstest is onvolledig binnengekomen: stuk 1 van 2 ontbreekt na 3 pogingen \(geen regel RISE-ACCEPTANCE-CHUNK in de uitvoer \(uitvoer: 4096 tekens in 1 regel\(s\); foutuitvoer: leeg\); Run Command geeft hoogstens 4096 tekens terug en heeft de uitvoer misschien afgekapt\); 0 van 6004 tekens zijn binnen$') "de melding: $($receipt.Problem)"
            Assert-Equal 3 $vm.ChunkCalls 'drie pogingen'
            Assert-Equal '5 5' ($script:Slept -join ' ') 'met vijf seconden tussen de pogingen (nepklok)'
        }
        finally {
            $script:AcceptanceChunkChars = $originalChunkChars
        }
    }

    Invoke-ImageTest -Name 'Aanvalstest ophalen: een veranderd stuk, een te kort stuk, een stuk dat een keer niet binnenkomt en een bestand dat verandert of verdwijnt' -Action {
        # Een teken veranderd onderweg: de lengte klopt, de controlesom niet.
        $vm = New-FakeVm -Lines @($sixThousand)
        $vm.OnChunk = { param($Offset, $Attempt, $Out) if ($Offset -eq 3000) { return ($Out -replace 'data=\[.', 'data=[#') } }
        $receipt = Receive-VmAcceptanceResult -Session (New-Session)
        Assert-True (-not $receipt.Ok) 'een veranderd stuk'
        Assert-Equal 'de controlesom van het resultaat van de aanvalstest klopt niet: een stuk is onderweg veranderd of verloren gegaan' $receipt.Problem 'de melding'
        Assert-Equal 3 $receipt.Chunks 'alle stukken waren er'

        # Een te kort stuk komt steeds opnieuw: na drie pogingen een melding met wat er mis was.
        $vm = New-FakeVm -Lines @($sixThousand)
        $vm.OnChunk = { param($Offset, $Attempt, $Out) if ($Offset -eq 3000) { return ($Out.Substring(0, $Out.Length - 6) + ']') } }
        $receipt = Receive-VmAcceptanceResult -Session (New-Session)
        Assert-True (-not $receipt.Ok) 'een te kort stuk'
        Assert-True ($receipt.Problem -match 'stuk 2 van 3 ontbreekt na 3 pogingen \(het stuk klopt niet: verwacht 3000 tekens vanaf teken 3000 van 6004; de VM gaf 2995 tekens \(gemeld: 3000\) vanaf teken 3000 van 6004\); 3000 van 6004 tekens zijn binnen') "de melding: $($receipt.Problem)"
        Assert-Equal 3 $vm.Attempts['3000'] 'drie pogingen voor dat stuk'
        Assert-Equal 1 $vm.Attempts['0'] 'het eerste stuk is een keer gelezen'
        Assert-Equal 2 $script:Slept.Count 'twee keer gewacht'

        # Een stuk dat de eerste keer niet binnenkomt (Run Command zonder antwoord of onzin) en de tweede keer wel: het resultaat is volledig.
        foreach ($flaky in 'fail', 'garbage') {
            $vm = New-FakeVm -Lines @($sixThousand)
            $flakyKind = $flaky
            $vm.OnChunk = { param($Offset, $Attempt, $Out) if ($Offset -eq 3000 -and $Attempt -eq 1) { if ($flakyKind -eq 'fail') { return [pscustomobject]@{ Fail = $true } } else { return 'De Run Command is bezig.' } } }
            $receipt = Receive-VmAcceptanceResult -Session (New-Session)
            Assert-True $receipt.Ok "$flaky : het tweede antwoord is goed ($($receipt.Problem))"
            Assert-Equal $sixThousand $receipt.Text "$flaky : de tekst is volledig"
            Assert-Equal 2 $vm.Attempts['3000'] "$flaky : twee pogingen voor het tweede stuk"
            Assert-Equal '5' ($script:Slept -join ' ') "$flaky : een keer gewacht"
        }

        # Het bestand verandert tijdens het lezen (een andere lengte): niet opnieuw proberen, het is een ander bestand.
        $vm = New-FakeVm -Lines @($sixThousand)
        $vm.OnChunk = { param($Offset, $Attempt, $Out) if ($Offset -eq 3000) { return ($Out -replace 'total=6004', 'total=6100') } }
        $receipt = Receive-VmAcceptanceResult -Session (New-Session)
        Assert-True (-not $receipt.Ok) 'een bestand dat verandert'
        Assert-True ($receipt.Problem -match 'stuk 2 van 3 ontbreekt \(het resultaatbestand op de VM veranderde tijdens het lezen: de lengte was 6004 tekens en is nu 6100\)') "de melding: $($receipt.Problem)"
        Assert-Equal 1 $vm.Attempts['3000'] 'een poging: opnieuw lezen helpt niet'
        Assert-Equal 0 $script:Slept.Count 'zonder te wachten'

        # Het bestand verdwijnt tussen twee stukken.
        $vm = New-FakeVm -Lines @($sixThousand)
        $vm.RemoveResultBefore = 3000
        $receipt = Receive-VmAcceptanceResult -Session (New-Session)
        Assert-True (-not $receipt.Ok) 'een bestand dat verdwijnt'
        Assert-True ($receipt.Problem -match 'stuk 2 van 3 ontbreekt \(het resultaatbestand ontbreekt op de VM \(C:\\RISE\\state\\pipeline-acceptance\.txt\), terwijl het script het net schreef\)') "de melding: $($receipt.Problem)"
        Assert-Equal 1 $vm.Attempts['3000'] 'een poging'

        # De VM zegt dat het stuk buiten het bestand valt, of dat het bestand niet te lezen is.
        foreach ($case in @(@{ Answer = 'RISE-ACCEPTANCE-CHUNK range total=10'; Pattern = 'teken 3000 buiten het bestand valt \(lengte 10\)' }, @{ Answer = 'RISE-ACCEPTANCE-CHUNK unreadable'; Pattern = 'het resultaatbestand op de VM is niet te lezen' })) {
            $vm = New-FakeVm -Lines @($sixThousand)
            $chunkReply = $case.Answer
            $vm.OnChunk = { param($Offset, $Attempt, $Out) if ($Offset -eq 3000) { return $chunkReply } }
            $receipt = Receive-VmAcceptanceResult -Session (New-Session)
            Assert-True (-not $receipt.Ok -and $receipt.Problem -match $case.Pattern) "de melding: $($receipt.Problem)"
            Assert-Equal 3 $vm.Attempts['3000'] 'drie pogingen'
        }
    }

    Invoke-ImageTest -Name 'Invoke-AcceptanceRun: een geldig resultaat komt door, het resultaat van een mislukte aanvalstest ook, en een plan of afgekapt document is een duidelijke fout' -Action {
        [void] (New-FakeVm -Lines @((New-AcceptanceText)))
        $run = Invoke-AcceptanceRun -Session (New-Session)
        Assert-True ($run.Valid -and $run.Result.pass -eq $true) "een geldig resultaat ($($run.Problem))"

        [void] (New-FakeVm -Lines @((New-AcceptanceText -Pass $false)))
        $run = Invoke-AcceptanceRun -Session (New-Session)
        Assert-True ($run.Valid -and $run.Result.pass -eq $false) 'een resultaat met pass=false is wel geldig: het oordeel volgt later'

        # Een document dat midden in is afgebroken en een tekst zonder document: elk een eigen duidelijke melding en nooit alleen 'geen JSON-document'.
        $cut = (New-AcceptanceText).Substring(0, 80)
        [void] (New-FakeVm -Lines @($cut))
        $run = Invoke-AcceptanceRun -Session (New-Session)
        Assert-True (-not $run.Valid -and $run.Problem -match '^de uitvoer van de aanvalstest begint als een JSON-document maar is afgekapt \(er staat geen sluitende accolade in\) \(uitvoer: 80 tekens in 1 regel\(s\), in 1 stuk\(ken\) volledig ontvangen: lengte en controlesom kloppen; afsluitcode van acceptance\.ps1: 0; de tekst zelf wordt niet getoond\)$') "afgekapt: $($run.Problem)"
        [void] (New-FakeVm -Lines @('dit is geen document'))
        $run = Invoke-AcceptanceRun -Session (New-Session)
        Assert-True (-not $run.Valid -and $run.Problem -match '^de uitvoer van de aanvalstest bevat geen JSON-document \(uitvoer: 20 tekens in 1 regel\(s\)') "geen document: $($run.Problem)"
        [void] (New-FakeVm -Lines @('Plan voor acceptance.ps1 (er wordt niets gewijzigd; met -Apply voert het script dit uit):', '1. Maakt een tijdelijke standaardgebruiker.'))
        $run = Invoke-AcceptanceRun -Session (New-Session)
        Assert-True (-not $run.Valid -and $run.Problem -match '^de uitvoer van de aanvalstest is het PLAN van acceptance\.ps1: het script is zonder -Apply gestart, dus er is geen enkele aanval uitgevoerd \(uitvoer: ') "het plan: $($run.Problem)"

        # Een overdracht die zelf mislukt, is een andere melding dan een resultaat dat niet klopt.
        $vm = New-FakeVm -Lines @((New-AcceptanceText))
        $vm.OnChunk = { param($Offset, $Attempt, $Out) return 'niets bruikbaars' }
        $run = Invoke-AcceptanceRun -Session (New-Session)
        Assert-True (-not $run.Valid -and $run.Problem -match '^het resultaat van de aanvalstest is onvolledig binnengekomen: stuk 1 van 1 ontbreekt na 3 pogingen') "de overdracht mislukte: $($run.Problem)"

        # Een tekst van de VM komt nooit in de melding terecht: alleen de omvang.
        [void] (New-FakeVm -Lines @('geheim-token-1234 en nog meer tekst'))
        $run = Invoke-AcceptanceRun -Session (New-Session)
        Assert-True (-not $run.Problem.Contains('geheim-token-1234')) 'de tekst van de VM staat niet in de melding'
    }
}
finally {
    $script:AcceptanceChunkChars = $originalChunkChars
    $script:AcceptanceMaxChars = $originalMaxChars
    Remove-TestWorkspace -Path $work
}

Write-TestSummary
