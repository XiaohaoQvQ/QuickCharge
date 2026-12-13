#!/bin/sh
# 发版前机械检查。
set -u
FULL=0
SELF=0
if [ "${1:-}" = "--full" ]; then FULL=1; shift; fi
if [ "${1:-}" = "--self" ]; then SELF=1; shift; fi
A=${1:-$(cd "$(dirname "$0")/.." && pwd)}
B=${2:-}
fail=0
ok()   { printf '  ok   %s\n' "$1"; }
bad()  { printf '  FAIL %s\n' "$1"; fail=$((fail + 1)); }
same() { if cmp -s "$1" "$2"; then ok "$3"; else bad "$3"; fi; }
has()  { if grep -aqF -- "$2" "$1" 2>/dev/null; then ok "$3"; else bad "$3"; fi; }
nhas() { if grep -aqF -- "$2" "$1" 2>/dev/null; then bad "$3"; else ok "$3"; fi; }
# lib/ 已分层，守卫按目录递归查，不再绑死单个文件
hasq()  { if grep -raqF -- "$2" "$1" 2>/dev/null; then ok "$3"; else bad "$3"; fi; }
nhasq() { if grep -raqF -- "$2" "$1" 2>/dev/null; then bad "$3"; else ok "$3"; fi; }
num()  { wc -l <"$1" 2>/dev/null | tr -d ' '; }
# 文档里的行/项用「文件里含某段文字的那一行」定位，再取行内数字。
line()  { grep -F -- "$1" "$2" 2>/dev/null; }
n1()    { printf '%s' "$1" | grep -o '[0-9][0-9]*' | head -1; }
nl()    { printf '%s' "$1" | grep -o '[0-9][0-9]*' | tail -1; }
# 描述, 文档写的值, 实际值
chknd() { if [ -n "$2" ] && [ "$2" = "$3" ]; then ok "$1 = $3"; else bad "$1：文档写 ${2:-（没写）}，实际 $3"; fi; }

# 跨仓模式：显式给了 B 且目录存在，且对端已分层（聚合入口里 source core/）
CROSS=0
if [ "$SELF" != 1 ] && [ -n "$B" ] && [ -d "$B" ]; then
    if grep -q 'core/util.sh' "$B/lib/qc.sh" 2>/dev/null; then
        CROSS=1
    fi
fi

# 在 C 仓里跑这份脚本的人，很容易写成「A=C 仓、B=主仓」。
if [ "$(sed -n 's/^channel=//p' "$A/module.prop" 2>/dev/null | head -1)" = c ] &&
   [ "$(sed -n 's/^channel=//p' "$B/module.prop" 2>/dev/null | head -1)" = shell ]; then
    _swap=$A; A=$B; B=$_swap
    echo "（参数顺序反了：按 module.prop 的 channel 换成 主仓=$A / C 仓=$B）"
fi

if [ "$CROSS" = 1 ]; then
echo "[1] 两仓源码与测试一致"
same "$A/src/qcmon.c"      "$B/src/qcmon.c"      "src/qcmon.c 逐字节一致"
same "$A/tests/c-test.sh"  "$B/tests/c-test.sh"  "tests/c-test.sh 逐字节一致"
# 这份拷贝 3.1.11 分叉了 16 行（versionCode 反算、去重只在主仓），发版时全绿也没发现，就是因为清单里没有它。
same "$A/tests/preflight.sh" "$B/tests/preflight.sh" "tests/preflight.sh 逐字节一致"
# 3.1.14 验收：C 仓的仿真还停在 3.1.12，实跑 610/3，而 C 仓 preflight 报「全绿」—— 因为清单里没有它。
same "$A/tests/sim/run.sh" "$B/tests/sim/run.sh" "tests/sim/run.sh 逐字节一致"
# WebUI 两仓同源。
same "$A/webroot/index.html" "$B/webroot/index.html" "webroot/index.html 逐字节一致"
same "$A/tests/cli-test.sh" "$B/tests/cli-test.sh" "tests/cli-test.sh 逐字节一致"
# 入口脚本按 channel 分工，内容本来就不同：shell 仓是完整实现，C 仓是 trampoline。
# 只核对 lib/qc.sh（策略参照）与各自的存在性。
same "$A/lib/qc.sh" "$B/lib/qc.sh" "lib/qc.sh 逐字节一致"
for f in customize.sh post-fs-data.sh action.sh service.sh uninstall.sh; do
    if [ -f "$A/$f" ] && [ -f "$B/$f" ]; then ok "$f 两仓都在"; else bad "$f 有一仓缺失"; fi
done
else
echo "[1] 跨仓比对跳过：单仓自检，或 C 仓尚未迁移到分层结构"
echo "    3.2.0 起 lib/ 按域拆分，C 仓跟进后这里会恢复逐字节硬校验"
fi

if [ "$CROSS" = 1 ]; then
echo "[2] C 版二进制带得动本轮修复"
BIN=$B/bin/qcmon
if [ -f "$BIN" ]; then
    # 特征串是唯一骗不过的东西：版本号可以由构建脚本注入，功能串不行。
    for t in /pc_port/ /wireless/ input_current_limit 降流解锁; do
        has "$BIN" "$t" "bin 含 $t"
    done
    # 3.1.5 之前的老实现，出现即说明编的是旧源码
    nhas "$BIN" "息屏保持（回写 FCC" "bin 不含已删除的旧文案"
    # 3.1.13 删掉了对 cool_down 的写入。
    nhas "$BIN" "降流解除" "bin 不再写 cool_down（无「降流解除」）"
else
    bad "$BIN 不存在"
fi
else
echo "[2] 跳过 C 仓二进制检查（单仓模式；C 仓独立跑自己的 preflight）"
fi
# 主仓自带的源码守卫，与 C 仓在不在无关
has  "$A/src/qcmon.c" "拒绝启动" "qcmon 校验 channel"
# 两处在说「有温度兜底」的假话。
nhas "$A/webroot/index.html" "≥46℃ 撤销" "WebUI 静态文案不承诺 46℃ 撤销"
# C 侧同源的残留：3.1.0 删熔断、3.1.3 删亮屏温度闸、3.1.8 删 curr 备份，函数体删了注释和分支还留着，上轮只查了 lib/qc.sh，C 里的一直没进视野。
for f in src/qcmon.c lib/qc.sh; do
    nhas "$A/$f" "电池偏热" "$f 无「电池偏热」分支"
    nhas "$A/$f" "熔断" "$f 无熔断残留"
done
nhas "$A/src/qcmon.c" "g_curr_orig" "src/qcmon.c 无 curr.orig 死代码"
# cool_down：两侧 3.2.23 起都带条件地写 0（解锁），必须同时有复查、回退与拉黑
nhas "$A/src/qcmon.c" "降流解除反噬" "src/qcmon.c 无 3.1.x 的「反噬」注释残留"
has  "$A/src/qcmon.c" "降流解锁：cool_down" "src/qcmon.c 写 cool_down 时打解锁日志"
has  "$A/src/qcmon.c" "cool.bad" "src/qcmon.c 有反噬拉黑"
has  "$A/src/qcmon.c" "cool_restore" "src/qcmon.c 有原值还原函数"
nhas "$A/src/qcmon.c" "只记录不写入" "src/qcmon.c 不再声称只读"
hasq "$A/lib" "降流解锁：cool_down" "lib/qc.sh 写 cool_down 时打解锁日志"
hasq "$A/lib" "SD_COOL_BAD" "lib/qc.sh 有反噬拉黑"
hasq "$A/lib" "sd_cool_restore" "lib/qc.sh 有原值还原函数"
nhasq "$A/lib" "只记录不写入" "lib/qc.sh 不再声称只读"
nhas "$A/service.sh" '_ws=3' "service.sh 充电时不再压到 3s"

# 电压红线：过压不可逆，C 守护与参考实现两侧都要有，且必须在 2 秒切片里跑
has  "$A/src/qcmon.c" "电压红线" "src/qcmon.c 有电压红线"
has  "$A/src/qcmon.c" "ovp_tick()" "src/qcmon.c 切片里跑了 ovp_tick"
nhasq "$A/lib" "CHG_DISABLE/force_val" "电压红线不写 CHG_DISABLE（停充归原厂）"
hasq "$A/lib" "电压红线" "lib 有电压红线"

# 功率助推：驱动按真实电池温度算 FCC，伪装 thermal_zone 骗不到它，只能直接写 FCC。
# 保持写入必须在 2 秒切片里，否则驱动按自己节拍重算，目标值压不住。
hasq "$A/lib" "sd_boost_tick" "lib 有功率助推"
has  "$A/service.sh" "sd_boost_tick" "主循环跑了 sd_boost_tick"
has  "$A/service.sh" "sd_boost_hold" "2 秒切片里保持 boost 目标"

# 跨开机时间戳必须用 uptime，且要能识别「now < 戳」= 上次开机写的
hasq "$A/lib" "SD_FAKE_UP" "qc_up 支持单测覆盖"
has  "$A/lib/feat/charge.sh" "t=\$(qc_up 2>/dev/null)" "cool.orig 用 uptime 记时间"
has  "$A/lib/feat/ufcs.sh" 'if [ "$now" -lt "$t" ]' "UFCS 退避识别跨开机"
has  "$A/lib/cfg/mount.sh" 'if [ "$now" -lt "$last" ]' "补挂计数识别跨开机"
has  "$A/lib/feat/scr.sh" "local tgt cur _bt_fail=0" "boost 失败计数每轮复位"
has  "$A/lib/feat/scr.sh" 'f "$SD_OVP_HOLD" ] && return 0' "boost 保持受红线约束"
has  "$A/uninstall.sh" "boost.orig" "卸载还原 boost.orig"
nhasq "$A/lib" "带 42℃ 真值熔断" "注释不再声称有 42℃ 熔断"
nhasq "$A/lib" "boost_ma=.*-1" "boost 默认值不是关闭"

# SIGHUP 必须是重载信号：daemon_kick 用它通知守护刷新，注册成 on_term 时
# 每改一次设置都会杀守护并走 restore_all，用户看到的是「设完温度立刻还原」。
_prev=$(grep -B1 'sigaction(SIGHUP' "$A/src/qcmon.c" 2>/dev/null | head -1)
case "$_prev" in
    *on_usr1*) ok "SIGHUP 注册为重载（不是终止）" ;;
    *) bad "SIGHUP 仍按终止处理：设置类命令会杀守护" ;;
esac
has "$A/src/qcmon.c" "charge_batt_spoof" "C 充电时压电池温区"
has "$A/src/qcmon.c" "battery/bcc_max" "C 电流候选表含 bcc_max"
# C 仓的 service.sh 是 trampoline，这段只在 shell 仓检查
if grep -q '_sd_temp_fail' "$A/service.sh" 2>/dev/null; then
    has "$A/service.sh" '_sd_temp_fail=$((_sd_temp_fail + 1))' "温度读不到会累计重扫"
else
    ok "service.sh 是 trampoline，跳过温度重扫断言"
fi
hasq "$A/uninstall.sh" "qcmon" "卸载白名单认 qcmon"

# boot_completed 超时不能退出：慢开机机型会被整段跳过，守护根本不启动。
# C 仓 service.sh 是 trampoline，这段只在 shell 仓检查。
if grep -q 'sd_wait_boot' "$A/service.sh" 2>/dev/null; then
    nhas "$A/service.sh" 'boot_completed 未在 60s 内就绪，退出' "boot 超时不退出"
    has  "$A/service.sh" '继续启动（守护内会再等一轮）' "boot 超时后继续启动"
else
    ok "service.sh 是 trampoline，跳过 boot 超时断言"
fi

# 3.1.14：日志里得有功率。
hasq "$A/lib" "_sd_chg_emit" "lib/qc.sh 快照在 1 级降级为 I"
nhasq "$A/lib" '${_sd_lv:-0}" -ge 2 ] || return 0' "快照门禁不再卡在 2 级"
# 双守护：qcmon 自己校验通道，shell 侧收掉并存的 qcmon，两边都要在
[ "$CROSS" = 1 ] && has "$BIN" "不是 c" "bin 带通道闸"
has  "$A/src/qcmon.c" "拒绝启动" "C 守护自校验通道，残留实例不并入"
# 一个变量两个主人：以前 service.sh 当开关、sd_scr_tick 当状态，每轮互相踩出两条日志
has  "$A/src/qcmon.c" "screen_tick" "屏幕判定独立成 screen_tick"
nhas "$A/service.sh" '_sd_scr_log=1' "service.sh 不再改 sd_scr_tick 的状态"
# 混合安装（module.prop 新、脚本旧）只能靠节拍反推，指纹要写进启动日志
hasq "$A/lib" "sd_file_sum" "有代码指纹函数"
has  "$A/src/qcmon.c" '代码指纹 %s-%s' "启动日志记代码指纹"
# 只给数量时「fcc 节点=none」追不下去，命中清单与 cool_down 可读性都要记
hasq "$A/lib" "charge nodes 命中" "env 记命中的电流节点"
hasq "$A/lib" "cool_down 节点存在但读不到" "cool_down 读不到不静默"

# 3.1.15：覆盖文件不会重启已经起来的进程。
hasq "$A/lib" "sd_daemon_ver_chk" "有「守护跑的是不是这份代码」的校验"

# 3.2.1：5-10W 的根因是「ColorOS 按壳温分级降流，而壳温伪装写了不校验」。
hasq "$A/lib" "sd_shell_verify" "壳温写完要回读校验"
hasq "$A/lib" "no_effect" "壳温没压住要报 no_effect"
hasq "$A/lib" "sd_pwr_cause" "cool_down 要给出归因"
hasq "$A/lib" "spoof_failed" "归因含 spoof_failed 分支"
hasq "$A/lib" "sd_shell_fmt_detect" "shell-temp 格式自适应"

# 3.2.3：三个「点一下又好了」都不是配置问题，是判定被当成永久结论缓存下来。
hasq "$A/lib" "qc_phase_boot" "phase 判据认 boot_id"
has  "$A/src/qcmon.c" "boot=%s" "post-fs-data 落痕带 boot_id"
nhasq "$A/lib" 'up" -le 600' "旧格式不再按 600 秒收紧"
hasq "$A/lib" "sd_scr_node_bad" "写入失败的节点进 bad 并轮换"
hasq "$A/lib" 'del "/$rel"' "NoMount 逐条 nm del 后再 add"

# 3.2.4：真机日志里 post-fs-data 打着「执行 rebuild 重建」却什么都没做。
hasq "$A/lib" "sd_ovr_file_count" "覆盖层空判据按文件数（目录残骸不算）"
hasq "$A/lib" "sd_mount_watch" "有守护侧覆盖层兜底"
has  "$A/src/qcmon.c" "mount_watch();" "C 守护循环接了 mount_watch"
nhas "$A/service.sh" "_mnt_n" "兜底不再依赖恒空的 mounts.list"
hasq "$A/lib" "已按镜像目录复原" "nm.list 丢了能按镜像复原"
hasq "$A/lib" '产物=$_ovn' "env phase 行带产物数"

# 3.2.2：PMS110 上 10 个 AOSP 候选一个都不存在，fcc 直接判 none，亮屏快充整条路径放弃。
hasq "$A/lib" "bcc_current" "候选表含 ColorOS 的 bcc_current"
hasq "$A/lib" "normal_current_now" "候选表含 normal_current_now"
hasq "$A/lib" "sd_charge_batt_spoof" "charge 模式压电池温区"
hasq "$A/lib" "batt_stop" "电池伪装带真实温度撤销线（batt stop 可设 0 关闭）"
hasq "$A/lib" "sd_curr_report" "fcc 判 none 时给出候选清单"
nhasq "$A/lib" "亮屏降流标记" "旧的「只读标记」文案已替换"
# shell-temp 直接写死的猜测格式（t 从 0 数到 9 那种）不能回到 spoof.sh：它绕过了格式探测，再出现就是回退。
nhasq "$A/lib/thermal/spoof.sh" 't=0' "spoof.sh 不再硬编码 shell-temp 通道循环"
hasq "$A/lib" "跑的不是磁盘上这份代码" "换人时写明理由"
has  "$A/src/qcmon.c" "daemon.ver" "守护启动时把指纹落盘"
# 位置也是内容：指纹必须在守护进入主循环之前落地，否则崩溃退出就没有可对照的版本
_l_vchk=$(grep -n 'daemon.ver' "$A/src/qcmon.c" 2>/dev/null | head -1 | cut -d: -f1)
_l_skip=$(grep -n 'while (!g_stop)' "$A/src/qcmon.c" 2>/dev/null | head -1 | cut -d: -f1)
if [ -n "$_l_vchk" ] && [ -n "$_l_skip" ] && [ "$_l_vchk" -lt "$_l_skip" ]; then
    ok "指纹落盘在主循环之前（第 $_l_vchk 行 < $_l_skip 行）"
else
    bad "指纹落盘位置不对：${_l_vchk:-?} vs 主循环 ${_l_skip:-?}"
fi
# 平台从 other 认对之后候选表要重算，否则 8 次重试被第一次的缓存让成空转
hasq "$A/lib" "_sd_curr_plat" "候选表记住建表时的平台"
has  "$A/src/qcmon.c" "g_curr_plat" "C 侧同样重算"
# 3.1.0 就删掉的函数，3.1.14 还在 sd_dump_env 里被调用：每次 dump 一条「command not found」到 stderr。
nhasq "$A/lib" "sd_limit_for_type_v" "无已删函数的孤儿调用"
# 3.1.13 起 cool_tick 只读，注释里不该再讲「2.5A 闸」「去写 0」
nhas "$A/src/qcmon.c" "2.5A 闸" "注释不再引用已删的降流闸"
nhas "$A/src/qcmon.c" "g_tick_n % 20 == 1" "C 侧重探周期与 shell 对齐（每 4 轮）"
# 3.1.16：覆盖层「内容相同 = 还挂着」这条误判必须彻底消失，否则改写无效会被伪装成一切正常（一加 15 现场就是这么被藏的）。
hasq "$A/lib" "sd_mounts_root_ok" "挂载存活改按 mountinfo root 判断"
nhasq "$A/lib" "sd_mounts_content_ok" "不再用「内容相同」当挂载证据"
hasq "$A/lib" "改写无差异" "改写产物与原件相同会告警"
# post-fs-data 失败可观测：C 侧逐阶段落痕，service 读它并强制补建
has  "$A/src/qcmon.c" 'phase_write("done")' "post-fs-data 阶段落痕到 done"
has  "$A/src/qcmon.c" "phase.pfs" "service 读 post-fs-data 痕迹"
has  "$A/src/qcmon.c" "safe-mode" "service 不把安全模式当失败重建"
# 日志受 log_level 控制，conf_load 之前写 I 级会被吞掉；app_pfs 必须先把配置读进来
_l_lock=$(grep -n 'stale_clean();' "$A/src/qcmon.c" | head -1 | cut -d: -f1)
_l_load=$(grep -n '^    conf_load();' "$A/src/qcmon.c" | head -1 | cut -d: -f1)
if [ -n "$_l_lock" ] && [ -n "$_l_load" ] && [ "$_l_lock" -gt "$_l_load" ]; then
    ok "清理残留锁在 state 加载之后（第 ${_l_lock} 行 > ${_l_load} 行）"
else
    bad "清理残留锁写在 state 加载之前，日志里看不到（${_l_lock:-?} vs ${_l_load:-?}）"
fi
hasq "$A/lib" "平台已认对" "候选表重建留痕"

echo "[3] 版本号自洽"
v_prop=$(sed -n 's/^version=//p' "$A/module.prop" | head -1)
vc_prop=$(sed -n 's/^versionCode=//p' "$A/module.prop" | head -1)
v_upd=$(grep -o '"version": *"[^"]*"' "$A/update.json" | sed 's/.*"\([^"]*\)"$/\1/')
vc_upd=$(grep -o '"versionCode": *[0-9]*' "$A/update.json" | grep -o '[0-9]*$')
[ "$v_prop" = "$v_upd" ] && ok "update.json version=$v_upd" || bad "update.json version=$v_upd ≠ module.prop $v_prop"
[ "$vc_prop" = "$vc_upd" ] && ok "update.json versionCode=$vc_upd" || bad "versionCode $vc_upd ≠ $vc_prop"

# versionCode 在 3.1.10 换了第三代编码。
vcmaj=${v_prop%%.*}; _rest=${v_prop#*.}
vcmin=${_rest%%.*}; vcrev=${_rest#*.}; vcrev=${vcrev%%-*}
vcch=$(sed -n 's/^channel=//p' "$A/module.prop" | head -1)
if [ "$vcch" = c ]; then vcbit=0; else vcbit=1; fi
vc_calc=$(( ${vcmaj:-0} * 1000000 + ${vcmin:-0} * 10000 + ${vcrev:-0} * 100 + vcbit ))
# 3.1.10 之前的号是历史编码（3.0.12=300025、3.1.9=301901），不回溯重算，老 tag 上跑不误报
if [ "$vc_calc" -ge 3011001 ]; then
    chknd "versionCode 反算（$v_prop → $vc_calc）" "$vc_prop" "$vc_calc"
else
    ok "versionCode 反算跳过：$v_prop 早于 3.1.10 的 7 位编码"
fi
# tag 规则：shell 仓 v3.2.24，C 仓 3.2.24-c（-c 通道不带 v）。
# 3.2.24 那次 tag 漏了 v、update.json 却按带 v 写，更新链接 404 了一整天没人发现——
# 只比「字符串里含版本号」不够，得比 tag 段本身。
case "$v_prop" in
    *-c) _want_tag="$v_prop" ;;
    *)   _want_tag="v$v_prop" ;;
esac
_zipurl=$(grep -o '"zipUrl": *"[^"]*"' "$A/update.json" | sed 's/.*"\([^"]*\)"$/\1/')
case "$_zipurl" in
    *"/download/$_want_tag/"*) ok "zipUrl tag=$_want_tag" ;;
    *) bad "zipUrl tag 不对：期望 $_want_tag，实际 $_zipurl" ;;
esac

# README 不在打包范围，升级时最容易被忘掉。
if [ "$vcch" = c ]; then
    ok "当前是 C 仓副本：跳过 2 条主仓 README 数字检查（全量请看主仓的 preflight）"
else

# 文档里的行数已经在三轮里漂移过两次，靠人眼看不住，直接和 wc -l 比。
echo "[4] 文档数字与代码一致"
# lib/ 已分层，核对的是全目录总行数（聚合入口 + 各域模块）
libtotal=$(cat "$A"/lib/*.sh "$A"/lib/*/*.sh 2>/dev/null | wc -l | tr -d ' ')
chknd "README lib/ 总行数" \
    "$(nl "$(line 'lib/' "$A/README.md" | grep '合计' | head -1)")" "$libtotal"
chknd "README src/qcmon.c 行数" \
    "$(nl "$(line 'src/qcmon.c' "$A/README.md" | grep 'C 版源码' | head -1)")" "$(num "$A/src/qcmon.c")"
chknd "README action.sh 行数" \
    "$(nl "$(line 'action.sh' "$A/README.md" | grep '控制入口' | head -1)")" "$(num "$A/action.sh")"
for doc in "$A"/README.md "$A"/RELEASE.md "$A"/docs/*.md; do
    for lang in zh en ko ja; do has "$doc" "id=\"$lang\"" "${doc##*/} $lang"; done
done
has "$A/RELEASE.md" "# $v_prop" "发布说明版本"
if [ "$CROSS" = 1 ]; then
chknd "C README src/qcmon.c 行数" \
    "$(nl "$(line 'src/qcmon.c' "$B/README.md" | grep 'C 守护源码' | head -1)")" "$(num "$B/src/qcmon.c")"
c_cases=$(n1 "$(line 'tests/c-test.sh' "$B/README.md" | grep '项冒烟测试' | head -1)")
# 只查「不少于」，加用例不用回来改这里；漏写/写小才是要拦的
if [ -n "$c_cases" ] && [ "$c_cases" -ge 100 ] 2>/dev/null; then
    ok "C README c-test 项数 = $c_cases（≥100）"
else
    bad "C README c-test 项数：文档写 ${c_cases:-（没写）}，应 ≥100"
fi
chknd "C README c-test 行数" \
    "$(nl "$(line 'tests/c-test.sh' "$B/README.md" | grep '项冒烟测试' | head -1)")" "$(num "$B/tests/c-test.sh")"
chknd "C README lib/qc.sh 行数" \
    "$(nl "$(line 'shell 版核心库' "$B/README.md" | head -1)")" "$(num "$B/lib/qc.sh")"
fi
# 参数表里的默认值和代码里的 SD_DEFAULTS 对不上，比版本号写错更容易坑人：用户会以为自己的 30 是被人改过的，调参也从错的那头开始试。
d_doc=$(grep -F '| `shell_temp` |' "$A/README.md" | grep -o '`[0-9][0-9]*`' | head -1 | tr -d '`')
d_code=$(sed -n 's/^shell_temp=//p' "$A/customize.sh" | head -1)
chknd "README shell_temp 默认值" "$d_doc" "$d_code"
fi

# 用例数静态数不出来（循环里的断言只算一行代码），要跑一遍才准。
if [ "$FULL" = 1 ]; then
    echo "[5] 实跑 c-test 核对用例数（--full）"
    X86=/tmp/qcmon_preflight.$$
    if sh "$A/build-qcmon.sh" x86 "$X86" >/dev/null 2>&1; then
        got=$(sh "$A/tests/c-test.sh" "$X86" 2>/dev/null | sed -n 's/^结果：通过 \([0-9][0-9]*\).*/\1/p')
        cgot=$(sh "$A/tests/cli-test.sh" "$X86" 2>/dev/null | sed -n 's/^结果：通过 \([0-9][0-9]*\).*/\1/p')
        rm -f "$X86"
        if [ "$CROSS" = 1 ]; then
            want=$(n1 "$(line '共 **' "$B/README.md" | head -1)")
            chknd "c-test 用例数（C README）" "$want" "$got"
        else
            printf '  ok   c-test 实跑通过 %s 项（单仓模式，不核对 C README）\n' "$got"
        fi
        printf '  ok   cli-test 实跑通过 %s 项\n' "${cgot:-0}"
        # 单测总数不写死：实跑五个脚本求和，再和 RELEASE 里那行比。
        ut=0
        for t in chg-unit cool-unit ovp-unit boost-unit reboot-unit state-unit mount-unit zone-rank ufcs-unit; do
            result=$(sh "$A/tests/$t.sh" 2>&1) || bad "$t 运行失败"
            n=$(printf '%s\n' "$result" | sed -n 's/.*通过 \([0-9][0-9]*\)，失败.*/\1/p')
            [ "${n:-0}" -gt 0 ] || bad "$t 没有通过记录"
            ut=$((ut + ${n:-0}))
        done
        if [ "$ut" -gt 0 ]; then ok "单元测试共 $ut 项"; else bad "未收集到单元测试结果"; fi
    else
        bad "x86 编译失败，跳过用例数核对"
    fi
fi

echo "[6] TDD 门禁"
for f in tests/tdd.sh tests/lib/case.sh docs/TDD.md tests/cli-test.sh; do
    if [ -f "$A/$f" ]; then ok "存在 $f"; else bad "缺少 $f"; fi
done
if sh -n "$A/tests/tdd.sh" 2>/dev/null; then ok "tdd.sh 语法"; else bad "tdd.sh 语法"; fi
for u in chg-unit cool-unit ovp-unit boost-unit reboot-unit state-unit mount-unit zone-rank ufcs-unit regress-3.2.3 regress-3.2.4 regress-3.2.5; do
    if [ -f "$A/tests/$u.sh" ]; then ok "快层套件 $u"; else bad "快层缺 $u"; fi
done
# 快层是给改代码时用的，文档里必须写出来；否则下一个人还是只会跑 full。
has "$A/README.md" "tests/tdd.sh quick" "README 写了快层命令"
has "$A/docs/TDD.md" "sh tests/tdd.sh red" "TDD 文档写了红-绿流程"
n=$(grep -rl "^t_red " "$A/tests/cases" 2>/dev/null | wc -l | tr -d ' ')
if [ "$n" = 0 ]; then ok "用例里没有残留 t_red 占位"; else bad "$n 个用例仍是 t_red 占位"; fi

echo
[ "$fail" -eq 0 ] && echo "preflight: 全绿" || echo "preflight: $fail 项不合格，别发版"
[ "$fail" -eq 0 ]
