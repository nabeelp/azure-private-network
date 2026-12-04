$ErrorActionPreference = 'Stop'
$fixture = Join-Path (Join-Path $PSScriptRoot '..\.artifacts') "preflight-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path (Join-Path $fixture 'scripts'), (Join-Path $fixture '.azure\offline-hub') -Force
foreach ($name in @('AzureContext.Common.ps1', 'Network.Common.ps1', 'Test-NetworkConfiguration.ps1', 'Invoke-PreProvision.ps1')) {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot "..\scripts\$name") -Destination (Join-Path $fixture 'scripts')
}
[System.IO.File]::WriteAllText((Join-Path $fixture '.azure\config.json'), '{"defaultEnvironment":"another-default"}')
[System.IO.File]::WriteAllText((Join-Path $fixture '.azure\offline-hub\.env'), 'AZURE_ENV_NAME=offline-hub')
[System.IO.File]::WriteAllText((Join-Path $fixture 'scripts\Initialize-VpnIdentity.ps1'), '$global:preflightIdentityCalled = $true')
$global:preflightSubscription = '11111111-1111-1111-1111-111111111111'
$global:preflightTenant = '22222222-2222-2222-2222-222222222222'
$global:preflightValues = @{ AZURE_ENV_NAME = 'offline-hub'; AZURE_SUBSCRIPTION_ID = $global:preflightSubscription }
$global:preflightIdentityCalled = $false
$global:preflightRegionSupported = $true
$global:preflightAccountMismatch = $false
$env:AZURE_ENV_NAME = 'offline-hub'
$env:AZURE_CONFIG_DIR = Join-Path $fixture '.azure\cli'
$env:AZD_CONFIG_DIR = Join-Path $fixture '.azure\azd'

function global:azd {
    param([Parameter(ValueFromRemainingArguments)][string[]] $Arguments)
    $global:LASTEXITCODE = 0
    $command = $Arguments -join ' '
    if ($command -like 'env get-values *') {
        if ($command -notlike '*--environment offline-hub*') { throw 'Read was not bound to the hook environment.' }
        ConvertTo-Json -InputObject $global:preflightValues -Compress
    } elseif ($command -like 'env set *') {
        if ($command -notlike '*--environment offline-hub*') { throw 'Write was not bound to the hook environment.' }
        $global:preflightValues[$Arguments[2]] = $Arguments[3]
    } else { throw "Unexpected azd call: $command" }
}

function global:az {
    param([Parameter(ValueFromRemainingArguments)][string[]] $Arguments)
    $global:LASTEXITCODE = 0
    $command = $Arguments -join ' '
    switch -Wildcard ($command) {
        'account show *' {
            $subscription = if ($global:preflightAccountMismatch) { '33333333-3333-3333-3333-333333333333' } else { $global:preflightSubscription }
            @{ id = $subscription; tenantId = $global:preflightTenant; user = @{ type = 'user' } } | ConvertTo-Json -Compress
        }
        'provider show *' {
            $locations = if ($global:preflightRegionSupported) { @('South Africa North') } else { @('West Europe') }
            $types = @('virtualNetworks', 'virtualNetworkGateways', 'publicIPAddresses', 'dnsResolvers', 'dnsResolvers/inboundEndpoints')
            @{
                registrationState = 'Registered'
                resourceTypes = @($types | ForEach-Object { @{ resourceType = $_; locations = $locations } })
            } | ConvertTo-Json -Depth 10 -Compress
        }
        'network vnet list *' {
            # An unrelated VNet may have no tags property at all.
            ConvertTo-Json -InputObject @(@{
                id = "/subscriptions/$global:preflightSubscription/resourceGroups/unrelated/providers/Microsoft.Network/virtualNetworks/untagged"
                addressSpace = @{ addressPrefixes = @('10.99.0.0/16') }
            }) -Depth 10 -Compress
        }
        default { throw "Unexpected Azure CLI call: $command" }
    }
}

try {
    $hook = Join-Path $fixture 'scripts\Invoke-PreProvision.ps1'
    & $hook
    if (-not $global:preflightIdentityCalled -or $global:preflightValues.AZURE_TENANT_ID -ne $global:preflightTenant) {
        throw 'Fresh configuration did not infer the CLI tenant and reach identity preparation.'
    }
    if ($global:preflightValues.AZURE_LOCATION -ne 'southafricanorth') { throw 'Region default was not persisted.' }
    $global:preflightValues['AZURE_RESOURCE_GROUP'] = 'rg-custom-network'
    $global:preflightValues['AZURE_RESOURCE_PREFIX'] = 'custom-net'
    $global:preflightIdentityCalled = $false
    & $hook
    if (-not $global:preflightIdentityCalled -or $env:AZURE_RESOURCE_GROUP -ne 'rg-custom-network' -or
        $env:AZURE_RESOURCE_PREFIX -ne 'custom-net') {
        throw 'Valid naming overrides did not reach the provisioning environment.'
    }
    foreach ($case in @(
        @{ Key = 'AZURE_RESOURCE_PREFIX'; Value = 'Invalid-Prefix' },
        @{ Key = 'AZURE_RESOURCE_PREFIX'; Value = 'ends-with-' },
        @{ Key = 'AZURE_RESOURCE_PREFIX'; Value = ('a' * 21) },
        @{ Key = 'AZURE_RESOURCE_GROUP'; Value = 'rg/invalid' },
        @{ Key = 'AZURE_RESOURCE_GROUP'; Value = 'rg-invalid.' },
        @{ Key = 'AZURE_RESOURCE_GROUP'; Value = ('a' * 91) }
    )) {
        $saved = $global:preflightValues[$case.Key]
        $global:preflightValues[$case.Key] = $case.Value
        $global:preflightIdentityCalled = $false
        $rejected = $false
        try { & $hook } catch {
            if ($_.Exception.Message -notlike "$($case.Key) must be*") { throw }
            $rejected = $true
        }
        if (-not $rejected -or $global:preflightIdentityCalled) { throw "Invalid $($case.Key) reached directory bootstrap." }
        $global:preflightValues[$case.Key] = $saved
    }
    foreach ($case in @('region', 'account')) {
        $global:preflightIdentityCalled = $false
        $global:preflightRegionSupported = $case -ne 'region'
        $global:preflightAccountMismatch = $case -eq 'account'
        $rejected = $false
        try { & $hook } catch {
            $expected = if ($case -eq 'region') { '*not advertised*' } else { '*subscription differs*' }
            if ($_.Exception.Message -notlike $expected) { throw }
            $rejected = $true
        }
        if (-not $rejected -or $global:preflightIdentityCalled) { throw "Invalid $case context reached directory bootstrap." }
    }
    Write-Host 'Preprovision tests passed (fresh defaults, naming overrides, absent tags, explicit hook environment, naming/region/account gates before identity).'
} finally {
    Remove-Item -LiteralPath $fixture -Recurse -Force
}
