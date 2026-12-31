Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:RepositoryRoot = [IO.Path]::GetFullPath(
    (Join-Path $PSScriptRoot '..\..'))
$script:RiseManagedObjectNames = [ordered]@{
    Budget = 'rise-proof-budget'
    PolicyDefinition = 'rise-deny-vm-outside-allowed-regions'
    PolicyAssignment = 'rise-allowed-locations'
    ProofRole = 'RISE Proof Contributor'
    ImageBuilderRole = 'RISE Image Builder'
    ImageBuilderNetworkRole = 'RISE Image Builder Network'
}

$script:RiseShowErrorDetails = $false

function Get-RiseRepositoryRoot {
    [CmdletBinding()]
    param()

    return $script:RepositoryRoot
}

function Set-RiseErrorDetails {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [bool] $Enabled
    )

    $script:RiseShowErrorDetails = $Enabled
}

function Get-RiseManagedObjectNames {
    [CmdletBinding()]
    param()

    return [ordered]@{} + $script:RiseManagedObjectNames
}

function Assert-RiseCommandAvailable {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name
    )

    if (-not (Get-Command $Name -ErrorAction SilentlyContinue)) {
        throw "Het programma '$Name' is niet gevonden. Het script stopt. Controleer of het is geïnstalleerd en op het zoekpad staat."
    }
}

function Assert-RiseAllowedSubscription {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [Parameter(Mandatory)]
        [string] $AllowedSubscriptionsFile
    )

    $parsedSubscription = [guid]::Empty
    if (-not [guid]::TryParse($SubscriptionId, [ref] $parsedSubscription)) {
        throw 'Het opgegeven subscription-ID heeft geen geldige GUID-vorm. Het script stopt. Controleer -SubscriptionId.'
    }

    if (-not (Test-Path -LiteralPath $AllowedSubscriptionsFile -PathType Leaf)) {
        throw 'Het bestand met toegestane subscriptions is niet gevonden of niet toegankelijk. Het script stopt. Controleer het pad van -AllowedSubscriptionsFile.'
    }

    $allowedValue = Get-Content -LiteralPath $AllowedSubscriptionsFile -Raw |
        ConvertFrom-Json
    if ($allowedValue -isnot [System.Array]) {
        $allowedValue = @($allowedValue)
    }

    $match = $null
    foreach ($candidate in $allowedValue) {
        $candidateId = [string] (
            Get-RiseObjectValue `
                -InputObject $candidate `
                -Name 'subscriptionId' `
                -Default '')
        $candidateGuid = [guid]::Empty
        if (-not [guid]::TryParse($candidateId, [ref] $candidateGuid)) {
            continue
        }

        if ($candidateGuid.Equals($parsedSubscription)) {
            $match = $candidate
            break
        }
    }

    if ($null -eq $match) {
        throw 'De subscription staat niet in de allowlist. Het script stopt. Controleer de opgegeven subscription en het bestand met toegestane subscriptions.'
    }

    $displayName = [string] (
        Get-RiseObjectValue `
            -InputObject $match `
            -Name 'displayName' `
            -Default '')
    if ([string]::IsNullOrWhiteSpace($displayName)) {
        throw 'De toegestane subscription mist een weergavenaam.'
    }

    return $match
}

function Assert-RiseGitHubRepository {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $AllowedEntry,

        [AllowNull()]
        [string] $GitHubRepository
    )

    $allowedRepository = [string] (
        Get-RiseObjectValue `
            -InputObject $AllowedEntry `
            -Name 'githubRepository' `
            -Default '')
    if ([string]::IsNullOrWhiteSpace($allowedRepository) -or
        [string]::IsNullOrWhiteSpace($GitHubRepository) -or
        -not $allowedRepository.Equals(
            $GitHubRepository,
            [StringComparison]::OrdinalIgnoreCase)) {
        return [pscustomobject]@{
            Success = $false
            Reason = if ([string]::IsNullOrWhiteSpace($allowedRepository)) {
                'De allowlist bevat geen githubRepository voor dit doel. De GitHub-acties worden geblokkeerd.'
            }
            else {
                'De opgegeven GitHub-repository komt niet overeen met githubRepository in de allowlist. De GitHub-acties worden geblokkeerd.'
            }
        }
    }
    return [pscustomobject]@{
        Success = $true
        Reason = ''
    }
}

function Assert-RiseLiveSubscription {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [Parameter(Mandatory)]
        [object] $AllowedEntry,

        [Parameter(Mandatory)]
        [object] $LiveSubscription
    )

    $expectedId = ([guid] (
        Get-RiseObjectValue `
            -InputObject $AllowedEntry `
            -Name 'subscriptionId'
    )).ToString()
    $liveId = [string] (
        Get-RiseObjectValue `
            -InputObject $LiveSubscription `
            -Name 'subscriptionId' `
            -Default '')
    $expectedName = [string] (
        Get-RiseObjectValue `
            -InputObject $AllowedEntry `
            -Name 'displayName'
    )
    $liveName = [string] (
        Get-RiseObjectValue `
            -InputObject $LiveSubscription `
            -Name 'displayName' `
            -Default '')
    $expectedTenant = [string] (
        Get-RiseObjectValue `
            -InputObject $AllowedEntry `
            -Name 'directoryTenantId' `
            -Default '')
    $liveTenant = [string] (
        Get-RiseObjectValue `
            -InputObject $LiveSubscription `
            -Name 'tenantId' `
            -Default '')

    if (-not $liveId.Equals($expectedId, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Het subscription-ID van Azure komt niet overeen met de allowlist. Het script stopt. Controleer de opgegeven subscription en de allowlist.'
    }
    if (-not $liveName.Equals($expectedName, [StringComparison]::Ordinal)) {
        throw 'De naam van het subscription in Azure komt niet overeen met de allowlist. Het script stopt. Controleer de naam en de allowlist.'
    }
    if (-not [string]::IsNullOrWhiteSpace($expectedTenant) -and
        -not $liveTenant.Equals(
            $expectedTenant,
            [StringComparison]::OrdinalIgnoreCase)) {
        throw 'De tenant van het subscription in Azure komt niet overeen met de allowlist. Het script stopt. Controleer de tenant en de allowlist.'
    }
    if ([string]::IsNullOrWhiteSpace($liveTenant)) {
        throw 'De tenant van het subscription kon niet worden vastgesteld. Het script stopt. Controleer de toegang tot het subscription.'
    }
    $managedByProperty =
        $LiveSubscription.PSObject.Properties['managedByTenants']
    $managedByTenants =
        [System.Collections.Generic.List[string]]::new()
    $managedByTenantsKnown = $null -ne $managedByProperty
    if ($managedByTenantsKnown) {
        $rawManagedByTenants = @(
            if ($managedByProperty.Value -is [string]) {
                $managedByProperty.Value
            }
            else {
                @($managedByProperty.Value)
            }
        )
        foreach ($tenantRecord in $rawManagedByTenants) {
            $tenantText = if ($tenantRecord -is [string]) {
                [string] $tenantRecord
            }
            else {
                [string] (
                    Get-RiseObjectValue `
                        -InputObject $tenantRecord `
                        -Name 'tenantId' `
                        -Default ''
                )
            }
            $tenantGuid = [guid]::Empty
            if ([string]::IsNullOrWhiteSpace($tenantText) -or
                -not [guid]::TryParse($tenantText, [ref] $tenantGuid)) {
                $managedByTenantsKnown = $false
                $managedByTenants.Clear()
                break
            }
            $managedByTenants.Add($tenantGuid.ToString())
        }
    }

    return [pscustomobject]@{
        SubscriptionId = $liveId
        DisplayName = $liveName
        DirectoryTenantId = $liveTenant
        ManagedByTenants = @(
            $managedByTenants | Sort-Object -Unique
        )
        ManagedByTenantsKnown = $managedByTenantsKnown
    }
}

function Assert-RisePathOutsideRepository {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $fullPath = [IO.Path]::GetFullPath($Path)
    $root = [IO.Path]::GetFullPath($script:RepositoryRoot)
    $rootPrefix = $root.TrimEnd(
        [IO.Path]::DirectorySeparatorChar,
        [IO.Path]::AltDirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
    $comparison = [StringComparison]::OrdinalIgnoreCase

    $probe = $fullPath
    $suffixParts = [System.Collections.Generic.List[string]]::new()
    while (-not (Test-Path -LiteralPath $probe)) {
        $parent = Split-Path -Parent $probe
        if ([string]::IsNullOrWhiteSpace($parent) -or $parent -eq $probe) {
            break
        }
        $suffixParts.Insert(0, (Split-Path -Leaf $probe))
        $probe = $parent
    }

    $resolvedProbe = $probe
    if (Test-Path -LiteralPath $probe) {
        $item = Get-Item -LiteralPath $probe -Force
        if ($item.PSObject.Properties.Name -contains 'ResolveLinkTarget') {
            $link = $item.ResolveLinkTarget($true)
            if ($null -ne $link) {
                $resolvedProbe = $link.FullName
            }
            else {
                $resolvedProbe = $item.FullName
            }
        }
        else {
            $resolvedProbe = $item.FullName
        }
    }
    if ($suffixParts.Count -gt 0) {
        $resolvedPath = $resolvedProbe
        foreach ($part in $suffixParts) {
            $resolvedPath = Join-Path $resolvedPath $part
        }
    }
    else {
        $resolvedPath = $resolvedProbe
    }
    $resolvedPath = [IO.Path]::GetFullPath($resolvedPath)

    if ($resolvedPath.Equals($root, $comparison) -or
        $resolvedPath.StartsWith($rootPrefix, $comparison)) {
        throw 'Het pad staat in de git-werkmap. Het script stopt. Kies een pad buiten de repository.'
    }

    $pathProbe = $fullPath
    while (-not [string]::IsNullOrWhiteSpace($pathProbe)) {
        if (Test-Path -LiteralPath $pathProbe) {
            $pathItem = Get-Item -LiteralPath $pathProbe -Force
            if (($pathItem.Attributes -band
                    [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw 'Het pad bevat een reparse point, bijvoorbeeld een symbolische link. Het script stopt. Kies een pad zonder deze verwijzing.'
            }
        }
        $nextProbe = Split-Path -Parent $pathProbe
        if ([string]::IsNullOrWhiteSpace($nextProbe) -or
            $nextProbe -eq $pathProbe) {
            break
        }
        $pathProbe = $nextProbe
    }

    return $fullPath
}

function Assert-RiseExistingExternalFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $safePath = Assert-RisePathOutsideRepository -Path $Path
    if (-not (Test-Path -LiteralPath $safePath -PathType Leaf)) {
        throw 'Het opgegeven bestand buiten de repository is niet gevonden of niet toegankelijk. Het script stopt. Controleer het pad en de toegang.'
    }
    return $safePath
}

function Assert-RiseNewPlanPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $safePath = Assert-RisePathOutsideRepository -Path $Path
    $parent = Split-Path -Parent $safePath
    if ([string]::IsNullOrWhiteSpace($parent) -or
        -not (Test-Path -LiteralPath $parent -PathType Container)) {
        throw 'De map voor het planbestand is niet gevonden of niet toegankelijk. Het script stopt. Controleer het pad of kies een bestaande map buiten de repository.'
    }
    $parentItem = Get-Item -LiteralPath $parent -Force
    if ($parentItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'De map voor het planbestand is een reparse point, bijvoorbeeld een symbolische link. Het script stopt. Kies een andere map.'
    }
    if (Test-Path -LiteralPath $safePath) {
        throw 'Het planbestand bestaat al. Het script stopt en overschrijft het niet. Kies een andere bestandsnaam.'
    }
    return $safePath
}

function New-RiseReadState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Present', 'Absent', 'Unknown')]
        [string] $State,

        [AllowNull()]
        [object] $Data = $null,

        [string] $Reason = ''
    )

    return [pscustomobject]@{
        State = $State
        Data = $Data
        Reason = $Reason
    }
}

function Assert-RiseExecutionParameters {
    [CmdletBinding()]
    param(
        [switch] $Execute,

        [string] $ConfirmPlanHash
    )

    if ($Execute -and [string]::IsNullOrWhiteSpace($ConfirmPlanHash)) {
        throw '-ConfirmPlanHash is verplicht bij -Execute.'
    }

    if (-not [string]::IsNullOrWhiteSpace($ConfirmPlanHash) -and
        $ConfirmPlanHash -notmatch '^[0-9a-fA-F]{64}$') {
        throw '-ConfirmPlanHash moet een SHA-256-hash van 64 tekens zijn.'
    }
}

function Test-RiseResourceGroupName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name
    )

    return $Name -cmatch '^(?:rg-rise(?:proof)?-|IT_rg-rise(?:proof)?-)'
}

function Get-RiseSha256 {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Text
    )

    $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
    $hash = [Security.Cryptography.SHA256]::HashData($bytes)
    return [Convert]::ToHexString($hash).ToLowerInvariant()
}

function Get-RiseDeleteAfterUtc {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Value
    )

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return $null
    }
    if ($Value -match '^\d{4}-\d{2}-\d{2}$') {
        $date = [DateTime]::MinValue
        $ok = [DateTime]::TryParseExact(
            $Value,
            'yyyy-MM-dd',
            [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::AssumeUniversal -bor
                [Globalization.DateTimeStyles]::AdjustToUniversal,
            [ref] $date)
        if (-not $ok) {
            return $null
        }
        return [DateTimeOffset]::new($date, [TimeSpan]::Zero)
    }
    $parsed = [DateTimeOffset]::MinValue
    $ok = [DateTimeOffset]::TryParse(
        $Value,
        [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::AssumeUniversal -bor
            [Globalization.DateTimeStyles]::AllowWhiteSpaces,
        [ref] $parsed)
    if ($ok) {
        return $parsed.ToUniversalTime()
    }
    return $null
}

function Get-RiseDeterministicGuid {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Value
    )

    $hash = [Security.Cryptography.SHA256]::HashData(
        [Text.Encoding]::UTF8.GetBytes($Value))
    $bytes = [byte[]]::new(16)
    [Array]::Copy($hash, $bytes, 16)
    $bytes[6] = ($bytes[6] -band 0x0f) -bor 0x50
    $bytes[8] = ($bytes[8] -band 0x3f) -bor 0x80
    return ([guid]::new($bytes)).ToString()
}

# De naamregel van image\setup\Install-ImageMaintenance.ps1 voor rollen en roltoewijzingen.
function Get-RiseStableGuid {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Value
    )

    $md5 = [Security.Cryptography.MD5]::Create()
    try {
        return ([guid]::new($md5.ComputeHash(
            [Text.Encoding]::UTF8.GetBytes($Value.ToLowerInvariant())))).ToString()
    }
    finally {
        $md5.Dispose()
    }
}

function Get-RiseImageMaintenance {
    <#
    Wat de setup van het imageonderhoud in dit abonnement maakt: de identiteit
    en de rollen met hun scope. Alles komt uit de bestanden onder image\ zelf,
    zodat installer en opruimen dezelfde namen gebruiken als die setup.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $SubscriptionId
    )

    $setupFile = Join-Path $script:RepositoryRoot 'image\setup\Install-ImageMaintenance.ps1'
    $rolesFile = Join-Path $script:RepositoryRoot 'image\setup\maintenance-roles.json'
    $configFile = Join-Path $script:RepositoryRoot 'image\config\rise-maintenance.json'
    foreach ($file in $setupFile, $rolesFile, $configFile) {
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
            return $null
        }
    }

    $defaults = @{}
    $ast = [Management.Automation.Language.Parser]::ParseFile(
        $setupFile, [ref] $null, [ref] $null)
    foreach ($parameter in $ast.ParamBlock.Parameters) {
        if ($parameter.DefaultValue) {
            $defaults[$parameter.Name.VariablePath.UserPath] =
                [string] $parameter.DefaultValue.SafeGetValue()
        }
    }

    $config = Get-Content -LiteralPath $configFile -Raw | ConvertFrom-Json
    $galleryGroups = @(
        foreach ($path in @($config.configs)) {
            $imageConfig = Get-Content -LiteralPath (
                Join-Path $script:RepositoryRoot $path) -Raw | ConvertFrom-Json
            $imageConfig.galleries.resourceGroup
        }
    ) | Sort-Object -Unique

    $subscriptionScope = "/subscriptions/$SubscriptionId"
    $roles = foreach ($role in (
            Get-Content -LiteralPath $rolesFile -Raw | ConvertFrom-Json).roles) {
        $groups = switch ([string] $role.scope) {
            'buildResourceGroup' { @($config.buildResourceGroup) }
            'galleryResourceGroups' { @($galleryGroups) }
            default { @() }
        }
        [pscustomobject]@{
            Name = [string] $role.name
            Definition = Get-RiseStableGuid `
                "rise-maintenance-role|$SubscriptionId|$($role.name)"
            Scopes = @(
                if ([string] $role.scope -eq 'subscription') {
                    $subscriptionScope
                }
                foreach ($group in $groups) {
                    "$subscriptionScope/resourceGroups/$group"
                }
            )
        }
    }

    return [pscustomobject]@{
        IdentityResourceGroup = $defaults['IdentityResourceGroup']
        IdentityName = $defaults['IdentityName']
        Environment = $defaults['Environment']
        IdentityId = "$subscriptionScope/resourceGroups/$($defaults['IdentityResourceGroup'])/providers/Microsoft.ManagedIdentity/userAssignedIdentities/$($defaults['IdentityName'])"
        Variable = 'RISE_MAINTENANCE_ENVIRONMENT'
        Roles = @($roles)
    }
}

function Get-RiseFingerprint {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Value,

        [int] $Length = 12
    )

    if ($Length -lt 1 -or $Length -gt 64) {
        throw 'De opgegeven lengte van de hash moet tussen 1 en 64 tekens liggen. Het script kan deze hash niet maken.'
    }

    return (Get-RiseSha256 -Text $Value).Substring(0, $Length)
}

function Protect-RiseText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    if ($null -eq $Text) {
        return ''
    }
    $subscriptionPath = (
        '(?i)/subscriptions/[0-9a-f]{8}-[0-9a-f]{4}-' +
        '[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
    )
    $guid = (
        '(?i)[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-' +
        '[0-9a-f]{4}-[0-9a-f]{12}'
    )
    $safe = [Regex]::Replace(
        [string] $Text,
        $subscriptionPath,
        '/subscriptions/<subscription>')
    return [Regex]::Replace($safe, $guid, '<id>')
}

function ConvertTo-RiseCanonicalJson {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Value
    )

    function ConvertTo-SortedValue {
        param(
            [AllowNull()]
            [object] $InputValue
        )

        if ($null -eq $InputValue) {
            return $null
        }
        if ($InputValue -is [System.Collections.IDictionary]) {
            $result = [ordered]@{}
            foreach ($key in @($InputValue.Keys |
                    ForEach-Object { [string] $_ } |
                    Sort-Object)) {
                $result[$key] = ConvertTo-SortedValue `
                    -InputValue $InputValue[$key]
            }
            return $result
        }
        if ($InputValue -is [pscustomobject]) {
            $result = [ordered]@{}
            foreach ($property in @(
                $InputValue.PSObject.Properties |
                    Sort-Object Name
            )) {
                $result[$property.Name] = ConvertTo-SortedValue `
                    -InputValue $property.Value
            }
            return $result
        }
        if ($InputValue -is [System.Collections.IEnumerable] -and
            $InputValue -isnot [string]) {
            return @(
                foreach ($item in $InputValue) {
                    ConvertTo-SortedValue -InputValue $item
                }
            )
        }
        if ($InputValue -is [DateTimeOffset]) {
            return $InputValue.ToUniversalTime().ToString('O')
        }
        if ($InputValue -is [DateTime]) {
            return ([DateTimeOffset] $InputValue).ToUniversalTime().ToString('O')
        }
        return $InputValue
    }

    $sorted = ConvertTo-SortedValue -InputValue $Value
    return ConvertTo-Json -InputObject $sorted -Depth 30 -Compress
}

function Get-RiseObjectFingerprint {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Value
    )

    return Get-RiseSha256 -Text (
        ConvertTo-RiseCanonicalJson -Value $Value
    )
}

function Get-RiseObjectValue {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $InputObject,

        [Parameter(Mandatory)]
        [string] $Name,

        [AllowNull()]
        [object] $Default = $null
    )

    if ($null -eq $InputObject) {
        return $Default
    }

    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) {
            return $InputObject[$Name]
        }
        return $Default
    }

    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) {
        return $Default
    }

    return $property.Value
}

function ConvertFrom-RiseJson {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Json
    )

    if ([string]::IsNullOrWhiteSpace($Json)) {
        return $null
    }

    try {
        return $Json |
            ConvertFrom-Json -NoEnumerate -ErrorAction Stop
    }
    catch {
        throw 'Het antwoord kon niet als JSON worden gelezen. Het script kan deze controle niet afronden.'
    }
}

function Split-RiseNativeOutput {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Output
    )

    $stdout =
        [System.Collections.Generic.List[string]]::new()
    $stderr =
        [System.Collections.Generic.List[string]]::new()
    foreach ($item in $Output) {
        $text = [string] $item
        if ($item -is [System.Management.Automation.ErrorRecord]) {
            $stderr.Add($text)
        }
        else {
            $stdout.Add($text)
        }
    }
    return [pscustomobject]@{
        StdOut = @($stdout)
        StdErr = @($stderr)
    }
}

function Get-RiseJsonKind {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Json
    )

    if ([string]::IsNullOrWhiteSpace($Json)) {
        return ''
    }
    $trimmed = $Json.Trim()
    if ($trimmed -ceq 'null') {
        return 'null'
    }
    if ($trimmed -ceq '[]') {
        return 'empty-array'
    }
    if ($trimmed.StartsWith('[', [StringComparison]::Ordinal)) {
        return 'array'
    }
    if ($trimmed.StartsWith('{', [StringComparison]::Ordinal)) {
        return 'object'
    }
    return 'scalar'
}

function Test-RiseJsonList {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $JsonKind,

        [AllowNull()]
        [object] $Data,

        [string] $IdProperty = 'id',

        [string] $ScopePrefix = '',

        [string[]] $RequiredProperties = @(),

        [switch] $RequireScopeDescendant,

        [switch] $NoScopeValidation
    )

    if ($JsonKind -notin @('array', 'empty-array')) {
        return [pscustomobject]@{
            Success = $false
            Items = @()
            Reason = 'Het antwoord is geen JSON-array, een lijst met items. Het script kan deze controle niet afronden.'
        }
    }
    if ($JsonKind -eq 'array' -and (
        $null -eq $Data -or
        ($Data -is [System.Array] -and
            $Data.Count -gt 0 -and
            @($Data | Where-Object { $null -ne $_ }).Count -ne
                $Data.Count)
    )) {
        return [pscustomobject]@{
            Success = $false
            Items = @()
            Reason = 'De JSON-array bevat een null-element. Het script kan de lijst niet betrouwbaar controleren.'
        }
    }
    $items = if ($JsonKind -eq 'empty-array') {
        @()
    }
    elseif ($Data -is [System.Array]) {
        @($Data)
    }
    else {
        @($Data)
    }
    $ids = [System.Collections.Generic.HashSet[string]]::new(
        [StringComparer]::OrdinalIgnoreCase)
    $validated = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $items) {
        if ($null -eq $item -or
            (-not ($item -is [System.Collections.IDictionary]) -and
                $item -isnot [pscustomobject])) {
            return [pscustomobject]@{
                Success = $false
                Items = @()
                Reason = 'De JSON-array bevat een ongeldig item. Het script kan de lijst niet betrouwbaar controleren.'
            }
        }
        $id = [string] (
            Get-RiseObjectValue `
                -InputObject $item `
                -Name $IdProperty `
                -Default ''
        )
        if ([string]::IsNullOrWhiteSpace($id) -or
            -not $ids.Add($id)) {
            return [pscustomobject]@{
                Success = $false
                Items = @()
                Reason = "Het veld '$IdProperty' ontbreekt of is leeg, of dezelfde waarde komt bij meerdere items voor. Het script kan de lijst niet betrouwbaar controleren."
            }
        }
        foreach ($propertyName in @($RequiredProperties)) {
            $propertyValue = Get-RiseObjectValue `
                -InputObject $item `
                -Name $propertyName `
                -Default $null
            if ($null -eq $propertyValue -or
                ($propertyValue -is [string] -and
                    [string]::IsNullOrWhiteSpace([string] $propertyValue))) {
                return [pscustomobject]@{
                    Success = $false
                    Items = @()
                    Reason = "Een item in de JSON-array mist het verplichte veld '$propertyName' of bevat daarin geen geldige waarde. Het script kan de lijst niet betrouwbaar controleren."
                }
            }
        }
        if (-not $NoScopeValidation -and $ScopePrefix -and -not (
            (
                -not $RequireScopeDescendant -and
                $id.Equals(
                    $ScopePrefix,
                    [StringComparison]::OrdinalIgnoreCase)
            ) -or
            $id.StartsWith(
                "$($ScopePrefix.TrimEnd('/'))/",
                [StringComparison]::OrdinalIgnoreCase)
        )) {
            return [pscustomobject]@{
                Success = $false
                Items = @()
                Reason = "Een waarde van '$IdProperty' valt buiten de gevraagde scope. Het script gebruikt deze lijst niet voor de controle."
            }
        }
        $validated.Add($item)
    }
    return [pscustomobject]@{
        Success = $true
        Items = @($validated)
        Reason = ''
    }
}

function Assert-RiseNativeArguments {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]] $Arguments
    )

    # PowerShell on Windows passes the arguments for a .cmd file such as
    # az.cmd the legacy way, in every version: the double quotes of an
    # argument are dropped, so inline JSON arrives broken. Fail instead of
    # sending a mangled value to Azure.
    if (@($Arguments | Where-Object { $_.Contains('"') }).Count -gt 0) {
        throw 'Een argument voor een native opdracht bevat een dubbel aanhalingsteken. PowerShell geeft dat aan az.cmd op Windows verminkt door. Geef JSON door als bestand met @pad.'
    }
}

$script:JsonArgumentDirectory = $null

function New-RiseJsonArgument {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Json
    )

    # The Azure CLI replaces an argument of the form @path by the content of
    # that file before it parses the command, so JSON can reach it without a
    # double quote on the command line. The files hold no secret and live in
    # one private folder that Remove-RiseJsonArgumentFiles deletes.
    if ($null -eq $script:JsonArgumentDirectory) {
        $directory = Join-Path ([System.IO.Path]::GetTempPath()) (
            'rise-json-' + [guid]::NewGuid().ToString('N'))
        $script:JsonArgumentDirectory = $directory
        [void] [System.IO.Directory]::CreateDirectory($directory)
    }

    $path = Join-Path $script:JsonArgumentDirectory (
        [guid]::NewGuid().ToString('N') + '.json')
    $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($Json)
    $stream = [System.IO.File]::Open(
        $path,
        [System.IO.FileMode]::CreateNew,
        [System.IO.FileAccess]::Write,
        [System.IO.FileShare]::None)
    try {
        $stream.Write($bytes, 0, $bytes.Length)
    }
    finally {
        $stream.Dispose()
    }
    return "@$path"
}

function Remove-RiseJsonArgumentFiles {
    [CmdletBinding()]
    param()

    $directory = $script:JsonArgumentDirectory
    $script:JsonArgumentDirectory = $null
    if ($null -eq $directory) {
        return
    }
    try {
        Remove-Item `
            -LiteralPath $directory `
            -Recurse `
            -Force `
            -ErrorAction Stop
    }
    catch [System.Management.Automation.ItemNotFoundException] {
    }
    catch {
        Write-Warning 'Een tijdelijke map met JSON-bestanden (rise-json-…) kon niet worden verwijderd. Verwijder die map uit de tijdelijke map van de gebruiker.'
    }
}

function Invoke-RiseAz {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]] $Arguments,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [switch] $AllowFailure,

        [ValidateRange(0, 3600)]
        [int] $TimeoutSeconds = 0
    )

    Assert-RiseCommandAvailable -Name 'az'

    $commandWords = @($Arguments)
    if ($commandWords.Count -ge 2 -and
        $commandWords[0] -ieq 'account' -and
        $commandWords[1] -in @('set', 'login')) {
        throw 'az account set/login is niet toegestaan.'
    }

    $tenantToken = $commandWords.Count -ge 2 -and
        $commandWords[0] -ieq 'account' -and
        $commandWords[1] -ieq 'get-access-token' -and
        $commandWords -contains '--tenant'
    if ($tenantToken -and $commandWords -contains '--subscription') {
        throw 'Een tenantgebonden tokenaanvraag mag geen --subscription bevatten.'
    }
    if (-not $tenantToken -and $commandWords -notcontains '--subscription') {
        $commandWords += @('--subscription', $SubscriptionId)
    }
    $azForCheck = Get-Command 'az' -ErrorAction SilentlyContinue
    if ($null -ne $azForCheck -and $azForCheck.CommandType -eq 'Application') {
        Assert-RiseNativeArguments -Arguments $commandWords
    }

    $rawOutput = @()
    $rawStdout = @()
    $rawStderr = @()
    $exitCode = 0
    try {
        $azCommand = Get-Command 'az' -ErrorAction Stop
        if ($TimeoutSeconds -gt 0 -and
            $azCommand.CommandType -eq 'Application') {
            $job = Start-Job `
                -ScriptBlock {
                    param([string[]] $Words)
                    $previousErrorActionPreference =
                        $ErrorActionPreference
                    try {
                        $ErrorActionPreference = 'Continue'
                        $output = @(& az @Words 2>&1)
                    }
                    finally {
                        $ErrorActionPreference =
                            $previousErrorActionPreference
                    }
                    $stdout = @(
                        $output | Where-Object {
                            $_ -isnot
                                [System.Management.Automation.ErrorRecord]
                        } | ForEach-Object { [string] $_ }
                    )
                    $stderr = @(
                        $output | Where-Object {
                            $_ -is
                                [System.Management.Automation.ErrorRecord]
                        } | ForEach-Object { [string] $_ }
                    )
                    [pscustomobject]@{
                        ExitCode = [int] $global:LASTEXITCODE
                        StdOut = $stdout
                        StdErr = $stderr
                    }
                } `
                -ArgumentList (,$commandWords)
            $completed = Wait-Job `
                -Job $job `
                -Timeout $TimeoutSeconds
            if ($null -eq $completed) {
                Stop-Job -Job $job
                Remove-Job -Job $job -Force
                throw 'De az-aanroep heeft de tijdslimiet overschreden. Bij een wijziging is niet zeker of Azure die al heeft uitgevoerd. Controleer de toestand vóór een nieuwe poging.'
            }
            $payload = Receive-Job -Job $job
            Remove-Job -Job $job -Force
            $exitCode = [int] $payload.ExitCode
            $rawStdout = @($payload.StdOut)
            $rawStderr = @($payload.StdErr)
            $rawOutput = @($rawStdout) + @($rawStderr)
        }
        else {
            $previousErrorActionPreference = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                $rawOutput = @(& az @commandWords 2>&1)
            }
            finally {
                $ErrorActionPreference =
                    $previousErrorActionPreference
            }
            $exitCode = if ($null -eq $global:LASTEXITCODE) {
                0
            }
            else {
                [int] $global:LASTEXITCODE
            }
        }
    }
    catch {
        $exitCode = 1
        $rawOutput = @()
        $rawStdout = @()
        $rawStderr = @()
    }

    $streams = Split-RiseNativeOutput -Output $rawOutput
    if ($rawStdout.Count -eq 0 -and $rawStderr.Count -eq 0) {
        $rawStdout = @($streams.StdOut)
        $rawStderr = @($streams.StdErr)
    }
    $stdoutText = ($rawStdout | ForEach-Object {
        [string] $_
    }) -join [Environment]::NewLine
    $text = (@($rawStdout) + @($rawStderr) |
        ForEach-Object { [string] $_ }) -join
        [Environment]::NewLine
    $success = $exitCode -eq 0
    $otherErrorStatus = $text -match
        '(?i)\b(?:HTTP\s*)?(?:401|403|429|5\d\d)\b|AuthorizationFailed|AuthorizationFailure|Forbidden|Unauthorized'
    $missingCode = (
        $text -match
            '(?i)\b(?:ResourceNotFound|ResourceGroupNotFound|ParentResourceNotFound)\b'
    ) -or (
        $text -match '(?i)(?:Code:\s*NotFound|\(NotFound\))'
    )
    $authorizationFailure = -not $success -and (
        $text -match 'AuthorizationFailed' -or
        $text -match 'Forbidden' -or
        $text -match 'does not have authorization')

    $result = [pscustomobject]@{
        Success = $success
        ExitCode = $exitCode
        Output = if ($success) { $stdoutText.Trim() } else { '' }
        AuthorizationFailure = $authorizationFailure
        NotFound = -not $success -and
            -not $otherErrorStatus -and $missingCode
        FailureText = if ($success) { '' } else { $text }
    }

    if (-not $success -and -not $AllowFailure) {
        if ($script:RiseShowErrorDetails) {
            # Opt-in diagnosis (Install-RiseAzure.ps1 -ShowErrorDetails): the text
            # of the failure passes through the same masking as the plan.
            $excerpt = Protect-RiseText -Text $text
            if ($excerpt.Length -gt 800) {
                $excerpt = $excerpt.Substring(0, 800) + '…'
            }
            throw "Een az-opdracht is mislukt (details op verzoek, ID's gemaskeerd): $excerpt"
        }
        throw 'Een az-opdracht is mislukt. De inhoud van de fout is niet gelogd.'
    }

    return $result
}

function Invoke-RiseAzJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]] $Arguments,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [switch] $AllowFailure
    )

    $result = Invoke-RiseAz `
        -Arguments $Arguments `
        -SubscriptionId $SubscriptionId `
        -AllowFailure:$AllowFailure
    $data = $null
    if ($result.Success -and -not [string]::IsNullOrWhiteSpace($result.Output)) {
        $data = ConvertFrom-RiseJson -Json $result.Output
        if ($null -eq $data -and
            $result.Output.Trim() -eq '[]') {
            $data = [object[]] @()
        }
    }

    return [pscustomobject]@{
        Success = $result.Success
        ExitCode = $result.ExitCode
        Output = $result.Output
        Data = $data
        AuthorizationFailure = $result.AuthorizationFailure
        NotFound = $result.NotFound
        FailureText = $result.FailureText
        OutputPresent = -not [string]::IsNullOrWhiteSpace($result.Output)
        JsonKind = Get-RiseJsonKind -Json $result.Output
    }
}

function Get-RiseArmAccessToken {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [switch] $AllowFailure
    )

    $result = Invoke-RiseAzJson `
        -Arguments @(
            'account', 'get-access-token',
            '--resource-type', 'arm',
            '--output', 'json'
        ) `
        -SubscriptionId $SubscriptionId `
        -AllowFailure:$AllowFailure
    if (-not $result.Success) {
        return $result
    }

    $token = [string] (
        Get-RiseObjectValue `
            -InputObject $result.Data `
            -Name 'accessToken' `
            -Default '')
    if ([string]::IsNullOrWhiteSpace($token)) {
        if (-not $AllowFailure) {
            throw 'Er is geen ARM-toegangstoken beschikbaar.'
        }
        return [pscustomobject]@{
            Success = $false
            Data = $null
        }
    }

    return [pscustomobject]@{
        Success = $true
        AccessToken = $token
        ExpiresOn = Get-RiseObjectValue `
            -InputObject $result.Data `
            -Name 'expiresOn' `
            -Default $null
        Subscription = Get-RiseObjectValue `
            -InputObject $result.Data `
            -Name 'subscription' `
            -Default $null
        Tenant = Get-RiseObjectValue `
            -InputObject $result.Data `
            -Name 'tenant' `
            -Default $null
    }
}

function Get-RiseEffectivePermissions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [switch] $AllowFailure
    )

    try {
        $token = Get-RiseArmAccessToken `
            -SubscriptionId $SubscriptionId `
            -AllowFailure:$AllowFailure
        if (-not $token.Success) {
            return [pscustomobject]@{
                Success = $false
                Items = @()
            }
        }

        $uri = "https://management.azure.com/subscriptions/$SubscriptionId"
        $uri += '/providers/Microsoft.Authorization/permissions'
        $uri += '?api-version=2022-04-01'
        $response = Invoke-RestMethod `
            -Method Get `
            -Uri $uri `
            -Headers @{ Authorization = "Bearer $($token.AccessToken)" }
        $values = @(
            Get-RiseObjectValue `
                -InputObject $response `
                -Name 'value' `
                -Default @()
        )
        $nextLink = [string] (
            Get-RiseObjectValue `
                -InputObject $response `
                -Name 'nextLink' `
                -Default '')
        $seenLinks = [System.Collections.Generic.HashSet[string]]::new(
            [StringComparer]::Ordinal)
        $pageCount = 1
        while (-not [string]::IsNullOrWhiteSpace($nextLink)) {
            if ($pageCount -ge 20) {
                throw 'De rechteninventaris heeft te veel pagina''s.'
            }
            $nextUri = [Uri] $nextLink
            if (-not $nextUri.IsAbsoluteUri -or
                $nextUri.Scheme -ine 'https' -or
                $nextUri.Host -ine 'management.azure.com' -or
                -not $nextLink.StartsWith(
                    'https://management.azure.com/',
                    [StringComparison]::OrdinalIgnoreCase) -or
                -not $seenLinks.Add($nextLink)) {
                throw 'De ARM-paginering is onveilig of bevat een lus.'
            }
            $response = Invoke-RestMethod `
                -Method Get `
                -Uri $nextLink `
                -Headers @{ Authorization = "Bearer $($token.AccessToken)" }
            $values += @(
                Get-RiseObjectValue `
                    -InputObject $response `
                    -Name 'value' `
                    -Default @()
            )
            $nextLink = [string] (
                Get-RiseObjectValue `
                    -InputObject $response `
                    -Name 'nextLink' `
                    -Default '')
            $pageCount++
        }

        return [pscustomobject]@{
            Success = $true
            Items = @($values)
        }
    }
    catch {
        if (-not $AllowFailure) {
            throw 'De effectieve rechten konden niet worden gelezen.'
        }
        return [pscustomobject]@{
            Success = $false
            Items = @()
        }
    }
}

function Test-RiseActionAllowed {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RequiredAction,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Permissions
    )

    function Test-RiseActionPattern {
        param(
            [Parameter(Mandatory)]
            [string] $Pattern,

            [Parameter(Mandatory)]
            [string] $Action
        )

        $regex = '^' + (
            [Regex]::Escape($Pattern) -replace '\\\*', '.*'
        ) + '$'
        return [Regex]::IsMatch(
            $Action,
            $regex,
            [Text.RegularExpressions.RegexOptions]::IgnoreCase -bor
                [Text.RegularExpressions.RegexOptions]::CultureInvariant)
    }

    foreach ($permission in $Permissions) {
        $actions = @(
            Get-RiseObjectValue `
                -InputObject $permission `
                -Name 'actions' `
                -Default @()
        )
        $allows = @($actions | Where-Object {
            Test-RiseActionPattern `
                -Pattern ([string] $_) `
                -Action $RequiredAction
        }).Count -gt 0
        if (-not $allows) {
            continue
        }

        $notActions = @(
            Get-RiseObjectValue `
                -InputObject $permission `
                -Name 'notActions' `
                -Default @()
        )
        $denies = @($notActions | Where-Object {
            Test-RiseActionPattern `
                -Pattern ([string] $_) `
                -Action $RequiredAction
        }).Count -gt 0
        if (-not $denies) {
            return $true
        }
    }

    return $false
}

function Invoke-RiseGh {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]] $Arguments,

        [AllowNull()]
        [string] $InputText = $null,

        [switch] $AllowFailure
    )

    Assert-RiseCommandAvailable -Name 'gh'

    $rawOutput = @()
    $exitCode = 0
    $oldGhHost = [Environment]::GetEnvironmentVariable(
        'GH_HOST',
        [EnvironmentVariableTarget]::Process)
    try {
        [Environment]::SetEnvironmentVariable(
            'GH_HOST',
            'github.com',
            [EnvironmentVariableTarget]::Process)
        $previousErrorActionPreference = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            if ($null -ne $InputText) {
                $rawOutput = @(
                    $InputText | & gh @Arguments 2>&1
                )
            }
            else {
                $rawOutput = @(& gh @Arguments 2>&1)
            }
        }
        finally {
            $ErrorActionPreference =
                $previousErrorActionPreference
        }

        $exitCode = if ($null -eq $global:LASTEXITCODE) {
            0
        }
        else {
            [int] $global:LASTEXITCODE
        }
    }
    catch {
        $exitCode = 1
        $rawOutput = @()
    }
    finally {
        [Environment]::SetEnvironmentVariable(
            'GH_HOST',
            $oldGhHost,
            [EnvironmentVariableTarget]::Process)
    }

    $success = $exitCode -eq 0
    $streams = Split-RiseNativeOutput -Output $rawOutput
    $stdoutText = ($streams.StdOut | ForEach-Object {
        [string] $_
    }) -join [Environment]::NewLine
    $text = (@($streams.StdOut) + @($streams.StdErr) |
        ForEach-Object { [string] $_ }) -join
        [Environment]::NewLine
    $otherErrorStatus = $text -match
        '(?i)\b(?:HTTP\s*)?(?:401|403|429|5\d\d)\b|Forbidden|Unauthorized'
    $result = [pscustomobject]@{
        Success = $success
        ExitCode = $exitCode
        Output = if ($success) { $stdoutText.Trim() } else { '' }
        NotFound = -not $success -and
            -not $otherErrorStatus -and
            $text -match '(?i)\bHTTP 404\b'
        FailureText = if ($success) { '' } else { $text }
    }

    if (-not $success -and -not $AllowFailure) {
        throw 'Een gh-opdracht is mislukt. De inhoud van de fout is niet gelogd.'
    }

    return $result
}

function Invoke-RiseGhJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]] $Arguments,

        [AllowNull()]
        [string] $InputText = $null,

        [switch] $AllowFailure
    )

    $result = Invoke-RiseGh `
        -Arguments $Arguments `
        -InputText $InputText `
        -AllowFailure:$AllowFailure
    $data = $null
    if ($result.Success -and -not [string]::IsNullOrWhiteSpace($result.Output)) {
        $data = ConvertFrom-RiseJson -Json $result.Output
    }

    return [pscustomobject]@{
        Success = $result.Success
        ExitCode = $result.ExitCode
        Output = $result.Output
        Data = $data
        OutputPresent = -not [string]::IsNullOrWhiteSpace($result.Output)
        JsonKind = Get-RiseJsonKind -Json $result.Output
        NotFound = $result.NotFound
        FailureText = $result.FailureText
    }
}

function Invoke-RiseGraph {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Delete', 'Get')]
        [string] $Method,

        [Parameter(Mandatory)]
        [string] $Uri,

        [Parameter(Mandatory)]
        [string] $AccessToken
    )

    try {
        return Invoke-RestMethod `
            -Method $Method `
            -Uri $Uri `
            -Headers @{ Authorization = "Bearer $AccessToken" }
    }
    catch {
        throw 'De aanvraag aan Microsoft Graph is niet bevestigd. Het script kan de Entra-uitkomst niet veilig beoordelen.'
    }
}

function Read-RiseGraph {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Uri,

        [Parameter(Mandatory)]
        [string] $AccessToken
    )

    try {
        $data = Invoke-RestMethod `
            -Method Get `
            -Uri $Uri `
            -Headers @{ Authorization = "Bearer $AccessToken" }
        return New-RiseReadState -State Present -Data $data
    }
    catch {
        $status = $null
        if ($_.Exception.PSObject.Properties.Name -contains 'Response' -and
            $null -ne $_.Exception.Response) {
            $status = [int] $_.Exception.Response.StatusCode
        }
        $message = [string] $_.Exception.Message
        $missing = $status -eq 404 -or
            ($null -eq $status -and
                $message -match '(?i)\bRequest_ResourceNotFound\b')
        if ($missing) {
            return New-RiseReadState `
                -State Absent `
                -Reason 'Graph-object ontbreekt'
        }
        return New-RiseReadState `
            -State Unknown `
            -Reason 'Het antwoord van Microsoft Graph kon niet betrouwbaar worden gelezen. De Entra-controle kan hiermee niet worden afgerond.'
    }
}

function New-RisePlanItem {
    [CmdletBinding()]
    param(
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

        [string] $Fingerprint = ''
    )

    return [pscustomobject]@{
        Type = $Type
        Identifier = $Identifier
        Action = $Action
        Reason = $Reason
        Payload = $Payload
        Fingerprint = $Fingerprint
    }
}

function Get-RiseCanonicalPlanItems {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $PlanItems
    )

    return @(
        $PlanItems |
            Sort-Object `
                -Property Type, Identifier, Action, Reason `
                -CaseSensitive |
            ForEach-Object {
                [ordered]@{
                    type = [string] $_.Type
                    identifier = [string] $_.Identifier
                    action = [string] $_.Action
                    reason = [string] $_.Reason
                    fingerprint = [string] $_.Fingerprint
                }
            }
    )
}

function Get-RisePublicPlanItems {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $PlanItems
    )

    return @(
        $PlanItems |
            Sort-Object `
                -Property Type, Identifier, Action, Reason `
                -CaseSensitive |
            ForEach-Object {
                [ordered]@{
                    type = Protect-RiseText -Text ([string] $_.Type)
                    identifier = Protect-RiseText `
                        -Text ([string] $_.Identifier)
                    action = Protect-RiseText -Text ([string] $_.Action)
                    reason = Protect-RiseText -Text ([string] $_.Reason)
                    outcome = Protect-RiseText -Text ([string] (
                        Get-RiseObjectValue `
                            -InputObject $_ `
                            -Name 'Outcome' `
                            -Default ''
                    ))
                }
            }
    )
}

function Get-RisePlanDocument {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $PlanItems,

        [AllowNull()]
        [object] $Context = $null
    )

    $canonicalItems = @(Get-RiseCanonicalPlanItems -PlanItems $PlanItems)
    $document = [ordered]@{
        context = $Context
        items = $canonicalItems
    }
    $canonicalJson = ConvertTo-RiseCanonicalJson -Value $document
    $hash = Get-RiseSha256 -Text $canonicalJson

    return [pscustomobject]@{
        Items = $canonicalItems
        CanonicalJson = $canonicalJson
        Hash = $hash
    }
}

function Write-RisePlanFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $PlanItems,

        [Parameter(Mandatory)]
        [string] $PlanHash,

        [AllowNull()]
        [object] $Context = $null
    )

    $safePath = Assert-RiseNewPlanPath -Path $Path
    $publicContext = if ($null -eq $Context) {
        $null
    }
    else {
        $clone = ConvertTo-Json -InputObject $Context -Depth 20 |
            ConvertFrom-Json
        $target = $clone.PSObject.Properties['target']
        if ($null -ne $target -and $null -ne $target.Value) {
            foreach ($propertyName in @(
                'subscriptionId',
                'directoryTenantId'
            )) {
                $property = $target.Value.PSObject.Properties[$propertyName]
                if ($null -ne $property) {
                    $target.Value.PSObject.Properties.Remove($propertyName)
                }
            }
        }
        $cloneJson = ConvertTo-RiseCanonicalJson -Value $clone
        ConvertFrom-RiseJson -Json (Protect-RiseText -Text $cloneJson)
    }

    $document = [ordered]@{
        schemaVersion = 1
        sha256 = $PlanHash
        context = $publicContext
        items = @(Get-RisePublicPlanItems -PlanItems $PlanItems)
    }
    $json = ConvertTo-Json -InputObject $document -Depth 10
    $stream = [IO.File]::Open(
        $safePath,
        [IO.FileMode]::CreateNew,
        [IO.FileAccess]::Write,
        [IO.FileShare]::None)
    try {
        $writer = [IO.StreamWriter]::new(
            $stream,
            [Text.UTF8Encoding]::new($false))
        try {
            $writer.Write(
                $json.Replace("`r`n", "`n").Replace("`r", "`n"))
        }
        finally {
            $writer.Dispose()
        }
    }
    finally {
        if ($null -ne $stream -and $stream.CanWrite) {
            $stream.Dispose()
        }
    }
}

function Show-RisePlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $PlanItems,

        [Parameter(Mandatory)]
        [string] $PlanHash
    )

    $actionLabels = @{
        create = 'maken'
        update = 'bijwerken'
        delete = 'verwijderen'
        skip = 'overslaan'
        existing = 'staat al'
        show = 'tonen'
        block = 'blokkeren'
        set = 'instellen'
        register = 'registreren'
    }

    $rows = @(
        $PlanItems |
            Sort-Object Type, Identifier, Action, Reason -CaseSensitive |
            ForEach-Object {
                [pscustomobject]@{
                    Type = Protect-RiseText -Text ([string] $_.Type)
                    Item = Protect-RiseText -Text ([string] $_.Identifier)
                    Actie = if ($actionLabels.ContainsKey($_.Action)) {
                        $actionLabels[$_.Action]
                    }
                    else {
                        $_.Action
                    }
                    Reden = Protect-RiseText -Text ([string] $_.Reason)
                }
            }
    )

    $rows | Format-Table -AutoSize | Out-Host
    'Totalen per type:' | Out-Host
    $PlanItems |
        Group-Object -Property Type |
        Sort-Object Name -CaseSensitive |
        ForEach-Object {
            "  $($_.Name): $($_.Count)" | Out-Host
        }
    "Planhash: $(Protect-RiseText -Text $PlanHash)" | Out-Host
}

Export-ModuleMember -Function @(
    'Assert-RiseAllowedSubscription',
    'Assert-RiseCommandAvailable',
    'Assert-RiseExecutionParameters',
    'Assert-RiseLiveSubscription',
    'Assert-RiseExistingExternalFile',
    'Assert-RiseNewPlanPath',
    'Assert-RisePathOutsideRepository',
    'ConvertFrom-RiseJson',
    'ConvertTo-RiseCanonicalJson',
    'Get-RiseCanonicalPlanItems',
    'Get-RiseArmAccessToken',
    'Get-RiseDeterministicGuid',
    'Get-RiseFingerprint',
    'Get-RiseImageMaintenance',
    'Get-RiseStableGuid',
    'Get-RiseObjectValue',
    'Get-RiseObjectFingerprint',
    'Get-RisePlanDocument',
    'Get-RisePublicPlanItems',
    'Get-RiseRepositoryRoot',
    'Get-RiseManagedObjectNames',
    'Set-RiseErrorDetails',
    'Get-RiseSha256',
    'Get-RiseDeleteAfterUtc',
    'Get-RiseEffectivePermissions',
    'Invoke-RiseAz',
    'Invoke-RiseAzJson',
    'Assert-RiseNativeArguments',
    'New-RiseJsonArgument',
    'Remove-RiseJsonArgumentFiles',
    'Invoke-RiseGh',
    'Invoke-RiseGhJson',
    'Invoke-RiseGraph',
    'New-RiseReadState',
    'Read-RiseGraph',
    'New-RisePlanItem',
    'Protect-RiseText',
    'Show-RisePlan',
    'Test-RiseActionAllowed',
    'Test-RiseResourceGroupName',
    'Test-RiseJsonList',
    'Get-RiseJsonKind',
    'Assert-RiseGitHubRepository',
    'Write-RisePlanFile'
)
