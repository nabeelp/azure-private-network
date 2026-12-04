#requires -Version 7.3
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$fixture = Join-Path $root ".artifacts\context-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path (Join-Path $fixture 'scripts') -Force
Copy-Item -LiteralPath (Join-Path $root 'Enter-AzureContext.ps1') -Destination $fixture
foreach ($name in @('AzureContext.Common.ps1', 'Network.Common.ps1', 'Identity.Common.ps1')) {
    Copy-Item -LiteralPath (Join-Path $root "scripts\$name") -Destination (Join-Path $fixture 'scripts')
}
$savedCli = $env:AZURE_CONFIG_DIR
$savedAzd = $env:AZD_CONFIG_DIR
$script:contextConfigCalls = 0
$script:contextFail = $false

function az { throw 'Context activation must not call Azure CLI, log in or migrate credentials.' }
function azd {
    param([Parameter(ValueFromRemainingArguments)][string[]] $Arguments)
    if (($Arguments -join ' ') -ne 'config set auth.useAzCliAuth true') { throw 'Unexpected azd invocation.' }
    if ($env:AZURE_CONFIG_DIR -ne (Join-Path $fixture '.azure\cli') -or
        $env:AZD_CONFIG_DIR -ne (Join-Path $fixture '.azure\azd')) {
        throw 'Attempted to change non-project azd configuration.'
    }
    $script:contextConfigCalls++
    $global:LASTEXITCODE = if ($script:contextFail) { 1 } else { 0 }
}

function Assert-ContextFailure {
    param([scriptblock] $Action, [string] $Pattern)
    try { & $Action } catch {
        if ($_.Exception.Message -like $Pattern) { return }
        throw
    }
    throw "Expected error matching $Pattern."
}

try {
    $env:AZURE_CONFIG_DIR = Join-Path $fixture 'original-cli'
    $env:AZD_CONFIG_DIR = Join-Path $fixture 'original-azd'
    $activation = Join-Path $fixture 'Enter-AzureContext.ps1'
    . (Join-Path $fixture 'scripts\AzureContext.Common.ps1')
    Assert-ContextFailure { Assert-ProjectAzureContext } '*Activate this repository context first*'
    . (Join-Path $fixture 'scripts\Network.Common.ps1')
    . (Join-Path $fixture 'scripts\Identity.Common.ps1')
    Assert-ContextFailure { Invoke-NetworkAzJson @('account', 'show') } '*Activate this repository context first*'
    Assert-ContextFailure { Invoke-VpnNative -Command az -Arguments @('account', 'show') } '*Activate this repository context first*'
    Assert-ContextFailure { & $activation } '*Dot-source*'
    if ($script:contextConfigCalls) { throw 'Rejected invocation changed configuration.' }

    . $activation
    Assert-ProjectAzureContext
    Push-Location $fixture
    try {
        Assert-ProjectAzureContext
        $inherited = & pwsh -NoProfile -Command '$env:AZURE_CONFIG_DIR; $env:AZD_CONFIG_DIR'
        if ($LASTEXITCODE -ne 0 -or $inherited[0] -ne $env:AZURE_CONFIG_DIR -or $inherited[1] -ne $env:AZD_CONFIG_DIR) {
            throw 'Child processes did not inherit isolated configuration directories.'
        }
    } finally { Pop-Location }
    . $activation
    . $activation -Deactivate
    if ($env:AZURE_CONFIG_DIR -ne (Join-Path $fixture 'original-cli') -or
        $env:AZD_CONFIG_DIR -ne (Join-Path $fixture 'original-azd')) {
        throw 'Repeated activation did not preserve the original contexts.'
    }
    Assert-ContextFailure { Assert-ProjectAzureContext } '*Activate this repository context first*'
    if (-not (Test-Path -LiteralPath (Join-Path $fixture '.azure\cli'))) { throw 'Deactivation deleted cached state.' }

    $env:AZURE_CONFIG_DIR = $null
    $env:AZD_CONFIG_DIR = $null
    . $activation
    . $activation -Deactivate
    if ((Test-Path Env:AZURE_CONFIG_DIR) -or (Test-Path Env:AZD_CONFIG_DIR)) { throw 'Unset original context variables were not restored.' }

    $script:contextFail = $true
    Assert-ContextFailure { . $activation } '*Could not configure repository-local*'
    if ((Test-Path Env:AZURE_CONFIG_DIR) -or (Test-Path Env:AZD_CONFIG_DIR)) { throw 'Failed activation leaked an environment override.' }
    if (Get-Variable -Name AzurePrivateNetworkPreviousContext -Scope Global -ErrorAction SilentlyContinue) {
        throw 'Failed activation retained stale restoration state.'
    }
    Write-Host 'Azure context tests passed (explicit activation, local-only config, idempotence, restoration, guards and failure rollback).'
} finally {
    $env:AZURE_CONFIG_DIR = $savedCli
    $env:AZD_CONFIG_DIR = $savedAzd
    Remove-Variable -Name AzurePrivateNetworkPreviousContext -Scope Global -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $fixture -Recurse -Force
}
