function Assert-ProjectAzureContext {
    $root = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
    foreach ($entry in @(
        @{ Name = 'AZURE_CONFIG_DIR'; Directory = '.azure\cli' },
        @{ Name = 'AZD_CONFIG_DIR'; Directory = '.azure\azd' }
    )) {
        $actual = [Environment]::GetEnvironmentVariable($entry.Name, 'Process')
        $expected = Join-Path $root $entry.Directory
        if ([string]::IsNullOrWhiteSpace($actual) -or
            -not [string]::Equals([System.IO.Path]::GetFullPath($actual).TrimEnd('\'),
                $expected.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) {
            throw 'Activate this repository context first in the current terminal: . .\Enter-AzureContext.ps1. The default Azure CLI/azd configuration will not be used by project cloud scripts.'
        }
    }
}
