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

@description('De features voor schijfcontrollers van de definitie, door de pipeline gevuld (zie Resolve-DiskControllerFeature in image/build/ImageBuild.Lib.ps1): een lege lijst bij alleen SCSI, anders een object met name DiskControllerTypes, value SCSI,NVMe en startsAtVersion (de eerste versie die NVMe ondersteunt). Gemeten op 30 december 2026 (az rest, API 2026-03-03): NVMe toevoegen aan een bestaande definitie lukt alleen met startsAtVersion, en een uitrol die een bestaande feature weglaat wordt geweigerd, dus de pipeline behoudt wat de definitie al heeft. De waarde SCSI,NVMe slaat de dienst op als SCSI, NVMe. De eigenschap heet DiskControllerTypes (Learn, NVMe-FAQ voor externe schijven; de Windows 11-image van het Marketplace toont dezelfde eigenschap).')
param diskControllerFeatures array = []

@description('Moet true zijn als een bestaande definitie andere features krijgt (REST-referentie van galleries/images). De pipeline zet het altijd op true.')
param allowUpdateImage bool = false

var securityFeature = [
  {
    name: 'SecurityType'
    value: 'TrustedLaunchSupported'
  }
]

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
    features: concat(securityFeature, diskControllerFeatures)
    allowUpdateImage: allowUpdateImage
  }
}

output galleryName string = gallery.name
output imageDefinitionName string = imageDefinition.name
