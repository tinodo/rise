Set-StrictMode -Version Latest

# De diagnose van een eerste start die niet klaar kwam, op de test-VM, voordat die wordt verwijderd. Vier lagen:
#   A. Lezen (zonder wijziging): het script runcommand\Diagnose-FirstBoot.ps1 met Run Command, een keer per deel (elk deel past in de 4096 bytes
#      die Run Command teruggeeft), plus de laatste probe-meting van de pipeline zelf. Dit draait in elke mode.
#   B. Het herstart-experiment en C. het handmatig-experiment: alleen in mode test (de context heeft Experiments), alleen als state\first-boot.json
#      ontbreekt, alleen op de test-VM van de run (Assert-ExperimentTarget) en elk met een korte tijdsgrens. Na elk experiment draait deel 12,
#      de compacte herlezing van A. Een experiment wijzigt de test-VM; die wordt daarna verwijderd.
#   D. De overlay van de payload (PayloadOverlay.Lib.ps1): alleen in mode test, alleen met postBuild.payloadOverlay in de configuratie, alleen op de
#      test-VM van de run. Dan draait D in plaats van B en C, ook als de staat wel bestaat maar de eerste start mislukte: de scripts uit de gecheckte
#      commit komen over het image heen, de taak start opnieuw en de herlezing volgt. Dit bewijst de scripts, NIET het image.
# De diagnose gooit nooit een fout: wat mislukt, komt als regel in het resultaat, en de test-VM wordt altijd verwijderd door de aanroeper.
# Wat de VM teruggeeft, is vrije tekst van een VM in het subscription: elke regel gaat door ConvertTo-DiagnoseLine (ASCII, geen ID's, geen
# namen van gebruikers, geen e-mailadressen) en komt in de samenvatting in een codeblok.

$script:DiagnoseScriptName = 'Diagnose-FirstBoot.ps1'
$script:DiagnoseStartScriptName = 'Start-FirstBootTask.ps1'
# De volgorde waarin A de delen leest: wat het meest zegt eerst, want de diagnose kan door tijd of een VM die niet antwoordt ophouden.
$script:DiagnoseOrder = @(1, 2, 10, 3, 4, 11, 5, 8, 9, 6, 7)
$script:DiagnoseStateRead = 12
$script:DiagnoseTitles = @{
    1 = 'basis: opstarttijd, markering, taalmodus, diensten, Entra-join, applicatiecontrole'
    2 = 'de taak RISE First Boot en het logboek van de Taakplanner'
    3 = 'het plan van first-boot.ps1 (zonder -Apply) als SYSTEM'
    4 = 'C:\RISE: onderdelen, state en logs'
    5 = 'het nieuwste logboek in C:\RISE\logs (de laatste 40 regels)'
    6 = 'het tweede logboek in C:\RISE\logs (de laatste 40 regels)'
    7 = 'het derde logboek in C:\RISE\logs (de laatste 40 regels)'
    8 = 'fouten in System en Application in het laatste uur'
    9 = 'het logboek Microsoft-Windows-PowerShell/Operational'
    10 = 'opstarten sinds de uitrol en het klassieke logboek Windows PowerShell (400 en 403 met first-boot.ps1)'
    11 = 'C:\RISE\bin en C:\RISE\bin\lib'
    12 = 'compacte staat (herlezing): first-boot.json, markering, taak, opstarten, klassiek logboek, state, logs'
}
# Tijd in minuten: hoeveel de run minstens nog moet hebben om te beginnen, en hoeveel een experiment nodig heeft voordat het start. Het
# herstart-experiment duurt hoogstens: herstarten (ruim 2 minuten), wachten op de VM-agent (hoogstens 10) en wachten op de staat (hoogstens 8).
$script:DiagnoseMinimumMinutes = 8
$script:DiagnosePartMinimumMinutes = 4
$script:ExperimentRestartMinimumMinutes = 25
$script:ExperimentManualMinimumMinutes = 8
$script:ExperimentAgentWaitMinutes = 10
$script:ExperimentRestartWaitMinutes = 8
$script:ExperimentManualWaitMinutes = 3
# Experiment D (de overlay van de payload, zie PayloadOverlay.Lib.ps1): het pakket naar de VM (een Run Command van ruim 20 seconden per stuk, drie of vier stuks),
# de taak starten, hoogstens ExperimentOverlayWaitMinutes wachten op de staat en drie delen herlezen. Het begint alleen met nog minstens zoveel tijd.
$script:ExperimentOverlayMinimumMinutes = 20
$script:ExperimentOverlayWaitMinutes = 10
$script:ExperimentPollSeconds = 20
$script:DiagnoseMaxLinesPerPart = 60
$script:DiagnoseMaxLineLength = 230
$script:DiagnoseMaxFailures = 2
# De logboeken die de diagnose na de delen op volle breedte leest (LogPages.Lib.ps1, Read-LogPage.ps1), in deze volgorde: het bestand, het filter (applocker: alleen de regels over AppLocker en het bewijs van de omzetting, all: elke
# regel), wat in de kop staat, hoeveel regels van het eind (het venster) en hoeveel pagina's hoogstens (elke pagina is een Run Command van ongeveer een halve minuut; de pagina's lopen van het eind naar het begin). De delen 5 tot en
# met 7 tonen de laatste 40 regels van de nieuwste logboeken ingekort tot wat in een Run Command past (ongeveer 70 tekens als het logboek veel regels heeft); deze lezing kort niet in.
$script:DiagnoseLogs = @(
    @{ File = 'first-boot.log'; Filter = 'applocker'; Label = 'first-boot.log, de regels over AppLocker en stap 4b'; Tail = 500; MaxPages = 10 }
    @{ File = 'first-boot.log'; Filter = 'all'; Label = 'first-boot.log, de laatste regels'; Tail = 150; MaxPages = 4 }
    @{ File = 'boot-canary.log'; Filter = 'all'; Label = 'boot-canary.log, de laatste regels'; Tail = 150; MaxPages = 4 }
)
# De logboeken lezen alleen met nog zoveel minuten over in de run: er moet daarna nog tijd zijn voor de experimenten of het verwijderen.
$script:DiagnoseLogMinimumMinutes = 7

# Een regel van de VM voor de samenvatting: ASCII, geen backticks (het codeblok blijft heel), geen ID's, geen SID's, geen profielmappen van
# gebruikers, geen e-mailadressen en geen namen van de beheerdersaccounts van de pipeline. De VM maskeert zelf ook; dit is de tweede laag.
function ConvertTo-DiagnoseLine {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text,

        [int] $MaxLength = $script:DiagnoseMaxLineLength
    )

    if ($null -eq $Text) {
        return ''
    }
    $line = [regex]::Replace($Text, '[\r\n\t]+', ' ')
    $line = [regex]::Replace($line, '[^\x20-\x7E]', '?')
    $line = $line.Replace([string] [char] 96, "'")
    $line = ConvertTo-SafeText -Text $line
    $line = [regex]::Replace($line, '(?i)S-1-(?:5-21|12-1|5-5)(?:-[0-9]+)+', 'S-1-<sid>')
    $line = [regex]::Replace($line, '(?i)(\\Users\\)(?!(?:Public|Default|Default User|All Users)(?:\\|$|[\s"''<>|]))([^\\\s"''<>|]+)', '$1<user>')
    $line = [regex]::Replace($line, '[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+', '<upn>')
    foreach ($name in @($script:TestVmAdminUsername, $script:BuildAdminUsername)) {
        if ($name) {
            $line = [regex]::Replace($line, '(?i)(?<![A-Za-z0-9])' + [regex]::Escape([string] $name) + '(?![A-Za-z0-9])', '<user>')
        }
    }
    $line = $line.TrimEnd()
    if ($line.Length -gt $MaxLength) {
        $line = $line.Substring(0, $MaxLength - 3) + '...'
    }
    return $line
}

# De uitvoer van een deel: de regels voor de resultaatregel RISE-DIAGNOSE {...} en de velden daarvan. Zonder een geldige resultaatregel is
# het deel mislukt (afgekapt, een fout van het script of niets).
function ConvertFrom-DiagnoseOutput {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $all = @([string] $Text -split "`r?`n")
    $resultIndex = -1
    $result = $null
    for ($index = $all.Count - 1; $index -ge 0; $index--) {
        $match = [regex]::Match($all[$index], '^RISE-DIAGNOSE (\{.*\})\s*$')
        if ($match.Success) {
            try {
                $result = $match.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop
                $resultIndex = $index
            }
            catch {
                $result = $null
            }
            break
        }
    }
    $body = @()
    if ($resultIndex -gt 0) { $body = @($all[0..($resultIndex - 1)]) }
    elseif ($resultIndex -lt 0) { $body = $all }
    $lines = @($body | Where-Object { $_.Trim() } | Select-Object -First $script:DiagnoseMaxLinesPerPart | ForEach-Object { ConvertTo-DiagnoseLine -Text $_ })
    if ($null -eq $result) {
        return [pscustomobject]@{ Valid = $false; Ok = $false; Reason = 'no-result-line'; Empty = $false; Task = ''; State = ''; Lines = $lines }
    }
    $ok = ([string] (Get-OptionalProperty -InputObject $result -Name 'ok' -Default $false)) -eq 'True'
    return [pscustomobject]@{
        Valid = $true
        Ok = $ok
        Reason = [string] (Get-OptionalProperty -InputObject $result -Name 'reason' -Default '')
        Empty = (([string] (Get-OptionalProperty -InputObject $result -Name 'empty' -Default $false)) -eq 'True')
        Task = [string] (Get-OptionalProperty -InputObject $result -Name 'task' -Default '')
        State = [string] (Get-OptionalProperty -InputObject $result -Name 'state' -Default '')
        Lines = $lines
    }
}

# Eén deel van het VM-script uitvoeren. Geeft altijd een resultaat; Ok is alleen waar als de Run Command slaagde en het deel een geldige
# resultaatregel had met ok waar. Het tijdstip van de uitrol (UTC) gaat mee voor het tellen van de opstarten.
function Invoke-DiagnosePart {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [int] $Number,

        [Parameter(Mandatory)]
        [string] $SinceUtc
    )

    if ($SinceUtc -notmatch '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$') {
        throw 'Het tijdstip van de uitrol heeft niet de vorm yyyy-MM-ddTHH:mm:ssZ.'
    }
    $prefix = "`$RiseDiagnosePart = $Number`n`$RiseDiagnoseSinceUtc = '$SinceUtc'`n"
    $started = & $Session.Clock
    $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
        -ScriptText ($prefix + (Get-RunCommandScriptText -Name $script:DiagnoseScriptName)) -Description "diagnose van de eerste start, deel $Number"
    $seconds = [int] ((& $Session.Clock) - $started).TotalSeconds
    $title = [string] $script:DiagnoseTitles[$Number]
    if (-not $run.Success) {
        return [pscustomobject]@{
            Number = $Number; Title = $title; Ok = $false; Reason = 'run-command'; Detail = (ConvertTo-DiagnoseLine -Text $run.Detail -MaxLength 200)
            Empty = $false; Task = ''; State = ''; Lines = @(); Seconds = $seconds
        }
    }
    $parsed = ConvertFrom-DiagnoseOutput -Text $run.StdOut
    $reason = if ($parsed.Valid) { $parsed.Reason } else { 'no-result-line' }
    $detail = ''
    if (-not $parsed.Ok) {
        $detail = if ($parsed.Valid) { "het deel meldde ok=false ($reason)" } else { "geen geldige resultaatregel (uitvoer: $(Get-OutputShape -Text $run.StdOut); foutuitvoer: $(Get-OutputShape -Text $run.StdErr))" }
    }
    $lines = @($parsed.Lines)
    if (-not $parsed.Valid -and $run.StdErr) {
        # De foutuitvoer van een script dat afbrak: de eerste regels helpen om te zien waarom het deel geen resultaat gaf.
        $lines += @($run.StdErr -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 6 | ForEach-Object { 'FOUTUITVOER: ' + (ConvertTo-DiagnoseLine -Text $_) })
    }
    return [pscustomobject]@{
        Number = $Number; Title = $title; Ok = $parsed.Ok; Reason = $reason; Detail = $detail
        Empty = $parsed.Empty; Task = $parsed.Task; State = $parsed.State; Lines = $lines; Seconds = $seconds
    }
}

# De volledige redenenlijst van de laatste probe-meting, uit het resultaat van de pipeline zelf (geen Run Command): alle redenen, de checks die
# onwaar waren en de velden die de probe meldt. Zonder geldige meting staat daar hoe vaak de VM onbereikbaar of ongeldig was.
function Get-ProbeDiagnoseLine {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Probe,

        [AllowNull()]
        [object] $Wait
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $counts = ''
    if ($null -ne $Wait) {
        $counts = " ($(Get-OptionalProperty -InputObject $Wait -Name 'Polls' -Default 0) metingen, $(Get-OptionalProperty -InputObject $Wait -Name 'Unreachable' -Default 0) onbereikbaar, $(Get-OptionalProperty -InputObject $Wait -Name 'Invalid' -Default 0) ongeldig)"
    }
    if ($null -eq $Probe) {
        $lines.Add("Probe, laatste geldige meting${counts}: er was geen geldige meting.")
        return @($lines)
    }
    $reasons = @($Probe.reasons)
    $falseChecks = @($Probe.checks.PSObject.Properties | Where-Object { $_.Value -eq $false } | ForEach-Object { $_.Name })
    $trueChecks = @($Probe.checks.PSObject.Properties | Where-Object { $_.Value -eq $true }).Count
    $lines.Add((ConvertTo-DiagnoseLine -Text "Probe, laatste geldige meting${counts}: ready=$(([string] $Probe.ready).ToLowerInvariant()); imageversie $(if ($Probe.imageVersion) { $Probe.imageVersion } else { '(leeg)' }); Windows-build $(if ($Probe.windowsBuild) { $Probe.windowsBuild } else { '(leeg)' }); profiel $(if ($Probe.profile) { $Probe.profile } else { '(leeg)' }); gemeten om $($Probe.time)"))
    $lines.Add((ConvertTo-DiagnoseLine -Text "Redenen van de probe, de volledige lijst ($($reasons.Count)): $(if ($reasons.Count -gt 0) { $reasons -join ', ' } else { 'geen' })" -MaxLength 600))
    $lines.Add((ConvertTo-DiagnoseLine -Text "Checks van de probe: $trueChecks waar, $($falseChecks.Count) onwaar$(if ($falseChecks.Count -gt 0) { ': ' + ($falseChecks -join ', ') } else { '' })" -MaxLength 600))
    return @($lines)
}

# De experimenten wijzigen een VM. Ze mogen alleen de test-VM van deze run raken: de resource group van de run (of de vaste bouwgroep, als de run die gebruikt)
# en een naam vm-risetest-N.
function Assert-ExperimentTarget {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $group = [string] $Session.ResourceGroup
    $property = $Session.PSObject.Properties['BuildResourceGroup']
    $fixed = if ($null -ne $property) { [string] $property.Value } else { '' }
    $isFixedGroup = $fixed -ne '' -and $group -ceq $fixed -and $group -cmatch $script:BuildResourceGroupPattern
    if ($group -notmatch '^rg-riseproof-image-[A-Za-z0-9-]+$' -and -not $isFixedGroup) {
        throw "Een experiment mag alleen in de resource group van de run draaien (rg-riseproof-image-... of de vaste bouwgroep van de run), niet in '$(Get-SafeName -Value $group)'."
    }
    if ([string] $Session.VmName -notmatch '^vm-risetest-[0-9]+$') {
        throw "Een experiment mag alleen een test-VM raken (vm-risetest-N), niet '$(Get-SafeName -Value ([string] $Session.VmName))'."
    }
}

# Het aantal minuten dat de run nog heeft, of $null zonder einde.
function Get-DiagnoseRemainingMinute {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    return (Get-RunRemainingMinutes -Clock $Session.Clock)
}

# Het oordeel van de eerste regel die Read-FirstBootState.ps1 geeft: missing (het bestand ontbreekt), success, failed of running (de staat), of unknown
# (niet te lezen of een regel die niet te duiden is).
function Get-FirstBootStateResult {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Line
    )

    $items = @($Line | Where-Object { $null -ne $_ })
    $first = if ($items.Count -gt 0) { [string] $items[0] } else { '' }
    if ($first -eq 'first-boot.json ontbreekt') {
        return 'missing'
    }
    $match = [regex]::Match($first, '^result=(success|failed|running)(?:\s|$)')
    if ($match.Success) {
        return $match.Groups[1].Value
    }
    return 'unknown'
}

# Bestaat state\first-boot.json volgens de eerste regel van Read-FirstBootState.ps1? Een regel 'niet te lezen' telt als nog niet: tijdens een
# herstart antwoordt de VM-agent eerst niet.
function Test-FirstBootStateAppeared {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Line
    )

    $items = @($Line | Where-Object { $null -ne $_ })
    $first = if ($items.Count -gt 0) { [string] $items[0] } else { '' }
    return [bool] ($first -and $first -ne 'first-boot.json ontbreekt' -and $first -notlike 'niet te lezen*')
}

# Het aantal pogingen (attempts=N) uit de eerste regel van Read-FirstBootState.ps1, of $null. first-boot.ps1 telt het op bij elke uitvoering: zo is te zien of een
# staat van een nieuwe uitvoering komt of nog van de vorige poging is.
function Get-FirstBootStateAttempt {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Line
    )

    $items = @($Line | Where-Object { $null -ne $_ })
    $first = if ($items.Count -gt 0) { [string] $items[0] } else { '' }
    $match = [regex]::Match($first, '\battempts=([0-9]{1,4})\b')
    if ($match.Success) {
        return [int] $match.Groups[1].Value
    }
    return $null
}

# Pollt of state\first-boot.json bestaat, met de bestaande leesopdracht (een korte Run Command). Met -UntilFinished wacht het tot de eerste start klaar
# is (result=success of result=failed): de overlay wil weten waar de eerste start met de nieuwe scripts strandt, en dat is zelden in de eerste regel. Met
# -MinimumAttempt telt een staat pas mee als het aantal pogingen daar minstens zo hoog is: een staat van de vorige poging bewijst niets over de nieuwe uitvoering.
# Appeared: de staat bestaat; Fresh: hij bestaat en is niet van de vorige poging.
function Wait-FirstBootStateAppear {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [int] $TimeoutMinutes,

        [switch] $UntilFinished,

        [int] $MinimumAttempt = 0
    )

    $isFresh = {
        param($Lines, $Minimum)
        if (-not (Test-FirstBootStateAppeared -Line $Lines)) { return $false }
        if ($Minimum -le 0) { return $true }
        $attempt = Get-FirstBootStateAttempt -Line $Lines
        return (($null -eq $attempt) -or ($attempt -ge $Minimum))
    }
    $poll = {
        param($Session, $UntilFinished, $MinimumAttempt, $IsFresh)
        $lines = @(Get-FirstBootStateLine -Session $Session)
        $done = [bool] (& $IsFresh $lines $MinimumAttempt)
        if ($done -and $UntilFinished) {
            $done = (Get-FirstBootStateResult -Line $lines) -in 'success', 'failed'
        }
        # De agent is te lang onbereikbaar (SafetyNet.Lib.ps1) en er loopt geen net: doorpollen kost alleen tijd.
        if (-not $done -and (Test-VmGuardGaveUp)) {
            $done = $true
        }
        [pscustomobject]@{ Done = $done; Value = $lines }
    }
    $wait = Invoke-WithPolling -Probe $poll -ProbeArgument @($Session, [bool] $UntilFinished, $MinimumAttempt, $isFresh) -TimeoutSeconds ($TimeoutMinutes * 60) `
        -IntervalSeconds $script:ExperimentPollSeconds -Sleep $Session.Sleep -Clock $Session.Clock
    $lines = @($wait.Value)
    return [pscustomobject]@{
        Appeared = (Test-FirstBootStateAppeared -Line $lines)
        Fresh = [bool] (& $isFresh $lines $MinimumAttempt)
        Result = (Get-FirstBootStateResult -Line $lines)
        Lines = $lines
        WaitedSeconds = $wait.WaitedSeconds
        GaveUp = (Test-VmGuardGaveUp)
    }
}

# B. Het herstart-experiment: az vm restart, wachten op de VM-agent, wachten tot state\first-boot.json bestaat, dan deel 12.
function Invoke-ExperimentRestart {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [string] $SinceUtc
    )

    Assert-ExperimentTarget -Session $Session
    $clock = $Session.Clock
    $started = & $clock
    $note = [System.Collections.Generic.List[string]]::new()
    $outcome = 'state-missing'
    $restartSeconds = $null
    $agentSeconds = $null
    $waitSeconds = $null
    $stateLines = @()
    $step = & $clock
    $restart = Restart-AzTestVm -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName
    $restartSeconds = [int] ((& $clock) - $step).TotalSeconds
    if (-not $restart.Success) {
        $outcome = 'restart-failed'
        $note.Add("de herstart mislukte: $(Get-ShortText -Text $restart.SafeError -MaxLength 200)")
    }
    else {
        $step = & $clock
        $agent = Wait-AzVmAgentReady -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -TimeoutMinutes $script:ExperimentAgentWaitMinutes `
            -Sleep $Session.Sleep -Clock $clock
        $agentSeconds = [int] ((& $clock) - $step).TotalSeconds
        if (-not $agent.Ready) {
            $outcome = 'agent-not-ready'
            $note.Add("de VM-agent was na $($script:ExperimentAgentWaitMinutes) minuten niet Ready (laatste status: $(Get-SafeName -Value ([string] $agent.Status)))")
        }
        else {
            $wait = Wait-FirstBootStateAppear -Session $Session -TimeoutMinutes $script:ExperimentRestartWaitMinutes
            $waitSeconds = $wait.WaitedSeconds
            $stateLines = @($wait.Lines)
            $outcome = if ($wait.Appeared) { 'state-appeared' } else { 'state-missing' }
            if ($wait.GaveUp) { $note.Add("de wachtlus stopte vroeg: $(Get-VmGuardGiveUpText)") }
        }
    }
    $reread = Invoke-DiagnosePart -Session $Session -Number $script:DiagnoseStateRead -SinceUtc $SinceUtc
    return [pscustomobject]@{
        Id = 'B'
        Title = 'Herstart-experiment'
        Did = 'az vm restart op de test-VM, wachten op de VM-agent (hoogstens ' + $script:ExperimentAgentWaitMinutes + ' minuten) en elke ' + $script:ExperimentPollSeconds + ' seconden lezen of state\first-boot.json bestaat (hoogstens ' + $script:ExperimentRestartWaitMinutes + ' minuten)'
        Outcome = $outcome
        Notes = @($note)
        RestartSeconds = $restartSeconds
        AgentSeconds = $agentSeconds
        WaitSeconds = $waitSeconds
        StateLines = @($stateLines)
        Reread = $reread
        Seconds = [int] ((& $clock) - $started).TotalSeconds
    }
}

# De taak RISE First Boot starten met runcommand\Start-FirstBootTask.ps1 (experiment C en D). Geeft Outcome 'started' of de reden waarom niet
# (run-command-failed, no-result-line, task-missing, start-failed), de regels van het script (ASCII, zonder ID's) en een Note. Met -StopFirst stopt het
# script eerst een uitvoering die nog loopt.
function Invoke-FirstBootTaskStart {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [string] $Description,

        [switch] $StopFirst
    )

    $scriptText = Get-RunCommandScriptText -Name $script:DiagnoseStartScriptName
    if ($StopFirst) {
        $scriptText = "`$RiseTaskStopFirst = `$true`n" + $scriptText
    }
    $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
        -ScriptText $scriptText -Description $Description
    if (-not $run.Success) {
        return [pscustomobject]@{ Outcome = 'run-command-failed'; Note = "de Run Command mislukte: $($run.Detail)"; Lines = @() }
    }
    $result = $null
    $startLines = @()
    foreach ($line in @($run.StdOut -split "`r?`n")) {
        $match = [regex]::Match($line, '^RISE-EXPERIMENT (\{.*\})\s*$')
        if ($match.Success) {
            try { $result = $match.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop } catch { $result = $null }
        }
        elseif ($line.Trim()) {
            $startLines += (ConvertTo-DiagnoseLine -Text $line)
        }
    }
    if ($null -eq $result) {
        return [pscustomobject]@{ Outcome = 'no-result-line'; Note = 'het script gaf geen geldige resultaatregel RISE-EXPERIMENT'; Lines = @($startLines) }
    }
    if ([string] (Get-OptionalProperty -InputObject $result -Name 'ok' -Default $false) -ne 'True') {
        $outcome = if ([string] (Get-OptionalProperty -InputObject $result -Name 'reason' -Default '') -eq 'task-missing') { 'task-missing' } else { 'start-failed' }
        return [pscustomobject]@{ Outcome = $outcome; Note = ''; Lines = @($startLines) }
    }
    return [pscustomobject]@{ Outcome = 'started'; Note = ''; Lines = @($startLines) }
}

# C. Het handmatig-experiment: Start-ScheduledTask via Run Command, wachten tot de staat bestaat, dan deel 12.
function Invoke-ExperimentManual {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [string] $SinceUtc
    )

    Assert-ExperimentTarget -Session $Session
    $clock = $Session.Clock
    $started = & $clock
    $note = [System.Collections.Generic.List[string]]::new()
    $outcome = 'state-missing'
    $waitSeconds = $null
    $stateLines = @()
    $start = Invoke-FirstBootTaskStart -Session $Session -Description 'experiment: de taak RISE First Boot handmatig starten'
    $startLines = @($start.Lines)
    if ($start.Outcome -ne 'started') {
        $outcome = $start.Outcome
        if ($start.Note) { $note.Add($start.Note) }
    }
    else {
        $wait = Wait-FirstBootStateAppear -Session $Session -TimeoutMinutes $script:ExperimentManualWaitMinutes
        $waitSeconds = $wait.WaitedSeconds
        $stateLines = @($wait.Lines)
        $outcome = if ($wait.Appeared) { 'state-appeared' } else { 'state-missing' }
        if ($wait.GaveUp) { $note.Add("de wachtlus stopte vroeg: $(Get-VmGuardGiveUpText)") }
    }
    $reread = Invoke-DiagnosePart -Session $Session -Number $script:DiagnoseStateRead -SinceUtc $SinceUtc
    return [pscustomobject]@{
        Id = 'C'
        Title = 'Handmatig-experiment'
        Did = 'Start-ScheduledTask -TaskName ''RISE First Boot'' via Run Command en elke ' + $script:ExperimentPollSeconds + ' seconden lezen of state\first-boot.json bestaat (hoogstens ' + $script:ExperimentManualWaitMinutes + ' minuten)'
        Outcome = $outcome
        Notes = @($note)
        StartLines = @($startLines)
        WaitSeconds = $waitSeconds
        StateLines = @($stateLines)
        Reread = $reread
        Seconds = [int] ((& $clock) - $started).TotalSeconds
    }
}

# D. De overlay van de payload (experiment, alleen met postBuild.payloadOverlay): de scripts uit de gecheckte commit over C:\RISE\probe.ps1 en
# C:\RISE\bin heen zetten (PayloadOverlay.Lib.ps1), de taak RISE First Boot opnieuw starten (een lopende uitvoering eerst stoppen), wachten tot de eerste
# start klaar is en de staat en de logboeken herlezen (de delen 12, 5 en 2, en deel 3 als de staat ontbreekt). Overlay is
# {RepositoryRoot, Files (de records van het manifest) en CommitSha}. Dit bewijst de scripts, NIET het image.
function Invoke-ExperimentOverlay {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [string] $SinceUtc,

        [Parameter(Mandatory)]
        [object] $Overlay,

        # De regels van Read-FirstBootState.ps1 voor het starten: hun aantal pogingen bepaalt wanneer een staat nieuw is.
        [AllowNull()]
        [AllowEmptyCollection()]
        [string[]] $StateBefore = @()
    )

    Assert-ExperimentTarget -Session $Session
    $clock = $Session.Clock
    $started = & $clock
    $note = [System.Collections.Generic.List[string]]::new()
    $outcome = 'state-missing'
    $package = $null
    $sent = $null
    $uploadSeconds = $null
    $waitSeconds = $null
    $startLines = @()
    $stateLines = @()
    $stateResult = 'missing'
    $commit = [string] (Get-OptionalProperty -InputObject $Overlay -Name 'CommitSha' -Default '')
    if ($commit -notmatch '^[0-9a-f]{40}$') {
        $commit = ''
    }
    # Bestond de staat al, dan moet een nieuwe uitvoering het aantal pogingen ophogen; anders is wat er staat van de vorige poging.
    $beforeAttempt = $null
    if (Test-FirstBootStateAppeared -Line @($StateBefore)) {
        $beforeAttempt = Get-FirstBootStateAttempt -Line @($StateBefore)
    }
    $minimumAttempt = if ($null -ne $beforeAttempt) { $beforeAttempt + 1 } else { 0 }
    $beforeLines = @(@($StateBefore) | Select-Object -First 1 | ForEach-Object { ConvertTo-DiagnoseLine -Text $_ })

    try {
        $package = New-PayloadOverlayPackage -RepositoryRoot ([string] $Overlay.RepositoryRoot) -File @($Overlay.Files)
    }
    catch {
        $outcome = 'package-failed'
        $note.Add("het pakket met de scripts kon niet worden gemaakt: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)")
    }
    if ($null -ne $package) {
        $step = & $clock
        $sent = Send-PayloadOverlay -Session $Session -Package $package
        $uploadSeconds = [int] ((& $clock) - $step).TotalSeconds
        if (-not $sent.Ok) {
            $outcome = 'overlay-failed'
            $note.Add("de scripts zijn niet neergezet: $($sent.Detail)")
        }
    }
    if ($null -ne $sent -and $sent.Ok) {
        $start = Invoke-FirstBootTaskStart -Session $Session -Description 'experiment: de taak RISE First Boot opnieuw starten met de scripts uit de repository' -StopFirst
        $startLines = @($start.Lines)
        if ($start.Outcome -ne 'started') {
            $outcome = $start.Outcome
            if ($start.Note) { $note.Add($start.Note) }
        }
        else {
            $wait = Wait-FirstBootStateAppear -Session $Session -TimeoutMinutes $script:ExperimentOverlayWaitMinutes -UntilFinished -MinimumAttempt $minimumAttempt
            $waitSeconds = $wait.WaitedSeconds
            $stateLines = @($wait.Lines)
            $stateResult = $wait.Result
            $outcome = if ($wait.Fresh) { 'state-appeared' } elseif ($wait.Appeared) { 'state-stale' } else { 'state-missing' }
            if ($wait.GaveUp) { $note.Add("de wachtlus stopte vroeg: $(Get-VmGuardGiveUpText)") }
        }
    }

    $rereads = [System.Collections.Generic.List[object]]::new()
    $numbers = @($script:DiagnoseStateRead, 5, 2)
    if ($outcome -in 'state-missing', 'state-stale') {
        $numbers += 3
    }
    foreach ($number in $numbers) {
        $left = Get-DiagnoseRemainingMinute -Session $Session
        if ($null -ne $left -and $left -lt $script:DiagnosePartMinimumMinutes) {
            $rereads.Add([pscustomobject]@{ Number = $number; Title = [string] $script:DiagnoseTitles[$number]; Ok = $false; Reason = 'overgeslagen'; Detail = 'niet gelezen: de tijd van de run is bijna op'; Empty = $false; Task = ''; State = ''; Lines = @(); Seconds = 0 })
            continue
        }
        $rereads.Add((Invoke-DiagnosePart -Session $Session -Number $number -SinceUtc $SinceUtc))
    }
    $packageInfo = $null
    if ($null -ne $package) {
        $packageInfo = [pscustomobject]@{ Files = @($package.Files).Count; Bytes = $package.TotalBytes; Chunks = @($package.Chunks).Count; Length = $package.Length }
    }
    $commitText = if ($commit) { $commit.Substring(0, 12) } else { 'onbekend' }
    return [pscustomobject]@{
        Id = 'D'
        Title = 'Overlay-experiment'
        Did = 'de scripts van de payload uit commit ' + $commitText + ' (C:\RISE\probe.ps1 en C:\RISE\bin, ook bin\lib) met Run Command over de scripts in het image gezet (gzip en base64 in stukken van hoogstens ' + $script:OverlayChunkChars + ' tekens, de SHA-256 per bestand uit het manifest op de runner en op de VM gecontroleerd), de taak RISE First Boot opnieuw gestart (een lopende uitvoering eerst gestopt) en elke ' + $script:ExperimentPollSeconds + ' seconden gelezen of state\first-boot.json bestaat en de eerste start klaar is (hoogstens ' + $script:ExperimentOverlayWaitMinutes + ' minuten)'
        Outcome = $outcome
        Notes = @($note)
        CommitSha = $commit
        Package = $packageInfo
        Sent = $sent
        UploadSeconds = $uploadSeconds
        StartLines = @($startLines)
        WaitSeconds = $waitSeconds
        StateBefore = @($beforeLines)
        StateLines = @($stateLines)
        StateResult = $stateResult
        Rereads = @($rereads)
        Seconds = [int] ((& $clock) - $started).TotalSeconds
    }
}

# De lezing van experiment D (de overlay): wat de uitkomst wel en niet bewijst. Het noemt het kader elke keer, zodat een geslaagde overlay nergens als een
# geslaagde test kan worden gelezen.
function Get-OverlayReadingText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Experiment
    )

    $banner = $script:OverlayBanner
    $minutes = if ($null -ne $Experiment.WaitSeconds) { Format-Minute -Seconds $Experiment.WaitSeconds } else { 'onbekend' }
    $commit = if ($Experiment.CommitSha) { " van commit $($Experiment.CommitSha.Substring(0, 12))" } else { '' }
    $text = switch ($Experiment.Outcome) {
        'package-failed' { 'het pakket met de scripts kon niet worden gemaakt, dus er is niets over het image gezet en niets gestart (zie de reden hierboven). Niet vastgesteld.' }
        'overlay-failed' { 'de scripts zijn niet (allemaal) neergezet op de test-VM (zie de reden hierboven); er is niets gestart. Niet vastgesteld wat de scripts doen.' }
        'task-missing' { 'de scripts zijn neergezet, maar de taak RISE First Boot bestaat niet op de test-VM (kandidaat 2: de taak ontbreekt of is verwijderd na sysprep). Er viel niets te starten.' }
        'state-appeared' {
            switch ($Experiment.StateResult) {
                'success' { "met de scripts$commit uit de repository meldt de eerste start result=success (na $minutes minuten wachten). Dat bewijst die scripts, NIET het image: het image bevat nog de oude scripts. Bouw een nieuwe versie om het image te bewijzen." }
                'failed' { "met de scripts$commit uit de repository schreef de eerste start zijn staat en meldde result=failed (na $minutes minuten wachten): dit is de volgende fout. De staat en de logboeken hieronder tonen de stap en de code. Het bewijst de scripts, NIET het image." }
                'running' { "met de scripts$commit uit de repository verscheen de staat, maar de eerste start was na $minutes minuten wachten nog niet klaar (result=running): het script draait nog of hangt. Zie de logboeken hieronder. Het bewijst de scripts, NIET het image." }
                default { "met de scripts$commit uit de repository verscheen de staat, maar het resultaat daarin is niet te lezen (zie de staat hieronder). Het bewijst de scripts, NIET het image." }
            }
        }
        'state-missing' { "de scripts$commit zijn neergezet en de taak is gestart, maar state\first-boot.json verscheen NIET binnen $minutes minuten: de taak start niet, of het script stierf voor het zijn staat schreef. Het plan van first-boot.ps1 (deel 3) en de logboeken (delen 5 en 2) geven de reden, voor zover ze iets tonen." }
        'state-stale' { "de scripts$commit zijn neergezet en de taak is gestart, maar de staat van de eerste start is na $minutes minuten NIET bijgewerkt (nog hetzelfde aantal pogingen als voor het starten): het nieuwe script schreef zijn staat niet, want de taak startte niet of het script stierf voor het zijn staat schreef. Wat er in de staat staat, is van de vorige poging en bewijst niets over deze scripts. Het plan van first-boot.ps1 (deel 3) en de logboeken (delen 5 en 2) geven de reden, voor zover ze iets tonen." }
        default { 'de scripts zijn neergezet, maar het starten van de taak mislukte (zie hierboven). Niet vastgesteld wat de scripts doen.' }
    }
    return "Experiment D ($banner): $text De test van de versie blijft mislukt, ook als de overlay slaagt."
}

# De lezing van de uitkomst, volgens de regels van de opdracht. Het is een lezing van deze ene meting, geen bewijs voor andere images of
# andere regio's; wat niet gemeten kon worden, staat er als niet vastgesteld.
function Get-DiagnoseReading {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Experiment,

        [Parameter(Mandatory)]
        [string] $Gate
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $d = @($Experiment | Where-Object { $_.Id -eq 'D' }) | Select-Object -First 1
    if ($null -ne $d) {
        $lines.Add((Get-OverlayReadingText -Experiment $d))
        return @($lines)
    }
    $b = @($Experiment | Where-Object { $_.Id -eq 'B' }) | Select-Object -First 1
    $c = @($Experiment | Where-Object { $_.Id -eq 'C' }) | Select-Object -First 1
    if ($null -ne $b -and $b.Outcome -eq 'state-appeared') {
        $lines.Add("De staat verscheen na de herstart (na $(Format-Minute -Seconds $b.WaitSeconds) minuten wachten): de BootTrigger werkt dus alleen bij een latere boot en niet bij de eerste boot van de test-VM. Kandidaat 1 is hiermee bevestigd (een meting op deze ene test-VM).")
    }
    elseif ($null -ne $c -and $c.Outcome -eq 'state-appeared') {
        $lines.Add("De staat verscheen niet na de herstart, wel na het handmatig starten (na $(Format-Minute -Seconds $c.WaitSeconds) minuten wachten): de taak zelf is goed, maar de trigger start hem niet. Kandidaat 1 is niet bevestigd door de herstart.")
    }
    elseif ($null -ne $c -and $c.Outcome -eq 'task-missing') {
        $lines.Add('De taak RISE First Boot bestaat niet op de test-VM: kandidaat 2 (de taak ontbreekt of is verwijderd na sysprep).')
    }
    elseif ($null -ne $c -and $c.Outcome -eq 'state-missing') {
        $lines.Add('De staat verscheen noch na de herstart noch na het handmatig starten: de taak of het script zelf is stuk. De uitvoer van first-boot.ps1 zonder -Apply (deel 3) en de logboeken (delen 5 tot en met 7 en 12) geven de reden, voor zover ze iets tonen.')
    }
    elseif ($null -ne $c -or $null -ne $b) {
        $lines.Add('De experimenten gaven geen uitkomst over de oorzaak: zie per experiment wat er mislukte. Niet vastgesteld.')
    }
    else {
        $lines.Add($Gate)
    }
    return @($lines)
}

# De hele diagnose. Geeft altijd een resultaat; Ran is false als er niets gelezen is (Skipped zegt waarom).
function Invoke-FirstBootDiagnosis {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [datetime] $DeployedUtc,

        [Parameter(Mandatory)]
        [string] $Stage,

        [string] $Failure = '',

        [AllowNull()]
        [object] $Wait = $null,

        [switch] $Experiments,

        # De overlay van de payload (experiment D): {RepositoryRoot, Files, CommitSha}. Alleen met -Experiments (mode test); zonder dit object draait D niet.
        [AllowNull()]
        [object] $Overlay = $null,

        # De regels van Read-FirstBootState.ps1 die de aanroeper al las (de eerste is result=...): D slaat over als de eerste start al result=success meldt.
        [AllowNull()]
        [AllowEmptyCollection()]
        [string[]] $StateLine = @()
    )

    $clock = $Session.Clock
    $started = & $clock
    $sinceUtc = $DeployedUtc.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
    $result = [ordered]@{
        Ran = $false
        Skipped = ''
        Stage = $Stage
        Failure = $Failure
        ExperimentsAllowed = [bool] $Experiments
        OverlayConfigured = ($null -ne $Overlay)
        ProbeLines = @()
        Parts = @()
        PartsSeconds = 0
        Logs = @()
        ExperimentGate = ''
        Experiments = @()
        Reading = @()
        Seconds = 0
    }
    try {
        $probe = if ($null -ne $Wait) { Get-OptionalProperty -InputObject $Wait -Name 'Probe' -Default $null } else { $null }
        $result.ProbeLines = @(Get-ProbeDiagnoseLine -Probe $probe -Wait $Wait)
        # Is de VM-agent te lang onbereikbaar (SafetyNet.Lib.ps1)? Dan duurt elk deel ruim 5 minuten en mislukt het toch: de diagnose slaat alles over.
        if (Test-VmGuardGaveUp) {
            $result.Skipped = "de diagnose is niet gedraaid: $(Get-VmGuardGiveUpText)"
            $result.Seconds = [int] ((& $clock) - $started).TotalSeconds
            return [pscustomobject]$result
        }
        $remaining = Get-DiagnoseRemainingMinute -Session $Session
        if ($null -ne $remaining -and $remaining -lt $script:DiagnoseMinimumMinutes) {
            $result.Skipped = "de diagnose is niet gedraaid: de run heeft nog $([int] [math]::Floor([math]::Max(0, $remaining))) minuten en de diagnose heeft er minstens $($script:DiagnoseMinimumMinutes) nodig"
            return [pscustomobject]$result
        }
        $result.Ran = $true

        # A. Lezen.
        $parts = [System.Collections.Generic.List[object]]::new()
        $failures = 0
        $stateSignal = ''
        $skipLogs = $false
        $partsStarted = & $clock
        $giveUpShown = $false
        foreach ($number in $script:DiagnoseOrder) {
            if (Test-VmGuardGaveUp) {
                # De agent werd tijdens de diagnose te lang onbereikbaar: de eerste overgeslagen regel noemt de reden, de rest verwijst ernaar.
                $reason = if ($giveUpShown) { 'niet gelezen: de VM-agent is onbereikbaar (zie het eerste deel dat niet gelezen is)' } else { "niet gelezen: $(Get-VmGuardGiveUpText)" }
                $giveUpShown = $true
                $parts.Add([pscustomobject]@{ Number = $number; Title = [string] $script:DiagnoseTitles[$number]; Ok = $false; Reason = 'overgeslagen'; Detail = $reason; Empty = $false; Task = ''; State = ''; Lines = @(); Seconds = 0 })
                continue
            }
            if ($failures -ge $script:DiagnoseMaxFailures) {
                $parts.Add([pscustomobject]@{ Number = $number; Title = [string] $script:DiagnoseTitles[$number]; Ok = $false; Reason = 'overgeslagen'; Detail = "niet gelezen: de VM antwoordde $($script:DiagnoseMaxFailures) keer achter elkaar niet"; Empty = $false; Task = ''; State = ''; Lines = @(); Seconds = 0 })
                continue
            }
            if ($skipLogs -and $number -in 6, 7) {
                $parts.Add([pscustomobject]@{ Number = $number; Title = [string] $script:DiagnoseTitles[$number]; Ok = $true; Reason = 'overgeslagen'; Detail = 'niet gelezen: er is geen logboek meer'; Empty = $true; Task = ''; State = ''; Lines = @(); Seconds = 0 })
                continue
            }
            $left = Get-DiagnoseRemainingMinute -Session $Session
            if ($null -ne $left -and $left -lt $script:DiagnosePartMinimumMinutes) {
                $parts.Add([pscustomobject]@{ Number = $number; Title = [string] $script:DiagnoseTitles[$number]; Ok = $false; Reason = 'overgeslagen'; Detail = 'niet gelezen: de tijd van de run is bijna op'; Empty = $false; Task = ''; State = ''; Lines = @(); Seconds = 0 })
                continue
            }
            $part = Invoke-DiagnosePart -Session $Session -Number $number -SinceUtc $sinceUtc
            Write-SafeLine "  diagnose deel $($part.Number): $(if ($part.Ok) { 'gelezen' } else { 'mislukt' }) ($($part.Seconds) s)"
            $parts.Add($part)
            if ($part.Reason -eq 'run-command') { $failures++ } else { $failures = 0 }
            if ($part.Ok -and $part.State) { $stateSignal = $part.State }
            if ($part.Ok -and $number -in 5, 6 -and $part.Empty) { $skipLogs = $true }
        }
        $result.Parts = @($parts)
        $result.PartsSeconds = [int] ((& $clock) - $partsStarted).TotalSeconds
        $answered = @($parts | Where-Object { $_.Ok -and $_.Reason -ne 'overgeslagen' }).Count -gt 0
        # De logboeken van de eerste start en van de kanarie op volle breedte, voordat een experiment de VM verandert.
        if ($answered) {
            $result.Logs = @(Read-DiagnoseLog -Session $Session)
        }

        # De poort voor de experimenten.
        if (-not $Experiments) {
            $result.ExperimentGate = 'Geen experimenten: ze draaien alleen in mode test. Deze lezing wijzigt niets aan de VM.'
        }
        elseif (-not $answered) {
            $result.ExperimentGate = 'Geen experimenten: de VM antwoordde niet op Run Command, dus er is niets gelezen om op te bouwen. Niet vastgesteld.'
        }
        elseif ($null -ne $Overlay) {
            # D: ook als de staat bestaat (de eerste start mislukte in een latere stap) en ook als hij ontbreekt. Alleen een eerste start die al result=success
            # meldt, is niets om over te zetten. D draait in plaats van B en C: die zouden de oude scripts nog eens proberen.
            $stateResult = Get-FirstBootStateResult -Line @($StateLine)
            $left = Get-DiagnoseRemainingMinute -Session $Session
            if ($stateResult -eq 'success') {
                $result.ExperimentGate = 'Geen overlay (experiment D): de staat van de eerste start zegt al result=success, dus er is niets over te zetten en niets opnieuw te starten.'
            }
            elseif ($null -ne $left -and $left -lt $script:ExperimentOverlayMinimumMinutes) {
                $result.ExperimentGate = "Geen overlay (experiment D): de run heeft nog $([int] [math]::Floor([math]::Max(0, $left))) minuten en experiment D heeft er minstens $($script:ExperimentOverlayMinimumMinutes) nodig."
            }
            else {
                $result.ExperimentGate = "postBuild.payloadOverlay staat aan: experiment D draait in plaats van B en C (staat van de eerste start: $(if ($stateResult -eq 'unknown') { 'niet vastgesteld' } else { "result=$stateResult" })), alleen op de test-VM van de run. $($script:OverlayBanner)."
                try {
                    $result.Experiments = @(Invoke-ExperimentOverlay -Session $Session -SinceUtc $sinceUtc -Overlay $Overlay -StateBefore @($StateLine))
                }
                catch {
                    $result.ExperimentGate += " Het experiment brak af: $(Get-ShortText -Text $_.Exception.Message -MaxLength 300)"
                }
            }
        }
        elseif ($stateSignal -eq 'present') {
            $result.ExperimentGate = 'Geen experimenten: state\first-boot.json bestaat, dus de taak draaide en het script schreef zijn staat. De oorzaak staat in de staat en de logboeken hierboven.'
        }
        elseif ($stateSignal -ne 'missing') {
            $result.ExperimentGate = 'Geen experimenten: niet vastgesteld of state\first-boot.json bestaat (de delen 4 en 12 gaven geen antwoord).'
        }
        else {
            $ran = [System.Collections.Generic.List[object]]::new()
            $left = Get-DiagnoseRemainingMinute -Session $Session
            if ($null -ne $left -and $left -lt $script:ExperimentRestartMinimumMinutes) {
                $result.ExperimentGate = "Geen experimenten: de run heeft nog $([int] [math]::Floor([math]::Max(0, $left))) minuten en het herstart-experiment heeft er minstens $($script:ExperimentRestartMinimumMinutes) nodig."
            }
            else {
                $result.ExperimentGate = 'state\first-boot.json ontbreekt: de experimenten B en C draaien, in die volgorde, alleen op de test-VM van de run.'
                try {
                    $b = Invoke-ExperimentRestart -Session $Session -SinceUtc $sinceUtc
                    $ran.Add($b)
                    if ($b.Outcome -ne 'state-appeared') {
                        $left = Get-DiagnoseRemainingMinute -Session $Session
                        if ($null -ne $left -and $left -lt $script:ExperimentManualMinimumMinutes) {
                            $result.ExperimentGate += " Experiment C is niet gedraaid: de run heeft nog $([int] [math]::Floor([math]::Max(0, $left))) minuten."
                        }
                        else {
                            $ran.Add((Invoke-ExperimentManual -Session $Session -SinceUtc $sinceUtc))
                        }
                    }
                }
                catch {
                    $result.ExperimentGate += " Een experiment brak af: $(Get-ShortText -Text $_.Exception.Message -MaxLength 300)"
                }
            }
            $result.Experiments = @($ran)
        }
        $result.Reading = @(Get-DiagnoseReading -Experiment @($result.Experiments) -Gate $result.ExperimentGate)
    }
    catch {
        $result.Skipped = "de diagnose brak af: $(Get-ShortText -Text $_.Exception.Message -MaxLength 300)"
    }
    $result.Seconds = [int] ((& $clock) - $started).TotalSeconds
    return [pscustomobject]$result
}

# De logboeken van $script:DiagnoseLogs op volle breedte, een na een, met Read-VmLogPages. Geeft per logboek een object (Ok, Rows, ...) en gooit nooit; te weinig tijd of een bewaker die opgaf geeft een object met de reden.
function Read-DiagnoseLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $reads = [System.Collections.Generic.List[object]]::new()
    foreach ($spec in @($script:DiagnoseLogs)) {
        $label = [string] $spec.File
        try {
            $left = Get-DiagnoseRemainingMinute -Session $Session
            if ($null -ne $left -and $left -lt $script:DiagnoseLogMinimumMinutes) {
                $reads.Add((New-LogPageResult -File $label -Filter ([string] $spec.Filter) -Label $spec.Label -Attempted $false -Skipped $true `
                            -Detail "niet gelezen: er zijn nog maar $([int] [math]::Floor([math]::Max(0.0, [double] $left))) minuten over en de logboeken hebben er minstens $($script:DiagnoseLogMinimumMinutes) nodig"))
                continue
            }
            $read = Read-VmLogPages -Session $Session -File $label -Filter ([string] $spec.Filter) -Tail ([int] $spec.Tail) -MaxPages ([int] $spec.MaxPages) -Label ([string] $spec.Label)
            Write-SafeLine "  diagnose logboek $($spec.Label): $(if ($read.Ok -and $read.Read) { "$(@($read.Rows).Count) regels gelezen in $($read.Pages) aanroep(en)" } else { 'niet gelezen' }) ($($read.Seconds) s)"
            $reads.Add($read)
        }
        catch {
            $reads.Add((New-LogPageResult -File $label -Filter ([string] $spec.Filter) -Label $spec.Label -Detail "het lezen brak af: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)"))
        }
    }
    return @($reads)
}

# --- De samenvatting ---

function ConvertTo-DiagnoseBlockLine {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [string[]] $Line
    )

    $out = [System.Collections.Generic.List[string]]::new()
    $out.Add('```text')
    foreach ($text in @($Line)) { $out.Add($text) }
    $out.Add('```')
    return @($out)
}

function ConvertTo-DiagnosePartLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Part
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $status = if ($Part.Reason -eq 'overgeslagen') { 'NIET GELEZEN' } elseif ($Part.Ok) { 'gelezen' } else { 'MISLUKT' }
    $lines.Add("Deel $($Part.Number), $($Part.Title) ($status, $($Part.Seconds) s):")
    $lines.Add('')
    if ($Part.Detail) {
        $lines.Add("$($Part.Detail)")
        $lines.Add('')
    }
    if (@($Part.Lines).Count -gt 0) {
        foreach ($line in @(ConvertTo-DiagnoseBlockLine -Line @($Part.Lines))) { $lines.Add($line) }
        $lines.Add('')
    }
    return @($lines)
}

function ConvertTo-OverlayExperimentLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Experiment
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("**$($Experiment.Id). $($Experiment.Title)** (experiment op de test-VM, die daarna wordt verwijderd), $(Format-Minute -Seconds $Experiment.Seconds) minuten:")
    $lines.Add('')
    $lines.Add("**$($script:OverlayBanner).** De test van de versie blijft mislukt, ook als de overlay slaagt.")
    $lines.Add('')
    $lines.Add("- Wat de pipeline deed: $($Experiment.Did).")
    if ($null -ne $Experiment.Package) {
        $lines.Add("- De scripts: $($Experiment.Package.Files) bestanden, $($Experiment.Package.Bytes) bytes, als gzip en base64 $($Experiment.Package.Length) tekens in $($Experiment.Package.Chunks) stukken.")
    }
    if ($null -ne $Experiment.Sent) {
        $sentText = if ($Experiment.Sent.Ok) {
            "gelukt in $(Format-Minute -Seconds $Experiment.UploadSeconds) minuten: $($Experiment.Sent.Changed) van $($Experiment.Sent.Files) bestanden zijn nieuw of gewijzigd ($($Experiment.Sent.Bytes) bytes in totaal)"
        }
        else {
            "MISLUKT na $(Format-Minute -Seconds $Experiment.UploadSeconds) minuten"
        }
        $lines.Add("- Naar de VM en neergezet: $sentText.")
        if (@($Experiment.Sent.Lines).Count -gt 0) {
            $lines.Add('')
            foreach ($line in @(ConvertTo-DiagnoseBlockLine -Line @($Experiment.Sent.Lines))) { $lines.Add($line) }
            $lines.Add('')
        }
    }
    foreach ($line in @($Experiment.StartLines)) { $lines.Add("- Uitvoer van het script: $line") }
    foreach ($note in @($Experiment.Notes)) { $lines.Add("- Let op: $note") }
    if (@($Experiment.StateBefore).Count -gt 0) {
        $before = @($Experiment.StateBefore)
        $explain = if (Test-FirstBootStateAppeared -Line $before) { 'het aantal pogingen laat zien of een staat daarna nieuw is' } else { 'elke staat daarna is nieuw' }
        $lines.Add("- De staat van de eerste start voor het starten ($explain): $($before[0])")
    }
    $waited = if ($null -ne $Experiment.WaitSeconds) { Format-Minute -Seconds $Experiment.WaitSeconds } else { '' }
    $text = switch ($Experiment.Outcome) {
        'state-appeared' { "state\first-boot.json VERSCHEEN na $waited minuten wachten; de eerste start meldt $(if ($Experiment.StateResult -in 'success', 'failed', 'running') { "result=$($Experiment.StateResult)" } else { 'een resultaat dat niet te lezen is' })" }
        'state-stale' { "state\first-boot.json bestond al en is NIET bijgewerkt$(if ($waited) { " binnen $waited minuten" } else { '' }) (nog hetzelfde aantal pogingen als voor het starten)" }
        'state-missing' { "state\first-boot.json verscheen NIET$(if ($waited) { " binnen $waited minuten" } else { '' })" }
        'task-missing' { 'de taak RISE First Boot bestaat niet, dus er viel niets te starten' }
        'start-failed' { 'het starten van de taak mislukte' }
        'run-command-failed' { 'een Run Command mislukte' }
        'overlay-failed' { 'de scripts zijn niet neergezet, dus er is niets gestart' }
        'package-failed' { 'het pakket kon niet worden gemaakt, dus er is niets neergezet en niets gestart' }
        default { "geen uitkomst ($($Experiment.Outcome))" }
    }
    $lines.Add("- Wat er verscheen: $text.")
    if (@($Experiment.StateLines).Count -gt 0) {
        $lines.Add('- De staat van de eerste start na het wachten:')
        $lines.Add('')
        foreach ($line in @(ConvertTo-DiagnoseBlockLine -Line @($Experiment.StateLines | ForEach-Object { ConvertTo-DiagnoseLine -Text $_ }))) { $lines.Add($line) }
    }
    $lines.Add('')
    $lines.Add('Herlezing na dit experiment:')
    $lines.Add('')
    foreach ($part in @($Experiment.Rereads)) {
        foreach ($line in @(ConvertTo-DiagnosePartLine -Part $part)) { $lines.Add($line) }
    }
    return @($lines)
}

function ConvertTo-ExperimentLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Experiment
    )

    if ($Experiment.Id -eq 'D') {
        return @(ConvertTo-OverlayExperimentLine -Experiment $Experiment)
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("**$($Experiment.Id). $($Experiment.Title)** (experiment op de test-VM, die daarna wordt verwijderd), $(Format-Minute -Seconds $Experiment.Seconds) minuten:")
    $lines.Add('')
    $lines.Add("- Wat de pipeline deed: $($Experiment.Did).")
    if ($Experiment.Id -eq 'B') {
        $lines.Add("- De herstart duurde $(if ($null -ne $Experiment.RestartSeconds) { "$(Format-Minute -Seconds $Experiment.RestartSeconds) minuten" } else { 'onbekend' }); de VM-agent was Ready na $(if ($null -ne $Experiment.AgentSeconds) { "$(Format-Minute -Seconds $Experiment.AgentSeconds) minuten" } else { '(niet gemeten)' }).")
    }
    foreach ($line in @(Get-OptionalProperty -InputObject $Experiment -Name 'StartLines' -Default @())) { $lines.Add("- Uitvoer van het script: $line") }
    foreach ($note in @($Experiment.Notes)) { $lines.Add("- Let op: $note") }
    $text = switch ($Experiment.Outcome) {
        'state-appeared' { "state\first-boot.json VERSCHEEN na $(Format-Minute -Seconds $Experiment.WaitSeconds) minuten wachten" }
        'state-missing' { "state\first-boot.json verscheen NIET$(if ($null -ne $Experiment.WaitSeconds) { " binnen $(Format-Minute -Seconds $Experiment.WaitSeconds) minuten" } else { '' })" }
        'task-missing' { 'de taak RISE First Boot bestaat niet, dus er viel niets te starten' }
        'start-failed' { 'het starten van de taak mislukte' }
        'restart-failed' { 'de herstart mislukte, dus er is niet gewacht op de staat' }
        'agent-not-ready' { 'de VM-agent kwam niet terug, dus er is niet gewacht op de staat' }
        'run-command-failed' { 'de Run Command mislukte' }
        default { "geen uitkomst ($($Experiment.Outcome))" }
    }
    $lines.Add("- Wat er verscheen: $text.")
    if (@($Experiment.StateLines).Count -gt 0) {
        $lines.Add('- De staat van de eerste start na het wachten:')
        $lines.Add('')
        foreach ($line in @(ConvertTo-DiagnoseBlockLine -Line @($Experiment.StateLines | ForEach-Object { ConvertTo-DiagnoseLine -Text $_ }))) { $lines.Add($line) }
    }
    $lines.Add('')
    $lines.Add('Herlezing na dit experiment:')
    $lines.Add('')
    foreach ($line in @(ConvertTo-DiagnosePartLine -Part $Experiment.Reread)) { $lines.Add($line) }
    return @($lines)
}

# De regels van de sectie Diagnose eerste start voor een test-VM.
function ConvertTo-DiagnoseSummaryLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Diagnose,

        [Parameter(Mandatory)]
        [int] $Index,

        [string] $Gallery = '',

        [string] $Region = ''
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("#### Test-VM $Index (gallery $Gallery, regio $Region)")
    $lines.Add('')
    $lines.Add("De test-VM kwam niet klaar in stap $($Diagnose.Stage). De pipeline las de VM voordat die werd verwijderd. De delen van A zijn ruw en ingekort tot wat in een Run Command past; de logboeken van de eerste start en de kanarie staan daarna op volle breedte (A2). ID's, namen van gebruikers en e-mailadressen zijn gemaskeerd.")
    if ($Diagnose.Failure) {
        $lines.Add('')
        $lines.Add("Fout: $($Diagnose.Failure)")
    }
    $lines.Add('')
    foreach ($line in @($Diagnose.ProbeLines)) { $lines.Add("- $line") }
    if (-not $Diagnose.Ran) {
        $lines.Add('')
        $lines.Add("- $($Diagnose.Skipped)")
        return @($lines)
    }
    $lines.Add('')
    $lines.Add("**A. Lezen, zonder wijziging** (alleen lezen; draait ook in mode build), $(@($Diagnose.Parts).Count) delen in $(Format-Minute -Seconds $Diagnose.PartsSeconds) minuten:")
    $lines.Add('')
    foreach ($part in @($Diagnose.Parts)) {
        foreach ($line in @(ConvertTo-DiagnosePartLine -Part $part)) { $lines.Add($line) }
    }
    # De logboeken op volle breedte (LogPages.Lib.ps1): de regels van de eerste start en van de kanarie zoals het logboek ze heeft, in een codeblok en niet ingekort tot wat in een deel van de VM past.
    $logs = @(Get-OptionalProperty -InputObject $Diagnose -Name 'Logs' -Default @())
    if ($logs.Count -gt 0) {
        $lines.Add('**A2. Logboeken op volle breedte** (first-boot.log en boot-canary.log, een Run Command per pagina, van het eind naar het begin, elke regel hoogstens 1200 tekens; de delen hierboven tonen dezelfde logboeken ingekort tot wat in een deel past):')
        $lines.Add('')
        foreach ($log in $logs) {
            foreach ($line in @(Get-LogPageSectionLine -Result $log -Title ([string] $log.Label) -Heading '#####')) { $lines.Add($line) }
        }
    }
    $lines.Add("Experimenten: $($Diagnose.ExperimentGate)")
    $lines.Add('')
    foreach ($experiment in @($Diagnose.Experiments)) {
        foreach ($line in @(ConvertTo-ExperimentLine -Experiment $experiment)) { $lines.Add($line) }
    }
    if (@($Diagnose.Reading).Count -gt 0) {
        $lines.Add('**Lezing** (volgens de regels van de opdracht; een meting van deze ene test-VM):')
        $lines.Add('')
        foreach ($line in @($Diagnose.Reading)) { $lines.Add("- $line") }
    }
    $lines.Add('')
    $lines.Add("Duur van de hele diagnose: $(Format-Minute -Seconds $Diagnose.Seconds) minuten.")
    return @($lines)
}

# Heeft experiment D (de overlay van de payload) op deze test-VM gedraaid? Dan telt de test van de versie nooit als geslaagd.
function Test-OverlayExperimentRan {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Result
    )

    if ($null -eq $Result) {
        return $false
    }
    $diagnose = Get-OptionalProperty -InputObject $Result -Name 'Diagnose' -Default $null
    if ($null -eq $diagnose) {
        return $false
    }
    return (@(@(Get-OptionalProperty -InputObject $diagnose -Name 'Experiments' -Default @()) | Where-Object { $_.Id -eq 'D' }).Count -gt 0)
}

# Wat de sectie Diagnose eerste start over een test-VM meldt: de volledige diagnose als er een draaide, anders een korte regel (de eerste start
# slaagde, of de VM bereikte de eerste start niet).
function Get-FirstBootDiagnoseSectionLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result
    )

    $diagnose = Get-OptionalProperty -InputObject $Result -Name 'Diagnose'
    if ($null -ne $diagnose) {
        return @(ConvertTo-DiagnoseSummaryLine -Diagnose $diagnose -Index $Result.Index -Gallery $Result.Gallery -Region $Result.Region)
    }
    $name = "Test-VM $($Result.Index) (gallery $($Result.Gallery), regio $($Result.Region))"
    if ((Get-OptionalProperty -InputObject $Result -Name 'FirstStart' -Default 'niet bereikt') -eq 'geslaagd') {
        return @("- ${name}: de eerste start slaagde; geen diagnose nodig.")
    }
    $entra = @(Get-EntraJoinSectionLine -Result $Result)
    if ($entra.Count -gt 0) {
        return @("- ${name}: de Entra-join mislukte (stap entra-join); de pipeline wachtte daarom niet op de eerste start en er is geen diagnose van de eerste start. De meting en het logboek van de extensie staan hieronder.", '') + $entra
    }
    return @("- ${name}: de test-VM bereikte de eerste start niet (mislukt in stap $($Result.Stage)); er is geen diagnose van de eerste start.")
}
