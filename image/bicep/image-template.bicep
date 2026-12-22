// Image Builder-sjabloon voor het examenimage (API 2025-10-01).
// De volgorde van de stappen volgt besluit 13: herstart, Windows Update, herstart, controle van het Windows-buildnummer,
// RISE-bestanden, pakketten, RISE-bestanden opnieuw (zodat een pakket ze niet kan verzwakken) en dan de stappen voor schil, beleid,
// eerste start en lockdown. Elke stap na de pakketten is een File-stap en een PowerShell-stap die het script met -Apply aanroept.
// Die stappen maakt ImageBuild.Lib.ps1 kant-en-klaar (een test voert de regels uit); dit bestand voegt ze alleen toe.
// De bouwmap C:\RISE-build gaat pas weg in de lockdown, de laatste stap.
// Na de laatste stap volgt geen herstart: de verborgen laatste stap van Image Builder voert sysprep uit.
// Er is geen stagingResourceGroup: Image Builder maakt die zelf (IT_<resource group>_<sjabloon>_<guid>).
// De resource group van dit sjabloon moet daarom met rg-rise beginnen, zodat het verwijderscript de IT_-groep herkent.
targetScope = 'resourceGroup'

param location string
param templateName string = 'it-rise'
param tags object = {}
param managedResourceTags object = tags

param aibIdentityResourceGroup string
param aibIdentityName string

param sourcePublisher string
param sourceOffer string
param sourceSku string
param sourceVersion string = 'latest'

param vmSize string
@description('0 gebruikt de standaardgrootte van de schijf. Een grotere waarde laat de schijf groeien; kleiner kan niet.')
param osDiskSizeGB int = 0
param buildTimeoutInMinutes int = 240

@allowed([
  'own'
  'managed'
])
param networkMode string = 'own'
param networkResourceGroup string = ''
param virtualNetworkName string = ''
param buildSubnetName string = ''
param containerInstanceSubnetName string = ''

param imageDefinitionName string
@description('Versie in de vorm jjjj.m.n, zonder voorloopnul.')
param imageVersion string
@description('Lijst met objecten: name, resourceGroup en targetRegions (name en replicaCount). Een SharedImage-uitvoer per gallery.')
param galleries array
param excludeFromLatest bool = true
param artifactTags object = {}

@description('Eigenaar en naam van de repository, bijvoorbeeld eigenaar/naam.')
param repository string
@description('Volledige commit-SHA waarvan de build alle bestanden ophaalt.')
param commitSha string
param payloadScriptUri string
param payloadScriptSha256 string
@description('Inhoud van manifest.json als base64. De VM schrijft het bestand en controleert de SHA-256.')
param manifestBase64 string
param manifestSha256 string
param packs array

@description('Stappen direct na Windows Update en de herstart, kant-en-klaar: de controle van het Windows-buildnummer (zie ImageBuild.Lib.ps1).')
param afterUpdateCustomizers array = []
@description('Stappen na de pakketten, kant-en-klaar, in volgorde: schil, beleid, eerste start en lockdown. Per stap een File-stap en een PowerShell-stap die het script met -Apply aanroept (zie ImageBuild.Lib.ps1). De laatste stap is de lockdown.')
param postPackCustomizers array = []

param restartTimeout string = '10m'
param windowsUpdateSearchCriteria string = 'IsInstalled=0'
param windowsUpdateFilters array = [
  'exclude:$_.Title -like \'*Preview*\''
  'exclude:$_.Title -like \'*Feature update*\''
  'include:$true'
]
param windowsUpdateLimit int = 100

var aibIdentityId = resourceId(subscription().subscriptionId, aibIdentityResourceGroup, 'Microsoft.ManagedIdentity/userAssignedIdentities', aibIdentityName)

var tempDirectory = 'C:\\Windows\\Temp'
var payloadScriptPath = '${tempDirectory}\\rise-install-payload.ps1'
var payloadScriptFinalPath = '${tempDirectory}\\rise-install-payload-final.ps1'
var manifestPath = '${tempDirectory}\\rise-manifest.json'
var packsScriptPath = 'C:\\RISE-build\\vm\\Install-Packs.ps1'

var manifestChunkSize = 1000
var manifestChunkCount = (length(manifestBase64) + manifestChunkSize - 1) / manifestChunkSize
var manifestChunks = [for i in range(0, manifestChunkCount): substring(manifestBase64, i * manifestChunkSize, min(manifestChunkSize, length(manifestBase64) - i * manifestChunkSize))]

var manifestChunkLines = [for chunk in manifestChunks: '$m += \'${chunk}\'']
var writeManifestLines = concat(
  [
    '$ErrorActionPreference = \'Stop\''
    '$m = \'\''
  ],
  manifestChunkLines,
  [
    '[IO.File]::WriteAllBytes(\'${manifestPath}\', [Convert]::FromBase64String($m))'
  ]
)

var payloadArguments = '-Apply -Repository \'${repository}\' -CommitSha \'${commitSha}\' -ManifestPath \'${manifestPath}\' -ManifestSha256 \'${manifestSha256}\' -ImageVersion \'${imageVersion}\''
var packList = join(map(packs, pack => '\'${pack}\''), ',')

// Na de pakketten (die als beheerder draaien) haalt deze stap alles opnieuw op wat de stappen erna lezen en controleert elke SHA-256:
// de scripts van RISE, de bron van de schil, de bronnen en de generatoren van het beleid en de configuratie. Alleen de mappen vm en
// packs onder de bouwmap blijven buiten beeld: ze zijn na de pakketten niet meer nodig. -Clean verwijdert eerst wat er stond, zodat een
// pakket ook geen bestand kan hebben toegevoegd. De bouwmap zelf gaat pas weg in de lockdown.
var finalPayloadArguments = '${payloadArguments} -Class all -SkipBuildFolder \'vm\',\'packs\' -Clean'

var updateCustomizers = [
  {
    type: 'WindowsRestart'
    name: 'restart-before-updates'
    restartTimeout: restartTimeout
  }
  {
    type: 'WindowsUpdate'
    name: 'windows-update'
    searchCriteria: windowsUpdateSearchCriteria
    filters: windowsUpdateFilters
    updateLimit: windowsUpdateLimit
  }
  {
    type: 'WindowsRestart'
    name: 'restart-after-updates'
    restartTimeout: restartTimeout
  }
]

var installCustomizers = [
  {
    type: 'File'
    name: 'file-install-payload'
    sourceUri: payloadScriptUri
    sha256Checksum: payloadScriptSha256
    destination: payloadScriptPath
  }
  {
    type: 'PowerShell'
    name: 'install-payload'
    runElevated: true
    runAsSystem: true
    inline: concat(writeManifestLines, [
      '& \'${payloadScriptPath}\' ${payloadArguments} -Class all'
    ])
  }
  {
    type: 'PowerShell'
    name: 'install-packs'
    runElevated: true
    runAsSystem: true
    inline: [
      '$ErrorActionPreference = \'Stop\''
      '& \'${packsScriptPath}\' -Apply -Packs @(${packList})'
    ]
  }
  {
    type: 'File'
    name: 'file-install-payload-final'
    sourceUri: payloadScriptUri
    sha256Checksum: payloadScriptSha256
    destination: payloadScriptFinalPath
  }
  {
    type: 'PowerShell'
    name: 'install-payload-final'
    runElevated: true
    runAsSystem: true
    inline: concat(writeManifestLines, [
      '& \'${payloadScriptFinalPath}\' ${finalPayloadArguments}'
      'Remove-Item -LiteralPath \'${manifestPath}\', \'${payloadScriptPath}\', \'${payloadScriptFinalPath}\' -Force -ErrorAction SilentlyContinue'
    ])
  }
]

resource imageTemplate 'Microsoft.VirtualMachineImages/imageTemplates@2025-10-01' = {
  name: templateName
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${aibIdentityId}': {}
    }
  }
  properties: {
    buildTimeoutInMinutes: buildTimeoutInMinutes
    managedResourceTags: managedResourceTags
    source: {
      type: 'PlatformImage'
      publisher: sourcePublisher
      offer: sourceOffer
      sku: sourceSku
      version: sourceVersion
    }
    vmProfile: {
      vmSize: vmSize
      osDiskSizeGB: osDiskSizeGB
      vnetConfig: networkMode == 'own' ? {
        subnetId: resourceId(subscription().subscriptionId, networkResourceGroup, 'Microsoft.Network/virtualNetworks/subnets', virtualNetworkName, buildSubnetName)
        containerInstanceSubnetId: resourceId(subscription().subscriptionId, networkResourceGroup, 'Microsoft.Network/virtualNetworks/subnets', virtualNetworkName, containerInstanceSubnetName)
      } : null
    }
    customize: concat(updateCustomizers, afterUpdateCustomizers, installCustomizers, postPackCustomizers)
    distribute: [for (gallery, index) in galleries: {
      type: 'SharedImage'
      runOutputName: 'gallery-${index + 1}'
      galleryImageId: resourceId(subscription().subscriptionId, gallery.resourceGroup, 'Microsoft.Compute/galleries/images/versions', gallery.name, imageDefinitionName, imageVersion)
      excludeFromLatest: excludeFromLatest
      artifactTags: artifactTags
      targetRegions: gallery.targetRegions
    }]
  }
}

output templateName string = imageTemplate.name
