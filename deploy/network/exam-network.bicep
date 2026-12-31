// Het netwerk voor de examen-VM's van RISE: per regio een eigen virtueel netwerk met een subnet.
//
// Het uitgaande verkeer gaat via de centrale firewall in de hub. Daarvoor zorgt Azure Virtual Network Manager (AVNM):
// die voegt de netwerken op naam ("vnet") toe aan zijn netwerkgroep, peert ze met de hub en zet de route 0.0.0.0/0 naar
// de firewall op het subnet. Daarom staan hier geen route, peering of NAT gateway. Nieuwe netwerken hebben geen
// standaard uitgaande verbinding (nota i5): zonder die route komt een VM nergens.
//
// Welke adressen een examen mag bereiken, zet RISE als regels op de firewall (src\Rise.Azure\AzureExamEgressGateway.cs).
// De NSG weigert verkeer naar privénetwerken: een examen-VM komt niet bij andere systemen van de organisatie en niet
// bij andere VM's. Inloggen via AVD gaat met reverse connect: er is geen inkomend verkeer nodig.
targetScope = 'resourceGroup'

// Per netwerk: { region: 'swedencentral', addressPrefix: '10.60.0.0/22' }
param networks array
param namePrefix string = 'rise-exam'
param subnetName string = 'avd'
param tags object = {}

var privateRanges = [
  '10.0.0.0/8'
  '172.16.0.0/12'
  '192.168.0.0/16'
  '100.64.0.0/10'
]

resource networkSecurityGroups 'Microsoft.Network/networkSecurityGroups@2025-05-01' = [for network in networks: {
  name: 'nsg-${namePrefix}-${network.region}'
  location: network.region
  tags: tags
  properties: {
    securityRules: [
      {
        name: 'DenyPrivateOutbound'
        properties: {
          priority: 4000
          direction: 'Outbound'
          access: 'Deny'
          protocol: '*'
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefixes: privateRanges
          destinationPortRange: '*'
        }
      }
      {
        name: 'DenyVirtualNetworkInbound'
        properties: {
          priority: 4000
          direction: 'Inbound'
          access: 'Deny'
          protocol: '*'
          sourceAddressPrefix: 'VirtualNetwork'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '*'
        }
      }
    ]
  }
}]

// Het netwerk heeft precies een subnet, zo groot als het netwerk zelf.
resource virtualNetworks 'Microsoft.Network/virtualNetworks@2025-05-01' = [for (network, index) in networks: {
  name: 'vnet-${namePrefix}-${network.region}'
  location: network.region
  tags: tags
  properties: {
    addressSpace: {
      addressPrefixes: [
        network.addressPrefix
      ]
    }
    subnets: [
      {
        name: subnetName
        properties: {
          addressPrefix: network.addressPrefix
          defaultOutboundAccess: false
          networkSecurityGroup: {
            id: networkSecurityGroups[index].id
          }
        }
      }
    ]
  }
}]
