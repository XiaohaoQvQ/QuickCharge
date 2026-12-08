#!/bin/sh
# sd_chg_line / sd_chg_snapshot 单元测试：假 sysroot + 直接调用函数，不依赖真机用法：sh tests/chg-unit.sh
export SD_TESTING=1   # qc_up 只在这个开关下认 SD_FAKE_UP
set -u
BASE=/tmp/qcg
ROOT=$BASE/root
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望 $3，实际 $2）"; fi; }

MOD=$(cd "$(dirname "$0")/.." && pwd)

setup() {
    rm -rf "$BASE"
    mkdir -p "$ROOT/ps/battery" "$ROOT/ps/usb" "$ROOT/oplus/battery" "$BASE/data"
    printf 'Charging\n'  >"$ROOT/ps/battery/status"
    printf '34000\n'     >"$ROOT/ps/battery/temp"
    printf '40\n'        >"$ROOT/ps/battery/capacity"
    printf '4219000\n'   >"$ROOT/ps/battery/voltage_now"
    printf -- '-3000000\n'  >"$ROOT/ps/battery/current_now"
    printf '8850000\n'   >"$ROOT/ps/usb/voltage_now"
    printf '2000000\n'   >"$ROOT/ps/usb/current_max"
    printf 'USB_DCP\n'   >"$ROOT/ps/usb/type"
    printf '7\n'         >"$ROOT/oplus/battery/cool_down"
    printf '0\n'         >"$ROOT/oplus/battery/voocchg_ing"
    printf '14\n'        >"$ROOT/oplus/battery/charge_technology"
    cat >"$BASE/data/state.conf" <<'EOF'
temp_mode=static
shell_temp=30
log_level=3
EOF
}

# 每次新起子 shell；同一用例内多次调用共用状态，与守护里的情况一致
run_sh() {
    SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
    SD_BL=$ROOT/bl SD_FB=$ROOT/none MODDIR=$MOD \
    sh -c '. "$MODDIR/lib/qc.sh"; sd_state_load; _sd_st_loaded=1; _sd_screen_on=1; '"$1" 2>/dev/null
}

cnt() {
    local n
    n=$(grep -c '\[chg\]' "$BASE/data/log.txt" 2>/dev/null)
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    printf '%s' "$n"
}

echo "[1] 一行快照的字段与单位"
setup
line=$(run_sh 'sd_chg_line')
echo "$line" | grep -q 'vusb=8.85V'   && ok "vusb µV→V"    || bad "vusb: $line"
echo "$line" | grep -q 'imax=2.00A'   && ok "imax µA→A"    || bad "imax: $line"
echo "$line" | grep -q 'vbat=4.219V'  && ok "vbat 三位小数" || bad "vbat: $line"
# current_now 按 µA 解（Linux power_supply 的口径）：-3000000 → -3A。
# 以前按量级猜，3000 这种小值会被乘 1000；真机待机 14000µA 就被放大成 14A。
echo "$line" | grep -q 'ibat=-3000mA' && ok "ibat 负号保留且按 mA 口径归一" || bad "ibat: $line"
echo "$line" | grep -q '40%'          && ok "capacity"      || bad "cap: $line"
echo "$line" | grep -q '34℃'          && ok "temp"          || bad "temp: $line"
echo "$line" | grep -q 'cool=7'       && ok "cool_down"     || bad "cool: $line"
echo "$line" | grep -q 'tech=14'      && ok "charge_technology" || bad "tech: $line"
echo "$line" | grep -q 'type=USB_DCP' && ok "usb/type"      || bad "type: $line"

echo "[2] 只在变化时写日志"
setup
run_sh 'sd_chg_snapshot 1; sd_chg_snapshot 1; sd_chg_snapshot 1'
chk "三次同值只写一条" "$(cnt)" "1"

setup
run_sh 'sd_chg_snapshot 1; printf "5000000\n" >"$SD_PS/usb/voltage_now"; sd_chg_snapshot 1'
chk "电压变化追加一条" "$(cnt)" "2"
grep -q 'vusb=5.00V' "$BASE/data/log.txt" && ok "新值落进日志" || bad "日志没更新"

echo "[3] 日志级别"
# 1 级是「事件」：插电/停充/每 10 分钟的快照本来就属于事件。
setup
sed -i 's/log_level=3/log_level=1/' "$BASE/data/state.conf"
run_sh 'sd_chg_snapshot 1'
chk "log_level=1 也写快照" "$(cnt)" "1"

setup
sed -i 's/log_level=3/log_level=0/' "$BASE/data/state.conf"
run_sh 'sd_chg_snapshot 1'
chk "log_level=0 不写快照" "$(cnt)" "0"

setup
sed -i 's/log_level=3/log_level=2/' "$BASE/data/state.conf"
run_sh 'sd_chg_snapshot 1'
chk "log_level=2 保留快照" "$(cnt)" "1"

echo "[4] 插拔判定"
setup
run_sh 'sd_chg_snapshot 1; printf "Discharging\n" >"$SD_PS/battery/status"; sd_chg_snapshot 0'
grep -q '停充' "$BASE/data/log.txt" && ok "停充有标注" || bad "没有停充标注"

setup
line=$(run_sh 'rm -f "$SD_PS/usb/voltage_now"; sd_chg_line')
echo "$line" | grep -q 'vusb=?V' && ok "缺节点显示 ?" || bad "缺节点输出: $line"

echo "[5] 未充电时的判重（只看状态签名）"
setup
# 每次调用前把节流计时清零，模拟"已经过去 30 秒"
run_sh 'printf "Discharging\n" >"$SD_PS/battery/status"
        _sd_chg_scan=0; sd_chg_snapshot 0
        printf "4253000\n" >"$SD_PS/battery/voltage_now"
        _sd_chg_scan=0; sd_chg_snapshot 0
        printf "4201000\n" >"$SD_PS/battery/voltage_now"
        _sd_chg_scan=0; sd_chg_snapshot 0'
chk "电压在几十 mV 内抖动不追加" "$(cnt)" "1"

setup
run_sh 'printf "Discharging\n" >"$SD_PS/battery/status"
        _sd_chg_scan=0; sd_chg_snapshot 0
        printf "46\n" >"$SD_PS/battery/capacity"
        _sd_chg_scan=0; sd_chg_snapshot 0'
chk "电量跨 5% 档追加一条" "$(cnt)" "2"

setup
run_sh 'printf "Discharging\n" >"$SD_PS/battery/status"
        _sd_chg_scan=0; sd_chg_snapshot 0
        printf "42\n" >"$SD_PS/battery/capacity"
        _sd_chg_scan=0; sd_chg_snapshot 0'
chk "电量同档内变化不追加" "$(cnt)" "1"

echo "[5b] 充电判重：按中值功率分档，脉动不跨档、真降档能跟上"
setup
run_sh 'printf -- "-4500000\n" >"$SD_PS/battery/current_now"
        _sd_chg_scan=0; sd_chg_snapshot 1
        printf -- "-4400000\n" >"$SD_PS/battery/current_now"
        _sd_chg_scan=0; sd_chg_snapshot 1
        printf -- "-3800000\n" >"$SD_PS/battery/current_now"
        _sd_chg_scan=0; sd_chg_snapshot 1'
chk "4.5→4.4→3.8A 的脉动不追加" "$(cnt)" "1"

run_sh 'printf -- "-3000000\n" >"$SD_PS/battery/current_now"
        for i in 1 2 3; do _sd_chg_scan=0; sd_chg_snapshot 1; done'
# 真降档会经过一档中间值（16W），最终落到 12W，所以最多 3 条；关键是它不再像以前那样每 3 秒一条。
c=$(cnt)
[ "$c" -le 3 ] && ok "降到 3.0A 后收敛（$c 条，不再刷屏）" || bad "降档后写了 $c 条"
tail -n 1 "$BASE/data/log.txt" | grep -q 'ibat=-3000mA' \
    && ok "末条是降档后的新值" || bad "末条不是 3.0A：$(tail -n 1 "$BASE/data/log.txt")"

echo "[6] 电池电流优先取 bcc"
setup
printf '1,2,3,4,5,6,4200,8,-350,10,11,0,12,13,14,15,16,17,18\n' \
    >"$ROOT/oplus/battery/bcc_parms"
line=$(run_sh 'sd_chg_line')
echo "$line" | grep -q 'ibat=-350mA' && ok "current_now=-3mA 时用 bcc 的 -350mA" || bad "ibat: $line"

setup
printf '1,2,3,4,5,6,4200,8,-350,10,11,0,12,13,14,15,16,17,18\n' \
    >"$ROOT/oplus/battery/bcc_parms"
printf '0\n' >"$ROOT/ps/battery/current_now"
line=$(run_sh 'sd_chg_line')
echo "$line" | grep -q 'ibat=-350mA' && ok "灭屏 current_now=0 时用 bcc" || bad "ibat: $line"

setup
line=$(run_sh 'sd_chg_line')
echo "$line" | grep -q 'ibat=-3000mA' && ok "无 bcc 时回退 current_now" || bad "ibat: $line"

setup
# bcc 第 9 段是个位数噪声（PJD110 实机就是这样），不能盖掉真实电流
printf '1,2,3,4,5,6,4210,8,-3,10,11,0,12,13,14,15,16,17,18\n' \
    >"$ROOT/oplus/battery/bcc_parms"
printf -- '-2500000\n' >"$ROOT/ps/battery/current_now"
line=$(run_sh 'sd_chg_line')
echo "$line" | grep -q 'ibat=-2500mA' && ok "bcc 噪声 -3mA 时改用 current_now" || bad "ibat: $line"

echo "[7] 功率取 5 点中值"
# bcc 电流是瞬时值，充电时在两档之间脉动（±600mA ↔ vbat ±40mV）；直接画出来就是一条锯齿。
setup
med() { run_sh "sd_power_median $1 1; printf '%s' \"\$_sd_rv\""; }
chk "第 1 个样本原样输出" "$(med 2445)" "2445"
chk "第 2 个样本仍原样输出" "$(med 3148)" "3148"
chk "满 3 个取中值" "$(med 3614)" "3148"
med 3587 >/dev/null
chk "5 个样本取中值" "$(med 3603)" "3587"

n=$(wc -l <"$BASE/data/run/power.hist" | tr -d ' ')
chk "历史只留 5 条" "$n" "5"

# 插拔那一刻两种工况不能混算：状态码一变，旧样本直接作废
setup
med 2445 >/dev/null; med 3148 >/dev/null
chk "状态码变化后重新起算" "$(run_sh 'sd_power_median 900 0; printf "%s" "$_sd_rv"')" "900"

# 时钟往回跳（开机后 RTC 才校准）时，过旧和"未来"的样本都必须丢掉，否则它们会一直占着 5 个窗口，把中值拖到错误的档位
setup; mkdir -p "$BASE/data/run"
now=$(date +%s)
printf '%s 1 9999\n%s 1 8888\n%s 1 1111\n%s 1 2222\n%s 1 3333\n' \
    "$((now - 3600))" "$((now + 3600))" "$((now - 3))" "$((now - 2))" "$((now - 1))" \
    >"$BASE/data/run/power.hist"
chk "过旧/未来样本不参与中值" "$(med 4444)" "2222"

echo "[8] 日志不再带协议结论"
# 面板已取消协议显示，日志也只留现场（type/vooc/tech），不再写判定结果。
setup
printf '9000000\n' >"$ROOT/ps/usb/voltage_max"
printf '7\n'       >"$ROOT/oplus/battery/charge_technology"
printf 'SVOOC\n'   >"$ROOT/ps/usb/real_type"
line=$(run_sh 'sd_chg_line')
echo "$line" | grep -q 'proto='      && bad "行里仍有 proto: $line" || ok "行里不再带 proto"
echo "$line" | grep -q 'tech=7'      && ok "原始 tech 照抄" || bad "tech 丢: $line"
echo "$line" | grep -q 'rtype=SVOOC' && ok "原始 real_type 照抄" || bad "rtype 丢: $line"

echo "[9] 一行里带输入侧实测与两侧功率"
setup
printf '2030000\n' >"$ROOT/ps/usb/current_now"
printf '9000000\n' >"$ROOT/ps/usb/voltage_max"
printf -- '-4000000\n' >"$ROOT/ps/battery/current_now"
line=$(run_sh 'sd_chg_line')
echo "$line" | grep -q 'iusb=2.03A' && ok "iusb 取实测输入电流" || bad "iusb: $line"
echo "$line" | grep -q 'pin=18.0W'  && ok "pin = iusb×vusb" || bad "pin: $line"
echo "$line" | grep -q 'pb=16.9W'   && ok "pb = |ibat|×vbat" || bad "pb: $line"
echo "$line" | grep -q 'cells=1'    && ok "cells 字段" || bad "cells: $line"

echo "[9b] 电池功率带方向，状态与电流打架要标出来"
setup
printf 'Discharging\n' >"$ROOT/ps/battery/status"
printf '4288000\n'     >"$ROOT/ps/battery/voltage_now"
printf '1087000\n'     >"$ROOT/ps/battery/current_now"
printf '0\n'           >"$ROOT/ps/usb/voltage_now"
line=$(run_sh 'sd_chg_line')
echo "$line" | grep -q 'pb=-4.7W'     && ok "放电为负功率"      || bad "pb 符号: $line"
setup
printf 'Discharging\n' >"$ROOT/ps/battery/status"
printf -- '-2617000\n' >"$ROOT/ps/battery/current_now"
line=$(run_sh 'sd_chg_line')
echo "$line" | grep -q 'status=Charging?' && ok "状态滞后标问号" || bad "status: $line"

echo "[9c] 明显不合理的电流不当真"
setup
printf '2030000\n'  >"$ROOT/ps/usb/current_now"
printf '15000000\n' >"$ROOT/ps/usb/input_current_now"
line=$(run_sh 'sd_chg_line')
echo "$line" | grep -q 'iusb=2.03A' && ok "15A 假值被丢弃" || bad "iusb: $line"
echo "$line" | grep -q 'pin=18.0W'  && ok "功率按真值算"   || bad "pin: $line"

echo "[10] 日志两档：0 关 / 其余归到 2（旧的 1、3、4 都算开着）"
setup
sed -i 's/log_level=3/log_level=0/' "$BASE/data/state.conf"
run_sh 'sd_info log "不应出现"; sd_chg_snapshot 1'
n=$(grep -c '不应出现' "$BASE/data/log.txt" 2>/dev/null || echo 0)
chk "级别 0 不写事件" "$n" "0"
chk "级别 0 不写快照" "$(cnt)" "0"

setup
sed -i 's/log_level=3/log_level=1/' "$BASE/data/state.conf"
run_sh 'sd_info log "事件应出现"; sd_chg_snapshot 1'
grep -q '事件应出现' "$BASE/data/log.txt" && ok "级别 1 归到 2，事件照写" || bad "级别 1 丢了事件"
chk "级别 1 写快照" "$(cnt)" "1"

setup
sed -i 's/log_level=3/log_level=4/' "$BASE/data/state.conf"
chk "级别 4 归到 2" "$(run_sh 'sd_state_get log_level')" "2"

echo "[11] 掉功率事件：只在 12W 以上掉到 4W 以下时记一条"
setup
printf -- '-8000000\n' >"$ROOT/ps/battery/current_now"
chk "掉档写一条" "$(run_sh 'sd_pwr_drop_watch
        printf -- "-100000\n" >"$SD_PS/battery/current_now"; sd_pwr_drop_watch
        grep -c 掉功率 "$SD_LOG"')" "1"
setup
printf -- '-8000000\n' >"$ROOT/ps/battery/current_now"
chk "恢复写一条" "$(run_sh 'sd_pwr_drop_watch
        printf -- "-100000\n" >"$SD_PS/battery/current_now"; sd_pwr_drop_watch
        printf -- "-8000000\n" >"$SD_PS/battery/current_now"; sd_pwr_drop_watch
        grep -c 功率恢复 "$SD_LOG"')" "1"
setup
printf -- '-3000000\n' >"$ROOT/ps/battery/current_now"
chk "12W 掉到 12W 不算掉" "$(run_sh 'sd_pwr_drop_watch
        printf -- "-2800000\n" >"$SD_PS/battery/current_now"; sd_pwr_drop_watch
        grep -c 掉功率 "$SD_LOG" 2>/dev/null || echo 0')" "0"
setup
printf 'Discharging\n' >"$ROOT/ps/battery/status"
chk "没充电不记" "$(run_sh 'sd_pwr_drop_watch; sd_pwr_drop_watch; grep -c 掉功率 "$SD_LOG" 2>/dev/null || echo 0')" "0"

echo "[12] 输入降档：9V 掉到 5V 才记，抖一拍不算拔线"
chk "9V 起步不记" "$(setup; mkdir -p "$ROOT/oplus/usb"; run_sh 'printf "9020000\n" >"$SD_OPLUS_USB/voltage_now"
        sd_pwr_drop_watch
        n=$(grep -c 输入降档 "$SD_LOG" 2>/dev/null); printf %s "${n:-0}"')" "0"
chk "9V 掉 5V 记一条" "$(setup; mkdir -p "$ROOT/oplus/usb"; run_sh 'printf "9020000\n" >"$SD_OPLUS_USB/voltage_now"; sd_pwr_drop_watch
        printf "5120000\n" >"$SD_OPLUS_USB/voltage_now"; sd_pwr_drop_watch
        n=$(grep -c 输入降档 "$SD_LOG" 2>/dev/null); printf %s "${n:-0}"')" "1"
chk "停在 5V 不重复记" "$(setup; mkdir -p "$ROOT/oplus/usb"; run_sh 'printf "9020000\n" >"$SD_OPLUS_USB/voltage_now"; sd_pwr_drop_watch
        printf "5120000\n" >"$SD_OPLUS_USB/voltage_now"; sd_pwr_drop_watch; sd_pwr_drop_watch
        n=$(grep -c 输入降档 "$SD_LOG" 2>/dev/null); printf %s "${n:-0}"')" "1"
chk "status 抖一拍仍能记到" "$(setup; mkdir -p "$ROOT/oplus/usb"; run_sh 'printf "9020000\n" >"$SD_OPLUS_USB/voltage_now"; sd_pwr_drop_watch
        printf "Not charging\n" >"$SD_PS/battery/status"; sd_pwr_drop_watch
        printf "Charging\n" >"$SD_PS/battery/status"
        printf "5120000\n" >"$SD_OPLUS_USB/voltage_now"; sd_pwr_drop_watch
        n=$(grep -c 输入降档 "$SD_LOG" 2>/dev/null); printf %s "${n:-0}"')" "1"

echo "[13] 电流归一：不按量级猜单位（待机 14000µA 不能变成 14A）"
chk "14000µA 原样保留" "$(run_sh 'sd_i_norm "$SD_PS/usb/current_now" 14000; printf %s "$_sd_rv"')" "14000"
chk "bcc_current 1500mA → µA" "$(run_sh 'sd_i_norm "$SD_PS/battery/bcc_current" 1500; printf %s "$_sd_rv"')" "1500000"
chk "3000000 已是 µA 不再放大" "$(run_sh 'sd_i_norm "$SD_PS/battery/current_now" 3000000; printf %s "$_sd_rv"')" "3000000"
chk "负值保留符号" "$(run_sh 'sd_i_norm "$SD_PS/battery/bcc_current" -1500; printf %s "$_sd_rv"')" "-1500000"

echo "[14] 日志级别 0 = 真静默（E 也不落盘）"
chk "关闭后 sd_err 不写" "$(setup; run_sh 'sd_set_log 0; sd_err test "不该出现"; n=$(grep -c 不该出现 "$SD_LOG" 2>/dev/null); printf %s "${n:-0}"')" "0"
chk "关闭后 sd_warn 不写" "$(setup; run_sh 'sd_set_log 0; sd_warn test "也不该出现"; n=$(grep -c 也不该出现 "$SD_LOG" 2>/dev/null); printf %s "${n:-0}"')" "0"

echo "[15] 面板功率：电流归一与 BCC 噪声过滤"
J=$(setup; run_sh 'printf -- "-15000\n" >"$SD_PS/battery/current_now"; sd_power_json')
case "$J" in *'"ma":15,'*) ok "15000µA → 15mA（不再放大成 15000mA）" ;; *) bad "面板电流放大: $J" ;; esac
J=$(setup; run_sh '_sd_cur_chg_t0=1000; SD_FAKE_UP=1004; printf -- "-1200\n" >"$SD_PS/battery/current_now"; sd_power_json')
case "$J" in *'"ma":1200,'*) ok "电芯电流以 mA 报的机型仍按 mA 认" ;; *) bad "mA 节点被当成 µA: $J" ;; esac
J=$(setup; run_sh 'printf -- "-2500000\n" >"$SD_PS/battery/current_now"
        printf "1,2,3,4,5,6,4210,8,-3,10,11,0,12,13,14,15,16,17,18\n" >"$SD_OPLUS_CHG/bcc_parms"
        sd_power_json')
case "$J" in *'"ma":2500,'*) ok "BCC 噪声 -3mA 不覆盖真实值" ;; *) bad "面板采信了 BCC 噪声: $J" ;; esac

echo "[17] FCC 节点单位按名字判"
chk "50000µA → 50mA" "$(setup; mkdir -p "$ROOT/ps/battery"; run_sh 'printf "50000\n" >"$SD_PS/battery/current_max"; sd_scr_read_ma "$SD_PS/battery/current_max"; printf %s "$_sd_rv"')" "50"
chk "bcc_current 1500mA 仍为 1500" "$(setup; mkdir -p "$ROOT/oplus/battery"; run_sh 'printf "1500\n" >"$SD_OPLUS_CHG/bcc_current"; sd_scr_read_ma "$SD_OPLUS_CHG/bcc_current"; printf %s "$_sd_rv"')" "1500"

echo "[18] 电芯电流单位：见过 >12A 就锁 µA；小读数只在充电中按 mA 认"
chk "未充电时 8000 是 8mA，不是 8A" "$(setup; printf 'Discharging\\n' >"$ROOT/ps/battery/status"; run_sh 'sd_i_norm "$SD_PS/battery/current_now" 8000; printf %s "$_sd_rv"')" "8000"
chk "充电持续 3 秒后 8000 按 mA 节点认（8A）" "$(setup; run_sh '_sd_cur_chg_t0=1000; SD_FAKE_UP=1004; sd_i_norm "$SD_PS/battery/current_now" 8000; printf %s "$_sd_rv"')" "8000000"
# 刚插上电时 Charging 已经置位、电流还没上来：这个窗口里的 µA 小读数不能按 mA 认（会放大 1000 倍）
chk "插电头 3 秒 8000 仍按 µA" "$(setup; run_sh 'SD_FAKE_UP=10; sd_i_norm "$SD_PS/battery/current_now" 8000; printf %s "$_sd_rv"')" "8000"
chk "插电 1 秒后仍不锁 mA" "$(setup; run_sh 'SD_FAKE_UP=10; sd_i_norm "$SD_PS/battery/current_now" 8000 >/dev/null; SD_FAKE_UP=11; sd_i_norm "$SD_PS/battery/current_now" 8000; printf %s "$_sd_rv"')" "8000"
chk "插电 4 秒后才按 mA 认" "$(setup; run_sh 'SD_FAKE_UP=10; sd_i_norm "$SD_PS/battery/current_now" 8000 >/dev/null; SD_FAKE_UP=14; sd_i_norm "$SD_PS/battery/current_now" 8000; printf %s "$_sd_rv"')" "8000000"
chk "见过 2617000 后涓流仍按 µA" "$(setup; run_sh 'sd_i_norm "$SD_PS/battery/current_now" 2617000; sd_i_norm "$SD_PS/battery/current_now" 8000; printf %s "$_sd_rv"')" "8000"
chk "单位锁落盘，新进程照样认" "$(setup; run_sh 'sd_i_norm "$SD_PS/battery/current_now" 2617000' >/dev/null; run_sh 'sd_i_norm "$SD_PS/battery/current_now" 8000; printf %s "$_sd_rv"')" "8000"
chk "临近满电的涓流 8000 不再当成 8A" "$(setup; printf '96\n' >"$ROOT/ps/battery/capacity"; run_sh 'sd_i_norm "$SD_PS/battery/current_now" 8000; printf %s "$_sd_rv"')" "8000"
chk "bcc 旁证：原始值与 bcc 同量级按 mA" "$(setup; printf '96\n' >"$ROOT/ps/battery/capacity"; printf '3000\n' >"$ROOT/oplus/battery/bcc_current"; run_sh 'sd_i_norm "$SD_PS/battery/current_now" 2900; printf %s "$_sd_rv"')" "2900000"
chk "bcc 为噪声时不当旁证" "$(setup; printf '96\n' >"$ROOT/ps/battery/capacity"; printf -- '-3\n' >"$ROOT/oplus/battery/bcc_current"; run_sh 'sd_i_norm "$SD_PS/battery/current_now" 2900; printf %s "$_sd_rv"')" "2900"
chk "判定为 mA 节点后，放电读数也按 mA" "$(setup; run_sh '_sd_cur_chg_t0=1000; SD_FAKE_UP=1004; sd_i_norm "$SD_PS/battery/current_now" 3000; printf "Discharging\n" >"$SD_PS/battery/status"; sd_i_norm "$SD_PS/battery/current_now" 800; printf %s "$_sd_rv"')" "800000"

echo
echo "结果：通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
