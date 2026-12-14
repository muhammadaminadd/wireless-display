# Wireless Display — 60 FPS Ultra-Low-Latency Wireless Second Monitor (macOS → Windows / Any Browser)

<p align="center">
  <strong>Turn any Windows PC, All-in-One, laptop, or browser into a true 60 FPS wireless extended display for your Mac over Wi-Fi or LAN.</strong>
</p>

<p align="center">
  <a href="README.md"><strong>🇺🇸 English</strong></a> · <a href="README.uz.md">🇺🇿 O'zbekcha qo'llanma</a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Platform-macOS%20%E2%86%92%20Windows%20%2F%20Web-blue?style=flat-square" alt="Platform">
  <img src="https://img.shields.io/badge/Transport-WebRTC%20UDP%20(Pion%20v4)-brightgreen?style=flat-square" alt="WebRTC UDP">
  <img src="https://img.shields.io/badge/Video-H.264%20High%20Profile%2060%20FPS-orange?style=flat-square" alt="H.264 60FPS">
  <img src="https://img.shields.io/badge/Built%20With-Swift%20%2B%20Go-informational?style=flat-square" alt="Swift and Go">
  <img src="https://img.shields.io/badge/License-MIT-green?style=flat-square" alt="MIT License">
</p>

---

## Why Wireless Display?

**Wireless Display** is a free, open-source, ultra-low-latency **wireless monitor** and **virtual extended display** solution for macOS. Instead of buying extra cables, HDMI dummy plugs, or paid software, you can stream a real hardware-accelerated virtual display from your MacBook to any Windows PC, HP All-in-One, Linux machine, or tablet on the same Wi-Fi/LAN network at a silky-smooth **1080p @ 60 FPS** (up to 4K / 120 FPS configurable).

No heavy client installation is required on the receiving screen — just open a URL in **Microsoft Edge** or **Google Chrome** and enjoy hardware-accelerated zero-latency video.

### Key Features

- **True Wireless Extended Display (`CGVirtualDisplay`)**: Creates a native virtual monitor in macOS so you can drag windows seamlessly between your MacBook and your wireless second monitor (or use `-mirror` to mirror your primary screen).
- **Hardware-Accelerated Encoding (`VideoToolbox`)**: Uses Apple Silicon / macOS GPU H.264 **High Profile + CABAC** with B-frames disabled and real-time 0-latency mode (default `30 Mbps`, configurable up to `60 Mbps`).
- **VSync-Locked Capture (`ScreenCaptureKit`)**: Captures crisp **NV12 Full-Range BT.709** frames locked to 60 Hz with minimal CPU overhead.
- **WebRTC UDP Streaming (`Pion WebRTC v4`)**: Eliminates TCP head-of-line blocking with RTP H.264 over UDP, **NACK** packet recovery (~3 ms), **RTCP PLI/FIR** instant keyframe recovery, and the **0 ms Playout-Delay RTP Header Extension**.
- **Zero-Config Browser Receiver**: Built-in WebRTC player with `playoutDelayHint = 0`, `jitterBufferTarget = 0`, Screen Wake Lock (prevents display sleep), auto-hiding cursor, auto-reconnect, and a live telemetry HUD.
- **1-Click Windows Kiosk Mode**: Launch straight into borderless fullscreen monitor mode with a single Desktop shortcut.

---

## Architecture

```mermaid
flowchart LR
    A["macOS CGVirtualDisplay<br/>(1920x1080 @ 60Hz)"] --> B["ScreenCaptureKit<br/>(NV12 VSync 60Hz)"]
    B --> C["Apple VideoToolbox<br/>(H.264 High Profile, 0-latency)"]
    C -->|"Binary Pipe (stdout)"| D["Go WebRTC Hub<br/>(Pion WebRTC v4 UDP + NACK)"]
    D -->|"5GHz Wi-Fi / LAN (UDP/RTP)"| E["Windows Edge / Chrome<br/>(Direct D3D11 Hardware Overlay)"]
```

| Component | Path | Technology | Role |
| :--- | :--- | :--- | :--- |
| **Mac Capture Engine** | [`mac-sender/capture.swift`](mac-sender/capture.swift) | Swift, `CGVirtualDisplay`, `ScreenCaptureKit`, `VideoToolbox` | Creates virtual monitor, captures 60 Hz frames, encodes H.264 on GPU |
| **WebRTC UDP Hub** | [`mac-sender/hub/main.go`](mac-sender/hub/main.go) | Go 1.24, Pion WebRTC v4 | Packetizes Annex-B H.264 into RTP/UDP, serves HTTP signaling & zero-latency web player |
| **Windows Standalone Client** | [`win-monitor/`](win-monitor/) | Go 1.24 (Win32) | Optional native Windows receiver binary (`hp-monitor.exe`) |

---

## Requirements

### Host (Sender — macOS)
- **macOS 13.0 (Ventura) or newer** (macOS 14+ Sonoma / Apple Silicon recommended for fastest encoding)
- **Xcode Command Line Tools** (`xcode-select --install`) for `swiftc`
- **Go 1.24+** (`brew install go`)

### Receiver (Second Monitor — Windows / Linux / macOS / Tablet)
- **Microsoft Edge** or **Google Chrome** (hardware video decoding enabled)
- Same local network (**5 GHz Wi-Fi** or **Ethernet LAN** strongly recommended for 30 Mbps @ 60 FPS)

---

## Quick Start

### Option A: Homebrew (recommended)

```bash
brew install muhammadaminadd/tap/wireless-display
wireless-display
```

### Option B: Download Prebuilt (no Xcode or Go needed)

Universal binary for **Apple Silicon and Intel Macs** (macOS 13+):

```bash
curl -L -o wireless-display.zip https://github.com/muhammadaminadd/wireless-display/releases/latest/download/wireless-display-macos-universal.zip
unzip wireless-display.zip && cd wireless-display
xattr -dr com.apple.quarantine .   # allow the unsigned binaries to run
./mac-sender
```

Then continue from step 3 below. Windows native client: [`hp-monitor.exe`](https://github.com/muhammadaminadd/wireless-display/releases/latest/download/hp-monitor.exe) (optional, the browser player works without it).

### Option C: Build from Source

### 1. Clone & Start on macOS (Zero-Config)

```bash
git clone https://github.com/MuhammadAminAD/wireless-display.git
cd wireless-display
./start.sh
```

`./start.sh` automatically compiles on the first run and starts the server with the optimal defaults (**1920×1080 @ 60 FPS, 30 Mbps H.264 High Profile, 0-latency WebRTC UDP, Extended Virtual Monitor**) — no extra CLI flags needed!

*(To build manually without starting, run `./build.sh`, then launch `./dist/mac-sender` directly.)*

> **First-time Permission:** macOS will ask for **Screen Recording** permission. Go to:
> **System Settings → Privacy & Security → Screen Recording** and enable your Terminal app, then restart `./start.sh`.

Once started, you will see your local URL in the terminal:
```text
==================================================================
  HP Monitor — WebRTC UDP 60 FPS High-Profile CABAC Server (v5)
==================================================================
HP All-in-One Edge/Chrome da oching:
  >>>  http://192.168.x.x:48902  <<<
```

### 3. Open on Your Second Monitor (Windows / Any Device)

Open **Microsoft Edge** or **Google Chrome** on your Windows PC and navigate to the printed URL:

```text
http://<MacBook-IP>:48902
```

Click anywhere on the screen (or press `F` / `F11`) to enter **Fullscreen Mode**.

### 4. Arrange Displays on macOS

Open **System Settings → Displays** on your MacBook to position the virtual display (**Left / Right / Top / Bottom**) relative to your MacBook screen.

---

## 1-Click Fullscreen "Monitor App" Shortcut (Windows)

Turn the browser player into a dedicated 1-click wireless monitor app on your Windows Desktop:

1. Right-click on the Windows Desktop → **New → Shortcut**
2. Paste the following target (replace `<MacBook-IP>` with your Mac's local IP):
   ```cmd
   msedge.exe --kiosk http://<MacBook-IP>:48902 --edge-kiosk-type=fullscreen
   ```
3. Name it **Wireless Monitor** and click **Finish**.

Double-clicking the shortcut immediately opens a borderless 60 FPS fullscreen monitor. Press `Alt + F4` to exit.

---

## CLI Configuration

You can customize resolution, frame rate, bitrate, port, and mirror mode via flags on `./dist/mac-sender`:

| Flag | Default | Range / Description |
| :--- | :--- | :--- |
| `-width` | `1920` | Virtual monitor width in pixels (`640` – `3840`) |
| `-height` | `1080` | Virtual monitor height in pixels (`480` – `2160`) |
| `-fps` | `60` | Target frame rate (`15` – `120`) |
| `-bitrate` | `30000000` | H.264 video bitrate in bps (`2000000` – `60000000`, default 30 Mbps) |
| `-http-port` | `48902` | HTTP port for signaling and web player |
| `-mirror` | `false` | Mirror main MacBook display instead of creating a virtual extended display |

### Examples

```bash
# Lower bandwidth for older Wi-Fi (15 Mbps, 1080p 60 FPS)
./dist/mac-sender -bitrate 15000000

# 2K / 1440p @ 60 FPS over fast 5GHz Wi-Fi or Ethernet
./dist/mac-sender -width 2560 -height 1440 -fps 60 -bitrate 45000000

# Mirror primary MacBook screen instead of extending
./dist/mac-sender -mirror
```

---

## Player Keyboard Shortcuts

| Key | Action |
| :--- | :--- |
| `Click` / `F` / `F11` | Toggle Fullscreen mode & keep screen awake |
| `I` | Show / hide live telemetry HUD (FPS, Mbps, Decode ms, Jitter, GPU decoder) |
| `K` | Request an instant H.264 Keyframe (IDR) |
| `R` | Reconnect WebRTC UDP session |
| `Alt + F4` | Exit Windows Kiosk mode |

---

## Troubleshooting

- **Black screen or permission error on macOS**: Make sure your Terminal (Terminal.app, iTerm2, Warp, VS Code, etc.) has permission under `System Settings → Privacy & Security → Screen Recording`, then quit and relaunch the terminal.
- **Cannot connect from Windows**:
  - Verify both devices are on the **same Wi-Fi / LAN subnet** (disable AP isolation on your router if enabled).
  - Allow incoming connections for `mac-sender` in macOS Firewall (`System Settings → Network → Firewall`).
- **Stuttering or frame drops on Wi-Fi**:
  - Switch both devices from 2.4 GHz to **5 GHz Wi-Fi** (or use Ethernet).
  - Lower bitrate: `./dist/mac-sender -bitrate 12000000` or `-bitrate 20000000`.
  - Ensure **Hardware Acceleration** is enabled in Edge/Chrome (`edge://settings/system` or `chrome://settings/system`).

---

## Contributing

Contributions, issues, and feature requests are welcome! Feel free to open an issue or submit a Pull Request.

## License

This project is open source and licensed under the [MIT License](LICENSE).
