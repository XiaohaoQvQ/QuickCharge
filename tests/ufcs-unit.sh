#!/bin/sh
# UFCS/PPS 自动提流单测：协议识别、自动接管、交还条件、控制律边界用法：sh tests/ufcs-unit.sh
set -u
BASE=/tmp/qcu
MOD=$BASE/mod
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望 $3，实际 $2）"; fi; }

SRC=$(cd "$(dirname "$0")/.." && pwd)

setup() {
    rm -rf "$BASE"
    mkdir -p "$BASE/data" "$BASE/ps/battery" "$BASE/vot/UFCS_CURR" "$BASE/vot/PPS_CURR" \
             "$BASE/mms/ufcs" "$BASE/mms/pps" "$BASE/mms/vooc" "$BASE/mms/pd" "$BASE/chg" "$MOD"
    ln -sfn "$SRC/lib" "$MOD/lib"
    printf 'Charging\n'         >"$BASE/ps/battery/status"
    printf '9000000\n'          >"$BASE/chg/voltage_now"
    printf '4150000\n'          >"$BASE/ps/battery/voltage_now"
    printf '330\n'              >"$BASE/ps/battery/temp"
    printf '50\n'               >"$BASE/ps/battery/capacity"
    printf '1500\n'             >"$BASE/vot/UFCS_CURR/force_val"
    printf '0\n'                >"$BASE/vot/UFCS_CURR/force_active"
    printf '1500\n'             >"$BASE/vot/PPS_CURR/force_val"
    printf '0\n'                >"$BASE/vot/PPS_CURR/force_active"
    : >"$BASE/chg/charge_technology"
    local p
    for p in ufcs pps vooc pd; do
        printf '0\n' >"$BASE/mms/$p/item_id"
        printf '0\n' >"$BASE/mms/$p/data"
    done
}

mms_on() { printf '1\n' >"$BASE/mms/$1/data"; }

run() {
    SD_DATA=$BASE/data MODDIR=$MOD SD_PS=$BASE/ps SD_VOTABLE=$BASE/vot \
    SD_MMS=$BASE/mms SD_OPLUS_CHG=$BASE/chg SD_OPLUS_USB=$BASE/chg \
    sh -c '. "$MODDIR/lib/qc.sh"; '"$1" 2>/dev/null
}

echo "[1] 协议识别：MMS 在线位优先"
setup; mms_on ufcs
chk "ufcs 在线" "$(run 'sd_proto_resolve; printf %s "$_sd_proto"')" "ufcs"
setup; mms_on pps
chk "pps 在线" "$(run 'sd_proto_resolve; printf %s "$_sd_proto"')" "pps"
setup; mms_on ufcs; mms_on pps
chk "两条同时在线判 unknown" "$(run 'sd_proto_resolve; printf %s "$_sd_proto"')" "unknown"
setup
printf '13\n' >"$BASE/chg/charge_technology"
chk "MMS 全离线退回 tech" "$(run 'sd_proto_resolve; printf %s "$_sd_proto"')" "vooc"
setup
printf '14\n' >"$BASE/chg/charge_technology"
printf '1\n' >"$BASE/vot/UFCS_CURR/force_active"
chk "tech=14 但 votable 已激活 → ufcs" "$(run 'sd_proto_resolve; printf %s "$_sd_proto"')" "ufcs"
setup
printf '14\n' >"$BASE/chg/charge_technology"
printf '1\n' >"$BASE/vot/PPS_CURR/force_active"
chk "tech=14 但 PPS 票在 → pps" "$(run 'sd_proto_resolve; printf %s "$_sd_proto"')" "pps"
setup
printf '14\n' >"$BASE/chg/charge_technology"
rm -rf "$BASE/vot/UFCS_CURR" "$BASE/vot/PPS_CURR"
chk "没有 votable 时 tech=14 是 SVOOC" "$(run 'sd_proto_resolve; printf %s "$_sd_proto"')" "vooc"
setup
printf '15\n' >"$BASE/chg/charge_technology"
rm -rf "$BASE/vot/UFCS_CURR" "$BASE/vot/PPS_CURR"
chk "tech=15 是 UFCS" "$(run 'sd_proto_resolve; printf %s "$_sd_proto"')" "ufcs"
setup
printf '16\n' >"$BASE/chg/charge_technology"
rm -rf "$BASE/vot/UFCS_CURR" "$BASE/vot/PPS_CURR"
chk "tech=16 才是公有档（pd）" "$(run 'sd_proto_resolve; printf %s "$_sd_proto"')" "pd"

echo "[2] 缓存失效：协议变了要能重判"
setup; mms_on ufcs
chk "不 forget 停在旧结论" "$(run 'sd_proto_resolve
        printf "0\n" >"$SD_MMS/ufcs/data"; printf "1\n" >"$SD_MMS/vooc/data"
        sd_proto_resolve; printf %s "$_sd_proto"')" "ufcs"
chk "forget 之后认新的" "$(run 'sd_proto_resolve
        printf "0\n" >"$SD_MMS/ufcs/data"; printf "1\n" >"$SD_MMS/vooc/data"
        sd_proto_forget; sd_proto_resolve; printf %s "$_sd_proto"')" "vooc"

echo "[3] 自动接管：检测到公有快充就写票，不需要开关"
setup; mms_on ufcs
chk "force_active 置 1" "$(run 'sd_uf_tick; cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "1"
chk "lease 落盘" "$(run 'sd_uf_tick; test -f "$SD_RUN/ufcs.lease" && echo yes')" "yes"
chk "lease 记了三字段（路径 原值 起点）" "$(run 'sd_uf_tick; cat "$SD_RUN/ufcs.lease"')" "ufcs 1500 1500"
setup; mms_on pps
chk "PPS 走 PPS 节点" "$(run 'sd_uf_tick; cat "$SD_VOTABLE/PPS_CURR/force_active"')" "1"
setup; mms_on ufcs
printf '0\n' >"$BASE/vot/UFCS_CURR/force_val"
chk "票值为 0 不接管" "$(run 'sd_uf_tick; cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "0"
chk "票值过小只做短退避" "$(run 'sd_uf_tick; test -f "$SD_RUN/ufcs.hold" || test -f "$SD_RUN/ufcs.soft" && echo yes')" "yes"
chk "退避期内不再写" "$(run 'sd_uf_tick; sd_uf_tick; cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "0"
# 20A 以上的票值不存在：12~20A 只可能是 µA 节点报的 12~20mA，不能按 mA 认。
setup; mms_on ufcs
printf '15000\n' >"$BASE/vot/UFCS_CURR/force_val"
chk "15000 判为 µA（15mA）并退避" "$(run 'sd_uf_read "$SD_VOTABLE/UFCS_CURR"; printf "%s %s " "$_sd_uf_u" "$_sd_uf_val"
        sd_uf_tick >/dev/null 2>&1; test -f "$SD_RUN/ufcs.soft" && echo soft')" "ua 15 soft"
chk "锁过 µA 后 11000 不再按 mA 认" "$(setup; mms_on ufcs
        run 'sd_uf_read "$SD_VOTABLE/UFCS_CURR" >/dev/null 2>&1
             printf "15000\\n" >"$SD_VOTABLE/UFCS_CURR/force_val"; sd_uf_read "$SD_VOTABLE/UFCS_CURR"
             printf "11000\\n" >"$SD_VOTABLE/UFCS_CURR/force_val"; sd_uf_read "$SD_VOTABLE/UFCS_CURR"
             printf "%s %s " "$_sd_uf_u" "$_sd_uf_val"')" "ua 11 "
chk "µA 锁落盘，守护重启后仍认" "$(setup; mms_on ufcs
        run 'sd_uf_read "$SD_VOTABLE/UFCS_CURR"' >/dev/null 2>&1
        printf '15000\n' >"$BASE/vot/UFCS_CURR/force_val"; run 'sd_uf_read "$SD_VOTABLE/UFCS_CURR"' >/dev/null 2>&1
        printf '11000\n' >"$BASE/vot/UFCS_CURR/force_val"
        run 'sd_uf_read "$SD_VOTABLE/UFCS_CURR"; printf "%s %s " "$_sd_uf_u" "$_sd_uf_val"')" "ua 11 "
chk "双电芯整包电压折算成单芯" "$(setup; mms_on ufcs
        printf '8000000\n' >"$BASE/ps/battery/voltage_now"
        run 'sd_uf_batt_mv; printf %s "$_sd_uf_mv"')" "4000"

# 拔线那一帧票值也是 0：那时候不该记退避，否则插上后要白等一整轮才准接管。
setup; mms_on ufcs
printf '0\n' >"$BASE/vot/UFCS_CURR/force_val"
printf '0\n' >"$BASE/chg/voltage_now"
chk "无输入不记退避" "$(run 'sd_uf_tick; test -f "$SD_RUN/ufcs.soft" && echo yes || echo no')" "no"
setup; mms_on ufcs
printf '0\n' >"$BASE/vot/UFCS_CURR/force_val"
rm -f "$BASE/chg/voltage_now"
chk "输入节点缺失也不记退避" "$(run 'sd_uf_tick; test -f "$SD_RUN/ufcs.soft" && echo yes || echo no')" "no"
# status 慢半拍：插着 9V、电流已经灌进去（负），status 还挂 Discharging，也要接管。
setup; mms_on ufcs
printf 'Discharging\n'   >"$BASE/ps/battery/status"
printf -- '-1500000\n'   >"$BASE/ps/battery/current_now"
printf '1300000\n'       >"$BASE/chg/current_now"
chk "status 滞后但电流为负仍接管" "$(run 'sd_uf_tick; cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "1"
setup; mms_on ufcs
chk "状态行显示实际票值" "$(run 'sd_uf_tick; sd_uf_line')" "ufcs 接管中 1500mA"

echo "[4] 不该接管的情形"
setup; mms_on ufcs
printf '71\n' >"$BASE/ps/battery/capacity"
chk "71% 高电量不接管" "$(run 'sd_uf_tick; cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "0"
setup; mms_on ufcs
printf '70\n' >"$BASE/ps/battery/capacity"
chk "70% 边界不接管" "$(run 'sd_uf_tick; cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "0"
setup; mms_on ufcs
printf '69\n' >"$BASE/ps/battery/capacity"
chk "69% 仍接管" "$(run 'sd_uf_tick; cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "1"
setup; mms_on ufcs
printf '0\n' >"$BASE/vot/UFCS_CURR/force_val"
printf 'UFCS_CURR: effective=MAX_VOTER type=Min v=5000\n' >"$BASE/vot/UFCS_CURR/status"
chk "额度 5000 由系统自管不接管" "$(run 'sd_uf_tick; cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "0"
setup; mms_on ufcs
printf '0\n' >"$BASE/vot/UFCS_CURR/force_val"
printf 'UFCS_CURR: effective=COOL_DOWN_VOTER type=Min v=1200\n' >"$BASE/vot/UFCS_CURR/status"
chk "额度被压到 1200 才接管" "$(run 'sd_uf_tick; cat "$SD_VOTABLE/UFCS_CURR/force_active"; cat "$SD_VOTABLE/UFCS_CURR/force_val"')" "1
1200"
setup; mms_on vooc
chk "私有快充不写" "$(run 'sd_uf_tick; cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "0"
setup; mms_on ufcs
printf 'Discharging\n' >"$BASE/ps/battery/status"
chk "没在充电不写" "$(run 'sd_uf_tick; cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "0"
setup; mms_on ufcs
chk "手动停用不写" "$(run 'sd_state_set ufcs_auto 0; sd_uf_tick
        cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "0"

echo "[5] 交还：超温、换协议、拔线、系统收回"
setup; mms_on ufcs
printf '430\n' >"$BASE/ps/battery/temp"
chk "开 42℃ 后 43℃ 立刻交还" "$(run 'sd_state_set ufcs_t 42; sd_uf_tick; sd_uf_tick; cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "0"
chk "交还后 lease 清掉" "$(run 'sd_state_set ufcs_t 42; sd_uf_tick; sd_uf_tick; test -f "$SD_RUN/ufcs.lease" || echo gone')" "gone"
setup; mms_on ufcs
chk "交还写了冷却时间" "$(run 'sd_state_set ufcs_t 42; sd_uf_tick
        printf "430\n" >"$SD_PS/battery/temp"
        sd_uf_tick; test -s "$SD_RUN/ufcs.cool" && echo yes')" "yes"
setup; mms_on ufcs
chk "换回 VOOC 抖一拍不交还" "$(run 'sd_uf_tick
        printf "0\n" >"$SD_MMS/ufcs/data"; printf "1\n" >"$SD_MMS/vooc/data"
        sd_uf_tick; test -f "$SD_RUN/ufcs.lease" && echo hold')" "hold"
setup; mms_on ufcs
chk "连续四拍才交还" "$(run 'sd_uf_tick
        printf "0\n" >"$SD_MMS/ufcs/data"; printf "1\n" >"$SD_MMS/vooc/data"
        sd_uf_tick; sd_uf_tick; sd_uf_tick; sd_uf_tick
        cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "0"
setup; mms_on ufcs
chk "收回 active 三拍后重夺不放手" "$(run 'sd_uf_tick
        i=0; while [ $i -lt 3 ]; do
            printf "0\n" >"$SD_VOTABLE/UFCS_CURR/force_active"; sd_uf_tick; i=$((i+1))
        done; test -f "$SD_RUN/ufcs.lease" && echo hold')" "hold"
setup; mms_on ufcs
chk "连续收回四轮才交还" "$(run 'sd_uf_tick
        i=0; while [ $i -lt 12 ]; do
            printf "0\n" >"$SD_VOTABLE/UFCS_CURR/force_active"; sd_uf_tick; i=$((i+1))
        done; test -f "$SD_RUN/ufcs.lease" || echo gone')" "gone"
setup; mms_on ufcs
chk "系统抢票后的冷却只有 60 秒" "$(run 'sd_uf_tick
        i=0; while [ $i -lt 12 ]; do
            printf "0\n" >"$SD_VOTABLE/UFCS_CURR/force_active"; sd_uf_tick; i=$((i+1))
        done; awk "{print \$2}" "$SD_RUN/ufcs.cool"')" "60"
setup; mms_on ufcs
# 切协议要抖够 4 拍才真交还；只切一拍时票值还在，读到的不是「写回值」
chk "原票值写回" "$(run 'sd_uf_tick; sd_uf_tick
        printf "0\n" >"$SD_MMS/ufcs/data"; printf "1\n" >"$SD_MMS/vooc/data"
        sd_uf_tick; sd_uf_tick; sd_uf_tick; sd_uf_tick
        cat "$SD_VOTABLE/UFCS_CURR/force_val"')" "1500"

# 交还后强制槽必须回到接管前的原值（通常是 0），不能留 effective 的残值：
# 留了残值，下次接管读到 >=800 会把它当成系统额度，绕过「额度够就不接管」。
setup; mms_on ufcs
printf '0\n' >"$BASE/vot/UFCS_CURR/force_val"
printf 'UFCS_CURR: effective=COOL_DOWN_VOTER type=Min v=1200\n' >"$BASE/vot/UFCS_CURR/status"
run 'sd_uf_engage ufcs'
chk "租约记「原值 起点」两段" "$(cat "$BASE/data/run/ufcs.lease" 2>/dev/null)" "ufcs 0 1200"
printf '5400\n' >"$BASE/vot/UFCS_CURR/force_val"
run 'sd_uf_release'
chk "交还写回原值 0（不是 effective 1200）" "$(cat "$BASE/vot/UFCS_CURR/force_val")" "0"
printf 'UFCS_CURR: effective=MAX_VOTER type=Min v=5000\n' >"$BASE/vot/UFCS_CURR/status"
run 'sd_uf_engage ufcs'
chk "交还后额度 5000 → 不再接管" "$([ -f "$BASE/data/run/ufcs.lease" ] && echo yes || echo no)" "no"

# effective 解析：只认独立成字段的 v=NNNN，行尾带别的键不能读串
setup; mms_on ufcs
printf 'UFCS_CURR: effective=MAX_VOTER type=Min v=7300 extra=1\n' >"$BASE/vot/UFCS_CURR/status"
chk "effective 行尾多字段仍读 7300" "$(run 'sd_uf_effective "$SD_VOTABLE/UFCS_CURR"; printf %s "$_sd_uf_eff"')" "7300"

echo "[6] 控制律：比例步进与边界"
chk "死区不动"             "$(run 'sd_uf_next 2000 4400; printf %s "$_sd_uf_next"')" "2000"
chk "死区边缘 +50 不动"     "$(run 'sd_uf_next 3000 4350; printf %s "$_sd_uf_next"')" "3000"
chk "低于目标 400mV 升 100" "$(run 'sd_uf_next 2000 4000; printf %s "$_sd_uf_next"')" "2100"
chk "超压 100mV 快降 1000"  "$(run 'sd_uf_next 6000 4500; printf %s "$_sd_uf_next"')" "5000"
chk "超压 200mV 降到下限"   "$(run 'sd_uf_next 2000 4600; printf %s "$_sd_uf_next"')" "800"
chk "升流单步封顶 200"      "$(run 'sd_uf_next 1000 3000; printf %s "$_sd_uf_next"')" "1200"
chk "降流单步封顶 3000"     "$(run 'sd_uf_next 5000 6400; printf %s "$_sd_uf_next"')" "2000"
chk "下限 800"              "$(run 'sd_uf_next 1200 6400; printf %s "$_sd_uf_next"')" "800"
chk "上限 6000"             "$(run 'sd_uf_next 5900 3000; printf %s "$_sd_uf_next"')" "6000"

echo "[7] 参数边界"
chk "目标电压越界回落 4400" "$(run 'sd_state_set ufcs_mv 5000; sd_uf_mv')" "4400"
chk "目标电压 4300 原样"    "$(run 'sd_state_set ufcs_mv 4300; sd_uf_mv')" "4300"
chk "熔断温度 0 = 无上限"   "$(run 'sd_state_set ufcs_t 0; sd_uf_tmax')" "0"
chk "熔断温度 35 越界回落 46" "$(run 'sd_state_set ufcs_t 35; sd_uf_tmax')" "46"
chk "熔断温度 101 越界回落 46" "$(run 'sd_state_set ufcs_t 101; sd_uf_tmax')" "46"
chk "熔断温度 50 原样"      "$(run 'sd_state_set ufcs_t 50; sd_uf_tmax')" "50"
setup
chk "默认（没设过）= 46"    "$(run 'sd_uf_tmax')" "46"

echo "[7b] 熔断线：默认 46，滑块最右（0）不设墙"
setup; mms_on ufcs
printf '500\n' >"$BASE/ps/battery/temp"      # 50.0℃
chk "默认 46：50℃ 撤票" "$(run 'sd_uf_tick; test -f "$SD_RUN/ufcs.lease" || echo gone')" "gone"
setup; mms_on ufcs
printf '450\n' >"$BASE/ps/battery/temp"      # 45.0℃，低于 46
chk "默认 46：45℃ 正常接管" "$(run 'sd_uf_tick; test -f "$SD_RUN/ufcs.lease" && echo hold')" "hold"
setup; mms_on ufcs
printf '500\n' >"$BASE/ps/battery/temp"
chk "设 0（无上限）：50℃ 仍接管" "$(run 'sd_state_set ufcs_t 0; sd_uf_tick; test -f "$SD_RUN/ufcs.lease" && echo hold')" "hold"
setup; mms_on ufcs
printf '500\n' >"$BASE/ps/battery/temp"
chk "设 42℃：50℃ 撤票" "$(run 'sd_state_set ufcs_t 42; sd_uf_tick; test -f "$SD_RUN/ufcs.lease" || echo gone')" "gone"

echo "[8] 单位兼容：µA 节点写回仍是 µA"
setup
printf '1500000\n' >"$BASE/vot/UFCS_CURR/force_val"
mms_on ufcs
chk "接管后仍是 µA 量级" "$(run 'sd_uf_tick; v=$(cat "$SD_VOTABLE/UFCS_CURR/force_val")
        [ "$v" -gt 100000 ] && echo ua || echo ma')" "ua"

echo "[9] 接线：守护分片、面板只读、命令可用"
grep -q 'feat/ufcs.sh' "$SRC/lib/qc.sh" && ok "qc.sh 加载 ufcs" || bad "qc.sh 没加载"
grep -q 'sd_uf_tick' "$SRC/service.sh" && ok "守护调用 tick" || bad "守护没调用"
grep -q 'sd_uf_recover' "$SRC/service.sh" && ok "开机复位接管" || bad "没有复位"
grep -q 'sd_uf_release "守护退出"' "$SRC/service.sh" && ok "退出时撤票" || bad "退出不撤票"
grep -q 'id="ufV"' "$SRC/webroot/index.html" && ok "面板有提流状态" || bad "面板没有状态"
grep -q 'id="ufBtn"\|id="ufOn"' "$SRC/webroot/index.html" && bad "不该有开关" || ok "没有开关"
grep -q '"proto":"%s"' "$SRC/action.sh" && ok "check 输出协议" || bad "没输出协议"
grep -q 'ufcs mv <4000-4600>' "$SRC/action.sh" && ok "命令行有 ufcs" || bad "命令行没有"

echo
echo "结果：通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
