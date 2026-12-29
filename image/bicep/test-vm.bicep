// Test-VM voor de teststap na de build (besluit 15 van het ontwerp).
// De VM komt uit een versie in de Compute Gallery en volgt de eisen van paragraaf 8: Gen2 met Trusted Launch (Secure Boot en vTPM),
// licentietype Windows_Client, een systeemtoegewezen identiteit zonder enige rol en geen openbaar IP-adres. Er is geen RDP-route:
// de VM heeft geen openbaar adres en de NSG van het subnet heeft geen eigen regels, dus geen regel die verkeer van buiten toelaat.
// De NSG staat in dezelfde aanvraag als het netwerk: een beleid dat subnets zonder NSG weigert (zoals "Subnets should have a Network
// Security Group" in de Azure landing zones) weigert anders het hele netwerk.
// De VM krijgt een eigen testnetwerk met een NAT gateway. Run Command en de Entra-join hebben uitgaand verkeer nodig, en een
// nieuw netwerk heeft sinds 31 maart 2026 geen standaard uitgaande verbinding (Learn). Alles staat in de resource group van de run en
// verdwijnt met die groep. Er is geen AVD-registratie: deze test heeft geen host pool.
// De uitrol heeft twee fasen met dezelfde parameters. Fase 1 (deployVm) maakt het netwerk en de VM. Fase 2 (joinEntra) zet de
// extensie AADLoginForWindows erop, zodat de duur van de join los te meten is.
targetScope = 'resourceGroup'

param location string
param tags object = {}

param vmName string
@minLength(1)
@maxLength(15)
@description('De Windows-computernaam: uniek per run, poging en index (rt, de laatste 8 cijfers van het run-id, a, de poging, i, de index). Een VM die aan Entra joint, laat een apparaat met deze naam achter; een volgende VM met dezelfde naam kan dan niet joinen (0x801c0083).')
param computerName string
param vmSize string = 'Standard_D4s_v5'
@allowed([
  'SCSI'
  'NVMe'
])
@description('De schijfcontroller van de VM (storageProfile.diskControllerType). SCSI is de standaard; een maat die alleen NVMe kent (de v6- en v7-maten) vraagt NVMe en een versie uit een definitie die NVMe noemt (diskControllers in de configuratie).')
param diskControllerType string = 'SCSI'
@description('Versnelde netwerkverbinding op de netwerkkaart. De Dsv6-maten vereisen het (Learn, kenmerkentabel van de Dsv6-serie: Accelerated Networking: Required). Standaard uit, zoals voor de maten van de v5-serie.')
param enableAcceleratedNetworking bool = false
param networkName string
param addressSpace string = '10.240.0.0/24'
param subnetName string = 'snet-test'
param subnetPrefix string = '10.240.0.0/26'
param natGatewayName string = '${networkName}-nat'
param publicIpName string = '${networkName}-nat-pip'
param networkSecurityGroupName string = '${networkName}-${subnetName}-nsg'

param galleryResourceGroup string
param galleryName string
param imageDefinitionName string
@description('Een exacte versie in de vorm jjjj.m.n, nooit latest.')
param imageVersion string

param adminUsername string = 'riseadmin'
@secure()
@description('Willekeurig, voor deze VM gemaakt en nergens getoond. Er is geen RDP-route. Alleen nodig in fase 1.')
param adminPassword string = ''

@description('Het testprofiel als JSON. De VM krijgt het base64-gecodeerd in de userData (besluit 12). Alleen nodig in fase 1.')
param profileJson string = ''

param osDiskType string = 'StandardSSD_LRS'

@description('Fase 1: het netwerk en de VM.')
param deployVm bool = true
@description('Fase 2: de extensie AADLoginForWindows voor de Entra-join.')
param joinEntra bool = false
@description('Learn toont in het voorbeeld voor deze extensie typeHandlerVersion 1.0. Welke versie de engine gebruikt, is niet vastgesteld.')
param entraExtensionVersion string = '1.0'

resource publicIp 'Microsoft.Network/publicIPAddresses@2025-05-01' = if (deployVm) {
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

resource natGateway 'Microsoft.Network/natGateways@2025-05-01' = if (deployVm) {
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

resource networkSecurityGroup 'Microsoft.Network/networkSecurityGroups@2025-05-01' = if (deployVm) {
  name: networkSecurityGroupName
  location: location
  tags: tags
  properties: {
    securityRules: []
  }
}

resource virtualNetwork 'Microsoft.Network/virtualNetworks@2025-05-01' = if (deployVm) {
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

resource networkInterface 'Microsoft.Network/networkInterfaces@2025-05-01' = if (deployVm) {
  name: '${vmName}-nic'
  location: location
  tags: tags
  properties: {
    enableAcceleratedNetworking: enableAcceleratedNetworking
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

resource virtualMachine 'Microsoft.Compute/virtualMachines@2025-04-01' = if (deployVm) {
  name: vmName
  location: location
  tags: tags
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    hardwareProfile: {
      vmSize: vmSize
    }
    storageProfile: {
      diskControllerType: diskControllerType
      imageReference: {
        id: resourceId(subscription().subscriptionId, galleryResourceGroup, 'Microsoft.Compute/galleries/images/versions', galleryName, imageDefinitionName, imageVersion)
      }
      osDisk: {
        createOption: 'FromImage'
        caching: 'ReadWrite'
        deleteOption: 'Delete'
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
    securityProfile: {
      securityType: 'TrustedLaunch'
      uefiSettings: {
        secureBootEnabled: true
        vTpmEnabled: true
      }
    }
    diagnosticsProfile: {
      bootDiagnostics: {
        enabled: true
      }
    }
    licenseType: 'Windows_Client'
    userData: empty(profileJson) ? null : base64(profileJson)
  }
}

resource existingVirtualMachine 'Microsoft.Compute/virtualMachines@2025-04-01' existing = {
  name: vmName
}

resource entraExtension 'Microsoft.Compute/virtualMachines/extensions@2025-04-01' = if (joinEntra) {
  parent: existingVirtualMachine
  name: 'AADLoginForWindows'
  location: location
  tags: tags
  properties: {
    publisher: 'Microsoft.Azure.ActiveDirectory'
    type: 'AADLoginForWindows'
    typeHandlerVersion: entraExtensionVersion
    autoUpgradeMinorVersion: true
  }
  dependsOn: [
    virtualMachine
  ]
}

output vmName string = vmName
