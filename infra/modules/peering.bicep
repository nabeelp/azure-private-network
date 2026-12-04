@description('Name of the existing local VNet.')
param localVnetName string

@description('Resource ID of the remote VNet.')
param remoteVnetId string

@description('Stable POC-specific peering name.')
param peeringName string

@description('True on the hub; false on the spoke.')
param hubSide bool

resource vnet 'Microsoft.Network/virtualNetworks@2024-07-01' existing = {
  name: localVnetName
}

resource peering 'Microsoft.Network/virtualNetworks/virtualNetworkPeerings@2024-07-01' = {
  parent: vnet
  name: peeringName
  properties: {
    remoteVirtualNetwork: {
      id: remoteVnetId
    }
    allowVirtualNetworkAccess: true
    allowForwardedTraffic: true
    allowGatewayTransit: hubSide
    useRemoteGateways: !hubSide
  }
}

output id string = peering.id
