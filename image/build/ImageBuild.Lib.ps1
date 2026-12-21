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
    $known = $true
    $measured = $BuildMinutes -gt 0
    $items = [System.Collections.Generic.List[object]]::new()
    if ($BuildStarted) {
        $minutes = if ($measured) { $BuildMinutes } else { [double] $script:AssumedBuildMinutes }
        $items.Add(@{ Role = 'build-VM'; Size = $BuildVmSize; Minutes = $minutes })
    }
    foreach ($vm in $TestVms) {
        $items.Add(@{ Role = 'test-VM'; Size = [string] $vm.Size; Minutes = [double] $vm.Minutes })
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
    }
    $basis = if ($vmCount -eq 0) { 'geen VM aangemaakt' } elseif ($BuildStarted -and -not $measured) { 'aanname: 2 uur voor de build-VM' } else { 'gemeten duur' }
    return [pscustomobject]@{
        VmCount = $vmCount
        Eur = [math]::Round($total, 2)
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
