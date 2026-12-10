#!/bin/sh
# C 守护（qcmon）冒烟测试：在假 sysroot 上跑完整热路径，逐项断言。
set -u

BIN=${1:-/tmp/qcmon_x86}   # 可以是 "qemu-aarch64-static /path/bin"
BASE=/tmp/qct
ROOT=$BASE/root
PASS=0
FAIL=0
ok()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }
chk()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望 $3，实际 $2）"; fi; }
chkn() { if [ "$2" != "$3" ]; then ok "$1"; else bad "$1（不应等于 $3）"; fi; }
has()  { if grep -q "$2" "$3" 2>/dev/null; then ok "$1"; else bad "$1（日志缺：$2）"; fi; }
nhas() { if grep -q "$2" "$3" 2>/dev/null; then bad "$1（日志不该有：$2）"; else ok "$1"; fi; }

z() { echo "$ROOT/sys/class/thermal/$1"; }
mkz() { # name type temp
    mkdir -p "$(z "$1")"
    printf '%s\n' "$2" >"$(z "$1")/type"
    printf '%s\n' "$3" >"$(z "$1")/temp"
}

setup() {
    # 上一节若停在挂载状态，rm -rf 会因 EBUSY 留下残骸；先按 mountinfo 卸干净
    if [ -r /proc/self/mountinfo ]; then
        awk -v b="$BASE/" 'index($4, b) == 1 { print $5 }' /proc/self/mountinfo 2>/dev/null |
            while IFS= read -r _mp; do umount -l "$_mp" 2>/dev/null; done
    fi
    rm -rf "$BASE" 2>/dev/null
    mkdir -p "$BASE/spoof"
    mkdir -p "$ROOT/sys/class/thermal"
    mkdir -p "$ROOT/sys/class/power_supply/battery"
    mkdir -p "$ROOT/sys/class/power_supply/usb"
    mkdir -p "$ROOT/sys/class/backlight/panel0-backlight"
    mkdir -p "$ROOT/sys/class/graphics/fb0"
    mkdir -p "$ROOT/sys/module/oplus_chg/parameters"
    mkdir -p "$ROOT/sys/class/oplus_chg/battery"
    mkdir -p "$ROOT/proc"

    # 温区：电池 / 壳温(可 emul) / 核心 / 板级熔断源 / 热点 / 非温度
    mkz thermal_zone0 battery        34000
    mkz thermal_zone1 shell_back     33000
    mkz thermal_zone2 cpu-0-0        45000
    mkz thermal_zone3 xo-therm       36000
    mkz thermal_zone4 pa            39000
    mkz thermal_zone5 vbat            4000
    mkz thermal_zone6 hw-trip0       60000
    mkz thermal_zone7 bms            34500
    : >"$(z thermal_zone1)/emul_temp"
    chmod 644 "$(z thermal_zone1)/emul_temp"

    printf 'Charging\n' >"$ROOT/sys/class/power_supply/battery/status"
    printf '34000\n'    >"$ROOT/sys/class/power_supply/battery/temp"
    printf '40\n'       >"$ROOT/sys/class/power_supply/battery/capacity"
    printf '3000000\n'  >"$ROOT/sys/class/power_supply/battery/constant_charge_current_max"
    printf '3000000\n'  >"$ROOT/sys/class/power_supply/battery/current_max"
    printf '0\n'        >"$ROOT/sys/class/backlight/panel0-backlight/actual_brightness"
    printf '0\n'        >"$ROOT/sys/class/graphics/fb0/blank"
    printf '0\n'        >"$ROOT/sys/module/oplus_chg/parameters/ignore_screen_state"
    printf '7\n'        >"$ROOT/sys/class/oplus_chg/battery/cool_down"
    chmod 644 "$ROOT/sys/class/oplus_chg/battery/cool_down"
    # 充电快照用到的节点
    printf '8850000\n'  >"$ROOT/sys/class/power_supply/usb/voltage_now"
    printf '2000000\n'  >"$ROOT/sys/class/power_supply/usb/current_max"
    printf 'USB_DCP\n'  >"$ROOT/sys/class/power_supply/usb/type"
    printf '4219000\n'  >"$ROOT/sys/class/power_supply/battery/voltage_now"
    printf -- '-3000\n' >"$ROOT/sys/class/power_supply/battery/current_now"
    printf '0\n'        >"$ROOT/sys/class/oplus_chg/battery/voocchg_ing"
    printf '14\n'       >"$ROOT/sys/class/oplus_chg/battery/charge_technology"
    printf '0\n'        >"$ROOT/proc/shell-temp"
    printf '1234.56 900.0\n' >"$ROOT/proc/uptime"

    mkdir -p "$BASE/data/run" "$BASE/mod"
    MP="$(dirname "$0")/../module.prop"
    [ -f "$MP" ] || MP="$(dirname "$0")/../quickcharge/module.prop"
    cp "$MP" "$BASE/mod/module.prop" 2>/dev/null || \
        printf 'id=quickcharge\nname=Quick Charge\nversion=2.9.44\nversionCode=29440\ndescription=QC\n' >"$BASE/mod/module.prop"
    # qcmon 3.1.14 起校验通道：不是 c 就拒绝启动（防 shell 包里跑 C 守护双写）。
    sed -i 's/^channel=.*/channel=c/' "$BASE/mod/module.prop" 2>/dev/null
    grep -q '^channel=' "$BASE/mod/module.prop" 2>/dev/null || printf 'channel=c\n' >>"$BASE/mod/module.prop"
}

# 基础 state.conf
state() {
    cat >"$BASE/data/state.conf" <<EOF
temp_mode=${1:-static}
shell_temp=${2:-25}
core_temp=${3:-off}
noncore_temp=${4:-off}
tick=5
log_level=4
hz=off
hz_hard=0
batt_spoof=off
defrev=4
EOF
}

run() { # 子命令
    SD_DATA=$BASE/data SD_SYSROOT=$ROOT SD_MODDIR=$BASE/mod \
    SD_SPOOF_DIR=$BASE/spoof SD_BL=$ROOT/sys/class/backlight \
    SD_ADB=$BASE/adb \
    $BIN "$@"
}

# 亮屏 / 息屏
screen_on()  { printf '512\n' >"$ROOT/sys/class/backlight/panel0-backlight/actual_brightness"; }
screen_off() { printf '0\n' >"$ROOT/sys/class/backlight/panel0-backlight/actual_brightness"; }

val() { cat "$1" 2>/dev/null | tr -d ' \r\n'; }

daemon_start() {
    SD_DATA=$BASE/data SD_SYSROOT=$ROOT SD_MODDIR=$BASE/mod \
    SD_SPOOF_DIR=$BASE/spoof SD_BL=$ROOT/sys/class/backlight \
    $BIN >"$BASE/daemon.out" 2>&1 &
    DPID=$!
}

daemon_stop() {
    kill -TERM "$DPID" 2>/dev/null
    i=0
    while kill -0 "$DPID" 2>/dev/null && [ "$i" -lt 40 ]; do
        sleep 0.1; i=$((i + 1))
    done
    kill -KILL "$DPID" 2>/dev/null
    wait "$DPID" 2>/dev/null
}

# 1. 分类
echo "[1] 温区分类与作用域"
setup
state static
out=$(run zones)
echo "$out" | grep -q 'battery  *cls=battery'      && ok "battery 归入 battery"      || bad "battery 分类"
echo "$out" | grep -q 'shell_back .*cls=shell'     && ok "shell_back 归入 shell"     || bad "shell 分类"
echo "$out" | grep -q 'cpu-0-0 .*cls=core'         && ok "cpu-0-0 归入 core"         || bad "core 分类"
echo "$out" | grep -q 'xo-therm .*cls=board'       && ok "xo-therm 归入 board"       || bad "board 分类"
echo "$out" | grep -q 'vbat .*cls=other'           && ok "vbat 归入 other（非温度）"   || bad "vbat 分类"
echo "$out" | grep -q 'hw-trip0 .*cls=other'       && ok "hw-trip0 归入 other"       || bad "hw-trip 分类"

# 2. 壳温目标
echo "[2] 壳温目标计算（static）"
setup
state static 30
screen_on
out=$(run once)
echo "$out" | grep -q 'real=34'  && ok "真实温度取到 34℃" || bad "真实温度：$out"
echo "$out" | grep -q 'out=30' && ok "恒定额定：真实 34℃ 也报 30" || bad "上报温度：$out"
echo "$out" | grep -q 'lim=-'  && ok "不再有限值字段" || bad "仍输出限值：$out"

# 3. static 全链
echo "[3] static 模式：壳温模拟 + 核心伪装"
setup
state static 30 42
screen_on
daemon_start
sleep 6
# 壳温模拟写到 emul_temp
ev=$(val "$(z thermal_zone1)/emul_temp")
[ -n "$ev" ] && [ "$ev" != 0 ] && ok "壳温写入 emul_temp=$ev" || bad "壳温未写入（$ev）"
# core 伪装：cpu-0-0 读到 42℃
cv=$(val "$(z thermal_zone2)/temp")
chk "核心伪装 42℃" "$cv" "42000"
# 电池与板级不该被 core 作用域动到
bv=$(val "$(z thermal_zone0)/temp")
chk "电池温区保持真实" "$bv" "34000"
# 哨兵（battery 优先）没被伪装
gv=$(val "$(z thermal_zone3)/temp")
chk "xo-therm 保持真实" "$gv" "36000"
# 遥测文件
if [ -f "$BASE/data/run/sensor" ]; then
    set -- $(cat "$BASE/data/run/sensor")
    [ $# -eq 7 ] && ok "sensor 七字段：$*" || bad "sensor 字段数 $#"
    chk "sensor 记录 real" "$2" "34"
    chk "sensor 记录 mode" "$6" "static"
else bad "sensor 未生成"; fi
# 心跳必须是 uptime + pid
if [ -f "$BASE/data/run/hb" ]; then
    set -- $(cat "$BASE/data/run/hb")
    [ "$1" -lt 100000 ] && chk "心跳 pid 正确" "$2" "$DPID" || bad "心跳格式：$*"
else bad "hb 未写入"; fi
# USR1 不能把守护打死
kill -USR1 "$DPID" 2>/dev/null
sleep 1
kill -0 "$DPID" 2>/dev/null && ok "USR1 后守护存活" || bad "USR1 杀死了守护"
has "重载信号被处理" "收到重载信号" "$BASE/data/log.txt"
daemon_stop
# 退出还原
cv=$(val "$(z thermal_zone2)/temp")
chk "退出后核心温度还原" "$cv" "45000"
ev=$(val "$(z thermal_zone1)/emul_temp")
chk "退出后壳温归零" "$ev" "0"
has "退出日志" "已还原" "$BASE/data/log.txt"

# 4. charge 模式
echo "[4] charge 模式：插电就接管，不看电量"
setup
state charge 30
screen_on
run sensor >/dev/null
chk "电量 40%：接管壳温" "$(val "$(z thermal_zone1)/emul_temp")" "30000"
printf '80\n' >"$ROOT/sys/class/power_supply/battery/capacity"
run sensor >/dev/null
chk "电量 80%：照样接管（不设电量阈值）" "$(val "$(z thermal_zone1)/emul_temp")" "30000"
printf 'Discharging\n' >"$ROOT/sys/class/power_supply/battery/status"
run sensor >/dev/null
chk "拔电：还原模拟" "$(val "$(z thermal_zone1)/emul_temp")" "0"
printf 'Charging\n' >"$ROOT/sys/class/power_supply/battery/status"

# 4b. 关闭伪装不动 shell-temp /proc/shell-temp 没有 emul_temp 那种「写 0 = 关闭」的语义：写 0 被读成 0℃。
echo "[4b] 关闭壳温模拟不改写 /proc/shell-temp"
setup
state charge 30
screen_on
run sensor >/dev/null
chk "插电写壳温到 shell-temp（整表 10 行，不再只剩最后一行）" \
    "$(sed -n '1p' "$ROOT/proc/shell-temp")|$(sed -n '10p' "$ROOT/proc/shell-temp")" "0 30000|9 30000"
printf 'Discharging\n' >"$ROOT/sys/class/power_supply/battery/status"
run sensor >/dev/null
chk "拔电不动 shell-temp" \
    "$(sed -n '1p' "$ROOT/proc/shell-temp")|$(sed -n '10p' "$ROOT/proc/shell-temp")" "0 30000|9 30000"
chk "拔电仍把 emul_temp 归零" "$(val "$(z thermal_zone1)/emul_temp")" "0"

# 5. 高温继续伪装
echo "[5] 电池 50℃ / 板温 90℃：仍继续伪装"
setup
state static 30
screen_on
daemon_start
sleep 6
chk "动手前已伪装" "$(val "$(z thermal_zone1)/emul_temp")" "30000"
# 电池温区与板温一起推到远超旧熔断线（电池 48 / 哨兵 85）
printf '50000\n' >"$(z thermal_zone0)/temp"
printf '90000\n' >"$(z thermal_zone3)/temp"
sleep 7
chk "电池 50℃ / 板 90℃：伪装不撤" "$(val "$(z thermal_zone1)/emul_temp")" "30000"
nhas "不再熔断" "熔断" "$BASE/data/log.txt"
nhas "不再暂停" "已暂停伪装" "$BASE/data/log.txt"
printf '34000\n' >"$(z thermal_zone0)/temp"
printf '36000\n' >"$(z thermal_zone3)/temp"
daemon_stop

# 6. 亮屏快充（内核参数）
echo "[6] 亮屏快充：内核 ignore_screen_state"
setup
state static 30
screen_off
# 先息屏一轮，学到基准
run sensor >/dev/null
sleep 1
screen_on
run sensor >/dev/null
sv=$(val "$ROOT/sys/module/oplus_chg/parameters/ignore_screen_state")
chk "亮屏后置 1" "$sv" "1"
[ -f "$BASE/data/run/scr.orig" ] && ok "落盘 scr.orig" || bad "scr.orig 未落盘"
chk "scr.way 记 kernel" "$(val "$BASE/data/run/scr.way")" "kernel"
screen_off
run sensor >/dev/null
run sensor >/dev/null
sv=$(val "$ROOT/sys/module/oplus_chg/parameters/ignore_screen_state")
chk "息屏还原 ignore_screen_state" "$sv" "0"

# 6b. FCC 回写路径：息屏不写
echo "[6b] 亮屏快充：FCC 回写（息屏不写）"
setup
rm -rf "$ROOT/sys/module/oplus_chg"
state static 30
screen_off
run sensor >/dev/null
chk "息屏学到基准 3A" "$(val "$BASE/data/run/fcc.norm")" "3000"
printf '2000000\n' >"$ROOT/sys/class/power_supply/battery/constant_charge_current_max"
screen_on
run sensor >/dev/null
chk "亮屏被压后写回 3A" \
    "$(val "$ROOT/sys/class/power_supply/battery/constant_charge_current_max")" "3000000"
printf '2000000\n' >"$ROOT/sys/class/power_supply/battery/constant_charge_current_max"
screen_off
run sensor >/dev/null
run sensor >/dev/null
# 息屏不写任何电池侧节点：驱动在息屏边界会自己把 FCC 放开，模块回写等于替驱动踩刹车
chk "息屏不写 FCC（保持 2000000）" \
    "$(val "$ROOT/sys/class/power_supply/battery/constant_charge_current_max")" "2000000"

# 6c. 只有输入侧节点
echo "[6c] 只有 usb/current_max 时不接管"
setup
rm -rf "$ROOT/sys/module/oplus_chg"
rm -f "$ROOT/sys/class/power_supply/battery/constant_charge_current_max"
rm -f "$ROOT/sys/class/power_supply/battery/current_max"
state static 30
screen_off; run sensor >/dev/null
screen_on;  run sensor >/dev/null
chk "usb/current_max 不被写（保持 2000000）" \
    "$(val "$ROOT/sys/class/power_supply/usb/current_max")" "2000000"
[ -f "$BASE/data/run/scr.orig" ] && bad "不该落 scr.orig（说明接管了）" || ok "不落 scr.orig"
has "日志说明不支持" "本机不支持" "$BASE/data/log.txt"

# 8. 电池伪装
echo "[8] 电池伪装与硬上限"
setup
state static 30 off off 42 10 0
screen_on
# batt_spoof=30
printf 'batt_spoof=30\n' >>"$BASE/data/state.conf"
run sensor >/dev/null
bv=$(val "$(z thermal_zone0)/temp")
chk "电池温区被伪装成 30℃" "$bv" "30000"
# bms 在 sd_zone_class 里不属于 battery 类（只有 batt/battery 关键词），两版行为一致
nb=$(val "$(z thermal_zone7)/temp")
chk "bms 不参与电池伪装" "$nb" "34500"
# 哨兵仍要读真温 34
out=$(run once)
echo "$out" | grep -q 'real=34' && ok "哨兵读真实温度" || bad "哨兵读了伪装值：$out"
# 真实温度到 47：不撤销，伪装继续
printf '47000\n' >"$ROOT/sys/class/power_supply/battery/temp"
run sensor >/dev/null
chk "电池 47℃ 仍保持伪装" "$(val "$(z thermal_zone0)/temp")" "30000"
nhas "没有硬上限撤销日志" "硬上限" "$BASE/data/log.txt"
printf '34000\n' >"$ROOT/sys/class/power_supply/battery/temp"

# 9. off 模式
echo "[9] off 模式不接管"
setup
state off 30
screen_on
daemon_start
sleep 6
cv=$(val "$(z thermal_zone2)/temp")
chk "off 模式不改核心温度" "$cv" "45000"
sv=$(val "$ROOT/sys/module/oplus_chg/parameters/ignore_screen_state")
chk "off 模式不接管亮屏快充" "$sv" "0"
daemon_stop

# 10. 描述同步
echo "[10] module.prop 描述同步"
setup
state static 30
screen_on
run sensor >/dev/null
d=$(grep '^description=' "$BASE/mod/module.prop" | cut -d= -f2-)
case "$d" in "✅ 运行中 · 温度伪装"*) ok "描述已写回：$d" ;; *) bad "描述未同步：$d" ;; esac

# 配置项计数：普通挂载走 mounts.list（去重），元模块走 nm.list（不去重）
seq 1 49 | sed 's|^|/vendor/etc/f|' >"$BASE/data/mounts.list"
run sensor >/dev/null
case "$(grep '^description=' "$BASE/mod/module.prop")" in
    *"配置 49 项"*) ok "普通挂载计数 49" ;;
    *) bad "普通挂载计数：$(grep '^description=' "$BASE/mod/module.prop")" ;;
esac

mkdir -p "$BASE/adb/modules/meta-magic_mount"
: >"$BASE/data/mounts.list"
seq 1 37 | sed 's|^|system/vendor/etc/f|' >"$BASE/data/nm.list"
printf 'description=QC\nchannel=c\n' >"$BASE/mod/module.prop"
run sensor >/dev/null
case "$(grep '^description=' "$BASE/mod/module.prop")" in
    *"配置 37 项"*) ok "元模块读 nm.list 计数 37" ;;
    *) bad "元模块计数：$(grep '^description=' "$BASE/mod/module.prop")" ;;
esac

: >"$BASE/adb/modules/meta-magic_mount/disable"
seq 1 12 | sed 's|^|/vendor/etc/g|' >"$BASE/data/mounts.list"
printf 'description=QC\nchannel=c\n' >"$BASE/mod/module.prop"
run sensor >/dev/null
case "$(grep '^description=' "$BASE/mod/module.prop")" in
    *"配置 12 项"*) ok "元模块被 disable 时回退 mounts.list" ;;
    *) bad "disable 回退：$(grep '^description=' "$BASE/mod/module.prop")" ;;
esac

echo "[11] cool_down 降流解锁：确实被降流时写 0，复查不过就还原"
setup
state static 30
screen_on

COOL=$ROOT/sys/class/oplus_chg/battery/cool_down
BT=$ROOT/sys/class/power_supply/battery/temp
CAP=$ROOT/sys/class/power_supply/battery/capacity
CUR=$ROOT/sys/class/power_supply/battery/current_now
VLT=$ROOT/sys/class/power_supply/battery/voltage_now
ORIG=$BASE/data/run/cool.orig
BAD=$BASE/data/run/cool.bad
WAIT=$BASE/data/run/cool.wait

printf '1500000\n' >"$CUR"
printf '7\n' >"$COOL"; printf '34000\n' >"$BT"; printf '40\n' >"$CAP"
run sensor >/dev/null 2>&1
chk "34℃/1.5A/7 档 → 写 0" "$(val "$COOL")" "0"
chk "原值 7 已备份" "$(cut -d'|' -f2 "$ORIG" 2>/dev/null)" "7"
has "解锁动作写进日志" "降流解锁：cool_down 7 → 0" "$BASE/data/log.txt"
rm -f "$ORIG"

printf '7\n' >"$COOL"; printf '46000\n' >"$BT"
run sensor >/dev/null 2>&1
chk "电池 46℃ → 不写（降流是对的）" "$(val "$COOL")" "7"
rm -f "$ORIG"

printf '7\n' >"$COOL"; printf '34000\n' >"$BT"; printf '4300000\n' >"$CUR"
run sensor >/dev/null 2>&1
chk "4.3A 满速 → 不写" "$(val "$COOL")" "7"
rm -f "$ORIG"

printf '2500000\n' >"$CUR"
run sensor >/dev/null 2>&1
chk "2.5A 边界 → 不写" "$(val "$COOL")" "7"
rm -f "$ORIG"

printf '1900000\n' >"$CUR"; printf '8400000\n' >"$VLT"
run sensor >/dev/null 2>&1
chk "8.4V/1.9A=15.9W 功率够 → 不写" "$(val "$COOL")" "7"
rm -f "$ORIG"
printf '4219000\n' >"$VLT"

printf '7\n' >"$COOL"; printf '1500000\n' >"$CUR"
printf 'cool_unlock=0\n' >>"$BASE/data/state.conf"
run sensor >/dev/null 2>&1
chk "cool_unlock=0 → 不写" "$(val "$COOL")" "7"
sed -i '/^cool_unlock=/d' "$BASE/data/state.conf"
rm -f "$ORIG"

# 档位变化要留痕；同档位不重复刷屏
printf '3000000\n' >"$CUR"; printf '7\n' >"$COOL"
rm -f "$ORIG" "$BAD"
run sensor >/dev/null 2>&1
n0=$(wc -l <"$BASE/data/log.txt")
printf '3\n' >"$COOL"
run sensor >/dev/null 2>&1
tail -n +$((n0 + 1)) "$BASE/data/log.txt" >"$BASE/seg.txt"
has "档位变 3 记进日志" "cool_down=3" "$BASE/seg.txt"
# 同档位重复刷屏只能用守护验：单次命令每次都是新进程，计数无从谈起
printf '3\n' >"$COOL"
printf '3000000\n' >"$CUR"
rm -f "$ORIG" "$BAD"
n1=$(wc -l <"$BASE/data/log.txt")
daemon_start
sleep 12
daemon_stop
tail -n +$((n1 + 1)) "$BASE/data/log.txt" >"$BASE/seg.txt"
cnt=$(grep -ac 'cool_down=3（亮屏降流档位' "$BASE/seg.txt")
chk "守护跑两轮只记一次（同档位）" "$cnt" "1"

# 复查：写入 20 秒后功率没起来就还原并记失败次数（连续 3 次才拉黑）
rm -f "$ORIG" "$BAD" "$WAIT"
printf '7\n' >"$COOL"; printf '1500000\n' >"$CUR"
run sensor >/dev/null 2>&1
printf '%s|7|1|5\n' "$COOL" >"$ORIG"
run sensor >/dev/null 2>&1
chk "复查功率没起来 → 还原 7" "$(val "$COOL")" "7"
chk "回退后记失败第 1 次" "$(cut -d'|' -f2 "$BAD" 2>/dev/null)" "1"
chk "回退后清掉 orig" "$([ -f "$ORIG" ] && echo yes || echo no)" "no"
chk "第 1 次失败 → 冷却 120 秒" "$(cut -d'|' -f2 "$WAIT" 2>/dev/null)" "120"

# 连续 3 次才拉黑
printf '100|3\n' >"$BAD"; rm -f "$WAIT"
printf '7\n' >"$COOL"; printf '1500000\n' >"$CUR"
rm -f "$ORIG"
run sensor >/dev/null 2>&1
chk "已拉黑（3 次）→ 不动" "$(val "$COOL")" "7"
rm -f "$BAD"

# 系统重压：第一轮写 0 后档位被系统改成 3 → 不计失败、不还原、写 60 秒冷却
rm -f "$ORIG" "$BAD" "$WAIT"
printf '7\n' >"$COOL"; printf '1500000\n' >"$CUR"
run sensor >/dev/null 2>&1
printf '%s|7|1|5\n' "$COOL" >"$ORIG"
printf '3\n' >"$COOL"
run sensor >/dev/null 2>&1
chk "系统重压回 3 → 保持 3" "$(val "$COOL")" "3"
chk "系统重压不计失败" "$([ -f "$BAD" ] && echo yes || echo no)" "no"
chk "系统重压 → 冷却 60 秒" "$(cut -d'|' -f2 "$WAIT" 2>/dev/null)" "60"
rm -f "$ORIG" "$BAD" "$WAIT"

# 复查：功率起来了就保留 0
rm -f "$ORIG" "$BAD"
printf '7\n' >"$COOL"; printf '1500000\n' >"$CUR"
run sensor >/dev/null 2>&1
printf '%s|7|1|5\n' "$COOL" >"$ORIG"
printf '2200000\n' >"$CUR"
run sensor >/dev/null 2>&1
chk "复查功率起来 → 保持 0" "$(val "$COOL")" "0"
chk "生效后不留 orig" "$([ -f "$ORIG" ] && echo yes || echo no)" "no"

printf '3000000\n' >"$CUR"

# 12. 双实例保护
echo "[12] 单实例锁"
setup
state static 30
screen_on
daemon_start
sleep 2
out=$(run 2>&1)
case "$out" in *"已有实例"*) ok "第二个实例自动退出" ;; *) bad "未拦住重复启动：$out" ;; esac
daemon_stop

# 13. 电池温区优选
echo "[13] 电池温区优选"
setup
state static 30
# 同时存在 battery(34℃) 与 batt-therm(48℃)：必须选电芯
mkz thermal_zone8 batt-therm 48000
out=$(run once)
echo "$out" | grep -q 'real=34' && ok "优选电芯 battery（34℃）而非 batt-therm（48℃）" || bad "选了连接器温区：$out"
# 只剩连接器侧：比电量计高 14℃，必须回退电量计
printf 'batt-therm\n' >"$(z thermal_zone0)/type"
printf '48000\n'      >"$(z thermal_zone0)/temp"
rm -rf "$(z thermal_zone8)"
out=$(run once)
echo "$out" | grep -q 'real=34' && ok "连接器偏高 14℃ 时改用电量计" || bad "未回退电量计：$out"
echo "$out" | grep -q 'zone=battery(ps)' && ok "温区标注为 battery(ps)" || bad "zone 标注错误：$out"

# 14. 充电快照
echo "[14] 充电快照"
setup
state static 30
out=$(run chg)
echo "$out" | grep -q 'vusb=8.85V'   && ok "vusb 换算 µV→V" || bad "vusb 错：$out"
echo "$out" | grep -q 'imax=2.00A'   && ok "imax 换算 µA→A" || bad "imax 错：$out"
echo "$out" | grep -q 'vbat=4.219V'  && ok "vbat 三位小数"   || bad "vbat 错：$out"
echo "$out" | grep -q 'ibat=-3000mA' && ok "ibat 负号保留且按 mA 口径归一" || bad "ibat 错：$out"
echo "$out" | grep -q 'cool=7'       && ok "读 cool_down"    || bad "cool 错：$out"
echo "$out" | grep -q 'tech=14'      && ok "读 charge_technology" || bad "tech 错：$out"
echo "$out" | grep -q 'type=USB_DCP' && ok "读 usb/type"     || bad "type 错：$out"

# 这个节点的单位各机型不统一：多数 µV，也有报 mV 的（4219 表示 4.219V）
printf '4219\n' >"$ROOT/sys/class/power_supply/battery/voltage_now"
out=$(run chg)
echo "$out" | grep -q 'vbat=4.219V' && ok "vbat 报 mV 时归一" || bad "mV 未归一：$out"

echo "[15] 电池电流优先取 bcc"
setup
state static 30
printf '1,2,3,4,5,6,4200,8,-350,10,11,0,12,13,14,15,16,17,18\n' \
    >"$ROOT/sys/class/oplus_chg/battery/bcc_parms"
out=$(run chg)
echo "$out" | grep -q 'ibat=-350mA' && ok "current_now=-3mA 时用 bcc 的 -350mA" || bad "ibat 错：$out"

setup
state static 30
printf '0\n' >"$ROOT/sys/class/power_supply/battery/current_now"
printf '1,2,3,4,5,6,4200,8,-350,10,11,0,12,13,14,15,16,17,18\n' \
    >"$ROOT/sys/class/oplus_chg/battery/bcc_parms"
out=$(run chg)
echo "$out" | grep -q 'ibat=-350mA' && ok "灭屏 current_now=0 时用 bcc" || bad "ibat 错：$out"

echo "[16] 充电行只记原始节点，不下协议结论"
# 2.9.72 起删掉协议判定：tech/type 原样记录，不再输出 proto= 字段。
setup
state static 30
printf '9000000\n' >"$ROOT/sys/class/power_supply/usb/voltage_max"
printf '7\n'       >"$ROOT/sys/class/oplus_chg/battery/charge_technology"
out=$(run chg)
echo "$out" | grep -q 'tech=7' && ok "tech 原样记录" || bad "tech 丢失：$out"
case "$out" in *proto=*) bad "充电行仍有 proto：$out" ;; *) ok "充电行不含 proto" ;; esac

setup
state static 30
printf 'USB_PD\n' >"$ROOT/sys/class/power_supply/usb/type"
printf 'USB_PD\n' >"$ROOT/sys/class/power_supply/usb/real_type"
out=$(run chg)
echo "$out" | grep -q 'type=USB_PD' && ok "type 原样记录" || bad "type 丢失：$out"

echo "[16b] 拔线行不臆造协议"
setup
state static 30
printf 'Discharging\n' >"$ROOT/sys/class/power_supply/battery/status"
rm -f "$ROOT/sys/class/power_supply/usb/voltage_now"
out=$(run chg)
echo "$out" | grep -q 'status=Discharging' && ok "status 如实记录" || bad "status 丢失：$out"
case "$out" in *proto=*) bad "拔线行仍带 proto：$out" ;; *) ok "拔线行不含 proto" ;; esac

echo "[17] 输入侧实测与两侧功率"
setup
state static 30
printf '2030000\n' >"$ROOT/sys/class/power_supply/usb/current_now"
printf '9000000\n' >"$ROOT/sys/class/power_supply/usb/voltage_max"
printf -- '-4000000\n' >"$ROOT/sys/class/power_supply/battery/current_now"
out=$(run chg)
echo "$out" | grep -q 'iusb=2.03A' && ok "iusb 取实测输入电流" || bad "iusb 错：$out"
echo "$out" | grep -q 'pin=18.0W'  && ok "pin = iusb×vusb"     || bad "pin 错：$out"
echo "$out" | grep -q 'pb=16.9W'   && ok "pb = |ibat|×vbat"    || bad "pb 错：$out"

echo "[17b] noncore 分类：*_pa 归 board（3.1.8 前 shell 判 board、C 判 other）"
setup
state static 30 off 30
mkz thermal_zone8 wifi_pa 46000
mkz thermal_zone9 cpu_pa  50000
out=$(run zones)
echo "$out" | grep -q 'wifi_pa .*cls=board' && ok "wifi_pa 归 board" \
    || bad "wifi_pa 分类错：$(echo "$out" | grep wifi_pa)"
echo "$out" | grep -q 'cpu_pa .*cls=core'   && ok "cpu_pa 归 core" \
    || bad "cpu_pa 分类错：$(echo "$out" | grep cpu_pa)"
daemon_start
sleep 6
chk "wifi_pa 不被 noncore 伪装" "$(val "$(z thermal_zone8)/temp")" "46000"
chk "pa 不被 noncore 伪装"     "$(val "$(z thermal_zone4)/temp")" "39000"
chk "bms 仍是 other → 被伪装"  "$(val "$(z thermal_zone7)/temp")" "30000"
chk "cpu_pa 归 core → 不被伪装" "$(val "$(z thermal_zone9)/temp")" "50000"
daemon_stop

echo "[18] log_level=0 时守护不写日志"
setup
state static 30
sed -i 's/^log_level=.*/log_level=0/' "$BASE/data/state.conf"
run bench 1 >/dev/null 2>&1
n=$(grep -c '\[chg\]' "$BASE/data/log.txt" 2>/dev/null)
case "$n" in ''|*[!0-9]*) n=0 ;; esac
chk "级别 0 不落快照" "$n" "0"

setup
state static 30
run bench 1 >/dev/null 2>&1
n=$(grep -c '\[chg\]' "$BASE/data/log.txt" 2>/dev/null)
case "$n" in ''|*[!0-9]*) n=0 ;; esac
chk "级别 4 落首帧" "$n" "1"

# 1 级是「事件」，插电/停充/每 10 分钟的快照就属于事件。
setup
state static 30
sed -i 's/^log_level=.*/log_level=1/' "$BASE/data/state.conf"
run bench 1 >/dev/null 2>&1
n=$(grep -c '\[chg\]' "$BASE/data/log.txt" 2>/dev/null)
case "$n" in ''|*[!0-9]*) n=0 ;; esac
chk "级别 1 也落首帧" "$n" "1"

echo "[19] 通道闸：channel≠c 时 qcmon 拒绝启动"
# 两个守护共用 run/ 下的备份文件，还会各写一份日志；≤3.1.12 的 qcmon 更会写 cool_down。
setup
state static 30
sed -i 's/^channel=.*/channel=shell/' "$BASE/mod/module.prop"
daemon_start
sleep 3
if kill -0 "$DPID" 2>/dev/null; then
    bad "channel=shell 时仍在跑"
    daemon_stop
else
    ok "channel=shell：启动即退出"
fi
has "拒绝启动并写明通道" "channel=shell 不是 c" "$BASE/data/log.txt"
has "拒绝理由写进日志" "拒绝启动" "$BASE/data/log.txt"

echo "[20] 环境行：节点命中 / 候选数 / cool_down"
# 3.1.13 的日志是 charge-nodes=1/0：cn/ce 两行写反，候选数取了还没填的空表。
setup
state static 30
sed -i 's/^log_level=.*/log_level=1/' "$BASE/data/state.conf"
screen_on
daemon_start
sleep 4
daemon_stop
L="$BASE/data/log.txt"
# 候选表与 shell 同序同数：基础 10（含 oplus_chg 的 class 链接与 virtual 实名两条） + MTK 5 = 15。
has "存在/候选两个数都在" "charge nodes=3/17" "$L"
_cn=$(sed -n 's/.*charge nodes=\([0-9][0-9]*\)\/\([0-9][0-9]*\).*/\1 \2/p' "$L" | head -1)
case "${_cn#* }" in
    ''|0) bad "候选数恒 0（cn/ce 顺序错）：$_cn" ;;
    *)    ok "候选数不是 0：${_cn}" ;;
esac
has "记下命中的节点名" "charge nodes 命中=" "$L"
has "命中清单带路径（battery/... 与 usb/... 分得开）" \
    "命中=/sys/class/power_supply/battery/constant_charge_current_max" "$L"
has "cool_down 记了值与路径" "cool_down=7（" "$L"
# 3.1.16 的 release notes 写了 env 带 nm=bind|nomount，但 C 侧当时只打了 overrides/mounts/alive。
has "env 覆盖层状态带 nm 字段（与 shell 对齐）" "nm=bind alive=" "$L"

echo "[20b] 元模块（NoMount）：nm=nomount 且不误报未生效"
setup
state static 30
sed -i 's/^log_level=.*/log_level=1/' "$BASE/data/state.conf"
mkdir -p "$BASE/adb/modules/meta-nomount" "$BASE/mod/system"
mkdir -p "$BASE/mod/files/vendor/etc"
printf 'x\n' >"$BASE/mod/files/vendor/etc/thermal.xml"
printf '/vendor/etc/thermal.xml\n' >"$BASE/data/nm.list"
screen_on
SD_DATA=$BASE/data SD_SYSROOT=$ROOT SD_MODDIR=$BASE/mod SD_SPOOF_DIR=$BASE/spoof \
SD_BL=$ROOT/sys/class/backlight SD_ADB=$BASE/adb \
    $BIN >"$BASE/daemon.out" 2>&1 &
DPID=$!
sleep 4
daemon_stop
L="$BASE/data/log.txt"
has "nomount 激活时 env 打 nm=nomount" "nm=nomount" "$L"
has "nomount 下按 nm.list 判存活（不误报 no）" "nm=nomount alive=yes" "$L"

echo "[21] MTK 候选表：15 个（与 shell 一致，不再被 MAXCURR 截断）"
setup
state static 30
sed -i 's/^log_level=.*/log_level=1/' "$BASE/data/state.conf"
mkdir -p "$BASE/fakebin"
cat >"$BASE/fakebin/getprop" <<'EOS'
#!/bin/sh
case "$1" in
  ro.soc.manufacturer) echo MediaTek ;;
  ro.board.platform)   echo mt6993 ;;
  *) echo "" ;;
esac
EOS
chmod +x "$BASE/fakebin/getprop"
_save_path=$PATH
PATH="$BASE/fakebin:$PATH"
daemon_start
sleep 4
daemon_stop
PATH=$_save_path
L="$BASE/data/log.txt"
has "MTK：候选数 22" "charge nodes=3/22" "$L"
# 平台判定写在 [env] 里，日志能自己解释这 15 个是怎么来的
has "MTK：平台判定有依据" "soc=?(mtk)" "$L"

echo "[22] CLI：status / get / set / log（action.sh 的 C 版）"
setup
state static 25
printf '%s %s\n' "$(cut -d' ' -f1 "$ROOT/proc/uptime" | cut -d. -f1)" "$$" >"$BASE/data/run/hb"
sleep 60 & CLIPID=$!
printf '%s\n' "$CLIPID" >"$BASE/data/run/daemon.pid"

run status >"$BASE/st.out" 2>&1
has "status 模式行" "模式      static · 恒定 25℃" "$BASE/st.out"
has "status 固定伪装行" "固定伪装  核心 off   非核心 off" "$BASE/st.out"
has "status 温度哨兵行" "温度哨兵  thermal_zone0 34℃  \[live\]" "$BASE/st.out"
has "status 守护行" "运行中 pid=$CLIPID（0 秒前心跳）" "$BASE/st.out"
has "status 诊断日志行" "诊断日志  开启（详细）" "$BASE/st.out"

run get temp_mode >"$BASE/g.out" 2>&1
chk "get 读回原值" "$(cat "$BASE/g.out")" "static"
run set temp_mode charge >"$BASE/s.out" 2>&1
chk "set 落盘" "$(grep '^temp_mode=' "$BASE/data/state.conf")" "temp_mode=charge"
run get temp_mode >"$BASE/g.out" 2>&1
chk "get 读到新值" "$(cat "$BASE/g.out")" "charge"
run set Bad-Key 1 >"$BASE/s.out" 2>&1
has "set 拒绝非法键名" "键名只能是小写字母和下划线" "$BASE/s.out"

printf '======== 1 | boot |\n[2026-01-01 00:00:00] I [boot] a\n[2026-01-01 00:00:01] E [boot] b\n' >"$BASE/data/log.txt"
run log e >"$BASE/l.out" 2>&1
chk "log e 只留 E 行" "$(wc -l <"$BASE/l.out" | tr -d ' ')" "1"
run log boot >"$BASE/l.out" 2>&1
has "log boot 取段头之后" "I \[boot\] a" "$BASE/l.out"
run log 1 >"$BASE/l.out" 2>&1
chk "log 1 只取最后一行" "$(wc -l <"$BASE/l.out" | tr -d ' ')" "1"
kill "$CLIPID" 2>/dev/null

echo "[23] UFCS 接管：写票、按比例调流、退出交还"
setup
state static 30
mkdir -p "$ROOT/proc/oplus-votable/UFCS_CURR"
printf '3000000\n' >"$ROOT/proc/oplus-votable/UFCS_CURR/force_val"
printf '0\n'        >"$ROOT/proc/oplus-votable/UFCS_CURR/force_active"
screen_on
daemon_start
sleep 6
chk "接管后 force_active=1" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_active")" "1"
chk "lease 已落盘" "$([ -f "$BASE/data/run/ufcs.lease" ] && echo yes || echo no)" "yes"
MV=$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_val")
chk "票值按比例上调（3000~4000mA）" "$([ "$MV" -gt 3000 ] && [ "$MV" -lt 4000000 ] && echo yes || echo no)" "yes"
has "接管日志" "UFCS 接管：协议=ufcs" "$BASE/data/log.txt"
daemon_stop
chk "退出后 force_active=0" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_active")" "0"
chk "退出后票值回到原值" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_val")" "3000000"
chk "退出后 lease 已清" "$([ -f "$BASE/data/run/ufcs.lease" ] && echo yes || echo no)" "no"

echo "[23b] 掉功率取证：2 秒一采，日志带票值现场"
setup
state static 30
mkdir -p "$ROOT/sys/class/oplus_chg/usb"
printf '8850000\n'  >"$ROOT/sys/class/oplus_chg/usb/voltage_now"
printf '2000000\n'  >"$ROOT/sys/class/oplus_chg/usb/current_max"
printf -- '-3000000\n' >"$ROOT/sys/class/power_supply/battery/current_now"
daemon_start
sleep 6
printf -- '-1000000\n' >"$ROOT/sys/class/power_supply/battery/current_now"
sleep 6
daemon_stop
has "掉功率日志有前后功率" "掉功率 12W→4W" "$BASE/data/log.txt"
has "现场带 vote=/fcc=/lease=" "vote=" "$BASE/data/log.txt"
has "现场带 lease 标记" "lease=" "$BASE/data/log.txt"

echo "[24] check / ufcs：适配检查与票值状态"
setup
state static 30
mkdir -p "$ROOT/proc/oplus-votable/UFCS_CURR"
printf '3000000\n' >"$ROOT/proc/oplus-votable/UFCS_CURR/force_val"
printf '0\n'        >"$ROOT/proc/oplus-votable/UFCS_CURR/force_active"
run check >"$BASE/ck.out" 2>&1
has "check 温区行" "可读 8 个" "$BASE/ck.out"
has "check 协议行" "UFCS 公有快充（votable:UFCS_CURR）" "$BASE/ck.out"
has "check 电流行：mA 节点按 mA" "原始 -3000 → -3000mA（按 mA）" "$BASE/ck.out"
printf -- '-3000000\n' >"$ROOT/sys/class/power_supply/battery/current_now"
run check >"$BASE/ck.out" 2>&1
has "check 电流行：µA 节点按 µA" "原始 -3000000 → -3000mA（按 µA）" "$BASE/ck.out"
has "check 结论行带等级" "结论:" "$BASE/ck.out"

run ufcs >"$BASE/uf.out" 2>&1
has "ufcs 协议行" "协议      ufcs（votable:UFCS_CURR）" "$BASE/uf.out"
has "ufcs 未接管时显示待协议" "票值      待协议" "$BASE/uf.out"

echo "[25] 配置改写与挂载：bind / NoMount / 开关"
setup
state static 30
mkdir -p "$ROOT/vendor/etc" "$ROOT/odm/etc"
printf '<?xml version="1.0"?>\n<root><a protect="true">x</a><b>true</b></root>\n' >"$ROOT/vendor/etc/sys_high_temp_protect_9.xml"
printf '<?xml version="1.0"?>\n<root a="true"><b>1</b></root>\n' >"$ROOT/odm/etc/sys_thermal_control_config.xml"
printf '100,200,300\n150,250,350\n' >"$ROOT/vendor/etc/charging_9.txt"
printf '{\n "a": [150,450]\n}\n' >"$ROOT/vendor/etc/devices_config.json"
printf '<Thermal><Level fps="60" x="1"/><Level fps="90.0"/></Thermal>\n' >"$ROOT/vendor/etc/thermallevel_to_fps.xml"
printf '  SkinTemperatureNode:   xo-therm\n100001\thok\t48000\t1200\t5\n0   adaptive 50000 1\n' >"$ROOT/vendor/etc/QEGA_Config.txt"
printf '\357\273\277<?xml version="1.0"?>\n<root a="true"/>\n' >"$ROOT/vendor/etc/sys_high_temp_protect_bom.xml"

run rebuild >"$BASE/rb.out" 2>&1
chk "生成 7 个产物" "$(find "$BASE/mod/files" -type f | wc -l | tr -d ' ')" "7"
chk "XML 属性 true → false" "$(grep -c 'protect="false"' "$BASE/mod/files/vendor/etc/sys_high_temp_protect_9.xml")" "1"
chk "标签体 true → false" "$(grep -c '<b>false</b>' "$BASE/mod/files/vendor/etc/sys_high_temp_protect_9.xml")" "1"
chk "另一份 XML 也改到" "$(grep -c 'a="false"' "$BASE/mod/files/odm/etc/sys_thermal_control_config.xml")" "1"
chk "曲线按 offset 120 平移" "$(head -1 "$BASE/mod/files/vendor/etc/charging_9.txt")" "220,200,300"
chk "JSON 上限 450 → 550" "$(grep -c '150,550' "$BASE/mod/files/vendor/etc/devices_config.json")" "1"
chk "FPS 统一为文件内最高档 90" "$(grep -o 'fps="90"' "$BASE/mod/files/vendor/etc/thermallevel_to_fps.xml" | wc -l | tr -d ' ')" "2"
chk "不再越界写 144" "$(grep -c 'fps="144"' "$BASE/mod/files/vendor/etc/thermallevel_to_fps.xml" 2>/dev/null || true)" "0"
chk "QEGA 两处 55000" "$(grep -c '55000' "$BASE/mod/files/vendor/etc/QEGA_Config.txt")" "2"
chk "QEGA 首列 100001 → 180001" "$(grep -c '^180001' "$BASE/mod/files/vendor/etc/QEGA_Config.txt")" "1"
chk "未开电池伪装时节点保持 xo-therm" "$(grep -c 'xo-therm' "$BASE/mod/files/vendor/etc/QEGA_Config.txt")" "1"
chk "BOM 保留" "$(head -c 3 "$BASE/mod/files/vendor/etc/sys_high_temp_protect_bom.xml" | od -An -tx1 | tr -d ' \n')" "efbbbf"
chk "BOM 文件里的 true 也改掉" "$(grep -c 'a=\"false\"' "$BASE/mod/files/vendor/etc/sys_high_temp_protect_bom.xml")" "1"
chk "备份留的是原件" "$(head -1 "$BASE/data/backup/vendor/etc/charging_9.txt")" "100,200,300"
chk "挂载清单 7 条" "$(sort -u "$BASE/data/mounts.list" | wc -l | tr -d ' ')" "7"
chk "cfg 报全部生效" "$(run cfg 2>/dev/null | grep -c '全部生效')" "1"
chk "cfg 报 bind 模式" "$(run cfg 2>/dev/null | grep -c '没有（走 bind mount）')" "1"

run rebuild >/dev/null 2>&1
chk "重跑幂等（清单仍 7 条）" "$(sort -u "$BASE/data/mounts.list" | wc -l | tr -d ' ')" "7"
chk "重跑沿用指纹" "$(grep -c '配置已是最新' "$BASE/data/log.txt")" "1"

run umount >/dev/null 2>&1
chk "卸载后清单删除" "$([ -f "$BASE/data/mounts.list" ] && echo yes || echo no)" "no"
chk "卸载后没有残留挂载" "$(grep -c "$BASE/mod/files" /proc/self/mountinfo)" "0"
chk "卸载后备份还在" "$([ -f "$BASE/data/backup/vendor/etc/charging_9.txt" ] && echo yes || echo no)" "yes"

run ovr off >/dev/null 2>&1
chk "ovr off 落盘" "$(grep '^overrides_off=' "$BASE/data/state.conf")" "overrides_off=1"
run rebuild >/dev/null 2>&1
has "关闭后拒绝生成" "配置改写已关闭" "$BASE/data/log.txt"
chk "关闭后没有挂载" "$([ -f "$BASE/data/mounts.list" ] && echo yes || echo no)" "no"
run ovr on >/dev/null 2>&1
chk "ovr on 落盘" "$(grep '^overrides_off=' "$BASE/data/state.conf")" "overrides_off=0"

echo "[25b] NoMount 通道：镜像 + nm.list + 注入调用"
setup
state static 30
mkdir -p "$BASE/adb/modules/meta-nomount/bin" "$ROOT/vendor/etc"
cat >"$BASE/adb/modules/meta-nomount/bin/nm" <<'EOS'
#!/bin/sh
echo "$*" >>/tmp/qct/nm.args
case "$1" in
  ver) echo "2"; exit 0 ;;
  add) [ -f "$3" ] && exit 0 || exit 1 ;;
  del) exit 0 ;;
  ls)  echo "/vendor/etc/charging_9.txt"; exit 0 ;;
esac
exit 0
EOS
chmod +x "$BASE/adb/modules/meta-nomount/bin/nm"
printf '100,200,300\n150,250,350\n' >"$ROOT/vendor/etc/charging_9.txt"
printf '<?xml version="1.0"?>\n<root a="true"/>\n' >"$ROOT/vendor/etc/sys_high_temp_protect_9.xml"
: >"$BASE/nm.args" 2>/dev/null || true

run rebuild >"$BASE/rb2.out" 2>&1
chk "镜像写入 system/ 下" "$(find "$BASE/mod/system" -type f 2>/dev/null | wc -l | tr -d ' ')" "2"
chk "nm.list 2 条" "$(wc -l <"$BASE/data/nm.list" | tr -d ' ')" "2"
chk "没有 bind 挂载" "$([ -f "$BASE/data/mounts.list" ] && echo yes || echo no)" "no"
has "注入日志" "已交给 NoMount 注入" "$BASE/data/log.txt"
has "调用了 nm add" "add /vendor/etc/charging_9.txt" /tmp/qct/nm.args
chk "cfg 报 NoMount 应答正常" "$(run cfg 2>/dev/null | grep -c '应答正常')" "1"
chk "cfg 报元模块接管" "$(run cfg 2>/dev/null | grep -c '元模块接管')" "1"

run umount >/dev/null 2>&1
has "撤下时调 nm del" "del /vendor/etc/charging_9.txt" /tmp/qct/nm.args
chk "撤下后 nm.list 清空" "$([ -s "$BASE/data/nm.list" ] && echo yes || echo no)" "no"

# 26. 电压红线
echo "[26] 电压红线"
setup; state static 30; screen_on
printf '4620000\n' >"$ROOT/sys/class/power_supply/battery/voltage_now"
daemon_start; sleep 5; daemon_stop
[ -f "$BASE/data/run/ovp.hold" ] && ok "单芯 4620mV 单拍触发" || bad "电压红线未触发"
chk "锁存记 hard" "$(cut -d'|' -f3 "$BASE/data/run/ovp.hold" 2>/dev/null)" "hard"
chk "触发时 cool_down 还原成 7" "$(val "$ROOT/sys/class/oplus_chg/battery/cool_down")" "7"

# 拔线解锁
printf 'Discharging\n' >"$ROOT/sys/class/power_supply/battery/status"
printf '0\n'           >"$ROOT/sys/class/power_supply/usb/voltage_now"
printf '0\n'           >"$ROOT/sys/class/power_supply/battery/current_now"
daemon_start; sleep 4; daemon_stop
chk "拔线后锁存清掉" "$([ -f "$BASE/data/run/ovp.hold" ] && echo yes || echo no)" "no"

# 关掉开关后不再触发
setup; state static 30; screen_on
printf '4620000\n' >"$ROOT/sys/class/power_supply/battery/voltage_now"
run ovp off >/dev/null 2>&1
daemon_start; sleep 4; daemon_stop
chk "ovp off 后不锁存" "$([ -f "$BASE/data/run/ovp.hold" ] && echo yes || echo no)" "no"

# 正常电压不触发
setup; state static 30; screen_on
daemon_start; sleep 4; daemon_stop
chk "4219mV 不触发" "$([ -f "$BASE/data/run/ovp.hold" ] && echo yes || echo no)" "no"
chk "status 里有电压红线行" "$(run status 2>/dev/null | grep -c '电压红线')" "1"

# 27. 设置类命令只重载，不杀守护（SIGHUP 曾被注册成 on_term）
echo "[27] SIGHUP 是重载不是退出"
setup; state static 25; screen_on
daemon_start; sleep 3
_pid=$(cat "$BASE/data/run/daemon.pid" 2>/dev/null)
run set temp_mode static 25 >/dev/null 2>&1
sleep 2
if [ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null; then
    ok "set 之后守护仍存活"
else
    bad "set 把守护杀了（pid=${_pid:-?}）"
fi
has  "留下重载痕迹" "收到重载信号" "$BASE/data/log.txt"
nhas "没有走退出路径" "守护已停止" "$BASE/data/log.txt"
daemon_stop

# 28. 充电时把电池温区压到 min(壳温,34)，真值 42℃ 交还原厂
echo "[28] 充电时电池温区伪装"
setup; state charge 30; screen_on
: >"$(z thermal_zone0)/emul_temp"; chmod 644 "$(z thermal_zone0)/emul_temp"
printf '38000\n' >"$ROOT/sys/class/power_supply/battery/temp"
daemon_start; sleep 4
has "38℃ → 30℃" "电池温区伪装 38℃ → 30℃" "$BASE/data/log.txt"
printf '43000\n' >"$ROOT/sys/class/power_supply/battery/temp"
sleep 5
has "43℃ 撤销伪装" "撤销电池温区伪装（交还原厂）" "$BASE/data/log.txt"
daemon_stop

# 29. bcc 系机型：FCC 落在 bcc_max，候选表必须有它
echo "[29] bcc 机型选节点"
setup; state static 25
rm -f "$ROOT/sys/class/power_supply/battery/constant_charge_current_max" \
      "$ROOT/sys/class/power_supply/battery/current_max"
printf '3000000\n' >"$ROOT/sys/class/power_supply/battery/bcc_max"
_out=$(run check 2>/dev/null | grep -m1 '限流')
case "$_out" in
    *bcc_max*) ok "限流找到 bcc_max" ;;
    *)         bad "限流没找到 bcc_max：$_out" ;;
esac

echo
echo "结果：通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
