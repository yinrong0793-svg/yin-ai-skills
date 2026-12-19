---
name: public-port-test
description: 公网 IP 查询（绕过本地代理）与路由器高端口转发安全测试指南。触发场景：公网服务测试、端口转发、Webhook 联调、外网可访问性验证、查询本机真实公网 IP。
metadata:
  author: yinrong
  version: "1.0.0"
  source: ~/yin-ai-skills/public-port-test/
  tags: [network, public-ip, port-forward, firewall, nat, testing]
---

# public-port-test：公网 IP 与端口转发测试

**核心规则**：Windows `whoami` 命令返回的是系统用户名，不是 IP 地址。查询真实公网出口 IP 必须绕过本地代理（如 `127.0.0.1:7897`），且不得在公开仓库中硬编码家庭公网 IP 或路由器管理密码。

## 1. 查询真实公网 IP 与 NAT 状态

执行只读探针脚本（1~3 秒返回 JSON）：

```powershell
powershell -ExecutionPolicy Bypass -File "<skill-dir>/scripts/get_public_ip.ps1"
```

关键字段说明：
- `direct_public_ip`：绕过系统代理后的直连公网 IPv4（用于对外服务测试）。
- `proxied_public_ip`：经过系统代理后的出口 IP（不可用于入站端口测试）。
- `hop2` / `is_cgnat_or_private_hop2`：检查路由第 2 跳是否为私有地址（`10.*` / `192.168.*` / `172.16-31.*`）或 CGNAT（`100.64.0.0/10`）。若为 `true`，说明处于光猫二级 NAT 或运营商大内网，单纯在二级路由器做端口转发无法从公网直连。

## 2. 端口段规划与安全红线

- **路由器侧**：先为本机绑定 **DHCP 静态 IP**，再在路由器配置一条**非特权高端口段**范围转发，推荐使用 `30000-39999`（TCP+UDP）：
  - 避开 `1-1023` 系统端口及家宽普遍封禁的 `80` / `443` / `8080`。
  - 避开 Windows 敏感服务端口（`135` / `139` / `445` / `3389` / `5985`）。
  - 避开 Windows 动态临时端口区间（`49152-65535`）。
- **本机防火墙侧（纵深防御）**：不要在 Windows 防火墙永久放行整段 10,000 个端口。仅在测试单个服务时按需放行单端口，测完立即删除：

```powershell
# 测试前放行单端口（需管理员权限）
New-NetFirewallRule -DisplayName "_tmp_public_port_test_30123" -Direction Inbound -Action Allow -Protocol TCP -LocalPort 30123 -Profile Any

# 测试结束后立即删除
Remove-NetFirewallRule -DisplayName "_tmp_public_port_test_30123"
```

## 3. 免费 DDNS 自动更新（动态家宽 IP 必备）

使用配套脚本 `scripts/update_ddns.ps1` 自动绕过本地代理检测直连公网 IP，仅在 IP 变化时调用 DDNS 接口（避免触发频率限制），支持配合 Windows 计划任务每 5 分钟静默运行。

私有凭据保存在本机 `~/.ddns/ddnss.json`（**严禁提交到公开仓库**）：

```json
{
  "provider": "ddnss.de",
  "hostname": "<your-host>.ddnss.de",
  "update_endpoint": "https://ip4.ddnss.de/upd.php",
  "update_key": "<YOUR_UPDATE_KEY>"
}
```

手动强制更新与日志查看：

```powershell
powershell -ExecutionPolicy Bypass -File "<skill-dir>/scripts/update_ddns.ps1" -Force
Get-Content "$env:USERPROFILE\.ddns\update.log" -Tail 10
```

## 4. 外网可达性验证注意事项

- 家庭 PPPoE 公网 IPv4 断线重拨后会变化，测试前务必重新运行 `get_public_ip.ps1`。
- 若本地代理对国内 IP 配置了 `DIRECT` 分流，经代理访问自己的公网 IP 仍可能只是走了路由器 NAT 回流（Hairpin），而非真正从公网绕回。严格验收应使用手机流量或外部云主机请求 `http://<direct_public_ip>:<port>/`。
- 暴露真实服务的测试完成后，及时关闭监听进程与临时防火墙规则。

## 5. 免费 DDNS 选型实测结论（2026-12）

- **首选 `ddnss.de`**：永久免费（5 个 Host 额度）、TTL 15 秒、无需 30 天续期、电信直连 HTTP 200、支持 TXT/ACME 校验，且注册页仅用被动防垃圾检测（**无验证码**）。`/upd.php` 接口限流为 20 秒内 ≤6 次、单域名 24 小时 ≤60 次变更，因此务必仅在 IP 变化时提交更新。
- **已排除的坑位**（避免重复试错）：
  - `pubyun.com`（公云 3322）：仅 **7 天体验版**（正式版 168 元/年起），且需滑块验证 + 手机号实名认证。
  - `noip.com`：reCAPTCHA 且每 30 天需手工续期。
  - `twodns.de`：已于 2024-12 停服；`spdyn.de`：不再对新免费用户开放。
  - `desec.io`：`dedyn.io` 注册选项当前禁用且带图形验证码。
  - `duckdns.org`、`dynv6.com`、`freemyip.com`、`myaddr.tools`、`now-dns.com`、`freedns.afraid.org`、`dynu.com`、`cloudns.net`、`changeip.com`、`ipv64.net`、`oray.com`、`ydns.io`：新注册或申领环节均触发 CAPTCHA / Turnstile / 人机校验。

## 6. Windows PowerShell 5.1 与路由器常见踩坑

- **`nslookup` 误报错**：`nslookup` 会把 `Non-authoritative answer:` 写到 stderr，在 `$ErrorActionPreference = 'Stop'` 下会被 PowerShell 5.1 误判为异常中断；调用前需切回 `'Continue'`。
- **绕过系统代理**：脚本内查询公网 IP 或调用 DDNS API 时，必须显式设置 `$req.Proxy = [System.Net.GlobalProxySelection]::GetEmptyWebProxy()`。
- **临时 Python HTTP 服务**：勿在 `Start-Process -ArgumentList` 中传多行 `python -c`（Windows 引号转义易失败），应先写入临时 `.py` 文件再启动，测完删除。
- **小米路由器（`RA72` / ROM `1.0.140`）**：内置 DDNS 仅支持 `oray` / `3322` / `dyndns` / `no-ip`；配置范围转发前先做 `DHCP静态IP分配` 固定本机 IP，范围转发添加后即刻生效（`status: 1`，无独立「保存并生效」按钮），刷新页面确认持久化。
- **公开仓库提交前脱敏自检**：向公开 `yin-ai-skills` 提交前，先用 `Select-String` 检查是否误入真实公网 IP、内网 IP、MAC、密码、邮箱或 DDNS Key。
