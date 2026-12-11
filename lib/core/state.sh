#!/system/bin/sh
# 状态：state.conf 的唯一读写入口。

# 已知键。
_qc_key_known() {
    case "$1" in
        schema|temp_mode|off_manual|shell_temp|shell_temp_manual|core_temp|noncore_temp|\
curve_offset|defrev|log_level|tick|hz|hz_prev_peak|hz_prev_min|hz_hard|hz_prev_mcfr|\
power_scale|cells_mode|batt_spoof|batt_stop|chg_unlock|cool_unlock|overrides_off|overrides_manual|\
vote_mode|ufcs_auto|ufcs_mv|ufcs_t|ovp_guard|ovp_mv|boost|boost_ma)
            return 0 ;;
    esac
    return 1
}

sd_state_load() {
    _sd_st_loaded=1
    _st_temp_mode=""; _st_off_manual=""; _st_shell_temp=""; _st_core_temp=""; _st_noncore_temp=""
    _st_curve_offset=""
    _st_log_level=""; _st_tick=""; _st_defrev=""
    _st_hz=""; _st_hz_prev_peak=""; _st_hz_prev_min=""; _st_hz_hard=""; _st_hz_prev_mcfr=""; _st_power_scale=""
    _st_cells_mode=""; _st_batt_spoof=""; _st_batt_stop=""
    _st_schema=""
    _st_shell_temp_manual=""; _st_chg_unlock=""; _st_cool_unlock=""
    _st_overrides_off=""; _st_overrides_manual=""
    _st_ufcs_auto=""; _st_ufcs_mv=""; _st_ufcs_t=""
    _st_ovp_guard=""; _st_ovp_mv=""
    _st_boost=""; _st_boost_ma=""
    if [ ! -f "$SD_STATE" ]; then
        _st_log_level=2
        qc_log_level 2
        return 0
    fi
    local k v _unknown="" _uk
    while IFS='=' read -r k v; do
        case "$k" in
            ''|*[!a-z_]*) continue ;;
            schema)   _st_schema=$v ;;
            log_level) _st_log_level=$v ;;
            *)
                if _qc_key_known "$k"; then
                    eval "_st_$k=\$v"
                else
                    # 保留值，但记下来：多半是拼错或旧版本残留
                    eval "_st_$k=\$v"
                    _unknown="$_unknown $k"
                fi ;;
        esac
    done 2>/dev/null <"$SD_STATE"
    # 每 tick 都会走这里：同一条未知键不能每次都刷一条，否则 15 秒一条把现场挤掉。
    if [ -n "$_unknown" ]; then
        _uk="$SD_RUN/.unknown.keys"
        if [ "$(cat "$_uk" 2>/dev/null)" != "$_unknown" ]; then
            printf '%s\n' "$_unknown" >"$_uk" 2>/dev/null
            sd_warn state "state.conf 有未知键:$_unknown（保留但不会被读取）"
        fi
    elif [ -f "$SD_RUN/.unknown.keys" ]; then
        rm -f "$SD_RUN/.unknown.keys" 2>/dev/null
    fi
    # 只有 0（关）和 2（开）两档；旧版本的 1/3/4 都算「开着」，统一归到 2。
    case "$_st_log_level" in
        0) _st_log_level=0 ;;
        *) _st_log_level=2 ;;
    esac
    qc_log_level "$_st_log_level"
    return 0
}

sd_state_get() {
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    case "$1" in
        schema)         printf '%s' "${_st_schema:-${2:-2}}" ;;
        temp_mode)      printf '%s' "${_st_temp_mode:-${2:-off}}" ;;
        off_manual)     printf '%s' "${_st_off_manual:-${2:-0}}" ;;
        shell_temp)     printf '%s' "${_st_shell_temp:-${2:-30}}" ;;
        core_temp)      printf '%s' "${_st_core_temp:-${2:-off}}" ;;
        noncore_temp)   printf '%s' "${_st_noncore_temp:-${2:-off}}" ;;
        curve_offset)   printf '%s' "${_st_curve_offset:-${2:-120}}" ;;
        defrev)         printf '%s' "${_st_defrev:-${2:-2}}" ;;
        log_level)      printf '%s' "${_st_log_level:-${2:-2}}" ;;
        tick)           printf '%s' "${_st_tick:-${2:-15}}" ;;
        hz)             printf '%s' "${_st_hz:-${2:-off}}" ;;
        hz_prev_peak)   printf '%s' "${_st_hz_prev_peak:-${2:-}}" ;;
        hz_prev_min)    printf '%s' "${_st_hz_prev_min:-${2:-}}" ;;
        hz_hard)        printf '%s' "${_st_hz_hard:-${2:-0}}" ;;
        hz_prev_mcfr)   printf '%s' "${_st_hz_prev_mcfr:-${2:-}}" ;;
        power_scale)    printf '%s' "${_st_power_scale:-${2:-100}}" ;;
        cells_mode)     printf '%s' "${_st_cells_mode:-${2:-auto}}" ;;
        batt_spoof)     printf '%s' "${_st_batt_spoof:-${2:-off}}" ;;
        batt_stop)      printf '%s' "${_st_batt_stop:-${2:-40}}" ;;
        chg_unlock)     printf '%s' "${_st_chg_unlock:-${2:-0}}" ;;
        cool_unlock)    printf '%s' "${_st_cool_unlock:-${2:-1}}" ;;
        shell_temp_manual) printf '%s' "${_st_shell_temp_manual:-${2:-0}}" ;;
        overrides_off)  printf '%s' "${_st_overrides_off:-${2:-0}}" ;;
        overrides_manual) printf '%s' "${_st_overrides_manual:-${2:-0}}" ;;
        ufcs_auto)      printf '%s' "${_st_ufcs_auto:-${2:-1}}" ;;
        ufcs_mv)        printf '%s' "${_st_ufcs_mv:-${2:-4400}}" ;;
        ufcs_t)         printf '%s' "${_st_ufcs_t:-${2:-46}}" ;;
        ovp_guard)      printf '%s' "${_st_ovp_guard:-${2:-1}}" ;;
        ovp_mv)         printf '%s' "${_st_ovp_mv:-${2:-4575}}" ;;
        boost)          printf '%s' "${_st_boost:-${2:-1}}" ;;
        boost_ma)       printf '%s' "${_st_boost_ma:-${2:-0}}" ;;
        *)              printf '%s' "${2:-}" ;;
    esac
}

sd_state_set() {
    local k="$1" v="$2"
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    case "$k" in
        ''|*[!a-z_]*) return 1 ;;
        log_level) _st_log_level=$v
                   case "$v" in 0|1|2|3|4) _sd_lv=$v ;; esac ;;
        *) eval "_st_$k=\$v" ;;
    esac
    _qc_key_known "$k" || sd_warn state "写入未知键 $k=$v（该键不会被读取，检查拼写）"
    [ -f "$SD_STATE" ] || : >"$SD_STATE"

    # 锁里记 pid：超时只清「持有者已经不在」的锁。原来无条件 rmdir，
    # 撞上别人正写的时候会把锁删掉，于是一起进临界区、后写的把先写的盖掉。
    local _lk="$SD_DATA/.state.lock" _i=0 _tmp _h="" _got=0
    while [ "$_i" -lt 200 ]; do
        if mkdir "$_lk" 2>/dev/null; then _got=1; break; fi
        _h=""
        read -r _h 2>/dev/null <"$_lk/pid"
        case "$_h" in ''|*[!0-9]*) _h=0 ;; esac
        if [ "$_h" -gt 1 ] && kill -0 "$_h" 2>/dev/null; then
            # 持有者还活着：等它写完。直接放弃会「返回成功但一个字都没落地」，
            # 界面显示已更新、state.conf 还是旧值，比写坏更难查。
            _i=$((_i + 1))
            sleep 0.01 2>/dev/null
            continue
        fi
        rm -rf "$_lk" 2>/dev/null
        _i=$((_i + 1))
    done
    if [ "$_got" != 1 ]; then
        sd_warn state "状态锁获取失败，本次写入丢弃: $k=$v"
        return 1
    fi
    printf '%s\n' "$$" >"$_lk/pid" 2>/dev/null

    _bad=0
    if grep -q "^$k=" "$SD_STATE" 2>/dev/null; then
        _tmp="$SD_STATE.t.$$"
        _ok=0
        if awk -v k="$k" -v v="$v" 'BEGIN{FS="="} $1==k{print k"="v;next}{print}' \
                "$SD_STATE" >"$_tmp" 2>/dev/null && [ -s "$_tmp" ]; then
            mv -f "$_tmp" "$SD_STATE" && _ok=1
        fi
        rm -f "$_tmp" 2>/dev/null
        [ "$_ok" = 1 ] || _bad=1
    else
        printf '%s=%s\n' "$k" "$v" >>"$SD_STATE" 2>/dev/null || _bad=1
    fi
    # 只删自己建的锁
    _h=""; read -r _h 2>/dev/null <"$_lk/pid"
    [ "$_h" = "$$" ] && rm -rf "$_lk" 2>/dev/null
    # 失败要返回非 0：以前这里静默成功，界面上显示「已更新」，state.conf 还是旧值
    if [ "$_bad" = 1 ]; then
        sd_warn state "状态写入失败: $k=$v"
        return 1
    fi
    return 0
}

sd_state_int() {
    local v
    v=$(sd_state_get "$1" "$2")
    case "$v" in ''|*[!0-9]*) v="$2" ;; esac
    [ -n "$3" ] && [ "$v" -lt "$3" ] && v="$2"
    [ -n "$4" ] && [ "$v" -gt "$4" ] && v="$2"
    printf '%s' "$v"
}

sd_state_dump() {
    [ -f "$SD_STATE" ] || { printf 'empty'; return 0; }
    # log_level 打生效值：文件里可能是升级前的 1/3/4，实际已归到 2
    awk 'BEGIN{FS="=";s=""} $1!=""&&$1!~/^#/{
            if ($1=="log_level" && $2!="0") $0="log_level=2"
            s=s (s==""?"":" ") $0 } END{print (s==""?"empty":s)}' \
        "$SD_STATE" 2>/dev/null
}
