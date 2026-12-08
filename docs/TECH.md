# Quick Charge 设计细节

> 上手、参数、命令看 [README](../README.md)。本文只讲实现与取舍。

## 三条链路

| 链路 | 实现 | 时机 |
|---|---|---|
| 配置改写 | 改写 `/vendor/etc` 副本 → bind mount | post-fs-data |
| 温度伪装 | 写 `emul_temp` / `/proc/shell-temp`，无节点时假文件覆盖 | boot_completed 之后 |
| 公有快充提流 | 写 `/proc/oplus-votable/<协议>_CURR/` | 亮屏充电时每 2 秒 |

三条互不依赖。配置改写失败不影响其余两条，反之亦然。

## 平台判定

顺序是：厂商字段 → 型号 → `cpuinfo` 兜底。

```sh
ro.vendor.oplus.radio / ro.vendor.product.model   # 欧加真
ro.board.platform / ro.hardware                    # qcom / mtk
/proc/cpuinfo 的 Hardware 行                       # 最后兜底
```

判 `other` 不是错误，只是没有专属规则，走通用路径。

## 温区：按语义分类，不按名字匹配

温区名字各机型千差万别（`battery` / `batt` / `bms` / `pa` / `shell_front`…），
靠名字匹配必然漏。`sd_zone_scan` 先把每个 zone 归到一个**语义类**（batt / shell /
cpu / gpu / ddr / pa / charger），再做选择。

读数不可信的情况有固定模式：

| 读数 | 含义 | 处理 |
|---|---|---|
| `-40000` | 平台表示「无此传感器」 | 丢弃 |
| `2000` | 初值，未采样 | 丢弃 |
| `0` | 读失败或未就绪 | 丢弃 |

温度编码三种并存，按数量级判断：`436`（0.1℃）、`43`（℃）、`43600`（0.001℃）。

## 电流节点

MTK 与高通对电流节点的命名不同，且**单位不统一**：

| 节点 | 单位 | 说明 |
|---|---|---|
| `battery/voltage_now` | µV | 电池电压 |
| `usb/current_max` | µA | 端口能力，不是实测 |
| `battery/current_now` | µA | 电池侧实测 |
| `oplus_chg/battery/bcc_current` | **mA** | 欧加私有，名字里没有 `oplus_chg` 的也有一份 |
| `oplus_chg/battery/constant_charge_current*` | mA | 电池侧 FCC |

写节点前必须用 `_sd_curr_unit` 判单位；名字里带 `oplus_chg` 或 `bcc` 的一律是 mA，
其余按 µA。判错一次就是 1000 倍。

## 公有快充提流（UFCS / PPS）

### 节点

```
/proc/oplus-votable/UFCS_CURR/{force_val, force_active}
/proc/oplus-votable/PPS_CURR/{force_val, force_active}
```

`force_val` 是票值（mA 或 µA，按量级判），`force_active=1` 表示绕过内核的最小值仲裁。

两个节点**只在 UFCS / PPS 握手后存在**。VOOC / SuperVOOC 是充电器与充电 IC 点对点
协商，没有这个入口；PD 也没有。所以提流只对公有快充有效。

### 控制律

比例控制器：

```
err = 目标电压 − 电池电压
step = err / 2            死区 ±80mV
step 限幅 [−800, +400]   单拍最大变化
ma = clamp(ma + step, 1000, 6000)
```

为什么不用分段表：分段表在阈值附近会来回跳（跨档一次就是几百 mA 的波动），
而比例控制在恒压段自然收敛——电压贴近目标，误差变小，步进自然变小。

周期 2 秒。守护主循环仍是 `tick`（默认 15 秒），靠**睡眠切片**实现：
每次 `sleep 2` 醒一次跑 `sd_uf_tick`，片数由 `tick` 决定。

### 状态机

```
未接管 ──协议=ufcs/pps + 充电 + 亮屏 + 温度<熔断 + 未 hold──▶ 接管中
接管中 ──协议变了 / 拔线 / 超温 / force_active=0──▶ 未接管
```

- **亮屏才接管**：息屏驱动本来给满，接管反而按目标电压提前收流。
- **交还顺序固定**：先写 `force_active=0`，再写回原票值。反过来会被仲裁当场弹回。
- **超温冷却 5 分钟**：`ufcs.cool` 记时间戳，避免在熔断线边界反复接管（`ufcs_t`，默认 46℃，0=无上限）。
- **节点不可写**：写 `ufcs.hold`，本次开机不再尝试；重启模块才重试。
- **崩溃恢复**：`ufcs.lease` 记录 `协议 + 原始票值`，开机 `sd_uf_recover` 按它撤票。

### 与屏幕快充的关系

屏幕快充写的是**电池侧 FCC**，提流写的是**协议侧票**。内核在两者之间取最小值，
如果屏幕快充把 FCC 压到 1500mA，协议票写 3000 也没用。

所以 `sd_scr_tick` 开头判断 `ufcs.lease`：接管期间释放 FCC 接管并跳过，让票生效。

## 屏幕快充

亮屏掉功率的根在驱动 `fb_notifier`：

```c
case FB_BLANK_UNBLANK:
    reset_max_fcc_ma(chip, SCREEN_ON_MAX_FCC_MA, true);   // 1500~2000mA
```

与温度无关，36℃ 也照样压。两条路径：

1. 有 `ignore_screen_state` → 写 `1`，驱动不再看屏幕状态；
2. 没有 → 息屏时只**学**峰值不写节点，亮屏被压低后写回。只有低于目标 3/4 才写。

息屏绝不写：那一刻驱动正在重算 FCC，模块插一脚等于替驱动踩刹车，60W 机型会掉到 30W，
而且压住之后驱动没机会放开，基准也永远学不到真实峰值。

## 元模块挂载

| 类型 | 代表 | 做法 |
|---|---|---|
| VFS 注入 | NoMount | 规则活在 RAM，`mounts.list` 恒空，用 `nm add/del/ls/ver` |
| 挂载 | Hybrid / Magic / Mountify | 常规 bind，检查 `/proc/mounts` 与 `mountinfo` |

**不要调 `metamount.sh`**：那是 NoMount 的私有启动脚本，调它等于重启整个注入器，
会把刚起的守护打成半初始化。3.2.5 起只用 `nm ver` 做健康检查，不应答就停手。

覆盖层产物为 0 时必须当场重建（有节流），否则指纹判据会把「这次没生成」误判成
「这次已经跑过」。

补挂退避：60 → 180 → 600 秒，最多 3 次；NoMount 不应答则写 `mw.hold` 挂起本次开机。
开机 3 分钟内失败按「还没起来」处理，不记失败。

## 温度伪装

默认 `charge` 模式：插电才伪装。上报值是**恒定**的：

- 不跟真实温度走
- 不设温度墙
- 不设熔断线
- 不按电量退出

写入路径按可靠性排序：`emul_temp` > `/proc/shell-temp`（格式自适应）> bind 假 `temp`。
每次写后回读，压不住记 `no_effect`。

`cool_down` 的写回是**带条件、可回退**的：它亮屏降流的「结果」不是开关，实测写 `3→0`
会让部分机器重选档、重走协商（33W 掉到 2W）。所以只在电流 <2.5A、功率 <15W、电池 <45℃
且确实停在非 0 档时写 0；写前把原值记进 `run/cool.orig`，20 秒后功率没涨 2W 以上就写回
原值，并在 `run/cool.bad` 拉黑到下次开机。卸载与 `cool off` 都会还原。

## 安全设计

- 所有改写的原文件备份到 `backup/`，卸载逐项还原
- 写任何会让驱动重选档的节点前，先读实测值确认真的需要写
- 守护有单实例锁，重复启动直接退出
- `state.conf` 写入走锁 + 临时文件 + rename
- 协议判定每拍失效，避免长期进程停在开机结论上

## 性能

| 指标 | 数值 |
|---|---|
| 每 tick CPU（shell） | 1.3 ms |
| 每 tick CPU（C 版） | 0.14 ms |
| 常驻内存 | < 3 MB |

热路径避免 fork：`read` 是内建，`cat`/`tr` 只在初始化时用。

## 版本与 tag

两仓同一个功能版本，号只差通道后缀：

| | `module.prop` | tag | 说明 |
|---|---|---|---|
| shell | `3.2.24` | `v3.2.24` | 带 `v` |
| C | `3.2.24-c` | `3.2.24-c` | `-c` 通道不带 `v` |

`update.json` 的 `zipUrl` 必须用同一个 tag。3.2.24 发版时 tag 漏了 `v`、链接里却带着，
模块的更新检查 404 了一整天没人发现 —— 所以 `preflight` 现在直接比 tag 段，
不再只比「字符串里含版本号」。

## 已知限制

- 配置改写依赖机型：XML 结构没适配时退化为纯温度伪装，`check` 判 B / C
- VOOC / PD 无法提流，只能靠屏幕快充把 FCC 顶回去
- 覆盖层在 NoMount / Hybrid Mount 下偶发挂不上，靠退避重试兜底
- C 版与 shell 版功能同步，但真机覆盖仍需分别验证（入口是 trampoline，卸载路径不同）
