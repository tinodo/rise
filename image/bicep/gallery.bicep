// Azure Compute Gallery met een image-definitie voor het examenimage.
// De resource group en het slot tegen verwijderen maakt de eenmalige installatie; dit bestand maakt ze niet.
targetScope = 'resourceGroup'

param location string
param galleryName string
param imageDefinitionName string
param tags object = {}

param galleryDescription string = 'Galerie voor het RISE-examenimage'
param imagePublisher string = 'RISE'
param imageOffer string = imageDefinitionName
param imageSku string

@description('Schijfcontrollers die de definitie noemt: SCSI of SCSI en NVMe. Voeg NVMe pas toe als de versie er in een test mee is gestart (besluit 16). Bij alleen SCSI schrijft dit bestand geen eigenschap voor schijfcontrollers.')
param diskControllerTypes array = [ 'SCSI' ]

@description('Naam van de eigenschap voor schijfcontrollers in features. De NVMe-FAQ van Learn noemt DiskControllerTypes, de pagina over Compute Galleries noemt DiskControllerType. Niet vastgesteld; de eerste uitrol met NVMe controleert de naam.')
param diskControllerFeatureName string = 'DiskControllerTypes'

@description('Moet true zijn als een bestaande definitie nieuwe features krijgt.')
param allowUpdateImage bool = false

var withNvme = contains(diskControllerTypes, 'NVMe')
var securityFeature = [
  {
    name: 'SecurityType'
    value: 'TrustedLaunchSupported'
  }
]
var diskControllerFeature = withNvme ? [
  {
    name: diskControllerFeatureName
    value: join(diskControllerTypes, ',')
  }
] : []

resource gallery 'Microsoft.Compute/galleries@2026-03-03' = {
  name: galleryName
  location: location
  tags: tags
  properties: {
    description: galleryDescription
  }
}

resource imageDefinition 'Microsoft.Compute/galleries/images@2026-03-03' = {
  parent: gallery
  name: imageDefinitionName
  location: location
  tags: tags
  properties: {
    osType: 'Windows'
    osState: 'Generalized'
    hyperVGeneration: 'V2'
    architecture: 'x64'
    identifier: {
      publisher: imagePublisher
      offer: imageOffer
      sku: imageSku
    }
    features: concat(securityFeature, diskControllerFeature)
    allowUpdateImage: allowUpdateImage
  }
}

output galleryName string = gallery.name
output imageDefinitionName string = imageDefinition.name
