#!/bin/sh
# 功率助推（boost）单元测试：假 sysroot + 直接调用函数。用法：sh tests/boost-unit.sh
export SD_TESTING=1   # qc_up 只在这个开关下认 SD_FAKE_UP
set -u
BASE=/tmp/qcb
ROOT=$BASE/root
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望 $3，实际 $2）"; fi; }

MOD=$(cd "$(dirname "$0")/.." && pwd)

setup() {
    rm -rf "$BASE"
    mkdir -p "$ROOT/ps/battery" "$ROOT/ps/usb" "$ROOT/oplus/battery" \
             "$ROOT/bl/panel0-backlight" "$BASE/data/run"
    printf 'Charging\n'    >"$ROOT/ps/battery/status"
    printf '4200000\n'     >"$ROOT/ps/battery/voltage_now"
    printf '%s\n' "-8000000" >"$ROOT/ps/battery/current_now"
    printf '2400\n'        >"$ROOT/oplus/battery/bcc_current"
    printf '3000\n'        >"$ROOT/oplus/battery/bcc_max"
    printf '512\n'         >"$ROOT/bl/panel0-backlight/actual_brightness"
    cat >"$BASE/data/state.conf" <<'EOF'
temp_mode=static
shell_temp=30
log_level=3
boost=1
boost_ma=0
EOF
}

# 每轮新起子 shell；_sd_boost_at 归零跳过 20 秒节流
run_boost() {
    SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
    SD_BL=$ROOT/bl SD_FB=$ROOT/none MODDIR=$MOD \
    sh -c 'export SD_FAKE_UP=10000
           . "$MODDIR/lib/qc.sh"; sd_state_load; _sd_st_loaded=1; _sd_screen_on=1
           _sd_boost_at=0
           sd_boost_tick' 2>/dev/null
}
run_hold() {
    SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
    SD_BL=$ROOT/bl SD_FB=$ROOT/none MODDIR=$MOD \
    sh -c '. "$MODDIR/lib/qc.sh"; sd_state_load; _sd_st_loaded=1
           sd_boost_hold' 2>/dev/null
}
tgt()  { cat "$BASE/data/run/boost.tgt" 2>/dev/null | tr -d ' \r\n'; }
fcc()  { cat "$ROOT/oplus/battery/bcc_current" | tr -d ' \r\n'; }
amp()  { printf '%s\n' "$1" >"$ROOT/ps/battery/current_now"; }

echo "[1] 首档：当前值 +30%"
setup; run_boost
chk "2400mA → 3120mA" "$(tgt)" "3120"
chk "best 记住起点" "$(cat "$BASE/data/run/boost.best" 2>/dev/null)" "2400"
chk "功率基线 33.6W（336，0.1W 单位）" "$(cat "$BASE/data/run/boost.pwr" 2>/dev/null)" "336"

echo "[2] 保持：驱动改回原值后补写"
setup; run_boost; printf '2400\n' >"$ROOT/oplus/battery/bcc_current"
run_hold
chk "被改回 2400 → 补到 3120" "$(fcc)" "3120"
chk "原值备份到 boost.orig" "$(cut -d'|' -f2 "$BASE/data/run/boost.orig" 2>/dev/null)" "2400"

setup; run_boost
run_hold
chk "已经达到目标 → 不再写" "$(fcc)" "3120"

echo "[3] 功率涨了：继续加档"
setup; run_boost
amp -9000000; run_boost           # 8A→9A，33.6W→37.8W
chk "涨 4.2W → 目标 3494（3120×1.12）" "$(tgt)" "3494"
chk "best 更新到 3120" "$(cat "$BASE/data/run/boost.best" 2>/dev/null)" "3120"
chk "功率基线更新到 378" "$(cat "$BASE/data/run/boost.pwr" 2>/dev/null)" "378"

echo "[4] 功率没涨：回退并锁定"
setup; run_boost
amp -8100000; run_boost           # 8A→8.1A 只涨 0.4W，不够 2W
chk "回退到 best 2400" "$(tgt)" "2400"
chk "落锁" "$([ -f "$BASE/data/run/boost.lock" ] && echo yes || echo no)" "yes"
amp -12000000; run_boost
chk "锁定后不再加档（功率再涨也不动）" "$(tgt)" "2400"

echo "[5] 上限与边界"
setup; printf '11000\n' >"$ROOT/oplus/battery/bcc_current"
run_boost
chk "11000 → 封顶 12000" "$(tgt)" "12000"
setup; printf '12000\n' >"$ROOT/oplus/battery/bcc_current"
run_boost
chk "已到 12000 → 不建目标" "$(tgt)" ""
setup; printf '600\n' >"$ROOT/oplus/battery/bcc_current"
run_boost
chk "600 < 800（预充）→ 不动" "$(tgt)" ""
setup; printf '2400\n' >"$ROOT/oplus/battery/bcc_current"
run_boost
chk "2400（12V 档）→ 提到 3120" "$(tgt)" "3120"

echo "[6] 开关与场景"
setup; sed -i 's/^boost=1$/boost=0/' "$BASE/data/state.conf"; run_boost
chk "boost=0 → 不建目标" "$(tgt)" ""
setup; run_boost; sed -i 's/^boost=1$/boost=0/' "$BASE/data/state.conf"; run_boost
chk "中途关闭 → 清掉目标" "$(tgt)" ""

setup; printf 'Discharging\n' >"$ROOT/ps/battery/status"; run_boost
chk "未充电 → 不建目标" "$(tgt)" ""
setup; run_boost; printf 'Discharging\n' >"$ROOT/ps/battery/status"; run_boost
chk "拔线 → 清掉目标" "$(tgt)" ""
chk "拔线 → 原值写回节点" "$(fcc)" "2400"

echo "[6b] 温度模式 off：boost 一起停"
setup; sed -i 's/^temp_mode=static$/temp_mode=off/' "$BASE/data/state.conf"; run_boost
chk "temp_mode=off → 不建目标" "$(tgt)" ""
setup; run_boost; sed -i 's/^temp_mode=static$/temp_mode=off/' "$BASE/data/state.conf"; run_boost
chk "中途转 off → 清掉目标" "$(tgt)" ""

echo "[7] 手动指定目标"
setup; sed -i 's/^boost_ma=0$/boost_ma=5000/' "$BASE/data/state.conf"; run_boost
chk "boost_ma=5000 → 目标 5000" "$(tgt)" "5000"
run_hold
chk "保持时写到 5000" "$(fcc)" "5000"
setup; sed -i 's/^boost_ma=0$/boost_ma=99999/' "$BASE/data/state.conf"; run_boost
chk "超出范围 → 按默认 0（自动爬坡）" "$(tgt)" "3120"

echo "[8] 电压红线锁存期间不插手"
setup; run_boost; rm -f "$BASE/data/run/boost.tgt"; : >"$BASE/data/run/ovp.hold"
run_boost
chk "ovp.hold 存在 → 不建目标" "$(tgt)" ""
rm -f "$BASE/data/run/ovp.hold"
run_boost
chk "解锁后恢复" "$(tgt)" "3120"

echo
printf '结果：通过 %s，失败 %s\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
