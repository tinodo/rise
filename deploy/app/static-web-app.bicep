// De demo van de app op voorbeeldgegevens: een gratis Static Web App met de meegeleverde functions, zonder vaste kosten.
targetScope = 'resourceGroup'

@description('Naam van de statische web-app.')
param naam string = 'swa-rise-app-demo'

@description('Regio van de statische web-app.')
@allowed([
  'westeurope'
  'centralus'
  'eastus2'
  'westus2'
  'eastasia'
])
param locatie string = 'westeurope'

resource app 'Microsoft.Web/staticSites@2024-04-01' = {
  name: naam
  location: locatie
  tags: {
    'rise-owner': 'rise'
    workload: 'rise'
  }
  sku: {
    name: 'Free'
    tier: 'Free'
  }
  properties: {
    allowConfigFileUpdates: true
    stagingEnvironmentPolicy: 'Disabled'
  }
}

output appNaam string = app.name
