#!/bin/sh
# 电池温区优选单元测试：batt-therm 是连接器侧，不能当电芯用用法：sh tests/zone-rank.sh
set -u
BASE=/tmp/qcz
ROOT=$BASE/zt
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望 $3，实际 $2）"; fi; }

MOD=$(cd "$(dirname "$0")/.." && pwd)

mkz() { mkdir -p "$ROOT/$1"; printf '%s\n' "$2" >"$ROOT/$1/type"; printf '%s\n' "$3" >"$ROOT/$1/temp"; }

setup() {
    rm -rf "$BASE"
    mkdir -p "$BASE/data" "$BASE/ps/battery" "$ROOT"
    printf 'Charging\n' >"$BASE/ps/battery/status"
    printf '34000\n'    >"$BASE/ps/battery/temp"
    printf '40\n'       >"$BASE/ps/battery/capacity"
}

# 输出：<zone 名> <type>
pick_zone() {
    SD_DATA=$BASE/data SD_PS=$BASE/ps SD_ZONE_GLOB="$ROOT/thermal_zone*" MODDIR=$MOD \
    sh -c '. "$MODDIR/lib/qc.sh"; _sd_scanned=0
           sd_pick_batt_zone_v && printf "%s %s" "${_sd_rv##*/}" "$_sd_sent_type"' 2>/dev/null
}

# 输出：选中温区的温度
pick_temp() {
    SD_DATA=$BASE/data SD_PS=$BASE/ps SD_ZONE_GLOB="$ROOT/thermal_zone*" MODDIR=$MOD \
    sh -c '. "$MODDIR/lib/qc.sh"; _sd_scanned=0
           sd_pick_batt_zone_v || exit 1
           sd_sentinel_temp_v "$_sd_rv" && printf "%s" "$_sd_rv"' 2>/dev/null
}

# 输出：电池真实温度。
pick_real() {
    SD_DATA=$BASE/data SD_PS=$BASE/ps SD_ZONE_GLOB="$ROOT/thermal_zone*" MODDIR=$MOD \
    sh -c '. "$MODDIR/lib/qc.sh"; sd_batt_real_v && printf "%s" "$_sd_rv"' 2>/dev/null
}

echo "[1] 电芯与连接器同时存在"
setup
mkz thermal_zone0 battery    34000
mkz thermal_zone1 batt-therm 48000
chk "选中 battery 而非 batt-therm" "$(pick_zone)" "thermal_zone0 battery"
chk "温度取电芯 34℃"              "$(pick_temp)" "34"

echo "[2] 只有连接器侧（比电量计高 14℃）"
setup
mkz thermal_zone1 batt-therm 48000
chk "温区仍是 batt-therm" "$(pick_zone)" "thermal_zone1 batt-therm"
chk "真实温度仍取电量计 34℃" "$(pick_real)" "34"

echo "[3] 关 core 时不能把还开着的 noncore 一起拔掉（两者清单重叠）"
reapply() {
    rm -f "$BASE/data/reapply.out"
    SD_DATA=$BASE/data MODDIR=$MOD sh -c '
        . "$MODDIR/lib/qc.sh"
        # 函数内部把 apply 的输出重定向掉了，只能落到文件里看
        sd_spoof_apply() { printf "%s=%s " "$1" "$2" >>"$SD_DATA/reapply.out"; }
        printf "%s\n" core_temp=50 noncore_temp=45 >"$SD_STATE" || exit 1
        sd_state_load || exit 1
        _sd_spoof_reapply_others "$1"' _ "$1" 2>/dev/null
    cat "$BASE/data/reapply.out" 2>/dev/null
}
setup
chk "关 core 后 noncore 被重挂" "$(reapply core)" "noncore=45 "
chk "关 noncore 后 core 被重挂" "$(reapply noncore)" "core=50 "
reapply_off() {
    rm -f "$BASE/data/r3.out"
    SD_DATA=$BASE/data MODDIR=$MOD sh -c '
        . "$MODDIR/lib/qc.sh"
        sd_spoof_apply() { printf "%s " "$1" >>"$SD_DATA/r3.out"; }
        printf "%s\n" core_temp=off noncore_temp=off >"$SD_STATE" || exit 1
        sd_state_load || exit 1
        _sd_spoof_reapply_others "$1"' _ "$1" 2>/dev/null
    cat "$BASE/data/r3.out" 2>/dev/null
}
chk "两个都关时不做多余挂载" "$(reapply_off core)" ""

echo
echo "结果：通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
