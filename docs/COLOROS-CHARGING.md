# ColorOS 充电降流的真实链路

这份文档记录 3.2.1 重建壳温控制时依据的公开资料，以及代码里每条判断对应哪一条证据。
目的是让以后改这块的人不必重新考古，也避免再出现「凭电池温度推断降流原因」这种错判。

## 一句话

**ColorOS 的亮屏降流看的是壳温，不是电池温度。** 壳温到 36℃ 就进第 6 档，功率掉到
10W 量级。只压电池温度对它无效，所以「功率只有 5-10W」在只做电池伪装的模块上会稳定复现。

## 链路

```
shell_front / shell_frame / shell_back   (PMIC 热敏电阻，加权成 shell_temp)
        │  驱动 oplus,shell-temp
        ▼
com.oplus.thermalcontrol                 (用户态，约 3 秒轮询)
        │  按壳温查 /vendor/etc/charger_cool_down.conf 的 thresholds / levels
        ▼
charger HAL (ICharger)  applyLevel(n)
        ▼
/sys/class/oplus_chg/battery/cool_down   (0=不降流，非 0=降流档位)
        ▼
oplus_wired_current_set(cool_down_icl, cool_down)   (参与 ICL/FCC 计算)
```

灭屏与亮屏不是同一套：灭屏由内核按壳温自己限流，亮屏才交给 `com.oplus.thermalcontrol`。
这解释了一个老现象——同一个 `cool_down` 值，灭屏时功率正常、亮屏时掉到 10W。

## 证据

| 结论 | 来源 |
|---|---|
| 亮屏降流由 `com.oplus.thermalcontrol` 应用 `charger_cool_down.conf` 的档位 | LineageOS `android_hardware_oplus` change 512011 commit message |
| 配置格式为 `sensors` / `thresholds` / `thresholds_clr` / `levels`，轮询 3 秒，通过 charger HAL `applyLevel` 下发 | 同上，`power/charger-cool-down.cpp` |
| 档位来自 `sys_thermal_control_config.xml` 的 charge action | LineageOS change 512010 |
| 36℃ 进第 6 档（`cool_down=6`），37℃ 为 2 档，30℃ 以下解除 | OPLUS 温控配置解析（CSDN 文库） |
| 写 `1` 到 `cool_down` = 只允许约 10W 充电 | XDA 一加 12R 讨论帖（`echo 1 > .../battery/cool_down`） |
| 壳温是 `shell_front` / `shell_frame` / `shell_back` 三路拟合，不是电池温度 | 酷安 dtbo 去温控教程；DeepWiki OPPO 内核文档（`oplus,shell-temp`） |
| `cool_down` / `cool_down_icl` 参与 `oplus_wired_current_set` | OPLUS_CHG 内核日志字段 |
| 壳温覆盖需要 `emul_temp` 与 `/proc/shell-temp` 双路径，并压制 Horae/thermal-HAL | Vehemence 模块说明（同类实现的公开描述） |

## 我们的实现

`lib/plat/shell.sh` 做了三件事：

1. **压壳温**。优先写 `thermal_zone/N/emul_temp`（内核级，HAL 也读这个值），
   其次写 `/proc/shell-temp`（oplus 私有 proc）。`/proc/shell-temp` 的格式因机型而异，
   所以第一次从文件原文反推（`idx` / `name` / `plain`），结果缓存到 `run/shell.fmt`，
   不硬编码。
2. **回读确认**。写完读三路 `temp`，最高值与目标差 ≤2℃ 才算压住。以前的实现写完就
   当生效，服务把它清掉了也发现不了——这是「明明设了 30℃ 却照样降流」的直接原因。
3. **归因**。`sd_pwr_cause` 把 `cool_down` 与壳温状态交叉，输出五种之一：

| 归因 | 含义 | 处置 |
|---|---|---|
| `spoof_off` | 温度伪装没开 | 不干预，正常 |
| `ok` | `cool_down=0` | 没被降流 |
| `low_power` | `cool_down=1` | ColorOS 的「仅 10W」开关被打开了，与温度无关 |
| `spoof_failed` | 壳温没压住且正在降流 | 伪装失效，查 `why=`（`no_node`/`write_fail`/`no_effect`） |
| `thermal` | 壳温压住了仍降流 | 来源不是壳温：电池温度、HAL 或手动档位 |

日志里长这样：

```
I [env] cool_down=6（/sys/class/oplus_chg/battery/cool_down） cause=spoof_failed shell=30/38 why=no_effect
I [chg] cool=6 cause=spoof_failed shell=30/38（亮屏降流档位，只记录不写入）
W [chg] 壳温没压住，降流是它触发的：target=30℃ 实测=38℃ reason=no_effect
```

## 为什么不直接写 cool_down=0

三个机型实测过，写它会让驱动重选档、重走协议协商：

| 机型 | 动作 | 结果 |
|---|---|---|
| PKB110 | 2→0 | 18W → 9.7W，抖到 6W |
| PKX110 | 0→1 | 32W → 9W，tech 7→14 |
| PJD110 | 3→0 | 33.6W → 2.2W，45 分钟没回到 10W 以上（vusb 8V→5.15V、imax 2A→0.5A、vooc 1→0） |

对照组：同一分钟驱动自己把 `cool_down` 清到 0，功率 31.5W 正常。**同一个值，差别只在
谁写的。** 所以正确做法是让壳温低到系统自己解除档位，而不是替它写结果。

## 接到 5-10W 反馈时怎么用

按顺序看三行：

1. `[env] shell-zone=N` —— 0 表示这台机器没有壳温节点，压不了壳温，只能靠电池路径。
2. `[env] cause=` —— `spoof_failed` 是本模块的责任，`thermal` 是别的来源，
   `low_power` 是开关。
3. `[chg] 壳温没压住` —— 带 `why=`，直接指向是节点缺失、写不进、还是写了没反应。

`why=no_effect` 且 `emul=0` = 内核没开 `CONFIG_THERMAL_EMULATION`，只能靠
`/proc/shell-temp`；两者都没有时，除了解锁温控（改 dtbo / 换内核）没有软件办法。

## 3.2.2 补充：一加 15（PMS110 / canoe）实测得到的五条

3.2.1 的链路图只讲对了一半。PMS110 的一份 5 小时日志（含 68W→15W 的完整过程）暴露了
下面五件事，都写进了代码。

### 1. `cool_down` 的触发源不是壳温

同一段日志里：`shell=30/30`（三路壳温压到 30℃，回读一致）仍在 84 秒内把 `cool_down`
从 0 推到 7；电池温度 meanwhile 35 → 36℃。壳温被压死、档位照涨，说明
`charger_cool_down.conf` 里至少还有一路 `BATT` 传感器在起作用，而我们只压了 `SHELL`。

> 结论：`charge` 模式必须同时压电池类温区，否则「壳温压住了」只是半场。

### 2. 亮屏本身不限流，`cool_down=0` 时亮屏也能 68W

20:19:02 屏幕亮着、`cool=0`，电池 17.4A / 68.5W；20:23:20 屏幕再亮，`cool=2→7`，
掉到 0 → 7.5 → 15W。所以这不是「亮屏限流开关」，而是**降流档位**。
把 `cool_down` 的输入（温度）压下去才是正解，写 `cool_down` 本身仍然不做（见上一节）。

### 3. ColorOS 15/16 的电池侧电流节点换了名字

`vooc_ctrl.rc`（ColorOS 的 init 脚本）里明确 chown 这四个：

```
/sys/class/oplus_chg/battery/bcc_current
/sys/class/oplus_chg/battery/cool_down
/sys/class/oplus_chg/battery/normal_cool_down
/sys/class/oplus_chg/battery/normal_current_now
```

AOSP 那套 `constant_charge_current*` 在一加 15 上一个都不存在，于是 10 个候选只有
`usb/current_max` 命中 → 被输入侧规则排除 → `fcc 节点=none` → 「亮屏快充：本机不支持」。
**不是机器不支持，是名字没对上。** 3.2.2 把 `bcc_current` / `bcc_max` /
`normal_current_now` 加进候选，并显式按 mA 处理（否则按 µA 写会被放大 1000 倍）。

### 4. `power_supply/usb` 在 ColorOS 16 上是空壳

日志同时出现「8.8V / 电池 17.4A / 68W」和「`vooc=0 type=USB_DCP iusb=?A imax=2.00A`」。
后者是 `power_supply/usb` 报的，前者是电池侧实测——两者不可能同时为真。真实信息在
`oplus_chg/usb/` 下。3.2.2 起输入侧读数优先走 `oplus_chg/usb`，并且当电池电流 ≥8A
仍读到 `vooc=0` 时，直接标成 `vooc=?`（读不到），不再输出自相矛盾的组合。

### 5. 亮屏快充的「正解」在内核，不在 sysfs

同一个生态里做得最完整的 OPLUS-ChargeGuard，它的「亮屏快充」是**内核辅助模块**：
hook `oplus_comm_update_led_on`，通过 `oplus_mms_publish_msg_sync` 把「屏幕已灭」
这条消息替掉，让原厂充电服务按息屏判断。也就是说 ColorOS 16 的屏幕状态是内核用
MMS 消息总线发给 HAL 的，**用户态没有 `ignore_screen_state` 这种开关**（本机也确实
没有）。所以：

- 有 `bcc_current` 这类可写节点 → 回写电流是用户态唯一可行的手段（3.2.2 已接）。
- 连可写节点都没有 → 只能上内核辅助，或者等适配；日志会写 `fcc 节点=none 候选=…`。

## 3.2.3 补充：一次判定失败，不能变成永久结论

这三个现象都长成「开机后不对，点一下又好了」，共同的形状是**某个中间结论被当成
机器的固定属性缓存下来了**。它们不在这条充电链路里，但每次都在这里被误读成
「ColorOS 又改了什么」。

| 缓存下来的结论 | 实际只是 | 3.2.3 的做法 |
|---|---|---|
| 「本次开机 post-fs-data 跑过了」 | 上一次开机 24 小时内跑过 | `phase.pfs` 记 `boot=<boot_id>`，与 `/proc/sys/kernel/random/boot_id` 比对 |
| 「NoMount 没有 reload 接口」 | 调的子命令不存在 | 逐条 `nm del` + `nm add`；`nm ls` 校验规则还在不在 |
| 「本机不支持亮屏快充」 | 曾经写某个只读节点失败过一次 | `scr.bad` 记节点、下一轮换下一个；全失败就清表重试 |

一条通用规则：**判据要能表达「这一次」，而不是「曾经有一次」**。uptime 差值、
mtime、文件存在与否，都只能回答后者；能用 boot_id、pid、回读值的地方就用它们。

## 3.2.4 补充：判空看文件，不看目录项

3.2.3 之后仍有用户看到「开机 0 挂载、模块显示需重建、点一次重挂才好」。日志里
post-fs-data 打着「执行 rebuild 重建」，但前后一条 `[override]` 都没有 —— 说明
生成被跳过了，而那句话只是文案。

原因是三种「空」用了三套判据：

| 判据 | 谁在用 | 为什么错 |
|---|---|---|
| `ls -A` 非空 | post-fs-data 的 need、build 的沿用条件 | `sd_transform` 先 `mkdir -p` 再决定跳过，失败留下的是空目录，目录项非空但一个文件都没有 |
| `find -type f \| wc -l` | 日志里的「文件数」、mount 的 total | 这才是真能挂出去的数量 |
| `mounts.list 非空` | service 的兜底闸门 | NoMount 模式下 `sd_mount_overrides` 每次都清空它，条件恒假 |

三个数字互相打架，结果就是：日志说「已是最新」，实际 0 个文件；日志说「执行重建」，
实际没有调用；service 想去兜底，被恒假条件挡住。

现在统一成一条规则：**判空数文件**。并且 `sd_mount_overrides` 发现 0 个产物时
自己调 `sd_build_overrides`（20 秒节流），不再把「重建」写进日志却什么都不做。
守护侧另有 `sd_mount_watch`：第一拍查一次，之后 2 分钟一次，有历史产物才重试，
安全模式（`step=safe-mode`）不碰。
