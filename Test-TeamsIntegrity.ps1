<#
.SYNOPSIS
    Checks layer by layer whether this computer can reach the internet.

.DESCRIPTION
    Read-only. Verifies, in order:
      - Network adapter link state
      - Default route and gateway
      - Valid IPv4 address (not APIPA 169.254.x.x)
      - Gateway reachability (ICMP)
      - Configured DNS servers and name resolution
      - Public IP reachability (ICMP), which separates DNS problems from routing problems
      - HTTP internet test (Microsoft connect test, detects captive portals and proxies)
      - HTTPS reachability of a test site
      - Proxy configuration (user and WinHTTP)

    Exit codes: 0 = all PASS, 1 = warnings only, 2 = at least one FAIL.

.PARAMETER PublicTargets
    Public IPs to ping. Defaults to Cloudflare and Google DNS.

.PARAMETER DnsTestName
    Hostname used for DNS resolution and the HTTPS test.

.PARAMETER ExportPath
    Optional CSV file to save the results to.

.EXAMPLE
    .\Test-InternetConnectivity.ps1

.EXAMPLE
    .\Test-InternetConnectivity.ps1 -DnsTestName intranet.contoso.com -ExportPath C:\Temp\net-check.csv
#>
[CmdletBinding()]
param(
    [string[]]$PublicTargets = @('1.1.1.1', '8.8.8.8'),
    [string]$DnsTestName = 'www.microsoft.com',
    [string]$ExportPath
)

$results = New-Object System.Collections.Generic.List[object]

function Add-Result {
    param(
        [Parameter(Mandatory)][string]$Check,
        [Parameter(Mandatory)][ValidateSet('PASS', 'WARN', 'FAIL', 'INFO')][string]$Status,
        [string]$Detail = ''
    )
    $results.Add([pscustomobject]@{ Check = $Check; Status = $Status; Detail = $Detail })
    $color = @{ PASS = 'Green'; WARN = 'Yellow'; FAIL = 'Red'; INFO = 'Cyan' }[$Status]
    Write-Host ('[{0,-4}] {1}: {2}' -f $Status, $Check, $Detail) -ForegroundColor $color
}

function Test-Ping {
    param([Parameter(Mandatory)][string]$Address, [int]$TimeoutMs = 2000)
    $p = $null
    try {
        $p = New-Object System.Net.NetworkInformation.Ping
        $reply = $p.Send($Address, $TimeoutMs)
        [pscustomobject]@{ Ok = ($reply.Status -eq 'Success'); Rtt = $reply.RoundtripTime; Status = [string]$reply.Status }
    } catch {
        [pscustomobject]@{ Ok = $false; Rtt = $null; Status = $_.Exception.Message }
    } finally {
        if ($p) { $p.Dispose() }
    }
}

Write-Host "=== Internet connectivity check - $env:COMPUTERNAME - $(Get-Date -Format 'yyyy-MM-dd HH:mm') ===" -ForegroundColor White

# 1. Adapter link state
$adapters = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object Status -eq 'Up')
if ($adapters.Count -gt 0) {
    Add-Result 'Network adapter' 'PASS' ("Up: " + (($adapters | ForEach-Object Name) -join ', '))
} else {
    Add-Result 'Network adapter' 'FAIL' 'No network adapter is up. Check the cable or Wi-Fi connection.'
}

# 2. Default route and gateway
$route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
         Sort-Object RouteMetric | Select-Object -First 1

if (-not $route) {
    Add-Result 'Default route' 'FAIL' 'No IPv4 default route. Traffic cannot leave the local network.'
} else {
    $ifIndex = $route.ifIndex
    $alias   = (Get-NetAdapter -InterfaceIndex $ifIndex -ErrorAction SilentlyContinue).Name
    $gateway = $route.NextHop
    Add-Result 'Default route' 'PASS' "Via '$alias', gateway $gateway."

    # 3. Valid IPv4 address
    $ipObj = Get-NetIPAddress -InterfaceIndex $ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $ipObj -or $ipObj.IPAddress -like '169.254.*') {
        Add-Result 'IPv4 address' 'FAIL' "No valid address (APIPA or none). DHCP is probably failing."
    } else {
        Add-Result 'IPv4 address' 'PASS' "$($ipObj.IPAddress)/$($ipObj.PrefixLength)"
    }

    # 4. Gateway reachability
    $gw = Test-Ping -Address $gateway
    if ($gw.Ok) { Add-Result 'Gateway ping' 'PASS' "$gateway replied in $($gw.Rtt) ms." }
    else        { Add-Result 'Gateway ping' 'WARN' "$gateway did not reply ($($gw.Status)). Some routers block ICMP, so check the other results." }
}

# 5. DNS configuration
$dnsServers = @()
if ($ifIndex) {
    $dnsServers = @((Get-DnsClientServerAddress -InterfaceIndex $ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses)
}
if ($dnsServers.Count -gt 0) { Add-Result 'DNS servers' 'INFO' ($dnsServers -join ', ') }
else                         { Add-Result 'DNS servers' 'WARN' 'No IPv4 DNS servers configured.' }

# 6. DNS resolution
try {
    $a = Resolve-DnsName -Name $DnsTestName -Type A -ErrorAction Stop | Where-Object Type -eq 'A' | Select-Object -First 1
    Add-Result 'DNS resolution' 'PASS' "$DnsTestName -> $($a.IPAddress)"
} catch {
    Add-Result 'DNS resolution' 'FAIL' "Cannot resolve $DnsTestName. DNS servers: $(if ($dnsServers) { $dnsServers -join ', ' } else { 'none' })."
}

# 7. Public IP reachability (no DNS involved)
$anyPublicOk = $false
foreach ($target in $PublicTargets) {
    $r = Test-Ping -Address $target
    if ($r.Ok) {
        $anyPublicOk = $true
        Add-Result "Ping $target" 'PASS' "Replied in $($r.Rtt) ms."
    } else {
        Add-Result "Ping $target" 'FAIL' "No reply ($($r.Status))."
    }
}
if (-not $anyPublicOk) {
    Add-Result 'Internet by IP' 'FAIL' 'No public IP answered. The problem is upstream: modem, ISP, firewall, or proxy requirement.'
}

# 8. HTTP test (Microsoft connect test; a different answer means a captive portal or proxy)
try {
    $r = Invoke-WebRequest -Uri 'http://www.msftconnecttest.com/connecttest.txt' -UseBasicParsing -TimeoutSec 8
    if ($r.Content.Trim() -eq 'Microsoft Connect Test') {
        Add-Result 'HTTP internet test' 'PASS' 'Returned the expected response. No captive portal detected.'
    } else {
        Add-Result 'HTTP internet test' 'WARN' 'Unexpected response. A captive portal or proxy is probably intercepting traffic.'
    }
} catch {
    Add-Result 'HTTP internet test' 'FAIL' "Request failed: $($_.Exception.Message)"
}

# 9. HTTPS test
try {
    $h = Invoke-WebRequest -Uri "https://$DnsTestName" -Method Head -UseBasicParsing -TimeoutSec 10
    Add-Result 'HTTPS test' 'PASS' "https://$DnsTestName returned HTTP $([int]$h.StatusCode)."
} catch {
    $resp = $_.Exception.Response
    if ($resp) {
        Add-Result 'HTTPS test' 'WARN' "https://$DnsTestName reached the server but returned HTTP $([int]$resp.StatusCode)."
    } else {
        Add-Result 'HTTPS test' 'FAIL' "https://$DnsTestName unreachable: $($_.Exception.Message)"
    }
}

# 10. Proxy configuration
$inet = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
if ($inet -and $inet.ProxyEnable -eq 1) {
    Add-Result 'User proxy' 'WARN' "Enabled: $($inet.ProxyServer). Confirm this is expected."
} else {
    Add-Result 'User proxy' 'INFO' 'Not enabled.'
}

$winhttp = (netsh winhttp show proxy 2>&1) | Out-String
if ($winhttp -match 'Direct access') { Add-Result 'WinHTTP proxy' 'INFO' 'Direct access (no proxy).' }
else                                 { Add-Result 'WinHTTP proxy' 'WARN' 'A WinHTTP proxy is set. Services and system tools use it.' }

# Summary
$fail = @($results | Where-Object Status -eq 'FAIL').Count
$warn = @($results | Where-Object Status -eq 'WARN').Count
Write-Host ''
Write-Host "Summary: $fail FAIL, $warn WARN, $(@($results | Where-Object Status -eq 'PASS').Count) PASS" -ForegroundColor White

if ($ExportPath) {
    $results | Export-Csv -Path $ExportPath -NoTypeInformation -Encoding UTF8
    Write-Host "Results saved to $ExportPath"
}

if ($fail -gt 0)     { exit 2 }
elseif ($warn -gt 0) { exit 1 }
else                 { exit 0 }
