[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $SubscriptionId,

    [Parameter(Mandatory)]
    [string] $AllowedSubscriptionsFile,

    [switch] $Execute,

    [string] $ConfirmPlanHash,

    [switch] $IgnoreDeleteAfter,

    [string[]] $ExcludeResourceGroup = @(),

    [string] $OnlyResourceGroup,

    [string] $LegacyInventoryFile,

    [switch] $SkipEntra,

    [string] $DeviceIdFile,

    [switch] $IncludeGitHub,

    [string] $GitHubRepository,

    [string] $ConfirmGitHubRepository,

    [string] $GitHubEnvironment = 'azure-proof',

    [ValidateRange(0, 1440)]
    [int] $WaitMinutes = 45,

    [string] $PlanFile
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot '..\lib\RiseCommon.psm1') -Force

$script:Scope = "/subscriptions/$SubscriptionId"
$script:ArmUri = "https://management.azure.com$script:Scope"
$script:GitHubBinding = [pscustomobject]@{
    Success = $true
    Reason = ''
}
$script:Names = Get-RiseManagedObjectNames
$script:Maintenance = Get-RiseImageMaintenance -SubscriptionId $SubscriptionId
$script:RoleNames = @(
    $script:Names.ProofRole
    $script:Names.ImageBuilderRole
    $script:Names.ImageBuilderNetworkRole
    if ($script:Maintenance) { $script:Maintenance.Roles.Name }
)
$script:ActiveRunStates = @(
    'queued',
    'in_progress',
    'waiting',
    'pending',
    'requested'
)
$script:Permissions = @{
    Lock = 'Microsoft.Authorization/locks/delete'
    RoleAssignment = 'Microsoft.Authorization/roleAssignments/delete'
    RoleDefinition = 'Microsoft.Authorization/roleDefinitions/delete'
    PolicyAssignment = 'Microsoft.Authorization/policyAssignments/delete'
    PolicyDefinition = 'Microsoft.Authorization/policyDefinitions/delete'
    ResourceGroup = 'Microsoft.Resources/subscriptions/resourceGroups/delete'
    ImageTemplate = 'Microsoft.VirtualMachineImages/imageTemplates/delete'
    Budget = 'Microsoft.Consumption/budgets/delete'
}

function To-List {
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

function Prop {
    param(
        [AllowNull()]
        [object] $Value,

        [Parameter(Mandatory)]
        [string] $Name,

        [AllowNull()]
        [object] $Default = $null
    )

    return Get-RiseObjectValue `
        -InputObject $Value `
        -Name $Name `
        -Default $Default
}

function Az-Json {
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

function Az-Read {
    param(
        [Parameter(Mandatory)]
        [string[]] $Arguments,

        [switch] $List,

        [string] $IdProperty = 'id',

        [string] $ScopePrefix = '',

        [string[]] $RequiredProperties = @(),

        [switch] $RequireScopeDescendant,

        [switch] $NoScopeValidation
    )

    try {
        $result = Az-Json -Arguments $Arguments -AllowFailure
    }
    catch {
        return New-RiseReadState `
            -State Unknown `
            -Reason 'Het antwoord kan niet als JSON worden gelezen. Het script kan deze controle niet afronden.'
    }
    if (-not $result.Success) {
        if ($result.NotFound) {
            return New-RiseReadState -State Absent
        }
        return New-RiseReadState `
            -State Unknown `
            -Reason 'De Azure-aanroep leverde geen betrouwbaar antwoord op. Het script kan deze controle niet afronden.'
    }
    if ($List) {
        $listPrefix = if ($NoScopeValidation) {
            ''
        }
        elseif ($ScopePrefix) {
            $ScopePrefix
        }
        else {
            $script:Scope
        }
        $listValidation = Test-RiseJsonList `
            -JsonKind $result.JsonKind `
            -Data $result.Data `
            -IdProperty $IdProperty `
            -ScopePrefix $listPrefix `
            -RequiredProperties $RequiredProperties `
            -RequireScopeDescendant:$RequireScopeDescendant `
            -NoScopeValidation:$NoScopeValidation
        if (-not $listValidation.Success) {
            return New-RiseReadState `
                -State Unknown `
                -Reason $listValidation.Reason
        }
        return New-RiseReadState `
            -State Present `
            -Data @($listValidation.Items)
    }
    if ($result.JsonKind -ne 'object' -or $null -eq $result.Data) {
        return New-RiseReadState `
            -State Unknown `
            -Reason 'Het antwoord voor dit object is leeg of onleesbaar. Het script kan het object niet controleren.'
    }
    return New-RiseReadState `
        -State Present `
        -Data $result.Data
}

function Gh-Read {
    param(
        [Parameter(Mandatory)]
        [string[]] $Arguments
    )

    try {
        $result = Invoke-RiseGhJson `
            -Arguments $Arguments `
            -AllowFailure
    }
    catch {
        return New-RiseReadState `
            -State Unknown `
            -Reason 'Het GitHub-antwoord kan niet als JSON worden gelezen. Het script kan deze controle niet afronden.'
    }
    if (-not $result.Success) {
        if ($result.NotFound) {
            return New-RiseReadState -State Absent
        }
        return New-RiseReadState `
            -State Unknown `
            -Reason 'De GitHub-aanroep leverde geen betrouwbaar antwoord op. Het script kan deze controle niet afronden.'
    }
    if ($result.JsonKind -ne 'object') {
        return New-RiseReadState `
            -State Unknown `
            -Reason 'Het antwoord van GitHub voor dit object is leeg of onleesbaar. Het script kan het object niet controleren.'
    }
    return New-RiseReadState -State Present -Data $result.Data
}

function Get-GitHubCleanupTargets {
    <#
    De GitHub-objecten die -IncludeGitHub opruimt. Trust bevat de identiteit
    die eerst aantoonbaar weg moet zijn; leeg betekent de proofidentiteit.
    #>
    $environmentPath = 'repos/{0}/environments/{1}'
    [pscustomobject]@{
        Type = 'GitHubEnvironment'
        Identifier = $GitHubEnvironment
        Path = $environmentPath -f
            $GitHubRepository,
            [Uri]::EscapeDataString($GitHubEnvironment)
        Trust = @{}
    }
    $maintenance = $script:Maintenance
    if ($null -eq $maintenance -or
        $maintenance.Environment -ieq $GitHubEnvironment) {
        return
    }
    $trust = @{
        ResourceGroup = $maintenance.IdentityResourceGroup
        IdentityName = $maintenance.IdentityName
        CredentialName = "fic-rise-$($maintenance.Environment)"
    }
    [pscustomobject]@{
        Type = 'GitHubEnvironment'
        Identifier = $maintenance.Environment
        Path = $environmentPath -f
            $GitHubRepository,
            [Uri]::EscapeDataString($maintenance.Environment)
        Trust = $trust
    }
    [pscustomobject]@{
        Type = 'GitHubVariable'
        Identifier = $maintenance.Variable
        Path = 'repos/{0}/actions/variables/{1}' -f
            $GitHubRepository,
            $maintenance.Variable
        Trust = $trust
    }
}

function Tag-Value {
    param(
        [AllowNull()]
        [object] $Tags,

        [Parameter(Mandatory)]
        [string] $Name
    )

    if ($null -eq $Tags) {
        return [pscustomobject]@{ Present = $false; Value = $null }
    }
    if ($Tags -is [System.Collections.IDictionary]) {
        foreach ($key in $Tags.Keys) {
            if ([string] $key -ieq $Name) {
                return [pscustomobject]@{
                    Present = $true
                    Value = [string] $Tags[$key]
                }
            }
        }
    }
    else {
        foreach ($property in $Tags.PSObject.Properties) {
            if ($property.Name -ieq $Name) {
                return [pscustomobject]@{
                    Present = $true
                    Value = [string] $property.Value
                }
            }
        }
    }
    return [pscustomobject]@{ Present = $false; Value = $null }
}

function Tag-Rows {
    param(
        [AllowNull()]
        [object] $Tags
    )

    if ($null -eq $Tags) {
        return @()
    }
    if ($Tags -is [System.Collections.IDictionary]) {
        return @(
            $Tags.Keys |
                ForEach-Object {
                    [pscustomobject]@{
                        Key = [string] $_
                        Value = [string] $Tags[$_]
                    }
                } |
                Sort-Object Key, Value
        )
    }
    return @(
        $Tags.PSObject.Properties |
            ForEach-Object {
                [pscustomobject]@{
                    Key = [string] $_.Name
                    Value = [string] $_.Value
                }
            } |
            Sort-Object Key, Value
    )
}

function Group-Owned {
    param(
        [Parameter(Mandatory)]
        [object] $Group
    )

    $name = [string] (Prop -Value $Group -Name 'name' -Default '')
    if ($name -inotmatch '^rg-rise(?:proof)?-') {
        return $false
    }
    $tags = Prop -Value $Group -Name 'tags'
    $owner = Tag-Value -Tags $tags -Name 'rise-owner'
    $proof = Tag-Value -Tags $tags -Name 'rise-proof'
    if ($owner.Present) {
        return $owner.Value -ieq 'rise'
    }
    return $proof.Present
}

function Rise-Marker {
    param(
        [AllowNull()]
        [string] $Description
    )

    return -not [string]::IsNullOrWhiteSpace($Description) -and
        $Description.StartsWith(
            'RISE-OWNED',
            [StringComparison]::OrdinalIgnoreCase)
}

function Last-IdPart {
    param(
        [AllowNull()]
        [string] $Id
    )

    if ([string]::IsNullOrWhiteSpace($Id)) {
        return ''
    }
    $trimmed = $Id.TrimEnd('/')
    $index = $trimmed.LastIndexOf('/')
    if ($index -lt 0) {
        return $trimmed
    }
    return $trimmed.Substring($index + 1)
}

function Lock-OwnerScope {
    param(
        [AllowNull()]
        [string] $LockId
    )

    if ([string]::IsNullOrWhiteSpace($LockId)) {
        return ''
    }
    $marker = '/providers/Microsoft.Authorization/locks/'
    $index = $LockId.IndexOf(
        $marker,
        [StringComparison]::OrdinalIgnoreCase)
    if ($index -le 0) {
        return ''
    }
    return $LockId.Substring(0, $index).TrimEnd('/')
}

function Scope-InGroup {
    param(
        [AllowNull()]
        [string] $Scope,

        [Parameter(Mandatory)]
        [string] $GroupName
    )

    $groupScope = "$script:Scope/resourceGroups/$GroupName"
    return -not [string]::IsNullOrWhiteSpace($Scope) -and (
        $Scope.Equals(
            $groupScope,
            [StringComparison]::OrdinalIgnoreCase) -or
        $Scope.StartsWith(
            "$groupScope/",
            [StringComparison]::OrdinalIgnoreCase)
    )
}

function Delete-AfterUtc {
    param(
        [AllowNull()]
        [string] $Value
    )

    return Get-RiseDeleteAfterUtc -Value $Value
}

function Legacy-Inventory {
    if ([string]::IsNullOrWhiteSpace($LegacyInventoryFile)) {
        return @{}
    }
    $document = Get-Content -LiteralPath $LegacyInventoryFile -Raw |
        ConvertFrom-Json
    $inventory = @{}
    if ($document -is [System.Collections.IDictionary] -or
        $document -is [pscustomobject]) {
        foreach ($property in $document.PSObject.Properties) {
            if ($property.Name -inotmatch 'schemaVersion|description') {
                $inventory[$property.Name] = @(To-List -Value $property.Value)
            }
        }
        return $inventory
    }
    foreach ($entry in @(To-List -Value $document)) {
        $group = [string] (
            Prop `
                -Value $entry `
                -Name 'resourceGroup' `
                -Default (
                    Prop -Value $entry -Name 'groupName' -Default ''
                )
        )
        if ($group) {
            $inventory[$group] = @(
                Prop -Value $entry -Name 'resources' -Default @()
            )
        }
    }
    return $inventory
}

function Resource-Owned {
    param(
        [Parameter(Mandatory)]
        [object] $Resource,

        [Parameter(Mandatory)]
        [object] $Group,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $LegacyEntries
    )

    $tags = Prop -Value $Resource -Name 'tags'
    $owner = Tag-Value -Tags $tags -Name 'rise-owner'
    if ($owner.Present) {
        return $owner.Value -ieq 'rise'
    }
    if ((Tag-Value -Tags $tags -Name 'rise-proof').Present) {
        return $true
    }
    $workload = Tag-Value -Tags $tags -Name 'workload'
    if ($workload.Present -and $workload.Value -ieq 'rise') {
        return $true
    }
    if (@(Tag-Rows -Tags $tags).Count -gt 0) {
        return $false
    }
    $groupProof = Tag-Value `
        -Tags (Prop -Value $Group -Name 'tags') `
        -Name 'rise-proof'
    if (-not $groupProof.Present) {
        return $false
    }
    $name = [string] (Prop -Value $Resource -Name 'name' -Default '')
    $type = [string] (Prop -Value $Resource -Name 'type' -Default '')
    $managedBy = [string] (
        Prop -Value $Resource -Name 'managedBy' -Default '')
    if ($managedBy) {
        $groupId = [string] (
            Prop -Value $Group -Name 'id' -Default ''
        ).TrimEnd('/')
        if (-not $groupId -or -not $managedBy.StartsWith(
                "$groupId/",
                [StringComparison]::OrdinalIgnoreCase)) {
            return $false
        }
    }
    return @(
        $LegacyEntries | Where-Object {
            [string] (
                Prop -Value $_ -Name 'name' -Default ''
            ) -ieq $name -and
            [string] (
                Prop -Value $_ -Name 'type' -Default ''
            ) -ieq $type
        }
    ).Count -eq 1
}

function Lock-Rows {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Locks,

        [Parameter(Mandatory)]
        [string] $GroupName
    )

    return @(
        $Locks |
            ForEach-Object {
                $id = [string] (Prop -Value $_ -Name 'id' -Default '')
                [pscustomobject]@{
                    Id = $id
                    Name = [string] (
                        Prop -Value $_ -Name 'name' -Default ''
                    )
                    Scope = Lock-OwnerScope -LockId $id
                    Level = [string] (
                        Prop `
                            -Value $_ `
                            -Name 'level' `
                            -Default (
                                Prop -Value $_ -Name 'lockType' -Default ''
                            )
                    )
                    Notes = [string] (
                        Prop -Value $_ -Name 'notes' -Default ''
                    )
                    Raw = $_
                }
            } |
            Where-Object {
                Scope-InGroup `
                    -Scope $_.Scope `
                    -GroupName $GroupName
            } |
            Sort-Object Id
    )
}

function Lock-RiseRecognized {
    param(
        [Parameter(Mandatory)]
        [object] $Lock
    )

    $lockName = [string] $Lock.Name
    $notes = [string] $Lock.Notes
    return $lockName.StartsWith(
            'lock-rise-',
            [StringComparison]::OrdinalIgnoreCase) -and
        $notes.StartsWith(
            'RISE-OWNED',
            [StringComparison]::OrdinalIgnoreCase)
}

function Lock-Owned {
    param(
        [Parameter(Mandatory)]
        [object] $Lock,

        [Parameter(Mandatory)]
        [object] $Snapshot
    )

    if (-not (Lock-RiseRecognized -Lock $Lock)) {
        return $false
    }
    $groupId = [string] (
        Prop -Value $Snapshot.Group -Name 'id' -Default ''
    ).TrimEnd('/')
    if ([string] $Lock.Scope -ieq $groupId) {
        return $true
    }
    return @(
        $Snapshot.Resources | Where-Object {
            [string] $_.Id -ieq [string] $Lock.Scope
        }
    ).Count -eq 1
}

function State-View {
    param(
        [Parameter(Mandatory)]
        [object] $Group,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Resources,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Locks
    )

    return [ordered]@{
        Group = [ordered]@{
            Id = [string] (Prop -Value $Group -Name 'id' -Default '')
            Name = [string] (
                Prop -Value $Group -Name 'name' -Default ''
            )
            ManagedBy = [string] (
                Prop -Value $Group -Name 'managedBy' -Default ''
            )
            Tags = @(Tag-Rows -Tags (Prop -Value $Group -Name 'tags'))
        }
        Resources = @(
            $Resources |
                Sort-Object Id |
                ForEach-Object {
                    [ordered]@{
                        Id = $_.Id
                        Name = $_.Name
                        Type = $_.Type
                        ManagedBy = $_.ManagedBy
                        Tags = $_.Tags
                    }
                }
        )
        Locks = @(
            $Locks |
                Sort-Object Id |
                ForEach-Object {
                    [ordered]@{
                        Id = $_.Id
                        Name = $_.Name
                        Scope = $_.Scope
                        Level = $_.Level
                        Notes = $_.Notes
                    }
                }
        )
    }
}

function Snapshot {
    param(
        [Parameter(Mandatory)]
        [object] $Group,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $AllLocks,

        [Parameter(Mandatory)]
        [hashtable] $Legacy
    )

    $name = [string] (Prop -Value $Group -Name 'name' -Default '')
    $resources = Az-Read `
        -Arguments @(
            'resource', 'list',
            '--resource-group', $name,
            '--output', 'json'
        ) `
        -List `
        -ScopePrefix ([string] (
            Prop -Value $Group -Name 'id' -Default ''
        ).TrimEnd('/')) `
        -RequiredProperties @('type') `
        -RequireScopeDescendant
    $legacyEntries = @()
    if ($Legacy.ContainsKey($name)) {
        $legacyEntries = @(
            To-List -Value $Legacy[$name] |
                Where-Object { $null -ne $_ }
        )
    }
    $rows = @(
        if ($resources.State -eq 'Present') {
            $resources.Data |
                Where-Object { $null -ne $_ } |
                ForEach-Object {
                    $owned = Resource-Owned `
                        -Resource $_ `
                        -Group $Group `
                        -LegacyEntries @($legacyEntries | Where-Object {
                            $null -ne $_
                        })
                    [pscustomobject]@{
                        Id = [string] (
                            Prop -Value $_ -Name 'id' -Default ''
                        )
                        Name = [string] (
                            Prop -Value $_ -Name 'name' -Default ''
                        )
                        Type = [string] (
                            Prop -Value $_ -Name 'type' -Default ''
                        )
                        ManagedBy = [string] (
                            Prop -Value $_ -Name 'managedBy' -Default ''
                        )
                        Tags = @(Tag-Rows -Tags (Prop -Value $_ -Name 'tags'))
                        Owned = $owned
                        Raw = $_
                    }
                } |
                Sort-Object Id
        }
    )
    $locks = @(Lock-Rows -Locks $AllLocks -GroupName $name)
    $complete = $resources.State -eq 'Present'
    $lockComplete = @(
        $AllLocks | Where-Object {
            [string] (Prop -Value $_ -Name 'id' -Default '')
        }
    ).Count -eq $AllLocks.Count
    $mixed = -not $complete -or -not $lockComplete -or @(
        $rows | Where-Object { -not $_.Owned }
    ).Count -gt 0
    $view = State-View `
        -Group $Group `
        -Resources $rows `
        -Locks $locks
    $counts = @(
        $rows |
            Group-Object Type |
            Sort-Object Name |
            ForEach-Object { "$($_.Name)=$($_.Count)" }
    )
    return [pscustomobject]@{
        Name = $name
        Group = $Group
        Resources = $rows
        Locks = $locks
        Mixed = $mixed
        Complete = $complete -and $lockComplete
        Count = $rows.Count
        CountText = if ($counts.Count -gt 0) {
            $counts -join ', '
        }
        else {
            'geen resources'
        }
        FullFingerprint = Get-RiseObjectFingerprint -Value $view
        View = $view
    }
}

function Residual-Fingerprint {
    param(
        [Parameter(Mandatory)]
        [object] $Snapshot,

        [string[]] $RemoveResourceIds = @(),

        [string[]] $RemoveLockIds = @()
    )

    $view = State-View `
        -Group $Snapshot.Group `
        -Resources @(
            $Snapshot.Resources | Where-Object {
                $_.Id -notin $RemoveResourceIds
            }
        ) `
        -Locks @(
            $Snapshot.Locks | Where-Object {
                $_.Id -notin $RemoveLockIds
            }
        )
    return Get-RiseObjectFingerprint -Value $view
}

function View-ResidualFingerprint {
    param(
        [Parameter(Mandatory)]
        [object] $View,

        [string[]] $RemoveResourceIds = @(),

        [string[]] $RemoveLockIds = @()
    )

    $clean = [ordered]@{
        Group = $View.Group
        Resources = @(
            $View.Resources | Where-Object {
                [string] $_.Id -notin $RemoveResourceIds
            }
        )
        Locks = @(
            $View.Locks | Where-Object {
                [string] $_.Id -notin $RemoveLockIds
            }
        )
    }
    return Get-RiseObjectFingerprint -Value $clean
}

function Template-Read {
    param(
        [Parameter(Mandatory)]
        [object] $Resource
    )

    $id = [string] (Prop -Value $Resource -Name 'id' -Default '')
    $state = Az-Read -Arguments @(
        'resource', 'show',
        '--ids', $id,
        '--output', 'json'
    )
    if ($state.State -ne 'Present') {
        return [pscustomobject]@{
            State = $state.State
            Reason = $state.Reason
            Id = $id
            Name = Last-IdPart -Id $id
            StagingId = ''
            StagingName = ''
            Data = $null
        }
    }
    $properties = Prop -Value $state.Data -Name 'properties'
    $stagingId = [string] (
        Prop `
            -Value $properties `
            -Name 'exactStagingResourceGroup' `
            -Default ''
    )
    return [pscustomobject]@{
        State = 'Present'
        Reason = ''
        Id = $id
        Name = [string] (
            Prop `
                -Value $state.Data `
                -Name 'name' `
                -Default (Last-IdPart -Id $id)
        )
        StagingId = $stagingId
        StagingName = Last-IdPart -Id $stagingId
        Data = $state.Data
    }
}

function Permission-Gaps {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Permissions,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]] $Actions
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

function Add-Item {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]] $Items,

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
        [object[]] $Permissions
    )

    $actualAction = $Action
    $actualReason = $Reason
    $missing = @(Permission-Gaps `
        -Permissions $Permissions `
        -Actions $RequiredActions)
    if ($Action -eq 'delete' -and $missing.Count -gt 0) {
        $actualAction = 'block'
        $actualReason =
            "niet uitvoerbaar: deze rechten konden niet worden bevestigd: $($missing -join ', '). Deze stap wordt niet uitgevoerd. Controleer de rechten en maak een nieuw plan."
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
    $Items.Add((
        New-RisePlanItem `
            -Type $Type `
            -Identifier $Identifier `
            -Action $actualAction `
            -Reason $actualReason `
            -Payload $Payload `
            -Fingerprint $Fingerprint
    ))
}

function Permission-Inventory {
    $state = Get-RiseEffectivePermissions `
        -SubscriptionId $SubscriptionId `
        -AllowFailure
    return [pscustomobject]@{
        Complete = [bool] $state.Success
        Items = @($state.Items)
    }
}

function Graph-Token {
    param(
        [Parameter(Mandatory)]
        [string] $TenantId
    )

    $result = Az-Json -Arguments @(
        'account', 'get-access-token',
        '--resource', 'https://graph.microsoft.com',
        '--tenant', $TenantId,
        '--output', 'json'
    ) -AllowFailure
    if (-not $result.Success) {
        return $null
    }
    $token = [string] (Prop -Value $result.Data -Name 'accessToken')
    $tenant = [string] (Prop -Value $result.Data -Name 'tenant')
    if ($token -and $tenant.Equals(
            $TenantId,
            [StringComparison]::OrdinalIgnoreCase)) {
        return $token
    }
    return $null
}

function Active-Runs {
    if (-not $script:GitHubBinding.Success) {
        return [pscustomobject]@{
            Complete = $false
            Active = $false
            Reason = $script:GitHubBinding.Reason
        }
    }
    if ([string]::IsNullOrWhiteSpace($GitHubRepository)) {
        return [pscustomobject]@{
            Complete = $false
            Active = $false
            Reason = '-GitHubRepository ontbreekt'
        }
    }
    $count = 0
    foreach ($status in $script:ActiveRunStates) {
        try {
            $result = Invoke-RiseGhJson `
                -Arguments @(
                    'run', 'list',
                    '--repo', $GitHubRepository,
                    '--status', $status,
                    '--limit', '100',
                    '--json', 'databaseId,status'
                ) `
                -AllowFailure
        }
        catch {
            return [pscustomobject]@{
                Complete = $false
                Active = $false
                Reason = "Het antwoord voor GitHub-status '$status' kon niet betrouwbaar worden gelezen. Het script kan de runstatussen niet betrouwbaar controleren."
            }
        }
        if (-not $result.Success) {
            return [pscustomobject]@{
                Complete = $false
                Active = $false
                Reason = "Het antwoord voor GitHub-status '$status' is niet volledig leesbaar. Het script kan de runstatussen niet betrouwbaar controleren."
            }
        }
        $list = Test-RiseJsonList `
            -JsonKind $result.JsonKind `
            -Data $result.Data `
            -IdProperty 'databaseId'
        if (-not $list.Success) {
            return [pscustomobject]@{
                Complete = $false
                Active = $false
                Reason = "Het antwoord voor GitHub-status '$status' is geen geldige lijst. Het script kan de runstatussen niet betrouwbaar controleren. $($list.Reason)"
            }
        }
        $statusCount = @($list.Items).Count
        if ($statusCount -ge 100) {
            return [pscustomobject]@{
                Complete = $false
                Active = $true
                Reason = "status '$status' geeft 100 of meer resultaten"
            }
        }
        $count += $statusCount
    }
    return [pscustomobject]@{
        Complete = $true
        Active = $count -gt 0
        Reason = if ($count -gt 0) {
            'niet-afgeronde GitHub-runs aanwezig'
        }
        else {
            'Er zijn geen GitHub-runs die nog moeten worden afgerond. Deze controle blokkeert de uitvoering niet.'
        }
    }
}

function Device-Records {
    param(
        [Parameter(Mandatory)]
        [string] $DirectoryTenantId,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]] $VmNames
    )

    if ([string]::IsNullOrWhiteSpace($DeviceIdFile)) {
        return @()
    }
    $records = @(Get-Content -LiteralPath $DeviceIdFile -Raw |
        ConvertFrom-Json)
    $seen = [System.Collections.Generic.HashSet[guid]]::new()
    $result = [System.Collections.Generic.List[object]]::new()
    foreach ($record in $records) {
        $deviceText = [string] (
            Prop -Value $record -Name 'deviceId' -Default ''
        )
        $display = [string] (
            Prop -Value $record -Name 'displayName' -Default ''
        )
        $vm = [string] (Prop -Value $record -Name 'vmName' -Default '')
        $tenant = [string] (
            Prop -Value $record -Name 'directoryTenantId' -Default ''
        )
        $deviceId = [guid]::Empty
        if (-not [guid]::TryParse($deviceText, [ref] $deviceId) -or
            [string]::IsNullOrWhiteSpace($display) -or
            [string]::IsNullOrWhiteSpace($vm) -or
            [string]::IsNullOrWhiteSpace($tenant)) {
            throw '-DeviceIdFile vraagt deviceId (GUID), displayName, vmName en directoryTenantId.'
        }
        if (-not $tenant.Equals(
                $DirectoryTenantId,
                [StringComparison]::OrdinalIgnoreCase)) {
            throw '-DeviceIdFile bevat een andere directory-tenant.'
        }
        if ($vm -notin $VmNames) {
            throw '-DeviceIdFile verwijst naar een VM buiten de geselecteerde scope.'
        }
        if (-not $seen.Add($deviceId)) {
            throw '-DeviceIdFile bevat hetzelfde deviceId meer dan één keer.'
        }
        $result.Add([pscustomobject]@{
            DeviceId = $deviceId.ToString()
            DisplayName = $display
            VmName = $vm
            DirectoryTenantId = $tenant
            Identifier = (
                'apparaat#' + (Get-RiseFingerprint -Value $deviceId.ToString())
            )
        })
    }
    return @($result | Sort-Object DeviceId)
}

function Device-Uri {
    param(
        [Parameter(Mandatory)]
        [string] $DeviceId
    )

    $escaped = $DeviceId.Replace("'", "''")
    return (
        'https://graph.microsoft.com/v1.0/devices(deviceId=' +
        "'$escaped')"
    )
}

function Plan-Context {
    param(
        [Parameter(Mandatory)]
        [object] $Target
    )

    $legacyHash = if (
        [string]::IsNullOrWhiteSpace($LegacyInventoryFile)
    ) {
        ''
    }
    else {
        Get-RiseSha256 -Text (
            Get-Content -LiteralPath $LegacyInventoryFile -Raw
        )
    }
    $deviceHash = if ([string]::IsNullOrWhiteSpace($DeviceIdFile)) {
        ''
    }
    else {
        Get-RiseSha256 -Text (
            Get-Content -LiteralPath $DeviceIdFile -Raw
        )
    }
    return [ordered]@{
        operation = 'teardown'
        target = [ordered]@{
            subscriptionId = $Target.SubscriptionId
            displayName = $Target.DisplayName
            directoryTenantId = $Target.DirectoryTenantId
        }
        scope = [ordered]@{
            onlyResourceGroup = [string] $OnlyResourceGroup
            excludeResourceGroup = @(
                $ExcludeResourceGroup | Sort-Object -Unique
            )
            ignoreDeleteAfter = [bool] $IgnoreDeleteAfter
            legacyInventoryHash = $legacyHash
            skipEntra = [bool] $SkipEntra
            deviceIdFileHash = $deviceHash
            includeGitHub = [bool] $IncludeGitHub
            gitHubRepository = [string] $GitHubRepository
            gitHubEnvironment = [string] $GitHubEnvironment
            waitMinutes = $WaitMinutes
        }
    }
}

function Plan-ExactObject {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]] $Items,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Objects,

        [Parameter(Mandatory)]
        [string] $Type,

        [Parameter(Mandatory)]
        [string] $ExactName,

        [Parameter(Mandatory)]
        [string] $Permission,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Permissions,

        [string] $RequiredId = '',

        [switch] $RequireMarker
    )

    $property = if ($Type -eq 'RoleDefinition') {
        'roleName'
    }
    else {
        'name'
    }
    $matches = @(
        $Objects | Where-Object {
            [string] (
                Prop -Value $_ -Name $property -Default ''
            ) -ieq $ExactName
        }
    )
    if ($matches.Count -eq 0) {
        return
    }
    if ($matches.Count -ne 1) {
        Add-Item `
            -Items $Items `
            -Type $Type `
            -Identifier $ExactName `
            -Action 'block' `
            -Reason 'meerdere objecten met dezelfde exacte naam' `
            -Permissions $Permissions
        return
    }
    $object = $matches[0]
    $id = [string] (Prop -Value $object -Name 'id' -Default '')
    $properties = Prop -Value $object -Name 'properties'
    $description = [string] (
        Prop `
            -Value $object `
            -Name 'description' `
            -Default (
                Prop -Value $properties -Name 'description' -Default ''
            )
    )
    $owned = -not $RequireMarker -or
        (Rise-Marker -Description $description)
    if ($Type -eq 'RoleDefinition') {
        $assignableScopes = @(
            To-List -Value (
                Prop -Value $object -Name 'assignableScopes' -Default @()
            )
        )
        $owned = $owned -and
            $assignableScopes.Count -eq 1 -and
            [string] $assignableScopes[0] -ieq $script:Scope
    }
    elseif ($Type -eq 'Budget') {
        $notifications = Prop `
            -Value $object `
            -Name 'notifications' `
            -Default $null
        if ($null -eq $notifications) {
            $notifications = Prop `
                -Value $properties `
                -Name 'notifications' `
                -Default $null
        }
        $owned = $null -ne $notifications -and @(
            $notifications.PSObject.Properties |
                Where-Object {
                    $_.Name.StartsWith(
                        'rise-owned-',
                        [StringComparison]::OrdinalIgnoreCase)
                }
        ).Count -gt 0
    }
    $idMatches = $RequiredId -and
        $id.Equals($RequiredId, [StringComparison]::OrdinalIgnoreCase)
    if (-not $id.StartsWith(
            "$script:Scope/",
            [StringComparison]::OrdinalIgnoreCase) -or
        ($RequiredId -and -not $idMatches) -or
        -not $owned) {
        Add-Item `
            -Items $Items `
            -Type $Type `
            -Identifier $ExactName `
            -Action 'skip' `
            -Reason $(if ($Type -eq 'Budget') {
                'bewust overgeslagen: de naam, scope of het ID van het budget klopt niet, of het budget heeft geen meldingsnaam die met rise-owned- begint. Het script verwijdert dit budget niet.'
            }
            else {
                'bewust overgeslagen: scope, exact ID of RISE-OWNED-kenmerk klopt niet'
            }) `
            -Payload @{
                Id = $id
                Name = $ExactName
            } `
            -Fingerprint (Get-RiseObjectFingerprint -Value $object) `
            -Permissions $Permissions
        return
    }
    Add-Item `
        -Items $Items `
        -Type $Type `
        -Identifier $ExactName `
        -Action 'delete' `
        -Reason $(if ($Type -eq 'Budget') {
            'exact budget met rise-owned-notificatiesleutel'
        }
        else {
            'exact aangewezen object met RISE-OWNED-kenmerk'
        }) `
        -Payload @{
            Id = $id
            Name = $ExactName
            RoleId = if ($Type -eq 'RoleDefinition') {
                Last-IdPart -Id $id
            }
            else {
                ''
            }
        } `
        -Fingerprint (Get-RiseObjectFingerprint -Value $object) `
        -RequiredActions @($Permission) `
        -Permissions $Permissions
}

function Block-TemplateChain {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]] $Items,

        [Parameter(Mandatory)]
        [string] $GroupName,

        [Parameter(Mandatory)]
        [string] $Reason,

        [string] $TemplateId = ''
    )

    foreach ($item in @(
        $Items | Where-Object {
            $_.Payload -and
            (
                ($_.Type -eq 'ResourceGroup' -and
                    $_.Identifier -eq $GroupName) -or
                ($_.Type -eq 'Lock' -and
                    [string] $_.Payload.GroupName -eq $GroupName) -or
                ($_.Type -eq 'ImageTemplate' -and
                    [string] $_.Payload.GroupName -eq $GroupName -and
                    (-not $TemplateId -or
                        [string] $_.Payload.Id -eq $TemplateId))
            )
        }
    )) {
        if ($item.Action -eq 'delete') {
            $item.Action = 'block'
        }
        if ($item.Action -eq 'block') {
            $item.Reason = "geblokkeerd: $Reason"
        }
    }
}

function Block-GroupPlan {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]] $Items,

        [Parameter(Mandatory)]
        [string] $GroupName,

        [Parameter(Mandatory)]
        [string] $Reason
    )

    Block-TemplateChain `
        -Items $Items `
        -GroupName $GroupName `
        -Reason $Reason
    $groupItem = @($Items | Where-Object {
        $_.Type -eq 'ResourceGroup' -and
        $_.Identifier -eq $GroupName
    }) | Select-Object -Last 1
    if ($null -ne $groupItem) {
        $groupItem.Action = 'block'
        $groupItem.Reason = "geblokkeerd: $Reason"
    }
}

function Read-RoleAssignmentInventory {
    return Az-Read -Arguments @(
        'role', 'assignment', 'list',
        '--all',
        '--include-inherited',
        '--output', 'json'
    ) `
        -List `
        -RequiredProperties @(
            'scope',
            'principalId',
            'roleDefinitionId'
        ) `
        -NoScopeValidation
}

function Test-GroupRoleAssignments {
    param(
        [Parameter(Mandatory)]
        [string] $GroupName,

        [AllowNull()]
        [object] $Inventory = $null
    )

    $state = if ($null -eq $Inventory) {
        Read-RoleAssignmentInventory
    }
    else {
        $Inventory
    }
    if ($state.State -ne 'Present') {
        return New-RiseReadState `
            -State Unknown `
            -Reason 'de roltoewijzingen kunnen niet worden gecontroleerd; het script verwijdert de resource group niet'
    }
    $groupScope =
        "$script:Scope/resourceGroups/$GroupName"
    foreach ($assignment in @($state.Data)) {
        $scope = [string] (
            Prop -Value $assignment -Name 'scope' -Default ''
        )
        $inside = $scope.Equals(
            $groupScope,
            [StringComparison]::OrdinalIgnoreCase) -or
            $scope.StartsWith(
                "$groupScope/",
                [StringComparison]::OrdinalIgnoreCase)
        if (-not $inside) {
            continue
        }
        if (-not (Rise-Marker -Description (
                [string] (
                    Prop `
                        -Value $assignment `
                        -Name 'description' `
                        -Default ''
                )))) {
            return New-RiseReadState `
                -State Unknown `
                -Reason 'Een roltoewijzing in deze groep heeft geen beschrijving die met RISE-OWNED begint. Die toewijzing zou met de groep verdwijnen. Daarom verwijdert het script de groep niet.'
        }
    }
    return New-RiseReadState -State Present -Data $state.Data
}

function Plan-RoleAssignments {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]] $Items,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.HashSet[string]] $ActionableGroups,

        [Parameter(Mandatory)]
        [hashtable] $RoleItems,

        [Parameter(Mandatory)]
        [hashtable] $PrincipalNames,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Permissions,

        [switch] $SubscriptionObjects
    )

    $assignmentState = Read-RoleAssignmentInventory
    $unreviewedRoles =
        [System.Collections.Generic.HashSet[string]]::new(
            [StringComparer]::OrdinalIgnoreCase)
    $candidateGroups = @(
        $Items | Where-Object {
            $_.Type -eq 'ResourceGroup' -and
            $_.Action -eq 'delete'
        } | ForEach-Object { [string] $_.Identifier }
    )
    if ($assignmentState.State -ne 'Present') {
        foreach ($groupName in $candidateGroups) {
            Block-GroupPlan `
                -Items $Items `
                -GroupName $groupName `
                -Reason 'de roltoewijzingen kunnen niet worden gecontroleerd; het script verwijdert de resource group, haar locks en haar templates niet'
            [void] $ActionableGroups.Remove($groupName)
        }
        Add-Item `
            -Items $Items `
            -Type 'RoleAssignmentInventory' `
            -Identifier 'Microsoft.Authorization/roleAssignments' `
            -Action 'block' `
            -Reason 'niet te controleren: de roltoewijzingen konden niet volledig worden gelezen. De Azure-controle is onvolledig. Het script blokkeert eventuele resource groups die het plan wilde verwijderen, met hun locks en templates. Een eventueel geplande verwijdering van de GitHub-environment gaat niet door. Controleer de toegang en maak een nieuw plan.' `
            -Permissions $Permissions
        if ($SubscriptionObjects) {
            foreach ($roleItem in @($RoleItems.Values)) {
                $roleItem.Action = 'block'
                $roleItem.Reason =
                    'geblokkeerd: roltoewijzingen kunnen niet volledig worden gelezen'
            }
        }
        return
    }

    foreach ($assignment in @($assignmentState.Data)) {
        $id = [string] (
            Prop -Value $assignment -Name 'id' -Default ''
        )
        $assignmentName = [string] (
            Prop `
                -Value $assignment `
                -Name 'name' `
                -Default (Last-IdPart -Id $id)
        )
        $scope = [string] (
            Prop -Value $assignment -Name 'scope' -Default ''
        )
        $principal = [string] (
            Prop `
                -Value $assignment `
                -Name 'principalId' `
                -Default ''
        )
        $roleDefinitionId = [string] (
            Prop `
                -Value $assignment `
                -Name 'roleDefinitionId' `
                -Default ''
        )
        $roleName = [string] (
            Prop `
                -Value $assignment `
                -Name 'roleDefinitionName' `
                -Default ''
        )
        $roleId = Last-IdPart -Id $roleDefinitionId
        $isRiseRole = $RoleItems.ContainsKey($roleId)
        $isRisePrincipal = $PrincipalNames.ContainsKey($principal)
        $markerOwned = Rise-Marker -Description (
            [string] (
                Prop `
                    -Value $assignment `
                    -Name 'description' `
                    -Default ''
            )
        )
        $insideDeleteGroups = @(
            $candidateGroups | Where-Object {
                $scope.Equals(
                    "$script:Scope/resourceGroups/$_",
                    [StringComparison]::OrdinalIgnoreCase) -or
                $scope.StartsWith(
                    "$script:Scope/resourceGroups/$_/",
                    [StringComparison]::OrdinalIgnoreCase)
            }
        )
        if ($insideDeleteGroups.Count -gt 0) {
            if (-not $markerOwned) {
                foreach ($groupName in $insideDeleteGroups) {
                    Block-GroupPlan `
                        -Items $Items `
                        -GroupName $groupName `
                        -Reason 'een roltoewijzing in deze groep heeft geen beschrijving die met RISE-OWNED begint. Die toewijzing zou met de groep verdwijnen. Het script verwijdert daarom de groep niet.'
                    [void] $ActionableGroups.Remove($groupName)
                }
                Add-Item `
                    -Items $Items `
                    -Type 'RoleAssignment' `
                    -Identifier "binnen-groep#$(Get-RiseFingerprint -Value $id)" `
                    -Action 'block' `
                    -Reason 'Een roltoewijzing in deze groep heeft geen beschrijving die met RISE-OWNED begint. Die toewijzing zou met de groep verdwijnen. Daarom verwijdert het script de groep niet.' `
                    -Permissions $Permissions
                continue
            }
            Add-Item `
                -Items $Items `
                -Type 'RoleAssignment' `
                -Identifier "verdwijnt-met-groep#$(Get-RiseFingerprint -Value $id)" `
                -Action 'show' `
                -Reason 'Verdwijnt met een RISE-resource group die volgens het plan kan worden verwijderd.' `
                -Permissions $Permissions
            continue
        }
        if (-not $SubscriptionObjects -or
            (-not $isRiseRole -and -not $isRisePrincipal)) {
            continue
        }
        $expectedName = Get-RiseDeterministicGuid `
            -Value "$scope|$roleName|$principal"
        # De setup van het imageonderhoud benoemt haar toewijzingen met haar eigen regel.
        $maintenanceName = Get-RiseStableGuid `
            -Value "rise-maintenance-assignment|$scope|$principal|$roleId"
        $nameOwned = [string] $assignmentName -in @(
            [string] $expectedName
            [string] $maintenanceName
        )
        $idOwned = [string] $id -ilike "$script:Scope/*"
        $owned =
            $markerOwned -and
            $isRiseRole -and
            $nameOwned -and
            $idOwned
        if (-not $owned) {
            [void] $unreviewedRoles.Add($roleId)
        }
        Add-Item `
            -Items $Items `
            -Type 'RoleAssignment' `
            -Identifier "toewijzing#$(Get-RiseFingerprint -Value $id)" `
            -Action $(if ($owned) { 'delete' } else { 'skip' }) `
            -Reason $(if ($owned) {
                'RISE-OWNED, RISE-relatie en deterministische naam'
            }
            else {
                'bewust overgeslagen: onvoldoende bewijs of niet-deterministische naam'
            }) `
            -Payload @{
                Id = $id
                Name = $assignmentName
                RoleId = $roleId
                RoleName = $roleName
                Scope = $scope
                PrincipalId = $principal
            } `
            -Fingerprint (Get-RiseObjectFingerprint `
                -Value $assignment) `
            -RequiredActions @(
                $script:Permissions.RoleAssignment
            ) `
            -Permissions $Permissions
    }
    if ($SubscriptionObjects) {
        foreach ($entry in $RoleItems.GetEnumerator()) {
            if ($unreviewedRoles.Contains([string] $entry.Key)) {
                $entry.Value.Action = 'block'
                $entry.Value.Reason =
                    'geblokkeerd: onbeoordeelde toewijzingen rusten op deze rol'
            }
        }
    }
}

function Build-Plan {
    param(
        [Parameter(Mandatory)]
        [object] $Target
    )

    $items = [System.Collections.Generic.List[object]]::new()
    $permissionState = Permission-Inventory
    $permissions = @($permissionState.Items)
    if (-not $permissionState.Complete) {
        Add-Item `
            -Items $items `
            -Type 'PermissionCheck' `
            -Identifier 'Microsoft.Authorization/permissions' `
            -Action 'block' `
            -Reason 'niet te controleren: de effectieve rechten konden niet volledig worden gelezen. De uitvoering wordt geweigerd.' `
            -Permissions @()
    }
    $legacy = Legacy-Inventory

    $groupsState = Az-Read -Arguments @(
        'group', 'list',
        '--output', 'json'
    ) -List
    if ($groupsState.State -ne 'Present') {
        Add-Item `
            -Items $items `
            -Type 'Inventory' `
            -Identifier 'resource groups' `
            -Action 'block' `
            -Reason 'niet te controleren: resource-group inventaris onvolledig' `
            -Permissions $permissions
        return [pscustomobject]@{
            Items = @($items)
            Permissions = $permissions
            GraphReachable = $false
            GraphToken = $null
            Identities = @()
            VmNames = @()
        }
    }
    $groups = @(To-List -Value $groupsState.Data)
    $groupsByName = @{}
    foreach ($group in $groups) {
        $name = [string] (Prop -Value $group -Name 'name' -Default '')
        if (-not $groupsByName.ContainsKey($name)) {
            $groupsByName[$name] =
                [System.Collections.Generic.List[object]]::new()
        }
        $groupsByName[$name].Add($group)
    }
    $locksState = Az-Read -Arguments @(
        'lock', 'list',
        '--output', 'json'
    ) -List
    $allLocks = @()
    if ($locksState.State -eq 'Present') {
        $allLocks = @($locksState.Data | Where-Object {
            $null -ne $_
        })
    }
    $locksComplete = $locksState.State -eq 'Present'
    if (-not $locksComplete) {
        Add-Item `
            -Items $items `
            -Type 'Inventory' `
            -Identifier 'locks' `
            -Action 'block' `
            -Reason 'niet te controleren: lockinventaris onvolledig' `
            -Permissions $permissions
    }

    $selectedGroups = if (
        -not [string]::IsNullOrWhiteSpace($OnlyResourceGroup)
    ) {
        @(
            if ($groupsByName.ContainsKey($OnlyResourceGroup)) {
                $groupsByName[$OnlyResourceGroup]
            }
        )
    }
    else {
        @(
            $groups | Where-Object {
                [string] (
                    Prop -Value $_ -Name 'name' -Default ''
                ) -imatch '^rg-rise(?:proof)?-'
            }
        )
    }
    if (-not [string]::IsNullOrWhiteSpace($OnlyResourceGroup) -and
        $selectedGroups.Count -ne 1) {
        Add-Item `
            -Items $items `
            -Type 'Scope' `
            -Identifier $OnlyResourceGroup `
            -Action 'block' `
            -Reason 'geblokkeerd: de opgegeven resource group is niet precies één keer gevonden. Deze groep wordt niet verwijderd. Controleer -OnlyResourceGroup en het subscription.' `
            -Permissions $permissions
    }

    $excluded = [System.Collections.Generic.HashSet[string]]::new(
        [StringComparer]::OrdinalIgnoreCase)
    foreach ($name in $ExcludeResourceGroup) {
        [void] $excluded.Add($name)
    }
    $actionableGroups =
        [System.Collections.Generic.HashSet[string]]::new(
            [StringComparer]::OrdinalIgnoreCase)
    $sourceItems = @{}
    $relations = @{}
    $identities = [System.Collections.Generic.List[object]]::new()
    $principalNames = @{}
    $vmNames = [System.Collections.Generic.HashSet[string]]::new(
        [StringComparer]::OrdinalIgnoreCase)

    foreach ($group in @($selectedGroups | Sort-Object name)) {
        $name = [string] (Prop -Value $group -Name 'name' -Default '')
        if (-not (Group-Owned -Group $group)) {
            Add-Item `
                -Items $items `
                -Type 'ResourceGroup' `
                -Identifier $name `
                -Action 'skip' `
                -Reason 'bewust overgeslagen: de groepsnaam of het vereiste kenmerk komt niet overeen. Het script verwijdert deze groep niet.' `
                -Permissions $permissions
            continue
        }
        $snapshot = Snapshot `
            -Group $group `
            -AllLocks @($allLocks | Where-Object {
                $null -ne $_
            }) `
            -Legacy $legacy
        $templates = [System.Collections.Generic.List[object]]::new()
        $templateUnknown = $false
        foreach ($resource in @(
            $snapshot.Resources | Where-Object {
                $_.Type -ieq 'Microsoft.VirtualMachineImages/imageTemplates'
            }
        )) {
            $template = Template-Read -Resource $resource.Raw
            $templates.Add($template)
            if ($template.State -ne 'Present' -or
                [string]::IsNullOrWhiteSpace($template.StagingId) -or
                $template.StagingName -inotlike 'IT_rg-rise*') {
                $templateUnknown = $true
            }
        }
        $foreignLocks = @(
            $snapshot.Locks | Where-Object {
                -not (Lock-Owned -Lock $_ -Snapshot $snapshot)
            }
        )
        $skipReason = $null
        $managedBy = [string] (
            Prop -Value $group -Name 'managedBy' -Default ''
        )
        if ($managedBy) {
            $skipReason =
                'bewust overgeslagen: resource group heeft managedBy'
        }
        elseif (-not $snapshot.Complete) {
            $skipReason =
                'geblokkeerd: de resource- of lockinventaris is niet volledig te controleren. Het script verwijdert deze groep niet.'
        }
        elseif ($snapshot.Mixed) {
            $skipReason =
                'bewust overgeslagen: gemengde of niet aantoonbaar volledige inhoud'
        }
        elseif (-not $locksComplete) {
            $skipReason =
                'geblokkeerd: de lijst met locks is niet volledig te controleren. Het script verwijdert deze groep niet.'
        }
        elseif ($foreignLocks.Count -gt 0) {
            $skipReason =
                'geblokkeerd: een lock zonder aantoonbaar RISE-kenmerk of met een niet-geplande scope blokkeert de groep'
        }
        if ($excluded.Contains($name)) {
            $skipReason =
                'bewust overgeslagen: groep staat in -ExcludeResourceGroup'
        }
        if (-not $skipReason -and
            $name -ilike 'rg-riseproof-*' -and
            -not $IgnoreDeleteAfter) {
            $tag = Tag-Value `
                -Tags (Prop -Value $group -Name 'tags') `
                -Name 'delete-after'
            $deadline = if ($tag.Present) {
                Delete-AfterUtc -Value $tag.Value
            }
            else {
                $null
            }
            if ($null -eq $deadline) {
                $skipReason =
                    'bewust overgeslagen: delete-after ontbreekt of is onleesbaar'
            }
            elseif ($deadline -gt [DateTimeOffset]::UtcNow) {
                $skipReason =
                    'bewust overgeslagen: het tijdstip in de tag delete-after is nog niet bereikt. Het script verwijdert de groep nu niet.'
            }
        }
        if ($templateUnknown) {
            $skipReason =
                'geblokkeerd: de Image Builder-template of haar staging-resource group kan niet eenduidig worden vastgesteld. Het script verwijdert de groep niet zelf.'
        }
        $actionable = [string]::IsNullOrWhiteSpace($skipReason)
        $ownLocks = @(
            $snapshot.Locks | Where-Object {
                Lock-Owned -Lock $_ -Snapshot $snapshot
            }
        )
        foreach ($lock in $ownLocks) {
            Add-Item `
                -Items $items `
                -Type 'Lock' `
                -Identifier "$name/$($lock.Name)#$(Get-RiseFingerprint -Value $lock.Id)" `
                -Action $(if ($actionable) { 'delete' } else { 'skip' }) `
                -Reason $(if ($actionable) {
                    'RISE-lock op een exact gepland object; de lock wordt vóór de groep verwijderd'
                }
                else {
                    'bewust overgeslagen: de resource group kan niet veilig worden verwijderd; deze lock blijft staan'
                }) `
                -Payload @{
                    Id = $lock.Id
                    Name = $lock.Name
                    Scope = $lock.Scope
                    GroupName = $name
                } `
                -Fingerprint (Get-RiseObjectFingerprint -Value @{
                    Id = $lock.Id
                    Name = $lock.Name
                    Scope = $lock.Scope
                    Level = $lock.Level
                    Notes = $lock.Notes
                }) `
                -RequiredActions @($script:Permissions.Lock) `
                -Permissions $permissions
        }
        foreach ($lock in $foreignLocks) {
            Add-Item `
                -Items $items `
                -Type 'Lock' `
                -Identifier "$name/$($lock.Name)#$(Get-RiseFingerprint -Value $lock.Id)" `
                -Action 'skip' `
                -Reason 'bewust overgeslagen: de locknaam begint niet met lock-rise- of de overige RISE-kenmerken ontbreken. Het script verwijdert de lock en de groep niet.' `
                -Permissions $permissions
        }
        foreach ($template in @($templates)) {
            $fingerprint = Get-RiseObjectFingerprint -Value @{
                Id = $template.Id
                StagingId = $template.StagingId
                Data = $template.Data
                SourceGroup = $name
            }
            $identifier = (
                "$name/$($template.Name)#" +
                (Get-RiseFingerprint -Value $template.Id)
            )
            if ($template.State -ne 'Present' -or
                [string]::IsNullOrWhiteSpace($template.StagingId) -or
                $template.StagingName -inotlike 'IT_rg-rise*') {
                Add-Item `
                    -Items $items `
                    -Type 'ImageTemplate' `
                    -Identifier $identifier `
                    -Action 'block' `
                    -Reason 'geblokkeerd: template of exactStagingResourceGroup niet aantoonbaar' `
                    -Payload @{
                        Id = $template.Id
                        GroupName = $name
                    } `
                    -Fingerprint $fingerprint `
                    -Permissions $permissions
                continue
            }
            Add-Item `
                -Items $items `
                -Type 'ImageTemplate' `
                -Identifier $identifier `
                -Action $(if ($actionable) { 'delete' } else { 'skip' }) `
                -Reason $(if ($actionable) {
                    'template via Image Builder-service verwijderen en afwezigheid bevestigen'
                }
                else {
                    "bewust overgeslagen: $skipReason"
                }) `
                -Payload @{
                    Id = $template.Id
                    Name = $template.Name
                    GroupName = $name
                    StagingId = $template.StagingId
                    StagingName = $template.StagingName
                } `
                -Fingerprint $fingerprint `
                -RequiredActions @($script:Permissions.ImageTemplate) `
                -Permissions $permissions
            $stagingKey = [string] $template.StagingId
            if (-not $relations.ContainsKey($stagingKey)) {
                $relations[$stagingKey] =
                    [System.Collections.Generic.List[object]]::new()
            }
            $relations[$stagingKey].Add([pscustomobject]@{
                Id = $template.Id
                Name = $template.Name
                Group = $name
                StagingId = $stagingKey
                StagingName = $template.StagingName
                Actionable = $actionable
            })
        }
        $validTemplates = @(
            $templates | Where-Object {
                $_.State -eq 'Present' -and
                $_.StagingId
            }
        )
        $residual = Residual-Fingerprint `
            -Snapshot $snapshot `
            -RemoveResourceIds @(
                $validTemplates | ForEach-Object { $_.Id }
            ) `
            -RemoveLockIds @(
                $ownLocks | ForEach-Object { $_.Id }
            )
        $combined = Get-RiseObjectFingerprint -Value @{
            Full = $snapshot.FullFingerprint
            Residual = $residual
        }
        Add-Item `
            -Items $items `
            -Type 'ResourceGroup' `
            -Identifier $name `
            -Action $(if ($actionable) {
                'delete'
            }
            elseif ($skipReason -like 'geblokkeerd:*') {
                'block'
            }
            else {
                'skip'
            }) `
            -Reason $(if ($actionable) {
                'RISE-groep: naam, exact kenmerk en volledige inhoud nagekeken'
            }
            else {
                $skipReason
            }) `
            -Payload @{
                Name = $name
                FullFingerprint = $snapshot.FullFingerprint
                ResidualFingerprint = $residual
                SnapshotView = $snapshot.View
                RequiredActions = @($script:Permissions.ResourceGroup)
            } `
            -Fingerprint $combined `
            -RequiredActions @($script:Permissions.ResourceGroup) `
            -Permissions $permissions
        Add-Item `
            -Items $items `
            -Type 'ResourceGroupContents' `
            -Identifier $name `
            -Action 'show' `
            -Reason "$($snapshot.Count) resources: $($snapshot.CountText)" `
            -Fingerprint $combined `
            -Permissions $permissions
        $sourceItems[$name] = @($items | Where-Object {
            $_.Type -eq 'ResourceGroup' -and $_.Identifier -eq $name
        }) | Select-Object -Last 1

        if ($actionable) {
            [void] $actionableGroups.Add($name)
            $identityRead = Az-Read -Arguments @(
                'identity', 'list',
                '--resource-group', $name,
                '--output', 'json'
            ) -List
            if ($identityRead.State -eq 'Present') {
                foreach ($identity in @($identityRead.Data)) {
                    $principal = [string] (
                        Prop -Value $identity -Name 'principalId' -Default ''
                    )
                    $identityName = [string] (
                        Prop -Value $identity -Name 'name' -Default ''
                    )
                    if ($principal -and $identityName) {
                        $principalNames[$principal] = $identityName
                        $identities.Add([pscustomobject]@{
                            Name = $identityName
                            PrincipalId = $principal
                            Id = [string] (
                                Prop -Value $identity -Name 'id' -Default ''
                            )
                            Group = $name
                        })
                    }
                }
            }
            else {
                $sourceItems[$name].Action = 'block'
                $sourceItems[$name].Reason =
                    'geblokkeerd: de identiteitsinventaris van de groep is niet volledig. De groep wordt niet verwijderd.'
                [void] $actionableGroups.Remove($name)
                Add-Item `
                    -Items $items `
                    -Type 'IdentityInventory' `
                    -Identifier $name `
                    -Action 'block' `
                    -Reason 'niet te controleren: de inventaris van identiteiten in deze resource group is onvolledig.' `
                    -Permissions $permissions
            }
            foreach ($row in @($snapshot.Resources | Where-Object {
                $_.Type -ieq 'Microsoft.Compute/virtualMachines'
            })) {
                [void] $vmNames.Add($row.Name)
                $computerName = [string] (
                    Prop `
                        -Value (
                            Prop -Value $row.Raw -Name 'osProfile'
                        ) `
                        -Name 'computerName' `
                        -Default ''
                )
                if ($computerName) {
                    [void] $vmNames.Add($computerName)
                }
            }
        }
    }

    $groupsById = @{}
    foreach ($group in @($groups)) {
        $id = ([string] (
            Prop -Value $group -Name 'id' -Default ''
        )).TrimEnd('/')
        if ($id) {
            if (-not $groupsById.ContainsKey($id)) {
                $groupsById[$id] =
                    [System.Collections.Generic.List[object]]::new()
            }
            $groupsById[$id].Add($group)
        }
    }
    $seenStagingIds =
        [System.Collections.Generic.HashSet[string]]::new(
            [StringComparer]::OrdinalIgnoreCase)
    foreach ($staging in @(
        $groups | Where-Object {
            [string] (
                Prop -Value $_ -Name 'name' -Default ''
            ) -ilike 'IT_rg-rise*'
        } |
            Sort-Object name
    )) {
        $stagingName = [string] (
            Prop -Value $staging -Name 'name' -Default ''
        )
        $stagingId = [string] (
            Prop -Value $staging -Name 'id' -Default ''
        ).TrimEnd('/')
        [void] $seenStagingIds.Add($stagingId)
        $exactRelations = @(
            if ($relations.ContainsKey($stagingId)) {
                $relations[$stagingId]
            }
        )
        if (-not [string]::IsNullOrWhiteSpace($OnlyResourceGroup) -and
            @($exactRelations | Where-Object {
                $_.Group -ieq $OnlyResourceGroup
            }).Count -eq 0) {
            continue
        }
        if ($exactRelations.Count -eq 0) {
            Add-Item `
                -Items $items `
                -Type 'StagingCandidate' `
                -Identifier $stagingName `
                -Action 'show' `
                -Reason 'Alleen als kandidaat getoond: de koppeling met een te verwijderen RISE-template is niet bevestigd. Het script verwijdert deze staging-resource group nooit zelf.' `
                -Permissions $permissions
            continue
        }
        if ($exactRelations.Count -ne 1) {
            $groupsToBlock =
                [System.Collections.Generic.HashSet[string]]::new(
                    [StringComparer]::OrdinalIgnoreCase)
            foreach ($relation in $exactRelations) {
                [void] $groupsToBlock.Add([string] $relation.Group)
            }
            foreach ($sourceGroup in $groupsToBlock) {
                Block-TemplateChain `
                    -Items $items `
                    -GroupName $sourceGroup `
                    -Reason 'meerdere RISE-image templates verwijzen naar dezelfde staging-resource group'
                [void] $actionableGroups.Remove($sourceGroup)
            }
            Add-Item `
                -Items $items `
                -Type 'StagingCandidate' `
                -Identifier $stagingName `
                -Action 'block' `
                -Reason 'geblokkeerd: meerdere RISE-image templates verwijzen naar deze staging-resource group; geen template of brongroep wordt verwijderd' `
                -Permissions $permissions
            continue
        }

        $relation = $exactRelations[0]
        $blockReason = $null
        if ($excluded.Contains($stagingName)) {
            $blockReason =
                'de gekoppelde staging-resource group staat in -ExcludeResourceGroup'
        }
        elseif (-not $relation.Actionable -or
            -not $actionableGroups.Contains($relation.Group)) {
            $blockReason =
                'de oorspronkelijke resource group is overgeslagen of geblokkeerd'
        }
        else {
            $stagingLocks = Lock-Rows `
                -Locks @($allLocks | Where-Object {
                    $null -ne $_
                }) `
                -GroupName $stagingName
            $foreignLocks = @(
                $stagingLocks | Where-Object {
                    -not (Lock-RiseRecognized -Lock $_)
                }
            )
            if (-not $locksComplete) {
                $blockReason =
                    'de lockinventaris is niet volledig te controleren'
            }
            elseif ($foreignLocks.Count -gt 0) {
                $blockReason =
                    'de staging-resource group heeft een lock die niet als RISE-lock wordt herkend'
            }
        }
        if ($blockReason) {
            Block-TemplateChain `
                -Items $items `
                -GroupName $relation.Group `
                -Reason $blockReason
            [void] $actionableGroups.Remove($relation.Group)
            Add-Item `
                -Items $items `
                -Type 'StagingCandidate' `
                -Identifier $stagingName `
                -Action 'block' `
                -Reason "geblokkeerd: $blockReason. Het script verwijdert het template en de oorspronkelijke resource group niet. De staging-resource group verwijdert het script nooit zelf." `
                -Permissions $permissions
            continue
        }
        Add-Item `
            -Items $items `
            -Type 'StagingCandidate' `
            -Identifier $stagingName `
            -Action 'show' `
            -Reason "De staging-resource group is eenduidig gekoppeld aan template $($relation.Name). Het script verwijdert deze groep niet zelf. Image Builder kan een door de service gemaakte groep opruimen." `
            -Payload @{
                StagingId = $stagingId
                SourceGroup = $relation.Group
                TemplateId = $relation.Id
            } `
            -Fingerprint (Get-RiseObjectFingerprint -Value @{
                StagingId = $stagingId
                TemplateId = $relation.Id
                SourceGroup = $relation.Group
            }) `
            -Permissions $permissions
    }
    foreach ($stagingId in @($relations.Keys)) {
        if ($seenStagingIds.Contains([string] $stagingId)) {
            continue
        }
        $relationsForId = @($relations[$stagingId])
        if (-not [string]::IsNullOrWhiteSpace($OnlyResourceGroup) -and
            @($relationsForId | Where-Object {
                $_.Group -ieq $OnlyResourceGroup
            }).Count -eq 0) {
            continue
        }
        foreach ($relation in $relationsForId) {
            if ($excluded.Contains([string] $relation.StagingName)) {
                Block-TemplateChain `
                    -Items $items `
                    -GroupName $relation.Group `
                    -Reason 'de gekoppelde staging-resource group staat in -ExcludeResourceGroup'
                [void] $actionableGroups.Remove($relation.Group)
                Add-Item `
                    -Items $items `
                    -Type 'StagingCandidate' `
                    -Identifier $relation.StagingName `
                    -Action 'block' `
                    -Reason 'geblokkeerd: de gekoppelde staging-resource group staat in -ExcludeResourceGroup; geen template of brongroep wordt verwijderd' `
                    -Payload @{
                        StagingId = $relation.StagingId
                        SourceGroup = $relation.Group
                        TemplateId = $relation.Id
                    } `
                    -Permissions $permissions
                continue
            }
            Add-Item `
                -Items $items `
                -Type 'StagingCandidate' `
                -Identifier $relation.StagingName `
                -Action 'show' `
                -Reason 'De gekoppelde staging-resource group staat niet in de gelezen lijst met groepen. Het script heeft haar afwezigheid niet afzonderlijk bevestigd en verwijdert deze groep nooit zelf. Het gekoppelde template kan via Image Builder worden verwijderd.' `
                -Payload @{
                    StagingId = $relation.StagingId
                    SourceGroup = $relation.Group
                    TemplateId = $relation.Id
                } `
                -Fingerprint (Get-RiseObjectFingerprint -Value @{
                    StagingId = $relation.StagingId
                    TemplateId = $relation.Id
                    SourceGroup = $relation.Group
                }) `
                -Permissions $permissions
        }
    }

    $roleItems = @{}
    if ([string]::IsNullOrWhiteSpace($OnlyResourceGroup)) {
        foreach ($lock in @(
            $allLocks | Where-Object {
                (Lock-OwnerScope -LockId (
                    [string] (Prop -Value $_ -Name 'id' -Default '')
                )) -ieq $script:Scope
            }
        )) {
            Add-Item `
                -Items $items `
                -Type 'SubscriptionLock' `
                -Identifier [string] (
                    Prop -Value $lock -Name 'name' -Default 'subscription-lock'
                ) `
                -Action 'show' `
                -Reason 'subscription-lock wordt alleen gemeld, nooit verwijderd' `
                -Permissions $permissions
        }

        $policyAssignmentState = Az-Read -Arguments @(
            'policy', 'assignment', 'list',
            '--output', 'json'
        ) -List
        if ($policyAssignmentState.State -ne 'Present') {
            Add-Item `
                -Items $items `
                -Type 'PolicyAssignment' `
                -Identifier $script:Names.PolicyAssignment `
                -Action 'block' `
                -Reason 'niet te controleren: policy assignment-inventaris onvolledig' `
                -Permissions $permissions
        }
        else {
            Plan-ExactObject `
                -Items $items `
                -Objects @(
                    $policyAssignmentState.Data |
                        Where-Object { $null -ne $_ }
                ) `
                -Type 'PolicyAssignment' `
                -ExactName $script:Names.PolicyAssignment `
                -Permission $script:Permissions.PolicyAssignment `
                -Permissions $permissions `
                -RequiredId "$script:Scope/providers/Microsoft.Authorization/policyAssignments/$($script:Names.PolicyAssignment)" `
                -RequireMarker
        }

        $policyDefinitionState = Az-Read -Arguments @(
            'policy', 'definition', 'list',
            '--query', "[?policyType=='Custom']",
            '--output', 'json'
        ) -List
        if ($policyDefinitionState.State -ne 'Present') {
            Add-Item `
                -Items $items `
                -Type 'PolicyDefinition' `
                -Identifier $script:Names.PolicyDefinition `
                -Action 'block' `
                -Reason 'niet te controleren: policy definition-inventaris onvolledig' `
                -Permissions $permissions
        }
        else {
            Plan-ExactObject `
                -Items $items `
                -Objects @(
                    $policyDefinitionState.Data |
                        Where-Object { $null -ne $_ }
                ) `
                -Type 'PolicyDefinition' `
                -ExactName $script:Names.PolicyDefinition `
                -Permission $script:Permissions.PolicyDefinition `
                -Permissions $permissions `
                -RequiredId "$script:Scope/providers/Microsoft.Authorization/policyDefinitions/$($script:Names.PolicyDefinition)" `
                -RequireMarker
        }

        $roleState = Az-Read -Arguments @(
            'role', 'definition', 'list',
            '--custom-role-only', 'true',
            '--output', 'json'
        ) -List
        if ($roleState.State -ne 'Present') {
            foreach ($roleName in $script:RoleNames) {
                Add-Item `
                    -Items $items `
                    -Type 'RoleDefinition' `
                    -Identifier $roleName `
                    -Action 'block' `
                    -Reason 'niet te controleren: custom-role-inventaris onvolledig' `
                    -Permissions $permissions
            }
        }
        else {
            foreach ($roleName in $script:RoleNames) {
                $before = $items.Count
                Plan-ExactObject `
                    -Items $items `
                    -Objects @(
                        $roleState.Data |
                            Where-Object { $null -ne $_ }
                    ) `
                    -Type 'RoleDefinition' `
                    -ExactName $roleName `
                    -Permission $script:Permissions.RoleDefinition `
                    -Permissions $permissions `
                    -RequireMarker
                $roleItem = @($items | Select-Object -Skip $before) |
                    Where-Object {
                        $_.Type -eq 'RoleDefinition' -and
                        $_.Identifier -eq $roleName
                    } |
                    Select-Object -First 1
                if ($null -ne $roleItem -and
                    $roleItem.Action -eq 'delete' -and
                    $null -ne $roleItem.Payload -and
                    $roleItem.Payload.Id) {
                    $roleItems[(
                        Last-IdPart -Id $roleItem.Payload.Id
                    )] = $roleItem
                }
            }
        }

        Plan-RoleAssignments `
            -Items $items `
            -ActionableGroups $actionableGroups `
            -RoleItems $roleItems `
            -PrincipalNames $principalNames `
            -Permissions $permissions `
            -SubscriptionObjects

        $budgetState = Az-Read -Arguments @(
            'consumption', 'budget', 'list',
            '--output', 'json'
        ) -List
        if ($budgetState.State -eq 'Present') {
            Plan-ExactObject `
                -Items $items `
                -Objects @(
                    $budgetState.Data |
                        Where-Object { $null -ne $_ }
                ) `
                -Type 'Budget' `
                -ExactName $script:Names.Budget `
                -Permission $script:Permissions.Budget `
                -Permissions $permissions `
                -RequiredId "$script:Scope/providers/Microsoft.Consumption/budgets/$($script:Names.Budget)"
        }
        else {
            Add-Item `
                -Items $items `
                -Type 'Budget' `
                -Identifier $script:Names.Budget `
                -Action 'block' `
                -Reason 'niet te controleren: de lijst met budgetten is niet beschikbaar. Het script kan het budget niet controleren of verwijderen.' `
                -Permissions $permissions
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($OnlyResourceGroup)) {
        Plan-RoleAssignments `
            -Items $items `
            -ActionableGroups $actionableGroups `
            -RoleItems $roleItems `
            -PrincipalNames $principalNames `
            -Permissions $permissions
    }

    $graphToken = $null
    $graphReachable = $false
    if (-not [string]::IsNullOrWhiteSpace($OnlyResourceGroup)) {
        Add-Item `
            -Items $items `
            -Type 'Scope' `
            -Identifier $OnlyResourceGroup `
            -Action 'show' `
            -Reason 'OnlyResourceGroup bevat geen subscription- of Entra-scope' `
            -Permissions $permissions
    }
    elseif ($SkipEntra) {
        Add-Item `
            -Items $items `
            -Type 'EntraAccess' `
            -Identifier 'Entra' `
            -Action 'skip' `
            -Reason 'bewust overgeslagen: -SkipEntra is opgegeven. Het script controleert Entra niet en verwijdert geen Entra-apparaten via Graph.' `
            -Permissions $permissions
    }
    else {
        $graphToken = Graph-Token `
            -TenantId $Target.DirectoryTenantId
        $graphReachable = -not [string]::IsNullOrWhiteSpace($graphToken)
        if (-not $graphReachable) {
            Add-Item `
                -Items $items `
                -Type 'EntraAccess' `
                -Identifier 'Entra' `
                -Action 'block' `
                -Reason 'niet te controleren: er is geen Graph-token voor de tenant van het subscription. Het script controleert geen Entra-apparaten en verwijdert ze niet. Controleer de toegang tot die tenant.' `
                -Permissions $permissions
        }
        elseif (-not [string]::IsNullOrWhiteSpace($DeviceIdFile)) {
            $records = @(Device-Records `
                -DirectoryTenantId $Target.DirectoryTenantId `
                -VmNames @($vmNames))
            foreach ($record in $records) {
                $state = Read-RiseGraph `
                    -Uri (Device-Uri -DeviceId $record.DeviceId) `
                    -AccessToken $graphToken
                $payload = @{
                    DeviceId = $record.DeviceId
                    DisplayName = $record.DisplayName
                    VmName = $record.VmName
                    DirectoryTenantId = $record.DirectoryTenantId
                }
                if ($state.State -ne 'Present') {
                    Add-Item `
                        -Items $items `
                        -Type 'EntraDevice' `
                        -Identifier $record.Identifier `
                        -Action 'block' `
                        -Reason 'niet te controleren: het apparaat met het vastgelegde ID is niet teruggevonden of niet leesbaar. Het script verwijdert dit apparaat niet. Controleer de vastgelegde apparaatgegevens.' `
                        -Payload $payload `
                        -Fingerprint (Get-RiseObjectFingerprint `
                            -Value $record) `
                        -Permissions $permissions
                    continue
                }
                $actualId = [string] (
                    Prop -Value $state.Data -Name 'deviceId' -Default ''
                )
                $display = [string] (
                    Prop `
                        -Value $state.Data `
                        -Name 'displayName' `
                        -Default ''
                )
                $trust = [string] (
                    Prop -Value $state.Data -Name 'trustType' -Default ''
                )
                $objectId = [string] (
                    Prop -Value $state.Data -Name 'id' -Default ''
                )
                $valid = $actualId.Equals(
                    $record.DeviceId,
                    [StringComparison]::OrdinalIgnoreCase) -and
                    $display.Equals(
                        $record.DisplayName,
                        [StringComparison]::Ordinal) -and
                    $trust.Equals(
                        'AzureAd',
                        [StringComparison]::OrdinalIgnoreCase)
                $payload.ObjectId = $objectId
                Add-Item `
                    -Items $items `
                    -Type 'EntraDevice' `
                    -Identifier $record.Identifier `
                    -Action $(if ($valid) { 'delete' } else { 'skip' }) `
                    -Reason $(if ($valid) {
                        'deviceId, displayName en het verbindingstype AzureAd zijn gecontroleerd. Het apparaat staat in het plan voor verwijdering. Die verwijdering kan onomkeerbaar zijn.'
                    }
                    else {
                        'bewust overgeslagen: deviceId, displayName of trustType wijkt af'
                    }) `
                    -Payload $payload `
                    -Fingerprint (Get-RiseObjectFingerprint -Value @{
                        DeviceId = $actualId
                        DisplayName = $display
                        TrustType = $trust
                        ObjectId = $objectId
                        Warning = 'verwijdering kan onomkeerbaar zijn'
                    }) `
                    -Permissions $permissions
            }
        }
        if ($identities.Count -gt 0) {
            Add-Item `
                -Items $items `
                -Type 'ServicePrincipalCheck' `
                -Identifier 'managed-identities' `
                -Action 'show' `
                -Reason 'het principal-ID van elke geplande managed identity na verwijdering controleren' `
                -Permissions $permissions
        }
    }

    $runs = Active-Runs
    if (-not $runs.Complete -or $runs.Active) {
        Add-Item `
            -Items $items `
            -Type 'GitHubRuns' `
            -Identifier $(if ($GitHubRepository) {
                $GitHubRepository
            }
            else {
                'ontbrekende repository'
            }) `
            -Action 'block' `
            -Reason "uitvoering blokkeren: $($runs.Reason)" `
            -Permissions $permissions
    }
    else {
        Add-Item `
            -Items $items `
            -Type 'GitHubRuns' `
            -Identifier $GitHubRepository `
            -Action 'show' `
            -Reason 'vijf actieve runstatussen volledig en leeg nagekeken' `
            -Permissions $permissions
    }

    if ($IncludeGitHub) {
        foreach ($cleanup in @(Get-GitHubCleanupTargets)) {
            $kind = if ($cleanup.Type -eq 'GitHubVariable') {
                'repositoryvariabele'
            }
            else {
                'environment'
            }
            $state = if ($script:GitHubBinding.Success) {
                Gh-Read -Arguments @('api', $cleanup.Path)
            }
            else {
                New-RiseReadState `
                    -State Unknown `
                    -Reason $script:GitHubBinding.Reason
            }
            if ($state.State -eq 'Present') {
                Add-Item `
                    -Items $items `
                    -Type $cleanup.Type `
                    -Identifier $cleanup.Identifier `
                    -Action $(if ($script:GitHubBinding.Success) {
                        'delete'
                    }
                    else {
                        'block'
                    }) `
                    -Reason 'alleen verwijderen nadat identiteit én credential aantoonbaar afwezig zijn' `
                    -Payload @{
                        Path = $cleanup.Path
                        Trust = $cleanup.Trust
                    } `
                    -Fingerprint (Get-RiseObjectFingerprint `
                        -Value $state.Data) `
                    -Permissions $permissions
            }
            elseif ($state.State -eq 'Absent') {
                Add-Item `
                    -Items $items `
                    -Type $cleanup.Type `
                    -Identifier $cleanup.Identifier `
                    -Action 'show' `
                    -Reason "$kind bestaat aantoonbaar niet" `
                    -Permissions $permissions
            }
            else {
                Add-Item `
                    -Items $items `
                    -Type $cleanup.Type `
                    -Identifier $cleanup.Identifier `
                    -Action 'block' `
                    -Reason "niet te controleren: het antwoord over de GitHub-$kind is onvolledig. Het script verwijdert de $kind niet." `
                    -Permissions $permissions
            }
        }
    }

    return [pscustomobject]@{
        Items = @($items)
        Permissions = $permissions
        GraphToken = $graphToken
        GraphReachable = $graphReachable
        Identities = @($identities)
        VmNames = @($vmNames)
    }
}

function Set-Outcome {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]] $Outcomes,

        [Parameter(Mandatory)]
        [ValidateSet(
            'Removed',
            'Skipped',
            'Blocked',
            'NotControlled'
        )]
        [string] $State,

        [Parameter(Mandatory)]
        [string] $Target,

        [Parameter(Mandatory)]
        [string] $Reason
    )

    for ($index = 0; $index -lt $Outcomes.Count; $index++) {
        if ($Outcomes[$index].Target -eq $Target) {
            $Outcomes[$index] = [pscustomobject]@{
                State = $State
                Target = $Target
                Reason = $Reason
            }
            return
        }
    }
    $Outcomes.Add([pscustomobject]@{
        State = $State
        Target = $Target
        Reason = $Reason
    })
}

function Exact-FromList {
    param(
        [Parameter(Mandatory)]
        [string[]] $Arguments,

        [Parameter(Mandatory)]
        [string] $Id,

        [string[]] $RequiredProperties = @(),

        [switch] $NoScopeValidation
    )

    $state = Az-Read `
        -Arguments $Arguments `
        -List `
        -RequiredProperties $RequiredProperties `
        -NoScopeValidation:$NoScopeValidation
    if ($state.State -ne 'Present') {
        return $state
    }
    $matches = @(
        $state.Data | Where-Object {
            [string] (Prop -Value $_ -Name 'id' -Default '') -ieq $Id
        }
    )
    if ($matches.Count -eq 0) {
        return New-RiseReadState -State Absent
    }
    if ($matches.Count -ne 1) {
        return New-RiseReadState `
            -State Unknown `
            -Reason 'meerdere objecten passen op hetzelfde exacte ID'
    }
    return New-RiseReadState -State Present -Data $matches[0]
}

function Item-State {
    param(
        [Parameter(Mandatory)]
        [object] $Item
    )

    switch ($Item.Type) {
        'Lock' {
            return Exact-FromList `
                -Arguments @('lock', 'list', '--output', 'json') `
                -Id $Item.Payload.Id
        }
        'RoleAssignment' {
            return Exact-FromList `
                -Arguments @(
                    'role', 'assignment', 'list',
                    '--all',
                    '--include-inherited',
                    '--output', 'json'
                ) `
                -Id $Item.Payload.Id `
                -RequiredProperties @(
                    'scope',
                    'principalId',
                    'roleDefinitionId'
                ) `
                -NoScopeValidation
        }
        'ImageTemplate' {
            return Az-Read -Arguments @(
                'resource', 'show',
                '--ids', $Item.Payload.Id,
                '--output', 'json'
            )
        }
        'ResourceGroup' {
            return Az-Read -Arguments @(
                'group', 'show',
                '--name', $Item.Payload.Name,
                '--output', 'json'
            )
        }
        'PolicyAssignment' {
            return Exact-FromList `
                -Arguments @(
                    'policy', 'assignment', 'list',
                    '--output', 'json'
                ) `
                -Id $Item.Payload.Id
        }
        'PolicyDefinition' {
            return Exact-FromList `
                -Arguments @(
                    'policy', 'definition', 'list',
                    '--query', "[?policyType=='Custom']",
                    '--output', 'json'
                ) `
                -Id $Item.Payload.Id
        }
        'RoleDefinition' {
            return Exact-FromList `
                -Arguments @(
                    'role', 'definition', 'list',
                    '--custom-role-only', 'true',
                    '--output', 'json'
                ) `
                -Id $Item.Payload.Id
        }
        'Budget' {
            return Exact-FromList `
                -Arguments @(
                    'consumption', 'budget', 'list',
                    '--output', 'json'
                ) `
                -Id $Item.Payload.Id
        }
        default {
            return New-RiseReadState `
                -State Unknown `
                -Reason 'type heeft geen nacontrole'
        }
    }
}

function Item-Unchanged {
    param(
        [Parameter(Mandatory)]
        [object] $Item,

        [Parameter(Mandatory)]
        [object] $State
    )

    if ($State.State -ne 'Present') {
        return $false
    }
    if ($Item.Type -eq 'Lock') {
        $id = [string] (
            Prop -Value $State.Data -Name 'id' -Default ''
        )
        $name = [string] (
            Prop -Value $State.Data -Name 'name' -Default ''
        )
        $scope = Lock-OwnerScope -LockId $id
        $fingerprint = Get-RiseObjectFingerprint -Value @{
            Id = $id
            Name = $name
            Scope = $scope
            Level = [string] (
                Prop `
                    -Value $State.Data `
                    -Name 'level' `
                    -Default (
                        Prop `
                            -Value $State.Data `
                            -Name 'lockType' `
                            -Default ''
                    )
            )
            Notes = [string] (
                Prop -Value $State.Data -Name 'notes' -Default ''
            )
        }
        return $name -ilike 'lock-rise-*' -and
            (
                [string] (
                    Prop `
                        -Value $State.Data `
                        -Name 'notes' `
                        -Default ''
                )
            ).StartsWith(
                'RISE-OWNED',
                [StringComparison]::OrdinalIgnoreCase) -and
            $scope.Equals(
                [string] $Item.Payload.Scope,
                [StringComparison]::OrdinalIgnoreCase) -and
            $fingerprint.Equals(
                [string] $Item.Fingerprint,
                [StringComparison]::OrdinalIgnoreCase)
    }
    if ($Item.Type -eq 'ResourceGroup') {
        return $true
    }
    if ($Item.Type -eq 'ImageTemplate') {
        $properties = Prop -Value $State.Data -Name 'properties'
        $stagingId = [string] (
            Prop `
                -Value $properties `
                -Name 'exactStagingResourceGroup' `
                -Default ''
        )
        $fingerprint = Get-RiseObjectFingerprint -Value @{
            Id = $Item.Payload.Id
            StagingId = $stagingId
            Data = $State.Data
            SourceGroup = $Item.Payload.GroupName
        }
        return $fingerprint.Equals(
            [string] $Item.Fingerprint,
            [StringComparison]::OrdinalIgnoreCase)
    }
    return (Get-RiseObjectFingerprint -Value $State.Data).Equals(
        [string] $Item.Fingerprint,
        [StringComparison]::OrdinalIgnoreCase)
}

function Current-Permission {
    param(
        [Parameter(Mandatory)]
        [object] $Item
    )

    $actions = @(
        Prop -Value $Item.Payload -Name 'RequiredActions' -Default @()
    )
    if ($actions.Count -eq 0) {
        return $true
    }
    $state = Permission-Inventory
    return $state.Complete -and @(
        Permission-Gaps `
            -Permissions @($state.Items) `
            -Actions $actions
    ).Count -eq 0
}

function Current-GroupState {
    param(
        [Parameter(Mandatory)]
        [object] $Item,

        [Parameter(Mandatory)]
        [hashtable] $Legacy,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $AllLocks,

        [switch] $Residual,

        [string[]] $RemovedLockIds = @(),

        [string[]] $RemovedResourceIds = @()
    )

    $read = Item-State -Item $Item
    if ($read.State -ne 'Present') {
        return $read
    }
    $group = $read.Data
    $managedBy = [string] (
        Prop -Value $group -Name 'managedBy' -Default ''
    )
    if ($managedBy) {
        return New-RiseReadState `
            -State Unknown `
            -Reason 'Bij de laatste controle is managedBy ingevuld. Deze eigenschap verwijst naar de resource die de groep beheert. Het script verwijdert deze resource group niet.'
    }
    if (-not (Group-Owned -Group $group)) {
        return New-RiseReadState `
            -State Unknown `
            -Reason 'naam of eigenaarskenmerk is veranderd'
    }
    $assignmentCheck = Test-GroupRoleAssignments `
        -GroupName ([string] $Item.Payload.Name)
    if ($assignmentCheck.State -ne 'Present') {
        return $assignmentCheck
    }
    $snapshot = Snapshot `
        -Group $group `
        -AllLocks $AllLocks `
        -Legacy $Legacy
    if ($snapshot.Mixed) {
        return New-RiseReadState `
            -State Unknown `
            -Reason 'inhoud is gemengd of inventaris onvolledig'
    }
    if (@($snapshot.Locks | Where-Object {
        -not (Lock-Owned -Lock $_ -Snapshot $snapshot)
    }).Count -gt 0) {
        return New-RiseReadState `
            -State Unknown `
            -Reason 'lock zonder RISE-herkenning of met een niet-geplande scope aanwezig'
    }
    $expected = if ($RemovedLockIds.Count -gt 0 -or
        $RemovedResourceIds.Count -gt 0) {
        View-ResidualFingerprint `
            -View $Item.Payload.SnapshotView `
            -RemoveLockIds $RemovedLockIds `
            -RemoveResourceIds $RemovedResourceIds
    }
    elseif ($Residual) {
        [string] $Item.Payload.ResidualFingerprint
    }
    else {
        [string] $Item.Payload.FullFingerprint
    }
    if (-not $snapshot.FullFingerprint.Equals(
            $expected,
            [StringComparison]::OrdinalIgnoreCase)) {
        return New-RiseReadState `
            -State Unknown `
            -Reason 'De resterende inventaris of de hash komt niet overeen. Deze stap kan niet veilig worden uitgevoerd.'
    }
    return New-RiseReadState -State Present -Data $snapshot
}

function Delete-Args {
    param(
        [Parameter(Mandatory)]
        [object] $Item
    )

    switch ($Item.Type) {
        'Lock' {
            return @(
                'lock', 'delete',
                '--ids', $Item.Payload.Id
            )
        }
        'RoleAssignment' {
            return @(
                'role', 'assignment', 'delete',
                '--ids', $Item.Payload.Id
            )
        }
        'ImageTemplate' {
            return @(
                'resource', 'delete',
                '--ids', $Item.Payload.Id,
                '--output', 'none'
            )
        }
        'PolicyAssignment' {
            return @(
                'rest',
                '--method', 'delete',
                '--url',
                "https://management.azure.com$($Item.Payload.Id)?api-version=2022-06-01",
                '--output', 'none'
            )
        }
        'PolicyDefinition' {
            return @(
                'rest',
                '--method', 'delete',
                '--url',
                "https://management.azure.com$($Item.Payload.Id)?api-version=2021-06-01",
                '--output', 'none'
            )
        }
        'RoleDefinition' {
            return @(
                'rest',
                '--method', 'delete',
                '--url',
                "https://management.azure.com$($Item.Payload.Id)?api-version=2022-04-01",
                '--output', 'none'
            )
        }
        'Budget' {
            return @(
                'rest',
                '--method', 'delete',
                '--url',
                "https://management.azure.com$($Item.Payload.Id)?api-version=2024-08-01",
                '--output', 'none'
            )
        }
        default {
            throw 'Onbekend delete-type.'
        }
    }
}

function Verify-Absent {
    param(
        [Parameter(Mandatory)]
        [object] $Item,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]] $Outcomes,

        [string] $SuccessReason =
            'verwijderd en afzonderlijk nagekeken'
    )

    $target = "$($Item.Type) $($Item.Identifier)"
    $state = Item-State -Item $Item
    if ($state.State -eq 'Absent') {
        Set-Outcome `
            -Outcomes $Outcomes `
            -State Removed `
            -Target $target `
            -Reason $SuccessReason
    }
    elseif ($state.State -eq 'Present') {
        Set-Outcome `
            -Outcomes $Outcomes `
            -State Blocked `
            -Target $target `
            -Reason 'Het object is na de verwijderaanvraag nog aanwezig. Het script kan deze verwijdering niet als afgerond melden.'
    }
    else {
        Set-Outcome `
            -Outcomes $Outcomes `
            -State NotControlled `
            -Target $target `
            -Reason $state.Reason
    }
}

function Remove-Simple {
    param(
        [Parameter(Mandatory)]
        [object] $Item,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]] $Outcomes
    )

    $target = "$($Item.Type) $($Item.Identifier)"
    $state = Item-State -Item $Item
    if ($state.State -eq 'Absent') {
        Set-Outcome `
            -Outcomes $Outcomes `
            -State Removed `
            -Target $target `
            -Reason 'was al aantoonbaar afwezig'
        return
    }
    if ($state.State -ne 'Present') {
        Set-Outcome `
            -Outcomes $Outcomes `
            -State NotControlled `
            -Target $target `
            -Reason $state.Reason
        return
    }
    if (-not (Item-Unchanged -Item $Item -State $state)) {
        Set-Outcome `
            -Outcomes $Outcomes `
            -State Blocked `
            -Target $target `
            -Reason 'Een kenmerk, scope, ID of hash is veranderd. Het script verwijdert dit object niet.'
        return
    }
    if (-not (Current-Permission -Item $Item)) {
        Set-Outcome `
            -Outcomes $Outcomes `
            -State Blocked `
            -Target $target `
            -Reason 'Het vereiste recht kon vlak vóór de verwijdering niet worden bevestigd. Het script verwijdert dit object niet. Controleer de rechten.'
        return
    }
    $delete = Invoke-RiseAz `
        -Arguments (Delete-Args -Item $Item) `
        -SubscriptionId $SubscriptionId `
        -AllowFailure
    if (-not $delete.Success) {
        Set-Outcome `
            -Outcomes $Outcomes `
            -State Blocked `
            -Target $target `
            -Reason 'De verwijderaanvraag is niet geslaagd. Het script kan het object niet als verwijderd bevestigen.'
        return
    }
    Verify-Absent -Item $Item -Outcomes $Outcomes
}

function Wait-Group {
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [DateTimeOffset] $Deadline
    )

    do {
        $state = Az-Read -Arguments @(
            'group', 'show',
            '--name', $Name,
            '--output', 'json'
        )
        if ($state.State -in @('Absent', 'Unknown')) {
            return $state
        }
        if ([DateTimeOffset]::UtcNow -ge $Deadline) {
            return New-RiseReadState `
                -State Present `
                -Data $state.Data `
                -Reason 'wait-time is voorbij'
        }
        Start-Sleep -Seconds 10
    }
    while ($true)
}

function Remove-GroupItem {
    param(
        [Parameter(Mandatory)]
        [object] $Item,

        [Parameter(Mandatory)]
        [hashtable] $Legacy,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $AllLocks,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]] $Outcomes,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.HashSet[string]] $BlockedGroups
    )

    $name = [string] $Item.Payload.Name
    $target = "ResourceGroup $name"
    if ($BlockedGroups.Contains($name)) {
        return
    }
    $state = Current-GroupState `
        -Item $Item `
        -Legacy $Legacy `
        -AllLocks $AllLocks `
        -Residual
    if ($state.State -eq 'Absent') {
        Set-Outcome `
            -Outcomes $Outcomes `
            -State Removed `
            -Target $target `
            -Reason 'was al aantoonbaar afwezig'
        return
    }
    if ($state.State -ne 'Present') {
        Set-Outcome `
            -Outcomes $Outcomes `
            -State Blocked `
            -Target $target `
            -Reason $state.Reason
        [void] $BlockedGroups.Add($name)
        return
    }
    if (-not (Current-Permission -Item $Item)) {
        Set-Outcome `
            -Outcomes $Outcomes `
            -State Blocked `
            -Target $target `
            -Reason 'resourceGroups/delete ontbreekt vlak vóór delete'
        [void] $BlockedGroups.Add($name)
        return
    }
    $delete = Invoke-RiseAz `
        -Arguments @(
            'group', 'delete',
            '--name', $name,
            '--yes',
            '--no-wait',
            '--output', 'none'
        ) `
        -SubscriptionId $SubscriptionId `
        -AllowFailure
    if (-not $delete.Success) {
        Set-Outcome `
            -Outcomes $Outcomes `
            -State Blocked `
            -Target $target `
            -Reason 'De aanroep om de resource group te verwijderen is niet geslaagd. Het script kan de groep niet als verwijderd bevestigen.'
        [void] $BlockedGroups.Add($name)
        return
    }
    $wait = Wait-Group `
        -Name $name `
        -Deadline (
            [DateTimeOffset]::UtcNow.AddMinutes($WaitMinutes)
        )
    if ($wait.State -eq 'Absent') {
        Set-Outcome `
            -Outcomes $Outcomes `
            -State Removed `
            -Target $target `
            -Reason 'verwijderd en afwezigheid nagekeken'
    }
    elseif ($wait.State -eq 'Present') {
        Set-Outcome `
            -Outcomes $Outcomes `
            -State Blocked `
            -Target $target `
            -Reason $wait.Reason
        [void] $BlockedGroups.Add($name)
    }
    else {
        Set-Outcome `
            -Outcomes $Outcomes `
            -State NotControlled `
            -Target $target `
            -Reason $wait.Reason
        [void] $BlockedGroups.Add($name)
    }
}

function RoleAssignments-For {
    param(
        [Parameter(Mandatory)]
        [string] $RoleId
    )

    $state = Az-Read -Arguments @(
        'role', 'assignment', 'list',
        '--all',
        '--include-inherited',
        '--output', 'json'
    ) `
        -List `
        -RequiredProperties @(
            'scope',
            'principalId',
            'roleDefinitionId'
        ) `
        -NoScopeValidation
    if ($state.State -ne 'Present') {
        return $state
    }
    return New-RiseReadState -State Present -Data @(
        $state.Data | Where-Object {
            (Last-IdPart -Id (
                [string] (
                    Prop `
                        -Value $_ `
                        -Name 'roleDefinitionId' `
                        -Default ''
                )
            )) -ieq $RoleId
        }
    )
}

function Identity-TrustState {
    param(
        [AllowNull()]
        [object] $Plan = $null,

        [string] $ResourceGroup = 'rg-rise-identity-we',

        [string] $IdentityName = 'id-rise-proof',

        [string] $CredentialName = 'fic-rise-azure-proof'
    )

    $identity = Az-Read -Arguments @(
        'identity', 'show',
        '--resource-group', $ResourceGroup,
        '--name', $IdentityName,
        '--output', 'json'
    )
    if ($identity.State -eq 'Present' -and $null -ne $Plan) {
        $expected = @(
            $Plan.Identities | Where-Object {
                $_.Name -eq $IdentityName
            }
        ) | Select-Object -First 1
        if ($null -ne $expected -and
            [string] (
                Prop -Value $identity.Data -Name 'id' -Default ''
            ) -ine [string] $expected.Id) {
            $identity = New-RiseReadState `
                -State Unknown `
                -Reason 'De teruggelezen identiteit heeft niet het vastgelegde resource-ID'
        }
    }
    $credential = Az-Read -Arguments @(
        'identity', 'federated-credential', 'show',
        '--identity-name', $IdentityName,
        '--resource-group', $ResourceGroup,
        '--name', $CredentialName,
        '--output', 'json'
    )
    return [pscustomobject]@{
        Identity = $identity
        Credential = $credential
        FullyAbsent = $identity.State -eq 'Absent' -and
            $credential.State -eq 'Absent'
    }
}

function Test-AzureDeletesVerified {
    param(
        [Parameter(Mandatory)]
        [object] $Plan,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]] $Outcomes
    )

    foreach ($item in @(
        $Plan.Items | Where-Object {
            $_.Action -eq 'delete' -and
            $_.Type -notin @('EntraDevice', 'GitHubEnvironment', 'GitHubVariable')
        }
    )) {
        $target = "$($item.Type) $($item.Identifier)"
        $removed = @(
            $Outcomes | Where-Object {
                $_.Target -eq $target -and $_.State -eq 'Removed'
            }
        )
        if ($removed.Count -ne 1) {
            return $false
        }
    }
    return $true
}

function Test-VmAbsentFromPlanGroups {
    param(
        [Parameter(Mandatory)]
        [object] $Plan,

        [Parameter(Mandatory)]
        [string] $VmName
    )

    foreach ($groupItem in @(
        $Plan.Items | Where-Object {
            $_.Type -eq 'ResourceGroup' -and
                $null -ne $_.Payload -and
                -not [string]::IsNullOrWhiteSpace(
                    [string] (
                        Prop `
                            -Value $_.Payload `
                            -Name 'Name' `
                            -Default ''
                    )
                )
        }
    )) {
        $groupState = Item-State -Item $groupItem
        if ($groupState.State -eq 'Absent') {
            continue
        }
        if ($groupState.State -ne 'Present') {
            return $false
        }
        $scope = [string] (
            Prop -Value $groupState.Data -Name 'id' -Default ''
        )
        $resources = Az-Read `
            -Arguments @(
                'resource', 'list',
                '--resource-group', $groupItem.Payload.Name,
                '--output', 'json'
            ) `
            -List `
            -ScopePrefix $scope
        if ($resources.State -ne 'Present') {
            return $false
        }
        foreach ($resource in @($resources.Data)) {
            $name = [string] (
                Prop -Value $resource -Name 'name' -Default ''
            )
            $computer = [string] (
                Prop `
                    -Value (Prop -Value $resource -Name 'osProfile') `
                    -Name 'computerName' `
                    -Default ''
            )
            if ($name.Equals(
                    $VmName,
                    [StringComparison]::OrdinalIgnoreCase) -or
                $computer.Equals(
                    $VmName,
                    [StringComparison]::OrdinalIgnoreCase)) {
                return $false
            }
        }
    }
    return $true
}

function Remove-Devices {
    param(
        [Parameter(Mandatory)]
        [object] $Plan,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]] $Outcomes
    )

    if (-not $Plan.GraphReachable) {
        return
    }
    $azureVerified = Test-AzureDeletesVerified `
        -Plan $Plan `
        -Outcomes $Outcomes
    foreach ($item in @(
        $Plan.Items |
            Where-Object {
                $_.Type -eq 'EntraDevice' -and $_.Action -eq 'delete'
            } |
            Sort-Object Identifier
    )) {
        $target = "EntraDevice $($item.Identifier)"
        if (-not $azureVerified -or
            -not (
                Test-VmAbsentFromPlanGroups `
                    -Plan $Plan `
                    -VmName ([string] $item.Payload.VmName)
            )) {
            Set-Outcome `
                -Outcomes $Outcomes `
                -State Skipped `
                -Target $target `
                -Reason 'bewust overgeslagen: de bijbehorende VM is niet aantoonbaar verwijderd'
            continue
        }
        $state = Read-RiseGraph `
            -Uri (Device-Uri -DeviceId $item.Payload.DeviceId) `
            -AccessToken $Plan.GraphToken
        if ($state.State -eq 'Absent') {
            Set-Outcome `
                -Outcomes $Outcomes `
                -State NotControlled `
                -Target $target `
                -Reason 'apparaat is al afwezig; herstelstatus onbekend'
            continue
        }
        if ($state.State -eq 'Unknown') {
            Set-Outcome `
                -Outcomes $Outcomes `
                -State NotControlled `
                -Target $target `
                -Reason $state.Reason
            continue
        }
        $deviceId = [string] (
            Prop -Value $state.Data -Name 'deviceId' -Default ''
        )
        $display = [string] (
            Prop -Value $state.Data -Name 'displayName' -Default ''
        )
        $trust = [string] (
            Prop -Value $state.Data -Name 'trustType' -Default ''
        )
        $objectId = [string] (
            Prop -Value $state.Data -Name 'id' -Default ''
        )
        if (-not $deviceId.Equals(
                $item.Payload.DeviceId,
                [StringComparison]::OrdinalIgnoreCase) -or
            -not $display.Equals(
                $item.Payload.DisplayName,
                [StringComparison]::Ordinal) -or
            -not $trust.Equals(
                'AzureAd',
                [StringComparison]::OrdinalIgnoreCase)) {
            Set-Outcome `
                -Outcomes $Outcomes `
                -State Skipped `
                -Target $target `
                -Reason 'bewust overgeslagen: deviceId, displayName of het verbindingstype is vlak vóór de verwijderaanvraag veranderd'
            continue
        }
        $fingerprint = Get-RiseObjectFingerprint -Value @{
            DeviceId = $deviceId
            DisplayName = $display
            TrustType = $trust
            ObjectId = $objectId
            Warning = 'verwijdering kan onomkeerbaar zijn'
        }
        if (-not $fingerprint.Equals(
                [string] $item.Fingerprint,
                [StringComparison]::OrdinalIgnoreCase)) {
            Set-Outcome `
                -Outcomes $Outcomes `
                -State Blocked `
                -Target $target `
                -Reason 'De hash van het apparaat is veranderd. Het script verwijdert dit object niet.'
            continue
        }
        $success = $false
        try {
            Invoke-RiseGraph `
                -Method Delete `
                -Uri (Device-Uri -DeviceId $item.Payload.DeviceId) `
                -AccessToken $Plan.GraphToken |
                Out-Null
            $success = $true
        }
        catch {
            $success = $false
        }
        if (-not $success) {
            Set-Outcome `
                -Outcomes $Outcomes `
                -State NotControlled `
                -Target $target `
                -Reason 'niet te controleren: de verwijderaanvraag voor het Entra-apparaat is niet bevestigd. Controleer de toestand en herstelstatus voordat je opnieuw probeert.'
            continue
        }
        $deleted = if ($objectId) {
            Read-RiseGraph `
                -Uri (
                    'https://graph.microsoft.com/beta/directory/deletedItems/' +
                    [Uri]::EscapeDataString($objectId)
                ) `
                -AccessToken $Plan.GraphToken
        }
        else {
            New-RiseReadState `
                -State Unknown `
                -Reason 'object-ID ontbreekt'
        }
        if ($deleted.State -eq 'Present') {
            Set-Outcome `
                -Outcomes $Outcomes `
                -State NotControlled `
                -Target $target `
                -Reason 'soft-deleted bewezen via deletedItems; herstelbaar tot 30 dagen (preview)'
        }
        else {
            Set-Outcome `
                -Outcomes $Outcomes `
                -State NotControlled `
                -Target $target `
                -Reason 'niet te controleren: de verwijderaanvraag is uitgevoerd, maar de herstelstatus is onbekend. De verwijdering kan onomkeerbaar zijn. Het script heeft geen aparte opdracht gegeven om het apparaat definitief uit de prullenbak te verwijderen.'
        }
    }
}

function Verify-ManagedIdentityPrincipals {
    param(
        [Parameter(Mandatory)]
        [object] $Plan,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]] $Outcomes
    )

    if (-not $Plan.GraphReachable) {
        return
    }
    foreach ($identity in @($Plan.Identities)) {
        $state = Read-RiseGraph `
            -Uri (
                'https://graph.microsoft.com/v1.0/servicePrincipals/' +
                [Uri]::EscapeDataString($identity.PrincipalId)
            ) `
            -AccessToken $Plan.GraphToken
        if ($state.State -eq 'Present') {
            $returnedId = [string] (
                Prop -Value $state.Data -Name 'id' -Default ''
            )
            if ($returnedId.Equals(
                    [string] $identity.PrincipalId,
                    [StringComparison]::OrdinalIgnoreCase)) {
                Set-Outcome `
                    -Outcomes $Outcomes `
                    -State Blocked `
                    -Target "ServicePrincipal $($identity.Name)" `
                    -Reason 'De service principal met het vastgelegde ID is nog aanwezig. De Entra-controle is daardoor niet afgerond.'
            }
            else {
                Set-Outcome `
                    -Outcomes $Outcomes `
                    -State NotControlled `
                    -Target "ServicePrincipal $($identity.Name)" `
                    -Reason 'Microsoft Graph gaf voor de vastgelegde principal-ID een ander ID terug'
            }
        }
        elseif ($state.State -eq 'Unknown') {
            Set-Outcome `
                -Outcomes $Outcomes `
                -State NotControlled `
                -Target "ServicePrincipal $($identity.Name)" `
                -Reason $state.Reason
        }
    }
}

function Invoke-Plan {
    param(
        [Parameter(Mandatory)]
        [object] $Plan,

        [Parameter(Mandatory)]
        [hashtable] $Legacy
    )

    $outcomes = [System.Collections.Generic.List[object]]::new()
    $blockedGroups =
        [System.Collections.Generic.HashSet[string]]::new(
            [StringComparer]::OrdinalIgnoreCase)
    $removedLocksByGroup = @{}
    $removedResourcesByGroup = @{}
    foreach ($item in @($Plan.Items)) {
        $target = "$($item.Type) $($item.Identifier)"
        if ($item.Action -eq 'skip') {
            Set-Outcome `
                -Outcomes $outcomes `
                -State Skipped `
                -Target $target `
                -Reason $item.Reason
        }
        elseif ($item.Action -eq 'block') {
            Set-Outcome `
                -Outcomes $outcomes `
                -State $(if (
                    $item.Type -in @(
                        'EntraAccess',
                        'PermissionCheck',
                        'Inventory',
                        'IdentityInventory'
                    ) -or $item.Reason -like 'niet te controleren:*'
                ) {
                    'NotControlled'
                }
                else {
                    'Blocked'
                }) `
                -Target $target `
                -Reason $item.Reason
        }
    }

    foreach ($item in @(
        $Plan.Items |
            Where-Object {
                $_.Type -eq 'Lock' -and $_.Action -eq 'delete'
            } |
            Sort-Object Identifier
    )) {
        if ($blockedGroups.Contains([string] $item.Payload.GroupName)) {
            Set-Outcome `
                -Outcomes $outcomes `
                -State Blocked `
                -Target "Lock $($item.Identifier)" `
                -Reason 'De resource group is door een eerdere stap geblokkeerd. Het script verwijdert de template niet.'
            continue
        }
        $groupItem = @($Plan.Items | Where-Object {
            $_.Type -eq 'ResourceGroup' -and
            $_.Identifier -eq $item.Payload.GroupName
        }) | Select-Object -First 1
        $locksState = Az-Read `
            -Arguments @('lock', 'list', '--output', 'json') `
            -List
        if ($null -eq $groupItem -or
            $groupItem.Action -ne 'delete' -or
            $locksState.State -ne 'Present') {
            Set-Outcome `
                -Outcomes $outcomes `
                -State Blocked `
                -Target "Lock $($item.Identifier)" `
                -Reason 'De bijbehorende resource group of de lijst met locks voldoet niet aan de controles voor verwijdering. Het script verwijdert deze lock niet.'
            [void] $blockedGroups.Add([string] $item.Payload.GroupName)
            continue
        }
        $groupState = Current-GroupState `
            -Item $groupItem `
            -Legacy $Legacy `
            -AllLocks @($locksState.Data | Where-Object {
                $null -ne $_
            }) `
            -RemovedLockIds @(
                if ($removedLocksByGroup.ContainsKey(
                    [string] $item.Payload.GroupName)) {
                    $removedLocksByGroup[
                        [string] $item.Payload.GroupName
                    ]
                }
            )
        if ($groupState.State -ne 'Present') {
            Set-Outcome `
                -Outcomes $outcomes `
                -State Blocked `
                -Target "Lock $($item.Identifier)" `
                -Reason 'De resource group is vlak vóór de lockverwijdering gewijzigd of onvolledig. De lock blijft staan.'
            [void] $blockedGroups.Add([string] $item.Payload.GroupName)
            continue
        }
        Remove-Simple -Item $item -Outcomes $outcomes
        if (@($outcomes | Where-Object {
            $_.Target -eq "Lock $($item.Identifier)" -and
            $_.State -ne 'Removed'
        }).Count -gt 0) {
            [void] $blockedGroups.Add([string] $item.Payload.GroupName)
        }
        else {
            if (-not $removedLocksByGroup.ContainsKey(
                [string] $item.Payload.GroupName)) {
                $removedLocksByGroup[[string] $item.Payload.GroupName] =
                    [System.Collections.Generic.List[string]]::new()
            }
            $removedLocksByGroup[
                [string] $item.Payload.GroupName
            ].Add([string] $item.Payload.Id)
        }
    }

    foreach ($item in @(
        $Plan.Items |
            Where-Object {
                $_.Type -eq 'RoleAssignment' -and $_.Action -eq 'delete'
            } |
            Sort-Object Identifier
    )) {
        Remove-Simple -Item $item -Outcomes $outcomes
    }

    foreach ($item in @(
        $Plan.Items |
            Where-Object {
                $_.Type -eq 'ImageTemplate' -and $_.Action -eq 'delete'
            } |
            Sort-Object Identifier
    )) {
        $groupName = [string] $item.Payload.GroupName
        if ($blockedGroups.Contains($groupName)) {
            Set-Outcome `
                -Outcomes $outcomes `
                -State Blocked `
                -Target "ImageTemplate $($item.Identifier)" `
                -Reason 'De bijbehorende resource group is door een eerdere stap geblokkeerd. Het script verwijdert deze Image Builder-template niet.'
            continue
        }
        $groupItem = @($Plan.Items | Where-Object {
            $_.Type -eq 'ResourceGroup' -and
            $_.Identifier -eq $groupName
        }) | Select-Object -First 1
        $templateGroupLocks = Az-Read `
            -Arguments @('lock', 'list', '--output', 'json') `
            -List
        if ($null -ne $groupItem -and
            $templateGroupLocks.State -eq 'Present') {
            $groupState = Current-GroupState `
                -Item $groupItem `
                -Legacy $Legacy `
                -AllLocks @($templateGroupLocks.Data) `
                -RemovedLockIds @(
                    if ($removedLocksByGroup.ContainsKey($groupName)) {
                        $removedLocksByGroup[$groupName]
                    }
                ) `
                -RemovedResourceIds @(
                    if ($removedResourcesByGroup.ContainsKey($groupName)) {
                        $removedResourcesByGroup[$groupName]
                    }
                )
            if ($groupState.State -ne 'Present') {
                Set-Outcome `
                    -Outcomes $outcomes `
                    -State Blocked `
                    -Target "ImageTemplate $($item.Identifier)" `
                    -Reason 'De resource group is vlak vóór de templateverwijdering gewijzigd of onvolledig. De template blijft staan.'
                [void] $blockedGroups.Add($groupName)
                continue
            }
        }
        else {
            Set-Outcome `
                -Outcomes $outcomes `
                -State NotControlled `
                -Target "ImageTemplate $($item.Identifier)" `
                -Reason 'niet te controleren: de lockinventaris kon vlak vóór de templateverwijdering niet betrouwbaar worden gelezen. De template blijft staan.'
            [void] $blockedGroups.Add($groupName)
            continue
        }
        Remove-Simple -Item $item -Outcomes $outcomes
        if (@($outcomes | Where-Object {
            $_.Target -eq "ImageTemplate $($item.Identifier)" -and
            $_.State -ne 'Removed'
        }).Count -gt 0) {
            [void] $blockedGroups.Add($groupName)
        }
        else {
            if (-not $removedResourcesByGroup.ContainsKey($groupName)) {
                $removedResourcesByGroup[$groupName] =
                    [System.Collections.Generic.List[string]]::new()
            }
            $removedResourcesByGroup[$groupName].Add(
                [string] $item.Payload.Id)
            $stagingTarget =
                "StagingGroup $($item.Payload.StagingName)"
            $serviceWait = Wait-Group `
                -Name $item.Payload.StagingName `
                -Deadline (
                    [DateTimeOffset]::UtcNow.AddMinutes($WaitMinutes)
                )
            if ($serviceWait.State -eq 'Absent') {
                Set-Outcome `
                    -Outcomes $outcomes `
                    -State Removed `
                    -Target $stagingTarget `
                    -Reason 'De staging-resource group is bij controle niet meer aanwezig.'
            }
            elseif ($serviceWait.State -eq 'Present') {
                Set-Outcome `
                    -Outcomes $outcomes `
                    -State NotControlled `
                    -Target $stagingTarget `
                    -Reason 'de staging-resource group bestaat na de templateverwijdering nog; het script verwijdert haar nooit zelf en de service heeft haar niet aantoonbaar opgeruimd'
                [void] $blockedGroups.Add($groupName)
            }
            else {
                Set-Outcome `
                    -Outcomes $outcomes `
                    -State NotControlled `
                    -Target $stagingTarget `
                    -Reason $serviceWait.Reason
                [void] $blockedGroups.Add($groupName)
            }
        }
    }

    $locksState = Az-Read `
        -Arguments @('lock', 'list', '--output', 'json') `
        -List
    foreach ($item in @(
        $Plan.Items |
            Where-Object {
                $_.Type -eq 'ResourceGroup' -and
                $_.Action -eq 'delete'
            } |
            Sort-Object Identifier
    )) {
        if ($locksState.State -ne 'Present') {
            Set-Outcome `
                -Outcomes $outcomes `
                -State NotControlled `
                -Target "ResourceGroup $($item.Identifier)" `
                -Reason 'Na eerdere verwijderingen kan het script de lijst met locks niet lezen. Het verwijdert deze resource group niet.'
            continue
        }
        Remove-GroupItem `
            -Item $item `
            -Legacy $Legacy `
            -AllLocks @($locksState.Data | Where-Object {
                $null -ne $_
            }) `
            -Outcomes $outcomes `
            -BlockedGroups $blockedGroups
    }

    foreach ($item in @(
        $Plan.Items |
            Where-Object {
                $_.Action -eq 'delete' -and
                $_.Type -in @(
                    'PolicyAssignment',
                    'PolicyDefinition',
                    'RoleDefinition',
                    'Budget'
                )
            } |
            Sort-Object @{
                Expression = {
                    switch ($_.Type) {
                        'PolicyAssignment' { 0 }
                        'PolicyDefinition' { 1 }
                        'RoleDefinition' { 2 }
                        'Budget' { 3 }
                    }
                }
            }, Identifier
    )) {
        $target = "$($item.Type) $($item.Identifier)"
        if ($item.Type -eq 'RoleDefinition') {
            $assignmentState = RoleAssignments-For `
                -RoleId $item.Payload.RoleId
            if ($assignmentState.State -ne 'Present') {
                Set-Outcome `
                    -Outcomes $outcomes `
                    -State NotControlled `
                    -Target $target `
                    -Reason $assignmentState.Reason
                continue
            }
            if (@($assignmentState.Data).Count -gt 0) {
                Set-Outcome `
                    -Outcomes $outcomes `
                    -State Blocked `
                    -Target $target `
                    -Reason 'Er zijn nog roltoewijzingen voor deze rol. De rol wordt niet verwijderd.'
                continue
            }
        }
        Remove-Simple -Item $item -Outcomes $outcomes
    }

    Remove-Devices -Plan $Plan -Outcomes $outcomes
    Verify-ManagedIdentityPrincipals `
        -Plan $Plan `
        -Outcomes $outcomes

    $gitHubItems = @(
        $Plan.Items | Where-Object {
            $_.Type -in @('GitHubEnvironment', 'GitHubVariable') -and
            $_.Action -eq 'delete'
        }
    )
    if ($gitHubItems.Count -gt 0) {
        $runState = Active-Runs
        $environmentAzureTypes = @(
            'ResourceGroup',
            'Lock',
            'ImageTemplate',
            'StagingGroup',
            'RoleAssignment',
            'RoleAssignmentInventory',
            'RoleDefinition',
            'PolicyAssignment',
            'PolicyDefinition',
            'Budget',
            'Inventory',
            'PermissionCheck',
            'IdentityInventory',
            'Scope'
        )
        $azureIncomplete = @($outcomes | Where-Object {
            $outcomeType = ([string] $_.Target).Split(' ')[0]
            $environmentAzureTypes -contains $outcomeType -and
                $_.State -in @('Skipped', 'Blocked', 'NotControlled')
        }).Count -gt 0
    }
    foreach ($gitHubItem in $gitHubItems) {
        $kind = if ($gitHubItem.Type -eq 'GitHubVariable') {
            'repositoryvariabele'
        }
        else {
            'environment'
        }
        $trustArguments = $gitHubItem.Payload.Trust
        $trust = Identity-TrustState -Plan $Plan @trustArguments
        $current = Gh-Read -Arguments @(
            'api',
            $gitHubItem.Payload.Path
        )
        $target = "$($gitHubItem.Type) $($gitHubItem.Identifier)"
        if (-not $runState.Complete -or $runState.Active) {
            Set-Outcome `
                -Outcomes $outcomes `
                -State Blocked `
                -Target $target `
                -Reason "$kind blijft staan: $($runState.Reason)"
        }
        elseif ($azureIncomplete) {
            Set-Outcome `
                -Outcomes $outcomes `
                -State Blocked `
                -Target $target `
                -Reason "$kind blijft staan: Azure-reset is geblokkeerd of onvolledig"
        }
        elseif (-not $trust.FullyAbsent) {
            Set-Outcome `
                -Outcomes $outcomes `
                -State $(if (
                    $trust.Identity.State -eq 'Unknown' -or
                    $trust.Credential.State -eq 'Unknown'
                ) {
                    'NotControlled'
                }
                else {
                    'Blocked'
                }) `
                -Target $target `
                -Reason "$kind blijft staan: identiteit of federated credential is aanwezig of onbekend"
        }
        elseif ($current.State -ne 'Present' -or
            -not (
                Get-RiseObjectFingerprint `
                    -Value $current.Data
            ).Equals(
                [string] $gitHubItem.Fingerprint,
                [StringComparison]::OrdinalIgnoreCase)) {
            Set-Outcome `
                -Outcomes $outcomes `
                -State $(if ($current.State -eq 'Unknown') {
                    'NotControlled'
                }
                else {
                    'Blocked'
                }) `
                -Target $target `
                -Reason "De $kind ontbreekt onverwacht of de hash komt niet overeen. Het script verwijdert de $kind niet."
        }
        else {
            $delete = Invoke-RiseGh `
                -Arguments @(
                    'api',
                    '-X', 'DELETE',
                    $gitHubItem.Payload.Path
                ) `
                -AllowFailure
            if (-not $delete.Success) {
                Set-Outcome `
                    -Outcomes $outcomes `
                    -State Blocked `
                    -Target $target `
                    -Reason "De aanroep om de GitHub-$kind te verwijderen is niet geslaagd. Het script kan de $kind niet als verwijderd bevestigen."
            }
            else {
                $after = Gh-Read -Arguments @(
                    'api',
                    $gitHubItem.Payload.Path
                )
                if ($after.State -eq 'Absent') {
                    Set-Outcome `
                        -Outcomes $outcomes `
                        -State Removed `
                        -Target $target `
                        -Reason 'verwijderd en expliciete 404-nacontrole gelukt'
                }
                elseif ($after.State -eq 'Present') {
                    Set-Outcome `
                        -Outcomes $outcomes `
                        -State Blocked `
                        -Target $target `
                        -Reason "De GitHub-$kind is na de verwijderaanvraag nog aanwezig. Het opruimen is niet afgerond."
                }
                else {
                    Set-Outcome `
                        -Outcomes $outcomes `
                        -State NotControlled `
                        -Target $target `
                        -Reason "De aanvraag om de GitHub-$kind te verwijderen is uitgevoerd. Het script kan niet bevestigen dat de $kind weg is. De GitHub-controle is onvolledig."
                }
            }
        }
    }

    return [pscustomobject]@{ Outcomes = @($outcomes) }
}

function Verify-PlannedDeletes {
    param(
        [Parameter(Mandatory)]
        [object] $Plan,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]] $Outcomes
    )

    foreach ($item in @(
        $Plan.Items | Where-Object { $_.Action -eq 'delete' }
    )) {
        if ($item.Type -in @('EntraDevice', 'GitHubEnvironment', 'GitHubVariable')) {
            continue
        }
        $target = "$($item.Type) $($item.Identifier)"
        $state = Item-State -Item $item
        if ($state.State -eq 'Present') {
            Set-Outcome `
                -Outcomes $Outcomes `
                -State Blocked `
                -Target $target `
                -Reason 'Eindcontrole: het object is nog aanwezig. Het opruimen van dit object is niet afgerond.'
        }
        elseif ($state.State -eq 'Unknown') {
            Set-Outcome `
                -Outcomes $Outcomes `
                -State NotControlled `
                -Target $target `
                -Reason $state.Reason
        }
        elseif ($state.State -eq 'Absent' -and
            @($Outcomes | Where-Object {
                $_.Target -eq $target -and $_.State -eq 'Removed'
            }).Count -eq 0) {
            Set-Outcome `
                -Outcomes $Outcomes `
                -State Removed `
                -Target $target `
                -Reason 'eindcontrole: doel is aantoonbaar afwezig'
        }
    }
}

function Show-Outcomes {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Outcomes
    )

    $labels = [ordered]@{
        Removed = 'verwijderd en nagekeken'
        Skipped = 'bewust overgeslagen'
        Blocked = 'geblokkeerd'
        NotControlled = 'niet te controleren'
    }
    foreach ($state in $labels.Keys) {
        $rows = @($Outcomes | Where-Object { $_.State -eq $state })
        "$($labels[$state]): $($rows.Count)" | Out-Host
        foreach ($row in $rows | Sort-Object Target) {
            "  $(Protect-RiseText -Text ([string] $row.Target)): $(Protect-RiseText -Text ([string] $row.Reason))" |
                Out-Host
        }
    }
}

function Get-TargetSubscription {
    param(
        [Parameter(Mandatory)]
        [object] $Allowed
    )

    $state = Az-Read -Arguments @(
        'rest',
        '--method', 'get',
        '--url',
        "${script:ArmUri}?api-version=2022-12-01",
        '--output', 'json'
    )
    if ($state.State -ne 'Present') {
        throw 'Het doel-subscription kan niet worden vastgesteld.'
    }
    return Assert-RiseLiveSubscription `
        -SubscriptionId $SubscriptionId `
        -AllowedEntry $Allowed `
        -LiveSubscription $state.Data
}

function Invoke-Main {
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
        $PlanFile = Assert-RiseNewPlanPath -Path $PlanFile
    }
    if (-not [string]::IsNullOrWhiteSpace($LegacyInventoryFile)) {
        $LegacyInventoryFile = Assert-RiseExistingExternalFile `
            -Path $LegacyInventoryFile
        [void] (Legacy-Inventory)
    }
    if (-not [string]::IsNullOrWhiteSpace($DeviceIdFile)) {
        $DeviceIdFile = Assert-RiseExistingExternalFile -Path $DeviceIdFile
    }
    if ($IncludeGitHub) {
        if ([string]::IsNullOrWhiteSpace($GitHubRepository) -or
            [string]::IsNullOrWhiteSpace($ConfirmGitHubRepository)) {
            throw '-IncludeGitHub vraagt -GitHubRepository én -ConfirmGitHubRepository.'
        }
        if (-not $GitHubRepository.Equals(
                $ConfirmGitHubRepository,
                [StringComparison]::Ordinal)) {
            throw '-GitHubRepository en -ConfirmGitHubRepository verschillen.'
        }
    }
    if ($Execute -and [string]::IsNullOrWhiteSpace($GitHubRepository)) {
        throw '-GitHubRepository is verplicht voor iedere -Execute.'
    }
    if (-not [string]::IsNullOrWhiteSpace($GitHubRepository) -and
        $GitHubRepository -notmatch '^[^/\s]+/[^/\s]+$') {
        throw '-GitHubRepository moet de vorm owner/repository hebben.'
    }
    if (-not [string]::IsNullOrWhiteSpace($OnlyResourceGroup) -and
        $IncludeGitHub) {
        throw '-OnlyResourceGroup bevat geen GitHub-environment-scope.'
    }
    Assert-RiseCommandAvailable -Name 'az'
    if (-not [string]::IsNullOrWhiteSpace($GitHubRepository)) {
        Assert-RiseCommandAvailable -Name 'gh'
    }

    $target = Get-TargetSubscription -Allowed $allowed
    $context = Plan-Context -Target $target
    $firstPlan = @(Build-Plan -Target $target) |
        Where-Object {
            $null -ne $_.PSObject.Properties['Items']
        } |
        Select-Object -Last 1
    $firstDocument = Get-RisePlanDocument `
        -PlanItems $firstPlan.Items `
        -Context $context
    if (-not [string]::IsNullOrWhiteSpace($PlanFile)) {
        Write-RisePlanFile `
            -Path $PlanFile `
            -PlanItems $firstPlan.Items `
            -PlanHash $firstDocument.Hash `
            -Context $context
    }
    if (-not $Execute) {
        Show-RisePlan `
            -PlanItems $firstPlan.Items `
            -PlanHash $firstDocument.Hash
        'Dry run: er is niets gewijzigd in Azure of GitHub. Als -PlanFile is opgegeven, is een nieuw planbestand buiten de repository geschreven. Azure CLI kan op deze computer een opgeslagen toegangstoken vernieuwen.' |
            Out-Host
        if (@($firstPlan.Items | Where-Object {
            $_.Type -in @(
                'Scope',
                'Inventory',
                'PermissionCheck',
                'Budget',
                'RoleAssignmentInventory'
            ) -and $_.Action -eq 'block'
        }).Count -gt 0 -or
            (-not [string]::IsNullOrWhiteSpace(
                $OnlyResourceGroup) -and
                @($firstPlan.Items | Where-Object {
                    $_.Type -eq 'ResourceGroup' -and
                    $_.Identifier -eq $OnlyResourceGroup -and
                    $_.Action -in @('skip', 'block')
                }).Count -gt 0)) {
            return 1
        }
        return 0
    }

    $secondPlan = @(Build-Plan -Target $target) |
        Where-Object {
            $null -ne $_.PSObject.Properties['Items']
        } |
        Select-Object -Last 1
    $secondContext = Plan-Context -Target $target
    $secondDocument = Get-RisePlanDocument `
        -PlanItems $secondPlan.Items `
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
    if (@($secondPlan.Items | Where-Object {
        $_.Type -eq 'GitHubRuns' -and $_.Action -eq 'block'
    }).Count -gt 0) {
        'Uitvoering geweigerd: er is nog een niet-afgeronde GitHub-run, of het script kan dat niet uitsluiten. Het script verwijdert niets. Controleer de GitHub-runs. Maak daarna een nieuwe dry run en gebruik de nieuwe hash.' |
            Out-Host
        return 1
    }
    if (@($secondPlan.Items | Where-Object {
        $_.Type -eq 'PermissionCheck' -and $_.Action -eq 'block'
    }).Count -gt 0) {
        'Uitvoering geweigerd: de effectieve rechten konden niet volledig worden gelezen. Controleer de toegang en maak opnieuw een dry run.' |
            Out-Host
        return 3
    }
    $legacy = Legacy-Inventory
    $execution = Invoke-Plan -Plan $secondPlan -Legacy $legacy
    Verify-PlannedDeletes `
        -Plan $secondPlan `
        -Outcomes $execution.Outcomes

    'Geregistreerde resource providers blijven geregistreerd. Ze horen niet alleen bij RISE.' |
        Out-Host
    'Het script probeert objecten van anderen en expliciet overgeslagen objecten te laten staan. Een naam of kenmerk bewijst niet altijd van wie een object is. Bekijk de uitkomsten hieronder.' |
        Out-Host
    Show-Outcomes -Outcomes $execution.Outcomes

    $requiredAzureTypes = @(
        'Scope',
        'ResourceGroup',
        'Lock',
        'ImageTemplate',
        'StagingGroup',
        'RoleAssignment',
        'RoleAssignmentInventory',
        'RoleDefinition',
        'PolicyAssignment',
        'PolicyDefinition',
        'Budget',
        'Inventory',
        'PermissionCheck',
        'IdentityInventory'
    )
    $azureIncomplete = @(
        $execution.Outcomes | Where-Object {
            $outcomeType = ([string] $_.Target).Split(' ')[0]
            $requiredAzureTypes -contains $outcomeType -and
                $_.State -in @('Skipped', 'Blocked', 'NotControlled')
        }
    ).Count -gt 0 -or @(
        $execution.Outcomes | Where-Object {
            $_.State -in @('Skipped', 'Blocked', 'NotControlled') -and
            $_.Reason -like
                '*bijbehorende VM is niet aantoonbaar verwijderd*'
        }
    ).Count -gt 0
    $entraUnverified = @($execution.Outcomes | Where-Object {
        $_.Target -match '^(Entra|ServicePrincipal)' -and
        $_.State -in @('Skipped', 'Blocked', 'NotControlled')
    }).Count -gt 0 -or @($secondPlan.Items | Where-Object {
        $_.Type -eq 'EntraAccess' -and
        $_.Action -in @('skip', 'block')
    }).Count -gt 0
    $gitHubIncomplete = @($execution.Outcomes | Where-Object {
        $_.Target -match '^GitHub' -and
        $_.State -in @('Skipped', 'Blocked', 'NotControlled')
    }).Count -gt 0

    if ($azureIncomplete) {
        'Azure onvolledig.' | Out-Host
    }
    elseif ($entraUnverified) {
        'Azure klaar, Entra niet geverifieerd.' | Out-Host
    }
    else {
        'Azure klaar en nagekeken.' | Out-Host
    }
    if ($gitHubIncomplete) {
        'GitHub onvolledig of niet nagekeken.' | Out-Host
    }
    else {
        'De GitHub-controle is klaar. Zonder -IncludeGitHub verwijdert het script de environment niet.' |
            Out-Host
    }
    if ($azureIncomplete -or $entraUnverified -or $gitHubIncomplete) {
        'Het opruimen is niet volledig afgerond: onderdelen zijn overgeslagen, geblokkeerd of niet te controleren. Bekijk de meldingen hierboven.' |
            Out-Host
        return 3
    }
    if (@($execution.Outcomes | Where-Object {
        $_.State -in @('Skipped', 'Blocked', 'NotControlled')
    }).Count -eq 0) {
        'Schoon: de objecten die volgens het plan verwijderd moesten worden, waren bij de eindcontrole afwezig. De gevraagde scope is nagekeken.' |
            Out-Host
    }
    return 0
}

$exitCode = 1
try {
    $exitCode = Invoke-Main
}
catch {
    'Fout: het script kon de aanvraag niet veilig afronden. Details zijn niet op het scherm getoond. Controleer de invoer en maak een nieuwe dry run.' |
        Out-Host
    $exitCode = 1
}
if ($MyInvocation.InvocationName -eq '.') {
    $global:RISE_SCRIPT_EXIT_CODE = $exitCode
}
else {
    exit $exitCode
}
