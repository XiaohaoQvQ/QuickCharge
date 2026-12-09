# 3.2.40

> 修一个协议误判：`charge_technology=14` 是 SVOOC，不是「私有档已退」。

## 问题

真机实测（真我 120W 机型，56% 电量、亮屏）：

```
vusb=8715 / 8733 mV
vooc=0
ibat=-7802 / -7773 mA
tech=14
```

8.7V × 7.8A ≈ 66W。**PD 的 9V 固定档最多 3A**，跑不出这个电流，所以
`tech=14` 不可能是 PD——它就是 SVOOC 的 65W 档（电量过半 + 亮屏，原厂降档）。

但我们的判定把 `tech>=14` 一律当成「私有档已退 → PD」，UI 上协议显示 PD，
排障时会被带偏。

## 改法

`sd_proto_resolve` 的第 5 步拆开：

| tech | 判定 |
|---|---|
| 1–13 | vooc（私有各代，原逻辑） |
| **14** | **vooc（SVOOC）** |
| **15** | **ufcs** |
| ≥16 | pd（公有档） |

顺序不变：MMS 在线位 → tech 1–13 → votable 票 → 类型串 → voocchg_ing →
类型串 PPS/UFCS → **tech 14/15/16+** → 类型串 PD。

也就是说：votable 有 active 票时仍然优先（切换瞬间不会误判），
只有在没有更硬证据时才按 tech 14/15 落。

`voocchg_ing=0` 不影响这次判定——这个节点在 ColorOS 16 上 SVOOC 时本来就不置 1，
以前把它当唯一判据才是问题。

## 验证

`ufcs-unit` 新增 2 项：

- 没有 votable 票时 `tech=14` → vooc（SVOOC）
- `tech=15` → ufcs
- `tech=16` → pd

单元合计 **278 项**，仿真 **700 项**。

**版本：3.2.40 / 3024001**
