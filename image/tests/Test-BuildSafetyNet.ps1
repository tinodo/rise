Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$buildRoot = Join-Path (Get-ImageRoot) 'build'
. (Join-Path $buildRoot 'Invoke-PostBuildTests.ps1')

# Deze test gaat over het net en de bewaking. De aanvalstest en het lezen van de firewall van de eerste start hebben eigen tests (Test-BuildAcceptance.ps1 en
# Test-BuildFirstBootFirewall.ps1); hier geven ze een vast antwoord, zodat deze nep-VM de scripts ervan niet hoeft te kennen.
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

# Het veiligheidsnet van de test-VM en de bewaking van een VM-agent die niet antwoordt (SafetyNet.Lib.ps1), met de echte teststap Invoke-PostBuildTests, een nep-az en een
# nepklok: er gaat niets naar Azure en alle wachttijden zijn nep. De nep-VM heeft een agent die op een tijdstip uitvalt en (alleen als het net afgaat) terugkomt, een bestand
# safetynet.txt dat het net op zijn tijd schrijft, en antwoordt op de scripts van het net (de echte scripts voor de VM staan in Test-BuildSafetyNetScripts.vm.ps1) en op de delen
# van de diagnose. De tijd loopt alleen door Sleep, door de aanroepen van de klok en door wat de nep-az voor een aanroep rekent.

$subscription = '00000000-0000-0000-0000-000000000101'
$guid = '00000000-0000-0000-0000-000000000301'
$runGroup = 'rg-riseproof-image-1234567890'
$baseTime = [datetime]::Parse('2026-12-24T09:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
$required = 'de pipeline heeft na 12 minuten de standaard voor uitgaand verkeer op Allow gezet om te kunnen lezen; de VM is daarna NIET representatief; dit bewijst het image niet'
$nothing = 'het veiligheidsnet is na 12 minuten afgegaan maar deed niets: de VM-agent was gezond, dus de standaard voor uitgaand verkeer is niet veranderd en de VM is representatief; de test telt mee'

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
    param([bool] $Ready)
    $reasons = if ($Ready) { @() } else { @('first-boot-incomplete') }
    $document = [ordered]@{
        schema = 1
        ready = $Ready
        imageVersion = '2026.12.1'
        windowsBuild = '26200.1234'
        profile = 'posttest'
        reasons = @($reasons)
        checks = [ordered]@{ firstBootCompleted = $Ready; rebootDone = $true; captureLeftoverProfile = $true; buildMarkerAbsent = $true; xamlFixPresent = $true }
        time = '2026-12-24T09:30:00Z'
    }
    return ($document | ConvertTo-Json -Depth 5 -Compress)
}

function New-AcceptanceText {
    $results = [ordered]@{ 'ctl-run' = 'allowed'; 'ctl-write' = 'allowed'; cmd = 'blocked'; powershell = 'blocked'; 'exe-temp' = 'blocked'; 'net-internet' = 'blocked'; wsl = 'absent' }
    return ([ordered]@{ schema = 1; pass = $true; setup = 'ok'; cleanup = $true; time = '2026-12-24T09:40:00Z'; results = $results; unexpected = @() } | ConvertTo-Json -Depth 5 -Compress)
}

# Het bestand dat het net schreef, zoals SafetyNet.ps1 het schrijft (de eerste en de laatste regels, de kernregels en wat vulling zodat het in meer stukken gelezen wordt).
# Decision is ongezond (de standaard: het besluit en het herstel) of gezond (het besluit en geen herstel).
function New-NetFileLine {
    param([datetime] $FiredAt, [int] $Filler = 70, [ValidateSet('ongezond', 'gezond')] [string] $Decision = 'ongezond')

    $stamp = $FiredAt.ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture) + 'Z'
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('== RISE veiligheidsnet (alleen een test-VM; de pipeline zette dit neer) ==')
    $lines.Add("TIJD nu $stamp; het net ging af 12 minuten na de installatie; gebeurtenissen van de laatste 17 minuten")
    $lines.Add('== firewallprofielen (ActiveStore) ==')
    $lines.Add('PROFIEL Domain: Enabled=True; DefaultInboundAction=Block; DefaultOutboundAction=Block')
    $lines.Add('PROFIEL Private: Enabled=True; DefaultInboundAction=Block; DefaultOutboundAction=Block')
    $lines.Add('REGELS rise-*: 31 in de ActiveStore, 31 ingeschakeld')
    $lines.Add('REGEL rise-wireserver-guest-agent: bestaat; Enabled=True; Outbound Allow; service WindowsAzureGuestAgent')
    $lines.Add('SIDTYPE WindowsAzureGuestAgent: NONE')
    $lines.Add('SIDTYPE RdAgent: NONE')
    $lines.Add('DIENST WindowsAzureGuestAgent: Running / starttype Automatic')
    $lines.Add('BLOKKADES 120 gebeurtenissen')
    $lines.Add('BLOKKADE 80x WindowsAzureGuestAgent.exe 168.63.129.16:80 TCP filter 12345')
    $lines.Add('WAAPPAGENT regels met forbidden by its access permissions: 14')
    $lines.Add('WAAPPAGENT laatste heartbeat: 2026-12-24 09:03:00')
    $lines.Add('APPLY-PROFILE firewall toegepast: 1 keer; laatste: 2026-12-24 09:05:00 firewall toegepast')
    $lines.Add('APPLY-PROFILE stap firewall mislukt: 0 keer')
    for ($i = 1; $i -le $Filler; $i++) { $lines.Add("| regel $i van de logboeken") }
    $lines.Add('== besluit: is de VM-agent gezond? ==')
    $lines.Add('BESLUIT venster: de laatste 3 minuten tot ' + $stamp + '; de laatste heartbeat mag hoogstens 5 minuten oud zijn')
    if ($Decision -eq 'gezond') {
        $lines.Add('BESLUIT regels met forbidden by its access permissions in het venster: 0')
        $lines.Add('BESLUIT regels met Unable to retrieve the Fabric goal state in het venster: 0')
        $lines.Add('BESLUIT gezond: de agent logt, de heartbeat is vers en er zijn geen geweigerde verbindingen of mislukte opvragen van de goal state in het venster; de verbinding wordt NIET hersteld')
        $lines.Add('== geen herstel: de agent is gezond ==')
        $lines.Add('GEEN HERSTEL de standaard voor uitgaand verkeer is niet veranderd: het net deed niets aan de firewall')
        $lines.Add('GEEN HERSTEL profielen nu: Domain=Block, Private=Block, Public=Block')
        $lines.Add('OPRUIMEN taak RISE-TestSafetyNet: verwijderd')
        $lines.Add('OPRUIMEN taak RISE-TestSafetyNet-Restore: verwijderd')
    }
    else {
        $lines.Add('BESLUIT regels met forbidden by its access permissions in het venster: 14')
        $lines.Add('BESLUIT ongezond: 14 regels met forbidden by its access permissions in de laatste 3 minuten; de standaard voor uitgaand verkeer gaat op Allow')
        $lines.Add('HERSTEL voor: Domain=Block, Private=Block, Public=Block')
        $lines.Add('HERSTEL Set-NetFirewallProfile -Profile Domain,Private,Public -DefaultOutboundAction Allow: gelukt')
        $lines.Add('HERSTEL erna: Domain=Allow, Private=Allow, Public=Allow')
    }
    $lines.Add("EINDE veiligheidsnet $stamp")
    return @($lines)
}

# Is de VM-agent van de nep-VM bereikbaar op dit moment van de nepklok? Hij is Ready na AgentReadyAfterSeconds en valt uit AgentDownAfterMinutes na het maken van de VM; komt alleen
# terug als het net afging (AgentRecoversAfterNet) en RecoverDelaySeconds voorbij zijn.
function Test-FakeAgentUp {
    $fake = $script:Fake
    $o = $fake.Options
    $time = $script:Now
    if ($null -eq $fake.CreatedAt) { return $false }
    if ($time -lt $fake.CreatedAt.AddSeconds([int] $o.AgentReadyAfterSeconds)) { return $false }
    if ($null -ne $o.AgentDownAfterMinutes -and $time -ge $fake.CreatedAt.AddMinutes([double] $o.AgentDownAfterMinutes)) {
        if ($o.AgentRecoversAfterNet -and (Test-FakeNetFired) -and $time -ge $fake.NetFiresAt.AddSeconds([int] $o.RecoverDelaySeconds)) { return $true }
        return $false
    }
    return $true
}

# Ging het net af (de taak draaide en schreef het bestand)? Alleen als het geplaatst is, niet weggehaald en zijn tijd voorbij is.
function Test-FakeNetFired {
    $fake = $script:Fake
    return ($fake.NetInstalled -and -not $fake.NetDisarmed -and $fake.Options.NetWorks -and $script:Now -ge $fake.NetFiresAt)
}

function Set-FakeAz {
    param([hashtable] $Option = @{})

    $defaults = @{
        AgentReadyAfterSeconds = 40
        AgentDownAfterMinutes = $null
        AgentRecoversAfterNet = $false
        RecoverDelaySeconds = 30
        FailSeconds = 60
        FirstStartOkAtMinutes = $null
        InstallFails = $false
        InstallRefuses = ''
        DisarmFails = $false
        NetWorks = $true
        NetHealthy = $false
        FileIncomplete = $false
        PartLines = 30
        FileFiller = 70
    }
    foreach ($key in $Option.Keys) { $defaults[$key] = $Option[$key] }
    Clear-AzDeploymentValidation
    $script:Calls = [System.Collections.Generic.List[string]]::new()
    $script:Fake = [pscustomobject]@{
        Options = $defaults
        CreatedAt = $null
        Events = [System.Collections.Generic.List[string]]::new()
        ScriptTexts = [System.Collections.Generic.List[string]]::new()
        RunCommandCalls = 0
        RunCommandFailures = 0
        InstanceViewPolls = 0
        NetInstalled = $false
        NetMinutes = 0
        NetInstalledAt = $null
        NetFiresAt = $null
        NetDisarmed = $false
        InstallCalls = 0
        Deleted = 0
        DiagParts = 0
        DisarmTexts = [System.Collections.Generic.List[string]]::new()
        EndStateReads = 0
    }
    Set-AzSafeRunner -Runner {
        param($Arguments)
        $words = @($Arguments | Where-Object { $_ -notlike '-*' } | Select-Object -First 3)
        $command = if ($words.Count -ge 3 -and $words[0] -in 'deployment', 'image', 'sig') { $words -join ' ' } else { ($words | Select-Object -First 2) -join ' ' }
        $script:Calls.Add($command)
        $answer = Invoke-FakeCommand -Command $command -Arguments @($Arguments)
        if ($null -eq $answer) { $answer = [pscustomobject]@{ ExitCode = 0; StdOut = @(); StdErr = @() } }
        $answer
    }
}

# Het antwoord van een deel van Diagnose-FirstBoot.ps1: een regel en de resultaatregel (de inhoud doet er hier niet toe).
function New-DiagnoseAnswer {
    param([int] $Number)

    $extra = ''
    if ($Number -in 4, 12) { $extra += ',"state":"missing"' }
    if ($Number -in 2, 12) { $extra += ',"task":"found"' }
    $empty = if ($Number -ge 5 -and $Number -le 7) { $Number -gt 5 } else { $false }
    return ((@("BASIS deel $Number van de nep-diagnose") + ('RISE-DIAGNOSE {"ok":true,"part":' + $Number + ',"empty":' + $(if ($empty) { 'true' } else { 'false' }) + $extra + '}')) -join "`n")
}

# Een gehandhaafde bouw (appControl.mode enforced) leest het bewijs van Code Integrity compact (Read-CodeIntegrityBlocks.ps1, zonder gebeurtenissen) en de kanarie van het image (Read-EnforcementEvidence.ps1: state blocked):
# zonder die twee antwoorden is de voorwaarde niet vastgesteld en slaagt de test van de nep-VM niet. Alleen in een test met appControl.mode enforced (New-HookContext), zodat de auditronde zijn lege antwoorden houdt.
$script:FakeEnforced = $false

function New-CompactEvidenceFixture {
    $encoded = 'RISE-CI-COMPACT/1<M|0|0'
    $sha = Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($encoded))
    return [pscustomobject]@{ Encoded = $encoded; Output = ("RISE-EVIDENCE read=0 groups=0 unique=0 kept=0 truncated=0 length=$($encoded.Length) sha256=$sha format=compact") }
}

function New-EnforcementAnswer {
    return (@('START begin enforcement', 'TIJD nu=2026-12-24T09:50:00Z', 'OPSTART tijd=2026-12-24T09:40:00Z', 'STAAT state=blocked', 'STAAT blockedAfterSeconds=61', 'BESTAND naam=enforcement.json map=state grootte=300 tijd=2026-12-24T09:41:10Z', 'RISE-START {"ok":true,"part":"enforcement","fields":2,"files":1,"items":0,"steps":0,"limited":false}') -join "`n")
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
        'deployment group validate' { return $null }
        'deployment group create' {
            $name = [string] (Get-OptionValue -Arguments $Arguments -Name '--name')
            if ($name -match '-entra-') {
                $fake.Events.Add('entra-deploy')
                $script:Now = $script:Now.AddSeconds(60)
            }
            else {
                $fake.Events.Add('create-vm')
                $fake.CreatedAt = $script:Now
                $script:Now = $script:Now.AddSeconds(120)
            }
            return $null
        }
        'vm get-instance-view' {
            $fake.InstanceViewPolls++
            $up = Test-FakeAgentUp
            $query = [string] (Get-OptionValue -Arguments $Arguments -Name '--query')
            if ($query -match 'displayStatus') {
                $fake.Events.Add('agent-poll')
                return New-Answer -Json $(if ($up) { 'Ready' } else { 'Not Ready' })
            }
            $status = [ordered]@{ code = 'ProvisioningState/succeeded'; level = 'Info'; displayStatus = $(if ($up) { 'Ready' } else { 'Not Ready' }); message = $(if ($up) { 'Guest Agent is running' } else { 'VM Agent is unresponsive.' }); time = $script:Now.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture) }
            return New-Answer -Json ($status | ConvertTo-Json -Compress)
        }
        'vm delete' {
            $fake.Deleted++
            $fake.Events.Add('delete-vm')
            $script:Now = $script:Now.AddSeconds(60)
            return $null
        }
        'vm restart' { return $null }
        'vm run-command' {
            $fake.RunCommandCalls++
            $scriptFile = ([string] (Get-OptionValue -Arguments $Arguments -Name '--scripts')).TrimStart('@')
            $text = Get-Content -LiteralPath $scriptFile -Raw
            if (-not (Test-FakeAgentUp)) {
                $fake.RunCommandFailures++
                $fake.Events.Add('run-command-failed')
                $script:Now = $script:Now.AddSeconds([int] $o.FailSeconds)
                return New-Answer -ExitCode 1 -Error "ERROR: (VMAgentStatusCommunicationError) de VM-agent antwoordt niet. Correlation $guid"
            }
            $script:Now = $script:Now.AddSeconds(25)
            $fake.ScriptTexts.Add($text)
            $trimmed = $text.Trim()
            if ($text -match 'RISE-ENTRA \{') {
                $fake.Events.Add('entra-check')
                return New-RunCommandAnswer -StdOut 'RISE-ENTRA {"azureAdJoined":"YES","domainJoined":"NO"}'
            }
            if ($trimmed -eq 'C:\RISE\probe.ps1') {
                $fake.Events.Add('probe')
                $ready = ($null -ne $o.FirstStartOkAtMinutes) -and $script:Now -ge $fake.CreatedAt.AddMinutes([double] $o.FirstStartOkAtMinutes)
                return New-RunCommandAnswer -StdOut (New-ProbeText -Ready $ready)
            }
            if ($text -match '(?m)^\$RiseSafetyNetMinutes = (\d+)\r?$') {
                $fake.InstallCalls++
                $fake.Events.Add('net-install')
                if ($o.InstallFails) { return New-Answer -ExitCode 1 -Error "ERROR: (Conflict) Run command extension execution is in progress. Correlation $guid" }
                if ($o.InstallRefuses) { return New-RunCommandAnswer -StdOut ('RISE-SAFETYNET {"ok":false,"action":"install","reason":"' + $o.InstallRefuses + '"}') }
                $fake.NetInstalled = $true
                $fake.NetMinutes = [int] $Matches[1]
                $fake.NetInstalledAt = $script:Now
                $fake.NetFiresAt = $script:Now.AddMinutes($fake.NetMinutes)
                return New-RunCommandAnswer -StdOut ('installatie van het veiligheidsnet' + "`n" + 'RISE-SAFETYNET {"ok":true,"action":"install","minutes":' + $fake.NetMinutes + ',"auditBefore":"No Auditing","audit":"set","restoreTask":true}')
            }
            if ($text -match 'RiseSafetyNetAuditBefore') {
                $fake.Events.Add('net-disarm')
                $fake.DisarmTexts.Add($text)
                if ($o.DisarmFails) { return New-Answer -ExitCode 1 -Error "ERROR: (Conflict) Run command extension execution is in progress. Correlation $guid" }
                if (Test-FakeNetFired) {
                    return New-RunCommandAnswer -StdOut 'RISE-SAFETYNET {"ok":true,"action":"disarm","fired":true,"removed":0,"audit":"skipped"}'
                }
                $fake.NetDisarmed = $true
                # Zoals Disarm-SafetyNet.ps1: met de schakelaar KeepAudit blijft de controle op mislukte verbindingen aan (kept), anders wordt ze teruggezet (restored).
                $auditWord = if ($text -match "(?m)^\`$RiseSafetyNetKeepAudit = 'true'\r?$") { 'kept' } else { 'restored' }
                return New-RunCommandAnswer -StdOut ('RISE-SAFETYNET {"ok":true,"action":"disarm","fired":false,"removed":2,"audit":"' + $auditWord + '"}')
            }
            if ($text -match '(?m)^# Read-EndState\.ps1 - ') {
                $fake.EndStateReads++
                $fake.Events.Add('end-state')
                return New-RunCommandAnswer -StdOut ((@('ENDSTATE begin', 'AGENT BESLUIT gezond: de agent logt', 'RISE-ENDSTATE {"ok":true,"audit":"failure","outbound":"Block","firewallOn":"true","riseRules":14,"blocked":0,"blockedBefore":0,"blockedAfter":0,"groups":0,"capped":false,"agent":"healthy","forbidden":0,"goalState":0,"newestAge":3,"heartbeatAge":40}')) -join "`n")
            }
            if ($text -match '(?m)^\$RiseSafetyNetSkip = (\d+)\r?$') {
                $skip = [int] $Matches[1]
                $fake.Events.Add('net-read')
                if (-not (Test-FakeNetFired)) {
                    return New-RunCommandAnswer -StdOut ("TAAK RISE-TestSafetyNet: Ready; laatste resultaat 0x00041303; volgende run $($fake.NetFiresAt.ToString('yyyy-MM-dd HH:mm:ss'))Z`n" + 'RISE-SAFETYNET {"ok":true,"action":"read","exists":false}')
                }
                $all = @(New-NetFileLine -FiredAt $fake.NetFiresAt -Filler ([int] $o.FileFiller) -Decision $(if ($o.NetHealthy) { 'gezond' } else { 'ongezond' }))
                if ($o.FileIncomplete) { $all = @($all | Select-Object -First ($all.Count - 1)) }
                $part = @($all | Select-Object -Skip $skip -First ([int] $o.PartLines))
                $next = $skip + $part.Count
                # complete: de laatste regel van het bestand begint met EINDE (los van het stuk dat nu gelezen wordt), zoals Read-SafetyNet.ps1 het meldt.
                $complete = -not $o.FileIncomplete
                $age = if ($o.FileIncomplete) { 600 } else { 10 }
                return New-RunCommandAnswer -StdOut ((@($part) + ('RISE-SAFETYNET {"ok":true,"action":"read","exists":true,"complete":' + $(if ($complete) { 'true' } else { 'false' }) + ',"total":' + $all.Count + ',"next":' + $next + ',"age":' + $age + '}')) -join "`n")
            }
            if ($text -match 'RiseDiagnosePart = (\d+)') {
                $fake.DiagParts++
                $fake.Events.Add('diagnose')
                return New-RunCommandAnswer -StdOut (New-DiagnoseAnswer -Number ([int] $Matches[1]))
            }
            if ($script:FakeEnforced -and $text -match '(?m)^# Read-EnforcementEvidence\.ps1 - ') { return New-RunCommandAnswer -StdOut (New-EnforcementAnswer) }
            if ($script:FakeEnforced -and $text -match '(?m)^# Read-CodeIntegrityBlocks\.ps1 - ') { return New-RunCommandAnswer -StdOut (New-CompactEvidenceFixture).Output }
            if ($script:FakeEnforced -and $text -match '\$RiseChunkIndex = (\d+)') { return New-RunCommandAnswer -StdOut ((New-CompactEvidenceFixture).Encoded) }
            if ($text -match 'first-boot\.json') { return New-RunCommandAnswer -StdOut 'first-boot.json ontbreekt' }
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
    param([string] $Name, [int] $NetMinutes = 0, [int] $FirstBootMinutes = 10, [string] $AppControlMode = 'audit')

    $config = Read-ImageConfig -Path 'image/config/rise-test.json'
    $config.postBuild.enabled = $true
    $config.appControl.mode = $AppControlMode
    $script:FakeEnforced = ($AppControlMode -eq 'enforced')
    $config.postBuild | Add-Member -NotePropertyName firstBootTimeoutMinutes -NotePropertyValue $FirstBootMinutes -Force
    if ($NetMinutes -gt 0) {
        $config.postBuild | Add-Member -NotePropertyName safetyNetMinutes -NotePropertyValue $NetMinutes -Force
    }
    $directory = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path $directory | Out-Null
    $template = Join-Path $directory 'test-vm.json'
    [IO.File]::WriteAllText($template, '{}')
    $script:Now = $baseTime
    return [pscustomobject]@{
        Config = $config
        ImageVersion = '2026.12.1'
        Versions = @([pscustomobject]@{ Gallery = 'rise_exam_primary'; ResourceGroup = 'rg-rise-gallery-primary'; Version = '2026.12.1'; State = 'Succeeded'; Ok = $true })
        WorkDirectory = $directory
        RepositoryRoot = (Get-RepositoryRoot)
        RunId = '1234567890'
        RunResourceGroup = $runGroup
        RunTags = [ordered]@{ 'rise-owner' = 'rise'; workload = 'rise'; 'rise-run' = '1234567890'; 'rise-created-utc' = '2026-12-24T09:00:00Z' }
        TestVmTemplate = $template
        TestVmSink = [System.Collections.Generic.List[object]]::new()
        Sleep = { param($Seconds) $script:Now = $script:Now.AddSeconds($Seconds) }
        Clock = { $script:Now = $script:Now.AddSeconds(1); $script:Now }
    }
}

# Een hele cyclus van een test-VM met de echte teststap. Geeft het resultaat, de uitvoer en de verstreken nepminuten.
function Invoke-NetCycle {
    param([Parameter(Mandatory)] [string] $Name, [hashtable] $Option = @{}, [int] $NetMinutes = 0, [int] $FirstBootMinutes = 10, [string] $AppControlMode = 'audit')

    Set-FakeAz -Option $Option
    $context = New-HookContext -Name $Name -NetMinutes $NetMinutes -FirstBootMinutes $FirstBootMinutes -AppControlMode $AppControlMode
    $start = $script:Now
    $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
    $hook = $captured.Value
    return [pscustomobject]@{
        Hook = $hook
        Cycle = $hook.Results[0]
        Output = $captured.Output
        Error = $captured.Error
        Minutes = (($script:Now - $start).TotalMinutes)
        Section = ($hook.SafetyNetLines -join "`n")
        Lines = ($hook.Lines -join "`n")
        DiagnoseText = ($hook.DiagnoseLines -join "`n")
    }
}

# Waar het eerste gebeurtenis met deze naam in de volgorde van de nep-VM staat, of -1.
function Get-EventIndex {
    param([string] $Name, [int] $Start = 0)
    for ($i = $Start; $i -lt $script:Fake.Events.Count; $i++) {
        if ($script:Fake.Events[$i] -eq $Name) { return $i }
    }
    return -1
}

$work = New-TestWorkspace
$previousSubscription = $env:AZURE_SUBSCRIPTION_ID
$env:AZURE_SUBSCRIPTION_ID = $subscription
try {
    Invoke-ImageTest -Name 'Instelling: postBuild.safetyNetMinutes is 0 (uit, de standaard) of 5 tot en met 30; de rest wordt geweigerd' -Action {
        $base = { Get-Content -LiteralPath (Join-Path (Get-ImageRoot) 'config\rise-smoke-test.json') -Raw | ConvertFrom-Json }
        $config = & $base
        Assert-Equal 12 (Get-PostBuildSettings -Config $config).SafetyNetMinutes 'rise-smoke-test.json: 12 minuten'
        foreach ($ok in 0, 5, 12, 30) {
            $copy = & $base
            $copy.postBuild.safetyNetMinutes = $ok
            Assert-ImageConfig -ConfigText ($copy | ConvertTo-Json -Depth 10)
            Assert-Equal $ok (Get-PostBuildSettings -Config $copy).SafetyNetMinutes "$ok is geldig en komt in de instellingen"
        }
        foreach ($bad in 1, 2, 3, 4) {
            $copy = & $base
            $copy.postBuild.safetyNetMinutes = $bad
            Assert-Throws { Assert-ImageConfig -ConfigText ($copy | ConvertTo-Json -Depth 10) } 'Toegestaan is 0 \(uit\) of 5 tot en met 30 minuten' "$bad is te kort voor de eerste start en wordt geweigerd"
        }
        foreach ($bad in 31, 100, -1, 12.5, 'twaalf') {
            $copy = & $base
            $copy.postBuild.safetyNetMinutes = $bad
            Assert-Throws { Assert-ImageConfig -ConfigText ($copy | ConvertTo-Json -Depth 10) } 'schema' "$bad wordt door het schema geweigerd"
        }
        $without = & $base
        $without.postBuild.PSObject.Properties.Remove('safetyNetMinutes')
        Assert-Equal 0 (Get-PostBuildSettings -Config $without).SafetyNetMinutes 'zonder de sleutel is het net uit'
    }

    Invoke-ImageTest -Name 'Uitvoer van de scripts: de resultaatregel en de regels ervoor, ingekort en gemaskeerd' -Action {
        $good = ConvertFrom-SafetyNetOutput -Text "regel een`nregel twee met $guid`nRISE-SAFETYNET {`"ok`":true,`"action`":`"install`",`"minutes`":12}"
        Assert-True ($good.Valid -and $good.Result.ok -eq $true -and $good.Result.minutes -eq 12) 'een geldige resultaatregel'
        Assert-Equal 2 $good.Lines.Count 'twee regels erbij'
        Assert-True (-not (Test-TextContainsGuid -Text ($good.Lines -join ' '))) 'zonder ID'
        Assert-True (-not (ConvertFrom-SafetyNetOutput -Text 'alleen regels').Valid) 'zonder resultaatregel is het niets'
        Assert-True (-not (ConvertFrom-SafetyNetOutput -Text 'RISE-SAFETYNET {geen json}').Valid) 'een resultaatregel zonder JSON telt niet'
        Assert-True (-not (ConvertFrom-SafetyNetOutput -Text $null).Valid) 'geen uitvoer'
    }

    Invoke-ImageTest -Name 'Zonder net (standaard): geen aanroep voor het net, geen sectie, en de bewaking blijft aan' -Action {
        $run = Invoke-NetCycle -Name 'n0' -Option @{ FirstStartOkAtMinutes = 3 }
        Assert-True ($null -eq $run.Cycle.SafetyNet) 'geen staat van het net'
        Assert-Equal 0 $run.Hook.SafetyNetLines.Count 'geen sectie'
        Assert-Equal 0 $script:Fake.InstallCalls 'er is niets geplaatst'
        Assert-Equal 0 @($script:Fake.ScriptTexts | Where-Object { $_ -match 'RiseSafetyNet' }).Count 'geen script van het net naar de VM'
        Assert-Equal 0 @($script:Fake.Events | Where-Object { $_ -in 'net-install', 'net-disarm', 'net-read' }).Count 'geen aanroep voor het net'
        Assert-True ($run.Lines -notmatch 'Veiligheidsnet') 'het testresultaat noemt het net niet'
        Assert-True ($null -ne $run.Cycle.Reach) 'de bewaking van de agent staat wel aan'
        Assert-True (-not (Test-VmGuardGaveUp)) 'en na de cyclus is de bewaker weg'
        Assert-True ($null -eq $script:VmGuard) 'de bewaker hoort niet langer bij een VM die er niet meer is'
    }

    Invoke-ImageTest -Name 'Met net, gezonde eerste start: het net staat na de VM-agent en voor de Entra-extensie, en wordt weggehaald voor het afgaat' -Action {
        $run = Invoke-NetCycle -Name 'n1' -NetMinutes 12 -Option @{ FirstStartOkAtMinutes = 4 }
        $net = $run.Cycle.SafetyNet
        Assert-True ($null -ne $net -and $net.Installed) "het net is geplaatst ($($net.InstallDetail))"
        Assert-Equal 12 $net.Minutes 'van 12 minuten'
        Assert-True ($net.Disarmed -and -not $net.Fired) 'en weggehaald, het ging niet af'
        Assert-Equal 'kept' $net.DisarmAudit 'de controle op mislukte verbindingen blijft aan: de pipeline leest er na de aanvalstest de eindstand uit'
        Assert-True ($script:Fake.DisarmTexts[0] -match "(?m)^\`$RiseSafetyNetKeepAudit = 'true'\r?$") 'de pipeline vraagt het script de controle aan te laten'
        Assert-True ($run.Section -match 'de controle op mislukte verbindingen aan stond en aan blijft tot de VM wordt verwijderd: de pipeline leest er na de aanvalstest de eindstand uit \(sectie Geblokkeerd in de eindstand\)') 'de sectie van het net zegt dat de controle aan blijft'
        Assert-True ($run.Section -notmatch 'is teruggezet') 'en niet dat ze is teruggezet'
        Assert-Equal 1 $script:Fake.EndStateReads 'de eindstand is na de aanvalstest gelezen'
        $endIndex = Get-EventIndex -Name 'end-state'
        Assert-True ($endIndex -gt (Get-EventIndex -Name 'net-disarm')) 'na het weghalen van het net'
        Assert-True (($run.Hook.EndStateLines -join "`n") -match 'Geblokkeerde verbindingen \(Security 5157; de controle op mislukte verbindingen staat aan: failure\)') 'de sectie Geblokkeerd in de eindstand meldt de blokkades, want de controle staat aan'
        Assert-True (($run.Hook.EndStateLines -join "`n") -notmatch 'NIET gemeten\. De controle') 'en dat ze gemeten zijn'
        $agent = Get-EventIndex -Name 'agent-poll'
        $install = Get-EventIndex -Name 'net-install'
        $entra = Get-EventIndex -Name 'entra-deploy'
        $probe = Get-EventIndex -Name 'probe'
        $disarm = Get-EventIndex -Name 'net-disarm'
        Assert-True ($agent -ge 0 -and $install -gt $agent) 'het net komt na de VM-agent'
        Assert-True ($entra -gt $install) 'en VOOR de extensie van de Entra-join (first-boot wacht in stap 1 op de join, dus apply-profile komt daarna: geen race)'
        Assert-True ($probe -gt $entra -and $disarm -gt $probe) 'het weghalen komt na de eerste start'
        Assert-Equal 1 $script:Fake.InstallCalls 'een keer geplaatst'
        Assert-True ($script:Fake.NetDisarmed) 'de VM meldt dat het weg is'
        Assert-Equal 'vm-agent,veiligheidsnet,entra-extensie' (($run.Cycle.Steps | Where-Object { $_.Name -in 'vm-agent', 'veiligheidsnet', 'entra-extensie' } | ForEach-Object { $_.Name }) -join ',') 'de stappen in volgorde'
        Assert-True (@($run.Cycle.Steps | Where-Object { $_.Name -eq 'veiligheidsnet-weghalen' }).Count -eq 1) 'met een stap voor het weghalen'
        Assert-True (@($run.Cycle.Problems | Where-Object { $_ -match 'veiligheidsnet' }).Count -eq 0) 'het net is geen reden om de test te laten mislukken'
        Assert-True ($run.Section -match '#### Test-VM 1 \(gallery rise_exam_primary, regio westeurope\)') 'de sectie noemt de test-VM'
        Assert-True ($run.Section -match 'Het veiligheidsnet ging niet af: de eerste start was klaar na \d+ minuten \(het net was ingesteld op 12 minuten\) en de pipeline haalde het weg') 'en zegt dat het niet afging'
        Assert-True (-not $run.Section.Contains($required)) 'de waarschuwing voor een net dat afging, staat er niet'
        Assert-True ($run.Lines -match 'Veiligheidsnet \(alleen test-VM\): weggehaald') 'het testresultaat noemt het net'
        Assert-True (-not (Test-TextContainsGuid -Text ($run.Section + $run.Lines + $run.Output))) 'geen ID''s'
    }

    Invoke-ImageTest -Name 'Het net weghalen: zonder KeepAudit zet het script de controle op mislukte verbindingen terug, met KeepAudit blijft ze aan' -Action {
        foreach ($case in @(@{ Keep = $false; Word = 'restored'; Flag = 'false' }, @{ Keep = $true; Word = 'kept'; Flag = 'true' })) {
            Set-FakeAz -Option @{}
            $script:Now = $baseTime
            $script:Fake.CreatedAt = $script:Now.AddSeconds(-600)
            $session = [pscustomobject]@{ ResourceGroup = $runGroup; VmName = 'vm-risetest-1'; WorkDirectory = (Join-Path $work "kd-$($case.Word)"); Sleep = { param($s) $script:Now = $script:Now.AddSeconds($s) }; Clock = { $script:Now = $script:Now.AddSeconds(1); $script:Now } }
            $guard = Enter-VmGuard -Session $session
            try {
                $net = Install-VmSafetyNet -Guard $guard -Minutes 12
                Assert-True $net.Installed "het net is geplaatst ($($net.InstallDetail))"
                $result = if ($case.Keep) { Disarm-VmSafetyNet -Guard $guard -KeepAudit } else { Disarm-VmSafetyNet -Guard $guard }
                Assert-True ($result.Disarmed -and $result.DisarmAudit -eq $case.Word) "weggehaald, met audit $($case.Word) (kreeg '$($result.DisarmAudit)')"
                Assert-True ($script:Fake.DisarmTexts[0] -match "(?m)^\`$RiseSafetyNetKeepAudit = '$($case.Flag)'\r?$") "het voorvoegsel van het script zegt KeepAudit '$($case.Flag)'"
                Assert-True ($script:Fake.DisarmTexts[0] -match "(?m)^\`$RiseSafetyNetAuditBefore = 'No Auditing'\r?$") 'met wat de instelling was, voor het geval ze terug moet'
            }
            finally { Exit-VmGuard }
        }
        # Het script zelf is voor beide gevallen hetzelfde bestand: zonder voorvoegsel gedraagt het zich als voorheen (terugzetten).
        $source = Get-Content -LiteralPath (Join-Path $buildRoot 'runcommand\Disarm-SafetyNet.ps1') -Raw
        Assert-True ($source.Contains("`$keepAudit = `$false") -and $source.Contains("Test-Path variable:RiseSafetyNetKeepAudit")) 'zonder het voorvoegsel is KeepAudit onwaar: de controle wordt teruggezet'
    }

    Invoke-ImageTest -Name 'Agent valt uit, het net gaat af en herstelt: de pipeline wacht zonder fouten te tellen, leest het bestand en meldt dat de VM niet representatief is' -Action {
        $run = Invoke-NetCycle -Name 'n2' -NetMinutes 12 -Option @{ AgentDownAfterMinutes = 5; AgentRecoversAfterNet = $true }
        $cycle = $run.Cycle
        $net = $cycle.SafetyNet
        Assert-True (-not $cycle.Passed) 'de test is mislukt'
        Assert-Equal 'mislukt' $cycle.FirstStart 'de eerste start kwam niet klaar'
        Assert-True ($cycle.Failure -match 'De eerste start was na 10 minuten niet klaar') "de fout is de eerste start, niet de agent (fout: $($cycle.Failure))"
        Assert-True ($net.Installed -and $net.Fired -and -not $net.Disarmed) 'het net ging af en is niet weggehaald'
        Assert-True ($null -ne $net.Read -and $net.Read.Ok -and $net.Read.Complete) "het bestand is gelezen en compleet ($($net.Read.Detail))"
        Assert-True ($net.Read.Parts -ge 3) "in meer stukken van 30 regels ($($net.Read.Parts))"
        Assert-True (@($net.Read.Lines).Count -ge 90 -and $net.Read.Lines[-1] -match '^EINDE veiligheidsnet ') 'alle regels, tot EINDE'
        $reach = $cycle.Reach
        Assert-True ($null -eq $reach.Since) 'de agent is bereikt voor het einde'
        Assert-True ($reach.ExcusedSeconds -gt 300 -and $reach.ExcusedSeconds -lt 1200) "de wachttijd telde niet mee voor de tijdslimiet ($([int] $reach.ExcusedSeconds) seconden)"
        Assert-True ($reach.Episodes.Count -ge 1) 'een onderbreking van de agent is vastgelegd'
        Assert-True ($script:Fake.RunCommandFailures -le 2) "tijdens het wachten mislukten geen reeksen Run Commands ($($script:Fake.RunCommandFailures) mislukt, de pipeline wachtte met leesaanroepen van de instance view)"
        Assert-True ($script:Fake.InstanceViewPolls -gt 5) 'maar wel met goedkope leesaanroepen van de instance view'
        Assert-True ($run.Output -match 'het veiligheidsnet loopt \(tot ') 'het log zegt dat de pipeline wacht op het net'
        Assert-True ($run.Minutes -lt 45) "de run duurt hoogstens N + 10 minuten extra, niet uren ($([int] $run.Minutes) nepminuten)"
        Assert-Equal 1 $script:Fake.Deleted 'de VM is verwijderd'
        Assert-Equal 'delete-vm' $script:Fake.Events[$script:Fake.Events.Count - 1] 'als laatste'
        Assert-True ($run.Section.Contains($required)) 'de sectie heeft de vaste tekst'
        Assert-True ($run.Section -match '\*\*Let op: het net vond de VM-agent ongezond \(14 regels met forbidden by its access permissions in de laatste 3 minuten.*\) en herstelde de verbinding: de pipeline heeft na 12 minuten') 'in vet, bovenaan: het besluit en het herstel'
        Assert-True ($run.Section -match 'het net herstelt de verbinding alleen als|Het net herstelt de verbinding alleen als de VM-agent ongezond is') 'met de uitleg dat het net alleen herstelt als de agent ongezond is'
        Assert-Equal 'ongezond' $net.Decision 'het besluit van het net is ongezond'
        Assert-True ($net.Restored) 'en het herstelde'
        Assert-True ($run.Lines -match 'afgegaan en gelezen: de agent was ongezond en het net zette de standaard voor uitgaand verkeer op Allow \(de VM is niet representatief\)') 'de regel van de test-VM zegt dat het net herstelde'
        Assert-True ($run.Section -match 'De VM-agent was onbereikbaar van \d{4}-\d\d-\d\dT[\d:]+Z tot \d{4}-\d\d-\d\dT[\d:]+Z') 'met de onderbreking van de agent'
        Assert-True ($run.Section -match 'telde \d+\.\d minuten niet mee voor zijn tijdslimiet') 'en de tijd die niet meetelde'
        Assert-True ($run.Section -match 'VM-agent na het herstel: JA, de agent kwam terug nadat het uitgaande verkeer weer op Allow stond') 'het antwoord op: kwam de agent terug na het herstel'
        Assert-True ($run.Section -match 'Afgeleid, niet bewezen') 'met de grens van die afleiding'
        Assert-True ($run.Section -match 'Het bestand safetynet\.txt is gelezen: \d+ regels in \d+ stuk') 'het bestand is gelezen'
        Assert-True ($run.Section -match '(?s)Kernregels uit het bestand.*```text.*SIDTYPE WindowsAzureGuestAgent: NONE.*REGELS rise-\*: 31.*WAAPPAGENT regels met forbidden by its access permissions: 14.*BESLUIT ongezond: 14 regels.*HERSTEL Set-NetFirewallProfile.*gelukt.*```') 'de kernregels staan eerst, met het besluit'
        Assert-True ($run.Section -match '(?s)Het hele bestand:.*```text.*PROFIEL Domain: Enabled=True.*EINDE veiligheidsnet') 'en het hele bestand'
        Assert-True ($run.Lines -match 'Veiligheidsnet \(alleen test-VM\): afgegaan en gelezen') 'het testresultaat noemt het net'
        Assert-True (-not (Test-TextContainsGuid -Text ($run.Section + $run.Lines + $run.DiagnoseText + $run.Output))) 'geen ID''s'
        Assert-True ($run.Section -cmatch '\A[\x20-\x7e\r\n]+\z') 'alleen ASCII'
        Assert-True ($null -ne $cycle.Diagnose -and $cycle.Diagnose.Ran) 'de diagnose draaide ook, nadat de agent terug was'
    }

    Invoke-ImageTest -Name 'Eerste start slaagt pas nadat het net afging: de VM is niet representatief en de test telt nooit als geslaagd' -Action {
        $run = Invoke-NetCycle -Name 'n3' -NetMinutes 12 -Option @{ AgentDownAfterMinutes = 5; AgentRecoversAfterNet = $true; FirstStartOkAtMinutes = 16 }
        $cycle = $run.Cycle
        $net = $cycle.SafetyNet
        Assert-Equal 'geslaagd' $cycle.FirstStart 'de eerste start slaagde'
        Assert-True ($net.Fired -and -not $net.Disarmed) 'het net ging af'
        Assert-True ($null -ne $net.Read -and $net.Read.Ok) 'en is gelezen, ook al slaagde de eerste start'
        Assert-True (-not $cycle.Passed) 'de test is niet geslaagd'
        Assert-True (@($cycle.Problems | Where-Object { $_ -ceq "Het veiligheidsnet is afgegaan, vond de VM-agent ongezond en heeft de verbinding hersteld: $required." }).Count -eq 1) 'met de reden bij de problemen, met dezelfde vaste tekst'
        Assert-True ($run.Section.Contains($required)) 'en de vaste tekst in de sectie'
        Assert-True ($script:Fake.RunCommandFailures -le 2) 'zonder reeks mislukte aanroepen'
    }

    Invoke-ImageTest -Name 'Het net gaat af en vindt de agent gezond: het doet niets aan de firewall, het zegt dat, en het is geen reden om de test te laten mislukken' -Action {
        # Gehandhaafde modus: dan heeft de test geen bewijsstap die deze nep-VM niet kent, en kan een gezonde eerste start echt slagen.
        $run = Invoke-NetCycle -Name 'n3b' -NetMinutes 12 -FirstBootMinutes 25 -AppControlMode 'enforced' -Option @{ NetHealthy = $true; FirstStartOkAtMinutes = 17 }
        $cycle = $run.Cycle
        $net = $cycle.SafetyNet
        Assert-Equal 'geslaagd' $cycle.FirstStart 'de eerste start slaagde (nadat het net afging)'
        Assert-True ($net.Fired -and -not $net.Disarmed) 'het net ging af'
        Assert-True ($null -ne $net.Read -and $net.Read.Ok -and $net.Read.Complete) 'en het bestand is gelezen en compleet'
        Assert-Equal 'gezond' $net.Decision 'het besluit van het net: gezond'
        Assert-True (-not $net.Restored) 'er is niets hersteld'
        Assert-Equal '' (Get-SafetyNetProblem -Net $net) 'het net geeft geen probleem'
        Assert-Equal 0 @($cycle.Problems | Where-Object { $_ -match 'eiligheidsnet' }).Count 'en dus ook niet bij de problemen van de test-VM'
        Assert-True ($cycle.Passed) "een geslaagde test telt mee als het net niets deed (problemen: $($cycle.Problems -join ' | '))"
        Assert-True ($run.Section.Contains($nothing)) 'de sectie heeft de vaste tekst dat het net niets deed'
        Assert-True ($run.Section -match 'Besluit van het net: gezond \(de agent logt, de heartbeat is vers') 'met het besluit van het net'
        Assert-True ($run.Section -match 'Besluit van het net: de VM-agent was gezond, dus er is niets hersteld') 'en de regel over wat er daarna gebeurde: niets'
        Assert-True ($run.Section -notmatch 'NIET representatief') 'zonder de waarschuwing dat de VM niet representatief is'
        Assert-True (-not $run.Section.Contains($required)) 'en zonder de tekst van het herstel'
        Assert-True ($run.Section -match '(?s)Kernregels.*BESLUIT gezond:.*GEEN HERSTEL de standaard voor uitgaand verkeer is niet veranderd.*GEEN HERSTEL profielen nu: Domain=Block, Private=Block, Public=Block.*EINDE') 'de kernregels laten de dichte eindstand zien'
        Assert-True ($run.Lines -match 'Veiligheidsnet \(alleen test-VM\): afgegaan en gelezen: de agent was gezond en het net deed niets \(de standaard voor uitgaand verkeer is niet veranderd; de test telt mee\)') 'de regel van de test-VM'
        Assert-True ($run.Lines -match 'GESLAAGD') 'de test-VM is GESLAAGD'
    }

    Invoke-ImageTest -Name 'Het besluit van het net uit het bestand: gezond, ongezond, onbekend en de tweede taak; en wat dat voor de test betekent' -Action {
        $healthy = @(New-NetFileLine -FiredAt $baseTime -Filler 2 -Decision gezond)
        $unhealthy = @(New-NetFileLine -FiredAt $baseTime -Filler 2 -Decision ongezond)
        $d = Get-SafetyNetDecision -FileLine $healthy
        Assert-True ($d.Decision -eq 'gezond' -and -not $d.Restored -and $d.Detail -match '^de agent logt, de heartbeat is vers') 'gezond: niets hersteld'
        $d = Get-SafetyNetDecision -FileLine $unhealthy
        Assert-True ($d.Decision -eq 'ongezond' -and $d.Restored -and $d.Detail -match '^14 regels met forbidden by its access permissions') 'ongezond: hersteld, met de reden'
        $d = Get-SafetyNetDecision -FileLine $healthy -Complete $false
        Assert-Equal 'onbekend' $d.Decision 'een gezond besluit in een bestand dat niet klaar is (geen EINDE), telt niet'
        $noDecision = @($healthy | Where-Object { $_ -notmatch '^(BESLUIT|GEEN HERSTEL)' })
        Assert-Equal 'onbekend' (Get-SafetyNetDecision -FileLine $noDecision).Decision 'zonder regel BESLUIT is het onbekend'
        $secondTask = @($unhealthy | Where-Object { $_ -notmatch '^BESLUIT' })
        $d = Get-SafetyNetDecision -FileLine $secondTask
        Assert-True ($d.Decision -eq 'ongezond' -and $d.Restored) 'een herstel zonder besluit (een net van de tweede taak of van vroeger) telt als herstel'
        $contradiction = @($healthy) + 'HERSTEL Set-NetFirewallProfile -Profile Domain,Private,Public -DefaultOutboundAction Allow: gelukt'
        $d = Get-SafetyNetDecision -FileLine $contradiction
        Assert-True ($d.Decision -eq 'onbekend' -and $d.Restored) 'gezond en toch een herstel: onbekend, en voor de zekerheid hersteld'
        $both = @($unhealthy) + 'BESLUIT gezond: x' + 'GEEN HERSTEL de standaard voor uitgaand verkeer is niet veranderd'
        Assert-Equal 'ongezond' (Get-SafetyNetDecision -FileLine $both).Decision 'bij twijfel: ongezond'
        Assert-Equal 'onbekend' (Get-SafetyNetDecision -FileLine @()).Decision 'een leeg bestand'

        $net = New-SafetyNetState -Minutes 12
        $net.Installed = $true
        Assert-True ((Get-SafetyNetProblem -Net $net) -match 'kon niet worden weggehaald') 'niet weggehaald en niet afgegaan: een probleem'
        $net.Disarmed = $true
        Assert-Equal '' (Get-SafetyNetProblem -Net $net) 'weggehaald: geen probleem'
        $net.Disarmed = $false
        $net.Fired = $true
        Assert-True ((Get-SafetyNetProblem -Net $net) -match 'niet vastgesteld is of het de verbinding herstelde') 'afgegaan zonder besluit: een probleem'
        $net.Decision = 'onbekend'
        Assert-True ((Get-SafetyNetProblem -Net $net) -match 'niet vastgesteld is of het de verbinding herstelde') 'afgegaan en onbekend: een probleem'
        $net.Decision = 'ongezond'
        Assert-True ((Get-SafetyNetProblem -Net $net) -ceq "Het veiligheidsnet is afgegaan, vond de VM-agent ongezond en heeft de verbinding hersteld: $required.") 'afgegaan en ongezond: een probleem met de vaste tekst'
        $net.Decision = 'gezond'
        Assert-Equal '' (Get-SafetyNetProblem -Net $net) 'afgegaan en gezond: geen probleem'
        Assert-Equal '' (Get-SafetyNetProblem -Net $null) 'zonder net niets'
        Assert-Equal '' (Get-SafetyNetProblem -Net (New-SafetyNetState -Minutes 12)) 'een net dat niet is geplaatst geeft geen probleem'

        # De korte statustekst en de vaste tekst voor een net dat niets deed.
        Assert-Equal $nothing (Get-SafetyNetNothingNotice -Minutes 12) 'de vaste tekst voor een net dat niets deed'
        Assert-True ((Get-SafetyNetStatusText -Net $net) -match 'de agent was gezond en het net deed niets') 'status: gezond'
        $net.Decision = 'ongezond'
        Assert-True ((Get-SafetyNetStatusText -Net $net) -match 'de agent was ongezond en het net zette de standaard voor uitgaand verkeer op Allow') 'status: ongezond'
        $net.Decision = ''
        Assert-True ((Get-SafetyNetStatusText -Net $net) -match 'niet vastgesteld of het net de verbinding herstelde') 'status: onbekend'

        # De regel na het besluit voor een gezonde agent, en de waarschuwing als de pipeline de VM tegelijk niet kon bereiken.
        $reach = [pscustomobject]@{ Since = $null; LastAgentText = 'Ready'; ReadyAfterWaitUtc = $null; Episodes = @() }
        $text = (Get-SafetyNetReturnLine -Net $net -Reach $reach -FileLine $healthy) -join ' '
        Assert-True ($text -match 'Besluit van het net: de VM-agent was gezond, dus er is niets hersteld' -and $text -notmatch 'LET OP') 'gezond: alleen het besluit'
        $stuck = [pscustomobject]@{ Since = $baseTime.AddMinutes(6); LastAgentText = 'Not Ready; VM Agent is unresponsive.'; ReadyAfterWaitUtc = $null; Episodes = @() }
        $text = (Get-SafetyNetReturnLine -Net $net -Reach $stuck -FileLine $healthy) -join ' '
        Assert-True ($text -match 'LET OP: de pipeline kon de VM niet meer bereiken sinds .*hoewel het net de agent gezond vond' -and $text -match 'Not Ready; VM Agent is unresponsive') 'gezond, maar de VM antwoordt niet: het oordeel van het net klopt niet, en dat staat erbij'
        $key = @(Get-SafetyNetKeyLine -FileLine $healthy)
        Assert-True ($key -contains 'GEEN HERSTEL profielen nu: Domain=Block, Private=Block, Public=Block' -and @($key | Where-Object { $_ -match '^BESLUIT gezond: ' }).Count -eq 1 -and @($key | Where-Object { $_ -match '^OPRUIMEN taak' }).Count -eq 2) 'de kernregels hebben het besluit, de eindstand en het opruimen'
    }

    Invoke-ImageTest -Name 'Agent valt uit zonder net: na 10 minuten geeft de pipeline op, de diagnose wordt overgeslagen en de VM wordt verwijderd' -Action {
        # De wachttijd van de eerste start is langer dan de 10 minuten van de bewaker: die geeft binnen de wachtlus op.
        $run = Invoke-NetCycle -Name 'n4' -FirstBootMinutes 25 -Option @{ AgentDownAfterMinutes = 4; FailSeconds = 90 }
        $cycle = $run.Cycle
        Assert-True (-not $cycle.Passed) 'de test is mislukt'
        Assert-True ($cycle.Failure -match 'De VM-agent van de test-VM is onbereikbaar: agent onbereikbaar sinds \d{4}-\d\d-\d\dT[\d:]+Z') "de fout meldt 'agent onbereikbaar sinds <tijd>' (fout: $($cycle.Failure))"
        Assert-True ($cycle.Failure -match 'laatste agentstatus uit de instance view: Not Ready; VM Agent is unresponsive') 'met de laatste agentstatus uit de instance view'
        Assert-True ($cycle.Failure -match 'er liep geen veiligheidsnet') 'en dat er geen net liep'
        Assert-True ($cycle.Reach.GaveUp -and $null -ne $cycle.Reach.Since) 'de bewaker gaf op'
        Assert-True ($script:Fake.RunCommandFailures -le 8) "weinig mislukte aanroepen ($($script:Fake.RunCommandFailures))"
        Assert-True ($run.Minutes -lt 30) "de run duurt minuten, niet uren ($([int] $run.Minutes) nepminuten)"
        Assert-Equal 0 $script:Fake.DiagParts 'geen enkel deel van de diagnose is naar de VM gestuurd'
        Assert-True ($null -ne $cycle.Diagnose -and -not $cycle.Diagnose.Ran) 'de diagnose draaide niet'
        Assert-True ($cycle.Diagnose.Skipped -match '^de diagnose is niet gedraaid: agent onbereikbaar sinds ') 'en zegt waarom'
        Assert-True ($run.DiagnoseText -match 'agent onbereikbaar sinds') 'de sectie Diagnose eerste start noemt het'
        Assert-Equal 1 $script:Fake.Deleted 'de VM is verwijderd'
        Assert-Equal 'delete-vm' $script:Fake.Events[$script:Fake.Events.Count - 1] 'als laatste'
        Assert-Equal 0 $run.Hook.SafetyNetLines.Count 'zonder net geen sectie Veiligheidsnet'
        Assert-Equal 0 @($script:Fake.ScriptTexts | Where-Object { $_ -match 'RiseSafetyNet' }).Count 'en niets van het net'
        Assert-True (-not (Test-TextContainsGuid -Text ($run.Lines + $run.DiagnoseText + $run.Output))) 'geen ID''s'
    }

    Invoke-ImageTest -Name 'Agent valt uit zonder net, wachttijd van 10 minuten: de eerste start meldt sinds wanneer de VM niet antwoordde en de diagnose stopt zodra de 10 minuten om zijn' -Action {
        # De agent valt na 6 minuten uit, dus midden in de wachtlus van de eerste start (die begint na ongeveer 3,6 minuten): de eerste mislukte aanroep komt na de uitval, de wachttijd van
        # 10 minuten is om voordat de bewaker 10 minuten na die aanroep opgeeft, en de bewaker geeft op tijdens de diagnose. De pipeline leest first-boot.json nu ook tijdens de wachtlus
        # (extra aanroepen zolang de agent antwoordt); de volgorde hangt daarom af van het moment van de uitval en niet van een paar seconden.
        $run = Invoke-NetCycle -Name 'n4b' -Option @{ AgentDownAfterMinutes = 6; FailSeconds = 90 }
        $cycle = $run.Cycle
        Assert-True ($cycle.Failure -match 'De eerste start was na 10 minuten niet klaar\. Laatste staat van de probe: unreachable') "de wachttijd van de eerste start was om (fout: $($cycle.Failure))"
        Assert-True ($cycle.Failure -match 'De VM-agent antwoordde niet meer sinds \d{4}-\d\d-\d\dT[\d:]+Z \(\d+ aanroepen van Run Command mislukten sinds die tijd\); is de VM-agent 10 minuten onbereikbaar zonder veiligheidsnet, dan geeft de pipeline op') 'met sinds wanneer de VM niet antwoordde'
        Assert-True ($null -ne $cycle.Diagnose -and $cycle.Diagnose.Ran) 'de diagnose probeerde het nog'
        Assert-Equal 0 $script:Fake.DiagParts 'maar geen enkel deel kwam aan'
        Assert-True ($cycle.Reach.GaveUp) 'de bewaker gaf tijdens de diagnose op'
        Assert-True ($run.DiagnoseText -match 'niet gelezen: agent onbereikbaar sinds') 'de eerste deel dat niet is gelezen, noemt de reden'
        Assert-True ($run.DiagnoseText -match 'niet gelezen: de VM-agent is onbereikbaar \(zie het eerste deel dat niet gelezen is\)') 'de rest verwijst ernaar'
        Assert-True ($script:Fake.RunCommandFailures -le 10) "weinig mislukte aanroepen ($($script:Fake.RunCommandFailures))"
        Assert-True ($run.Minutes -lt 30) "klaar binnen 30 nepminuten ($([int] $run.Minutes))"
        Assert-Equal 1 $script:Fake.Deleted 'de VM is verwijderd'
    }

    Invoke-ImageTest -Name 'Een Run Command die blijft hangen duurt hoogstens de harde limiet: een VM zonder agent houdt de run geen uren vast' -Action {
        $run = Invoke-NetCycle -Name 'n5' -Option @{ AgentDownAfterMinutes = 4; FailSeconds = 1200 }
        Assert-True ($run.Cycle.Reach.GaveUp -and $run.DiagnoseText -match 'agent onbereikbaar sinds') 'de pipeline geeft op en meldt het'
        Assert-True ($run.Cycle.Failure -match 'De VM-agent antwoordde niet meer sinds') 'de fout van de eerste start noemt sinds wanneer de VM niet antwoordde'
        Assert-True ($script:Fake.RunCommandFailures -le 2) "na een of twee aanroepen van 20 minuten ($($script:Fake.RunCommandFailures))"
        Assert-True ($run.Minutes -lt 40) "de run is binnen 40 nepminuten klaar ($([int] $run.Minutes))"
        Assert-Equal 0 $script:Fake.DiagParts 'zonder diagnose'
        Assert-Equal 1200 $script:RunCommandHardLimitSeconds 'de harde limiet van een aanroep is 20 minuten'
        # De limiet gaat mee naar az: Invoke-AzVmRunCommand geeft -TimeoutSeconds door aan Invoke-AzSafe.
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $buildRoot 'PostBuild.Lib.ps1'), [ref] $tokens, [ref] $parseErrors)
        $function = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-AzVmRunCommand' }, $true)[0]
        $azCalls = @($function.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Invoke-AzSafe' }, $true))
        Assert-Equal 1 $azCalls.Count 'een aanroep van az'
        Assert-True ($azCalls[0].Extent.Text -match '-TimeoutSeconds \$TimeoutSeconds') 'met de tijdslimiet'
        $default = @($function.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'TimeoutSeconds' })[0].DefaultValue.Extent.Text
        Assert-Equal '$script:RunCommandHardLimitSeconds' $default 'die standaard de harde limiet is'
    }

    Invoke-ImageTest -Name 'Net geplaatst maar de agent komt niet terug: de pipeline wacht tot N + 10 minuten na de installatie, meldt dat het bestand niet is gelezen en stopt' -Action {
        $run = Invoke-NetCycle -Name 'n6' -NetMinutes 12 -Option @{ AgentDownAfterMinutes = 5; AgentRecoversAfterNet = $false }
        $cycle = $run.Cycle
        $net = $cycle.SafetyNet
        Assert-True ($net.Installed -and -not $net.Disarmed) 'het net is geplaatst en niet weggehaald'
        Assert-True ($cycle.Failure -match 'De VM-agent van de test-VM is onbereikbaar: agent onbereikbaar sinds') "de fout noemt de agent (fout: $($cycle.Failure))"
        Assert-True ($cycle.Failure -match 'het veiligheidsnet \(12 minuten\) is verlopen: N \+ 10 minuten na de installatie kwam de agent niet terug') 'en dat het net verliep'
        Assert-True ($net.Read.Attempted -and -not $net.Read.Ok) 'het lezen is geprobeerd en mislukt'
        Assert-True ($run.Section -match 'Het bestand safetynet\.txt is NIET gelezen: agent onbereikbaar sinds') 'de sectie zegt: niet gelezen'
        Assert-True ($run.Section -match 'De VM-agent was onbereikbaar sinds \d{4}-\d\d-\d\dT[\d:]+Z en kwam niet meer terug\. Laatste agentstatus uit de instance view: Not Ready') 'met de laatste agentstatus'
        $installedAt = $net.InstalledUtc
        $gaveUp = $cycle.Reach.GaveUpUtc
        Assert-True ($gaveUp -ge $installedAt.AddMinutes(21) -and $gaveUp -lt $installedAt.AddMinutes(26)) "de pipeline wachtte tot N + 10 minuten na de installatie, niet langer ($([math]::Round(($gaveUp - $installedAt).TotalMinutes, 1)) minuten)"
        Assert-True ($script:Fake.RunCommandFailures -le 3) "zonder reeks Run Commands ($($script:Fake.RunCommandFailures) mislukt)"
        Assert-True ($run.Minutes -lt 40) "binnen 40 nepminuten klaar ($([int] $run.Minutes))"
        Assert-Equal 0 $script:Fake.DiagParts 'de diagnose is overgeslagen'
        Assert-Equal 1 $script:Fake.Deleted 'de VM is verwijderd'
        Assert-True ($run.Lines -match 'Veiligheidsnet \(alleen test-VM\): ') 'het testresultaat noemt het net'
    }

    Invoke-ImageTest -Name 'Net en VM antwoorden beide: het net gaat af terwijl de agent bereikbaar blijft; de sectie zegt dat er geen onderbreking was' -Action {
        $run = Invoke-NetCycle -Name 'n7' -NetMinutes 5
        $cycle = $run.Cycle
        Assert-True ($cycle.SafetyNet.Fired -and $cycle.SafetyNet.Read.Ok) 'het net ging af en is gelezen'
        Assert-True ($cycle.Failure -match 'De eerste start was na 10 minuten niet klaar') 'de eerste start kwam niet klaar'
        Assert-True ($null -ne $cycle.Diagnose -and $cycle.Diagnose.Ran) 'de diagnose draaide'
        Assert-Equal 0 $cycle.Reach.Episodes.Count 'geen onderbreking van de agent'
        Assert-True ($run.Section -match 'VM-agent na het herstel: het uitgaande verkeer stond weer op Allow \(volgens de VM was het net klaar om [^)]+\); de pipeline mat geen onderbreking van de agent') 'de sectie zegt dat er niets terug hoefde te komen'
        Assert-True ($run.Section.Contains($required.Replace('12', '5'))) 'de vaste tekst met 5 minuten'
        Assert-True ($script:Fake.Events.IndexOf('net-read') -gt $script:Fake.Events.IndexOf('diagnose')) 'het net is gelezen na de diagnose'
    }

    Invoke-ImageTest -Name 'Het net kan niet worden geplaatst: een waarschuwing, de test gaat door zoals zonder net' -Action {
        $fails = Invoke-NetCycle -Name 'n8' -NetMinutes 12 -Option @{ InstallFails = $true; FirstStartOkAtMinutes = 4 }
        Assert-True ($null -ne $fails.Cycle.SafetyNet -and -not $fails.Cycle.SafetyNet.Installed) 'niet geplaatst'
        Assert-Equal 2 $script:Fake.InstallCalls 'na twee pogingen'
        Assert-True ($fails.Cycle.SafetyNet.InstallDetail -match 'de Run Command mislukte' -and $fails.Cycle.SafetyNet.InstallDetail -match 'na 2 pogingen') 'met de reden'
        Assert-True (@($fails.Cycle.Warnings | Where-Object { $_ -match 'Het veiligheidsnet is niet geplaatst' }).Count -eq 1) 'een waarschuwing'
        Assert-Equal 'geslaagd' $fails.Cycle.FirstStart 'de eerste start liep door'
        Assert-Equal 0 @($script:Fake.Events | Where-Object { $_ -eq 'net-disarm' }).Count 'er is niets weg te halen'
        Assert-True (@($fails.Cycle.Problems | Where-Object { $_ -match 'veiligheidsnet' }).Count -eq 0) 'geen probleem van de test zelf'
        Assert-True ($fails.Section -match 'Het veiligheidsnet is NIET geplaatst: de Run Command mislukte') 'de sectie zegt het'
        $refused = Invoke-NetCycle -Name 'n9' -NetMinutes 12 -Option @{ InstallRefuses = 'minutes-out-of-range'; FirstStartOkAtMinutes = 4 }
        Assert-True ($refused.Cycle.SafetyNet.InstallDetail -match 'het script weigerde het net te plaatsen \(reden: minutes-out-of-range\)') 'een weigering van het script staat er met de reden'
        Assert-Equal 1 $script:Fake.InstallCalls 'een weigering wordt niet herhaald'
    }

    Invoke-ImageTest -Name 'Het weghalen mislukt: het net kan nog afgaan, dus de test is niet representatief en telt niet als geslaagd' -Action {
        $run = Invoke-NetCycle -Name 'n10' -NetMinutes 12 -Option @{ DisarmFails = $true; FirstStartOkAtMinutes = 4 }
        $net = $run.Cycle.SafetyNet
        Assert-True ($net.Installed -and -not $net.Disarmed -and -not $net.Fired) 'geplaatst, niet weggehaald'
        Assert-True ($net.DisarmDetail -match 'de Run Command mislukte') 'met de reden'
        Assert-True (-not $run.Cycle.Passed) 'de test is niet geslaagd'
        Assert-True (@($run.Cycle.Problems | Where-Object { $_ -match 'Het veiligheidsnet kon niet worden weggehaald .*het kan nog afgaan en de VM verandert dan\. De test is niet representatief' }).Count -eq 1) 'met het probleem'
        Assert-True ($run.Section -match 'niet vastgesteld is of het afging: het weghalen mislukte') 'de sectie zegt dat niet vastgesteld is of het afging'
    }

    Invoke-ImageTest -Name 'Het bestand: stukken, een bestand zonder EINDE, een bestand dat er niet is en een run zonder tijd' -Action {
        Set-FakeAz -Option @{ NetWorks = $true }
        $session = [pscustomobject]@{ ResourceGroup = $runGroup; VmName = 'vm-risetest-1'; WorkDirectory = (Join-Path $work 'r1'); Sleep = { param($Seconds) $script:Now = $script:Now.AddSeconds($Seconds) }; Clock = { $script:Now = $script:Now.AddSeconds(1); $script:Now } }
        New-Item -ItemType Directory -Force -Path $session.WorkDirectory | Out-Null
        $script:Now = $baseTime
        $script:Fake.CreatedAt = $baseTime.AddSeconds(-600)
        $guardA = Enter-VmGuard -Session $session
        $guardA.Net = New-SafetyNetState -Minutes 12
        $guardA.Net.Installed = $true
        $guardA.Net.InstalledUtc = $baseTime
        $guardA.Net.FiresUtc = $baseTime.AddMinutes(12)
        $guardA.Net.GraceUntilUtc = $baseTime.AddMinutes(22)
        $script:Fake.NetInstalled = $true
        $script:Fake.NetInstalledAt = $baseTime
        $script:Fake.NetFiresAt = $baseTime.AddMinutes(12)
        # Het bestand bestaat niet: de VM antwoordt, het net moest allang af zijn.
        $script:Now = $baseTime.AddMinutes(30)
        $script:Fake.Options.NetWorks = $false
        $missing = Receive-VmSafetyNet -Guard $guardA
        Assert-True ($missing.Attempted -and -not $missing.Ok) 'geprobeerd, niets gelezen'
        Assert-True ($missing.Detail -match 'de VM antwoordt, maar safetynet\.txt bestaat niet') "met de reden ($($missing.Detail))"
        Assert-True (@($missing.TaskLines).Count -ge 1 -and $missing.TaskLines[0] -match '^TAAK RISE-TestSafetyNet') 'en de staat van de taken'
        # Een bestand zonder EINDE dat al lang niet is bijgewerkt: wat er staat is wat het script schreef.
        $script:Fake.Options.NetWorks = $true
        $script:Fake.Options.FileIncomplete = $true
        $stale = Receive-VmSafetyNet -Guard $guardA
        Assert-True ($stale.Ok -and -not $stale.Complete) 'gelezen, maar niet compleet'
        Assert-True ($stale.Detail -match 'niet afgesloten \(geen EINDE\) en al 600 seconden niet bijgewerkt') "met de reden ($($stale.Detail))"
        # Een compleet bestand in stukken van 30 regels.
        $script:Fake.Options.FileIncomplete = $false
        $full = Receive-VmSafetyNet -Guard $guardA
        Assert-True ($full.Ok -and $full.Complete -and $full.Parts -ge 3) "compleet, in $($full.Parts) stukken"
        Assert-Equal @(New-NetFileLine -FiredAt $script:Fake.NetFiresAt -Filler 70).Count @($full.Lines).Count 'alle regels'
        Assert-True ($full.Detail -eq '') 'zonder opmerking'
        Exit-VmGuard

        # Een net dat niet is geplaatst of is weggehaald, geeft niets te lezen en roept de VM niet aan.
        $calls = $script:Fake.RunCommandCalls
        $guardB = Enter-VmGuard -Session $session
        $guardB.Net = New-SafetyNetState -Minutes 12
        $notInstalled = Receive-VmSafetyNet -Guard $guardB
        Assert-True (-not $notInstalled.Attempted -and $notInstalled.Detail -match 'niet geplaatst') 'niet geplaatst: niets te lezen'
        $guardB.Net.Installed = $true
        $guardB.Net.Disarmed = $true
        $gone = Receive-VmSafetyNet -Guard $guardB
        Assert-True (-not $gone.Attempted -and $gone.Detail -match 'weggehaald voordat het afging') 'weggehaald: niets te lezen'
        Assert-Equal $calls $script:Fake.RunCommandCalls 'geen aanroep van de VM'
        Exit-VmGuard

        # Met te weinig tijd in de run wordt er niet gelezen.
        $guardC = Enter-VmGuard -Session $session
        $guardC.Net = New-SafetyNetState -Minutes 12
        $guardC.Net.Installed = $true
        $guardC.Net.FiresUtc = $baseTime
        $script:Now = $baseTime
        Set-RunDeadline -Utc $baseTime.AddMinutes(2)
        try {
            $late = Receive-VmSafetyNet -Guard $guardC
        }
        finally {
            Set-RunDeadline -Utc $null
            Exit-VmGuard
        }
        Assert-True (-not $late.Attempted -and $late.Detail -match 'niet gelezen: de run heeft nog \d+ minuten') 'te weinig tijd: niet gelezen'
        Assert-Equal $calls $script:Fake.RunCommandCalls 'en de VM niet aangeroepen'
    }

    Invoke-ImageTest -Name 'Alleen de test-VM van de run: het net weigert elke andere resource group en elke andere VM, zonder iets aan de VM te vragen' -Action {
        Set-FakeAz -Option @{}
        $script:Now = $baseTime
        $targets = @(
            @{ Group = 'rg-rise-gallery-primary'; Vm = 'vm-risetest-1'; Why = 'de groep van een gallery' },
            @{ Group = $runGroup; Vm = 'vm-risebuild-1'; Why = 'de bouw-VM' },
            @{ Group = $runGroup; Vm = 'vm-risetest-1; Remove-Item'; Why = 'een naam met een opdracht erin' },
            @{ Group = 'rg-prod-vm'; Vm = 'vm-risetest-2'; Why = 'een groep buiten het project' }
        )
        foreach ($target in $targets) {
            $session = [pscustomobject]@{ ResourceGroup = $target.Group; VmName = $target.Vm; WorkDirectory = (Join-Path $work 't1'); Sleep = { param($s) }; Clock = { $script:Now } }
            $guard = Enter-VmGuard -Session $session
            $before = $script:Fake.RunCommandCalls
            $net = Install-VmSafetyNet -Guard $guard -Minutes 12
            Assert-True (-not $net.Installed) "geweigerd voor $($target.Why)"
            Assert-True ($net.InstallDetail -match 'Een experiment mag alleen') "met de reden ($($net.InstallDetail))"
            $disarm = Disarm-VmSafetyNet -Guard $guard
            Assert-Equal $before $script:Fake.RunCommandCalls "geen aanroep van de VM voor $($target.Why)"
            Exit-VmGuard
        }
        # Een bedrag buiten de grenzen wordt ook geweigerd voor een geldige VM, zonder aanroep.
        $session = [pscustomobject]@{ ResourceGroup = $runGroup; VmName = 'vm-risetest-1'; WorkDirectory = (Join-Path $work 't1'); Sleep = { param($s) }; Clock = { $script:Now } }
        $guard = Enter-VmGuard -Session $session
        foreach ($minutes in 1, 4, 31, 0) {
            $net = Install-VmSafetyNet -Guard $guard -Minutes $minutes
            Assert-True (-not $net.Installed -and $net.InstallDetail -match 'toegestaan is 0 \(uit\) of 5 tot 30') "$minutes minuten wordt geweigerd"
        }
        Assert-Equal 0 $script:Fake.RunCommandCalls 'zonder aanroep van de VM'
        Exit-VmGuard
        # Een Run Command op een andere VM loopt niet door de bewaker.
        $guard = Enter-VmGuard -Session $session
        Assert-True ($null -ne (Get-VmGuardFor -ResourceGroup $runGroup -VmName 'vm-risetest-1')) 'de bewaker hoort bij deze VM'
        Assert-True ($null -eq (Get-VmGuardFor -ResourceGroup $runGroup -VmName 'vm-risetest-2')) 'niet bij een andere'
        Assert-True ($null -eq (Get-VmGuardFor -ResourceGroup 'rg-anders' -VmName 'vm-risetest-1')) 'ook niet bij dezelfde naam in een andere groep'
        Exit-VmGuard
        Assert-True ($null -eq (Get-VmGuardFor -ResourceGroup $runGroup -VmName 'vm-risetest-1')) 'en na het einde van de cyclus bij niets'
    }

    Invoke-ImageTest -Name 'Samenvatting: de vraag of de agent terugkwam na het herstel wordt per geval beantwoord, zonder meer te beweren dan gemeten is' -Action {
        $net = New-SafetyNetState -Minutes 12
        $net.FiresUtc = $baseTime.AddMinutes(12)
        $file = @(New-NetFileLine -FiredAt $baseTime.AddMinutes(12) -Filler 2)
        $reach = [pscustomobject]@{ Since = $null; LastAgentText = 'Ready'; ReadyAfterWaitUtc = $baseTime.AddMinutes(13); Episodes = @([pscustomobject]@{ Since = $baseTime.AddMinutes(6); Until = $baseTime.AddMinutes(14); Failures = 1 }) }
        $back = (Get-SafetyNetReturnLine -Net $net -Reach $reach -FileLine $file) -join ' '
        Assert-True ($back -match 'VM-agent na het herstel: JA' -and $back -match 'de instance view meldde Ready om ' -and $back -match '2 minuten na het geplande afgaan van het net') "JA met de tijden ($back)"
        Assert-True ($back -match 'Afgeleid, niet bewezen' -and $back -match 'wat op de firewall wijst als oorzaak van het verlies \(een meting op deze ene test-VM\)') 'en de grens van de afleiding'
        $early = [pscustomobject]@{ Since = $null; LastAgentText = 'Ready'; ReadyAfterWaitUtc = $null; Episodes = @([pscustomobject]@{ Since = $baseTime.AddMinutes(6); Until = $baseTime.AddMinutes(9); Failures = 1 }) }
        $before = (Get-SafetyNetReturnLine -Net $net -Reach $early -FileLine $file) -join ' '
        Assert-True ($before -match 'de agent was al terug voor het net moest afgaan' -and $before -match 'het herstel is dan niet de reden dat de agent terugkwam') "al terug voor het afgaan ($before)"
        $never = [pscustomobject]@{ Since = $baseTime.AddMinutes(6); LastAgentText = 'Not Ready; VM Agent is unresponsive.'; ReadyAfterWaitUtc = $null; Episodes = @() }
        $gone = (Get-SafetyNetReturnLine -Net $net -Reach $never -FileLine $file) -join ' '
        Assert-True ($gone -match 'de agent kwam NIET terug' -and $gone -match 'Not Ready; VM Agent is unresponsive' -and $gone -match 'komt dan niet \(alleen\) door het uitgaande verkeer') "kwam niet terug ($gone)"
        $none = [pscustomobject]@{ Since = $null; LastAgentText = ''; ReadyAfterWaitUtc = $null; Episodes = @() }
        Assert-True ((Get-SafetyNetReturnLine -Net $net -Reach $none -FileLine $file) -join ' ' -match 'de pipeline mat geen onderbreking van de agent') 'geen onderbreking gemeten'
        Assert-True ((Get-SafetyNetReturnLine -Net $net -Reach $null -FileLine $file) -join ' ' -match 'de pipeline mat de bereikbaarheid van de agent niet') 'zonder meting'
        $failed = @($file | Where-Object { $_ -notmatch '^HERSTEL Set-NetFirewallProfile' }) + 'HERSTEL Set-NetFirewallProfile MISLUKT: toegang geweigerd'
        Assert-True ((Get-SafetyNetReturnLine -Net $net -Reach $reach -FileLine $failed) -join ' ' -match 'het herstel van de verbinding is niet gelukt volgens het bestand( \([^)]*\))?; er valt niets te zeggen over de terugkeer van de agent') 'een mislukt herstel'
        $noRestore = @($file | Where-Object { $_ -notmatch '^HERSTEL' })
        Assert-True ((Get-SafetyNetReturnLine -Net $net -Reach $reach -FileLine $noRestore) -join ' ' -match 'niet gelukt volgens het bestand') 'een bestand zonder herstelregel telt niet als herstel'
        $viaNetsh = @($file | Where-Object { $_ -notmatch '^HERSTEL Set-NetFirewallProfile' }) + 'HERSTEL Set-NetFirewallProfile MISLUKT: NetSecurity laadt niet' + 'HERSTEL netsh advfirewall set (domainprofile, privateprofile, publicprofile) firewallpolicy <inkomend zoals het was>,allowoutbound: gelukt'
        Assert-True ((Get-SafetyNetReturnLine -Net $net -Reach $reach -FileLine $viaNetsh) -join ' ' -match 'VM-agent na het herstel: JA') 'een herstel met netsh telt als herstel'

        # De kernregels: alleen de regels die de vragen van de test beantwoorden, in de volgorde van het bestand.
        $key = @(Get-SafetyNetKeyLine -FileLine $file)
        Assert-True ($key -contains 'SIDTYPE WindowsAzureGuestAgent: NONE' -and $key -contains 'REGELS rise-*: 31 in de ActiveStore, 31 ingeschakeld') 'het type service-SID en het aantal regels'
        Assert-True (@($key | Where-Object { $_ -match '^(REGEL rise-wireserver|DIENST |PROFIEL |APPLY-PROFILE firewall|APPLY-PROFILE stap|WAAPPAGENT regels|WAAPPAGENT laatste heartbeat|HERSTEL |EINDE )' }).Count -ge 9) 'de regels van de agent, de diensten, het profiel, de firewall, WaAppAgent en het herstel'
        Assert-True (@($key | Where-Object { $_ -like '| *' }).Count -eq 0) 'niets uit de staarten van de logboeken'
        $many = @(1..30 | ForEach-Object { "BLOKKADE ${_}x app.exe 10.0.0.$_`:443 TCP filter 1" }) + 'BLOKKADES 30 gebeurtenissen'
        $keyMany = @(Get-SafetyNetKeyLine -FileLine $many)
        Assert-Equal 9 $keyMany.Count 'van de geblokkeerde verbindingen de samenvatting en de eerste acht'
        Assert-Equal 0 @(Get-SafetyNetKeyLine -FileLine @()).Count 'een leeg bestand: geen kernregels'

        # De korte statustekst per staat van het net.
        Assert-Equal '' (Get-SafetyNetStatusText -Net $null) 'zonder net niets'
        Assert-Equal 'niet geplaatst' (Get-SafetyNetStatusText -Net (New-SafetyNetState -Minutes 12)) 'niet geplaatst'
        $state = New-SafetyNetState -Minutes 12
        $state.Installed = $true
        Assert-Equal 'geplaatst; niet vastgesteld of het afging' (Get-SafetyNetStatusText -Net $state) 'geplaatst'
        $state.Disarmed = $true
        Assert-Equal 'weggehaald (de eerste start was klaar voor het afging)' (Get-SafetyNetStatusText -Net $state) 'weggehaald'
        $state.Disarmed = $false
        $state.Fired = $true
        Assert-Equal 'afgegaan; niet vastgesteld of het net de verbinding herstelde (de VM is niet representatief)' (Get-SafetyNetStatusText -Net $state) 'afgegaan, zonder besluit'
        $state.Read = [pscustomobject]@{ Ok = $true }
        Assert-Equal 'afgegaan en gelezen; niet vastgesteld of het net de verbinding herstelde (de VM is niet representatief)' (Get-SafetyNetStatusText -Net $state) 'afgegaan en gelezen, zonder besluit'
    }

    Invoke-ImageTest -Name 'Wachtlus: tijd die de pipeline op een VM zonder agent wachtte terwijl het net liep, telt niet mee voor de tijdslimiet; het einde van de run blijft gelden' -Action {
        $script:Now = $baseTime
        $sleep = { param($Seconds) $script:Now = $script:Now.AddSeconds($Seconds) }
        $clock = { $script:Now = $script:Now.AddSeconds(1); $script:Now }
        $never = { [pscustomobject]@{ Done = $false; Value = 'x' } }
        $plain = Invoke-WithPolling -Probe $never -TimeoutSeconds 120 -IntervalSeconds 30 -Sleep $sleep -Clock $clock
        Assert-True ($plain.TimedOut -and $plain.WaitedSeconds -le 130) "zonder extra tijd: de limiet geldt ($($plain.WaitedSeconds) s)"
        $script:Now = $baseTime
        $extra = [pscustomobject]@{ Seconds = [double] 0 }
        $probe = { $extra.Seconds = 300; [pscustomobject]@{ Done = $false; Value = 'x' } }.GetNewClosure()
        $excused = Invoke-WithPolling -Probe $probe -TimeoutSeconds 120 -IntervalSeconds 30 -Sleep $sleep -Clock $clock -ExtraSeconds { $extra.Seconds }.GetNewClosure()
        Assert-True ($excused.TimedOut -and $excused.WaitedSeconds -ge 400 -and $excused.WaitedSeconds -le 440) "met 300 s extra: de limiet schuift op ($($excused.WaitedSeconds) s)"
        $script:Now = $baseTime
        Set-RunDeadline -Utc $baseTime.AddMinutes(3)
        try {
            Assert-Throws { Invoke-WithPolling -Probe $probe -TimeoutSeconds 120 -IntervalSeconds 30 -Sleep $sleep -Clock $clock -ExtraSeconds { 99999 } } 'De tijd van de run is op' 'het einde van de run gaat voor, ook met extra tijd'
        }
        finally {
            Set-RunDeadline -Utc $null
        }
    }
}
finally {
    Set-AzSafeRunner -Runner $null
    Reset-AzSafeState
    Exit-VmGuard
    $env:AZURE_SUBSCRIPTION_ID = $previousSubscription
    Remove-TestWorkspace -Path $work
}

Write-TestSummary
