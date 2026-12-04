# POC integration contract

## Resource and deployment ownership

The shared environment must exist first. Activate this repository's isolated context with `. .\Enter-AzureContext.ps1` in the current terminal, then export its **non-secret** contract:

```powershell
$shared = azd env get-values --environment shared-net --output json | ConvertFrom-Json
$shared.HUB_VNET_ID
$shared.HUB_VNET_NAME
$shared.AZURE_RESOURCE_GROUP
$shared.DNS_RESOLVER_IP
$shared.PRIVATE_DNS_ZONES
```

Run this in the shared repository, not a POC repository. Transfer only the required identifiers into that POC's `azd` environment/parameters; do not copy the whole `.env` file. `PRIVATE_DNS_ZONES` contains `{ name, id }` entries (azd may serialize complex outputs as JSON strings). Add custom catalog zones to `infra\dns-zones.json` before the shared deployment and pass the same selection to POC integration.

Use unique, stable integration names matching `^[a-z][a-z0-9-]{0,38}[a-z0-9]$`. The shared hub must have a provisioned gateway. A spoke cannot have its own gateway or use a different remote gateway. The current modules deliberately target VNets in the **same subscription** and separate resource groups.

For another repository, vendor `poc-integration.bicep`, `peering.bicep` and `dns-links.bicep` under an `infra\shared-network\modules` directory, plus `dns-zones.json` in `infra\shared-network`. Preserve the layout and record the source revision. Alternatively, reference a local checkout while developing; no module registry is required.

From subscription-scoped POC Bicep, after defining the POC VNet:

```bicep
module sharedNetwork 'shared-network/modules/poc-integration.bicep' = {
  name: 'attach-${pocName}'
  params: {
    integrationName: pocName
    hubResourceGroupName: hubResourceGroupName
    hubVnetName: hubVnetName
    spokeResourceGroupName: pocGroup.name
    spokeVnetName: spoke.outputs.name
  }
}
```

Adapt the variable/module names to the POC. Keep its explicit dependency on successful spoke creation, as shown through `spoke.outputs.name`. For resource-group-scoped POC templates, use a subscription-scoped parent to orchestrate this integration; do not attempt an unsupported cross-resource-group direct resource declaration.

The deploying identity needs network peering permissions on both VNets, VNet join/read permissions for links, private DNS link permissions on the shared zones, and deployment-write permissions at the module scopes. Network Contributor and Private DNS Zone Contributor at relevant scopes are practical starting points; delegate only the needed scopes. These modules **do not create role assignments**.

| Object | Deterministic name |
|---|---|
| Hub-to-spoke peering | `to-<integrationName>` |
| Spoke-to-hub peering | `to-shared-hub` |
| Link from a shared zone to the spoke | `poc-<integrationName>` |
| POC Container Apps zone link to hub | `hub-<integrationName>` |
| POC Container Apps zone link to spoke | `spoke-<integrationName>` |

Do not reuse one integration name for different spokes. Inspect existing objects before applying the module; an ARM deployment can update same-named resources. Cross-scope deployment records are not a garbage collector; teardown is explicit.

## Allocate a spoke

Reserve a unique CIDR in the configured pool before deployment. An ordinary POC uses `/24`; larger POCs can receive a larger aligned allocation. Keep an allocation register with the consuming POCs; this repository does not discover and allocate free addresses.

```powershell
.\scripts\Test-NetworkConfiguration.ps1 -SpokeAddressPrefixes @('10.241.0.0/24')
```

Add `-CheckAzure` in the shared repository to compare a **new** proposed allocation with existing discoverable VNets in the selected subscription. Do not pass an already-deployed allocation as a new allocation during an update. Validate any explicitly supplied custom hub/pool/client ranges too.

The example allocation `10.241.0.0/24` is **not automatically reserved or safe to reuse**. Also check local/corporate/other VPN routes; neither this test nor Azure peering proves absence of conflicts outside the discovered scope.

## Network-only example

`infra\examples\poc.bicep` creates a POC resource group, a spoke with separate endpoint and delegated Container Apps subnets, and its integration. It deploys no Storage, Service Bus, Key Vault or Container Apps workload.

After explicitly deciding to deploy this example and reserving the address:

```powershell
$parameters = @(
    'pocName=example-poc',
    "hubResourceGroupName=$($shared.AZURE_RESOURCE_GROUP)",
    "hubVnetName=$($shared.HUB_VNET_NAME)",
    'spokeAddressPrefix=10.241.0.0/24',
    'location=southafricanorth'
)
az deployment sub what-if --name example-poc --location southafricanorth `
    --template-file .\infra\examples\poc.bicep --parameters @parameters
# Only after reviewing the preview:
az deployment sub create --name example-poc --location southafricanorth `
    --template-file .\infra\examples\poc.bicep --parameters @parameters
```

The example's `/27` endpoint subnet and `/26` Container Apps subnet fit an ordinary `/24`. Custom smaller allocations must still fit those subnets; the example is not a general subnet planner. Production POCs should size subnets for actual scale and apply suitable NSGs.

In normal use, consume the integration module from the POC's own `azd` template rather than deploying this standalone illustration.

## Private services and DNS

| Service | Endpoint subresource | Shared DNS |
|---|---|---|
| Blob | `blob` | `privatelink.blob.core.windows.net` |
| Tables | `table` | `privatelink.table.core.windows.net` |
| Key Vault | `vault` | `privatelink.vaultcore.azure.net` |
| Service Bus | `namespace` | `privatelink.servicebus.windows.net`; check partitioned DNS requirements for `privatelink.servicebus.azure.net` |

Each POC creates its own endpoints and endpoint `privateDnsZoneGroups` referencing the shared zone IDs. Disable public network access on the service **explicitly**; creating a private endpoint does not do that automatically. Use Entra/RBAC authentication and managed identities for hosted applications; disable local/shared-key authentication where supported. For Storage, disable shared key; for Key Vault, enable RBAC, soft delete and purge protection. Service Bus requires Premium for Private Link and should disable local authentication.

Discover the service's advertised private-link requirements rather than assuming a table covers every new namespace rollout:

```powershell
az network private-link-resource list --id '<service-resource-id>'
```

Spokes normally retain Azure-provided DNS and get explicit links to the shared zones. The hub also retains Azure-provided DNS: do not point the resolver's own VNet back at its inbound endpoint. The laptop uses the resolver's inbound IP through its VPN profile. Zone auto-registration is disabled; endpoint zone groups own endpoint records.

For a POC, prefer one endpoint per service/subresource in this shared DNS view. Multiple private endpoints for the same service FQDN can produce record replacement or multiple addresses; plan that explicitly rather than attaching conflicting registrations. Endpoint deletion must clean up zone-group records without touching other POCs' records.

## Container Apps

Provision an **internal VNet-integrated workload-profiles environment** in the POC. Apps intended for laptop access use `external: true` ingress **within that internal environment**. The resulting entry point is private; app-level internal ingress usually only accepts callers from the same environment.

Vendor and deploy `infra\modules\container-apps-dns.bicep` at the POC resource-group scope, passing the actual environment's `defaultDomain` and `staticIp`, the integration name, and hub/spoke VNet IDs. The helper creates the environment-specific private zone, apex and wildcard A records, and both links. Do not manufacture the generated domain or put those records into an unrelated generic zone.

An environment **Private Endpoint** is an alternative, not the default here. It requires a workload-profiles environment, public network access disabled, and `privatelink.<environment-region>.azurecontainerapps.io` DNS pointing to the **endpoint IP**, not the internal-load-balancer `staticIp`. It adds Private Link/Container Apps endpoint charges. Follow [Microsoft's dedicated instructions](https://learn.microsoft.com/azure/container-apps/private-endpoints-with-dns) rather than combining the two DNS recipes.

## Disconnect safely

Run from the shared repository with the CLI explicitly targeting the subscription:

```powershell
$disconnect = @{
    IntegrationName = 'example-poc'
    HubVnetId = $shared.HUB_VNET_ID
    SpokeVnetId = '<complete-spoke-vnet-resource-id>'
    # For Container Apps, also include its POC-owned DNS zone IDs:
    # PocDnsZoneIds = @('<complete-poc-zone-resource-id>')
}
.\scripts\Disconnect-PocNetwork.ps1 @disconnect -WhatIf
# Review the exact objects; the real invocation asks for confirmation:
.\scripts\Disconnect-PocNetwork.ps1 @disconnect
```

Pass `-SharedDnsZoneNames` if the POC uses a nondefault shared catalog. The command verifies peering targets and DNS-link VNets **before deleting any objects**, removes only deterministic POC integration objects, and tolerates already-removed objects. It never deletes shared zones, VNets, gateways or workload endpoints.

Then remove the POC through its own lifecycle, including private endpoints so their zone-group records are cleaned up. A resource-group deletion by itself is not a substitute for cross-group integration cleanup. Refresh laptop VPN profiles for the remaining topology.
