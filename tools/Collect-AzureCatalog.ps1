<#
.SYNOPSIS
Reads the Azure data that rise-plan needs, and saves it as files. Read-only.

.DESCRIPTION
Two ways to start it:

1. With -SubnetFile (the normal way). The file lists the subnets that a person
   designates (rise-plan --subnets). The script reads each subnet from Azure:
   the region follows from the location of its virtual network, and the
   addresses in use from the usages of that network. From the same answer it
   reads the intake: the state of the subnet, its delegations, the number of
   custom DNS servers and the number of peerings that are not connected or
   not in sync (counts and service names only). It then collects the
   catalog of every subscription and region that the subnets need. A person
   never types a region.
2. With -SubscriptionId and -Regions, to look at a subscription without
   designated subnets.

It saves, in the layout that `rise-plan --catalog-dir` reads:

  <OutputDirectory>\subnets.json                           region, addresses and intake of the designated subnets (mode 1)
  <OutputDirectory>\images.json                            the disk controllers of the designated images (-ImageReference); absent without it
  <OutputDirectory>\<subscriptionId>\<region>\skus.json    VM sizes, zones and the restrictions of the subscription
  <OutputDirectory>\<subscriptionId>\<region>\usages.json  vCPU quota: the regional total and one row per VM family
  <OutputDirectory>\prices\<region>.json                   hourly retail prices of VM sizes (public API, no sign-in)
  <OutputDirectory>\collected.json                         the pairs of subscription and region, and the prices, that are finished

The script writes only into a folder that is new, empty, or holds the output of an
earlier run (its incomplete.txt or collected.json). It first removes what that earlier
run left (subnets.json, images.json, collected.json, prices\ and the subscription folders), so that
nothing of an older run can mix with this one. Use one output folder per run; two runs
at the same time in one folder are not supported. While it runs,
<OutputDirectory>\incomplete.txt exists. rise-plan refuses a folder with that file.

The script only sends GET requests. It never calls `az login` or
`az account set`: the subscription is always passed with --subscription.
The output belongs to subscriptions, so it must stay outside the repository.

.PARAMETER SubnetFile
The JSON file with the designated subnets (an array, or { "subnets": [...] }).
Only the resourceId of every item is used.

.PARAMETER SubscriptionId
Mode 2: the subscription whose restrictions and quota are read.

.PARAMETER Regions
Mode 2: one or more regions, for example swedencentral or "Sweden Central".

.PARAMETER OutputDirectory
A folder outside the repository.

.PARAMETER ImageReference
The images that the VMs will run, as a marketplace URN (publisher:offer:sku:version,
for example MicrosoftWindowsDesktop:windows-11:win11-25h2-ent:latest) or as the
resource ID of a gallery image VERSION (.../images/<definition>/versions/<version>).
The script reads the features of every image from Azure and saves the disk controllers
(SCSI, NVMe) that the image supports. A feature of a gallery image definition can start
at a later version (startsAtVersion); an older version does not get it, so that it is
never taken as NVMe. For a gallery image it also saves the regions where the version
has a finished replica: a VM can only start there. A person never
says whether an image supports NVMe: the image decides which VM sizes it can run
(rise-plan refuses that field in the requirements). The order is kept and is the order
of preference: when more than one image fits a size, the first one is used. Without
-ImageReference rise-plan assumes SCSI only. The log shows a marketplace URN and never
the ID of a gallery image. A gallery image needs a version: the replicas belong to a
version, and `latest` could change between the plan and the VM.

.PARAMETER SkipPrices
Leaves out the retail prices (rise-plan cannot select without prices).

.EXAMPLE
pwsh -File tools\Collect-AzureCatalog.ps1 -SubnetFile C:\work\subnets.json -OutputDirectory C:\work\catalog

.EXAMPLE
pwsh -File tools\Collect-AzureCatalog.ps1 -SubnetFile C:\work\subnets.json -OutputDirectory C:\work\catalog `
    -ImageReference MicrosoftWindowsDesktop:windows-11:win11-25h2-ent:latest

.EXAMPLE
pwsh -File tools\Collect-AzureCatalog.ps1 -SubscriptionId 00000000-0000-0000-0000-000000000000 `
    -Regions swedencentral,germanywestcentral -OutputDirectory C:\work\catalog
#>
[CmdletBinding(DefaultParameterSetName = 'Subnets')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Subnets')]
    [string]$SubnetFile,

    [Parameter(Mandatory, ParameterSetName = 'Explicit')]
    [ValidatePattern('^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$')]
    [string]$SubscriptionId,

    [Parameter(Mandatory, ParameterSetName = 'Explicit')]
    [string[]]$Regions,

    [Parameter(Mandatory)]
    [string]$OutputDirectory,

    [string[]]$ImageReference = @(),

    [switch]$SkipPrices
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$SkuApiVersion = '2021-07-01'
$UsageApiVersion = '2025-04-01'
$NetworkApiVersion = '2024-05-01'
$PriceApiVersion = '2023-01-01-preview'
# Only a recent version of the gallery API gives startsAtVersion.
$GalleryApiVersion = '2026-03-03'

# A marketplace URN, or the resource ID of a gallery image version.
$MarketplaceUrnPattern = '^(?<publisher>[A-Za-z0-9][A-Za-z0-9._-]{0,63}):(?<offer>[A-Za-z0-9][A-Za-z0-9._-]{0,63}):(?<sku>[A-Za-z0-9][A-Za-z0-9._-]{0,63}):(?<version>[A-Za-z0-9][A-Za-z0-9._-]{0,31})$'
$GalleryImagePattern = '(?i)^/subscriptions/(?<sub>[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})/resourceGroups/(?<rg>[^/]+)/providers/Microsoft\.Compute/galleries/(?<gallery>[^/]+)/images/(?<definition>[^/]+)/versions/(?<version>[0-9]+\.[0-9]+\.[0-9]+)$'

# The order is kept: when more than one image fits a size, the first one wins.
$seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
$references = @($ImageReference | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } |
    Where-Object { $_ -and $seen.Add($_) })
foreach ($reference in $references) {
    if ($reference -notmatch $MarketplaceUrnPattern -and $reference -notmatch $GalleryImagePattern) {
        # The value is not repeated: it may hold a subscription ID, and the log can be public.
        throw 'An -ImageReference is neither a marketplace URN (publisher:offer:sku:version) nor the resource ID of a gallery image version (.../images/<definition>/versions/<major.minor.patch>).'
    }
}

$repositoryRoot = [System.IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
$output = [System.IO.Path]::GetFullPath($OutputDirectory)
if ($output.TrimEnd('\') -eq $repositoryRoot.TrimEnd('\') -or
    $output.StartsWith($repositoryRoot.TrimEnd('\') + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "The output directory '$output' is inside the repository. The data belongs to a subscription and must not reach a public repository."
}

$utf8 = New-Object System.Text.UTF8Encoding($false)

# The script writes only into a folder that is new, empty, or holds the output of an
# earlier run (its marker or its manifest). It never wipes a folder with other content,
# and it never overwrites the subnet file that it reads.
if (Test-Path -LiteralPath $output) {
    $existing = @(Get-ChildItem -LiteralPath $output -Force)
    $earlierRun = (Test-Path -LiteralPath (Join-Path $output 'incomplete.txt')) -or
        (Test-Path -LiteralPath (Join-Path $output 'collected.json'))
    if ($existing.Count -gt 0 -and -not $earlierRun) {
        throw "The output directory '$output' is not empty and does not hold the output of an earlier run. Use a new or an empty folder."
    }
}

if ($PSCmdlet.ParameterSetName -eq 'Subnets') {
    $subnetPath = [System.IO.Path]::GetFullPath($SubnetFile)
    if ($subnetPath.StartsWith($output.TrimEnd('\') + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "The subnet file '$subnetPath' lies inside the output directory. Keep it outside, because the output directory is wiped and rewritten."
    }
}

function Save-Text([string]$Path, [string]$Text) {
    New-Item -ItemType Directory -Force (Split-Path -Parent $Path) | Out-Null
    [System.IO.File]::WriteAllText($Path, $Text, $utf8)
}

function Invoke-AzGet([string]$Url, [string]$Subscription, [string]$What) {
    # A transient failure of Azure Resource Manager must not end a long
    # collection; a permanent one only costs two short waits.
    $attempts = 3
    for ($attempt = 1; $attempt -le $attempts; $attempt++) {
        $file = [System.IO.Path]::GetTempFileName()
        try {
            # The URL is quoted on purpose: az is a .cmd file, and cmd.exe splits an
            # unquoted URL at every '&' (which would drop the $filter and return
            # the data of every region).
            & az rest --method get --subscription $Subscription --url ('"' + $Url + '"') --output-file $file --only-show-errors | Out-Null
            if ($LASTEXITCODE -eq 0) {
                return ([System.IO.File]::ReadAllText($file, $utf8) | ConvertFrom-Json -Depth 100)
            }
        }
        finally {
            Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
        }

        if ($attempt -lt $attempts) {
            Write-Host "az rest failed for the $What request (exit code $LASTEXITCODE); trying again in $(10 * $attempt) s."
            Start-Sleep -Seconds (10 * $attempt)
        }
    }

    throw "az rest failed for the $What request after $attempts attempts (exit code $LASTEXITCODE)."
}

function Invoke-AzShow([string[]]$Arguments, [string]$Subscription, [string]$What) {
    # For the images. The error text of az is not shown: it can hold the ID of a
    # gallery image, and the log can be public.
    $attempts = 3
    for ($attempt = 1; $attempt -le $attempts; $attempt++) {
        $lines = & az @Arguments --subscription $Subscription --only-show-errors --output json 2>$null
        if ($LASTEXITCODE -eq 0) {
            return ((@($lines | ForEach-Object { [string]$_ }) -join "`n") | ConvertFrom-Json -Depth 100)
        }

        if ($attempt -lt $attempts) {
            Write-Host "az failed for the $What request (exit code $LASTEXITCODE); trying again in $(10 * $attempt) s."
            Start-Sleep -Seconds (10 * $attempt)
        }
    }

    throw "az failed for the $What request after $attempts attempts (exit code $LASTEXITCODE)."
}

function Get-JsonValue([object]$Object, [string]$Name) {
    # A property of parsed JSON, or $null when it is absent (strict mode throws on a missing one).
    if ($null -eq $Object) { return $null }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function ConvertTo-RegionName([string]$Name) {
    # "West Europe" and "westeurope" are the same region.
    return (($Name -replace '\s', '').ToLowerInvariant())
}

function ConvertTo-ObjectList([object]$Value) {
    # A missing property is not a list of one empty item.
    if ($null -eq $Value) { return @() }
    return @($Value | Where-Object { $null -ne $_ })
}

function Get-SubnetIntake([object]$Network, [string]$SubnetName) {
    # What the same read of the virtual network says about the subnet and its network. It reads
    # and keeps only counts and service names: the DNS addresses and the peering names belong to the
    # customer. A missing state is not Succeeded: the planner then leaves the subnet out.
    $properties = Get-JsonValue $Network 'properties'
    $subnet = @(ConvertTo-ObjectList (Get-JsonValue $properties 'subnets') |
        Where-Object { [string](Get-JsonValue $_ 'name') -ieq $SubnetName })
    if ($subnet.Count -ne 1) {
        throw "The virtual network does not list the subnet exactly once."
    }

    $subnetProperties = Get-JsonValue $subnet[0] 'properties'
    $state = [string](Get-JsonValue $subnetProperties 'provisioningState')
    if ([string]::IsNullOrWhiteSpace($state)) { $state = 'Unknown' }

    $delegations = @()
    $rawDelegations = Get-JsonValue $subnetProperties 'delegations'
    if ($null -ne $rawDelegations) {
        # An empty or null item is still a delegation: it must not look like a subnet without one.
        $delegations = @(@($rawDelegations) | ForEach-Object {
            $name = if ($null -eq $_) { '' } else { [string](Get-JsonValue (Get-JsonValue $_ 'properties') 'serviceName') }
            if ([string]::IsNullOrWhiteSpace($name)) { 'unknown' } else { $name }
        })
    }

    # 'AzureProvidedDNS' stands for the DNS of Azure itself, not for a custom server.
    $dnsServers = @(ConvertTo-ObjectList (Get-JsonValue (Get-JsonValue $properties 'dhcpOptions') 'dnsServers') |
        Where-Object { [string]$_ -ine 'AzureProvidedDNS' })

    # A peering counts as healthy when it is Connected and, where Azure gives a sync level, fully in sync.
    $notInSync = @(ConvertTo-ObjectList (Get-JsonValue $properties 'virtualNetworkPeerings') | Where-Object {
        $peering = Get-JsonValue $_ 'properties'
        $syncLevel = Get-JsonValue $peering 'peeringSyncLevel'
        ([string](Get-JsonValue $peering 'peeringState') -ine 'Connected') -or
            ($null -ne $syncLevel -and [string]$syncLevel -ine 'FullyInSync')
    })

    return [ordered]@{
        provisioningState = $state
        delegations       = $delegations
        customDnsServers  = $dnsServers.Count
        peeringsNotInSync = $notInSync.Count
    }
}

function Get-ImageFacts([string]$Reference, [string]$Region, [string]$Subscription) {
    # The features of an image say which disk controllers (SCSI, NVMe) it supports.
    # They are saved as Azure gives them; rise-plan reads DiskControllerType and
    # DiskControllerTypes (the documentation of a compute gallery and the metadata
    # of a marketplace image use different names). A gallery image also has
    # regions: a VM can only start where its version has a finished replica.
    $regions = $null
    $rawFeatures = $null
    if ($Reference -match $MarketplaceUrnPattern) {
        Write-Host "[image] $Reference"
        $image = Invoke-AzShow @('vm', 'image', 'show', '--urn', $Reference, '--location', $Region) $Subscription 'marketplace image'
        $rawFeatures = Get-JsonValue $image 'features'
    }
    elseif ($Reference -match $GalleryImagePattern) {
        # The ID holds a subscription: it is never printed.
        $found = $Matches
        Write-Host '[image] gallery image'
        $group = @('--resource-group', $found['rg'], '--gallery-name', $found['gallery'], '--gallery-image-definition', $found['definition'])
        # 'az sig image-definition show' leaves out startsAtVersion, so the resource is read as it is.
        $definitionId = $Reference -replace '(?i)/versions/[^/]+$', ''
        $definition = Invoke-AzShow @('resource', 'show', '--ids', $definitionId, '--api-version', $GalleryApiVersion) $found['sub'] 'gallery image definition'
        $imageVersion = [version]$found['version']
        $rawFeatures = @(ConvertTo-ObjectList (Get-JsonValue (Get-JsonValue $definition 'properties') 'features') | Where-Object {
            $start = [string](Get-JsonValue $_ 'startsAtVersion')
            $first = $null
            if (-not $start) { return $true }
            if (-not [version]::TryParse($start, [ref]$first)) {
                throw "The gallery image definition gives a startsAtVersion that is not a version: '$start'."
            }

            if ($imageVersion -ge $first) { return $true }
            Write-Host "[image] $([string](Get-JsonValue $_ 'name')) starts at version $start and this version is older: left out"
            return $false
        })
        $version = Invoke-AzShow (@('sig', 'image-version', 'show') + $group +
            @('--gallery-image-version', $found['version'], '--expand', 'ReplicationStatus')) $found['sub'] 'gallery image version'

        $state = [string](Get-JsonValue $version 'provisioningState')
        if ($state -ne 'Succeeded') {
            throw "The gallery image version is not ready: its provisioning state is '$state'."
        }

        $targets = Get-JsonValue (Get-JsonValue $version 'publishingProfile') 'targetRegions'
        $names = @()
        if ($null -ne $targets) {
            $names = @(@($targets) | ForEach-Object { ConvertTo-RegionName ([string](Get-JsonValue $_ 'name')) } |
                Where-Object { $_ })
        }
        $summary = Get-JsonValue (Get-JsonValue $version 'replicationStatus') 'summary'
        if ($null -ne $summary) {
            # Azure says per region how far the replication is; only a finished one counts.
            $done = @(@($summary) | Where-Object { [string](Get-JsonValue $_ 'state') -ieq 'Completed' } |
                ForEach-Object { ConvertTo-RegionName ([string](Get-JsonValue $_ 'region')) })
            $names = @($names | Where-Object { $done -contains $_ })
        }

        $regions = @($names | Sort-Object -Unique)
        if ($regions.Count -eq 0) {
            throw 'The gallery image version has no region with a finished replica.'
        }

        Write-Host "[image] replicas in: $($regions -join ', ')"
    }
    else {
        throw 'An image reference is neither a marketplace URN nor the resource ID of a gallery image version.'
    }

    $features = @(ConvertTo-ObjectList $rawFeatures | ForEach-Object {
        [ordered]@{ name = [string]$_.name; value = [string]$_.value }
    })

    $facts = [ordered]@{ reference = $Reference; features = $features }
    if ($null -ne $regions) {
        $facts['regions'] = $regions
    }

    return $facts
}

function Invoke-PriceGet([string]$Url) {
    # The public Retail Prices API answers 429 now and then, certainly to the
    # shared addresses of a hosted runner. Wait and try again, longer each time
    # and at least as long as Retry-After says. Status 0 is a failed connection.
    # Any other client error is final.
    $delays = 5, 10, 20, 40, 60, 90, 120
    for ($attempt = 0; $attempt -le $delays.Count; $attempt++) {
        $status = 0
        $headers = $null
        $body = $null
        try {
            $body = Invoke-RestMethod -Method Get -Uri $Url -TimeoutSec 90 -SkipHttpErrorCheck `
                -StatusCodeVariable 'status' -ResponseHeadersVariable 'headers'
        }
        catch {
            $status = 0
        }

        if ($status -ge 200 -and $status -lt 300) {
            return $body
        }

        if (-not ($status -in 0, 408, 429 -or $status -ge 500)) {
            throw "The Retail Prices API answered with status $status."
        }

        if ($attempt -eq $delays.Count) {
            throw "The Retail Prices API still answered with status $status after $($delays.Count + 1) attempts."
        }

        $wait = $delays[$attempt]
        $retryAfter = 0
        $headerName = $null
        if ($null -ne $headers) {
            $headerName = $headers.Keys | Where-Object { $_ -ieq 'Retry-After' } | Select-Object -First 1
        }

        if ($headerName) {
            $headerValue = @($headers[$headerName]) | Select-Object -First 1
            if ([int]::TryParse([string]$headerValue, [ref]$retryAfter)) {
                $wait = [Math]::Min([Math]::Max($wait, $retryAfter), 300)
            }
        }

        Write-Host "The Retail Prices API answered with status $status; trying again in $wait s (attempt $($attempt + 2) of $($delays.Count + 1))."
        Start-Sleep -Seconds $wait
    }
}

function Read-SubnetIds([string]$Path) {
    # -NoEnumerate keeps an array of one subnet an array.
    $document = Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json -Depth 20 -NoEnumerate
    $items = if ($document -is [System.Array]) { $document }
             elseif ($document.PSObject.Properties.Name -contains 'subnets') { $document.subnets }
             else { throw "The subnet file must be an array or have a 'subnets' array." }
    foreach ($item in $items) {
        $id = [string]$item.resourceId
        if (-not ($id -match '(?i)^/subscriptions/(?<sub>[^/]+)/resourceGroups/(?<rg>[^/]+)/providers/Microsoft\.Network/virtualNetworks/(?<vnet>[^/]+)/subnets/(?<subnet>[^/]+)$')) {
            throw "'$id' is not a subnet resource ID."
        }

        [pscustomobject]@{
            ResourceId = $id
            Subscription = $Matches['sub'].ToLowerInvariant()
            ResourceGroup = $Matches['rg']
            VirtualNetwork = $Matches['vnet']
            Subnet = $Matches['subnet']
        }
    }
}

# What to collect: pairs of subscription and region.
$targets = New-Object System.Collections.Generic.List[object]
$facts = New-Object System.Collections.Generic.List[object]
if ($PSCmdlet.ParameterSetName -eq 'Subnets') {
    foreach ($subnet in (Read-SubnetIds $SubnetFile)) {
        Write-Host "[subnet] $($subnet.VirtualNetwork)/$($subnet.Subnet)"
        $base = "https://management.azure.com/subscriptions/$($subnet.Subscription)/resourceGroups/$($subnet.ResourceGroup)" +
            "/providers/Microsoft.Network/virtualNetworks/$($subnet.VirtualNetwork)"
        $network = Invoke-AzGet "${base}?api-version=$NetworkApiVersion" $subnet.Subscription 'virtual network'
        $known = @(ConvertTo-ObjectList (Get-JsonValue (Get-JsonValue $network 'properties') 'subnets') |
            ForEach-Object { [string](Get-JsonValue $_ 'name') })
        if ($known -notcontains $subnet.Subnet) {
            throw "The virtual network '$($subnet.VirtualNetwork)' has no subnet '$($subnet.Subnet)'."
        }

        $region = ([string]$network.location).Replace(' ', '').ToLowerInvariant()
        $usage = Invoke-AzGet "$base/usages?api-version=$NetworkApiVersion" $subnet.Subscription 'virtual network usages'
        $row = @($usage.value | Where-Object { ([string]$_.id).ToLowerInvariant() -eq $subnet.ResourceId.ToLowerInvariant() })
        if ($row.Count -ne 1) {
            throw "The usages of the virtual network '$($subnet.VirtualNetwork)' have no row for the subnet '$($subnet.Subnet)'."
        }

        $facts.Add([ordered]@{
            resourceId = $subnet.ResourceId
            region     = $region
            addresses  = [ordered]@{ limit = [long]$row[0].limit; current = [long]$row[0].currentValue }
            intake     = Get-SubnetIntake $network $subnet.Subnet
        })
        if (-not ($targets | Where-Object { $_.Subscription -eq $subnet.Subscription -and $_.Region -eq $region })) {
            $targets.Add([pscustomobject]@{ Subscription = $subnet.Subscription; Region = $region })
        }
    }
}
else {
    $Regions = @($Regions | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($Regions.Count -eq 0) {
        throw 'Give at least one region.'
    }

    foreach ($name in $Regions) {
        $region = ($name -replace '\s', '').ToLowerInvariant()
        if ($region -notmatch '^[a-z0-9]+$') {
            throw "'$name' is not a region name."
        }

        $targets.Add([pscustomobject]@{ Subscription = $SubscriptionId.ToLowerInvariant(); Region = $region })
    }
}

# From here on the folder holds a run that is not finished, until the end.
New-Item -ItemType Directory -Force $output | Out-Null
$marker = Join-Path $output 'incomplete.txt'
Save-Text $marker 'A run of Collect-AzureCatalog.ps1 is in progress or was interrupted.'

# Remove what an earlier run left, so that nothing of an older run can mix with this one.
foreach ($name in 'subnets.json', 'images.json', 'collected.json') {
    Remove-Item -LiteralPath (Join-Path $output $name) -Force -ErrorAction SilentlyContinue
}

$oldPrices = Join-Path $output 'prices'
if (Test-Path -LiteralPath $oldPrices) {
    Remove-Item -LiteralPath $oldPrices -Recurse -Force
}

Get-ChildItem -LiteralPath $output -Directory |
    Where-Object { $_.Name -match '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$' } |
    Remove-Item -Recurse -Force

$manifestPath = Join-Path $output 'collected.json'
if ($facts.Count -gt 0) {
    Save-Text (Join-Path $output 'subnets.json') (ConvertTo-Json -InputObject $facts.ToArray() -Depth 10)
}

# The images are read first: a wrong or unreadable image stops the run before the slow part.
$images = New-Object System.Collections.Generic.List[object]
foreach ($reference in $references) {
    $images.Add((Get-ImageFacts $reference $targets[0].Region $targets[0].Subscription))
}

if ($images.Count -gt 0) {
    Save-Text (Join-Path $output 'images.json') (ConvertTo-Json -InputObject $images.ToArray() -Depth 10)
}

$collected = New-Object System.Collections.Generic.List[object]
$pricedRegions = New-Object System.Collections.Generic.List[object]
$priced = New-Object System.Collections.Generic.HashSet[string]
foreach ($target in $targets) {
    $subscription = $target.Subscription
    $region = $target.Region
    $folder = Join-Path $output (Join-Path $subscription $region)

    Write-Host "[$region] VM sizes (Resource SKUs API)"
    $skuUrl = "https://management.azure.com/subscriptions/$subscription/providers/Microsoft.Compute/skus" +
        "?api-version=$SkuApiVersion&`$filter=location%20eq%20%27$region%27"
    $sizes = New-Object System.Collections.Generic.List[object]
    while ($skuUrl) {
        $page = Invoke-AzGet $skuUrl $subscription 'Resource SKUs'
        foreach ($item in $page.value) {
            $inRegion = @($item.locations | ForEach-Object { ([string]$_).Replace(' ', '').ToLowerInvariant() }) -contains $region
            if ($item.resourceType -eq 'virtualMachines' -and $inRegion) { $sizes.Add($item) }
        }

        $skuUrl = if ($page.PSObject.Properties.Name -contains 'nextLink') { $page.nextLink } else { $null }
    }

    Save-Text (Join-Path $folder 'skus.json') (ConvertTo-Json -InputObject $sizes.ToArray() -Depth 50 -Compress)

    Write-Host "[$region] quota (Compute usages API)"
    $usageUrl = "https://management.azure.com/subscriptions/$subscription/providers/Microsoft.Compute/locations/$region/usages" +
        "?api-version=$UsageApiVersion"
    $usages = New-Object System.Collections.Generic.List[object]
    while ($usageUrl) {
        $page = Invoke-AzGet $usageUrl $subscription 'Compute usages'
        foreach ($item in $page.value) { $usages.Add($item) }
        $usageUrl = if ($page.PSObject.Properties.Name -contains 'nextLink') { $page.nextLink } else { $null }
    }

    Save-Text (Join-Path $folder 'usages.json') (ConvertTo-Json -InputObject @{ value = $usages.ToArray() } -Depth 50 -Compress)

    $priceRows = 0
    if (-not $SkipPrices -and $priced.Add($region)) {
        Write-Host "[$region] hourly prices (Azure Retail Prices API)"
        $filter = [System.Uri]::EscapeDataString(
            "serviceName eq 'Virtual Machines' and armRegionName eq '$region' and priceType eq 'Consumption'")
        $priceUrl = "https://prices.azure.com/api/retail/prices?api-version=$PriceApiVersion" +
            "&meterRegion='primary'&`$filter=$filter"
        $rows = New-Object System.Collections.Generic.List[object]
        $billing = $null
        while ($priceUrl) {
            $page = Invoke-PriceGet $priceUrl
            if ($null -eq $billing -and $page.PSObject.Properties.Name -contains 'BillingCurrency') {
                $billing = [string]$page.BillingCurrency
            }

            foreach ($item in $page.Items) {
                if ($item.unitOfMeasure -eq '1 Hour' -and $item.armSkuName) { $rows.Add($item) }
            }

            $priceUrl = $page.NextPageLink
        }

        $priceRows = $rows.Count
        $priceFile = [ordered]@{ Items = $rows.ToArray() }
        if ($billing) { $priceFile['BillingCurrency'] = $billing }
        Save-Text (Join-Path $output (Join-Path 'prices' "$region.json")) (
            ConvertTo-Json -InputObject $priceFile -Depth 20 -Compress)
        $pricedRegions.Add([pscustomobject]@{ region = $region; rows = $priceRows })
    }

    $collected.Add([pscustomobject]@{
        subscription = $subscription
        region       = $region
        vmSizes      = $sizes.Count
        usageRows    = $usages.Count
    })
    Write-Host ("[$region] done: {0} VM sizes, {1} usage rows, {2} price rows" -f $sizes.Count, $usages.Count, $priceRows)
}

$summary = [pscustomobject]@{
    collectedAtUtc = [DateTime]::UtcNow.ToString('o')
    sets           = $collected.ToArray()
    prices         = $pricedRegions.ToArray()
}
Save-Text $manifestPath (ConvertTo-Json -InputObject $summary -Depth 10)
Remove-Item -LiteralPath $marker -Force
Write-Host "Saved to $output"
