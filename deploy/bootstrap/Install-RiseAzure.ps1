[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $SubscriptionId,

    [Parameter(Mandatory)]
    [string] $AllowedSubscriptionsFile,

    [Parameter(Mandatory)]
    [string] $GitHubRepository,

    [Parameter(Mandatory)]
    [string] $OwnerGitHubLogin,

    [Parameter(Mandatory)]
    [ValidateCount(1, 100)]
    [ValidatePattern('^[A-Za-z0-9,]+$')]
    [string[]] $AllowedLocation,

    [string] $FederatedSubject,

    [string] $IdentityExceptionsFile,

    [string] $ImageChainFile,

    [string[]] $GalleryResourceGroup = @(),

    [switch] $UseBuiltInRoles,

    [string] $BudgetEmail,

    [switch] $Execute,

    [string] $ConfirmPlanHash,

    [ValidateRange(1, 240)]
    [int] $ProviderTimeoutMinutes = 30,

    [string] $PlanFile,

    [switch] $ShowErrorDetails
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot '..\lib\RiseCommon.psm1') -Force
if ($ShowErrorDetails) {
    Set-RiseErrorDetails -Enabled $true
}

$script:SubscriptionScope = "/subscriptions/$SubscriptionId"
$script:ArmSubscriptionUri =
    "https://management.azure.com$script:SubscriptionScope"
$script:EnvironmentName = 'azure-proof'
$script:IdentityResourceGroup = 'rg-rise-identity-we'
$script:ImageBuilderResourceGroup = 'rg-rise-aib-we'
$script:ProofIdentityName = 'id-rise-proof'
$script:ImageBuilderIdentityName = 'id-rise-aib'
$script:FederatedCredentialName = 'fic-rise-azure-proof'
$script:ProofRoleName = 'RISE Proof Contributor'
$script:ImageBuilderRoleName = 'RISE Image Builder'
$script:ImageBuilderNetworkRoleName = 'RISE Image Builder Network'
# A subscription that a managing tenant reaches through Azure Lighthouse takes
# no custom role from that tenant: Azure answers RoleDefinitionLimitExceeded.
# With -UseBuiltInRoles the installation makes no role definition and plans the
# built-in role Contributor for the proof identity. A role assignment for an
# identity of the tenant of the subscription gets the property
# delegatedManagedIdentityResourceId in that route; see
# Invoke-RiseDelegatedAssignment for what can and cannot be read back.
if ($UseBuiltInRoles) {
    $script:ProofRoleName = 'Contributor'
}
$script:PolicyDefinitionName =
    'rise-deny-vm-outside-allowed-regions'
$script:PolicyAssignmentName = 'rise-allowed-locations'
# The operator names the regions. They are a safety net for tagged RISE VMs and
# no choice of RISE itself: the regions of a plan follow from the subnets that
# a person designates. Spelling and order do not matter. A comma-separated
# value counts as a list: pwsh -File passes -AllowedLocation a,b as one string.
$script:AllowedLocations = @(
    $AllowedLocation |
        ForEach-Object { $_ -split ',' } |
        Where-Object { $_ } |
        ForEach-Object { $_.ToLowerInvariant() } |
        Sort-Object -Unique
)
$script:OwnershipTags = @{
    'rise-owner' = 'rise'
    workload = 'rise'
}
$script:GitHubBinding = [pscustomobject]@{
    Success = $true
    Reason = ''
}
$script:BootstrapTarget = $null
$script:ImageChain = $null
$script:LighthouseRoute = ''
$script:DeferredSteps = [System.Collections.Generic.List[string]]::new()
$script:ConfirmedDelegated = [System.Collections.Generic.List[string]]::new()
$script:UnconfirmedDelegated = @{}
$script:ProviderDeadline = $null
$script:HandledProviders = [System.Collections.Generic.HashSet[string]]::new(
    [StringComparer]::OrdinalIgnoreCase)
$script:RequiredSecrets = @(
    'AZURE_CLIENT_ID',
    'AZURE_TENANT_ID',
    'AZURE_SUBSCRIPTION_ID'
)
$script:ProofExtraNotActions = @(
    'Microsoft.ManagedIdentity/userAssignedIdentities/write',
    'Microsoft.ManagedIdentity/userAssignedIdentities/delete',
    'Microsoft.ManagedIdentity/userAssignedIdentities/assign/action',
    'Microsoft.ManagedIdentity/userAssignedIdentities/*/assign/action',
    'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials/write',
    'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials/delete'
)
$script:ImageBuilderActions = @(
    'Microsoft.Compute/galleries/read',
    'Microsoft.Compute/galleries/images/read',
    'Microsoft.Compute/galleries/images/versions/read',
    'Microsoft.Compute/galleries/images/versions/write',
    'Microsoft.Compute/images/write',
    'Microsoft.Compute/images/read',
    'Microsoft.Compute/images/delete'
)
$script:ImageBuilderNetworkActions = @(
    'Microsoft.Network/virtualNetworks/read',
    'Microsoft.Network/virtualNetworks/subnets/read',
    'Microsoft.Network/virtualNetworks/subnets/join/action'
)
$script:RequiredProviders = @(
    'Microsoft.Storage',
    'Microsoft.Compute',
    'Microsoft.Network',
    'Microsoft.DesktopVirtualization',
    'Microsoft.VirtualMachineImages',
    'Microsoft.ContainerInstance',
    'Microsoft.KeyVault',
    'Microsoft.ManagedIdentity'
)
$script:ProofGroupWrite =
    'Microsoft.Resources/subscriptions/resourceGroups/write'
$script:PolicyDefinitionPath = Join-Path $PSScriptRoot `
    'policy\rise-deny-vm-outside-allowed-regions.json'

function ConvertTo-RiseArrayValue {
    param(
        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Value) {
        return @()
    }
    if ($Value -is [System.Collections.IEnumerable] -and
        $Value -isnot [string] -and
        $Value -isnot [System.Collections.IDictionary]) {
        return @($Value)
    }
    return @($Value)
}

function Get-RiseBootstrapAz {
    param(
        [Parameter(Mandatory)]
        [string[]] $Arguments,

        [switch] $AllowFailure
    )

    return Invoke-RiseAzJson `
        -Arguments $Arguments `
        -SubscriptionId $SubscriptionId `
        -AllowFailure:$AllowFailure
}

function Get-RiseBootstrapGh {
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    return Invoke-RiseGhJson `
        -Arguments @('api', $Path) `
        -AllowFailure
}

function Get-RiseSecretState {
    param(
        [Parameter(Mandatory)]
        [object] $Result
    )

    # Listed is true only for a real answer that holds a secrets list, empty
    # or not. A bare object or a failed call is no inventory.
    $listed = $Result.Success -and
        $null -ne $Result.Data -and
        $null -ne $Result.Data.PSObject.Properties['secrets']
    $names = @()
    if ($listed) {
        $names = @(
            ConvertTo-RiseArrayValue -Value (
                Get-RiseObjectValue `
                    -InputObject $Result.Data `
                    -Name 'secrets'
            ) |
                ForEach-Object {
                    Get-RiseObjectValue `
                        -InputObject $_ `
                        -Name 'name' `
                        -Default ''
                } |
                Where-Object { $_ }
        )
    }
    return [pscustomobject]@{
        Listed = [bool] $listed
        Names = @($names)
    }
}

function Get-RiseBootstrapPaginatedGh {
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $result = Invoke-RiseGhJson `
        -Arguments @(
            'api',
            "${Path}?per_page=100",
            '--paginate',
            '--slurp'
        ) `
        -AllowFailure
    if (-not $result.Success) {
        return $result
    }
    $pages = @(ConvertTo-RiseArrayValue -Value $result.Data)
    $items = [System.Collections.Generic.List[object]]::new()
    foreach ($page in $pages) {
        $hasBranchPolicies = $null -ne
            $page.PSObject.Properties['branch_policies']
        $direct = @(
            ConvertTo-RiseArrayValue -Value (
                Get-RiseObjectValue `
                    -InputObject $page `
                    -Name 'branch_policies' `
                    -Default $null
            ) |
                Where-Object { $null -ne $_ }
        )
        if ($hasBranchPolicies) {
            foreach ($item in $direct) {
                $items.Add($item)
            }
            continue
        }
        foreach ($item in @(ConvertTo-RiseArrayValue -Value $page)) {
            if ($item -is [System.Collections.IDictionary] -or
                $item -is [pscustomobject]) {
                $items.Add($item)
            }
        }
    }
    return [pscustomobject]@{
        Success = $true
        ExitCode = 0
        Data = @($items)
    }
}

function Get-RiseTagValue {
    param(
        [AllowNull()]
        [object] $Tags,

        [Parameter(Mandatory)]
        [string] $Name
    )

    if ($null -eq $Tags) {
        return $null
    }
    if ($Tags -is [System.Collections.IDictionary]) {
        foreach ($key in $Tags.Keys) {
            if ([string] $key -ieq $Name) {
                return [string] $Tags[$key]
            }
        }
        return $null
    }
    foreach ($property in $Tags.PSObject.Properties) {
        if ($property.Name -ieq $Name) {
            return [string] $property.Value
        }
    }
    return $null
}

function Test-RiseOwnershipTags {
    param(
        [AllowNull()]
        [object] $Tags
    )

    return (
        (Get-RiseTagValue -Tags $Tags -Name 'rise-owner') -ieq 'rise'
    ) -and (
        (Get-RiseTagValue -Tags $Tags -Name 'workload') -ieq 'rise'
    )
}

function Test-RiseStringSetEqual {
    param(
        [AllowNull()]
        [object] $Actual,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]] $Expected
    )

    $actualValues = @(
        ConvertTo-RiseArrayValue -Value $Actual |
            ForEach-Object { [string] $_ } |
            Sort-Object -Unique
    )
    $expectedValues = @($Expected | Sort-Object -Unique)
    if ($actualValues.Count -ne $expectedValues.Count) {
        return $false
    }
    for ($index = 0; $index -lt $expectedValues.Count; $index++) {
        if (-not $actualValues[$index].Equals(
                $expectedValues[$index],
                [StringComparison]::OrdinalIgnoreCase)) {
            return $false
        }
    }
    return $true
}

function Get-RiseRolePermissionView {
    param(
        [AllowNull()]
        [object] $Permissions
    )

    $sets = @{
        Actions = [System.Collections.Generic.HashSet[string]]::new(
            [StringComparer]::OrdinalIgnoreCase)
        NotActions = [System.Collections.Generic.HashSet[string]]::new(
            [StringComparer]::OrdinalIgnoreCase)
        DataActions = [System.Collections.Generic.HashSet[string]]::new(
            [StringComparer]::OrdinalIgnoreCase)
        NotDataActions = [System.Collections.Generic.HashSet[string]]::new(
            [StringComparer]::OrdinalIgnoreCase)
    }
    foreach ($permission in @(
        ConvertTo-RiseArrayValue -Value $Permissions
    )) {
        foreach ($kind in @(
            'actions',
            'notActions',
            'dataActions',
            'notDataActions'
        )) {
            $setName = switch ($kind) {
                'actions' { 'Actions' }
                'notActions' { 'NotActions' }
                'dataActions' { 'DataActions' }
                'notDataActions' { 'NotDataActions' }
            }
            foreach ($value in @(
                ConvertTo-RiseArrayValue -Value (
                    Get-RiseObjectValue `
                        -InputObject $permission `
                        -Name $kind
                )
            )) {
                [void] $sets[$setName].Add([string] $value)
            }
        }
    }
    return [ordered]@{
        Actions = @($sets.Actions | Sort-Object)
        NotActions = @($sets.NotActions | Sort-Object)
        DataActions = @($sets.DataActions | Sort-Object)
        NotDataActions = @($sets.NotDataActions | Sort-Object)
    }
}

function New-RiseCustomRoleDefinition {
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [string] $Description,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]] $Actions,

        [string[]] $NotActions = @(),

        [string[]] $DataActions = @(),

        [string[]] $NotDataActions = @()
    )

    return [ordered]@{
        Name = $Name
        IsCustom = $true
        Description = $Description
        Actions = @($Actions | Sort-Object -Unique)
        NotActions = @($NotActions | Sort-Object -Unique)
        DataActions = @($DataActions | Sort-Object -Unique)
        NotDataActions = @($NotDataActions | Sort-Object -Unique)
        AssignableScopes = @($script:SubscriptionScope)
    }
}

function Test-RiseRoleDefinition {
    param(
        [AllowNull()]
        [object] $Role,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Expected
    )

    if ($null -eq $Role) {
        return $false
    }
    $view = Get-RiseRolePermissionView -Permissions (
        Get-RiseObjectValue -InputObject $Role -Name 'permissions'
    )
    $description = [string] (
        Get-RiseObjectValue `
            -InputObject $Role `
            -Name 'description' `
            -Default '')
    return (
        Test-RiseStringSetEqual `
            -Actual $view.Actions `
            -Expected $Expected.Actions
    ) -and (
        Test-RiseStringSetEqual `
            -Actual $view.NotActions `
            -Expected $Expected.NotActions
    ) -and (
        Test-RiseStringSetEqual `
            -Actual $view.DataActions `
            -Expected $Expected.DataActions
    ) -and (
        Test-RiseStringSetEqual `
            -Actual $view.NotDataActions `
            -Expected $Expected.NotDataActions
    ) -and (
        Test-RiseStringSetEqual `
            -Actual (
                Get-RiseObjectValue `
                    -InputObject $Role `
                    -Name 'assignableScopes'
            ) `
            -Expected $Expected.AssignableScopes
    ) -and $description.StartsWith(
        'RISE-OWNED',
        [StringComparison]::OrdinalIgnoreCase)
}

function Resolve-RiseFederatedSubject {
    param(
        [AllowNull()]
        [object] $OidcConfiguration,

        [AllowNull()]
        [object] $Repository,

        [AllowNull()]
        [string] $Override
    )

    $repositoryName = [string] (
        Get-RiseObjectValue `
            -InputObject $Repository `
            -Name 'full_name' `
            -Default ''
    )
    $ownerName = [string] (
        Get-RiseObjectValue `
            -InputObject (
                Get-RiseObjectValue `
                    -InputObject $Repository `
                    -Name 'owner'
            ) `
            -Name 'login' `
            -Default ''
    )
    $parts = $GitHubRepository -split '/', 2
    if ($repositoryName -and -not $repositoryName.Equals(
            $GitHubRepository,
            [StringComparison]::OrdinalIgnoreCase)) {
        return [pscustomobject]@{
            Subject = $null
            Certain = $false
            Source = 'repositorygegevens botsen met parameter'
        }
    }
    if ($ownerName -and -not $ownerName.Equals(
            $parts[0],
            [StringComparison]::OrdinalIgnoreCase)) {
        return [pscustomobject]@{
            Subject = $null
            Certain = $false
            Source = 'eigenaarsgegevens botsen met repository'
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($Override)) {
        $numericPattern = (
            '^repo:(?<owner>[^@]+)@(?<ownerId>\d+)/' +
            '(?<repo>[^@]+)@(?<repoId>\d+):environment:(?<environment>.+)$'
        )
        $numericOverride = $Override -cmatch $numericPattern
        # ${...} and -f: PowerShell reads $name:text in a string as a variable
        # in the drive "name", which is empty, not as $name followed by ":".
        $legacyOverride = $Override -ceq (
            'repo:{0}:environment:{1}' -f @(
                $GitHubRepository,
                $script:EnvironmentName
            )
        )
        $immutableProperty = if ($null -ne $OidcConfiguration) {
            $OidcConfiguration.PSObject.Properties['use_immutable_subject']
        }
        if ($legacyOverride -and
            $null -ne $immutableProperty -and
            [bool] $immutableProperty.Value) {
            # With immutable subjects GitHub puts the numeric IDs in the token,
            # so a subject with names alone never matches it.
            return [pscustomobject]@{
                Subject = $null
                Certain = $false
                Source = '-FederatedSubject met alleen namen past niet bij een repository die de onveranderlijke vorm met numerieke ID''s gebruikt'
            }
        }
        $validOverride = $legacyOverride -or (
            $numericOverride -and
            $Matches.owner -eq $parts[0] -and
            $Matches.repo -eq $parts[1] -and
            $Matches.environment -eq $script:EnvironmentName
        )
        $readOwnerId = Get-RiseObjectValue `
            -InputObject (
                Get-RiseObjectValue `
                    -InputObject $Repository `
                    -Name 'owner'
            ) `
            -Name 'id' `
            -Default $null
        $readRepositoryId = Get-RiseObjectValue `
            -InputObject $Repository `
            -Name 'id' `
            -Default $null
        if ($validOverride -and $numericOverride -and
            $null -ne $readOwnerId -and
            $null -ne $readRepositoryId -and
            (
                [string] $Matches.ownerId -ne [string] $readOwnerId -or
                [string] $Matches.repoId -ne [string] $readRepositoryId
            )) {
            return [pscustomobject]@{
                Subject = $null
                Certain = $false
                Source = '-FederatedSubject bevat andere numerieke repository-ID''s dan de repositorylezing'
            }
        }
        if (-not $validOverride) {
            return [pscustomobject]@{
                Subject = $null
                Certain = $false
                Source = '-FederatedSubject verschilt van repository en environment'
            }
        }
        return [pscustomobject]@{
            Subject = $Override
            Certain = $true
            Source = 'expliciet -FederatedSubject'
        }
    }
    $useDefaultProperty = if ($null -ne $OidcConfiguration) {
        $OidcConfiguration.PSObject.Properties['use_default']
    }
    $immutableProperty = if ($null -ne $OidcConfiguration) {
        $OidcConfiguration.PSObject.Properties['use_immutable_subject']
    }
    if ($null -eq $useDefaultProperty -or
        $null -eq $immutableProperty -or
        -not [bool] $useDefaultProperty.Value) {
        return [pscustomobject]@{
            Subject = $null
            Certain = $false
            Source = 'OIDC-configuratie ontbreekt of is aangepast'
        }
    }
    $repositoryPart = $parts[1]
    $ownerId = Get-RiseObjectValue `
        -InputObject (
            Get-RiseObjectValue `
                -InputObject $Repository `
                -Name 'owner'
        ) `
        -Name 'id' `
        -Default $null
    $repositoryId = Get-RiseObjectValue `
        -InputObject $Repository `
        -Name 'id' `
        -Default $null
    if ([string]::IsNullOrWhiteSpace($repositoryName) -or
        [string]::IsNullOrWhiteSpace($ownerName) -or
        $null -eq $ownerId -or
        $null -eq $repositoryId) {
        return [pscustomobject]@{
            Subject = $null
            Certain = $false
            Source = 'repositorylezing mist de numerieke identiteit'
        }
    }
    $immutable = [bool] $immutableProperty.Value
    $derived = $null
    if ($immutable) {
        $derived = (
            'repo:{0}@{1}/{2}@{3}:environment:{4}' -f @(
                $parts[0],
                $ownerId,
                $repositoryPart,
                $repositoryId,
                $script:EnvironmentName
            )
        )
    }
    else {
        $derived = (
            'repo:{0}/{1}:environment:{2}' -f @(
                $parts[0],
                $repositoryPart,
                $script:EnvironmentName
            )
        )
    }
    if ([string]::IsNullOrWhiteSpace($derived)) {
        return [pscustomobject]@{
            Subject = $null
            Certain = $false
            Source = 'immutable subject zonder repository-identiteit'
        }
    }
    return [pscustomobject]@{
        Subject = $derived
        Certain = $true
        Source = 'GitHub OIDC-documentatie'
    }
}

function Test-RiseGitHubEnvironment {
    param(
        [AllowNull()]
        [object] $Environment,

        [Parameter(Mandatory)]
        [long] $OwnerId
    )

    if ($null -eq $Environment) {
        return $false
    }
    $branchPolicy = Get-RiseObjectValue `
        -InputObject $Environment `
        -Name 'deployment_branch_policy'
    $reviewers = @(
        ConvertTo-RiseArrayValue -Value (
            Get-RiseObjectValue `
                -InputObject $Environment `
                -Name 'protection_rules'
        ) |
            Where-Object {
                [string] (
                    Get-RiseObjectValue `
                        -InputObject $_ `
                        -Name 'type' `
                        -Default ''
                ) -ieq 'required_reviewers'
            } |
            ForEach-Object {
                ConvertTo-RiseArrayValue -Value (
                    Get-RiseObjectValue `
                        -InputObject $_ `
                        -Name 'reviewers'
                )
            }
    )
    $reviewerIds = [System.Collections.Generic.List[string]]::new()
    foreach ($reviewer in $reviewers) {
        $id = Get-RiseObjectValue -InputObject $reviewer -Name 'id'
        if ($null -eq $id) {
            $id = Get-RiseObjectValue `
                -InputObject (
                    Get-RiseObjectValue `
                        -InputObject $reviewer `
                        -Name 'reviewer'
                ) `
                -Name 'id'
        }
        $type = [string] (
            Get-RiseObjectValue `
                -InputObject $reviewer `
                -Name 'type' `
                -Default '')
        if ($type -ieq 'User' -and [long] $id -eq $OwnerId) {
            $reviewerIds.Add([string] $id)
        }
        else {
            $reviewerIds.Add(
                ('other:{0}:{1}' -f $type, $id))
        }
    }
    $bypassProperty = $Environment.PSObject.Properties[
        'can_admins_bypass']
    $bypassAllowed = $null -eq $bypassProperty -or
        -not [bool] $bypassProperty.Value
    return [bool] (
        Get-RiseObjectValue `
            -InputObject $branchPolicy `
            -Name 'custom_branch_policies' `
            -Default $false
    ) -and -not [bool] (
        Get-RiseObjectValue `
            -InputObject $branchPolicy `
            -Name 'protected_branches' `
            -Default $true
    ) -and $reviewers.Count -eq 1 -and
        $reviewerIds.Count -eq 1 -and
        $reviewerIds[0] -eq [string] $OwnerId -and
        $bypassAllowed
}

function Test-RiseBranchPolicies {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Policies
    )

    if ($Policies.Count -ne 1) {
        return $false
    }
    $policy = $Policies[0]
    $name = [string] (
        Get-RiseObjectValue `
            -InputObject $policy `
            -Name 'name' `
            -Default '')
    $type = [string] (
        Get-RiseObjectValue `
            -InputObject $policy `
            -Name 'type' `
            -Default '')
    return $name -ceq 'main' -and $type -ieq 'branch'
}

function Get-RiseBootstrapContext {
    param(
        [Parameter(Mandatory)]
        [object] $Target
    )

    return [ordered]@{
        operation = 'bootstrap'
        target = [ordered]@{
            subscriptionId = $Target.SubscriptionId
            subscriptionDisplayName = $Target.DisplayName
            directoryTenantId = $Target.DirectoryTenantId
        }
        switches = [ordered]@{
            gitHubRepository = $GitHubRepository
            ownerGitHubLogin = $OwnerGitHubLogin
            identityExceptionsFileHash = if (
                [string]::IsNullOrWhiteSpace($IdentityExceptionsFile)
            ) {
                ''
            }
            else {
                Get-RiseSha256 -Text (
                    Get-Content -LiteralPath $IdentityExceptionsFile -Raw
                )
            }
            galleryResourceGroups = @(
                $GalleryResourceGroup | Sort-Object -Unique
            )
            allowedLocations = @($script:AllowedLocations)
            useBuiltInRoles = [bool] $UseBuiltInRoles
            imageChainHash = if ($null -eq $script:ImageChain) {
                ''
            }
            else {
                [string] $script:ImageChain.Hash
            }
            budgetRequested = -not [string]::IsNullOrWhiteSpace($BudgetEmail)
            budgetEmailFingerprint = if (
                [string]::IsNullOrWhiteSpace($BudgetEmail)
            ) {
                ''
            }
            else {
                Get-RiseFingerprint -Value $BudgetEmail
            }
            providerTimeoutMinutes = $ProviderTimeoutMinutes
        }
    }
}

function Get-RiseImageChain {
    if ([string]::IsNullOrWhiteSpace($ImageChainFile)) {
        return $null
    }
    $text = Get-Content -LiteralPath $ImageChainFile -Raw
    $data = $null
    try {
        $data = $text | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw '-ImageChainFile bevat geen geldige JSON.'
    }
    $allowedKeys = @(
        'galleryGroups',
        'buildNetworkGroup',
        'lockBuildNetworkGroup'
    )
    foreach ($property in @($data.PSObject.Properties.Name)) {
        if ($property -notin $allowedKeys) {
            throw "-ImageChainFile bevat een onbekend veld: $property."
        }
    }
    $names = [System.Collections.Generic.HashSet[string]]::new(
        [StringComparer]::OrdinalIgnoreCase)
    $groups = [System.Collections.Generic.List[object]]::new()
    $entries = [System.Collections.Generic.List[object]]::new()
    $galleryEntries = @(
        Get-RiseObjectValue `
            -InputObject $data `
            -Name 'galleryGroups' `
            -Default @()
    )
    if ($galleryEntries.Count -lt 1 -or $galleryEntries.Count -gt 4) {
        throw '-ImageChainFile moet 1 tot 4 galleryGroups noemen.'
    }
    foreach ($entry in $galleryEntries) {
        $entries.Add([pscustomobject]@{
            Entry = $entry
            Purpose = 'gallery'
        })
    }
    $networkEntry = Get-RiseObjectValue `
        -InputObject $data `
        -Name 'buildNetworkGroup' `
        -Default $null
    if ($null -eq $networkEntry) {
        throw '-ImageChainFile moet een buildNetworkGroup noemen.'
    }
    $entries.Add([pscustomobject]@{
        Entry = $networkEntry
        Purpose = 'image-network'
    })
    $lockNetwork = Get-RiseObjectValue `
        -InputObject $data `
        -Name 'lockBuildNetworkGroup' `
        -Default $false
    if ($lockNetwork -isnot [bool]) {
        throw '-ImageChainFile: lockBuildNetworkGroup moet true of false zijn.'
    }
    foreach ($item in $entries) {
        $entry = $item.Entry
        foreach ($property in @($entry.PSObject.Properties.Name)) {
            if ($property -notin @('name', 'location')) {
                throw "-ImageChainFile bevat een onbekend veld in een groep: $property."
            }
        }
        $name = [string] (
            Get-RiseObjectValue -InputObject $entry -Name 'name' -Default '')
        $location = ([string] (
            Get-RiseObjectValue -InputObject $entry -Name 'location' -Default ''
        )).ToLowerInvariant()
        if ($name -notmatch '^rg-rise-[a-z0-9][a-z0-9-]{0,60}[a-z0-9]$') {
            throw "-ImageChainFile: de naam '$name' hoort met rg-rise- te beginnen en uit kleine letters, cijfers en streepjes te bestaan."
        }
        if ($name -ieq $script:IdentityResourceGroup -or
            $name -ieq $script:ImageBuilderResourceGroup) {
            throw "-ImageChainFile: de naam '$name' is al van de installatie."
        }
        if (-not $names.Add($name)) {
            throw "-ImageChainFile noemt de groep '$name' twee keer."
        }
        if ($location -notin $script:AllowedLocations) {
            throw "-ImageChainFile: de regio van '$name' staat niet in -AllowedLocation."
        }
        $isGallery = $item.Purpose -eq 'gallery'
        $groups.Add([pscustomobject]@{
            Name = $name
            Location = $location
            Purpose = $item.Purpose
            Scope = "$script:SubscriptionScope/resourceGroups/$name"
            LockName = 'lock-' + $name.Substring(3)
            LockRequired = $isGallery -or [bool] $lockNetwork
            LockNotes = $(if ($isGallery) {
                'RISE-OWNED image gallery protection'
            }
            else {
                'RISE-OWNED image build network protection'
            })
        })
    }
    return [pscustomobject]@{
        Groups = @($groups)
        Hash = Get-RiseSha256 -Text $text
    }
}

function Get-RiseIdentityExceptions {
        if ([string]::IsNullOrWhiteSpace($IdentityExceptionsFile)) {
            return @()
        }
        $items = @(
            Get-Content -LiteralPath $IdentityExceptionsFile -Raw |
                ConvertFrom-Json
        )
        $set = [System.Collections.Generic.HashSet[string]]::new(
            [StringComparer]::OrdinalIgnoreCase)
        foreach ($item in $items) {
            $identityResourceId = [string] (
                Get-RiseObjectValue `
                    -InputObject $item `
                    -Name 'identityResourceId' `
                    -Default ''
            )
            $assignmentHash = [string] (
                Get-RiseObjectValue `
                    -InputObject $item `
                    -Name 'assignmentHash' `
                    -Default ''
            )
            if (-not $identityResourceId.StartsWith(
                    "$script:SubscriptionScope/",
                    [StringComparison]::OrdinalIgnoreCase) -or
                $assignmentHash -notmatch '^[0-9a-fA-F]{64}$') {
                throw 'Elke uitzondering moet een identityResourceId in dit subscription en een SHA-256 assignmentHash bevatten.'
            }
            if (-not $set.Add(
                "$identityResourceId|$assignmentHash")) {
                throw 'Het uitzonderingenbestand bevat een dubbele regel.'
            }
        }
        return @($set | Sort-Object)
}

# De identiteit van het imageonderhoud is bekend als elke roltoewijzing van haar
# een van de RISE-onderhoudsrollen is, op de scope die de setup gebruikt, zonder
# voorwaarde. Minder mag, iets anders niet.
function Test-RiseMaintenanceIdentity {
    param(
        [AllowNull()]
        [object] $Maintenance,

        [Parameter(Mandatory)]
        [string] $IdentityScope,

        [AllowEmptyCollection()]
        [object[]] $Assignments = @()
    )

    if ($null -eq $Maintenance -or $IdentityScope -ne $Maintenance.IdentityId) {
        return $false
    }
    foreach ($assignment in $Assignments) {
        $definition = ([string] (Get-RiseObjectValue `
            -InputObject $assignment -Name 'roleDefinitionId' -Default '')).Split('/')[-1]
        $scope = [string] (Get-RiseObjectValue `
            -InputObject $assignment -Name 'scope' -Default '')
        $condition = [string] (Get-RiseObjectValue `
            -InputObject $assignment -Name 'condition' -Default '')
        $role = @($Maintenance.Roles | Where-Object {
            $_.Definition -eq $definition -and $scope -in $_.Scopes
        })
        if ($role.Count -ne 1 -or $condition) {
            return $false
        }
    }
    return $true
}

function Get-RiseBootstrapMissingPermission {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]] $Actions,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Permissions
    )

    return @(
        foreach ($action in @($Actions | Sort-Object -Unique)) {
            if (-not (
                Test-RiseActionAllowed `
                    -RequiredAction $action `
                    -Permissions $Permissions
            )) {
                $action
            }
        }
    )
}

function Add-RiseBootstrapItem {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]] $PlanItems,

        [Parameter(Mandatory)]
        [string] $Type,

        [Parameter(Mandatory)]
        [string] $Identifier,

        [Parameter(Mandatory)]
        [string] $Action,

        [Parameter(Mandatory)]
        [string] $Reason,

        [AllowNull()]
        [object] $Payload = $null,

        [string] $Fingerprint = '',

        [string[]] $RequiredActions = @(),

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Permissions,

        [switch] $DeferWhenDelegated
    )

    $effectiveAction = $Action
    $effectiveReason = $Reason
    if ($Type -in @(
            'GitHubEnvironment',
            'GitHubBranchPolicy',
            'GitHubSecret'
        ) -and
        $Action -in @('create', 'set') -and
        -not $script:GitHubBinding.Success) {
        $effectiveAction = 'block'
        $effectiveReason = $script:GitHubBinding.Reason
    }
    $missing = @(
        Get-RiseBootstrapMissingPermission `
            -Actions $RequiredActions `
            -Permissions $Permissions
    )
    if ($Action -in @('create', 'register', 'set') -and
        $missing.Count -gt 0) {
        if ($DeferWhenDelegated -and
            $script:LighthouseRoute -eq 'Delegated') {
            # Through Azure Lighthouse a lock is often refused. The step stays
            # in the plan as "maken" and the execution leaves it to a person in
            # the tenant of the subscription.
            $effectiveReason =
                "$Reason; uitgesteld: deze rechten konden niet worden bevestigd: $($missing -join ', '). Vanuit de beherende tenant (Azure Lighthouse) lukt dit vaak niet. Een beheerder in de eigen tenant van het subscription maakt deze stap met de hand."
        }
        else {
            $effectiveAction = 'block'
            $effectiveReason =
                "niet uitvoerbaar: deze rechten konden niet worden bevestigd: $($missing -join ', '). Deze stap wordt niet uitgevoerd. Controleer de rechten en maak een nieuw plan."
        }
    }
    if ($null -ne $Payload) {
        if ($Payload -is [System.Collections.IDictionary]) {
            $Payload['RequiredActions'] = @($RequiredActions)
        }
        else {
            $Payload | Add-Member `
                -NotePropertyName RequiredActions `
                -NotePropertyValue @($RequiredActions) `
                -Force
        }
    }
    $PlanItems.Add((
        New-RisePlanItem `
            -Type $Type `
            -Identifier $Identifier `
            -Action $effectiveAction `
            -Reason $effectiveReason `
            -Payload $Payload `
            -Fingerprint $Fingerprint
    ))
}

function Get-RiseDesiredPolicyDefinition {
    return Get-Content -LiteralPath $script:PolicyDefinitionPath -Raw |
        ConvertFrom-Json
}

function Test-RisePolicyDefinition {
    param(
        [AllowNull()]
        [object] $Actual,

        [Parameter(Mandatory)]
        [object] $Expected
    )

    if ($null -eq $Actual) {
        return $false
    }
    $actualProperties = Get-RiseObjectValue `
        -InputObject $Actual `
        -Name 'properties' `
        -Default $Actual
    $actualComparable = [ordered]@{
        displayName = [string] (
            Get-RiseObjectValue `
                -InputObject $Actual `
                -Name 'displayName' `
                -Default (
                    Get-RiseObjectValue `
                        -InputObject $actualProperties `
                        -Name 'displayName' `
                        -Default ''
                ))
        description = [string] (
            Get-RiseObjectValue `
                -InputObject $Actual `
                -Name 'description' `
                -Default (
                    Get-RiseObjectValue `
                        -InputObject $actualProperties `
                        -Name 'description' `
                        -Default ''
                ))
        mode = [string] (
            Get-RiseObjectValue `
                -InputObject $Actual `
                -Name 'mode' `
                -Default (
                    Get-RiseObjectValue `
                        -InputObject $actualProperties `
                        -Name 'mode' `
                        -Default ''
                ))
        parameters = Get-RiseObjectValue `
            -InputObject $Actual `
            -Name 'parameters' `
            -Default (
                Get-RiseObjectValue `
                    -InputObject $actualProperties `
                    -Name 'parameters'
            )
        policyRule = Get-RiseObjectValue `
            -InputObject $Actual `
            -Name 'policyRule' `
            -Default (
                Get-RiseObjectValue `
                    -InputObject $actualProperties `
                    -Name 'policyRule'
            )
    }
    $expectedComparable = [ordered]@{
        displayName = $Expected.displayName
        description = $Expected.description
        mode = $Expected.mode
        parameters = $Expected.parameters
        policyRule = $Expected.policyRule
    }
    return (
        ConvertTo-RiseCanonicalJson -Value $actualComparable
    ) -ceq (
        ConvertTo-RiseCanonicalJson -Value $expectedComparable
    )
}

function Test-RiseRoleAssignment {
    param(
        [AllowNull()]
        [object] $Assignment,

        [Parameter(Mandatory)]
        [string] $Role,

        [Parameter(Mandatory)]
        [string] $PrincipalId,

        [Parameter(Mandatory)]
        [string] $Scope,

        [bool] $OwnerCreated = $false,

        [AllowNull()]
        [string] $ExpectedDelegated = $null
    )

    if ($null -eq $Assignment) {
        return $false
    }
    $description = [string] (
        Get-RiseObjectValue `
            -InputObject $Assignment `
            -Name 'description' `
            -Default '')
    $delegated = [string] (
        Get-RiseObjectValue `
            -InputObject $Assignment `
            -Name 'delegatedManagedIdentityResourceId' `
            -Default '')
    $condition = [string] (
        Get-RiseObjectValue `
            -InputObject $Assignment `
            -Name 'condition' `
            -Default '')
    # In a Lighthouse subscription a person in the tenant of the subscription
    # may have made the assignment by hand. It then has no RISE-OWNED
    # description, and the exact role, principal and scope are what count. A
    # condition never matches: the assignment has to be the plain grant. The
    # delegated marker may only name the identity of the principal itself.
    $descriptionMatches = $OwnerCreated -or $description.StartsWith(
        'RISE-OWNED',
        [StringComparison]::OrdinalIgnoreCase)
    $delegatedMatches = [string]::IsNullOrWhiteSpace($delegated) -or (
        $OwnerCreated -and
        -not [string]::IsNullOrWhiteSpace($ExpectedDelegated) -and
        $delegated.Equals(
            $ExpectedDelegated,
            [StringComparison]::OrdinalIgnoreCase))
    $plainGrant = $delegatedMatches -and
        [string]::IsNullOrWhiteSpace($condition)
    return (
        Get-RiseObjectValue `
            -InputObject $Assignment `
            -Name 'roleDefinitionName' `
            -Default ''
    ) -ieq $Role -and (
        Get-RiseObjectValue `
            -InputObject $Assignment `
            -Name 'principalId' `
            -Default ''
    ) -ieq $PrincipalId -and (
        Get-RiseObjectValue `
            -InputObject $Assignment `
            -Name 'principalType' `
            -Default ''
    ) -ieq 'ServicePrincipal' -and (
        Get-RiseObjectValue `
            -InputObject $Assignment `
            -Name 'scope' `
            -Default ''
    ) -ieq $Scope -and $descriptionMatches -and $plainGrant
}

function Get-RiseLockState {
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $Name
    )

    $result = Get-RiseBootstrapAz -Arguments @(
        'lock', 'list',
        '--resource-group', $ResourceGroup,
        '--output', 'json'
    ) -AllowFailure
    $scope = "$script:SubscriptionScope/resourceGroups/$ResourceGroup"
    $list = Test-RiseJsonList `
        -JsonKind $result.JsonKind `
        -Data $result.Data `
        -ScopePrefix $scope
    if (-not $result.Success -or -not $list.Success) {
        return [pscustomobject]@{
            Success = $false
            Items = @()
        }
    }
    $nameMatches = @(
        $list.Items | Where-Object {
            [string] (
                Get-RiseObjectValue `
                    -InputObject $_ `
                    -Name 'name' `
                    -Default ''
            ) -ieq $Name
        }
    )
    $exactMatches = @(
        $nameMatches | Where-Object {
            [string] (
                Get-RiseObjectValue `
                    -InputObject $_ `
                    -Name 'id' `
                    -Default ''
            ) -like (
                "$scope/providers/Microsoft.Authorization/locks/*"
            )
        }
    )
    if ($nameMatches.Count -ne $exactMatches.Count) {
        return [pscustomobject]@{
            Success = $false
            Items = @()
        }
    }
    return [pscustomobject]@{
        Success = $true
        Items = @($exactMatches)
    }
}

function Test-RiseLock {
    param(
        [AllowNull()]
        [object] $Lock,

        [Parameter(Mandatory)]
        [ValidateSet('ReadOnly', 'CanNotDelete')]
        [string] $Level
    )

    if ($null -eq $Lock) {
        return $false
    }
    $actual = [string] (
        Get-RiseObjectValue `
            -InputObject $Lock `
            -Name 'level' `
            -Default (
                Get-RiseObjectValue -InputObject $Lock -Name 'lockType'
            )
    )
    $notes = [string] (
        Get-RiseObjectValue -InputObject $Lock -Name 'notes' -Default ''
    )
    return $actual -ieq $Level -and
        $notes.StartsWith(
            'RISE-OWNED',
            [StringComparison]::OrdinalIgnoreCase)
}

function Get-RiseGalleryScopes {
        $scopes = [System.Collections.Generic.HashSet[string]]::new(
            [StringComparer]::OrdinalIgnoreCase)
        foreach ($entry in @($GalleryResourceGroup | Sort-Object -Unique)) {
            $value = [string] $entry
            if ([string]::IsNullOrWhiteSpace($value)) {
                continue
            }
            $scope = if ($value.StartsWith(
                    '/subscriptions/',
                    [StringComparison]::OrdinalIgnoreCase)) {
                $value.TrimEnd('/')
            }
            elseif ($value -notmatch '/') {
                "$script:SubscriptionScope/resourceGroups/$value"
            }
            else {
                ''
            }
            if (-not $scope.StartsWith(
                    "$script:SubscriptionScope/resourceGroups/",
                    [StringComparison]::OrdinalIgnoreCase) -or
                $scope -match '/providers/') {
                throw '-GalleryResourceGroup accepteert alleen goedgekeurde namen of resource-group-ID''s in dit subscription.'
            }
            [void] $scopes.Add($scope)
        }
        return @($scopes | Sort-Object)
}

function Get-RiseLighthouseState {
        $target = $script:BootstrapTarget
        $token = Get-RiseArmAccessToken `
            -SubscriptionId $SubscriptionId `
            -AllowFailure
        $tokenTenant = [string] (
            Get-RiseObjectValue `
                -InputObject $token `
                -Name 'Tenant' `
                -Default ''
        )
        $tokenTenantGuid = [guid]::Empty
        $targetTenantGuid = [guid]::Empty
        if (-not $token.Success -or
            $null -eq $target -or
            -not [guid]::TryParse($tokenTenant, [ref] $tokenTenantGuid) -or
            -not [guid]::TryParse(
                [string] $target.DirectoryTenantId,
                [ref] $targetTenantGuid) -or
            -not [bool] $target.ManagedByTenantsKnown) {
            return [pscustomobject]@{
                State = 'Unknown'
                CrossTenant = $false
                Route = 'Unknown'
                Reason = 'De tenant van het ARM-aanmeldtoken, de tenant van het subscription of de lijst managedByTenants kon niet volledig worden gecontroleerd. Het script maakt de bijbehorende roltoewijzingen niet. Controleer de inlog en de tenantgegevens.'
            }
        }
        $route = if ($tokenTenantGuid.Equals($targetTenantGuid)) {
            'SameTenant'
        }
        elseif (@(
            $target.ManagedByTenants | Where-Object {
                $managedTenantGuid = [guid]::Empty
                [guid]::TryParse(
                    [string] $_,
                    [ref] $managedTenantGuid) -and
                    $managedTenantGuid.Equals($tokenTenantGuid)
            }
        ).Count -eq 1) {
            'Delegated'
        }
        else {
            'Unknown'
        }
        if ($route -eq 'Unknown') {
            return [pscustomobject]@{
                State = 'Unknown'
                CrossTenant = $false
                Route = $route
                Reason = 'De tenant van het ARM-aanmeldtoken komt niet aantoonbaar overeen met de tenant van het subscription of een tenant in managedByTenants. Het script maakt de bijbehorende roltoewijzingen niet. Controleer de inlog en de tenantgegevens.'
            }
        }
        return [pscustomobject]@{
            State = 'Present'
            CrossTenant = $route -eq 'Delegated'
            Route = $route
            Reason = if ($route -eq 'Delegated') {
                'ARM-token-tenant staat aantoonbaar in managedByTenants; gedelegeerde route'
            }
            else {
                'De tenant van het ARM-aanmeldtoken is gelijk aan die van het subscription. Het script gebruikt voor de roltoewijzingen de Azure-aanroep zonder Lighthouse-koppeling.'
            }
        }
}

function Remove-RiseInheritedScopeItems {
    param(
        [AllowNull()]
        [object] $Data,

        [Parameter(Mandatory)]
        [string] $KeepName
    )

    # In a landing zone the list of custom policy definitions also holds the
    # definitions of management groups. They are no objects of this
    # installation and never lie in the scope of the subscription, so they are
    # left out before the strict scope check. A definition of a management
    # group with the name of the RISE definition stays in the list: it still
    # fails the scope check and blocks. Anything else outside the scope fails
    # that check too.
    if ($null -eq $Data -or $Data -isnot [System.Array]) {
        return $Data
    }
    # A leading comma keeps an empty result an empty array: without it the
    # pipeline turns it into $null and the scope check refuses the list.
    return , @(
        $Data | Where-Object {
            $itemId = ''
            $itemName = ''
            if ($null -ne $_) {
                $itemId = [string] (
                    Get-RiseObjectValue `
                        -InputObject $_ `
                        -Name 'id' `
                        -Default ''
                )
                $itemName = [string] (
                    Get-RiseObjectValue `
                        -InputObject $_ `
                        -Name 'name' `
                        -Default ''
                )
            }
            $inherited = $itemId.StartsWith(
                '/providers/Microsoft.Management/managementGroups/',
                [StringComparison]::OrdinalIgnoreCase)
            -not $inherited -or $itemName -ieq $KeepName
        }
    )
}

function Get-RiseBootstrapPlan {
    $planItems = [System.Collections.Generic.List[object]]::new()
    $permissionResult = Get-RiseEffectivePermissions `
        -SubscriptionId $SubscriptionId `
        -AllowFailure
    $permissions = if ($permissionResult.Success) {
        @($permissionResult.Items)
    }
    else {
        @()
    }
    if (-not $permissionResult.Success) {
        $planItems.Add((
            New-RisePlanItem `
                -Type 'PermissionCheck' `
                -Identifier 'Microsoft.Authorization/permissions' `
                -Action 'block' `
                -Reason 'niet uitvoerbaar: de effectieve rechten zijn niet te controleren. Deze stap wordt niet uitgevoerd.'
        ))
    }

    $unavailableGitHub = [pscustomobject]@{
        Success = $false
        NotFound = $false
        Data = $null
        JsonKind = ''
    }
    $ownerResult = if ($script:GitHubBinding.Success) {
        Get-RiseBootstrapGh -Path "users/$OwnerGitHubLogin"
    }
    else {
        $unavailableGitHub
    }
    $ownerId = [long] (
        Get-RiseObjectValue `
            -InputObject $ownerResult.Data `
            -Name 'id' `
            -Default 0)
    if (-not $ownerResult.Success -or $ownerId -le 0) {
        $planItems.Add((
            New-RisePlanItem `
                -Type 'GitHubOwner' `
                -Identifier $OwnerGitHubLogin `
                -Action 'block' `
                -Reason 'De GitHub-gebruiker voor de eigenaar kon niet worden opgehaald. De installatie kan niet doorgaan. Controleer -OwnerGitHubLogin en de verbinding met GitHub.'
        ))
    }
    $repositoryResult = if ($script:GitHubBinding.Success) {
        Get-RiseBootstrapGh -Path "repos/$GitHubRepository"
    }
    else {
        $unavailableGitHub
    }
    $oidcResult = if ($script:GitHubBinding.Success) {
        Get-RiseBootstrapGh `
            -Path "repos/$GitHubRepository/actions/oidc/customization/sub"
    }
    else {
        $unavailableGitHub
    }
    $subject = Resolve-RiseFederatedSubject `
        -OidcConfiguration $oidcResult.Data `
        -Repository $repositoryResult.Data `
        -Override $FederatedSubject
    if (-not $subject.Certain) {
        $planItems.Add((
            New-RisePlanItem `
                -Type 'FederatedSubject' `
                -Identifier $script:FederatedCredentialName `
                -Action 'block' `
                -Reason 'Het subject, de identiteit van de GitHub-job in het aanmeldtoken, is niet met zekerheid te bepalen. De installatie kan niet doorgaan. Controleer de juiste waarde en geef die mee met -FederatedSubject.'
        ))
    }

    $environmentPath = 'repos/{0}/environments/{1}' -f @(
        $GitHubRepository,
        [Uri]::EscapeDataString($script:EnvironmentName)
    )
    $environmentResult = if ($script:GitHubBinding.Success) {
        Get-RiseBootstrapGh -Path $environmentPath
    }
    else {
        $unavailableGitHub
    }
    $environmentAction = if (
        $environmentResult.Success -and
        (Test-RiseGitHubEnvironment `
            -Environment $environmentResult.Data `
            -OwnerId $ownerId)
    ) {
        'existing'
    }
    elseif ($environmentResult.Success) {
        'block'
    }
    elseif ($environmentResult.NotFound) {
        'create'
    }
    else {
        'block'
    }
    Add-RiseBootstrapItem `
        -PlanItems $planItems `
        -Type 'GitHubEnvironment' `
        -Identifier $script:EnvironmentName `
        -Action $environmentAction `
        -Reason $(if ($environmentAction -eq 'block' -and
                -not $environmentResult.Success -and
                -not $environmentResult.NotFound) {
            'niet te controleren: de GitHub-environment kon niet betrouwbaar worden gelezen; de installatie wijzigt haar niet'
        }
        else {
            'alleen branch main; eigenaar keurt goed. Omzeilen door beheerders hoort uit te staan, maar dat kan het script niet altijd controleren.'
        }) `
        -Payload @{
            Path = $environmentPath
            OwnerId = $ownerId
        } `
        -Fingerprint $(if ($environmentResult.Success) {
            Get-RiseObjectFingerprint -Value $environmentResult.Data
        }
        else {
            ''
        }) `
        -Permissions $permissions

    $branchResult = if ($script:GitHubBinding.Success) {
        Get-RiseBootstrapPaginatedGh `
            -Path "$environmentPath/deployment-branch-policies"
    }
    else {
        $unavailableGitHub
    }
    $branchPolicies = if ($branchResult.Success) {
        @(ConvertTo-RiseArrayValue -Value $branchResult.Data)
    }
    else {
        @()
    }
    if ($environmentResult.Success -and
        (-not $branchResult.Success -or
            -not (Test-RiseBranchPolicies -Policies $branchPolicies))) {
        Add-RiseBootstrapItem `
            -PlanItems $planItems `
            -Type 'GitHubEnvironment' `
            -Identifier $script:EnvironmentName `
            -Action 'block' `
            -Reason 'De bestaande environment heeft niet precies één branchregel voor main. De installatie kan niet doorgaan. Controleer de branchregels van de environment.' `
            -Payload @{
                Path = $environmentPath
                OwnerId = $ownerId
            } `
            -Permissions $permissions
    }
    $mainPolicies = @($branchPolicies | Where-Object {
        [string] (
            Get-RiseObjectValue -InputObject $_ -Name 'name' -Default ''
        ) -eq 'main'
    })
    if ($environmentResult.NotFound -and
        $mainPolicies.Count -eq 0) {
        Add-RiseBootstrapItem `
            -PlanItems $planItems `
            -Type 'GitHubBranchPolicy' `
            -Identifier 'main' `
            -Action 'create' `
            -Reason 'de environment laat alleen main toe' `
            -Payload @{
                Path = "$environmentPath/deployment-branch-policies"
            } `
            -Permissions $permissions
    }
    foreach ($branch in @($branchPolicies | Where-Object {
        [string] (
            Get-RiseObjectValue -InputObject $_ -Name 'name' -Default ''
        ) -ne 'main'
    })) {
        $branchId = [string] (
            Get-RiseObjectValue -InputObject $branch -Name 'id' -Default '')
        Add-RiseBootstrapItem `
            -PlanItems $planItems `
            -Type 'GitHubBranchPolicy' `
            -Identifier [string] (
                Get-RiseObjectValue `
                    -InputObject $branch `
                    -Name 'name' `
                    -Default ''
            ) `
            -Action 'block' `
            -Reason 'extra branch policy; installatie wijzigt of verwijdert haar nooit' `
            -Payload @{
                Path = (
                    "$environmentPath/deployment-branch-policies/$branchId"
                )
            } `
            -Permissions $permissions
    }

    $groupResult = Get-RiseBootstrapAz -Arguments @(
        'group', 'list',
        '--output', 'json'
    ) -AllowFailure
    $groupList = Test-RiseJsonList `
        -JsonKind $groupResult.JsonKind `
        -Data $groupResult.Data `
        -ScopePrefix $script:SubscriptionScope
    $groups = @($groupList.Items)
    $groupInventoryComplete =
        $groupResult.Success -and $groupList.Success
    $groupObjects = @{}
    $groupDefinitions = [System.Collections.Generic.List[object]]::new()
    $groupDefinitions.Add([pscustomobject]@{
        Name = $script:IdentityResourceGroup
        Reason = 'pipeline-identiteit in westeurope'
        Location = 'westeurope'
        Purpose = ''
    })
    $groupDefinitions.Add([pscustomobject]@{
        Name = $script:ImageBuilderResourceGroup
        Reason = 'Image Builder-identiteit in westeurope'
        Location = 'westeurope'
        Purpose = ''
    })
    if ($null -ne $script:ImageChain) {
        foreach ($chainGroup in @($script:ImageChain.Groups)) {
            $groupDefinitions.Add([pscustomobject]@{
                Name = $chainGroup.Name
                Reason = $(if ($chainGroup.Purpose -eq 'gallery') {
                    "gallery van de image-keten in $($chainGroup.Location)"
                }
                else {
                    "bouwnetwerk van de image-keten in $($chainGroup.Location)"
                })
                Location = $chainGroup.Location
                Purpose = $chainGroup.Purpose
            })
        }
    }
    foreach ($groupDefinition in $groupDefinitions) {
        $matchingGroups = @($groups | Where-Object {
            [string] (
                Get-RiseObjectValue -InputObject $_ -Name 'name' -Default ''
            ) -ieq $groupDefinition.Name
        })
        $group = $matchingGroups | Select-Object -First 1
        $groupObjects[$groupDefinition.Name] = $group
        $action = if (-not $groupInventoryComplete -or
            $matchingGroups.Count -gt 1) {
            'block'
        }
        elseif ($null -eq $group) {
            'create'
        }
        elseif (
            ([string] (
                Get-RiseObjectValue `
                    -InputObject $group `
                    -Name 'location' `
                    -Default ''
            )) -ine $groupDefinition.Location -or
            -not [string]::IsNullOrWhiteSpace([string] (
                Get-RiseObjectValue `
                    -InputObject $group `
                    -Name 'managedBy' `
                    -Default ''
            ))
        ) {
            'block'
        }
        elseif (-not (
            Test-RiseOwnershipTags -Tags (
                Get-RiseObjectValue -InputObject $group -Name 'tags'
            )
        ) -or (
            -not [string]::IsNullOrEmpty($groupDefinition.Purpose) -and
            (
                Get-RiseTagValue `
                    -Tags (
                        Get-RiseObjectValue -InputObject $group -Name 'tags'
                    ) `
                    -Name 'rise-purpose'
            ) -ine $groupDefinition.Purpose
        )) {
            'block'
        }
        else {
            'existing'
        }
        $groupTags = [ordered]@{} + $script:OwnershipTags
        if (-not [string]::IsNullOrEmpty($groupDefinition.Purpose)) {
            $groupTags['rise-purpose'] = $groupDefinition.Purpose
        }
        Add-RiseBootstrapItem `
            -PlanItems $planItems `
            -Type 'ResourceGroup' `
            -Identifier $groupDefinition.Name `
            -Action $action `
            -Reason $(if ($action -eq 'block') {
                'Het script kan het bestaande object niet als passend RISE-object bevestigen. Het past dit object niet aan.'
            }
            elseif ([string]::IsNullOrEmpty($groupDefinition.Purpose)) {
                "$($groupDefinition.Reason); tags rise-owner=rise en workload=rise"
            }
            else {
                "$($groupDefinition.Reason); tags rise-owner=rise, workload=rise en rise-purpose=$($groupDefinition.Purpose)"
            }) `
            -Payload @{
                Name = $groupDefinition.Name
                Location = $groupDefinition.Location
                Purpose = $groupDefinition.Purpose
                Tags = $groupTags
            } `
            -Fingerprint $(if ($null -ne $group) {
                Get-RiseObjectFingerprint -Value $group
            }
            else {
                ''
            }) `
            -RequiredActions @($script:ProofGroupWrite) `
            -Permissions $permissions
    }

    $identityObjects = @{}
    foreach ($identityDefinition in @(
        [pscustomobject]@{
            Name = $script:ProofIdentityName
            ResourceGroup = $script:IdentityResourceGroup
            Reason = 'OIDC-identiteit van de pipeline'
        },
        [pscustomobject]@{
            Name = $script:ImageBuilderIdentityName
            ResourceGroup = $script:ImageBuilderResourceGroup
            Reason = 'identiteit van Azure Image Builder'
        }
    )) {
        $identity = $null
        $identityReadUnknown = $false
        if ($null -ne $groupObjects[$identityDefinition.ResourceGroup]) {
            $identityResult = Get-RiseBootstrapAz -Arguments @(
                'identity', 'show',
                '--resource-group', $identityDefinition.ResourceGroup,
                '--name', $identityDefinition.Name,
                '--output', 'json'
            ) -AllowFailure
            if ($identityResult.Success) {
                $identity = $identityResult.Data
            }
            elseif (-not $identityResult.NotFound) {
                $identityReadUnknown = $true
            }
        }
        $identityObjects[$identityDefinition.Name] = $identity
        $action = if ($identityReadUnknown) {
            'block'
        }
        elseif ($null -eq $identity) {
            'create'
        }
        elseif (-not (
            Test-RiseOwnershipTags -Tags (
                Get-RiseObjectValue -InputObject $identity -Name 'tags'
            )
        )) {
            'block'
        }
        else {
            'existing'
        }
        Add-RiseBootstrapItem `
            -PlanItems $planItems `
            -Type 'ManagedIdentity' `
            -Identifier $identityDefinition.Name `
            -Action $action `
            -Reason "$($identityDefinition.Reason); tags rise-owner=rise en workload=rise" `
            -Payload @{
                Name = $identityDefinition.Name
                ResourceGroup = $identityDefinition.ResourceGroup
                Tags = $script:OwnershipTags
            } `
            -Fingerprint $(if ($null -ne $identity) {
                Get-RiseObjectFingerprint -Value $identity
            }
            else {
                ''
            }) `
            -RequiredActions @(
                'Microsoft.ManagedIdentity/userAssignedIdentities/write'
            ) `
            -Permissions $permissions
    }

    $federatedCredential = $null
    $federatedReadUnknown = $false
    if ($null -ne $identityObjects[$script:ProofIdentityName]) {
        $credentialResult = Get-RiseBootstrapAz -Arguments @(
            'identity', 'federated-credential', 'show',
            '--identity-name', $script:ProofIdentityName,
            '--resource-group', $script:IdentityResourceGroup,
            '--name', $script:FederatedCredentialName,
            '--output', 'json'
        ) -AllowFailure
        if ($credentialResult.Success) {
            $federatedCredential = $credentialResult.Data
        }
        elseif (-not $credentialResult.NotFound) {
            $federatedReadUnknown = $true
        }
    }
    $credentialMatches = $false
    if ($null -ne $federatedCredential -and $subject.Certain) {
        $credentialMatches = (
            Get-RiseObjectValue `
                -InputObject $federatedCredential `
                -Name 'issuer' `
                -Default ''
        ) -ieq 'https://token.actions.githubusercontent.com' -and
        (
            Get-RiseObjectValue `
                -InputObject $federatedCredential `
                -Name 'subject' `
                -Default ''
        ) -ceq $subject.Subject -and
        (
            Test-RiseStringSetEqual `
                -Actual (
                    Get-RiseObjectValue `
                        -InputObject $federatedCredential `
                        -Name 'audiences'
                ) `
                -Expected @('api://AzureADTokenExchange')
        )
    }
    $credentialAction = if ($federatedReadUnknown) {
        'block'
    }
    elseif ($null -eq $federatedCredential) {
        'create'
    }
    elseif ($credentialMatches) {
        'existing'
    }
    else {
        'block'
    }
    $subjectFingerprint = if ($subject.Certain) {
        Get-RiseFingerprint -Value $subject.Subject
    }
    else {
        'onzeker'
    }
    Add-RiseBootstrapItem `
        -PlanItems $planItems `
        -Type 'FederatedCredential' `
        -Identifier "$script:FederatedCredentialName#$subjectFingerprint" `
        -Action $credentialAction `
        -Reason 'GitHub OIDC-subject; de volledige waarde bevat repository-ID''s en blijft buiten het plan' `
        -Payload @{
            Issuer = 'https://token.actions.githubusercontent.com'
            Subject = $subject.Subject
            Audiences = @('api://AzureADTokenExchange')
        } `
        -Fingerprint $(if ($null -ne $federatedCredential) {
            Get-RiseObjectFingerprint -Value $federatedCredential
        }
        else {
            ''
        }) `
        -RequiredActions @(
            'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials/write'
        ) `
        -Permissions $permissions

    $contributorResult = Get-RiseBootstrapAz -Arguments @(
        'role', 'definition', 'list',
        '--name', 'Contributor',
        '--output', 'json'
    )
    $contributor = @(
        ConvertTo-RiseArrayValue -Value $contributorResult.Data
    ) | Select-Object -First 1
    $customRoleResult = Get-RiseBootstrapAz -Arguments @(
        'role', 'definition', 'list',
        '--custom-role-only', 'true',
        '--output', 'json'
    ) -AllowFailure
    $customRoleList = Test-RiseJsonList `
        -JsonKind $customRoleResult.JsonKind `
        -Data $customRoleResult.Data `
        -ScopePrefix $script:SubscriptionScope
    $customRoles = @($customRoleList.Items)
    $customRolesComplete =
        $customRoleResult.Success -and $customRoleList.Success
    $proofRoleDefinition = $null
    if ($null -eq $contributor) {
        $planItems.Add((
            New-RisePlanItem `
                -Type 'RoleDefinition' `
                -Identifier $script:ProofRoleName `
                -Action 'block' `
                -Reason 'de ingebouwde rol Contributor is niet leesbaar'
        ))
    }
    else {
        $contributorPermissions = Get-RiseRolePermissionView `
            -Permissions (
                Get-RiseObjectValue `
                    -InputObject $contributor `
                    -Name 'permissions'
            )
        $proofRoleDefinition = New-RiseCustomRoleDefinition `
            -Name $script:ProofRoleName `
            -Description 'RISE-OWNED: pipeline Contributor without managed identity write or assignment rights' `
            -Actions $contributorPermissions.Actions `
            -NotActions @(
                $contributorPermissions.NotActions +
                $script:ProofExtraNotActions
            ) `
            -DataActions $contributorPermissions.DataActions `
            -NotDataActions $contributorPermissions.NotDataActions
        $proofRoles = @($customRoles | Where-Object {
            [string] (
                Get-RiseObjectValue `
                    -InputObject $_ `
                    -Name 'roleName' `
                    -Default ''
            ) -eq $script:ProofRoleName
        })
        $proofRole = $proofRoles | Select-Object -First 1
        $proofRoleAction = if (-not $customRolesComplete -or
            $proofRoles.Count -gt 1) {
            'block'
        }
        elseif ($null -eq $proofRole) {
            'create'
        }
        elseif (
            Test-RiseRoleDefinition `
                -Role $proofRole `
                -Expected $proofRoleDefinition
        ) {
            'existing'
        }
        else {
            'block'
        }
        Add-RiseBootstrapItem `
            -PlanItems $planItems `
            -Type 'RoleDefinition' `
            -Identifier $script:ProofRoleName `
            -Action $proofRoleAction `
            -Reason $(if ($proofRoleAction -eq 'block') {
                'Het script kan de bestaande rol niet als passende RISE-rol bevestigen. Het past deze rol niet aan.'
            }
            else {
                'Contributor-NotActions plus precies zes managed-identity uitsluitingen'
            }) `
            -Payload @{ Definition = $proofRoleDefinition } `
            -Fingerprint $(if ($null -ne $proofRole) {
                Get-RiseObjectFingerprint -Value $proofRole
            }
            else {
                Get-RiseObjectFingerprint -Value $proofRoleDefinition
            }) `
            -RequiredActions @(
                'Microsoft.Authorization/roleDefinitions/write'
            ) `
            -Permissions $permissions
    }

    $imageRoleDefinition = New-RiseCustomRoleDefinition `
        -Name $script:ImageBuilderRoleName `
        -Description 'RISE-OWNED: minimum Azure Image Builder gallery permissions from Microsoft Learn' `
        -Actions $script:ImageBuilderActions
    $imageRoleSpecs = @(
        [pscustomobject]@{
            Name = $script:ImageBuilderRoleName
            Definition = $imageRoleDefinition
            Reason = 'zeven minimale gallery-acties; geen Contributor'
        }
    )
    if ($null -ne $script:ImageChain) {
        $networkRoleDefinition = New-RiseCustomRoleDefinition `
            -Name $script:ImageBuilderNetworkRoleName `
            -Description 'RISE-OWNED: minimum Azure Image Builder build-network permissions from Microsoft Learn' `
            -Actions $script:ImageBuilderNetworkActions
        $imageRoleSpecs += [pscustomobject]@{
            Name = $script:ImageBuilderNetworkRoleName
            Definition = $networkRoleDefinition
            Reason = 'drie minimale netwerkacties voor het build-subnet; geen Network Contributor'
        }
    }
    foreach ($imageRoleSpec in $imageRoleSpecs) {
        $imageRoles = @($customRoles | Where-Object {
            [string] (
                Get-RiseObjectValue `
                    -InputObject $_ `
                    -Name 'roleName' `
                    -Default ''
            ) -eq $imageRoleSpec.Name
        })
        $imageRole = $imageRoles | Select-Object -First 1
        $imageRoleAction = if (-not $customRolesComplete -or
            $imageRoles.Count -gt 1) {
            'block'
        }
        elseif ($null -eq $imageRole) {
            'create'
        }
        elseif (
            Test-RiseRoleDefinition `
                -Role $imageRole `
                -Expected $imageRoleSpec.Definition
        ) {
            'existing'
        }
        else {
            'block'
        }
        Add-RiseBootstrapItem `
            -PlanItems $planItems `
            -Type 'RoleDefinition' `
            -Identifier $imageRoleSpec.Name `
            -Action $imageRoleAction `
            -Reason $(if ($imageRoleAction -eq 'block') {
                'Het script kan de bestaande rol niet als passende RISE-rol bevestigen. Het past deze rol niet aan.'
            }
            else {
                $imageRoleSpec.Reason
            }) `
            -Payload @{ Definition = $imageRoleSpec.Definition } `
            -Fingerprint $(if ($null -ne $imageRole) {
                Get-RiseObjectFingerprint -Value $imageRole
            }
            else {
                Get-RiseObjectFingerprint -Value $imageRoleSpec.Definition
            }) `
            -RequiredActions @(
                'Microsoft.Authorization/roleDefinitions/write'
            ) `
            -Permissions $permissions
    }

    if ($UseBuiltInRoles) {
        [void] $planItems.RemoveAll([Predicate[object]] {
            param($item)
            $item.Type -eq 'RoleDefinition'
        })
        $contributorId = [string] (
            Get-RiseObjectValue `
                -InputObject $contributor `
                -Name 'id' `
                -Default ''
        )
        $contributorUsable = $null -ne $contributor -and
            -not [string]::IsNullOrWhiteSpace($contributorId)
        Add-RiseBootstrapItem `
            -PlanItems $planItems `
            -Type 'RoleDefinition' `
            -Identifier 'Contributor' `
            -Action $(if ($contributorUsable) { 'show' } else { 'block' }) `
            -Reason $(if ($contributorUsable) {
                'ingebouwde rol; er wordt geen aangepaste rol gemaakt. Contributor sluit het schrijven en verwijderen van roltoewijzingen uit, maar niet het maken van managed identities.'
            }
            else {
                'de ingebouwde rol Contributor is niet eenduidig leesbaar; de installatie kan hem dan niet toewijzen'
            }) `
            -Permissions $permissions
    }

    $assignmentResult = Get-RiseBootstrapAz -Arguments @(
        'role', 'assignment', 'list',
        '--all',
        '--include-inherited',
        '--output', 'json'
    ) -AllowFailure
    $assignmentList = Test-RiseJsonList `
        -JsonKind $assignmentResult.JsonKind `
        -Data $assignmentResult.Data `
        -RequiredProperties @(
            'scope',
            'principalId',
            'roleDefinitionId'
        ) `
        -NoScopeValidation
    $assignments = @($assignmentList.Items)
    $assignmentInventoryComplete =
        $assignmentResult.Success -and $assignmentList.Success
    if (-not $assignmentInventoryComplete) {
        Add-RiseBootstrapItem `
            -PlanItems $planItems `
            -Type 'RoleAssignmentInventory' `
            -Identifier 'Microsoft.Authorization/roleAssignments' `
            -Action 'block' `
            -Reason 'niet te controleren: de volledige roltoewijzingslijst kon niet worden vastgesteld' `
            -Permissions $permissions
    }
    $lighthouse = Get-RiseLighthouseState
    $script:LighthouseRoute = [string] $lighthouse.Route
    if ($lighthouse.State -eq 'Unknown') {
        Add-RiseBootstrapItem `
            -PlanItems $planItems `
            -Type 'LighthouseRegistration' `
            -Identifier 'ManagedServices/registrationAssignments' `
            -Action 'block' `
            -Reason 'roltoewijzingen geblokkeerd: Lighthouse-stand is niet leesbaar' `
            -Permissions $permissions
    }
    else {
        Add-RiseBootstrapItem `
            -PlanItems $planItems `
            -Type 'LighthouseRegistration' `
            -Identifier 'ManagedServices/registrationAssignments' `
            -Action 'show' `
            -Reason $lighthouse.Reason `
            -Permissions $permissions
    }
    $proofIdentity = $identityObjects[$script:ProofIdentityName]
    $aibIdentity = $identityObjects[$script:ImageBuilderIdentityName]
    $proofPrincipalId = [string] (
        Get-RiseObjectValue `
            -InputObject $proofIdentity `
            -Name 'principalId' `
            -Default '')
    $aibPrincipalId = [string] (
        Get-RiseObjectValue `
            -InputObject $aibIdentity `
            -Name 'principalId' `
            -Default '')
    $aibIdentityResourceId = [string] (
        Get-RiseObjectValue `
            -InputObject $aibIdentity `
            -Name 'id' `
            -Default '')
    $galleryScopes = [System.Collections.Generic.List[string]]::new()
    foreach ($scope in @(Get-RiseGalleryScopes)) {
        $matchingGroups = @($groups | Where-Object {
            [string] (
                Get-RiseObjectValue `
                    -InputObject $_ `
                    -Name 'id' `
                    -Default ''
            ) -ieq $scope
        })
        if ($matchingGroups.Count -ne 1) {
            Add-RiseBootstrapItem `
                -PlanItems $planItems `
                -Type 'GalleryAssignment' `
                -Identifier ($scope.TrimEnd('/').Split('/') |
                    Select-Object -Last 1) `
                -Action 'block' `
                -Reason 'gallery-scope bestaat niet aantoonbaar in dit subscription' `
                -Permissions $permissions
            continue
        }
        $galleryScopes.Add($scope)
    }
    $assignmentDefinitions = @(
        [pscustomobject]@{
            Identifier = "$script:ProofRoleName@$script:ProofIdentityName"
            Role = $script:ProofRoleName
            PrincipalId = $proofPrincipalId
            Scope = $script:SubscriptionScope
            Reason =
                'proof-identiteit op subscriptionniveau'
        },
        [pscustomobject]@{
            Identifier =
                "Managed Identity Operator@$script:ImageBuilderIdentityName"
            Role = 'Managed Identity Operator'
            PrincipalId = $proofPrincipalId
            Scope = $aibIdentityResourceId
            Reason =
                'proof mag alleen id-rise-aib koppelen'
        }
    )
    if (-not $UseBuiltInRoles -and $proofPrincipalId) {
        $broadGrants = @($assignments | Where-Object {
            [string] (
                Get-RiseObjectValue `
                    -InputObject $_ `
                    -Name 'principalId' `
                    -Default ''
            ) -ieq $proofPrincipalId -and
            [string] (
                Get-RiseObjectValue `
                    -InputObject $_ `
                    -Name 'roleDefinitionName' `
                    -Default ''
            ) -ieq 'Contributor' -and
            [string] (
                Get-RiseObjectValue `
                    -InputObject $_ `
                    -Name 'scope' `
                    -Default ''
            ) -ieq $script:SubscriptionScope
        })
        if ($broadGrants.Count -gt 0) {
            Add-RiseBootstrapItem `
                -PlanItems $planItems `
                -Type 'RoleAssignment' `
                -Identifier "Contributor@$script:ProofIdentityName" `
                -Action 'block' `
                -Reason 'de proof-identiteit heeft al de ingebouwde rol Contributor op het hele subscription. Dat is ruimer dan de aangepaste rol. De installatie verwijdert die toewijzing niet; verwijder haar eerst met een aparte, goedgekeurde stap.' `
                -Permissions $permissions
        }
    }
    if ($UseBuiltInRoles) {
        $assignmentDefinitions = @(
            $assignmentDefinitions |
                Where-Object { $_.Role -ne 'Managed Identity Operator' }
        )
        Add-RiseBootstrapItem `
            -PlanItems $planItems `
            -Type 'RoleAssignment' `
            -Identifier "Managed Identity Operator@$script:ImageBuilderIdentityName" `
            -Action 'show' `
            -Reason 'niet gedaan: de ingebouwde rol Contributor omvat het koppelen van een managed identity al' `
            -Permissions $permissions
    }
    if ($null -ne $script:ImageChain) {
        foreach ($chainGroup in @($script:ImageChain.Groups)) {
            # Without -UseBuiltInRoles both groups get a narrow custom role: the
            # gallery groups the role for writing versions, the build network
            # the role for joining the build subnet.
            $chainRole = if ($chainGroup.Purpose -ne 'gallery') {
                if ($UseBuiltInRoles) {
                    'Network Contributor'
                }
                else {
                    $script:ImageBuilderNetworkRoleName
                }
            }
            elseif ($UseBuiltInRoles) {
                'Contributor'
            }
            else {
                $script:ImageBuilderRoleName
            }
            $assignmentDefinitions += [pscustomobject]@{
                Identifier = (
                    "$chainRole@$script:ImageBuilderIdentityName#" +
                    (Get-RiseFingerprint -Value $chainGroup.Scope)
                )
                Role = $chainRole
                PrincipalId = $aibPrincipalId
                Scope = $chainGroup.Scope
                Assignee = $script:ImageBuilderIdentityName
                Reason = $(if ($chainGroup.Purpose -eq 'gallery') {
                    'Image Builder schrijft versies in deze gallery'
                }
                else {
                    'Image Builder koppelt het build-subnet in dit bouwnetwerk'
                })
            }
        }
    }
    foreach ($galleryScope in @($galleryScopes)) {
        if ($UseBuiltInRoles) {
            Add-RiseBootstrapItem `
                -PlanItems $planItems `
                -Type 'GalleryAssignment' `
                -Identifier ($galleryScope.TrimEnd('/').Split('/') |
                    Select-Object -Last 1) `
                -Action 'block' `
                -Reason '-GalleryResourceGroup wordt met -UseBuiltInRoles niet ondersteund: de rol van Image Builder is een aangepaste rol en kan in dit subscription niet bestaan. Gebruik -ImageChainFile.' `
                -Permissions $permissions
            continue
        }
        $assignmentDefinitions += [pscustomobject]@{
            Identifier = (
                "$script:ImageBuilderRoleName@$script:ImageBuilderIdentityName#" +
                (Get-RiseFingerprint -Value $galleryScope)
            )
            Role = $script:ImageBuilderRoleName
            PrincipalId = $aibPrincipalId
            Scope = $galleryScope
            Reason =
                'Image Builder op een exact opgegeven gallery-scope'
        }
    }
    if ($galleryScopes.Count -eq 0 -and $null -eq $script:ImageChain) {
        Add-RiseBootstrapItem `
            -PlanItems $planItems `
            -Type 'GalleryAssignment' `
            -Identifier $script:ImageBuilderIdentityName `
            -Action 'show' `
            -Reason 'niet gedaan: er is geen gallery-scope opgegeven. Het script slaat de Image Builder-roltoewijzing daarom bewust over. Geef -GalleryResourceGroup mee als deze roltoewijzing nodig is.' `
            -Permissions $permissions
    }
    $plannedAssignments = @{}
    foreach ($definition in $assignmentDefinitions) {
        $matchingAssignments = @($assignments | Where-Object {
            [string] (
                Get-RiseObjectValue `
                    -InputObject $_ `
                    -Name 'roleDefinitionName' `
                    -Default ''
            ) -ieq $definition.Role -and
            [string] (
                Get-RiseObjectValue `
                    -InputObject $_ `
                    -Name 'principalId' `
                    -Default ''
            ) -ieq $definition.PrincipalId -and
            [string] (
                Get-RiseObjectValue `
                    -InputObject $_ `
                    -Name 'scope' `
                    -Default ''
            ) -ieq $definition.Scope
        })
        $assignment = $matchingAssignments |
            Select-Object -First 1
        $assigneeName = if (-not [string]::IsNullOrEmpty([string] (
                Get-RiseObjectValue `
                    -InputObject $definition `
                    -Name 'Assignee' `
                    -Default ''))) {
            [string] $definition.Assignee
        }
        elseif (
            $definition.Identifier -like "$script:ImageBuilderRoleName@*"
        ) {
            $script:ImageBuilderIdentityName
        }
        else {
            $script:ProofIdentityName
        }
        $action = if ($matchingAssignments.Count -gt 1) {
            'block'
        }
        elseif ($null -eq $assignment) {
            if (-not $assignmentInventoryComplete -or
                $lighthouse.State -eq 'Unknown') {
                'block'
            }
            else {
                'create'
            }
        }
        elseif (
            Test-RiseRoleAssignment `
                -Assignment $assignment `
                -Role $definition.Role `
                -PrincipalId $definition.PrincipalId `
                -Scope $definition.Scope `
                -OwnerCreated $lighthouse.CrossTenant `
                -ExpectedDelegated $(if (
                    $assigneeName -eq $script:ImageBuilderIdentityName
                ) {
                    $aibIdentityResourceId
                }
                else {
                    [string] (
                        Get-RiseObjectValue `
                            -InputObject $proofIdentity `
                            -Name 'id' `
                            -Default ''
                    )
                })
        ) {
            'existing'
        }
        else {
            'block'
        }
        $reason = if ($action -eq 'create' -and $lighthouse.CrossTenant) {
            "$($definition.Reason); beschrijving RISE-OWNED. Lighthouse: de toewijzing krijgt de eigenschap delegatedManagedIdentityResourceId. Een toewijzing voor een identiteit van de eigen tenant is vanuit de beherende tenant niet te lezen, dus een volgende dry run toont haar opnieuw als 'maken'. Het script bevestigt haar bestaan met een tweede aanvraag onder een andere naam (Azure antwoordt dan RoleAssignmentExists) en maakt haar veilig opnieuw met dezelfde naam. Of de identiteit werkt, toetst de eerste run van de pipeline."
        }
        else {
            "$($definition.Reason); beschrijving RISE-OWNED"
        }
        $plannedAssignments[$definition.Identifier] = $assignment
        Add-RiseBootstrapItem `
            -PlanItems $planItems `
            -Type 'RoleAssignment' `
            -Identifier $definition.Identifier `
            -Action $action `
            -Reason $reason `
            -Payload @{
                Role = $definition.Role
                PrincipalType = 'ServicePrincipal'
                Scope = $definition.Scope
                PrincipalName = $assigneeName
                PrincipalId = [string] $definition.PrincipalId
                ExistingId = if ($null -ne $assignment) {
                    [string] (
                        Get-RiseObjectValue `
                            -InputObject $assignment `
                            -Name 'id' `
                            -Default ''
                    )
                }
                else {
                    ''
                }
            } `
            -Fingerprint $(if ($null -ne $assignment) {
                Get-RiseObjectFingerprint -Value $assignment
            }
            else {
                ''
            }) `
            -RequiredActions @(
                'Microsoft.Authorization/roleAssignments/write'
            ) `
            -Permissions $permissions
    }

    foreach ($lockDefinition in @(
        [pscustomobject]@{
            ResourceGroup = $script:IdentityResourceGroup
            Name = 'lock-rise-identity'
            Level = 'ReadOnly'
        },
        [pscustomobject]@{
            ResourceGroup = $script:ImageBuilderResourceGroup
            Name = 'lock-rise-aib'
            Level = 'CanNotDelete'
        }
    )) {
        $locks = @()
        $lockReadSucceeded = $true
        if ($null -ne $groupObjects[$lockDefinition.ResourceGroup]) {
            $lockState = Get-RiseLockState `
                -ResourceGroup $lockDefinition.ResourceGroup `
                -Name $lockDefinition.Name
            $lockReadSucceeded = [bool] $lockState.Success
            $locks = @($lockState.Items)
        }
        $lock = $locks | Select-Object -First 1
        $action = if (-not $lockReadSucceeded -or $locks.Count -gt 1) {
            'block'
        }
        elseif ($null -eq $lock) {
            'create'
        }
        elseif (Test-RiseLock `
            -Lock $lock `
            -Level $lockDefinition.Level) {
            'existing'
        }
        else {
            'block'
        }
        Add-RiseBootstrapItem `
            -PlanItems $planItems `
            -Type 'Lock' `
            -Identifier "$($lockDefinition.ResourceGroup)/$($lockDefinition.Name)" `
            -Action $action `
            -Reason "$($lockDefinition.Level)-lock om de identiteit van de groep te beschermen" `
            -Payload @{
                ResourceGroup = $lockDefinition.ResourceGroup
                Name = $lockDefinition.Name
                Level = $lockDefinition.Level
                Existing = $lock
            } `
            -Fingerprint $(if ($null -ne $lock) {
                Get-RiseObjectFingerprint -Value $lock
            }
            else {
                ''
            }) `
            -RequiredActions @(
                'Microsoft.Authorization/locks/write'
            ) `
            -Permissions $permissions `
            -DeferWhenDelegated
    }

    if ($null -ne $script:ImageChain) {
        foreach ($chainGroup in @(
            $script:ImageChain.Groups | Where-Object { $_.LockRequired }
        )) {
            $locks = @()
            $lockReadSucceeded = $true
            if ($null -ne $groupObjects[$chainGroup.Name]) {
                $lockState = Get-RiseLockState `
                    -ResourceGroup $chainGroup.Name `
                    -Name $chainGroup.LockName
                $lockReadSucceeded = [bool] $lockState.Success
                $locks = @($lockState.Items)
            }
            $lock = $locks | Select-Object -First 1
            $action = if (-not $lockReadSucceeded -or $locks.Count -gt 1) {
                'block'
            }
            elseif ($null -eq $lock) {
                'create'
            }
            elseif (Test-RiseLock -Lock $lock -Level 'CanNotDelete') {
                'existing'
            }
            else {
                'block'
            }
            Add-RiseBootstrapItem `
                -PlanItems $planItems `
                -Type 'Lock' `
                -Identifier "$($chainGroup.Name)/$($chainGroup.LockName)" `
                -Action $action `
                -Reason 'CanNotDelete-lock om de groep van de image-keten te beschermen' `
                -Payload @{
                    ResourceGroup = $chainGroup.Name
                    Name = $chainGroup.LockName
                    Level = 'CanNotDelete'
                    Notes = $chainGroup.LockNotes
                    Existing = $lock
                } `
                -Fingerprint $(if ($null -ne $lock) {
                    Get-RiseObjectFingerprint -Value $lock
                }
                else {
                    ''
                }) `
                -RequiredActions @(
                    'Microsoft.Authorization/locks/write'
                ) `
                -Permissions $permissions `
                -DeferWhenDelegated
        }
    }

    $desiredPolicy = Get-RiseDesiredPolicyDefinition
    $policyDefinitionResult = Get-RiseBootstrapAz -Arguments @(
        'policy', 'definition', 'list',
        '--query', "[?policyType=='Custom']",
        '--output', 'json'
    ) -AllowFailure
    $policyDefinitionList = Test-RiseJsonList `
        -JsonKind $policyDefinitionResult.JsonKind `
        -Data (Remove-RiseInheritedScopeItems `
            -Data $policyDefinitionResult.Data `
            -KeepName $script:PolicyDefinitionName) `
        -ScopePrefix $script:SubscriptionScope
    $policyDefinitions = @(
        $policyDefinitionList.Items |
            Where-Object {
                [string] (
                    Get-RiseObjectValue `
                        -InputObject $_ `
                        -Name 'name' `
                        -Default ''
                ) -ieq $script:PolicyDefinitionName
            }
    )
    $policyDefinition = $policyDefinitions | Select-Object -First 1
    $expectedPolicyDefinitionId = (
        "$script:SubscriptionScope/providers/" +
        'Microsoft.Authorization/policyDefinitions/' +
        $script:PolicyDefinitionName
    )
    $policyDefinitionMatches = $null -ne $policyDefinition -and (
        Test-RisePolicyDefinition `
            -Actual $policyDefinition `
            -Expected $desiredPolicy
    ) -and (
        [string] (
            Get-RiseObjectValue `
                -InputObject $policyDefinition `
                -Name 'id' `
                -Default ''
        )
    ) -ieq $expectedPolicyDefinitionId
    $policyDefinitionAction = if (-not $policyDefinitionResult.Success -or
        -not $policyDefinitionList.Success -or
        $policyDefinitions.Count -gt 1) {
        'block'
    }
    elseif ($null -eq $policyDefinition) {
        'create'
    }
    elseif ($policyDefinitionMatches) {
        'existing'
    }
    else {
        'block'
    }
    Add-RiseBootstrapItem `
        -PlanItems $planItems `
        -Type 'PolicyDefinition' `
        -Identifier $script:PolicyDefinitionName `
        -Action $policyDefinitionAction `
        -Reason 'eigen Indexed-beleid: alleen VM''s met workload=rise buiten de opgegeven regiolijst worden geweigerd' `
        -Payload @{ Definition = $desiredPolicy } `
        -Fingerprint $(if ($null -ne $policyDefinition) {
            Get-RiseObjectFingerprint -Value $policyDefinition
        }
        else {
            Get-RiseObjectFingerprint -Value $desiredPolicy
        }) `
        -RequiredActions @(
            'Microsoft.Authorization/policyDefinitions/write'
        ) `
        -Permissions $permissions

    $policyAssignmentResult = Get-RiseBootstrapAz -Arguments @(
        'policy', 'assignment', 'list',
        '--output', 'json'
    ) -AllowFailure
    $policyAssignmentList = Test-RiseJsonList `
        -JsonKind $policyAssignmentResult.JsonKind `
        -Data $policyAssignmentResult.Data `
        -ScopePrefix $script:SubscriptionScope
    $policyAssignments = @(
        $policyAssignmentList.Items |
            Where-Object {
                [string] (
                    Get-RiseObjectValue `
                        -InputObject $_ `
                        -Name 'name' `
                        -Default ''
                ) -ieq $script:PolicyAssignmentName
            }
    )
    $policyAssignment = $policyAssignments | Select-Object -First 1
    $policyParameters = @{
        allowedLocations = @{
            value = @($script:AllowedLocations)
        }
    }
    $policyAssignmentMatches = $false
    if ($null -ne $policyAssignment) {
        $description = [string] (
            Get-RiseObjectValue `
                -InputObject $policyAssignment `
                -Name 'description' `
                -Default ''
        )
        $definitionId = [string] (
            Get-RiseObjectValue `
                -InputObject $policyAssignment `
                -Name 'policyDefinitionId' `
                -Default ''
        )
        $parameterValue = Get-RiseObjectValue `
            -InputObject (
                Get-RiseObjectValue `
                    -InputObject (
                        Get-RiseObjectValue `
                            -InputObject $policyAssignment `
                            -Name 'parameters'
                    ) `
                    -Name 'allowedLocations'
            ) `
            -Name 'value'
        $enforcementMode = [string] (
            Get-RiseObjectValue `
                -InputObject $policyAssignment `
                -Name 'enforcementMode' `
                -Default 'Default'
        )
        $notScopes = @(
            ConvertTo-RiseArrayValue -Value (
                Get-RiseObjectValue `
                    -InputObject $policyAssignment `
                    -Name 'notScopes' `
                    -Default @()
            )
        )
        $assignmentId = [string] (
            Get-RiseObjectValue `
                    -InputObject $policyAssignment `
                    -Name 'id' `
                    -Default ''
        )
        $assignmentScope = [string] (
            Get-RiseObjectValue `
                    -InputObject $policyAssignment `
                    -Name 'scope' `
                    -Default ''
        )
        $overrides = @(
            ConvertTo-RiseArrayValue -Value (
                    Get-RiseObjectValue `
                        -InputObject $policyAssignment `
                        -Name 'overrides' `
                        -Default @()
            )
        )
        $resourceSelectors = @(
            ConvertTo-RiseArrayValue -Value (
                Get-RiseObjectValue `
                    -InputObject $policyAssignment `
                    -Name 'resourceSelectors' `
                    -Default @()
            )
        )
        $policyAssignmentMatches = $description.StartsWith(
                'RISE-OWNED',
                [StringComparison]::OrdinalIgnoreCase
            ) -and
            $definitionId -ieq $expectedPolicyDefinitionId -and
            $assignmentId -ieq (
                "$script:SubscriptionScope/providers/" +
                'Microsoft.Authorization/policyAssignments/' +
                $script:PolicyAssignmentName
            ) -and
            $assignmentScope -ieq $script:SubscriptionScope -and
            $enforcementMode.Equals(
                'Default',
                [StringComparison]::OrdinalIgnoreCase
            ) -and
            $notScopes.Count -eq 0 -and
            $overrides.Count -eq 0 -and
            $resourceSelectors.Count -eq 0 -and
            (
                Test-RiseStringSetEqual `
                    -Actual $parameterValue `
                    -Expected $script:AllowedLocations
            )
    }
    $policyAssignmentAction = if (
        -not $policyAssignmentResult.Success -or
        -not $policyAssignmentList.Success -or
        $policyAssignments.Count -gt 1) {
        'block'
    }
    elseif ($null -eq $policyAssignment) {
        'create'
    }
    elseif ($policyAssignmentMatches) {
        'existing'
    }
    else {
        'block'
    }
    Add-RiseBootstrapItem `
        -PlanItems $planItems `
        -Type 'PolicyAssignment' `
        -Identifier $script:PolicyAssignmentName `
        -Action $policyAssignmentAction `
        -Reason 'Het eigen VM-beleid is bedoeld om VM-aanvragen met de tag workload=rise buiten de opgegeven regio''s te weigeren.' `
        -Payload @{
            Name = $script:PolicyAssignmentName
            Policy = $script:PolicyDefinitionName
            Parameters = $policyParameters
            EnforcementMode = 'Default'
            NotScopes = @()
        } `
        -Fingerprint $(if ($null -ne $policyAssignment) {
            Get-RiseObjectFingerprint -Value $policyAssignment
        }
        else {
            Get-RiseObjectFingerprint -Value @{
                Policy = $script:PolicyDefinitionName
                Parameters = $policyParameters
            }
        }) `
        -RequiredActions @(
            'Microsoft.Authorization/policyAssignments/write'
        ) `
        -Permissions $permissions

    $providerResult = Get-RiseBootstrapAz -Arguments @(
        'provider', 'list',
        '--query',
        '[].{namespace:namespace,registrationState:registrationState}',
        '--output', 'json'
    )
    $providers = @(ConvertTo-RiseArrayValue -Value $providerResult.Data)
    foreach ($namespace in $script:RequiredProviders) {
        $provider = @($providers | Where-Object {
            [string] (
                Get-RiseObjectValue `
                    -InputObject $_ `
                    -Name 'namespace' `
                    -Default ''
            ) -ieq $namespace
        }) | Select-Object -First 1
        $state = [string] (
            Get-RiseObjectValue `
                -InputObject $provider `
                -Name 'registrationState' `
                -Default 'Onbekend'
        )
        Add-RiseBootstrapItem `
            -PlanItems $planItems `
            -Type 'Provider' `
            -Identifier $namespace `
            -Action $(if ($state -ieq 'Registered') {
                'existing'
            }
            elseif ($state -ieq 'NotRegistered') {
                'register'
            }
            else {
                'block'
            }) `
            -Reason $(if ($state -in @('Registering', 'RegisteringFeatures')) {
                "De status van de resource provider is $state. De installatie kan niet doorgaan. Maak een nieuwe dry run zodra de registratie is afgerond en gebruik daarna de nieuwe hash. -ProviderTimeoutMinutes geldt alleen voor een registratie die dit script start."
            }
            elseif ($state -ieq 'Onbekend') {
                'De status van de resource provider is onbekend. Het script registreert de provider niet. Controleer de registratie en maak een nieuw plan.'
            }
            else {
                "Status van de resource provider: $state. Zie de actie in het plan."
            }) `
            -Payload @{ Namespace = $namespace } `
            -Fingerprint (Get-RiseFingerprint `
                -Value "$namespace|$state") `
            -RequiredActions @("$namespace/register/action") `
            -Permissions $permissions
    }

    $identityListResult = Get-RiseBootstrapAz -Arguments @(
        'identity', 'list',
        '--output', 'json'
    ) -AllowFailure
    $identityListCheck = Test-RiseJsonList `
        -JsonKind $identityListResult.JsonKind `
        -Data $identityListResult.Data `
        -ScopePrefix $script:SubscriptionScope
    $identityList = @($identityListCheck.Items)
    if (-not $identityListResult.Success -or
        -not $identityListCheck.Success) {
        Add-RiseBootstrapItem `
            -PlanItems $planItems `
            -Type 'IdentityInventory' `
            -Identifier 'Microsoft.ManagedIdentity' `
            -Action 'block' `
            -Reason 'niet te controleren: de volledige identiteitsinventaris is niet beschikbaar. Nieuwe uitzonderingen worden niet vrijgegeven.' `
            -Permissions $permissions
    }
    $resourceListResult = Get-RiseBootstrapAz -Arguments @(
        'resource', 'list',
        '--output', 'json'
    ) -AllowFailure
    $resourceListCheck = Test-RiseJsonList `
        -JsonKind $resourceListResult.JsonKind `
        -Data $resourceListResult.Data `
        -ScopePrefix $script:SubscriptionScope `
        -RequiredProperties @('type') `
        -RequireScopeDescendant
    $resources = @($resourceListCheck.Items)
    if (-not $resourceListResult.Success -or
        -not $resourceListCheck.Success) {
        Add-RiseBootstrapItem `
            -PlanItems $planItems `
            -Type 'IdentityInventory' `
            -Identifier 'SystemManagedIdentities' `
            -Action 'block' `
            -Reason 'niet te controleren: de resource-inventaris voor system-assigned identities is niet beschikbaar.' `
            -Permissions $permissions
    }
    if ($resourceListResult.Success -and $resourceListCheck.Success) {
        # The plan shows what an existing group of the image chain contains, so
        # that the approval of the plan covers what id-rise-aib may change there.
        foreach ($chainItem in @(
            $planItems | Where-Object {
                $_.Type -eq 'ResourceGroup' -and
                $_.Action -eq 'existing' -and
                -not [string]::IsNullOrEmpty([string] $_.Payload.Purpose)
            }
        )) {
            $groupPrefix =
                "$script:SubscriptionScope/resourceGroups/$($chainItem.Identifier)/"
            $inGroup = @($resources | Where-Object {
                ([string] (
                    Get-RiseObjectValue -InputObject $_ -Name 'id' -Default ''
                )).StartsWith(
                    $groupPrefix,
                    [StringComparison]::OrdinalIgnoreCase)
            }).Count
            $chainItem.Reason = "$($chainItem.Reason); bevat nu $inGroup resources"
        }
    }
    $observedIdentities = @{}
    foreach ($identity in $identityList) {
        $name = [string] (
            Get-RiseObjectValue `
                -InputObject $identity `
                -Name 'name' `
                -Default ''
        )
        if ($name) {
            $identityResourceId = [string] (
                Get-RiseObjectValue `
                    -InputObject $identity `
                    -Name 'id' `
                    -Default ''
            )
            $observedIdentities[$identityResourceId] = [pscustomobject]@{
                Name = $name
                PrincipalId = [string] (
                    Get-RiseObjectValue `
                        -InputObject $identity `
                        -Name 'principalId' `
                        -Default ''
                )
                Scope = $identityResourceId
            }
        }
    }
    foreach ($resource in $resources) {
        $identity = Get-RiseObjectValue `
            -InputObject $resource `
            -Name 'identity'
        if ($null -eq $identity) {
            continue
        }
        $principalId = [string] (
            Get-RiseObjectValue `
                -InputObject $identity `
                -Name 'principalId' `
                -Default ''
        )
        $resourceName = [string] (
            Get-RiseObjectValue `
                -InputObject $resource `
                -Name 'name' `
                -Default 'resource'
        )
        if ($principalId) {
            $resourceId = [string] (
                Get-RiseObjectValue `
                    -InputObject $resource `
                    -Name 'id' `
                    -Default "system:$resourceName"
            )
            $observedIdentities[$resourceId] = [pscustomobject]@{
                Name = "system:$resourceName"
                PrincipalId = $principalId
                Scope = $resourceId
            }
        }
    }
    $proofAssignments = [System.Collections.Generic.HashSet[string]]::new(
        [StringComparer]::OrdinalIgnoreCase)
    foreach ($assignment in $assignments) {
        $principal = [string] (
            Get-RiseObjectValue `
                -InputObject $assignment `
                -Name 'principalId' `
                -Default ''
        )
        if ($proofPrincipalId -and $principal -eq $proofPrincipalId) {
            $roleName = [string] (
                Get-RiseObjectValue `
                    -InputObject $assignment `
                    -Name 'roleDefinitionName' `
                    -Default ''
            )
            if ($roleName) {
                $assignmentScope = [string] (
                    Get-RiseObjectValue `
                        -InputObject $assignment `
                        -Name 'scope' `
                        -Default ''
                )
                $condition = [string] (
                    Get-RiseObjectValue `
                        -InputObject $assignment `
                        -Name 'condition' `
                        -Default ''
                )
                [void] $proofAssignments.Add(
                    "$roleName|$assignmentScope|$condition")
            }
        }
    }
    $accepted = [System.Collections.Generic.HashSet[string]]::new(
        [StringComparer]::OrdinalIgnoreCase)
    foreach ($exception in @(Get-RiseIdentityExceptions)) {
        [void] $accepted.Add([string] $exception)
    }
    $maintenance = Get-RiseImageMaintenance -SubscriptionId $SubscriptionId
    foreach ($entry in $observedIdentities.GetEnumerator() |
        Sort-Object Key) {
        $displayName = [string] $entry.Value.Name
        $principalId = [string] $entry.Value.PrincipalId
        $identityScope = [string] $entry.Value.Scope
        $assignmentRows = @(
            $assignments |
                Where-Object {
                    $principalId -and
                    [string] (
                        Get-RiseObjectValue `
                            -InputObject $_ `
                            -Name 'principalId' `
                            -Default ''
                    ) -eq $principalId
                } |
                ForEach-Object {
                    $roleName = [string] (
                        Get-RiseObjectValue `
                            -InputObject $_ `
                            -Name 'roleDefinitionName' `
                            -Default ''
                    )
                    $assignmentScope = [string] (
                        Get-RiseObjectValue `
                            -InputObject $_ `
                            -Name 'scope' `
                            -Default ''
                    )
                    $condition = [string] (
                        Get-RiseObjectValue `
                            -InputObject $_ `
                            -Name 'condition' `
                            -Default ''
                    )
                    if ($roleName) {
                        [ordered]@{
                            role = $roleName
                            scope = $assignmentScope
                            condition = $condition
                        }
                    }
                } |
                Where-Object { $_ } |
                Sort-Object role, scope, condition
        )
        $assignmentHash = Get-RiseSha256 `
            -Text (ConvertTo-RiseCanonicalJson -Value @($assignmentRows))
        $roleText = if ($assignmentRows.Count -gt 0) {
            @(
                $assignmentRows | ForEach-Object {
                    "$($_.role)#$(Get-RiseFingerprint -Value (ConvertTo-RiseCanonicalJson -Value $_))"
                }
            ) -join ', '
        }
        else {
            'geen zichtbare rol'
        }
        Add-RiseBootstrapItem `
            -PlanItems $planItems `
            -Type 'IdentityObservation' `
            -Identifier (
                "$displayName#$(Get-RiseFingerprint -Value $identityScope)"
            ) `
            -Action 'show' `
            -Reason "momentopname van rollen: $roleText" `
            -Permissions $permissions
        $knownRise = $identityScope -in @(
            [string] (
                Get-RiseObjectValue `
                    -InputObject $proofIdentity `
                    -Name 'id' `
                    -Default ''
            ),
            [string] (
                Get-RiseObjectValue `
                    -InputObject $aibIdentity `
                    -Name 'id' `
                    -Default ''
            )
        )
        $unexpected = @($assignmentRows)
        $isAccepted = $accepted.Contains(
            "$identityScope|$assignmentHash")
        if (-not $knownRise -and
            -not (Test-RiseMaintenanceIdentity `
                -Maintenance $maintenance `
                -IdentityScope $identityScope `
                -Assignments @($assignments | Where-Object {
                    [string] (Get-RiseObjectValue `
                        -InputObject $_ `
                        -Name 'principalId' `
                        -Default '') -eq $principalId
                })) -and
            -not $isAccepted -and
            $unexpected.Count -gt 0) {
            Add-RiseBootstrapItem `
                -PlanItems $planItems `
                -Type 'IdentityAcceptance' `
                -Identifier $displayName `
                -Action 'block' `
                -Reason 'deze identiteit heeft rolrechten buiten de beoordeelde RISE-toewijzingen. Een uitzondering moet exact het resource-ID en de hash van de beoordeelde toewijzingen bevatten en bewijst geen isolatie' `
                -Permissions $permissions
        }
        elseif ($isAccepted) {
            Add-RiseBootstrapItem `
                -PlanItems $planItems `
                -Type 'IdentityException' `
                -Identifier $displayName `
                -Action 'show' `
                -Reason "uitzondering voor deze exacte identityResourceId en beoordeling bevestigd; dit bewijst geen isolatie" `
                -Fingerprint (Get-RiseFingerprint `
                    -Value "$identityScope|$assignmentHash") `
                -Permissions $permissions
        }
    }

    $secretResult = if ($script:GitHubBinding.Success) {
        Get-RiseBootstrapGh -Path "$environmentPath/secrets"
    }
    else {
        $unavailableGitHub
    }
    $secretState = Get-RiseSecretState -Result $secretResult
    $secretNames = $secretState.Names
    # A secret that is missing is no problem: every execution sets all three.
    # A secret that the installation does not know, or a list that cannot be
    # read, stops the installation.
    $unexpectedSecrets = @(
        $secretNames | Where-Object { $_ -notin $script:RequiredSecrets }
    )
    if ($environmentResult.Success -and
        (-not $secretState.Listed -or $unexpectedSecrets.Count -gt 0)) {
        Add-RiseBootstrapItem `
            -PlanItems $planItems `
            -Type 'GitHubEnvironment' `
            -Identifier $script:EnvironmentName `
            -Action 'block' `
            -Reason $(if (-not $secretState.Listed) {
                'de secrets van de bestaande environment konden niet worden gelezen; de installatie zet ze niet blind'
            }
            else {
                'de bestaande environment heeft een secret buiten de drie verwachte; de installatie verwijdert niets'
            }) `
            -Payload @{ Path = $environmentPath } `
            -Permissions $permissions
    }
    foreach ($secretName in $script:RequiredSecrets) {
        Add-RiseBootstrapItem `
            -PlanItems $planItems `
            -Type 'GitHubSecret' `
            -Identifier $secretName `
            -Action 'set' `
            -Reason 'secret wordt bij elke uitvoering opnieuw gezet; waarde alleen via standaardinvoer' `
            -Permissions $permissions
    }

    if (-not [string]::IsNullOrWhiteSpace($BudgetEmail)) {
        $budgetResult = Get-RiseBootstrapAz -Arguments @(
            'consumption', 'budget', 'list',
            '--output', 'json'
        ) -AllowFailure
        $budgets = @(
            ConvertTo-RiseArrayValue -Value $budgetResult.Data |
                Where-Object {
                    [string] (
                        Get-RiseObjectValue `
                            -InputObject $_ `
                            -Name 'name' `
                            -Default ''
                    ) -ieq 'rise-proof-budget'
                }
        )
        $budget = $budgets | Select-Object -First 1
        $budgetMatches = $false
        if ($null -ne $budget) {
            $properties = Get-RiseObjectValue `
                -InputObject $budget `
                -Name 'properties'
            $notifications = Get-RiseObjectValue `
                -InputObject $budget `
                -Name 'notifications'
            if ($null -eq $notifications) {
                $notifications = Get-RiseObjectValue `
                    -InputObject $properties `
                    -Name 'notifications'
            }
            $budgetMatches =
                [decimal] (
                    Get-RiseObjectValue `
                        -InputObject $budget `
                        -Name 'amount' `
                        -Default (
                            Get-RiseObjectValue `
                                -InputObject $properties `
                                -Name 'amount' `
                                -Default 0
                        )
                ) -eq 100 -and
                [string] (
                    Get-RiseObjectValue `
                        -InputObject $budget `
                        -Name 'timeGrain' `
                        -Default (
                            Get-RiseObjectValue `
                                -InputObject $properties `
                                -Name 'timeGrain' `
                                -Default ''
                        )
                ) -ieq 'Monthly'
            if ($null -ne $notifications) {
                $notificationMatches = @(
                    $notifications.PSObject.Properties |
                        ForEach-Object { $_.Value } |
                        Where-Object {
                            @(
                                Get-RiseObjectValue `
                                    -InputObject $_ `
                                    -Name 'contactEmails' `
                                    -Default @()
                            ) -contains $BudgetEmail
                        }
                )
                $ownedNotification = @(
                    $notifications.PSObject.Properties |
                        Where-Object {
                            $_.Name.StartsWith(
                                'rise-owned-',
                                [StringComparison]::OrdinalIgnoreCase)
                        }
                ).Count -gt 0
                $budgetMatches =
                    $budgetMatches -and
                    $notificationMatches.Count -gt 0 -and
                    $ownedNotification
            }
        }
        Add-RiseBootstrapItem `
            -PlanItems $planItems `
            -Type 'Budget' `
            -Identifier 'rise-proof-budget' `
            -Action $(if (-not $budgetResult.Success -or
                    $budgets.Count -gt 1) {
                'block'
            }
            elseif ($null -eq $budget) {
                'create'
            }
            elseif ($budgetMatches) {
                'existing'
            }
            else {
                'block'
            }) `
            -Reason $(if ($budgets.Count -gt 1) {
                'meerdere exact gelijknamige budgetten; niet overnemen'
            }
            elseif ($null -ne $budget -and -not $budgetMatches) {
                'Het bestaande budget heeft geen meldingsnaam die met rise-owned- begint, of de inhoud wijkt af. De installatie vervangt het budget niet.'
            }
            else {
                '100 USD; melding aan ontvanger #' +
                    (Get-RiseFingerprint -Value $BudgetEmail)
            }) `
            -Payload @{
                Name = 'rise-proof-budget'
                ContactEmail = $BudgetEmail
            } `
            -Fingerprint $(if ($null -ne $budget) {
                Get-RiseObjectFingerprint -Value $budget
            }
            else {
                ''
            }) `
            -RequiredActions @(
                'Microsoft.Consumption/budgets/write'
            ) `
            -Permissions $permissions
    }

    return [pscustomobject]@{
        PlanItems = @($planItems)
        EnvironmentPath = $environmentPath
        OwnerId = $ownerId
        Subject = $subject.Subject
        ProofRoleDefinition = $proofRoleDefinition
        ImageBuilderRoleDefinition = $imageRoleDefinition
        PolicyDefinition = $desiredPolicy
        PolicyParameters = $policyParameters
    }
}

function Get-RiseEnvironmentBody {
    param(
        [Parameter(Mandatory)]
        [long] $OwnerId
    )

    return [ordered]@{
        wait_timer = 0
        prevent_self_review = $false
        reviewers = @(
            [ordered]@{
                type = 'User'
                id = $OwnerId
            }
        )
        deployment_branch_policy = [ordered]@{
            protected_branches = $false
            custom_branch_policies = $true
        }
        can_admins_bypass = $false
    } | ConvertTo-Json -Depth 8 -Compress
}

function Test-RiseBootstrapPermission {
    param(
        [Parameter(Mandatory)]
        [object] $Item
    )

    $actions = @(
        Get-RiseObjectValue `
            -InputObject $Item.Payload `
            -Name 'RequiredActions' `
            -Default @()
    )
    if ($actions.Count -eq 0) {
        return $true
    }
    $result = Get-RiseEffectivePermissions `
        -SubscriptionId $SubscriptionId `
        -AllowFailure
    return $result.Success -and @(
        Get-RiseBootstrapMissingPermission `
            -Actions $actions `
            -Permissions @($result.Items)
    ).Count -eq 0
}

function Get-RiseIdentity {
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $Name
    )

    return Get-RiseBootstrapAz -Arguments @(
        'identity', 'show',
        '--resource-group', $ResourceGroup,
        '--name', $Name,
        '--output', 'json'
    )
}

function Get-RiseExistingAssignmentName {
    param(
        [AllowNull()]
        [string] $Text
    )

    # Measured: az rest answers an assignment that already exists with
    #   ERROR: Conflict({"error":{"code":"RoleAssignmentExists","message":
    #   "The role assignment already exists. The ID of the existing role
    #   assignment is <32 hex digits>."}})
    # The status (Conflict), the code and the complete ID must all be there.
    # Anything else proves nothing and counts as no answer. The ID is returned
    # without dashes and in lower case.
    if ([string]::IsNullOrWhiteSpace($Text)) {
        return $null
    }
    $body = [regex]::Match($Text, 'Conflict\((\{.*\})\)')
    if (-not $body.Success) {
        return $null
    }
    $errorObject = $null
    try {
        $errorObject = Get-RiseObjectValue `
            -InputObject ($body.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop) `
            -Name 'error' `
            -Default $null
    }
    catch {
        return $null
    }
    if ([string] (
            Get-RiseObjectValue `
                -InputObject $errorObject `
                -Name 'code' `
                -Default ''
        ) -cne 'RoleAssignmentExists') {
        return $null
    }
    $match = [regex]::Match(
        [string] (
            Get-RiseObjectValue `
                -InputObject $errorObject `
                -Name 'message' `
                -Default ''
        ),
        '(?i)^The role assignment already exists\. The ID of the existing role assignment is ([0-9a-f]{32}|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\.?\s*$')
    if ($match.Success) {
        return $match.Groups[1].Value.Replace('-', '').ToLowerInvariant()
    }
    return $null
}

function Assert-RiseDelegatedResponse {
    param(
        [AllowNull()]
        [string] $Output,

        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [string] $PrincipalId,

        [Parameter(Mandatory)]
        [string] $Scope,

        [Parameter(Mandatory)]
        [string] $RoleDefinitionId,

        [Parameter(Mandatory)]
        [string] $DelegatedId
    )

    $response = $null
    try {
        $response = $Output | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw 'Het antwoord op de roltoewijzing is geen geldige JSON. De installatie stopt.'
    }
    $properties = Get-RiseObjectValue `
        -InputObject $response `
        -Name 'properties' `
        -Default $null
    $valid = $null -ne $properties -and
        [string] (
            Get-RiseObjectValue `
                -InputObject $response `
                -Name 'name' `
                -Default ''
        ) -ieq $Name -and
        [string] (
            Get-RiseObjectValue `
                -InputObject $properties `
                -Name 'principalId' `
                -Default ''
        ) -ieq $PrincipalId -and
        [string] (
            Get-RiseObjectValue `
                -InputObject $properties `
                -Name 'scope' `
                -Default ''
        ) -ieq $Scope -and
        [string] (
            Get-RiseObjectValue `
                -InputObject $properties `
                -Name 'roleDefinitionId' `
                -Default ''
        ) -ieq $RoleDefinitionId -and
        [string] (
            Get-RiseObjectValue `
                -InputObject $properties `
                -Name 'delegatedManagedIdentityResourceId' `
                -Default ''
        ) -ieq $DelegatedId
    if (-not $valid) {
        throw 'Het antwoord op de roltoewijzing komt niet overeen met rol, principal, scope en Lighthouse-koppeling. De installatie stopt.'
    }
}

# A confirmation belongs to one grant: the item, its role, its scope and the
# principal that the request named. A new principal under the same name is no
# confirmed grant.
function Get-RiseDelegatedKey {
    param(
        [Parameter(Mandatory)]
        [string] $Identifier,

        [Parameter(Mandatory)]
        [string] $Role,

        [AllowEmptyString()]
        [string] $Scope,

        [AllowEmptyString()]
        [string] $PrincipalId
    )

    return "$Identifier|$Role|$Scope|$PrincipalId".ToLowerInvariant()
}

function Set-RiseUnconfirmedAssignment {
    param(
        [Parameter(Mandatory)]
        [object] $Item,

        [Parameter(Mandatory)]
        [ValidateSet('Foreign', 'ProbeCreated')]
        [string] $Reason
    )

    $script:UnconfirmedDelegated[[string] $Item.Identifier] = if (
        $Reason -eq 'Foreign'
    ) {
        'Voor dezelfde rol, principal en scope bestaat al een toewijzing onder een andere naam. Het script kan haar vanuit de beherende tenant niet lezen en neemt haar niet over. Controleer in de tenant van het subscription bij Toegangsbeheer (IAM) of het de gewone toewijzing is, zonder voorwaarde. Maak daarna een nieuwe dry run.'
    }
    else {
        'De eerste aanvraag is niet bewaard: de controle-aanvraag heeft de toewijzing zelf gemaakt. Voer het script opnieuw uit; Azure bevestigt haar dan met RoleAssignmentExists.'
    }
}

function Invoke-RiseDelegatedAssignment {
    param(
        [Parameter(Mandatory)]
        [object] $Item,

        [Parameter(Mandatory)]
        [string] $PrincipalId,

        [Parameter(Mandatory)]
        [string] $Scope,

        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [string] $RoleDefinitionId
    )

    # Measured in the test subscription: Azure stores an assignment that has
    # delegatedManagedIdentityResourceId, but the managing tenant can neither
    # get it by name nor list it, and checkAccess does not show it. A second
    # request with another name for the same role, principal and scope is
    # answered with RoleAssignmentExists. That answer is the only readback
    # here. Whether the identity can then work is for the first pipeline run
    # to show.
    $delegatedId = [string] $Item.Payload.DelegatedIdentityResourceId
    if ([string]::IsNullOrWhiteSpace($delegatedId)) {
        throw 'De identiteit voor de Lighthouse-koppeling ontbreekt. De installatie stopt.'
    }
    $body = [ordered]@{
        properties = [ordered]@{
            roleDefinitionId = $RoleDefinitionId
            principalId = $PrincipalId
            principalType = 'ServicePrincipal'
            description =
                'RISE-OWNED: deterministic scoped Lighthouse assignment'
            delegatedManagedIdentityResourceId = $delegatedId
        }
    } | ConvertTo-Json -Depth 10 -Compress
    $baseUrl =
        "https://management.azure.com$Scope/providers/Microsoft.Authorization/roleAssignments"
    $probeName = Get-RiseDeterministicGuid `
        -Value "$Scope|$($Item.Payload.Role)|$PrincipalId|probe"
    # Only an assignment under one of these two names is this script's own.
    $ownNames = @(
        $Name.Replace('-', '').ToLowerInvariant(),
        $probeName.Replace('-', '').ToLowerInvariant()
    )
    $key = Get-RiseDelegatedKey `
        -Identifier ([string] $Item.Identifier) `
        -Role ([string] $Item.Payload.Role) `
        -Scope $Scope `
        -PrincipalId $PrincipalId
    $put = Invoke-RiseAz `
        -Arguments @(
            'rest',
            '--method', 'put',
            '--url', "$baseUrl/${Name}?api-version=2022-04-01",
            '--body', (New-RiseJsonArgument -Json $body),
            '--headers', 'If-None-Match=*',
            '--output', 'json'
        ) `
        -SubscriptionId $SubscriptionId `
        -TimeoutSeconds 120 `
        -AllowFailure
    if ($put.Success) {
        Assert-RiseDelegatedResponse `
            -Output $put.Output `
            -Name $Name `
            -PrincipalId $PrincipalId `
            -Scope $Scope `
            -RoleDefinitionId $RoleDefinitionId `
            -DelegatedId $delegatedId
    }
    else {
        $existing = Get-RiseExistingAssignmentName -Text $put.FailureText
        if ($null -eq $existing) {
            throw 'De roltoewijzing via Lighthouse is geblokkeerd of niet aangemaakt.'
        }
        if ($existing -in $ownNames) {
            # An earlier run of this script made the assignment.
            $script:ConfirmedDelegated.Add($key)
        }
        else {
            Set-RiseUnconfirmedAssignment -Item $Item -Reason 'Foreign'
        }
        return
    }

    $probe = Invoke-RiseAz `
        -Arguments @(
            'rest',
            '--method', 'put',
            '--url', "$baseUrl/${probeName}?api-version=2022-04-01",
            '--body', (New-RiseJsonArgument -Json $body),
            '--output', 'json'
        ) `
        -SubscriptionId $SubscriptionId `
        -TimeoutSeconds 120 `
        -AllowFailure
    if ($probe.Success) {
        # A second request that succeeds shows that the first one was not
        # stored. It created an assignment itself, which is a separate change:
        # the response is checked, and the item stays open until a run sees
        # Azure refuse a request for the grant that this script made.
        Assert-RiseDelegatedResponse `
            -Output $probe.Output `
            -Name $probeName `
            -PrincipalId $PrincipalId `
            -Scope $Scope `
            -RoleDefinitionId $RoleDefinitionId `
            -DelegatedId $delegatedId
        Set-RiseUnconfirmedAssignment -Item $Item -Reason 'ProbeCreated'
        return
    }
    $existing = Get-RiseExistingAssignmentName -Text $probe.FailureText
    if ($null -eq $existing) {
        throw 'Het script kan niet bevestigen dat de roltoewijzing via Lighthouse bestaat. De installatie stopt. De roltoewijzing kan al bestaan.'
    }
    if ($existing -in $ownNames) {
        $script:ConfirmedDelegated.Add($key)
        return
    }
    Set-RiseUnconfirmedAssignment -Item $Item -Reason 'Foreign'
}

function Invoke-RisePlannedAssignment {
    param(
        [Parameter(Mandatory)]
        [object] $Item,

        [Parameter(Mandatory)]
        [string] $PrincipalId
    )

    $scope = [string] $Item.Payload.Scope
    $name = Get-RiseDeterministicGuid `
        -Value "$scope|$($Item.Payload.Role)|$PrincipalId"
    $assignmentResultBefore = Get-RiseBootstrapAz -Arguments @(
        'role', 'assignment', 'list',
        '--scope', $scope,
        '--output', 'json'
    ) -AllowFailure
    $assignmentListBefore = Test-RiseJsonList `
        -JsonKind $assignmentResultBefore.JsonKind `
        -Data $assignmentResultBefore.Data `
        -RequiredProperties @(
            'scope',
            'principalId',
            'roleDefinitionId'
        ) `
        -NoScopeValidation
    if (-not $assignmentResultBefore.Success -or
        -not $assignmentListBefore.Success) {
        throw 'De exacte roltoewijzing kan vlak vóór het aanmaken niet betrouwbaar worden gelezen.'
    }
    $existingExact = @(
        $assignmentListBefore.Items | Where-Object {
            [string] (
                Get-RiseObjectValue `
                    -InputObject $_ `
                    -Name 'name' `
                    -Default ''
            ) -ieq $name
        }
    )
    if ($existingExact.Count -gt 0) {
        throw 'De geplande roltoewijzing bestaat inmiddels. Bestaande objecten worden niet overschreven.'
    }
    $roleResult = Get-RiseBootstrapAz -Arguments @(
        'role', 'definition', 'list',
        '--name', $Item.Payload.Role,
        '--output', 'json'
    )
    $roleList = Test-RiseJsonList `
        -JsonKind $roleResult.JsonKind `
        -Data $roleResult.Data `
        -ScopePrefix $script:SubscriptionScope
    $roles = @(
        $roleList.Items |
            Where-Object {
                [string] (
                    Get-RiseObjectValue `
                        -InputObject $_ `
                        -Name 'roleName' `
                        -Default ''
                ) -ieq $Item.Payload.Role
            }
    )
    if (-not $roleResult.Success -or
        -not $roleList.Success -or
        $roles.Count -ne 1) {
        throw 'De bedoelde rol kon niet eenduidig worden vastgesteld. De installatie stopt.'
    }
    $roleDefinitionId = [string] (
        Get-RiseObjectValue `
            -InputObject $roles[0] `
            -Name 'id' `
            -Default ''
    )
    if ([string]::IsNullOrWhiteSpace($roleDefinitionId)) {
        throw 'De volledige roleDefinitionId ontbreekt.'
    }
    if ([string] $Item.Action -ne 'create') {
        throw 'Dit script maakt alleen een roltoewijzing die het plan als "maken" markeert.'
    }
    if ($script:LighthouseRoute -eq 'Delegated') {
        Invoke-RiseDelegatedAssignment `
            -Item $Item `
            -PrincipalId $PrincipalId `
            -Scope $scope `
            -Name $name `
            -RoleDefinitionId $roleDefinitionId
        return $null
    }
    Invoke-RiseAz `
        -Arguments @(
            'role', 'assignment', 'create',
            '--name', $name,
            '--role', $Item.Payload.Role,
            '--scope', $scope,
            '--assignee-object-id', $PrincipalId,
            '--assignee-principal-type', 'ServicePrincipal',
            '--description',
            'RISE-OWNED: deterministic scoped assignment',
            '--output', 'json'
        ) `
        -SubscriptionId $SubscriptionId `
        -TimeoutSeconds 120 |
        Out-Null

    $assignmentResult = Get-RiseBootstrapAz -Arguments @(
        'role', 'assignment', 'list',
        '--scope', $scope,
        '--output', 'json'
    ) -AllowFailure
    $assignmentList = Test-RiseJsonList `
        -JsonKind $assignmentResult.JsonKind `
        -Data $assignmentResult.Data `
        -RequiredProperties @(
            'scope',
            'principalId',
            'roleDefinitionId'
        ) `
        -NoScopeValidation
    $assignment = @(
        $assignmentList.Items |
            Where-Object {
                [string] (
                    Get-RiseObjectValue `
                        -InputObject $_ `
                        -Name 'name' `
                        -Default ''
                ) -ieq $name
            }
    ) | Select-Object -First 1
    if (-not $assignmentResult.Success -or
        -not $assignmentList.Success -or
        $null -eq $assignment) {
        throw 'Het script kan niet controleren of de roltoewijzing correct is aangemaakt. De installatie stopt. De roltoewijzing kan al bestaan.'
    }
    if (-not [string]::IsNullOrWhiteSpace([string] (
            Get-RiseObjectValue `
                -InputObject $assignment `
                -Name 'delegatedManagedIdentityResourceId' `
                -Default ''))) {
        throw 'De teruggelezen roltoewijzing heeft een onverwachte Lighthouse-koppeling. De installatie stopt.'
    }
    $expectedId = (
        "$scope/providers/Microsoft.Authorization/" +
        "roleAssignments/$name"
    )
    $validReadback =
        [string] (
            Get-RiseObjectValue `
                -InputObject $assignment `
                -Name 'id' `
                -Default ''
        ) -ieq $expectedId -and
        [string] (
            Get-RiseObjectValue `
                -InputObject $assignment `
                -Name 'roleDefinitionName' `
                -Default ''
        ) -ieq $Item.Payload.Role -and
        [string] (
            Get-RiseObjectValue `
                -InputObject $assignment `
                -Name 'principalId' `
                -Default ''
        ) -ieq $PrincipalId -and
        [string] (
            Get-RiseObjectValue `
                -InputObject $assignment `
                -Name 'principalType' `
                -Default ''
        ) -ieq 'ServicePrincipal' -and
        [string] (
            Get-RiseObjectValue `
                -InputObject $assignment `
                -Name 'scope' `
                -Default ''
        ) -ieq $scope
    if (-not $validReadback) {
        throw 'De teruggelezen roltoewijzing komt niet exact overeen met scope, rol, principal en type.'
    }
    return $assignment
}

function Wait-RisePolicyDefinition {
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [ValidateRange(5, 600)]
        [int] $TimeoutSeconds = 120
    )

    $deadline = [DateTimeOffset]::UtcNow.AddSeconds($TimeoutSeconds)
    do {
        $show = Invoke-RiseAz `
            -Arguments @(
                'policy', 'definition', 'show',
                '--name', $Name,
                '--output', 'json'
            ) `
            -SubscriptionId $SubscriptionId `
            -TimeoutSeconds 60 `
            -AllowFailure
        if ($show.Success) {
            $definition = $null
            try {
                $definition = $show.Output | ConvertFrom-Json -ErrorAction Stop
            }
            catch {
                $definition = $null
            }
            if ($null -ne $definition -and [string] (
                    Get-RiseObjectValue `
                        -InputObject $definition `
                        -Name 'name' `
                        -Default ''
                ) -ieq $Name) {
                return $true
            }
        }
        Start-Sleep -Seconds 5
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    return $false
}

function Invoke-RisePlannedLock {
    param(
        [Parameter(Mandatory)]
        [object] $Item,

        [Parameter(Mandatory)]
        [string] $Notes,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[string]] $Created
    )

    if (-not (Test-RiseBootstrapPermission -Item $Item)) {
        # Through Azure Lighthouse the rights of the managing tenant for a lock
        # are often not there; a person in the tenant of the subscription makes
        # the lock then.
        if ($script:LighthouseRoute -eq 'Delegated') {
            $script:DeferredSteps.Add("lock $($Item.Payload.Name)")
            return
        }
        throw 'De rechten om de lock aan te maken zijn niet bevestigd. De installatie stopt.'
    }
    $result = Invoke-RiseAz `
        -Arguments @(
            'lock', 'create',
            '--name', $Item.Payload.Name,
            '--resource-group', $Item.Payload.ResourceGroup,
            '--lock-type', $Item.Payload.Level,
            '--notes', $Notes
        ) `
        -SubscriptionId $SubscriptionId `
        -AllowFailure
    if ($result.Success) {
        $Created.Add("lock $($Item.Payload.Name)")
        return
    }
    # Azure Lighthouse does not support Microsoft.Authorization writes such as
    # a lock from the managing tenant. In that route an authorization failure
    # is no reason to stop: the lock stays in the plan as "maken", and a person
    # in the tenant of the subscription makes it.
    if ($script:LighthouseRoute -eq 'Delegated' -and
        $result.AuthorizationFailure) {
        $script:DeferredSteps.Add("lock $($Item.Payload.Name)")
        return
    }
    throw 'De lock kon niet worden gemaakt. De installatie stopt.'
}

function Wait-RiseProvider {
    param(
        [Parameter(Mandatory)]
        [string] $Namespace,

        [Parameter(Mandatory)]
        [DateTimeOffset] $Deadline
    )

    do {
        $remainingSeconds = [int] [Math]::Ceiling(
            ($Deadline - [DateTimeOffset]::UtcNow).TotalSeconds)
        if ($remainingSeconds -le 0) {
            return [pscustomobject]@{
                Complete = $false
                State = 'TimeExpired'
            }
        }
        $callTimeout = [Math]::Min(120, $remainingSeconds)
        $result = Invoke-RiseAz -Arguments @(
            'provider', 'show',
            '--namespace', $Namespace,
            '--query', 'registrationState',
            '--output', 'tsv'
        ) `
            -SubscriptionId $SubscriptionId `
            -AllowFailure `
            -TimeoutSeconds $callTimeout
        $state = if ($result.Success) {
            [string] $result.Output
        }
        else {
            [string] $result.Output
        }
        if ($state -ieq 'Registered') {
            return [pscustomobject]@{
                Complete = $true
                State = $state
            }
        }
        if ([DateTimeOffset]::UtcNow -ge $Deadline) {
            return [pscustomobject]@{
                Complete = $false
                State = if ($state) { $state } else { 'Onbekend' }
            }
        }
        Start-Sleep -Seconds (
            [Math]::Min(
                10,
                [Math]::Max(1, $remainingSeconds)
            )
        )
    }
    while ($true)
}

function Assert-RiseProviderDeadline {
    param(
        [Parameter(Mandatory)]
        [DateTimeOffset] $Deadline
    )

    $remainingSeconds = [int] [Math]::Ceiling(
        ($Deadline - [DateTimeOffset]::UtcNow).TotalSeconds)
    if ($remainingSeconds -le 0) {
        throw 'De gezamenlijke providerdeadline is verstreken. Er wordt geen volgende providerlezing of -registratie gestart.'
    }
    return $remainingSeconds
}

function Invoke-RiseProviderRegistration {
    param(
        [Parameter(Mandatory)]
        [object] $Item,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[string]] $Created
    )

    # The deadline is shared by the registrations of one phase and starts at
    # the first one. A provider that an earlier phase handled is not visited
    # again.
    if ($script:HandledProviders.Contains([string] $Item.Payload.Namespace)) {
        return
    }
    if ($null -eq $script:ProviderDeadline) {
        $script:ProviderDeadline =
            [DateTimeOffset]::UtcNow.AddMinutes($ProviderTimeoutMinutes)
    }
    $remainingSeconds = Assert-RiseProviderDeadline `
        -Deadline $script:ProviderDeadline
    $providerBefore = Invoke-RiseAz `
        -Arguments @(
            'provider', 'show',
            '--namespace', $Item.Payload.Namespace,
            '--query', 'registrationState',
            '--output', 'tsv'
        ) `
        -SubscriptionId $SubscriptionId `
        -AllowFailure `
        -TimeoutSeconds ([Math]::Min(120, $remainingSeconds))
    $stateBefore = [string] $providerBefore.Output
    if (-not $providerBefore.Success -or $stateBefore -notin @(
            'NotRegistered',
            'Registering',
            'Registered'
        )) {
        throw 'De providerstatus is vlak vóór registratie veranderd of onbekend; registratie wordt geblokkeerd.'
    }
    if ($stateBefore -ieq 'Registered') {
        # Registered since the plan was made, for instance by the CLI itself.
        [void] $script:HandledProviders.Add([string] $Item.Payload.Namespace)
        return
    }
    if ($stateBefore -ieq 'NotRegistered') {
        if (-not (Test-RiseBootstrapPermission -Item $Item)) {
            throw 'De rechten om de provider te registreren zijn niet bevestigd. De installatie stopt. Controleer de rechten en maak een nieuwe dry run.'
        }
        $remainingSeconds = Assert-RiseProviderDeadline `
            -Deadline $script:ProviderDeadline
        Invoke-RiseAz `
            -Arguments @(
                'provider', 'register',
                '--namespace', $Item.Payload.Namespace
            ) `
            -SubscriptionId $SubscriptionId `
            -TimeoutSeconds ([Math]::Min(120, $remainingSeconds)) |
            Out-Null
    }
    $providerState = Wait-RiseProvider `
        -Namespace $Item.Payload.Namespace `
        -Deadline $script:ProviderDeadline
    if (-not $providerState.Complete) {
        "De registratie van provider $($Item.Payload.Namespace) is niet afgerond. Status: $($providerState.State). De installatie stopt. Laat de providerregistratie controleren." |
            Out-Host
        throw "Providerregistratie duurde te lang."
    }
    $Created.Add("provider $($Item.Payload.Namespace)")
    [void] $script:HandledProviders.Add([string] $Item.Payload.Namespace)
}

function New-RiseBudgetBody {
    param(
        [Parameter(Mandatory)]
        [string] $ContactEmail
    )

    return [ordered]@{
        properties = [ordered]@{
            category = 'Cost'
            amount = 100
            timeGrain = 'Monthly'
            timePeriod = [ordered]@{
                startDate = [DateTime]::UtcNow.Date.ToString(
                    'yyyy-MM-ddT00:00:00Z',
                    [Globalization.CultureInfo]::InvariantCulture)
                endDate = '2099-12-31T00:00:00Z'
            }
            notifications = [ordered]@{
                'rise-owned-actual-80' = [ordered]@{
                    enabled = $true
                    operator = 'GreaterThan'
                    threshold = 80
                    contactEmails = @($ContactEmail)
                    contactRoles = @()
                    contactGroups = @()
                    thresholdType = 'Actual'
                    locale = 'nl-nl'
                }
            }
        }
    } | ConvertTo-Json -Depth 12 -Compress
}

function Assert-RisePlannedTargetAbsent {
    param(
        [Parameter(Mandatory)]
        [object] $Item
    )

    $absent = $false
    switch ($Item.Type) {
        'ResourceGroup' {
            $state = Get-RiseBootstrapAz -Arguments @(
                'group', 'show',
                '--name', $Item.Payload.Name,
                '--output', 'json'
            ) -AllowFailure
            $absent = $state.NotFound
        }
        'ManagedIdentity' {
            $state = Get-RiseBootstrapAz -Arguments @(
                'identity', 'show',
                '--resource-group', $Item.Payload.ResourceGroup,
                '--name', $Item.Payload.Name,
                '--output', 'json'
            ) -AllowFailure
            $absent = $state.NotFound
        }
        'FederatedCredential' {
            $state = Get-RiseBootstrapAz -Arguments @(
                'identity', 'federated-credential', 'show',
                '--identity-name', $script:ProofIdentityName,
                '--resource-group', $script:IdentityResourceGroup,
                '--name', $script:FederatedCredentialName,
                '--output', 'json'
            ) -AllowFailure
            $absent = $state.NotFound
        }
        'Lock' {
            $state = Get-RiseLockState `
                -ResourceGroup $Item.Payload.ResourceGroup `
                -Name $Item.Payload.Name
            $absent = $state.Success -and @($state.Items).Count -eq 0
        }
        'RoleDefinition' {
            $state = Get-RiseBootstrapAz -Arguments @(
                'role', 'definition', 'list',
                '--custom-role-only', 'true',
                '--output', 'json'
            ) -AllowFailure
            $list = Test-RiseJsonList `
                -JsonKind $state.JsonKind `
                -Data $state.Data `
                -ScopePrefix $script:SubscriptionScope
            $matches = @($list.Items | Where-Object {
                [string] (
                    Get-RiseObjectValue `
                        -InputObject $_ `
                        -Name 'roleName' `
                        -Default ''
                ) -ieq $Item.Identifier
            })
            $absent = $state.Success -and $list.Success -and
                $matches.Count -eq 0
        }
        'PolicyDefinition' {
            $state = Get-RiseBootstrapAz -Arguments @(
                'policy', 'definition', 'list',
                '--query', "[?policyType=='Custom']",
                '--output', 'json'
            ) -AllowFailure
            $list = Test-RiseJsonList `
                -JsonKind $state.JsonKind `
                -Data (Remove-RiseInheritedScopeItems `
                    -Data $state.Data `
                    -KeepName $Item.Identifier) `
                -ScopePrefix $script:SubscriptionScope
            $matches = @($list.Items | Where-Object {
                [string] (
                    Get-RiseObjectValue `
                        -InputObject $_ `
                        -Name 'name' `
                        -Default ''
                ) -ieq $Item.Identifier
            })
            $absent = $state.Success -and $list.Success -and
                $matches.Count -eq 0
        }
        'PolicyAssignment' {
            $state = Get-RiseBootstrapAz -Arguments @(
                'policy', 'assignment', 'list',
                '--output', 'json'
            ) -AllowFailure
            $list = Test-RiseJsonList `
                -JsonKind $state.JsonKind `
                -Data $state.Data `
                -ScopePrefix $script:SubscriptionScope
            $matches = @($list.Items | Where-Object {
                [string] (
                    Get-RiseObjectValue `
                        -InputObject $_ `
                        -Name 'name' `
                        -Default ''
                ) -ieq $Item.Identifier
            })
            $absent = $state.Success -and $list.Success -and
                $matches.Count -eq 0
        }
        'Budget' {
            $state = Get-RiseBootstrapAz -Arguments @(
                'consumption', 'budget', 'list',
                '--output', 'json'
            ) -AllowFailure
            $list = Test-RiseJsonList `
                -JsonKind $state.JsonKind `
                -Data $state.Data `
                -ScopePrefix $script:SubscriptionScope
            $matches = @($list.Items | Where-Object {
                [string] (
                    Get-RiseObjectValue `
                        -InputObject $_ `
                        -Name 'name' `
                        -Default ''
                ) -ieq $Item.Identifier
            })
            $absent = $state.Success -and $list.Success -and
                $matches.Count -eq 0
        }
        default {
            return
        }
    }
    if (-not $absent) {
        throw 'Het geplande doel bestaat inmiddels of de afwezigheid is niet aantoonbaar. De stap is geblokkeerd.'
    }
}

function Invoke-RiseBootstrapPlan {
    param(
        [Parameter(Mandatory)]
        [object] $Plan,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[string]] $Created
    )

    $environmentItem = @(
        $Plan.PlanItems |
            Where-Object { $_.Type -eq 'GitHubEnvironment' }
    ) | Select-Object -First 1
    if ($environmentItem.Action -eq 'create') {
        $environmentBefore = Get-RiseBootstrapGh `
            -Path $environmentItem.Payload.Path
        if (-not $environmentBefore.NotFound) {
            throw 'De GitHub-environment bestaat inmiddels of de afwezigheid is niet aantoonbaar. De stap is geblokkeerd.'
        }
        Invoke-RiseGh `
            -Arguments @(
                'api',
                '--method', 'PUT',
                $environmentItem.Payload.Path,
                '--input', '-'
            ) `
            -InputText (Get-RiseEnvironmentBody -OwnerId $Plan.OwnerId) |
            Out-Null
        $Created.Add('GitHub environment azure-proof')
    }
    foreach ($branch in @(
        $Plan.PlanItems |
            Where-Object {
                $_.Type -eq 'GitHubBranchPolicy' -and
                $_.Action -eq 'create'
            } |
            Sort-Object Identifier
    )) {
        $branchesBefore = Get-RiseBootstrapPaginatedGh `
            -Path $branch.Payload.Path
        if (-not $branchesBefore.Success) {
            throw 'De branchregels konden vlak vóór het aanmaken niet worden gelezen.'
        }
        if (@($branchesBefore.Data | Where-Object {
            [string] (
                Get-RiseObjectValue `
                    -InputObject $_ `
                    -Name 'name' `
                    -Default ''
            ) -ieq 'main'
        }).Count -gt 0) {
            throw 'De geplande branchregel bestaat inmiddels. Bestaande objecten worden niet gewijzigd.'
        }
        Invoke-RiseGh `
            -Arguments @(
                'api',
                '--method', 'POST',
                $branch.Payload.Path,
                '--input', '-'
            ) `
            -InputText '{"name":"main"}' |
            Out-Null
    }
    $verifiedEnvironment = Get-RiseBootstrapGh `
        -Path $environmentItem.Payload.Path
    $verifiedBranches = Get-RiseBootstrapPaginatedGh `
        -Path "$($environmentItem.Payload.Path)/deployment-branch-policies"
    if (-not $verifiedEnvironment.Success -or
        -not (
                Test-RiseGitHubEnvironment `
                    -Environment $verifiedEnvironment.Data `
                    -OwnerId $Plan.OwnerId
        ) -or
        -not $verifiedBranches.Success -or
        -not (
                Test-RiseBranchPolicies `
                    -Policies @($verifiedBranches.Data)
        )) {
        throw 'De beschermingsregels van de GitHub-environment konden na het opslaan niet worden bevestigd. De installatie stopt.'
    }
    $bypassProperty =
        $verifiedEnvironment.Data.PSObject.Properties[
                'can_admins_bypass'
        ]
    if ($null -eq $bypassProperty) {
        'Restrisico: het script kan niet controleren of beheerders de goedkeuringsregels kunnen omzeilen. De installatie gaat ondanks dit risico verder.' |
                Out-Host
    }

    foreach ($group in @(
        $Plan.PlanItems |
            Where-Object {
                $_.Type -eq 'ResourceGroup' -and
                $_.Identifier -eq $script:IdentityResourceGroup -and
                $_.Action -eq 'create'
            } |
            Sort-Object @{
                Expression = {
                    if ($_.Identifier -eq $script:IdentityResourceGroup) {
                        0
                    }
                    else {
                        1
                    }
                }
            }
    )) {
        Assert-RisePlannedTargetAbsent -Item $group
        if (-not (Test-RiseBootstrapPermission -Item $group)) {
            throw 'De rechten om de resource group aan te maken zijn niet bevestigd. De installatie stopt.'
        }
        Invoke-RiseAz `
            -Arguments @(
                'group', 'create',
                '--name', $group.Payload.Name,
                '--location', $group.Payload.Location,
                '--tags', 'rise-owner=rise', 'workload=rise',
                '--output', 'json'
            ) `
            -SubscriptionId $SubscriptionId |
            Out-Null
        $Created.Add("resource group $($group.Identifier)")
    }

    # Identities need Microsoft.ManagedIdentity, so that provider is registered
    # before the first identity is made.
    foreach ($identityProvider in @(
        $Plan.PlanItems |
            Where-Object {
                $_.Type -eq 'Provider' -and
                $_.Action -eq 'register' -and
                $_.Payload.Namespace -eq 'Microsoft.ManagedIdentity'
            }
    )) {
        Invoke-RiseProviderRegistration `
            -Item $identityProvider `
            -Created $Created
    }
    # The deadline of the later registrations starts when they start, not when
    # the work in between starts.
    $script:ProviderDeadline = $null

    $proofIdentityItem = @(
        $Plan.PlanItems |
            Where-Object {
                $_.Type -eq 'ManagedIdentity' -and
                $_.Identifier -eq $script:ProofIdentityName
            }
    ) | Select-Object -First 1
    if ($proofIdentityItem.Action -eq 'create') {
        Assert-RisePlannedTargetAbsent -Item $proofIdentityItem
        if (-not (
            Test-RiseBootstrapPermission -Item $proofIdentityItem
        )) {
            throw 'De rechten om de proof-identiteit aan te maken zijn niet bevestigd. De installatie stopt.'
        }
        Invoke-RiseAz `
            -Arguments @(
                'identity', 'create',
                '--resource-group',
                $proofIdentityItem.Payload.ResourceGroup,
                '--name', $proofIdentityItem.Payload.Name,
                '--location', 'westeurope',
                '--tags', 'rise-owner=rise', 'workload=rise',
                '--output', 'json'
            ) `
            -SubscriptionId $SubscriptionId |
            Out-Null
        $Created.Add("identiteit $script:ProofIdentityName")
    }

    $credentialItem = @(
        $Plan.PlanItems |
            Where-Object { $_.Type -eq 'FederatedCredential' }
    ) | Select-Object -First 1
    if ($credentialItem.Action -eq 'create') {
        Assert-RisePlannedTargetAbsent -Item $credentialItem
        if (-not (
            Test-RiseBootstrapPermission -Item $credentialItem
        )) {
            throw 'De rechten om de federated identity credential aan te maken zijn niet bevestigd. De installatie stopt.'
        }
        Invoke-RiseAz `
            -Arguments @(
                'identity', 'federated-credential', 'create',
                '--identity-name', $script:ProofIdentityName,
                '--resource-group', $script:IdentityResourceGroup,
                '--name', $script:FederatedCredentialName,
                '--issuer', $credentialItem.Payload.Issuer,
                '--subject', $credentialItem.Payload.Subject,
                '--audiences',
                ($credentialItem.Payload.Audiences -join ' '),
                '--output', 'json'
            ) `
            -SubscriptionId $SubscriptionId |
            Out-Null
        $Created.Add(
            "federated identity credential $script:FederatedCredentialName")
    }

    $roleItems = @(
        $Plan.PlanItems |
            Where-Object {
                $_.Type -eq 'RoleDefinition' -and
                $_.Action -eq 'create'
            } |
            Sort-Object @{
                Expression = {
                    if ($_.Identifier -eq $script:ProofRoleName) {
                        0
                    }
                    else {
                        1
                    }
                }
            }
    )
    foreach ($roleItem in $roleItems) {
        Assert-RisePlannedTargetAbsent -Item $roleItem
        if (-not (Test-RiseBootstrapPermission -Item $roleItem)) {
            throw 'De rechten om de aangepaste rol aan te maken zijn niet bevestigd. De installatie stopt.'
        }
        $definition = ConvertTo-Json `
            -InputObject $roleItem.Payload.Definition `
            -Depth 15 `
            -Compress
        Invoke-RiseAz `
            -Arguments @(
                'role', 'definition', 'create',
                '--role-definition', (New-RiseJsonArgument -Json $definition),
                '--output', 'json'
            ) `
            -SubscriptionId $SubscriptionId |
            Out-Null
        $Created.Add("rol $($roleItem.Identifier)")
    }

    $proofIdentity = Get-RiseIdentity `
        -ResourceGroup $script:IdentityResourceGroup `
        -Name $script:ProofIdentityName
    $proofPrincipal = [string] (
        Get-RiseObjectValue `
            -InputObject $proofIdentity.Data `
            -Name 'principalId' `
            -Default '')
    $proofAssignment = @(
        $Plan.PlanItems |
            Where-Object {
                $_.Type -eq 'RoleAssignment' -and
                $_.Identifier -eq
                    "$script:ProofRoleName@$script:ProofIdentityName" -and
                $_.Action -eq 'create'
            }
    ) | Select-Object -First 1
    if ($null -ne $proofAssignment) {
        if (-not (
            Test-RiseBootstrapPermission -Item $proofAssignment
        )) {
            throw 'De rechten om de proof-roltoewijzing aan te maken zijn niet bevestigd. De installatie stopt.'
        }
        $proofAssignment.Payload.DelegatedIdentityResourceId = [string] (
            Get-RiseObjectValue `
                -InputObject $proofIdentity.Data `
                -Name 'id' `
                -Default ''
        )
        Invoke-RisePlannedAssignment `
            -Item $proofAssignment `
            -PrincipalId $proofPrincipal |
            Out-Null
        $Created.Add("roltoewijzing $script:ProofRoleName")
    }

    $identityLock = @(
        $Plan.PlanItems |
            Where-Object {
                $_.Type -eq 'Lock' -and
                $_.Payload.Name -eq 'lock-rise-identity'
            }
    ) | Select-Object -First 1
    if ($identityLock.Action -eq 'create') {
        Assert-RisePlannedTargetAbsent -Item $identityLock
        Invoke-RisePlannedLock `
            -Item $identityLock `
            -Notes 'RISE-OWNED identity protection' `
            -Created $Created
    }

    $policyDefinitionItem = @(
        $Plan.PlanItems |
            Where-Object { $_.Type -eq 'PolicyDefinition' }
    ) | Select-Object -First 1
    if ($policyDefinitionItem.Action -eq 'create') {
        Assert-RisePlannedTargetAbsent -Item $policyDefinitionItem
        if (-not (
            Test-RiseBootstrapPermission -Item $policyDefinitionItem
        )) {
            throw 'De rechten om de policy-definitie aan te maken zijn niet bevestigd. De installatie stopt.'
        }
        $definition = $policyDefinitionItem.Payload.Definition
        Invoke-RiseAz `
            -Arguments @(
                'policy', 'definition',
                'create',
                '--name', $script:PolicyDefinitionName,
                '--display-name', $definition.displayName,
                '--description', $definition.description,
                '--mode', $definition.mode,
                '--rules',
                (New-RiseJsonArgument -Json (ConvertTo-Json `
                    -InputObject $definition.policyRule `
                    -Depth 20 `
                    -Compress)),
                '--params',
                (New-RiseJsonArgument -Json (ConvertTo-Json `
                    -InputObject $definition.parameters `
                    -Depth 20 `
                    -Compress)),
                '--output', 'json'
            ) `
            -SubscriptionId $SubscriptionId |
            Out-Null
        $Created.Add('policy-definitie')
    }
    $policyAssignmentItem = @(
        $Plan.PlanItems |
            Where-Object { $_.Type -eq 'PolicyAssignment' }
    ) | Select-Object -First 1
    if ($policyAssignmentItem.Action -eq 'create') {
        Assert-RisePlannedTargetAbsent -Item $policyAssignmentItem
        if (-not (
            Test-RiseBootstrapPermission -Item $policyAssignmentItem
        )) {
            throw 'De rechten om de policy assignment aan te maken zijn niet bevestigd. De installatie stopt.'
        }
        # A policy definition is not always visible at once after it was made;
        # the CLI then fails to resolve it by name. Wait until it can be read
        # and name it by its full ID.
        if (-not (Wait-RisePolicyDefinition -Name $script:PolicyDefinitionName)) {
            throw 'De policy-definitie is na het aanmaken niet binnen de tijd leesbaar geworden. De installatie stopt.'
        }
        Invoke-RiseAz `
            -Arguments @(
                'policy', 'assignment', 'create',
                '--name', $script:PolicyAssignmentName,
                '--display-name', 'RISE Allowed locations',
                '--description',
                'RISE-OWNED: only RISE workload virtual machines in approved regions',
                '--policy',
                (
                    "$script:SubscriptionScope/providers/" +
                    'Microsoft.Authorization/policyDefinitions/' +
                    $script:PolicyDefinitionName
                ),
                '--scope', $script:SubscriptionScope,
                '--params',
                (New-RiseJsonArgument -Json (ConvertTo-Json `
                    -InputObject $policyAssignmentItem.Payload.Parameters `
                    -Depth 10 `
                    -Compress)),
                '--enforcement-mode', 'Default',
                '--output', 'json'
            ) `
            -SubscriptionId $SubscriptionId |
            Out-Null
        $Created.Add('policy assignment')
    }

    $aibGroupItem = @(
        $Plan.PlanItems |
            Where-Object {
                $_.Type -eq 'ResourceGroup' -and
                $_.Identifier -eq $script:ImageBuilderResourceGroup -and
                $_.Action -eq 'create'
            }
    ) | Select-Object -First 1
    if ($null -ne $aibGroupItem) {
        Assert-RisePlannedTargetAbsent -Item $aibGroupItem
        if (-not (Test-RiseBootstrapPermission -Item $aibGroupItem)) {
            throw 'De rechten om de Image Builder-resource group aan te maken zijn niet bevestigd. De installatie stopt.'
        }
        $groupVerb = 'create'
        $aibGroupArguments = @(
            'group', $groupVerb,
            '--name', $aibGroupItem.Payload.Name
        )
        if ($groupVerb -eq 'create') {
            $aibGroupArguments += @(
                '--location', $aibGroupItem.Payload.Location
            )
        }
        $aibGroupArguments += @(
            '--tags', 'rise-owner=rise', 'workload=rise',
            '--output', 'json'
        )
        Invoke-RiseAz `
            -Arguments $aibGroupArguments `
            -SubscriptionId $SubscriptionId |
            Out-Null
        $Created.Add("resource group $script:ImageBuilderResourceGroup")
    }

    $aibIdentityItem = @(
        $Plan.PlanItems |
            Where-Object {
                $_.Type -eq 'ManagedIdentity' -and
                $_.Identifier -eq $script:ImageBuilderIdentityName
            }
    ) | Select-Object -First 1
    if ($aibIdentityItem.Action -eq 'create') {
        Assert-RisePlannedTargetAbsent -Item $aibIdentityItem
        if (-not (
            Test-RiseBootstrapPermission -Item $aibIdentityItem
        )) {
            throw 'De rechten om de Image Builder-identiteit aan te maken zijn niet bevestigd. De installatie stopt.'
        }
        Invoke-RiseAz `
            -Arguments @(
                'identity', 'create',
                '--resource-group',
                $aibIdentityItem.Payload.ResourceGroup,
                '--name', $aibIdentityItem.Payload.Name,
                '--location', 'westeurope',
                '--tags', 'rise-owner=rise', 'workload=rise',
                '--output', 'json'
            ) `
            -SubscriptionId $SubscriptionId |
            Out-Null
        $Created.Add("identiteit $script:ImageBuilderIdentityName")
    }

    foreach ($chainGroupItem in @(
        $Plan.PlanItems |
            Where-Object {
                $_.Type -eq 'ResourceGroup' -and
                $_.Action -eq 'create' -and
                -not [string]::IsNullOrEmpty([string] (
                    Get-RiseObjectValue `
                        -InputObject $_.Payload `
                        -Name 'Purpose' `
                        -Default ''))
            } |
            Sort-Object Identifier
    )) {
        Assert-RisePlannedTargetAbsent -Item $chainGroupItem
        if (-not (Test-RiseBootstrapPermission -Item $chainGroupItem)) {
            throw 'De rechten om een resource group van de image-keten aan te maken zijn niet bevestigd. De installatie stopt.'
        }
        Invoke-RiseAz `
            -Arguments @(
                'group', 'create',
                '--name', $chainGroupItem.Payload.Name,
                '--location', $chainGroupItem.Payload.Location,
                '--tags', 'rise-owner=rise', 'workload=rise',
                "rise-purpose=$($chainGroupItem.Payload.Purpose)",
                '--output', 'json'
            ) `
            -SubscriptionId $SubscriptionId |
            Out-Null
        $Created.Add("resource group $($chainGroupItem.Payload.Name)")
    }

    $aibIdentity = Get-RiseIdentity `
        -ResourceGroup $script:ImageBuilderResourceGroup `
        -Name $script:ImageBuilderIdentityName
    $aibPrincipal = [string] (
        Get-RiseObjectValue `
            -InputObject $aibIdentity.Data `
            -Name 'principalId' `
            -Default '')
    $aibResourceId = [string] (
        Get-RiseObjectValue `
            -InputObject $aibIdentity.Data `
            -Name 'id' `
            -Default '')
    foreach ($assignment in @(
        $Plan.PlanItems |
            Where-Object {
                $_.Type -eq 'RoleAssignment' -and
                $_.Action -eq 'create' -and
                $_.Identifier -ne
                    "$script:ProofRoleName@$script:ProofIdentityName"
            } |
            Sort-Object Identifier
    )) {
        if (-not (Test-RiseBootstrapPermission -Item $assignment)) {
            throw 'De rechten om deze roltoewijzing aan te maken zijn niet bevestigd. De installatie stopt.'
        }
        $principal = if (
            $assignment.Payload.PrincipalName -eq
                $script:ImageBuilderIdentityName
        ) {
            $aibPrincipal
        }
        else {
            $proofPrincipal
        }
        if ($assignment.Payload.Role -eq 'Managed Identity Operator') {
            $assignment.Payload.Scope = $aibResourceId
        }
        $assignment.Payload.DelegatedIdentityResourceId = if (
            $assignment.Payload.PrincipalName -eq
                $script:ImageBuilderIdentityName
        ) {
            $aibResourceId
        }
        else {
            [string] (
                Get-RiseObjectValue `
                    -InputObject $proofIdentity.Data `
                    -Name 'id' `
                    -Default ''
            )
        }
        Invoke-RisePlannedAssignment `
            -Item $assignment `
            -PrincipalId $principal |
            Out-Null
        $Created.Add("roltoewijzing $($assignment.Payload.Role)")
    }

    $aibLock = @(
        $Plan.PlanItems |
            Where-Object {
                $_.Type -eq 'Lock' -and
                $_.Payload.Name -eq 'lock-rise-aib'
            }
    ) | Select-Object -First 1
    if ($aibLock.Action -eq 'create') {
        Assert-RisePlannedTargetAbsent -Item $aibLock
        Invoke-RisePlannedLock `
            -Item $aibLock `
            -Notes 'RISE-OWNED Image Builder identity protection' `
            -Created $Created
    }

    foreach ($chainLock in @(
        $Plan.PlanItems |
            Where-Object {
                $_.Type -eq 'Lock' -and
                $_.Action -eq 'create' -and
                -not [string]::IsNullOrEmpty([string] (
                    Get-RiseObjectValue `
                        -InputObject $_.Payload `
                        -Name 'Notes' `
                        -Default ''))
            } |
            Sort-Object Identifier
    )) {
        Assert-RisePlannedTargetAbsent -Item $chainLock
        Invoke-RisePlannedLock `
            -Item $chainLock `
            -Notes ([string] $chainLock.Payload.Notes) `
            -Created $Created
    }

    foreach ($provider in @(
        $Plan.PlanItems |
            Where-Object {
                $_.Type -eq 'Provider' -and $_.Action -eq 'register'
            } |
            Sort-Object Identifier
    )) {
        Invoke-RiseProviderRegistration -Item $provider -Created $Created
    }

    $currentProof = Get-RiseIdentity `
        -ResourceGroup $script:IdentityResourceGroup `
        -Name $script:ProofIdentityName
    $secretValues = [ordered]@{
        AZURE_CLIENT_ID = [string] (
            Get-RiseObjectValue `
                -InputObject $currentProof.Data `
                -Name 'clientId' `
                -Default '')
        AZURE_TENANT_ID = [string] (
            Get-RiseObjectValue `
                -InputObject $currentProof.Data `
                -Name 'tenantId' `
                -Default '')
        AZURE_SUBSCRIPTION_ID = $SubscriptionId
    }
    $secretItems = @(
        $Plan.PlanItems |
            Where-Object {
                $_.Type -eq 'GitHubSecret' -and $_.Action -eq 'set'
            }
    )
    if ($script:DeferredSteps.Contains('lock lock-rise-identity')) {
        # The lock protects the identity and its federated credential. Without
        # it the pipeline gets no secrets from this run.
        'De GitHub-secrets zijn niet gezet: de lock lock-rise-identity ontbreekt nog en beschermt de pipeline-identiteit. Maak de lock met de hand en voer het script daarna opnieuw uit.' |
            Out-Host
        $secretItems = @()
    }
    foreach ($secret in $secretItems) {
        Invoke-RiseGh `
            -Arguments @(
                'secret', 'set', $secret.Identifier,
                '--env', $script:EnvironmentName,
                '--repo', $GitHubRepository
            ) `
            -InputText ([string] $secretValues[$secret.Identifier]) |
            Out-Null
        $Created.Add("secret $($secret.Identifier)")
    }

    foreach ($budget in @(
        $Plan.PlanItems |
            Where-Object {
                $_.Type -eq 'Budget' -and $_.Action -eq 'create'
            }
    )) {
        Assert-RisePlannedTargetAbsent -Item $budget
        if (-not (Test-RiseBootstrapPermission -Item $budget)) {
            throw 'De rechten om het budget aan te maken zijn niet bevestigd. De installatie stopt.'
        }
        $body = New-RiseBudgetBody `
            -ContactEmail $budget.Payload.ContactEmail
        Invoke-RiseAz `
            -Arguments @(
                'rest',
                '--method', 'put',
                '--url',
                "${script:ArmSubscriptionUri}/providers/Microsoft.Consumption/budgets/$($budget.Identifier)?api-version=2024-08-01",
                '--body', (New-RiseJsonArgument -Json $body),
                '--headers', 'If-None-Match=*',
                '--output', 'json'
            ) `
            -SubscriptionId $SubscriptionId |
            Out-Null
        $Created.Add("budget $($budget.Identifier)")
    }
}

function Invoke-RiseBootstrapMain {
    if ($script:AllowedLocations.Count -lt 1 -or
        $script:AllowedLocations.Count -gt 100) {
        throw '-AllowedLocation moet 1 tot 100 regio''s noemen.'
    }
    $allowed = Assert-RiseAllowedSubscription `
        -SubscriptionId $SubscriptionId `
        -AllowedSubscriptionsFile $AllowedSubscriptionsFile
    $script:GitHubBinding = Assert-RiseGitHubRepository `
        -AllowedEntry $allowed `
        -GitHubRepository $GitHubRepository
    Assert-RiseExecutionParameters `
        -Execute:$Execute `
        -ConfirmPlanHash $ConfirmPlanHash
    if (-not [string]::IsNullOrWhiteSpace($PlanFile)) {
        $script:PlanFile = Assert-RiseNewPlanPath -Path $PlanFile
    }
    if (-not [string]::IsNullOrWhiteSpace($IdentityExceptionsFile)) {
        $IdentityExceptionsFile = Assert-RisePathOutsideRepository `
            -Path $IdentityExceptionsFile
        if (-not (
            Test-Path -LiteralPath $IdentityExceptionsFile -PathType Leaf
        )) {
            throw '-IdentityExceptionsFile bestaat niet.'
        }
        [void] (Get-RiseIdentityExceptions)
    }
    if (-not [string]::IsNullOrWhiteSpace($ImageChainFile)) {
        if (@($GalleryResourceGroup).Count -gt 0) {
            throw '-ImageChainFile en -GalleryResourceGroup sluiten elkaar uit: de keten noemt de gallery-groepen zelf.'
        }
        $ImageChainFile = Assert-RisePathOutsideRepository `
            -Path $ImageChainFile
        if (-not (
            Test-Path -LiteralPath $ImageChainFile -PathType Leaf
        )) {
            throw '-ImageChainFile bestaat niet.'
        }
        $script:ImageChain = Get-RiseImageChain
    }
    if ($GitHubRepository -notmatch '^[^/\s]+/[^/\s]+$') {
        throw '-GitHubRepository moet de vorm owner/repository hebben.'
    }
    Assert-RiseCommandAvailable -Name 'az'
    Assert-RiseCommandAvailable -Name 'gh'

    $subscription = Get-RiseBootstrapAz -Arguments @(
        'rest',
        '--method', 'get',
        '--url',
        "${script:ArmSubscriptionUri}?api-version=2022-12-01",
        '--output', 'json'
    )
    $target = Assert-RiseLiveSubscription `
        -SubscriptionId $SubscriptionId `
        -AllowedEntry $allowed `
        -LiveSubscription $subscription.Data
    $script:BootstrapTarget = $target
    $context = Get-RiseBootstrapContext -Target $target
    $firstPlan = Get-RiseBootstrapPlan
    $firstDocument = Get-RisePlanDocument `
        -PlanItems $firstPlan.PlanItems `
        -Context $context
    if (-not [string]::IsNullOrWhiteSpace($PlanFile)) {
        Write-RisePlanFile `
            -Path $script:PlanFile `
            -PlanItems $firstPlan.PlanItems `
            -PlanHash $firstDocument.Hash `
            -Context $context
    }
    if (-not $Execute) {
        Show-RisePlan `
            -PlanItems $firstPlan.PlanItems `
            -PlanHash $firstDocument.Hash
        'Dry run: er is niets gewijzigd in Azure of GitHub. Als -PlanFile is opgegeven, is een nieuw planbestand buiten de repository geschreven. Azure CLI kan op deze computer een opgeslagen toegangstoken vernieuwen.' |
            Out-Host
        if (@($firstPlan.PlanItems | Where-Object {
            $_.Action -eq 'block'
        }).Count -gt 0) {
            return 1
        }
        return 0
    }

    $secondPlan = Get-RiseBootstrapPlan
    $secondContext = Get-RiseBootstrapContext -Target $target
    $secondDocument = Get-RisePlanDocument `
        -PlanItems $secondPlan.PlanItems `
        -Context $secondContext
    if (-not $firstDocument.Hash.Equals(
            $ConfirmPlanHash,
            [StringComparison]::OrdinalIgnoreCase) -or
        -not $secondDocument.Hash.Equals(
            $ConfirmPlanHash,
            [StringComparison]::OrdinalIgnoreCase) -or
        -not $firstDocument.Hash.Equals(
            $secondDocument.Hash,
            [StringComparison]::Ordinal)) {
        'De opgegeven hash komt niet overeen met het huidige plan, of het plan is tijdens de controle veranderd. Het script voert het plan niet uit. Maak een nieuwe dry run en gebruik de nieuwe hash.' |
            Out-Host
        return 1
    }
    if (@($secondPlan.PlanItems | Where-Object {
        $_.Action -eq 'block'
    }).Count -gt 0) {
        'Installatie geweigerd: het plan bevat een geblokkeerde stap of onbeoordeelde identiteit. De installatie voert niets uit. Herstel de genoemde oorzaak en maak een nieuwe dry run.' |
            Out-Host
        return 1
    }

    $created = [System.Collections.Generic.List[string]]::new()
    try {
        Invoke-RiseBootstrapPlan -Plan $secondPlan -Created $created
    }
    catch {
        'Installatie gestopt. Het script ruimt de al gemaakte objecten niet automatisch op. Hieronder staan de objecten die het al kent, gevonden of gemaakt:' |
            Out-Host
        foreach ($name in $created | Sort-Object -Unique) {
            "  $name" | Out-Host
        }
        'Het overzicht is geen bewijs dat er verder niets is aangemaakt.' |
            Out-Host
        'De technische foutdetails zijn niet getoond, omdat ze gevoelige gegevens kunnen bevatten. Gebruik een nieuwe dry run voor de vervolgcontrole.' |
            Out-Host
        if ($ShowErrorDetails) {
            # Opt-in: the message passes through the same masking as the plan,
            # so GUIDs and the subscription ID do not appear.
            'Foutdetails (op verzoek, ID''s gemaskeerd):' | Out-Host
            (Protect-RiseText -Text ([string] $_.Exception.Message)) | Out-Host
        }
        return 1
    }

    $postPlan = Get-RiseBootstrapPlan
    $remaining = @($postPlan.PlanItems | Where-Object {
        $_.Action -in @(
            'block',
            'create',
            'register'
        ) -and -not (
            # A Lighthouse assignment cannot be read back from the managing
            # tenant, so the plan keeps it as "maken"; the confirmation of
            # this run counts instead.
            $script:LighthouseRoute -eq 'Delegated' -and
            $_.Type -eq 'RoleAssignment' -and
            $_.Action -eq 'create' -and
            $script:ConfirmedDelegated.Contains((
                Get-RiseDelegatedKey `
                    -Identifier ([string] $_.Identifier) `
                    -Role ([string] $_.Payload.Role) `
                    -Scope ([string] $_.Payload.Scope) `
                    -PrincipalId ([string] $_.Payload.PrincipalId)
            ))
        )
    })
    $postSecretResult = Get-RiseBootstrapGh -Path (
        'repos/{0}/environments/{1}/secrets' -f @(
            $GitHubRepository,
            [Uri]::EscapeDataString($script:EnvironmentName)
        )
    )
    $postSecretState = Get-RiseSecretState -Result $postSecretResult
    $missingSecrets = @(
        $script:RequiredSecrets |
            Where-Object { $_ -notin $postSecretState.Names }
    )
    if (-not $postSecretState.Listed -or $missingSecrets.Count -gt 0) {
        "Nog niet klaar: de drie GitHub-secrets van de environment zijn na de uitvoering niet alle drie terug te lezen." |
            Out-Host
        'De installatie is niet volledig afgerond. Controleer de secrets van de environment voordat je een nieuw plan maakt.' |
            Out-Host
        return 3
    }
    if ($remaining.Count -gt 0) {
        foreach ($item in $remaining | Sort-Object Type, Identifier) {
            if ($item.Type -eq 'RoleAssignment' -and
                $script:UnconfirmedDelegated.ContainsKey(
                    [string] $item.Identifier)) {
                "Nog niet klaar: RoleAssignment $($item.Identifier). $($script:UnconfirmedDelegated[[string] $item.Identifier])" |
                    Out-Host
                continue
            }
            if ($item.Type -eq 'Lock' -and
                $script:LighthouseRoute -eq 'Delegated') {
                "Nog niet klaar: Lock $($item.Identifier). Vanuit de beherende tenant (Azure Lighthouse) lukt een lock niet. Een beheerder in de eigen tenant van het subscription maakt hem met de hand: naam $($item.Payload.Name), soort $($item.Payload.Level), op de resource group $($item.Payload.ResourceGroup), met een notitie die met RISE-OWNED begint." |
                    Out-Host
                continue
            }
            "Nog niet klaar: $($item.Type) $($item.Identifier). De benodigde actie of controle is nog niet afgerond." |
                Out-Host
        }
        'De installatie is niet volledig afgerond. Controleer de onderdelen die hierboven staan voordat je een nieuw plan maakt.' |
            Out-Host
        return 3
    }
    if ($script:ConfirmedDelegated.Count -gt 0) {
        'Installatie afgerond. De roltoewijzingen zijn via Azure Lighthouse gemaakt. Vanuit de beherende tenant zijn ze niet terug te lezen; hun bestaan is bevestigd doordat Azure een tweede aanvraag met RoleAssignmentExists weigerde. Of de pipeline-identiteit werkt, moet blijken uit de eerste run van de pipeline; voor Image Builder geldt P-12. Bestaande objecten zijn niet dubbel gemaakt.' |
            Out-Host
        return 0
    }
    'Installatie afgerond: de toewijzing bestaat. Of de pipeline-identiteit werkt, moet blijken uit P-13; voor Image Builder geldt P-12. Bestaande objecten zijn niet dubbel gemaakt.' |
        Out-Host
    return 0
}

$exitCode = 1
try {
    $exitCode = Invoke-RiseBootstrapMain
}
catch {
    'Fout: de installatie kon het plan niet veilig afronden. De foutdetails zijn niet op het scherm getoond. Controleer de genoemde onderdelen en maak een nieuwe dry run.' |
        Out-Host
    if ($ShowErrorDetails) {
        'Foutdetails (op verzoek, ID''s gemaskeerd):' | Out-Host
        (Protect-RiseText -Text ([string] $_.Exception.Message)) | Out-Host
    }
    $exitCode = 1
}
finally {
    Remove-RiseJsonArgumentFiles
}
if ($MyInvocation.InvocationName -eq '.') {
    $global:RISE_SCRIPT_EXIT_CODE = $exitCode
}
else {
    exit $exitCode
}
