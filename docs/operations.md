# Operations

## Isolated local tool context

In every new PowerShell terminal, run `. .\Enter-AzureContext.ps1` before any cloud command. It sets `AZURE_CONFIG_DIR` to `.azure\cli` and `AZD_CONFIG_DIR` to `.azure\azd` for that process and its children; the local azd configuration uses `auth.useAzCliAuth=true`. Sign in with `az login --tenant <tenant-id>` and explicitly select the environment's subscription using `az account set --subscription <subscription-id>`. Do not run `azd auth login` in this mode.

This does not change the default caches or settings, import existing tokens, initiate login, or deploy resources. Existing `.azure\<environment>` state remains usable. The separate caches may contain credentials; they are ignored by Git and must not be shared. Azure CLI extensions and downloaded Bicep binaries also belong to the isolated CLI directory; install missing local tools explicitly if requested by a command.

Project cloud scripts and the cloud actions in `start.ps1` refuse non-project cache directories. Offline validation does not require activation. A raw `azd provision --preview` or other raw CLI command inherits the terminal context, so activate **before starting azd**, not only inside its hooks.

Changing directories is not an activation trigger and does not restore the old context. Deactivate explicitly with `. .\Enter-AzureContext.ps1 -Deactivate` or close the terminal; other terminals are unaffected. No PowerShell profile or machine/user environment setting is modified.

If a command mentions an unexpected subscription, compare the CLI account with the saved environment in the **same activated terminal**:

```powershell
az account show --query '{subscription:id,tenant:tenantId}' --output json
$values = azd env get-values --environment shared-net --output json | ConvertFrom-Json
$values | Select-Object AZURE_SUBSCRIPTION_ID, AZURE_TENANT_ID
```

Do not print or share the full environment or credential-cache files. An Azure CLI message saying a subscription "doesn't exist in cloud" means that CLI operation could not select it from the current cloud's cached accounts; it does not mean azd changed the saved deployment subscription. The hook rejects CLI/environment mismatches before network or identity work. If the values differ, explicitly select the intended subscription with `az account set --subscription $values.AZURE_SUBSCRIPTION_ID`; if its account is absent, sign in to the intended tenant first. If the values already match, preserve the failing command and context for diagnosis rather than deleting caches or changing the saved subscription.

Also check PowerShell startup profiles for unconditional `az account set` commands. azd's PowerShell hook executor can load those profiles **before the hook script starts**, including in the isolated context. A profile may try to select a default-context subscription absent from the isolated cache, report an error, and continue with the existing isolated account. Remove automatic account switching from the profile, or restrict it to sessions without a custom `AZURE_CONFIG_DIR`. The project's script cannot suppress profile code that has already run; cache isolation is not profile isolation.

## Directory bootstrap

`azd hooks run preprovision` / `azd provision` runs `scripts\Invoke-PreProvision.ps1`. It validates local configuration, CLI account alignment, provider-advertised region support and discoverable network conflicts before calling the Entra bootstrap.

The identity scripts use Microsoft Graph through the logged-in Azure CLI, not an application password:

- Create/reuse a single-tenant audience application and service principal, with an exact ownership marker tied to tenant, subscription and environment.
- Expose a stable delegated scope and preauthorize Microsoft's Azure VPN Client (`c632b3df-fb67-4d84-bdcf-b95ad541b5c8`).
- Require assignment, assign the signed-in user and reconcile explicitly configured additional users.
- Save identifiers only in the selected local azd environment; publish the usable audience only after successful configuration.

Application creation and service-principal management require application-management authority. Assigning users requires app-role-assignment authority as well: Cloud Application Administrator/Application Administrator is a typical directory role, but the CLI caller's **consented delegated Graph permissions are a separate prerequisite**. The Graph assignment API documents `AppRoleAssignment.ReadWrite.All` plus application-read authority; application creation/service-principal management require their corresponding application permissions. Application Developer alone does not authorize assignment.

No hook elevates roles or grants Microsoft Graph consent. If tenant policy does not permit the Azure CLI caller to perform these operations, resolve that through your directory administrator before retrying. Do not use the legacy VPN-client consent shortcut as a substitute: preauthorizing the VPN client is different from authorizing the deployment tool.

The scripts reject ambiguous display-name matches, ownership mismatches, unexpected assignments and stale users rather than deleting unrelated directory objects. A failed operation can leave an owned partial identity; rerun after resolving the error. Preserve the environment's saved identifiers. A rerun intentionally does not delete unconfigured principals automatically.

On Windows, `--only-show-errors was unexpected at this time` is a local `az.cmd` parsing failure, not a Microsoft Graph permission response. Graph alternate-key URLs contain parentheses; the native wrapper quotes CMD metacharacters before forwarding them. Permission guidance is attached only to authentication/authorization failures. After updating the scripts, rerun the hook with the existing environment state; do not create a replacement application manually.

The bootstrap saves the `access_as_user` scope before referencing it in the VPN client's preauthorization. Graph can reject a combined update with `api.preAuthorizedApplications.delegatedPermissionIds ... Permission Id that cannot be found in the AppPermissions sets`. The separate preauthorization update retries only that specific propagation error, at most five attempts with exponential backoff; unrelated bad requests are not retried. If propagation still fails, the new service principal stays disabled and the saved IDs permit a later rerun to resume without duplicate objects.

To allow additional users:

```powershell
azd env set VPN_ALLOWED_USER_OBJECT_IDS '<user-object-guid>,<another-user-object-guid>'
azd provision
```

The deploying user remains included. Before removing a previously allowed user from configuration, explicitly remove that user's application assignment through an authorized directory operation; otherwise reconciliation fails closed. Group-based admission and per-spoke user segmentation are not implemented.

References: [custom audience setup](https://learn.microsoft.com/azure/vpn-gateway/point-to-site-entra-register-custom-app), [application creation](https://learn.microsoft.com/graph/api/application-post-applications), [service principal creation](https://learn.microsoft.com/graph/api/serviceprincipal-post-serviceprincipals), [assignment API](https://learn.microsoft.com/graph/api/serviceprincipal-post-approleassignedto).

## Regional and network preflight

South Africa North is the selected default, not a proven capacity reservation. The implementation uses verified stable network APIs and a stable DNS Resolver API rather than preview features. The selected subscription must advertise the resource types in that region; exact gateway SKU, zone capacity, quota and policy constraints still require ARM preview/deployment validation.

The public IP requests zones 1, 2 and 3 for the AZ gateway. A configured region without those zones is not a drop-in replacement. Do not silently downgrade the gateway to Basic: Basic cannot meet the selected OpenVPN/gateway-transit requirements.

The resolver uses a dedicated `/28`, separate from `GatewaySubnet`. Its static IP defaults to `10.240.0.36` (the subnet network address plus four). Bicep's `cidrHost` indexes *usable hosts*, so index 3 yields that address, not index 4.

```powershell
.\scripts\Test-NetworkConfiguration.ps1
# Read-only cloud metadata/conflict checks, using your selected azd environment:
.\scripts\Test-NetworkConfiguration.ps1 -CheckAzure
```

With custom address settings, pass the matching `-HubAddressPrefix`, `-SpokeAddressPool` and `-VpnClientAddressPrefix`; the preprovision hook does this automatically. The checks do not inventory other subscriptions, on-premises routes, disconnected local adapters or resources the caller cannot read. Existing hub prefix changes are rejected: plan a migration rather than attempting an in-place occupied-subnet resize.

## Costs and POC shortcuts

This is **always-on networking**, not a scale-to-zero deployment. Estimate monthly base cost as the regional hourly gateway + public-IP + resolver inbound endpoint rates multiplied by operating hours (roughly 730 for a full month), then add DNS zones/queries and peering/transfer charges. Price the selected SKUs for South Africa North using the [Azure pricing calculator](https://azure.microsoft.com/pricing/calculator/).

Service Bus Premium, Container Apps compute and each POC's private endpoints are **separate POC costs**. Managed DNS is chosen over a VM for reliability and lower operational burden, not because it has the lowest fixed price. No resolver outbound endpoint, firewall, paid log-ingestion workspace or sample workload is included.

POC simplifications: no centralized inspection/egress, no strict tenant segmentation, no automated IPAM, no CI connectivity, and no configured diagnostic-settings export. Azure platform metrics and Activity Log are the initial baseline; configure diagnostic settings/retention, alerts, appropriate NSGs and stronger trust boundaries before treating this as production networking.

## Windows validation

Regenerate and reimport the profile after peering/address changes. For an already-downloaded Azure VPN XML profile, DNS customization can also use:

```powershell
.\scripts\Export-VpnProfile.ps1 -InputProfile '<path-to-downloaded-profile.xml>' `
    -OutputPath .\.artifacts\vpn\custom.xml
```

Add `-AdditionalDnsSuffixes @('example.service.azure.net')` when adding other private services. The built-in profile uses the services' public DNS suffixes, not only `privatelink` suffixes; the resolver follows the public-to-private CNAME chain.

After manually importing and connecting in Azure VPN Client:

```powershell
Get-DnsClientNrptPolicy
Resolve-DnsName '<account>.blob.core.windows.net'
Test-NetConnection '<account>.blob.core.windows.net' -Port 443

# Requires Storage Blob Data Reader or an appropriate higher data role:
az storage blob list --account-name '<account>' --container-name '<container>' --auth-mode login
```

Use actual POC resource names. Entra-authenticated Azure VPN Client uses NRPT; DNS servers need not appear in `ipconfig /all`. `Resolve-DnsName` should return private service addresses and a real authenticated data operation must work. For Tables use appropriate table-data roles; for Service Bus, appropriate data sender/receiver roles and the required AMQP/HTTPS port. For Container Apps, test its ordinary FQDN over HTTPS, not an app-internal-only hostname.

Disconnect the VPN and repeat: the private endpoint should no longer be reachable over that path. An unresolved name, a connection timeout and an authorization failure are distinct problems. Corporate routing or a second VPN can change this result and must be investigated explicitly.

| Symptom | Check |
|---|---|
| VPN sign-in fails | Correct tenant/audience/issuer, explicit user assignment, Conditional Access and client support |
| Name resolves publicly or not at all | Profile NRPT suffixes, resolver IP/routing, zone links and endpoint DNS records |
| Private IP resolves but TCP fails | Current profile routes, both peering directions, remote gateway settings, service/NSG policy |
| TCP works but service returns 403 | Data-plane role and correct Entra identity; VPN does not grant data access |
| Container Apps returns 404 | App ingress must allow traffic from outside its private environment; check domain/IP records |
| Metadata/ARM rejects South Africa North | Verify current regional support, registered provider, API versions, SKU, zones, policy and quota; do not substitute a different design silently |

## Shared teardown

First disconnect all POCs and remove their endpoint integrations and environment-specific DNS links. The `predown` hook rejects remaining peerings and discoverable DNS dependencies, including POC-owned zones still linked to the hub. It only inspects the selected subscription; Azure and other ownership controls remain authoritative.

Then, only when you intend to delete the shared Azure infrastructure:

```powershell
azd down
```

This is destructive and affects every remaining consumer. Do not bypass the guard by deleting the resource group manually. If an earlier failed deployment left no hub VNet, the guard permits cleaning up the partial shared group.

The Entra audience remains in the tenant and has no standalone Azure infrastructure charge. For **final** cleanup after the gateway is gone:

```powershell
.\scripts\Remove-VpnIdentity.ps1 -WhatIf
.\scripts\Remove-VpnIdentity.ps1
```

The cleanup reads the selected azd environment privately, verifies ownership, checks for a gateway using the audience in the selected subscription and requests explicit confirmation. It is not a tenant-wide dependency search; never reuse this audience for unrelated gateways. Keep the saved local environment until cleanup is complete. Profiles, generated ARM, scanner dependencies and local environment state are ignored by Git.

## Live acceptance checklist

- Gateway and resolver are healthy; intended region and zones are confirmed.
- Assigned user connects; an unassigned user cannot connect.
- Normal public FQDNs for each selected private service resolve to the intended private IPs.
- Authenticated data/API access succeeds with the VPN and fails without private connectivity.
- A new POC becomes reachable after profile refresh.
- Disconnecting/deleting one POC removes only its peerings, links and records; another POC still works.
- Reprovisioning reuses the audience without duplicate applications or broader admission.
- Hub teardown is blocked while POC dependencies remain; final identity cleanup is explicit.

These are opt-in deployed-system checks, not results from local compilation or mocked tests.
