#requires -Version 7.3
<#
.SYNOPSIS
Offline identity regression tests. No Azure CLI, azd, credentials or Pester required.
.EXAMPLE
pwsh -NoProfile -File .\tests\Identity.Tests.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$common = Join-Path $root 'scripts\Identity.Common.ps1'
$initialize = Join-Path $root 'scripts\Initialize-VpnIdentity.ps1'
$remove = Join-Path $root 'scripts\Remove-VpnIdentity.ps1'
$stateNames = @('AZURE_ENV_NAME', 'AZURE_SUBSCRIPTION_ID', 'AZURE_TENANT_ID', 'VPN_ALLOWED_USER_OBJECT_IDS',
    'VPN_IDENTITY_OWNER_MARKER', 'VPN_APPLICATION_OBJECT_ID', 'VPN_SERVICE_PRINCIPAL_OBJECT_ID',
    'VPN_SCOPE_ID', 'AZURE_VPN_AUDIENCE_ID', 'VPN_TEST_UNRELATED_SECRET', 'AZURE_CONFIG_DIR', 'AZD_CONFIG_DIR')
$originalEnvironment = @{}
foreach ($name in $stateNames) { $originalEnvironment[$name] = [Environment]::GetEnvironmentVariable($name) }
$script:passed = 0

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
}
function Assert-Throws {
    param([scriptblock]$Action, [string]$Pattern)
    try { & $Action } catch {
        if ($_.Exception.Message -notmatch $Pattern) { throw "Wrong failure; expected '$Pattern', got '$($_.Exception.Message)'." }
        return
    }
    throw "Expected a failure matching '$Pattern'."
}
function Complete-Test {
    param([string]$Name)
    $script:passed++
    Write-Host "PASS $Name"
}

try {
    $env:AZURE_CONFIG_DIR = Join-Path $root '.azure\cli'
    $env:AZD_CONFIG_DIR = Join-Path $root '.azure\azd'
    foreach ($path in @($common, $initialize, $remove, $PSCommandPath)) {
        $tokens = $null; $parseErrors = $null
        $null = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$parseErrors)
        Assert-True ($parseErrors.Count -eq 0) "PowerShell parser: $path"
    }
    Complete-Test 'PowerShell parser (all four owned files)'
    . $common
    # Mock below the public CLI wrappers so scripts exercise real argument forwarding,
    # serialization, ownership validation, retries and orchestration without cloud calls.
    function Invoke-VpnFakeCommand {
        param([string]$Command, [string[]]$Arguments)
        $script:calls.Add(@{ Command = $Command; Arguments = $Arguments })
        if ($Command -eq 'azd') {
            Assert-True ((Get-Location).Path -eq $root) 'all azd operations are anchored to the script repository, not the caller directory'
            if ($Arguments[0] -eq 'env' -and $Arguments[1] -eq 'get-values') {
                Assert-True (($Arguments -join ' ') -eq "env get-values --environment $script:selectedEnvironment --output json --no-prompt") 'read exact selected azd environment as JSON without prompts'
                return @{ ExitCode = 0; Text = (ConvertTo-Json -InputObject $script:persisted -Compress) }
            }
            if ($Arguments[0] -ne 'env' -or $Arguments[1] -ne 'set') { throw 'Unexpected azd command.' }
            Assert-True ($Arguments[5] -eq $env:AZURE_ENV_NAME) 'azd environment argument remains one value'
            if ($Arguments[2] -eq $script:azdFailureKey -and $script:azdFailureCount -gt 0) {
                $script:azdFailureCount--
                return @{ ExitCode = 1; Text = 'simulated local environment write failure' }
            }
            $script:persisted[$Arguments[2]] = $Arguments[3]
            return @{ ExitCode = 0; Text = '' }
        }
        if ($Command -ne 'az') { throw "Unexpected executable $Command." }
        if ($Arguments[0] -eq 'account') {
            $data = @{
                id = $script:accountSubscription; tenantId = $env:AZURE_TENANT_ID
                user = @{ type = $script:accountType }; environmentName = 'AzureCloud'
            }
        } elseif ($Arguments[0] -eq 'network') {
            $data = @($script:gateways)
        } elseif ($Arguments[0] -eq 'rest') {
            $method = $Arguments[[array]::IndexOf($Arguments, '--method') + 1]
            $url = $Arguments[[array]::IndexOf($Arguments, '--url') + 1]
            $body = $null
            if ('--body' -in $Arguments) {
                $fileArgument = $Arguments[[array]::IndexOf($Arguments, '--body') + 1]
                Assert-True ($fileArgument.StartsWith('@')) 'JSON forwarded through a payload file'
                $script:payloadFiles.Add($fileArgument.Substring(1))
                $body = Get-Content -LiteralPath $fileArgument.Substring(1) -Raw | ConvertFrom-Json -AsHashtable
            }
            $script:events.Add("$method $url")
            if ($script:failurePattern -and "$method $url" -match $script:failurePattern) {
                if ($script:failureCount -gt 0) {
                    $script:failureCount--
                    return @{ ExitCode = 1; Text = $script:failureText }
                }
            }
            $path = $url.Replace('https://graph.microsoft.com/v1.0', '')
            $data = $null
            switch -Regex ($path) {
                '^/me\?' { $data = @{ id = $script:userId }; break }
                '^/users/' { $data = @{ id = ($path.Split('/')[2].Split('?')[0]) }; break }
                '^/applications\?' {
                    $data = @{ value = @($script:app | Where-Object { $null -ne $_ }) }; break
                }
                '^/applications$' {
                    Assert-True ($method -eq 'POST') 'application created only using POST'
                    Assert-True ($body.displayName -eq "VPN - $env:AZURE_ENV_NAME") 'display name JSON escaping roundtrip'
                    $script:appCreates++
                    $script:app = @{
                        id = '44444444-4444-4444-8444-444444444444'
                        appId = '55555555-5555-4555-8555-555555555555'
                        description = $body.description; tags = $body.tags; signInAudience = $body.signInAudience
                        appRoles = @(); passwordCredentials = @(); keyCredentials = @(); identifierUris = @()
                        api = @{ knownClientApplications = @(); oauth2PermissionScopes = @(); preAuthorizedApplications = @() }
                    }
                    $data = $script:app; break
                }
                '^/applications[/\(]' {
                    if (-not $script:app) { return @{ ExitCode = 1; Text = 'ERROR: Not Found (404)' } }
                    if ($method -eq 'PATCH') {
                        Assert-True ($script:sp.appRoleAssignmentRequired) 'assignment gate enabled before exposing API'
                        if ($body.ContainsKey('api')) {
                            $existingScopeIds = @($script:app.api.oauth2PermissionScopes | ForEach-Object { $_.id })
                            $scopeMissing = $false
                            foreach ($client in $body.api['preAuthorizedApplications']) {
                                foreach ($permissionId in $client.delegatedPermissionIds) {
                                    if ($permissionId -notin $existingScopeIds) { $scopeMissing = $true }
                                }
                            }
                            if ($body.api.ContainsKey('preAuthorizedApplications') -and $script:scopePropagationFailures -gt 0) {
                                $script:scopePropagationFailures--
                                $scopeMissing = $true
                            }
                            if ($scopeMissing) { return @{ ExitCode = 1; Text = $script:scopeNotFoundText } }
                            foreach ($key in $body.api.Keys) { $script:app.api[$key] = $body.api[$key] }
                        }
                        foreach ($key in $body.Keys | Where-Object { $_ -ne 'api' }) { $script:app[$key] = $body[$key] }
                    } elseif ($method -eq 'DELETE') {
                        $script:app = $null
                        break
                    } else { $data = $script:app }
                    break
                }
                '^/servicePrincipals$' {
                    Assert-True ($body.appRoleAssignmentRequired -and -not $body.accountEnabled) 'new service principal starts fail closed'
                    $script:spCreates++
                    $script:sp = @{
                        id = '66666666-6666-4666-8666-666666666666'
                        appId = $body.appId; tags = $body.tags; appOwnerOrganizationId = $env:AZURE_TENANT_ID
                        servicePrincipalType = 'Application'; appRoleAssignmentRequired = $body.appRoleAssignmentRequired
                        accountEnabled = $body.accountEnabled; appRoles = @(); passwordCredentials = @(); keyCredentials = @()
                    }
                    $data = $script:sp; break
                }
                '/appRoleAssignedTo$' {
                    if ($method -eq 'POST') {
                        Assert-True ($body.appRoleId -eq [guid]::Empty.ToString()) 'default app role assignment ID'
                        $script:assignments.Add(@{
                            id = [guid]::NewGuid().ToString(); principalType = 'User'
                            principalId = $body.principalId; resourceId = $body.resourceId; appRoleId = $body.appRoleId
                        })
                    } else { $data = @{ value = @($script:assignments.ToArray()) } }
                    break
                }
                '^/servicePrincipals[/\(]' {
                    if (-not $script:sp) { return @{ ExitCode = 1; Text = 'ERROR: Not Found (404)' } }
                    if ($method -eq 'PATCH') {
                        foreach ($key in $body.Keys) { $script:sp[$key] = $body[$key] }
                    } elseif ($method -eq 'DELETE') { $script:sp = $null }
                    else { $data = $script:sp }
                    break
                }
                default { throw "Unmocked Graph request: $method $path" }
            }
        } else { throw "Unmocked Azure CLI request: $($Arguments[0])" }
        $text = if ($null -ne $data) { ConvertTo-Json -InputObject $data -Depth 30 -Compress } else { '' }
        @{ ExitCode = 0; Text = $text }
    }
    function az {
        $result = Invoke-VpnFakeCommand -Command 'az' -Arguments $args
        $global:LASTEXITCODE = $result.ExitCode
        $result.Text
    }
    function azd {
        $result = Invoke-VpnFakeCommand -Command 'azd' -Arguments $args
        $global:LASTEXITCODE = $result.ExitCode
        $result.Text
    }
    function Start-Sleep {
        param([int]$Seconds)
        $script:sleeps++
    }
    function Test-Path {
        param([string]$LiteralPath, [string]$PathType)
        if ($LiteralPath -eq $script:selectionConfigPath) { return $script:selectionConfigExists }
        if ($LiteralPath -eq $script:selectionEnvironmentFile) { return $script:selectionEnvironmentExists }
        Microsoft.PowerShell.Management\Test-Path @PSBoundParameters
    }
    function Get-Content {
        param([string]$LiteralPath, [switch]$Raw)
        if ($LiteralPath -eq $script:selectionConfigPath) { return $script:selectionConfigJson }
        Microsoft.PowerShell.Management\Get-Content @PSBoundParameters
    }
    function Invoke-TestInitialize { . $initialize }
    function Invoke-TestRemove {
        [CmdletBinding(SupportsShouldProcess)]
        param()
        . $remove @PSBoundParameters
    }
    function Reset-Fixture {
        foreach ($name in $stateNames) { [Environment]::SetEnvironmentVariable($name, $null, 'Process') }
        $env:AZURE_CONFIG_DIR = Join-Path $root '.azure\cli'
        $env:AZD_CONFIG_DIR = Join-Path $root '.azure\azd'
        $env:AZURE_ENV_NAME = 'offline-demo'
        $env:AZURE_TENANT_ID = '11111111-1111-4111-8111-111111111111'
        $env:AZURE_SUBSCRIPTION_ID = '22222222-2222-4222-8222-222222222222'
        $script:userId = '33333333-3333-4333-8333-333333333333'
        $script:accountSubscription = $env:AZURE_SUBSCRIPTION_ID
        $script:accountType = 'user'
        $script:app = $null; $script:sp = $null
        $script:appCreates = 0; $script:spCreates = 0
        $script:assignments = [Collections.Generic.List[object]]::new()
        $script:calls = [Collections.Generic.List[object]]::new()
        $script:events = [Collections.Generic.List[string]]::new()
        $script:payloadFiles = [Collections.Generic.List[string]]::new()
        $script:gateways = @()
        $script:persisted = @{
            AZURE_ENV_NAME = $env:AZURE_ENV_NAME
            AZURE_TENANT_ID = $env:AZURE_TENANT_ID
            AZURE_SUBSCRIPTION_ID = $env:AZURE_SUBSCRIPTION_ID
            VPN_TEST_UNRELATED_SECRET = 'offline-sensitive-sentinel'
        }
        $script:failurePattern = ''; $script:failureText = ''; $script:failureCount = 0; $script:sleeps = 0
        $script:scopePropagationFailures = 0
        $script:scopeNotFoundText = 'ERROR: Bad Request({"error":{"code":"InvalidValue","message":"Property api.preAuthorizedApplications.delegatedPermissionIds has a Permission Id that cannot be found in the AppPermissions sets."}})'
        $script:azdFailureKey = ''; $script:azdFailureCount = 0
        $script:selectedEnvironment = $env:AZURE_ENV_NAME
        $script:selectionConfigPath = Join-Path $root '.azure\config.json'
        $script:selectionEnvironmentFile = Join-Path $root ".azure\$script:selectedEnvironment\.env"
        $script:selectionConfigExists = $true; $script:selectionEnvironmentExists = $true
        $script:selectionConfigJson = ConvertTo-Json -InputObject @{ defaultEnvironment = $script:selectedEnvironment } -Compress
    }

    Reset-Fixture
    $script:selectionConfigJson = '{"defaultEnvironment":"different-default"}'
    Invoke-TestInitialize
    Assert-True ($script:appCreates -eq 1 -and $script:spCreates -eq 1) 'initial identity created once'
    Assert-True ($script:assignments.Count -eq 1 -and $script:assignments[0].principalId -eq $script:userId) 'only signed-in user assigned'
    Assert-True ($script:sp.appRoleAssignmentRequired -and $script:sp.accountEnabled) 'final assignment gate enforced'
    Assert-True ($script:persisted.AZURE_VPN_AUDIENCE_ID -eq $script:app.appId) 'audience is application ID'
    $persistCalls = @($script:calls | Where-Object { $_.Command -eq 'azd' })
    Assert-True ($persistCalls[-1].Arguments[2] -eq 'AZURE_VPN_AUDIENCE_ID') 'audience published last'
    Assert-True (@($script:payloadFiles | Where-Object { Test-Path -LiteralPath $_ }).Count -eq 0) 'only owned payload files cleaned'
    $null = Invoke-VpnGraph -Method PATCH -Path "/applications/$($script:app.id)" -Body @{ displayName = 'VPN "quoted" & demo' }
    Assert-True ($script:app.displayName -ceq 'VPN "quoted" & demo') 'JSON quotes and ampersands roundtrip through native payload'
    Invoke-TestInitialize
    Assert-True ($script:appCreates -eq 1 -and $script:spCreates -eq 1 -and $script:assignments.Count -eq 1) 'rerun idempotent'
    Complete-Test 'secretless bootstrap, default assignment, JSON escaping, audience-last and idempotent rerun'
    Assert-True (@($script:calls | Where-Object {
        $_.Command -eq 'azd' -and $_.Arguments[1] -eq 'get-values'
    }).Count -eq 0) 'initializer never reads selected-default identity values'
    Assert-True (@($script:calls | Where-Object {
        $_.Command -eq 'azd' -and $_.Arguments[1] -eq 'set' -and
        ($_.Arguments[4] -ne '--environment' -or $_.Arguments[5] -cne $env:AZURE_ENV_NAME)
    }).Count -eq 0) 'hook identity writes target current AZURE_ENV_NAME even when selected default differs'
    Assert-VpnSecretlessConfiguration -Context (Get-VpnContext) -Application @{}
    Assert-VpnSecretlessConfiguration -Context (Get-VpnContext) -Application @{ api = @{} }
    Complete-Test 'current hook environment overrides selected default; optional Graph keys are StrictMode-safe'
    $script:selectionConfigJson = ConvertTo-Json -InputObject @{ defaultEnvironment = $script:selectedEnvironment } -Compress

    $marker = $env:VPN_IDENTITY_OWNER_MARKER
    foreach ($name in @('VPN_APPLICATION_OBJECT_ID', 'VPN_SERVICE_PRINCIPAL_OBJECT_ID', 'VPN_SCOPE_ID', 'AZURE_VPN_AUDIENCE_ID')) {
        [Environment]::SetEnvironmentVariable($name, $null, 'Process')
    }
    Invoke-TestInitialize
    Assert-True ($script:appCreates -eq 1 -and $script:spCreates -eq 1) 'recover resources by exact marker, not name'
    Assert-True ($env:VPN_IDENTITY_OWNER_MARKER -ceq $marker) 'stable marker'
    Complete-Test 'partial local-state recovery by exact ownership marker'

    $env:VPN_ALLOWED_USER_OBJECT_IDS = '77777777-7777-4777-8777-777777777777'
    Invoke-TestInitialize
    Assert-True ($script:assignments.Count -eq 2) 'explicit additional user assigned'
    $env:VPN_ALLOWED_USER_OBJECT_IDS = ''
    Assert-Throws { Invoke-TestInitialize } 'Unexpected or stale VPN assignment'
    $script:assignments.RemoveAt(1)
    $script:assignments[0].principalType = 'Group'
    Assert-Throws { Invoke-TestInitialize } 'Unexpected or stale VPN assignment'
    $script:assignments[0].principalType = 'User'
    Complete-Test 'explicit additional users, stale users and group assignments fail closed'

    $script:app.description = 'someone else'
    Assert-Throws { Invoke-TestInitialize } 'ownership marker mismatch'
    $script:app.description = $marker
    $script:sp.appOwnerOrganizationId = '88888888-8888-4888-8888-888888888888'
    Assert-Throws { Invoke-TestInitialize } 'tenant mismatch'
    $script:sp.appOwnerOrganizationId = $env:AZURE_TENANT_ID
    $env:VPN_IDENTITY_OWNER_MARKER = 'another environment'
    Assert-Throws { Invoke-TestInitialize } 'does not match'
    $env:VPN_IDENTITY_OWNER_MARKER = $marker
    $script:accountType = 'servicePrincipal'
    Assert-Throws { Invoke-TestInitialize } 'user login is required'
    $script:accountType = 'user'
    $script:accountSubscription = '99999999-9999-4999-8999-999999999999'
    Assert-Throws { Invoke-TestInitialize } 'current account does not match'
    $script:accountSubscription = $env:AZURE_SUBSCRIPTION_ID
    $env:VPN_ALLOWED_USER_OBJECT_IDS = 'not-a-guid'
    Assert-Throws { Invoke-TestInitialize } 'must be a non-empty GUID'
    $env:VPN_ALLOWED_USER_OBJECT_IDS = ''
    Complete-Test 'ownership, tenant, subscription, CLI user and explicit GUID validation'

    $script:failurePattern = '^GET .*?/me'
    $script:failureCount = 2; $script:failureText = 'ERROR: TooManyRequests (429)'
    Invoke-TestInitialize
    Assert-True ($script:sleeps -eq 2) '429 bounded retry'
    $script:failureCount = 9; $script:failureText = 'ERROR: Authorization_RequestDenied (403)'
    Assert-Throws { Invoke-TestInitialize } 'AppRoleAssignment.ReadWrite.All'
    Assert-True ($script:failureCount -eq 8) '403 not retried'
    $script:failureText = '--only-show-errors was unexpected at this time.'
    try { Invoke-TestInitialize; throw 'Expected the simulated command failure.' } catch {
        Assert-True ($_.Exception.Message -match '--only-show-errors was unexpected') 'local execution failure is preserved'
        Assert-True ($_.Exception.Message -notmatch 'Prerequisites:') 'local execution errors do not imply missing Graph permissions'
    }
    $script:failurePattern = ''
    Complete-Test 'transient retries, actionable 403 and distinct local execution failure'

    $script:failurePattern = '^GET .*?/me'
    $script:failureCount = 1; $script:failureText = 'ERROR: ServiceUnavailable (503)'
    $sleepCount = $script:sleeps
    Invoke-TestInitialize
    Assert-True ($script:sleeps -eq ($sleepCount + 1)) 'transient GET 503 retried'
    $script:failurePattern = '^GET .*?/applications/'
    $script:failureCount = 9; $script:failureText = 'ERROR: Request_ResourceNotFound (404)'
    $sleepCount = $script:sleeps
    Assert-Throws { Invoke-TestInitialize } 'Microsoft Graph GET failed'
    Assert-True ($script:sleeps -eq ($sleepCount + 4) -and $script:failureCount -eq 4) 'eventual 404 bounded to five attempts'
    $script:failurePattern = ''
    Complete-Test 'transient GET server failure and bounded replication 404 retries'

    $script:gateways = @(@{ name = 'still-in-use'; vpnClientConfiguration = @{ aadAudience = $env:AZURE_VPN_AUDIENCE_ID } })
    Assert-Throws { Invoke-TestRemove -Confirm:$false } 'still references'
    $script:gateways = @()
    $callCount = $script:calls.Count
    $script:selectionConfigExists = $false
    Assert-Throws { Invoke-TestRemove -WhatIf } 'existing selected azd environment'
    $script:selectionConfigExists = $true
    foreach ($selectionJson in @('{}', '{"defaultEnvironment":""}', '{"defaultEnvironment":"..\\other"}',
            '{"defaultEnvironment":"../other"}', '{"defaultEnvironment":"C:\\other"}', '{"defaultEnvironment":12}',
            '{"defaultEnvironment":"."}', '{"defaultEnvironment":"other\tenv"}', '{invalid')) {
        $script:selectionConfigJson = $selectionJson
        Assert-Throws { Invoke-TestRemove -WhatIf } 'Refusing to invoke azd'
    }
    $script:selectionConfigJson = ConvertTo-Json -InputObject @{ defaultEnvironment = $script:selectedEnvironment } -Compress
    $script:selectionEnvironmentExists = $false
    Assert-Throws { Invoke-TestRemove -WhatIf } 'must already exist'
    $script:selectionEnvironmentExists = $true
    Assert-True ($script:calls.Count -eq $callCount) 'invalid/missing selection never invokes any CLI or auto-creates an environment'
    $savedEnvironment = $script:persisted.AZURE_ENV_NAME
    $script:persisted.AZURE_ENV_NAME = 'another-environment'
    Assert-Throws { Invoke-TestRemove -WhatIf } 'different AZURE_ENV_NAME'
    $script:persisted.AZURE_ENV_NAME = $savedEnvironment
    Complete-Test 'standalone cleanup guards missing/invalid/traversing selection before any CLI and rejects mismatched read'
    foreach ($name in @('AZURE_ENV_NAME', 'AZURE_SUBSCRIPTION_ID', 'AZURE_TENANT_ID',
            'AZURE_VPN_AUDIENCE_ID', 'VPN_APPLICATION_OBJECT_ID', 'VPN_SERVICE_PRINCIPAL_OBJECT_ID',
            'VPN_SCOPE_ID', 'VPN_IDENTITY_OWNER_MARKER')) {
        [Environment]::SetEnvironmentVariable($name, $null, 'Process')
    }
    Push-Location -LiteralPath (Join-Path $root 'scripts')
    try {
        Invoke-TestRemove -WhatIf
        Assert-True ((Get-Location).Path -eq (Join-Path $root 'scripts')) 'azd restores the original caller working directory'
    } finally { Pop-Location }
    Assert-True ($env:VPN_IDENTITY_OWNER_MARKER -ceq $marker -and
        $env:AZURE_VPN_AUDIENCE_ID -eq $script:app.appId) 'standalone removal hydrates selected azd environment'
    Assert-True ([string]::IsNullOrEmpty($env:VPN_TEST_UNRELATED_SECRET)) 'unrelated secrets are not exported to process environment'
    Assert-True ($null -ne $script:app -and $null -ne $script:sp) 'WhatIf never deletes'
    $savedScope = $script:persisted.VPN_SCOPE_ID
    $script:persisted.Remove('VPN_SCOPE_ID')
    Assert-Throws { Invoke-TestRemove -WhatIf } 'requires explicit saved VPN_SCOPE_ID'
    Assert-True ([string]::IsNullOrEmpty($env:VPN_SCOPE_ID)) 'absent saved IDs clear stale caller state rather than mixing environments'
    $script:persisted.VPN_SCOPE_ID = $savedScope
    $script:app.description = 'someone else'
    Assert-Throws { Invoke-TestRemove -Confirm:$false } 'ownership marker mismatch'
    Assert-True ($null -ne $script:app -and $null -ne $script:sp) 'ownership failure never deletes'
    $script:app.description = $marker
    $script:failurePattern = '^DELETE .*?/applications/'
    $script:failureCount = 1; $script:failureText = 'ERROR: Authorization_RequestDenied (403)'
    Assert-Throws { Invoke-TestRemove -Confirm:$false } 'Microsoft Graph DELETE failed'
    Assert-True ($null -ne $script:app -and $null -eq $script:sp) 'partial delete preserves saved state for retry'
    $script:failurePattern = ''
    $script:azdFailureKey = 'VPN_SCOPE_ID'; $script:azdFailureCount = 1
    Assert-Throws { Invoke-TestRemove -Confirm:$false } 'Saved IDs were restored'
    Assert-True (-not [string]::IsNullOrEmpty($env:AZURE_VPN_AUDIENCE_ID) -and
        -not [string]::IsNullOrEmpty($env:VPN_SERVICE_PRINCIPAL_OBJECT_ID)) 'failed local clearing restores retry IDs'
    Invoke-TestRemove -Confirm:$false
    Assert-True ($null -eq $script:app -and $null -eq $script:sp) 'confirmed removal deletes owned objects'
    foreach ($name in @('VPN_IDENTITY_OWNER_MARKER', 'VPN_APPLICATION_OBJECT_ID', 'VPN_SERVICE_PRINCIPAL_OBJECT_ID',
            'VPN_SCOPE_ID', 'AZURE_VPN_AUDIENCE_ID')) {
        Assert-True ([string]::IsNullOrEmpty([Environment]::GetEnvironmentVariable($name))) "cleanup clears $name"
    }
    Complete-Test 'standalone selected-environment hydration without secret export; gateway/ownership/WhatIf guards and cleanup recovery'

    Reset-Fixture
    $script:failurePattern = '^POST .*?/servicePrincipals$'
    $script:failureCount = 1; $script:failureText = 'ERROR: InternalServerError (500)'
    Assert-Throws { Invoke-TestInitialize } 'partial/ambiguous failure'
    Assert-True ($script:appCreates -eq 1 -and $script:spCreates -eq 0 -and $script:sleeps -eq 0) 'ambiguous POST not replayed'
    Assert-True ([string]::IsNullOrEmpty($env:AZURE_VPN_AUDIENCE_ID)) 'failed bootstrap does not publish audience'
    $script:failurePattern = ''
    Invoke-TestInitialize
    Assert-True ($script:appCreates -eq 1 -and $script:spCreates -eq 1) 'rerun recovers partial Graph create'
    Complete-Test 'ambiguous POST fails without replay; partial bootstrap recovers on rerun'

    Reset-Fixture
    $script:failurePattern = '^PATCH .*?/applications/'
    $script:failureCount = 1; $script:failureText = 'ERROR: Authorization_RequestDenied (403)'
    Assert-Throws { Invoke-TestInitialize } 'Microsoft Graph PATCH failed'
    Assert-True ($script:sp.appRoleAssignmentRequired -and -not $script:sp.accountEnabled) 'configuration failure leaves new SP disabled'
    Assert-True ([string]::IsNullOrEmpty($env:AZURE_VPN_AUDIENCE_ID)) 'configuration failure does not expose audience'
    Assert-True (@($script:payloadFiles | Where-Object { Test-Path -LiteralPath $_ }).Count -eq 0) 'failed Graph payload files cleaned'
    $script:failurePattern = ''
    Invoke-TestInitialize
    $script:sp.appRoleAssignmentRequired = $false
    Invoke-TestInitialize
    Assert-True ($script:sp.appRoleAssignmentRequired -and $script:sp.accountEnabled) 'existing gate drift is hardened'
    Complete-Test 'failed configuration stays disabled, cleans payload and safely resumes; gate drift hardening'

    Reset-Fixture
    $script:scopePropagationFailures = 2
    Invoke-TestInitialize
    Assert-True ($script:sleeps -eq 2) 'preauthorization waits for scope propagation'
    Assert-True ($script:appCreates -eq 1 -and $script:spCreates -eq 1) 'propagation retries do not duplicate identity objects'
    Assert-True ($script:app.api.oauth2PermissionScopes.Count -eq 1 -and
        $script:app.api.preAuthorizedApplications[0].delegatedPermissionIds[0] -eq $script:app.api.oauth2PermissionScopes[0].id) 'scope-first preauthorization preserves the published scope'
    Complete-Test 'scope-first preauthorization and transient scope propagation'

    Reset-Fixture
    $script:scopePropagationFailures = 9
    Assert-Throws { Invoke-TestInitialize } 'Permission Id that cannot be found'
    Assert-True ($script:scopePropagationFailures -eq 4 -and $script:sleeps -eq 4) 'scope propagation retries stop after five attempts'
    Assert-True ($script:sp.appRoleAssignmentRequired -and -not $script:sp.accountEnabled -and
        [string]::IsNullOrEmpty($env:AZURE_VPN_AUDIENCE_ID)) 'propagation exhaustion leaves the new audience disabled and unpublished'
    Assert-True (@($script:payloadFiles | Where-Object { Test-Path -LiteralPath $_ }).Count -eq 0) 'propagation failure cleans its payload'
    $script:scopePropagationFailures = 0
    Invoke-TestInitialize
    Assert-True ($script:appCreates -eq 1 -and $script:spCreates -eq 1 -and $script:sp.accountEnabled) 'rerun resumes the existing partial scope configuration'
    $script:failurePattern = '^PATCH .*?/applications/'
    $script:failureText = 'ERROR: Bad Request({"error":{"code":"InvalidValue","message":"Unrelated invalid property"}})'
    $script:failureCount = 9
    $sleepCount = $script:sleeps
    Assert-Throws {
        Invoke-VpnGraph -Method PATCH -Path "/applications/$($script:app.id)" -RetryScopeNotFound -Body @{
            api = @{ preAuthorizedApplications = @() }
        }
    } 'Unrelated invalid property'
    Assert-True ($script:failureCount -eq 8 -and $script:sleeps -eq $sleepCount) 'unrelated InvalidValue errors are not retried'
    Complete-Test 'bounded scope propagation, partial-state recovery and no blanket 400 retries'

    Write-Host "All $script:passed offline identity test groups passed. No cloud/auth commands executed."
} finally {
    foreach ($name in $stateNames) {
        [Environment]::SetEnvironmentVariable($name, $originalEnvironment[$name], 'Process')
    }
}
