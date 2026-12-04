targetScope = 'subscription'

@description('Stable azd environment name: 2-20 lowercase letters, digits or hyphens, beginning with a letter and ending alphanumeric.')
@minLength(2)
@maxLength(20)
param environmentName string

@description('Exact shared resource group name. Empty uses rg-<prefix>-<stable hash>.')
@maxLength(90)
param resourceGroupName string = ''

@description('Resource-name prefix segment: 1-20 lowercase letters, digits or hyphens, beginning with a letter and ending alphanumeric. Empty uses environmentName.')
@maxLength(20)
param resourcePrefix string = ''

@description('Azure region. Service availability is checked by the preprovision hook.')
param location string = 'southafricanorth'

@description('Entra tenant containing the dedicated VPN audience application.')
@minLength(36)
@maxLength(36)
param tenantId string

@description('Dedicated VPN audience application ID, configured by the identity hook.')
@minLength(36)
@maxLength(36)
param vpnAudienceId string

@description('Canonical private IPv4 hub CIDR; prefix length must be between /16 and /26.')
param hubAddressPrefix string = '10.240.0.0/22'

@description('Reserved address pool for independently allocated spokes, not an advertised VPN route.')
param spokeAddressPool string = '10.241.0.0/16'

@description('Private IPv4 pool assigned to VPN clients; must not overlap any connected network.')
param vpnClientAddressPrefix string = '172.30.250.0/24'

@description('Service private DNS zone catalog. POC private endpoints own their record registration.')
param privateDnsZoneNames array = loadJsonContent('dns-zones.json')

var namePrefix = empty(resourcePrefix) ? environmentName : resourcePrefix
var suffix = '${namePrefix}-${uniqueString(subscription().id, environmentName)}'
var tags = {
  'azd-env-name': environmentName
  workload: 'shared-poc-networking'
  managedBy: 'azd'
}

resource sharedGroup 'Microsoft.Resources/resourceGroups@2025-04-01' = {
  name: empty(resourceGroupName) ? 'rg-${suffix}' : resourceGroupName
  location: location
  tags: tags
}

module hub 'modules/hub.bicep' = {
  name: 'shared-hub'
  scope: sharedGroup
  params: {
    suffix: suffix
    location: location
    tags: tags
    tenantId: tenantId
    vpnAudienceId: vpnAudienceId
    hubAddressPrefix: hubAddressPrefix
    vpnClientAddressPrefix: vpnClientAddressPrefix
    privateDnsZoneNames: privateDnsZoneNames
  }
}

output AZURE_LOCATION string = location
output AZURE_TENANT_ID string = tenantId
output AZURE_RESOURCE_GROUP string = sharedGroup.name
output HUB_VNET_ID string = hub.outputs.vnetId
output HUB_VNET_NAME string = hub.outputs.vnetName
output HUB_ADDRESS_PREFIX string = hubAddressPrefix
output SPOKE_ADDRESS_POOL string = spokeAddressPool
output VPN_CLIENT_ADDRESS_PREFIX string = vpnClientAddressPrefix
output VPN_GATEWAY_ID string = hub.outputs.gatewayId
output VPN_GATEWAY_NAME string = hub.outputs.gatewayName
output DNS_RESOLVER_IP string = hub.outputs.resolverIp
output PRIVATE_DNS_ZONES array = hub.outputs.privateDnsZones
