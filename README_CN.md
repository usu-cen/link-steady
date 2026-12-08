# 📡 LinkSteady

[🌐 English README](README.md)

**LinkSteady** 是一个轻量级、低延迟的冗余 UDP/TUN 网络稳定隧道工具，用于在易丢包、高抖动的无线（Wi-Fi）或移动网络环境下提升实时 IPv4 连接的稳定性。

它通过**双物理网卡并发发包**（例如 Wi-Fi + USB 网络共享）或**单链路错峰多发**（例如隔 15–30 ms 发送 2–3 份），并在进入操作系统虚拟网卡前完成**严格去重**，在不改变上层应用协议的前提下，吸收无线链路上的瞬时丢包与微抖动（适用于实时音视频通话、远程交互、实时控制会话等对丢包敏感的场景）。

---

## 🖥️ 客户端界面预览

> *以下截图均由内置 Windows 桌面工作台（`desktop/ui`）结合脱敏仿真数据与 RFC 5737 示例网段渲染生成。*

### 实时链路监控与运行事件

![LinkSteady 链路监控界面](docs/assets/workbench-monitor.png)

### 链路参数与自动路由发现设置

![LinkSteady 链路与参数设置](docs/assets/workbench-settings.png)

---

## ✨ 核心特性

- 🔀 **双物理链路并发冗余**：当主网卡与可选副网卡（支持 `@iphone` 自动识别热插拔 iPhone USB 网络共享）同时在线时，每个内层 IPv4 数据包同时经由两条物理路径发出，任一路径先到达即立即交付。
- ⏱️ **单链路错峰冗余**：仅有一条链路在线时，使用 Windows 高精度可等待定时器按 `5–50 ms` 间隔错峰发送 `1–3` 份副本；单链路参数通过认证心跳自动同步至服务端回程方向。
- 🧹 **接收端严格去重（对上层完全透明）**：客户端与服务端均维护 4096 宽度的滑动位图窗口（`window.admit`），仅将最先到达的 1 份写入 TUN 网卡，后到的重复副本自动计数丢弃，应用程序不会收到重复包。
- 🔐 **端到端认证加密**：基于 32 字节预共享密钥（PSK），每个会话独立派生双向 **ChaCha20-Poly1305** 加密密钥与每副本独立的 **HMAC-SHA256** 校验标签。
- 🧭 **按网段精细分流 + 可选自动路由发现**：仅将 `routes.txt` 中指定的公网 IPv4 CIDR 路由进 `LinkSteady` 虚拟网卡，不影响其余系统流量。Windows 端可选通过 WFP 5156 审计事件为指定进程自动发现出站 UDP 目标 `/24` 网段，内置 **4 秒滑动窗口防批量测速探测过滤**（同一进程 4 秒内同端口扫 ≥ 3 个网段或总计扫 ≥ 5 个网段时自动忽略）及内存 $O(1)$ 查表缓存。
- 📊 **本地桌面监控工作台**：独立 Windows 桌面管理面板（`desktop/`），仅监听 `127.0.0.1` 并采用每次启动生成的随机 Bearer Token 鉴权，实时展示 RTT、P95、抖动、去重与副本抢先交付计数、Wi-Fi 无线质量、网段管理与运行事件。

---

## 🏗️ 工作原理

```text
+-----------------------------------+           加密 UDP（双路并发 / 单路错峰）           +----------------------------------+
|          Windows 客户端           |  ==============================================>  |          Linux 中继服务端        |
|                                   |  <==============================================  |                                  |
|  目标应用 -> Windows 系统路由表   |   路径 0：主网卡（如 Wi-Fi）                      |  UDP :51880 -> 4096 窗口去重     |
|          -> LinkSteady (Wintun)   |   路径 1：可选副网卡（如 USB 网络共享）           |             -> tun-linksteady    |
|          -> 4096 窗口去重         |                                                   |             -> nftables NAT 转发 |
+-----------------------------------+                                                   +----------------------------------+
                                                                                                         |
                                                                                                         v
                                                                                                      公网目标
```

---

## 📂 目录结构

```text
link-steady/
├── main.go                    # 隧道核心（客户端与 Linux 中继服务端共用）
├── main_test.go               # 去重窗口、路径超时、副本认证单元测试
├── device_windows.go          # Windows Wintun 驱动接口与多网卡绑定
├── device_linux.go            # Linux /dev/net/tun 后端
├── desktop/                   # Windows 桌面监控工作台（Go + 内嵌前端资源）
├── docs/assets/               # 桌面工作台界面预览截图
├── scripts/
│   ├── windows/               # 路由策略、启动脚本、WFP 自动路由发现、清理与验收脚本
│   └── linux/                 # systemd 服务单元、TUN/nftables 初始化与人工丢包验证脚本
├── client.example.json        # 客户端配置模板
└── routes.example.txt         # 路由网段列表模板
```

---

## 🚀 快速上手

### 1. 🛠️ 编译（需要 Go 1.22+）

```bash
# 运行全部单元测试
go test -v .
(cd desktop && go test -v ./...)

# 编译 Linux 服务端（amd64）
GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o link-steady-server .

# 编译 Windows 客户端与桌面工作台（amd64）
GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o link-steady-client.exe .
(cd desktop && GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -trimpath -ldflags="-s -w -H=windowsgui" -o ../link-steady-desktop.exe .)
```

### 2. 🔑 生成 32 字节预共享密钥（PSK）

```bash
openssl rand -hex 32
```

将生成的 64 位十六进制密钥分别保存在两端（注意权限隔离，切勿公开）：
- **Linux 服务端**：`/etc/link-steady/linksteady.key`（`chmod 600`）
- **Windows 客户端**：`%LOCALAPPDATA%\LinkSteady\linksteady.key`

### 3. 🐧 部署 Linux 中继服务端

需准备一台拥有公网可达 IPv4 UDP 端口（默认 `51880`）、支持 `/dev/net/tun`、`iproute2` 和 `nftables` 的 Linux 主机：

```bash
sudo mkdir -p /opt/link-steady /etc/link-steady
sudo cp link-steady-server scripts/linux/network.sh scripts/linux/loss-test.sh /opt/link-steady/
sudo chmod +x /opt/link-steady/link-steady-server /opt/link-steady/network.sh /opt/link-steady/loss-test.sh
sudo cp scripts/linux/link-steady.nft /etc/link-steady/
# 将 64 位十六进制密钥写入 /etc/link-steady/linksteady.key 并执行 chmod 600

# 开启 IPv4 转发
echo 'net.ipv4.ip_forward = 1' | sudo tee /etc/sysctl.d/85-link-steady.conf
sudo sysctl --system

# 安装并启动 systemd 服务
sudo cp scripts/linux/link-steady.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now link-steady
sudo systemctl status link-steady
```

> 💡 请在云厂商安全组/防火墙中放行 **UDP 51880**（或自定义的 `-listen` 端口）。`network.sh` 会自动探测默认 IPv4 出口网卡，也可通过环境变量 `WAN_IF` 显式指定。

### 4. 🪟 配置并运行 Windows 客户端

1. 从 [Wintun 官网](https://www.wintun.net/) 下载官方归档，将 `amd64` 目录下的 `wintun.dll` 放到 `link-steady-client.exe` 同级目录。
2. 在项目根目录复制配置模板：
   ```powershell
   Copy-Item client.example.json client.json
   Copy-Item routes.example.txt routes.txt
   ```
3. 编辑 `client.json`：
   - `remote`：填写你的中继服务器地址 `IP:PORT`（例如 `"203.0.113.10:51880"`）；
   - `wifi`：主网卡名称（可在 PowerShell 运行 `Get-NetAdapter` 查看）；
   - `usb`：可选副网卡名称，填 `"@iphone"` 可自动识别热插拔 iPhone USB 网络共享，留空 `""` 为单链路模式；
   - `dup_count`（`1–3`）与 `stagger_ms`（`5–50`）：单链路错峰副本数与间隔；
   - `auto_learn`、`auto_apply_mode`（`"immediate"` / `"after_session"` / `"on_restart"`）、`target_process_regex`：可选自动路由发现与热生效策略（留空 `target_process_regex` 则仅使用手动 `routes.txt`）；
   - `conflict_adapters`：可选，需检测冲突的其他 TUN 虚拟网卡名列表。
4. 以管理员权限启动：
   - **桌面工作台**：双击 `scripts\windows\Start-Desktop.bat`（或管理员运行 `link-steady-desktop.exe`）；
   - **命令行模式**：双击 `scripts\windows\Start-Tunnel.bat`，结束时按 `Ctrl+C` 安全退出并清理路由。

如因异常退出留下残留虚拟网卡或路由，管理员运行 `scripts\windows\Cleanup-Routes.ps1` 即可清理。

---

## 🧪 可控丢包对比验证

可用内置脚本验证冗余策略在丢包环境下的实际恢复效果：

1. Windows 管理员 PowerShell 启动验收客户端：
   ```powershell
   .\scripts\windows\Verify-Tunnel.ps1 -DupCount 2 -StaggerMs 15
   ```
2. 等待 `%LOCALAPPDATA%\LinkSteady\verify.log` 中出现 `WAITING_FOR_LOSS_TEST`。
3. 在 Linux 服务端运行人工随机丢包脚本（仅对中继端口出站 UDP 注入 `1/15` 随机丢包，到期自动撤销）：
   ```bash
   sudo /opt/link-steady/loss-test.sh 125 51880
   ```
4. 在 Windows 另一终端触发 100 次回显探测：
   ```powershell
   New-Item -ItemType File "$env:LOCALAPPDATA\LinkSteady\loss-active" -Force
   ```
5. 再使用 `-DupCount 1` 跑一次单份基线对照即可直观对比丢包恢复效果。

---

## 🛡️ 安全与使用边界说明

- **单实例单会话**：当前服务端单个进程服务 1 个活跃客户端会话（内网地址 `10.99.0.2`）。如需服务多台客户端，请在服务端使用独立端口、独立 TUN 设备和网段部署多实例。
- **路由粒度为目标 IPv4 网段**：Windows 系统路由表作用于所有进程；请将 `routes.txt` 控制在确实需要稳定保护的目标网段内。
- **开销与拥塞权衡**：外层每个 UDP 封装包会增加 103 字节头部与认证标签，并将发包量按副本数放大。冗余策略对随机/短突发无线丢包效果显著，但在严重拥塞链路上不宜盲目调高副本倍数。
- **服务端安全加固**：`link-steady.nft` 默认丢弃来自隧道网卡访问中继主机本身的入站流量、禁止转发私有/保留网段、仅放行已建立/关联回程流量，并自动钳制 TCP MSS 为 `1320`。

---

## 📄 开源许可

- LinkSteady 源码采用 [MIT License](LICENSE) 开源。
- Windows 运行时依赖官方 [Wintun](https://www.wintun.net/) 驱动 DLL，该文件由 WireGuard / Wintun 官方单独分发并遵循其自身许可协议，本仓库不包含其二进制文件。
