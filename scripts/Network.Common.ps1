Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AzureContext.Common.ps1')

function Invoke-NetworkAzJson {
    param([Parameter(Mandatory)][string[]] $Arguments)
    Assert-ProjectAzureContext
    $result = & az @Arguments --only-show-errors --output json 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Azure CLI failed ($($Arguments[0])): $($result -join [Environment]::NewLine)"
    }
    if ($result) { ($result -join [Environment]::NewLine) | ConvertFrom-Json -AsHashtable }
}

function Get-NetworkEnvironment {
    param([string] $EnvironmentName)
    Assert-ProjectAzureContext
    $azureDirectory = Join-Path $PSScriptRoot '..\.azure'
    $configurationPath = Join-Path $azureDirectory 'config.json'
    if (-not (Test-Path -LiteralPath $configurationPath -PathType Leaf)) {
        throw 'No azd environment is selected. Create/select one explicitly before running cloud operations.'
    }
    $configuration = Get-Content -LiteralPath $configurationPath -Raw | ConvertFrom-Json -AsHashtable
    $selected = if ($EnvironmentName) { $EnvironmentName } else { $configuration['defaultEnvironment'] }
    if (-not $selected -or $selected -cnotmatch '^[a-z][a-z0-9-]{0,18}[a-z0-9]$' -or
        -not (Test-Path -LiteralPath (Join-Path $azureDirectory "$selected\.env") -PathType Leaf)) {
        throw 'Select an existing azd environment with a valid 2-20 character name before running cloud operations.'
    }
    $result = & azd env get-values --environment $selected --output json
    if ($LASTEXITCODE -ne 0) { throw 'Select an azd environment first: azd env select <name>.' }
    $values = ($result -join [Environment]::NewLine) | ConvertFrom-Json -AsHashtable
    if ($values['AZURE_ENV_NAME'] -ne $selected) { throw 'Selected azd environment and saved environment name disagree.' }
    foreach ($key in @('AZURE_ENV_NAME', 'AZURE_SUBSCRIPTION_ID')) {
        if (-not $values[$key]) { throw "Missing $key in the selected azd environment." }
    }
    return $values
}

function Assert-NetworkAccount {
    param([Parameter(Mandatory)][hashtable] $Values)
    $account = Invoke-NetworkAzJson @('account', 'show')
    if ($account.id -ne $Values.AZURE_SUBSCRIPTION_ID) {
        throw 'Azure CLI subscription differs from azd. Explicitly run az account set --subscription <azd-subscription>.'
    }
    if ($Values['AZURE_TENANT_ID'] -and $account.tenantId -ne $Values['AZURE_TENANT_ID']) {
        throw 'Azure CLI tenant differs from AZURE_TENANT_ID. Sign in to the intended directory explicitly.'
    }
    return $account
}

function ConvertTo-Ipv4Range {
    param([Parameter(Mandatory)][string] $Cidr)
    if ($Cidr -notmatch '^(0|[1-9]\d{0,2})\.(0|[1-9]\d{0,2})\.(0|[1-9]\d{0,2})\.(0|[1-9]\d{0,2})/([0-9]|[12][0-9]|3[0-2])$') {
        throw "Invalid canonical IPv4 CIDR: $Cidr"
    }
    $parts = $Cidr.Split('/')
    $octets = @($parts[0].Split('.') | ForEach-Object { [int] $_ })
    if (@($octets | Where-Object { $_ -gt 255 }).Count) { throw "Invalid IPv4 address: $Cidr" }
    $length = [int] $parts[1]
    [uint64] $value = ([uint64] $octets[0] * 16777216) + ($octets[1] * 65536) + ($octets[2] * 256) + $octets[3]
    [uint64] $size = [Math]::Pow(2, 32 - $length)
    [uint64] $first = [Math]::Floor($value / $size) * $size
    if ($value -ne $first) { throw "CIDR must use its network address, not a host address: $Cidr" }
    return [pscustomobject] @{ Cidr = $Cidr; First = $first; Last = $first + $size - 1; Length = $length }
}

function Test-NetworkRangeOverlap {
    param([Parameter(Mandatory)] $Left, [Parameter(Mandatory)] $Right)
    return $Left.First -le $Right.Last -and $Right.First -le $Left.Last
}

function Test-NetworkRangeContains {
    param([Parameter(Mandatory)] $Parent, [Parameter(Mandatory)] $Child)
    return $Parent.First -le $Child.First -and $Parent.Last -ge $Child.Last
}

function Assert-PrivateNetworkRange {
    param([Parameter(Mandatory)] $Range)
    foreach ($privateCidr in @('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16')) {
        if (Test-NetworkRangeContains (ConvertTo-Ipv4Range $privateCidr) $Range) { return }
    }
    throw "Use an RFC1918 private IPv4 range: $($Range.Cidr)"
}

function Assert-NetworkAddressPlan {
    param(
        [string] $Hub = '10.240.0.0/22',
        [string] $SpokePool = '10.241.0.0/16',
        [string] $VpnClients = '172.30.250.0/24',
        [string[]] $Spokes = @()
    )
    $hubRange = ConvertTo-Ipv4Range $Hub
    $poolRange = ConvertTo-Ipv4Range $SpokePool
    $vpnRange = ConvertTo-Ipv4Range $VpnClients
    foreach ($range in @($hubRange, $poolRange, $vpnRange)) { Assert-PrivateNetworkRange $range }
    if ($hubRange.Length -lt 16 -or $hubRange.Length -gt 26) { throw 'The hub prefix must be between /16 and /26.' }
    if ($vpnRange.Length -gt 29) { throw 'The VPN pool must be /29 or larger.' }
    if ($poolRange.Length -gt 24) { throw 'The reserved spoke pool must be /24 or larger.' }
    if ((Test-NetworkRangeOverlap $hubRange $poolRange) -or
        (Test-NetworkRangeOverlap $hubRange $vpnRange) -or
        (Test-NetworkRangeOverlap $poolRange $vpnRange)) {
        throw 'Hub, reserved spoke pool and VPN client pool must not overlap.'
    }
    $allocated = [System.Collections.Generic.List[object]]::new()
    foreach ($cidr in $Spokes) {
        $range = ConvertTo-Ipv4Range $cidr
        if (-not (Test-NetworkRangeContains $poolRange $range)) { throw "Spoke $cidr is outside reserved pool $SpokePool." }
        foreach ($other in $allocated) {
            if (Test-NetworkRangeOverlap $range $other) { throw "Spoke allocations overlap: $cidr and $($other.Cidr)." }
        }
        $allocated.Add($range)
    }
}

function Get-NetworkResourceParts {
    param(
        [Parameter(Mandatory)][string] $Id,
        [Parameter(Mandatory)][ValidateSet('virtualNetworks', 'privateDnsZones')][string] $Type
    )
    $pattern = '^/subscriptions/(?<subscription>[0-9a-f-]{36})/resourceGroups/(?<group>[^/]+)/providers/Microsoft\.Network/' + $Type + '/(?<name>[^/]+)$'
    if ($Id -notmatch $pattern) { throw "Expected a complete $Type resource ID, not a name or child resource ID." }
    $subscription = [guid]::Parse($Matches.subscription).ToString()
    return @{ Subscription = $subscription; Group = $Matches.group; Name = $Matches.name }
}
