Set-StrictMode -Version Latest

# Wat de eerste start met de firewall deed, apart in de samenvatting. Aanleiding: de firewall sluit in apply-profile.ps1 als laatste stap en als transactie (momentopname, de
# regels, standaard dicht, een zelfcontrole als SYSTEM en terugdraaien bij een fout; image/payload/README.md, stap 8 van apply-profile.ps1, en image/policy/firewall/README.md).
# Een mislukte transactie laat de eerste start mislukken met een reden in first-boot.json (afsluitcode 21 tot en met 25 van apply-profile.ps1): firewall-agent-unreachable,
# firewall-dns-unreachable, firewall-apply-failed, firewall-rollback-failed of firewall-keyword-empty. De pipeline leest na de eerste start van elke test-VM (ook na een mislukte) met
# runcommand\Read-FirstBootFirewall.ps1 first-boot.json, apply-profile.log en de twee bestanden van de transactie, en toont per test-VM: wat de firewall-stap deed (de code en de
# reden), of de zelfcontrole van de transactie is gelopen en wat ze meldde. Alleen lezen; de uitvoer van de VM is vrije tekst en komt gemaskeerd, afgekapt en als ruwe regels in de
# samenvatting. De pipeline beoordeelt hier niets: een mislukte firewall-stap maakt de eerste start al mislukt (de probe zegt first-boot-incomplete).

$script:FirstBootFirewallScriptName = 'Read-FirstBootFirewall.ps1'
$script:FirstBootFirewallAttempts = 2
$script:FirstBootFirewallRetrySeconds = 5
$script:FirewallFailureCodes = @('firewall-agent-unreachable', 'firewall-dns-unreachable', 'firewall-apply-failed', 'firewall-rollback-failed', 'firewall-keyword-empty')
# De uitleg bij elke code. Bron: image/payload/README.md (apply-profile.ps1, stap 8) en image/policy/firewall/README.md; de afsluitcodes staan in RiseVm.psm1
# ($script:RiseApplyProfileFailureCodes). De uitleg is die van de eigenaar van de payload, niet gemeten door de pipeline.
$script:FirewallFailureExplanations = [ordered]@{
    'firewall-agent-unreachable' = 'afsluitcode 21: na het dichtzetten kon de zelfcontrole als SYSTEM de WireServer (168.63.129.16, TCP 80 en/of 32526) niet bereiken, dus zou de Azure VM-agent niet meer werken; apply-profile.ps1 heeft de firewall teruggedraaid'
    'firewall-dns-unreachable' = 'afsluitcode 22: na het dichtzetten kon de zelfcontrole als SYSTEM geen naam oplossen (DNS); apply-profile.ps1 heeft de firewall teruggedraaid'
    'firewall-apply-failed' = 'afsluitcode 23: een stap van de transactie (de momentopname of een stap van het plan) mislukte voordat de zelfcontrole kon draaien, of de zelfcontrole gaf geen uitkomst; apply-profile.ps1 heeft de firewall teruggedraaid'
    'firewall-rollback-failed' = 'afsluitcode 24: de transactie mislukte en het terugdraaien zelf ook; apply-profile.ps1 zette uitgaand open als laatste redding en de momentopname staat nog in state\firewall-before.wfw; de firewall kan in een tussentoestand zijn'
    'firewall-keyword-empty' = 'afsluitcode 25: na het dichtzetten kreeg een trefwoord van een site (Windows Firewall dynamic keyword) binnen de tijd geen adres, of een adres dat niet mag (platformadres); zonder adres blijft de regel van die site uit en komt de student er niet; apply-profile.ps1 heeft de firewall teruggedraaid'
}

# De resultaatregel van het script en de ruwe regels ervoor. Geldig is een regel RISE-FIREWALLSTART met een JSON-object met de verwachte velden.
function ConvertFrom-FirstBootFirewallOutput {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $data = $null
    $body = [System.Collections.Generic.List[string]]::new()
    foreach ($line in @([string] $Text -split "`r?`n")) {
        $match = [regex]::Match($line, '^RISE-FIREWALLSTART (\{.*\})\s*$')
        if ($match.Success) {
            try { $data = $match.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop } catch { $data = $null }
        }
        elseif ($line.Trim()) {
            $body.Add((ConvertTo-DiagnoseLine -Text $line))
        }
    }
    $valid = $null -ne $data
    if ($valid) {
        $codePattern = '^[a-z0-9-]{0,48}$'
        foreach ($name in 'result', 'failure', 'applyStatus', 'applyCode', 'failedStep', 'failedCode') {
            if ([string] (Get-OptionalProperty -InputObject $data -Name $name -Default '#') -notmatch $codePattern) { $valid = $false }
        }
        if ([string] (Get-OptionalProperty -InputObject $data -Name 'firstBoot' -Default '') -notin 'found', 'missing', 'unreadable') { $valid = $false }
        if ([string] (Get-OptionalProperty -InputObject $data -Name 'selfCheck' -Default '') -notin 'none', 'info', 'warn', 'error') { $valid = $false }
        # applyTime is nieuw en mag ontbreken; als hij er is, is hij leeg of een tijd in de vorm van de payload. PowerShell 7 maakt van zo'n tekst in JSON een [datetime]: dat wordt hier weer
        # de tekst. De genormaliseerde tijd staat in Data.applyStamp (leeg als hij ontbreekt).
        $rawTime = Get-OptionalProperty -InputObject $data -Name 'applyTime' -Default ''
        $stamp = $(if ($rawTime -is [datetime]) { $rawTime.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture) } else { [string] $rawTime })
        if ($stamp -notmatch '^(?:[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)?$') { $valid = $false; $stamp = '' }
        $data | Add-Member -NotePropertyName 'applyStamp' -NotePropertyValue $stamp -Force
        foreach ($name in 'log', 'applied', 'stepFailed', 'expected', 'snapshot') {
            if ((Get-OptionalProperty -InputObject $data -Name $name -Default $null) -isnot [bool]) { $valid = $false }
        }
        $rules = 0
        if (-not [int]::TryParse([string] (Get-OptionalProperty -InputObject $data -Name 'expectedRules' -Default ''), [ref] $rules)) { $valid = $false }
    }
    return [pscustomobject]@{ Valid = $valid; Data = $(if ($valid) { $data } else { $null }); Lines = @($body) }
}

# Wat de firewall-stap van de eerste start deed, uit de gegevens van de VM. State is geslaagd, mislukt, niet-bereikt (de eerste start stopte voor de firewall), niet-klaar of
# onbekend; Code is de code uit first-boot.json bij een mislukking; Text zegt het in een zin.
function Get-FirstBootFirewallOutcome {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Data
    )

    $failure = [string] $Data.failure
    if ($Data.firstBoot -eq 'missing') {
        return [pscustomobject]@{ State = 'niet-bereikt'; Code = ''; Text = 'first-boot.json ontbreekt: de eerste start heeft niets vastgelegd, dus de firewall is niet aan de beurt geweest' }
    }
    if ($Data.firstBoot -eq 'unreadable') {
        return [pscustomobject]@{ State = 'onbekend'; Code = ''; Text = 'first-boot.json is niet te lezen als JSON: niet vast te stellen wat de firewall-stap deed' }
    }
    if ($script:FirewallFailureCodes -contains $failure) {
        return [pscustomobject]@{ State = 'mislukt'; Code = $failure; Text = "de firewall-stap MISLUKTE met de reden $failure" }
    }
    if ($failure -eq 'apply-profile-failed' -or ($Data.applyStatus -eq 'failed')) {
        $detail = $(if ($Data.stepFailed) { 'de stap firewall van apply-profile.ps1 mislukte zonder een code die de pipeline kent' } else { 'apply-profile.ps1 mislukte in een andere stap dan de firewall' })
        return [pscustomobject]@{ State = 'mislukt'; Code = $(if ($failure) { $failure } else { $Data.applyCode }); Text = "apply-profile.ps1 mislukte: $detail (reden in first-boot.json: $(if ($failure) { $failure } else { $Data.applyCode }))" }
    }
    if ($Data.result -eq 'success' -and $Data.applyStatus -eq 'success') {
        return [pscustomobject]@{ State = 'geslaagd'; Code = ''; Text = "de firewall-stap is GESLAAGD (stap apply-profile: $($Data.applyCode))" }
    }
    if ($Data.result -eq 'failed' -and $failure) {
        $step = $(if ($Data.failedStep) { "$($Data.failedStep) ($($Data.failedCode))" } else { 'een eerdere stap' })
        return [pscustomobject]@{ State = 'niet-bereikt'; Code = ''; Text = "de eerste start stopte voor de firewall bij $step (reden in first-boot.json: $failure); apply-profile.ps1 is niet gedraaid of niet klaar gekomen" }
    }
    return [pscustomobject]@{ State = 'niet-klaar'; Code = ''; Text = "de eerste start was nog niet klaar (result=$($Data.result)); de firewall-stap is niet vastgesteld" }
}

# Is de zelfcontrole van de transactie gelopen? De regel 'firewall: controle als SYSTEM: ...' staat in apply-profile.log zodra Test-RiseAgentReachable draaide (niveau ERROR als ze
# mislukte). Geeft Ran (waar, onwaar of $null als het niet vast te stellen is) en Text.
function Get-FirstBootFirewallSelfCheck {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Data,

        [Parameter(Mandatory)]
        [object] $Outcome
    )

    switch ([string] $Data.selfCheck) {
        'info' { return [pscustomobject]@{ Ran = $true; Text = 'gelopen en geslaagd' } }
        'warn' { return [pscustomobject]@{ Ran = $true; Text = 'gelopen (met een waarschuwing)' } }
        'error' { return [pscustomobject]@{ Ran = $true; Text = 'gelopen en MISLUKT' } }
    }
    if (-not $Data.log) {
        return [pscustomobject]@{ Ran = $null; Text = 'niet vast te stellen: apply-profile.log bestaat niet op de VM' }
    }
    if ($Data.applyCode -eq 'already-applied') {
        return [pscustomobject]@{ Ran = $false; Text = 'niet gelopen in deze poging: apply-profile.ps1 sloeg het toepassen over (already-applied); de zelfcontrole van een eerdere poging telt' }
    }
    if ($Outcome.State -in 'niet-bereikt', 'niet-klaar') {
        return [pscustomobject]@{ Ran = $false; Text = 'NIET gelopen: de eerste start kwam niet bij de firewall-stap' }
    }
    if ($Outcome.Code -eq 'firewall-apply-failed') {
        return [pscustomobject]@{ Ran = $false; Text = 'NIET gelopen: de transactie stopte voor de zelfcontrole (firewall-apply-failed)' }
    }
    return [pscustomobject]@{ Ran = $false; Text = 'NIET gelopen: er staat geen regel "firewall: controle als SYSTEM" in apply-profile.log' }
}

# De firewall van de eerste start lezen met Run Command (Read-FirstBootFirewall.ps1). Geeft altijd een object; Ok zegt of de VM antwoordde met een geldige resultaatregel en Detail
# waarom niet. Gooit niet: zonder dit blijft de test zoals hij was.
function Get-FirstBootFirewallReport {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $report = [pscustomobject]@{ Ok = $false; Detail = ''; Data = $null; Lines = @(); Outcome = $null; SelfCheck = $null }
    try {
        $text = Get-RunCommandScriptText -Name $script:FirstBootFirewallScriptName
        for ($attempt = 1; $attempt -le $script:FirstBootFirewallAttempts; $attempt++) {
            if ($attempt -gt 1) { & $Session.Sleep $script:FirstBootFirewallRetrySeconds }
            $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
                -ScriptText $text -Description 'firewall van de eerste start lezen'
            if (-not $run.Success) {
                $report.Detail = "de Run Command mislukte: $($run.Detail)"
                if ($run.Skipped) { break }
                continue
            }
            $parsed = ConvertFrom-FirstBootFirewallOutput -Text $run.StdOut
            $report.Lines = @($parsed.Lines)
            if (-not $parsed.Valid) {
                $report.Detail = "geen geldige resultaatregel RISE-FIREWALLSTART (uitvoer: $(Get-OutputShape -Text $run.StdOut); de tekst zelf wordt niet getoond)"
                continue
            }
            $report.Ok = $true
            $report.Detail = ''
            $report.Data = $parsed.Data
            $report.Outcome = Get-FirstBootFirewallOutcome -Data $parsed.Data
            $report.SelfCheck = Get-FirstBootFirewallSelfCheck -Data $parsed.Data -Outcome $report.Outcome
            break
        }
    }
    catch {
        $report.Ok = $false
        $report.Detail = "het lezen brak af: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)"
    }
    return $report
}

# Een korte zin voor de regel van de test-VM.
function Get-FirstBootFirewallStatusText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Firewall
    )

    if ($null -eq $Firewall) { return '' }
    if (-not $Firewall.Ok) { return "niet gelezen ($($Firewall.Detail))" }
    return "$($Firewall.Outcome.Text); zelfcontrole van de transactie: $($Firewall.SelfCheck.Text)"
}

# Een waarschuwing als de gegevens van de VM niet bij elkaar passen: een geslaagde eerste start zonder zelfcontrole in het logboek, of een momentopname die is blijven staan.
function Get-FirstBootFirewallWarning {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Firewall,

        [Parameter(Mandatory)]
        [bool] $FirstStartSucceeded
    )

    $warnings = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $Firewall -or -not $Firewall.Ok) { return @() }
    if ($FirstStartSucceeded -and $Firewall.Outcome.State -eq 'geslaagd' -and $Firewall.SelfCheck.Ran -eq $false -and $Firewall.Data.applyCode -ne 'already-applied') {
        $warnings.Add('De eerste start slaagde, maar apply-profile.log heeft geen regel "firewall: controle als SYSTEM": de zelfcontrole van de firewalltransactie is niet vastgelegd, dus niet vastgesteld dat ze liep.')
    }
    if ($Firewall.Data.snapshot -and $Firewall.Outcome.State -eq 'geslaagd') {
        $warnings.Add('state\firewall-before.wfw (de momentopname van de firewalltransactie) staat nog op de VM terwijl de eerste start slaagde: de transactie is niet netjes afgesloten.')
    }
    return @($warnings)
}

# De regels van de sectie 'Firewall bij de eerste start' voor een test-VM. Leeg als de pipeline de firewall niet las (de test-VM bereikte die stap niet).
function Get-FirstBootFirewallSectionLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result
    )

    $firewall = Get-OptionalProperty -InputObject $Result -Name 'Firewall'
    if ($null -eq $firewall) {
        return @()
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("#### Test-VM $($Result.Index) (gallery $($Result.Gallery), regio $($Result.Region))")
    $lines.Add('')
    if (-not $firewall.Ok) {
        $lines.Add("- De firewall van de eerste start is NIET gelezen: $($firewall.Detail). Wat de eerste start met de firewall deed, is dus niet vastgesteld.")
        $lines.Add('')
        return @($lines)
    }
    $data = $firewall.Data
    $outcome = $firewall.Outcome
    $lines.Add("- Firewall-stap van de eerste start: $($outcome.Text). (uit first-boot.json en apply-profile.log op de test-VM, die daarna wordt verwijderd)")
    $failureText = $(if ($data.failure) { $data.failure } else { 'geen' })
    $stepText = $(if ($data.applyStatus -ne 'absent') { "$($data.applyStatus)$(if ($data.applyCode) { ' (' + $data.applyCode + ')' } else { '' })" } else { 'niet in de lijst' })
    $resultText = $(if ($data.result) { $data.result } else { '(leeg)' })
    $failedStepText = $(if ($data.failedStep) { "; eerste mislukte stap: $($data.failedStep) ($($data.failedCode))" } else { '' })
    $lines.Add("- Reden uit first-boot.json: result=$resultText; failure=$failureText; stap apply-profile=$stepText$failedStepText.")
    if ($script:FirewallFailureExplanations.Contains([string] $outcome.Code)) {
        $lines.Add("- Wat die reden betekent (volgens image/payload/README.md, niet door de pipeline gemeten): $($script:FirewallFailureExplanations[[string] $outcome.Code]).")
    }
    $lines.Add("- Zelfcontrole van de transactie (Test-RiseAgentReachable als SYSTEM, direct na het dichtzetten: WireServer TCP 80 en 32526 en een DNS-vraag; de metadata-service alleen als melding): $($firewall.SelfCheck.Text).")
    $transaction = @($firewall.Lines | Where-Object { $_ -match '^TRANSACTIE ' })
    $appliedText = $(if ($data.applied) { 'er staat een regel "firewall toegepast"' } else { 'geen regel "firewall toegepast"' })
    $failedText = $(if ($data.stepFailed) { 'er staat een regel "stap firewall mislukt"' } else { 'geen regel "stap firewall mislukt"' })
    $lines.Add("- Transactie in apply-profile.log: $appliedText; $failedText; $($transaction.Count) regels over de transactie zijn hieronder gekopieerd.")
    $expectedText = $(if ($data.expected) { "bestaat ($($data.expectedRules) regels; apply-profile.ps1 schrijft het pas als de firewall dicht is en de zelfcontrole slaagde)" } else { 'ontbreekt (de transactie is niet geslaagd of niet gedraaid)' })
    $snapshotText = $(if ($data.snapshot) { 'bestaat (de momentopname: het terugdraaien mislukte, of de transactie liep nog)' } else { 'ontbreekt (hoort zo na een geslaagde transactie en na een geslaagd terugdraaien)' })
    $lines.Add("- Bestanden van de transactie: state\firewall-expected.json $expectedText; state\firewall-before.wfw $snapshotText.")
    $lines.Add('- Niet gemeten: de zelfcontrole bewijst alleen de WireServer en DNS als SYSTEM vlak na het dichtzetten; dat de Azure VM-agent daarna blijft werken, bewijst ze niet. Dat bewijzen de Run Commands die daarna slaagden: hun aantal, ook na de herstart, staat in de sectie "Geblokkeerd in de eindstand". Ook die tonen niet dat er niets wordt geblokkeerd.')
    if (@($firewall.Lines).Count -gt 0) {
        $lines.Add('')
        $lines.Add('Ruwe regels van de VM (afgekapt; ID''s, namen van gebruikers en e-mailadressen zijn gemaskeerd):')
        $lines.Add('')
        $lines.Add('```text')
        foreach ($line in @($firewall.Lines)) { $lines.Add($line) }
        $lines.Add('```')
    }
    $lines.Add('')
    return @($lines)
}
