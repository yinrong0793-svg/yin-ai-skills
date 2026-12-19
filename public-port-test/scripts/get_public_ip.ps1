<#
.SYNOPSIS
    Read-only network probe for public-port-test.
    Detects LAN IPv4, gateway, direct public IP (bypassing system proxy), proxied IP, and checks hop 2 for CGNAT/double-NAT.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

function Get-HttpText {
    param([string]$Url, [string]$ProxyUrl = '')
    try {
        $req = [System.Net.HttpWebRequest]::Create($Url)
        if ($ProxyUrl) {
            $req.Proxy = New-Object System.Net.WebProxy($ProxyUrl)
        } else {
            $req.Proxy = [System.Net.GlobalProxySelection]::GetEmptyWebProxy()
        }
        $req.UserAgent = 'curl/8.0'
        $req.Timeout = 5000
        $resp = $req.GetResponse()
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $text = $sr.ReadToEnd().Trim()
        $sr.Close()
        $resp.Close()
        return $text
    } catch {
        return ''
    }
}

function Extract-Ipv4 {
    param([string]$Text)
    if ($Text -match '(\d{1,3}(?:\.\d{1,3}){3})') { return $Matches[1] }
    return ''
}

function Test-PrivateOrCgnat {
    param([string]$Ip)
    if (-not $Ip) { return $null }
    $parts = $Ip.Split('.') | ForEach-Object { [int]$_ }
    if ($parts.Count -ne 4) { return $null }
    if ($parts[0] -eq 10) { return $true }
    if ($parts[0] -eq 192 -and $parts[1] -eq 168) { return $true }
    if ($parts[0] -eq 172 -and $parts[1] -ge 16 -and $parts[1] -le 31) { return $true }
    if ($parts[0] -eq 100 -and $parts[1] -ge 64 -and $parts[1] -le 127) { return $true }
    return $false
}

$net = Get-NetIPConfiguration | Where-Object { $_.IPv4Address -and $_.IPv4DefaultGateway } | Select-Object -First 1
$lanIp = if ($net) { $net.IPv4Address.IPAddress } else { '' }
$gateway = if ($net) { $net.IPv4DefaultGateway.NextHop } else { '' }

$directIp = ''
foreach ($u in @('https://ifconfig.me/ip', 'https://myip.ipip.net', 'https://api.ipify.org')) {
    $raw = Get-HttpText -Url $u
    $ip = Extract-Ipv4 -Text $raw
    if ($ip) { $directIp = $ip; break }
}

$proxySetting = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
$proxyUrl = ''
if ($proxySetting -and $proxySetting.ProxyEnable -eq 1 -and $proxySetting.ProxyServer) {
    $ps = [string]$proxySetting.ProxyServer
    if ($ps -match 'https=([^;]+)') { $proxyUrl = "http://$($Matches[1])" }
    elseif ($ps -match 'http=([^;]+)') { $proxyUrl = "http://$($Matches[1])" }
    elseif ($ps -notmatch '=') { $proxyUrl = "http://$ps" }
}
$proxiedIp = if ($proxyUrl) { Extract-Ipv4 -Text (Get-HttpText -Url 'https://api.ipify.org' -ProxyUrl $proxyUrl) } else { '' }

$hop2 = ''
$traceOut = tracert -d -h 2 -w 1000 223.5.5.5 2>$null
foreach ($line in $traceOut) {
    if ($line -match '^\s*2\s+.*?(\d{1,3}(?:\.\d{1,3}){3})\s*$') {
        $hop2 = $Matches[1]
        break
    }
}

$report = [ordered]@{
    lan_ipv4                 = $lanIp
    gateway                  = $gateway
    direct_public_ip         = $directIp
    proxy_configured         = $proxyUrl
    proxied_public_ip        = $proxiedIp
    hop2                     = $hop2
    is_cgnat_or_private_hop2 = Test-PrivateOrCgnat -Ip $hop2
    recommended_port_range   = '30000-39999'
}

$report | ConvertTo-Json -Depth 3
