Set-StrictMode -Version Latest

# De foutinjectie van mode test (postBuild.experiment): een UITWENDIGE injectie om de toestand van een trage test-VM na te bootsen, met een Run Command op de test-VM. Aanleiding: AppLocker handhaafde op sommige test-VM's niet
# (vm-maken 2,1 tot 2,7 minuten) en op andere wel (1,1 tot 1,2 minuten), en 12 van 12 volgden dat patroon; een trage VM laat zich niet op commando vangen. Met de injectie kunnen de zelfcontrole van de eerste start van
# het image en de herstel- en diagnoseladder van de kanarie (CanaryLadder.Lib.ps1) op elke gewenste run getest worden. Er zit niets in het image: een bestand dat handhaving uitzet hoort niet in een beveiligd image.
#   appid-prestart   direct nadat de VM-agent antwoordt, voor het veiligheidsnet en voor de extensie van de Entra-join (dus ruim voor apply-profile): sc.exe start appidsvc, wachten tot de dienst RUNNING is en de tijd en de uitvoer
#                    vastleggen. Hypothese (NIET gemeten): in trage VM's start de dienst rond de start van de eerste-start-taak en pakt dan het beleid in apply-profile niet op. Verwacht bij een bevestiging: de kanarie blokkeert
#                    nooit en er is GEEN 8001 tijdens apply-profile.
#   appid-disabled   na de geslaagde eerste start en voor de herstart: sc.exe config appidsvc start= disabled en sc.exe stop appidsvc. Verwacht: na de herstart handhaaft AppLocker niet; de zelfcontrole van de eerste start moet
#                    dat melden en (zodra ze bestaat) herstellen of ready=false geven.
# Alleen mode test, alleen in een eigen configuratie, nooit bij een bouw of een controle (de preflight weigert de sleutel). De samenvatting zegt bovenaan 'EXPERIMENT: foutinjectie <naam>; de test telt nooit als
# geslaagd' en de test van de VM slaagt nooit (Get-ExperimentProblem). De pipeline beoordeelt de uitkomst niet als bewijs: de sectie zegt wat de VM deed en wat de test daarna mat, naast de verwachting; wat niet gemeten is,
# staat als NIET gemeten. Het script (runcommand\Run-AppIdExperiment.ps1) verandert alleen de dienst Application Identity en nooit het beleid.

$script:ExperimentNames = @('appid-prestart', 'appid-disabled')
$script:ExperimentScriptName = 'Run-AppIdExperiment.ps1'
$script:ExperimentAttempts = 2
$script:ExperimentRetrySeconds = 10
$script:ExperimentTimeoutSeconds = 180
$script:ExperimentLineLength = 300

# Het kader dat bovenaan de samenvatting en bij de test-VM staat.
function Get-ExperimentBanner {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name
    )

    return "EXPERIMENT: foutinjectie $Name; de test telt nooit als geslaagd"
}

function Test-ExperimentName {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Name
    )

    return ($Name -cin $script:ExperimentNames)
}

# De naam van het experiment dat deze run vraagt: leeg zonder de sleutel of buiten mode test (Context.Experiments is alleen daar waar). Een onbekende naam geeft de preflight al een fout; hier telt hij niet.
function Get-ExperimentRequested {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Settings,

        [AllowNull()]
        [object] $Context
    )

    if ((Get-OptionalProperty -InputObject $Context -Name 'Experiments' -Default $false) -ne $true) { return '' }
    $name = [string] (Get-OptionalProperty -InputObject $Settings -Name 'Experiment' -Default '')
    if (-not (Test-ExperimentName -Name $name)) { return '' }
    return $name
}

# De scripttekst voor Run Command: Run-AppIdExperiment.ps1 zonder de commentaarregels (zie Get-LayersScriptText) met het voorvoegsel $RiseExperimentName.
function Get-ExperimentScriptText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name
    )

    return ("`$RiseExperimentName = '$Name'`n" + (Get-LayersScriptText -Name $script:ExperimentScriptName))
}

# De velden van de resultaatregel RISE-EXPERIMENT. ok moet true zijn en name de gevraagde naam; per experiment de afsluitcodes (getallen vanaf -1: -1 is een uitzondering bij het aanroepen van sc.exe), de seconden (vanaf 0),
# een bool en de woorden van sc.exe (toestanden en starttypes).
function Test-ExperimentData {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Data,

        [Parameter(Mandatory)]
        [string] $Name
    )

    if ($null -eq $Data) { return $false }
    if ((Get-OptionalProperty -InputObject $Data -Name 'ok' -Default $null) -isnot [bool] -or -not [bool] $Data.ok) { return $false }
    if ([string] (Get-OptionalProperty -InputObject $Data -Name 'name' -Default '') -cne $Name) { return $false }
    $word = { param($Value) ($Value -is [string]) -and ($Value -cmatch '^[A-Z][A-Z0-9_]{0,29}$') }
    if ($Name -ceq 'appid-prestart') {
        if (-not (Test-LayersInteger -Value (Get-OptionalProperty -InputObject $Data -Name 'startExit' -Default $null) -Minimum -1)) { return $false }
        if (-not (Test-LayersInteger -Value (Get-OptionalProperty -InputObject $Data -Name 'seconds' -Default $null) -Minimum 0)) { return $false }
        if ((Get-OptionalProperty -InputObject $Data -Name 'reached' -Default $null) -isnot [bool]) { return $false }
        return ((& $word (Get-OptionalProperty -InputObject $Data -Name 'before' -Default '')) -and (& $word (Get-OptionalProperty -InputObject $Data -Name 'state' -Default '')))
    }
    if ($Name -ceq 'appid-disabled') {
        foreach ($field in 'configExit', 'stopExit') {
            if (-not (Test-LayersInteger -Value (Get-OptionalProperty -InputObject $Data -Name $field -Default $null) -Minimum -1)) { return $false }
        }
        if (-not (Test-LayersInteger -Value (Get-OptionalProperty -InputObject $Data -Name 'seconds' -Default $null) -Minimum 0)) { return $false }
        if ((Get-OptionalProperty -InputObject $Data -Name 'stopped' -Default $null) -isnot [bool]) { return $false }
        return ((& $word (Get-OptionalProperty -InputObject $Data -Name 'before' -Default '')) -and (& $word (Get-OptionalProperty -InputObject $Data -Name 'state' -Default '')) -and (& $word (Get-OptionalProperty -InputObject $Data -Name 'startType' -Default '')))
    }
    return $false
}

# De uitvoer van het script: de regels (gemaskeerd, ASCII, ingekort) en de resultaatregel RISE-EXPERIMENT {...}. Geldig is alleen een resultaatregel met de verwachte velden. Truncated is waar als de regel
# 'EXPERIMENT begin <naam>' ontbreekt: Run Command geeft hoogstens 4096 tekens terug en houdt dan het EINDE over.
function ConvertFrom-ExperimentOutput {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text,

        [Parameter(Mandatory)]
        [string] $Name
    )

    $data = $null
    $begin = $false
    $body = [System.Collections.Generic.List[string]]::new()
    foreach ($line in @([string] $Text -split "`r?`n")) {
        $match = [regex]::Match($line, '^RISE-EXPERIMENT (\{.*\})\s*$')
        if ($match.Success) {
            try { $data = $match.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop } catch { $data = $null }
        }
        elseif ($line.Trim() -ceq "EXPERIMENT begin $Name") {
            $begin = $true
        }
        elseif ($line.Trim()) {
            $body.Add((ConvertTo-DiagnoseLine -Text $line -MaxLength $script:ExperimentLineLength))
        }
    }
    $valid = Test-ExperimentData -Data $data -Name $Name
    return [pscustomobject]@{ Valid = $valid; Data = $(if ($valid) { $data } else { $null }); Lines = @($body); Truncated = (-not $begin) }
}

# De injectie uitvoeren met Run Command (twee pogingen: het script is idempotent, een tweede keer starten of uitzetten verandert niets meer). Geeft altijd een object; Ok zegt of de VM antwoordde met een geldige
# resultaatregel (dat zegt NIET dat de injectie het beoogde deed: zie Get-ExperimentEffect) en Detail waarom niet. Skipped is waar als de bewaker van de VM opgaf (de agent antwoordt niet). Gooit niet.
function Invoke-AppIdExperiment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [string] $Name
    )

    $state = [pscustomobject]@{
        Name = $Name; Attempted = $true; Ok = $false; Skipped = $false; Detail = ''; Data = $null; Lines = @(); Truncated = $false
        StartedUtc = $null; FinishedUtc = $null; Seconds = 0
    }
    try {
        $state.StartedUtc = & $Session.Clock
        $text = Get-ExperimentScriptText -Name $Name
        for ($attempt = 1; $attempt -le $script:ExperimentAttempts; $attempt++) {
            if ($attempt -gt 1) { & $Session.Sleep $script:ExperimentRetrySeconds }
            $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
                -ScriptText $text -Description "foutinjectie uitvoeren ($Name)" -TimeoutSeconds $script:ExperimentTimeoutSeconds
            if (-not $run.Success) {
                $state.Detail = "de Run Command mislukte: $($run.Detail)"
                if ($run.Skipped) { $state.Skipped = $true; break }
                continue
            }
            $parsed = ConvertFrom-ExperimentOutput -Text $run.StdOut -Name $Name
            $state.Lines = @($parsed.Lines)
            if (-not $parsed.Valid) {
                $state.Detail = "geen geldige resultaatregel RISE-EXPERIMENT voor $Name (uitvoer: $(Get-OutputShape -Text $run.StdOut); de tekst zelf wordt niet getoond)$(if ($parsed.Truncated -and $run.StdOut.Length -ge 4000) { '; Run Command geeft hoogstens 4096 tekens terug en de uitvoer was afgekapt' } else { '' })"
                continue
            }
            $state.Ok = $true
            $state.Detail = ''
            $state.Data = $parsed.Data
            $state.Truncated = $parsed.Truncated
            break
        }
        $state.FinishedUtc = & $Session.Clock
        if ($state.StartedUtc -is [datetime] -and $state.FinishedUtc -is [datetime]) { $state.Seconds = [int] ($state.FinishedUtc - $state.StartedUtc).TotalSeconds }
    }
    catch {
        $state.Ok = $false
        $state.Detail = "het uitvoeren brak af: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)"
    }
    return $state
}

# Deed de injectie wat ze moest doen? applied (ja), already (appid-prestart: de dienst draaide al voor het starten, dus de injectie veranderde niets), partial (appid-disabled: het starttype staat op DISABLED maar de dienst
# draait nog; na de herstart start hij niet), failed (de opdracht mislukte of het effect is er niet) en unknown (de VM antwoordde niet met een geldige uitvoer). Een afsluitcode die niet 0 is, hoeft geen mislukking te zijn
# (sc.exe geeft 1056 als de dienst al draait en 1062 als hij niet draait): het oordeel volgt uit de toestand die het script daarna las.
function Get-ExperimentEffect {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Experiment
    )

    if ($null -eq $Experiment -or (Get-OptionalProperty -InputObject $Experiment -Name 'Ok' -Default $false) -ne $true) { return 'unknown' }
    $data = $Experiment.Data
    if ($Experiment.Name -ceq 'appid-prestart') {
        if ([string] $data.before -ceq 'RUNNING') { return 'already' }
        if ($data.reached -eq $true -and [string] $data.state -ceq 'RUNNING') { return 'applied' }
        return 'failed'
    }
    if ($Experiment.Name -ceq 'appid-disabled') {
        $disabled = ([string] $data.startType -ceq 'DISABLED')
        if ($disabled -and $data.stopped -eq $true) { return 'applied' }
        if ($disabled) { return 'partial' }
        return 'failed'
    }
    return 'unknown'
}

# De uitkomst van de injectie in een zin, met de afsluitcodes en de toestanden die het script las. Zegt niets over het gevolg voor AppLocker: dat staat in de secties van de kanarie en van de start.
function Get-ExperimentOutcomeText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Experiment
    )

    if ($null -eq $Experiment) { return 'niet uitgevoerd: de VM bereikte de stap niet' }
    if ((Get-OptionalProperty -InputObject $Experiment -Name 'Skipped' -Default $false) -eq $true) { return "overgeslagen: $($Experiment.Detail)" }
    if ((Get-OptionalProperty -InputObject $Experiment -Name 'Ok' -Default $false) -ne $true) { return "niet gelukt: $($Experiment.Detail)" }
    $data = $Experiment.Data
    $effect = Get-ExperimentEffect -Experiment $Experiment
    if ($Experiment.Name -ceq 'appid-prestart') {
        $text = switch ($effect) {
            'applied' { "uitgevoerd: sc start appidsvc gaf afsluitcode $($data.startExit); de dienst was voor het starten $($data.before) en was na $($data.seconds) s $($data.state)" }
            'already' { "GEEN EFFECT: de dienst draaide al voor het starten (toestand $($data.before); sc start gaf afsluitcode $($data.startExit)), dus de injectie veranderde niets" }
            default { "MISLUKT: na $($data.seconds) s was de dienst $($data.state) (voor het starten $($data.before); sc start gaf afsluitcode $($data.startExit))" }
        }
        return $text
    }
    $text = switch ($effect) {
        'applied' { "uitgevoerd: sc config gaf afsluitcode $($data.configExit) en sc stop afsluitcode $($data.stopExit); het starttype is $($data.startType) en de dienst is na $($data.seconds) s $($data.state)" }
        'partial' { "DEELS: het starttype is $($data.startType) (sc config gaf afsluitcode $($data.configExit)), maar de dienst is na $($data.seconds) s nog $($data.state) (sc stop gaf afsluitcode $($data.stopExit)); na een herstart start hij niet" }
        default { "MISLUKT: het starttype is $($data.startType) (sc config gaf afsluitcode $($data.configExit)) en de dienst is $($data.state) (sc stop gaf afsluitcode $($data.stopExit))" }
    }
    return $text
}

# De waarschuwing als de injectie niet deed wat ze moest: wat de test dan meet, is NIET de beoogde toestand.
function Get-ExperimentWarning {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Experiment
    )

    if ($null -eq $Experiment) { return @() }
    $effect = Get-ExperimentEffect -Experiment $Experiment
    if ($effect -eq 'applied') { return @() }
    return @("De foutinjectie $($Experiment.Name) deed niet wat ze moest ($(Get-ExperimentOutcomeText -Experiment $Experiment)): wat de rest van de test meet, is NIET de beoogde toestand van een trage VM.")
}

# Het probleem dat de test van de VM nooit laat slagen: de sleutel staat aan, ook als de VM de stap niet bereikte (Experiment is dan $null).
function Get-ExperimentProblem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [AllowNull()]
        [object] $Experiment
    )

    return "postBuild.experiment staat aan ($Name), dus de test telt niet mee: $(Get-ExperimentBanner -Name $Name). Uitkomst van de injectie: $(Get-ExperimentOutcomeText -Experiment $Experiment)."
}

# Wat de hypothese van de eigenaar voorspelt en wat de test mat, naast elkaar, per verwachting (match, contradict of unknown). Een voorspelling is geen bewijs: een VM bewijst niets, en wat niet gemeten is, staat als NIET gemeten.
# Geeft twee regels: de verwachting en de meting met het oordeel.
function Get-ExperimentComparison {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result
    )

    $experiment = Get-OptionalProperty -InputObject $Result -Name 'Experiment'
    $name = [string] (Get-OptionalProperty -InputObject $experiment -Name 'Name' -Default (Get-OptionalProperty -InputObject $Result -Name 'ExperimentName' -Default ''))
    $pattern = Get-StartPattern -Result $Result
    $fact = $pattern.Fact
    $checks = [System.Collections.Generic.List[string]]::new()

    # De kanarie: nooit geblokkeerd is wat beide experimenten verwachten.
    $canaryWord = Get-StartCanaryWord -Pattern $pattern
    $canaryText = $(if ($canaryWord -eq 'NIET gemeten') { 'de kanarie is NIET gemeten' } else { "de kanarie is NIET gemeten ($canaryWord)" })
    $canaryCheck = 'unknown'
    if ($pattern.CanaryKind -eq 'never') {
        $canaryText = 'de kanarie werd in het hele venster nooit geblokkeerd (AppLocker handhaafde niet)'
        $canaryCheck = 'match'
    }
    elseif ($pattern.CanaryKind -eq 'blocked') {
        $canaryText = 'de kanarie werd geblokkeerd (AppLocker handhaafde)'
        $canaryCheck = 'contradict'
    }
    $checks.Add($canaryCheck)

    $applyText = "8001 tijdens apply-profile NIET vast te stellen ($($fact.ApplyReason))"
    if ($fact.ApplyState -eq 'read') { $applyText = "$($fact.ApplyCount) keer 8001 tijdens apply-profile" }
    elseif ($fact.ApplyState -eq 'none') { $applyText = '0 keer 8001 tijdens apply-profile' }
    if ($name -ceq 'appid-prestart') {
        $expected = 'Verwacht bij een bevestiging van de hypothese: de kanarie blokkeert nooit en er is GEEN 8001 tijdens apply-profile.'
        $applyCheck = 'unknown'
        if ($fact.ApplyState -eq 'none') { $applyCheck = 'match' }
        elseif ($fact.ApplyState -eq 'read') { $applyCheck = 'contradict' }
        $checks.Add($applyCheck)
        $measured = "$canaryText; $applyText."
    }
    else {
        $expected = 'Verwacht: na de herstart handhaaft AppLocker niet (de kanarie blokkeert nooit); de zelfcontrole van de eerste start moet dat melden en (zodra ze bestaat) herstellen of ready=false geven.'
        $probe = Get-OptionalProperty -InputObject $Result -Name 'Probe'
        $probeText = 'de probe van na de herstart is NIET gemeten'
        if ($null -ne $probe) { $probeText = "de probe van na de herstart zegt ready=$(([string] (Get-OptionalProperty -InputObject $probe -Name 'ready' -Default '')).ToLowerInvariant()), redenen: $(@(Get-OptionalProperty -InputObject $probe -Name 'reasons' -Default @()) -join ', ')" }
        $measured = "$canaryText; $probeText."
    }
    $matchCount = @($checks | Where-Object { $_ -eq 'match' }).Count
    $contradictions = @($checks | Where-Object { $_ -eq 'contradict' }).Count
    $unknowns = @($checks | Where-Object { $_ -eq 'unknown' }).Count
    $verdict = 'NIET vast te stellen'
    if ($contradictions -gt 0 -and $matchCount -gt 0) { $verdict = 'komt DEELS overeen met de verwachting' }
    elseif ($contradictions -gt 0) { $verdict = 'komt NIET overeen met de verwachting' }
    elseif ($matchCount -gt 0 -and $unknowns -eq 0) { $verdict = 'komt overeen met de verwachting (op deze ene VM: dat bewijst niets over de oorzaak in een echte trage VM)' }
    elseif ($matchCount -gt 0) { $verdict = 'komt overeen voor wat gemeten is; de rest is NIET vast te stellen' }
    return @($expected, "Gemeten: $measured Het oordeel: $verdict.")
}

# De sectie voor een test-VM. Staat de sleutel aan maar bereikte de VM de stap niet, dan staat er een korte sectie die dat zegt. Leeg zonder foutinjectie.
function Get-ExperimentSectionLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result
    )

    $experiment = Get-OptionalProperty -InputObject $Result -Name 'Experiment'
    $name = [string] (Get-OptionalProperty -InputObject $experiment -Name 'Name' -Default (Get-OptionalProperty -InputObject $Result -Name 'ExperimentName' -Default ''))
    if (-not $name) { return @() }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("#### Test-VM $($Result.Index) (gallery $($Result.Gallery), regio $($Result.Region))")
    $lines.Add('')
    $lines.Add("**$(Get-ExperimentBanner -Name $name).**")
    $lines.Add('')
    if ($null -eq $experiment) {
        $lines.Add("- Uitkomst van de injectie: $(Get-ExperimentOutcomeText -Experiment $null) (de test stopte in stap $([string] (Get-OptionalProperty -InputObject $Result -Name 'Stage' -Default '?'))).")
        $lines.Add('')
        return @($lines)
    }
    if ($name -ceq 'appid-prestart') {
        $lines.Add('- Wat: direct nadat de VM-agent antwoordde, in dezelfde stap en voor het veiligheidsnet en de extensie van de Entra-join (dus ruim voor apply-profile), startte de pipeline met Run Command de dienst Application Identity (`sc.exe start appidsvc`) en wachtte tot hij RUNNING was. Het bootst na wat de eigenaar vermoedt dat er in een trage VM gebeurt: de dienst start rond de start van de eerste-start-taak en pakt het beleid in apply-profile dan niet op (volgens de metingen van de eigenaar in eerdere runs: 8001 in trage VM''s -19 s en +15 s, in snelle +57 tot +76 s na het begin van de eerste-start-taak). De hypothese is NIET gemeten.')
    }
    else {
        $lines.Add('- Wat: na de geslaagde eerste start en voor de herstart zette de pipeline met Run Command het starttype van de dienst Application Identity op disabled (`sc.exe config appidsvc start= disabled`) en stopte de dienst (`sc.exe stop appidsvc`). Het test de detectie en fail-closed: na de herstart handhaaft AppLocker dan niet, en de zelfcontrole van de eerste start moet dat melden en (zodra ze bestaat) herstellen of ready=false geven.')
    }
    $lines.Add("- Wanneer: de Run Command begon om $(Format-LayersTime -Time $experiment.StartedUtc) en was klaar om $(Format-LayersTime -Time $experiment.FinishedUtc) (klok van de runner, UTC; $($experiment.Seconds) s); de tijden op de VM staan hieronder.")
    $lines.Add("- Uitkomst van de injectie: $(Get-ExperimentOutcomeText -Experiment $experiment).")
    if ($experiment.Ok -and @($experiment.Lines).Count -gt 0) {
        $lines.Add('')
        foreach ($line in @(ConvertTo-DiagnoseBlockLine -Line @($experiment.Lines))) { $lines.Add($line) }
        $lines.Add('')
    }
    foreach ($line in @(Get-ExperimentComparison -Result $Result)) { $lines.Add("- $line") }
    $lines.Add('- De gevolgen voor AppLocker staan in de secties "Welke laag deed wat", "Opstart en AppLocker" en, als de kanarie nooit blokkeerde, "Herstelladder van de kanarie". De test van deze VM slaagt nooit; de pipeline trekt hier geen conclusie over het image.')
    $lines.Add('')
    return @($lines)
}
