$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\scripts\VpnProfile.Common.ps1')

$content = @'
<AzVpnProfile xmlns:i="http://www.w3.org/2001/XMLSchema-instance">
  <clientconfig i:nil="true" />
  <clientauth><type>aad</type><aad><audience>unchanged</audience></aad></clientauth>
  <name>original</name>
</AzVpnProfile>
'@
$profile = Read-VpnProfileXml $content
Set-VpnProfileDns $profile '10.240.0.36' @('blob.core.windows.net', '.blob.core.windows.net', 'vault.azure.net')
Set-VpnProfileDns $profile '10.240.0.36' @('blob.core.windows.net', 'vault.azure.net')
if ($profile.SelectNodes('//dnsservers').Count -ne 1 -or $profile.SelectNodes('//dnssuffix').Count -ne 2) { throw 'Repeated profile updates are not idempotent.' }
if ($profile.AzVpnProfile.clientauth.aad.audience -ne 'unchanged') { throw 'Profile authentication was changed.' }
if ($profile.AzVpnProfile.clientconfig.HasAttribute('nil', 'http://www.w3.org/2001/XMLSchema-instance')) { throw 'Nil clientconfig was not cleared.' }

$namespaced = Read-VpnProfileXml '<AzVpnProfile xmlns="urn:profile"><clientconfig><includeroutes><route><destination>10.241.0.0</destination><mask>16</mask></route></includeroutes></clientconfig></AzVpnProfile>'
Set-VpnProfileDns $namespaced '10.240.0.36' @('azurecontainerapps.io')
if ($namespaced.SelectNodes('//*[local-name()="includeroutes"]/*').Count -ne 1) { throw 'Existing private routes were not preserved.' }
if ($namespaced.SelectSingleNode('//*[local-name()="dnsservers"]').NamespaceURI -ne 'urn:profile') { throw 'XML namespaces were lost.' }

$forced = Read-VpnProfileXml '<AzVpnProfile><clientconfig><includeroutes><route><destination>0.0.0.0</destination><mask>0</mask></route></includeroutes></clientconfig></AzVpnProfile>'
$rejected = $false
try { Set-VpnProfileDns $forced '10.240.0.36' @('blob.core.windows.net') } catch {
    if ($_.Exception.Message -notlike '*default route*') { throw }
    $rejected = $true
}
if (-not $rejected) { throw 'Forced tunneling was not rejected.' }
$rejected = $false
try { $null = Read-VpnProfileXml '<!DOCTYPE p [<!ENTITY x "expanded">]><AzVpnProfile>&x;</AzVpnProfile>' } catch {
    if ($_.Exception.Message -notlike '*DTD*') { throw }
    $rejected = $true
}
if (-not $rejected) { throw 'DTD-bearing XML was accepted.' }
Write-Host 'VPN profile tests passed (DNS, idempotence, namespaces, private routes, forced-route and DTD rejection).'
