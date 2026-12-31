Set-StrictMode -Version Latest

# Het veiligheidsnet van een test-VM en de bewaking van een VM-agent die niet meer antwoordt. Aanleiding: in de test van 24 december 2026 (run 51529144442) kwam de
# eerste start van de test-VM voorbij het firewallplan en sloot daarna de firewall; vanaf dat moment was de Azure VM-agent niet meer bereikbaar (instance view: 'VM Agent
# is unresponsive'). Elke Run Command van de pipeline (de probe, de delen van de diagnose, de experimenten) bleef hangen of verliep na minuten, de pipeline kon de VM
# niet meer lezen en de run bleef ruim 75 minuten steken, zonder te zien welke stap de agent doodmaakte. Dit bestand heeft twee delen:
#   1. De bewaking (altijd aan): elke Run Command op de test-VM loopt via Invoke-AzVmRunCommand (PostBuild.Lib.ps1), dat hier een bewaker van de VM (Enter-VmGuard)
#      raadpleegt. De bewaker onthoudt sinds wanneer de aanroepen mislukken. Is de agent langer dan AgentGiveUpMinutes (10) onbereikbaar en loopt er geen veiligheidsnet,
#      dan geeft de bewaker op: elke volgende aanroep mislukt direct (zonder az aan te roepen) met 'agent onbereikbaar sinds <tijd>' en de laatste agentstatus uit de
#      instance view, en de wachtlus van de eerste start en de diagnose stoppen. Elke aanroep heeft daarnaast een harde tijdslimiet (RunCommandHardLimitSeconds), want
#      az heeft er zelf geen; zo kan een run nooit meer uren op een VM blijven wachten.
#   2. Het veiligheidsnet (alleen met postBuild.safetyNetMinutes): vlak na de VM-agent, en voor de extensie van de Entra-join, zet de pipeline met Run Command een
#      eenmalige taak op de test-VM (runcommand\Install-SafetyNet.ps1 en SafetyNet.ps1). Die taak schrijft N minuten later wat er op de VM te zien is naar
#      C:\RISE\state\safetynet.txt en stelt dan vast of de VM-agent gezond is (WaAppAgent.log van de laatste 3 minuten). Een GEZONDE agent: het net doet niets aan de
#      firewall (de test ziet de echte eindstand van het image en telt gewoon mee). Een ONGEZONDE agent: het herstelt de verbinding (de standaard voor uitgaand verkeer op
#      Allow), zodat de pipeline kan lezen. Tot N + 10 minuten na de installatie verdraagt de pipeline een VM die niet antwoordt (de wachtlus telt die tijd niet mee en
#      wacht met goedkope leesaanroepen van de instance view op de agent in plaats van met Run Commands die minuten duren), en daarna leest ze het bestand. Is de eerste start
#      klaar voor het net afgaat, dan haalt de pipeline het net weg (Disarm-SafetyNet.ps1): een net dat later afgaat, zou de firewall veranderen van een VM die nog wordt
#      getest. Een net dat WEL afging en de verbinding herstelde (of waarvan niet vast te stellen is wat het deed), maakt de VM niet meer representatief: de test van de
#      versie telt dan nooit als geslaagd; een net dat afging en niets deed, laat de uitkomst zoals ze is.
# Het net wijzigt alleen de wegwerp test-VM van de run. Assert-ExperimentTarget (FirstBootDiagnose.Lib.ps1) bewaakt dat: alleen de resource group van de run (of de
# vaste bouwgroep) en een naam vm-risetest-N. De orchestrator verwijdert de VM altijd, en de opruimstap van de run ruimt wat dan nog staat.

$script:SafetyNetTaskName = 'RISE-TestSafetyNet'
$script:SafetyNetRestoreTaskName = 'RISE-TestSafetyNet-Restore'
$script:SafetyNetBodyScriptName = 'SafetyNet.ps1'
$script:SafetyNetInstallScriptName = 'Install-SafetyNet.ps1'
$script:SafetyNetDisarmScriptName = 'Disarm-SafetyNet.ps1'
$script:SafetyNetReadScriptName = 'Read-SafetyNet.ps1'
$script:SafetyNetMinMinutes = 5
$script:SafetyNetMaxMinutes = 30
# Tot zoveel minuten na de installatie van het net verdraagt de pipeline een VM die niet antwoordt (N + 10), en zoveel wacht ze daarna hoogstens op het bestand.
$script:SafetyNetGraceMinutes = 10
$script:SafetyNetReadWaitMinutes = 10
$script:SafetyNetInstallAttempts = 2
$script:SafetyNetInstallRetrySeconds = 20
$script:SafetyNetWaitPollSeconds = 30
$script:SafetyNetReadMaxParts = 14
$script:SafetyNetReadMaxLines = 320
# Een bestand dat nog niet is afgesloten (geen EINDE) maar al zo lang niet is bijgewerkt, is van een script dat is afgebroken: dan leest de pipeline wat er staat.
$script:SafetyNetStaleSeconds = 180
$script:SafetyNetAuditValues = @('No Auditing', 'Success', 'Failure', 'Success and Failure')
# Is de agent zo lang onbereikbaar zonder dat een net loopt, dan geeft de pipeline op. Een Run Command heeft een harde tijdslimiet, want az heeft er zelf geen.
$script:AgentGiveUpMinutes = 10
$script:RunCommandHardLimitSeconds = 1200

# De bewaker van de test-VM die nu draait (een per keer: de teststap maakt de test-VM's een voor een). $null zonder test-VM.
$script:VmGuard = $null

function Format-UtcStamp {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [datetime] $Time
    )

    return $Time.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
}

# --- De bewaker van de VM ---

# De bewaker: wat de pipeline van de bereikbaarheid van de VM weet (Reach) en het veiligheidsnet (Net, of $null). Session heeft ResourceGroup, VmName, Clock en Sleep.
function New-VmGuard {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    return [pscustomobject]@{
        Session = $Session
        ResourceGroup = [string] $Session.ResourceGroup
        VmName = [string] $Session.VmName
        Clock = $Session.Clock
        Sleep = $Session.Sleep
        Reach = [pscustomobject]@{
            Since = $null
            Failures = 0
            TotalFailures = 0
            LastOkUtc = $null
            LastDetail = ''
            LastAgentText = ''
            ReadyAfterWaitUtc = $null
            ExcusedSeconds = [double] 0
            GaveUp = $false
            GaveUpUtc = $null
            GiveUpText = ''
            Episodes = [System.Collections.Generic.List[object]]::new()
        }
        Net = $null
        # De herstelknop van de gehandhaafde variant (AppControlVariant.Lib.ps1), of $null: zolang het venster loopt (tot het tijdstip van de knop plus de herstart) geeft de bewaker niet op.
        Variant = $null
        # Het logboek van de Run Commands van deze VM (omschrijving, of ze slaagde en wanneer) en markeringen daarin (een naam en het aantal aanroepen op dat moment): zo
        # telt de pipeline hoeveel stappen er slaagden nadat de firewall dicht was en na de herstart (EndState.Lib.ps1).
        Journal = [System.Collections.Generic.List[object]]::new()
        Marks = @{}
    }
}

function Enter-VmGuard {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $script:VmGuard = New-VmGuard -Session $Session
    return $script:VmGuard
}

function Exit-VmGuard {
    [CmdletBinding()]
    param()

    $script:VmGuard = $null
}

# Een Run Command in het logboek van de bewaker zetten: de omschrijving, of de aanroep slaagde (az slaagde en het antwoord had een StdOut), wanneer ze klaar was en hoe lang ze duurde in seconden (-1: niet bekend).
function Add-VmGuardJournal {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Guard,

        [Parameter(Mandatory)]
        [string] $Description,

        [Parameter(Mandatory)]
        [bool] $Success,

        [double] $Seconds = -1
    )

    $Guard.Journal.Add([pscustomobject]@{ Description = $Description; Success = $Success; Time = (& $Guard.Clock); Seconds = $Seconds })
}

# Een markering in het logboek: alles wat erna komt, telt als 'na' die markering (bijvoorbeeld firewall-dicht en herstart).
function Set-VmGuardMark {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Guard,

        [Parameter(Mandatory)]
        [string] $Name
    )

    $Guard.Marks[$Name] = [int] $Guard.Journal.Count
}

# De Run Commands na een markering, of $null als die markering niet is gezet.
function Get-VmGuardJournalAfter {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Guard,

        [Parameter(Mandatory)]
        [string] $Mark
    )

    if (-not $Guard.Marks.ContainsKey($Mark)) {
        return $null
    }
    # De komma houdt een lege lijst een lege lijst (zonder haar zou de functie niets teruggeven en leest de aanroeper $null: 'markering niet gezet').
    return , @($Guard.Journal | Select-Object -Skip ([int] $Guard.Marks[$Mark]))
}

# De eerste Run Command van de VM die slaagde: wat het was, wanneer ze klaar was (seconden na het begin van de uitrol, op de klok van de runner) en hoe lang de aanroep duurde (DurationSeconds, -1: niet bekend).
# $null zonder bewaker, zonder begin van de uitrol of zonder een geslaagde aanroep. Het verschil met het einde van vm-maken is de wachttijd op de VM-agent plus de aanroep zelf (StartEvidence.Lib.ps1).
function Get-VmGuardFirstSuccess {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Guard,

        [AllowNull()]
        [object] $DeployStarted
    )

    if ($null -eq $Guard -or $DeployStarted -isnot [datetime]) { return $null }
    $entry = @($Guard.Journal | Where-Object { $_.Success -eq $true }) | Select-Object -First 1
    if ($null -eq $entry) { return $null }
    $duration = [double] (Get-OptionalProperty -InputObject $entry -Name 'Seconds' -Default -1)
    return [pscustomobject]@{
        Description = [string] $entry.Description
        AfterSeconds = [int] [math]::Round(($entry.Time - $DeployStarted).TotalSeconds)
        DurationSeconds = $duration
    }
}

# De bewaker als hij bij deze VM hoort, anders $null: een Run Command op een andere VM (of zonder test-VM) wordt niet bewaakt en niet gevolgd.
function Get-VmGuardFor {
    [CmdletBinding()]
    param(
        [string] $ResourceGroup,

        [string] $VmName
    )

    $guard = $script:VmGuard
    if ($null -ne $guard -and $guard.ResourceGroup -eq $ResourceGroup -and $guard.VmName -eq $VmName) {
        return $guard
    }
    return $null
}

# Heeft de bewaker opgegeven? Dan is de agent te lang onbereikbaar en doet de pipeline niets meer met Run Command op deze VM.
function Test-VmGuardGaveUp {
    [CmdletBinding()]
    param()

    $guard = $script:VmGuard
    return ($null -ne $guard -and $guard.Reach.GaveUp)
}

function Get-VmGuardGiveUpText {
    [CmdletBinding()]
    param()

    $guard = $script:VmGuard
    if ($null -eq $guard) { return '' }
    return [string] $guard.Reach.GiveUpText
}

# De status van de VM-agent uit de instance view, als kort woord (Ready, Not Ready of onbekend). Een goedkope aanroep, geen Run Command.
function Get-AzVmAgentStatusText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $VmName
    )

    $answer = Invoke-AzSafe -Arguments @('vm', 'get-instance-view', '--resource-group', $ResourceGroup, '--name', $VmName,
        '--query', 'instanceView.vmAgent.statuses[0].displayStatus', '--output', 'tsv') `
        -AllowFailure -Quiet -Description 'status van de VM-agent lezen'
    if (-not $answer.Success) { return 'onbekend' }
    $text = $answer.Raw.Trim()
    if (-not $text) { return 'onbekend' }
    return $text
}

# De laatste agentstatus uit de instance view met bericht en tijd, voor de melding dat de agent onbereikbaar is. Alleen de weergavestatus, het bericht (afgekapt en
# gemaskeerd) en het tijdstip van de status; een fout is geen reden om af te breken.
function Get-AzVmAgentInfoText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $VmName
    )

    $answer = Invoke-AzSafe -Arguments @('vm', 'get-instance-view', '--resource-group', $ResourceGroup, '--name', $VmName,
        '--query', 'instanceView.vmAgent.statuses[0]', '--output', 'json') `
        -AllowFailure -Quiet -Description 'status van de VM-agent lezen (met bericht)'
    if (-not $answer.Success) {
        return 'niet te lezen'
    }
    $status = $null
    try { $status = $answer.Raw | ConvertFrom-Json -ErrorAction Stop } catch { $status = $null }
    if ($null -eq $status -or $status -is [string]) {
        $plain = [string] $answer.Raw
        return $(if ($plain.Trim()) { ConvertTo-DiagnoseLine -Text $plain.Trim() -MaxLength 120 } else { 'niet te lezen' })
    }
    $display = [string] (Get-OptionalProperty -InputObject $status -Name 'displayStatus' -Default '')
    $message = [string] (Get-OptionalProperty -InputObject $status -Name 'message' -Default '')
    $time = [string] (Get-OptionalProperty -InputObject $status -Name 'time' -Default '')
    $parts = [System.Collections.Generic.List[string]]::new()
    $parts.Add($(if ($display) { ConvertTo-DiagnoseLine -Text $display -MaxLength 40 } else { 'status onbekend' }))
    if ($message) { $parts.Add((ConvertTo-DiagnoseLine -Text $message -MaxLength 120)) }
    if ($time) { $parts.Add("gemeld om $(ConvertTo-DiagnoseLine -Text $time -MaxLength 40)") }
    return ($parts -join '; ')
}

# Is het net aan het werk? Geplaatst, niet weggehaald en de tijd tot N + 10 minuten na de installatie is nog niet om.
function Test-SafetyNetPending {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Guard,

        [Parameter(Mandatory)]
        [datetime] $Now
    )

    $net = $Guard.Net
    if ($null -eq $net -or -not $net.Installed -or $net.Disarmed) {
        return $false
    }
    return ($Now -lt $net.GraceUntilUtc)
}

# De herstelknop van de gehandhaafde variant (AppControlVariant.Lib.ps1) is geplaatst: de bewaker wacht op de VM tot het tijdstip van de knop plus de herstart (RecoveryUtc en MarginMinutes), want een
# gehandhaafde verbodsbasis kan de VM-agent breken en de knop herstelt hem dan. Clear-VmGuardVariant haalt het weg (de knop is weg, afgegaan of niet meer nodig).
function Set-VmGuardVariant {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Guard,

        [Parameter(Mandatory)]
        [datetime] $RecoveryUtc,

        [int] $MarginMinutes = 12
    )

    $Guard.Variant = [pscustomobject]@{ RecoveryUtc = $RecoveryUtc; GraceUntilUtc = $RecoveryUtc.AddMinutes($MarginMinutes); Cleared = $false }
}

function Clear-VmGuardVariant {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Guard
    )

    if ($null -ne $Guard.Variant) { $Guard.Variant.Cleared = $true }
}

function Test-VmGuardVariantPending {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Guard,

        [Parameter(Mandatory)]
        [datetime] $Now
    )

    $variant = $Guard.Variant
    if ($null -eq $variant -or $variant.Cleared) { return $false }
    return ($Now -lt $variant.GraceUntilUtc)
}

# Wacht de bewaker nu op de VM (het veiligheidsnet of de herstelknop van de variant loopt)? Geeft $null, of Until (het laatste tijdstip waarop de bewaker nog wacht) en What (wat er loopt, in woorden).
function Get-VmGuardPending {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Guard,

        [Parameter(Mandatory)]
        [datetime] $Now
    )

    $net = Test-SafetyNetPending -Guard $Guard -Now $Now
    $variant = Test-VmGuardVariantPending -Guard $Guard -Now $Now
    if (-not $net -and -not $variant) { return $null }
    $until = $(if ($net) { [datetime] $Guard.Net.GraceUntilUtc } else { [datetime] $Guard.Variant.GraceUntilUtc })
    if ($net -and $variant -and ([datetime] $Guard.Variant.GraceUntilUtc) -gt $until) { $until = [datetime] $Guard.Variant.GraceUntilUtc }
    $what = $(if ($net -and $variant) { 'het veiligheidsnet en de herstelknop van de gehandhaafde variant lopen' } elseif ($net) { 'het veiligheidsnet loopt' } else { 'de herstelknop van de gehandhaafde variant loopt' })
    return [pscustomobject]@{ Until = $until; What = $what }
}

# De bewaker geeft op: de tekst die erbij hoort, met de laatste agentstatus uit de instance view.
function Set-VmGuardGaveUp {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Guard
    )

    $reach = $Guard.Reach
    $now = & $Guard.Clock
    $agent = Get-AzVmAgentInfoText -ResourceGroup $Guard.ResourceGroup -VmName $Guard.VmName
    $reach.LastAgentText = $agent
    $net = $Guard.Net
    $netText = 'er liep geen veiligheidsnet'
    if ($null -ne $net -and $net.Installed -and $net.Disarmed) {
        $netText = 'het veiligheidsnet was al weggehaald'
    }
    elseif ($null -ne $net -and $net.Installed) {
        $netText = "het veiligheidsnet ($($net.Minutes) minuten) is verlopen: N + $($script:SafetyNetGraceMinutes) minuten na de installatie kwam de agent niet terug"
    }
    $variant = $Guard.Variant
    if ($null -ne $variant -and -not $variant.Cleared) {
        $netText += "; de herstelknop van de gehandhaafde variant (tijdstip $(Format-UtcStamp -Time $variant.RecoveryUtc), venster tot $(Format-UtcStamp -Time $variant.GraceUntilUtc)) herstelde de agent niet"
    }
    $reach.GaveUp = $true
    $reach.GaveUpUtc = $now
    $reach.GiveUpText = "agent onbereikbaar sinds $(Format-UtcStamp -Time $reach.Since) (laatste agentstatus uit de instance view: $agent); sinds die tijd mislukten $($reach.Failures) aanroepen van Run Command en de pipeline wachtte $([int] ($now - $reach.Since).TotalMinutes) minuten; $netText, dus de VM is niet meer te lezen en er komen geen Run Commands meer"
    Write-SafeLine "VM-agent onbereikbaar: $($reach.GiveUpText)"
}

# Voor elke Run Command: wacht (alleen met een net dat nog loopt) tot de agent terug is, of beslis dat de pipeline opgeeft. Geeft GiveUp en Text. Zonder reeks mislukte
# aanroepen (Since is leeg) doet dit niets.
function Wait-VmGuardReady {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Guard
    )

    $reach = $Guard.Reach
    if ($reach.GaveUp) {
        return [pscustomobject]@{ GiveUp = $true; Text = [string] $reach.GiveUpText }
    }
    if ($null -eq $reach.Since) {
        return [pscustomobject]@{ GiveUp = $false; Text = '' }
    }
    $now = & $Guard.Clock
    $pending = Get-VmGuardPending -Guard $Guard -Now $now
    if ($null -ne $pending) {
        # De VM antwoordt niet en het net of de herstelknop loopt: wachten met leesaanroepen van de instance view (een paar seconden) in plaats van met Run Commands (minuten, en ze mislukken
        # toch). De tijd telt niet mee voor de tijdslimiet van de wachtlus van de aanroeper.
        $waitStart = $now
        $until = [datetime] $pending.Until
        $ready = $false
        Write-SafeLine "De VM antwoordt niet; $($pending.What) (tot $(Format-UtcStamp -Time $until)). Wachten op de VM-agent met leesaanroepen van de instance view."
        while ($true) {
            $status = Get-AzVmAgentStatusText -ResourceGroup $Guard.ResourceGroup -VmName $Guard.VmName
            $reach.LastAgentText = $status
            if ($status -eq 'Ready') {
                $ready = $true
                break
            }
            $now = & $Guard.Clock
            if ($now.AddSeconds($script:SafetyNetWaitPollSeconds) -ge $until) {
                break
            }
            $remaining = Get-RunRemainingMinutes -Clock $Guard.Clock
            if ($null -ne $remaining -and $remaining -lt 3) {
                break
            }
            & $Guard.Sleep $script:SafetyNetWaitPollSeconds
        }
        $waited = ((& $Guard.Clock) - $waitStart).TotalSeconds
        if ($waited -gt 0) { $reach.ExcusedSeconds += $waited }
        if ($ready) { $reach.ReadyAfterWaitUtc = & $Guard.Clock }
        Write-SafeLine "  gewacht: $([int] $waited) seconden; VM-agent $(if ($ready) { 'Ready' } else { 'niet Ready: ' + $reach.LastAgentText })."
        if ($ready) {
            return [pscustomobject]@{ GiveUp = $false; Text = '' }
        }
    }
    $now = & $Guard.Clock
    if (($now - $reach.Since).TotalMinutes -ge $script:AgentGiveUpMinutes) {
        Set-VmGuardGaveUp -Guard $Guard
        return [pscustomobject]@{ GiveUp = $true; Text = [string] $reach.GiveUpText }
    }
    return [pscustomobject]@{ GiveUp = $false; Text = '' }
}

# Na elke Run Command: bereikt (az slaagde, de VM antwoordde) wist de reeks, niet bereikt begint of verlengt hem.
function Register-VmGuardResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Guard,

        [Parameter(Mandatory)]
        [bool] $Reached,

        [Parameter(Mandatory)]
        [datetime] $Started,

        [string] $Detail = ''
    )

    $reach = $Guard.Reach
    $now = & $Guard.Clock
    if ($Reached) {
        if ($null -ne $reach.Since) {
            $reach.Episodes.Add([pscustomobject]@{ Since = $reach.Since; Until = $now; Failures = $reach.Failures })
        }
        $reach.Since = $null
        $reach.Failures = 0
        $reach.LastOkUtc = $now
        return
    }
    if ($null -eq $reach.Since) {
        $reach.Since = $Started
    }
    $reach.Failures++
    $reach.TotalFailures++
    $reach.LastDetail = $Detail
}

# Een zin voor de melding dat de wachttijd van de eerste start om is, als de VM op dat moment niet antwoordde: sinds wanneer, hoeveel aanroepen er mislukten en wat de
# pipeline daarna doet. Leeg als de VM antwoordde (of er geen bewaker is).
function Get-VmSilenceNote {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Guard
    )

    if ($null -eq $Guard -or $null -eq $Guard.Reach.Since) {
        return ''
    }
    $reach = $Guard.Reach
    $net = $Guard.Net
    $after = if ($null -ne $net -and $net.Installed -and -not $net.Disarmed) { "het veiligheidsnet loopt tot $(Format-UtcStamp -Time $net.GraceUntilUtc)" } else { "is de VM-agent $($script:AgentGiveUpMinutes) minuten onbereikbaar zonder veiligheidsnet, dan geeft de pipeline op en slaat ze de rest van de diagnose over" }
    return " De VM-agent antwoordde niet meer sinds $(Format-UtcStamp -Time $reach.Since) ($($reach.Failures) aanroepen van Run Command mislukten sinds die tijd); $after."
}

# De melding bij een VM die de pipeline niet meer kan lezen, voor de fout van de test-VM en de sectie Diagnose eerste start.
function Get-AgentUnreachableFailure {
    [CmdletBinding()]
    param()

    $text = Get-VmGuardGiveUpText
    if (-not $text) { return 'De VM-agent van de test-VM is onbereikbaar.' }
    return "De VM-agent van de test-VM is onbereikbaar: $text."
}

# --- Het veiligheidsnet ---

function New-SafetyNetState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [int] $Minutes
    )

    return [pscustomobject]@{
        Minutes = $Minutes
        Installed = $false
        InstallDetail = ''
        InstallLines = @()
        InstalledUtc = $null
        InstallSeconds = 0
        FiresUtc = $null
        GraceUntilUtc = $null
        AuditBefore = ''
        Audit = ''
        CiLog = ''
        RestoreTask = $false
        Disarmed = $false
        DisarmedUtc = $null
        DisarmDetail = ''
        DisarmAudit = ''
        Fired = $false
        Decision = ''
        Restored = $false
        DecisionDetail = ''
        Read = $null
    }
}

# Wat het net besliste en deed, uit de regels van het bestand (SafetyNet.ps1): BESLUIT gezond met GEEN HERSTEL, of BESLUIT ongezond met HERSTEL ... Decision is 'gezond' (alleen
# als het bestand ook klaar is, met EINDE, en er niets is hersteld), 'ongezond' (het net herstelde, of probeerde het) of 'onbekend' (geen besluit in het bestand, of een
# bestand dat niet klaar is). Restored is waar als het net de standaard voor uitgaand verkeer probeerde te veranderen. Detail is de tekst na BESLUIT.
function Get-SafetyNetDecision {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [string[]] $FileLine = @(),

        [bool] $Complete = $true
    )

    $healthy = $false
    $unhealthy = $false
    $detail = ''
    foreach ($line in @($FileLine)) {
        $match = [regex]::Match($line, '^BESLUIT (?<d>gezond|ongezond): (?<t>.*)$')
        if (-not $match.Success) { continue }
        $detail = $match.Groups['t'].Value
        if ($match.Groups['d'].Value -eq 'gezond') { $healthy = $true } else { $unhealthy = $true }
    }
    $attempted = @($FileLine | Where-Object { $_ -match '^HERSTEL (Set-NetFirewallProfile|netsh advfirewall set) ' }).Count -gt 0
    $untouched = @($FileLine | Where-Object { $_ -match '^GEEN HERSTEL de standaard voor uitgaand verkeer is niet veranderd' }).Count -gt 0
    $decision = 'onbekend'
    if ($healthy -and -not $unhealthy -and -not $attempted -and $untouched -and $Complete) {
        $decision = 'gezond'
    }
    elseif ($unhealthy -or ($attempted -and -not $healthy)) {
        $decision = 'ongezond'
    }
    return [pscustomobject]@{ Decision = $decision; Restored = $attempted; Detail = (Get-ShortText -Text $detail -MaxLength 400) }
}

# De regels van een script van het net voor de resultaatregel RISE-SAFETYNET {...}, en die regel zelf als object.
function ConvertFrom-SafetyNetOutput {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $result = $null
    $body = [System.Collections.Generic.List[string]]::new()
    foreach ($line in @([string] $Text -split "`r?`n")) {
        $match = [regex]::Match($line, '^RISE-SAFETYNET (\{.*\})\s*$')
        if ($match.Success) {
            try { $result = $match.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop } catch { $result = $null }
        }
        elseif ($line.Trim()) {
            $body.Add((ConvertTo-DiagnoseLine -Text $line))
        }
    }
    return [pscustomobject]@{ Valid = ($null -ne $result); Result = $result; Lines = @($body) }
}

# Het net plaatsen met Run Command (Install-SafetyNet.ps1, met de tekst van SafetyNet.ps1 als here-string ervoor). Geeft altijd de staat van het net; Installed zegt of het
# gelukt is en InstallDetail waarom niet. Gooit niet: zonder net blijft de test zoals hij was.
function Install-VmSafetyNet {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Guard,

        [Parameter(Mandatory)]
        [int] $Minutes
    )

    $session = $Guard.Session
    $net = New-SafetyNetState -Minutes $Minutes
    $Guard.Net = $net
    try {
        Assert-ExperimentTarget -Session $session
    }
    catch {
        $net.InstallDetail = Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300
        return $net
    }
    if ($Minutes -lt $script:SafetyNetMinMinutes -or $Minutes -gt $script:SafetyNetMaxMinutes) {
        $net.InstallDetail = "postBuild.safetyNetMinutes is $Minutes; toegestaan is 0 (uit) of $($script:SafetyNetMinMinutes) tot $($script:SafetyNetMaxMinutes)"
        return $net
    }
    $body = Get-RunCommandScriptText -Name $script:SafetyNetBodyScriptName
    if ($body -match "(?m)^'@") {
        $net.InstallDetail = 'SafetyNet.ps1 heeft een regel die met ''@ begint en past dus niet in de here-string van de installatie'
        return $net
    }
    $text = "`$RiseSafetyNetMinutes = $Minutes`n`$RiseSafetyNetBody = @'`n$body`n'@`n" + (Get-RunCommandScriptText -Name $script:SafetyNetInstallScriptName)
    $started = & $Guard.Clock
    $detail = ''
    for ($attempt = 1; $attempt -le $script:SafetyNetInstallAttempts; $attempt++) {
        if ($attempt -gt 1) {
            & $Guard.Sleep $script:SafetyNetInstallRetrySeconds
        }
        $run = Invoke-AzVmRunCommand -ResourceGroup $session.ResourceGroup -VmName $session.VmName -WorkDirectory $session.WorkDirectory `
            -ScriptText $text -Description 'veiligheidsnet op de test-VM plaatsen'
        if (-not $run.Success) {
            $detail = "de Run Command mislukte: $($run.Detail)"
            continue
        }
        $parsed = ConvertFrom-SafetyNetOutput -Text $run.StdOut
        $net.InstallLines = @($parsed.Lines)
        if (-not $parsed.Valid) {
            $detail = "geen geldige resultaatregel RISE-SAFETYNET (uitvoer: $(Get-OutputShape -Text $run.StdOut))"
            continue
        }
        if (([string] (Get-OptionalProperty -InputObject $parsed.Result -Name 'ok' -Default $false)) -ne 'True') {
            $reason = Get-SafeName -Value ([string] (Get-OptionalProperty -InputObject $parsed.Result -Name 'reason' -Default 'onbekend')) -MaxLength 40
            $net.InstallDetail = "het script weigerde het net te plaatsen (reden: $reason)"
            return $net
        }
        $now = & $Guard.Clock
        $before = [string] (Get-OptionalProperty -InputObject $parsed.Result -Name 'auditBefore' -Default '')
        $net.AuditBefore = $(if ($script:SafetyNetAuditValues -contains $before) { $before } else { '' })
        $net.Audit = Get-SafeName -Value ([string] (Get-OptionalProperty -InputObject $parsed.Result -Name 'audit' -Default '')) -MaxLength 20
        $net.CiLog = Get-SafeName -Value ([string] (Get-OptionalProperty -InputObject $parsed.Result -Name 'ciLog' -Default '')) -MaxLength 20
        $net.RestoreTask = ([string] (Get-OptionalProperty -InputObject $parsed.Result -Name 'restoreTask' -Default $false)) -eq 'True'
        $net.Installed = $true
        $net.InstalledUtc = $now
        $net.FiresUtc = $now.AddMinutes($Minutes)
        $net.GraceUntilUtc = $now.AddMinutes($Minutes + $script:SafetyNetGraceMinutes)
        $net.InstallSeconds = [int] ($now - $started).TotalSeconds
        Write-SafeLine "Veiligheidsnet geplaatst op de test-VM: gaat af $Minutes minuten later (om $(Format-UtcStamp -Time $net.FiresUtc)); de pipeline verdraagt een onbereikbare VM tot $(Format-UtcStamp -Time $net.GraceUntilUtc)."
        return $net
    }
    $net.InstallDetail = "$detail (na $($script:SafetyNetInstallAttempts) pogingen)"
    return $net
}

# Het net weghalen zodra de eerste start klaar is (Disarm-SafetyNet.ps1). Disarmed is waar als het weg is; Fired is waar als het net al afging of nu draait (dan blijft het
# bestand staan en is de VM niet meer representatief). Met -KeepAudit blijft de controle op mislukte verbindingen aan (de VM wordt toch verwijderd): de pipeline leest er na de
# aanvalstest Security 5157 uit, de eindstand van de firewall (EndState.Lib.ps1). Gooit niet.
function Disarm-VmSafetyNet {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Guard,

        [switch] $KeepAudit
    )

    $net = $Guard.Net
    if ($null -eq $net -or -not $net.Installed -or $net.Disarmed) {
        return $net
    }
    $session = $Guard.Session
    try {
        Assert-ExperimentTarget -Session $session
    }
    catch {
        $net.DisarmDetail = Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300
        return $net
    }
    $before = $(if ($script:SafetyNetAuditValues -contains [string] $net.AuditBefore) { [string] $net.AuditBefore } else { '' })
    $keep = $(if ($KeepAudit) { 'true' } else { 'false' })
    $text = "`$RiseSafetyNetAuditBefore = '$before'`n`$RiseSafetyNetKeepAudit = '$keep'`n" + (Get-RunCommandScriptText -Name $script:SafetyNetDisarmScriptName)
    $run = Invoke-AzVmRunCommand -ResourceGroup $session.ResourceGroup -VmName $session.VmName -WorkDirectory $session.WorkDirectory `
        -ScriptText $text -Description 'veiligheidsnet van de test-VM weghalen'
    if (-not $run.Success) {
        $net.DisarmDetail = "de Run Command mislukte: $($run.Detail)"
        return $net
    }
    $parsed = ConvertFrom-SafetyNetOutput -Text $run.StdOut
    if (-not $parsed.Valid) {
        $net.DisarmDetail = "geen geldige resultaatregel RISE-SAFETYNET (uitvoer: $(Get-OutputShape -Text $run.StdOut))"
        return $net
    }
    $fired = ([string] (Get-OptionalProperty -InputObject $parsed.Result -Name 'fired' -Default $false)) -eq 'True'
    $ok = ([string] (Get-OptionalProperty -InputObject $parsed.Result -Name 'ok' -Default $false)) -eq 'True'
    if ($fired) {
        $net.Fired = $true
        $net.DisarmDetail = 'het net ging al af of draaide op dat moment'
        return $net
    }
    $net.DisarmAudit = Get-SafeName -Value ([string] (Get-OptionalProperty -InputObject $parsed.Result -Name 'audit' -Default '')) -MaxLength 20
    if (-not $ok) {
        $net.DisarmDetail = "het script kon niet alles weghalen (taken weg: $([int] (Get-OptionalProperty -InputObject $parsed.Result -Name 'removed' -Default 0)); regels van het script: $(@($parsed.Lines) -join ' | '))"
        return $net
    }
    $net.Disarmed = $true
    $net.DisarmedUtc = & $Guard.Clock
    Write-SafeLine 'Veiligheidsnet weggehaald: de eerste start is klaar, dus het net is niet nodig.'
    return $net
}

# Een stuk van safetynet.txt lezen (Read-SafetyNet.ps1). Geeft Ok (de Run Command slaagde en gaf een geldige resultaatregel), Exists, Complete, Total, Next, Age, Lines en
# Detail. Skip is het aantal regels dat al gelezen is.
function Read-SafetyNetPart {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Guard,

        [Parameter(Mandatory)]
        [int] $Skip
    )

    $session = $Guard.Session
    $text = "`$RiseSafetyNetSkip = $Skip`n" + (Get-RunCommandScriptText -Name $script:SafetyNetReadScriptName)
    $run = Invoke-AzVmRunCommand -ResourceGroup $session.ResourceGroup -VmName $session.VmName -WorkDirectory $session.WorkDirectory `
        -ScriptText $text -Description "veiligheidsnet lezen (vanaf regel $Skip)"
    $empty = [ordered]@{ Ok = $false; Exists = $false; Complete = $false; Total = 0; Next = $Skip; Age = 0; Lines = @(); Detail = '' }
    if (-not $run.Success) {
        $empty.Detail = "de Run Command mislukte: $($run.Detail)"
        return [pscustomobject]$empty
    }
    $parsed = ConvertFrom-SafetyNetOutput -Text $run.StdOut
    if (-not $parsed.Valid) {
        $empty.Detail = "geen geldige resultaatregel RISE-SAFETYNET (uitvoer: $(Get-OutputShape -Text $run.StdOut))"
        return [pscustomobject]$empty
    }
    $result = $parsed.Result
    if (([string] (Get-OptionalProperty -InputObject $result -Name 'ok' -Default $false)) -ne 'True') {
        $empty.Detail = 'het script kon het bestand niet lezen'
        return [pscustomobject]$empty
    }
    $exists = ([string] (Get-OptionalProperty -InputObject $result -Name 'exists' -Default $false)) -eq 'True'
    return [pscustomobject]@{
        Ok = $true
        Exists = $exists
        Complete = (([string] (Get-OptionalProperty -InputObject $result -Name 'complete' -Default $false)) -eq 'True')
        Total = [int] (Get-OptionalProperty -InputObject $result -Name 'total' -Default 0)
        Next = [int] (Get-OptionalProperty -InputObject $result -Name 'next' -Default $Skip)
        Age = [int] (Get-OptionalProperty -InputObject $result -Name 'age' -Default 0)
        Lines = @($parsed.Lines)
        Detail = ''
    }
}

# Het bestand van het net lezen, zodra de VM antwoordt: wacht (hoogstens SafetyNetReadWaitMinutes na het moment waarop het net moest afgaan) tot het bestand er is en klaar
# is, leest het dan in stukken en geeft de regels. Zonder bestand, of zonder antwoord van de VM, is het 'niet gelezen' met de reden. Gooit niet.
function Receive-VmSafetyNet {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Guard
    )

    $net = $Guard.Net
    $read = [pscustomobject]@{ Attempted = $false; Ok = $false; Complete = $false; Detail = ''; Lines = @(); TaskLines = @(); Parts = 0; Seconds = 0 }
    if ($null -eq $net) {
        return $read
    }
    $net.Read = $read
    if (-not $net.Installed) {
        $read.Detail = 'het net is niet geplaatst, dus er is niets te lezen'
        return $read
    }
    if ($net.Disarmed) {
        $read.Detail = 'het net is weggehaald voordat het afging, dus er is niets te lezen'
        return $read
    }
    $clock = $Guard.Clock
    $started = & $clock
    $remaining = Get-RunRemainingMinutes -Clock $clock
    if ($null -ne $remaining -and $remaining -lt 4) {
        $read.Detail = "niet gelezen: de run heeft nog $([int] [math]::Floor([math]::Max(0, $remaining))) minuten"
        return $read
    }
    $read.Attempted = $true
    $firesBase = if ($started -gt $net.FiresUtc) { $started } else { $net.FiresUtc }
    $until = $firesBase.AddMinutes($script:SafetyNetReadWaitMinutes)
    $first = $null
    try {
        while ($true) {
            $now = & $clock
            $part = Read-SafetyNetPart -Guard $Guard -Skip 0
            if ($part.Ok -and $part.Exists -and ($part.Complete -or $part.Age -ge $script:SafetyNetStaleSeconds)) {
                $first = $part
                break
            }
            if ($part.Ok -and -not $part.Exists) {
                $read.TaskLines = @($part.Lines)
                # Het net moet 90 seconden na zijn tijd klaar zijn; een VM die antwoordt zonder bestand, heeft geen net dat afging.
                if ($now -ge $net.FiresUtc.AddSeconds(90)) {
                    $read.Detail = 'de VM antwoordt, maar safetynet.txt bestaat niet: het net ging niet af of schreef niets (de staat van de taken staat hieronder)'
                    break
                }
            }
            elseif (-not $part.Ok) {
                $read.Detail = $part.Detail
                if (Test-VmGuardGaveUp) {
                    $read.Detail = Get-VmGuardGiveUpText
                    break
                }
            }
            if ((& $clock) -ge $until) {
                if (-not $read.Detail) {
                    $read.Detail = "na $($script:SafetyNetReadWaitMinutes) minuten wachten is het bestand nog niet klaar (het net is nog bezig of de VM antwoordt niet)"
                }
                break
            }
            $remaining = Get-RunRemainingMinutes -Clock $clock
            if ($null -ne $remaining -and $remaining -lt 3) {
                $read.Detail = 'de tijd van de run is bijna op'
                break
            }
            & $Guard.Sleep $script:SafetyNetWaitPollSeconds
        }
        if ($null -ne $first) {
            $lines = [System.Collections.Generic.List[string]]::new()
            foreach ($line in @($first.Lines)) { $lines.Add($line) }
            $next = $first.Next
            $total = $first.Total
            $parts = 1
            while ($next -lt $total -and $parts -lt $script:SafetyNetReadMaxParts -and $lines.Count -lt $script:SafetyNetReadMaxLines) {
                $more = Read-SafetyNetPart -Guard $Guard -Skip $next
                $parts++
                if (-not $more.Ok -or -not $more.Exists -or $more.Next -le $next) {
                    $read.Detail = "het lezen stopte bij regel $next van $total$(if ($more.Detail) { ': ' + $more.Detail } else { '' })"
                    break
                }
                foreach ($line in @($more.Lines)) { $lines.Add($line) }
                $next = $more.Next
            }
            $read.Lines = @($lines | Select-Object -First $script:SafetyNetReadMaxLines)
            $read.Parts = $parts
            $read.Complete = ($first.Complete -and $next -ge $total)
            $read.Ok = $true
            $net.Fired = $true
            $decision = Get-SafetyNetDecision -FileLine @($read.Lines) -Complete $read.Complete
            $net.Decision = $decision.Decision
            $net.Restored = $decision.Restored
            $net.DecisionDetail = $decision.Detail
            if (-not $first.Complete) {
                $read.Detail = "het bestand is niet afgesloten (geen EINDE) en al $($first.Age) seconden niet bijgewerkt: het script brak af; wat er staat, is wat het schreef"
            }
            elseif ($next -lt $total) {
                $read.Detail = "alleen de eerste $next van $total regels gelezen (de grens van de pipeline)"
            }
        }
    }
    catch {
        $read.Detail = "het lezen brak af: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)"
    }
    $read.Seconds = [int] ((& $clock) - $started).TotalSeconds
    return $read
}

# --- De samenvatting ---

# Een korte zin over de staat van het net, voor de regel van de test-VM.
function Get-SafetyNetStatusText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Net
    )

    if ($null -eq $Net) { return '' }
    if (-not $Net.Installed) { return 'niet geplaatst' }
    if ($Net.Fired) {
        $read = Get-OptionalProperty -InputObject $Net -Name 'Read'
        $gelezen = if ($null -ne $read -and $read.Ok) { 'afgegaan en gelezen' } else { 'afgegaan' }
        switch ([string] (Get-OptionalProperty -InputObject $Net -Name 'Decision' -Default '')) {
            'gezond' { return "${gelezen}: de agent was gezond en het net deed niets (de standaard voor uitgaand verkeer is niet veranderd; de test telt mee)" }
            'ongezond' { return "${gelezen}: de agent was ongezond en het net zette de standaard voor uitgaand verkeer op Allow (de VM is niet representatief)" }
            default { return "${gelezen}; niet vastgesteld of het net de verbinding herstelde (de VM is niet representatief)" }
        }
    }
    if ($Net.Disarmed) { return 'weggehaald (de eerste start was klaar voor het afging)' }
    return 'geplaatst; niet vastgesteld of het afging'
}

# De vaste tekst bij een net dat afging en de verbinding herstelde: de VM is daarna niet representatief en dit bewijst het image niet.
function Get-SafetyNetNotice {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [int] $Minutes
    )

    return "de pipeline heeft na $Minutes minuten de standaard voor uitgaand verkeer op Allow gezet om te kunnen lezen; de VM is daarna NIET representatief; dit bewijst het image niet"
}

# De vaste tekst bij een net dat afging maar niets deed: de agent was gezond, dus de firewall is zoals het image ze zette en de test telt mee.
function Get-SafetyNetNothingNotice {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [int] $Minutes
    )

    return "het veiligheidsnet is na $Minutes minuten afgegaan maar deed niets: de VM-agent was gezond, dus de standaard voor uitgaand verkeer is niet veranderd en de VM is representatief; de test telt mee"
}

# Het probleem dat het net aan de uitkomst van een test-VM geeft, of een lege tekst. Een net dat afging en de agent gezond vond, deed niets en geeft geen probleem; elk ander
# afgegaan net (de verbinding is hersteld, of niet vast te stellen wat het deed) maakt de VM niet representatief, en een net dat niet is weggehaald kan nog afgaan.
function Get-SafetyNetProblem {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Net
    )

    if ($null -eq $Net -or -not $Net.Installed) {
        return ''
    }
    if ($Net.Fired) {
        switch ([string] (Get-OptionalProperty -InputObject $Net -Name 'Decision' -Default '')) {
            'gezond' { return '' }
            'ongezond' { return "Het veiligheidsnet is afgegaan, vond de VM-agent ongezond en heeft de verbinding hersteld: $(Get-SafetyNetNotice -Minutes $Net.Minutes)." }
            default { return "Het veiligheidsnet is afgegaan, maar niet vastgesteld is of het de verbinding herstelde (het bestand is niet gelezen of bevat geen besluit): de VM is NIET representatief en dit bewijst het image niet." }
        }
    }
    if (-not $Net.Disarmed) {
        return "Het veiligheidsnet kon niet worden weggehaald ($($Net.DisarmDetail)): het kan nog afgaan en de VM verandert dan. De test is niet representatief."
    }
    return ''
}

# De regels van de sectie Veiligheidsnet (alleen test-VM) voor een test-VM. Leeg als er voor deze VM geen net was.
function Get-SafetyNetSectionLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result
    )

    $net = Get-OptionalProperty -InputObject $Result -Name 'SafetyNet'
    if ($null -eq $net) {
        return @()
    }
    $reach = Get-OptionalProperty -InputObject $Result -Name 'Reach'
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("#### Test-VM $($Result.Index) (gallery $($Result.Gallery), regio $($Result.Region))")
    $lines.Add('')
    if (-not $net.Installed) {
        $lines.Add("Het veiligheidsnet is NIET geplaatst: $(if ($net.InstallDetail) { $net.InstallDetail } else { 'reden onbekend' }). Zonder het net kan een test-VM die zijn VM-agent verliest, niet worden gelezen; de test verliep zoals zonder instelling.")
        $lines.Add('')
        return @($lines)
    }
    $decision = [string] (Get-OptionalProperty -InputObject $net -Name 'Decision' -Default '')
    $decisionDetail = [string] (Get-OptionalProperty -InputObject $net -Name 'DecisionDetail' -Default '')
    if ($net.Fired) {
        switch ($decision) {
            'gezond' {
                $lines.Add("**$(Get-SafetyNetNothingNotice -Minutes $net.Minutes).** Besluit van het net: gezond ($decisionDetail). (veiligheidsnet op de test-VM, die daarna wordt verwijderd)")
            }
            'ongezond' {
                $lines.Add("**Let op: het net vond de VM-agent ongezond ($decisionDetail) en herstelde de verbinding: $(Get-SafetyNetNotice -Minutes $net.Minutes).** (veiligheidsnet op de test-VM, die daarna wordt verwijderd)")
            }
            default {
                $lines.Add("**Let op: het veiligheidsnet is afgegaan, maar niet vastgesteld is of het de verbinding herstelde: het bestand is niet gelezen of bevat geen besluit. Als het de agent ongezond vond, staat de standaard voor uitgaand verkeer op Allow; de VM is dan NIET representatief en dit bewijst het image niet.** (veiligheidsnet op de test-VM, die daarna wordt verwijderd)")
            }
        }
    }
    elseif ($net.Disarmed) {
        $lines.Add("Het veiligheidsnet ging niet af: de eerste start was klaar na $([int] ($net.DisarmedUtc - $net.InstalledUtc).TotalMinutes) minuten (het net was ingesteld op $($net.Minutes) minuten) en de pipeline haalde het weg. De VM is niet aangepast, behalve dat de controle op mislukte verbindingen aan stond$(if ($net.DisarmAudit -eq 'restored') { ' en is teruggezet' } elseif ($net.DisarmAudit -eq 'kept') { ' en aan blijft tot de VM wordt verwijderd: de pipeline leest er na de aanvalstest de eindstand uit (sectie Geblokkeerd in de eindstand)' } else { '' }). (veiligheidsnet op de test-VM, die daarna wordt verwijderd)")
    }
    else {
        $lines.Add("Het veiligheidsnet stond klaar ($($net.Minutes) minuten) maar niet vastgesteld is of het afging: $(if ($net.DisarmDetail) { 'het weghalen mislukte (' + $net.DisarmDetail + '); ' } else { '' })de pipeline las het bestand niet. Als het afging en de agent ongezond vond, heeft het de standaard voor uitgaand verkeer op Allow gezet en is de VM NIET representatief; dit bewijst het image niet. Vond het de agent gezond, dan deed het niets. (veiligheidsnet op de test-VM, die daarna wordt verwijderd)")
    }
    $lines.Add('')
    $audit = switch ([string] $net.Audit) {
        'set' { "de controle op mislukte verbindingen (auditpol, Filtering Platform Connection) stond op '$($net.AuditBefore)' en is aangezet" }
        'already' { "de controle op mislukte verbindingen stond al aan ('$($net.AuditBefore)')" }
        'failed' { 'de controle op mislukte verbindingen kon niet worden aangezet (dan zijn er geen gebeurtenissen 5157)' }
        default { 'de controle op mislukte verbindingen was niet te lezen (alleen Engelse tekst van auditpol wordt herkend) en is niet aangezet' }
    }
    $lines.Add("- Geplaatst na de VM-agent en voor de extensie van de Entra-join, in $($net.InstallSeconds) seconden; gaat af $($net.Minutes) minuten later, met een tweede taak 4 minuten daarna die het besluit alleen neemt als het verzamelen blijft hangen ($(if ($net.RestoreTask) { 'geplaatst' } else { 'NIET geplaatst' })); $audit. Het net herstelt de verbinding alleen als de VM-agent ongezond is (WaAppAgent.log van de laatste 3 minuten: een regel met 'forbidden by its access permissions' of 'Unable to retrieve the Fabric goal state', een agent die niet meer logt of een heartbeat ouder dan 5 minuten); is hij gezond, dan doet het niets aan de firewall. Het kijkt een keer.")
    $ciLogText = switch ([string] $net.CiLog) {
        'set' { 'de maximale grootte is op 64 MB gezet en teruggelezen (wevtutil sl /ms:67108864): het logboek Microsoft-Windows-CodeIntegrity/Operational is standaard 1 MB groot en circulair en loopt dan vol, waarna de oudste gebeurtenissen verdwijnen (de gebeurtenissen die er al uit waren, komen niet terug). Dit geldt alleen voor deze test-VM; een image dat dit zelf instelt (gebakken in de bouw) is een zaak van de payload, bij de volgende bouw' }
        'unverified' { 'de maximale grootte is gezet (wevtutil sl /ms:67108864) maar na het zetten anders teruggelezen: niet bevestigd, het logboek kan nog 1 MB zijn' }
        'failed' { 'de maximale grootte zetten mislukte (wevtutil sl /ms:67108864): het logboek heeft zijn standaardgrootte van 1 MB en kan volgelopen zijn' }
        default { 'niet vastgesteld (het script meldde niets over de grootte)' }
    }
    $lines.Add("- Logboek Code Integrity (Microsoft-Windows-CodeIntegrity/Operational): $ciLogText.")
    $read = Get-OptionalProperty -InputObject $net -Name 'Read'
    if ($null -ne $reach) {
        foreach ($episode in @($reach.Episodes)) {
            $lines.Add("- De VM-agent was onbereikbaar van $(Format-UtcStamp -Time $episode.Since) tot $(Format-UtcStamp -Time $episode.Until) ($([int] ($episode.Until - $episode.Since).TotalMinutes) minuten, $($episode.Failures) mislukte aanroepen van Run Command).")
        }
        if ($null -ne $reach.Since) {
            $lines.Add("- De VM-agent was onbereikbaar sinds $(Format-UtcStamp -Time $reach.Since) en kwam niet meer terug. Laatste agentstatus uit de instance view: $($reach.LastAgentText).")
        }
        $excused = [int] [math]::Round([double] $reach.ExcusedSeconds, 0)
        if ($excused -gt 0) { $lines.Add("- De wachtlus van de eerste start telde $(Format-Minute -Seconds $excused) minuten niet mee voor zijn tijdslimiet, want de VM antwoordde niet terwijl het net liep.") }
    }
    if ($null -eq $read -or -not $read.Attempted) {
        $why = if ($null -ne $read -and $read.Detail) { $read.Detail } else { 'de pipeline kwam niet toe aan het lezen' }
        $lines.Add("- Het bestand safetynet.txt is niet gelezen: $why.")
    }
    elseif (-not $read.Ok) {
        $lines.Add("- Het bestand safetynet.txt is NIET gelezen: $($read.Detail).")
        foreach ($line in @($read.TaskLines)) { $lines.Add("  - $line") }
    }
    else {
        $lines.Add("- Het bestand safetynet.txt is gelezen: $(@($read.Lines).Count) regels in $($read.Parts) stuk(ken), $($read.Seconds) seconden$(if ($read.Detail) { '; ' + $read.Detail } else { '' }). Alles is ruw en afgekapt; ID's, namen van gebruikers en e-mailadressen zijn gemaskeerd.")
        # Wat gebeurde er na het besluit? Bij een gezonde agent niets; bij een ongezonde: kwam de agent terug nadat het uitgaande verkeer weer op Allow stond? De pipeline mat de
        # onderbreking zelf: wanneer de instance view weer Ready meldde en wanneer Run Command weer antwoordde. De zin zegt wat er gemeten is en wat daaruit is afgeleid.
        foreach ($line in @(Get-SafetyNetReturnLine -Net $net -Reach $reach -FileLine @($read.Lines))) { $lines.Add($line) }
        $key = @(Get-SafetyNetKeyLine -FileLine @($read.Lines))
        if ($key.Count -gt 0) {
            $lines.Add('')
            $lines.Add('Kernregels uit het bestand (dezelfde regels als hieronder, zonder uitleg):')
            $lines.Add('')
            $lines.Add('```text')
            foreach ($line in $key) { $lines.Add($line) }
            $lines.Add('```')
        }
        $lines.Add('')
        $lines.Add('Het hele bestand:')
        $lines.Add('')
        $lines.Add('```text')
        foreach ($line in @($read.Lines)) { $lines.Add($line) }
        $lines.Add('```')
    }
    $lines.Add('')
    return @($lines)
}

# De regels van het bestand die het eerst antwoord geven op de vragen van de test: het type service-SID, de regels van de agent en het aantal regels rise-*, de diensten, de uitkomst
# van de firewall in apply-profile.log, wat WaAppAgent.log over geweigerde verbindingen en de laatste heartbeat zegt, de eerste geblokkeerde verbindingen en het herstel. Ruwe regels, geen uitleg.
function Get-SafetyNetKeyLine {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [string[]] $FileLine = @()
    )

    $key = [System.Collections.Generic.List[string]]::new()
    $blocked = 0
    foreach ($line in @($FileLine)) {
        if ($line -match '^(SIDTYPE |REGELS rise-|REGEL |DIENST |PROFIEL |APPLY-PROFILE (firewall|stap|het laatst)|WAAPPAGENT (regels|laatste (daarvan|heartbeat))|BESLUIT |GEEN HERSTEL |HERSTEL |OPRUIMEN |EINDE )') {
            $key.Add($line)
        }
        elseif ($line -match '^BLOKKADES? ') {
            if ($line -match '^BLOKKADES ') { $key.Add($line) }
            elseif ($blocked -lt 8) { $key.Add($line); $blocked++ }
        }
    }
    return @($key)
}

# Kwam de agent terug na het herstel? Alleen wat de pipeline zelf mat (de onderbreking van de agent) en wat de VM schreef (het herstel); de afleiding is als zodanig
# genoemd. Zonder gemeten onderbreking staat er alleen dat die er niet was. Vond het net de agent gezond, dan was er geen herstel: dan staat er alleen dat besluit, en een
# waarschuwing als de pipeline de VM tegelijk niet kon bereiken (dan klopt het oordeel van het net niet met wat Run Command meet).
function Get-SafetyNetReturnLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Net,

        [AllowNull()]
        [object] $Reach,

        [AllowEmptyCollection()]
        [string[]] $FileLine = @()
    )

    $restoreFailed = @($FileLine | Where-Object { $_ -match '^HERSTEL NIET GELUKT' }).Count -gt 0
    $restored = (@($FileLine | Where-Object { $_ -match '^HERSTEL (Set-NetFirewallProfile|netsh advfirewall set) .*: gelukt$' }).Count -gt 0) -and -not $restoreFailed
    $vmEnd = ''
    foreach ($line in @($FileLine)) {
        $match = [regex]::Match($line, '^EINDE veiligheidsnet (\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}Z)')
        if ($match.Success) { $vmEnd = $match.Groups[1].Value }
    }
    $when = $(if ($vmEnd) { " (volgens de VM was het net klaar om $vmEnd)" } else { '' })
    if ((Get-SafetyNetDecision -FileLine @($FileLine)).Decision -eq 'gezond') {
        $result = [System.Collections.Generic.List[string]]::new()
        $result.Add("- Besluit van het net: de VM-agent was gezond, dus er is niets hersteld: de standaard voor uitgaand verkeer is zoals het image ze zette$when. De profielen zoals het net ze toen las, staan bij de kernregels (GEEN HERSTEL profielen nu).")
        if ($null -ne $Reach -and $null -ne $Reach.Since) {
            $result.Add("- LET OP: de pipeline kon de VM niet meer bereiken sinds $(Format-UtcStamp -Time $Reach.Since), hoewel het net de agent gezond vond. Het oordeel van het net (WaAppAgent.log) klopt dan niet met wat Run Command meet; laatste agentstatus uit de instance view: $($Reach.LastAgentText).")
        }
        return @($result)
    }
    if (-not $restored) {
        return @("- VM-agent na het herstel: het herstel van de verbinding is niet gelukt volgens het bestand$when; er valt niets te zeggen over de terugkeer van de agent.")
    }
    if ($null -eq $Reach) {
        return @("- VM-agent na het herstel: het uitgaande verkeer stond weer op Allow$when; de pipeline mat de bereikbaarheid van de agent niet.")
    }
    $episode = @($Reach.Episodes) | Select-Object -Last 1
    if ($null -ne $Reach.Since) {
        return @("- VM-agent na het herstel: het uitgaande verkeer stond weer op Allow$when, maar de agent kwam NIET terug: de pipeline kon de VM niet meer bereiken sinds $(Format-UtcStamp -Time $Reach.Since). Laatste agentstatus uit de instance view: $($Reach.LastAgentText). Het verlies van de agent komt dan niet (alleen) door het uitgaande verkeer.")
    }
    if ($null -eq $episode) {
        return @("- VM-agent na het herstel: het uitgaande verkeer stond weer op Allow$when; de pipeline mat geen onderbreking van de agent (alle aanroepen van Run Command slaagden), dus er viel niets te zien terugkomen.")
    }
    $ready = $(if ($null -ne $Reach.ReadyAfterWaitUtc) { "de instance view meldde Ready om $(Format-UtcStamp -Time $Reach.ReadyAfterWaitUtc) en " } else { '' })
    $delta = ($episode.Until - $Net.FiresUtc).TotalMinutes
    if ($delta -lt 0) {
        return @("- VM-agent na het herstel: het uitgaande verkeer stond weer op Allow$when, maar de agent was al terug voor het net moest afgaan (Run Command antwoordde weer om $(Format-UtcStamp -Time $episode.Until), het net was gepland om $(Format-UtcStamp -Time $Net.FiresUtc)): het herstel is dan niet de reden dat de agent terugkwam.")
    }
    $after = [int] [math]::Round($delta, 0)
    return @("- VM-agent na het herstel: JA, de agent kwam terug nadat het uitgaande verkeer weer op Allow stond${when}: ${ready}Run Command antwoordde weer om $(Format-UtcStamp -Time $episode.Until), $after minuten na het geplande afgaan van het net ($(Format-UtcStamp -Time $Net.FiresUtc)); de agent was onbereikbaar sinds $(Format-UtcStamp -Time $episode.Since). Afgeleid, niet bewezen: de agent kwam terug nadat alleen de standaard voor uitgaand verkeer was veranderd, wat op de firewall wijst als oorzaak van het verlies (een meting op deze ene test-VM).")
}
