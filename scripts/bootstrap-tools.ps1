<#
.SYNOPSIS
    Idempotent, UAC-free Windows toolchain bootstrapper for AI dev environments.
    Installs missing runtimes and CLI utilities (uv, Python 3.12, Node.js LTS, MinGit,
    VS Code User Setup, gh, rg, jq, fd, superdev-agy) and updates persistent User PATH.
#>
[CmdletBinding()]
param(
    [string]$ManifestPath = '',
    [switch]$SkipVsCode,
    [switch]$SkipCliTools,
    [switch]$SkipSuperdev
)

$ErrorActionPreference = 'Stop'
$Utf8NoBom = New-Object System.Text.UTF8Encoding $false
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

function Get-EffectiveProxy {
    if ($env:HTTPS_PROXY) { return $env:HTTPS_PROXY }
    if ($env:HTTP_PROXY) { return $env:HTTP_PROXY }
    try {
        $reg = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
        if ($reg -and $reg.ProxyEnable -eq 1 -and $reg.ProxyServer) {
            $srv = [string]$reg.ProxyServer
            if ($srv -match 'https=([^;]+)') { return ('http://' + $Matches[1].Trim()) }
            if ($srv -match 'http=([^;]+)') { return ('http://' + $Matches[1].Trim()) }
            if ($srv -notmatch '=') { return ('http://' + $srv.Trim()) }
        }
    } catch {}
    return $null
}

function Get-LatestGitHubTag {
    param([string]$Repo, [string]$ProxyUrl)
    $req = [System.Net.HttpWebRequest]::Create("https://github.com/$Repo/releases/latest")
    $req.AllowAutoRedirect = $false
    $req.Method = 'HEAD'
    $req.UserAgent = 'bootstrap-tools'
    if ($ProxyUrl) { $req.Proxy = New-Object System.Net.WebProxy($ProxyUrl) }
    $resp = $req.GetResponse()
    $loc = $resp.Headers['Location']
    $resp.Close()
    return ($loc -split '/')[-1]
}

function Download-File {
    param([string]$Url, [string]$OutFile, [string]$ProxyUrl)
    $curlArgs = @('-fsSL', '-L', $Url, '-o', $OutFile)
    if ($ProxyUrl) { $curlArgs = @('-x', $ProxyUrl) + $curlArgs }
    & curl.exe @curlArgs
    if ($LASTEXITCODE -ne 0) {
        Invoke-WebRequest -Uri $Url -OutFile $OutFile -UseBasicParsing
    }
}

$ProxyUrl = Get-EffectiveProxy
if ($ProxyUrl) {
    $env:HTTP_PROXY = $ProxyUrl
    $env:HTTPS_PROXY = $ProxyUrl
    $env:NO_PROXY = 'localhost,127.0.0.1,::1'
    Write-Host "[proxy] Using $ProxyUrl"
}

$ToolsRoot = Join-Path $env:USERPROFILE 'tools'
$BinDir = Join-Path $ToolsRoot 'bin'
$LocalBin = Join-Path $env:USERPROFILE '.local\bin'
New-Item -ItemType Directory -Path $ToolsRoot, $BinDir, $LocalBin -Force | Out-Null

$PathsToPrepend = @($LocalBin, $BinDir)

# 1. uv + Python 3.12
$uvExe = Join-Path $LocalBin 'uv.exe'
if (-not (Get-Command uv -ErrorAction SilentlyContinue) -and -not (Test-Path $uvExe)) {
    Write-Host "[install] uv..."
    $uvScript = (Invoke-RestMethod -Uri 'https://astral.sh/uv/install.ps1').TrimStart([char]0xFEFF)
    Invoke-Expression $uvScript
}
if (Test-Path $uvExe) {
    $pyFound = ''
    try { $pyFound = (& $uvExe python find 3.12 2>$null | Out-String).Trim() } catch {}
    if (-not $pyFound) {
        Write-Host "[install] Python 3.12 via uv..."
        & $uvExe python install 3.12 --default
        $pyFound = (& $uvExe python find 3.12 | Out-String).Trim()
    }
    if ($pyFound) { $PathsToPrepend += (Split-Path -Path $pyFound -Parent) }
}

# 2. Node.js LTS
$nodeDst = Join-Path $ToolsRoot 'nodejs'
if (-not (Get-Command node -ErrorAction SilentlyContinue) -and -not (Test-Path (Join-Path $nodeDst 'node.exe'))) {
    Write-Host "[install] Node.js LTS..."
    $nodeIndex = Invoke-RestMethod -Uri 'https://nodejs.org/dist/index.json' -TimeoutSec 20
    $lts = $nodeIndex | Where-Object { $_.lts -ne $false } | Select-Object -First 1
    $ver = $lts.version
    $zip = Join-Path $env:TEMP "node-$ver-win-x64.zip"
    $tmp = Join-Path $env:TEMP 'node-bootstrap-extract'
    Download-File -Url "https://nodejs.org/dist/$ver/node-$ver-win-x64.zip" -OutFile $zip -ProxyUrl $ProxyUrl
    if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    tar.exe -xf $zip -C $tmp
    if (Test-Path $nodeDst) { Remove-Item $nodeDst -Recurse -Force }
    Move-Item -Path (Get-ChildItem -Path $tmp -Directory | Select-Object -First 1).FullName -Destination $nodeDst
    Remove-Item $zip, $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
$PathsToPrepend += $nodeDst

# 3. MinGit
$gitDst = Join-Path $ToolsRoot 'git'
if (-not (Get-Command git -ErrorAction SilentlyContinue) -and -not (Test-Path (Join-Path $gitDst 'cmd\git.exe'))) {
    Write-Host "[install] MinGit..."
    $tag = Get-LatestGitHubTag -Repo 'git-for-windows/git' -ProxyUrl $ProxyUrl
    $m = [regex]::Match($tag, '^v(\d+\.\d+\.\d+)\.windows\.(\d+)$')
    if (-not $m.Success) { throw "Unexpected git release tag: $tag" }
    $vMain = $m.Groups[1].Value; $vWin = $m.Groups[2].Value
    $asset = if ($vWin -eq '1') { "MinGit-$vMain-64-bit.zip" } else { "MinGit-$vMain.$vWin-64-bit.zip" }
    $zip = Join-Path $env:TEMP $asset
    Download-File -Url "https://github.com/git-for-windows/git/releases/download/$tag/$asset" -OutFile $zip -ProxyUrl $ProxyUrl
    if (Test-Path $gitDst) { Remove-Item $gitDst -Recurse -Force }
    New-Item -ItemType Directory -Path $gitDst -Force | Out-Null
    tar.exe -xf $zip -C $gitDst
    Remove-Item $zip -Force -ErrorAction SilentlyContinue
}
$PathsToPrepend += (Join-Path $gitDst 'cmd')

# 4. VS Code User Setup
$vsBin = Join-Path $env:LOCALAPPDATA 'Programs\Microsoft VS Code\bin'
if (-not $SkipVsCode) {
    if (-not (Get-Command code -ErrorAction SilentlyContinue) -and -not (Test-Path (Join-Path $vsBin 'code.cmd'))) {
        Write-Host "[install] VS Code (User Setup)..."
        $vsSetup = Join-Path $env:TEMP 'VSCodeUserSetup-x64.exe'
        Download-File -Url 'https://code.visualstudio.com/sha/download?build=stable&os=win32-x64-user' -OutFile $vsSetup -ProxyUrl $ProxyUrl
        Start-Process -Wait -FilePath $vsSetup -ArgumentList '/VERYSILENT','/NORESTART','/MERGETASKS=!runcode,addcontextmenufiles,addcontextmenufolders,associatewithfiles,addtopath'
        Remove-Item $vsSetup -Force -ErrorAction SilentlyContinue
    }
    $PathsToPrepend += $vsBin
}

# 5. Common CLI tools (gh, rg, jq, fd)
if (-not $SkipCliTools) {
    if (-not (Test-Path (Join-Path $BinDir 'gh.exe'))) {
        Write-Host "[install] gh..."
        $tag = Get-LatestGitHubTag -Repo 'cli/cli' -ProxyUrl $ProxyUrl
        $ver = $tag.TrimStart('v')
        $zip = Join-Path $env:TEMP "gh_$ver.zip"; $tmp = Join-Path $env:TEMP 'gh_bootstrap'
        Download-File -Url "https://github.com/cli/cli/releases/download/$tag/gh_${ver}_windows_amd64.zip" -OutFile $zip -ProxyUrl $ProxyUrl
        if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        tar.exe -xf $zip -C $tmp
        Copy-Item (Get-ChildItem -Path $tmp -Recurse -Filter 'gh.exe' | Select-Object -First 1).FullName (Join-Path $BinDir 'gh.exe') -Force
        Remove-Item $zip, $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
    if (-not (Test-Path (Join-Path $BinDir 'rg.exe'))) {
        Write-Host "[install] ripgrep (rg)..."
        $tag = Get-LatestGitHubTag -Repo 'BurntSushi/ripgrep' -ProxyUrl $ProxyUrl
        $zip = Join-Path $env:TEMP "rg_$tag.zip"; $tmp = Join-Path $env:TEMP 'rg_bootstrap'
        Download-File -Url "https://github.com/BurntSushi/ripgrep/releases/download/$tag/ripgrep-${tag}-x86_64-pc-windows-msvc.zip" -OutFile $zip -ProxyUrl $ProxyUrl
        if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        tar.exe -xf $zip -C $tmp
        Copy-Item (Get-ChildItem -Path $tmp -Recurse -Filter 'rg.exe' | Select-Object -First 1).FullName (Join-Path $BinDir 'rg.exe') -Force
        Remove-Item $zip, $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
    if (-not (Test-Path (Join-Path $BinDir 'jq.exe'))) {
        Write-Host "[install] jq..."
        $tag = Get-LatestGitHubTag -Repo 'jqlang/jq' -ProxyUrl $ProxyUrl
        Download-File -Url "https://github.com/jqlang/jq/releases/download/$tag/jq-windows-amd64.exe" -OutFile (Join-Path $BinDir 'jq.exe') -ProxyUrl $ProxyUrl
    }
    if (-not (Test-Path (Join-Path $BinDir 'fd.exe'))) {
        Write-Host "[install] fd..."
        $tag = Get-LatestGitHubTag -Repo 'sharkdp/fd' -ProxyUrl $ProxyUrl
        $zip = Join-Path $env:TEMP "fd_$tag.zip"; $tmp = Join-Path $env:TEMP 'fd_bootstrap'
        Download-File -Url "https://github.com/sharkdp/fd/releases/download/$tag/fd-${tag}-x86_64-pc-windows-msvc.zip" -OutFile $zip -ProxyUrl $ProxyUrl
        if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        tar.exe -xf $zip -C $tmp
        Copy-Item (Get-ChildItem -Path $tmp -Recurse -Filter 'fd.exe' | Select-Object -First 1).FullName (Join-Path $BinDir 'fd.exe') -Force
        Remove-Item $zip, $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# 6. superdev-agy CLI (optional via manifest or default)
if (-not $SkipSuperdev -and (Test-Path $uvExe) -and -not (Test-Path (Join-Path $LocalBin 'superdev-agy.exe'))) {
    $superdevRepo = 'git+https://github.com/yinrong/superdev-antigravity.git'
    if ($ManifestPath -and (Test-Path $ManifestPath)) {
        try {
            $mf = (Get-Content -Raw -Encoding UTF8 $ManifestPath) | ConvertFrom-Json
            if ($mf.superdev_repo) { $superdevRepo = [string]$mf.superdev_repo }
        } catch {}
    }
    Write-Host "[install] superdev-agy CLI..."
    & $uvExe tool install $superdevRepo
}

# 7. Persist User PATH (deduplicated, prepended before WindowsApps)
$uniqueAdd = @($PathsToPrepend | Where-Object { $_ } | Select-Object -Unique)
$curUserPath = [Environment]::GetEnvironmentVariable('Path', 'User')
$parts = if ($curUserPath) { @($curUserPath -split ';' | Where-Object { $_ -and $_.Trim() -ne '' }) } else { @() }
$filtered = @($parts | Where-Object { $uniqueAdd -notcontains $_ })
[Environment]::SetEnvironmentVariable('Path', (($uniqueAdd + $filtered) -join ';'), 'User')
$env:Path = ($uniqueAdd -join ';') + ';' + $env:Path

Write-Host "[bootstrap] Done. User PATH updated."
