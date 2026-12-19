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
