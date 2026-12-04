#!/bin/sh
# 阶段 4：CLI 全集与四个阶段入口（install / post-fs-data / service / uninstall）。
# 与 c-test.sh 一样在假 sysroot 上跑，不碰宿主机。
set -u

BIN=${1:-/tmp/qcmon_x86}
BASE=/tmp/qccli
ROOT=$BASE/root
SHIM=$BASE/shim
PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }

z() { echo "$ROOT/sys/class/thermal/$1"; }
mkz() {
    mkdir -p "$(z "$1")"
    printf '%s\n' "$2" >"$(z "$1")/type"
    printf '%s\n' "$3" >"$(z "$1")/temp"
}

setup() {
    if [ -r /proc/self/mountinfo ]; then
        awk -v b="$BASE/" 'index($4, b) == 1 { print $5 }' /proc/self/mountinfo 2>/dev/null |
            while IFS= read -r _mp; do umount -l "$_mp" 2>/dev/null; done
    fi
    rm -rf "$BASE"
    mkdir -p "$BASE/spoof" "$BASE/data/run" "$BASE/mod" "$BASE/adb" "$SHIM" \
             "$ROOT/sys/class/thermal" "$ROOT/sys/class/power_supply/battery" \
             "$ROOT/sys/class/power_supply/usb" "$ROOT/sys/class/backlight/panel0-backlight" \
             "$ROOT/sys/class/graphics/fb0" "$ROOT/sys/module/oplus_chg/parameters" \
             "$ROOT/sys/class/oplus_chg/battery" "$ROOT/proc" "$ROOT/vendor/etc"

    mkz thermal_zone0 battery    34000
    mkz thermal_zone1 shell_back 33000
    mkz thermal_zone2 cpu-0-0    45000
    mkz thermal_zone3 xo-therm   36000
    : >"$(z thermal_zone1)/emul_temp"

    printf 'Charging\n' >"$ROOT/sys/class/power_supply/battery/status"
    printf '34000\n'    >"$ROOT/sys/class/power_supply/battery/temp"
    printf '40\n'       >"$ROOT/sys/class/power_supply/battery/capacity"
    printf '4219000\n'  >"$ROOT/sys/class/power_supply/battery/voltage_now"
    printf -- '-3000\n' >"$ROOT/sys/class/power_supply/battery/current_now"
    printf '3000000\n'  >"$ROOT/sys/class/power_supply/battery/constant_charge_current_max"
    printf '3000000\n'  >"$ROOT/sys/class/power_supply/battery/current_max"
    printf '8850000\n'  >"$ROOT/sys/class/power_supply/usb/voltage_now"
    printf '2000000\n'  >"$ROOT/sys/class/power_supply/usb/current_max"
    printf 'USB_DCP\n'  >"$ROOT/sys/class/power_supply/usb/type"
    printf '0\n'        >"$ROOT/sys/class/backlight/panel0-backlight/actual_brightness"
    printf '0\n'        >"$ROOT/sys/class/graphics/fb0/blank"
    printf '0\n'        >"$ROOT/sys/module/oplus_chg/parameters/ignore_screen_state"
    printf '0\n'        >"$ROOT/sys/class/oplus_chg/battery/cool_down"
    printf '0\n'        >"$ROOT/sys/class/oplus_chg/battery/voocchg_ing"
    printf '14\n'       >"$ROOT/sys/class/oplus_chg/battery/charge_technology"
    printf '0\n'        >"$ROOT/proc/shell-temp"
    printf '1234.56 900.0\n' >"$ROOT/proc/uptime"
    printf '<Enable>1</Enable>\n' >"$ROOT/vendor/etc/sys_thermal_config.xml"

    printf 'id=quickcharge\nname=QC\nversion=3.2.23-c\nversionCode=3022300\nchannel=c\ndescription=old\n' \
        >"$BASE/mod/module.prop"

    cat >"$SHIM/getprop" <<'EOS'
#!/bin/sh
case "$1" in
  ro.product.odm.manufacturer) echo OPPO ;;
  ro.product.manufacturer)     echo OPPO ;;
  ro.vendor.oplus.market.name) echo PHZ110 ;;
  ro.product.model)            echo PHZ110 ;;
  ro.soc.model)                echo sm8650 ;;
  ro.build.version.release)    echo 15 ;;
  sys.boot_completed)          echo 1 ;;
  channel)                     echo c ;;
  *) echo "" ;;
esac
EOS
    printf '#!/bin/sh\necho "$@" >>%s/am.log\n' "$BASE" >"$SHIM/am"
    chmod +x "$SHIM/getprop" "$SHIM/am"

    cat >"$BASE/data/state.conf" <<EOF
temp_mode=static
shell_temp=25
core_temp=off
noncore_temp=off
tick=5
log_level=2
hz=off
hz_hard=0
batt_spoof=off
defrev=6
EOF
}

run() {
    PATH=$SHIM:$PATH SD_DATA=$BASE/data SD_SYSROOT=$ROOT SD_MODDIR=$BASE/mod \
    SD_SPOOF_DIR=$BASE/spoof SD_BL=$ROOT/sys/class/backlight \
    SD_ADB=$BASE/adb SD_NO_DAEMON=1 $BIN "$@"
}

echo "[1] status / json / power"
setup
run status | grep -q '模式'                && ok "status 表头"        || bad "status"
J=$(run json)
echo "$J" | python3 -c 'import json,sys; json.load(sys.stdin)' >/dev/null 2>&1 \
                                          && ok "json 可解析"        || bad "json 可解析"
miss=0
for k in version mode shell_temp shell_set target core noncore sentinel real real_src \
         screen screen_mode screen_base batt_spoof batt_real unlock proto uf uf_auto \
         uf_ma uf_mv uf_t uf_tgt log_level tick mounted daemon daemon_age boot_count \
         safety hz hz_now hz_hard hz_state hz_list charging zones mount_mode mm_name \
         nm_files module_state module_why; do
    echo "$J" | python3 -c "import json,sys;d=json.load(sys.stdin);sys.exit(0 if '$k' in d else 1)" 2>/dev/null \
        || { bad "json 缺键 $k"; miss=$((miss + 1)); }
done
[ "$miss" = 0 ] && ok "json 39 个键齐全"
P=$(run power)
echo "$P" | python3 -c 'import json,sys;d=json.load(sys.stdin);assert d["ma"] is not None and d["mv"]>3000' \
                                          && ok "power 有电流/电压"   || bad "power 数值"
echo "$P" | grep -q '"cells":'            && ok "power 带电芯数"      || bad "power cells"

echo "[2] 设置类子命令"
run temp static 27 >/dev/null
grep -q '^shell_temp=27' "$BASE/data/state.conf"  && ok "temp static 27"   || bad "temp static"
run base 30 >/dev/null
grep -q '^shell_temp=30' "$BASE/data/state.conf"  && ok "base 30"          || bad "base"
run core 50 >/dev/null
grep -q '^core_temp=50' "$BASE/data/state.conf"   && ok "core 50"          || bad "core 50"
run core off >/dev/null
grep -q '^core_temp=off' "$BASE/data/state.conf"  && ok "core off"         || bad "core off"
run noncore 55 >/dev/null
grep -q '^noncore_temp=55' "$BASE/data/state.conf" && ok "noncore 55"      || bad "noncore"
run batt 35 >/dev/null
grep -q '^batt_spoof=35' "$BASE/data/state.conf"  && ok "batt 35"          || bad "batt 35"
run batt off >/dev/null
grep -q '^batt_spoof=off' "$BASE/data/state.conf" && ok "batt off"         || bad "batt off"
run unlock on >/dev/null
grep -q '^chg_unlock=1' "$BASE/data/state.conf"   && ok "unlock on"        || bad "unlock on"
run cool on >/dev/null
grep -q '^cool_unlock=1' "$BASE/data/state.conf"  && ok "cool on"          || bad "cool on"
run cells 2 >/dev/null
grep -q '^cells_mode=2' "$BASE/data/state.conf"   && ok "cells 2"          || bad "cells 2"
run pscale 105 >/dev/null
grep -q '^power_scale=105' "$BASE/data/state.conf" && ok "pscale 105"      || bad "pscale"
run level off >/dev/null
grep -q '^log_level=0' "$BASE/data/state.conf"    && ok "level off"        || bad "level off"
run temp off >/dev/null
grep -q '^temp_mode=off' "$BASE/data/state.conf"  && ok "temp off"         || bad "temp off"
run shell 24 >/dev/null
grep -q '^temp_mode=static' "$BASE/data/state.conf" && \
grep -q '^shell_temp=24' "$BASE/data/state.conf"   && ok "shell 24"        || bad "shell 24"
run temp charge >/dev/null
grep -q '^temp_mode=charge' "$BASE/data/state.conf" && ok "temp charge"    || bad "temp charge"

echo "[3] 诊断类"
run tiers | grep -q '充电阶梯诊断' && ok "tiers 表头"  || bad "tiers"
run probe | grep -q '温区自检'     && ok "probe 表头"  || bad "probe"
run env   | grep -q '版本'         && ok "env 表头"    || bad "env"
run diag 2 1 | grep -q 'vusb'      && ok "diag 采样"   || bad "diag"
run snap  | grep -q '已写入日志'    && ok "snap"        || bad "snap"
run help  | grep -q 'json'         && ok "help 含新命令" || bad "help"
run menu >/dev/null 2>&1
[ $? -eq 1 ]                       && ok "menu 无终端拒绝" || bad "menu 无终端"

echo "[4] 四阶段：install"
setup
rm -f "$BASE/data/state.conf"   # 全新安装：默认值应被写进来
OUT=$(run install 2>&1)
echo "$OUT" | grep -q 'Quick Charge  v'  && ok "安装 banner"        || bad "banner"
echo "$OUT" | grep -q '机型'              && ok "机型行"            || bad "机型行"
echo "$OUT" | grep -q '完成，重启后生效'   && ok "完成提示"          || bad "完成提示"
grep -q '^temp_mode=charge' "$BASE/data/state.conf" && ok "默认 temp_mode=charge" || bad "默认 temp_mode"
grep -q '^shell_temp=30'    "$BASE/data/state.conf" && ok "默认 shell_temp=30"   || bad "默认 shell_temp"
grep -q '^cool_unlock=1'    "$BASE/data/state.conf" && ok "默认 cool_unlock=1"   || bad "默认 cool_unlock"
grep -q '^defrev=6'         "$BASE/data/state.conf" && ok "defrev 迁到 6"        || bad "defrev"
[ -s "$BASE/data/need_reboot" ]                     && ok "need_reboot 落盘"     || bad "need_reboot"
grep -q '请重启' "$BASE/mod/module.prop"             && ok "描述写「请重启」"      || bad "描述"
grep -q 'qq.com' "$BASE/am.log" 2>/dev/null         && ok "调起 Q 群"            || bad "Q 群"
[ -f "$BASE/data/moddir" ]                          && ok "moddir 落盘"          || bad "moddir"

echo "[5] 四阶段：post-fs-data"
run post-fs-data >/dev/null 2>&1
grep -q '^1$' "$BASE/data/boot.count"          && ok "boot.count=1"    || bad "boot.count"
grep -q 'step=done' "$BASE/data/phase.pfs"     && ok "phase=done"      || bad "phase"
grep -q 'post-fs-data 完成' "$BASE/data/log.txt" && ok "日志写完"     || bad "日志"
grep -q '| boot |' "$BASE/data/log.txt"        && ok "日志段头"        || bad "段头"
[ -s "$BASE/data/mounts.list" ]                && ok "mounts.list 生成" || bad "mounts.list"

echo "[6] 四阶段：service"
run service >/dev/null 2>&1
grep -q '^0$' "$BASE/data/boot.count"          && ok "service 清零 boot.count" || bad "清零"
grep -q 'service 阶段启动' "$BASE/data/log.txt" && ok "service 段头"          || bad "service 段头"

echo "[7] 安全模式（连续第 4 次开机）"
printf '4\n' >"$BASE/data/boot.count"
run post-fs-data >/dev/null 2>&1
grep -q 'step=safe-mode' "$BASE/data/phase.pfs" && ok "进安全模式"      || bad "安全模式"
[ ! -s "$BASE/data/mounts.list" ]               && ok "安全模式清空清单" || bad "清单未清"

echo "[8] 四阶段：uninstall"
printf '7\n' >"$ROOT/sys/class/oplus_chg/battery/cool_down"
printf '1 3000\n' >"$BASE/data/run/ufcs.lease"
printf '%s|7|123|12\n' "$ROOT/sys/class/oplus_chg/battery/cool_down" >"$BASE/data/run/cool.orig"
printf '123\n' >"$ROOT/sys/class/thermal/thermal_zone1/emul_temp"
printf '7\n'   >"$BASE/data/run/cool.bad"
run uninstall >/dev/null 2>&1
[ ! -d "$BASE/data" ]                                          && ok "数据目录已删"   || bad "数据目录残留"
[ "$(cat "$(z thermal_zone1)/emul_temp" 2>/dev/null)" = "0" ] && ok "emul_temp 归零"  || bad "emul_temp"
[ ! -d "$BASE/spoof" ]                                         && ok "伪装目录已清"   || bad "伪装目录"
[ "$(cat "$ROOT/sys/class/oplus_chg/battery/cool_down" 2>/dev/null)" = "7" ] && \
    ok "cool_down 还原 7"                                      || bad "cool_down 未还原"

echo "结果：通过 $PASS，失败 $FAIL"
[ "$FAIL" = 0 ]
