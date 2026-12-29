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

@description('Schijfcontrollers die de definitie noemt: SCSI of SCSI en NVMe. De pipeline vult dit uit de configuratie (diskControllers). Bij alleen SCSI schrijft dit bestand geen eigenschap voor schijfcontrollers. De eigenschap heet DiskControllerTypes en de waarde SCSI,NVMe (Learn, NVMe-FAQ voor externe schijven; de Windows 11-image van het Marketplace toont dezelfde eigenschap met de waarde SCSI, NVMe, gemeten op 29 december 2026).')
param diskControllerTypes array = [ 'SCSI' ]

@description('Moet true zijn als een bestaande definitie andere features krijgt (REST-referentie van galleries/images). De pipeline zet het altijd op true: de definitie volgt de configuratie.')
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
    name: 'DiskControllerTypes'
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
