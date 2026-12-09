#!/bin/sh
# sd_cool_tick 单元测试：假 sysroot + 直接调用函数，不依赖真机。用法：sh tests/cool-unit.sh
export SD_TESTING=1   # qc_up 只在这个开关下认 SD_FAKE_UP
set -u
BASE=/tmp/qcu
ROOT=$BASE/root
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望 $3，实际 $2）"; fi; }

MOD=$(cd "$(dirname "$0")/.." && pwd)

setup() {
    rm -rf "$BASE"
    mkdir -p "$ROOT/ps/battery" "$ROOT/oplus/battery" "$ROOT/bl/panel0-backlight" "$BASE/data/run"
    printf 'Charging\n' >"$ROOT/ps/battery/status"
    printf '34000\n'    >"$ROOT/ps/battery/temp"
    printf '40\n'       >"$ROOT/ps/battery/capacity"
    printf '3400000\n'  >"$ROOT/ps/battery/voltage_now"
    printf '512\n'      >"$ROOT/bl/panel0-backlight/actual_brightness"
    printf '7\n'        >"$ROOT/oplus/battery/cool_down"
    # 默认给一个「确实被降流」的电流：1.5A / 3.4V = 5.1W
    printf '1500000\n'  >"$ROOT/ps/battery/current_now"
    cat >"$BASE/data/state.conf" <<'EOF'
temp_mode=static
shell_temp=30
log_level=3
EOF
}

# 每次新起子 shell，避免函数间状态残留
run_cool() {
    SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
    SD_BL=$ROOT/bl SD_FB=$ROOT/none MODDIR=$MOD \
    sh -c 'export SD_FAKE_UP=10000
           . "$MODDIR/lib/qc.sh"; sd_state_load; _sd_st_loaded=1; _sd_screen_on=$1; sd_cool_tick' _ "$1" 2>/dev/null
}

cool() { cat "$ROOT/oplus/battery/cool_down" | tr -d ' \r\n'; }
setb() { printf '%s\n' "$2" >"$ROOT/ps/battery/$1"; }
setcool() { printf '%s\n' "$1" >"$ROOT/oplus/battery/cool_down"; }

# 两轮：第一轮写 0，把 orig 时间戳改成 30 秒前，改功率后跑第二轮做复查
run_two() {   # $1 = 第二轮前把电流改成多少
    SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
    SD_BL=$ROOT/bl SD_FB=$ROOT/none MODDIR=$MOD \
    sh -c 'export SD_FAKE_UP=10000
           . "$MODDIR/lib/qc.sh"; sd_state_load; _sd_st_loaded=1; _sd_screen_on=1
           sd_cool_tick
           n=$(qc_up)
           sed "s/^\([^|]*|[^|]*|\)[0-9]*/\1$((n - 30))/" "$SD_COOL_ORIG" >"$SD_COOL_ORIG.t" 2>/dev/null && mv "$SD_COOL_ORIG.t" "$SD_COOL_ORIG"
           printf "%s\n" "$1" >"$SD_PS/battery/current_now"
           sd_cool_tick' _ "$1" 2>/dev/null
}

echo "[1] 默认开启：确实被降流时写 0，原值落盘"
setup; run_cool 1
chk "34℃ / 1.5A / 档位 7 → 写 0" "$(cool)" "0"
chk "原值记在 run/cool.orig" "$(cut -d'|' -f2 "$BASE/data/run/cool.orig" 2>/dev/null)" "7"
chk "orig 里是节点路径" "$(cut -d'|' -f1 "$BASE/data/run/cool.orig" 2>/dev/null)" "$ROOT/oplus/battery/cool_down"

setup; setcool 0; run_cool 1
chk "已经是 0 → 保持 0" "$(cool)" "0"
chk "没有写就不留备份" "$([ -f "$BASE/data/run/cool.orig" ] && echo yes || echo no)" "no"

setup; setb status Discharging; run_cool 1
chk "未充电 → 不动" "$(cool)" "7"

echo "[2] 不该动的场景"
setup; setb temp 46000; run_cool 1
chk "46℃ → 不动（降流是对的）" "$(cool)" "7"

setup; setb current_now 4300000; run_cool 1
chk "4.3A 满速 → 不动" "$(cool)" "7"

setup; setb current_now 2500000; run_cool 1
chk "2.5A 边界 → 不动" "$(cool)" "7"

setup; setb current_now 1900000; setb voltage_now 8400000; run_cool 1
chk "8.4V/1.9A=15.9W → 功率够就不动" "$(cool)" "7"

setup
printf 'cool_unlock=0\n' >>"$BASE/data/state.conf"
run_cool 1
chk "cool_unlock=0 → 不动" "$(cool)" "7"

setup; mkdir -p "$BASE/data/run"; printf '10000|3\n' >"$BASE/data/run/cool.bad"; run_cool 1
chk "连续 3 次失败已拉黑 → 不动" "$(cool)" "7"

setup; mkdir -p "$BASE/data/run"; printf '10000|2\n' >"$BASE/data/run/cool.bad"; run_cool 1
chk "只失败 2 次 → 仍可尝试，写 0" "$(cool)" "0"

setup; mkdir -p "$BASE/data/run"; printf '20000|3\n' >"$BASE/data/run/cool.bad"; run_cool 1
chk "cool.bad 是上次开机的（uptime 超前）→ 作废，写 0" "$(cool)" "0"

setup; rm -f "$ROOT/oplus/battery/cool_down"; run_cool 1
chk "无 cool_down 节点不报错" "$?" "0"

echo "[3] 复查：20 秒后功率没起来就还原并拉黑"
setup; run_two 1500000
chk "功率没变（5.1W→5.1W）→ 还原 7" "$(cool)" "7"
chk "回退后记了失败次数" "$(cut -d'|' -f2 "$BASE/data/run/cool.bad" 2>/dev/null)" "1"
chk "回退后清掉 orig" "$([ -f "$BASE/data/run/cool.orig" ] && echo yes || echo no)" "no"
chk "第 1 次失败 → 写冷却 120 秒" "$(cut -d'|' -f2 "$BASE/data/run/cool.wait" 2>/dev/null)" "120"

setup; run_two 2200000
chk "功率起来（5.1W→7.5W）→ 保持 0" "$(cool)" "0"
chk "生效后不留 orig" "$([ -f "$BASE/data/run/cool.orig" ] && echo yes || echo no)" "no"
chk "生效不拉黑" "$([ -f "$BASE/data/run/cool.bad" ] && echo yes || echo no)" "no"

# 重启之后：orig 里留着写前功率（第 4 列），复查要用它，不能拿进程内变量当基线
setup; run_cool 1
setcool 0
printf '%s|7|1|5\n' "$ROOT/oplus/battery/cool_down" >"$BASE/data/run/cool.orig"
run_cool 1
chk "跨重启复查（5.1W 没起来）→ 还原原值" "$(cool)" "7"

# 系统重压：第一轮写 0 后，系统把档位改成 3；复查功率没起来也不该算我们失败
run_repress() {
    SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
    SD_BL=$ROOT/bl SD_FB=$ROOT/none MODDIR=$MOD \
    sh -c 'export SD_FAKE_UP=10000
           . "$MODDIR/lib/qc.sh"; sd_state_load; _sd_st_loaded=1; _sd_screen_on=1
           sd_cool_tick
           n=$(qc_up)
           sed "s/^\([^|]*|[^|]*|\)[0-9]*/\1$((n - 30))/" "$SD_COOL_ORIG" >"$SD_COOL_ORIG.t" 2>/dev/null && mv "$SD_COOL_ORIG.t" "$SD_COOL_ORIG"
           printf "3\n" >"$SD_OPLUS_CHG/cool_down"
           printf "1500000\n" >"$SD_PS/battery/current_now"
           sd_cool_tick' 2>/dev/null
}
setup; run_repress
chk "系统重压回 3 → 保持 3（不擅自还原）" "$(cool)" "3"
chk "系统重压不计失败" "$([ -f "$BASE/data/run/cool.bad" ] && echo yes || echo no)" "no"
chk "系统重压 → 写 60 秒冷却" "$(cut -d'|' -f2 "$BASE/data/run/cool.wait" 2>/dev/null)" "60"

# 冷却期内不再写（即使 cool_down 又被写成 3）
SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
SD_BL=$ROOT/bl SD_FB=$ROOT/none MODDIR=$MOD \
sh -c 'export SD_FAKE_UP=10000
       . "$MODDIR/lib/qc.sh"; sd_state_load; _sd_st_loaded=1; _sd_screen_on=1; sd_cool_tick' 2>/dev/null
chk "冷却期内保持 3 不再写" "$(cool)" "3"

# 连续 3 次真失败才拉黑
setup
i=0
while [ "$i" -lt 3 ]; do
    i=$((i + 1))
    run_two 1500000
    # 清掉上一轮的冷却，模拟冷却到期后重试
    rm -f "$BASE/data/run/cool.wait"
    setcool 7
done
chk "连续 3 次失败 → 拉黑，档位保持 7" "$(cool)" "7"
chk "拉黑文件记满 3 次" "$(cut -d'|' -f2 "$BASE/data/run/cool.bad" 2>/dev/null)" "3"

echo "[4] 日志与幂等"
run_seq() {
    SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
    SD_BL=$ROOT/bl SD_FB=$ROOT/none MODDIR=$MOD \
    sh -c '. "$MODDIR/lib/qc.sh"; sd_state_load; _sd_st_loaded=1
           sd_cool_tick
           [ -n "$1" ] && printf "%s\n" "$1" >"$SD_OPLUS_CHG/cool_down"
           sd_cool_tick' _ "$1" 2>/dev/null
}
logc() { grep -ac 'cool=' "$BASE/data/log.txt" 2>/dev/null || echo 0; }

setup; setcool 7; run_seq ""
# 一条是档位 7 的归因，一条是解锁动作；第二轮写成 0 之后不再重复记
chk "两轮只记 2 条（归因 + 解锁）" "$(logc)" "2"

setup; setcool 7; run_seq 3
chk "档位 7→3 记 2 条" "$(logc)" "2"

chk "日志里有解锁动作与原值" \
    "$(grep -a '降流解锁：cool_down 7 → 0' "$BASE/data/log.txt" | wc -l | tr -d ' ')" "1"

echo "[5] 亮屏快充 FCC 死区"
# 驱动自己也在动态算 FCC；贴目标值反复覆盖会让电流在两档间跳成锯齿。
FCC=$ROOT/oplus_chg/battery/chg_current_max
run_scr() {
    SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
    SD_CURR_NODES=$FCC SD_BL=$ROOT/bl SD_FB=$ROOT/none MODDIR=$MOD \
    sh -c '. "$MODDIR/lib/qc.sh"; sd_state_load; _sd_st_loaded=1; _sd_screen_on=1; sd_scr_apply >/dev/null; cat "$SD_CURR_NODES"' 2>/dev/null
}

setup; mkdir -p "$BASE/data/run" "$ROOT/oplus_chg/battery"
printf '3000\n' >"$BASE/data/run/fcc.norm"
printf '2400\n' >"$FCC"
chk "2400 在死区内 → 不写" "$(run_scr | tr -d ' \r\n')" "2400"

setup; mkdir -p "$BASE/data/run" "$ROOT/oplus_chg/battery"
printf '3000\n' >"$BASE/data/run/fcc.norm"
printf '2000\n' >"$FCC"
chk "2000 低于 3/4 → 写回 3000" "$(run_scr | tr -d ' \r\n')" "3000"

setup; mkdir -p "$BASE/data/run" "$ROOT/oplus_chg/battery"
printf '2000\n' >"$BASE/data/run/fcc.norm"
printf '2300\n' >"$FCC"
chk "2300 已超目标 → 不动" "$(run_scr | tr -d ' \r\n')" "2300"

# 熔断残留
_stale=""
for _f in sd_sentinel_guard sd_guard_read_v sd_batt_guard_v sd_batt_best_v \
          sd_sentinel_best_v SD_BATT_HARD SD_UNLOCK_HARD; do
    grep -q "$_f" "$MOD/lib/qc.sh" 2>/dev/null && _stale="$_stale $_f"
done
chk "熔断读数链与硬上限常量已删净" "$_stale" ""
if grep -q 'battery_limit' "$MOD/lib/qc.sh" 2>/dev/null; then
    bad "battery_limit 仍在（应已删除）"
else
    ok "battery_limit 配置项已删除"
fi

echo
echo "结果：通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
