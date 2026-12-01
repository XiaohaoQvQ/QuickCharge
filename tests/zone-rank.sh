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

echo
echo "结果：通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
