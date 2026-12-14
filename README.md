# MacStatsWidget

A lightweight, native macOS desktop hardware monitor for **Apple Silicon**, written in Swift & SwiftUI — no Xcode project, no third-party dependencies, and **no `sudo` required**.

![macOS](https://img.shields.io/badge/macOS-13.0%2B-black?logo=apple)
![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-M1%2FM2%2FM3%2FM4-blue)
![Swift](https://img.shields.io/badge/Swift-6-orange?logo=swift)
![License](https://img.shields.io/badge/License-MIT-green)

## Why MacStatsWidget?

- **Desktop-level widget:** Sits cleanly on the wallpaper layer (below normal windows, hidden from Dock and `Cmd+Tab`, visible across all Spaces), with an optional **Always on Top** toggle.
- **No `sudo` thermal sensors:** Reads Apple Silicon CPU core (`pACC`/`eACC`), GPU (`GPU MTR`), SSD (`NAND`), and battery temperatures directly via `IOHIDEventSystemClient`.
- **Negligible footprint:** ~20 MB memory, ~0.2% average CPU, zero Electron/web runtime overhead.
- **Low Power Mode aware:** Automatically slows polling from `2s` to `5s` and disables bar animations when macOS Low Power Mode is enabled.
- **Calm, glanceable UI:** Muted sage-green when healthy, warm amber/red only when load or temperature needs attention, with hover tooltips explaining exact thresholds.

## Metrics Monitored

| Subsystem | Metrics | Source |
|---|---|---|
| **CPU** | Total utilization (`%`), P/E core topology, core temperature (`°C`) | `host_processor_info` + `IOHIDEventSystemClient` |
| **GPU** | Device utilization (`%`), allocated VRAM (`MB`), GPU die temp (`°C`) | `IOAccelerator` + `IOHIDEventSystemClient` |
| **Memory** | Active + Wired + Compressed (`GB` & `%`), Swap usage (`GB`) | `host_statistics64` + `vm.swapusage` |
| **Fan** | Active fan speed (`RPM` & `%` of max; hidden on fanless Macs) | `AppleSMC` (`IOServiceOpen`) |
| **Storage** | Read / Write throughput (`MB/s`), SSD NAND temperature (`°C`) | `IOBlockStorageDriver` + `IOHIDEventSystemClient` |
| **Network** | Download / Upload throughput (`KB/s` / `MB/s`) on physical interfaces | `getifaddrs` (`if_data`) |
| **Battery** | Charge (`%`), power source (`AC` / `Battery` / `Charging`), battery temp (`°C`) | `IOPowerSources` + `IOHIDEventSystemClient` |

## Thresholds

| Metric | Normal (Green) | Elevated (Amber) | Critical (Red) |
|---|---|---|---|
| **CPU / GPU / RAM Load** | `< 75%` | `75–89%` | `≥ 90%` |
| **CPU Temperature** | `< 80°C` | `80–94°C` | `≥ 95°C` |
| **GPU Temperature** | `< 70°C` | `70–84°C` | `≥ 85°C` |
| **SSD Temperature** | `< 63°C` | `63–72°C` | `≥ 73°C` |
| **Battery Temperature** | `< 38°C` | `38–44°C` | `≥ 45°C` |
| **Swap Usage** | `< 1.5 GB` | `1.5–3.9 GB` | `≥ 4.0 GB` |
| **Fan Speed** | `< 60%` | `60–84%` | `≥ 85%` |

## Quick Start

### Requirements
- macOS 13.0+ on Apple Silicon (M1 / M2 / M3 / M4)
- Xcode Command Line Tools (`xcode-select --install`)

### Build & Run

```bash
git clone https://github.com/AtlasShd/MacStatsWidget.git
cd MacStatsWidget
make run
```

This compiles `MacStatsWidget.app`, signs it ad-hoc, installs it to `/Applications/MacStatsWidget.app`, and launches it.

### Other Make Targets

```bash
make build      # Compile build/MacStatsWidget.app only
make install    # Install to /Applications/MacStatsWidget.app
make uninstall  # Quit and remove /Applications/MacStatsWidget.app
make clean      # Remove build artifacts
```

## Controls

- **Drag anywhere** on the widget to reposition it (saved across restarts; auto-recovers if an external monitor is disconnected).
- **Menu Bar icon (`cpu`)** provides:
  - **Show Widget** — toggle visibility
  - **Always on Top** — float above windows or pin to desktop
  - **Screen Position** — snap to any corner
  - **Launch at Login** — native `SMAppService` integration
  - **Quit**

## Project Structure

```text
MacStatsWidget/
├── Makefile
├── LICENSE
├── README.md
├── Resources/
│   └── Info.plist
└── Sources/
    └── MacStatsWidget.swift
```

## License

MIT — see [LICENSE](LICENSE).
