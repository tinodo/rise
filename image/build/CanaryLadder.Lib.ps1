Set-StrictMode -Version Latest

# De HERSTEL- EN DIAGNOSELADDER van de kanarie. Aanleiding: op de eerste VM van een nieuwe versie in een volle bouw (51655616492 voor 2026.12.4, 51757393965 voor 2026.12.5) handhaafde AppLocker NIET: de kanarie
# (EnforcementCanary.Lib.ps1) werd in 12 minuten nooit geblokkeerd, terwijl AppIDSvc draaide, de driver appid draaide en het effectieve beleid Exe Enabled was. In de gewone testruns op een bestaande versie handhaafde AppLocker
# wel. Een falende VM moet ons daarom vertellen wat het WEL herstelt. Alleen als de kanarie na het hele venster nooit blokkeerde (Get-CanaryOutcome: Kind never) doet de pipeline op die wegwerp test-VM, in vier stappen, met na
# elke stap een korte kanarie (elke 15 s, hoogstens 90 s; na de herstart 180 s) en per stap het resultaat:
#   1. de staat lezen (alleen lezen; runcommand\Run-CanaryLadder.ps1, de delen service, policy en grouppolicy): sc.exe queryex en qc van appidsvc en appid, de AppLocker-gebeurtenissen 8000 tot en met 8007 en 4001 tot en met 4004 sinds het
#      opstarten, de sleutels Srp\Gp (alleen namen en aantallen) en SrpV2 (per collectie EnforcementMode en aantal regels), het effectieve beleid per collectie, de bestanden Registry.pol en C:\Windows\System32\AppLocker, en het
#      groepsbeleid van de machine (de dienst gpsvc, de gebeurtenissen van het groepsbeleid, de inhoud van Registry.pol en gpt.ini: alleen namen en aantallen; de beleidslaag van het image of de volgorde met gpsvc kan meespelen);
#   2. sc.exe stop appidsvc en sc.exe start appidsvc (het deel appidsvc: de afsluitcodes, of de dienst weer draait, de PID voor en na en of er een nieuwe 8001 kwam);
#   3. gpupdate /target:computer /force (het deel gpupdate);
#   4. een herstart van de VM door de pipeline (Azure restart, zoals de bestaande stap), daarna een kanarie van 3 minuten.
# Het beleid verandert de ladder nooit: alleen de dienst herstarten, gpupdate en de herstart. Wat in een gewone, goede run gebeurt, verandert niet: zonder de uitkomst never draait er niets van dit alles.
# PLAATS IN DE TEST (afgeweken van 'direct na het venster', met reden): stap 1 (alleen lezen) staat direct na de kanarie, zodat de staat zo dicht mogelijk bij het falen is gelezen (Invoke-EarlyCanaryStep in
# AcceptanceRounds.Lib.ps1; het resultaat staat in Early.Ladder). De stappen 2 tot 4 veranderen iets op de VM en draaien daarom aan het EINDE van de test (Invoke-CanaryLadder, na de late ronde van de aanvalstest, de lagen en
# de eindstand): de late ronde is de officiele uitkomst en een herstart van de dienst, gpupdate of een herstart van de VM zou die ronde laten slagen op een VM die niet handhaafde. De kanarie aan het einde (de baseline van
# stap 1) zegt of de handhaving in de tussentijd vanzelf is hersteld; zo ja, dan is er niets te herstellen en blijven de stappen 2 tot 4 achterwege.
# De ladder gooit nooit een fout, laat de test niet mislukken en verandert de uitkomst niet; wat niet gemeten is, staat als NIET gemeten in de sectie 'Herstelladder van de kanarie'. Elke Run Command loopt door de bewaker
# van de VM: zodra die opgeeft (de agent antwoordt niet), gaat de ladder niet verder.

$script:LadderScriptName = 'Run-CanaryLadder.ps1'
# De korte kanaries: een venster van 90 seconden met een poging elke 15 seconden, zonder uitloop; na de herstart 180 seconden.
$script:LadderCanarySeconds = 90
$script:LadderCanaryInterval = 15
$script:LadderRestartCanarySeconds = 180
# Een deel van het script (Run Command): de harde limiet, het aantal pogingen (alleen de delen die lezen worden herhaald; een deel dat iets doet, draait een keer) en de pauze ertussen.
$script:LadderPartTimeoutSeconds = 300
$script:LadderReadAttempts = 2
$script:LadderRetrySeconds = 10
# Na de herstart de eerste Run Command nog een keer proberen: de agent meldt Ready iets voor hij Run Commands uitvoert.
$script:LadderRestartRetrySeconds = 30
# Zo veel minuten moeten er in de stap nog over zijn om te beginnen, en per stap (de duur van een stap is een schatting, NIET gemeten: een Run Command kost ongeveer een halve minuut aan overhead).
$script:LadderMinimumMinutes = 12
$script:LadderStepMinimumMinutes = @{ 1 = 4; 2 = 8; 3 = 8; 4 = 15 }
$script:LadderStepName = @{ 1 = 'de staat lezen'; 2 = 'sc.exe stop en start appidsvc'; 3 = 'gpupdate /target:computer /force'; 4 = 'herstart van de VM door de pipeline' }
$script:LadderLineLength = 480
$script:LadderMaxBlockLines = 70

# De uitvoer van een deel van het script: de regels (gemaskeerd, ASCII, ingekort) en de resultaatregel RISE-LADDER {...}. Geldig is een resultaatregel met ok true, het gevraagde deel en limited (een bool). Truncated is
# waar als 'LADDER begin <deel>' ontbreekt: Run Command geeft hoogstens 4096 tekens terug en houdt dan het EINDE over.
function ConvertFrom-LadderOutput {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text,

        [Parameter(Mandatory)]
        [string] $Part
    )

    $data = $null
    $begin = $false
    $body = [System.Collections.Generic.List[string]]::new()
    foreach ($line in @([string] $Text -split "`r?`n")) {
        $match = [regex]::Match($line, '^RISE-LADDER (\{.*\})\s*$')
        if ($match.Success) {
            try { $data = $match.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop } catch { $data = $null }
        }
        elseif ($line.Trim() -ceq "LADDER begin $Part") {
            $begin = $true
        }
        elseif ($line.Trim()) {
            $body.Add((ConvertTo-DiagnoseLine -Text $line -MaxLength $script:LadderLineLength))
        }
    }
    $valid = $false
    if ($null -ne $data) {
        $valid = ((Get-OptionalProperty -InputObject $data -Name 'ok' -Default $false) -eq $true) -and (([string] (Get-OptionalProperty -InputObject $data -Name 'part' -Default '')) -ceq $Part) -and ((Get-OptionalProperty -InputObject $data -Name 'limited' -Default $null) -is [bool])
    }
    return [pscustomobject]@{ Valid = $valid; Data = $(if ($valid) { $data } else { $null }); Lines = @($body); Truncated = (-not $begin) }
}

# Een deel dat niet is gelezen: dezelfde vorm als het resultaat van Read-LadderPart.
function New-LadderPart {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Part,

        [bool] $Attempted = $false,

        [bool] $Skipped = $false,

        [string] $Detail = ''
    )

    return [pscustomobject]@{ Part = $Part; Attempted = $Attempted; Ok = $false; Skipped = $Skipped; Detail = $Detail; Data = $null; Lines = @(); StartedUtc = $null; FinishedUtc = $null }
}

# Een deel van het script op de VM draaien (Run Command, het voorvoegsel $RiseLadderPart). Geeft altijd een object; Ok zegt of de VM antwoordde met een geldige resultaatregel en Detail waarom niet. Skipped is waar als
# de bewaker van de VM opgaf (de agent antwoordt niet): dan is er niets aangeroepen. Gooit niet.
function Read-LadderPart {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [string] $Part,

        [Parameter(Mandatory)]
        [string] $Description,

        [int] $Attempts = 1
    )

    $state = New-LadderPart -Part $Part -Attempted $true
    try {
        $state.StartedUtc = & $Session.Clock
        $text = "`$RiseLadderPart = '$Part'`n" + (Get-LayersScriptText -Name $script:LadderScriptName -TrimIndent)
        for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
            if ($attempt -gt 1) { & $Session.Sleep $script:LadderRetrySeconds }
            $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
                -ScriptText $text -Description $Description -TimeoutSeconds $script:LadderPartTimeoutSeconds
            if (-not $run.Success) {
                $state.Detail = "de Run Command mislukte: $($run.Detail)"
                if ((Get-OptionalProperty -InputObject $run -Name 'Skipped' -Default $false) -eq $true) { $state.Skipped = $true; break }
                continue
            }
            $parsed = ConvertFrom-LadderOutput -Text $run.StdOut -Part $Part
            $state.Lines = @($parsed.Lines)
            if (-not $parsed.Valid) {
                $state.Detail = "geen geldige resultaatregel RISE-LADDER voor het deel $Part (uitvoer: $(Get-OutputShape -Text $run.StdOut); de tekst zelf wordt niet getoond)$(if ($parsed.Truncated -and $run.StdOut.Length -ge 4000) { '; Run Command geeft hoogstens 4096 tekens terug en de uitvoer was afgekapt' } else { '' })"
                continue
            }
            $state.Ok = $true
            $state.Detail = ''
            $state.Data = $parsed.Data
            break
        }
        $state.FinishedUtc = & $Session.Clock
    }
    catch {
        $state.Ok = $false
        $state.Detail = "het lezen brak af: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)"
    }
    return $state
}

# Is de ladder nodig? Alleen als de kanarie na het hele venster nooit blokkeerde (Kind never). Een kanarie die niet draaide, overgeslagen is, geen oordeel gaf (fails) of wel blokkeerde, laat de ladder achterwege.
function Test-CanaryLadderTriggered {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Early
    )

    if ($null -eq $Early) { return $false }
    $canary = Get-OptionalProperty -InputObject $Early -Name 'Canary' -Default $null
    if ($null -eq $canary) { return $false }
    return ((Get-CanaryOutcome -Canary $canary).Kind -eq 'never')
}

# Stap 1, het lezen: de delen service, policy en grouppolicy, direct na de kanarie (alleen lezen, dus de late ronde van de aanvalstest merkt er niets van). Geeft altijd een object (Parts); gooit niet. Antwoordt de agent niet
# (de bewaker gaf op), dan worden de overige delen overgeslagen.
function Invoke-CanaryLadderRead {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $read = [pscustomobject]@{ Attempted = $true; Detail = ''; StartedUtc = $null; FinishedUtc = $null; Parts = @() }
    try {
        $read.StartedUtc = & $Session.Clock
        $parts = [System.Collections.Generic.List[object]]::new()
        $gaveUp = $false
        foreach ($name in 'service', 'policy', 'grouppolicy') {
            if ($gaveUp) {
                $parts.Add((New-LadderPart -Part $name -Skipped $true -Detail 'overgeslagen: de bewaker van de VM gaf op (de agent antwoordt niet)'))
                continue
            }
            $item = Read-LadderPart -Session $Session -Part $name -Description "herstelladder stap 1: de staat lezen ($name)" -Attempts $script:LadderReadAttempts
            $parts.Add($item)
            if ($item.Skipped) { $gaveUp = $true }
        }
        $read.Parts = @($parts)
        $read.FinishedUtc = & $Session.Clock
    }
    catch {
        $read.Detail = "het lezen brak af: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)"
    }
    return $read
}

# Een stap van de ladder: wat er gedaan is staat in Part (een deel van het script) of in Restart, de kanarie erna in Canary, en waarom een stap niet is uitgevoerd in Skipped.
function New-LadderStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [int] $Number
    )

    return [pscustomobject]@{
        Number = $Number; Name = [string] $script:LadderStepName[$Number]; Skipped = ''; Detail = ''; Executed = $false; Part = $null; Restart = $null; Canary = $null
        StartedUtc = $null; FinishedUtc = $null
    }
}

# De uitkomst van de kanarie van een stap (blocked, never, fails, failed, skipped of none) en een zin.
function Get-LadderStepOutcome {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Step
    )

    if ($Step.Skipped) { return [pscustomobject]@{ Kind = 'skipped'; Text = "NIET uitgevoerd: $($Step.Skipped)" } }
    if ($null -eq $Step.Canary) { return [pscustomobject]@{ Kind = 'none'; Text = "NIET gemeten: er is geen kanarie gedraaid$(if ($Step.Detail) { " ($($Step.Detail))" } else { '' })" } }
    $outcome = Get-CanaryOutcome -Canary $Step.Canary
    $attempts = [int] (Get-OptionalProperty -InputObject $Step.Canary -Name 'Attempts' -Default 0)
    $window = [int] (Get-OptionalProperty -InputObject $Step.Canary -Name 'Seconds' -Default 0)
    switch ($outcome.Kind) {
        'blocked' {
            $atBoot = [int] (Get-OptionalProperty -InputObject $Step.Canary -Name 'BlockedAt' -Default -1)
            return [pscustomobject]@{ Kind = 'blocked'; Text = "**geblokkeerd** bij poging $attempts$(if ($atBoot -ge 0) { ", $atBoot s na het opstarten" })" }
        }
        'never' { return [pscustomobject]@{ Kind = 'never'; Text = "niet geblokkeerd ($attempts pogingen in $window s)" } }
        'fails' { return [pscustomobject]@{ Kind = 'fails'; Text = "niet te beoordelen: de starten van de kanarie mislukten met een andere fout dan 1260 (NIET gemeten)" } }
        default { return [pscustomobject]@{ Kind = [string] $outcome.Kind; Text = "NIET gemeten: $($outcome.Text)" } }
    }
}

# De afsluitcodes van een stap voor de tabel.
function Get-LadderStepCodeText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Step
    )

    if ($Step.Skipped) { return '-' }
    if ($Step.Number -eq 1) { return 'geen opdracht' }
    if ($Step.Number -eq 4) {
        if ($null -eq $Step.Restart) { return '-' }
        return "az vm restart: $(if ($Step.Restart.Ok) { 'gelukt' } else { 'MISLUKT' }); VM-agent Ready: $(if ($Step.Restart.Ready) { "ja na $($Step.Restart.WaitedSeconds) s" } else { 'NIET binnen de tijd' })"
    }
    $part = $Step.Part
    if ($null -eq $part -or -not $part.Ok) { return 'NIET vastgesteld: het script gaf geen geldig antwoord' }
    if ($Step.Number -eq 2) {
        return "sc stop: $(Get-OptionalProperty -InputObject $part.Data -Name 'stopExit' -Default '?'); sc start: $(Get-OptionalProperty -InputObject $part.Data -Name 'startExit' -Default '?'); gestopt: $(Get-OptionalProperty -InputObject $part.Data -Name 'stopped' -Default '?'); draait: $(Get-OptionalProperty -InputObject $part.Data -Name 'running' -Default '?'); PID $(Get-OptionalProperty -InputObject $part.Data -Name 'pidBefore' -Default '?') naar $(Get-OptionalProperty -InputObject $part.Data -Name 'pidAfter' -Default '?'); nieuwe 8001: $(Get-OptionalProperty -InputObject $part.Data -Name 'reloads' -Default '?')"
    }
    return "gpupdate: $(Get-OptionalProperty -InputObject $part.Data -Name 'exit' -Default '?') in $(Get-OptionalProperty -InputObject $part.Data -Name 'seconds' -Default '?') s; nieuwe 8001: $(Get-OptionalProperty -InputObject $part.Data -Name 'reloads' -Default '?')"
}

# Een kanarie van een stap draaien (met een tweede poging als ze niet draaide en de bewaker niet opgaf: de agent meldt na een herstart Ready iets voor hij Run Commands uitvoert).
function Invoke-LadderCanary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [int] $Seconds,

        [bool] $Retry = $false
    )

    $canary = Invoke-EnforcementCanary -Session $Session -Seconds $Seconds -IntervalSeconds $script:LadderCanaryInterval
    if ($Retry -and $canary.Attempted -and -not $canary.Ok -and -not (Get-OptionalProperty -InputObject $canary -Name 'RunSkipped' -Default $false)) {
        & $Session.Sleep $script:LadderRestartRetrySeconds
        $canary = Invoke-EnforcementCanary -Session $Session -Seconds $Seconds -IntervalSeconds $script:LadderCanaryInterval
    }
    return $canary
}

# De stappen 2 tot 4 en de kanaries (Early is $result.Early: de staat van stap 1 staat in Early.Ladder). Geeft $null als de kanarie niet 'never' was (dan is er niets te herstellen). Anders een object met Steps, FirstRepair (het
# nummer van de eerste stap waarna de kanarie blokkeerde; 0 als geen) en Skipped (waarom er geen stappen draaiden). Gooit niet.
function Invoke-CanaryLadder {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [AllowNull()]
        [object] $Early = $null,

        [string] $SkipReason = ''
    )

    if (-not (Test-CanaryLadderTriggered -Early $Early)) { return $null }
    $ladder = [pscustomobject]@{
        Attempted = $true; Triggered = $true; Skipped = ''; Detail = ''; Read = (Get-OptionalProperty -InputObject $Early -Name 'Ladder' -Default $null)
        Steps = @(); FirstRepair = 0; StartedUtc = $null; FinishedUtc = $null
    }
    if ($SkipReason) {
        $ladder.Skipped = $SkipReason
        return $ladder
    }
    try {
        $ladder.StartedUtc = & $Session.Clock
        $remaining = Get-RunRemainingMinutes -Clock $Session.Clock
        if ($null -ne $remaining -and $remaining -lt $script:LadderMinimumMinutes) {
            $ladder.Skipped = "er zijn nog maar $([int] [math]::Floor([math]::Max(0, $remaining))) minuten over in deze stap en de herstelladder begint pas bij minstens $($script:LadderMinimumMinutes)"
            return $ladder
        }
        $steps = [System.Collections.Generic.List[object]]::new()
        $stop = ''
        foreach ($number in 1..4) {
            $step = New-LadderStep -Number $number
            $steps.Add($step)
            if ($stop) { $step.Skipped = $stop; continue }
            $remaining = Get-RunRemainingMinutes -Clock $Session.Clock
            $needed = [int] $script:LadderStepMinimumMinutes[$number]
            if ($null -ne $remaining -and $remaining -lt $needed) {
                $stop = "er zijn nog maar $([int] [math]::Floor([math]::Max(0, $remaining))) minuten over in deze stap en stap $number heeft er minstens $needed nodig"
                $step.Skipped = $stop
                continue
            }
            $step.StartedUtc = & $Session.Clock
            try {
                $seconds = $script:LadderCanarySeconds
                $retry = $false
                $runCanary = $true
                if ($number -in 2, 3) {
                    $partName = $(if ($number -eq 2) { 'appidsvc' } else { 'gpupdate' })
                    $step.Part = Read-LadderPart -Session $Session -Part $partName -Description "herstelladder stap ${number}: $($step.Name)" -Attempts 1
                    $step.Executed = $step.Part.Ok
                    if ($step.Part.Skipped) { $stop = 'de bewaker van de VM gaf op (de agent antwoordt niet)'; $step.Detail = $step.Part.Detail; $runCanary = $false }
                }
                elseif ($number -eq 4) {
                    $seconds = $script:LadderRestartCanarySeconds
                    $retry = $true
                    $restartState = [pscustomobject]@{ Ok = $false; Ready = $false; WaitedSeconds = 0; Detail = '' }
                    $step.Restart = $restartState
                    $restart = Restart-AzTestVm -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName
                    $restartState.Ok = [bool] $restart.Success
                    if (-not $restart.Success) {
                        $restartState.Detail = "de herstart mislukte: $($restart.SafeError)"
                        $step.Detail = $restartState.Detail
                        $runCanary = $false
                    }
                    else {
                        $again = Wait-AzVmAgentReady -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -Sleep $Session.Sleep -Clock $Session.Clock
                        $restartState.Ready = [bool] $again.Ready
                        $restartState.WaitedSeconds = [int] (Get-OptionalProperty -InputObject $again -Name 'WaitedSeconds' -Default 0)
                        $step.Executed = $true
                        if (-not $again.Ready) {
                            $restartState.Detail = "de VM-agent was na de herstart niet Ready binnen $($script:AgentTimeoutMinutes) minuten"
                            $step.Detail = $restartState.Detail
                            $runCanary = $false
                        }
                    }
                }
                if ($runCanary) {
                    $step.Canary = Invoke-LadderCanary -Session $Session -Seconds $seconds -Retry $retry
                    if ((Get-OptionalProperty -InputObject $step.Canary -Name 'RunSkipped' -Default $false) -eq $true) { $stop = 'de bewaker van de VM gaf op (de agent antwoordt niet)' }
                }
            }
            catch {
                $step.Detail = "de stap brak af: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)"
                $stop = "stap $number brak af ($(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 200))"
            }
            $step.FinishedUtc = & $Session.Clock
            if ($number -eq 1 -and $null -ne $step.Canary -and (Get-LadderStepOutcome -Step $step).Kind -eq 'blocked') {
                # AppLocker handhaaft aan het einde van de test al: er is niets te herstellen, en de stappen 2 tot 4 zouden niets meer zeggen.
                $stop = 'AppLocker blokkeerde bij de kanarie van stap 1 al zonder ingreep: er is niets te herstellen'
            }
        }
        $ladder.Steps = @($steps)
        foreach ($step in $steps) {
            if ($ladder.FirstRepair -eq 0 -and (Get-LadderStepOutcome -Step $step).Kind -eq 'blocked') { $ladder.FirstRepair = [int] $step.Number }
        }
        $ladder.FinishedUtc = & $Session.Clock
    }
    catch {
        $ladder.Detail = "de herstelladder brak af: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)"
        if ($null -ne $steps) { $ladder.Steps = @($steps) }
    }
    return $ladder
}

# De ladder van een test-VM uit zijn resultaat: Result.Ladder (stappen 2 tot 4 en de kanaries) met de staat van stap 1 uit Result.Early.Ladder. Is alleen de staat gelezen (de test brak eerder af of de herstelstappen draaiden
# niet), dan is dat het resultaat met Skipped. $null als de ladder niet aan de orde was. Gooit niet.
function Get-CanaryLadderView {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Result
    )

    if ($null -eq $Result) { return $null }
    $ladder = Get-OptionalProperty -InputObject $Result -Name 'Ladder' -Default $null
    if ($null -ne $ladder) { return $ladder }
    $early = Get-OptionalProperty -InputObject $Result -Name 'Early' -Default $null
    $read = Get-OptionalProperty -InputObject $early -Name 'Ladder' -Default $null
    if ($null -eq $read) { return $null }
    return [pscustomobject]@{
        Attempted = $true; Triggered = $true; Skipped = 'de stappen 2 tot 4 zijn niet gedraaid: de test brak af voor het einde of de ladder kwam niet aan bod'; Detail = ''; Read = $read
        Steps = @(); FirstRepair = 0; StartedUtc = $null; FinishedUtc = $null
    }
}

# De uitkomst van de ladder in een zin: wanneer AppLocker voor het eerst blokkeerde, of dat geen enkele stap hielp, of waarom er niets is gemeten.
function Get-CanaryLadderConclusion {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Ladder
    )

    if ($null -eq $Ladder) { return 'niet gedraaid' }
    $steps = @(Get-OptionalProperty -InputObject $Ladder -Name 'Steps' -Default @())
    $skipped = [string] (Get-OptionalProperty -InputObject $Ladder -Name 'Skipped' -Default '')
    $detail = [string] (Get-OptionalProperty -InputObject $Ladder -Name 'Detail' -Default '')
    if ($steps.Count -eq 0) {
        return "alleen de staat is gelezen (stap 1); de stappen 2 tot 4 zijn NIET gedraaid: $(if ($skipped) { $skipped } elseif ($detail) { $detail } else { 'geen reden bekend' })"
    }
    $first = [int] (Get-OptionalProperty -InputObject $Ladder -Name 'FirstRepair' -Default 0)
    if ($first -eq 1) { return 'AppLocker blokkeerde aan het einde van de test bij de kanarie van stap 1 al zonder ingreep: de handhaving herstelde zich vanzelf in de tijd tussen de kanarie en het einde van de test; de stappen 2 tot 4 zijn niet nodig en niet gedraaid' }
    if ($first -gt 1) {
        $name = $script:LadderStepName[$first]
        return "het eerste herstel kwam na stap ${first} ($name): de kanaries na de stappen daarvoor werden niet geblokkeerd, de kanarie na stap $first wel"
    }
    $unmeasured = @($steps | Where-Object { (Get-LadderStepOutcome -Step $_).Kind -notin 'never', 'blocked', 'fails' })
    if ($unmeasured.Count -eq 0) { return 'geen enkele stap herstelde de handhaving: de kanarie werd na elke stap (ook na de herstart van de VM) niet geblokkeerd' }
    return "geen herstel vastgesteld, maar $($unmeasured.Count) van de $($steps.Count) stappen zijn niet (volledig) gemeten: $(@($unmeasured | ForEach-Object { "stap $($_.Number)" }) -join ', ')"
}

# Een korte zin voor de regel van de test-VM.
function Get-CanaryLadderStatusText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Ladder
    )

    return (Get-CanaryLadderConclusion -Ladder $Ladder)
}

# De waarschuwing voor de lijst van de test-VM (de ladder laat de test nooit mislukken).
function Get-CanaryLadderWarning {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Result
    )

    $ladder = Get-CanaryLadderView -Result $Result
    if ($null -eq $ladder) { return @() }
    return @("Herstelladder van de kanarie (AppLocker handhaafde op deze test-VM in de kanarie niet): $(Get-CanaryLadderConclusion -Ladder $ladder). Zie de sectie 'Herstelladder van de kanarie'.")
}

# De regels van een deel in een codeblok (gemaskeerd en ingekort; hoogstens LadderMaxBlockLines regels).
function Add-LadderBlock {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[string]] $Lines,

        [Parameter(Mandatory)]
        [string] $Title,

        [AllowNull()]
        [object] $Part
    )

    $Lines.Add($Title)
    $Lines.Add('')
    if ($null -eq $Part -or (Get-OptionalProperty -InputObject $Part -Name 'Attempted' -Default $false) -ne $true) {
        $Lines.Add("- NIET gemeten: $(if ($null -ne $Part -and [string] (Get-OptionalProperty -InputObject $Part -Name 'Detail' -Default '')) { $Part.Detail } else { 'dit deel is niet gedraaid' }).")
        $Lines.Add('')
        return
    }
    $partLines = @(Get-OptionalProperty -InputObject $Part -Name 'Lines' -Default @())
    if ($partLines.Count -eq 0) {
        $Lines.Add("- NIET gemeten: $(if ([string] (Get-OptionalProperty -InputObject $Part -Name 'Detail' -Default '')) { $Part.Detail } else { 'het script gaf geen regels' }).")
        $Lines.Add('')
        return
    }
    $Lines.Add('```text')
    $shown = 0
    foreach ($line in $partLines) {
        if ($shown -ge $script:LadderMaxBlockLines) { break }
        $shown++
        $Lines.Add((ConvertTo-DiagnoseLine -Text $line -MaxLength $script:LadderLineLength))
    }
    if ($partLines.Count -gt $shown) { $Lines.Add("... nog $($partLines.Count - $shown) regels niet getoond") }
    $Lines.Add('```')
    if ([string] (Get-OptionalProperty -InputObject $Part -Name 'Detail' -Default '')) { $Lines.Add("- Let op: $($Part.Detail)") }
    $Lines.Add('')
}

# De sectie 'Herstelladder van de kanarie' voor een test-VM: wat de ladder deed, per stap wat is uitgevoerd, de afsluitcodes, of de kanarie erna blokkeerde en de staat van stap 1. Leeg als de ladder niet aan de orde was.
function Get-CanaryLadderSectionLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result
    )

    $ladder = Get-CanaryLadderView -Result $Result
    if ($null -eq $ladder) { return @() }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("#### Test-VM $($Result.Index) (gallery $($Result.Gallery), regio $($Result.Region))")
    $lines.Add('')
    $lines.Add("- Aanleiding: de kanarie (hoe snel na het opstarten handhaaft AppLocker) werd op deze test-VM in het hele venster nooit geblokkeerd: AppLocker handhaafde niet. De herstelladder zoekt uit wat het WEL herstelt, in vier stappen met na elke stap een korte kanarie ($($script:LadderCanarySeconds) s, een poging elke $($script:LadderCanaryInterval) s; na de herstart $($script:LadderRestartCanarySeconds) s). Hij draait alleen in deze situatie en alleen op de wegwerp test-VM; in een gewone, goede run verandert er niets.")
    $lines.Add("- Het beleid verandert de ladder nooit: alleen de dienst Application Identity herstarten (sc.exe stop en start), gpupdate /target:computer /force en een herstart van de VM door de pipeline. De ladder laat de test niet mislukken en verandert de uitkomst niet: de late ronde van de aanvalstest is de officiele uitkomst.")
    $lines.Add("- Plaats in de test: stap 1 (alleen lezen) direct na de kanarie, zodat de staat zo dicht mogelijk bij het falen is gelezen. De stappen 2 tot 4 veranderen iets op de VM en draaien daarom pas aan het EINDE van de test, na de late ronde van de aanvalstest, de lagen en de eindstand: anders zou de late ronde op een hersteld image draaien en de officiele uitkomst verbergen dat het image niet handhaafde. De kanarie van stap 1 (aan het einde, zonder ingreep) zegt of de handhaving in de tussentijd vanzelf is hersteld. Een blokkade na een latere stap zegt niets meer over die stap zelf als een eerdere stap al herstelde: alle stappen worden doorlopen zodat per stap bekend is wat hij deed, behalve als AppLocker al bij stap 1 blokkeert.")
    $lines.Add('- NIET gemeten voordat deze ladder draaide (het antwoord staat in de tabel): of Windows het stoppen van de beschermde dienst appidsvc toestaat (op een Windows 11-werkstation meldt sc qprotection voor appidsvc WINDOWS LIGHT: dat is daar gemeten, niet op de VM; het stoppen kan dus worden geweigerd), wat gpupdate met AppLocker doet, wat de gebeurtenissen 4001 tot en met 4004 zijn en of een herstart van de VM de handhaving herstelt.')
    $lines.Add('')
    $conclusion = Get-CanaryLadderConclusion -Ladder $ladder
    $steps = @(Get-OptionalProperty -InputObject $ladder -Name 'Steps' -Default @())
    if ($steps.Count -eq 0) {
        $lines.Add("- **Uitkomst: $conclusion.**")
        $lines.Add('')
    }
    else {
        $lines.Add('| Stap | Wat is uitgevoerd | Afsluitcode(s) en gevolg | Kanarie erna | Eerste blokkade |')
        $lines.Add('|---|---|---|---|---|')
        foreach ($step in $steps) {
            $outcome = Get-LadderStepOutcome -Step $step
            $what = $(if ($step.Skipped) { "$($step.Name) (NIET uitgevoerd)" } elseif ($step.Number -eq 1) { 'alleen lezen (de staat staat hieronder, gelezen direct na de kanarie) en aan het einde van de test een kanarie zonder ingreep' } elseif ($step.Executed) { $step.Name } else { "$($step.Name) (NIET vastgesteld dat hij is uitgevoerd)" })
            $first = $(if ($outcome.Kind -eq 'blocked') { 'ja' } elseif ($outcome.Kind -in 'never', 'fails') { 'nee' } else { '-' })
            $lines.Add("| $($step.Number) | $(ConvertTo-RoundCell $what 140) | $(ConvertTo-RoundCell (Get-LadderStepCodeText -Step $step) 240) | $(ConvertTo-RoundCell $outcome.Text 120) | $first |")
        }
        $lines.Add('')
        $lines.Add("- **Uitkomst: $conclusion.**")
        $lines.Add('')
    }
    $read = Get-OptionalProperty -InputObject $ladder -Name 'Read' -Default $null
    if ($null -eq $read) {
        $lines.Add('- De staat van stap 1 is NIET gemeten: de stap direct na de kanarie heeft geen resultaat.')
        $lines.Add('')
    }
    else {
        $parts = @(Get-OptionalProperty -InputObject $read -Name 'Parts' -Default @())
        $readDetail = [string] (Get-OptionalProperty -InputObject $read -Name 'Detail' -Default '')
        if ($readDetail) { $lines.Add("- Stap 1: $readDetail"); $lines.Add('') }
        $service = @($parts | Where-Object { $_.Part -eq 'service' })
        $policy = @($parts | Where-Object { $_.Part -eq 'policy' })
        $groupPolicy = @($parts | Where-Object { $_.Part -eq 'grouppolicy' })
        $lines.Add('Stap 1, de staat direct na de kanarie (alleen gelezen; gemaskeerd en ingekort; tijden UTC; +N s is het aantal seconden na het opstarten van Windows):')
        $lines.Add('')
        Add-LadderBlock -Lines $lines -Title 'De dienst, de driver en de AppLocker-gebeurtenissen:' -Part $(if ($service.Count -gt 0) { $service[0] } else { $null })
        Add-LadderBlock -Lines $lines -Title 'De registersleutels, het effectieve beleid en de bestanden:' -Part $(if ($policy.Count -gt 0) { $policy[0] } else { $null })
        Add-LadderBlock -Lines $lines -Title 'Het groepsbeleid van de machine (gpsvc, de gebeurtenissen van het groepsbeleid, de inhoud van Registry.pol en gpt.ini: alleen namen, aantallen en de eerste 8 tekens van de GUID''s van de extensies):' -Part $(if ($groupPolicy.Count -gt 0) { $groupPolicy[0] } else { $null })
    }
    foreach ($step in $steps) {
        if ($step.Number -notin 2, 3 -or $step.Skipped) { continue }
        Add-LadderBlock -Lines $lines -Title "Stap $($step.Number), $($step.Name): de uitvoer van het script op de VM:" -Part $step.Part
    }
    return @($lines)
}
