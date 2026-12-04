[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot 'Network.Common.ps1')
$values = Get-NetworkEnvironment -EnvironmentName $env:AZURE_ENV_NAME
if ($values.AZURE_ENV_NAME -cnotmatch '^[a-z][a-z0-9-]{0,18}[a-z0-9]$') {
    throw 'AZURE_ENV_NAME must be 2-20 lowercase letters, digits or hyphens, beginning with a letter and ending alphanumeric.'
}
if ($values['AZURE_RESOURCE_PREFIX'] -and $values['AZURE_RESOURCE_PREFIX'] -cnotmatch '\A[a-z](?:[a-z0-9-]{0,18}[a-z0-9])?\z') {
    throw 'AZURE_RESOURCE_PREFIX must be 1-20 lowercase letters, digits or hyphens, beginning with a letter and ending alphanumeric.'
}
if ($values['AZURE_RESOURCE_GROUP'] -and (
    $values['AZURE_RESOURCE_GROUP'] -notmatch '\A[\p{L}\p{M}\p{Nd}_.()-]{1,90}\z' -or
    $values['AZURE_RESOURCE_GROUP'].EndsWith('.'))) {
    throw 'AZURE_RESOURCE_GROUP must be 1-90 letters, digits, underscores, parentheses, hyphens or periods, and must not end with a period.'
}
$account = Assert-NetworkAccount $values
if ($account.user.type -ne 'user') { throw 'Interactive user authentication is required for VPN identity bootstrap; service-principal bootstrap is not supported.' }
if (-not $values['AZURE_TENANT_ID']) {
    & azd env set AZURE_TENANT_ID $account.tenantId --environment $values.AZURE_ENV_NAME
    if ($LASTEXITCODE -ne 0) { throw 'Could not save AZURE_TENANT_ID.' }
    $values['AZURE_TENANT_ID'] = $account.tenantId
}
$defaults = @{
    AZURE_LOCATION = 'southafricanorth'
    HUB_ADDRESS_PREFIX = '10.240.0.0/22'
    SPOKE_ADDRESS_POOL = '10.241.0.0/16'
    VPN_CLIENT_ADDRESS_PREFIX = '172.30.250.0/24'
}
foreach ($key in $defaults.Keys) {
    if (-not $values[$key]) {
        & azd env set $key $defaults[$key] --environment $values.AZURE_ENV_NAME
        if ($LASTEXITCODE -ne 0) { throw "Could not save $key." }
        $values[$key] = $defaults[$key]
    }
}
if ($values.AZURE_LOCATION -cne $values.AZURE_LOCATION.ToLowerInvariant().Replace(' ', '')) {
    throw 'AZURE_LOCATION must be the canonical Azure region name, for example southafricanorth.'
}
& (Join-Path $PSScriptRoot 'Test-NetworkConfiguration.ps1') `
    -HubAddressPrefix $values.HUB_ADDRESS_PREFIX `
    -SpokeAddressPool $values.SPOKE_ADDRESS_POOL `
    -VpnClientAddressPrefix $values.VPN_CLIENT_ADDRESS_PREFIX -CheckAzure -EnvironmentName $values.AZURE_ENV_NAME

foreach ($key in $values.Keys) {
    if ($key -match '^(AZURE_|VPN_)') { [Environment]::SetEnvironmentVariable($key, [string] $values[$key], 'Process') }
}
& (Join-Path $PSScriptRoot 'Initialize-VpnIdentity.ps1')
