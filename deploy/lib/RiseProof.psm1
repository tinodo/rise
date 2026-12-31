Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'RiseCommon.psm1')

# Pure helpers of the VM-creation proof. The first half never calls Azure: the
# proof script feeds it data and acts on what it returns. The second half
# calls Azure only through Invoke-RiseAz, so tests can run it with a fake az.

$script:ProofFailureRules = @(
    [pscustomobject]@{
        Class = 'policy'
        Pattern = 'RequestDisallowedByPolicy|DisallowedByPolicy|PolicyDenied'
    },
    [pscustomobject]@{
        Class = 'authorization'
        Pattern = 'AuthorizationFailed|does not have authorization'
    },
    [pscustomobject]@{
        Class = 'marketplace'
        Pattern = 'MarketplacePurchaseEligibilityFailed|Marketplace Terms|legal terms'
    },
    [pscustomobject]@{
        Class = 'zone'
        Pattern = 'AvailabilityZoneNotAvailable|OverconstrainedZonalAllocationRequest|ZonalAllocationFailed'
    },
    [pscustomobject]@{
        Class = 'sku-region'
        Pattern = 'VMSkuNotAvailableInRegion|SkuNotAvailableInRegion|NotAvailableForSubscription|RegionDoesNotAllowProvisioning'
    },
    [pscustomobject]@{
        Class = 'sku'
        Pattern = 'SkuNotAvailable|VMSizeNotAvailable|SkuRestriction|currently not available in location'
    },
    [pscustomobject]@{
        Class = 'capacity'
        Pattern = 'OverconstrainedAllocationRequest|AllocationFailed|condition is too restrictive'
    },
    [pscustomobject]@{
        Class = 'quota'
        Pattern = 'Total Regional Cores|QuotaExceeded|ResourceQuotaExceeded|CoresQuota|exceeding approved'
    },
    [pscustomobject]@{
        Class = 'throttled'
        Pattern = 'TooManyRequests|SubscriptionRequestsThrottled|\b429\b'
    },
    [pscustomobject]@{
        Class = 'transient'
        Pattern = 'InternalServerError|ServiceUnavailable|GatewayTimeout|OperationTimedOut|\b50[0-4]\b'
    }
)

function Get-ProofValue {
    param(
        [AllowNull()]
        [object] $InputObject,

        [Parameter(Mandatory)]
        [string] $Name,

        [AllowNull()]
        [object] $Default = $null
    )

    if ($null -eq $InputObject) {
        return $Default
    }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) {
            return $InputObject[$Name]
        }
        return $Default
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) {
        return $Default
    }
    return $property.Value
}

function Get-ProofRegionList {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Regions,

        [ValidateRange(1, 16)]
        [int] $Minimum = 2
    )

    # The names reach the public log and the summary, so only the shape of a
    # region name passes, and the message never repeats the input.
    $names = @(
        $Regions -split ',' |
            ForEach-Object { $_.Trim().ToLowerInvariant() } |
            Where-Object { $_ } |
            Sort-Object -Unique
    )
    if ($names.Count -lt $Minimum -or $names.Count -gt 16) {
        throw "Regions moet $Minimum tot 16 verschillende regionamen noemen, gescheiden door komma's."
    }
    foreach ($name in $names) {
        if ($name -notmatch '^[a-z]{4,30}[0-9]{0,2}$') {
            throw 'Een regionaam bestaat uit kleine letters, met hooguit twee cijfers aan het eind.'
        }
    }
    return $names
}

function Get-ProofImageRegions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ConfigDirectory
    )

    # The regions the image session works in: every location and every target
    # region in its configurations. The quota counts per region, so a proof
    # that stays out of these regions can run next to an image run. A
    # configuration that cannot be read fails the check: a region that is
    # missed here could be starved by a proof.
    if (-not (Test-Path -LiteralPath $ConfigDirectory -PathType Container)) {
        throw 'De map met de image-configuraties ontbreekt; de regio''s van het image zijn niet vast te stellen.'
    }
    $found = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
    $add = {
        param($Value)
        $name = ([string] $Value).Trim().ToLowerInvariant()
        if ($name -match '^[a-z]{4,30}[0-9]{0,2}$') {
            [void] $found.Add($name)
        }
    }
    $walk = $null
    $walk = {
        param($Node)
        if ($null -eq $Node -or $Node -is [string]) {
            return
        }
        if ($Node -is [System.Collections.IEnumerable] -and $Node -isnot [System.Collections.IDictionary]) {
            foreach ($item in $Node) {
                & $walk $item
            }
            return
        }
        if ($Node -isnot [pscustomobject]) {
            return
        }
        foreach ($property in $Node.PSObject.Properties) {
            if ($property.Name -ieq 'location' -and $property.Value -is [string]) {
                & $add $property.Value
            }
            elseif ($property.Name -ieq 'targetRegions') {
                foreach ($target in @($property.Value)) {
                    $targetName = Get-ProofValue -InputObject $target -Name 'name'
                    if ($targetName -is [string]) {
                        & $add $targetName
                    }
                }
            }
            else {
                & $walk $property.Value
            }
        }
    }
    foreach ($file in @(Get-ChildItem -LiteralPath $ConfigDirectory -Filter '*.json' -File -Recurse)) {
        try {
            $document = [System.IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json -Depth 50
        }
        catch {
            throw "De image-configuratie $($file.Name) is geen geldige JSON; de regio's van het image zijn niet vast te stellen."
        }
        & $walk $document
    }
    if ($found.Count -eq 0) {
        throw 'In de image-configuraties staat geen regio; de regio''s van het image zijn niet vast te stellen.'
    }
    return @($found)
}

function Assert-ProofRegionPartition {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]] $Regions,

        [Parameter(Mandatory)]
        [string[]] $ImageRegions,

        [switch] $IncludeImageRegions
    )

    # Returns the regions that both lists name. A proof may use them only when a
    # person asks for it with IncludeImageRegions; the workflow then waits in the
    # queue of the image runs, so that nobody takes the quota of the other.
    $overlap = @($Regions | Where-Object { $_ -in $ImageRegions } | Sort-Object -Unique)
    if ($overlap.Count -gt 0 -and -not $IncludeImageRegions) {
        throw ("De regio's {0} zijn van de image-sessie (ze staan in image/config). " +
            'Laat ze weg, of zet include_image_regions aan: dan wacht de run in dezelfde wachtrij als de image-runs.') -f ($overlap -join ', ')
    }
    return $overlap
}

function Get-ProofLayout {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]] $Regions,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [Parameter(Mandatory)]
        [ValidatePattern('^[a-z0-9]{1,24}$')]
        [string] $RunTag,

        [ValidatePattern('^\d{1,3}\.\d{1,3}$')]
        [string] $AddressBase = '10.200'
    )

    $names = @(
        $Regions |
            ForEach-Object { ([string] $_).Trim().ToLowerInvariant() } |
            Where-Object { $_ } |
            Sort-Object -Unique
    )
    foreach ($name in $names) {
        if ($name -notmatch '^[a-z0-9]{3,30}$') {
            throw 'Een regionaam bestaat uit 3 tot 30 kleine letters of cijfers.'
        }
    }
    if ($names.Count -lt 1 -or $names.Count -gt 16) {
        throw 'Het aantal regio''s moet tussen 1 en 16 liggen.'
    }

    $subscription = $SubscriptionId.Trim().ToLowerInvariant()
    for ($index = 0; $index -lt $names.Count; $index++) {
        $region = $names[$index]
        $group = "rg-riseproof-$RunTag-$region"
        $network = "vnet-riseproof-$region"
        [pscustomobject]@{
            Region = $region
            ResourceGroup = $group
            VirtualNetwork = $network
            Subnet = 'snet-vms'
            Nsg = "nsg-riseproof-$region"
            AddressSpace = "$AddressBase.$index.0/24"
            SubnetPrefix = "$AddressBase.$index.0/27"
            SubnetId = (
                "/subscriptions/$subscription/resourceGroups/$group" +
                "/providers/Microsoft.Network/virtualNetworks/$network" +
                '/subnets/snet-vms'
            )
        }
    }
}

function New-ProofSubnetsJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object[]] $Layout
    )

    # The designation a person would write: the subnets and the limits of the
    # network. Every test subnet is "notProven": this proof is its first start.
    $items = @(
        foreach ($item in $Layout) {
            [ordered]@{
                resourceId = $item.SubnetId
                egressPath = "proof-$($item.Region)"
                envelope = [ordered]@{
                    maxConcurrentVms = 20
                    maxNewVmsPerMinute = 20
                    maxRegistrationsPerMinute = 20
                }
                proof = 'notProven'
            }
        }
    )
    return ConvertTo-Json -InputObject $items -Depth 6
}

function New-ProofRequirementsJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateRange(1, 20)]
        [int] $RequiredVms,

        [Parameter(Mandatory)]
        [datetime] $PlanningEnd,

        [ValidateRange(0.1, 1)]
        [double] $MaxRegionShare = 0.6,

        [ValidateRange(0.1, 1)]
        [double] $MaxSizeShare = 0.4,

        # -1: the reserve follows the default of the plan. 0 or more: exactly this many.
        [ValidateRange(-1, 20)]
        [int] $FixedExtraVms = -1,

        # 6 or more leaves only NVMe sizes: the image then has to support NVMe.
        [ValidateRange(1, 9)]
        [int] $MinimumSeriesVersion = 4
    )

    # Requirements only: cores, memory, no GPU. No size, region or zone, and no
    # word about disk controllers: the image decides whether NVMe sizes fit.
    $document = [ordered]@{
        requiredVms = $RequiredVms
        billableHours = 0.5
        vCpus = [ordered]@{ min = 4; max = 4 }
        memoryGiB = [ordered]@{ min = 16; max = 20 }
        gpu = [ordered]@{ required = $false }
        requirePremiumDisk = $true
        requireGeneration2 = $true
        requireTrustedLaunch = $true
        requireX64 = $true
        fairness = [ordered]@{
            excludeBurstable = $true
            minimumSeriesVersion = $MinimumSeriesVersion
            cpuVendor = 'any'
        }
        zonePolicy = 'zonalOrRegional'
        planningEnd = $PlanningEnd.ToString(
            'yyyy-MM-dd',
            [System.Globalization.CultureInfo]::InvariantCulture)
        settings = [ordered]@{
            maxRegionShare = $MaxRegionShare
            maxSizeShare = $MaxSizeShare
            costCeiling = 15
            provenScaleVms = 0
        }
    }
    if ($FixedExtraVms -ge 0) {
        $document.settings.buffer = [ordered]@{ mode = 'fixed'; fixedExtraVms = $FixedExtraVms }
    }
    return ConvertTo-Json -InputObject $document -Depth 6
}

function ConvertFrom-ProofPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $PlanJson,

        [Parameter(Mandatory)]
        [ValidateRange(0, 1000)]
        [int] $StartIndex
    )

    $plan = $PlanJson | ConvertFrom-Json -Depth 20
    $outcome = [string] (Get-ProofValue -InputObject $plan -Name 'outcome' -Default '')
    $vms = [System.Collections.Generic.List[object]]::new()
    $index = $StartIndex
    foreach ($allocation in @(Get-ProofValue -InputObject $plan -Name 'allocations' -Default @())) {
        $subnet = [string] (Get-ProofValue -InputObject $allocation -Name 'subnet' -Default '')
        if ($subnet -notmatch '(?i)/resourceGroups/(?<group>[^/]+)/providers/Microsoft\.Network/virtualNetworks/') {
            throw 'Een toewijzing in het plan heeft geen geldig subnet.'
        }
        $group = $Matches['group']
        $image = [string] (Get-ProofValue -InputObject $allocation -Name 'image' -Default '')
        if ([string]::IsNullOrWhiteSpace($image)) {
            throw 'Een toewijzing in het plan noemt geen image. De proef wijst altijd een image aan.'
        }
        $controller = [string] (Get-ProofValue -InputObject $allocation -Name 'diskControllerType' -Default '')
        if ($controller -inotin @('SCSI', 'NVMe')) {
            throw 'Een toewijzing in het plan noemt geen schijfcontroller (SCSI of NVMe).'
        }
        $controller = if ($controller -ieq 'NVMe') { 'NVMe' } else { 'SCSI' }
        $conservativePrice = Get-ProofValue -InputObject $allocation -Name 'conservativePricePerHour'
        $count = [int] (Get-ProofValue -InputObject $allocation -Name 'vms' -Default 0)
        for ($copy = 0; $copy -lt $count; $copy++) {
            $index++
            $vms.Add([pscustomobject]@{
                Index = $index
                Name = ('riseproof-{0:00}' -f $index)
                Region = [string] (Get-ProofValue -InputObject $allocation -Name 'region')
                Zone = [string] (Get-ProofValue -InputObject $allocation -Name 'zone')
                VmSize = [string] (Get-ProofValue -InputObject $allocation -Name 'vmSize')
                Family = [string] (Get-ProofValue -InputObject $allocation -Name 'family' -Default '')
                VCpus = [int] (Get-ProofValue -InputObject $allocation -Name 'vCpus' -Default 0)
                SubnetId = $subnet
                ResourceGroup = $group
                Image = $image
                DiskController = $controller
                PricePerHour = [decimal] (
                    Get-ProofValue -InputObject $allocation -Name 'expectedPricePerHour' -Default 0)
                ConservativePricePerHour = $(if ($null -ne $conservativePrice) { [decimal] $conservativePrice } else { $null })
            })
        }
    }

    $conservativeCost = Get-ProofValue -InputObject $plan -Name 'conservativeCost'
    return [pscustomobject]@{
        Outcome = $outcome
        RequiredVms = [int] (Get-ProofValue -InputObject $plan -Name 'requiredVms' -Default 0)
        TotalVms = [int] (Get-ProofValue -InputObject $plan -Name 'totalVms' -Default 0)
        ShortfallVms = [int] (Get-ProofValue -InputObject $plan -Name 'shortfallVms' -Default 0)
        ExpectedCost = [decimal] (Get-ProofValue -InputObject $plan -Name 'expectedCost' -Default 0)
        ConservativeCost = $(if ($null -ne $conservativeCost) { [decimal] $conservativeCost } else { $null })
        Currency = [string] (Get-ProofValue -InputObject $plan -Name 'currency' -Default '')
        Vms = @($vms)
    }
}

function Get-ProofFailureClass {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    # Mirrors the order of FailureClassifier in Rise.Core: the most specific
    # refusal wins (a zonal allocation failure before a plain one). An unknown
    # refusal keeps the codes that Azure names, so the log shows what to add.
    if (-not [string]::IsNullOrWhiteSpace($Text)) {
        foreach ($rule in $script:ProofFailureRules) {
            $match = [regex]::Match(
                $Text,
                $rule.Pattern,
                [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
            if ($match.Success) {
                return [pscustomobject]@{
                    Class = $rule.Class
                    Code = $match.Value
                }
            }
        }
    }
    return [pscustomobject]@{ Class = 'unknown'; Code = (Get-ProofErrorCode -Text $Text) }
}

function Get-ProofExclusion {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Class,

        [Parameter(Mandatory)]
        [string] $Region,

        [Parameter(Mandatory)]
        [string] $VmSize,

        [Parameter(Mandatory)]
        [string] $Zone
    )

    # What RISE stops asking for after a refusal. A quota refusal changes
    # nothing in the catalog: the next collection reads the real usage.
    switch ($Class) {
        'sku-region' {
            return [pscustomobject]@{ Region = $Region; VmSize = $VmSize; Zone = 'none' }
        }
        { $_ -in @('zone', 'capacity', 'sku') } {
            return [pscustomobject]@{ Region = $Region; VmSize = $VmSize; Zone = $Zone }
        }
        default {
            return $null
        }
    }
}

function Set-ProofAcceleratedNetworking {
    # Accelerated networking follows from the size, as in the engine: the SKU capability
    # AcceleratedNetworkingEnabled of the catalog of the round. A size that the catalog does not
    # show with it gets a network interface without it.
    param(
        [Parameter(Mandatory)]
        [string] $Catalog,

        [Parameter(Mandatory)]
        [string] $Subscription,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Vms
    )

    $regions = @{}
    foreach ($vm in $Vms) {
        if (-not $regions.ContainsKey($vm.Region)) {
            $sizes = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            $path = Join-Path $Catalog (Join-Path $Subscription (Join-Path $vm.Region 'skus.json'))
            if (Test-Path -LiteralPath $path -PathType Leaf) {
                $skus = [System.IO.File]::ReadAllText($path) | ConvertFrom-Json -Depth 100 -NoEnumerate
                foreach ($sku in @($skus)) {
                    foreach ($capability in @(Get-ProofValue -InputObject $sku -Name 'capabilities' -Default @())) {
                        if ([string] (Get-ProofValue -InputObject $capability -Name 'name' -Default '') -ieq 'AcceleratedNetworkingEnabled' -and
                            [string] (Get-ProofValue -InputObject $capability -Name 'value' -Default '') -ieq 'True') {
                            [void] $sizes.Add([string] (Get-ProofValue -InputObject $sku -Name 'name' -Default ''))
                        }
                    }
                }
            }
            $regions[$vm.Region] = $sizes
        }
        $vm | Add-Member -NotePropertyName AcceleratedNetworking -NotePropertyValue $regions[$vm.Region].Contains($vm.VmSize) -Force
    }
}

function Add-ProofCatalogExclusion {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $SkusPath,

        [Parameter(Mandatory)]
        [string] $Region,

        [Parameter(Mandatory)]
        [string] $VmSize,

        [Parameter(Mandatory)]
        [string] $Zone
    )

    # Records the refusal the way Azure records a restriction, so that the
    # planner reads it without a special case: a Location restriction for a
    # regional request, a Zone restriction for one zone.
    $skus = [System.IO.File]::ReadAllText($SkusPath) |
        ConvertFrom-Json -Depth 100 -NoEnumerate
    $changed = 0
    foreach ($sku in @($skus)) {
        if ([string] (Get-ProofValue -InputObject $sku -Name 'name' -Default '') -ine $VmSize) {
            continue
        }
        $zones = [System.Collections.Generic.List[string]]::new()
        if ($Zone -ne 'none') {
            $zones.Add($Zone)
        }
        $restriction = [pscustomobject]@{
            type = if ($Zone -eq 'none') { 'Location' } else { 'Zone' }
            values = @($Region)
            restrictionInfo = [pscustomobject]@{
                locations = @($Region)
                zones = $zones.ToArray()
            }
            reasonCode = 'NotAvailableForSubscription'
        }
        $existing = @(Get-ProofValue -InputObject $sku -Name 'restrictions' -Default @())
        $sku | Add-Member `
            -NotePropertyName 'restrictions' `
            -NotePropertyValue @($existing + $restriction) `
            -Force
        $changed++
    }
    if ($changed -gt 0) {
        [System.IO.File]::WriteAllText(
            $SkusPath,
            (ConvertTo-Json -InputObject $skus -Depth 100 -Compress),
            [System.Text.UTF8Encoding]::new($false))
    }
    return $changed
}

function Set-ProofQuotaOverstatement {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $UsagesPath,

        [Parameter(Mandatory)]
        [ValidateRange(1, 400)]
        [int] $ExtraVCpus
    )

    # The staged fault: the catalog claims more vCPUs than the subscription
    # has, so that the plan places more VMs in a region than Azure accepts.
    $document = [System.IO.File]::ReadAllText($UsagesPath) |
        ConvertFrom-Json -Depth 50
    $changed = 0
    foreach ($row in @(Get-ProofValue -InputObject $document -Name 'value' -Default @())) {
        $name = [string] (Get-ProofValue -InputObject (
            Get-ProofValue -InputObject $row -Name 'name') -Name 'value' -Default '')
        if ($name -ieq 'cores' -or $name -like '*Family') {
            $row.limit = [long] $row.limit + $ExtraVCpus
            $changed++
        }
    }
    [System.IO.File]::WriteAllText(
        $UsagesPath,
        (ConvertTo-Json -InputObject $document -Depth 50 -Compress),
        [System.Text.UTF8Encoding]::new($false))
    return $changed
}

function New-ProofPassword {
    [CmdletBinding()]
    param()

    $sets = @(
        'ABCDEFGHJKLMNPQRSTUVWXYZ',
        'abcdefghijkmnpqrstuvwxyz',
        '23456789',
        '!@#%^*-_=+'
    )
    $all = $sets -join ''
    $characters = [System.Collections.Generic.List[char]]::new()
    foreach ($set in $sets) {
        $characters.Add($set[[System.Security.Cryptography.RandomNumberGenerator]::GetInt32($set.Length)])
    }
    while ($characters.Count -lt 28) {
        $characters.Add($all[[System.Security.Cryptography.RandomNumberGenerator]::GetInt32($all.Length)])
    }
    for ($index = $characters.Count - 1; $index -gt 0; $index--) {
        $other = [System.Security.Cryptography.RandomNumberGenerator]::GetInt32($index + 1)
        $swap = $characters[$index]
        $characters[$index] = $characters[$other]
        $characters[$other] = $swap
    }
    return -join $characters
}

$script:ProofMarketplaceImagePattern = '^(?<publisher>[A-Za-z0-9][A-Za-z0-9._-]{0,63}):(?<offer>[A-Za-z0-9][A-Za-z0-9._-]{0,63}):(?<sku>[A-Za-z0-9][A-Za-z0-9._-]{0,63}):(?<version>[A-Za-z0-9][A-Za-z0-9._-]{0,31})$'
# The input form of a gallery image: names only, no subscription (the proof adds it).
# The group must be one of the image gallery groups of RISE, and the version is exact or
# 'latest-tested' (Resolve-ProofGalleryVersion picks it). 'latest' alone is never accepted.
$script:ProofGalleryInputPattern = '(?i)^gallery:(?<group>rg-rise-gallery-[a-z0-9-]{1,60})/(?<gallery>[A-Za-z0-9][A-Za-z0-9._]{0,79})/(?<definition>[A-Za-z0-9][A-Za-z0-9._-]{0,79})/(?<version>[0-9]+\.[0-9]+\.[0-9]+|latest-tested)$'
# The resource ID of that gallery image version, as the plan names it.
$script:ProofGalleryIdPattern = '(?i)^/subscriptions/(?<sub>[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})/resourceGroups/rg-rise-gallery-[a-z0-9-]{1,60}/providers/Microsoft\.Compute/galleries/[A-Za-z0-9][A-Za-z0-9._]{0,79}/images/[A-Za-z0-9][A-Za-z0-9._-]{0,79}/versions/[0-9]+\.[0-9]+\.[0-9]+$'

# The other addresses that Azure Virtual Desktop needs (the page 'Required FQDNs and endpoints for Azure
# Virtual Desktop' of Microsoft Learn), as `name:port`, by the name of the fact that the guest check
# of the AVD proof reports about each of them. The guest script holds the same table: a test keeps them equal.
$script:ProofAvdTcpTargets = [ordered]@{
    tcpocsp = 'oneocsp.microsoft.com:80'
    tcpmscom = 'www.microsoft.com:80'
    tcpctldl = 'ctldl.windowsupdate.com:80'
    tcpaikblob = 'azcsprodeusaikpublish.blob.core.windows.net:80'
    tcpkms = 'azkms.core.windows.net:1688'
    tcpimds = '169.254.169.254:80'
    tcpwire = '168.63.129.16:80'
    tcpbroker = 'rdbroker.wvd.microsoft.com:443'
    tcpmonitor = 'gcs.prod.monitoring.core.windows.net:443'
    tcpagentstore = 'mrsglobalsteus2prod.blob.core.windows.net:443'
    tcpportal = 'wvdportalstorageblob.blob.core.windows.net:443'
}

function Get-ProofAvdTcpTargets {
    [CmdletBinding()]
    param()

    return $script:ProofAvdTcpTargets
}

function Test-ProofImageInput {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Image
    )

    # What a person types: a Marketplace URN (publisher:offer:sku:version) or the names
    # of a gallery image version (gallery:<group>/<gallery>/<definition>/<version>). The
    # text of a wrong value is not repeated, because the message can reach the public log.
    if ($Image -match $script:ProofMarketplaceImagePattern) {
        return 'marketplace'
    }
    if ($Image -match $script:ProofGalleryInputPattern) {
        return 'gallery'
    }
    throw 'Een image is een Marketplace-URN (uitgever:aanbod:sku:versie) of de namen van een gallery-versie (gallery:<groep>/<gallery>/<definitie>/<versie>, met een groep die met rg-rise-gallery- begint en een exacte versie of latest-tested).'
}

function Resolve-ProofImage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Image,

        [Parameter(Mandatory)]
        [string] $SubscriptionId
    )

    # A Marketplace URN stays as it is. The names of a gallery image become its
    # resource ID, with the subscription of the pipeline: the ID never appears in the
    # input, and so never in the public log.
    if ((Test-ProofImageInput -Image $Image) -eq 'marketplace') {
        return $Image
    }
    $parts = Resolve-ProofGalleryVersion `
        -Parts (Get-ProofGalleryParts -Image $Image) `
        -SubscriptionId $SubscriptionId
    return (
        "/subscriptions/$($SubscriptionId.Trim().ToLowerInvariant())" +
        "/resourceGroups/$($parts.ResourceGroup)" +
        "/providers/Microsoft.Compute/galleries/$($parts.Gallery)" +
        "/images/$($parts.Definition)" +
        "/versions/$($parts.Version)")
}

function Get-ProofGalleryParts {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Image
    )

    # The names of a gallery image version, as az wants them. The text of a wrong
    # value is not repeated, because the message can reach the public log.
    if ($Image -notmatch $script:ProofGalleryInputPattern) {
        throw 'Alleen een gallery-image van RISE kan naar meer regio''s: gallery:<groep>/<gallery>/<definitie>/<versie>.'
    }
    return [pscustomobject]@{
        ResourceGroup = $Matches['group']
        Gallery = $Matches['gallery']
        Definition = $Matches['definition']
        Version = $Matches['version']
    }
}

function Resolve-ProofGalleryVersion {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [pscustomobject] $Parts,

        [Parameter(Mandatory)]
        [string] $SubscriptionId
    )

    if ($Parts.Version -ne 'latest-tested') {
        return $Parts
    }
    # The contract of the image pipeline (image/build/README.md, 'rise-tests'): only a
    # version that passed its tests may be chosen, the newest by publish date and not by name.
    $list = Invoke-RiseAzJson -AllowFailure -SubscriptionId $SubscriptionId -Arguments @(
        'sig', 'image-version', 'list',
        '--resource-group', $Parts.ResourceGroup,
        '--gallery-name', $Parts.Gallery,
        '--gallery-image-definition', $Parts.Definition,
        '--output', 'json')
    if (-not $list.Success) {
        throw "De versies van het image zijn niet te lezen: $(Get-ProofFailureReason -Text $list.FailureText)."
    }
    $newest = @($list.Data) |
        Where-Object {
            [string] (Get-ProofValue (Get-ProofValue $_ 'tags') 'rise-tests') -eq 'passed' -and
            [string] (Get-ProofValue $_ 'provisioningState') -eq 'Succeeded' -and
            [string] (Get-ProofValue $_ 'name') -match '^[0-9]+\.[0-9]+\.[0-9]+$'
        } |
        Sort-Object -Property {
            [datetimeoffset] (Get-ProofValue (Get-ProofValue $_ 'publishingProfile') 'publishedDate' ([datetimeoffset]::MinValue))
        } |
        Select-Object -Last 1
    if ($null -eq $newest) {
        throw 'Geen versie van het image is geslaagd voor de tests (tag rise-tests: passed).'
    }
    return [pscustomobject]@{
        ResourceGroup = $Parts.ResourceGroup
        Gallery = $Parts.Gallery
        Definition = $Parts.Definition
        Version = [string] (Get-ProofValue $newest 'name')
    }
}

function ConvertTo-ProofRegionName {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string] $Name
    )

    # Azure answers with 'West Europe' in one place and 'westeurope' in another.
    return (([string] $Name) -replace '\s', '').ToLowerInvariant()
}

function Get-ProofImageVersion {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Parts,

        [Parameter(Mandatory)]
        [string] $SubscriptionId
    )

    $result = Invoke-RiseAzJson `
        -Arguments @(
            'sig', 'image-version', 'show',
            '--resource-group', $Parts.ResourceGroup,
            '--gallery-name', $Parts.Gallery,
            '--gallery-image-definition', $Parts.Definition,
            '--gallery-image-version', $Parts.Version,
            '--expand', 'ReplicationStatus',
            '--output', 'json'
        ) `
        -SubscriptionId $SubscriptionId `
        -AllowFailure
    if (-not $result.Success) {
        return $null
    }
    return $result.Data
}

function Add-ProofImageRegions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Parts,

        [Parameter(Mandatory)]
        [string[]] $Regions,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [ValidateRange(1, 3)]
        [int] $Replicas = 1,

        [Parameter(Mandatory)]
        [datetime] $DeadlineUtc,

        [ValidateRange(0, 600)]
        [int] $PollSeconds = 60,

        [scriptblock] $Log = { param($Line) Write-Host $Line }
    )

    # Adds the regions that the image version does not have yet; the regions it has keep their replica counts.
    # Then it waits until Azure reports every asked region as Completed. A second run only waits.
    $wanted = @($Regions | ForEach-Object { ConvertTo-ProofRegionName -Name $_ })
    $version = Get-ProofImageVersion -Parts $Parts -SubscriptionId $SubscriptionId
    if ($null -eq $version) {
        throw 'De image-versie is niet te lezen.'
    }
    $publishing = Get-ProofValue -InputObject $version -Name 'publishingProfile'
    $present = @(
        @(Get-ProofValue -InputObject $publishing -Name 'targetRegions' -Default @()) |
            ForEach-Object { ConvertTo-ProofRegionName -Name (Get-ProofValue -InputObject $_ -Name 'name') }
    )
    $missing = @($wanted | Where-Object { $_ -notin $present })
    if ($missing.Count -gt 0) {
        $add = @(foreach ($region in $missing) {
            '--add', 'publishingProfile.targetRegions', "name=$region", "regionalReplicaCount=$Replicas"
        })
        $update = Invoke-RiseAz `
            -Arguments (@(
                'sig', 'image-version', 'update',
                '--resource-group', $Parts.ResourceGroup,
                '--gallery-name', $Parts.Gallery,
                '--gallery-image-definition', $Parts.Definition,
                '--gallery-image-version', $Parts.Version
            ) + $add + @('--no-wait', '--output', 'none')) `
            -SubscriptionId $SubscriptionId `
            -AllowFailure
        if (-not $update.Success) {
            throw "Het toevoegen van de regio's mislukte: $(Get-ProofFailureReason -Text $update.FailureText)."
        }
        & $Log "Toevoegen gevraagd: $($missing -join ', ') (replica's per regio: $Replicas)."
    }
    else {
        & $Log 'De gevraagde regio''s staan al bij de versie; alleen wachten op de replicatie.'
    }

    $started = [datetime]::UtcNow
    while ($true) {
        $version = Get-ProofImageVersion -Parts $Parts -SubscriptionId $SubscriptionId
        if ($null -ne $version) {
            $summary = @(
                Get-ProofValue -InputObject (
                    Get-ProofValue -InputObject $version -Name 'replicationStatus'
                ) -Name 'summary' -Default @())
            $states = @(foreach ($region in $wanted) {
                $entry = $summary |
                    Where-Object { (ConvertTo-ProofRegionName -Name (Get-ProofValue -InputObject $_ -Name 'region')) -eq $region } |
                    Select-Object -First 1
                [pscustomobject]@{
                    Region = $region
                    State = [string] (Get-ProofValue -InputObject $entry -Name 'state' -Default 'Unknown')
                    Progress = [int] (Get-ProofValue -InputObject $entry -Name 'progress' -Default 0)
                    Details = [string] (Get-ProofValue -InputObject $entry -Name 'details' -Default '')
                }
            })
            $text = @($states | ForEach-Object { '{0}: {1} {2}%' -f $_.Region, $_.State, $_.Progress }) -join ', '
            & $Log ('t={0}s {1}' -f [int] ([datetime]::UtcNow - $started).TotalSeconds, $text)
            $failed = @($states | Where-Object { $_.State -eq 'Failed' })
            if ($failed.Count -gt 0) {
                throw "De replicatie in $($failed[0].Region) is mislukt: $(Get-ProofFailureReason -Text $failed[0].Details)."
            }
            $provisioning = [string] (Get-ProofValue -InputObject $version -Name 'provisioningState' -Default '')
            if ($provisioning -eq 'Failed') {
                throw 'Azure meldt dat het bijwerken van de image-versie is mislukt.'
            }
            if ($provisioning -eq 'Succeeded' -and @($states | Where-Object { $_.State -ne 'Completed' }).Count -eq 0) {
                return
            }
        }
        if ([datetime]::UtcNow -ge $DeadlineUtc) {
            throw 'De replicatie loopt nog. Start de workflow later opnieuw; die wacht dan alleen.'
        }
        Start-Sleep -Seconds $PollSeconds
    }
}

function ConvertTo-ProofImageReference {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Image
    )

    # The image as the plan names it becomes the imageReference of the VM: a
    # Marketplace URN gives publisher, offer, sku and version; the resource ID of a
    # gallery image version gives an id. The text of a wrong value is not repeated.
    if ($Image -match $script:ProofMarketplaceImagePattern) {
        return [ordered]@{
            publisher = $Matches['publisher']
            offer = $Matches['offer']
            sku = $Matches['sku']
            version = $Matches['version']
        }
    }
    if ($Image -match $script:ProofGalleryIdPattern) {
        return [ordered]@{ id = $Image }
    }
    throw 'Een image heeft de vorm uitgever:aanbod:sku:versie (een Marketplace-URN) of is het ID van een gallery-versie in een groep die met rg-rise-gallery- begint.'
}

function Assert-ProofImageTrustedLaunch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ImagesPath
    )

    # The proof makes Trusted Launch VMs. An image whose definition does not say that it
    # supports Trusted Launch (the feature SecurityType) would be refused by Azure for
    # every VM, so the proof stops before it asks for any. The message does not name the
    # image: it can be a gallery image.
    if (-not (Test-Path -LiteralPath $ImagesPath -PathType Leaf)) {
        throw 'De verzamelaar heeft geen images.json gemaakt.'
    }
    $images = @([System.IO.File]::ReadAllText($ImagesPath) | ConvertFrom-Json -NoEnumerate)
    if ($images.Count -eq 1 -and $images[0] -is [System.Array]) {
        $images = @($images[0])
    }
    if ($images.Count -eq 0) {
        throw 'De verzamelaar heeft geen image vastgelegd.'
    }
    foreach ($image in $images) {
        $security = @(
            @(Get-ProofValue -InputObject $image -Name 'features' -Default @()) |
                Where-Object { [string] (Get-ProofValue -InputObject $_ -Name 'name' -Default '') -ieq 'SecurityType' } |
                ForEach-Object { [string] (Get-ProofValue -InputObject $_ -Name 'value' -Default '') }
        )
        if (@($security | Where-Object { $_ -match '^(?i)TrustedLaunch(Supported|AndConfidentialVmSupported)?$' }).Count -eq 0) {
            throw 'Een aangewezen image meldt geen ondersteuning voor Trusted Launch (de eigenschap SecurityType). De proef maakt Trusted Launch-VM''s.'
        }
    }
}

function New-ProofVmParametersJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Vm,

        [Parameter(Mandatory)]
        [string] $Password,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Tags,

        [ValidatePattern('^$|^[A-Za-z][A-Za-z0-9-]{0,14}$')]
        [string] $ComputerName = '',

        [switch] $SystemAssignedIdentity,

        [ValidatePattern('^$|^[A-Za-z0-9+/]+={0,2}\z')]
        [ValidateLength(0, 87384)]
        [string] $UserData = ''
    )

    # The image and the disk controller come from the plan, never from a default:
    # a VM that silently ran another image than the plan chose would hide exactly
    # the mismatch that this proof looks for.
    $controller = [string] (Get-ProofValue -InputObject $Vm -Name 'DiskController' -Default '')
    if ($controller -cnotin @('SCSI', 'NVMe')) {
        throw 'Een VM heeft geen schijfcontroller (SCSI of NVMe).'
    }
    $image = ConvertTo-ProofImageReference -Image (
        [string] (Get-ProofValue -InputObject $Vm -Name 'Image' -Default ''))

    $document = [ordered]@{
        '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
        contentVersion = '1.0.0.0'
        parameters = [ordered]@{
            vmName = @{ value = $Vm.Name }
            location = @{ value = $Vm.Region }
            zone = @{ value = $Vm.Zone }
            vmSize = @{ value = $Vm.VmSize }
            subnetId = @{ value = $Vm.SubnetId }
            imageReference = @{ value = $image }
            diskControllerType = @{ value = $controller }
            adminPassword = @{ value = $Password }
            tags = @{ value = $Tags }
        }
    }
    # Only set when the caller asks for it, so a run without AVD sends exactly
    # what it sent before.
    if ($ComputerName) {
        $document.parameters['computerName'] = @{ value = $ComputerName }
    }
    if ($SystemAssignedIdentity) {
        $document.parameters['systemAssignedIdentity'] = @{ value = $true }
    }
    if ($UserData) {
        $document.parameters['userData'] = @{ value = $UserData }
    }
    if ([bool] (Get-ProofValue -InputObject $Vm -Name 'AcceleratedNetworking' -Default $false)) {
        $document.parameters['acceleratedNetworking'] = @{ value = $true }
    }
    return ConvertTo-Json -InputObject $document -Depth 8
}

function New-ProofRiseProfileUserData {
    [CmdletBinding()]
    param(
        [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$')]
        [string] $ProfileId = 'avd-proof'
    )

    # The profile that the first start of a RISE image reads from the user data of the VM (schema
    # image/schemas/profile.schema.json), as base64. Without a profile the first start ends with
    # profile-missing and the image does not close its firewall: that is how runs 3 and 5 of the AVD proof
    # measured an open firewall and called it closed. This is the smallest valid profile: no packs, no apps
    # and no sites. A profile can only narrow what the image allows, so it is inside every ceiling. It is not
    # a secret.
    $json = ConvertTo-Json -Compress -InputObject ([ordered]@{
        schemaVersion = 1
        profileId = $ProfileId
        packs = @()
        apps = @()
        sites = @()
    })
    return [System.Convert]::ToBase64String([System.Text.UTF8Encoding]::new($false).GetBytes($json))
}

function Get-ProofComputerName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RunTag,

        [Parameter(Mandatory)]
        [string] $VmName
    )

    # rp<last six digits of the run>-<number of the VM>, for example rp616492-03.
    # The name of the VM (riseproof-03) is the same in every run; the computer
    # name becomes the display name of the Microsoft Entra device, so it carries
    # the run: devices of different runs can then be told apart, and the devices
    # of the image session never look like ours. At most 12 of the 15 characters
    # that Windows allows.
    if ($RunTag -notmatch '^r(?<run>[0-9]{1,14})a[0-9]{1,3}$') {
        throw 'De run-tag heeft niet de vorm r<run-id>a<poging>.'
    }
    $digits = $Matches['run']
    $suffix = $digits.Substring([Math]::Max(0, $digits.Length - 6))
    if ($VmName -notmatch '^riseproof-(?<number>[0-9]{2,3})$') {
        throw 'De naam van de VM heeft niet de vorm riseproof-<nummer>.'
    }
    return ('rp{0}-{1}' -f $suffix, $Matches['number'])
}

function Get-ProofMaskCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Value
    )

    # The runner percent-decodes the data of a workflow command. A secret with a
    # literal % (the password alphabet has one) would register another string than
    # the secret itself, and a secret with a line break would register only its
    # first line. Escape them the way the runner expects.
    $escaped = $Value.Replace('%', '%25').Replace("`r", '%0D').Replace("`n", '%0A')
    return "::add-mask::$escaped"
}

function Register-ProofSecretMask {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Value
    )

    if ([string]::IsNullOrEmpty($Value)) {
        return
    }
    Write-Host (Get-ProofMaskCommand -Value $Value)
}

function Format-ProofSeconds {
    param(
        [AllowNull()]
        [object] $Seconds
    )

    if ($null -eq $Seconds -or [double] $Seconds -lt 0) {
        return '-'
    }
    return ([int] [math]::Round([double] $Seconds)).ToString(
        [System.Globalization.CultureInfo]::InvariantCulture)
}

function Test-ProofCheapestFirst {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [object[]] $Results
    )

    # The results are in the order of the requests (riseproof-01, 02, ...).
    # The plan lists the cheapest first, so the hourly price never drops.
    $previous = [decimal] 0
    foreach ($result in $Results) {
        $price = [decimal] $result.PricePerHour
        if ($price -lt $previous) {
            return $false
        }
        $previous = $price
    }
    return $true
}

function Format-ProofAvdLines {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Avd
    )

    # The AVD part of the summary. Only names, counts and allow-listed values: the
    # summary is public, so no ID, no token and no raw text of Azure or of the VM.
    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    $lines = [System.Collections.Generic.List[string]]::new()
    $hosts = @(Get-ProofValue -InputObject $Avd -Name 'Hosts' -Default @())
    $passed = [bool] (Get-ProofValue -InputObject $Avd -Name 'Passed' -Default $false)
    $requested = [int] (Get-ProofValue -InputObject $Avd -Name 'Requested' -Default 0)
    $verdict = if ($passed) { 'GESLAAGD' } else { 'NIET GESLAAGD' }
    $ready = @($hosts | Where-Object {
        [bool] (Get-ProofValue -InputObject $_ -Name 'Drained' -Default $false) -and
        (Get-ProofValue -InputObject $_ -Name 'StatusAfterRestart' -Default '') -eq 'Available'
    }).Count
    $lines.Add('## AVD-proef (P-16)')
    $lines.Add('')
    $lines.Add(
        "**Uitkomst AVD: $verdict.** $ready van de $requested gevraagde VM's zijn Entra-gekoppelde session hosts " +
        'van een host pool geworden, melden zich Available, doen dat na een herstart opnieuw en zijn daarna in drain-modus gezet. ' +
        'Dit toont registratie en gezondheid, niet dat een student kan inloggen.')
    $lines.Add('')
    $verdictText = [string] (Get-ProofValue -InputObject $Avd -Name 'Verdict' -Default '')
    if ($verdictText) {
        $lines.Add($verdictText)
        $lines.Add('')
    }
    $region = [string] (Get-ProofValue -InputObject $Avd -Name 'Region' -Default '')
    if ($region) {
        $lines.Add(
            "- AVD-objecten (host pool, application group, workspace) staan in $region " +
            "(API $(Get-ProofValue -InputObject $Avd -Name 'ApiVersion' -Default '-')). Host pool: gedeeld, breadth-first, een sessie per host; " +
            'de VM''s zelf staan in hun eigen regio.')
    }
    $egress = @(Get-ProofValue -InputObject $Avd -Name 'EgressRegions' -Default @())
    if ($egress.Count -gt 0) {
        $lines.Add("- Uitgaand verkeer: een NAT-gateway met een publiek IP-adres per regio ($($egress -join ', ')); alleen uitgaand.")
    }
    $profileId = [string] (Get-ProofValue -InputObject $Avd -Name 'RiseProfileId' -Default '')
    if ($profileId) {
        $problems = @($hosts | Where-Object { [string] (Get-ProofValue -InputObject $_ -Name 'LockdownProblem' -Default '') })
        $lines.Add(
            "- Lockdown van het image (profiel $profileId): " +
            $(if ($problems.Count -eq 0) {
                'bij elke host toegepast: de eerste start slaagde en de firewall staat standaard uitgaand dicht op alle drie de profielen.'
            }
            else {
                "NIET toegepast bij $($problems.Count) van de $($hosts.Count) hosts. De uitkomst van deze run zegt dan niets over een dichte firewall."
            }))
    }
    $installVia = [string] (Get-ProofValue -InputObject $Avd -Name 'AgentInstall' -Default 'script')
    $lines.Add(
        $(if ($installVia -eq 'image') {
            '- Agent en boot loader: geinstalleerd door C:\RISE\bin\register-host.ps1 van het image, met de installatiebestanden uit C:\RISE\vendor als het image ze heeft en anders met bestanden die de proef zelf ophaalt en op de handtekening van Microsoft controleert. ' +
            'Dat script wacht niet op de eerste start maar weigert zonder, en een image met de registratiepoort weigert ook zonder bewijs van de kanarie voor deze opstart: een eerste Run Command wacht daarom op de eerste start, de VM wordt herstart, en pas dan registreert het Run Command met het token. De kolommen Agent en Boot loader tonen de exitcode van dat ene script.'
        }
        else {
            '- Agent en boot loader: geinstalleerd door het eigen script van de proef (guest\Install-AvdAgent.ps1), dat de installatiebestanden ophaalt en op de handtekening van Microsoft controleert.'
        }))
    $knownModes = @('FullLanguage', 'ConstrainedLanguage', 'RestrictedLanguage', 'NoLanguage')
    $modes = @(
        @($hosts | ForEach-Object {
            $mode = [string] (Get-ProofValue -InputObject $_ -Name 'LanguageMode' -Default '-')
            if ($mode -in $knownModes) { $mode } elseif ($mode -ne '-') { 'onbekend' }
        }) | Group-Object | Sort-Object -Property Name | ForEach-Object { "$($_.Name) ($($_.Count)x)" }
    )
    if ($modes.Count -gt 0) {
        $lines.Add(
            "- Taalmodus van PowerShell in het Run Command van de registratie: $($modes -join ', '). " +
            'Onder ConstrainedLanguage beperkt een gehandhaafde lijst van App Control de scripts die de proef in de VM draait.')
    }
    $phases = Get-ProofValue -InputObject $Avd -Name 'Phases'
    $gateMode = [string] (Get-ProofValue -InputObject $Avd -Name 'RestartGate' -Default 'none')
    $lines.Add(
        $(if ($gateMode -eq 'healthy') {
            '- Herstartpoort aan: voor de herstart wachtte de proef tot de AVD-dienst de controle van de URL''s van de agent als geslaagd meldde, of tot 150 seconden voorbij waren, en hoogstens vier minuten.'
        }
        else {
            '- Herstartpoort uit: de proef herstartte direct nadat de hosts zich hadden geregistreerd.'
        }))
    if ($null -ne $phases -and @($phases.Keys).Count -gt 0) {
        $parts = foreach ($key in @($phases.Keys)) {
            '{0} {1}' -f $key, (Format-ProofSeconds -Seconds $phases[$key])
        }
        $lines.Add("- Duur per fase (seconden): $($parts -join ', ').")
    }
    $lines.Add(
        "- Registratietoken ingetrokken: $(if ([bool] (Get-ProofValue -InputObject $Avd -Name 'TokenRevoked' -Default $false)) { 'ja' } else { 'nee' }).")
    $inventory = Get-ProofValue -InputObject $Avd -Name 'Inventory'
    if ($null -ne $inventory) {
        if ([bool] (Get-ProofValue -InputObject $inventory -Name 'Checked' -Default $false)) {
            $lines.Add(
                "- Eindcontrole van de pool: $(Get-ProofValue -InputObject $inventory -Name 'SessionHosts' -Default 0) session host(s), " +
                "waarvan $(Get-ProofValue -InputObject $inventory -Name 'NotOurs' -Default 0) niet van ons en " +
                "$(Get-ProofValue -InputObject $inventory -Name 'Unhealthy' -Default 0) niet Available, met een mislukte controle of niet gedraind.")
        }
        else {
            $lines.Add('- Eindcontrole van de pool: niet gedaan (de lijst was niet te lezen of de tijd was op).')
        }
    }
    $lines.Add('')
    if ($hosts.Count -gt 0) {
        $lines.Add('| VM | Computernaam | Regio | Maat | Schijfcontroller | Entra-join | Agent | Boot loader | Available na (s) | Status | Na herstart (s) | Status na herstart | Gedraind | Mislukte controles | VM aanmaken (s) | Reden |')
        $lines.Add('|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|')
        foreach ($item in $hosts) {
            $checks = @(Get-ProofValue -InputObject $item -Name 'FailedChecks' -Default @())
            $checkDetails = @(Get-ProofValue -InputObject $item -Name 'FailedDetails' -Default @())
            $checksText = $(if ($checkDetails.Count -gt 0) { $checkDetails -join '; ' } elseif ($checks.Count -gt 0) { $checks -join ', ' } else { '-' })
            $drained = if ([bool] (Get-ProofValue -InputObject $item -Name 'Drained' -Default $false)) { 'ja' } else { 'nee' }
            $lines.Add(
                '| {0} | {1} | {2} | {3} | {4} | {5} | {6} | {7} | {8} | {9} | {10} | {11} | {12} | {13} | {14} | {15} |' -f @(
                    (Get-ProofValue -InputObject $item -Name 'VmName' -Default '-'),
                    (Get-ProofValue -InputObject $item -Name 'ComputerName' -Default '-'),
                    (Get-ProofValue -InputObject $item -Name 'Region' -Default '-'),
                    (Get-ProofValue -InputObject $item -Name 'VmSize' -Default '-'),
                    (Get-ProofValue -InputObject $item -Name 'DiskController' -Default '-'),
                    (Get-ProofValue -InputObject $item -Name 'AadJoined' -Default '-'),
                    (Get-ProofValue -InputObject $item -Name 'AgentExit' -Default '-'),
                    (Get-ProofValue -InputObject $item -Name 'BootLoaderExit' -Default '-'),
                    (Format-ProofSeconds -Seconds (Get-ProofValue -InputObject $item -Name 'RegisteredSeconds')),
                    (Get-ProofValue -InputObject $item -Name 'Status' -Default '-'),
                    (Format-ProofSeconds -Seconds (Get-ProofValue -InputObject $item -Name 'RestartSeconds')),
                    (Get-ProofValue -InputObject $item -Name 'StatusAfterRestart' -Default '-'),
                    $drained,
                    $checksText,
                    (Format-ProofSeconds -Seconds (Get-ProofValue -InputObject $item -Name 'CreateSeconds')),
                    $(if ([string] (Get-ProofValue -InputObject $item -Name 'Failure' -Default '')) { Get-ProofValue -InputObject $item -Name 'Failure' } else { '-' })))
        }
        $lines.Add('')
    }
    $orderHosts = @($hosts | Where-Object {
        $null -ne (Get-ProofValue -InputObject $_ -Name 'FirstRestartSeconds') -or
        [string] (Get-ProofValue -InputObject $_ -Name 'FirstSeconds' -Default '-') -ne '-' -or
        [string] (Get-ProofValue -InputObject $_ -Name 'RegisterSeconds' -Default '-') -ne '-' -or
        [string] (Get-ProofValue -InputObject $_ -Name 'EnforceState' -Default '-') -ne '-' -or
        @(Get-ProofValue -InputObject $_ -Name 'SettleDetails' -Default @()).Count -gt 0 -or
        [int] (Get-ProofValue -InputObject $_ -Name 'SettleAttempts' -Default 0) -gt 0 -or
        @(Get-ProofValue -InputObject $_ -Name 'RegisterDetails' -Default @()).Count -gt 0 -or
        @(Get-ProofValue -InputObject $_ -Name 'RegisterControls' -Default @()).Count -gt 0 -or
        @(Get-ProofValue -InputObject $_ -Name 'ScriptPolicy' -Default @()).Count -gt 0
    })
    if ($orderHosts.Count -gt 0) {
        $lines.Add(
            'De volgorde van de engine op een RISE-image: de eerste start afwachten, de VM herstarten, wachten tot de kanarie van het image bewijst dat AppLocker in deze opstart een student weigert (een eigen Run Command zonder token, dat ook meet wat een nieuwe sessie van PowerShell krijgt) en dan registreren. ' +
            'register-host.ps1 van het image weigert zonder dat bewijs met exitcode 3 (de registratiepoort, vanaf 2026.12.6). Een tijdlijn toont alleen veranderingen: de seconden na het opstarten, de taalmodus van een nieuwe sessie (F is FullLanguage, C is ConstrainedLanguage), wat `-File` doet met een eigen script in de map van de Run Command-handler (ok, of dot: Cannot dot-source), wat de call-operator dan doet (- als dat niet nodig was) en of de dienst Application Identity draait (R) of gestopt is (S). Per host (tijden in seconden):')
        $lines.Add('')
        foreach ($item in $orderHosts) {
            $parts = [System.Collections.Generic.List[string]]::new()
            $firstSeconds = [string] (Get-ProofValue -InputObject $item -Name 'FirstSeconds' -Default '-')
            if ($firstSeconds -ne '-') {
                $pending = [string] (Get-ProofValue -InputObject $item -Name 'FirstPending' -Default '-')
                $parts.Add("eerste start $firstSeconds s" + $(if ($pending -ne '-') { " ($pending onderdeel/onderdelen van het beleid wachten op een herstart)" } else { '' }))
            }
            $restartSeconds = Get-ProofValue -InputObject $item -Name 'FirstRestartSeconds'
            if ($null -ne $restartSeconds) {
                $parts.Add("herstart $(Format-ProofSeconds -Seconds $restartSeconds) s")
            }
            $settleAttempts = [int] (Get-ProofValue -InputObject $item -Name 'SettleAttempts' -Default 0)
            $settleProof = [string] (Get-ProofValue -InputObject $item -Name 'SettleProof' -Default '-')
            if ($settleAttempts -gt 0 -and $settleProof -ne '-') {
                $settleUptime = [string] (Get-ProofValue -InputObject $item -Name 'SettleUptime' -Default '-')
                $settleLang = [string] (Get-ProofValue -InputObject $item -Name 'SettleLang' -Default '-')
                $settleSeconds = [string] (Get-ProofValue -InputObject $item -Name 'SettleSeconds' -Default '-')
                $settleAt = [string] (Get-ProofValue -InputObject $item -Name 'SettleProofAt' -Default '-')
                $settleState = [string] (Get-ProofValue -InputObject $item -Name 'SettleState' -Default '-')
                $settleAfter = [string] (Get-ProofValue -InputObject $item -Name 'SettleAfter' -Default '-')
                $settleRepair = [string] (Get-ProofValue -InputObject $item -Name 'SettleRepair' -Default '-')
                $outcome = switch ($settleProof) {
                    'proven' { "bewijs van de kanarie na $settleSeconds s" + $(if ($settleAt -ne '-') { " (de VM draaide $settleAt s)" } else { '' }) }
                    'skipped' { 'dit image kent de registratiepoort niet: geen bewijs om op te wachten' }
                    default { "geen bewijs van de kanarie binnen de tijd ($settleProof)" }
                }
                $parts.Add(
                    "wachten op de kanarie, poging ${settleAttempts}: het Run Command begon toen de VM " + $(if ($settleUptime -ne '-') { "$settleUptime s draaide" } else { 'draaide (onbekend hoe lang)' }) +
                    $(if ($settleLang -ne '-') { ", taalmodus $settleLang" } else { '' }) + "; $outcome" +
                    $(if ($settleState -ne '-') { "; kanarie: $settleState" + $(if ($settleAfter -ne '-') { " na $settleAfter s" } else { '' }) + $(if ($settleRepair -ne '-') { ", hersteld door $settleRepair" } else { '' }) } else { '' }))
                $timeline = @(Get-ProofValue -InputObject $item -Name 'SettleTimeline' -Default @())
                if ($timeline.Count -gt 0) {
                    $entries = foreach ($entry in $timeline) {
                        $match = [regex]::Match([string] $entry, '^(?<up>[0-9]{1,7})-(?<fresh>[A-Za-z])-(?<file>ok|dot|e|x[0-9]{1,4})-(?<call>-|ok|e|x[0-9]{1,4})-(?<svc>[A-Za-z])$')
                        if ($match.Success) { "$($match.Groups['up'].Value) $($match.Groups['fresh'].Value) $($match.Groups['file'].Value) $($match.Groups['call'].Value) $($match.Groups['svc'].Value)" } else { [string] $entry }
                    }
                    $parts.Add(
                        "tijdlijn tijdens het wachten ($(Get-ProofValue -InputObject $item -Name 'SettleSamples' -Default '-') metingen, $(Get-ProofValue -InputObject $item -Name 'SettleChanges' -Default '-') veranderingen): " + ($entries -join '; '))
                }
            }
            foreach ($detail in @(Get-ProofValue -InputObject $item -Name 'SettleDetails' -Default @())) {
                $parts.Add("wachten op de kanarie, $detail")
            }
            $registerSeconds = [string] (Get-ProofValue -InputObject $item -Name 'RegisterSeconds' -Default '-')
            if ($registerSeconds -ne '-') {
                $gateKnown = [string] (Get-ProofValue -InputObject $item -Name 'RegisterGate' -Default '-')
                $vendorRoute = [string] (Get-ProofValue -InputObject $item -Name 'Vendor' -Default '-')
                $parts.Add(
                    "register-host.ps1 $registerSeconds s (exitcode $(Get-ProofValue -InputObject $item -Name 'RegisterExit' -Default '-'); " +
                    $(switch ($gateKnown) { 'yes' { 'het script van het image kent de registratiepoort' } 'no' { 'dit image kent de registratiepoort niet' } default { 'registratiepoort onbekend' } }) +
                    $(switch ($vendorRoute) {
                        'yes' { '; installatiebestanden uit C:\RISE\vendor van het image' }
                        'no' { '; installatiebestanden door de proef bij Microsoft opgehaald (C:\RISE\vendor had niet precies een agent- en een boot loader-installer met de verwachte naam)' }
                        default { '' }
                    }) + ')')
            }
            foreach ($detail in @(Get-ProofValue -InputObject $item -Name 'RegisterDetails' -Default @())) {
                $parts.Add("registratie, $detail")
            }
            foreach ($policy in @(Get-ProofValue -InputObject $item -Name 'ScriptPolicy' -Default @())) {
                $parts.Add("beleid van PowerShell, aan het eind van de proef gelezen na een geweigerde registratie, $policy")
            }
            foreach ($control in @(Get-ProofValue -InputObject $item -Name 'RegisterControls' -Default @())) {
                $parts.Add("controle aan het eind van de proef, na een geweigerde registratie, $control")
            }
            $tokenVia = [string] (Get-ProofValue -InputObject $item -Name 'TokenVia' -Default 'protected')
            if ($tokenVia -eq 'inline') {
                $parts.Add('het token ging in een poging in de tekst van het script naar de VM, zonder parameter, omdat de beschermde parameter geen antwoord van het script gaf (een gemeten afwijking van het ontwerp: de Run Command met het token werd na elke poging gewist, het scriptbestand verwijdert zichzelf als eerste regel en het token is aan het eind ingetrokken)')
            }
            $enforceState = [string] (Get-ProofValue -InputObject $item -Name 'EnforceState' -Default '-')
            if ($enforceState -ne '-') {
                $enforceAfter = [string] (Get-ProofValue -InputObject $item -Name 'EnforceAfter' -Default '-')
                $enforceRepair = [string] (Get-ProofValue -InputObject $item -Name 'EnforceRepair' -Default '-')
                $parts.Add(
                    "kanarie: $enforceState" + $(if ($enforceAfter -ne '-') { " na $enforceAfter s" } else { '' }) +
                    $(if ($enforceRepair -ne '-') { ", hersteld door $enforceRepair" } else { '' }))
            }
            $lines.Add("- $(Get-ProofValue -InputObject $item -Name 'ComputerName' -Default '-'): $($parts -join '; ').")
        }
        $lines.Add('')
    }
    $handlerHosts = @($hosts | Where-Object { $null -ne (Get-ProofValue -InputObject $_ -Name 'HandlerLog') })
    if ($handlerHosts.Count -gt 0) {
        $lines.Add(
            'Wat de Run Command-handler in de VM zelf opschreef nadat een Run Command zonder een enkel feit in de uitvoer eindigde (het script draaide dan niet): ' +
            'de bestanden die de handler achterliet (f: grootte en pad), het begin van zijn stdout- en stderr-bestanden (o), de starts van powershell.exe voor een scriptbestand (p: seconden na het opstarten en het pad van het script, nooit de parameters) en logregels die een naam van een van onze Run Commands of een foutwoord bevatten (l); gemaskeerd en gekort:')
        $lines.Add('')
        foreach ($item in $handlerHosts) {
            $handler = Get-ProofValue -InputObject $item -Name 'HandlerLog'
            $lines.Add("- $(Get-ProofValue -InputObject $item -Name 'ComputerName' -Default '-'): $(Get-ProofValue -InputObject $handler -Name 'Header' -Default '-').")
            $lines.Add('')
            $lines.Add('```text')
            foreach ($row in @(Get-ProofValue -InputObject $handler -Name 'Rows' -Default @())) {
                $lines.Add([string] $row)
            }
            $lines.Add('```')
            $lines.Add('')
        }
    }
    $measured = @($hosts | Where-Object {
        $null -ne (Get-ProofValue -InputObject $_ -Name 'Guest') -or
        [string] (Get-ProofValue -InputObject $_ -Name 'Diagnosis' -Default '')
    })
    if ($measured.Count -gt 0) {
        $lines.Add('Gemeten in de VM na de herstart (bij een mislukte host: ten tijde van de diagnose):')
        $lines.Add('')
        foreach ($item in $measured) {
            $guest = Get-ProofValue -InputObject $item -Name 'Guest'
            $parts = [System.Collections.Generic.List[string]]::new()
            $boot = Get-ProofValue -InputObject $item -Name 'BootAfterRequestSeconds'
            if ($null -ne $boot) {
                $parts.Add("opgestart $(Format-ProofSeconds -Seconds $boot) s na het verzoek")
            }
            if ($guest -is [System.Collections.IDictionary]) {
                foreach ($pair in @(
                    @('bootloader', 'BootLoader'), @('rdagent', 'RdAgent'),
                    @('termservice', 'TermService'), @('guestagent', 'VM-agent'))) {
                    if ($guest.Contains($pair[0])) {
                        $parts.Add("$($pair[1]) $($guest[$pair[0]])")
                    }
                }
                if ($guest.Contains('registered')) {
                    $parts.Add("geregistreerd $($guest['registered'])")
                }
                if ($guest.Contains('aadjoined')) {
                    $parts.Add("Entra-join $($guest['aadjoined'])")
                }
                if ($guest.Contains('fbresult')) {
                    if ($guest['fbresult'] -eq 'none') {
                        $parts.Add('eerste start van het image: geen gevonden (geen RISE-image)')
                    }
                    else {
                        $firstBootText = "eerste start van het image: $($guest['fbresult'])"
                        if ($guest.Contains('fbfailure') -and $guest['fbfailure'] -ne 'none') {
                            $firstBootText += " ($($guest['fbfailure']))"
                        }
                        if ($guest.Contains('fbreboot') -and $guest['fbreboot'] -eq 'true') {
                            $firstBootText += ', een deel van het beleid werkt pas na een herstart'
                        }
                        $parts.Add($firstBootText)
                    }
                }
                if ($guest.Contains('fwout')) {
                    $firewallText = "firewall standaard uitgaand (Domain, Private, Public): $($guest['fwout'])"
                    if ($guest.Contains('fwon')) {
                        $firewallText += ", aan: $($guest['fwon'])"
                    }
                    $parts.Add($firewallText)
                }
                if ($guest.Contains('probestate') -and $guest['probestate'] -ne 'none') {
                    $parts.Add($(switch ($guest['probestate']) {
                        'ran' {
                            $probeText = "probe van het image: ready $($guest['probeready'])"
                            if ($guest['probeready'] -eq 'unknown' -and $guest.Contains('probeexit')) {
                                $probeText += " (het antwoord had niet de verwachte velden: afsluitcode $($guest['probeexit']), $($guest['probeoutlen']) tekens uitvoer, " +
                                    "$($guest['probeerrlen']) tekens foutuitvoer$(if ($guest.Contains('probeerrtext') -and $guest['probeerrtext'] -ne 'none') { ", eerste foutregel $($guest['probeerrtext'])" } else { '' }), " +
                                    "velden van het document: $(if ($guest.Contains('probekeys')) { $guest['probekeys'] } else { 'onbekend' }))"
                            }
                            if ($guest.Contains('probeversion') -and $guest['probeversion'] -ne 'unknown') {
                                $probeText += ", versie $($guest['probeversion'])"
                            }
                            $probeReasons = @(
                                @('probereasona', 'probereasonb', 'probereasonc', 'probereasond') |
                                    Where-Object { $guest.Contains($_) } |
                                    ForEach-Object { $guest[$_] }
                            )
                            if ($probeReasons.Count -gt 0) {
                                $probeText += ", redenen: $($probeReasons -join ', ')"
                                if ($guest.Contains('probecount') -and [int] $guest['probecount'] -gt $probeReasons.Count) {
                                    $probeText += " en $([int] $guest['probecount'] - $probeReasons.Count) andere"
                                }
                            }
                            $probeText
                        }
                        'timeout' { 'probe van het image: geen antwoord binnen 40 s' }
                        default { 'probe van het image: gaf een fout' }
                    }))
                }
                $lockdownProblem = [string] (Get-ProofValue -InputObject $item -Name 'LockdownProblem' -Default '')
                if ($lockdownProblem) {
                    $parts.Add("DE LOCKDOWN IS NIET TOEGEPAST: $lockdownProblem")
                }
                if ($guest.Contains('agenterrors')) {
                    $errorsText = "agentfouten in het logboek (laatste uur) $($guest['agenterrors'])"
                    if ($guest.Contains('lasterrorid') -and $guest['lasterrorid'] -ne '0') {
                        $errorsText += " (laatste id $($guest['lasterrorid']))"
                    }
                    $parts.Add($errorsText)
                }
                if ($guest.Contains('egresslogin') -and $guest.Contains('egresscatalog')) {
                    $parts.Add("uitgaand: login $($guest['egresslogin']), catalogus $($guest['egresscatalog'])")
                }
                if ($guest.Contains('fwdrops')) {
                    if ($guest['fwdrops'] -ne '0') {
                        $top = @(
                            @('fwdropa', 'fwdropb', 'fwdropc', 'fwdropd', 'fwdrope', 'fwdropf', 'fwdropg', 'fwdroph', 'fwdropi', 'fwdropj', 'fwdropk', 'fwdropl') |
                                Where-Object { $guest.Contains($_) } |
                                ForEach-Object { $guest[$_] }
                        )
                        $noiseText = $(if ($guest.Contains('fwnoise') -and $guest['fwnoise'] -ne '0') { ", waarvan $($guest['fwnoise']) naar niet-routeerbare adressen" } else { '' })
                        $parts.Add(
                            "firewall hield $($guest['fwdrops']) uitgaande verbinding(en) tegen$noiseText" +
                            $(if ($top.Count -gt 0) { " (programma-protocol-poort-adres-aantal): $($top -join ', ')" } else { '' }))
                    }
                    elseif ($guest.Contains('fwaudit')) {
                        $parts.Add($(switch ($guest['fwaudit']) {
                            'failure' { 'firewall hield niets tegen (de registratie van tegengehouden verbindingen staat aan)' }
                            'none' { 'firewall: de registratie van tegengehouden verbindingen staat uit, een tegengehouden verbinding blijft onzichtbaar' }
                            default { 'firewall: of tegengehouden verbindingen worden geregistreerd is onbekend' }
                        }))
                    }
                }
                if ($guest.Contains('bootstart') -and $guest['bootstart'] -ne 'unknown') {
                    $parts.Add("boot loader start: $($guest['bootstart'])")
                }
                foreach ($pair in @(
                    @('evgateway', 'gebeurtenis 3703 van de agent (volgens Microsoft: adres van de gateway onbereikbaar)'),
                    @('evsocket', 'gebeurtenis 3019 van de agent (in deze VM''s meestal de melding Connected to broker, WebSocket State Open; volgens Microsoft ook: adressen voor de websocket onbereikbaar)'),
                    @('evbroker', 'gebeurtenis 3277 van de agent (volgens Microsoft: fout bij de broker of de registratie)'))) {
                    if ($guest.Contains($pair[0]) -and $guest[$pair[0]] -notin @('0', 'unknown')) {
                        $parts.Add("agentmelding sinds het opstarten: $($pair[1]), $($guest[$pair[0]])x")
                    }
                }
                if ($guest.Contains('svctimeouts') -and $guest['svctimeouts'] -notin @('0', 'unknown')) {
                    $parts.Add("start-timeouts van de boot loader sinds het opstarten: $($guest['svctimeouts'])")
                }
                if ($guest.Contains('urltool')) {
                    $parts.Add($(switch ($guest['urltool']) {
                        'ran' {
                            $urlText = "adrestool van de agent: $($guest['urlgood']) bereikbaar, $($guest['urlbad']) niet bereikbaar"
                            $unreachable = @(
                                @('urlbada', 'urlbadb', 'urlbadc', 'urlbadd') |
                                    Where-Object { $guest.Contains($_) } |
                                    ForEach-Object { $guest[$_] }
                            )
                            if ($unreachable.Count -gt 0) {
                                $urlText += " ($($unreachable -join ', '))"
                            }
                            if ($guest.Contains('urlunknown') -and $guest['urlunknown'] -ne '0') {
                                $urlText += ", $($guest['urlunknown']) zonder duidelijke uitkomst"
                            }
                            if ($guest['urlgood'] -eq '0' -and $guest['urlbad'] -eq '0' -and $guest['urlunknown'] -eq '0') {
                                $urlText += " (de uitvoer had $($guest['urllines']) regels en liet zich niet lezen)"
                            }
                            $urlText
                        }
                        'timeout' { 'adrestool van de agent: geen antwoord binnen 45 s' }
                        'error' { 'adrestool van de agent: gaf een fout' }
                        default { 'adrestool van de agent: niet gevonden in de VM' }
                    }))
                }
                $tested = @($script:ProofAvdTcpTargets.Keys | Where-Object { $guest.Contains($_) })
                if ($tested.Count -gt 0) {
                    $missed = @($tested | Where-Object { $guest[$_] -ne 'True' } | ForEach-Object { $script:ProofAvdTcpTargets[$_] })
                    $tcpText = "TCP-test als SYSTEM vanuit PowerShell (niet de agent zelf): $($tested.Count - $missed.Count) van $($tested.Count) bereikt"
                    if ($missed.Count -gt 0) {
                        $tcpText += "; niet bereikt: $($missed -join ', ')"
                    }
                    $parts.Add($tcpText)
                }
                if ($guest.Contains('partial') -and $guest['partial'] -eq 'true') {
                    $parts.Add('de meting in de VM was niet volledig: een onderdeel gaf een fout')
                }
                if ($guest.Contains('clmreduced') -and $guest['clmreduced'] -eq 'yes') {
                    $parts.Add('DE METING DRAAIDE IN ' + $(if ($guest.Contains('langmode')) { $guest['langmode'] } else { 'een beperkte taalmodus' }) +
                        ' en is daarom beperkt (alleen cmdlets, zonder TCP-test, adrestool en lijst van geblokkeerde verbindingen)')
                }
                if ($guest.Contains('fwsource') -and $guest['fwsource'] -eq 'registry') {
                    $parts.Add('de firewall is uit het register gelezen (de cmdlets van de firewall laadden niet)')
                }
            }
            if ([string] (Get-ProofValue -InputObject $item -Name 'AuditSet' -Default '-') -eq 'failed') {
                $parts.Add('de registratie van tegengehouden verbindingen aanzetten mislukte bij de installatie')
            }
            $agentVersion = [string] (Get-ProofValue -InputObject $item -Name 'AgentVersion' -Default '')
            if ($agentVersion) {
                $updateState = [string] (Get-ProofValue -InputObject $item -Name 'UpdateState' -Default '')
                $parts.Add("agentversie $agentVersion" + $(if ($updateState) { " (bijwerken: $updateState)" } else { '' }))
            }
            $diagnosis = [string] (Get-ProofValue -InputObject $item -Name 'Diagnosis' -Default '')
            if ($diagnosis) {
                $parts.Add($diagnosis)
            }
            $lines.Add("- $(Get-ProofValue -InputObject $item -Name 'ComputerName' -Default '-'): $($parts -join '; ').")
        }
        $lines.Add('')
    }
    $gateHosts = @($hosts | Where-Object {
        $null -ne (Get-ProofValue -InputObject $_ -Name 'GateSeconds') -or
        [string] (Get-ProofValue -InputObject $_ -Name 'Checks' -Default '')
    })
    if ($gateHosts.Count -gt 0) {
        $lines.Add('Wachten voor de herstart (seconden vanaf het einde van de registratie van alle hosts), met alle controles die de AVD-dienst op dat moment per host opsomde (ok = geslaagd, fail = mislukt, unk = onbekend):')
        $lines.Add('')
        foreach ($item in $gateHosts) {
            $waited = Get-ProofValue -InputObject $item -Name 'GateSeconds'
            $reason = $(if ($null -eq $waited) {
                'geen rustige, gezonde staat bereikt: de herstart ging toch door'
            }
            elseif ([bool] (Get-ProofValue -InputObject $item -Name 'GateCheck' -Default $false)) {
                'de controle van de URL''s stond als geslaagd in de lijst'
            }
            else {
                'de controle van de URL''s stond niet als geslaagd in de lijst: de minimumtijd verstreek'
            })
            $checkText = [string] (Get-ProofValue -InputObject $item -Name 'Checks' -Default '')
            $lines.Add(
                "- $(Get-ProofValue -InputObject $item -Name 'ComputerName' -Default '-'): $(Format-ProofSeconds -Seconds $waited) s, $reason; controles: $(if ($checkText) { $checkText } else { 'geen opgesomd' }).")
        }
        $lines.Add('')
    }
    $timelineHosts = @($hosts | Where-Object { @(Get-ProofValue -InputObject $_ -Name 'Timeline' -Default @()).Count -gt 0 })
    if ($timelineHosts.Count -gt 0) {
        $lines.Add('Verloop na het verzoek om te herstarten, zoals de AVD-dienst het meldt (seconden na het verzoek; een hartslag of statusmelding met een minteken kwam van vóór het opstarten van de VM):')
        $lines.Add('')
        foreach ($item in $timelineHosts) {
            $lines.Add("- $(Get-ProofValue -InputObject $item -Name 'ComputerName' -Default '-'): $(@(Get-ProofValue -InputObject $item -Name 'Timeline') -join '; ').")
        }
        $lines.Add('')
    }
    $eventHosts = @($hosts | Where-Object { $null -ne (Get-ProofValue -InputObject $_ -Name 'AgentEvents') })
    if ($eventHosts.Count -gt 0) {
        $lines.Add(
            'Wat de agent, de installatie en de beveiliging in de VM sinds het opstarten opschreven, per host; bij een host die door de keten kwam is het de vergelijking voor een host die dat niet deed ' +
            '(per regel: eerste en laatste keer in seconden ten opzichte van het opstarten, aantal, niveau, bron en nummer van de gebeurtenis, en het begin van de tekst; ' +
            'identificaties, mailadressen, privéadressen en lange reeksen tekens zijn weggelaten):')
        $lines.Add('')
        foreach ($item in $eventHosts) {
            $events = Get-ProofValue -InputObject $item -Name 'AgentEvents'
            $outcome = $(if ((Get-ProofValue -InputObject $item -Name 'Stage' -Default '') -eq 'drained') { 'door de keten gekomen' } else { 'niet door de keten gekomen' })
            $lines.Add("- $(Get-ProofValue -InputObject $item -Name 'ComputerName' -Default '-') ($outcome): $(Get-ProofValue -InputObject $events -Name 'Header' -Default '-').")
            $lines.Add('')
            $lines.Add('```text')
            foreach ($row in @(Get-ProofValue -InputObject $events -Name 'Rows' -Default @())) {
                $lines.Add([string] $row)
            }
            $lines.Add('```')
            $lines.Add('')
        }
    }
    $lockerHosts = @($hosts | Where-Object { $null -ne (Get-ProofValue -InputObject $_ -Name 'AppLocker') })
    if ($lockerHosts.Count -gt 0) {
        $lines.Add(
            'AppLocker in de VM na de herstart (alleen lezen): het beleid in het register, de stappen van de eerste start (first-boot.json), elke gebeurtenis 8001 (beleid toegepast) uit de hele geschiedenis van het logboek ' +
            'met de tijd ten opzichte van het begin van de eerste start, de aantallen 8001 tot en met 8007 sinds deze opstart (seconden ten opzichte van het opstarten) en de meest voorkomende paden van wat is geblokkeerd of in audit zou zijn geblokkeerd. ' +
            'Een nul bij 8002 of 8004 zegt niets over handhaving: AppLocker legt die alleen vast voor een student, niet voor SYSTEM. ' +
            'Het signaal volgens de eigenaar van het image zijn het aantal en de tijden van 8001 rond de stap apply-profile (snelle VM''s: twee, kort na elkaar; trage: geen). De duur van het aanmaken van de VM staat erbij:')
        $lines.Add('')
        foreach ($item in $lockerHosts) {
            $locker = Get-ProofValue -InputObject $item -Name 'AppLocker'
            $lines.Add(
                "- $(Get-ProofValue -InputObject $item -Name 'ComputerName' -Default '-') ($(Get-ProofValue -InputObject $item -Name 'VmSize' -Default '-'), " +
                "VM aanmaken $(Format-ProofSeconds -Seconds (Get-ProofValue -InputObject $item -Name 'CreateSeconds')) s): $(Get-ProofValue -InputObject $locker -Name 'Header' -Default '-').")
            $lines.Add('')
            $lines.Add('```text')
            foreach ($row in @(Get-ProofValue -InputObject $locker -Name 'Rows' -Default @())) {
                $lines.Add([string] $row)
            }
            $lines.Add('```')
            $lines.Add('')
        }
    }
    $recoveryHosts = @($hosts | Where-Object { $null -ne (Get-ProofValue -InputObject $_ -Name 'Recovery') })
    if ($recoveryHosts.Count -gt 0) {
        $lines.Add(
            'Herstelproef voor een host die na de herstart geen hartslag geeft of een mislukte controle van vóór de herstart houdt (een meting, geen onderdeel van het oordeel): eerst de dienst van de boot loader ' +
            'herstarten en, is de host dan niet weer Available zonder mislukte controle, de VM nog een keer herstarten:')
        $lines.Add('')
        foreach ($item in $recoveryHosts) {
            $recovery = Get-ProofValue -InputObject $item -Name 'Recovery'
            $service = [string] (Get-ProofValue -InputObject $recovery -Name 'Service' -Default '')
            $vm = [string] (Get-ProofValue -InputObject $recovery -Name 'Vm' -Default '')
            $lines.Add(
                "- $(Get-ProofValue -InputObject $item -Name 'ComputerName' -Default '-'): de dienst herstarten: $(if ($service) { $service } else { 'niet gedaan' })" +
                $(if ($vm) { "; de VM nog een keer herstarten: $vm" } else { '' }) + '.')
        }
        $lines.Add('')
    }
    $languageHosts = @($hosts | Where-Object { Get-ProofValue -InputObject $_ -Name 'Language' })
    if ($languageHosts.Count -gt 0) {
        $constructLabels = [ordered]@{
            clmstrmethod = 'methode op een tekst'
            clmdatemethod = 'methode op een datum'
            clmregexstatic = 'statische methode van [regex]'
            clmenvstatic = 'statisch lid van [System.Environment]'
            clmfilestatic = 'statische methode van [System.IO.File]'
            clmprocstatic = 'statische methode van [System.Diagnostics.Process]'
            clmnewobject = 'New-Object met een .NET-type'
            clmaddtype = 'Add-Type'
        }
        $lines.Add('PowerShell in de VM na de herstart (een eigen Run Command, per host; wat een script mag dat de proef daar draait):')
        $lines.Add('')
        foreach ($item in $languageHosts) {
            $facts = Get-ProofValue -InputObject $item -Name 'Language'
            $allowed = @()
            $refused = @()
            foreach ($key in @($constructLabels.Keys)) {
                if (-not $facts.Contains($key)) {
                    continue
                }
                if ($facts[$key] -ceq 'ok') {
                    $allowed += $constructLabels[$key]
                }
                else {
                    $refused += "$($constructLabels[$key]) ($($facts[$key] -replace '^refused-', ''))"
                }
            }
            $parts = [System.Collections.Generic.List[string]]::new()
            $parts.Add("dit script draait in $($facts['clmthis'])")
            if ($facts.Contains('clmfresh')) {
                $parts.Add("een nieuwe sessie van powershell.exe krijgt $($facts['clmfresh'])")
            }
            $parts.Add("toegestaan: $(if ($allowed.Count -gt 0) { $allowed -join ', ' } else { 'niets van de geteste onderdelen' })")
            $parts.Add("geweigerd: $(if ($refused.Count -gt 0) { $refused -join '; ' } else { 'niets van de geteste onderdelen' })")
            foreach ($pair in @(
                @('clmfileown', 'powershell.exe -File op een eigen ongetekend script', 'clmfileownerr'),
                @('clmfileprobe', 'powershell.exe -File C:\RISE\probe.ps1', 'clmfileprobeerr'),
                @('clmcallprobe', 'de probe met de call-operator', 'clmcallprobeerr'))) {
                if ($facts.Contains($pair[0])) {
                    $parts.Add("$($pair[1]): $($facts[$pair[0]])" + $(if ($facts.Contains($pair[2])) { " (eerste foutregel $($facts[$pair[2]]))" } else { '' }))
                }
            }
            $lines.Add("- $(Get-ProofValue -InputObject $item -Name 'ComputerName' -Default '-'): $($parts -join '; ').")
        }
        $lines.Add('')
    }
    foreach ($ciLine in @(Format-ProofAvdCiLines -Ci (Get-ProofValue -InputObject $Avd -Name 'CiSigners') -Soak (Get-ProofValue -InputObject $Avd -Name 'CiSoak'))) {
        $lines.Add($ciLine)
    }
    $devices = @(Get-ProofValue -InputObject $Avd -Name 'LeftBehindDevices' -Default @())
    $possible = @(Get-ProofValue -InputObject $Avd -Name 'PossibleDevices' -Default @())
    if ($devices.Count -gt 0 -or $possible.Count -gt 0) {
        $text = 'Achtergebleven in Microsoft Entra:'
        if ($devices.Count -gt 0) {
            $text += " $($devices.Count) apparaat-object(en) met de weergavenaam $($devices -join ', ')."
        }
        if ($possible.Count -gt 0) {
            $text += " Mogelijk ook $($possible.Count) met de weergavenaam $($possible -join ', '): de koppeling is daar niet bevestigd, maar de extensie is wel gestart."
        }
        $text += ' Een groep verwijderen haalt ze niet weg en de pipeline-identiteit heeft geen Graph-rechten. ' +
            'Opruimen kan met Cloud Device Administrator, of met een app met Device.ReadWrite.All.'
        $lines.Add($text)
        $lines.Add('')
    }
    $lines.Add(
        'Niet getoond door deze proef: inloggen door een student (de rollen Desktop Virtualization User op de application group en ' +
        'Virtual Machine User Login op de VM''s kan de pipeline-identiteit niet toewijzen), en een netwerk van een klant.')
    $lines.Add('')
    foreach ($note in @(Get-ProofValue -InputObject $Avd -Name 'Notes' -Default @())) {
        $lines.Add("- $note")
    }
    if (@(Get-ProofValue -InputObject $Avd -Name 'Notes' -Default @()).Count -gt 0) {
        $lines.Add('')
    }
    return @($lines)
}

function Format-ProofAvdCiLines {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Ci,

        [AllowNull()]
        [object] $Soak
    )

    # The audit events of App Control, for the owner of the allow list of the image. With scope platform (the platform
    # components AVD, the VM agent and the extension handlers) the JSON of image/tools/Get-AppControlAuditSigners.ps1 is
    # shown (publishers, certificate authorities, TBS hashes, file names and versions; no path of the VM that is not under
    # one of those folders, no computer name, no raw XML). With scope all the events and that JSON are only in the sealed
    # artifact: the run of a public repository shows counts.
    if ($null -eq $Ci) {
        return @()
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $status = [string] (Get-ProofValue -InputObject $Ci -Name 'Status' -Default 'not-run')
    $header = Get-ProofValue -InputObject $Ci -Name 'Header'
    $selected = Get-ProofValue -InputObject $Ci -Name 'Selected'
    $all = ([string] (Get-ProofValue -InputObject $Ci -Name 'Scope' -Default 'platform') -eq 'all')
    $lines.Add($(if ($all) { '### Code Integrity (audit): alle gebeurtenissen van de host' } else { '### Code Integrity (audit): de onderdelen van AVD en Azure' }))
    $lines.Add('')
    if ($all) {
        $factLines = @(Get-ProofValue -InputObject $Ci -Name 'FactLines' -Default @())
        if ($factLines.Count -gt 0) {
            $lines.Add('```text')
            foreach ($factLine in $factLines) {
                $lines.Add([string] $factLine)
            }
            $lines.Add('```')
            $lines.Add('')
        }
    }
    if ($null -ne $Soak) {
        $sinceRestart = Get-ProofValue -InputObject $Soak -Name 'SinceRestart'
        $lines.Add(
            "De host was bij het ophalen $(Get-ProofValue -InputObject $Soak -Name 'Registered' -Default '?') minuten geregistreerd " +
            "(gevraagd: $(Get-ProofValue -InputObject $Soak -Name 'Requested' -Default '?'))" +
            $(if ($null -ne $sinceRestart) { " en $sinceRestart minuten na de herstart" } else { '' }) + '.')
        $lines.Add('')
    }
    $seen = ''
    if (-not $all -and $null -ne $selected) {
        $folders = @(Get-ProofValue -InputObject $selected -Name 'Directories' -Default @())
        $signatures = @(Get-ProofValue -InputObject $selected -Name 'Signatures' -Default @())
        $installers = [string] (Get-ProofValue -InputObject $selected -Name 'Installers' -Default '?')
        $signedFiles = [string] (Get-ProofValue -InputObject $selected -Name 'SignedFiles' -Default '?')
        $signedFound = [string] (Get-ProofValue -InputObject $selected -Name 'SignedFound' -Default '?')
        $azure = [string] (Get-ProofValue -InputObject $selected -Name 'Azure' -Default '?')
        $seen = "De VM las $(Get-ProofValue -InputObject $selected -Name 'Source' -Default '?') gebeurtenissen 3076, 3077 en 3089 van Code Integrity; " +
            "$(Get-ProofValue -InputObject $selected -Name 'Files' -Default '?') daarvan (3076 en 3077) gingen over een bestand. Bij $(Get-ProofValue -InputObject $selected -Name 'Hits' -Default '?') van die " +
            'gebeurtenissen stond in de tekst (het bestand zelf of het proces dat het laadde) een pad in een map van de AVD-agent (\Microsoft RDInfra\ of \DeployAgent\)' +
            $(if ($azure -ne '?') { ", bij $azure een pad in een map van de VM-agent of de extensies van Azure (\WindowsAzure\ of \Packages\Plugins\). " } else { '. ' }) +
            $(if ($folders.Count -gt 0) { "De mappen waar de bestanden in staan (aantal en de eerste twee mappen van het pad, de meeste eerst): $($folders -join ', '). " } else { '' }) +
            $(if ($installers -ne '?') { "Over de installatiebestanden die de proef zelf ophaalt (door Microsoft ondertekend, geen onderdeel van Windows; map \Temp\rise-avd\) gingen $installers gebeurtenissen. " } else { '' }) +
            $(if ($signedFiles -ne '?' -and $signedFiles -ne '0') { "Op schijf staan onder de AVD-mappen $signedFound bestanden (.exe, .dll, .sys), waarvan er $signedFiles zijn gelezen (alle programma's en per map hoogstens 40 bibliotheken); hun handtekening (aantal, status, naam van de CA die het certificaat uitgaf, naam op het certificaat, map van het eerste bestand): $($signatures -join '; '). " } else { '' }) +
            $(if ([bool] (Get-ProofValue -InputObject $selected -Name 'SignatureCut' -Default $false)) { 'Het lezen van de handtekeningen is na 90 seconden afgebroken: de aantallen gaan alleen over de bestanden die tot dan toe zijn gelezen. ' } else { '' })
    }
    switch ($status) {
        'ok' {
            $chunks = [int] (Get-ProofValue -InputObject $Ci -Name 'Chunks' -Default 0)
            $chunkChars = [int] (Get-ProofValue -InputObject $Ci -Name 'ChunkChars' -Default 3000)
            $lines.Add(
                $seen + "Van een host zijn $(Get-ProofValue -InputObject $header -Name 'Kept' -Default '?') gebeurtenissen opgehaald " +
                "(na groeperen en ontdubbelen: $(Get-ProofValue -InputObject $header -Name 'Unique' -Default '?') groepen; $chunks stuk(ken) van hoogstens $chunkChars tekens; lengte en SHA-256 gecontroleerd) " +
                'en door image/tools/Get-AppControlAuditSigners.ps1 omgezet in kandidaat-ondertekenaars. Een mens kiest wat in platform-signers.json komt.' +
                $(if ($all -and [bool] (Get-ProofValue -InputObject $header -Name 'Truncated' -Default $false)) {
                        ' De export paste niet in wat deze run kon ophalen en is ingekort: de oudste groepen zijn bewaard, de nieuwste ontbreken.'
                    } else { '' }))
        }
        'empty' {
            $lines.Add($(if ($all) {
                        'Het logboek had geen enkele gebeurtenis 3076, 3077 of 3089.'
                    }
                    else {
                        $seen + 'Geen enkele gebeurtenis ging over een onderdeel van AVD of Azure. Of de toegestane lijst liet die onderdelen al toe, ' +
                        'of de gebeurtenissen staan niet in het logboek (het logboek was te klein, of de lijst staat niet in auditmodus).'
                    }))
        }
        default {
            $lines.Add($seen + "De gebeurtenissen zijn niet (helemaal) opgehaald (toestand: $status).")
        }
    }
    if ($all -and (Get-ProofValue -InputObject $Ci -Name 'SealedFile' -Default '')) {
        $lines.Add('')
        $lines.Add('De gebeurtenissen en, als de tool slaagde, haar JSON staan versleuteld in het artifact van deze run. Het blijft een dag staan en alleen de houder van de privesleutel kan het lezen.')
    }
    $lines.Add('')
    foreach ($note in @(Get-ProofValue -InputObject $Ci -Name 'Notes' -Default @())) {
        $lines.Add("- $note")
    }
    if (@(Get-ProofValue -InputObject $Ci -Name 'Notes' -Default @()).Count -gt 0) {
        $lines.Add('')
    }
    $json = [string] (Get-ProofValue -InputObject $Ci -Name 'Json' -Default '')
    if ($json) {
        $pretty = $json
        try {
            $document = $json | ConvertFrom-Json
            $candidates = @($document.candidates | Where-Object { $null -ne $_ })
            $unsigned = @($document.unsigned | Where-Object { $null -ne $_ })
            $lines.Add("De tool vond $($candidates.Count) kandidaat-ondertekenaar(s) en $($unsigned.Count) bestand(en) zonder bruikbare handtekening.")
            $lines.Add('')
            $pretty = ($document | ConvertTo-Json -Depth 50)
        }
        catch {
            $pretty = $json
        }
        if ($all) {
            return @($lines)
        }
        if ($pretty.Length -gt 400000) {
            $pretty = $pretty.Substring(0, 400000)
            $lines.Add('De lijst is ingekort op 400000 tekens.')
            $lines.Add('')
        }
        $lines.Add('<details><summary>De JSON van de tool</summary>')
        $lines.Add('')
        $lines.Add('```json')
        $lines.Add($pretty)
        $lines.Add('```')
        $lines.Add('')
        $lines.Add('</details>')
        $lines.Add('')
    }
    return @($lines)
}

function Format-ProofSummary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $State
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('# RISE-proef: VM''s maken uit eisen')
    $lines.Add('')
    $ready = [int] $State.ReadyVms
    $required = [int] $State.RequiredVms
    $verdict = if ($State.Passed) { 'GESLAAGD' } else { 'NIET GESLAAGD' }
    $lines.Add(
        "**Uitkomst: $verdict.** $ready van de $required gevraagde VM's stonden klaar " +
        "na $(@($State.Rounds).Count) ronde(n). Geraamde kosten: hoogstens " +
        "$($State.EstimatedCost.ToString('0.00', [System.Globalization.CultureInfo]::InvariantCulture)) USD " +
        "(voorzichtig geraamd tegen het tarief van Windows-compute; de VM's tellen tot het opruimen klaar was).")
    $lines.Add('')
    $lines.Add('## Eisen en netwerken')
    $lines.Add('')
    $lines.Add('- Per VM: 4 vCPU en 16 GiB geheugen, geen GPU. Geen maat, regio of zone is opgegeven.')
    $stateImage = [string] (Get-ProofValue -InputObject $State -Name 'Image' -Default '')
    if ($stateImage) {
        $lines.Add(
            "- Image: $stateImage. Of een VM SCSI of NVMe krijgt, volgt uit de image en de maat; " +
            'niemand kiest dat.')
        $stateProfile = [string] (Get-ProofValue -InputObject $State -Name 'RiseProfile' -Default '')
        if ($stateImage -like 'gallery:*') {
            $lines.Add(
                $(if ($stateProfile) {
                    "- Profiel in de userData van elke VM: $stateProfile (geen pakketten, geen apps, geen sites). " +
                    'De eerste start van het image hoort daarmee de lockdown toe te passen; de uitkomst staat per host hieronder.'
                }
                else {
                    '- Geen profiel meegegeven: een RISE-image past zijn lockdown dan niet toe (de eerste start eindigt met ' +
                    'profile-missing en de firewall blijft open). Dit is een nulmeting zonder lockdown.'
                }))
        }
    }
    $lines.Add(
        "- Aangewezen testnetwerken (een subnet per regio): $(@($State.RegionsUsed).Count) regio's: " +
        ($State.RegionsUsed -join ', ') + '.')
    if (@($State.RegionsDropped).Count -gt 0) {
        $lines.Add(
            '- Niet gebruikt, omdat het beleid ze niet toestaat: ' +
            ($State.RegionsDropped -join ', ') + '.')
    }
    $lines.Add(
        $(if ($State.InjectQuota) {
            "- Gespeeld probleem: de catalogus claimde $($State.InjectedVCpus) vCPU quota meer per regio dan er is."
        }
        else {
            '- Er is geen probleem gespeeld.'
        }))
    $lines.Add('')

    foreach ($round in @($State.Rounds)) {
        $lines.Add("## Ronde $($round.Number)")
        $lines.Add('')
        $lines.Add(
            "Plan: $($round.PlanOutcome); $($round.PlanTotalVms) VM's gepland voor " +
            "$($round.RequiredVms) gevraagde; verwachte prijs " +
            "$($round.PlanCost.ToString('0.00', [System.Globalization.CultureInfo]::InvariantCulture)) $($round.Currency).")
        $lines.Add('')
        $lines.Add(
            $(if (Test-ProofCheapestFirst -Results @($round.Results)) {
                "De VM's staan in de volgorde waarin RISE ze aanvroeg: de goedkoopste eerst. De uurprijs staat in $($round.Currency)."
            }
            else {
                "Let op: de VM's zijn niet aangevraagd van goedkoop naar duur. De uurprijs staat in $($round.Currency)."
            }))
        $lines.Add('')
        $withController = @($round.Results | Where-Object {
            [string] (Get-ProofValue -InputObject $_ -Name 'DiskController' -Default '')
        })
        if ($withController.Count -gt 0) {
            $scsi = @($withController | Where-Object { $_.DiskController -eq 'SCSI' })
            $nvme = @($withController | Where-Object { $_.DiskController -eq 'NVMe' })
            $scsiReady = @($scsi | Where-Object { $_.Status -eq 'geslaagd' }).Count
            $nvmeReady = @($nvme | Where-Object { $_.Status -eq 'geslaagd' }).Count
            $lines.Add(
                "Schijfcontrollers, bepaald door de image en de maat: SCSI $($scsi.Count) VM's " +
                "($scsiReady geslaagd), NVMe $($nvme.Count) VM's ($nvmeReady geslaagd).")
            $lines.Add('')
        }
        $lines.Add('| VM | Regio | Zone | Maat | Schijfcontroller | Uurprijs | Uitkomst | Seconden | Foutklasse | Foutcode |')
        $lines.Add('|---|---|---|---|---|---|---|---|---|---|')
        foreach ($result in @($round.Results)) {
            $zone = if ($result.Zone -eq 'none') { 'geen' } else { $result.Zone }
            $price = ([decimal] $result.PricePerHour).ToString('0.0000', [System.Globalization.CultureInfo]::InvariantCulture)
            $controller = [string] (Get-ProofValue -InputObject $result -Name 'DiskController' -Default '')
            if (-not $controller) {
                $controller = '-'
            }
            $lines.Add(
                "| $($result.Name) | $($result.Region) | $zone | $($result.VmSize) | $controller | $price | " +
                "$($result.Status) | $(Format-ProofSeconds -Seconds $result.Seconds) | " +
                "$($result.Class) | $($result.Code) |")
        }
        $lines.Add('')
        if (@($round.Exclusions).Count -gt 0) {
            $lines.Add('Vastgelegd als beperking in de catalogus voor de volgende ronde:')
            foreach ($exclusion in @($round.Exclusions)) {
                $zone = if ($exclusion.Zone -eq 'none') { 'alle zones' } else { "zone $($exclusion.Zone)" }
                $lines.Add("- $($exclusion.VmSize) in $($exclusion.Region) ($zone)")
            }
            $lines.Add('')
        }
    }

    $lines.Add('## Beleidstest')
    $lines.Add('')
    $lines.Add($State.PolicyTest)
    $lines.Add('')
    $avd = Get-ProofValue -InputObject $State -Name 'Avd'
    if ($null -ne $avd) {
        foreach ($line in @(Format-ProofAvdLines -Avd $avd)) {
            $lines.Add($line)
        }
    }
    $lines.Add('## Opruimen')
    $lines.Add('')
    $lines.Add($State.Cleanup)
    $lines.Add('')
    if (@($State.Notes).Count -gt 0) {
        $lines.Add('## Opmerkingen')
        $lines.Add('')
        foreach ($note in @($State.Notes)) {
            $lines.Add("- $note")
        }
        $lines.Add('')
    }
    return ($lines -join "`n")
}

function ConvertTo-ProofTagArguments {
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Tags
    )

    return @(
        $Tags.Keys |
            Sort-Object |
            ForEach-Object { '{0}={1}' -f $_, $Tags[$_] }
    )
}

function Get-ProofTags {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RunTag,

        [Parameter(Mandatory)]
        [string] $DeleteAfter
    )

    return [ordered]@{
        'rise-owner' = 'rise'
        workload = 'rise'
        'rise-purpose' = 'proof-vm'
        'rise-run' = $RunTag
        'delete-after' = $DeleteAfter
    }
}

function New-ProofResult {
    param(
        [Parameter(Mandatory)]
        [object] $Vm,

        [Parameter(Mandatory)]
        [string] $Status,

        [AllowNull()]
        [object] $Seconds,

        [AllowNull()]
        [object] $Failure,

        [bool] $PolicyNamed = $false
    )

    return [pscustomobject]@{
        Name = $Vm.Name
        Region = $Vm.Region
        Zone = $Vm.Zone
        VmSize = $Vm.VmSize
        ResourceGroup = $Vm.ResourceGroup
        DiskController = [string] (Get-ProofValue -InputObject $Vm -Name 'DiskController' -Default '')
        PricePerHour = [decimal] $Vm.PricePerHour
        ConservativePricePerHour = (Get-ProofValue -InputObject $Vm -Name 'ConservativePricePerHour')
        Status = $Status
        Seconds = $Seconds
        Class = $(if ($null -ne $Failure) { $Failure.Class } else { '' })
        Code = $(if ($null -ne $Failure) { $Failure.Code } else { '' })
        PolicyNamed = $PolicyNamed
    }
}

function Assert-ProofAccess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [switch] $Avd,

        [scriptblock] $PermissionReader = {
            param($Id)
            Get-RiseEffectivePermissions -SubscriptionId $Id -AllowFailure
        }
    )

    # In a subscription that a managing tenant reaches through Azure Lighthouse
    # the role assignment of this identity cannot be read back from that
    # tenant. The first call of the identity itself shows whether it works.
    $permissions = & $PermissionReader $SubscriptionId
    $items = @(Get-ProofValue -InputObject $permissions -Name 'Items')
    $required = @(
        'Microsoft.Resources/subscriptions/resourceGroups/write',
        'Microsoft.Resources/subscriptions/resourceGroups/delete',
        'Microsoft.Resources/deployments/write',
        'Microsoft.Compute/virtualMachines/write',
        'Microsoft.Network/virtualNetworks/write',
        'Microsoft.Network/virtualNetworks/subnets/write',
        'Microsoft.Network/virtualNetworks/subnets/join/action',
        'Microsoft.Network/networkSecurityGroups/write',
        'Microsoft.Network/networkInterfaces/write'
    )
    if ($Avd) {
        # The AVD phase: host pool objects, outbound access, the Entra login
        # extension and the run command that installs the agent. No action
        # here writes a role assignment or touches Entra: the identity has neither.
        $required += @(
            'Microsoft.DesktopVirtualization/hostPools/write',
            'Microsoft.DesktopVirtualization/hostPools/delete',
            'Microsoft.DesktopVirtualization/hostPools/retrieveRegistrationToken/action',
            'Microsoft.DesktopVirtualization/hostPools/sessionHosts/write',
            'Microsoft.DesktopVirtualization/hostPools/sessionHosts/delete',
            'Microsoft.DesktopVirtualization/applicationGroups/write',
            'Microsoft.DesktopVirtualization/applicationGroups/delete',
            'Microsoft.DesktopVirtualization/workspaces/write',
            'Microsoft.DesktopVirtualization/workspaces/delete',
            'Microsoft.Network/publicIPAddresses/write',
            'Microsoft.Network/natGateways/write',
            'Microsoft.Compute/virtualMachines/extensions/write',
            'Microsoft.Compute/virtualMachines/runCommands/write',
            'Microsoft.Compute/virtualMachines/runCommands/delete',
            'Microsoft.Compute/virtualMachines/restart/action'
        )
    }
    $missing = @(
        $required | Where-Object {
            -not (
                [bool] (Get-ProofValue -InputObject $permissions -Name 'Success') -and
                (Test-RiseActionAllowed -RequiredAction $_ -Permissions $items)
            )
        }
    )
    if ($missing.Count -gt 0) {
        throw 'De pipeline-identiteit heeft niet de rechten om resource groups, netwerken en VM''s te maken en weer te verwijderen. Controleer de roltoewijzing Contributor van de proof-identiteit. In een subscription dat via Azure Lighthouse wordt beheerd, is die toewijzing vanuit de beherende tenant niet terug te lezen.'
    }
}

function Get-ProofAllowedLocations {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [string] $AssignmentName = 'rise-allowed-locations'
    )

    $assignment = Invoke-RiseAzJson `
        -Arguments @(
            'policy', 'assignment', 'show',
            '--name', $AssignmentName,
            '--output', 'json'
        ) `
        -SubscriptionId $SubscriptionId `
        -AllowFailure
    if (-not $assignment.Success) {
        throw 'Het beleid met de toegestane regio''s is niet te lezen. De installatie moet eerst klaar zijn.'
    }
    $parameters = Get-ProofValue -InputObject $assignment.Data -Name 'parameters'
    $list = Get-ProofValue -InputObject (
        Get-ProofValue -InputObject $parameters -Name 'allowedLocations'
    ) -Name 'value'
    $names = @(
        @($list) |
            ForEach-Object { ([string] $_).Trim().ToLowerInvariant() } |
            Where-Object { $_ } |
            Sort-Object -Unique
    )
    if ($names.Count -eq 0) {
        throw 'Het beleid noemt geen toegestane regio''s.'
    }
    return $names
}

function Get-ProofErrorCode {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    # Azure names a refusal by code, for example "(RequestDisallowedByPolicy)",
    # "Code: InvalidTemplate" or "code":"ResourceOperationFailure" in a JSON
    # error. Only those codes are safe to put in a public log; the rest of the
    # text can hold names and IDs. Up to four distinct codes, in order.
    $codes = [System.Collections.Generic.List[string]]::new()
    if (-not [string]::IsNullOrWhiteSpace($Text)) {
        foreach ($pattern in @(
            '\(([A-Z][A-Za-z0-9]{5,60})\)',
            'Code:\s*([A-Z][A-Za-z0-9]{5,60})',
            '\\*"code\\*"\s*:\s*\\*"([A-Z][A-Za-z0-9]{5,60})'
        )) {
            foreach ($match in [regex]::Matches($Text, $pattern)) {
                $code = $match.Groups[1].Value
                if (-not $codes.Contains($code)) {
                    $codes.Add($code)
                }
            }
        }
    }
    return (@($codes | Select-Object -First 4) -join '>')
}

function Get-ProofFailureReason {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $class = Get-ProofFailureClass -Text $Text
    if ($class.Class -ne 'unknown') {
        return "$($class.Class) ($($class.Code))"
    }
    if ($class.Code) {
        return "code $($class.Code)"
    }
    return 'reden onbekend'
}

function Invoke-ProofNetworkStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Step,

        [Parameter(Mandatory)]
        [string[]] $Arguments,

        [Parameter(Mandatory)]
        [string] $SubscriptionId
    )

    $result = Invoke-RiseAz `
        -Arguments $Arguments `
        -SubscriptionId $SubscriptionId `
        -TimeoutSeconds 300 `
        -AllowFailure
    if (-not $result.Success) {
        throw "Netwerkstap '$Step' mislukte: $(Get-ProofFailureReason -Text $result.FailureText)."
    }
}

function New-ProofNetwork {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Item,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Tags
    )

    # Test network of the proof: a resource group, a virtual network with one
    # subnet and an NSG with the default rules only. No public address anywhere.
    # The name carries the run, so it never exists yet: `az group create` would
    # otherwise retag a group that belongs to someone else.
    $existing = Invoke-RiseAz `
        -Arguments @('group', 'exists', '--name', $Item.ResourceGroup, '--output', 'tsv') `
        -SubscriptionId $SubscriptionId `
        -AllowFailure
    if (-not $existing.Success -or $existing.Output.Trim() -ne 'false') {
        throw 'De resource group bestaat al of de controle erop mislukte; de proef maakt hem niet aan.'
    }
    $tagArguments = ConvertTo-ProofTagArguments -Tags $Tags
    Invoke-ProofNetworkStep `
        -Step 'group create' `
        -Arguments (@(
            'group', 'create',
            '--name', $Item.ResourceGroup,
            '--location', $Item.Region,
            '--tags'
        ) + $tagArguments + @('--output', 'none')) `
        -SubscriptionId $SubscriptionId
    Invoke-ProofNetworkStep `
        -Step 'nsg create' `
        -Arguments (@(
            'network', 'nsg', 'create',
            '--resource-group', $Item.ResourceGroup,
            '--name', $Item.Nsg,
            '--location', $Item.Region,
            '--tags'
        ) + $tagArguments + @('--output', 'none')) `
        -SubscriptionId $SubscriptionId
    # The NSG goes on the subnet in the same request: a landing zone refuses a
    # subnet without an NSG (policy Deny-Subnet-Without-Nsg), so a later
    # update would never be reached.
    Invoke-ProofNetworkStep `
        -Step 'vnet create' `
        -Arguments (@(
            'network', 'vnet', 'create',
            '--resource-group', $Item.ResourceGroup,
            '--name', $Item.VirtualNetwork,
            '--location', $Item.Region,
            '--address-prefixes', $Item.AddressSpace,
            '--subnet-name', $Item.Subnet,
            '--subnet-prefixes', $Item.SubnetPrefix,
            '--network-security-group', $Item.Nsg,
            '--tags'
        ) + $tagArguments + @('--output', 'none')) `
        -SubscriptionId $SubscriptionId
}

function Invoke-ProofVmRound {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object[]] $Vms,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [Parameter(Mandatory)]
        [string] $TemplatePath,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Tags,

        [Parameter(Mandatory)]
        [string] $Password,

        [ValidatePattern('^$|^r[0-9]{1,14}a[0-9]{1,3}$')]
        [string] $ComputerNameRunTag = '',

        [switch] $SystemAssignedIdentity,

        [ValidatePattern('^$|^[A-Za-z0-9+/]+={0,2}\z')]
        [ValidateLength(0, 87384)]
        [string] $UserData = '',

        [ValidateRange(0.005, 120)]
        [double] $TimeoutMinutes = 25,

        [ValidateRange(0, 300)]
        [int] $PollSeconds = 20
    )

    # One ARM deployment per VM, started without waiting, so that a refusal
    # of one VM never blocks another. The result per VM comes from Azure.
    $results = [System.Collections.Generic.List[object]]::new()
    $pending = [System.Collections.Generic.List[object]]::new()
    foreach ($vm in $Vms) {
        # The password is an argument of its own and not a key of this hashtable: the publication scan reads
        # an assignment to a name like password as a secret, also when the value is a variable.
        $parameterSet = @{ Vm = $vm; Tags = $Tags }
        if ($ComputerNameRunTag) {
            $parameterSet['ComputerName'] = Get-ProofComputerName -RunTag $ComputerNameRunTag -VmName $vm.Name
        }
        if ($SystemAssignedIdentity) {
            $parameterSet['SystemAssignedIdentity'] = $true
        }
        if ($UserData) {
            $parameterSet['UserData'] = $UserData
        }
        $parametersJson = New-ProofVmParametersJson -Password $Password @parameterSet
        $parameterArgument = New-RiseJsonArgument -Json $parametersJson
        $submitted = [datetime]::UtcNow
        $submit = Invoke-RiseAz `
            -Arguments @(
                'deployment', 'group', 'create',
                '--resource-group', $vm.ResourceGroup,
                '--name', $vm.Name,
                '--template-file', $TemplatePath,
                '--parameters', $parameterArgument,
                '--no-wait',
                '--output', 'none'
            ) `
            -SubscriptionId $SubscriptionId `
            -AllowFailure `
            -TimeoutSeconds 180
        if ($submit.Success) {
            $pending.Add([pscustomobject]@{ Vm = $vm; Submitted = $submitted })
        }
        else {
            $failureText = [string] $submit.FailureText
            $results.Add((New-ProofResult `
                -Vm $vm `
                -Status 'mislukt' `
                -Seconds 0 `
                -Failure (Get-ProofFailureClass -Text $failureText) `
                -PolicyNamed ($failureText -match 'rise-allowed-locations')))
        }
    }

    $deadline = [datetime]::UtcNow.AddMinutes($TimeoutMinutes)
    while ($pending.Count -gt 0 -and [datetime]::UtcNow -lt $deadline) {
        Start-Sleep -Seconds $PollSeconds
        foreach ($group in @(
            $pending | ForEach-Object { $_.Vm.ResourceGroup } | Sort-Object -Unique
        )) {
            $list = Invoke-RiseAzJson `
                -Arguments @(
                    'deployment', 'group', 'list',
                    '--resource-group', $group,
                    '--output', 'json'
                ) `
                -SubscriptionId $SubscriptionId `
                -AllowFailure
            if (-not $list.Success) {
                continue
            }
            foreach ($deployment in @($list.Data)) {
                $name = [string] (Get-ProofValue -InputObject $deployment -Name 'name' -Default '')
                $entry = @($pending | Where-Object {
                    $_.Vm.ResourceGroup -eq $group -and $_.Vm.Name -eq $name
                }) | Select-Object -First 1
                if ($null -eq $entry) {
                    continue
                }
                $properties = Get-ProofValue -InputObject $deployment -Name 'properties'
                $state = [string] (Get-ProofValue -InputObject $properties -Name 'provisioningState' -Default '')
                if ($state -notin @('Succeeded', 'Failed', 'Canceled')) {
                    continue
                }
                $seconds = ([datetime]::UtcNow - $entry.Submitted).TotalSeconds
                $duration = [string] (Get-ProofValue -InputObject $properties -Name 'duration' -Default '')
                if ($duration) {
                    try {
                        $seconds = [System.Xml.XmlConvert]::ToTimeSpan($duration).TotalSeconds
                    }
                    catch {
                        $seconds = ([datetime]::UtcNow - $entry.Submitted).TotalSeconds
                    }
                }
                if ($state -eq 'Succeeded') {
                    $results.Add((New-ProofResult `
                        -Vm $entry.Vm -Status 'geslaagd' -Seconds $seconds -Failure $null))
                }
                else {
                    $errorText = ConvertTo-Json `
                        -InputObject (Get-ProofValue -InputObject $properties -Name 'error') `
                        -Depth 12 `
                        -Compress
                    # The list of deployments holds only the top of the error
                    # ("the resource operation failed"). The reason, for example
                    # ZonalAllocationFailed, is in the operations of the deployment.
                    $operations = Invoke-RiseAzJson `
                        -Arguments @(
                            'deployment', 'operation', 'group', 'list',
                            '--resource-group', $group,
                            '--name', $name,
                            '--output', 'json'
                        ) `
                        -SubscriptionId $SubscriptionId `
                        -AllowFailure
                    if ($operations.Success) {
                        $failedMessages = @(
                            @($operations.Data) |
                                Where-Object {
                                    [string] (Get-ProofValue -InputObject (
                                        Get-ProofValue -InputObject $_ -Name 'properties') -Name 'provisioningState' -Default '') -eq 'Failed'
                                } |
                                ForEach-Object {
                                    Get-ProofValue -InputObject (
                                        Get-ProofValue -InputObject $_ -Name 'properties') -Name 'statusMessage'
                                }
                        )
                        if ($failedMessages.Count -gt 0) {
                            $errorText = "$errorText " + (ConvertTo-Json `
                                -InputObject $failedMessages `
                                -Depth 12 `
                                -Compress)
                        }
                    }
                    $results.Add((New-ProofResult `
                        -Vm $entry.Vm `
                        -Status 'mislukt' `
                        -Seconds $seconds `
                        -Failure (Get-ProofFailureClass -Text $errorText) `
                        -PolicyNamed ($errorText -match 'rise-allowed-locations')))
                }
                [void] $pending.Remove($entry)
            }
        }
    }
    foreach ($entry in @($pending)) {
        $results.Add((New-ProofResult `
            -Vm $entry.Vm `
            -Status 'mislukt' `
            -Seconds (([datetime]::UtcNow - $entry.Submitted).TotalSeconds) `
            -Failure ([pscustomobject]@{ Class = 'timeout'; Code = 'tijdslimiet' })))
    }
    return @($results | Sort-Object Name)
}

function Invoke-ProofRounds {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateRange(1, 14)]
        [int] $RequiredVms,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [Parameter(Mandatory)]
        [scriptblock] $Collect,

        [Parameter(Mandatory)]
        [scriptblock] $Plan,

        [Parameter(Mandatory)]
        [scriptblock] $RunVms,

        [switch] $InjectQuotaFailure,

        [ValidateRange(1, 400)]
        [int] $InjectedVCpus = 20,

        [ValidateRange(1, 5)]
        [int] $MaxRounds = 3,

        [ValidateRange(1, 20)]
        [int] $MaxTotalVms = 20,

        [ValidateRange(0, 5)]
        [int] $ReservedVms = 1,

        [ValidateRange(1, 240)]
        [double] $MaxMinutes = 45,

        [decimal] $MaxPlanCost = 8
    )

    # The loop of the proof: collect, plan, create, read the refusals, record
    # them, plan again for what is missing. $Collect, $Plan and $RunVms do the
    # work that touches Azure or the planner. A VM whose outcome is unknown
    # (a time limit) counts as alive: it may still appear. ReservedVms keeps
    # room for the VM that the policy test may still create.
    $rounds = [System.Collections.Generic.List[object]]::new()
    $notes = [System.Collections.Generic.List[string]]::new()
    $exclusions = [System.Collections.Generic.List[object]]::new()
    $subscription = $SubscriptionId.Trim().ToLowerInvariant()
    $started = [datetime]::UtcNow
    $ready = 0
    $unknown = 0
    $planned = 0
    $costSoFar = [decimal] 0
    $fatal = $false
    for ($number = 1; $number -le $MaxRounds -and $ready -lt $RequiredVms; $number++) {
        if ($number -gt 1 -and ([datetime]::UtcNow - $started).TotalMinutes -gt $MaxMinutes) {
            $notes.Add("Ronde ${number}: de tijd voor nieuwe rondes is op ($MaxMinutes minuten); de proef stopt.")
            break
        }
        $catalog = [string] (& $Collect $number)
        foreach ($exclusion in $exclusions) {
            $path = Join-Path $catalog (Join-Path $subscription (Join-Path $exclusion.Region 'skus.json'))
            if (Test-Path -LiteralPath $path -PathType Leaf) {
                [void] (Add-ProofCatalogExclusion `
                    -SkusPath $path `
                    -Region $exclusion.Region `
                    -VmSize $exclusion.VmSize `
                    -Zone $exclusion.Zone)
            }
        }
        $inject = $InjectQuotaFailure -and $number -eq 1
        if ($inject) {
            $rows = 0
            foreach ($file in @(Get-ChildItem -LiteralPath $catalog -Recurse -Filter 'usages.json' -File)) {
                $rows += Set-ProofQuotaOverstatement -UsagesPath $file.FullName -ExtraVCpus $InjectedVCpus
            }
            $notes.Add(
                "Ronde 1: in de catalogus staat $InjectedVCpus vCPU quota meer per regio dan er is ($rows rijen aangepast).")
        }

        $need = $RequiredVms - $ready
        $share = if ($inject) { 0.75 } else { 0.6 }
        $proofPlan = ConvertFrom-ProofPlan `
            -PlanJson ([string] (& $Plan $number $need $catalog $share)) `
            -StartIndex $planned
        $round = [pscustomobject]@{
            Number = $number
            RequiredVms = $need
            PlanOutcome = $proofPlan.Outcome
            PlanTotalVms = $proofPlan.TotalVms
            PlanCost = $proofPlan.ExpectedCost
            Currency = $proofPlan.Currency
            StartedUtc = [datetime]::UtcNow
            Results = @()
            Exclusions = @()
        }
        $rounds.Add($round)
        if ($proofPlan.Outcome -ieq 'infeasible' -or $proofPlan.Vms.Count -eq 0) {
            $notes.Add("Ronde ${number}: het plan vindt geen verdeling die past; de proef stopt.")
            break
        }
        if ($ready + $unknown + $proofPlan.Vms.Count + $ReservedVms -gt $MaxTotalVms) {
            $notes.Add("Ronde ${number}: het plan zou boven de grens van $MaxTotalVms VM's uitkomen (geslaagde en onbekende VM's en de ruimte voor de beleidstest meegeteld); de proef stopt.")
            break
        }
        # The guard counts the conservative cost (the rate of Windows compute) when
        # the plan has one that is higher than the expected cost.
        $planCost = $proofPlan.ExpectedCost
        if ($null -ne $proofPlan.ConservativeCost -and $proofPlan.ConservativeCost -gt $planCost) {
            $planCost = $proofPlan.ConservativeCost
        }
        if ($costSoFar + $planCost -gt $MaxPlanCost) {
            $notes.Add("Ronde ${number}: de geraamde prijs van alle plannen samen ligt boven de grens van de proef; de proef stopt.")
            break
        }

        $planned += $proofPlan.Vms.Count
        $costSoFar += $planCost
        Set-ProofAcceleratedNetworking -Catalog $catalog -Subscription $subscription -Vms $proofPlan.Vms
        $results = @(& $RunVms $proofPlan.Vms)
        $round.Results = $results
        $ready += @($results | Where-Object { $_.Status -eq 'geslaagd' }).Count
        $unknown += @($results | Where-Object { $_.Class -eq 'timeout' }).Count

        $roundExclusions = [System.Collections.Generic.List[object]]::new()
        foreach ($result in @($results | Where-Object { $_.Status -ne 'geslaagd' })) {
            if ($result.Class -in @('policy', 'authorization', 'marketplace')) {
                $fatal = $true
            }
            $exclusion = Get-ProofExclusion `
                -Class $result.Class `
                -Region $result.Region `
                -VmSize $result.VmSize `
                -Zone $result.Zone
            if ($null -ne $exclusion -and -not @($exclusions | Where-Object {
                $_.Region -eq $exclusion.Region -and
                $_.VmSize -eq $exclusion.VmSize -and
                $_.Zone -eq $exclusion.Zone
            })) {
                $exclusions.Add($exclusion)
                $roundExclusions.Add($exclusion)
            }
        }
        $round.Exclusions = @($roundExclusions)
        if ($fatal) {
            $notes.Add("Ronde ${number}: een weigering door beleid, rechten of de voorwaarden van de image kan RISE niet omzeilen; de proef stopt.")
            break
        }
        if ($ready -lt $RequiredVms -and
            $roundExclusions.Count -eq 0 -and
            @($results | Where-Object { $_.Status -eq 'geslaagd' }).Count -eq 0) {
            $notes.Add("Ronde ${number}: geen VM geslaagd en geen nieuwe beperking te leren; een nieuwe ronde zou hetzelfde plan geven.")
            break
        }
    }
    if ($ready -lt $RequiredVms -and $rounds.Count -ge $MaxRounds) {
        $notes.Add("De proef stopte na $MaxRounds rondes met $ready van de $RequiredVms VM's.")
    }

    return [pscustomobject]@{
        Rounds = @($rounds)
        ReadyVms = $ready
        PlannedVms = $planned
        Exclusions = @($exclusions)
        Notes = @($notes)
        Fatal = $fatal
    }
}

function Invoke-ProofPolicyTest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [Parameter(Mandatory)]
        [string[]] $AllowedLocations,

        [Parameter(Mandatory)]
        [string] $RunTag,

        [Parameter(Mandatory)]
        [string] $TemplatePath,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Tags,

        [Parameter(Mandatory)]
        [string] $Password,

        [Parameter(Mandatory)]
        [string] $Image,

        [ValidateRange(0, 300)]
        [int] $PollSeconds = 15
    )

    # P-13: a tagged VM in a region outside the list of the policy. Azure must
    # refuse it before it allocates anything.
    $groups = [System.Collections.Generic.List[string]]::new()
    $outcome = [pscustomobject]@{
        Verdict = 'overgeslagen'
        Region = ''
        Class = ''
        Code = ''
        Groups = @()
        Detail = 'Er was geen regio buiten de lijst met een bruikbaar testnetwerk.'
    }
    # `az account list-locations` takes no --subscription, which every call of
    # this proof carries, so the list comes from the locations API.
    $locations = Invoke-RiseAzJson `
        -Arguments @(
            'rest', '--method', 'get',
            '--url', "https://management.azure.com/subscriptions/$SubscriptionId/locations?api-version=2022-12-01",
            '--output', 'json'
        ) `
        -SubscriptionId $SubscriptionId `
        -AllowFailure
    if (-not $locations.Success) {
        $outcome.Detail = 'De lijst met regio''s van Azure was niet te lezen.'
        return $outcome
    }
    $allowed = @($AllowedLocations | ForEach-Object { $_.ToLowerInvariant() })
    $candidates = @(
        @(Get-ProofValue -InputObject $locations.Data -Name 'value' -Default @()) |
            Where-Object {
                [string] (Get-ProofValue -InputObject (
                    Get-ProofValue -InputObject $_ -Name 'metadata') -Name 'regionType' -Default '') -eq 'Physical' -and
                [string] (Get-ProofValue -InputObject $_ -Name 'name' -Default '') -notin $allowed
            } |
            Sort-Object `
                @{ Expression = {
                    if ([string] (Get-ProofValue -InputObject (
                        Get-ProofValue -InputObject $_ -Name 'metadata') -Name 'geographyGroup' -Default '') -eq 'US') { 0 } else { 1 }
                } }, `
                @{ Expression = { [string] (Get-ProofValue -InputObject $_ -Name 'name' -Default '') } } |
            Select-Object -First 3
    )
    foreach ($candidate in $candidates) {
        $region = [string] (Get-ProofValue -InputObject $candidate -Name 'name')
        $item = @(Get-ProofLayout `
            -Regions @($region) `
            -SubscriptionId $SubscriptionId `
            -RunTag $RunTag `
            -AddressBase '10.201')[0]
        $groups.Add($item.ResourceGroup)
        try {
            New-ProofNetwork `
                -Item $item `
                -SubscriptionId $SubscriptionId `
                -Tags $Tags
        }
        catch {
            continue
        }
        $vm = [pscustomobject]@{
            Index = 0
            Name = 'riseproof-policy'
            Region = $region
            Zone = 'none'
            VmSize = 'Standard_D2s_v5'
            Family = ''
            VCpus = 2
            SubnetId = $item.SubnetId
            ResourceGroup = $item.ResourceGroup
            Image = $Image
            DiskController = 'SCSI'
            PricePerHour = [decimal] 0
        }
        $result = @(Invoke-ProofVmRound `
            -Vms @($vm) `
            -SubscriptionId $SubscriptionId `
            -TemplatePath $TemplatePath `
            -Tags $Tags `
            -Password $Password `
            -TimeoutMinutes 10 `
            -PollSeconds $PollSeconds)[0]
        $outcome.Region = $region
        $outcome.Class = $result.Class
        $outcome.Code = $result.Code
        if ($result.Status -eq 'geslaagd') {
            $outcome.Verdict = 'toegestaan'
            $outcome.Detail = "Een VM met de tag workload=rise kwam in $region, buiten de lijst van het beleid. Het beleid werkt niet zoals bedoeld."
        }
        elseif ($result.Class -eq 'policy' -and $result.PolicyNamed) {
            $outcome.Verdict = 'geweigerd'
            $outcome.Detail = "Een VM met de tag workload=rise in $region, buiten de lijst van het beleid, is geweigerd door het beleid rise-allowed-locations ($($result.Code))."
        }
        elseif ($result.Class -eq 'policy') {
            $outcome.Verdict = 'onbeslist'
            $outcome.Detail = "De aanvraag in $region is door een ander beleid dan rise-allowed-locations geweigerd; het beleid van de proef is daarmee niet beproefd."
        }
        else {
            $outcome.Verdict = 'onbeslist'
            $outcome.Detail = "De aanvraag in $region mislukte om een andere reden (klasse $($result.Class)); het beleid is daarmee niet beproefd."
        }
        break
    }
    $outcome.Groups = @($groups)
    return $outcome
}

function Get-ProofAvdApiVersion {
    [CmdletBinding()]
    param()

    # The latest stable API of Microsoft.DesktopVirtualization on 24 December 2026
    # (az provider show lists 2026-04-16 next to previews up to 2026-09-01-preview).
    return '2026-04-16'
}

function Invoke-ProofAvdRest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('get', 'put', 'patch', 'post', 'delete')]
        [string] $Method,

        [Parameter(Mandatory)]
        [ValidatePattern('^/subscriptions/[^?& ]+$')]
        [string] $ResourceId,

        [Parameter(Mandatory)]
        [ValidatePattern('^[0-9]{4}-[0-9]{2}-[0-9]{2}(-preview)?$')]
        [string] $ApiVersion,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [string[]] $QueryParameters = @(),

        [AllowNull()]
        [object] $Body = $null,

        [ValidateRange(0, 3600)]
        [int] $TimeoutSeconds = 180,

        [ValidateRange(1, 6)]
        [int] $Attempts = 3,

        [ValidateRange(0, 300)]
        [int] $RetrySeconds = 10
    )

    # One REST call through az rest, with a bounded retry on throttling and on
    # transient errors only. The answer can hold a secret (a registration token), so
    # this function never prints and never puts the answer in an error: the caller
    # takes what it needs from Data. Query parameters go through --uri-parameters,
    # because a & in a URL breaks az.cmd on Windows. A body goes through a file.
    $result = $null
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        $arguments = @(
            'rest',
            '--method', $Method,
            '--url', "https://management.azure.com$ResourceId",
            '--uri-parameters', "api-version=$ApiVersion"
        ) + @($QueryParameters)
        if ($null -ne $Body) {
            $arguments += @(
                '--body',
                (New-RiseJsonArgument -Json (ConvertTo-Json -InputObject $Body -Depth 12 -Compress))
            )
        }
        try {
            $raw = Invoke-RiseAz `
                -Arguments $arguments `
                -SubscriptionId $SubscriptionId `
                -AllowFailure `
                -TimeoutSeconds $TimeoutSeconds
            $data = $null
            if ($raw.Success -and -not [string]::IsNullOrWhiteSpace($raw.Output)) {
                try {
                    $data = ConvertFrom-RiseJson -Json $raw.Output
                }
                catch {
                    $data = $null
                }
            }
            $result = [pscustomobject]@{
                Success = $raw.Success
                Data = $data
                NotFound = $raw.NotFound
                FailureText = $raw.FailureText
            }
        }
        catch {
            # The call ran into its time limit: treat it like a transient error.
            $result = [pscustomobject]@{
                Success = $false
                Data = $null
                NotFound = $false
                FailureText = 'OperationTimedOut'
            }
        }
        finally {
            # The body can hold a token: the file goes as soon as az has read it.
            if ($null -ne $Body) {
                Remove-RiseJsonArgumentFiles
            }
        }
        if ($result.Success) {
            break
        }
        $class = (Get-ProofFailureClass -Text $result.FailureText).Class
        if ($class -notin @('throttled', 'transient') -or $attempt -eq $Attempts) {
            break
        }
        if ($RetrySeconds -gt 0) {
            Start-Sleep -Seconds ($RetrySeconds * $attempt)
        }
    }
    return $result
}

function Remove-ProofAvdObjects {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [ValidateRange(0, 300)]
        [int] $PollSeconds = 10,

        [ValidateRange(1, 30)]
        [int] $VerifyAttempts = 12
    )

    # Takes the AVD objects of one group down in the order that Microsoft Learn
    # prescribes (delete a host pool): revoke the registration token, delete the
    # workspace (that drops the reference to the application group), delete the
    # application group, then delete the host pool with force, which unregisters
    # the session hosts and leaves the VMs alone. The caller deletes the group
    # afterwards; a group delete alone can hit "host pool has children" and fail.
    # It never throws: an error here must not stop the group delete that follows.
    $api = Get-ProofAvdApiVersion
    $failed = [System.Collections.Generic.List[string]]::new()
    $list = Invoke-RiseAzJson `
        -Arguments @('resource', 'list', '--resource-group', $ResourceGroup, '--output', 'json') `
        -SubscriptionId $SubscriptionId `
        -AllowFailure
    if (-not $list.Success) {
        return [pscustomobject]@{
            Success = [bool] $list.NotFound
            Found = 0
            Remaining = 0
            TokenRevoked = $false
            Failed = @()
        }
    }
    $objects = @(
        @($list.Data) | Where-Object {
            [string] (Get-ProofValue -InputObject $_ -Name 'type' -Default '') -like 'Microsoft.DesktopVirtualization/*'
        }
    )
    $idsOfType = {
        param($Type)
        @(
            $objects |
                Where-Object { [string] (Get-ProofValue -InputObject $_ -Name 'type' -Default '') -ieq $Type } |
                ForEach-Object { [string] (Get-ProofValue -InputObject $_ -Name 'id' -Default '') } |
                Where-Object { $_ }
        )
    }
    $pools = @(& $idsOfType 'Microsoft.DesktopVirtualization/hostPools')
    $revoked = $pools.Count -eq 0
    foreach ($pool in $pools) {
        $revoke = Invoke-ProofAvdRest `
            -Method patch -ResourceId $pool -ApiVersion $api -SubscriptionId $SubscriptionId `
            -Body @{ properties = @{ registrationInfo = @{ registrationTokenOperation = 'Delete' } } } `
            -RetrySeconds $PollSeconds
        $revoked = $revoke.Success
    }
    foreach ($step in @(
        @{ Type = 'Microsoft.DesktopVirtualization/workspaces'; Query = @() },
        @{ Type = 'Microsoft.DesktopVirtualization/applicationGroups'; Query = @() },
        @{ Type = 'Microsoft.DesktopVirtualization/hostPools'; Query = @('force=true') }
    )) {
        foreach ($id in @(& $idsOfType $step.Type)) {
            $delete = Invoke-ProofAvdRest `
                -Method delete -ResourceId $id -ApiVersion $api -SubscriptionId $SubscriptionId `
                -QueryParameters $step.Query -RetrySeconds $PollSeconds
            if (-not $delete.Success -and -not $delete.NotFound) {
                $failed.Add($step.Type.Split('/')[-1])
            }
        }
    }

    $remaining = $objects.Count
    for ($attempt = 1; $attempt -le $VerifyAttempts -and $objects.Count -gt 0; $attempt++) {
        $again = Invoke-RiseAzJson `
            -Arguments @('resource', 'list', '--resource-group', $ResourceGroup, '--output', 'json') `
            -SubscriptionId $SubscriptionId `
            -AllowFailure
        if ($again.Success) {
            $remaining = @(
                @($again.Data) | Where-Object {
                    [string] (Get-ProofValue -InputObject $_ -Name 'type' -Default '') -like 'Microsoft.DesktopVirtualization/*'
                }
            ).Count
        }
        elseif ($again.NotFound) {
            $remaining = 0
        }
        if ($remaining -eq 0) {
            break
        }
        if ($PollSeconds -gt 0) {
            Start-Sleep -Seconds $PollSeconds
        }
    }
    return [pscustomobject]@{
        Success = ($remaining -eq 0 -and $failed.Count -eq 0)
        Found = $objects.Count
        Remaining = $remaining
        TokenRevoked = $revoked
        Failed = @($failed | Sort-Object -Unique)
    }
}

function Remove-ProofGroups {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]] $Names,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [string] $RunTag = '',

        [ValidateRange(0.005, 120)]
        [double] $TimeoutMinutes = 20,

        [ValidateRange(0, 300)]
        [int] $PollSeconds = 15
    )

    # Deletes only groups that carry the RISE tags of this proof, and with
    # -RunTag only the groups of that run. A group that cannot be read counts
    # as failed: absence must be confirmed, never assumed.
    # The groups with AVD objects come last: their ordered teardown takes minutes,
    # and the deletion of every other group (VMs, disks, NAT gateways) is already
    # asked for by then. A cancelled run has little time.
    $requested = [System.Collections.Generic.List[string]]::new()
    $skipped = [System.Collections.Generic.List[string]]::new()
    $failed = [System.Collections.Generic.List[string]]::new()
    $avdIncomplete = [System.Collections.Generic.List[string]]::new()
    $unique = @($Names | Where-Object { $_ } | Sort-Object -Unique)
    $inOrder = @(@($unique | Where-Object { $_ -notlike 'rg-riseproof-*-avd' }) + @($unique | Where-Object { $_ -like 'rg-riseproof-*-avd' }))
    foreach ($name in $inOrder) {
        if ($name -notlike 'rg-riseproof-*') {
            $skipped.Add($name)
            continue
        }
        $show = Invoke-RiseAzJson `
            -Arguments @('group', 'show', '--name', $name, '--output', 'json') `
            -SubscriptionId $SubscriptionId `
            -AllowFailure
        if (-not $show.Success) {
            if (-not $show.NotFound) {
                $failed.Add($name)
            }
            continue
        }
        $tags = Get-ProofValue -InputObject $show.Data -Name 'tags'
        if ((Get-ProofValue -InputObject $tags -Name 'rise-owner') -ne 'rise' -or
            (Get-ProofValue -InputObject $tags -Name 'rise-purpose') -ne 'proof-vm' -or
            ($RunTag -and (Get-ProofValue -InputObject $tags -Name 'rise-run') -ne $RunTag)) {
            $skipped.Add($name)
            continue
        }
        if ($name -like 'rg-riseproof-*-avd') {
            $avdOutcome = Remove-ProofAvdObjects `
                -ResourceGroup $name `
                -SubscriptionId $SubscriptionId `
                -PollSeconds $PollSeconds
            if (-not $avdOutcome.Success) {
                $avdIncomplete.Add($name)
            }
        }
        $delete = Invoke-RiseAz `
            -Arguments @('group', 'delete', '--name', $name, '--yes', '--no-wait') `
            -SubscriptionId $SubscriptionId `
            -AllowFailure `
            -TimeoutSeconds 120
        if ($delete.Success) {
            $requested.Add($name)
        }
        else {
            $failed.Add($name)
        }
    }

    $remaining = [System.Collections.Generic.List[string]]::new($requested)
    $deadline = [datetime]::UtcNow.AddMinutes($TimeoutMinutes)
    while ($remaining.Count -gt 0 -and [datetime]::UtcNow -lt $deadline) {
        foreach ($name in @($remaining)) {
            $exists = Invoke-RiseAz `
                -Arguments @('group', 'exists', '--name', $name, '--output', 'tsv') `
                -SubscriptionId $SubscriptionId `
                -AllowFailure
            if ($exists.Success -and $exists.Output.Trim() -eq 'false') {
                [void] $remaining.Remove($name)
            }
        }
        if ($remaining.Count -gt 0) {
            Start-Sleep -Seconds $PollSeconds
        }
    }
    return [pscustomobject]@{
        Requested = @($requested)
        Remaining = @($remaining)
        Skipped = @($skipped)
        Failed = @($failed)
        AvdIncomplete = @($avdIncomplete)
    }
}

function Get-ProofExpiredGroups {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [Parameter(Mandatory)]
        [datetime] $TodayUtc,

        [string] $ExcludeRunTag = ''
    )

    # A group of an earlier run of this proof: it has the RISE tags and a
    # rise-run tag, and its delete-after is today or earlier. The image
    # proofs have no rise-run tag, so they never match.
    $list = Invoke-RiseAzJson `
        -Arguments @(
            'group', 'list',
            '--tag', 'rise-purpose=proof-vm',
            '--output', 'json'
        ) `
        -SubscriptionId $SubscriptionId `
        -AllowFailure
    if (-not $list.Success) {
        throw 'De resource groups van eerdere proeven zijn niet te lezen.'
    }
    $expired = foreach ($group in @($list.Data)) {
        $name = [string] (Get-ProofValue -InputObject $group -Name 'name' -Default '')
        $tags = Get-ProofValue -InputObject $group -Name 'tags'
        $text = [string] (Get-ProofValue -InputObject $tags -Name 'delete-after' -Default '')
        $run = [string] (Get-ProofValue -InputObject $tags -Name 'rise-run' -Default '')
        $date = [datetime]::MinValue
        if ($name -like 'rg-riseproof-*' -and
            $run -and
            $run -ne $ExcludeRunTag -and
            (Get-ProofValue -InputObject $tags -Name 'rise-owner') -eq 'rise' -and
            [datetime]::TryParseExact(
                $text,
                'yyyy-MM-dd',
                [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::AssumeUniversal,
                [ref] $date) -and
            $date.Date -le $TodayUtc.Date) {
            $name
        }
    }
    return @($expired)
}

function Get-ProofRunGroups {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [Parameter(Mandatory)]
        [string] $RunTag
    )

    $list = Invoke-RiseAzJson `
        -Arguments @(
            'group', 'list',
            '--tag', "rise-run=$RunTag",
            '--output', 'json'
        ) `
        -SubscriptionId $SubscriptionId `
        -AllowFailure
    if (-not $list.Success) {
        throw 'De resource groups van deze run zijn niet te lezen.'
    }
    return @(
        @($list.Data) |
            ForEach-Object { [string] (Get-ProofValue -InputObject $_ -Name 'name' -Default '') } |
            Where-Object { $_ -like 'rg-riseproof-*' }
    )
}

function Get-ProofCostEstimate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Rounds,

        [Parameter(Mandatory)]
        [datetime] $EndUtc
    )

    # A VM that was created costs its hourly price from the start of its round
    # until the end given by the caller (the proof gives the end of the
    # cleanup, so the estimate is an upper bound). A refused VM costs nothing.
    # The price is the conservative one (the rate of Windows compute) when the plan
    # has it and it is higher: whether a Windows 11 VM with the licence type
    # Windows_Client pays the Windows meter is not settled in the documentation.
    # [math]::Max(0, 0.08) picks the integer overload and returns 0, so the
    # hours are clamped with a comparison.
    $total = [decimal] 0
    foreach ($round in $Rounds) {
        $hours = ($EndUtc - $round.StartedUtc).TotalHours
        if ($hours -lt 0) {
            $hours = 0
        }
        foreach ($result in @($round.Results)) {
            if ($result.Status -eq 'geslaagd') {
                $price = [decimal] $result.PricePerHour
                $conservative = Get-ProofValue -InputObject $result -Name 'ConservativePricePerHour'
                if ($null -ne $conservative -and [decimal] $conservative -gt $price) {
                    $price = [decimal] $conservative
                }
                $total += $price * [decimal] $hours
            }
        }
    }
    return [math]::Round($total, 2)
}

Export-ModuleMember -Function @(
    'Add-ProofCatalogExclusion',
    'Add-ProofImageRegions',
    'Assert-ProofAccess',
    'Assert-ProofImageTrustedLaunch',
    'Assert-ProofRegionPartition',
    'ConvertFrom-ProofPlan',
    'ConvertTo-ProofImageReference',
    'ConvertTo-ProofTagArguments',
    'Format-ProofAvdLines',
    'Format-ProofAvdCiLines',
    'Format-ProofSummary',
    'Get-ProofAllowedLocations',
    'Get-ProofAvdApiVersion',
    'Get-ProofAvdTcpTargets',
    'Get-ProofComputerName',
    'Get-ProofCostEstimate',
    'Get-ProofExclusion',
    'Get-ProofExpiredGroups',
    'Get-ProofFailureClass',
    'Get-ProofFailureReason',
    'Get-ProofGalleryParts',
    'Get-ProofImageRegions',
    'Get-ProofLayout',
    'Get-ProofMaskCommand',
    'Get-ProofRegionList',
    'Get-ProofRunGroups',
    'Get-ProofTags',
    'Get-ProofValue',
    'Invoke-ProofAvdRest',
    'Invoke-ProofPolicyTest',
    'Invoke-ProofRounds',
    'Invoke-ProofVmRound',
    'New-ProofNetwork',
    'New-ProofPassword',
    'New-ProofRequirementsJson',
    'New-ProofRiseProfileUserData',
    'New-ProofSubnetsJson',
    'New-ProofVmParametersJson',
    'Register-ProofSecretMask',
    'Remove-ProofAvdObjects',
    'Remove-ProofGroups',
    'Resolve-ProofGalleryVersion',
    'Resolve-ProofImage',
    'Set-ProofQuotaOverstatement',
    'Test-ProofImageInput'
)
