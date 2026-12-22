Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'Invoke-AzSafe.ps1')

$script:ImageBuildImageRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$script:ImageBuildRepositoryRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$script:ConfigSchemaPath = Join-Path $script:ImageBuildImageRoot 'schemas\image-config.schema.json'

$script:TemplateName = 'it-rise'
$script:RunResourceGroupPrefix = 'rg-riseproof-image-'
$script:AibIdentityResourceGroup = 'rg-rise-aib-we'
$script:AibIdentityName = 'id-rise-aib'
$script:PayloadScriptRelativePath = 'image/build/vm/Install-Payload.ps1'
$script:AssumedBuildMinutes = 120

# Resource providers die een run nodig heeft (Learn). De eenmalige installatie registreert ze. De workflow leest
# alleen de staat (az provider show) en stopt als er een niet op Registered staat.
$script:RequiredResourceProviders = @(
    'Microsoft.VirtualMachineImages',
    'Microsoft.Compute',
    'Microsoft.KeyVault',
    'Microsoft.Storage',
    'Microsoft.Network',
    'Microsoft.ContainerInstance',
    'Microsoft.ManagedIdentity'
)

# Retailprijzen van 21 december 2026 voor West Europe, in euro per uur, met de Windows-meter (nota i5, ontwerp 7).
$script:VmHourlyPriceEur = @{
    'Standard_D4ds_v5' = 0.4157
    'Standard_D4s_v5' = 0.3774
}

# Het testnetwerk van een test-VM (NAT gateway en het openbare IP-adres van die gateway), in euro per uur. Bron: Retail Prices
# API, geraadpleegd op 22 december 2026. NAT Gateway, meter Standard Gateway, is Global en kost 0,0410 per uur. Standard IPv4
# Static Public IP in West Europe kost 0,0046 per uur. Dezelfde prijs geldt hier voor elke regio. De gegevensverwerking van de
# NAT gateway (0,0410 per GB) is niet meegerekend.
$script:NatGatewayHourlyEur = 0.0410
$script:PublicIpHourlyEur = 0.0046

# Een proef maakt hoogstens 20 VM's aan (AGENTS.md): de build-VM en de test-VM's van een run tellen mee.
$script:MaxVmsPerRun = 20

function Get-ImageRepositoryRoot {
    [CmdletBinding()]
    param()

    return $script:ImageBuildRepositoryRoot
}

function Get-OptionalProperty {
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

function Test-TextContainsGuid {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    if ([string]::IsNullOrEmpty($Text)) {
        return $false
    }
    return [regex]::IsMatch($Text, $script:GuidPattern) -or
        [regex]::IsMatch($Text, $script:BareGuidPattern)
}

function Test-JsonAgainstSchema {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Json,

        [Parameter(Mandatory)]
        [string] $SchemaFile
    )

    $errors = @()
    $valid = [bool] (Test-Json -Json $Json -SchemaFile $SchemaFile `
            -ErrorAction SilentlyContinue -ErrorVariable errors)
    return [pscustomobject]@{
        Valid = $valid
        Errors = @($errors | ForEach-Object { $_.Exception.Message })
    }
}

function Resolve-ImageConfigPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        [string] $RepositoryRoot = $script:ImageBuildRepositoryRoot
    )

    if ([string]::IsNullOrWhiteSpace($Path) -or [IO.Path]::IsPathRooted($Path) -or $Path -match '[\x00-\x1f]') {
        throw 'Het pad van de configuratie moet relatief zijn aan de repository, bijvoorbeeld image/config/rise-test.json.'
    }
    $configRoot = [IO.Path]::GetFullPath((Join-Path $RepositoryRoot 'image\config'))
    $full = [IO.Path]::GetFullPath((Join-Path $RepositoryRoot $Path))
    $prefix = $configRoot + [IO.Path]::DirectorySeparatorChar
    if (-not $full.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'De configuratie moet in image/config staan.'
    }
    if ([IO.Path]::GetExtension($full) -ne '.json') {
        throw 'De configuratie is een .json-bestand.'
    }
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
        throw "De configuratie bestaat niet: $Path"
    }
    return $full
}

function Assert-ImageConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ConfigText,

        [string] $RepositoryRoot = $script:ImageBuildRepositoryRoot,

        [switch] $CheckPacks
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    $schema = Test-JsonAgainstSchema -Json $ConfigText -SchemaFile $script:ConfigSchemaPath
    if (-not $schema.Valid) {
        $detail = if ($schema.Errors.Count -gt 0) { ' ' + $schema.Errors[0] } else { '' }
        throw "De configuratie volgt het schema niet.$detail"
    }
    if (Test-TextContainsGuid -Text $ConfigText) {
        $problems.Add('De configuratie bevat een GUID. Een configuratie noemt alleen namen, geen ID''s.')
    }
    $config = $ConfigText | ConvertFrom-Json

    if ($config.windows.version -notmatch '^(latest|[0-9]+\.[0-9]+\.[0-9]+)$') {
        $problems.Add('windows.version is latest of een versie in de vorm 26200.1234.5678.')
    }
    if ($config.buildVm.size -notmatch '^Standard_[A-Za-z0-9_]+$') {
        $problems.Add('buildVm.size is een VM-maat zoals Standard_D4ds_v5.')
    }

    $names = @($config.galleries | ForEach-Object { $_.name.ToLowerInvariant() })
    if (@($names | Select-Object -Unique).Count -ne $names.Count) {
        $problems.Add('Elke gallery heeft een eigen naam.')
    }
    foreach ($gallery in $config.galleries) {
        $regions = @($gallery.targetRegions | ForEach-Object { $_.name })
        if ($regions -notcontains $gallery.location) {
            $problems.Add("Gallery $($gallery.name): de regio van de gallery ($($gallery.location)) moet in targetRegions staan.")
        }
        if (@($regions | Select-Object -Unique).Count -ne $regions.Count) {
            $problems.Add("Gallery $($gallery.name): een regio staat dubbel in targetRegions.")
        }
    }

    $postBuild = Get-OptionalProperty -InputObject $config -Name 'postBuild'
    if ($null -ne $postBuild) {
        foreach ($galleryName in @(Get-OptionalProperty -InputObject $postBuild -Name 'galleries' -Default @())) {
            if ($names -notcontains ([string] $galleryName).ToLowerInvariant()) {
                $problems.Add("postBuild.galleries noemt gallery '$galleryName', maar die staat niet in galleries.")
            }
        }
        $startPage = [string] (Get-OptionalProperty -InputObject $postBuild -Name 'startPage' -Default '')
        if ($startPage) {
            $startHost = ([uri] $startPage).Host
            $sites = @(Get-OptionalProperty -InputObject (Get-OptionalProperty -InputObject $config -Name 'edge') -Name 'allowedSites' -Default @())
            if ($sites -notcontains $startHost) {
                $problems.Add("postBuild.startPage: de host '$startHost' staat niet in edge.allowedSites. Het profiel van de test-VM zou ongeldig zijn.")
            }
        }
    }

    $network = $config.network
    if ($network.mode -eq 'own') {
        foreach ($field in 'resourceGroup', 'virtualNetwork', 'buildSubnet', 'containerInstanceSubnet') {
            $value = Get-OptionalProperty -InputObject $network -Name $field
            if ([string]::IsNullOrWhiteSpace([string] $value)) {
                $problems.Add("network.$field is verplicht bij mode own.")
            }
            elseif ($value -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,79}$') {
                $problems.Add("network.$field bevat tekens die Azure niet toestaat in een naam.")
            }
        }
        $build = Get-OptionalProperty -InputObject $network -Name 'buildSubnet'
        $aci = Get-OptionalProperty -InputObject $network -Name 'containerInstanceSubnet'
        if ($build -and $build -ieq $aci) {
            $problems.Add('De subnets voor de build-VM en de Container Instance zijn verschillende subnets.')
        }
    }

    if ($CheckPacks) {
        foreach ($pack in $config.packs) {
            $packJson = Join-Path $RepositoryRoot "image\packs\$pack\pack.json"
            if (-not (Test-Path -LiteralPath $packJson -PathType Leaf)) {
                $problems.Add("Pakket $pack staat in de configuratie maar image/packs/$pack/pack.json bestaat niet.")
            }
        }
    }

    if ($problems.Count -gt 0) {
        throw ("De configuratie is niet geldig:`n" + (($problems | ForEach-Object { "- $_" }) -join "`n"))
    }
}

function Read-ImageConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        [string] $RepositoryRoot = $script:ImageBuildRepositoryRoot,

        [switch] $CheckPacks
    )

    $full = Resolve-ImageConfigPath -Path $Path -RepositoryRoot $RepositoryRoot
    $text = Get-Content -LiteralPath $full -Raw
    Assert-ImageConfig -ConfigText $text -RepositoryRoot $RepositoryRoot -CheckPacks:$CheckPacks
    return ($text | ConvertFrom-Json)
}

function Get-BytesSha256Hex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [byte[]] $Bytes
    )

    $hash = [Security.Cryptography.SHA256]::HashData($Bytes)
    return [Convert]::ToHexString($hash).ToLowerInvariant()
}

function ConvertTo-LfBytes {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [byte[]] $Bytes
    )

    $latin1 = [Text.Encoding]::Latin1
    return $latin1.GetBytes($latin1.GetString($Bytes).Replace("`r`n", "`n"))
}

function Get-FileSha256Lf {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $bytes = [IO.File]::ReadAllBytes($Path)
    return Get-BytesSha256Hex -Bytes (ConvertTo-LfBytes -Bytes $bytes)
}

function Get-RawGitHubUrl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Repository,

        [Parameter(Mandatory)]
        [string] $CommitSha,

        [Parameter(Mandatory)]
        [string] $RelativePath
    )

    if ($Repository -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') {
        throw 'De repository heeft de vorm eigenaar/naam.'
    }
    if ($CommitSha -notmatch '^[0-9a-f]{40}$') {
        throw 'Een build gebruikt een volledige commit-SHA van 40 tekens, nooit een branchnaam.'
    }
    if ($RelativePath -notmatch '^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$' -or $RelativePath -match '(^|/)\.\.?(/|$)') {
        throw "Ongeldig pad in de repository: $RelativePath"
    }
    return "https://raw.githubusercontent.com/$Repository/$CommitSha/$RelativePath"
}

function Get-RunResourceGroupName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RunId,

        [int] $RunAttempt = 1
    )

    if ($RunId -notmatch '^[0-9]{1,20}$') {
        throw 'Het run-ID bestaat alleen uit cijfers.'
    }
    $name = $script:RunResourceGroupPrefix + $RunId
    if ($RunAttempt -gt 1) {
        $name += "-$RunAttempt"
    }
    return $name
}

function Get-NextImageVersion {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [string[]] $ExistingVersions = @(),

        [Parameter(Mandatory)]
        [datetime] $Now
    )

    $utc = $Now.ToUniversalTime()
    $highest = [int64] 0
    foreach ($version in $ExistingVersions) {
        if ($version -match '^([0-9]+)\.([0-9]+)\.([0-9]+)$' -and
            [int64] $Matches[1] -eq $utc.Year -and
            [int64] $Matches[2] -eq $utc.Month -and
            [int64] $Matches[3] -gt $highest) {
            $highest = [int64] $Matches[3]
        }
    }
    return ('{0}.{1}.{2}' -f $utc.Year, $utc.Month, ($highest + 1))
}

function Get-VersionFromArtifactId {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $ArtifactId
    )

    if ($ArtifactId -match '/galleries/([^/]+)/images/([^/]+)/versions/([0-9]+\.[0-9]+\.[0-9]+)$') {
        return [pscustomobject]@{
            Gallery = $Matches[1]
            ImageDefinition = $Matches[2]
            Version = $Matches[3]
        }
    }
    return $null
}

function Read-PostPackStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RepositoryRoot,

        [Parameter(Mandatory)]
        [string] $Repository,

        [Parameter(Mandatory)]
        [string] $CommitSha,

        [string] $Path = 'image/build/post-pack-steps.json'
    )

    $file = Join-Path $RepositoryRoot $Path
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
        return @()
    }
    $data = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
    if ((Get-OptionalProperty -InputObject $data -Name 'schemaVersion') -ne 1) {
        throw "$Path heeft een onbekende schemaVersion."
    }
    $steps = @(Get-OptionalProperty -InputObject $data -Name 'steps' -Default @())
    $result = [System.Collections.Generic.List[object]]::new()
    foreach ($step in $steps) {
        $name = [string] (Get-OptionalProperty -InputObject $step -Name 'name' -Default '')
        $scriptPath = [string] (Get-OptionalProperty -InputObject $step -Name 'path' -Default '')
        if ($name -notmatch '^[a-z0-9][a-z0-9-]{0,62}$') {
            throw "Een stap in $Path heeft een ongeldige naam: $name"
        }
        if ($scriptPath -notmatch '^image/[A-Za-z0-9._/-]+\.ps1$' -or $scriptPath -match '(^|/)\.\.?(/|$)') {
            throw "Stap ${name}: het script staat onder image/ en heet *.ps1."
        }
        $full = Join-Path $RepositoryRoot $scriptPath
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
            throw "Stap ${name}: het script bestaat niet: $scriptPath"
        }
        foreach ($byte in [IO.File]::ReadAllBytes($full)) {
            if ($byte -gt 127) {
                throw "Stap ${name}: een script voor de VM bevat alleen ASCII."
            }
        }
        $result.Add([pscustomobject]@{
                name = $name
                scriptUri = Get-RawGitHubUrl -Repository $Repository -CommitSha $CommitSha -RelativePath $scriptPath
                sha256Checksum = Get-FileSha256Lf -Path $full
            })
    }
    return @($result)
}

function ConvertTo-DeploymentParameterFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Parameters
    )

    $wrapped = [ordered]@{}
    foreach ($key in $Parameters.Keys) {
        $wrapped[$key] = [ordered]@{ value = $Parameters[$key] }
    }
    $document = [ordered]@{
        '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
        contentVersion = '1.0.0.0'
        parameters = $wrapped
    }
    return ($document | ConvertTo-Json -Depth 20)
}

function New-ImageBuildParameters {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Config,

        [Parameter(Mandatory)]
        [string] $RunId,

        [int] $RunAttempt = 1,

        [Parameter(Mandatory)]
        [string] $Repository,

        [Parameter(Mandatory)]
        [string] $CommitSha,

        [Parameter(Mandatory)]
        [string] $ImageVersion,

        [Parameter(Mandatory)]
        [string] $ManifestJson,

        [Parameter(Mandatory)]
        [string] $PayloadScriptSha256,

        [AllowEmptyCollection()]
        [object[]] $PostPackSteps = @(),

        [Parameter(Mandatory)]
        [datetime] $Now,

        [string[]] $DiskControllerTypes = @('SCSI'),

        [bool] $ExcludeFromLatest = $true,

        [int] $DeleteAfterHours = 8
    )

    if ($Repository -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') {
        throw 'De repository heeft de vorm eigenaar/naam.'
    }
    if ($CommitSha -notmatch '^[0-9a-f]{40}$') {
        throw 'Een build gebruikt een volledige commit-SHA van 40 tekens.'
    }
    if ($ImageVersion -notmatch '^[0-9]{4}\.[0-9]{1,2}\.[0-9]+$') {
        throw 'De imageversie heeft de vorm jjjj.m.n.'
    }
    if ($PayloadScriptSha256 -notmatch '^[0-9a-f]{64}$') {
        throw 'De SHA-256 van het script voor de VM bestaat uit 64 kleine hexadecimale tekens.'
    }
    foreach ($type in $DiskControllerTypes) {
        if ($type -notin 'SCSI', 'NVMe') {
            throw "Onbekende schijfcontroller: $type. Toegestaan zijn SCSI en NVMe."
        }
    }
    if ($DiskControllerTypes -notcontains 'SCSI') {
        throw 'SCSI hoort altijd bij de schijfcontrollers.'
    }
    foreach ($pack in $Config.packs) {
        if ($pack -notmatch '^[a-z][a-z0-9-]{1,38}[a-z0-9]$') {
            throw "Ongeldige pakketnaam: $pack"
        }
    }

    $utc = $Now.ToUniversalTime()
    $created = $utc.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
    $deleteAfter = $utc.AddHours($DeleteAfterHours).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
    $runResourceGroup = Get-RunResourceGroupName -RunId $RunId -RunAttempt $RunAttempt

    $projectTags = [ordered]@{ 'rise-owner' = 'rise'; workload = 'rise' }
    $runGroupTags = [ordered]@{
        'rise-owner' = 'rise'
        workload = 'rise'
        'rise-run' = $RunId
        'rise-created-utc' = $created
        'delete-after' = $deleteAfter
    }
    $managedTags = [ordered]@{
        'rise-owner' = 'rise'
        workload = 'rise'
        'rise-run' = $RunId
        'rise-created-utc' = $created
    }
    $artifactTags = [ordered]@{
        'rise-owner' = 'rise'
        workload = 'rise'
        'rise-commit' = $CommitSha
        'rise-image-version' = $ImageVersion
        'rise-windows' = ('{0}/{1}/{2}' -f $Config.windows.publisher, $Config.windows.offer, $Config.windows.sku)
    }

    $primary = $Config.galleries[0]
    $galleryParameters = [System.Collections.Generic.List[object]]::new()
    $templateGalleries = [System.Collections.Generic.List[object]]::new()
    foreach ($gallery in $Config.galleries) {
        $parameters = [ordered]@{
            location = $gallery.location
            galleryName = $gallery.name
            imageDefinitionName = $Config.imageDefinition
            imageSku = $Config.windows.sku
            diskControllerTypes = @($DiskControllerTypes)
            tags = $projectTags
        }
        $galleryParameters.Add([pscustomobject]@{
                Name = $gallery.name
                ResourceGroup = $gallery.resourceGroup
                Parameters = $parameters
            })
        $templateGalleries.Add([ordered]@{
                name = $gallery.name
                resourceGroup = $gallery.resourceGroup
                targetRegions = @($gallery.targetRegions | ForEach-Object {
                        [ordered]@{ name = $_.name; replicaCount = [int] $_.replicaCount }
                    })
            })
    }

    $network = $null
    if ($Config.network.mode -eq 'own') {
        $network = [pscustomobject]@{
            ResourceGroup = $Config.network.resourceGroup
            Parameters = [ordered]@{
                location = $primary.location
                virtualNetworkName = $Config.network.virtualNetwork
                buildSubnetName = $Config.network.buildSubnet
                containerInstanceSubnetName = $Config.network.containerInstanceSubnet
                tags = $projectTags
            }
        }
    }

    $manifestBytes = [Text.Encoding]::UTF8.GetBytes($ManifestJson)
    $template = [ordered]@{
        location = $primary.location
        templateName = $script:TemplateName
        tags = $projectTags
        managedResourceTags = $managedTags
        aibIdentityResourceGroup = $script:AibIdentityResourceGroup
        aibIdentityName = $script:AibIdentityName
        sourcePublisher = $Config.windows.publisher
        sourceOffer = $Config.windows.offer
        sourceSku = $Config.windows.sku
        sourceVersion = $Config.windows.version
        vmSize = $Config.buildVm.size
        osDiskSizeGB = [int] (Get-OptionalProperty -InputObject $Config.buildVm -Name 'osDiskSizeGB' -Default 0)
        buildTimeoutInMinutes = [int] (Get-OptionalProperty -InputObject $Config.buildVm -Name 'buildTimeoutMinutes' -Default 240)
        networkMode = $Config.network.mode
        imageDefinitionName = $Config.imageDefinition
        imageVersion = $ImageVersion
        galleries = @($templateGalleries)
        excludeFromLatest = $ExcludeFromLatest
        artifactTags = $artifactTags
        repository = $Repository
        commitSha = $CommitSha
        payloadScriptUri = Get-RawGitHubUrl -Repository $Repository -CommitSha $CommitSha -RelativePath $script:PayloadScriptRelativePath
        payloadScriptSha256 = $PayloadScriptSha256
        manifestBase64 = [Convert]::ToBase64String($manifestBytes)
        manifestSha256 = Get-BytesSha256Hex -Bytes $manifestBytes
        packs = @($Config.packs)
        postPackSteps = @($PostPackSteps)
    }
    if ($Config.network.mode -eq 'own') {
        $template['networkResourceGroup'] = $Config.network.resourceGroup
        $template['virtualNetworkName'] = $Config.network.virtualNetwork
        $template['buildSubnetName'] = $Config.network.buildSubnet
        $template['containerInstanceSubnetName'] = $Config.network.containerInstanceSubnet
    }

    return [pscustomobject]@{
        RunResourceGroup = $runResourceGroup
        RunResourceGroupTags = $runGroupTags
        TemplateName = $script:TemplateName
        Location = $primary.location
        ImageVersion = $ImageVersion
        Network = $network
        Galleries = @($galleryParameters)
        Template = $template
    }
}

# --- De teststap na de build (sectie postBuild van de configuratie) ---

# De sectie appControl komt van een andere bijdrage. Staat ze er niet, dan geldt audit.
function Get-AppControlMode {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Config
    )

    $section = Get-OptionalProperty -InputObject $Config -Name 'appControl'
    $mode = Get-OptionalProperty -InputObject $section -Name 'mode'
    if ($null -eq $mode -or [string]::IsNullOrWhiteSpace([string] $mode)) {
        return [pscustomobject]@{ Mode = 'audit'; FromConfig = $false }
    }
    if ($mode -cnotin 'audit', 'enforced') {
        throw "appControl.mode is audit of enforced, niet '$mode'."
    }
    return [pscustomobject]@{ Mode = [string] $mode; FromConfig = $true }
}

function Get-PostBuildSettings {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Config
    )

    $section = Get-OptionalProperty -InputObject $Config -Name 'postBuild'
    $galleries = @(Get-OptionalProperty -InputObject $section -Name 'galleries' -Default @())
    if ($galleries.Count -eq 0) {
        $galleries = @($Config.galleries[0].name)
    }
    return [pscustomobject]@{
        Enabled = (Get-OptionalProperty -InputObject $section -Name 'enabled' -Default $false) -eq $true
        Galleries = @($galleries | ForEach-Object { [string] $_ })
        VmSize = [string] (Get-OptionalProperty -InputObject $section -Name 'vmSize' -Default 'Standard_D4s_v5')
        FirstBootTimeoutMinutes = [int] (Get-OptionalProperty -InputObject $section -Name 'firstBootTimeoutMinutes' -Default 30)
        EntraJoin = (Get-OptionalProperty -InputObject $section -Name 'entraJoin' -Default $true) -ne $false
        StartPage = [string] (Get-OptionalProperty -InputObject $section -Name 'startPage' -Default '')
    }
}

# Een harde grens: de build-VM en de test-VM's van een run samen blijven binnen het maximum van een proef.
function Assert-VmBudget {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [int] $TestVmCount,

        [int] $BuildVmCount = 1,

        [int] $Limit = $script:MaxVmsPerRun
    )

    $planned = $BuildVmCount + $TestVmCount
    if ($planned -gt $Limit) {
        throw "Deze run zou $planned VM's aanmaken ($BuildVmCount build-VM en $TestVmCount test-VM's). Een proef maakt hoogstens $Limit VM's aan."
    }
    return $planned
}

# Het testprofiel komt uit de configuratie: de pakketten, de id's van hun startbestanden en de sites van Edge.
function New-PostBuildProfile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Config,

        [string] $RepositoryRoot = $script:ImageBuildRepositoryRoot
    )

    $settings = Get-PostBuildSettings -Config $Config
    $apps = [System.Collections.Generic.List[string]]::new()
    foreach ($pack in $Config.packs) {
        $packFile = Join-Path $RepositoryRoot "image\packs\$pack\pack.json"
        if (-not (Test-Path -LiteralPath $packFile -PathType Leaf)) {
            throw "Pakket $pack heeft geen pack.json, dus er is geen testprofiel te maken."
        }
        $description = Get-Content -LiteralPath $packFile -Raw | ConvertFrom-Json
        foreach ($start in @(Get-OptionalProperty -InputObject $description -Name 'startFiles' -Default @())) {
            $id = [string] (Get-OptionalProperty -InputObject $start -Name 'id' -Default '')
            if ($id -and -not $apps.Contains($id)) {
                $apps.Add($id)
            }
        }
    }
    $profile = [ordered]@{
        schemaVersion = 1
        profileId = 'posttest'
        packs = @($Config.packs)
        apps = @($apps)
        sites = @(Get-OptionalProperty -InputObject (Get-OptionalProperty -InputObject $Config -Name 'edge') -Name 'allowedSites' -Default @())
    }
    if ($settings.StartPage) {
        $profile['startPage'] = $settings.StartPage
    }
    $json = ConvertTo-Json -InputObject $profile -Depth 5 -Compress
    $check = Test-JsonAgainstSchema -Json $json -SchemaFile (Join-Path $script:ImageBuildImageRoot 'schemas\profile.schema.json')
    if (-not $check.Valid) {
        throw "Het testprofiel volgt profile.schema.json niet. $(@($check.Errors)[0])"
    }
    return [pscustomobject]@{ Profile = $profile; Json = $json }
}

# Een willekeurig wachtwoord met kleine letters, hoofdletters, cijfers en een van - _ . (drie van de vier soorten is de eis van Azure).
function New-TestVmPassword {
    [CmdletBinding()]
    param(
        [ValidateRange(16, 120)]
        [int] $Length = 32
    )

    $classes = @('ABCDEFGHJKLMNPQRSTUVWXYZ', 'abcdefghijkmnopqrstuvwxyz', '23456789', '-_.')
    $all = -join $classes
    $random = [System.Security.Cryptography.RandomNumberGenerator]
    $chars = [System.Collections.Generic.List[char]]::new()
    foreach ($class in $classes) {
        $chars.Add($class[$random::GetInt32($class.Length)])
    }
    while ($chars.Count -lt $Length) {
        $chars.Add($all[$random::GetInt32($all.Length)])
    }
    for ($i = $chars.Count - 1; $i -gt 0; $i--) {
        $j = $random::GetInt32($i + 1)
        $swap = $chars[$i]
        $chars[$i] = $chars[$j]
        $chars[$j] = $swap
    }
    return -join $chars
}

# Eén test-VM per gallery uit postBuild.galleries, in de eerste doelregio van die gallery.
function Get-TestVmPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Config,

        [Parameter(Mandatory)]
        [object] $Settings
    )

    $plans = [System.Collections.Generic.List[object]]::new()
    $index = 0
    foreach ($name in $Settings.Galleries) {
        $index++
        $gallery = @($Config.galleries | Where-Object { $_.name -ieq $name }) | Select-Object -First 1
        if ($null -eq $gallery) {
            throw "postBuild.galleries noemt gallery '$name', maar die staat niet in galleries."
        }
        $plans.Add([pscustomobject]@{
                Index = $index
                Gallery = [string] $gallery.name
                GalleryResourceGroup = [string] $gallery.resourceGroup
                Region = [string] @($gallery.targetRegions)[0].name
                VmName = "vm-risetest-$index"
                ComputerName = "risetest$index"
                NetworkName = "vnet-risetest-$index"
            })
    }
    return @($plans)
}

# De parameters voor test-vm.bicep. Fase Vm maakt het netwerk en de VM, fase Entra zet de extensie voor de join.
# Er staan geen ID's in: de resource-ID van de imageversie bouwt het Bicep-bestand zelf.
function New-TestVmParameters {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Plan,

        [Parameter(Mandatory)]
        [object] $Settings,

        [Parameter(Mandatory)]
        [string] $ImageDefinitionName,

        [Parameter(Mandatory)]
        [string] $ImageVersion,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Tags,

        [Parameter(Mandatory)]
        [string] $ProfileJson,

        [AllowEmptyString()]
        [string] $AdminPassword = '',

        [ValidateSet('Vm', 'Entra')]
        [string] $Phase = 'Vm'
    )

    if ($ImageVersion -notmatch '^[0-9]{4}\.[0-9]{1,2}\.[0-9]+$') {
        throw 'De test-VM gebruikt een exacte imageversie in de vorm jjjj.m.n, nooit latest.'
    }
    $parameters = [ordered]@{
        location = $Plan.Region
        tags = $Tags
        vmName = $Plan.VmName
        computerName = $Plan.ComputerName
        vmSize = $Settings.VmSize
        networkName = $Plan.NetworkName
        galleryResourceGroup = $Plan.GalleryResourceGroup
        galleryName = $Plan.Gallery
        imageDefinitionName = $ImageDefinitionName
        imageVersion = $ImageVersion
        deployVm = ($Phase -eq 'Vm')
        joinEntra = ($Phase -eq 'Entra')
    }
    if ($Phase -eq 'Vm') {
        if ([string]::IsNullOrEmpty($AdminPassword)) {
            throw 'Zonder beheerderswachtwoord maakt de pipeline geen test-VM.'
        }
        $parameters['adminPassword'] = $AdminPassword
        $parameters['profileJson'] = $ProfileJson
    }
    return $parameters
}

function Get-RunCostEstimate {
    [CmdletBinding()]
    param(
        [bool] $BuildStarted = $true,

        [string] $BuildVmSize,

        [double] $BuildMinutes = 0,

        [object[]] $TestVms = @()
    )

    $notes = [System.Collections.Generic.List[string]]::new()
    $vmCount = 0
    $total = [double] 0
    $networkTotal = [double] 0
    $known = $true
    $measured = $BuildMinutes -gt 0
    $items = [System.Collections.Generic.List[object]]::new()
    if ($BuildStarted) {
        $minutes = if ($measured) { $BuildMinutes } else { [double] $script:AssumedBuildMinutes }
        $items.Add(@{ Role = 'build-VM'; Size = $BuildVmSize; Minutes = $minutes; NetworkMinutes = [double] 0 })
    }
    foreach ($vm in $TestVms) {
        $vmMinutes = [double] (Get-OptionalProperty -InputObject $vm -Name 'Minutes' -Default 0)
        $networkMinutes = [double] (Get-OptionalProperty -InputObject $vm -Name 'NetworkMinutes' -Default $vmMinutes)
        $items.Add(@{ Role = 'test-VM'; Size = [string] (Get-OptionalProperty -InputObject $vm -Name 'Size' -Default ''); Minutes = $vmMinutes; NetworkMinutes = $networkMinutes })
    }
    foreach ($item in $items) {
        $vmCount++
        if ($script:VmHourlyPriceEur.ContainsKey([string] $item.Size)) {
            $total += $script:VmHourlyPriceEur[[string] $item.Size] * ($item.Minutes / 60.0)
        }
        else {
            $known = $false
            $notes.Add("De prijs van $($item.Size) is niet bekend; de kosten van de $($item.Role) staan niet in het totaal.")
        }
        $networkTotal += ($script:NatGatewayHourlyEur + $script:PublicIpHourlyEur) * ($item.NetworkMinutes / 60.0)
    }
    $basis = if ($vmCount -eq 0) { 'geen VM aangemaakt' } elseif ($BuildStarted -and -not $measured) { 'aanname: 2 uur voor de build-VM' } else { 'gemeten duur' }
    return [pscustomobject]@{
        VmCount = $vmCount
        Eur = [math]::Round($total + $networkTotal, 2)
        VmEur = [math]::Round($total, 2)
        NetworkEur = [math]::Round($networkTotal, 2)
        PriceComplete = $known
        Basis = $basis
        Notes = @($notes)
    }
}

function Add-StepSummary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [string[]] $Line
    )

    $text = ConvertTo-SafeText -Text ($Line -join "`n")
    Write-Host $text
    if ($env:GITHUB_STEP_SUMMARY) {
        Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $text -Encoding utf8
    }
}

function Invoke-WithPolling {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [scriptblock] $Probe,

        [object[]] $ProbeArgument = @(),

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds,

        [int] $IntervalSeconds = 30,

        [scriptblock] $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds },

        [scriptblock] $Clock = { [DateTime]::UtcNow }
    )

    $start = & $Clock
    while ($true) {
        $answer = & $Probe @ProbeArgument
        if ($answer.Done) {
            return [pscustomobject]@{
                TimedOut = $false
                Value = $answer.Value
                WaitedSeconds = [int] ((& $Clock) - $start).TotalSeconds
            }
        }
        $elapsed = ((& $Clock) - $start).TotalSeconds
        if ($elapsed + $IntervalSeconds -gt $TimeoutSeconds) {
            return [pscustomobject]@{
                TimedOut = $true
                Value = $answer.Value
                WaitedSeconds = [int] $elapsed
            }
        }
        & $Sleep $IntervalSeconds
    }
}
