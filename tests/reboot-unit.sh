#!/bin/sh
# 跨开机状态单测：uptime 时间戳残留、cool.orig 误还原、boost 与红线互斥。
# 用法：sh tests/reboot-unit.sh
export SD_TESTING=1   # qc_up 只在这个开关下认 SD_FAKE_UP
set -u
BASE=/tmp/qcr
ROOT=$BASE/root
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望 $3，实际 $2）"; fi; }

MOD=$(cd "$(dirname "$0")/.." && pwd)

setup() {
    rm -rf "$BASE"
    mkdir -p "$ROOT/ps/battery" "$ROOT/oplus/battery" "$ROOT/bl/panel0-backlight" "$BASE/data/run"
    printf 'Charging\n'    >"$ROOT/ps/battery/status"
    printf '4200000\n'     >"$ROOT/ps/battery/voltage_now"
    printf -- '-8000000\n' >"$ROOT/ps/battery/current_now"
    printf '4711\n'        >"$ROOT/oplus/battery/cool_down"
    chmod 644 "$ROOT/oplus/battery/cool_down"
    printf '2400\n'        >"$ROOT/oplus/battery/bcc_current"
    printf '512\n'         >"$ROOT/bl/panel0-backlight/actual_brightness"
    cat >"$BASE/data/state.conf" <<'EOF'
temp_mode=static
shell_temp=30
log_level=3
boost=1
boost_ma=0
cool_unlock=1
EOF
}

# 在子 shell 里带环境跑一段代码；$1 = SD_FAKE_UP
runq() {
    SD_FAKE_UP="$1" SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
    SD_BL=$ROOT/bl SD_FB=$ROOT/none MODDIR=$MOD \
    sh -c '. "$MODDIR/lib/qc.sh"; sd_state_load; _sd_st_loaded=1; _sd_screen_on=1; '"$2" 2>/dev/null
}

echo "[1] UFCS 退避：上一次开机写的戳不能挡住这次"
setup
printf '10000 120\n' >"$BASE/data/run/ufcs.soft"      # 上次开机用到 10000 秒
chk "uptime 100 < 戳 10000 → 放行" "$(runq 100 'sd_uf_soft_ok; echo "ok=$?"' | tr -d '\r')" "ok=0"
chk "放行后文件被清掉" "$(runq 100 'sd_uf_soft_ok >/dev/null; [ -f "$SD_UF_SOFT" ] && echo yes || echo no' | tr -d '\r')" "no"

setup
printf '100 120\n' >"$BASE/data/run/ufcs.soft"        # 本次开机 200 秒，才过 100 秒
chk "同一次开机 100→200 秒未到 120 → 继续退避" "$(runq 200 'sd_uf_soft_ok; echo "ok=$?"' | tr -d '\r')" "ok=1"
chk "未到时间不删文件" "$(runq 200 '[ -f "$SD_UF_SOFT" ] && echo yes || echo no' | tr -d '\r')" "yes"

setup
printf '10000 300\n' >"$BASE/data/run/ufcs.cool"
chk "UFCS 冷却戳跨开机 → 放行" "$(runq 100 'sd_uf_cool_ok; echo "ok=$?"' | tr -d '\r')" "ok=0"
chk "冷却文件被清掉" "$(runq 100 'sd_uf_cool_ok >/dev/null; [ -f "$SD_UF_COOL" ] && echo yes || echo no' | tr -d '\r')" "no"

setup
printf '10000 120\n' >"$BASE/data/run/ufcs.soft"
printf '10000 300\n' >"$BASE/data/run/ufcs.cool"
runq 100 'sd_uf_recover' >/dev/null
chk "启动自检把两个戳都清掉" "$(ls "$BASE/data/run" 2>/dev/null | grep -c '^ufcs\.\(soft\|cool\)$')" "0"

echo "[2] 覆盖层补挂计数跨开机作废"
setup
printf '10000 1\n' >"$BASE/data/run/mw.state"
# 只验证计数被识别为过期：now < last 时应重置为 60 秒间隔
chk "mw.state 被识别为上次开机（now<last）" \
    "$(runq 100 'now=$(qc_up); read -r last n <"$SD_RUN/mw.state"; [ "$now" -lt "$last" ] && echo stale || echo same' | tr -d '\r')" "stale"

echo "[3] cool.orig：只在当前值仍是 0 时还原"
setup
printf '%s|7|100\n' "$ROOT/oplus/battery/cool_down" >"$BASE/data/run/cool.orig"
printf '0\n' >"$ROOT/oplus/battery/cool_down"
runq 100 'sd_cool_restore' >/dev/null
chk "当前是 0 → 还原成 7" "$(cat "$ROOT/oplus/battery/cool_down" | tr -d ' \r\n')" "7"

setup
printf '%s|7|100\n' "$ROOT/oplus/battery/cool_down" >"$BASE/data/run/cool.orig"
printf '3\n' >"$ROOT/oplus/battery/cool_down"
runq 100 'sd_cool_restore' >/dev/null
chk "当前已是 3（驱动改过）→ 不覆盖" "$(cat "$ROOT/oplus/battery/cool_down" | tr -d ' \r\n')" "3"

echo "[4] cool.orig 跨开机：走「重启过」而不是「复查功率」"
setup
printf '%s|7|10000|50\n' "$ROOT/oplus/battery/cool_down" >"$BASE/data/run/cool.orig"
printf '0\n' >"$ROOT/oplus/battery/cool_down"
runq 100 'sd_cool_tick' >/dev/null
# 重启后驱动多半已把档位重置：读到的 0 更可能是系统自己设的，
# 不能把上次开机的旧档位压回去。这里只丢弃备份。
chk "uptime 100 < at 10000 → 不写回过期档位" "$(cat "$ROOT/oplus/battery/cool_down" | tr -d ' \r\n')" "0"
chk "备份已丢弃" "$([ -f "$BASE/data/run/cool.orig" ] && echo yes || echo no)" "no"
chk "不写 cool.bad（不是「没效果」）" "$([ -f "$BASE/data/run/cool.bad" ] && echo yes || echo no)" "no"

echo "[5] 时间基准"
setup
chk "SD_FAKE_UP=4321 → _sd_up 返回 4321" "$(runq 4321 'echo $(_sd_up)' | tr -d '\r')" "4321"
chk "_sd_now 仍是墙钟（中值滤波按 60 秒窗口用它）" \
    "$(runq 4321 'v=$(_sd_now); [ "$v" -gt 1000000000 ] && echo wall || echo notwall' | tr -d '\r')" "wall"

echo "[6] boost 与电压红线互斥"
setup
printf '3120\n' >"$BASE/data/run/boost.tgt"
: >"$BASE/data/run/ovp.hold"
runq 100 'sd_boost_hold; echo "cur=$(cat "$SD_OPLUS_CHG/bcc_current" | tr -d "\r\n")"' >/dev/null
chk "ovp.hold 存在 → 不写 FCC" "$(cat "$ROOT/oplus/battery/bcc_current" | tr -d ' \r\n')" "2400"
rm -f "$BASE/data/run/ovp.hold"
runq 100 'sd_boost_hold' >/dev/null
chk "解锁后恢复写 FCC" "$(cat "$ROOT/oplus/battery/bcc_current" | tr -d ' \r\n')" "3120"

echo "[7] boost 写失败计数不跨轮累积"
# chmod 444 对 root 无效，这里用静态断言：_bt_fail 必须是局部变量，
# 否则第一次失败后整个进程生命周期都走失败分支（审计报告第 4 条）。
chk "_bt_fail 每轮从 0 开始（局部变量）" \
    "$(grep -c 'local tgt cur _bt_fail=0' "$MOD/lib/feat/scr.sh")" "1"

setup
printf '3120\n' >"$BASE/data/run/boost.tgt"
runq 100 'sd_boost_hold' >/dev/null
chk "正常写入目标值" "$(cat "$ROOT/oplus/battery/bcc_current" | tr -d ' \r\n')" "3120"
chk "成功写入不产生 try 计数" "$(cat "$BASE/data/run/boost.try" 2>/dev/null | tr -d ' \r\n')" ""

echo "[8] 电压红线锁存期间亮屏快充不写 FCC"
setup
printf '3000\n' >"$BASE/data/run/fcc.norm"
printf '2000\n' >"$ROOT/oplus/battery/bcc_current"
: >"$BASE/data/run/ovp.hold"
runq 100 'sd_scr_tick' >/dev/null
chk "有红线：FCC 保持 2000" "$(cat "$ROOT/oplus/battery/bcc_current" | tr -d ' \r\n')" "2000"
rm -f "$BASE/data/run/ovp.hold"
runq 100 'sd_scr_tick' >/dev/null
chk "解锁后：顶回 3000" "$(cat "$ROOT/oplus/battery/bcc_current" | tr -d ' \r\n')" "3000"

echo "[9] 覆盖层重建节流跨开机"
setup
printf '10000\n' >"$BASE/data/run/ovr.try"
chk "ovr.try 是上次开机记的 → 允许重建" \
    "$(runq 100 'sd_ovr_rebuild_guard; echo "ok=$?"' | tr -d '\r')" "ok=0"
printf '100\n' >"$BASE/data/run/ovr.try"
chk "同一次开机 20 秒内 → 拒绝" \
    "$(runq 110 'sd_ovr_rebuild_guard; echo "ok=$?"' | tr -d '\r')" "ok=1"

echo "[10] SD_FAKE_UP 需要 SD_TESTING=1 才生效"
setup
chk "只有 SD_FAKE_UP 时按真实 uptime" \
    "$(env -u SD_TESTING SD_FAKE_UP=4321 SD_DATA=$BASE/data MODDIR=$MOD \
       sh -c '. "$MODDIR/lib/qc.sh"; v=$(qc_up); [ "$v" = 4321 ] && echo fake || echo real' 2>/dev/null | tr -d '\r')" \
    "real"
chk "带上 SD_TESTING=1 才认" \
    "$(SD_FAKE_UP=4321 SD_DATA=$BASE/data MODDIR=$MOD \
       sh -c '. "$MODDIR/lib/qc.sh"; v=$(qc_up); [ "$v" = 4321 ] && echo fake || echo real' 2>/dev/null | tr -d '\r')" \
    "fake"

echo
printf '结果：通过 %s，失败 %s\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
