targetScope = 'subscription'

@description('Unique, stable POC integration name, 2-40 lowercase letters, digits or hyphens, beginning with a letter and ending alphanumeric.')
@minLength(2)
@maxLength(40)
param integrationName string

@description('Shared resource group in the current subscription.')
param hubResourceGroupName string

@description('Existing shared hub VNet name.')
param hubVnetName string

@description('POC resource group in the current subscription.')
param spokeResourceGroupName string

@description('Existing POC VNet name; must not already have a gateway or use another remote gateway.')
param spokeVnetName string

@description('Shared service DNS zones to link to this spoke.')
param sharedDnsZoneNames array = loadJsonContent('../dns-zones.json')

var hubVnetId = resourceId(subscription().subscriptionId, hubResourceGroupName, 'Microsoft.Network/virtualNetworks', hubVnetName)
var spokeVnetId = resourceId(subscription().subscriptionId, spokeResourceGroupName, 'Microsoft.Network/virtualNetworks', spokeVnetName)

module hubPeering 'peering.bicep' = {
  name: 'hub-peering-${integrationName}'
  scope: resourceGroup(hubResourceGroupName)
  params: {
    localVnetName: hubVnetName
    remoteVnetId: spokeVnetId
    peeringName: 'to-${integrationName}'
    hubSide: true
  }
}

module spokePeering 'peering.bicep' = {
  name: 'spoke-peering-${integrationName}'
  scope: resourceGroup(spokeResourceGroupName)
  params: {
    localVnetName: spokeVnetName
    remoteVnetId: hubVnetId
    peeringName: 'to-shared-hub'
    hubSide: false
  }
  dependsOn: [
    hubPeering
  ]
}

module spokeDnsLinks 'dns-links.bicep' = {
  name: 'spoke-dns-${integrationName}'
  scope: resourceGroup(hubResourceGroupName)
  params: {
    zoneNames: sharedDnsZoneNames
    vnetId: spokeVnetId
    linkName: 'poc-${integrationName}'
  }
}

output hubPeeringId string = hubPeering.outputs.id
output spokePeeringId string = spokePeering.outputs.id
output spokeDnsLinkName string = 'poc-${integrationName}'
