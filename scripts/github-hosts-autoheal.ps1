<#
.SYNOPSIS
    GitHub hosts auto-heal for Windows (strict single-best-IP strategy).
    Checks TCP 443 reachability of every IP currently in hosts; if ANY fails,
    resolves fresh IPs via public DNS / DoH, probes each IP repeatedly, picks
    the fastest reliable one(s), updates hosts, flushes DNS, and verifies.
    Requires Administrator privileges.

.EXAMPLE
    .\github-hosts-autoheal.ps1                # Check, repair only when needed
    .\github-hosts-autoheal.ps1 -CheckOnly      # Diagnose without modifying hosts
    .\github-hosts-autoheal.ps1 -Force          # Force re-resolve and rewrite
#>
[CmdletBinding()]
param(
    [switch]$CheckOnly,
    [switch]$Force,
    [int]$TimeoutMs = 3500,
    [int]$ProbeCount = 2,
    [int]$MaxBackups = 5,
    [int]$MaxIpsPerDomain = 1
)

$ErrorActionPreference = 'Stop'

$HostsPath = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
$LogPath   = Join-Path $PSScriptRoot 'github-hosts-autoheal.log'
$BeginTag  = '# >>> GITHUB-AUTO-HEAL BEGIN >>>'
$EndTag    = '# <<< GITHUB-AUTO-HEAL END <<<'

# Fallback official IPs, used only when public DNS resolution fails.
$FallbackIps = @{
    'github.com'                = @('20.205.243.166','20.247.166.64','57.155.223.240','140.82.112.3','140.82.113.3','20.6.7.17')
    'api.github.com'            = @('20.205.243.168','140.82.112.6','140.82.113.6')
    'codeload.github.com'       = @('20.247.166.65','20.205.243.165','57.155.223.241','140.82.112.9')
    'raw.githubusercontent.com' = @('185.199.110.133','185.199.108.133','185.199.111.133','185.199.109.133')
}
$Domains = @('github.com','api.github.com','codeload.github.com','raw.githubusercontent.com')
$PublicDns = @('223.5.5.5','119.29.29.29','114.114.114.114')

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '[{0}] [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    try { Add-Content -Path $LogPath -Value $line -Encoding UTF8 } catch { }
    if ($Level -eq 'ERROR') { Write-Warning $line } else { Write-Host $line }
}

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p  = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Returns elapsed milliseconds on success, -1 on failure/timeout.
function Test-Tcp443Ms {
    param([string]$IpAddress)
    $client = New-Object System.Net.Sockets.TcpClient
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $iar = $client.BeginConnect($IpAddress, 443, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) { return -1 }
        $client.EndConnect($iar)
        $sw.Stop()
        return [int]$sw.ElapsedMilliseconds
    } catch {
        return -1
    } finally {
        $client.Close()
    }
}

function Get-ManagedIps {
    param([string]$Domain)
    if (-not (Test-Path $HostsPath)) { return @() }
    $result = @()
    foreach ($line in (Get-Content -Path $HostsPath -Encoding UTF8)) {
        $t = $line.Trim()
        if ($t.StartsWith('#') -or [string]::IsNullOrWhiteSpace($t)) { continue }
        $parts = $t -split '\s+'
        if ($parts.Count -ge 2 -and $parts[1] -ieq $Domain) {
            $ip = $parts[0]
            if ($ip -match '^\d{1,3}(\.\d{1,3}){3}$') { $result += $ip }
        }
    }
    return $result
}

function Get-DnsIps {
    param([string]$Domain)
    $ips = New-Object System.Collections.Generic.List[string]
    foreach ($server in $PublicDns) {
        try {
            $records = Resolve-DnsName -Name $Domain -Server $server -Type A -DnsOnly -ErrorAction Stop |
                       Where-Object { $_.IPAddress }
            foreach ($r in $records) { [void]$ips.Add($r.IPAddress) }
        } catch { }
    }
    try {
        $resp = Invoke-RestMethod -Uri "https://223.5.5.5/resolve?name=$Domain&type=A" -TimeoutSec 5 -ErrorAction Stop
        if ($resp.Status -eq 0 -and $resp.Answer) {
            foreach ($a in $resp.Answer) {
                if ($a.type -eq 1 -and $a.data -match '^\d{1,3}(\.\d{1,3}){3}$') { [void]$ips.Add($a.data) }
            }
        }
    } catch { }
    if ($FallbackIps.ContainsKey($Domain)) {
        foreach ($ip in $FallbackIps[$Domain]) { [void]$ips.Add($ip) }
    }
    return @($ips | Select-Object -Unique)
}

# Strict: EVERY ip in hosts for this domain must respond within TimeoutMs.
function Test-DomainHealthy {
    param([string]$Domain)
    $ips = @(Get-ManagedIps -Domain $Domain)
    if ($ips.Count -eq 0) {
        try {
            $ips = @((Resolve-DnsName -Name $Domain -Type A -ErrorAction Stop |
                      Where-Object { $_.IPAddress } | Select-Object -ExpandProperty IPAddress))
        } catch { return $false }
    }
    foreach ($ip in $ips) {
        if ((Test-Tcp443Ms -IpAddress $ip) -lt 0) { return $false }
    }
    return $true
}

function Backup-Hosts {
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $bak = Join-Path (Split-Path $HostsPath) ("hosts.bak.autoheal-$stamp")
    Copy-Item -Path $HostsPath -Destination $bak -Force
    $old = Get-ChildItem -Path (Split-Path $HostsPath) -Filter 'hosts.bak.autoheal-*' -ErrorAction SilentlyContinue |
           Sort-Object LastWriteTime -Descending | Select-Object -Skip $MaxBackups
    foreach ($f in $old) { Remove-Item -Path $f.FullName -Force -ErrorAction SilentlyContinue }
    return $bak
}

function Build-HostsContent {
    param([hashtable]$ResolvedMap)
    $lines = New-Object System.Collections.Generic.List[string]
    $inBlock = $false
    if (Test-Path $HostsPath) {
        foreach ($line in (Get-Content -Path $HostsPath -Encoding UTF8)) {
            if ($line.Trim() -eq $BeginTag) { $inBlock = $true; continue }
            if ($line.Trim() -eq $EndTag)   { $inBlock = $false; continue }
            if (-not $inBlock) { [void]$lines.Add($line) }
        }
    }
    while ($lines.Count -gt 0 -and [string]::IsNullOrWhiteSpace($lines[$lines.Count - 1])) {
        $lines.RemoveAt($lines.Count - 1)
    }
    [void]$lines.Add('')
    [void]$lines.Add($BeginTag)
    [void]$lines.Add('# Managed by github-hosts-autoheal.ps1 - do not edit inside this block')
    [void]$lines.Add(('# Updated: {0}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')))
    foreach ($domain in $Domains) {
        if ($ResolvedMap.ContainsKey($domain)) {
            foreach ($ip in $ResolvedMap[$domain]) {
                [void]$lines.Add(('{0} {1}' -f $ip, $domain))
            }
        }
    }
    [void]$lines.Add($EndTag)
    return ($lines -join "`r`n") + "`r`n"
}

# --- Main ---
if (-not (Test-Admin)) {
    Write-Log 'Not running as Administrator; hosts cannot be updated.' 'ERROR'
    exit 2
}

$mainHealthy = Test-DomainHealthy -Domain 'github.com'
if ($mainHealthy -and -not $Force) {
    Write-Log ('github.com is reachable (check-only={0}). No changes needed.' -f $CheckOnly)
    exit 0
}

Write-Log 'github.com unreachable or -Force specified; re-resolving...'
if ($CheckOnly) {
    foreach ($d in $Domains) {
        Write-Log ('  {0}: {1}' -f $d, $(if (Test-DomainHealthy -Domain $d) { 'OK' } else { 'FAILED' }))
    }
    exit 1
}

$resolved = @{}
foreach ($d in $Domains) {
    $candidates = @(Get-DnsIps -Domain $d)
    $good = New-Object System.Collections.Generic.List[object]
    foreach ($ip in $candidates) {
        if ($good.Count -ge $MaxIpsPerDomain) { break }
        $times = New-Object System.Collections.Generic.List[int]
        $allOk = $true
        for ($n = 0; $n -lt $ProbeCount; $n++) {
            $ms = Test-Tcp443Ms -IpAddress $ip
            if ($ms -lt 0) { $allOk = $false; break }
            [void]$times.Add($ms)
        }
        if ($allOk) {
            $avg = [int](($times | Measure-Object -Average).Average)
            [void]$good.Add([pscustomobject]@{ IP = $ip; AvgMs = $avg })
        }
    }
    $ordered = @($good | Sort-Object AvgMs | Select-Object -First $MaxIpsPerDomain)
    if ($ordered.Count -gt 0) {
        $resolved[$d] = @($ordered | ForEach-Object { $_.IP })
        $detail = ($ordered | ForEach-Object { '{0} ({1}ms)' -f $_.IP, $_.AvgMs }) -join ', '
        Write-Log ('  {0}: {1} working IP(s) -> {2}' -f $d, $ordered.Count, $detail)
    } else {
        Write-Log ('  {0}: no reliable IP found; leaving it to DNS' -f $d) 'WARN'
    }
}

if (-not $resolved.ContainsKey('github.com')) {
    Write-Log 'No reliable github.com IP found. hosts left unchanged.' 'ERROR'
    exit 1
}

$backup = Backup-Hosts
$tmp = Join-Path $env:TEMP ("hosts.autoheal.{0}.tmp" -f (Get-Date -Format 'yyyyMMddHHmmss'))
try {
    $content = Build-HostsContent -ResolvedMap $resolved
    [System.IO.File]::WriteAllText($tmp, $content, (New-Object System.Text.UTF8Encoding($false)))
    Copy-Item -Path $tmp -Destination $HostsPath -Force
    & ipconfig /flushdns | Out-Null

    if (Test-DomainHealthy -Domain 'github.com') {
        Write-Log ('hosts updated successfully. Backup: {0}' -f $backup)
        exit 0
    } else {
        throw 'Verification failed after hosts update'
    }
} catch {
    Write-Log ('Update failed: {0}. Rolling back to {1}' -f $_.Exception.Message, $backup) 'ERROR'
    Copy-Item -Path $backup -Destination $HostsPath -Force -ErrorAction SilentlyContinue
    & ipconfig /flushdns | Out-Null
    exit 1
} finally {
    Remove-Item -Path $tmp -Force -ErrorAction SilentlyContinue
}
