[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
Initialize-TestRuntime

try {
function Read-Plan {
    param(
        [Parameter(Mandatory)]
        [object] $Run
    )

    return Get-Content -LiteralPath $Run.PlanPath -Raw | ConvertFrom-Json
}

function Get-PlanItem {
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

Invoke-RiseTest -Name 'Bootstrap: lege omgeving wordt volledig gepland' -Action {
    Reset-FakeBootstrapCloud
    $run = Invoke-BootstrapScript -PlanName 'empty.json'
    Assert-Equal 0 $run.ExitCode 'lege dry run'
    $plan = Read-Plan -Run $run
    foreach ($typeAndName in @(
        @('GitHubEnvironment', 'azure-proof'),
        @('ResourceGroup', 'rg-rise-identity-we'),
        @('ManagedIdentity', 'id-rise-proof'),
        @('FederatedCredential', 'fic-rise-azure-proof#a5f2849abfcb'),
        @('RoleDefinition', 'RISE Proof Contributor'),
        @('Lock', 'rg-rise-identity-we/lock-rise-identity'),
        @('PolicyDefinition', 'rise-deny-vm-outside-allowed-regions'),
        @('PolicyAssignment', 'rise-allowed-locations'),
        @('ResourceGroup', 'rg-rise-aib-we'),
        @('ManagedIdentity', 'id-rise-aib'),
        @('Lock', 'rg-rise-aib-we/lock-rise-aib')
    )) {
        $item = Get-PlanItem `
            -Plan $plan `
            -Type $typeAndName[0] `
            -Identifier $typeAndName[1]
        Assert-True -Condition ($null -ne $item) `
            -Message "plan bevat $($typeAndName -join '/')"
        Assert-True -Condition (
            $item.action -in @('create', 'update', 'set')
        ) -Message "$($typeAndName[1]) wordt gemaakt"
    }
}

Invoke-RiseTest -Name 'Bootstrap: tweede run op volledige omgeving doet niets' -Action {
    Reset-FakeBootstrapCloud -Full
    $run = Invoke-BootstrapScript -PlanName 'full.json'
    $plan = Read-Plan -Run $run
    Assert-Equal 0 $run.ExitCode 'volledige omgeving is idempotent'
    $changes = @($plan.items | Where-Object {
        $_.action -in @(
            'create',
            'update',
            'register',
            'block'
        )
    })
    Assert-Equal 0 $changes.Count 'volledige omgeving maakt alleen de drie secrets opnieuw'
    Assert-Equal 3 @(
        $plan.items | Where-Object { $_.action -eq 'set' }
    ).Count 'drie secrets worden bij Execute altijd opnieuw gezet'
}

Invoke-RiseTest -Name 'Bootstrap: bestaande environment met te weinig secrets blokkeert niet' -Action {
    Reset-FakeBootstrapCloud -Full
    $global:RISE_FAKE.GitHubSecrets = @('AZURE_CLIENT_ID')
    $dry = Invoke-BootstrapScript -PlanName 'partial-secrets.json'
    $plan = Read-Plan -Run $dry
    Assert-Equal 0 $dry.ExitCode 'een deels uitgevoerde installatie kan doorgaan'
    Assert-Equal 0 @(
        $plan.items | Where-Object { $_.action -eq 'block' }
    ).Count 'ontbrekende secrets geven geen blokkade'
    $run = Invoke-BootstrapScript `
        -PlanName 'partial-secrets-execute.json' `
        -Execute `
        -ConfirmPlanHash $plan.sha256
    Assert-Equal 0 $run.ExitCode 'uitvoering zet de secrets'
    Assert-Equal 3 @(
        $global:RISE_FAKE.GhCalls | Where-Object {
            $_.Count -gt 1 -and
            $_[0] -eq 'secret' -and
            $_[1] -eq 'set'
        }
    ).Count 'alle drie de secrets worden gezet'
}

Invoke-RiseTest -Name 'Bootstrap: een onbekend secret in de environment blokkeert' -Action {
    Reset-FakeBootstrapCloud -Full
    $global:RISE_FAKE.GitHubSecrets = @(
        'AZURE_CLIENT_ID',
        'AZURE_TENANT_ID',
        'AZURE_SUBSCRIPTION_ID',
        'EXTRA_SECRET'
    )
    $run = Invoke-BootstrapScript -PlanName 'extra-secret.json'
    $plan = Read-Plan -Run $run
    Assert-Equal 1 $run.ExitCode 'een onbekend secret stopt de installatie'
    Assert-Equal 1 @(
        $plan.items | Where-Object {
            $_.type -eq 'GitHubEnvironment' -and
            $_.action -eq 'block' -and
            $_.reason -like '*buiten de drie verwachte*'
        }
    ).Count 'de blokkade noemt het onbekende secret'
}

Invoke-RiseTest -Name 'Bootstrap: een antwoord zonder secretlijst blokkeert en ontbrekende secrets na uitvoering geven exitcode 3' -Action {
    Reset-FakeBootstrapCloud -Full
    $global:RISE_FAKE.GitHubSecretsNoList = $true
    $noList = Invoke-BootstrapScript -PlanName 'secrets-no-list.json'
    $noListPlan = Read-Plan -Run $noList
    Assert-Equal 1 $noList.ExitCode 'een antwoord zonder secretlijst stopt de installatie'
    Assert-Equal 1 @(
        $noListPlan.items | Where-Object {
            $_.type -eq 'GitHubEnvironment' -and
            $_.action -eq 'block' -and
            $_.reason -like '*konden niet worden gelezen*'
        }
    ).Count 'de blokkade noemt de onleesbare secretlijst'

    Reset-FakeBootstrapCloud -Full
    $global:RISE_FAKE.GitHubSecrets = @()
    $dry = Invoke-BootstrapScript -PlanName 'secrets-lost-plan.json'
    $plan = Read-Plan -Run $dry
    $global:RISE_FAKE.GhSecretSetNoEffect = $true
    $run = Invoke-BootstrapScript `
        -PlanName 'secrets-lost-execute.json' `
        -Execute `
        -ConfirmPlanHash $plan.sha256
    Assert-Equal 3 $run.ExitCode 'ontbrekende secrets na uitvoering geven exitcode 3'
}

Invoke-RiseTest -Name 'Bootstrap: -UseBuiltInRoles maakt geen rol en geeft Contributor aan de proof-identiteit' -Action {
    Reset-FakeBootstrapCloud
    $custom = Read-Plan -Run (Invoke-BootstrapScript -PlanName 'roles-custom.json')
    Reset-FakeBootstrapCloud
    $dry = Invoke-BootstrapScript -PlanName 'roles-builtin.json' -UseBuiltInRoles
    $plan = Read-Plan -Run $dry
    Assert-Equal 0 $dry.ExitCode 'het plan met ingebouwde rollen is uitvoerbaar'
    Assert-True -Condition ($plan.sha256 -ne $custom.sha256) `
        -Message 'de schakelaar telt mee in de hash van het plan'
    Assert-Equal 0 @(
        $plan.items | Where-Object {
            $_.type -eq 'RoleDefinition' -and $_.action -ne 'show'
        }
    ).Count 'er is geen rol te maken'
    Assert-Equal 'create' (
        Get-PlanItem `
            -Plan $plan `
            -Type 'RoleAssignment' `
            -Identifier 'Contributor@id-rise-proof'
    ).action 'de proof-identiteit krijgt de ingebouwde rol Contributor'
    Assert-Equal 'show' (
        Get-PlanItem `
            -Plan $plan `
            -Type 'RoleAssignment' `
            -Identifier 'Managed Identity Operator@id-rise-aib'
    ).action 'Managed Identity Operator vervalt: Contributor omvat het al'
    $global:RISE_FAKE.Calls.Clear()
    $run = Invoke-BootstrapScript `
        -PlanName 'roles-builtin-execute.json' `
        -UseBuiltInRoles `
        -Execute `
        -ConfirmPlanHash $plan.sha256
    Assert-Equal 0 $run.ExitCode 'uitvoering met ingebouwde rollen slaagt'
    Assert-Equal 0 @(
        $global:RISE_FAKE.Calls | Where-Object {
            ($_ -join ' ') -like 'role definition create*'
        }
    ).Count 'er is geen aangepaste rol gemaakt'
    Assert-Equal 1 @(
        $global:RISE_FAKE.RoleAssignments | Where-Object {
            $_.roleDefinitionName -eq 'Contributor'
        }
    ).Count 'Contributor is een keer toegewezen'
}

Invoke-RiseTest -Name 'Bootstrap: -UseBuiltInRoles blokkeert een Image Builder-toewijzing met de aangepaste rol' -Action {
    Reset-FakeBootstrapCloud
    $galleryId =
        '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-gallery'
    $global:RISE_FAKE.Groups.Add((
        New-FakeObject -Name 'rg-gallery' -Id $galleryId
    ))
    $run = Invoke-BootstrapScript `
        -PlanName 'roles-builtin-gallery.json' `
        -UseBuiltInRoles `
        -GalleryResourceGroup @($galleryId)
    $plan = Read-Plan -Run $run
    Assert-Equal 1 $run.ExitCode 'een gallery-toewijzing zonder aangepaste rol stopt het plan'
    Assert-Equal 1 @(
        $plan.items | Where-Object {
            $_.type -eq 'GalleryAssignment' -and
            $_.action -eq 'block' -and
            $_.reason -like '*niet ondersteund*'
        }
    ).Count 'de blokkade noemt de reden'
}

Invoke-RiseTest -Name 'Bootstrap: een bestaande Contributor op het subscription blokkeert de installatie zonder -UseBuiltInRoles' -Action {
    Reset-FakeBootstrapCloud -Full
    $contributor = [pscustomobject]@{
        id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleAssignments/broad'
        name = 'broad'
        roleDefinitionId = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/00000000-0000-0000-0000-000000000501'
        roleDefinitionName = 'Contributor'
        principalId = 'principal-proof'
        principalType = 'ServicePrincipal'
        scope = '/subscriptions/00000000-0000-0000-0000-000000000000'
        description = 'RISE-OWNED proof'
    }
    $global:RISE_FAKE.RoleAssignments.Add($contributor)
    $run = Invoke-BootstrapScript -PlanName 'broad-contributor.json'
    $plan = Read-Plan -Run $run
    Assert-Equal 1 $run.ExitCode 'een ruimere bestaande toewijzing stopt het plan'
    Assert-Equal 1 @(
        $plan.items | Where-Object {
            $_.type -eq 'RoleAssignment' -and
            $_.identifier -eq 'Contributor@id-rise-proof' -and
            $_.action -eq 'block'
        }
    ).Count 'de blokkade noemt de toewijzing'
}

Invoke-RiseTest -Name 'Bootstrap: uitvoering volgt veilige volgorde' -Action {
    Reset-FakeBootstrapCloud
    $dry = Invoke-BootstrapScript -PlanName 'order.json'
    $plan = Read-Plan -Run $dry
    $global:RISE_FAKE.Calls.Clear()
    $global:RISE_FAKE.GhCalls.Clear()
    $run = Invoke-BootstrapScript `
        -PlanName 'order-execute.json' `
        -Execute `
        -ConfirmPlanHash $plan.sha256
    Assert-Equal 0 $run.ExitCode 'bootstrap-uitvoering slaagt'
    $commands = @(
        $global:RISE_FAKE.Calls |
            ForEach-Object { $_ -join ' ' }
    )
    $ghCommands = @(
        $global:RISE_FAKE.GhCalls |
            ForEach-Object { $_ -join ' ' }
    )
    Assert-True -Condition (
        @($ghCommands | Where-Object {
            $_ -like 'api --method PUT repos/*/environments/*'
        }).Count -gt 0
    ) 'GitHub-environment staat eerst in de uitvoering'
    Assert-Sequence -Commands $commands -ExpectedInOrder @(
        'group create --name rg-rise-identity-we',
        'identity create --resource-group rg-rise-identity-we --name id-rise-proof',
        'identity federated-credential create',
        'role definition create',
        'role assignment create',
        'lock create --name lock-rise-identity',
        'policy definition create',
        'policy assignment create',
        'group create --name rg-rise-aib-we',
        'identity create --resource-group rg-rise-aib-we --name id-rise-aib',
        'lock create --name lock-rise-aib',
        'provider register'
    ) 'Azure-volgorde volgt het veiligheidspatroon'
}

Invoke-RiseTest -Name 'Bootstrap: Contributor ontvangt de zes uitsluitingen' -Action {
    Reset-FakeBootstrapCloud
    $plan = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'roles.json')
    [void] (Invoke-BootstrapScript `
        -PlanName 'roles-execute.json' `
        -Execute `
        -ConfirmPlanHash $plan.sha256)
    $proofRole = @(
        $global:RISE_FAKE.Roles |
            Where-Object { $_.roleName -eq 'RISE Proof Contributor' }
    ) | Select-Object -First 1
    Assert-True -Condition ($null -ne $proofRole) 'proof-rol bestaat'
    $actual = @(
        $proofRole.permissions[0].notActions
    )
    $required = @(
        'Microsoft.Authorization/*/Write',
        'Microsoft.Authorization/*/Delete',
        'Microsoft.ManagedIdentity/userAssignedIdentities/write',
        'Microsoft.ManagedIdentity/userAssignedIdentities/delete',
        'Microsoft.ManagedIdentity/userAssignedIdentities/assign/action',
        'Microsoft.ManagedIdentity/userAssignedIdentities/*/assign/action',
        'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials/write',
        'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials/delete'
    )
    foreach ($action in $required) {
        Assert-True -Condition ($action -in $actual) `
            -Message "NotAction bevat $action"
    }
    Assert-True -Condition (
        $proofRole.description.StartsWith('RISE-OWNED')
    ) 'rol heeft RISE-kenmerk'
}

Invoke-RiseTest -Name 'Bootstrap: beleid is smal, getagd en regiospecifiek' -Action {
    $path = Join-Path $script:RepositoryRoot `
        'deploy\bootstrap\policy\rise-deny-vm-outside-allowed-regions.json'
    $policy = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    $json = ConvertTo-RiseCanonicalJson -Value $policy
    Assert-Equal 'Indexed' $policy.mode 'mode Indexed'
    Assert-True -Condition (
        $policy.description.StartsWith('RISE-OWNED')
    ) 'definitie heeft RISE-kenmerk'
    $conditions = @($policy.policyRule.if.allOf)
    Assert-Equal 3 $conditions.Count 'precies drie voorwaarden'
    Assert-True -Condition (
        @($conditions | Where-Object {
            $_.field -eq 'type' -and
            $_.equals -eq 'Microsoft.Compute/virtualMachines'
        }).Count -eq 1
    ) 'VM-typevoorwaarde'
    Assert-True -Condition (
        @($conditions | Where-Object {
            $_.field -eq "tags['workload']" -and
            $_.equals -eq 'rise'
        }).Count -eq 1
    ) 'workload-tagvoorwaarde'
    Assert-True -Condition (
        @($conditions | Where-Object {
            $_.field -eq 'location' -and
            $_.notIn -eq "[parameters('allowedLocations')]"
        }).Count -eq 1
    ) 'locatievoorwaarde'
    Assert-Equal 'deny' $policy.policyRule.then.effect 'effect deny'
    Reset-FakeBootstrapCloud
    $plan = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'policy-execute-plan.json')
    $run = Invoke-BootstrapScript `
        -PlanName 'policy-execute.json' `
        -Execute `
        -ConfirmPlanHash $plan.sha256
    Assert-Equal 0 $run.ExitCode 'beleid kan worden gemaakt'
    $assignment = $global:RISE_FAKE.PolicyAssignments[0]
    Assert-Equal 'Default' $assignment.enforcementMode 'enforcement Default'
    Assert-Equal 0 @($assignment.notScopes).Count 'geen notScopes'
    $locations = @(
        $assignment.parameters.allowedLocations.value
    )
    Assert-Equal 3 $locations.Count 'precies drie regio''s'
    $expectedLocations = @(
        'westeurope',
        'swedencentral',
        'germanywestcentral'
    )
    Assert-True -Condition (
        @(
            $expectedLocations |
                Where-Object { $_ -in $locations }
        ).Count -eq 3 -and $locations.Count -eq 3
    ) 'exacte toegestane regio''s'
}

Invoke-RiseTest -Name 'Bootstrap: regiolijst komt van de operator en wordt genormaliseerd' -Action {
    $list = @(
        'PolandCentral,northeurope',
        'westeurope',
        'northeurope',
        'italynorth'
    )
    Reset-FakeBootstrapCloud
    $plan = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'locations-plan.json' `
        -AllowedLocation $list)
    $run = Invoke-BootstrapScript `
        -PlanName 'locations-execute.json' `
        -AllowedLocation $list `
        -Execute `
        -ConfirmPlanHash $plan.sha256
    Assert-Equal 0 $run.ExitCode 'beleid met eigen regiolijst kan worden gemaakt'
    $locations = @(
        $global:RISE_FAKE.PolicyAssignments[0].parameters.allowedLocations.value
    )
    Assert-Equal 'italynorth,northeurope,polandcentral,westeurope' (
        $locations -join ','
    ) 'kleine letters, zonder dubbelen, op volgorde'

    Reset-FakeBootstrapCloud
    $other = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'locations-other-plan.json')
    Assert-True -Condition ($other.sha256 -ne $plan.sha256) `
        -Message 'de regiolijst telt mee in de hash van het plan'
}

Invoke-RiseTest -Name 'Bootstrap: andere regiolijst dan het bestaande beleid blokkeert' -Action {
    Reset-FakeBootstrapCloud -Full
    $run = Invoke-BootstrapScript `
        -PlanName 'locations-drift.json' `
        -AllowedLocation ($script:TestAllowedLocations + 'northeurope')
    $plan = Read-Plan -Run $run
    Assert-Equal 1 $run.ExitCode 'afwijkende regiolijst stopt de installatie'
    Assert-Equal 'block' (
        Get-PlanItem `
            -Plan $plan `
            -Type 'PolicyAssignment' `
            -Identifier 'rise-allowed-locations'
    ).action 'bestaand beleid met andere regio''s wordt niet aangepast'
}

Invoke-RiseTest -Name 'Bootstrap: ongeldige of lege regiolijst stopt vóór elke az-aanroep' -Action {
    foreach ($bad in @(@('west europe'), @('west-europe'), @(','), @())) {
        Reset-FakeBootstrapCloud
        $refused = $false
        try {
            $run = Invoke-BootstrapScript `
                -PlanName 'locations-invalid.json' `
                -AllowedLocation $bad
            $refused = $run.ExitCode -eq 1
        }
        catch {
            $refused = $true
        }
        Assert-True -Condition $refused `
            -Message "regiolijst '$($bad -join ',')' wordt geweigerd"
        Assert-Equal 0 @($global:RISE_FAKE.Calls).Count `
            'geen az-aanroep bij ongeldige regiolijst'
    }
}

Invoke-RiseTest -Name 'Bootstrap: JSON gaat als bestand naar az en nooit met aanhalingstekens' -Action {
    Reset-FakeBootstrapCloud
    $plan = Read-Plan -Run (Invoke-BootstrapScript -PlanName 'json-files-plan.json')
    $global:RISE_FAKE.Calls.Clear()
    $run = Invoke-BootstrapScript `
        -PlanName 'json-files.json' `
        -Execute `
        -ConfirmPlanHash $plan.sha256
    Assert-Equal 0 $run.ExitCode 'uitvoering met JSON-bestanden slaagt'
    $calls = @($global:RISE_FAKE.Calls)
    Assert-Equal 0 @(
        $calls | ForEach-Object { $_ } | Where-Object { $_ -like '*"*' }
    ).Count 'geen az-argument met een dubbel aanhalingsteken'
    foreach ($option in @('--role-definition', '--rules', '--params')) {
        $values = @(
            $calls | ForEach-Object {
                $words = @($_)
                $index = [Array]::IndexOf($words, $option)
                if ($index -ge 0) { $words[$index + 1] }
            }
        )
        Assert-True -Condition ($values.Count -gt 0) `
            -Message "$option wordt gebruikt"
        Assert-Equal 0 @(
            $values | Where-Object { -not $_.StartsWith('@') }
        ).Count "$option krijgt een bestand mee"
    }
    $referenced = @(
        $calls | ForEach-Object { $_ } |
            Where-Object { $_.StartsWith('@') } |
            ForEach-Object { $_.Substring(1) } |
            Select-Object -Unique
    )
    Assert-True -Condition ($referenced.Count -gt 0) `
        -Message 'de uitvoering gebruikt JSON-bestanden'
    Assert-Equal 0 @(
        $referenced | Where-Object { Test-Path -LiteralPath $_ }
    ).Count 'tijdelijke JSON-bestanden zijn opgeruimd'
    Assert-Equal 0 @(
        $referenced |
            ForEach-Object { Split-Path -Parent $_ } |
            Select-Object -Unique |
            Where-Object { Test-Path -LiteralPath $_ }
    ).Count 'de tijdelijke map is opgeruimd'
}

Invoke-RiseTest -Name 'Bootstrap: acht providers worden gecontroleerd' -Action {
    Reset-FakeBootstrapCloud
    $plan = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'providers.json')
    $providers = @($plan.items | Where-Object { $_.type -eq 'Provider' })
    Assert-Equal 8 $providers.Count 'alle acht providers worden gecontroleerd'
    $names = @($providers.identifier | Sort-Object)
    Assert-True -Condition (
        'Microsoft.Storage' -in $names -and
        'Microsoft.Compute' -in $names -and
        'Microsoft.Network' -in $names -and
        'Microsoft.ManagedIdentity' -in $names
    ) 'ook bestaande providers worden gecontroleerd'
    Assert-Equal 4 @(
        $providers | Where-Object { $_.action -eq 'register' }
    ).Count 'ontbrekende providers worden geregistreerd'
    Assert-Equal 4 @(
        $providers | Where-Object { $_.action -eq 'existing' }
    ).Count 'vier reeds geregistreerde providers blijven existing'
    Assert-Equal 0 @(
        $global:RISE_FAKE.Calls |
            Where-Object {
                ($_ -join ' ') -like 'provider register *'
            }
    ).Count 'dry run registreert niets'
}

Invoke-RiseTest -Name 'Bootstrap: secrets alleen via standaardinvoer' -Action {
    Reset-FakeBootstrapCloud
    $dry = Invoke-BootstrapScript -PlanName 'secrets-plan.json'
    $plan = Read-Plan -Run $dry
    $run = Invoke-BootstrapScript `
        -PlanName 'secrets-execute.json' `
        -Execute `
        -ConfirmPlanHash $plan.sha256
    Assert-Equal 0 $run.ExitCode 'secrets kunnen worden gezet'
    $secretCalls = @(
        $global:RISE_FAKE.GhCalls |
            Where-Object {
                $_.Count -gt 1 -and $_[0] -eq 'secret' -and $_[1] -eq 'set'
            }
    )
    Assert-Equal 3 $secretCalls.Count 'drie environment-secrets'
    foreach ($call in $secretCalls) {
        Assert-True -Condition (
            -not ($call -contains 'client-proof') -and
            -not ($call -contains
                '00000000-0000-0000-0000-000000000000')
        ) 'geen ID of clientwaarde op de opdrachtregel'
    }
    $secretInputs = @(
        $global:RISE_FAKE.GhInput |
            Where-Object { $_ -match 'client-id-rise-proof|00000000-' }
    )
    Assert-Equal 3 $secretInputs.Count 'waarden gaan via standaardinvoer'
    Assert-True -Condition (
        -not $run.Output.Contains('client-proof')
    ) 'geen secret op console-uitvoer'
}

Invoke-RiseTest -Name 'Bootstrap: deterministische role assignment-namen' -Action {
    Reset-FakeBootstrapCloud
    $dry = Invoke-BootstrapScript -PlanName 'assignment-plan.json'
    $plan = Read-Plan -Run $dry
    [void] (Invoke-BootstrapScript `
        -PlanName 'assignment-execute.json' `
        -Execute `
        -ConfirmPlanHash $plan.sha256)
    Assert-Equal 2 $global:RISE_FAKE.RoleAssignments.Count `
        -Message 'proof en Managed Identity Operator bestaan; gallery ontbreekt bewust'
    foreach ($assignment in $global:RISE_FAKE.RoleAssignments) {
        $expected = Get-RiseDeterministicGuid `
            -Value "$($assignment.scope)|$($assignment.roleDefinitionName)|$($assignment.principalId)"
        Assert-Equal $expected $assignment.name `
            -Message 'naam is GUID over scope, rol en principal'
        Assert-True -Condition (
            $assignment.description.StartsWith('RISE-OWNED')
        ) 'toewijzing heeft RISE-kenmerk'
    }
}

Invoke-RiseTest -Name 'Bootstrap: rechten vooraf kunnen blokkeren' -Action {
    Reset-FakeBootstrapCloud
    $global:RISE_FAKE.Permissions = @(
        [pscustomobject]@{
            actions = @('*')
            notActions = @('Microsoft.Authorization/locks/write')
        }
    )
    $dry = Invoke-BootstrapScript -PlanName 'rights.json'
    $plan = Read-Plan -Run $dry
    $item = Get-PlanItem `
        -Plan $plan `
        -Type 'Lock' `
        -Identifier 'rg-rise-aib-we/lock-rise-aib'
    Assert-Equal 'block' $item.action 'locks/write ontbreekt'
    Assert-Equal 1 $dry.ExitCode 'rechtblokkerende dry run weigert'
    $before = $global:RISE_FAKE.Calls.Count
    $run = Invoke-BootstrapScript `
        -PlanName 'rights-execute.json' `
        -Execute `
        -ConfirmPlanHash $plan.sha256
    Assert-Equal 1 $run.ExitCode 'uitvoering met block weigert'
    Assert-Equal 0 @(
        $global:RISE_FAKE.Calls[$before..(
            $global:RISE_FAKE.Calls.Count - 1)] |
            Where-Object {
                ($_ -join ' ') -match
                    ' (create|update|register|delete) '
            }
    ).Count 'geen schrijfactie na rechtblok'
}

Invoke-RiseTest -Name 'Bootstrap: de identiteit van het imageonderhoud is bekend met precies haar eigen rollen' -Action {
    Reset-FakeBootstrapCloud -Full
    $maintenance = Get-RiseImageMaintenance `
        -SubscriptionId '00000000-0000-0000-0000-000000000000'
    $global:RISE_FAKE.Identities[$maintenance.IdentityResourceGroup] =
        [System.Collections.Generic.List[object]]::new()
    $global:RISE_FAKE.Identities[$maintenance.IdentityResourceGroup].Add(
        [pscustomobject]@{
            id = $maintenance.IdentityId
            name = $maintenance.IdentityName
            resourceGroup = $maintenance.IdentityResourceGroup
            principalId = 'principal-maintenance'
            tags = @{ 'rise-owner' = 'rise'; workload = 'rise' }
        })
    $assignment = 0
    foreach ($role in $maintenance.Roles) {
        foreach ($scope in $role.Scopes) {
            $assignment++
            $global:RISE_FAKE.RoleAssignments.Add([pscustomobject]@{
                id = "$scope/providers/Microsoft.Authorization/roleAssignments/maintenance-$assignment"
                name = "maintenance-$assignment"
                roleDefinitionId = "/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/$($role.Definition)"
                roleDefinitionName = $role.Name
                principalId = 'principal-maintenance'
                principalType = 'ServicePrincipal'
                scope = $scope
                condition = ''
                description = 'RISE-OWNED: image maintenance'
            })
        }
    }
    Assert-True -Condition ($assignment -ge 3) 'alle onderhoudsrollen hebben een scope'
    $plan = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'maintenance-known.json')
    Assert-True -Condition ($null -eq (Get-PlanItem `
        -Plan $plan `
        -Type 'IdentityAcceptance' `
        -Identifier $maintenance.IdentityName)) `
        -Message 'de eigen onderhoudsrollen blokkeren niet'

    $global:RISE_FAKE.RoleAssignments.Add([pscustomobject]@{
        id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleAssignments/maintenance-extra'
        name = 'maintenance-extra'
        roleDefinitionId = '/providers/Microsoft.Authorization/roleDefinitions/owner'
        roleDefinitionName = 'Owner'
        principalId = 'principal-maintenance'
        principalType = 'ServicePrincipal'
        scope = '/subscriptions/00000000-0000-0000-0000-000000000000'
        condition = ''
        description = 'external'
    })
    $plan = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'maintenance-extra.json')
    Assert-Equal 'block' (Get-PlanItem `
        -Plan $plan `
        -Type 'IdentityAcceptance' `
        -Identifier $maintenance.IdentityName).action `
        'een extra rol blokkeert wel'
}

Invoke-RiseTest -Name 'Bootstrap: uitzonderingen zijn per identiteit en scope' -Action {
    Reset-FakeBootstrapCloud -Full
    $foreignGroup = 'rg-shared'
    $global:RISE_FAKE.Identities[$foreignGroup] =
        [System.Collections.Generic.List[object]]::new()
    $foreign = [pscustomobject]@{
        id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/$foreignGroup/providers/Microsoft.ManagedIdentity/userAssignedIdentities/foreign-id"
        name = 'foreign-id'
        resourceGroup = $foreignGroup
        principalId = 'principal-foreign'
        tags = @{}
    }
    $global:RISE_FAKE.Identities[$foreignGroup].Add($foreign)
    $global:RISE_FAKE.RoleAssignments.Add(
        [pscustomobject]@{
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleAssignments/foreign'
            name = 'foreign-assignment'
            roleDefinitionId =
                '/providers/Microsoft.Authorization/roleDefinitions/owner'
            roleDefinitionName = 'Owner'
            principalId = 'principal-foreign'
            principalType = 'ServicePrincipal'
            scope =
                '/subscriptions/00000000-0000-0000-0000-000000000000'
            description = 'external'
        })
    $blocked = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'exception-blocked.json')
    $acceptance = Get-PlanItem `
        -Plan $blocked `
        -Type 'IdentityAcceptance' `
        -Identifier 'foreign-id'
    Assert-Equal 'block' $acceptance.action 'zonder scope-uitzondering stoppen'

    $file = Get-TestRuntimePath -Name 'identity-exceptions.json'
    $assignmentHash = Get-RiseSha256 `
        -Text (ConvertTo-RiseCanonicalJson -Value @(
            [ordered]@{
                role = 'Owner'
                scope =
                    '/subscriptions/00000000-0000-0000-0000-000000000000'
                condition = ''
            }
        ))
    @(
        @{
            identityResourceId = $foreign.id
            assignmentHash = $assignmentHash
        }
    ) | ConvertTo-Json -Depth 5 |
        Set-Content -LiteralPath $file -Encoding utf8NoBOM
    $accepted = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'exception-accepted.json' `
        -IdentityExceptionsFile $file)
    Assert-Equal 'show' (
        Get-PlanItem `
            -Plan $accepted `
            -Type 'IdentityException' `
            -Identifier 'foreign-id'
    ).action 'exacte identiteit plus scope accepteert'
    Assert-True -Condition (
        (Get-PlanItem `
            -Plan $accepted `
            -Type 'IdentityException' `
            -Identifier 'foreign-id').reason -like '*bewijst geen isolatie*'
    ) 'melding vermeldt geen isolatiebewijs'
}

Invoke-RiseTest -Name 'Bootstrap: verkeerde hash schrijft niets' -Action {
    Reset-FakeBootstrapCloud
    $run = Invoke-BootstrapScript `
        -PlanName 'wrong-hash.json' `
        -Execute `
        -ConfirmPlanHash ('0' * 64)
    Assert-Equal 1 $run.ExitCode 'hash mismatch'
    $mutations = @(
        $global:RISE_FAKE.Calls |
            Where-Object {
                $line = $_ -join ' '
                $line -match
                    ' (create|update|register|delete) '
            }
    )
    Assert-Equal 0 $mutations.Count 'geen Azure-wijziging'
}

Invoke-RiseTest -Name 'Bootstrap: mislukte stap meldt wat al bestaat' -Action {
    Reset-FakeBootstrapCloud
    $dry = Invoke-BootstrapScript -PlanName 'failure-plan.json'
    $plan = Read-Plan -Run $dry
    $global:RISE_FAKE.FailAzPrefix = 'lock create --name lock-rise-identity'
    $transcript = Get-TestRuntimePath -Name 'failure-output.txt'
    Start-Transcript -Path $transcript -Force | Out-Null
    try {
        $run = Invoke-BootstrapScript `
            -PlanName 'failure-execute.json' `
            -Execute `
            -ConfirmPlanHash $plan.sha256
    }
    finally {
        Stop-Transcript | Out-Null
    }
    Assert-Equal 1 $run.ExitCode 'mislukte stap stopt netjes'
    $text = Get-Content -LiteralPath $transcript -Raw
    Assert-True -Condition (
        $text -like '*GitHub environment azure-proof*' -and
        $text -like '*resource group rg-rise-identity-we*'
    ) 'rapport noemt al gemaakte onderdelen'
}

Invoke-RiseTest -Name 'Bootstrap: de foutmelding van een mislukte stap blijft standaard verborgen en is op verzoek gemaskeerd te zien' -Action {
    foreach ($case in @(
        @{ Details = $false; Name = 'hidden' },
        @{ Details = $true; Name = 'details' }
    )) {
        Reset-FakeBootstrapCloud
        $plan = Read-Plan -Run (Invoke-BootstrapScript -PlanName "$($case.Name)-plan.json")
        $global:RISE_FAKE.FailAzPrefix = 'role definition create'
        $global:RISE_FAKE.FailAzText =
            'AuthorizationFailed: object 00000000-0000-0000-0000-000000000077 may not write'
        $transcript = Get-TestRuntimePath -Name "$($case.Name)-output.txt"
        Start-Transcript -Path $transcript -Force | Out-Null
        try {
            $run = Invoke-BootstrapScript `
                -PlanName "$($case.Name)-execute.json" `
                -Execute `
                -ConfirmPlanHash $plan.sha256 `
                -ShowErrorDetails:$case.Details
        }
        finally {
            Stop-Transcript | Out-Null
        }
        $text = Get-Content -LiteralPath $transcript -Raw
        Assert-Equal 1 $run.ExitCode "een mislukte stap stopt netjes ($($case.Name))"
        if ($case.Details) {
            Assert-True -Condition ($text -like '*Foutdetails*AuthorizationFailed*') `
                -Message 'op verzoek staat de foutmelding erbij'
            Assert-True -Condition ($text -notlike '*000000000077*') `
                -Message 'een ID in de foutmelding is gemaskeerd'
        }
        else {
            Assert-True -Condition ($text -notlike '*AuthorizationFailed*') `
                -Message 'standaard staat er geen foutmelding'
        }
    }
    Set-RiseErrorDetails -Enabled $false
}

Invoke-RiseTest -Name 'Bootstrap: allowlist en planpad beschermen' -Action {
    Reset-FakeBootstrapCloud
    $run = Invoke-BootstrapScript `
        -PlanName 'subscription.json' `
        -SubscriptionId '00000000-0000-0000-0000-000000000999'
    Assert-Equal 1 $run.ExitCode 'niet-toegestane subscription'
    Assert-Equal 0 $global:RISE_FAKE.Calls.Count 'geen az vóór allowlist'

    Reset-FakeBootstrapCloud
    $arguments = @{
        SubscriptionId =
            '00000000-0000-0000-0000-000000000000'
        AllowedSubscriptionsFile = New-TestAllowedSubscriptions
        GitHubRepository = 'owner/repository'
        OwnerGitHubLogin = 'owner'
        AllowedLocation = $script:TestAllowedLocations
        PlanFile = Join-Path $script:RepositoryRoot `
            'deploy\tests\forbidden-bootstrap-plan.json'
    }
    $global:RISE_SCRIPT_EXIT_CODE = 1
    [void] (. (Join-Path $script:RepositoryRoot `
        'deploy\bootstrap\Install-RiseAzure.ps1') @arguments *>&1)
    Assert-Equal 1 $global:RISE_SCRIPT_EXIT_CODE 'plan in repo weigeren'
}

Invoke-RiseTest -Name 'Bootstrap: alle az-aanroepen hebben subscription' -Action {
    Reset-FakeBootstrapCloud
    [void] (Invoke-BootstrapScript -PlanName 'subscription-option.json')
    Assert-Equal 0 @(
        $global:RISE_FAKE.Calls |
            Where-Object { $_ -notcontains '--subscription' }
    ).Count 'elke az-aanroep heeft --subscription'
    Assert-Equal 0 @(
        $global:RISE_FAKE.Calls |
            Where-Object {
                ($_ -join ' ') -match '(^|\s)account set(\s|$)'
            }
    ).Count 'geen account set'
}

Invoke-RiseTest -Name 'B16: existing objects are never claimed or updated' -Action {
    Reset-FakeBootstrapCloud -Full
    $group = @(
        $global:RISE_FAKE.Groups |
            Where-Object { $_.name -eq 'rg-rise-identity-we' }
    )[0]
    $group.tags = @{}
    $plan = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'existing-group.json')
    $item = Get-PlanItem `
        -Plan $plan `
        -Type 'ResourceGroup' `
        -Identifier 'rg-rise-identity-we'
    Assert-Equal 'block' $item.action 'missing tag blocks takeover'

    Reset-FakeBootstrapCloud -Full
    $global:RISE_FAKE.Identities['rg-rise-aib-we'][0].tags = @{}
    $plan = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'existing-identity.json')
    Assert-Equal 'block' (
        Get-PlanItem `
            -Plan $plan `
            -Type 'ManagedIdentity' `
            -Identifier 'id-rise-aib'
    ).action 'identity is not retagged'

    Reset-FakeBootstrapCloud -Full
    $global:RISE_FAKE.Roles[0].description = 'foreign role'
    $plan = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'existing-role.json')
    Assert-Equal 'block' (
        Get-PlanItem `
            -Plan $plan `
            -Type 'RoleDefinition' `
            -Identifier 'RISE Proof Contributor'
    ).action 'foreign role is not overwritten'
}

Invoke-RiseTest -Name 'B17: bootstrap never deletes assignments or locks' -Action {
    Reset-FakeBootstrapCloud -Full
    $global:RISE_FAKE.RoleAssignments[0].description = ''
    $global:RISE_FAKE.Locks['rg-rise-aib-we'][0].level = 'ReadOnly'
    $dry = Invoke-BootstrapScript -PlanName 'no-delete.json'
    $plan = Read-Plan -Run $dry
    Assert-True -Condition (
        @($plan.items | Where-Object {
            $_.type -in @('RoleAssignment', 'Lock') -and
            $_.action -eq 'block'
        }).Count -ge 2
    ) 'mismatches block'
    $global:RISE_FAKE.Calls.Clear()
    $run = Invoke-BootstrapScript `
        -PlanName 'no-delete-execute.json' `
        -Execute `
        -ConfirmPlanHash $plan.sha256
    Assert-Equal 1 $run.ExitCode 'block refuses execution'
    Assert-Equal 0 @(
        $global:RISE_FAKE.Calls |
            Where-Object {
                ($_ -join ' ') -match
                    ' (delete|update) '
            }
    ).Count 'no installation delete/update'
}

Invoke-RiseTest -Name 'B18: existing environment needs exact reviewer and branch policy' -Action {
    Reset-FakeBootstrapCloud -Full
    $global:RISE_FAKE.GitHubEnvironment.protection_rules[0].reviewers += @{
        type = 'User'
        reviewer = @{ id = 99 }
    }
    $plan = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'environment-reviewer.json')
    Assert-Equal 'block' (
        Get-PlanItem `
            -Plan $plan `
            -Type 'GitHubEnvironment' `
            -Identifier 'azure-proof'
    ).action 'extra reviewer blocks existing environment'

    Reset-FakeBootstrapCloud -Full
    $global:RISE_FAKE.GitHubBranchPolicies = @(
        [pscustomobject]@{
            id = 1
            name = 'main'
            type = 'tag'
        }
    )
    $plan = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'environment-tag.json')
    Assert-Equal 'block' (
        Get-PlanItem `
            -Plan $plan `
            -Type 'GitHubEnvironment' `
            -Identifier 'azure-proof'
    ).action 'main tag is not the branch'

    Reset-FakeBootstrapCloud -Full
    $global:RISE_FAKE.GitHubBranchPolicies +=
        [pscustomobject]@{ id = 2; name = 'release'; type = 'branch' }
    $plan = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'environment-pages.json')
    Assert-Equal 'block' (
        Get-PlanItem `
            -Plan $plan `
            -Type 'GitHubEnvironment' `
            -Identifier 'azure-proof'
    ).action 'second policy blocks without deletion'

    Reset-FakeBootstrapCloud -Full
    $global:RISE_FAKE.GitHubEnvironment.Remove('can_admins_bypass')
    $plan = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'environment-bypass-unknown.json')
    Assert-True -Condition (
        (Get-PlanItem `
            -Plan $plan `
            -Type 'GitHubEnvironment' `
            -Identifier 'azure-proof').action -eq 'existing'
    ) 'unreadable admin bypass is a report restriction, not a plan block'
}

Invoke-RiseTest -Name 'B19: Lighthouse maakt de roltoewijzing gedelegeerd en bevestigt haar via RoleAssignmentExists' -Action {
    Reset-FakeBootstrapCloud
    $global:RISE_FAKE.ArmTokenTenant =
        '00000000-0000-0000-0000-000000000011'
    $global:RISE_FAKE.Subscription.managedByTenants = @(
        [pscustomobject]@{
            tenantId = $global:RISE_FAKE.ArmTokenTenant
        }
    )
    $dry = Invoke-BootstrapScript -PlanName 'lighthouse-plan.json'
    $plan = Read-Plan -Run $dry
    Assert-Equal 0 $dry.ExitCode 'de dry run in Lighthouse is uitvoerbaar'
    $creates = @(
        $plan.items | Where-Object {
            $_.type -eq 'RoleAssignment' -and $_.action -eq 'create'
        }
    )
    Assert-Equal 2 $creates.Count 'beide roltoewijzingen worden gemaakt'
    Assert-True -Condition (
        @($creates | Where-Object {
            $_.reason -like '*delegatedManagedIdentityResourceId*' -and
            $_.reason -like '*RoleAssignmentExists*'
        }).Count -eq 2
    ) 'de reden noemt de gedelegeerde koppeling en de bevestiging'
    $run = Invoke-BootstrapScript `
        -PlanName 'lighthouse-execute.json' `
        -Execute `
        -ConfirmPlanHash $plan.sha256
    Assert-Equal 0 $run.ExitCode `
        'de installatie rondt af met een niet terug te lezen toewijzing'
    $puts = @(
        $global:RISE_FAKE.Calls | Where-Object {
            ($_ -join ' ') -like 'rest --method put *roleAssignments*'
        }
    )
    Assert-Equal 4 $puts.Count 'elke toewijzing krijgt een aanvraag en een bevestiging'
    Assert-Equal 2 @(
        $puts | Where-Object { $_ -contains 'If-None-Match=*' }
    ).Count 'alleen de eigenlijke aanvraag is voorwaardelijk'
    Assert-Equal 0 @(
        $global:RISE_FAKE.Calls | Where-Object {
            ($_ -join ' ') -like 'role assignment create*'
        }
    ).Count 'de gewone aanroep voor een toewijzing wordt niet gebruikt'
    Assert-Equal 0 $global:RISE_FAKE.RoleAssignments.Count `
        'de toewijzingen zijn vanuit de beherende tenant niet te lezen'
    Assert-Equal 2 $global:RISE_FAKE.DelegatedAssignments.Count `
        'Azure bewaart de twee toewijzingen'

    $again = Read-Plan -Run (
        Invoke-BootstrapScript -PlanName 'lighthouse-plan-again.json')
    Assert-Equal 2 @(
        $again.items | Where-Object {
            $_.type -eq 'RoleAssignment' -and $_.action -eq 'create'
        }
    ).Count 'een volgende dry run toont de toewijzingen opnieuw als maken'
    $second = Invoke-BootstrapScript `
        -PlanName 'lighthouse-execute-again.json' `
        -Execute `
        -ConfirmPlanHash $again.sha256
    Assert-Equal 0 $second.ExitCode 'een tweede uitvoering is veilig herhaalbaar'
    Assert-Equal 2 $global:RISE_FAKE.DelegatedAssignments.Count `
        'een tweede uitvoering maakt niets dubbel'

    Reset-FakeBootstrapCloud
    $global:RISE_FAKE.ArmTokenTenant =
        '00000000-0000-0000-0000-000000000011'
    $global:RISE_FAKE.Subscription.managedByTenants = @(
        [pscustomobject]@{
            tenantId = $global:RISE_FAKE.ArmTokenTenant
        }
    )
    $mismatchPlan = Read-Plan -Run (
        Invoke-BootstrapScript -PlanName 'lighthouse-mismatch-plan.json')
    $global:RISE_FAKE.RoleAssignmentReadbackMismatch = $true
    $mismatch = Invoke-BootstrapScript `
        -PlanName 'lighthouse-mismatch-execute.json' `
        -Execute `
        -ConfirmPlanHash $mismatchPlan.sha256
    Assert-Equal 1 $mismatch.ExitCode `
        'een antwoord met een andere koppeling stopt de installatie'

    Reset-FakeBootstrapCloud
    $global:RISE_FAKE.ArmTokenTenant =
        '00000000-0000-0000-0000-000000000011'
    $global:RISE_FAKE.Subscription.managedByTenants = @(
        [pscustomobject]@{
            tenantId = $global:RISE_FAKE.ArmTokenTenant
        }
    )
    $probePlan = Read-Plan -Run (
        Invoke-BootstrapScript -PlanName 'lighthouse-probe-plan.json')
    $global:RISE_FAKE.DelegatedProbeFailure = $true
    $probeRun = Invoke-BootstrapScript `
        -PlanName 'lighthouse-probe-execute.json' `
        -Execute `
        -ConfirmPlanHash $probePlan.sha256
    Assert-Equal 1 $probeRun.ExitCode `
        'zonder bevestiging van het bestaan stopt de installatie'

    Reset-FakeBootstrapCloud -Full
    $global:RISE_FAKE.ArmTokenTenant =
        '00000000-0000-0000-0000-000000000011'
    $global:RISE_FAKE.Subscription.managedByTenants = @(
        [pscustomobject]@{
            tenantId = $global:RISE_FAKE.ArmTokenTenant
        }
    )
    $global:RISE_FAKE.RoleAssignments.Clear()
    $global:RISE_FAKE.RoleAssignments.Add(
        [pscustomobject]@{
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleAssignments/made-by-owner'
            name = 'made-by-owner'
            roleDefinitionId = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/00000000-0000-0000-0000-000000000501'
            roleDefinitionName = 'Contributor'
            principalId = 'principal-proof'
            principalType = 'ServicePrincipal'
            scope = '/subscriptions/00000000-0000-0000-0000-000000000000'
            description = ''
        })
    $madeByOwner = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'lighthouse-made-by-owner.json' `
            -UseBuiltInRoles
    )
    Assert-Equal 'existing' (
        Get-PlanItem `
            -Plan $madeByOwner `
            -Type 'RoleAssignment' `
            -Identifier 'Contributor@id-rise-proof'
    ).action 'een door een beheerder gemaakte toewijzing zonder RISE-OWNED telt mee'

    $global:RISE_FAKE.RoleAssignments.Clear()
    $global:RISE_FAKE.RoleAssignments.Add(
        [pscustomobject]@{
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleAssignments/wrong-scope'
            name = 'wrong-scope'
            roleDefinitionId = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/00000000-0000-0000-0000-000000000501'
            roleDefinitionName = 'Contributor'
            principalId = 'principal-proof'
            principalType = 'ServicePrincipal'
            scope = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-rise-identity-we'
            description = ''
        })
    $wrongScope = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'lighthouse-wrong-scope.json' `
            -UseBuiltInRoles
    )
    Assert-Equal 'create' (
        Get-PlanItem `
            -Plan $wrongScope `
            -Type 'RoleAssignment' `
            -Identifier 'Contributor@id-rise-proof'
    ).action 'een toewijzing op een andere scope telt niet mee'

    $global:RISE_FAKE.RoleAssignments.Clear()
    $global:RISE_FAKE.RoleAssignments.Add(
        [pscustomobject]@{
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleAssignments/conditioned'
            name = 'conditioned'
            roleDefinitionId = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/00000000-0000-0000-0000-000000000501'
            roleDefinitionName = 'Contributor'
            principalId = 'principal-proof'
            principalType = 'ServicePrincipal'
            scope = '/subscriptions/00000000-0000-0000-0000-000000000000'
            description = ''
            condition = '((!(ActionMatches{Microsoft.Compute/virtualMachines/write})))'
            conditionVersion = '2.0'
        })
    $conditioned = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'lighthouse-conditioned.json' `
            -UseBuiltInRoles
    )
    Assert-Equal 'block' (
        Get-PlanItem `
            -Plan $conditioned `
            -Type 'RoleAssignment' `
            -Identifier 'Contributor@id-rise-proof'
    ).action 'een toewijzing met een voorwaarde is niet de gewone toewijzing'

    Reset-FakeBootstrapCloud
    $global:RISE_FAKE.ArmTokenTenant =
        '00000000-0000-0000-0000-000000000011'
    $global:RISE_FAKE.Subscription.managedByTenants = @(
        [pscustomobject]@{
            tenantId =
                '00000000-0000-0000-0000-000000000022'
        }
    )
    $plan = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'lighthouse-nonmatching-tenant.json')
    $blocked = @(
        $plan.items |
            Where-Object {
                $_.type -eq 'RoleAssignment' -and
                $_.action -eq 'block'
            }
    )
    Assert-Equal 2 $blocked.Count `
        'non-matching object tenant leaves the route unknown and blocks'

    Reset-FakeBootstrapCloud
    $global:RISE_FAKE.ArmTokenTenant =
        '00000000-0000-0000-0000-000000000011'
    $global:RISE_FAKE.Subscription.managedByTenants = @(
        [pscustomobject]@{}
    )
    $missingTenant = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'lighthouse-missing-tenant.json'
    )
    Assert-Equal 2 @(
        $missingTenant.items | Where-Object {
            $_.type -eq 'RoleAssignment' -and
            $_.action -eq 'block'
        }
    ).Count 'managedByTenants object without tenantId blocks'

    Reset-FakeBootstrapCloud
    $global:RISE_FAKE.ArmTokenTenant =
        '00000000-0000-0000-0000-000000000011'
    $global:RISE_FAKE.Subscription.managedByTenants = @(
        [pscustomobject]@{ tenantId = 'niet-een-guid' }
    )
    $invalidTenant = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'lighthouse-invalid-tenant.json'
    )
    Assert-Equal 2 @(
        $invalidTenant.items | Where-Object {
            $_.type -eq 'RoleAssignment' -and
            $_.action -eq 'block'
        }
    ).Count 'invalid tenantId is unknown, not silently ignored'

    Reset-FakeBootstrapCloud
    $global:RISE_FAKE.ArmTokenTenant =
        '00000000-0000-0000-0000-000000000000'
    $sameTenant = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'lighthouse-same-tenant-object.json'
    )
    Assert-Equal 2 @(
        $sameTenant.items | Where-Object {
            $_.type -eq 'RoleAssignment' -and
            $_.action -eq 'create'
        }
    ).Count 'equal tenant uses the ordinary route'
    Assert-Equal 0 @(
        $sameTenant.items | Where-Object {
            $_.type -eq 'RoleAssignment' -and
            $_.action -eq 'block'
        }
    ).Count 'equal tenant is not blocked by managedByTenants'

    Reset-FakeBootstrapCloud
    $global:RISE_FAKE.ArmTokenTenant =
        '00000000-0000-0000-0000-000000000011'
    $global:RISE_FAKE.Subscription.managedByTenants = @(
        $global:RISE_FAKE.ArmTokenTenant
    )
    $legacyText = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'lighthouse-legacy-text.json'
    )
    Assert-Equal 0 @(
        $legacyText.items | Where-Object {
            $_.type -eq 'RoleAssignment' -and
            $_.action -eq 'block'
        }
    ).Count 'legacy text tenant remains accepted'
}

Invoke-RiseTest -Name 'B19b: een geweigerde lock stopt de installatie in Lighthouse niet, daarbuiten wel' -Action {
    Reset-FakeBootstrapCloud
    $global:RISE_FAKE.ArmTokenTenant =
        '00000000-0000-0000-0000-000000000011'
    $global:RISE_FAKE.Subscription.managedByTenants = @(
        [pscustomobject]@{
            tenantId = $global:RISE_FAKE.ArmTokenTenant
        }
    )
    $plan = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'lighthouse-lock-plan.json' `
            -UseBuiltInRoles
    )
    $global:RISE_FAKE.FailAzPrefix = 'lock create'
    $global:RISE_FAKE.Calls.Clear()
    $run = Invoke-BootstrapScript `
        -PlanName 'lighthouse-lock-execute.json' `
        -UseBuiltInRoles `
        -Execute `
        -ConfirmPlanHash $plan.sha256
    Assert-Equal 3 $run.ExitCode `
        'een geweigerde lock laat de installatie onvolledig, niet mislukt'
    Assert-Equal 2 @(
        $global:RISE_FAKE.Calls | Where-Object {
            ($_ -join ' ') -like 'lock create*'
        }
    ).Count 'beide locks zijn geprobeerd'
    Assert-Equal 0 $global:RISE_FAKE.Locks['rg-rise-identity-we'].Count `
        'de geweigerde lock bestaat niet'
    Assert-True -Condition (
        @($global:RISE_FAKE.Calls | Where-Object {
            ($_ -join ' ') -like 'policy assignment create*'
        }).Count -eq 1
    ) 'de stappen na de lock lopen door'
        Assert-Equal 0 @(
            $global:RISE_FAKE.GhCalls | Where-Object {
                $_.Count -gt 1 -and $_[0] -eq 'secret' -and $_[1] -eq 'set'
            }
        ).Count 'zonder de lock van de identiteit krijgt de pipeline geen secrets'

    Reset-FakeBootstrapCloud
    $ordinary = Read-Plan -Run (
        Invoke-BootstrapScript -PlanName 'ordinary-lock-plan.json'
    )
    $global:RISE_FAKE.FailAzPrefix = 'lock create'
    $stopped = Invoke-BootstrapScript `
        -PlanName 'ordinary-lock-execute.json' `
        -Execute `
        -ConfirmPlanHash $ordinary.sha256
    Assert-Equal 1 $stopped.ExitCode `
        'buiten Lighthouse stopt een geweigerde lock de installatie'
    $global:RISE_FAKE.FailAzPrefix = $null
}

Invoke-RiseTest -Name 'B19c: een toewijzing onder een vreemde naam wordt niet overgenomen en een antwoord zonder naam bewijst niets' -Action {
    $lighthouse = {
        Reset-FakeBootstrapCloud
        $global:RISE_FAKE.ArmTokenTenant =
            '00000000-0000-0000-0000-000000000011'
        $global:RISE_FAKE.Subscription.managedByTenants = @(
            [pscustomobject]@{
                tenantId = $global:RISE_FAKE.ArmTokenTenant
            }
        )
    }
    & $lighthouse
    $plan = Read-Plan -Run (
        Invoke-BootstrapScript -PlanName 'foreign-plan.json')
    $global:RISE_FAKE.DelegatedForeignConflict = 'foreign'
    $transcript = Get-TestRuntimePath -Name 'foreign-output.txt'
    Start-Transcript -Path $transcript -Force | Out-Null
    try {
        $run = Invoke-BootstrapScript `
            -PlanName 'foreign-execute.json' `
            -Execute `
            -ConfirmPlanHash $plan.sha256
    }
    finally {
        Stop-Transcript | Out-Null
    }
    Assert-Equal 3 $run.ExitCode 'een vreemde toewijzing blijft onbevestigd'
    $text = Get-Content -LiteralPath $transcript -Raw
    Assert-True -Condition (
        $text -like '*Nog niet klaar: RoleAssignment*onder een andere naam*'
    ) 'de melding legt uit dat de toewijzing van iemand anders kan zijn'
    Assert-Equal 0 $global:RISE_FAKE.DelegatedAssignments.Count `
        'het script maakt of neemt niets over'

    & $lighthouse
    $plan = Read-Plan -Run (
        Invoke-BootstrapScript -PlanName 'noid-plan.json')
    $global:RISE_FAKE.DelegatedForeignConflict = 'noid'
    $run = Invoke-BootstrapScript `
        -PlanName 'noid-execute.json' `
        -Execute `
        -ConfirmPlanHash $plan.sha256
    Assert-Equal 1 $run.ExitCode `
        'RoleAssignmentExists zonder naam van de bestaande toewijzing bevestigt niets'
}

Invoke-RiseTest -Name 'B19d: een controle die zelf een toewijzing maakt bevestigt niets en de volgende run herkent haar als eigen' -Action {
    Reset-FakeBootstrapCloud
    $global:RISE_FAKE.ArmTokenTenant =
        '00000000-0000-0000-0000-000000000011'
    $global:RISE_FAKE.Subscription.managedByTenants = @(
        [pscustomobject]@{
            tenantId = $global:RISE_FAKE.ArmTokenTenant
        }
    )
    $plan = Read-Plan -Run (
        Invoke-BootstrapScript -PlanName 'probe-created-plan.json')
    $global:RISE_FAKE.DelegatedSkipStores = 1
    $transcript = Get-TestRuntimePath -Name 'probe-created-output.txt'
    Start-Transcript -Path $transcript -Force | Out-Null
    try {
        $run = Invoke-BootstrapScript `
            -PlanName 'probe-created-execute.json' `
            -Execute `
            -ConfirmPlanHash $plan.sha256
    }
    finally {
        Stop-Transcript | Out-Null
    }
    Assert-Equal 3 $run.ExitCode `
        'de eerste aanvraag is niet bewaard: de installatie is niet bevestigd'
    Assert-True -Condition (
        (Get-Content -LiteralPath $transcript -Raw) -like
            '*controle-aanvraag heeft de toewijzing zelf gemaakt*'
    ) 'de melding zegt dat de controle de toewijzing maakte'
    Assert-Equal 2 $global:RISE_FAKE.DelegatedAssignments.Count `
        'de controle heeft een toewijzing gemaakt, de andere is bewaard'

    $again = Read-Plan -Run (
        Invoke-BootstrapScript -PlanName 'probe-created-plan-again.json')
    $second = Invoke-BootstrapScript `
        -PlanName 'probe-created-execute-again.json' `
        -Execute `
        -ConfirmPlanHash $again.sha256
    Assert-Equal 0 $second.ExitCode `
        'Azure noemt de controle-toewijzing en het script herkent haar als eigen'
    Assert-Equal 2 $global:RISE_FAKE.DelegatedAssignments.Count `
        'er is niets dubbel gemaakt'
}

Invoke-RiseTest -Name 'B19e: ontbrekende lock-rechten stellen de lock in Lighthouse uit en blokkeren daarbuiten' -Action {
    Reset-FakeBootstrapCloud
    $global:RISE_FAKE.ArmTokenTenant =
        '00000000-0000-0000-0000-000000000011'
    $global:RISE_FAKE.Subscription.managedByTenants = @(
        [pscustomobject]@{
            tenantId = $global:RISE_FAKE.ArmTokenTenant
        }
    )
    $global:RISE_FAKE.Permissions = @(
        [pscustomobject]@{
            actions = @('*')
            notActions = @('Microsoft.Authorization/locks/write')
        }
    )
    $dry = Invoke-BootstrapScript `
        -PlanName 'lighthouse-lock-rights-plan.json' `
        -UseBuiltInRoles
    $plan = Read-Plan -Run $dry
    $item = Get-PlanItem `
        -Plan $plan `
        -Type 'Lock' `
        -Identifier 'rg-rise-aib-we/lock-rise-aib'
    Assert-Equal 'create' $item.action `
        'in Lighthouse blijft de lock gepland, zonder te blokkeren'
    Assert-True -Condition ($item.reason -like '*uitgesteld*') `
        'de reden zegt dat de lock wordt uitgesteld'
    Assert-Equal 0 $dry.ExitCode 'de dry run is uitvoerbaar'
    $global:RISE_FAKE.Calls.Clear()
    $run = Invoke-BootstrapScript `
        -PlanName 'lighthouse-lock-rights-execute.json' `
        -UseBuiltInRoles `
        -Execute `
        -ConfirmPlanHash $plan.sha256
    Assert-Equal 3 $run.ExitCode 'de installatie blijft onvolledig, niet mislukt'
    Assert-Equal 0 @(
        $global:RISE_FAKE.Calls | Where-Object {
            ($_ -join ' ') -like 'lock create*'
        }
    ).Count 'zonder het recht wordt geen lock geprobeerd'
    Assert-Equal 1 @(
        $global:RISE_FAKE.Calls | Where-Object {
            ($_ -join ' ') -like 'policy assignment create*'
        }
    ).Count 'de stappen na de lock lopen door'
}

Invoke-RiseTest -Name 'B19f: alleen een volledig 409-antwoord RoleAssignmentExists met een volledig ID telt als naam van de bestaande toewijzing' -Action {
    Reset-FakeBootstrapCloud
    $bootstrapArguments = @{
        SubscriptionId =
            '00000000-0000-0000-0000-000000000000'
        AllowedSubscriptionsFile = New-TestAllowedSubscriptions
        GitHubRepository = 'owner/repository'
        OwnerGitHubLogin = 'owner'
        AllowedLocation = $script:TestAllowedLocations
        ProviderTimeoutMinutes = 1
    }
    [void] (. (Join-Path $script:RepositoryRoot `
        'deploy\bootstrap\Install-RiseAzure.ps1') `
        @bootstrapArguments *>&1)
    $id = [guid]::NewGuid().ToString('N')
    $measured = 'ERROR: Conflict({"error":{"code":"RoleAssignmentExists","message":"The role assignment already exists. The ID of the existing role assignment is ' +
        $id + '."}})'
    Assert-Equal $id (Get-RiseExistingAssignmentName -Text $measured) `
        'de gemeten tekst geeft het ID zonder streepjes'
    $dashed = [guid]::Parse($id).ToString('D').ToUpperInvariant()
    Assert-Equal $id (
        Get-RiseExistingAssignmentName -Text $measured.Replace($id, $dashed)
    ) 'een ID met streepjes en hoofdletters wordt genormaliseerd'
    foreach ($case in @(
        @{ Name = 'een 500 met dezelfde tekst'; Text = $measured.Replace('Conflict(', 'Internal Server Error(') },
        @{ Name = 'een langer hex-getal'; Text = $measured.Replace($id, $id + 'abcdef01') },
        @{ Name = 'een andere foutcode'; Text = $measured.Replace('RoleAssignmentExists', 'RoleAssignmentNotFound') },
        @{ Name = 'geen ID'; Text = 'ERROR: Conflict({"error":{"code":"RoleAssignmentExists","message":"The role assignment already exists."}})' },
        @{ Name = 'tekst zonder JSON'; Text = "RoleAssignmentExists The ID of the existing role assignment is $id." },
        @{ Name = 'ongeldige JSON'; Text = 'ERROR: Conflict({"error":{"code":"RoleAssignmentExists"})' },
        @{ Name = 'lege tekst'; Text = '' }
    )) {
        Assert-True -Condition (
            $null -eq (Get-RiseExistingAssignmentName -Text $case.Text)
        ) "$($case.Name) is geen antwoord met een bestaande toewijzing"
    }
}

function New-TestImageChainFile {
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [string] $Json
    )

    $path = Get-TestRuntimePath -Name $Name
    [System.IO.File]::WriteAllText(
        $path,
        $Json,
        [System.Text.UTF8Encoding]::new($false))
    return $path
}

$script:ChainJson = '{"galleryGroups":[{"name":"rg-rise-gallery-primary","location":"westeurope"},{"name":"rg-rise-gallery-standby","location":"swedencentral"}],"buildNetworkGroup":{"name":"rg-rise-aibnet","location":"westeurope"}}'

Invoke-RiseTest -Name 'Image-keten: het invoerbestand wordt streng gelezen' -Action {
    Reset-FakeBootstrapCloud
    $good = New-TestImageChainFile -Name 'chain-good.json' -Json $script:ChainJson
    $noRoles = Invoke-BootstrapScript `
        -PlanName 'chain-no-roles-plan.json' `
        -ImageChainFile $good
    Assert-Equal 0 $noRoles.ExitCode '-ImageChainFile werkt ook zonder -UseBuiltInRoles'
    $withGalleryGroup = Invoke-BootstrapScript `
        -PlanName 'chain-with-gallery-group-plan.json' `
        -ImageChainFile $good `
        -GalleryResourceGroup @('rg-gallery')
    Assert-Equal 1 $withGalleryGroup.ExitCode '-ImageChainFile en -GalleryResourceGroup sluiten elkaar uit'
    foreach ($case in @(
        @{ Name = 'prefix'; Json = $script:ChainJson.Replace('rg-rise-gallery-primary', 'rg-gallery-primary') },
        @{ Name = 'region'; Json = $script:ChainJson.Replace('"swedencentral"', '"mars"') },
        @{ Name = 'duplicate'; Json = $script:ChainJson.Replace('rg-rise-gallery-standby', 'rg-rise-gallery-primary') },
        @{ Name = 'unknown'; Json = $script:ChainJson.Replace('"galleryGroups"', '"extra":1,"galleryGroups"') },
        @{ Name = 'installer'; Json = $script:ChainJson.Replace('rg-rise-aibnet', 'rg-rise-aib-we') },
        @{ Name = 'nonetwork'; Json = '{"galleryGroups":[{"name":"rg-rise-gallery-primary","location":"westeurope"}]}' }
    )) {
        $path = New-TestImageChainFile -Name "chain-$($case.Name).json" -Json $case.Json
        $run = Invoke-BootstrapScript `
            -PlanName "chain-$($case.Name)-plan.json" `
            -UseBuiltInRoles `
            -ImageChainFile $path
        Assert-Equal 1 $run.ExitCode "een ongeldig bestand ($($case.Name)) stopt het script"
    }
    Assert-Equal 0 @(
        $global:RISE_FAKE.Calls | Where-Object {
            ($_ -join ' ') -like 'group create*'
        }
    ).Count 'een ongeldig bestand maakt niets'
}

Invoke-RiseTest -Name 'Image-keten: groepen, sloten en rollen voor id-rise-aib' -Action {
    Reset-FakeBootstrapCloud
    $path = New-TestImageChainFile -Name 'chain-plan-input.json' -Json $script:ChainJson
    $dry = Invoke-BootstrapScript `
        -PlanName 'chain-plan.json' `
        -UseBuiltInRoles `
        -ImageChainFile $path
    $plan = Read-Plan -Run $dry
    Assert-Equal 0 $dry.ExitCode 'het plan met de image-keten is uitvoerbaar'
    foreach ($name in @('rg-rise-gallery-primary', 'rg-rise-gallery-standby', 'rg-rise-aibnet')) {
        Assert-Equal 'create' (
            Get-PlanItem -Plan $plan -Type 'ResourceGroup' -Identifier $name
        ).action "de groep $name wordt gemaakt"
    }
    Assert-Equal 'create' (
        Get-PlanItem `
            -Plan $plan `
            -Type 'Lock' `
            -Identifier 'rg-rise-gallery-primary/lock-rise-gallery-primary'
    ).action 'de gallery krijgt een lock'
    Assert-Equal 0 @(
        $plan.items | Where-Object {
            $_.type -eq 'Lock' -and $_.identifier -like 'rg-rise-aibnet/*'
        }
    ).Count 'het bouwnetwerk krijgt zonder verzoek geen lock'
    $chainRoles = @(
        $plan.items | Where-Object {
            $_.type -eq 'RoleAssignment' -and $_.identifier -like '*@id-rise-aib#*'
        }
    )
    Assert-Equal 3 $chainRoles.Count 'drie rollen voor id-rise-aib'
    Assert-Equal 2 @($chainRoles | Where-Object { $_.identifier -like 'Contributor@*' }).Count `
        'Contributor op de twee gallery-groepen'
    Assert-Equal 1 @($chainRoles | Where-Object { $_.identifier -like 'Network Contributor@*' }).Count `
        'Network Contributor op het bouwnetwerk'
    Assert-Equal 1 @(
        $plan.items | Where-Object {
            $_.type -eq 'Provider' -and $_.identifier -eq 'Microsoft.ManagedIdentity'
        }
    ).Count 'ook ManagedIdentity wordt gecontroleerd'

    $global:RISE_FAKE.Calls.Clear()
    $run = Invoke-BootstrapScript `
        -PlanName 'chain-execute.json' `
        -UseBuiltInRoles `
        -ImageChainFile $path `
        -Execute `
        -ConfirmPlanHash $plan.sha256
    Assert-Equal 0 $run.ExitCode 'de uitvoering met de image-keten slaagt'
    $commands = @($global:RISE_FAKE.Calls | ForEach-Object { $_ -join ' ' })
    Assert-Sequence -Commands $commands -ExpectedInOrder @(
        'group create --name rg-rise-gallery-primary',
        'role assignment create',
        'lock create --name lock-rise-gallery-primary'
    ) 'groepen komen vóór de rollen en de sloten'
    $groupCalls = @(
        $global:RISE_FAKE.Calls | Where-Object {
            ($_ -join ' ') -like 'group create --name rg-rise-*' -and
            ($_ -join ' ') -notlike '*rg-rise-identity-we*' -and
            ($_ -join ' ') -notlike '*rg-rise-aib-we*'
        }
    )
    Assert-Equal 3 $groupCalls.Count 'drie groepen van de keten zijn gemaakt'
    Assert-Equal 2 @($groupCalls | Where-Object { $_ -contains 'rise-purpose=gallery' }).Count `
        'de gallery-groepen krijgen rise-purpose=gallery'
    Assert-Equal 1 @($groupCalls | Where-Object { $_ -contains 'rise-purpose=image-network' }).Count `
        'het bouwnetwerk krijgt rise-purpose=image-network'
    Assert-Equal 2 @(
        $global:RISE_FAKE.Calls | Where-Object {
            ($_ -join ' ') -like 'lock create --name lock-rise-gallery-*'
        }
    ).Count 'twee gallery-sloten'
    $global:RISE_FAKE.Calls.Clear()
    $again = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'chain-plan-again.json' `
            -UseBuiltInRoles `
            -ImageChainFile $path
    )
    Assert-Equal 0 @(
        $again.items | Where-Object {
            $_.action -eq 'create' -and (
                $_.type -in @('ResourceGroup', 'Lock') -or
                $_.identifier -like '*@id-rise-aib#*'
            )
        }
    ).Count 'een tweede dry run vindt de keten compleet'
    Assert-True -Condition (
        (Get-PlanItem `
            -Plan $again `
            -Type 'ResourceGroup' `
            -Identifier 'rg-rise-gallery-primary').reason -like '*bevat nu 0 resources*'
    ) 'een bestaande groep van de keten toont dat ze leeg is'
    $global:RISE_FAKE.Resources['rg-rise-gallery-primary'].Add(
        [pscustomobject]@{
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-rise-gallery-primary/providers/Microsoft.Compute/galleries/gal1'
            name = 'gal1'
            type = 'Microsoft.Compute/galleries'
        })
    $filled = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'chain-plan-filled.json' `
            -UseBuiltInRoles `
            -ImageChainFile $path
    )
    Assert-True -Condition (
        (Get-PlanItem `
            -Plan $filled `
            -Type 'ResourceGroup' `
            -Identifier 'rg-rise-gallery-primary').reason -like '*bevat nu 1 resources*'
    ) 'een bestaande groep van de keten toont hoeveel resources erin staan'
    Assert-True -Condition ($filled.sha256 -ne $again.sha256) `
        'de inhoud van de groep telt mee in de hash van het plan'
}

Invoke-RiseTest -Name 'Image-keten: zonder -UseBuiltInRoles krijgt id-rise-aib smalle rollen op de gallery-groepen en het bouwnetwerk' -Action {
    Reset-FakeBootstrapCloud
    $path = New-TestImageChainFile -Name 'chain-custom-input.json' -Json $script:ChainJson
    $dry = Invoke-BootstrapScript `
        -PlanName 'chain-custom-plan.json' `
        -ImageChainFile $path
    $plan = Read-Plan -Run $dry
    Assert-Equal 0 $dry.ExitCode 'het plan met de keten en aangepaste rollen is uitvoerbaar'
    $chainRoles = @(
        $plan.items | Where-Object {
            $_.type -eq 'RoleAssignment' -and $_.identifier -like '*@id-rise-aib#*'
        }
    )
    Assert-Equal 3 $chainRoles.Count 'drie rollen voor id-rise-aib'
    Assert-Equal 2 @($chainRoles | Where-Object { $_.identifier -like 'RISE Image Builder@*' }).Count `
        'de smalle rol op de twee gallery-groepen'
    Assert-Equal 1 @($chainRoles | Where-Object { $_.identifier -like 'RISE Image Builder Network@*' }).Count `
        'de smalle netwerkrol op het bouwnetwerk'
    Assert-Equal 0 @($chainRoles | Where-Object { $_.identifier -like 'Contributor@*' -or $_.identifier -like 'Network Contributor@*' }).Count `
        'id-rise-aib krijgt geen brede rol'
    Assert-Equal 0 @($plan.items | Where-Object { $_.type -eq 'GalleryAssignment' }).Count `
        'de keten vervangt de melding dat er geen gallery-scope is'
    foreach ($roleName in @('RISE Image Builder', 'RISE Image Builder Network')) {
        Assert-Equal 'create' (
            Get-PlanItem -Plan $plan -Type 'RoleDefinition' -Identifier $roleName
        ).action "de rol $roleName wordt gemaakt"
    }

    $global:RISE_FAKE.Calls.Clear()
    $run = Invoke-BootstrapScript `
        -PlanName 'chain-custom-execute.json' `
        -ImageChainFile $path `
        -Execute `
        -ConfirmPlanHash $plan.sha256
    Assert-Equal 0 $run.ExitCode 'de uitvoering met de smalle rollen slaagt'
    $commands = @($global:RISE_FAKE.Calls | ForEach-Object { $_ -join ' ' })
    Assert-Sequence -Commands $commands -ExpectedInOrder @(
        'role definition create',
        'group create --name rg-rise-gallery-primary',
        'role assignment create',
        'lock create --name lock-rise-gallery-primary'
    ) 'de rol en de groep bestaan vóór de toewijzing, het slot komt daarna'
    foreach ($gallery in @('rg-rise-gallery-primary', 'rg-rise-gallery-standby')) {
        Assert-Equal 1 @(
            $commands | Where-Object {
                $_ -like "role assignment create*--role RISE Image Builder --scope */resourceGroups/$gallery --assignee-object-id*"
            }
        ).Count "de smalle rol staat op $gallery"
    }
    Assert-Equal 1 @(
        $commands | Where-Object {
            $_ -like 'role assignment create*--role RISE Image Builder Network --scope */resourceGroups/rg-rise-aibnet --assignee-object-id*'
        }
    ).Count 'de smalle netwerkrol staat op het bouwnetwerk'
    $networkRole = @(
        $global:RISE_FAKE.Roles | Where-Object { $_.roleName -eq 'RISE Image Builder Network' }
    ) | Select-Object -First 1
    Assert-True -Condition ($null -ne $networkRole) 'de netwerkrol is gemaakt'
    Assert-Equal 'Microsoft.Network/virtualNetworks/read,Microsoft.Network/virtualNetworks/subnets/join/action,Microsoft.Network/virtualNetworks/subnets/read' `
        (@($networkRole.permissions[0].actions | Sort-Object) -join ',') 'precies drie netwerkacties'
    Assert-Equal 0 (
        @($networkRole.permissions[0].notActions).Count +
        @($networkRole.permissions[0].dataActions).Count
    ) 'de netwerkrol heeft geen uitsluitingen en geen data-acties'

    $global:RISE_FAKE.Calls.Clear()
    $withoutChain = Read-Plan -Run (
        Invoke-BootstrapScript -PlanName 'no-chain-roles-plan.json'
    )
    Assert-Equal 0 @(
        $withoutChain.items | Where-Object {
            $_.type -eq 'RoleDefinition' -and $_.identifier -eq 'RISE Image Builder Network'
        }
    ).Count 'zonder keten bestaat de netwerkrol niet in het plan'
}

Invoke-RiseTest -Name 'Image-keten: een slot op het bouwnetwerk alleen op verzoek, en afwijkende groepen blokkeren' -Action {
    Reset-FakeBootstrapCloud
    $withLock = New-TestImageChainFile `
        -Name 'chain-lock.json' `
        -Json $script:ChainJson.Replace('}}', '},"lockBuildNetworkGroup":true}')
    $plan = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'chain-lock-plan.json' `
            -UseBuiltInRoles `
            -ImageChainFile $withLock
    )
    Assert-Equal 'create' (
        Get-PlanItem `
            -Plan $plan `
            -Type 'Lock' `
            -Identifier 'rg-rise-aibnet/lock-rise-aibnet'
    ).action 'op verzoek krijgt het bouwnetwerk een slot'

    Reset-FakeBootstrapCloud
    $global:RISE_FAKE.Groups.Add([pscustomobject]@{
        name = 'rg-rise-gallery-primary'
        id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-rise-gallery-primary'
        location = 'westeurope'
        tags = @{ 'rise-owner' = 'rise'; workload = 'rise' }
        managedBy = ''
    })
    $global:RISE_FAKE.Locks['rg-rise-gallery-primary'] =
        [System.Collections.Generic.List[object]]::new()
    $path = New-TestImageChainFile -Name 'chain-existing.json' -Json $script:ChainJson
    $missingPurpose = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'chain-existing-plan.json' `
            -UseBuiltInRoles `
            -ImageChainFile $path
    )
    Assert-Equal 'block' (
        Get-PlanItem `
            -Plan $missingPurpose `
            -Type 'ResourceGroup' `
            -Identifier 'rg-rise-gallery-primary'
    ).action 'een bestaande groep zonder rise-purpose wordt niet overgenomen'
}

Invoke-RiseTest -Name 'Image-keten: in Lighthouse krijgen de rollen van id-rise-aib de gedelegeerde koppeling' -Action {
    Reset-FakeBootstrapCloud
    $global:RISE_FAKE.ArmTokenTenant =
        '00000000-0000-0000-0000-000000000011'
    $global:RISE_FAKE.Subscription.managedByTenants = @(
        [pscustomobject]@{
            tenantId = $global:RISE_FAKE.ArmTokenTenant
        }
    )
    $path = New-TestImageChainFile -Name 'chain-lighthouse.json' -Json $script:ChainJson
    $plan = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'chain-lighthouse-plan.json' `
            -UseBuiltInRoles `
            -ImageChainFile $path
    )
    $run = Invoke-BootstrapScript `
        -PlanName 'chain-lighthouse-execute.json' `
        -UseBuiltInRoles `
        -ImageChainFile $path `
        -Execute `
        -ConfirmPlanHash $plan.sha256
    Assert-Equal 0 $run.ExitCode 'de uitvoering in Lighthouse slaagt'
    Assert-Equal 4 $global:RISE_FAKE.DelegatedAssignments.Count `
        'Azure bewaart de toewijzing van de proof-identiteit en de drie van Image Builder'
    Assert-Equal 8 @(
        $global:RISE_FAKE.Calls | Where-Object {
            ($_ -join ' ') -like 'rest --method put *roleAssignments*'
        }
    ).Count 'elke toewijzing krijgt een aanvraag en een bevestiging'
}

Invoke-RiseTest -Name 'B20: Image Builder role requires exact gallery scopes' -Action {
    Reset-FakeBootstrapCloud
    $plan = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'gallery-none.json')
    Assert-Equal 'show' (
        Get-PlanItem `
            -Plan $plan `
            -Type 'GalleryAssignment' `
            -Identifier 'id-rise-aib'
    ).action 'missing gallery scope is reported and skipped'

    $gallery = New-FakeObject `
        -Name 'rg-gallery' `
        -Id '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-gallery'
    $global:RISE_FAKE.Groups.Add($gallery)
    $plan = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'gallery-one.json' `
        -GalleryResourceGroup @('rg-gallery'))
    $galleryItems = @(
        $plan.items | Where-Object {
            $_.type -eq 'RoleAssignment' -and
            $_.identifier -like 'RISE Image Builder@id-rise-aib*'
        }
    )
    Assert-Equal 1 $galleryItems.Count 'exactly one gallery assignment'
    Assert-Equal 0 @(
        $galleryItems | Where-Object {
            $_.identifier -like '*rg-rise-aib-we*'
        }
    ).Count 'identity group is never a silent gallery scope'

    $plan = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'gallery-missing.json' `
        -GalleryResourceGroup @('rg-gallery-missing'))
    Assert-Equal 'block' (
        Get-PlanItem `
            -Plan $plan `
            -Type 'GalleryAssignment' `
            -Identifier 'rg-gallery-missing'
    ).action 'unknown gallery scope blocks'
}

Invoke-RiseTest -Name 'B21: OIDC subject requires complete immutable configuration' -Action {
    Reset-FakeBootstrapCloud
    $global:RISE_FAKE.GitHubOidc.Remove('use_immutable_subject')
    $plan = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'oidc-missing.json')
    Assert-Equal 'block' (
        Get-PlanItem `
            -Plan $plan `
            -Type 'FederatedSubject' `
            -Identifier 'fic-rise-azure-proof'
    ).action 'missing immutable field blocks'

    Reset-FakeBootstrapCloud
    $plan = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'oidc-override-mismatch.json' `
        -FederatedSubject 'repo:wrong/repo:environment:azure-proof')
    Assert-Equal 'block' (
        Get-PlanItem `
            -Plan $plan `
            -Type 'FederatedSubject' `
            -Identifier 'fic-rise-azure-proof'
    ).action 'override must match repository and environment'

    Reset-FakeBootstrapCloud
    $plan = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'oidc-override-numeric-mismatch.json' `
        -FederatedSubject 'repo:owner@271/repository@315:environment:azure-proof')
    Assert-Equal 'block' (
        Get-PlanItem `
            -Plan $plan `
            -Type 'FederatedSubject' `
            -Identifier 'fic-rise-azure-proof'
    ).action 'numeric override must match the read repository IDs'

    $acceptedOverrides = @(
        @{
            Name = 'numeric'
            Immutable = $true
            Subject = 'repo:owner@271/repository@314:environment:azure-proof'
        },
        @{
            Name = 'names'
            Immutable = $false
            Subject = 'repo:owner/repository:environment:azure-proof'
        }
    )
    foreach ($case in $acceptedOverrides) {
        Reset-FakeBootstrapCloud
        $global:RISE_FAKE.GitHubOidc['use_immutable_subject'] = $case.Immutable
        $plan = Read-Plan -Run (Invoke-BootstrapScript `
            -PlanName "oidc-override-$($case.Name)-ok.json" `
            -FederatedSubject $case.Subject)
        Assert-Equal 0 @(
            $plan.items | Where-Object { $_.type -eq 'FederatedSubject' }
        ).Count "a correct $($case.Name) override is accepted"
        Assert-Equal 1 @(
            $plan.items | Where-Object {
                $_.type -eq 'FederatedCredential' -and
                $_.action -eq 'create'
            }
        ).Count "the credential is planned with the $($case.Name) override"
    }

    Reset-FakeBootstrapCloud
    $plan = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'oidc-override-names-immutable.json' `
        -FederatedSubject 'repo:owner/repository:environment:azure-proof')
    Assert-Equal 'block' (
        Get-PlanItem `
            -Plan $plan `
            -Type 'FederatedSubject' `
            -Identifier 'fic-rise-azure-proof'
    ).action 'a subject with names alone never matches an immutable repository'
}

Invoke-RiseTest -Name 'B22: identity observations are keyed by resource ID and assignment scope' -Action {
    Reset-FakeBootstrapCloud -Full
    foreach ($suffix in @('one', 'two')) {
        $group = "foreign-$suffix"
        $global:RISE_FAKE.Identities[$group] =
            [System.Collections.Generic.List[object]]::new()
        $global:RISE_FAKE.Identities[$group].Add(
            [pscustomobject]@{
                id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/$group/providers/Microsoft.ManagedIdentity/userAssignedIdentities/shared-name"
                name = 'shared-name'
                principalId = "principal-$suffix"
                tags = @{}
            })
        $global:RISE_FAKE.RoleAssignments.Add(
            [pscustomobject]@{
                id = "/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleAssignments/foreign-$suffix"
                name = "foreign-$suffix"
                roleDefinitionId = '/roleDefinitions/foreign'
                roleDefinitionName = 'Contributor'
                principalId = "principal-$suffix"
                scope =
                    '/subscriptions/00000000-0000-0000-0000-000000000000'
                condition = if ($suffix -eq 'one') { 'condition-one' } else { 'condition-two' }
                description = 'external'
            })
    }
    $plan = Read-Plan -Run (Invoke-BootstrapScript `
        -PlanName 'identity-full-id.json')
    $observations = @(
        $plan.items | Where-Object {
            $_.type -eq 'IdentityObservation' -and
            $_.identifier -like 'shared-name#*'
        }
    )
    Assert-Equal 2 $observations.Count 'duplicate names remain two identities'
    Assert-Equal 2 @(
        $plan.items | Where-Object {
            $_.type -eq 'IdentityAcceptance' -and
            $_.action -eq 'block'
        }
    ).Count 'each identity scope is independently blocked'
}

Invoke-RiseTest -Name 'B23-B24: providers eight, no wait, secrets always set' -Action {
    Reset-FakeBootstrapCloud
    $dry = Invoke-BootstrapScript -PlanName 'providers-eight.json'
    $plan = Read-Plan -Run $dry
    Assert-Equal 8 @(
        $plan.items | Where-Object { $_.type -eq 'Provider' }
    ).Count 'all eight providers are checked'
    $run = Invoke-BootstrapScript `
        -PlanName 'providers-eight-execute.json' `
        -Execute `
        -ConfirmPlanHash $plan.sha256
    Assert-Equal 0 $run.ExitCode 'registration and secrets finish'
    Assert-Equal 0 @(
        $global:RISE_FAKE.Calls |
            Where-Object {
                $_ -contains '--wait'
            }
    ).Count 'provider registration never uses unbounded --wait'
    Assert-Equal 3 @(
        $global:RISE_FAKE.GhCalls |
            Where-Object {
                $_.Count -gt 1 -and
                $_[0] -eq 'secret' -and
                $_[1] -eq 'set'
            }
    ).Count 'all three secrets are set every Execute'

    foreach ($state in @('Registering', 'Onbekend')) {
        Reset-FakeBootstrapCloud
        $global:RISE_FAKE.Providers[
            'Microsoft.DesktopVirtualization'] = $state
        $plan = Read-Plan -Run (Invoke-BootstrapScript `
            -PlanName "provider-$state.json")
        Assert-Equal 'block' (
            Get-PlanItem `
                -Plan $plan `
                -Type 'Provider' `
                -Identifier 'Microsoft.DesktopVirtualization'
        ).action "$state wordt apart gemeld en niet vrijgegeven"
    }
}

Invoke-RiseTest -Name 'B24b: Microsoft.ManagedIdentity wordt vóór de eerste identiteit geregistreerd en een registratie door de CLI blokkeert niet' -Action {
    Reset-FakeBootstrapCloud
    $global:RISE_FAKE.Providers['Microsoft.ManagedIdentity'] =
        'NotRegistered'
    $plan = Read-Plan -Run (
        Invoke-BootstrapScript -PlanName 'identity-provider-plan.json')
    Assert-Equal 'register' (
        Get-PlanItem `
            -Plan $plan `
            -Type 'Provider' `
            -Identifier 'Microsoft.ManagedIdentity'
    ).action 'een niet geregistreerde identiteitenprovider wordt gepland'
    $global:RISE_FAKE.Calls.Clear()
    $run = Invoke-BootstrapScript `
        -PlanName 'identity-provider-execute.json' `
        -Execute `
        -ConfirmPlanHash $plan.sha256
    Assert-Equal 0 $run.ExitCode 'de installatie rondt af'
    $commands = @(
        $global:RISE_FAKE.Calls | ForEach-Object { $_ -join ' ' }
    )
    Assert-Sequence -Commands $commands -ExpectedInOrder @(
        'group create --name rg-rise-identity-we',
        'provider register --namespace Microsoft.ManagedIdentity',
        'identity create --resource-group rg-rise-identity-we --name id-rise-proof'
    ) 'de provider staat vóór de eerste identiteit'
    Assert-Equal 1 @(
        $commands | Where-Object {
            $_ -like 'provider register --namespace Microsoft.ManagedIdentity*'
        }
    ).Count 'de provider wordt maar een keer geregistreerd'

    Reset-FakeBootstrapCloud
    $plan = Read-Plan -Run (
        Invoke-BootstrapScript -PlanName 'implicit-provider-plan.json')
    Assert-Equal 'register' (
        Get-PlanItem `
            -Plan $plan `
            -Type 'Provider' `
            -Identifier 'Microsoft.KeyVault'
    ).action 'de plannende dry run ziet de provider als niet geregistreerd'
    $global:RISE_FAKE.ProviderImplicit = @('Microsoft.KeyVault')
    $global:RISE_FAKE.Calls.Clear()
    $implicit = Invoke-BootstrapScript `
        -PlanName 'implicit-provider-execute.json' `
        -Execute `
        -ConfirmPlanHash $plan.sha256
    Assert-Equal 0 $implicit.ExitCode `
        'een provider die al geregistreerd is, stopt de installatie niet'
    Assert-Equal 0 @(
        $global:RISE_FAKE.Calls | Where-Object {
            ($_ -join ' ') -like 'provider register --namespace Microsoft.KeyVault*'
        }
    ).Count 'het script registreert haar niet nog eens'
}

Invoke-RiseTest -Name 'B26: beleidsdefinities van beheergroepen blokkeren het plan niet, een definitie van een ander subscription wel' -Action {
    Reset-FakeBootstrapCloud
    $global:RISE_FAKE.InheritedPolicyDefinitions = 'mg'
    $dry = Invoke-BootstrapScript -PlanName 'inherited-policy-plan.json'
    $plan = Read-Plan -Run $dry
    Assert-Equal 'create' (
        Get-PlanItem `
            -Plan $plan `
            -Type 'PolicyDefinition' `
            -Identifier 'rise-deny-vm-outside-allowed-regions'
    ).action 'de definitie wordt gewoon gepland naast die van de beheergroepen'
    Assert-Equal 0 $dry.ExitCode 'het plan met overgeërfde definities is uitvoerbaar'
    $run = Invoke-BootstrapScript `
        -PlanName 'inherited-policy-execute.json' `
        -Execute `
        -ConfirmPlanHash $plan.sha256
    Assert-Equal 0 $run.ExitCode 'de uitvoering slaagt met overgeërfde definities'
    Assert-Equal 1 @(
        $global:RISE_FAKE.PolicyDefinitions | Where-Object {
            $_.name -eq 'rise-deny-vm-outside-allowed-regions'
        }
    ).Count 'de eigen definitie is gemaakt en die van de beheergroepen zijn niet aangeraakt'

    Reset-FakeBootstrapCloud
    $global:RISE_FAKE.InheritedPolicyDefinitions = 'foreign'
    $foreign = Read-Plan -Run (
        Invoke-BootstrapScript -PlanName 'foreign-policy-plan.json')
    Assert-Equal 'block' (
        Get-PlanItem `
            -Plan $foreign `
            -Type 'PolicyDefinition' `
            -Identifier 'rise-deny-vm-outside-allowed-regions'
    ).action 'een definitie buiten het subscription die geen beheergroep is, blokkeert nog steeds'
}

Invoke-RiseTest -Name 'B25: bootstrap plan file is optional and CreateNew' -Action {
    Reset-FakeBootstrapCloud
    $arguments = @{
        SubscriptionId =
            '00000000-0000-0000-0000-000000000000'
        AllowedSubscriptionsFile = New-TestAllowedSubscriptions
        GitHubRepository = 'owner/repository'
        OwnerGitHubLogin = 'owner'
        AllowedLocation = $script:TestAllowedLocations
    }
    $global:RISE_SCRIPT_EXIT_CODE = 1
    [void] (. (Join-Path $script:RepositoryRoot `
        'deploy\bootstrap\Install-RiseAzure.ps1') @arguments *>&1)
    Assert-Equal 0 $global:RISE_SCRIPT_EXIT_CODE `
        'no PlanFile is required'

    $existing = Get-TestRuntimePath -Name 'bootstrap-existing.json'
    'existing' | Set-Content -LiteralPath $existing -Encoding utf8NoBOM
    $arguments.PlanFile = $existing
    $global:RISE_SCRIPT_EXIT_CODE = 1
    [void] (. (Join-Path $script:RepositoryRoot `
        'deploy\bootstrap\Install-RiseAzure.ps1') @arguments *>&1)
    Assert-Equal 1 $global:RISE_SCRIPT_EXIT_CODE `
        'existing plan is not overwritten'
}

Invoke-RiseTest -Name 'R3 B10/B12: allowlist and GitHub read state block writes' -Action {
    Reset-FakeBootstrapCloud
    $allowed = New-TestAllowedSubscriptions `
        -GitHubRepository 'owner/allowed'
    $plan = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'r3-bootstrap-repository-binding.json' `
            -AllowedSubscriptionsFile $allowed
    )
    Assert-True -Condition (
        @($plan.items | Where-Object {
            $_.type -in @('GitHubEnvironment', 'GitHubSecret') -and
            $_.action -eq 'block'
        }).Count -gt 0
    ) 'allowlist mismatch blocks GitHub writes'
    Assert-Equal 0 @($global:RISE_FAKE.GhCalls).Count `
        'allowlist mismatch prevents every GitHub action'

    foreach ($failure in @(
        'HTTP 403: Forbidden',
        'HTTP 503: temporary failure'
    )) {
        Reset-FakeBootstrapCloud
        $global:RISE_FAKE.GhFailEnvironmentRead = $true
        $global:RISE_FAKE.GhFailEnvironmentText = $failure
        $dry = Invoke-BootstrapScript `
            -PlanName "r3-github-read-$($failure.Substring(5,3)).json"
        $plan = Read-Plan -Run $dry
        Assert-Equal 'block' (
            Get-PlanItem `
                -Plan $plan `
                -Type 'GitHubEnvironment' `
                -Identifier 'azure-proof'
        ).action "$failure never plans a create"
        $global:RISE_FAKE.GhCalls.Clear()
        [void] (Invoke-BootstrapScript `
            -PlanName "r3-github-read-execute-$($failure.Substring(5,3)).json" `
            -Execute `
            -ConfirmPlanHash $plan.sha256)
        Assert-Equal 0 @(
            $global:RISE_FAKE.GhCalls |
                Where-Object {
                    ($_ -join ' ') -like
                        'api --method PUT *environments*'
                }
        ).Count "$failure reaches no GitHub PUT"
    }
}

Invoke-RiseTest -Name 'R3 B13: create-only recheck and REST preconditions' -Action {
    Reset-FakeBootstrapCloud
    $dry = Invoke-BootstrapScript `
        -PlanName 'r3-create-race-plan.json'
    $plan = Read-Plan -Run $dry
    $global:RISE_FAKE.AppearGroupOnShow =
        'rg-rise-identity-we'
    $global:RISE_FAKE.Calls.Clear()
    $run = Invoke-BootstrapScript `
        -PlanName 'r3-create-race-execute.json' `
        -Execute `
        -ConfirmPlanHash $plan.sha256
    Assert-Equal 1 $run.ExitCode `
        'object appearing after hash blocks the create'
    Assert-Equal 0 @(
        $global:RISE_FAKE.Calls |
            Where-Object {
                ($_ -join ' ') -like
                    'group create --name rg-rise-identity-we*'
            }
    ).Count 'upsert is not called after the object appears'

    Reset-FakeBootstrapCloud
    $dry = Invoke-BootstrapScript `
        -PlanName 'r3-rest-precondition-plan.json' `
        -BudgetEmail 'nep-budget-ontvanger'
    $plan = Read-Plan -Run $dry
    [void] (Invoke-BootstrapScript `
        -PlanName 'r3-rest-precondition-execute.json' `
        -BudgetEmail 'nep-budget-ontvanger' `
        -Execute `
        -ConfirmPlanHash $plan.sha256)
    $puts = @(
        $global:RISE_FAKE.Calls | Where-Object {
            $line = $_ -join ' '
            $line -like 'rest --method put *'
        }
    )
    Assert-True -Condition ($puts.Count -gt 0) `
        'the contract run reaches ARM PUT calls'
    foreach ($put in $puts) {
        Assert-True -Condition (
            ($put -contains '--headers') -and
            ($put -contains 'If-None-Match=*')
        ) 'every ARM PUT has an If-None-Match create precondition'
    }
}

Invoke-RiseTest -Name 'R3 B14: locks and policy use exact paths and complete fields' -Action {
    Reset-FakeBootstrapCloud -Full
    $global:RISE_FAKE.Locks['rg-rise-aib-we'].Clear()
    $global:RISE_FAKE.Locks['rg-rise-aib-we'].Add(
        [pscustomobject]@{
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-rise-aib-we/providers/Microsoft.Compute/virtualMachines/child/providers/Microsoft.Authorization/locks/lock-rise-aib'
            name = 'lock-rise-aib'
            level = 'CanNotDelete'
            notes = 'RISE-OWNED wrong scope'
        })
    $lockPlan = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'r3-lock-exact-scope.json')
    Assert-Equal 'block' (
        Get-PlanItem `
            -Plan $lockPlan `
            -Type 'Lock' `
            -Identifier 'rg-rise-aib-we/lock-rise-aib'
    ).action 'same lock name on child scope blocks'

    Reset-FakeBootstrapCloud -Full
    $global:RISE_FAKE.PolicyAssignments[0].id =
        '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/other/providers/Microsoft.Authorization/policyAssignments/rise-allowed-locations'
    $global:RISE_FAKE.PolicyAssignments[0].scope =
        '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/other'
    $policyPlan = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'r3-policy-exact-scope.json')
    Assert-Equal 'block' (
        Get-PlanItem `
            -Plan $policyPlan `
            -Type 'PolicyAssignment' `
            -Identifier 'rise-allowed-locations'
    ).action 'group-scoped assignment is not the target'

    Reset-FakeBootstrapCloud -Full
    $global:RISE_FAKE.PolicyDefinitions[0].id =
        '/providers/Microsoft.Management/managementGroups/example/providers/Microsoft.Authorization/policyDefinitions/rise-deny-vm-outside-allowed-regions'
    $definitionPlan = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'r3-policy-definition-scope.json')
    Assert-Equal 'block' (
        Get-PlanItem `
            -Plan $definitionPlan `
            -Type 'PolicyDefinition' `
            -Identifier `
                'rise-deny-vm-outside-allowed-regions'
    ).action 'same definition name at higher scope blocks'
}

Invoke-RiseTest -Name 'R5: existing budget requires rise-owned notification marker' -Action {
    $budgetId =
        '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Consumption/budgets/rise-proof-budget'
    Reset-FakeBootstrapCloud
    $global:RISE_FAKE.Budgets.Add(
        [pscustomobject]@{
            id = $budgetId
            name = 'rise-proof-budget'
            amount = 100
            timeGrain = 'Monthly'
            notifications = @{
                Actual_GreaterThan_80_Percent = @{
                    contactEmails = @('nep-budget-ontvanger')
                }
            }
        })
    $withoutMarker = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'budget-no-rise-owned-marker.json' `
            -BudgetEmail 'nep-budget-ontvanger'
    )
    Assert-Equal 'block' (
        Get-PlanItem `
            -Plan $withoutMarker `
            -Type 'Budget' `
            -Identifier 'rise-proof-budget'
    ).action 'same budget without marker is not owned'

    Reset-FakeBootstrapCloud
    $global:RISE_FAKE.Budgets.Add(
        [pscustomobject]@{
            id = $budgetId
            name = 'rise-proof-budget'
            amount = 100
            timeGrain = 'Monthly'
            notifications = @{
                'rise-owned-actual-80' = @{
                    contactEmails = @('nep-budget-ontvanger')
                }
            }
        })
    $withMarker = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'budget-rise-owned-marker.json' `
            -BudgetEmail 'nep-budget-ontvanger'
    )
    Assert-Equal 'existing' (
        Get-PlanItem `
            -Plan $withMarker `
            -Type 'Budget' `
            -Identifier 'rise-proof-budget'
    ).action 'matching budget with marker is existing'

    Reset-FakeBootstrapCloud
    $create = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'budget-create-marker-plan.json' `
            -BudgetEmail 'nep-budget-ontvanger'
    )
    Assert-Equal 'create' (
        Get-PlanItem `
            -Plan $create `
            -Type 'Budget' `
            -Identifier 'rise-proof-budget'
    ).action 'missing matching budget is planned as create'
    [void] (Invoke-BootstrapScript `
        -PlanName 'budget-create-marker-execute.json' `
        -BudgetEmail 'nep-budget-ontvanger' `
        -Execute `
        -ConfirmPlanHash $create.sha256)
    Assert-True -Condition (
        @(
            $global:RISE_FAKE.Budgets[0].
                properties.notifications.PSObject.Properties |
                Where-Object { $_.Name.StartsWith('rise-owned-') }
        ).Count -gt 0
    ) 'created budget body contains rise-owned notification key'
}

Invoke-RiseTest -Name 'R3 B15: Lighthouse uses caller tenant facts' -Action {
    Reset-FakeBootstrapCloud
    $sameTenant = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'r3-lighthouse-same-tenant.json')
    [void] (Invoke-BootstrapScript `
        -PlanName 'r3-lighthouse-same-tenant-execute.json' `
        -Execute `
        -ConfirmPlanHash $sameTenant.sha256)
    Assert-Equal 0 @(
        $global:RISE_FAKE.Calls | Where-Object {
            ($_ -join ' ') -like
                'rest --method put *roleAssignments*'
        }
    ).Count 'same-tenant caller uses ordinary assignment calls'
    Assert-True -Condition (
        @($global:RISE_FAKE.Calls | Where-Object {
            ($_ -join ' ') -like 'role assignment create*'
        }).Count -gt 0
    ) 'same-tenant caller makes the assignments itself'

    Reset-FakeBootstrapCloud
    $global:RISE_FAKE.ArmTokenTenant =
        '00000000-0000-0000-0000-000000000011'
    $global:RISE_FAKE.Subscription.managedByTenants = @(
        [pscustomobject]@{}
    )
    $incomplete = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'r3-lighthouse-incomplete.json')
    Assert-Equal 2 @(
        $incomplete.items | Where-Object {
            $_.type -eq 'RoleAssignment' -and
            $_.action -eq 'block'
        }
    ).Count 'managedByTenants with no tenantId blocks UAMI writes'
}

Invoke-RiseTest -Name 'R3 B16-B18: branch type, OIDC repository and assignment exceptions' -Action {
    Reset-FakeBootstrapCloud -Full
    $global:RISE_FAKE.GitHubBranchPolicies[0].PSObject.Properties.Remove(
        'type')
    $branchPlan = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'r3-branch-type.json')
    Assert-Equal 'block' (
        Get-PlanItem `
            -Plan $branchPlan `
            -Type 'GitHubEnvironment' `
            -Identifier 'azure-proof'
    ).action 'missing branch type is not accepted'

    Reset-FakeBootstrapCloud
    $global:RISE_FAKE.GhFailRepositoryRead = $true
    $oidc = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'r3-repository-read-failed.json')
    Assert-Equal 'block' (
        Get-PlanItem `
            -Plan $oidc `
            -Type 'FederatedSubject' `
            -Identifier 'fic-rise-azure-proof'
    ).action 'failed repository read requires explicit subject'

    Reset-FakeBootstrapCloud -Full
    $foreignGroup = 'rg-exception'
    $global:RISE_FAKE.Identities[$foreignGroup] =
        [System.Collections.Generic.List[object]]::new()
    $foreign = [pscustomobject]@{
        id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/$foreignGroup/providers/Microsoft.ManagedIdentity/userAssignedIdentities/accepted"
        name = 'accepted'
        principalId = 'principal-accepted'
        tags = @{}
    }
    $global:RISE_FAKE.Identities[$foreignGroup].Add($foreign)
    $global:RISE_FAKE.RoleAssignments.Add(
        [pscustomobject]@{
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleAssignments/accepted'
            name = 'accepted'
            roleDefinitionId =
                '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/reader'
            roleDefinitionName = 'Reader'
            principalId = 'principal-accepted'
            principalType = 'ServicePrincipal'
            scope =
                '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/accepted-scope'
            condition = ''
            description = 'external'
        })
    $hash = Get-RiseSha256 `
        -Text (ConvertTo-RiseCanonicalJson -Value @(
            [ordered]@{
                role = 'Reader'
                scope =
                    '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/accepted-scope'
                condition = ''
            }
        ))
    $exceptionFile = Get-TestRuntimePath `
        -Name 'r3-exceptions.json'
    @(
        @{
            identityResourceId = $foreign.id
            assignmentHash = $hash
        }
    ) | ConvertTo-Json -Depth 5 |
        Set-Content -LiteralPath $exceptionFile -Encoding utf8NoBOM
    $acceptedPlan = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'r3-exception-exact.json' `
            -IdentityExceptionsFile $exceptionFile)
    Assert-Equal 1 @(
        $acceptedPlan.items | Where-Object {
            $_.type -eq 'IdentityException' -and
            $_.identifier -eq 'accepted'
        }
    ).Count 'exact identity and assignment hash is accepted'

    $global:RISE_FAKE.RoleAssignments.Add(
        [pscustomobject]@{
            id = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleAssignments/new-grant'
            name = 'new-grant'
            roleDefinitionId =
                '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/contributor'
            roleDefinitionName = 'Contributor'
            principalId = 'principal-accepted'
            principalType = 'ServicePrincipal'
            scope =
                '/subscriptions/00000000-0000-0000-0000-000000000000'
            condition = ''
            description = 'external'
        })
    $changed = Read-Plan -Run (
        Invoke-BootstrapScript `
            -PlanName 'r3-exception-new-grant.json' `
            -IdentityExceptionsFile $exceptionFile)
    Assert-Equal 'block' (
        Get-PlanItem `
            -Plan $changed `
            -Type 'IdentityAcceptance' `
            -Identifier 'accepted'
    ).action 'new grant invalidates the exception'
}

Invoke-RiseTest -Name 'R3 B19/B20: shared provider deadline and existing secrets' -Action {
    $expired = [DateTimeOffset]::UtcNow.AddSeconds(-1)
    Reset-FakeBootstrapCloud
    $bootstrapArguments = @{
        SubscriptionId =
            '00000000-0000-0000-0000-000000000000'
        AllowedSubscriptionsFile = New-TestAllowedSubscriptions
        GitHubRepository = 'owner/repository'
        OwnerGitHubLogin = 'owner'
        AllowedLocation = $script:TestAllowedLocations
        ProviderTimeoutMinutes = 1
    }
    [void] (. (Join-Path $script:RepositoryRoot `
        'deploy\bootstrap\Install-RiseAzure.ps1') `
        @bootstrapArguments *>&1)
    foreach ($provider in @(
        'Microsoft.ContainerInstance',
        'Microsoft.KeyVault'
    )) {
        $state = Wait-RiseProvider `
            -Namespace $provider `
            -Deadline $expired
        Assert-True -Condition (-not $state.Complete) `
            "$provider shares the expired deadline"
    }
    $global:RISE_FAKE.Calls.Clear()
    try {
        [void] (Assert-RiseProviderDeadline -Deadline $expired)
        throw 'expired deadline was not rejected'
    }
    catch {
        if ($_.Exception.Message -notlike
            'De gezamenlijke providerdeadline is verstreken*') {
            throw
        }
    }
    Assert-Equal 0 @(
        $global:RISE_FAKE.Calls | Where-Object {
            ($_ -join ' ') -like 'provider *'
        }
    ).Count 'no provider read or registration starts after the deadline'

    Reset-FakeBootstrapCloud -Full
    $dry = Invoke-BootstrapScript `
        -PlanName 'r3-existing-secrets-plan.json'
    $plan = Read-Plan -Run $dry
    $run = Invoke-BootstrapScript `
        -PlanName 'r3-existing-secrets-execute.json' `
        -Execute `
        -ConfirmPlanHash $plan.sha256
    Assert-Equal 0 $run.ExitCode `
        'full environment can rotate existing secrets'
    Assert-Equal 3 @(
        $global:RISE_FAKE.GhCalls | Where-Object {
            $_.Count -gt 1 -and
            $_[0] -eq 'secret' -and
            $_[1] -eq 'set'
        }
    ).Count 'all three existing secrets are set again'
}

Invoke-RiseTest -Name 'R3 A9/B10: plan and console redact IDs and preserve fixed fields' -Action {
    Reset-FakeBootstrapCloud -Full
    $condition =
        "condition 00000000-0000-0000-0000-000000000011 " +
        "/subscriptions/00000000-0000-0000-0000-000000000099"
    $global:RISE_FAKE.RoleAssignments[0] | Add-Member `
        -NotePropertyName condition `
        -NotePropertyValue $condition `
        -Force
    $galleryId =
        '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-gallery'
    $global:RISE_FAKE.Groups.Add((
        New-FakeObject -Name 'rg-gallery' -Id $galleryId
    ))
    $run = Invoke-BootstrapScript `
        -PlanName 'r3-redaction.json' `
        -GalleryResourceGroup @($galleryId)
    $text = (
        Get-Content -LiteralPath $run.PlanPath -Raw
    ) + $run.Output
    Assert-True -Condition (
        -not $text.Contains(
            '00000000-0000-0000-0000-000000000011') -and
        -not $text.Contains(
            '00000000-0000-0000-0000-000000000099') -and
        -not $text.Contains($condition)
    ) 'console and plan do not disclose marked GUID or condition'
    $plan = Read-Plan -Run $run
    Assert-True -Condition (
        @($plan.items | Where-Object {
            $names = @($_.PSObject.Properties.Name)
            @($names | Where-Object {
                $_ -notin @(
                    'type',
                    'identifier',
                    'action',
                    'reason',
                    'outcome'
                )
            }).Count -gt 0
        }).Count -eq 0
    ) 'public plan items contain only fixed public fields'
}

Get-TestCounts | ConvertTo-Json -Compress
}
finally {
    Remove-TestRuntime
}
