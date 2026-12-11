# Quick Charge (QC) — shell 版

ColorOS / RealmeUI 的温控与充电策略改写模块。纯 shell，安装即用，不编译、不带二进制。

> C 版见独立仓库 [QuickCharge-C](https://github.com/XiaohaoQvQ/QuickCharge-C)，功能等价，可随时互换。

- 模块 ID：`quickcharge` · 数据目录：`/data/adb/quickcharge`
- 适用：Magisk / KernelSU / APatch；高通、联发科、欧加真

---

## 1. 它做四件事

| 链路 | 做法 | 生效时机 | 恢复 |
|---|---|---|---|
| 配置改写 | 改写 `/vendor/etc` 下温控 XML、充电曲线的副本，bind mount 覆盖 | 开机早期，挂上即定 | `umount` |
| 温度伪装 | 守护写 `thermal_zone*/emul_temp`、`/proc/shell-temp`；无节点的温区用假文件覆盖 `temp` | `boot_completed` 之后 | 卸载即还原 |
| 公有快充提流 | 识别到 **UFCS / PPS** 就接管协议侧电流票，按电池电压闭环 | 亮屏充电时自动 | 拔线、换协议、超温 |
| 电压红线 | 单芯 ≥4575mV 连两拍 / ≥4610mV 单拍，撤票并还原 `cool_down` | 充电中每 2 秒 | 拔线解锁 |
| 功率助推 | 在驱动给的 FCC 上逐档加，20 秒看功率，不涨就回退 | 充电中每 2 秒 | 拔线 / `boost off` |

前两条互不依赖。第三条只在 UFCS / PPS 下动作，VOOC、PD 一律不写。
第四条不挑协议，只看电池电压：过压比过热更不可逆，所以它不做任何"再试一次"的优化，
触发就退出全部干预、把控制权交还原厂，并锁存到拔线为止。宁可不快，不能过充。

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
| 落在 ±50mV 内 | 不动（死区，避免锯齿） |
| 低于目标 50mV 以上 | 加流，每 1mV 加 0.25mA，单拍最多 +200mA |
| 高于目标 50mV 以上 | 减流，每 1mV 减 10mA，单拍最多 −3000mA |
| 高于目标 120mV | 票值直接压到 1500mA（不等比例调节） |
| 逼近电压红线（`ovp_mv−35`） | 主动交还 + 冷却 60 秒，不锁存到拔线 |
| 电池温度 ≥ 熔断线（默认 46℃） | 立即交还，冷却 5 分钟 |
| 协议变了 / 拔线 / 系统收回 `force_active` | 立即交还，原票值写回 |

降流比升流快 40 倍，是因为端电压 = OCV + I×R：双芯串联内阻约 50mΩ 时，
6A 光 IR 抬升就有 300mV，慢降追不上电压上涨。

接管条件（三条同时满足才会动手）：

- `force_val ≥ 800mA`（系统已有强制票），或 `effective < 3000mA`（额度被 voter 压着）
- 电量 < 70%
- 亮屏

只在**亮屏**时接管：息屏系统本来就给满，插一脚反而提前收流。接管期间电池侧 FCC
回写（[docs/BRIGHT-SCREEN.md](docs/BRIGHT-SCREEN.md)）自动让位，避免两道闸互相压。

参数：

```sh
sh $A ufcs off          # 应急关闭（默认开）
sh $A ufcs mv 4400      # 目标电池电压 mV，4000~4600
sh $A ufcs t 46         # 熔断温度 ℃；默认 46，0=无上限，36~100
```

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
| `log_level` | `2` | `0` 或 `2` | `0` 只留错误 / `2` 详细（默认，含充电快照） |
| `chg_unlock` | `0` | 0 / 1 | 充电阶梯解锁：HAL 节点写 0 |
| `curve_offset` | `120` | 0 到 300 | 充电曲线偏移，0.1℃ 单位 |
| `power_scale` | `100` | 50 到 200 | 电流读数校准 % |
| `cells_mode` | `auto` | auto / 1 / 2 | 电芯数 |
| `overrides_off` | `0` | 0 / 1 | 1 = 关闭配置改写 |
| `overrides_manual` | `0` | 0 / 1 | 你动过开关的标记，升级时按它判断 |
| `ufcs_auto` | `1` | 0 / 1 | UFCS / PPS 自动提流 |
| `ufcs_mv` | `4400` | 4000 到 4600 | 目标电池电压 mV |
| `ufcs_t` | `46` | 0 或 36 到 100 | 提流熔断温度 ℃，0=无上限（UI 滑块 36~50，最右无上限） |
| `ovp_guard` | `1` | 0 / 1 | 电压红线开关 |
| `ovp_mv` | `4575` | 4300 到 4650 | 软线阈值，单芯 mV（硬线 4610 固定） |
| `boost` | `1` | 0 / 1 | 功率助推开关 |
| `boost_ma` | `0` | 0 或 2500 到 12000 | 0=自动爬坡；给了数字就固定压到该值 |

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
| `cool <on|off>` | 亮屏降流解锁（默认开；写 0 后复查，没效果自动还原） |
| `ovp <on\|off\|4300-4650>` | 电压红线（默认开；超阈值撤票交还原厂，锁存到拔线） |
| `boost <on\|off\|2500-12000>` | 功率助推（默认开；逐档加 FCC，不涨就回退） |
| `level <on|off>` / `logs` | 诊断日志开关与查看 |
| `mount` / `umount` / `rebuild` | 覆盖层 |
| `restart` / `reset` / `menu` | 重启守护、恢复初值、交互菜单 |

---

## 7. 已知限制

- **`cool_down` 默认解锁**：写 0 能让被压在 6~9W 的机器立刻满速，但个别机型写入会触发重选档、
  重走协商。所以只在「确实被降流」（电流 <2.5A、功率 <15W、电池 <45℃）时才写，20 秒后功率没
  起来就还原原值并在本次开机内停手；`cool off` 可关闭。
- **VOOC / PD 不参与提流**：投票节点只在 UFCS / PPS 握手后存在，私有协议没有这个入口。
- **配置改写依赖机型**：XML 结构没适配的机器退化为「只做温度伪装」，`check` 会写 B / C。
- **覆盖层可能挂不上**：Hybrid Mount / NoMount 下偶发，守护退避重试，日志里有记录。

---

## 8. 目录结构

```
quickcharge/
├── module.prop / customize.sh / post-fs-data.sh / service.sh / uninstall.sh
├── action.sh             控制入口：CLI 与交互菜单，775 行
├── webroot/index.html    WebUI
├── lib/                  合计 6747 行
│   ├── qc.sh             聚合入口
│   ├── core/             util / log / state
│   ├── plat/             probe / zones / shell
│   ├── cfg/              transform / mount
│   ├── feat/             scr / hz / charge / ufcs
│   ├── daemon/ctl.sh     守护生命周期
│   ├── thermal/spoof.sh  温度伪装
│   └── ui/report.sh      读数与报装
├── src/qcmon.c           C 版源码（8554 行，仅仓库内，不打包）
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
[docs/COLOROS-CHARGING.md](docs/COLOROS-CHARGING.md)。发版流程与版号/tag/release
标题的对应关系见 [docs/RELEASE.md](docs/RELEASE.md)（release 标题统一为
`Quick Charge v<版号>`，两仓同发）。
