#Requires -Version 7.0
<#
.SYNOPSIS
Richt eenmalig de aanmelding in waarmee het maandelijkse onderhoud van het examenimage zonder goedkeuring draait.

.DESCRIPTION
Voor de eigenaar, met az en gh aangemeld. Het script mag opnieuw worden gedraaid; het maakt alleen wat ontbreekt en zet de rest op de beschreven stand:
- de vaste bouwgroep (buildResourceGroup uit image/config/rise-maintenance.json) en een aparte groep met de identiteit;
- een user-assigned managed identity met een federated credential voor de GitHub-environment van het onderhoud;
- de drie eigen rollen uit maintenance-roles.json: schrijven in de bouwgroep en in de gallery-groep, lezen op het abonnement;
- de GitHub-environment zonder goedkeuring, alleen voor de genoemde branch, met de drie geheimen en de repositoryvariabele RISE_MAINTENANCE_ENVIRONMENT.
De gallery-groepen (uit de bouwconfiguraties) moeten al bestaan met de RISE-tags.

.EXAMPLE
./image/setup/Install-ImageMaintenance.ps1 -SubscriptionId <id> -TenantId <id>
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [guid] $SubscriptionId,
    [Parameter(Mandatory)] [guid] $TenantId,
    [string] $Location = 'westeurope',
    [string] $IdentityResourceGroup = 'rg-rise-maintenance-we',
    [string] $IdentityName = 'id-rise-image-maint',
    [string] $Repository = 'tinodo/rise',
    [string] $Environment = 'azure-maintenance',
    [string] $Branch = 'main'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$imageRoot = Split-Path $PSScriptRoot -Parent
$repositoryRoot = Split-Path $imageRoot -Parent
$sub = "$SubscriptionId"
$subscriptionScope = "/subscriptions/$sub"

function Invoke-Native {
    param([string] $File, [string[]] $Arguments)
    $output = & $File @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$File $($Arguments[0..1] -join ' ') mislukte met afsluitcode $LASTEXITCODE." }
    return $output
}

function Get-AzJson {
    param([string[]] $Arguments)
    $text = (Invoke-Native -File 'az' -Arguments ($Arguments + @('--subscription', $sub, '--output', 'json'))) -join "`n"
    if ($text.Trim()) { return ($text | ConvertFrom-Json) }
    return $null
}

# Een nieuwe identiteit of rol is even niet overal bekend, en een verbinding kan wegvallen. Elke PUT heeft een vaste naam en mag dus nog eens.
function Invoke-ArmPut {
    param([string] $Path, [object] $Body)
    for ($attempt = 1; $attempt -le 10; $attempt++) {
        try {
            return Invoke-RestMethod -Method Put -Uri "https://management.azure.com$Path" -Headers @{ Authorization = "Bearer $script:Token" } `
                -Body ($Body | ConvertTo-Json -Depth 8) -ContentType 'application/json' -TimeoutSec 60
        }
        catch {
            $response = $_.Exception.PSObject.Properties['Response']
            $status = if ($response -and $response.Value) { [int] $response.Value.StatusCode } else { 0 }
            $detail = if ($_.ErrorDetails) { [string] $_.ErrorDetails.Message } else { '' }
            $temporary = $status -eq 0 -or $status -eq 429 -or $status -ge 500 -or $detail -match 'PrincipalNotFound|RoleDefinitionDoesNotExist|does not exist'
            if ($attempt -eq 10 -or -not $temporary) { throw }
            Start-Sleep -Seconds 15
        }
    }
}

# Vaste naam per scope, identiteit en rol, zodat een herhaalde run dezelfde rol en toewijzing bijwerkt.
function Get-StableGuid {
    param([string] $Text)
    $md5 = [Security.Cryptography.MD5]::Create()
    try { return ([guid]::new($md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text.ToLowerInvariant())))).ToString() }
    finally { $md5.Dispose() }
}

function Assert-RiseGroup {
    param([string] $Name, [string] $Purpose)
    if ((Invoke-Native -File 'az' -Arguments @('group', 'exists', '--name', $Name, '--subscription', $sub)) -ne 'true') { return $false }
    $tags = (Get-AzJson -Arguments @('group', 'show', '--name', $Name)).tags
    $owner = if ($tags -and $tags.PSObject.Properties['rise-owner']) { $tags.'rise-owner' } else { '' }
    $found = if ($tags -and $tags.PSObject.Properties['rise-purpose']) { $tags.'rise-purpose' } else { '' }
    if ($owner -ne 'rise' -or $found -ne $Purpose) { throw "De resource group $Name bestaat, maar heeft niet de tags rise-owner=rise en rise-purpose=$Purpose. Er is niets gewijzigd aan die groep." }
    return $true
}

$maintenance = Get-Content -LiteralPath (Join-Path $imageRoot 'config\rise-maintenance.json') -Raw | ConvertFrom-Json
$buildGroup = [string] $maintenance.buildResourceGroup
if ($buildGroup -notmatch '^rg-rise-imagebuild-[a-z0-9-]{1,40}$') { throw 'image/config/rise-maintenance.json noemt geen geldige buildResourceGroup.' }
$galleryGroups = @($maintenance.configs | ForEach-Object {
        (Get-Content -LiteralPath (Join-Path $repositoryRoot $_) -Raw | ConvertFrom-Json).galleries.resourceGroup
    } | Sort-Object -Unique)
$roles = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'maintenance-roles.json') -Raw | ConvertFrom-Json).roles

$account = Get-AzJson -Arguments @('account', 'show')
if ($account.tenantId -ne "$TenantId") { throw "Het abonnement hoort niet bij de opgegeven tenant. Er is niets gemaakt." }

foreach ($group in $galleryGroups) {
    if (-not (Assert-RiseGroup -Name $group -Purpose 'gallery')) { throw "De gallery-groep $group bestaat niet." }
}
foreach ($item in @(@{ Name = $buildGroup; Purpose = 'image-build' }, @{ Name = $IdentityResourceGroup; Purpose = 'maintenance' })) {
    if (-not (Assert-RiseGroup -Name $item.Name -Purpose $item.Purpose)) {
        [void] (Get-AzJson -Arguments @('group', 'create', '--name', $item.Name, '--location', $Location, '--tags', 'rise-owner=rise', 'workload=rise', "rise-purpose=$($item.Purpose)"))
        Write-Host "Resource group $($item.Name) gemaakt."
    }
}

$identity = Get-AzJson -Arguments @('identity', 'create', '--name', $IdentityName, '--resource-group', $IdentityResourceGroup, '--location', $Location, '--tags', 'rise-owner=rise', 'workload=rise')
Write-Host "Identiteit: $($identity.id)"

$prefix = (Invoke-Native -File 'gh' -Arguments @('api', "repos/$Repository/actions/oidc/customization/sub", '--jq', '.sub_claim_prefix')) -join ''
if ($prefix -notmatch '^repo:') { throw 'GitHub gaf geen sub_claim_prefix voor de repository.' }
[void] (Get-AzJson -Arguments @('identity', 'federated-credential', 'create', '--name', "fic-rise-$Environment", '--identity-name', $IdentityName,
        '--resource-group', $IdentityResourceGroup, '--issuer', 'https://token.actions.githubusercontent.com', '--subject', "${prefix}:environment:$Environment",
        '--audiences', 'api://AzureADTokenExchange'))

$script:Token = (Get-AzJson -Arguments @('account', 'get-access-token')).accessToken
foreach ($role in $roles) {
    $definitionId = Get-StableGuid -Text "rise-maintenance-role|$sub|$($role.name)"
    $definitionPath = "$subscriptionScope/providers/Microsoft.Authorization/roleDefinitions/$definitionId"
    [void] (Invoke-ArmPut -Path "${definitionPath}?api-version=2022-04-01" -Body @{
            properties = @{
                roleName         = $role.name
                description      = $role.description
                type             = 'CustomRole'
                assignableScopes = @($subscriptionScope)
                permissions      = @(@{ actions = @($role.actions); notActions = @(); dataActions = @(); notDataActions = @() })
            }
        })
    $scopes = switch ($role.scope) {
        'subscription' { @($subscriptionScope) }
        'buildResourceGroup' { @("$subscriptionScope/resourceGroups/$buildGroup") }
        'galleryResourceGroups' { @($galleryGroups | ForEach-Object { "$subscriptionScope/resourceGroups/$_" }) }
        default { throw "Onbekende scope $($role.scope) in maintenance-roles.json." }
    }
    foreach ($scope in $scopes) {
        $assignmentId = Get-StableGuid -Text "rise-maintenance-assignment|$scope|$($identity.principalId)|$definitionId"
        [void] (Invoke-ArmPut -Path "$scope/providers/Microsoft.Authorization/roleAssignments/${assignmentId}?api-version=2022-04-01" -Body @{
                properties = @{
                    roleDefinitionId = $definitionPath
                    principalId      = $identity.principalId
                    principalType    = 'ServicePrincipal'
                    description      = "RISE-OWNED: $($role.name)"
                }
            })
        $where = if ($scope -eq $subscriptionScope) { 'het abonnement' } else { $scope -replace '^.*/resourceGroups/', '' }
        Write-Host "Rol $($role.name) op $where."
    }
}

# Geen reviewers en geen wachttijd; alleen de genoemde branch mag de environment gebruiken.
$body = @{ wait_timer = 0; reviewers = @(); deployment_branch_policy = @{ protected_branches = $false; custom_branch_policies = $true } } | ConvertTo-Json -Depth 4
$body | & gh api --method PUT "repos/$Repository/environments/$Environment" --input - --silent
if ($LASTEXITCODE -ne 0) { throw 'De environment is niet gezet.' }
$policies = (Invoke-Native -File 'gh' -Arguments @('api', "repos/$Repository/environments/$Environment/deployment-branch-policies")) -join "`n" | ConvertFrom-Json
foreach ($policy in @($policies.branch_policies | Where-Object { $_.name -ne $Branch })) {
    [void] (Invoke-Native -File 'gh' -Arguments @('api', '--method', 'DELETE', "repos/$Repository/environments/$Environment/deployment-branch-policies/$($policy.id)"))
}
if (-not @($policies.branch_policies | Where-Object { $_.name -eq $Branch })) {
    [void] (Invoke-Native -File 'gh' -Arguments @('api', '--method', 'POST', "repos/$Repository/environments/$Environment/deployment-branch-policies", '-f', "name=$Branch"))
}
foreach ($secret in @(@{ Name = 'AZURE_CLIENT_ID'; Value = $identity.clientId }, @{ Name = 'AZURE_TENANT_ID'; Value = "$TenantId" }, @{ Name = 'AZURE_SUBSCRIPTION_ID'; Value = $sub })) {
    [void] (Invoke-Native -File 'gh' -Arguments @('secret', 'set', $secret.Name, '--env', $Environment, '--repo', $Repository, '--body', $secret.Value))
}
[void] (Invoke-Native -File 'gh' -Arguments @('variable', 'set', 'RISE_MAINTENANCE_ENVIRONMENT', '--repo', $Repository, '--body', $Environment))
Write-Host "GitHub: environment $Environment (alleen $Branch, zonder goedkeuring), drie geheimen en de variabele RISE_MAINTENANCE_ENVIRONMENT gezet."
