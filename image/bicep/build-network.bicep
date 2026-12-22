// Bouwnetwerk voor Image Builder: een eigen netwerk met een subnet voor de build-VM en een subnet voor de Container Instance.
// Nieuwe netwerken hebben sinds 31 maart 2026 geen standaard uitgaande verbinding (Learn, nota i5). Daarom gaat het uitgaande
// verkeer van beide subnets via een NAT gateway.
// Elk subnet krijgt in dezelfde aanvraag een eigen NSG zonder eigen regels. Een beleid dat subnets zonder NSG weigert (zoals
// "Subnets should have a Network Security Group" in de Azure landing zones) weigert het hele netwerk als een subnet bij het aanmaken geen NSG
// heeft; een NSG die later wordt gekoppeld, komt te laat. De standaardregels van een NSG laten toe wat Learn eist (Container Instance naar
// internet op 443 en 445 en naar de build-VM op 5986) en weigeren al het inkomende verkeer van buiten het netwerk. Voegt iemand later
// eigen regels toe, dan moeten die stromen open blijven.
targetScope = 'resourceGroup'

param location string
param virtualNetworkName string
param buildSubnetName string
param containerInstanceSubnetName string
param tags object = {}

param addressSpace string = '10.250.0.0/24'
param buildSubnetPrefix string = '10.250.0.0/25'
param containerInstanceSubnetPrefix string = '10.250.0.128/28'
param natGatewayName string = '${virtualNetworkName}-nat'
param publicIpName string = '${virtualNetworkName}-nat-pip'
param buildNetworkSecurityGroupName string = '${virtualNetworkName}-${buildSubnetName}-nsg'
param containerInstanceNetworkSecurityGroupName string = '${virtualNetworkName}-${containerInstanceSubnetName}-nsg'

resource buildNetworkSecurityGroup 'Microsoft.Network/networkSecurityGroups@2025-05-01' = {
  name: buildNetworkSecurityGroupName
  location: location
  tags: tags
  properties: {
    securityRules: []
  }
}

resource containerInstanceNetworkSecurityGroup 'Microsoft.Network/networkSecurityGroups@2025-05-01' = {
  name: containerInstanceNetworkSecurityGroupName
  location: location
  tags: tags
  properties: {
    securityRules: []
  }
}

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

resource virtualNetwork 'Microsoft.Network/virtualNetworks@2025-05-01' = {
  name: virtualNetworkName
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
        name: buildSubnetName
        properties: {
          addressPrefix: buildSubnetPrefix
          defaultOutboundAccess: false
          networkSecurityGroup: {
            id: buildNetworkSecurityGroup.id
          }
          natGateway: {
            id: natGateway.id
          }
        }
      }
      {
        name: containerInstanceSubnetName
        properties: {
          addressPrefix: containerInstanceSubnetPrefix
          defaultOutboundAccess: false
          networkSecurityGroup: {
            id: containerInstanceNetworkSecurityGroup.id
          }
          natGateway: {
            id: natGateway.id
          }
          delegations: [
            {
              name: 'containerinstance'
              properties: {
                serviceName: 'Microsoft.ContainerInstance/containerGroups'
              }
            }
          ]
        }
      }
    ]
  }
}

output virtualNetworkName string = virtualNetwork.name
output buildSubnetName string = buildSubnetName
output containerInstanceSubnetName string = containerInstanceSubnetName
