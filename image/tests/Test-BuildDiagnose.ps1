Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$buildRoot = Join-Path (Get-ImageRoot) 'build'
. (Join-Path $buildRoot 'Invoke-PostBuildTests.ps1')

# De diagnose van een eerste start die niet klaar komt (FirstBootDiagnose.Lib.ps1), met de echte teststap Invoke-PostBuildTests en een nep-az.
# Alles draait met een nep-az; er gaat niets naar Azure en alle wachttijden zijn nep. De nep-VM antwoordt op de delen van
# Diagnose-FirstBoot.ps1 (de echte scripts staan in Test-BuildDiagnoseFirstBoot.vm.ps1) en op de experimenten: de herstart (az vm restart) en de taak
# starten (Start-FirstBootTask.ps1). Mode test is het enige dat de experimenten toestaat: de context heeft dan Experiments.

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
            if ($trimmed -eq 'C:\RISE\bin\acceptance.ps1') { return New-RunCommandAnswer -StdOut (New-AcceptanceText) }
            if ($text -match 'RiseDiagnosePart = (\d+)') {
                if ($o.FailDiagnoseParts) { return New-Answer -ExitCode 1 -Error "ERROR: (Conflict) Run command extension execution is in progress. Correlation $guid" }
                return New-RunCommandAnswer -StdOut (New-DiagnoseAnswer -Number ([int] $Matches[1]))
            }
            if ($text -match 'RISE-EXPERIMENT') {
                if ($o.TaskMissing) { return New-RunCommandAnswer -StdOut "TAAK RISE First Boot: NIET GEVONDEN, dus niet te starten`nRISE-EXPERIMENT {`"ok`":false,`"reason`":`"task-missing`"}" }
                if ($o.StartFails) { return New-RunCommandAnswer -StdOut "Het starten van de taak mislukte: toegang geweigerd`nRISE-EXPERIMENT {`"ok`":false,`"reason`":`"start-failed`"}" }
                $fake.ManualStarted = $true
                return New-RunCommandAnswer -StdOut "TAAK RISE First Boot voor het starten: staat Ready; laatste resultaat 0x00041303`nStart-ScheduledTask: gelukt`nTAAK 5 seconden na het starten: staat Running; laatste resultaat 0x00041301`nRISE-EXPERIMENT {`"ok`":true,`"started`":true}"
            }
            if ($text -match 'first-boot\.json') {
                if ($fake.ManualStarted) { $fake.StatePollsAfterManual++ } elseif ($fake.Restarted) { $fake.StatePollsAfterRestart++ }
                if (Test-FakeStateVisible) { return New-RunCommandAnswer -StdOut "result=running failure= attempts=1 pendingReboot=False`nstap entra-join=running () 2026-12-24T08:20:00Z" }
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
    param([string] $Name, [switch] $Experiments, [int] $FirstBootMinutes = 10)

    $config = Read-ImageConfig -Path 'image/config/rise-test.json'
    $config.postBuild.enabled = $true
    $config.postBuild | Add-Member -NotePropertyName firstBootTimeoutMinutes -NotePropertyValue $FirstBootMinutes -Force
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
    return [pscustomobject]$context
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
