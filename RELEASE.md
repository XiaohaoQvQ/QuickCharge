# Quick Charge v3.2.18

对着 3.2.17 的复核报告逐条核实：12 条已修、3 条只修了一半、3 条没动，另带出 6 个新问题。这一版把剩下的全部处理掉。

## 电流不再按量级猜单位

这是上一版没修干净的那条。`sd_uv_norm` 只有一个判据：小于 20000 就乘 1000。电压这么判没问题（mV→µV），电流就出事了：

```
usb/current_now = 14000     # 14mA，拔线待机
→ 14000000 µA → iusb=14.00A · pin=70.0W
```

上一版只加了「≥15A 丢弃」，14A 照样放行，日志首帧和 `check` 的输入行都在报这个假值。

现在电流与电压分开归一。电流只按节点名定量纲（`bcc_current`、`bcc_max`、`normal_current_now`、`step_charging_current`、`input_current_limit` 这些是 mA），量级只用来确认「一定是 µA」，不再用来猜。待机就是 `0.01A`。

## 关 core 不再把 noncore 一起拔掉

上一版修「core 兜底挂的节点关不掉」时，把实际挂过的节点记进清单。问题在于 core 走兜底时挂的正是 noncore 那批——两份清单重叠：

```
core 50  → core.list:  tz3
noncore 50 → noncore.list: tz3
core off → umount tz3   ← noncore 还开着，挂载没了
```

于是 noncore 显示开着、实际没生效，而且守护不会补挂。现在撤销完会检查还有哪个 scope 开着，按它自己的温度重新挂一遍。

## 卸载写回票值补上单位

`uninstall.sh` 直接把 lease 里的 mA 值写进 `force_val`：节点要 µA 时少了 1000 倍。而且先关 `force_active` 再读 `force_val`——驱动归零后就判不出量纲了，正是 `ufcs.sh` 里修过的那个顺序错。改为先读、后关、按节点量纲写回。

## 其余修复

| 位置 | 问题 |
|---|---|
| `state.sh` | 抢不到状态锁直接 `return 0`，调用方以为写成功，`state.conf` 还是旧值；改为等持有者，真拿不到返回失败并记一条 |
| `state.sh` | `reset` 后守护内存里 4 个键（`shell_temp_manual`、`chg_unlock`、`overrides_off`、`overrides_manual`）不会清；补进复位清单 |
| `log.sh` | 级别 0 时 E 仍落盘（E 的 `need` 是 0，`0>=0` 成立），点了「关闭日志」还能看到新行；改为真静默 |
| `scr.sh` | 写限流节点只校下界，量纲判错写大 1000 倍也算「成功」；补上界校验，超 3 倍写回原值并把该节点标记为不可用 |
| `shell.sh` / `uninstall.sh` | `/proc/shell-temp` 逐条覆盖写，普通文件上只剩最后一行（`name` 格式丢前/中框两个通道）；改为整块一次打开 |
| `scr.sh` / `report.sh` | 剩下两处裸 `date +%s`，失败时空串让 `$(( ))` 语法错，整条判断失效；补校验 |
| `spoof.sh` | 伪装失败的样例把 WiFi 温区显示成 `other`，看着像分类写错；热源单独标「热源跳过」 |
| `report.sh` | `sd_desc_text` 里 `hz`、`n` 没 `local`，成了全局变量；补上 |
| `util.sh` | 删掉没有调用点的 `qc_phase_note` |

`SD_BATT_SPOOF_MAX` 保持 `min(34, shell_temp)` 不变：它取的是上限，壳温本身被夹在 20~33，所以默认不额外起作用；调到 28 就生效。调高不会让电池看起来比壳温还热，这是设计，不是死代码。这版补了取值校验（20~42），并在注释里写清楚。

## 验证

单元测试合计 **175 项**（新增：电流归一 4 项、日志静默 2 项、scope 重叠 3 项），回归 89 项，仿真 682 项，预检全绿。

## 安装

覆盖安装即可，配置不丢。更新后重启一次。
