Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'RiseCommon.psm1')
Import-Module (Join-Path $PSScriptRoot 'RiseProof.psm1')

# The AVD phase of the VM-creation proof (P-16). It turns VMs that the proof placed over several
# sizes and regions into hosts of one Azure Virtual Desktop host pool, and shows that they register,
# stay healthy after a restart and can be drained. Everything goes through Invoke-RiseAz, so the
# tests run it with a fake az. Design: avd-proof/P16-ontwerp-v1.1 (private record).
#
# Secrets: the registration token lives in one local variable of Invoke-ProofAvd. It is registered
# as a secret of the run the moment it exists, goes to a VM only as a protected parameter of a Run
# Command, is revoked as soon as the hosts registered, and is never printed. Nothing here prints an
# answer of Azure, a body or an ID: only counts, names of our own and allow-listed values.

$script:ComputeApiVersion = '2024-07-01'
$script:ExtensionName = 'AADLoginForWindows'
$script:RunCommandName = 'rise-avd-agent'
# Upper bound of what a NAT gateway and a Standard public IP cost together per hour: the list price
# of a NAT gateway is about 0.045 USD and of the address 0.005 USD. The data volume is negligible.
$script:EgressUsdPerHourPerRegion = [decimal] 0.06

function Write-ProofAvdLog {
    param(
        [AllowNull()]
        [string] $Message
    )

    Write-Host (Protect-RiseText -Text $Message)
}

function New-ProofAvdNames {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^r[0-9]{1,14}a[0-9]{1,3}$')]
        [string] $RunTag
    )

    return [pscustomobject]@{
        ResourceGroup = "rg-riseproof-$RunTag-avd"
        HostPool = "rise-hp-$RunTag"
        ApplicationGroup = "rise-dag-$RunTag"
        Workspace = "rise-ws-$RunTag"
    }
}

function New-ProofAvdState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [int] $Requested,

        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Region,

        [Parameter(Mandatory)]
        [string] $ApiVersion
    )

    return [pscustomobject]@{
        Requested = $Requested
        Region = $Region
        ApiVersion = $ApiVersion
        Passed = $false
        Verdict = 'De AVD-fase is niet uitgevoerd.'
        Hosts = @()
        EgressRegions = @()
        Phases = [ordered]@{}
        TokenRevoked = $false
        LeftBehindDevices = @()
        EgressStartedUtc = $null
        Notes = [System.Collections.Generic.List[string]]::new()
    }
}

function Get-ProofAvdEgressCost {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [int] $RegionCount,

        [Parameter(Mandatory)]
        [double] $Hours
    )

    if ($RegionCount -lt 1 -or $Hours -le 0) {
        return [decimal] 0
    }
    return [math]::Round(
        $script:EgressUsdPerHourPerRegion * [decimal] $RegionCount * [decimal] $Hours,
        2)
}

function Get-ProofAvdVmId {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [Parameter(Mandatory)]
        [object] $Vm
    )

    return "/subscriptions/$SubscriptionId/resourceGroups/$($Vm.ResourceGroup)" +
        "/providers/Microsoft.Compute/virtualMachines/$($Vm.Name)"
}

function Select-ProofAvdHosts {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Vms,

        [Parameter(Mandatory)]
        [ValidateRange(1, 6)]
        [int] $Count
    )

    # Cover as many regions as possible, then as many different sizes in a region, then fill up.
    # The choice is deterministic: the same VMs always give the same hosts.
    $pool = @($Vms | Sort-Object { $_.Region }, { $_.VmSize }, { $_.Name })
    $chosen = [System.Collections.Generic.List[object]]::new()
    $regions = @{}
    $combinations = @{}
    foreach ($vm in $pool) {
        if ($chosen.Count -ge $Count) {
            break
        }
        if (-not $regions.ContainsKey($vm.Region)) {
            $regions[$vm.Region] = $true
            $combinations["$($vm.Region)|$($vm.VmSize)"] = $true
            $chosen.Add($vm)
        }
    }
    foreach ($vm in $pool) {
        if ($chosen.Count -ge $Count) {
            break
        }
        $combination = "$($vm.Region)|$($vm.VmSize)"
        if (-not $combinations.ContainsKey($combination) -and -not $chosen.Contains($vm)) {
            $combinations[$combination] = $true
            $chosen.Add($vm)
        }
    }
    foreach ($vm in $pool) {
        if ($chosen.Count -ge $Count) {
            break
        }
        if (-not $chosen.Contains($vm)) {
            $chosen.Add($vm)
        }
    }
    return @($chosen | Sort-Object { $_.Name })
}

function Assert-ProofAvdRegion {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Region,

        [Parameter(Mandatory)]
        [string[]] $ProviderLocations,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]] $AllowedLocations
    )

    # A person designates the region of the AVD objects; there is no default. The messages
    # never repeat the input: they reach the public log.
    $name = $Region.Trim().ToLowerInvariant()
    if ($name -notmatch '^[a-z]{4,30}[0-9]{0,2}$') {
        throw 'avd_region heeft niet de vorm van een regionaam: kleine letters, hooguit twee cijfers aan het eind.'
    }
    if ($name -notin @($ProviderLocations)) {
        throw 'In de aangewezen regio kan Microsoft.DesktopVirtualization geen host pools maken. Kies een regio waar AVD-objecten bestaan, bijvoorbeeld northeurope of uksouth.'
    }
    if ($name -notin @($AllowedLocations)) {
        throw 'Het beleid met de toegestane regio''s staat de aangewezen AVD-regio niet toe.'
    }
    return $name
}

function Get-ProofAvdProviderLocations {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [ValidateRange(0, 3600)]
        [int] $RegisterTimeoutSeconds = 600
    )

    $arguments = @('provider', 'show', '--namespace', 'Microsoft.DesktopVirtualization', '--output', 'json')
    $show = Invoke-RiseAzJson -Arguments $arguments -SubscriptionId $SubscriptionId -AllowFailure
    if (-not $show.Success) {
        throw 'De resource provider Microsoft.DesktopVirtualization is niet te lezen.'
    }
    if ((Get-ProofValue -InputObject $show.Data -Name 'registrationState') -ne 'Registered') {
        Write-ProofAvdLog 'De resource provider Microsoft.DesktopVirtualization is nog niet geregistreerd; de proef registreert hem.'
        $register = Invoke-RiseAz `
            -Arguments @('provider', 'register', '--namespace', 'Microsoft.DesktopVirtualization', '--wait') `
            -SubscriptionId $SubscriptionId `
            -AllowFailure `
            -TimeoutSeconds $RegisterTimeoutSeconds
        if (-not $register.Success) {
            throw 'Het registreren van de resource provider Microsoft.DesktopVirtualization mislukte.'
        }
        $show = Invoke-RiseAzJson -Arguments $arguments -SubscriptionId $SubscriptionId -AllowFailure
        if (-not $show.Success -or
            (Get-ProofValue -InputObject $show.Data -Name 'registrationState') -ne 'Registered') {
            throw 'De resource provider Microsoft.DesktopVirtualization staat na het registreren niet op Registered.'
        }
    }
    $type = @(
        @(Get-ProofValue -InputObject $show.Data -Name 'resourceTypes' -Default @()) |
            Where-Object { (Get-ProofValue -InputObject $_ -Name 'resourceType' -Default '') -eq 'hostPools' }
    ) | Select-Object -First 1
    $locations = @(
        @(Get-ProofValue -InputObject $type -Name 'locations' -Default @()) |
            ForEach-Object { ([string] $_).ToLowerInvariant() -replace '\s', '' } |
            Where-Object { $_ }
    )
    if ($locations.Count -eq 0) {
        throw 'Microsoft.DesktopVirtualization noemt geen regio''s voor host pools.'
    }
    return $locations
}

function ConvertFrom-ProofAvdFacts {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Output
    )

    # The guest script prints `rise.<name>=<value>` lines. Only a line of exactly that shape
    # counts, and only short values: nothing else of the output is ever used or shown.
    $facts = @{}
    foreach ($line in @(([string] $Output) -split "`r?`n")) {
        $match = [regex]::Match(
            $line,
            '^\s*rise\.(?<name>[a-z]{2,20})=(?<value>[A-Za-z0-9._-]{1,60})\s*$')
        if ($match.Success) {
            $facts[$match.Groups['name'].Value] = $match.Groups['value'].Value
        }
    }
    return $facts
}

function Get-ProofAvdHostStates {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $SessionHosts,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Hosts
    )

    # Matches the session hosts of the answer to our hosts: by the resource ID of the VM, which the
    # agent reports, and otherwise by the computer name in the name of the session host.
    foreach ($item in $Hosts) {
        $match = @(
            @($SessionHosts) | Where-Object {
                $properties = Get-ProofValue -InputObject $_ -Name 'properties'
                $resourceId = [string] (Get-ProofValue -InputObject $properties -Name 'resourceId' -Default '')
                $leaf = ([string] (Get-ProofValue -InputObject $_ -Name 'name' -Default '')).Split('/')[-1].Split('.')[0]
                ($resourceId -and $resourceId -ieq $item.VmId) -or ($leaf -ieq $item.ComputerName)
            }
        ) | Select-Object -First 1
        if ($null -eq $match) {
            [pscustomobject]@{
                ComputerName = $item.ComputerName
                Found = $false
                Status = '-'
                FailedChecks = @()
                Heartbeat = $null
                AllowNewSession = $null
                Id = ''
            }
            continue
        }
        $properties = Get-ProofValue -InputObject $match -Name 'properties'
        $failed = @(
            @(Get-ProofValue -InputObject $properties -Name 'sessionHostHealthCheckResults' -Default @()) |
                Where-Object { (Get-ProofValue -InputObject $_ -Name 'healthCheckResult' -Default '') -eq 'HealthCheckFailed' } |
                ForEach-Object { [string] (Get-ProofValue -InputObject $_ -Name 'healthCheckName' -Default '') } |
                Where-Object { $_ -match '^[A-Za-z0-9]{3,60}$' }
        )
        $heartbeat = $null
        $beat = [datetimeoffset]::MinValue
        if ([datetimeoffset]::TryParse(
                [string] (Get-ProofValue -InputObject $properties -Name 'lastHeartBeat' -Default ''),
                [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::AssumeUniversal,
                [ref] $beat)) {
            $heartbeat = $beat.UtcDateTime
        }
        $status = [string] (Get-ProofValue -InputObject $properties -Name 'status' -Default '-')
        [pscustomobject]@{
            ComputerName = $item.ComputerName
            Found = $true
            Status = $(if ($status -match '^[A-Za-z]{3,40}$') { $status } else { 'onbekend' })
            FailedChecks = $failed
            Heartbeat = $heartbeat
            AllowNewSession = Get-ProofValue -InputObject $properties -Name 'allowNewSession'
            Id = [string] (Get-ProofValue -InputObject $match -Name 'id' -Default '')
        }
    }
}

function Wait-ProofAvdCondition {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [scriptblock] $Condition,

        [Parameter(Mandatory)]
        [double] $TimeoutMinutes,

        [Parameter(Mandatory)]
        [datetime] $DeadlineUtc,

        [ValidateRange(0, 300)]
        [int] $PollSeconds = 20
    )

    # Polls until the condition holds, the budget of this wait ends, or the deadline of the whole
    # proof passes, whichever comes first. The condition returns a bool as its last output.
    $end = [datetime]::UtcNow.AddMinutes($TimeoutMinutes)
    if ($end -gt $DeadlineUtc) {
        $end = $DeadlineUtc
    }
    while ($true) {
        $output = @(& $Condition)
        if ($output.Count -gt 0 -and [bool] $output[-1]) {
            return $true
        }
        if ([datetime]::UtcNow -ge $end) {
            return $false
        }
        if ($PollSeconds -gt 0) {
            Start-Sleep -Seconds $PollSeconds
        }
    }
}

function New-ProofAvdParametersJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Values
    )

    $parameters = [ordered]@{}
    foreach ($key in $Values.Keys) {
        $parameters[$key] = @{ value = $Values[$key] }
    }
    return ConvertTo-Json -Depth 8 -InputObject ([ordered]@{
        '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
        contentVersion = '1.0.0.0'
        parameters = $parameters
    })
}

function Submit-ProofAvdDeployment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [string] $TemplatePath,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Values,

        [Parameter(Mandatory)]
        [string] $SubscriptionId
    )

    $parameterArgument = New-RiseJsonArgument -Json (New-ProofAvdParametersJson -Values $Values)
    $submit = Invoke-RiseAz `
        -Arguments @(
            'deployment', 'group', 'create',
            '--resource-group', $ResourceGroup,
            '--name', $Name,
            '--template-file', $TemplatePath,
            '--parameters', $parameterArgument,
            '--no-wait',
            '--output', 'none'
        ) `
        -SubscriptionId $SubscriptionId `
        -AllowFailure `
        -TimeoutSeconds 180
    if (-not $submit.Success) {
        throw "De deployment '$Name' kon niet worden gestart: $(Get-ProofFailureReason -Text $submit.FailureText)."
    }
}

function Wait-ProofAvdDeployments {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object[]] $Items,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [Parameter(Mandatory)]
        [double] $TimeoutMinutes,

        [Parameter(Mandatory)]
        [datetime] $DeadlineUtc,

        [ValidateRange(0, 300)]
        [int] $PollSeconds = 20
    )

    # Items: @{ Group; Name }. Returns the failures as text without IDs: one entry per failed deployment.
    $done = @{}
    $failures = [System.Collections.Generic.List[string]]::new()
    $finished = Wait-ProofAvdCondition `
        -TimeoutMinutes $TimeoutMinutes `
        -DeadlineUtc $DeadlineUtc `
        -PollSeconds $PollSeconds `
        -Condition {
            foreach ($item in $Items) {
                if ($done.ContainsKey($item.Name)) {
                    continue
                }
                $show = Invoke-RiseAzJson `
                    -Arguments @(
                        'deployment', 'group', 'show',
                        '--resource-group', $item.Group,
                        '--name', $item.Name,
                        '--output', 'json'
                    ) `
                    -SubscriptionId $SubscriptionId `
                    -AllowFailure
                if (-not $show.Success) {
                    continue
                }
                $properties = Get-ProofValue -InputObject $show.Data -Name 'properties'
                $state = [string] (Get-ProofValue -InputObject $properties -Name 'provisioningState' -Default '')
                if ($state -eq 'Succeeded') {
                    $done[$item.Name] = $true
                }
                elseif ($state -in @('Failed', 'Canceled')) {
                    $done[$item.Name] = $true
                    $errorText = ConvertTo-Json `
                        -InputObject (Get-ProofValue -InputObject $properties -Name 'error') `
                        -Depth 12 `
                        -Compress
                    $failures.Add("$($item.Name): $(Get-ProofFailureReason -Text $errorText)")
                }
            }
            return ($done.Count -ge @($Items).Count)
        }
    if (-not $finished) {
        foreach ($item in $Items) {
            if (-not $done.ContainsKey($item.Name)) {
                $failures.Add("$($item.Name): niet klaar binnen de tijd")
            }
        }
    }
    return @($failures)
}

function Invoke-ProofAvd {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $ReadyVms,

        [Parameter(Mandatory)]
        [object[]] $Networks,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [Parameter(Mandatory)]
        [ValidatePattern('^r[0-9]{1,14}a[0-9]{1,3}$')]
        [string] $RunTag,

        [Parameter(Mandatory)]
        [string] $AvdRegion,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]] $AllowedLocations,

        [Parameter(Mandatory)]
        [ValidateRange(1, 6)]
        [int] $HostCount,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Tags,

        [Parameter(Mandatory)]
        [string] $ProofDirectory,

        [Parameter(Mandatory)]
        [datetime] $DeadlineUtc,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[string]] $GroupsToDelete,

        [ValidateRange(0, 300)]
        [int] $PollSeconds = 20,

        [ValidateRange(0.0001, 1)]
        [double] $BudgetScale = 1
    )

    $api = Get-ProofAvdApiVersion
    $names = New-ProofAvdNames -RunTag $RunTag
    $state = New-ProofAvdState -Requested $HostCount -Region $AvdRegion -ApiVersion $api
    $poolId = "/subscriptions/$SubscriptionId/resourceGroups/$($names.ResourceGroup)" +
        "/providers/Microsoft.DesktopVirtualization/hostPools/$($names.HostPool)"
    $hosts = [System.Collections.Generic.List[object]]::new()
    $token = $null
    $tokenRevoked = $false
    $phaseStart = [datetime]::UtcNow

    try {
        # 1. Provider, region, hosts.
        $locations = @(Get-ProofAvdProviderLocations -SubscriptionId $SubscriptionId)
        $region = Assert-ProofAvdRegion `
            -Region $AvdRegion `
            -ProviderLocations $locations `
            -AllowedLocations $AllowedLocations
        $selected = @(Select-ProofAvdHosts -Vms $ReadyVms -Count $HostCount)
        if ($selected.Count -lt $HostCount) {
            throw "Er zijn $($selected.Count) VM's klaar en $HostCount nodig voor de AVD-fase."
        }
        foreach ($vm in $selected) {
            $hosts.Add([pscustomobject]@{
                Vm = $vm
                VmName = [string] $vm.Name
                ComputerName = Get-ProofComputerName -RunTag $RunTag -VmName $vm.Name
                VmId = Get-ProofAvdVmId -SubscriptionId $SubscriptionId -Vm $vm
                Region = [string] $vm.Region
                VmSize = [string] $vm.VmSize
                DiskController = [string] (Get-ProofValue -InputObject $vm -Name 'DiskController' -Default '')
                Extension = '-'
                AadJoined = '-'
                AgentExit = '-'
                BootLoaderExit = '-'
                Registered = $false
                RegisteredSeconds = $null
                Status = '-'
                FailedChecks = @()
                RestartSeconds = $null
                StatusAfterRestart = '-'
                Drained = $false
                Failure = ''
                Stage = 'new'
                ScriptDoneUtc = $null
                SessionHostId = ''
            })
        }
        $state.Hosts = @($hosts)
        $hostRegions = @($hosts | ForEach-Object { $_.Region } | Sort-Object -Unique)
        Write-ProofAvdLog ("AVD: {0} VM's gekozen uit {1} regio('s); de AVD-objecten komen in {2}." -f $hosts.Count, $hostRegions.Count, $region)

        # 2. Outbound access per region and the AVD objects, in parallel.
        $groupExists = Invoke-RiseAz `
            -Arguments @('group', 'exists', '--name', $names.ResourceGroup, '--output', 'tsv') `
            -SubscriptionId $SubscriptionId `
            -AllowFailure
        if (-not $groupExists.Success -or $groupExists.Output.Trim() -ne 'false') {
            throw 'De resource group voor de AVD-objecten bestaat al of de controle erop mislukte.'
        }
        $GroupsToDelete.Add($names.ResourceGroup)
        $tagArguments = ConvertTo-ProofTagArguments -Tags $Tags
        $createGroup = Invoke-RiseAz `
            -Arguments (@(
                'group', 'create',
                '--name', $names.ResourceGroup,
                '--location', $region,
                '--tags'
            ) + $tagArguments + @('--output', 'none')) `
            -SubscriptionId $SubscriptionId `
            -AllowFailure `
            -TimeoutSeconds 300
        if (-not $createGroup.Success) {
            throw "De resource group voor de AVD-objecten kon niet worden gemaakt: $(Get-ProofFailureReason -Text $createGroup.FailureText)."
        }
        $state.EgressStartedUtc = [datetime]::UtcNow
        $deployments = [System.Collections.Generic.List[object]]::new()
        foreach ($hostRegion in $hostRegions) {
            $network = @($Networks | Where-Object { $_.Region -eq $hostRegion }) | Select-Object -First 1
            if ($null -eq $network) {
                throw 'Een gekozen VM staat in een regio zonder testnetwerk.'
            }
            Submit-ProofAvdDeployment `
                -ResourceGroup $network.ResourceGroup `
                -Name "egress-$hostRegion" `
                -TemplatePath (Join-Path $ProofDirectory 'egress.template.json') `
                -Values ([ordered]@{
                    location = $hostRegion
                    virtualNetworkName = $network.VirtualNetwork
                    subnetName = $network.Subnet
                    subnetPrefix = $network.SubnetPrefix
                    networkSecurityGroupName = $network.Nsg
                    publicIpName = "pip-riseproof-$hostRegion"
                    natGatewayName = "nat-riseproof-$hostRegion"
                    tags = $Tags
                }) `
                -SubscriptionId $SubscriptionId
            $deployments.Add([pscustomobject]@{ Group = $network.ResourceGroup; Name = "egress-$hostRegion" })
        }
        $state.EgressRegions = $hostRegions
        Submit-ProofAvdDeployment `
            -ResourceGroup $names.ResourceGroup `
            -Name 'avd-objects' `
            -TemplatePath (Join-Path $ProofDirectory 'avd.template.json') `
            -Values ([ordered]@{
                location = $region
                hostPoolName = $names.HostPool
                applicationGroupName = $names.ApplicationGroup
                workspaceName = $names.Workspace
                tags = $Tags
            }) `
            -SubscriptionId $SubscriptionId
        $deployments.Add([pscustomobject]@{ Group = $names.ResourceGroup; Name = 'avd-objects' })
        $failures = @(Wait-ProofAvdDeployments `
            -Items @($deployments) `
            -SubscriptionId $SubscriptionId `
            -TimeoutMinutes (12 * $BudgetScale) `
            -DeadlineUtc $DeadlineUtc `
            -PollSeconds $PollSeconds)
        $state.Phases['netwerk'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds
        if ($failures.Count -gt 0) {
            throw "Het uitgaande verkeer of de AVD-objecten zijn niet gemaakt: $($failures -join '; ')."
        }
        Write-ProofAvdLog 'AVD: NAT-gateways en AVD-objecten zijn klaar.'

        # 3. The registration token: in memory, masked at once.
        $phaseStart = [datetime]::UtcNow
        $expiry = [datetime]::UtcNow.AddHours(2).ToString(
            'yyyy-MM-ddTHH:mm:ss.fffZ',
            [System.Globalization.CultureInfo]::InvariantCulture)
        $update = Invoke-ProofAvdRest `
            -Method patch -ResourceId $poolId -ApiVersion $api -SubscriptionId $SubscriptionId `
            -Body @{ properties = @{ registrationInfo = @{ expirationTime = $expiry; registrationTokenOperation = 'Update' } } } `
            -RetrySeconds $PollSeconds
        if (-not $update.Success) {
            throw "Een registratietoken voor de host pool is niet te maken: $(Get-ProofFailureReason -Text $update.FailureText)."
        }
        $retrieve = Invoke-ProofAvdRest `
            -Method post -ResourceId "$poolId/retrieveRegistrationToken" -ApiVersion $api -SubscriptionId $SubscriptionId `
            -RetrySeconds $PollSeconds
        if ($retrieve.Success) {
            $token = [string] (Get-ProofValue -InputObject $retrieve.Data -Name 'token' -Default '')
        }
        if ([string]::IsNullOrWhiteSpace($token)) {
            $registrationInfo = Get-ProofValue -InputObject (Get-ProofValue -InputObject $update.Data -Name 'properties') -Name 'registrationInfo'
            $token = [string] (Get-ProofValue -InputObject $registrationInfo -Name 'token' -Default '')
        }
        if ([string]::IsNullOrWhiteSpace($token)) {
            throw 'Azure gaf geen registratietoken voor de host pool.'
        }
        Register-ProofSecretMask -Value $token
        $state.Phases['token'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds

        # 4. SYSTEM identity exists since the VM was made; the Entra login extension joins the VM.
        $phaseStart = [datetime]::UtcNow
        foreach ($item in $hosts) {
            $put = Invoke-ProofAvdRest `
                -Method put -ResourceId "$($item.VmId)/extensions/$script:ExtensionName" `
                -ApiVersion $script:ComputeApiVersion -SubscriptionId $SubscriptionId `
                -Body @{
                    location = $item.Region
                    properties = @{
                        publisher = 'Microsoft.Azure.ActiveDirectory'
                        type = $script:ExtensionName
                        typeHandlerVersion = '2.0'
                        autoUpgradeMinorVersion = $true
                    }
                } `
                -RetrySeconds $PollSeconds
            if ($put.Success) {
                $item.Stage = 'extension'
            }
            else {
                $item.Extension = 'mislukt'
                $item.Failure = "extensie: $(Get-ProofFailureReason -Text $put.FailureText)"
                $item.Stage = 'failed'
            }
        }
        [void] (Wait-ProofAvdCondition `
            -TimeoutMinutes (12 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds `
            -Condition {
                foreach ($item in @($hosts | Where-Object { $_.Stage -eq 'extension' })) {
                    $get = Invoke-ProofAvdRest `
                        -Method get -ResourceId "$($item.VmId)/extensions/$script:ExtensionName" `
                        -ApiVersion $script:ComputeApiVersion -SubscriptionId $SubscriptionId `
                        -Attempts 1
                    if (-not $get.Success) {
                        continue
                    }
                    $provisioning = [string] (Get-ProofValue -InputObject (
                        Get-ProofValue -InputObject $get.Data -Name 'properties') -Name 'provisioningState' -Default '')
                    if ($provisioning -eq 'Succeeded') {
                        $item.Extension = 'geslaagd'
                        $item.Stage = 'extension-done'
                    }
                    elseif ($provisioning -in @('Failed', 'Canceled')) {
                        $item.Extension = 'mislukt'
                        $item.Failure = 'extensie: provisioningState ' + $provisioning
                        $item.Stage = 'failed'
                    }
                }
                return (@($hosts | Where-Object { $_.Stage -eq 'extension' }).Count -eq 0)
            })
        foreach ($item in @($hosts | Where-Object { $_.Stage -eq 'extension' })) {
            $item.Extension = 'tijdslimiet'
            $item.Failure = 'extensie: niet klaar binnen de tijd'
            $item.Stage = 'failed'
        }
        $state.Phases['extensie'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds

        # 5. The agent: one managed Run Command per VM; the token is a protected parameter.
        $phaseStart = [datetime]::UtcNow
        # ReadAllText, not Get-Content: Get-Content decorates the string with provider properties
        # and ConvertTo-Json then walks the whole drive object (very slow, and it runs out of memory).
        $guestScript = [System.IO.File]::ReadAllText((Join-Path $ProofDirectory 'guest\Install-AvdAgent.ps1'))
        foreach ($item in @($hosts | Where-Object { $_.Stage -eq 'extension-done' })) {
            $put = Invoke-ProofAvdRest `
                -Method put -ResourceId "$($item.VmId)/runCommands/$script:RunCommandName" `
                -ApiVersion $script:ComputeApiVersion -SubscriptionId $SubscriptionId `
                -Body @{
                    location = $item.Region
                    properties = @{
                        source = @{ script = $guestScript }
                        protectedParameters = @(@{ name = 'RegistrationToken'; value = $token })
                        asyncExecution = $true
                        timeoutInSeconds = 1500
                    }
                } `
                -RetrySeconds $PollSeconds
            if ($put.Success) {
                $item.Stage = 'script'
            }
            else {
                $item.Failure = "agent: $(Get-ProofFailureReason -Text $put.FailureText)"
                $item.Stage = 'failed'
            }
        }
        [void] (Wait-ProofAvdCondition `
            -TimeoutMinutes (18 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds `
            -Condition {
                foreach ($item in @($hosts | Where-Object { $_.Stage -eq 'script' })) {
                    $get = Invoke-ProofAvdRest `
                        -Method get -ResourceId "$($item.VmId)/runCommands/$script:RunCommandName" `
                        -ApiVersion $script:ComputeApiVersion -SubscriptionId $SubscriptionId `
                        -QueryParameters @('$expand=instanceView') -Attempts 1
                    if (-not $get.Success) {
                        continue
                    }
                    $view = Get-ProofValue -InputObject (
                        Get-ProofValue -InputObject $get.Data -Name 'properties') -Name 'instanceView'
                    $execution = [string] (Get-ProofValue -InputObject $view -Name 'executionState' -Default '')
                    if ($execution -notin @('Succeeded', 'Failed', 'TimedOut', 'Canceled')) {
                        continue
                    }
                    $facts = ConvertFrom-ProofAvdFacts -Output ([string] (Get-ProofValue -InputObject $view -Name 'output' -Default ''))
                    foreach ($pair in @(
                        @('aadjoined', 'AadJoined'),
                        @('agentexit', 'AgentExit'),
                        @('bootloaderexit', 'BootLoaderExit')
                    )) {
                        if ($facts.ContainsKey($pair[0])) {
                            $item.($pair[1]) = $facts[$pair[0]]
                        }
                    }
                    $item.ScriptDoneUtc = [datetime]::UtcNow
                    if ($execution -eq 'Succeeded' -and $facts['result'] -eq 'ok' -and $item.AadJoined -eq 'YES') {
                        $item.Stage = 'script-done'
                    }
                    else {
                        $reason = if ($facts.ContainsKey('error')) { $facts['error'] } else { $execution }
                        $item.Failure = "agent: $reason"
                        $item.Stage = 'failed'
                    }
                    # The Run Command holds the token as a protected parameter: it goes now.
                    [void] (Invoke-ProofAvdRest `
                        -Method delete -ResourceId "$($item.VmId)/runCommands/$script:RunCommandName" `
                        -ApiVersion $script:ComputeApiVersion -SubscriptionId $SubscriptionId `
                        -Attempts 2 -RetrySeconds $PollSeconds)
                }
                return (@($hosts | Where-Object { $_.Stage -eq 'script' }).Count -eq 0)
            })
        foreach ($item in @($hosts | Where-Object { $_.Stage -eq 'script' })) {
            $item.Failure = 'agent: niet klaar binnen de tijd'
            $item.Stage = 'failed'
        }
        $state.Phases['agent'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds

        # 6. Registration: every host must show up Available, without a failed health check.
        $phaseStart = [datetime]::UtcNow
        foreach ($item in @($hosts | Where-Object { $_.Stage -eq 'script-done' })) {
            $item.Stage = 'registering'
        }
        [void] (Wait-ProofAvdCondition `
            -TimeoutMinutes (12 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds `
            -Condition {
                $waiting = @($hosts | Where-Object { $_.Stage -eq 'registering' })
                if ($waiting.Count -eq 0) {
                    return $true
                }
                $list = Invoke-ProofAvdRest `
                    -Method get -ResourceId "$poolId/sessionHosts" -ApiVersion $api `
                    -SubscriptionId $SubscriptionId -Attempts 1
                if (-not $list.Success) {
                    return $false
                }
                $found = @(Get-ProofAvdHostStates `
                    -SessionHosts @(Get-ProofValue -InputObject $list.Data -Name 'value' -Default @()) `
                    -Hosts $waiting)
                foreach ($item in $waiting) {
                    $current = @($found | Where-Object { $_.ComputerName -eq $item.ComputerName })[0]
                    if (-not $current.Found) {
                        continue
                    }
                    $item.Status = $current.Status
                    $item.FailedChecks = @($current.FailedChecks)
                    $item.SessionHostId = $current.Id
                    if ($current.Status -eq 'Available' -and $current.FailedChecks.Count -eq 0) {
                        $item.Registered = $true
                        $item.RegisteredSeconds = ([datetime]::UtcNow - $item.ScriptDoneUtc).TotalSeconds
                        $item.Stage = 'registered'
                    }
                }
                return (@($hosts | Where-Object { $_.Stage -eq 'registering' }).Count -eq 0)
            })
        foreach ($item in @($hosts | Where-Object { $_.Stage -eq 'registering' })) {
            $item.Failure = 'registratie: niet Available binnen de tijd'
            $item.Stage = 'failed'
        }
        $state.Phases['registratie'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds

        # 7. The token has done its work: revoke it before anything else happens.
        $revoke = Invoke-ProofAvdRest `
            -Method patch -ResourceId $poolId -ApiVersion $api -SubscriptionId $SubscriptionId `
            -Body @{ properties = @{ registrationInfo = @{ registrationTokenOperation = 'Delete' } } } `
            -RetrySeconds $PollSeconds
        $tokenRevoked = $revoke.Success
        $token = $null
        $state.TokenRevoked = $tokenRevoked

        # 8. A restart: the host must come back Available with a heartbeat after the restart.
        $phaseStart = [datetime]::UtcNow
        $restartUtc = [datetime]::UtcNow
        foreach ($item in @($hosts | Where-Object { $_.Stage -eq 'registered' })) {
            $restart = Invoke-ProofAvdRest `
                -Method post -ResourceId "$($item.VmId)/restart" `
                -ApiVersion $script:ComputeApiVersion -SubscriptionId $SubscriptionId `
                -RetrySeconds $PollSeconds
            if ($restart.Success) {
                $item.Stage = 'restarting'
            }
            else {
                $item.Failure = "herstart: $(Get-ProofFailureReason -Text $restart.FailureText)"
                $item.Stage = 'failed'
            }
        }
        [void] (Wait-ProofAvdCondition `
            -TimeoutMinutes (10 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds `
            -Condition {
                $waiting = @($hosts | Where-Object { $_.Stage -eq 'restarting' })
                if ($waiting.Count -eq 0) {
                    return $true
                }
                $list = Invoke-ProofAvdRest `
                    -Method get -ResourceId "$poolId/sessionHosts" -ApiVersion $api `
                    -SubscriptionId $SubscriptionId -Attempts 1
                if (-not $list.Success) {
                    return $false
                }
                $found = @(Get-ProofAvdHostStates `
                    -SessionHosts @(Get-ProofValue -InputObject $list.Data -Name 'value' -Default @()) `
                    -Hosts $waiting)
                foreach ($item in $waiting) {
                    $current = @($found | Where-Object { $_.ComputerName -eq $item.ComputerName })[0]
                    if ($current.Found) {
                        $item.StatusAfterRestart = $current.Status
                    }
                    if ($current.Found -and
                        $current.Status -eq 'Available' -and
                        $current.FailedChecks.Count -eq 0 -and
                        $null -ne $current.Heartbeat -and
                        $current.Heartbeat -gt $restartUtc) {
                        $item.RestartSeconds = ([datetime]::UtcNow - $restartUtc).TotalSeconds
                        $item.Stage = 'restarted'
                    }
                }
                return (@($hosts | Where-Object { $_.Stage -eq 'restarting' }).Count -eq 0)
            })
        foreach ($item in @($hosts | Where-Object { $_.Stage -eq 'restarting' })) {
            $item.Failure = 'herstart: geen nieuwe hartslag binnen de tijd'
            $item.Stage = 'failed'
        }
        $state.Phases['herstart'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds

        # 9. Drain: no new sessions; read it back.
        $phaseStart = [datetime]::UtcNow
        foreach ($item in @($hosts | Where-Object { $_.Stage -eq 'restarted' })) {
            $patch = Invoke-ProofAvdRest `
                -Method patch -ResourceId $item.SessionHostId -ApiVersion $api -SubscriptionId $SubscriptionId `
                -Body @{ properties = @{ allowNewSession = $false } } -RetrySeconds $PollSeconds
            $readBack = Invoke-ProofAvdRest `
                -Method get -ResourceId $item.SessionHostId -ApiVersion $api -SubscriptionId $SubscriptionId `
                -RetrySeconds $PollSeconds
            $allow = Get-ProofValue -InputObject (
                Get-ProofValue -InputObject $readBack.Data -Name 'properties') -Name 'allowNewSession'
            if ($patch.Success -and $readBack.Success -and $null -ne $allow -and -not [bool] $allow) {
                $item.Drained = $true
                $item.Stage = 'drained'
            }
            else {
                $item.Failure = 'drain: niet bevestigd'
                $item.Stage = 'failed'
            }
        }
        $state.Phases['drain'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds

        $drained = @($hosts | Where-Object { $_.Stage -eq 'drained' }).Count
        $state.Passed = ($drained -eq $HostCount) -and $tokenRevoked
        $state.Verdict = if ($state.Passed) {
            "Alle $HostCount session hosts doorliepen de keten: Entra-join, registratie, herstart, drain."
        }
        else {
            "$drained van de $HostCount session hosts doorliepen de hele keten" +
            $(if (-not $tokenRevoked) { '; het registratietoken is niet bevestigd ingetrokken' } else { '' }) + '.'
        }
    }
    catch {
        $state.Passed = $false
        $state.Verdict = 'De AVD-fase stopte: ' + (Protect-RiseText -Text $_.Exception.Message)
        Write-ProofAvdLog $state.Verdict
    }
    finally {
        # A token that is still in memory goes out of the pool at once, without waiting for the cleanup.
        if ($null -ne $token) {
            $late = Invoke-ProofAvdRest `
                -Method patch -ResourceId $poolId -ApiVersion $api -SubscriptionId $SubscriptionId `
                -Body @{ properties = @{ registrationInfo = @{ registrationTokenOperation = 'Delete' } } } `
                -Attempts 2 -RetrySeconds $PollSeconds
            $state.TokenRevoked = $late.Success
            $token = $null
        }
        $state.Hosts = @($hosts)
        $state.LeftBehindDevices = @(
            $hosts | Where-Object { $_.AadJoined -eq 'YES' } | ForEach-Object { $_.ComputerName }
        )
    }
    return $state
}

Export-ModuleMember -Function @(
    'Assert-ProofAvdRegion',
    'ConvertFrom-ProofAvdFacts',
    'Get-ProofAvdEgressCost',
    'Get-ProofAvdHostStates',
    'Get-ProofAvdProviderLocations',
    'Invoke-ProofAvd',
    'New-ProofAvdNames',
    'New-ProofAvdState',
    'Select-ProofAvdHosts'
)
