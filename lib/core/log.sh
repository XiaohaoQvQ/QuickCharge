#!/system/bin/sh
# 日志：唯一写入口。

_qc_log_ready=0
_qc_buf0=""; _qc_buf1=""; _qc_buf2=""; _qc_buf3=""
_qc_buf_n=0
_qc_buf_max=64

# 落盘 + 轮转。
_qc_log_write() {
    printf '%s\n' "$1" 2>/dev/null >>"$SD_LOG"
    _sd_rot=$(( ${_sd_rot:-0} + 1 ))
    if [ $((_sd_rot & 63)) -eq 0 ] && \
       [ "$(wc -c 2>/dev/null <"$SD_LOG" || echo 0)" -gt 524288 ]; then
        mv -f "$SD_LOG" "$SD_OLD" 2>/dev/null
    fi
    return 0
}

# need 0/1/2/3，text 可多行。
_qc_log_put() {
    local need="$1" text="$2"
    if [ "${_qc_log_ready:-0}" != 1 ]; then
        case "$need" in
            0) _qc_buf0="${_qc_buf0}${text}
" ;;
            1) _qc_buf1="${_qc_buf1}${text}
" ;;
            2) _qc_buf2="${_qc_buf2}${text}
" ;;
            *) _qc_buf3="${_qc_buf3}${text}
" ;;
        esac
        _qc_buf_n=$(( ${_qc_buf_n:-0} + 1 ))
        # 早期刷屏保护：超过上限就丢最细的那档，E/W 永远保留
        if [ "$_qc_buf_n" -gt "$_qc_buf_max" ]; then
            _qc_buf3=""
            _qc_buf_n=$_qc_buf_max
        fi
        [ -n "${SD_VERBOSE:-}" ] && printf '%s\n' "$text"
        return 0
    fi
    # 级别 0 = 关闭：E 也不能落盘。原来只判 need，E 的 need 是 0，
    # 0>=0 成立，于是点了「关闭日志」还能看到新行。
    [ "${_sd_lv:-0}" -ge 1 ] || return 0
    [ "${_sd_lv:-0}" -ge "$need" ] || return 0
    _qc_log_write "$text"
    [ -n "${SD_VERBOSE:-}" ] && printf '%s\n' "$text"
    return 0
}

# 级别就绪：把攒下的按级别补写。
qc_log_level() {
    local v="$1"
    case "$v" in 0|1|2|3|4) ;; *) v=1 ;; esac
    _sd_lv=$v
    _qc_log_ready=1
    [ "$v" -ge 1 ] && [ -n "$_qc_buf0" ] && printf '%s' "$_qc_buf0" >>"$SD_LOG" 2>/dev/null
    [ "$v" -ge 1 ] && [ -n "$_qc_buf1" ] && printf '%s' "$_qc_buf1" >>"$SD_LOG" 2>/dev/null
    [ "$v" -ge 2 ] && [ -n "$_qc_buf2" ] && printf '%s' "$_qc_buf2" >>"$SD_LOG" 2>/dev/null
    [ "$v" -ge 3 ] && [ -n "$_qc_buf3" ] && printf '%s' "$_qc_buf3" >>"$SD_LOG" 2>/dev/null
    _qc_buf0=""; _qc_buf1=""; _qc_buf2=""; _qc_buf3=""; _qc_buf_n=0
    return 0
}

# E=0 W=1 S=2(显示为 I) D=3 I=1
_sd_emit() {
    local lv="$1" tag="$2" need plv
    shift 2
    plv=$lv
    case "$lv" in
        E) need=0 ;;
        W) need=1 ;;
        S) need=2; plv=I ;;
        D) need=3 ;;
        *) need=1 ;;
    esac
    # Disabled and filtered events should not spawn date, even in a busy loop.
    if [ "${_qc_log_ready:-0}" = 1 ]; then
        [ "${_sd_lv:-0}" -ge 1 ] && [ "$_sd_lv" -ge "$need" ] || return 0
    fi
    _qc_log_put "$need" "$(date '+%m-%d %H:%M:%S' 2>/dev/null) $plv [$tag] $*"
}

# 充电快照在 2 级是 S（现场），1 级降成 I：用户默认 1 级，把插电/停充锁在 2 级等于每份功率反馈的日志里都没有功率（3.1.13 的 PLG110 就是这样）。
_sd_chg_emit() {
    if [ "${_sd_lv:-0}" -ge 2 ]; then _sd_emit S chg "$1"; else _sd_emit I chg "$1"; fi
}

sd_dbg()  { _sd_emit D "$@"; }
sd_info() { _sd_emit I "$@"; }
sd_warn() { _sd_emit W "$@"; }
sd_err()  { _sd_emit E "$@"; }

sd_log_reset() {
    rm -f "$SD_LOG" "$SD_OLD" 2>/dev/null
    # 记下「这份日志从本次开机第几秒开始」。
    printf 'up=%s boot=%s\n' "$(qc_up)" "$(qc_boot_id)" >"$SD_LOG_UP" 2>/dev/null
    # reset 的语义是「从这一刻重新记录」，攒着的早期行也一并丢掉
    _qc_buf0=""; _qc_buf1=""; _qc_buf2=""; _qc_buf3=""; _qc_buf_n=0
    return 0
}

# 会话分隔。
sd_session() {
    [ "${_qc_log_ready:-0}" != 1 ] || [ "${_sd_lv:-0}" -gt 0 ] || return 0
    local tag="$1" block
    shift
    block="
======== $(date '+%m-%d %H:%M:%S' 2>/dev/null) | $tag | pid=$$ ========"
    [ "$#" -gt 0 ] && block="$block
  $*"
    _qc_log_put 1 "$block"
    return 0
}

# 当前这份日志是否属于本次开机。
sd_log_is_current() {
    [ -f "$SD_LOG" ] || return 0
    if [ -f "$SD_LOG_UP" ]; then
        qc_phase_fresh "$SD_LOG_UP"
        return $?
    fi
    local b
    b=$(sd_boot_ts)
    [ "${b:-0}" -gt 0 ] || return 0
    [ "$(sd_file_mtime "$SD_LOG")" -ge "$b" ]
}

# 切换开关：只有「详细」和「关闭」两档，其余写法一律落到详细
sd_set_log() {
    local v="$1"
    case "$v" in
        0|off|close|关闭) v=0 ;;
        on|1|2|3|4|开|开启|详细) v=2 ;;
        *) printf '用法: level on|off\n'; return 1 ;;
    esac
    if [ "$v" = 0 ]; then
        sd_state_set log_level 0 || return 1
        return 0
    fi
    sd_state_set log_level "$v" || return 1
    sd_session log "日志开启 level=$v"
    sd_dump_env
    # C 守护下一拍就会打首帧，shell 再打一条只会在同一秒里重复
    if ! sd_daemon_is_c; then
        sd_chg_snapshot 1
    fi
    return 0
}
