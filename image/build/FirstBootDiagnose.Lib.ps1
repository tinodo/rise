Set-StrictMode -Version Latest

# De diagnose van een eerste start die niet klaar kwam, op de test-VM, voordat die wordt verwijderd. Drie lagen:
#   A. Lezen (zonder wijziging): het script runcommand\Diagnose-FirstBoot.ps1 met Run Command, een keer per deel (elk deel past in de 4096 bytes
#      die Run Command teruggeeft), plus de laatste probe-meting van de pipeline zelf. Dit draait in elke mode.
#   B. Het herstart-experiment en C. het handmatig-experiment: alleen in mode test (de context heeft Experiments), alleen als state\first-boot.json
#      ontbreekt, alleen op de test-VM van de run (Assert-ExperimentTarget) en elk met een korte tijdsgrens. Na elk experiment draait deel 12, de
#      compacte herlezing van A. Een experiment wijzigt de test-VM; die wordt daarna verwijderd.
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
$script:ExperimentPollSeconds = 20
$script:DiagnoseMaxLinesPerPart = 60
$script:DiagnoseMaxLineLength = 230
$script:DiagnoseMaxFailures = 2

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

# De experimenten wijzigen een VM. Ze mogen alleen de test-VM van deze run raken: de resource group van de run en een naam vm-risetest-N.
function Assert-ExperimentTarget {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    if ([string] $Session.ResourceGroup -notmatch '^rg-riseproof-image-[A-Za-z0-9-]+$') {
        throw "Een experiment mag alleen in de resource group van de run draaien (rg-riseproof-image-...), niet in '$(Get-SafeName -Value ([string] $Session.ResourceGroup))'."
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

# Pollt of state\first-boot.json bestaat, met de bestaande leesopdracht (een korte Run Command). Een regel 'niet te lezen' telt als nog niet:
# tijdens een herstart antwoordt de VM-agent eerst niet.
function Wait-FirstBootStateAppear {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [int] $TimeoutMinutes
    )

    $poll = {
        param($Session)
        $lines = @(Get-FirstBootStateLine -Session $Session)
        $first = if ($lines.Count -gt 0) { [string] $lines[0] } else { '' }
        $appeared = [bool] ($first -and $first -ne 'first-boot.json ontbreekt' -and $first -notlike 'niet te lezen*')
        [pscustomobject]@{ Done = $appeared; Value = $lines }
    }
    $wait = Invoke-WithPolling -Probe $poll -ProbeArgument @($Session) -TimeoutSeconds ($TimeoutMinutes * 60) `
        -IntervalSeconds $script:ExperimentPollSeconds -Sleep $Session.Sleep -Clock $Session.Clock
    return [pscustomobject]@{ Appeared = (-not $wait.TimedOut); Lines = @($wait.Value); WaitedSeconds = $wait.WaitedSeconds }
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
    $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
        -ScriptText (Get-RunCommandScriptText -Name $script:DiagnoseStartScriptName) -Description 'experiment: de taak RISE First Boot handmatig starten'
    $startLines = @()
    if (-not $run.Success) {
        $outcome = 'run-command-failed'
        $note.Add("de Run Command mislukte: $($run.Detail)")
    }
    else {
        $result = $null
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
            $outcome = 'no-result-line'
            $note.Add('het script gaf geen geldige resultaatregel RISE-EXPERIMENT')
        }
        elseif ([string] (Get-OptionalProperty -InputObject $result -Name 'ok' -Default $false) -ne 'True') {
            $outcome = if ([string] (Get-OptionalProperty -InputObject $result -Name 'reason' -Default '') -eq 'task-missing') { 'task-missing' } else { 'start-failed' }
        }
        else {
            $wait = Wait-FirstBootStateAppear -Session $Session -TimeoutMinutes $script:ExperimentManualWaitMinutes
            $waitSeconds = $wait.WaitedSeconds
            $stateLines = @($wait.Lines)
            $outcome = if ($wait.Appeared) { 'state-appeared' } else { 'state-missing' }
        }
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

        [switch] $Experiments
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
        ProbeLines = @()
        Parts = @()
        PartsSeconds = 0
        ExperimentGate = ''
        Experiments = @()
        Reading = @()
        Seconds = 0
    }
    try {
        $probe = if ($null -ne $Wait) { Get-OptionalProperty -InputObject $Wait -Name 'Probe' -Default $null } else { $null }
        $result.ProbeLines = @(Get-ProbeDiagnoseLine -Probe $probe -Wait $Wait)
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
        foreach ($number in $script:DiagnoseOrder) {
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

        # De poort voor de experimenten.
        if (-not $Experiments) {
            $result.ExperimentGate = 'Geen experimenten: ze draaien alleen in mode test. Deze lezing wijzigt niets aan de VM.'
        }
        elseif (-not $answered) {
            $result.ExperimentGate = 'Geen experimenten: de VM antwoordde niet op Run Command, dus er is niets gelezen om op te bouwen. Niet vastgesteld.'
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

function ConvertTo-ExperimentLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Experiment
    )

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
    $lines.Add("De test-VM kwam niet klaar in stap $($Diagnose.Stage). De pipeline las de VM voordat die werd verwijderd. Alles is ruw en afgekapt; ID's, namen van gebruikers en e-mailadressen zijn gemaskeerd.")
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
