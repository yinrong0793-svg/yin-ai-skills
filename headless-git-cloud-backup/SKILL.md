---
name: headless-git-cloud-backup
description: >-
  无头公网 Git 自动化与端到端加密云端备份工作流。当 AI 需要配置免浏览器 Git/GitHub 凭据、
  为多 GitHub 账号配置免密 SSH 自动路由、校验远端仓库私有性、通过 OpenSSL 将全局配置或敏感 dotfiles
  加密同步到公网 Git 孤立分支，或在 Windows PowerShell 5.1 下处理本地代理与 Git/HTTP 连通性问题时激活。
---

# 无头公网 Git 自动化与加密云端备份

**核心原则**：`git remote` 必须是真实的异机云端存储，AI 操作公网 Git 必须使用非交互机器凭据，禁止拉起桌面浏览器 OAuth 或把人工授权步骤转嫁给用户；向任何远端推送敏感配置前，必须先验证仓库私有性，公开库强制走客户端强加密。

---

## 1. 无头公网 Git 凭据排查顺位

按以下顺位探查与配置，不要直接发起 `gh auth login --web` 或 `git-credential-manager --browser`：

1. **已有免密 SSH 密钥**：执行 `ssh -o BatchMode=yes -o ConnectTimeout=5 -T git@github.com` 确认已绑定的 GitHub 账号；操作时设 `$env:GIT_SSH_COMMAND = 'ssh -o BatchMode=yes -o ConnectTimeout=15'`。
2. **多账号专属 SSH 密钥 + 全局 `insteadOf`**：详见第 2 节（推荐，永不过期且不干扰默认账号）。
3. **Fine-Grained PAT（`GH_TOKEN`）**：轻量脚本或单仓库读写时，使用仅授权目标仓库最小权限（`Contents: Read/Write`）的细粒度 Token 注入环境变量 `GH_TOKEN`，不要使用宽权限 Classic PAT。
4. **SSH Deploy Key**：仅需对单个仓库执行 `git clone` / `pull` / `push` 且不调用 REST/GraphQL API 时，使用独立仓库级 Deploy Key。
5. **GitHub App**：多仓库、长期无人值守自动化时，使用 App 私钥签发 JWT，再换取 1 小时短期 Installation Token 注入 `GH_TOKEN`。

---

## 2. 多 GitHub 账号免密 SSH 自举与内置浏览器 Sudo 自验证

当本机已有默认 GitHub SSH 密钥绑定了账号 A，但需要跨会话自动读写账号 B（`<owner>`）的仓库时，按以下步骤一次打通：

### Step A：生成空密码 ED25519 密钥（避开 PowerShell 5.1 空引号坑）

```powershell
$keyPath = "$env:USERPROFILE\.ssh\id_ed25519_<alias>"
cmd /c "ssh-keygen -t ed25519 -C `"<owner>@<host>`" -f `"$keyPath`" -N `"`""
# 必须立即验证确为空密码，避免 PS 5.1 把引号当成字面密码
cmd /c "ssh-keygen -y -P `"`" -f `"$keyPath`""
```

### Step B：配置 `~/.ssh/config` 多 Host 隔离与全局 `git insteadOf` 双协议路由

在 `$env:USERPROFILE\.ssh\config` 追加独立别名（不影响默认 `github.com`）：

```sshconfig
Host github-<alias>
    HostName github.com
    User git
    IdentityFile ~/.ssh/id_ed25519_<alias>
    IdentitiesOnly yes
```

写入全局 `insteadOf`，让所有针对 `<owner>` 的 HTTPS 与 SSH 仓库地址自动走新密钥：

```powershell
git config --global --unset-all url.git@github-<alias>:<owner>/.insteadOf 2>$null
git config --global --add url.git@github-<alias>:<owner>/.insteadOf "https://github.com/<owner>/"
git config --global --add url.git@github-<alias>:<owner>/.insteadOf "git@github.com:<owner>/"
```

### Step C：当轮实时重探内置浏览器并自主完成 Sudo 邮箱收码

- **严禁沿用旧会话阻塞结论**：浏览器登录态随时可能变化，宣称网页邮箱或授权受阻前，必须在**当轮**实时探测内置浏览器中 `github.com` 与对应网页邮箱的登录状态。
- **自主绑定公钥与收码**：若内置浏览器已登录目标 GitHub 账号与对应邮箱，直接打开 `https://github.com/settings/ssh/new` 提交 Title、Key type（`Authentication Key`）及 `.pub` 公钥内容；若跳转至 `Confirm access`（Sudo 模式），点击 **Verify via email**，切到已登录网页邮箱提取 `[GitHub] Sudo email verification code` 提交，并确认 `https://github.com/settings/keys` 出现匹配指纹。
- 仅当当轮实测网页邮箱确实未登录/被安全策略拦截或触发 CAPTCHA 时，才停止并向人报告阻塞点。

### Step D：双账号回归验证与跟踪分支复查

```powershell
$env:GIT_SSH_COMMAND = 'ssh -o BatchMode=yes -o ConnectTimeout=15'
ssh -o BatchMode=yes -o ConnectTimeout=10 -T git@github-<alias>   # 期望 Hi <owner>!
ssh -o BatchMode=yes -o ConnectTimeout=10 -T git@github.com       # 确认默认账号无回归
git -C "<repo_dir>" branch --set-upstream-to=origin/main main     # 切换 remote 后确保 tracking 正常
git -C "<repo_dir>" pull --ff-only
```

---

## 3. 远端私有性预检（推送敏感内容前必做）

在推送任何包含凭据、个人规则或设备配置的文件前，先走代理发起未鉴权检查：

```powershell
$env:HTTP_PROXY = 'http://127.0.0.1:<proxy_port>'
$env:HTTPS_PROXY = 'http://127.0.0.1:<proxy_port>'
try {
    $r = Invoke-WebRequest -Uri "https://api.github.com/repos/<owner>/<repo>" -Method Head -UseBasicParsing -TimeoutSec 6
    Write-Host "HTTP $($r.StatusCode) -> PUBLIC: 严禁推送明文，必须客户端加密"
} catch {
    $code = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { $_.Exception.Message }
    Write-Host "HTTP $code -> 404 才视为私有"
}
```

- 只有未鉴权返回 `404` 才能按私有库对待；返回 `200` 时**严禁**推送明文，必须改走第 4 节的端到端加密孤立分支。

---

## 4. 端到端加密备份、恢复与校验

在公开仓库上备份敏感配置时，使用 OpenSSL（`aes-256-cbc -salt -pbkdf2 -iter 100000`）本地打包加密后，推至独立孤立分支（如 `dotfiles-enc`，绝不混入 `main`）。密钥文件独立存放在 `$env:USERPROFILE\.yin-dotfiles-key`（严禁入库、严禁在对话或日志中回显）。

```powershell
# 1. 将本机实时配置同步后加密推送到云端孤立分支
powershell -ExecutionPolicy Bypass -File "$env:USERPROFILE\.bg-runner\dotfiles-cloud-sync.ps1" -Action push -SyncLiveFirst

# 2. 在新机器（已配好 SSH 与密钥文件）拉取并解密恢复
powershell -ExecutionPolicy Bypass -File "$env:USERPROFILE\.bg-runner\dotfiles-cloud-sync.ps1" -Action pull

# 3. 全新 SSH 克隆校验（确认仅含 3 个非明文文件、Salted__ 头、SHA-256 逐字节一致）
powershell -ExecutionPolicy Bypass -File "$env:USERPROFILE\.bg-runner\dotfiles-cloud-sync.ps1" -Action verify
```

安全不变量：
- 远端孤立分支只允许保留 3 个文件：`dotfiles.tar.gz.enc`、`manifest.json`（仅时间、主机名、算法、哈希与文件数，无敏感文件名）、`README.md`。
- 推送前必须完成本地 `Salted__` 头检测与往返解密 SHA-256 校验，通过后再提交推送。

---

## 5. Windows PowerShell 5.1 代理与脚本踩坑速查

1. **外网工具不自动读 WinINET 代理**：`uv`、`git` 访问 GitHub / PyPI 遇到 `tls handshake eof` 或 `Connection was reset` 时，在当前命令中显式设置 `$env:HTTP_PROXY = 'http://127.0.0.1:<proxy_port>'; $env:HTTPS_PROXY = 'http://127.0.0.1:<proxy_port>'`。
2. **内网/沙盒/回环必须绕过代理**：从宿主机请求 Windows Sandbox、Tailscale 或本地回环地址时，HTTP 请求需设 `$req.Proxy = [System.Net.GlobalProxySelection]::GetEmptyWebProxy()`，Git 需设 `git config http.<url>.proxy ""`。
3. **UTF-8 BOM 与 `Invoke-Expression`**：远程 `.ps1` 若带 UTF-8 BOM，直接 `Invoke-Expression` 会报 `Unexpected attribute 'CmdletBinding'`，需先 `.TrimStart([char]0xFEFF)` 再执行。
4. **`$ErrorActionPreference = 'Stop'` 与原生命令 stderr**：`uv`/`git` 常把进度信息写到 stderr，用 `*>>` 重定向可能被 PowerShell 5.1 包装成 `NativeCommandError`；执行 `git rm -rf .` 前应先用 `git ls-files` 确认暂存区非空。
5. **数组排序差异**：PowerShell `Sort-Object` 默认大小写不敏感，比对预期文件名列表时应对两边同时执行 `Sort-Object`。
