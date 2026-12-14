#!/system/bin/sh

MODDIR="${SD_MODDIR:-}"
if [ -z "$MODDIR" ]; then
    MODDIR=$(cd "${0%/*}" 2>/dev/null && pwd)
    [ -f "${MODDIR:-/nonexistent}/lib/qc.sh" ] || MODDIR=$(pwd)
fi
[ -f "$MODDIR/lib/qc.sh" ] || {
    echo "QC: 找不到 lib/qc.sh" >&2
    echo "  当前推导路径: $MODDIR" >&2
    exit 1
}

. "$MODDIR/lib/qc.sh"

# 先读一次配置：日志级别在 state.conf 里，晚读一步，`service 阶段启动` 这类会话标记就会因为 _sd_lv 还是 0 被吞掉，日志只剩后面的 env 头。
sd_state_load

if [ "${SD_PHASE:-}" = "post-fs-data" ]; then
    sd_warn boot "拒绝执行：service.sh 不能在 post-fs-data 阶段运行"
    echo "QC: service.sh 不能在 post-fs-data 阶段运行，已跳过" >&2
    exit 0
fi

# 日志是不是上一轮留下的：有 log.up 按单调时钟判，没有就退回 mtime。
if [ -f "$SD_LOG" ] && ! sd_log_is_current; then
    sd_log_reset
    sd_info boot "清理上一轮日志（post-fs-data 未执行）"
fi
rm -f "$SD_RUN/hb" "$SD_RUN/sensor" 2>/dev/null

sd_apply_state() {
    local mode c nc
    sd_state_load
    mode=${_st_temp_mode:-off}

    [ "$mode" = "dyn" ] && { mode=static; sd_state_set temp_mode static; }
    case "$mode" in
        static) sd_shell_emul "$(sd_shell_target)" ;;
        charge)
            sd_charge_tick ;;

    esac

    c=${_st_core_temp:-off}
    case "$c" in
        ''|off) ;;
        *) if sd_valid_temp "$c"; then sd_spoof_apply core "$c"
           else sd_warn state "core_temp 非法($c)，重置 off"; sd_state_set core_temp off; fi ;;
    esac

    nc=${_st_noncore_temp:-off}
    case "$nc" in
        ''|off) ;;
        *) if sd_valid_temp "$nc"; then sd_spoof_apply noncore "$nc"
           else sd_warn state "noncore_temp 非法($nc)，重置 off"; sd_state_set noncore_temp off; fi ;;
    esac

    sd_hz_boot
    sd_batt_sp_guard
    sd_screen_tick
    sd_scr_tick
    sd_sync_desc

    sd_info boot "状态恢复: temp=$mode core=$c noncore=$nc hz=${_st_hz:-off}"
}

sd_daemon() {
    local lock="$SD_RUN/daemon.lock" holder tick
    local mode last_mode="" cnt=0 _hzr=0 _hz_n=0 _sd_chg=0 _ws=0
    local _log_out="" _log_cnt=0 _sd_scr_once=0 _pid=""
    local _bst="" _cg="" _cgup=""
    _sd_sp=""
    _sd_reload=0

    # 从 WebUI 里拉起的守护，进程还挂在 KSU 给的 cgroup 下：划掉应用时整组被收，
    # setsid 只换 session、不换 cgroup，所以照样跟着死（日志表现就是「守护突然没了，
    # 下次刷新又拉起一个新的」）。这里做两件事：
    #   1) 提高 oom 优先级，别被内存回收顺手带走
    #   2) 尽量退到上一层 pid 组，脱离 WebUI 那一个进程组
    # 写不进去就算了，不能因为这两步影响启动。
    [ -w /proc/self/oom_score_adj ] && printf '%s\n' -1000 >/proc/self/oom_score_adj 2>/dev/null
    if [ -r /proc/self/cgroup ]; then
        _cg=$(sed -n 's/^0:://p' /proc/self/cgroup 2>/dev/null | head -1)
        if [ -n "$_cg" ] && [ "$_cg" != "/" ]; then
            _cgup=$(dirname "$_cg")
            if [ "$_cgup" != "/" ] && [ "$_cgup" != "." ] && \
               [ -w "/sys/fs/cgroup$_cgup/cgroup.procs" ]; then
                printf '%s\n' "$$" >"/sys/fs/cgroup$_cgup/cgroup.procs" 2>/dev/null
            fi
        fi
    fi

    mkdir -p "$SD_RUN" 2>/dev/null
    # 先把「我在启动」写出去，父进程（sd_daemon_launch）才知道这个 pid 该等而不是再拉一个。
    printf '%s\n' "$$" >"$SD_RUN/launch.pid" 2>/dev/null

    # C 守护包：把热路径整个交给 qcmon，不再走下面的 shell 循环。
    if sd_use_c && [ "${SD_SHELL_DAEMON:-0}" != 1 ]; then
        if "$MODDIR/bin/qcmon" -v >/dev/null 2>&1; then
            # qcmon 读 SD_MODDIR（用于回写 module.prop 描述），MODDIR 是兼容旧名
            export SD_DATA
            export SD_MODDIR="$MODDIR"
            export MODDIR
            # 静态守护没有 tzdata，localtime_r 会落 UTC；这里把当前偏移交过去，日志时间才和脚本行一致（+0800）。
            SD_TZ=$(date +%z 2>/dev/null)
            [ -n "$SD_TZ" ] && export SD_TZ
            sd_info daemon "切换到 C 守护 qcmon（shell 版本仍可用 SD_SHELL_DAEMON=1 强制）"
            rm -rf "$lock" 2>/dev/null
            # 指纹先落地再 exec：下一轮 boot 段靠它判断跑的是不是这份代码
            sd_code_ver >"$SD_RUN/daemon.ver" 2>/dev/null
            rm -f "$SD_RUN/launch.pid" 2>/dev/null
            exec "$MODDIR/bin/qcmon"
        fi
        sd_warn daemon "bin/qcmon 无法执行，回退 shell 守护"
    fi

    # 非 C 通道却有个 qcmon 在跑（旧包残留、C 包装过又刷回 shell 包、手动执行过）。
    if [ "$(sd_channel)" != c ] || [ "${SD_SHELL_DAEMON:-0}" = 1 ]; then
        for _p in /proc/[0-9]*; do
            _pid=${_p#/proc/}
            [ "$_pid" = "$$" ] && continue
            grep -qa 'bin/qcmon' "$_p/cmdline" 2>/dev/null || continue
            if kill "$_pid" 2>/dev/null; then
                sd_warn daemon "收掉并存的 qcmon(pid=$_pid)：channel=$(sd_channel)，不该跑 C 守护"
            fi
        done
    fi

    if ! mkdir "$lock" 2>/dev/null; then
        read -r holder 2>/dev/null <"$lock/pid"
        if sd_pid_is_daemon "$holder"; then
            sd_info daemon "已有守护在运行(pid=$holder)，本实例退出"
            exit 0
        fi
        sd_info daemon "清理残留锁(pid=${holder:-空} 已不是守护)"
        rm -rf "$lock" 2>/dev/null
        mkdir "$lock" 2>/dev/null || exit 0
    fi
    # 先写指纹再写 pid：看到 pid 就一定能看到它对应哪份代码
    sd_code_ver >"$SD_RUN/daemon.ver" 2>/dev/null
    printf '%s\n' "$$" >"$lock/pid"
    printf '%s\n' "$$" >"$SD_RUN/daemon.pid"
    rm -f "$SD_RUN/launch.pid" 2>/dev/null
    sd_hb_write

    sd_state_load
    sd_zone_scan
    sd_session daemon "守护启动"
    sd_info daemon "守护启动 pid=$$ cgroup=${_cg:-?}"
    # 上次可能崩在接管中途：先按 lease 撤票，别把 3000mA 的票留在节点上
    sd_uf_recover

    trap 'sd_info daemon "收到 TERM，退出"; sd_uf_release "守护退出"; rm -rf "$SD_RUN/daemon.lock"; rm -f "$SD_RUN/daemon.pid" "$SD_RUN/daemon.ver" "$SD_RUN/launch.pid"; exit 0' TERM INT

    trap 'sd_info daemon "收到重载信号，立即刷新参数"; [ -n "${_sd_sp:-}" ] && kill "$_sd_sp" 2>/dev/null; _sd_reload=1' USR1

    sd_wait_boot || sd_warn daemon "等待 boot_completed 超时，继续启动"

    _sd_clamp "${_st_tick:-15}" 5 300 15; tick=$_sd_rv
    sd_info daemon "循环参数: tick=${tick}s temp=${_st_temp_mode:-off} shell=$(sd_state_int shell_temp 30 20 33)℃ channel=$(sd_channel)"
    # 这行是「本进程加载了哪份代码」的自我记录；sd_dump_env 里那行是「磁盘上是哪份」。
    sd_info daemon "代码指纹 $(sd_code_ver)"

    # 睡眠切片：UFCS/PPS 需要 2 秒的控制周期，主循环本身按 tick（默认 15s）走。
    # 掉功率事件同理：15s 一拍抓不住 10 秒的掉档，2 秒一采才看得见。
    local _hz_last_status=0 _hz_elapsed=0
    _qc_hz_check() {
        sd_hz_guard "$1"; _hzr=$?
        case "$_hzr" in
            1) _hz_n=$((_hz_n+1))
               if [ $((_hz_n%5)) = 1 ]; then
                   sd_info daemon "刷新率目标 ${_st_hz}Hz，最高/最低 $_hz_before → $_hz_peak/$_hz_min，已核验（累计 $_hz_n 次）"
               fi ;;
            2) [ "$_hz_last_status" = "$_hz_reason" ] || sd_warn daemon "刷新率未确认：$_hz_reason，目标 ${_st_hz}Hz，最高/最低 ${_hz_peak:-?}/${_hz_min:-?}" ;;
            3) [ "$_hz_last_status" = low_power ] || sd_info daemon "省电模式或状态未知，暂停刷新率补写" ;;
        esac
        _hz_last_status=$_hz_reason
        return 0
    }
    _sd_pause() {
        local left=$1 step
        _hz_elapsed=0
        while [ "$left" -gt 0 ]; do
            step=$left
            [ "$step" -gt 2 ] && step=2
            sleep "$step" & _sd_sp=$!
            wait $_sd_sp 2>/dev/null
            _sd_sp=""
            left=$((left - step))
            [ "${_sd_reload:-0}" = 1 ] && break
            sd_uf_tick
            sd_pwr_drop_watch
            sd_ovp_tick
            sd_boost_hold
            _hz_elapsed=$((_hz_elapsed+step))
            if [ "$_hz_elapsed" -ge 4 ] && [ "$left" -ge 2 ] && [ "$_sd_screen_on" = 1 ] && sd_hz_hard; then
                _hz_elapsed=0
                [ "${_sd_reload:-0}" = 1 ] || _qc_hz_check fast
            fi
        done
    }

    while :; do
        sd_state_load
        if [ "$_sd_reload" = 1 ]; then
            _sd_reload=0
            _sd_clamp "${_st_tick:-15}" 5 300 15; tick=$_sd_rv
        fi

        if [ ! -f "$MODDIR/service.sh" ]; then
            sd_info daemon "模块目录已移除，守护退出"
            break
        fi

        cnt=$((cnt + 1))
        if [ -z "$_sd_zones" ] || [ "$_sd_temp_fail" -ge 2 ] || [ $((cnt % 40)) -eq 0 ]; then
            sd_zone_scan
            _sd_temp_fail=0
        fi

        sd_screen_tick

        # 电流节点在启动早期可能还没就绪，数量变了补一条（见 sd_curr_watch）
        if [ $((cnt % 4)) -eq 1 ]; then sd_curr_watch; fi

        # 覆盖层兜底：开机阶段没挂上（生成失败、NoMount 规则晚到）就在守护里自动补，不再让用户去面板点「重挂」。
        if [ "$cnt" -eq 1 ] || [ $((cnt % 8)) -eq 4 ]; then sd_mount_watch; fi

        # 屏幕判定只影响日志与轮询间隔，不再影响是否解除降流。
        if [ "$_sd_scr_once" != 1 ]; then
            _sd_scr_once=1
            if [ -n "${_sd_bl_nodes# }" ]; then
                sd_info daemon "屏幕 判定=$([ "$_sd_screen_on" = 1 ] && echo 亮 || echo 灭) 节点=[${_sd_bl_nodes# }]"
            else
                sd_info daemon "屏幕 无亮度节点，按亮屏处理"
            fi
        fi

        _sd_chg=0
        sd_batt_status_v
        case "$_sd_rv" in Charging|Full) _sd_chg=1 ;; esac
        # 电池温度读不到连续两次就重扫温区：节点可能换名或掉线，不能等
        # cnt%40（tick=15 时是 10 分钟）那一轮。这个计数以前只置 0 不递增，
        # 「-ge 2 就重扫」的分支永远是假的。
        sd_batt_temp_v
        case "$_sd_rv" in
            ''|*[!0-9]*) _sd_temp_fail=$((_sd_temp_fail + 1)) ;;
            *)           _sd_temp_fail=0 ;;
        esac
        sd_scr_tick
        sd_boost_tick
        sd_cool_tick
        sd_unlock_tick
        sd_chg_snapshot "$_sd_chg"

        sd_spoof_pending
        sd_batt_sp_guard

        mode=$_st_temp_mode
        if [ "$mode" != "$last_mode" ]; then
            sd_info daemon "温度模式: ${last_mode:-<无>} → $mode"
            last_mode=$mode
            _sd_emul_last=""
            sd_sync_desc
        fi

        [ $((cnt % 12)) -eq 3 ] && sd_sync_desc

        case "$mode" in
            static)
                sd_shell_target >/dev/null
                sd_shell_emul "$_sd_last_out"
                if [ "$_sd_last_out" != "$_log_out" ]; then
                    sd_info daemon "伪装 上报=${_sd_last_out:-0}℃（恒定）"
                    _log_out=$_sd_last_out
                    _log_cnt=0
                else
                    _log_cnt=$((_log_cnt + 1))
                    if [ "$_log_cnt" -ge 60 ]; then
                        sd_info daemon "摘要 上报=${_sd_last_out:-0}℃（恒定）"
                        _log_cnt=0
                    fi
                fi
                ;;
            charge)
                sd_charge_tick
                ;;
            off)
                _sd_last_out=0
                ;;
        esac

        # 以前充电时压到 3s，为的是尽快把 cool_down 清零。
        _ws=$tick
        if [ "$_ws" -gt 10 ]; then
            if { [ -n "$_sd_last_out" ] && [ "$_sd_last_out" != 0 ]; } ||
               [ -f "$SD_UNLOCK_ORIG" ] || [ -f "$SD_BOOST_TGT" ]; then
                _ws=10
            fi
        fi

        sd_ovp_tick
        sd_telemetry_sample
        sd_hb_write
        sd_telemetry_write

        sd_uf_tick

        _qc_hz_check main

        _sd_pause "$_ws"
    done

    rm -rf "$SD_RUN/daemon.lock" "$SD_RUN/daemon.pid" "$SD_RUN/daemon.ver" "$SD_RUN/launch.pid"
    sd_info daemon "守护已停止"
}

if [ "$1" = "--daemon" ]; then
    sd_daemon
    exit 0
fi

sd_session boot "service 阶段启动"

# post-fs-data 这一轮到底跑完没有：它逐阶段写 phase.pfs（见 post-fs-data.sh 顶部 qc_phase）。
_pfs_state=ok
if ! qc_phase_fresh "$SD_DATA/phase.pfs"; then
    _pfs_state=missing
else
    _pfs_step=$(sed -n 's/^.*step=\([A-Za-z-]*\).*$/\1/p' "$SD_DATA/phase.pfs" 2>/dev/null | head -1)
    case "$_pfs_step" in
        done) ;;
        safe-mode) _pfs_state=safe
                   sd_warn boot "post-fs-data 按安全模式跳过挂载（连续开机未完成），本次不重建" ;;
        *) _pfs_state=stuck
           sd_warn boot "post-fs-data 未完成（停在 ${_pfs_step:-?}）：$(cat "$SD_DATA/phase.pfs" 2>/dev/null)" ;;
    esac
fi
[ "$_pfs_state" = ok ] || [ "$_pfs_state" = safe ] || \
    sd_warn boot "post-fs-data 本次开机未正常执行（$_pfs_state）：配置改写可能未落地"

sd_dump_env

# 60 秒拿不到 boot_completed 就继续，不退出：慢开机机型（老 MTK + 大量自启）
# 会被这条硬门槛整段跳过，守护根本不启动，表现为「模块完全没生效」。
# 守护内部还会再等一轮（sd_wait_boot 默认 60s），超时同样继续。
# 未就绪时不写 boot.count：那是安全模式的成功计数，不能替一次没完成的启动销账。
if sd_wait_boot 60; then
    printf '0\n' 2>/dev/null >"$SD_DATA/boot.count"
else
    sd_warn boot "boot_completed 未在 60s 内就绪，继续启动（守护内会再等一轮）"
fi

_ovn=$(sd_ovr_file_count)

if [ "$_pfs_state" = stuck ] || \
   { [ "$_ovn" -eq 0 ] && \
     [ "${_st_overrides_off:-0}" != 1 ] && [ "$_pfs_state" != safe ]; }; then
    # post-fs-data 没跑完，或者产物是空的（模块更新把 $MODDIR/files 整个换掉、上一次生成中途失败只留下空目录）。
    [ "$_pfs_state" = stuck ] && sd_info boot "post-fs-data 未完成，走重建 + 补挂兜底"
    [ "$_ovn" -eq 0 ] && [ "$_pfs_state" != stuck ] && \
        sd_warn boot "覆盖层产物为 0（mode=$(sd_mount_mode)），走重建 + 补挂兜底"
    sd_umount_overrides
    _t0=$(date +%s 2>/dev/null); case "$_t0" in ''|*[!0-9]*) _t0=0 ;; esac
    sd_build_overrides
    sd_mount_overrides
    _t1=$(date +%s 2>/dev/null); case "$_t1" in ''|*[!0-9]*) _t1=0 ;; esac
    [ $((_t1 - _t0)) -gt 20 ] && sd_warn boot "service 阶段重建耗时 $((_t1 - _t0))s，可能撞上开机超时"
elif [ "$_pfs_state" = safe ]; then
    sd_info boot "安全模式：覆盖层维持上次状态，不重建、不补挂"
else
    # 用三态而不是 alive/no：部分挂载（8 个只挂上 3 个）以前算「已生效」，补挂就永远不会发生。
    qc_overrides_state >/dev/null
    case "$_qc_ov_state" in
        yes) ;;
        partial) sd_warn boot "覆盖层只挂上一部分（${_qc_mnt_hit}/${_qc_mnt_all}，${_qc_mnt_why:-?}），补挂"
                 sd_mount_overrides ;;
        *)       sd_info boot "覆盖层未生效（${_qc_mnt_why:-?}），补充挂载"
                 sd_mount_overrides ;;
    esac
fi

sd_apply_state

if [ -d "$SD_RUN/daemon.lock" ] || [ -f "$SD_RUN/daemon.pid" ]; then
    sd_stale_clean && sd_warn boot "清理上一轮残留的守护锁(旧 pid=${_sd_stale_pid:-?})"
fi

# 覆盖文件不会重启已经起来的进程：跑的是旧代码就让它让位。
sd_daemon_ver_chk

if sd_daemon_pid >/dev/null; then
    sd_info boot "守护已在运行，跳过"
else
    if sd_daemon_launch; then
        sd_info boot "守护已拉起 pid=$(sd_daemon_pid 2>/dev/null)"
    else
        # 开机头几十秒系统极忙，daemon 有时要 20 秒才被调度到。
        sleep 8
        if sd_daemon_pid >/dev/null; then
            sd_info boot "守护延迟拉起 pid=$(sd_daemon_pid 2>/dev/null)"
        else
            sd_warn boot "守护拉起失败，请查看日志"
        fi
    fi
fi
