Set-StrictMode -Version Latest

# De PROEF van de herstelknop (postBuild.experiment = knop-proef, een regel in de tabel van Experiment.Lib.ps1): werkt de herstelknop van de gehandhaafde variant (AppControlVariant.Lib.ps1) zelf?
# Aanleiding: run 51865733619 (variant 'beide' op 2026.12.6): de gehandhaafde toegestane lijst brak de VM-agent en de herstelknop herstelde hem niet binnen het venster van 70 minuten; wat de taak deed (of ze afging,
# of CiTool slaagde, of de VM herstartte) was niet te lezen, want de VM bleef onbereikbaar. De proef draait de knop ZONDER gehandhaafd beleid, zodat de VM terugkomt en alles te lezen is.
# Uitkomst van de eerste proef (run 51895326151, 26 december 2026, de knop als een taak met twee acties): CiTool.exe --update-policy keerde in de taak niet terug, Taakplanner brak de taak na de tijdslimiet van 10 minuten af,
# de tweede actie (de herstart) begon nooit en de VM antwoordde gewoon door; het herstelbeleid was wel actief. Sindsdien is de herstart een eigen taak, los van CiTool, en meet een waarnemer wat CiTool doet.
# Uitkomst van de tweede proef (run 51931185896, 26 december 2026, versie 2026.12.8, de knop met twee taken): de knop WERKT. Beide taken gingen af om 11:19:36Z; het herstelbeleid (1.0.0.2) was actief op de eerste peiling erna (+1 s);
# CiTool.exe bleef daarna draaien (nog bij +112 s) en eindigde pas toen de herstart het afbrak (gebeurtenis 201 met 0x8007050B, precies 120 s na het begin van de actie); shutdown.exe /r /f /t 120 was klaar met code 0, Windows startte
# opnieuw op om 11:21:52Z en de agent antwoordde weer na 6,6 minuten wachten. Het oordeel stond toen op DEELS omdat de afsluitcode van CiTool niet 0 is: te streng. Het oordeel is nu GESLAAGD (applied) als de herstelversie actief werd
# (knob.log of CiTool --list-policies), Windows opnieuw is opgestart en de VM terugkwam (Test-ButtonProofWorked); de afsluitcode van CiTool is dan informatie. DEELS blijft voor: afgegaan en de VM kwam terug, maar de herstelversie werd niet actief.
#
# Wat de pipeline doet, als LAATSTE stap van de test (fase after-restart; de VM wordt herstart door de knop zelf, dus alles wat de test meet is dan al gelezen):
#   1. de staat van de beleidsregels lezen (Get-VariantState) en een ONSCHULDIG, al aanwezig auditbeleid kiezen: de verbodsbasis als die in audit staat, anders de toegestane lijst. De proef maakt daar een auditkopie
#      met een hogere versie van, precies zoals de variant dat voor het herstel doet; er wordt niets gehandhaafd en de gehandhaafde variant die het bouwscript ook maakt, wordt nooit geactiveerd;
#   2. de bouwstap van de variant draaien (Build-AppControlVariant.ps1, dezelfde taken en dezelfde acties als in een gehandhaafde ronde: RISE-Variant-Recovery met CiTool.exe --update-policy naar de herstelkopie,
#      RISE-Variant-Restart met shutdown /r /f /t 120 los van CiTool, en de waarnemer RISE-Variant-Observer die knob.log schrijft) met een korte tijd ($script:ButtonProofMinutes minuten); het script zet ook de geschiedenis van
#      Taakplanner aan (het logboek Microsoft-Windows-TaskScheduler/Operational), waarin Windows zelf van elke actie vastlegt wanneer ze begon en met welke afsluitcode ze eindigde. De taken van de knop zelf hebben geen
#      extra acties en schrijven niets: wat hier bewezen wordt, zijn de taken zoals ze in een gehandhaafde ronde draaien;
#   3. wachten tot de knop afging en de VM terugkwam (Wait-VariantAgentBack: de agent antwoordt weer en de opstarttijd van Windows is veranderd; antwoordt de VM wel maar is Windows niet opnieuw opgestart, dan is de
#      reden no-restart: 'er kwam geen herstart', een eigen uitkomst naast 'de agent antwoordt niet'), met de bewaker van de VM (Set-VmGuardVariant) zodat die niet opgeeft;
#   4. lezen: de taken (Get-VariantTask), de geschiedenis van Taakplanner (Get-VariantHistory), knob.log van de waarnemer (Get-VariantKnobLog) en de staat van de beleidsregels (CiTool --list-policies): afgegaan ja of nee,
#      de afsluitcodes van CiTool en van de herstart, of CiTool terugkeerde, of er een herstart kwam, of de VM terugkwam en welke versie van het beleid na het herstel actief is (en wanneer ze actief werd).
# De pipeline oordeelt niet over een gehandhaafd beleid: de proef zegt wat de knop deed zonder beleid dat haar acties kon blokkeren. Of CiTool.exe of shutdown.exe onder een gehandhaafde lijst draaien, is NIET gemeten
# (daarvoor is een gehandhaafde dummy-lijst nodig; dat is een volgende stap). De test van de VM slaagt nooit (Get-ExperimentProblem). Alleen mode test, alleen op de wegwerp test-VM.

$script:ButtonProofMinutes = 4
# Wat de proef nodig heeft in de teststap: de bouw (het pakket, de stukken en de bouwstap: ongeveer 3 minuten), de knop zelf (4 minuten), de herstart (ongeveer 4 minuten), het lezen (ongeveer 3 minuten) en een marge.
# Het venster van de bewaker (12 minuten na het tijdstip van de knop) is de uiterste grens van het wachten en telt hier niet mee.
$script:ButtonProofMinimumMinutes = 30

# Het beleid dat de proef gebruikt: de verbodsbasis als die in audit staat, anders de toegestane lijst (die altijd een auditkopie kan krijgen als hij in audit staat), anders niets ('').
function Get-ButtonProofRole {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $State
    )

    if ((Get-OptionalProperty -InputObject $State -Name 'DenyAudit' -Default $null) -eq $true) { return 'deny' }
    if ((Get-OptionalProperty -InputObject $State -Name 'AllowAudit' -Default $null) -eq $true) { return 'allow' }
    return ''
}

function Get-ButtonProofRoleName {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Role
    )

    if ($Role -eq 'allow') { return 'de toegestane lijst' }
    if ($Role -eq 'deny') { return 'de verbodsbasis' }
    return 'geen beleid'
}

# De feiten van de proef uit wat de stappen lazen: of de knop afging (en waaruit dat volgt), de afsluitcodes, of de VM terugkwam en welke versie van het beleid daarna actief is. Alleen wat gemeten is, staat erin;
# een feit dat niet te lezen was, is $null of leeg (de tekst zegt dan 'niet gemeten'). Pure functie: de tests voeren hem met gemaakte gegevens.
function Get-ButtonProofFacts {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $State
    )

    $role = [string] $State.Role
    $before = $State.Before
    $wait = $State.Wait
    $reachable = ((Get-OptionalProperty -InputObject $State -Name 'Reachable' -Default $false) -eq $true)
    $back = ($null -ne $wait -and (Get-OptionalProperty -InputObject $wait -Name 'Back' -Default $false) -eq $true)
    # De laatste staat van het wachten telt alleen als de VM nu antwoordt: anders is ze van voor de herstart en zou ze de toestand van voor de knop als die van erna tonen.
    $after = $(if ($null -ne $wait -and ($back -or $reachable)) { Get-OptionalProperty -InputObject $wait -Name 'State' -Default $null } else { $null })
    $task = $State.Task
    $history = $State.History
    $readingBefore = Get-VariantRoleReading -Read $before -Role $(if ($role -eq 'allow') { 'allow' } else { 'deny' })
    $readingAfter = Get-VariantRoleReading -Read $after -Role $(if ($role -eq 'allow') { 'allow' } else { 'deny' })
    $afterRead = ($null -ne $after -and (Get-OptionalProperty -InputObject $after -Name 'Ok' -Default $false) -eq $true)
    $recoveryVersion = [string] (Get-VariantBuildField -Build $State.Build -Role $(if ($role -eq 'allow') { 'allow' } else { 'deny' }) -Name 'recoveryVersion')
    $bootBefore = Get-OptionalProperty -InputObject $before -Name 'Boot' -Default $null
    $bootAfter = $(if ($afterRead) { Get-OptionalProperty -InputObject $after -Name 'Boot' -Default $null } else { $null })
    $advanced = ($bootBefore -is [datetime] -and $bootAfter -is [datetime] -and $bootAfter -gt $bootBefore)
    $versionAfter = $(if ($afterRead) { [string] $readingAfter.Version } else { '' })

    $historyOk = ($null -ne $history -and (Get-OptionalProperty -InputObject $history -Name 'Ok' -Default $false) -eq $true)
    $historyEnabled = $(if ($historyOk) { Get-OptionalProperty -InputObject $history -Name 'Enabled' -Default $null } else { $null })
    $historyCount = $(if ($historyOk) { [int] (Get-OptionalProperty -InputObject $history -Name 'Count' -Default 0) } else { -1 })
    $actionsStarted = $(if ($historyOk) { [int] (Get-OptionalProperty -InputObject $history -Name 'ActionsStarted' -Default 0) } else { -1 })
    $historyStarted = $(if ($historyOk) { Get-OptionalProperty -InputObject $history -Name 'Started' -Default $null } else { $null })
    $taskOk = ($null -ne $task -and (Get-OptionalProperty -InputObject $task -Name 'Ok' -Default $false) -eq $true)
    $taskRan = $(if ($taskOk) { Get-OptionalProperty -InputObject $task -Name 'Ran' -Default $null } else { $null })

    # Wat Taakplanner van CiTool vastlegde: wanneer de actie begon en eindigde, en of Taakplanner de taak stopte (gebeurtenis 329) omdat CiTool niet terugkeerde.
    $events = $(if ($historyOk) { @(Get-OptionalProperty -InputObject $history -Name 'Events' -Default @()) } else { @() })
    $ciStart = @($events | Where-Object { $_.Id -eq 200 -and $_.Action -like 'citool*' } | Select-Object -First 1)
    $ciEnd = @($events | Where-Object { $_.Id -eq 201 -and $_.Action -like 'citool*' } | Select-Object -First 1)
    $stopped = @($events | Where-Object { $_.Id -eq 329 -and $_.Task -ne 'herstart' })
    $ciStartUtc = $(if ($ciStart.Count -gt 0) { $ciStart[0].Time } else { $null })
    $ciEndUtc = $(if ($ciEnd.Count -gt 0) { $ciEnd[0].Time } else { $null })

    # Wat de waarnemer zag (knob.log); de tijden zijn die van de klok van de VM, dus het tijdstip van de knop komt uit de resultaatregel van de bouwstap.
    $knob = Get-OptionalProperty -InputObject $State -Name 'Knob' -Default $null
    $fireVm = ConvertTo-LayersUtc -Text (ConvertTo-VariantFieldText -Value (Get-OptionalProperty -InputObject (Get-OptionalProperty -InputObject $State.Build -Name 'Json' -Default $null) -Name 'fireUtc' -Default ''))
    $knobFacts = Get-VariantKnobFacts -Knob $knob -Role $(if ($role -eq 'allow') { 'allow' } else { 'deny' }) -RecoveryVersion $recoveryVersion -FireVm $fireVm
    # Een gebeurtenis 201 met afsluitcode 0 zegt zeker dat CiTool terugkeerde. Een 201 met een andere code kan ook het afbreken door de herstart zijn (op 2026.12.8 kwam 201 met 0x8007050B op het moment dat de herstart
    # begon, terwijl de waarnemer CiTool nog zag draaien): dan weegt wat de waarnemer zag zwaarder.
    $ciReturned = $null
    if ($stopped.Count -gt 0) { $ciReturned = $false }
    elseif ($ciEnd.Count -gt 0 -and [string] $ciEnd[0].Code -eq '0') { $ciReturned = $true }
    elseif ($null -ne $knobFacts.CiToolReturned) { $ciReturned = [bool] $knobFacts.CiToolReturned }
    elseif ($ciEnd.Count -gt 0) { $ciReturned = $true }

    # Of er een herstart kwam: de VM antwoordt met een nieuwe opstarttijd (restarted), antwoordt maar is niet opnieuw opgestart (no-restart), antwoordt niet (unreachable) of is niet te beoordelen (unknown).
    $restart = 'unknown'
    if ($back) { $restart = 'restarted' }
    elseif (-not ($back -or $reachable)) { $restart = 'unreachable' }
    elseif ($afterRead -and -not $advanced) { $restart = 'no-restart' }

    $evidence = [System.Collections.Generic.List[string]]::new()
    $fired = $null
    if ($historyEnabled -eq $true -and $historyCount -gt 0 -and ($actionsStarted -gt 0 -or $historyStarted -is [datetime])) {
        $fired = $true
        $evidence.Add("Taakplanner legde vast dat de taak begon$(if ($historyStarted -is [datetime]) { " om $(Format-LayersTime -Time $historyStarted)" }) en $actionsStarted acties startte")
    }
    if ($taskRan -eq $true) {
        $fired = $true
        $lastRun = Get-OptionalProperty -InputObject $task -Name 'LastRunUtc' -Default $null
        $evidence.Add("de taak heeft een laatste uitvoering$(if ($lastRun -is [datetime]) { " om $(Format-LayersTime -Time $lastRun)" }) (uitkomst $(Get-OptionalProperty -InputObject $task -Name 'LastResult' -Default 'onbekend'))")
    }
    if ($back -and $advanced -and $recoveryVersion -and $versionAfter -eq $recoveryVersion) {
        $fired = $true
        $evidence.Add('de VM is herstart en de herstelversie van het beleid is actief')
    }
    if ($knobFacts.RecoveryUtc -is [datetime]) {
        $fired = $true
        $evidence.Add("de waarnemer (knob.log) zag de herstelversie van het beleid actief worden om $(Format-LayersTime -Time $knobFacts.RecoveryUtc)")
    }
    if ($null -eq $fired -and $taskRan -eq $false) {
        $fired = $false
        $evidence.Add('de taak bestaat en heeft nooit gelopen')
    }

    $language = $(if ($afterRead) { [string] (Get-OptionalProperty -InputObject $after -Name 'Language' -Default '') } else { '' })
    return [pscustomobject]@{
        Role = $role
        RoleName = (Get-ButtonProofRoleName -Role $role)
        Minutes = [int] $State.Minutes
        VersionBefore = [string] $readingBefore.Version
        AuditBefore = $readingBefore.Audit
        ActiveBefore = [string] $readingBefore.Active
        VersionRecovery = $recoveryVersion
        VersionAfter = $versionAfter
        AuditAfter = $(if ($afterRead) { $readingAfter.Audit } else { $null })
        ActiveAfter = $(if ($afterRead) { [string] $readingAfter.Active } else { '' })
        BootBefore = $bootBefore
        BootAfter = $bootAfter
        BootAdvanced = $advanced
        Back = $back
        BackSeconds = $(if ($null -ne $wait) { [int] (Get-OptionalProperty -InputObject $wait -Name 'Seconds' -Default 0) } else { 0 })
        WaitReason = $(if ($null -ne $wait) { [string] (Get-OptionalProperty -InputObject $wait -Name 'Reason' -Default '') } else { '' })
        Reachable = ($back -or $reachable)
        Restart = $restart
        RestartTaskRan = $(if ($taskOk) { Get-OptionalProperty -InputObject $task -Name 'RestartRan' -Default $null } else { $null })
        CiToolStartUtc = $ciStartUtc
        CiToolEndUtc = $ciEndUtc
        CiToolSeconds = $(if ($ciStartUtc -is [datetime] -and $ciEndUtc -is [datetime]) { [int] [math]::Round(($ciEndUtc - $ciStartUtc).TotalSeconds) } else { $null })
        CiToolStopped = ($stopped.Count -gt 0)
        CiToolReturned = $ciReturned
        Knob = $knobFacts
        ObserverPlaced = (Get-OptionalProperty -InputObject $State -Name 'ObserverOnAtBuild' -Default $null)
        Fired = $fired
        FiredEvidence = ($evidence -join '; ')
        HistoryEnabled = $historyEnabled
        HistoryCount = $historyCount
        ActionsStarted = $actionsStarted
        ActionsDone = $(if ($historyOk) { [int] (Get-OptionalProperty -InputObject $history -Name 'ActionsDone' -Default 0) } else { -1 })
        ActionFailures = $(if ($historyOk) { [int] (Get-OptionalProperty -InputObject $history -Name 'ActionFailures' -Default 0) } else { -1 })
        CiExits = @($(if ($historyOk) { @(Get-OptionalProperty -InputObject $history -Name 'CiExits' -Default @()) } else { @() }))
        RebootExit = $(if ($historyOk) { [string] (Get-OptionalProperty -InputObject $history -Name 'RebootExit' -Default '') } else { '' })
        TaskRan = $taskRan
        TaskResult = $(if ($taskOk) { [string] (Get-OptionalProperty -InputObject $task -Name 'LastResult' -Default '') } else { '' })
        Language = $language
    }
}

# De proef uitvoeren (de haak Run van de tabel). Geeft altijd een object in de vorm van Invoke-AppIdExperiment, met extra velden: Ok zegt of de proef liep en wat ze las (ook als de knop niet werkte: dat is dan de
# uitkomst; Ok is onwaar bij een proef die niet kon beginnen of afbrak, met de reden in Detail), Skipped dat er te weinig tijd was of de bewaker van de VM opgaf, Data de feiten (Get-ButtonProofFacts) en History,
# Task, Before en Wait wat de stappen lazen. Gooit niet.
function Invoke-ButtonProof {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [string] $Name,

        [AllowNull()]
        [object] $Context = $null
    )

    $state = [pscustomobject]@{
        Name = $Name; Attempted = $true; Ok = $false; Skipped = $false; Detail = ''; Data = $null; Lines = @(); Truncated = $false
        StartedUtc = $null; FinishedUtc = $null; Seconds = 0
        Phase = 'start'; Role = ''; Minutes = $script:ButtonProofMinutes; Reachable = $false
        Build = $null; Before = $null; Wait = $null; Task = $null; History = $null; Knob = $null
        PlacedUtc = $null; FireUtc = $null; GraceUntilUtc = $null; BackUtc = $null; HistoryOnAtBuild = $null; ObserverOnAtBuild = $null; BootEvidence = $null
    }
    $guard = $null
    try {
        Assert-ExperimentTarget -Session $Session
        $clock = $Session.Clock
        $state.StartedUtc = & $clock
        $remaining = Get-RunRemainingMinutes -Clock $clock
        if ($null -ne $remaining -and $remaining -lt $script:ButtonProofMinimumMinutes) {
            $state.Skipped = $true
            $state.Detail = "er zijn nog maar $([int] [math]::Floor([math]::Max(0, $remaining))) minuten over in deze stap en de proef begint pas bij minstens $($script:ButtonProofMinimumMinutes)"
            return $state
        }
        if (Test-VmGuardGaveUp) {
            $state.Skipped = $true
            $state.Detail = 'de bewaker van de VM gaf op: de VM antwoordt niet, dus er is niets te bouwen of te lezen'
            return $state
        }
        $guard = Get-VmGuardFor -ResourceGroup ([string] $Session.ResourceGroup) -VmName ([string] $Session.VmName)

        $state.Phase = 'staat-voor'
        $before = Get-VariantState -Session $Session
        $state.Before = $before
        if (-not $before.Ok) {
            if ($before.Skipped) { $state.Skipped = $true }
            $state.Detail = "de staat van de beleidsregels voor de proef is niet te lezen: $($before.Detail)"
            return $state
        }
        if ($before.Boot -isnot [datetime]) {
            $state.Detail = 'de opstarttijd van de VM voor de proef is niet te lezen: zonder die tijd is niet vast te stellen dat de VM door de knop is herstart'
            return $state
        }
        $role = Get-ButtonProofRole -State $before
        if (-not $role) {
            $state.Detail = "geen van de beleidsregels van het image staat in audit volgens CiTool (verbodsbasis: $(if ($before.DenyVersion) { "versie $($before.DenyVersion)" } else { 'niet gelezen' }), toegestane lijst: $(if ($before.AllowVersion) { "versie $($before.AllowVersion)" } else { 'niet gelezen' })): er is geen onschuldig auditbeleid om een herstelkopie van te maken"
            return $state
        }
        $state.Role = $role

        $state.Phase = 'pakket'
        $repository = [string] (Get-OptionalProperty -InputObject $Context -Name 'RepositoryRoot' -Default '')
        if (-not $repository) { $repository = Get-ImageRepositoryRoot }
        try {
            $package = New-AppControlVariantPackage -RepositoryRoot $repository -Policies $role
        }
        catch {
            $state.Detail = "het pakket met de bronnen kon niet worden gemaakt: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)"
            return $state
        }

        $state.Phase = 'bouwen'
        $build = Invoke-VariantBuild -Session $Session -Package $package -Minutes $script:ButtonProofMinutes -Policies $role
        $state.Build = $build
        if (-not $build.Ok) {
            $state.Detail = "de herstelknop is niet geplaatst: $($build.Detail)"
            return $state
        }
        $placed = & $clock
        $state.PlacedUtc = $placed
        $historyFlag = [string] (Get-OptionalProperty -InputObject $build.Json -Name 'history' -Default '')
        $state.HistoryOnAtBuild = $(if ($historyFlag -eq 'true') { $true } elseif ($historyFlag -eq 'false') { $false } else { $null })
        $observerFlag = [string] (Get-OptionalProperty -InputObject $build.Json -Name 'observer' -Default '')
        $state.ObserverOnAtBuild = $(if ($observerFlag -eq 'true') { $true } elseif ($observerFlag -eq 'false') { $false } else { $null })
        $nowVm = ConvertTo-LayersUtc -Text (ConvertTo-VariantFieldText -Value (Get-OptionalProperty -InputObject $build.Json -Name 'nowUtc' -Default ''))
        $fireVm = ConvertTo-LayersUtc -Text (ConvertTo-VariantFieldText -Value (Get-OptionalProperty -InputObject $build.Json -Name 'fireUtc' -Default ''))
        $state.FireUtc = $(if ($null -ne $nowVm -and $null -ne $fireVm) { $placed.AddSeconds(($fireVm - $nowVm).TotalSeconds) } else { $placed.AddMinutes($script:ButtonProofMinutes) })
        $state.GraceUntilUtc = $state.FireUtc.AddMinutes($script:VariantRestartMarginMinutes)
        # Vanaf hier is de knop er: de bewaker wacht op de VM tot het tijdstip van de knop plus de herstart voorbij is, in plaats van na 10 minuten op te geven.
        if ($null -ne $guard) { Set-VmGuardVariant -Guard $guard -RecoveryUtc $state.FireUtc -MarginMinutes $script:VariantRestartMarginMinutes }
        Write-SafeLine "De herstelknop is op de test-VM geplaatst (proef, zonder gehandhaafd beleid): ze gaat af om $(Format-UtcStamp -Time $state.FireUtc) (venster tot $(Format-UtcStamp -Time $state.GraceUntilUtc))."

        $state.Phase = 'wachten'
        $variant = New-AppControlVariantState -Settings ([pscustomobject]@{ AppControlVariant = [pscustomobject]@{ RecoveryMinutes = $script:ButtonProofMinutes; DenyBase = 'audit'; AllowList = 'audit' } }) -Policies $role
        $variant.BootBeforeUtc = $before.Boot
        $variant.RecoveryUtc = $state.FireUtc
        $variant.GraceUntilUtc = $state.GraceUntilUtc
        $wait = Wait-VariantAgentBack -Session $Session -State $variant
        $state.Wait = $wait
        if ($wait.Back) { $state.BackUtc = & $clock }

        # Lezen wat er te lezen is: alleen als de VM antwoordt (ze kwam terug, of ze draaide gewoon door omdat de knop niet afging). De laatste staat van het wachten kan van voor de herstart zijn: of de VM nu antwoordt, zegt de
        # instance view (goedkoop, geen Run Command).
        $state.Reachable = [bool] $wait.Back
        if (-not $state.Reachable) {
            $state.Reachable = ((Get-AzVmAgentStatusText -ResourceGroup ([string] $Session.ResourceGroup) -VmName ([string] $Session.VmName)) -eq 'Ready')
        }
        # De VM kwam niet terug: wat Azure zonder agent zegt staat in de sectie 'Opstartbewijs zonder agent' (BootEvidence.Lib.ps1; naast de lezing die het wachten zelf deed na 10 minuten).
        if (-not $state.Reachable) {
            $state.BootEvidence = Read-VmBootEvidence -ResourceGroup ([string] $Session.ResourceGroup) -VmName ([string] $Session.VmName) -Reason 'de proef van de herstelknop: de VM kwam niet terug binnen het venster' -Force -Clock $Session.Clock
        }
        if ($state.Reachable) {
            $state.Phase = 'lezen'
            $state.Task = Get-VariantTask -Session $Session
            $state.History = Get-VariantHistory -Session $Session
            $state.Knob = Get-VariantKnobLog -Session $Session
        }
        $state.Phase = 'klaar'
        $state.Data = Get-ButtonProofFacts -State $state
        $state.Ok = $true
    }
    catch {
        $state.Ok = $false
        $state.Detail = "de proef brak af in de stap $($state.Phase): $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)"
    }
    finally {
        Stop-VariantGuard -Guard $guard
        if ($null -eq $state.FinishedUtc) { $state.FinishedUtc = & $Session.Clock }
        if ($state.StartedUtc -is [datetime] -and $state.FinishedUtc -is [datetime]) { $state.Seconds = [int] ($state.FinishedUtc - $state.StartedUtc).TotalSeconds }
    }
    return $state
}

function Test-ButtonProofCiToolOk {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Data
    )

    $exits = @(Get-OptionalProperty -InputObject $Data -Name 'CiExits' -Default @())
    return ($exits.Count -gt 0 -and @($exits | Where-Object { $_ -ne '0' }).Count -eq 0)
}

# Werkte de knop? Drie voorwaarden, alle drie uit metingen: (a) de herstelversie van het beleid is actief geworden (volgens knob.log zag de waarnemer ze, of volgens CiTool --list-policies na de herstart), (b) Windows is opnieuw
# opgestart en (c) de VM kwam terug. De afsluitcode van CiTool is GEEN voorwaarde: ze is informatie. Aanleiding: de proef van 26 december 2026 op 2026.12.8 (run 51931185896): het herstelbeleid was 1 seconde na het tijdstip van
# de knop actief, CiTool.exe bleef daarna draaien (nog bij +112 s) en gebeurtenis 201 van Taakplanner (code 0x8007050B, ERROR_DRIVER_PROCESS_TERMINATED) kwam precies 120 seconden na het begin van de actie, het moment waarop
# de herstart begon: de code is het gevolg van de herstart die CiTool afbrak, niet van een mislukte knop [AFGELEID uit de tijden]. Waarom CiTool in een taak niet terugkeert, is niet vastgesteld.
function Test-ButtonProofWorked {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Data
    )

    if ($null -eq $Data) { return $false }
    $recovery = [string] (Get-OptionalProperty -InputObject $Data -Name 'VersionRecovery' -Default '')
    if (-not $recovery) { return $false }
    $observerSaw = ((Get-OptionalProperty -InputObject (Get-OptionalProperty -InputObject $Data -Name 'Knob' -Default $null) -Name 'RecoveryUtc' -Default $null) -is [datetime])
    $listed = ([string] (Get-OptionalProperty -InputObject $Data -Name 'VersionAfter' -Default '') -eq $recovery)
    $restarted = ([string] (Get-OptionalProperty -InputObject $Data -Name 'Restart' -Default '') -eq 'restarted')
    $back = ((Get-OptionalProperty -InputObject $Data -Name 'Back' -Default $false) -eq $true)
    return (($observerSaw -or $listed) -and $restarted -and $back)
}

# Een afsluitcode van CiTool anders dan 0 bij een knop die werkte: alleen informatie, geen reden voor DEELS. Leeg als er geen code is, alle codes 0 zijn of de knop niet werkte. Een tekst voor achter de afsluitcode.
function Get-ButtonProofCiToolInfo {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Data
    )

    $exits = @(Get-OptionalProperty -InputObject $Data -Name 'CiExits' -Default @())
    if (@($exits | Where-Object { [string] $_ -ne '0' }).Count -eq 0 -or -not (Test-ButtonProofWorked -Data $Data)) { return '' }
    $stopped = ((Get-OptionalProperty -InputObject $Data -Name 'CiToolStopped' -Default $false) -eq $true)
    $returned = Get-OptionalProperty -InputObject $Data -Name 'CiToolReturned' -Default $null
    if ($returned -eq $false -and -not $stopped) {
        return ' (alleen informatie, de knop werkte: de herstelversie is actief en de VM herstartte; CiTool bleef draaien tot de herstart haar afbrak en deze code is het gevolg van de herstart, niet van een mislukte knop [AFGELEID uit de tijden])'
    }
    return ' (alleen informatie, de knop werkte: de herstelversie is actief en de VM herstartte; waarom CiTool een andere code dan 0 gaf, is niet vastgesteld)'
}

# Deed de knop wat ze moest doen? applied (afgegaan en Test-ButtonProofWorked: de herstelversie is actief geworden, Windows is opnieuw opgestart en de VM kwam terug; de afsluitcode van CiTool telt niet mee), partial (afgegaan en
# de VM kwam terug, maar de herstelversie is niet actief geworden: een herstart zonder herstelbeleid) of failed (niet afgegaan, of de VM kwam niet terug). De haak Effect van de tabel.
function Get-ButtonProofEffect {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Data,

        [AllowNull()]
        [object] $Experiment = $null
    )

    if ($null -eq $Data) { return 'failed' }
    $fired = Get-OptionalProperty -InputObject $Data -Name 'Fired' -Default $null
    $back = ((Get-OptionalProperty -InputObject $Data -Name 'Back' -Default $false) -eq $true)
    if ($fired -ne $true -or -not $back) { return 'failed' }
    if (Test-ButtonProofWorked -Data $Data) { return 'applied' }
    return 'partial'
}

# Wat de proef over CiTool weet, in een zin: de afsluitcode uit de geschiedenis van Taakplanner (en of Taakplanner de taak stopte omdat CiTool niet terugkeerde) en wat de waarnemer zag (knob.log).
function Get-ButtonProofCiToolText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Data
    )

    $exits = @(Get-OptionalProperty -InputObject $Data -Name 'CiExits' -Default @())
    $stopped = ((Get-OptionalProperty -InputObject $Data -Name 'CiToolStopped' -Default $false) -eq $true)
    $seconds = Get-OptionalProperty -InputObject $Data -Name 'CiToolSeconds' -Default $null
    $returned = Get-OptionalProperty -InputObject $Data -Name 'CiToolReturned' -Default $null
    $text = $(if ($exits.Count -gt 0) { "CiTool gaf afsluitcode $(@($exits | ForEach-Object { Format-VariantResultCode -Code ([string] $_) }) -join ' en ')" } else { 'de afsluitcode van CiTool is NIET gemeten (de geschiedenis van Taakplanner gaf er geen)' })
    if ($stopped) { $text += "; Taakplanner stopte de taak (gebeurtenis 329) omdat CiTool niet terugkeerde$(if ($null -ne $seconds) { " (de actie duurde $seconds s)" })" }
    elseif ($returned -eq $false) { $text += '; volgens de waarnemer keerde CiTool NIET terug voor de herstart' }
    elseif ($returned -eq $true -and $exits.Count -eq 0) { $text += '; volgens de waarnemer keerde CiTool wel zelf terug' }
    return ($text + (Get-ButtonProofCiToolInfo -Data $Data))
}

# Wat de proef las in een zin. De haak Outcome van de tabel.
function Get-ButtonProofOutcome {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Effect,

        [AllowNull()]
        [object] $Data,

        [AllowNull()]
        [object] $Experiment = $null
    )

    $seconds = [int] (Get-OptionalProperty -InputObject $Experiment -Name 'Seconds' -Default 0)
    $roleName = [string] (Get-OptionalProperty -InputObject $Data -Name 'RoleName' -Default 'het beleid')
    $fired = Get-OptionalProperty -InputObject $Data -Name 'Fired' -Default $null
    $firedText = $(if ($fired -eq $true) { "de knop ging af ($(Get-OptionalProperty -InputObject $Data -Name 'FiredEvidence' -Default ''))" } elseif ($fired -eq $false) { "de knop ging NIET af ($(Get-OptionalProperty -InputObject $Data -Name 'FiredEvidence' -Default ''))" } else { 'of de knop afging is niet te zeggen (de VM was niet te lezen)' })
    $ciText = Get-ButtonProofCiToolText -Data $Data
    $restart = [string] (Get-OptionalProperty -InputObject $Data -Name 'Restart' -Default '')
    $backText = $(if ((Get-OptionalProperty -InputObject $Data -Name 'Back' -Default $false) -eq $true) { "de VM kwam terug (de agent antwoordde weer na $(Format-Minute -Seconds ([double] (Get-OptionalProperty -InputObject $Data -Name 'BackSeconds' -Default 0))) minuten wachten; Windows is opnieuw opgestart)" } elseif ($restart -eq 'no-restart') { "er kwam GEEN herstart: de VM antwoordde wel (de agent was Ready) maar Windows is niet opnieuw opgestart (opgestart om $(Format-LayersTime -Time (Get-OptionalProperty -InputObject $Data -Name 'BootAfter' -Default $null)), voor de proef om $(Format-LayersTime -Time (Get-OptionalProperty -InputObject $Data -Name 'BootBefore' -Default $null)))" } else { "de VM kwam NIET terug binnen het venster ($(Get-OptionalProperty -InputObject $Data -Name 'WaitReason' -Default 'onbekend'))" })
    $version = [string] (Get-OptionalProperty -InputObject $Data -Name 'VersionAfter' -Default '')
    $recovery = [string] (Get-OptionalProperty -InputObject $Data -Name 'VersionRecovery' -Default '')
    $versionText = $(if ($version) { "na het herstel is versie $version van $roleName actief (de herstelkopie heeft versie ${recovery}: $(if ($version -eq $recovery) { 'gelijk' } elseif ($restart -eq 'restarted') { 'NIET gelijk: een herstart zonder dat het herstelbeleid actief werd' } else { 'NIET gelijk' }))" } else { "de actieve versie van $roleName na het herstel is NIET gemeten" })
    switch ($Effect) {
        'applied' { return "uitgevoerd in $seconds s: $firedText; $ciText; $backText; $versionText" }
        'partial' { return "DEELS: $firedText; $ciText; $backText; $versionText" }
        default { return "MISLUKT: $firedText; $ciText; $backText; $versionText" }
    }
}

# De verwachting naast wat de proef mat: vier controles (afgegaan, CiTool, de VM terug, de herstelversie actief). De haak Compare van de tabel; het oordeel is een eigen tekst (Verdict).
function Get-ButtonProofCompare {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result,

        [AllowNull()]
        [object] $Pattern = $null
    )

    $experiment = Get-OptionalProperty -InputObject $Result -Name 'Experiment' -Default $null
    $data = Get-OptionalProperty -InputObject $experiment -Name 'Data' -Default $null
    if ($null -eq $data) {
        return @{ Measured = 'de proef gaf geen feiten (zie de uitkomst hierboven).'; Checks = @('unknown'); Verdict = 'NIET vast te stellen: de proef is niet (volledig) gelopen' }
    }
    $fired = Get-OptionalProperty -InputObject $data -Name 'Fired' -Default $null
    $exits = @(Get-OptionalProperty -InputObject $data -Name 'CiExits' -Default @())
    $back = ((Get-OptionalProperty -InputObject $data -Name 'Back' -Default $false) -eq $true)
    $restart = [string] (Get-OptionalProperty -InputObject $data -Name 'Restart' -Default '')
    $ciReturned = Get-OptionalProperty -InputObject $data -Name 'CiToolReturned' -Default $null
    $ciStopped = ((Get-OptionalProperty -InputObject $data -Name 'CiToolStopped' -Default $false) -eq $true)
    $version = [string] (Get-OptionalProperty -InputObject $data -Name 'VersionAfter' -Default '')
    $recovery = [string] (Get-OptionalProperty -InputObject $data -Name 'VersionRecovery' -Default '')
    # De afsluitcode van CiTool telt niet mee voor het oordeel (zie Test-ButtonProofWorked): bij een knop die werkte is een andere code dan 0 informatie en geen tegenspraak.
    $worked = Test-ButtonProofWorked -Data $data
    $checks = [System.Collections.Generic.List[string]]::new()
    $parts = [System.Collections.Generic.List[string]]::new()
    $checks.Add($(if ($fired -eq $true) { 'match' } elseif ($fired -eq $false) { 'contradict' } else { 'unknown' }))
    $parts.Add($(if ($fired -eq $true) { 'de knop ging af' } elseif ($fired -eq $false) { 'de knop ging NIET af' } else { 'of de knop afging is niet te zeggen' }))
    $checks.Add($(if ($exits.Count -gt 0) { if ((Test-ButtonProofCiToolOk -Data $data) -or $worked) { 'match' } else { 'contradict' } } elseif ($ciReturned -eq $false) { if ($worked) { 'match' } else { 'contradict' } } else { 'unknown' }))
    $parts.Add((Get-ButtonProofCiToolText -Data $data))
    $checks.Add($(if ($back) { 'match' } else { 'contradict' }))
    $parts.Add($(if ($back) { 'de VM herstartte en kwam terug' } elseif ($restart -eq 'no-restart') { 'er kwam GEEN herstart (de VM antwoordde wel)' } else { 'de VM kwam NIET terug' }))
    $checks.Add($(if (-not $version -or -not $recovery) { 'unknown' } elseif ($version -eq $recovery) { 'match' } else { 'contradict' }))
    $parts.Add($(if (-not $version) { 'de actieve versie na het herstel is NIET gemeten' } elseif ($version -eq $recovery) { "de herstelversie $recovery is actief" } else { "versie $version is actief, niet de herstelversie $recovery" }))
    $ciPart = $(if ($exits.Count -gt 0) { "CiTool gaf afsluitcode $(@($exits | ForEach-Object { Format-VariantResultCode -Code ([string] $_) }) -join ' en ')$(if (Get-ButtonProofCiToolInfo -Data $data) { ' (alleen informatie, zie de meting hierboven)' })" } else { 'de afsluitcode van CiTool is NIET gemeten (de herstelversie is wel actief, dus CiTool werkte het beleid bij)' })
    $ciNote = $(if ($ciStopped -or $ciReturned -eq $false) { ' CiTool keerde in deze proef NIET terug: de herstart wacht daar niet meer op (een eigen taak), maar waarom CiTool in een taak niet terugkeert, is niet vastgesteld.' } else { '' })
    $verdict = switch (Get-ButtonProofEffect -Data $data -Experiment $experiment) {
        'applied' { "de herstelknop werkte in deze proef: ze ging af, $ciPart, de VM herstartte en kwam terug en de herstelversie is actief. Dat is zonder gehandhaafd beleid gemeten: of de knop ook werkt als een gehandhaafd beleid haar acties kan blokkeren, is NIET gemeten.$ciNote" }
        'partial' { "de herstelknop werkte in deze proef maar DEELS (zie hierboven welke controle niet klopte)$(if ($back -and $version -and $recovery -and $version -ne $recovery) { ': de VM herstartte maar het herstelbeleid is niet actief geworden' }); zonder gehandhaafd beleid, dus een gehandhaafd beleid verklaart dit niet.$ciNote" }
        default { "de herstelknop werkte in deze proef NIET ($(if ($restart -eq 'no-restart') { 'er kwam GEEN herstart: de VM antwoordde wel maar Windows is niet opnieuw opgestart' } else { 'ze ging niet af of de VM kwam niet terug' })); dit is zonder gehandhaafd beleid gemeten, dus de knop zelf werkt niet zoals bedoeld.$ciNote" }
    }
    return @{ Measured = "$($parts -join '; ')."; Checks = @($checks); Verdict = $verdict }
}

# De tabel van de sectie: per stap wat de proef deed of las, de ruwe regels van de geschiedenis van Taakplanner in een blok en wat niet gemeten is. De haak Section van de tabel. Cellen bevatten geen | en geen backtick.
function Get-ButtonProofSection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result,

        [AllowNull()]
        [object] $Experiment
    )

    if ($null -eq $Experiment -or (Get-OptionalProperty -InputObject $Experiment -Name 'Ok' -Default $false) -ne $true) { return @() }
    $data = $Experiment.Data
    if ($null -eq $data) { return @() }
    $cell = { param([string] $Text, [int] $Max = 700) (ConvertTo-DiagnoseLine -Text $Text -MaxLength $Max).Replace('|', '/') }
    $audit = { param($Value) if ($Value -eq $true) { 'audit' } elseif ($Value -eq $false) { 'gehandhaafd' } else { 'onbekend' } }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('')
    $lines.Add('| Stap | Wat de proef deed of las |')
    $lines.Add('|---|---|')
    $add = { param([string] $Step, [string] $Text, [int] $Max = 700) $lines.Add("| $(& $cell $Step) | $(& $cell $Text $Max) |") }

    $historyFlag = $Experiment.HistoryOnAtBuild
    $observerFlag = Get-OptionalProperty -InputObject $Experiment -Name 'ObserverOnAtBuild' -Default $null
    $buildJson = Get-OptionalProperty -InputObject (Get-OptionalProperty -InputObject $Experiment -Name 'Build' -Default $null) -Name 'Json' -Default $null
    $fireVm = ConvertTo-LayersUtc -Text (ConvertTo-VariantFieldText -Value (Get-OptionalProperty -InputObject $buildJson -Name 'fireUtc' -Default ''))
    & $add 'Plaatsing' "de bouwstap maakte op de VM een herstelkopie van $($data.RoleName) (versie $($data.VersionBefore), auditkopie met versie $($data.VersionRecovery)) en plaatste twee eenmalige taken (SYSTEM) om $(Format-LayersTime -Time $Experiment.FireUtc) ($($data.Minutes) minuten na het plaatsen om $(Format-LayersTime -Time $Experiment.PlacedUtc); klok van de runner): RISE-Variant-Recovery (CiTool.exe --update-policy met de herstelkopie) en RISE-Variant-Restart (shutdown /r /f /t $($script:VariantRestartSeconds): de herstart is gepland $($script:VariantRestartSeconds) seconden later en wacht niet op CiTool); dezelfde taken als in een gehandhaafde ronde, zonder gehandhaafd beleid" 900
    & $add 'Instrumenten' "de waarnemer RISE-Variant-Observer (30 seconden voor het tijdstip van de knop, schrijft elke 10 seconden in knob.log) stond bij het plaatsen $(if ($observerFlag -eq $true) { 'aan' } elseif ($observerFlag -eq $false) { 'NIET aan (het plaatsen mislukte)' } else { 'NIET te zeggen' }); de geschiedenis van Taakplanner stond bij het plaatsen $(if ($historyFlag -eq $true) { 'aan' } elseif ($historyFlag -eq $false) { 'NIET aan (het aanzetten mislukte)' } else { 'NIET te zeggen' })"
    & $add 'Staat voor' "$($data.RoleName): versie $($data.VersionBefore), $(& $audit $data.AuditBefore), geladen $($data.ActiveBefore); Windows opgestart om $(Format-LayersTime -Time $data.BootBefore)"
    $firedText = $(if ($data.Fired -eq $true) { 'JA' } elseif ($data.Fired -eq $false) { 'nee' } else { 'niet te zeggen' })
    & $add 'Afgegaan' "$firedText$(if ($data.FiredEvidence) { ": $($data.FiredEvidence)" } else { '' })"
    $history = $Experiment.History
    & $add 'Acties volgens Taakplanner' "$(Get-VariantHistoryText -History $history)$(if ($data.CiExits.Count -gt 0) { "; afsluitcode van CiTool: $((@($data.CiExits | ForEach-Object { Format-VariantResultCode -Code $_ })) -join ' en ')" } else { '' })$(if ($data.RebootExit) { "; afsluitcode van shutdown: $(Format-VariantResultCode -Code $data.RebootExit)" } else { '' })"
    $restartTaskText = $(if ($data.RestartTaskRan -eq $true) { 'de taak RISE-Variant-Restart ging af' } elseif ($data.RestartTaskRan -eq $false) { 'de taak RISE-Variant-Restart is niet afgegaan' } else { 'of de taak RISE-Variant-Restart afging, is niet te zeggen' })
    & $add 'Herstart' $(if ($data.Restart -eq 'restarted') { "JA: Windows is opnieuw opgestart (opgestart om $(Format-LayersTime -Time $data.BootAfter), voor de proef om $(Format-LayersTime -Time $data.BootBefore)); $restartTaskText" } elseif ($data.Restart -eq 'no-restart') { "NEE: er kwam GEEN herstart: de VM antwoordt wel (de agent is Ready) maar Windows is niet opnieuw opgestart (opgestart om $(Format-LayersTime -Time $data.BootAfter), voor de proef om $(Format-LayersTime -Time $data.BootBefore)); $restartTaskText; dit is iets anders dan een agent die niet antwoordt" } elseif ($data.Restart -eq 'unreachable') { "niet te zeggen: de agent antwoordde niet meer binnen het venster, dus de opstarttijd van Windows is niet gelezen (dit is iets anders dan geen herstart: de VM kan zijn herstart en niet zijn teruggekomen)" } else { 'niet te zeggen: de opstarttijd van Windows na de knop is niet gelezen' })
    & $add 'De VM terug' $(if ($data.Back) { "ja: de agent antwoordde weer $(Format-Minute -Seconds ([double] $data.BackSeconds)) minuten nadat de pipeline begon te wachten; Windows opgestart om $(Format-LayersTime -Time $data.BootAfter) (voor de proef om $(Format-LayersTime -Time $data.BootBefore))$(if ($data.Language) { "; taalmodus van Run Command: $($data.Language)" })" } elseif ($data.Restart -eq 'no-restart') { "NEE: er kwam GEEN herstart, dus de VM hoefde niet terug te komen: de agent antwoordde wel (zie de regel Herstart; reden van het wachten: $($data.WaitReason))" } else { "NEE: de agent antwoordde niet meer binnen het venster (tot $(Format-LayersTime -Time $Experiment.GraceUntilUtc); reden: $($data.WaitReason)); wat daarna te lezen was, is niet gelezen; wat Azure zonder de agent over de VM zegt, staat in de sectie 'Opstartbewijs zonder agent'" })
    & $add 'Staat na' $(if ($data.VersionAfter) { "$($data.RoleName): versie $($data.VersionAfter), $(& $audit $data.AuditAfter), geladen $($data.ActiveAfter); verwacht de herstelversie $($data.VersionRecovery): $(if ($data.VersionAfter -eq $data.VersionRecovery) { 'ja' } else { 'NEE' })" } else { 'NIET gemeten: de staat van de beleidsregels na het herstel is niet gelezen' })
    & $add 'De waarnemer (knob.log)' ((Get-VariantKnobText -Knob $Experiment.Knob -Facts $data.Knob -FireVm $fireVm) -join '; ') 1500
    $lines.Add('')
    if ($null -ne $history -and @($history.Lines).Count -gt 0) {
        $lines.Add('De regels van de geschiedenis van Taakplanner (Microsoft-Windows-TaskScheduler/Operational; 100 en 129: de taak begon, 200: een actie begon, 201: een actie was klaar met haar afsluitcode, 203: een actie kon niet starten, 329: de taak is gestopt; taak=herstel is RISE-Variant-Recovery, taak=herstart is RISE-Variant-Restart):')
        $lines.Add('')
        foreach ($line in @(ConvertTo-DiagnoseBlockLine -Line @($history.Lines | Select-Object -First 30))) { $lines.Add($line) }
        $lines.Add('')
    }
    foreach ($line in @(Get-VariantKnobBlockLine -Knob $Experiment.Knob)) { $lines.Add($line) }
    $lines.Add('- Gemeten op 26 december 2026 (run 51895326151, de proef met de oude taak van twee acties): CiTool.exe --update-policy keerde niet uit zichzelf terug, Taakplanner brak de taak na de tijdslimiet van 10 minuten af (gebeurtenis 201 met code 2147943691 op precies 10 minuten na het begin van de actie, daarna 102 en 329, laatste uitkomst 267014), de tweede actie (shutdown) begon nooit en er kwam geen herstart; het herstelbeleid (versie 1.0.0.2) was na afloop wel actief. Waarom CiTool niet terugkeert, is niet gemeten; de hypothese (NIET gemeten) is dat CiTool in een taak zonder console op invoer wacht, zoals de repository aanneemt waar ze CiTool met een lege invoer aanroept. Sindsdien is de herstart een eigen taak, los van CiTool; de proef hierboven laat zien of dat werkt.')
    $lines.Add('- Gemeten op 26 december 2026 (run 51931185896, versie 2026.12.8, de knop met twee taken en de waarnemer): beide taken gingen af om 11:19:36Z; het herstelbeleid (versie 1.0.0.2) stond 1 seconde na het tijdstip van de knop actief (knob.log); CiTool.exe bleef daarna draaien (nog bij +112 s) en eindigde pas toen de herstart het afbrak (gebeurtenis 201 met code 0x8007050B op precies 120 seconden na het begin van de actie; afgeleid: het gevolg van de herstart); shutdown.exe /r /f /t 120 was klaar met code 0, Windows startte opnieuw op om 11:21:52Z en de agent antwoordde weer na 6,6 minuten wachten; na het herstel was versie 1.0.0.2 (audit) actief. De knop werkt dus; de afsluitcode van CiTool is informatie en geen reden voor DEELS. Waarom CiTool in een taak niet terugkeert, is niet vastgesteld.')
    $lines.Add('- NIET gemeten: of de knop onder een gehandhaafd beleid werkt (deze proef draait zonder gehandhaafd beleid; of CiTool.exe, shutdown.exe of powershell.exe onder een gehandhaafde toegestane lijst starten, vraagt een gehandhaafde dummy-lijst), en of de VM ook terugkomt als een gehandhaafd beleid de VM-agent heeft gebroken. De naam van de taak in de gegevens van Taakplanner (\RISE-Variant-Recovery) en de namen van de velden (ActionName, ResultCode) en de betekenis van gebeurtenis 329 zijn afgeleid uit documentatie van derden, niet op deze VM gemeten; foutcode 2147943691 (0x8007050B) is volgens Microsoft Learn (System Error Codes 1000-1299, 2025-07-16) ERROR_DRIVER_PROCESS_TERMINATED (1291) en de pipeline weet niet waarom Taakplanner die code geeft voor een gestopt proces.')
    $lines.Add('')
    return @($lines)
}
