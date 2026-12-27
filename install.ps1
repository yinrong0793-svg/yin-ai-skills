<#
.SYNOPSIS
    Cross-machine installer for yin-ai-skills and paired private global configuration (yin-ai-dotfiles).
#>
[CmdletBinding()]
param(
    [string]$DotfilesRepo = $(if ($env:YIN_AI_DOTFILES_REPO) { $env:YIN_AI_DOTFILES_REPO } else { 'https://github.com/yinrong0793-svg/yin-ai-dotfiles.git' }),
    [string]$DotfilesDir = (Join-Path $env:USERPROFILE '.yin-ai-dotfiles'),
    [string]$GeminiConfigDir = (Join-Path $env:USERPROFILE '.gemini\config'),
    [string]$ClaudeSkillsDir = (Join-Path $env:USERPROFILE '.claude\skills'),
    [string]$ZcodeSkillsDir = (Join-Path $env:USERPROFILE '.zcode\skills'),
    [switch]$SkipDotfiles,
    [switch]$SkipNpm,
    [switch]$SkipPlugins,
    [switch]$InstallTools,
    [switch]$SkipVsCode,
    [switch]$SetupAutoSync
)

$ErrorActionPreference = 'Stop'
$Utf8NoBom = New-Object System.Text.UTF8Encoding $false
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

function Read-Utf8Text {
    param([string]$Path)
    return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
}

function Write-Utf8Text {
    param([string]$Path, [string]$Text)
    $parent = Split-Path -Path $Path -Parent
    if ($parent -and -not (Test-Path $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    [System.IO.File]::WriteAllText($Path, $Text, $Utf8NoBom)
}

function ConvertTo-OrderedMap {
    param($InputObject)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        $map = [ordered]@{}
        foreach ($k in $InputObject.Keys) {
            $map[$k] = ConvertTo-OrderedMap $InputObject[$k]
        }
        return $map
    }
    if ($InputObject -is [psobject] -and $InputObject.PSObject -and ($InputObject.PSObject.Properties | Where-Object { $_.MemberType -eq 'NoteProperty' })) {
        $map = [ordered]@{}
        foreach ($prop in $InputObject.PSObject.Properties) {
            if ($prop.MemberType -eq 'NoteProperty') {
                $map[$prop.Name] = ConvertTo-OrderedMap $prop.Value
            }
        }
        return $map
    }
    if (($InputObject -is [System.Collections.IEnumerable]) -and -not ($InputObject -is [string])) {
        $arr = @()
        foreach ($item in $InputObject) {
            $arr += ,(ConvertTo-OrderedMap $item)
        }
        return $arr
    }
    return $InputObject
}

function Copy-TreeClean {
    param([string]$Source, [string]$Destination)
    if (-not (Test-Path $Source)) { return }
    if (-not (Test-Path $Destination)) {
        New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    }
    Get-ChildItem -Path $Source -Force | ForEach-Object {
        if ($_.Name -in @('__pycache__', '.git', 'node_modules')) { return }
        if ($_.Extension -in @('.pyc', '.pyo')) { return }
        $target = Join-Path $Destination $_.Name
        if ($_.PSIsContainer) {
            Copy-TreeClean -Source $_.FullName -Destination $target
        } else {
            Copy-Item -Path $_.FullName -Destination $target -Force
        }
    }
}

function Resolve-ToolBin {
    param([string[]]$Candidates, [string]$Fallback)
    foreach ($c in $Candidates) {
        if (-not $c) { continue }
        $cmd = Get-Command $c -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
        if (Test-Path $c) { return (Resolve-Path $c).Path }
    }
    return $Fallback
}

function Replace-PlaceholdersInValue {
    param($Value, [hashtable]$Tokens)
    if ($Value -is [string]) {
        $out = $Value
        foreach ($k in $Tokens.Keys) {
            $out = $out.Replace($k, [string]$Tokens[$k])
        }
        return $out
    }
    if ($Value -is [System.Collections.IDictionary]) {
        $map = [ordered]@{}
        foreach ($k in $Value.Keys) {
            $map[$k] = Replace-PlaceholdersInValue -Value $Value[$k] -Tokens $Tokens
        }
        return $map
    }
    if (($Value -is [System.Collections.IEnumerable]) -and -not ($Value -is [string])) {
        $list = @()
        foreach ($item in $Value) {
            $list += ,(Replace-PlaceholdersInValue -Value $item -Tokens $Tokens)
        }
        return $list
    }
    return $Value
}

$RepoRoot = $PSScriptRoot
if ($InstallTools) {
    $bootstrap = Join-Path $RepoRoot 'scripts\bootstrap-tools.ps1'
    if (Test-Path $bootstrap) {
        Write-Host "[tools] Running bootstrap-tools.ps1..."
        & $bootstrap -SkipVsCode:$SkipVsCode
        $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
        if ($userPath) { $env:Path = "$userPath;$env:Path" }
    }
}
$GeminiSkillsDir = Join-Path $GeminiConfigDir 'skills'
New-Item -ItemType Directory -Path $GeminiConfigDir -Force | Out-Null
New-Item -ItemType Directory -Path $GeminiSkillsDir -Force | Out-Null

# 1. Backup pre-existing top-level global config files before applying updates
$topConfigs = @('GEMINI.md', 'mcp_config.json', 'feishu.json', 'superdev-antigravity.json', 'config.json')
$existingTop = $topConfigs | Where-Object { Test-Path (Join-Path $GeminiConfigDir $_) }
if ($existingTop.Count -gt 0) {
    $backupDir = Join-Path $GeminiConfigDir ('.backup-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
    New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
    foreach ($f in $existingTop) {
        Copy-Item -Path (Join-Path $GeminiConfigDir $f) -Destination (Join-Path $backupDir $f) -Force
    }
    Write-Host "[backup] Saved existing configs to $backupDir"
}

# 2. Install public skills from yin-ai-skills (skip deprecated memory-sync unified into personal-ai-hub/mem-sys)
$deprecatedSkills = @('memory-sync')
$publicSkills = Get-ChildItem -Path $RepoRoot -Directory | Where-Object {
    ($deprecatedSkills -notcontains $_.Name) -and ((Test-Path (Join-Path $_.FullName 'SKILL.md')) -or (Test-Path (Join-Path $_.FullName 'skill.md')))
}
$installClaudeSkills = (Test-Path $ClaudeSkillsDir) -or (Test-Path (Split-Path $ClaudeSkillsDir -Parent))
if ($installClaudeSkills -and -not (Test-Path $ClaudeSkillsDir)) {
    New-Item -ItemType Directory -Path $ClaudeSkillsDir -Force | Out-Null
}
foreach ($sk in $publicSkills) {
    Copy-TreeClean -Source $sk.FullName -Destination (Join-Path $GeminiSkillsDir $sk.Name)
    if ($installClaudeSkills) {
        Copy-TreeClean -Source $sk.FullName -Destination (Join-Path $ClaudeSkillsDir $sk.Name)
    }
}
Write-Host "[skills] Installed $($publicSkills.Count) public skills from yin-ai-skills."

# 3. Restore private global configuration from yin-ai-dotfiles
if (-not $SkipDotfiles) {
    if (Test-Path (Join-Path $DotfilesDir '.git')) {
        $originUrl = ''
        try { $originUrl = (git -C $DotfilesDir remote get-url origin 2>$null | Out-String).Trim() } catch {}
        if ($originUrl) {
            Write-Host "[dotfiles] Updating existing repo at $DotfilesDir..."
            git -C $DotfilesDir pull --ff-only
            if ($LASTEXITCODE -ne 0) {
                Write-Error "Failed to update $DotfilesDir from origin. Resolve git state or pass -SkipDotfiles."
                exit 1
            }
        } else {
            Write-Host "[dotfiles] Using local git repo at $DotfilesDir (no origin remote)."
        }
    } elseif (-not (Test-Path $DotfilesDir)) {
        Write-Host "[dotfiles] Cloning private global config from $DotfilesRepo..."
        git clone $DotfilesRepo $DotfilesDir
        if ($LASTEXITCODE -ne 0) {
            Write-Error @"
Failed to clone private dotfiles repository: $DotfilesRepo
Ensure GitHub credentials/SSH access for your account are configured, or run with -SkipDotfiles to install public skills only.
"@
            exit 1
        }
    }

    $srcGemini = Join-Path $DotfilesDir 'gemini-config'
    if (-not (Test-Path $srcGemini)) {
        Write-Error "Invalid dotfiles layout: missing $srcGemini"
        exit 1
    }

    # 3a. Copy GEMINI.md, superdev-antigravity.json, feishu.json
    foreach ($f in @('GEMINI.md', 'superdev-antigravity.json', 'feishu.json')) {
        $srcFile = Join-Path $srcGemini $f
        if (Test-Path $srcFile) {
            $txt = Read-Utf8Text $srcFile
            Write-Utf8Text -Path (Join-Path $GeminiConfigDir $f) -Text $txt
        }
    }

    # 3b. Copy feishu MCP package.json and optionally install npm dependencies
    $feishuPkgSrc = Join-Path $srcGemini 'mcp-servers\feishu\package.json'
    $feishuMcpDir = Join-Path $GeminiConfigDir 'mcp-servers\feishu'
    if (Test-Path $feishuPkgSrc) {
        New-Item -ItemType Directory -Path $feishuMcpDir -Force | Out-Null
        Copy-Item -Path $feishuPkgSrc -Destination (Join-Path $feishuMcpDir 'package.json') -Force
        $cliJs = Join-Path $feishuMcpDir 'node_modules\@larksuiteoapi\lark-mcp\dist\cli.js'
        if (-not $SkipNpm -and -not (Test-Path $cliJs)) {
            $npmCmd = Get-Command npm.cmd -ErrorAction SilentlyContinue
            if (-not $npmCmd) { $npmCmd = Get-Command npm -ErrorAction SilentlyContinue }
            if ($npmCmd) {
                Write-Host "[mcp] Installing feishu MCP npm dependencies..."
                Push-Location $feishuMcpDir
                try {
                    & $npmCmd.Source install --omit=dev
                    if ($LASTEXITCODE -ne 0) {
                        Write-Warning "npm install exited with code $LASTEXITCODE; feishu MCP may require manual npm install."
                    }
                } finally {
                    Pop-Location
                }
            } else {
                Write-Warning "npm not found; skipped installing feishu MCP dependencies in $feishuMcpDir."
            }
        }
    }

    # 3c. Render mcp_config.template.json with target-machine paths & credentials
    $mcpTmplPath = Join-Path $srcGemini 'mcp_config.template.json'
    if (Test-Path $mcpTmplPath) {
        $feishuJsonPath = Join-Path $GeminiConfigDir 'feishu.json'
        $feishuCfg = if (Test-Path $feishuJsonPath) { (Read-Utf8Text $feishuJsonPath) | ConvertFrom-Json } else { $null }
        $uvxBin = Resolve-ToolBin -Candidates @('uvx.exe', (Join-Path $env:USERPROFILE 'bin\uvx.exe'), (Join-Path $env:USERPROFILE '.local\bin\uvx.exe')) -Fallback 'uvx'
        $nodeBin = Resolve-ToolBin -Candidates @('node.exe', 'C:\Program Files\nodejs\node.exe') -Fallback 'node'
        $feishuEntry = Join-Path $feishuMcpDir 'node_modules\@larksuiteoapi\lark-mcp\dist\cli.js'
        $tokens = @{
            '{{UVX_BIN}}'          = $uvxBin
            '{{NODE_BIN}}'         = $nodeBin
            '{{FEISHU_MCP_ENTRY}}' = $feishuEntry
            '{{FEISHU_APP_ID}}'    = if ($feishuCfg -and $feishuCfg.app_id) { $feishuCfg.app_id } else { '' }
            '{{FEISHU_APP_SECRET}}' = if ($feishuCfg -and $feishuCfg.app_secret) { $feishuCfg.app_secret } else { '' }
            '{{FEISHU_DOMAIN}}'    = if ($feishuCfg -and $feishuCfg.domain) { $feishuCfg.domain } else { 'https://open.feishu.cn' }
        }
        $mcpObj = ConvertTo-OrderedMap ((Read-Utf8Text $mcpTmplPath) | ConvertFrom-Json)
        $renderedMcp = Replace-PlaceholdersInValue -Value $mcpObj -Tokens $tokens
        Write-Utf8Text -Path (Join-Path $GeminiConfigDir 'mcp_config.json') -Text (($renderedMcp | ConvertTo-Json -Depth 12) + "`n")
    }

    # 3d. Smart-merge config.portable.json into target config.json
    $portableCfgPath = Join-Path $srcGemini 'config.portable.json'
    $targetCfgPath = Join-Path $GeminiConfigDir 'config.json'
    if (Test-Path $portableCfgPath) {
        $portableMap = ConvertTo-OrderedMap ((Read-Utf8Text $portableCfgPath) | ConvertFrom-Json)
        $targetMap = if (Test-Path $targetCfgPath) {
            ConvertTo-OrderedMap ((Read-Utf8Text $targetCfgPath) | ConvertFrom-Json)
        } else {
            [ordered]@{}
        }
        if (-not $targetMap.Contains('plugins') -or -not ($targetMap['plugins'] -is [System.Collections.IDictionary])) {
            $targetMap['plugins'] = [ordered]@{}
        }
        if ($portableMap.Contains('plugins') -and ($portableMap['plugins'] -is [System.Collections.IDictionary])) {
            foreach ($pk in $portableMap['plugins'].Keys) {
                $incoming = $portableMap['plugins'][$pk]
                if ($targetMap['plugins'].Contains($pk)) {
                    $cur = $targetMap['plugins'][$pk]
                    $curVer = if ($cur.Contains('installedFrom') -and $cur['installedFrom'].Contains('version')) { [string]$cur['installedFrom']['version'] } else { '' }
                    $incVer = if ($incoming.Contains('installedFrom') -and $incoming['installedFrom'].Contains('version')) { [string]$incoming['installedFrom']['version'] } else { '' }
                    if ($curVer -and $incVer) {
                        $mc = [regex]::Match($curVer, '^v?(\d+)\.(\d+)\.(\d+)')
                        $mi = [regex]::Match($incVer, '^v?(\d+)\.(\d+)\.(\d+)')
                        if ($mc.Success -and $mi.Success) {
                            $isNewer = $false
                            for ($vi = 1; $vi -le 3; $vi++) {
                                if ([int]$mc.Groups[$vi].Value -gt [int]$mi.Groups[$vi].Value) { $isNewer = $true; break }
                                if ([int]$mc.Groups[$vi].Value -lt [int]$mi.Groups[$vi].Value) { break }
                            }
                            if ($isNewer) { continue }
                        }
                    }
                    if ($cur.Contains('installProvenance') -and -not $incoming.Contains('installProvenance')) {
                        $incoming['installProvenance'] = $cur['installProvenance']
                    }
                }
                $targetMap['plugins'][$pk] = $incoming
            }
        }
        if (-not $targetMap.Contains('userSettings') -or -not ($targetMap['userSettings'] -is [System.Collections.IDictionary])) {
            $targetMap['userSettings'] = [ordered]@{}
        }
        $machineOnlyKeys = @('remoteControlHostname', 'globalPermissionGrants')
        if ($portableMap.Contains('userSettings') -and ($portableMap['userSettings'] -is [System.Collections.IDictionary])) {
            foreach ($uk in $portableMap['userSettings'].Keys) {
                if ($machineOnlyKeys -contains $uk) { continue }
                $targetMap['userSettings'][$uk] = $portableMap['userSettings'][$uk]
            }
        }
        Write-Utf8Text -Path $targetCfgPath -Text (($targetMap | ConvertTo-Json -Depth 16) + "`n")
    }

    # 3e. Copy private global skills and zcode skills
    $dotSkillsDir = Join-Path $srcGemini 'skills'
    if (Test-Path $dotSkillsDir) {
        $dotSkills = Get-ChildItem -Path $dotSkillsDir -Directory
        foreach ($dsk in $dotSkills) {
            Copy-TreeClean -Source $dsk.FullName -Destination (Join-Path $GeminiSkillsDir $dsk.Name)
        }
        Write-Host "[skills] Restored $($dotSkills.Count) private global skills."
    }

    $zcodeSrc = Join-Path $DotfilesDir 'zcode-skills'
    if (Test-Path $zcodeSrc) {
        New-Item -ItemType Directory -Path $ZcodeSkillsDir -Force | Out-Null
        Get-ChildItem -Path $zcodeSrc -Directory | ForEach-Object {
            Copy-TreeClean -Source $_.FullName -Destination (Join-Path $ZcodeSkillsDir $_.Name)
        }
    }

    # 3e-2. Restore shared AI global memory
    $memSharedSrc = Join-Path $DotfilesDir 'ai-memory\shared'
    if (Test-Path $memSharedSrc) {
        Copy-TreeClean -Source $memSharedSrc -Destination (Join-Path $GeminiConfigDir 'memory')
        if (Test-Path (Split-Path $ClaudeSkillsDir -Parent)) {
            Copy-TreeClean -Source $memSharedSrc -Destination (Join-Path (Split-Path $ClaudeSkillsDir -Parent) 'global-memory')
        }
        Write-Host "[memory] Restored shared AI global memory."
    }

    # 3e-3. Restore portable Git settings & VS Code settings/extensions
    $gitPort = Join-Path $DotfilesDir 'dev-env\gitconfig.portable'
    if ((Test-Path $gitPort) -and (Get-Command git -ErrorAction SilentlyContinue)) {
        Get-Content -Encoding UTF8 $gitPort | ForEach-Object {
            $ln = $_.Trim()
            if (-not $ln -or $ln.StartsWith('#') -or -not $ln.Contains('=')) { return }
            $i = $ln.IndexOf('=')
            git config --global $ln.Substring(0, $i).Trim() $ln.Substring($i + 1).Trim()
        }
        Write-Host "[git] Applied portable gitconfig."
    }
    if (-not $SkipVsCode) {
        $vsSrc = Join-Path $DotfilesDir 'dev-env\vscode'
        if (Test-Path $vsSrc) {
            $vsDst = Join-Path $env:APPDATA 'Code\User'
            New-Item -ItemType Directory -Path $vsDst -Force | Out-Null
            foreach ($f in @('settings.json', 'keybindings.json')) {
                $sf = Join-Path $vsSrc $f
                if (Test-Path $sf) { Copy-Item -Path $sf -Destination (Join-Path $vsDst $f) -Force }
            }
            $extFile = Join-Path $vsSrc 'extensions.txt'
            $codeCmd = Get-Command code -ErrorAction SilentlyContinue
            if ($codeCmd -and (Test-Path $extFile)) {
                $installed = @(& $codeCmd.Source --list-extensions 2>$null | ForEach-Object { $_.Trim().ToLower() })
                Get-Content -Encoding UTF8 $extFile | ForEach-Object {
                    $ext = $_.Trim()
                    if ($ext -and ($installed -notcontains $ext.ToLower())) {
                        Write-Host "[vscode] Installing extension: $ext"
                        & $codeCmd.Source --install-extension $ext --force | Out-Null
                    }
                }
            }
        }
    }

    if ($SetupAutoSync) {
        $syncScript = Join-Path $RepoRoot 'scripts\sync-global-env.ps1'
        if (Test-Path $syncScript) {
            & $syncScript -Mode setup-task -DotfilesDir $DotfilesDir -GeminiConfigDir $GeminiConfigDir
        }
    }

    # 3f. Restore git-backed plugins from manifest.json
    $manifestPath = Join-Path $srcGemini 'plugins\manifest.json'
    if (-not $SkipPlugins -and (Test-Path $manifestPath)) {
        $manifest = (Read-Utf8Text $manifestPath) | ConvertFrom-Json
        $pluginsRoot = Join-Path $GeminiConfigDir 'plugins'
        New-Item -ItemType Directory -Path $pluginsRoot -Force | Out-Null
        foreach ($gp in $manifest.git_plugins) {
            $pluginDst = Join-Path $pluginsRoot $gp.name
            if (-not (Test-Path (Join-Path $pluginDst 'plugin.json'))) {
                $tmpClone = Join-Path ([System.IO.Path]::GetTempPath()) ("yin-plugin-" + $gp.name + "-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
                try {
                    Write-Host "[plugins] Installing $($gp.name) from $($gp.repo)..."
                    git clone --depth 1 $gp.repo $tmpClone
                    if ($LASTEXITCODE -eq 0) {
                        $srcSub = if ($gp.plugin_subdir) { Join-Path $tmpClone $gp.plugin_subdir } else { $tmpClone }
                        Copy-TreeClean -Source $srcSub -Destination $pluginDst
                        foreach ($ex in $gp.extra_dirs) {
                            $exSrc = Join-Path $tmpClone $ex
                            if (Test-Path $exSrc) {
                                Copy-TreeClean -Source $exSrc -Destination (Join-Path $pluginDst $ex)
                            }
                        }
                    } else {
                        Write-Warning "Failed to clone plugin $($gp.name) from $($gp.repo)."
                    }
                } finally {
                    if (Test-Path $tmpClone) { Remove-Item -Path $tmpClone -Recurse -Force -ErrorAction SilentlyContinue }
                }
            }
        }
        if (-not (Get-Command 'superdev-agy' -ErrorAction SilentlyContinue)) {
            Write-Host "[plugins] Note: 'superdev-agy' CLI not found on PATH; install superdev-antigravity package if needed."
        }
    }
}

# 4. Post-install self-verification
$verifyErrors = @()
if (-not $SkipDotfiles) {
    foreach ($req in @('GEMINI.md', 'superdev-antigravity.json', 'feishu.json', 'mcp_config.json', 'config.json')) {
        $p = Join-Path $GeminiConfigDir $req
        if (-not (Test-Path $p) -or ((Get-Item $p).Length -eq 0)) {
            $verifyErrors += "Missing or empty required file: $p"
        } elseif ($req -like '*.json') {
            try {
                $null = (Read-Utf8Text $p) | ConvertFrom-Json
            } catch {
                $verifyErrors += "Invalid JSON in ${p}: $($_.Exception.Message)"
            }
        }
    }
    $mcpPath = Join-Path $GeminiConfigDir 'mcp_config.json'
    if (Test-Path $mcpPath) {
        $mcpText = Read-Utf8Text $mcpPath
        if ($mcpText -match '\{\{[A-Z0-9_]+\}\}') {
            $verifyErrors += "Unresolved template placeholder found in $mcpPath"
        }
    }
}

$installedSkillCount = (Get-ChildItem -Path $GeminiSkillsDir -Directory -ErrorAction SilentlyContinue).Count
if ($installedSkillCount -lt $publicSkills.Count) {
    $verifyErrors += "Expected at least $($publicSkills.Count) skills in $GeminiSkillsDir, found $installedSkillCount"
}

if ($verifyErrors.Count -gt 0) {
    foreach ($err in $verifyErrors) { Write-Error $err }
    exit 1
}

Write-Host "[verify] OK: $installedSkillCount skills installed in $GeminiSkillsDir"
if (-not $SkipDotfiles) {
    Write-Host "[verify] OK: Global configs restored (GEMINI.md, mcp_config.json, feishu.json, superdev-antigravity.json, config.json)."
}
