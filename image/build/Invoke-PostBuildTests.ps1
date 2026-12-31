Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'PostBuild.Lib.ps1')

# De teststap na de build (besluit 15): een test-VM per gallery in postBuild.galleries, de probe en de aanvalstest met Run Command,
# en de uitkomst in de samenvatting. De tests draaien alleen als postBuild.enabled in de configuratie aan staat. Alles in Azure loopt
# via Invoke-AzSafe. De VM wordt altijd verwijderd, ook na een fout; de opruimstap van de run ruimt wat dan nog staat.

# Eén test-VM. Geeft altijd een resultaat terug, ook als een stap mislukt: de fout staat in Failure en het verwijderen van de VM
# gebeurt in finally. Elke test-VM staat in de lijst Sink voordat de eerste uitrol begint, dus hij telt mee voor het budget,
# ook als de uitrol mislukt.
function Invoke-TestVmCycle {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Context,

        [Parameter(Mandatory)]
        [object] $Settings,

        [Parameter(Mandatory)]
        [ValidateSet('audit', 'enforced')]
        [string] $Mode,

        [Parameter(Mandatory)]
        [object] $Plan,

        [Parameter(Mandatory)]
        [object] $PostProfile,

        [Parameter(Mandatory)]
        [string] $ImageVersion,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]] $Sink
    )

    $clock = $Context.Clock
    $sleep = $Context.Sleep
    $group = $Context.RunResourceGroup
    # De modus per beleid (appControl.denyBase en appControl.allowList): bij een gemengde ronde telt de aanvalstest mee en zoekt de pipeline het bewijs voor de ondertekenaars (3076).
    $appControlInfo = Get-AppControlMode -Config $Context.Config
    $session = [pscustomobject]@{
        ResourceGroup = $group
        BuildResourceGroup = [string] (Get-OptionalProperty -InputObject $Context -Name 'BuildResourceGroup' -Default '')
        VmName = $Plan.VmName
        WorkDirectory = $Context.WorkDirectory
        Mode = $Mode
        Sleep = $sleep
        Clock = $clock
    }
    $steps = [System.Collections.Generic.List[object]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()
    $problems = [System.Collections.Generic.List[string]]::new()
    # De foutinjectie van deze run (Experiment.Lib.ps1): alleen mode test met postBuild.experiment; anders leeg. De naam staat ook in het resultaat als de VM de stap niet bereikt. De fase en de stap komen uit de tabel van de experimenten.
    $experimentName = Get-ExperimentRequested -Settings $Settings -Context $Context
    $experimentDefinition = Get-ExperimentDefinition -Name $experimentName
    $experimentPhase = $(if ($null -ne $experimentDefinition) { [string] $experimentDefinition.Phase } else { '' })
    $experimentStep = $(if ($null -ne $experimentDefinition) { [string] $experimentDefinition.Step } else { '' })
    $result = [ordered]@{
        Index = $Plan.Index
        Gallery = $Plan.Gallery
        Region = $Plan.Region
        VmName = $Plan.VmName
        ComputerName = $Plan.ComputerName
        Passed = $false
        Stage = 'voorbereiding'
        Failure = ''
        Problems = @()
        Warnings = @()
        Steps = @()
        Probe = $null
        Acceptance = $null
        Evidence = $null
        PlatformAcl = $null
        PlatformAfter = $null
        Hygiene = $null
        EntraJoin = $null
        FirstBootState = @()
        FirstStart = 'niet bereikt'
        Diagnose = $null
        Restarted = $false
        TimeToReadySeconds = $null
        Deleted = $false
        SafetyNet = $null
        Firewall = $null
        EndState = $null
        Layers = $null
        Early = $null
        Variant = $null
        Ladder = $null
        StartEvidence = $null
        ExperimentName = $experimentName
        Experiment = $null
        FirstCommand = $null
        AcceptanceStartedUtc = $null
        AppControlMode = $Mode
        AppControlPolicies = $(if ($appControlInfo.HasOverride) { "verbodsbasis $($appControlInfo.DenyBase), toegestane lijst $($appControlInfo.AllowList)" } else { '' })
        Overlay = $null
        Reach = $null
        BootEvidence = @()
    }
    $entry = @{ Size = $Settings.VmSize; Minutes = [double] 0; NetworkMinutes = [double] 0; Region = $Plan.Region; Gallery = $Plan.Gallery }
    $started = $null
    $created = $false
    $first = $null
    $second = $null
    $reprobe = $null
    $guard = $null
    # Wat Azure zonder VM-agent over de VM zegt (BootEvidence.Lib.ps1) hoort bij deze test-VM: de lezingen van een vorige VM zijn weg.
    Reset-BootEvidence
    Write-SafeLine "Test-VM $($Plan.Index): gallery $($Plan.Gallery), regio $($Plan.Region), maat $($Settings.VmSize), schijfcontroller $(Get-OptionalProperty -InputObject $Settings -Name 'DiskController' -Default 'SCSI'), modus $Mode."
    try {
        $result.Stage = 'replicatie'
        $replication = Invoke-TimedStep -Steps $steps -Name 'replicatie' -Clock $clock -Action {
            Wait-AzImageVersionReplicated -ResourceGroup $Plan.GalleryResourceGroup -GalleryName $Plan.Gallery `
                -ImageDefinition $Context.Config.imageDefinition -Version $ImageVersion -Region $Plan.Region -Sleep $sleep -Clock $clock
        }
        if ($replication.State -eq 'failed') {
            throw "De replicatie van versie $ImageVersion naar $($Plan.Region) is mislukt. Zonder replicatie is er geen test-VM."
        }
        if ($replication.TimedOut) {
            throw "De replicatie van versie $ImageVersion naar $($Plan.Region) was na $($script:ReplicationTimeoutMinutes) minuten niet klaar."
        }
        if ($replication.State -eq 'not-reported') {
            $warnings.Add('Azure gaf geen replicatiestatus. De test-VM is gemaakt zonder te wachten; het maken uit de exacte versie is dan de controle.')
        }

        $result.Stage = 'vm-maken'
        $vmSecret = New-TestVmPassword
        Register-AzSafeSecret -Value $vmSecret
        $vmDeployment = "rise-testvm-$($Plan.Index)-$($Context.RunId)"
        $vmParameters = New-TestVmParameters -Plan $Plan -Settings $Settings -ImageDefinitionName $Context.Config.imageDefinition `
            -ImageVersion $ImageVersion -Tags $Context.RunTags -ProfileJson $PostProfile.Json -AdminPassword $vmSecret -Phase Vm
        # Eerst valideren: validate maakt niets, dus een sjabloonfout stopt hier en er telt nog geen VM mee.
        [void] (Test-AzDeploymentTemplate -ResourceGroup $group -Name $vmDeployment -TemplateFile $Context.TestVmTemplate `
                -Parameters $vmParameters -WorkDirectory $Context.WorkDirectory -RemoveParameterFile)
        $started = & $clock
        $Sink.Add($entry)
        $created = $true
        [void] (Invoke-TimedStep -Steps $steps -Name 'vm-maken' -Clock $clock -Action {
                Invoke-AzDeployment -ResourceGroup $group -Name $vmDeployment -TemplateFile $Context.TestVmTemplate `
                    -Parameters $vmParameters -WorkDirectory $Context.WorkDirectory -RemoveParameterFile
            })

        # De bewaker van deze VM (SafetyNet.Lib.ps1): elke Run Command loopt erdoor. Hij onthoudt sinds wanneer de VM-agent niet antwoordt en geeft op als dat langer dan
        # 10 minuten duurt zonder dat een veiligheidsnet loopt, zodat een test-VM zonder agent de run nooit meer uren kan vasthouden.
        $guard = Enter-VmGuard -Session $session
        $result.Reach = $guard.Reach

        $result.Stage = 'vm-agent'
        $agent = Invoke-TimedStep -Steps $steps -Name 'vm-agent' -Clock $clock -Action {
            Wait-AzVmAgentReady -ResourceGroup $group -VmName $Plan.VmName -Sleep $sleep -Clock $clock
        }
        if (-not $agent.Ready) {
            throw "De VM-agent van de test-VM was na $($script:AgentTimeoutMinutes) minuten niet Ready (laatste status: $($agent.Status))."
        }

        # De foutinjectie met de fase prestart (Experiment.Lib.ps1; alleen mode test met postBuild.experiment, alleen op deze test-VM; nu appid-prestart): DIRECT nadat de VM-agent antwoordt, in dezelfde stap en voor het veiligheidsnet en voor
        # de extensie van de Entra-join, dus ruim voor apply-profile: de dienst Application Identity starten en wachten tot hij RUNNING is. Het bootst na wat de eigenaar vermoedt dat er in een trage VM gebeurt (de dienst start
        # rond de start van de eerste-start-taak en pakt het beleid in apply-profile dan niet op). De stap gooit niet (wat mislukt, staat in het resultaat) en de test van deze VM telt daarna nooit als geslaagd.
        if ($experimentPhase -ceq 'prestart') {
            $result.Stage = $experimentStep
            $result.Experiment = Invoke-TimedStep -Steps $steps -Name $experimentStep -Clock $clock -Action {
                Invoke-AppIdExperiment -Session $session -Name $experimentName -Context $Context
            }
            foreach ($warning in @(Get-ExperimentWarning -Experiment $result.Experiment)) { $warnings.Add($warning) }
        }

        # Het veiligheidsnet (alleen met postBuild.safetyNetMinutes, alleen op deze test-VM): vlak na de VM-agent en VOOR de extensie van de Entra-join. De eerste start van het
        # image wacht in stap 1 op die join (first-boot.ps1, JoinTimeoutSeconds 1200) en komt dus pas daarna bij apply-profile, waar de firewall dichtgaat; zonder de extensie is er
        # geen join. Het net staat er dus altijd voor die stap draait: er is geen race.
        $safetyMinutes = [int] (Get-OptionalProperty -InputObject $Settings -Name 'SafetyNetMinutes' -Default 0)
        if ($safetyMinutes -gt 0) {
            $result.Stage = 'veiligheidsnet'
            $result.SafetyNet = Invoke-TimedStep -Steps $steps -Name 'veiligheidsnet' -Clock $clock -Action {
                Install-VmSafetyNet -Guard $guard -Minutes $safetyMinutes
            }
            if (-not $result.SafetyNet.Installed) {
                $warnings.Add("Het veiligheidsnet is niet geplaatst: $($result.SafetyNet.InstallDetail). Zonder het net kan een test-VM die zijn VM-agent verliest, niet worden gelezen.")
            }
        }

        if ($Settings.EntraJoin) {
            $result.Stage = 'entra-join'
            [void] (Invoke-TimedStep -Steps $steps -Name 'entra-extensie' -Clock $clock -Action {
                    $joinParameters = New-TestVmParameters -Plan $Plan -Settings $Settings -ImageDefinitionName $Context.Config.imageDefinition `
                        -ImageVersion $ImageVersion -Tags $Context.RunTags -ProfileJson $PostProfile.Json -Phase Entra
                    Invoke-ValidatedAzDeployment -ResourceGroup $group -Name "rise-testvm-$($Plan.Index)-entra-$($Context.RunId)" -TemplateFile $Context.TestVmTemplate `
                        -Parameters $joinParameters -WorkDirectory $Context.WorkDirectory
                })
            # De extensie meldt klaar ook als de join mislukte: de echte staat (AzureAdJoined) komt van dsregcmd op de VM.
            $join = Invoke-TimedStep -Steps $steps -Name 'entra-join' -Clock $clock -Action {
                Wait-EntraJoined -Session $session
            }
            $result.EntraJoin = $join
            if (-not $join.Joined) {
                $join.Evidence = Get-EntraJoinEvidence -Session $session
                throw "De Entra-join is niet gelukt: dsregcmd /status op de VM meldde na $(Format-Minute -Seconds $join.WaitedSeconds) minuten nog AzureAdJoined=$($join.AzureAdJoined) ($($join.Polls) metingen). De extensie AADLoginForWindows meldt klaar, maar dat bewijst de join niet. Het logboek van de extensie staat in de sectie 'Diagnose eerste start'."
            }
        }
        else {
            $warnings.Add('postBuild.entraJoin staat uit. De eerste start van het image wacht dan tevergeefs op de Entra-join.')
        }

        $result.Stage = 'eerste-start'
        $first = Invoke-TimedStep -Steps $steps -Name 'eerste-start' -Clock $clock -Action {
            Wait-ProbeResult -Session $session -TimeoutMinutes $Settings.FirstBootTimeoutMinutes
        }
        if ($first.AgentUnreachable) {
            # De VM-agent antwoordt niet meer en er loopt geen veiligheidsnet dat dat kan herstellen: wachten kost alleen tijd (zie SafetyNet.Lib.ps1).
            throw (Get-AgentUnreachableFailure)
        }
        if ($first.FirstBootFailed) {
            # first-boot.json meldt result=failed: de eerste start is klaar en verandert niet meer zonder een nieuwe start. Wachten kost alleen tijd; de diagnose volgt direct (catch hieronder).
            throw (Get-FirstBootFailedFailure -Wait $first -Phase 'De eerste start' -LimitMinutes $Settings.FirstBootTimeoutMinutes)
        }
        if ($first.TimedOut) {
            # Antwoordde de VM aan het einde van de wachttijd niet, dan zegt de melding sinds wanneer (de bewaker geeft na AgentGiveUpMinutes op; de diagnose probeert het eerst nog).
            throw "De eerste start was na $($Settings.FirstBootTimeoutMinutes) minuten niet klaar. Laatste staat van de probe: $($first.Kind) ($($first.Polls) metingen$(if ($first.Detail) { "; $($first.Detail)" } else { '' })).$(Get-ProofPendingNote -Kind $first.Kind -PendingSeconds $first.PendingSeconds)$(Get-VmSilenceNote -Guard $guard)"
        }
        $result.FirstStart = 'geslaagd'
        # De eerste start is klaar, dus apply-profile (de laatste stap) heeft de firewall dichtgezet: alle Run Commands vanaf hier slaagden of mislukten met de firewall dicht. De markering
        # laat de pipeline later tellen hoeveel er slaagden (EndState.Lib.ps1, de sectie 'Geblokkeerd in de eindstand').
        Set-VmGuardMark -Guard $guard -Name 'firewall-dicht'
        # De eerste start is klaar: een net dat daarna nog afgaat, zou de firewall veranderen van een VM die nog wordt getest. De pipeline haalt het weg, maar laat de controle op mislukte
        # verbindingen aan (de VM wordt toch verwijderd): na de aanvalstest leest de pipeline daar de eindstand uit. Ging het net al af, dan leest ze het bestand nu (de VM antwoordt) en is de VM niet meer representatief.
        if ($null -ne $result.SafetyNet -and $result.SafetyNet.Installed) {
            [void] (Invoke-TimedStep -Steps $steps -Name 'veiligheidsnet-weghalen' -Clock $clock -Action {
                    Disarm-VmSafetyNet -Guard $guard -KeepAudit
                })
            if ($result.SafetyNet.Fired) {
                [void] (Receive-VmSafetyNet -Guard $guard)
            }
        }
        $final = $first
        # Wat de eerste start met de firewall deed (FirstBootFirewall.Lib.ps1): de reden uit first-boot.json en of de zelfcontrole van de transactie liep. Alleen lezen; het komt
        # als aparte sectie in de samenvatting. De VM antwoordt (de eerste start is klaar), dus dit kost een Run Command.
        $result.Stage = 'firewall-eerste-start'
        $result.Firewall = Invoke-TimedStep -Steps $steps -Name 'firewall-eerste-start' -Clock $clock -Action {
            Get-FirstBootFirewallReport -Session $session
        }
        foreach ($warning in @(Get-FirstBootFirewallWarning -Firewall $result.Firewall -FirstStartSucceeded $true)) { $warnings.Add($warning) }

        # De overlay van de payload na een GESLAAGDE eerste start (PayloadOverlay.Lib.ps1; alleen mode test met postBuild.payloadOverlay, alleen op deze test-VM). De eerste start draaide met
        # de scripts uit het image en is klaar; nu komen de scripts van de gecheckte commit over C:\RISE\probe.ps1 en C:\RISE\bin heen, voor de herstart, de probe, de aanvalstest en de eindstand:
        # de rest van de test draait met de scripts uit de repository. De stap gooit niet (wat mislukt, staat in het resultaat) en de test van deze VM telt daarna nooit als geslaagd.
        $overlayApplied = $false
        $overlayRequested = ((Get-OptionalProperty -InputObject $Context -Name 'Experiments' -Default $false) -eq $true) -and ((Get-OptionalProperty -InputObject $Settings -Name 'PayloadOverlay' -Default $false) -eq $true)
        if ($overlayRequested) {
            $result.Stage = 'overlay'
            $result.Overlay = Invoke-TimedStep -Steps $steps -Name 'overlay' -Clock $clock -Action {
                Invoke-PayloadOverlayAfterFirstStart -Session $session -Overlay (Get-OptionalProperty -InputObject $Context -Name 'PayloadOverlay' -Default $null)
            }
            $overlayApplied = ($result.Overlay.Applied -eq $true)
        }
        $needsRestart = ($first.Kind -eq 'reboot-pending')
        if ($overlayApplied -and -not $needsRestart) {
            # De probe voor de overlay kwam van het image; meet opnieuw met de scripts uit de repository. Zegt die een herstart nodig te hebben, dan volgt die hieronder.
            $result.Stage = 'probe-na-overlay'
            $reprobe = Invoke-TimedStep -Steps $steps -Name 'probe-na-overlay' -Clock $clock -Action {
                Wait-ProbeResult -Session $session -TimeoutMinutes $Settings.FirstBootTimeoutMinutes
            }
            if ($reprobe.AgentUnreachable) {
                throw (Get-AgentUnreachableFailure)
            }
            if ($reprobe.FirstBootFailed) {
                throw (Get-FirstBootFailedFailure -Wait $reprobe -Phase 'Na de overlay (scripts uit de repository)' -LimitMinutes $Settings.FirstBootTimeoutMinutes)
            }
            if ($reprobe.TimedOut) {
                throw "Na de overlay (scripts uit de repository) gaf de probe na $($Settings.FirstBootTimeoutMinutes) minuten geen eindtoestand. Laatste staat van de probe: $($reprobe.Kind) ($($reprobe.Polls) metingen$(if ($reprobe.Detail) { "; $($reprobe.Detail)" } else { '' })). Dit antwoord komt van C:\RISE\probe.ps1 uit de repository, niet van het image.$(Get-ProofPendingNote -Kind $reprobe.Kind -PendingSeconds $reprobe.PendingSeconds)$(Get-VmSilenceNote -Guard $guard)"
            }
            $final = $reprobe
            if ($reprobe.Kind -eq 'reboot-pending') {
                $needsRestart = $true
            }
        }
        # De foutinjectie met de fase after-first-start (Experiment.Lib.ps1; alleen mode test met postBuild.experiment, alleen op deze test-VM; nu appid-disabled): na de GESLAAGDE eerste start (en de overlay) en voor de herstart zet de pipeline het starttype van
        # de dienst Application Identity op disabled en stopt de dienst. Verwacht: na de herstart handhaaft AppLocker niet; de kanarie, de probe en (zodra ze bestaat) de zelfcontrole van de eerste start moeten dat melden.
        # De stap gooit niet (wat mislukt, staat in het resultaat) en de test van deze VM telt daarna nooit als geslaagd.
        if ($experimentPhase -ceq 'after-first-start') {
            $result.Stage = $experimentStep
            $result.Experiment = Invoke-TimedStep -Steps $steps -Name $experimentStep -Clock $clock -Action {
                Invoke-AppIdExperiment -Session $session -Name $experimentName -Context $Context
            }
            foreach ($warning in @(Get-ExperimentWarning -Experiment $result.Experiment)) { $warnings.Add($warning) }
        }
        if ($needsRestart) {
            $result.Restarted = $true
            $result.Stage = 'herstart'
            [void] (Invoke-TimedStep -Steps $steps -Name 'herstart' -Clock $clock -Action {
                    $restart = Restart-AzTestVm -ResourceGroup $group -VmName $Plan.VmName
                    if (-not $restart.Success) {
                        throw "De herstart van de test-VM is mislukt: $($restart.SafeError)"
                    }
                    $again = Wait-AzVmAgentReady -ResourceGroup $group -VmName $Plan.VmName -Sleep $sleep -Clock $clock
                    if (-not $again.Ready) {
                        throw "De VM-agent was na de herstart niet Ready binnen $($script:AgentTimeoutMinutes) minuten."
                    }
                })
            # De Run Commands vanaf hier zijn van na de herstart (EndState.Lib.ps1).
            Set-VmGuardMark -Guard $guard -Name 'herstart'
            # De stap met de KANARIE (AcceptanceRounds.Lib.ps1, Invoke-EarlyCanaryStep): direct nu de agent na de herstart weer antwoordt, voor de probe, de controle van het image en het bewijs. Eerst de kanarie (hoe
            # snel na het opstarten handhaaft AppLocker), dan een momentopname van de tijden. Doel: zien of handhaving van het moment na het opstarten afhangt. De stap gooit niet, laat de test nooit mislukken en telt
            # nergens mee: de late ronde (de volledige aanvalstest) is de uitkomst. Alleen in de auditronde: de kanarie gebruikt de launcher van het image (Add-Type, FullLanguage), en onder een gehandhaafde
            # applicatiecontrole draait een Run Command in Constrained Language Mode.
            if ($Mode -eq 'audit') {
                $result.Stage = 'kanarie'
                $result.Early = Invoke-TimedStep -Steps $steps -Name 'kanarie' -Clock $clock -Action {
                    Invoke-EarlyCanaryStep -Session $session -When 'direct nadat de VM-agent na de herstart weer antwoordde'
                }
            }
            $result.Stage = 'na-herstart'
            $second = Invoke-TimedStep -Steps $steps -Name 'na-herstart' -Clock $clock -Action {
                Wait-ProbeResult -Session $session -TimeoutMinutes $Settings.FirstBootTimeoutMinutes
            }
            if ($second.AgentUnreachable) {
                throw (Get-AgentUnreachableFailure)
            }
            if ($second.FirstBootFailed) {
                throw (Get-FirstBootFailedFailure -Wait $second -Phase 'Na de herstart' -LimitMinutes $Settings.FirstBootTimeoutMinutes)
            }
            if ($second.TimedOut) {
                throw "Na de herstart was de probe na $($Settings.FirstBootTimeoutMinutes) minuten niet klaar. Laatste staat: $($second.Kind) ($($second.Polls) metingen$(if ($second.Detail) { "; $($second.Detail)" } else { '' })).$(Get-ProofPendingNote -Kind $second.Kind -PendingSeconds $second.PendingSeconds)$(Get-VmSilenceNote -Guard $guard)"
            }
            if ($second.Kind -eq 'reboot-pending') {
                throw 'De probe vraagt na de herstart opnieuw om een herstart. Er is één herstart toegestaan (restart-limiet).'
            }
            $final = $second
        }
        if ($Mode -eq 'audit' -and $null -eq $result.Early) {
            # Zonder herstart is de eerste start klaar en antwoordt de agent: de kanarie volgt direct daarna, voor de controle van het image en het bewijs (zie hierboven).
            $result.Stage = 'kanarie'
            $result.Early = Invoke-TimedStep -Steps $steps -Name 'kanarie' -Clock $clock -Action {
                Invoke-EarlyCanaryStep -Session $session -When 'direct na de eerste start (er was geen herstart)'
            }
        }
        $result.Probe = $final.Probe
        if ($final.Kind -eq 'ready') {
            $result.TimeToReadySeconds = [int] ((& $clock) - $started).TotalSeconds
        }

        # De evidentie van de start (StartEvidence.Lib.ps1, runcommand\Read-StartEvidence.ps1): alleen lezen, in de auditronde direct na de kanarie, de probe en de herstart en voor de controle van het image. Ze meldt wat de dienstenbeheerder
        # over AppIDSvc en het stuurprogramma appid zei (met de tijden), wat er op schijf en in het register van AppLocker staat (alleen metadata), de vingerafdruk van de host en de opstartprestatie van Windows: bewijs voor de vraag waarom AppLocker
        # op sommige test-VM's niet handhaaft en op andere wel. De stap vertraagt de kanarie niet (die is al geweest), gooit nooit een fout, laat de test niet mislukken en verandert niets op de VM.
        $result.FirstCommand = Get-VmGuardFirstSuccess -Guard $guard -DeployStarted $started
        if ($Mode -eq 'audit') {
            $result.Stage = 'opstart-evidentie'
            try {
                $result.StartEvidence = Invoke-TimedStep -Steps $steps -Name 'opstart-evidentie' -Clock $clock -Action {
                    Invoke-StartEvidenceRead -Session $session
                }
            }
            catch {
                $warnings.Add("De evidentie van de start brak af: $(Get-ShortText -Text $_.Exception.Message -MaxLength 300)")
            }
            foreach ($warning in @(Get-StartEvidenceWarning -Evidence $result.StartEvidence)) { $warnings.Add($warning) }
        }
        elseif ($Mode -eq 'enforced') {
            # Een gehandhaafde bouw: de kanarie van de pipeline (Run-EnforcementCanary.ps1) draait niet (ze heeft FullLanguage nodig en de tekst van een Run Command draait onder de gehandhaafde lijst in Constrained Language Mode). In plaats
            # daarvan leest de pipeline wat de kanarie van het IMAGE zelf bij het opstarten bewees: state\enforcement.json (de taak RISE Boot Canary; alleen lezen, een Run Command met Read-EnforcementEvidence.ps1). De staat moet blocked zijn
            # en van deze opstart (Get-ImageCanaryState); zo niet, dan leest de pipeline ook de twee logboeken voor de post-mortem. De pipeline start de taak RISE Boot Canary niet opnieuw: de staat van deze opstart is het bewijs en een tweede
            # start zou hem overschrijven.
            $result.Stage = 'kanarie-image'
            try {
                $result.StartEvidence = Invoke-TimedStep -Steps $steps -Name 'kanarie-image' -Clock $clock -Action {
                    Read-ImageCanaryEvidence -Session $session
                }
            }
            catch {
                $warnings.Add("De kanarie van het image is niet gelezen: $(Get-ShortText -Text $_.Exception.Message -MaxLength 300)")
            }
            foreach ($warning in @(Get-StartEvidenceWarning -Evidence $result.StartEvidence)) { $warnings.Add($warning) }
        }

        # De controle van het image (computernaam, bouwaccounts, extensies, cdrom, de resten van het vastleggen: geen map rise-* onder Users, geen
        # markering van de bouw-VM en de probe-checks captureLeftoverProfile en buildMarkerAbsent, en de XAML-pakketten van Windows: de probe-check
        # xamlFixPresent (een afwijking) en de Status van de drie pakketten (alleen gemeld, een waarschuwing als hij afwijkt). Een map van een extensie telt alleen als hij
        # ouder is dan de uitrol van deze VM, dus het tijdstip van de controle doet er niet toe. Een afwijking is een mislukte test.
        $result.Stage = 'image-controle'
        $deployedUtc = $started
        $result.Hygiene = Invoke-TimedStep -Steps $steps -Name 'image-controle' -Clock $clock -Action {
            Get-TestVmHygiene -Session $session -Plan $Plan -Settings $Settings -DeployedUtc $deployedUtc -Probe $final.Probe
        }
        foreach ($point in @($result.Hygiene.Points)) {
            if ($point.State -eq 'afwijking') {
                $problems.Add("Controle van het image, $($point.Name): $($point.Detail).")
            }
        }
        # Een test op NVMe (postBuild.diskController) heeft de meting van de schijfcontroller nodig: zonder bewijs dat de gast een NVMe-schijf ziet, bewijst de test niets over NVMe.
        if ([string] (Get-OptionalProperty -InputObject $Settings -Name 'DiskController' -Default 'SCSI') -ceq 'NVMe') {
            foreach ($point in @($result.Hygiene.Points | Where-Object { $_.Name -like 'Schijfcontroller van de test-VM*' -and $_.State -eq 'niet gemeten' })) {
                $problems.Add("Controle van het image, $($point.Name): niet gemeten ($($point.Detail)).")
            }
        }
        if (@($result.Hygiene.Points | Where-Object { $_.State -eq 'niet gemeten' }).Count -gt 0) {
            $warnings.Add('Een deel van de controle van het image is niet gemeten; zie de punten in de samenvatting.')
        }

        if ($Mode -eq 'audit' -or $appControlInfo.Mixed -or $Mode -eq 'enforced') {
            $result.Stage = 'bewijs'
            # Een gehandhaafde bouw draait de tekst van een Run Command in Constrained Language Mode: dan leest Read-CodeIntegrityBlocks.ps1 (compact formaat, zonder de tool voor de ondertekenaars).
            $enforcedRun = ($Mode -eq 'enforced')
            $eventLabel = $(if ($enforcedRun) { '3077' } else { '3076' })
            # De patronen van de pad-regels in platform-signers.json van de commit: voor de sectie met de blokkades (welke gebeurtenissen een pad-regel dekt) en voor de ACL-meting hierna.
            $platformPatterns = @((Get-PlatformAclPatterns -RepositoryRoot $Context.RepositoryRoot).Patterns)
            try {
                $result.Evidence = Invoke-TimedStep -Steps $steps -Name 'bewijs' -Clock $clock -Action {
                    $evidenceFile = Join-Path $Context.WorkDirectory "evidence\$($Plan.VmName)\codeintegrity-events.xml"
                    $received = Receive-VmEvidence -Session $session -OutputFile $evidenceFile -Clm:$enforcedRun
                    # De feiten van de VM over het logboek zelf, wat de export las en de bestanden per map (zie ConvertFrom-EvidenceFacts): ze staan in de samenvatting ook als er geen gebeurtenissen zijn.
                    $factLines = @(Get-EvidenceFactLine -Facts $received.Facts)
                    $compactRead = ($received.Format -ceq 'compact')
                    if ($received.Events -eq 0 -and -not $compactRead) {
                        [pscustomobject]@{ Summary = 'de VM heeft geen gebeurtenissen 3076, 3077 of 3089. Het beleid in auditmodus is dan niet actief of het logboek is leeg.'; Lines = @($factLines); Blocks = (Get-CiBlockSummary -EventsFile '' -PathPatterns $platformPatterns -EventLabel $eventLabel); Truncated = $false; Format = 'gzip-base64' }
                    }
                    else {
                        $signerLines = @()
                        if ($compactRead) {
                            $signerLines = @('De lijst met kandidaat-ondertekenaars (image/tools/Get-AppControlAuditSigners.ps1) is niet gemaakt: de lezing in Constrained Language Mode levert een compact formaat (een regel per bestand met het aantal, de ondertekenaar uit de gebeurtenis 3089) zonder de volledige gebeurtenissen die die tool nodig heeft. De tabel van de gebeurtenissen per map, bestand en ondertekenaar staat in de sectie Platformonderdelen onder de toegestane lijst.')
                        }
                        else {
                            $signers = Invoke-SignerTool -RepositoryRoot $Context.RepositoryRoot -EventsFile $received.File `
                                -OutputFile (Join-Path $Context.WorkDirectory "evidence\$($Plan.VmName)\signers.json")
                            $signerLines = @($signers.Lines)
                        }
                        # Wat de lijst nog blokkeert (CodeIntegrityBlocks.Lib.ps1): per gebeurtenis map, bestand, ondertekenaar en UserWriteable, voor de sectie Platformonderdelen onder de toegestane lijst. Gooit niet.
                        $blocks = Get-CiBlockSummary -EventsFile $received.File -PathPatterns $platformPatterns -EventLabel $eventLabel
                        $cut = if ($received.Header.Truncated) { ' Het bewijs is ingekort tot wat in de grens past.' } else { '' }
                        $kept = $(if ($compactRead) { "$($received.Events) regels (een per bestand, met het aantal; het compacte formaat van Constrained Language Mode)" } else { "$($received.Events) bewaard" })
                        [pscustomobject]@{
                            Summary = "$($received.Header.Read) gebeurtenissen gelezen, $kept in $($received.Chunks) stukken van hoogstens $($script:EvidenceChunkChars) tekens; alleen in de werkmap van de run, nooit als artifact.$cut"
                            Lines = @($factLines) + @($signerLines)
                            Blocks = $blocks
                            Truncated = [bool] $received.Header.Truncated
                            Format = [string] $received.Format
                        }
                    }
                }
            }
            catch {
                $problems.Add("Het bewijs voor de ondertekenaars is niet verzameld: $(Get-ShortText -Text $_.Exception.Message -MaxLength 400)")
            }
            # De ACL-meting van de platformpaden (PlatformAcl.Lib.ps1, runcommand\Run-PlatformAclMeasurement.ps1 van de eigenaar van de payload; alleen lezen): kan een niet-beheerder schrijven op een pad waarvoor de
            # toegestane lijst een pad-regel heeft? Hier, in het venster van het bewijs, want de sessie van Run Command draait dan nog in FullLanguage (het script laadt RiseVm.psm1). De stap gooit nooit een fout en laat
            # de test niet mislukken: een schrijfrecht of een meting die niet draaide is een waarschuwing, en een image van voor #122 (zonder Test-RisePlatformPaths) een uitkomst. In een gehandhaafde bouw draait de
            # meting niet: de tekst van een Run Command is daar Constrained Language Mode (het script heeft FullLanguage nodig); de 3077 met UserWriteable uit het bewijs is daar het bewijs voor de pad-regels.
            if (-not $enforcedRun) {
                $result.Stage = 'platformpaden'
                $result.PlatformAcl = Invoke-TimedStep -Steps $steps -Name 'platformpaden' -Clock $clock -Action {
                    Invoke-PlatformAclMeasurement -Session $session -RepositoryRoot $Context.RepositoryRoot
                }
                foreach ($warning in @(Get-PlatformAclWarning -State $result.PlatformAcl)) { $warnings.Add($warning) }
            }
        }

        # De gehandhaafde variant (AppControlVariant.Lib.ps1; alleen mode test met postBuild.appControlVariant, alleen op deze test-VM, alleen op een image in auditmodus): na het bewijs en voor de
        # aanvalstest bouwt de VM een gehandhaafde variant van de verbodsbasis, de pipeline plaatst de herstelknop, activeert de variant en herstart; de probe, de kanarie, de aanvalstest, de lagen en de
        # eindstand draaien daarna in het gehandhaafde venster. De stap gooit alleen als de VM na het venster van de herstelknop niet meer te lezen is; wat er verder misgaat, staat in $result.Variant.
        # De test van deze VM telt daarna nooit als geslaagd.
        $variantRequested = ((Get-OptionalProperty -InputObject $Context -Name 'Experiments' -Default $false) -eq $true) -and (Test-AppControlVariantRequested -Settings $Settings)
        if ($variantRequested) {
            # Welke beleidsregels de variant echt vervangt: wat de configuratie vraagt en wat het image nog in audit heeft. Een beleid dat het image al gehandhaafd heeft, heeft geen auditversie om te vervangen.
            $variantPlan = Get-AppControlVariantPlan -Settings $Settings -AppControl $appControlInfo
            foreach ($warning in @($variantPlan.Warnings)) { $warnings.Add($warning) }
            if ($variantPlan.Policies) {
                $result.Stage = 'variant'
                $result.Variant = New-AppControlVariantState -Settings $Settings -Policies $variantPlan.Policies
                [void] (Invoke-TimedStep -Steps $steps -Name 'variant' -Clock $clock -Action {
                        Invoke-AppControlVariantStart -Session $session -Guard $guard -State $result.Variant -Context $Context -Settings $Settings
                    })
                foreach ($warning in @(Get-AppControlVariantWarning -State $result.Variant)) { $warnings.Add($warning) }
            }
        }

        $result.Stage = 'aanvalstest'
        # Het moment waarop de aanvalstest begon (de klok van de runner): de eindstand deelt de geblokkeerde verbindingen in voor en vanaf dat moment (EndState.Lib.ps1).
        $acceptanceStarted = & $clock
        $result.AcceptanceStartedUtc = $acceptanceStarted
        $acceptance = Invoke-TimedStep -Steps $steps -Name 'aanvalstest' -Clock $clock -Action {
            Invoke-AcceptanceRun -Session $session
        }
        if ($acceptance.Valid) {
            $result.Acceptance = $acceptance.Result
        }
        else {
            $problems.Add("Detail van de aanvalstest: $($acceptance.Problem)")
        }

        # Welke laag van de applicatiecontrole wat deed (AppControlLayers.Lib.ps1, runcommand\Read-AppControlLayers.ps1): alleen lezen, direct na de aanvalstest, in dezelfde run en op dezelfde VM, zodat de tijden kloppen.
        # Het toont per poging wat het plan en het logboek van de aanvalstest zeggen, de staat van AppLocker (de dienst, het effectieve beleid per collectie, de vingerafdruk), de AppLocker-gebeurtenissen en CiTool.
        # De stap gooit nooit een fout en maakt de test niet mislukt: een deel dat niet te lezen is, is een waarschuwing en NIET gemeten. Is de agent onbereikbaar, dan slaat ze de overige delen over.
        $result.Stage = 'lagen'
        # Het venster voor de eerste gebeurtenissen van een studentproces begint bij de eerste ronde (de kanarie of de late ronde): de student bestaat alleen tijdens een ronde.
        $timelineSince = Get-RoundsWindowStart -Early $result.Early -AcceptanceStarted $acceptanceStarted
        $result.Layers = Invoke-TimedStep -Steps $steps -Name 'lagen' -Clock $clock -Action {
            Get-AppControlLayers -Session $session -AcceptanceStarted $acceptanceStarted -TimelineSince $timelineSince
        }
        foreach ($warning in @(Get-LayersWarning -Layers $result.Layers)) { $warnings.Add($warning) }
        # De kanarie: AppLocker handhaaft niet, is niet gemeten of de momentopname lukte niet. Dat is een waarschuwing (de late ronde is de uitkomst).
        foreach ($warning in @(Get-AcceptanceRoundsWarning -Result ([pscustomobject] $result))) { $warnings.Add($warning) }
        # De tweede lezing van het bewijs (CodeIntegrityBlocks.Lib.ps1, Invoke-CiAfterRead; alleen lezen; alleen waar het bewijs van de auditronde is gelezen): na de aanvalstest en na de lagen, voor de eindstand. Het bewijs
        # van voor de aanvalstest kan niet laten zien of de basis van Windows (DefaultWindows) Edge dekt, want Edge start pas in de aanvalstest. De stap toont alleen de gebeurtenissen die nieuw zijn ten opzichte van de eerste
        # lezing en onder Program Files, Program Files (x86), ProgramData of Windows\Installer staan. Hij gooit nooit een fout en laat de test niet mislukken (een lezing die niet lukte is een waarschuwing).
        if ($Mode -eq 'audit' -or $appControlInfo.Mixed -or $Mode -eq 'enforced') {
            $result.Stage = 'bewijs-na-aanvalstest'
            $afterFile = Join-Path $Context.WorkDirectory "evidence\$($Plan.VmName)\codeintegrity-events-after.xml"
            # De tekst van een Run Command draait in Constrained Language Mode in een gehandhaafde bouw en, in een auditronde met de gehandhaafde variant, nadat de variant de toegestane lijst heeft gehandhaafd (de taalmodus
            # die de variant na de herstart mat). Dan leest Read-CodeIntegrityBlocks.ps1; een ander geval dat toch Constrained Language Mode blijkt, vangt Receive-VmEvidence op.
            $afterClm = ($Mode -eq 'enforced') -or (Test-VariantConstrainedWindow -State $result.Variant)
            $result.PlatformAfter = Invoke-TimedStep -Steps $steps -Name 'bewijs-na-aanvalstest' -Clock $clock -Action {
                Invoke-CiAfterRead -Session $session -Evidence $result.Evidence -OutputFile $afterFile -Clm:$afterClm -Enforced:($Mode -eq 'enforced')
            }
            foreach ($warning in @(Get-CiAfterWarning -State $result.PlatformAfter)) { $warnings.Add($warning) }
        }
        # De eindstand van de firewall (EndState.Lib.ps1, runcommand\Read-EndState.ps1): wat de dichte firewall aan het einde blokkeert (Security 5157, gegroepeerd), of de VM-agent dan
        # gezond is (dezelfde regels als het veiligheidsnet; alleen lezen) en hoeveel Run Commands er slaagden nadat de firewall dicht was. Alleen lezen; de VM wordt daarna verwijderd. De stap
        # gooit nooit een fout en maakt de test niet mislukt: een ongezonde agent of een eindstand die niet te lezen is, is een waarschuwing.
        $result.Stage = 'eindstand'
        $closedSince = Get-EndStateSince -Firewall $result.Firewall -DeployedUtc $started
        $result.EndState = Invoke-TimedStep -Steps $steps -Name 'eindstand' -Clock $clock -Action {
            Get-EndState -Session $session -Guard $guard -Since $closedSince.Time -SinceSource $closedSince.Source -Split $acceptanceStarted
        }
        foreach ($warning in @(Get-EndStateWarning -EndState $result.EndState)) { $warnings.Add($warning) }

        # Het einde van de variant: de 3077-lijst van het gehandhaafde venster lezen en de herstelknop weghalen (of, als ze afging, de post-mortem). Gooit nooit een fout.
        if ($null -ne $result.Variant) {
            $result.Stage = 'variant-einde'
            [void] (Invoke-TimedStep -Steps $steps -Name 'variant-einde' -Clock $clock -Action {
                    Complete-AppControlVariant -Session $session -Guard $guard -State $result.Variant
                })
        }

        # De herstelladder van de kanarie (CanaryLadder.Lib.ps1): alleen als de kanarie in het hele venster nooit blokkeerde, op deze wegwerp test-VM, aan het EINDE van de test: na de late ronde van de aanvalstest, de lagen en de
        # eindstand, want de stappen veranderen iets (de dienst herstarten, gpupdate, de VM herstarten) en zouden de officiele uitkomst anders op een hersteld image laten draaien. De staat (stap 1) is al direct na de
        # kanarie gelezen. De stap gooit nooit een fout, laat de test niet mislukken en verandert de uitkomst niet; een gewone, goede run draait hem niet (en krijgt dus ook geen stap in de lijst). Draaide op deze VM de
        # gehandhaafde variant, dan zijn de stappen overgeslagen: de variant heeft het beleid van de VM veranderd.
        if (Test-CanaryLadderTriggered -Early $result.Early) {
            $result.Stage = 'herstelladder'
            $ladderSkip = $(if ($null -ne $result.Variant) { 'op deze test-VM draaide de gehandhaafde variant (postBuild.appControlVariant): die heeft het beleid van de VM veranderd, dus de stappen en hun kanaries zouden niet het image meten' } else { '' })
            try {
                $result.Ladder = Invoke-TimedStep -Steps $steps -Name 'herstelladder' -Clock $clock -Action {
                    Invoke-CanaryLadder -Session $session -Early $result.Early -SkipReason $ladderSkip
                }
            }
            catch {
                $warnings.Add("De herstelladder van de kanarie brak af: $(Get-ShortText -Text $_.Exception.Message -MaxLength 300)")
            }
            foreach ($warning in @(Get-CanaryLadderWarning -Result ([pscustomobject] $result))) { $warnings.Add($warning) }
        }
        # De foutinjectie met de fase after-restart (Experiment.Lib.ps1; alleen mode test met postBuild.experiment, alleen op deze test-VM; nu appid-meting): als LAATSTE stap, na de herstelladder en voor het oordeel. De
        # meting stopt, herstart en laat de dienst Application Identity crashen en verandert sc failure: dat mag niets van de rest van de test veranderen, en ze duurt tot ongeveer 15 minuten. De stap gooit niet (wat
        # mislukt, staat in het resultaat; is er te weinig tijd over, dan slaat ze zichzelf over) en de test van deze VM telt daarna nooit als geslaagd.
        if ($experimentPhase -ceq 'after-restart') {
            $result.Stage = $experimentStep
            $result.Experiment = Invoke-TimedStep -Steps $steps -Name $experimentStep -Clock $clock -Action {
                Invoke-AppIdExperiment -Session $session -Name $experimentName -Context $Context
            }
            foreach ($warning in @(Get-ExperimentWarning -Experiment $result.Experiment)) { $warnings.Add($warning) }
        }
        # Een gehandhaafde bouw: de kanarie van het image (state\enforcement.json) en het bewijs van Code Integrity over de platformonderdelen horen bij het oordeel (Get-TestVmVerdict).
        $enforcedProof = $null
        if ($Mode -eq 'enforced') {
            $enforcedProof = [pscustomobject]@{ Canary = (Get-ImageCanaryState -Evidence $result.StartEvidence); Blocks = (Get-OptionalProperty -InputObject $result.Evidence -Name 'Blocks' -Default $null) }
        }
        $verdict = Get-TestVmVerdict -Mode $Mode -Probe $final.Probe -Acceptance $result.Acceptance -ImageVersion $ImageVersion -AppControl $appControlInfo -EnforcedProof $enforcedProof
        foreach ($problem in @($verdict.Problems)) { $problems.Add($problem) }
        foreach ($warning in @($verdict.Warnings)) { $warnings.Add($warning) }
        # Een kanarie die in het hele venster nooit blokkeerde: AppLocker handhaaft niet. AppLocker staat in elke configuratie op Enabled (appControl.mode audit gaat alleen over App Control (WDAC)), dus dit is in elke
        # modus een fout. Het staat vooraan in de problemen van deze VM, en daarmee bovenaan de samenvatting (Get-PostBuildFailureReason).
        $canaryProblem = Get-CanaryNotEnforcingProblem -Early $result.Early
        if ($canaryProblem) {
            $problems.Insert(0, $canaryProblem)
        }
        # Een test waarin de scripts uit de repository over het image zijn gezet (of dat is geprobeerd) bewijst het image niet: ze telt nooit als geslaagd.
        if ($null -ne $result.Overlay) {
            $problems.Add((Get-PayloadOverlayProblem -Overlay $result.Overlay))
        }
        # Een test waarin de verbodsbasis van het image op de test-VM door een variant is vervangen (of dat is geprobeerd) bewijst het image niet: ze telt nooit als geslaagd.
        if ($null -ne $result.Variant) {
            $problems.Add((Get-AppControlVariantProblem -State $result.Variant))
        }
        # Een test met een foutinjectie (Experiment.Lib.ps1) bewijst het image niet: ze telt nooit als geslaagd, ook als de VM de stap niet bereikte of de injectie mislukte.
        if ($experimentName) {
            $problems.Add((Get-ExperimentProblem -Name $experimentName -Experiment $result.Experiment))
        }
        # Een test-VM met een veiligheidsnet dat afging en de verbinding herstelde (of waarvan niet vast te stellen is wat het deed), is niet representatief voor het image (de
        # standaard voor uitgaand verkeer staat dan op Allow), en een net dat niet is weggehaald, kan nog afgaan: zo'n test telt nooit als geslaagd. Een net dat afging en de
        # agent gezond vond, deed niets: dan telt de uitkomst gewoon (Get-SafetyNetProblem).
        $netProblem = Get-SafetyNetProblem -Net $result.SafetyNet
        if ($netProblem) {
            $problems.Add($netProblem)
        }
        $result.Stage = 'klaar'
        $result.Passed = ($problems.Count -eq 0)
    }
    catch {
        $result.Passed = $false
        $result.Failure = Get-ShortText -Text $_.Exception.Message -MaxLength 600
        # Het opstartbewijs van Azure (BootEvidence.Lib.ps1): alleen lezen, zonder VM-agent, en VOOR de diagnose hieronder, want die kan de VM herstarten. Antwoordt de VM niet (de bewaker gaf op of de mislukking
        # gaat over de agent), dan leest de pipeline altijd; anders alleen als de instance view een agent meldt die niet Ready is. Voor de stappen waarin de VM er nog niet is, is er niets te lezen.
        if ($created) {
            $bootForce = Get-BootEvidenceForce -Stage ([string] $result.Stage) -Failure ([string] $result.Failure) -GuardGaveUp ([bool] (Test-VmGuardGaveUp))
            if ($null -ne $bootForce) {
                [void] (Read-VmBootEvidence -ResourceGroup $group -VmName $Plan.VmName -Reason "de test van deze VM stopte in stap $($result.Stage): $($result.Failure)" -Force:$bootForce -Clock $clock)
            }
        }
        if ($created -and $result.Stage -in 'eerste-start', 'probe-na-overlay', 'herstart', 'na-herstart') {
            if ($result.Stage -eq 'eerste-start') { $result.FirstStart = 'mislukt' }
            try {
                $result.FirstBootState = @(Get-FirstBootStateLine -Session $session)
            }
            catch {
                $result.FirstBootState = @('niet te lezen')
            }
            # Wat de eerste start met de firewall deed (FirstBootFirewall.Lib.ps1): eerst lezen, voordat de diagnose de VM herstart of de taak start en first-boot.json verandert.
            $result.Firewall = Get-FirstBootFirewallReport -Session $session
            # De diagnose van de eerste start (FirstBootDiagnose.Lib.ps1), voordat de VM in finally wordt verwijderd. Ze gooit nooit een fout;
            # de experimenten (herstarten, de taak starten) draaien alleen als de context dat toestaat (mode test). De overlay van de payload
            # (experiment D) draait alleen als de configuratie het vraagt (postBuild.payloadOverlay), de context experimenten toestaat en de
            # orchestrator de bestanden van de payload meegaf; anders is $overlay leeg.
            try {
                $lastWait = if ($null -ne $second) { $second } elseif ($null -ne $reprobe) { $reprobe } else { $first }
                $experimentsAllowed = [bool] (Get-OptionalProperty -InputObject $Context -Name 'Experiments' -Default $false)
                $overlay = $null
                if ($experimentsAllowed -and $Settings.PayloadOverlay) {
                    $overlay = Get-OptionalProperty -InputObject $Context -Name 'PayloadOverlay' -Default $null
                }
                $result.Diagnose = Invoke-FirstBootDiagnosis -Session $session -DeployedUtc $started -Stage $result.Stage -Failure $result.Failure `
                    -Wait $lastWait -Experiments:$experimentsAllowed -Overlay $overlay -StateLine @($result.FirstBootState)
            }
            catch {
                $result.Diagnose = [pscustomobject]@{
                    Ran = $false; Skipped = "de diagnose brak af: $(Get-ShortText -Text $_.Exception.Message -MaxLength 300)"; Stage = $result.Stage
                    Failure = $result.Failure; ExperimentsAllowed = $false; OverlayConfigured = $false; ProbeLines = @(); Parts = @(); PartsSeconds = 0; ExperimentGate = ''
                    Experiments = @(); Reading = @(); Seconds = 0
                }
            }
            # Het veiligheidsnet lezen (SafetyNet.Lib.ps1): het net heeft de verbinding hersteld (alleen bij een ongezonde agent), dus de VM antwoordt weer. Zonder net doet dit niets.
            if ($null -ne $guard -and $null -ne $guard.Net -and $guard.Net.Installed -and -not $guard.Net.Disarmed) {
                try {
                    [void] (Receive-VmSafetyNet -Guard $guard)
                }
                catch {
                    $warnings.Add("Het veiligheidsnet is niet gelezen: $(Get-ShortText -Text $_.Exception.Message -MaxLength 300)")
                }
            }
            # Kon de VM de firewall niet lezen omdat de agent niet antwoordde, dan lukt het nu misschien: het net heeft de verbinding dan hersteld.
            if (-not $result.Firewall.Ok) {
                $again = Get-FirstBootFirewallReport -Session $session
                if ($again.Ok) { $result.Firewall = $again }
            }
        }
    }
    finally {
        # De eerste Run Command die slaagde, ook als de test eerder stopte (StartEvidence.Lib.ps1, het opstartpatroon).
        if ($null -eq $result.FirstCommand -and $null -ne $guard) {
            $result.FirstCommand = Get-VmGuardFirstSuccess -Guard $guard -DeployStarted $started
        }
        # De VM verdwijnt zo: de bewaker hoort niet langer bij een VM die er is.
        Exit-VmGuard
        $result.BootEvidence = @(Get-BootEvidenceReading)
        if ($created) {
            try {
                $removed = Invoke-TimedStep -Steps $steps -Name 'verwijderen' -Clock $clock -Action {
                    Remove-AzVirtualMachine -ResourceGroup $group -Name $Plan.VmName
                }
                $result.Deleted = ($removed -eq $true)
            }
            catch {
                $result.Deleted = $false
            }
            $minutes = [math]::Round(((& $clock) - $started).TotalMinutes, 1)
            $entry.Minutes = $minutes
            $entry.NetworkMinutes = $minutes
        }
        $result.Steps = @($steps)
        $result.Problems = @($problems)
        $result.Warnings = @($warnings)
    }
    return [pscustomobject]$result
}

# Het haakpunt dat de orchestrator aanroept nadat de imageversies bestaan. Context heeft Config, ImageVersion, Versions (gallery, versie
# en Ok per gallery), WorkDirectory, RepositoryRoot, RunId, RunResourceGroup, RunTags (de tags van de run), optioneel BuildResourceGroup (de vaste bouwgroep, als de run die gebruikt), TestVmTemplate (het
# gecompileerde test-vm.bicep), TestVmSink (lijst die de orchestrator leest, ook na een onverwachte fout), Sleep en Clock, en optioneel
# Experiments (alleen mode test: na een mislukte eerste start mag de diagnose de test-VM herstarten en de taak starten; standaard false) en
# PayloadOverlay ({RepositoryRoot, Files, CommitSha}: de bestanden van het manifest voor de overlay van de payload; alleen gebruikt met Experiments en postBuild.payloadOverlay: na een
# mislukte eerste start voor de diagnose (experiment D) en na een geslaagde eerste start voor de rest van de test, voor de herstart, de probe, de aanvalstest en de eindstand).
# Het resultaat heeft Passed, FailureReason (de reden van een mislukte test voor de bovenkant van de samenvatting; leeg als alles slaagde), TestVms (Size, Minutes, NetworkMinutes, Region en Gallery per VM), Lines voor de samenvatting, Results,
# DiagnoseLines (de sectie Diagnose eerste start, per test-VM een korte regel of de volledige diagnose), FirewallLines (de sectie Firewall bij de eerste start: wat de eerste
# start met de firewall deed, per test-VM), EndStateLines (de sectie Geblokkeerd in de eindstand: wat de dichte firewall na de aanvalstest blokkeert, of de agent dan gezond is en hoeveel
# Run Commands er slaagden), OverlayLines (de sectie Overlay van de payload (experiment): alleen met postBuild.payloadOverlay na een geslaagde eerste start), VariantLines (de sectie Gehandhaafde variant (experiment):
# alleen met postBuild.appControlVariant: de verbodsbasis gehandhaafd met een variant en een herstelknop, de 3077-lijst en de post-mortem), ExperimentLines (de sectie Foutinjectie (experiment): alleen met postBuild.experiment: wat de
# injectie op de VM deed, de uitkomst en de verwachting naast de meting), LayersLines (de sectie Welke laag deed wat: per poging van
# de aanvalstest wat het plan en het logboek zeggen, de staat van AppLocker en CiTool en de AppLocker-gebeurtenissen, alleen gelezen), LadderLines (de sectie Herstelladder van de kanarie: alleen als de kanarie nooit blokkeerde: wat de stappen
# deden en of de kanarie erna blokkeerde; anders leeg), PlatformLines (de sectie Platformonderdelen onder de toegestane lijst: alleen in de auditronde: wat de lijst nog blokkeert (3076 en 3077 per map, bestand, ondertekenaar en UserWriteable), de ACL-meting van de platformpaden en de tweede lezing na de aanvalstest (programma's buiten Windows, Edge), alleen lezen), StartLines (de sectie Opstart en AppLocker: alleen in de auditronde: de meldingen van de dienstenbeheerder over AppIDSvc met hun tijden, AppLocker op schijf en in het register, de vingerafdruk van de host
# en de opstartprestatie van Windows, alleen gelezen), BootLines (de sectie Opstartbewijs zonder agent: wat Azure zonder VM-agent over een test-VM zegt die niet antwoordde: de instance view, de seriele log van de beheerde boot diagnostics en of er een screenshot is, alleen lezen), PatternRows (de rijen VM aanmaken en Opstartpatroon voor de bovenkant van de samenvatting: naam en tekst) en SafetyNetLines (de sectie
# Veiligheidsnet (alleen test-VM): alleen met postBuild.safetyNetMinutes). De regel 'Uitkomst van de tests na de build' zegt bij een geslaagde test in de modus audit 'geslaagd (auditversie)': een auditversie is nooit bruikbaar voor een examen.
function Invoke-PostBuildTests {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Context
    )

    $settings = Get-PostBuildSettings -Config $Context.Config
    $modeInfo = Get-AppControlMode -Config $Context.Config
    # Direct lezen: een functie die een lege lijst teruggeeft, geeft niets terug, en dan zou de orchestrator zijn lijst nooit vullen zien.
    $sinkProperty = $Context.PSObject.Properties['TestVmSink']
    $sink = $null
    if ($null -ne $sinkProperty) {
        $sink = $sinkProperty.Value
    }
    if ($null -eq $sink) {
        $sink = [System.Collections.Generic.List[object]]::new()
    }
    $effective = [pscustomobject]@{
        Config = $Context.Config
        WorkDirectory = $Context.WorkDirectory
        RepositoryRoot = Get-OptionalProperty -InputObject $Context -Name 'RepositoryRoot' -Default (Get-ImageRepositoryRoot)
        RunId = $Context.RunId
        RunAttempt = [int] (Get-OptionalProperty -InputObject $Context -Name 'RunAttempt' -Default 1)
        RunResourceGroup = $Context.RunResourceGroup
        RunTags = $Context.RunTags
        BuildResourceGroup = [string] (Get-OptionalProperty -InputObject $Context -Name 'BuildResourceGroup' -Default '')
        TestVmTemplate = $Context.TestVmTemplate
        Experiments = [bool] (Get-OptionalProperty -InputObject $Context -Name 'Experiments' -Default $false)
        PayloadOverlay = Get-OptionalProperty -InputObject $Context -Name 'PayloadOverlay' -Default $null
        Sleep = Get-OptionalProperty -InputObject $Context -Name 'Sleep' -Default { param($Seconds) Start-Sleep -Seconds $Seconds }
        Clock = Get-OptionalProperty -InputObject $Context -Name 'Clock' -Default { [DateTime]::UtcNow }
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $diagnoseLines = [System.Collections.Generic.List[string]]::new()
    $safetyNetLines = [System.Collections.Generic.List[string]]::new()
    $firewallLines = [System.Collections.Generic.List[string]]::new()
    $endStateLines = [System.Collections.Generic.List[string]]::new()
    $overlayLines = [System.Collections.Generic.List[string]]::new()
    $variantLines = [System.Collections.Generic.List[string]]::new()
    $experimentLines = [System.Collections.Generic.List[string]]::new()
    $layersLines = [System.Collections.Generic.List[string]]::new()
    $ladderLines = [System.Collections.Generic.List[string]]::new()
    $platformLines = [System.Collections.Generic.List[string]]::new()
    $startLines = [System.Collections.Generic.List[string]]::new()
    $bootLines = [System.Collections.Generic.List[string]]::new()
    $results = [System.Collections.Generic.List[object]]::new()
    $lines.Add("- Modus van de applicatiecontrole: $($modeInfo.Mode)$(if ($modeInfo.FromConfig) { '' } else { ' (appControl.mode staat niet in de configuratie, dus geldt de standaard)' })$(if ($modeInfo.HasOverride) { "; per beleid: verbodsbasis $($modeInfo.DenyBase), toegestane lijst $($modeInfo.AllowList)$(if ($modeInfo.Mixed) { ' (gemengde ronde: het beleid in audit is verwacht, het gehandhaafde beleid en AppLocker tellen mee)' })" })")
    $failed = $false
    $beforeText = ''
    try {
        $plans = @(Get-TestVmPlan -Config $Context.Config -Settings $settings -RunId ([string] $Context.RunId) -RunAttempt $effective.RunAttempt)
        [void] (Assert-VmBudget -TestVmCount $plans.Count)
        $postProfile = New-PostBuildProfile -Config $Context.Config -RepositoryRoot $effective.RepositoryRoot
        $lines.Add("- Test-VM's: $($plans.Count) van maat $($settings.VmSize) op $(Get-OptionalProperty -InputObject $settings -Name 'DiskController' -Default 'SCSI')$(if ((Get-OptionalProperty -InputObject $settings -Name 'AcceleratedNetworking' -Default $false) -eq $true) { ' met versnelde netwerkverbinding' }), elk in de resource group van de run met een eigen tijdelijk testnetwerk; zonder AVD-registratie")
        foreach ($plan in $plans) {
            $remaining = Get-RunRemainingMinutes -Clock $effective.Clock
            if ($null -ne $remaining -and $remaining -lt $script:MinimumTestVmMinutes) {
                throw "Er is niet genoeg tijd voor test-VM $($plan.Index) (gallery $($plan.Gallery)): de bouwstap heeft nog $([int] [math]::Floor([math]::Max(0, $remaining))) minuten en een test-VM heeft er minstens $($script:MinimumTestVmMinutes) nodig. Er is voor deze gallery geen test-VM gemaakt."
            }
            $entry = @($Context.Versions | Where-Object { $_.Gallery -ieq $plan.Gallery -and $_.Ok }) | Select-Object -First 1
            $version = if ($null -ne $entry) { [string] $entry.Version } else { '' }
            if (-not $version) {
                throw "Gallery $($plan.Gallery) heeft geen geslaagde versie om te testen."
            }
            $cycle = Invoke-TestVmCycle -Context $effective -Settings $settings -Mode $modeInfo.Mode -Plan $plan -PostProfile $postProfile -ImageVersion $version -Sink $sink
            $results.Add($cycle)
            foreach ($line in @(Format-TestVmLine -Result $cycle -Mode $modeInfo.Mode -AppControl $modeInfo)) { $lines.Add($line) }
            foreach ($line in @(Get-FirstBootDiagnoseSectionLine -Result $cycle)) { $diagnoseLines.Add($line) }
            foreach ($line in @(Get-SafetyNetSectionLine -Result $cycle)) { $safetyNetLines.Add($line) }
            foreach ($line in @(Get-FirstBootFirewallSectionLine -Result $cycle)) { $firewallLines.Add($line) }
            foreach ($line in @(Get-EndStateSectionLine -Result $cycle)) { $endStateLines.Add($line) }
            foreach ($line in @(Get-PayloadOverlaySectionLine -Result $cycle)) { $overlayLines.Add($line) }
            foreach ($line in @(Get-AppControlVariantSectionLine -Result $cycle)) { $variantLines.Add($line) }
            foreach ($line in @(Get-ExperimentSectionLine -Result $cycle)) { $experimentLines.Add($line) }
            foreach ($line in @(Get-LayersSectionLine -Result $cycle)) { $layersLines.Add($line) }
            foreach ($line in @(Get-CanaryLadderSectionLine -Result $cycle)) { $ladderLines.Add($line) }
            foreach ($line in @(Get-PlatformSectionLine -Result $cycle)) { $platformLines.Add($line) }
            foreach ($line in @(Get-StartEvidenceSectionLine -Result $cycle)) { $startLines.Add($line) }
            foreach ($line in @(Get-BootEvidenceSectionLine -Result $cycle)) { $bootLines.Add($line) }
        }
    }
    catch {
        $failed = $true
        $beforeText = Get-ShortText -Text $_.Exception.Message -MaxLength 400
        $lines.Add("- Fout voordat of terwijl de test-VM's draaiden: $beforeText")
    }
    $failedVms = @($results | Where-Object { -not $_.Passed })
    $passed = (-not $failed) -and $results.Count -gt 0 -and $failedVms.Count -eq 0
    $outcome = $(if (-not $passed) { 'NIET geslaagd' } elseif ($modeInfo.Mode -eq 'audit') { 'geslaagd (auditversie)' } else { 'geslaagd' })
    $lines.Add("- Uitkomst van de tests na de build: $outcome")
    if ($modeInfo.Mode -eq 'audit') {
        $lines.Add("- $($script:AuditVersionBanner)")
    }
    # De reden voor de bovenkant van de samenvatting (de rij Fout): de fout voor of tijdens de test-VM's en per mislukte test-VM het eerste probleem; een kanarie die niet blokkeert staat altijd eerst.
    $reasons = [System.Collections.Generic.List[string]]::new()
    if ($failed) { $reasons.Add($beforeText) }
    $vmReason = Get-PostBuildFailureReason -Results @($results)
    if ($vmReason) { $reasons.Add($vmReason) }
    return [pscustomobject]@{ Passed = $passed; FailureReason = ($reasons -join ' '); TestVms = @($sink); Lines = @($lines); Results = @($results); DiagnoseLines = @($diagnoseLines); SafetyNetLines = @($safetyNetLines); FirewallLines = @($firewallLines); EndStateLines = @($endStateLines); OverlayLines = @($overlayLines); VariantLines = @($variantLines); ExperimentLines = @($experimentLines); LayersLines = @($layersLines); LadderLines = @($ladderLines); PlatformLines = @($platformLines); StartLines = @($startLines); BootLines = @($bootLines); PatternRows = @(Get-StartPatternRow -Results @($results)) }
}
