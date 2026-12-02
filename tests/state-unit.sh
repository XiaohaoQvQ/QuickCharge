#!/bin/sh
# sd_module_state 三态：ok 运行中 / reboot 刚装完等重启 / dead 没跑起来用法：sh tests/state-unit.sh
set -u
BASE=/tmp/qcs
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望 $3，实际 $2）"; fi; }

MOD=$(cd "$(dirname "$0")/.." && pwd)
MU=/data/adb/modules_update/quickcharge

# 时钟固定成一个足够大的值，不读 /proc/uptime。
UP=${QC_TEST_UPTIME:-10000}
up() { printf '%s' "$UP"; }

setup() {
    stop_daemon
    rm -rf "$BASE" "$MU"
    mkdir -p "$BASE/data/run" "$BASE/mod"
    cat >"$BASE/mod/service.sh" <<'EOF'
#!/system/bin/sh
sleep 60
EOF
}

# 起一个 cmdline 里带 service.sh 的进程，冒充守护
start_daemon() {
    sh "$BASE/mod/service.sh" &
    D_PID=$!
    sleep 0.2
    printf '%s\n' "$D_PID" >"$BASE/data/run/daemon.pid"
}

stop_daemon() {
    [ -n "${D_PID:-}" ] && kill "$D_PID" 2>/dev/null
    D_PID=""
}

hb() {  # $1=多少秒前的心跳
    t=$(( UP - $1 ))
    [ "$t" -lt 0 ] && t=0
    printf '%s %s\n' "$t" "${D_PID:-$$}" >"$BASE/data/run/hb"
}

run_sh() {
    SD_DATA=$BASE/data MODDIR=$MOD QC_TEST_UPTIME=$UP sh -c '
        . "$MODDIR/lib/qc.sh"
        qc_up() { printf "%s" "${QC_TEST_UPTIME:-10000}"; }
        sd_now_up() { _sd_rv=$(qc_up); }
        sd_state_load
        '"$1" 2>/dev/null
}
state() { run_sh 'sd_module_state; printf "%s" "$_sd_ms"'; }
why()   { run_sh 'sd_module_state; printf "%s" "$_sd_ms_why"'; }

printf '模块状态三态\n'

# 1) 守护在跑、心跳新鲜 → ok
setup; start_daemon; hb 3
chk "守护存活且 3s 前心跳" "$(state)" ok
case "$(why)" in *"pid=$D_PID"*) ok "原因里带 pid" ;; *) bad "原因里没 pid：$(why)" ;; esac

# 2) 守护存活但 300s 没心跳 → dead（卡死，不该报运行中）
setup; start_daemon; hb 300
chk "守护 300s 没心跳" "$(state)" dead
case "$(why)" in *"没有心跳"*) ok "原因说明心跳停了" ;; *) bad "原因不明确：$(why)" ;; esac

# 3) pid 文件指向已死进程，但这次开机跑过启动脚本 → dead
setup
run_sh 'sd_boot_mark'
printf '999999\n' >"$BASE/data/run/daemon.pid"
chk "机跑过、守护没起" "$(state)" dead

# 4) 从没跑过启动脚本（全新安装没重启）→ reboot
setup
chk "没有 boot 标记" "$(state)" reboot

# 5) 安装脚本留了 need_reboot → reboot
setup
run_sh 'sd_boot_mark'
: >"$BASE/data/need_reboot"
chk "need_reboot 存在" "$(state)" reboot

# 6) 有 boot 标记但来自上一次开机 → reboot 3.2.3 起按 boot_id 判，不再拿 uptime 差值猜：同一个 up 值既可能是「本次开机 20 秒前」。
setup
printf 'up=20 boot=00000000-dead-beef-0000-000000000000\n' >"$BASE/data/.boot_id"
chk "标记来自上一次开机（boot_id 不同）" "$(state)" reboot

# 6b) 旧格式（裸 uptime）：up 比当前 uptime 还大只可能是重启前留下的
setup
printf '%s\n' "$(( $(up) + 5000 ))" >"$BASE/data/.boot_id"
chk "旧格式 up 倒退" "$(state)" reboot

# 6c) 旧格式但刚写：算本次开机，不能因为「没有 boot=」就判重启
setup
printf '%s\n' "$(( $(up) - 20 ))" >"$BASE/data/.boot_id"
chk "旧格式 + 刚写 = 本次" "$(state)" dead

# 7) 更新包还在 modules_update → reboot
setup
mkdir -p "$MU" && { : >"$MU/module.prop"; } 2>/dev/null
if [ -f "$MU/module.prop" ]; then
    run_sh 'sd_boot_mark'
    chk "modules_update 在场" "$(state)" reboot
    rm -rf "$MU"
else
    printf '  skip modules_update（无法写入 %s）\n' "$MU"
fi

# 8) boot 标记正好落在本次开机 → 不会误判成 reboot
setup
run_sh 'sd_boot_mark'
chk "刚写完 boot 标记" "$(state)" dead
chk "boot_seen" "$(run_sh 'sd_boot_seen && echo 1 || echo 0')" 1

# 9) 没守护也不该把 dot 的状态搞错：ok 一定带心跳说明
setup; start_daemon; hb 1
case "$(why)" in *"心跳"*|*"刚启动"*) ok "ok 态原因可读" ;; *) bad "ok 态原因：$(why)" ;; esac

# 10) 状态锁：持有者还活着就不能抢，死了才清
setup
printf 'temp_mode=off\n' >"$BASE/data/state.conf"
sh -c 'sleep 30' & HOLD=$!
mkdir -p "$BASE/data/.state.lock"
printf '%s\n' "$HOLD" >"$BASE/data/.state.lock/pid"
run_sh 'sd_state_set temp_mode static'
chk "活锁期间不写" "$(grep '^temp_mode=' "$BASE/data/state.conf")" "temp_mode=off"
chk "活锁不被删掉" "$( [ -d "$BASE/data/.state.lock" ] && echo yes)" "yes"
kill "$HOLD" 2>/dev/null
wait "$HOLD" 2>/dev/null
printf '999999\n' >"$BASE/data/.state.lock/pid"
run_sh 'sd_state_set temp_mode static'
chk "死锁清掉后照写" "$(grep '^temp_mode=' "$BASE/data/state.conf")" "temp_mode=static"
chk "写完释放锁" "$( [ -d "$BASE/data/.state.lock" ] || echo gone)" "gone"

stop_daemon
rm -rf "$BASE" "$MU"
printf '\n通过 %s，失败 %s\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
