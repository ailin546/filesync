# FileSync — Tailscale + Syncthing 跨平台文件同步

基于 Syncthing 引擎 + Tailscale 组网的个人多设备文件同步方案。无需 VPS，无需公网 IP。

## 架构

```
国内 Win ←── Tailscale 直连 ──→ 香港 Mac (24h 在线)
                                     │
未来设备 ←── Tailscale 直连 ─────────┘
```

- **Syncthing** — 文件同步引擎（块级增量、冲突检测、文件系统监控）
- **Tailscale** — 网络层（WireGuard 加密隧道、自动 NAT 穿透）
- 双重加密：Tailscale WireGuard + Syncthing TLS 1.3/Ed25519

## 快速开始

### 1. 前置条件

- 所有设备安装 [Tailscale](https://tailscale.com/download) 并登录同一账号
- macOS 需要 [Homebrew](https://brew.sh)

### 2. 安装（每台设备执行一次）

**macOS:**
```bash
./scripts/install-mac.sh
```

**Windows (PowerShell 管理员):**
```powershell
.\scripts\install-win.ps1
```

安装脚本会：
- 下载并安装 Syncthing
- 配置只监听 Tailscale 网卡（不暴露公网）
- 禁用公共发现和中继服务器
- 设置开机自启

### 3. 配对

在任一已安装的设备上运行：

```bash
./scripts/pair.sh <对方Tailscale-IP> [同步文件夹路径]

# 示例
./scripts/pair.sh 100.126.150.91
./scripts/pair.sh 100.126.150.91 ~/Documents/shared
```

需要输入对方设备的 Syncthing API Key（脚本会提示如何获取）。

### 4. 检查状态

```bash
./scripts/status.sh
```

## 脚本说明

| 脚本 | 用途 |
|------|------|
| `install-mac.sh` | macOS 一键安装 + 配置 |
| `install-win.ps1` | Windows 一键安装 + 配置 |
| `pair.sh` | 两台设备互相配对 + 创建共享文件夹 |
| `status.sh` | 查看同步状态、连接设备、文件夹信息 |

## 安全设计

- Syncthing API 只监听 Tailscale IP，外部网络无法访问
- 公共发现和中继服务器已禁用，所有流量走 Tailscale 隧道
- API Key 不在终端完整显示（仅前 8 位）
- 所有 Python JSON 处理使用环境变量传参，防止注入

## 同步行为

- 文件变更后秒级同步（FSEvents/inotify 监控）
- 块级增量传输（大文件只传变更部分）
- 冲突文件保留双版本（`.sync-conflict-*`）
- 保留最近 5 个版本历史

## License

MIT
