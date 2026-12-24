<#
.SYNOPSIS
    Continuous conflict-safe bidirectional sync for yin-ai-dotfiles, dev toolchain metadata,
    VS Code/Git portable settings, and cross-host AI global memory.
#>
[CmdletBinding()]
param(
    [ValidateSet('sync', 'pull', 'push', 'status', 'setup-task')]
    [string]$Mode = 'sync',
    [string]$DotfilesDir = (Join-Path $env:USERPROFILE '.yin-ai-dotfiles'),
    [string]$GeminiConfigDir = (Join-Path $env:USERPROFILE '.gemini\config'),
    [string]$ClaudeDir = (Join-Path $env:USERPROFILE '.claude'),
    [string]$ZcodeSkillsDir = (Join-Path $env:USERPROFILE '.zcode\skills'),
    [switch]$SyncExtensions,
    [switch]$NoPush,
    [int]$IntervalMinutes = 30
)

$ErrorActionPreference = 'Stop'
$Utf8NoBom = New-Object System.Text.UTF8Encoding $false
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$ScriptDir = $PSScriptRoot
$PublicRepoRoot = Split-Path -Path $ScriptDir -Parent
$LogFile = Join-Path $env:USERPROFILE '.yin-ai-dotfiles-sync.log'
$HostTag = ($env:COMPUTERNAME -replace '[^A-Za-z0-9_-]', '-')
if (-not $HostTag) { $HostTag = 'unknown-host' }
$StampUtc = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmssZ')

function Write-LogLine {
    param([string]$Message)
    $line = "[$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))][$Mode][$HostTag] $Message"
    Write-Host $line
    try {
        $existing = if (Test-Path $LogFile) { @(Get-Content -Encoding UTF8 $LogFile -Tail 499) } else { @() }
        $existing += $line
        [System.IO.File]::WriteAllText($LogFile, ($existing -join "`r`n") + "`r`n", $Utf8NoBom)
    } catch {}
}

function Read-Utf8Text { param([string]$Path); return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) }
function Write-Utf8Text {
    param([string]$Path, [string]$Text)
    $p = Split-Path -Path $Path -Parent
    if ($p -and -not (Test-Path $p)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text, $Utf8NoBom)
}

function ConvertTo-OrderedMap {
    param($InputObject)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        $m = [ordered]@{}
        foreach ($k in $InputObject.Keys) { $m[$k] = ConvertTo-OrderedMap $InputObject[$k] }
        return $m
    }
    if ($InputObject -is [psobject] -and $InputObject.PSObject -and ($InputObject.PSObject.Properties | Where-Object { $_.MemberType -eq 'NoteProperty' })) {
        $m = [ordered]@{}
        foreach ($prop in $InputObject.PSObject.Properties) {
            if ($prop.MemberType -eq 'NoteProperty') { $m[$prop.Name] = ConvertTo-OrderedMap $prop.Value }
        }
        return $m
    }
    if (($InputObject -is [System.Collections.IEnumerable]) -and -not ($InputObject -is [string])) {
        $arr = @()
        foreach ($i in $InputObject) { $arr += ,(ConvertTo-OrderedMap $i) }
        return $arr
    }
    return $InputObject
}

function Compare-SemVer {
    param([string]$A, [string]$B)
    $ma = [regex]::Match([string]$A, '^v?(\d+)\.(\d+)\.(\d+)')
    $mb = [regex]::Match([string]$B, '^v?(\d+)\.(\d+)\.(\d+)')
    if (-not $ma.Success -or -not $mb.Success) { return 0 }
    for ($i = 1; $i -le 3; $i++) {
        $na = [int]$ma.Groups[$i].Value; $nb = [int]$mb.Groups[$i].Value
        if ($na -ne $nb) { return ($na - $nb) }
    }
    return 0
}

function Copy-TreeClean {
    param([string]$Source, [string]$Destination, [switch]$PruneDestination)
    if (-not (Test-Path $Source)) { return }
    if ($PruneDestination -and (Test-Path $Destination)) {
        Remove-Item -Path $Destination -Recurse -Force
    }
    if (-not (Test-Path $Destination)) { New-Item -ItemType Directory -Path $Destination -Force | Out-Null }
    Get-ChildItem -Path $Source -Force | ForEach-Object {
        if ($_.Name -in @('__pycache__', '.git', 'node_modules')) { return }
        if ($_.Extension -in @('.pyc', '.pyo')) { return }
        $t = Join-Path $Destination $_.Name
        if ($_.PSIsContainer) { Copy-TreeClean -Source $_.FullName -Destination $t }
        else { Copy-Item -Path $_.FullName -Destination $t -Force }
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

function Ensure-RuntimePathAndSsh {
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    if ($userPath) { $env:Path = "$userPath;$env:Path" }
    $winSsh = 'C:\Windows\System32\OpenSSH\ssh.exe'
    if ((Test-Path $winSsh) -and -not $env:GIT_SSH_COMMAND) {
        $env:GIT_SSH_COMMAND = 'C:/Windows/System32/OpenSSH/ssh.exe -o BatchMode=yes -o ConnectTimeout=15'
    }
}

function Resolve-PythonExe {
    $candidates = @(
        (Join-Path $env:USERPROFILE '.local\bin\python.exe'),
        'python.exe',
        'python3.exe'
    )
    foreach ($c in $candidates) {
        $cmd = Get-Command $c -ErrorAction SilentlyContinue
        $p = if ($cmd) { $cmd.Source } elseif (Test-Path $c) { $c } else { $null }
        if ($p -and $p -notlike '*WindowsApps*') { return $p }
    }
    return 'python'
}

function Setup-AutoSyncTask {
    $taskName = 'yin-dotfiles-auto-sync'
    $scriptPath = Join-Path $ScriptDir 'sync-global-env.ps1'
    $argStr = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$scriptPath`" -Mode sync"

    # Always create yin-sync.cmd shim in ~/.local/bin first
    $shimDir = Join-Path $env:USERPROFILE '.local\bin'
    New-Item -ItemType Directory -Path $shimDir -Force | Out-Null
    $shimPath = Join-Path $shimDir 'yin-sync.cmd'
    $shimBody = "@echo off`r`npowershell -NoProfile -ExecutionPolicy Bypass -File `"$scriptPath`" %*`r`n"
    Write-Utf8Text -Path $shimPath -Text $shimBody

    # Try full task (AtLogOn + repeating); fall back without AtLogOn (no UAC) + Startup folder launcher
    $registered = $false
    try {
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $argStr
        $tLogon = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
        $tRepeat = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -MultipleInstances IgnoreNew
        Register-ScheduledTask -TaskName $taskName -Action $action -Trigger @($tLogon, $tRepeat) -Settings $settings -Description 'Continuous conflict-safe sync for yin-ai-dotfiles and AI global memory' -Force -ErrorAction Stop | Out-Null
        $registered = $true
        Write-LogLine "Registered scheduled task '$taskName' (AtLogOn + every ${IntervalMinutes}m) and shim '$shimPath'."
    } catch {
        Write-LogLine "AtLogOn trigger denied (non-elevated); using non-admin repeating task + Startup launcher."
    }

    if (-not $registered) {
        try {
            $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $argStr
            $tRepeat = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
            $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -MultipleInstances IgnoreNew
            Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $tRepeat -Settings $settings -Description 'Continuous conflict-safe sync for yin-ai-dotfiles and AI global memory' -Force -ErrorAction Stop | Out-Null
            $registered = $true
            Write-LogLine "Registered non-admin scheduled task '$taskName' (every ${IntervalMinutes}m) and shim '$shimPath'."
        } catch {
            & schtasks.exe /Create /F /SC MINUTE /MO $IntervalMinutes /TN $taskName /TR "powershell.exe $argStr" | Out-Null
            if ($LASTEXITCODE -eq 0) {
                $registered = $true
                Write-LogLine "Registered schtasks '$taskName' (every ${IntervalMinutes}m) and shim '$shimPath'."
            }
        }
        $startupDir = [Environment]::GetFolderPath('Startup')
        if ($startupDir -and (Test-Path $startupDir)) {
            $startupLauncher = Join-Path $startupDir 'yin-dotfiles-sync.vbs'
            $vbs = "CreateObject(`"WScript.Shell`").Run `"powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"`"$scriptPath`"`" -Mode sync`", 0, False`r`n"
            Write-Utf8Text -Path $startupLauncher -Text $vbs
            Write-LogLine "Created silent logon launcher '$startupLauncher'."
        }
    }
    if (-not $registered) { throw "Failed to register scheduled task '$taskName'." }
}

function Backup-LiveConfigs {
    $topConfigs = @('GEMINI.md', 'mcp_config.json', 'feishu.json', 'superdev-antigravity.json', 'config.json')
    $existing = @($topConfigs | Where-Object { Test-Path (Join-Path $GeminiConfigDir $_) })
    if ($existing.Count -gt 0) {
        $bakDir = Join-Path $GeminiConfigDir ('.backup-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
        New-Item -ItemType Directory -Path $bakDir -Force | Out-Null
        foreach ($f in $existing) {
            Copy-Item -Path (Join-Path $GeminiConfigDir $f) -Destination (Join-Path $bakDir $f) -Force
        }
        $oldBaks = @(Get-ChildItem -Path $GeminiConfigDir -Directory -Filter '.backup-*' | Sort-Object Name -Descending | Select-Object -Skip 10)
        foreach ($ob in $oldBaks) { Remove-Item -Path $ob.FullName -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

$PortableGitKeys = @(
    'init.defaultBranch',
    'core.quotepath',
    'core.longpaths',
    'core.autocrlf',
    'core.editor',
    'pull.rebase',
    'rebase.autoStash',
    'merge.conflictstyle',
    'rerere.enabled',
    'push.autoSetupRemote',
    'fetch.prune'
)

function Export-LiveToDotfiles {
    $dstGemini = Join-Path $DotfilesDir 'gemini-config'
    $dstMemShared = Join-Path $DotfilesDir 'ai-memory\shared'
    $dstMemHost = Join-Path $DotfilesDir "ai-memory\hosts\$HostTag"
    $dstDevEnv = Join-Path $DotfilesDir 'dev-env'
    $dstVsCode = Join-Path $dstDevEnv 'vscode'
    New-Item -ItemType Directory -Path $dstGemini, $dstMemShared, $dstMemHost, $dstDevEnv, $dstVsCode -Force | Out-Null

    $userGeminiPrefix = Join-Path $env:USERPROFILE '.gemini\config\'
    $userGeminiRoot = Join-Path $env:USERPROFILE '.gemini\config'

    # 1. GEMINI.md
    $geminiMd = Join-Path $GeminiConfigDir 'GEMINI.md'
    if (Test-Path $geminiMd) {
        $txt = (Read-Utf8Text $geminiMd).Replace($userGeminiPrefix, '~/.gemini/config/').Replace($userGeminiRoot, '~/.gemini/config')
        Write-Utf8Text -Path (Join-Path $dstGemini 'GEMINI.md') -Text $txt
    }

    # 2. superdev-antigravity.json & feishu.json
    foreach ($f in @('superdev-antigravity.json', 'feishu.json')) {
        $p = Join-Path $GeminiConfigDir $f
        if (Test-Path $p) { Write-Utf8Text -Path (Join-Path $dstGemini $f) -Text (Read-Utf8Text $p) }
    }

    # 3. mcp_config.template.json
    $mcpPath = Join-Path $GeminiConfigDir 'mcp_config.json'
    if (Test-Path $mcpPath) {
        $mcpObj = (Read-Utf8Text $mcpPath) | ConvertFrom-Json
        if ($mcpObj.mcpServers.'windows-mcp') { $mcpObj.mcpServers.'windows-mcp'.command = '{{UVX_BIN}}' }
        if ($mcpObj.mcpServers.feishu) {
            $mcpObj.mcpServers.feishu.command = '{{NODE_BIN}}'
            $al = @($mcpObj.mcpServers.feishu.args)
            if ($al.Count -gt 0) { $al[0] = '{{FEISHU_MCP_ENTRY}}' }
            for ($i = 0; $i -lt $al.Count; $i++) {
                if ($al[$i] -eq '-a' -and ($i + 1) -lt $al.Count) { $al[$i + 1] = '{{FEISHU_APP_ID}}' }
                elseif ($al[$i] -eq '-s' -and ($i + 1) -lt $al.Count) { $al[$i + 1] = '{{FEISHU_APP_SECRET}}' }
                elseif ($al[$i] -eq '-d' -and ($i + 1) -lt $al.Count) { $al[$i + 1] = '{{FEISHU_DOMAIN}}' }
            }
            $mcpObj.mcpServers.feishu.args = $al
        }
        Write-Utf8Text -Path (Join-Path $dstGemini 'mcp_config.template.json') -Text (($mcpObj | ConvertTo-Json -Depth 12) + "`n")
    }

    # 4. mcp-servers/feishu/package.json
    $feishuPkg = Join-Path $GeminiConfigDir 'mcp-servers\feishu\package.json'
    if (Test-Path $feishuPkg) {
        $dstPkg = Join-Path $dstGemini 'mcp-servers\feishu\package.json'
        New-Item -ItemType Directory -Path (Split-Path $dstPkg -Parent) -Force | Out-Null
        Copy-Item $feishuPkg $dstPkg -Force
    }

    # 5. config.portable.json (SemVer-preserving, strips machine-specific keys & installProvenance)
    $cfgPath = Join-Path $GeminiConfigDir 'config.json'
    if (Test-Path $cfgPath) {
        $raw = ConvertTo-OrderedMap ((Read-Utf8Text $cfgPath) | ConvertFrom-Json)
        $portablePlugins = [ordered]@{}
        $dstPortablePath = Join-Path $dstGemini 'config.portable.json'
        $existingPortable = if (Test-Path $dstPortablePath) { ConvertTo-OrderedMap ((Read-Utf8Text $dstPortablePath) | ConvertFrom-Json) } else { [ordered]@{} }
        if ($raw.Contains('plugins') -and ($raw['plugins'] -is [System.Collections.IDictionary])) {
            foreach ($pk in $raw['plugins'].Keys) {
                $entry = [ordered]@{}
                $srcP = $raw['plugins'][$pk]
                if ($srcP -is [System.Collections.IDictionary]) {
                    foreach ($ek in $srcP.Keys) {
                        if ($ek -eq 'installProvenance') { continue }
                        $entry[$ek] = $srcP[$ek]
                    }
                }
                # Never downgrade existing portable plugin version
                if ($existingPortable.Contains('plugins') -and $existingPortable['plugins'].Contains($pk)) {
                    $exP = $existingPortable['plugins'][$pk]
                    if ($entry.Contains('installedFrom') -and $exP.Contains('installedFrom')) {
                        $cmp = Compare-SemVer -A $entry['installedFrom']['version'] -B $exP['installedFrom']['version']
                        if ($cmp -lt 0) { $entry['installedFrom'] = $exP['installedFrom'] }
                    }
                }
                $portablePlugins[$pk] = $entry
            }
        }
        $portableUserKeys = @('autoExecutionPolicy', 'enableTerminalSandbox', 'nonWorkspaceFileAccessPolicy', 'orchestratorModel', 'permissionPreset', 'voiceName')
        $us = [ordered]@{}
        if ($raw.Contains('userSettings') -and ($raw['userSettings'] -is [System.Collections.IDictionary])) {
            foreach ($k in $portableUserKeys) {
                if ($raw['userSettings'].Contains($k)) { $us[$k] = $raw['userSettings'][$k] }
            }
        }
        $portable = [ordered]@{ plugins = $portablePlugins; userSettings = $us }
        Write-Utf8Text -Path $dstPortablePath -Text (($portable | ConvertTo-Json -Depth 16) + "`n")
    }

    # 6. Private global skills (exclude public skills from yin-ai-skills)
    $publicNames = @(Get-ChildItem -Path $PublicRepoRoot -Directory -ErrorAction SilentlyContinue | Where-Object {
        (Test-Path (Join-Path $_.FullName 'SKILL.md')) -or (Test-Path (Join-Path $_.FullName 'skill.md'))
    } | Select-Object -ExpandProperty Name)
    $liveSkills = Join-Path $GeminiConfigDir 'skills'
    $dstSkills = Join-Path $dstGemini 'skills'
    New-Item -ItemType Directory -Path $dstSkills -Force | Out-Null
    if (Test-Path $liveSkills) {
        Get-ChildItem -Path $liveSkills -Directory | Where-Object { $publicNames -notcontains $_.Name } | ForEach-Object {
            Copy-TreeClean -Source $_.FullName -Destination (Join-Path $dstSkills $_.Name) -PruneDestination
        }
    }

    # 7. zcode-skills
    if (Test-Path $ZcodeSkillsDir) {
        Copy-TreeClean -Source $ZcodeSkillsDir -Destination (Join-Path $DotfilesDir 'zcode-skills') -PruneDestination
    }

    # 8. AI global memory (shared + per-host profile)
    $liveMemDir = Join-Path $GeminiConfigDir 'memory'
    if (Test-Path $liveMemDir) {
        Copy-TreeClean -Source $liveMemDir -Destination $dstMemShared
    }
    $claudeGlobalMem = Join-Path $ClaudeDir 'global-memory'
    if (Test-Path $claudeGlobalMem) {
        Copy-TreeClean -Source $claudeGlobalMem -Destination $dstMemShared
    }

    $toolVersions = [ordered]@{}
    foreach ($pair in @(
        @('git', 'git --version'),
        @('node', 'node --version'),
        @('uv', 'uv --version'),
        @('python', 'python --version'),
        @('code', 'code --version'),
        @('gh', 'gh --version'),
        @('rg', 'rg --version'),
        @('jq', 'jq --version'),
        @('fd', 'fd --version')
    )) {
        $name = $pair[0]
        if (Get-Command $name -ErrorAction SilentlyContinue) {
            try {
                $out = (Invoke-Expression "$($pair[1]) 2>`$null" | Select-Object -First 1)
                if ($out) { $toolVersions[$name] = [string]$out }
            } catch {}
        }
    }
    $profilePath = Join-Path $dstMemHost 'machine-profile.json'
    $profileCore = [ordered]@{
        hostname      = $HostTag
        os            = [System.Environment]::OSVersion.VersionString
        userprofile   = $env:USERPROFILE
        tool_versions = $toolVersions
    }
    $newCoreJson = ($profileCore | ConvertTo-Json -Depth 8 -Compress)
    $shouldWriteProfile = $true
    if (Test-Path $profilePath) {
        try {
            $oldObj = (Read-Utf8Text $profilePath) | ConvertFrom-Json
            $oldCore = [ordered]@{
                hostname      = $oldObj.hostname
                os            = $oldObj.os
                userprofile   = $oldObj.userprofile
                tool_versions = $oldObj.tool_versions
            }
            if (($oldCore | ConvertTo-Json -Depth 8 -Compress) -eq $newCoreJson) {
                $shouldWriteProfile = $false
            }
        } catch {}
    }
    if ($shouldWriteProfile) {
        $hostProfile = [ordered]@{
            hostname      = $HostTag
            os            = [System.Environment]::OSVersion.VersionString
            userprofile   = $env:USERPROFILE
            last_sync     = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            tool_versions = $toolVersions
        }
        Write-Utf8Text -Path $profilePath -Text (($hostProfile | ConvertTo-Json -Depth 8) + "`n")
    }
    $hostNotes = Join-Path $dstMemHost 'local-notes.md'
    if (-not (Test-Path $hostNotes)) {
        Write-Utf8Text -Path $hostNotes -Text "# $HostTag 本机环境备注`n`n- 仅记录此主机特有的路径、代理或硬件信息（不跨机覆盖）。`n"
    }

    # 9. Portable Git config (never exports credentials or insteadOf)
    $gitLines = @('# Portable Git settings synced via yin-ai-dotfiles', '')
    foreach ($k in $PortableGitKeys) {
        $val = (git config --global --get $k 2>$null | Out-String).Trim()
        if ($val) { $gitLines += "$k=$val" }
    }
    Write-Utf8Text -Path (Join-Path $dstDevEnv 'gitconfig.portable') -Text (($gitLines -join "`n") + "`n")

    # 10. VS Code settings & extensions list
    $vsUser = Join-Path $env:APPDATA 'Code\User'
    foreach ($f in @('settings.json', 'keybindings.json')) {
        $p = Join-Path $vsUser $f
        if (Test-Path $p) { Write-Utf8Text -Path (Join-Path $dstVsCode $f) -Text (Read-Utf8Text $p) }
    }
    $codeCmd = Get-Command code -ErrorAction SilentlyContinue
    if ($codeCmd) {
        $liveExts = @(& $codeCmd.Source --list-extensions 2>$null | Where-Object { $_ -and $_.Trim() -ne '' } | ForEach-Object { $_.Trim() })
        $extFile = Join-Path $dstVsCode 'extensions.txt'
        $prevExts = if (Test-Path $extFile) { @(Get-Content -Encoding UTF8 $extFile | Where-Object { $_ -and $_.Trim() -ne '' } | ForEach-Object { $_.Trim() }) } else { @() }
        $union = @($liveExts + $prevExts | Sort-Object -Unique)
        if ($union.Count -gt 0) { Write-Utf8Text -Path $extFile -Text (($union -join "`n") + "`n") }
    }
}

function Apply-DotfilesToLive {
    $srcGemini = Join-Path $DotfilesDir 'gemini-config'
    $srcMemShared = Join-Path $DotfilesDir 'ai-memory\shared'
    $srcDevEnv = Join-Path $DotfilesDir 'dev-env'
    $srcVsCode = Join-Path $srcDevEnv 'vscode'

    Backup-LiveConfigs
    New-Item -ItemType Directory -Path $GeminiConfigDir, (Join-Path $GeminiConfigDir 'skills'), (Join-Path $GeminiConfigDir 'memory') -Force | Out-Null

    # 1. Top configs
    foreach ($f in @('GEMINI.md', 'superdev-antigravity.json', 'feishu.json')) {
        $sf = Join-Path $srcGemini $f
        if (Test-Path $sf) { Write-Utf8Text -Path (Join-Path $GeminiConfigDir $f) -Text (Read-Utf8Text $sf) }
    }

    # 2. Render mcp_config.json only if template exists (never overwrites with unresolved tokens)
    $mcpTmpl = Join-Path $srcGemini 'mcp_config.template.json'
    if (Test-Path $mcpTmpl) {
        $feishuJson = Join-Path $GeminiConfigDir 'feishu.json'
        $fc = if (Test-Path $feishuJson) { (Read-Utf8Text $feishuJson) | ConvertFrom-Json } else { $null }
        $uvxBin = Resolve-ToolBin -Candidates @('uvx.exe', (Join-Path $env:USERPROFILE '.local\bin\uvx.exe')) -Fallback 'uvx'
        $nodeBin = Resolve-ToolBin -Candidates @('node.exe', (Join-Path $env:USERPROFILE 'tools\nodejs\node.exe'), 'C:\Program Files\nodejs\node.exe') -Fallback 'node'
        $entry = Join-Path $GeminiConfigDir 'mcp-servers\feishu\node_modules\@larksuiteoapi\lark-mcp\dist\cli.js'
        $rawTmpl = Read-Utf8Text $mcpTmpl
        $rendered = $rawTmpl.Replace('{{UVX_BIN}}', $uvxBin.Replace('\', '\\')).
            Replace('{{NODE_BIN}}', $nodeBin.Replace('\', '\\')).
            Replace('{{FEISHU_MCP_ENTRY}}', $entry.Replace('\', '\\')).
            Replace('{{FEISHU_APP_ID}}', [string]$(if ($fc) { $fc.app_id } else { '' })).
            Replace('{{FEISHU_APP_SECRET}}', [string]$(if ($fc) { $fc.app_secret } else { '' })).
            Replace('{{FEISHU_DOMAIN}}', [string]$(if ($fc -and $fc.domain) { $fc.domain } else { 'https://open.feishu.cn' }))
        if ($rendered -notmatch '\{\{[A-Z0-9_]+\}\}') {
            Write-Utf8Text -Path (Join-Path $GeminiConfigDir 'mcp_config.json') -Text $rendered
        }
    }

    # 3. SemVer-safe merge into config.json
    $portPath = Join-Path $srcGemini 'config.portable.json'
    $cfgPath = Join-Path $GeminiConfigDir 'config.json'
    if (Test-Path $portPath) {
        $port = ConvertTo-OrderedMap ((Read-Utf8Text $portPath) | ConvertFrom-Json)
        $target = if (Test-Path $cfgPath) { ConvertTo-OrderedMap ((Read-Utf8Text $cfgPath) | ConvertFrom-Json) } else { [ordered]@{} }
        if (-not $target.Contains('plugins')) { $target['plugins'] = [ordered]@{} }
        if ($port.Contains('plugins') -and ($port['plugins'] -is [System.Collections.IDictionary])) {
            foreach ($pk in $port['plugins'].Keys) {
                $incoming = $port['plugins'][$pk]
                if ($target['plugins'].Contains($pk)) {
                    $cur = $target['plugins'][$pk]
                    $curVer = if ($cur.Contains('installedFrom') -and $cur['installedFrom'].Contains('version')) { [string]$cur['installedFrom']['version'] } else { '' }
                    $incVer = if ($incoming.Contains('installedFrom') -and $incoming['installedFrom'].Contains('version')) { [string]$incoming['installedFrom']['version'] } else { '' }
                    if ($curVer -and $incVer -and (Compare-SemVer -A $curVer -B $incVer) -gt 0) {
                        continue  # Keep newer local plugin metadata & installProvenance
                    }
                    if ($cur.Contains('installProvenance') -and -not $incoming.Contains('installProvenance')) {
                        $incoming['installProvenance'] = $cur['installProvenance']
                    }
                }
                $target['plugins'][$pk] = $incoming
            }
        }
        if (-not $target.Contains('userSettings')) { $target['userSettings'] = [ordered]@{} }
        $machineOnly = @('remoteControlHostname', 'globalPermissionGrants')
        if ($port.Contains('userSettings') -and ($port['userSettings'] -is [System.Collections.IDictionary])) {
            foreach ($uk in $port['userSettings'].Keys) {
                if ($machineOnly -contains $uk) { continue }
                $target['userSettings'][$uk] = $port['userSettings'][$uk]
            }
        }
        Write-Utf8Text -Path $cfgPath -Text (($target | ConvertTo-Json -Depth 16) + "`n")
    }

    # 4. Private skills, zcode skills, shared AI memory
    $privSkills = Join-Path $srcGemini 'skills'
    if (Test-Path $privSkills) { Copy-TreeClean -Source $privSkills -Destination (Join-Path $GeminiConfigDir 'skills') }
    $zcSrc = Join-Path $DotfilesDir 'zcode-skills'
    if (Test-Path $zcSrc) { Copy-TreeClean -Source $zcSrc -Destination $ZcodeSkillsDir }
    if (Test-Path $srcMemShared) {
        Copy-TreeClean -Source $srcMemShared -Destination (Join-Path $GeminiConfigDir 'memory')
        if (Test-Path $ClaudeDir) {
            Copy-TreeClean -Source $srcMemShared -Destination (Join-Path $ClaudeDir 'global-memory')
        }
    }

    # 5. Apply portable Git settings (non-destructive)
    $gitPort = Join-Path $srcDevEnv 'gitconfig.portable'
    if (Test-Path $gitPort) {
        Get-Content -Encoding UTF8 $gitPort | ForEach-Object {
            $line = $_.Trim()
            if (-not $line -or $line.StartsWith('#') -or -not $line.Contains('=')) { return }
            $idx = $line.IndexOf('=')
            $k = $line.Substring(0, $idx).Trim()
            $v = $line.Substring($idx + 1).Trim()
            if ($PortableGitKeys -contains $k) {
                git config --global $k $v
            }
        }
    }

    # 6. Apply VS Code settings & optionally install missing extensions
    $vsUser = Join-Path $env:APPDATA 'Code\User'
    if (Test-Path $srcVsCode) {
        New-Item -ItemType Directory -Path $vsUser -Force | Out-Null
        foreach ($f in @('settings.json', 'keybindings.json')) {
            $sf = Join-Path $srcVsCode $f
            if (Test-Path $sf) { Write-Utf8Text -Path (Join-Path $vsUser $f) -Text (Read-Utf8Text $sf) }
        }
        if ($SyncExtensions) {
            $extFile = Join-Path $srcVsCode 'extensions.txt'
            $codeCmd = Get-Command code -ErrorAction SilentlyContinue
            if ($codeCmd -and (Test-Path $extFile)) {
                $installed = @(& $codeCmd.Source --list-extensions 2>$null | ForEach-Object { $_.Trim().ToLower() })
                Get-Content -Encoding UTF8 $extFile | ForEach-Object {
                    $ext = $_.Trim()
                    if ($ext -and ($installed -notcontains $ext.ToLower())) {
                        Write-LogLine "Installing missing VS Code extension: $ext"
                        & $codeCmd.Source --install-extension $ext --force | Out-Null
                    }
                }
            }
        }
    }
}

Ensure-RuntimePathAndSsh

if ($Mode -eq 'setup-task') {
    Setup-AutoSyncTask
    exit 0
}

if (-not (Test-Path (Join-Path $DotfilesDir '.git'))) {
    throw "Dotfiles directory is not a git repository: $DotfilesDir"
}

if ($Mode -eq 'status') {
    Write-Host "=== dotfiles git status ($DotfilesDir) ==="
    git -C $DotfilesDir status --short --branch
    $idx = Join-Path $DotfilesDir 'ai-memory\conflicts\INDEX.md'
    if (Test-Path $idx) {
        Write-Host "=== recorded conflicts ==="
        Get-Content -Encoding UTF8 $idx | Select-Object -Last 10
    } else {
        Write-Host "=== recorded conflicts: none ==="
    }
    if (Test-Path $LogFile) {
        Write-Host "=== recent sync log ==="
        Get-Content -Encoding UTF8 $LogFile -Tail 8
    }
    exit 0
}

# Lockfile guard (stored OUTSIDE git working tree so it never gets committed)
$lockFile = Join-Path $env:USERPROFILE '.yin-ai-dotfiles-sync.lock'
if (Test-Path $lockFile) {
    $age = (Get-Date) - (Get-Item $lockFile).LastWriteTime
    if ($age.TotalMinutes -lt 15) {
        Write-LogLine "Skipped: lock held ($($age.TotalSeconds.ToString('F0'))s old)."
        exit 0
    }
    Remove-Item $lockFile -Force -ErrorAction SilentlyContinue
}
Write-Utf8Text -Path $lockFile -Text "$PID $StampUtc"

try {
    $resolver = Join-Path $ScriptDir 'merge_conflict_resolver.py'
    $pyExe = Resolve-PythonExe
    $branch = (git -C $DotfilesDir rev-parse --abbrev-ref HEAD 2>$null | Out-String).Trim()
    if (-not $branch) { $branch = 'main' }

    if ($Mode -in @('sync', 'push')) {
        Export-LiveToDotfiles
        git -C $DotfilesDir add -A
        $staged = (git -C $DotfilesDir diff --cached --name-only | Out-String).Trim()
        if ($staged) {
            git -C $DotfilesDir commit -m "sync($HostTag): snapshot $StampUtc"
            if ($LASTEXITCODE -ne 0) { throw "git commit failed" }
            Write-LogLine "Committed local snapshot."
        }
    }

    if ($Mode -in @('sync', 'pull')) {
        $maxAttempts = 3
        $pushed = $false
        for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
            git -C $DotfilesDir fetch origin $branch
            if ($LASTEXITCODE -ne 0) { throw "git fetch origin $branch failed" }

            $behind = [int](git -C $DotfilesDir rev-list --count "HEAD..origin/$branch" 2>$null | Out-String).Trim()
            if ($behind -gt 0) {
                Write-LogLine "Merging $behind remote commit(s) from origin/$branch (attempt $attempt)..."
                git -C $DotfilesDir merge --no-edit "origin/$branch"
                if ($LASTEXITCODE -ne 0) {
                    Write-LogLine "Merge conflict detected; running semantic resolver..."
                    $resOut = (& $pyExe $resolver --repo-dir $DotfilesDir --hostname $HostTag --timestamp $StampUtc | Out-String).Trim()
                    if ($LASTEXITCODE -ne 0) { throw "merge_conflict_resolver failed: $resOut" }
                    Write-LogLine "Conflicts resolved: $($resOut -replace '\s+', ' ')"
                    git -C $DotfilesDir commit --no-edit
                    if ($LASTEXITCODE -ne 0) { throw "git merge commit failed after resolution" }
                }
            }

            if ($Mode -eq 'pull' -or $NoPush) {
                $pushed = $true
                break
            }

            $ahead = [int](git -C $DotfilesDir rev-list --count "origin/$branch..HEAD" 2>$null | Out-String).Trim()
            if ($ahead -eq 0) {
                Write-LogLine "Up-to-date (no changes to push)."
                $pushed = $true
                break
            }

            git -C $DotfilesDir push origin "HEAD:$branch"
            if ($LASTEXITCODE -eq 0) {
                Write-LogLine "Pushed $ahead commit(s) to origin/$branch."
                $pushed = $true
                break
            }
            Write-LogLine "Push rejected (concurrent update); retrying merge ($attempt/$maxAttempts)..."
        }
        if (-not $pushed) { throw "Failed to push after $maxAttempts concurrent retry attempts." }
        Apply-DotfilesToLive
        Write-LogLine "Applied merged dotfiles & AI global memory to live environment."
    } elseif ($Mode -eq 'push' -and -not $NoPush) {
        git -C $DotfilesDir push origin "HEAD:$branch"
        if ($LASTEXITCODE -ne 0) { throw "git push failed" }
        Write-LogLine "Pushed to origin/$branch."
    }
} finally {
    Remove-Item $lockFile -Force -ErrorAction SilentlyContinue
}
