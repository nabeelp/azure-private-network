# Shared POC Networking

A shared networking foundation for independently managed proof-of-concept workloads and private access from a user's laptop.

## Language

**POC**:
An independently managed proof-of-concept workload that uses the shared networking foundation.
_Avoid_: Shared networking project

**Hub network**:
The shared network that provides common connectivity for multiple **POCs**.
_Avoid_: POC network

**Spoke network**:
A network owned by one **POC** and connected to the **Hub network**.
_Avoid_: Peered resource, shared subnet

**Shared networking resource group**:
The resource group containing the common networking resources, separate from each **POC's** resources.

**Private access**:
Connectivity to a **POC's** private service endpoints without enabling public access to those services.
_Avoid_: Forced internet tunneling

**Laptop VPN**:
The user connection that provides **Private access** through the **Hub network**.
_Avoid_: Build-agent connectivity, site-to-site connection

**Shared private DNS**:
The common name-resolution service through which the laptop and **Spoke networks** resolve private service addresses.

**POC integration**:
The POC-owned connections and name-resolution associations that attach a **Spoke network** to the shared foundation.
_Avoid_: Hub-owned POC resources

**Address allocation**:
An explicit reservation of a non-overlapping network address range for the hub, a **Spoke network**, or VPN clients.
_Avoid_: Automatic address discovery

**VPN admission**:
Permission for an explicitly assigned user to establish a **Laptop VPN** connection.
_Avoid_: Data access permission

**POC disconnection**:
Removal of one **POC's** integration with the shared foundation without removing the foundation or other **POCs'** integrations.
_Avoid_: Hub teardown
