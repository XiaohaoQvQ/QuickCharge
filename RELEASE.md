# 3.3.74

更新日志基线：v3.3.73（上一个 GitHub Release）。  
本日志按“当前版本 → 上一个已发布版本”累计生成。

## 简体中文

- 新增首次打开欢迎弹窗：
  - 第一次安装模块，或模块更新后第一次成功打开 WebUI 时显示
  - 使用 `localStorage["qc.welcome"] = 当前版本号` 记录
  - 同一版本只显示一次，更新版本后再次显示
  - 弹窗包含“给项目点个 Star”“自愿赞助”“以后再说”
  - 弹出/关闭动画与发送日志弹窗共用 `dialogAnimator`
- 设置页新增独立“支持”卡片：
  - 自愿赞赏
  - 点点 Star
  - “点点 Star”描述：`觉得作者写得好，点个 star 吧，求求了`
- 移除欢迎弹窗和赞赏页里的“赞助不影响/不能解锁功能”提示。

## English

- Added a first-open welcome dialog after a fresh install or module update. It is recorded per version in `localStorage["qc.welcome"]`, so it appears only once per version.
- Added a dedicated “Support” section in Settings with voluntary support and a GitHub Star entry.
- Star row description: `觉得作者写得好，点个 star 吧，求求了`.
- Removed the voluntary-support lock/unlock notice from the welcome and support dialogs.

`QuickCharge-v3.3.74.zip` · `3037401` · Rust
