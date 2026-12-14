#!/system/bin/sh
# 刷新率

sd_hz_supported() {
    local out=""
    if command -v cmd >/dev/null 2>&1; then
        out=$(cmd display get-supported-modes 0 2>/dev/null \
              | sed -n 's/.*Refresh Rate: \([0-9][0-9.]*\) Hz.*/\1/p')
    fi
    [ -n "$out" ] || out=$(dumpsys display 2>/dev/null \
        | grep -oE 'fps=[0-9]+(\.[0-9]+)?' | cut -d= -f2)
    printf '%s\n' "$out" | awk 'NF { printf "%d\n", $1 + 0.5 }' | sort -n | uniq
}

_sd_hz_list() {
    local f="$SD_RUN/hz.list" v
    if [ -s "$f" ]; then IFS= read -r v <"$f" || :; printf '%s' "$v"; return 0; fi
    local now stamp=0
    _sd_uptime; now=$_sd_rv
    if [ -f "$f.retry" ]; then
        read -r stamp <"$f.retry" || :
        case "$stamp" in ''|*[!0-9]*) stamp=0 ;; esac
        if [ "$now" -gt 0 ] && [ "$now" -ge "$stamp" ] && [ $((now-stamp)) -lt 30 ]; then return 0; fi
    fi
    v=$(sd_hz_supported 2>/dev/null | tr '\n' ' ')
    v=${v% }
    if [ -n "$v" ]; then printf '%s' "$v" >"$f" 2>/dev/null
    else printf '%s\n' "$now" >"$f.retry" 2>/dev/null; fi
    printf '%s' "$v"
}

sd_hz_now() {
    local v=""
    if command -v cmd >/dev/null 2>&1; then
        v=$(cmd display get-active-mode 0 2>/dev/null \
            | sed -n 's/.*Refresh Rate: \([0-9][0-9.]*\) Hz.*/\1/p')
    fi
    # 支持模式列表中的第一个 fps 不是正在显示的模式。
    if [ -z "$v" ]; then
        v=$(dumpsys display 2>/dev/null | awk '
          /mDisplayInfo=DisplayInfo/ && /displayId[= ]+0[, ]/ {
            sub(/supportedModes.*/, "")
            if (match($0, /refreshRate[= ]+[0-9.]+/)) {
              v=substr($0,RSTART,RLENGTH);sub(/^[^0-9]+/,"",v);print v;exit
            }
          }')
    fi
    case "$v" in ''|*[!0-9.]*) return 1 ;; esac
    awk -v v="$v" 'BEGIN { printf "%d", v + 0.5 }'
}

sd_hz_want() {
    local v
    v=${_st_hz:-off}
    case "$v" in ''|off|*[!0-9]*) return 1 ;; esac
    printf '%s' "$v"
}

sd_hz_hard() { [ "${_st_hz_hard:-0}" = "1" ]; }

_hz_peak=""
_hz_min=""

sd_hz_readpair() {
    local v out
    _hz_peak=""
    _hz_min=""
    command -v settings >/dev/null 2>&1 || return 1
    out=$(settings list system 2>/dev/null) || out=""
    if [ -n "$out" ]; then
        # 只在内存提取两个键，不把整个系统设置列表写到磁盘。
        local nl='
'
        out="$nl$out$nl"
        case "$out" in *"${nl}peak_refresh_rate="*) v=${out#*"${nl}peak_refresh_rate="}; _hz_peak=${v%%"$nl"*} ;; esac
        case "$out" in *"${nl}min_refresh_rate="*) v=${out#*"${nl}min_refresh_rate="}; _hz_min=${v%%"$nl"*} ;; esac
    else
        _hz_peak=$(settings get system peak_refresh_rate 2>/dev/null) || return 1
        _hz_min=$(settings get system min_refresh_rate 2>/dev/null) || return 1
    fi
    _hz_peak=${_hz_peak%"$SD_CR"}; _hz_min=${_hz_min%"$SD_CR"}
    return 0
}

_sd_hz_matches() {
    local val whole frac
    for val in "$_hz_peak" "$_hz_min"; do
        case "$val" in ''|*[!0-9.]*|*.*.*|.*) return 1 ;; esac
        whole=${val%%.*}
        case "$val" in *.*) frac=${val#*.}; case "$frac" in [5-9]*) whole=$((whole+1)) ;; esac ;; esac
        [ "$whole" = "$1" ] || return 1
    done
}

sd_hz_write() {
    settings put system peak_refresh_rate "$1" 2>/dev/null || return 1
    settings put system min_refresh_rate "$1" 2>/dev/null
}

sd_hz_lowpower() {
    local v
    v=$(settings get global low_power 2>/dev/null) || { echo 1; return; }
    case "${v%"$SD_CR"}" in 0|null) echo 0 ;; *) echo 1 ;; esac
}

sd_hz_mcfr_on() {
    if [ -z "$(sd_state_get hz_prev_mcfr "")" ]; then
        local pv
        pv=$(settings get secure "$SD_MCFR_KEY" 2>/dev/null | tr -d '\r')
        case "$pv" in ''|null) pv=none ;; esac
        sd_state_set hz_prev_mcfr "$pv"
    fi
    settings put secure "$SD_MCFR_KEY" 1 2>/dev/null
    command -v cmd >/dev/null 2>&1 && \
        cmd display set-match-content-frame-rate-policy 1 >/dev/null 2>&1
    return 0
}

sd_hz_mcfr_off() {
    local prev
    prev=$(sd_state_get hz_prev_mcfr "")
    case "$prev" in
        none|'')
                  settings delete secure "$SD_MCFR_KEY" 2>/dev/null
                  command -v cmd >/dev/null 2>&1 && \
                      cmd display set-match-content-frame-rate-policy 2 >/dev/null 2>&1 ;;
        1|2|3)    settings put secure "$SD_MCFR_KEY" "$prev" 2>/dev/null
                  command -v cmd >/dev/null 2>&1 && \
                      cmd display set-match-content-frame-rate-policy "$prev" >/dev/null 2>&1 ;;
        *)        settings put secure "$SD_MCFR_KEY" 2 2>/dev/null
                  command -v cmd >/dev/null 2>&1 && \
                      cmd display set-match-content-frame-rate-policy 2 >/dev/null 2>&1 ;;
    esac
    sd_state_set hz_prev_mcfr ""
    return 0
}

sd_hz_mcfr_relax() {
    [ -n "$(sd_state_get hz_prev_mcfr "")" ] && sd_hz_mcfr_off
    return 0
}

sd_hz_restore() {
    local p m
    p=$(sd_state_get hz_prev_peak "")
    m=$(sd_state_get hz_prev_min "")
    case "$p" in
        ''|null|*[!0-9.]*) settings delete system peak_refresh_rate 2>/dev/null ;;
        *) settings put system peak_refresh_rate "$p" 2>/dev/null ;;
    esac
    case "$m" in
        ''|null|*[!0-9.]*) settings delete system min_refresh_rate 2>/dev/null ;;
        *) settings put system min_refresh_rate "$m" 2>/dev/null ;;
    esac
    sd_hz_mcfr_relax
    sd_state_set hz off
    sd_state_set hz_hard 0
    sd_state_set hz_prev_peak ""
    sd_state_set hz_prev_min ""
    return 0
}

sd_hz_set() {
    local v="$1" force="${2:-}" sup now cur prev_p prev_m prev_hard
    if [ "$v" = "off" ]; then
        sd_hz_restore
        now=$(sd_hz_now 2>/dev/null)
        sd_info cmd "刷新率 → 系统默认${now:+（当前 ${now}Hz）}"
        echo "刷新率 -> 系统默认${now:+（当前显示 ${now}Hz）}"
        return 0
    fi
    case "$v" in ''|*[!0-9]*) echo "刷新率需为 60~185 的整数或 off"; return 1 ;; esac
    [ "$v" -ge 60 ] && [ "$v" -le 185 ] || { echo "刷新率需为 60~185 的整数或 off"; return 1; }
    command -v settings >/dev/null 2>&1 || { echo "没有 settings 命令，当前环境无法改刷新率"; return 1; }

    sup=$(sd_hz_supported)
    if [ -n "$sup" ] && ! printf '%s\n' "$sup" | grep -qx "$v"; then
        echo "本机未报告 ${v}Hz 模式（支持: $(printf '%s' "$sup" | tr '\n' ' ')Hz）"
        return 1
    fi

    if [ "${_st_hz:-off}" = "off" ]; then
        sd_state_set hz_prev_peak "$(settings get system peak_refresh_rate 2>/dev/null | tr -d '\r')"
        sd_state_set hz_prev_min  "$(settings get system min_refresh_rate 2>/dev/null | tr -d '\r')"
        sd_state_set hz_prev_mcfr ""
    fi

    prev_hard=${_st_hz_hard:-0}
    case "$force" in soft) sd_state_set hz_hard 0 ;; hard) sd_state_set hz_hard 1 ;; esac

    sd_hz_write "$v"
    if sd_hz_hard; then
        sd_hz_mcfr_on
    else
        sd_hz_mcfr_relax
    fi

    if ! sd_hz_readpair || ! _sd_hz_matches "$v"; then
        prev_p=$(sd_state_get hz_prev_peak "")
        prev_m=$(sd_state_get hz_prev_min "")
        case "$prev_p" in
            ''|null|*[!0-9.]*) settings delete system peak_refresh_rate 2>/dev/null ;;
            *) settings put system peak_refresh_rate "$prev_p" 2>/dev/null ;;
        esac
        case "$prev_m" in
            ''|null|*[!0-9.]*) settings delete system min_refresh_rate 2>/dev/null ;;
            *) settings put system min_refresh_rate "$prev_m" 2>/dev/null ;;
        esac
        sd_hz_mcfr_relax
        sd_state_set hz_hard "$prev_hard"
        echo "写入失败：系统拒绝修改刷新率（厂商可能锁定了显示策略）"
        return 1
    fi

    sd_state_set hz "$v" || { echo "未能保存刷新率设置"; return 1; }
    now=$(sd_hz_now 2>/dev/null)
    sd_info cmd "刷新率 → ${v}Hz$(sd_hz_hard && echo '（强制）')"
    echo "刷新率 -> ${v}Hz${now:+（当前显示 ${now}Hz）}$(sd_hz_hard && echo ' 强制模式')"
}

_hz_bad=0
_hz_reason=""
_hz_retry=0
_hz_target=""

sd_hz_guard() {
    local v now policy
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    if ! sd_hz_hard; then _hz_target=""; _hz_bad=0; _hz_retry=0; return 0; fi
    v=${_st_hz:-off}
    case "$v" in ''|off|*[!0-9]*) _hz_target=""; return 0 ;; esac
    [ "$v" -ge 60 ] && [ "$v" -le 185 ] || return 0
    if [ "$_hz_target" != "$v" ]; then _hz_target=$v; _hz_bad=0; _hz_retry=0; fi
    _sd_uptime; now=$_sd_rv
    if [ "$now" -lt "$_hz_retry" ]; then _hz_reason=cooldown; return 2; fi
    if ! sd_hz_readpair; then _hz_reason=read_error; return 2; fi
    if _sd_hz_matches "$v"; then
        # 每轮主循环才核对内容匹配，短周期只检查上下限。
        if [ "${1:-}" = fast ]; then return 0; fi
        policy=$(settings get secure "$SD_MCFR_KEY" 2>/dev/null) || policy=""
        case "${policy%"$SD_CR"}" in 1|'') _hz_bad=0; _hz_reason=""; return 0 ;; esac
    fi
    if [ "$(sd_hz_lowpower)" = 1 ]; then _hz_reason=low_power; return 3; fi
    _hz_before="${_hz_peak:-null}/${_hz_min:-null}"
    if ! _sd_hz_matches "$v"; then sd_hz_write "$v"; fi
    sd_hz_mcfr_on
    if sd_hz_readpair && _sd_hz_matches "$v"; then
        policy=$(settings get secure "$SD_MCFR_KEY" 2>/dev/null) || policy=""
        if [ "${policy%"$SD_CR"}" = 1 ]; then _hz_bad=0; _hz_reason=""; return 1; fi
    fi
    _hz_bad=$((_hz_bad+1)); _hz_reason=blocked
    if [ "$_hz_bad" -ge 3 ]; then _hz_retry=$((now+60)); _hz_bad=0; fi
    return 2
}

sd_hz_state_text() {
    local v
    v=$(sd_hz_want) || { echo off; return 0; }
    sd_hz_readpair || { echo unknown; return 0; }
    [ "$(sd_hz_lowpower)" = 1 ] && { echo low_power; return 0; }
    _sd_hz_matches "$v" || { echo drift; return 0; }
    echo ok
}

sd_hz_boot() {
    local v
    v=$(sd_hz_want) || return 0
    [ "$(sd_hz_lowpower)" = 0 ] || return 0
    sd_hz_readpair || return 1
    if ! _sd_hz_matches "$v"; then
        sd_hz_write "$v"
        if ! sd_hz_readpair || ! _sd_hz_matches "$v"; then
            sd_warn boot "刷新率校验失败：目标 $v，最高/最低 ${_hz_peak:-?}/${_hz_min:-?}"
            return 1
        fi
        sd_info boot "刷新率上下限已恢复 ${v}Hz"
    fi
    if sd_hz_hard; then sd_hz_mcfr_on; fi
    return 0
}
