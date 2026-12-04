[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9-]{0,38}[a-z0-9]$', Options = 'None')][string] $IntegrationName,
    [Parameter(Mandatory)][string] $HubVnetId,
    [Parameter(Mandatory)][string] $SpokeVnetId,
    [string[]] $SharedDnsZoneNames,
    [string[]] $PocDnsZoneIds = @()
)

. (Join-Path $PSScriptRoot 'Network.Common.ps1')
$hub = Get-NetworkResourceParts -Id $HubVnetId -Type virtualNetworks
$spoke = Get-NetworkResourceParts -Id $SpokeVnetId -Type virtualNetworks
if ($hub.Subscription -ne $spoke.Subscription -or $HubVnetId -eq $SpokeVnetId -or $hub.Group -eq $spoke.Group) {
    throw 'Hub and spoke must be distinct VNets in separate resource groups in the same subscription.'
}
$account = Invoke-NetworkAzJson @('account', 'show')
if ($account.id -ne $hub.Subscription) { throw 'Explicitly select the intended subscription in Azure CLI before disconnecting a POC.' }
if (-not $SharedDnsZoneNames) {
    $SharedDnsZoneNames = @(Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\infra\dns-zones.json') -Raw | ConvertFrom-Json)
}
$vnets = @(Invoke-NetworkAzJson @('network', 'vnet', 'list', '--subscription', $hub.Subscription))
$existingHub = @($vnets | Where-Object { $_.id -eq $HubVnetId })
if ($existingHub.Count -and (-not $existingHub[0]['tags'] -or $existingHub[0]['tags']['workload'] -ne 'shared-poc-networking')) {
    throw 'The supplied hub does not have the shared-poc-networking ownership tag.'
}
$deletions = [System.Collections.Generic.List[object]]::new()
foreach ($side in @(
    @{ Parts = $hub; Id = $HubVnetId; Remote = $SpokeVnetId; Peering = "to-$IntegrationName" },
    @{ Parts = $spoke; Id = $SpokeVnetId; Remote = $HubVnetId; Peering = 'to-shared-hub' }
)) {
    if (-not @($vnets | Where-Object { $_.id -eq $side.Id }).Count) {
        Write-Host "VNet already absent: $($side.Id)"
        continue
    }
    $peerings = @(Invoke-NetworkAzJson @('network', 'vnet', 'peering', 'list', '--resource-group', $side.Parts.Group, '--vnet-name', $side.Parts.Name, '--subscription', $hub.Subscription))
    foreach ($peering in @($peerings | Where-Object { $_.name -eq $side.Peering })) {
        if ($peering.remoteVirtualNetwork.id -ne $side.Remote) { throw "Refusing to delete peering $($side.Peering): remote VNet differs." }
        $deletions.Add(@{ Id = "$($side.Id)/virtualNetworkPeerings/$($side.Peering)"; Api = '2024-07-01' })
    }
}
$allZones = @(Invoke-NetworkAzJson @('network', 'private-dns', 'zone', 'list', '--subscription', $hub.Subscription))
$zoneTargets = [System.Collections.Generic.List[object]]::new()
foreach ($name in $SharedDnsZoneNames) {
    $id = "/subscriptions/$($hub.Subscription)/resourceGroups/$($hub.Group)/providers/Microsoft.Network/privateDnsZones/$name"
    $zoneTargets.Add(@{ Id = $id; Link = "poc-$IntegrationName"; Vnet = $SpokeVnetId })
}
foreach ($id in $PocDnsZoneIds) {
    $zone = Get-NetworkResourceParts -Id $id -Type privateDnsZones
    if ($zone.Subscription -ne $spoke.Subscription -or $zone.Group -ne $spoke.Group) { throw 'POC-specific DNS zones must belong to the spoke resource group.' }
    $zoneTargets.Add(@{ Id = $id; Link = "hub-$IntegrationName"; Vnet = $HubVnetId })
    $zoneTargets.Add(@{ Id = $id; Link = "spoke-$IntegrationName"; Vnet = $SpokeVnetId })
}
foreach ($target in $zoneTargets) {
    if (-not @($allZones | Where-Object { $_.id -eq $target.Id }).Count) { continue }
    $zone = Get-NetworkResourceParts -Id $target.Id -Type privateDnsZones
    $links = @(Invoke-NetworkAzJson @('network', 'private-dns', 'link', 'vnet', 'list', '--resource-group', $zone.Group, '--zone-name', $zone.Name, '--subscription', $hub.Subscription))
    foreach ($link in @($links | Where-Object { $_.name -eq $target.Link })) {
        if ($link.virtualNetwork.id -ne $target.Vnet) { throw "Refusing to delete DNS link $($target.Link): VNet differs." }
        $deletions.Add(@{ Id = "$($target.Id)/virtualNetworkLinks/$($target.Link)"; Api = '2024-06-01' })
    }
}
foreach ($deletion in $deletions) {
    if ($PSCmdlet.ShouldProcess($deletion.Id, 'Remove this POC integration object')) {
        $null = Invoke-NetworkAzJson @('resource', 'delete', '--ids', $deletion.Id, '--api-version', $deletion.Api, '--subscription', $hub.Subscription)
    }
}
Write-Host "Disconnection plan contained $($deletions.Count) integration objects. Shared resources and workload endpoints were not deleted."
