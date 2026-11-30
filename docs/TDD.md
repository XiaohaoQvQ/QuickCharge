# 测试与 TDD 工作流

这个模块的测试原来只有一个入口：发版前跑 `tests/preflight.sh --full`，两分钟；
再加仿真，两分钟。写代码时没有反馈，测试是「事后补的证明」，不是「设计的一部分」。
3.2.4 把 NoMount 打挂，就是因为 `sd_nm_meta_rescan` 这条路径没有任何一条测试在写它
之前先红过。

3.2.5 起把验证拆成三层，快的那层必须能在一次呼吸内跑完。

## 三层门禁

| 层 | 命令 | 耗时 | 什么时候跑 | 跑什么 |
|---|---|---|---|---|
| 快 | `sh tests/tdd.sh quick` | ~3 s | 每改一次代码 | 语法、5 个单测、3 个回归 |
| 准 | `sh tests/tdd.sh affected` | 1–30 s | 提交前 | 只跑 `git diff` 命中的套件 |
| 全 | `sh tests/tdd.sh full` | ~4 min | 发版前 | quick + 仿真 680 条 + `preflight --full` |

快层红了就停，不往下走。全量只在准备发版时跑，避免「改一行等四分钟」把 TDD 的
节奏磨没。

## 红-绿-重构

```sh
# 1. 先写一个会失败的用例
sh tests/tdd.sh new nm-health-timeout

# 2. 把 t_red 换成真实断言，确认它确实是红的
sh tests/tdd.sh red nm-health-timeout
#    → RED 确认：用例按预期失败

# 3. 写实现

# 4. 确认这一条过了，且没把别处弄红
sh tests/tdd.sh green nm-health-timeout
sh tests/tdd.sh quick

# 5. 重构，再跑 quick
```

`red` 有两道反向保护：

- 用例本来就绿 → 报错「TDD 的第一步应该是红」，不让你把已有行为冒充新测试；
- `TDD_FILTER` 没命中任何断言 → 报错，不允许「零条通过」被当成绿。

## 断言 API（`tests/lib/case.sh`）

| 函数 | 用法 | 说明 |
|---|---|---|
| `t_case 名字` | 分节，同时是过滤单位 | `TDD_FILTER=关键字` 只跑命中的节 |
| `t_eq 描述 期望 实际` | 字符串相等 | 最常用 |
| `t_ne 描述 不该等于 实际` | 不等 | 反向断言 |
| `t_has 描述 子串 文本` | 包含 | 查日志 |
| `t_hasnt 描述 子串 文本` | 不包含 | 防回退文案 |
| `t_rc 描述 期望 实际` | 返回码 | 查函数契约 |
| `t_red 描述` | 标记「还未实现」 | 新用例的第一次提交只留它 |
| `t_skip 描述` | 跳过 | 平台相关 |
| `t_done` | 收尾 + 退出码 | 有失败 → 1；过滤没命中 → 2 |

新用例放在 `tests/cases/`，一个文件一个关注点，不依赖其他用例的执行顺序。

## 改动 → 套件映射

`tdd.sh affected` 按这张表选测试。拿不准的路径回落到 `quick`，宁可多跑。

| 改动 | 套件 |
|---|---|
| `lib/cfg/mount.sh` | mount-unit、regress-3.2.3/4/5 |
| `lib/cfg/transform.sh` | regress-3.2.3/4 |
| `lib/core/state.sh` | state-unit |
| `lib/core/*` | mount-unit、state-unit |
| `lib/feat/charge.sh` | chg-unit |
| `lib/thermal/*` | cool-unit、zone-rank |
| `lib/plat/*` | zone-rank、cool-unit |
| `lib/ui/report.sh` | regress-3.2.4/5 |
| `service.sh` / `post-fs-data.sh` / `action.sh` | regress-3.2.3/4/5 |
| `src/qcmon.c` | 提示跑 `tests/c-test.sh`（需编译） |
| `tests/*` | mount-unit、state-unit、regress-3.2.4/5 |

映射表写在 `tests/tdd.sh` 的 `cmd_affected` 里，改代码时一起改。

## 旧测试怎么处理

`regress-3.2.x.sh`、`*-unit.sh`、`sim/run.sh` 不改写成 TDD 风格 —— 它们是
**characterization tests**：钉住已经发生过的 bug，防止再犯。价值在断言本身，不在
写法。新功能、新边界一律走 `tests/cases/`，用上面那套 API。

仿真 680 条仍然是「系统级真相」，跑一次两分钟，放在 full 层。它不适合 TDD 的快循环，
但适合发版前的最后一道门。

## 提交前建议

```sh
sh tests/tdd.sh affected   # 只跑改动相关
```

装了 git hook 的话，`pre-push` 用它就够；CI 跑 `full`。

## 不要做的事

- **红了改断言。** 断言是需求，实现是手段。改断言迁就实现，等于把需求删了。
- **只跑 green 不跑 quick。** 单条绿了不代表没把别处弄红。
- **把 `t_red` 留在提交里。** 它只是脚手架，实现完必须换掉。
- **依赖宿主状态。** uptime、时区、`/tmp` 残留、网络都不该进入断言。state-unit 就
  因此在开发机绿、在 CI 红：「300 秒前的心跳」用了真实 `/proc/uptime`，而 runner
  刚启动只有几秒。现在时钟固定成 `QC_TEST_UPTIME`，`qc_up` 与 `sd_now_up` 在
  `run_sh` 里一起替换。
- **在 `tests/cases/` 里依赖外部状态。** 每个用例自己建临时目录、自己清理。
