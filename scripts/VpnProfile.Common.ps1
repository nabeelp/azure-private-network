Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Read-VpnProfileXml {
    param([Parameter(Mandatory)][string] $Content)
    $settings = [System.Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $textReader = [System.IO.StringReader]::new($Content)
    $reader = [System.Xml.XmlReader]::Create($textReader, $settings)
    try {
        $document = [System.Xml.XmlDocument]::new()
        $document.XmlResolver = $null
        $document.Load($reader)
        if ($document.DocumentElement.LocalName -ne 'AzVpnProfile') { throw 'Expected an Azure VPN Client profile.' }
        return ,$document
    } finally {
        $reader.Dispose()
        $textReader.Dispose()
    }
}

function Set-VpnProfileDns {
    param(
        [Parameter(Mandatory)][System.Xml.XmlDocument] $Document,
        [Parameter(Mandatory)][string] $ResolverIp,
        [Parameter(Mandatory)][string[]] $Suffixes
    )
    $ip = [System.Net.IPAddress]::Parse($ResolverIp)
    if ($ip.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { throw 'ResolverIp must be IPv4.' }
    $root = $Document.DocumentElement
    $config = $root.SelectSingleNode("*[local-name()='clientconfig']")
    if (-not $config) {
        $config = $Document.CreateElement('clientconfig', $root.NamespaceURI)
        [void] $root.AppendChild($config)
    }
    foreach ($route in $config.SelectNodes("*[local-name()='includeroutes']/*[local-name()='route']")) {
        $destination = $route.SelectSingleNode("*[local-name()='destination']")
        $mask = $route.SelectSingleNode("*[local-name()='mask']")
        if ($destination -and $mask -and $destination.InnerText -eq '0.0.0.0' -and $mask.InnerText -in @('0', '0.0.0.0')) {
            throw 'The downloaded profile includes a default route. Refusing to produce a forced-tunnel profile.'
        }
    }
    $names = @($Suffixes | ForEach-Object {
        $name = $_.TrimStart('.').ToLowerInvariant()
        if ($name.Length -gt 253 -or $name -notmatch '^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$') {
            throw "Invalid DNS suffix: $_"
        }
        ".$name"
    } | Sort-Object -Unique)
    if (-not $names.Count) { throw 'At least one DNS suffix is required.' }
    $config.RemoveAttribute('nil', 'http://www.w3.org/2001/XMLSchema-instance')
    foreach ($name in @('dnsservers', 'dnssuffixes')) {
        foreach ($node in @($config.SelectNodes("*[local-name()='$name']"))) { [void] $config.RemoveChild($node) }
    }
    $servers = $Document.CreateElement('dnsservers', $root.NamespaceURI)
    $server = $Document.CreateElement('dnsserver', $root.NamespaceURI)
    $server.InnerText = $ResolverIp
    [void] $servers.AppendChild($server)
    [void] $config.AppendChild($servers)
    $suffixList = $Document.CreateElement('dnssuffixes', $root.NamespaceURI)
    foreach ($name in $names) {
        $suffix = $Document.CreateElement('dnssuffix', $root.NamespaceURI)
        $suffix.InnerText = $name
        [void] $suffixList.AppendChild($suffix)
    }
    [void] $config.AppendChild($suffixList)
}
