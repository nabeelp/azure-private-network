# Shared private networking design

Status: approved for local implementation on 2026-12-04. Azure provisioning is not authorized by this document.

## Purpose and boundaries

Provide a long-lived hub for independent POCs in one subscription, each in its own resource group. A Windows laptop connects through a split-tunnel point-to-site VPN to private services in the spokes. Public Azure, initially South Africa North (`southafricanorth`), is the target; the region remains configurable. No cloud environment was inventoried during design.

The shared resource group owns the hub VNet, a route-based `VpnGw1AZ` gateway with a Standard static public IP, an inbound-only Azure DNS Private Resolver and reusable private DNS zones. The public IP is the authenticated VPN entry point, not a public workload endpoint. Dedicated gateway and delegated resolver subnets are required. No NSG or default route is attached to GatewaySubnet. No resolver outbound endpoint, DNS VM, firewall, NAT gateway, Bastion, forced internet tunnel or transit appliance is provisioned.

Each POC owns its spoke, private endpoints, both directions of peering, links to shared zones, application security and data permissions. Hub peering permits gateway transit; spoke peering uses the remote gateway. There is no configured direct or transit communication path between spokes, but this is not a firewall-enforced isolation guarantee. All admitted VPN users can reach the same connected networks, subject to workload controls.

## Address plan

| Purpose | Configurable default |
|---|---|
| Hub | `10.240.0.0/22` |
| GatewaySubnet | First `/27` in the hub |
| Resolver inbound subnet | Third `/28` in the hub |
| Resolver address | Subnet network address plus four |
| Reserved spoke pool | `10.241.0.0/16` |
| Ordinary POC allocation | One explicitly assigned `/24` from the spoke pool |
| VPN clients | `172.30.250.0/24` |

This is not automatic IPAM. Validate canonical private IPv4 CIDRs, containment, subnet sizes and overlaps among supplied ranges and existing discoverable VNets/peerings. Operators must also check home, corporate and other VPN routes; unobserved networks cannot be proven conflict-free.

## Identity

Use OpenVPN with Microsoft Entra authentication and Windows Azure VPN Client. Start with the deploying user; additional users must be explicitly configured. Build agents and unattended bootstrap are out of scope.

`azd` orchestrates both ARM infrastructure and an idempotent PowerShell 7 preprovision identity hook. The hook creates/reuses an environment-owned, single-tenant audience application, exposes its scope, preauthorizes Microsoft's VPN client, requires assignment and assigns the deploying user. No application password, certificate or exported token is required. Directory administration and consented Microsoft Graph permissions are distinct from subscription RBAC; missing permissions cause an actionable failure, never automatic elevation or a broader audience.

The Azure CLI and azd sessions must target the intended subscription and directory. Explicit terminal activation isolates both tools' configuration/caches under ignored repository-local directories, with local azd reusing the isolated CLI login; project cloud scripts reject the default context. Activation is process-scoped, not automatically triggered by changing folders. Entra objects are retained by normal `azd down`, reused on redeployment and deleted only through an explicit, ownership-checked final cleanup.

## Private DNS and services

Shared zones initially cover Blob, Tables, Key Vault and Service Bus. Blob and Tables use distinct endpoints. Service Bus private connectivity requires Premium; namespace-advertised DNS requirements must be checked, including the partitioned DNS namespace where applicable. Each POC disables public network access, provisions endpoint DNS zone groups and grants data-plane permissions. The hub does not deploy workloads or grant data access.

Zone links have auto-registration disabled. The resolver VNet and each participating spoke require the appropriate zone links. Peering does not inherit DNS links. Laptop profile DNS rules target the services' public namespaces so public-to-private CNAME resolution happens through the inbound resolver.

For Container Apps, recommend an internal VNet-integrated workload-profiles environment. Its POC owns a private DNS zone named from the actual environment `defaultDomain`, with wildcard and apex A records pointing to `staticIp`, linked to both hub and spoke. Apps intended for laptop access have ingress external to that private environment; app-level internal ingress is a narrower boundary. Document the environment Private Endpoint alternative, but do not implement two competing default patterns.

## Operations and lifecycle

Provide infrastructure-only Bicep with `azd provision`, useful resource-ID/DNS outputs, a reusable integration module, and a network-only spoke example. Do not deploy sample services by default. Keep the module source vendorable with its dependencies rather than introducing a private module registry.

Generate and customize the Windows VPN profile explicitly, not during infrastructure provisioning. Import and connect in the user's Azure VPN Client session; refresh the profile when topology changes. Do not silently modify machine DNS or route all internet traffic through Azure.

Disconnect a POC before deleting it: remove its named peerings and shared-zone links after verifying their target VNet. Delete workload endpoints through the POC deployment so zone-group records are removed too. Never delete the hub, reusable zones or another POC's resources during disconnection. Disconnect all POCs before shared hub teardown.

## Cost, reliability and validation

Optimize for POC scale without a monthly ceiling. The gateway, public IP, managed resolver inbound endpoint, DNS zones/queries and peering traffic incur charges independently of workload use. Prefer managed DNS reliability over a cheaper maintained VM. Gateway provisioning can take tens of minutes. No automatic shutdown or cheap unsupported Basic gateway fallback.

Check provider registration, resource-type regional availability and network conflicts before identity or paid provisioning. Validate the ARM deployment with a preview before provisioning. Metadata is not a capacity guarantee; ARM may still reject a SKU, zone or quota. If South Africa North is unsupported, fail and obtain a new design decision rather than changing regions or replacing managed DNS.

Local validation includes Bicep compilation, script parsing, offline behavioral tests and an available IaC security scan. Live acceptance requires deployment plus a real Windows VPN connection: public service names resolve to private addresses, TCP reaches the expected service, authenticated data access works, disconnecting removes private reachability, and deleting one POC leaves others unaffected. No claim of live acceptance is made without those checks.

## References

- [Gateway transit](https://learn.microsoft.com/azure/vpn-gateway/vpn-gateway-peering-gateway-transit)
- [Custom VPN audience](https://learn.microsoft.com/azure/vpn-gateway/point-to-site-entra-register-custom-app)
- [VPN client DNS and routing](https://learn.microsoft.com/azure/vpn-gateway/azure-vpn-client-optional-configurations)
- [Private endpoint DNS integration](https://learn.microsoft.com/azure/private-link/private-endpoint-dns-integration)
- [DNS Private Resolver](https://learn.microsoft.com/azure/dns/dns-private-resolver-overview)
- [Container Apps private networking and DNS](https://learn.microsoft.com/azure/container-apps/private-endpoints-with-dns)
- [Service Bus Private Link](https://learn.microsoft.com/azure/service-bus-messaging/private-link-service)
