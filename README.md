# Shared Azure private networking

An infrastructure-only `azd` project providing a reusable hub, Entra-authenticated laptop VPN and managed private DNS for independently deployed POCs.

**Default region: South Africa North (`southafricanorth`).** Each POC keeps its own resource group, spoke VNet and private endpoints. This repository does not provision application workloads.

| Shared foundation | Each POC |
|---|---|
| Hub VNet, VPN gateway, inbound DNS Private Resolver | Spoke VNet, workload subnets and private endpoints |
| Shared Blob, Tables, Service Bus and Key Vault DNS zones | Peering in both directions and links to shared zones |
| Assigned-user Entra VPN audience | Service security, data permissions and application configuration |
| Windows VPN profile generation | Environment-specific Container Apps DNS and cleanup |

The laptop uses **Azure VPN Client + OpenVPN + Entra ID** with split tunneling. There is no firewall, forced internet tunnel, build-agent access or intentional spoke-to-spoke transit. This is not a strong-isolation boundary between untrusted POCs.

## Prerequisites

- PowerShell **7.3+**, current Azure CLI with Bicep (`az bicep version`), and Azure Developer CLI (`azd`).
- A supported Windows/Azure VPN Client installation for actual laptop connectivity. Check Microsoft's [current client requirements](https://learn.microsoft.com/azure/vpn-gateway/point-to-site-entra-vpn-client); do not assume Windows 10 support.
- For the shared deployment: subscription Contributor or equivalent permissions to create the resource group, deployments and network resources. `Microsoft.Network` must already be registered.
- For directory bootstrap: an interactive user authorized to create/manage the dedicated application and service principal and assign users. **Cloud Application Administrator/Application Administrator** and sufficient consented Microsoft Graph delegated permissions are typical prerequisites. Application Developer alone is insufficient for user assignment. Azure subscription Owner/Contributor does not confer these directory rights.
- The hook's Graph caller needs application-management and app-role-assignment authority; in particular, `Application.ReadWrite.All` and `AppRoleAssignment.ReadWrite.All` (with the required read authority). The script does not grant itself permissions or consent. See [directory permission details](docs/operations.md#directory-bootstrap).

This project uses **repository-isolated Azure CLI and azd configuration**. Local azd reuses the isolated Azure CLI login. The preflight still rejects a tenant/subscription mismatch rather than changing accounts silently.

## Validate locally

No Azure login or provisioning is needed for these checks:

```powershell
python -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r requirements-dev.txt
.\start.ps1
```

The launcher compiles all infrastructure entry points, parses PowerShell/JSON, runs offline behavioral tests, and scans the compiled ARM with Checkov. Use `.\start.ps1 -SkipSecurityScan` only for an explicitly limited local check.

## Prepare, preview, then provision

**The following steps change Entra/Azure state and incur charges when provisioning. They have not been executed as part of this implementation.** Inspect the code and [cost/lifecycle notes](docs/operations.md) first.

First activate this repository's context **in the terminal you will use**. The leading dot and space are required:

```powershell
. .\Enter-AzureContext.ps1
```

Activation sets process-only `AZURE_CONFIG_DIR` and `AZD_CONFIG_DIR` to `.azure\cli` and `.azure\azd` and configures only that local azd instance to use Azure CLI authentication. These ignored directories contain authentication caches and must never be committed or shared. Your default CLI login, subscription and azd settings are untouched; no credentials are copied. The isolated cache needs its own login, including when you already logged in using the default context.

```powershell
$tenantId = '<tenant-guid>'
$subscriptionId = '<subscription-guid>'

az login --tenant $tenantId
az account set --subscription $subscriptionId

# No azd auth login: local azd uses the isolated Azure CLI session.
```

**Changing folders does not activate or deactivate this context.** It applies to this terminal and child processes until deactivated or the terminal closes; other terminals stay unchanged. Activate once in each new terminal before running `az`, `azd`, or project cloud scripts. Project scripts reject the default configuration, but raw `az`/`azd` commands cannot be guarded before activation.

With the isolated context still active, create/select the azd environment:

```powershell
azd env new shared-net --subscription $subscriptionId --location southafricanorth
azd env set AZURE_TENANT_ID $tenantId
```

If `shared-net` already exists, use `azd env select shared-net` instead of creating it again. Its existing `.azure\shared-net` configuration is retained; only the tool authentication/configuration directories are isolated.

Environment names must be 2-20 lowercase letters, digits or hyphens, beginning with a letter and ending alphanumeric. Keep one stable shared environment for your POCs.

Optionally set the shared resource group and resource-name prefix **before the first provisioning**:

```powershell
azd env set AZURE_RESOURCE_GROUP 'rg-npd-hub-network' --environment shared-net
azd env set AZURE_RESOURCE_PREFIX 'npdhubnw' --environment shared-net
```

`AZURE_RESOURCE_GROUP` is the exact resource group name. `AZURE_RESOURCE_PREFIX` replaces the environment-name segment in hub resource names, for example `vnet-npdhubnw-<hash>` and `vpng-npdhubnw-<hash>`; resource-type labels and the stable hash remain. The prefix must be 1-20 lowercase letters, digits or hyphens, beginning with a letter and ending alphanumeric. Service-defined private DNS zone and subnet names are unchanged.

When unset, the prefix defaults to the environment name and the resource group to `rg-<prefix>-<hash>`, preserving existing naming. Changing these settings after provisioning changes resource identities; it does **not** rename or move existing resources.

Review the defaults before preparation:

```powershell
azd env set HUB_ADDRESS_PREFIX 10.240.0.0/22
azd env set SPOKE_ADDRESS_POOL 10.241.0.0/16
azd env set VPN_CLIENT_ADDRESS_PREFIX 172.30.250.0/24
```

Explicitly run the `azd` preprovision hook once to validate region/network metadata and create the dedicated Entra audience and initial user assignment. **This step changes directory objects, even though no paid network resources are deployed yet.**

```powershell
azd hooks run preprovision
azd provision --preview
# Review the preview before running:
azd provision
```

`azd provision --preview` does not run the identity-preparation hook. Preparing first provides the real audience ID required by the preview. Normal `azd provision` runs preparation automatically and safely reuses the same identity. There are no application services to deploy; prefer `azd provision` over `azd up`.

The preflight checks discoverable VNet conflicts and provider-advertised regional support. It does **not** prove SKU capacity, quotas or zone acceptance. Resolve preview/deployment failures explicitly; the project never changes regions or substitutes a DNS VM automatically. VPN gateway creation can take tens of minutes.

## Connect your Windows laptop

After the hub is provisioned:

```powershell
.\start.ps1 -Action VpnProfile
```

Import `.artifacts\vpn\shared-net\azurevpnconfig.xml` in Azure VPN Client and connect with your assigned user. The export command configures private DNS rules in the profile; it does not import it, connect the VPN or change machine-wide DNS. Refresh/reimport after adding spokes or changing network address spaces.

Private names must resolve to private addresses **and** the signed-in user must have service data permissions. For example, assign Storage Blob Data Reader in the POC; VPN admission is not a storage access grant.

## Attach a POC

Use [`infra\modules\poc-integration.bicep`](infra/modules/poc-integration.bicep) from the POC's infrastructure deployment. It attaches an existing spoke and links the shared service zones. See [the complete integration contract and network-only example](docs/integration.md).

The selected service catalog covers **Storage Blob, Storage Tables, Service Bus and Key Vault**. Service Bus Private Link requires **Premium**. For **Container Apps**, use an internal VNet-integrated environment and the POC-owned [`container-apps-dns.bicep`](infra/modules/container-apps-dns.bicep) helper. The hub deploys none of those services.

## Lifecycle and design

Disconnect each POC before deleting it; deleting its resource group alone does not remove all hub-side objects. Disconnect every consumer before `azd down`. Entra identity deletion is a separate, explicitly confirmed operation.

- [Integration and cleanup](docs/integration.md)
- [Operations, costs and troubleshooting](docs/operations.md)
- [Approved design](docs/design.md)
- [Ownership decision](docs/adr/0001-poc-owned-network-integration.md)
- [Domain glossary](GLOSSARY.md)

No live VPN connectivity, regional capacity or workload access is implied by passing the local checks.

## Restore your default terminal context

When finished with this project's commands:

```powershell
. .\Enter-AzureContext.ps1 -Deactivate
```

This restores previous environment-variable overrides without logging out or deleting either cache. Run it from the repository root (or use the activation script's absolute path after changing folders). Activate again before any further project cloud commands.
