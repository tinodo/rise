Set-StrictMode -Version Latest

# De METING van de schrijfrechten op de platformpaden van de toegestane lijst, als meting van de auditronde (runcommand\Run-PlatformAclMeasurement.ps1 van de eigenaar van de payload; Run Command als SYSTEM, alleen lezen).
# Aanleiding: de toegestane lijst v2 (#131) dekt de ongetekende onderdelen van de Azure-agent en de Entra-extensie met pad-regels (platform-signers.json, veld paths). Een pad-regel is alleen veilig, en App Control
# past haar bij het draaien alleen toe, als alleen beheerders op dat pad kunnen schrijven [BRON, Learn: Select the types of rules to create, 'More information about filepath rules']. Het script controleert dat met
# Test-RisePlatformPaths uit RiseVm.psm1 van het image (dezelfde controle als Build-Policy.ps1, stap 4b) en leest de rechten van de mappen WindowsAzure\GuestAgent_* (hebben ze bij elke versie dezelfde rechten?).
# Wat de pipeline doet: (a) de patronen uit platform-signers.json van de commit halen (de velden paths; $RisePlatformPatterns); (b) Run Command met het script en dat voorvoegsel (een poging: de meting is alleen lezen,
# maar de duur van de boom is niet gemeten); (c) de kopregel RISE-PLATFORMACL {json} lezen (tellingen en een reden als het script niet draaide; Run Command geeft hoogstens 4096 tekens terug); (d) het resultaatbestand
# C:\RISE\state\pipeline-platform-acl.txt in stukken van 3000 tekens ophalen en op lengte en SHA-256 controleren (Receive-VmChunkedText in AcceptanceRun.Lib.ps1, zoals bij de meting van AppIDSvc).
# Het script laadt C:\RISE\bin\lib\RiseVm.psm1 van het IMAGE. Een image van voor #122 heeft Test-RisePlatformPaths niet: dan is de uitkomst module-missing of function-missing, NIET gemeten, en geen fout. Wie de meting op
# zo'n versie wil, gebruikt de overlay van de payload (postBuild.payloadOverlay, een eigen configuratie): die zet RiseVm.psm1 van de gecheckte commit op de VM.
# NIET gemeten: het script op een echte VM (het draaide alleen met nepbronnen), de duur, en of App Control de mappen boven een pad-regel meeneemt in zijn controle (Learn zegt het niet: het script neemt het strengste).

$script:PlatformAclScriptName = 'Run-PlatformAclMeasurement.ps1'
$script:PlatformAclResultPath = 'C:\RISE\state\pipeline-platform-acl.txt'
$script:PlatformAclSignersFile = 'image\policy\appcontrol\platform-signers.json'
# De harde limiet van de Run Command: de boom onder WindowsAzure en Packages\Plugins is klein (honderden bestanden), maar de duur is niet gemeten.
$script:PlatformAclTimeoutSeconds = 600
# De stap begint alleen met zoveel minuten over in de teststap: de Run Command en de stukken van het bestand.
$script:PlatformAclMinimumMinutes = 15
$script:PlatformAclMaxChars = 20000
$script:PlatformAclLineLength = 400
$script:PlatformAclMaxPatterns = 10
$script:PlatformAclMaxViolationLines = 12

# De patronen voor het script: de velden paths van alle onderdelen in platform-signers.json van de commit (zonder dubbelen, in de volgorde van het bestand). Een patroon met een teken buiten letters, cijfers en
# %_.\*?()- wordt geweigerd (het gaat als tekst in een Run Command-script). Geeft Ok, Patterns en Problem. Geen patronen is geen fout: dan is er niets te meten.
function Get-PlatformAclPatterns {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RepositoryRoot
    )

    $file = Join-Path $RepositoryRoot $script:PlatformAclSignersFile
    $result = [pscustomobject]@{ Ok = $false; Patterns = @(); Problem = '' }
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
        $result.Problem = 'platform-signers.json van de commit ontbreekt'
        return $result
    }
    try {
        $document = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        $result.Problem = 'platform-signers.json van de commit is geen geldige JSON'
        return $result
    }
    $patterns = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in @(Get-OptionalProperty -InputObject $document -Name 'entries' -Default @())) {
        foreach ($path in @(Get-OptionalProperty -InputObject $entry -Name 'paths' -Default @())) {
            $text = [string] $path
            if ($text -notmatch '^[A-Za-z0-9%_.\\*?()-]{1,200}$') {
                $result.Problem = 'een patroon in platform-signers.json heeft een teken dat niet als tekst naar de VM mag'
                return $result
            }
            if (-not $patterns.Contains($text)) { $patterns.Add($text) }
        }
    }
    if ($patterns.Count -gt $script:PlatformAclMaxPatterns) {
        $result.Problem = "platform-signers.json heeft $($patterns.Count) patronen; de meting leest er hoogstens $($script:PlatformAclMaxPatterns)"
        return $result
    }
    $result.Ok = $true
    $result.Patterns = @($patterns)
    return $result
}

# De kopregel van Run-PlatformAclMeasurement.ps1: RISE-PLATFORMACL {...}. Valid: er is een regel met een JSON-object en action platform-acl. Ok: het script draaide en schreef het resultaat (zo niet, dan staat de
# reden in Reason, een van patterns-invalid, language-mode, module-missing, module-not-loaded, function-missing, check-failed, write-failed of hash-failed, en de tekst in Detail). Facts heeft de tellingen van de
# meting (patterns, folders, files, violations, warnings, complete, agentFolders, agentSameAcl), schoongemaakt.
function ConvertFrom-PlatformAclOutput {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $document = $null
    foreach ($line in @([string] $Text -split "`r?`n")) {
        $match = [regex]::Match($line, '^RISE-PLATFORMACL (\{.*\})\s*$')
        if ($match.Success) {
            try { $document = $match.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop } catch { $document = $null }
        }
    }
    $blank = [ordered]@{ Valid = $false; Ok = $false; Reason = ''; Detail = ''; Facts = $null; Lines = 0; Length = 0; Sha256 = ''; Clipped = $false }
    if ($null -eq $document -or (Get-OptionalProperty -InputObject $document -Name 'action') -ne 'platform-acl') { return [pscustomobject] $blank }
    if ((Get-OptionalProperty -InputObject $document -Name 'ok' -Default $false) -ne $true) {
        $reason = [string] (Get-OptionalProperty -InputObject $document -Name 'reason' -Default '')
        $blank.Valid = $true
        $blank.Reason = $(if ($reason -match '^[a-z-]{1,32}$') { $reason } else { 'onbekend' })
        $blank.Detail = (ConvertTo-DiagnoseLine -Text ([string] (Get-OptionalProperty -InputObject $document -Name 'detail' -Default '')) -MaxLength 200)
        return [pscustomobject] $blank
    }
    $length = [int64] 0
    $lineCount = [int64] 0
    $sha = [string] (Get-OptionalProperty -InputObject $document -Name 'sha256' -Default '')
    if (-not [int64]::TryParse([string] (Get-OptionalProperty -InputObject $document -Name 'length' -Default ''), [ref] $length) -or $length -lt 0 -or
        -not [int64]::TryParse([string] (Get-OptionalProperty -InputObject $document -Name 'lines' -Default ''), [ref] $lineCount) -or $lineCount -lt 0 -or
        $sha -notmatch '^[0-9a-f]{64}$') {
        return [pscustomobject] $blank
    }
    $facts = [ordered]@{}
    foreach ($property in @($document.PSObject.Properties)) {
        $key = [string] $property.Name
        if ($key -in 'ok', 'action', 'sha256', 'lines', 'length', 'clipped', 'reason', 'detail') { continue }
        if ($key -notmatch '^[A-Za-z][A-Za-z0-9]{0,40}$') { continue }
        $value = $property.Value
        if ($value -is [bool]) { $facts[$key] = $value }
        elseif ($value -is [int] -or $value -is [long]) { $facts[$key] = [int64] $value }
        elseif ($value -is [string]) { $facts[$key] = (ConvertTo-DiagnoseLine -Text $value -MaxLength 40) }
    }
    $blank.Valid = $true
    $blank.Ok = $true
    $blank.Facts = [pscustomobject] $facts
    $blank.Lines = [int] [math]::Min($lineCount, [int]::MaxValue)
    $blank.Length = [int] [math]::Min($length, [int]::MaxValue)
    $blank.Sha256 = $sha
    $blank.Clipped = ((Get-OptionalProperty -InputObject $document -Name 'clipped' -Default $false) -eq $true)
    return [pscustomobject] $blank
}

# De tekst van het resultaatbestand: regels met ~NL~ ertussen in de vormen INFO, PAD <patroon> mappen=N bestanden=N koppelingen=N schrijfrechten=N volledig=ja|nee, SCHRIJFRECHT <id> <tekst>, WAARSCHUWING <id> <tekst>,
# AGENT <map> aangemaakt=... eigenaar=... regels=... sddl=..., AGENT-VERGELIJKING en EINDE. Geeft alle regels (gemaskeerd, ASCII, ingekort) en per soort de regels; Paths zijn de PAD-regels als rijen. Een regel die
# geen van die vormen heeft, staat in Other.
function ConvertFrom-PlatformAclText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $all = [System.Collections.Generic.List[string]]::new()
    $paths = [System.Collections.Generic.List[object]]::new()
    $violations = [System.Collections.Generic.List[string]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()
    $agents = [System.Collections.Generic.List[string]]::new()
    $compare = ''
    $info = ''
    $end = ''
    $other = [System.Collections.Generic.List[string]]::new()
    foreach ($raw in @(([string] $Text -split [regex]::Escape('~NL~')) | Where-Object { $_.Trim() })) {
        $line = ConvertTo-DiagnoseLine -Text $raw -MaxLength $script:PlatformAclLineLength
        $all.Add($line)
        $match = [regex]::Match($line, '^PAD (?<p>\S+) mappen=(?<f>[0-9]+) bestanden=(?<b>[0-9]+) koppelingen=(?<k>[0-9]+) schrijfrechten=(?<s>[0-9]+) volledig=(?<c>ja|nee)$')
        if ($match.Success) {
            $paths.Add([pscustomobject]@{ Pattern = $match.Groups['p'].Value; Folders = [int] $match.Groups['f'].Value; Files = [int] $match.Groups['b'].Value; Links = [int] $match.Groups['k'].Value; Violations = [int] $match.Groups['s'].Value; Complete = ($match.Groups['c'].Value -eq 'ja') })
        }
        elseif ($line.StartsWith('SCHRIJFRECHT ', [StringComparison]::Ordinal)) { $violations.Add($line.Substring(13)) }
        elseif ($line.StartsWith('WAARSCHUWING ', [StringComparison]::Ordinal)) { $warnings.Add($line.Substring(13)) }
        elseif ($line.StartsWith('AGENT-VERGELIJKING', [StringComparison]::Ordinal)) { $compare = $line.Substring(18).Trim() }
        elseif ($line.StartsWith('AGENT ', [StringComparison]::Ordinal)) { $agents.Add($line.Substring(6)) }
        elseif ($line.StartsWith('INFO ', [StringComparison]::Ordinal)) { $info = $line.Substring(5) }
        elseif ($line.StartsWith('EINDE ', [StringComparison]::Ordinal)) { $end = $line.Substring(6) }
        else { $other.Add($line) }
    }
    return [pscustomobject]@{ All = @($all); Paths = @($paths); Violations = @($violations); Warnings = @($warnings); Agents = @($agents); Compare = $compare; Info = $info; End = $end; Other = @($other) }
}

# De meting draaien en het resultaat ophalen. Geeft altijd een object: Attempted (de meting is geprobeerd), Ok (het script draaide en zijn kopregel klopt; Detail zegt waarom niet), Reason (de reden van het script als
# het niet draaide), Data (de feiten van de kopregel), Measurement (het gelezen resultaatbestand), FileProblem (waarom het bestand NIET volledig is opgehaald) en Skipped (te weinig tijd, of de bewaker van de VM
# gaf op: dan is er niets (verder) aangeroepen). Patterns zijn de patronen die naar de VM gingen. Gooit niet.
function Invoke-PlatformAclMeasurement {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [string] $RepositoryRoot
    )

    $state = [pscustomobject]@{
        Attempted = $false; Ok = $false; Skipped = $false; Reason = ''; Detail = ''; Patterns = @(); Data = $null; Measurement = $null; Chunks = 0; FileProblem = ''
        StartedUtc = $null; FinishedUtc = $null; Seconds = 0
    }
    try {
        $state.StartedUtc = & $Session.Clock
        $patterns = Get-PlatformAclPatterns -RepositoryRoot $RepositoryRoot
        if (-not $patterns.Ok) {
            $state.Detail = "de patronen voor de meting zijn niet te maken: $($patterns.Problem)"
            return $state
        }
        $state.Patterns = @($patterns.Patterns)
        if ($patterns.Patterns.Count -eq 0) {
            $state.Reason = 'no-patterns'
            $state.Detail = 'platform-signers.json van de commit heeft geen pad-regels (geen veld paths): er is niets te meten'
            return $state
        }
        $remaining = Get-RunRemainingMinutes -Clock $Session.Clock
        if ($null -ne $remaining -and $remaining -lt $script:PlatformAclMinimumMinutes) {
            $state.Skipped = $true
            $state.Detail = "er zijn nog maar $([int] [math]::Floor([math]::Max(0, $remaining))) minuten over in deze stap en de meting begint pas bij minstens $($script:PlatformAclMinimumMinutes)"
            return $state
        }
        $state.Attempted = $true
        $list = (@($patterns.Patterns | ForEach-Object { "'$_'" })) -join ', '
        $text = "`$RisePlatformPatterns = @($list)`n" + (Get-LayersScriptText -Name $script:PlatformAclScriptName)
        $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
            -ScriptText $text -Description 'meting van de schrijfrechten op de platformpaden' -TimeoutSeconds $script:PlatformAclTimeoutSeconds
        if (-not $run.Success) {
            $state.Skipped = [bool] (Get-OptionalProperty -InputObject $run -Name 'Skipped' -Default $false)
            $state.Detail = "de Run Command mislukte: $($run.Detail)"
            return $state
        }
        $head = ConvertFrom-PlatformAclOutput -Text $run.StdOut
        if (-not $head.Valid) {
            $state.Detail = "de VM gaf geen kopregel van de meting terug: Run-PlatformAclMeasurement.ps1 draaide niet of Run Command heeft de uitvoer afgekapt (uitvoer: $(Get-OutputShape -Text $run.StdOut); de tekst zelf wordt niet getoond)"
            return $state
        }
        if (-not $head.Ok) {
            $state.Reason = $head.Reason
            $why = switch ($head.Reason) {
                'patterns-invalid' { 'de patronen die de pipeline gaf, zijn voor het script ongeldig (te veel, of buiten WindowsAzure en Packages\Plugins)' }
                'language-mode' { 'de sessie draait niet in FullLanguage (RiseVm.psm1 en de ACL-lezers hebben dat nodig; onder gehandhaafde applicatiecontrole draait een script in Constrained Language Mode)' }
                'module-missing' { 'C:\RISE\bin\lib\RiseVm.psm1 ontbreekt op de VM (een image van voor de controle van de platformpaden, #122: gebruik de overlay van de payload)' }
                'module-not-loaded' { 'RiseVm.psm1 laadde niet' }
                'function-missing' { 'RiseVm.psm1 van het image heeft Test-RisePlatformPaths niet (een image van voor #122: gebruik de overlay van de payload)' }
                'check-failed' { 'Test-RisePlatformPaths faalde' }
                'write-failed' { 'het resultaat kon niet naar C:\RISE\state worden geschreven' }
                'hash-failed' { 'de controlesom van het resultaat kon op de VM niet worden berekend' }
                default { "reden: $($head.Reason)" }
            }
            $state.Detail = "de meting draaide niet op de VM: $why$(if ($head.Detail -and $why.IndexOf($head.Detail, [StringComparison]::OrdinalIgnoreCase) -lt 0) { " ($($head.Detail))" } else { '' })"
            return $state
        }
        $state.Ok = $true
        $state.Data = $head.Facts
        if ($head.Clipped) { $state.FileProblem = 'het resultaat op de VM was langer dan het maximum van het script: het bestand is afgekapt' }
        elseif ($head.Length -gt $script:PlatformAclMaxChars) { $state.FileProblem = "het resultaatbestand is $($head.Length) tekens lang; de pipeline leest hoogstens $($script:PlatformAclMaxChars)" }
        else {
            $receipt = $(if ($head.Length -eq 0) { New-AcceptanceReceipt -Text '' -Chunks 0 -Header $head } else { Receive-VmChunkedText -Session $Session -Header $head -Path $script:PlatformAclResultPath -What 'de meting van de platformpaden' })
            $state.Chunks = [int] $receipt.Chunks
            if (-not $receipt.Ok) { $state.FileProblem = [string] $receipt.Problem }
            else { $state.Measurement = ConvertFrom-PlatformAclText -Text ([string] $receipt.Text) }
        }
    }
    catch {
        $state.Ok = $false
        $state.Detail = "de meting brak af: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)"
    }
    finally {
        if ($null -eq $state.FinishedUtc) { $state.FinishedUtc = & $Session.Clock }
        if ($state.StartedUtc -is [datetime] -and $state.FinishedUtc -is [datetime]) { $state.Seconds = [int] ($state.FinishedUtc - $state.StartedUtc).TotalSeconds }
    }
    return $state
}

# Een veld van de kopregel, of $null als het script het niet meldde.
function Get-PlatformAclFact {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $State,

        [Parameter(Mandatory)]
        [string] $Name
    )

    if ($null -eq $State -or $null -eq $State.Data) { return $null }
    return (Get-OptionalProperty -InputObject $State.Data -Name $Name -Default $null)
}

# De uitkomst in een zin. Alleen waar de VM het zei: geen schrijfrechten is alleen een uitkomst als de meting volledig was.
function Get-PlatformAclOutcomeText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $State
    )

    if ($null -eq $State) { return 'NIET gemeten: de meting is niet gedraaid (alleen in de auditronde: in een gehandhaafde bouw heeft het script FullLanguage nodig, en de tekst van een Run Command draait daar in Constrained Language Mode; de gebeurtenissen 3077 met UserWriteable in de tabel hierboven zijn daar het bewijs voor de pad-regels).' }
    if (-not $State.Attempted -and $State.Detail) { return "NIET gemeten: $($State.Detail)." }
    if (-not $State.Ok) { return "NIET gemeten: $($State.Detail)." }
    $violations = Get-PlatformAclFact -State $State -Name 'violations'
    $complete = Get-PlatformAclFact -State $State -Name 'complete'
    $folders = Get-PlatformAclFact -State $State -Name 'folders'
    $files = Get-PlatformAclFact -State $State -Name 'files'
    if ($null -eq $violations) { return 'NIET gemeten: de kopregel van de meting heeft het aantal schrijfrechten niet.' }
    if ([int64] $violations -gt 0) {
        return "**$violations schrijfrecht(en) voor niet-beheerders** op $folders mappen en $files bestanden die een pad-regel dekt: een pad-regel geldt dan gehandhaafd niet voor die plek (App Control past een pad-regel alleen toe als alleen beheerders er kunnen schrijven; Learn, 'More information about filepath rules')."
    }
    if ($complete -eq $true) { return "geen schrijfrechten voor niet-beheerders op $folders mappen en $files bestanden die een pad-regel dekt." }
    return "geen schrijfrechten gevonden op $folders mappen en $files bestanden, maar de meting was NIET volledig (een deel van de boom is niet gelezen): dat is geen bewijs dat er geen zijn."
}

# De waarschuwingen: een schrijfrecht of een meting die niet draaide om een andere reden dan een image van voor #122 (dat is een uitkomst, geen waarschuwing). De test mislukt er nooit door.
function Get-PlatformAclWarning {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $State
    )

    if ($null -eq $State) { return @() }
    if (-not $State.Ok) {
        if ($State.Reason -in 'module-missing', 'function-missing', 'no-patterns') { return @() }
        if (-not $State.Attempted -and -not $State.Skipped) { return @("De ACL-meting van de platformpaden draaide niet: $($State.Detail).") }
        return @("De ACL-meting van de platformpaden is niet gelukt: $($State.Detail). De test mislukt er niet door.")
    }
    $violations = Get-PlatformAclFact -State $State -Name 'violations'
    if ($null -ne $violations -and [int64] $violations -gt 0) {
        return @("De ACL-meting vond $violations schrijfrecht(en) voor niet-beheerders op een pad dat een pad-regel van de toegestane lijst dekt: de pad-regel geldt dan gehandhaafd niet voor die plek. Zie de sectie 'Platformonderdelen onder de toegestane lijst'.")
    }
    if ($State.FileProblem) { return @("Het resultaatbestand van de ACL-meting is niet volledig opgehaald: $($State.FileProblem).") }
    return @()
}

# De regels van de ACL-meting voor een test-VM (zonder kop): de uitkomst, de tabel per patroon, de schrijfrechten en waarschuwingen in een codeblok, de agentmappen en wat NIET gemeten is.
function Get-PlatformAclSectionLine {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $State
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("- Uitkomst: $(Get-PlatformAclOutcomeText -State $State)")
    if ($null -eq $State -or -not $State.Ok) {
        if ($null -ne $State -and @($State.Patterns).Count -gt 0) {
            $patternNames = @($State.Patterns | ForEach-Object { '`' + $_ + '`' })
            $lines.Add('- Patronen die naar de VM gingen (de velden paths van platform-signers.json): ' + ($patternNames -join ', ') + '.')
        }
        return @($lines)
    }
    $lines.Add("- Het script (runcommand\Run-PlatformAclMeasurement.ps1, alleen lezen) laadt RiseVm.psm1 van het image en roept Test-RisePlatformPaths aan, dezelfde controle als Build-Policy.ps1 stap 4b: per patroon de mappen vanaf het begin van het pad en de bestanden die de regel dekt, met de rechten en de eigenaar; elk schrijfrecht voor een SID die niet in de lijst van App Control staat (ook Users en Authenticated Users) is een schrijfrecht. Het duurde $($State.Seconds) s (Run Command en de stukken van het bestand; $($State.Chunks) stukken).")
    if ($State.FileProblem) { $lines.Add("- Het resultaatbestand is NIET volledig opgehaald: $($State.FileProblem). De tellingen hierboven komen uit de kopregel.") }
    $measurement = $State.Measurement
    if ($null -ne $measurement) {
        if (@($measurement.Paths).Count -gt 0) {
            $lines.Add('')
            $lines.Add('| Patroon | Mappen | Bestanden | Koppelingen | Schrijfrechten | Volledig |')
            $lines.Add('|---|---|---|---|---|---|')
            foreach ($row in @($measurement.Paths)) {
                $lines.Add("| $(ConvertTo-RoundCell $row.Pattern 110) | $($row.Folders) | $($row.Files) | $($row.Links) | $($row.Violations) | $(if ($row.Complete) { 'ja' } else { 'nee' }) |")
            }
            $lines.Add('')
        }
        $detail = @(@($measurement.Violations | ForEach-Object { "SCHRIJFRECHT $_" }) + @($measurement.Warnings | ForEach-Object { "WAARSCHUWING $_" }))
        if ($detail.Count -gt 0) {
            $lines.Add('Wat de meting meldde (gemaskeerd en ingekort):')
            $lines.Add('')
            $lines.Add('```text')
            foreach ($line in @($detail | Select-Object -First $script:PlatformAclMaxViolationLines)) { $lines.Add($line) }
            if ($detail.Count -gt $script:PlatformAclMaxViolationLines) { $lines.Add("... nog $($detail.Count - $script:PlatformAclMaxViolationLines) regels niet getoond") }
            $lines.Add('```')
            $lines.Add('')
        }
        if (@($measurement.Agents).Count -gt 0 -or $measurement.Compare) {
            $lines.Add("- Agentmappen (WindowsAzure\GuestAgent_*): $(Get-PlatformAclFact -State $State -Name 'agentFolders') map(pen); gelijke rechten bij elke versie: $(Get-PlatformAclFact -State $State -Name 'agentSameAcl')$(if ($measurement.Compare) { " ($($measurement.Compare))" } else { '' }).")
            foreach ($agent in @($measurement.Agents | Select-Object -First 6)) { $lines.Add("  - $agent") }
        }
    }
    $lines.Add('- NIET gemeten: het script op een echte VM (het draaide alleen met nepbronnen); wat een nieuwe map GuestAgent_<versie> bij een agent-update erft (met een map is dat niet te zien); en of App Control de mappen boven het bestand en de wortel van de schijf meeneemt in zijn controle (Learn zegt het niet; het script neemt het strengste).')
    return @($lines)
}

# De sectie Platformonderdelen onder de toegestane lijst voor een test-VM: wat de lijst nog blokkeert (CodeIntegrityBlocks.Lib.ps1), de ACL-meting en de tweede lezing van het bewijs na de aanvalstest (programma's buiten
# Windows, met de vraag of de basis van Windows Edge dekt). Leeg als de auditronde geen van drieen deed.
function Get-PlatformSectionLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result
    )

    $evidence = Get-OptionalProperty -InputObject $Result -Name 'Evidence' -Default $null
    $blocks = Get-OptionalProperty -InputObject $evidence -Name 'Blocks' -Default $null
    $acl = Get-OptionalProperty -InputObject $Result -Name 'PlatformAcl' -Default $null
    $after = Get-OptionalProperty -InputObject $Result -Name 'PlatformAfter' -Default $null
    if ($null -eq $evidence -and $null -eq $acl -and $null -eq $after) { return @() }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("#### Test-VM $($Result.Index) (gallery $($Result.Gallery), regio $($Result.Region))")
    $lines.Add('')
    $lines.Add('**Wat de toegestane lijst nog blokkeert (gebeurtenissen 3076 en 3077)**')
    $lines.Add('')
    foreach ($line in @(Get-CiBlockSectionLine -Summary $blocks)) { $lines.Add($line) }
    $lines.Add('')
    $lines.Add('**Schrijfrechten op de platformpaden (ACL-meting)**')
    $lines.Add('')
    foreach ($line in @(Get-PlatformAclSectionLine -State $acl)) { $lines.Add($line) }
    $lines.Add('')
    if ($null -ne $after) {
        $lines.Add("**Na de aanvalstest (programma's buiten Windows)**")
        $lines.Add('')
        foreach ($line in @(Get-CiAfterSectionLine -State $after -EdgeOutcome (Get-CiEdgeOutcome -Result $Result))) { $lines.Add($line) }
        $lines.Add('')
    }
    return @($lines)
}

# De uitkomst van ctl-edge in de aanvalstest van deze test-VM (allowed, blocked, absent, error), of leeg als de aanvalstest er niets over zei.
function Get-CiEdgeOutcome {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Result
    )

    $acceptance = Get-OptionalProperty -InputObject $Result -Name 'Acceptance' -Default $null
    $results = Get-OptionalProperty -InputObject $acceptance -Name 'results' -Default $null
    if ($null -eq $results -or $null -eq $results.PSObject.Properties['ctl-edge']) { return '' }
    return [string] $results.PSObject.Properties['ctl-edge'].Value
}
