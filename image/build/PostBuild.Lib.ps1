Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'ImageBuild.Azure.ps1')
. (Join-Path $PSScriptRoot 'FirstBootDiagnose.Lib.ps1')
. (Join-Path $PSScriptRoot 'PayloadOverlay.Lib.ps1')
. (Join-Path $PSScriptRoot 'SafetyNet.Lib.ps1')
. (Join-Path $PSScriptRoot 'AcceptanceRun.Lib.ps1')
. (Join-Path $PSScriptRoot 'FirstBootFirewall.Lib.ps1')
. (Join-Path $PSScriptRoot 'EndState.Lib.ps1')
. (Join-Path $PSScriptRoot 'AppControlLayers.Lib.ps1')
. (Join-Path $PSScriptRoot 'BootTimeline.Lib.ps1')
. (Join-Path $PSScriptRoot 'AcceptanceRounds.Lib.ps1')
. (Join-Path $PSScriptRoot 'EnforcementCanary.Lib.ps1')
. (Join-Path $PSScriptRoot 'AppControlVariant.Lib.ps1')
. (Join-Path $PSScriptRoot 'CanaryLadder.Lib.ps1')
. (Join-Path $PSScriptRoot 'StartEvidence.Lib.ps1')
. (Join-Path $PSScriptRoot 'LogPages.Lib.ps1')
. (Join-Path $PSScriptRoot 'Experiment.Lib.ps1')
. (Join-Path $PSScriptRoot 'AppIdMeasurement.Lib.ps1')
. (Join-Path $PSScriptRoot 'ButtonProof.Lib.ps1')
. (Join-Path $PSScriptRoot 'BootEvidence.Lib.ps1')
. (Join-Path $PSScriptRoot 'CodeIntegrityBlocks.Lib.ps1')
. (Join-Path $PSScriptRoot 'PlatformAcl.Lib.ps1')

# De teststap na de build (besluit 15 van het ontwerp). Voor elke gallery in postBuild.galleries maakt de pipeline een test-VM van
# de nieuwe imageversie, draait de probe en de aanvalstest met Run Command en schrijft de uitkomst in de samenvatting.
# Alles in Azure loopt via Invoke-AzSafe. Er komen geen ID's in het log en het wachtwoord van de VM wordt afgeschermd.

$script:RunCommandFolder = Join-Path $PSScriptRoot 'runcommand'
$script:RunCommandCounter = 0
$script:ProbeSchemaFile = Join-Path $script:ImageBuildImageRoot 'schemas\probe.schema.json'
$script:AcceptanceSchemaFile = Join-Path $script:ImageBuildImageRoot 'schemas\acceptance-result.schema.json'
$script:ProbeScript = 'C:\RISE\probe.ps1'
$script:AcceptanceOutcomes = @('blocked', 'allowed', 'absent', 'error')

# Run Command geeft hoogstens 4096 bytes terug. Een stuk van het bewijs is daarom hoogstens 3000 tekens.
$script:EvidenceChunkChars = 3000
$script:EvidenceMaxChars = 180000
$script:EvidenceMaxXmlChars = 64000000
$script:EvidenceRetries = 3
# De twee scripts die het bewijs van Code Integrity op de VM lezen: de volledige gebeurtenissen met gzip en base64 (FullLanguage: de auditronde) en het compacte formaat dat ook in Constrained Language Mode werkt
# (een gehandhaafde toegestane lijst, zie Receive-VmEvidence).
$script:EvidenceScriptName = 'Export-CodeIntegrityEvents.ps1'
$script:EvidenceClmScriptName = 'Read-CodeIntegrityBlocks.ps1'
$script:ReplicationTimeoutMinutes = 30
$script:AgentTimeoutMinutes = 20
$script:ProbeIntervalSeconds = 30
$script:StablePolls = 3
# Vanaf welke meting van de probe (bij first-boot-incomplete) de pipeline ook first-boot.json leest, om een mislukte eerste start te zien.
$script:FirstBootFailureCheckFromPoll = 2

# Het bewijs van de VM zelf (image/payload/README.md, 'AppLocker handhaaft'; PR 3b van de eigenaar van de payload, #99): de taak RISE Boot Canary bewijst bij elke opstart, 45 seconden na het opstarten, dat AppLocker een student weigert, en
# probeert zo nodig een herstelladder in de volgorde converter-task, gpupdate, service-restart (Get-RiseAppLockerLadder in RiseVm.psm1). Cijfers van de eigenaar van de payload (een rekensom
# uit de vensters, NIET gemeten op een Azure-VM): de eerste start (stap 4b) in het slechtste geval ongeveer 6 minuten, de kanarie na de herstart in het slechtste geval ongeveer 12 minuten. De namen zijn gecontroleerd tegen Test-RiseEnforcementProven in RiseVm.psm1 (main ec18f77). Tot er een uitkomst voor deze opstart is (geen staat, een andere
# opstart, de fase niet boot of de staat running), zegt de probe applocker-proof-pending: dat is wachten, geen eindtoestand. applocker-not-enforcing (de staat never: de kanarie van de VM blokkeerde nooit, ook niet na de ladder) en
# applocker-proof-error (de staat error: de kanarie kon niet starten) zijn in elke modus een fout: AppLocker staat altijd op Enabled.
$script:ProofPendingReason = 'applocker-proof-pending'
$script:ProofFailureReasons = @('applocker-not-enforcing', 'applocker-proof-error')
# Hoeveel minuten de pipeline hoogstens wacht op dat bewijs: het wachten telt zoveel minuten niet mee voor de tijdslimiet van de eerste start of van na de herstart (een korte limiet, zoals de 5 minuten van de overlay-configuratie, mag een VM die zichzelf
# herstelt niet afkappen) en blijft het bewijs daarna uit, dan is applocker-proof-pending de eindtoestand van de probe en een fout van de VM in het oordeel (15 minuten dekt de ongeveer 12 minuten van de kanarie na de herstart in het slechtste geval; register-host.ps1 -EnforcementWaitSeconds 600 dekt het gewone pad en 900 het slechtste; een VM waarop de taak niet draait, houdt de run zo niet vast).
$script:ProofPendingMinutes = 15

# De echte staat van de Entra-join (dsregcmd /status op de VM) komt binnen enkele minuten na de extensie; de pipeline wacht hoogstens zo lang.
$script:EntraJoinTimeoutMinutes = 5
$script:EntraJoinIntervalSeconds = 20
$script:EntraJoinScriptName = 'Read-EntraJoin.ps1'
$script:EntraJoinLogScriptName = 'Read-EntraJoinLog.ps1'
$script:EntraJoinLogMaxLines = 14
# Bekende foutcodes van de extensie AADLoginForWindows. Bron: Microsoft Learn, 'Sign in to a Windows virtual machine in Azure by using
# Microsoft Entra ID' (Troubleshoot deployment problems: Device name already exists, -2145648574, -2145648607) en voor 0x801c0083 een antwoord
# op Microsoft Q&A (geen documentatie). De hex-waarden zijn de omrekening van het getal met teken.
$script:EntraJoinKnownCodes = @(
    [pscustomobject]@{
        Decimal = '-2145648509'; Hex = '0x801c0083'
        Meaning = 'de hostnaam (de computernaam van de VM) is al in gebruik door een ander apparaat in de tenant. Azure ruimt het apparaat van een verwijderde VM niet op in Entra. Geef de VM een unieke computernaam of verwijder het oude apparaat in Entra (Devices).'
    },
    [pscustomobject]@{
        Decimal = '-2145648574'; Hex = '0x801c0042'
        Meaning = 'de extensie kan de tenantgegevens niet opvragen (DSREG_E_MSI_TENANTID_UNAVAILABLE): de VM heeft geen systeemtoegewezen identiteit, of de metadata-service van Azure is niet bereikbaar.'
    },
    [pscustomobject]@{
        Decimal = '-2145648607'; Hex = '0x801c0021'
        Meaning = 'enterpriseregistration.windows.net is niet bereikbaar (DSREG_AUTOJOIN_DISC_FAILED): controleer het uitgaande verkeer en de DNS van de VM.'
    }
)

function Format-Minute {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [double] $Seconds
    )

    return ([math]::Round($Seconds / 60.0, 1)).ToString('0.0', [Globalization.CultureInfo]::InvariantCulture)
}

function Get-RunCommandScriptText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name
    )

    $file = Join-Path $script:RunCommandFolder $Name
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
        throw "Het script $Name voor de VM ontbreekt in image/build/runcommand."
    }
    return (Get-Content -LiteralPath $file -Raw)
}

# Het antwoord van Run Command is JSON met een lijst value. Het item met StdOut in de code bevat de uitvoer van het script,
# het item met StdErr de foutuitvoer.
function ConvertFrom-RunCommandResult {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Raw
    )

    $stdout = ''
    $stderr = ''
    $parsed = $false
    if (-not [string]::IsNullOrWhiteSpace($Raw)) {
        $document = $null
        try {
            $document = $Raw | ConvertFrom-Json -ErrorAction Stop
        }
        catch {
            $document = $null
        }
        if ($null -ne $document) {
            foreach ($item in @(Get-OptionalProperty -InputObject $document -Name 'value' -Default @())) {
                $code = [string] (Get-OptionalProperty -InputObject $item -Name 'code' -Default '')
                $message = [string] (Get-OptionalProperty -InputObject $item -Name 'message' -Default '')
                if ($code -match 'StdOut') {
                    $stdout = $message
                    $parsed = $true
                }
                elseif ($code -match 'StdErr') {
                    $stderr = $message
                }
            }
        }
    }
    return [pscustomobject]@{ Parsed = $parsed; StdOut = $stdout.Trim(); StdErr = $stderr.Trim() }
}

# Voert een script uit op de VM met Run Command (als SYSTEM). De scripttekst gaat via een bestand in de werkmap (--scripts @bestand),
# zodat er geen aanhalingstekens van de shell in de weg zitten. Success is alleen true als az slaagde en het antwoord een StdOut heeft.
# Reached is true als az slaagde (de VM antwoordde): bij false is de VM niet bereikt (de agent antwoordt niet, of de aanroep verliep).
# Hoort de VM bij de bewaker van de test-VM (SafetyNet.Lib.ps1), dan wacht deze functie eerst op de agent als het veiligheidsnet loopt, of geeft ze meteen op als de
# agent al te lang onbereikbaar is (Skipped is dan true en az is niet aangeroepen). Elke aanroep heeft een harde tijdslimiet (RunCommandHardLimitSeconds): az heeft er
# zelf geen, en een Run Command op een VM zonder agent kan uren duren.
function Invoke-AzVmRunCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $VmName,

        [Parameter(Mandatory)]
        [string] $ScriptText,

        [Parameter(Mandatory)]
        [string] $WorkDirectory,

        [string] $Description = 'script op de VM uitvoeren',

        [int] $TimeoutSeconds = $script:RunCommandHardLimitSeconds
    )

    $guard = Get-VmGuardFor -ResourceGroup $ResourceGroup -VmName $VmName
    $startedAt = $null
    if ($null -ne $guard) {
        $gate = Wait-VmGuardReady -Guard $guard
        if ($gate.GiveUp) {
            return [pscustomobject]@{ Success = $false; StdOut = ''; StdErr = ''; Detail = (Get-ShortText -Text ([string] $gate.Text) -MaxLength 500); Reached = $false; Skipped = $true }
        }
        $startedAt = & $guard.Clock
    }
    $folder = Join-Path $WorkDirectory 'runcommand'
    New-Item -ItemType Directory -Force -Path $folder | Out-Null
    $script:RunCommandCounter++
    $file = Join-Path $folder ('script-{0:D4}.ps1' -f $script:RunCommandCounter)
    [IO.File]::WriteAllText($file, $ScriptText, [Text.UTF8Encoding]::new($false))
    try {
        $answer = Invoke-AzSafe -Arguments @(
            'vm', 'run-command', 'invoke', '--resource-group', $ResourceGroup, '--name', $VmName,
            '--command-id', 'RunPowerShellScript', '--scripts', "@$file", '--output', 'json') `
            -AllowFailure -Quiet -Description $Description -TimeoutSeconds $TimeoutSeconds
    }
    finally {
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    }
    if (-not $answer.Success) {
        $detail = Get-ShortText -Text $answer.SafeError
        if ($null -ne $guard) {
            Register-VmGuardResult -Guard $guard -Reached $false -Started $startedAt -Detail $detail
            Add-VmGuardJournal -Guard $guard -Description $Description -Success $false -Seconds ((& $guard.Clock) - $startedAt).TotalSeconds
        }
        return [pscustomobject]@{ Success = $false; StdOut = ''; StdErr = ''; Detail = $detail; Reached = $false; Skipped = $false }
    }
    if ($null -ne $guard) { Register-VmGuardResult -Guard $guard -Reached $true -Started $startedAt }
    $result = ConvertFrom-RunCommandResult -Raw $answer.Raw
    if ($null -ne $guard) { Add-VmGuardJournal -Guard $guard -Description $Description -Success ([bool] $result.Parsed) -Seconds ((& $guard.Clock) - $startedAt).TotalSeconds }
    $detail = if ($result.Parsed) { '' } else { 'het antwoord van Run Command bevat geen StdOut' }
    return [pscustomobject]@{ Success = $result.Parsed; StdOut = $result.StdOut; StdErr = $result.StdErr; Detail = $detail; Reached = $true; Skipped = $false }
}

function Invoke-TimedStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]] $Steps,

        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [scriptblock] $Action,

        [Parameter(Mandatory)]
        [scriptblock] $Clock
    )

    $started = & $Clock
    try {
        return (& $Action)
    }
    finally {
        $Steps.Add([pscustomobject]@{ Name = $Name; Seconds = [int] ((& $Clock) - $started).TotalSeconds })
    }
}

# --- De probe ---

# De omvang van een tekst van de VM, voor een melding: de tekst zelf is vrije tekst en komt niet in het log.
function Get-OutputShape {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    if ([string]::IsNullOrEmpty($Text)) {
        return 'leeg'
    }
    $lineCount = @($Text -split "`r?`n" | Where-Object { $_.Trim() }).Count
    return "$($Text.Length) tekens in $lineCount regel(s)"
}

# Waar in het document een fout tegen het schema zit, als pad (bij /results/naam). De rest van de melding van Test-Json kan waarden uit
# het document bevatten en blijft weg.
function Get-SchemaErrorLocation {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Message
    )

    $match = [regex]::Match([string] $Message, " at '(?<path>/[A-Za-z0-9_/.\[\]-]{0,100})'")
    if ($match.Success) {
        return " (bij $($match.Groups['path'].Value))"
    }
    return ''
}

function Get-JsonDocumentText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return $null
    }
    $first = $Text.IndexOf('{')
    $last = $Text.LastIndexOf('}')
    if ($first -lt 0 -or $last -le $first) {
        return $null
    }
    return $Text.Substring($first, $last - $first + 1)
}

# Het resultaat van de probe volgt probe.schema.json. Een afgekapt, ontbrekend of ongeldig resultaat is niet geldig.
function ConvertFrom-ProbeOutput {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $json = Get-JsonDocumentText -Text $Text
    if ($null -eq $json) {
        return [pscustomobject]@{ Valid = $false; Probe = $null; Problem = 'de uitvoer van de probe bevat geen JSON-document'; Shape = (Get-OutputShape -Text $Text) }
    }
    $check = Test-JsonAgainstSchema -Json $json -SchemaFile $script:ProbeSchemaFile
    if (-not $check.Valid) {
        $detail = if (@($check.Errors).Count -gt 0) { Get-SchemaErrorLocation -Message @($check.Errors)[0] } else { '' }
        return [pscustomobject]@{ Valid = $false; Probe = $null; Problem = "de uitvoer van de probe volgt probe.schema.json niet$detail"; Shape = (Get-OutputShape -Text $Text) }
    }
    return [pscustomobject]@{ Valid = $true; Probe = ($json | ConvertFrom-Json); Problem = ''; Shape = '' }
}

# ready, daarna de toestanden waarin de pipeline nog wacht of herstart (first-boot-incomplete, reboot-pending, probe-error, proof-pending: de kanarie van de VM zelf heeft voor deze opstart nog geen uitkomst), en not-ready voor een eindtoestand die niet klopt.
function Get-ProbeKind {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Probe
    )

    $reasons = @($Probe.reasons)
    if ($Probe.ready -eq $true) {
        return 'ready'
    }
    if ($reasons -contains 'first-boot-incomplete') {
        return 'first-boot-incomplete'
    }
    if ($reasons -contains 'reboot-pending') {
        return 'reboot-pending'
    }
    if ($reasons -contains 'probe-error') {
        return 'probe-error'
    }
    if ($reasons -contains $script:ProofPendingReason) {
        return 'proof-pending'
    }
    return 'not-ready'
}

function Invoke-ProbeOnce {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -ScriptText $script:ProbeScript `
        -WorkDirectory $Session.WorkDirectory -Description 'probe uitvoeren'
    if (-not $run.Success) {
        return [pscustomobject]@{ Kind = 'unreachable'; Probe = $null; Detail = $run.Detail }
    }
    $parsed = ConvertFrom-ProbeOutput -Text $run.StdOut
    if (-not $parsed.Valid) {
        # De tekst die de VM teruggaf wordt niet getoond: het is vrije tekst van een VM in het subscription. Alleen de omvang telt.
        $detail = "$($parsed.Problem) (uitvoer: $($parsed.Shape); foutuitvoer: $(Get-OutputShape -Text $run.StdErr); de tekst zelf wordt niet getoond)"
        return [pscustomobject]@{ Kind = 'invalid'; Probe = $null; Detail = $detail }
    }
    return [pscustomobject]@{ Kind = (Get-ProbeKind -Probe $parsed.Probe); Probe = $parsed.Probe; Detail = '' }
}

# Is de eerste start al mislukt? first-boot.json (Read-FirstBootState.ps1, een korte Run Command) meldt dan result=failed: de eerste start is dan klaar en er verandert niets meer
# zonder een nieuwe start. Result is success, failed, running, missing of unknown; Failure is de code uit het bestand (of leeg), Attempts het aantal pogingen (of $null).
function Get-FirstBootFailureCheck {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $lines = @(Get-FirstBootStateLine -Session $Session)
    $failure = ''
    $match = [regex]::Match([string] ($lines | Select-Object -First 1), 'failure=([a-z0-9-]{1,48})(?:\s|$)')
    if ($match.Success) { $failure = $match.Groups[1].Value }
    return [pscustomobject]@{
        Result = (Get-FirstBootStateResult -Line $lines)
        Failure = $failure
        Attempts = (Get-FirstBootStateAttempt -Line $lines)
        Lines = $lines
    }
}

# Een zin voor de melding als de limiet verliep terwijl de probe nog op het bewijs van de VM zelf wachtte (proof-pending); leeg bij een andere toestand.
function Get-ProofPendingNote {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Kind,

        [AllowNull()]
        [object] $PendingSeconds = 0
    )

    if ($Kind -ne 'proof-pending') { return '' }
    $seconds = $(if ($null -ne $PendingSeconds) { [double] $PendingSeconds } else { [double] 0 })
    return " De probe wachtte op het bewijs van de VM zelf (de kanarie van het image, de taak RISE Boot Canary, state\enforcement.json): ze had voor deze opstart na $(Format-Minute -Seconds $seconds) minuten wachten nog geen uitkomst ($($script:ProofPendingReason))."
}

# Pollt de probe tot ze ready zegt, een herstart vraagt of (bij een eindtoestand die niet klopt) niet meer verandert, of tot de limiet.
# In de modus audit is elke toestand zonder first-boot-incomplete, reboot-pending, probe-error en proof-pending een eindtoestand: er blokkeert dan
# niets en de redenen worden alleen gemeld. In de modus enforced telt not-ready pas als eindtoestand na een aantal polls achter elkaar.
# Zegt de probe proof-pending (de kanarie van de VM zelf heeft voor deze opstart nog geen uitkomst), dan wacht de pipeline door, in elke modus: dat wachten telt tot ProofPendingMinutes niet mee voor de tijdslimiet. Blijft het bewijs daarna uit, dan is de
# probe de eindtoestand (Kind not-ready, de reden applocker-proof-pending blijft in de probe staan) en telt het oordeel haar als fout.
# Zegt de probe first-boot-incomplete, dan leest de pipeline vanaf de tweede meting ook first-boot.json: staat daar result=failed, dan is de eerste start mislukt en wacht ze
# de rest van de limiet niet af (Kind first-boot-failed; de diagnose volgt direct). Een staat die niet te lezen is, telt niet: de pipeline pollt door.
function Wait-ProbeResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [int] $TimeoutMinutes,

        [int] $IntervalSeconds = $script:ProbeIntervalSeconds,

        [int] $StablePolls = $script:StablePolls
    )

    $guard = Get-VmGuardFor -ResourceGroup ([string] $Session.ResourceGroup) -VmName ([string] $Session.VmName)
    $state = [pscustomobject]@{ Polls = 0; Stable = 0; Unreachable = 0; Invalid = 0; LastProbe = $null; Guard = $guard; FirstBootFailure = $null; StateReads = 0; PendingSeconds = [double] 0; LastAt = $null; LastPending = $false }
    $poll = {
        param($Session, $State, $StablePolls)

        $one = Invoke-ProbeOnce -Session $Session
        $State.Polls++
        if ($null -ne $one.Probe) { $State.LastProbe = $one.Probe }
        if ($one.Kind -eq 'unreachable') { $State.Unreachable++ }
        if ($one.Kind -eq 'invalid') { $State.Invalid++ }
        if ($one.Kind -eq 'not-ready') { $State.Stable++ } else { $State.Stable = 0 }
        # De tijd tussen twee metingen waarvan de eerste proof-pending zei, telt als wachten op het bewijs van de VM zelf.
        $now = & $Session.Clock
        if ($State.LastPending -and $null -ne $State.LastAt) { $State.PendingSeconds += ($now - $State.LastAt).TotalSeconds }
        $State.LastAt = $now
        $State.LastPending = ($one.Kind -eq 'proof-pending')

        $text = if ($null -ne $one.Probe) { "redenen: $(if (@($one.Probe.reasons).Count -gt 0) { @($one.Probe.reasons) -join ', ' } else { 'geen' })" } else { $one.Detail }
        Write-SafeLine "  probe $($State.Polls): $($one.Kind); $text"

        $done = $false
        if ($one.Kind -in 'ready', 'reboot-pending') {
            $done = $true
        }
        elseif ($one.Kind -eq 'not-ready') {
            $done = ($Session.Mode -eq 'audit') -or ($State.Stable -ge $StablePolls)
        }
        elseif ($one.Kind -eq 'proof-pending' -and $State.PendingSeconds -ge ($script:ProofPendingMinutes * 60)) {
            # Het bewijs van de VM zelf blijft uit: langer wachten helpt niet. De probe is de eindtoestand; het oordeel telt applocker-proof-pending als fout.
            $one = [pscustomobject]@{ Kind = 'not-ready'; Probe = $one.Probe; Detail = "het bewijs van de VM zelf ($($script:ProofPendingReason)) bleef na $(Format-Minute -Seconds $State.PendingSeconds) minuten wachten uit" }
            $done = $true
        }
        elseif ($one.Kind -eq 'unreachable' -and $null -ne $State.Guard -and $State.Guard.Reach.GaveUp) {
            # De agent is te lang onbereikbaar en er loopt geen net: doorpollen kost alleen tijd.
            $one = [pscustomobject]@{ Kind = 'agent-unreachable'; Probe = $one.Probe; Detail = [string] $State.Guard.Reach.GiveUpText }
            $done = $true
        }
        elseif ($one.Kind -eq 'first-boot-incomplete' -and $State.Polls -ge $script:FirstBootFailureCheckFromPoll) {
            $check = Get-FirstBootFailureCheck -Session $Session
            $State.StateReads++
            Write-SafeLine "  first-boot.json: $($check.Result)$(if ($check.Failure) { "; failure=$($check.Failure)" } else { '' })"
            if ($check.Result -eq 'failed') {
                $State.FirstBootFailure = $check
                $one = [pscustomobject]@{ Kind = 'first-boot-failed'; Probe = $one.Probe; Detail = "first-boot.json meldt result=failed$(if ($check.Failure) { "; failure=$($check.Failure)" } else { '' })$(if ($null -ne $check.Attempts) { "; poging $($check.Attempts)" } else { '' })" }
                $done = $true
            }
        }
        [pscustomobject]@{ Done = $done; Value = $one }
    }
    # De tijd die de pipeline wachtte op een VM die niet antwoordde terwijl het veiligheidsnet liep, telt niet mee voor de tijdslimiet. Hetzelfde geldt voor het wachten op het bewijs van de VM zelf (proof-pending), tot ProofPendingMinutes.
    $excusedBefore = if ($null -ne $guard) { [double] $guard.Reach.ExcusedSeconds } else { [double] 0 }
    $allowance = [double] ($script:ProofPendingMinutes * 60)
    $extra = {
        $excused = $(if ($null -ne $guard) { [double] $guard.Reach.ExcusedSeconds - $excusedBefore } else { [double] 0 })
        $excused + [math]::Min([double] $state.PendingSeconds, $allowance)
    }.GetNewClosure()
    $wait = Invoke-WithPolling -Probe $poll -ProbeArgument @($Session, $state, $StablePolls) -TimeoutSeconds ($TimeoutMinutes * 60) `
        -IntervalSeconds $IntervalSeconds -Sleep $Session.Sleep -Clock $Session.Clock -ExtraSeconds $extra
    $failedCheck = $state.FirstBootFailure
    return [pscustomobject]@{
        TimedOut = $wait.TimedOut
        Kind = [string] $wait.Value.Kind
        Probe = $state.LastProbe
        Detail = [string] $wait.Value.Detail
        Polls = $state.Polls
        Unreachable = $state.Unreachable
        Invalid = $state.Invalid
        WaitedSeconds = $wait.WaitedSeconds
        AgentUnreachable = ([string] $wait.Value.Kind -eq 'agent-unreachable')
        FirstBootFailed = ([string] $wait.Value.Kind -eq 'first-boot-failed')
        FirstBootFailure = $(if ($null -ne $failedCheck) { [string] $failedCheck.Failure } else { '' })
        FirstBootAttempts = $(if ($null -ne $failedCheck) { $failedCheck.Attempts } else { $null })
        StateReads = $state.StateReads
        PendingSeconds = [int] $state.PendingSeconds
    }
}

# De melding bij een eerste start die first-boot.json als mislukt (result=failed) meldt: de pipeline wachtte de rest van de limiet niet af. Phase is 'De eerste start' of 'Na de herstart'.
function Get-FirstBootFailedFailure {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Wait,

        [Parameter(Mandatory)]
        [string] $Phase,

        [Parameter(Mandatory)]
        [int] $LimitMinutes
    )

    $failure = [string] (Get-OptionalProperty -InputObject $Wait -Name 'FirstBootFailure' -Default '')
    $attempts = Get-OptionalProperty -InputObject $Wait -Name 'FirstBootAttempts' -Default $null
    $reason = $(if ($failure) { "reden: $failure" } else { 'geen reden in het bestand' })
    $attemptText = $(if ($null -ne $attempts) { "; poging $attempts" } else { '' })
    return "${Phase}: first-boot.json meldde na $(Format-Minute -Seconds ([double] (Get-OptionalProperty -InputObject $Wait -Name 'WaitedSeconds' -Default 0))) minuten wachten result=failed ($reason$attemptText). De pipeline wachtte de rest van de limiet ($LimitMinutes minuten) niet af en leest de diagnose direct (sectie 'Diagnose eerste start')."
}

# --- De aanvalstest ---

# Het resultaat volgt acceptance-result.schema.json (dat schrijft de eigenaar van de VM-kant). Daarnaast controleert deze functie de
# verplichte velden zelf. Een afgekapt, ontbrekend of ongeldig resultaat is niet geldig. Is de tekst het PLAN van acceptance.ps1 (het script zonder -Apply), dan zegt de
# melding dat: de aanvallen zijn dan niet gedraaid.
function ConvertFrom-AcceptanceOutput {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $trimmed = ([string] $Text).Trim()
    if ($trimmed.Length -eq 0) {
        return [pscustomobject]@{ Valid = $false; Result = $null; Problem = 'de aanvalstest gaf geen uitvoer'; Shape = (Get-OutputShape -Text $Text) }
    }
    if ($trimmed -match '^Plan voor acceptance\.ps1\b') {
        return [pscustomobject]@{ Valid = $false; Result = $null; Problem = 'de uitvoer van de aanvalstest is het PLAN van acceptance.ps1: het script is zonder -Apply gestart, dus er is geen enkele aanval uitgevoerd'; Shape = (Get-OutputShape -Text $Text) }
    }
    $json = Get-JsonDocumentText -Text $Text
    if ($null -eq $json) {
        $why = if ($trimmed.StartsWith('{')) { 'de uitvoer van de aanvalstest begint als een JSON-document maar is afgekapt (er staat geen sluitende accolade in)' } else { 'de uitvoer van de aanvalstest bevat geen JSON-document' }
        return [pscustomobject]@{ Valid = $false; Result = $null; Problem = $why; Shape = (Get-OutputShape -Text $Text) }
    }
    $problem = ''
    if (Test-Path -LiteralPath $script:AcceptanceSchemaFile -PathType Leaf) {
        $check = Test-JsonAgainstSchema -Json $json -SchemaFile $script:AcceptanceSchemaFile
        if (-not $check.Valid) {
            $problem = 'de uitvoer van de aanvalstest volgt acceptance-result.schema.json niet'
            if (@($check.Errors).Count -gt 0) { $problem += Get-SchemaErrorLocation -Message @($check.Errors)[0] }
        }
    }
    $document = $null
    if (-not $problem) {
        try {
            $document = $json | ConvertFrom-Json -ErrorAction Stop
        }
        catch {
            $problem = 'de uitvoer van de aanvalstest is geen geldige JSON'
        }
    }
    if (-not $problem) {
        $results = Get-OptionalProperty -InputObject $document -Name 'results'
        $badOutcome = $false
        if ($null -ne $results) {
            foreach ($property in $results.PSObject.Properties) {
                if ($script:AcceptanceOutcomes -cnotcontains [string] $property.Value) { $badOutcome = $true }
            }
        }
        if ((Get-OptionalProperty -InputObject $document -Name 'schema') -ne 1 -or
            (Get-OptionalProperty -InputObject $document -Name 'pass') -isnot [bool] -or
            (Get-OptionalProperty -InputObject $document -Name 'cleanup') -isnot [bool] -or
            (Get-OptionalProperty -InputObject $document -Name 'setup') -isnot [string] -or
            $null -eq $results -or $badOutcome -or
            $null -eq $document.PSObject.Properties['unexpected'] -or
            $document.PSObject.Properties['unexpected'].Value -isnot [array]) {
            $problem = 'de uitvoer van de aanvalstest mist een verplicht veld of heeft een onbekende uitkomst'
        }
    }
    if ($problem) {
        return [pscustomobject]@{ Valid = $false; Result = $null; Problem = $problem; Shape = (Get-OutputShape -Text $Text) }
    }
    return [pscustomobject]@{ Valid = $true; Result = $document; Problem = ''; Shape = '' }
}

# Het optionele veld diagnose van het resultaat van de aanvalstest: wat de launcher op de VM liet zien (taalmodus, aanmeldtype, afsluitcode van het eerste
# proces, het aantal mislukte starten en de eerste mislukte start met de stap en de Win32-foutcode). Zonder ID's en ingekort; leeg als het veld ontbreekt.
# Het is een melding van de machine en geen oordeel: het schema laat alleen korte ASCII-tekst toe, nooit het wachtwoord van de tijdelijke gebruiker.
function Get-AcceptanceDiagnoseText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Acceptance
    )

    if ($null -eq $Acceptance) { return '' }
    $diagnose = Get-OptionalProperty -InputObject $Acceptance -Name 'diagnose' -Default ''
    if ($diagnose -isnot [string]) { return '' }
    return (Get-ShortText -Text $diagnose -MaxLength 320)
}

function Invoke-AcceptanceRun {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $received = Receive-VmAcceptanceResult -Session $Session
    if (-not $received.Ok) {
        return [pscustomobject]@{ Valid = $false; Result = $null; Problem = [string] $received.Problem }
    }
    $parsed = ConvertFrom-AcceptanceOutput -Text $received.Text
    if (-not $parsed.Valid) {
        $scriptError = if ($received.Header.Error) { "; het script meldde een fout: $(Get-ShortText -Text (ConvertTo-SafeText -Text $received.Header.Error) -MaxLength 160)" } else { '' }
        $detail = "$($parsed.Problem) (uitvoer: $($parsed.Shape), in $($received.Chunks) stuk(ken) volledig ontvangen: lengte en controlesom kloppen; afsluitcode van acceptance.ps1: $($received.Header.ExitCode); de tekst zelf wordt niet getoond)$scriptError"
        return [pscustomobject]@{ Valid = $false; Result = $null; Problem = $detail }
    }
    return [pscustomobject]@{ Valid = $true; Result = $parsed.Result; Problem = '' }
}

# --- Wachten op Azure ---

function Get-AzImageVersionReplication {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $GalleryName,

        [Parameter(Mandatory)]
        [string] $ImageDefinition,

        [Parameter(Mandatory)]
        [string] $Version,

        [Parameter(Mandatory)]
        [string] $Region
    )

    $answer = Invoke-AzSafe -Arguments @(
        'sig', 'image-version', 'show', '--resource-group', $ResourceGroup, '--gallery-name', $GalleryName,
        '--gallery-image-definition', $ImageDefinition, '--gallery-image-version', $Version,
        '--expand', 'ReplicationStatus', '--query', 'replicationStatus', '--output', 'json') `
        -AllowFailure -Quiet -Description 'replicatie van de imageversie lezen'
    if (-not $answer.Success) {
        return [pscustomobject]@{ State = 'unreadable'; Aggregated = ''; Region = '' }
    }
    $status = ConvertFrom-AzJson -Raw $answer.Raw
    if ($null -eq $status) {
        return [pscustomobject]@{ State = 'not-reported'; Aggregated = ''; Region = '' }
    }
    $aggregated = [string] (Get-AzObjectValue -InputObject $status -Name 'aggregatedState')
    $regionState = ''
    foreach ($entry in @(Get-AzObjectValue -InputObject $status -Name 'summary')) {
        if ($null -eq $entry) { continue }
        $name = (([string] (Get-AzObjectValue -InputObject $entry -Name 'region')) -replace '\s', '').ToLowerInvariant()
        if ($name -eq $Region.ToLowerInvariant()) {
            $regionState = [string] (Get-AzObjectValue -InputObject $entry -Name 'state')
        }
    }
    $state = 'pending'
    if ($regionState -eq 'Failed' -or ($regionState -eq '' -and $aggregated -eq 'Failed')) {
        $state = 'failed'
    }
    elseif ($regionState -eq 'Completed' -or ($regionState -eq '' -and $aggregated -eq 'Completed')) {
        $state = 'completed'
    }
    elseif ($regionState -eq '' -and $aggregated -eq '') {
        $state = 'not-reported'
    }
    return [pscustomobject]@{ State = $state; Aggregated = $aggregated; Region = $regionState }
}

# Een test-VM start pas als de replicatie naar zijn regio klaar is. Staat de replicatiestatus er niet bij, dan gaat de wacht niet door:
# het maken van de VM uit de exacte versie is dan de eigenlijke controle.
function Wait-AzImageVersionReplicated {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $GalleryName,

        [Parameter(Mandatory)]
        [string] $ImageDefinition,

        [Parameter(Mandatory)]
        [string] $Version,

        [Parameter(Mandatory)]
        [string] $Region,

        [int] $TimeoutMinutes = $script:ReplicationTimeoutMinutes,

        [int] $IntervalSeconds = 30,

        [scriptblock] $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds },

        [scriptblock] $Clock = { [DateTime]::UtcNow }
    )

    $probe = {
        param($Group, $Gallery, $Definition, $Number, $Where)
        $read = Get-AzImageVersionReplication -ResourceGroup $Group -GalleryName $Gallery -ImageDefinition $Definition -Version $Number -Region $Where
        [pscustomobject]@{ Done = ($read.State -in 'completed', 'failed', 'not-reported'); Value = $read }
    }
    $wait = Invoke-WithPolling -Probe $probe -ProbeArgument @($ResourceGroup, $GalleryName, $ImageDefinition, $Version, $Region) `
        -TimeoutSeconds ($TimeoutMinutes * 60) -IntervalSeconds $IntervalSeconds -Sleep $Sleep -Clock $Clock
    return [pscustomobject]@{ State = [string] $wait.Value.State; TimedOut = $wait.TimedOut; WaitedSeconds = $wait.WaitedSeconds }
}

function Wait-AzVmAgentReady {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $VmName,

        [int] $TimeoutMinutes = $script:AgentTimeoutMinutes,

        [int] $IntervalSeconds = 30,

        [scriptblock] $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds },

        [scriptblock] $Clock = { [DateTime]::UtcNow }
    )

    $probe = {
        param($Group, $Name)
        $answer = Invoke-AzSafe -Arguments @('vm', 'get-instance-view', '--resource-group', $Group, '--name', $Name,
            '--query', 'instanceView.vmAgent.statuses[0].displayStatus', '--output', 'tsv') `
            -AllowFailure -Quiet -Description 'status van de VM-agent lezen'
        $status = if ($answer.Success) { $answer.Raw.Trim() } else { 'onbekend' }
        [pscustomobject]@{ Done = ($status -eq 'Ready'); Value = $status }
    }
    $wait = Invoke-WithPolling -Probe $probe -ProbeArgument @($ResourceGroup, $VmName) -TimeoutSeconds ($TimeoutMinutes * 60) `
        -IntervalSeconds $IntervalSeconds -Sleep $Sleep -Clock $Clock
    return [pscustomobject]@{ Ready = (-not $wait.TimedOut); Status = [string] $wait.Value; WaitedSeconds = $wait.WaitedSeconds }
}

function Restart-AzTestVm {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $VmName
    )

    return (Invoke-AzSafe -Arguments @('vm', 'restart', '--resource-group', $ResourceGroup, '--name', $VmName, '--output', 'none') `
            -AllowFailure -Quiet -Description 'test-VM herstarten')
}

# --- Bewijs voor de ondertekenaars (alleen in de auditronde) ---

function ConvertFrom-EvidenceHeader {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return $null
    }
    $line = @($Text -split "`r?`n" | Where-Object { $_ -match '^RISE-EVIDENCE\s' }) | Select-Object -First 1
    if ($null -eq $line) {
        return $null
    }
    $fields = @{}
    foreach ($pair in ($line -split '\s+')) {
        if ($pair -match '^([a-z0-9]+)=(.*)$') {
            $fields[$Matches[1]] = $Matches[2]
        }
    }
    $numbers = @{}
    foreach ($name in 'read', 'groups', 'unique', 'kept', 'length') {
        $value = 0
        if (-not $fields.ContainsKey($name) -or -not [int]::TryParse($fields[$name], [ref] $value) -or $value -lt 0) {
            return $null
        }
        $numbers[$name] = $value
    }
    if (-not $fields.ContainsKey('sha256') -or $fields['sha256'] -notmatch '^[0-9a-f]{64}$' -or $fields['truncated'] -notin '0', '1') {
        return $null
    }
    # format=compact: de lezing van Read-CodeIntegrityBlocks.ps1 (Constrained Language Mode: platte tekst, geen gzip en base64). Zonder het veld is het bewijs gzip en base64 (Export-CodeIntegrityEvents.ps1).
    $format = 'gzip-base64'
    if ($fields.ContainsKey('format')) {
        if ($fields['format'] -cne 'compact') {
            return $null
        }
        $format = 'compact'
    }
    return [pscustomobject]@{
        Read = $numbers['read']
        Groups = $numbers['groups']
        Unique = $numbers['unique']
        Kept = $numbers['kept']
        Truncated = ($fields['truncated'] -eq '1')
        Length = $numbers['length']
        Sha256 = $fields['sha256']
        Format = $format
    }
}

# De feitenregels die Export-CodeIntegrityEvents.ps1 voor de kopregel schrijft (RISE-EVIDENCE-LOG, -IDS, -READ, -DIR en -POLICY): wat het logboek zelf heeft (de gegevens van het logboek en een telling per
# ID van het HELE logboek), wat de export las, de bestanden per map en het beleid dat de gebeurtenissen 3076 en 3077 schreef. Alles komt van de VM: een getal moet een getal zijn en een naam moet uit
# letters, cijfers en ._- bestaan (hoogstens 45 tekens), anders telt de waarde niet mee. Geeft $null als de VM geen enkele feitenregel gaf (een oudere VM-kant).
function ConvertFrom-EvidenceFacts {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return $null
    }
    $number = {
        param($Value)
        $parsed = 0L
        if ($null -ne $Value -and ([string] $Value) -match '^[0-9]{1,15}$' -and [long]::TryParse([string] $Value, [ref] $parsed)) { return $parsed }
        return $null
    }
    $label = {
        param($Value)
        if ($null -ne $Value -and ([string] $Value) -match '^[A-Za-z0-9._-]{1,45}$') { return [string] $Value }
        return $null
    }
    $time = {
        param($Value)
        if ($null -ne $Value -and ([string] $Value) -match '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$') { return [string] $Value }
        return $null
    }
    $countsOf = {
        param($Values)
        $counts = [ordered]@{}
        foreach ($key in @($Values.Keys | Where-Object { $_ -match '^[0-9]{1,5}$' } | Sort-Object { [int] $_ })) {
            $parsed = & $number $Values[$key]
            if ($null -ne $parsed) { $counts[[string] $key] = $parsed }
        }
        return $counts
    }
    $topOf = {
        param($Values, $Prefix, $Maximum)
        $top = [System.Collections.Generic.List[object]]::new()
        for ($rank = 1; $rank -le $Maximum; $rank++) {
            $entry = [regex]::Match([string] $Values["$Prefix$rank"], '^([0-9]{1,15})x-([A-Za-z0-9._-]{1,45})$')
            if ($entry.Success) { $top.Add([pscustomobject]@{ Number = [long] $entry.Groups[1].Value; Name = $entry.Groups[2].Value }) }
        }
        return , @($top)
    }

    $log = $null
    $ids = $null
    $read = $null
    $dirs = @{}
    $policies = @{}
    $found = $false
    foreach ($line in @($Text -split "`r?`n")) {
        $head = [regex]::Match($line, '^RISE-EVIDENCE-(LOG|IDS|READ|DIR|POLICY)(?:\s+(.*))?$')
        if (-not $head.Success) {
            continue
        }
        $found = $true
        $values = @{}
        foreach ($token in @($head.Groups[2].Value -split '\s+' | Where-Object { $_ -ne '' })) {
            $pair = [regex]::Match($token, '^([A-Za-z0-9]{1,12})=(.*)$')
            if ($pair.Success -and -not $values.ContainsKey($pair.Groups[1].Value)) { $values[$pair.Groups[1].Value] = $pair.Groups[2].Value }
        }
        switch ($head.Groups[1].Value) {
            'LOG' {
                $log = [pscustomobject]@{
                    Error = (& $label $values['error']); Records = (& $number $values['records']); Oldest = (& $number $values['oldest'])
                    Size = (& $number $values['size']); Max = (& $number $values['max']); Created = (& $time $values['created']); Written = (& $time $values['written'])
                }
            }
            'IDS' {
                $ids = [pscustomobject]@{
                    Error = (& $label $values['error']); Counted = (& $number $values['counted']); Partial = ($values['partial'] -eq '1')
                    More = (& $number $values['more']); Counts = (& $countsOf $values)
                }
            }
            'READ' {
                $source = [string] $values['source']
                if ($source -notin 'log', 'file') { $source = '' }
                $read = [pscustomobject]@{ Source = $source; Counts = (& $countsOf $values) }
            }
            'DIR' {
                $id = [string] $values['id']
                if ($id -match '^[0-9]{1,5}$') {
                    $dirs[$id] = [pscustomobject]@{
                        Events = (& $number $values['events']); Paths = (& $number $values['paths']); Azure = (& $number $values['azure']); Avd = (& $number $values['avd'])
                        Folders = (& $number $values['folders']); Top = (& $topOf $values 'd' 8)
                    }
                }
            }
            'POLICY' {
                $id = [string] $values['id']
                if ($id -match '^[0-9]{1,5}$') {
                    $policies[$id] = [pscustomobject]@{
                        Events = (& $number $values['events']); Named = (& $number $values['named']); Names = (& $number $values['names']); Top = (& $topOf $values 'p' 6)
                    }
                }
            }
        }
    }
    if (-not $found) {
        return $null
    }
    return [pscustomobject]@{ Log = $log; Ids = $ids; Read = $read; Dirs = $dirs; Policies = $policies }
}

# De regels voor de samenvatting van de feiten (ConvertFrom-EvidenceFacts): alleen aantallen en de namen van mappen en beleid die de VM al tot letters, cijfers en ._- terugbracht (een GUID wordt
# weggelakt). Wat de VM niet meldde, is NIET gemeten en staat er zo. Een vergelijking van wat de export las met het logboek zelf alleen als beide van dezelfde bron en volledig zijn.
function Get-EvidenceFactLine {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Facts
    )

    if ($null -eq $Facts) {
        return @()
    }
    $logLabel = 'Microsoft-Windows-CodeIntegrity/Operational'
    $mask = { param($Value) return (ConvertTo-SafeText -Text ([string] $Value)) }
    $lines = [System.Collections.Generic.List[string]]::new()

    $log = $Facts.Log
    if ($null -eq $log) {
        $lines.Add("Het logboek $logLabel zelf (gegevens van het logboek): de VM meldde er niets over: NIET gemeten.")
    }
    elseif ($null -ne $log.Error) {
        $lines.Add("Het logboek $logLabel zelf is niet gelezen (gegevens van het logboek: $(& $mask $log.Error)): NIET gemeten.")
    }
    else {
        $parts = [System.Collections.Generic.List[string]]::new()
        if ($null -ne $log.Records) { $parts.Add("$($log.Records) records") }
        if ($null -ne $log.Oldest) {
            if ($log.Oldest -le 1) { $parts.Add("het oudste is nummer $($log.Oldest): er is nog niets overschreven") }
            else { $parts.Add("het oudste is nummer $($log.Oldest): de oudste gebeurtenissen zijn overschreven (het logboek is circulair)") }
        }
        if ($null -ne $log.Size -and $null -ne $log.Max -and $log.Max -gt 0) { $parts.Add("$($log.Size) van $($log.Max) bytes ($([math]::Round(100.0 * $log.Size / $log.Max)) procent)") }
        elseif ($null -ne $log.Size) { $parts.Add("$($log.Size) bytes") }
        if ($null -ne $log.Created) { $parts.Add("gemaakt $($log.Created)") }
        if ($null -ne $log.Written) { $parts.Add("laatst beschreven $($log.Written)") }
        $lines.Add("Het logboek $logLabel zelf (gegevens van het logboek): $($parts -join ', ').")
    }

    $ids = $Facts.Ids
    $focus = @('3076', '3077', '3089')
    if ($null -ne $Facts.Read) { $focus = @($Facts.Read.Counts.Keys) }
    if ($null -eq $ids) {
        $lines.Add('De telling per ID van het hele logboek: de VM meldde er niets over: NIET gemeten.')
    }
    elseif ($null -ne $ids.Error) {
        $lines.Add("De telling per ID van het hele logboek is niet gelukt ($(& $mask $ids.Error)): NIET gemeten.")
    }
    else {
        $main = [System.Collections.Generic.List[string]]::new()
        foreach ($key in $focus) {
            $inLog = 0
            if ($ids.Counts.Contains($key)) { $inLog = $ids.Counts[$key] }
            $main.Add("${key}: $inLog")
        }
        $others = [System.Collections.Generic.List[string]]::new()
        foreach ($key in @($ids.Counts.Keys)) {
            if ($focus -notcontains $key) { $others.Add("${key}=$($ids.Counts[$key])") }
        }
        $counted = '?'
        if ($null -ne $ids.Counted) { $counted = [string] $ids.Counted }
        $note = ''
        if ($ids.Partial) { $note = '; de telling stopte bij de tijdslimiet en is NIET volledig' }
        $otherText = ''
        if ($others.Count -gt 0) {
            $otherText = "; andere ID's: $($others -join ', ')"
            if ($null -ne $ids.More -and $ids.More -gt 0) { $otherText += " (en $($ids.More) andere ID's)" }
        }
        $lines.Add("Telling per ID in het hele logboek ($counted gebeurtenissen gelezen$note): $($main -join ', ')$otherText.")
    }

    $read = $Facts.Read
    if ($null -eq $read) {
        $lines.Add('Wat de export las, per ID: de VM meldde er niets over: NIET gemeten.')
    }
    else {
        $sourceText = 'een onbekende bron'
        if ($read.Source -eq 'log') { $sourceText = 'het logboek' }
        elseif ($read.Source -eq 'file') { $sourceText = 'een bestand van een filter, niet het logboek' }
        $readParts = [System.Collections.Generic.List[string]]::new()
        $differences = [System.Collections.Generic.List[string]]::new()
        foreach ($key in @($read.Counts.Keys)) {
            $readParts.Add("${key}: $($read.Counts[$key])")
            $inLog = 0
            if ($null -ne $ids -and $null -eq $ids.Error -and $ids.Counts.Contains($key)) { $inLog = $ids.Counts[$key] }
            if ($read.Counts[$key] -ne $inLog) { $differences.Add("${key}: $($read.Counts[$key]) gelezen tegen $inLog in het logboek") }
        }
        $comparison = ''
        if ($read.Source -eq 'file') {
            $comparison = ' Een vergelijking met het logboek zelf zegt dan niets.'
        }
        elseif ($null -eq $ids -or $null -ne $ids.Error -or $ids.Partial) {
            $comparison = ' Een vergelijking met het logboek zelf is niet mogelijk: de telling van het logboek ontbreekt of is niet volledig.'
        }
        elseif ($differences.Count -eq 0) {
            $comparison = ' Evenveel als het logboek zelf heeft voor deze ID''s: de export liet geen gebeurtenis van deze ID''s weg (daarna vallen dubbele groepen weg en wordt een te groot resultaat ingekort; zie de aantallen gelezen en bewaard bovenaan deze sectie).'
        }
        else {
            $comparison = " VERSCHIL met het logboek zelf: $($differences -join '; ') (de telling van het logboek volgt kort na het lezen: een gebeurtenis die daartussen kwam, kan het verklaren)."
        }
        $lines.Add("De export las (bron: $sourceText), voor het weglaten van dubbele groepen: $($readParts -join ', ').$comparison")
    }

    foreach ($id in @($Facts.Dirs.Keys | Sort-Object { [int] $_ })) {
        $dir = $Facts.Dirs[$id]
        if ($null -ne $dir.Events -and $dir.Events -eq 0) {
            $lines.Add("Bestanden in de gebeurtenissen $($id): geen gebeurtenissen.")
            continue
        }
        $shown = @{}
        foreach ($name in 'Events', 'Paths', 'Folders', 'Azure', 'Avd') {
            $shown[$name] = '?'
            if ($null -ne $dir.$name) { $shown[$name] = [string] $dir.$name }
        }
        $top = @($dir.Top | ForEach-Object { "$($_.Number)x $(& $mask $_.Name)" })
        $topText = 'geen mappen gemeld'
        if ($top.Count -gt 0) { $topText = $top -join '; ' }
        $lines.Add("Bestanden in de gebeurtenissen $($id): $($shown['Events']) gebeurtenissen, $($shown['Paths']) met een pad in $($shown['Folders']) mappen; onder \WindowsAzure\ of \Packages\Plugins\ (de VM-agent en de extensies van Azure): $($shown['Azure']); onder de AVD-mappen (\Program Files\Microsoft RDInfra\ en \DeployAgent\): $($shown['Avd']). Per map (de eerste twee mappen van het pad zonder het volume; onder Users alleen Users; hoogstens 45 tekens; de 8 grootste): $topText.")
    }
    foreach ($id in @($Facts.Policies.Keys | Sort-Object { [int] $_ })) {
        $policy = $Facts.Policies[$id]
        if ($null -eq $policy.Events -or $policy.Events -eq 0) {
            continue
        }
        $top = @($policy.Top | ForEach-Object { "$($_.Number)x $(& $mask $_.Name)" })
        $topText = 'geen beleid gemeld'
        if ($top.Count -gt 0) { $topText = $top -join '; ' }
        $extra = ''
        if ($null -ne $policy.Named -and $policy.Named -lt $policy.Events) { $extra += "; zonder beleidsnaam: $($policy.Events - $policy.Named)" }
        if ($null -ne $policy.Names -and $policy.Names -gt $top.Count) { $extra += "; in totaal $($policy.Names) beleidsnamen" }
        $lines.Add("Beleid dat de gebeurtenissen $($id) schreef (het veld PolicyName; de 6 grootste): $topText$extra.")
    }
    return @($lines)
}

# Controleert lengte en controlesom van de samengevoegde stukken en pakt het bewijs uit. Het uitpakken is begrensd.
function ConvertFrom-EvidencePayload {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Base64,

        [Parameter(Mandatory)]
        [string] $ExpectedSha256,

        [Parameter(Mandatory)]
        [int] $ExpectedLength
    )

    if ($Base64.Length -ne $ExpectedLength) {
        throw "De lengte van het bewijs ($($Base64.Length)) is niet de lengte die de VM meldde ($ExpectedLength)."
    }
    if ((Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($Base64))) -ne $ExpectedSha256.ToLowerInvariant()) {
        throw 'De controlesom van het bewijs klopt niet. Een stuk is verloren gegaan of veranderd.'
    }
    try {
        $compressed = [Convert]::FromBase64String($Base64)
    }
    catch {
        throw 'Het bewijs is geen geldige base64.'
    }
    $source = [IO.MemoryStream]::new($compressed)
    $gzip = [IO.Compression.GZipStream]::new($source, [IO.Compression.CompressionMode]::Decompress)
    $reader = [IO.StreamReader]::new($gzip, [Text.UTF8Encoding]::new($false))
    $builder = [Text.StringBuilder]::new()
    $buffer = [char[]]::new(65536)
    try {
        while (($count = $reader.Read($buffer, 0, $buffer.Length)) -gt 0) {
            [void] $builder.Append($buffer, 0, $count)
            if ($builder.Length -gt $script:EvidenceMaxXmlChars) {
                throw 'Het uitgepakte bewijs is groter dan de grens van 64 miljoen tekens.'
            }
        }
    }
    catch [System.IO.InvalidDataException] {
        throw 'Het bewijs is geen geldige gzip.'
    }
    finally {
        $reader.Dispose()
    }
    return $builder.ToString()
}

# Het compacte bewijs (format=compact, Read-CodeIntegrityBlocks.ps1): platte tekst zonder compressie. Controleert lengte, controlesom en het begin van de tekst en geeft de tekst terug.
function ConvertFrom-EvidenceCompact {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Text,

        [Parameter(Mandatory)]
        [string] $ExpectedSha256,

        [Parameter(Mandatory)]
        [int] $ExpectedLength
    )

    if ($Text.Length -ne $ExpectedLength) {
        throw "De lengte van het bewijs ($($Text.Length)) is niet de lengte die de VM meldde ($ExpectedLength)."
    }
    if ((Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($Text))) -ne $ExpectedSha256.ToLowerInvariant()) {
        throw 'De controlesom van het bewijs klopt niet. Een stuk is verloren gegaan of veranderd.'
    }
    if (-not $Text.StartsWith('RISE-CI-COMPACT/1<', [StringComparison]::Ordinal)) {
        throw 'Het bewijs heeft het compacte formaat (RISE-CI-COMPACT/1) niet.'
    }
    return $Text
}

function Test-XmlWellFormed {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Xml
    )

    $settings = [Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    try {
        $reader = [Xml.XmlReader]::Create([IO.StringReader]::new($Xml), $settings)
        try {
            while ($reader.Read()) { }
        }
        finally {
            $reader.Dispose()
        }
        return $true
    }
    catch {
        return $false
    }
}

# Exporteert de gebeurtenissen op de VM, haalt ze in stukken van hoogstens 3000 tekens op (elk stuk een eigen Run Command-aanroep)
# en voegt ze samen in een bestand in de werkmap. Het bestand wordt nooit als artifact geüpload: de repository is publiek.
# ScriptPrefix: regels met variabelen die vooraf op de VM worden gezet (de tweede lezing na de aanvalstest: RiseEvidenceAfterRecordId en RiseEvidencePathPrefixes); Purpose staat achter de omschrijving van elke aanroep.
# Clm: de VM draait de tekst van een Run Command in Constrained Language Mode (een gehandhaafde toegestane lijst): dan Read-CodeIntegrityBlocks.ps1 (compact formaat: een regel per bestand met het aantal, platte tekst, het
# bestand in de werkmap krijgt de extensie .txt) in plaats van Export-CodeIntegrityEvents.ps1 (de volledige gebeurtenissen met gzip en base64). Zonder Clm en zonder kopregel van de VM, met in de foutuitvoer een melding over de
# taalmodus, probeert de functie het een keer met het script voor Constrained Language Mode: de pipeline kent de taalmodus van de VM op dat moment niet altijd.
function Receive-VmEvidence {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [string] $OutputFile,

        [string] $ScriptPrefix = '',

        [string] $Purpose = '',

        [switch] $Clm
    )

    $suffix = $(if ($Purpose) { " ($Purpose)" } else { '' })
    $scriptName = $(if ($Clm) { $script:EvidenceClmScriptName } else { $script:EvidenceScriptName })
    $export = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
        -ScriptText ($ScriptPrefix + (Get-RunCommandScriptText -Name $scriptName)) -Description "gebeurtenissen van Code Integrity exporteren$suffix"
    if (-not $export.Success) {
        throw "Het exporteren van de gebeurtenissen op de VM is mislukt: $($export.Detail)"
    }
    $header = ConvertFrom-EvidenceHeader -Text $export.StdOut
    if ($null -eq $header -and -not $Clm -and ([string] $export.StdErr) -match '(?i)language mode|core types') {
        # De VM draait in Constrained Language Mode: het script met gzip en base64 kan er niet draaien. Een keer met het compacte script.
        $export = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
            -ScriptText ($ScriptPrefix + (Get-RunCommandScriptText -Name $script:EvidenceClmScriptName)) -Description "gebeurtenissen van Code Integrity lezen (Constrained Language Mode)$suffix"
        if (-not $export.Success) {
            throw "Het lezen van de gebeurtenissen op de VM (Constrained Language Mode) is mislukt: $($export.Detail)"
        }
        $header = ConvertFrom-EvidenceHeader -Text $export.StdOut
    }
    if ($null -eq $header) {
        throw "De VM gaf geen kopregel van het bewijs terug (uitvoer: $(Get-OutputShape -Text $export.StdOut); foutuitvoer: $(Get-OutputShape -Text $export.StdErr); de tekst zelf wordt niet getoond)."
    }
    $facts = ConvertFrom-EvidenceFacts -Text $export.StdOut
    if ($header.Length -gt $script:EvidenceMaxChars) {
        throw "Het bewijs is $($header.Length) tekens lang. De grens is $($script:EvidenceMaxChars)."
    }
    if ($header.Length -eq 0) {
        return [pscustomobject]@{ Header = $header; Chunks = 0; File = $null; Events = 0; Facts = $facts; Format = $header.Format }
    }

    $compact = ($header.Format -ceq 'compact')
    $chunkCount = [int] [math]::Ceiling($header.Length / [double] $script:EvidenceChunkChars)
    $parts = [System.Collections.Generic.List[string]]::new()
    for ($index = 0; $index -lt $chunkCount; $index++) {
        $expected = if ($index -lt $chunkCount - 1) { $script:EvidenceChunkChars } else { $header.Length - ($index * $script:EvidenceChunkChars) }
        $chunk = $null
        for ($attempt = 1; $attempt -le $script:EvidenceRetries -and $null -eq $chunk; $attempt++) {
            $text = "`$RiseChunkIndex = $index`n" + (Get-RunCommandScriptText -Name 'Read-EvidenceChunk.ps1')
            $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
                -ScriptText $text -Description "stuk $($index + 1) van het bewijs ophalen$suffix"
            $shape = $(if ($compact) { '^[\x21-\x7E]+$' } else { '^[A-Za-z0-9+/=]+$' })
            if ($run.Success -and $run.StdOut.Length -eq $expected -and $run.StdOut -match $shape) {
                $chunk = $run.StdOut
            }
            elseif ($attempt -lt $script:EvidenceRetries) {
                & $Session.Sleep 5
            }
        }
        if ($null -eq $chunk) {
            throw "Stuk $($index + 1) van $chunkCount van het bewijs is na $($script:EvidenceRetries) pogingen niet binnengekomen."
        }
        $parts.Add($chunk)
    }
    if ($compact) {
        $content = ConvertFrom-EvidenceCompact -Text ($parts -join '') -ExpectedSha256 $header.Sha256 -ExpectedLength $header.Length
        $target = [IO.Path]::ChangeExtension($OutputFile, '.txt')
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target) | Out-Null
        [IO.File]::WriteAllText($target, $content, [Text.UTF8Encoding]::new($false))
        return [pscustomobject]@{ Header = $header; Chunks = $chunkCount; File = $target; Events = $header.Kept; Facts = $facts; Format = 'compact' }
    }
    $xml = ConvertFrom-EvidencePayload -Base64 ($parts -join '') -ExpectedSha256 $header.Sha256 -ExpectedLength $header.Length
    if (-not (Test-XmlWellFormed -Xml $xml)) {
        throw 'Het bewijs is na het uitpakken geen geldige XML.'
    }
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $OutputFile) | Out-Null
    [IO.File]::WriteAllText($OutputFile, $xml, [Text.UTF8Encoding]::new($false))
    return [pscustomobject]@{ Header = $header; Chunks = $chunkCount; File = $OutputFile; Events = $header.Kept; Facts = $facts; Format = 'gzip-base64' }
}

# Een naam uit de gegevens van de test-VM die de samenvatting toont (uitgever, bestandsnaam): alleen letters, cijfers en gewone leestekens.
# Een andere tekst is vrije tekst uit het logboek van een VM in het subscription en wordt niet getoond.
function Get-SafeLabel {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Value,

        [int] $MaxLength = 80
    )

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return '(zonder naam)'
    }
    $text = (ConvertTo-SafeText -Text $Value).Trim()
    if ($text.Length -le $MaxLength -and $text -match "^[A-Za-z0-9 .,&'()_+<>-]+$") {
        return $text
    }
    return '(niet getoond)'
}

# Zet de uitvoer van image/tools/Get-AppControlAuditSigners.ps1 om in een paar regels met alleen AANTALLEN voor de samenvatting: de gebeurtenissen die de tool las, de
# kandidaat-ondertekenaars per soort en per dekking, de bestanden zonder handtekening per reden en het aantal opmerkingen van de tool. De namen van uitgevers en bestanden, de
# paden en de hashes staan niet in de samenvatting: de lijst zelf staat alleen in de werkmap van de run (Invoke-SignerTool) en wordt niet gepubliceerd.
# Een document met 'candidates': [] is GELDIG (er waren dan geen kandidaten). Get-OptionalProperty geeft voor een lege array $null terug (de functie rolt de array uit), dus de
# aanwezigheid van het veld wordt met PSObject.Properties getoetst. Zo meldde de test van 24 december 2026 (run 51608006326) bij een geldig document met een lege lijst
# 'De tool gaf geen lijst met kandidaten terug (uitvoer: 21311 tekens in 1 regel(s))': de uitvoer was niet afgekapt, de lijst was leeg.
function ConvertTo-SignerSummaryLine {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Json
    )

    $document = $null
    try {
        $document = $Json | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        $document = $null
    }
    if ($null -eq $document -or $null -eq $document.PSObject.Properties['candidates']) {
        return @("De tool gaf geen document met het veld candidates terug (uitvoer: $(Get-OutputShape -Text $Json); de tekst zelf wordt niet getoond).")
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $events = Get-OptionalProperty -InputObject $document -Name 'events'
    $count = {
        param($Source, $Name)
        $text = [string] (Get-OptionalProperty -InputObject $Source -Name $Name -Default '')
        $number = 0
        if ([int]::TryParse($text, [ref] $number) -and $number -ge 0) { return [string] $number }
        return '?'
    }
    $lines.Add("gebeurtenissen gelezen door de tool: $(& $count $events 'read') (3076: $(& $count $events 'audit3076'), 3077: $(& $count $events 'block3077'), 3089: $(& $count $events 'signature3089'), 3089 zonder koppeling: $(& $count $events 'unlinked3089'), dubbel: $(& $count $events 'duplicates'), overgeslagen: $(& $count $events 'skipped'))")
    $tally = {
        param($Items, $Property, $Known)
        $parts = [System.Collections.Generic.List[string]]::new()
        $other = 0
        $counted = @{}
        foreach ($item in @($Items)) {
            $value = [string] (Get-OptionalProperty -InputObject $item -Name $Property -Default '')
            if ($Known -contains $value) { $counted[$value] = 1 + [int] $counted[$value] } else { $other++ }
        }
        foreach ($name in $Known) {
            if ($counted.ContainsKey($name)) { $parts.Add("$name $($counted[$name])") }
        }
        if ($other -gt 0) { $parts.Add("andere $other") }
        return ($parts -join ', ')
    }
    $candidates = @(Get-OptionalProperty -InputObject $document -Name 'candidates' -Default @() | Where-Object { $null -ne $_ })
    if ($candidates.Count -eq 0) {
        $lines.Add('kandidaat-ondertekenaars: 0 (de tool vond geen ondertekenaars om voor te stellen)')
    }
    else {
        $lines.Add("kandidaat-ondertekenaars: $($candidates.Count) (soort: $(& $tally $candidates 'classification' @('platform', 'gemengd', 'RISE', 'onbekend')); dekking door de bekende lijst: $(& $tally $candidates 'coverage' @('none', 'partial', 'full')))")
    }
    $unsigned = @(Get-OptionalProperty -InputObject $document -Name 'unsigned' -Default @() | Where-Object { $null -ne $_ })
    if ($unsigned.Count -gt 0) {
        $lines.Add("bestanden zonder handtekening: $($unsigned.Count) (reden: $(& $tally $unsigned 'reason' @('unsigned', 'self-signed', 'no-signature-event')))")
    }
    else {
        $lines.Add('bestanden zonder handtekening: 0')
    }
    $notes = @(Get-OptionalProperty -InputObject $document -Name 'notes' -Default @() | Where-Object { $null -ne $_ })
    if ($notes.Count -gt 0) {
        $lines.Add("opmerkingen van de tool: $($notes.Count) (de tekst staat in de werkmap van de run)")
    }
    return @($lines)
}

# Roept de tool van de eigenaar van applicatiecontrole aan als hij er is. Een ontbrekende of falende tool is een melding, geen fout. De tool draait op de RUNNER (PowerShell 7) en
# leest het bewijs dat al in de werkmap staat (Receive-VmEvidence haalde het in stukken met controlesom van de VM): er is dus geen transport dat kan afkappen. Geeft OutputFile
# een pad, dan wordt de uitvoer van de tool daar bewaard (UTF-8 zonder BOM) en teruggelezen: lengte en SHA-256 moeten kloppen. De lijst blijft in de werkmap van de run en wordt
# niet gepubliceerd; de samenvatting toont alleen aantallen (ConvertTo-SignerSummaryLine) en dat de lijst is opgehaald.
function Invoke-SignerTool {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RepositoryRoot,

        [Parameter(Mandatory)]
        [string] $EventsFile,

        [string] $OutputFile = ''
    )

    $tool = Join-Path $RepositoryRoot 'image\tools\Get-AppControlAuditSigners.ps1'
    if (-not (Test-Path -LiteralPath $tool -PathType Leaf)) {
        return [pscustomobject]@{ Status = 'missing'; Lines = @('De tool image/tools/Get-AppControlAuditSigners.ps1 bestaat niet in deze versie van de repository. De lijst met kandidaat-ondertekenaars is daarom niet gemaakt; het bewijs staat wel in de werkmap van de run.'); File = ''; Length = 0; Sha256 = '' }
    }
    try {
        $command = Get-Command -Name $tool -CommandType ExternalScript -ErrorAction Stop
        $inputName = @('Path', 'XmlPath', 'EventXmlPath', 'EventsPath', 'InputPath', 'File', 'LiteralPath') |
            Where-Object { $command.Parameters.ContainsKey($_) } | Select-Object -First 1
        if (-not $inputName) {
            return [pscustomobject]@{ Status = 'unsupported'; Lines = @('De tool voor de ondertekenaars heeft geen invoerparameter die deze stap kent (Path, XmlPath, EventXmlPath, EventsPath, InputPath, File of LiteralPath). De lijst is niet gemaakt.'); File = ''; Length = 0; Sha256 = '' }
        }
        $arguments = @{ $inputName = $EventsFile }
        if ($command.Parameters.ContainsKey('Compress')) {
            $arguments['Compress'] = $true
        }
        $output = @(& $tool @arguments)
    }
    catch {
        return [pscustomobject]@{ Status = 'failed'; Lines = @("De tool voor de ondertekenaars is mislukt ($($_.Exception.GetType().Name)). De tekst van de fout wordt niet getoond: de tool leest de gebeurtenissen van de test-VM."); File = ''; Length = 0; Sha256 = '' }
    }
    $text = ($output | ForEach-Object { [string] $_ }) -join "`n"
    $lines = [System.Collections.Generic.List[string]]::new()
    $saved = ''
    $sha = ''
    if ($OutputFile) {
        try {
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $OutputFile) | Out-Null
            $bytes = [Text.UTF8Encoding]::new($false).GetBytes($text)
            [IO.File]::WriteAllBytes($OutputFile, $bytes)
            $sha = Get-BytesSha256Hex -Bytes $bytes
            $readBack = [IO.File]::ReadAllBytes($OutputFile)
            if ($readBack.Length -ne $bytes.Length -or (Get-BytesSha256Hex -Bytes $readBack) -ne $sha) {
                throw 'het bestand komt niet overeen met wat is geschreven'
            }
            $saved = $OutputFile
        }
        catch {
            $lines.Add("De uitvoer van de tool kon niet in de werkmap van de run worden bewaard ($(Get-ShortText -Text $_.Exception.Message -MaxLength 120)); de aantallen hieronder komen uit het geheugen.")
        }
    }
    $summary = @(ConvertTo-SignerSummaryLine -Json $text)
    if ($saved -and $summary[0] -notmatch '^De tool gaf geen document') {
        $lines.Add("De lijst met kandidaat-ondertekenaars is opgehaald ($($text.Length) tekens) en bewaard in de werkmap van de run (evidence\<vm>\signers.json, lengte en SHA-256 gecontroleerd); ze wordt niet gepubliceerd.")
    }
    foreach ($line in $summary) { $lines.Add($line) }
    return [pscustomobject]@{ Status = 'ok'; Lines = @($lines); File = $saved; Length = $text.Length; Sha256 = $sha }
}

# --- Controle van het image op de test-VM (bouwaccounts, extensies, resten van het vastleggen, de service cdrom, de XAML-pakketten van Windows en de schijfcontroller) ---

# De regels voor een Run Command op de test-VM, in een taal die ook onder Constrained Language Mode draait (de gehandhaafde ronde): alleen
# cmdlets, operatoren en net.exe, geen .NET-aanroepen. De test-VM krijgt van een beleid van het subscription ook extensies, maar die komen
# pas na het maken van de VM. Een map in C:\Packages\Plugins telt daarom alleen als hij ouder is dan het moment waarop de pipeline de VM
# uitrolde: die komt dan uit het image. De Run Command-extensie en de extensie voor de Entra-join zijn van ons. Het laatste punt: Prepare-Capture.ps1
# laat het profiel van het tijdelijke account van sysprep als losse map (rise-sysprep, ook met het achtervoegsel .COMPUTERNAAM) in het image
# achter; de eerste start van de examen-VM ruimt dat op. Na de eerste start mag er dus geen map rise-* meer onder Users staan. Het script meldt
# ook of de markering van de bouw-VM bestaat (<systeemschijf>\RISE\state\build-vm.marker, buildMarker): die hoort er niet te zijn.
# Het bouwaccount: het account waarmee Azure de bouw-VM inrichtte is het ingebouwde beheerdersaccount (RID 500) onder een andere naam en
# blijft in het image staan (zie New-BuildAccountRemovalStep). Azure zet bij elke nieuwe VM een beheerdersaccount met de naam van die VM;
# de test-VM heeft dus zijn eigen adminUsername (TestAdminName), anders dan dat van de bouw. Het script meldt elk account, elk lid van de
# groep Administrators en elke map onder Users waarvan de naam met de naam van het bouwaccount begint (risebuilder*), met per account of
# het is ingeschakeld, en het RID van het account van de test-VM (500 is het ingebouwde account, door Azure hernoemd). Zijn beide namen
# gelijk, dan bewijst de controle niets en weigert deze functie.
# De XAML-pakketten van Windows (MicrosoftWindows.Client.CBS, Microsoft.UI.Xaml.CBS en MicrosoftWindows.Client.Core; zie image/build/README.md, 'De XAML-pakketten
# na sysprep'): het script meldt de build en de revisie van Windows (xaml.build en xaml.revision) en per pakket wat Get-AppxPackage -AllUsers -Name <pakket> geeft (per pakket gevraagd,
# zodat een mislukking een pakket treft en niet alle drie): het aantal gevonden versies, de Status, of het pakket gedeeltelijk is gestaged en hoeveel gebruikers het hebben
# geinstalleerd of gestaged (alleen tellingen, geen SID's). Een pakket waarvoor de opdracht faalt, heeft geen found maar wel error (de afgekapte tekst van de fout). Aanvullend meldt
# het of er een map <pakket>_* in C:\Windows\SystemApps staat en hoeveel sleutels <pakket>_* er onder AppxAllUserStore\Applications en \InboxApplications staan. De JSON gaat met
# -Depth 6 de deur uit: Windows PowerShell 5.1 kapt ConvertTo-Json standaard af op diepte 2, en dan is elk pakket (resultaat, xaml, packages, pakket) de tekst
# System.Collections.Hashtable. Zo kwam in de test van 24 december 2026 (run 51608006326) drie keer 'Get-AppxPackage -AllUsers gaf een onbruikbaar antwoord'. Dit zijn gegevens van
# een VM zonder aanmelding: wat een gezond image dan toont, is niet vastgesteld.
function New-TestVmHygieneLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $BuildAdminName,

        [Parameter(Mandatory)]
        [string[]] $AllowedUser,

        [Parameter(Mandatory)]
        [datetime] $DeployedUtc,

        [string] $TestAdminName = $script:TestVmAdminUsername
    )

    Assert-TestVmAdminDiffersFromBuildAdmin -BuildAdminName $BuildAdminName -TestAdminName $TestAdminName
    $allowed = (@($AllowedUser | ForEach-Object { ConvertTo-PowerShellLiteral -Text $_ }) -join ',')
    $deployed = $DeployedUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
    return @(
        '$ErrorActionPreference = ''Continue''',
        "`$buildAdmin = $(ConvertTo-PowerShellLiteral -Text $BuildAdminName)",
        "`$testAdmin = $(ConvertTo-PowerShellLiteral -Text $TestAdminName)",
        "`$allowed = @($allowed)",
        "`$deployed = Get-Date -Date '$deployed'",
        '$users = @(Get-LocalUser -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })',
        '$members = @()',
        '$inList = $false',
        'foreach ($line in @(& net.exe localgroup Administrators)) {',
        '    $text = ([string] $line).Trim()',
        '    if ($text -match ''^-{5,}$'') { $inList = $true; continue }',
        '    if (-not $inList) { continue }',
        '    if ($text -eq '''') { continue }',
        '    if ($text -match ''\.$'') { break }',
        '    $members += $text',
        '}',
        '$localMembers = @($members | Where-Object { $_ -notmatch ''\\'' })',
        '$extraUsers = @($users | Where-Object { $allowed -notcontains $_ })',
        '$extraAdmins = @($localMembers | Where-Object { $allowed -notcontains $_ })',
        '$buildAccounts = @(Get-LocalUser -ErrorAction SilentlyContinue | Where-Object { $_.Name -like ($buildAdmin + ''*'') } | ForEach-Object { @{ name = $_.Name; enabled = ($_.Enabled -eq $true) } })',
        '$buildMembers = @($localMembers | Where-Object { $_ -like ($buildAdmin + ''*'') })',
        '$buildFolders = $null',
        'try { $buildFolders = @(Get-ChildItem -LiteralPath ($env:SystemDrive + ''\Users'') -Directory -Force -ErrorAction Stop | Where-Object { $_.Name -like ($buildAdmin + ''*'') } | ForEach-Object { $_.Name }) } catch { $buildFolders = $null }',
        '$adminRid = $null',
        'try { $adminUser = Get-LocalUser -Name $testAdmin -ErrorAction Stop; if ($adminUser.SID.Value -match ''-([0-9]+)$'') { $adminRid = $Matches[1] } } catch { $adminRid = $null }',
        '$folders = @(Get-ChildItem -LiteralPath ''C:\Packages\Plugins'' -Directory -ErrorAction SilentlyContinue | Where-Object { $_.CreationTime -lt $deployed } | ForEach-Object { $_.Name } | Where-Object { $_ -notmatch ''RunCommand|AADLoginForWindows'' })',
        '$cdrom = $null',
        'try { $cdrom = (Get-ItemProperty -LiteralPath ''HKLM:\SYSTEM\CurrentControlSet\Services\cdrom'' -ErrorAction Stop).Start } catch { $cdrom = $null }',
        '$riseFolders = $null',
        'try { $riseFolders = @(Get-ChildItem -LiteralPath ($env:SystemDrive + ''\Users'') -Directory -Force -ErrorAction Stop | Where-Object { $_.Name -like ''rise-*'' } | ForEach-Object { $_.Name }) } catch { $riseFolders = $null }',
        '$buildMarker = $null',
        'try { $buildMarker = Test-Path -LiteralPath ($env:SystemDrive + ''\RISE\state\build-vm.marker'') -ErrorAction Stop } catch { $buildMarker = $null }',
        '$buildListed = (($buildAccounts.Count -gt 0) -or ($buildMembers.Count -gt 0) -or (($null -ne $buildFolders) -and ($buildFolders.Count -gt 0)))',
        '$xamlBuild = $null',
        '$xamlRevision = $null',
        'try { $nt = Get-ItemProperty -LiteralPath ''HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'' -ErrorAction Stop; $xamlBuild = [string] $nt.CurrentBuildNumber; $xamlRevision = [int] $nt.UBR } catch { $xamlBuild = $null; $xamlRevision = $null }',
        '$xamlNames = @(''MicrosoftWindows.Client.CBS'', ''Microsoft.UI.Xaml.CBS'', ''MicrosoftWindows.Client.Core'')',
        '$xamlPackages = @{}',
        'foreach ($xamlName in $xamlNames) {',
        '    $xamlFound = $null',
        '    $xamlError = $null',
        '    try { $xamlFound = @(Get-AppxPackage -AllUsers -Name $xamlName -ErrorAction Stop) } catch { $xamlFound = $null; $xamlError = ([string] $_.Exception.Message) -replace ''[^\x20-\x7E]'', ''?''; if ($xamlError.Length -gt 80) { $xamlError = $xamlError.Substring(0, 80) } }',
        '    $xamlFolder = $null',
        '    try { $xamlFolder = @(Get-ChildItem -LiteralPath ($env:SystemRoot + ''\SystemApps'') -Directory -Force -ErrorAction Stop | Where-Object { $_.Name -like ($xamlName + ''_*'') }).Count } catch { $xamlFolder = $null }',
        '    $xamlStore = $null',
        '    try { $xamlStore = @(Get-ChildItem -LiteralPath ''HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Appx\AppxAllUserStore\Applications'' -ErrorAction Stop | Where-Object { $_.PSChildName -like ($xamlName + ''_*'') }).Count } catch { $xamlStore = $null }',
        '    $xamlInbox = $null',
        '    try { $xamlInbox = @(Get-ChildItem -LiteralPath ''HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Appx\AppxAllUserStore\InboxApplications'' -ErrorAction Stop | Where-Object { $_.PSChildName -like ($xamlName + ''_*'') }).Count } catch { $xamlInbox = $null }',
        '    $xamlEntry = @{ folder = $xamlFolder; store = $xamlStore; inbox = $xamlInbox; error = $xamlError }',
        '    if ($null -ne $xamlFound) {',
        '        $xamlInstalled = 0; $xamlStaged = 0; $xamlOther = 0',
        '        foreach ($xamlItem in $xamlFound) { foreach ($xamlUser in @($xamlItem.PackageUserInformation)) { $xamlState = [string] $xamlUser.InstallState; if ($xamlState -eq ''Installed'') { $xamlInstalled++ } elseif ($xamlState -eq ''Staged'') { $xamlStaged++ } else { $xamlOther++ } } }',
        '        $xamlStatus = $null; $xamlPartial = $null',
        '        if ($xamlFound.Count -gt 0) { $xamlStatus = [string] $xamlFound[0].Status; $xamlPartial = ($xamlFound[0].IsPartiallyStaged -eq $true) }',
        '        $xamlEntry.found = $xamlFound.Count; $xamlEntry.status = $xamlStatus; $xamlEntry.partial = $xamlPartial; $xamlEntry.installed = $xamlInstalled; $xamlEntry.staged = $xamlStaged; $xamlEntry.other = $xamlOther',
        '    }',
        '    $xamlPackages[$xamlName] = $xamlEntry',
        '}',
        '$xaml = @{ build = $xamlBuild; revision = $xamlRevision; packages = $xamlPackages }',
        # De schijfcontroller zoals de gast hem ziet: het BusType van de schijf met de systeemvolume (NVMe op een NVMe-VM), de staat van de service stornvme en de wachttijd van de NVMe-driver (alleen gemeld).
        '$diskBus = $null',
        '$diskName = $null',
        'try { $osLetter = ([string] $env:SystemDrive).Substring(0, 1); $osPartition = Get-Partition -DriveLetter $osLetter -ErrorAction Stop; $osDisk = Get-Disk -Number $osPartition.DiskNumber -ErrorAction Stop; $diskBus = [string] $osDisk.BusType; $diskName = ([string] $osDisk.FriendlyName) -replace ''[^\x20-\x7E]'', ''?''; if ($diskName.Length -gt 40) { $diskName = $diskName.Substring(0, 40) } } catch { $diskBus = $null; $diskName = $null }',
        '$nvmeDriver = $null',
        'try { $nvmeText = (@(& sc.exe query stornvme 2>&1) | ForEach-Object { [string] $_ }) -join '' ''; if ($nvmeText -match ''STATE\s*:\s*\d+\s+([A-Z_]+)'') { $nvmeDriver = $Matches[1] } elseif ($nvmeText -match ''1060'') { $nvmeDriver = ''ontbreekt'' } } catch { $nvmeDriver = $null }',
        '$ioTimeout = $null',
        'try { $ioTimeout = [int] (Get-ItemProperty -LiteralPath ''HKLM:\SYSTEM\CurrentControlSet\Services\stornvme\Parameters'' -Name IoTimeoutValue -ErrorAction Stop).IoTimeoutValue } catch { $ioTimeout = $null }',
        '$disk = @{ bus = $diskBus; name = $diskName; driver = $nvmeDriver; ioTimeout = $ioTimeout }',
        '$result = @{ computerName = $env:COMPUTERNAME; buildAdminListed = $buildListed; buildAccounts = $buildAccounts; buildMembers = $buildMembers; buildFolders = $buildFolders; adminRid = $adminRid; users = $extraUsers; admins = $extraAdmins; folders = $folders; cdrom = $cdrom; riseFolders = $riseFolders; buildMarker = $buildMarker; xaml = $xaml; disk = $disk }',
        # Windows PowerShell 5.1 kapt ConvertTo-Json standaard af op diepte 2: een pakket (result, xaml, packages, pakket) is dan de tekst System.Collections.Hashtable.
        'Write-Output (''RISE-HYGIENE '' + (ConvertTo-Json -InputObject $result -Compress -Depth 6))')
}

# Het laatste punt van de controle van het image: geen resten van het vastleggen. Drie soorten metingen, elk twee keer: de lijst met mappen
# rise-* onder Users (uit het script op de VM) en de check captureLeftoverProfile van de probe, en de markering C:\RISE\state\build-vm.marker
# (uit het script op de VM: bestaat het bestand?) en de check buildMarkerAbsent van de probe. De markering schrijft de fase Mark van
# Prepare-Capture.ps1 op de bouw-VM, zodat de taak RISE First Boot bij de herstart voor het vastleggen niets doet; de fase Capture haalt haar
# weg voor sysprep. Blijft ze in het image, dan doet de examen-VM nooit een eerste start: dat is een afwijking, met de naam van het bestand.
# De probe is de laatste meting, na de eerste start en de herstart. Wijkt een van de metingen af, dan is het een afwijking. Is er geen
# afwijking maar is een meting niet gedaan, dan is het punt niet gemeten: de probe meldt de check dan niet, of het script kon de map Users of
# het bestand niet lezen.
function Get-CaptureLeftoverPoint {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [AllowNull()]
        [object] $RiseFolders,

        [Parameter(Mandatory)]
        [bool] $FoldersRead,

        [AllowNull()]
        [object] $Probe,

        # Of de markering van de bouw-VM op de test-VM bestaat (uit het script op de VM): $true, $false, of $null als dat niet te lezen was.
        [AllowNull()]
        [object] $MarkerPresent = $null
    )

    $folders = @($RiseFolders | Where-Object { $null -ne $_ })
    $probeValue = $null
    $markerProbeValue = $null
    if ($null -ne $Probe) {
        $checks = Get-OptionalProperty -InputObject $Probe -Name 'checks'
        if ($null -ne $checks) {
            $probeValue = Get-OptionalProperty -InputObject $checks -Name 'captureLeftoverProfile'
            $markerProbeValue = Get-OptionalProperty -InputObject $checks -Name 'buildMarkerAbsent'
        }
    }
    $bad = [System.Collections.Generic.List[string]]::new()
    $unknown = [System.Collections.Generic.List[string]]::new()
    if (-not $FoldersRead) {
        $unknown.Add('de mappen onder Users zijn niet gelezen')
    }
    elseif ($folders.Count -gt 0) {
        $bad.Add("map(pen) rise-* onder Users: $(@($folders | ForEach-Object { Get-SafeName -Value ([string] $_) }) -join ', ')")
    }
    if ($probeValue -isnot [bool]) {
        $unknown.Add('de probe meldt de check captureLeftoverProfile niet')
    }
    elseif (-not $probeValue) {
        $bad.Add('de probe meldt capture-leftover-profile (de check captureLeftoverProfile is onwaar)')
    }
    if ($MarkerPresent -isnot [bool]) {
        $unknown.Add('het bestand build-vm.marker is niet gelezen')
    }
    elseif ($MarkerPresent) {
        $bad.Add('de markering build-vm.marker van de bouw-VM (C:\RISE\state\build-vm.marker) staat in het image: de eerste start van de examen-VM doet dan niets')
    }
    if ($markerProbeValue -isnot [bool]) {
        $unknown.Add('de probe meldt de check buildMarkerAbsent niet')
    }
    elseif (-not $markerProbeValue) {
        $bad.Add('de probe meldt build-marker-present (de check buildMarkerAbsent is onwaar)')
    }
    if ($bad.Count -gt 0) {
        return [pscustomobject]@{ Name = $Name; State = 'afwijking'; Detail = ($bad -join '; ') }
    }
    if ($unknown.Count -gt 0) {
        return [pscustomobject]@{ Name = $Name; State = 'niet gemeten'; Detail = ($unknown -join '; ') }
    }
    return [pscustomobject]@{ Name = $Name; State = 'ok'; Detail = 'geen map rise-* onder Users, geen bestand build-vm.marker en de probe-checks captureLeftoverProfile en buildMarkerAbsent zijn waar' }
}

# Het zevende punt van de controle van het image: de XAML-pakketten van Windows 11 (MicrosoftWindows.Client.CBS, Microsoft.UI.Xaml.CBS en MicrosoftWindows.Client.Core; zie
# image/build/README.md, 'De XAML-pakketten na sysprep'). Wat dit punt WEL bewijst: dat de Windows-update die de vertraagde registratie van die pakketten herstelt (KB5072911;
# de probe-check xamlFixPresent, vanaf revisie 8973 voor build 26100 en 26200) in het image zit, en wat Get-AppxPackage -AllUsers van de drie pakketten zegt (de Status, of ze
# gedeeltelijk zijn gestaged en voor hoeveel gebruikers ze zijn geinstalleerd of gestaged), zodat de eerste test-VM laat zien hoe een gezond image eruitziet. Wat het NIET bewijst:
# dat de pakketten voor een nieuwe gebruiker worden geregistreerd, dat sysprep ze goed heeft achtergelaten en dat een aanmelding werkt (explorer, het Startmenu, Instellingen):
# dat toont alleen een echte aanmelding, en die is niet geautomatiseerd. Een afwijking is alleen de update die ontbreekt (de probe): dat is de enige regel met een gedocumenteerde
# grens. Niet gemeten (een waarschuwing, geen mislukte test): een lezing die faalt, een pakket dat Get-AppxPackage -AllUsers niet vindt, een pakket met een Status anders dan Ok en
# een pakket dat gedeeltelijk is gestaged. Wat een gezond image voor een VM zonder aanmelding van deze pakketten toont, is niet vastgesteld, en een weigering op een aanname zou
# elk image kunnen blokkeren. Is de gezonde stand bekend, dan kan een Status anders dan Ok een afwijking worden. Voor 'in orde' zijn beide metingen nodig (de probe en het script op de VM).
function Get-XamlPackagesPoint {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        # Het veld xaml uit het antwoord van het script op de VM, of $null als het er niet is.
        [AllowNull()]
        [object] $Xaml = $null,

        # De laatste meting van de probe, voor de check xamlFixPresent.
        [AllowNull()]
        [object] $Probe = $null
    )

    $probeValue = $null
    if ($null -ne $Probe) {
        $checks = Get-OptionalProperty -InputObject $Probe -Name 'checks'
        if ($null -ne $checks) {
            $probeValue = Get-OptionalProperty -InputObject $checks -Name 'xamlFixPresent'
        }
    }
    $windowsText = ''
    $packages = $null
    if ($null -ne $Xaml) {
        $build = [string] (Get-OptionalProperty -InputObject $Xaml -Name 'build' -Default '')
        $revision = [string] (Get-OptionalProperty -InputObject $Xaml -Name 'revision' -Default '')
        if ($build -match '^[0-9]{4,6}$' -and $revision -match '^[0-9]{1,8}$') {
            $windowsText = "Windows $build.$revision"
        }
        $packages = Get-OptionalProperty -InputObject $Xaml -Name 'packages'
    }
    $bad = [System.Collections.Generic.List[string]]::new()
    $unknown = [System.Collections.Generic.List[string]]::new()
    $facts = [System.Collections.Generic.List[string]]::new()
    if ($probeValue -isnot [bool]) {
        $unknown.Add('de probe meldt de check xamlFixPresent niet')
    }
    elseif (-not $probeValue) {
        $of = if ($windowsText) { "; $windowsText" } else { '' }
        $bad.Add("de probe meldt xaml-fix-missing (de check xamlFixPresent is onwaar$of): de update van eind juli 2026 die de vertraagde registratie van de XAML-pakketten herstelt (KB5072911) zit niet in dit image")
    }
    elseif ($windowsText) {
        $facts.Add("$windowsText bevat die update")
    }
    $short = @{ 'MicrosoftWindows.Client.CBS' = 'Client.CBS'; 'Microsoft.UI.Xaml.CBS' = 'UI.Xaml.CBS'; 'MicrosoftWindows.Client.Core' = 'Client.Core' }
    if ($null -eq $packages) {
        $unknown.Add('de XAML-pakketten zijn niet gelezen (het script op de VM gaf geen gegevens)')
    }
    else {
        foreach ($package in 'MicrosoftWindows.Client.CBS', 'Microsoft.UI.Xaml.CBS', 'MicrosoftWindows.Client.Core') {
            $entry = Get-OptionalProperty -InputObject $packages -Name $package
            if ($null -eq $entry) {
                $unknown.Add("Get-AppxPackage -AllUsers gaf geen antwoord voor $package")
                continue
            }
            # Wat de map in C:\Windows\SystemApps en het register van AppxAllUserStore zeggen: aanvullend, voor als Get-AppxPackage geen bruikbaar antwoord geeft.
            $evidence = Get-XamlEvidenceText -Entry $entry
            $evidenceFact = $(if ($evidence) { "$($short[$package]): $evidence" } else { '' })
            $found = 0
            if (-not [int]::TryParse([string] (Get-OptionalProperty -InputObject $entry -Name 'found' -Default ''), [ref] $found) -or $found -lt 0) {
                $unknown.Add("Get-AppxPackage -AllUsers gaf geen bruikbaar antwoord voor $package ($(Get-XamlRawText -Entry $entry))")
                if ($evidenceFact) { $facts.Add($evidenceFact) }
                continue
            }
            if ($found -eq 0) {
                $unknown.Add("$package is niet gevonden door Get-AppxPackage -AllUsers (wat een gezond image voor een VM zonder aanmelding toont, is niet vastgesteld)")
                if ($evidenceFact) { $facts.Add($evidenceFact) }
                continue
            }
            $installed = 0
            $staged = 0
            [void] [int]::TryParse([string] (Get-OptionalProperty -InputObject $entry -Name 'installed' -Default ''), [ref] $installed)
            [void] [int]::TryParse([string] (Get-OptionalProperty -InputObject $entry -Name 'staged' -Default ''), [ref] $staged)
            $status = Get-SafeName -Value ([string] (Get-OptionalProperty -InputObject $entry -Name 'status' -Default '')) -MaxLength 24
            if ($status -cne 'Ok') {
                $unknown.Add("$package heeft de Status $(if ($status) { $status } else { '(leeg)' }) en niet Ok (de gezonde stand van een VM zonder aanmelding is niet vastgesteld)")
            }
            elseif ((Get-OptionalProperty -InputObject $entry -Name 'partial') -eq $true) {
                $unknown.Add("$package is gedeeltelijk gestaged")
            }
            $facts.Add("$($short[$package]): $found versie(s), Status $(if ($status) { $status } else { '(leeg)' }), $installed gebruiker(s) geinstalleerd en $staged gestaged$(if ($evidence) { '; ' + $evidence } else { '' })")
        }
    }
    if ($bad.Count -gt 0) {
        return [pscustomobject]@{ Name = $Name; State = 'afwijking'; Detail = ($bad -join '; ') }
    }
    if ($unknown.Count -gt 0) {
        $known = if ($facts.Count -gt 0) { " (wel gemeten: $($facts -join '; '))" } else { '' }
        return [pscustomobject]@{ Name = $Name; State = 'niet gemeten'; Detail = "$($unknown -join '; ')$known" }
    }
    return [pscustomobject]@{ Name = $Name; State = 'ok'; Detail = "$($facts -join '; '); dit bewijst niet dat de pakketten voor een nieuwe gebruiker worden geregistreerd en niet dat een aanmelding werkt" }
}

# De aanvullende gegevens van een pakket uit het script op de VM: of er een map <pakket>_* in C:\Windows\SystemApps staat (het pakket is dan op schijf gezet) en hoeveel sleutels
# <pakket>_* er onder Applications en InboxApplications van HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Appx\AppxAllUserStore staan. Leeg als het script ze niet gaf. Wat een
# gezond image daar toont, is niet vastgesteld: op een Windows 11-werkplek (26300) stonden de drie pakketten wel in SystemApps en niet in die twee sleutels.
function Get-XamlEvidenceText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Entry
    )

    $parts = [System.Collections.Generic.List[string]]::new()
    $folder = 0
    if ([int]::TryParse([string] (Get-OptionalProperty -InputObject $Entry -Name 'folder' -Default ''), [ref] $folder) -and $folder -ge 0) {
        $parts.Add("map in SystemApps: $(if ($folder -gt 0) { 'ja' } else { 'nee' })")
    }
    $store = 0
    $inbox = 0
    if ([int]::TryParse([string] (Get-OptionalProperty -InputObject $Entry -Name 'store' -Default ''), [ref] $store) -and $store -ge 0 -and
        [int]::TryParse([string] (Get-OptionalProperty -InputObject $Entry -Name 'inbox' -Default ''), [ref] $inbox) -and $inbox -ge 0) {
        $parts.Add("AppxAllUserStore: $store sleutel(s) onder Applications en $inbox onder InboxApplications")
    }
    return ($parts -join '; ')
}

# Een korte, gemaskeerde ruwe tekst van een antwoord dat niet bruikbaar is: de fout die de opdracht gaf, of de waarde zelf (bijvoorbeeld de tekst System.Collections.Hashtable als
# Windows PowerShell 5.1 het antwoord te diep afkapte).
function Get-XamlRawText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Entry
    )

    if ($null -eq $Entry) { return 'geen waarde' }
    if ($Entry -is [string]) { return "ruw: $(ConvertTo-DiagnoseLine -Text $Entry -MaxLength 100)" }
    $errorText = [string] (Get-OptionalProperty -InputObject $Entry -Name 'error' -Default '')
    if ($errorText) { return "de opdracht gaf een fout: $(ConvertTo-DiagnoseLine -Text $errorText -MaxLength 100)" }
    $json = ''
    try { $json = [string] ($Entry | ConvertTo-Json -Compress -Depth 3) } catch { $json = '' }
    return "ruw: $(ConvertTo-DiagnoseLine -Text $json -MaxLength 100)"
}

# Leest de regel RISE-HYGIENE {json} uit de uitvoer van het script en geeft per punt ok, afwijking of niet gemeten. Een punt dat het
# script niet kon lezen (geen waarde in het antwoord) is niet gemeten, geen afwijking. Het laatste punt gebruikt ook de laatste meting van
# de probe (Probe), zie Get-CaptureLeftoverPoint.
function Get-TestVmHygienePoint {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Output,

        [Parameter(Mandatory)]
        [string] $ExpectedComputerName,

        [Parameter(Mandatory)]
        [string] $BuildComputerName,

        [AllowNull()]
        [object] $Probe = $null
    )

    $report = $null
    foreach ($line in ([string] $Output -split "\r?\n")) {
        $match = [regex]::Match($line.Trim(), '^RISE-HYGIENE (?<json>\{.*\})$')
        if ($match.Success) {
            try { $report = $match.Groups['json'].Value | ConvertFrom-Json -ErrorAction Stop } catch { $report = $null }
        }
    }
    $names = @('Computernaam is nieuw', 'Bouwaccount staat niet in het image', 'Geen overige lokale gebruikers of beheerders (ook het tijdelijke sysprep-account)',
        'Geen map van een beleidsextensie in C:\Packages\Plugins (ouder dan de uitrol van de VM)', 'Start van de service cdrom is 1',
        'Geen resten van het vastleggen (geen map rise-* onder Users, geen markering build-vm.marker, probe-checks captureLeftoverProfile en buildMarkerAbsent waar)',
        'XAML-pakketten van Windows (de update voor de late registratie zit erin; de drie pakketten zijn gemeld; geen bewijs voor een aanmelding)')
    $points = [System.Collections.Generic.List[object]]::new()
    if ($null -eq $report) {
        foreach ($name in $names[0..4]) {
            $points.Add([pscustomobject]@{ Name = $name; State = 'niet gemeten'; Detail = 'het script op de VM gaf geen geldige regel RISE-HYGIENE' })
        }
        $points.Add((Get-CaptureLeftoverPoint -Name $names[5] -RiseFolders $null -FoldersRead $false -Probe $Probe))
        $points.Add((Get-XamlPackagesPoint -Name $names[6] -Xaml $null -Probe $Probe))
        return @($points)
    }
    $computer = Get-OptionalProperty -InputObject $report -Name 'computerName'
    if ([string]::IsNullOrEmpty([string] $computer)) {
        $points.Add([pscustomobject]@{ Name = $names[0]; State = 'niet gemeten'; Detail = 'de computernaam is niet gelezen' })
    }
    elseif (([string] $computer) -ieq $ExpectedComputerName -and ([string] $computer) -ine $BuildComputerName) {
        $points.Add([pscustomobject]@{ Name = $names[0]; State = 'ok'; Detail = "de VM heet $(Get-SafeName -Value ([string] $computer)), zoals bij de uitrol gevraagd en niet als de bouw-VM" })
    }
    else {
        $points.Add([pscustomobject]@{ Name = $names[0]; State = 'afwijking'; Detail = "de VM heet $(Get-SafeName -Value ([string] $computer)); verwacht $ExpectedComputerName en niet $BuildComputerName" })
    }
    $listed = Get-OptionalProperty -InputObject $report -Name 'buildAdminListed'
    # Wat van het bouwaccount (risebuilder*) op de test-VM staat: accounts met hun staat (ingeschakeld of niet), leden van Administrators en
    # mappen onder Users. Het RID van het account van de test-VM is alleen informatie: 500 is het ingebouwde beheerdersaccount, door Azure hernoemd.
    $buildName = $script:BuildAdminUsername
    $buildAccounts = @(Get-OptionalProperty -InputObject $report -Name 'buildAccounts' | Where-Object { $null -ne $_ })
    $buildMembers = @(Get-OptionalProperty -InputObject $report -Name 'buildMembers' | Where-Object { $null -ne $_ })
    $buildFolderProperty = $report.PSObject.Properties['buildFolders']
    $buildFoldersRead = ($null -ne $buildFolderProperty) -and ($null -ne $buildFolderProperty.Value)
    $buildFolders = if ($buildFoldersRead) { @($buildFolderProperty.Value | Where-Object { $null -ne $_ }) } else { @() }
    $remaining = [System.Collections.Generic.List[string]]::new()
    foreach ($account in $buildAccounts) {
        $accountName = Get-SafeName -Value ([string] (Get-OptionalProperty -InputObject $account -Name 'name' -Default '?'))
        $enabled = Get-OptionalProperty -InputObject $account -Name 'enabled'
        $enabledText = if ($enabled -eq $true) { 'ingeschakeld' } elseif ($enabled -eq $false) { 'uitgeschakeld' } else { 'niet gelezen of hij is ingeschakeld' }
        $remaining.Add("account $accountName ($enabledText)")
    }
    foreach ($member in $buildMembers) { $remaining.Add("lid van de groep Administrators: $(Get-SafeName -Value ([string] $member))") }
    foreach ($folder in $buildFolders) { $remaining.Add("map $(Get-SafeName -Value ([string] $folder)) onder Users") }
    $ridValue = Get-OptionalProperty -InputObject $report -Name 'adminRid'
    $ridInfo = ''
    if ($null -ne $ridValue -and "$ridValue" -match '^[0-9]+$') {
        $testAdmin = Get-SafeName -Value $script:TestVmAdminUsername
        $ridInfo = if ("$ridValue" -eq '500') {
            "het account van de test-VM ($testAdmin) heeft RID 500: het is het ingebouwde beheerdersaccount van het image, door Azure hernoemd"
        }
        else {
            "het account van de test-VM ($testAdmin) heeft RID $ridValue en is dus niet het ingebouwde beheerdersaccount"
        }
    }
    if ($null -eq $listed) {
        $points.Add([pscustomobject]@{ Name = $names[1]; State = 'niet gemeten'; Detail = 'de lijst met lokale gebruikers is niet gelezen' })
    }
    elseif ($listed -eq $true -or $remaining.Count -gt 0) {
        $what = if ($remaining.Count -gt 0) { "na de eerste start staat er nog van het bouwaccount ($buildName*): $($remaining -join ', ')" } else { 'het beheerdersaccount van de bouw staat in de lokale gebruikers of in de groep Administrators' }
        $points.Add([pscustomobject]@{ Name = $names[1]; State = 'afwijking'; Detail = $(if ($ridInfo) { "$what; $ridInfo" } else { $what }) })
    }
    elseif (-not $buildFoldersRead) {
        $points.Add([pscustomobject]@{ Name = $names[1]; State = 'niet gemeten'; Detail = "geen account en geen lid van Administrators met de naam van het bouwaccount ($buildName*), maar de mappen onder Users zijn niet gelezen: een profiel met die naam is niet uitgesloten" })
    }
    else {
        $good = "geen account, geen lid van de groep Administrators en geen map onder Users met de naam van het bouwaccount ($buildName*)"
        $points.Add([pscustomobject]@{ Name = $names[1]; State = 'ok'; Detail = $(if ($ridInfo) { "$good; $ridInfo" } else { $good }) })
    }
    $usersValue = Get-OptionalProperty -InputObject $report -Name 'users'
    $adminsValue = Get-OptionalProperty -InputObject $report -Name 'admins'
    $users = @($usersValue | Where-Object { $null -ne $_ })
    $admins = @($adminsValue | Where-Object { $null -ne $_ })
    if (-not $report.PSObject.Properties['users'] -or -not $report.PSObject.Properties['admins']) {
        $points.Add([pscustomobject]@{ Name = $names[2]; State = 'niet gemeten'; Detail = 'de lokale gebruikers of de groep Administrators zijn niet gelezen' })
    }
    elseif ($users.Count -gt 0 -or $admins.Count -gt 0) {
        $shown = @(@($users | ForEach-Object { "gebruiker $(Get-SafeName -Value ([string] $_))" }) + @($admins | ForEach-Object { "beheerder $(Get-SafeName -Value ([string] $_))" }))
        $points.Add([pscustomobject]@{ Name = $names[2]; State = 'afwijking'; Detail = "onverwacht: $($shown -join ', '). Staat de naam in postBuild.allowedLocalUsers, dan telt hij niet mee" })
    }
    else {
        $points.Add([pscustomobject]@{ Name = $names[2]; State = 'ok'; Detail = 'alleen ingebouwde accounts, het beheerdersaccount van de test-VM en wat de configuratie toestaat' })
    }
    $foldersValue = Get-OptionalProperty -InputObject $report -Name 'folders'
    $folders = @($foldersValue | Where-Object { $null -ne $_ })
    if (-not $report.PSObject.Properties['folders']) {
        $points.Add([pscustomobject]@{ Name = $names[3]; State = 'niet gemeten'; Detail = 'de map C:\Packages\Plugins is niet gelezen' })
    }
    elseif ($folders.Count -gt 0) {
        $points.Add([pscustomobject]@{ Name = $names[3]; State = 'afwijking'; Detail = "map(pen) uit het image: $(@($folders | ForEach-Object { Get-SafeName -Value ([string] $_) }) -join ', ')" })
    }
    else {
        $points.Add([pscustomobject]@{ Name = $names[3]; State = 'ok'; Detail = 'geen map van een beleidsextensie die ouder is dan de uitrol van de VM (de Run Command-extensie en de Entra-join mogen)' })
    }
    $cdrom = Get-OptionalProperty -InputObject $report -Name 'cdrom'
    if ($null -eq $cdrom) {
        $points.Add([pscustomobject]@{ Name = $names[4]; State = 'niet gemeten'; Detail = 'de waarde Start van de service cdrom is niet gelezen' })
    }
    elseif ("$cdrom" -eq '1') {
        $points.Add([pscustomobject]@{ Name = $names[4]; State = 'ok'; Detail = 'Start is 1' })
    }
    else {
        $points.Add([pscustomobject]@{ Name = $names[4]; State = 'afwijking'; Detail = "Start is $(Get-SafeName -Value ([string] $cdrom) -MaxLength 12), verwacht 1" })
    }
    $riseProperty = $report.PSObject.Properties['riseFolders']
    $foldersRead = ($null -ne $riseProperty) -and ($null -ne $riseProperty.Value)
    $markerProperty = $report.PSObject.Properties['buildMarker']
    $markerPresent = if (($null -ne $markerProperty) -and ($markerProperty.Value -is [bool])) { [bool] $markerProperty.Value } else { $null }
    $points.Add((Get-CaptureLeftoverPoint -Name $names[5] -RiseFolders $(if ($foldersRead) { $riseProperty.Value } else { $null }) -FoldersRead $foldersRead -Probe $Probe -MarkerPresent $markerPresent))
    $xamlProperty = $report.PSObject.Properties['xaml']
    $points.Add((Get-XamlPackagesPoint -Name $names[6] -Xaml $(if ($null -ne $xamlProperty) { $xamlProperty.Value } else { $null }) -Probe $Probe))
    return @($points)
}

# Het achtste punt van de controle van het image: de schijfcontroller van de test-VM zoals de gast hem ziet (het veld disk van de regel RISE-HYGIENE: het BusType van de
# schijf met de systeemvolume, de staat van de service stornvme en de IoTimeoutValue van de NVMe-driver). Bij een test op NVMe (postBuild.diskController) is het BusType NVMe een
# voorwaarde: een ander BusType is een afwijking, en een BusType dat niet is gelezen is niet gemeten (de test op NVMe telt dan niet als geslaagd, zie Invoke-PostBuildTests.ps1). Bij SCSI wordt
# alleen vastgelegd wat de gast meldt. Het BusType is voor een SCSI-schijf van Azure niet vastgesteld (Windows meldt voor de Hyper-V-SCSI-schijven vermoedelijk SAS); het wordt daarom niet vergeleken met een
# verwachting. Dat een NVMe-VM BusType NVMe meldt, is [AFGELEID] uit Learn (NVMe-FAQ voor externe schijven: Get-PhysicalDisk ... BusType) en nog niet in een echte test gemeten.
function Get-DiskControllerPoint {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Output,

        [ValidateSet('SCSI', 'NVMe')]
        [string] $Expected = 'SCSI'
    )

    $name = 'Schijfcontroller van de test-VM (BusType van de systeemschijf in de gast en de driver stornvme; bij NVMe een voorwaarde, bij SCSI alleen vastgelegd)'
    $disk = $null
    foreach ($line in ([string] $Output -split "\r?\n")) {
        $match = [regex]::Match($line.Trim(), '^RISE-HYGIENE (?<json>\{.*\})$')
        if ($match.Success) {
            try { $disk = Get-OptionalProperty -InputObject ($match.Groups['json'].Value | ConvertFrom-Json -ErrorAction Stop) -Name 'disk' } catch { $disk = $null }
        }
    }
    # De waarden komen uit de gast: alleen gewone tekens gaan door.
    $show = { param([object] $Value, [string] $Pattern) $text = [string] $Value; if ($text -match $Pattern) { $text } else { '(niet getoond)' } }
    $bus = [string] (Get-OptionalProperty -InputObject $disk -Name 'bus' -Default '')
    $model = [string] (Get-OptionalProperty -InputObject $disk -Name 'name' -Default '')
    $driver = [string] (Get-OptionalProperty -InputObject $disk -Name 'driver' -Default '')
    $timeout = Get-OptionalProperty -InputObject $disk -Name 'ioTimeout'
    $modelText = if ($model) { " (Get-Disk: '$(& $show $model '^[A-Za-z0-9 ._()-]{1,40}$')')" } else { '' }
    $driverText = if ($driver) { & $show $driver '^[A-Za-z_]{1,20}$' } else { 'niet gelezen' }
    $timeoutText = if ($null -ne $timeout -and "$timeout" -match '^[0-9]{1,6}$') { "$timeout" } else { 'niet ingesteld of niet gelezen' }
    if ([string]::IsNullOrEmpty($bus)) {
        $why = 'het BusType van de systeemschijf is niet gelezen (Get-Partition en Get-Disk in de gast gaven niets)'
        $note = if ($Expected -ceq 'NVMe') { ': een test op NVMe bewijst niets zonder deze meting' } else { '' }
        return [pscustomobject]@{ Name = $name; State = 'niet gemeten'; Detail = "$why$note" }
    }
    $facts = "BusType van de systeemschijf in de gast: $(& $show $bus '^[A-Za-z0-9 ]{1,20}$')$modelText; service stornvme: $driverText; IoTimeoutValue van stornvme: $timeoutText"
    if ($Expected -cne 'NVMe') {
        return [pscustomobject]@{ Name = $name; State = 'ok'; Detail = "vastgelegd, geen voorwaarde bij SCSI: $facts" }
    }
    if ($bus -cne 'NVMe') {
        return [pscustomobject]@{ Name = $name; State = 'afwijking'; Detail = "$facts. De test vroeg NVMe (postBuild.diskController): de gast meldt een ander BusType, dus de VM startte niet op NVMe of de gast meldt het anders dan verwacht" }
    }
    if ($driver -and $driver -cne 'RUNNING') {
        return [pscustomobject]@{ Name = $name; State = 'afwijking'; Detail = "$facts. De systeemschijf is een NVMe-schijf, maar de service stornvme draait niet" }
    }
    return [pscustomobject]@{ Name = $name; State = 'ok'; Detail = "$facts. De VM startte op NVMe, zoals de test vroeg" }
}

# Draait de controle op de test-VM met één Run Command. Mislukt de Run Command, dan zijn alle punten niet gemeten (geen afwijking), op een
# afwijking in de probe na: die heeft de Run Command niet nodig.
function Get-TestVmHygiene {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Plan,

        [Parameter(Mandatory)]
        [object] $Settings,

        [Parameter(Mandatory)]
        [datetime] $DeployedUtc,

        # De laatste meting van de probe, voor de checks captureLeftoverProfile, buildMarkerAbsent en xamlFixPresent.
        [AllowNull()]
        [object] $Probe = $null
    )

    $allowed = @('Administrator', 'DefaultAccount', 'Guest', 'WDAGUtilityAccount', $script:TestVmAdminUsername) + @(Get-OptionalProperty -InputObject $Settings -Name 'AllowedLocalUsers' -Default @())
    $lines = @(New-TestVmHygieneLine -BuildAdminName $script:BuildAdminUsername -TestAdminName $script:TestVmAdminUsername -AllowedUser @($allowed | Select-Object -Unique) -DeployedUtc $DeployedUtc)
    $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
        -ScriptText (($lines -join "`n") + "`n") -Description 'controle van het image op de test-VM'
    $output = if ($run.Success) { $run.StdOut } else { '' }
    $points = @(Get-TestVmHygienePoint -Output $output -ExpectedComputerName $Plan.ComputerName -BuildComputerName $script:BuildComputerName -Probe $Probe)
    $points += Get-DiskControllerPoint -Output $output -Expected ([string] (Get-OptionalProperty -InputObject $Settings -Name 'DiskController' -Default 'SCSI'))
    if (-not $run.Success) {
        $points = @($points | ForEach-Object {
                if ($_.State -eq 'afwijking') { $_ } else { [pscustomobject]@{ Name = $_.Name; State = 'niet gemeten'; Detail = "de Run Command mislukte: $($run.Detail)" } }
            })
    }
    return [pscustomobject]@{ Run = [bool] $run.Success; Points = $points }
}

function Get-FirstBootStateLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
        -ScriptText (Get-RunCommandScriptText -Name 'Read-FirstBootState.ps1') -Description 'staat van de eerste start lezen'
    if (-not $run.Success) {
        return @("niet te lezen: $($run.Detail)")
    }
    # De regels komen uit de staat van de eerste start op de VM. Alleen een regel met gewone tekens gaat door; een andere is vrije tekst.
    return @($run.StdOut -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 12 | ForEach-Object {
            $line = (ConvertTo-SafeText -Text $_).Trim()
            if ($line.Length -le 160 -and $line -match "^[A-Za-z0-9 =_.:()'<>/-]+$") { $line } else { '(regel niet getoond)' }
        })
}

# --- De Entra-join ---

# De extensie AADLoginForWindows meldt provisioningState Succeeded ook als de join mislukte (gemeten in de rooktest van 24 december 2026: de
# extensie was klaar na 1,2 minuten terwijl AzureAdJoined=NO bleef). De pipeline meet daarom de echte staat met dsregcmd /status op de VM
# (Read-EntraJoin.ps1: alleen AzureAdJoined en DomainJoined) en wacht hoogstens EntraJoinTimeoutMinutes op AzureAdJoined=YES.
function ConvertFrom-EntraJoinOutput {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $result = $null
    foreach ($line in @([string] $Text -split "`r?`n")) {
        $match = [regex]::Match($line, '^RISE-ENTRA (\{.*\})\s*$')
        if ($match.Success) {
            try { $result = $match.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop } catch { $result = $null }
        }
    }
    if ($null -eq $result) {
        return [pscustomobject]@{ Valid = $false; AzureAdJoined = 'onbekend'; DomainJoined = 'onbekend' }
    }
    $azure = [string] (Get-OptionalProperty -InputObject $result -Name 'azureAdJoined' -Default 'onbekend')
    $domain = [string] (Get-OptionalProperty -InputObject $result -Name 'domainJoined' -Default 'onbekend')
    if ($azure -cnotin 'YES', 'NO') { $azure = 'onbekend' }
    if ($domain -cnotin 'YES', 'NO') { $domain = 'onbekend' }
    return [pscustomobject]@{ Valid = $true; AzureAdJoined = $azure; DomainJoined = $domain }
}

# Een meting: joined (AzureAdJoined=YES), not-joined, unreachable (de Run Command mislukte) of invalid (geen geldige resultaatregel).
function Invoke-EntraJoinOnce {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
        -ScriptText (Get-RunCommandScriptText -Name $script:EntraJoinScriptName) -Description 'Entra-join meten (dsregcmd /status)'
    if (-not $run.Success) {
        return [pscustomobject]@{ Kind = 'unreachable'; AzureAdJoined = 'onbekend'; DomainJoined = 'onbekend'; Detail = $run.Detail }
    }
    $parsed = ConvertFrom-EntraJoinOutput -Text $run.StdOut
    if (-not $parsed.Valid) {
        # De tekst die de VM teruggaf wordt niet getoond: het is vrije tekst van een VM in het subscription. Alleen de omvang telt.
        return [pscustomobject]@{
            Kind = 'invalid'; AzureAdJoined = 'onbekend'; DomainJoined = 'onbekend'
            Detail = "de uitvoer bevat geen geldige resultaatregel RISE-ENTRA (uitvoer: $(Get-OutputShape -Text $run.StdOut); de tekst zelf wordt niet getoond)"
        }
    }
    $kind = if ($parsed.AzureAdJoined -eq 'YES') { 'joined' } else { 'not-joined' }
    return [pscustomobject]@{ Kind = $kind; AzureAdJoined = $parsed.AzureAdJoined; DomainJoined = $parsed.DomainJoined; Detail = '' }
}

# Wacht tot AzureAdJoined YES is, of tot de limiet. Joined is alleen waar bij YES; de laatste meting staat in AzureAdJoined.
function Wait-EntraJoined {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [int] $TimeoutMinutes = $script:EntraJoinTimeoutMinutes,

        [int] $IntervalSeconds = $script:EntraJoinIntervalSeconds
    )

    $state = [pscustomobject]@{ Polls = 0; Unreachable = 0; Invalid = 0; Last = $null }
    $poll = {
        param($Session, $State)

        $one = Invoke-EntraJoinOnce -Session $Session
        $State.Polls++
        $State.Last = $one
        if ($one.Kind -eq 'unreachable') { $State.Unreachable++ }
        if ($one.Kind -eq 'invalid') { $State.Invalid++ }
        Write-SafeLine "  Entra-join $($State.Polls): AzureAdJoined=$($one.AzureAdJoined)$(if ($one.Detail) { "; $($one.Detail)" } else { '' })"
        [pscustomobject]@{ Done = ($one.Kind -eq 'joined'); Value = $one }
    }
    $wait = Invoke-WithPolling -Probe $poll -ProbeArgument @($Session, $state) -TimeoutSeconds ($TimeoutMinutes * 60) `
        -IntervalSeconds $IntervalSeconds -Sleep $Session.Sleep -Clock $Session.Clock
    $last = $state.Last
    return [pscustomobject]@{
        Measured = $true
        Joined = (-not $wait.TimedOut)
        AzureAdJoined = $(if ($null -ne $last) { [string] $last.AzureAdJoined } else { 'onbekend' })
        DomainJoined = $(if ($null -ne $last) { [string] $last.DomainJoined } else { 'onbekend' })
        Polls = $state.Polls
        Unreachable = $state.Unreachable
        Invalid = $state.Invalid
        WaitedSeconds = $wait.WaitedSeconds
        TimeoutMinutes = $TimeoutMinutes
        Evidence = $null
    }
}

# Een korte uitleg bij elke bekende code die in de tekst voorkomt (het getal met teken of de hex-waarde).
function Get-EntraJoinExplanation {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $found = [System.Collections.Generic.List[string]]::new()
    foreach ($known in $script:EntraJoinKnownCodes) {
        $decimal = '(?<![0-9])' + [regex]::Escape($known.Decimal) + '(?![0-9])'
        $hex = '(?i)(?<![0-9a-f])' + [regex]::Escape($known.Hex) + '(?![0-9a-f])'
        if ([regex]::IsMatch([string] $Text, $decimal) -or [regex]::IsMatch([string] $Text, $hex)) {
            $found.Add("$($known.Decimal) ($($known.Hex)): $($known.Meaning)")
        }
    }
    return @($found)
}

# Na een mislukte join: de nieuwste meldingen van de bron AADLoginForWindowsHandler in het logboek Application (Read-EntraJoinLog.ps1, alleen
# lezen), afgekapt en gemaskeerd, met de uitleg van de bekende codes. Gooit nooit een fout.
function Get-EntraJoinEvidence {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $evidence = [ordered]@{ Ran = $false; Ok = $false; Events = 0; Lines = @(); Explanations = @(); Detail = '' }
    try {
        $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
            -ScriptText (Get-RunCommandScriptText -Name $script:EntraJoinLogScriptName) -Description 'logboek van de extensie AADLoginForWindows lezen'
        if (-not $run.Success) {
            $evidence.Detail = "de Run Command mislukte: $($run.Detail)"
        }
        else {
            $lines = [System.Collections.Generic.List[string]]::new()
            foreach ($line in @($run.StdOut -split "`r?`n")) {
                $match = [regex]::Match($line, '^RISE-ENTRA-LOG (\{.*\})\s*$')
                if ($match.Success) {
                    try {
                        $result = $match.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop
                        $evidence.Ok = (([string] (Get-OptionalProperty -InputObject $result -Name 'ok' -Default $false)) -eq 'True')
                        $evidence.Events = [int] (Get-OptionalProperty -InputObject $result -Name 'events' -Default 0)
                    }
                    catch {
                        $evidence.Ok = $false
                    }
                }
                elseif ($line.StartsWith('ENTRA-LOG ', [StringComparison]::Ordinal) -and $lines.Count -lt $script:EntraJoinLogMaxLines) {
                    $lines.Add((ConvertTo-DiagnoseLine -Text $line.Substring(10)))
                }
            }
            $evidence.Ran = $true
            $evidence.Lines = @($lines)
            $evidence.Explanations = @(Get-EntraJoinExplanation -Text ($lines -join "`n"))
            if (-not $evidence.Ok) { $evidence.Detail = 'het script gaf geen geldige resultaatregel RISE-ENTRA-LOG met ok waar' }
        }
    }
    catch {
        $evidence.Detail = "het lezen van het logboek brak af: $(Get-ShortText -Text $_.Exception.Message -MaxLength 200)"
    }
    return [pscustomobject]$evidence
}

# De sectie Diagnose eerste start voor een test-VM waarvan de Entra-join niet lukte: wat de pipeline mat en wat het logboek van de extensie zegt.
function Get-EntraJoinSectionLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result
    )

    $join = Get-OptionalProperty -InputObject $Result -Name 'EntraJoin'
    if ($null -eq $join -or $join.Joined -eq $true) {
        return @()
    }
    $extension = @($Result.Steps | Where-Object { $_.Name -eq 'entra-extensie' }) | Select-Object -First 1
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("#### Entra-join van test-VM $($Result.Index) (gallery $($Result.Gallery), regio $($Result.Region))")
    $lines.Add('')
    $lines.Add("De test-VM kwam niet verder dan de Entra-join. De pipeline mat met dsregcmd /status op de VM: na $(Format-Minute -Seconds $join.WaitedSeconds) minuten ($($join.Polls) metingen, hoogstens $($join.TimeoutMinutes) minuten wachten) was AzureAdJoined=$($join.AzureAdJoined) en DomainJoined=$($join.DomainJoined).$(if ($null -ne $extension) { " De extensie AADLoginForWindows meldde klaar na $(Format-Minute -Seconds $extension.Seconds) minuten, maar de extensie meldt dat ook als de join mislukt." } else { '' })")
    $lines.Add('')
    $lines.Add("- Computernaam van de VM: $($Result.ComputerName)")
    $evidence = Get-OptionalProperty -InputObject $join -Name 'Evidence'
    if ($null -eq $evidence -or -not $evidence.Ran) {
        $detail = if ($null -ne $evidence -and $evidence.Detail) { $evidence.Detail } else { 'het logboek is niet gelezen' }
        $lines.Add("- Logboek van de extensie: niet gelezen ($detail).")
        return @($lines)
    }
    $lines.Add("- Logboek Application, bron AADLoginForWindowsHandler: $($evidence.Events) gebeurtenis(sen); hieronder elke melding een keer, de nieuwste eerst, afgekapt en gemaskeerd (x is het aantal keer).")
    $lines.Add('')
    if (@($evidence.Lines).Count -gt 0) {
        foreach ($line in @(ConvertTo-DiagnoseBlockLine -Line @($evidence.Lines))) { $lines.Add($line) }
    }
    else {
        $lines.Add('Er staat geen melding van die bron in het logboek.')
    }
    $lines.Add('')
    if ($evidence.Detail) {
        $lines.Add("- Let op: $($evidence.Detail).")
    }
    if (@($evidence.Explanations).Count -gt 0) {
        $lines.Add('- Uitleg bij bekende codes:')
        foreach ($text in @($evidence.Explanations)) { $lines.Add("  - $text") }
    }
    else {
        $lines.Add('- De meldingen bevatten geen code die de pipeline kent; de oorzaak is niet vastgesteld.')
    }
    return @($lines)
}

# --- Het oordeel ---

# enforced: de probe moet ready zijn en de aanvalstest moet slagen. audit: App Control (WDAC) staat in audit (appControl.mode gaat alleen daarover), AppLocker staat altijd op Enabled. De redenen van de probe die alleen
# zeggen dat App Control niet gehandhaafd is (appcontrol-allow-not-enforced en appcontrol-deny-not-enforced) zijn dan verwacht en geen fout, en wat alleen App Control blokkeert en in audit bewust is toegestaan (met een
# 3076 als bewijs: byDesign) staat niet in de afwijkende pogingen. Al het andere telt mee, ook in audit: de aanvalstest moet slagen (pass), en een kanarie die nooit blokkeerde is een fout (Get-CanaryNotEnforcingProblem).
# Welke laag wat deed, meet de sectie 'Welke laag deed wat' (AppControlLayers.Lib.ps1).
# De probe weet niet welke modus de build vroeg: ze leest de beleidsbestanden zoals ze geladen zijn en meldt appcontrol-allow-not-enforced en appcontrol-deny-not-enforced zodra
# een basisbeleid niet in de modus enforced staat. Dat is in de auditronde (appControl.mode audit) per definitie zo: een auditbeleid is niet gehandhaafd. Het oordeel hangt daarom
# van de modus af: in audit zijn die twee redenen verwacht en geen fout, in enforced zijn ze een fout. Elke andere reden in audit blijft een melding (een waarschuwing).
$script:AuditExpectedProbeReasons = @('appcontrol-allow-not-enforced', 'appcontrol-deny-not-enforced')
$script:AuditNotEnforcedNote = 'audit: niet gehandhaafd, zoals gevraagd'

function Get-TestVmVerdict {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('audit', 'enforced')]
        [string] $Mode,

        [AllowNull()]
        [object] $Probe,

        [AllowNull()]
        [object] $Acceptance,

        [Parameter(Mandatory)]
        [string] $ImageVersion,

        # De uitkomst van Get-AppControlMode: bij een gemengde ronde (appControl.denyBase of appControl.allowList wijkt af van mode, bijvoorbeeld de verbodsbasis gehandhaafd en de toegestane
        # lijst audit) tellen alleen de redenen van het beleid in audit als verwacht en is elke andere reden een fout. De aanvalstest moet in elke modus slagen.
        [AllowNull()]
        [object] $AppControl = $null,

        # Een gehandhaafde bouw (Mode enforced): wat de kanarie van het image zelf bewees (Canary, Get-ImageCanaryState: state\enforcement.json moet blocked zeggen voor deze opstart) en wat het bewijs van Code Integrity zegt over
        # de platformonderdelen (Blocks, Get-CiBlockSummary: geen gebeurtenis 3077 voor een onderdeel van het platform). Samen met de probe (ready, geen redenen) en de aanvalstest zijn dat de vier voorwaarden: faalt er een, dan
        # noemt het probleem welke. Zonder dit object (een aanroep die ze niet vraagt) gelden alleen de probe en de aanvalstest.
        [AllowNull()]
        [object] $EnforcedProof = $null
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()
    $mixed = ($null -ne $AppControl -and [bool] (Get-OptionalProperty -InputObject $AppControl -Name 'Mixed' -Default $false))
    $expectedReasons = @($script:AuditExpectedProbeReasons)
    if ($mixed) {
        $expectedReasons = @()
        if ((Get-OptionalProperty -InputObject $AppControl -Name 'AllowList') -eq 'audit') { $expectedReasons += 'appcontrol-allow-not-enforced' }
        if ((Get-OptionalProperty -InputObject $AppControl -Name 'DenyBase') -eq 'audit') { $expectedReasons += 'appcontrol-deny-not-enforced' }
    }
    if ($null -eq $Probe) {
        $problems.Add('Er is geen geldig resultaat van de probe.')
    }
    else {
        $reasons = @($Probe.reasons)
        $reasonText = if ($reasons.Count -gt 0) { $reasons -join ', ' } else { 'geen' }
        $modeReasons = @($reasons | Where-Object { $script:AuditExpectedProbeReasons -contains $_ })
        if ($reasons -contains 'first-boot-incomplete') {
            $problems.Add('De eerste start is niet klaar.')
        }
        # Het bewijs van de VM zelf (de kanarie van het image bij elke opstart, state\enforcement.json): een reden daarvan is in elke modus een fout, ook in de auditronde: AppLocker staat altijd op Enabled.
        $proofReasons = @($reasons | Where-Object { $_ -in $script:ProofFailureReasons -or $_ -eq $script:ProofPendingReason })
        foreach ($proof in $proofReasons) {
            $meaning = switch ($proof) {
                'applocker-not-enforcing' { 'de kanarie van de VM zelf (de taak RISE Boot Canary) zag in deze opstart geen blokkade, ook niet na haar herstelladder' }
                'applocker-proof-error' { 'de kanarie van de VM zelf (de taak RISE Boot Canary) kon niet starten (de launcher of het account)' }
                default { 'de kanarie van de VM zelf (de taak RISE Boot Canary) had na het wachten nog geen uitkomst voor deze opstart' }
            }
            $problems.Add("De probe meldt ${proof}: $meaning. AppLocker staat in elke configuratie op Enabled (appControl.mode audit geldt alleen voor App Control (WDAC)): dit is in elke modus een fout.")
        }
        $reported = [string] $Probe.imageVersion
        if ([string]::IsNullOrEmpty($reported)) {
            $warnings.Add('De probe meldt geen imageversie (build-info.json heeft er geen). De test-VM is wel gemaakt van de exacte versie.')
        }
        elseif ($reported -ne $ImageVersion) {
            $problems.Add("De probe meldt imageversie $reported, maar de build maakte $ImageVersion.")
        }
        if ($Mode -eq 'enforced' -and $Probe.ready -ne $true) {
            $tail = if ($modeReasons.Count -gt 0) { " $($modeReasons -join ' en ') betekent dat het beleid van de applicatiecontrole niet gehandhaafd is, terwijl appControl.mode enforced vraagt." } else { '' }
            $problems.Add("De probe zegt niet ready. Redenen: $reasonText.$tail")
        }
        if ($mixed) {
            # Gemengde ronde: alleen de redenen van het beleid in audit zijn verwacht; een reden van een beleid dat gehandhaafd had moeten zijn, of een andere reden, is een fout.
            $surprise = @($reasons | Where-Object { $expectedReasons -notcontains $_ -and $_ -ne 'first-boot-incomplete' -and $proofReasons -notcontains $_ })
            if ($surprise.Count -gt 0) {
                $problems.Add("De probe meldt in de gemengde ronde redenen die niet bij het beleid in audit horen: $($surprise -join ', '). Verwacht: $(if ($expectedReasons.Count -gt 0) { $expectedReasons -join ' en ' } else { 'geen' }) (appControl.denyBase is $($AppControl.DenyBase), appControl.allowList is $($AppControl.AllowList)).")
            }
        }
        elseif ($Mode -eq 'audit') {
            $unexplained = @($reasons | Where-Object { $script:AuditExpectedProbeReasons -notcontains $_ -and $_ -ne 'first-boot-incomplete' -and $proofReasons -notcontains $_ })
            if ($unexplained.Count -gt 0) {
                $warnings.Add("De probe meldt in de auditronde redenen die niet uit de modus volgen: $($unexplained -join ', '). Alleen $($script:AuditExpectedProbeReasons -join ' en ') zijn in audit verwacht ($($script:AuditNotEnforcedNote)).")
            }
        }
    }
    if ($null -eq $Acceptance) {
        $problems.Add('Er is geen geldig resultaat van de aanvalstest.')
    }
    else {
        if ($Acceptance.setup -ne 'ok') {
            $diagnose = Get-AcceptanceDiagnoseText -Acceptance $Acceptance
            $problems.Add("De voorbereiding van de aanvalstest mislukte (code $($Acceptance.setup))$(if ($diagnose) { "; diagnose van de launcher op de VM: $diagnose" } else { '' }).")
        }
        $unexpected = @($Acceptance.unexpected)
        # De aanvalstest moet in elke modus slagen. In audit staat wat alleen App Control (WDAC) blokkeert en bewust is toegestaan (byDesign, met een 3076) niet in de afwijkende pogingen: het script van het image
        # legt dat zelf vast. AppLocker staat altijd op Enabled, dus een afwijking in de auditronde is een echte afwijking (een versie van het image van vóór 25 december 2026 kent byDesign niet).
        if ($Acceptance.pass -ne $true) {
            $tail = $(if ($Mode -eq 'audit' -and -not $mixed) { ' In de auditronde telt alleen wat App Control (WDAC) in audit bewust toestaat (veld byDesign) niet mee; AppLocker staat altijd op Enabled.' } else { '' })
            $problems.Add("De aanvalstest slaagde niet. Afwijkende pogingen: $(if ($unexpected.Count -gt 0) { $unexpected -join ', ' } else { 'geen gemeld' }).$tail")
        }
        if ($Acceptance.cleanup -ne $true) {
            $warnings.Add('De aanvalstest meldt dat het opruimen op de VM niet gelukt is.')
        }
    }
    # Een gehandhaafde bouw heeft vier voorwaarden: de probe is ready zonder redenen (hierboven), de aanvalstest slaagt (hierboven), de kanarie van het image zegt blocked voor deze opstart en er is geen 3077 voor een onderdeel
    # van het platform. De laatste twee komen van de VM zelf (state\enforcement.json en het logboek van Code Integrity); zonder die lezing zijn ze niet vastgesteld en slaagt de test niet.
    if ($Mode -eq 'enforced' -and -not $mixed -and $null -ne $EnforcedProof) {
        foreach ($problem in @(Get-ImageCanaryProblem -Canary (Get-OptionalProperty -InputObject $EnforcedProof -Name 'Canary' -Default $null))) { $problems.Add($problem) }
        foreach ($problem in @(Get-CiBlockProblem -Summary (Get-OptionalProperty -InputObject $EnforcedProof -Name 'Blocks' -Default $null))) { $problems.Add($problem) }
    }
    return [pscustomobject]@{ Passed = ($problems.Count -eq 0); Problems = @($problems); Warnings = @($warnings) }
}

# De reden van een mislukte test voor de bovenkant van de samenvatting (de rij Fout): per mislukte test-VM de fout van de stap, of anders het eerste probleem (een kanarie die niet blokkeert staat altijd eerst; zie
# Invoke-TestVmCycle), ingekort en zonder | of regeleinden (de rij is een tabelcel); zijn er meer problemen, dan staat het aantal erbij. Leeg als geen enkele test-VM mislukte.
function Get-PostBuildFailureReason {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object[]] $Results
    )

    $parts = [System.Collections.Generic.List[string]]::new()
    foreach ($item in @($Results)) {
        if ($null -eq $item -or (Get-OptionalProperty -InputObject $item -Name 'Passed' -Default $false) -eq $true) { continue }
        $problems = @(@(Get-OptionalProperty -InputObject $item -Name 'Problems' -Default @()) | Where-Object { $_ })
        $failure = [string] (Get-OptionalProperty -InputObject $item -Name 'Failure' -Default '')
        $main = ''
        $others = $problems.Count
        if ($failure) { $main = "fout in stap $([string] (Get-OptionalProperty -InputObject $item -Name 'Stage' -Default '?')): $failure" }
        elseif ($problems.Count -gt 0) { $main = [string] $problems[0]; $others = $problems.Count - 1 }
        else { continue }
        $more = $(if ($others -gt 0) { " (en nog $others $(if ($others -eq 1) { 'probleem' } else { 'problemen' }): zie de regel van de test-VM)" } else { '' })
        $parts.Add(("Test-VM $([string] (Get-OptionalProperty -InputObject $item -Name 'Index' -Default '?')) (gallery $([string] (Get-OptionalProperty -InputObject $item -Name 'Gallery' -Default '?'))): $(Get-ShortText -Text $main -MaxLength 500)$more").Replace('|', '/'))
    }
    return ($parts -join ' ')
}

# De vier voorwaarden van een gehandhaafde bouw naast elkaar voor de regels van de test-VM (alleen mode enforced): probe, kanarie van het image, aanvalstest en 3077 voor het platform, elk met ja, NEE of NIET gemeten.
function Get-EnforcedConditionLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result
    )

    $probe = Get-OptionalProperty -InputObject $Result -Name 'Probe' -Default $null
    $probeText = $(if ($null -eq $probe) { 'NIET gemeten' } elseif ($probe.ready -eq $true -and @($probe.reasons).Count -eq 0) { 'ja' } else { "NEE (ready=$(([string] $probe.ready).ToLowerInvariant()), redenen: $(if (@($probe.reasons).Count -gt 0) { @($probe.reasons) -join ', ' } else { 'geen' }))" })
    $canary = Get-ImageCanaryState -Evidence (Get-OptionalProperty -InputObject $Result -Name 'StartEvidence' -Default $null)
    $canaryText = $(if (-not $canary.Read) { 'NIET gemeten' } elseif (@(Get-ImageCanaryProblem -Canary $canary).Count -eq 0) { "ja (blocked$(if ($canary.Seconds -match '^-?[0-9]+$') { ", eerste blokkade $(if ($canary.Seconds -notmatch '^-') { '+' })$($canary.Seconds) s na het opstarten" }))" } else { "NEE (staat: $(ConvertTo-RoundCell $canary.State 30))" })
    $acceptance = Get-OptionalProperty -InputObject $Result -Name 'Acceptance' -Default $null
    $acceptanceText = $(if ($null -eq $acceptance) { 'NIET gemeten' } elseif ($acceptance.pass -eq $true -and $acceptance.setup -eq 'ok') { 'ja' } else { "NEE (pass=$(([string] $acceptance.pass).ToLowerInvariant()), voorbereiding $($acceptance.setup))" })
    $evidence = Get-OptionalProperty -InputObject $Result -Name 'Evidence' -Default $null
    $blocks = Get-OptionalProperty -InputObject $evidence -Name 'Blocks' -Default $null
    $blocksText = 'NIET gemeten'
    if ($null -ne $blocks -and $blocks.Ok) {
        $bad = @(@($blocks.Expectations) | Where-Object { $_.Count -gt 0 })
        $blocksText = $(if ($bad.Count -eq 0 -and $blocks.PathRuleWriteable -eq 0) { "ja ($($blocks.Counts['3077']) gebeurtenissen 3077 in totaal, geen voor een platformonderdeel)" } else { "NEE ($($bad.Count) verwachtingen met een gebeurtenis$(if ($blocks.PathRuleWriteable -gt 0) { ', en UserWriteable true bij een pad-regel' }))" })
    }
    return "  - Voorwaarden van een gehandhaafde bouw (alle vier moeten kloppen, anders is de test van deze VM mislukt): (1) probe ready=true zonder redenen: $probeText; (2) de kanarie van het image (state\enforcement.json) zegt blocked voor deze opstart: $canaryText; (3) de aanvalstest slaagt: $acceptanceText; (4) geen 3077 voor een onderdeel van het platform: $blocksText."
}

# De regels voor de samenvatting van een test-VM, zonder ID's.
function Format-TestVmLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result,

        [Parameter(Mandatory)]
        [string] $Mode,

        # De uitkomst van Get-AppControlMode (zie Get-TestVmVerdict): bij een gemengde ronde noemt de regel per beleid wat verwacht was.
        [AllowNull()]
        [object] $AppControl = $null
    )

    $mixed = ($null -ne $AppControl -and [bool] (Get-OptionalProperty -InputObject $AppControl -Name 'Mixed' -Default $false))
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("- Test-VM $($Result.Index) (gallery $($Result.Gallery), regio $($Result.Region)): $(if ($Result.Passed) { 'GESLAAGD' } else { 'MISLUKT' })")
    if ($Result.Failure) {
        $lines.Add("  - Fout in stap $($Result.Stage): $($Result.Failure)")
    }
    foreach ($problem in @($Result.Problems)) { $lines.Add("  - Probleem: $problem") }
    foreach ($warning in @($Result.Warnings)) { $lines.Add("  - Let op: $warning") }
    if (@($Result.Steps).Count -gt 0) {
        $lines.Add("  - Duur per stap: $(@($Result.Steps | ForEach-Object { "$($_.Name) $(Format-Minute -Seconds $_.Seconds) min" }) -join '; ')")
    }
    # Het opstartpatroon (StartEvidence.Lib.ps1): hoe lang vm-maken duurde (snel of traag), het eerste 8001 na het begin van de eerste-start-taak, het aantal 8001 tijdens apply-profile, de eerste Run Command en de kanarie.
    $startPattern = Get-StartPattern -Result $Result
    if ($null -ne $startPattern.CreateSeconds) {
        $lines.Add("  - Opstartpatroon: $(Get-StartPatternText -Pattern $startPattern)$(if ($null -ne (Get-OptionalProperty -InputObject $Result -Name 'StartEvidence')) { "; zie de sectie 'Opstart en AppLocker' hieronder" } else { '' }).")
    }
    $computerName = [string] (Get-OptionalProperty -InputObject $Result -Name 'ComputerName' -Default '')
    # Na de overlay van de payload draaien de probe en de aanvalstest met de scripts uit de repository: de regels zeggen dat.
    $repositoryNote = if (Test-PayloadOverlayApplied -Result $Result) { ' [experiment: gemeten met de scripts uit de repository, niet met die uit het image]' } else { '' }
    $entraJoin = Get-OptionalProperty -InputObject $Result -Name 'EntraJoin'
    $extension = @($Result.Steps | Where-Object { $_.Name -eq 'entra-extensie' }) | Select-Object -First 1
    if ($computerName) {
        # Een test-VM die aan Entra joint, laat een apparaat achter dat bij het verwijderen van de VM blijft staan; de pipeline heeft geen
        # Graph-rechten om het te verwijderen. De vaste regel 'Op te ruimen in Entra' met de computernaam maakt het opruimen in Entra (Devices) mogelijk.
        $device = if ($null -ne $entraJoin -and $entraJoin.AzureAdJoined -eq 'YES') {
            'AzureAdJoined was YES: er staat een apparaat met deze naam in Entra dat blijft staan als de VM verdwijnt (de pipeline kan het niet verwijderen); ruim het op in Entra, Devices'
        }
        elseif ($null -ne $entraJoin) {
            "AzureAdJoined was $($entraJoin.AzureAdJoined): volgens dsregcmd is er geen apparaat aangemaakt"
        }
        else {
            'de join is niet gemeten (postBuild.entraJoin staat uit of de VM bereikte die stap niet)'
        }
        $lines.Add("  - Op te ruimen in Entra: computernaam van de VM $computerName; $device")
    }
    if ($null -ne $extension) {
        $measure = ''
        if ($null -ne $entraJoin) {
            $measure = "; dsregcmd /status op de VM meldde AzureAdJoined=$($entraJoin.AzureAdJoined) na $(Format-Minute -Seconds $entraJoin.WaitedSeconds) minuten wachten ($($entraJoin.Polls) metingen)$(if ($entraJoin.Joined) { '' } else { ': de join is NIET gelukt' })"
        }
        $lines.Add("  - Meetpunt Entra-join: de extensie AADLoginForWindows was klaar na $(Format-Minute -Seconds $extension.Seconds) minuten (dat bewijst de join niet)$measure")
    }
    if ($null -ne $Result.TimeToReadySeconds) {
        $lines.Add("  - Meetpunt tijd tot ready: $(Format-Minute -Seconds $Result.TimeToReadySeconds) minuten, gerekend vanaf het begin van de uitrol van de VM$(if ($Result.Restarted) { ' en met een herstart' } else { '' })")
    }
    if ($null -ne $Result.Probe) {
        $reasons = @($Result.Probe.reasons)
        $lines.Add("  - Probe: ready=$(([string] $Result.Probe.ready).ToLowerInvariant()); imageversie $(if ($Result.Probe.imageVersion) { $Result.Probe.imageVersion } else { '(leeg)' }); Windows-build $(if ($Result.Probe.windowsBuild) { $Result.Probe.windowsBuild } else { '(leeg)' }); redenen: $(if ($reasons.Count -gt 0) { $reasons -join ', ' } else { 'geen' })$repositoryNote")
        $modeReasons = @($reasons | Where-Object { $script:AuditExpectedProbeReasons -contains $_ })
        if ($modeReasons.Count -gt 0) {
            if ($mixed) {
                # Gemengde ronde: per reden zeggen of het beleid in audit stond (verwacht) of gehandhaafd had moeten zijn (een fout).
                $auditPolicyOf = @{ 'appcontrol-allow-not-enforced' = [string] (Get-OptionalProperty -InputObject $AppControl -Name 'AllowList'); 'appcontrol-deny-not-enforced' = [string] (Get-OptionalProperty -InputObject $AppControl -Name 'DenyBase') }
                $nameOf = @{ 'appcontrol-allow-not-enforced' = 'appControl.allowList'; 'appcontrol-deny-not-enforced' = 'appControl.denyBase' }
                $expectedHere = @($modeReasons | Where-Object { $auditPolicyOf[$_] -eq 'audit' })
                $wrongHere = @($modeReasons | Where-Object { $auditPolicyOf[$_] -ne 'audit' })
                if ($expectedHere.Count -gt 0) {
                    $lines.Add("  - Redenen van de probe die bij de modus horen ($($expectedHere -join ', ')): $($script:AuditNotEnforcedNote) ($(@($expectedHere | ForEach-Object { $nameOf[$_] + ' is audit' }) -join ' en ')); dat is verwacht en geen fout.")
                }
                if ($wrongHere.Count -gt 0) {
                    $lines.Add("  - Redenen van de probe die bij de modus horen ($($wrongHere -join ', ')): FOUT: $(@($wrongHere | ForEach-Object { $nameOf[$_] + ' is enforced' }) -join ' en '), dus dat beleid had gehandhaafd moeten zijn.")
                }
            }
            elseif ($Mode -eq 'audit') {
                $lines.Add("  - Redenen van de probe die bij de modus horen ($($modeReasons -join ', ')): $($script:AuditNotEnforcedNote) (appControl.mode is audit); dat is verwacht en geen fout.")
            }
            else {
                $lines.Add("  - Redenen van de probe die bij de modus horen ($($modeReasons -join ', ')): FOUT: appControl.mode is enforced, dus het beleid van de applicatiecontrole had gehandhaafd moeten zijn.")
            }
        }
    }
    if ($null -ne $Result.Acceptance) {
        $counts = @{ blocked = 0; allowed = 0; absent = 0; error = 0 }
        foreach ($property in $Result.Acceptance.results.PSObject.Properties) {
            $counts[[string] $property.Value]++
        }
        $unexpected = @($Result.Acceptance.unexpected)
        $lines.Add("  - Aanvalstest: pass=$(([string] $Result.Acceptance.pass).ToLowerInvariant()); voorbereiding $($Result.Acceptance.setup); geblokkeerd $($counts.blocked), toegestaan $($counts.allowed), afwezig $($counts.absent), niet te beoordelen $($counts.error); afwijkend (niet zoals verwacht): $(if ($unexpected.Count -gt 0) { $unexpected -join ', ' } else { 'geen' })$repositoryNote")
        $acceptanceDiagnose = Get-AcceptanceDiagnoseText -Acceptance $Result.Acceptance
        if ($acceptanceDiagnose) {
            $lines.Add("  - Diagnose van de launcher van de aanvalstest (gemeten op de VM: taalmodus, aanmeldtype, afsluitcode van het eerste proces, mislukte starten): $acceptanceDiagnose")
        }
        if ($Mode -eq 'audit' -and -not $mixed -and $unexpected.Count -gt 0) {
            $lines.Add("  - Auditronde (appControl.mode audit): de modus geldt alleen voor App Control (WDAC); AppLocker staat altijd op Enabled. De afwijkende pogingen tellen daarom mee en maken de test mislukt; alleen wat alleen App Control blokkeert en in audit bewust is toegestaan (veld byDesign, met een 3076) staat er niet bij. Welke laag wat deed, staat in de sectie 'Welke laag deed wat'.")
        }
        if ($mixed) {
            $lines.Add("  - Gemengde ronde (appControl.denyBase $($AppControl.DenyBase), appControl.allowList $($AppControl.AllowList)): de aanvalstest moet slagen. Een poging die alleen het beleid in audit blokkeert, telt als bewust toegestaan als er een 3076 voor is (veld byDesign); elke andere poging die draait, is een afwijking. Dit is een auditversie: nooit bruikbaar voor een examen.")
        }
    }
    if ($Mode -eq 'enforced' -and -not $mixed) {
        $lines.Add((Get-EnforcedConditionLine -Result $Result))
    }
    if ($null -ne (Get-OptionalProperty -InputObject $Result -Name 'Hygiene')) {
        $lines.Add("  - Controle van het image op de test-VM (gemeten of niet gemeten, per punt):")
        foreach ($point in @($Result.Hygiene.Points)) {
            $label = switch ($point.State) { 'ok' { 'gemeten, in orde' } 'afwijking' { 'gemeten, AFWIJKING' } default { 'NIET gemeten' } }
            $lines.Add("    - $($point.Name): $label ($($point.Detail))")
        }
    }
    if ($null -ne $Result.Evidence) {
        $lines.Add("  - Bewijs voor de ondertekenaars: $($Result.Evidence.Summary)")
        foreach ($line in @($Result.Evidence.Lines)) { $lines.Add("    - $line") }
        $blocksSummary = Get-OptionalProperty -InputObject $Result.Evidence -Name 'Blocks' -Default $null
        if ($null -ne $blocksSummary -and $blocksSummary.Ok) {
            $lines.Add("  - Wat de toegestane lijst nog blokkeert (alleen lezen): 3076: $($blocksSummary.Counts['3076']), 3077: $($blocksSummary.Counts['3077']) voor $($blocksSummary.Files) verschillende bestanden; zie de sectie 'Platformonderdelen onder de toegestane lijst' hieronder.")
        }
    }
    $platformAcl = Get-OptionalProperty -InputObject $Result -Name 'PlatformAcl' -Default $null
    if ($null -ne $platformAcl) {
        $lines.Add("  - ACL-meting van de platformpaden (alleen lezen): $(Get-PlatformAclOutcomeText -State $platformAcl) Zie de sectie 'Platformonderdelen onder de toegestane lijst' hieronder.")
    }
    $platformAfter = Get-OptionalProperty -InputObject $Result -Name 'PlatformAfter' -Default $null
    if ($null -ne $platformAfter) {
        $lines.Add("  - Na de aanvalstest (programma's buiten Windows, alleen lezen): $(Get-CiAfterOutcomeText -State $platformAfter) Zie de sectie 'Platformonderdelen onder de toegestane lijst' hieronder.")
    }
    if ($Result.FirstBootState) {
        $lines.Add('  - Staat van de eerste start op de VM:')
        foreach ($line in @($Result.FirstBootState)) { $lines.Add("    - $line") }
    }
    $firewall = Get-OptionalProperty -InputObject $Result -Name 'Firewall'
    if ($null -ne $firewall) {
        $lines.Add("  - Firewall bij de eerste start: $(Get-FirstBootFirewallStatusText -Firewall $firewall); zie de sectie 'Firewall bij de eerste start' hieronder.")
    }
    $overlayAfterStart = Get-OptionalProperty -InputObject $Result -Name 'Overlay'
    if ($null -ne $overlayAfterStart) {
        $lines.Add("  - Overlay van de payload (experiment, na de geslaagde eerste start): $(Get-PayloadOverlayStatusText -Overlay $overlayAfterStart); zie de sectie 'Overlay van de payload (experiment)' hieronder. $($script:OverlayAfterStartBanner).")
    }
    $variantState = Get-OptionalProperty -InputObject $Result -Name 'Variant'
    if ($null -ne $variantState) {
        $lines.Add("  - Gehandhaafde variant (experiment, $(Get-VariantPolicyNames -State $variantState) op de test-VM): $(Get-AppControlVariantStatusText -State $variantState); zie de sectie 'Gehandhaafde variant (experiment)' hieronder. $(Get-VariantBanner -Policies ([string] (Get-OptionalProperty -InputObject $variantState -Name 'Policies' -Default 'deny'))).")
    }
    $safetyNet = Get-OptionalProperty -InputObject $Result -Name 'SafetyNet'
    if ($null -ne $safetyNet) {
        $lines.Add("  - Veiligheidsnet (alleen test-VM): $(Get-SafetyNetStatusText -Net $safetyNet); zie de sectie 'Veiligheidsnet (alleen test-VM)' hieronder.")
    }
    # De foutinjectie (Experiment.Lib.ps1): ook als de VM de stap niet bereikte, staat de regel er (de configuratie vroeg erom).
    $experimentName = [string] (Get-OptionalProperty -InputObject $Result -Name 'ExperimentName' -Default '')
    if ($experimentName) {
        $lines.Add("  - Foutinjectie (experiment): $(Get-ExperimentBanner -Name $experimentName); $(Get-ExperimentOutcomeText -Experiment (Get-OptionalProperty -InputObject $Result -Name 'Experiment' -Default $null)); zie de sectie 'Foutinjectie (experiment)' hieronder.")
    }
    $endState = Get-OptionalProperty -InputObject $Result -Name 'EndState'
    if ($null -ne $endState) {
        $lines.Add("  - Eindstand na de aanvalstest: $(Get-EndStateStatusText -EndState $endState); zie de sectie 'Geblokkeerd in de eindstand' hieronder.")
    }
    $layers = Get-OptionalProperty -InputObject $Result -Name 'Layers'
    if ($null -ne $layers) {
        $lines.Add("  - Welke laag deed wat (applicatiecontrole, alleen lezen, na de aanvalstest): $(Get-LayersStatusText -Layers $layers); zie de sectie 'Welke laag deed wat' hieronder.")
    }
    $startEvidenceView = Get-OptionalProperty -InputObject $Result -Name 'StartEvidence'
    if ($null -ne $startEvidenceView) {
        $lines.Add("  - Opstart en AppLocker (evidentie, alleen lezen, na de herstart en de probe): $(Get-StartEvidenceStatusText -Evidence $startEvidenceView); zie de sectie 'Opstart en AppLocker' hieronder.")
    }
    $earlyRound = Get-OptionalProperty -InputObject $Result -Name 'Early'
    if ($null -ne $earlyRound -and (Get-OptionalProperty -InputObject $earlyRound -Name 'Attempted' -Default $false) -eq $true) {
        $lines.Add("  - Kanarie (hoe snel na het opstarten handhaaft AppLocker, $($earlyRound.When)): $(Get-CanaryStatusText -Canary (Get-OptionalProperty -InputObject $earlyRound -Name 'Canary')); zie de sectie 'Welke laag deed wat'.")
    }
    $ladderView = Get-CanaryLadderView -Result $Result
    if ($null -ne $ladderView) {
        $lines.Add("  - Herstelladder van de kanarie (alleen omdat de kanarie nooit blokkeerde): $(Get-CanaryLadderStatusText -Ladder $ladderView); zie de sectie 'Herstelladder van de kanarie' hieronder.")
    }
    if ($null -ne (Get-OptionalProperty -InputObject $Result -Name 'Diagnose')) {
        $lines.Add("  - Diagnose van de eerste start: zie de sectie 'Diagnose eerste start' hieronder.")
        $overlayRan = Test-OverlayExperimentRan -Result $Result
        if ($overlayRan) {
            $lines.Add("  - Overlay van de payload (experiment D): $($script:OverlayBanner). De test van deze versie blijft MISLUKT, ook als de overlay slaagde.")
        }
    }
    # Wat Azure zonder VM-agent over deze VM zei (BootEvidence.Lib.ps1): de laatste lezing in een regel, met een verwijzing naar de sectie.
    $bootReadings = @(Get-OptionalProperty -InputObject $Result -Name 'BootEvidence' -Default @())
    if ($bootReadings.Count -gt 0) {
        $lines.Add("  - Opstartbewijs zonder agent ($($bootReadings.Count) lezing$(if ($bootReadings.Count -ne 1) { 'en' }), alleen lezen): $(Get-BootEvidenceSummary -Evidence $bootReadings[$bootReadings.Count - 1].Evidence); zie de sectie 'Opstartbewijs zonder agent' hieronder.")
    }
    $lines.Add("  - Test-VM verwijderd: $(if ($Result.Deleted) { 'ja' } else { 'nee, de opruimstap van de run doet dat' })")
    return @($lines)
}
