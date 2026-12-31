[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$script:ExamNetwork = Join-Path $script:RepositoryRoot 'deploy\network\New-RiseExamNetwork.ps1'
$script:Subscription = '00000000-0000-0000-0000-000000000123'
$script:TwoRegions = 'swedencentral=10.60.0.0/22,germanywestcentral=10.60.4.0/22'

function Reset-NetworkFake {
    $global:NETWORK_FAKE = @{
        Calls = [System.Collections.Generic.List[string]]::new()
        Documents = [System.Collections.Generic.List[object]]::new()
        GroupExists = $false
        Networks = @{}
        # AVNM puts a route table and a peering on new networks.
        Avnm = $true
        BgpPropagationOff = $true
        ForeignPrefixes = @()
    }
}

function Add-FakeNetwork {
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [string] $Prefix
    )

    $global:NETWORK_FAKE.Networks[$Name] = @{
        Prefix = $Prefix
        Routed = $global:NETWORK_FAKE.Avnm
    }
}

function global:az {
    $words = @($args | ForEach-Object { [string] $_ })
    $fake = $global:NETWORK_FAKE
    $line = $words -join ' '
    $fake.Calls.Add($line)
    $global:LASTEXITCODE = 0
    switch -Wildcard ($line) {
        'network vnet subnet show *' {
            $network = $fake.Networks[(Get-FakeOption -Words $words -Name '--vnet-name')]
            $subnet = @{ name = 'avd' }
            if ($network.Routed) {
                $subnet.routeTable = @{
                    id = "/subscriptions/$script:Subscription/resourceGroups/AVNM-managed/providers/" +
                    'Microsoft.Network/routeTables/NV_hidden-name'
                }
            }
            return ($subnet | ConvertTo-Json -Depth 5 -Compress)
        }
        'network vnet show *' {
            $name = Get-FakeOption -Words $words -Name '--name'
            if (-not $fake.Networks.ContainsKey($name)) {
                $global:LASTEXITCODE = 3
                return 'ERROR: (ResourceNotFound) The Resource was not found.'
            }
            $network = $fake.Networks[$name]
            $peerings = @(if ($network.Routed) { @{ peeringState = 'Connected' } })
            return (@{
                    name = $name
                    addressSpace = @{ addressPrefixes = @($network.Prefix) }
                    subnets = @(@{ name = 'avd' })
                    virtualNetworkPeerings = $peerings
                } | ConvertTo-Json -Depth 5 -Compress)
        }
        'network vnet list *' {
            $prefixes = @($fake.Networks.Values | ForEach-Object { $_.Prefix }) + @($fake.ForeignPrefixes)
            $items = @($prefixes | ForEach-Object { @{ addressSpace = @{ addressPrefixes = @($_) } } })
            return (ConvertTo-Json -InputObject $items -Depth 5 -Compress)
        }
        'network route-table show *' {
            return (@{
                    disableBgpRoutePropagation = $fake.BgpPropagationOff
                    routes = @(@{ addressPrefix = '0.0.0.0/0'; nextHopType = 'VirtualAppliance' })
                } | ConvertTo-Json -Depth 5 -Compress)
        }
        'group exists *' {
            return $(if ($fake.GroupExists) { 'true' } else { 'false' })
        }
        'group create *' {
            $fake.GroupExists = $true
            return
        }
        'deployment group what-if *' {
            return @(
                "Scope: /subscriptions/$script:Subscription/resourceGroups/rg-rise-exam-network"
                '  + Microsoft.Network/virtualNetworks/vnet-rise-exam-germanywestcentral [2025-05-01]'
                '  * Microsoft.Network/routeTables/NV_hidden-name'
                'Resource changes: 2 to create, 1 to ignore.'
            )
        }
        'deployment group create *' {
            $document = (Get-FakeOption -Words $words -Name '--parameters') | ConvertFrom-Json
            $fake.Documents.Add($document)
            foreach ($network in $document.parameters.networks.value) {
                Add-FakeNetwork -Name "vnet-$($document.parameters.namePrefix.value)-$($network.region)" `
                    -Prefix $network.addressPrefix
            }
            return
        }
        default {
            throw "Fake az: onbekende aanroep '$line'."
        }
    }
}

function Invoke-ExamNetwork {
    param(
        [string] $Networks = $script:TwoRegions,

        [switch] $Apply,

        [switch] $ValidateOnly
    )

    $global:LASTEXITCODE = -1
    $arguments = @{
        Networks = $Networks
        SubscriptionId = $script:Subscription
        Apply = [bool] $Apply
        ValidateOnly = [bool] $ValidateOnly
        RouteTimeoutSeconds = 0
    }
    $output = & $script:ExamNetwork @arguments *>&1 | Out-String
    return [pscustomobject]@{ ExitCode = $global:LASTEXITCODE; Output = $output }
}

function Get-ChangingCalls {
    return @($global:NETWORK_FAKE.Calls | Where-Object { $_ -like 'group create *' -or $_ -like '* group create *' })
}

Invoke-RiseTest 'Netwerk: verkeerde invoer stopt met code 3 zonder Azure' {
    foreach ($networks in @(
            'swedencentral=10.60.1.0/22',
            'swedencentral=8.8.0.0/22',
            'swedencentral=10.60.0.0/22,westeurope=10.60.0.0/24',
            'swedencentral=10.60.0.0/22,swedencentral=10.61.0.0/22',
            'swedencentral')) {
        Reset-NetworkFake
        $result = Invoke-ExamNetwork -Networks $networks
        Assert-Equal 3 $result.ExitCode "invoer '$networks'"
        Assert-Equal 0 $global:NETWORK_FAKE.Calls.Count "geen az bij '$networks'"
    }
    Reset-NetworkFake
    Assert-Equal 0 (Invoke-ExamNetwork -ValidateOnly).ExitCode 'goede invoer'
    Assert-Equal 0 $global:NETWORK_FAKE.Calls.Count 'geen az bij alleen controle van de invoer'
}

Invoke-RiseTest 'Netwerk: zonder -Apply verandert er niets' {
    Reset-NetworkFake
    $result = Invoke-ExamNetwork

    Assert-Equal 0 $result.ExitCode $result.Output
    Assert-Equal 0 @(Get-ChangingCalls).Count 'niets gemaakt'
    Assert-True ($result.Output -like '*swedencentral: wordt gemaakt met -Apply*') $result.Output
    Assert-True ($result.Output -like '*Dit was een controle*') $result.Output
}

Invoke-RiseTest 'Netwerk: -Apply maakt de resourcegroep en de netwerken en controleert de route van AVNM' {
    Reset-NetworkFake
    $result = Invoke-ExamNetwork -Apply

    Assert-Equal 0 $result.ExitCode $result.Output
    Assert-Sequence $global:NETWORK_FAKE.Calls.ToArray() `
        @('group create --name rg-rise-exam-network --location swedencentral', 'deployment group create') 'volgorde'
    $parameters = $global:NETWORK_FAKE.Documents[0].parameters
    Assert-Equal '10.60.0.0/22|10.60.4.0/22' (@($parameters.networks.value.addressPrefix) -join '|') 'bereiken'
    Assert-Equal 'exam-network' $parameters.tags.value.'rise-purpose' 'tags'
    Assert-True ($result.Output -like '*germanywestcentral: klaar, met peering naar de hub*') $result.Output
    Assert-True ($result.Output -notmatch 'NV_hidden|0000-0000') 'geen namen van AVNM of ID''s in het log'
}

Invoke-RiseTest 'Netwerk: een bestaand netwerk wordt niet opnieuw uitgerold' {
    Reset-NetworkFake
    $global:NETWORK_FAKE.GroupExists = $true
    Add-FakeNetwork -Name 'vnet-rise-exam-swedencentral' -Prefix '10.60.0.0/22'
    $result = Invoke-ExamNetwork -Apply

    Assert-Equal 0 $result.ExitCode $result.Output
    $regions = @($global:NETWORK_FAKE.Documents[0].parameters.networks.value.region) -join '|'
    Assert-Equal 'germanywestcentral' $regions 'alleen het ontbrekende netwerk'
    Assert-True ($result.Output -like '*Resource changes*') 'de what-if staat in het log'
    Assert-True ($result.Output -notmatch 'NV_hidden|0000-0000') 'alleen regels over RISE'
}

Invoke-RiseTest 'Netwerk: een ander bereik of een overlap met een bestaand netwerk stopt met code 3' {
    Reset-NetworkFake
    $global:NETWORK_FAKE.GroupExists = $true
    Add-FakeNetwork -Name 'vnet-rise-exam-swedencentral' -Prefix '10.70.0.0/22'
    Assert-Equal 3 (Invoke-ExamNetwork -Apply).ExitCode 'ander bereik'
    Assert-Equal 0 @(Get-ChangingCalls).Count 'niets gemaakt bij een ander bereik'

    Reset-NetworkFake
    $global:NETWORK_FAKE.ForeignPrefixes = @('10.60.4.0/24')
    $result = Invoke-ExamNetwork -Apply
    Assert-Equal 3 $result.ExitCode $result.Output
    Assert-Equal 0 @(Get-ChangingCalls).Count 'niets gemaakt bij overlap'
}

Invoke-RiseTest 'Netwerk: zonder route naar de firewall is het netwerk niet klaar' {
    Reset-NetworkFake
    $global:NETWORK_FAKE.Avnm = $false
    $result = Invoke-ExamNetwork -Apply
    Assert-Equal 2 $result.ExitCode $result.Output
    Assert-True ($result.Output -like '*niet klaar: geen routetabel van AVNM*') $result.Output

    Reset-NetworkFake
    $global:NETWORK_FAKE.BgpPropagationOff = $false
    $result = Invoke-ExamNetwork -Apply
    Assert-Equal 2 $result.ExitCode $result.Output
    Assert-True ($result.Output -like '*BGP-routes*') $result.Output
}

Get-TestCounts | ConvertTo-Json -Compress
# A workflow step ends with the last exit code, and some tests expect a failure.
$global:LASTEXITCODE = 0