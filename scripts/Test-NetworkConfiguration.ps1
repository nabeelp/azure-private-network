[CmdletBinding()]
param(
    [string] $HubAddressPrefix = '10.240.0.0/22',
    [string] $SpokeAddressPool = '10.241.0.0/16',
    [string] $VpnClientAddressPrefix = '172.30.250.0/24',
    [string[]] $SpokeAddressPrefixes = @(),
    [switch] $CheckAzure,
    [string] $EnvironmentName
)

. (Join-Path $PSScriptRoot 'Network.Common.ps1')
Assert-NetworkAddressPlan -Hub $HubAddressPrefix -SpokePool $SpokeAddressPool -VpnClients $VpnClientAddressPrefix -Spokes $SpokeAddressPrefixes

if ($CheckAzure) {
    $values = Get-NetworkEnvironment -EnvironmentName $EnvironmentName
    $account = Assert-NetworkAccount $values
    $location = if ($values['AZURE_LOCATION']) { $values['AZURE_LOCATION'] } else { 'southafricanorth' }
    $provider = Invoke-NetworkAzJson @('provider', 'show', '--namespace', 'Microsoft.Network', '--subscription', $account.id)
    if ($provider.registrationState -ne 'Registered') {
        throw 'Register Microsoft.Network in the selected subscription before provisioning; this preflight does not change registration.'
    }
    foreach ($type in @('virtualNetworks', 'virtualNetworkGateways', 'publicIPAddresses', 'dnsResolvers', 'dnsResolvers/inboundEndpoints')) {
        $metadata = @($provider.resourceTypes | Where-Object { $_.resourceType -eq $type })
        if ($metadata.Count -ne 1 -or $location -notin @($metadata[0].locations | ForEach-Object { $_.Replace(' ', '').ToLowerInvariant() })) {
            throw "$type is not advertised in $location for this subscription. Verify regional support; no region or DNS fallback is applied."
        }
    }
    $hubRange = ConvertTo-Ipv4Range $HubAddressPrefix
    $vpnRange = ConvertTo-Ipv4Range $VpnClientAddressPrefix
    $spokePool = ConvertTo-Ipv4Range $SpokeAddressPool
    $vnets = @(Invoke-NetworkAzJson @('network', 'vnet', 'list', '--subscription', $account.id))
    $existingSpokes = [System.Collections.Generic.List[string]]::new()
    foreach ($vnet in $vnets) {
        $isOwnHub = $vnet['tags'] -and $vnet['tags']['azd-env-name'] -eq $values.AZURE_ENV_NAME -and $vnet['tags']['workload'] -eq 'shared-poc-networking'
        foreach ($prefix in $vnet.addressSpace.addressPrefixes) {
            if ($prefix.Contains(':')) { continue }
            $range = ConvertTo-Ipv4Range $prefix
            if ($isOwnHub) {
                if ($prefix -ne $HubAddressPrefix) { throw 'Changing an existing hub address space is not supported by this workflow. Disconnect consumers and plan a migration.' }
                continue
            }
            if ((Test-NetworkRangeOverlap $range $hubRange) -or (Test-NetworkRangeOverlap $range $vpnRange)) {
                throw "Existing VNet $($vnet.id) ($prefix) overlaps the hub or VPN pool."
            }
            if (Test-NetworkRangeOverlap $range $spokePool) {
                if (-not (Test-NetworkRangeContains $spokePool $range)) {
                    throw "Existing VNet $($vnet.id) ($prefix) crosses the reserved spoke-pool boundary."
                }
                $existingSpokes.Add($prefix)
            }
        }
    }
    Assert-NetworkAddressPlan -Hub $HubAddressPrefix -SpokePool $SpokeAddressPool -VpnClients $VpnClientAddressPrefix -Spokes @($existingSpokes.ToArray() + $SpokeAddressPrefixes)
    Write-Host "Provider metadata and discoverable IPv4 VNet ranges checked for $location. SKU capacity, zone support and unobserved networks still require validation."
}
Write-Host 'Address plan is valid for the supplied ranges.'
