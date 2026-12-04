@description('Unique POC name.')
param pocName string

@description('Region for the example network.')
param location string

@description('Explicitly reserved spoke allocation, /24 by default.')
param spokeAddressPrefix string

resource vnet 'Microsoft.Network/virtualNetworks@2024-07-01' = {
  name: 'vnet-${pocName}'
  location: location
  tags: {
    workload: pocName
    example: 'network-only'
  }
  properties: {
    addressSpace: {
      addressPrefixes: [
        spokeAddressPrefix
      ]
    }
    subnets: [
      {
        name: 'snet-private-endpoints'
        properties: {
          addressPrefix: cidrSubnet(spokeAddressPrefix, 27, 0)
          privateEndpointNetworkPolicies: 'Enabled'
        }
      }
      {
        name: 'snet-container-apps'
        properties: {
          addressPrefix: cidrSubnet(spokeAddressPrefix, 26, 1)
          delegations: [
            {
              name: 'container-apps'
              properties: {
                serviceName: 'Microsoft.App/environments'
              }
            }
          ]
        }
      }
    ]
  }
}

output name string = vnet.name
output id string = vnet.id
