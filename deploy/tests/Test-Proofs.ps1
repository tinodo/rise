[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
Import-Module (Join-Path $PSScriptRoot '..\lib\RiseProof.psm1') -Force
Initialize-TestRuntime

$script:Repository = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$script:TestSubscription = '00000000-0000-0000-0000-000000000123'
$script:Utf8 = [System.Text.UTF8Encoding]::new($false)

function Reset-ProofFake {
    $global:PROOF_FAKE = @{
        Calls = [System.Collections.Generic.List[object]]::new()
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
            $parameters = @{
                Name = $document.parameters.vmName.value
                Region = $document.parameters.location.value
                Zone = $document.parameters.zone.value
                Size = $document.parameters.vmSize.value
                Tags = $document.parameters.tags.value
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
        [string] $Size = 'Standard_D4s_v5'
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
        PricePerHour = [decimal] 0.2
    }
}

function New-TestPlanJson {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Allocations,

        [string] $Outcome = 'feasibleWithTarget',
        [int] $Required = 4
    )

    $total = 0
    foreach ($allocation in $Allocations) {
        $total += [int] $allocation['vms']
    }
    return ConvertTo-Json -Depth 8 -Compress -InputObject ([ordered]@{
        outcome = $Outcome
        requiredVms = $Required
        totalVms = [int] $total
        shortfallVms = 0
        currency = 'USD'
        expectedCost = 1.25
        allocations = @($Allocations)
    })
}

function New-TestAllocation {
    param(
        [Parameter(Mandatory)]
        [string] $Region,

        [Parameter(Mandatory)]
        [string] $Size,

        [string] $Zone = '1',
        [int] $Vms = 2,
        [decimal] $Price = 0.2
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
            [ordered]@{ resourceType = 'virtualMachines'; name = 'Standard_D4s_v5'; locations = @($region); restrictions = @() },
            [ordered]@{ resourceType = 'virtualMachines'; name = 'Standard_D4as_v5'; locations = @($region); restrictions = @() }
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
    Assert-True -Condition ($requirements -notmatch '(?i)Standard_|zone"|region"|location|westeurope|swedencentral') `
        -Message 'de eisen noemen geen maat, regio of zone'
}

Invoke-RiseTest -Name 'Proof: een plan wordt een lijst VM''s met doorlopende namen' -Action {
    $json = New-TestPlanJson -Allocations @(
        (New-TestAllocation -Region 'swedencentral' -Size 'Standard_D4s_v5' -Vms 2),
        (New-TestAllocation -Region 'westeurope' -Size 'Standard_D4as_v5' -Zone 'none' -Vms 1)
    ) -Required 3
    $plan = ConvertFrom-ProofPlan -PlanJson $json -StartIndex 9
    Assert-Equal 3 $plan.Vms.Count 'drie VM''s'
    Assert-Equal 'riseproof-10,riseproof-11,riseproof-12' (
        ($plan.Vms | ForEach-Object { $_.Name }) -join ','
    ) 'de namen gaan door vanaf de vorige ronde'
    Assert-Equal 'rg-riseproof-r1a1-swedencentral' $plan.Vms[0].ResourceGroup `
        'de groep volgt uit het subnet'
    Assert-Equal 'none' $plan.Vms[2].Zone 'een regionale VM heeft zone none'
    Assert-Equal 'feasibleWithTarget' $plan.Outcome 'de uitkomst van het plan'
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
}

Invoke-RiseTest -Name 'Proof: de VM''s worden in de volgorde van het plan aangevraagd en de samenvatting toont de prijs' -Action {
    $json = New-TestPlanJson -Allocations @(
        (New-TestAllocation -Region 'swedencentral' -Size 'Standard_D4as_v5' -Vms 2 -Price 0.184),
        (New-TestAllocation -Region 'northeurope' -Size 'Standard_D4s_v4' -Vms 1 -Price 0.214)
    ) -Required 3
    $plan = ConvertFrom-ProofPlan -PlanJson $json -StartIndex 0
    Assert-Equal 'swedencentral,swedencentral,northeurope' (
        ($plan.Vms | ForEach-Object { $_.Region }) -join ','
    ) 'de volgorde van het plan is de volgorde van de aanvragen'

    $newState = {
        param($Vms)
        [pscustomobject]@{
            Passed = $true
            RequiredVms = 3
            ReadyVms = 3
            Rounds = @([pscustomobject]@{
                Number = 1
                RequiredVms = 3
                PlanOutcome = 'feasibleWithTarget'
                PlanTotalVms = 3
                PlanCost = [decimal] 0.58
                Currency = 'USD'
                Exclusions = @()
                Results = @($Vms | ForEach-Object {
                    [pscustomobject]@{
                        Name = $_.Name; Region = $_.Region; Zone = $_.Zone; VmSize = $_.VmSize
                        PricePerHour = $_.PricePerHour; Status = 'geslaagd'; Seconds = 10
                        Class = ''; Code = ''
                    }
                })
            })
            RegionsUsed = @('northeurope', 'swedencentral')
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
    Assert-True -Condition ($ordered -like '*| riseproof-01 | swedencentral | 1 | Standard_D4as_v5 | 0.1840 | geslaagd |*') `
        -Message 'de eerste aanvraag is de goedkoopste, met de prijs erbij'
    Assert-True -Condition ($ordered -like '*| riseproof-03 | northeurope | 1 | Standard_D4s_v4 | 0.2140 | geslaagd |*') `
        -Message 'de duurste aanvraag staat achteraan'

    $reversed = Format-ProofSummary -State (& $newState @($plan.Vms[2], $plan.Vms[0], $plan.Vms[1]))
    Assert-True -Condition ($reversed -like '*Let op: de VM''s zijn niet aangevraagd van goedkoop naar duur.*') `
        -Message 'een andere volgorde valt op in de samenvatting'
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

Invoke-RiseTest -Name 'Proof: het VM-sjabloon maakt geen openbaar adres en verwijdert NIC en schijf mee' -Action {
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
    Assert-True -Condition ($text -match '(?m)^  group: rise-azure$' -and $text -match 'cancel-in-progress: false') `
        -Message 'de gedeelde wachtrij voor Azure'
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
    Assert-True -Condition ($text -match '(?s)- name: Clean up\s+if: always\(\)') `
        -Message 'het opruimen draait altijd'
    Assert-True -Condition ($text -match '(?s)\n  check:.*Get-ProofRegionList.*\n  vm-creation:') `
        -Message 'de invoer wordt gecontroleerd in de job vóór de goedkeuring'
}

Invoke-RiseTest -Name 'Proof: Nederlandse tekst bevat de verboden woorden niet' -Action {
    foreach ($file in @(
        'deploy\lib\RiseProof.psm1',
        'deploy\proofs\Invoke-VmCreationProof.ps1',
        '.github\workflows\proof-vm-creation.yml'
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
            -PollSeconds 0
        Assert-Equal $case.Verdict $outcome.Verdict "uitkomst $($case.Verdict)"
        Assert-Equal 'centralus' $outcome.Region 'een Amerikaanse regio buiten de lijst, op naam'
        Assert-Equal 'rg-riseproof-r1a1-centralus' ($outcome.Groups -join ',') 'de groep wordt gemeld voor het opruimen'
        Remove-RiseJsonArgumentFiles
    }
}

Invoke-RiseTest -Name 'Proof: de rondes leggen een weigering vast, plannen opnieuw en tellen de VM''s' -Action {
    Reset-ProofFake
    $root = Get-TestRuntimePath -Name 'rounds'
    $script:PlanCalls = [System.Collections.Generic.List[object]]::new()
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
    Assert-True -Condition ($markdown -like '*| riseproof-04 | westeurope | geen | Standard_D4as_v5 | 0.2000 | mislukt |*capacity | AllocationFailed |*') `
        -Message 'een mislukte VM staat in de tabel met prijs, klasse en code'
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
        $output = @(& $powerShell -NoProfile -File (Join-Path $PSScriptRoot '..\proofs\Invoke-VmCreationProof.ps1') -RequiredVms 4 -Regions 'swedencentral,westeurope' 2>&1)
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
    $project = Join-Path $script:Repository 'src\Rise.Plan\Rise.Plan.csproj'
    $dll = @(Get-ChildItem -LiteralPath (Join-Path $script:Repository 'src\Rise.Plan\bin') -Recurse -Filter 'rise-plan.dll' -File -ErrorAction SilentlyContinue) |
        Select-Object -First 1
    if ($null -eq $dll) {
        & dotnet build $project -c Release -v q --nologo | Out-Null
        Assert-Equal 0 $LASTEXITCODE 'rise-plan is gebouwd'
        $dll = @(Get-ChildItem -LiteralPath (Join-Path $script:Repository 'src\Rise.Plan\bin') -Recurse -Filter 'rise-plan.dll' -File) |
            Select-Object -First 1
    }
    $demo = Join-Path $script:Repository 'samples\requirements-demo'
    $copy = Get-TestRuntimePath -Name 'demo-catalog'
    Copy-Item -LiteralPath (Join-Path $demo 'catalog') -Destination $copy -Recurse
    $arguments = @(
        '--requirements', (Join-Path $demo 'requirements.json'),
        '--subnets', (Join-Path $demo 'subnets.json'),
        '--catalog-dir', $copy,
        '--format', 'json'
    )
    $before = (& dotnet $dll.FullName @arguments) -join "`n" | ConvertFrom-Json
    Assert-True -Condition (@($before.allocations).Count -gt 0) -Message 'het plan op de voorbeeldcatalogus heeft toewijzingen'
    $pool = @($before.allocations)[0]
    $skusPath = Join-Path $copy (Join-Path $pool.subscription (Join-Path $pool.region 'skus.json'))
    $changed = Add-ProofCatalogExclusion `
        -SkusPath $skusPath `
        -Region $pool.region `
        -VmSize $pool.vmSize `
        -Zone $pool.zone
    Assert-Equal 1 $changed 'de maat staat in de catalogus'
    $after = (& dotnet $dll.FullName @arguments) -join "`n" | ConvertFrom-Json
    Assert-Equal 0 @(
        @($after.allocations) | Where-Object {
            $_.region -eq $pool.region -and $_.vmSize -eq $pool.vmSize -and $_.zone -eq $pool.zone
        }
    ).Count 'rise-plan plaatst niets meer in de uitgesloten combinatie'

    $usages = Join-Path $copy (Join-Path $pool.subscription (Join-Path $pool.region 'usages.json'))
    Assert-True -Condition ((Set-ProofQuotaOverstatement -UsagesPath $usages -ExtraVCpus 20) -gt 0) `
        -Message 'de gespeelde quota zijn aangepast'
    $played = (& dotnet $dll.FullName @arguments) -join "`n" | ConvertFrom-Json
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

Get-TestCounts | ConvertTo-Json -Compress
}
finally {
    Remove-TestRuntime
}
