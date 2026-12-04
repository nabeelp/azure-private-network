targetScope = 'subscription'

@description('Unique POC/integration name, 2-40 lowercase letters, digits or hyphens, beginning with a letter and ending alphanumeric.')
@minLength(2)
@maxLength(40)
param pocName string

@description('Hub resource group from the shared azd outputs.')
param hubResourceGroupName string

@description('Hub VNet name from the shared azd outputs.')
param hubVnetName string

@description('POC region, normally the same as the hub.')
param location string = 'southafricanorth'

@description('Explicitly allocated nonoverlapping spoke prefix. First example allocation only; reserve before use.')
param spokeAddressPrefix string = '10.241.0.0/24'

resource group 'Microsoft.Resources/resourceGroups@2025-04-01' = {
  name: 'rg-${pocName}'
  location: location
  tags: {
    workload: pocName
  }
}

module spoke '../modules/example-spoke.bicep' = {
  scope: group
  name: 'spoke-network'
  params: {
    pocName: pocName
    location: location
    spokeAddressPrefix: spokeAddressPrefix
  }
}

module integration '../modules/poc-integration.bicep' = {
  name: 'integrate-${pocName}'
  params: {
    integrationName: pocName
    hubResourceGroupName: hubResourceGroupName
    hubVnetName: hubVnetName
    spokeResourceGroupName: group.name
    spokeVnetName: spoke.outputs.name
  }
}

output spokeVnetId string = spoke.outputs.id
output hubPeeringId string = integration.outputs.hubPeeringId
