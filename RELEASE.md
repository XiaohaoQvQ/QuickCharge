# Quick Charge v3.2.11

诊断输出修正，充电逻辑与 3.2.10 完全一致。

## 改了什么

`tiers` 原来一行塞四列，路径不剥前缀，40 多个字符在手机终端上必被折断，看起来像错位。现在拆成两行：

```
  node                         value     wr
  constant_charge_current_max  4800mA    yes
      电池侧 FCC，驱动当前允许值
```

- 路径按 `power_supply` / `oplus_chg` 归一，最长 28 字符，48 列终端不再折行
- 单位按节点名判定：`*_current`、`*_current_max`、`charge_control_limit*` 一律 µA 换 mA，不再靠位数猜
- 协议改走 `sd_proto_resolve`，`tech=14` 的机型不再显示 `?`
- 未插电时明确提示「输入侧数值是待机默认值」
- 末尾新增「限流点」判定：thermal HAL 限流 / 驱动降流档 / FCC 低于上限，三种直接点名；都没有就说明功率由充电器档位决定

`probe` 里 votable 那行文案还写着「只探测不写」，与 3.2.6 之后的行为不符，已改。

## 验证

单元测试合计 **143 项**，回归 89 项，仿真 680 项，预检全绿。

## 安装

覆盖安装即可，配置不丢。
