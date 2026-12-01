# Quick Charge (QC) — shell 版

ColorOS / RealmeUI 的温控与充电策略改写模块。纯 shell，安装即用，不编译、不带二进制。

> C 版见独立仓库 [QuickCharge-C](https://github.com/XiaohaoQvQ/QuickCharge-C)，功能等价，可随时互换。

- 当前版本：`3.2.6`（`versionCode 3020601`）；C 版仍是 `3.1.18-c`
- 模块 ID：`quickcharge` · 数据目录：`/data/adb/quickcharge`
- 适用：Magisk / KernelSU / APatch；高通、联发科、欧加真

---

## 1. 它做三件事

| 链路 | 做法 | 生效时机 | 恢复 |
|---|---|---|---|
| 配置改写 | 改写 `/vendor/etc` 下温控 XML、充电曲线的副本，bind mount 覆盖 | 开机早期，挂上即定 | `umount` |
| 温度伪装 | 守护写 `thermal_zone*/emul_temp`、`/proc/shell-temp`；无节点的温区用假文件覆盖 `temp` | `boot_completed` 之后 | 卸载即还原 |
| 公有快充提流 | 识别到 **UFCS / PPS** 就接管协议侧电流票，按电池电压闭环 | 亮屏充电时自动 | 拔线、换协议、超温 |

前两条互不依赖。第三条只在 UFCS / PPS 下动作，VOOC、PD 一律不写。

---

## 2. 快速开始

```sh
A=/data/adb/modules/quickcharge/action.sh
sh $A check         # 这台机器能用哪些功能，一次采样给结论
sh $A status        # 当前状态
sh $A temp charge   # 仅充电时伪装（默认）
sh $A temp off      # 完全关掉
```

装完在管理器里点「操作」进交互菜单，或用 WebUI。改完参数执行 `sh $A restart`。

---

## 3. 公有快充提流（UFCS / PPS）

**不需要开关。** 守护每 2 秒判一次协议，识别到 UFCS 或 PPS 且正在亮屏充电就接管，
写 `/proc/oplus-votable/<协议>_CURR/{force_val, force_active}`，绕过内核的最小值仲裁。

控制律是比例调节：离目标电压越远动得越多，贴住目标不动。

| 条件 | 动作 |
|---|---|
| 电池电压低于目标 80mV 以上 | 加流，单拍最多 +400mA |
| 高于目标 | 减流，单拍最多 −800mA |
| 落在 ±80mV 内 | 不动（死区，避免锯齿） |
| 电池温度 ≥ 熔断线（默认 42℃） | 立即交还，冷却 5 分钟 |
| 协议变了 / 拔线 / 系统收回 `force_active` | 立即交还，原票值写回 |

只在**亮屏**时接管：息屏系统本来就给满，插一脚反而提前收流。接管期间电池侧 FCC
回写（[docs/BRIGHT-SCREEN.md](docs/BRIGHT-SCREEN.md)）自动让位，避免两道闸互相压。

参数：

```sh
sh $A ufcs off          # 应急关闭（默认开）
sh $A ufcs mv 4400      # 目标电池电压 mV，4000~4600
sh $A ufcs t 42         # 熔断温度 ℃，36~60
```

> 节点语义来自真机实测，算法为本项目自研；未使用 oplus-votable 的代码，
> 仅参考其公开的节点行为。

---

## 4. 三种温度模式

| 模式 | 行为 | 适合 |
|---|---|---|
| `off` | 不伪装，只保留配置改写 | 验证配置改写是否生效 |
| `charge` | 仅插电时伪装，拔电还原 | 默认，日常 |
| `static` | 一直伪装到 `shell_temp` | 游戏、长时间高负载 |

伪装时上报**恒定值**：不跟真实温度走、不设温度墙、不设熔断线、不按电量退出。
`shell_temp` 最低 20℃——再低不少平台把 NTC 判成开路，反而锁 5V/500mA。

---

## 5. 参数

全部在 `/data/adb/quickcharge/state.conf`，纯 `key=value`。

| 参数 | 默认 | 范围 | 说明 |
|---|---|---|---|
| `temp_mode` | `charge` | off / charge / static | 温度模式 |
| `shell_temp` | `30` | 20 到 33 | 伪装温度 |
| `core_temp` | `off` | off / 20 到 100 | CPU / GPU / DDR 固定伪装 |
| `noncore_temp` | `off` | off / 20 到 100 | 其它温区固定伪装 |
| `hz` | `off` | 60 到 185 / off | 刷新率 |
| `tick` | `15` | 5 到 300 | 守护轮询间隔（秒） |
| `log_level` | `1` | 0 到 4 | 0 只留 E / 1 事件 / 2 +快照 / 3 逐轮 / 4 调试 |
| `chg_unlock` | `0` | 0 / 1 | 充电阶梯解锁：HAL 节点写 0 |
| `curve_offset` | `120` | 0 到 300 | 充电曲线偏移，0.1℃ 单位 |
| `power_scale` | `100` | 50 到 200 | 电流读数校准 % |
| `cells_mode` | `auto` | auto / 1 / 2 | 电芯数 |
| `overrides_off` | `0` | 0 / 1 | 1 = 关闭配置改写 |
| `overrides_manual` | `0` | 0 / 1 | 你动过开关的标记，升级时按它判断 |
| `ufcs_auto` | `1` | 0 / 1 | UFCS / PPS 自动提流 |
| `ufcs_mv` | `4400` | 4000 到 4600 | 目标电池电压 mV |
| `ufcs_t` | `42` | 36 到 60 | 提流熔断温度 ℃ |

---

## 6. 命令

```sh
A=/data/adb/modules/quickcharge/action.sh
```

| 命令 | 作用 |
|---|---|
| `check` | 适配检查：平台、协议、提流、温区、覆盖层 |
| `status` / `probe` / `zones` | 状态、完整探测、温区全表 |
| `temp <off\|static\|charge> [℃]` | 温度模式 |
| `base <20-33>` | 只改伪装温度，不切模式 |
| `core` / `noncore` / `batt <值\|off>` | 分区温度伪装 |
| `hz <60-185\|off> [soft\|hard]` | 刷新率 |
| `unlock <on\|off>` | 解除充电阶梯限流 |
| `ufcs <on\|off>` / `ufcs mv` / `ufcs t` | 公有快充提流 |
| `level <0-4>` / `logs` | 日志级别与查看 |
| `mount` / `umount` / `rebuild` | 覆盖层 |
| `restart` / `reset` / `menu` | 重启守护、恢复初值、交互菜单 |

---

## 7. 已知限制

- **`cool_down` 只读不写**：写它会让驱动重选档、重走协商，实测 33W 直接掉到 2W。
- **VOOC / PD 不参与提流**：投票节点只在 UFCS / PPS 握手后存在，私有协议没有这个入口。
- **配置改写依赖机型**：XML 结构没适配的机器退化为「只做温度伪装」，`check` 会写 B / C。
- **覆盖层可能挂不上**：Hybrid Mount / NoMount 下偶发，守护退避重试，日志里有记录。

---

## 8. 目录结构

```
quickcharge/
├── module.prop / customize.sh / post-fs-data.sh / service.sh / uninstall.sh
├── action.sh             控制入口：CLI 与交互菜单，642 行
├── webroot/index.html    WebUI
├── lib/                  合计 5628 行
│   ├── qc.sh             聚合入口
│   ├── core/             util / log / state
│   ├── plat/             probe / zones / shell
│   ├── cfg/              transform / mount
│   ├── feat/             scr / hz / charge / ufcs
│   ├── daemon/ctl.sh     守护生命周期
│   ├── thermal/spoof.sh  温度伪装
│   └── ui/report.sh      读数与报装
├── src/qcmon.c           C 版源码（2869 行，仅仓库内，不打包）
└── tests/                单测、回归、仿真、C 冒烟、preflight
```

---

## 9. 开发与测试

```sh
sh tests/tdd.sh quick     # 3 秒：改代码时用
sh tests/tdd.sh affected  # 按 git diff 挑套件
sh tests/tdd.sh full      # 全量
sh tests/preflight.sh --full --self
```

改代码先写失败用例（`sh tests/tdd.sh red`），再改实现（`green`），细节见
[docs/TDD.md](docs/TDD.md)。

设计细节见 [docs/TECH.md](docs/TECH.md)，ColorOS 降流链路见
[docs/COLOROS-CHARGING.md](docs/COLOROS-CHARGING.md)。

---

## 10. 卸载

```sh
sh /data/adb/modules/quickcharge/uninstall.sh
```

停守护、卸覆盖层、`emul_temp` 归零、按备份还原被改写的文件、清数据目录。

---

## 11. 发行

`update.json` 指向 latest release，管理器自动读：

```json
{
  "version": "3.2.6",
  "versionCode": 3020601,
  "zipUrl": "https://github.com/XiaohaoQvQ/QuickCharge/releases/download/v3.2.6/QuickCharge-v3.2.6.zip"
}
```
