#requires -Version 7.3
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
if (-not $IsWindows) {
    Write-Host 'Windows batch-file regression is not applicable on this platform.'
    return
}
$root = Split-Path $PSScriptRoot -Parent
$fixture = Join-Path $root ".artifacts\native-cli-$([guid]::NewGuid().ToString('N'))"
$originalPath = $env:PATH
$originalCli = $env:AZURE_CONFIG_DIR
$originalAzd = $env:AZD_CONFIG_DIR
try {
    $null = New-Item -ItemType Directory -Path $fixture
    $pwsh = (Get-Command pwsh -CommandType Application).Source
    @'
@{ arguments = @($args) } | ConvertTo-Json -Compress
'@ | Set-Content -LiteralPath (Join-Path $fixture 'echo.ps1')
    @"
@IF EXIST "%~dp0echo.ps1" (
  @"$pwsh" -NoProfile -File "%~dp0echo.ps1" %*
) ELSE (
  exit /b 1
)
"@ | Set-Content -LiteralPath (Join-Path $fixture 'az.cmd')
    $env:PATH = "$fixture;$originalPath"
    $env:AZURE_CONFIG_DIR = Join-Path $root '.azure\cli'
    $env:AZD_CONFIG_DIR = Join-Path $root '.azure\azd'
    . (Join-Path $root 'scripts\Identity.Common.ps1')
    if ((Get-Command az).Source -ne (Join-Path $fixture 'az.cmd')) {
        throw 'The offline az.cmd fixture must shadow Azure CLI.'
    }

    foreach ($path in @(
        "/servicePrincipals(appId='00000000-0000-0000-0000-000000000001')",
        "/applications(appId='00000000-0000-0000-0000-000000000001')",
        '/applications?$select=id,appId&$top=1'
    )) {
        $result = Invoke-VpnGraph -Method GET -Path $path
        $expected = @('rest', '--method', 'GET', '--url',
            "https://graph.microsoft.com/v1.0$path", '--only-show-errors', '--output', 'json')
        if (($result.arguments | ConvertTo-Json -Compress) -cne ($expected | ConvertTo-Json -Compress)) {
            throw 'Windows batch forwarding must preserve every Graph argument exactly.'
        }
    }
    Write-Host 'PASS Graph alternate-key and query URLs survive real Windows batch-file forwarding.'
} finally {
    $env:PATH = $originalPath
    $env:AZURE_CONFIG_DIR = $originalCli
    $env:AZD_CONFIG_DIR = $originalAzd
    if (Test-Path -LiteralPath $fixture) { Remove-Item -LiteralPath $fixture -Recurse -Force }
}
