# 3.2.37

> 第三方对 3.2.36 的复查报告（5 条遗留 + 4 项新改动）逐条处理。
> 其中 **3.2.36 的按路径卸载修复引入了一个真回归**，这一版修掉。

## 最要紧的：mountinfo 的 root 不是完整路径

3.2.36 用 `_sd_mnt_ours_list` 判断「这条挂载是不是本模块建的」，
拿 `MODDIR/`（`/data/adb/modules/quickcharge/`）去匹配 mountinfo 第 4 列。

**这一列是「源文件在它所在文件系统内的路径」，不含文件系统的挂载点。**
`/data` 是独立分区时，`/data/adb/modules/quickcharge/x` 的 root 是
`/adb/modules/quickcharge/x`。结果：

- 列表永远为空 → 兜底卸载对每条都「跳过非本模块挂载」→ 一次 `umount` 都不调用
- `overrides off` / 卸载命令 / 守护退出都卸不掉覆盖，要等重启
- 日志还显示「已全部卸载」，排障时会被带偏

更早的 `sd_umount_module_mounts` 和 `sd_mounts_root_ok` 也一直用完整路径匹配，
真机上从来没命中过——真正起作用的只有按路径兜底，而 3.2.36 把这一步关掉了。

现在统一走 `_sd_root_pfx`：同时生成完整路径和去掉 `/data` 的形态，
三处（`_sd_mnt_ours_list`、`sd_umount_module_mounts`、`sd_mounts_root_ok`）一起改。
`mount-unit` 加了一条 root 为 `/adb/modules/...` 的用例。

顺带修了一个顺序问题：`ours` 原来在 `sd_umount_module_mounts` 之后才算，
那时挂载已经卸完，列表必空。现在先记再卸。

## 红线锁存期间亮屏快充仍在写 FCC

`sd_boost_hold` 和 `sd_boost_tick` 都加了 `ovp.hold` 闸，`sd_scr_tick` 漏了。
红线触发后 `sd_scr_release` 把 FCC 还原，下一拍 `sd_scr_tick` 又重新接管、顶回目标值。

现在 `sd_scr_tick` 开头就检查锁存文件，有红线直接退出并释放状态。

## `cool.orig` 重启分支写回过期档位

重启后 `now < at` 分支原来调 `sd_cool_restore`，把上次开机的原值写回节点。
但重启后驱动多半已把档位重置，这时读到的 0 更可能是系统自己设的，
把旧档位压回去等于替系统做决定。

改成只 `rm` 备份、不写回，日志写明「原值 N 不写回」。

## 其它三条

- `ovr.try`（覆盖层重建节流）和 `nm.lock`（NoMount 注入锁）补 `now < last` 判断，
  上次开机的时间戳不再挡住这次
- `SD_FAKE_UP` 现在必须同时 `SD_TESTING=1` 才生效，模块从管理器继承的环境里
  有同名变量也不会把时间基准带错；测试脚本统一 export `SD_TESTING=1`
- `scr.sh` 与 `docs/BRIGHT-SCREEN.md` 里「42℃ 熔断」的说法改准：亮屏快充这一路
  没有温度上限，42℃ 是 UFCS 提流自己的熔断线

## 验证

新增 11 条用例：

- `mount-unit`：内核格式（`/adb/modules/...`）的 root 也能识别
- `reboot-unit`：红线锁存期间 FCC 不动、解锁后恢复；`ovr.try` 跨开机；
  `SD_FAKE_UP` 需要 `SD_TESTING=1`；`cool.orig` 重启只丢弃不写回
- `c-test`：红线锁存、跨开机 cool 备份（C 侧同步用例）

单元合计 **269 项**（`chg-unit` 80、`cool-unit` 28、`ovp-unit` 20、`boost-unit` 28、
`reboot-unit` 26、`state-unit` 18、`mount-unit` 6、`zone-rank` 7、`ufcs-unit` 56），
仿真 **700 项**。

**版本：3.2.37 / 3023701**
