[CmdletBinding(SupportsShouldProcess)]
param(
    [string] $InputProfile,
    [string] $OutputPath,
    [string[]] $AdditionalDnsSuffixes = @()
)

. (Join-Path $PSScriptRoot 'Network.Common.ps1')
. (Join-Path $PSScriptRoot 'VpnProfile.Common.ps1')
$values = Get-NetworkEnvironment
foreach ($key in @('DNS_RESOLVER_IP', 'VPN_GATEWAY_ID')) {
    if (-not $values[$key]) { throw "Missing $key. Provision the hub or run azd env refresh first." }
}
if (-not $OutputPath) {
    $OutputPath = Join-Path $PSScriptRoot "..\.artifacts\vpn\$($values.AZURE_ENV_NAME)\azurevpnconfig.xml"
}
if (-not $PSCmdlet.ShouldProcess($OutputPath, 'Generate a DNS-configured VPN profile; no client import or system DNS change')) { return }
if ($InputProfile) {
    $profile = Read-VpnProfileXml (Get-Content -LiteralPath $InputProfile -Raw)
} else {
    $null = Assert-NetworkAccount $values
    $url = Invoke-NetworkAzJson @('network', 'vnet-gateway', 'vpn-client', 'generate', '--ids', $values.VPN_GATEWAY_ID, '--subscription', $values.AZURE_SUBSCRIPTION_ID)
    $uri = [uri] $url
    if ($uri.Scheme -ne 'https' -or -not $uri.Host.EndsWith('.blob.core.windows.net', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Azure returned an unexpected VPN package destination; download it through the Azure portal instead.'
    }
    $downloadPath = Join-Path ([System.IO.Path]::GetTempPath()) "poc-vpn-$([guid]::NewGuid().ToString('N')).zip"
    try {
        Invoke-WebRequest -Uri $uri -OutFile $downloadPath
        $archive = [System.IO.Compression.ZipFile]::OpenRead($downloadPath)
        try {
            $entries = @($archive.Entries | Where-Object { $_.Name -ieq 'azurevpnconfig_aad.xml' })
            if (-not $entries.Count) { $entries = @($archive.Entries | Where-Object { $_.Name -ieq 'azurevpnconfig.xml' }) }
            if ($entries.Count -ne 1) { throw 'Expected exactly one Azure VPN Client Entra XML profile in the generated package.' }
            if ($entries[0].Length -gt 1048576) { throw 'The generated VPN profile is unexpectedly large.' }
            $reader = [System.IO.StreamReader]::new($entries[0].Open())
            try { $profile = Read-VpnProfileXml $reader.ReadToEnd() } finally { $reader.Dispose() }
        } finally { $archive.Dispose() }
    } finally {
        if (Test-Path -LiteralPath $downloadPath) { Remove-Item -LiteralPath $downloadPath }
    }
}
$suffixes = @(
    'blob.core.windows.net', 'table.core.windows.net',
    'servicebus.windows.net', 'servicebus.azure.net',
    'vault.azure.net', 'vaultcore.azure.net', 'azurecontainerapps.io'
) + $AdditionalDnsSuffixes
Set-VpnProfileDns -Document $profile -ResolverIp $values.DNS_RESOLVER_IP -Suffixes $suffixes
$fullPath = [System.IO.Path]::GetFullPath($OutputPath)
$null = New-Item -ItemType Directory -Path ([System.IO.Path]::GetDirectoryName($fullPath)) -Force
$settings = [System.Xml.XmlWriterSettings]::new()
$settings.Encoding = [System.Text.UTF8Encoding]::new($false)
$settings.Indent = $true
$writer = [System.Xml.XmlWriter]::Create($fullPath, $settings)
try { $profile.Save($writer) } finally { $writer.Dispose() }
Write-Host "Profile saved to $fullPath. Import it in Azure VPN Client, then connect with your assigned Entra user."
Write-Host 'Refresh this profile after peering or address-space changes. This command did not import the profile or change machine DNS.'
