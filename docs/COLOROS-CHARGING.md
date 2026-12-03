# ColorOS 充电降流的真实链路

## 一句话

**ColorOS 的亮屏降流看壳温，不看电池温度。** 壳温到 36℃ 就进第 6 档，功率掉到 10W 量级。
只压电池温度对它无效，所以「功率只有 5-10W」在只做电池伪装的模块上会稳定复现。

## 链路

```
shell_front / shell_frame / shell_back   (PMIC 热敏电阻，加权成 shell_temp)
        │  驱动 oplus,shell-temp
        ▼
com.oplus.thermalcontrol                 (用户态，约 3 秒轮询)
        │  查 /vendor/etc/charger_cool_down.conf 的 thresholds / levels
        ▼
charger HAL (ICharger)  applyLevel(n)
        ▼
/sys/class/oplus_chg/battery/cool_down   (0=不降流，非 0=降流档位)
        ▼
oplus_wired_current_set(cool_down_icl, cool_down)   (参与 ICL/FCC 计算)
```

灭屏与亮屏不是同一套：灭屏由内核按壳温限流，亮屏才交给 `com.oplus.thermalcontrol`。
同一个 `cool_down` 值，灭屏功率正常、亮屏掉到 10W，原因就在这里。

## 证据

| 结论 | 来源 |
|---|---|
| 亮屏降流由 `com.oplus.thermalcontrol` 应用 `charger_cool_down.conf` 的档位 | LineageOS `android_hardware_oplus` change 512011 |
| 配置格式 `sensors` / `thresholds` / `levels`，3 秒轮询，经 charger HAL 下发 | 同上，`power/charger-cool-down.cpp` |
| 档位来自 `sys_thermal_control_config.xml` 的 charge action | LineageOS change 512010 |
| 36℃ 进第 6 档，37℃ 为 2 档，30℃ 以下解除 | OPLUS 温控配置解析 |
| 写 `1` 到 `cool_down` ≈ 只允许 10W | XDA 一加 12R 讨论帖 |
| 壳温由三路 PMIC 拟合，不是电池温度 | 酷安 dtbo 教程；OPLUS 内核 `oplus,shell-temp` |
| `cool_down` 参与 `oplus_wired_current_set` | OPLUS_CHG 内核日志字段 |

## 我们的实现

模块不碰 `cool_down`，只把**壳温输入**改小：写 `/proc/shell-temp`，让 thermalcontrol
按更低的壳温查表，自然不下发降流档。`charge` 模式额外压到 `min(shell_temp, 34)`。

为什么不无条件写 `cool_down=0`：它是结果不是开关。实测写 `3→0` 时驱动重选档、重走协商，
`vusb 8V→5.15V`、`vooc 1→0`，33.6W 掉到 2.2W，只能拔插线恢复。

3.2.23 起改成**带条件写**：3.0.x 系机器（以及部分 3.2.x 机器）亮屏会停在 2 档、只有 7W，
驱动自己不会回到 0。现在只在电流 <2.5A、功率 <15W、电池 <45℃ 时写 0，写完 20 秒复查
功率；没涨就还原并本次开机拉黑。

## 一加 15（PMS110）实测五条

1. `cool_down` 的触发源是壳温，不是电池温度。
2. 亮屏本身不限流：`cool_down=0` 时亮屏也能 68W。
3. ColorOS 15/16 电池侧电流节点改叫 `bcc_current` / `normal_current_now`，
   只认 `constant_charge_current*` 会判成「本机不支持」。
4. `power_supply/usb` 在 ColorOS 16 上是空壳：`type` 恒 Unknown，`current_now` 缺失。
   协议与输入要从 `/sys/class/oplus_chg/usb` 读。
5. 亮屏快充的正解在内核 `fb_notifier`，不在 sysfs（见 [BRIGHT-SCREEN](BRIGHT-SCREEN.md)）。
