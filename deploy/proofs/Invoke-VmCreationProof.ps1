<#
.SYNOPSIS
Proof P-15: RISE makes VMs from requirements, in subnets that a person designates,
and routes around a refusal of Azure. Also P-13 (policy) and the quota half of P-14.

.DESCRIPTION
Runs only in the pipeline (workflow proof-vm-creation, environment azure-proof).
It never runs from a workstation.

1. Reads the regions that the installed policy allows and keeps the requested ones.
2. Makes one test network per region: a resource group, a virtual network with one
   subnet and an NSG. The subnets stand for what a person would designate.
3. Collects the Azure data (SKUs, restrictions, quota, prices, and the disk controllers
   and regions of the image) with the read-only collector and plans with rise-plan from
   requirements only: vCPU, memory, no GPU. No size, no region, no zone and no disk
   controller is given: the image decides whether NVMe-only sizes (v6 and newer) fit and,
   for a gallery image, in which regions it has a replica. The planner then takes the
   cheapest that fits. The proof stops before it makes a VM when the image does not say
   that it supports Trusted Launch.
4. Creates the planned VMs (Windows 11, from the planned image and with the planned disk
   controller) with one ARM deployment per VM. A refusal is classified, recorded as a
   restriction in the catalog, and the missing VMs are planned again.
5. P-13: asks for a tagged VM in a region outside the policy list. Azure must refuse.
   It always uses a Marketplace image, so that a gallery image that is not replicated
   to that region cannot hide the policy.
6. Always deletes its resource groups again and checks that they are gone.

All output is public: no IDs, no secrets. The summary goes to the job summary.

.PARAMETER RequiredVms
How many VMs must be ready (1 to 14). The proof never creates more than 20.

.PARAMETER Regions
Comma-separated regions that get a test network. Only regions that the policy allows are used.

.PARAMETER Image
The image of the VMs: a Marketplace URN (publisher:offer:sku:version), for example
MicrosoftWindowsDesktop:windows-11:win11-25h2-ent:latest, or the names of a gallery image
version, gallery:<resource group>/<gallery>/<definition>/<version>, for example
gallery:rg-rise-gallery-primary/rise_exam_primary/rise-win11-exam/2026.12.1. The group must
begin with rg-rise-gallery-. The version of a gallery image can be latest-tested: the newest
version that passed its tests. The proof builds the resource ID itself, with the subscription
of the pipeline, and only reads the gallery. Azure says which disk controllers (SCSI, NVMe)
the image supports and where a gallery version has a replica; nobody chooses that.

.PARAMETER InjectQuotaFailure
Makes the catalog claim more vCPU quota than the subscription has, so that the plan
places more VMs in a region than Azure accepts. It shows how RISE handles a refusal.

.PARAMETER SkipPolicyTest
Leaves out P-13.

.PARAMETER Avd
Adds proof P-16 after the VM rounds: some of the VMs become session hosts of one AVD host pool
(Microsoft Entra join, agent, registration, restart, drain). It needs AvdRegion. It makes the VMs
with a SYSTEM-assigned identity and a computer name that carries the run, gives each region of a
chosen VM outbound access through a NAT gateway, and deletes everything again.

.PARAMETER AvdHosts
How many VMs become session hosts (1 to 6, at most the number of VMs that must be ready).

.PARAMETER AvdRegion
The region of the AVD objects (host pool, application group, workspace). A person designates it:
there is no default. The session hosts can be in any region.

.PARAMETER RiseProfile
With a gallery image of RISE (Image starts with gallery:), gives every VM a RISE profile as user data.
The first start of such an image closes the firewall and applies the lockdown only when the VM carries
a profile; without one it ends with profile-missing and nothing is applied. With AVD and a profile the
proof passes only when the first start succeeded and the firewall blocks outbound by default. Without
this switch a gallery image runs without a lockdown: a measurement of the open image.

.PARAMETER AgentInstall
Who installs the AVD agent on the session hosts. script: the proof, with its own script (any image). image: the script
of a RISE image, C:\RISE\bin\register-host.ps1, in the order of the engine: a Run Command waits for the first start of the
image, the VM restarts, and then a second Run Command registers (only with a gallery image and a profile). auto (the default):
image for a gallery image with a profile, script otherwise.

.PARAMETER CiSigners
With AVD on a RISE image that runs the allow list of App Control in audit mode: also fetch the audit events about the
AVD components from one host and let image/tools/Get-AppControlAuditSigners.ps1 turn them into candidate signers for the
allow list of the image. The result is a part of the summary; a problem here is a note, never a reason to fail.

.PARAMETER CiScope
With CiSigners. platform (the default): only the events about the AVD and Azure components. all: every event 3076, 3077
and 3089 of the log, for whoever writes the rules of the allow list; needs CiExportKey, because the raw events only leave
the runner encrypted (the repository is public).

.PARAMETER CiSoakMinutes
With CiSigners: wait, before the events are fetched, until the host has been registered this many minutes (0 to 30).

.PARAMETER CiExportDirectory
With CiScope all: the folder for the encrypted file with the events and the output of the tool.

.PARAMETER CiExportKey
With CiScope all: an RSA public key (SubjectPublicKeyInfo in base64, at least 3072 bits). Only the holder of the private
key can read the export.

.PARAMETER RestartGate
With AVD: healthy (the default) lets the proof wait before the restart until the AVD service lists the check of the URLs of the
agent as succeeded, or until 150 seconds have passed, at most four minutes. A restart that arrives while that first check runs
cancels it (error 1223, measured), and the service keeps that failed result for more than ten minutes. none restarts at once
after the registration, as the proof did before.

.PARAMETER CleanupOnly
Deletes the groups of this run and the expired groups of earlier proofs, and nothing else. A group
with AVD objects is taken down in order first (token, workspace, application group, host pool).
#>
[CmdletBinding(DefaultParameterSetName = 'Run')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Run')]
    [ValidateRange(1, 14)]
    [int] $RequiredVms,

    [Parameter(Mandatory, ParameterSetName = 'Run')]
    [string] $Regions,

    [Parameter(Mandatory, ParameterSetName = 'Run')]
    [string] $Image,

    [Parameter(ParameterSetName = 'Run')]
    [switch] $InjectQuotaFailure,

    [Parameter(ParameterSetName = 'Run')]
    [switch] $SkipPolicyTest,

    [Parameter(ParameterSetName = 'Run')]
    [switch] $Avd,

    [Parameter(ParameterSetName = 'Run')]
    [ValidateRange(1, 6)]
    [int] $AvdHosts = 3,

    [Parameter(ParameterSetName = 'Run')]
    [string] $AvdRegion = '',

    [Parameter(ParameterSetName = 'Run')]
    [ValidateRange(4, 7)]
    [int] $MinimumSeriesVersion = 4,

    [Parameter(ParameterSetName = 'Run')]
    [switch] $RiseProfile,

    [Parameter(ParameterSetName = 'Run')]
    [ValidateSet('auto', 'image', 'script')]
    [string] $AgentInstall = 'auto',

    [Parameter(ParameterSetName = 'Run')]
    [switch] $CiSigners,

    [Parameter(ParameterSetName = 'Run')]
    [ValidateSet('platform', 'all')]
    [string] $CiScope = 'platform',

    [Parameter(ParameterSetName = 'Run')]
    [ValidateRange(0, 30)]
    [int] $CiSoakMinutes = 0,

    [Parameter(ParameterSetName = 'Run')]
    [string] $CiExportDirectory = '',

    [Parameter(ParameterSetName = 'Run')]
    [ValidatePattern('^$|^[A-Za-z0-9+/]{300,1200}={0,2}$')]
    [string] $CiExportKey = '',

    [Parameter(ParameterSetName = 'Run')]
    [ValidateSet('healthy', 'none')]
    [string] $RestartGate = 'healthy',

    [Parameter(Mandatory, ParameterSetName = 'Cleanup')]
    [switch] $CleanupOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:RepositoryRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))

function Assert-ProofPipeline {
    if ($env:GITHUB_ACTIONS -ne 'true' -or
        $env:GITHUB_EVENT_NAME -ne 'workflow_dispatch' -or
        $env:GITHUB_REF -ne 'refs/heads/main' -or
        [string]::IsNullOrWhiteSpace($env:RUNNER_TEMP)) {
        throw 'Deze proef draait alleen in de pipeline: een handmatige start van de workflow op main.'
    }
    $parsed = [guid]::Empty
    if (-not [guid]::TryParse([string] $env:AZURE_SUBSCRIPTION_ID, [ref] $parsed)) {
        throw 'AZURE_SUBSCRIPTION_ID ontbreekt of is geen GUID.'
    }
    $tag = ('r{0}a{1}' -f $env:GITHUB_RUN_ID, $env:GITHUB_RUN_ATTEMPT).ToLowerInvariant()
    if ($tag -notmatch '^r[0-9]{1,14}a[0-9]{1,3}$') {
        throw 'GITHUB_RUN_ID of GITHUB_RUN_ATTEMPT ontbreekt.'
    }
    return [pscustomobject]@{
        SubscriptionId = $parsed.ToString('D').ToLowerInvariant()
        RunTag = $tag
    }
}

$context = Assert-ProofPipeline
Import-Module (Join-Path $script:RepositoryRoot 'deploy\lib\RiseCommon.psm1') -Force
Import-Module (Join-Path $script:RepositoryRoot 'deploy\lib\RiseProof.psm1') -Force
Import-Module (Join-Path $script:RepositoryRoot 'deploy\lib\RiseAvdProof.psm1') -Force

$subscriptionId = $context.SubscriptionId
$runTag = $context.RunTag
# Everything before the cleanup must end while the first sign-in of the job is still valid (the
# OIDC session lasts about an hour). The cleanup step signs in again.
$startUtc = [datetime]::UtcNow
$deadlineUtc = $startUtc.AddMinutes(50)

function Write-ProofLog {
    param(
        [AllowNull()]
        [string] $Message
    )

    Write-Host (Protect-RiseText -Text $Message)
}

function Write-ProofSummaryFile {
    param(
        [Parameter(Mandatory)]
        [string] $Markdown
    )

    if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_STEP_SUMMARY)) {
        Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $Markdown -Encoding utf8
    }
}

if ($CleanupOnly) {
    $runNames = @(Get-ProofRunGroups -SubscriptionId $subscriptionId -RunTag $runTag)
    $oldNames = @(Get-ProofExpiredGroups `
        -SubscriptionId $subscriptionId `
        -TodayUtc ([datetime]::UtcNow) `
        -ExcludeRunTag $runTag)
    Write-ProofLog "Opruimen: $($runNames.Count) resource group(s) van deze run en $($oldNames.Count) van eerdere proeven met een verstreken delete-after."
    $mine = Remove-ProofGroups -Names $runNames -SubscriptionId $subscriptionId -RunTag $runTag
    $older = Remove-ProofGroups -Names $oldNames -SubscriptionId $subscriptionId
    $notDone = @(
        @($mine.Remaining) + @($mine.Failed) + @($older.Remaining) + @($older.Failed)
    )
    foreach ($name in $notDone) {
        Write-ProofLog "Niet verwijderd: $name"
    }
    foreach ($name in @(@($mine.AvdIncomplete) + @($older.AvdIncomplete))) {
        Write-ProofLog "De AVD-objecten in $name zijn niet allemaal netjes verwijderd; de verwijdering van de groep zelf is wel gevraagd."
    }
    $removed = @($mine.Requested).Count + @($older.Requested).Count -
        @($mine.Remaining).Count - @($older.Remaining).Count
    Write-ProofLog "Verwijderd en gecontroleerd: $removed."
    if ($notDone.Count -gt 0) {
        exit 1
    }
    exit 0
}

# Before anything is made or read in Azure: the names reach the public log.
$requested = @(Get-ProofRegionList -Regions $Regions)
if ($Avd) {
    if ([string]::IsNullOrWhiteSpace($AvdRegion)) {
        throw 'AvdRegion is verplicht bij -Avd: een mens wijst de regio van de AVD-objecten aan, er is geen standaard.'
    }
    if ($AvdHosts -gt $RequiredVms) {
        throw 'AvdHosts mag niet groter zijn dan het aantal VM''s dat klaar moet staan.'
    }
}
$imageReference = Resolve-ProofImage -Image $Image -SubscriptionId $subscriptionId
# A gallery image of RISE closes its firewall at the first start, and only with a profile in the user data of
# the VM. The profile is part of the run, so that the run measures the image as it is meant to run.
$riseProfileId = ''
$userData = ''
if ($RiseProfile -and $Image -like 'gallery:*') {
    $riseProfileId = 'avd-proof'
    $userData = New-ProofRiseProfileUserData -ProfileId $riseProfileId
}
# Who installs the AVD agent: the script of the image needs a RISE image that has run its first start with a profile.
$agentInstallMode = $AgentInstall
if ($AgentInstall -eq 'auto') {
    $agentInstallMode = if ($riseProfileId) { 'image' } else { 'script' }
}
if ($Avd -and $agentInstallMode -eq 'image' -and -not $riseProfileId) {
    throw 'AgentInstall image vraagt een gallery-image van RISE met een profiel (RiseProfile): zonder profiel doet de eerste start van het image niets en weigert register-host.ps1.'
}
if ($CiSigners -and -not $Avd) {
    throw 'CiSigners hoort bij de AVD-fase: zet ook Avd aan.'
}
if (($CiScope -eq 'all' -or $CiSoakMinutes -gt 0) -and -not $CiSigners) {
    throw 'CiScope all en CiSoakMinutes horen bij CiSigners: zet ook CiSigners aan.'
}
if ($CiScope -eq 'all' -and (-not $CiExportKey -or -not $CiExportDirectory)) {
    throw 'CiScope all vraagt CiExportKey en CiExportDirectory: de gebeurtenissen verlaten de runner alleen versleuteld.'
}
# P-13 tests the policy on locations, not the image: it always uses a Marketplace image,
# so that a gallery image that is not replicated to the region cannot hide the policy.
$policyImage = 'MicrosoftWindowsDesktop:windows-11:win11-25h2-ent:latest'

$workRoot = Join-Path $env:RUNNER_TEMP "rise-proof-$runTag"
[void] [System.IO.Directory]::CreateDirectory($workRoot)
$templatePath = Join-Path $PSScriptRoot 'vm.template.json'
$subnetsPath = Join-Path $workRoot 'subnets.json'
$adminSecret = New-ProofPassword
Register-ProofSecretMask -Value $adminSecret
$deleteAfter = [datetime]::UtcNow.ToString(
    'yyyy-MM-dd',
    [System.Globalization.CultureInfo]::InvariantCulture)
$tags = Get-ProofTags -RunTag $runTag -DeleteAfter $deleteAfter
$injectedVCpus = 20
$state = [pscustomobject]@{
    Passed = $false
    RequiredVms = $RequiredVms
    ReadyVms = 0
    Image = $Image -replace '/latest-tested$', "/$(($imageReference -split '/')[-1])"
    RiseProfile = $riseProfileId
    Rounds = @()
    RegionsUsed = @()
    RegionsDropped = @()
    InjectQuota = [bool] $InjectQuotaFailure
    InjectedVCpus = $injectedVCpus
    PolicyTest = 'Niet uitgevoerd.'
    Avd = $null
    Cleanup = 'Niet uitgevoerd.'
    EstimatedCost = [decimal] 0
    Notes = [System.Collections.Generic.List[string]]::new()
}
$groupsToDelete = [System.Collections.Generic.List[string]]::new()
$policyPassed = $SkipPolicyTest.IsPresent
$avdPassed = -not $Avd
$failed = $false

try {
    $planFile = @(Get-ChildItem `
        -LiteralPath (Join-Path $script:RepositoryRoot 'src\Rise.Plan\bin\Release') `
        -Recurse -Filter 'rise-plan.dll' -File) |
        Select-Object -First 1
    if ($null -eq $planFile) {
        throw 'rise-plan is niet gebouwd.'
    }
    $planDll = $planFile.FullName

    Write-ProofLog '== Rechten van de pipeline-identiteit'
    Assert-ProofAccess -SubscriptionId $subscriptionId -Avd:$Avd

    Write-ProofLog '== Opruimen van eerdere proeven met een verstreken delete-after'
    try {
        $expired = @(Get-ProofExpiredGroups `
            -SubscriptionId $subscriptionId `
            -TodayUtc ([datetime]::UtcNow) `
            -ExcludeRunTag $runTag)
        if ($expired.Count -gt 0) {
            [void] (Remove-ProofGroups -Names $expired -SubscriptionId $subscriptionId -TimeoutMinutes 1 -PollSeconds 5)
            $state.Notes.Add("$($expired.Count) resource group(s) van eerdere proeven met een verstreken delete-after zijn verwijderd.")
        }
    }
    catch {
        $state.Notes.Add('De resource groups van eerdere proeven waren niet te lezen; het opruimen daarvan is overgeslagen.')
    }

    Write-ProofLog '== Regio''s uit het beleid'
    $allowed = @(Get-ProofAllowedLocations -SubscriptionId $subscriptionId)
    $used = @($requested | Where-Object { $_ -in $allowed })
    $state.RegionsDropped = @($requested | Where-Object { $_ -notin $allowed })
    Write-ProofLog "Het beleid staat $($allowed.Count) regio's toe; gevraagd: $($requested.Count); bruikbaar: $($used.Count)."
    if ($used.Count -lt 2) {
        throw 'Er zijn minstens twee toegestane regio''s nodig om een verdeling te tonen.'
    }

    Write-ProofLog '== Testnetwerken (een aangewezen subnet per regio)'
    $layout = @(Get-ProofLayout -Regions $used -SubscriptionId $subscriptionId -RunTag $runTag)
    $networks = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $layout) {
        $groupsToDelete.Add($item.ResourceGroup)
        try {
            New-ProofNetwork -Item $item -SubscriptionId $subscriptionId -Tags $tags
            $networks.Add($item)
            Write-ProofLog "Netwerk in $($item.Region) is klaar."
        }
        catch {
            # The message of New-ProofNetwork names the failing step and the
            # class or code of the refusal, never the text of Azure.
            $reason = if ($_.Exception.Message -like 'Netwerkstap *') {
                $_.Exception.Message
            }
            else {
                'reden onbekend'
            }
            $state.Notes.Add("In $($item.Region) kon geen testnetwerk worden gemaakt; die regio doet niet mee. $reason")
            Write-ProofLog "Netwerk in $($item.Region) mislukt. $reason"
        }
    }
    if ($networks.Count -lt 2) {
        throw 'Er zijn minder dan twee testnetwerken gemaakt.'
    }
    $state.RegionsUsed = @($networks | ForEach-Object { $_.Region })
    [System.IO.File]::WriteAllText(
        $subnetsPath,
        (New-ProofSubnetsJson -Layout @($networks)),
        [System.Text.UTF8Encoding]::new($false))

    $collect = {
        param($Round)
        $directory = Join-Path $workRoot "catalog-r$Round"
        Write-ProofLog "== Ronde ${Round}: Azure-gegevens verzamelen (alleen lezen)"
        # A child process, so that every line of the collector and of az goes
        # through the redaction before it reaches the public log.
        $powerShell = (Get-Process -Id $PID).Path
        $previousPreference = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $lines = @(& $powerShell -NoProfile -File (Join-Path $script:RepositoryRoot 'tools\Collect-AzureCatalog.ps1') `
                -SubnetFile $subnetsPath `
                -ImageReference $imageReference `
                -OutputDirectory $directory 2>&1)
            $collectorExit = $LASTEXITCODE
        }
        finally {
            $ErrorActionPreference = $previousPreference
        }
        foreach ($line in $lines) {
            Write-ProofLog ([string] $line)
        }
        if ($collectorExit -ne 0) {
            throw "De verzamelaar stopte met exitcode $collectorExit."
        }
        Assert-ProofImageTrustedLaunch -ImagesPath (Join-Path $directory 'images.json')
        return $directory
    }
    $plan = {
        param($Round, $Need, $CatalogDirectory, $Share)
        Write-ProofLog "== Ronde ${Round}: plannen voor $Need VM's"
        $requirementsPath = Join-Path $workRoot "requirements-r$Round.json"
        [System.IO.File]::WriteAllText(
            $requirementsPath,
            (New-ProofRequirementsJson `
                -RequiredVms $Need `
                -PlanningEnd ([datetime]::UtcNow.AddDays(7)) `
                -MaxRegionShare $Share `
                -MinimumSeriesVersion $MinimumSeriesVersion),
            [System.Text.UTF8Encoding]::new($false))
        $errorPath = Join-Path $workRoot "plan-r$Round.err"
        $output = & dotnet $planDll `
            --requirements $requirementsPath `
            --subnets $subnetsPath `
            --catalog-dir $CatalogDirectory `
            --format json 2> $errorPath
        if ($LASTEXITCODE -ne 0) {
            $detail = Protect-RiseText -Text (Get-Content -LiteralPath $errorPath -Raw)
            throw "rise-plan stopte met exitcode $LASTEXITCODE. $detail"
        }
        return (($output | ForEach-Object { [string] $_ }) -join "`n")
    }
    $runVms = {
        param($Vms)
        Write-ProofLog "== VM's maken: $(@($Vms).Count) aanvragen"
        $results = if ($Avd) {
            Invoke-ProofVmRound `
                -Vms $Vms `
                -SubscriptionId $subscriptionId `
                -TemplatePath $templatePath `
                -Tags $tags `
                -Password $adminSecret `
                -ComputerNameRunTag $runTag `
                -SystemAssignedIdentity `
                -UserData $userData
        }
        else {
            Invoke-ProofVmRound `
                -Vms $Vms `
                -SubscriptionId $subscriptionId `
                -TemplatePath $templatePath `
                -Tags $tags `
                -Password $adminSecret `
                -UserData $userData
        }
        foreach ($result in $results) {
            Write-ProofLog ("{0} | {1} | {2} | {3} | {4} | {5}" -f @(
                $result.Name, $result.Region, $result.Zone, $result.VmSize,
                $result.Status, $result.Class))
        }
        return $results
    }
    $rounds = Invoke-ProofRounds `
        -RequiredVms $RequiredVms `
        -SubscriptionId $subscriptionId `
        -Collect $collect `
        -Plan $plan `
        -RunVms $runVms `
        -InjectQuotaFailure:$InjectQuotaFailure `
        -InjectedVCpus $injectedVCpus `
        -ReservedVms $(if ($SkipPolicyTest) { 0 } else { 1 }) `
        -MaxMinutes $(if ($Avd) { 25 } else { 45 })
    $state.Rounds = @($rounds.Rounds)
    $state.ReadyVms = [int] $rounds.ReadyVms
    foreach ($note in $rounds.Notes) {
        $state.Notes.Add($note)
    }
    if ($rounds.Fatal) {
        $failed = $true
    }

    if (-not $SkipPolicyTest) {
        Write-ProofLog '== P-13: beleid weigert een VM buiten de regiolijst'
        $policy = Invoke-ProofPolicyTest `
            -SubscriptionId $subscriptionId `
            -AllowedLocations $allowed `
            -RunTag $runTag `
            -TemplatePath $templatePath `
            -Tags $tags `
            -Password $adminSecret `
            -Image $policyImage
        foreach ($group in $policy.Groups) {
            $groupsToDelete.Add($group)
        }
        $state.PolicyTest = $policy.Detail
        $policyPassed = $policy.Verdict -eq 'geweigerd'
    }
    else {
        $state.PolicyTest = 'Overgeslagen op verzoek.'
    }

    if ($Avd) {
        Write-ProofLog '== P-16: AVD-omgeving op de VM''s'
        $readyVms = @(
            @($state.Rounds) |
                ForEach-Object { @($_.Results) } |
                Where-Object { $_.Status -eq 'geslaagd' }
        )
        $avdOutcome = Invoke-ProofAvd `
            -ReadyVms $readyVms `
            -Networks @($networks) `
            -SubscriptionId $subscriptionId `
            -RunTag $runTag `
            -AvdRegion $AvdRegion `
            -AllowedLocations $allowed `
            -HostCount $AvdHosts `
            -Tags $tags `
            -ProofDirectory $PSScriptRoot `
            -DeadlineUtc $deadlineUtc `
            -GroupsToDelete $groupsToDelete `
            -RiseProfileId $riseProfileId `
            -AgentInstall $agentInstallMode `
            -RestartGate $RestartGate `
            -CollectCiSigners:$CiSigners `
            -CiScope $CiScope `
            -CiSoakMinutes $CiSoakMinutes `
            -CiExportDirectory $CiExportDirectory `
            -CiExportKey $CiExportKey `
            -CiMaxChunks $(if ($CiScope -eq 'all') { 80 } else { 40 })
        $state.Avd = $avdOutcome
        $avdPassed = [bool] $avdOutcome.Passed
        Write-ProofLog $avdOutcome.Verdict
    }
}
catch {
    $failed = $true
    $state.Notes.Add('Fout: ' + (Protect-RiseText -Text $_.Exception.Message))
    Write-ProofLog ('Fout: ' + $_.Exception.Message)
}
finally {
    try {
        Write-ProofLog '== Opruimen'
        $everything = @(
            @(
                @($groupsToDelete) +
                @(Get-ProofRunGroups -SubscriptionId $subscriptionId -RunTag $runTag)
            ) | Sort-Object -Unique
        )
        $cleanup = Remove-ProofGroups -Names $everything -SubscriptionId $subscriptionId -RunTag $runTag
        if (@($cleanup.AvdIncomplete).Count -gt 0) {
            $state.Notes.Add('De AVD-objecten zijn niet allemaal netjes verwijderd; de verwijdering van de groep zelf is wel gevraagd.')
        }
        if (@($cleanup.Remaining).Count -eq 0 -and @($cleanup.Failed).Count -eq 0) {
            $state.Cleanup = "Alle $(@($cleanup.Requested).Count) resource groups van de proef zijn verwijderd en daarna gecontroleerd."
        }
        else {
            $failed = $true
            $state.Cleanup = 'NIET alles is verwijderd of gecontroleerd: ' +
                (@(@($cleanup.Remaining) + @($cleanup.Failed)) -join ', ') +
                ". De tag delete-after staat op $deleteAfter; de volgende run ruimt ze op."
        }
    }
    catch {
        $failed = $true
        $state.Cleanup = 'Het opruimen is mislukt: ' + (Protect-RiseText -Text $_.Exception.Message)
    }
    try {
        # An upper bound: the VMs count until the cleanup was finished.
        $state.EstimatedCost = Get-ProofCostEstimate -Rounds @($state.Rounds) -EndUtc ([datetime]::UtcNow)
        if ($null -ne $state.Avd -and $null -ne $state.Avd.EgressStartedUtc) {
            $egressHours = ([datetime]::UtcNow - $state.Avd.EgressStartedUtc).TotalHours
            $state.EstimatedCost += Get-ProofAvdEgressCost `
                -RegionCount @($state.Avd.EgressRegions).Count `
                -Hours $egressHours
        }
    }
    catch {
        $state.Notes.Add('De kostenraming kon niet worden gemaakt.')
    }
    $state.Passed = (-not $failed) -and
        $state.ReadyVms -ge $RequiredVms -and
        $policyPassed -and
        $avdPassed
    try {
        $markdown = Protect-RiseText -Text (Format-ProofSummary -State $state)
        Write-ProofSummaryFile -Markdown $markdown
        Write-ProofLog ($markdown -replace '\|', ' ')
    }
    catch {
        Write-ProofLog 'De samenvatting kon niet worden gemaakt.'
    }
    Remove-RiseJsonArgumentFiles
}

if ($state.Passed) {
    exit 0
}
exit 1
