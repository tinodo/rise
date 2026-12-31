[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
Import-Module (Join-Path $PSScriptRoot '..\lib\RiseProof.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '..\lib\RiseAvdProof.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '..\lib\RiseEngineProof.psm1') -Force
Initialize-TestRuntime

$script:Repository = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$script:TestSubscription = '00000000-0000-0000-0000-000000000123'
$script:TestImage = 'MicrosoftWindowsDesktop:windows-11:win11-25h2-ent:latest'
$script:Utf8 = [System.Text.UTF8Encoding]::new($false)

function Reset-ProofFake {
    $global:PROOF_FAKE = @{
        Calls = [System.Collections.Generic.List[object]]::new()
        Documents = [System.Collections.Generic.List[object]]::new()
        Groups = @{}
        Deployments = @{}
        Behavior = { param($Parameters) @{ Outcome = 'Succeeded' } }
        AllowedLocations = @('swedencentral', 'westeurope')
        Locations = @(
            @{ name = 'westeurope'; metadata = @{ regionType = 'Physical'; geographyGroup = 'Europe' } },
            @{ name = 'eastus'; metadata = @{ regionType = 'Physical'; geographyGroup = 'US' } },
            @{ name = 'centralus'; metadata = @{ regionType = 'Physical'; geographyGroup = 'US' } },
            @{ name = 'brazilsouth'; metadata = @{ regionType = 'Physical'; geographyGroup = 'South America' } },
            @{ name = 'global'; metadata = @{ regionType = 'Logical'; geographyGroup = '' } }
        )
    }
}

function Add-ProofFakeGroup {
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [hashtable] $Tags = @{ 'rise-owner' = 'rise'; 'rise-purpose' = 'proof-vm' }
    )

    $global:PROOF_FAKE.Groups[$Name] = @{
        Tags = $Tags
        Deleting = 0
        Gone = $false
    }
}

function Get-ProofFakeTags {
    param(
        [Parameter(Mandatory)]
        [string[]] $Words
    )

    $tags = @{}
    $index = [Array]::IndexOf($Words, '--tags')
    if ($index -lt 0) {
        return $tags
    }
    for ($position = $index + 1; $position -lt $Words.Count; $position++) {
        if ($Words[$position].StartsWith('--')) {
            break
        }
        $pair = $Words[$position].Split('=', 2)
        $tags[$pair[0]] = $pair[1]
    }
    return $tags
}

function global:az {
    $words = @($args | ForEach-Object { [string] $_ })
    $global:PROOF_FAKE.Calls.Add($words)
    $global:LASTEXITCODE = 0
    if (@($words | Where-Object { $_.Contains('"') }).Count -gt 0) {
        throw 'Fake az: een argument bevat een dubbel aanhalingsteken.'
    }
    $fake = $global:PROOF_FAKE
    $prefix = ($words | Select-Object -First 3) -join ' '
    if ($fake.ContainsKey('FailPrefix') -and
        (($words -join ' ') -like "$($fake.FailPrefix)*")) {
        $global:LASTEXITCODE = 1
        $fake.FailText
        return
    }
    switch -Wildcard ($prefix) {
        'group create*' {
            $name = Get-FakeOption -Words $words -Name '--name'
            $fake.Groups[$name] = @{
                Tags = (Get-ProofFakeTags -Words $words)
                Deleting = 0
                Gone = $false
            }
            return
        }
        'network *' { return }
        'deployment group create' {
            $group = Get-FakeOption -Words $words -Name '--resource-group'
            $name = Get-FakeOption -Words $words -Name '--name'
            $document = (Get-FakeOption -Words $words -Name '--parameters') | ConvertFrom-Json
            $fake.Documents.Add($document)
            $parameters = @{
                Name = $document.parameters.vmName.value
                Region = $document.parameters.location.value
                Zone = $document.parameters.zone.value
                Size = $document.parameters.vmSize.value
                Tags = $document.parameters.tags.value
                DiskController = $document.parameters.diskControllerType.value
                ImageSku = $document.parameters.imageReference.value.sku
            }
            $behavior = & $fake.Behavior $parameters
            if ($behavior.Outcome -eq 'SubmitFailure') {
                $global:LASTEXITCODE = 1
                $behavior.Text
                return
            }
            $fake.Deployments["$group|$name"] = @{
                Group = $group
                Name = $name
                Behavior = $behavior
                Polls = 0
            }
            return
        }
        'deployment group list' {
            $group = Get-FakeOption -Words $words -Name '--resource-group'
            $items = @(
                foreach ($deployment in $fake.Deployments.Values |
                    Where-Object { $_.Group -eq $group }) {
                    $deployment.Polls++
                    $state = 'Running'
                    $error = $null
                    if ($deployment.Behavior.Outcome -ne 'Hang' -and $deployment.Polls -ge 2) {
                        $state = $deployment.Behavior.Outcome
                        if ($state -eq 'Failed') {
                            $error = $deployment.Behavior.Error
                        }
                    }
                    $properties = @{
                        provisioningState = $state
                        duration = 'PT1M30S'
                    }
                    if ($null -ne $error) {
                        $properties.error = $error
                    }
                    @{ name = $deployment.Name; properties = $properties }
                }
            )
            ConvertTo-Json -InputObject $items -Depth 12 -Compress
            return
        }
        'group show*' {
            $name = Get-FakeOption -Words $words -Name '--name'
            if ($fake.ContainsKey('ShowFails') -and $name -in $fake.ShowFails) {
                $global:LASTEXITCODE = 1
                'InternalServerError'
                return
            }
            if ($fake.Groups.ContainsKey($name) -and -not $fake.Groups[$name].Gone) {
                @{ name = $name; tags = $fake.Groups[$name].Tags } |
                    ConvertTo-Json -Depth 6 -Compress
                return
            }
            $global:LASTEXITCODE = 1
            'ResourceGroupNotFound'
            return
        }
        'group delete*' {
            $name = Get-FakeOption -Words $words -Name '--name'
            $fake.Groups[$name].Deleting = 2
            return
        }
        'group exists*' {
            $name = Get-FakeOption -Words $words -Name '--name'
            if (-not $fake.Groups.ContainsKey($name) -or $fake.Groups[$name].Gone) {
                'false'
                return
            }
            if ($fake.Groups[$name].Deleting -gt 0) {
                $fake.Groups[$name].Deleting--
                if ($fake.Groups[$name].Deleting -eq 0) {
                    $fake.Groups[$name].Gone = $true
                    'false'
                    return
                }
            }
            'true'
            return
        }
        'group list*' {
            $tag = Get-FakeOption -Words $words -Name '--tag'
            $pair = $tag.Split('=', 2)
            $items = @(
                foreach ($entry in $fake.Groups.GetEnumerator()) {
                    if (-not $entry.Value.Gone -and
                        $entry.Value.Tags.ContainsKey($pair[0]) -and
                        $entry.Value.Tags[$pair[0]] -eq $pair[1]) {
                        @{ name = $entry.Key; tags = $entry.Value.Tags }
                    }
                }
            )
            ConvertTo-Json -InputObject $items -Depth 6 -Compress
            return
        }
        'policy assignment show' {
            @{
                parameters = @{
                    allowedLocations = @{ value = @($fake.AllowedLocations) }
                }
            } | ConvertTo-Json -Depth 6 -Compress
            return
        }
        'rest --method get' {
            $url = Get-FakeOption -Words $words -Name '--url'
            if ($url -like 'https://management.azure.com/subscriptions/*/locations?api-version=*') {
                ConvertTo-Json -InputObject @{ value = @($fake.Locations) } -Depth 6 -Compress
                return
            }
            $global:LASTEXITCODE = 1
            "Fake az: onbekende URL."
            return
        }
        'sig image-version list' {
            if ($fake.ContainsKey('ImageVersions')) {
                ConvertTo-Json -InputObject @($fake.ImageVersions) -Depth 8 -Compress
                return
            }
        }
        'sig image-version show' {
            if ($fake.ContainsKey('ImageVersion')) {
                $fake.ImageShows++
                ConvertTo-Json -InputObject (& $fake.ImageVersion $fake.ImageShows) -Depth 8 -Compress
                return
            }
        }
        'sig image-version update' {
            if ($fake.ContainsKey('ImageVersion')) {
                return
            }
        }
        'deployment operation group' {
            $group = Get-FakeOption -Words $words -Name '--resource-group'
            $name = Get-FakeOption -Words $words -Name '--name'
            $operations = @()
            if ($fake.Deployments.ContainsKey("$group|$name") -and
                $fake.Deployments["$group|$name"].Behavior.ContainsKey('Operations')) {
                $operations = @($fake.Deployments["$group|$name"].Behavior.Operations)
            }
            ConvertTo-Json -InputObject $operations -Depth 12 -Compress
            return
        }
    }
    $global:LASTEXITCODE = 1
    "Fake az: onbekende opdracht '$prefix'."
}

function New-TestProofVm {
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [string] $Region = 'swedencentral',
        [string] $Zone = '1',
        [string] $Size = 'Standard_D4s_v5',
        [string] $DiskController = 'SCSI'
    )

    return [pscustomobject]@{
        Index = 1
        Name = $Name
        Region = $Region
        Zone = $Zone
        VmSize = $Size
        Family = 'standardDSv5Family'
        VCpus = 4
        SubnetId = "/subscriptions/$script:TestSubscription/resourceGroups/rg-riseproof-r1a1-$Region/providers/Microsoft.Network/virtualNetworks/vnet-riseproof-$Region/subnets/snet-vms"
        ResourceGroup = "rg-riseproof-r1a1-$Region"
        Image = $script:TestImage
        DiskController = $DiskController
        PricePerHour = [decimal] 0.2
        ConservativePricePerHour = [decimal] 0.4
    }
}

function New-TestPlanJson {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Allocations,

        [string] $Outcome = 'feasibleWithTarget',
        [int] $Required = 4,
        [object] $ConservativeCost = $null
    )

    $total = 0
    foreach ($allocation in $Allocations) {
        $total += [int] $allocation['vms']
    }
    $plan = [ordered]@{
        outcome = $Outcome
        requiredVms = $Required
        totalVms = [int] $total
        shortfallVms = 0
        currency = 'USD'
        expectedCost = 1.25
    }
    if ($null -ne $ConservativeCost) {
        $plan['conservativeCost'] = $ConservativeCost
    }
    $plan['allocations'] = @($Allocations)
    return ConvertTo-Json -Depth 8 -Compress -InputObject $plan
}

function New-TestAllocation {
    param(
        [Parameter(Mandatory)]
        [string] $Region,

        [Parameter(Mandatory)]
        [string] $Size,

        [string] $Zone = '1',
        [int] $Vms = 2,
        [decimal] $Price = 0.2,
        [string] $DiskController = 'SCSI'
    )

    return [ordered]@{
        subnet = "/subscriptions/$script:TestSubscription/resourceGroups/rg-riseproof-r1a1-$Region/providers/Microsoft.Network/virtualNetworks/vnet-riseproof-$Region/subnets/snet-vms"
        subscription = $script:TestSubscription
        region = $Region
        zone = $Zone
        vmSize = $Size
        family = 'standardDSv5Family'
        vCpus = 4
        vms = $Vms
        expectedPricePerHour = $Price
        conservativePricePerHour = $Price * 2
        image = $script:TestImage
        diskControllerType = $DiskController
    }
}

function Write-TestCatalog {
    param(
        [Parameter(Mandatory)]
        [string] $Directory,

        [Parameter(Mandatory)]
        [string[]] $Regions
    )

    foreach ($region in $Regions) {
        $folder = Join-Path $Directory (Join-Path $script:TestSubscription $region)
        [void] [System.IO.Directory]::CreateDirectory($folder)
        $skus = @(
            [ordered]@{ resourceType = 'virtualMachines'; name = 'Standard_D4s_v5'; locations = @($region); restrictions = @()
                capabilities = @([ordered]@{ name = 'AcceleratedNetworkingEnabled'; value = 'True' }) },
            [ordered]@{ resourceType = 'virtualMachines'; name = 'Standard_D4as_v5'; locations = @($region); restrictions = @()
                capabilities = @([ordered]@{ name = 'AcceleratedNetworkingEnabled'; value = 'False' }) }
        )
        [System.IO.File]::WriteAllText(
            (Join-Path $folder 'skus.json'),
            (ConvertTo-Json -InputObject $skus -Depth 10 -Compress),
            $script:Utf8)
        $usages = [ordered]@{
            value = @(
                [ordered]@{ name = [ordered]@{ value = 'cores' }; currentValue = 0; limit = 20 },
                [ordered]@{ name = [ordered]@{ value = 'standardDSv5Family' }; currentValue = 0; limit = 20 },
                [ordered]@{ name = [ordered]@{ value = 'virtualMachines' }; currentValue = 0; limit = 25000 }
            )
        }
        [System.IO.File]::WriteAllText(
            (Join-Path $folder 'usages.json'),
            (ConvertTo-Json -InputObject $usages -Depth 10 -Compress),
            $script:Utf8)
    }
}

try {
function Get-TestToolDll {
    param(
        [Parameter(Mandatory)]
        [string] $Project,

        [Parameter(Mandatory)]
        [string] $Name
    )

    $bin = Join-Path $script:Repository "src\$Project\bin"
    $dll = @(Get-ChildItem -LiteralPath $bin -Recurse -Filter "$Name.dll" -File -ErrorAction SilentlyContinue) |
        Select-Object -First 1
    if ($null -eq $dll) {
        & dotnet build (Join-Path $script:Repository "src\$Project\$Project.csproj") -c Release -v q --nologo | Out-Null
        Assert-Equal 0 $LASTEXITCODE "$Name is gebouwd"
        $dll = @(Get-ChildItem -LiteralPath $bin -Recurse -Filter "$Name.dll" -File) | Select-Object -First 1
    }
    return $dll.FullName
}

Invoke-RiseTest -Name 'Proof: de indeling geeft elke regio een eigen groep en adresruimte' -Action {
    $layout = @(Get-ProofLayout `
        -Regions @('Sweden Central'.Replace(' ', ''), 'westeurope', 'westeurope', ' northeurope ') `
        -SubscriptionId $script:TestSubscription `
        -RunTag 'r123a1')
    Assert-Equal 3 $layout.Count 'dubbelen verdwijnen'
    Assert-Equal 'northeurope,swedencentral,westeurope' (
        ($layout | ForEach-Object { $_.Region }) -join ','
    ) 'regio''s staan op volgorde'
    Assert-Equal 3 @($layout | ForEach-Object { $_.AddressSpace } | Select-Object -Unique).Count `
        'elke regio heeft een eigen adresruimte'
    Assert-Equal '10.200.0.0/27' $layout[0].SubnetPrefix 'het subnet is een /27'
    Assert-True -Condition ($layout[0].ResourceGroup -eq 'rg-riseproof-r123a1-northeurope') `
        -Message 'de groep draagt de run in de naam'
    Assert-True -Condition ($layout[0].SubnetId -like "/subscriptions/$script:TestSubscription/resourceGroups/rg-riseproof-r123a1-northeurope/providers/Microsoft.Network/virtualNetworks/*/subnets/snet-vms") `
        -Message 'het subnet-ID heeft de vorm die rise-plan verwacht'
    foreach ($bad in @(@('west europe'), @('west-europe'), @())) {
        $refused = $false
        try {
            [void] @(Get-ProofLayout -Regions $bad -SubscriptionId $script:TestSubscription -RunTag 'r1a1')
        }
        catch {
            $refused = $true
        }
        Assert-True -Condition $refused -Message "regiolijst '$($bad -join ',')' wordt geweigerd"
    }
}

Invoke-RiseTest -Name 'Proof: de aanwijzing is een bestand voor rise-plan en de eisen noemen geen maat, regio of zone' -Action {
    $layout = @(Get-ProofLayout `
        -Regions @('swedencentral', 'westeurope') `
        -SubscriptionId $script:TestSubscription `
        -RunTag 'r1a1')
    $subnets = New-ProofSubnetsJson -Layout $layout | ConvertFrom-Json -NoEnumerate
    Assert-Equal 2 @($subnets).Count 'twee aangewezen subnetten'
    Assert-Equal 'notProven' $subnets[0].proof 'een nieuw testnetwerk is niet bewezen'
    Assert-Equal 'proof-swedencentral' $subnets[0].egressPath 'elk subnet heeft een eigen uitgaand pad'
    $one = New-ProofSubnetsJson -Layout @($layout[0]) | ConvertFrom-Json -NoEnumerate
    Assert-True -Condition ($one -is [System.Array]) -Message 'een enkel subnet blijft een lijst'

    $requirements = New-ProofRequirementsJson `
        -RequiredVms 12 `
        -PlanningEnd ([datetime] '2027-01-31')
    $parsed = $requirements | ConvertFrom-Json
    Assert-Equal 12 ([int] $parsed.requiredVms) 'het aantal VM''s'
    Assert-Equal 4 ([int] $parsed.vCpus.min) 'vier vCPU'
    Assert-Equal $false $parsed.gpu.required 'geen GPU'
    Assert-Equal '2027-01-31' $parsed.planningEnd 'de planningsdatum'
    Assert-Equal 0.5 ([double] $parsed.billableHours) 'een halfuur facturering'
    Assert-True -Condition ($requirements -notmatch '(?i)Standard_|zone"|region"|location|westeurope|swedencentral') `
        -Message 'de eisen noemen geen maat, regio of zone'
    Assert-True -Condition ($requirements -notmatch '(?i)nvme|scsi|imageSupports') `
        -Message 'de eisen zeggen niets over schijfcontrollers: dat volgt uit de image'
    $onlyNewer = New-ProofRequirementsJson -RequiredVms 2 -PlanningEnd ([datetime] '2027-01-31') -MinimumSeriesVersion 6 |
        ConvertFrom-Json
    Assert-Equal 4 ([int] $parsed.fairness.minimumSeriesVersion) 'standaard v4 en nieuwer'
    Assert-Equal 6 ([int] $onlyNewer.fairness.minimumSeriesVersion) 'de proef kan alleen v6 en nieuwer vragen'
}

Invoke-RiseTest -Name 'Proof: een plan wordt een lijst VM''s met doorlopende namen' -Action {
    $json = New-TestPlanJson -Allocations @(
        (New-TestAllocation -Region 'swedencentral' -Size 'Standard_D4s_v5' -Vms 2),
        (New-TestAllocation -Region 'westeurope' -Size 'Standard_D4as_v5' -Zone 'none' -Vms 1),
        (New-TestAllocation -Region 'germanywestcentral' -Size 'Standard_D4as_v6' -Vms 1 -DiskController 'NVMe')
    ) -Required 4
    $plan = ConvertFrom-ProofPlan -PlanJson $json -StartIndex 9
    Assert-Equal 4 $plan.Vms.Count 'vier VM''s'
    Assert-Equal 'riseproof-10,riseproof-11,riseproof-12,riseproof-13' (
        ($plan.Vms | ForEach-Object { $_.Name }) -join ','
    ) 'de namen gaan door vanaf de vorige ronde'
    Assert-Equal 'rg-riseproof-r1a1-swedencentral' $plan.Vms[0].ResourceGroup `
        'de groep volgt uit het subnet'
    Assert-Equal 'none' $plan.Vms[2].Zone 'een regionale VM heeft zone none'
    Assert-Equal 'feasibleWithTarget' $plan.Outcome 'de uitkomst van het plan'
    Assert-Equal $script:TestImage $plan.Vms[0].Image 'de image komt uit het plan'
    Assert-Equal 'SCSI,SCSI,NVMe' (($plan.Vms[1..3] | ForEach-Object { $_.DiskController }) -join ',') `
        'de schijfcontroller komt uit het plan'
    Assert-Equal 0.4 ([double] $plan.Vms[0].ConservativePricePerHour) 'de voorzichtige prijs komt uit het plan'
    Assert-True -Condition ($null -eq $plan.ConservativeCost) -Message 'een plan zonder voorzichtige kosten blijft leeg'
    $withCost = ConvertFrom-ProofPlan -StartIndex 0 -PlanJson (New-TestPlanJson -ConservativeCost 2.5 -Allocations @())
    Assert-Equal 2.5 ([double] $withCost.ConservativeCost) 'de voorzichtige kosten van het plan'
    $refused = $false
    try {
        [void] (ConvertFrom-ProofPlan -StartIndex 0 -PlanJson (
            ConvertTo-Json -Compress -Depth 6 -InputObject @{
                outcome = 'x'
                allocations = @(@{ subnet = 'geen-subnet'; vms = 1 })
            }))
    }
    catch {
        $refused = $true
    }
    Assert-True -Condition $refused -Message 'een toewijzing zonder subnet wordt geweigerd'

    $valid = New-TestAllocation -Region 'swedencentral' -Size 'Standard_D4s_v5' -Vms 1
    foreach ($case in @(
        @{ Name = 'image'; Change = { param($a) $a.Remove('image') } },
        @{ Name = 'image'; Change = { param($a) $a['image'] = '' } },
        @{ Name = 'schijfcontroller'; Change = { param($a) $a.Remove('diskControllerType') } },
        @{ Name = 'schijfcontroller'; Change = { param($a) $a['diskControllerType'] = 'IDE' } }
    )) {
        $broken = New-TestAllocation -Region 'swedencentral' -Size 'Standard_D4s_v5' -Vms 1
        & $case.Change $broken
        $message = ''
        try {
            [void] (ConvertFrom-ProofPlan -StartIndex 0 -PlanJson (New-TestPlanJson -Allocations @($broken) -Required 1))
        }
        catch {
            $message = $_.Exception.Message
        }
        Assert-True -Condition ($message -like "*noemt geen $($case.Name)*") `
            -Message "een toewijzing zonder $($case.Name) wordt geweigerd"
    }
    Assert-Equal 'SCSI' (@((ConvertFrom-ProofPlan -StartIndex 0 -PlanJson (New-TestPlanJson -Required 1 -Allocations @($valid))).Vms)[0].DiskController) `
        'de geldige toewijzing blijft werken'
}

Invoke-RiseTest -Name 'Proof: de VM''s worden in de volgorde van het plan aangevraagd en de samenvatting toont de prijs en de schijfcontroller' -Action {
    $json = New-TestPlanJson -Allocations @(
        (New-TestAllocation -Region 'swedencentral' -Size 'Standard_D4as_v5' -Vms 2 -Price 0.184),
        (New-TestAllocation -Region 'germanywestcentral' -Size 'Standard_D4as_v6' -Vms 1 -Price 0.196 -DiskController 'NVMe'),
        (New-TestAllocation -Region 'northeurope' -Size 'Standard_D4s_v4' -Vms 1 -Price 0.214)
    ) -Required 4
    $plan = ConvertFrom-ProofPlan -PlanJson $json -StartIndex 0
    Assert-Equal 'swedencentral,swedencentral,germanywestcentral,northeurope' (
        ($plan.Vms | ForEach-Object { $_.Region }) -join ','
    ) 'de volgorde van het plan is de volgorde van de aanvragen'

    $newState = {
        param($Vms)
        [pscustomobject]@{
            Passed = $true
            RequiredVms = 4
            ReadyVms = 4
            Image = $script:TestImage
            Rounds = @([pscustomobject]@{
                Number = 1
                RequiredVms = 4
                PlanOutcome = 'feasibleWithTarget'
                PlanTotalVms = 4
                PlanCost = [decimal] 0.58
                Currency = 'USD'
                Exclusions = @()
                Results = @($Vms | ForEach-Object {
                    [pscustomobject]@{
                        Name = $_.Name; Region = $_.Region; Zone = $_.Zone; VmSize = $_.VmSize
                        DiskController = $_.DiskController
                        PricePerHour = $_.PricePerHour; Status = 'geslaagd'; Seconds = 10
                        Class = ''; Code = ''
                    }
                })
            })
            RegionsUsed = @('germanywestcentral', 'northeurope', 'swedencentral')
            RegionsDropped = @()
            InjectQuota = $false
            InjectedVCpus = 0
            PolicyTest = 'Niet uitgevoerd.'
            Cleanup = 'Alles is verwijderd.'
            EstimatedCost = [decimal] 0.5
            Notes = @()
        }
    }
    $ordered = Format-ProofSummary -State (& $newState $plan.Vms)
    Assert-True -Condition ($ordered -like '*de goedkoopste eerst. De uurprijs staat in USD.*') `
        -Message 'de samenvatting zegt dat de goedkoopste eerst kwam'
    Assert-True -Condition ($ordered -like '*| riseproof-01 | swedencentral | 1 | Standard_D4as_v5 | SCSI | 0.1840 | geslaagd |*') `
        -Message 'de eerste aanvraag is de goedkoopste, met de schijfcontroller en de prijs erbij'
    Assert-True -Condition ($ordered -like '*| riseproof-03 | germanywestcentral | 1 | Standard_D4as_v6 | NVMe | 0.1960 | geslaagd |*') `
        -Message 'een NVMe-maat staat met zijn controller in de tabel'
    Assert-True -Condition ($ordered -like '*| riseproof-04 | northeurope | 1 | Standard_D4s_v4 | SCSI | 0.2140 | geslaagd |*') `
        -Message 'de duurste aanvraag staat achteraan'
    Assert-True -Condition ($ordered -like "*- Image: $script:TestImage. Of een VM SCSI of NVMe krijgt, volgt uit de image en de maat; niemand kiest dat.*") `
        -Message 'de samenvatting noemt de image en zegt dat niemand de controller kiest'
    Assert-True -Condition ($ordered -like '*bepaald door de image en de maat: SCSI 3 VM''s (3 geslaagd), NVMe 1 VM''s (1 geslaagd).*') `
        -Message 'de samenvatting telt de VM''s per schijfcontroller'

    $reversed = Format-ProofSummary -State (& $newState @($plan.Vms[3], $plan.Vms[0], $plan.Vms[1], $plan.Vms[2]))
    Assert-True -Condition ($reversed -like '*Let op: de VM''s zijn niet aangevraagd van goedkoop naar duur.*') `
        -Message 'een andere volgorde valt op in de samenvatting'

    $old = & $newState $plan.Vms
    $old.PSObject.Properties.Remove('Image')
    foreach ($round in @($old.Rounds)) {
        foreach ($result in @($round.Results)) {
            $result.PSObject.Properties.Remove('DiskController')
        }
    }
    $plain = Format-ProofSummary -State $old
    Assert-True -Condition ($plain -notlike '*- Image:*' -and $plain -notlike '*Schijfcontrollers, bepaald*') `
        -Message 'zonder image of controller blijven die regels weg'
    Assert-True -Condition ($plain -like '*| Standard_D4as_v5 | - | 0.1840 | geslaagd |*') `
        -Message 'een resultaat zonder controller toont een streepje'
}

Invoke-RiseTest -Name 'Proof: foutklassen volgen de volgorde van FailureClassifier' -Action {
    $cases = @(
        @('(RequestDisallowedByPolicy) Resource was disallowed by policy', 'policy'),
        @('AuthorizationFailed: client does not have authorization', 'authorization'),
        @('{"code":"ZonalAllocationFailed"}', 'zone'),
        @('AvailabilityZoneNotAvailable', 'zone'),
        @('VMSkuNotAvailableInRegion', 'sku-region'),
        @('SkuNotAvailable: the requested size is currently not available', 'sku'),
        @('{"details":[{"code":"AllocationFailed","message":"Allocation failed"}]}', 'capacity'),
        @('OverconstrainedAllocationRequest', 'capacity'),
        @('OperationNotAllowed: exceeding approved Total Regional Cores quota', 'quota'),
        @('QuotaExceeded', 'quota'),
        @('TooManyRequests', 'throttled'),
        @('MarketplacePurchaseEligibilityFailed: legal terms have not been accepted', 'marketplace'),
        @('InternalServerError', 'transient'),
        @('iets geheel anders', 'unknown'),
        @('', 'unknown')
    )
    foreach ($case in $cases) {
        $class = Get-ProofFailureClass -Text $case[0]
        Assert-Equal $case[1] $class.Class "klasse van '$($case[0])'"
    }
    Assert-Equal 'AllocationFailed' (Get-ProofFailureClass -Text '"code":"AllocationFailed"').Code `
        'de gevonden foutcode wordt bewaard'
    $zone = Get-ProofExclusion -Class 'capacity' -Region 'westeurope' -VmSize 'Standard_D4s_v5' -Zone '2'
    Assert-Equal '2' $zone.Zone 'een weigering geldt voor de zone'
    $region = Get-ProofExclusion -Class 'sku-region' -Region 'westeurope' -VmSize 'Standard_D4s_v5' -Zone '2'
    Assert-Equal 'none' $region.Zone 'een regioweigering geldt voor alle zones'
    Assert-True -Condition ($null -eq (Get-ProofExclusion -Class 'quota' -Region 'a' -VmSize 'b' -Zone '1')) `
        -Message 'een quotaweigering verandert niets in de catalogus'
    Assert-True -Condition ($null -eq (Get-ProofExclusion -Class 'unknown' -Region 'a' -VmSize 'b' -Zone '1')) `
        -Message 'een onbekende weigering verandert niets in de catalogus'
}

Invoke-RiseTest -Name 'Proof: een weigering wordt een beperking in de catalogus en de gespeelde quota gaan omhoog' -Action {
    $directory = Get-TestRuntimePath -Name 'catalog-edit'
    Write-TestCatalog -Directory $directory -Regions @('westeurope')
    $folder = Join-Path $directory (Join-Path $script:TestSubscription 'westeurope')
    $skusPath = Join-Path $folder 'skus.json'
    $changed = Add-ProofCatalogExclusion -SkusPath $skusPath -Region 'westeurope' -VmSize 'standard_d4s_v5' -Zone '2'
    Assert-Equal 1 $changed 'een maat krijgt een beperking'
    $skus = [System.IO.File]::ReadAllText($skusPath) | ConvertFrom-Json -NoEnumerate
    $target = @($skus | Where-Object { $_.name -eq 'Standard_D4s_v5' })[0]
    $other = @($skus | Where-Object { $_.name -eq 'Standard_D4as_v5' })[0]
    Assert-Equal 1 @($target.restrictions).Count 'de beperking staat erbij'
    Assert-Equal 'Zone' $target.restrictions[0].type 'een zone-beperking'
    Assert-Equal '2' $target.restrictions[0].restrictionInfo.zones[0] 'de zone'
    Assert-Equal 0 @($other.restrictions).Count 'een andere maat blijft ongemoeid'
    [void] (Add-ProofCatalogExclusion -SkusPath $skusPath -Region 'westeurope' -VmSize 'Standard_D4s_v5' -Zone 'none')
    $again = [System.IO.File]::ReadAllText($skusPath) | ConvertFrom-Json -NoEnumerate
    $second = @($again | Where-Object { $_.name -eq 'Standard_D4s_v5' })[0]
    Assert-Equal 'Location' $second.restrictions[1].type 'een regio-beperking komt erbij'

    $rows = Set-ProofQuotaOverstatement -UsagesPath (Join-Path $folder 'usages.json') -ExtraVCpus 20
    Assert-Equal 2 $rows 'het totaal en de familie gaan omhoog'
    $usages = [System.IO.File]::ReadAllText((Join-Path $folder 'usages.json')) | ConvertFrom-Json
    Assert-Equal 40 ([int] @($usages.value | Where-Object { $_.name.value -eq 'cores' })[0].limit) 'het totaal'
    Assert-Equal 40 ([int] @($usages.value | Where-Object { $_.name.value -eq 'standardDSv5Family' })[0].limit) 'de familie'
    Assert-Equal 25000 ([int] @($usages.value | Where-Object { $_.name.value -eq 'virtualMachines' })[0].limit) `
        'een andere teller blijft gelijk'
}

Invoke-RiseTest -Name 'Proof: het wachtwoord is sterk en komt nergens in de tags of namen' -Action {
    $first = New-ProofPassword
    $second = New-ProofPassword
    Assert-True -Condition ($first.Length -ge 24) -Message 'lang genoeg'
    Assert-True -Condition ($first -cmatch '[A-Z]' -and $first -cmatch '[a-z]' -and $first -match '\d' -and $first -match '[^A-Za-z0-9]') `
        -Message 'hoofdletter, kleine letter, cijfer en teken'
    Assert-True -Condition ($first -ne $second) -Message 'elke keer anders'
    $tags = Get-ProofTags -RunTag 'r1a1' -DeleteAfter '2027-01-01'
    $json = New-ProofVmParametersJson -Vm (New-TestProofVm -Name 'riseproof-01') -Password $first -Tags $tags
    $parsed = $json | ConvertFrom-Json
    Assert-Equal 'riseproof-01' $parsed.parameters.vmName.value 'de VM-naam'
    Assert-Equal 'rise' $parsed.parameters.tags.value.workload 'de tag workload=rise staat erop'
    Assert-Equal 'proof-vm' $parsed.parameters.tags.value.'rise-purpose' 'de tag rise-purpose'
    Assert-Equal 'r1a1' $parsed.parameters.tags.value.'rise-run' 'de tag rise-run'
    Assert-Equal 1 ([regex]::Matches($json, [regex]::Escape($first)).Count) `
        'het wachtwoord staat precies een keer in het parameterbestand'
}

Invoke-RiseTest -Name 'Proof: de image en de schijfcontroller van een VM komen uit het plan en nooit uit een standaardwaarde' -Action {
    $tags = Get-ProofTags -RunTag 'r1a1' -DeleteAfter '2027-01-01'
    $parsed = New-ProofVmParametersJson `
        -Vm (New-TestProofVm -Name 'riseproof-01' -DiskController 'NVMe') `
        -Password 'Pw-Voor-De-Test-9!aZ' `
        -Tags $tags | ConvertFrom-Json
    Assert-Equal 'MicrosoftWindowsDesktop' $parsed.parameters.imageReference.value.publisher 'de uitgever'
    Assert-Equal 'windows-11' $parsed.parameters.imageReference.value.offer 'het aanbod'
    Assert-Equal 'win11-25h2-ent' $parsed.parameters.imageReference.value.sku 'de sku'
    Assert-Equal 'latest' $parsed.parameters.imageReference.value.version 'de versie'
    Assert-Equal 'NVMe' $parsed.parameters.diskControllerType.value 'de schijfcontroller van het plan'
    Assert-True -Condition ($null -eq $parsed.parameters.PSObject.Properties['acceleratedNetworking']) `
        -Message 'zonder gemeten eigenschap geen versneld netwerken'
    $fast = New-TestProofVm -Name 'riseproof-01' -Size 'Standard_D4s_v6' -DiskController 'NVMe'
    $fast | Add-Member -NotePropertyName AcceleratedNetworking -NotePropertyValue $true
    $parsed = New-ProofVmParametersJson -Vm $fast -Password 'Pw-Voor-De-Test-9!aZ' -Tags $tags | ConvertFrom-Json
    Assert-Equal $true $parsed.parameters.acceleratedNetworking.value 'een maat die het kan krijgt versneld netwerken'
    $fast.AcceleratedNetworking = $false
    $parsed = New-ProofVmParametersJson -Vm $fast -Password 'Pw-Voor-De-Test-9!aZ' -Tags $tags | ConvertFrom-Json
    Assert-True -Condition ($null -eq $parsed.parameters.PSObject.Properties['acceleratedNetworking']) `
        -Message 'een maat die het niet kan krijgt het niet'
    foreach ($change in @(
        @{ Name = 'Image'; Value = '' },
        @{ Name = 'Image'; Value = 'ubuntu' },
        @{ Name = 'DiskController'; Value = '' },
        @{ Name = 'DiskController'; Value = 'nvme' },
        @{ Name = 'DiskController'; Value = 'IDE' }
    )) {
        $vm = New-TestProofVm -Name 'riseproof-01'
        $vm.($change.Name) = $change.Value
        $thrown = $null
        try { [void] (New-ProofVmParametersJson -Vm $vm -Password 'Pw-Voor-De-Test-9!aZ' -Tags $tags) }
        catch { $thrown = $_.Exception.Message }
        Assert-True -Condition ($null -ne $thrown) `
            -Message "een VM met $($change.Name) '$($change.Value)' krijgt geen parameterbestand"
    }

    $secret = '0123456789abcdef0123456789abcdef'
    foreach ($bad in @(
        '',
        'MicrosoftWindowsDesktop:windows-11:win11-25h2-ent',
        "a:b:c:$secret!",
        "/subscriptions/$script:TestSubscription/resourceGroups/rg/providers/Microsoft.Compute/galleries/g/images/i/versions/1.0.0",
        'a:b:c:latest:extra'
    )) {
        $thrown = $null
        try { [void] (ConvertTo-ProofImageReference -Image $bad) }
        catch { $thrown = $_.Exception.Message }
        Assert-True -Condition ($null -ne $thrown) -Message 'een ongeldige image wordt geweigerd'
        Assert-True -Condition ($thrown -notlike "*$secret*" -and $thrown -notlike "*$script:TestSubscription*") `
            -Message 'de melding herhaalt de invoer niet'
    }
}

Invoke-RiseTest -Name 'Proof: latest-tested kiest de nieuwste geslaagde imageversie op publicatiedatum, niet op naam' -Action {
    Reset-ProofFake
    $names = 'gallery:rg-rise-gallery-primary/rise_exam_primary/rise-win11-exam/latest-tested'
    Assert-Equal 'gallery' (Test-ProofImageInput -Image $names) 'latest-tested is een geldige invoer'
    $version = {
        param($Name, $Published, $Tests = 'passed', $State = 'Succeeded')
        $tags = @{}
        if ($Tests) { $tags['rise-tests'] = $Tests }
        @{ name = $Name; tags = $tags; provisioningState = $State; publishingProfile = @{ publishedDate = $Published } }
    }
    $global:PROOF_FAKE.ImageVersions = @(
        & $version '2026.12.9' '2026-10-01T10:00:00+00:00'
        & $version '2026.12.18' '2026-10-20T10:00:00+00:00'
        & $version '2026.12.10' '2026-10-05T10:00:00+00:00'
        & $version '2026.12.19' '2026-10-21T10:00:00+00:00' 'failed'
        & $version '2026.12.20' '2026-10-22T10:00:00+00:00' 'audit'
        & $version '2026.12.21' '2026-10-23T10:00:00+00:00' ''
        & $version '2026.12.22' '2026-10-24T10:00:00+00:00' 'passed' 'Deleting'
    )

    $id = Resolve-ProofImage -Image $names -SubscriptionId $script:TestSubscription
    Assert-True -Condition ($id.EndsWith('/images/rise-win11-exam/versions/2026.12.18')) -Message 'de nieuwste geslaagde versie'
    $list = @($global:PROOF_FAKE.Calls | Where-Object { ($_[0..2] -join ' ') -eq 'sig image-version list' })
    Assert-Equal 1 $list.Count 'een keer gelezen'
    Assert-Equal $script:TestSubscription (Get-FakeOption -Words $list[0] -Name '--subscription') 'in het abonnement van de pipeline'

    $global:PROOF_FAKE.ImageVersions = @(& $version '2026.12.19' '2026-10-21T10:00:00+00:00' 'failed')
    $thrown = $null
    try { [void] (Resolve-ProofImage -Image $names -SubscriptionId $script:TestSubscription) }
    catch { $thrown = $_.Exception.Message }
    Assert-True -Condition ($thrown -like '*rise-tests*') -Message 'zonder geslaagde versie stopt de proef'

    $global:PROOF_FAKE.FailPrefix = 'sig image-version list'
    $global:PROOF_FAKE.FailText = "(AuthorizationFailed) /subscriptions/$script:TestSubscription"
    $thrown = $null
    try { [void] (Resolve-ProofImage -Image $names -SubscriptionId $script:TestSubscription) }
    catch { $thrown = $_.Exception.Message }
    Assert-True -Condition ($thrown -like 'De versies van het image zijn niet te lezen*') -Message 'een leesfout stopt de proef'
    Assert-True -Condition ($thrown -notlike "*$script:TestSubscription*") -Message 'de melding noemt geen abonnement'

    Reset-ProofFake
    [void] (Resolve-ProofImage -Image ($names -replace 'latest-tested$', '2026.12.1') -SubscriptionId $script:TestSubscription)
    Assert-Equal 0 $global:PROOF_FAKE.Calls.Count 'een exacte versie vraagt niets aan Azure'
}

Invoke-RiseTest -Name 'Proof: een gallery-image gaat met namen de workflow in, krijgt zijn ID in de pipeline en blijft uit het log' -Action {
    $subscription = $script:TestSubscription.ToUpperInvariant()
    $names = 'gallery:rg-rise-gallery-primary/rise_exam_primary/rise-win11-exam/2026.12.1'
    Assert-Equal 'gallery' (Test-ProofImageInput -Image $names) 'de namen van een gallery-versie zijn een geldige invoer'
    Assert-Equal 'marketplace' (Test-ProofImageInput -Image $script:TestImage) 'een Marketplace-URN ook'

    $id = Resolve-ProofImage -Image $names -SubscriptionId $subscription
    Assert-Equal (
        "/subscriptions/$($script:TestSubscription)/resourceGroups/rg-rise-gallery-primary" +
        '/providers/Microsoft.Compute/galleries/rise_exam_primary/images/rise-win11-exam/versions/2026.12.1'
    ) $id 'het ID komt uit de namen en het abonnement van de pipeline'
    Assert-Equal $script:TestImage (Resolve-ProofImage -Image $script:TestImage -SubscriptionId $subscription) `
        'een Marketplace-URN blijft zoals hij is'

    $secret = '0123456789abcdef0123456789abcdef'
    foreach ($bad in @(
        '',
        'ubuntu',
        'gallery:rg-other/rise_exam_primary/rise-win11-exam/2026.12.1',
        'gallery:rg-rise-gallery-primary/rise_exam_primary/rise-win11-exam/latest',
        'gallery:rg-rise-gallery-primary/rise_exam_primary/rise-win11-exam',
        'gallery:rg-rise-gallery-primary/rise_exam_primary/rise-win11-exam/2026.12.1/extra',
        'gallery:rg-rise-gallery-primary/../rise-win11-exam/2026.12.1',
        "gallery:rg-rise-gallery-primary/rise_exam_primary/rise-win11-exam/$secret",
        "/subscriptions/$script:TestSubscription/resourceGroups/rg-rise-gallery-primary/providers/Microsoft.Compute/galleries/g/images/d/versions/1.0.0"
    )) {
        $thrown = $null
        try { [void] (Test-ProofImageInput -Image $bad) }
        catch { $thrown = $_.Exception.Message }
        Assert-True -Condition ($null -ne $thrown) -Message 'een ongeldige invoer wordt geweigerd'
        Assert-True -Condition ($thrown -notlike "*$secret*" -and $thrown -notlike "*$script:TestSubscription*") `
            -Message 'de melding herhaalt de invoer niet'
    }

    $reference = ConvertTo-ProofImageReference -Image $id
    Assert-Equal $id $reference.id 'een gallery-versie wordt een imageReference met een ID'
    Assert-Equal 1 @($reference.Keys).Count 'en niets anders'
    $vm = New-TestProofVm -Name 'riseproof-01'
    $vm.Image = $id
    $parsed = New-ProofVmParametersJson -Vm $vm -Password 'Pw-Voor-De-Test-9!aZ' `
        -Tags (Get-ProofTags -RunTag 'r1a1' -DeleteAfter '2027-01-01') | ConvertFrom-Json
    Assert-Equal $id $parsed.parameters.imageReference.value.id 'het parameterbestand van de VM noemt het ID'
    foreach ($bad in @(
        $id.Replace('rg-rise-gallery-primary', 'rg-andere-groep'),
        ($id -replace '/versions/.*$', ''),
        ($id -replace '2026\.12\.1$', 'latest')
    )) {
        $thrown = $null
        try { [void] (ConvertTo-ProofImageReference -Image $bad) }
        catch { $thrown = $_.Exception.Message }
        Assert-True -Condition ($null -ne $thrown) -Message 'een ID buiten de gallery-groepen of zonder exacte versie wordt geweigerd'
        Assert-True -Condition ($thrown -notlike "*$script:TestSubscription*") -Message 'de melding noemt het abonnement niet'
    }
}

Invoke-RiseTest -Name 'Proof: een image dat Trusted Launch niet meldt, stopt de proef voordat er een VM wordt gevraagd' -Action {
    $directory = Get-TestRuntimePath -Name 'images-trusted-launch'
    [void] [System.IO.Directory]::CreateDirectory($directory)
    $write = {
        param($Content)
        $path = Join-Path $directory 'images.json'
        [System.IO.File]::WriteAllText($path, $Content, $script:Utf8)
        return $path
    }
    $image = {
        param($Security)
        $features = @()
        if ($Security) { $features = @(@{ name = 'SecurityType'; value = $Security }) }
        return @{ reference = 'a:b:c:d'; features = $features }
    }
    foreach ($security in @('TrustedLaunchSupported', 'TrustedLaunchAndConfidentialVmSupported', 'TrustedLaunch', 'trustedlaunchsupported')) {
        $path = & $write (ConvertTo-Json -InputObject @(& $image $security) -Depth 6)
        Assert-Equal 'ok' (& { Assert-ProofImageTrustedLaunch -ImagesPath $path; 'ok' }) "$security is goed"
    }
    $secretGallery = "/subscriptions/$script:TestSubscription/resourceGroups/rg-galerie/providers/Microsoft.Compute/galleries/gal_x/images/def-x/versions/1.0.0"
    foreach ($case in @(
        @{ Name = 'zonder SecurityType'; Content = (ConvertTo-Json -InputObject @(@{ reference = $secretGallery; features = @() }) -Depth 6) },
        @{ Name = 'alleen vertrouwelijke VM''s'; Content = (ConvertTo-Json -InputObject @(@{ reference = $secretGallery; features = @(@{ name = 'SecurityType'; value = 'ConfidentialVmSupported' }) }) -Depth 6) },
        @{ Name = 'een van twee images'; Content = (ConvertTo-Json -InputObject @((& $image 'TrustedLaunchSupported'), (& $image $null)) -Depth 6) },
        @{ Name = 'een lege lijst'; Content = '[]' }
    )) {
        $path = & $write $case.Content
        $thrown = $null
        try { Assert-ProofImageTrustedLaunch -ImagesPath $path }
        catch { $thrown = $_.Exception.Message }
        Assert-True -Condition ($null -ne $thrown) -Message "$($case.Name): de proef stopt"
        Assert-True -Condition ($thrown -notlike "*$script:TestSubscription*" -and $thrown -notlike '*galerie*') `
            -Message "$($case.Name): de melding noemt het image niet"
    }
    $missing = $null
    try { Assert-ProofImageTrustedLaunch -ImagesPath (Join-Path $directory 'bestaat-niet.json') }
    catch { $missing = $_.Exception.Message }
    Assert-True -Condition ($null -ne $missing) -Message 'zonder images.json stopt de proef ook'
}

Invoke-RiseTest -Name 'Proof: het VM-sjabloon maakt een Windows 11-VM zonder openbaar adres en verwijdert NIC en schijf mee' -Action {
    $text = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\proofs\vm.template.json'))
    $template = $text | ConvertFrom-Json
    $types = @($template.resources | ForEach-Object { $_.type })
    Assert-Equal 'Microsoft.Network/networkInterfaces,Microsoft.Compute/virtualMachines' ($types -join ',') `
        'alleen een NIC en een VM'
    Assert-True -Condition ($text -notmatch 'publicIPAddress') -Message 'geen openbaar adres'
    Assert-Equal 2 ([regex]::Matches($text, '"deleteOption": "Delete"').Count) `
        'schijf en NIC gaan met de VM mee weg'
    Assert-True -Condition ($text -match '"securityType": "TrustedLaunch"') -Message 'Trusted Launch'
    Assert-True -Condition ($text -notmatch '(?i)westeurope|swedencentral|northeurope') `
        -Message 'het sjabloon bevat geen vaste regio'
    $vm = @($template.resources | Where-Object { $_.type -eq 'Microsoft.Compute/virtualMachines' })[0]
    Assert-Equal "[parameters('tags')]" $vm.tags 'de tags komen uit de parameter'
    Assert-True -Condition ($text -match '"windowsConfiguration"' -and $text -notmatch '(?i)linuxConfiguration|ubuntu|canonical') `
        -Message 'een Windows-VM, geen Linux'
    Assert-Equal 'Windows_Client' $vm.properties.licenseType 'de licentie van Windows 11 als client'
    Assert-Equal "[if(empty(parameters('computerName')), take(parameters('vmName'), 15), parameters('computerName'))]" $vm.properties.osProfile.computerName `
        'de computernaam is de eerste 15 tekens van de VM-naam, of de naam die de AVD-proef meegeeft'
    Assert-Equal 15 ([int] $template.parameters.computerName.maxLength) `
        'een Windows-computernaam is hoogstens 15 tekens, ook als de aanroeper hem kiest'
    Assert-Equal "[parameters('imageReference')]" $vm.properties.storageProfile.imageReference `
        'de image komt uit de parameter'
    Assert-Equal "[parameters('diskControllerType')]" $vm.properties.storageProfile.diskControllerType `
        'de schijfcontroller komt uit de parameter'
    $nic = @($template.resources | Where-Object { $_.type -eq 'Microsoft.Network/networkInterfaces' })[0]
    Assert-True -Condition ($nic.properties.enableAcceleratedNetworking -eq "[parameters('acceleratedNetworking')]" -and
        $template.parameters.acceleratedNetworking.defaultValue -eq $false) `
        -Message 'versneld netwerken komt uit de parameter en is zonder die uit'
    foreach ($name in @('imageReference', 'diskControllerType')) {
        Assert-True -Condition ($null -eq $template.parameters.$name.PSObject.Properties['defaultValue']) `
            -Message "de parameter $name heeft geen standaardwaarde"
    }
    Assert-Equal 'SCSI,NVMe' (@($template.parameters.diskControllerType.allowedValues) -join ',') `
        'alleen SCSI en NVMe zijn toegestaan'
}

Invoke-RiseTest -Name 'Proof: de workflow draait alleen na handmatige start, goedkeuring en met vastgezette acties' -Action {
    $text = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..\.github\workflows\proof-vm-creation.yml'))
    Assert-True -Condition ($text -match '(?m)^  workflow_dispatch:') -Message 'handmatige start'
    Assert-True -Condition ($text -notmatch '(?m)^  (push|pull_request|schedule):') `
        -Message 'geen automatische start'
    Assert-True -Condition ($text -match '(?m)^    environment: azure-proof$') -Message 'de environment met goedkeuring'
    Assert-Equal 1 ([regex]::Matches($text, '(?m)^\s+environment:')).Count 'alleen de Azure-job heeft een environment'
    Assert-Equal 1 ([regex]::Matches($text, '(?m)^      id-token: write$')).Count 'alleen de Azure-job meldt zich aan bij Azure'
    Assert-True -Condition ($text -match '(?m)^    needs: check$') -Message 'de Azure-job wacht op de controle zonder Azure'
    Assert-True -Condition ($text -match '(?m)^  group: \$\{\{ inputs\.include_image_regions && ''rise-azure'' \|\| ''rise-azure-engine'' \}\}\s*$' -and $text -match 'cancel-in-progress: false') `
        -Message 'een eigen wachtrij voor de engine, en de wachtrij van de image-runs alleen met include_image_regions'
    Assert-True -Condition ($text -match '(?m)^      id-token: write$') -Message 'OIDC op jobniveau'
    Assert-True -Condition ($text -notmatch '(?m)^permissions:\s*\r?\n(?:  .*\r?\n)*  id-token') `
        -Message 'geen id-token op workflowniveau'
    foreach ($line in @($text -split "`n" | Where-Object { $_ -match '^\s+uses:' })) {
        Assert-True -Condition ($line -match '@[0-9a-f]{40}\s+#') `
            -Message "actie is op een commit vastgezet: $($line.Trim())"
    }
    $lines = @($text -split "`r?`n")
    for ($index = 0; $index -lt $lines.Count; $index++) {
        if ($lines[$index] -notmatch '^(?<indent>\s+)run:\s*(?<value>.*)$') {
            continue
        }
        $indent = $Matches['indent'].Length
        $body = [System.Collections.Generic.List[string]]::new()
        $body.Add($Matches['value'])
        for ($next = $index + 1; $next -lt $lines.Count; $next++) {
            if ($lines[$next].Trim() -and
                ($lines[$next].Length - $lines[$next].TrimStart().Length) -le $indent) {
                break
            }
            $body.Add($lines[$next])
        }
        Assert-True -Condition (($body -join "`n") -notmatch '\$\{\{') `
            -Message 'invoer gaat via env en niet rechtstreeks in een opdracht'
    }
    Assert-True -Condition ($text -match '(?s)- name: Clean up\s+if: \$\{\{ always\(\) && steps\.login\.outcome == ''success'' \}\}') `
        -Message 'het opruimen draait altijd, ook na een mislukking of annulering, zodra de eerste aanmelding gelukt is'
    Assert-True -Condition ($text -match '(?m)^    if: \$\{\{ github\.ref == ''refs/heads/main'' \}\}\s*$' -and $text -notmatch '(?m)^    if: .*always\(\)') `
        -Message 'de Azure-job heeft geen always(): met always() overleeft de job een annulering en stopt de lopende stap niet, ook niet met success() && !cancelled() op de stappen (gemeten in runs 51736681836 en 51741020920)'
    $azureJob = $text.Substring($text.IndexOf("`n  vm-creation:"))
    $azureSteps = @($azureJob -split '(?m)^      - name: ' | Select-Object -Skip 1)
    Assert-True -Condition ($azureSteps.Count -ge 8) -Message 'de Azure-job heeft zijn stappen'
    foreach ($step in $azureSteps) {
        $stepName = ($step -split "`r?`n")[0]
        $stepCondition = [regex]::Match($step, '(?m)^        if: (?<value>[^\r\n]+)').Groups['value'].Value.Trim()
        if ($stepName -match '^(Sign in to Azure again|Sign in to Azure a third|Clean up)') {
            Assert-True -Condition ($stepCondition -match '^\$\{\{ always\(\) && steps\.login\.outcome == ''success''') `
                -Message "de opruimstap '$stepName' draait na een annulering, zodra de eerste aanmelding gelukt is"
        }
        elseif ($stepName -match '^Upload the sealed Code Integrity export') {
            Assert-Equal '${{ !cancelled() && inputs.ci_scope == ''all'' }}' $stepCondition `
                "de uploadstap '$stepName' draait ook na een mislukte proef, niet na een annulering, en alleen bij ci_scope all"
        }
        else {
            Assert-Equal '' $stepCondition "de stap '$stepName' heeft geen eigen voorwaarde: een annulering stopt hem, en alleen de opruimstappen draaien daarna"
        }
    }
    Assert-Equal 1 ([regex]::Matches($text, '(?m)^        uses: actions/upload-artifact@')).Count 'er is een artifact: de versleutelde export'
    Assert-True -Condition ($text -match '(?m)^          path: \$\{\{ runner\.temp \}\}/rise-ci-export/ci-export\.sealed\.json\s*$' -and
        $text -match '(?m)^          retention-days: 1\s*$') `
        -Message 'het artifact bevat alleen het versleutelde bestand en blijft een dag'
    Assert-Equal 3 ([regex]::Matches($text, '(?m)^        uses: azure/login@')).Count `
        'drie aanmeldingen: een voor de proef, een nieuwe voor het opruimen en een tweede poging daarvan'
    Assert-True -Condition ($text -match '(?s)- name: Sign in to Azure again for the cleanup\s+id: login-again\s+if: \$\{\{ always\(\) && steps\.login\.outcome == ''success'' \}\}\s+continue-on-error: true') `
        -Message 'de tweede aanmelding mag mislukken: dan blijft de eerste sessie staan'
    Assert-True -Condition ($text -match '(?s)\n  check:.*Get-ProofRegionList.*\n  vm-creation:') `
        -Message 'de invoer wordt gecontroleerd in de job vóór de goedkeuring'
    Assert-True -Condition ($text -match '(?m)^      image:\s*$' -and $text -match '(?m)^        default: MicrosoftWindowsDesktop:windows-11:win11-25h2-ent:latest\s*$') `
        -Message 'het image is een invoer, met een Marketplace-URN als standaard'
    Assert-True -Condition ($text -match '(?s)\n  check:.*Test-ProofImageInput.*\n  vm-creation:') `
        -Message 'het image wordt gecontroleerd in de job vóór de goedkeuring'
    Assert-True -Condition ($text -match '-Image \$env:RISE_PROOF_IMAGE') -Message 'het image gaat via een omgevingsvariabele naar de proef'
}

Invoke-RiseTest -Name 'Proof: de proef blijft uit de regio''s van het image tenzij iemand ze kiest, en de controle vóór de goedkeuring dwingt dat af' -Action {
    $text = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..\.github\workflows\proof-vm-creation.yml'))
    Assert-True -Condition ($text -match '(?s)\n      include_image_regions:\s*\r?\n.*?\n        default: false\s*\r?\n        type: boolean') `
        -Message 'include_image_regions is een schakelaar die uit staat'
    Assert-True -Condition ($text -match '(?s)\n  check:.*Get-ProofImageRegions.*Assert-ProofRegionPartition.*\n  vm-creation:') `
        -Message 'de regio''s van het image worden gecontroleerd in de job vóór de goedkeuring'
    Assert-True -Condition ($text -match '-IncludeImageRegions:\(\[bool\]::Parse\(\$env:RISE_PROOF_INCLUDE_IMAGE_REGIONS\)\)') `
        -Message 'de schakelaar gaat via een omgevingsvariabele'
    $imageRegions = @(Get-ProofImageRegions -ConfigDirectory (Join-Path $script:Repository 'image\config'))
    Assert-True -Condition ($imageRegions -contains 'westeurope') -Message 'de regio van de smoke-configuratie staat erbij'
    Assert-True -Condition ($text -match '(?s)\n      regions:\s*\r?\n.*?\n        default: (?<list>[a-z0-9,]+)\s*\r?\n') `
        -Message 'regions heeft een standaardlijst'
    $defaults = @(Get-ProofRegionList -Regions $Matches['list'])
    Assert-Equal 0 @($defaults | Where-Object { $_ -in $imageRegions }).Count `
        'de standaardlijst bevat geen regio van het image'
    Assert-True -Condition ($defaults.Count -ge 2) -Message 'de standaardlijst heeft genoeg regio''s voor een verdeling'
}

Invoke-RiseTest -Name 'Proof: Get-ProofImageRegions leest elke locatie en doelregio uit de image-configuraties' -Action {
    $directory = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-image-regions-' + [guid]::NewGuid().ToString('N'))
    [void] [System.IO.Directory]::CreateDirectory((Join-Path $directory 'sub'))
    try {
        $one = '{ "galleries": [ { "location": "westeurope", "targetRegions": [ { "name": "westeurope" }, { "name": "northeurope", "replicaCount": 1 } ] } ], "other": { "location": "Europe/Amsterdam" } }'
        $two = '{ "galleries": [ { "location": "swedencentral", "targetRegions": [ { "name": "swedencentral" } ] } ], "postBuild": { "location": 7, "name": "uksouth" } }'
        [System.IO.File]::WriteAllText((Join-Path $directory 'one.json'), $one, $script:Utf8)
        [System.IO.File]::WriteAllText((Join-Path $directory 'sub\two.json'), $two, $script:Utf8)
        $regions = @(Get-ProofImageRegions -ConfigDirectory $directory)
        Assert-Equal 'northeurope,swedencentral,westeurope' ($regions -join ',') `
            'locaties en doelregio''s, zonder iets wat geen regio is of geen locatie of doelregio'

        [System.IO.File]::WriteAllText((Join-Path $directory 'bad.json'), '{ geen json', $script:Utf8)
        $thrown = $null
        try { [void] (Get-ProofImageRegions -ConfigDirectory $directory) }
        catch { $thrown = $_.Exception.Message }
        Assert-True -Condition ($null -ne $thrown -and $thrown -like '*bad.json*') `
            -Message 'een configuratie die niet te lezen is, stopt de controle in plaats van een regio te missen'
        Remove-Item -LiteralPath (Join-Path $directory 'bad.json') -Force

        foreach ($file in @(Get-ChildItem -LiteralPath $directory -Filter '*.json' -File -Recurse)) {
            Remove-Item -LiteralPath $file.FullName -Force
        }
        $thrown = $null
        try { [void] (Get-ProofImageRegions -ConfigDirectory $directory) }
        catch { $thrown = $_.Exception.Message }
        Assert-True -Condition ($null -ne $thrown) -Message 'zonder regio in de configuraties is er niets om op te vertrouwen'

        $thrown = $null
        try { [void] (Get-ProofImageRegions -ConfigDirectory (Join-Path $directory 'bestaat-niet')) }
        catch { $thrown = $_.Exception.Message }
        Assert-True -Condition ($null -ne $thrown) -Message 'een ontbrekende map stopt de controle'
    }
    finally {
        Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Invoke-RiseTest -Name 'Proof: Assert-ProofRegionPartition weigert een regio van het image zonder schakelaar en laat haar met schakelaar door' -Action {
    $image = @('swedencentral', 'westeurope')
    $overlap = @(Assert-ProofRegionPartition -Regions @('northeurope', 'uksouth') -ImageRegions $image)
    Assert-Equal 0 $overlap.Count 'geen overlap, geen bezwaar'

    $thrown = $null
    try { [void] (Assert-ProofRegionPartition -Regions @('northeurope', 'westeurope') -ImageRegions $image) }
    catch { $thrown = $_.Exception.Message }
    Assert-True -Condition ($null -ne $thrown -and $thrown -like '*westeurope*' -and $thrown -like '*include_image_regions*') `
        -Message 'een regio van het image zonder schakelaar wordt geweigerd, met de naam en de schakelaar in de melding'
    Assert-True -Condition ($thrown -notlike '*northeurope*') -Message 'de melding noemt alleen de regio''s die botsen'

    $overlap = @(Assert-ProofRegionPartition -Regions @('northeurope', 'westeurope') -ImageRegions $image -IncludeImageRegions)
    Assert-Equal 'westeurope' ($overlap -join ',') 'met de schakelaar mag het, en de overlap wordt teruggegeven'
}

Invoke-RiseTest -Name 'Proof: Nederlandse tekst bevat de verboden woorden niet' -Action {
    foreach ($file in @(
        'deploy\lib\RiseProof.psm1',
        'deploy\lib\RiseAvdProof.psm1',
        'deploy\proofs\Invoke-VmCreationProof.ps1',
        '.github\workflows\proof-vm-creation.yml',
        'deploy\lib\RiseEngineProof.psm1',
        'deploy\proofs\Invoke-EngineHostProof.ps1',
        '.github\workflows\proof-engine-host.yml',
        'deploy\proofs\Invoke-ImageRegionsProof.ps1',
        '.github\workflows\proof-image-regions.yml',
        'deploy\network\New-RiseExamNetwork.ps1',
        '.github\workflows\exam-network.yml',
        'deploy\app\static-web-app.bicep',
        '.github\workflows\app-demo.yml'
    )) {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:Repository $file))
        Assert-True -Condition ($text -notmatch '(?i)\bdus\b|bovendien|verlopen') `
            -Message "$file bevat een verboden woord"
    }
}

Invoke-RiseTest -Name 'Proof: een VM-ronde leest uitkomst, foutklasse en seconden per VM' -Action {
    Reset-ProofFake
    $global:PROOF_FAKE.Behavior = {
        param($Parameters)
        switch ($Parameters.Name) {
            'riseproof-01' { @{ Outcome = 'Succeeded' } }
            'riseproof-02' {
                @{
                    Outcome = 'Failed'
                    Error = @{
                        code = 'DeploymentFailed'
                        message = 'At least one resource deployment operation failed.'
                        details = @(@{ code = 'Conflict'; message = '{"error":{"code":"AllocationFailed"}}' })
                    }
                }
            }
            'riseproof-03' {
                @{
                    Outcome = 'SubmitFailure'
                    Text = '(InvalidTemplateDeployment) The template deployment is not valid. (RequestDisallowedByPolicy) Resource was disallowed by policy.'
                }
            }
            default { @{ Outcome = 'Hang' } }
        }
    }
    $adminSecret = 'Pw-Voor-De-Test-9!aZ'
    $vms = @(
        (New-TestProofVm -Name 'riseproof-01'),
        (New-TestProofVm -Name 'riseproof-02' -Zone '2'),
        (New-TestProofVm -Name 'riseproof-03' -Region 'westeurope' -Zone 'none'),
        (New-TestProofVm -Name 'riseproof-04')
    )
    $results = @(Invoke-ProofVmRound `
        -Vms $vms `
        -SubscriptionId $script:TestSubscription `
        -TemplatePath (Join-Path $PSScriptRoot '..\proofs\vm.template.json') `
        -Tags (Get-ProofTags -RunTag 'r1a1' -DeleteAfter '2027-01-01') `
        -Password $adminSecret `
        -TimeoutMinutes 0.01 `
        -PollSeconds 0)
    Assert-Equal 4 $results.Count 'elke VM heeft een uitkomst'
    Assert-Equal 'geslaagd' $results[0].Status 'VM 1 slaagt'
    Assert-Equal 90 ([int] $results[0].Seconds) 'de duur komt uit de deployment'
    Assert-Equal 'mislukt' $results[1].Status 'VM 2 mislukt'
    Assert-Equal 'capacity' $results[1].Class 'VM 2: capaciteit'
    Assert-Equal 'AllocationFailed' $results[1].Code 'VM 2: foutcode'
    Assert-Equal 'policy' $results[2].Class 'VM 3: beleid, al bij de aanvraag'
    Assert-Equal 'timeout' $results[3].Class 'VM 4: tijdslimiet'
    $creates = @($global:PROOF_FAKE.Calls | Where-Object { ($_ -join ' ') -like 'deployment group create*' })
    Assert-Equal 4 $creates.Count 'vier aanvragen'
    foreach ($call in $creates) {
        Assert-True -Condition ($call -contains '--no-wait') -Message 'zonder te wachten'
        $index = [Array]::IndexOf($call, '--parameters')
        Assert-True -Condition ($call[$index + 1].StartsWith('@')) -Message 'parameters als bestand'
        Assert-True -Condition (($call -join ' ') -notlike "*$adminSecret*") `
            -Message 'het wachtwoord staat niet op de opdrachtregel'
    }
    Remove-RiseJsonArgumentFiles
}

Invoke-RiseTest -Name 'Proof: de reden van een mislukte VM komt uit de operaties van de deployment' -Action {
    $adminSecret = 'Pw-Voor-De-Test-9!aZ'
    foreach ($case in @(
        @{ Code = 'ZonalAllocationFailed'; Class = 'zone'; Expected = 'ZonalAllocationFailed' },
        @{ Code = 'VeryNewFailure'; Class = 'unknown'; Expected = 'ResourceDeploymentFailure>ResourceOperationFailure>VeryNewFailure' }
    )) {
        Reset-ProofFake
        $detailCode = $case.Code
        $global:PROOF_FAKE.Behavior = {
            param($Parameters)
            @{
                Outcome = 'Failed'
                Error = @{
                    code = 'ResourceDeploymentFailure'
                    message = 'The resource write operation failed to complete successfully.'
                }
                Operations = @(
                    @{ properties = @{ provisioningState = 'Succeeded'; statusMessage = $null } },
                    @{
                        properties = @{
                            provisioningState = 'Failed'
                            statusMessage = @{
                                status = 'Failed'
                                error = [ordered]@{
                                    code = 'ResourceOperationFailure'
                                    message = 'The resource operation completed with terminal provisioning state Failed.'
                                    details = @([ordered]@{ code = $detailCode; message = 'Er is iets misgegaan met deze VM-maat.' })
                                }
                            }
                        }
                    }
                )
            }
        }.GetNewClosure()
        $results = @(Invoke-ProofVmRound `
            -Vms @((New-TestProofVm -Name 'riseproof-01' -Zone '2')) `
            -SubscriptionId $script:TestSubscription `
            -TemplatePath (Join-Path $PSScriptRoot '..\proofs\vm.template.json') `
            -Tags (Get-ProofTags -RunTag 'r1a1' -DeleteAfter '2027-01-01') `
            -Password $adminSecret `
            -TimeoutMinutes 0.01 `
            -PollSeconds 0)
        Assert-Equal 'mislukt' $results[0].Status 'de VM mislukte'
        Assert-Equal $case.Class $results[0].Class "klasse uit de operatie ($($case.Code))"
        Assert-Equal $case.Expected $results[0].Code "foutcode uit de operatie ($($case.Code))"
        Remove-RiseJsonArgumentFiles
    }
}

Invoke-RiseTest -Name 'Proof: opruimen verwijdert alleen groepen met de RISE-tags van de proef' -Action {
    Reset-ProofFake
    Add-ProofFakeGroup -Name 'rg-riseproof-r1a1-one'
    Add-ProofFakeGroup -Name 'rg-riseproof-r1a1-two' -Tags @{ 'rise-owner' = 'iemand'; 'rise-purpose' = 'proof-vm' }
    Add-ProofFakeGroup -Name 'rg-andere-groep'
    $result = Remove-ProofGroups `
        -Names @('rg-riseproof-r1a1-one', 'rg-riseproof-r1a1-two', 'rg-andere-groep', 'rg-riseproof-r1a1-bestaat-niet') `
        -SubscriptionId $script:TestSubscription `
        -TimeoutMinutes 0.5 `
        -PollSeconds 0
    Assert-Equal 'rg-riseproof-r1a1-one' ($result.Requested -join ',') 'een groep wordt verwijderd'
    Assert-Equal 0 @($result.Remaining).Count 'na controle is de groep weg'
    Assert-Equal 'rg-andere-groep,rg-riseproof-r1a1-two' (($result.Skipped | Sort-Object) -join ',') `
        'een groep van een ander of buiten het voorvoegsel blijft staan'
    $deletes = @($global:PROOF_FAKE.Calls | Where-Object { ($_ -join ' ') -like 'group delete*' })
    Assert-Equal 1 $deletes.Count 'een verwijderopdracht'

    Add-ProofFakeGroup -Name 'rg-riseproof-old-1' -Tags @{ 'rise-owner' = 'rise'; 'rise-purpose' = 'proof-vm'; 'rise-run' = 'r9a1'; 'delete-after' = '2026-01-01' }
    Add-ProofFakeGroup -Name 'rg-riseproof-new-1' -Tags @{ 'rise-owner' = 'rise'; 'rise-purpose' = 'proof-vm'; 'rise-run' = 'r9a2'; 'delete-after' = '2999-01-01' }
    Add-ProofFakeGroup -Name 'rg-riseproof-old-2' -Tags @{ 'rise-owner' = 'ander'; 'rise-purpose' = 'proof-vm'; 'rise-run' = 'r9a3'; 'delete-after' = '2026-01-01' }
    Add-ProofFakeGroup -Name 'rg-riseproof-image-1' -Tags @{ 'rise-owner' = 'rise'; 'rise-purpose' = 'proof-vm'; 'delete-after' = '2026-01-01' }
    Add-ProofFakeGroup -Name 'rg-riseproof-today-1' -Tags @{ 'rise-owner' = 'rise'; 'rise-purpose' = 'proof-vm'; 'rise-run' = 'r9a4'; 'delete-after' = '2026-12-23' }
    Add-ProofFakeGroup -Name 'rg-riseproof-self-1' -Tags @{ 'rise-owner' = 'rise'; 'rise-purpose' = 'proof-vm'; 'rise-run' = 'r9a5'; 'delete-after' = '2026-12-23' }
    $expired = @(Get-ProofExpiredGroups `
        -SubscriptionId $script:TestSubscription `
        -TodayUtc ([datetime] '2026-12-23') `
        -ExcludeRunTag 'r9a5')
    Assert-Equal 'rg-riseproof-old-1,rg-riseproof-today-1' (($expired | Sort-Object) -join ',') `
        'alleen een eerdere run van RISE met delete-after vandaag of eerder; niet de eigen run en geen groep zonder rise-run'

    Add-ProofFakeGroup -Name 'rg-riseproof-r2a1-mine' -Tags @{ 'rise-owner' = 'rise'; 'rise-purpose' = 'proof-vm'; 'rise-run' = 'r2a1' }
    Add-ProofFakeGroup -Name 'rg-riseproof-r3a1-other' -Tags @{ 'rise-owner' = 'rise'; 'rise-purpose' = 'proof-vm'; 'rise-run' = 'r3a1' }
    $mine = Remove-ProofGroups `
        -Names @('rg-riseproof-r2a1-mine', 'rg-riseproof-r3a1-other') `
        -SubscriptionId $script:TestSubscription `
        -RunTag 'r2a1' `
        -TimeoutMinutes 0.5 `
        -PollSeconds 0
    Assert-Equal 'rg-riseproof-r2a1-mine' ($mine.Requested -join ',') 'met een run-tag gaat alleen de groep van die run weg'
    Assert-Equal 'rg-riseproof-r3a1-other' ($mine.Skipped -join ',') 'een groep van een andere run blijft staan'

    Add-ProofFakeGroup -Name 'rg-riseproof-r4a1-vaag'
    $global:PROOF_FAKE.ShowFails = @('rg-riseproof-r4a1-vaag')
    $unreadable = Remove-ProofGroups `
        -Names @('rg-riseproof-r4a1-vaag') `
        -SubscriptionId $script:TestSubscription `
        -TimeoutMinutes 0.5 `
        -PollSeconds 0
    Assert-Equal 'rg-riseproof-r4a1-vaag' ($unreadable.Failed -join ',') `
        'een groep die niet te lezen is, telt als mislukt en niet als weg'

    $global:PROOF_FAKE.Groups['rg-riseproof-bestaat'] = @{ Tags = @{}; Deleting = 0; Gone = $false }
    $refused = $false
    try {
        New-ProofNetwork `
            -Item ([pscustomobject]@{ ResourceGroup = 'rg-riseproof-bestaat'; Region = 'westeurope'; Nsg = 'n'; VirtualNetwork = 'v'; Subnet = 's'; AddressSpace = '10.0.0.0/24'; SubnetPrefix = '10.0.0.0/27' }) `
            -SubscriptionId $script:TestSubscription `
            -Tags (Get-ProofTags -RunTag 'r1a1' -DeleteAfter '2027-01-01')
    }
    catch {
        $refused = $true
    }
    Assert-True -Condition $refused -Message 'een bestaande groep wordt niet hergetagd'
    Assert-Equal 0 @($global:PROOF_FAKE.Calls | Where-Object { ($_ -join ' ') -like 'group create*' }).Count `
        'er is geen groep aangemaakt'
}

Invoke-RiseTest -Name 'Proof: het testnetwerk krijgt zijn NSG bij het maken van het subnet' -Action {
    Reset-ProofFake
    $item = [pscustomobject]@{
        ResourceGroup = 'rg-riseproof-r1a1-westeurope'
        Region = 'westeurope'
        Nsg = 'nsg-riseproof-westeurope'
        VirtualNetwork = 'vnet-riseproof-westeurope'
        Subnet = 'snet-vms'
        AddressSpace = '10.0.0.0/24'
        SubnetPrefix = '10.0.0.0/27'
    }
    New-ProofNetwork `
        -Item $item `
        -SubscriptionId $script:TestSubscription `
        -Tags (Get-ProofTags -RunTag 'r1a1' -DeleteAfter '2027-01-01')
    $commands = @($global:PROOF_FAKE.Calls | ForEach-Object { $_ -join ' ' })
    $nsgIndex = -1
    $vnetIndex = -1
    for ($index = 0; $index -lt $commands.Count; $index++) {
        if ($nsgIndex -lt 0 -and $commands[$index] -like 'network nsg create*') { $nsgIndex = $index }
        if ($vnetIndex -lt 0 -and $commands[$index] -like 'network vnet create*') { $vnetIndex = $index }
    }
    Assert-True -Condition ($nsgIndex -ge 0 -and $vnetIndex -gt $nsgIndex) `
        -Message 'de NSG bestaat vóór het virtuele netwerk'
    Assert-True -Condition ($commands[$vnetIndex] -like '*--subnet-name snet-vms*--network-security-group nsg-riseproof-westeurope*') `
        -Message 'het subnet krijgt de NSG in dezelfde aanvraag'
    Assert-Equal 0 @($commands | Where-Object { $_ -like 'network vnet subnet*' }).Count `
        'er is geen aparte koppeling achteraf'
}

Invoke-RiseTest -Name 'Proof: een mislukte netwerkstap noemt de stap en de klasse of code, niet de tekst van Azure' -Action {
    $item = [pscustomobject]@{
        ResourceGroup = 'rg-riseproof-r1a1-westeurope'
        Region = 'westeurope'
        Nsg = 'nsg-riseproof-westeurope'
        VirtualNetwork = 'vnet-riseproof-westeurope'
        Subnet = 'snet-vms'
        AddressSpace = '10.0.0.0/24'
        SubnetPrefix = '10.0.0.0/27'
    }
    foreach ($case in @(
        @{ Text = "(RequestDisallowedByPolicy) Resource /subscriptions/$script:TestSubscription/resourceGroups/x was disallowed by policy."; Expect = 'policy (RequestDisallowedByPolicy)' },
        @{ Text = "(InvalidTemplateDeployment) iets met /subscriptions/$script:TestSubscription"; Expect = 'code InvalidTemplateDeployment' },
        @{ Text = "Code: AddressSpaceOverlap op /subscriptions/$script:TestSubscription"; Expect = 'code AddressSpaceOverlap' },
        @{ Text = "een tekst zonder code, met /subscriptions/$script:TestSubscription"; Expect = 'reden onbekend' }
    )) {
        Reset-ProofFake
        $global:PROOF_FAKE.FailPrefix = 'network vnet create'
        $global:PROOF_FAKE.FailText = $case.Text
        $message = ''
        try {
            New-ProofNetwork `
                -Item $item `
                -SubscriptionId $script:TestSubscription `
                -Tags (Get-ProofTags -RunTag 'r1a1' -DeleteAfter '2027-01-01')
        }
        catch {
            $message = $_.Exception.Message
        }
        Assert-True -Condition ($message -like "Netwerkstap 'vnet create' mislukte: $($case.Expect).") `
            -Message "de melding noemt stap en reden ($($case.Expect)): $message"
        Assert-True -Condition ($message -notlike "*$script:TestSubscription*") `
            -Message 'de tekst van Azure staat niet in de melding'
    }
}

Invoke-RiseTest -Name 'Collector: de prijs-API wordt na een 429 opnieuw geprobeerd, en een andere clientfout is definitief' -Action {
    $collector = Join-Path $script:Repository 'tools\Collect-AzureCatalog.ps1'
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($collector, [ref] $tokens, [ref] $parseErrors)
    $definition = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -eq 'Invoke-PriceGet'
    }, $true)
    Assert-True -Condition ($null -ne $definition) -Message 'Invoke-PriceGet staat in het script'
    . ([scriptblock]::Create($definition.Extent.Text))

    function Invoke-RestMethod {
        param($Method, $Uri, $TimeoutSec, [switch] $SkipHttpErrorCheck, $StatusCodeVariable, $ResponseHeadersVariable)
        $fake = $global:PRICE_FAKE
        $fake.Calls++
        $answer = $fake.Answers[[Math]::Min($fake.Calls - 1, $fake.Answers.Count - 1)]
        if ($answer.ContainsKey('Throw')) {
            throw 'netwerkfout'
        }
        Set-Variable -Name $StatusCodeVariable -Value $answer.Status -Scope 1
        Set-Variable -Name $ResponseHeadersVariable -Value $answer.Headers -Scope 1
        return $answer.Body
    }
    function Start-Sleep {
        param($Seconds)
        $global:PRICE_FAKE.Sleeps.Add([int] $Seconds)
    }
    function Write-Host {
        param([Parameter(ValueFromRemainingArguments)] $Object)
    }

    $busy = @{ Status = 429; Headers = @{}; Body = 'Too many requests' }
    $global:PRICE_FAKE = @{
        Calls = 0
        Sleeps = [System.Collections.Generic.List[int]]::new()
        Answers = @(
            $busy,
            @{ Status = 429; Headers = @{ 'retry-after' = @('30') }; Body = 'Too many requests' },
            @{ Status = 200; Headers = @{}; Body = 'prijzen' }
        )
    }
    Assert-Equal 'prijzen' (Invoke-PriceGet 'https://example.invalid/prices') 'na twee keer 429 komt het antwoord'
    Assert-Equal '5,30' ($global:PRICE_FAKE.Sleeps -join ',') 'de tweede wachttijd volgt Retry-After'

    $global:PRICE_FAKE = @{
        Calls = 0
        Sleeps = [System.Collections.Generic.List[int]]::new()
        Answers = @(@{ Throw = $true }, @{ Status = 200; Headers = @{}; Body = 'prijzen' })
    }
    Assert-Equal 'prijzen' (Invoke-PriceGet 'https://example.invalid/prices') 'een mislukte verbinding wordt opnieuw geprobeerd'
    Assert-Equal '5' ($global:PRICE_FAKE.Sleeps -join ',') 'een wachttijd na de mislukte verbinding'

    $global:PRICE_FAKE = @{
        Calls = 0
        Sleeps = [System.Collections.Generic.List[int]]::new()
        Answers = @(@{ Status = 400; Headers = @{}; Body = 'Bad request' })
    }
    $final = $false
    try { [void] (Invoke-PriceGet 'https://example.invalid/prices') } catch { $final = $true }
    Assert-True -Condition $final -Message 'status 400 is definitief'
    Assert-Equal 1 $global:PRICE_FAKE.Calls 'status 400 wordt niet opnieuw geprobeerd'

    $global:PRICE_FAKE = @{
        Calls = 0
        Sleeps = [System.Collections.Generic.List[int]]::new()
        Answers = @($busy)
    }
    $gaveUp = $false
    try { [void] (Invoke-PriceGet 'https://example.invalid/prices') } catch { $gaveUp = $true }
    Assert-True -Condition $gaveUp -Message 'het blijft niet eeuwig proberen'
    Assert-Equal 8 $global:PRICE_FAKE.Calls 'acht pogingen'
    Assert-Equal '5,10,20,40,60,90,120' ($global:PRICE_FAKE.Sleeps -join ',') 'de wachttijden lopen op'
    Remove-Variable -Name PRICE_FAKE -Scope Global
}

Invoke-RiseTest -Name 'Collector: een image geeft zijn schijfcontrollers en een gallery-ID komt niet in het log of de melding' -Action {
    $collector = Join-Path $script:Repository 'tools\Collect-AzureCatalog.ps1'
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($collector, [ref] $tokens, [ref] $parseErrors)
    foreach ($name in 'Invoke-AzShow', 'Get-JsonValue', 'ConvertTo-RegionName', 'ConvertTo-ObjectList', 'Get-ImageFacts') {
        $definition = $ast.Find({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq $name
        }, $true)
        Assert-True -Condition ($null -ne $definition) -Message "$name staat in het script"
        . ([scriptblock]::Create($definition.Extent.Text))
    }
    foreach ($name in 'MarketplaceUrnPattern', 'GalleryImagePattern', 'GalleryApiVersion') {
        $assignment = $ast.Find({
            param($node)
            $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                $node.Left.Extent.Text -eq "`$$name"
        }, $true)
        Assert-True -Condition ($null -ne $assignment) -Message "$name staat in het script"
        . ([scriptblock]::Create($assignment.Extent.Text))
    }

    $originalAz = (Get-Command -Name az -CommandType Function).ScriptBlock
    $global:IMAGE_FAKE = @{
        Calls = [System.Collections.Generic.List[object]]::new()
        Hosts = [System.Collections.Generic.List[string]]::new()
        Sleeps = [System.Collections.Generic.List[int]]::new()
        FailTimes = 0
        Definition = @{
            name = 'definitie'
            properties = @{
                features = @(
                    @{ name = 'SecurityType'; value = 'TrustedLaunchSupported' },
                    @{ name = 'DiskControllerType'; value = 'SCSI, NVMe' }
                )
            }
        }
        Version = @{
            name = '2026.12.1'
            provisioningState = 'Succeeded'
            publishingProfile = @{
                targetRegions = @(
                    @{ name = 'West Europe'; regionalReplicaCount = 1 },
                    @{ name = 'Sweden Central'; regionalReplicaCount = 1 }
                )
            }
            replicationStatus = @{
                aggregatedState = 'Completed'
                summary = @(
                    @{ region = 'West Europe'; state = 'Completed'; progress = 100 },
                    @{ region = 'Sweden Central'; state = 'Completed'; progress = 100 }
                )
            }
        }
    }
    function global:az {
        $fake = $global:IMAGE_FAKE
        $words = @($args | ForEach-Object { [string] $_ })
        $fake.Calls.Add($words)
        $global:LASTEXITCODE = 0
        if ($fake.FailTimes -gt 0) {
            $fake.FailTimes--
            $global:LASTEXITCODE = 1
            return
        }
        switch (($words | Select-Object -First 3) -join ' ') {
            'vm image show' {
                @{
                    name = '26100.1.1'
                    features = @(
                        @{ name = 'IsAcceleratedNetworkSupported'; value = 'True' },
                        @{ name = 'DiskControllerTypes'; value = 'SCSI, NVMe' }
                    )
                } | ConvertTo-Json -Depth 6
                return
            }
            'resource show --ids' {
                $fake.Definition | ConvertTo-Json -Depth 6
                return
            }
            'sig image-version show' {
                $fake.Version | ConvertTo-Json -Depth 8
                return
            }
        }
        $global:LASTEXITCODE = 1
    }
    function Write-Host {
        param([Parameter(ValueFromRemainingArguments)] $Object)
        $global:IMAGE_FAKE.Hosts.Add(($Object -join ' '))
    }
    function Start-Sleep {
        param($Seconds)
        $global:IMAGE_FAKE.Sleeps.Add([int] $Seconds)
    }

    try {
        $subscription = '00000000-0000-0000-0000-000000000124'
        $urn = 'MicrosoftWindowsDesktop:windows-11:win11-25h2-ent:latest'
        $marketplace = Get-ImageFacts $urn 'swedencentral' $subscription
        Assert-Equal $urn $marketplace.reference 'de verwijzing blijft zoals ze is'
        Assert-Equal 'IsAcceleratedNetworkSupported,DiskControllerTypes' (
            ($marketplace.features | ForEach-Object { $_.name }) -join ','
        ) 'de eigenschappen staan erin zoals Azure ze geeft'
        Assert-Equal 'SCSI, NVMe' $marketplace.features[1].value 'de waarde van de schijfcontrollers'
        $call = $global:IMAGE_FAKE.Calls[0]
        Assert-Equal 'vm image show --urn' ($call[0..3] -join ' ') 'een Marketplace-image wordt met vm image show gelezen'
        Assert-Equal 'swedencentral' (Get-FakeOption -Words $call -Name '--location') 'de regio van de aanvraag'
        Assert-Equal $subscription (Get-FakeOption -Words $call -Name '--subscription') 'altijd met --subscription'
        Assert-True -Condition (@($global:IMAGE_FAKE.Hosts | Where-Object { $_ -like "*$urn*" }).Count -eq 1) `
            -Message 'een Marketplace-URN mag in het log'

        $galleryId = "/subscriptions/$subscription/resourceGroups/rg-galerie/providers/Microsoft.Compute/galleries/gal_x/images/def-x/versions/2026.12.1"
        $global:IMAGE_FAKE.Hosts.Clear()
        $gallery = Get-ImageFacts $galleryId 'swedencentral' '00000000-0000-0000-0000-000000000125'
        Assert-Equal $galleryId $gallery.reference 'de verwijzing van een gallery-versie blijft zoals ze is'
        Assert-Equal 'DiskControllerType' $gallery.features[1].name 'de eigenschap van de gallery-definitie'
        Assert-Equal 'swedencentral,westeurope' ($gallery.regions -join ',') `
            'de regio''s met een afgeronde replica, als namen zonder spaties en gesorteerd'
        $call = $global:IMAGE_FAKE.Calls[1]
        Assert-Equal 'resource show --ids' ($call[0..2] -join ' ') 'de eigenschappen komen uit de gallery-definitie'
        Assert-Equal ($galleryId -replace '/versions/.*$', '') (Get-FakeOption -Words $call -Name '--ids') `
            'de definitie, zonder de versie'
        Assert-Equal '2026-03-03' (Get-FakeOption -Words $call -Name '--api-version') 'een API die startsAtVersion geeft'
        Assert-Equal $subscription (Get-FakeOption -Words $call -Name '--subscription') `
            'het abonnement van de gallery komt uit de ID, niet uit de regio-aanvraag'
        $versionCall = $global:IMAGE_FAKE.Calls[2]
        Assert-Equal 'sig image-version show' ($versionCall[0..2] -join ' ') 'de replica''s komen uit de versie'
        Assert-Equal 'rg-galerie' (Get-FakeOption -Words $versionCall -Name '--resource-group') 'de resource group uit de ID'
        Assert-Equal 'gal_x' (Get-FakeOption -Words $versionCall -Name '--gallery-name') 'de gallery uit de ID'
        Assert-Equal 'def-x' (Get-FakeOption -Words $versionCall -Name '--gallery-image-definition') 'de definitie uit de ID'
        Assert-Equal '2026.12.1' (Get-FakeOption -Words $versionCall -Name '--gallery-image-version') 'de versie uit de ID'
        Assert-Equal 'ReplicationStatus' (Get-FakeOption -Words $versionCall -Name '--expand') 'met de stand van de replicatie'
        Assert-Equal $subscription (Get-FakeOption -Words $versionCall -Name '--subscription') 'ook de versie met --subscription'
        $logged = $global:IMAGE_FAKE.Hosts -join ' '
        Assert-True -Condition ($logged -notmatch [regex]::Escape($subscription) -and $logged -notmatch 'galerie|gal_x|def-x') `
            -Message 'het log noemt het abonnement, de groep en de gallery niet'
        Assert-True -Condition ($logged -like '*replicas in: swedencentral, westeurope*') `
            -Message 'het log noemt de regio''s van de replica''s'
        Assert-True -Condition (-not $marketplace.Contains('regions')) `
            -Message 'een Marketplace-image heeft geen regio''s: hij staat overal'

        $global:IMAGE_FAKE.Version.replicationStatus.summary[1].state = 'Running'
        $partial = Get-ImageFacts $galleryId 'swedencentral' $subscription
        Assert-Equal 'westeurope' ($partial.regions -join ',') 'een replica die nog bezig is, telt niet mee'
        Assert-True -Condition ($partial.regions -is [System.Array]) -Message 'een enkele regio blijft een lijst'
        $global:IMAGE_FAKE.Version.replicationStatus.summary[0].state = 'Failed'
        $message = ''
        try { [void] (Get-ImageFacts $galleryId 'swedencentral' $subscription) }
        catch { $message = $_.Exception.Message }
        Assert-True -Condition ($message -like '*no region with a finished replica*') `
            -Message 'zonder afgeronde replica is het image niet bruikbaar'

        $global:IMAGE_FAKE.Version.Remove('replicationStatus')
        $unknown = Get-ImageFacts $galleryId 'swedencentral' $subscription
        Assert-Equal 'swedencentral,westeurope' ($unknown.regions -join ',') `
            'zonder stand van de replicatie gelden de doelregio''s'

        $global:IMAGE_FAKE.Version.provisioningState = 'Creating'
        $message = ''
        try { [void] (Get-ImageFacts $galleryId 'swedencentral' $subscription) }
        catch { $message = $_.Exception.Message }
        Assert-True -Condition ($message -like "*not ready*'Creating'*") -Message 'een versie die nog wordt gemaakt, is niet bruikbaar'
        Assert-True -Condition ($message -notmatch [regex]::Escape($subscription) -and $message -notmatch 'galerie|gal_x|def-x') `
            -Message 'ook die melding noemt het abonnement, de groep en de gallery niet'
        $global:IMAGE_FAKE.Version.provisioningState = 'Succeeded'
        $global:IMAGE_FAKE.Version.publishingProfile = @{ targetRegions = @() }
        $message = ''
        try { [void] (Get-ImageFacts $galleryId 'swedencentral' $subscription) }
        catch { $message = $_.Exception.Message }
        Assert-True -Condition ($message -like '*no region with a finished replica*') `
            -Message 'een versie zonder doelregio''s is niet bruikbaar'
        $global:IMAGE_FAKE.Version.publishingProfile = @{ targetRegions = @(@{ name = 'West Europe' }) }

        $global:IMAGE_FAKE.Definition = @{ name = 'zonder-eigenschappen' }
        $plain = Get-ImageFacts $galleryId 'swedencentral' $subscription
        Assert-Equal 0 @($plain.features).Count 'een definitie zonder eigenschappen geeft een lege lijst'
        Assert-True -Condition ($plain.features -is [System.Array]) -Message 'de lijst blijft een lijst'

        # A feature counts from its startsAtVersion on, and the versions compare as numbers.
        $global:IMAGE_FAKE.Definition = @{
            name = 'definitie'
            properties = @{
                features = @(
                    @{ name = 'SecurityType'; value = 'TrustedLaunchSupported' },
                    @{ name = 'DiskControllerTypes'; value = 'SCSI, NVMe'; startsAtVersion = '2026.12.15' }
                )
            }
        }
        foreach ($case in @(
            @{ Version = '2026.12.2'; Names = 'SecurityType' },
            @{ Version = '2026.12.15'; Names = 'SecurityType,DiskControllerTypes' },
            @{ Version = '2027.1.0'; Names = 'SecurityType,DiskControllerTypes' }
        )) {
            $global:IMAGE_FAKE.Hosts.Clear()
            $facts = Get-ImageFacts ($galleryId -replace '2026\.12\.1$', $case.Version) 'swedencentral' $subscription
            Assert-Equal $case.Names (($facts.features | ForEach-Object { $_.name }) -join ',') "de eigenschappen van versie $($case.Version)"
            $left = @($global:IMAGE_FAKE.Hosts | Where-Object { $_ -like '*DiskControllerTypes starts at version 2026.12.15*' })
            Assert-Equal ([int] ($case.Names -eq 'SecurityType')) $left.Count "het log bij versie $($case.Version)"
            Assert-True -Condition (($global:IMAGE_FAKE.Hosts -join ' ') -notmatch [regex]::Escape($subscription)) `
                -Message 'ook die regel noemt het abonnement niet'
        }

        $global:IMAGE_FAKE.Definition.properties.features[1].startsAtVersion = 'soon'
        $message = ''
        try { [void] (Get-ImageFacts $galleryId 'swedencentral' $subscription) }
        catch { $message = $_.Exception.Message }
        Assert-True -Condition ($message -like "*startsAtVersion that is not a version: 'soon'*") `
            -Message "een startversie die geen versie is, stopt het lezen: $message"
        Assert-True -Condition ($message -notmatch [regex]::Escape($subscription) -and $message -notmatch 'galerie|gal_x|def-x') `
            -Message 'en die melding noemt het abonnement, de groep en de gallery niet'

        $global:IMAGE_FAKE.Calls.Clear()
        $global:IMAGE_FAKE.Sleeps.Clear()
        $global:IMAGE_FAKE.FailTimes = 2
        $retried = Get-ImageFacts $urn 'swedencentral' $subscription
        Assert-Equal $urn $retried.reference 'na twee mislukte pogingen lukt de derde'
        Assert-Equal '10,20' ($global:IMAGE_FAKE.Sleeps -join ',') 'de wachttijden lopen op'
        Assert-Equal 3 $global:IMAGE_FAKE.Calls.Count 'drie pogingen'

        $global:IMAGE_FAKE.Calls.Clear()
        $global:IMAGE_FAKE.FailTimes = 3
        $message = ''
        try { [void] (Get-ImageFacts $galleryId 'swedencentral' $subscription) }
        catch { $message = $_.Exception.Message }
        Assert-True -Condition ($message -like '*after 3 attempts*') -Message 'na drie pogingen stopt het'
        Assert-True -Condition ($message -notmatch [regex]::Escape($subscription) -and $message -notmatch 'galerie|gal_x|def-x') `
            -Message 'de melding noemt het abonnement, de groep en de gallery niet'
    }
    finally {
        Set-Item -Path Function:\global:az -Value $originalAz
        Remove-Variable -Name IMAGE_FAKE -Scope Global
    }

    # A wrong -ImageReference stops the whole script before it touches Azure, and the
    # message does not repeat the value (it can hold a subscription). A gallery image
    # without a version is wrong too: the replicas belong to a version.
    $powerShell = (Get-Process -Id $PID).Path
    $outputDirectory = Get-TestRuntimePath -Name 'collector-refused'
    foreach ($wrong in @(
        "/subscriptions/$subscription/resourceGroups/rg-galerie/providers/Microsoft.Compute/disks/disk-x",
        "/subscriptions/$subscription/resourceGroups/rg-galerie/providers/Microsoft.Compute/galleries/gal_x/images/def-x",
        "/subscriptions/$subscription/resourceGroups/rg-galerie/providers/Microsoft.Compute/galleries/gal_x/images/def-x/versions/latest"
    )) {
        $previousPreference = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $lines = @(& $powerShell -NoProfile -File $collector `
                -SubscriptionId $subscription `
                -Regions swedencentral `
                -OutputDirectory $outputDirectory `
                -ImageReference $wrong 2>&1)
            $exit = $LASTEXITCODE
        }
        finally {
            $ErrorActionPreference = $previousPreference
        }
        $text = ($lines | ForEach-Object { $_.ToString() }) -join ' '
        Assert-True -Condition ($exit -ne 0) -Message 'een onbekende verwijzing stopt het script'
        Assert-True -Condition ($text -like '*neither a marketplace URN*') -Message 'de melding legt uit wat mag'
        Assert-True -Condition ($text -notmatch [regex]::Escape($subscription) -and $text -notmatch 'galerie|disk-x|def-x') `
            -Message 'de melding herhaalt de verwijzing niet'
        Assert-True -Condition (-not (Test-Path -LiteralPath $outputDirectory)) -Message 'er is niets geschreven'
    }
}

Invoke-RiseTest -Name 'Collector: de intake leest staat, delegaties, DNS en peerings uit het virtuele netwerk en bewaart alleen aantallen en namen van diensten' -Action {
    $collector = Join-Path $script:Repository 'tools\Collect-AzureCatalog.ps1'
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($collector, [ref] $tokens, [ref] $parseErrors)
    foreach ($name in 'Get-JsonValue', 'ConvertTo-ObjectList', 'Get-SubnetIntake') {
        $definition = $ast.Find({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq $name
        }, $true)
        Assert-True -Condition ($null -ne $definition) -Message "$name staat in het script"
        . ([scriptblock]::Create($definition.Extent.Text))
    }

    # The shape follows the answer of Azure for a virtual network (API version 2024-05-01).
    $healthy = @'
{
  "name": "vnet-x",
  "location": "swedencentral",
  "properties": {
    "dhcpOptions": { "dnsServers": [] },
    "subnets": [
      { "name": "Avd", "properties": { "provisioningState": "Succeeded", "addressPrefix": "10.0.0.0/24", "delegations": [] } }
    ],
    "virtualNetworkPeerings": [
      { "name": "naar-hub", "properties": { "peeringState": "Connected", "peeringSyncLevel": "FullyInSync" } }
    ]
  }
}
'@ | ConvertFrom-Json -Depth 20
    $intake = Get-SubnetIntake $healthy 'avd'
    Assert-Equal 'Succeeded' $intake.provisioningState 'de staat; de naam van het subnet is niet hoofdlettergevoelig'
    Assert-Equal 0 @($intake.delegations).Count 'geen delegaties'
    Assert-Equal 0 $intake.customDnsServers 'geen eigen DNS-servers'
    Assert-Equal 0 $intake.peeringsNotInSync 'een verbonden peering die volledig in sync is, telt niet'

    $problem = @'
{
  "name": "vnet-y",
  "location": "swedencentral",
  "properties": {
    "dhcpOptions": { "dnsServers": [ "10.9.9.4", "10.9.9.5" ] },
    "subnets": [
      { "name": "andere", "properties": { "provisioningState": "Succeeded" } },
      { "name": "web", "properties": {
          "provisioningState": "Updating",
          "delegations": [ { "name": "d", "properties": { "serviceName": "Microsoft.Web/serverFarms" } } ] } }
    ],
    "virtualNetworkPeerings": [
      { "name": "goed", "properties": { "peeringState": "Connected", "peeringSyncLevel": "FullyInSync" } },
      { "name": "los", "properties": { "peeringState": "Disconnected", "peeringSyncLevel": "FullyInSync" } },
      { "name": "scheef", "properties": { "peeringState": "Connected", "peeringSyncLevel": "RemoteNotInSync" } },
      { "name": "leeg", "properties": { "peeringState": "Connected", "peeringSyncLevel": "" } },
      { "name": "oud", "properties": { "peeringState": "Connected" } }
    ]
  }
}
'@ | ConvertFrom-Json -Depth 20
    $found = Get-SubnetIntake $problem 'web'
    Assert-Equal 'Updating' $found.provisioningState 'een subnet dat nog wordt bijgewerkt'
    Assert-Equal 'Microsoft.Web/serverFarms' (@($found.delegations) -join ',') 'de dienst van de delegatie'
    Assert-Equal 2 $found.customDnsServers 'twee eigen DNS-servers'
    Assert-Equal 3 $found.peeringsNotInSync 'een losgekoppelde, een scheve en een peering met een leeg sync-niveau; zonder sync-niveau telt een verbonden peering als gezond'
    $json = ConvertTo-Json -InputObject $found -Depth 5
    Assert-True -Condition ($json -notmatch '10\.9\.9\.|los|scheef|leeg|goed') -Message 'de DNS-adressen en de namen van peerings worden niet bewaard'
    Assert-True -Condition ((($json | ConvertFrom-Json -Depth 5).delegations) -is [System.Array]) `
        -Message 'één delegatie blijft een lijst in de JSON'
    $clean = Get-SubnetIntake $problem 'andere'
    Assert-Equal 'Succeeded' $clean.provisioningState 'het andere subnet van dit netwerk'
    Assert-True -Condition ((($clean | ConvertTo-Json -Depth 5 | ConvertFrom-Json -Depth 5).delegations) -is [System.Array]) `
        -Message 'zonder delegaties blijft het een lege lijst in de JSON'

    # What Azure leaves out must not stop the read, and must not look healthy.
    $azureDns = @'
{
  "properties": {
    "dhcpOptions": { "dnsServers": [ "azureprovidedDNS" ] },
    "subnets": [ { "name": "x", "properties": { "provisioningState": "Succeeded", "delegations": [] } } ]
  }
}
'@ | ConvertFrom-Json -Depth 20
    Assert-Equal 0 (Get-SubnetIntake $azureDns 'x').customDnsServers 'AzureProvidedDNS is het DNS van Azure zelf, geen eigen DNS-server'
    $sparse = @'
{
  "properties": {
    "subnets": [
      { "name": "kaal", "properties": { "delegations": [ { "name": "zonder-dienst", "properties": {} }, null ] } }
    ]
  }
}
'@ | ConvertFrom-Json -Depth 20
    $unknown = Get-SubnetIntake $sparse 'kaal'
    Assert-Equal 'Unknown' $unknown.provisioningState 'zonder staat is het subnet niet Succeeded'
    Assert-Equal 'unknown,unknown' (@($unknown.delegations) -join ',') 'een delegatie zonder naam van een dienst, of een lege, telt toch mee'
    Assert-Equal 0 $unknown.customDnsServers 'zonder dhcpOptions geen eigen DNS'
    Assert-Equal 0 $unknown.peeringsNotInSync 'zonder peerings geen peeringprobleem'

    $message = ''
    try { [void] (Get-SubnetIntake $healthy 'bestaat-niet') }
    catch { $message = $_.Exception.Message }
    Assert-True -Condition ($message -like '*does not list the subnet exactly once*') -Message 'een subnet dat het netwerk niet kent, stopt het lezen'
}

Invoke-RiseTest -Name 'Collector: de run schrijft de intake in subnets.json met één aanvraag voor het virtuele netwerk, alleen lezend, en een netwerk zonder dat subnet stopt de run' -Action {
    $collector = Join-Path $script:Repository 'tools\Collect-AzureCatalog.ps1'
    $subscription = '00000000-0000-0000-0000-000000000124'
    $subnetId = "/subscriptions/$subscription/resourceGroups/rg-net/providers/Microsoft.Network/virtualNetworks/vnet-x/subnets/avd"
    $subnetFile = Get-TestRuntimePath -Name 'collector-intake-subnets.json'
    [System.IO.File]::WriteAllText($subnetFile, (ConvertTo-Json -InputObject @(@{ resourceId = $subnetId })), $script:Utf8)

    $originalAz = (Get-Command -Name az -CommandType Function).ScriptBlock
    $global:COLLECT_FAKE = @{
        Calls = [System.Collections.Generic.List[object]]::new()
        Bodies = @{
            Network = @'
{
  "name": "vnet-x",
  "location": "swedencentral",
  "properties": {
    "dhcpOptions": { "dnsServers": [ "10.9.9.4", "10.9.9.5" ] },
    "subnets": [ { "name": "avd", "properties": { "provisioningState": "Succeeded", "delegations": [] } } ],
    "virtualNetworkPeerings": [
      { "name": "peering-bij-de-klant", "properties": { "peeringState": "Disconnected" } }
    ]
  }
}
'@
            Usages = (ConvertTo-Json -Depth 5 -InputObject @{ value = @(@{ id = $subnetId; limit = 251; currentValue = 11 }) })
            Skus = '{ "value": [] }'
            ComputeUsages = '{ "value": [] }'
        }
        Routes = @(
            @{ Pattern = '*/virtualNetworks/vnet-x/usages?api-version=*'; Key = 'Usages' },
            @{ Pattern = '*/virtualNetworks/vnet-x?api-version=*'; Key = 'Network' },
            @{ Pattern = '*/providers/Microsoft.Compute/skus?*'; Key = 'Skus' },
            @{ Pattern = '*/providers/Microsoft.Compute/locations/swedencentral/usages?*'; Key = 'ComputeUsages' }
        )
    }
    function global:az {
        $fake = $global:COLLECT_FAKE
        $words = @($args | ForEach-Object { [string] $_ })
        $fake.Calls.Add($words)
        $global:LASTEXITCODE = 1
        if ($words.Count -eq 0 -or $words[0] -ne 'rest') { return }
        $url = (Get-FakeOption -Words $words -Name '--url').Trim('"')
        $file = Get-FakeOption -Words $words -Name '--output-file'
        foreach ($route in $fake.Routes) {
            if ($url -like $route.Pattern) {
                [System.IO.File]::WriteAllText($file, $fake.Bodies[$route.Key], [System.Text.UTF8Encoding]::new($false))
                $global:LASTEXITCODE = 0
                return
            }
        }
    }
    function Write-Host {
        param([Parameter(ValueFromRemainingArguments)] $Object)
    }
    function Start-Sleep {
        param($Seconds)
    }

    try {
        $output = Get-TestRuntimePath -Name 'collector-intake'
        & $collector -SubnetFile $subnetFile -OutputDirectory $output -SkipPrices
        $text = [System.IO.File]::ReadAllText((Join-Path $output 'subnets.json'))
        $facts = @($text | ConvertFrom-Json -Depth 20)
        Assert-Equal 1 $facts.Count 'één subnet'
        Assert-Equal 'swedencentral' $facts[0].region 'de regio volgt uit het virtuele netwerk'
        Assert-Equal 251 ([int] $facts[0].addresses.limit) 'de adressen komen uit de usages'
        Assert-Equal 'Succeeded' $facts[0].intake.provisioningState 'de staat van het subnet'
        Assert-True -Condition ($facts[0].intake.delegations -is [System.Array] -and @($facts[0].intake.delegations).Count -eq 0) `
            -Message 'zonder delegaties staat er een lege lijst'
        Assert-Equal 2 ([int] $facts[0].intake.customDnsServers) 'twee eigen DNS-servers'
        Assert-Equal 1 ([int] $facts[0].intake.peeringsNotInSync) 'een peering die niet verbonden is'
        Assert-True -Condition ($text -notmatch '10\.9\.9\.|peering-bij-de-klant') `
            -Message 'de DNS-adressen en de naam van de peering staan niet in het bestand'

        $networkReads = @($global:COLLECT_FAKE.Calls | Where-Object { ($_ -join ' ') -like '*virtualNetworks/vnet-x?api-version=*' })
        Assert-Equal 1 $networkReads.Count 'het virtuele netwerk wordt één keer gelezen: de intake komt uit hetzelfde antwoord'
        $writes = @($global:COLLECT_FAKE.Calls | Where-Object { $_[0] -ne 'rest' -or $_[1] -ne '--method' -or $_[2] -ne 'get' })
        Assert-Equal 0 $writes.Count 'de collector leest alleen'

        $global:COLLECT_FAKE.Bodies.Network = '{ "name": "vnet-x", "location": "swedencentral", "properties": { } }'
        $refused = Get-TestRuntimePath -Name 'collector-intake-refused'
        $message = ''
        try { & $collector -SubnetFile $subnetFile -OutputDirectory $refused -SkipPrices }
        catch { $message = $_.Exception.Message }
        Assert-True -Condition ($message -like "*has no subnet 'avd'*") `
            -Message "een netwerk zonder lijst met subnets geeft deze melding, geen fout van de strikte modus: $message"
        Assert-True -Condition (-not (Test-Path -LiteralPath $refused)) -Message 'er is niets geschreven'
    }
    finally {
        Set-Item -Path Function:\global:az -Value $originalAz
        Remove-Variable -Name COLLECT_FAKE -Scope Global
    }
}

Invoke-RiseTest -Name 'Proof: P-13 kiest een regio buiten de lijst en toetst of het beleid weigert' -Action {
    foreach ($case in @(
        @{ Behavior = { param($P) @{ Outcome = 'SubmitFailure'; Text = '(RequestDisallowedByPolicy) disallowed by policy. Policy identifiers: policyAssignments/rise-allowed-locations' } }; Verdict = 'geweigerd' },
        @{ Behavior = { param($P) @{ Outcome = 'SubmitFailure'; Text = '(RequestDisallowedByPolicy) disallowed by policy. Policy identifiers: policyAssignments/een-ander-beleid' } }; Verdict = 'onbeslist' },
        @{ Behavior = { param($P) @{ Outcome = 'Succeeded' } }; Verdict = 'toegestaan' },
        @{ Behavior = { param($P) @{ Outcome = 'Failed'; Error = @{ code = 'SkuNotAvailable' } } }; Verdict = 'onbeslist' }
    )) {
        Reset-ProofFake
        $global:PROOF_FAKE.Behavior = $case.Behavior
        $outcome = Invoke-ProofPolicyTest `
            -SubscriptionId $script:TestSubscription `
            -AllowedLocations @('swedencentral', 'westeurope') `
            -RunTag 'r1a1' `
            -TemplatePath (Join-Path $PSScriptRoot '..\proofs\vm.template.json') `
            -Tags (Get-ProofTags -RunTag 'r1a1' -DeleteAfter '2027-01-01') `
            -Password 'Pw-Voor-De-Test-9!aZ' `
            -Image $script:TestImage `
            -PollSeconds 0
        Assert-Equal $case.Verdict $outcome.Verdict "uitkomst $($case.Verdict)"
        Assert-Equal 'centralus' $outcome.Region 'een Amerikaanse regio buiten de lijst, op naam'
        Assert-Equal 'rg-riseproof-r1a1-centralus' ($outcome.Groups -join ',') 'de groep wordt gemeld voor het opruimen'
        Remove-RiseJsonArgumentFiles
    }
    Assert-True -Condition ($global:PROOF_FAKE.Documents.Count -gt 0) -Message 'de beleidstest vroeg een VM aan'
    $policyDocument = $global:PROOF_FAKE.Documents[0]
    Assert-Equal 'win11-25h2-ent' $policyDocument.parameters.imageReference.value.sku 'de beleids-VM draait het image van de proef'
    Assert-Equal 'SCSI' $policyDocument.parameters.diskControllerType.value 'de beleids-VM is een SCSI-maat'
}

Invoke-RiseTest -Name 'Proof: de rondes leggen een weigering vast, plannen opnieuw en tellen de VM''s' -Action {
    Reset-ProofFake
    $root = Get-TestRuntimePath -Name 'rounds'
    $script:PlanCalls = [System.Collections.Generic.List[object]]::new()
    $script:Networking = @{}
    $collect = {
        param($Round)
        $directory = Join-Path $root "catalog-r$Round"
        Write-TestCatalog -Directory $directory -Regions @('swedencentral', 'westeurope', 'francecentral')
        return $directory
    }
    $plan = {
        param($Round, $Need, $Catalog, $Share)
        $script:PlanCalls.Add(@{ Round = $Round; Need = $Need; Share = $Share; Catalog = $Catalog })
        if ($Round -eq 1) {
            return New-TestPlanJson -Required $Need -Allocations @(
                (New-TestAllocation -Region 'swedencentral' -Size 'Standard_D4s_v5' -Zone '1' -Vms 3),
                (New-TestAllocation -Region 'westeurope' -Size 'Standard_D4as_v5' -Zone 'none' -Vms 2)
            )
        }
        return New-TestPlanJson -Required $Need -Allocations @(
            (New-TestAllocation -Region 'francecentral' -Size 'Standard_D4s_v5' -Zone '1' -Vms 1)
        )
    }
    $runVms = {
        param($Vms)
        foreach ($vm in $Vms) {
            $script:Networking[$vm.Name] = $vm.AcceleratedNetworking
            $status = 'geslaagd'
            $class = ''
            $code = ''
            if ($vm.Name -eq 'riseproof-03') {
                $status = 'mislukt'; $class = 'quota'; $code = 'Total Regional Cores'
            }
            if ($vm.Name -eq 'riseproof-04') {
                $status = 'mislukt'; $class = 'capacity'; $code = 'AllocationFailed'
            }
            [pscustomobject]@{
                Name = $vm.Name; Region = $vm.Region; Zone = $vm.Zone; VmSize = $vm.VmSize
                ResourceGroup = $vm.ResourceGroup; PricePerHour = [decimal] $vm.PricePerHour
                DiskController = $vm.DiskController
                Status = $status; Seconds = 60; Class = $class; Code = $code
            }
        }
    }
    $rounds = Invoke-ProofRounds `
        -RequiredVms 4 `
        -SubscriptionId $script:TestSubscription `
        -Collect $collect `
        -Plan $plan `
        -RunVms $runVms `
        -InjectQuotaFailure `
        -InjectedVCpus 20
    Assert-Equal 2 $rounds.Rounds.Count 'twee rondes'
    Assert-Equal 4 $rounds.ReadyVms 'vier VM''s staan klaar'
    Assert-Equal 6 $rounds.PlannedVms 'zes aanvragen in totaal'
    Assert-Equal 4 $script:PlanCalls[0].Need 'ronde 1 plant voor alle VM''s'
    Assert-True -Condition ($script:Networking['riseproof-01'] -eq $true -and $script:Networking['riseproof-04'] -eq $false) `
        -Message 'versneld netwerken volgt per VM uit de maat in de catalogus van de ronde'
    Assert-Equal 1 $script:PlanCalls[1].Need 'ronde 2 plant alleen wat ontbreekt'
    Assert-Equal 0.75 $script:PlanCalls[0].Share 'de gespeelde fout laat een groot regioaandeel toe'
    Assert-Equal 0.6 $script:PlanCalls[1].Share 'daarna geldt het gewone aandeel'
    Assert-Equal 1 @($rounds.Exclusions).Count 'alleen de capaciteitsweigering wordt vastgelegd'
    Assert-Equal 'westeurope' $rounds.Exclusions[0].Region 'de regio van de weigering'
    Assert-Equal 'none' $rounds.Exclusions[0].Zone 'een regionale aanvraag sluit de maat in de regio uit'
    $second = Join-Path $root 'catalog-r2'
    $skus = [System.IO.File]::ReadAllText((Join-Path $second (Join-Path $script:TestSubscription 'westeurope\skus.json'))) |
        ConvertFrom-Json -NoEnumerate
    $excluded = @($skus | Where-Object { $_.name -eq 'Standard_D4as_v5' })[0]
    Assert-Equal 'Location' $excluded.restrictions[0].type 'de catalogus van ronde 2 kent de beperking'
    $first = [System.IO.File]::ReadAllText((Join-Path (Join-Path $root 'catalog-r1') (Join-Path $script:TestSubscription 'swedencentral\usages.json'))) |
        ConvertFrom-Json
    Assert-Equal 40 ([int] @($first.value | Where-Object { $_.name.value -eq 'cores' })[0].limit) 'ronde 1: quota gespeeld'
    $later = [System.IO.File]::ReadAllText((Join-Path $second (Join-Path $script:TestSubscription 'swedencentral\usages.json'))) |
        ConvertFrom-Json
    Assert-Equal 20 ([int] @($later.value | Where-Object { $_.name.value -eq 'cores' })[0].limit) 'ronde 2: echte quota'
    Assert-True -Condition (@($rounds.Notes | Where-Object { $_ -like '*quota meer per regio*' }).Count -eq 1) `
        -Message 'de uitkomst meldt de gespeelde fout'

    $summaryState = [pscustomobject]@{
        Passed = $true
        RequiredVms = 4
        ReadyVms = $rounds.ReadyVms
        Rounds = @($rounds.Rounds | ForEach-Object {
            $_.StartedUtc = [datetime]::UtcNow.AddMinutes(-30)
            $_
        })
        RegionsUsed = @('francecentral', 'swedencentral', 'westeurope')
        RegionsDropped = @('northeurope')
        InjectQuota = $true
        InjectedVCpus = 20
        PolicyTest = 'Geweigerd zoals bedoeld.'
        Cleanup = 'Alles is verwijderd.'
        EstimatedCost = Get-ProofCostEstimate -Rounds @($rounds.Rounds) -EndUtc ([datetime]::UtcNow)
        Notes = @($rounds.Notes)
    }
    Assert-True -Condition ($summaryState.EstimatedCost -gt 0) -Message 'geslaagde VM''s kosten geld'
    $markdown = Format-ProofSummary -State $summaryState
    Assert-True -Condition ($markdown -like '*GESLAAGD*4 van de 4*') -Message 'de uitkomst staat bovenaan'
    Assert-True -Condition ($markdown -like '*| riseproof-04 | westeurope | geen | Standard_D4as_v5 | SCSI | 0.2000 | mislukt |*capacity | AllocationFailed |*') `
        -Message 'een mislukte VM staat in de tabel met controller, prijs, klasse en code'
    Assert-True -Condition ($markdown -like '*Standard_D4as_v5 in westeurope (alle zones)*') `
        -Message 'de beperking staat in de samenvatting'
    Assert-True -Condition ($markdown -notmatch '(?i)[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}') `
        -Message 'de samenvatting bevat geen ID'
}

Invoke-RiseTest -Name 'Proof: de kostenraming telt ook VM''s die korter dan een uur bestaan' -Action {
    $created = [pscustomobject]@{ Status = 'geslaagd'; PricePerHour = [decimal] 0.24 }
    $refused = [pscustomobject]@{ Status = 'mislukt'; PricePerHour = [decimal] 5 }
    $round = [pscustomobject]@{
        StartedUtc = [datetime]::UtcNow.AddMinutes(-30)
        Results = @($created, $created, $refused)
    }
    $estimate = Get-ProofCostEstimate -Rounds @($round) -EndUtc ([datetime]::UtcNow)
    Assert-True -Condition ($estimate -ge 0.23 -and $estimate -le 0.25) `
        -Message "twee VM's van 0,24 USD per uur, een half uur, kosten ongeveer 0,24 USD (kreeg $estimate)"
    $short = [pscustomobject]@{
        StartedUtc = [datetime]::UtcNow.AddMinutes(-5)
        Results = @($created, $created)
    }
    $shortEstimate = Get-ProofCostEstimate -Rounds @($short) -EndUtc ([datetime]::UtcNow)
    Assert-True -Condition ($shortEstimate -ge 0.03 -and $shortEstimate -le 0.05) `
        -Message "twee VM's, vijf minuten, kosten ongeveer 0,04 USD, niet 0 (kreeg $shortEstimate)"
    $notStarted = [pscustomobject]@{
        StartedUtc = [datetime]::UtcNow.AddMinutes(5)
        Results = @($created)
    }
    Assert-True -Condition ((Get-ProofCostEstimate -Rounds @($notStarted) -EndUtc ([datetime]::UtcNow)) -eq 0) `
        -Message 'een ronde die nog niet begon kost niets'

    $windows = [pscustomobject]@{ Status = 'geslaagd'; PricePerHour = [decimal] 0.24; ConservativePricePerHour = [decimal] 0.48 }
    $cheaper = [pscustomobject]@{ Status = 'geslaagd'; PricePerHour = [decimal] 0.24; ConservativePricePerHour = [decimal] 0.1 }
    $missing = [pscustomobject]@{ Status = 'geslaagd'; PricePerHour = [decimal] 0.24; ConservativePricePerHour = $null }
    $half = [pscustomobject]@{
        StartedUtc = [datetime]::UtcNow.AddMinutes(-30)
        Results = @($windows, $cheaper, $missing)
    }
    $conservativeEstimate = Get-ProofCostEstimate -Rounds @($half) -EndUtc ([datetime]::UtcNow)
    Assert-True -Condition ($conservativeEstimate -ge 0.47 -and $conservativeEstimate -le 0.49) `
        -Message "de raming rekent met de voorzichtige prijs als die hoger is: 0,48 + 0,24 + 0,24 USD per uur, een half uur (kreeg $conservativeEstimate)"
}

Invoke-RiseTest -Name 'Proof: de rondes stoppen bij een plan dat niet past, bij beleid en boven de grens' -Action {
    Reset-ProofFake
    $root = Get-TestRuntimePath -Name 'rounds-stop'
    $collect = {
        param($Round)
        $directory = Join-Path $root "catalog-r$Round"
        Write-TestCatalog -Directory $directory -Regions @('swedencentral')
        return $directory
    }
    $okVms = {
        param($Vms)
        foreach ($vm in $Vms) {
            [pscustomobject]@{
                Name = $vm.Name; Region = $vm.Region; Zone = $vm.Zone; VmSize = $vm.VmSize
                ResourceGroup = $vm.ResourceGroup; PricePerHour = [decimal] 0.2
                Status = 'geslaagd'; Seconds = 1; Class = ''; Code = ''
            }
        }
    }
    $infeasible = Invoke-ProofRounds `
        -RequiredVms 4 `
        -SubscriptionId $script:TestSubscription `
        -Collect $collect `
        -RunVms $okVms `
        -Plan { param($R, $N, $C, $S) New-TestPlanJson -Outcome 'infeasible' -Required $N -Allocations @() }
    Assert-Equal 0 $infeasible.ReadyVms 'niets gemaakt bij een plan dat niet past'
    Assert-True -Condition (@($infeasible.Notes | Where-Object { $_ -like '*geen verdeling die past*' }).Count -eq 1) `
        -Message 'de reden staat in de uitkomst'

    $tooMany = Invoke-ProofRounds `
        -RequiredVms 4 `
        -SubscriptionId $script:TestSubscription `
        -Collect $collect `
        -RunVms $okVms `
        -MaxTotalVms 3 `
        -Plan { param($R, $N, $C, $S) New-TestPlanJson -Required $N -Allocations @((New-TestAllocation -Region 'swedencentral' -Size 'Standard_D4s_v5' -Vms 4)) }
    Assert-Equal 0 $tooMany.PlannedVms 'boven de grens wordt niets gemaakt'

    $policyVms = {
        param($Vms)
        foreach ($vm in $Vms) {
            [pscustomobject]@{
                Name = $vm.Name; Region = $vm.Region; Zone = $vm.Zone; VmSize = $vm.VmSize
                ResourceGroup = $vm.ResourceGroup; PricePerHour = [decimal] 0.2
                Status = 'mislukt'; Seconds = 1; Class = 'policy'; Code = 'RequestDisallowedByPolicy'
            }
        }
    }
    $policy = Invoke-ProofRounds `
        -RequiredVms 4 `
        -SubscriptionId $script:TestSubscription `
        -Collect $collect `
        -RunVms $policyVms `
        -Plan { param($R, $N, $C, $S) New-TestPlanJson -Required $N -Allocations @((New-TestAllocation -Region 'swedencentral' -Size 'Standard_D4s_v5' -Vms 4)) }
    Assert-Equal 1 $policy.Rounds.Count 'een beleidsweigering stopt na een ronde'
    Assert-True -Condition $policy.Fatal -Message 'een beleidsweigering is fataal'
}

Invoke-RiseTest -Name 'Proof: onbekende VM''s en kosten tellen cumulatief mee en een marktplaatsweigering is fataal' -Action {
    Reset-ProofFake
    $root = Get-TestRuntimePath -Name 'rounds-guards'
    $collect = {
        param($Round)
        $directory = Join-Path $root "catalog-r$Round"
        Write-TestCatalog -Directory $directory -Regions @('swedencentral')
        return $directory
    }
    $plan = {
        param($R, $N, $C, $S)
        New-TestPlanJson -Required $N -Allocations @((New-TestAllocation -Region 'swedencentral' -Size 'Standard_D4s_v5' -Vms $N))
    }
    $timeoutVms = {
        param($Vms)
        foreach ($vm in $Vms) {
            $class = if ($vm.Name -eq 'riseproof-04') { 'capacity' } else { 'timeout' }
            [pscustomobject]@{
                Name = $vm.Name; Region = $vm.Region; Zone = $vm.Zone; VmSize = $vm.VmSize
                ResourceGroup = $vm.ResourceGroup; PricePerHour = [decimal] 0.2
                Status = 'mislukt'; Seconds = 1; Class = $class; Code = 'tijdslimiet'
            }
        }
    }
    $unknown = Invoke-ProofRounds `
        -RequiredVms 4 `
        -SubscriptionId $script:TestSubscription `
        -Collect $collect `
        -Plan $plan `
        -RunVms $timeoutVms `
        -MaxTotalVms 7
    Assert-Equal 1 @($unknown.Rounds | Where-Object { @($_.Results).Count -gt 0 }).Count `
        'na drie onbekende VM''s is er geen ruimte voor een tweede ronde (3 + 4 + 1 reserve > 7)'
    Assert-True -Condition (@($unknown.Notes | Where-Object { $_ -like '*onbekende VM*' }).Count -eq 1) `
        -Message 'de reden noemt de onbekende VM''s'

    $okVms = {
        param($Vms)
        foreach ($vm in $Vms) {
            [pscustomobject]@{
                Name = $vm.Name; Region = $vm.Region; Zone = $vm.Zone; VmSize = $vm.VmSize
                ResourceGroup = $vm.ResourceGroup; PricePerHour = [decimal] 0.2
                Status = 'mislukt'; Seconds = 1; Class = 'capacity'; Code = 'AllocationFailed'
            }
        }
    }
    $cost = Invoke-ProofRounds `
        -RequiredVms 4 `
        -SubscriptionId $script:TestSubscription `
        -Collect $collect `
        -Plan $plan `
        -RunVms $okVms `
        -MaxPlanCost 2
    Assert-Equal 1 @($cost.Rounds | Where-Object { @($_.Results).Count -gt 0 }).Count `
        'twee plannen van 1,25 USD samen passen niet onder 2 USD'
    Assert-True -Condition (@($cost.Notes | Where-Object { $_ -like '*alle plannen samen*' }).Count -eq 1) `
        -Message 'de reden noemt de gezamenlijke prijs'

    $conservativePlan = {
        param($R, $N, $C, $S)
        New-TestPlanJson -Required $N -ConservativeCost 3 -Allocations @((New-TestAllocation -Region 'swedencentral' -Size 'Standard_D4s_v5' -Vms $N))
    }
    $conservative = Invoke-ProofRounds `
        -RequiredVms 4 `
        -SubscriptionId $script:TestSubscription `
        -Collect $collect `
        -Plan $conservativePlan `
        -RunVms $okVms `
        -MaxPlanCost 2
    Assert-Equal 0 $conservative.PlannedVms `
        'de voorzichtige kosten (3 USD) tellen mee, ook al zijn de verwachte kosten (1,25 USD) lager dan de grens'

    $marketplaceVms = {
        param($Vms)
        foreach ($vm in $Vms) {
            [pscustomobject]@{
                Name = $vm.Name; Region = $vm.Region; Zone = $vm.Zone; VmSize = $vm.VmSize
                ResourceGroup = $vm.ResourceGroup; PricePerHour = [decimal] 0.2
                Status = 'mislukt'; Seconds = 1; Class = 'marketplace'; Code = 'MarketplacePurchaseEligibilityFailed'
            }
        }
    }
    $marketplace = Invoke-ProofRounds `
        -RequiredVms 4 `
        -SubscriptionId $script:TestSubscription `
        -Collect $collect `
        -Plan $plan `
        -RunVms $marketplaceVms
    Assert-True -Condition $marketplace.Fatal -Message 'de voorwaarden van de image niet geaccepteerd is fataal'
}

Invoke-RiseTest -Name 'Proof: de proef weigert te draaien buiten de pipeline' -Action {
    $names = @('GITHUB_ACTIONS', 'GITHUB_EVENT_NAME', 'GITHUB_REF', 'RUNNER_TEMP', 'AZURE_SUBSCRIPTION_ID')
    $saved = @{}
    foreach ($name in $names) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name)
        [Environment]::SetEnvironmentVariable($name, $null)
    }
    $previousPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $powerShell = (Get-Process -Id $PID).Path
        $output = @(& $powerShell -NoProfile -File (Join-Path $PSScriptRoot '..\proofs\Invoke-VmCreationProof.ps1') -RequiredVms 4 -Regions 'swedencentral,westeurope' -Image 'MicrosoftWindowsDesktop:windows-11:win11-25h2-ent:latest' 2>&1)
        $manualExit = $LASTEXITCODE
        $cleanup = @(& $powerShell -NoProfile -File (Join-Path $PSScriptRoot '..\proofs\Invoke-VmCreationProof.ps1') -CleanupOnly 2>&1)
        $cleanupExit = $LASTEXITCODE
        $ErrorActionPreference = $previousPreference
        Assert-True -Condition ($manualExit -ne 0) -Message 'een handmatige start mislukt'
        Assert-True -Condition ((($output | ForEach-Object { $_.ToString() }) -join ' ') -like '*alleen in de pipeline*') `
            -Message 'de melding legt uit waarom'
        Assert-True -Condition ($cleanupExit -ne 0) -Message 'ook het opruimen draait niet buiten de pipeline'
        Assert-Equal 0 @($global:PROOF_FAKE.Calls | Where-Object { ($_ -join ' ') -like 'group delete*' }).Count `
            'er is niets verwijderd'
    }
    finally {
        $ErrorActionPreference = $previousPreference
        foreach ($name in $names) {
            [Environment]::SetEnvironmentVariable($name, $saved[$name])
        }
    }
}

Invoke-RiseTest -Name 'Proof: rise-plan leest de beperking die de proef in de catalogus zet' -Action {
    $dll = Get-TestToolDll -Project 'Rise.Plan' -Name 'rise-plan'
    $demo = Join-Path $script:Repository 'samples\requirements-demo'
    $copy = Get-TestRuntimePath -Name 'demo-catalog'
    Copy-Item -LiteralPath (Join-Path $demo 'catalog') -Destination $copy -Recurse
    $arguments = @(
        '--requirements', (Join-Path $demo 'requirements.json'),
        '--subnets', (Join-Path $demo 'subnets.json'),
        '--catalog-dir', $copy,
        '--format', 'json'
    )
    $before = (& dotnet $dll @arguments) -join "`n" | ConvertFrom-Json
    Assert-True -Condition (@($before.allocations).Count -gt 0) -Message 'het plan op de voorbeeldcatalogus heeft toewijzingen'
    $pool = @($before.allocations)[0]
    $skusPath = Join-Path $copy (Join-Path $pool.subscription (Join-Path $pool.region 'skus.json'))
    $changed = Add-ProofCatalogExclusion `
        -SkusPath $skusPath `
        -Region $pool.region `
        -VmSize $pool.vmSize `
        -Zone $pool.zone
    Assert-Equal 1 $changed 'de maat staat in de catalogus'
    $after = (& dotnet $dll @arguments) -join "`n" | ConvertFrom-Json
    Assert-Equal 0 @(
        @($after.allocations) | Where-Object {
            $_.region -eq $pool.region -and $_.vmSize -eq $pool.vmSize -and $_.zone -eq $pool.zone
        }
    ).Count 'rise-plan plaatst niets meer in de uitgesloten combinatie'

    $usages = Join-Path $copy (Join-Path $pool.subscription (Join-Path $pool.region 'usages.json'))
    Assert-True -Condition ((Set-ProofQuotaOverstatement -UsagesPath $usages -ExtraVCpus 20) -gt 0) `
        -Message 'de gespeelde quota zijn aangepast'
    $played = (& dotnet $dll @arguments) -join "`n" | ConvertFrom-Json
    Assert-True -Condition ($null -ne $played.outcome) -Message 'rise-plan leest de aangepaste quota'
}

Invoke-RiseTest -Name 'Proof: de proef toetst eerst of de identiteit mag schrijven en zegt anders wat er mist' -Action {
    $contributor = {
        param($Id)
        [pscustomobject]@{
            Success = $true
            Items = @([pscustomobject]@{
                actions = @('*')
                notActions = @('Microsoft.Authorization/*/Write', 'Microsoft.Authorization/*/Delete')
            })
        }
    }
    Assert-Equal 'ok' (
        & { Assert-ProofAccess -SubscriptionId 'x' -PermissionReader $contributor; 'ok' }
    ) 'Contributor mag door'

    $reader = {
        param($Id)
        [pscustomobject]@{
            Success = $true
            Items = @([pscustomobject]@{ actions = @('*/read'); notActions = @() })
        }
    }
    $thrown = $null
    try { Assert-ProofAccess -SubscriptionId 'x' -PermissionReader $reader }
    catch { $thrown = $_.Exception.Message }
    Assert-True -Condition ($null -ne $thrown -and $thrown -like '*Lighthouse*') `
        -Message 'Reader stopt de proef met een uitleg over Lighthouse'

    $unreadable = {
        param($Id)
        [pscustomobject]@{ Success = $false; Items = @() }
    }
    $thrown = $null
    try { Assert-ProofAccess -SubscriptionId 'x' -PermissionReader $unreadable }
    catch { $thrown = $_.Exception.Message }
    Assert-True -Condition ($null -ne $thrown) `
        -Message 'onleesbare rechten stoppen de proef'

    $noDelete = {
        param($Id)
        [pscustomobject]@{
            Success = $true
            Items = @([pscustomobject]@{
                actions = @('*')
                notActions = @('Microsoft.Resources/subscriptions/resourceGroups/delete')
            })
        }
    }
    $thrown = $null
    try { Assert-ProofAccess -SubscriptionId 'x' -PermissionReader $noDelete }
    catch { $thrown = $_.Exception.Message }
    Assert-True -Condition ($null -ne $thrown) `
        -Message 'zonder het recht om resource groups te verwijderen start de proef niet'
}

Invoke-RiseTest -Name 'Proof: de regiolijst bestaat alleen uit regionamen en de melding herhaalt de invoer niet' -Action {
    Assert-Equal 'swedencentral,westeurope' (
        (Get-ProofRegionList -Regions ' WestEurope, swedencentral ,westeurope') -join ','
    ) 'namen worden getrimd, klein gemaakt, gesorteerd en ontdubbeld'
    Assert-Equal 'eastus2,westus3' (
        (Get-ProofRegionList -Regions 'eastus2,westus3') -join ','
    ) 'een cijfer aan het eind is toegestaan'
    $secret = '0123456789abcdef0123456789abcdef'
    foreach ($bad in @(
        'westeurope',
        'westeurope,' + $secret,
        'westeurope,swedencentral,00000000-0000-0000-0000-000000000000',
        'westeurope,west europe',
        'westeurope,x',
        ((1..17 | ForEach-Object { 'region' + ('abcdefghijklmnopq'[$_ - 1]) }) -join ',')
    )) {
        $thrown = $null
        try { [void] (Get-ProofRegionList -Regions $bad) }
        catch { $thrown = $_.Exception.Message }
        Assert-True -Condition ($null -ne $thrown) -Message 'een ongeldige lijst wordt geweigerd'
        Assert-True -Condition (
            $thrown -notlike "*$secret*" -and $thrown -notmatch '[0-9a-f]{8}-[0-9a-f]{4}'
        ) -Message 'de melding herhaalt de invoer niet'
    }
}

Invoke-RiseTest -Name 'Proof: rise-engine leest de bestanden van de motorproef en stopt vóór Azure' -Action {
    $demo = Join-Path $script:Repository 'samples\requirements-demo'
    $work = Get-TestRuntimePath -Name 'engine-host'
    [void] [System.IO.Directory]::CreateDirectory($work)
    Copy-Item -LiteralPath (Join-Path $demo 'catalog') -Destination (Join-Path $work 'catalog') -Recurse
    [System.IO.File]::WriteAllText(
        (Join-Path $work 'catalog\images.json'),
        '[{"reference":"/subscriptions/00000000-0000-0000-0000-000000000101/resourceGroups/rg-rise-gallery-test/providers/Microsoft.Compute/galleries/g/images/exam/versions/1.0.0","features":[{"name":"DiskControllerTypes","value":"SCSI, NVMe"}]}]',
        $script:Utf8)
    $subnets = @(Get-Content -LiteralPath (Join-Path $demo 'subnets.json') -Raw | ConvertFrom-Json |
        Where-Object { $_.resourceId -like '*vnet-swedencentral*' })
    [System.IO.File]::WriteAllText(
        (Join-Path $work 'subnets.json'),
        (ConvertTo-Json -InputObject $subnets -Depth 5),
        $script:Utf8)
    [System.IO.File]::WriteAllText(
        (Join-Path $work 'requirements.json'),
        (New-ProofRequirementsJson -RequiredVms 2 -PlanningEnd ([datetime]::UtcNow.AddDays(7)) -MaxRegionShare 1 -FixedExtraVms 1),
        $script:Utf8)
    [System.IO.File]::WriteAllBytes(
        (Join-Path $work 'profile.json'),
        [System.Convert]::FromBase64String((New-ProofRiseProfileUserData -ProfileId 'avd-proof')))
    $config = New-ProofEngineConfigJson `
        -ExamId 'r1a1' `
        -TenantId '00000000-0000-0000-0000-000000000002' `
        -DeleteAfter '2027-01-02' `
        -MaxVms 6 `
        -DeadlineMinutes 30 `
        -RolloutAttemptFactor 2 `
        -AvdNames (New-ProofAvdNames -RunTag 'r1a1') `
        -AvdRegion 'northeurope'
    Assert-True -Condition ($config -like '*"deleteAfter": "2027-01-02T23:59:59Z"*') `
        -Message 'delete-after is het einde van de dag in UTC'
    Assert-True -Condition ($config -like '*"rolloutAttemptFactor": 2*') `
        -Message 'de gekozen poginggrens staat in de configuratie van de motor'
    [System.IO.File]::WriteAllText((Join-Path $work 'config.json'), $config, $script:Utf8)

    $plan = (& dotnet (Get-TestToolDll -Project 'Rise.Plan' -Name 'rise-plan') `
        --requirements (Join-Path $work 'requirements.json') `
        --subnets (Join-Path $work 'subnets.json') `
        --catalog-dir (Join-Path $work 'catalog') `
        --format json) -join "`n" | ConvertFrom-Json
    Assert-Equal 1 ([int] $plan.extraVms) 'het plan houdt precies de gevraagde reserve'
    Assert-Equal 3 ([int] $plan.totalVms) 'twee plaatsen en een reserve-VM'

    $engine = Get-TestToolDll -Project 'Rise.EngineHost' -Name 'rise-engine'
    $previousPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        # The events file is a folder: the engine composes the whole run and then stops, before it signs in to Azure.
        $output = (& dotnet $engine --config (Join-Path $work 'config.json') --events $work 2>&1 |
            ForEach-Object { [string] $_ }) -join "`n"
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousPreference
    }
    Assert-True -Condition ($code -eq 3 -and $output -like '*Configuration error:*' -and $output -like '*Access to the path*') `
        -Message "de motor leest alle bestanden en stopt pas bij de events: $code $output"
}

Invoke-RiseTest -Name 'Proof: de reserve is alleen vast als de proef dat vraagt, en de motorproef mag één regio vragen' -Action {
    $default = New-ProofRequirementsJson -RequiredVms 2 -PlanningEnd ([datetime]::new(2027, 1, 1)) |
        ConvertFrom-Json
    Assert-True -Condition ($null -eq $default.settings.PSObject.Properties['buffer']) `
        -Message 'zonder -FixedExtraVms volgt de reserve de standaard van het plan'
    Assert-Equal 'westeurope' ((Get-ProofRegionList -Regions ' WestEurope ' -Minimum 1) -join ',') `
        'met -Minimum 1 is één regio genoeg'
}

Invoke-RiseTest -Name 'Proof: het einde van het ARM-token komt uit de claim exp, en een fout herhaalt het token niet' -Action {
    $encode = {
        param($Text)
        [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Text)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    }
    $token = "$(& $encode '{"typ":"JWT"}').$(& $encode '{"exp":1893456000}').c2ln"
    $expiry = Get-ProofTokenExpiry -AccessToken $token
    Assert-Equal '2030-01-01T00:00:00 Utc' "$($expiry.ToString('yyyy-MM-ddTHH:mm:ss')) $($expiry.Kind)" `
        'de claim exp in seconden sinds 1970'
    foreach ($bad in @('geheimdeel.tweede', "$(& $encode 'geheimdeel').$(& $encode '{"sub":"geheimdeel"}').c2ln")) {
        $thrown = $null
        try { [void] (Get-ProofTokenExpiry -AccessToken $bad) }
        catch { $thrown = $_.Exception.Message }
        Assert-True -Condition ($null -ne $thrown -and $thrown -notlike '*geheim*' -and $thrown -notlike "*$($bad.Split('.')[0])*") `
            -Message 'een onleesbaar token stopt de proef zonder het te herhalen'
    }
}

Invoke-RiseTest -Name 'Proof: van de motor komt alleen het eigen verslag in het openbare log, zonder tekst van Azure' -Action {
    foreach ($line in @(
        'Plan: 3 VMs for 2 places in Standard_D4as_v5/westeurope',
        't=12s ready 0/2 Creating=3',
        'Capacity could not be read (attempt 1).',
        'A person is needed: quota: request-quota',
        'Configuration error: maxVms is at least 1.',
        'Failed: InvalidOperationException: the plan has no candidates',
        't=901s avd rp1-01 status=Available ready=yes heartbeat=45s',
        't=915s avd rp1-02 status=NeedsAssistance ready=no heartbeat=none failed=MonitoringAgentCheck,UrlsAccessibleCheck'
    )) {
        Assert-Equal $line (ConvertTo-ProofHostLogLine -Line $line) 'een regel van RISE zelf'
    }
    Assert-Equal 'Tick failed (de melding van Azure staat niet in dit log).' `
        (ConvertTo-ProofHostLogLine -Line 'Tick failed: The client secretname does not have authorization') `
        'van een mislukte ronde alleen dat hij mislukte'
    Assert-Equal 'Failed: RequestFailedException' `
        (ConvertTo-ProofHostLogLine -Line 'Failed: RequestFailedException: secretname') `
        'van een fout van Azure alleen het type'
    Assert-Equal 'Unhandled exception: System.NullReferenceException' `
        (ConvertTo-ProofHostLogLine -Line 'Unhandled exception. System.NullReferenceException: secretname') `
        'van een onverwachte fout alleen het type'
    foreach ($hidden in @('{', '  "outcome": "Ready",', '   at Rise.Azure.Secretname()', '',
            't=915s avd rp1-02 status=Secret name ready=no heartbeat=9s',
            't=915s avd rp1-02 status=Available ready=yes heartbeat=9s secretname',
            't=915s avd rp1-02 status=Available ready=yes heartbeat=secretname')) {
        Assert-True -Condition ($null -eq (ConvertTo-ProofHostLogLine -Line $hidden)) `
            -Message "niet getoond: $hidden"
    }

    Assert-Equal 'VM Standard_D4as_v5 westeurope: ZonalAllocationFailed' `
        (Get-ProofProblemLabel -Text 'VM Standard_D4as_v5 westeurope: ZonalAllocationFailed: Azure says secretname') `
        'van een probleem van Azure alleen de plek en de codes'
    Assert-Equal 'Create: Conditional Version claim failed.' `
        (Get-ProofProblemLabel -Text 'Create: engine: Conditional Version claim failed.') `
        'de eigen zin van de motor blijft heel'

    $events = Get-TestRuntimePath -Name 'events.jsonl'
    [System.IO.File]::WriteAllLines($events, [string[]] @(
        '{"eventId":"e1","event":{"atUtc":"2026-12-29T10:00:05Z","examId":"r1a1","seatNumber":1,"seatVersion":1,"action":"CreateVm","state":"Creating","ruleOrParameter":"plan.initial"}}'
        '{"eventId":"e2","event":{"atUtc":"2026-12-29T10:00:10Z","examId":"r1a1","seatNumber":1,"seatVersion":1,"action":"Observe","state":"Creating"}}'
        '{"eventId":"e3","event":{"atUtc":"2026-12-29T10:01:30Z","examId":"r1a1","seatNumber":2,"seatVersion":2,"action":"ReplaceHost","state":"Failed","ruleOrParameter":"(secretname)","failure":{"reason":"AllocationFailed","kind":"Capacity","signal":{"code":"ZonalAllocationFailed","httpStatus":409,"message":"secretname in westeurope"}}}}'
        'not json'
    ), $script:Utf8)
    $start = [datetime]::new(2026, 12, 29, 10, 0, 0, [System.DateTimeKind]::Utc)
    Assert-Equal (@(
        '    +5s  stoel 1 v1  CreateVm  Creating  plan.initial'
        '   +90s  stoel 2 v2  ReplaceHost  Failed  fout: AllocationFailed, Capacity, ZonalAllocationFailed, HTTP 409'
    ) -join "`n") (@(Get-ProofEventTimeline -Path $events -StartUtc $start) -join "`n") `
        'elke beslissing een regel, zonder waarnemingen en zonder melding'
    [System.IO.File]::WriteAllLines($events, [string[]] @(1..30 | ForEach-Object {
        "{""event"":{""atUtc"":""2026-12-29T10:00:00Z"",""seatNumber"":$_,""seatVersion"":1,""action"":""CreateVm""}}"
    }), $script:Utf8)
    $short = @(Get-ProofEventTimeline -Path $events -StartUtc $start -MaxLines 10)
    Assert-True -Condition ($short.Count -eq 11 -and $short[5] -eq '... 20 regels weggelaten ...') `
        -Message 'een lang verloop houdt het begin en het einde'

    $report = '{"outcome":"Ready","readyPlaces":2,"requiredPlaces":2,"readyVms":3,"requiredVms":2,"secondsToReady":512.4,"ticks":40,"externalCalls":120,"seats":{"Ready":3},"failedAttempts":{"AllocationFailed":1},"notifications":[],"planRisks":["een risico"],"problems":{"Capacity: TooManyRequests: Azure says secretname":2,"Capacity: TooManyRequests: Azure says other secretname":1,"Create: engine: Fresh K1 no longer permits this PUT.":1}}' |
        ConvertFrom-Json
    $summary = Format-ProofEngineSummary -Report $report -ExitCode 0 -Reserve 1
    foreach ($expected in @(
        '| Uitkomst | Ready (exitcode 0) |',
        '| Plaatsen klaar | 2 van 2 |',
        '| VM''s klaar | 3; nodig voor de plaatsen: 2; gevraagde reserve: 1 |',
        '| Tijd tot alle plaatsen klaar waren | 512 s |',
        '| Stoelen | Ready=3 |',
        '| Mislukte pogingen per reden | AllocationFailed=1 |',
        '- een risico',
        '- 3x Capacity: TooManyRequests',
        '- 1x Create: Fresh K1 no longer permits this PUT.'
    )) {
        Assert-True -Condition ($summary.Contains($expected)) -Message "de samenvatting zegt: $expected"
    }
    Assert-True -Condition ($summary -notlike '*secretname*' -and $summary -notlike '*Een mens is nodig*') `
        -Message 'geen tekst van Azure en geen lege kopjes'
    Assert-True -Condition ((Format-ProofEngineSummary -Report $null -ExitCode 2 -Reserve 1) -like '*geen rapport (exitcode 2)*') `
        -Message 'zonder rapport zegt de samenvatting dat'
}

Invoke-RiseTest -Name 'Proof: de motorworkflow draait alleen na handmatige start, goedkeuring en met vastgezette acties' -Action {
    $text = [System.IO.File]::ReadAllText((Join-Path $script:Repository '.github\workflows\proof-engine-host.yml'))
    Assert-True -Condition ($text -match '(?m)^  workflow_dispatch:' -and $text -notmatch '(?m)^  (push|pull_request|schedule):') `
        -Message 'alleen een handmatige start'
    Assert-True -Condition ($text -match '(?m)^    environment: azure-proof$' -and
        [regex]::Matches($text, '(?m)^\s+environment:').Count -eq 1 -and
        [regex]::Matches($text, '(?m)^      id-token: write$').Count -eq 1) `
        -Message 'alleen de Azure-job heeft de environment met goedkeuring en meldt zich aan'
    Assert-True -Condition ($text -match '(?m)^    needs: check$' -and
        $text -match '(?m)^    if: \$\{\{ github\.ref == ''refs/heads/main'' \}\}\s*$' -and
        $text -notmatch '(?m)^    if: .*always\(\)') `
        -Message 'de Azure-job wacht op de controle en overleeft geen annulering'
    Assert-True -Condition ($text -match '(?m)^  group: rise-azure-engine\s*$' -and
        $text -match 'cancel-in-progress: false') -Message 'een eigen wachtrij, naast de image-runs'
    foreach ($line in @($text -split "`n" | Where-Object { $_ -match '^\s+uses:' })) {
        Assert-True -Condition ($line -match '@[0-9a-f]{40}\s+#') -Message "actie is op een commit vastgezet: $($line.Trim())"
    }
    foreach ($block in @([regex]::Matches($text, '(?m)^        run:.*(\r?\n(          .*)?)*'))) {
        Assert-True -Condition ($block.Value -notmatch '\$\{\{') -Message 'invoer gaat via env en niet rechtstreeks in een opdracht'
    }
    $azureSteps = @($text.Substring($text.IndexOf("`n  engine-host:")) -split '(?m)^      - name: ' | Select-Object -Skip 1)
    Assert-True -Condition ($azureSteps.Count -ge 8) -Message 'de Azure-job heeft zijn stappen'
    foreach ($step in $azureSteps) {
        $stepName = ($step -split "`r?`n")[0]
        $stepCondition = [regex]::Match($step, '(?m)^        if: (?<value>[^\r\n]+)').Groups['value'].Value.Trim()
        if ($stepName -match '^(Sign in to Azure again|Sign in to Azure a third|Clean up)') {
            Assert-True -Condition ($stepCondition -match '^\$\{\{ always\(\) && steps\.login\.outcome == ''success''') `
                -Message "de opruimstap '$stepName' draait na een annulering"
        }
        else {
            Assert-Equal '' $stepCondition "de stap '$stepName' heeft geen eigen voorwaarde"
        }
    }
    Assert-True -Condition ([regex]::Matches($text, '(?m)^        uses: azure/login@').Count -eq 3 -and
        $text -match '(?s)- name: Sign in to Azure again for the cleanup\s+id: login-again\s+if: \$\{\{ always\(\) && steps\.login\.outcome == ''success'' \}\}\s+continue-on-error: true' -and
        $text -match '(?m)^        run: \./deploy/proofs/Invoke-VmCreationProof\.ps1 -CleanupOnly\s*$') `
        -Message 'een nieuwe aanmelding en het opruimen van de VM-proef'
    foreach ($check in 'Get-ProofRegionList', 'Assert-ProofRegionPartition', 'Test-ProofImageInput') {
        Assert-True -Condition ($text -match "(?s)\n  check:.*$check.*\n  engine-host:") `
            -Message "$check draait in de job vóór de goedkeuring"
    }
}

Invoke-RiseTest -Name 'Proof: de motorproef en de image-replicatie weigeren te draaien buiten de pipeline' -Action {
    $names = @('GITHUB_ACTIONS', 'GITHUB_EVENT_NAME', 'GITHUB_REF', 'RUNNER_TEMP', 'AZURE_SUBSCRIPTION_ID', 'AZURE_TENANT_ID')
    $saved = @{}
    foreach ($name in $names) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name)
        [Environment]::SetEnvironmentVariable($name, $null)
    }
    $previousPreference = $ErrorActionPreference
    try {
        $powerShell = (Get-Process -Id $PID).Path
        $gallery = 'gallery:rg-rise-gallery-test/g/exam/1.0.0'
        foreach ($command in @(
            , @('Invoke-EngineHostProof.ps1', '-Places', '2', '-MaxVms', '6', '-Regions', 'westeurope', '-Image', $gallery, '-AvdRegion', 'northeurope')
            , @('Invoke-ImageRegionsProof.ps1', '-Image', $gallery, '-Regions', 'swedencentral')
        )) {
            $ErrorActionPreference = 'Continue'
            $arguments = @($command | Select-Object -Skip 1)
            $output = @(& $powerShell -NoProfile -File (Join-Path $PSScriptRoot "..\proofs\$($command[0])") @arguments 2>&1)
            $exit = $LASTEXITCODE
            $ErrorActionPreference = $previousPreference
            Assert-True -Condition ($exit -ne 0 -and
                (($output | ForEach-Object { $_.ToString() }) -join ' ') -like '*alleen in de pipeline*') `
                -Message "een handmatige start van $($command[0]) mislukt met de uitleg"
        }
    }
    finally {
        $ErrorActionPreference = $previousPreference
        foreach ($name in $names) {
            [Environment]::SetEnvironmentVariable($name, $saved[$name])
        }
    }
}

Invoke-RiseTest -Name 'Proof: een image naar meer regio''s voegt alleen toe wat ontbreekt en wacht op de replica''s' -Action {
    Reset-ProofFake
    $global:PROOF_FAKE.ImageShows = 0
    $global:PROOF_FAKE.ImageVersion = {
        param($Call)
        $targets = @(@{ name = 'West Europe'; regionalReplicaCount = 3 })
        $summary = @(@{ region = 'westeurope'; state = 'Completed'; progress = 100 })
        $provisioning = 'Succeeded'
        if ($Call -ge 2) {
            $done = $Call -ge 3
            $state = if ($done) { 'Completed' } else { 'Replicating' }
            $progress = if ($done) { 100 } else { 40 }
            $targets += @{ name = 'Sweden Central' }, @{ name = 'France Central' }
            $summary += @{ region = 'swedencentral'; state = $state; progress = $progress },
                @{ region = 'francecentral'; state = $state; progress = $progress }
            $provisioning = if ($done) { 'Succeeded' } else { 'Updating' }
        }
        @{
            provisioningState = $provisioning
            publishingProfile = @{ targetRegions = $targets }
            replicationStatus = @{ summary = $summary }
        }
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $parts = Get-ProofGalleryParts -Image 'gallery:rg-rise-gallery-test/gal_x/def-x/2026.12.1'
    Add-ProofImageRegions -Parts $parts -Regions @('swedencentral', 'francecentral') -Replicas 2 `
        -SubscriptionId $script:TestSubscription -DeadlineUtc ([datetime]::UtcNow.AddMinutes(5)) -PollSeconds 0 `
        -Log { param($Line) $lines.Add($Line) }.GetNewClosure()

    $updates = @($global:PROOF_FAKE.Calls | Where-Object { ($_[0..2] -join ' ') -eq 'sig image-version update' })
    Assert-Equal 1 $updates.Count 'één wijziging voor alle regio''s samen'
    $words = $updates[0] -join ' '
    foreach ($region in 'swedencentral', 'francecentral') {
        Assert-True -Condition ($words -like "*--add publishingProfile.targetRegions name=$region regionalReplicaCount=2*") `
            -Message "$region wordt toegevoegd met het gevraagde aantal replica's"
    }
    Assert-True -Condition ($words -like '*--no-wait*' -and $words -notmatch '--target-regions|--remove|--set|West ?Europe') `
        -Message 'de bestaande regio''s blijven zoals ze zijn'
    Assert-Equal '2026.12.1' (Get-FakeOption -Words $updates[0] -Name '--gallery-image-version') 'de versie uit de invoer'
    Assert-Equal $script:TestSubscription (Get-FakeOption -Words $updates[0] -Name '--subscription') 'altijd met --subscription'
    Assert-Equal 3 $global:PROOF_FAKE.ImageShows 'wachten tot alle regio''s Completed zijn en de versie klaar is'
    Assert-True -Condition ($lines[$lines.Count - 1] -like '*swedencentral: Completed 100%, francecentral: Completed 100%') `
        -Message 'het log noemt de stand per regio'

    Reset-ProofFake
    $global:PROOF_FAKE.ImageShows = 0
    $global:PROOF_FAKE.ImageVersion = {
        @{
            provisioningState = 'Succeeded'
            publishingProfile = @{ targetRegions = @(@{ name = 'Sweden Central' }) }
            replicationStatus = @{ summary = @(@{ region = 'Sweden Central'; state = 'Completed'; progress = 100 }) }
        }
    }
    Add-ProofImageRegions -Parts $parts -Regions @('swedencentral') -SubscriptionId $script:TestSubscription `
        -DeadlineUtc ([datetime]::UtcNow.AddMinutes(5)) -PollSeconds 0 -Log { }
    Assert-True -Condition (@($global:PROOF_FAKE.Calls | Where-Object { $_[2] -eq 'update' }).Count -eq 0) `
        -Message 'een tweede run wijzigt niets'
}

Invoke-RiseTest -Name 'Proof: een mislukte of te trage replicatie stopt zonder tekst van Azure in het log' -Action {
    $thrown = $null
    try { [void] (Get-ProofGalleryParts -Image $script:TestImage) } catch { $thrown = $_.Exception.Message }
    Assert-True -Condition ($null -ne $thrown -and $thrown -notlike '*MicrosoftWindowsDesktop*') `
        -Message 'alleen een gallery-image, en de invoer staat niet in de melding'

    $parts = Get-ProofGalleryParts -Image 'gallery:rg-rise-gallery-test/gal_x/def-x/2026.12.1'
    foreach ($case in @(
        @{ State = 'Failed'; Deadline = 5; Expected = '*swedencentral is mislukt*' },
        @{ State = 'Replicating'; Deadline = -1; Expected = '*loopt nog*' }
    )) {
        Reset-ProofFake
        $global:PROOF_FAKE.ImageShows = 0
        $global:PROOF_FAKE.ImageVersionState = $case.State
        $global:PROOF_FAKE.ImageVersion = {
            @{
                provisioningState = 'Updating'
                publishingProfile = @{ targetRegions = @(@{ name = 'Sweden Central' }) }
                replicationStatus = @{ summary = @(@{
                    region = 'swedencentral'; state = $global:PROOF_FAKE.ImageVersionState; progress = 10
                    details = 'Kopie van SECRETNAME mislukt'
                }) }
            }
        }
        $thrown = $null
        try {
            Add-ProofImageRegions -Parts $parts -Regions @('swedencentral') -SubscriptionId $script:TestSubscription `
                -DeadlineUtc ([datetime]::UtcNow.AddMinutes($case.Deadline)) -PollSeconds 0 -Log { }
        }
        catch { $thrown = $_.Exception.Message }
        Assert-True -Condition ($thrown -like $case.Expected -and $thrown -notlike '*SECRETNAME*') `
            -Message "$($case.State): $thrown"
    }
}

Invoke-RiseTest -Name 'Proof: de replicatieworkflow draait alleen na handmatige start, goedkeuring en met vastgezette acties' -Action {
    $text = [System.IO.File]::ReadAllText((Join-Path $script:Repository '.github\workflows\proof-image-regions.yml'))
    Assert-True -Condition ($text -match '(?m)^  workflow_dispatch:' -and $text -notmatch '(?m)^  (push|pull_request|schedule):') `
        -Message 'alleen een handmatige start'
    Assert-True -Condition ($text -match '(?m)^    environment: azure-proof$' -and
        [regex]::Matches($text, '(?m)^\s+environment:').Count -eq 1 -and
        [regex]::Matches($text, '(?m)^      id-token: write$').Count -eq 1 -and
        $text -match '(?m)^    needs: check$' -and
        $text -match '(?m)^    if: \$\{\{ github\.ref == ''refs/heads/main'' \}\}\s*$') `
        -Message 'alleen de Azure-job heeft de environment met goedkeuring, na de controle en op main'
    Assert-True -Condition ($text -match '(?m)^  group: rise-azure-image-regions\s*$' -and
        $text -match 'cancel-in-progress: false') -Message 'een eigen wachtrij'
    foreach ($line in @($text -split "`n" | Where-Object { $_ -match '^\s+uses:' })) {
        Assert-True -Condition ($line -match '@[0-9a-f]{40}\s+#') -Message "actie is op een commit vastgezet: $($line.Trim())"
    }
    foreach ($block in @([regex]::Matches($text, '(?m)^        run:.*(\r?\n(          .*)?)*'))) {
        Assert-True -Condition ($block.Value -notmatch '\$\{\{') -Message 'invoer gaat via env en niet rechtstreeks in een opdracht'
    }
}

# Tests start processes that must end with an error code, and a GitHub step ends with the last exit code. A test that
# fails throws, so this line is only reached when all passed.
$global:LASTEXITCODE = 0
Get-TestCounts | ConvertTo-Json -Compress
}
finally {
    Remove-TestRuntime
}
