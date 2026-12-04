#requires -Version 7.3
<#
.SYNOPSIS
Creates/reuses a dedicated secretless, user-restricted Entra VPN audience for an azd environment.
.DESCRIPTION
Run as the azd preprovision pwsh hook. Requires an existing Azure CLI USER session matching
AZURE_SUBSCRIPTION_ID and AZURE_TENANT_ID, plus AZURE_ENV_NAME. Azure CLI and azd logins
are independent. No login, role elevation, consent, credentials, or tenant-wide fallback occurs.
VPN_ALLOWED_USER_OBJECT_IDS optionally adds comma-delimited user object GUIDs to the current user.
Only non-secret IDs and the deterministic ownership marker are persisted with azd env set.
Identity survives azd down; invoke Remove-VpnIdentity.ps1 separately for final cleanup.
#>
[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot 'Identity.Common.ps1')

$context = Get-VpnContext
$me = Invoke-VpnGraph -Method GET -Path '/me?$select=id'
$allowedUsers = @(Get-VpnAllowedUsers -CurrentUser $me)
foreach ($userId in $allowedUsers) {
    if ($userId -ne $me.id) {
        $user = Invoke-VpnGraph -Method GET -Path "/users/${userId}?`$select=id"
        if ($user.id -ne $userId) { throw "Could not verify additional user $userId." }
    }
}

$app = Find-VpnApplication $context
if (-not $app) {
    if ($context.VPN_SERVICE_PRINCIPAL_OBJECT_ID) {
        throw 'Saved service principal exists without its application. Resolve the saved identity state explicitly.'
    }
    Set-VpnState $context 'VPN_IDENTITY_OWNER_MARKER' $context.Marker
    $app = Invoke-VpnGraph -Method POST -Path '/applications' -Body @{
        displayName = "VPN - $($context.Environment)"
        description = $context.Marker
        tags = @($context.Marker)
        signInAudience = 'AzureADMyOrg'
        api = @{ requestedAccessTokenVersion = 1; oauth2PermissionScopes = @() }
    }
    Assert-VpnApplication $context $app
}

# Persist recovery IDs before further mutations, but publish the gateway audience LAST.
Set-VpnState $context 'VPN_IDENTITY_OWNER_MARKER' $context.Marker
Set-VpnState $context 'VPN_APPLICATION_OBJECT_ID' $app.id
Assert-VpnSecretlessConfiguration $context $app
$sp = Find-VpnServicePrincipal $context $app
if (-not $sp) {
    $sp = Invoke-VpnGraph -Method POST -Path '/servicePrincipals' -RetryNotFound -Body @{
        appId = $app.appId
        tags = @($context.Marker)
        appRoleAssignmentRequired = $true
        accountEnabled = $false
    }
    # Read back the home tenant/type and assignment gate rather than trusting a create response.
    $sp = Invoke-VpnGraph -Method GET -Path "/servicePrincipals/$($sp.id)" -RetryNotFound
    Assert-VpnServicePrincipal $context $app $sp
}
Set-VpnState $context 'VPN_SERVICE_PRINCIPAL_OBJECT_ID' $sp.id
if (-not $sp.appRoleAssignmentRequired) {
    Invoke-VpnGraph -Method PATCH -Path "/servicePrincipals/$($sp.id)" -RetryNotFound -Body @{
        appRoleAssignmentRequired = $true; accountEnabled = $false
    }
}
$sp = Invoke-VpnGraph -Method GET -Path "/servicePrincipals/$($sp.id)" -RetryNotFound
if (-not $sp.appRoleAssignmentRequired) { throw 'Service principal user-assignment gate is not enabled. Refusing to configure the audience.' }
if ($sp['appRoles'] -or $sp['passwordCredentials'] -or $sp['keyCredentials']) {
    throw 'The VPN service principal has unexpected app roles or credentials. Operator review is required.'
}

$assignmentPath = "/servicePrincipals/$($sp.id)/appRoleAssignedTo"
$assignments = @(Get-VpnGraphCollection -Path $assignmentPath -RetryNotFound)
Assert-VpnAssignments -Assignments $assignments -AllowedUsers $allowedUsers -ResourceId $sp.id
foreach ($userId in $allowedUsers) {
    if ($userId -notin @($assignments | ForEach-Object { $_.principalId })) {
        # Graph defines the all-zero appRoleId as default access when no app roles exist.
        $null = Invoke-VpnGraph -Method POST -Path $assignmentPath -RetryNotFound -Body @{
            principalId = $userId; resourceId = $sp.id; appRoleId = [guid]::Empty.ToString()
        }
    }
}

$scope = @{
    id = $context.ScopeId; value = 'access_as_user'; type = 'Admin'; isEnabled = $true
    adminConsentDisplayName = 'Access the private VPN'
    adminConsentDescription = 'Connect to this environment private network using Azure VPN Client.'
}
Invoke-VpnGraph -Method PATCH -Path "/applications/$($app.id)" -RetryNotFound -Body @{
    identifierUris = @("api://$($app.appId)")
    api = @{
        requestedAccessTokenVersion = 1
        oauth2PermissionScopes = @($scope)
    }
}
# Graph validates preauthorization against scopes saved by a previous request.
Invoke-VpnGraph -Method PATCH -Path "/applications/$($app.id)" -RetryNotFound -RetryScopeNotFound -Body @{
    api = @{
        preAuthorizedApplications = @(@{
            appId = 'c632b3df-fb67-4d84-bdcf-b95ad541b5c8'
            delegatedPermissionIds = @($context.ScopeId)
        })
    }
}

$assignments = @(Get-VpnGraphCollection -Path $assignmentPath -RetryNotFound)
Assert-VpnAssignments -Assignments $assignments -AllowedUsers $allowedUsers -ResourceId $sp.id
foreach ($userId in $allowedUsers) {
    if ($userId -notin @($assignments | ForEach-Object { $_.principalId })) {
        throw "Assignment for user $userId is not visible yet. Rerun after Graph replication; the new service principal remains disabled."
    }
}
Invoke-VpnGraph -Method PATCH -Path "/servicePrincipals/$($sp.id)" -RetryNotFound -Body @{
    accountEnabled = $true; appRoleAssignmentRequired = $true
}
$verifiedSp = Invoke-VpnGraph -Method GET -Path "/servicePrincipals/$($sp.id)" -RetryNotFound
$verifiedApp = Invoke-VpnGraph -Method GET -Path "/applications/$($app.id)" -RetryNotFound
Assert-VpnServicePrincipal $context $app $verifiedSp
Assert-VpnApplication $context $verifiedApp
Assert-VpnSecretlessConfiguration $context $verifiedApp
if (-not $verifiedSp.appRoleAssignmentRequired -or -not $verifiedSp.accountEnabled -or
    "api://$($app.appId)" -notin @($verifiedApp.identifierUris) -or
    @($verifiedApp.api.oauth2PermissionScopes | Where-Object { $_.id -eq $context.ScopeId -and $_.isEnabled }).Count -ne 1 -or
    @($verifiedApp.api.preAuthorizedApplications | Where-Object {
        $_.appId -eq 'c632b3df-fb67-4d84-bdcf-b95ad541b5c8' -and $context.ScopeId -in $_.delegatedPermissionIds
    }).Count -ne 1) {
    throw 'VPN identity configuration is not fully visible/valid. Refusing to publish audience state; rerun after Graph replication.'
}
Set-VpnState $context 'VPN_SCOPE_ID' $context.ScopeId
Set-VpnState $context 'AZURE_VPN_AUDIENCE_ID' $app.appId
Write-Host "Secretless VPN identity ready for '$($context.Environment)'; access is restricted to $($allowedUsers.Count) explicit user(s)."
