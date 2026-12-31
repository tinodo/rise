#Requires -Version 7.0
<#
.SYNOPSIS
Makes the network of the exam VMs of RISE: per region one virtual network with one subnet.

.DESCRIPTION
The exam VMs reach the internet only through the central firewall in the hub, where RISE limits per exam what they may
reach. Azure Virtual Network Manager (AVNM) peers the networks with the hub and routes 0.0.0.0/0 to that firewall. This
script only makes the networks (exam-network.bicep) and then checks that the peering and the route are there.

A network that exists already is not deployed again: a redeployment of a network with its subnet would remove the route
table that AVNM put on that subnet. Without -Apply nothing changes; the script shows what it would do.

Exit codes: 0 ready (or nothing to change), 1 unexpected, 2 not ready, 3 wrong input.

.PARAMETER Networks
The networks as region=range, separated by commas, for example
"swedencentral=10.60.0.0/22,germanywestcentral=10.60.4.0/22". Choose ranges that are used nowhere in the organisation,
because the networks are peered with the hub.

.PARAMETER ResourceGroup
The resource group of the networks.

.PARAMETER SubscriptionId
The subscription of RISE. Not needed with -ValidateOnly.

.PARAMETER Apply
Make the resource group and the networks that are missing, and wait for the route of AVNM.

.PARAMETER ValidateOnly
Only check the input and show the names, without Azure.

.PARAMETER RouteTimeoutSeconds
The longest the script waits for the route of AVNM after -Apply.

.PARAMETER RoutePollSeconds
The time between two checks of the route.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $Networks,

    [ValidatePattern('^rg-rise-[a-z0-9-]{1,60}$')]
    [string] $ResourceGroup = 'rg-rise-exam-network',

    [string] $SubscriptionId = '',

    [switch] $Apply,

    [switch] $ValidateOnly,

    [ValidateRange(0, 3600)]
    [int] $RouteTimeoutSeconds = 1200,

    [ValidateRange(1, 300)]
    [int] $RoutePollSeconds = 30
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot '..\lib\RiseCommon.psm1')
Import-Module (Join-Path $PSScriptRoot '..\lib\RiseProof.psm1')

$script:NamePrefix = 'rise-exam'
$script:SubnetName = 'avd'

function Stop-ExamNetwork {
    param(
        [Parameter(Mandatory)]
        [string] $Message,

        [Parameter(Mandatory)]
        [int] $Code
    )

    Write-Host $Message
    exit $Code
}

function Get-ExamNetworkField {
    param(
        [AllowNull()]
        [object] $InputObject,

        [Parameter(Mandatory)]
        [string] $Name
    )

    if ($null -eq $InputObject) {
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) {
        return $null
    }
    return $property.Value
}

function Get-ExamNetworkRange {
    param(
        [Parameter(Mandatory)]
        [string] $Prefix
    )

    # The first and last address of an IPv4 range as numbers, or $null when the text is no IPv4 range.
    if ($Prefix -notmatch '^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})/(\d{1,2})$') {
        return $null
    }
    $octets = @(1..4 | ForEach-Object { [long] $Matches[$_] })
    $length = [int] $Matches[5]
    if (@($octets | Where-Object { $_ -gt 255 }).Count -gt 0 -or $length -gt 32) {
        return $null
    }
    $address = $octets[0] * 16777216 + $octets[1] * 65536 + $octets[2] * 256 + $octets[3]
    $size = [long] 1 -shl (32 - $length)
    $first = $address - ($address % $size)
    return [pscustomobject]@{
        Address = $address
        PrefixLength = $length
        First = $first
        Last = $first + $size - 1
    }
}

function ConvertTo-ExamNetworkList {
    param(
        [Parameter(Mandatory)]
        [string] $Text
    )

    $privateRanges = @('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16') |
        ForEach-Object { Get-ExamNetworkRange -Prefix $_ }
    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @($Text.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
        $parts = @($item.Split('=') | ForEach-Object { $_.Trim() })
        $region = $parts[0].ToLowerInvariant()
        $range = if ($parts.Count -eq 2) { Get-ExamNetworkRange -Prefix $parts[1] } else { $null }
        if ($region -notmatch '^[a-z]{4,30}[0-9]{0,2}$' -or $null -eq $range) {
            throw "Ongeldig netwerk '$item'. Gebruik regio=adresbereik, bijvoorbeeld swedencentral=10.60.0.0/22."
        }
        if ($range.PrefixLength -lt 16 -or $range.PrefixLength -gt 29 -or $range.Address -ne $range.First) {
            throw "Ongeldig adresbereik '$($parts[1])': gebruik /16 tot /29, beginnend op de netwerkgrens."
        }
        if (@($privateRanges | Where-Object {
                    $range.First -ge $_.First -and $range.Last -le $_.Last
                }).Count -eq 0) {
            throw "Adresbereik '$($parts[1])' is geen privébereik (10/8, 172.16/12 of 192.168/16)."
        }
        foreach ($other in $list) {
            if ($other.Region -eq $region) {
                throw "Regio '$region' staat er twee keer in."
            }
            if ($range.First -le $other.Range.Last -and $other.Range.First -le $range.Last) {
                throw "De adresbereiken van '$($other.Region)' en '$region' overlappen."
            }
        }
        $list.Add([pscustomobject]@{
                Region = $region
                Prefix = $parts[1]
                Range = $range
                VNet = "vnet-$script:NamePrefix-$region"
                Exists = $false
            })
    }
    if ($list.Count -eq 0 -or $list.Count -gt 16) {
        throw 'Geef 1 tot 16 netwerken als regio=adresbereik, gescheiden door komma''s.'
    }
    return $list.ToArray()
}

function ConvertTo-ExamNetworkParameters {
    param(
        [Parameter(Mandatory)]
        [object[]] $List
    )

    return ConvertTo-Json -Depth 8 -Compress -InputObject ([ordered]@{
            '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
            contentVersion = '1.0.0.0'
            parameters = [ordered]@{
                networks = @{
                    value = @($List | ForEach-Object {
                            [ordered]@{ region = $_.Region; addressPrefix = $_.Prefix }
                        })
                }
                namePrefix = @{ value = $script:NamePrefix }
                subnetName = @{ value = $script:SubnetName }
                tags = @{
                    value = [ordered]@{
                        'rise-owner' = 'rise'
                        workload = 'rise'
                        'rise-purpose' = 'exam-network'
                    }
                }
            }
        })
}

function Get-ExamNetworkState {
    param(
        [Parameter(Mandatory)]
        [object] $Network,

        [Parameter(Mandatory)]
        [string] $Subscription
    )

    $notReady = { param($Reason) [pscustomobject]@{ Ready = $false; Peered = $false; Reason = $Reason } }
    $vnet = Invoke-RiseAzJson `
        -Arguments @(
            'network', 'vnet', 'show', '--resource-group', $ResourceGroup, '--name', $Network.VNet, '--output', 'json'
        ) `
        -SubscriptionId $Subscription `
        -AllowFailure
    $subnet = Invoke-RiseAzJson `
        -Arguments @(
            'network', 'vnet', 'subnet', 'show', '--resource-group', $ResourceGroup, '--vnet-name', $Network.VNet,
            '--name', $script:SubnetName, '--output', 'json'
        ) `
        -SubscriptionId $Subscription `
        -AllowFailure
    if (-not $vnet.Success -or -not $subnet.Success) {
        return & $notReady 'het netwerk is niet te lezen'
    }
    $routeTableId = [string] (Get-ExamNetworkField (Get-ExamNetworkField $subnet.Data 'routeTable') 'id')
    if ($routeTableId -notmatch (
            '^/subscriptions/(?<sub>[^/]+)/resourceGroups/(?<group>[^/]+)' +
            '/providers/Microsoft\.Network/routeTables/(?<name>[^/]+)$')) {
        return & $notReady ('geen routetabel van AVNM. Rol de verbindings- en routeringsconfiguratie van AVNM ' +
            'uit naar deze regio en controleer dat het netwerk in de netwerkgroep zit')
    }
    $table = Invoke-RiseAzJson `
        -Arguments @(
            'network', 'route-table', 'show', '--resource-group', $Matches['group'], '--name', $Matches['name'],
            '--subscription', $Matches['sub'], '--output', 'json'
        ) `
        -SubscriptionId $Subscription `
        -AllowFailure
    if (-not $table.Success) {
        return & $notReady 'de routetabel is niet te lezen'
    }
    $defaultRoute = @(Get-ExamNetworkField $table.Data 'routes' | Where-Object {
            (Get-ExamNetworkField $_ 'addressPrefix') -eq '0.0.0.0/0' -and
            (Get-ExamNetworkField $_ 'nextHopType') -eq 'VirtualAppliance'
        })
    if ($defaultRoute.Count -eq 0) {
        return & $notReady 'de routetabel stuurt 0.0.0.0/0 niet naar de firewall'
    }
    if ((Get-ExamNetworkField $table.Data 'disableBgpRoutePropagation') -ne $true) {
        return & $notReady ('de routetabel neemt BGP-routes over; zet in AVNM de optie om BGP-routes uit te ' +
            'schakelen aan')
    }
    $peered = @(Get-ExamNetworkField $vnet.Data 'virtualNetworkPeerings' | Where-Object {
            (Get-ExamNetworkField $_ 'peeringState') -eq 'Connected'
        }).Count -gt 0
    return [pscustomobject]@{ Ready = $true; Peered = $peered; Reason = '' }
}

try {
    $list = @(ConvertTo-ExamNetworkList -Text $Networks)
}
catch {
    Stop-ExamNetwork -Message $_.Exception.Message -Code 3
}

Write-Host "Netwerken voor de examen-VM's in ${ResourceGroup}:"
foreach ($network in $list) {
    Write-Host "  $($network.Region): $($network.VNet) $($network.Prefix) (subnet $script:SubnetName)"
}
if ($ValidateOnly) {
    Write-Host 'De invoer is goed. In Azure is niets gecontroleerd.'
    exit 0
}

$subscription = [guid]::Empty
if (-not [guid]::TryParse($SubscriptionId, [ref] $subscription)) {
    Stop-ExamNetwork -Message 'Geef met -SubscriptionId het abonnement van RISE.' -Code 3
}
$subscriptionId = $subscription.ToString('D')
$template = Join-Path $PSScriptRoot 'exam-network.bicep'

try {
    foreach ($network in $list) {
        $shown = Invoke-RiseAzJson `
            -Arguments @(
                'network', 'vnet', 'show', '--resource-group', $ResourceGroup, '--name', $network.VNet,
                '--output', 'json'
            ) `
            -SubscriptionId $subscriptionId `
            -AllowFailure
        if ($shown.Success) {
            $prefixes = @(Get-ExamNetworkField (Get-ExamNetworkField $shown.Data 'addressSpace') 'addressPrefixes')
            $subnets = @(Get-ExamNetworkField $shown.Data 'subnets' |
                    ForEach-Object { Get-ExamNetworkField $_ 'name' })
            if ($prefixes.Count -ne 1 -or $prefixes[0] -ne $network.Prefix -or $subnets -notcontains $script:SubnetName) {
                Stop-ExamNetwork -Code 3 -Message (
                    "$($network.VNet) bestaat al met een ander adresbereik of zonder subnet $script:SubnetName. " +
                    'Gebruik het bestaande bereik, of verwijder het netwerk eerst.')
            }
            $network.Exists = $true
        }
        elseif (-not $shown.NotFound) {
            throw "$($network.VNet) is niet te lezen: $(Get-ProofFailureReason -Text $shown.FailureText)."
        }
    }
    $missing = @($list | Where-Object { -not $_.Exists })

    if ($missing.Count -gt 0) {
        # An overlap would make the peering of AVNM fail. Networks of other subscriptions are not visible here.
        $others = Invoke-RiseAzJson `
            -Arguments @('network', 'vnet', 'list', '--output', 'json') `
            -SubscriptionId $subscriptionId
        foreach ($prefix in @($others.Data | ForEach-Object {
                    Get-ExamNetworkField (Get-ExamNetworkField $_ 'addressSpace') 'addressPrefixes'
                })) {
            $range = Get-ExamNetworkRange -Prefix ([string] $prefix)
            if ($null -eq $range) {
                continue
            }
            foreach ($network in $missing) {
                if ($range.First -le $network.Range.Last -and $network.Range.First -le $range.Last) {
                    Stop-ExamNetwork -Code 3 -Message (
                        "Het adresbereik van $($network.Region) overlapt met een bestaand netwerk in dit " +
                        'abonnement. Kies een ander bereik.')
                }
            }
        }

        $parameters = New-RiseJsonArgument -Json (ConvertTo-ExamNetworkParameters -List $missing)
        $group = Invoke-RiseAz -Arguments @('group', 'exists', '--name', $ResourceGroup) -SubscriptionId $subscriptionId
        if ($group.Output -eq 'true') {
            $whatIf = Invoke-RiseAz `
                -Arguments @(
                    'deployment', 'group', 'what-if', '--resource-group', $ResourceGroup, '--template-file', $template,
                    '--parameters', $parameters, '--result-format', 'ResourceIdOnly', '--no-prompt'
                ) `
                -SubscriptionId $subscriptionId `
                -AllowFailure `
                -TimeoutSeconds 600
            if (-not $whatIf.Success) {
                Stop-ExamNetwork -Code 2 -Message (
                    "De what-if is mislukt: $(Get-ProofFailureReason -Text $whatIf.FailureText).")
            }
            # Only the lines about RISE: the resource group can hold resources of AVNM, and the log is public.
            $shownLines = @($whatIf.Output -split '\r?\n' |
                    Where-Object { $_ -match "$script:NamePrefix-|Resource changes" })
            Write-Host (Protect-RiseText -Text ($shownLines -join [Environment]::NewLine))
        }
        else {
            Write-Host "De resourcegroep $ResourceGroup bestaat nog niet; alle netwerken hierboven zijn nieuw."
        }

        if ($Apply) {
            if ($group.Output -ne 'true') {
                [void] (Invoke-RiseAz `
                        -Arguments @(
                            'group', 'create', '--name', $ResourceGroup, '--location', $missing[0].Region,
                            '--tags', 'rise-owner=rise', 'workload=rise', 'rise-purpose=exam-network',
                            '--output', 'none'
                        ) `
                        -SubscriptionId $subscriptionId)
            }
            $deployment = Invoke-RiseAz `
                -Arguments @(
                    'deployment', 'group', 'create', '--resource-group', $ResourceGroup,
                    '--name', ('rise-exam-network-{0:yyyyMMddHHmmss}' -f [datetime]::UtcNow),
                    '--template-file', $template, '--parameters', $parameters, '--output', 'none'
                ) `
                -SubscriptionId $subscriptionId `
                -AllowFailure `
                -TimeoutSeconds 900
            if (-not $deployment.Success) {
                Stop-ExamNetwork -Code 2 -Message (
                    "De uitrol is mislukt: $(Get-ProofFailureReason -Text $deployment.FailureText). " +
                    "Controleer de resourcegroep $ResourceGroup en start daarna opnieuw.")
            }
            foreach ($network in $missing) {
                $network.Exists = $true
            }
            Write-Host "Uitgerold: $(@($missing.Region) -join ', ')."
        }
    }
    else {
        Write-Host 'Alle netwerken bestaan al; er wordt niets uitgerold.'
    }

    $pending = @($list | Where-Object { $_.Exists })
    $states = @{}
    $deadline = [datetime]::UtcNow.AddSeconds($(if ($Apply) { $RouteTimeoutSeconds } else { 0 }))
    while ($pending.Count -gt 0) {
        foreach ($network in $pending) {
            $states[$network.Region] = Get-ExamNetworkState -Network $network -Subscription $subscriptionId
        }
        $pending = @($pending | Where-Object { -not $states[$_.Region].Ready })
        if ($pending.Count -eq 0 -or [datetime]::UtcNow -ge $deadline) {
            break
        }
        Write-Host "Wachten op AVNM voor $(@($pending.Region) -join ', ')..."
        Start-Sleep -Seconds $RoutePollSeconds
    }

    foreach ($network in $list) {
        if (-not $network.Exists) {
            Write-Host "  $($network.Region): wordt gemaakt met -Apply."
            continue
        }
        $state = $states[$network.Region]
        if (-not $state.Ready) {
            Write-Host "  $($network.Region): niet klaar: $($state.Reason)."
        }
        elseif ($state.Peered) {
            Write-Host "  $($network.Region): klaar, met peering naar de hub en de route naar de firewall."
        }
        else {
            Write-Host "  $($network.Region): de route naar de firewall staat er, maar ik zie geen verbonden peering."
        }
    }

    if (@($list | Where-Object { $_.Exists -and -not $states[$_.Region].Ready }).Count -gt 0) {
        exit 2
    }
    if (-not $Apply -and $missing.Count -gt 0) {
        Write-Host 'Dit was een controle: er is niets gewijzigd. Start met -Apply om uit te rollen.'
        exit 0
    }
    Write-Host ('Het netwerk is klaar. Zet de subnets in het subnetbestand van de engine, allemaal met hetzelfde ' +
        'egressPath, omdat ze dezelfde firewall delen.')
    exit 0
}
catch {
    Write-Host (Protect-RiseText -Text $_.Exception.Message)
    exit 1
}
finally {
    Remove-RiseJsonArgumentFiles
}
