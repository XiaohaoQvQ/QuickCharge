# 测试与 TDD 工作流

发版前跑 `preflight --full` 是两道门里最后那道；写代码时需要的是秒级反馈。
所以验证拆成三层，最快的那层必须在一次呼吸内跑完。

## 三层门禁

| 层 | 命令 | 耗时 | 什么时候跑 | 跑什么 |
|---|---|---|---|---|
| 快 | `sh tests/tdd.sh quick` | ~3 s | 每改一次代码 | 语法、6 个单测、3 个回归 |
| 准 | `sh tests/tdd.sh affected` | 1–30 s | 提交前 | 只跑 `git diff` 命中的套件 |
| 全 | `sh tests/tdd.sh full` | ~4 min | 发版前 | quick + 仿真 680 条 + `preflight --full` |

快层红了就停。全量只在发版时跑，避免「改一行等四分钟」把节奏磨没。

## 红-绿-重构

```sh
sh tests/tdd.sh new nm-health-timeout      # 1. 建骨架（t_red 占位）
sh tests/tdd.sh red nm-health-timeout      # 2. 换真断言，确认它确实红
# 3. 写实现
sh tests/tdd.sh green nm-health-timeout    # 4. 单条转绿
sh tests/tdd.sh quick                      # 5. 确认没把别处弄红
```

`red` 有两道反向保护：用例本来就绿 → 报「第一步应该是红」；`TDD_FILTER` 零命中 →
报错，不允许「零条通过」被当成绿。

## 断言 API（`tests/lib/case.sh`）

| 函数 | 说明 |
|---|---|
| `t_case 名字` | 分节，同时是过滤单位 |
| `t_eq 描述 期望 实际` | 字符串相等 |
| `t_ne` / `t_has` / `t_hasnt` | 不等 / 包含 / 不包含 |
| `t_rc 描述 期望 实际` | 返回码 |
| `t_red 描述` | 标记「还未实现」 |
| `t_skip 描述` | 跳过（平台相关） |
| `t_done` | 收尾；有失败 → 1，过滤没命中 → 2 |

新用例放 `tests/cases/`，一个文件一个关注点，不依赖执行顺序。

## 改动 → 套件映射

`tdd.sh affected` 按这张表选测试，拿不准回落 `quick`。

| 改动 | 套件 |
|---|---|
| `lib/cfg/mount.sh` | mount-unit、regress-3.2.3/4/5 |
| `lib/cfg/transform.sh` | regress-3.2.3/4 |
| `lib/core/*` | mount-unit、state-unit |
| `lib/feat/charge.sh` | chg-unit |
| `lib/feat/ufcs.sh` | ufcs-unit |
| `lib/plat/*` | zone-rank、cool-unit、ufcs-unit |
| `lib/thermal/*` | cool-unit、zone-rank |
| `lib/ui/report.sh` | regress-3.2.4/5 |
| 入口 trampoline（`service.sh` 等 5 个） | regress-3.2.3/4/5（只查存在与接线） |
| `src/qcmon.c` | `tests/c-test.sh` + `tests/cli-test.sh`（需编译） |

## 旧测试怎么处理

`regress-3.2.x.sh`、`*-unit.sh`、`sim/run.sh` 不改写成 TDD 风格 —— 它们是
**characterization tests**：钉住已经发生过的 bug。价值在断言，不在写法。
新功能与新边界走 `tests/cases/`。

仿真 680 条是系统级真相，跑一次两分钟，放 full 层。

## 不要做的事

- **红了改断言。** 断言是需求，改它迁就实现等于删需求。
- **只跑 green 不跑 quick。** 单条绿不代表没把别处弄红。
- **把 `t_red` 留在提交里。**
- **依赖宿主状态。** uptime、时区、`/tmp` 残留、网络都不该进断言。state-unit 曾在
  开发机绿、CI 红：「300 秒前的心跳」用了真实 `/proc/uptime`，runner 刚启动只有几秒。
  现在时钟固定成 `QC_TEST_UPTIME`。
