Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$buildRoot = Join-Path (Get-ImageRoot) 'build'
. (Join-Path $buildRoot 'Invoke-PostBuildTests.ps1')
. (Join-Path $buildRoot 'ImageManifest.Lib.ps1')

# De aanvalstest en het lezen van de firewall van de eerste start hebben eigen tests (Test-BuildAcceptance.ps1 en Test-BuildFirstBootFirewall.ps1); hier geven ze een vast antwoord,
# zodat de Run Commands van de nep-VM alleen die van de diagnose zijn (dit is de test van het tellen van de metingen).
function Invoke-AcceptanceRun {
    param([object] $Session)
    return [pscustomobject]@{ Valid = $true; Result = (ConvertFrom-AcceptanceOutput -Text (New-AcceptanceText)).Result; Problem = '' }
}

function Get-FirstBootFirewallReport {
    param([object] $Session)
    $parsed = ConvertFrom-FirstBootFirewallOutput -Text 'RISE-FIREWALLSTART {"ok":true,"firstBoot":"found","result":"success","failure":"","applyStatus":"success","applyCode":"applied","failedStep":"","failedCode":"","log":true,"selfCheck":"info","applied":true,"stepFailed":false,"expected":true,"expectedRules":31,"snapshot":false}'
    $outcome = Get-FirstBootFirewallOutcome -Data $parsed.Data
    return [pscustomobject]@{ Ok = $true; Detail = ''; Data = $parsed.Data; Lines = @(); Outcome = $outcome; SelfCheck = (Get-FirstBootFirewallSelfCheck -Data $parsed.Data -Outcome $outcome) }
}

# De diagnose van een eerste start die niet klaar komt (FirstBootDiagnose.Lib.ps1), met de echte teststap Invoke-PostBuildTests en een nep-az.
# Alles draait met een nep-az; er gaat niets naar Azure en alle wachttijden zijn nep. De nep-VM antwoordt op de delen van
# Diagnose-FirstBoot.ps1 (de echte scripts staan in Test-BuildDiagnoseFirstBoot.vm.ps1) en op de experimenten: de herstart (az vm restart), de taak
# starten (Start-FirstBootTask.ps1) en de overlay van de payload (experiment D: de stukken en het neerzetten; de echte scripts voor de VM staan in
# Test-BuildPayloadOverlay.ps1). Mode test is het enige dat de experimenten toestaat: de context heeft dan Experiments.

$subscription = '00000000-0000-0000-0000-000000000101'
$guid = '00000000-0000-0000-0000-000000000301'
$runGroup = 'rg-riseproof-image-1234567890'
$baseTime = [datetime]::Parse('2026-12-24T08:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
$mail = 'jan.jansen' + '@' + 'example.com'
$userFolder = 'C:\' + 'Users\' + 'jan.jansen' + '\AppData'
$sid = 'S-1-5-' + '21-1111111111-2222222222-3333333333-1001'

function Get-OptionValue {
    param([object[]] $Arguments, [string] $Name)
    $index = [array]::IndexOf(@($Arguments), $Name)
    if ($index -lt 0) { return $null }
    return $Arguments[$index + 1]
}

function New-Answer {
    param([string] $Json = '', [int] $ExitCode = 0, [string] $Error = '')
    return [pscustomobject]@{
        ExitCode = $ExitCode
        StdOut = $(if ($Json) { @($Json) } else { @() })
        StdErr = $(if ($Error) { @($Error) } else { @() })
    }
}

function New-RunCommandAnswer {
    param([string] $StdOut = '', [string] $StdErr = '')
    $document = [ordered]@{
        value = @(
            [ordered]@{ code = 'ComponentStatus/StdOut/succeeded'; level = 'Info'; displayStatus = 'Provisioning succeeded'; message = $StdOut; time = $null },
            [ordered]@{ code = 'ComponentStatus/StdErr/succeeded'; level = 'Info'; displayStatus = 'Provisioning succeeded'; message = $StdErr; time = $null })
    }
    return New-Answer -Json ($document | ConvertTo-Json -Depth 5 -Compress)
}

function New-ProbeText {
    param([bool] $Ready, [string[]] $Reasons = @())
    $document = [ordered]@{
        schema = 1
        ready = $Ready
        imageVersion = '2026.12.1'
        windowsBuild = '26200.1234'
        profile = 'posttest'
        reasons = @($Reasons)
        checks = [ordered]@{ firstBootCompleted = ($Reasons -notcontains 'first-boot-incomplete'); rebootDone = ($Reasons -notcontains 'reboot-pending'); captureLeftoverProfile = $true; buildMarkerAbsent = $true; xamlFixPresent = $true }
        time = '2026-12-24T08:30:00Z'
    }
    return ($document | ConvertTo-Json -Depth 5 -Compress)
}

function New-AcceptanceText {
    $results = [ordered]@{ 'ctl-run' = 'allowed'; 'ctl-write' = 'allowed'; cmd = 'blocked'; powershell = 'blocked'; 'exe-temp' = 'blocked'; 'net-internet' = 'blocked'; wsl = 'absent' }
    return ([ordered]@{ schema = 1; pass = $true; setup = 'ok'; cleanup = $true; time = '2026-12-24T08:40:00Z'; results = $results; unexpected = @() } | ConvertTo-Json -Depth 5 -Compress)
}

# Is state\first-boot.json er voor de nep-VM? Alleen als de opties het zeggen, en na een herstart of het starten van de taak pas na een aantal metingen.
function Test-FakeStateVisible {
    $fake = $script:Fake
    $o = $fake.Options
    if ($o.StateAlreadyPresent) { return $true }
    if ($fake.ManualStarted -and $o.StateAppearsAfterManual -and $fake.StatePollsAfterManual -ge $o.PollsBeforeAppearing) { return $true }
    if ($fake.Restarted -and $o.StateAppearsAfterRestart -and $fake.StatePollsAfterRestart -ge $o.PollsBeforeAppearing) { return $true }
    return $false
}

# Het antwoord van een deel van Diagnose-FirstBoot.ps1 zoals de echte script het geeft: regels en een resultaatregel.
function New-DiagnoseAnswer {
    param([int] $Number)

    $o = $script:Fake.Options
    $lines = @()
    $extra = ''
    $empty = $false
    switch ($Number) {
        1 { $lines = @('BASIS computer vm-risetest-1; nu 2026-12-24 08:20:00Z; opgestart 2026-12-24 08:05:00Z; uptime 0 d 00:15:00', 'BASIS markering state\build-vm.marker: nee') }
        2 { $lines = @('TAAK RISE First Boot: gevonden via Get-ScheduledTask; staat Ready'); $extra = ',"task":"' + $(if ($o.TaskMissing) { 'missing' } else { 'found' }) + '"' }
        3 { $lines = @('PLAN afsluitcode: 0; uitvoer en fouten, de eerste 40 regels van 2', '| Plan voor first-boot.ps1') }
        4 { $lines = @('RISE C:\RISE: 5 onderdelen'); $extra = ',"state":"' + $(if (Test-FakeStateVisible) { 'present' } else { 'missing' }) + '"' }
        5 { $lines = @('LOG 1: first-boot.log, 900 bytes') + @($o.LogLines); $empty = ($o.LogCount -lt 1) }
        6 { $lines = @('LOG 2: apply-profile.log'); $empty = ($o.LogCount -lt 2) }
        7 { $lines = @('LOG 3: x.log'); $empty = ($o.LogCount -lt 3) }
        8 { $lines = @('FOUTEN System: geen fouten in het laatste uur') }
        9 { $lines = @('POWERSHELL Microsoft-Windows-PowerShell/Operational: UIT of niet aanwezig; geen gebeurtenissen') }
        10 { $lines = @('OPSTARTEN sinds de uitrol van de VM (2026-12-24 08:00:00Z): Event 12 (Kernel-General, het besturingssysteem startte) x1', 'PSKLASSIEK geen gebeurtenis 400 of 403 met first-boot.ps1 en -Apply: in dit logboek staat geen start van de taak') }
        11 { $lines = @('LIJST bin: 3 onderdelen') }
        12 {
            $visible = Test-FakeStateVisible
            $lines = @($(if ($visible) { 'STAAT first-boot.json: AANWEZIG, 251 bytes' } else { 'STAAT first-boot.json: ONTBREEKT' }), 'TAAK RISE First Boot: gevonden via Get-ScheduledTask; staat Ready')
            $extra = ',"state":"' + $(if ($visible) { 'present' } else { 'missing' }) + '","task":"' + $(if ($o.TaskMissing) { 'missing' } else { 'found' }) + '"'
        }
    }
    if ($o.PartLines.ContainsKey($Number)) { $lines = @($o.PartLines[$Number]) }
    $emptyText = if ($empty) { 'true' } else { 'false' }
    return ((@($lines) + ('RISE-DIAGNOSE {"ok":true,"part":' + $Number + ',"empty":' + $emptyText + $extra + '}')) -join "`n")
}

function Set-FakeAz {
    param([hashtable] $Option = @{})

    $defaults = @{
        FirstStartOk = $false
        StateAlreadyPresent = $false
        StateAppearsAfterRestart = $false
        StateAppearsAfterManual = $false
        PollsBeforeAppearing = 2
        TaskMissing = $false
        StartFails = $false
        RestartFails = $false
        FailRunCommandsAfterRestart = 0
        FailDiagnoseParts = $false
        LogCount = 1
        LogLines = @()
        PartLines = @{}
        DeleteFails = $false
        ExistingStateLine = ''
        FinalStateLine = ''
        RunningPolls = 0
        ChunkFailsAt = -1
        ChunkFailsOnce = $false
        ApplyRefuses = ''
        OverlayUnchanged = @()
        TaskRunningBeforeStart = $false
        StateNeverUpdates = $false
        ApplyFailsOnce = $false
        ApplyFailsAlways = $false
    }
    foreach ($key in $Option.Keys) { $defaults[$key] = $Option[$key] }
    Clear-AzDeploymentValidation
    $script:Calls = [System.Collections.Generic.List[string]]::new()
    $script:CallArgs = [System.Collections.Generic.List[object]]::new()
    $script:Fake = [pscustomobject]@{
        Options = $defaults
        AgentPolls = 0
        Restarts = 0
        Restarted = $false
        ManualStarted = $false
        StatePollsAfterRestart = 0
        StatePollsAfterManual = 0
        RunCommandsAfterRestart = 0
        ScriptTexts = [System.Collections.Generic.List[string]]::new()
        Passwords = [System.Collections.Generic.List[string]]::new()
        Deleted = 0
        VmExists = $false
        OverlayChunks = @{}
        ChunkFailedOnce = $false
        ApplyFailedOnce = $false
        OverlayApplied = $false
        OverlayFiles = @()
        StopFirstUsed = $false
    }
    Set-AzSafeRunner -Runner {
        param($Arguments)
        $words = @($Arguments | Where-Object { $_ -notlike '-*' } | Select-Object -First 3)
        $command = if ($words.Count -ge 3 -and $words[0] -in 'deployment', 'image', 'sig') { $words -join ' ' } else { ($words | Select-Object -First 2) -join ' ' }
        $script:Calls.Add($command)
        $script:CallArgs.Add(@($Arguments))
        $answer = Invoke-FakeCommand -Command $command -Arguments @($Arguments)
        if ($null -eq $answer) { $answer = [pscustomobject]@{ ExitCode = 0; StdOut = @(); StdErr = @() } }
        $answer
    }
}

function Invoke-FakeCommand {
    param([string] $Command, [object[]] $Arguments)

    $fake = $script:Fake
    $o = $fake.Options
    switch ($Command) {
        'sig image-version show' {
            $summary = @([ordered]@{ region = 'West Europe'; state = 'Completed'; details = ''; progress = 100 })
            return New-Answer -Json ([ordered]@{ provisioningState = 'Succeeded'; replicationStatus = [ordered]@{ aggregatedState = 'Completed'; summary = $summary } } | ConvertTo-Json -Depth 5 -Compress)
        }
        'deployment group validate' {
            $file = ([string] (Get-OptionValue -Arguments $Arguments -Name '--parameters')).TrimStart('@')
            $parameters = (Get-Content -LiteralPath $file -Raw | ConvertFrom-Json).parameters
            if ($parameters.PSObject.Properties['adminPassword'] -and -not $fake.Passwords.Contains([string] $parameters.adminPassword.value)) { $fake.Passwords.Add([string] $parameters.adminPassword.value) }
            return $null
        }
        'deployment group create' {
            $file = ([string] (Get-OptionValue -Arguments $Arguments -Name '--parameters')).TrimStart('@')
            $parameters = (Get-Content -LiteralPath $file -Raw | ConvertFrom-Json).parameters
            if ($parameters.PSObject.Properties['adminPassword']) { $fake.VmExists = $true }
            return $null
        }
        'vm get-instance-view' {
            $fake.AgentPolls++
            return New-Answer -Json $(if ($fake.AgentPolls -gt 1) { 'Ready' } else { 'Not Ready' })
        }
        'vm restart' {
            $fake.Restarts++
            if ($o.RestartFails) { return New-Answer -ExitCode 1 -Error 'ERROR: (Conflict) herstart mislukt' }
            $fake.Restarted = $true
            $fake.AgentPolls = 0
            return $null
        }
        'vm delete' {
            if ($o.DeleteFails) { return New-Answer -ExitCode 1 -Error 'ERROR: (Conflict) de VM is bezig' }
            $fake.VmExists = $false
            $fake.Deleted++
            return $null
        }
        'vm run-command' {
            $scriptFile = ([string] (Get-OptionValue -Arguments $Arguments -Name '--scripts')).TrimStart('@')
            $text = Get-Content -LiteralPath $scriptFile -Raw
            # De meting van de Entra-join (voor de eerste start) staat buiten de lijst met scripts en buiten de tellingen van deze test.
            if ($text -match 'RISE-ENTRA \{') { return New-RunCommandAnswer -StdOut 'RISE-ENTRA {"azureAdJoined":"YES","domainJoined":"NO"}' }
            $fake.ScriptTexts.Add($text)
            $trimmed = $text.Trim()
            if ($fake.Restarted) {
                $fake.RunCommandsAfterRestart++
                if ($fake.RunCommandsAfterRestart -le $o.FailRunCommandsAfterRestart) { return New-Answer -ExitCode 1 -Error 'ERROR: (VMAgentStatusCommunicationError) de VM-agent antwoordt niet' }
            }
            if ($trimmed -eq 'C:\RISE\probe.ps1') {
                if ($o.FirstStartOk) { return New-RunCommandAnswer -StdOut (New-ProbeText -Ready $true) }
                return New-RunCommandAnswer -StdOut (New-ProbeText -Ready $false -Reasons @('first-boot-incomplete'))
            }
            if ($text -match 'RiseDiagnosePart = (\d+)') {
                if ($o.FailDiagnoseParts) { return New-Answer -ExitCode 1 -Error "ERROR: (Conflict) Run command extension execution is in progress. Correlation $guid" }
                return New-RunCommandAnswer -StdOut (New-DiagnoseAnswer -Number ([int] $Matches[1]))
            }
            # De overlay van de payload (experiment D): de stukken en het neerzetten, zoals de echte scripts voor de VM ze beantwoorden.
            if ($text -match '(?s)\A\$RiseOverlayIndex = (\d+)\r?\n\$RiseOverlayData = ''([^'']*)''') {
                $index = [int] $Matches[1]
                $data = $Matches[2]
                if ($index -eq [int] $o.ChunkFailsAt) { return New-Answer -ExitCode 1 -Error "ERROR: (Conflict) Run command extension execution is in progress. Correlation $guid" }
                if ($o.ChunkFailsOnce -and $index -eq 1 -and -not $fake.ChunkFailedOnce) {
                    $fake.ChunkFailedOnce = $true
                    return New-Answer -ExitCode 1 -Error 'ERROR: (VMAgentStatusCommunicationError) de VM-agent antwoordt niet'
                }
                $fake.OverlayChunks[$index] = $data
                return New-RunCommandAnswer -StdOut ('RISE-OVERLAY-CHUNK {"ok":true,"index":' + $index + ',"length":' + $data.Length + '}')
            }
            if ($text -match '(?s)\A\$RiseOverlayChunks = (\d+)\r?\n\$RiseOverlayLength = (\d+)\r?\n\$RiseOverlaySha256 = ''([0-9a-f]{64})''') {
                $count = [int] $Matches[1]
                $length = [int] $Matches[2]
                $sha = $Matches[3]
                if ($o.ApplyFailsAlways) { return New-Answer -ExitCode 1 -Error "ERROR: (Conflict) Run command extension execution is in progress. Correlation $guid" }
                if ($o.ApplyFailsOnce -and -not $fake.ApplyFailedOnce) {
                    $fake.ApplyFailedOnce = $true
                    return New-Answer -ExitCode 1 -Error 'ERROR: (VMAgentStatusCommunicationError) de VM-agent antwoordt niet'
                }
                if ($o.ApplyRefuses) { return New-RunCommandAnswer -StdOut ('RISE-OVERLAY {"ok":false,"reason":"' + $o.ApplyRefuses + '"}') }
                $parts = [System.Collections.Generic.List[string]]::new()
                for ($i = 0; $i -lt $count; $i++) {
                    if (-not $fake.OverlayChunks.ContainsKey($i)) { return New-RunCommandAnswer -StdOut 'RISE-OVERLAY {"ok":false,"reason":"chunk-missing"}' }
                    $parts.Add([string] $fake.OverlayChunks[$i])
                }
                $joined = $parts -join ''
                if ($joined.Length -ne $length) { return New-RunCommandAnswer -StdOut 'RISE-OVERLAY {"ok":false,"reason":"length"}' }
                if ((Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($joined))) -ne $sha) { return New-RunCommandAnswer -StdOut 'RISE-OVERLAY {"ok":false,"reason":"sha256"}' }
                $statusLines = [System.Collections.Generic.List[string]]::new()
                $changed = 0
                $total = 0
                $names = [System.Collections.Generic.List[string]]::new()
                foreach ($entry in $joined.Split('~')) {
                    if (-not $entry) { continue }
                    $fields = $entry.Split('|')
                    $status = if (@($o.OverlayUnchanged) -contains $fields[0]) { 'ongewijzigd' } else { 'gewijzigd' }
                    if ($status -ne 'ongewijzigd') { $changed++ }
                    $total += [int] $fields[2]
                    $names.Add($fields[0])
                    $statusLines.Add('OVERLAY ' + $fields[0] + ' ' + $status + ' ' + $fields[2] + ' bytes sha256 ' + $fields[1].Substring(0, 12))
                }
                $fake.OverlayApplied = $true
                $fake.OverlayFiles = @($names)
                return New-RunCommandAnswer -StdOut ((@($statusLines) + ('RISE-OVERLAY {"ok":true,"files":' + $names.Count + ',"changed":' + $changed + ',"bytes":' + $total + '}')) -join "`n")
            }
            if ($text -match 'RISE-EXPERIMENT') {
                if ($text -match '(?m)^\$RiseTaskStopFirst = \$true') { $fake.StopFirstUsed = $true }
                if ($o.TaskMissing) { return New-RunCommandAnswer -StdOut "TAAK RISE First Boot: NIET GEVONDEN, dus niet te starten`nRISE-EXPERIMENT {`"ok`":false,`"reason`":`"task-missing`"}" }
                if ($o.StartFails) { return New-RunCommandAnswer -StdOut "Het starten van de taak mislukte: toegang geweigerd`nRISE-EXPERIMENT {`"ok`":false,`"reason`":`"start-failed`"}" }
                $fake.ManualStarted = $true
                $running = if ($o.TaskRunningBeforeStart -and $fake.StopFirstUsed) { "TAAK draaide nog (de oude uitvoering): stoppen gelukt; staat nu Ready`n" } else { '' }
                return New-RunCommandAnswer -StdOut "TAAK RISE First Boot voor het starten: staat $(if ($running) { 'Running' } else { 'Ready' }); laatste resultaat 0x00041303`n${running}Start-ScheduledTask: gelukt`nTAAK 5 seconden na het starten: staat Running; laatste resultaat 0x00041301`nRISE-EXPERIMENT {`"ok`":true,`"started`":true}"
            }
            if ($text -match 'first-boot\.json') {
                if ($fake.ManualStarted) { $fake.StatePollsAfterManual++ } elseif ($fake.Restarted) { $fake.StatePollsAfterRestart++ }
                if (Test-FakeStateVisible) {
                    $stateLine = 'result=running failure= attempts=1 pendingReboot=False'
                    if ($fake.ManualStarted -and $o.StateNeverUpdates) {
                        # De nieuwe uitvoering schrijft niets: de staat blijft die van de vorige poging.
                        $stateLine = $o.ExistingStateLine
                    }
                    elseif ($fake.ManualStarted) {
                        if ($o.FinalStateLine -and $fake.StatePollsAfterManual -gt ([int] $o.PollsBeforeAppearing + [int] $o.RunningPolls)) { $stateLine = $o.FinalStateLine }
                    }
                    elseif ($o.StateAlreadyPresent -and $o.ExistingStateLine) { $stateLine = $o.ExistingStateLine }
                    return New-RunCommandAnswer -StdOut "$stateLine`nstap entra-join=running () 2026-12-24T08:20:00Z"
                }
                return New-RunCommandAnswer -StdOut 'first-boot.json ontbreekt'
            }
            return New-RunCommandAnswer -StdOut ''
        }
        default { return $null }
    }
}

function Invoke-Capture {
    param([scriptblock] $Action)

    $lines = [System.Collections.Generic.List[string]]::new()
    $failure = ''
    $value = $null
    try {
        $value = & $Action *>&1 | ForEach-Object {
            if ($_ -is [System.Management.Automation.InformationRecord] -or $_ -is [string]) { $lines.Add($_.ToString()) } else { $_ }
        }
    }
    catch {
        $failure = $_.Exception.Message
    }
    return [pscustomobject]@{ Output = ($lines -join "`n"); Error = $failure; Value = $value }
}

function New-HookContext {
    param([string] $Name, [switch] $Experiments, [int] $FirstBootMinutes = 10, [switch] $Overlay, [object] $OverlayData = $null, [switch] $ConfigOverlay)

    $config = Read-ImageConfig -Path 'image/config/rise-test.json'
    $config.postBuild.enabled = $true
    $config.postBuild | Add-Member -NotePropertyName firstBootTimeoutMinutes -NotePropertyValue $FirstBootMinutes -Force
    if ($Overlay -or $ConfigOverlay) {
        $config.postBuild | Add-Member -NotePropertyName payloadOverlay -NotePropertyValue $true -Force
    }
    $directory = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path $directory | Out-Null
    $template = Join-Path $directory 'test-vm.json'
    [IO.File]::WriteAllText($template, '{}')
    $script:Now = $baseTime
    $context = [ordered]@{
        Config = $config
        ImageVersion = '2026.12.1'
        Versions = @([pscustomobject]@{ Gallery = 'rise_exam_primary'; ResourceGroup = 'rg-rise-gallery-primary'; Version = '2026.12.1'; State = 'Succeeded'; Ok = $true })
        WorkDirectory = $directory
        RepositoryRoot = (Get-RepositoryRoot)
        RunId = '1234567890'
        RunResourceGroup = $runGroup
        RunTags = [ordered]@{ 'rise-owner' = 'rise'; workload = 'rise'; 'rise-run' = '1234567890'; 'rise-created-utc' = '2026-12-24T08:00:00Z' }
        TestVmTemplate = $template
        TestVmSink = [System.Collections.Generic.List[object]]::new()
        Sleep = { param($Seconds) $script:Now = $script:Now.AddSeconds($Seconds) }
        Clock = { $script:Now = $script:Now.AddSeconds(1); $script:Now }
    }
    if ($Experiments) { $context['Experiments'] = $true }
    if ($Overlay -and $null -eq $OverlayData) { $OverlayData = Get-OverlayData }
    if ($null -ne $OverlayData) { $context['PayloadOverlay'] = $OverlayData }
    return [pscustomobject]$context
}

# De bestanden van de payload zoals de orchestrator ze aan de teststap geeft in mode test (het manifest van de gecheckte commit).
$script:OverlayManifest = $null
function Get-OverlayData {
    if ($null -eq $script:OverlayManifest) {
        $script:OverlayManifest = New-ImageManifest -RepositoryRoot (Get-RepositoryRoot) -CommitSha ('a' * 40) -GeneratedUtc $baseTime
    }
    return [pscustomobject]@{ RepositoryRoot = (Get-RepositoryRoot); Files = @($script:OverlayManifest.Files); CommitSha = ('a' * 40) }
}

# Waar de eerste Run Command met dit patroon in de scripttekst voorkomt (de volgorde van de nep-VM), of -1.
function Get-ScriptIndex {
    param([string] $Pattern, [int] $Start = 0)
    for ($i = $Start; $i -lt $script:Fake.ScriptTexts.Count; $i++) {
        if ($script:Fake.ScriptTexts[$i] -match $Pattern) { return $i }
    }
    return -1
}

# De diagnose-Run Commands in de volgorde waarin ze draaiden, als lijst van deelnummers.
function Get-DiagnoseOrder {
    return @($script:Fake.ScriptTexts | Where-Object { $_ -match 'RiseDiagnosePart = (\d+)' } | ForEach-Object { [int] [regex]::Match($_, 'RiseDiagnosePart = (\d+)').Groups[1].Value })
}

function Get-CallPosition {
    param([string] $Command)
    return $script:Calls.IndexOf($Command)
}

$work = New-TestWorkspace
$previousSubscription = $env:AZURE_SUBSCRIPTION_ID
$env:AZURE_SUBSCRIPTION_ID = $subscription
try {
    Invoke-ImageTest -Name 'Uitvoer van een deel: de resultaatregel, de velden task en state, de regels ingekort en zonder ID''s, namen en backticks' -Action {
        $good = ConvertFrom-DiagnoseOutput -Text "regel een`nregel twee`nRISE-DIAGNOSE {`"ok`":true,`"part`":12,`"empty`":false,`"state`":`"missing`",`"task`":`"found`"}"
        Assert-True ($good.Valid -and $good.Ok -and -not $good.Empty) 'een geldig deel'
        Assert-Equal 'missing' $good.State 'het veld state'
        Assert-Equal 'found' $good.Task 'het veld task'
        Assert-Equal 2 $good.Lines.Count 'twee regels voor de resultaatregel'
        $noResult = ConvertFrom-DiagnoseOutput -Text "alleen regels`nzonder resultaat"
        Assert-True (-not $noResult.Valid -and -not $noResult.Ok -and $noResult.Reason -eq 'no-result-line') 'zonder resultaatregel is het deel mislukt'
        $broken = ConvertFrom-DiagnoseOutput -Text "RISE-DIAGNOSE {niet json}"
        Assert-True (-not $broken.Valid) 'een resultaatregel die geen JSON is, telt niet'
        $failed = ConvertFrom-DiagnoseOutput -Text 'RISE-DIAGNOSE {"ok":false,"reason":"part-unknown","part":99}'
        Assert-True ($failed.Valid -and -not $failed.Ok -and $failed.Reason -eq 'part-unknown') 'een deel dat zelf ok false meldt'
        $empty = ConvertFrom-DiagnoseOutput -Text 'RISE-DIAGNOSE {"ok":true,"part":6,"empty":true}'
        Assert-True ($empty.Empty -and $empty.Lines.Count -eq 0) 'empty en geen regels'
        $many = ConvertFrom-DiagnoseOutput -Text ((1..200 | ForEach-Object { 'regel ' + $_ + ' ' + ('x' * 400) }) -join "`n")
        Assert-True ($many.Lines.Count -eq 60 -and @($many.Lines | Where-Object { $_.Length -gt 230 }).Count -eq 0) 'hoogstens 60 regels van hoogstens 230 tekens'
        $dirty = ConvertTo-DiagnoseLine -Text ("GUID $guid sid $sid pad $userFolder mail $mail account riseadmin en risebuilder; backtick " + [string] [char] 96 + "x en " + [string] [char] 233)
        foreach ($secret in $guid, $sid, 'jan.jansen', $mail, 'riseadmin', 'risebuilder', [string] [char] 96, [string] [char] 233) {
            Assert-True (-not $dirty.Contains($secret)) "niet in de regel: $($secret.Substring(0, [math]::Min(6, $secret.Length)))"
        }
        Assert-True ($dirty -cmatch '^[\x20-\x7e]+$') 'alleen ASCII'
        Assert-True ($dirty.Contains('<id>') -and $dirty.Contains('S-1-<sid>') -and $dirty.Contains('<upn>') -and $dirty.Contains('<user>')) 'de plaatsaanduidingen'
        $publicPath = 'C:\' + 'Users\Public\x'
        Assert-Equal $publicPath (ConvertTo-DiagnoseLine -Text $publicPath) 'Public blijft staan'
    }

    Invoke-ImageTest -Name 'Eerste start mislukt in mode build: de delen worden gelezen voordat de VM weggaat, zonder experimenten en zonder iets te wijzigen' -Action {
        Set-FakeAz
        $context = New-HookContext -Name 'd1'
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $result = $captured.Value
        Assert-True (-not $result.Passed) 'de tests slagen niet'
        $cycle = $result.Results[0]
        Assert-True ($null -ne $cycle.Diagnose -and $cycle.Diagnose.Ran) 'de diagnose draaide'
        Assert-Equal 'mislukt' $cycle.FirstStart 'de eerste start is mislukt'
        Assert-Equal '1,2,10,3,4,11,5,8,9,6' ((Get-DiagnoseOrder) -join ',') 'de delen in de volgorde van de pipeline; deel 7 vervalt want er is geen tweede logboek'
        Assert-Equal 11 @($cycle.Diagnose.Parts).Count 'alle elf delen staan in het resultaat'
        $skipped = @($cycle.Diagnose.Parts | Where-Object { $_.Reason -eq 'overgeslagen' })
        Assert-Equal '7' (($skipped | ForEach-Object { $_.Number }) -join ',') 'alleen deel 7 is overgeslagen'
        Assert-Equal 0 $script:Fake.Restarts 'geen herstart in mode build: de diagnose is alleen lezen'
        Assert-Equal 0 @($script:Fake.ScriptTexts | Where-Object { $_ -match 'RISE-EXPERIMENT' }).Count 'de taak is niet gestart'
        Assert-Equal 0 @(Get-DiagnoseOrder | Where-Object { $_ -eq 12 }).Count 'de herlezing van een experiment draait niet'
        Assert-True ($cycle.Diagnose.ExperimentGate -match 'alleen in mode test') 'de reden waarom er geen experimenten zijn'
        Assert-Equal 0 @($cycle.Diagnose.Experiments).Count 'geen experimenten'
        $first = @($script:Fake.ScriptTexts | Where-Object { $_ -match 'RiseDiagnosePart' })[0]
        Assert-True ($first -match '(?m)^\$RiseDiagnosePart = 1\r?\n\$RiseDiagnoseSinceUtc = ''2026-12-24T08:\d\d:\d\dZ''\r?\n') 'elk deel krijgt het nummer en het tijdstip van de uitrol als voorvoegsel'
        Assert-True ($first -match 'Set-StrictMode -Version Latest') 'gevolgd door het echte script'
        Assert-Equal 1 $script:Fake.Deleted 'de VM is verwijderd'
        $lastRunCommand = $script:Calls.LastIndexOf('vm run-command')
        Assert-True ($script:Calls.IndexOf('vm delete') -gt $lastRunCommand) 'de VM gaat pas weg na de laatste lezing'
        $text = $result.Lines -join "`n"
        Assert-True ($text -match 'Fout in stap eerste-start: De eerste start was na 10 minuten niet klaar') 'de bestaande melding blijft'
        Assert-True ($text -match "Diagnose van de eerste start: zie de sectie 'Diagnose eerste start' hieronder") 'het testresultaat verwijst naar de diagnose'
        $section = $result.DiagnoseLines -join "`n"
        Assert-True ($section -match '#### Test-VM 1 \(gallery rise_exam_primary, regio westeurope\)') 'de sectie per test-VM'
        Assert-True ($section -match 'Probe, laatste geldige meting \(\d+ metingen, 0 onbereikbaar, 0 ongeldig\): ready=false; imageversie 2026\.12\.1; Windows-build 26200\.1234; profiel posttest') 'de laatste probe-meting'
        Assert-True ($section -match 'Redenen van de probe, de volledige lijst \(1\): first-boot-incomplete') 'de volledige redenenlijst'
        Assert-True ($section -match 'Checks van de probe: 4 waar, 1 onwaar: firstBootCompleted') 'de checks die onwaar waren'
        Assert-True ($section -match '\*\*A\. Lezen, zonder wijziging\*\*') 'A staat erin'
        Assert-True ($section -match 'Deel 3, het plan van first-boot\.ps1 \(zonder -Apply\) als SYSTEM \(gelezen, \d+ s\):\s+```text\s+PLAN afsluitcode: 0') 'het plan, als codeblok'
        Assert-True ($section -match 'Deel 7, het derde logboek.*NIET GELEZEN') 'en wat niet gelezen is'
        Assert-True ($section -match 'Experimenten: Geen experimenten: ze draaien alleen in mode test') 'de poort voor de experimenten'
        Assert-True ($section -notmatch 'experiment op de test-VM, die daarna wordt verwijderd') 'er is geen experiment gedaan'
        Assert-True (-not (Test-TextContainsGuid -Text ($section + $text + $captured.Output))) 'geen ID''s'
        Assert-True ($section -cmatch '\A[\x20-\x7e\r\n]+\z') 'alleen ASCII'
    }

    Invoke-ImageTest -Name 'Een geslaagde eerste start slaat alles over: geen diagnose, een korte regel' -Action {
        Set-FakeAz -Option @{ FirstStartOk = $true }
        $context = New-HookContext -Name 'd2' -Experiments
        $result = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        $cycle = $result.Results[0]
        Assert-Equal 'geslaagd' $cycle.FirstStart 'de eerste start slaagde'
        Assert-True ($null -eq $cycle.Diagnose) 'geen diagnose'
        Assert-Equal 0 @(Get-DiagnoseOrder).Count 'geen enkel deel gelezen'
        Assert-Equal 0 $script:Fake.Restarts 'geen herstart, ook niet met Experiments'
        Assert-Equal 1 $result.DiagnoseLines.Count 'een regel'
        Assert-True ($result.DiagnoseLines[0] -match '^- Test-VM 1 \(gallery rise_exam_primary, regio westeurope\): de eerste start slaagde; geen diagnose nodig\.$') 'de korte regel'
    }

    Invoke-ImageTest -Name 'Mode test, experiment B: de staat verschijnt na een herstart; de BootTrigger werkt dan alleen bij een latere boot (kandidaat 1)' -Action {
        Set-FakeAz -Option @{ StateAppearsAfterRestart = $true; PollsBeforeAppearing = 3; FailRunCommandsAfterRestart = 2 }
        $context = New-HookContext -Name 'd3' -Experiments
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $cycle = $captured.Value.Results[0]
        $diagnose = $cycle.Diagnose
        Assert-True ($diagnose.Ran) 'de diagnose draaide'
        Assert-Equal 1 $script:Fake.Restarts "precies een herstart (poort: $($diagnose.ExperimentGate); overgeslagen: $($diagnose.Skipped); gelezen: $((@($diagnose.Parts | ForEach-Object { "$($_.Number)=$($_.Ok)/$($_.State)" })) -join ' '); fout: $($cycle.Failure))"
        Assert-Equal 0 @($script:Fake.ScriptTexts | Where-Object { $_ -match 'RISE-EXPERIMENT' }).Count 'experiment C draait niet: B gaf al antwoord'
        Assert-Equal 1 @($diagnose.Experiments).Count 'een experiment'
        $b = $diagnose.Experiments[0]
        Assert-Equal 'B' $b.Id 'het herstart-experiment'
        Assert-Equal 'state-appeared' $b.Outcome 'de staat verscheen'
        Assert-True ($b.RestartSeconds -ge 0 -and $b.AgentSeconds -ge 0 -and $b.WaitSeconds -gt 0) 'met de duur van de herstart, de agent en het wachten'
        Assert-True (@($b.StateLines | Where-Object { $_ -match 'result=running' }).Count -eq 1) 'en de staat zelf'
        Assert-True ($b.Reread.Number -eq 12 -and $b.Reread.Ok) 'daarna de herlezing (deel 12)'
        Assert-Equal 1 @(Get-DiagnoseOrder | Where-Object { $_ -eq 12 }).Count 'een herlezing'
        $order = $script:Calls
        $restart = $order.IndexOf('vm restart')
        $lastBefore = ($script:Calls[0..($restart - 1)] | Where-Object { $_ -eq 'vm run-command' }).Count
        Assert-True ($lastBefore -gt 10) 'de delen van A gingen voor de herstart'
        Assert-True ($order.LastIndexOf('vm run-command') -lt $order.IndexOf('vm delete')) 'alles gebeurt voordat de VM wordt verwijderd'
        Assert-Equal 1 $script:Fake.Deleted 'de VM is verwijderd'
        $section = $captured.Value.DiagnoseLines -join "`n"
        Assert-True ($section -match '\*\*B\. Herstart-experiment\*\* \(experiment op de test-VM, die daarna wordt verwijderd\)') 'B staat erin met de vaste woorden'
        Assert-True ($section -match 'Wat de pipeline deed: az vm restart op de test-VM') 'wat de pipeline deed'
        Assert-True ($section -match 'Wat er verscheen: state\\first-boot\.json VERSCHEEN na \d+\.\d minuten wachten') 'wat er verscheen en hoe lang'
        Assert-True ($section -match 'De herstart duurde \d+\.\d minuten; de VM-agent was Ready na \d+\.\d minuten') 'de duur van de herstart'
        Assert-True ($section -match 'Herlezing na dit experiment:\s+Deel 12, compacte staat') 'de herlezing'
        Assert-True ($section -match 'Kandidaat 1 is hiermee bevestigd') 'de lezing'
        Assert-True ($section -notmatch '\*\*C\. Handmatig-experiment') 'C staat er niet in'
    }

    Invoke-ImageTest -Name 'Mode test, experiment C: de staat verschijnt niet na de herstart maar wel na het handmatig starten; de taak zelf is goed en de trigger start hem niet' -Action {
        Set-FakeAz -Option @{ StateAppearsAfterManual = $true; PollsBeforeAppearing = 2 }
        $context = New-HookContext -Name 'd4' -Experiments
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $diagnose = $captured.Value.Results[0].Diagnose
        Assert-Equal 'B,C' ((@($diagnose.Experiments) | ForEach-Object { $_.Id }) -join ',') 'eerst B, dan C'
        Assert-Equal 'state-missing' $diagnose.Experiments[0].Outcome 'B gaf niets'
        Assert-Equal 'state-appeared' $diagnose.Experiments[1].Outcome 'C gaf de staat'
        Assert-Equal 1 $script:Fake.Restarts 'een herstart'
        $startTexts = @($script:Fake.ScriptTexts | Where-Object { $_ -match 'RISE-EXPERIMENT' })
        Assert-Equal 1 $startTexts.Count 'de taak is een keer gestart'
        Assert-True ($startTexts[0] -match 'Start-ScheduledTask') 'met Start-ScheduledTask'
        Assert-Equal 2 @(Get-DiagnoseOrder | Where-Object { $_ -eq 12 }).Count 'na elk experiment een herlezing'
        $restartIndex = $script:Calls.IndexOf('vm restart')
        Assert-True ($restartIndex -ge 0) 'de herstart gebeurde'
        $startPosition = -1
        for ($i = 0; $i -lt $script:Fake.ScriptTexts.Count; $i++) { if ($script:Fake.ScriptTexts[$i] -match 'RISE-EXPERIMENT') { $startPosition = $i } }
        $restartedAt = -1
        $runIndex = 0
        for ($i = 0; $i -lt $script:Calls.Count; $i++) {
            if ($script:Calls[$i] -eq 'vm restart' -and $restartedAt -lt 0) { $restartedAt = $runIndex }
            if ($script:Calls[$i] -eq 'vm run-command') { $runIndex++ }
        }
        Assert-True ($startPosition -ge $restartedAt) 'het handmatig starten komt na de herstart'
        $section = $captured.Value.DiagnoseLines -join "`n"
        Assert-True ($section -match '\*\*B\. Herstart-experiment\*\* \(experiment op de test-VM, die daarna wordt verwijderd\)') 'B met de vaste woorden'
        Assert-True ($section -match '\*\*C\. Handmatig-experiment\*\* \(experiment op de test-VM, die daarna wordt verwijderd\)') 'C met de vaste woorden'
        Assert-True ($section -match 'state\\first-boot\.json verscheen NIET binnen \d+\.\d minuten') 'B: verscheen niet'
        Assert-True ($section -match 'Uitvoer van het script: Start-ScheduledTask: gelukt') 'C: de uitvoer van het startscript'
        Assert-True ($section -match 'De taak zelf is goed, maar de trigger start hem niet') 'de lezing'
    }

    Invoke-ImageTest -Name 'Mode test: geen staat na B en C is een taak of script dat stuk is; een taak die ontbreekt is kandidaat 2; een start die mislukt geeft geen uitkomst' -Action {
        Set-FakeAz
        $context = New-HookContext -Name 'd5' -Experiments
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $diagnose = $captured.Value.Results[0].Diagnose
        Assert-Equal 'state-missing,state-missing' ((@($diagnose.Experiments) | ForEach-Object { $_.Outcome }) -join ',') 'B en C gaven niets'
        Assert-True ((@($diagnose.Reading) -join ' ') -match 'de taak of het script zelf is stuk') 'de lezing'
        Assert-True ((($captured.Value.DiagnoseLines) -join "`n") -match 'deel 3') 'en wijst naar deel 3 voor de reden'
        Assert-Equal 1 $script:Fake.Deleted 'de VM is toch verwijderd'

        Set-FakeAz -Option @{ TaskMissing = $true }
        $context = New-HookContext -Name 'd5b' -Experiments
        $diagnose = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value.Results[0].Diagnose
        Assert-Equal 'task-missing' $diagnose.Experiments[1].Outcome 'C: de taak bestaat niet'
        Assert-True ((@($diagnose.Reading) -join ' ') -match 'kandidaat 2 \(de taak ontbreekt') 'kandidaat 2'
        Assert-True ((@($diagnose.Parts | Where-Object { $_.Number -eq 2 })[0].Task) -eq 'missing') 'deel 2 meldt dat de taak ontbreekt'

        Set-FakeAz -Option @{ StartFails = $true }
        $context = New-HookContext -Name 'd5c' -Experiments
        $diagnose = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value.Results[0].Diagnose
        Assert-Equal 'start-failed' $diagnose.Experiments[1].Outcome 'C: het starten mislukte'
        Assert-True ((@($diagnose.Reading) -join ' ') -match 'geen uitkomst over de oorzaak') 'zonder uitkomst staat er niet vastgesteld'
    }

    Invoke-ImageTest -Name 'Mode test: een herstart die mislukt, een staat die er al is en een VM die niet antwoordt' -Action {
        Set-FakeAz -Option @{ RestartFails = $true }
        $context = New-HookContext -Name 'd6' -Experiments
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $diagnose = $captured.Value.Results[0].Diagnose
        Assert-Equal 'restart-failed' $diagnose.Experiments[0].Outcome 'B: de herstart mislukte'
        Assert-True (($diagnose.Experiments[0].Notes -join ' ') -match 'de herstart mislukte') 'met de reden'
        Assert-Equal 'C' $diagnose.Experiments[1].Id 'C draait toch: B gaf niets'
        Assert-Equal 1 $script:Fake.Deleted 'de VM is verwijderd'

        Set-FakeAz -Option @{ StateAlreadyPresent = $true }
        $context = New-HookContext -Name 'd6b' -Experiments
        $diagnose = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value.Results[0].Diagnose
        Assert-Equal 0 @($diagnose.Experiments).Count 'met first-boot.json: geen experimenten'
        Assert-Equal 0 $script:Fake.Restarts 'geen herstart'
        Assert-True ($diagnose.ExperimentGate -match 'first-boot\.json bestaat, dus de taak draaide') 'de reden'

        # Een VM die op Run Command niet antwoordt: na twee mislukte delen houdt de diagnose op, er komen geen experimenten en de VM gaat weg.
        Set-FakeAz -Option @{ FailDiagnoseParts = $true }
        $context = New-HookContext -Name 'd6c' -Experiments
        $result = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        $diagnose = $result.Results[0].Diagnose
        Assert-True ($diagnose.Ran) 'de diagnose draaide'
        Assert-Equal 2 @(Get-DiagnoseOrder).Count 'na twee mislukte delen is er niets meer gevraagd'
        Assert-Equal 9 @($diagnose.Parts | Where-Object { $_.Reason -eq 'overgeslagen' }).Count 'de rest is overgeslagen'
        Assert-Equal 0 $script:Fake.Restarts 'geen herstart zonder antwoord'
        Assert-True ($diagnose.ExperimentGate -match 'antwoordde niet op Run Command') 'de reden'
        Assert-Equal 1 $script:Fake.Deleted 'de VM is toch verwijderd'
        Assert-True (-not $result.Passed) 'de test is mislukt, zoals voorheen'
        Assert-True (($result.DiagnoseLines -join "`n") -notmatch $guid) 'geen ID uit de foutmelding'
    }

    Invoke-ImageTest -Name 'Tijd: zonder genoeg tijd slaat de diagnose de experimenten of zichzelf over, en een experiment raakt alleen de test-VM van de run' -Action {
        # Eerst meten hoeveel tijd een run op de nepklok kost tot en met de diagnose (zonder experimenten), met een eerste start van 45 minuten.
        Set-FakeAz
        $pilot = New-HookContext -Name 'd7p' -FirstBootMinutes 45
        [void] (Invoke-Capture -Action { Invoke-PostBuildTests -Context $pilot })
        $consumed = ($script:Now - $baseTime).TotalMinutes
        Assert-True ($consumed -gt 44 -and $consumed -lt 56) "de run kost $([int] $consumed) minuten op de nepklok"

        # Net genoeg tijd voor het lezen (A, minstens 8 minuten) maar niet voor het herstart-experiment (minstens 25 minuten).
        Set-FakeAz
        $context = New-HookContext -Name 'd7' -Experiments -FirstBootMinutes 45
        Set-RunDeadline -Utc $baseTime.AddMinutes($consumed + 12)
        try {
            $diagnose = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value.Results[0].Diagnose
            Assert-True ($diagnose.Ran) 'de delen zijn gelezen'
            Assert-Equal 0 @($diagnose.Experiments).Count 'maar er zijn geen experimenten'
            Assert-True ($diagnose.ExperimentGate -match 'minstens 25 nodig') "de reden noemt de tijd: $($diagnose.ExperimentGate)"
            Assert-Equal 0 $script:Fake.Restarts 'geen herstart'
            Assert-Equal 1 $script:Fake.Deleted 'de VM is verwijderd'
        }
        finally {
            Set-RunDeadline -Utc $null
        }

        # Te weinig tijd voor de diagnose zelf: de run slaat haar over en ruimt toch op.
        Set-FakeAz
        $context = New-HookContext -Name 'd7b' -Experiments -FirstBootMinutes 45
        Set-RunDeadline -Utc $baseTime.AddMinutes($consumed + 4)
        try {
            $cycle = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
            $diagnose = $cycle.Results[0].Diagnose
            Assert-True ($null -ne $diagnose -and -not $diagnose.Ran) 'de diagnose draaide niet'
            Assert-True ($diagnose.Skipped -match 'niet gedraaid: de run heeft nog \d+ minuten en de diagnose heeft er minstens 8 nodig') "met de reden: $($diagnose.Skipped)"
            Assert-Equal 0 @(Get-DiagnoseOrder).Count 'geen enkel deel gelezen'
            Assert-Equal 0 $script:Fake.Restarts 'geen herstart'
            Assert-Equal 1 $script:Fake.Deleted 'de VM is toch verwijderd'
            Assert-True ((($cycle.DiagnoseLines) -join "`n") -match 'niet gedraaid') 'de samenvatting zegt het'
        }
        finally {
            Set-RunDeadline -Utc $null
        }

        $target = [pscustomobject]@{ ResourceGroup = $runGroup; VmName = 'vm-risetest-1' }
        Assert-ExperimentTarget -Session $target
        foreach ($other in @(@{ g = 'rg-rise-gallery-primary'; v = 'vm-risetest-1' }, @{ g = $runGroup; v = 'vm-risebuild' }, @{ g = 'rg-other'; v = 'vm-risetest-1' }, @{ g = $runGroup; v = 'vm-risetest-1; rm' })) {
            Assert-Throws { Assert-ExperimentTarget -Session ([pscustomobject]@{ ResourceGroup = $other.g; VmName = $other.v }) } 'Een experiment mag alleen' "geweigerd: $($other.g) / $($other.v)"
        }
        $before = $script:Fake.Restarts
        Assert-Throws { Invoke-ExperimentRestart -Session ([pscustomobject]@{ ResourceGroup = 'rg-rise-gallery-primary'; VmName = 'vm-risetest-1'; WorkDirectory = $work; Sleep = {}; Clock = { [datetime]::UtcNow } }) -SinceUtc '2026-12-24T08:00:00Z' } 'Een experiment mag alleen' 'de herstart weigert een andere groep'
        Assert-Equal $before $script:Fake.Restarts 'er is niets herstart'
        Assert-Throws { Invoke-DiagnosePart -Session $target -Number 1 -SinceUtc 'niet-een-tijd' } 'yyyy-MM-ddTHH:mm:ssZ' 'het tijdstip heeft een vaste vorm'
    }

    Invoke-ImageTest -Name 'Mode test, experiment D: de payload uit de repository gaat in stukken over het image, de taak start opnieuw en de staat verschijnt; een geslaagde overlay telt nooit als geslaagde test' -Action {
        Set-FakeAz -Option @{ StateAppearsAfterManual = $true; PollsBeforeAppearing = 1; RunningPolls = 1; FinalStateLine = 'result=success failure= attempts=1 pendingReboot=True'; TaskRunningBeforeStart = $true; OverlayUnchanged = @('probe.ps1') }
        $data = Get-OverlayData
        $package = New-PayloadOverlayPackage -RepositoryRoot $data.RepositoryRoot -File @($data.Files)
        $context = New-HookContext -Name 'o1' -Experiments -Overlay
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $result = $captured.Value
        $cycle = $result.Results[0]
        $diagnose = $cycle.Diagnose
        # De test van de versie slaagt nooit met een overlay.
        Assert-True ((-not $result.Passed) -and (-not $cycle.Passed)) 'de tests slagen niet, ook niet als de overlay slaagt'
        Assert-Equal 'mislukt' $cycle.FirstStart 'de eerste start van het image is mislukt'
        Assert-True ($diagnose.Ran -and $diagnose.OverlayConfigured) 'de diagnose draaide met de overlay'
        Assert-Equal 'D' ((@($diagnose.Experiments) | ForEach-Object { $_.Id }) -join ',') 'alleen experiment D: B en C draaien niet'
        Assert-Equal 0 $script:Fake.Restarts 'geen herstart (B)'
        Assert-Equal 0 @($script:Fake.ScriptTexts | Where-Object { $_ -match 'RISE-EXPERIMENT' -and $_ -notmatch 'RiseTaskStopFirst' }).Count 'het handmatig starten van C is er niet; alleen de start van D, met het stoppen van een lopende uitvoering'
        $d = $diagnose.Experiments[0]
        Assert-Equal 'state-appeared' $d.Outcome 'de staat verscheen'
        Assert-Equal 'success' $d.StateResult 'de eerste start meldt result=success'
        Assert-True ($d.WaitSeconds -ge 40) 'er is gewacht tot de eerste start klaar was (niet alleen tot de staat bestond)'
        Assert-Equal @($package.Files).Count $d.Package.Files 'het pakket heeft de bestanden van de payload'
        Assert-Equal $package.TotalBytes $d.Package.Bytes 'en zoveel bytes'
        Assert-Equal @($package.Chunks).Count $d.Package.Chunks 'en zoveel stukken'
        Assert-True ($d.Sent.Ok -and $d.Sent.Files -eq @($package.Files).Count -and $d.Sent.Changed -eq (@($package.Files).Count - 1)) 'neergezet: alles gewijzigd behalve probe.ps1'
        Assert-True ($script:Fake.StopFirstUsed) 'het startscript kreeg het stoppen van een lopende uitvoering mee'
        # Wat de nep-VM kreeg is precies het pakket: elk stuk een keer, in volgorde, samen gelijk aan het geheel.
        $received = @(0..(@($package.Chunks).Count - 1) | ForEach-Object { [string] $script:Fake.OverlayChunks[$_] })
        Assert-True (($received -join '') -ceq $package.Text) 'de stukken op de VM samen zijn het pakket'
        Assert-Equal @($package.Chunks).Count @($script:Fake.ScriptTexts | Where-Object { $_ -match '(?s)\A\$RiseOverlayIndex = ' }).Count 'elk stuk is een keer gestuurd'
        $firstChunk = Get-ScriptIndex -Pattern '(?s)\A\$RiseOverlayIndex = 0\r?\n'
        $lastChunk = Get-ScriptIndex -Pattern ('(?s)\A\$RiseOverlayIndex = ' + (@($package.Chunks).Count - 1) + '\r?\n')
        $apply = Get-ScriptIndex -Pattern '(?s)\A\$RiseOverlayChunks = '
        $start = Get-ScriptIndex -Pattern 'RISE-EXPERIMENT'
        $polls = @(0..($script:Fake.ScriptTexts.Count - 1) | Where-Object { $_ -gt $start -and $script:Fake.ScriptTexts[$_] -match 'first-boot\.json' -and $script:Fake.ScriptTexts[$_] -notmatch 'RiseDiagnosePart' })
        $reread = @(0..($script:Fake.ScriptTexts.Count - 1) | Where-Object { $_ -gt $start -and $script:Fake.ScriptTexts[$_] -match 'RiseDiagnosePart = (12|5|2)\r?\n' })
        Assert-True ($firstChunk -ge 0 -and $firstChunk -lt $lastChunk -and $lastChunk -lt $apply -and $apply -lt $start) 'eerst de stukken, dan het neerzetten, dan het starten'
        Assert-True ($polls.Count -ge 3 -and ($polls | Measure-Object -Minimum).Minimum -gt $start) 'daarna wachten op de staat (running, running, success)'
        Assert-Equal 3 $reread.Count 'en daarna de herlezing van drie delen'
        Assert-True ((($polls | Measure-Object -Maximum).Maximum) -lt (($reread | Measure-Object -Minimum).Minimum)) 'de herlezing komt na het wachten'
        Assert-Equal '12,5,2' ((@($d.Rereads) | ForEach-Object { $_.Number }) -join ',') 'de delen 12, 5 en 2'
        Assert-True (@($d.Rereads | Where-Object { -not $_.Ok }).Count -eq 0) 'alle delen zijn gelezen'
        Assert-Equal 1 $script:Fake.Deleted 'de VM is verwijderd'
        Assert-True ($script:Calls.IndexOf('vm delete') -gt $script:Calls.LastIndexOf('vm run-command')) 'pas na de laatste lezing'
        $text = $result.Lines -join "`n"
        $section = $result.DiagnoseLines -join "`n"
        $banner = 'experiment: payload uit de repository over het image gezet; dit bewijst de scripts, NIET het image'
        Assert-True ($section -match '\*\*D\. Overlay-experiment\*\* \(experiment op de test-VM, die daarna wordt verwijderd\)') 'D staat erin met de vaste woorden'
        Assert-True ($section.Contains("**$banner.**") -and $section -match 'De test van de versie blijft mislukt, ook als de overlay slaagt') 'met het kader in vette tekst'
        Assert-True ($section -match 'Experimenten: postBuild\.payloadOverlay staat aan: experiment D draait in plaats van B en C') 'de poort noemt D'
        Assert-True ($section -match 'Wat de pipeline deed: de scripts van de payload uit commit aaaaaaaaaaaa') 'wat de pipeline deed, met de commit'
        Assert-True ($section -match "De scripts: $(@($package.Files).Count) bestanden, $($package.TotalBytes) bytes") 'de omvang van het pakket'
        Assert-True ($section -match "Naar de VM en neergezet: gelukt in \d+\.\d minuten: $(@($package.Files).Count - 1) van $(@($package.Files).Count) bestanden zijn nieuw of gewijzigd") 'het neerzetten'
        Assert-True ($section -match '(?m)^OVERLAY bin\\first-boot\.ps1 gewijzigd \d+ bytes sha256 [0-9a-f]{12}$' -and $section -match '(?m)^OVERLAY probe\.ps1 ongewijzigd ') 'de regels van de VM per bestand'
        Assert-True ($section -match 'Uitvoer van het script: TAAK draaide nog \(de oude uitvoering\): stoppen gelukt') 'de uitvoer van het startscript'
        Assert-True ($section -match 'Wat er verscheen: state\\first-boot\.json VERSCHEEN na \d+\.\d minuten wachten; de eerste start meldt result=success') 'wat er verscheen'
        Assert-True ($section -match '(?s)Herlezing na dit experiment:\s+Deel 12, compacte staat.*Deel 5, het nieuwste logboek.*Deel 2, de taak RISE First Boot') 'de herlezing'
        Assert-True ($section -match 'Dat bewijst die scripts, NIET het image: het image bevat nog de oude scripts') 'de lezing'
        Assert-True ($section -notmatch 'Kandidaat 1 is hiermee bevestigd' -and $section -notmatch '\*\*[BC]\. ') 'geen lezing of regels van B of C'
        Assert-True ($text -match '- Test-VM 1 \(gallery rise_exam_primary, regio westeurope\): MISLUKT') 'de test-VM is MISLUKT'
        Assert-True ($text.Contains("Overlay van de payload (experiment D): $banner. De test van deze versie blijft MISLUKT, ook als de overlay slaagde.")) 'ook in de regels van de test-VM'
        Assert-True ($text -match 'Uitkomst van de tests na de build: NIET geslaagd') 'en de uitkomst van de tests'
        Assert-True (-not (Test-TextContainsGuid -Text ($section + $text + $captured.Output))) 'geen ID''s'
        Assert-True ($section -cmatch '\A[\x20-\x7e\r\n]+\z') 'alleen ASCII'
        Assert-True (Test-OverlayExperimentRan -Result $cycle) 'Test-OverlayExperimentRan ziet het experiment'
    }

    Invoke-ImageTest -Name 'Mode test, experiment D: een eerste start die in een latere stap mislukte (staat bestaat) draait D ook; elke uitkomst heeft zijn eigen lezing en geen uitkomst telt als geslaagde test' -Action {
        $banner = 'experiment: payload uit de repository over het image gezet; dit bewijst de scripts, NIET het image'
        # De staat bestaat met een fout; met de scripts uit de repository strandt de eerste start in een andere stap: de volgende fout.
        Set-FakeAz -Option @{ StateAlreadyPresent = $true; ExistingStateLine = 'result=failed failure=entra-join-timeout attempts=1 pendingReboot=False'; FinalStateLine = 'result=failed failure=profile-missing attempts=2 pendingReboot=False' }
        $context = New-HookContext -Name 'o2a' -Experiments -Overlay
        $result = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        $diagnose = $result.Results[0].Diagnose
        Assert-Equal 'D' ((@($diagnose.Experiments) | ForEach-Object { $_.Id }) -join ',') 'D draait, B en C niet (ook al bestaat de staat)'
        Assert-Equal 0 $script:Fake.Restarts 'geen herstart'
        $d = $diagnose.Experiments[0]
        Assert-True ($d.Outcome -eq 'state-appeared' -and $d.StateResult -eq 'failed') 'de staat meldt result=failed'
        Assert-True (@($d.StateLines | Where-Object { $_ -match 'failure=profile-missing attempts=2' }).Count -eq 1) 'met de nieuwe foutcode'
        $reading = @($diagnose.Reading) -join ' '
        Assert-True ($reading -match 'dit is de volgende fout' -and $reading.Contains($banner)) 'de lezing noemt de volgende fout en het kader'
        Assert-True (-not $result.Passed) 'geen geslaagde test'
        Assert-True (@($d.StateBefore).Count -eq 1 -and $d.StateBefore[0] -match 'result=failed failure=entra-join-timeout attempts=1') 'de staat voor het starten staat in het resultaat'
        Assert-True (($result.DiagnoseLines -join "`n") -match 'De staat van de eerste start voor het starten \(het aantal pogingen laat zien of een staat daarna nieuw is\): result=failed failure=entra-join-timeout attempts=1') 'en in de samenvatting'
        Assert-True ($script:Fake.StatePollsAfterManual -ge 3) 'de staat van de vorige poging (attempts=1, ook result=running) telde niet als nieuw: er is doorgewacht tot attempts=2'

        # De nieuwe uitvoering schrijft zijn staat niet (de taak start niet of het script stierf eerder): de staat blijft die van de vorige poging en telt niet als bewijs.
        Set-FakeAz -Option @{ StateAlreadyPresent = $true; ExistingStateLine = 'result=failed failure=entra-join-timeout attempts=1 pendingReboot=False'; StateNeverUpdates = $true }
        $context = New-HookContext -Name 'o2f' -Experiments -Overlay
        $result = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        $diagnose = $result.Results[0].Diagnose
        $d = $diagnose.Experiments[0]
        Assert-True ($d.Outcome -eq 'state-stale' -and $d.WaitSeconds -ge 570) "de staat is niet bijgewerkt ($($d.Outcome), $($d.WaitSeconds) seconden)"
        Assert-Equal '12,5,2,3' ((@($d.Rereads) | ForEach-Object { $_.Number }) -join ',') 'met deel 3 erbij, zoals bij een ontbrekende staat'
        $reading = @($diagnose.Reading) -join ' '
        Assert-True ($reading -match 'NIET bijgewerkt \(nog hetzelfde aantal pogingen als voor het starten\)' -and $reading -match 'bewijst niets over deze scripts' -and $reading.Contains($banner)) 'de lezing zegt dat de oude staat niets bewijst'
        Assert-True ($reading -notmatch 'dit is de volgende fout') 'en noemt de oude fout niet als nieuwe'
        Assert-True (($result.DiagnoseLines -join "`n") -match 'state\\first-boot\.json bestond al en is NIET bijgewerkt binnen \d+\.\d minuten') 'de samenvatting'
        Assert-True (-not $result.Passed) 'geen geslaagde test'

        # De eerste start is na tien minuten nog bezig: de staat bestaat, maar het resultaat is running.
        Set-FakeAz -Option @{ StateAppearsAfterManual = $true; PollsBeforeAppearing = 1 }
        $context = New-HookContext -Name 'o2b' -Experiments -Overlay
        $diagnose = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value.Results[0].Diagnose
        $d = $diagnose.Experiments[0]
        Assert-True ($d.Outcome -eq 'state-appeared' -and $d.StateResult -eq 'running' -and $d.WaitSeconds -ge 570 -and $d.WaitSeconds -le 620) "result=running na het wachten ($($d.WaitSeconds) seconden)"
        Assert-True ((@($diagnose.Reading) -join ' ') -match 'nog niet klaar \(result=running\): het script draait nog of hangt') 'de lezing'

        # De staat verschijnt niet: de taak start niet of het script stierf voor het zijn staat schreef; deel 3 (het plan van het nieuwe script) komt erbij.
        Set-FakeAz
        $context = New-HookContext -Name 'o2c' -Experiments -Overlay
        $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
        $diagnose = $captured.Value.Results[0].Diagnose
        $d = $diagnose.Experiments[0]
        Assert-True ($d.Outcome -eq 'state-missing' -and $d.WaitSeconds -ge 570) 'geen staat na tien minuten'
        Assert-Equal '12,5,2,3' ((@($d.Rereads) | ForEach-Object { $_.Number }) -join ',') 'met deel 3 erbij'
        Assert-True ((@($diagnose.Reading) -join ' ') -match 'verscheen NIET binnen \d+\.\d minuten: de taak start niet, of het script stierf voor het zijn staat schreef') 'de lezing'
        Assert-True (($captured.Value.DiagnoseLines -join "`n") -match 'state\\first-boot\.json verscheen NIET binnen \d+\.\d minuten') 'en de samenvatting'

        # De taak bestaat niet, of het starten mislukt: er is niets te wachten.
        Set-FakeAz -Option @{ TaskMissing = $true }
        $context = New-HookContext -Name 'o2d' -Experiments -Overlay
        $diagnose = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value.Results[0].Diagnose
        Assert-Equal 'task-missing' $diagnose.Experiments[0].Outcome 'de taak bestaat niet'
        Assert-True ($script:Fake.OverlayApplied -and $null -eq $diagnose.Experiments[0].WaitSeconds) 'de scripts zijn neergezet, er is niet gewacht'
        Assert-True ((@($diagnose.Reading) -join ' ') -match '\(kandidaat 2: de taak ontbreekt') 'kandidaat 2'
        Set-FakeAz -Option @{ StartFails = $true }
        $context = New-HookContext -Name 'o2e' -Experiments -Overlay
        $diagnose = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value.Results[0].Diagnose
        Assert-Equal 'start-failed' $diagnose.Experiments[0].Outcome 'het starten mislukte'
        Assert-True ((@($diagnose.Reading) -join ' ') -match 'het starten van de taak mislukte \(zie hierboven\)') 'de lezing'
    }

    Invoke-ImageTest -Name 'Mode test, experiment D: een weigering van de VM, een stuk dat blijft mislukken, een stuk dat een keer mislukt en een pakket dat niet klopt met het manifest' -Action {
        # De VM weigert het neerzetten (hier: Constrained Language Mode): er wordt niets gestart.
        Set-FakeAz -Option @{ ApplyRefuses = 'language-mode' }
        $context = New-HookContext -Name 'o3a' -Experiments -Overlay
        $result = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        $d = $result.Results[0].Diagnose.Experiments[0]
        Assert-Equal 'overlay-failed' $d.Outcome 'het neerzetten mislukte'
        Assert-True (($d.Notes -join ' ') -match 'Constrained Language Mode \(gehandhaafde applicatiecontrole\): de overlay werkt alleen op een image in auditmodus') 'met de reden in woorden'
        Assert-Equal 0 @($script:Fake.ScriptTexts | Where-Object { $_ -match 'RISE-EXPERIMENT' }).Count 'de taak is niet gestart'
        Assert-True ((@($result.Results[0].Diagnose.Reading) -join ' ') -match 'niet \(allemaal\) neergezet') 'de lezing'
        Assert-True (-not $result.Passed) 'geen geslaagde test'

        # Een stuk dat blijft mislukken: drie pogingen, dan stopt het zonder neer te zetten.
        Set-FakeAz -Option @{ ChunkFailsAt = 1 }
        $context = New-HookContext -Name 'o3b' -Experiments -Overlay
        $d = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value.Results[0].Diagnose.Experiments[0]
        Assert-Equal 'overlay-failed' $d.Outcome 'het stuk bleef mislukken'
        Assert-Equal 3 @($script:Fake.ScriptTexts | Where-Object { $_ -match '(?s)\A\$RiseOverlayIndex = 1\r?\n' }).Count 'drie pogingen voor dat stuk'
        Assert-Equal 0 @($script:Fake.ScriptTexts | Where-Object { $_ -match '(?s)\A\$RiseOverlayChunks = ' }).Count 'het neerzetten is niet gevraagd'
        Assert-True (-not $script:Fake.OverlayApplied) 'en niets is neergezet'
        Assert-True (($d.Notes -join ' ') -match 'stuk 1 van \d+: de Run Command mislukte' -and ($d.Notes -join ' ') -match 'na 3 pogingen') 'de melding noemt het stuk en de pogingen'
        Assert-True ((($d.Notes -join ' ') + ($d.Sent.Detail)) -notmatch $guid) 'zonder ID uit de foutmelding'
        Assert-True ($d.UploadSeconds -ge 30) "tussen de pogingen is gewacht (twee keer 15 seconden; het versturen duurde $($d.UploadSeconds) seconden)"

        # Het neerzetten zelf: een Run Command die een keer mislukt, wordt opnieuw geprobeerd; een die blijft mislukken stopt het experiment zonder te starten.
        Set-FakeAz -Option @{ ApplyFailsOnce = $true; StateAppearsAfterManual = $true; PollsBeforeAppearing = 1; FinalStateLine = 'result=success failure= attempts=1 pendingReboot=True' }
        $context = New-HookContext -Name 'o3e' -Experiments -Overlay
        $d = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value.Results[0].Diagnose.Experiments[0]
        Assert-Equal 2 @($script:Fake.ScriptTexts | Where-Object { $_ -match '(?s)\A\$RiseOverlayChunks = ' }).Count 'twee pogingen voor het neerzetten'
        Assert-True ($d.Sent.Ok -and $d.Outcome -eq 'state-appeared') 'de tweede poging slaagt en de rest loopt door'
        Set-FakeAz -Option @{ ApplyFailsAlways = $true }
        $context = New-HookContext -Name 'o3f' -Experiments -Overlay
        $d = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value.Results[0].Diagnose.Experiments[0]
        Assert-Equal 3 @($script:Fake.ScriptTexts | Where-Object { $_ -match '(?s)\A\$RiseOverlayChunks = ' }).Count 'drie pogingen voor het neerzetten'
        Assert-Equal 'overlay-failed' $d.Outcome 'dan stopt het experiment'
        Assert-True (($d.Notes -join ' ') -match 'de Run Command mislukte' -and ($d.Notes -join ' ') -match 'na 3 pogingen' -and ($d.Notes -join ' ') -notmatch $guid) 'met de melding, zonder ID'
        Assert-Equal 0 @($script:Fake.ScriptTexts | Where-Object { $_ -match 'RISE-EXPERIMENT' }).Count 'de taak is niet gestart'

        # Een stuk dat een keer mislukt: de tweede poging slaagt en de rest loopt door.
        Set-FakeAz -Option @{ ChunkFailsOnce = $true; StateAppearsAfterManual = $true; PollsBeforeAppearing = 1; FinalStateLine = 'result=success failure= attempts=1 pendingReboot=True' }
        $context = New-HookContext -Name 'o3c' -Experiments -Overlay
        $d = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value.Results[0].Diagnose.Experiments[0]
        Assert-Equal 2 @($script:Fake.ScriptTexts | Where-Object { $_ -match '(?s)\A\$RiseOverlayIndex = 1\r?\n' }).Count 'twee pogingen voor stuk 1'
        Assert-True ($d.Sent.Ok -and $d.Outcome -eq 'state-appeared') 'daarna loopt alles door'

        # Een pakket dat niet klopt met het manifest van de run: er wordt niets gestuurd.
        $good = Get-OverlayData
        $bad = [pscustomobject]@{ RepositoryRoot = $good.RepositoryRoot; CommitSha = $good.CommitSha; Files = @($good.Files | ForEach-Object { [pscustomobject]@{ source = $_.source; target = $_.target; sha256 = $(if ($_.target -eq 'C:\RISE\bin\first-boot.ps1') { '0' * 64 } else { $_.sha256 }); class = $_.class } }) }
        Set-FakeAz
        $context = New-HookContext -Name 'o3d' -Experiments -Overlay -OverlayData $bad
        $result = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        $d = $result.Results[0].Diagnose.Experiments[0]
        Assert-Equal 'package-failed' $d.Outcome 'het pakket kon niet worden gemaakt'
        Assert-True (($d.Notes -join ' ') -match 'first-boot\.ps1 in de checkout komt niet overeen met het manifest') 'met de reden'
        Assert-Equal 0 @($script:Fake.ScriptTexts | Where-Object { $_ -match 'RiseOverlay|RISE-EXPERIMENT' }).Count 'er is niets naar de VM gestuurd en de taak is niet gestart'
        Assert-Equal 12 $d.Rereads[0].Number 'de herlezing draait wel'
        Assert-True (-not $result.Passed -and $script:Fake.Deleted -eq 1) 'geen geslaagde test en de VM is verwijderd'
    }

    Invoke-ImageTest -Name 'Mode test, experiment D: alleen in mode test, alleen met de instelling en de bestanden, nooit bij een geslaagde eerste start of een staat die al result=success meldt, en alleen met genoeg tijd' -Action {
        $data = Get-OverlayData
        # Mode build: de configuratie vraagt de overlay, maar de context heeft geen Experiments: niets draait.
        Set-FakeAz
        $context = New-HookContext -Name 'o4a' -Overlay
        $result = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        $diagnose = $result.Results[0].Diagnose
        Assert-True ($diagnose.Ran -and @($diagnose.Experiments).Count -eq 0 -and -not $diagnose.OverlayConfigured) 'zonder Experiments geen overlay'
        Assert-True ($diagnose.ExperimentGate -match 'alleen in mode test') 'de reden'
        Assert-Equal 0 @($script:Fake.ScriptTexts | Where-Object { $_ -match 'RiseOverlay|RISE-EXPERIMENT' }).Count 'er is niets gestuurd'
        Assert-True (($result.DiagnoseLines -join "`n") -notmatch 'Overlay-experiment') 'en niets over de overlay in de samenvatting'

        # De bestanden zonder de instelling in de configuratie: de overlay draait niet, B en C wel.
        Set-FakeAz
        $context = New-HookContext -Name 'o4b' -Experiments -OverlayData $data
        $diagnose = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value.Results[0].Diagnose
        Assert-Equal 'B,C' ((@($diagnose.Experiments) | ForEach-Object { $_.Id }) -join ',') 'zonder postBuild.payloadOverlay: B en C'
        Assert-Equal 0 @($script:Fake.ScriptTexts | Where-Object { $_ -match 'RiseOverlay' }).Count 'niets over de overlay'

        # De instelling zonder de bestanden van de orchestrator: ook B en C.
        Set-FakeAz
        $context = New-HookContext -Name 'o4c' -Experiments -ConfigOverlay
        $diagnose = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value.Results[0].Diagnose
        Assert-Equal 'B,C' ((@($diagnose.Experiments) | ForEach-Object { $_.Id }) -join ',') 'zonder bestanden: B en C'
        Assert-Equal 0 @($script:Fake.ScriptTexts | Where-Object { $_ -match 'RiseOverlay' }).Count 'niets over de overlay'

        # Een staat die al result=success meldt: er is niets over te zetten.
        Set-FakeAz -Option @{ StateAlreadyPresent = $true; ExistingStateLine = 'result=success failure= attempts=1 pendingReboot=True' }
        $context = New-HookContext -Name 'o4d' -Experiments -Overlay
        $diagnose = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value.Results[0].Diagnose
        Assert-Equal 0 @($diagnose.Experiments).Count 'geen experiment'
        Assert-True ($diagnose.ExperimentGate -match 'Geen overlay \(experiment D\): de staat van de eerste start zegt al result=success') 'de reden'
        Assert-Equal 0 @($script:Fake.ScriptTexts | Where-Object { $_ -match 'RiseOverlay|RISE-EXPERIMENT' }).Count 'er is niets gestuurd'

        # Een geslaagde eerste start: geen diagnose en dus geen overlay.
        Set-FakeAz -Option @{ FirstStartOk = $true }
        $context = New-HookContext -Name 'o4e' -Experiments -Overlay
        $result = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        Assert-True ($null -eq $result.Results[0].Diagnose) 'geen diagnose'
        Assert-Equal 0 @($script:Fake.ScriptTexts | Where-Object { $_ -match 'RiseOverlay|RISE-EXPERIMENT' }).Count 'er is niets gestuurd'
        Assert-True (-not (Test-OverlayExperimentRan -Result $result.Results[0])) 'Test-OverlayExperimentRan ziet geen experiment'

        # Tijd: net genoeg voor het lezen maar niet voor de overlay (minstens 20 minuten).
        Set-FakeAz
        $pilot = New-HookContext -Name 'o4p' -FirstBootMinutes 45
        [void] (Invoke-Capture -Action { Invoke-PostBuildTests -Context $pilot })
        $consumed = ($script:Now - $baseTime).TotalMinutes
        Set-FakeAz
        $context = New-HookContext -Name 'o4f' -Experiments -Overlay -FirstBootMinutes 45
        Set-RunDeadline -Utc $baseTime.AddMinutes($consumed + 12)
        try {
            $diagnose = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value.Results[0].Diagnose
            Assert-True ($diagnose.Ran -and @($diagnose.Experiments).Count -eq 0) 'de delen zijn gelezen, de overlay draait niet'
            Assert-True ($diagnose.ExperimentGate -match 'Geen overlay \(experiment D\): de run heeft nog \d+ minuten en experiment D heeft er minstens 20 nodig') "de reden noemt de tijd: $($diagnose.ExperimentGate)"
            Assert-Equal 0 @($script:Fake.ScriptTexts | Where-Object { $_ -match 'RiseOverlay|RISE-EXPERIMENT' }).Count 'er is niets gestuurd'
            Assert-Equal 1 $script:Fake.Deleted 'de VM is verwijderd'
        }
        finally {
            Set-RunDeadline -Utc $null
        }

        # Alleen de test-VM van de run: een andere groep of VM wordt geweigerd voordat er iets gebeurt.
        Set-FakeAz
        foreach ($other in @(@{ g = 'rg-rise-gallery-primary'; v = 'vm-risetest-1' }, @{ g = $runGroup; v = 'vm-risebuild' }, @{ g = 'rg-other'; v = 'vm-risetest-1' })) {
            $session = [pscustomobject]@{ ResourceGroup = $other.g; VmName = $other.v; WorkDirectory = $work; Sleep = {}; Clock = { [datetime]::UtcNow } }
            Assert-Throws { Invoke-ExperimentOverlay -Session $session -SinceUtc '2026-12-24T08:00:00Z' -Overlay $data } 'Een experiment mag alleen' "geweigerd: $($other.g) / $($other.v)"
        }
        Assert-Equal 0 $script:Calls.Count 'en er is niets aan Azure gevraagd'
    }

    Invoke-ImageTest -Name 'Wat de VM teruggeeft is vrije tekst: ID''s, SID''s, profielmappen, adressen en namen van de beheerders komen niet in de samenvatting' -Action {
        $hostile = @("regel met GUID $guid", "account $sid in $userFolder", "mail $mail en riseadmin en risebuilder", ('met backtick ' + [string] [char] 96 + 'x en ' + [string] [char] 233), 'gewone regel')
        Set-FakeAz -Option @{ LogLines = $hostile }
        $context = New-HookContext -Name 'd8' -Experiments
        $result = (Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }).Value
        $section = $result.DiagnoseLines -join "`n"
        Assert-True ($section -match 'gewone regel') 'een gewone regel blijft'
        foreach ($secret in $guid, $sid, 'jan.jansen', $mail, 'riseadmin', 'risebuilder', [string] [char] 233) {
            Assert-True (-not $section.Contains($secret)) "niet in de samenvatting: $($secret.Substring(0, [math]::Min(6, $secret.Length)))"
        }
        $codeBlocks = [regex]::Matches($section, '(?m)^```text$').Count
        $closers = [regex]::Matches($section, '(?m)^```$').Count
        Assert-Equal $codeBlocks $closers 'elk codeblok sluit, ook met een backtick in de uitvoer van de VM'
        Assert-True ($section -cmatch '\A[\x20-\x7e\r\n]+\z') 'alleen ASCII'
    }
}
finally {
    Set-AzSafeRunner -Runner $null
    Reset-AzSafeState
    $env:AZURE_SUBSCRIPTION_ID = $previousSubscription
    Remove-TestWorkspace -Path $work
}

Write-TestSummary
