[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
Initialize-TestRuntime

function Read-Plan {
    param(
        [Parameter(Mandatory)]
        [object] $Run
    )

    return Get-Content -LiteralPath $Run.PlanPath -Raw | ConvertFrom-Json
}

function Item {
    param(
        [Parameter(Mandatory)]
        [object] $Plan,

        [Parameter(Mandatory)]
        [string] $Type,

        [Parameter(Mandatory)]
        [string] $Identifier
    )

    return @($Plan.items | Where-Object {
        $_.type -eq $Type -and $_.identifier -eq $Identifier
    }) | Select-Object -First 1
}

function Execute-WithHash {
    param(
        [Parameter(Mandatory)]
        [string] $PlanName,

        [Parameter(Mandatory)]
        [object] $Plan,

        [hashtable] $Arguments = @{}
    )

    $parameters = @{
        PlanName = $PlanName
        Execute = $true
        ConfirmPlanHash = $Plan.sha256
        GitHubRepository = 'owner/repository'
        SkipEntra = $true
    }
    foreach ($key in $Arguments.Keys) {
        $parameters[$key] = $Arguments[$key]
    }
    return Invoke-TeardownScript @parameters
}

try {
    Invoke-RiseTest -Name 'A01: resource ownership uses exact markers and legacy inventory' -Action {
        Reset-FakeCloud
        $global:RISE_FAKE.Resources['rg-riseproof-old-we'].Add(
            [pscustomobject]@{
                id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-riseproof-old-we/providers/Microsoft.Network/virtualNetworks/foreign-untagged'
                name = 'foreign-untagged'
                type = 'Microsoft.Network/virtualNetworks'
                tags = @{}
            })
        $without = Invoke-TeardownScript `
            -PlanName 'ownership-untagged.json' `
            -SkipEntra
        $plan = Read-Plan -Run $without
        $group = Item `
            -Plan $plan `
            -Type 'ResourceGroup' `
            -Identifier 'rg-riseproof-old-we'
        Assert-Equal 'skip' $group.action 'untagged resource makes group mixed'

        Reset-FakeCloud
        $global:RISE_FAKE.Resources['rg-riseproof-old-we'][1].tags = @{
            'rise-notitie' = 'x'
        }
        $notePlan = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'ownership-prefix.json' `
                -SkipEntra
        )
        Assert-Equal 'skip' (
            Item `
                -Plan $notePlan `
                -Type 'ResourceGroup' `
                -Identifier 'rg-riseproof-old-we'
        ).action 'rise-* is no ownership marker'

        Reset-FakeCloud
        $global:RISE_FAKE.Resources['rg-riseproof-old-we'][1].tags = @{
            'rise-owner' = 'someone-else'
            'rise-proof' = 'old'
        }
        $conflict = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'ownership-conflict.json' `
                -SkipEntra
        )
        Assert-Equal 'skip' (
            Item `
                -Plan $conflict `
                -Type 'ResourceGroup' `
                -Identifier 'rg-riseproof-old-we'
        ).action 'conflicting owner marker blocks'

        Reset-FakeCloud
        foreach ($resource in $global:RISE_FAKE.Resources['rg-riseproof-old-we']) {
            $resource.tags = @{}
        }
        $inventory = Get-TestRuntimePath -Name 'legacy.json'
        @{
            'rg-riseproof-old-we' = @(
                @{ name = 'image-template-rise'; type = 'Microsoft.VirtualMachineImages/imageTemplates' }
                @{ name = 'vm-rise'; type = 'Microsoft.Compute/virtualMachines' }
            )
        } | ConvertTo-Json -Depth 8 |
            Set-Content -LiteralPath $inventory -Encoding utf8NoBOM
        $legacy = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'ownership-legacy.json' `
                -SkipEntra `
                -LegacyInventoryFile $inventory
        )
        Assert-Equal 'delete' (
            Item `
                -Plan $legacy `
                -Type 'ResourceGroup' `
                -Identifier 'rg-riseproof-old-we'
        ).action 'complete legacy inventory permits delete'
        @{
            'rg-riseproof-old-we' = @(
                @{ name = 'image-template-rise'; type = 'Microsoft.VirtualMachineImages/imageTemplates' }
            )
        } | ConvertTo-Json -Depth 8 |
            Set-Content -LiteralPath $inventory -Encoding utf8NoBOM
        $missing = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'ownership-legacy-missing.json' `
                -SkipEntra `
                -LegacyInventoryFile $inventory
        )
        Assert-Equal 'skip' (
            Item `
                -Plan $missing `
                -Type 'ResourceGroup' `
                -Identifier 'rg-riseproof-old-we'
        ).action 'inventory missing one resource blocks'
    }

    Invoke-RiseTest -Name 'A02: staging needs exact template relation and unique source' -Action {
        Reset-FakeCloud
        $tagOnly = [pscustomobject]@{
            name = 'IT_rg-rise-tag-only'
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/IT_rg-rise-tag-only'
            tags = @{
                imageTemplateResourceGroupName = 'rg-riseproof-old-we'
            }
            managedBy = ''
            location = 'westeurope'
        }
        $global:RISE_FAKE.Groups.Add($tagOnly)
        $global:RISE_FAKE.Resources[$tagOnly.name] =
            [System.Collections.Generic.List[object]]::new()
        $global:RISE_FAKE.Locks[$tagOnly.name] =
            [System.Collections.Generic.List[object]]::new()
        $plan = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'staging-tag.json' `
                -SkipEntra
        )
        Assert-Equal 'show' (
            Item `
                -Plan $plan `
                -Type 'StagingCandidate' `
                -Identifier 'IT_rg-rise-tag-only'
        ).action 'tag-only staging has no action'

        Reset-FakeCloud
        $global:RISE_FAKE.Resources['rg-riseproof-old-we'].Add(
            [pscustomobject]@{
                id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-riseproof-old-we/providers/Microsoft.VirtualMachineImages/imageTemplates/image-template-rise-two'
                name = 'image-template-rise-two'
                type = 'Microsoft.VirtualMachineImages/imageTemplates'
                tags = @{ 'rise-owner' = 'rise' }
                properties = @{
                    exactStagingResourceGroup =
                        '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/IT_rg-riseproof-build-template'
                }
            })
        $duplicate = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'staging-multiple.json' `
                -SkipEntra
        )
        Assert-Equal 'block' (
            Item `
                -Plan $duplicate `
                -Type 'StagingCandidate' `
                -Identifier 'IT_rg-riseproof-build-template'
        ).action 'multiple templates block the staging chain'

        Reset-FakeCloud
        $global:RISE_FAKE.FailAzPrefix =
            'resource show --ids /subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-riseproof-old-we/providers/Microsoft.VirtualMachineImages/imageTemplates/image-template-rise'
        $global:RISE_FAKE.FailAzText = 'HTTP 500'
        $unreadable = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'staging-read-fail.json' `
                -SkipEntra
        )
        $blockedTemplate = @(
            $unreadable.items | Where-Object {
                $_.type -eq 'ImageTemplate'
            }
        ) | Select-Object -First 1
        Assert-Equal 'block' $blockedTemplate.action `
            'template read failure blocks'

        Reset-FakeCloud
        $global:RISE_FAKE.Resources['rg-riseproof-old-we'][1].tags = @{
            owner = 'someone-else'
        }
        $mixedSource = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'staging-mixed-source.json' `
                -SkipEntra
        )
        Assert-Equal 'block' (
            Item `
                -Plan $mixedSource `
                -Type 'StagingCandidate' `
                -Identifier 'IT_rg-riseproof-build-template'
        ).action 'mixed source group blocks the staging chain'
    }

    Invoke-RiseTest -Name 'A03: locks need an executable parent and exact path boundary' -Action {
        Reset-FakeCloud
        $futureLock = [pscustomobject]@{
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-riseproof-future-we/providers/Microsoft.Authorization/locks/lock-rise-future'
            name = 'lock-rise-future'
            level = 'ReadOnly'
        }
        $global:RISE_FAKE.Locks['rg-riseproof-future-we'].Add($futureLock)
        $plan = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'locks-skip.json' `
                -SkipEntra
        )
        $lock = @($plan.items | Where-Object {
            $_.type -eq 'Lock' -and
            $_.identifier -like
                'rg-riseproof-future-we/lock-rise-future*'
        }) | Select-Object -First 1
        Assert-Equal 'skip' $lock.action 'lock on future group is not deleted'

        Reset-FakeCloud
        $short = [pscustomobject]@{
            name = 'rg-rise-a'
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-rise-a'
            tags = @{ 'rise-owner' = 'rise' }
            managedBy = ''
            location = 'westeurope'
        }
        $extra = [pscustomobject]@{
            name = 'rg-rise-a-extra'
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-rise-a-extra'
            tags = @{ 'rise-owner' = 'rise' }
            managedBy = ''
            location = 'westeurope'
        }
        $global:RISE_FAKE.Groups.Add($short)
        $global:RISE_FAKE.Groups.Add($extra)
        foreach ($group in @($short, $extra)) {
            $global:RISE_FAKE.Resources[$group.name] =
                [System.Collections.Generic.List[object]]::new()
            $global:RISE_FAKE.Identities[$group.name] =
                [System.Collections.Generic.List[object]]::new()
            $global:RISE_FAKE.Locks[$group.name] =
                [System.Collections.Generic.List[object]]::new()
        }
        $global:RISE_FAKE.Locks['rg-rise-a-extra'].Add(
            [pscustomobject]@{
                id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-rise-a-extra/providers/Microsoft.Authorization/locks/lock-rise-same'
                name = 'lock-rise-same'
                level = 'ReadOnly'
            })
        $pathPlan = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'locks-boundary.json' `
                -OnlyResourceGroup 'rg-rise-a' `
                -SkipEntra
        )
        Assert-Equal 0 @(
            $pathPlan.items |
                Where-Object {
                    $_.type -eq 'Lock' -and
                    $_.identifier -like '*rg-rise-a-extra*'
                }
        ).Count 'extra group does not match the shorter group'

        $global:RISE_FAKE.Locks['rg-rise-a'].Add(
            [pscustomobject]@{
                id = "$($short.id)/providers/Microsoft.Authorization/locks/lock-rise-same"
                name = 'lock-rise-same'
                level = 'ReadOnly'
            })
        $global:RISE_FAKE.Locks['rg-rise-a'].Add(
            [pscustomobject]@{
                id = "$($short.id)/providers/Microsoft.Network/virtualNetworks/v/providers/Microsoft.Authorization/locks/lock-rise-same"
                name = 'lock-rise-same'
                level = 'ReadOnly'
            })
        $sameName = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'locks-same-name.json' `
                -OnlyResourceGroup 'rg-rise-a' `
                -SkipEntra
        )
        Assert-Equal 2 @(
            $sameName.items | Where-Object {
                $_.type -eq 'Lock' -and
                $_.identifier -like
                    'rg-rise-a/lock-rise-same*'
            }
        ).Count 'locks on distinct scopes remain distinct'
    }

    Invoke-RiseTest -Name 'A04: failed reads are Onbekend, not Afwezig' -Action {
        Reset-FakeCloud
        $global:RISE_FAKE.FailAzPrefix =
            'identity show --resource-group rg-rise-identity-we'
        $global:RISE_FAKE.FailAzText = 'AuthorizationFailed: 403'
        $dry = Invoke-TeardownScript `
            -PlanName 'trust-403.json' `
            -GitHubRepository 'owner/repository' `
            -IncludeGitHub `
            -SkipEntra
        $plan = Read-Plan -Run $dry
        $run = Execute-WithHash `
            -PlanName 'trust-403-execute.json' `
            -Plan $plan `
            -Arguments @{
                IncludeGitHub = $true
            }
        Assert-Equal 3 $run.ExitCode '403 is not proof of absence'
        Assert-Equal 0 @(
            $global:RISE_FAKE.GhCalls |
                Where-Object {
                    ($_ -join ' ') -like
                        'api -X DELETE *environments*'
                }
        ).Count 'environment remains on Unknown'

        Reset-FakeCloud
        $global:RISE_FAKE.GhFailEnvironmentAfterDelete = $true
        @($global:RISE_FAKE.Groups | Where-Object {
            $_.name -in @(
                'rg-rise-name-only',
                'rg-riseproof-future-we'
            )
        }) | ForEach-Object {
            $global:RISE_FAKE.Groups.Remove($_) | Out-Null
        }
        $dry = Invoke-TeardownScript `
            -PlanName 'github-403.json' `
            -GitHubRepository 'owner/repository' `
            -IncludeGitHub `
            -SkipEntra
        $plan = Read-Plan -Run $dry
        $run = Execute-WithHash `
            -PlanName 'github-403-execute.json' `
            -Plan $plan `
            -Arguments @{
                IncludeGitHub = $true
            }
        Assert-Equal 3 $run.ExitCode 'post-DELETE 403 is Onbekend'
    }

    Invoke-RiseTest -Name 'Imageonderhoud: environment en variabele gaan pas weg als haar identiteit en credential ontbreken' -Action {
        foreach ($subject in @(
            $null,
            'repo:owner@271/repository@314:environment:azure-maintenance'
        )) {
            Reset-FakeCloud
            $global:RISE_FAKE.Groups.Clear()
            $global:RISE_FAKE.Roles.Clear()
            $global:RISE_FAKE.FederatedCredentialPresent = $false
            $global:RISE_FAKE.MaintenanceFederatedSubject = $subject
            $global:RISE_FAKE.MaintenanceEnvironment =
                @{ name = 'azure-maintenance' }
            $global:RISE_FAKE.GitHubVariables[
                'RISE_MAINTENANCE_ENVIRONMENT'] = 'azure-maintenance'
            $case = if ($subject) { 'fic' } else { 'weg' }
            $plan = Read-Plan -Run (Invoke-TeardownScript `
                -PlanName "maintenance-github-$case.json" `
                -GitHubRepository 'owner/repository' `
                -IncludeGitHub `
                -SkipEntra)
            Assert-Equal 'delete' (Item -Plan $plan `
                -Type 'GitHubEnvironment' `
                -Identifier 'azure-maintenance').action `
                'onderhoudsenvironment staat op het plan'
            Assert-Equal 'delete' (Item -Plan $plan `
                -Type 'GitHubVariable' `
                -Identifier 'RISE_MAINTENANCE_ENVIRONMENT').action `
                'onderhoudsvariabele staat op het plan'
            $run = Execute-WithHash `
                -PlanName "maintenance-github-$case-execute.json" `
                -Plan $plan `
                -Arguments @{ IncludeGitHub = $true }
            # -SkipEntra laat Entra ongecontroleerd, dus altijd exit 3.
            Assert-Equal 3 $run.ExitCode 'Entra bewust overgeslagen'
            if ($subject) {
                Assert-True -Condition (
                    $null -ne $global:RISE_FAKE.MaintenanceEnvironment
                ) 'environment blijft bij een bestaande credential'
                Assert-Equal 1 $global:RISE_FAKE.GitHubVariables.Count `
                    'variabele blijft bij een bestaande credential'
            }
            else {
                Assert-True -Condition (
                    $null -eq $global:RISE_FAKE.MaintenanceEnvironment
                ) 'onderhoudsenvironment verwijderd'
                Assert-Equal 0 $global:RISE_FAKE.GitHubVariables.Count `
                    'onderhoudsvariabele verwijderd'
            }
        }
    }

    Invoke-RiseTest -Name 'Imageonderhoud: haar rol en toewijzing met de naam van de setup horen bij RISE' -Action {
        Reset-FakeCloud
        $global:RISE_FAKE.Groups.Clear()
        $global:RISE_FAKE.Roles.Clear()
        $global:RISE_FAKE.RoleAssignments.Clear()
        $scope = '/subscriptions/00000000-0000-0000-0000-000000000000'
        $roleName = 'RISE Image Maintenance Read'
        $roleId = Get-RiseStableGuid -Value (
            "rise-maintenance-role|$($scope.Split('/')[-1])|$roleName")
        $global:RISE_FAKE.Roles.Add([pscustomobject]@{
            id = "$scope/providers/Microsoft.Authorization/roleDefinitions/$roleId"
            name = $roleId
            roleName = $roleName
            description = 'RISE-OWNED: image maintenance'
            assignableScopes = @($scope)
            permissions = @()
        })
        $name = Get-RiseStableGuid -Value (
            "rise-maintenance-assignment|$scope|principal-maintenance|$roleId")
        $global:RISE_FAKE.RoleAssignments.Add([pscustomobject]@{
            id = "$scope/providers/Microsoft.Authorization/roleAssignments/$name"
            name = $name
            roleDefinitionId = "$scope/providers/Microsoft.Authorization/roleDefinitions/$roleId"
            roleDefinitionName = $roleName
            principalId = 'principal-maintenance'
            principalType = 'ServicePrincipal'
            scope = $scope
            description = 'RISE-OWNED: image maintenance'
        })
        $plan = Read-Plan -Run (Invoke-TeardownScript `
            -PlanName 'maintenance-role.json' `
            -SkipEntra)
        foreach ($type in @('RoleAssignment', 'RoleDefinition')) {
            Assert-Equal 1 @($plan.items | Where-Object {
                $_.type -eq $type -and $_.action -eq 'delete'
            }).Count "onderhouds-$type wordt opgeruimd"
        }
    }

    Invoke-RiseTest -Name 'A05: Entra requires join deviceId, tenant and exact identity' -Action {
        Reset-FakeCloud
        @($global:RISE_FAKE.Groups | Where-Object {
            $_.name -in @(
                'rg-rise-name-only',
                'rg-riseproof-future-we'
            )
        }) | ForEach-Object {
            $global:RISE_FAKE.Groups.Remove($_) | Out-Null
        }
        $global:RISE_FAKE.GraphReachable = $true
        $deviceId = '00000000-0000-0000-0000-000000000011'
        $global:RISE_FAKE.GraphDevices.Add(
            [pscustomobject]@{
                id = 'object-one'
                deviceId = $deviceId
                displayName = 'r1234567890abc1'
                trustType = 'AzureAd'
            })
        $file = Get-TestRuntimePath -Name 'devices.json'
        @(
            @{
                deviceId = $deviceId
                displayName = 'r1234567890abc1'
                vmName = 'r1234567890abc1'
                directoryTenantId =
                    '00000000-0000-0000-0000-000000000000'
            }
        ) | ConvertTo-Json -Depth 5 |
            Set-Content -LiteralPath $file -Encoding utf8NoBOM
        $dry = Invoke-TeardownScript `
            -PlanName 'device-plan.json' `
            -DeviceIdFile $file `
            -GitHubRepository 'owner/repository'
        $plan = Read-Plan -Run $dry
        $device = @($plan.items | Where-Object {
            $_.type -eq 'EntraDevice'
        }) | Select-Object -First 1
        Assert-Equal 'delete' $device.action 'valid join record is planned'
        Assert-True -Condition (
            $device.reason -like '*kan onomkeerbaar zijn*'
        ) 'irreversibility warning is in the plan and hash'

        foreach ($bad in @(
            @{ deviceId = 'object-one'; displayName = 'x'; vmName = 'vm-rise'; directoryTenantId = '00000000-0000-0000-0000-000000000000' },
            @{ deviceId = 'not-a-guid'; displayName = 'x'; vmName = 'vm-rise'; directoryTenantId = '00000000-0000-0000-0000-000000000000' },
            @{ deviceId = $deviceId; displayName = 'x'; vmName = 'vm-rise'; directoryTenantId = '00000000-0000-0000-0000-000000000099' }
        )) {
            @($bad) | ConvertTo-Json -Depth 5 |
                Set-Content -LiteralPath $file -Encoding utf8NoBOM
            $invalid = Invoke-TeardownScript `
                -PlanName "device-$([guid]::NewGuid()).json" `
                -DeviceIdFile $file `
                -GitHubRepository 'owner/repository'
            Assert-Equal 1 $invalid.ExitCode 'invalid device record is rejected'
        }

        Reset-FakeCloud
        $global:RISE_FAKE.GraphReachable = $true
        $global:RISE_FAKE.GraphDevices.Add(
            [pscustomobject]@{
                id = 'object-mismatch'
                deviceId = $deviceId
                displayName = 'unexpected-name'
                trustType = 'ServerAd'
            })
        @(
            @{
                deviceId = $deviceId
                displayName = 'r1234567890abc1'
                vmName = 'r1234567890abc1'
                directoryTenantId =
                    '00000000-0000-0000-0000-000000000000'
            }
        ) | ConvertTo-Json -Depth 5 |
            Set-Content -LiteralPath $file -Encoding utf8NoBOM
        $mismatch = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'device-mismatch.json' `
                -DeviceIdFile $file `
                -GitHubRepository 'owner/repository'
        )
        Assert-Equal 'skip' @(
            $mismatch.items |
                Where-Object { $_.type -eq 'EntraDevice' }
        )[0].action 'displayName or trustType mismatch is skipped'

        Reset-FakeCloud
        $global:RISE_FAKE.GraphReachable = $true
        $global:RISE_FAKE.GraphDeviceReturnMismatchedId = $true
        $global:RISE_FAKE.GraphDevices.Add(
            [pscustomobject]@{
                id = 'object-wrong-id'
                deviceId = $deviceId
                displayName = 'r1234567890abc1'
                trustType = 'AzureAd'
            })
        $wrongId = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'device-returned-id-mismatch.json' `
                -DeviceIdFile $file `
                -GitHubRepository 'owner/repository'
        )
        Assert-Equal 'skip' @(
            $wrongId.items |
                Where-Object { $_.type -eq 'EntraDevice' }
        )[0].action 'a mismatched returned deviceId is skipped'
    }

    Invoke-RiseTest -Name 'A06: every Execute requires complete GitHub run data' -Action {
        Reset-FakeCloud
        $dry = Invoke-TeardownScript `
            -PlanName 'runs-no-repo.json' `
            -SkipEntra
        $runItem = Item `
            -Plan (Read-Plan -Run $dry) `
            -Type 'GitHubRuns' `
            -Identifier 'ontbrekende repository'
        Assert-Equal 'block' $runItem.action 'dry run reports missing repository'
        $arguments = @{
            SubscriptionId =
                '00000000-0000-0000-0000-000000000000'
            AllowedSubscriptionsFile = New-TestAllowedSubscriptions
            PlanFile = Get-TestRuntimePath -Name 'runs-missing-execute.json'
            Execute = $true
            ConfirmPlanHash = ('0' * 64)
            SkipEntra = $true
        }
        $global:RISE_SCRIPT_EXIT_CODE = 1
        [void] (. (Join-Path $script:RepositoryRoot `
            'deploy\teardown\Remove-RiseAzure.ps1') @arguments *>&1)
        Assert-Equal 1 $global:RISE_SCRIPT_EXIT_CODE `
            'Execute without repository is refused'

        foreach ($status in @(
            'queued',
            'in_progress',
            'waiting',
            'pending',
            'requested'
        )) {
            Reset-FakeCloud
            $global:RISE_FAKE.GitHubRuns[$status] = @(
                @{ databaseId = 1; status = $status }
            )
            $plan = Read-Plan -Run (
                Invoke-TeardownScript `
                    -PlanName "run-$status.json" `
                    -GitHubRepository 'owner/repository' `
                    -SkipEntra
            )
            Assert-Equal 'block' (
                Item `
                    -Plan $plan `
                    -Type 'GitHubRuns' `
                    -Identifier 'owner/repository'
            ).action "$status blocks"
        }
        foreach ($mode in @('Null', 'Invalid')) {
            Reset-FakeCloud
            $global:RISE_FAKE.GhRunJsonMode = $mode
            $plan = Read-Plan -Run (
                Invoke-TeardownScript `
                    -PlanName "run-$mode.json" `
                    -GitHubRepository 'owner/repository' `
                    -SkipEntra
            )
            Assert-Equal 'block' (
                Item `
                    -Plan $plan `
                    -Type 'GitHubRuns' `
                    -Identifier 'owner/repository'
            ).action "$mode result blocks"
        }
        Reset-FakeCloud
        $global:RISE_FAKE.GitHubRuns.queued = @(
            1..100 | ForEach-Object {
                @{ databaseId = $_; status = 'queued' }
            }
        )
        $plan = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'run-100.json' `
                -GitHubRepository 'owner/repository' `
                -SkipEntra
        )
        Assert-Equal 'block' (
            Item `
                -Plan $plan `
                -Type 'GitHubRuns' `
                -Identifier 'owner/repository'
        ).action '100 rows are treated as incomplete'
    }

    Invoke-RiseTest -Name 'A07: plan export is optional, CreateNew and ID-free' -Action {
        Reset-FakeCloud
        $arguments = @{
            SubscriptionId =
                '00000000-0000-0000-0000-000000000000'
            AllowedSubscriptionsFile = New-TestAllowedSubscriptions
            SkipEntra = $true
            GitHubRepository = 'owner/repository'
        }
        $global:RISE_SCRIPT_EXIT_CODE = 1
        [void] (. (Join-Path $script:RepositoryRoot `
            'deploy\teardown\Remove-RiseAzure.ps1') @arguments *>&1)
        Assert-Equal 0 $global:RISE_SCRIPT_EXIT_CODE `
            'dry run needs no PlanFile'

        $existing = Get-TestRuntimePath -Name 'existing-plan.json'
        'existing' | Set-Content -LiteralPath $existing -Encoding utf8NoBOM
        $arguments.PlanFile = $existing
        $global:RISE_SCRIPT_EXIT_CODE = 1
        [void] (. (Join-Path $script:RepositoryRoot `
            'deploy\teardown\Remove-RiseAzure.ps1') @arguments *>&1)
        Assert-Equal 1 $global:RISE_SCRIPT_EXIT_CODE `
            'existing plan is never overwritten'
        Assert-Equal 'existing' (
            (Get-Content -LiteralPath $existing -Raw).Trim()
        ) 'existing file stays unchanged'

        Reset-FakeCloud
        $run = Invoke-TeardownScript `
            -PlanName 'id-free.json' `
            -SkipEntra `
            -GitHubRepository 'owner/repository'
        $text = Get-Content -LiteralPath $run.PlanPath -Raw
        Assert-True -Condition (
            -not $text.Contains(
                '00000000-0000-0000-0000-000000000000')
        ) 'export has no subscription or tenant ID'

        $junction = Get-TestRuntimePath -Name 'repo-link'
        $target = Join-Path $script:RepositoryRoot 'deploy\tests'
        New-Item `
            -ItemType Junction `
            -Path $junction `
            -Target $target |
            Out-Null
        $arguments.PlanFile = Join-Path $junction 'linked-plan.json'
        $global:RISE_SCRIPT_EXIT_CODE = 1
        [void] (. (Join-Path $script:RepositoryRoot `
            'deploy\teardown\Remove-RiseAzure.ps1') @arguments *>&1)
        Assert-Equal 1 $global:RISE_SCRIPT_EXIT_CODE `
            'reparse path resolving into repository is refused'
    }

    Invoke-RiseTest -Name 'A08: residual inventory is bound to the hash and reread' -Action {
        Reset-FakeCloud
        $dry = Invoke-TeardownScript `
            -PlanName 'residual.json' `
            -SkipEntra `
            -GitHubRepository 'owner/repository'
        $plan = Read-Plan -Run $dry
        $group = Item `
            -Plan $plan `
            -Type 'ResourceGroup' `
            -Identifier 'rg-riseproof-old-we'
        Assert-True -Condition (
            $group.PSObject.Properties.Name -notcontains 'fingerprint'
        ) 'public plan does not export the internal hash fields'
        $global:RISE_FAKE.MutateNextResourceListGroup =
            'rg-riseproof-old-we'
        $global:RISE_FAKE.Mutation = {
            $global:RISE_FAKE.Resources['rg-riseproof-old-we'].Add(
                [pscustomobject]@{
                    id = '/changed-between-snapshots'
                    name = 'changed'
                    type = 'Microsoft.Storage/storageAccounts'
                    tags = @{ 'rise-owner' = 'rise' }
                })
        }
        $run = Execute-WithHash `
            -PlanName 'residual-execute.json' `
            -Plan $plan
        Assert-Equal 1 $run.ExitCode 'hash mismatch after inventory change'
        Assert-Equal 0 @(Get-AzMutationCalls).Count `
            'no delete after changed inventory'
    }

    Invoke-RiseTest -Name 'A09: subscription objects use exact names, IDs and scopes' -Action {
        Reset-FakeCloud
        $global:RISE_FAKE.Budgets.Add(
            [pscustomobject]@{
                id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Consumption/budgets/rise-proof-budget'
                name = 'rise-proof-budget'
                notifications = @{
                    'rise-owned-actual-80' = @{
                        enabled = $true
                    }
                }
            })
        $global:RISE_FAKE.Budgets.Add(
            [pscustomobject]@{
                id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Consumption/budgets/rise-other-budget'
                name = 'rise-other-budget'
            })
        $global:RISE_FAKE.PolicyAssignments.Clear()
        $global:RISE_FAKE.PolicyAssignments.Add(
            [pscustomobject]@{
                id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/other/providers/Microsoft.Authorization/policyAssignments/rise-allowed-locations'
                name = 'rise-allowed-locations'
                description = 'RISE-OWNED assignment'
            })
        $plan = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'exact-objects.json' `
                -SkipEntra `
                -GitHubRepository 'owner/repository'
        )
        $budget = Item `
            -Plan $plan `
            -Type 'Budget' `
            -Identifier 'rise-proof-budget'
        Assert-Equal 'delete' $budget.action `
            'exact budget with rise-owned marker is delete'
        [void] (Execute-WithHash `
            -PlanName 'budget-rise-owned-execute.json' `
            -Plan $plan)
        Assert-Equal 1 @(
            $global:RISE_FAKE.Calls | Where-Object {
                $line = $_ -join ' '
                $line -like
                    'rest --method delete *providers/Microsoft.Consumption/budgets/rise-proof-budget*'
            }
        ).Count 'budget with marker reaches delete'
        Assert-Equal 0 @(
            $plan.items | Where-Object {
                $_.identifier -eq 'rise-other-budget'
            }
        ).Count 'prefix-only budget is ignored'
        Assert-Equal 'skip' (
            Item `
                -Plan $plan `
                -Type 'PolicyAssignment' `
                -Identifier 'rise-allowed-locations'
        ).action 'assignment on group scope is not deleted'

        Reset-FakeCloud
        $global:RISE_FAKE.Budgets.Add(
            [pscustomobject]@{
                id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Consumption/budgets/rise-proof-budget'
                name = 'rise-proof-budget'
                notifications = @{
                    'rise-owned-actual-80' = @{}
                }
            })
        $global:RISE_FAKE.Budgets.Add(
            [pscustomobject]@{
                id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Consumption/budgets/rise-proof-budget'
                name = 'rise-proof-budget'
                notifications = @{
                    'rise-owned-actual-80' = @{}
                }
            })
        $plan = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'duplicate-exact.json' `
                -SkipEntra
        )
        Assert-Equal 'block' (
            Item `
                -Plan $plan `
                -Type 'Budget' `
                -Identifier 'rise-proof-budget'
        ).action 'duplicate exact object is blocked'

        Reset-FakeCloud
        $global:RISE_FAKE.Budgets.Add(
                [pscustomobject]@{
                    id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Consumption/budgets/rise-proof-budget'
                    name = 'rise-proof-budget'
                    notifications = @{
                        Actual_GreaterThan_80_Percent = @{}
                    }
                })
        $unowned = Read-Plan -Run (
                Invoke-TeardownScript `
                    -PlanName 'budget-without-rise-marker.json' `
                    -SkipEntra `
                    -GitHubRepository 'owner/repository'
        )
        Assert-Equal 'skip' (
                Item `
                    -Plan $unowned `
                    -Type 'Budget' `
                    -Identifier 'rise-proof-budget'
        ).action 'same-name budget without rise-owned marker stays'
        [void] (Execute-WithHash `
                -PlanName 'budget-without-rise-marker-execute.json' `
                -Plan $unowned)
        Assert-Equal 0 @(
                $global:RISE_FAKE.Calls | Where-Object {
                    $line = $_ -join ' '
                    $line -like
                        'rest --method delete *providers/Microsoft.Consumption/budgets/rise-proof-budget*'
                }
        ).Count 'budget without marker emits no delete'

        Reset-FakeCloud
        $global:RISE_FAKE.Roles[0].id =
            '/subscriptions/00000000-0000-0000-0000-000000000099/providers/Microsoft.Authorization/roleDefinitions/foreign-proof'
        $plan = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'foreign-role-subscription.json' `
                -SkipEntra
        )
        Assert-Equal 'block' (
            Item `
                -Plan $plan `
                -Type 'RoleDefinition' `
                -Identifier 'RISE Proof Contributor'
        ).action 'role from another subscription is not deleted'
    }

    Invoke-RiseTest -Name 'A9b: de smalle netwerkrol van Image Builder wordt als RISE-rol aangewezen' -Action {
        Reset-FakeCloud
        $global:RISE_FAKE.Roles.Add(
            [pscustomobject]@{
                id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/role-definition-network'
                name = 'role-definition-network'
                roleName = 'RISE Image Builder Network'
                description = 'RISE-OWNED Image Builder Network'
                assignableScopes = @(
                    '/subscriptions/00000000-0000-0000-0000-000000000000'
                )
                permissions = @(
                    [pscustomobject]@{
                        actions = @(
                            'Microsoft.Network/virtualNetworks/read'
                        )
                        notActions = @()
                        dataActions = @()
                        notDataActions = @()
                    }
                )
            })
        $plan = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'network-role.json' `
                -SkipEntra
        )
        Assert-Equal 'delete' (
            Item `
                -Plan $plan `
                -Type 'RoleDefinition' `
                -Identifier 'RISE Image Builder Network'
        ).action 'de netwerkrol met RISE-OWNED-kenmerk wordt verwijderd'

        Reset-FakeCloud
        $global:RISE_FAKE.Roles.Add(
            [pscustomobject]@{
                id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/role-definition-network'
                name = 'role-definition-network'
                roleName = 'RISE Image Builder Network'
                description = 'zonder kenmerk'
                assignableScopes = @(
                    '/subscriptions/00000000-0000-0000-0000-000000000000'
                )
                permissions = @()
            })
        $unowned = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'network-role-unowned.json' `
                -SkipEntra
        )
        Assert-True -Condition (
            (Item `
                -Plan $unowned `
                -Type 'RoleDefinition' `
                -Identifier 'RISE Image Builder Network').action -ne 'delete'
        ) 'een rol met die naam maar zonder RISE-OWNED-kenmerk blijft staan'
    }

    Invoke-RiseTest -Name 'A10: role is blocked by an unplanned assignment in skipped scope' -Action {
        Reset-FakeCloud
        $assignment = [pscustomobject]@{
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleAssignments/foreign-scope'
            name = 'not-deterministic'
            roleDefinitionId =
                '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/role-definition-proof'
            roleDefinitionName = 'RISE Proof Contributor'
            principalId = 'principal-proof'
            principalType = 'ServicePrincipal'
            scope =
                '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-rise-name-only'
            description = ''
        }
        $global:RISE_FAKE.RoleAssignments.Add($assignment)
        $plan = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'role-dependency.json' `
                -SkipEntra
        )
        Assert-Equal 'block' (
            Item `
                -Plan $plan `
                -Type 'RoleDefinition' `
                -Identifier 'RISE Proof Contributor'
        ).action 'unreviewed assignment in skipped group blocks role'

        Reset-FakeCloud
        $dry = Invoke-TeardownScript `
            -PlanName 'role-delete-dependency.json' `
            -SkipEntra `
            -GitHubRepository 'owner/repository'
        $global:RISE_FAKE.FailAzPrefix =
            'role assignment delete --ids '
        $global:RISE_FAKE.FailAzText = 'HTTP 500'
        $run = Execute-WithHash `
            -PlanName 'role-delete-dependency-execute.json' `
            -Plan (Read-Plan -Run $dry)
        Assert-Equal 3 $run.ExitCode `
            'failed assignment keeps role definition blocked'
    }

    Invoke-RiseTest -Name 'A11: final postcheck corrects a false Removed outcome' -Action {
        Reset-FakeCloud
        [void] $global:RISE_FAKE.KeepGroups.Add(
            'rg-riseproof-old-we')
        $dry = Invoke-TeardownScript `
            -PlanName 'postcheck-group.json' `
            -SkipEntra `
            -GitHubRepository 'owner/repository'
        $plan = Read-Plan -Run $dry
        $run = Execute-WithHash `
            -PlanName 'postcheck-group-execute.json' `
            -Plan $plan
        Assert-Equal 3 $run.ExitCode 'remaining group is blocked'
        Assert-True -Condition (
            @($global:RISE_FAKE.Groups | Where-Object {
                $_.name -eq 'rg-riseproof-old-we'
            }).Count -eq 1
        ) 'remaining group stays present'
        [void] $global:RISE_FAKE.KeepGroups.Clear()

        Reset-FakeCloud
        [void] $global:RISE_FAKE.KeepResourceIds.Add(
            '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-riseproof-old-we/providers/Microsoft.VirtualMachineImages/imageTemplates/image-template-rise')
        $dry = Invoke-TeardownScript `
            -PlanName 'postcheck-template.json' `
            -SkipEntra `
            -GitHubRepository 'owner/repository'
        $run = Execute-WithHash `
            -PlanName 'postcheck-template-execute.json' `
            -Plan (Read-Plan -Run $dry)
        Assert-Equal 3 $run.ExitCode 'delete success but present object is blocked'

        Reset-FakeCloud
        @($global:RISE_FAKE.Groups | Where-Object {
            $_.name -in @(
                'rg-rise-name-only',
                'rg-riseproof-future-we'
            )
        }) | ForEach-Object {
            $global:RISE_FAKE.Groups.Remove($_) | Out-Null
        }
        $global:RISE_FAKE.GraphReachable = $true
        $global:RISE_FAKE.GraphDeletedItemsFailure = $true
        $global:RISE_FAKE.GraphServicePrincipals.Add(
            [pscustomobject]@{
                id = 'different-principal-object'
                appId = 'principal-proof'
            })
        $global:RISE_FAKE.GraphDevices.Add(
            [pscustomobject]@{
                id = 'object-postcheck'
                deviceId =
                    '00000000-0000-0000-0000-000000000011'
                displayName = 'r1234567890abc1'
                trustType = 'AzureAd'
            })
        $deviceFile = Get-TestRuntimePath -Name 'postcheck-devices.json'
        @(
            @{
                deviceId =
                    '00000000-0000-0000-0000-000000000011'
                displayName = 'r1234567890abc1'
                vmName = 'r1234567890abc1'
                directoryTenantId =
                    '00000000-0000-0000-0000-000000000000'
            }
        ) | ConvertTo-Json -Depth 5 |
            Set-Content -LiteralPath $deviceFile -Encoding utf8NoBOM
        $dry = Invoke-TeardownScript `
            -PlanName 'postcheck-device-plan.json' `
            -DeviceIdFile $deviceFile `
            -GitHubRepository 'owner/repository'
        $transcriptPath = Get-TestRuntimePath `
            -Name 'postcheck-device-output.txt'
        Start-Transcript -Path $transcriptPath -Force | Out-Null
        try {
            $run = Invoke-TeardownScript `
                -PlanName 'postcheck-device-execute.json' `
                -DeviceIdFile $deviceFile `
                -GitHubRepository 'owner/repository' `
                -Execute `
                -ConfirmPlanHash (Read-Plan -Run $dry).sha256
        }
        finally {
            Stop-Transcript | Out-Null
        }
        Assert-Equal 1 $global:RISE_FAKE.GraphDeleteCount `
            'device DELETE is issued once'
        Assert-Equal 3 $run.ExitCode `
            'deletedItems 403 keeps restoration Unknown'
        Assert-True -Condition (
            (Get-Content -LiteralPath $transcriptPath -Raw) -match
                'ander ID terug'
        ) 'returned managed-identity principal ID is checked'
    }

    Invoke-RiseTest -Name 'A13: ARM pagination rejects external and repeated nextLink' -Action {
        Reset-FakeCloud
        $originalRestMethod =
            ${function:global:Invoke-RestMethod}
        try {
        function global:Invoke-RestMethod {
            param(
                [string] $Method,
                [string] $Uri,
                [hashtable] $Headers
            )
            if ($Uri -like '*/providers/Microsoft.Authorization/permissions?*') {
                return @{
                    value = @(
                        @{ actions = @('*'); notActions = @() }
                    )
                    nextLink = 'https://example.invalid/permissions'
                }
            }
            throw 'unexpected'
        }
        $external = Get-RiseEffectivePermissions `
            -SubscriptionId '00000000-0000-0000-0000-000000000000' `
            -AllowFailure
        Assert-True -Condition (-not $external.Success) `
            'external nextLink makes permissions incomplete'

        Reset-FakeCloud
        function global:Invoke-RestMethod {
            param(
                [string] $Method,
                [string] $Uri,
                [hashtable] $Headers
            )
            if ($Uri -like '*/providers/Microsoft.Authorization/permissions?*') {
                return @{
                    value = @(
                        @{ actions = @('*'); notActions = @() }
                    )
                    nextLink =
                        "$Uri&page=1"
                }
            }
            return @{
                value = @(
                    @{ actions = @('*'); notActions = @() }
                )
                nextLink =
                    "$Uri&page=1"
            }
        }
        $loop = Get-RiseEffectivePermissions `
            -SubscriptionId '00000000-0000-0000-0000-000000000000' `
            -AllowFailure
        Assert-True -Condition (-not $loop.Success) `
            'repeated nextLink is rejected'
        }
        finally {
            Set-Item `
                -Path Function:global:Invoke-RestMethod `
                -Value $originalRestMethod
        }
    }

    Invoke-RiseTest -Name 'A15: Azure-complete and Azure-incomplete statuses are distinct' -Action {
        Reset-FakeCloud
        $dry = Invoke-TeardownScript `
            -PlanName 'status-incomplete.json' `
            -SkipEntra `
            -GitHubRepository 'owner/repository'
        $statusTranscript = Get-TestRuntimePath `
            -Name 'status-incomplete-output.txt'
        Start-Transcript -Path $statusTranscript -Force | Out-Null
        try {
            $run = Execute-WithHash `
                -PlanName 'status-incomplete-execute.json' `
                -Plan (Read-Plan -Run $dry)
        }
        finally {
            Stop-Transcript | Out-Null
        }
        $transcript = Get-Content `
            -LiteralPath $statusTranscript `
            -Raw
        Assert-True -Condition (
            $transcript -like '*Azure onvolledig*' -and
            $run.ExitCode -eq 3
        ) 'incomplete scope reports the exact status and exitcode'

        Reset-FakeCloud
        $global:RISE_FAKE.GraphReachable = $false
        @($global:RISE_FAKE.Groups | Where-Object {
            $_.name -in @(
                'rg-rise-name-only',
                'rg-riseproof-future-we'
            )
        }) | ForEach-Object {
            $global:RISE_FAKE.Groups.Remove($_) | Out-Null
        }
        $dry = Invoke-TeardownScript `
            -PlanName 'status-entra.json' `
            -GitHubRepository 'owner/repository'
        $entraTranscript = Get-TestRuntimePath `
            -Name 'status-entra-output.txt'
        Start-Transcript -Path $entraTranscript -Force | Out-Null
        try {
            $run = Invoke-TeardownScript `
                -PlanName 'status-entra-execute.json' `
                -GitHubRepository 'owner/repository' `
                -Execute `
                -ConfirmPlanHash (Read-Plan -Run $dry).sha256
        }
        finally {
            Stop-Transcript | Out-Null
        }
        Assert-True -Condition (
            (Get-Content `
                -LiteralPath $entraTranscript `
                -Raw) -like
                '*Azure klaar, Entra niet geverifieerd*'
        ) 'Entra-unknown final status is explicit'
        Assert-Equal 3 $run.ExitCode `
            'Azure-complete with Entra unknown remains 3'
    }

    Invoke-RiseTest -Name 'R3 A1: template, source and staging share one blocking decision' -Action {
        Reset-FakeCloud
        $plan = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'r3-staging-excluded.json' `
                -SkipEntra `
                -GitHubRepository 'owner/repository' `
                -ExcludeResourceGroup @(
                    'IT_rg-riseproof-build-template'
                )
        )
        Assert-Equal 'block' (
            Item `
                -Plan $plan `
                -Type 'ImageTemplate' `
                -Identifier (
                    @($plan.items | Where-Object {
                        $_.type -eq 'ImageTemplate'
                    })[0].identifier
                )
        ).action 'excluded staging blocks template deletion'
        Assert-Equal 'block' (
            Item `
                -Plan $plan `
                -Type 'ResourceGroup' `
                -Identifier 'rg-riseproof-old-we'
        ).action 'excluded staging blocks source group'
        $run = Execute-WithHash `
            -PlanName 'r3-staging-excluded-execute.json' `
            -Plan $plan `
            -Arguments @{
                ExcludeResourceGroup = @(
                    'IT_rg-riseproof-build-template'
                )
            }
        Assert-Equal 0 @(
            $global:RISE_FAKE.Calls |
                Where-Object {
                    ($_ -join ' ') -like
                        'resource delete *image-template-rise*'
                }
        ).Count 'no template delete for excluded staging'

        Reset-FakeCloud
        $global:RISE_FAKE.Locks['rg-riseproof-old-we'].Add(
            [pscustomobject]@{
                id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-riseproof-old-we/providers/Microsoft.Authorization/locks/lock-rise-old'
                name = 'lock-rise-old'
                level = 'ReadOnly'
                notes = 'RISE-OWNED old proof'
            })
        $global:RISE_FAKE.FailAzPrefix =
            'resource show --ids /subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-riseproof-old-we/providers/Microsoft.VirtualMachineImages/imageTemplates/image-template-rise'
        $global:RISE_FAKE.FailAzText = 'HTTP 500'
        $unreadable = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'r3-expired-template-unreadable.json' `
                -SkipEntra `
                -GitHubRepository 'owner/repository'
        )
        Assert-Equal 0 @(
            $unreadable.items | Where-Object {
                $_.identifier -like 'rg-riseproof-old-we/*' -or
                $_.identifier -eq 'rg-riseproof-old-we' } |
                Where-Object { $_.action -eq 'delete' }
        ).Count 'unreadable expired template produces no source deletes'
    }

    Invoke-RiseTest -Name 'R3 A2: list shape is strict for every destructive dependency' -Action {
        $badShapes = @(
            'Empty',
            'Object',
            'NullElement',
            'MissingId',
            'DuplicateId',
            'Truncated'
        )
        foreach ($case in @(
            @{ Prefix = 'group list'; Type = 'Inventory' },
            @{ Prefix = 'lock list'; Type = 'Inventory' },
            @{ Prefix = 'resource list'; Type = 'ResourceGroup' },
            @{ Prefix = 'role assignment list'; Type = 'RoleDefinition' }
        )) {
            foreach ($mode in $badShapes) {
                Reset-FakeCloud
                $global:RISE_FAKE.AzListJsonPrefix = $case.Prefix
                $global:RISE_FAKE.AzListJsonMode = $mode
                $plan = Read-Plan -Run (
                    Invoke-TeardownScript `
                        -PlanName "r3-list-$($case.Type)-$mode.json" `
                        -SkipEntra `
                        -GitHubRepository 'owner/repository'
                )
                Assert-True -Condition (
                    @($plan.items | Where-Object {
                        $_.type -eq $case.Type -and
                        $_.action -eq 'block'
                    }).Count -gt 0
                ) "$($case.Prefix) $mode blocks dependent deletes"
            }
        }
        foreach ($mode in @(
            'Empty',
            'Object',
            'NullElement',
            'MissingId',
            'DuplicateId',
            'Invalid'
        )) {
            Reset-FakeCloud
            $global:RISE_FAKE.GhRunJsonMode = $mode
            $plan = Read-Plan -Run (
                Invoke-TeardownScript `
                    -PlanName "r3-runs-$mode.json" `
                    -SkipEntra `
                    -GitHubRepository 'owner/repository'
            )
            Assert-Equal 'block' (
                Item `
                    -Plan $plan `
                    -Type 'GitHubRuns' `
                    -Identifier 'owner/repository'
            ).action "GitHub runs $mode blocks"
        }

        foreach ($mode in @('MissingType', 'WrongScope')) {
            Reset-FakeCloud
            $global:RISE_FAKE.AzListJsonPrefix = 'resource list'
            $global:RISE_FAKE.AzListJsonMode = $mode
            $plan = Read-Plan -Run (
                Invoke-TeardownScript `
                    -PlanName "r3-resource-row-$mode.json" `
                    -SkipEntra `
                    -GitHubRepository 'owner/repository'
            )
            Assert-True -Condition (
                @($plan.items | Where-Object {
                    $_.type -eq 'ResourceGroup' -and
                    $_.action -eq 'block'
                }).Count -gt 0
            ) "resource row $mode blocks the affected group"
        }

        Reset-FakeCloud
        $global:RISE_FAKE.AzListJsonPrefix =
            'role assignment list'
        $global:RISE_FAKE.AzListJsonMode =
            'MissingAssignmentField'
        $plan = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'r3-assignment-missing-field.json' `
                -SkipEntra `
                -GitHubRepository 'owner/repository'
        )
        Assert-Equal 'block' (
            Item `
                -Plan $plan `
                -Type 'RoleDefinition' `
                -Identifier 'RISE Proof Contributor'
        ).action 'missing role-assignment field blocks dependent role'

        Reset-FakeCloud
        $global:RISE_FAKE.RoleAssignments.Add(
            [pscustomobject]@{
                id = '/providers/Microsoft.Management/managementGroups/example/providers/Microsoft.Authorization/roleAssignments/inherited'
                name = 'inherited'
                roleDefinitionId =
                    '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/role-definition-proof'
                roleDefinitionName = 'RISE Proof Contributor'
                principalId = 'external-principal'
                principalType = 'ServicePrincipal'
                scope =
                    '/providers/Microsoft.Management/managementGroups/example'
                description = 'external inherited grant'
            })
        $plan = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'r3-inherited-assignment.json' `
                -SkipEntra `
                -GitHubRepository 'owner/repository'
        )
        Assert-True -Condition (
            @($plan.items | Where-Object {
                $_.type -eq 'RoleAssignment' -and
                $_.action -eq 'skip'
            }).Count -gt 0
        ) 'a valid parent-scope assignment stays non-candidate, not Unknown'
    }

    Invoke-RiseTest -Name 'R3 A4: locks need notes, exact inventory and safe transitions' -Action {
        Reset-FakeCloud
        $groupId =
            '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-rise-identity-we'
        $global:RISE_FAKE.Locks['rg-rise-identity-we'].Add(
            [pscustomobject]@{
                id = "$groupId/providers/Microsoft.Authorization/locks/lock-rise-second"
                name = 'lock-rise-second'
                level = 'ReadOnly'
                notes = 'RISE-OWNED second test lock'
            })
        $dry = Invoke-TeardownScript `
            -PlanName 'r3-two-locks.json' `
            -OnlyResourceGroup 'rg-rise-identity-we' `
            -GitHubRepository 'owner/repository' `
            -SkipEntra
        $plan = Read-Plan -Run $dry
        $run = Execute-WithHash `
            -PlanName 'r3-two-locks-execute.json' `
            -Plan $plan `
            -Arguments @{
                OnlyResourceGroup = 'rg-rise-identity-we'
            }
        Assert-Equal 2 @(
            $global:RISE_FAKE.Calls |
                Where-Object {
                    ($_ -join ' ') -like 'lock delete *'
                }
        ).Count 'both verified own locks are deleted'
        Assert-Equal 1 @(
            $global:RISE_FAKE.Calls |
                Where-Object {
                    ($_ -join ' ') -like
                        'group delete --name rg-rise-identity-we *'
                }
        ).Count 'group follows both lock deletes'

        Reset-FakeCloud
        $second = [pscustomobject]@{
            id = "$groupId/providers/Microsoft.Authorization/locks/lock-rise-second"
            name = 'lock-rise-second'
            level = 'ReadOnly'
            notes = 'RISE-OWNED second test lock'
        }
        $global:RISE_FAKE.Locks['rg-rise-identity-we'].Add($second)
        $dry = Invoke-TeardownScript `
            -PlanName 'r3-lock-transition.json' `
            -OnlyResourceGroup 'rg-rise-identity-we' `
            -GitHubRepository 'owner/repository' `
            -SkipEntra
        $plan = Read-Plan -Run $dry
        $firstId =
            @(
                $global:RISE_FAKE.Locks[
                    'rg-rise-identity-we'
                ] |
                    Sort-Object name
            )[0].id
        $global:RISE_FAKE.MutateAfterLockDeleteId = $firstId
        $global:RISE_FAKE.Mutation = {
            $global:RISE_FAKE.Locks['rg-rise-identity-we'].Add(
                [pscustomobject]@{
                    id = "$groupId/providers/Microsoft.Authorization/locks/foreign-new"
                    name = 'foreign-new'
                    level = 'ReadOnly'
                    notes = 'external'
                })
        }
        $run = Execute-WithHash `
            -PlanName 'r3-lock-transition-execute.json' `
            -Plan $plan `
            -Arguments @{
                OnlyResourceGroup = 'rg-rise-identity-we'
            }
        Assert-Equal 1 @(
            $global:RISE_FAKE.Calls |
                Where-Object {
                    ($_ -join ' ') -like 'lock delete *'
                }
        ).Count 'a new foreign lock stops the next delete'
        Assert-Equal 0 @(
            $global:RISE_FAKE.Calls |
                Where-Object {
                    ($_ -join ' ') -like
                        'group delete --name rg-rise-identity-we *'
                }
        ).Count 'group delete is blocked after unexpected lock'

        Reset-FakeCloud
        $global:RISE_FAKE.Locks['rg-rise-identity-we'][0].notes = ''
        $missingNotes = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'r3-lock-notes.json' `
                -OnlyResourceGroup 'rg-rise-identity-we' `
                -SkipEntra
        )
        Assert-Equal 'block' (
            Item `
                -Plan $missingNotes `
                -Type 'ResourceGroup' `
                -Identifier 'rg-rise-identity-we'
        ).action 'name-only lock cannot be deleted or ignored'

        Reset-FakeCloud
        $global:RISE_FAKE.Locks['rg-rise-identity-we'].Add(
            [pscustomobject]@{
                id = "$groupId/providers/Microsoft.Network/virtualNetworks/not-inventoried/providers/Microsoft.Authorization/locks/lock-rise-child"
                name = 'lock-rise-child'
                level = 'ReadOnly'
                notes = 'RISE-OWNED but child is absent'
            })
        $missingChild = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'r3-lock-child.json' `
                -OnlyResourceGroup 'rg-rise-identity-we' `
                -SkipEntra
        )
        Assert-Equal 'block' (
            Item `
                -Plan $missingChild `
                -Type 'ResourceGroup' `
                -Identifier 'rg-rise-identity-we'
        ).action 'lock on un-inventoried child blocks the group'
    }

    Invoke-RiseTest -Name 'R3 A5/A22: each role-assignment ownership proof is independently enforced' -Action {
        $cases = @(
            @{
                Name = 'marker-only'
                Mutate = {
                    $global:RISE_FAKE.RoleAssignments[0].name =
                        'not-deterministic'
                }
            },
            @{
                Name = 'name-only'
                Mutate = {
                    $global:RISE_FAKE.RoleAssignments[0].description =
                        'external'
                }
            },
            @{
                Name = 'skipped-role'
                Mutate = {
                    $global:RISE_FAKE.Roles[0].description =
                        'external role'
                }
            }
        )
        foreach ($case in $cases) {
            Reset-FakeCloud
            & $case.Mutate
            $assignmentId =
                [string] $global:RISE_FAKE.RoleAssignments[0].id
            $dry = Invoke-TeardownScript `
                -PlanName "r3-role-$($case.Name).json" `
                -SkipEntra `
                -GitHubRepository 'owner/repository'
            $plan = Read-Plan -Run $dry
            $assignmentItem = @(
                $plan.items | Where-Object {
                    $_.type -eq 'RoleAssignment' -and
                    $_.identifier -like 'toewijzing#*'
                }
            ) | Select-Object -First 1
            Assert-Equal 'skip' $assignmentItem.action `
                "$($case.Name) does not own the assignment"
            $global:RISE_FAKE.Calls.Clear()
            [void] (Execute-WithHash `
                -PlanName "r3-role-$($case.Name)-execute.json" `
                -Plan $plan)
            Assert-Equal 0 @(
                $global:RISE_FAKE.Calls |
                    Where-Object {
                        $line = $_ -join ' '
                        $line -like
                            "role assignment delete *$assignmentId*"
                    }
            ).Count "$($case.Name) never reaches assignment DELETE"
        }
    }

    Invoke-RiseTest -Name 'R3 A6/A22: Entra waits for the VM and the last reread blocks mutations' -Action {
        Reset-FakeCloud
        $dry = Invoke-TeardownScript `
            -PlanName 'r3-late-reread-plan.json' `
            -SkipEntra `
            -GitHubRepository 'owner/repository'
        $plan = Read-Plan -Run $dry
        $global:RISE_FAKE.MutateNextGroupShow =
            'rg-riseproof-old-we'
        $global:RISE_FAKE.Mutation = {
            $global:RISE_FAKE.Resources['rg-riseproof-old-we'].Add(
                [pscustomobject]@{
                    id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-riseproof-old-we/providers/Microsoft.Network/virtualNetworks/late-foreign'
                    name = 'late-foreign'
                    type = 'Microsoft.Network/virtualNetworks'
                    tags = @{}
                })
        }
        [void] (Execute-WithHash `
            -PlanName 'r3-late-reread-execute.json' `
            -Plan $plan)
        Assert-Equal 0 @(
            $global:RISE_FAKE.Calls |
                Where-Object {
                    ($_ -join ' ') -like
                        'resource delete *image-template-rise*'
                }
        ).Count 'late group mutation blocks template delete'
        Assert-Equal 0 @(
            $global:RISE_FAKE.Calls |
                Where-Object {
                    ($_ -join ' ') -like
                        'group delete --name rg-riseproof-old-we *'
                }
        ).Count 'late group mutation blocks group delete'

        Reset-FakeCloud
        @($global:RISE_FAKE.Groups | Where-Object {
            $_.name -in @(
                'rg-rise-name-only',
                'rg-riseproof-future-we'
            )
        }) | ForEach-Object {
            $global:RISE_FAKE.Groups.Remove($_) | Out-Null
        }
        $global:RISE_FAKE.GraphReachable = $true
        $global:RISE_FAKE.GraphDevices.Add(
            [pscustomobject]@{
                id = 'device-waits'
                deviceId =
                    '00000000-0000-0000-0000-000000000022'
                displayName = 'r1234567890abc1'
                trustType = 'AzureAd'
            })
        $deviceFile = Get-TestRuntimePath -Name 'r3-wait-device.json'
        @(
            @{
                deviceId =
                    '00000000-0000-0000-0000-000000000022'
                displayName = 'r1234567890abc1'
                vmName = 'r1234567890abc1'
                directoryTenantId =
                    '00000000-0000-0000-0000-000000000000'
            }
        ) | ConvertTo-Json -Depth 5 |
            Set-Content -LiteralPath $deviceFile -Encoding utf8NoBOM
        $dry = Invoke-TeardownScript `
            -PlanName 'r3-device-after-azure-plan.json' `
            -DeviceIdFile $deviceFile `
            -GitHubRepository 'owner/repository'
        $plan = Read-Plan -Run $dry
        $global:RISE_FAKE.FailAzPrefix =
            'group delete --name rg-riseproof-old-we'
        $global:RISE_FAKE.FailAzText = 'HTTP 500'
        [void] (Invoke-TeardownScript `
            -PlanName 'r3-device-after-azure-execute.json' `
            -DeviceIdFile $deviceFile `
            -GitHubRepository 'owner/repository' `
            -Execute `
            -ConfirmPlanHash $plan.sha256)
        Assert-Equal 0 $global:RISE_FAKE.GraphDeleteCount `
            'failed group delete never reaches Graph DELETE'
    }

    Invoke-RiseTest -Name 'R3 A7/A10: mandatory scope, budget and repository blocks affect status' -Action {
        Reset-FakeCloud
        $missing = Invoke-TeardownScript `
            -PlanName 'r3-missing-scope.json' `
            -OnlyResourceGroup 'rg-rise-does-not-exist' `
            -SkipEntra `
            -GitHubRepository 'owner/repository'
        Assert-Equal 1 $missing.ExitCode `
            'missing OnlyResourceGroup blocks dry run'

        Reset-FakeCloud
        $global:RISE_FAKE.FailAzPrefix = 'consumption budget list'
        $global:RISE_FAKE.FailAzText = 'HTTP 403'
        $budget = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'r3-budget-unknown.json' `
                -SkipEntra `
                -GitHubRepository 'owner/repository'
        )
        Assert-Equal 'block' (
            Item `
                -Plan $budget `
                -Type 'Budget' `
                -Identifier 'rise-proof-budget'
        ).action 'unknown budget is a mandatory block'

        Reset-FakeCloud
        $allowed = New-TestAllowedSubscriptions `
            -GitHubRepository 'owner/allowed'
        $binding = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'r3-repository-binding.json' `
                -AllowedSubscriptionsFile $allowed `
                -SkipEntra `
                -GitHubRepository 'owner/other'
        )
        Assert-Equal 'block' (
            Item `
                -Plan $binding `
                -Type 'GitHubRuns' `
                -Identifier 'owner/other'
        ).action 'allowlist repository binding blocks GitHub work'
        Assert-Equal 0 @(
            $global:RISE_FAKE.GhCalls
        ).Count 'unbound repository causes no GitHub call'
    }

    Invoke-RiseTest -Name 'R5: assignments inside a deletable group must be marked' -Action {
        Reset-FakeCloud
        $groupScope =
            '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-riseproof-old-we'
        $foreign = [pscustomobject]@{
            id = "$groupScope/providers/Microsoft.Authorization/roleAssignments/foreign-in-group"
            name = 'foreign-in-group'
            roleDefinitionId =
                '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/foreign-role'
            roleDefinitionName = 'Foreign Role'
            principalId = 'foreign-principal'
            principalType = 'ServicePrincipal'
            scope = $groupScope
            description = 'external'
        }
        $global:RISE_FAKE.RoleAssignments.Add($foreign)
        $dry = Invoke-TeardownScript `
            -PlanName 'foreign-assignment-group-plan.json' `
            -SkipEntra `
            -GitHubRepository 'owner/repository'
        $plan = Read-Plan -Run $dry
        Assert-Equal 'block' (
            Item `
                -Plan $plan `
                -Type 'ResourceGroup' `
                -Identifier 'rg-riseproof-old-we'
        ).action 'foreign in-group assignment blocks group deletion'
        $run = Execute-WithHash `
            -PlanName 'foreign-assignment-group-execute.json' `
            -Plan $plan
        Assert-Equal 0 @(
            $global:RISE_FAKE.Calls | Where-Object {
                ($_ -join ' ') -like
                    'group delete --name rg-riseproof-old-we *'
            }
        ).Count 'foreign in-group assignment prevents group delete'
        Assert-Equal 0 @(
            $global:RISE_FAKE.Calls | Where-Object {
                $line = $_ -join ' '
                $line -like
                    'resource delete *image-template-rise*' -or
                $line -like
                    'lock delete --ids */resourceGroups/rg-riseproof-old-we/*'
            }
        ).Count 'foreign in-group assignment prevents source locks/templates'

        Reset-FakeCloud
        $owned = $foreign
        $owned.description = 'RISE-OWNED assignment'
        $global:RISE_FAKE.RoleAssignments.Add($owned)
        $ownedPlan = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'owned-assignment-group-plan.json' `
                -SkipEntra `
                -GitHubRepository 'owner/repository'
        )
        Assert-Equal 'show' @(
            $ownedPlan.items | Where-Object {
                $_.type -eq 'RoleAssignment' -and
                $_.identifier -like 'verdwijnt-met-groep#*'
            }
        )[0].action 'RISE-marked in-group assignment is only shown'
        Assert-Equal 'delete' (
            Item `
                -Plan $ownedPlan `
                -Type 'ResourceGroup' `
                -Identifier 'rg-riseproof-old-we'
        ).action 'RISE-marked assignment does not block group'

        Reset-FakeCloud
        $inherited = [pscustomobject]@{
            id = '/providers/Microsoft.Management/managementGroups/example/providers/Microsoft.Authorization/roleAssignments/inherited-unmarked'
            name = 'inherited-unmarked'
            roleDefinitionId =
                '/providers/Microsoft.Authorization/roleDefinitions/example'
            roleDefinitionName = 'External Inherited Role'
            principalId = 'inherited-principal'
            principalType = 'ServicePrincipal'
            scope =
                '/providers/Microsoft.Management/managementGroups/example'
            description = 'external'
        }
        $global:RISE_FAKE.RoleAssignments.Add($inherited)
        $inheritedPlan = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'inherited-assignment-group-plan.json' `
                -SkipEntra `
                -GitHubRepository 'owner/repository'
        )
        Assert-Equal 'delete' (
            Item `
                -Plan $inheritedPlan `
                -Type 'ResourceGroup' `
                -Identifier 'rg-riseproof-old-we'
        ).action 'assignment above group scope does not block group'
    }

    Invoke-RiseTest -Name 'R5 R01a: OnlyResourceGroup blocks a foreign assignment and its delete chain' -Action {
        Reset-FakeCloud
        $groupName = 'rg-riseproof-old-we'
        $groupScope =
            '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-riseproof-old-we'
        $global:RISE_FAKE.Locks[$groupName].Add(
            [pscustomobject]@{
                id = "$groupScope/providers/Microsoft.Authorization/locks/lock-rise-source"
                name = 'lock-rise-source'
                level = 'ReadOnly'
                notes = 'RISE-OWNED source-chain test'
            })
        $global:RISE_FAKE.RoleAssignments.Add(
            [pscustomobject]@{
                id = "$groupScope/providers/Microsoft.Authorization/roleAssignments/foreign-r5"
                name = 'foreign-r5'
                roleDefinitionId = '/providers/Microsoft.Authorization/roleDefinitions/foreign'
                roleDefinitionName = 'Foreign Role'
                principalId = 'foreign-principal'
                principalType = 'ServicePrincipal'
                scope = $groupScope
                description = 'external'
            })
        $dry = Invoke-TeardownScript `
            -PlanName 'r5-only-foreign-assignment-plan.json' `
            -OnlyResourceGroup $groupName `
            -SkipEntra `
            -GitHubRepository 'owner/repository'
        $plan = Read-Plan -Run $dry
        Assert-Equal 'block' (
            Item `
                -Plan $plan `
                -Type 'ResourceGroup' `
                -Identifier $groupName
        ).action 'OnlyResourceGroup blocks a foreign assignment'
        [void] (Execute-WithHash `
            -PlanName 'r5-only-foreign-assignment-execute.json' `
            -Plan $plan `
            -Arguments @{ OnlyResourceGroup = $groupName })
        foreach ($command in @(
            'group delete',
            'lock delete',
            'resource delete *image-template-rise*'
        )) {
            Assert-Equal 0 @(
                $global:RISE_FAKE.Calls | Where-Object {
                    ($_ -join ' ') -like "$command*"
                }
            ).Count "$command is blocked with the group"
        }
    }

    Invoke-RiseTest -Name 'R5 R01b: OnlyResourceGroup blocks unreadable assignments' -Action {
        Reset-FakeCloud
        $groupName = 'rg-rise-identity-we'
        $global:RISE_FAKE.AzListJsonPrefix = 'role assignment list'
        $global:RISE_FAKE.AzListJsonMode = 'MissingAssignmentField'
        $dry = Invoke-TeardownScript `
            -PlanName 'r5-only-unreadable-assignment-plan.json' `
            -OnlyResourceGroup $groupName `
            -SkipEntra `
            -GitHubRepository 'owner/repository'
        $plan = Read-Plan -Run $dry
        Assert-Equal 'block' (
            Item `
                -Plan $plan `
                -Type 'ResourceGroup' `
                -Identifier $groupName
        ).action 'unreadable assignments block OnlyResourceGroup'
        [void] (Execute-WithHash `
            -PlanName 'r5-only-unreadable-assignment-execute.json' `
            -Plan $plan `
            -Arguments @{ OnlyResourceGroup = $groupName })
        Assert-Equal 0 @(
            $global:RISE_FAKE.Calls | Where-Object {
                ($_ -join ' ') -like 'group delete*'
            }
        ).Count 'unreadable assignments prevent group delete'
    }

    Invoke-RiseTest -Name 'R5 R01c: marked assignment permits the OnlyResourceGroup delete' -Action {
        Reset-FakeCloud
        $groupName = 'rg-riseproof-old-we'
        $groupScope =
            '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-riseproof-old-we'
        $global:RISE_FAKE.RoleAssignments.Add(
            [pscustomobject]@{
                id = "$groupScope/providers/Microsoft.Authorization/roleAssignments/owned-r5"
                name = 'owned-r5'
                roleDefinitionId = '/providers/Microsoft.Authorization/roleDefinitions/external'
                roleDefinitionName = 'External Role'
                principalId = 'marked-principal'
                principalType = 'ServicePrincipal'
                scope = $groupScope
                description = 'RISE-OWNED round five'
            })
        $dry = Invoke-TeardownScript `
            -PlanName 'r5-only-marked-assignment-plan.json' `
            -OnlyResourceGroup $groupName `
            -SkipEntra `
            -GitHubRepository 'owner/repository'
        $plan = Read-Plan -Run $dry
        $shown = @($plan.items | Where-Object {
            $_.type -eq 'RoleAssignment' -and
            $_.identifier -like 'verdwijnt-met-groep#*'
        }) | Select-Object -First 1
        Assert-Equal 'show' $shown.action `
            'marked assignment is shown as disappearing with the group'
        $run = Execute-WithHash `
            -PlanName 'r5-only-marked-assignment-execute.json' `
            -Plan $plan `
            -Arguments @{ OnlyResourceGroup = $groupName }
        Assert-Equal 0 $run.ExitCode `
            'marked assignment permits complete execution'
        Assert-Equal 1 @(
            $global:RISE_FAKE.Calls | Where-Object {
                ($_ -join ' ') -like
                    "group delete --name $groupName *"
            }
        ).Count 'marked assignment leaves the group deletable'
    }

    Invoke-RiseTest -Name 'R5 R01d: late assignment blocks the final group reread' -Action {
        Reset-FakeCloud
        $groupName = 'rg-rise-r5-late'
        $groupScope =
            '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-rise-r5-late'
        $global:RISE_FAKE.Groups.Add(
            [pscustomobject]@{
                id = $groupScope
                name = $groupName
                tags = @{ 'rise-owner' = 'rise'; workload = 'rise' }
                managedBy = ''
                location = 'westeurope'
            })
        $global:RISE_FAKE.Resources[$groupName] =
            [System.Collections.Generic.List[object]]::new()
        $global:RISE_FAKE.Locks[$groupName] =
            [System.Collections.Generic.List[object]]::new()
        $global:RISE_FAKE.Identities[$groupName] =
            [System.Collections.Generic.List[object]]::new()
        $dry = Invoke-TeardownScript `
            -PlanName 'r5-late-assignment-plan.json' `
            -OnlyResourceGroup $groupName `
            -SkipEntra `
            -GitHubRepository 'owner/repository'
        $plan = Read-Plan -Run $dry
        Assert-Equal 'delete' (
            Item `
                -Plan $plan `
                -Type 'ResourceGroup' `
                -Identifier $groupName
        ).action 'group is initially deletable'
        $global:RISE_FAKE.RoleAssignmentReadCount = 0
        $global:RISE_FAKE.MutateRoleAssignmentOnReadNumber = 3
        $global:RISE_FAKE.RoleAssignmentMutation = {
            $global:RISE_FAKE.RoleAssignments.Add(
                [pscustomobject]@{
                    id = "$groupScope/providers/Microsoft.Authorization/roleAssignments/late-r5"
                    name = 'late-r5'
                    roleDefinitionId = '/providers/Microsoft.Authorization/roleDefinitions/late'
                    roleDefinitionName = 'Late Role'
                    principalId = 'late-principal'
                    principalType = 'ServicePrincipal'
                    scope = $groupScope
                    description = 'external'
                })
        }
        $run = Execute-WithHash `
            -PlanName 'r5-late-assignment-execute.json' `
            -Plan $plan `
            -Arguments @{ OnlyResourceGroup = $groupName }
        Assert-Equal 3 $run.ExitCode `
            'late assignment leaves the execution blocked'
        Assert-Equal 0 @(
            $global:RISE_FAKE.Calls | Where-Object {
                ($_ -join ' ') -like
                    "group delete --name $groupName *"
            }
        ).Count 'late assignment prevents group delete'
    }

    Invoke-RiseTest -Name 'R5 R01e: broad mode blocks every deletable group if assignments are unreadable' -Action {
        Reset-FakeCloud
        $global:RISE_FAKE.AzListJsonPrefix = 'role assignment list'
        $global:RISE_FAKE.AzListJsonMode = 'MissingAssignmentField'
        $plan = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'r5-broad-unreadable-assignment-plan.json' `
                -SkipEntra `
                -GitHubRepository 'owner/repository'
        )
        foreach ($groupName in @(
            'rg-rise-identity-we',
            'rg-riseproof-old-we'
        )) {
            Assert-Equal 'block' (
                Item `
                    -Plan $plan `
                    -Type 'ResourceGroup' `
                    -Identifier $groupName
            ).action "$groupName is blocked by the unreadable inventory"
        }
    }

    Invoke-RiseTest -Name 'R6 A1: unreadable assignment inventory blocks an otherwise empty dry run' -Action {
        Reset-FakeCloud
        $global:RISE_FAKE.Groups.Clear()
        $global:RISE_FAKE.Roles.Clear()
        $global:RISE_FAKE.FederatedCredentialPresent = $false
        $global:RISE_FAKE.AzListJsonPrefix = 'role assignment list'
        $global:RISE_FAKE.AzListJsonMode = 'MissingAssignmentField'
        $dry = Invoke-TeardownScript `
            -PlanName 'r6-empty-unreadable-plan.json' `
            -SkipEntra `
            -GitHubRepository 'owner/repository'
        $plan = Read-Plan -Run $dry
        Assert-Equal 1 $dry.ExitCode `
            'assignment inventory block makes the dry run nonzero'
        Assert-Equal 0 @(
            $plan.items | Where-Object {
                $_.type -eq 'ResourceGroup' -and
                $_.action -eq 'delete'
            }
        ).Count 'the scenario has no deletable resource group'
        Assert-Equal 'block' (
            Item `
                -Plan $plan `
                -Type 'RoleAssignmentInventory' `
                -Identifier 'Microsoft.Authorization/roleAssignments'
        ).action 'unreadable inventory is a mandatory block item'
    }

    Invoke-RiseTest -Name 'R6 A2: unreadable assignment inventory protects the GitHub environment' -Action {
        Reset-FakeCloud
        $global:RISE_FAKE.Groups.Clear()
        $global:RISE_FAKE.Roles.Clear()
        $global:RISE_FAKE.FederatedCredentialPresent = $false
        $global:RISE_FAKE.AzListJsonPrefix = 'role assignment list'
        $global:RISE_FAKE.AzListJsonMode = 'MissingAssignmentField'
        $dry = Invoke-TeardownScript `
            -PlanName 'r6-environment-unreadable-plan.json' `
            -IncludeGitHub `
            -SkipEntra `
            -GitHubRepository 'owner/repository'
        $plan = Read-Plan -Run $dry
        Assert-Equal 'delete' (
            Item `
                -Plan $plan `
                -Type 'GitHubEnvironment' `
                -Identifier 'azure-proof'
        ).action 'environment DELETE is planned'
        $transcriptPath = Get-TestRuntimePath `
            -Name 'r6-environment-unreadable-output.txt'
        Start-Transcript -Path $transcriptPath -Force | Out-Null
        try {
            $run = Execute-WithHash `
                -PlanName 'r6-environment-unreadable-execute.json' `
                -Plan $plan `
                -Arguments @{ IncludeGitHub = $true }
        }
        finally {
            Stop-Transcript | Out-Null
        }
        Assert-Equal 0 @(
            $global:RISE_FAKE.GhCalls | Where-Object {
                ($_ -join ' ') -like
                    'api -X DELETE *environments*'
            }
        ).Count 'incomplete Azure state blocks the environment DELETE'
        Assert-Equal 3 $run.ExitCode `
            'incomplete Azure state keeps exitcode 3'
        Assert-True -Condition (
            (Get-Content -LiteralPath $transcriptPath -Raw) -like
                '*Azure onvolledig.*'
        ) 'incomplete Azure state is shown explicitly'
    }

    Invoke-RiseTest -Name 'R6 A3: skipped OnlyResourceGroup still rejects unreadable assignments' -Action {
        Reset-FakeCloud
        $groupName = 'rg-riseproof-future-we'
        $global:RISE_FAKE.AzListJsonPrefix = 'role assignment list'
        $global:RISE_FAKE.AzListJsonMode = 'MissingAssignmentField'
        $dry = Invoke-TeardownScript `
            -PlanName 'r6-only-skipped-unreadable-plan.json' `
            -OnlyResourceGroup $groupName `
            -SkipEntra
        $plan = Read-Plan -Run $dry
        Assert-Equal 'skip' (
            Item `
                -Plan $plan `
                -Type 'ResourceGroup' `
                -Identifier $groupName
        ).action 'future delete-after keeps the group skipped'
        Assert-Equal 'block' (
            Item `
                -Plan $plan `
                -Type 'RoleAssignmentInventory' `
                -Identifier 'Microsoft.Authorization/roleAssignments'
        ).action 'assignment inventory remains mandatory in only mode'
        Assert-Equal 1 $dry.ExitCode `
            'skipped group plus unreadable inventory is a failed dry run'
    }

    Invoke-RiseTest -Name 'R4 A2: all staging relationships block as one chain and the group is never directly deleted' -Action {
        foreach ($invalidFirst in @($true, $false)) {
            Reset-FakeCloud
            $sourceGroupId =
                '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-riseproof-old-we'
            $sourceLock = [pscustomobject]@{
                id = "$sourceGroupId/providers/Microsoft.Authorization/locks/lock-rise-source"
                name = 'lock-rise-source'
                level = 'ReadOnly'
                notes = 'RISE-OWNED source-chain test'
            }
            $global:RISE_FAKE.Locks[
                'rg-riseproof-old-we'
            ].Add($sourceLock)

            $secondStaging = [pscustomobject]@{
                name = 'IT_rg-rise-z-second'
                id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/IT_rg-rise-z-second'
                tags = @{}
                managedBy = ''
                location = 'westeurope'
            }
            $global:RISE_FAKE.Groups.Add($secondStaging)
            $global:RISE_FAKE.Resources[$secondStaging.name] =
                [System.Collections.Generic.List[object]]::new()
            $global:RISE_FAKE.Locks[$secondStaging.name] =
                [System.Collections.Generic.List[object]]::new()
            $secondTemplate = [pscustomobject]@{
                id = "$sourceGroupId/providers/Microsoft.VirtualMachineImages/imageTemplates/image-template-rise-second"
                name = 'image-template-rise-second'
                type = 'Microsoft.VirtualMachineImages/imageTemplates'
                tags = @{ 'rise-owner' = 'rise' }
                properties = @{
                    exactStagingResourceGroup = $secondStaging.id
                }
            }
            $global:RISE_FAKE.Resources[
                'rg-riseproof-old-we'
            ].Add($secondTemplate)
            $invalidStaging = if ($invalidFirst) {
                'IT_rg-riseproof-build-template'
            }
            else {
                $secondStaging.name
            }
            $global:RISE_FAKE.Locks[$invalidStaging].Add(
                [pscustomobject]@{
                    id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/$invalidStaging/providers/Microsoft.Authorization/locks/external-lock"
                    name = 'external-lock'
                    level = 'ReadOnly'
                    notes = 'not RISE owned'
                })
            $dry = Invoke-TeardownScript `
                -PlanName "r4-staging-order-$invalidFirst.json" `
                -SkipEntra `
                -GitHubRepository 'owner/repository'
            $plan = Read-Plan -Run $dry
            Assert-Equal 'block' (
                Item `
                    -Plan $plan `
                    -Type 'ResourceGroup' `
                    -Identifier 'rg-riseproof-old-we'
            ).action 'one invalid staging relation blocks the source'
            Assert-Equal 0 @(
                $plan.items | Where-Object {
                    (
                        $_.type -eq 'ImageTemplate' -or
                        (
                            $_.type -eq 'Lock' -and
                            $_.identifier -like
                                'rg-riseproof-old-we/*'
                        )
                    ) -and $_.action -eq 'delete'
                }
            ).Count 'both relation orders produce zero source deletes'
            $run = Execute-WithHash `
                -PlanName "r4-staging-order-$invalidFirst-execute.json" `
                -Plan $plan
            Assert-Equal 0 @(
                $global:RISE_FAKE.Calls | Where-Object {
                    $line = $_ -join ' '
                    $line -like 'resource delete *image-template*' -or
                    $line -like 'lock delete --ids */resourceGroups/rg-riseproof-old-we/*' -or
                    $line -like 'group delete --name rg-riseproof-old-we *'
                }
            ).Count 'execution emits zero chain mutations'
        }

        Reset-FakeCloud
        $global:RISE_FAKE.KeepStagingAfterTemplate = $true
        $dry = Invoke-TeardownScript `
            -PlanName 'r4-staging-remains-plan.json' `
            -SkipEntra `
            -GitHubRepository 'owner/repository'
        $plan = Read-Plan -Run $dry
        $stagingTranscript = Get-TestRuntimePath `
            -Name 'r4-staging-remains-output.txt'
        Start-Transcript -Path $stagingTranscript -Force | Out-Null
        try {
            $run = Execute-WithHash `
                -PlanName 'r4-staging-remains-execute.json' `
                -Plan $plan
        }
        finally {
            Stop-Transcript | Out-Null
        }
        Assert-Equal 3 $run.ExitCode `
            'remaining service staging group is Azure incomplete'
        Assert-Equal 0 @(
            $global:RISE_FAKE.Calls | Where-Object {
                ($_ -join ' ') -like
                    'group delete --name IT_rg-riseproof-build-template *'
            }
        ).Count 'the script never directly deletes staging groups'
        Assert-True -Condition (
            (Get-Content -LiteralPath $stagingTranscript -Raw) -like
                '*staging-resource group bestaat na de templateverwijdering nog*'
        ) 'remaining staging group is explicitly NotControlled'

        Reset-FakeCloud
        $staging = @(
            $global:RISE_FAKE.Groups | Where-Object {
                $_.name -eq 'IT_rg-riseproof-build-template'
            }
        )[0]
        $global:RISE_FAKE.Groups.Remove($staging) | Out-Null
        $global:RISE_FAKE.Resources.Remove(
            'IT_rg-riseproof-build-template')
        $global:RISE_FAKE.Locks.Remove(
            'IT_rg-riseproof-build-template')
        $missingStage = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'r4-staging-absent.json' `
                -SkipEntra `
                -GitHubRepository 'owner/repository'
        )
        Assert-Equal 'delete' @(
            $missingStage.items | Where-Object {
                $_.type -eq 'ImageTemplate'
            }
        )[0].action 'an absent staging group does not block template delete'
        Assert-Equal 'show' @(
            $missingStage.items | Where-Object {
                $_.type -eq 'StagingCandidate'
            }
        )[0].action 'an absent staging group is shown but never scheduled'

        $excludedMissing = Read-Plan -Run (
            Invoke-TeardownScript `
                -PlanName 'r4-staging-absent-excluded.json' `
                -ExcludeResourceGroup @(
                    'IT_rg-riseproof-build-template'
                ) `
                -SkipEntra `
                -GitHubRepository 'owner/repository'
        )
        Assert-Equal 'block' @(
            $excludedMissing.items | Where-Object {
                $_.type -eq 'ImageTemplate'
            }
        )[0].action 'an absent but excluded staging group blocks the template'
    }

    Get-TestCounts | ConvertTo-Json -Compress
}
finally {
    Remove-TestRuntime
}
