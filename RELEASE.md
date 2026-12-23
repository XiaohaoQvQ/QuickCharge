# 3.3.73

更新日志基线：v3.3.72（上一个 GitHub Release）。  
本日志按“当前版本 → 上一个已发布版本”累计生成。

## 简体中文

- 修复守护状态误判：`daemon_pid()` 现在校验 `/proc/<pid>/cmdline` 是否包含 `qcmon`，避免 PID 被 GMS 等进程复用后仍显示“运行”。
- 首页心跳状态：心跳超过 30 秒时显示“心跳停止”，并显示“运行但心跳停止 · Ns 未更新”，不再把存活 PID 当作正常守护。
- 主循环外部命令统一加超时：
  - `cmd_out()`、`run_cmd()` 使用 `/system/bin/timeout`，默认 8 秒
  - `nsenter` 命名空间挂载 3 秒超时
  - mount 相关 chown/chcon 调用加超时
  - 避免单个外部命令卡死整个守护进程
- 保留 v3.3.72 的 Rust 标签、txt 日志、挂载路径别名修复。

## English

- Fixed daemon status detection: `daemon_pid()` now verifies that `/proc/<pid>/cmdline` contains `qcmon`, preventing a reused PID (such as GMS) from being reported as a running daemon.
- Home heartbeat status: after 30 seconds without a heartbeat, show “heartbeat stopped” and “running but heartbeat stopped · Ns stale” instead of treating a live PID as healthy.
- Added timeouts to external commands in the main loop:
  - `cmd_out()` and `run_cmd()` use `/system/bin/timeout`, default 8 seconds
  - `nsenter` namespace mounts use a 3-second timeout
  - mount-related chown/chcon calls are timed out
  - prevents one blocked command from freezing the daemon
- Includes the v3.3.72 Rust label, txt log, and mount path-alias fixes.

`QuickCharge-v3.3.73.zip` · `3037301` · Rust
