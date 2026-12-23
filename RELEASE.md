# 3.3.76

更新日志基线：v3.3.74（上一个 GitHub Release）。  
本日志按“当前版本 → 上一个已发布版本”累计生成。

## 简体中文

- 发送日志、自愿赞赏、首次安装欢迎弹窗改为 KernelSU / Material 3 底部弹层：
  - 全宽贴底、顶部 28px 圆角
  - 从底部滑入滑出
  - 遮罩淡化，不再瞬间压暗
  - 顶部拖拽条
- 修复连续设置时关闭命令被后续请求覆盖的问题：
  - 同功能设置改为 FIFO 队列
  - 关闭与恢复命令按提交顺序执行
  - 每个完成回调只执行一次
- 统一状态判断：
  - 守护停止、心跳过期、回读失败或未接管时不再显示“已接管”
  - 缺失、空值、布尔值、数组等异常心跳显示“状态未知”
  - `mode` 缺失或非法时显示“状态未知”
  - `mode=off` 遇到未知心跳不再断言读数为真实值
- 修复状态字段处理：
  - 布尔字段显式解析，缺失字段不再显示为开启
  - 读取非零退出码时拒绝覆盖状态
  - 空对象 `{}`、数组等无效状态不会覆盖上次有效数据
  - 读取失败后旧读数标注“上次有效数据 · 当前状态未知”
- 修复滑块保护期：
  - 最新请求完成前持续保护
  - 旧请求回调不能解除新请求的保护
  - 关闭助推时取消未触发的旧电流任务
  - 覆盖层内容校验修复 bind 挂载误判为“未挂载”的问题
- 其他：
  - 停止采样保留近期曲线并在停采处断线
  - 首页与进阶页统一充电温度墙解析
  - UFCS / PPS 未接管时显示“已识别协议，尚未接管”
  - 安装初始化失败返回实际非零退出码

## English

- Send-log, voluntary-support and first-open welcome dialogs now use KernelSU / Material 3 bottom sheets: full-width, 28px top corners, slide in/out from the bottom, animated scrim, and drag handle.
- Settings for the same feature are queued in FIFO order so a later write can no longer discard a pending close/reset command. Every completion callback runs once.
- Unified status handling: daemon stopped, stale heartbeat, readback failure and not-yet-engaged states no longer report “engaged”. Invalid heartbeat types and missing modes show “unknown”.
- Boolean fields are parsed explicitly; invalid/empty state objects no longer overwrite the last good state, and stale reads are labelled.
- Slider protection now follows the latest request until it finishes; old callbacks cannot release it.
- Fixed bind-mount detection that could falsely show “not mounted” and trigger repeated remounts.
- Preserved recent power/thermal history across sampling pauses.
- Unified charging-temperature cutoff parsing on both pages.
- Improved UFCS/PPS not-yet-engaged messaging.
- `customize.sh` now propagates the actual initialization failure exit code.

`QuickCharge-v3.3.76.zip` · `3037601` · Rust
