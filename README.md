# IT Tools

A small set of read-only PowerShell scripts for IT support. They run diagnostic checks, print PASS / WARN / FAIL results, and return an exit code that automation can act on.

| Script | Purpose |
|---|---|
| `Test-DomainIntegration.ps1` | Checks whether the computer is healthy in its Active Directory domain |
| `Test-InternetConnectivity.ps1` | Checks the connection layer by layer, from the adapter up to HTTPS |

## Requirements

- Windows 10 / 11 or Windows Server 2016 and later
- Windows PowerShell 5.1 or PowerShell 7+
- Run from an elevated prompt for the best results. Some checks (for example `-Repair`) need local admin rights.
- `Test-DomainIntegration.ps1` must run on a domain-joined machine. On a workgroup machine it reports a FAIL and skips the domain checks.

## Quick start

```powershell
# Open PowerShell in the folder containing the scripts
cd C:\Path\To\IT_tools

# Domain check
.\Test-DomainIntegration.ps1

# Internet check
.\Test-InternetConnectivity.ps1
```

If execution policy blocks the scripts, allow them for the current session only:

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
```

## Test-DomainIntegration.ps1

Read-only unless `-Repair` is passed.

| Check | What it verifies |
|---|---|
| Domain membership | The machine is joined to a domain, not a workgroup |
| Machine role | Workstation, server or domain controller (informational) |
| DC locator | `nltest /dsgetdc` finds a domain controller |
| DNS SRV | `_ldap._tcp.dc._msdcs.<domain>` records resolve, so DNS points at domain DNS |
| Secure channel | The computer account trust with the domain is intact |
| DC TCP 389 / 88 / 445 | LDAP, Kerberos and SMB are reachable on the DC |
| SYSVOL / NETLOGON | Both shares are accessible on the DC |
| Time offset | Clock skew versus the DC. WARN above 60 s, FAIL above 300 s (Kerberos limit) |
| Last Group Policy event | Recent GP processing with no error text. WARN if older than 24 h or containing errors |

### Parameters

| Parameter | Description |
|---|---|
| `-Repair` | Attempts `Test-ComputerSecureChannel -Repair` if the secure channel is broken. Needs local admin. A reboot is recommended afterwards. |
| `-ExportPath <file>` | Saves the results to a CSV file |

### Examples

```powershell
.\Test-DomainIntegration.ps1
.\Test-DomainIntegration.ps1 -Repair
.\Test-DomainIntegration.ps1 -ExportPath C:\Temp\domain-check.csv
```

### Common findings

- **Secure channel FAIL, DC reachable.** The computer account password is out of sync. Run with `-Repair`, or rejoin the domain.
- **DNS SRV FAIL.** The adapter points at a public DNS server. Set the DNS servers to the domain DNS servers.
- **Time offset FAIL.** Check the time service (`w32tm /query /status`) and confirm the DC is reachable over UDP/TCP 123 or via the domain hierarchy.
- **DC port FAIL.** A firewall, VPN or network segment is blocking the DC.

## Test-InternetConnectivity.ps1

Read-only. Checks run in order, so the first FAIL usually points at the layer that is broken.

| Check | What it verifies |
|---|---|
| Network adapter | At least one adapter is up |
| Default route | An IPv4 default route exists, and the gateway is shown |
| IPv4 address | A valid address is set (not 169.254.x.x) |
| Gateway ping | The gateway replies (WARN only, since some routers block ICMP) |
| DNS servers | Configured DNS servers are listed (INFO) or missing (WARN) |
| DNS resolution | The test hostname resolves |
| Ping public IPs | Public IPs reply, which separates DNS faults from routing faults |
| HTTP internet test | `msftconnecttest.com` returns the expected text. A different answer suggests a captive portal or proxy. |
| HTTPS test | The test hostname answers over HTTPS |
| Proxy | User and WinHTTP proxy settings (WARN if a proxy is set) |

### Parameters

| Parameter | Default | Description |
|---|---|---|
| `-PublicTargets` | `1.1.1.1`, `8.8.8.8` | Public IPs to ping |
| `-DnsTestName` | `www.microsoft.com` | Hostname for DNS and HTTPS tests. Use an internal name to test internal DNS. |
| `-ExportPath <file>` | none | Saves the results to a CSV file |

### Examples

```powershell
.\Test-InternetConnectivity.ps1
.\Test-InternetConnectivity.ps1 -DnsTestName intranet.contoso.com
.\Test-InternetConnectivity.ps1 -PublicTargets 9.9.9.9 -ExportPath C:\Temp\net-check.csv
```

### Troubleshooting by symptom

| Symptom | Likely layer |
|---|---|
| No adapter up | Cable, Wi-Fi or driver |
| No default route, or 169.254.x.x address | DHCP or static IP configuration |
| Gateway fails, public IPs fail | Local network or switch |
| Gateway OK, public IPs fail | Modem, ISP or firewall |
| Public IPs OK, DNS resolution fails | DNS servers |
| HTTP test returns unexpected content | Captive portal or proxy |
| HTTPS fails, HTTP OK | TLS inspection, proxy or certificate issue |

## Exit codes

Both scripts use the same codes, so they can be called from scheduled tasks, RMM tools or other scripts:

| Code | Meaning |
|---|---|
| `0` | All checks passed |
| `1` | Warnings only |
| `2` | At least one check failed |

```powershell
.\Test-InternetConnectivity.ps1
if ($LASTEXITCODE -eq 2) { Write-Output 'Connectivity problem detected' }
```

## Notes

- Both scripts are read-only, except `Test-DomainIntegration.ps1 -Repair`, which changes the computer account trust.
- Results are written to the console. Use `-ExportPath` to keep a record.
- The connectivity checks use plain HTTP to `msftconnecttest.com` on purpose. It is the standard way to detect captive portals.
- Scripts are ASCII-only so Windows PowerShell 5.1 reads them without encoding problems.
