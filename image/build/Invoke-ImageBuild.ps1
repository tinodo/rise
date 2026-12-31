[CmdletBinding()]
param(
    [string] $Config,
    [string] $Repository,
    [string] $CommitSha,
    [string] $Ref,
    [string] $RunId,
    [int] $RunAttempt = 1,
    [string] $WorkDirectory,
    [ValidateSet('build', 'check', 'test')]
    [string] $Mode = 'build',
    [string] $Version = '',
    # De vaste bouwgroep van het onbewaakte onderhoud (alleen mode build, bouwmethode vm). Leeg: de run maakt zijn eigen groep en ruimt die op.
    [string] $BuildResourceGroup = '',
    [switch] $PreflightOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# De build van het image in Azure: bouwnetwerk en galleries, per-run resource group, Image Builder-sjabloon, bouwen en wachten,
# daarna de einddatum van de versies en, als postBuild.enabled in de configuratie aan staat, de tests met een test-VM.
# Het opruimen staat in Invoke-ImageCleanup.ps1 en draait altijd als aparte stap.
# Met -Mode check maakt het niets: het leest en valideert alleen (zie Invoke-ImageCheck), zonder kosten.
# Met -Mode test -Version <exacte versie> bouwt het niet: het test een bestaande versie (zie TestMode.Lib.ps1): alleen lezen in de galleries,
# dan dezelfde teststap als na een build met een eigen testnetwerk, daarna opruimen en de kosten tellen.
# Alles in Azure loopt via Invoke-AzSafe. Er komen geen ID's in het log.

. (Join-Path $PSScriptRoot 'ImageBuild.Azure.ps1')
. (Join-Path $PSScriptRoot 'ImageCheck.Lib.ps1')
. (Join-Path $PSScriptRoot 'ImageManifest.Lib.ps1')
. (Join-Path $PSScriptRoot 'ImageLifecycle.Lib.ps1')
. (Join-Path $PSScriptRoot 'VmBuild.Lib.ps1')
. (Join-Path $PSScriptRoot 'Invoke-PostBuildTests.ps1')
. (Join-Path $PSScriptRoot 'TestMode.Lib.ps1')
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\RisePack.Lib.ps1')

# De controles van mode check die Azure nodig hebben. Ze staan als niet beantwoord in de samenvatting als de controles ervoor mislukken.
# Welke het zijn, hangt af van de bouwmethode (buildMethod in de configuratie).
$script:CheckAzureNamesByMethod = @{
    aib = @(
        'Aanmelding en leesrechten op het subscription',
        'Resource providers staan op Registered',
        'Resource groups van de galleries, het bouwnetwerk en de identiteit zijn van de installatie',
        'Sloten op de groepen van de galleries en het bouwnetwerk gelezen (proef P-12)',
        'Validatie van de uitrollen (galleries, bouwnetwerk en sjabloon)',
        'Mag de identiteit van de workflow in de groepen schrijven? (afgeleid uit de validaties)'
    )
    vm = @(
        'Aanmelding en leesrechten op het subscription',
        'Resource providers staan op Registered',
        'Resource groups van de galleries en van de identiteit zijn van de installatie',
        'Sloten op de groepen van de galleries gelezen (proef P-12)',
        'Exacte versie van de Marketplace-image gelezen',
        'Validatie van de uitrollen (galleries en bouw-VM)',
        'Mag de identiteit van de workflow in de groepen schrijven? (afgeleid uit de validaties)'
    )
}

function Get-GitHeadSha {
    param([string] $RepositoryRoot)
    $sha = & git -C $RepositoryRoot rev-parse HEAD
    return ([string] $sha).Trim()
}

function Test-GitWorkingTreeClean {
    param([string] $RepositoryRoot)
    $status = & git -C $RepositoryRoot status --porcelain
    return [string]::IsNullOrWhiteSpace(($status -join ''))
}

function Invoke-BicepBuild {
    param(
        [Parameter(Mandatory)] [string] $BicepFile,
        [Parameter(Mandatory)] [string] $OutFile
    )

    if ($null -eq (Get-Command bicep -ErrorAction SilentlyContinue)) {
        throw 'bicep staat niet op het pad van de runner.'
    }
    $output = @(& bicep build $BicepFile --outfile $OutFile 2>&1 | ForEach-Object { $_.ToString() })
    if ($LASTEXITCODE -ne 0) {
        $output | ForEach-Object { Write-SafeLine $_ }
        throw "bicep build is mislukt voor $(Split-Path -Leaf $BicepFile)."
    }
    foreach ($line in $output) {
        if ($line -match 'Warning') {
            Write-SafeLine "bicep: $line"
        }
    }
}

function New-ImageBuildContext {
    param(
        [string] $Config,
        [string] $Repository,
        [string] $CommitSha,
        [string] $Ref,
        [string] $RunId,
        [int] $RunAttempt = 1,
        [string] $WorkDirectory,
        [string] $RepositoryRoot = (Get-ImageRepositoryRoot),
        [string] $Mode = 'build',
        [string] $Version = '',
        [string] $BuildResourceGroup = '',
        [scriptblock] $Bicep = { param($File, $Out) Invoke-BicepBuild -BicepFile $File -OutFile $Out },
        [scriptblock] $GitHead = { param($Root) Get-GitHeadSha -RepositoryRoot $Root },
        [scriptblock] $GitClean = { param($Root) Test-GitWorkingTreeClean -RepositoryRoot $Root },
        [scriptblock] $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds },
        [scriptblock] $Clock = { [DateTime]::UtcNow },
        # De naamomzetting voor de controle van de sites van het testprofiel (Test-TestProfileSiteResolution); een test geeft een eigen resolver.
        [scriptblock] $ResolveHost = { param($Name) Resolve-ImageHostName -Name $Name }
    )

    $started = & $Clock
    # De stap van mode test heeft een eigen tijdslimiet (TestStepTimeoutMinutes); de run eindigt zelf ook BuildStepReserveMinutes eerder.
    $stepMinutes = if ($Mode -eq 'test') { $script:TestStepTimeoutMinutes } else { $script:BuildStepTimeoutMinutes }
    return [pscustomobject]@{
        Config = $Config
        Repository = $Repository
        CommitSha = $CommitSha
        Ref = $Ref
        RunId = $RunId
        RunAttempt = $RunAttempt
        WorkDirectory = $WorkDirectory
        RepositoryRoot = $RepositoryRoot
        Mode = $Mode
        Version = $Version
        BuildResourceGroup = $BuildResourceGroup
        Bicep = $Bicep
        GitHead = $GitHead
        GitClean = $GitClean
        Sleep = $Sleep
        Clock = $Clock
        ResolveHost = $ResolveHost
        StartedUtc = $started
        DeadlineUtc = $started.AddMinutes($stepMinutes - $script:BuildStepReserveMinutes)
    }
}

function Assert-ImageBuildContext {
    param([Parameter(Mandatory)] [object] $Context, [switch] $SkipRefCheck)

    if (-not $SkipRefCheck -and $Context.Ref -ne 'refs/heads/main') {
        throw 'De Azure-stappen draaien alleen vanaf de hoofdbranch (refs/heads/main).'
    }
    if ($Context.CommitSha -notmatch '^[0-9a-f]{40}$') {
        throw 'De build gebruikt een volledige commit-SHA van 40 tekens.'
    }
    if ($Context.RunId -notmatch '^[0-9]{1,20}$') {
        throw 'Het run-ID ontbreekt of bestaat niet alleen uit cijfers.'
    }
    if ([string]::IsNullOrWhiteSpace($Context.WorkDirectory)) {
        throw 'De werkmap ontbreekt.'
    }
    $head = & $Context.GitHead $Context.RepositoryRoot
    if ($head -ne $Context.CommitSha) {
        throw 'De uitgecheckte commit is niet de commit van de run. De bestanden en de controlesommen zouden niet kloppen.'
    }
    if (-not (& $Context.GitClean $Context.RepositoryRoot)) {
        throw 'De werkmap van de repository is niet schoon. Een build gebruikt alleen wat in de commit staat.'
    }
}

function Invoke-ImageBuildPreflight {
    param([Parameter(Mandatory)] [object] $Context)

    $config = Read-ImageConfig -Path $Context.Config -RepositoryRoot $Context.RepositoryRoot -CheckPacks
    $method = Get-BuildMethod -Config $config
    $networkText = if ($method -eq 'aib') { "netwerk $($config.network.mode)" } else { 'eigen netwerk van de bouw-VM' }
    Write-SafeLine "Configuratie: $(Split-Path -Leaf $Context.Config), imagedefinitie $($config.imageDefinition), $(@($config.galleries).Count) gallery's, bouwmethode $method ($networkText)."

    foreach ($pack in $config.packs) {
        $directory = Join-Path $Context.RepositoryRoot "image\packs\$pack"
        $result = Test-RisePack -Pack (Get-Content -LiteralPath (Join-Path $directory 'pack.json') -Raw) -PackDirectory $directory
        if (-not $result.Valid) {
            foreach ($violation in $result.Violations) {
                Write-SafeLine "FOUT [$($violation.Code)]: $($violation.Message)"
            }
            throw "Pakket $pack is geweigerd door de toets."
        }
        Write-SafeLine "Pakket $pack voldoet aan de toets."
    }

    $steps = @(Read-PostPackStep -RepositoryRoot $Context.RepositoryRoot -Repository $Context.Repository -CommitSha $Context.CommitSha)
    Write-SafeLine "Stappen na de pakketten (schil, beleid, eerste start en lockdown): $($steps.Count)."

    $expectedBuild = Get-ExpectedWindowsBuild -Sku $config.windows.sku
    if ($null -eq $expectedBuild) {
        Write-SafeLine "Waarschuwing: het Windows-buildnummer van sku $($config.windows.sku) is niet te herleiden. De build controleert na Windows Update het buildnummer niet."
    }
    else {
        Write-SafeLine "Na Windows Update moet het Windows-buildnummer $expectedBuild zijn (sku $($config.windows.sku)); een andere hoofdversie laat de build mislukken."
    }

    # De tests na de build: de instellingen, de grens van 20 VM's per proef en het testprofiel. Ze gelden ook als de tests uit staan,
    # zodat een fout in de sectie postBuild nu al opvalt en niet pas als iemand de tests aanzet.
    $postBuild = Get-PostBuildSettings -Config $config
    if ($postBuild.PayloadOverlay -and $Context.Mode -ne 'test') {
        throw 'postBuild.payloadOverlay staat aan, maar dat is alleen voor mode test: de overlay zet de payload uit de repository over het image op een test-VM (na een mislukte eerste start voor de diagnose, na een geslaagde eerste start voor de rest van de test) en bewijst de scripts, niet het image. Een build of een controle gebruikt zo''n configuratie niet; kies een gewone configuratie.'
    }
    if ($postBuild.PayloadOverlay) {
        Write-SafeLine 'postBuild.payloadOverlay staat aan: de pipeline zet de payload uit de repository over het image heen op de test-VM, na een geslaagde eerste start voor de rest van de test (herstart, probe, aanvalstest en eindstand) en na een mislukte eerste start voor de diagnose (experiment D). Dit bewijst de scripts, NIET het image; de test van de versie telt nooit als geslaagd.'
    }
    if ($postBuild.AppControlVariant.Active -and $Context.Mode -ne 'test') {
        throw 'postBuild.appControlVariant heeft een beleidsregel op enforced, maar dat is alleen voor mode test: de variant vervangt op een test-VM de auditversie van de verbodsbasis door een gehandhaafde versie met een herstelknop en bewijst dat beleid, niet het image. Een build of een controle van een te accepteren versie gebruikt zo''n configuratie niet; kies een gewone configuratie.'
    }
    if ($postBuild.AppControlVariant.Active) {
        Write-SafeLine "postBuild.appControlVariant staat aan: de pipeline activeert op de test-VM een gehandhaafde variant van $(Get-VariantPolicyNames -State ([pscustomobject]@{ Policies = [string] $postBuild.AppControlVariant.Policies })) (denyBase $($postBuild.AppControlVariant.DenyBase), allowList $($postBuild.AppControlVariant.AllowList)) met een herstelknop na $($postBuild.AppControlVariant.RecoveryMinutes) minuten. Dit bewijst het beleid van de variant, NIET het image; de test van de versie telt nooit als geslaagd."
    }
    if ($postBuild.Experiment -and $Context.Mode -ne 'test') {
        throw "postBuild.experiment staat aan ($($postBuild.Experiment)), maar dat is alleen voor mode test: de foutinjectie, de meting of de proef start, stopt of laat crashen op een test-VM de dienst Application Identity (om de toestand van een trage VM na te bootsen of om AppIDSvc midden in een examen te meten) of plaatst er de herstelknop van de variant en herstart de VM (de proef van de knop), en bewijst niets over het image. Een build of een controle van een te accepteren versie gebruikt zo'n configuratie niet; kies een gewone configuratie."
    }
    if ($postBuild.Experiment) {
        $experimentDefinition = Get-ExperimentDefinition -Name $postBuild.Experiment
        if ($null -eq $experimentDefinition) { throw "postBuild.experiment $($postBuild.Experiment) staat niet in de tabel met experimenten (Experiment.Lib.ps1): het schema en de tabel horen bij elkaar te passen." }
        Write-SafeLine "postBuild.experiment staat aan: $(Get-ExperimentBanner -Name $postBuild.Experiment). De pipeline $([string] $experimentDefinition.Announce). Het beleid verandert niet."
    }
    $appControl = Get-AppControlMode -Config $config
    $plannedTestVms = if ($postBuild.Enabled) { @($postBuild.Galleries).Count } else { 0 }
    [void] (Assert-VmBudget -TestVmCount $plannedTestVms)
    $testProfile = New-PostBuildProfile -Config $config -RepositoryRoot $Context.RepositoryRoot
    $testPlans = @(Get-TestVmPlan -Config $config -Settings $postBuild -RunId ([string] $Context.RunId) -RunAttempt $Context.RunAttempt)
    [void] (New-TestVmParameters -Plan $testPlans[0] -Settings $postBuild -ImageDefinitionName $config.imageDefinition -ImageVersion '2000.1.1' `
            -Tags ([ordered]@{ 'rise-owner' = 'rise' }) -ProfileJson $testProfile.Json -AdminPassword (New-TestVmPassword) -Phase Vm)
    $diskControllers = @(Get-DiskControllerSetting -Config $config)
    # Mode test schrijft de definitie niet (er is geen build): dan zegt diskControllers niets over de versie die wordt getest.
    $writesDefinition = ($Context.Mode -ne 'test')
    if ($writesDefinition) {
        $diskText = if ($diskControllers -ccontains 'NVMe') { "SCSI en NVMe vanaf versie $(Get-DiskControllerStartVersion -Config $config)" } else { 'alleen SCSI' }
        Write-SafeLine "Schijfcontrollers van de image-definitie volgens de configuratie: $diskText (diskControllers). De run leest de definitie voor de uitrol: een feature is niet te verwijderen (gemeten), dus heeft de definitie al NVMe, dan houdt de run dat en waarschuwt ze als de configuratie het niet noemt."
    }
    if ($postBuild.Enabled) {
        $nvmeNote = if ($writesDefinition -and $diskControllers -ccontains 'NVMe' -and $postBuild.DiskController -cne 'NVMe') { ' NVMe staat wel in de definitie maar de test-VM start op SCSI: dat NVMe werkt, is dan niet gemeten.' } else { '' }
        Write-SafeLine "Tests na de build: aan. $plannedTestVms test-VM('s) van maat $($postBuild.VmSize) op $($postBuild.DiskController)$(if ($postBuild.AcceleratedNetworking) { ' met versnelde netwerkverbinding' }), modus van de applicatiecontrole $($appControl.Mode)$(if ($appControl.HasOverride) { " (verbodsbasis $($appControl.DenyBase), toegestane lijst $($appControl.AllowList))" }), eerste start binnen $($postBuild.FirstBootTimeoutMinutes) minuten. Samen met de build-VM hoogstens $($plannedTestVms + 1) van de 20 VM's per proef.$nvmeNote"
    }
    else {
        Write-SafeLine 'Tests na de build: uit (postBuild.enabled staat niet op true in de configuratie).'
    }
    if ([int] $postBuild.SafetyNetMinutes -gt 0) {
        if ($postBuild.Enabled) {
            Write-SafeLine "Veiligheidsnet (alleen test-VM): aan (postBuild.safetyNetMinutes = $($postBuild.SafetyNetMinutes)). Elke test-VM krijgt een eenmalige taak die na $($postBuild.SafetyNetMinutes) minuten de toestand van firewall en agent in C:\RISE\state\safetynet.txt schrijft en dan vaststelt of de VM-agent gezond is: is hij gezond, dan doet het net niets aan de firewall en telt de test gewoon mee; is hij ongezond, dan zet het de standaard voor uitgaand verkeer op Allow en is de VM NIET representatief en telt de test niet als geslaagd. Slaagt de eerste start, dan haalt de pipeline het net weg; de controle op mislukte verbindingen blijft aan en na de aanvalstest leest de pipeline Security 5157 (sectie Geblokkeerd in de eindstand). De pipeline wacht op een onbereikbare VM tot $($postBuild.SafetyNetMinutes + $script:SafetyNetGraceMinutes) minuten na het plaatsen van het net."
        }
        else {
            Write-SafeLine "Waarschuwing: postBuild.safetyNetMinutes is $($postBuild.SafetyNetMinutes), maar de tests na de build staan uit (postBuild.enabled): er komt geen test-VM en dus ook geen veiligheidsnet."
        }
    }

    # De sites van het testprofiel moeten op de runner oplosbaar zijn: de eerste start van de test-VM maakt het firewallplan met dezelfde naamomzetting en een
    # host zonder adres is daar een fout (apply-profile faalt en de eerste start komt niet klaar, zie image/payload/README.md). Zo valt het op voor een uur Azure.
    # Een tijdelijke fout van de naamomzetting is een waarschuwing, 'No such host' een fout.
    $siteCheck = $null
    if ($postBuild.Enabled) {
        $resolver = Get-OptionalProperty -InputObject $Context -Name 'ResolveHost' -Default $null
        if ($null -eq $resolver) {
            $resolver = { param($Name) Resolve-ImageHostName -Name $Name }
        }
        $siteCheck = Test-TestProfileSiteResolution -Site @($postBuild.Sites) -Resolver $resolver
        $origin = if ($postBuild.SitesFromConfig) { 'postBuild.sites' } else { 'de sites uit edge.allowedSites; postBuild.sites ontbreekt' }
        foreach ($warning in @($siteCheck.Warnings)) {
            Write-SafeLine "Waarschuwing: $warning"
        }
        if (@($siteCheck.Problems).Count -gt 0) {
            throw "De sites van het testprofiel zijn niet allemaal oplosbaar op de runner ($origin): $(@($siteCheck.Problems) -join '; '). De eerste start van de test-VM faalt dan in apply-profile (het firewallplan maakt per site een regel rise-edge-sites-N en een host zonder adres is een fout), zie image/payload/README.md. Kies een host die bestaat, of zet postBuild.sites op een kleinere lijst (ook een lege lijst mag; elke site moet in edge.allowedSites staan)."
        }
        if (@($siteCheck.Sites).Count -eq 0) {
            Write-SafeLine 'Sites van het testprofiel: geen (postBuild.sites is leeg). De firewallregels rise-edge-sites-N worden in deze test niet beproefd.'
        }
        else {
            $resolved = @($siteCheck.Hosts | Where-Object { $_.Outcome -eq 'resolved' }).Count
            Write-SafeLine "Sites van het testprofiel ($origin): $(@($siteCheck.Sites) -join ', '); op de runner oplosbaar: $resolved van $(@($siteCheck.Sites).Count)."
        }
    }

    $manifest = New-ImageManifest -RepositoryRoot $Context.RepositoryRoot -CommitSha $Context.CommitSha -Packs @($config.packs) -GeneratedUtc (& $Context.Clock) -ConfigSource $Context.Config
    $manifestCheck = Test-ImageManifest -Json $manifest.Json -RepositoryRoot $Context.RepositoryRoot
    if (-not $manifestCheck.Valid) {
        throw ("Het manifest is niet geldig:`n" + ($manifestCheck.Problems -join "`n"))
    }
    Write-SafeLine "Manifest: $(@($manifest.Files).Count) bestanden."

    $payloadScript = Join-Path $Context.RepositoryRoot 'image\build\vm\Install-Payload.ps1'
    if (-not (Test-Path -LiteralPath $payloadScript -PathType Leaf)) {
        throw 'image/build/vm/Install-Payload.ps1 ontbreekt.'
    }
    $payloadSha = Get-FileSha256Lf -Path $payloadScript

    # De scripts voor de VM die alleen de bouwmethode vm nodig heeft (Update-Windows.ps1 en Prepare-Capture.ps1). Ze staan op een vaste
    # plek in image/build/vm; ontbreken ze, dan stopt de preflight.
    $vmScripts = $null
    if ($method -eq 'vm') {
        $update = Get-WindowsUpdateSettings -Config $config
        $sysprep = Get-SysprepSettings -Config $config
        $labStrategies = @()
        if ($null -ne $sysprep.Lab) { $labStrategies = @($sysprep.Lab.Strategies) }
        $vmScripts = Get-VmBuildScriptInfo -RepositoryRoot $Context.RepositoryRoot -Repository $Context.Repository -CommitSha $Context.CommitSha -WindowsUpdate $update.Enabled `
            -SysprepTimeout:($null -ne $sysprep.TimeoutMinutes) -Lab:($null -ne $sysprep.Lab) -LabStrategy $labStrategies -CaptureStrategy $sysprep.Strategy
        if ($update.Enabled) {
            Write-SafeLine "Bouwmethode vm: Windows Update in hoogstens $($update.MaxPasses) passes (met herstart ertussen), daarna sysprep op de bouw-VM en een versie per gallery."
        }
        else {
            Write-SafeLine 'Bouwmethode vm: Windows Update staat uit (windowsUpdate.enabled false). Alleen voor een rooktest: het image heeft dan de updates van de Marketplace-image.'
        }
    }

    New-Item -ItemType Directory -Force -Path $Context.WorkDirectory | Out-Null
    $compiled = @{}
    foreach ($name in 'gallery', 'build-network', 'image-template', 'build-vm', 'test-vm') {
        $out = Join-Path $Context.WorkDirectory "$name.json"
        & $Context.Bicep (Join-Path $Context.RepositoryRoot "image\bicep\$name.bicep") $out
        $compiled[$name] = $out
    }

    $probe = New-ImageBuildParameters -Config $config -RunId $Context.RunId -RunAttempt $Context.RunAttempt -Repository $Context.Repository `
        -CommitSha $Context.CommitSha -ImageVersion '2000.1.1' -ManifestJson $manifest.Json -PayloadScriptSha256 $payloadSha `
        -PostPackSteps $steps -VmScripts $vmScripts -Now (& $Context.Clock) `
        -BuildResourceGroup ([string] (Get-OptionalProperty -InputObject $Context -Name 'BuildResourceGroup' -Default ''))
    Write-SafeLine "Parameters gecontroleerd voor resource group $($probe.RunResourceGroup)."
    if ($method -eq 'vm') {
        $names = @($probe.Steps | ForEach-Object { [string] $_['name'] })
        Write-SafeLine "Stappen op de bouw-VM, in volgorde: $($names -join ', '); daarna de vastlegfase: $((@($probe.MarkSteps | ForEach-Object { [string] $_['name'] }) -join ', ')), een herstart, de extensies, $((@($probe.CaptureSteps | ForEach-Object { [string] $_['name'] }) -join ', ')) en de versies in de galleries."
        if ($null -ne $probe.SysprepTimeoutMinutes) {
            Write-SafeLine "Sysprep wacht hoogstens $($probe.SysprepTimeoutMinutes) minuten (buildVm.sysprepTimeoutMinutes, -SysprepTimeoutSeconds)."
        }
        if (-not ($null -ne $probe.LabSteps -and $probe.LabSteps.Control)) {
            Write-SafeLine "Sysprep draait in de gewone Capture met de strategie $($probe.CaptureStrategy) (buildVm.sysprepStrategy; de productieset is $($script:SysprepProductionStrategies -join ', '), standaard $($script:DefaultSysprepStrategy)). Er is geen keten: de pipeline probeert nooit een tweede strategie."
            $strategyMeasurement = Get-SysprepStrategyMeasurement -Strategy ([string] $probe.CaptureStrategy)
            if ($strategyMeasurement -ne '') {
                Write-SafeLine $strategyMeasurement
            }
        }
        if ($null -ne $probe.LabSteps) {
            $partText = Get-VmLabDiagnosePartText -Lab $probe.LabSteps
            if ($probe.LabSteps.Control) {
                Write-SafeLine "Sysprep-lab, CONTROLERUN (buildVm.sysprepLab.control): alleen verify-windows-build, geen fase Mark en geen gewone Capture; de strategieen $($probe.LabSteps.Strategies -join ', ') van $($probe.LabSteps.TimeoutMinutes) minuten, na een mislukte proef de diagnose-delen $partText. Er komt geen imageversie en geen test-VM."
            }
            else {
                Write-SafeLine "Sysprep-lab (buildVm.sysprepLab): faalt de gewone Capture met sysprep-timeout, sysprep-failed, sysprep-not-started, process-start-failed of native-compile-failed, dan eerst de diagnose-delen $partText en daarna de strategieen $($probe.LabSteps.Strategies -join ', ') van $($probe.LabSteps.TimeoutMinutes) minuten, met na een mislukte proef dezelfde delen. Slaagt de gewone Capture, dan komt er een imageversie (het lab draait dan niet); draait het lab, dan komt er geen imageversie en geen test-VM."
            }
        }
        [void] (New-BuildVmParameters -Config $config -Tags ([ordered]@{ 'rise-owner' = 'rise' }) -SourceVersion '26200.1.1' -AdminPassword (New-TestVmPassword))
    }

    return [pscustomobject]@{
        Config = $config
        BuildMethod = $method
        Manifest = $manifest
        PayloadSha = $payloadSha
        PostPackSteps = $steps
        VmScripts = $vmScripts
        Compiled = $compiled
        TestSites = $siteCheck
    }
}

function Wait-ImageBuildRun {
    param(
        [Parameter(Mandatory)] [string] $ResourceGroup,
        [Parameter(Mandatory)] [string] $TemplateName,
        [Parameter(Mandatory)] [datetime] $RequestedUtc,
        [Parameter(Mandatory)] [int] $TimeoutMinutes,
        [int] $IntervalSeconds = 60,
        [scriptblock] $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds },
        [scriptblock] $Clock = { [DateTime]::UtcNow }
    )

    $probe = {
        param($Group, $Name, $Requested)
        $template = Get-AzImageTemplate -ResourceGroup $Group -Name $Name
        $status = Get-RunStatus -Template $template
        $started = ConvertTo-UtcTime -Text $status.Start
        $current = $null -eq $started -or $started -ge $Requested.AddMinutes(-2)
        $done = $current -and ($script:TerminalRunStates -contains $status.State)
        [pscustomobject]@{ Done = $done; Value = $status }
    }
    $wait = Invoke-WithPolling -Probe $probe -ProbeArgument @($ResourceGroup, $TemplateName, $RequestedUtc) `
        -TimeoutSeconds ($TimeoutMinutes * 60) -IntervalSeconds $IntervalSeconds -Sleep $Sleep -Clock $Clock
    return $wait
}

function Get-ImageBuildResult {
    param(
        [Parameter(Mandatory)] [string] $ResourceGroup,
        [Parameter(Mandatory)] [string] $TemplateName,
        [Parameter(Mandatory)] [object] $Config,
        [Parameter(Mandatory)] [string] $ImageVersion
    )

    $result = Invoke-AzSafe -Arguments @('image', 'builder', 'show-runs', '--name', $TemplateName, '--resource-group', $ResourceGroup, '--output', 'json') `
        -Quiet -Description 'uitvoer van de run lezen'
    $outputs = @(ConvertFrom-AzJson -Raw $result.Raw)
    $versions = [System.Collections.Generic.List[object]]::new()
    $index = 0
    foreach ($gallery in $Config.galleries) {
        $index++
        $name = "gallery-$index"
        $output = @($outputs | Where-Object { (Get-AzObjectValue -InputObject $_ -Name 'name') -eq $name }) | Select-Object -First 1
        $state = [string] (Get-AzObjectValue -InputObject $output -Name 'provisioningState')
        $artifact = Get-VersionFromArtifactId -ArtifactId ([string] (Get-AzObjectValue -InputObject $output -Name 'artifactId'))
        $ok = $state -eq 'Succeeded' -and $null -ne $artifact -and $artifact.Version -eq $ImageVersion -and $artifact.Gallery -eq $gallery.name
        $versions.Add([pscustomobject]@{
                Gallery = $gallery.name
                ResourceGroup = $gallery.resourceGroup
                Version = if ($null -ne $artifact) { $artifact.Version } else { '' }
                State = if ($state) { $state } else { 'ontbreekt' }
                Ok = $ok
            })
    }
    return @($versions)
}

function Set-ImageVersionMetadata {
    param(
        [Parameter(Mandatory)] [object] $Config,
        [Parameter(Mandatory)] [object[]] $Versions,
        [Parameter(Mandatory)] [datetime] $Now,
        [AllowNull()] [string] $SourceVersion
    )

    $warnings = [System.Collections.Generic.List[string]]::new()
    $days = [int] (Get-OptionalProperty -InputObject (Get-OptionalProperty -InputObject $Config -Name 'versioning') -Name 'endOfLifeDays' -Default 0)
    foreach ($version in $Versions) {
        if (-not $version.Ok) { continue }
        $common = @(
            'sig', 'image-version', 'update', '--resource-group', $version.ResourceGroup, '--gallery-name', $version.Gallery,
            '--gallery-image-definition', $Config.imageDefinition, '--gallery-image-version', $version.Version)
        if ($days -gt 0) {
            $end = $Now.ToUniversalTime().Date.AddDays($days).ToString("yyyy-MM-dd'T'00:00:00+00:00", [Globalization.CultureInfo]::InvariantCulture)
            $answer = Invoke-AzSafe -Arguments ($common + @('--set', "publishingProfile.endOfLifeDate=$end", '--output', 'none')) `
                -AllowFailure -Description "einddatum zetten op versie $($version.Version) van $($version.Gallery)"
            if (-not $answer.Success) {
                $warnings.Add("De einddatum van versie $($version.Version) in $($version.Gallery) is niet gezet. De einddatum is alleen informatief.")
            }
        }
        if ($SourceVersion -match '^[0-9A-Za-z._-]+$') {
            $answer = Invoke-AzSafe -Arguments ($common + @('--set', "tags.rise-source-version=$SourceVersion", '--output', 'none')) `
                -AllowFailure -Description "bronversie vastleggen op versie $($version.Version) van $($version.Gallery)"
            if (-not $answer.Success) {
                $warnings.Add("De bronversie van Windows is niet als tag op versie $($version.Version) in $($version.Gallery) gezet.")
            }
        }
    }
    return @($warnings)
}

function Get-StagingFact {
    param(
        [Parameter(Mandatory)] [string] $ResourceGroup,
        [Parameter(Mandatory)] [string] $TemplateName
    )

    $template = Get-AzImageTemplate -ResourceGroup $ResourceGroup -Name $TemplateName
    $name = Get-ResourceNameFromId -ResourceId ([string] (Get-AzObjectValue -InputObject $template -Name 'exactStagingResourceGroup'))
    # De naam gaat naar Azure zoals hij is (GroupName); wat de samenvatting toont, is alleen de vorm van een naam (Name, via Get-SafeName).
    $facts = [ordered]@{ GroupName = $name; Name = (Get-SafeName -Value $name); Exists = $false; Tags = $null; ManagedBy = ''; Resources = 'niet gelezen' }
    if ($name -and (Test-AzResourceGroup -Name $name)) {
        $facts.Exists = $true
        $info = Get-AzGroupDetail -Name $name
        if ($info.Found) {
            $facts.Tags = $info.Tags
            $facts.ManagedBy = $info.ManagedBy
        }
    }
    $source = Get-AzObjectValue -InputObject $template -Name 'source'
    $exact = [string] (Get-AzObjectValue -InputObject $source -Name 'exactVersion')
    $facts.SourceExactVersion = $(if ($exact -match '^[0-9A-Za-z._-]{1,64}$') { $exact } else { '' })
    if ($name) {
        $facts.Resources = Format-AzResourceSummary -Summary (Get-AzResourceSummary -ResourceGroup $name)
    }
    return [pscustomobject]$facts
}

function New-BuildSummaryLine {
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Facts)

    $method = [string] (Get-OptionalProperty -InputObject $Facts -Name 'BuildMethod' -Default 'aib')
    $cost = Get-RunCostEstimate -BuildStarted ([bool] $Facts.BuildStarted) -BuildVmSize ([string] $Facts.BuildVmSize) `
        -BuildMinutes ([double] $Facts.DurationMinutes) -BuildNetworkMinutes ([double] (Get-OptionalProperty -InputObject $Facts -Name 'BuildNetworkMinutes' -Default 0)) `
        -TestVms @($Facts.TestVms)
    $invariant = [Globalization.CultureInfo]::InvariantCulture
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("## Image-build $($Facts.ImageVersion)")
    $lines.Add('')
    $lines.Add('| Onderdeel | Waarde |')
    $lines.Add('|---|---|')
    $lines.Add("| Resultaat | $(if ($Facts.Error) { 'mislukt' } else { 'gelukt' }) |")
    # Een auditversie is nooit bruikbaar voor een examen: de regel staat vlak onder 'Resultaat', zodat een geslaagde auditbouw niet voor een geaccepteerde versie wordt aangezien.
    if ([bool] (Get-OptionalProperty -InputObject $Facts -Name 'AuditVersion' -Default $false)) {
        $lines.Add("| Auditversie | **$($script:AuditVersionBanner)** |")
    }
    # Het opstartpatroon per run direct zichtbaar (StartEvidence.Lib.ps1): hoe lang het maken van de test-VM duurde (snel of traag) en wat de tijdlijn zegt over het AppLocker-beleid in de eerste start.
    foreach ($row in @(Get-OptionalProperty -InputObject $Facts -Name 'PatternRows' -Default @())) { $lines.Add("| $($row.Name) | $($row.Text) |") }
    $lines.Add("| Configuratie | $($Facts.Config) |")
    $lines.Add("| Bouwmethode | $(if ($method -eq 'vm') { 'vm: eigen bouw-VM met Run Command, zonder Image Builder en zonder opslagonderdeel van ons' } else { 'aib: Azure VM Image Builder' }) |")
    $lines.Add("| $(if ($method -eq 'vm') { 'Regio van de bouw-VM' } else { 'Regio van het sjabloon' }) | $($Facts.Location) |")
    $lines.Add("| Netwerk | $($Facts.NetworkMode) |")
    $lines.Add("| Staat van de run | $($Facts.RunState) $($Facts.RunSubState) |")
    $lines.Add("| Duur van de run | $([math]::Round([double] $Facts.DurationMinutes, 1)) minuten |")
    $lines.Add("| Windows-bron (exact) | $($Facts.SourceExactVersion) |")
    foreach ($version in @($Facts.Versions)) {
        $lines.Add("| Versie in $($version.Gallery) | $($version.Version) ($($version.State)) |")
    }
    # Het resultaat van de tests zoals het als tag op de versies staat (rise-tests): alleen na een teststap.
    $testResult = [string] (Get-OptionalProperty -InputObject $Facts -Name 'TestResult' -Default '')
    if ($testResult -ne '') { $lines.Add("| Testresultaat op de versies | $testResult |") }
    foreach ($row in @(Get-OptionalProperty -InputObject $Facts -Name 'DiskControllers' -Default @())) {
        $lines.Add("| Schijfcontrollers van de definitie in $($row.Gallery) | $($row.Text) |")
    }
    if ($Facts.Error) {
        $lines.Add("| Fout | $($Facts.Error) |")
    }
    foreach ($line in @(Format-AzDeploymentValidationLine -Validation @($Facts.Validations))) { $lines.Add($line) }
    if ($method -eq 'vm') {
        $steps = @(Get-OptionalProperty -InputObject $Facts -Name 'BuildSteps' -Default @())
        $lines.Add('')
        $lines.Add('### Bouw op een eigen VM (duur per stap)')
        $lines.Add('')
        if ($steps.Count -gt 0) {
            $lines.Add('| Stap | Duur |')
            $lines.Add('|---|---|')
            foreach ($step in $steps) { $lines.Add("| $($step.Name) | $(Format-Minute -Seconds $step.Seconds) minuten |") }
        }
        else {
            $lines.Add('- Er is geen stap op de bouw-VM uitgevoerd.')
        }
        foreach ($note in @(Get-OptionalProperty -InputObject $Facts -Name 'BuildNotes' -Default @())) { $lines.Add("- $note") }
        # Wat de pipeline op de bouw-VM mat (bijvoorbeeld wat het bouwaccount bleek te zijn). Elke regel is door de pipeline zelf geschreven.
        $measured = @(Get-OptionalProperty -InputObject $Facts -Name 'Measured' -Default @())
        if ($measured.Count -gt 0) {
            $lines.Add('')
            $lines.Add('### Gemeten op de bouw-VM')
            $lines.Add('')
            foreach ($item in $measured) { $lines.Add("- $item") }
        }
        # Mislukte stappen met hun laatste regels, en de stappen die na een fout nog draaiden (diagnosemodus). De regels komen van
        # Get-VmOutputTail: alleen ASCII, ingekort en zonder ID's.
        $results = @(Get-OptionalProperty -InputObject $Facts -Name 'StepResults' -Default @())
        $shown = @($results | Where-Object { $_.Outcome -eq 'mislukt' -or $_.AfterFailure })
        if (@($shown | Where-Object { $_.Outcome -eq 'mislukt' }).Count -gt 0) {
            $lines.Add('')
            $lines.Add('### Mislukte stappen')
            $lines.Add('')
            $lines.Add('| Stap | Uitkomst | Afsluitcode | Opmerking |')
            $lines.Add('|---|---|---|---|')
            foreach ($result in $shown) {
                $code = if ($result.ExitCode -ne '') { $result.ExitCode } else { '-' }
                $remarks = @()
                $reason = [string] (Get-OptionalProperty -InputObject $result -Name 'Reason' -Default '')
                if ($reason -ne '') { $remarks += $reason }
                if ($result.AfterFailure) { $remarks += 'na eerdere fout uitgevoerd (alleen diagnose)' }
                $lines.Add("| $($result.Name) | $($result.Outcome) | $code | $($remarks -join '; ') |")
            }
            foreach ($result in @($shown | Where-Object { $_.Outcome -eq 'mislukt' })) {
                $lines.Add('')
                $lines.Add("Laatste regels van de VM bij stap $($result.Name):")
                $lines.Add('')
                if (@($result.Tail).Count -eq 0) { $lines.Add('    (geen uitvoer)') }
                foreach ($tailLine in @($result.Tail)) { $lines.Add("    $tailLine") }
            }
        }
        # De uitvoer van Prepare-Capture.ps1, ook bij succes: de laatste 25 regels van Get-VmCaptureOutputLine (alleen ASCII, zonder ID's), eerst
        # die van de fase Mark (voor de herstart) en dan die van de fase Capture (sysprep).
        $markOutput = @(Get-OptionalProperty -InputObject $Facts -Name 'MarkOutput' -Default @())
        if ($markOutput.Count -gt 0) {
            $lines.Add('')
            $lines.Add('### Uitvoer van Prepare-Capture.ps1, fase Mark (laatste 25 regels, ook bij succes; diagnose)')
            $lines.Add('')
            foreach ($markLine in $markOutput) { $lines.Add("    $markLine") }
        }
        $captureOutput = @(Get-OptionalProperty -InputObject $Facts -Name 'CaptureOutput' -Default @())
        if ($captureOutput.Count -gt 0) {
            $lines.Add('')
            $lines.Add('### Uitvoer van Prepare-Capture.ps1, fase Capture (laatste 25 regels, ook bij succes; diagnose)')
            $lines.Add('')
            foreach ($captureLine in $captureOutput) { $lines.Add("    $captureLine") }
        }
        # De sectie Sysprep-diagnose van het sysprep-lab (buildVm.sysprepLab): alleen als het lab draaide.
        foreach ($labLine in @(Get-VmSysprepLabSummaryLine -Lab (Get-OptionalProperty -InputObject $Facts -Name 'SysprepLab'))) { $lines.Add($labLine) }
    }
    if (@($Facts.TestLines).Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Tests na de build')
        $lines.Add('')
        foreach ($line in @($Facts.TestLines)) { $lines.Add($line) }
    }
    # Wat de eerste start met de firewall deed (FirstBootFirewall.Lib.ps1): de reden uit first-boot.json en of de zelfcontrole van de transactie liep, per test-VM.
    $firewallLines = @(Get-OptionalProperty -InputObject $Facts -Name 'FirewallLines' -Default @())
    if ($firewallLines.Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Firewall bij de eerste start')
        $lines.Add('')
        foreach ($line in $firewallLines) { $lines.Add($line) }
    }
    # Wat de dichte firewall aan het EINDE blokkeert, na de aanvalstest (EndState.Lib.ps1): de geblokkeerde verbindingen (Security 5157), het besluit over de agent en het aantal Run Commands
    # dat slaagde nadat de firewall dicht was, per test-VM.
    $endStateLines = @(Get-OptionalProperty -InputObject $Facts -Name 'EndStateLines' -Default @())
    if ($endStateLines.Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Geblokkeerd in de eindstand')
        $lines.Add('')
        foreach ($line in $endStateLines) { $lines.Add($line) }
    }
    # Welke laag van de applicatiecontrole wat deed (AppControlLayers.Lib.ps1): per poging van de aanvalstest, de staat van AppLocker en App Control, de gebeurtenissen, het logboek van de aanvalstest en Defender, alleen gelezen.
    $layersLines = @(Get-OptionalProperty -InputObject $Facts -Name 'LayersLines' -Default @())
    if ($layersLines.Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Welke laag deed wat (applicatiecontrole, alleen lezen)')
        $lines.Add('')
        foreach ($line in $layersLines) { $lines.Add($line) }
    }
    # Opstart en AppLocker (StartEvidence.Lib.ps1): wat de dienstenbeheerder over AppIDSvc zei, AppLocker op schijf en in het register (alleen metadata), de vingerafdruk van de host en de opstartprestatie van Windows, alleen gelezen.
    $startLines = @(Get-OptionalProperty -InputObject $Facts -Name 'StartLines' -Default @())
    if ($startLines.Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Opstart en AppLocker (evidentie, alleen lezen)')
        $lines.Add('')
        foreach ($line in $startLines) { $lines.Add($line) }
    }
    # De herstelladder van de kanarie (CanaryLadder.Lib.ps1): alleen als de kanarie op een test-VM in het hele venster nooit blokkeerde: wat de stappen deden en of de kanarie erna blokkeerde.
    $ladderLines = @(Get-OptionalProperty -InputObject $Facts -Name 'LadderLines' -Default @())
    if ($ladderLines.Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Herstelladder van de kanarie')
        $lines.Add('')
        foreach ($line in $ladderLines) { $lines.Add($line) }
    }
    # De platformonderdelen onder de toegestane lijst (CodeIntegrityBlocks.Lib.ps1 en PlatformAcl.Lib.ps1): wat de lijst in de auditronde nog blokkeert (3076 en 3077 per map, bestand, ondertekenaar en UserWriteable) en de ACL-meting.
    $platformLines = @(Get-OptionalProperty -InputObject $Facts -Name 'PlatformLines' -Default @())
    if ($platformLines.Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Platformonderdelen onder de toegestane lijst (alleen lezen)')
        $lines.Add('')
        foreach ($line in $platformLines) { $lines.Add($line) }
    }
    # De diagnose van een eerste start die niet klaar kwam (FirstBootDiagnose.Lib.ps1): per test-VM een korte regel of de volledige diagnose.
    $diagnoseLines = @(Get-OptionalProperty -InputObject $Facts -Name 'DiagnoseLines' -Default @())
    if ($diagnoseLines.Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Diagnose eerste start')
        $lines.Add('')
        foreach ($line in $diagnoseLines) { $lines.Add($line) }
    }
    # Wat Azure zonder VM-agent over een test-VM zegt die niet antwoordde (BootEvidence.Lib.ps1): de instance view, de seriele log van de beheerde boot diagnostics en of er een screenshot is, alleen gelezen.
    $bootLines = @(Get-OptionalProperty -InputObject $Facts -Name 'BootLines' -Default @())
    if ($bootLines.Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Opstartbewijs zonder agent (boot diagnostics, alleen lezen)')
        $lines.Add('')
        foreach ($line in $bootLines) { $lines.Add($line) }
    }
    # Het veiligheidsnet van de test-VM (SafetyNet.Lib.ps1): alleen als de configuratie het aanzette.
    $safetyNetLines = @(Get-OptionalProperty -InputObject $Facts -Name 'SafetyNetLines' -Default @())
    if ($safetyNetLines.Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Veiligheidsnet (alleen test-VM)')
        $lines.Add('')
        foreach ($line in $safetyNetLines) { $lines.Add($line) }
    }
    # De levenscyclus van de versies in de galleries (ImageLifecycle.Lib.ps1): hoeveel geslaagd zijn, de nieuwste geslaagde versie en de versies voorbij hun einddatum. Alleen lezen, nooit verwijderen.
    $lifecycleLines = @(Get-OptionalProperty -InputObject $Facts -Name 'LifecycleLines' -Default @())
    if ($lifecycleLines.Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Versies in de galleries (levenscyclus, alleen lezen)')
        $lines.Add('')
        foreach ($line in $lifecycleLines) { $lines.Add($line) }
    }
    $lines.Add('')
    $lines.Add('### Telling voor het gedeelde budget')
    $lines.Add('')
    $lines.Add("- VM's aangemaakt door deze run: $($cost.VmCount) (build-VM: $(if ($Facts.BuildStarted) { 1 } else { 0 }), test-VM's: $(@($Facts.TestVms).Count))")
    $networkText = if ($method -eq 'vm') {
        "NAT gateway en openbaar IP van het netwerk van de bouw-VM en van de test-VM's EUR $($cost.NetworkEur.ToString('0.00', $invariant)) volgens de Retail Prices API van 22 december 2026, voor elke regio met de prijs van West Europe, gerekend over de duur van de VM; niet meegerekend: de schijven van de VM's, de opslag van de galleryversies en de gegevensverwerking van de NAT gateways"
    }
    else {
        "testnetwerk van de test-VM's (NAT gateway en openbaar IP) EUR $($cost.NetworkEur.ToString('0.00', $invariant)) volgens de Retail Prices API van 22 december 2026, voor elke regio met de prijs van West Europe, gerekend over de duur van de test-VM; niet meegerekend: de NAT gateway van het bouwnetwerk, de Container Instance, de opslag en de gegevensverwerking van de NAT gateways"
    }
    $lines.Add("- Geschatte kosten: EUR $($cost.Eur.ToString('0.00', $invariant)) ($($cost.Basis); VM's EUR $($cost.VmEur.ToString('0.00', $invariant)) met de Windows-meter van 21 december 2026 voor West Europe; $networkText)")
    foreach ($note in $cost.Notes) { $lines.Add("- $note") }
    $lines.Add("- RISE-BUDGET vms=$($cost.VmCount) eur=$($cost.Eur.ToString('0.00', $invariant))")
    $lines.Add('')
    if ($method -eq 'vm') {
        $lines.Add('### Gemeten bij proef P-12 (rechten en sloten)')
        $lines.Add('')
        $lines.Add('- De bouwmethode vm gebruikt geen Image Builder, dus er is geen staging-groep en geen Container Instance om op te ruimen.')
    }
    else {
        $lines.Add('### Gemeten bij proef P-12 (Image Builder en de staging-groep)')
        $lines.Add('')
        if ($null -ne $Facts.Staging) {
            $lines.Add("- Naam van de staging-resource group: $($Facts.Staging.Name)")
            $lines.Add("- Bestond tijdens de run: $($Facts.Staging.Exists)")
            $lines.Add("- Tags van de staging-groep: $(ConvertTo-TagText -Tags $Facts.Staging.Tags)")
            $lines.Add("- managedBy van de staging-groep: $(Get-SafeManagedByText -Value $Facts.Staging.ManagedBy)")
            $lines.Add("- Resources in de staging-groep na de build: $($Facts.Staging.Resources)")
        }
        else {
            $lines.Add('- De staging-groep is niet vastgesteld (de run is niet gestart of het sjabloon is niet te lezen).')
        }
    }
    $actions = @(Get-AzSafeRoleAction)
    $lines.Add("- Rolrechten die Azure weigerde tijdens deze stap: $(if ($actions.Count -gt 0) { $actions -join ', ' } else { 'geen gemeld' })")
    if ($method -eq 'vm') {
        $lines.Add('- Welke acties de run echt gebruikte, staat in de lijst uit het activiteitenlogboek hieronder.')
    }
    else {
        $lines.Add('- Welke acties de run echt gebruikte, staat in de lijst uit het activiteitenlogboek hieronder. Of de groep verdwijnt als het sjabloon wordt verwijderd, meet de opruimstap.')
    }
    if (@($Facts.Locks).Count -gt 0) {
        $lockScope = if ($method -eq 'vm') { 'van de galleries (en van de vaste bouwgroep, als de run die gebruikt)' } else { 'van de galleries en van het bouwnetwerk' }
        $lines.Add("- Sloten op de resource groups $lockScope, alleen gelezen (de pipeline maakt of verwijdert nooit een slot; geen sloten is geen fout):")
        foreach ($line in @(Format-AzLockLine -Summary @($Facts.Locks))) { $lines.Add("  $line") }
    }
    foreach ($warning in @($Facts.Warnings)) { $lines.Add("- Waarschuwing: $warning") }
    foreach ($line in @(Format-AzUsedOperationLine -Used $Facts.Activity)) { $lines.Add($line) }
    return @($lines)
}

function Invoke-ImageBuildAzure {
    param(
        [Parameter(Mandatory)] [object] $Context,
        [Parameter(Mandatory)] [object] $Preflight
    )

    $config = $Preflight.Config
    $method = Get-BuildMethod -Config $config
    $vmScripts = Get-OptionalProperty -InputObject $Preflight -Name 'VmScripts'
    $networkGroup = if ($method -eq 'aib' -and $config.network.mode -eq 'own') { [string] $config.network.resourceGroup } else { '' }
    $testVmSink = [System.Collections.Generic.List[object]]::new()
    $fixedGroup = [string] (Get-OptionalProperty -InputObject $Context -Name 'BuildResourceGroup' -Default '')
    $facts = [ordered]@{
        Config = Split-Path -Leaf $Context.Config
        ImageVersion = '(nog niet bepaald)'
        Location = $config.galleries[0].location
        BuildMethod = $method
        NetworkMode = $(if ($method -eq 'aib') { [string] $config.network.mode } else { "eigen netwerk van de bouw-VM in $(if ($fixedGroup) { 'de vaste bouwgroep' } else { 'de groep van de run' }) (NAT gateway, geen openbaar IP op de NIC)" })
        BuildVmSize = $config.buildVm.size
        BuildStarted = $false
        RunState = 'niet gestart'
        RunSubState = ''
        DurationMinutes = 0.0
        BuildNetworkMinutes = 0.0
        BuildSteps = @()
        BuildNotes = @()
        StepResults = @()
        SourceExactVersion = ''
        Versions = @()
        DiskControllers = @()
        Staging = $null
        Activity = $null
        Locks = @()
        Validations = @()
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
        AuditVersion = (Test-AuditVersion -Config $config)
        TestResult = ''
        LifecycleLines = @()
        Warnings = @()
        Error = ''
    }
    Clear-AzDeploymentValidation
    $now = & $Context.Clock
    $templateName = $script:TemplateName
    $runGroup = if ($fixedGroup) { $fixedGroup } else { Get-RunResourceGroupName -RunId $Context.RunId -RunAttempt $Context.RunAttempt }
    $collectActivity = $false
    Set-RunDeadline -Utc $Context.DeadlineUtc
    try {
        Assert-AzResourceProviderRegistered -Namespace @(Get-RequiredResourceProvider -Method $method)
        # Er gaat pas iets naar de groepen van de galleries en het bouwnetwerk als ze zijn zoals de eenmalige installatie ze maakt:
        # de naam begint met rg-rise en de tags rise-owner=rise en rise-purpose (gallery of image-network) staan erop.
        foreach ($gallery in $config.galleries) {
            [void] (Assert-AzChainGroup -Name $gallery.resourceGroup -Purpose 'gallery' -What "gallery $($gallery.name)")
        }
        if ($networkGroup) {
            [void] (Assert-AzChainGroup -Name $networkGroup -Purpose 'image-network' -What 'het bouwnetwerk')
        }
        if ($fixedGroup) {
            [void] (Assert-AzChainGroup -Name $fixedGroup -Purpose 'image-build' -What 'de vaste bouwgroep')
        }

        # Meetpunt P-12: alleen lezen. De pipeline maakt of verwijdert nooit een slot, en haar rol kan het ook niet.
        $lockGroups = [System.Collections.Generic.List[string]]::new()
        foreach ($gallery in $config.galleries) { $lockGroups.Add($gallery.resourceGroup) }
        if ($networkGroup) { $lockGroups.Add($networkGroup) }
        if ($fixedGroup) { $lockGroups.Add($fixedGroup) }
        $facts.Locks = @(@($lockGroups | Select-Object -Unique) | ForEach-Object { Get-AzLockSummary -ResourceGroup $_ })

        # Alleen lezen, voordat er iets is gemaakt: de versies in de galleries (het versienummer van deze run) en de feature DiskControllerTypes van de definities (een GET met az rest, zie Get-LiveDiskControllerFeature:
        # de CLI laat startsAtVersion weg). Bestaat de gallery of de definitie nog niet (de eerste run), dan is er niets te lezen. Azure weigert een uitrol van de definitie die een bestaande feature weglaat en wist de
        # startversie van een feature die zonder die waarde wordt gestuurd (gemeten op 30 december 2026), dus de uitrol hieronder houdt wat er staat, ook de startversie (Resolve-DiskControllerFeature).
        # Haalt de versie van de run de startversie van NVMe niet, dan stopt de run hier, voordat er iets is gemaakt.
        $existing = [System.Collections.Generic.List[string]]::new()
        foreach ($gallery in $config.galleries) {
            $description = "versies van gallery $($gallery.name) lezen"
            $list = Invoke-AzSafe -Arguments @(
                'sig', 'image-version', 'list', '--resource-group', $gallery.resourceGroup, '--gallery-name', $gallery.name,
                '--gallery-image-definition', $config.imageDefinition, '--query', '[].name', '--output', 'json') -AllowFailure -Quiet -Description $description
            if (Assert-AzReadAnswer -Answer $list -Description $description) {
                foreach ($name in @(ConvertFrom-AzJson -Raw $list.Raw)) { $existing.Add([string] $name) }
            }
        }
        $version = Get-NextImageVersion -ExistingVersions @($existing) -Now $now
        $facts.ImageVersion = $version
        Write-SafeLine "Nieuwe imageversie: $version"

        $diskFeatures = @{}
        foreach ($gallery in $config.galleries) {
            $live = Get-LiveDiskControllerFeature -ResourceGroup $gallery.resourceGroup -Gallery $gallery.name -ImageDefinition $config.imageDefinition
            $resolved = Resolve-DiskControllerFeature -Config $config -Live $live -Gallery $gallery.name
            Assert-DiskControllerStartReached -Resolution $resolved -ImageVersion $version -Gallery $gallery.name
            if ($resolved.Text -ne '') {
                $facts.DiskControllers = @($facts.DiskControllers) + [pscustomobject]@{ Gallery = $gallery.name; Text = $resolved.Text }
                Write-SafeLine "Schijfcontrollers van de definitie in gallery $($gallery.name): $($resolved.Text)."
            }
            if ($resolved.Warning -ne '') {
                $facts.Warnings = @($facts.Warnings) + "Gallery $($gallery.name): $($resolved.Warning)"
                Write-SafeLine "Waarschuwing: gallery $($gallery.name): $($resolved.Warning)"
            }
            $diskFeatures[$gallery.name] = $resolved
        }

        $parameters = New-ImageBuildParameters -Config $config -RunId $Context.RunId -RunAttempt $Context.RunAttempt -Repository $Context.Repository `
            -CommitSha $Context.CommitSha -ImageVersion $version -ManifestJson $Preflight.Manifest.Json -PayloadScriptSha256 $Preflight.PayloadSha `
            -PostPackSteps $Preflight.PostPackSteps -VmScripts $vmScripts -Now $now -DiskControllerFeature $diskFeatures -BuildResourceGroup $fixedGroup

        $collectActivity = $true
        # Elke uitrol wordt eerst gevalideerd (deployment group validate): een sjabloonfout stopt de run voordat er iets is gemaakt.
        if ($null -ne $parameters.Network) {
            Invoke-ValidatedAzDeployment -ResourceGroup $parameters.Network.ResourceGroup -Name "rise-aibnet-$($Context.RunId)" `
                -TemplateFile $Preflight.Compiled['build-network'] -Parameters $parameters.Network.Parameters -WorkDirectory $Context.WorkDirectory
        }
        $index = 0
        foreach ($gallery in $parameters.Galleries) {
            $index++
            Invoke-ValidatedAzDeployment -ResourceGroup $gallery.ResourceGroup -Name "rise-gallery-$index-$($Context.RunId)" `
                -TemplateFile $Preflight.Compiled['gallery'] -Parameters $gallery.Parameters -WorkDirectory $Context.WorkDirectory
        }

        if ($fixedGroup) {
            # De vaste bouwgroep bestaat al en de pipeline maakt of verwijdert hem nooit. De namen van de VM's zijn elke run gelijk,
            # dus er mag niets van een eerdere run in staan: een overgebleven VM zou worden bijgewerkt in plaats van nieuw gemaakt.
            $emptied = Clear-AzBuildResourceGroup -Name $fixedGroup -Sleep $Context.Sleep
            if (-not $emptied.Cleared) {
                throw "De vaste bouwgroep $fixedGroup is niet leeg te maken (over: $($emptied.Remaining -join ', ')). De pipeline bouwt niet in een groep met resten."
            }
            if (@($emptied.Unknown).Count -gt 0) {
                $facts.Warnings = @($facts.Warnings) + "In de vaste bouwgroep $fixedGroup staan resources van een onbekend type, die de pipeline laat staan: $($emptied.Unknown -join ', ')."
            }
        }
        else {
            # De groep van de run is van deze run: New-AzRunResourceGroup maakt hem alleen als hij nog niet bestaat en controleert de tags.
            New-AzRunResourceGroup -Parameters $parameters -RunId $Context.RunId
        }

        if ($method -eq 'vm') {
            $facts.Versions = @(Invoke-VmImageBuild -Context $Context -Preflight $Preflight -Parameters $parameters -Facts $facts)
        }
        else {
            $facts.Versions = @(Invoke-AibImageBuild -Context $Context -Preflight $Preflight -Parameters $parameters -Facts $facts -Version $version)
        }
        $facts.Warnings = @($facts.Warnings) + @(Set-ImageVersionMetadata -Config $config -Versions @($facts.Versions) -Now $now -SourceVersion $facts.SourceExactVersion)

        if ((Get-PostBuildSettings -Config $config).Enabled) {
            $hook = Invoke-PostBuildTests -Context ([pscustomobject]@{
                    Config = $config
                    ImageVersion = $version
                    Versions = @($facts.Versions)
                    WorkDirectory = $Context.WorkDirectory
                    RepositoryRoot = $Context.RepositoryRoot
                    RunId = $Context.RunId
                    RunAttempt = $Context.RunAttempt
                    RunResourceGroup = $parameters.RunResourceGroup
                    RunTags = $parameters.RunResourceGroupTags
                    BuildResourceGroup = $fixedGroup
                    TestVmTemplate = $Preflight.Compiled['test-vm']
                    TestVmSink = $testVmSink
                    Sleep = $Context.Sleep
                    Clock = $Context.Clock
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
            # Het resultaat van de tests op elke versie van de run (de tag rise-tests): passed, failed of audit (een auditversie is nooit bruikbaar voor een examen, ook niet als de tests slaagden). Zo kan
            # de RISE-kern de nieuwste geslaagde versie kiezen. excludeFromLatest blijft aan.
            $passedTests = ((Get-OptionalProperty -InputObject $hook -Name 'Passed' -Default $false) -eq $true)
            $verdict = if ($facts.AuditVersion) { 'audit' } elseif ($passedTests) { 'passed' } else { 'failed' }
            $recorded = Set-ImageVersionTestResult -Config $config -Versions @($facts.Versions) -Result $verdict
            $facts.TestResult = "$($script:TestResultTagName)=$verdict op $($recorded.Recorded) versie(s)"
            if (-not $passedTests) {
                # Mislukt het vastleggen van failed, dan is dat een waarschuwing: de tests zijn al mislukt en de versie krijgt de tag passed niet.
                $facts.Warnings = @($facts.Warnings) + @($recorded.Failures)
                # De reden staat in de fout, en dus bovenaan de samenvatting (de rij Fout): een kanarie die niet blokkeert, staat altijd eerst.
                $reason = [string] (Get-OptionalProperty -InputObject $hook -Name 'FailureReason' -Default '')
                throw "De tests na de build zijn niet geslaagd. De versie komt niet op de lijst met goedgekeurde versies.$(if ($reason) { " Reden: $reason" } else { '' })"
            }
            if (@($recorded.Failures).Count -gt 0) {
                # De tests slaagden, maar het resultaat staat niet op de versie: de RISE-kern kan hem dan niet kiezen. Dat is een fout, geen waarschuwing.
                throw "De tests na de build zijn geslaagd, maar het resultaat is niet op elke versie vastgelegd: $(@($recorded.Failures) -join ' ')"
            }
            if ($verdict -eq 'passed') {
                # Een volgende job (het egress-manifest) leest de versie hieruit; alleen na tests die slaagden en nooit voor een auditversie.
                Set-WorkflowOutput -Name 'image_version' -Value $version
            }
        }
    }
    catch {
        $facts.Error = ConvertTo-SafeText -Text $_.Exception.Message
        throw
    }
    finally {
        Set-RunDeadline -Utc $null
        $facts.TestVms = @($testVmSink)
        $facts.Validations = @(Get-AzDeploymentValidation)
        if ($collectActivity) {
            try {
                $names = [System.Collections.Generic.List[string]]::new()
                foreach ($gallery in $config.galleries) { $names.Add($gallery.resourceGroup) }
                if ($networkGroup) { $names.Add($networkGroup) }
                if ($method -eq 'aib') { $names.Add($script:AibIdentityResourceGroup) }
                $names.Add($runGroup)
                if ($null -ne $facts.Staging -and $facts.Staging.GroupName) { $names.Add($facts.Staging.GroupName) }
                $facts.Activity = Get-AzUsedOperation -ResourceGroup @($names) -StartUtc $now -EndUtc (& $Context.Clock)
            }
            catch {
                $facts.Warnings = @($facts.Warnings) + "Het activiteitenlogboek is niet gelezen: $(ConvertTo-SafeText -Text $_.Exception.Message)"
            }
            # De levenscyclus van de versies in de galleries (alleen lezen): welke versies voorbij hun einddatum zijn. Een fout hier maakt een run nooit mislukt of anders.
            try {
                $facts.LifecycleLines = @(Get-ImageVersionLifecycleLine -Config $config -Now $now)
            }
            catch {
                $facts.Warnings = @($facts.Warnings) + "De levenscyclus van de versies is niet gelezen: $(ConvertTo-SafeText -Text $_.Exception.Message)"
            }
        }
        Add-StepSummary -Line (New-BuildSummaryLine -Facts $facts)
    }
}

# De bouwmethode aib: het Image Builder-sjabloon uitrollen, de build starten en erop wachten. Geeft de versies per gallery.
function Invoke-AibImageBuild {
    param(
        [Parameter(Mandatory)] [object] $Context,
        [Parameter(Mandatory)] [object] $Preflight,
        [Parameter(Mandatory)] [object] $Parameters,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Facts,
        [Parameter(Mandatory)] [string] $Version
    )

    $config = $Preflight.Config
    $templateName = $script:TemplateName
    Invoke-ValidatedAzDeployment -ResourceGroup $Parameters.RunResourceGroup -Name "rise-template-$($Context.RunId)" `
        -TemplateFile $Preflight.Compiled['image-template'] -Parameters $Parameters.Template -WorkDirectory $Context.WorkDirectory

    $requested = & $Context.Clock
    [void] (Invoke-AzSafe -Arguments @('image', 'builder', 'run', '--name', $templateName, '--resource-group', $Parameters.RunResourceGroup, '--no-wait', '--output', 'none') `
            -Description 'build starten')
    $Facts.BuildStarted = $true
    $timeout = [int] (Get-OptionalProperty -InputObject $config.buildVm -Name 'buildTimeoutMinutes' -Default $script:DefaultBuildTimeoutMinutes) + $script:BuildWaitMarginMinutes
    # Wachten voorbij het einde van de bouwstap geeft een stap die GitHub afbreekt zonder samenvatting: de wachttijd is hoogstens wat er
    # nog over is, en bij die limiet annuleert de run de build zelf.
    $remaining = Get-RunRemainingMinutes -Clock $Context.Clock
    if ($null -ne $remaining -and $remaining -lt $timeout) {
        $timeout = [math]::Max(1, [int] [math]::Floor($remaining))
    }
    $wait = Wait-ImageBuildRun -ResourceGroup $Parameters.RunResourceGroup -TemplateName $templateName -RequestedUtc $requested `
        -TimeoutMinutes $timeout -Sleep $Context.Sleep -Clock $Context.Clock
    $status = $wait.Value
    $Facts.RunState = Get-SafeName -Value $status.State -MaxLength 40
    $Facts.RunSubState = Get-SafeName -Value $status.SubState -MaxLength 40
    $start = ConvertTo-UtcTime -Text $status.Start
    $end = ConvertTo-UtcTime -Text $status.End
    if ($null -ne $start) {
        $finish = if ($null -ne $end) { $end } else { & $Context.Clock }
        $Facts.DurationMinutes = [math]::Round(($finish - $start).TotalMinutes, 1)
    }
    if ($wait.TimedOut) {
        [void] (Invoke-AzSafe -Arguments @('image', 'builder', 'cancel', '--name', $templateName, '--resource-group', $Parameters.RunResourceGroup) -AllowFailure -Description 'build annuleren na de tijdslimiet')
        throw "De build duurde langer dan $timeout minuten en is geannuleerd."
    }
    Add-AzSafeRoleActionFromText -Text $status.Message
    $Facts.Staging = Get-StagingFact -ResourceGroup $Parameters.RunResourceGroup -TemplateName $templateName
    $Facts.SourceExactVersion = $Facts.Staging.SourceExactVersion
    if ($status.State -ne 'Succeeded') {
        # De melding van Image Builder is vrije tekst. Het log toont alleen de foutcodes, de rolacties en de namen van onze eigen
        # stappen die erin voorkomen; de melding zelf staat in de Azure-portal bij het sjabloon.
        $knownSteps = @($script:ReservedCustomizerNames) + @($Preflight.PostPackSteps | ForEach-Object { [string] $_.name; "file-$($_.name)" })
        throw "De build eindigde met de staat $($Facts.RunState) $($Facts.RunSubState). Melding van Image Builder, alleen de herkenbare delen: $(Get-AzSafeMessageSummary -Text $status.Message -KnownName $knownSteps)"
    }

    $versions = @(Get-ImageBuildResult -ResourceGroup $Parameters.RunResourceGroup -TemplateName $templateName -Config $config -ImageVersion $Version)
    $Facts.Versions = $versions
    $failedOutputs = @($versions | Where-Object { -not $_.Ok })
    if ($failedOutputs.Count -gt 0) {
        throw "Niet elke gallery heeft de versie $Version gekregen: $(@($failedOutputs | ForEach-Object { $_.Gallery }) -join ', ')."
    }
    return $versions
}

function Invoke-ImageCheckAzure {
    param(
        [Parameter(Mandatory)] [System.Collections.Generic.List[object]] $Checks,
        [Parameter(Mandatory)] [hashtable] $Run
    )

    $config = $Run.Config
    $method = Get-BuildMethod -Config $config
    $galleryGroups = @($config.galleries | ForEach-Object { [string] $_.resourceGroup })
    $networkGroup = if ($method -eq 'aib' -and $config.network.mode -eq 'own') { [string] $config.network.resourceGroup } else { '' }
    $identityGroup = $script:AibIdentityResourceGroup
    $runId = $Run.Context.RunId

    [void] (Invoke-CheckStep -Checks $Checks -Name 'Aanmelding en leesrechten op het subscription' -Argument $null -Action {
            param($unused)
            $answer = Invoke-AzSafe -Arguments @('group', 'list', '--query', '[].name', '--output', 'json') -AllowFailure -Quiet -Description 'resource groups lezen'
            if (-not $answer.Success) {
                throw "De identiteit van de workflow kan de resource groups van het subscription niet lezen: $(Get-ShortText -Text $answer.SafeError -MaxLength 400)"
            }
            $count = @(ConvertFrom-AzJson -Raw $answer.Raw | Where-Object { $null -ne $_ }).Count
            [pscustomobject]@{ State = 'gelukt'; Detail = "De aanmelding met OpenID Connect werkt. De identiteit kan $count resource groups lezen." }
        })

    [void] (Invoke-CheckStep -Checks $Checks -Name 'Resource providers staan op Registered' -Argument $method -Action {
            param($m)
            $providers = @(Get-RequiredResourceProvider -Method $m)
            Assert-AzResourceProviderRegistered -Namespace $providers
            [pscustomobject]@{ State = 'gelukt'; Detail = "Alle $($providers.Count) providers die de run nodig heeft staan op Registered." }
        })

    $targets = [System.Collections.Generic.List[object]]::new()
    foreach ($gallery in $config.galleries) {
        $targets.Add([pscustomobject]@{
                Group = [string] $gallery.resourceGroup
                Purpose = 'gallery'
                Name = "Resource group $($gallery.resourceGroup) is van de installatie (gallery $($gallery.name))"
                Fix = 'De eenmalige installatie (deploy/bootstrap) maakt deze groep, met de tags rise-owner=rise en rise-purpose=gallery.'
            })
    }
    if ($networkGroup) {
        $targets.Add([pscustomobject]@{
                Group = $networkGroup
                Purpose = 'image-network'
                Name = "Resource group $networkGroup is van de installatie (bouwnetwerk)"
                Fix = 'De eenmalige installatie (deploy/bootstrap) maakt deze groep, met de tags rise-owner=rise en rise-purpose=image-network.'
            })
    }
    $targets.Add([pscustomobject]@{
            Group = $identityGroup
            Purpose = ''
            Name = $(if ($method -eq 'vm') { "Resource group $identityGroup is van de installatie (hier valideert de controle de bouw-VM)" } else { "Resource group $identityGroup is van de installatie (identiteit van Image Builder)" })
            Fix = 'De eenmalige installatie (deploy/bootstrap) maakt de groep met de identiteit id-rise-aib, met de tag rise-owner=rise.'
        })
    foreach ($target in $targets) {
        [void] (Invoke-CheckStep -Checks $Checks -Name $target.Name -Argument ([pscustomobject]@{ Run = $Run; Target = $target }) -Action {
                param($a)
                $group = Get-CheckResourceGroupState -Name $a.Target.Group -Purpose $a.Target.Purpose
                if (-not $group.Known) {
                    throw "Azure geeft geen antwoord op de vraag of de groep bestaat: $($group.Error)"
                }
                if (-not $group.Exists) {
                    $a.Run.Group[$a.Target.Group] = $false
                    throw "De groep bestaat niet. $($a.Target.Fix) Deze controle maakt niets aan."
                }
                if (@($group.Problems).Count -gt 0) {
                    $a.Run.Group[$a.Target.Group] = $false
                    throw "De groep bestaat, maar is niet zoals de installatie hem maakt: $(@($group.Problems) -join '; '). $($a.Target.Fix) De pipeline schrijft er niets naartoe."
                }
                $a.Run.Group[$a.Target.Group] = $true
                [pscustomobject]@{ State = 'gelukt'; Detail = 'De groep bestaat, de naam begint met rg-rise en de tags kloppen.' }
            })
    }

    $lockGroups = @(@($galleryGroups) + @($networkGroup) | Where-Object { $_ } | Select-Object -Unique)
    $lockArgument = [pscustomobject]@{ Run = $Run; Groups = $lockGroups; GalleryGroups = $galleryGroups; NetworkGroup = $networkGroup }
    $lockStepName = if ($method -eq 'vm') { 'Sloten op de groepen van de galleries gelezen (proef P-12)' } else { 'Sloten op de groepen van de galleries en het bouwnetwerk gelezen (proef P-12)' }
    [void] (Invoke-CheckStep -Checks $Checks -Name $lockStepName -Argument $lockArgument -Action {
            param($a)
            $summaries = [System.Collections.Generic.List[object]]::new()
            $skipped = [System.Collections.Generic.List[string]]::new()
            foreach ($lockGroup in @($a.Groups)) {
                if ($a.Run.Group[$lockGroup] -ne $true) {
                    $skipped.Add($lockGroup)
                    continue
                }
                $summaries.Add((Get-AzLockSummary -ResourceGroup $lockGroup))
            }
            $a.Run.Locks = @($summaries)
            $text = Format-LockCheckDetail -Summary @($summaries) -GalleryGroup @($a.GalleryGroups) -NetworkGroup $a.NetworkGroup
            $unreadable = @($summaries | Where-Object { -not $_.Readable })
            if ($skipped.Count -gt 0 -or $unreadable.Count -gt 0) {
                $missing = if ($skipped.Count -gt 0) { "niet gelezen, want de groep bestaat niet of is niet te controleren: $($skipped -join ', ')" } else { '' }
                return [pscustomobject]@{ State = 'niet beantwoord'; Detail = (@($text, $missing) | Where-Object { $_ }) -join '; ' }
            }
            [pscustomobject]@{ State = 'gelukt'; Detail = $text }
        })

    $validations = [System.Collections.Generic.List[object]]::new()
    $index = 0
    foreach ($gallery in @($Run.Stub.Galleries)) {
        $index++
        $validations.Add([pscustomobject]@{
                Name = "Validatie van gallery $($gallery.Name) in $($gallery.ResourceGroup)"
                Group = $gallery.ResourceGroup
                Template = 'gallery'
                Parameters = $gallery.Parameters
                Deployment = "rise-check-gallery-$index-$runId"
            })
    }
    if ($null -ne $Run.Stub.Network) {
        $validations.Add([pscustomobject]@{
                Name = "Validatie van het bouwnetwerk in $($Run.Stub.Network.ResourceGroup)"
                Group = $Run.Stub.Network.ResourceGroup
                Template = 'build-network'
                Parameters = $Run.Stub.Network.Parameters
                Deployment = "rise-check-aibnet-$runId"
            })
    }
    if ($method -eq 'aib') {
        # Het sjabloon hoort in de resource group van een run, en die maakt deze controle niet. Daarom valideert ze het in de groep van de
        # identiteit, die de installatie al maakte. De naam van die groep begint met rg-rise, net als de groepen van een run.
        $validations.Add([pscustomobject]@{
                Name = "Validatie van het Image Builder-sjabloon in $identityGroup (de groep van een run bestaat nog niet)"
                Group = $identityGroup
                Template = 'image-template'
                Parameters = $Run.Stub.Template
                Deployment = "rise-check-template-$runId"
            })
    }
    foreach ($validation in $validations) {
        [void] (Invoke-CheckStep -Checks $Checks -Name $validation.Name -Argument ([pscustomobject]@{ Run = $Run; Item = $validation }) -Action {
                param($a)
                Invoke-CheckValidation -ResourceGroup $a.Item.Group -GroupExists $a.Run.Group[$a.Item.Group] -Deployment $a.Item.Deployment `
                    -TemplateFile $a.Run.Preflight.Compiled[$a.Item.Template] -Parameters $a.Item.Parameters -WorkDirectory $a.Run.Context.WorkDirectory
            })
    }

    if ($method -eq 'vm') {
        # De bouw-VM hoort in de resource group van een run; die maakt deze controle niet. Daarom valideert ze build-vm.bicep in de groep van de
        # identiteit (alleen valideren, er is niets gemaakt), met de exacte Marketplace-versie en een wachtwoord dat nergens wordt gebruikt.
        $Run.SourceVersion = $null
        [void] (Invoke-CheckStep -Checks $Checks -Name 'Exacte versie van de Marketplace-image gelezen' -Argument $Run -Action {
                param($r)
                $r.SourceVersion = Get-MarketplaceImageVersion -Windows $r.Config.windows -Location ([string] $r.Config.galleries[0].location)
                [pscustomobject]@{ State = 'gelukt'; Detail = "De Marketplace geeft voor $($r.Config.windows.publisher):$($r.Config.windows.offer):$($r.Config.windows.sku) (gevraagd: $($r.Config.windows.version)) de exacte versie $($r.SourceVersion)." }
            })
        [void] (Invoke-CheckStep -Checks $Checks -Name "Validatie van de bouw-VM (build-vm.bicep) in $identityGroup (de groep van een run bestaat nog niet)" -Argument $Run -Action {
                param($r)
                if ([string]::IsNullOrEmpty([string] $r.SourceVersion)) {
                    return [pscustomobject]@{ State = 'niet beantwoord'; Detail = 'Overgeslagen: de exacte versie van de Marketplace-image is niet gelezen (zie hierboven).' }
                }
                $secret = New-TestVmPassword
                Register-AzSafeSecret -Value $secret
                $vmParameters = New-BuildVmParameters -Config $r.Config -Tags ([ordered]@{ 'rise-owner' = 'rise'; workload = 'rise' }) -SourceVersion $r.SourceVersion -AdminPassword $secret
                Invoke-CheckValidation -ResourceGroup $script:AibIdentityResourceGroup -GroupExists $r.Group[$script:AibIdentityResourceGroup] -Deployment "rise-check-buildvm-$($r.Context.RunId)" `
                    -TemplateFile $r.Preflight.Compiled['build-vm'] -Parameters $vmParameters -WorkDirectory $r.Context.WorkDirectory -RemoveParameterFile
            })
    }

    $writeGroups = @(@($galleryGroups) + @($networkGroup) + @($(if ($method -eq 'vm') { $identityGroup } else { '' })) | Where-Object { $_ })
    [void] (Invoke-CheckStep -Checks $Checks -Name 'Mag de identiteit van de workflow in de groepen schrijven? (afgeleid uit de validaties)' `
            -Argument ([pscustomobject]@{ Groups = $writeGroups }) -Action {
            param($a)
            $relevant = @(Get-AzDeploymentValidation | Where-Object { $a.Groups -contains $_.Group })
            Get-WriteAccessAnswer -Validation $relevant -ExpectedGroup @($a.Groups) -RoleAction @(Get-AzSafeRoleAction)
        })
}

# Mode check: alleen lezen en valideren. Er wordt niets gemaakt, er zijn geen kosten en er is niets op te ruimen. Zolang de controle
# draait, weigert Invoke-AzSafe elke az-opdracht die iets zou kunnen maken of wijzigen. Een mislukte controle laat de run falen,
# nadat de samenvatting is geschreven.
# De bouwmethode die de configuratie noemt, ook als de preflight de configuratie niet heeft kunnen lezen (dan geldt de standaard vm).
function Get-ConfiguredBuildMethod {
    param([Parameter(Mandatory)] [object] $Context)

    try {
        $path = Resolve-ImageConfigPath -Path $Context.Config -RepositoryRoot $Context.RepositoryRoot
        return (Get-BuildMethod -Config (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json))
    }
    catch {
        return 'vm'
    }
}
function Invoke-ImageCheck {
    param([Parameter(Mandatory)] [object] $Context)

    $checks = [System.Collections.Generic.List[object]]::new()
    $run = @{
        Context = $Context
        Preflight = $null
        Config = $null
        Stub = $null
        Group = @{}
        Locks = @()
        Blocked = ''
    }
    Clear-AzDeploymentValidation
    Enable-AzSafeCheckOnly
    try {
        $step = Invoke-CheckStep -Checks $checks -Name 'Run: branch, commit en schone werkmap' -Argument $run -Action {
            param($r)
            Assert-ImageBuildContext -Context $r.Context
            [pscustomobject]@{ State = 'gelukt'; Detail = 'De run draait vanaf de hoofdbranch, de uitgecheckte commit is die van de run en de werkmap is schoon.' }
        }
        if ($step.State -ne 'gelukt') {
            $run.Blocked = 'De controle van de run is mislukt, dus er is niets in Azure gelezen of gevalideerd.'
        }

        $step = Invoke-CheckStep -Checks $checks -Name 'Configuratie, pakketten, manifest en Bicep (zonder Azure)' -SkipReason $run.Blocked -Argument $run -Action {
            param($r)
            $r.Preflight = Invoke-ImageBuildPreflight -Context $r.Context
            $r.Config = $r.Preflight.Config
            $r.Stub = New-ImageBuildParameters -Config $r.Config -RunId $r.Context.RunId -RunAttempt $r.Context.RunAttempt -Repository $r.Context.Repository `
                -CommitSha $r.Context.CommitSha -ImageVersion '2000.1.1' -ManifestJson $r.Preflight.Manifest.Json -PayloadScriptSha256 $r.Preflight.PayloadSha `
                -PostPackSteps $r.Preflight.PostPackSteps -VmScripts (Get-OptionalProperty -InputObject $r.Preflight -Name 'VmScripts') `
                -Now (& $r.Context.Clock)
            $networkText = if ((Get-BuildMethod -Config $r.Config) -eq 'aib') { "netwerk $($r.Config.network.mode)" } else { 'bouwmethode vm (eigen netwerk van de bouw-VM)' }
            $testSites = Get-OptionalProperty -InputObject $r.Preflight -Name 'TestSites'
            $siteText = ''
            if ($null -ne $testSites) {
                $siteText = " Sites van het testprofiel: $(@($testSites.Hosts | Where-Object { $_.Outcome -eq 'resolved' }).Count) van $(@($testSites.Sites).Count) oplosbaar op de runner."
            }
            [pscustomobject]@{
                State = 'gelukt'
                Detail = "$(Split-Path -Leaf $r.Context.Config): $(@($r.Config.galleries).Count) gallery's, $networkText, $(@($r.Config.packs).Count) pakket(ten), manifest met $(@($r.Preflight.Manifest.Files).Count) bestanden, $($r.Preflight.Compiled.Count) Bicep-bestanden gecompileerd.$siteText"
            }
        }
        if ($step.State -ne 'gelukt' -and [string]::IsNullOrEmpty($run.Blocked)) {
            $run.Blocked = 'De controles zonder Azure zijn niet geslaagd. Zonder geldige configuratie zijn de namen van de groepen niet bekend.'
        }

        $method = if ($null -ne $run.Config) { Get-BuildMethod -Config $run.Config } else { Get-ConfiguredBuildMethod -Context $Context }
        if ($run.Blocked) {
            foreach ($skippedName in $script:CheckAzureNamesByMethod[$method]) {
                [void] (Invoke-CheckStep -Checks $checks -Name $skippedName -SkipReason $run.Blocked -Action { })
            }
        }
        else {
            Invoke-ImageCheckAzure -Checks $checks -Run $run
        }
    }
    finally {
        Disable-AzSafeCheckOnly
        $configName = if ($Context.Config) { Split-Path -Leaf $Context.Config } else { '' }
        $summaryMethod = if ($null -ne $run.Config) { Get-BuildMethod -Config $run.Config } else { Get-ConfiguredBuildMethod -Context $Context }
        Add-StepSummary -Line (New-CheckSummaryLine -Check @($checks) -Config $configName -Lock @($run.Locks) -RoleAction @(Get-AzSafeRoleAction) -BuildMethod $summaryMethod)
    }

    $verdict = Get-CheckVerdict -Check @($checks)
    if ($verdict.Failed -gt 0) {
        $names = @($checks | Where-Object { $_.State -eq 'mislukt' } | ForEach-Object { $_.Name }) -join '; '
        throw "De controle is mislukt. Mislukte controles ($($verdict.Failed) van $($verdict.Total)): $names."
    }
    Write-SafeLine "De controle is geslaagd. Gelukt: $($verdict.Passed), niet beantwoord: $($verdict.Open) (van $($verdict.Total) controles). Er is niets gemaakt."
}

function Invoke-ImageBuildMain {
    param(
        [Parameter(Mandatory)] [object] $Context,
        [ValidateSet('build', 'check', 'test')] [string] $Mode = 'build',
        [switch] $PreflightOnly
    )

    # De invoer 'version' hoort alleen bij mode test: een exacte naam, nooit latest. Dit staat vooraan, ook in de offline controle van de workflow.
    Assert-ImageBuildInput -Mode $Mode -Version ([string] (Get-OptionalProperty -InputObject $Context -Name 'Version' -Default ''))
    if ($Mode -ne 'build' -and [string] (Get-OptionalProperty -InputObject $Context -Name 'BuildResourceGroup' -Default '') -ne '') {
        throw 'De vaste bouwgroep (-BuildResourceGroup) hoort alleen bij mode build.'
    }
    if ($Mode -eq 'check' -and -not $PreflightOnly) {
        Invoke-ImageCheck -Context $Context
        return
    }
    Assert-ImageBuildContext -Context $Context -SkipRefCheck:$PreflightOnly
    $preflight = Invoke-ImageBuildPreflight -Context $Context
    if ($Mode -eq 'test') {
        Assert-ImageTestConfig -Config $preflight.Config
    }
    if ($PreflightOnly) {
        Write-SafeLine 'De controles zonder Azure zijn geslaagd.'
        return
    }
    if ($Mode -eq 'test') {
        Invoke-ImageTestExisting -Context $Context -Preflight $preflight
        return
    }
    Invoke-ImageBuildAzure -Context $Context -Preflight $preflight
}

if ($MyInvocation.InvocationName -eq '.') {
    return
}

$context = New-ImageBuildContext -Config $Config -Repository $Repository -CommitSha $CommitSha -Ref $Ref -RunId $RunId `
    -RunAttempt $RunAttempt -WorkDirectory $WorkDirectory -Mode $Mode -Version $Version -BuildResourceGroup $BuildResourceGroup
try {
    Invoke-ImageBuildMain -Context $context -Mode $Mode -PreflightOnly:$PreflightOnly
}
finally {
    if ($WorkDirectory -and (Test-Path -LiteralPath $WorkDirectory)) {
        Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }
}
