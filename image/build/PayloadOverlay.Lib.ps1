Set-StrictMode -Version Latest

# De overlay van mode test: de payload uit de repository over het image heen zetten op de test-VM van de run, zodat een fout in de scripts van de eerste start, de probe
# of de aanvalstest in ongeveer 30 minuten blijkt in plaats van na een bouw van ruim 90 minuten. Alleen in mode test, alleen met postBuild.payloadOverlay in een eigen
# configuratie en alleen op de test-VM van de run (Assert-ExperimentTarget). Twee plekken: na een MISLUKTE eerste start voor de diagnose (experiment D, FirstBootDiagnose.Lib.ps1) en
# na een GESLAAGDE eerste start voor de rest van de test (Invoke-PayloadOverlayAfterFirstStart, onderaan dit bestand). Dit bewijst de scripts, NIET het image: de test van de
# versie telt nooit als geslaagd, ook niet als de overlay slaagt.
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
# De overlay na een GESLAAGDE eerste start (zie hieronder): de woorden die overal in de samenvatting staan, en hoeveel tijd de run minstens nog moet hebben om te beginnen (het
# neerzetten duurt ongeveer 3 minuten, daarna volgen de probe, een herstart, de controle van het image, de aanvalstest en de eindstand).
$script:OverlayAfterStartBanner = 'experiment: scripts uit de repository; dit bewijst de scripts, NIET het image; de test telt nooit als geslaagd'
$script:OverlayAfterStartMinimumMinutes = 15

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
        [string] $Data,

        # De map op de VM waar de stukken komen (standaard die van de overlay); de gehandhaafde variant (AppControlVariant.Lib.ps1) gebruikt een eigen map.
        [string] $Staging = '',

        [string] $Label = 'overlay'
    )

    $body = Get-RunCommandScriptText -Name $script:OverlayWriteScriptName
    $text = "`$RiseOverlayIndex = $Index`n`$RiseOverlayData = '$Data'`n"
    if ($Staging) {
        if ($Staging -notmatch '^[A-Za-z0-9:\\._ -]+$') { throw 'Ongeldige map voor de stukken op de VM.' }
        $text += "`$RiseOverlayStaging = '$Staging'`n"
    }
    $text += $body
    $detail = ''
    for ($attempt = 1; $attempt -le $script:OverlayChunkRetries; $attempt++) {
        if ($attempt -gt 1) {
            # Een Run Command die nog loopt, laat een volgende met een Conflict weigeren; even wachten helpt dan.
            & $Session.Sleep $script:OverlayRetryWaitSeconds
        }
        $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
            -ScriptText $text -Description "${Label}: stuk $Index naar de VM"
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

# --- De overlay na een geslaagde eerste start ---

# De eerste start van het image draaide met de scripts uit het image en is klaar. Dit experiment zet daarna de scripts van de payload uit de gecheckte commit over C:\RISE\probe.ps1 en
# C:\RISE\bin heen (hetzelfde pakket en dezelfde controle tegen het manifest als experiment D), voor de herstart, de probe, de aanvalstest en de eindstand: de rest van de test draait dan
# met de scripts uit de repository, en een fout in probe.ps1, acceptance.ps1 of hun modules blijkt in ongeveer 30 minuten in plaats van na een bouw van ruim 90 minuten. De firewall van de
# VM staat dan al dicht; het kost een paar Run Commands, die dan werken (dat bewijzen de Run Commands na de eerste start). Alleen de test-VM van de run (Assert-ExperimentTarget).
# Gooit nooit een fout: wat mislukt, staat in Outcome en Notes (applied, skipped-time, no-files, package-failed of overlay-failed). De eerste start zelf wordt niet aangeraakt: de
# pipeline leest zijn staat (first-boot.json) voor en na het neerzetten en meldt of die gelijk is. De test van de VM telt daarna nooit als geslaagd (Get-PayloadOverlayProblem).
function Invoke-PayloadOverlayAfterFirstStart {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        # {RepositoryRoot, Files (de records van het manifest) en CommitSha}; $null als de orchestrator niets meegaf.
        [AllowNull()]
        [object] $Overlay = $null
    )

    Assert-ExperimentTarget -Session $Session
    $clock = $Session.Clock
    $started = & $clock
    $notes = [System.Collections.Generic.List[string]]::new()
    $outcome = 'applied'
    $package = $null
    $sent = $null
    $uploadSeconds = $null
    $stateBefore = @()
    $stateAfter = @()
    $commit = ''
    $files = @()
    if ($null -ne $Overlay) {
        $commit = [string] (Get-OptionalProperty -InputObject $Overlay -Name 'CommitSha' -Default '')
        if ($commit -notmatch '^[0-9a-f]{40}$') {
            $commit = ''
        }
        $files = @(Get-OptionalProperty -InputObject $Overlay -Name 'Files' -Default @())
    }
    $left = Get-RunRemainingMinutes -Clock $clock
    if ($files.Count -eq 0) {
        $outcome = 'no-files'
        $notes.Add('de orchestrator gaf geen bestanden van het manifest mee')
    }
    elseif ($null -ne $left -and $left -lt $script:OverlayAfterStartMinimumMinutes) {
        $outcome = 'skipped-time'
        $notes.Add("de run heeft nog $([int] [math]::Floor([math]::Max(0, $left))) minuten en deze overlay heeft er minstens $($script:OverlayAfterStartMinimumMinutes) nodig voor het neerzetten en de rest van de test")
    }
    else {
        $stateBefore = @(Get-FirstBootStateLine -Session $Session)
        try {
            $package = New-PayloadOverlayPackage -RepositoryRoot ([string] $Overlay.RepositoryRoot) -File $files
        }
        catch {
            $outcome = 'package-failed'
            $notes.Add("het pakket met de scripts kon niet worden gemaakt: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)")
        }
        if ($null -ne $package) {
            $step = & $clock
            $sent = Send-PayloadOverlay -Session $Session -Package $package
            $uploadSeconds = [int] ((& $clock) - $step).TotalSeconds
            if ($sent.Ok) {
                $stateAfter = @(Get-FirstBootStateLine -Session $Session)
            }
            else {
                $outcome = 'overlay-failed'
                $notes.Add("de scripts zijn niet neergezet: $($sent.Detail)")
            }
        }
    }
    # Is de staat van de eerste start na het neerzetten gelijk aan die ervoor? $null als een van de twee niet te lezen was.
    $unchanged = $null
    if ($outcome -eq 'applied' -and (Test-FirstBootStateAppeared -Line $stateBefore) -and (Test-FirstBootStateAppeared -Line $stateAfter)) {
        $unchanged = ((@($stateBefore) -join "`n") -ceq (@($stateAfter) -join "`n"))
        if (-not $unchanged) {
            $notes.Add('de staat van de eerste start is na het neerzetten anders dan ervoor; het neerzetten raakt die staat niet en de taak is niet gestart')
        }
    }
    $packageInfo = $null
    if ($null -ne $package) {
        $packageInfo = [pscustomobject]@{ Files = @($package.Files).Count; Bytes = $package.TotalBytes; Chunks = @($package.Chunks).Count; Length = $package.Length }
    }
    return [pscustomobject]@{
        Phase = 'na-eerste-start'
        Outcome = $outcome
        Applied = ($outcome -eq 'applied')
        CommitSha = $commit
        Package = $packageInfo
        Sent = $sent
        UploadSeconds = $uploadSeconds
        Notes = @($notes)
        StateBefore = @(@($stateBefore) | Select-Object -First 1 | ForEach-Object { ConvertTo-DiagnoseLine -Text $_ })
        StateAfter = @(@($stateAfter) | Select-Object -First 1 | ForEach-Object { ConvertTo-DiagnoseLine -Text $_ })
        StateUnchanged = $unchanged
        Seconds = [int] ((& $clock) - $started).TotalSeconds
    }
}

# Heeft de overlay na een geslaagde eerste start de scripts op deze test-VM neergezet?
function Test-PayloadOverlayApplied {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Result
    )

    if ($null -eq $Result) {
        return $false
    }
    $overlay = Get-OptionalProperty -InputObject $Result -Name 'Overlay' -Default $null
    if ($null -eq $overlay) {
        return $false
    }
    return ((Get-OptionalProperty -InputObject $overlay -Name 'Applied' -Default $false) -eq $true)
}

# Wat de VM per bestand meldde (OVERLAY <pad> <nieuw|gewijzigd|ongewijzigd> <bytes> bytes sha256 <12 tekens>): de aantallen en de namen van de nieuwe bestanden, dat zijn de
# bestanden die alleen in de repository staan en door de overlay zijn aangemaakt.
function Get-OverlayStatusCount {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [string[]] $Line = @()
    )

    $new = [System.Collections.Generic.List[string]]::new()
    $modified = 0
    $unchanged = 0
    foreach ($text in @($Line)) {
        $match = [regex]::Match([string] $text, '^OVERLAY (?<path>[A-Za-z0-9._\\-]{1,120}) (?<status>nieuw|gewijzigd|ongewijzigd) ')
        if (-not $match.Success) {
            continue
        }
        switch ($match.Groups['status'].Value) {
            'nieuw' { $new.Add($match.Groups['path'].Value) }
            'gewijzigd' { $modified++ }
            default { $unchanged++ }
        }
    }
    return [pscustomobject]@{ New = $new.Count; Modified = $modified; Unchanged = $unchanged; NewNames = @($new) }
}

# De uitkomst van de overlay na een geslaagde eerste start in woorden, met wat dat voor de rest van de test betekent.
function Get-PayloadOverlayOutcomeText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Overlay
    )

    $commit = [string] (Get-OptionalProperty -InputObject $Overlay -Name 'CommitSha' -Default '')
    $from = if ($commit) { " van commit $($commit.Substring(0, 12))" } else { '' }
    $notRepository = 'de rest van de test is geen meting van de scripts uit de repository'
    switch ([string] $Overlay.Outcome) {
        'applied' { return "de scripts$from zijn na de geslaagde eerste start over het image gezet; wat daarna draaide (de probe en de aanvalstest), draaide met de scripts uit de repository" }
        'skipped-time' { return "NIET toegepast: te weinig tijd in de run; er is niets naar de VM gestuurd en $notRepository (die draaide met de scripts uit het image)" }
        'no-files' { return "NIET toegepast: de orchestrator gaf geen bestanden van het manifest mee; er is niets naar de VM gestuurd en $notRepository (die draaide met de scripts uit het image)" }
        'package-failed' { return "NIET toegepast: het pakket met de scripts kon niet worden gemaakt (zie de reden); er is niets naar de VM gestuurd en $notRepository (die draaide met de scripts uit het image)" }
        default { return "NIET toegepast, of niet vast te stellen: het neerzetten mislukte (zie de reden); $notRepository" }
    }
}

# De korte regel voor de test-VM in de sectie Tests na de build.
function Get-PayloadOverlayStatusText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Overlay
    )

    if (-not (Get-OptionalProperty -InputObject $Overlay -Name 'Applied' -Default $false)) {
        return (Get-PayloadOverlayOutcomeText -Overlay $Overlay)
    }
    $sent = Get-OptionalProperty -InputObject $Overlay -Name 'Sent' -Default $null
    $counts = if ($null -ne $sent) { "$($sent.Files) bestanden, $($sent.Changed) nieuw of gewijzigd" } else { 'aantal onbekend' }
    return "toegepast na de geslaagde eerste start ($counts), voor de herstart, de probe, de aanvalstest en de eindstand"
}

# Het oordeel over de test-VM: een test waarin de scripts uit de repository over het image zijn gezet (of dat probeerde), bewijst het image niet en telt nooit als geslaagd.
function Get-PayloadOverlayProblem {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Overlay
    )

    if ($null -eq $Overlay) {
        return ''
    }
    return "postBuild.payloadOverlay staat aan, dus de test telt niet mee: $($script:OverlayAfterStartBanner). Uitkomst van de overlay: $(Get-PayloadOverlayOutcomeText -Overlay $Overlay)."
}

# De regels van de sectie Overlay van de payload (experiment) voor een test-VM. Leeg als de overlay niet draaide (niet gevraagd).
function Get-PayloadOverlaySectionLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result
    )

    $overlay = Get-OptionalProperty -InputObject $Result -Name 'Overlay' -Default $null
    if ($null -eq $overlay) {
        return @()
    }
    $commit = [string] (Get-OptionalProperty -InputObject $overlay -Name 'CommitSha' -Default '')
    $commitText = if ($commit) { $commit.Substring(0, 12) } else { 'onbekend' }
    $package = Get-OptionalProperty -InputObject $overlay -Name 'Package' -Default $null
    $sent = Get-OptionalProperty -InputObject $overlay -Name 'Sent' -Default $null
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("#### Test-VM $($Result.Index) (gallery $($Result.Gallery), regio $($Result.Region))")
    $lines.Add('')
    $lines.Add("**$($script:OverlayAfterStartBanner).**")
    $lines.Add('')
    $lines.Add("- Uitkomst: $(Get-PayloadOverlayOutcomeText -Overlay $overlay).")
    $lines.Add("- Wat de pipeline deed: de eerste start van het image draaide met de scripts uit het image en was klaar toen de overlay begon. Daarna zette de pipeline de scripts van de payload uit commit $commitText (C:\RISE\probe.ps1 en C:\RISE\bin, ook bin\lib) met Run Command over het image heen (gzip en base64 in stukken van hoogstens $($script:OverlayChunkChars) tekens; de firewall van de VM staat dan al dicht, dus er wordt niets van het internet gehaald), voor de herstart, de probe, de aanvalstest en de eindstand.")
    foreach ($note in @(Get-OptionalProperty -InputObject $overlay -Name 'Notes' -Default @())) { $lines.Add("- Let op: $note") }
    if ($null -ne $package) {
        $lines.Add("- De scripts: $($package.Files) bestanden, $($package.Bytes) bytes, als gzip en base64 $($package.Length) tekens in $($package.Chunks) stukken.")
        $lines.Add('- Controle tegen het manifest: elk bestand is op de runner gecontroleerd tegen de SHA-256 van het manifest van deze commit (wijkt er een af, dan gaat er niets naar de VM) en op de VM per bestand en voor het geheel voordat er iets wordt neergezet.')
    }
    if ($null -ne $sent -and $sent.Ok) {
        $counts = Get-OverlayStatusCount -Line @($sent.Lines)
        $lines.Add("- Neergezet in $(Format-Minute -Seconds ([double] $overlay.UploadSeconds)) minuten: $($sent.Changed) van $($sent.Files) bestanden zijn nieuw of gewijzigd ($($counts.New) nieuw, $($counts.Modified) gewijzigd, $($counts.Unchanged) ongewijzigd), $($sent.Bytes) bytes in totaal.")
        if ($counts.New -gt 0) {
            $lines.Add("- Nieuw in het image (die bestanden staan alleen in de repository en zijn aangemaakt): $(@($counts.NewNames) -join ', ').")
        }
    }
    elseif ($null -ne $sent) {
        $lines.Add("- Neergezet: MISLUKT na $(Format-Minute -Seconds ([double] $overlay.UploadSeconds)) minuten.")
    }
    if ($overlay.Applied) {
        $stateText = switch ($overlay.StateUnchanged) {
            $true { "Gemeten: de staat van de eerste start (first-boot.json) was na het neerzetten gelijk aan die ervoor ($(if (@($overlay.StateBefore).Count -gt 0) { $overlay.StateBefore[0] } else { 'zonder regel' }))." }
            $false { "De staat van de eerste start (first-boot.json) is na het neerzetten ANDERS dan ervoor: voor $(if (@($overlay.StateBefore).Count -gt 0) { $overlay.StateBefore[0] } else { 'zonder regel' }); na $(if (@($overlay.StateAfter).Count -gt 0) { $overlay.StateAfter[0] } else { 'zonder regel' })." }
            default { 'NIET vast te stellen of de staat van de eerste start is veranderd: een van de twee metingen (voor of na het neerzetten) is niet gelukt.' }
        }
        $lines.Add("- De eerste start zelf is niet veranderd: hij draaide met de scripts uit het image en was klaar voordat de overlay begon; de overlay zet alleen C:\RISE\probe.ps1 en C:\RISE\bin neer en start geen taak. $stateText")
        $lines.Add('- Wat met de scripts uit de repository draaide: de probe (C:\RISE\probe.ps1 met bin\lib\RiseVm.psm1) en de aanvalstest (C:\RISE\bin\acceptance.ps1 met zijn modules). De controle van het image, het bewijs en de eindstand zijn scripts van de pipeline zelf en komen niet uit de payload.')
        $lines.Add('- Wat de overlay niet doet: ze verwijdert niets (een bestand dat alleen in het image staat, blijft staan) en raakt het beleid, de firewall, de taken en de staat in C:\RISE\state niet aan.')
    }
    if ($null -ne $sent -and @($sent.Lines).Count -gt 0) {
        $lines.Add('')
        foreach ($line in @(ConvertTo-DiagnoseBlockLine -Line @($sent.Lines))) { $lines.Add($line) }
    }
    $lines.Add('')
    $lines.Add("Duur van de overlay: $(Format-Minute -Seconds ([double] $overlay.Seconds)) minuten.")
    return @($lines)
}
