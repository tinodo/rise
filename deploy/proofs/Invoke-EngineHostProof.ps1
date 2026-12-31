#Requires -Version 7.0
<#
.SYNOPSIS
Runs the live engine of RISE (rise-engine) against real Azure for a small number of places, and removes everything afterwards.

.DESCRIPTION
The proof makes one test network with outbound access per region, reads the Azure data that the plan needs, writes the
configuration of rise-engine and runs it. rise-engine plans, makes the AVD objects and the VMs, joins them, registers them as
session hosts and keeps going until every place has a ready VM or the deadline passes. The output of the engine holds text of
Azure: the public log only shows the lines that RISE wrote itself, and of each problem only its codes. The delete-after tag is
the next day, so that no other proof removes these groups while this one runs. Runs only in the pipeline: a manual start of
the workflow on main.

.PARAMETER Places
The number of places (students) that must have a ready VM.

.PARAMETER Reserve
The number of extra VMs that the plan keeps as a reserve: exactly this many, when the capacity allows it.

.PARAMETER MaxVms
The hard ceiling of VMs that the engine may have at a time, with the reserve and the replacements. A VM counts until its
delete is confirmed.

.PARAMETER Regions
The regions the plan may use, separated by commas. Each gets its own test network.

.PARAMETER Image
The gallery image of RISE as gallery:<resource group>/<gallery>/<definition>/<version>: the engine needs its scripts.
The version can be latest-tested: the newest version that passed its tests.

.PARAMETER AvdRegion
The region of the AVD objects (host pool, application group and workspace). A person chooses it.

.PARAMETER DeadlineMinutes
The longest the engine may work. The script lowers it when the job or the sign-in would end earlier.

.PARAMETER RolloutAttemptFactor
The most VM requests the engine makes per place over the whole rollout (rolloutAttemptFactor of rise-engine). The proof
refuses a combination that could ask for more than 20 VMs in total.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateRange(1, 14)]
    [int] $Places,

    [ValidateRange(0, 10)]
    [int] $Reserve = 1,

    [Parameter(Mandatory)]
    [ValidateRange(1, 20)]
    [int] $MaxVms,

    [Parameter(Mandatory)]
    [string] $Regions,

    [Parameter(Mandatory)]
    [string] $Image,

    [Parameter(Mandatory)]
    [string] $AvdRegion,

    [ValidateRange(10, 40)]
    [int] $DeadlineMinutes = 35,

    [ValidateRange(1, 5)]
    [decimal] $RolloutAttemptFactor = 1.25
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
    $subscription = [guid]::Empty
    if (-not [guid]::TryParse([string] $env:AZURE_SUBSCRIPTION_ID, [ref] $subscription)) {
        throw 'AZURE_SUBSCRIPTION_ID ontbreekt of is geen GUID.'
    }
    $tenant = [guid]::Empty
    if (-not [guid]::TryParse([string] $env:AZURE_TENANT_ID, [ref] $tenant)) {
        throw 'AZURE_TENANT_ID ontbreekt of is geen GUID.'
    }
    $tag = ('r{0}a{1}' -f $env:GITHUB_RUN_ID, $env:GITHUB_RUN_ATTEMPT).ToLowerInvariant()
    if ($tag -notmatch '^r[0-9]{1,14}a[0-9]{1,3}$') {
        throw 'GITHUB_RUN_ID of GITHUB_RUN_ATTEMPT ontbreekt.'
    }
    return [pscustomobject]@{
        SubscriptionId = $subscription.ToString('D').ToLowerInvariant()
        TenantId = $tenant.ToString('D').ToLowerInvariant()
        RunTag = $tag
    }
}

$context = Assert-ProofPipeline
Import-Module (Join-Path $script:RepositoryRoot 'deploy\lib\RiseCommon.psm1') -Force
Import-Module (Join-Path $script:RepositoryRoot 'deploy\lib\RiseProof.psm1') -Force
Import-Module (Join-Path $script:RepositoryRoot 'deploy\lib\RiseAvdProof.psm1') -Force
Import-Module (Join-Path $script:RepositoryRoot 'deploy\lib\RiseEngineProof.psm1') -Force

$subscriptionId = $context.SubscriptionId
$runTag = $context.RunTag
$startUtc = [datetime]::UtcNow
# Everything before the cleanup must end while the sign-in of the job is still valid; the cleanup step signs in again.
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

# Before anything is made or read in Azure: the names reach the public log.
if ($Places + $Reserve -gt $MaxVms) {
    throw 'Places en Reserve samen mogen niet groter zijn dan MaxVms.'
}
# MaxVms counts VMs that exist at a time; over the whole rollout the engine asks at most this many.
if ([math]::Ceiling(($Places + $Reserve) * $RolloutAttemptFactor) -gt 20) {
    throw 'Deze proef zou meer dan 20 VM-aanvragen kunnen doen: kies minder plaatsen of een lagere factor.'
}
$requested = @(Get-ProofRegionList -Regions $Regions -Minimum 1)
if ((Test-ProofImageInput -Image $Image) -ne 'gallery') {
    throw 'De motor vraagt een gallery-image van RISE: de scripts in de VM komen uit dat image.'
}
$engine = @(Get-ChildItem `
    -LiteralPath (Join-Path $script:RepositoryRoot 'src\Rise.EngineHost\bin\Release') `
    -Recurse -Filter 'rise-engine.dll' -File -ErrorAction SilentlyContinue) |
    Select-Object -First 1
if ($null -eq $engine) {
    throw 'rise-engine is niet gebouwd.'
}

$workRoot = Join-Path $env:RUNNER_TEMP "rise-proof-$runTag"
[void] [System.IO.Directory]::CreateDirectory($workRoot)
$utf8 = [System.Text.UTF8Encoding]::new($false)
$subnetsPath = Join-Path $workRoot 'subnets.json'
$catalogPath = Join-Path $workRoot 'catalog'
$configPath = Join-Path $workRoot 'config.json'
$eventsPath = Join-Path $workRoot 'events.jsonl'
$reportPath = Join-Path $workRoot 'report.json'

# The engine gets one ARM token of the start of the run: the sign-in of the pipeline cannot give new ones later.
$token = Get-RiseArmAccessToken -SubscriptionId $subscriptionId
Register-ProofSecretMask -Value $token.AccessToken
$tokenExpiryUtc = Get-ProofTokenExpiry -AccessToken $token.AccessToken

$imageReference = Resolve-ProofImage -Image $Image -SubscriptionId $subscriptionId
Write-ProofLog "== Image: versie $(($imageReference -split '/')[-1])"
$deleteAfter = [datetime]::UtcNow.AddDays(1).ToString(
    'yyyy-MM-dd',
    [System.Globalization.CultureInfo]::InvariantCulture)
$tags = Get-ProofTags -RunTag $runTag -DeleteAfter $deleteAfter
$groupsToDelete = [System.Collections.Generic.List[string]]::new()
$failed = $false
$hostExit = -1

try {
    Write-ProofLog '== Rechten van de pipeline-identiteit'
    Assert-ProofAccess -SubscriptionId $subscriptionId -Avd

    Write-ProofLog '== Opruimen van eerdere proeven met een verstreken delete-after'
    try {
        $expired = @(Get-ProofExpiredGroups `
            -SubscriptionId $subscriptionId `
            -TodayUtc ([datetime]::UtcNow) `
            -ExcludeRunTag $runTag)
        if ($expired.Count -gt 0) {
            [void] (Remove-ProofGroups -Names $expired -SubscriptionId $subscriptionId -TimeoutMinutes 1 -PollSeconds 5)
            Write-ProofLog "$($expired.Count) resource group(s) van eerdere proeven: verwijdering gevraagd."
        }
    }
    catch {
        Write-ProofLog 'De resource groups van eerdere proeven waren niet te lezen; het opruimen daarvan is overgeslagen.'
    }

    Write-ProofLog '== Regio''s uit het beleid'
    $allowed = @(Get-ProofAllowedLocations -SubscriptionId $subscriptionId)
    $used = @($requested | Where-Object { $_ -in $allowed })
    Write-ProofLog "Het beleid staat $($allowed.Count) regio's toe; gevraagd: $($requested.Count); bruikbaar: $($used.Count)."
    if ($used.Count -lt 1) {
        throw 'Geen van de gevraagde regio''s is toegestaan door het beleid.'
    }
    $avdLocation = Assert-ProofAvdRegion `
        -Region $AvdRegion `
        -ProviderLocations @(Get-ProofAvdProviderLocations -SubscriptionId $subscriptionId) `
        -AllowedLocations $allowed

    Write-ProofLog '== Testnetwerken (een aangewezen subnet per regio)'
    $networks = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @(Get-ProofLayout -Regions $used -SubscriptionId $subscriptionId -RunTag $runTag)) {
        $groupsToDelete.Add($item.ResourceGroup)
        try {
            New-ProofNetwork -Item $item -SubscriptionId $subscriptionId -Tags $tags
            $networks.Add($item)
            Write-ProofLog "Netwerk in $($item.Region) is klaar."
        }
        catch {
            $reason = if ($_.Exception.Message -like 'Netwerkstap *') { $_.Exception.Message } else { 'reden onbekend' }
            Write-ProofLog "Netwerk in $($item.Region) mislukt. $reason"
        }
    }
    if ($networks.Count -lt 1) {
        throw 'Er is geen testnetwerk gemaakt.'
    }
    [System.IO.File]::WriteAllText($subnetsPath, (New-ProofSubnetsJson -Layout @($networks)), $utf8)

    Write-ProofLog '== Azure-gegevens verzamelen (alleen lezen)'
    # A child process, so that every line of the collector and of az goes through the redaction.
    $powerShell = (Get-Process -Id $PID).Path
    $previousPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $lines = @(& $powerShell -NoProfile -File (Join-Path $script:RepositoryRoot 'tools\Collect-AzureCatalog.ps1') `
            -SubnetFile $subnetsPath `
            -ImageReference $imageReference `
            -OutputDirectory $catalogPath 2>&1)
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
    Assert-ProofImageTrustedLaunch -ImagesPath (Join-Path $catalogPath 'images.json')

    $regionShare = if ($networks.Count -lt 2) { 1 } else { 0.6 }
    [System.IO.File]::WriteAllText(
        (Join-Path $workRoot 'requirements.json'),
        (New-ProofRequirementsJson `
            -RequiredVms $Places `
            -PlanningEnd ([datetime]::UtcNow.AddDays(7)) `
            -MaxRegionShare $regionShare `
            -FixedExtraVms $Reserve),
        $utf8)
    [System.IO.File]::WriteAllBytes(
        (Join-Path $workRoot 'profile.json'),
        [System.Convert]::FromBase64String((New-ProofRiseProfileUserData -ProfileId 'avd-proof')))

    Write-ProofLog '== Resource group voor AVD en uitgaand verkeer per regio'
    $avdNames = New-ProofAvdNames -RunTag $runTag
    $exists = Invoke-RiseAz `
        -Arguments @('group', 'exists', '--name', $avdNames.ResourceGroup, '--output', 'tsv') `
        -SubscriptionId $subscriptionId `
        -AllowFailure
    if (-not $exists.Success -or $exists.Output.Trim() -ne 'false') {
        throw 'De resource group voor de AVD-objecten bestaat al of de controle erop mislukte.'
    }
    $groupsToDelete.Add($avdNames.ResourceGroup)
    $createGroup = Invoke-RiseAz `
        -Arguments (@('group', 'create', '--name', $avdNames.ResourceGroup, '--location', $avdLocation, '--tags') +
            (ConvertTo-ProofTagArguments -Tags $tags) + @('--output', 'none')) `
        -SubscriptionId $subscriptionId `
        -AllowFailure `
        -TimeoutSeconds 300
    if (-not $createGroup.Success) {
        throw "De resource group voor de AVD-objecten kon niet worden gemaakt: $(Get-ProofFailureReason -Text $createGroup.FailureText)."
    }
    $deployments = [System.Collections.Generic.List[object]]::new()
    foreach ($network in $networks) {
        $name = "egress-$($network.Region)"
        Submit-ProofAvdDeployment `
            -ResourceGroup $network.ResourceGroup `
            -Name $name `
            -TemplatePath (Join-Path $PSScriptRoot 'egress.template.json') `
            -Values ([ordered]@{
                location = $network.Region
                virtualNetworkName = $network.VirtualNetwork
                subnetName = $network.Subnet
                subnetPrefix = $network.SubnetPrefix
                networkSecurityGroupName = $network.Nsg
                publicIpName = "pip-riseproof-$($network.Region)"
                natGatewayName = "nat-riseproof-$($network.Region)"
                tags = $tags
            }) `
            -SubscriptionId $subscriptionId
        $deployments.Add([pscustomobject]@{ Group = $network.ResourceGroup; Name = $name })
    }
    $failures = @(Wait-ProofAvdDeployments `
        -Items @($deployments) `
        -SubscriptionId $subscriptionId `
        -TimeoutMinutes 12 `
        -DeadlineUtc $deadlineUtc)
    if ($failures.Count -gt 0) {
        throw "Het uitgaande verkeer is niet gemaakt: $($failures -join '; ')."
    }

    # The engine stops before the job or the sign-in ends, so that the cleanup still has time.
    $engineEndUtc = $startUtc.AddMinutes(52)
    if ($tokenExpiryUtc.AddMinutes(-5) -lt $engineEndUtc) {
        $engineEndUtc = $tokenExpiryUtc.AddMinutes(-5)
    }
    $minutes = [int] [math]::Min(
        $DeadlineMinutes,
        [math]::Floor(($engineEndUtc - [datetime]::UtcNow).TotalMinutes) - 3)
    if ($minutes -lt 10) {
        throw 'Er is te weinig tijd over voor de motor: de voorbereiding duurde te lang.'
    }
    [System.IO.File]::WriteAllText(
        $configPath,
        (New-ProofEngineConfigJson `
            -ExamId $runTag `
            -TenantId $context.TenantId `
            -DeleteAfter $deleteAfter `
            -MaxVms $MaxVms `
            -DeadlineMinutes $minutes `
            -RolloutAttemptFactor $RolloutAttemptFactor `
            -AvdNames $avdNames `
            -AvdRegion $avdLocation),
        $utf8)

    Write-ProofLog "== De motor: $Places plaatsen, reserve $Reserve, hooguit $MaxVms VM's tegelijk, hooguit $minutes minuten"
    $engineStartUtc = [datetime]::UtcNow
    $hidden = 0
    $previousPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $env:RISE_ARM_ACCESS_TOKEN = $token.AccessToken
        & dotnet $engine.FullName --config $configPath --events $eventsPath --report $reportPath 2>&1 |
            ForEach-Object {
                $line = ConvertTo-ProofHostLogLine -Line ([string] $_)
                if ($null -eq $line) {
                    $hidden++
                }
                else {
                    Write-ProofLog $line
                }
            }
        $hostExit = $LASTEXITCODE
    }
    finally {
        $env:RISE_ARM_ACCESS_TOKEN = $null
        $ErrorActionPreference = $previousPreference
    }
    Write-ProofLog "De motor stopte met exitcode $hostExit. Regels die niet in dit log staan: $hidden."

    Write-ProofLog '== Beslissingen van de motor'
    foreach ($line in @(Get-ProofEventTimeline -Path $eventsPath -StartUtc $engineStartUtc)) {
        Write-ProofLog $line
    }
    $report = $null
    if (Test-Path -LiteralPath $reportPath -PathType Leaf) {
        $report = Get-Content -LiteralPath $reportPath -Raw | ConvertFrom-Json
    }
    $summary = Protect-RiseText -Text (Format-ProofEngineSummary -Report $report -ExitCode $hostExit -Reserve $Reserve)
    Write-ProofSummaryFile -Markdown $summary
    Write-ProofLog ($summary -replace '\|', ' ')

    # An administrator removes the devices in Entra; the names of the VMs of this run start with these.
    $prefixes = @(
        foreach ($network in $networks) {
            $vms = Invoke-RiseAzJson `
                -Arguments @('vm', 'list', '--resource-group', $network.ResourceGroup, '--output', 'json') `
                -SubscriptionId $subscriptionId `
                -AllowFailure
            if (-not $vms.Success) {
                continue
            }
            foreach ($vm in @($vms.Data)) {
                $computer = [string] (Get-ProofValue `
                    -InputObject (Get-ProofValue -InputObject $vm -Name 'osProfile') `
                    -Name 'computerName')
                if ($computer.Length -ge 11) {
                    $computer.Substring(0, 11)
                }
            }
        }
    ) | Sort-Object -Unique
    if (@($prefixes).Count -gt 0) {
        Write-ProofLog "Entra-apparaten die blijven: de namen beginnen met $(@($prefixes) -join ', ')."
    }
}
catch {
    $failed = $true
    Write-ProofLog "Fout: $($_.Exception.Message)"
    Write-ProofSummaryFile -Markdown (Protect-RiseText -Text "## Motor op echte Azure`n`nFout: $($_.Exception.Message)")
}
finally {
    Write-ProofLog '== Opruimen'
    try {
        $everything = @(
            @(@($groupsToDelete) + @(Get-ProofRunGroups -SubscriptionId $subscriptionId -RunTag $runTag)) |
                Sort-Object -Unique
        )
        $cleanup = Remove-ProofGroups -Names $everything -SubscriptionId $subscriptionId -RunTag $runTag
        if (@($cleanup.AvdIncomplete).Count -gt 0) {
            Write-ProofLog 'De AVD-objecten zijn niet allemaal netjes verwijderd; de verwijdering van de groep zelf is wel gevraagd.'
        }
        $notDone = @(@($cleanup.Remaining) + @($cleanup.Failed))
        if ($notDone.Count -eq 0) {
            Write-ProofLog "Alle $(@($cleanup.Requested).Count) resource groups van de proef zijn verwijderd en daarna gecontroleerd."
        }
        else {
            $failed = $true
            Write-ProofLog "NIET alles is verwijderd of gecontroleerd: $($notDone -join ', ')."
        }
    }
    catch {
        $failed = $true
        Write-ProofLog "Het opruimen is mislukt: $($_.Exception.Message)"
    }
    Remove-RiseJsonArgumentFiles
}

if ($hostExit -eq 0 -and -not $failed) {
    exit 0
}
exit 1
