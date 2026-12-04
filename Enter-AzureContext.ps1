#requires -Version 7.3
[CmdletBinding()]
param([switch] $Deactivate)

if ($MyInvocation.InvocationName -ne '.') {
    throw 'Dot-source this script so the context applies to your terminal: . .\Enter-AzureContext.ps1 (or add -Deactivate).'
}

$contextRoot = [System.IO.Path]::GetFullPath($PSScriptRoot)
$previous = Get-Variable -Name AzurePrivateNetworkPreviousContext -Scope Global -ErrorAction SilentlyContinue
if ($previous -and $previous.Value.Root -ne $contextRoot) {
    throw 'A different checkout context is already active. Deactivate it before activating this checkout.'
}
if ($Deactivate) {
    if ($previous) {
        $env:AZURE_CONFIG_DIR = $previous.Value.Cli
        $env:AZD_CONFIG_DIR = $previous.Value.Azd
        Remove-Variable -Name AzurePrivateNetworkPreviousContext -Scope Global
        Write-Host 'Previous Azure CLI and azd configuration context restored. Cached project credentials were not deleted.'
    } else {
        Write-Host 'No context activated by this script needs restoring.'
    }
    return
}

$savedContext = if ($previous) { $previous.Value } else {
    @{
        Root = $contextRoot
        Cli = [Environment]::GetEnvironmentVariable('AZURE_CONFIG_DIR', 'Process')
        Azd = [Environment]::GetEnvironmentVariable('AZD_CONFIG_DIR', 'Process')
    }
}
$cliDirectory = Join-Path $contextRoot '.azure\cli'
$azdDirectory = Join-Path $contextRoot '.azure\azd'
try {
    $null = Get-Command az -ErrorAction Stop
    $null = Get-Command azd -ErrorAction Stop
    $null = New-Item -ItemType Directory -Path $cliDirectory, $azdDirectory -Force
    [Environment]::SetEnvironmentVariable('AZURE_CONFIG_DIR', $cliDirectory, 'Process')
    [Environment]::SetEnvironmentVariable('AZD_CONFIG_DIR', $azdDirectory, 'Process')
    & azd config set auth.useAzCliAuth true
    if ($LASTEXITCODE -ne 0) { throw 'Could not configure repository-local azd to use Azure CLI authentication.' }
    $global:AzurePrivateNetworkPreviousContext = $savedContext
} catch {
    $env:AZURE_CONFIG_DIR = $savedContext.Cli
    $env:AZD_CONFIG_DIR = $savedContext.Azd
    Remove-Variable -Name AzurePrivateNetworkPreviousContext -Scope Global -ErrorAction SilentlyContinue
    throw
}
Write-Host "Repository Azure context active: $contextRoot"
Write-Host 'Use az login and az account set in this terminal. Other terminals/default caches are unchanged.'
Write-Host 'This context stays active after changing folders. Restore it with: . .\Enter-AzureContext.ps1 -Deactivate'
