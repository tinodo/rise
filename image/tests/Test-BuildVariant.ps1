Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$buildRoot = Join-Path (Get-ImageRoot) 'build'
. (Join-Path $buildRoot 'Invoke-PostBuildTests.ps1')

# De gehandhaafde variant van mode test (AppControlVariant.Lib.ps1), kant van de pipeline: de configuratie, het pakket met de bronnen, de scripttekst, de bewaker met de herstelknop, de start en het einde van de variant
# met een nep-VM (de echte scripts voor de VM staan in Test-BuildVariantScript.vm.ps1) en de cyclus van een test-VM met de echte teststap. Alles draait met een nep-az en een nepklok; er gaat niets naar Azure.
# De gegevens zijn gemaakt: de GUID's zijn synthetisch.

$runGroup = 'rg-riseproof-image-1234567890'
$vmName = 'vm-risetest-1'
$baseTime = [datetime]::Parse('2026-12-25T10:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
$policyFile = '{00000000-0000-0000-0000-000000000801}.cip'
$enforcedSha = ('ab' * 32)
$work = New-TestWorkspace
$subscription = '00000000-0000-0000-0000-000000000101'
$previousSubscription = $env:AZURE_SUBSCRIPTION_ID
$env:AZURE_SUBSCRIPTION_ID = $subscription

function Get-OptionValue {
    param([object[]] $Arguments, [string] $Name)
    $index = [array]::IndexOf(@($Arguments), $Name)
    if ($index -lt 0) { return $null }
    return $Arguments[$index + 1]
}

function New-Answer {
    param([string] $Json = '', [int] $ExitCode = 0, [string] $Error = '')
    return [pscustomobject]@{ ExitCode = $ExitCode; StdOut = $(if ($Json) { @($Json) } else { @() }); StdErr = $(if ($Error) { @($Error) } else { @() }) }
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
    param([string[]] $Reasons)
    $document = [ordered]@{
        schema = 1; ready = $false; imageVersion = '2026.12.4'; windowsBuild = '26200.1234'; profile = 'posttest'; reasons = @($Reasons)
        checks = [ordered]@{ firstBootCompleted = $true; rebootDone = $true; captureLeftoverProfile = $true; buildMarkerAbsent = $true; xamlFixPresent = $true }
        time = '2026-12-25T10:30:00Z'
    }
    return ($document | ConvertTo-Json -Depth 5 -Compress)
}

function Format-SimTime {
    param([datetime] $Time)
    return $Time.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
}

# --- De nep-VM voor de variant ---

# Scenario's: enforced (de verbodsbasis wordt gehandhaafd en de agent blijft antwoorden), fired (de gehandhaafde variant breekt de agent: de herstelknop gaat af, zet de auditkopie terug en herstart), dead (de agent komt
# nooit terug en de herstelknop gaat niet af), fired-late (de variant werkt voor de probe, de herstelknop gaat af tijdens de tests), build-fails, activate-fails, not-enforced (geladen maar niet gehandhaafd),
# unchanged (de herstart laadt de variant niet) en state-unreadable (de staat voor de activering is niet te lezen).
function Reset-Sim {
    param([string] $Scenario = 'enforced', [hashtable] $Option = @{})
    $defaults = @{ FireAfterMinutes = 0; CanarySeconds = 30; Blocks = 'default'; LanguageMode = 'ConstrainedLanguage'; TaskRemoveFails = $false; WindowFails = $false }
    foreach ($key in $Option.Keys) { $defaults[$key] = $Option[$key] }
    $script:Now = $baseTime
    Clear-AzDeploymentValidation
    $script:Calls = [System.Collections.Generic.List[string]]::new()
    $script:Sim = [pscustomobject]@{
        Scenario = $Scenario
        Option = $defaults
        Parts = [System.Collections.Generic.List[string]]::new()
        Chunks = @{}
        Restarts = 0
        Loaded = 'audit'
        Staged = $false
        BootUtc = $baseTime.AddMinutes(-20)
        TaskRegistered = $false
        TaskFireUtc = $null
        TaskRan = $false
        TaskLastRunUtc = $null
        DownUntil = $null
        Dead = $false
        MinutesAsked = 0
        ActivatedPath = ''
        ProbeCalls = 0
        Deleted = 0
    }
    Set-AzSafeRunner -Runner {
        param($Arguments)
        $words = @($Arguments | Where-Object { $_ -notlike '-*' } | Select-Object -First 3)
        $command = if ($words.Count -ge 3 -and $words[0] -in 'deployment', 'image', 'sig') { $words -join ' ' } else { ($words | Select-Object -First 2) -join ' ' }
        $script:Calls.Add($command)
        $answer = Invoke-SimCommand -Command $command -Arguments @($Arguments)
        if ($null -eq $answer) { $answer = [pscustomobject]@{ ExitCode = 0; StdOut = @(); StdErr = @() } }
        $answer
    }
}

# De herstelknop gaat af als het tijdstip voorbij is (alleen in de scenario's waarin ze afgaat): de auditkopie komt terug, de VM herstart en de agent antwoordt na 2 minuten weer.
function Update-Sim {
    $sim = $script:Sim
    if ($sim.TaskRegistered -and -not $sim.TaskRan -and $sim.Scenario -in 'fired', 'fired-late' -and $script:Now -ge $sim.TaskFireUtc) {
        $sim.TaskRan = $true
        $sim.TaskLastRunUtc = $sim.TaskFireUtc
        $sim.Loaded = 'recovery'
        $sim.BootUtc = $sim.TaskFireUtc.AddSeconds(15)
        $sim.DownUntil = $sim.TaskFireUtc.AddSeconds(135)
        $sim.Dead = $false
    }
}

function Get-SimAgentUp {
    $sim = $script:Sim
    Update-Sim
    if ($sim.Dead) { return $false }
    if ($null -ne $sim.DownUntil -and $script:Now -lt $sim.DownUntil) { return $false }
    return $true
}

function New-SimDenyLine {
    $sim = $script:Sim
    $version = switch ($sim.Loaded) { 'enforced' { '1.0.0.1' } 'recovery' { '1.0.0.2' } default { '1.0.0.0' } }
    $audit = ($sim.Loaded -ne 'enforced')
    return [pscustomobject]@{ Version = $version; Audit = $audit; Active = $(if ($sim.Scenario -eq 'not-enforced' -and $sim.Loaded -eq 'enforced') { 'False' } else { 'True' }) }
}

function Get-SimControlAnswer {
    param([string] $Text)
    $sim = $script:Sim
    $part = [regex]::Match($Text, "(?m)^\`$RiseVariantPart = '([a-z]+)'").Groups[1].Value
    $sim.Parts.Add($part)
    $lang = $sim.Option.LanguageMode
    switch ($part) {
        'state' {
            if ($sim.Scenario -eq 'state-unreadable' -and $sim.Loaded -eq 'audit' -and -not $sim.Staged) { return 'RISE-VCONTROL {"ok":false,"part":"state","now":"","boot":"","lang":"FullLanguage","policies":-1}' }
            $deny = New-SimDenyLine
            $lang = $(if ($sim.Loaded -eq 'audit') { 'FullLanguage' } else { $sim.Option.LanguageMode })
            return ("TIJD nu $(Format-SimTime $script:Now); taalmodus van deze sessie $lang`nBELEID deny RISE-AppControl-Deny version $($deny.Version)`n" + 'RISE-VCONTROL {"ok":true,"part":"state","now":"' + (Format-SimTime $script:Now) + '","boot":"' + (Format-SimTime $sim.BootUtc) + '","lang":"' + $lang + '","denyVersion":"' + $deny.Version + '","denyActive":"' + $deny.Active + '","denyAudit":"' + $deny.Audit.ToString().ToLowerInvariant() + '","allowVersion":"1.0.0.0","allowActive":"True","allowAudit":"true","policies":2}')
        }
        'activate' {
            $sha = [regex]::Match($Text, "(?m)^\`$RiseVariantCipSha = '([0-9a-f]{64})'").Groups[1].Value
            $sim.ActivatedPath = [regex]::Match($Text, "(?m)^\`$RiseVariantCip = '([^']*)'").Groups[1].Value
            if ($sim.Scenario -eq 'activate-fails') { return "ACTIVEER CiTool --update-policy gaf afsluitcode 5`nRISE-VCONTROL {`"ok`":false,`"part`":`"activate`",`"exit`":5}" }
            if ($sha -ne $enforcedSha) { return 'RISE-VCONTROL {"ok":false,"part":"activate","reason":"sha256"}' }
            $sim.Staged = $true
            return "ACTIVEER CiTool --update-policy gaf afsluitcode 0`nRISE-VCONTROL {`"ok`":true,`"part`":`"activate`",`"exit`":0}"
        }
        'task' {
            if (-not $sim.TaskRegistered) { return 'RISE-VCONTROL {"ok":true,"part":"task","found":"false","ran":"false"}' }
            $ran = $(if ($sim.TaskRan) { 'true' } else { 'false' })
            return ('TAAK RISE-Variant-Recovery bestaat' + "`n" + 'RISE-VCONTROL {"ok":true,"part":"task","found":"true","ran":"' + $ran + '","state":"Ready","lastResult":"0","last":"' + $(if ($sim.TaskRan) { Format-SimTime $sim.TaskLastRunUtc } else { '' }) + '"}')
        }
        'remove' {
            if ($sim.Option.TaskRemoveFails) { return 'HERSTELKNOP RISE-Variant-Recovery: NIET weggehaald' + "`n" + 'RISE-VCONTROL {"ok":false,"part":"remove","existed":"true","removed":"false"}' }
            $existed = $sim.TaskRegistered
            $sim.TaskRegistered = $false
            return ('HERSTELKNOP RISE-Variant-Recovery: weggehaald' + "`n" + 'RISE-VCONTROL {"ok":true,"part":"remove","existed":"' + $existed.ToString().ToLowerInvariant() + '","removed":"true"}')
        }
        'window' {
            if ($sim.Option.WindowFails) { return 'RISE-VCONTROL {"ok":false,"part":"window","reason":"read"}' }
            $rows = @(
                'BLOK 4x msbuild.exe | pad <vol>\Windows\Microsoft.NET\Framework64\v4.0.30319\msbuild.exe | proces cmd.exe | uitgever Microsoft Windows | niveau 8 | beleid RISE-AppControl-Deny'
                'BLOK 2x wsl.exe | pad <vol>\Windows\System32\wsl.exe | proces cmd.exe | uitgever Microsoft Windows | niveau 8 | beleid RISE-AppControl-Deny'
            )
            if ($sim.Option.Blocks -eq 'agent') { $rows = @('BLOK 9x waappagent.exe | pad <vol>\WindowsAzure\GuestAgent_2.7.41491.1175\WaAppAgent.exe | proces services.exe | uitgever - | niveau 0 | beleid RISE-AppControl-Deny') + $rows }
            if ($sim.Option.Blocks -eq 'none') { $rows = @() }
            $total = 0
            foreach ($row in $rows) { $total += [int] ([regex]::Match($row, '^BLOK ([0-9]+)x').Groups[1].Value) }
            return ((@($rows) + ('RISE-VCONTROL {"ok":true,"part":"window","blocks":' + $total + ',"distinct":' + @($rows).Count + ',"read":' + ($total * 2) + ',"capped":"false","first":"2026-12-25T10:20:00Z","last":"2026-12-25T10:45:00Z"}')) -join "`n")
        }
    }
    return 'RISE-VCONTROL {"ok":false,"part":"x","reason":"unknown-part"}'
}

function Get-SimBuildAnswer {
    param([string] $Text)
    $sim = $script:Sim
    $minutes = [int] ([regex]::Match($Text, '(?m)^\$RiseVariantMinutes = ([0-9]+)').Groups[1].Value)
    $sim.MinutesAsked = $minutes
    if ($sim.Scenario -eq 'build-fails') { return 'RISE-VARIANT {"ok":false,"action":"build","reason":"deny-not-active","detail":"de verbodsbasis van het image is niet actief"}' }
    $fireMinutes = $(if ([int] $sim.Option.FireAfterMinutes -gt 0) { [int] $sim.Option.FireAfterMinutes } else { $minutes })
    $sim.TaskRegistered = $true
    $sim.TaskFireUtc = $script:Now.AddMinutes($fireMinutes)
    $shownFire = $script:Now.AddMinutes($minutes)
    return ("VARIANT bronnen: 2 bestanden`nVARIANT actief: verbodsbasis versie 1.0.0.0 (audit)`n" + 'RISE-VARIANT {"ok":true,"action":"build","activeVersion":"1.0.0.0","activeAudit":true,"allowVersion":"1.0.0.0","enforcedVersion":"1.0.0.1","recoveryVersion":"1.0.0.2","cip":"' + $policyFile + '","enforcedSha":"' + $enforcedSha + '","recoverySha":"' + ('cd' * 32) + '","denyRules":46,"minutes":' + $minutes + ',"nowUtc":"' + (Format-SimTime $script:Now) + '","fireUtc":"' + (Format-SimTime $(if ($sim.Option.FireAfterMinutes -gt 0) { $sim.TaskFireUtc } else { $shownFire })) + '","bootUtc":"' + (Format-SimTime $sim.BootUtc) + '","task":"RISE-Variant-Recovery"}')
}

function Invoke-SimCommand {
    param([string] $Command, [object[]] $Arguments)
    $sim = $script:Sim
    switch ($Command) {
        'sig image-version show' {
            $summary = @([ordered]@{ region = 'West Europe'; state = 'Completed'; details = ''; progress = 100 })
            return New-Answer -Json ([ordered]@{ provisioningState = 'Succeeded'; replicationStatus = [ordered]@{ aggregatedState = 'Completed'; summary = $summary } } | ConvertTo-Json -Depth 5 -Compress)
        }
        'deployment group validate' { return $null }
        'deployment group create' { return $null }
        'vm get-instance-view' {
            return New-Answer -Json $(if (Get-SimAgentUp) { 'Ready' } else { 'Not Ready' })
        }
        'vm restart' {
            $sim.Restarts++
            if ($sim.Staged -and $sim.Loaded -eq 'audit') {
                if ($sim.Scenario -in 'enforced', 'not-enforced', 'fired', 'dead', 'fired-late') { $sim.Loaded = 'enforced' }
                if ($sim.Scenario -eq 'dead' -or $sim.Scenario -eq 'fired') { $sim.Dead = $true }
            }
            $sim.BootUtc = $script:Now
            $sim.DownUntil = $script:Now.AddSeconds(60)
            return $null
        }
        'vm delete' { $sim.Deleted++; return $null }
        'vm run-command' {
            $scriptFile = ([string] (Get-OptionValue -Arguments $Arguments -Name '--scripts')).TrimStart('@')
            $text = Get-Content -LiteralPath $scriptFile -Raw
            if (-not (Get-SimAgentUp)) { return New-Answer -ExitCode 1 -Error 'ERROR: (VMAgentStatusCommunicationError) de VM-agent antwoordt niet' }
            if ($text -match 'RISE-ENTRA \{') { return New-RunCommandAnswer -StdOut 'RISE-ENTRA {"azureAdJoined":"YES","domainJoined":"NO"}' }
            if ($text.Trim() -eq 'C:\RISE\probe.ps1') {
                $sim.ProbeCalls++
                $reasons = @('appcontrol-allow-not-enforced')
                if ($sim.Loaded -ne 'enforced') { $reasons += 'appcontrol-deny-not-enforced' }
                return New-RunCommandAnswer -StdOut (New-ProbeText -Reasons $reasons)
            }
            $chunk = [regex]::Match($text, "(?s)\A\`$RiseOverlayIndex = (\d+)\r?\n\`$RiseOverlayData = '([^']*)'\r?\n(\`$RiseOverlayStaging = '([^']*)'\r?\n)?")
            if ($chunk.Success) {
                $index = [int] $chunk.Groups[1].Value
                $sim.Chunks[$index] = [pscustomobject]@{ Data = $chunk.Groups[2].Value; Staging = $chunk.Groups[4].Value }
                return New-RunCommandAnswer -StdOut ('RISE-OVERLAY-CHUNK {"ok":true,"index":' + $index + ',"length":' + $chunk.Groups[2].Value.Length + '}')
            }
            if ($text -match '(?m)^# Build-AppControlVariant\.ps1 - ') { return New-RunCommandAnswer -StdOut (Get-SimBuildAnswer -Text $text) }
            if ($text -match '(?m)^# Control-AppControlVariant\.ps1 - ') { return New-RunCommandAnswer -StdOut (Get-SimControlAnswer -Text $text) }
            return New-RunCommandAnswer -StdOut ''
        }
        default { return $null }
    }
}

# De kanarie heeft haar eigen toetsen (Test-BuildCanary.vm.ps1 en Test-BuildRounds.ps1): hier kost ze alleen tijd en meldt ze dat ze niet draaide.
function Invoke-EarlyCanaryStep {
    param([object] $Session, [string] $When = '')
    & $Session.Sleep ([int] $script:Sim.Option.CanarySeconds)
    return [pscustomobject]@{ Attempted = $true; When = $When; Detail = ''; Timeline = $null; SnapshotUtc = (& $Session.Clock); Canary = (New-CanarySkipped -Reason 'nepkanarie in de test') }
}

function New-Session {
    $directory = Join-Path $work ('s-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    New-Item -ItemType Directory -Force -Path $directory | Out-Null
    return [pscustomobject]@{
        ResourceGroup = $runGroup
        VmName = $vmName
        WorkDirectory = $directory
        Mode = 'audit'
        Sleep = { param($Seconds) $script:Now = $script:Now.AddSeconds($Seconds) }
        Clock = { $script:Now = $script:Now.AddSeconds(1); $script:Now }
    }
}

$script:VariantSettings = [pscustomobject]@{
    FirstBootTimeoutMinutes = 10
    AppControlVariant = [pscustomobject]@{ DenyBase = 'enforced'; AllowList = 'audit'; RecoveryMinutes = 60; Active = $true; FromConfig = $true }
}
$script:VariantContext = [pscustomobject]@{ RepositoryRoot = (Get-RepositoryRoot) }

# De aanvalstest en het lezen van de firewall van de eerste start hebben eigen tests; in de cyclus hieronder geven ze een vast antwoord.
function New-AcceptanceText {
    $results = [ordered]@{ 'ctl-run' = 'allowed'; cmd = 'blocked'; powershell = 'blocked'; msbuild = 'blocked'; 'exe-temp' = 'blocked'; wsl = 'absent' }
    return ([ordered]@{ schema = 1; pass = $true; setup = 'ok'; cleanup = $true; time = '2026-12-25T10:40:00Z'; results = $results; unexpected = @() } | ConvertTo-Json -Depth 5 -Compress)
}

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

# De context van de teststap, zoals de pipeline hem maakt, met of zonder Experiments (mode test) en met of zonder postBuild.appControlVariant.
function New-CycleContext {
    param([string] $Name, [string] $AppControlMode = 'audit', [bool] $Experiments = $true, [bool] $WithVariant = $true, [string] $DenyBase = '')

    $config = Read-ImageConfig -Path 'image/config/rise-test.json'
    $config.postBuild.enabled = $true
    $config.appControl.mode = $AppControlMode
    if ($DenyBase) { $config.appControl | Add-Member -NotePropertyName denyBase -NotePropertyValue $DenyBase -Force }
    $config.postBuild | Add-Member -NotePropertyName firstBootTimeoutMinutes -NotePropertyValue 10 -Force
    if ($WithVariant) {
        $config.postBuild | Add-Member -NotePropertyName appControlVariant -NotePropertyValue ([pscustomobject]@{ denyBase = 'enforced'; allowList = 'audit'; recoveryMinutes = 60 }) -Force
    }
    $directory = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path $directory | Out-Null
    $template = Join-Path $directory 'test-vm.json'
    [IO.File]::WriteAllText($template, '{}')
    return [pscustomobject]@{
        Config = $config
        ImageVersion = '2026.12.4'
        Versions = @([pscustomobject]@{ Gallery = 'rise_exam_primary'; ResourceGroup = 'rg-rise-gallery-primary'; Version = '2026.12.4'; State = 'Succeeded'; Ok = $true })
        WorkDirectory = $directory
        RepositoryRoot = (Get-RepositoryRoot)
        RunId = '1234567890'
        RunResourceGroup = $runGroup
        RunTags = [ordered]@{ 'rise-owner' = 'rise'; workload = 'rise'; 'rise-run' = '1234567890'; 'rise-created-utc' = '2026-12-25T10:00:00Z' }
        TestVmTemplate = $template
        TestVmSink = [System.Collections.Generic.List[object]]::new()
        Experiments = $Experiments
        Sleep = { param($Seconds) $script:Now = $script:Now.AddSeconds($Seconds) }
        Clock = { $script:Now = $script:Now.AddSeconds(1); $script:Now }
    }
}

# Een hele cyclus van een test-VM met de echte teststap en de nep-VM van de variant.
function Invoke-VariantCycle {
    param([string] $Name, [string] $Scenario = 'enforced', [hashtable] $Option = @{}, [string] $AppControlMode = 'audit', [bool] $Experiments = $true, [bool] $WithVariant = $true, [string] $DenyBase = '')

    Reset-Sim -Scenario $Scenario -Option $Option
    $context = New-CycleContext -Name $Name -AppControlMode $AppControlMode -Experiments $Experiments -WithVariant $WithVariant -DenyBase $DenyBase
    $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
    $hook = $captured.Value
    return [pscustomobject]@{
        Hook = $hook
        Cycle = $hook.Results[0]
        Output = $captured.Output
        Error = $captured.Error
        Sim = $script:Sim
        Lines = ($hook.Lines -join "`n")
        Section = ($hook.VariantLines -join "`n")
    }
}

# Draait de start van de variant met een bewaker, zoals de cyclus dat doet. Geeft de staat, de bewaker en een eventuele fout.
function Invoke-Start {
    param([string] $Scenario, [hashtable] $Option = @{}, [switch] $Complete, [int] $DeadlineMinutes = 0)
    Reset-Sim -Scenario $Scenario -Option $Option
    if ($DeadlineMinutes -gt 0) { Set-RunDeadline -Utc $baseTime.AddMinutes($DeadlineMinutes) }
    $session = New-Session
    $guard = Enter-VmGuard -Session $session
    $state = New-AppControlVariantState -Settings $script:VariantSettings
    $failure = ''
    try { Invoke-AppControlVariantStart -Session $session -Guard $guard -State $state -Context $script:VariantContext -Settings $script:VariantSettings }
    catch { $failure = $_.Exception.Message }
    finally { Set-RunDeadline -Utc $null }
    if ($Complete -and -not $failure) { Complete-AppControlVariant -Session $session -Guard $guard -State $state }
    $result = [pscustomobject]@{ State = $state; Guard = $guard; Failure = $failure; Session = $session }
    Exit-VmGuard
    return $result
}

# --- De toetsen ---

try {
    Invoke-ImageTest -Name 'Configuratie: postBuild.appControlVariant staat alleen in rise-smoke-test-variant.json (een kopie van rise-smoke-test.json), het schema weigert onbekende sleutels en een te korte of te lange knop, en fase 1 weigert allowList enforced' -Action {
        $withVariant = @(Get-ChildItem -LiteralPath (Join-Path (Get-RepositoryRoot) 'image\config') -Filter '*.json' -File | Where-Object {
                $json = Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json
                $postBuild = Get-OptionalProperty -InputObject $json -Name 'postBuild'
                $null -ne (Get-OptionalProperty -InputObject $postBuild -Name 'appControlVariant' -Default $null)
            } | ForEach-Object { $_.Name })
        Assert-Equal 'rise-smoke-test-variant.json' ($withVariant -join ',') 'alleen de eigen configuratie vraagt de variant, nooit een gewone'
        $base = Get-Content -LiteralPath (Join-Path (Get-RepositoryRoot) 'image\config\rise-smoke-test.json') -Raw | ConvertFrom-Json
        $copy = Get-Content -LiteralPath (Join-Path (Get-RepositoryRoot) 'image\config\rise-smoke-test-variant.json') -Raw | ConvertFrom-Json
        $copy.postBuild.PSObject.Properties.Remove('appControlVariant')
        Assert-Equal ($base | ConvertTo-Json -Depth 20) ($copy | ConvertTo-Json -Depth 20) 'verder is het rise-smoke-test.json'
        $config = Read-ImageConfig -Path 'image/config/rise-smoke-test-variant.json' -CheckPacks
        $settings = Get-PostBuildSettings -Config $config
        Assert-True ($settings.AppControlVariant.Active -and $settings.AppControlVariant.DenyBase -eq 'enforced' -and $settings.AppControlVariant.AllowList -eq 'audit' -and $settings.AppControlVariant.RecoveryMinutes -eq 60) 'de instellingen: de verbodsbasis gehandhaafd, de toegestane lijst audit, 60 minuten'
        $plain = Get-PostBuildSettings -Config (Read-ImageConfig -Path 'image/config/rise-smoke-test.json' -CheckPacks)
        Assert-True (-not $plain.AppControlVariant.Active -and -not $plain.AppControlVariant.FromConfig -and $plain.AppControlVariant.DenyBase -eq 'audit' -and $plain.AppControlVariant.AllowList -eq 'audit') 'zonder de sleutel verandert er niets: audit en audit'
        Assert-True (-not (Test-AppControlVariantRequested -Settings $plain) -and (Test-AppControlVariantRequested -Settings $settings) -and -not (Test-AppControlVariantRequested -Settings $null)) 'Test-AppControlVariantRequested'

        $text = Get-Content -LiteralPath (Join-Path (Get-RepositoryRoot) 'image\config\rise-smoke-test-variant.json') -Raw
        Assert-ImageConfig -ConfigText $text
        $mutations = @(
            @{ Pattern = 'schema'; Name = 'een onbekende sleutel'; Change = { param($c) $c.postBuild.appControlVariant | Add-Member -NotePropertyName extra -NotePropertyValue 'x' -Force } },
            @{ Pattern = 'schema'; Name = 'een onbekende modus'; Change = { param($c) $c.postBuild.appControlVariant.denyBase = 'maybe' } },
            @{ Pattern = 'schema'; Name = 'een knop van 5 minuten'; Change = { param($c) $c.postBuild.appControlVariant.recoveryMinutes = 5 } },
            @{ Pattern = 'schema'; Name = 'een knop van 120 minuten'; Change = { param($c) $c.postBuild.appControlVariant.recoveryMinutes = 120 } },
            @{ Pattern = 'fase 1'; Name = 'allowList enforced'; Change = { param($c) $c.postBuild.appControlVariant.allowList = 'enforced' } }
        )
        foreach ($mutation in $mutations) {
            $changed = Get-Content -LiteralPath (Join-Path (Get-RepositoryRoot) 'image\config\rise-smoke-test-variant.json') -Raw | ConvertFrom-Json
            & $mutation.Change $changed
            $threw = ''
            try { Assert-ImageConfig -ConfigText ($changed | ConvertTo-Json -Depth 10) } catch { $threw = $_.Exception.Message }
            Assert-True ($threw -match $mutation.Pattern) "$($mutation.Name) wordt geweigerd (fout: '$threw')"
        }
    }

    Invoke-ImageTest -Name 'Het pakket met de bronnen: twee bestanden (de generator en block-list.json), SHA-256 per bestand en van het geheel, stukken van hoogstens 20000 tekens die samen het pakket zijn, en de namen uit de verbodslijst' -Action {
        $package = New-AppControlVariantPackage -RepositoryRoot (Get-RepositoryRoot)
        Assert-Equal 'RiseAppControlPolicy.psm1,block-list.json' (@($package.Files | ForEach-Object { $_.Name }) -join ',') 'precies de twee bestanden'
        $folder = Join-Path (Get-RepositoryRoot) 'image\policy\appcontrol'
        foreach ($file in @($package.Files)) {
            $bytes = ConvertTo-LfBytes -Bytes ([IO.File]::ReadAllBytes((Join-Path $folder $file.Name)))
            Assert-Equal (Get-BytesSha256Hex -Bytes $bytes) $file.Sha256 "de SHA-256 van $($file.Name) is die van de bron (met LF)"
            Assert-True ($file.CompressedBytes -lt $file.Bytes) "$($file.Name) is gecomprimeerd"
        }
        Assert-Equal $package.Text (@($package.Chunks) -join '') 'de stukken zijn samen het pakket'
        Assert-True (@($package.Chunks | Where-Object { $_.Length -gt 20000 }).Count -eq 0 -and @($package.Chunks).Count -ge 2) 'stukken van hoogstens 20000 tekens'
        Assert-Equal (Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($package.Text))) $package.Sha256 'de SHA-256 van het geheel'
        Assert-True ($package.Text -match '^[A-Za-z0-9+/=|~._-]+$') 'het pakket heeft alleen tekens die Write-OverlayChunk.ps1 accepteert'
        Assert-True (@($package.BlockNames) -contains 'msbuild.exe' -and @($package.BlockNames) -contains 'wsl.exe' -and -not (@($package.BlockNames) -contains 'cmd.exe')) 'de namen uit de verbodslijst (msbuild en wsl wel, cmd niet)'
        $entries = @($package.Text.Split('~'))
        Assert-Equal 2 $entries.Count 'twee vermeldingen'
        foreach ($entry in $entries) {
            $fields = $entry.Split('|')
            $stream = [IO.Compression.GZipStream]::new([IO.MemoryStream]::new([Convert]::FromBase64String($fields[3])), [IO.Compression.CompressionMode]::Decompress)
            $output = [IO.MemoryStream]::new()
            $stream.CopyTo($output)
            Assert-Equal $fields[1] (Get-BytesSha256Hex -Bytes $output.ToArray()) "de vermelding $($fields[0]) pakt uit tot het bestand met de SHA-256 erbij"
        }

        $script = New-VariantScriptText -Name 'Control-AppControlVariant.ps1' -Variable ([ordered]@{ RiseVariantPart = 'state'; RiseVariantRoot = 'C:\Windows\Temp\rise-variant'; RiseVariantCipSha = ('ab' * 32) })
        Assert-True ($script.StartsWith("`$RiseVariantPart = 'state'`n`$RiseVariantRoot = 'C:\Windows\Temp\rise-variant'`n`$RiseVariantCipSha = '$('ab' * 32)'`n# Control-AppControlVariant.ps1 - ")) 'het voorvoegsel met de variabelen en dan het script'
        $count = New-VariantScriptText -Name 'Build-AppControlVariant.ps1' -Variable ([ordered]@{ RiseVariantChunks = 2; RiseVariantMinutes = 60 })
        Assert-True ($count.StartsWith("`$RiseVariantChunks = 2`n`$RiseVariantMinutes = 60`n")) 'een getal staat zonder aanhalingstekens'
        foreach ($name in 'Control-AppControlVariant.ps1', 'Build-AppControlVariant.ps1') {
            $body = Get-RunCommandScriptText -Name $name
            Assert-True ($body.Length -lt 40000) "$name blijft onder de 40 KB voor Run Command ($($body.Length) tekens)"
        }
        foreach ($hostile in @("x'; Remove-Item C:\ -Recurse; '", 'a"b', "line`nbreak", 'dollar$x')) {
            Assert-Throws { New-VariantScriptText -Name 'Control-AppControlVariant.ps1' -Variable ([ordered]@{ RiseVariantPart = $hostile }) } 'Ongeldige waarde' "een waarde met een aanhalingsteken, regeleinde of dollarteken wordt geweigerd: $($hostile.Substring(0, [math]::Min(10, $hostile.Length)))"
        }
        Assert-Throws { New-VariantScriptText -Name 'Control-AppControlVariant.ps1' -Variable ([ordered]@{ Other = 'x' }) } 'Ongeldige naam' 'een variabele zonder het voorvoegsel RiseVariant wordt geweigerd'
        $marker = ConvertFrom-VariantMarker -Text "VARIANT regel`nRISE-VARIANT {`"ok`":true,`"n`":1}`nRISE-VARIANT {`"ok`":false,`"n`":2}" -Marker 'RISE-VARIANT'
        Assert-True ($marker.n -eq 2 -and $marker.ok -eq $false) 'de laatste resultaatregel telt'
        Assert-True ($null -eq (ConvertFrom-VariantMarker -Text 'RISE-VARIANT {kapot' -Marker 'RISE-VARIANT') -and $null -eq (ConvertFrom-VariantMarker -Text '' -Marker 'RISE-VARIANT')) 'een kapotte of lege uitvoer geeft niets'
    }

    Invoke-ImageTest -Name 'De variant, scenario gehandhaafd: bouwen, de herstelknop, activeren, herstarten, de agent terug, de probe en de kanarie in het gehandhaafde venster; aan het einde de 3077-lijst en de herstelknop weg' -Action {
        $run = Invoke-Start -Scenario 'enforced' -Complete
        $state = $run.State
        $sim = $script:Sim
        Assert-Equal '' $run.Failure "geen fout (fout: '$($run.Failure)')"
        Assert-Equal 'gehandhaafd' $state.Outcome 'de uitkomst'
        Assert-True ($state.Enforced -and $state.Fired -eq $false) 'gehandhaafd en de herstelknop is niet afgegaan'
        Assert-Equal 'state,activate,state,state,task,state,window,remove' ($sim.Parts -join ',') 'de volgorde: staat voor, activeren, staat na de herstart, staat na de probe, taak, staat, venster en weghalen'
        Assert-Equal 1 $sim.Restarts 'een herstart door de pipeline'
        Assert-Equal 2 @($sim.Chunks.Keys).Count 'de bronnen gingen in twee stukken naar de VM'
        Assert-True (@($sim.Chunks.Values | Where-Object { $_.Staging -ne 'C:\Windows\Temp\rise-variant\chunks' }).Count -eq 0) 'in de eigen map van de variant, niet die van de overlay'
        Assert-Equal 60 $sim.MinutesAsked 'de herstelknop kreeg 60 minuten'
        Assert-Equal ('C:\Windows\Temp\rise-variant\enforced\' + $policyFile) $sim.ActivatedPath 'CiTool kreeg het gehandhaafde beleidsbestand'
        Assert-Equal 'enforced' $sim.Loaded 'de VM heeft de gehandhaafde versie geladen'
        Assert-True (-not $sim.TaskRegistered -and $state.Removal.Removed) 'de herstelknop is weggehaald'
        Assert-True ($run.Guard.Variant.Cleared) 'de bewaker wacht niet meer'
        Assert-True ($state.After.DenyVersion -eq '1.0.0.1' -and $state.After.DenyAudit -eq $false -and $state.After.Language -eq 'ConstrainedLanguage') 'de staat na de herstart: versie 1.0.0.1, geen audit, taalmodus Constrained'
        Assert-True ($state.Probe.Kind -eq 'not-ready' -and (@($state.Probe.Probe.reasons) -join ',') -eq 'appcontrol-allow-not-enforced') 'de probe: alleen de toegestane lijst is niet gehandhaafd (de verbodsbasis wel)'
        Assert-True ($null -ne $state.Canary -and $state.Canary.Attempted) 'de kanarie is gedraaid (hier de nepkanarie)'
        Assert-Equal 2 @($state.Window.Items).Count 'twee geblokkeerde bestanden'
        Assert-True ($state.Window.Items[0].Leaf -eq 'msbuild.exe' -and $state.Window.Items[0].Count -eq 4 -and $state.Window.Items[0].InBlockList -and $state.Window.Items[0].Publisher -eq 'Microsoft Windows') 'msbuild.exe: 4x, in de verbodslijst, met de uitgever'
        Assert-Equal 'gebouwd, herstelknop geplaatst|geactiveerd (CiTool --update-policy)|herstart van de VM|VM-agent weer bereikbaar|probe in het gehandhaafde venster|kanarie in het gehandhaafde venster' (@($state.Times | ForEach-Object { $_.Name }) -join '|') 'de tijden'
        Assert-True ($state.RecoveryUtc -gt $state.ActivatedUtc.AddMinutes(55) -and $state.GraceUntilUtc -eq $state.RecoveryUtc.AddMinutes(12)) 'het tijdstip van de herstelknop (60 minuten) en het venster van de bewaker (12 minuten erna)'
        Assert-True ((Get-AppControlVariantProblem -State $state).StartsWith('postBuild.appControlVariant staat aan, dus de test telt niet mee: experiment:')) 'de test telt nooit als geslaagd'
        Assert-Equal 0 @(Get-AppControlVariantWarning -State $state).Count 'gehandhaafd: geen waarschuwing'

        $result = [pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Variant = $state; Acceptance = $null }
        $text = (@(Get-AppControlVariantSectionLine -Result $result) -join "`n")
        Assert-True ($text.Contains('- Uitkomst: de verbodsbasis was na de herstart gehandhaafd en de agent bleef bereikbaar; de herstelknop is niet afgegaan.')) "de uitkomst`n$text"
        Assert-True ($text.Contains('actieve versie van de verbodsbasis 1.0.0.0 (audit), gehandhaafde variant 1.0.0.1, herstelvariant (auditkopie) 1.0.0.2; 46 verbodsregels')) 'de versies'
        Assert-True ($text.Contains('afgegaan: nee (de verbodsbasis heeft nog de versie van de variant (1.0.0.1); de taak is niet afgegaan); weggehaald na de tests')) 'de herstelknop: niet afgegaan en weggehaald'
        Assert-True ($text.Contains('Taalmodus van de Run Command op de VM: ConstrainedLanguage (de kanarie en de aanvalstest hebben FullLanguage nodig en kunnen dan niet draaien)')) 'de taalmodus'
        Assert-True ($text.Contains('| msbuild.exe | 4 | ja (verwacht) | Microsoft Windows | 8 | cmd.exe |') -and $text.Contains('alle geblokkeerde bestanden staan in block-list.json (verwacht)')) 'de lijst met blokkades, alle in de verbodslijst'
        Assert-True ($text.Contains('NIET gemeten: of Run Command in het gehandhaafde venster FullLanguage of Constrained Language Mode draait')) 'wat niet gemeten is'
        Assert-True ($text -notmatch '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}') 'geen ID in de sectie'
        Assert-True ((Get-AppControlVariantStatusText -State $state).StartsWith('de verbodsbasis was na de herstart gehandhaafd')) 'de zin voor de regel van de VM'
    }

    Invoke-ImageTest -Name 'De variant, scenario herstelknop tijdens de herstart: de gehandhaafde ronde breekt de VM-agent, de knop zet de auditkopie terug en herstart, en de post-mortem meldt wat er geblokkeerd werd' -Action {
        $run = Invoke-Start -Scenario 'fired' -Option @{ Blocks = 'agent' } -Complete
        $state = $run.State
        $sim = $script:Sim
        Assert-Equal '' $run.Failure "geen fout (fout: '$($run.Failure)')"
        Assert-Equal 'herstelknop-afgegaan' $state.Outcome 'de uitkomst'
        Assert-True ($state.Fired -eq $true -and $state.AgentLost -and $state.PostMortem -and -not $state.Enforced) 'afgegaan, agent verloren, post-mortem gedaan, niet gehandhaafd'
        Assert-Equal 'state,activate,state,window,task' ($sim.Parts -join ',') 'staat voor, activeren, staat na de knop, dan het venster en de taak (post-mortem); het einde doet niets meer'
        Assert-Equal 1 $sim.Restarts 'een herstart door de pipeline (die van de knop telt de nep-VM zelf)'
        Assert-True ($sim.TaskRan -and $sim.Loaded -eq 'recovery') 'de nep-herstelknop ging af en laadde de auditkopie'
        Assert-True $run.Guard.Variant.Cleared 'de bewaker wacht niet meer'
        $notes = (@($state.Notes) -join ' | ')
        Assert-True ($notes.Contains('de gehandhaafde ronde brak de VM-agent: dit werd geblokkeerd: waappagent.exe (9x, uitgever niet gemeld)')) "de melding noemt wat er geblokkeerd werd: $notes"
        $agentItem = @($state.Window.Items | Where-Object { $_.Leaf -eq 'waappagent.exe' })[0]
        Assert-True ($agentItem.Count -eq 9 -and -not $agentItem.InBlockList) 'waappagent.exe staat niet in de verbodslijst: onverwacht'
        Assert-Equal 1 @(Get-AppControlVariantWarning -State $state).Count 'een waarschuwing: de aanvalstest draaide niet in een gehandhaafde ronde'
        $text = (@(Get-AppControlVariantSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Variant = $state; Acceptance = $null })) -join "`n")
        Assert-True ($text.Contains('afgegaan: JA (de verbodsbasis heeft weer de herstelversie 1.0.0.2 (auditkopie)')) "de herstelknop ging af`n$text"
        Assert-True ($text.Contains('POST-MORTEM: de gehandhaafde ronde brak de VM-agent: dit werd geblokkeerd: waappagent.exe')) 'de POST-MORTEM-regel'
        Assert-True ($text.Contains('| waappagent.exe | 9 | **nee (onverwacht)** |') -and $text.Contains('(waappagent.exe')) 'de tabel markeert de onverwachte blokkade'
        Assert-True ((Get-AppControlVariantOutcomeText -State $state).StartsWith('de gehandhaafde ronde brak de VM-agent, de herstelknop ging af')) 'de uitkomst in woorden'
    }

    Invoke-ImageTest -Name 'De variant, scenario agent dood: de herstelknop gaat niet af; de pipeline wacht het venster van de knop plus de herstart af (alleen met de instance view) en gooit dan een fout' -Action {
        $run = Invoke-Start -Scenario 'dead'
        $state = $run.State
        $sim = $script:Sim
        Assert-True ($run.Failure.Contains('De gehandhaafde ronde brak de VM-agent en de VM was na het venster van de herstelknop')) "de fout: $($run.Failure)"
        Assert-Equal 'agent-dood-niet-hersteld' $state.Outcome 'de uitkomst'
        Assert-True ($state.AgentLost -and -not $state.Enforced -and $null -eq $state.Fired) 'agent verloren, niet gehandhaafd, de knop is niet als afgegaan vastgesteld'
        $waited = ($script:Now - $state.RestartedUtc).TotalMinutes
        Assert-True ($waited -ge 70.5 -and $waited -le 73.5) "de pipeline wachtte tot het einde van het venster (60 + 12 minuten na het bouwen): $([math]::Round($waited, 1)) minuten na de herstart"
        Assert-Equal 'state,activate' ($sim.Parts -join ',') 'er waren geen Run Commands in het venster (alleen leesaanroepen van de instance view)'
        Assert-Equal 0 $run.Guard.Reach.TotalFailures 'geen enkele Run Command mislukte'
        Assert-True ((@($state.Notes) -join ' ').Contains('niet terug binnen het venster van de herstelknop')) 'de notitie'
        Assert-True ((Get-AppControlVariantOutcomeText -State $state).StartsWith('de gehandhaafde ronde brak de VM-agent en de herstelknop herstelde hem niet')) 'de uitkomst in woorden'
    }

    Invoke-ImageTest -Name 'De variant, scenario herstelknop tijdens de tests: de variant werkt voor de probe en de kanarie, de knop gaat daarna af, en het einde meldt de post-mortem' -Action {
        $run = Invoke-Start -Scenario 'fired-late' -Option @{ FireAfterMinutes = 3; CanarySeconds = 600 } -Complete
        $state = $run.State
        $sim = $script:Sim
        Assert-Equal '' $run.Failure "geen fout (fout: '$($run.Failure)')"
        Assert-Equal 'herstelknop-afgegaan' $state.Outcome 'de uitkomst'
        Assert-True ($state.Enforced -and $state.Fired -eq $true -and $state.AgentLost -and $state.PostMortem) 'eerst gehandhaafd, daarna afgegaan, post-mortem gedaan'
        Assert-Equal 'state,activate,state,state,task,state,window,task' ($sim.Parts -join ',') 'de start, dan het einde: taak, staat, venster en taak'
        Assert-True ($null -eq $state.Removal -and $null -ne $state.Canary -and $state.Probe.Kind -eq 'not-ready') 'de taak is niet weggehaald (ze ging af); de probe en de kanarie draaiden in het gehandhaafde venster'
        Assert-True ((@($state.Notes) -join ' | ').Contains('de herstelknop ging af tijdens de tests (de verbodsbasis staat weer in audit): dit werd geblokkeerd: msbuild.exe (4x, uitgever Microsoft Windows)')) 'de melding'
        Assert-True $run.Guard.Variant.Cleared 'de bewaker wacht niet meer'
        $text = (@(Get-AppControlVariantSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Variant = $state; Acceptance = $null })) -join "`n")
        Assert-True ($text.Contains('afgegaan: JA') -and $text.Contains('een eenmalige taak die is afgegaan') -and $text.Contains('POST-MORTEM:')) 'de sectie: afgegaan, de taak is niet weggehaald, de post-mortem'
    }

    Invoke-ImageTest -Name 'De variant, bouwen mislukt: er wordt niets geactiveerd, niet herstart en geen herstelknop gezet' -Action {
        $run = Invoke-Start -Scenario 'build-fails' -Complete
        $state = $run.State
        $sim = $script:Sim
        Assert-Equal '' $run.Failure 'geen fout'
        Assert-Equal 'bouwen-mislukt' $state.Outcome 'de uitkomst'
        Assert-Equal '' ($sim.Parts -join ',') 'geen enkel controledeel draaide'
        Assert-True ($sim.Restarts -eq 0 -and -not $sim.TaskRegistered -and $null -eq $run.Guard.Variant) 'geen herstart, geen taak, de bewaker kreeg geen herstelknop'
        Assert-True ($state.Build.Reason -eq 'deny-not-active' -and (@($state.Notes) -join ' ').Contains('de varianten zijn niet gebouwd en er is niets geactiveerd')) 'de reden en de notitie'
        $text = (@(Get-AppControlVariantSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Variant = $state; Acceptance = $null })) -join "`n")
        Assert-True ($text.Contains('Bouwstap op de VM: mislukt (deny-not-active)')) 'de sectie noemt de bouwstap'
        Assert-True ((Get-AppControlVariantProblem -State $state).Contains('telt niet mee')) 'de test telt ook dan niet als geslaagd'
    }

    Invoke-ImageTest -Name 'De variant, activeren mislukt of de staat is onleesbaar: de herstelknop wordt weggehaald en de VM wordt niet herstart' -Action {
        $run = Invoke-Start -Scenario 'activate-fails' -Complete
        Assert-Equal 'activeren-mislukt' $run.State.Outcome 'activeren mislukt'
        Assert-Equal 'state,activate,remove' ($script:Sim.Parts -join ',') 'staat, activeren, de knop weghalen'
        Assert-True ($script:Sim.Restarts -eq 0 -and -not $script:Sim.TaskRegistered -and $run.Guard.Variant.Cleared) 'geen herstart, de knop is weg en de bewaker wacht niet meer'
        Assert-True ((@($run.State.Notes) -join ' ').Contains('CiTool activeerde de gehandhaafde variant niet')) 'de notitie'

        $run = Invoke-Start -Scenario 'state-unreadable' -Complete
        Assert-Equal 'staat-onleesbaar' $run.State.Outcome 'de staat is onleesbaar'
        Assert-Equal 'state,remove' ($script:Sim.Parts -join ',') 'staat, de knop weghalen: er is niets geactiveerd'
        Assert-True ($script:Sim.Restarts -eq 0 -and -not $script:Sim.TaskRegistered -and $run.Guard.Variant.Cleared) 'geen herstart, de knop is weg'
    }

    Invoke-ImageTest -Name 'De variant, geladen maar niet gehandhaafd, of niet geladen: de uitkomst zegt het, de knop wordt weggehaald en er komt een waarschuwing' -Action {
        foreach ($case in @(@{ Scenario = 'not-enforced'; Outcome = 'niet-gehandhaafd'; Text = 'geladen maar de verbodsbasis is niet gehandhaafd' }, @{ Scenario = 'unchanged'; Outcome = 'niet-geladen'; Text = 'niet geladen na de herstart' })) {
            $run = Invoke-Start -Scenario $case.Scenario -Complete
            $state = $run.State
            Assert-Equal '' $run.Failure "$($case.Scenario): geen fout"
            Assert-Equal $case.Outcome $state.Outcome "$($case.Scenario): de uitkomst"
            Assert-True (-not $state.Enforced -and $state.PostMortem) "$($case.Scenario): niet gehandhaafd en de post-mortem is gelezen"
            Assert-Equal 'state,activate,state,window,task,remove' ($script:Sim.Parts -join ',') "$($case.Scenario): de volgorde"
            Assert-True (-not $script:Sim.TaskRegistered -and $run.Guard.Variant.Cleared) "$($case.Scenario): de knop is weg en de bewaker wacht niet meer"
            Assert-True ((Get-AppControlVariantOutcomeText -State $state).Contains($case.Text)) "$($case.Scenario): de uitkomst in woorden"
            Assert-Equal 1 @(Get-AppControlVariantWarning -State $state).Count "$($case.Scenario): een waarschuwing"
        }
    }

    Invoke-ImageTest -Name 'De variant, te weinig tijd: de run heeft minder dan de knop plus 22 minuten, dus er gaat niets naar de VM; met genoeg tijd draait ze gewoon' -Action {
        $run = Invoke-Start -Scenario 'enforced' -DeadlineMinutes 80
        Assert-Equal 'overgeslagen-tijd' $run.State.Outcome 'overgeslagen'
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -eq 'vm run-command' }).Count 'er ging geen Run Command naar de VM'
        Assert-True ((@($run.State.Notes) -join ' ').Contains('de run heeft nog 79 minuten en de variant heeft er minstens 82 nodig')) "de notitie: $(@($run.State.Notes) -join ' ')"
        Assert-True ($null -eq $run.Guard.Variant) 'de bewaker kreeg geen herstelknop'
        $enough = Invoke-Start -Scenario 'enforced' -DeadlineMinutes 200
        Assert-Equal 'gehandhaafd' $enough.State.Outcome 'met genoeg tijd draait de variant'
    }

    Invoke-ImageTest -Name 'De bewaker: met de herstelknop van de variant geeft hij na 10 minuten niet op maar wacht hij met de instance view tot het venster voorbij is; zonder de knop, of na het venster, geeft hij op' -Action {
        $probeText = 'C:\RISE\probe.ps1'
        $callProbe = { param($Session) Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory -ScriptText $probeText -Description 'probe' }

        # a) zonder knop: de agent is weg; na 11 minuten geeft de bewaker op.
        Reset-Sim -Scenario 'dead'
        $script:Sim.Dead = $true
        $session = New-Session
        $guard = Enter-VmGuard -Session $session
        $first = & $callProbe $session
        Assert-True (-not $first.Success -and -not $first.Skipped) 'de eerste aanroep mislukt zonder dat de bewaker opgeeft'
        & $session.Sleep 660
        $second = & $callProbe $session
        Assert-True ($second.Skipped -and (Test-VmGuardGaveUp)) 'na 11 minuten zonder knop geeft de bewaker op'
        Assert-True ((Get-VmGuardGiveUpText).Contains('er liep geen veiligheidsnet') -and -not (Get-VmGuardGiveUpText).Contains('herstelknop')) 'de tekst noemt geen herstelknop'
        Exit-VmGuard

        # b) met de knop op 25 minuten: de agent komt terug na de herstart van de knop; de bewaker wacht en de aanroep slaagt.
        Reset-Sim -Scenario 'fired'
        $script:Sim.Dead = $true
        $script:Sim.TaskRegistered = $true
        $script:Sim.TaskFireUtc = $baseTime.AddMinutes(25)
        $session = New-Session
        $guard = Enter-VmGuard -Session $session
        Set-VmGuardVariant -Guard $guard -RecoveryUtc $baseTime.AddMinutes(25) -MarginMinutes 12
        $first = & $callProbe $session
        Assert-True (-not $first.Success -and -not $first.Skipped) 'de eerste aanroep mislukt'
        & $session.Sleep 660
        $second = & $callProbe $session
        Assert-True ($second.Success -and -not $guard.Reach.GaveUp) 'na 11 minuten wacht de bewaker door en de aanroep slaagt nadat de knop de agent herstelde'
        Assert-True ($guard.Reach.ExcusedSeconds -gt 600 -and $script:Sim.TaskRan) 'de wachttijd telt als verontschuldigd en de knop ging af'
        Exit-VmGuard

        # c) met de knop op 5 minuten (venster tot 17 minuten) en een knop die niets doet: na het venster geeft de bewaker op, en de tekst noemt de knop.
        Reset-Sim -Scenario 'dead'
        $script:Sim.Dead = $true
        $session = New-Session
        $guard = Enter-VmGuard -Session $session
        Set-VmGuardVariant -Guard $guard -RecoveryUtc $baseTime.AddMinutes(5) -MarginMinutes 12
        $first = & $callProbe $session
        & $session.Sleep 660
        $second = & $callProbe $session
        Assert-True ($second.Skipped -and $guard.Reach.GaveUp) 'na het venster geeft de bewaker op'
        Assert-True ((Get-VmGuardGiveUpText).Contains('de herstelknop van de gehandhaafde variant') -and (Get-VmGuardGiveUpText).Contains('herstelde de agent niet')) 'de tekst noemt de herstelknop'
        Exit-VmGuard

        # d) een knop die is weggehaald of afgegaan (Cleared) houdt de bewaker niet meer tegen.
        Reset-Sim -Scenario 'dead'
        $script:Sim.Dead = $true
        $session = New-Session
        $guard = Enter-VmGuard -Session $session
        Set-VmGuardVariant -Guard $guard -RecoveryUtc $baseTime.AddMinutes(25) -MarginMinutes 12
        Clear-VmGuardVariant -Guard $guard
        [void] (& $callProbe $session)
        & $session.Sleep 660
        $again = & $callProbe $session
        Assert-True ($again.Skipped -and $guard.Reach.GaveUp) 'een weggehaalde knop wordt niet meer afgewacht'
        Exit-VmGuard
        Assert-True ($null -eq (Get-VmGuardPending -Guard $guard -Now $baseTime)) 'zonder knop en zonder net wacht de bewaker op niets'
        $guard2 = New-VmGuard -Session $session
        Set-VmGuardVariant -Guard $guard2 -RecoveryUtc $baseTime.AddMinutes(25) -MarginMinutes 12
        $pending = Get-VmGuardPending -Guard $guard2 -Now $baseTime
        Assert-True ($pending.What -eq 'de herstelknop van de gehandhaafde variant loopt' -and $pending.Until -eq $baseTime.AddMinutes(37)) 'de bewaker wacht op de herstelknop tot het einde van het venster'
    }

    Invoke-ImageTest -Name 'De launcher-helper (haak voor Build-LaunchHelper.ps1 van de eigenaar van de payload): zonder script doet de plaatshouder niets en de sectie zegt het; een haak die mislukt stopt de variant voor er iets is gebouwd; een haak die slaagt laat de keten doorgaan' -Action {
        $run = Invoke-Start -Scenario 'enforced' -Complete
        $helper = $run.State.LaunchHelper
        Assert-True ($null -ne $helper -and -not $helper.Ran -and $helper.Ok -and $helper.Detail.StartsWith('plaatshouder:')) 'de plaatshouder: niet gedraaid, niet mislukt, met de reden'
        Assert-Equal 'gehandhaafd' $run.State.Outcome 'de keten loopt gewoon door'
        $text = (@(Get-AppControlVariantSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Variant = $run.State; Acceptance = $null })) -join "`n")
        Assert-True ($text.Contains('- Launcher-helper (RiseLaunch.exe') -and $text.Contains('niet gebouwd (plaatshouder: Build-LaunchHelper.ps1') -and $text.Contains('NIET gemeten (draait Run Command dan in Constrained Language Mode')) "de sectie noemt de helper`n$text"
        try {
            $script:VariantLaunchHelperHook = { param($Session, $State, $Settings) [pscustomobject]@{ Ran = $true; Ok = $false; Detail = 'csc.exe gaf afsluitcode 1' } }
            $failed = Invoke-Start -Scenario 'enforced' -Complete
            Assert-Equal 'launcher-helper-mislukt' $failed.State.Outcome 'een haak die mislukt'
            Assert-Equal '' ($script:Sim.Parts -join ',') 'er is geen enkel controledeel gedraaid'
            Assert-True ($script:Sim.Restarts -eq 0 -and $script:Sim.Chunks.Count -eq 0 -and -not $script:Sim.TaskRegistered -and $null -eq $failed.Guard.Variant) 'niets gebouwd, geen stuk gestuurd, geen herstelknop, niet herstart'
            Assert-True ((@($failed.State.Notes) -join ' ').Contains('de launcher-helper kon niet worden gebouwd: csc.exe gaf afsluitcode 1; er is niets geactiveerd')) 'de notitie'
            Assert-True ((Get-AppControlVariantOutcomeText -State $failed.State).StartsWith('niet geactiveerd: de launcher-helper kon niet worden gebouwd')) 'de uitkomst in woorden'
            $failedText = (@(Get-AppControlVariantSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Variant = $failed.State; Acceptance = $null })) -join "`n")
            Assert-True ($failedText.Contains('Launcher-helper (RiseLaunch.exe') -and $failedText.Contains('NIET gebouwd (csc.exe gaf afsluitcode 1)')) 'de sectie: NIET gebouwd met de reden'

            $script:VariantLaunchHelperHook = { param($Session, $State, $Settings) [pscustomobject]@{ Ran = $true; Ok = $true; Detail = '' } }
            $built = Invoke-Start -Scenario 'enforced' -Complete
            Assert-Equal 'gehandhaafd' $built.State.Outcome 'een haak die slaagt: de keten gaat door'
            $builtText = (@(Get-AppControlVariantSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Variant = $built.State; Acceptance = $null })) -join "`n")
            Assert-True ($builtText.Contains('gebouwd op de test-VM voor de variant')) 'de sectie: gebouwd'
        }
        finally {
            $script:VariantLaunchHelperHook = $null
        }
    }

    Invoke-ImageTest -Name 'De cyclus: met Experiments (mode test) en postBuild.appControlVariant draait de stap variant tussen het bewijs en de aanvalstest en variant-einde na de eindstand; de test telt nooit als geslaagd' -Action {
        $run = Invoke-VariantCycle -Name 'cycle-1'
        $cycle = $run.Cycle
        Assert-Equal '' $run.Error "geen fout van de teststap: $($run.Error)"
        Assert-Equal '' $cycle.Failure "geen fout van de cyclus: $($cycle.Failure)"
        Assert-True ($null -ne $cycle.Variant -and $cycle.Variant.Outcome -eq 'gehandhaafd') "de variant draaide en was gehandhaafd (uitkomst: $($cycle.Variant.Outcome); notities: $(@($cycle.Variant.Notes) -join ' | '))"
        $steps = @($cycle.Steps | ForEach-Object { $_.Name })
        $iEvidence = [array]::IndexOf($steps, 'bewijs')
        $iVariant = [array]::IndexOf($steps, 'variant')
        $iAcceptance = [array]::IndexOf($steps, 'aanvalstest')
        $iEnd = [array]::IndexOf($steps, 'eindstand')
        $iFinish = [array]::IndexOf($steps, 'variant-einde')
        Assert-True ($iEvidence -ge 0 -and $iVariant -gt $iEvidence -and $iAcceptance -gt $iVariant -and $iEnd -gt $iAcceptance -and $iFinish -gt $iEnd) "de volgorde van de stappen: $($steps -join ', ')"
        Assert-True (-not $cycle.Passed -and -not $run.Hook.Passed) 'de test telt nooit als geslaagd'
        Assert-Equal 1 @($cycle.Problems | Where-Object { $_.StartsWith('postBuild.appControlVariant staat aan, dus de test telt niet mee') }).Count 'het bezwaar staat in de problemen'
        Assert-True ($cycle.Deleted -and $run.Sim.Deleted -ge 1) 'de VM is verwijderd'
        Assert-Equal 'state,activate,state,state,task,state,window,remove' ($run.Sim.Parts -join ',') 'de delen van de variant op de VM'
        Assert-True ($run.Section.Contains('#### Test-VM 1') -and $run.Section.Contains('- Uitkomst: de verbodsbasis was na de herstart gehandhaafd')) "de sectie: $($run.Section)"
        Assert-True ($run.Section.Contains('voorbereiding ok; geblokkeerd 4, toegestaan 1, afwezig 1, niet te beoordelen 0')) 'de aanvalstest van deze VM staat in de sectie'
        Assert-True ($run.Lines.Contains("Gehandhaafde variant (experiment, verbodsbasis op de test-VM): de verbodsbasis was na de herstart gehandhaafd")) "de regel van de VM: $($run.Lines)"
        Assert-True ($run.Output.Contains('De gehandhaafde variant (verbodsbasis) is op de test-VM geactiveerd')) 'de uitvoer meldt de activering'
    }

    Invoke-ImageTest -Name 'De cyclus: zonder Experiments (mode build of check) of zonder de sleutel draait de variant niet en raakt ze de VM niet' -Action {
        foreach ($case in @(@{ Name = 'cycle-2a'; Experiments = $false; WithVariant = $true }, @{ Name = 'cycle-2b'; Experiments = $true; WithVariant = $false })) {
            $run = Invoke-VariantCycle -Name $case.Name -Experiments $case.Experiments -WithVariant $case.WithVariant
            Assert-True ($null -eq $run.Cycle.Variant) "$($case.Name): geen variant"
            Assert-Equal 0 @($run.Sim.Parts).Count "$($case.Name): geen controledeel op de VM"
            Assert-Equal 0 @($run.Hook.VariantLines).Count "$($case.Name): geen sectie"
            Assert-True (-not (@($run.Cycle.Steps | ForEach-Object { $_.Name }) -contains 'variant')) "$($case.Name): geen stap variant"
            Assert-Equal 0 @($run.Cycle.Problems | Where-Object { $_ -match 'appControlVariant' }).Count "$($case.Name): geen bezwaar van de variant"
            Assert-Equal 0 $run.Sim.Chunks.Count "$($case.Name): geen stuk naar de VM"
        }
    }

    Invoke-ImageTest -Name 'De cyclus: in de modus enforced van het image wordt de variant overgeslagen met een waarschuwing' -Action {
        $run = Invoke-VariantCycle -Name 'cycle-3' -AppControlMode 'enforced'
        Assert-True ($null -eq $run.Cycle.Variant) 'geen variant'
        Assert-Equal 0 @($run.Sim.Parts).Count 'geen controledeel op de VM'
        Assert-Equal 1 @($run.Cycle.Warnings | Where-Object { $_.Contains('werkt alleen als appControl.mode audit is') }).Count 'de waarschuwing'
    }

    Invoke-ImageTest -Name 'De cyclus: is de verbodsbasis van het image al gehandhaafd (appControl.denyBase enforced, een gemengde ronde), dan is er geen auditversie om te vervangen en wordt de variant overgeslagen met een waarschuwing' -Action {
        $run = Invoke-VariantCycle -Name 'cycle-3b' -DenyBase 'enforced'
        Assert-True ($null -eq $run.Cycle.Variant) 'geen variant'
        Assert-Equal 0 @($run.Sim.Parts).Count 'geen controledeel op de VM'
        Assert-Equal 1 @($run.Cycle.Warnings | Where-Object { $_.Contains('de verbodsbasis van het image is al gehandhaafd') }).Count 'de waarschuwing'
    }

    Invoke-ImageTest -Name 'De cyclus: een gehandhaafde ronde die de VM-agent breekt zonder herstel geeft een fout van de VM, de sectie meldt het en de VM wordt toch verwijderd' -Action {
        $run = Invoke-VariantCycle -Name 'cycle-4' -Scenario 'dead'
        $cycle = $run.Cycle
        Assert-True ($cycle.Failure.Contains('De gehandhaafde ronde brak de VM-agent')) "de fout: $($cycle.Failure)"
        Assert-True (-not $cycle.Passed -and $cycle.Stage -eq 'variant') "niet geslaagd, in de stap variant (stap: $($cycle.Stage))"
        Assert-Equal 'agent-dood-niet-hersteld' $cycle.Variant.Outcome 'de uitkomst van de variant'
        Assert-True ($cycle.Deleted -and $run.Sim.Deleted -ge 1) 'de VM is toch verwijderd'
        Assert-True ($run.Section.Contains('- Uitkomst: de gehandhaafde ronde brak de VM-agent en de herstelknop herstelde hem niet')) "de sectie noemt de uitkomst: $($run.Section)"
        Assert-Equal 0 $cycle.Reach.TotalFailures 'geen enkele Run Command mislukte: de pipeline wachtte met de instance view'
        Assert-True ($cycle.Reach.GaveUp -eq $false) 'de bewaker gaf niet op in het venster van de herstelknop'
    }

    Invoke-ImageTest -Name 'De cyclus: een herstelknop die tijdens de herstart afgaat, geeft een VM die weer in audit staat: de post-mortem staat in de sectie, de aanvalstest draait en de test telt niet als geslaagd' -Action {
        $run = Invoke-VariantCycle -Name 'cycle-5' -Scenario 'fired' -Option @{ Blocks = 'agent' }
        $cycle = $run.Cycle
        Assert-Equal '' $cycle.Failure "geen fout van de cyclus: $($cycle.Failure)"
        Assert-Equal 'herstelknop-afgegaan' $cycle.Variant.Outcome 'de uitkomst van de variant'
        Assert-True (-not $cycle.Passed -and $null -ne $cycle.Acceptance) 'de aanvalstest draaide daarna toch (in de auditstand na het herstel) en de test telt niet mee'
        Assert-Equal 1 @($cycle.Warnings | Where-Object { $_.Contains('niet (blijvend) gehandhaafd') }).Count 'de waarschuwing: de aanvalstest draaide niet in een gehandhaafde ronde'
        Assert-True ($run.Section.Contains('POST-MORTEM: de gehandhaafde ronde brak de VM-agent: dit werd geblokkeerd: waappagent.exe')) "de post-mortem staat in de sectie: $($run.Section)"
        Assert-True ($run.Section.Contains('De variant was niet (meer) gehandhaafd: dit is niet de gehandhaafde ronde.')) 'de aanvalstest in de sectie zegt dat dit niet de gehandhaafde ronde is'
    }
}
finally {
    Set-AzSafeRunner -Runner $null
    Reset-AzSafeState
    $env:AZURE_SUBSCRIPTION_ID = $previousSubscription
    Remove-TestWorkspace -Path $work
}

Write-TestSummary

