# 📡 LinkSteady

[🇨🇳 中文文档](README_CN.md)

**LinkSteady** is a lightweight, low-latency redundant UDP/TUN tunnel designed to stabilize real-time IPv4 traffic over unstable wireless (Wi-Fi) or cellular networks.

By duplicating packets either **across two physical network interfaces simultaneously** (e.g., Wi-Fi + USB tethering) or **staggered in time over a single interface**, and deduplicating them at the TUN boundary before delivery to the OS, LinkSteady masks transient packet loss and micro-jitter for latency-sensitive applications (such as real-time audio/video, remote control, and interactive UDP/TCP sessions).

---

## 🖥️ Desktop Workbench Preview

> *The screenshots below are rendered from the built-in Windows desktop workbench (`desktop/ui`) using sanitized mock telemetry and RFC 5737 documentation IP ranges.*

### Real-Time Link Monitor & Event Stream

![LinkSteady Monitor Workbench](docs/assets/workbench-monitor.png)

### Link Parameters & Automatic Route Discovery Settings

![LinkSteady Settings Dialog](docs/assets/workbench-settings.png)

---

## ✨ Key Features

- 🔀 **Dual-Path Simultaneous Replication**: When both primary and optional secondary adapters (including hot-pluggable iPhone USB tethering via `@iphone`) are active, each inner IPv4 packet is sent concurrently over both paths.
- ⏱️ **Single-Path Staggered Redundancy**: When only one link is active, packets can be sent in 1–3 staggered copies (`5–50 ms` spacing) using a Windows high-resolution waitable timer, recovering from brief wireless bursts without switching networks. Redundancy parameters sync automatically to the relay for return traffic.
- 🧹 **Zero Duplicate Delivery to Applications**: Both client and relay maintain a 4096-sequence sliding bitmap window (`window.admit`) to deliver only the first arriving copy to the TUN interface and drop late duplicates.
- 🔐 **Authenticated Encryption**: Uses a 32-byte pre-shared key (PSK) with per-session derived **ChaCha20-Poly1305** AEAD keys and per-copy **HMAC-SHA256** authentication tags.
- 🧭 **Selective IPv4 Routing & Optional Auto-Discovery**: Routes only configured CIDRs (`routes.txt`) through the `LinkSteady` TUN interface rather than capturing all system traffic. On Windows, an optional WFP Event 5156 watcher discovers outbound UDP destination `/24` prefixes for specified processes while filtering out short-burst probing/ping storms (≥ 3 prefixes on the same port or ≥ 5 prefixes per process within 4 seconds).
- 📊 **Local Desktop Workbench**: Standalone Windows GUI dashboard (`desktop/`) bound strictly to `127.0.0.1` with per-launch random Bearer tokens, displaying RTT, P95, jitter, deduplication/rescue rates, Wi-Fi signal quality, route management, and runtime events.

---

## 🏗️ Architecture

```text
+-----------------------------------+           Encrypted UDP (Dual-path or Staggered)           +----------------------------------+
|         Windows Client            |  =======================================================>  |       Linux Relay Server         |
|                                   |  <=======================================================  |                                  |
|  Target Apps -> Windows Routing   |   Path 0: Primary NIC (e.g. Wi-Fi)                         |  UDP :51880 -> Dedup (4096 win)  |
|              -> LinkSteady (TUN)  |   Path 1: Optional Secondary NIC (e.g. USB Tether)         |             -> tun-linksteady    |
|              -> Dedup (4096 win)  |                                                            |             -> nftables NAT      |
+-----------------------------------+                                                            +----------------------------------+
                                                                                                                  |
                                                                                                                  v
                                                                                                           Public Internet
```

---

## 📂 Repository Layout

```text
link-steady/
├── main.go                    # Tunnel core (both client and Linux relay server)
├── main_test.go               # Unit tests for dedup window, path expiry, and framing
├── device_windows.go          # Windows Wintun adapter & multi-NIC socket binding
├── device_linux.go            # Linux /dev/net/tun backend
├── desktop/                   # Windows local monitoring workbench (Go + embedded web UI)
├── docs/assets/               # Desktop workbench preview screenshots
├── scripts/
│   ├── windows/               # Route policy, startup, WFP auto-discovery, cleanup, verification
│   └── linux/                 # systemd unit, TUN + nftables setup, controlled loss test script
├── client.example.json        # Client configuration template
└── routes.example.txt         # Destination CIDR list template
```

---

## 🚀 Quick Start

### 1. 🛠️ Build Binaries (Go 1.22+)

```bash
# Run tests
go test -v .
(cd desktop && go test -v ./...)

# Build Linux relay server (amd64)
GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o link-steady-server .

# Build Windows client & desktop workbench (amd64)
GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o link-steady-client.exe .
(cd desktop && GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -trimpath -ldflags="-s -w -H=windowsgui" -o ../link-steady-desktop.exe .)
```

### 2. 🔑 Generate a Pre-Shared Key (32-Byte Hex)

```bash
openssl rand -hex 32
```

Save the generated 64-character hex string on both sides (keep permissions restricted):
- **Linux relay**: `/etc/link-steady/linksteady.key` (`chmod 600`)
- **Windows client**: `%LOCALAPPDATA%\LinkSteady\linksteady.key`

### 3. 🐧 Deploy Linux Relay Server

Requires a Linux host with a reachable public IPv4 UDP port (default `51880`), `/dev/net/tun`, `iproute2`, and `nftables`.

```bash
sudo mkdir -p /opt/link-steady /etc/link-steady
sudo cp link-steady-server scripts/linux/network.sh scripts/linux/loss-test.sh /opt/link-steady/
sudo chmod +x /opt/link-steady/link-steady-server /opt/link-steady/network.sh /opt/link-steady/loss-test.sh
sudo cp scripts/linux/link-steady.nft /etc/link-steady/
# Place your 64-char hex PSK at /etc/link-steady/linksteady.key (chmod 600)

# Enable IPv4 forwarding
echo 'net.ipv4.ip_forward = 1' | sudo tee /etc/sysctl.d/85-link-steady.conf
sudo sysctl --system

# Install and start systemd service
sudo cp scripts/linux/link-steady.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now link-steady
sudo systemctl status link-steady
```

> 💡 Make sure your cloud firewall / security group allows inbound **UDP 51880** (or your custom `-listen` port). `network.sh` auto-detects the default IPv4 outbound interface (`WAN_IF` can override it).

### 4. 🪟 Configure & Run Windows Client

1. Download the official **Wintun** driver archive from [https://www.wintun.net/](https://www.wintun.net/) and place the `amd64` `wintun.dll` next to `link-steady-client.exe`.
2. Copy the templates in the project root:
   ```powershell
   Copy-Item client.example.json client.json
   Copy-Item routes.example.txt routes.txt
   ```
3. Edit `client.json`:
   - `remote`: Your relay `IP:PORT` (e.g., `"203.0.113.10:51880"`).
   - `wifi`: Primary adapter name from `Get-NetAdapter` (e.g., `"Wi-Fi"`).
   - `usb`: Optional secondary adapter name, `"@iphone"` for automatic iPhone USB tether detection, or `""` for single-link mode.
   - `dup_count` (`1–3`) & `stagger_ms` (`5–50`): Single-link redundancy settings.
   - `auto_learn`, `auto_apply_mode` (`"immediate"`, `"after_session"`, `"on_restart"`), and `target_process_regex`: Optional WFP 5156 automatic route discovery.
   - `conflict_adapters`: Optional list of other TUN adapter names to guard against routing conflicts.
4. Launch as Administrator:
   - **Desktop Workbench**: Run `scripts\windows\Start-Desktop.bat` (or `link-steady-desktop.exe` as Administrator).
   - **CLI Mode**: Run `scripts\windows\Start-Tunnel.bat` and press `Ctrl+C` to stop cleanly.

If a crash leaves stale routes or the virtual adapter behind, run `scripts\windows\Cleanup-Routes.ps1` as Administrator.

---

## 🧪 Controlled Packet-Loss Validation

To verify redundancy recovery under artificial packet loss:

1. On Windows (Administrator PowerShell):
   ```powershell
   .\scripts\windows\Verify-Tunnel.ps1 -DupCount 2 -StaggerMs 15
   ```
2. Wait until `%LOCALAPPDATA%\LinkSteady\verify.log` prints `WAITING_FOR_LOSS_TEST`.
3. On the Linux relay, inject `1/15` random outbound UDP loss on port `51880`:
   ```bash
   sudo /opt/link-steady/loss-test.sh 125 51880
   ```
4. Back on Windows, trigger the 100-packet probe:
   ```powershell
   New-Item -ItemType File "$env:LOCALAPPDATA\LinkSteady\loss-active" -Force
   ```
5. Compare results against `-DupCount 1` as a baseline.

---

## 🛡️ Security & Limitations

- **Single Active Session per Relay Instance**: One server process serves one active client session (`10.99.0.2`). Run separate instances on distinct ports/TUN subnets if serving multiple clients.
- **System-Wide Route Granularity**: Windows routes apply to destination IPv4 prefixes across all processes, not per-socket. Keep `routes.txt` focused on the target subnets you want stabilized.
- **Overhead & Congestion Trade-Off**: Each outer UDP packet adds 103 bytes of framing/crypto/IP/UDP headers and multiplies packet rate by `dup_count` (or 2× in dual-path mode). Redundancy helps against random/short wireless loss; avoid high duplication ratios on heavily congested links.
- **Relay Hardening**: `link-steady.nft` blocks incoming connections from the TUN device to the relay host itself, blocks forwarding to private/reserved IP ranges, restricts return traffic to `established, related`, and clamps TCP MSS to `1320`.

---

## 📄 License

- LinkSteady source code is licensed under the [MIT License](LICENSE).
- Windows runtime requires the official [Wintun](https://www.wintun.net/) DLL, which is distributed separately by WireGuard / Wintun under its own license and is not bundled in this repository.
