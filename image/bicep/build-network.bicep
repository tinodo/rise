// Bouwnetwerk voor Image Builder: een eigen netwerk met een subnet voor de build-VM en een subnet voor de Container Instance.
// Nieuwe netwerken hebben sinds 31 maart 2026 geen standaard uitgaande verbinding (Learn, nota i5). Daarom gaat het uitgaande
// verkeer van beide subnets via een NAT gateway. Er is bewust geen NSG: Learn zegt dat de standaardregels de toegang tussen
// beide subnets toestaan (Container Instance naar internet op 443 en 445 en naar de build-VM op 5986). Voegt iemand later
// een NSG toe, dan moeten die stromen open blijven.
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
