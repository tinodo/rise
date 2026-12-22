// Bouw-VM voor de bouwmethode zonder Image Builder (buildMethod vm). De pipeline bouwt het image op deze VM met Run Command en
// legt de VM daarna vast in de galleries. Er is bewust geen opslagonderdeel van ons: geen account, geen container, geen deelbare
// toegang en geen bestandsshare. De boot diagnostics zijn de beheerde variant, die Azure zelf beheert. De scripts staan in de
// aanroep van Run Command zelf en de bestanden van RISE haalt de VM op van GitHub, op een vaste commit, met een controlesom.
// De VM is een Gen2-VM met het standaard beveiligingstype en bewust GEEN Trusted Launch: er staat geen securityProfile in. Een
// capture van een Trusted Launch-VM bevat de guest state van de VM, vraagt een imagedefinitie met SecurityType TrustedLaunch en geeft
// alleen Trusted Launch-VM's (Learn, Trusted launch, "Trusted launch VM images"). Een Gen2-bron zonder Trusted Launch in een
// imagedefinitie met TrustedLaunchSupported (zoals gallery.bicep die maakt) laat beide toe; dat is ook de route van Image Builder.
// Zonder securityProfile maakt API-versie 2025-04-01 een VM zonder Trusted Launch (Learn, "Existing behavior"); de pipeline
// leest na de uitrol het beveiligingstype terug en stopt als het toch TrustedLaunch is. De test-VM (test-vm.bicep) is wel een
// Trusted Launch-VM, uit de versie in de gallery.
// De VM heeft licentietype Windows_Client en geen openbaar IP-adres op de NIC. Er is geen RDP-route: het subnet heeft een NSG
// zonder eigen regels, dus alleen de standaardregels van Azure, die al het inkomende verkeer van buiten het netwerk weigeren. De VM
// heeft geen identiteit en geen extensies; een beleid van het subscription kan die toevoegen, en de pipeline verwijdert de
// extensies voordat de VM wordt vastgelegd.
// De NSG staat in dezelfde aanvraag als het netwerk: een beleid dat subnets zonder NSG weigert (zoals "Subnets should have a Network
// Security Group" in de Azure landing zones) weigert anders het hele netwerk.
// Het netwerk heeft een NAT gateway met een Standard-IP-adres voor het uitgaande verkeer (Windows Update, GitHub en de Run Command-
// extensie): een nieuw netwerk heeft sinds 31 maart 2026 geen standaard uitgaande verbinding (Learn), dus defaultOutboundAccess
// staat uit. Alles staat in de resource group van de run en verdwijnt met die groep.
// De schijf en de NIC gaan mee als de VM wordt verwijderd (deleteOption Delete).
targetScope = 'resourceGroup'

param location string
param tags object = {}

param vmName string = 'vm-risebuild'
@maxLength(15)
param computerName string = 'risebuild'
param vmSize string

@description('0 gebruikt de standaardgrootte van de schijf van de image. Een grotere waarde laat de schijf groeien; kleiner kan niet.')
param osDiskSizeGB int = 0
param osDiskType string = 'Premium_LRS'

param networkName string = 'vnet-risebuild'
param addressSpace string = '10.241.0.0/24'
param subnetName string = 'snet-build'
param subnetPrefix string = '10.241.0.0/26'
param natGatewayName string = '${networkName}-nat'
param publicIpName string = '${networkName}-nat-pip'
param networkSecurityGroupName string = '${networkName}-${subnetName}-nsg'

param imagePublisher string
param imageOffer string
param imageSku string
@description('Een exacte versie, zoals de Marketplace die voor latest geeft (bijvoorbeeld 26200.1234.5678). Nooit latest: de pipeline legt de exacte versie vast.')
param imageVersion string

param adminUsername string = 'risebuilder'
@secure()
@description('Willekeurig, voor deze VM gemaakt en nergens getoond. Er is geen RDP-route.')
param adminPassword string

resource publicIp 'Microsoft.Network/publicIPAddresses@2025-05-01' = {
  name: publicIpName
  location: location
  tags: tags
  sku: {
    name: 'Standard'
  }
  properties: {
    publicIPAllocationMethod: 'Static'
    publicIPAddressVersion: 'IPv4'
  }
}

resource natGateway 'Microsoft.Network/natGateways@2025-05-01' = {
  name: natGatewayName
  location: location
  tags: tags
  sku: {
    name: 'Standard'
  }
  properties: {
    idleTimeoutInMinutes: 4
    publicIpAddresses: [
      {
        id: publicIp.id
      }
    ]
  }
}

resource networkSecurityGroup 'Microsoft.Network/networkSecurityGroups@2025-05-01' = {
  name: networkSecurityGroupName
  location: location
  tags: tags
  properties: {
    securityRules: []
  }
}

resource virtualNetwork 'Microsoft.Network/virtualNetworks@2025-05-01' = {
  name: networkName
  location: location
  tags: tags
  properties: {
    addressSpace: {
      addressPrefixes: [
        addressSpace
      ]
    }
    subnets: [
      {
        name: subnetName
        properties: {
          addressPrefix: subnetPrefix
          defaultOutboundAccess: false
          networkSecurityGroup: {
            id: networkSecurityGroup.id
          }
          natGateway: {
            id: natGateway.id
          }
        }
      }
    ]
  }
}

resource networkInterface 'Microsoft.Network/networkInterfaces@2025-05-01' = {
  name: '${vmName}-nic'
  location: location
  tags: tags
  properties: {
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          primary: true
          privateIPAllocationMethod: 'Dynamic'
          subnet: {
            id: resourceId('Microsoft.Network/virtualNetworks/subnets', networkName, subnetName)
          }
        }
      }
    ]
  }
  dependsOn: [
    virtualNetwork
  ]
}

resource virtualMachine 'Microsoft.Compute/virtualMachines@2025-04-01' = {
  name: vmName
  location: location
  tags: tags
  properties: {
    hardwareProfile: {
      vmSize: vmSize
    }
    storageProfile: {
      imageReference: {
        publisher: imagePublisher
        offer: imageOffer
        sku: imageSku
        version: imageVersion
      }
      osDisk: {
        createOption: 'FromImage'
        caching: 'ReadWrite'
        deleteOption: 'Delete'
        diskSizeGB: osDiskSizeGB == 0 ? null : osDiskSizeGB
        managedDisk: {
          storageAccountType: osDiskType
        }
      }
    }
    osProfile: {
      computerName: computerName
      adminUsername: adminUsername
      adminPassword: adminPassword
      windowsConfiguration: {
        provisionVMAgent: true
        enableAutomaticUpdates: false
      }
    }
    networkProfile: {
      networkInterfaces: [
        {
          id: networkInterface.id
          properties: {
            primary: true
            deleteOption: 'Delete'
          }
        }
      ]
    }
    diagnosticsProfile: {
      bootDiagnostics: {
        enabled: true
      }
    }
    licenseType: 'Windows_Client'
  }
}

output vmName string = virtualMachine.name
