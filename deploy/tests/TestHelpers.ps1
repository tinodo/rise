Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot '..\lib\RiseCommon.psm1') -Force

$script:RepositoryRoot = [IO.Path]::GetFullPath(
    (Join-Path $PSScriptRoot '..\..'))
$script:RuntimeRoot = $null
$script:RuntimeOwned = $false
$script:TestCount = 0
$script:PassedCount = 0
# The installer has no default regions: the operator names them.
$script:TestAllowedLocations = @(
    'westeurope',
    'swedencentral',
    'germanywestcentral'
)

function Assert-True {
    param(
        [Parameter(Mandatory)]
        [bool] $Condition,

        [Parameter(Mandatory)]
        [string] $Message
    )

    if (-not $Condition) {
        throw "Assertie mislukt: $Message"
    }
}

function Assert-Equal {
    param(
        [AllowNull()]
        [object] $Expected,

        [AllowNull()]
        [object] $Actual,

        [Parameter(Mandatory)]
        [string] $Message
    )

    if (-not [object]::Equals($Expected, $Actual)) {
        throw "Assertie mislukt: $Message (verwacht '$Expected', kreeg '$Actual')."
    }
}

function Assert-Sequence {
    param(
        [Parameter(Mandatory)]
        [string[]] $Commands,

        [Parameter(Mandatory)]
        [string[]] $ExpectedInOrder,

        [Parameter(Mandatory)]
        [string] $Message
    )

    $lastIndex = -1
    foreach ($expected in $ExpectedInOrder) {
        $index = -1
        for ($candidate = $lastIndex + 1;
            $candidate -lt $Commands.Count;
            $candidate++) {
            if ($Commands[$candidate] -like "*$expected*") {
                $index = $candidate
                break
            }
        }
        if ($index -lt 0) {
            throw "Assertie mislukt: $Message (mis '$expected')."
        }
        $lastIndex = $index
    }
}

function Invoke-RiseTest {
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [scriptblock] $Action
    )

    $script:TestCount++
    try {
        & $Action
        $script:PassedCount++
        "PASS $Name" | Out-Host
    }
    catch {
        "FAIL $Name" | Out-Host
        "  $($_.Exception.Message)" | Out-Host
        throw
    }
}

function Initialize-TestRuntime {
    if ($script:RuntimeOwned -and $script:RuntimeRoot) {
        throw 'De test-runtime is al geïnitialiseerd.'
    }
    $id = [guid]::NewGuid().ToString('N')
    $candidate = Join-Path (
        Split-Path $script:RepositoryRoot -Parent
    ) "rise-deploy-tests-$id"
    $full = [IO.Path]::GetFullPath($candidate)
    if (Test-Path -LiteralPath $full) {
        throw 'De unieke testmap bestaat onverwacht al.'
    }
    New-Item -ItemType Directory -Path $full | Out-Null
    $script:RuntimeRoot = $full
    $script:RuntimeOwned = $true
}

function Remove-TestRuntime {
    if ($script:RuntimeOwned -and $script:RuntimeRoot -and
        (Test-Path -LiteralPath $script:RuntimeRoot -PathType Container)) {
        Remove-Item -LiteralPath $script:RuntimeRoot -Recurse -Force
        $script:RuntimeOwned = $false
        $script:RuntimeRoot = $null
    }
}

function Get-TestRuntimePath {
    param(
        [Parameter(Mandatory)]
        [string] $Name
    )

    if (-not $script:RuntimeOwned -or -not $script:RuntimeRoot) {
        throw 'De test-runtime is niet geïnitialiseerd.'
    }
    return Join-Path $script:RuntimeRoot $Name
}

function Get-FakeOption {
    param(
        [Parameter(Mandatory)]
        [string[]] $Words,

        [Parameter(Mandatory)]
        [string] $Name
    )

    $index = [Array]::IndexOf($Words, $Name)
    if ($index -lt 0 -or $index + 1 -ge $Words.Count) {
        return $null
    }
    $value = $Words[$index + 1]
    # The Azure CLI reads a value of the form @path from that file.
    if ($value.StartsWith('@') -and
        $value.Length -gt 1 -and
        (Test-Path -LiteralPath $value.Substring(1) -PathType Leaf)) {
        return Get-Content -LiteralPath $value.Substring(1) -Raw
    }
    return $value
}

function New-TestAllowedSubscriptions {
    param(
        [string] $DisplayName = 'RISE Test Subscription',

        [string] $SubscriptionId =
            '00000000-0000-0000-0000-000000000000',

        [string] $TenantId =
            '00000000-0000-0000-0000-000000000000',

        [string] $GitHubRepository = 'owner/repository'
    )

    $path = Get-TestRuntimePath -Name 'allowed-subscriptions.json'
    @(
        [ordered]@{
            subscriptionId = $SubscriptionId
            displayName = $DisplayName
            directoryTenantId = $TenantId
            githubRepository = $GitHubRepository
        }
    ) | ConvertTo-Json -Depth 5 |
        Set-Content -LiteralPath $path -Encoding utf8NoBOM
    return $path
}

function New-FakeObject {
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [string] $Id = '',

        [hashtable] $Tags = @{},

        [string] $ManagedBy = '',

        [string] $Location = 'westeurope'
    )

    return [pscustomobject]@{
        name = $Name
        id = $Id
        tags = $Tags
        managedBy = $ManagedBy
        location = $Location
    }
}

function Reset-FakeBootstrapCloud {
        param(
            [switch] $Full
        )

        Reset-FakeCloud -FullBootstrap:$Full
        $global:RISE_FAKE.Groups.Clear()
        $global:RISE_FAKE.Roles.Clear()
        $global:RISE_FAKE.RoleAssignments.Clear()
        $global:RISE_FAKE.PolicyAssignments.Clear()
        $global:RISE_FAKE.PolicyDefinitions.Clear()
        $global:RISE_FAKE.Budgets.Clear()
        $global:RISE_FAKE.Resources.Clear()
        $global:RISE_FAKE.Locks.Clear()
        $global:RISE_FAKE.Identities.Clear()
        $global:RISE_FAKE.GitHubEnvironment = $null
        $global:RISE_FAKE.GitHubBranchPolicies = @()
        $global:RISE_FAKE.GitHubSecrets = @()
        $global:RISE_FAKE.FederatedCredentialPresent = $false
        $global:RISE_FAKE.FederatedSubject = $null
        foreach ($provider in @(
            'Microsoft.DesktopVirtualization',
            'Microsoft.VirtualMachineImages',
            'Microsoft.ContainerInstance',
            'Microsoft.KeyVault'
        )) {
            $global:RISE_FAKE.Providers[$provider] = 'NotRegistered'
        }
        if (-not $Full) {
            return
        }

        foreach ($groupName in @('rg-rise-identity-we', 'rg-rise-aib-we')) {
            $global:RISE_FAKE.Groups.Add(
                [pscustomobject]@{
                    name = $groupName
                    id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/$groupName"
                    location = 'westeurope'
                    managedBy = ''
                    tags = @{
                        'rise-owner' = 'rise'
                        workload = 'rise'
                    }
                })
            $global:RISE_FAKE.Resources[$groupName] =
                [System.Collections.Generic.List[object]]::new()
            $global:RISE_FAKE.Locks[$groupName] =
                [System.Collections.Generic.List[object]]::new()
            $global:RISE_FAKE.Identities[$groupName] =
                [System.Collections.Generic.List[object]]::new()
        }
        $proofIdentity = [pscustomobject]@{
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-rise-identity-we/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-rise-proof'
            name = 'id-rise-proof'
            resourceGroup = 'rg-rise-identity-we'
            principalId = 'principal-proof'
            clientId = 'client-proof'
            tenantId = '00000000-0000-0000-0000-000000000000'
            tags = @{ 'rise-owner' = 'rise'; workload = 'rise' }
        }
        $aibIdentity = [pscustomobject]@{
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-rise-aib-we/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-rise-aib'
            name = 'id-rise-aib'
            resourceGroup = 'rg-rise-aib-we'
            principalId = 'principal-aib'
            clientId = 'client-aib'
            tenantId = '00000000-0000-0000-0000-000000000000'
            tags = @{ 'rise-owner' = 'rise'; workload = 'rise' }
        }
        $global:RISE_FAKE.Identities['rg-rise-identity-we'].Add(
            $proofIdentity)
        $global:RISE_FAKE.Identities['rg-rise-aib-we'].Add($aibIdentity)
        $global:RISE_FAKE.FederatedCredentialPresent = $true
        $global:RISE_FAKE.FederatedSubject =
            'repo:owner@271/repository@314:environment:azure-proof'
        $global:RISE_FAKE.Locks['rg-rise-identity-we'].Add(
            [pscustomobject]@{
                id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-rise-identity-we/providers/Microsoft.Authorization/locks/lock-rise-identity'
                name = 'lock-rise-identity'
                level = 'ReadOnly'
                notes = 'RISE-OWNED identity protection'
                scope =
                    '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-rise-identity-we'
            })
        $global:RISE_FAKE.Locks['rg-rise-aib-we'].Add(
            [pscustomobject]@{
                id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-rise-aib-we/providers/Microsoft.Authorization/locks/lock-rise-aib'
                name = 'lock-rise-aib'
                level = 'CanNotDelete'
                notes = 'RISE-OWNED Image Builder identity protection'
                scope =
                    '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-rise-aib-we'
            })

        $contributor = @(
            '*',
            @(
                'Microsoft.Authorization/*/Write',
                'Microsoft.Authorization/*/Delete'
            )
        )
        $proofNotActions = @(
            'Microsoft.Authorization/*/Write',
            'Microsoft.Authorization/*/Delete',
            'Microsoft.ManagedIdentity/userAssignedIdentities/write',
            'Microsoft.ManagedIdentity/userAssignedIdentities/delete',
            'Microsoft.ManagedIdentity/userAssignedIdentities/assign/action',
            'Microsoft.ManagedIdentity/userAssignedIdentities/*/assign/action',
            'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials/write',
            'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials/delete'
        ) | Sort-Object -Unique
        $proofRole = [pscustomobject]@{
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/role-definition-proof'
            name = 'role-proof-guid'
            roleName = 'RISE Proof Contributor'
            description = 'RISE-OWNED proof'
            assignableScopes = @(
                '/subscriptions/00000000-0000-0000-0000-000000000000'
            )
            permissions = @(
                [pscustomobject]@{
                    actions = @('*')
                    notActions = $proofNotActions
                    dataActions = @()
                    notDataActions = @()
                }
            )
        }
        $imageRole = [pscustomobject]@{
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/role-aib-guid'
            name = 'role-aib-guid'
            roleName = 'RISE Image Builder'
            description = 'RISE-OWNED image builder'
            assignableScopes = @(
                '/subscriptions/00000000-0000-0000-0000-000000000000'
            )
            permissions = @(
                [pscustomobject]@{
                    actions = @(
                        'Microsoft.Compute/galleries/read',
                        'Microsoft.Compute/galleries/images/read',
                        'Microsoft.Compute/galleries/images/versions/read',
                        'Microsoft.Compute/galleries/images/versions/write',
                        'Microsoft.Compute/images/write',
                        'Microsoft.Compute/images/read',
                        'Microsoft.Compute/images/delete'
                    )
                    notActions = @()
                    dataActions = @()
                    notDataActions = @()
                }
            )
        }
        $global:RISE_FAKE.Roles.Add($proofRole)
        $global:RISE_FAKE.Roles.Add($imageRole)

        $assignmentSpecs = @(
            [pscustomobject]@{
                Role = 'RISE Proof Contributor'
                Principal = 'principal-proof'
                Scope =
                    '/subscriptions/00000000-0000-0000-0000-000000000000'
                RoleDefinitionId =
                    '/providers/Microsoft.Authorization/roleDefinitions/role-proof-guid'
            },
            [pscustomobject]@{
                Role = 'RISE Image Builder'
                Principal = 'principal-aib'
                Scope =
                    '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-rise-aib-we'
                RoleDefinitionId =
                    '/providers/Microsoft.Authorization/roleDefinitions/role-aib-guid'
            },
            [pscustomobject]@{
                Role = 'Managed Identity Operator'
                Principal = 'principal-proof'
                Scope = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-rise-aib-we/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-rise-aib'
                RoleDefinitionId =
                    '/providers/Microsoft.Authorization/roleDefinitions/operator'
            }
        )
        foreach ($spec in $assignmentSpecs) {
            $name = Get-RiseDeterministicGuid `
                -Value "$($spec.Scope)|$($spec.Role)|$($spec.Principal)"
            $global:RISE_FAKE.RoleAssignments.Add(
                [pscustomobject]@{
                    id = "$($spec.Scope)/providers/Microsoft.Authorization/roleAssignments/$name"
                    name = $name
                    roleDefinitionId = $spec.RoleDefinitionId
                    roleDefinitionName = $spec.Role
                    principalId = $spec.Principal
                    principalType = 'ServicePrincipal'
                    scope = $spec.Scope
                    description = 'RISE-OWNED bootstrap'
                })
        }

        $policy = Get-Content -LiteralPath (
            Join-Path $script:RepositoryRoot `
                'deploy\bootstrap\policy\rise-deny-vm-outside-allowed-regions.json'
        ) -Raw | ConvertFrom-Json
        $global:RISE_FAKE.PolicyDefinitions.Add(
            [pscustomobject]@{
                id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/policyDefinitions/rise-deny-vm-outside-allowed-regions'
                name = $policy.name
                description = $policy.description
                displayName = $policy.displayName
                mode = $policy.mode
                parameters = $policy.parameters
                policyRule = $policy.policyRule
                properties = @{
                    description = $policy.description
                    displayName = $policy.displayName
                    mode = $policy.mode
                    parameters = $policy.parameters
                    policyRule = $policy.policyRule
                }
            })
        $global:RISE_FAKE.PolicyAssignments.Add(
            [pscustomobject]@{
                id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/policyAssignments/rise-allowed-locations'
                name = 'rise-allowed-locations'
                description = 'RISE-OWNED assignment'
                policyDefinitionId =
                    '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/policyDefinitions/rise-deny-vm-outside-allowed-regions'
                scope =
                    '/subscriptions/00000000-0000-0000-0000-000000000000'
                parameters = @{
                    allowedLocations = @{
                        value = @(
                            'westeurope',
                            'swedencentral',
                            'germanywestcentral'
                        )
                    }
                }
                enforcementMode = 'Default'
                notScopes = @()
            })
        $global:RISE_FAKE.GitHubEnvironment = @{
            name = 'azure-proof'
            can_admins_bypass = $false
            deployment_branch_policy = @{
                protected_branches = $false
                custom_branch_policies = $true
            }
            protection_rules = @(
                @{
                    type = 'required_reviewers'
                    reviewers = @(
                        @{
                            type = 'User'
                            reviewer = @{ id = 42 }
                        }
                    )
                }
            )
        }
        $global:RISE_FAKE.GitHubBranchPolicies = @(
            [pscustomobject]@{ id = 1; name = 'main'; type = 'branch' }
        )
        $global:RISE_FAKE.GitHubSecrets = @(
            'AZURE_CLIENT_ID',
            'AZURE_TENANT_ID',
            'AZURE_SUBSCRIPTION_ID'
        )
        foreach ($provider in @(
            'Microsoft.DesktopVirtualization',
            'Microsoft.VirtualMachineImages',
            'Microsoft.ContainerInstance',
            'Microsoft.KeyVault'
        )) {
            $global:RISE_FAKE.Providers[$provider] = 'Registered'
        }
}

function Reset-FakeCloud {
    param(
        [switch] $FullBootstrap
    )

    $future = [DateTimeOffset]::UtcNow.AddDays(2).ToString('O')
    $past = [DateTimeOffset]::UtcNow.AddDays(-2).ToString('O')
    $global:RISE_FAKE = @{
        Calls = [System.Collections.Generic.List[string[]]]::new()
        GhCalls = [System.Collections.Generic.List[string[]]]::new()
        GhHosts = [System.Collections.Generic.List[string]]::new()
        RestCalls = [System.Collections.Generic.List[string]]::new()
        GhInput = [System.Collections.Generic.List[string]]::new()
        Groups = [System.Collections.Generic.List[object]]::new()
        Resources = @{}
        Locks = @{}
        Identities = @{}
        Roles = [System.Collections.Generic.List[object]]::new()
        RoleAssignments = [System.Collections.Generic.List[object]]::new()
        PolicyAssignments = [System.Collections.Generic.List[object]]::new()
        PolicyDefinitions = [System.Collections.Generic.List[object]]::new()
        Budgets = [System.Collections.Generic.List[object]]::new()
        Providers = @{}
        Permissions = @(
            [pscustomobject]@{
                actions = @('*')
                notActions = @()
            }
        )
        Subscription = @{
            subscriptionId =
                '00000000-0000-0000-0000-000000000000'
            displayName = 'RISE Test Subscription'
            tenantId = '00000000-0000-0000-0000-000000000000'
            managedByTenants = @()
        }
        ArmToken = 'fake-arm-secret-token'
        ArmTokenTenant = '00000000-0000-0000-0000-000000000000'
        GraphToken = 'fake-graph-secret-token'
        GraphReachable = $false
        GraphDevices = [System.Collections.Generic.List[object]]::new()
        GraphDeviceReturnMismatchedId = $false
        GraphDeletedItemsFailure = $false
        GraphServicePrincipals =
            [System.Collections.Generic.List[object]]::new()
        SoftDeletedDeviceIds =
            [System.Collections.Generic.HashSet[string]]::new(
                [StringComparer]::OrdinalIgnoreCase)
        GitHubUser = @{
            id = 42
            login = 'owner'
        }
        GitHubRepository = @{
            id = 314
            full_name = 'owner/repository'
            owner = @{
                id = 271
                login = 'owner'
            }
            created_at = '2026-08-01T00:00:00Z'
        }
        GitHubOidc = @{
            use_default = $true
            use_immutable_subject = $true
        }
        GitHubEnvironment = $null
        MaintenanceEnvironment = $null
        MaintenanceFederatedSubject = $null
        GitHubVariables = @{}
        GitHubBranchPolicies = @()
        GitHubSecrets = @()
        GitHubSecretsNoList = $false
        GhSecretSetNoEffect = $false
        GitHubRuns = @{
            queued = @()
            in_progress = @()
            waiting = @()
            pending = @()
            requested = @()
        }
        GhFailRunList = $false
        GhRunJsonMode = 'Normal'
        AzListJsonMode = 'Normal'
        AzListJsonPrefix = ''
        LighthouseSucceeded = $false
        LighthouseResponseMode = 'Normal'
        DelegatedAssignments = [System.Collections.Generic.List[object]]::new()
        DelegatedPutNotStored = $false
        InheritedPolicyDefinitions = ''
        DelegatedSkipStores = 0
        DelegatedForeignConflict = ''
        DelegatedProbeFailure = $false
        ProviderImplicit = @()
        RoleAssignmentReadbackMismatch = $false
        RoleAssignmentReadCount = 0
        MutateRoleAssignmentOnReadNumber = $null
        RoleAssignmentMutation = $null
        GhFailEnvironmentRead = $false
        GhFailRepositoryRead = $false
        GhFailEnvironmentText = 'HTTP 403: Forbidden'
        GhFailEnvironmentAfterDelete = $false
        FailLockDeleteId = $null
        KeepGroups = [System.Collections.Generic.HashSet[string]]::new(
            [StringComparer]::OrdinalIgnoreCase)
        KeepStagingAfterTemplate = $false
        KeepResourceIds = [System.Collections.Generic.HashSet[string]]::new(
            [StringComparer]::OrdinalIgnoreCase)
        MutateNextGroupShow = $null
        MutateNextResourceListGroup = $null
        MutateAfterLockDeleteId = $null
        AppearGroupOnShow = $null
        Mutation = $null
        DeleteCount = 0
        GraphDeleteCount = 0
        MissingCommand = $null
        FullBootstrap = [bool] $FullBootstrap
        FailAzPrefix = $null
        FailAzText = 'AuthorizationFailed: 403'
        FederatedCredentialPresent = $true
        FederatedSubject =
            'repo:owner@271/repository@314:environment:azure-proof'
    }

    $groups = @(
        [pscustomobject]@{
            name = 'rg-riseproof-old-we'
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-riseproof-old-we'
            tags = @{
                'rise-owner' = 'rise'
                'rise-proof' = 'P-01'
                'delete-after' = $past
            }
            managedBy = ''
            location = 'westeurope'
        },
        [pscustomobject]@{
            name = 'rg-riseproof-future-we'
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-riseproof-future-we'
            tags = @{
                'rise-owner' = 'rise'
                'rise-proof' = 'future'
                'delete-after' = $future
            }
            managedBy = ''
            location = 'westeurope'
        },
        [pscustomobject]@{
            name = 'rg-rise-identity-we'
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-rise-identity-we'
            tags = @{
                'rise-owner' = 'rise'
                workload = 'rise'
            }
            managedBy = ''
            location = 'westeurope'
        },
        [pscustomobject]@{
            name = 'rg-rise-name-only'
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-rise-name-only'
            tags = @{}
            managedBy = ''
            location = 'westeurope'
        },
        [pscustomobject]@{
            name = 'IT_rg-riseproof-build-template'
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/IT_rg-riseproof-build-template'
            tags = @{
                imageTemplateResourceGroupName = 'rg-riseproof-old-we'
            }
            managedBy = ''
            location = 'westeurope'
        },
        [pscustomobject]@{
            name = 'shared-resource-group'
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/shared-resource-group'
            tags = @{ owner = 'shared' }
            managedBy = ''
            location = 'westeurope'
        }
    )
    foreach ($group in $groups) {
        $global:RISE_FAKE.Groups.Add($group)
        $global:RISE_FAKE.Resources[$group.name] =
            [System.Collections.Generic.List[object]]::new()
        $global:RISE_FAKE.Locks[$group.name] =
            [System.Collections.Generic.List[object]]::new()
        $global:RISE_FAKE.Identities[$group.name] =
            [System.Collections.Generic.List[object]]::new()
    }

    $template = [pscustomobject]@{
        id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-riseproof-old-we/providers/Microsoft.VirtualMachineImages/imageTemplates/image-template-rise'
        name = 'image-template-rise'
        type = 'Microsoft.VirtualMachineImages/imageTemplates'
        tags = @{ 'rise-owner' = 'rise' }
        managedBy = ''
        properties = @{
            exactStagingResourceGroup =
                '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/IT_rg-riseproof-build-template'
        }
    }
    $global:RISE_FAKE.Resources['rg-riseproof-old-we'].Add($template)
    $global:RISE_FAKE.Resources['rg-riseproof-old-we'].Add(
        [pscustomobject]@{
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-riseproof-old-we/providers/Microsoft.Compute/virtualMachines/vm-rise'
            name = 'vm-rise'
            type = 'Microsoft.Compute/virtualMachines'
            tags = @{ 'rise-owner' = 'rise' }
            osProfile = @{ computerName = 'r1234567890abc1' }
        })

    $global:RISE_FAKE.Locks['rg-rise-identity-we'].Add(
        [pscustomobject]@{
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-rise-identity-we/providers/Microsoft.Authorization/locks/lock-rise-identity'
            name = 'lock-rise-identity'
            level = 'ReadOnly'
            notes = 'RISE-OWNED identity protection'
            scope =
                '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-rise-identity-we'
        })
    $global:RISE_FAKE.Identities['rg-rise-identity-we'].Add(
        [pscustomobject]@{
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-rise-identity-we/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-rise-proof'
            name = 'id-rise-proof'
            principalId = 'principal-proof'
            clientId = 'client-proof'
            tenantId =
                '00000000-0000-0000-0000-000000000000'
        })
    $global:RISE_FAKE.Identities['rg-rise-aib-we'] =
        [System.Collections.Generic.List[object]]::new()

    $proofRole = [pscustomobject]@{
        id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/role-definition-proof'
        name = 'role-definition-proof'
        roleName = 'RISE Proof Contributor'
        description = 'RISE-OWNED Proof Contributor'
        assignableScopes = @(
            '/subscriptions/00000000-0000-0000-0000-000000000000'
        )
        permissions = @(
            [pscustomobject]@{
                actions = @('*')
                notActions = @(
                    'Microsoft.ManagedIdentity/userAssignedIdentities/delete'
                )
                dataActions = @()
                notDataActions = @()
            }
        )
    }
    $global:RISE_FAKE.Roles.Add($proofRole)
    $global:RISE_FAKE.RoleAssignments.Add(
        [pscustomobject]@{
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleAssignments/owned-proof'
            name = ''
            roleDefinitionId =
                '/roleDefinitions/role-definition-proof'
            roleDefinitionName = 'RISE Proof Contributor'
            principalId = 'principal-proof'
            principalType = 'ServicePrincipal'
            scope =
                '/subscriptions/00000000-0000-0000-0000-000000000000'
            description = 'RISE-OWNED proof'
        })
    $proofAssignment = $global:RISE_FAKE.RoleAssignments[0]
    $proofAssignment.name = Get-RiseDeterministicGuid -Value (
        "$($proofAssignment.scope)|$($proofAssignment.roleDefinitionName)|$($proofAssignment.principalId)"
    )
    $global:RISE_FAKE.PolicyDefinitions.Add(
        [pscustomobject]@{
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/policyDefinitions/rise-policy'
            name = 'rise-policy'
            description = 'RISE-OWNED policy'
        })
    $global:RISE_FAKE.PolicyAssignments.Add(
        [pscustomobject]@{
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/policyAssignments/rise-policy'
            name = 'rise-policy'
            description = 'RISE-OWNED assignment'
            policyDefinitionId =
                '/providers/Microsoft.Authorization/policyDefinitions/rise-policy'
        })

    $global:RISE_FAKE.GitHubEnvironment = @{
        name = 'azure-proof'
        can_admins_bypass = $false
        deployment_branch_policy = @{
            protected_branches = $false
            custom_branch_policies = $true
        }
        protection_rules = @(
            @{
                type = 'required_reviewers'
                reviewers = @(
                    @{
                        type = 'User'
                        reviewer = @{ id = 42 }
                    }
                )
            }
        )
    }
    $global:RISE_FAKE.GitHubBranchPolicies = @(
        [pscustomobject]@{ id = 1; name = 'main'; type = 'branch' }
    )
    $global:RISE_FAKE.GitHubSecrets = @('AZURE_CLIENT_ID',
        'AZURE_TENANT_ID',
        'AZURE_SUBSCRIPTION_ID')

    foreach ($provider in @(
        'Microsoft.DesktopVirtualization',
        'Microsoft.VirtualMachineImages',
        'Microsoft.Storage',
        'Microsoft.Compute',
        'Microsoft.Network',
        'Microsoft.ContainerInstance',
        'Microsoft.KeyVault',
        'Microsoft.ManagedIdentity'
    )) {
        $global:RISE_FAKE.Providers[$provider] = 'Registered'
    }
    if (-not $FullBootstrap) {
        $global:RISE_FAKE.Providers[
            'Microsoft.DesktopVirtualization'] = 'NotRegistered'
        $global:RISE_FAKE.Providers[
            'Microsoft.VirtualMachineImages'] = 'NotRegistered'
    }
}

function global:Invoke-RestMethod {
    [CmdletBinding()]
    param(
        [ValidateSet('Get', 'Delete', 'Put')]
        [string] $Method,

        [Parameter(Mandatory)]
        [string] $Uri,

        [AllowNull()]
        [hashtable] $Headers,

        [AllowNull()]
        [object] $Body
    )

    $global:RISE_FAKE.RestCalls.Add("$Method $Uri")
    if ($Uri -like '*/providers/Microsoft.Authorization/permissions?*') {
        return @{ value = @($global:RISE_FAKE.Permissions) }
    }
    if ($Uri.StartsWith(
            'https://graph.microsoft.com/v1.0/devices?',
            [StringComparison]::Ordinal)) {
        return @{ value = @($global:RISE_FAKE.GraphDevices) }
    }
    if ($Uri -like 'https://graph.microsoft.com/v1.0/servicePrincipals?*') {
        return @{
            value = @($global:RISE_FAKE.GraphServicePrincipals)
        }
    }
    if ($Uri -like 'https://graph.microsoft.com/v1.0/servicePrincipals/*') {
        $id = [Uri]::UnescapeDataString(
            $Uri.Substring($Uri.LastIndexOf('/') + 1))
        $principal = @(
            $global:RISE_FAKE.GraphServicePrincipals |
                Where-Object {
                    $_.id -eq $id -or $_.appId -eq $id
                }
        ) | Select-Object -First 1
        if ($null -eq $principal) {
            throw 'Request_ResourceNotFound'
        }
        return $principal
    }
    if ($Uri -like
        'https://graph.microsoft.com/beta/directory/deletedItems/*') {
        if ($global:RISE_FAKE.GraphDeletedItemsFailure) {
            throw 'Authorization_RequestDenied: 403'
        }
        $id = [Uri]::UnescapeDataString(
            $Uri.Substring($Uri.LastIndexOf('/') + 1))
        if ($global:RISE_FAKE.SoftDeletedDeviceIds.Contains($id)) {
            return @{ id = $id }
        }
        throw 'Request_ResourceNotFound'
    }
    if ($Uri -like
        'https://graph.microsoft.com/v1.0/devices(deviceId=*') {
        $prefix = "devices(deviceId='"
        $start = $Uri.IndexOf(
            $prefix,
            [StringComparison]::Ordinal)
        if ($start -lt 0 -or -not $Uri.EndsWith(
                "')",
                [StringComparison]::Ordinal)) {
            throw 'Request_ResourceNotFound'
        }
        $valueStart = $start + $prefix.Length
        $deviceId = [Uri]::UnescapeDataString(
            $Uri.Substring(
                $valueStart,
                $Uri.Length - $valueStart - 2))
        $device = @(
            $global:RISE_FAKE.GraphDevices |
                Where-Object {
                    $recordId = [string] $_.id
                    $deviceProperty = $_.PSObject.Properties['deviceId']
                    if ($null -ne $deviceProperty) {
                        $recordId = [string] $deviceProperty.Value
                    }
                    $recordId -ieq $deviceId
                }
        ) | Select-Object -First 1
        if ($Method -eq 'Delete') {
            $global:RISE_FAKE.DeleteCount++
            $global:RISE_FAKE.GraphDeleteCount++
            $remaining = @(
                $global:RISE_FAKE.GraphDevices |
                    Where-Object {
                        $recordId = [string] $_.id
                        $deviceProperty = $_.PSObject.Properties['deviceId']
                        if ($null -ne $deviceProperty) {
                            $recordId = [string] $deviceProperty.Value
                        }
                        $recordId -ine $deviceId
                    })
            $global:RISE_FAKE.GraphDevices.Clear()
            foreach ($item in $remaining) {
                $global:RISE_FAKE.GraphDevices.Add($item)
            }
            return $null
        }
        if ($null -eq $device) {
            throw 'Request_ResourceNotFound'
        }
        if ($global:RISE_FAKE.GraphDeviceReturnMismatchedId) {
            $copy = $device |
                ConvertTo-Json -Depth 8 -Compress |
                ConvertFrom-Json
            $copy.deviceId =
                '00000000-0000-0000-0000-000000000099'
            return $copy
        }
        return $device
    }
    if ($Uri -like 'https://graph.microsoft.com/v1.0/devices/*') {
        $id = [Uri]::UnescapeDataString(
            $Uri.Substring($Uri.LastIndexOf('/') + 1))
        $device = @(
            $global:RISE_FAKE.GraphDevices |
                Where-Object { $_.id -eq $id }
        ) | Select-Object -First 1
        if ($Method -eq 'Delete') {
            $global:RISE_FAKE.DeleteCount++
            $global:RISE_FAKE.GraphDeleteCount++
            $remaining = @(
                $global:RISE_FAKE.GraphDevices |
                    Where-Object { $_.id -ne $id })
            $global:RISE_FAKE.GraphDevices.Clear()
            foreach ($item in $remaining) {
                $global:RISE_FAKE.GraphDevices.Add($item)
            }
            return $null
        }
        if ($null -eq $device) {
            throw 'Request_ResourceNotFound'
        }
        return $device
    }
    throw 'Unexpected REST request'
}

function global:az {
    $words = @($args | ForEach-Object { [string] $_ })
    $global:RISE_FAKE.Calls.Add($words)
    $global:LASTEXITCODE = 0
    if (@($words | Where-Object { $_.Contains('"') }).Count -gt 0) {
        throw 'Fake az: een argument bevat een dubbel aanhalingsteken; PowerShell geeft dat aan az.cmd op Windows verminkt door.'
    }
    if ($global:RISE_FAKE.FailAzPrefix -and
        ($words -join ' ').StartsWith(
            [string] $global:RISE_FAKE.FailAzPrefix,
            [StringComparison]::OrdinalIgnoreCase)) {
        $global:LASTEXITCODE = 1
        $global:RISE_FAKE.FailAzText
        return
    }
    if ($global:RISE_FAKE.AzListJsonMode -ne 'Normal' -and
        $global:RISE_FAKE.AzListJsonPrefix -and
        ($words -join ' ').StartsWith(
            [string] $global:RISE_FAKE.AzListJsonPrefix,
            [StringComparison]::OrdinalIgnoreCase)) {
        switch ($global:RISE_FAKE.AzListJsonMode) {
            'Empty' { return }
            'Object' { '{"id":"single-object"}'; return }
            'NullElement' { '[null]'; return }
            'MissingId' { '[{"name":"missing-id"}]'; return }
            'DuplicateId' {
                '[{"id":"duplicate"},{"id":"duplicate"}]'
                return
            }
            'Truncated' { '[{"id":"truncated"}'; return }
            'MissingType' {
                $modeGroup = Get-FakeOption `
                    -Words $words `
                    -Name '--resource-group'
                @(
                    [pscustomobject]@{
                        id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/$modeGroup/providers/Microsoft.Compute/virtualMachines/missing-type"
                        name = 'missing-type'
                    }
                ) | ConvertTo-Json -Depth 8 -Compress
                return
            }
            'WrongScope' {
                @(
                    [pscustomobject]@{
                        id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/wrong/providers/Microsoft.Compute/virtualMachines/wrong-group'
                        name = 'wrong-group'
                        type = 'Microsoft.Compute/virtualMachines'
                    }
                ) | ConvertTo-Json -Depth 8 -Compress
                return
            }
            'MissingAssignmentField' {
                @(
                    [pscustomobject]@{
                        id = '/providers/Microsoft.Authorization/roleAssignments/missing'
                        scope =
                            '/providers/Microsoft.Management/managementGroups/example'
                        principalId = 'principal'
                    }
                ) | ConvertTo-Json -Depth 8 -Compress
                return
            }
        }
    }
    $subCommand = ($words | Select-Object -First 4) -join ' '
    $name = Get-FakeOption -Words $words -Name '--name'
    $namespace = Get-FakeOption -Words $words -Name '--namespace'
    $groupName = Get-FakeOption -Words $words -Name '--resource-group'
    $id = Get-FakeOption -Words $words -Name '--ids'
    $url = Get-FakeOption -Words $words -Name '--url'

    if ($subCommand.StartsWith('account get-access-token')) {
        $resourceType = Get-FakeOption `
            -Words $words `
            -Name '--resource-type'
        $resource = Get-FakeOption `
            -Words $words `
            -Name '--resource'
        $graph = $resourceType -eq 'ms-graph' -or
            $resource -eq 'https://graph.microsoft.com'
        if ($graph -and
            -not $global:RISE_FAKE.GraphReachable) {
            $global:LASTEXITCODE = 1
            'tenant token unavailable'
            return
        }
        @{
            accessToken = if ($graph) {
                $global:RISE_FAKE.GraphToken
            }
            else {
                $global:RISE_FAKE.ArmToken
            }
            tenant = if ($graph) {
                $global:RISE_FAKE.Subscription.tenantId
            }
            else {
                $global:RISE_FAKE.ArmTokenTenant
            }
            subscription = $global:RISE_FAKE.Subscription.subscriptionId
        } | ConvertTo-Json -Depth 8 -Compress
        return
    }
    if ($subCommand.StartsWith('rest get') -or
        ($subCommand.StartsWith('rest --method get') -and $url)) {
        if ($url -like
            '*/providers/Microsoft.ManagedServices/registrationAssignments?*') {
            if ($global:RISE_FAKE.LighthouseResponseMode -eq 'MissingValue') {
                '{}'
                return
            }
            if ($global:RISE_FAKE.LighthouseResponseMode -eq 'ExternalNext') {
                @{
                    value = @()
                    nextLink = 'https://example.invalid/registrations'
                } | ConvertTo-Json -Depth 8 -Compress
                return
            }
            $registrationValue = [object[]] @()
            if ($global:RISE_FAKE.LighthouseSucceeded) {
                $registrationValue = [object[]] @(
                    @{
                        id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.ManagedServices/registrationAssignments/fake-rise'
                        properties = @{
                            provisioningState = 'Succeeded'
                        }
                    }
                )
            }
            @{
                value = $registrationValue
            } | ConvertTo-Json -Depth 8 -Compress
            return
        }
        $global:RISE_FAKE.Subscription |
            ConvertTo-Json -Depth 8 -Compress
        return
    }
    if ($subCommand.StartsWith('rest --method delete') -and $url) {
        if ($url -like '*/roleDefinitions/*') {
            $id = $url -replace '^.*?/subscriptions/', '/subscriptions/'
            $id = $id.Split('?')[0]
            $remaining = @(
                $global:RISE_FAKE.Roles |
                    Where-Object { $_.id -ne $id }
            )
            $global:RISE_FAKE.Roles.Clear()
            foreach ($item in $remaining) {
                $global:RISE_FAKE.Roles.Add($item)
            }
        }
        if ($url -like '*/policyAssignments/*') {
            $name = (
                $url.Split('?')[0].Split('/') |
                    Select-Object -Last 1
            )
            $remaining = @(
                $global:RISE_FAKE.PolicyAssignments |
                    Where-Object { $_.name -ne $name })
            $global:RISE_FAKE.PolicyAssignments.Clear()
            foreach ($item in $remaining) {
                $global:RISE_FAKE.PolicyAssignments.Add($item)
            }
        }
        if ($url -like '*/policyDefinitions/*') {
            $name = (
                $url.Split('?')[0].Split('/') |
                    Select-Object -Last 1
            )
            $remaining = @(
                $global:RISE_FAKE.PolicyDefinitions |
                    Where-Object { $_.name -ne $name })
            $global:RISE_FAKE.PolicyDefinitions.Clear()
            foreach ($item in $remaining) {
                $global:RISE_FAKE.PolicyDefinitions.Add($item)
            }
        }
        if ($url -like '*/budgets/*') {
            $name = (
                $url.Split('?')[0].Split('/') |
                    Select-Object -Last 1
            )
            $remaining = @(
                $global:RISE_FAKE.Budgets |
                    Where-Object { $_.name -ne $name })
            $global:RISE_FAKE.Budgets.Clear()
            foreach ($item in $remaining) {
                $global:RISE_FAKE.Budgets.Add($item)
            }
        }
        return
    }
    if ($subCommand.StartsWith('rest --method put') -and
        $url -like '*/providers/Microsoft.Consumption/budgets/*') {
        $budgetName = [Uri]::UnescapeDataString(
            $url.Substring($url.LastIndexOf('/') + 1).Split('?')[0])
        $body = (Get-FakeOption -Words $words -Name '--body') |
            ConvertFrom-Json
        $budget = @{
            id = $url.Substring(
                'https://management.azure.com'.Length,
                $url.IndexOf('?') -
                    'https://management.azure.com'.Length)
            name = $budgetName
            properties = $body.properties
        }
        $global:RISE_FAKE.Budgets.Add([pscustomobject] $budget)
        $budget | ConvertTo-Json -Compress
        return
    }
    if ($subCommand.StartsWith('rest --method put') -and
        $url -like '*/providers/Microsoft.Authorization/roleAssignments/*') {
        $body = (Get-FakeOption -Words $words -Name '--body') |
            ConvertFrom-Json
        $name = $url.Split('?')[0].Split('/') |
            Select-Object -Last 1
        $scope = $url.Substring(
            'https://management.azure.com'.Length,
            $url.IndexOf(
                '/providers/Microsoft.Authorization/roleAssignments/',
                [StringComparison]::Ordinal) -
                'https://management.azure.com'.Length)
        $roleDefinitionId = [string] (
            $body.properties.roleDefinitionId
        )
        # Measured in Azure: an assignment with a delegated identity is
        # stored but cannot be read back from the managing tenant, and a
        # second name for the same role, principal and scope is answered with
        # RoleAssignmentExists.
        $key = (
            "$scope|$roleDefinitionId|$($body.properties.principalId)"
        ).ToLowerInvariant()
        if ($global:RISE_FAKE.DelegatedProbeFailure -and
            $words -notcontains '--headers') {
            $global:LASTEXITCODE = 1
            'ERROR: ServiceUnavailable'
            return
        }
        $existingDelegated = @(
            $global:RISE_FAKE.DelegatedAssignments |
                Where-Object { $_.key -eq $key }
        ) | Select-Object -First 1
        if ($null -ne $existingDelegated -and
            $existingDelegated.name -ne $name) {
            $global:LASTEXITCODE = 1
            'ERROR: Conflict({"error":{"code":"RoleAssignmentExists","message":"The role assignment already exists. The ID of the existing role assignment is ' +
                $existingDelegated.name.Replace('-', '') + '."}})'
            return
        }
        if ($null -eq $existingDelegated -and
            $global:RISE_FAKE.DelegatedForeignConflict) {
            # An assignment of someone else with the same role, principal and
            # scope, under a name that is not one of this script's.
            $global:LASTEXITCODE = 1
            if ($global:RISE_FAKE.DelegatedForeignConflict -eq 'noid') {
                'ERROR: Conflict({"error":{"code":"RoleAssignmentExists","message":"The role assignment already exists."}})'
            }
            else {
                'ERROR: Conflict({"error":{"code":"RoleAssignmentExists","message":"The role assignment already exists. The ID of the existing role assignment is ffffffffffffffffffffffffffffffff."}})'
            }
            return
        }
        if ($null -eq $existingDelegated -and
            $global:RISE_FAKE.DelegatedSkipStores -gt 0) {
            $global:RISE_FAKE.DelegatedSkipStores--
        }
        elseif ($null -eq $existingDelegated -and
            -not $global:RISE_FAKE.DelegatedPutNotStored) {
            $global:RISE_FAKE.DelegatedAssignments.Add(
                [pscustomobject]@{ key = $key; name = $name })
        }
        $assignment = [pscustomobject]@{
            id = "$scope/providers/Microsoft.Authorization/roleAssignments/$name"
            name = $name
            properties = [pscustomobject]@{
                roleDefinitionId = $roleDefinitionId
                principalId = [string] $body.properties.principalId
                principalType = [string] $body.properties.principalType
                scope = $scope
                description = [string] $body.properties.description
                delegatedManagedIdentityResourceId =
                    if ($global:RISE_FAKE.RoleAssignmentReadbackMismatch) {
                        '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/wrong/providers/Microsoft.ManagedIdentity/userAssignedIdentities/wrong'
                    }
                    else {
                        [string] $body.properties.delegatedManagedIdentityResourceId
                    }
            }
        }
        $assignment | ConvertTo-Json -Depth 12 -Compress
        return
    }
    if ($subCommand.StartsWith('group list')) {
        ConvertTo-Json `
            -InputObject @($global:RISE_FAKE.Groups.ToArray()) `
            -Depth 12 `
            -Compress
        return
    }
    if ($subCommand.StartsWith('group show')) {
        if ($global:RISE_FAKE.AppearGroupOnShow -eq $name) {
            if (@($global:RISE_FAKE.Groups | Where-Object {
                $_.name -ieq $name
            }).Count -eq 0) {
                $global:RISE_FAKE.Groups.Add(
                    [pscustomobject]@{
                        id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/$name"
                        name = $name
                        tags = @{
                            'rise-owner' = 'rise'
                            workload = 'rise'
                        }
                        managedBy = ''
                        location = 'westeurope'
                    })
            }
            $global:RISE_FAKE.AppearGroupOnShow = $null
        }
        if ($global:RISE_FAKE.MutateNextGroupShow -eq $name) {
            $mutation = $global:RISE_FAKE.Mutation
            if ($mutation) {
                & $mutation
            }
            $global:RISE_FAKE.MutateNextGroupShow = $null
        }
        $group = @(
            $global:RISE_FAKE.Groups |
                Where-Object { $_.name -ieq $name }
        ) | Select-Object -First 1
        if ($null -eq $group) {
            $global:LASTEXITCODE = 1
            'ResourceGroupNotFound'
            return
        }
        $group | ConvertTo-Json -Depth 12 -Compress
        return
    }
    if ($subCommand.StartsWith('group exists')) {
        $exists = @(
            $global:RISE_FAKE.Groups |
                Where-Object { $_.name -ieq $name }
        ).Count -gt 0
        $exists.ToString().ToLowerInvariant()
        return
    }
    if ($subCommand.StartsWith('group create')) {
        $createdTags = @{}
        $tagIndex = [Array]::IndexOf($words, '--tags')
        if ($tagIndex -ge 0) {
            for ($tagWord = $tagIndex + 1;
                $tagWord -lt $words.Count -and
                -not $words[$tagWord].StartsWith('--');
                $tagWord++) {
                $pair = $words[$tagWord].Split('=', 2)
                if ($pair.Count -eq 2) {
                    $createdTags[$pair[0]] = $pair[1]
                }
            }
        }
        if ($createdTags.Count -eq 0) {
            $createdTags = @{
                'rise-owner' = 'rise'
                workload = 'rise'
            }
        }
        $group = [pscustomobject]@{
            name = $name
            id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/$name"
            location = (Get-FakeOption -Words $words -Name '--location')
            tags = $createdTags
            managedBy = ''
        }
        $global:RISE_FAKE.Groups.Add($group)
        $global:RISE_FAKE.Resources[$name] =
            [System.Collections.Generic.List[object]]::new()
        $global:RISE_FAKE.Locks[$name] =
            [System.Collections.Generic.List[object]]::new()
        $global:RISE_FAKE.Identities[$name] =
            [System.Collections.Generic.List[object]]::new()
        $group | ConvertTo-Json -Depth 8 -Compress
        return
    }
    if ($subCommand.StartsWith('group update')) {
        $group = @(
            $global:RISE_FAKE.Groups |
                Where-Object { $_.name -ieq $name }
        ) | Select-Object -First 1
        if ($null -ne $group) {
            $group.tags = @{
                'rise-owner' = 'rise'
                workload = 'rise'
            }
            $group | ConvertTo-Json -Depth 8 -Compress
        }
        return
    }
    if ($subCommand.StartsWith('group delete')) {
        $global:RISE_FAKE.DeleteCount++
        if (-not $global:RISE_FAKE.KeepGroups.Contains($name)) {
            $remaining = @(
                $global:RISE_FAKE.Groups |
                    Where-Object { $_.name -ine $name })
            $global:RISE_FAKE.Groups.Clear()
            foreach ($group in $remaining) {
                $global:RISE_FAKE.Groups.Add($group)
            }
            $global:RISE_FAKE.Identities[$name] =
                [System.Collections.Generic.List[object]]::new()
            $global:RISE_FAKE.FederatedCredentialPresent = $false
            $global:RISE_FAKE.FederatedSubject = $null
        }
        return
    }
    if ($subCommand.StartsWith('resource list')) {
        if ($global:RISE_FAKE.MutateNextResourceListGroup -eq $groupName) {
            if ($global:RISE_FAKE.Mutation) {
                & $global:RISE_FAKE.Mutation
            }
            $global:RISE_FAKE.MutateNextResourceListGroup = $null
        }
        if ($groupName) {
            ConvertTo-Json `
                -InputObject @($global:RISE_FAKE.Resources[$groupName]) `
                -Depth 12 `
                -Compress
        }
        else {
            ConvertTo-Json `
                -InputObject @(
                    foreach ($key in $global:RISE_FAKE.Resources.Keys) {
                        $global:RISE_FAKE.Resources[$key]
                    }
                ) `
                -Depth 12 `
                -Compress
        }
        return
    }
    if ($subCommand.StartsWith('resource show')) {
        $resource = $null
        foreach ($resourceGroup in $global:RISE_FAKE.Resources.Keys) {
            $resource = @(
                $global:RISE_FAKE.Resources[$resourceGroup] |
                    Where-Object { $_.id -eq $id }
            ) | Select-Object -First 1
            if ($null -ne $resource) {
                break
            }
        }
        if ($null -eq $resource) {
            $global:LASTEXITCODE = 1
            'ResourceNotFound'
            return
        }
        $resource | ConvertTo-Json -Depth 12 -Compress
        return
    }
    if ($subCommand.StartsWith('resource delete')) {
        if ($global:RISE_FAKE.KeepResourceIds.Contains([string] $id)) {
            return
        }
        foreach ($resourceGroup in $global:RISE_FAKE.Resources.Keys) {
            $remaining = @(
                $global:RISE_FAKE.Resources[$resourceGroup] |
                    Where-Object { $_.id -ne $id })
            $global:RISE_FAKE.Resources[$resourceGroup].Clear()
            foreach ($item in $remaining) {
                $global:RISE_FAKE.Resources[$resourceGroup].Add($item)
            }
        }
        $global:RISE_FAKE.DeleteCount++
        $stagingName = 'IT_rg-riseproof-build-template'
        if ($id -eq '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-riseproof-old-we/providers/Microsoft.VirtualMachineImages/imageTemplates/image-template-rise' -and
            -not $global:RISE_FAKE.KeepStagingAfterTemplate) {
            $remaining = @(
                $global:RISE_FAKE.Groups |
                    Where-Object { $_.name -ne $stagingName })
            $global:RISE_FAKE.Groups.Clear()
            foreach ($group in $remaining) {
                $global:RISE_FAKE.Groups.Add($group)
            }
        }
        return
    }
    if ($subCommand.StartsWith('lock list')) {
        if ($groupName) {
            ConvertTo-Json `
                -InputObject @($global:RISE_FAKE.Locks[$groupName]) `
                -Depth 8 `
                -Compress
        }
        else {
            ConvertTo-Json `
                -InputObject @(
                    foreach ($key in $global:RISE_FAKE.Locks.Keys) {
                        $global:RISE_FAKE.Locks[$key]
                    }
                ) `
                -Depth 8 `
                -Compress
        }
        return
    }
    if ($subCommand.StartsWith('lock delete')) {
        $lockName = Get-FakeOption -Words $words -Name '--name'
        if ($id -eq $global:RISE_FAKE.FailLockDeleteId) {
            $global:LASTEXITCODE = 1
            'AuthorizationFailed'
            return
        }
        foreach ($resourceGroup in $global:RISE_FAKE.Locks.Keys) {
            $remaining = @(
                $global:RISE_FAKE.Locks[$resourceGroup] |
                    Where-Object {
                        if ($id) {
                            $_.id -ne $id
                        }
                        else {
                            $_.name -ne $lockName
                        }
                    })
            $global:RISE_FAKE.Locks[$resourceGroup].Clear()
            foreach ($item in $remaining) {
                $global:RISE_FAKE.Locks[$resourceGroup].Add($item)
            }
        }
        if ($global:RISE_FAKE.MutateAfterLockDeleteId -eq $id -and
            $global:RISE_FAKE.Mutation) {
            & $global:RISE_FAKE.Mutation
        }
        return
    }
    if ($subCommand.StartsWith('lock create')) {
        $lockName = Get-FakeOption -Words $words -Name '--name'
        $lockLevel = Get-FakeOption -Words $words -Name '--lock-type'
        $existing = [pscustomobject]@{
            id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/$groupName/providers/Microsoft.Authorization/locks/$lockName"
            name = $lockName
            level = $lockLevel
            notes = Get-FakeOption -Words $words -Name '--notes'
            scope =
                "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/$groupName"
        }
        $global:RISE_FAKE.Locks[$groupName].Add($existing)
        $existing | ConvertTo-Json -Depth 8 -Compress
        return
    }
    if ($subCommand.StartsWith('identity list')) {
        if ($groupName) {
            ConvertTo-Json `
                -InputObject @($global:RISE_FAKE.Identities[$groupName]) `
                -Depth 8 `
                -Compress
        }
        else {
            ConvertTo-Json `
                -InputObject @(
                    foreach ($key in $global:RISE_FAKE.Identities.Keys) {
                        $global:RISE_FAKE.Identities[$key]
                    }
                ) `
                -Depth 8 `
                -Compress
        }
        return
    }
    if ($subCommand.StartsWith('identity show')) {
        $groupExists = @(
            $global:RISE_FAKE.Groups |
                Where-Object { $_.name -ieq $groupName }
        ).Count -gt 0
        if (-not $groupExists) {
            $global:LASTEXITCODE = 1
            'ResourceNotFound'
            return
        }
        $identity = @(
            $global:RISE_FAKE.Identities[$groupName] |
                Where-Object { $_.name -eq $name }
        ) | Select-Object -First 1
        if ($null -eq $identity) {
            $global:LASTEXITCODE = 1
            'ResourceNotFound'
            return
        }
        $identity | ConvertTo-Json -Depth 8 -Compress
        return
    }
    if ($subCommand.StartsWith(
        'identity federated-credential show')) {
        if ($name -eq 'fic-rise-azure-maintenance') {
            if (-not $global:RISE_FAKE.MaintenanceFederatedSubject) {
                $global:LASTEXITCODE = 1
                'ResourceNotFound'
                return
            }
            @{
                name = $name
                issuer = 'https://token.actions.githubusercontent.com'
                subject = $global:RISE_FAKE.MaintenanceFederatedSubject
                audiences = @('api://AzureADTokenExchange')
            } | ConvertTo-Json -Depth 8 -Compress
            return
        }
        if (-not $global:RISE_FAKE.FederatedCredentialPresent) {
            $global:LASTEXITCODE = 1
            'ResourceNotFound'
            return
        }
        @{
            name = 'fic-rise-azure-proof'
            issuer = 'https://token.actions.githubusercontent.com'
            subject = $global:RISE_FAKE.FederatedSubject
            audiences = @('api://AzureADTokenExchange')
        } | ConvertTo-Json -Depth 8 -Compress
        return
    }
    if ($subCommand.StartsWith(
        'identity federated-credential create') -or
        $subCommand.StartsWith(
            'identity federated-credential update')) {
        $global:RISE_FAKE.FederatedCredentialPresent = $true
        $global:RISE_FAKE.FederatedSubject = Get-FakeOption `
            -Words $words `
            -Name '--subject'
        @{
            name = $name
            issuer = Get-FakeOption -Words $words -Name '--issuer'
            subject = $global:RISE_FAKE.FederatedSubject
            audiences = @(
                Get-FakeOption -Words $words -Name '--audiences'
            )
        } | ConvertTo-Json -Depth 8 -Compress
        return
    }
    if ($subCommand.StartsWith('identity create')) {
        $identity = [pscustomobject]@{
            id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/$groupName/providers/Microsoft.ManagedIdentity/userAssignedIdentities/$name"
            name = $name
            principalId = "principal-$name"
            clientId = "client-$name"
            tenantId =
                '00000000-0000-0000-0000-000000000000'
            resourceGroup = $groupName
            tags = @{
                'rise-owner' = 'rise'
                workload = 'rise'
            }
        }
        $global:RISE_FAKE.Identities[$groupName].Add($identity)
        $identity | ConvertTo-Json -Depth 8 -Compress
        return
    }
    if ($subCommand.StartsWith('identity update')) {
        $identity = @(
            $global:RISE_FAKE.Identities[$groupName] |
                Where-Object { $_.name -eq $name }
        ) | Select-Object -First 1
        if ($null -ne $identity) {
            $identity.tags = @{
                'rise-owner' = 'rise'
                workload = 'rise'
            }
            $identity | ConvertTo-Json -Depth 8 -Compress
        }
        return
    }
    if ($subCommand.StartsWith('policy assignment list')) {
        ConvertTo-Json `
            -InputObject @($global:RISE_FAKE.PolicyAssignments.ToArray()) `
            -Depth 10 `
            -Compress
        return
    }
    if ($subCommand.StartsWith('policy assignment delete')) {
        $remaining = @(
            $global:RISE_FAKE.PolicyAssignments |
                Where-Object { $_.name -ne $name })
        $global:RISE_FAKE.PolicyAssignments.Clear()
        foreach ($item in $remaining) {
            $global:RISE_FAKE.PolicyAssignments.Add($item)
        }
        return
    }
    if ($subCommand.StartsWith('policy assignment create')) {
        $assignment = [pscustomobject]@{
            id = "/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/policyAssignments/$(Get-FakeOption -Words $words -Name '--name')"
            name = Get-FakeOption -Words $words -Name '--name'
            displayName = Get-FakeOption `
                -Words $words `
                -Name '--display-name'
            description = Get-FakeOption `
                -Words $words `
                -Name '--description'
            policyDefinitionId = if (
                (Get-FakeOption -Words $words -Name '--policy').StartsWith('/')
            ) {
                Get-FakeOption -Words $words -Name '--policy'
            }
            else {
                '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/policyDefinitions/' +
                    (Get-FakeOption -Words $words -Name '--policy')
            }
            scope = Get-FakeOption -Words $words -Name '--scope'
            parameters = (
                Get-FakeOption -Words $words -Name '--params' |
                    ConvertFrom-Json
            )
            enforcementMode = Get-FakeOption `
                -Words $words `
                -Name '--enforcement-mode'
            notScopes = @()
            overrides = @()
            resourceSelectors = @()
        }
        $global:RISE_FAKE.PolicyAssignments.Clear()
        $global:RISE_FAKE.PolicyAssignments.Add($assignment)
        $assignment | ConvertTo-Json -Depth 10 -Compress
        return
    }
    if ($subCommand.StartsWith('policy definition show')) {
        $showName = Get-FakeOption -Words $words -Name '--name'
        $shown = @(
            $global:RISE_FAKE.PolicyDefinitions |
                Where-Object { $_.name -eq $showName }
        ) | Select-Object -First 1
        if ($null -eq $shown) {
            $global:LASTEXITCODE = 1
            'PolicyDefinitionNotFound: the policy definition could not be found.'
            return
        }
        $shown | ConvertTo-Json -Depth 10 -Compress
        return
    }
    if ($subCommand.StartsWith('policy definition list')) {
        # A landing zone lists the custom definitions of management groups too.
        $listed = @($global:RISE_FAKE.PolicyDefinitions.ToArray())
        if ($global:RISE_FAKE.InheritedPolicyDefinitions -eq 'foreign') {
            $listed += @(
                [pscustomobject]@{
                    id = '/subscriptions/00000000-0000-0000-0000-000000000999/providers/Microsoft.Authorization/policyDefinitions/foreign-one'
                    name = 'foreign-one'
                    policyType = 'Custom'
                }
            )
        }
        elseif ($global:RISE_FAKE.InheritedPolicyDefinitions -eq 'mg') {
            $listed += @(
                [pscustomobject]@{
                    id = '/providers/Microsoft.Management/managementGroups/gbslab/providers/Microsoft.Authorization/policyDefinitions/alz-inherited-one'
                    name = 'alz-inherited-one'
                    policyType = 'Custom'
                },
                [pscustomobject]@{
                    id = '/providers/Microsoft.Management/managementGroups/corp/providers/Microsoft.Authorization/policyDefinitions/alz-inherited-two'
                    name = 'alz-inherited-two'
                    policyType = 'Custom'
                }
            )
        }
        ConvertTo-Json `
            -InputObject $listed `
            -Depth 10 `
            -Compress
        return
    }
    if ($subCommand.StartsWith('policy definition delete')) {
        $remaining = @(
            $global:RISE_FAKE.PolicyDefinitions |
                Where-Object { $_.name -ne $name })
        $global:RISE_FAKE.PolicyDefinitions.Clear()
        foreach ($item in $remaining) {
            $global:RISE_FAKE.PolicyDefinitions.Add($item)
        }
        return
    }
    if ($subCommand.StartsWith('policy definition create') -or
        $subCommand.StartsWith('policy definition update')) {
        $definition = [pscustomobject]@{
            id = "/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/policyDefinitions/$(Get-FakeOption -Words $words -Name '--name')"
            name = Get-FakeOption -Words $words -Name '--name'
            description = Get-FakeOption `
                -Words $words `
                -Name '--description'
            displayName = Get-FakeOption `
                -Words $words `
                -Name '--display-name'
            mode = Get-FakeOption -Words $words -Name '--mode'
            parameters = (
                Get-FakeOption -Words $words -Name '--params' |
                    ConvertFrom-Json
            )
            policyRule = (
                Get-FakeOption -Words $words -Name '--rules' |
                    ConvertFrom-Json
            )
        }
        $properties = @{
            description = $definition.description
            displayName = $definition.displayName
            mode = $definition.mode
            parameters = $definition.parameters
            policyRule = $definition.policyRule
        }
        $definition | Add-Member `
            -NotePropertyName properties `
            -NotePropertyValue $properties `
            -Force
        $global:RISE_FAKE.PolicyDefinitions.Clear()
        $global:RISE_FAKE.PolicyDefinitions.Add($definition)
        $definition | ConvertTo-Json -Depth 20 -Compress
        return
    }
    if ($subCommand.StartsWith('role definition list')) {
        if (Get-FakeOption -Words $words -Name '--name') {
            $requested = [string] (
                Get-FakeOption -Words $words -Name '--name'
            )
            if ($requested -ne 'Contributor') {
                $existing = @(
                    $global:RISE_FAKE.Roles |
                        Where-Object { $_.roleName -eq $requested }
                ) | Select-Object -First 1
                if ($null -ne $existing) {
                    ConvertTo-Json `
                        -InputObject @($existing) `
                        -Depth 12 `
                        -Compress
                }
                else {
                    ConvertTo-Json `
                        -InputObject @([pscustomobject]@{
                        id = "/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/$requested"
                        name = $requested
                        roleName = $requested
                        permissions = @()
                        }) `
                        -Depth 8 `
                        -Compress
                }
                return
            }
            $contributor = [pscustomobject]@{
                id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/00000000-0000-0000-0000-000000000501'
                name = '00000000-0000-0000-0000-000000000501'
                roleName = 'Contributor'
                permissions = @(
                    [pscustomobject]@{
                        actions = @('*')
                        notActions = @(
                            'Microsoft.Authorization/*/Write',
                            'Microsoft.Authorization/*/Delete'
                        )
                        dataActions = @()
                        notDataActions = @()
                    }
                )
            }
            ConvertTo-Json `
                -InputObject @($contributor) `
                -Depth 8 `
                -Compress
        }
        else {
            ConvertTo-Json `
                -InputObject @($global:RISE_FAKE.Roles.ToArray()) `
                -Depth 12 `
                -Compress
        }
        return
    }
    if ($subCommand.StartsWith('role definition delete')) {
        $remaining = @(
            $global:RISE_FAKE.Roles |
                Where-Object { $_.roleName -ne $name })
        $global:RISE_FAKE.Roles.Clear()
        foreach ($item in $remaining) {
            $global:RISE_FAKE.Roles.Add($item)
        }
        return
    }
    if ($subCommand.StartsWith('role definition create') -or
        $subCommand.StartsWith('role definition update')) {
        $definitionJson = Get-FakeOption `
            -Words $words `
            -Name '--role-definition'
        $definition = $definitionJson | ConvertFrom-Json
        $definitionName = [string] (
            Get-RiseObjectValue `
                -InputObject $definition `
                -Name 'Name' `
                -Default ''
        )
        $roleGuid = switch ($definitionName) {
            'RISE Proof Contributor' { 'role-proof-guid' }
            'RISE Image Builder Network' { 'role-aibnet-guid' }
            default { 'role-aib-guid' }
        }
        $role = [pscustomobject]@{
            id = "/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/$roleGuid"
            name = $roleGuid
            roleName = $definitionName
            description = Get-RiseObjectValue `
                -InputObject $definition `
                -Name 'Description' `
                -Default ''
            assignableScopes = Get-RiseObjectValue `
                -InputObject $definition `
                -Name 'AssignableScopes' `
                -Default @()
            permissions = @(
                [pscustomobject]@{
                    actions = Get-RiseObjectValue `
                        -InputObject $definition `
                        -Name 'Actions' `
                        -Default @()
                    notActions = Get-RiseObjectValue `
                        -InputObject $definition `
                        -Name 'NotActions' `
                        -Default @()
                    dataActions = Get-RiseObjectValue `
                        -InputObject $definition `
                        -Name 'DataActions' `
                        -Default @()
                    notDataActions = Get-RiseObjectValue `
                        -InputObject $definition `
                        -Name 'NotDataActions' `
                        -Default @()
                }
            )
        }
        $remaining = @(
            $global:RISE_FAKE.Roles |
                Where-Object { $_.roleName -ne $role.roleName })
        $global:RISE_FAKE.Roles.Clear()
        foreach ($item in $remaining) {
            $global:RISE_FAKE.Roles.Add($item)
        }
        $global:RISE_FAKE.Roles.Add($role)
        $role | ConvertTo-Json -Depth 12 -Compress
        return
    }
    if ($subCommand.StartsWith('role assignment list')) {
        $global:RISE_FAKE.RoleAssignmentReadCount++
        $mutationReadNumber =
            $global:RISE_FAKE.MutateRoleAssignmentOnReadNumber
        if ($null -ne $mutationReadNumber -and
            $global:RISE_FAKE.RoleAssignmentReadCount -eq
                [int] $mutationReadNumber -and
            $null -ne $global:RISE_FAKE.RoleAssignmentMutation) {
            & $global:RISE_FAKE.RoleAssignmentMutation
            $global:RISE_FAKE.MutateRoleAssignmentOnReadNumber = $null
        }
        ConvertTo-Json `
            -InputObject @($global:RISE_FAKE.RoleAssignments.ToArray()) `
            -Depth 12 `
            -Compress
        return
    }
    if ($subCommand.StartsWith('role assignment delete')) {
        $remaining = @(
            $global:RISE_FAKE.RoleAssignments |
                Where-Object { $_.id -ne $id })
        $global:RISE_FAKE.RoleAssignments.Clear()
        foreach ($item in $remaining) {
            $global:RISE_FAKE.RoleAssignments.Add($item)
        }
        return
    }
    if ($subCommand.StartsWith('role assignment create')) {
        $roleName = Get-FakeOption -Words $words -Name '--role'
        $principal = Get-FakeOption `
            -Words $words `
            -Name '--assignee-object-id'
        $scope = Get-FakeOption -Words $words -Name '--scope'
        $assignmentName = Get-FakeOption `
            -Words $words `
            -Name '--name'
        $role = @(
            $global:RISE_FAKE.Roles |
                Where-Object { $_.roleName -eq $roleName }
        ) | Select-Object -First 1
        $assignment = [pscustomobject]@{
            id = "$scope/providers/Microsoft.Authorization/roleAssignments/$assignmentName"
            name = $assignmentName
            roleDefinitionId = if ($null -ne $role) {
                "/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/$($role.name)"
            }
            else {
                '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/builtin'
            }
            roleDefinitionName = $roleName
            principalId = $principal
            principalType = 'ServicePrincipal'
            scope = $scope
            description = Get-FakeOption `
                -Words $words `
                -Name '--description'
        }
        $global:RISE_FAKE.RoleAssignments.Add($assignment)
        $assignment | ConvertTo-Json -Depth 12 -Compress
        return
    }
    if ($subCommand.StartsWith('consumption budget list')) {
        ConvertTo-Json `
            -InputObject @($global:RISE_FAKE.Budgets.ToArray()) `
            -Depth 8 `
            -Compress
        return
    }
    if ($subCommand.StartsWith('consumption budget delete')) {
        $budgetName = Get-FakeOption `
            -Words $words `
            -Name '--budget-name'
        $remaining = @(
            $global:RISE_FAKE.Budgets |
                Where-Object { $_.name -ne $budgetName })
        $global:RISE_FAKE.Budgets.Clear()
        foreach ($item in $remaining) {
            $global:RISE_FAKE.Budgets.Add($item)
        }
        return
    }
    if ($subCommand.StartsWith('provider list')) {
        @(
            $global:RISE_FAKE.Providers.GetEnumerator() |
                Sort-Object Key |
                ForEach-Object {
                    @{
                        namespace = [string] $_.Key
                        registrationState = [string] $_.Value
                    }
                }
        ) | ConvertTo-Json -Depth 8 -Compress
        return
    }
    if ($subCommand.StartsWith('provider show')) {
        # A provider that the CLI registers by itself during a run: from the
        # first resource group that the run creates it is registered.
        if (@($global:RISE_FAKE.ProviderImplicit) -contains $namespace -and
            @($global:RISE_FAKE.Calls | Where-Object {
                ($_ -join ' ') -like 'group create*'
            }).Count -gt 0) {
            $global:RISE_FAKE.Providers[$namespace] = 'Registered'
        }
        if ($global:RISE_FAKE.Providers.ContainsKey($namespace)) {
            $global:RISE_FAKE.Providers[$namespace]
        }
        else {
            'NotRegistered'
        }
        return
    }
    if ($subCommand.StartsWith('provider register')) {
        $global:RISE_FAKE.Providers[$namespace] = 'Registered'
        return
    }

    '[]'
}

function global:gh {
    $stdinLines = @($input | ForEach-Object { [string] $_ })
    $words = @($args | ForEach-Object { [string] $_ })
    $global:RISE_FAKE.GhCalls.Add($words)
    $global:RISE_FAKE.GhHosts.Add([string] $env:GH_HOST)
    $global:LASTEXITCODE = 0
    $joined = $words -join ' '

    if ($words[0] -eq 'run' -and $words[1] -eq 'list') {
        if ($global:RISE_FAKE.GhFailRunList) {
            $global:LASTEXITCODE = 1
            'run list unavailable'
            return
        }
        $status = Get-FakeOption -Words $words -Name '--status'
        if ($global:RISE_FAKE.GhRunJsonMode -eq 'Null') {
            'null'
            return
        }
        if ($global:RISE_FAKE.GhRunJsonMode -eq 'Invalid') {
            '{invalid'
            return
        }
        if ($global:RISE_FAKE.GhRunJsonMode -eq 'Empty') {
            return
        }
        if ($global:RISE_FAKE.GhRunJsonMode -eq 'Object') {
            '{"databaseId":1,"status":"queued"}'
            return
        }
        if ($global:RISE_FAKE.GhRunJsonMode -eq 'NullElement') {
            '[null]'
            return
        }
        if ($global:RISE_FAKE.GhRunJsonMode -eq 'MissingId') {
            '[{"status":"queued"}]'
            return
        }
        if ($global:RISE_FAKE.GhRunJsonMode -eq 'DuplicateId') {
            '[{"databaseId":1,"status":"queued"},{"databaseId":1,"status":"queued"}]'
            return
        }
        ConvertTo-Json `
            -InputObject @($global:RISE_FAKE.GitHubRuns[$status]) `
            -Depth 8 `
            -Compress
        return
    }
    if ($words[0] -eq 'api') {
        $path = ($words |
            Where-Object { $_ -like 'repos/*' -or $_ -like 'users/*' } |
            Select-Object -First 1)
        $pathNoQuery = [string] $path
        if ($pathNoQuery.Contains('?')) {
            $pathNoQuery = $pathNoQuery.Split('?')[0]
        }
        $method = Get-FakeOption -Words $words -Name '--method'
        if (-not $method) {
            $method = Get-FakeOption -Words $words -Name '-X'
        }
        if ($path -like 'users/*') {
            $global:RISE_FAKE.GitHubUser |
                ConvertTo-Json -Depth 8 -Compress
            return
        }
        if ($path -like 'repos/*' -and
            -not $path.Contains('/actions/') -and
            -not $path.Contains('/environments/') -and
            -not $path.Contains('/secrets')) {
            if ($global:RISE_FAKE.GhFailRepositoryRead) {
                $global:LASTEXITCODE = 1
                'HTTP 403: Forbidden'
                return
            }
            $global:RISE_FAKE.GitHubRepository |
                ConvertTo-Json -Depth 8 -Compress
            return
        }
        if ($pathNoQuery -like 'repos/*/actions/oidc/customization/sub') {
            $global:RISE_FAKE.GitHubOidc |
                ConvertTo-Json -Depth 8 -Compress
            return
        }
        if ($pathNoQuery -like 'repos/*/actions/variables/*') {
            $variable = $pathNoQuery.Split('/')[-1]
            if (-not $global:RISE_FAKE.GitHubVariables.ContainsKey($variable)) {
                $global:LASTEXITCODE = 1
                'HTTP 404'
                return
            }
            if ($method -eq 'DELETE') {
                $global:RISE_FAKE.GitHubVariables.Remove($variable)
                return
            }
            @{
                name = $variable
                value = $global:RISE_FAKE.GitHubVariables[$variable]
            } | ConvertTo-Json -Depth 8 -Compress
            return
        }
        if ($pathNoQuery -like 'repos/*/environments/azure-maintenance') {
            if ($null -eq $global:RISE_FAKE.MaintenanceEnvironment) {
                $global:LASTEXITCODE = 1
                'HTTP 404'
                return
            }
            if ($method -eq 'DELETE') {
                $global:RISE_FAKE.MaintenanceEnvironment = $null
                return
            }
            $global:RISE_FAKE.MaintenanceEnvironment |
                ConvertTo-Json -Depth 8 -Compress
            return
        }
        if ($pathNoQuery -like 'repos/*/deployment-branch-policies/*' -and
            $method -eq 'DELETE') {
            $global:RISE_FAKE.GitHubBranchPolicies = @()
            return
        }
        if ($pathNoQuery -like 'repos/*/deployment-branch-policies' -and
            $method -eq 'POST') {
            $global:RISE_FAKE.GitHubBranchPolicies = @(
                [pscustomobject]@{ id = 1; name = 'main'; type = 'branch' }
            )
            return
        }
        if ($pathNoQuery -like 'repos/*/deployment-branch-policies') {
            @{
                branch_policies =
                    @($global:RISE_FAKE.GitHubBranchPolicies)
            } | ConvertTo-Json -Depth 8 -Compress
            return
        }
        if ($path -like 'repos/*/environments/*/secrets') {
            if ($global:RISE_FAKE.GitHubSecretsNoList) {
                '{}'
                return
            }
            @{
                secrets = @(
                    $global:RISE_FAKE.GitHubSecrets |
                        ForEach-Object { @{ name = $_ } }
                )
            } | ConvertTo-Json -Depth 8 -Compress
            return
        }
        if ($path -like 'repos/*/environments/*') {
            if ($global:RISE_FAKE.GhFailEnvironmentRead) {
                $global:LASTEXITCODE = 1
                $global:RISE_FAKE.GhFailEnvironmentText
                return
            }
            if ($method -in @('PUT')) {
                $global:RISE_FAKE.GhInput.Add(
                    ($stdinLines -join [Environment]::NewLine))
                $global:RISE_FAKE.GitHubEnvironment = @{
                    name = 'azure-proof'
                    can_admins_bypass = $false
                    deployment_branch_policy = @{
                        protected_branches = $false
                        custom_branch_policies = $true
                    }
                    protection_rules = @(
                        @{
                            type = 'required_reviewers'
                            reviewers = @(
                                @{
                                    type = 'User'
                                    reviewer = @{ id = 42 }
                                }
                            )
                        }
                    )
                }
                return
            }
            if ($method -eq 'DELETE') {
                $global:RISE_FAKE.GitHubEnvironment = $null
                $global:RISE_FAKE.GhFailEnvironmentRead =
                    $global:RISE_FAKE.GhFailEnvironmentAfterDelete
                return
            }
            if ($null -ne $global:RISE_FAKE.GitHubEnvironment) {
                $global:RISE_FAKE.GitHubEnvironment |
                    ConvertTo-Json -Depth 12 -Compress
                return
            }
            $global:LASTEXITCODE = 1
            'HTTP 404'
            return
        }
        if ($path -like 'repos/*') {
            $global:RISE_FAKE.GitHubRepository |
                ConvertTo-Json -Depth 8 -Compress
            return
        }
    }
    if ($words[0] -eq 'secret' -and $words[1] -eq 'set') {
        $global:RISE_FAKE.GhInput.Add(
            ($stdinLines -join [Environment]::NewLine))
        if ([string] $words[2] -notin $global:RISE_FAKE.GitHubSecrets -and
            -not $global:RISE_FAKE.GhSecretSetNoEffect) {
            $global:RISE_FAKE.GitHubSecrets =
                @($global:RISE_FAKE.GitHubSecrets + [string] $words[2])
        }
        return
    }

    $global:LASTEXITCODE = 1
    'HTTP 404'
}

function Invoke-TeardownScript {
    param(
        [Parameter(Mandatory)]
        [string] $PlanName,

        [switch] $Execute,

        [string] $ConfirmPlanHash,

        [switch] $IgnoreDeleteAfter,

        [switch] $SkipEntra,

        [string] $DeviceIdFile,

        [string] $OnlyResourceGroup,

        [string] $LegacyInventoryFile,

        [string[]] $ExcludeResourceGroup = @(),

        [string] $GitHubRepository,

        [switch] $IncludeGitHub,

        [string] $SubscriptionId =
            '00000000-0000-0000-0000-000000000000',

        [string] $AllowedSubscriptionsFile
    )

    if ($Execute -and [string]::IsNullOrWhiteSpace($GitHubRepository)) {
        $GitHubRepository = 'owner/repository'
    }
    if ([string]::IsNullOrWhiteSpace($AllowedSubscriptionsFile)) {
        $AllowedSubscriptionsFile = New-TestAllowedSubscriptions
    }
    $arguments = @{
        SubscriptionId = $SubscriptionId
        AllowedSubscriptionsFile = $AllowedSubscriptionsFile
        PlanFile = Get-TestRuntimePath -Name $PlanName
        WaitMinutes = 0
        SkipEntra = [bool] $SkipEntra
    }
    if ($Execute) {
        $arguments.Execute = $true
        $arguments.ConfirmPlanHash = $ConfirmPlanHash
    }
    if ($IgnoreDeleteAfter) {
        $arguments.IgnoreDeleteAfter = $true
    }
    if ($OnlyResourceGroup) {
        $arguments.OnlyResourceGroup = $OnlyResourceGroup
    }
    if ($LegacyInventoryFile) {
        $arguments.LegacyInventoryFile = $LegacyInventoryFile
    }
    if ($ExcludeResourceGroup.Count -gt 0) {
        $arguments.ExcludeResourceGroup = $ExcludeResourceGroup
    }
    if ($DeviceIdFile) {
        $arguments.DeviceIdFile = $DeviceIdFile
    }
    if ($GitHubRepository) {
        $arguments.GitHubRepository = $GitHubRepository
    }
    if ($IncludeGitHub) {
        $arguments.IncludeGitHub = $true
        $arguments.ConfirmGitHubRepository = $GitHubRepository
    }

    $scriptPath = Join-Path $script:RepositoryRoot `
        'deploy\teardown\Remove-RiseAzure.ps1'
    $global:RISE_SCRIPT_EXIT_CODE = 1
    $output = @(. $scriptPath @arguments *>&1)
    return [pscustomobject]@{
        ExitCode = $global:RISE_SCRIPT_EXIT_CODE
        PlanPath = $arguments.PlanFile
        Output = ($output | ForEach-Object { $_.ToString() }) -join
            [Environment]::NewLine
    }
}

function Get-AzMutationCalls {
    $calls = [System.Collections.Generic.List[string]]::new()
    foreach ($words in @($global:RISE_FAKE.Calls)) {
        if ($words[0] -eq 'rest') {
            $method = [string] (Get-FakeOption `
                -Words @($words) `
                -Name '--method')
            if ($method -and $method -ine 'get') {
                $calls.Add("az:$($words -join ' ')")
            }
            continue
        }
        $mutating = @(
            $words | Where-Object {
                $_ -in @('delete', 'create', 'update', 'register', 'set')
            }
        ).Count -gt 0
        if ($mutating) {
            $calls.Add("az:$($words -join ' ')")
        }
    }
    foreach ($request in @($global:RISE_FAKE.RestCalls)) {
        if ($request -notmatch '^Get ') {
            $calls.Add("http:$request")
        }
    }
    foreach ($words in @($global:RISE_FAKE.GhCalls)) {
        $method = [string] (
            Get-FakeOption -Words @($words) -Name '--method'
        )
        if (-not $method) {
            $method = [string] (
                Get-FakeOption -Words @($words) -Name '-X'
            )
        }
        if (($words[0] -eq 'api' -and
                $method -in @('DELETE', 'PUT', 'POST')) -or
            ($words[0] -eq 'secret' -and $words[1] -eq 'set')) {
            $calls.Add("gh:$($words -join ' ')")
        }
    }
    return @($calls)
}

function Invoke-BootstrapScript {
    param(
        [Parameter(Mandatory)]
        [string] $PlanName,

        [switch] $Execute,

        [string] $ConfirmPlanHash,

        [string] $FederatedSubject,

        [string] $IdentityExceptionsFile,

        [string[]] $GalleryResourceGroup = @(),

        [switch] $UseBuiltInRoles,

        [string] $BudgetEmail,

        [string] $ImageChainFile,

        [switch] $ShowErrorDetails,

        [string[]] $AllowedLocation = $script:TestAllowedLocations,

        [string] $SubscriptionId =
            '00000000-0000-0000-0000-000000000000',

        [string] $AllowedSubscriptionsFile
    )

    if ([string]::IsNullOrWhiteSpace($AllowedSubscriptionsFile)) {
        $AllowedSubscriptionsFile = New-TestAllowedSubscriptions
    }
    $arguments = @{
        SubscriptionId = $SubscriptionId
        AllowedSubscriptionsFile = $AllowedSubscriptionsFile
        PlanFile = Get-TestRuntimePath -Name $PlanName
        GitHubRepository = 'owner/repository'
        OwnerGitHubLogin = 'owner'
        AllowedLocation = $AllowedLocation
        ProviderTimeoutMinutes = 1
    }
    if ($UseBuiltInRoles) {
        $arguments.UseBuiltInRoles = $true
    }
    if ($Execute) {
        $arguments.Execute = $true
        $arguments.ConfirmPlanHash = $ConfirmPlanHash
    }
    if ($FederatedSubject) {
        $arguments.FederatedSubject = $FederatedSubject
    }
    if ($IdentityExceptionsFile) {
        $arguments.IdentityExceptionsFile = $IdentityExceptionsFile
    }
    if ($GalleryResourceGroup.Count -gt 0) {
        $arguments.GalleryResourceGroup = $GalleryResourceGroup
    }
    if ($BudgetEmail) {
        $arguments.BudgetEmail = $BudgetEmail
    }
    if ($ImageChainFile) {
        $arguments.ImageChainFile = $ImageChainFile
    }
    if ($ShowErrorDetails) {
        $arguments.ShowErrorDetails = $true
    }

    $scriptPath = Join-Path $script:RepositoryRoot `
        'deploy\bootstrap\Install-RiseAzure.ps1'
    $global:RISE_SCRIPT_EXIT_CODE = 1
    $output = @(. $scriptPath @arguments *>&1)
    return [pscustomobject]@{
        ExitCode = $global:RISE_SCRIPT_EXIT_CODE
        PlanPath = $arguments.PlanFile
        Output = ($output | ForEach-Object { $_.ToString() }) -join
            [Environment]::NewLine
    }
}

function Get-TestCounts {
    return [pscustomobject]@{
        Total = $script:TestCount
        Passed = $script:PassedCount
    }
}
