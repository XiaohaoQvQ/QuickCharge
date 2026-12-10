# 发版规范

> 这份文档是给「以后发版的人（和 AI）」看的。版号、tag、release 标题三者必须一一对应，
> 不许出现同一版三种写法。

## 1. 版号唯一来源：`module.prop`

| 字段 | shell 仓 | C 仓 |
|---|---|---|
| `version` | `3.2.44` | `3.3.18-c` |
| `versionCode` | `3024401` | `3031800` |

- 同一次改动**两仓一起发**，不允许只发一边。
- C 仓版号与 shell 仓的对应关系：`3.2.x` ↔ `3.3.(x+1)-c`（如 3.2.44 ↔ 3.3.18-c）。
- `versionCode` 编码：`3.2.44` → `3024401`；`3.3.18-c` → `3031800`。
  末位 `01`／`00` 是补位，不要写成 `302440` 或 `303180`。

## 2. tag 与 release 标题

| 项 | 规则 | 示例 |
|---|---|---|
| git tag | shell 仓带 `v` 前缀；C 仓不带 | `v3.2.44` / `3.3.18-c` |
| **release 标题（name）** | **`Quick Charge v` + 版号**，两个仓库都是这个格式 | `Quick Charge v3.2.44` / `Quick Charge v3.3.18-c` |
| release 说明 | 两仓各一份 `RELEASE.md`，首行 `# 版号` | `# 3.2.44` |

反例：

```
✗ 3.2.44                   ← 少了产品名前缀
✗ V3.2.44 / v3.2.44        ← release 标题用大写 V 或直接以 v 开头
✗ QuickCharge v3.2.44      ← 产品名是 Quick Charge，中间有空格
✓ Quick Charge v3.2.44
✓ Quick Charge v3.3.18-c
```

## 3. 一次发版的固定动作

1. 改两仓 `module.prop`（`version` + `versionCode`）
2. 改两仓 `update.json`（`version` / `versionCode` / `zipUrl`）
3. 写两仓 `RELEASE.md`
4. `sh tests/tdd.sh full` 全绿；`sh tests/preflight.sh --full <shell> <c>` 全绿
5. 提交两仓、打 tag、push（网络抖动就重试，直到 `git ls-remote` 能看到 tag）
6. 打包：
   - shell 包：`META-INF action.sh customize.sh lib module.prop post-fs-data.sh service.sh uninstall.sh update.json webroot`，**不含 `bin/`**
   - C 包：同上（不含 `lib/`），**加 `bin/qcmon`（arm64 静态）**
7. 建 release：`name` 用 `Quick Charge v<版号>`，上传 `zip` + `update.json` + `RELEASE.md`
8. 验证四个通道 `200`：
   - `<repo>/releases/download/<tag>/<zip>`
   - `<repo>/releases/latest/download/update.json`
9. 核对：两仓 `git status` 干净、`origin/main..HEAD` 为 0、CI success

## 4. 历史整理记录

- **2026-12-10**：两仓全部 release 标题统一为 `Quick Charge v<版号>`
  （shell 179 个、C 79 个，C 仓按 `Quick Charge v3.3.18-c` 形式）。
