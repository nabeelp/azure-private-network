$ErrorActionPreference = 'Stop'
$fixture = Join-Path (Join-Path $PSScriptRoot '..\.artifacts') "teardown-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path (Join-Path $fixture 'scripts'), (Join-Path $fixture '.azure\offline-hub') -Force
foreach ($name in @('AzureContext.Common.ps1', 'Network.Common.ps1', 'Test-HubTeardown.ps1')) {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot "..\scripts\$name") -Destination (Join-Path $fixture 'scripts')
}
[System.IO.File]::WriteAllText((Join-Path $fixture '.azure\config.json'), '{"defaultEnvironment":"offline-hub"}')
[System.IO.File]::WriteAllText((Join-Path $fixture '.azure\offline-hub\.env'), 'AZURE_ENV_NAME=offline-hub')
$global:teardownSub = '11111111-1111-1111-1111-111111111111'
$global:teardownHub = "/subscriptions/$global:teardownSub/resourceGroups/rg-hub/providers/Microsoft.Network/virtualNetworks/hub"
$global:teardownMode = 'clean'
$env:AZURE_ENV_NAME = 'offline-hub'
$env:AZURE_CONFIG_DIR = Join-Path $fixture '.azure\cli'
$env:AZD_CONFIG_DIR = Join-Path $fixture '.azure\azd'

function global:azd {
    param([Parameter(ValueFromRemainingArguments)][string[]] $Arguments)
    if (($Arguments -join ' ') -notlike 'env get-values *') { throw 'Teardown attempted an unexpected azd operation.' }
    $global:LASTEXITCODE = 0
    @{ AZURE_ENV_NAME = 'offline-hub'; AZURE_SUBSCRIPTION_ID = $global:teardownSub } | ConvertTo-Json -Compress
}

function global:az {
    param([Parameter(ValueFromRemainingArguments)][string[]] $Arguments)
    $global:LASTEXITCODE = 0
    $command = $Arguments -join ' '
    switch -Wildcard ($command) {
        'account show *' { @{ id = $global:teardownSub; tenantId = '22222222-2222-2222-2222-222222222222' } | ConvertTo-Json -Compress }
        'network vnet list *' {
            ConvertTo-Json -InputObject @(@{
                id = $global:teardownHub
                tags = @{ 'azd-env-name' = 'offline-hub'; workload = 'shared-poc-networking' }
            }) -Depth 10 -Compress
        }
        'network vnet peering list *' {
            $peers = if ($global:teardownMode -eq 'peering') { @(@{ name = 'to-other-poc' }) } else { @() }
            ConvertTo-Json -InputObject @($peers) -Compress
        }
        'network private-dns zone list *' {
            ConvertTo-Json -InputObject @(
                @{ id = "/subscriptions/$global:teardownSub/resourceGroups/rg-hub/providers/Microsoft.Network/privateDnsZones/privatelink.blob.core.windows.net"; name = 'privatelink.blob.core.windows.net' },
                @{ id = "/subscriptions/$global:teardownSub/resourceGroups/rg-poc/providers/Microsoft.Network/privateDnsZones/poc.azurecontainerapps.io"; name = 'poc.azurecontainerapps.io' }
            ) -Compress
        }
        'network private-dns link vnet list *' {
            $links = if ($command -like '*--resource-group rg-hub *') {
                if ($global:teardownMode -eq 'spoke-dns') {
                    @(@{ id = 'shared-zone-poc-link'; virtualNetwork = @{ id = 'another-spoke' } })
                } else { @(@{ id = 'shared-hub-link'; virtualNetwork = @{ id = $global:teardownHub } }) }
            } elseif ($global:teardownMode -eq 'poc-dns') {
                @(@{ id = 'poc-owned-hub-link'; virtualNetwork = @{ id = $global:teardownHub } })
            } else { @() }
            ConvertTo-Json -InputObject @($links) -Depth 10 -Compress
        }
        default { throw "Teardown attempted an unexpected or mutating CLI command: $command" }
    }
}

try {
    $hook = Join-Path $fixture 'scripts\Test-HubTeardown.ps1'
    & $hook
    foreach ($mode in @('peering', 'spoke-dns', 'poc-dns')) {
        $global:teardownMode = $mode
        $rejected = $false
        try { & $hook } catch {
            if ($_.Exception.Message -notlike '*Disconnect*') { throw }
            $rejected = $true
        }
        if (-not $rejected) { throw "Hub teardown was allowed with remaining $mode dependencies." }
    }
    Write-Host 'Hub teardown tests passed (clean hub allowed; peerings, shared-zone spokes and POC-owned hub links blocked).'
} finally {
    Remove-Item -LiteralPath $fixture -Recurse -Force
}
