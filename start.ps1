#requires -Version 7.3
[CmdletBinding()]
param(
    [ValidateSet('Validate', 'Prepare', 'Preview', 'VpnProfile')]
    [string] $Action = 'Validate',
    [switch] $SkipSecurityScan
)

$ErrorActionPreference = 'Stop'
Push-Location $PSScriptRoot
try {
    if ($Action -ne 'Validate') {
        . .\scripts\AzureContext.Common.ps1
        Assert-ProjectAzureContext
    }
    switch ($Action) {
        Validate { & .\scripts\Test-Local.ps1 -SkipSecurityScan:$SkipSecurityScan }
        Prepare {
            & azd hooks run preprovision
            if ($LASTEXITCODE -ne 0) { throw 'Preprovision preparation failed. No ARM deployment was started.' }
        }
        Preview {
            & azd provision --preview
            if ($LASTEXITCODE -ne 0) { throw 'ARM preview failed. Prepare the identity/configuration first and resolve all errors before provisioning.' }
        }
        VpnProfile { & .\scripts\Export-VpnProfile.ps1 }
    }
} finally { Pop-Location }
