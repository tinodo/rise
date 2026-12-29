Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Get-ImageRoot) 'build\ImageBuild.Lib.ps1')

$imageRoot = Get-ImageRoot
$repositoryRoot = Get-RepositoryRoot
$bicepDirectory = Join-Path $imageRoot 'bicep'
$sha = ('a' * 40)
$now = [datetime]::Parse('2026-12-21T20:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal)

function Get-BicepParameter {
    param([Parameter(Mandatory)] [string] $Path)

    $result = @{}
    foreach ($line in (Get-Content -LiteralPath $Path)) {
        if ($line -match '^param\s+([A-Za-z0-9_]+)\s+[A-Za-z]+(\s*=\s*.*)?$') {
            $result[$Matches[1]] = [bool] $Matches[2]
        }
    }
    return $result
}

function New-TestParameterSet {
    param([object] $Config, [int] $RunAttempt = 1, [string[]] $DiskControllers = @(), [object[]] $PostPackSteps = @())

    if ($null -eq $Config) {
        $Config = Read-ImageConfig -Path 'image/config/rise-test-aib.json'
    }
    # De schijfcontrollers van de definitie komen uit de configuratie (diskControllers).
    if (@($DiskControllers).Count -gt 0) {
        $Config | Add-Member -NotePropertyName diskControllers -NotePropertyValue @($DiskControllers) -Force
    }
    $manifest = '{"schemaVersion":1,"commit":"' + $sha + '","generatedUtc":"2026-12-21T20:00:00Z","files":[]}'
    return New-ImageBuildParameters -Config $Config -RunId '1234567890' -RunAttempt $RunAttempt -Repository 'tinodo/rise' `
        -CommitSha $sha -ImageVersion '2026.12.2' -ManifestJson $manifest -PayloadScriptSha256 ('b' * 64) -Now $now `
        -PostPackSteps $PostPackSteps
}

Invoke-ImageTest -Name 'Bicep: elk bestand compileert met bicep build' -Action {
    $bicep = Get-Command bicep -ErrorAction SilentlyContinue
    $files = @(Get-ChildItem -LiteralPath $bicepDirectory -Filter '*.bicep' -File)
    Assert-True ($files.Count -eq 5) 'vijf Bicep-bestanden: gallery, build-network, image-template, build-vm en test-vm'
    if ($null -eq $bicep) {
        'SKIP: bicep ontbreekt op deze machine. De test draait wel in CI (Bicep staat op de runner).' | Out-Host
        return
    }
    foreach ($file in $files) {
        $output = @(& $bicep.Source build $file.FullName --stdout 2>&1 | ForEach-Object { $_.ToString() })
        $exit = $LASTEXITCODE
        $diagnostics = @($output | Where-Object { $_ -match '\) : (Error|Warning) ' })
        foreach ($line in $diagnostics) {
            ('bicep ' + $file.Name + ': ' + ($line -replace [regex]::Escape($bicepDirectory + '\'), '')) | Out-Host
        }
        $errors = @($diagnostics | Where-Object { $_ -match '\) : Error ' })
        Assert-True ($exit -eq 0 -and $errors.Count -eq 0) "bicep build slaagt voor $($file.Name)"
    }
    "Bicep $(@(& $bicep.Source --version) -join ' ') heeft $($files.Count) bestanden gecompileerd." | Out-Host
}

Invoke-ImageTest -Name 'Bicep: de gegenereerde parameters passen bij de parameters van de bestanden' -Action {
    $set = New-TestParameterSet
    $template = Get-BicepParameter -Path (Join-Path $bicepDirectory 'image-template.bicep')
    $gallery = Get-BicepParameter -Path (Join-Path $bicepDirectory 'gallery.bicep')
    $network = Get-BicepParameter -Path (Join-Path $bicepDirectory 'build-network.bicep')
    $testVm = Get-BicepParameter -Path (Join-Path $bicepDirectory 'test-vm.bicep')
    $buildVm = Get-BicepParameter -Path (Join-Path $bicepDirectory 'build-vm.bicep')
    Assert-True ($template.Count -ge 20) 'de parameters van het sjabloon zijn gelezen'

    $config = Read-ImageConfig -Path 'image/config/rise-test-aib.json'
    $settings = Get-PostBuildSettings -Config $config
    $plan = @(Get-TestVmPlan -Config $config -Settings $settings -RunId '1234567890' -RunAttempt 1)[0]
    $sample = 'Voorbeeld' + '-wachtwoord-1'
    $vmArguments = @{
        Plan = $plan; Settings = $settings; ImageDefinitionName = $config.imageDefinition; ImageVersion = '2026.12.2'
        Tags = $set.RunResourceGroupTags; ProfileJson = '{}'; AdminPassword = $sample
    }
    $buildVmKeys = @((New-BuildVmParameters -Config $config -Tags $set.RunResourceGroupTags -SourceVersion '26200.1.1' -AdminPassword $sample).Keys)
    $pairs = @(
        @{ Name = 'sjabloon'; Declared = $template; Supplied = @($set.Template.Keys) },
        @{ Name = 'gallery'; Declared = $gallery; Supplied = @($set.Galleries[0].Parameters.Keys) },
        @{ Name = 'netwerk'; Declared = $network; Supplied = @($set.Network.Parameters.Keys) },
        @{ Name = 'bouw-VM'; Declared = $buildVm; Supplied = $buildVmKeys },
        @{ Name = 'test-VM (fase VM)'; Declared = $testVm; Supplied = @((New-TestVmParameters @vmArguments -Phase Vm).Keys) },
        @{ Name = 'test-VM (fase Entra)'; Declared = $testVm; Supplied = @((New-TestVmParameters @vmArguments -Phase Entra).Keys) }
    )
    foreach ($pair in $pairs) {
        foreach ($key in $pair.Supplied) {
            Assert-True ($pair.Declared.ContainsKey($key)) "parameter $key bestaat in het Bicep-bestand van het $($pair.Name)"
        }
        foreach ($key in $pair.Declared.Keys) {
            if (-not $pair.Declared[$key]) {
                Assert-True ($pair.Supplied -contains $key) "de verplichte parameter $key van het $($pair.Name) wordt meegegeven"
            }
        }
    }
}

Invoke-ImageTest -Name 'Bicep: de test-VM volgt de eisen van paragraaf 8 en heeft geen route van buiten' -Action {
    $text = (Get-Content -LiteralPath (Join-Path $bicepDirectory 'test-vm.bicep') | Where-Object { $_ -notmatch '^\s*//' }) -join "`n"
    Assert-True ($text -match "securityType: 'TrustedLaunch'") 'Trusted Launch'
    Assert-True ($text -match 'secureBootEnabled: true') 'Secure Boot'
    Assert-True ($text -match 'vTpmEnabled: true') 'vTPM'
    Assert-True ($text -match "licenseType: 'Windows_Client'") 'licentietype Windows_Client'
    Assert-True ($text -match "identity: \{\s*type: 'SystemAssigned'\s*\}") 'een systeemtoegewezen identiteit'
    Assert-True ($text -notmatch 'UserAssigned') 'geen identiteit van de gebruiker'
    Assert-True ($text -notmatch 'Microsoft\.Authorization') 'de identiteit krijgt geen enkele rol'
    Assert-True ($text -match "publisher: 'Microsoft\.Azure\.ActiveDirectory'" -and $text -match "type: 'AADLoginForWindows'") 'de extensie AADLoginForWindows'
    Assert-True ($text -match 'Microsoft\.Network/natGateways') 'NAT gateway voor het uitgaande verkeer'
    Assert-True ($text -match 'defaultOutboundAccess: false') 'geen standaard uitgaande verbinding'
    Assert-True ($text -match 'Microsoft\.Network/networkSecurityGroups') 'het subnet krijgt een NSG'
    Assert-True ($text -match 'securityRules: \[\]') 'de NSG heeft geen eigen regels'
    Assert-True ($text -notmatch "access: 'Allow'") 'geen regel die verkeer van buiten toelaat'
    $publicIpUses = @([regex]::Matches($text, 'publicIPAddress\b'))
    Assert-Equal 0 $publicIpUses.Count 'de netwerkkaart van de VM verwijst niet naar een openbaar IP-adres'
    Assert-True ($text -notmatch 'Microsoft\.DesktopVirtualization') 'geen AVD-registratie: er is geen host pool in deze test'
    Assert-True ($text -match "deleteOption: 'Delete'") 'de schijf en de netwerkkaart verdwijnen met de VM'
    Assert-True ($text -match 'galleries/images/versions') 'de VM komt uit een exacte versie in de gallery'
    Assert-True ($text -notmatch '/latest|''latest''') 'nooit latest'
    Assert-True ($text -match 'userData: empty\(profileJson\)') 'het profiel gaat in de userData'
}

Invoke-ImageTest -Name 'Parameters: bevatten geen ID''s en geen subscription uit de omgeving' -Action {
    $previous = $env:AZURE_SUBSCRIPTION_ID
    try {
        $env:AZURE_SUBSCRIPTION_ID = '00000000-0000-0000-0000-000000000123'
        $set = New-TestParameterSet
        $texts = @(
            (ConvertTo-DeploymentParameterFile -Parameters $set.Template),
            (ConvertTo-DeploymentParameterFile -Parameters $set.Galleries[0].Parameters),
            (ConvertTo-DeploymentParameterFile -Parameters $set.Galleries[1].Parameters),
            (ConvertTo-DeploymentParameterFile -Parameters $set.Network.Parameters),
            ($set.RunResourceGroupTags | ConvertTo-Json)
        )
        foreach ($text in $texts) {
            Assert-True (-not (Test-TextContainsGuid -Text $text)) 'geen GUID in de uitvoer'
            Assert-True (-not $text.Contains('subscriptions/')) 'geen resource-ID met subscriptions/ in de uitvoer'
        }
    }
    finally {
        $env:AZURE_SUBSCRIPTION_ID = $previous
    }
}

Invoke-ImageTest -Name 'Parameters: namen, tags, regio''s en uitvoer per gallery' -Action {
    $set = New-TestParameterSet
    Assert-Equal 'rg-riseproof-image-1234567890' $set.RunResourceGroup 'naam van de resource group van de run'
    Assert-True ($set.RunResourceGroup.StartsWith('rg-rise')) 'de IT_-groep begint dan met IT_rg-rise'
    Assert-Equal 'rise' $set.RunResourceGroupTags['rise-owner'] 'tag rise-owner'
    Assert-Equal 'rise' $set.RunResourceGroupTags['workload'] 'tag workload'
    Assert-Equal '2026-12-22T04:00:00Z' $set.RunResourceGroupTags['delete-after'] 'delete-after is acht uur later, voor het verwijderscript'
    Assert-Equal 'westeurope' $set.Location 'het sjabloon staat in de regio van de primaire gallery'
    Assert-Equal 2 $set.Galleries.Count 'twee galleries'
    Assert-Equal 2 @($set.Template.galleries).Count 'twee uitvoeren in het sjabloon'
    Assert-Equal 'swedencentral' $set.Galleries[1].Parameters.location 'de tweede gallery staat in de reserveregio'
    Assert-Equal 'rg-rise-gallery-standby' $set.Template.galleries[1].resourceGroup 'resource group van de tweede gallery'
    Assert-Equal 'it-rise' $set.TemplateName 'korte sjabloonnaam, zodat de naam van de IT_-groep past'
    Assert-Equal 'rg-rise-aib-we' $set.Template.aibIdentityResourceGroup 'resource group van de identiteit van Image Builder'
    Assert-Equal 'id-rise-aib' $set.Template.aibIdentityName 'identiteit van Image Builder'
    Assert-True ($set.Template.excludeFromLatest -eq $true) 'een nieuwe versie telt niet mee als latest tot de tests geslaagd zijn'
    Assert-True ($set.Template.payloadScriptUri -ceq "https://raw.githubusercontent.com/tinodo/rise/$sha/image/build/vm/Install-Payload.ps1") 'script uit raw.githubusercontent.com bij de vaste commit'
    Assert-Equal 'rg-riseproof-image-1234567890-2' (New-TestParameterSet -RunAttempt 2).RunResourceGroup 'een tweede poging krijgt een eigen groep'
}

Invoke-ImageTest -Name 'Parameters: netwerk managed laat het netwerk weg en SCSI is de standaard' -Action {
    $config = Read-ImageConfig -Path 'image/config/rise-test-aib.json'
    $config.network = [pscustomobject]@{ mode = 'managed' }
    $set = New-TestParameterSet -Config $config
    Assert-True ($null -eq $set.Network) 'geen netwerk bij mode managed'
    Assert-True (-not $set.Template.Contains('virtualNetworkName')) 'geen subnets in het sjabloon'
    Assert-Equal 'SCSI' ($set.Galleries[0].Parameters.diskControllerTypes -join ',') 'standaard alleen SCSI'
}

Invoke-ImageTest -Name 'Parameters: de schijfcontrollers van de definitie komen uit diskControllers in de configuratie, voor elke gallery, met een vaste volgorde, en de definitie mag nieuwe features krijgen' -Action {
    $default = New-TestParameterSet
    foreach ($gallery in $default.Galleries) {
        Assert-Equal 'SCSI' ($gallery.Parameters.diskControllerTypes -join ',') "zonder diskControllers alleen SCSI ($($gallery.Name))"
        Assert-True ($gallery.Parameters.allowUpdateImage -eq $true) "de definitie volgt de configuratie: een wijziging van de features is toegestaan ($($gallery.Name))"
    }
    $nvme = New-TestParameterSet -DiskControllers @('SCSI', 'NVMe')
    Assert-Equal 2 $nvme.Galleries.Count 'twee galleries'
    foreach ($gallery in $nvme.Galleries) {
        Assert-Equal 'SCSI,NVMe' ($gallery.Parameters.diskControllerTypes -join ',') "NVMe alleen als de configuratie het zegt, in elke gallery ($($gallery.Name))"
    }
    Assert-Equal 'SCSI,NVMe' ((New-TestParameterSet -DiskControllers @('NVMe', 'SCSI')).Galleries[0].Parameters.diskControllerTypes -join ',') 'de volgorde in de configuratie maakt voor de waarde van de eigenschap niets uit'
    Assert-Throws { New-TestParameterSet -DiskControllers @('NVMe') } 'SCSI hoort altijd' 'SCSI blijft verplicht'
    Assert-Throws { New-TestParameterSet -DiskControllers @('SCSI', 'IDE') } 'Onbekende schijfcontroller' 'onbekende controller'
    $text = (Get-Content -LiteralPath (Join-Path $bicepDirectory 'gallery.bicep') | Where-Object { $_ -notmatch '^\s*//' }) -join "`n"
    Assert-True ($text -match "name: 'DiskControllerTypes'") 'de eigenschap heet DiskControllerTypes (gemeten op de Windows 11-image van het Marketplace, en de NVMe-FAQ van Learn)'
    Assert-True ($text -match "join\(diskControllerTypes, ','\)") 'de waarde is SCSI,NVMe zoals in het voorbeeld van Learn'
    Assert-True ($text -notmatch 'diskControllerFeatureName') 'de naam van de eigenschap is vastgesteld en geen parameter meer'
    Assert-True ($text -match 'features: concat\(securityFeature, diskControllerFeature\)' -and $text -match 'withNvme \? \[') 'bij alleen SCSI schrijft het bestand geen eigenschap voor schijfcontrollers'
    $environmentText = (Get-Content -LiteralPath (Join-Path (Get-ImageRoot) 'build\Invoke-ImageBuild.ps1') -Raw) + (Get-Content -LiteralPath (Join-Path (Get-ImageRoot) 'build\ImageBuild.Lib.ps1') -Raw)
    Assert-True ($environmentText -notmatch 'RISE_DISK_CONTROLLERS') 'de configuratie is de enige bron: geen omgevingsvariabele meer'
}

Invoke-ImageTest -Name 'Bicep: de test-VM kent de schijfcontroller (SCSI of NVMe, standaard SCSI) en versnelde netwerkverbinding (standaard uit), en de parameters komen uit postBuild' -Action {
    $text = (Get-Content -LiteralPath (Join-Path $bicepDirectory 'test-vm.bicep') | Where-Object { $_ -notmatch '^\s*//' }) -join "`n"
    Assert-True ($text -match "param diskControllerType string = 'SCSI'") 'de standaard is SCSI'
    Assert-True ($text -match "@allowed\(\[\s*'SCSI'\s*'NVMe'\s*\]\)\s*(@description\('[^\n]*'\)\s*)?param diskControllerType") 'alleen SCSI of NVMe'
    Assert-True ($text -match 'storageProfile: \{\s*diskControllerType: diskControllerType') 'storageProfile.diskControllerType'
    Assert-True ($text -match 'param enableAcceleratedNetworking bool = false' -and $text -match 'enableAcceleratedNetworking: enableAcceleratedNetworking') 'versnelde netwerkverbinding op de netwerkkaart, standaard uit'
    $config = Read-ImageConfig -Path 'image/config/rise-smoke-enforced-nvme.json'
    $settings = Get-PostBuildSettings -Config $config
    $plan = @(Get-TestVmPlan -Config $config -Settings $settings -RunId '1234567890' -RunAttempt 1)[0]
    $sample = 'Voorbeeld' + '-wachtwoord-1'
    $vmArguments = @{
        Plan = $plan; Settings = $settings; ImageDefinitionName = $config.imageDefinition; ImageVersion = '2026.12.2'
        Tags = [ordered]@{ 'rise-owner' = 'rise' }; ProfileJson = '{}'; AdminPassword = $sample
    }
    $nvmeVm = New-TestVmParameters @vmArguments -Phase Vm
    Assert-Equal 'NVMe' $nvmeVm.diskControllerType 'de test-VM van de NVMe-configuratie vraagt NVMe'
    Assert-Equal 'Standard_D4s_v6' $nvmeVm.vmSize 'op een maat die NVMe kent'
    Assert-True ($nvmeVm.enableAcceleratedNetworking -eq $true) 'met versnelde netwerkverbinding, die de Dsv6-maten vereisen'
    Assert-True ((New-TestVmParameters @vmArguments -Phase Entra).diskControllerType -ceq 'NVMe') 'ook in fase Entra, met dezelfde parameters als fase Vm'
    $scsiSettings = Get-PostBuildSettings -Config (Read-ImageConfig -Path 'image/config/rise-smoke-enforced.json')
    $scsiArguments = @{ Plan = $plan; Settings = $scsiSettings; ImageDefinitionName = $config.imageDefinition; ImageVersion = '2026.12.2'; Tags = [ordered]@{ 'rise-owner' = 'rise' }; ProfileJson = '{}'; AdminPassword = $sample }
    $scsiVm = New-TestVmParameters @scsiArguments -Phase Vm
    Assert-Equal 'SCSI' $scsiVm.diskControllerType 'zonder de instelling vraagt de test-VM SCSI'
    Assert-True ($scsiVm.enableAcceleratedNetworking -eq $false) 'en zonder versnelde netwerkverbinding'
}

Invoke-ImageTest -Name 'Parameters: stappen na de pakketten komen in volgorde in het sjabloon, elk als File-stap en PowerShell-stap' -Action {
    $steps = @(
        [pscustomobject]@{ name = 'beleid'; scriptUri = "https://raw.githubusercontent.com/tinodo/rise/$sha/image/payload/steps/policy.ps1"; sha256Checksum = ('c' * 64) },
        [pscustomobject]@{ name = 'lockdown'; scriptUri = "https://raw.githubusercontent.com/tinodo/rise/$sha/image/payload/steps/lockdown.ps1"; sha256Checksum = ('d' * 64) }
    )
    $set = New-TestParameterSet -PostPackSteps $steps
    Assert-True (-not $set.Template.Contains('postPackSteps')) 'het sjabloon krijgt geen kale stappen meer: scriptUri kan geen argumenten krijgen'
    Assert-Equal 4 @($set.Template.postPackCustomizers).Count 'twee stappen zijn vier stappen in het sjabloon'
    Assert-Equal 'file-beleid,beleid,file-lockdown,lockdown' (@($set.Template.postPackCustomizers | ForEach-Object { $_['name'] }) -join ',') 'volgorde: bestand, dan aanroep'
    Assert-Equal 'lockdown' $set.Template.postPackCustomizers[3]['name'] 'de lockdown is de laatste stap'
}

Invoke-ImageTest -Name 'Bicep: het sjabloon heeft de stappen van besluit 13 in volgorde en geen herstart na de lockdown' -Action {
    $text = (Get-Content -LiteralPath (Join-Path $bicepDirectory 'image-template.bicep') | Where-Object { $_ -notmatch '^\s*//' }) -join "`n"
    $order = @('restart-before-updates', 'windows-update', 'restart-after-updates', 'file-install-payload', 'install-payload',
        'install-packs', 'file-install-payload-final', 'install-payload-final')
    $last = -1
    foreach ($name in $order) {
        $index = $text.IndexOf("name: '$name'")
        Assert-True ($index -gt $last) "stap $name staat op de goede plek"
        $last = $index
    }
    Assert-True ($text.IndexOf('concat(updateCustomizers, afterUpdateCustomizers, installCustomizers, postPackCustomizers)') -gt $last) 'het buildnummer wordt na Windows Update gecontroleerd en de stappen na de pakketten komen na de pakketten'
    Assert-True ($text -notmatch 'stagingResourceGroup:') 'Image Builder maakt de staging-groep zelf'
    Assert-True ($text -match "type: 'WindowsUpdate'") 'Windows Update'
    Assert-True ($text -notmatch 'userAssignedIdentities:\s*\[') 'de build-VM krijgt geen eigen identiteit'
    Assert-True ($text -notmatch 'vmProfile:[\s\S]{0,400}userAssignedIdentities') 'vmProfile heeft geen userAssignedIdentities'
    Assert-True ($text -notmatch '-SkipAcl') 'het sjabloon slaat de rechten nooit over'
}

Invoke-ImageTest -Name 'Bicep: de gallery is Gen2, gegeneraliseerd en TrustedLaunchSupported, zonder slot' -Action {
    $text = Get-Content -LiteralPath (Join-Path $bicepDirectory 'gallery.bicep') -Raw
    Assert-True ($text -match "hyperVGeneration: 'V2'") 'Gen2'
    Assert-True ($text -match "osState: 'Generalized'") 'gegeneraliseerd'
    Assert-True ($text -match "value: 'TrustedLaunchSupported'") 'TrustedLaunchSupported'
    Assert-True ($text -notmatch 'Microsoft.Authorization/locks') 'het slot maakt de eenmalige installatie, niet dit bestand'
    $network = Get-Content -LiteralPath (Join-Path $bicepDirectory 'build-network.bicep') -Raw
    Assert-True ($network -match 'Microsoft.Network/natGateways') 'NAT gateway voor uitgaand verkeer'
    Assert-True ($network -match 'Microsoft.ContainerInstance/containerGroups') 'het ACI-subnet is gedelegeerd'
    Assert-True ($network -notmatch "access: 'Allow'") 'de NSG-groepen hebben geen eigen regels die iets toelaten'
}

Invoke-ImageTest -Name 'Bicep: elk subnet heeft in dezelfde aanvraag een NSG (beleid van de landing zones weigert anders het netwerk)' -Action {
    $files = @(Get-ChildItem -LiteralPath $bicepDirectory -Filter '*.bicep' -File)
    $withNetwork = 0
    foreach ($file in $files) {
        $text = (Get-Content -LiteralPath $file.FullName | Where-Object { $_ -notmatch '^\s*//' }) -join "`n"
        if ($text -notmatch 'Microsoft\.Network/virtualNetworks@') { continue }
        $withNetwork++
        $subnets = @([regex]::Matches($text, 'addressPrefix: ')).Count
        $groups = @([regex]::Matches($text, 'networkSecurityGroup: \{')).Count
        Assert-True ($subnets -ge 1) "$($file.Name): het netwerk heeft subnets"
        Assert-Equal $subnets $groups "$($file.Name): elk subnet verwijst in dezelfde aanvraag naar een NSG"
        Assert-True ($text -match 'Microsoft\.Network/networkSecurityGroups@') "$($file.Name): de NSG staat in dit bestand"
    }
    Assert-Equal 3 $withNetwork 'het bouwnetwerk, het netwerk van de bouw-VM en het testnetwerk zijn gecontroleerd'
}

Invoke-ImageTest -Name 'Versienummer: jjjj.m.n zonder voorloopnul, over beide galleries' -Action {
    Assert-Equal '2026.12.1' (Get-NextImageVersion -ExistingVersions @() -Now $now) 'eerste versie van de maand'
    Assert-Equal '2026.12.3' (Get-NextImageVersion -ExistingVersions @('2026.12.1', '2026.12.2', '2026.11.9') -Now $now) 'volgende nummer'
    Assert-Equal '2026.12.8' (Get-NextImageVersion -ExistingVersions @('2026.12.7', '0.24105.52755', '1.0.0') -Now $now) 'andere nummers tellen niet mee'
    Assert-Equal '2027.1.1' (Get-NextImageVersion -ExistingVersions @('2026.12.9') -Now ([datetime]::Parse('2027-01-03T00:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)))  'nieuwe maand begint weer bij 1'
    Assert-Equal '2026.2.2' (Get-NextImageVersion -ExistingVersions @('2026.02.1') -Now ([datetime]::Parse('2026-02-10T00:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal))) 'een voorloopnul telt mee'
    $artifact = Get-VersionFromArtifactId -ArtifactId '/subscriptions/x/resourceGroups/r/providers/Microsoft.Compute/galleries/g1/images/def/versions/2026.12.2'
    Assert-Equal 'g1' $artifact.Gallery 'gallery uit het artifact-ID'
    Assert-Equal '2026.12.2' $artifact.Version 'versie uit het artifact-ID'
    Assert-True ($null -eq (Get-VersionFromArtifactId -ArtifactId 'niets')) 'onleesbaar ID geeft niets'
}

Invoke-ImageTest -Name 'Configuratie: het voorbeeld voor het testsubscription en de regels van de controle' -Action {
    $text = Get-Content -LiteralPath (Join-Path $imageRoot 'config\rise-test-aib.json') -Raw
    Assert-True (-not (Test-TextContainsGuid -Text $text)) 'de configuratie noemt geen ID''s'
    $config = Read-ImageConfig -Path 'image/config/rise-test-aib.json' -CheckPacks
    Assert-Equal 'rg-rise-gallery-primary' $config.galleries[0].resourceGroup 'primaire gallery'
    Assert-Equal 'rise_exam_standby' $config.galleries[1].name 'reservegallery'
    Assert-Equal 'rg-rise-aibnet' $config.network.resourceGroup 'netwerkgroep'
    Assert-Equal 'rise-testapp' ($config.packs -join ',') 'een pakket in de eerste ronde'
    Assert-Equal 'westeurope' $config.galleries[0].location 'primaire regio'
    Assert-Equal 'swedencentral' $config.galleries[1].location 'reserveregio'

    $mutations = @(
        @{ Pattern = 'regio van de gallery'; Change = { param($c) $c.galleries[0].targetRegions[0].name = 'northeurope' } },
        @{ Pattern = 'eigen naam'; Change = { param($c) $c.galleries[1].name = $c.galleries[0].name } },
        @{ Pattern = 'verplichte|network\.virtualNetwork'; Change = { param($c) $c.network.PSObject.Properties.Remove('virtualNetwork') } },
        @{ Pattern = 'verschillende subnets'; Change = { param($c) $c.network.containerInstanceSubnet = $c.network.buildSubnet } },
        @{ Pattern = 'GUID'; Change = { param($c) $c.network.resourceGroup = '00000000-0000-0000-0000-000000000001' } },
        @{ Pattern = 'bestaat niet'; Change = { param($c) $c.packs = @('bestaat-niet') } },
        @{ Pattern = 'office\.licensing .device. heeft geen effect'; Change = { param($c) $c.office.licensing = 'device' } },
        @{ Pattern = 'office\.licensing .volume. heeft geen effect'; Change = { param($c) $c.office.licensing = 'volume' } }
    )
    foreach ($mutation in $mutations) {
        $copy = Get-Content -LiteralPath (Join-Path $imageRoot 'config\rise-test-aib.json') -Raw | ConvertFrom-Json
        & $mutation.Change $copy
        $json = $copy | ConvertTo-Json -Depth 10
        Assert-Throws { Assert-ImageConfig -ConfigText $json -CheckPacks } $mutation.Pattern "de configuratie weigert: $($mutation.Pattern)"
    }
    $user = Get-Content -LiteralPath (Join-Path $imageRoot 'config\rise-test-aib.json') -Raw | ConvertFrom-Json
    Assert-Equal 'user' $user.office.licensing 'rise-test-aib.json kiest de enige variant die effect heeft'
    $user.PSObject.Properties.Remove('office')
    Assert-ImageConfig -ConfigText ($user | ConvertTo-Json -Depth 10) -CheckPacks
    Assert-True $true 'zonder de sectie office is de configuratie geldig'
    Assert-Throws { Assert-ImageConfig -ConfigText '{"schemaVersion":1}' } 'schema' 'een onvolledige configuratie volgt het schema niet'
}

Invoke-ImageTest -Name 'Configuratie: alleen een pad in image/config' -Action {
    foreach ($bad in @('..\deploy\x.json', 'C:\Windows\x.json', '/etc/x.json', 'image/config/../../AGENTS.md', 'image/config/rise-test.txt', 'image/config/bestaat-niet.json', 'image/examples/image.sample.json')) {
        Assert-Throws { Resolve-ImageConfigPath -Path $bad } 'configuratie|relatief|bestaat|\.json' "pad $bad wordt geweigerd"
    }
    $good = Resolve-ImageConfigPath -Path 'image/config/rise-test.json'
    Assert-True ($good.EndsWith('rise-test.json')) 'het goede pad wordt gevonden'
}

Invoke-ImageTest -Name 'Adressen en namen: commit-SHA, branchnaam en pad worden gecontroleerd' -Action {
    Assert-Throws { Get-RawGitHubUrl -Repository 'tinodo/rise' -CommitSha 'main' -RelativePath 'image/x.ps1' } 'commit-SHA' 'een branchnaam is geen commit'
    Assert-Throws { Get-RawGitHubUrl -Repository 'tinodo/rise' -CommitSha $sha -RelativePath 'image/../x.ps1' } 'Ongeldig pad' 'geen .. in het pad'
    Assert-Throws { Get-RawGitHubUrl -Repository 'tinodo' -CommitSha $sha -RelativePath 'image/x.ps1' } 'eigenaar/naam' 'repository is eigenaar/naam'
    Assert-Throws { Get-RunResourceGroupName -RunId 'abc' } 'cijfers' 'run-ID is een getal'
}

Invoke-ImageTest -Name 'Stappen na de pakketten: de lijst volgt uit een databestand met pad, URL en controlesom' -Action {
    $workspace = New-TestWorkspace
    try {
        $steps = Read-PostPackStep -RepositoryRoot $workspace -Repository 'tinodo/rise' -CommitSha $sha
        Assert-Equal 0 @($steps).Count 'zonder bestand zijn er geen stappen'
        New-Item -ItemType Directory -Path (Join-Path $workspace 'image\build'), (Join-Path $workspace 'image\payload\steps') | Out-Null
        [IO.File]::WriteAllText((Join-Path $workspace 'image\payload\steps\policy.ps1'), "Write-Output 'beleid'`r`n")
        [IO.File]::WriteAllText((Join-Path $workspace 'image\build\post-pack-steps.json'), '{ "schemaVersion": 1, "steps": [ { "name": "beleid", "path": "image/payload/steps/policy.ps1" } ] }')
        $steps = @(Read-PostPackStep -RepositoryRoot $workspace -Repository 'tinodo/rise' -CommitSha $sha)
        Assert-Equal 1 $steps.Count 'een stap'
        Assert-Equal 'beleid' $steps[0].name 'naam'
        Assert-True ($steps[0].scriptUri -ceq "https://raw.githubusercontent.com/tinodo/rise/$sha/image/payload/steps/policy.ps1") 'URL bij de vaste commit'
        $expected = Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes("Write-Output 'beleid'`n"))
        Assert-Equal $expected $steps[0].sha256Checksum 'de controlesom is die van de inhoud met LF'
        [IO.File]::WriteAllText((Join-Path $workspace 'image\payload\steps\policy.ps1'), "Write-Output 'beleid' # caf$([char] 0x00e9)")
        Assert-Throws { Read-PostPackStep -RepositoryRoot $workspace -Repository 'tinodo/rise' -CommitSha $sha } 'ASCII' 'een script voor de VM bevat alleen ASCII'
        [IO.File]::WriteAllText((Join-Path $workspace 'image\build\post-pack-steps.json'), '{ "schemaVersion": 1, "steps": [ { "name": "x", "path": "image/../x.ps1" } ] }')
        Assert-Throws { Read-PostPackStep -RepositoryRoot $workspace -Repository 'tinodo/rise' -CommitSha $sha } 'onder image' 'alleen scripts onder image/'
    }
    finally {
        Remove-TestWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Hash met LF: regeleinden maken geen verschil' -Action {
    $workspace = New-TestWorkspace
    try {
        $lf = Join-Path $workspace 'lf.txt'
        $crlf = Join-Path $workspace 'crlf.txt'
        [IO.File]::WriteAllBytes($lf, [Text.Encoding]::ASCII.GetBytes("a`nb`n"))
        [IO.File]::WriteAllBytes($crlf, [Text.Encoding]::ASCII.GetBytes("a`r`nb`r`n"))
        Assert-Equal (Get-FileSha256Lf -Path $lf) (Get-FileSha256Lf -Path $crlf) 'CRLF telt als LF'
        Assert-Equal 64 (Get-FileSha256Lf -Path $lf).Length 'sha-256 heeft 64 tekens'
    }
    finally {
        Remove-TestWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Kosten: de aanname van twee uur en de gemeten duur' -Action {
    $assumed = Get-RunCostEstimate -BuildVmSize 'Standard_D4ds_v5'
    Assert-Equal 1 $assumed.VmCount 'een VM'
    Assert-Equal 0.83 $assumed.Eur 'twee uur D4ds_v5 is ongeveer 0,83 euro'
    Assert-True ($assumed.Basis -like 'aanname*') 'de basis is een aanname'
    $measured = Get-RunCostEstimate -BuildVmSize 'Standard_D4ds_v5' -BuildMinutes 90
    Assert-Equal 0.62 $measured.Eur 'gemeten 90 minuten'
    Assert-True ($measured.Basis -like 'gemeten*') 'de basis is gemeten'
    $withTest = Get-RunCostEstimate -BuildVmSize 'Standard_D4ds_v5' -BuildMinutes 120 -TestVms @(@{ Size = 'Standard_D4s_v5'; Minutes = 60 })
    Assert-Equal 2 $withTest.VmCount 'build-VM en test-VM'
    Assert-Equal 1.25 $withTest.Eur 'build, een uur test-VM en het testnetwerk van dat uur'
    Assert-Equal 1.21 $withTest.VmEur 'alleen de VM''s'
    Assert-Equal 0.05 $withTest.NetworkEur 'NAT gateway (0,0410 per uur) en openbaar IP (0,0046 per uur) van het testnetwerk'
    $networkOnly = Get-RunCostEstimate -BuildStarted $false -TestVms @(@{ Size = 'Standard_D4s_v5'; Minutes = 30; NetworkMinutes = 90 })
    Assert-Equal 0.19 $networkOnly.VmEur 'een half uur test-VM'
    Assert-Equal 0.07 $networkOnly.NetworkEur 'het testnetwerk telt over zijn eigen duur'
    $none = Get-RunCostEstimate -BuildStarted $false -BuildVmSize 'Standard_D4ds_v5'
    Assert-Equal 0 $none.VmCount 'geen VM als de build niet startte'
    Assert-Equal 0.0 $none.Eur 'geen kosten'
    Assert-Equal 0.0 $none.NetworkEur 'geen testnetwerk'
    $unknown = Get-RunCostEstimate -BuildVmSize 'Standard_Z99'
    Assert-True (-not $unknown.PriceComplete) 'onbekende prijs'
    Assert-True ($unknown.Notes.Count -eq 1) 'een opmerking dat de prijs niet bekend is'
}

Invoke-ImageTest -Name 'Wachtlus: stopt bij gereed en bij de tijdslimiet, zonder echte wachttijd' -Action {
    $script:ticks = 0
    $script:clock = [datetime]::Parse('2026-12-21T20:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
    $fakeSleep = { param($Seconds) $script:clock = $script:clock.AddSeconds($Seconds) }
    $fakeClock = { $script:clock }
    $done = Invoke-WithPolling -Probe { $script:ticks++; [pscustomobject]@{ Done = ($script:ticks -ge 3); Value = $script:ticks } } `
        -TimeoutSeconds 600 -IntervalSeconds 60 -Sleep $fakeSleep -Clock $fakeClock
    Assert-True (-not $done.TimedOut) 'klaar na drie keer'
    Assert-Equal 3 $done.Value 'waarde van de laatste meting'
    Assert-Equal 120 $done.WaitedSeconds 'twee keer gewacht'
    $script:ticks = 0
    $timeout = Invoke-WithPolling -Probe { $script:ticks++; [pscustomobject]@{ Done = $false; Value = 'Running' } } `
        -TimeoutSeconds 300 -IntervalSeconds 60 -Sleep $fakeSleep -Clock $fakeClock
    Assert-True $timeout.TimedOut 'tijdslimiet bereikt'
    Assert-True ($script:ticks -le 7) 'de lus is begrensd'
}

Invoke-ImageTest -Name 'Wachtlus: het einde van de bouwstap gaat voor, en een run zonder einde wacht tot de eigen tijdslimiet' -Action {
    $script:clock = [datetime]::Parse('2026-12-21T20:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
    $fakeSleep = { param($Seconds) $script:clock = $script:clock.AddSeconds($Seconds) }
    $fakeClock = { $script:clock }
    Assert-True ($null -eq (Get-RunRemainingMinutes -Clock $fakeClock)) 'zonder einde is er geen resterende tijd'
    Set-RunDeadline -Utc $script:clock.AddMinutes(10)
    try {
        Assert-Equal 10 ([int] (Get-RunRemainingMinutes -Clock $fakeClock)) 'de resterende tijd tot het einde'
        $script:ticks = 0
        $thrown = ''
        try {
            [void] (Invoke-WithPolling -Probe { $script:ticks++; [pscustomobject]@{ Done = $false; Value = 'Running' } } `
                    -TimeoutSeconds 7200 -IntervalSeconds 60 -Sleep $fakeSleep -Clock $fakeClock)
        }
        catch {
            $thrown = $_.Exception.Message
        }
        Assert-True ($thrown -match 'De tijd van de run is op') 'de lus stopt met een fout als de volgende pauze voorbij het einde gaat'
        Assert-True ($script:ticks -le 11) 'binnen de tien minuten'
        $start = [datetime]::Parse('2026-12-21T20:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
        Assert-True (($script:clock - $start).TotalMinutes -le 10) 'de klok kwam niet voorbij het einde'
        # Een lus met een eigen tijdslimiet die korter is dan wat er over is, geeft TimedOut terug en geen fout.
        $script:clock = [datetime]::Parse('2026-12-21T20:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
        $short = Invoke-WithPolling -Probe { [pscustomobject]@{ Done = $false; Value = 'Running' } } -TimeoutSeconds 180 -IntervalSeconds 60 -Sleep $fakeSleep -Clock $fakeClock
        Assert-True $short.TimedOut 'de eigen limiet geeft TimedOut'
    }
    finally {
        Set-RunDeadline -Utc $null
    }
    $script:ticks = 0
    $free = Invoke-WithPolling -Probe { $script:ticks++; [pscustomobject]@{ Done = ($script:ticks -ge 3); Value = $script:ticks } } -TimeoutSeconds 600 -IntervalSeconds 60 -Sleep $fakeSleep -Clock $fakeClock
    Assert-True (-not $free.TimedOut) 'na het wissen van het einde geldt alleen de eigen limiet weer'
}

Invoke-ImageTest -Name 'Bicep: de bouw-VM is Gen2 zonder Trusted Launch, zonder identiteit en zonder route van buiten' -Action {
    $text = (Get-Content -LiteralPath (Join-Path $bicepDirectory 'build-vm.bicep') | Where-Object { $_ -notmatch '^\s*//' }) -join "`n"
    Assert-True ($text -notmatch 'securityProfile|securityType|TrustedLaunch|uefiSettings|secureBootEnabled|vTpmEnabled') 'geen Trusted Launch: een capture daarvan past niet bij TrustedLaunchSupported en geeft alleen Trusted Launch-VM''s'
    Assert-True ($text -match "licenseType: 'Windows_Client'") 'licentietype Windows_Client'
    Assert-True ($text -notmatch 'identity:') 'de bouw-VM heeft geen identiteit'
    Assert-True ($text -notmatch 'Microsoft\.Authorization') 'geen enkele rol'
    Assert-True ($text -notmatch 'extensions@|Microsoft\.Compute/virtualMachines/extensions') 'de bouw-VM krijgt geen extensies van ons'
    Assert-True ($text -match 'Microsoft\.Network/natGateways') 'NAT gateway voor het uitgaande verkeer'
    Assert-True ($text -match 'defaultOutboundAccess: false') 'geen standaard uitgaande verbinding'
    Assert-True ($text -match 'Microsoft\.Network/networkSecurityGroups') 'het subnet krijgt een NSG'
    Assert-True ($text -match 'securityRules: \[\]') 'de NSG heeft geen eigen regels'
    Assert-True ($text -notmatch "access: 'Allow'") 'geen regel die verkeer van buiten toelaat'
    Assert-Equal 0 @([regex]::Matches($text, 'publicIPAddress\b')).Count 'de netwerkkaart verwijst niet naar een openbaar IP-adres'
    Assert-Equal 2 @([regex]::Matches($text, "deleteOption: 'Delete'")).Count 'de schijf en de netwerkkaart verdwijnen met de VM'
    Assert-True ($text -match 'version: imageVersion' -and $text -notmatch '/latest|''latest''') 'de Marketplace-versie komt van de pipeline, nooit latest'
    Assert-True ($text -match 'publisher: imagePublisher' -and $text -match 'offer: imageOffer' -and $text -match 'sku: imageSku') 'de Marketplace-image komt uit de configuratie'
    Assert-True ((Get-Content -LiteralPath (Join-Path $bicepDirectory 'build-vm.bicep') -Raw) -match '@secure\(\)[^\r\n]*\r?\n(@description[^\r\n]*\r?\n)?param adminPassword string') 'het wachtwoord is een secure parameter'
    Assert-True ($text -match 'diskSizeGB: osDiskSizeGB == 0 \? null : osDiskSizeGB') 'de grootte van de schijf komt uit de configuratie'
    Assert-True ($text -match "securityType: 'TrustedLaunch'" -eq $false) 'de bouw-VM kent geen securityType'
    $testVm = (Get-Content -LiteralPath (Join-Path $bicepDirectory 'test-vm.bicep') | Where-Object { $_ -notmatch '^\s*//' }) -join "`n"
    Assert-True ($testVm -match "securityType: 'TrustedLaunch'" -and $testVm -match 'secureBootEnabled: true' -and $testVm -match 'vTpmEnabled: true') 'de test-VM blijft een Trusted Launch-VM met Secure Boot en vTPM'
    # De beheerde boot diagnostics (zonder opslagaccount van ons): het opstartbewijs van de teststap (BootEvidence.Lib.ps1) leest ze van een VM die niet meer antwoordt.
    foreach ($name in 'build-vm', 'test-vm') {
        $code = (Get-Content -LiteralPath (Join-Path $bicepDirectory "$name.bicep") | Where-Object { $_ -notmatch '^\s*//' }) -join "`n"
        Assert-True ($code -match 'diagnosticsProfile:\s*\{\s*bootDiagnostics:\s*\{\s*enabled:\s*true\s*\}\s*\}') "$name.bicep zet de beheerde boot diagnostics aan, zonder opslagaccount"
    }
}

Invoke-ImageTest -Name 'Bicep: de bouwmethode vm heeft geen opslagonderdeel van ons (account, blob, SAS, bestandsshare, private endpoint)' -Action {
    $forbidden = '(?i)Microsoft\.Storage|storageAccounts|\bblob|\bsas\b|fileshare|privateEndpoint|storageUri|scriptUri|outputBlobUri|errorBlobUri|stagingResourceGroup'
    foreach ($name in 'build-vm', 'gallery', 'test-vm') {
        $text = (Get-Content -LiteralPath (Join-Path $bicepDirectory "$name.bicep") | Where-Object { $_ -notmatch '^\s*//' }) -join "`n"
        Assert-True ($text -notmatch $forbidden) "$name.bicep bevat geen opslagwoorden"
    }
    $comments = (Get-Content -LiteralPath (Join-Path $bicepDirectory 'build-vm.bicep') | Where-Object { $_ -match '^\s*//' }) -join "`n"
    Assert-True ($comments -notmatch $forbidden) 'ook de uitleg in build-vm.bicep noemt ze niet'
    $source = Get-Content -LiteralPath (Join-Path (Get-ImageRoot) 'build\VmBuild.Lib.ps1') -Raw
    foreach ($word in 'scriptUri', 'outputBlobUri', 'errorBlobUri', 'ScriptUri', 'sas-token', 'az storage') {
        $codeLines = @($source -split "`n" | Where-Object { $_ -notmatch '^\s*#' -and $_ -match [regex]::Escape($word) })
        Assert-Equal 0 $codeLines.Count "de code van de bouwmethode vm gebruikt $word niet"
    }
}

Invoke-ImageTest -Name 'Parameters: de bouw-VM krijgt een exacte versie, een eigen beheerdersnaam en geen ID''s' -Action {
    $config = Read-ImageConfig -Path 'image/config/rise-test.json'
    $tags = [ordered]@{ 'rise-owner' = 'rise' }
    $sample = 'Voorbeeld' + '-wachtwoord-2'
    $parameters = New-BuildVmParameters -Config $config -Tags $tags -SourceVersion '26200.7462.251207' -AdminPassword $sample
    Assert-Equal '26200.7462.251207' $parameters.imageVersion 'de exacte versie'
    Assert-Equal 'westeurope' $parameters.location 'de regio van de primaire gallery'
    Assert-Equal 'Standard_D4ds_v5' $parameters.vmSize 'de maat uit de configuratie'
    Assert-Equal 128 $parameters.osDiskSizeGB 'de schijf uit de configuratie'
    Assert-Equal 'risebuilder' $parameters.adminUsername 'het beheerdersaccount van de bouw'
    Assert-True ($parameters.adminUsername -cne $script:TestVmAdminUsername) 'anders dan dat van een test-VM, zodat de controle op de test-VM het verschil ziet'
    # De standaardwaarden in de Bicep-bestanden volgen de namen van de pipeline: wijkt er een af, dan bewijst de controle op de test-VM niets.
    $buildBicep = Get-Content -LiteralPath (Join-Path $bicepDirectory 'build-vm.bicep') -Raw
    $testBicep = Get-Content -LiteralPath (Join-Path $bicepDirectory 'test-vm.bicep') -Raw
    Assert-True ($buildBicep -match "(?m)^param adminUsername string = '(?<name>[^']+)'") 'build-vm.bicep heeft een standaardwaarde voor adminUsername'
    Assert-Equal $script:BuildAdminUsername $Matches['name'] 'de standaardwaarde in build-vm.bicep is het beheerdersaccount van de bouw'
    Assert-True ($testBicep -match "(?m)^param adminUsername string = '(?<name>[^']+)'") 'test-vm.bicep heeft een standaardwaarde voor adminUsername'
    Assert-Equal $script:TestVmAdminUsername $Matches['name'] 'de standaardwaarde in test-vm.bicep is het beheerdersaccount van de test-VM'
    Assert-True ($script:BuildAdminUsername -ine $script:TestVmAdminUsername) 'en de twee verschillen'
    Assert-True ($parameters.computerName.Length -le 15 -and $parameters.computerName -cnotmatch '^rt[0-9]{8}a[0-9]+i[0-9]+$') 'de computernaam van de bouw-VM past in 15 tekens en lijkt niet op die van een test-VM'
    $json = ConvertTo-DeploymentParameterFile -Parameters $parameters
    Assert-True (-not (Test-TextContainsGuid -Text $json)) 'geen GUID in de parameters'
    Assert-True (-not $json.Contains('subscriptions/')) 'geen resource-ID in de parameters'
    Assert-Throws { New-BuildVmParameters -Config $config -Tags $tags -SourceVersion 'latest' -AdminPassword $sample } 'exacte versie' 'latest is geen versie'
    Assert-Throws { New-BuildVmParameters -Config $config -Tags $tags -SourceVersion '26200.1.1' -AdminPassword '' } 'wachtwoord' 'zonder wachtwoord geen VM'
    $generated = New-TestVmPassword
    Assert-True ($generated.Length -ge 24) 'een willekeurig wachtwoord van genoeg lengte'
}

Invoke-ImageTest -Name 'Configuratie: bouwmethode vm is de standaard en heeft geen network nodig; aib vraagt erom' -Action {
    $vm = Read-ImageConfig -Path 'image/config/rise-test.json' -CheckPacks
    Assert-Equal 'vm' (Get-BuildMethod -Config $vm) 'rise-test.json bouwt met een eigen VM'
    Assert-True ($null -eq (Get-OptionalProperty -InputObject $vm -Name 'network')) 'zonder sectie network'
    Assert-True ($vm.buildVm.buildTimeoutMinutes -le $script:MaxBuildTimeoutMinutes) 'de bouwtijd past in de bouwstap'
    $update = Get-WindowsUpdateSettings -Config $vm
    Assert-True ($update.Enabled -and $update.MaxPasses -eq 6) 'Windows Update aan met hoogstens 6 passes'
    $smoke = Read-ImageConfig -Path 'image/config/rise-smoke.json' -CheckPacks
    Assert-Equal 'vm' (Get-BuildMethod -Config $smoke) 'de rooktest bouwt met een eigen VM'
    Assert-True (-not (Get-WindowsUpdateSettings -Config $smoke).Enabled) 'de rooktest slaat Windows Update over'
    Assert-Equal 1 @($smoke.galleries).Count 'de rooktest heeft een gallery'
    Assert-True ((Get-PostBuildSettings -Config $smoke).Enabled) 'de rooktest draait de tests na de build'
    Assert-Equal 'rise-testapp' ($smoke.packs -join ',') 'met het minimale pakket'
    Assert-True ($smoke.buildVm.buildTimeoutMinutes -le 120) 'een rooktest met het sysprep-lab van hoogstens twee uur'
    $aib = Read-ImageConfig -Path 'image/config/rise-test-aib.json' -CheckPacks
    Assert-Equal 'aib' (Get-BuildMethod -Config $aib) 'rise-test-aib.json gebruikt Image Builder'

    $withoutMethod = Get-Content -LiteralPath (Join-Path $imageRoot 'config\rise-test.json') -Raw | ConvertFrom-Json
    $withoutMethod.PSObject.Properties.Remove('buildMethod')
    Assert-Equal 'vm' (Get-BuildMethod -Config $withoutMethod) 'zonder buildMethod geldt vm'
    $text = $withoutMethod | ConvertTo-Json -Depth 10
    Assert-ImageConfig -ConfigText $text
    $withNetwork = Get-Content -LiteralPath (Join-Path $imageRoot 'config\rise-test-aib.json') -Raw | ConvertFrom-Json
    $withNetwork.buildMethod = 'vm'
    Assert-ImageConfig -ConfigText ($withNetwork | ConvertTo-Json -Depth 10)
    $withNetwork.buildMethod = 'aib'
    $withNetwork.PSObject.Properties.Remove('network')
    Assert-Throws { Assert-ImageConfig -ConfigText ($withNetwork | ConvertTo-Json -Depth 10) } 'schema|network' 'aib heeft een netwerk nodig (zonder weigert het schema)'
    $withNetwork.buildMethod = 'x'
    Assert-Throws { Assert-ImageConfig -ConfigText ($withNetwork | ConvertTo-Json -Depth 10) } 'schema' 'een onbekende bouwmethode volgt het schema niet'
    $noUpdate = Get-Content -LiteralPath (Join-Path $imageRoot 'config\rise-test-aib.json') -Raw | ConvertFrom-Json
    $noUpdate | Add-Member -NotePropertyName windowsUpdate -NotePropertyValue ([pscustomobject]@{ enabled = $false })
    Assert-Throws { Assert-ImageConfig -ConfigText ($noUpdate | ConvertTo-Json -Depth 10) } 'alleen bij buildMethod vm' 'het sjabloon van Image Builder voert Windows Update altijd uit'
    $diagnoseAib = Get-Content -LiteralPath (Join-Path $imageRoot 'config\rise-test-aib.json') -Raw | ConvertFrom-Json
    $diagnoseAib.buildVm | Add-Member -NotePropertyName continueAfterStepFailure -NotePropertyValue $true
    Assert-Throws { Assert-ImageConfig -ConfigText ($diagnoseAib | ConvertTo-Json -Depth 10) } 'continueAfterStepFailure werkt alleen bij buildMethod vm' 'Image Builder stopt bij de eerste mislukte stap: de diagnosemodus is er niet'
    $diagnoseVm = Get-Content -LiteralPath (Join-Path $imageRoot 'config\rise-test.json') -Raw | ConvertFrom-Json
    $diagnoseVm.buildVm | Add-Member -NotePropertyName continueAfterStepFailure -NotePropertyValue $true
    Assert-ImageConfig -ConfigText ($diagnoseVm | ConvertTo-Json -Depth 10)
    Assert-True ((Get-OptionalProperty -InputObject $smoke.buildVm -Name 'continueAfterStepFailure' -Default $false) -eq $true) 'de rooktest staat in de diagnosemodus'
    Assert-True ((Get-OptionalProperty -InputObject (Read-ImageConfig -Path 'image/config/rise-test.json' -CheckPacks).buildVm -Name 'continueAfterStepFailure' -Default $false) -ne $true) 'de gewone configuratie niet'
    $passes = Get-Content -LiteralPath (Join-Path $imageRoot 'config\rise-test.json') -Raw | ConvertFrom-Json
    $passes.windowsUpdate.maxPasses = 13
    Assert-Throws { Assert-ImageConfig -ConfigText ($passes | ConvertTo-Json -Depth 10) } 'schema' 'hoogstens 12 passes'
}

Invoke-ImageTest -Name 'Configuratie: het sysprep-lab hoort bij de bouwmethode vm en de diagnosemodus; de rooktest heeft het lab en rise-smoke-control.json is de controlerun op een kale VM' -Action {
    $load = { param([string] $Name) Get-Content -LiteralPath (Join-Path $imageRoot "config\$Name") -Raw | ConvertFrom-Json }
    $lab = { [pscustomobject]@{ strategies = @('AccountXaml', 'System') } }

    $noDiagnose = & $load 'rise-test.json'
    $noDiagnose.buildVm | Add-Member -NotePropertyName sysprepLab -NotePropertyValue (& $lab)
    Assert-Throws { Assert-ImageConfig -ConfigText ($noDiagnose | ConvertTo-Json -Depth 10) } 'sysprepLab werkt alleen met buildVm\.continueAfterStepFailure true' 'de proeven van het lab leggen niets vast: zonder de diagnosemodus geweigerd'
    $falseDiagnose = & $load 'rise-test.json'
    $falseDiagnose.buildVm | Add-Member -NotePropertyName continueAfterStepFailure -NotePropertyValue $false
    $falseDiagnose.buildVm | Add-Member -NotePropertyName sysprepLab -NotePropertyValue (& $lab)
    Assert-Throws { Assert-ImageConfig -ConfigText ($falseDiagnose | ConvertTo-Json -Depth 10) } 'sysprepLab werkt alleen met buildVm\.continueAfterStepFailure true' 'ook met continueAfterStepFailure false'
    $diagnose = & $load 'rise-test.json'
    $diagnose.buildVm | Add-Member -NotePropertyName continueAfterStepFailure -NotePropertyValue $true
    $diagnose.buildVm | Add-Member -NotePropertyName sysprepLab -NotePropertyValue (& $lab)
    $diagnose.buildVm | Add-Member -NotePropertyName sysprepTimeoutMinutes -NotePropertyValue 12
    Assert-ImageConfig -ConfigText ($diagnose | ConvertTo-Json -Depth 10)

    $aibTimeout = & $load 'rise-test-aib.json'
    $aibTimeout.buildVm | Add-Member -NotePropertyName sysprepTimeoutMinutes -NotePropertyValue 8
    Assert-Throws { Assert-ImageConfig -ConfigText ($aibTimeout | ConvertTo-Json -Depth 10) } 'sysprepTimeoutMinutes werkt alleen bij buildMethod vm' 'Image Builder voert sysprep zelf uit: geen wachttijd'
    $aibLab = & $load 'rise-test-aib.json'
    $aibLab.buildVm | Add-Member -NotePropertyName continueAfterStepFailure -NotePropertyValue $true
    $aibLab.buildVm | Add-Member -NotePropertyName sysprepLab -NotePropertyValue (& $lab)
    Assert-Throws { Assert-ImageConfig -ConfigText ($aibLab | ConvertTo-Json -Depth 10) } 'sysprepLab werkt alleen bij buildMethod vm' 'en geen lab bij Image Builder'

    # De instellingen: zonder wachttijd en lab is er niets; de standaard van de proef is 8 minuten; control zet Account vooraan. De strategie van de gewone Capture is
    # standaard StartProcess (zonder sleutel).
    $plain = Get-SysprepSettings -Config (Read-ImageConfig -Path 'image/config/rise-test.json' -CheckPacks)
    Assert-True ($null -eq $plain.TimeoutMinutes -and $null -eq $plain.Lab) 'rise-test.json heeft geen wachttijd en geen lab: Prepare-Capture.ps1 krijgt zijn eigen standaard'
    Assert-Equal 'StartProcess' $plain.Strategy 'rise-test.json noemt geen strategie: de gewone Capture gebruikt de standaard StartProcess'
    Assert-True ($null -eq (Get-OptionalProperty -InputObject (Read-ImageConfig -Path 'image/config/rise-test.json' -CheckPacks).buildVm -Name 'sysprepStrategy')) 'en de sleutel staat er niet in'
    $inMemory = Get-SysprepSettings -Config ([pscustomobject]@{ buildVm = [pscustomobject]@{ sysprepLab = [pscustomobject]@{ strategies = @('System', 'AccountXaml') } } })
    Assert-Equal 8 $inMemory.Lab.TimeoutMinutes 'de standaard van een proef is 8 minuten'
    Assert-Equal 'System,AccountXaml' ($inMemory.Lab.Strategies -join ',') 'de volgorde van de configuratie blijft'
    Assert-True (-not $inMemory.Lab.Control) 'control is standaard onwaar'
    $controlMemory = Get-SysprepSettings -Config ([pscustomobject]@{ buildVm = [pscustomobject]@{ sysprepLab = [pscustomobject]@{ control = $true; strategies = @('System', 'AccountXaml') } } })
    Assert-Equal 'Account,System,AccountXaml' ($controlMemory.Lab.Strategies -join ',') 'met control staat Account vooraan, ook als de lijst haar niet noemt'
    $controlInList = Get-SysprepSettings -Config ([pscustomobject]@{ buildVm = [pscustomobject]@{ sysprepLab = [pscustomobject]@{ control = $true; strategies = @('System', 'Account') } } })
    Assert-Equal 'System,Account' ($controlInList.Lab.Strategies -join ',') 'staat Account al in de lijst, dan blijft de volgorde van de configuratie'
    Assert-Throws { Get-SysprepSettings -Config ([pscustomobject]@{ buildVm = [pscustomobject]@{ sysprepLab = [pscustomobject]@{ strategies = @('Onbekend') } } }) } 'kent de strategie' 'een onbekende strategie wordt ook buiten het schema geweigerd'

    # De rooktest en de controlerun.
    $smoke = Read-ImageConfig -Path 'image/config/rise-smoke.json' -CheckPacks
    $smokeSettings = Get-SysprepSettings -Config $smoke
    Assert-Equal 8 $smokeSettings.TimeoutMinutes 'de rooktest wacht hoogstens 8 minuten op sysprep'
    Assert-True ($null -ne $smokeSettings.Lab -and -not $smokeSettings.Lab.Control) 'de rooktest heeft het lab, zonder control'
    Assert-Equal 'TaskS4U,TaskBuiltinAdmin,StartProcessBuiltinAdmin' ($smokeSettings.Lab.Strategies -join ',') 'met de strategieen TaskS4U, TaskBuiltinAdmin en StartProcessBuiltinAdmin, in die volgorde (StartProcess is de strategie van de gewone Capture)'
    Assert-Equal 'StartProcess' $smokeSettings.Strategy 'de gewone Capture van de rooktest draait met StartProcess (buildVm.sysprepStrategy)'
    Assert-Equal 'StartProcess' ([string] $smoke.buildVm.sysprepStrategy) 'ook in de configuratie zelf'
    Assert-Equal 5 $smokeSettings.Lab.TimeoutMinutes 'van 5 minuten'
    Assert-Equal 120 ([int] $smoke.buildVm.buildTimeoutMinutes) 'en 120 minuten bouwtijd'
    $controlConfig = Read-ImageConfig -Path 'image/config/rise-smoke-control.json' -CheckPacks
    $controlSettings = Get-SysprepSettings -Config $controlConfig
    Assert-True ($controlSettings.Lab.Control) 'rise-smoke-control.json is de controlerun'
    Assert-Equal 'Account,TaskS4U,StartProcess,TaskBuiltinAdmin,StartProcessBuiltinAdmin,System' ($controlSettings.Lab.Strategies -join ',') 'met Account eerst en System als laatste'
    Assert-True ($null -eq (Get-OptionalProperty -InputObject $controlConfig.buildVm -Name 'sysprepStrategy')) 'de controlerun heeft geen gewone Capture en dus geen sysprepStrategy'
    Assert-Equal 5 $controlSettings.Lab.TimeoutMinutes 'van 5 minuten'
    Assert-True (-not (Get-PostBuildSettings -Config $controlConfig).Enabled) 'zonder de tests na de build'
    Assert-Equal 'rise-testapp' ($controlConfig.packs -join ',') 'met het pakket dat het schema eist'
    Assert-True ((Get-OptionalProperty -InputObject $controlConfig.buildVm -Name 'continueAfterStepFailure' -Default $false) -eq $true) 'in de diagnosemodus'
    $expected = & $load 'rise-smoke.json'
    $expected.buildVm.sysprepLab.control = $true
    $expected.buildVm.sysprepLab.strategies = @('Account', 'TaskS4U', 'StartProcess', 'TaskBuiltinAdmin', 'StartProcessBuiltinAdmin', 'System')
    $expected.buildVm.PSObject.Properties.Remove('sysprepStrategy')
    $expected.postBuild.enabled = $false
    # De controlerun heeft geen tests na de build en dus geen test-VM: het veiligheidsnet van rise-smoke.json hoort er niet in.
    $expected.postBuild.PSObject.Properties.Remove('safetyNetMinutes')
    Assert-Equal ($expected | ConvertTo-Json -Depth 10 -Compress) ((& $load 'rise-smoke-control.json') | ConvertTo-Json -Depth 10 -Compress) 'rise-smoke-control.json is rise-smoke.json met control, de zes strategieen, zonder sysprepStrategy en met postBuild uit (zonder veiligheidsnet), en verder niets'

    # rise-smoke-test.json is voor mode test (een bestaande versie testen): rise-smoke.json met een korte tijd voor de eerste start, zodat een mislukking snel blijkt. Het beschrijft de
    # bestaande versie 2026.12.2, die met het plafond exam.example.nl is gebouwd, en beproeft geen sites: postBuild.sites is leeg (het testprofiel heeft dan geen sites). Het veiligheidsnet
    # van de test-VM (postBuild.safetyNetMinutes 12) staat ook in rise-smoke.json, voor de volgende volle build; rise-test.json heeft het niet.
    $testExpected = & $load 'rise-smoke.json'
    $testExpected.postBuild.firstBootTimeoutMinutes = 10
    $testExpected.edge.allowedSites = @('exam.example.nl')
    $testExpected.postBuild.PSObject.Properties.Remove('safetyNetMinutes')
    $testExpected.postBuild | Add-Member -NotePropertyName sites -NotePropertyValue @()
    $testExpected.postBuild | Add-Member -NotePropertyName safetyNetMinutes -NotePropertyValue 12
    Assert-Equal ($testExpected | ConvertTo-Json -Depth 10 -Compress) ((& $load 'rise-smoke-test.json') | ConvertTo-Json -Depth 10 -Compress) 'rise-smoke-test.json is rise-smoke.json met firstBootTimeoutMinutes 10, het plafond exam.example.nl van de bestaande versie, postBuild.sites leeg en postBuild.safetyNetMinutes 12, en verder niets'
    $testConfig = Read-ImageConfig -Path 'image/config/rise-smoke-test.json' -CheckPacks
    $testPostBuild = Get-PostBuildSettings -Config $testConfig
    Assert-True ($testPostBuild.Enabled) 'mode test heeft postBuild.enabled nodig: het staat aan'
    Assert-Equal 10 $testPostBuild.FirstBootTimeoutMinutes 'de eerste start krijgt 10 minuten'
    Assert-Equal 12 $testPostBuild.SafetyNetMinutes 'het veiligheidsnet gaat na 12 minuten af'
    Assert-Equal 'rise_exam_primary' ($testPostBuild.Galleries -join ',') 'een test-VM, uit de primaire gallery'
    Assert-Equal 12 (Get-PostBuildSettings -Config (& $load 'rise-smoke.json')).SafetyNetMinutes 'rise-smoke.json (de volgende volle build) heeft het veiligheidsnet van 12 minuten'
    foreach ($plain in 'rise-test.json', 'rise-smoke-control.json', 'rise-test-aib.json') {
        Assert-Equal 0 (Get-PostBuildSettings -Config (& $load $plain)).SafetyNetMinutes "$plain heeft het veiligheidsnet niet"
    }

    # Alle zeven strategieen zijn toegestaan (schema en Get-SysprepSettings); een achtste of een dubbele niet.
    $all = & $load 'rise-test.json'
    $all.buildVm | Add-Member -NotePropertyName continueAfterStepFailure -NotePropertyValue $true
    $all.buildVm | Add-Member -NotePropertyName sysprepLab -NotePropertyValue ([pscustomobject]@{ strategies = @('Account', 'AccountXaml', 'System', 'TaskS4U', 'StartProcess', 'TaskBuiltinAdmin', 'StartProcessBuiltinAdmin') })
    Assert-ImageConfig -ConfigText ($all | ConvertTo-Json -Depth 10)
    Assert-Equal 'Account,AccountXaml,System,TaskS4U,StartProcess,TaskBuiltinAdmin,StartProcessBuiltinAdmin' ((Get-SysprepSettings -Config $all).Lab.Strategies -join ',') 'alle zeven in de volgorde van de configuratie'
    $unknown = & $load 'rise-test.json'
    $unknown.buildVm | Add-Member -NotePropertyName continueAfterStepFailure -NotePropertyValue $true
    $unknown.buildVm | Add-Member -NotePropertyName sysprepLab -NotePropertyValue ([pscustomobject]@{ strategies = @('TaskS4U', 'StartProcesss') })
    Assert-Throws { Assert-ImageConfig -ConfigText ($unknown | ConvertTo-Json -Depth 10) } 'schema' 'een onbekende strategie wordt door het schema geweigerd'
    $double = & $load 'rise-test.json'
    $double.buildVm | Add-Member -NotePropertyName continueAfterStepFailure -NotePropertyValue $true
    $double.buildVm | Add-Member -NotePropertyName sysprepLab -NotePropertyValue ([pscustomobject]@{ strategies = @('TaskS4U', 'TaskS4U') })
    Assert-Throws { Assert-ImageConfig -ConfigText ($double | ConvertTo-Json -Depth 10) } 'schema' 'een strategie twee keer wordt geweigerd'
    $slugs = @('Account', 'AccountXaml', 'System', 'TaskS4U', 'StartProcess', 'TaskBuiltinAdmin', 'StartProcessBuiltinAdmin') | ForEach-Object { Get-SysprepLabSlug -Strategy $_ }
    Assert-Equal 'account,account-xaml,system,task-s4u,start-process,task-builtin-admin,start-process-builtin-admin' ($slugs -join ',') 'de namen van de stappen per strategie'

    # De strategie van de gewone Capture (buildVm.sysprepStrategy): de productieset Account, TaskS4U en StartProcess, standaard StartProcess. AccountXaml, System, TaskBuiltinAdmin en
    # StartProcessBuiltinAdmin zijn alleen voor het lab.
    foreach ($name in 'Account', 'TaskS4U', 'StartProcess') {
        $allowed = & $load 'rise-test.json'
        $allowed.buildVm | Add-Member -NotePropertyName sysprepStrategy -NotePropertyValue $name
        Assert-ImageConfig -ConfigText ($allowed | ConvertTo-Json -Depth 10)
        Assert-Equal $name (Get-SysprepSettings -Config $allowed).Strategy ('de strategie ' + $name + ' komt in de instellingen')
    }
    foreach ($name in 'AccountXaml', 'System', 'TaskBuiltinAdmin', 'StartProcessBuiltinAdmin', 'Onbekend', 'startprocess') {
        $refused = & $load 'rise-test.json'
        $refused.buildVm | Add-Member -NotePropertyName sysprepStrategy -NotePropertyValue $name
        Assert-Throws { Assert-ImageConfig -ConfigText ($refused | ConvertTo-Json -Depth 10) } 'schema' ('de strategie ' + $name + ' is er niet voor de gewone Capture (schema)')
        Assert-Throws { Get-SysprepSettings -Config $refused } 'kent de strategie' ('en ook buiten het schema geweigerd: ' + $name)
    }
    Assert-Equal 'StartProcess' (Get-SysprepSettings -Config ([pscustomobject]@{ buildVm = [pscustomobject]@{ size = 'Standard_D4ds_v5' } })).Strategy 'zonder sleutel is de standaard StartProcess'
    $aibStrategy = & $load 'rise-test-aib.json'
    $aibStrategy.buildVm | Add-Member -NotePropertyName sysprepStrategy -NotePropertyValue 'StartProcess'
    Assert-Throws { Assert-ImageConfig -ConfigText ($aibStrategy | ConvertTo-Json -Depth 10) } 'sysprepStrategy werkt alleen bij buildMethod vm' 'Image Builder voert sysprep zelf uit: geen strategie'
}

Invoke-ImageTest -Name 'Stappen: de lijst van de bouw-VM heeft dezelfde namen, soorten en volgorde als de customizers van image-template.bicep' -Action {
    $text = (Get-Content -LiteralPath (Join-Path $bicepDirectory 'image-template.bicep') | Where-Object { $_ -notmatch '^\s*//' }) -join "`n"
    $listFromBicep = {
        param([string] $Variable)
        $block = [regex]::Match($text, "(?ms)^var $Variable = \[\r?\n(?<body>.*?)^\]")
        Assert-True $block.Success "var $Variable staat in image-template.bicep"
        @([regex]::Matches($block.Groups['body'].Value, "type: '(?<type>[A-Za-z]+)'\s+name: '(?<name>[a-z0-9-]+)'") | ForEach-Object { "$($_.Groups['type'].Value):$($_.Groups['name'].Value)" })
    }
    Assert-True ($text.Contains('customize: concat(updateCustomizers, afterUpdateCustomizers, installCustomizers, postPackCustomizers)')) 'de volgorde van de groepen in het sjabloon'
    $config = Read-ImageConfig -Path 'image/config/rise-test.json' -CheckPacks
    $manifest = '{"schemaVersion":1,"commit":"' + $sha + '","generatedUtc":"2026-12-21T20:00:00Z","files":[]}'
    $postPack = @(
        [pscustomobject]@{ name = 'beleid'; scriptUri = "https://raw.githubusercontent.com/tinodo/rise/$sha/image/payload/steps/policy.ps1"; sha256Checksum = ('c' * 64); arguments = @() },
        [pscustomobject]@{ name = 'lockdown'; scriptUri = "https://raw.githubusercontent.com/tinodo/rise/$sha/image/payload/steps/lockdown.ps1"; sha256Checksum = ('d' * 64); arguments = @() })
    $update = [pscustomobject]@{ scriptUri = "https://raw.githubusercontent.com/tinodo/rise/$sha/image/build/vm/Update-Windows.ps1"; sha256Checksum = ('e' * 64) }
    $steps = @(Get-ImageBuildStepList -Config $config -Repository 'tinodo/rise' -CommitSha $sha -ImageVersion '2026.12.2' -ManifestJson $manifest `
            -PayloadScriptSha256 ('b' * 64) -PostPackSteps $postPack -UpdateWindowsScript $update)
    $expected = @(& $listFromBicep 'updateCustomizers') + @('PowerShell:verify-windows-build') + @(& $listFromBicep 'installCustomizers') +
        @('File:file-beleid', 'PowerShell:beleid', 'File:file-lockdown', 'PowerShell:lockdown')
    Assert-Equal ($expected -join ',') (@($steps | ForEach-Object { "$($_['type']):$($_['name'])" }) -join ',') 'namen, soorten en volgorde zijn gelijk aan die van het sjabloon'
    Assert-Equal 'PowerShell:lockdown' (@($steps | ForEach-Object { "$($_['type']):$($_['name'])" })[-1]) 'de lockdown is de laatste stap'

    # De vaste getallen en de argumenten van het payload-script zijn dezelfde als in het sjabloon.
    Assert-True ($text -match "param restartTimeout string = '$([regex]::Escape($script:BuildRestartTimeout))'") 'de wachttijd van een herstart'
    Assert-True ($text -match "param windowsUpdateLimit int = $($script:WindowsUpdateLimit)\b") 'de limiet van Windows Update'
    $patterns = @([regex]::Matches($text, "exclude:\`$_\.Title -like \\'(?<p>[^\\]+)\\'") | ForEach-Object { $_.Groups['p'].Value })
    Assert-Equal (@($script:WindowsUpdateExcludeTitles) -join '|') ($patterns -join '|') 'de uitsluitingen van Windows Update'
    Assert-True ($text -match "var tempDirectory = '$([regex]::Escape($script:BuildTempDirectory.Replace('\', '\\')))'") 'de tijdelijke map'
    Assert-True ($text -match "var packsScriptPath = '$([regex]::Escape($script:BuildPacksScriptPath.Replace('\', '\\')))'") 'het script voor de pakketten'
    Assert-True ($text -match "var manifestChunkSize = $($script:BuildManifestChunkSize)\b") 'de stukken van het manifest'
    $bicepArguments = [regex]::Match($text, "var payloadArguments = '(?<a>.*)'\r?\n").Groups['a'].Value.Replace("\'", "'")
    $install = @($steps | Where-Object { $_['name'] -eq 'install-payload' })[0]
    $last = [string] @($install['inline'])[-1]
    $manifestSha = Get-BytesSha256Hex -Bytes ([Text.Encoding]::UTF8.GetBytes($manifest))
    $shape = $last.Replace("'tinodo/rise'", "'`${repository}'").Replace("'$sha'", "'`${commitSha}'").Replace("'$($script:BuildTempDirectory)\rise-manifest.json'", "'`${manifestPath}'").Replace("'$manifestSha'", "'`${manifestSha256}'").Replace("'2026.12.2'", "'`${imageVersion}'")
    Assert-Equal "& '$($script:BuildTempDirectory)\rise-install-payload.ps1' $bicepArguments -Class all" $shape 'het payload-script krijgt dezelfde argumenten als in het sjabloon'
    $bicepFinal = [regex]::Match($text, "var finalPayloadArguments = '(?<a>.*)'\r?\n").Groups['a'].Value
    Assert-Equal '${payloadArguments} -Class all -SkipBuildFolder \''vm\'',\''packs\'' -Clean' $bicepFinal.Replace("''", "''") 'de laatste payload-stap heeft dezelfde extra argumenten'
    $final = @($steps | Where-Object { $_['name'] -eq 'install-payload-final' })[0]
    Assert-True ([string] @($final['inline'])[-2] -match " -Class all -SkipBuildFolder 'vm','packs' -Clean$") 'de laatste payload-stap sluit de mappen vm en packs uit en ruimt eerst op'
    $packs = @($steps | Where-Object { $_['name'] -eq 'install-packs' })[0]
    Assert-Equal "& '$($script:BuildPacksScriptPath)' -Apply -Packs @('rise-testapp')" ([string] @($packs['inline'])[-1]) 'de pakketten'
}

Invoke-ImageTest -Name 'Stappen: zonder Windows Update vallen de drie stappen eromheen weg en het buildnummer blijft gecontroleerd' -Action {
    $config = Read-ImageConfig -Path 'image/config/rise-smoke.json' -CheckPacks
    $manifest = '{"schemaVersion":1,"commit":"' + $sha + '","generatedUtc":"2026-12-21T20:00:00Z","files":[]}'
    $steps = @(Get-ImageBuildStepList -Config $config -Repository 'tinodo/rise' -CommitSha $sha -ImageVersion '2026.12.2' -ManifestJson $manifest -PayloadScriptSha256 ('b' * 64))
    $names = @($steps | ForEach-Object { $_['name'] })
    Assert-Equal 'verify-windows-build,file-install-payload,install-payload,install-packs,file-install-payload-final,install-payload-final' ($names -join ',') 'alleen de stappen van RISE'
    $vm = Read-ImageConfig -Path 'image/config/rise-test.json' -CheckPacks
    Assert-Throws { Get-ImageBuildStepList -Config $vm -Repository 'tinodo/rise' -CommitSha $sha -ImageVersion '2026.12.2' -ManifestJson $manifest -PayloadScriptSha256 ('b' * 64) } 'Update-Windows.ps1' 'met Windows Update aan is het script nodig'
    Assert-Throws { Get-ImageBuildStepList -Config $vm -Repository 'tinodo/rise' -CommitSha 'main' -ImageVersion '2026.12.2' -ManifestJson $manifest -PayloadScriptSha256 ('b' * 64) -UpdateWindowsScript ([pscustomobject]@{ scriptUri = 'x'; sha256Checksum = 'y' }) } 'commit-SHA' 'een branchnaam is geen commit'
}

Write-TestSummary
