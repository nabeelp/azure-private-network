#requires -Version 7.3
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AzureContext.Common.ps1')

function ConvertTo-VpnGuid {
    param([Parameter(Mandatory)][string]$Value, [Parameter(Mandatory)][string]$Name)
    $parsed = [guid]::Empty
    if (-not [guid]::TryParse($Value, [ref]$parsed) -or $parsed -eq [guid]::Empty) {
        throw "$Name must be a non-empty GUID."
    }
    $parsed.ToString()
}

function Invoke-VpnNative {
    param([Parameter(Mandatory)][string]$Command, [Parameter(Mandatory)][AllowEmptyString()][string[]]$Arguments)
    Assert-ProjectAzureContext
    # Do not use expression evaluation or log arguments: this also handles paths containing spaces.
    $PSNativeCommandUseErrorActionPreference = $false
    # Preserve empty azd env values on cleanup, regardless of the caller's preference.
    # Windows mode retains the required .cmd compatibility for Azure CLI installations.
    $PSNativeCommandArgumentPassing = 'Windows'
    $resolved = Get-Command $Command -ErrorAction Stop
    if ($IsWindows -and $resolved.CommandType -eq 'Application' -and
        [IO.Path]::GetExtension($resolved.Path) -in @('.cmd', '.bat')) {
        # PowerShell quotes whitespace, but CMD also needs bare URL metacharacters quoted.
        $Arguments = @($Arguments | ForEach-Object {
            if ($_ -match '[&|<>()^]' -and $_ -notmatch '[\s"]') { '"' + $_ + '"' }
            else { $_ }
        })
    }
    $output = & $Command @Arguments 2>&1
    $exitCode = $LASTEXITCODE
    [pscustomobject]@{ ExitCode = $exitCode; Text = ($output | Out-String).Trim() }
}

function Invoke-VpnAz {
    param([Parameter(Mandatory)][AllowEmptyString()][string[]]$Arguments, [switch]$AllowFailure)
    $result = Invoke-VpnNative -Command 'az' -Arguments ($Arguments + @('--only-show-errors', '--output', 'json'))
    if ($AllowFailure) { return $result }
    if ($result.ExitCode -ne 0) {
        throw "Azure CLI failed (exit $($result.ExitCode)). $($result.Text)"
    }
    if ($result.Text) { ConvertFrom-Json -InputObject $result.Text -AsHashtable }
}

function Invoke-VpnAzd {
    param([Parameter(Mandatory)][AllowEmptyString()][string[]]$Arguments, [switch]$Json)
    Push-Location -LiteralPath (Split-Path $PSScriptRoot -Parent)
    try { $result = Invoke-VpnNative -Command 'azd' -Arguments $Arguments }
    finally { Pop-Location }
    if ($result.ExitCode -ne 0) {
        if ($Json) {
            throw "Azure Developer CLI environment read failed (exit $($result.ExitCode)). Verify the selected azd environment; captured output is not logged because it can contain secrets."
        }
        throw "Azure Developer CLI failed (exit $($result.ExitCode)). $($result.Text)"
    }
    if ($Json) {
        try { $values = ConvertFrom-Json -InputObject $result.Text -AsHashtable }
        catch { throw 'Azure Developer CLI returned invalid environment JSON. Captured output is not logged because it can contain secrets.' }
        if ($values -isnot [System.Collections.IDictionary]) {
            throw 'Azure Developer CLI environment JSON must be an object. Captured output is not logged.'
        }
        return $values
    }
}

function Import-VpnIdentityEnvironment {
    $repositoryRoot = [IO.Path]::GetFullPath((Split-Path $PSScriptRoot -Parent))
    $azureRoot = Join-Path $repositoryRoot '.azure'
    $configPath = Join-Path $azureRoot 'config.json'
    if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) {
        throw 'Final cleanup requires an existing selected azd environment in .azure\config.json. Refusing to invoke azd because it can auto-create an environment.'
    }
    try { $selection = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json -AsHashtable }
    catch { throw 'The repository .azure\config.json is not valid JSON. Refusing to invoke azd or create/select an environment.' }
    $environmentName = if ($selection -is [System.Collections.IDictionary]) { $selection['defaultEnvironment'] } else { $null }
    if ($environmentName -isnot [string] -or $environmentName -notmatch '\A[A-Za-z0-9][A-Za-z0-9_-]*\z') {
        throw 'The repository .azure\config.json must select a nonempty, safe defaultEnvironment name (letters, digits, hyphens or underscores; no paths). Refusing to invoke azd.'
    }
    $environmentDirectory = [IO.Path]::GetFullPath((Join-Path $azureRoot $environmentName))
    if (-not [string]::Equals((Split-Path $environmentDirectory -Parent), $azureRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The selected azd environment resolves outside the repository .azure directory.'
    }
    $environmentFile = Join-Path $environmentDirectory '.env'
    if (-not (Test-Path -LiteralPath $environmentFile -PathType Leaf)) {
        throw 'The exact selected .azure\<defaultEnvironment>\.env file must already exist. Refusing to invoke azd or auto-create an environment.'
    }
    # Read the selected azd environment privately; never import arbitrary values/secrets.
    $values = Invoke-VpnAzd -Arguments @('env', 'get-values', '--environment', $environmentName, '--output', 'json', '--no-prompt') -Json
    if ($values['AZURE_ENV_NAME'] -cne $environmentName) {
        throw 'azd returned a different AZURE_ENV_NAME than the verified repository selection. Refusing to mix environment identity state.'
    }
    foreach ($name in @('AZURE_ENV_NAME', 'AZURE_SUBSCRIPTION_ID', 'AZURE_TENANT_ID',
            'AZURE_VPN_AUDIENCE_ID', 'VPN_APPLICATION_OBJECT_ID', 'VPN_SERVICE_PRINCIPAL_OBJECT_ID',
            'VPN_SCOPE_ID', 'VPN_IDENTITY_OWNER_MARKER')) {
        # Clear absent saved IDs rather than mixing another shell/environment's stale state.
        [Environment]::SetEnvironmentVariable($name, $values[$name], 'Process')
    }
}

function Set-VpnState {
    param([Parameter(Mandatory)]$Context, [Parameter(Mandatory)][string]$Name, [AllowEmptyString()][string]$Value)
    Invoke-VpnAzd -Arguments @('env', 'set', $Name, $Value, '--environment', $Context.Environment)
    [Environment]::SetEnvironmentVariable($Name, $Value, 'Process')
}

function Get-VpnContext {
    foreach ($name in @('AZURE_ENV_NAME', 'AZURE_SUBSCRIPTION_ID', 'AZURE_TENANT_ID')) {
        if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) {
            throw "$name is required. Run this script in the intended azd environment."
        }
    }
    $tenant = ConvertTo-VpnGuid $env:AZURE_TENANT_ID 'AZURE_TENANT_ID'
    $subscription = ConvertTo-VpnGuid $env:AZURE_SUBSCRIPTION_ID 'AZURE_SUBSCRIPTION_ID'
    $environmentName = $env:AZURE_ENV_NAME
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
        [Text.Encoding]::UTF8.GetBytes($environmentName))).ToLowerInvariant()
    $marker = "azpn-vpn:v1:${tenant}:${subscription}:$hash"
    $scopeHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
        [Text.Encoding]::UTF8.GetBytes("${marker}:scope:access_as_user")))
    $scopeId = [guid]::ParseExact($scopeHash.Substring(0, 32), 'N').ToString()
    $context = @{
        Tenant = $tenant; Subscription = $subscription; Environment = $environmentName
        Marker = $marker; ScopeId = $scopeId
    }
    # The current CLI context must already match; never select a subscription or initiate login.
    $account = Invoke-VpnAz -Arguments @('account', 'show')
    if ($account.tenantId -ne $tenant -or $account.id -ne $subscription) {
        throw 'The isolated Azure CLI account and azd environment differ. In the activated repository context, explicitly sign in with Azure CLI and select the required AZURE_TENANT_ID/AZURE_SUBSCRIPTION_ID; the current account does not match.'
    }
    if ($account.user.type -ne 'user') {
        throw 'An existing Azure CLI user login is required. Service-principal and managed-identity sessions cannot infer the signed-in VPN user.'
    }
    if ($account.environmentName -ne 'AzureCloud') {
        throw 'This Microsoft-registered VPN client setup supports Azure public cloud only.'
    }
    $savedMarker = [Environment]::GetEnvironmentVariable('VPN_IDENTITY_OWNER_MARKER')
    if ($savedMarker -and $savedMarker -cne $marker) {
        throw 'VPN_IDENTITY_OWNER_MARKER does not match this tenant, subscription and azd environment. Refusing to reuse another environment identity.'
    }
    foreach ($name in @('AZURE_VPN_AUDIENCE_ID', 'VPN_APPLICATION_OBJECT_ID', 'VPN_SERVICE_PRINCIPAL_OBJECT_ID', 'VPN_SCOPE_ID')) {
        $value = [Environment]::GetEnvironmentVariable($name)
        if ($value) {
            $context[$name] = ConvertTo-VpnGuid $value $name
            if (-not $savedMarker) { throw "Saved $name requires the explicit saved VPN_IDENTITY_OWNER_MARKER." }
        } else { $context[$name] = $null }
    }
    if ($context.VPN_SCOPE_ID -and $context.VPN_SCOPE_ID -ne $scopeId) {
        throw 'VPN_SCOPE_ID does not match the deterministic scope for this environment.'
    }
    $context
}

function Invoke-VpnGraph {
    param(
        [Parameter(Mandatory)][ValidateSet('GET', 'POST', 'PATCH', 'DELETE')][string]$Method,
        [Parameter(Mandatory)][string]$Path,
        [hashtable]$Body,
        [switch]$RetryNotFound,
        [switch]$RetryScopeNotFound,
        [switch]$AllowNotFound
    )
    $url = if ($Path.StartsWith('https://graph.microsoft.com/v1.0/', [StringComparison]::Ordinal)) {
        $Path
    } elseif ($Path.StartsWith('/')) { "https://graph.microsoft.com/v1.0$Path" }
    else { throw 'Refusing a Graph URL outside the Microsoft Graph v1.0 endpoint.' }
    $payloadPath = $null
    try {
        $arguments = @('rest', '--method', $Method, '--url', $url)
        if ($null -ne $Body) {
            # A unique, non-secret payload file avoids native CLI JSON quoting problems on Windows.
            $payloadPath = Join-Path $PSScriptRoot ('.vpn-identity-' + [guid]::NewGuid().ToString('N') + '.json')
            $json = ConvertTo-Json -InputObject $Body -Depth 30 -Compress
            [IO.File]::WriteAllText($payloadPath, $json, [Text.UTF8Encoding]::new($false))
            $arguments += @('--headers', 'Content-Type=application/json', '--body', "@$payloadPath")
        }
        for ($attempt = 0; $attempt -lt 5; $attempt++) {
            $result = Invoke-VpnAz -Arguments $arguments -AllowFailure
            if ($result.ExitCode -eq 0) {
                if ($result.Text) { return ConvertFrom-Json -InputObject $result.Text -AsHashtable }
                return
            }
            $notFound = $result.Text -match '(?i)\b404\b|Request_ResourceNotFound|ResourceNotFound|Not Found'
            $throttled = $result.Text -match '(?i)\b429\b|TooManyRequests|Too Many Requests'
            $serverError = $result.Text -match '(?i)\b5[0-9]{2}\b|InternalServerError|Internal Server Error|ServiceUnavailable|Service Unavailable|BadGateway|Bad Gateway|GatewayTimeout|Gateway Timeout'
            $scopeNotFound = $RetryScopeNotFound -and $Method -eq 'PATCH' -and
                $result.Text -match '(?i)\bInvalidValue\b' -and
                $result.Text -match '(?i)api\.preAuthorizedApplications\.delegatedPermissionIds has a Permission Id that cannot be found in the AppPermissions sets'
            # POST 5xx outcomes are ambiguous: rediscover by ownership marker on the next run,
            # rather than replaying an application/SP creation and creating duplicates.
            $retry = ($RetryNotFound -and $notFound) -or $scopeNotFound -or $throttled -or ($Method -ne 'POST' -and $serverError)
            if ($retry -and $attempt -lt 4) {
                Start-Sleep -Seconds ([math]::Pow(2, $attempt))
                continue
            }
            if ($notFound -and $AllowNotFound) { return $null }
            $permissionHint = if ($result.Text -match '(?i)\b40[13]\b|Authorization_RequestDenied|InvalidAuthenticationToken|Insufficient privileges|\bForbidden\b|\bUnauthorized\b') {
                ' Prerequisites: an active Cloud Application Administrator/Application Administrator role AND separately consented delegated Graph permissions for the Azure CLI caller: Application.ReadWrite.All, AppRoleAssignment.ReadWrite.All, User.Read (User.ReadBasic.All for additional users). This script never elevates roles or grants consent.'
            } else { '' }
            throw "Microsoft Graph $Method failed (exit $($result.ExitCode)). $($result.Text)$permissionHint After a partial/ambiguous failure, rerun to rediscover the environment-owned identity; do not create an app manually."
        }
    } finally {
        if ($payloadPath -and (Test-Path -LiteralPath $payloadPath)) {
            Remove-Item -LiteralPath $payloadPath -Force
        }
    }
}

function Get-VpnGraphCollection {
    param([Parameter(Mandatory)][string]$Path, [switch]$RetryNotFound)
    do {
        $page = Invoke-VpnGraph -Method GET -Path $Path -RetryNotFound:$RetryNotFound
        foreach ($item in $page.value) { $item }
        $Path = $page['@odata.nextLink']
    } while ($Path)
}

function Assert-VpnApplication {
    param([Parameter(Mandatory)]$Context, [Parameter(Mandatory)]$Application)
    if ($Application.description -cne $Context.Marker -or $Context.Marker -cnotin @($Application.tags)) {
        throw 'Application ownership marker mismatch. Refusing to modify or delete this application.'
    }
    if ($Application.signInAudience -ne 'AzureADMyOrg') {
        throw 'The owned application is not single-tenant. Operator review is required.'
    }
    if ($Context.AZURE_VPN_AUDIENCE_ID -and $Application.appId -ne $Context.AZURE_VPN_AUDIENCE_ID) {
        throw 'Saved audience ID does not match the owned application.'
    }
    if ($Context.VPN_APPLICATION_OBJECT_ID -and $Application.id -ne $Context.VPN_APPLICATION_OBJECT_ID) {
        throw 'Saved application object ID does not match the owned application.'
    }
}

function Assert-VpnServicePrincipal {
    param([Parameter(Mandatory)]$Context, [Parameter(Mandatory)]$Application, [Parameter(Mandatory)]$ServicePrincipal)
    if ($ServicePrincipal.appId -ne $Application.appId -or
        $ServicePrincipal.appOwnerOrganizationId -ne $Context.Tenant -or
        $Context.Marker -cnotin @($ServicePrincipal.tags) -or
        $ServicePrincipal.servicePrincipalType -ne 'Application') {
        throw 'Service principal ownership, application or tenant mismatch. Refusing to modify or delete it.'
    }
    if ($Context.VPN_SERVICE_PRINCIPAL_OBJECT_ID -and $ServicePrincipal.id -ne $Context.VPN_SERVICE_PRINCIPAL_OBJECT_ID) {
        throw 'Saved service principal object ID does not match the owned service principal.'
    }
}

function Find-VpnApplication {
    param([Parameter(Mandatory)]$Context)
    if ($Context.VPN_APPLICATION_OBJECT_ID) {
        $app = Invoke-VpnGraph -Method GET -Path "/applications/$($Context.VPN_APPLICATION_OBJECT_ID)" -RetryNotFound
    } elseif ($Context.AZURE_VPN_AUDIENCE_ID) {
        $app = Invoke-VpnGraph -Method GET -Path "/applications(appId='$($Context.AZURE_VPN_AUDIENCE_ID)')" -RetryNotFound
    } else {
        # Exact markers, never display names. Local filtering avoids advanced-query index lag.
        $matches = @(Get-VpnGraphCollection -Path '/applications?$select=id,appId,description,tags,signInAudience' |
            Where-Object { $_.description -ceq $Context.Marker -or $Context.Marker -cin @($_.tags) })
        if ($matches.Count -gt 1) { throw 'Multiple applications carry this ownership marker. Resolve the duplicate explicitly before retrying.' }
        if ($matches.Count -eq 0) { return $null }
        $app = Invoke-VpnGraph -Method GET -Path "/applications/$($matches[0].id)"
    }
    Assert-VpnApplication $Context $app
    $app
}

function Find-VpnServicePrincipal {
    param([Parameter(Mandatory)]$Context, [Parameter(Mandatory)]$Application)
    if ($Context.VPN_SERVICE_PRINCIPAL_OBJECT_ID) {
        $sp = Invoke-VpnGraph -Method GET -Path "/servicePrincipals/$($Context.VPN_SERVICE_PRINCIPAL_OBJECT_ID)" -RetryNotFound
    } else {
        $sp = Invoke-VpnGraph -Method GET -Path "/servicePrincipals(appId='$($Application.appId)')" -AllowNotFound
        if (-not $sp) { return $null }
    }
    Assert-VpnServicePrincipal $Context $Application $sp
    $sp
}

function Get-VpnAllowedUsers {
    param([Parameter(Mandatory)]$CurrentUser)
    $ids = @((ConvertTo-VpnGuid $CurrentUser.id 'Signed-in user object ID'))
    if (-not [string]::IsNullOrWhiteSpace($env:VPN_ALLOWED_USER_OBJECT_IDS)) {
        foreach ($value in $env:VPN_ALLOWED_USER_OBJECT_IDS.Split(',')) {
            $ids += ConvertTo-VpnGuid $value.Trim() 'VPN_ALLOWED_USER_OBJECT_IDS entry'
        }
    }
    @($ids | Select-Object -Unique)
}

function Assert-VpnAssignments {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Assignments,
        [Parameter(Mandatory)][string[]]$AllowedUsers, [Parameter(Mandatory)][string]$ResourceId)
    foreach ($assignment in $Assignments) {
        if ($assignment.principalType -ne 'User' -or
            $assignment.principalId -notin $AllowedUsers -or
            $assignment.resourceId -ne $ResourceId -or
            $assignment.appRoleId -ne [guid]::Empty.ToString()) {
            throw "Unexpected or stale VPN assignment '$($assignment.id)' for principal '$($assignment.principalId)'. Explicitly review/remove it in Microsoft Entra before retrying; this script never silently deletes user, group or service-principal assignments."
        }
    }
}

function Assert-VpnSecretlessConfiguration {
    param([Parameter(Mandatory)]$Context, [Parameter(Mandatory)]$Application)
    if ($Application['appRoles'] -or $Application['passwordCredentials'] -or $Application['keyCredentials']) {
        throw 'The owned VPN application has explicit app roles or credentials. Operator review is required; only a secretless app with default user assignments is supported.'
    }
    $api = $Application['api']
    if ($null -eq $api) { $api = @{} }
    foreach ($scope in $api['oauth2PermissionScopes']) {
        if ($scope.id -ne $Context.ScopeId -or $scope.value -ne 'access_as_user' -or $scope.type -ne 'Admin') {
            throw 'Unexpected delegated scope on the VPN application. Refusing to overwrite operator-managed configuration.'
        }
    }
    foreach ($client in $api['preAuthorizedApplications']) {
        if ($client.appId -ne 'c632b3df-fb67-4d84-bdcf-b95ad541b5c8' -or
            @($client['delegatedPermissionIds'] | Where-Object { $_ -and $_ -ne $Context.ScopeId }).Count -gt 0) {
            throw 'Unexpected preauthorized VPN client or delegated permissions. Operator review is required.'
        }
    }
    if ($api['knownClientApplications']) {
        throw 'Unexpected known client applications. Operator review is required.'
    }
    foreach ($uri in $Application['identifierUris']) {
        if ($uri -ne "api://$($Application.appId)") { throw 'Unexpected application identifier URI. Operator review is required.' }
    }
}
