$ErrorActionPreference = 'Stop'
$env:AZURE_CONFIG_DIR = Join-Path $PSScriptRoot '..\.azure\cli'
$env:AZD_CONFIG_DIR = Join-Path $PSScriptRoot '..\.azure\azd'
$global:networkTestSubscription = '11111111-1111-1111-1111-111111111111'
$global:networkTestHubId = "/subscriptions/$global:networkTestSubscription/resourceGroups/rg-hub/providers/Microsoft.Network/virtualNetworks/hub"
$global:networkTestSpokeId = "/subscriptions/$global:networkTestSubscription/resourceGroups/rg-poc/providers/Microsoft.Network/virtualNetworks/poc"
$global:networkTestZoneId = "/subscriptions/$global:networkTestSubscription/resourceGroups/rg-hub/providers/Microsoft.Network/privateDnsZones/privatelink.blob.core.windows.net"
$global:networkTestWrites = [System.Collections.Generic.List[string]]::new()
$global:networkTestMissing = $false
$global:networkTestWrongRemote = $false
$global:networkTestWrongDns = $false

function global:az {
    param([Parameter(ValueFromRemainingArguments)][string[]] $Arguments)
    $global:LASTEXITCODE = 0
    $command = $Arguments -join ' '
    $result = switch -Wildcard ($command) {
        'account show *' { @{ id = $global:networkTestSubscription }; break }
        'network vnet list *' {
            if ($global:networkTestMissing) { @() } else {
                @(
                    @{ id = $global:networkTestHubId; tags = @{ workload = 'shared-poc-networking' } },
                    @{ id = $global:networkTestSpokeId; tags = @{} }
                )
            }
            break
        }
        'network vnet peering list *' {
            if ($command -like '*--vnet-name hub *') {
                $remote = if ($global:networkTestWrongRemote) { "$global:networkTestSpokeId-other" } else { $global:networkTestSpokeId }
                @(@{ name = 'to-test-poc'; remoteVirtualNetwork = @{ id = $remote } })
            } else {
                @(@{ name = 'to-shared-hub'; remoteVirtualNetwork = @{ id = $global:networkTestHubId } })
            }
            break
        }
        'network private-dns zone list *' {
            if ($global:networkTestMissing) { @() } else { @(@{ id = $global:networkTestZoneId }) }
            break
        }
        'network private-dns link vnet list *' {
            $remote = if ($global:networkTestWrongDns) { "$global:networkTestSpokeId-other" } else { $global:networkTestSpokeId }
            @(@{ name = 'poc-test-poc'; virtualNetwork = @{ id = $remote } })
            break
        }
        'resource delete *' { $global:networkTestWrites.Add($command); $null; break }
        default { throw "Unexpected test CLI invocation: $command" }
    }
    ConvertTo-Json -InputObject @($result) -Depth 10 -Compress |
        ForEach-Object {
            if ($command -like 'account show *') { (@($result)[0] | ConvertTo-Json -Compress) } else { $_ }
        }
}

$scriptPath = Join-Path $PSScriptRoot '..\scripts\Disconnect-PocNetwork.ps1'
$parameters = @{
    IntegrationName = 'test-poc'
    HubVnetId = $global:networkTestHubId
    SpokeVnetId = $global:networkTestSpokeId
    SharedDnsZoneNames = @('privatelink.blob.core.windows.net')
}
& $scriptPath @parameters -WhatIf
if ($global:networkTestWrites.Count) { throw 'WhatIf performed a deletion.' }
& $scriptPath @parameters -Confirm:$false
if ($global:networkTestWrites.Count -ne 3) { throw 'Expected exactly the two peerings and one POC DNS link to be removed.' }
$global:networkTestWrites.Clear()
foreach ($kind in @('Peering', 'Dns')) {
    $global:networkTestWrongRemote = $kind -eq 'Peering'
    $global:networkTestWrongDns = $kind -eq 'Dns'
    $rejected = $false
    try { & $scriptPath @parameters -Confirm:$false } catch {
        if ($_.Exception.Message -notlike '*Refusing to delete*differs*') { throw }
        $rejected = $true
    }
    if (-not $rejected -or $global:networkTestWrites.Count) { throw "Ownership mismatch ($kind) did not fail before deletion." }
}
$global:networkTestWrongRemote = $false
$global:networkTestWrongDns = $false
$global:networkTestMissing = $true
& $scriptPath @parameters -Confirm:$false
if ($global:networkTestWrites.Count) { throw 'Already-removed integrations triggered a deletion.' }
Write-Host 'POC lifecycle tests passed (WhatIf, exact deletion set, ownership mismatch, repeat cleanup).'
