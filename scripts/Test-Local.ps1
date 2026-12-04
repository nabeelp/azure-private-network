#requires -Version 7.3
[CmdletBinding()]
param([switch] $SkipSecurityScan)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
Push-Location $root
try {
    $files = @(Get-ChildItem -LiteralPath .\scripts, .\tests -Filter '*.ps1' -File -Recurse) + @(Get-Item .\start.ps1, .\Enter-AzureContext.ps1)
    foreach ($file in $files) {
        $tokens = $null
        $errors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref] $tokens, [ref] $errors)
        if ($errors.Count) { throw "PowerShell parse errors in $($file.Name): $($errors.Message -join '; ')" }
    }
    foreach ($file in @('.\infra\main.parameters.json', '.\infra\dns-zones.json', '.\.azure\infrastructure-plan.json', '.\.azure\insights.json')) {
        $null = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
    }
    $null = New-Item -Path .\.artifacts -ItemType Directory -Force
    foreach ($file in @('infra\main.bicep', 'infra\examples\poc.bicep')) {
        & az bicep build --file $file
        if ($LASTEXITCODE -ne 0) { throw "Bicep compilation failed: $file" }
    }
    & az bicep build --file infra\modules\container-apps-dns.bicep
    if ($LASTEXITCODE -ne 0) { throw 'Container Apps DNS module compilation failed.' }
    foreach ($test in Get-ChildItem -LiteralPath .\tests -Filter '*.Tests.ps1' -File | Sort-Object Name) {
        & pwsh -NoProfile -File $test.FullName
        if ($LASTEXITCODE -ne 0) { throw "Offline tests failed: $($test.Name)" }
    }
    if ($SkipSecurityScan) {
        Write-Warning 'IaC security scan explicitly skipped.'
    } else {
        $python = Join-Path $root '.venv\Scripts\python.exe'
        if (-not (Test-Path -LiteralPath $python)) {
            throw 'Install the scanner locally: python -m venv .venv; .\.venv\Scripts\python.exe -m pip install -r requirements-dev.txt'
        }
        $scanner = Join-Path $root '.venv\Scripts\checkov'
        if (-not (Test-Path -LiteralPath $scanner)) { throw 'Checkov is missing from .venv. Install requirements-dev.txt.' }
        & $python $scanner -d infra --framework arm --quiet --compact --skip-download
        if ($LASTEXITCODE -ne 0) { throw 'IaC security scan failed. Resolve findings before provisioning.' }
    }
    Write-Host 'Local validation completed. No Azure resource or Entra changes were performed.'
} finally { Pop-Location }
