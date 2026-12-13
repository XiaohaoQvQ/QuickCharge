# Quick Charge · 3.2.87

[简体中文](#zh) · [English](#en) · [한국어](#ko) · [日本語](#ja)

<a id="zh"></a>

## 简体中文

适用于已 Root 的 ColorOS / realme UI 设备。通过 WebUI 查看电池功率、温度和充电状态，并管理充电、温控和刷新率策略。不同机型支持的功能不同。

1. 备份当前配置，从下方 Releases 下载模块 ZIP，不要用源码包。
2. 用 KernelSU、Magisk 或 APatch 安装并重启。管理器支持 WebUI 时可直接打开面板。
3. 如需回退，在管理器中停用或移除模块并重启。

**注意：** 模块会修改系统策略，不是纯监测工具。显示的温度可能经过改写。异常发热时立即停止充电，停用模块并重启。

<a id="en"></a>

## English

For rooted ColorOS / realme UI devices. View battery power, temperature and charging status, and manage charging, thermal and refresh-rate settings. Support varies by device.

1. Back up your settings. Download the module ZIP from Releases below, not the source archive.
2. Install with KernelSU, Magisk or APatch and reboot. Open the WebUI if your manager supports it.
3. To roll back, disable or remove the module in your manager and reboot.

**Caution:** This module changes system policies. Displayed temperatures may be altered. If the device gets unusually hot, stop charging, disable the module and reboot.

<a id="ko"></a>

## 한국어

루팅된 ColorOS / realme UI 기기용 모듈입니다. 배터리 전력, 온도, 충전 상태를 확인하고 충전, 온도 제어 및 화면 주사율 설정을 관리합니다. 지원 기능은 기기마다 다릅니다.

1. 설정을 백업하고 아래 Releases에서 소스 코드가 아닌 모듈 ZIP을 받으세요.
2. KernelSU, Magisk 또는 APatch로 설치한 뒤 재부팅하세요. 관리자가 지원하면 WebUI를 여세요.
3. 되돌리려면 관리자에서 모듈을 비활성화하거나 삭제한 뒤 재부팅하세요.

**주의:** 시스템 정책을 변경하며 표시 온도가 실제와 다를 수 있습니다. 기기가 비정상적으로 뜨거워지면 즉시 충전을 중단하고 모듈을 비활성화한 뒤 재부팅하세요.

<a id="ja"></a>

## 日本語

Root 化した ColorOS / realme UI 端末向けのモジュールです。バッテリーの電力、温度、充電状態を確認し、充電・温度制御・リフレッシュレートの設定を管理できます。対応機能は機種によって異なります。

1. 設定をバックアップし、下の Releases からソースコードではなくモジュール ZIP を入手します。
2. KernelSU、Magisk または APatch でインストールし、再起動します。対応する管理アプリから WebUI を開けます。
3. 元に戻すには、管理アプリでモジュールを無効化または削除し、再起動します。

**注意：** システムの制御設定を変更するため、表示温度が実際と異なる場合があります。異常に発熱したら直ちに充電を中止し、モジュールを無効化して再起動してください。

## Links

[Releases](https://github.com/XiaohaoQvQ/QuickCharge/releases) · [3.2.87](RELEASE.md) · [ColorOS](docs/COLOROS-CHARGING.md) · [Screen on](docs/BRIGHT-SCREEN.md) · [Architecture](docs/TECH.md) · [Tests](docs/TDD.md) · [Publishing](docs/RELEASE.md)

`quickcharge` · Shell · `sh tests/tdd.sh quick` (isolated test environment only)

<details>
<summary>开发参考 · Developer notes · 개발 정보 · 開発情報</summary>

| Key | Default (°C) |
|---|---:|
| `shell_temp` | `30` |

- `lib/` 合计 · 6835
- `action.sh` 控制入口 · 849
- `src/qcmon.c` C 版源码 · 8554

</details>
