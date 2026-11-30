# Quick Charge v3.2.5

3.2.4 修对了「0 挂载」，却在一个边角上引入了更重的问题：**NoMount 面板变成
「版本未知 / Calculating…」，模块自己的规则也全掉**。这一版只做一件事 ——
把「自动补挂」关进笼子，让 QuickCharge 永远不可能再拖死 NoMount。

## 现场（RMX5200 / Android 17 / NoMount 2.3.1）

装 3.2.4 后打开 NoMount：

```
版本：未知
状态：Calculating...
模块版本：2.3.1 (785)      ← module.prop 能读到
```

`module.prop` 读得到、`nm ver` 没回应，说明 NoMount 的 daemon 停在半初始化，
不是模块没装。

## 根因：外部模块反复执行了元模块的私有脚本

3.2.4 的 `sd_nm_reload` 在任意一条 `nm add` 失败后，会回退到：

```sh
timeout 90 sh /data/adb/modules/nomount/metamount.sh
```

`metamount.sh` 是 NoMount 自己的启动脚本，会把**所有模块**重新扫描、重新注入，
并重启它的注入器。而 3.2.4 的守护兜底是「每 60 秒一次、每轮开机最多 5 次」。
两条叠在一起就是：

```
nm add 失败 → metamount.sh 全量重扫（最长 90 秒）
          ↓ 60 秒后
nm add 再失败 → 再重扫一次
          ↓ 被 timeout 打断
NoMount daemon 停在半初始化 → 面板失去应答
```

三个设计错误：

1. **把元模块的私有启动脚本当成了公共 API。** 外部模块只该用 `nm add/del/ls/ver`；
   `metamount.sh` 是开机时由 init 调一次的，不是给第三方反复调的。
2. **失败后升级动作。** 单条 `add` 失败只说明这一条没进去，全量重扫是放大 100 倍的
   副作用，而且会打断其他模块已经注入好的规则。
3. **没有健康检查就动手。** NoMount 已经不应答时，`nm del` 仍会发出去 —— 规则活在
   内核里，删掉却加不回来，比不注入更糟。

## 改了什么

**1. 删除所有对 `metamount.sh` 的调用（`lib/cfg/mount.sh`）**

`sd_nm_meta_rescan` 整个移除；`sd_nm_reload` 失败只记录计数与首个失败路径；
`sd_nm_purge` 撤下时也不再触发全量重扫。源码里 `metamount.sh` 只出现在注释中，
`tests/regress-3.2.5.sh` 有一条静态断言钉住这一点。

**2. 动手前先 `nm ver`，5 秒不应答就整轮放弃**

新增 `sd_nm_health()`：带 `timeout 5` 的 `nm ver`。失败时连 `del` 都不发，
直接返回「NoMount 无响应」。守护侧的补挂也先过这一关。

**3. 注入加锁，守护与面板不交错**

`$SD_RUN/nm.lock`（`mkdir` 原子锁，60 秒视为残留）。面板点「热加载」和守护自动补挂
同时进来时，只有一方执行；另一方本轮跳过，不等待、不排队。

**4. 补挂退避，不再每 60 秒敲一次**

| 第几次 | 间隔 | 行为 |
|---|---|---|
| 1 | 60 秒 | 正常尝试 |
| 2 | 180 秒 | 正常尝试 |
| 3 | 600 秒 | 正常尝试 |
| 之后 | — | 本次开机不再试 |

NoMount 在开机 3 分钟后仍不应答 → 写 `mw.hold`，本次开机停止所有自动补挂，
日志只留一条「已暂停自动补挂」。3 分钟内不应答按「还没起来」处理，下一拍再来，
避免开机早期误判。

**5. 失败提示改成能真正解决问题的话**

从「请在 NoMount 面板点一次热加载」改为「面板能开就点一次热加载，面板卡住就重启手机」——
面板已经 `Calculating…` 时，热加载按钮本身也点不动。

## 已经卡住的手动恢复

按顺序做，做完 NoMount 一定回来：

1. **先在管理器里关掉 Quick Charge**（或建一个空文件
   `/data/adb/modules/quickcharge/disable`）。目的是让开机后没有进程再去碰 NoMount。
2. **重启手机。** NoMount 是 meta 模块，daemon 随开机重建，规则本来就在 RAM 里，
   重启即恢复。
3. 开机后确认 NoMount 面板版本与状态正常，再打开 Quick Charge。
4. 如果重启后 NoMount 仍是「版本未知」：覆盖安装一次 NoMount 2.3.1 的 zip
   （不会丢配置，规则会在下次开机重新注入），再重复第 3 步。

不需要卸载 Quick Charge，也不需要清 `/data/adb/quickcharge`。

## 验证

- 新增 `tests/regress-3.2.5.sh`：**20 条断言全绿**，覆盖
  「无响应不发 del/add」「add 失败不执行 metamount.sh」「锁互斥」「退避 60/180/600」
  「无响应写 hold」「service 仍接兜底」。
- `tests/regress-3.2.3.sh` 34 条、`tests/regress-3.2.4.sh` 35 条保持全绿。
- 单元测试 97 项、C 冒烟 105 项保持全绿。
- 仿真 680 条全绿。
- `tests/preflight.sh --full --self` 全绿。

## 仍未做

- **C 通道未跟进**，仍是 3.1.18-c，没有壳温与 bcc 链路，也没有这次的健康检查。
- `cool_down` 仍只读不写（实测写它会重走协商，最低掉到 2.2W）。
- 内核 MMS 路线不在本模块范围内。

## 测试（CI 补的两处）

main 第一次跑 CI 时抓到两条「测试依赖宿主 uptime」：runner 开机只有几秒，
`state-unit` 的「300 秒前心跳」写成负数、`regress-3.2.4` 的「60 秒节流」恒真，
两边都是开发机绿、CI 红。

时钟改为可注入：`QC_TEST_UPTIME`（默认 10000）、`SD_MW_UP`（默认 `qc_up`）。
生产环境不设这两个变量，行为与 3.2.5 首发完全一致；本次只改测试与注入点。
