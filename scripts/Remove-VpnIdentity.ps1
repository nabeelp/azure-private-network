#requires -Version 7.3
<#
.SYNOPSIS
Explicit, final cleanup of a verified azd environment-owned VPN application and service principal.
.DESCRIPTION
Not an azd down hook. Requires saved VPN_IDENTITY_OWNER_MARKER, VPN_APPLICATION_OBJECT_ID,
VPN_SERVICE_PRINCIPAL_OBJECT_ID, AZURE_VPN_AUDIENCE_ID and VPN_SCOPE_ID, and the same CLI
user/tenant/subscription prerequisites as Initialize-VpnIdentity.ps1. Automatically reads
the selected azd environment after verifying repository .azure\config.json and its exact
existing .azure\<defaultEnvironment>\.env path. It never lets azd implicitly create/select
an environment. The explicit azd env get-values --environment <name> --output json read imports only the
eight required non-secret identity/context values, never arbitrary saved values or secrets.
Run pwsh -File .\scripts\Remove-VpnIdentity.ps1 -WhatIf from the project directory.
Supports -WhatIf and high-impact confirmation.
Refuses deletion while any visible virtual network gateway in this subscription references
the audience. The caller must be able to enumerate all gateways; check other subscriptions
separately before cleanup if the audience was manually reused outside this environment.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param()

. (Join-Path $PSScriptRoot 'Identity.Common.ps1')

Import-VpnIdentityEnvironment
$context = Get-VpnContext
foreach ($name in @('VPN_IDENTITY_OWNER_MARKER', 'VPN_APPLICATION_OBJECT_ID',
        'VPN_SERVICE_PRINCIPAL_OBJECT_ID', 'AZURE_VPN_AUDIENCE_ID', 'VPN_SCOPE_ID')) {
    if (-not [Environment]::GetEnvironmentVariable($name)) {
        throw "Final cleanup requires explicit saved $name. Run initialization to recover partial state first."
    }
}

$gateways = @(Invoke-VpnAz -Arguments @('network', 'vnet-gateway', 'list', '--subscription', $context.Subscription))
foreach ($gateway in $gateways) {
    $configuration = $gateway['vpnClientConfiguration']
    if ($configuration -and $configuration['aadAudience'] -in @($context.AZURE_VPN_AUDIENCE_ID, "api://$($context.AZURE_VPN_AUDIENCE_ID)")) {
        throw "Gateway '$($gateway.name)' still references this VPN audience. Remove/update the gateway before final identity cleanup."
    }
}

# Permit retry after a confirmed partial deletion, but never discover a deletion target by name.
$app = Invoke-VpnGraph -Method GET -Path "/applications/$($context.VPN_APPLICATION_OBJECT_ID)" -AllowNotFound
$sp = Invoke-VpnGraph -Method GET -Path "/servicePrincipals/$($context.VPN_SERVICE_PRINCIPAL_OBJECT_ID)" -AllowNotFound
if ($app) { Assert-VpnApplication $context $app }
if ($sp) {
    $referenceApp = if ($app) { $app } else { @{ appId = $context.AZURE_VPN_AUDIENCE_ID } }
    Assert-VpnServicePrincipal $context $referenceApp $sp
}
if ($PSCmdlet.ShouldProcess(
        "azd environment '$($context.Environment)' audience $($context.AZURE_VPN_AUDIENCE_ID)",
        'Permanently delete the verified VPN service principal/application and clear saved local identity IDs')) {
    if ($sp) {
        Invoke-VpnGraph -Method DELETE -Path "/servicePrincipals/$($sp.id)" -RetryNotFound -AllowNotFound
    }
    if ($app) {
        Invoke-VpnGraph -Method DELETE -Path "/applications/$($app.id)" -RetryNotFound -AllowNotFound
    }
    $stateNames = @('AZURE_VPN_AUDIENCE_ID', 'VPN_SCOPE_ID', 'VPN_SERVICE_PRINCIPAL_OBJECT_ID',
        'VPN_APPLICATION_OBJECT_ID', 'VPN_IDENTITY_OWNER_MARKER')
    $savedState = @{}
    foreach ($name in $stateNames) { $savedState[$name] = [Environment]::GetEnvironmentVariable($name) }
    try {
        foreach ($name in $stateNames) { Set-VpnState $context $name '' }
    } catch {
        # Retain a complete retryable identity record if a local azd write fails mid-clear.
        $clearFailure = $_.Exception.Message
        $restoreFailures = [Collections.Generic.List[string]]::new()
        foreach ($name in $stateNames) {
            try { Set-VpnState $context $name $savedState[$name] }
            catch { $restoreFailures.Add("${name}: $($_.Exception.Message)") }
        }
        throw "The identity was deleted, but clearing azd state failed: $clearFailure. Saved IDs were restored where possible; rerun cleanup. State restore failures: $($restoreFailures -join '; ')"
    }
    Write-Host "VPN identity deleted and saved local identity state cleared for '$($context.Environment)'."
}
