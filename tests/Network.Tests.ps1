$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\scripts\Network.Common.ps1')

function Assert-Fails {
    param([scriptblock] $Action, [string] $Expected)
    try { & $Action } catch {
        if ($_.Exception.Message -like "*$Expected*") { return }
        throw
    }
    throw "Expected failure containing: $Expected"
}

Assert-NetworkAddressPlan -Spokes @('10.241.0.0/24', '10.241.1.0/24')
Assert-NetworkAddressPlan -Hub '192.168.0.0/24' -SpokePool '10.0.0.0/16' -VpnClients '172.16.0.0/24'
Assert-Fails { ConvertTo-Ipv4Range '10.240.0.1/22' } 'network address'
Assert-Fails { ConvertTo-Ipv4Range '256.0.0.0/24' } 'Invalid IPv4'
Assert-Fails { ConvertTo-Ipv4Range '10.00.0.0/24' } 'canonical'
Assert-Fails { ConvertTo-Ipv4Range '::/0' } 'canonical'
Assert-Fails { Assert-NetworkAddressPlan -Hub '8.8.8.0/24' } 'RFC1918'
Assert-Fails { Assert-NetworkAddressPlan -Hub '10.240.0.0/28' } '/16 and /26'
Assert-Fails { Assert-NetworkAddressPlan -VpnClients '10.240.0.0/24' } 'must not overlap'
Assert-Fails { Assert-NetworkAddressPlan -Spokes @('10.242.0.0/24') } 'outside reserved pool'
Assert-Fails { Assert-NetworkAddressPlan -Spokes @('10.241.0.0/24', '10.241.0.128/25') } 'allocations overlap'
Assert-Fails { Assert-NetworkAddressPlan -Spokes @('10.241.0.0/24', '10.241.0.0/24') } 'allocations overlap'
$all = ConvertTo-Ipv4Range '0.0.0.0/0'
$last = ConvertTo-Ipv4Range '255.255.255.255/32'
if ($all.Last -ne 4294967295 -or -not (Test-NetworkRangeContains $all $last)) { throw 'IPv4 boundary arithmetic failed.' }
Assert-Fails { Get-NetworkResourceParts -Id '/subscriptions/not-a-guid/resourceGroups/rg/providers/Microsoft.Network/virtualNetworks/vnet' -Type virtualNetworks } 'complete'
Write-Host 'Network tests passed (canonical ranges, boundaries, containment and overlap rejection).'
