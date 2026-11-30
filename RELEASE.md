# Quick Charge v3.2.2

修 PMS110（一加 15 / canoe）「亮屏没有快充」。这一版没有再猜，而是拿一份完整的
5 小时日志把三个问题分开定死：**降流档位、节点名、遥测口径**。

## 日志里看到的现场

同一段 5 小时日志，同一根线：

| 时间 | 屏幕 | cool_down | 电池功率 |
|---|---|---|---|
| 20:19:02 | 亮 | 0 | 48 → 68.5W |
| 20:19:33 | 灭 | 0 | 57.9 → 46W |
| 20:23:20 | 亮 | 2 | 0.0W |
| 20:24:44 | 亮 | 7 | 13.0W |
| 20:26:59 | 亮 | 5 | 8.8W |

三件事同时成立：

1. **亮屏本身不限流**：20:19 亮屏 + `cool=0` 时是 68.5W。限流的是 `cool_down` 档位。
2. **壳温不是它的触发源**：`shell=30/30`（三路壳温压到 30℃、回读一致），档位照样在
   84 秒内 0 → 7。同期电池温度 35 → 36℃。`charger_cool_down.conf` 的 `BATT` 与
   `SHELL` 是两套传感器，3.2.1 只压了 `SHELL`。
3. **亮屏快充根本没跑**：`fcc 节点=none` + 没有 `ignore_screen_state` →
   `W 亮屏快充：本机不支持`。而本机真实节点叫 `bcc_current`。

## 改了什么

**1. 候选表补上 ColorOS 的节点名（`lib/plat/probe.sh`）**

`vooc_ctrl.rc` 里 ColorOS 自己 chown 的就是这几个：

```
/sys/class/oplus_chg/battery/bcc_current
/sys/class/oplus_chg/battery/normal_cool_down
/sys/class/oplus_chg/battery/normal_current_now
```

AOSP 的 `constant_charge_current*` 在一加 15 上一个都不存在 —— 10 个候选只命中
`usb/current_max`，又被输入侧规则排除，于是整条路径判成「不支持」。现在候选表加了
`bcc_current` / `bcc_max` / `normal_current_now`，并**显式按 mA 处理**（名字里没有
`oplus_chg` 时会被当 µA，写进去放大 1000 倍）。选点顺序仍按语义接近 FCC 排，
写后回读不到 80% 就判定不支持，不会退到输入侧。

**2. `charge` 模式补上电池温区（`lib/feat/charge.sh`）**

壳温压住、档位照涨，说明另一路传感器在起作用。现在充电时把电池类温区也压到
`min(shell_temp, 34)`，并用**未被伪装的真实温度**（`power_supply/battery/temp`，
来自电量计，不受 `emul_temp` 影响）做熔断：真到 **42℃ 立刻撤手**，交还原厂。
低于目标温度时不写入（不把温度写高）。

**3. 遥测改口径（`lib/ui/report.sh`）**

`power_supply/usb` 在 ColorOS 16 上是空壳，于是日志出现「68W 充电 + `vooc=0` +
`type=USB_DCP` + `iusb=?A`」这种自相矛盾的现场。现在输入侧优先读
`oplus_chg/usb/{voltage_now,current_now,current_max,type,real_type}`，回落
`power_supply/usb`；`vooc` 读三个候选；并且当电池电流 ≥8A 仍读到 `vooc=0` 时，
直接标 `vooc=?`（读不到），不再输出矛盾的结论。

**4. `fcc 节点=none` 不再是死结论**

新的一行直接给出探测结果，`w` = 可写、`r` = 只读：

```
I [env] fcc 节点=none 候选= power_supply/battery/bcc_currentw oplus_chg/battery/bcc_currentw …
```

下一份日志就能判断是「名字没对上」还是「这台机器确实没有电池侧节点」。

## 一句话说清能不能修

| 情况 | 结果 |
|---|---|
| 有可写的 `bcc_current` / `normal_current_now` | 回写电流，亮屏快充能接管（本版接着） |
| 都没有，只有 `cool_down` | 用户态没有杠杆。ColorOS 16 的屏幕状态是内核用 MMS 消息总线发给 HAL 的（`oplus_mms_publish_msg_sync`），没有 `ignore_screen_state` 这种 sysfs 开关；要么上内核辅助，要么等适配 |
| `cool_down=1` | ColorOS 的「仅 10W」开关被打开，与温度无关，日志会写 `cause=low_power` |

## 测试

- 仿真：`tests/sim/run.sh` 671 → **677**，新增 T61 六条（`bcc_current` 选中、
  bcc 单位 mA、电池温区 36→34、43℃ 撤手、低温不写入、候选清单标注可写位）。
- 单元测试五项合计 89 项、C 冒烟 105 项，均未受影响。
- `tests/preflight.sh --full --self` 全绿；新增 5 条守卫盯住节点名、电池温区伪装、
  42℃ 熔断、候选清单。

## 仍未做

- **C 通道未跟进**，仍是 3.1.18-c，装 C 版在 PMS110 上仍会亮屏掉功率。
- `cool_down` 依然只读不写（三个机型实测写它会重走协商，最低掉到 2.2W）。
- 电池温区伪装是「抹平 36-42℃ 这段窗口」，不做无限放行；42℃ 以上交还原厂。
