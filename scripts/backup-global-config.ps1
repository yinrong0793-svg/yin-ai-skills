<#
.SYNOPSIS
    Sync live local global AI configuration (~/.gemini/config and ~/.zcode/skills)
    into the private yin-ai-dotfiles repository with portable path normalization.
#>
[CmdletBinding()]
param(
    [string]$DotfilesDir = $(if (Test-Path 'D:\devs\dev\yin-ai-dotfiles') { 'D:\devs\dev\yin-ai-dotfiles' } else { Join-Path $env:USERPROFILE '.yin-ai-dotfiles' }),
    [string]$GeminiConfigDir = (Join-Path $env:USERPROFILE '.gemini\config'),
    [string]$ZcodeSkillsDir = (Join-Path $env:USERPROFILE '.zcode\skills')
)

$ErrorActionPreference = 'Stop'
$Utf8NoBom = New-Object System.Text.UTF8Encoding $false
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

if (-not (Test-Path $DotfilesDir)) {
    Write-Error "Dotfiles directory not found: $DotfilesDir"
    exit 1
}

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

function Copy-TreeClean {
    param([string]$Source, [string]$Destination)
    if (-not (Test-Path $Source)) { return }
    if (Test-Path $Destination) {
        Remove-Item -Path $Destination -Recurse -Force
    }
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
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

$DstGemini = Join-Path $DotfilesDir 'gemini-config'
New-Item -ItemType Directory -Path $DstGemini -Force | Out-Null

$UserGeminiPrefix = Join-Path $env:USERPROFILE '.gemini\config\'
$UserGeminiRoot = Join-Path $env:USERPROFILE '.gemini\config'

# 1. GEMINI.md
$geminiMd = Join-Path $GeminiConfigDir 'GEMINI.md'
if (Test-Path $geminiMd) {
    $txt = (Read-Utf8Text $geminiMd).Replace($UserGeminiPrefix, '~/.gemini/config/').Replace($UserGeminiRoot, '~/.gemini/config')
    Write-Utf8Text -Path (Join-Path $DstGemini 'GEMINI.md') -Text $txt
}

# 2. superdev-antigravity.json & feishu.json
foreach ($f in @('superdev-antigravity.json', 'feishu.json')) {
    $p = Join-Path $GeminiConfigDir $f
    if (Test-Path $p) {
        Write-Utf8Text -Path (Join-Path $DstGemini $f) -Text (Read-Utf8Text $p)
    }
}

# 3. mcp_config.template.json
$mcpPath = Join-Path $GeminiConfigDir 'mcp_config.json'
if (Test-Path $mcpPath) {
    $mcpObj = (Read-Utf8Text $mcpPath) | ConvertFrom-Json
    $servers = $mcpObj.mcpServers
    if ($servers.'windows-mcp') {
        $servers.'windows-mcp'.command = '{{UVX_BIN}}'
    }
    if ($servers.feishu) {
        $servers.feishu.command = '{{NODE_BIN}}'
        $argsList = @($servers.feishu.args)
        if ($argsList.Count -gt 0) { $argsList[0] = '{{FEISHU_MCP_ENTRY}}' }
        for ($i = 0; $i -lt $argsList.Count; $i++) {
            if ($argsList[$i] -eq '-a' -and ($i + 1) -lt $argsList.Count) { $argsList[$i + 1] = '{{FEISHU_APP_ID}}' }
            elseif ($argsList[$i] -eq '-s' -and ($i + 1) -lt $argsList.Count) { $argsList[$i + 1] = '{{FEISHU_APP_SECRET}}' }
            elseif ($argsList[$i] -eq '-d' -and ($i + 1) -lt $argsList.Count) { $argsList[$i + 1] = '{{FEISHU_DOMAIN}}' }
        }
        $servers.feishu.args = $argsList
    }
    Write-Utf8Text -Path (Join-Path $DstGemini 'mcp_config.template.json') -Text (($mcpObj | ConvertTo-Json -Depth 12) + "`n")
}

# 4. mcp-servers/feishu/package.json
$feishuPkg = Join-Path $GeminiConfigDir 'mcp-servers\feishu\package.json'
if (Test-Path $feishuPkg) {
    $dstPkg = Join-Path $DstGemini 'mcp-servers\feishu\package.json'
    New-Item -ItemType Directory -Path (Split-Path $dstPkg -Parent) -Force | Out-Null
    Copy-Item -Path $feishuPkg -Destination $dstPkg -Force
}

# 5. config.portable.json (strip machine-specific fields)
$cfgPath = Join-Path $GeminiConfigDir 'config.json'
if (Test-Path $cfgPath) {
    $raw = (Read-Utf8Text $cfgPath) | ConvertFrom-Json
    $portableUserKeys = @('autoExecutionPolicy', 'enableTerminalSandbox', 'nonWorkspaceFileAccessPolicy', 'orchestratorModel', 'permissionPreset', 'voiceName')
    $us = [ordered]@{}
    foreach ($k in $portableUserKeys) {
        if ($raw.userSettings.PSObject.Properties.Name -contains $k) {
            $us[$k] = $raw.userSettings.$k
        }
    }
    $portable = [ordered]@{
        plugins      = $raw.plugins
        userSettings = $us
    }
    Write-Utf8Text -Path (Join-Path $DstGemini 'config.portable.json') -Text (($portable | ConvertTo-Json -Depth 16) + "`n")
}

# 6. Private global skills (exclude public skills managed by yin-ai-skills)
$publicRepoRoot = Split-Path -Path $PSScriptRoot -Parent
$publicNames = @(Get-ChildItem -Path $publicRepoRoot -Directory | Where-Object {
    (Test-Path (Join-Path $_.FullName 'SKILL.md')) -or (Test-Path (Join-Path $_.FullName 'skill.md'))
} | Select-Object -ExpandProperty Name)

$liveSkillsDir = Join-Path $GeminiConfigDir 'skills'
$dstSkillsDir = Join-Path $DstGemini 'skills'
New-Item -ItemType Directory -Path $dstSkillsDir -Force | Out-Null
if (Test-Path $liveSkillsDir) {
    Get-ChildItem -Path $liveSkillsDir -Directory | Where-Object { $publicNames -notcontains $_.Name } | ForEach-Object {
        Copy-TreeClean -Source $_.FullName -Destination (Join-Path $dstSkillsDir $_.Name)
    }
}

# Normalize paths inside synced skills
$feishuCli = Join-Path $dstSkillsDir 'feishu\scripts\feishu_cli.py'
if (Test-Path $feishuCli) {
    $txt = (Read-Utf8Text $feishuCli).Replace(('DEFAULT_CONFIG_PATH = Path(r"' + $UserGeminiPrefix + 'feishu.json")'), 'DEFAULT_CONFIG_PATH = Path.home() / ".gemini" / "config" / "feishu.json"')
    Write-Utf8Text -Path $feishuCli -Text $txt
}
$feishuSkill = Join-Path $dstSkillsDir 'feishu\SKILL.md'
if (Test-Path $feishuSkill) {
    $txt = (Read-Utf8Text $feishuSkill).Replace(($UserGeminiPrefix + 'skills\feishu\scripts\feishu_cli.py'), '"$HOME/.gemini/config/skills/feishu/scripts/feishu_cli.py"').Replace($UserGeminiPrefix, '~/.gemini/config/')
    Write-Utf8Text -Path $feishuSkill -Text $txt
}
$multiCrm = Join-Path $dstSkillsDir 'auto-sell-agent\scripts\multi_crm.py'
if (Test-Path $multiCrm) {
    $txt = (Read-Utf8Text $multiCrm).Replace(('FEISHU_CLI = Path(r"' + $UserGeminiPrefix + 'skills\feishu\scripts\feishu_cli.py")'), 'FEISHU_CLI = Path.home() / ".gemini" / "config" / "skills" / "feishu" / "scripts" / "feishu_cli.py"')
    Write-Utf8Text -Path $multiCrm -Text $txt
}

# 7. zcode-skills
if (Test-Path $ZcodeSkillsDir) {
    Copy-TreeClean -Source $ZcodeSkillsDir -Destination (Join-Path $DotfilesDir 'zcode-skills')
}

# 8. Shared AI global memory & portable dev-env (delegates to sync-global-env.ps1 for full conflict-safe sync)
$liveMem = Join-Path $GeminiConfigDir 'memory'
if (Test-Path $liveMem) {
    Copy-TreeClean -Source $liveMem -Destination (Join-Path $DotfilesDir 'ai-memory\shared')
}
$vsUser = Join-Path $env:APPDATA 'Code\User'
$dstVs = Join-Path $DotfilesDir 'dev-env\vscode'
if (Test-Path $vsUser) {
    New-Item -ItemType Directory -Path $dstVs -Force | Out-Null
    foreach ($f in @('settings.json', 'keybindings.json')) {
        $sf = Join-Path $vsUser $f
        if (Test-Path $sf) { Copy-Item -Path $sf -Destination (Join-Path $dstVs $f) -Force }
    }
}

Write-Host "[backup-sync] Updated $DotfilesDir. For conflict-safe bidirectional sync, run scripts\sync-global-env.ps1 -Mode sync. Current git status:"
git -C $DotfilesDir status --short
