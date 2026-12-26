Set-StrictMode -Version Latest

# Mode test van de image-build: een BESTAANDE imageversie testen, zonder te bouwen. De run leest alleen of de versie er is (een gallery-groep
# van de configuratie, provisioningState Succeeded en een afgeronde replica in de regio van de test-VM), maakt dan met dezelfde teststap als na
# een build (Invoke-PostBuildTests) een test-VM met een eigen testnetwerk, ruimt op en telt de kosten. Er is geen bouw-VM, er komt geen nieuwe
# versie en er verandert niets in de galleries. Dezelfde goedkeuringspoort (environment azure-proof) en dezelfde concurrency-groep als de build.
# Alleen namen in de invoer en het log: de versie is een exacte naam (Assert-ImageBuildInput), nooit latest en nooit een ID.
# Deze lib wordt door Invoke-ImageBuild.ps1 geladen en heeft geen param-blok.

$script:TestModeGalleryGroupPrefix = 'rg-rise-gallery-'

# De controles van de configuratie voor mode test, zonder Azure: de tests moeten aanstaan en elke gallery die getest wordt, staat in een groep
# die met rg-rise-gallery- begint. De offline controle van de workflow roept dit ook aan, dus een fout valt op voor de goedkeuring.
function Assert-ImageTestConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Config
    )

    $settings = Get-PostBuildSettings -Config $Config
    if (-not $settings.Enabled) {
        throw 'Mode test draait de tests na de build, maar postBuild.enabled staat niet op true in de configuratie. Er is niets getest.'
    }
    foreach ($plan in @(Get-TestVmPlan -Config $Config -Settings $settings)) {
        if (-not $plan.GalleryResourceGroup.StartsWith($script:TestModeGalleryGroupPrefix, [StringComparison]::Ordinal)) {
            throw "Gallery $($plan.Gallery) staat in groep $($plan.GalleryResourceGroup). Mode test leest alleen in groepen die met $($script:TestModeGalleryGroupPrefix) beginnen."
        }
    }
}

# Leest per gallery die getest wordt of de versie er is en klaar is. Alleen lezen (az sig image-version show en az group show). Geeft per
# gallery een lezing met Problems; een gallery zonder problemen heeft Ok = true. Gooit niets: de aanroeper weigert als er problemen zijn.
function Get-ExistingVersionReading {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Config,

        [Parameter(Mandatory)]
        [object[]] $Plan,

        [Parameter(Mandatory)]
        [string] $Version
    )

    $readings = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $Plan) {
        $problems = [System.Collections.Generic.List[string]]::new()
        $reading = [ordered]@{
            Gallery = [string] $item.Gallery
            ResourceGroup = [string] $item.GalleryResourceGroup
            Region = [string] $item.Region
            Version = $Version
            Found = $false
            Provisioning = ''
            RegionState = ''
            Ok = $false
            Problems = @()
        }
        try {
            [void] (Assert-AzChainGroup -Name $item.GalleryResourceGroup -Purpose 'gallery' -What "gallery $($item.Gallery)")
        }
        catch {
            $problems.Add((Get-ShortText -Text $_.Exception.Message -MaxLength 400))
        }
        if ($problems.Count -eq 0) {
            $state = Get-AzImageVersionState -ResourceGroup $item.GalleryResourceGroup -Gallery $item.Gallery -ImageDefinition $Config.imageDefinition -Version $Version
            $reading.Found = [bool] $state.Found
            $reading.Provisioning = Get-SafeName -Value ([string] $state.Provisioning) -MaxLength 40
            $key = ([string] $item.Region -replace '\s', '').ToLowerInvariant()
            if ($state.Regions.ContainsKey($key)) {
                $reading.RegionState = Get-SafeName -Value ([string] $state.Regions[$key]) -MaxLength 40
            }
            $verdict = Get-AzImageVersionVerdict -State $state -TargetRegion @([string] $item.Region) -RequireReport
            if (-not $state.Found) {
                $problems.Add("Versie $Version bestaat niet in gallery $($item.Gallery) (groep $($item.GalleryResourceGroup)).")
            }
            elseif (-not $state.Readable) {
                $problems.Add("De staat van versie $Version in gallery $($item.Gallery) is niet te lezen.")
            }
            else {
                if ($state.Provisioning -ne 'Succeeded') {
                    $problems.Add("Versie $Version in gallery $($item.Gallery) heeft provisioningState '$($reading.Provisioning)' en moet Succeeded zijn.")
                }
                if (-not $state.Regions.ContainsKey($key) -or $state.Regions[$key] -ne 'Completed') {
                    $shown = if ($reading.RegionState) { $reading.RegionState } else { 'niet gemeld' }
                    $problems.Add("Versie $Version heeft in gallery $($item.Gallery) geen afgeronde replica in regio $($item.Region) (staat: $shown).")
                }
                if ($problems.Count -eq 0 -and -not $verdict.Ok) {
                    $problems.Add("Versie $Version in gallery $($item.Gallery) is niet klaar voor een test (een replicatie of staat is Failed).")
                }
            }
        }
        $reading.Problems = @($problems)
        $reading.Ok = ($problems.Count -eq 0)
        $readings.Add([pscustomobject]$reading)
    }
    return @($readings)
}

# Mode test: een bestaande versie testen. Alleen lezen en testen; de run groep, de test-VM('s) en het testnetwerk zijn van deze run en
# verdwijnen in de opruimstap. De samenvatting staat in finally, ook na een fout.
function Invoke-ImageTestExisting {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Context,

        [Parameter(Mandatory)]
        [object] $Preflight
    )

    $config = $Preflight.Config
    $version = [string] $Context.Version
    $testVmSink = [System.Collections.Generic.List[object]]::new()
    $started = & $Context.Clock
    $facts = [ordered]@{
        Config = Split-Path -Leaf $Context.Config
        Version = $version
        Readings = @()
        TestVms = @()
        TestLines = @()
        DiagnoseLines = @()
        SafetyNetLines = @()
        FirewallLines = @()
        EndStateLines = @()
        LayersLines = @()
        LadderLines = @()
        StartLines = @()
        BootLines = @()
        PlatformLines = @()
        PatternRows = @()
        OverlayLines = @()
        VariantLines = @()
        ExperimentLines = @()
        Experiment = ''
        ExperimentRan = $false
        AppControlVariant = $false
        VariantPolicies = ''
        VariantRan = $false
        PayloadOverlay = $false
        OverlayApplied = $false
        OverlayAfterStart = $false
        AuditVersion = (Test-AuditVersion -Config $config)
        SafetyNetMinutes = 0
        Warnings = @()
        Activity = $null
        DurationMinutes = 0.0
        Error = ''
    }
    $collectActivity = $false
    $runGroup = Get-RunResourceGroupName -RunId $Context.RunId -RunAttempt $Context.RunAttempt
    Set-RunDeadline -Utc $Context.DeadlineUtc
    try {
        Assert-ImageBuildInput -Mode 'test' -Version $version
        Assert-ImageTestConfig -Config $config
        Assert-AzResourceProviderRegistered -Namespace @(Get-RequiredResourceProvider -Method 'vm')
        $settings = Get-PostBuildSettings -Config $config
        $facts.PayloadOverlay = [bool] $settings.PayloadOverlay
        $facts.AppControlVariant = [bool] $settings.AppControlVariant.Active
        $facts.VariantPolicies = [string] $settings.AppControlVariant.Policies
        $facts.SafetyNetMinutes = [int] $settings.SafetyNetMinutes
        # De foutinjectie (Experiment.Lib.ps1): alleen de naam uit de configuratie; of ze draaide, volgt uit de resultaten van de teststap.
        $facts.Experiment = $(if (Test-ExperimentName -Name ([string] $settings.Experiment)) { [string] $settings.Experiment } else { '' })
        # Experiment D (alleen in deze mode en alleen met postBuild.payloadOverlay in een eigen configuratie): de bestanden van het manifest van deze commit.
        # De diagnose gebruikt ze pas als de eerste start van een test-VM niet klaar komt.
        $overlay = $null
        if ($settings.PayloadOverlay) {
            $overlay = [pscustomobject]@{ RepositoryRoot = $Context.RepositoryRoot; Files = @($Preflight.Manifest.Files); CommitSha = [string] $Context.CommitSha }
        }
        $plans = @(Get-TestVmPlan -Config $config -Settings $settings -RunId ([string] $Context.RunId) -RunAttempt $Context.RunAttempt)
        # Geen build-VM in deze run: alleen de test-VM's tellen mee voor de grens van een proef.
        [void] (Assert-VmBudget -TestVmCount $plans.Count -BuildVmCount 0)

        $facts.Readings = @(Get-ExistingVersionReading -Config $config -Plan $plans -Version $version)
        $problems = @($facts.Readings | ForEach-Object { @($_.Problems) })
        if ($problems.Count -gt 0) {
            throw "Versie $version kan niet getest worden; er is niets gemaakt. $($problems -join ' ')"
        }
        Write-SafeLine "Versie $version bestaat in $(@($facts.Readings).Count) gallery('s), is Succeeded en heeft een afgeronde replica in de regio van de test-VM. Er wordt niets gebouwd."

        $collectActivity = $true
        $parameters = New-ImageBuildParameters -Config $config -RunId $Context.RunId -RunAttempt $Context.RunAttempt -Repository $Context.Repository `
            -CommitSha $Context.CommitSha -ImageVersion $version -ManifestJson $Preflight.Manifest.Json -PayloadScriptSha256 $Preflight.PayloadSha `
            -PostPackSteps $Preflight.PostPackSteps -VmScripts (Get-OptionalProperty -InputObject $Preflight -Name 'VmScripts') -Now $started
        New-AzRunResourceGroup -Parameters $parameters -RunId $Context.RunId

        $versions = @($facts.Readings | ForEach-Object {
                [pscustomobject]@{ Gallery = $_.Gallery; ResourceGroup = $_.ResourceGroup; Version = $_.Version; State = 'Succeeded'; Ok = $true }
            })
        $hook = Invoke-PostBuildTests -Context ([pscustomobject]@{
                Config = $config
                ImageVersion = $version
                Versions = $versions
                WorkDirectory = $Context.WorkDirectory
                RepositoryRoot = $Context.RepositoryRoot
                RunId = $Context.RunId
                RunAttempt = $Context.RunAttempt
                RunResourceGroup = $parameters.RunResourceGroup
                RunTags = $parameters.RunResourceGroupTags
                TestVmTemplate = $Preflight.Compiled['test-vm']
                TestVmSink = $testVmSink
                Sleep = $Context.Sleep
                Clock = $Context.Clock
                Experiments = $true
                PayloadOverlay = $overlay
            })
        $facts.TestLines = @(Get-OptionalProperty -InputObject $hook -Name 'Lines' -Default @())
        $facts.DiagnoseLines = @(Get-OptionalProperty -InputObject $hook -Name 'DiagnoseLines' -Default @())
        $facts.SafetyNetLines = @(Get-OptionalProperty -InputObject $hook -Name 'SafetyNetLines' -Default @())
        $facts.FirewallLines = @(Get-OptionalProperty -InputObject $hook -Name 'FirewallLines' -Default @())
        $facts.EndStateLines = @(Get-OptionalProperty -InputObject $hook -Name 'EndStateLines' -Default @())
        $facts.LayersLines = @(Get-OptionalProperty -InputObject $hook -Name 'LayersLines' -Default @())
        $facts.LadderLines = @(Get-OptionalProperty -InputObject $hook -Name 'LadderLines' -Default @())
        $facts.StartLines = @(Get-OptionalProperty -InputObject $hook -Name 'StartLines' -Default @())
        $facts.BootLines = @(Get-OptionalProperty -InputObject $hook -Name 'BootLines' -Default @())
        $facts.PlatformLines = @(Get-OptionalProperty -InputObject $hook -Name 'PlatformLines' -Default @())
        $facts.PatternRows = @(Get-OptionalProperty -InputObject $hook -Name 'PatternRows' -Default @())
        $facts.OverlayLines = @(Get-OptionalProperty -InputObject $hook -Name 'OverlayLines' -Default @())
        $facts.VariantLines = @(Get-OptionalProperty -InputObject $hook -Name 'VariantLines' -Default @())
        $facts.ExperimentLines = @(Get-OptionalProperty -InputObject $hook -Name 'ExperimentLines' -Default @())
        $hookResults = @(Get-OptionalProperty -InputObject $hook -Name 'Results' -Default @())
        $facts.ExperimentRan = @($hookResults | Where-Object { $null -ne (Get-OptionalProperty -InputObject $_ -Name 'Experiment' -Default $null) }).Count -gt 0
        $facts.VariantRan = @($hookResults | Where-Object { $null -ne (Get-OptionalProperty -InputObject $_ -Name 'Variant' -Default $null) }).Count -gt 0
        $facts.OverlayAfterStart = @($hookResults | Where-Object { Test-PayloadOverlayApplied -Result $_ }).Count -gt 0
        $facts.OverlayApplied = $facts.OverlayAfterStart -or (@($hookResults | Where-Object { Test-OverlayExperimentRan -Result $_ }).Count -gt 0)
        if ((Get-OptionalProperty -InputObject $hook -Name 'Passed' -Default $false) -ne $true) {
            # De reden staat in de fout, en dus bovenaan de samenvatting (de rij Fout): een kanarie die niet blokkeert, staat altijd eerst.
            $reason = [string] (Get-OptionalProperty -InputObject $hook -Name 'FailureReason' -Default '')
            throw "De tests van versie $version zijn niet geslaagd.$(if ($reason) { " Reden: $reason" } else { '' })"
        }
    }
    catch {
        $facts.Error = ConvertTo-SafeText -Text $_.Exception.Message
        throw
    }
    finally {
        Set-RunDeadline -Utc $null
        $facts.TestVms = @($testVmSink)
        $facts.DurationMinutes = [math]::Round(((& $Context.Clock) - $started).TotalMinutes, 1)
        if ($collectActivity) {
            try {
                $names = [System.Collections.Generic.List[string]]::new()
                foreach ($reading in @($facts.Readings)) { $names.Add([string] $reading.ResourceGroup) }
                $names.Add($runGroup)
                $facts.Activity = Get-AzUsedOperation -ResourceGroup @($names | Select-Object -Unique) -StartUtc $started -EndUtc (& $Context.Clock)
            }
            catch {
                $facts.Warnings = @($facts.Warnings) + "Het activiteitenlogboek is niet gelezen: $(ConvertTo-SafeText -Text $_.Exception.Message)"
            }
        }
        Add-StepSummary -Line (New-TestModeSummaryLine -Facts $facts)
    }
}

# De samenvatting van mode test. De naam van de sectie met de tests (Tests na de build) en die van de diagnose (Diagnose eerste start) zijn
# dezelfde als bij mode build.
function New-TestModeSummaryLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Facts
    )

    $cost = Get-RunCostEstimate -BuildStarted $false -TestVms @($Facts.TestVms)
    $invariant = [Globalization.CultureInfo]::InvariantCulture
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("## Test van bestaande versie $($Facts.Version)")
    $lines.Add('')
    $lines.Add('| Onderdeel | Waarde |')
    $lines.Add('|---|---|')
    $lines.Add("| Resultaat | $(if ($Facts.Error) { 'mislukt' } else { 'gelukt' }) |")
    # Een foutinjectie (postBuild.experiment, Experiment.Lib.ps1) staat vlak onder 'Resultaat': de test telt dan nooit als geslaagd en bewijst niets over het image.
    $experimentName = [string] (Get-OptionalProperty -InputObject $Facts -Name 'Experiment' -Default '')
    if ($experimentName) {
        $ran = [bool] (Get-OptionalProperty -InputObject $Facts -Name 'ExperimentRan' -Default $false)
        $lines.Add("| Experiment | **$(Get-ExperimentBanner -Name $experimentName)** (postBuild.experiment in deze configuratie): $(if ($ran) { 'de foutinjectie is op de test-VM gestart; de uitkomst staat in de sectie Foutinjectie (experiment)' } else { 'niet gestart: de VM bereikte de stap niet (zie de fout en de tests)' }). Het beleid is niet veranderd; dit bewijst niets over het image. |")
    }
    # Een auditversie is nooit bruikbaar voor een examen: de regel staat vlak onder 'Resultaat'. In mode test komt de modus uit de configuratie van deze run; de modus waarmee de versie is gebouwd, wordt niet gelezen.
    if ([bool] (Get-OptionalProperty -InputObject $Facts -Name 'AuditVersion' -Default $false)) {
        $lines.Add("| Auditversie | **$($script:AuditVersionBanner)** (in mode test volgt dit uit appControl.mode van de configuratie van deze run; de modus waarmee de versie is gebouwd, is niet gelezen) |")
    }
    # Het opstartpatroon per run direct zichtbaar (StartEvidence.Lib.ps1): hoe lang het maken van de VM duurde (snel of traag) en wat de tijdlijn zegt over het AppLocker-beleid in de eerste start.
    foreach ($row in @(Get-OptionalProperty -InputObject $Facts -Name 'PatternRows' -Default @())) { $lines.Add("| $($row.Name) | $($row.Text) |") }
    $lines.Add('| Modus | test: alleen lezen en testen van een bestaande versie; geen bouw-VM, geen nieuwe versie en geen wijziging in de galleries |')
    $lines.Add("| Configuratie | $($Facts.Config) |")
    $lines.Add("| Versie | $($Facts.Version) |")
    $netMinutes = [int] (Get-OptionalProperty -InputObject $Facts -Name 'SafetyNetMinutes' -Default 0)
    if ($netMinutes -gt 0) {
        $lines.Add("| Veiligheidsnet | aan in deze configuratie (postBuild.safetyNetMinutes = $netMinutes): alleen op de test-VM('s) van deze run; het net herstelt de verbinding alleen als de VM-agent ongezond is; zie de sectie Veiligheidsnet (alleen test-VM) |")
    }
    if ([bool] (Get-OptionalProperty -InputObject $Facts -Name 'PayloadOverlay' -Default $false)) {
        if ([bool] (Get-OptionalProperty -InputObject $Facts -Name 'OverlayAfterStart' -Default $false)) {
            $lines.Add("| Payload-overlay | aan in deze configuratie (postBuild.payloadOverlay), toegepast na een geslaagde eerste start: de scripts van deze commit zijn voor de herstart, de probe, de aanvalstest en de eindstand over het image gezet (zie de sectie Overlay van de payload (experiment)). $($script:OverlayAfterStartBanner). |")
        }
        elseif ([bool] (Get-OptionalProperty -InputObject $Facts -Name 'OverlayApplied' -Default $false)) {
            $lines.Add("| Payload-overlay | aan in deze configuratie (postBuild.payloadOverlay), toegepast na een mislukte eerste start: de eerste start van een test-VM kwam niet klaar, dus de scripts van deze commit zijn over het image gezet voor de diagnose (zie Diagnose eerste start). $($script:OverlayBanner). De test van de versie telt dan nooit als geslaagd. |")
        }
        else {
            $lines.Add("| Payload-overlay | aan in deze configuratie (postBuild.payloadOverlay), niet toegepast: de VM bereikte de eerste start niet, of het neerzetten mislukte, of er was te weinig tijd (zie de secties Overlay van de payload (experiment) en Diagnose eerste start). $($script:OverlayAfterStartBanner). |")
        }
    }
    if ([bool] (Get-OptionalProperty -InputObject $Facts -Name 'AppControlVariant' -Default $false)) {
        $lines.Add("| Gehandhaafde variant | aan in deze configuratie (postBuild.appControlVariant): $(if ([bool] (Get-OptionalProperty -InputObject $Facts -Name 'VariantRan' -Default $false)) { "op de test-VM is $(Get-VariantPolicyNames -State ([pscustomobject]@{ Policies = [string] (Get-OptionalProperty -InputObject $Facts -Name 'VariantPolicies' -Default 'deny') })) vervangen door een gehandhaafde variant met een herstelknop (zie de sectie Gehandhaafde variant (experiment))" } else { 'niet gestart: de VM bereikte de stap niet (zie de fout en de tests)' }). $(Get-VariantBanner -Policies ([string] (Get-OptionalProperty -InputObject $Facts -Name 'VariantPolicies' -Default 'deny'))). |")
    }
    $lines.Add("| Duur van de run | $([math]::Round([double] $Facts.DurationMinutes, 1)) minuten |")
    if ($Facts.Error) {
        $lines.Add("| Fout | $($Facts.Error) |")
    }
    $lines.Add('')
    $lines.Add('### Versie in de galleries (alleen gelezen)')
    $lines.Add('')
    if (@($Facts.Readings).Count -eq 0) {
        $lines.Add('- De versie is niet gelezen: de run stopte voor het lezen (zie de fout).')
    }
    foreach ($reading in @($Facts.Readings)) {
        $state = if ($reading.Found) { "provisioningState $(if ($reading.Provisioning) { $reading.Provisioning } else { 'onbekend' }), replica in $($reading.Region): $(if ($reading.RegionState) { $reading.RegionState } else { 'niet gemeld' })" } else { 'niet gevonden of niet gelezen' }
        $lines.Add("- Gallery $($reading.Gallery) (groep $($reading.ResourceGroup)), versie $($reading.Version): $state; $(if ($reading.Ok) { 'klaar voor de test' } else { 'NIET klaar voor de test' })")
        foreach ($problem in @($reading.Problems)) { $lines.Add("  - Probleem: $problem") }
    }
    if (@($Facts.TestLines).Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Tests na de build')
        $lines.Add('')
        foreach ($line in @($Facts.TestLines)) { $lines.Add($line) }
    }
    if (@(Get-OptionalProperty -InputObject $Facts -Name 'OverlayLines' -Default @()).Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Overlay van de payload (experiment)')
        $lines.Add('')
        foreach ($line in @($Facts.OverlayLines)) { $lines.Add($line) }
    }
    if (@(Get-OptionalProperty -InputObject $Facts -Name 'VariantLines' -Default @()).Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Gehandhaafde variant (experiment)')
        $lines.Add('')
        foreach ($line in @($Facts.VariantLines)) { $lines.Add($line) }
    }
    if (@(Get-OptionalProperty -InputObject $Facts -Name 'ExperimentLines' -Default @()).Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Foutinjectie (experiment)')
        $lines.Add('')
        foreach ($line in @($Facts.ExperimentLines)) { $lines.Add($line) }
    }
    if (@(Get-OptionalProperty -InputObject $Facts -Name 'FirewallLines' -Default @()).Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Firewall bij de eerste start')
        $lines.Add('')
        foreach ($line in @($Facts.FirewallLines)) { $lines.Add($line) }
    }
    if (@(Get-OptionalProperty -InputObject $Facts -Name 'EndStateLines' -Default @()).Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Geblokkeerd in de eindstand')
        $lines.Add('')
        foreach ($line in @($Facts.EndStateLines)) { $lines.Add($line) }
    }
    if (@(Get-OptionalProperty -InputObject $Facts -Name 'LayersLines' -Default @()).Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Welke laag deed wat (applicatiecontrole, alleen lezen)')
        $lines.Add('')
        foreach ($line in @($Facts.LayersLines)) { $lines.Add($line) }
    }
    if (@(Get-OptionalProperty -InputObject $Facts -Name 'StartLines' -Default @()).Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Opstart en AppLocker (evidentie, alleen lezen)')
        $lines.Add('')
        foreach ($line in @($Facts.StartLines)) { $lines.Add($line) }
    }
    if (@(Get-OptionalProperty -InputObject $Facts -Name 'LadderLines' -Default @()).Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Herstelladder van de kanarie')
        $lines.Add('')
        foreach ($line in @($Facts.LadderLines)) { $lines.Add($line) }
    }
    if (@(Get-OptionalProperty -InputObject $Facts -Name 'PlatformLines' -Default @()).Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Platformonderdelen onder de toegestane lijst (alleen lezen)')
        $lines.Add('')
        foreach ($line in @($Facts.PlatformLines)) { $lines.Add($line) }
    }
    if (@($Facts.DiagnoseLines).Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Diagnose eerste start')
        $lines.Add('')
        foreach ($line in @($Facts.DiagnoseLines)) { $lines.Add($line) }
    }
    if (@(Get-OptionalProperty -InputObject $Facts -Name 'BootLines' -Default @()).Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Opstartbewijs zonder agent (boot diagnostics, alleen lezen)')
        $lines.Add('')
        foreach ($line in @($Facts.BootLines)) { $lines.Add($line) }
    }
    if (@(Get-OptionalProperty -InputObject $Facts -Name 'SafetyNetLines' -Default @()).Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Veiligheidsnet (alleen test-VM)')
        $lines.Add('')
        foreach ($line in @($Facts.SafetyNetLines)) { $lines.Add($line) }
    }
    $lines.Add('')
    $lines.Add('### Telling voor het gedeelde budget')
    $lines.Add('')
    $lines.Add("- VM's aangemaakt door deze run: $($cost.VmCount) (build-VM: 0, test-VM's: $(@($Facts.TestVms).Count))")
    $lines.Add("- Geschatte kosten: EUR $($cost.Eur.ToString('0.00', $invariant)) ($($cost.Basis); VM's EUR $($cost.VmEur.ToString('0.00', $invariant)) met de Windows-meter van 21 december 2026 voor West Europe; testnetwerk van de test-VM's (NAT gateway en openbaar IP) EUR $($cost.NetworkEur.ToString('0.00', $invariant)) volgens de Retail Prices API van 22 december 2026, voor elke regio met de prijs van West Europe, gerekend over de duur van de test-VM; niet meegerekend: de schijven van de VM's en de gegevensverwerking van de NAT gateways)")
    foreach ($note in $cost.Notes) { $lines.Add("- $note") }
    $lines.Add("- RISE-BUDGET vms=$($cost.VmCount) eur=$($cost.Eur.ToString('0.00', $invariant))")
    $lines.Add('')
    $lines.Add('### Rechten en gebruikte acties')
    $lines.Add('')
    $actions = @(Get-AzSafeRoleAction)
    $lines.Add("- Rolrechten die Azure weigerde tijdens deze stap: $(if ($actions.Count -gt 0) { $actions -join ', ' } else { 'geen gemeld' })")
    $lines.Add('- Welke acties de run echt gebruikte, staat in de lijst uit het activiteitenlogboek hieronder; een imageversie of gallery hoort er niet in te staan als iets dat is geschreven.')
    foreach ($warning in @($Facts.Warnings)) { $lines.Add("- Waarschuwing: $warning") }
    foreach ($line in @(Format-AzUsedOperationLine -Used $Facts.Activity)) { $lines.Add($line) }
    return @($lines)
}
