<#
.SYNOPSIS
    Checks whether this computer is healthy in its Active Directory domain.

.DESCRIPTION
    Read-only by default. Verifies:
      - Domain membership and machine role
      - Domain controller discovery (nltest)
      - DNS SRV records for the domain
      - Secure channel (computer account trust) to the domain
      - TCP reachability of the DC (LDAP 389, Kerberos 88, SMB 445)
      - SYSVOL and NETLOGON share access
      - Time offset versus the DC (Kerberos fails above 5 minutes)
      - Recency and errors of the last Group Policy event

    Exit codes: 0 = all PASS, 1 = warnings only, 2 = at least one FAIL.

.PARAMETER Repair
    Attempt to repair a broken secure channel. Needs local admin rights.

.PARAMETER ExportPath
    Optional CSV file to save the results to.

.EXAMPLE
    .\Test-DomainIntegration.ps1

.EXAMPLE
    .\Test-DomainIntegration.ps1 -Repair -ExportPath C:\Temp\domain-check.csv
#>
[CmdletBinding()]
param(
    [switch]$Repair,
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

Write-Host "=== Domain integration check - $env:COMPUTERNAME - $(Get-Date -Format 'yyyy-MM-dd HH:mm') ===" -ForegroundColor White

# 1. Domain membership
$cs = Get-CimInstance -ClassName Win32_ComputerSystem
$roles = @{ 0 = 'Standalone workstation'; 1 = 'Member workstation'; 2 = 'Standalone server'
            3 = 'Member server'; 4 = 'Backup domain controller'; 5 = 'Primary domain controller' }

if (-not $cs.PartOfDomain) {
    Add-Result 'Domain membership' 'FAIL' "Computer is in workgroup '$($cs.Workgroup)', not in a domain. Domain checks skipped."
    $domain = $null
} else {
    $domain = $cs.Domain
    Add-Result 'Domain membership' 'PASS' "Joined to '$domain'."
    Add-Result 'Machine role' 'INFO' $roles[[int]$cs.DomainRole]
}

if ($domain) {
    # 2. Domain controller discovery
    $dcOut = (nltest /dsgetdc:$domain 2>&1) | Out-String
    $dc = $null
    if ($LASTEXITCODE -eq 0 -and $dcOut -match 'DC:\s+\\\\(\S+)') {
        $dc = $Matches[1]
        Add-Result 'DC locator' 'PASS' "Found domain controller '$dc'."
    } else {
        Add-Result 'DC locator' 'FAIL' "nltest could not locate a DC for '$domain'. Check network and DNS."
    }

    # 3. DNS SRV records for the domain
    try {
        $srv = @(Resolve-DnsName -Name "_ldap._tcp.dc._msdcs.$domain" -Type SRV -ErrorAction Stop | Where-Object Type -eq 'SRV')
        Add-Result 'DNS SRV (_ldap._tcp.dc._msdcs)' 'PASS' "$($srv.Count) SRV record(s) found."
    } catch {
        Add-Result 'DNS SRV (_ldap._tcp.dc._msdcs)' 'FAIL' "No SRV records. DNS must point to the domain DNS servers. $($_.Exception.Message)"
    }

    # 4. Secure channel (computer account trust)
    $secure = Test-ComputerSecureChannel -ErrorAction SilentlyContinue
    if ($secure) {
        Add-Result 'Secure channel' 'PASS' 'Computer account trust with the domain is healthy.'
    } elseif ($Repair) {
        Add-Result 'Secure channel' 'WARN' 'Broken. Attempting repair...'
        if (Test-ComputerSecureChannel -Repair -ErrorAction SilentlyContinue) {
            Add-Result 'Secure channel repair' 'PASS' 'Repaired. A reboot is recommended.'
        } else {
            Add-Result 'Secure channel repair' 'FAIL' 'Repair failed. Check admin rights or rejoin the domain.'
        }
    } else {
        Add-Result 'Secure channel' 'FAIL' 'Broken. Re-run with -Repair (local admin) or rejoin the domain.'
    }

    if ($dc) {
        # 5. DC ports
        $ports = @(
            @{ Port = 389; Name = 'LDAP' }
            @{ Port = 88;  Name = 'Kerberos' }
            @{ Port = 445; Name = 'SMB' }
        )
        foreach ($p in $ports) {
            $ok = Test-NetConnection -ComputerName $dc -Port $p.Port -InformationLevel Quiet -WarningAction SilentlyContinue
            $label = "DC TCP $($p.Port) ($($p.Name))"
            if ($ok) { Add-Result $label 'PASS' "Reachable on $dc." }
            else     { Add-Result $label 'FAIL' "Cannot reach $dc on TCP $($p.Port). Check firewall or VPN." }
        }

        # 6. SYSVOL and NETLOGON shares
        foreach ($share in 'SYSVOL', 'NETLOGON') {
            if (Test-Path "\\$dc\$share") { Add-Result "Share $share" 'PASS' "Accessible on $dc." }
            else                          { Add-Result "Share $share" 'FAIL' "Cannot access \\$dc\$share." }
        }

        # 7. Time offset versus DC (Kerberos tolerates 5 minutes)
        $tOut = (w32tm /stripchart /computer:$dc /samples:1 /dataonly 2>&1) | Out-String
        if ($tOut -match '([+-]\d+(\.\d+)?)s') {
            $skew = [math]::Abs([double]$Matches[1])
            if     ($skew -gt 300) { Add-Result 'Time offset' 'FAIL' ("{0:N1}s off {1}. Kerberos needs under 300s." -f $skew, $dc) }
            elseif ($skew -gt 60)  { Add-Result 'Time offset' 'WARN' ("{0:N1}s off {1}." -f $skew, $dc) }
            else                   { Add-Result 'Time offset' 'PASS' ("{0:N2}s off {1}." -f $skew, $dc) }
        } else {
            Add-Result 'Time offset' 'WARN' "Could not measure offset against $dc."
        }
    }

    # 8. Group Policy freshness
    $gp = Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-GroupPolicy' } -MaxEvents 1 -ErrorAction SilentlyContinue
    if ($gp) {
        $ageHours = (New-TimeSpan -Start $gp.TimeCreated -End (Get-Date)).TotalHours
        $firstLine = ($gp.Message -split '\r?\n')[0]
        $detail = "{0:yyyy-MM-dd HH:mm} (ID {1}): {2}" -f $gp.TimeCreated, $gp.Id, $firstLine
        if     ($gp.Message -match 'fail|error|denied') { Add-Result 'Last Group Policy event' 'WARN' $detail }
        elseif ($ageHours -gt 24)                       { Add-Result 'Last Group Policy event' 'WARN' "Older than 24h. $detail" }
        else                                            { Add-Result 'Last Group Policy event' 'PASS' $detail }
    } else {
        Add-Result 'Last Group Policy event' 'WARN' 'No Group Policy events found in the System log.'
    }
}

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
