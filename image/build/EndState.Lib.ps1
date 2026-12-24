Set-StrictMode -Version Latest

# De eindstand van de firewall op de test-VM, apart in de samenvatting (sectie 'Geblokkeerd in de eindstand'). Aanleiding: de volle bouw van 24 december 2026 (run 51608006326) toonde
# dat de firewall dichtging en de VM-agent bleef antwoorden, maar nergens werd gemeten wat de dichte firewall aan het EINDE nog blokkeert: het veiligheidsnet was weggehaald en met
# hem de controle op mislukte verbindingen. Nu blijft die controle aan (Disarm-VmSafetyNet -KeepAudit; de VM wordt toch verwijderd) en leest de pipeline als laatste stap van de test-VM,
# na de aanvalstest, met runcommand\Read-EndState.ps1:
#   - Security 5157 (Windows Filtering Platform blokkeerde een verbinding) vanaf het sluiten van de firewall (het moment van de stap apply-profile uit first-boot.json, anders de uitrol
#     van de VM), gegroepeerd op richting, programma, adres, poort, protocol en filter, met per groep het aantal voor en vanaf het begin van de aanvalstest (de aanvalstest laat bewust
#     verbindingen blokkeren);
#   - het besluit of de VM-agent gezond is, met dezelfde regels en grenzen als het veiligheidsnet (WaAppAgent.log van de laatste 3 minuten: geen 'forbidden by its access permissions', geen
#     'Unable to retrieve the Fabric goal state', de agent logt en de heartbeat is vers): alleen lezen, er wordt niets hersteld;
#   - de eindstand van de firewallprofielen en het aantal regels rise-*.
# Daarnaast telt de pipeline uit het logboek van de bewaker (SafetyNet.Lib.ps1, Add-VmGuardJournal) hoeveel Run Commands er slaagden nadat de eerste start de firewall had dichtgezet
# (markering firewall-dicht) en na de herstart (markering herstart). Dat is het bewijs dat de VM-agent met de dichte firewall opdrachten bleef ontvangen en beantwoorden: de zelfcontrole van
# de firewalltransactie bewijst dat niet (zie FirstBootFirewall.Lib.ps1). Het bewijst NIET dat er niets wordt geblokkeerd: in de test van 24 december 2026 (run 51571818905) bleef Run Command werken
# terwijl WaAppAgent.log 217 regels 'forbidden by its access permissions' had.
# De pipeline beoordeelt hier niets en wijst niets af: een ongezonde agent aan het einde is een waarschuwing en de groepen zijn waarnemingen. Wat een gezond image hier toont, is niet vastgesteld.
# Zonder veiligheidsnet staat de controle op mislukte verbindingen niet aan en is de blokkade niet gemeten (de sectie zegt dat); het besluit over de agent en het aantal Run Commands blijven.

$script:EndStateScriptName = 'Read-EndState.ps1'
$script:EndStateAttempts = 2
$script:EndStateRetrySeconds = 10
$script:EndStateTimeoutSeconds = 420
$script:EndStateMaxStepGroups = 12
$script:EndStateStampPattern = '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'

# De resultaatregel van het script en de ruwe regels ervoor. Geldig is een regel RISE-ENDSTATE met een JSON-object met de verwachte velden. Truncated is waar als de eerste regel
# 'ENDSTATE begin' ontbreekt: Run Command geeft hoogstens 4096 tekens terug en houdt dan het EINDE over, dus het begin van de uitvoer is dan weg (de resultaatregel staat achteraan en blijft heel).
function ConvertFrom-EndStateOutput {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $data = $null
    $begin = $false
    $body = [System.Collections.Generic.List[string]]::new()
    foreach ($line in @([string] $Text -split "`r?`n")) {
        $match = [regex]::Match($line, '^RISE-ENDSTATE (\{.*\})\s*$')
        if ($match.Success) {
            try { $data = $match.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop } catch { $data = $null }
        }
        elseif ($line.Trim() -ceq 'ENDSTATE begin') {
            $begin = $true
        }
        elseif ($line.Trim()) {
            $body.Add((ConvertTo-DiagnoseLine -Text $line))
        }
    }
    $valid = $null -ne $data
    if ($valid) {
        if ((Get-OptionalProperty -InputObject $data -Name 'ok' -Default $null) -isnot [bool] -or -not [bool] $data.ok) { $valid = $false }
        $enums = [ordered]@{
            audit = @('none', 'success', 'failure', 'both', 'unknown')
            outbound = @('Block', 'Allow', 'mixed', 'unknown')
            firewallOn = @('true', 'false', 'unknown')
            agent = @('healthy', 'unhealthy', 'unknown')
        }
        foreach ($name in $enums.Keys) {
            if ([string] (Get-OptionalProperty -InputObject $data -Name $name -Default '#') -cnotin $enums[$name]) { $valid = $false }
        }
        foreach ($name in 'riseRules', 'blocked', 'blockedBefore', 'blockedAfter', 'groups', 'forbidden', 'goalState', 'newestAge', 'heartbeatAge') {
            $number = 0
            if (-not [int]::TryParse([string] (Get-OptionalProperty -InputObject $data -Name $name -Default ''), [ref] $number) -or $number -lt -1) { $valid = $false }
        }
        if ((Get-OptionalProperty -InputObject $data -Name 'capped' -Default $null) -isnot [bool]) { $valid = $false }
    }
    return [pscustomobject]@{ Valid = $valid; Data = $(if ($valid) { $data } else { $null }); Lines = @($body); Truncated = (-not $begin) }
}

# Vanaf wanneer leest de pipeline Security 5157? Het moment van de stap apply-profile uit first-boot.json (Read-FirstBootFirewall.ps1, Data.applyStamp): daarna is de firewall dicht.
# Zonder dat moment: de uitrol van de VM (dan staan er ook de blokkades van voor het dichtzetten bij).
function Get-EndStateSince {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Firewall,

        [Parameter(Mandatory)]
        [datetime] $DeployedUtc
    )

    $stamp = ''
    if ($null -ne $Firewall -and (Get-OptionalProperty -InputObject $Firewall -Name 'Ok' -Default $false) -and $null -ne $Firewall.Data) {
        $stamp = [string] (Get-OptionalProperty -InputObject $Firewall.Data -Name 'applyStamp' -Default '')
    }
    if ($stamp -match $script:EndStateStampPattern) {
        $parsed = [datetime]::MinValue
        $styles = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
        if ([datetime]::TryParseExact($stamp, "yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture, $styles, [ref] $parsed)) {
            return [pscustomobject]@{ Time = $parsed; Source = 'apply-profile' }
        }
    }
    return [pscustomobject]@{ Time = $DeployedUtc.ToUniversalTime(); Source = 'vm-uitrol' }
}

# Een stap met Run Command in het logboek van de bewaker, zonder de getallen in de omschrijving (zo vallen 'stuk 3 van het bewijs ophalen' en 'stuk 4 van het bewijs ophalen' samen).
function Get-EndStateStepKey {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Description
    )

    return [regex]::Replace([string] $Description, '[0-9]+', 'N')
}

# Wat het logboek van de bewaker zegt over de Run Commands na een markering: het aantal aanroepen, hoeveel slaagden (de VM-agent ontving en beantwoordde ze) en per soort stap het aantal.
# $null als de markering niet is gezet (de eerste start sloot de firewall niet af, of er is geen bewaker).
function Get-RunCommandJournalSummary {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Guard,

        [Parameter(Mandatory)]
        [string] $Mark
    )

    if ($null -eq $Guard) {
        return $null
    }
    $entries = Get-VmGuardJournalAfter -Guard $Guard -Mark $Mark
    if ($null -eq $entries) {
        return $null
    }
    $entries = @($entries)
    $steps = [ordered]@{}
    foreach ($entry in $entries) {
        $key = Get-EndStateStepKey -Description $entry.Description
        if (-not $steps.Contains($key)) { $steps[$key] = [pscustomobject]@{ Name = $key; Total = 0; Succeeded = 0 } }
        $steps[$key].Total++
        if ($entry.Success) { $steps[$key].Succeeded++ }
    }
    return [pscustomobject]@{
        Total = $entries.Count
        Succeeded = @($entries | Where-Object { $_.Success }).Count
        Steps = @($steps.Values)
    }
}

# De tekst over een telling: '12 van 12 slaagden (probe uitvoeren: 3 van 3; ...)'.
function Get-RunCommandJournalText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Summary
    )

    if ($null -eq $Summary) {
        return 'niet vast te stellen'
    }
    if ($Summary.Total -eq 0) {
        return 'er waren geen Run Commands na dat moment'
    }
    $shown = @($Summary.Steps | Select-Object -First $script:EndStateMaxStepGroups | ForEach-Object { "$($_.Name): $($_.Succeeded) van $($_.Total)" })
    $more = $(if (@($Summary.Steps).Count -gt $shown.Count) { "; en $(@($Summary.Steps).Count - $shown.Count) andere soorten" } else { '' })
    return "$($Summary.Succeeded) van $($Summary.Total) slaagden ($($shown -join '; ')$more)"
}

# De eindstand lezen met Run Command (Read-EndState.ps1) en de Run Commands uit het logboek tellen. Geeft altijd een object; Ok zegt of de VM antwoordde met een geldige resultaatregel en
# Detail waarom niet. Gooit niet: zonder dit blijft de test zoals hij was. Since is het begin van het venster voor Security 5157 (Source: apply-profile of vm-uitrol), Split het moment waarop
# de aanvalstest begon (of $null).
function Get-EndState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [AllowNull()]
        [object] $Guard = $null,

        [Parameter(Mandatory)]
        [datetime] $Since,

        [string] $SinceSource = 'vm-uitrol',

        [AllowNull()]
        [object] $Split = $null
    )

    $state = [pscustomobject]@{
        Attempted = $true
        Ok = $false
        Detail = ''
        Data = $null
        Lines = @()
        Truncated = $false
        Since = $Since.ToUniversalTime()
        SinceSource = $SinceSource
        Split = $(if ($Split -is [datetime]) { $Split.ToUniversalTime() } else { $null })
        AfterClosed = $null
        AfterRestart = $null
    }
    try {
        $splitText = $(if ($null -ne $state.Split) { Format-UtcStamp -Time $state.Split } else { '' })
        $prefix = "`$RiseEndStateSince = '$(Format-UtcStamp -Time $state.Since)'`n`$RiseEndStateSplit = '$splitText'`n"
        $text = $prefix + (Get-RunCommandScriptText -Name $script:EndStateScriptName)
        for ($attempt = 1; $attempt -le $script:EndStateAttempts; $attempt++) {
            if ($attempt -gt 1) { & $Session.Sleep $script:EndStateRetrySeconds }
            $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
                -ScriptText $text -Description 'eindstand van de firewall lezen' -TimeoutSeconds $script:EndStateTimeoutSeconds
            if (-not $run.Success) {
                $state.Detail = "de Run Command mislukte: $($run.Detail)"
                if ($run.Skipped) { break }
                continue
            }
            $parsed = ConvertFrom-EndStateOutput -Text $run.StdOut
            $state.Lines = @($parsed.Lines)
            if (-not $parsed.Valid) {
                $state.Detail = "geen geldige resultaatregel RISE-ENDSTATE (uitvoer: $(Get-OutputShape -Text $run.StdOut); de tekst zelf wordt niet getoond)$(if ($parsed.Truncated -and $run.StdOut.Length -ge 4000) { '; Run Command geeft hoogstens 4096 tekens terug en de uitvoer was afgekapt' } else { '' })"
                continue
            }
            $state.Ok = $true
            $state.Detail = ''
            $state.Data = $parsed.Data
            $state.Truncated = $parsed.Truncated
            break
        }
    }
    catch {
        $state.Ok = $false
        $state.Detail = "het lezen brak af: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)"
    }
    try {
        $state.AfterClosed = Get-RunCommandJournalSummary -Guard $Guard -Mark 'firewall-dicht'
        $state.AfterRestart = Get-RunCommandJournalSummary -Guard $Guard -Mark 'herstart'
    }
    catch {
        $state.AfterClosed = $null
        $state.AfterRestart = $null
    }
    return $state
}

# Het besluit over de agent aan het einde, als woord: gezond, ongezond of niet vast te stellen.
function Get-EndStateAgentWord {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $EndState
    )

    if ($null -eq $EndState -or -not $EndState.Ok -or $null -eq $EndState.Data) { return 'niet vast te stellen' }
    switch ([string] $EndState.Data.agent) {
        'healthy' { return 'gezond' }
        'unhealthy' { return 'ongezond' }
        default { return 'niet vast te stellen' }
    }
}

# Een korte zin voor de regel van de test-VM.
function Get-EndStateStatusText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $EndState
    )

    if ($null -eq $EndState) { return '' }
    if (-not $EndState.Ok) { return "niet gelezen ($($EndState.Detail))" }
    $data = $EndState.Data
    $blocked = $(if ($data.audit -in 'failure', 'both') { "$($data.blocked) geblokkeerde verbindingen in $($data.groups) groepen (Security 5157)" } else { 'blokkades NIET gemeten (de controle op mislukte verbindingen stond niet aan)' })
    $closed = $(if ($null -ne $EndState.AfterClosed) { "$($EndState.AfterClosed.Succeeded) van $($EndState.AfterClosed.Total) Run Commands slaagden na het dichtzetten van de firewall" } else { 'het aantal Run Commands na het dichtzetten is niet vast te stellen' })
    return "agent aan het einde: $(Get-EndStateAgentWord -EndState $EndState); $blocked; $closed"
}

# De waarschuwingen bij de eindstand. Een ongezonde agent of een eindstand die niet te lezen is, maakt de test niet mislukt: de pipeline beoordeelt hier niets.
function Get-EndStateWarning {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $EndState
    )

    $warnings = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $EndState) { return @() }
    if (-not $EndState.Ok) {
        $warnings.Add("De eindstand van de firewall is niet gelezen: $($EndState.Detail). Wat de dichte firewall aan het einde blokkeert en of de agent dan gezond is, is dus niet gemeten.")
        return @($warnings)
    }
    if ($EndState.Truncated) {
        $warnings.Add('Het begin van de uitvoer van de eindstand is afgekapt (Run Command geeft hoogstens 4096 tekens terug); de resultaatregel is heel, de ruwe regels zijn niet compleet.')
    }
    if ($EndState.Data.agent -eq 'unhealthy') {
        $warnings.Add("Aan het einde van de test is de VM-agent ongezond volgens WaAppAgent.log (dezelfde regels als het veiligheidsnet; zie de sectie 'Geblokkeerd in de eindstand'). De pipeline heeft niets hersteld.")
    }
    return @($warnings)
}

# De regels van de sectie 'Geblokkeerd in de eindstand' voor een test-VM. Leeg als de pipeline de eindstand niet las (de test-VM bereikte die stap niet).
function Get-EndStateSectionLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result
    )

    $endState = Get-OptionalProperty -InputObject $Result -Name 'EndState'
    if ($null -eq $endState) {
        return @()
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("#### Test-VM $($Result.Index) (gallery $($Result.Gallery), regio $($Result.Region))")
    $lines.Add('')
    $firewall = Get-OptionalProperty -InputObject $Result -Name 'Firewall'
    $firewallClosed = ($null -ne $firewall -and $firewall.Ok -and $firewall.Outcome.State -eq 'geslaagd')
    $closedCount = Get-RunCommandJournalText -Summary $endState.AfterClosed
    $restarted = [bool] (Get-OptionalProperty -InputObject $Result -Name 'Restarted' -Default $false)
    $restartCount = $(if ($null -ne $endState.AfterRestart) { Get-RunCommandJournalText -Summary $endState.AfterRestart } elseif ($restarted) { 'niet vast te stellen' } else { 'er was geen herstart in deze test' })
    if (-not $endState.Ok) {
        $lines.Add("- agent aan het einde: niet vast te stellen (de eindstand is NIET gelezen: $($endState.Detail)).")
    }
    elseif ($endState.Data.agent -eq 'healthy') {
        $lines.Add('- agent aan het einde: gezond. (WaAppAgent.log van de laatste 3 minuten, dezelfde regels als bij het veiligheidsnet: geen regel met "forbidden by its access permissions", geen regel met "Unable to retrieve the Fabric goal state", de agent logt en de heartbeat is vers. Alleen gelezen: er is niets hersteld.)')
    }
    elseif ($endState.Data.agent -eq 'unhealthy') {
        $reason = @($endState.Lines | Where-Object { $_ -match '^AGENT BESLUIT ongezond: ' } | Select-Object -First 1)
        $why = $(if ($reason.Count -gt 0) { ($reason[0] -replace '^AGENT BESLUIT ongezond: ', '') } else { 'zie de ruwe regels hieronder' })
        $lines.Add("- agent aan het einde: ongezond. ($why. Alleen gelezen: er is niets hersteld.)")
    }
    else {
        $lines.Add('- agent aan het einde: niet vast te stellen (het script kon WaAppAgent.log niet beoordelen).')
    }
    $closedNote = $(if ($firewallClosed) { 'nadat de eerste start de firewall had dichtgezet' } else { 'nadat de eerste start klaar was' })
    $lines.Add("- Run Command-stappen $closedNote`: $closedCount. Na de herstart: $restartCount.")
    if ($firewallClosed) {
        $lines.Add('- Elke geslaagde aanroep is een Run Command die de VM-agent van de test-VM ontving en beantwoordde terwijl de firewall dicht stond: dat is het bewijs dat de agent bleef werken (de zelfcontrole van de firewalltransactie bewijst dat niet). Het bewijst niet dat er niets wordt geblokkeerd: zie de groepen hieronder.')
    }
    else {
        $lines.Add('- De firewall-stap van de eerste start is niet als geslaagd vastgesteld (zie de sectie "Firewall bij de eerste start"): of de firewall tijdens deze aanroepen dicht stond, blijkt alleen uit de eindstand van de profielen hieronder. Een geslaagde aanroep bewijst niet dat er niets wordt geblokkeerd.')
    }
    if ($endState.Ok) {
        $data = $endState.Data
        $outboundText = switch ([string] $data.outbound) {
            'Block' { 'uitgaand standaard Block op alle profielen (de firewall is dicht)' }
            'Allow' { 'uitgaand standaard ALLOW op alle profielen: de firewall is aan het einde NIET dicht (heeft het veiligheidsnet de verbinding hersteld, zie de sectie "Veiligheidsnet (alleen test-VM)")' }
            'mixed' { 'uitgaand verschilt per profiel (zie de ruwe regels)' }
            default { 'uitgaand niet gelezen' }
        }
        $onText = switch ([string] $data.firewallOn) { 'true' { 'firewall aan op alle profielen' } 'false' { 'de firewall staat op minstens een profiel UIT' } default { 'of de firewall aan staat is niet gelezen' } }
        $rulesText = $(if ([int] $data.riseRules -ge 0) { "$($data.riseRules) regels rise-* ingeschakeld" } else { 'het aantal regels rise-* is niet gelezen' })
        $lines.Add("- Eindstand van de firewall op de VM (gelezen na de aanvalstest): $outboundText; $onText; $rulesText.")
        $sinceText = Format-UtcStamp -Time $endState.Since
        $sinceBasis = $(if ($endState.SinceSource -eq 'apply-profile') { 'het moment van de stap apply-profile in first-boot.json, dus het dichtzetten van de firewall' } else { 'de uitrol van de VM: de tijd van de stap apply-profile was niet bekend, dus de blokkades van voor het dichtzetten tellen mee' })
        $capText = $(if ($data.capped) { ' (de grens van 3000 gebeurtenissen is bereikt: het zijn er meer)' } else { '' })
        if ($data.audit -in 'failure', 'both') {
            if ($null -ne $endState.Split -and [int] $data.blockedBefore -ge 0) {
                $splitText = "; $($data.blockedBefore) voor het begin van de aanvalstest (om $(Format-UtcStamp -Time $endState.Split), op de klok van de runner), $($data.blockedAfter) vanaf het begin ervan: de aanvalstest laat bewust verbindingen blokkeren"
            }
            else {
                $splitText = ''
            }
            $lines.Add("- Geblokkeerde verbindingen (Security 5157; de controle op mislukte verbindingen staat aan: $($data.audit)) vanaf $sinceText ($sinceBasis): $($data.blocked) gebeurtenissen in $($data.groups) groepen$capText$splitText.")
        }
        else {
            $lines.Add("- Geblokkeerde verbindingen (Security 5157): NIET gemeten. De controle op mislukte verbindingen staat niet aan (instelling: $($data.audit)); zonder veiligheidsnet (postBuild.safetyNetMinutes) zet niemand haar aan, dus Windows legt geblokkeerde verbindingen niet vast.")
        }
        $lines.Add('- Wat een gezond image hier toont, is niet vastgesteld: de groepen zijn waarnemingen, geen oordeel. Niet gemeten: welk filter of welke regel blokkeerde (FilterRTID is een nummer van de engine van deze VM, die daarna wordt verwijderd).')
        if ($endState.Truncated) {
            $lines.Add('- Het begin van de uitvoer van het script is afgekapt (Run Command geeft hoogstens 4096 tekens terug); de resultaatregel is heel.')
        }
        if (@($endState.Lines).Count -gt 0) {
            $lines.Add('')
            $lines.Add('Ruwe regels van de VM (afgekapt; ID''s, namen van gebruikers en e-mailadressen zijn gemaskeerd):')
            $lines.Add('')
            $lines.Add('```text')
            foreach ($line in @($endState.Lines)) { $lines.Add($line) }
            $lines.Add('```')
        }
    }
    $lines.Add('')
    return @($lines)
}
