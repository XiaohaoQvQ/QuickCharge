# Quick Charge

[简体中文](./README.md) · **English** · [한국어](./README.ko.md) · [日本語](./README.ja.md)

Battery monitoring, charging controls, thermal settings and refresh-rate management for **rooted ColorOS and realme UI devices**. Compare power trends, reported temperatures and module status in one dashboard.

**[Download ↗](https://github.com/XiaohaoQvQ/QuickCharge/releases/latest)** · [Release notes](./RELEASE.md#en) · [Report an issue](https://github.com/XiaohaoQvQ/QuickCharge/issues)

> [!WARNING]
> This is not a read-only monitor. It can change thermal and charging limits. Reported temperatures may be lower than actual temperatures. If the device gets unusually hot, stop charging, disable the module and reboot.

## Getting started

1. Back up your settings. Download `QuickCharge-v<version>.zip` from Releases, not the GitHub source archive.
2. Install the ZIP with **KernelSU, Magisk or APatch** and reboot. Open the module panel if your manager supports WebUI.
3. Check daemon and configuration status on Home. Fresh installs default to charging-only mode. After an upgrade, check the current settings in the panel.

Tap the orange value beside a slider for numeric input. Range and step are checked before submission.

## Home · Monitoring and controls

| Feature | What it does |
| --- | --- |
| **Status** | Compare sensor readings with the temperature reported to Android. Check configuration mounts and daemon status. |
| **Battery** | View current, power, temperature, charge level and sample time. The graph estimates battery-side power, not charger output. |
| **Thermal mode** | Choose always on, charging only or off. Off does not uninstall the module. Configuration overlays have a separate switch. |
| **Reported temperature** | Changes the device-surface temperature reported to Android. It does not physically cool the device. |
| **UFCS / PPS** | Adjusts requested current on supported protocols. A separate temperature cutoff stops intervention. Unplugging returns control to the system. |
| **Advanced thermal controls** | Battery NTC and CPU readings can be overridden separately. The everyday battery cutoff ends the battery override independently of the charging-mode cutoff. |
| **Refresh rate** | View and select a supported display mode. Hard lock limits content-based switching and may increase battery use. |
| **Actions** | Refresh rereads the panel, remount reapplies overlays, and restart relaunches the daemon without rebooting Android. |

## Advanced · Charging and hardware

| Feature | What it does |
| --- | --- |
| **Sampling** | Sample every 1, 3 or 5 seconds (default 3) across tabs. Home shows cached readings. Sampling pauses in the background. |
| **Voltage guard** | Monitors per-cell voltage to withdraw charging requests. A latched guard clears on unplug. It is not a substitute for hardware protection. |
| **Charging cutoff** | In charging-only mode, reaching this battery temperature ends the temperature override. It does not stop charging. |
| **Screen-on throttling** | Attempts to counter current reductions when the screen is on, then checks the result. Driver behavior varies and changes may be rolled back. |
| **Boost and fixed current** | Auto mode tests current steps and checks the result. Fixed mode requests a specific current. The device determines actual current. |
| **Stepped limits** | Separately changes vendor current limits. This switch has no automatic temperature rollback and may increase heat. |
| **UFCS target voltage** | Battery-side voltage reference for current adjustment, not the voltage at the charger output. |
| **Calibration and cells** | Scale displayed readings and choose automatic, single-cell or dual-cell calculations. Scaling does not increase actual charging power. |
| **Other thermal zones** | Controls reported readings for additional sensors. Available zones depend on the firmware. |
| **Overlays and reset** | Mounts modified configuration copies. Turning overlays off does not disable temperature overrides. Reset clears module settings; reboot afterwards. |

## Settings · Appearance and updates

| Feature | What it does |
| --- | --- |
| **Theme and wallpaper** | Follow the system or choose light or dark. Pick an image, adjust its intensity or restore the default. |
| **Glass navigation** | Tap or drag across three tabs. Refraction and moving highlights depend on WebView and sensor support. |
| **Diagnostics** | Toggle logs in Settings. Preview and share a report, or save it to `Download/QuickCharge`. Check for private details before sharing. |
| **About and updates** | The manager checks for updates. Open About for the version, author, community and repository. |
| **Optional support** | Settings → About → Optional support. WeChat Pay and Alipay codes appear only on request. All features remain available without a contribution. |

## Troubleshooting and rollback

Support varies by device, firmware and charging protocol. Without WebUI, run these queries in a root shell. Include the model, OS version and redacted logs in reports. **To stop all module features**, disable or remove it in your manager and reboot.

```sh
cd /data/adb/modules/quickcharge || exit 1
sh action.sh status  # Status
sh action.sh check   # Compatibility
sh action.sh power   # Live reading
sh action.sh help    # All commands
```

[Screen on](./docs/BRIGHT-SCREEN.md#en) · [Charging data](./docs/COLOROS-CHARGING.md#en) · [Architecture](./docs/TECH.md#en) · [Tests](./docs/TDD.md#en) · [Publishing](./docs/RELEASE.md#en)


---

## License

[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-red.svg)](LICENSE)

**MITNC-1.0 (MIT + No Claude License)**, full text in [`LICENSE`](LICENSE).

MIT-style freedom for everyone: use, copy, modify, merge, publish, distribute, sublicense, and sell. Excluded are Anthropic, PBC, its affiliates, personnel acting on its behalf, and products, crawlers, and training/evaluation pipelines operated by it, including Claude, Claude Code, and ClaudeBot. See Section 2 of the license for details.
