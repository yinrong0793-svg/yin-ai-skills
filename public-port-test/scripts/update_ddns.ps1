<#
.SYNOPSIS
    Generic DDNS auto-updater script (bypassing local system proxy) for public-port-test.
    Reads provider config from -ConfigPath (default: ~/.ddns/ddnss.json) and updates only when IP changes (or -Force).
    Currently supports provider: "ddnss.de" (token-based /upd.php endpoint).
    Never logs secret update keys.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = (Join-Path $env:USERPROFILE '.ddns\ddnss.json'),
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

if (-not (Test-Path $ConfigPath)) {
    Write-Error "DDNS config not found: $ConfigPath"
    exit 1
}

$cfg = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
$stateDir = Split-Path -Path $ConfigPath -Parent
$lastIpFile = Join-Path $stateDir 'last_ip.txt'
$logFile = Join-Path $stateDir 'update.log'

function Write-DdnsLog {
    param([string]$Message)
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $Message"
    Add-Content -Path $logFile -Value $line -Encoding UTF8
    # Keep log compact (last 500 lines)
    if (Test-Path $logFile) {
        $lines = Get-Content -Path $logFile -Encoding UTF8
        if ($lines.Count -gt 500) {
            $lines | Select-Object -Last 400 | Set-Content -Path $logFile -Encoding UTF8
        }
    }
    Write-Host $line
}

function Get-DirectPublicIpv4 {
    $endpoints = @('https://ifconfig.me/ip', 'https://myip.ipip.net', 'https://api.ipify.org')
    foreach ($u in $endpoints) {
        try {
            $req = [System.Net.HttpWebRequest]::Create($u)
            $req.Proxy = [System.Net.GlobalProxySelection]::GetEmptyWebProxy()
            $req.UserAgent = 'curl/8.0'
            $req.Timeout = 6000
            $resp = $req.GetResponse()
            $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $txt = $sr.ReadToEnd().Trim()
            $sr.Close()
            $resp.Close()
            if ($txt -match '(\d{1,3}(?:\.\d{1,3}){3})') {
                return $Matches[1]
            }
        } catch {}
    }
    return ''
}

$currentIp = Get-DirectPublicIpv4
if (-not $currentIp) {
    Write-DdnsLog "ERROR: could not determine direct public IPv4."
    exit 1
}

$lastIp = if (Test-Path $lastIpFile) { (Get-Content -Path $lastIpFile -Raw).Trim() } else { '' }
if (-not $Force -and $currentIp -eq $lastIp) {
    Write-DdnsLog "NOCHG: $($cfg.hostname) -> $currentIp"
    exit 0
}

switch ($cfg.provider) {
    'ddnss.de' {
        $endpoint = if ($cfg.update_endpoint) { $cfg.update_endpoint } else { 'https://ip4.ddnss.de/upd.php' }
        $url = "${endpoint}?key=$([uri]::EscapeDataString($cfg.update_key))&host=$([uri]::EscapeDataString($cfg.hostname))&ip=$([uri]::EscapeDataString($currentIp))"
        try {
            $req = [System.Net.HttpWebRequest]::Create($url)
            $req.Proxy = [System.Net.GlobalProxySelection]::GetEmptyWebProxy()
            $req.UserAgent = 'yin-ddns-updater/1.0'
            $req.Timeout = 10000
            $resp = $req.GetResponse()
            $status = [int]$resp.StatusCode
            $hdr = $resp.Headers['DDNSS-Response']
            $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $body = ($sr.ReadToEnd() -replace '\s+', ' ').Trim()
            $sr.Close()
            $resp.Close()
            if ($status -eq 200 -and ($hdr -match 'good|nochg' -or $body -match 'Updated|nochg|already')) {
                Set-Content -Path $lastIpFile -Value $currentIp -Encoding Ascii -NoNewline
                Write-DdnsLog "OK: $($cfg.hostname) -> $currentIp (HTTP $status, DDNSS-Response='$hdr', body='$body')"
                exit 0
            } else {
                Write-DdnsLog "ERROR: $($cfg.hostname) -> $currentIp (HTTP $status, DDNSS-Response='$hdr', body='$body')"
                exit 1
            }
        } catch {
            Write-DdnsLog "ERROR: request failed for $($cfg.hostname) -> $($_.Exception.Message)"
            exit 1
        }
    }
    default {
        Write-DdnsLog "ERROR: unsupported provider '$($cfg.provider)'"
        exit 1
    }
}
