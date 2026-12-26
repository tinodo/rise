Set-StrictMode -Version Latest

# De PROEF van de herstelknop (postBuild.experiment = knop-proef, een regel in de tabel van Experiment.Lib.ps1): werkt de herstelknop van de gehandhaafde variant (AppControlVariant.Lib.ps1) zelf?
# Aanleiding: run 51865733619 (variant 'beide' op 2026.12.6): de gehandhaafde toegestane lijst brak de VM-agent en de herstelknop herstelde hem niet binnen het venster van 70 minuten; wat de taak deed (of ze afging,
# of CiTool slaagde, of de VM herstartte) was niet te lezen, want de VM bleef onbereikbaar. De proef draait de knop ZONDER gehandhaafd beleid, zodat de VM terugkomt en alles te lezen is.
#
# Wat de pipeline doet, als LAATSTE stap van de test (fase after-restart; de VM wordt herstart door de knop zelf, dus alles wat de test meet is dan al gelezen):
#   1. de staat van de beleidsregels lezen (Get-VariantState) en een ONSCHULDIG, al aanwezig auditbeleid kiezen: de verbodsbasis als die in audit staat, anders de toegestane lijst. De proef maakt daar een auditkopie
#      met een hogere versie van, precies zoals de variant dat voor het herstel doet; er wordt niets gehandhaafd en de gehandhaafde variant die het bouwscript ook maakt, wordt nooit geactiveerd;
#   2. de bouwstap van de variant draaien (Build-AppControlVariant.ps1, dezelfde taak en dezelfde acties als in een gehandhaafde ronde: CiTool.exe --update-policy met de herstelkopie, dan shutdown /r) met een
#      korte tijd ($script:ButtonProofMinutes minuten); het script zet ook de geschiedenis van Taakplanner aan (het logboek Microsoft-Windows-TaskScheduler/Operational), waarin Windows zelf van elke actie vastlegt
#      wanneer ze begon en met welke afsluitcode ze eindigde. De taak zelf schrijft dus niets en heeft geen extra acties: wat hier bewezen wordt, is de taak zoals ze in een gehandhaafde ronde draait;
#   3. wachten tot de knop afging en de VM terugkwam (Wait-VariantAgentBack: de agent antwoordt weer en de opstarttijd van Windows is veranderd), met de bewaker van de VM (Set-VmGuardVariant) zodat die niet opgeeft;
#   4. lezen: de taak (Get-VariantTask), de geschiedenis van Taakplanner (Get-VariantHistory) en de staat van de beleidsregels (CiTool --list-policies): afgegaan ja of nee, de afsluitcodes van CiTool en van de
#      herstart, of de VM terugkwam en welke versie van het beleid na het herstel actief is.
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
        Build = $null; Before = $null; Wait = $null; Task = $null; History = $null
        PlacedUtc = $null; FireUtc = $null; GraceUntilUtc = $null; BackUtc = $null; HistoryOnAtBuild = $null; BootEvidence = $null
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

# Deed de knop wat ze moest doen? applied (afgegaan, CiTool geen fout, de VM kwam terug en de herstelversie is actief), partial (afgegaan en de VM kwam terug, maar CiTool gaf een fout of de herstelversie is niet actief)
# of failed (niet afgegaan, of de VM kwam niet terug). De haak Effect van de tabel.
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
    $recovered = ([string] (Get-OptionalProperty -InputObject $Data -Name 'VersionRecovery' -Default '') -ne '' -and [string] (Get-OptionalProperty -InputObject $Data -Name 'VersionAfter' -Default '') -eq [string] (Get-OptionalProperty -InputObject $Data -Name 'VersionRecovery' -Default ''))
    $exits = @(Get-OptionalProperty -InputObject $Data -Name 'CiExits' -Default @())
    $ciBad = (@($exits | Where-Object { $_ -ne '0' }).Count -gt 0)
    if ($recovered -and -not $ciBad) { return 'applied' }
    return 'partial'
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
    $exits = @(Get-OptionalProperty -InputObject $Data -Name 'CiExits' -Default @())
    $ciText = $(if ($exits.Count -gt 0) { "CiTool gaf afsluitcode $($exits -join ' en ')" } else { 'de afsluitcode van CiTool is NIET gemeten (de geschiedenis van Taakplanner gaf er geen)' })
    $backText = $(if ((Get-OptionalProperty -InputObject $Data -Name 'Back' -Default $false) -eq $true) { "de VM kwam terug (de agent antwoordde weer na $(Format-Minute -Seconds ([double] (Get-OptionalProperty -InputObject $Data -Name 'BackSeconds' -Default 0))) minuten wachten)" } else { "de VM kwam NIET terug binnen het venster ($(Get-OptionalProperty -InputObject $Data -Name 'WaitReason' -Default 'onbekend'))" })
    $version = [string] (Get-OptionalProperty -InputObject $Data -Name 'VersionAfter' -Default '')
    $recovery = [string] (Get-OptionalProperty -InputObject $Data -Name 'VersionRecovery' -Default '')
    $versionText = $(if ($version) { "na het herstel is versie $version van $roleName actief (de herstelkopie heeft versie ${recovery}: $(if ($version -eq $recovery) { 'gelijk' } else { 'NIET gelijk' }))" } else { "de actieve versie van $roleName na het herstel is NIET gemeten" })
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
    $version = [string] (Get-OptionalProperty -InputObject $data -Name 'VersionAfter' -Default '')
    $recovery = [string] (Get-OptionalProperty -InputObject $data -Name 'VersionRecovery' -Default '')
    $checks = [System.Collections.Generic.List[string]]::new()
    $parts = [System.Collections.Generic.List[string]]::new()
    $checks.Add($(if ($fired -eq $true) { 'match' } elseif ($fired -eq $false) { 'contradict' } else { 'unknown' }))
    $parts.Add($(if ($fired -eq $true) { 'de knop ging af' } elseif ($fired -eq $false) { 'de knop ging NIET af' } else { 'of de knop afging is niet te zeggen' }))
    $checks.Add($(if ($exits.Count -eq 0) { 'unknown' } elseif (Test-ButtonProofCiToolOk -Data $data) { 'match' } else { 'contradict' }))
    $parts.Add($(if ($exits.Count -eq 0) { 'de afsluitcode van CiTool is NIET gemeten' } else { "CiTool gaf afsluitcode $($exits -join ' en ')" }))
    $checks.Add($(if ($back) { 'match' } else { 'contradict' }))
    $parts.Add($(if ($back) { 'de VM kwam terug' } else { 'de VM kwam NIET terug' }))
    $checks.Add($(if (-not $version -or -not $recovery) { 'unknown' } elseif ($version -eq $recovery) { 'match' } else { 'contradict' }))
    $parts.Add($(if (-not $version) { 'de actieve versie na het herstel is NIET gemeten' } elseif ($version -eq $recovery) { "de herstelversie $recovery is actief" } else { "versie $version is actief, niet de herstelversie $recovery" }))
    $ciPart = $(if ($exits.Count -gt 0) { "CiTool gaf afsluitcode $($exits -join ' en ')" } else { 'de afsluitcode van CiTool is NIET gemeten (de herstelversie is wel actief, dus CiTool werkte het beleid bij)' })
    $verdict = switch (Get-ButtonProofEffect -Data $data -Experiment $experiment) {
        'applied' { "de herstelknop werkte in deze proef: ze ging af, $ciPart, de VM herstartte en kwam terug en de herstelversie is actief. Dat is zonder gehandhaafd beleid gemeten: of de knop ook werkt als een gehandhaafd beleid haar acties kan blokkeren, is NIET gemeten" }
        'partial' { 'de herstelknop werkte in deze proef maar DEELS (zie hierboven welke controle niet klopte); zonder gehandhaafd beleid, dus een gehandhaafd beleid verklaart dit niet' }
        default { 'de herstelknop werkte in deze proef NIET (ze ging niet af of de VM kwam niet terug); dit is zonder gehandhaafd beleid gemeten, dus de knop zelf werkt niet zoals bedoeld' }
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
    $cell = { param([string] $Text) (ConvertTo-DiagnoseLine -Text $Text -MaxLength 700).Replace('|', '/') }
    $audit = { param($Value) if ($Value -eq $true) { 'audit' } elseif ($Value -eq $false) { 'gehandhaafd' } else { 'onbekend' } }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('')
    $lines.Add('| Stap | Wat de proef deed of las |')
    $lines.Add('|---|---|')
    $add = { param([string] $Step, [string] $Text) $lines.Add("| $(& $cell $Step) | $(& $cell $Text) |") }

    $historyFlag = $Experiment.HistoryOnAtBuild
    & $add 'Plaatsing' "de bouwstap maakte op de VM een herstelkopie van $($data.RoleName) (versie $($data.VersionBefore), auditkopie met versie $($data.VersionRecovery)) en plaatste de eenmalige taak RISE-Variant-Recovery (SYSTEM) om $(Format-LayersTime -Time $Experiment.FireUtc) ($($data.Minutes) minuten na het plaatsen om $(Format-LayersTime -Time $Experiment.PlacedUtc); klok van de runner); acties: CiTool.exe --update-policy met de herstelkopie en shutdown /r (dezelfde taak als in een gehandhaafde ronde, geen extra acties); de geschiedenis van Taakplanner stond bij het plaatsen $(if ($historyFlag -eq $true) { 'aan' } elseif ($historyFlag -eq $false) { 'NIET aan (het aanzetten mislukte)' } else { 'NIET te zeggen' })"
    & $add 'Staat voor' "$($data.RoleName): versie $($data.VersionBefore), $(& $audit $data.AuditBefore), geladen $($data.ActiveBefore); Windows opgestart om $(Format-LayersTime -Time $data.BootBefore)"
    $firedText = $(if ($data.Fired -eq $true) { 'JA' } elseif ($data.Fired -eq $false) { 'nee' } else { 'niet te zeggen' })
    & $add 'Afgegaan' "$firedText$(if ($data.FiredEvidence) { ": $($data.FiredEvidence)" } else { '' })"
    $history = $Experiment.History
    & $add 'Acties volgens Taakplanner' "$(Get-VariantHistoryText -History $history)$(if ($data.CiExits.Count -gt 0) { "; afsluitcode van CiTool: $((@($data.CiExits | ForEach-Object { Format-VariantResultCode -Code $_ })) -join ' en ')" } else { '' })$(if ($data.RebootExit) { "; afsluitcode van shutdown: $(Format-VariantResultCode -Code $data.RebootExit)" } else { '' })"
    & $add 'De VM terug' $(if ($data.Back) { "ja: de agent antwoordde weer $(Format-Minute -Seconds ([double] $data.BackSeconds)) minuten nadat de pipeline begon te wachten; Windows opgestart om $(Format-LayersTime -Time $data.BootAfter) (voor de proef om $(Format-LayersTime -Time $data.BootBefore))$(if ($data.Language) { "; taalmodus van Run Command: $($data.Language)" })" } else { "NEE: de agent antwoordde niet meer binnen het venster (tot $(Format-LayersTime -Time $Experiment.GraceUntilUtc); reden: $($data.WaitReason)); wat daarna te lezen was, is niet gelezen; wat Azure zonder de agent over de VM zegt, staat in de sectie 'Opstartbewijs zonder agent'" })
    & $add 'Staat na' $(if ($data.VersionAfter) { "$($data.RoleName): versie $($data.VersionAfter), $(& $audit $data.AuditAfter), geladen $($data.ActiveAfter); verwacht de herstelversie $($data.VersionRecovery): $(if ($data.VersionAfter -eq $data.VersionRecovery) { 'ja' } else { 'NEE' })" } else { 'NIET gemeten: de staat van de beleidsregels na het herstel is niet gelezen' })
    $lines.Add('')
    if ($null -ne $history -and @($history.Lines).Count -gt 0) {
        $lines.Add('De regels van de geschiedenis van Taakplanner (Microsoft-Windows-TaskScheduler/Operational; 100 en 129: de taak begon, 200: een actie begon, 201: een actie was klaar met haar afsluitcode, 203: een actie kon niet starten):')
        $lines.Add('')
        foreach ($line in @(ConvertTo-DiagnoseBlockLine -Line @($history.Lines | Select-Object -First 30))) { $lines.Add($line) }
        $lines.Add('')
    }
    $lines.Add('- NIET gemeten: of de knop onder een gehandhaafd beleid werkt (deze proef draait zonder gehandhaafd beleid; of CiTool.exe of shutdown.exe onder een gehandhaafde toegestane lijst starten, vraagt een gehandhaafde dummy-lijst), en of de VM ook terugkomt als een gehandhaafd beleid de VM-agent heeft gebroken. De naam van de taak in de gegevens van Taakplanner (\RISE-Variant-Recovery) en de namen van de velden (ActionName, ResultCode) zijn afgeleid uit documentatie van derden, niet op deze VM gemeten.')
    $lines.Add('')
    return @($lines)
}
