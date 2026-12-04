[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot 'Network.Common.ps1')
$values = Get-NetworkEnvironment -EnvironmentName $env:AZURE_ENV_NAME
$account = Assert-NetworkAccount $values
$vnets = @(Invoke-NetworkAzJson @('network', 'vnet', 'list', '--subscription', $account.id))
$hubs = @($vnets | Where-Object {
    $_['tags'] -and $_['tags']['azd-env-name'] -eq $values.AZURE_ENV_NAME -and $_['tags']['workload'] -eq 'shared-poc-networking'
})
if ($hubs.Count -gt 1) { throw 'Multiple hub VNets match this environment; resolve ownership before teardown.' }
if (-not $hubs.Count) { Write-Host 'No hub VNet remains for this environment.'; return }
$hub = $hubs[0]
if ($values['HUB_VNET_ID'] -and $hub.id -ne $values['HUB_VNET_ID']) { throw 'Saved hub ID and discovered ownership tags disagree.' }
$parts = Get-NetworkResourceParts -Id $hub.id -Type virtualNetworks
$peers = @(Invoke-NetworkAzJson @('network', 'vnet', 'peering', 'list', '--resource-group', $parts.Group, '--vnet-name', $parts.Name, '--subscription', $account.id))
if ($peers.Count) { throw 'Hub still has POC peerings. Disconnect all POCs before azd down.' }
$zones = @(Invoke-NetworkAzJson @('network', 'private-dns', 'zone', 'list', '--subscription', $account.id))
foreach ($zone in $zones) {
    $zoneParts = Get-NetworkResourceParts -Id $zone.id -Type privateDnsZones
    $links = @(Invoke-NetworkAzJson @('network', 'private-dns', 'link', 'vnet', 'list', '--resource-group', $zoneParts.Group, '--zone-name', $zone.name, '--subscription', $account.id))
    foreach ($link in $links) {
        $isSharedZone = $zoneParts.Group -eq $parts.Group
        if (($isSharedZone -and $link.virtualNetwork.id -ne $hub.id) -or
            (-not $isSharedZone -and $link.virtualNetwork.id -eq $hub.id)) {
            throw "POC DNS dependency still exists: $($link.id). Disconnect that POC before hub teardown."
        }
    }
}
Write-Host 'No remaining POC peerings or discoverable DNS dependencies. azd down retains the VPN Entra application.'
