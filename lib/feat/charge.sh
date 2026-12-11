#!/system/bin/sh
# 电池温区伪装
# 电池温区伪装的上限：目标 = min(shell_temp, MAX)。shell_temp 被夹在 20~33，
# 所以默认 34 不会额外起作用；把它调低（如 28）就会压得更狠。调高没有意义
# ——不能让电池看起来比壳温还热。不是死参数。
SD_BATT_SPOOF_MAX="${SD_BATT_SPOOF_MAX:-34}"
case "$SD_BATT_SPOOF_MAX" in ''|*[!0-9]*) SD_BATT_SPOOF_MAX=34 ;; esac
[ "$SD_BATT_SPOOF_MAX" -gt 42 ] && SD_BATT_SPOOF_MAX=42
[ "$SD_BATT_SPOOF_MAX" -lt 20 ] && SD_BATT_SPOOF_MAX=34

sd_charge_batt_spoof() {
    local real tgt base
    sd_batt_temp_v || { [ "${_sd_batt_sp_on:-0}" = 1 ] && sd_spoof_batt_off; return 1; }
    real=$_sd_rv
    case "$real" in ''|*[!0-9]*) return 1 ;; esac

    base=$(sd_state_get shell_temp 30)
    case "$base" in ''|*[!0-9]*) base=30 ;; esac
    tgt=$SD_BATT_SPOOF_MAX
    [ "$base" -lt "$tgt" ] && tgt=$base
    _sd_batt_sp_real=$real

    # 真实温度到线就撤销（同 sd_batt_sp_guard）：伪装压低温度会让系统不降流，
    # 最后由硬件保护拉闸，功率掉到 30-40W 且不恢复。实测 RMX5200 41℃ 时 38W，
    # 撤掉伪装后 50-65W。`batt stop 0` 可关闭，默认 40。
    _bs=$(sd_state_int batt_stop 40 0 50)
    if [ "$_bs" -gt 0 ] && [ "$real" -ge "$_bs" ]; then
        if [ "${_sd_batt_sp_on:-0}" = 1 ]; then
            sd_spoof_batt_off
            sd_warn charge "电池真实 ${real}℃ ≥ ${_bs}℃，撤销电池温区伪装（交还原厂，避免硬件拉闸）"
        fi
        return 0
    fi

    # 本来就比目标凉：不需要压，也别把值往上写（那会变成「加热」）。
    if [ "$real" -le "$tgt" ]; then
        [ "${_sd_batt_sp_on:-0}" = 1 ] && sd_spoof_batt_off
        return 0
    fi
    [ "$tgt" = "$_sd_batt_sp_last" ] && [ "${_sd_batt_sp_on:-0}" = 1 ] && return 0
    if sd_spoof_apply batt "$tgt" >/dev/null 2>&1; then
        if [ "$_sd_batt_sp_on" != 1 ] || [ "$tgt" != "$_sd_batt_sp_last" ]; then
            sd_info charge "电池温区伪装 ${real}℃ → ${tgt}℃（cool_down 的触发源）"
        fi
        _sd_batt_sp_last=$tgt
        _sd_batt_sp_on=1
    fi
    return 0
}

sd_charge_tick() {
    sd_batt_status_v
    case "$_sd_rv" in
        Charging|Full) ;;
        *)
            sd_shell_emul 0
            [ "${_sd_batt_sp_on:-0}" = 1 ] && sd_spoof_batt_off
            _sd_last_cur=""
            _sd_last_out=0
            _sd_last_lim=""
            _sd_last_zone=""
            return 0 ;;
    esac

    # 不设电量阈值：插着电就一直伪装，充到 100% 也不再交还。
    sd_shell_target >/dev/null
    sd_shell_emul "$_sd_last_out"
    sd_charge_batt_spoof
}

# cool_down 只读
SD_COOL_NODE=""
_sd_cool_none=0
_sd_cool_log=""        # 上一次记下的档位；""=还没记过，none=本机没节点
_sd_pwr_log=""         # 上一次的归因，归因变了也要记一条
_sd_pwr_cause=""

# 功率归因
# 取秒级时间戳：date 失败时给 0，别让空串把整条 $(( )) 变成语法错。
_sd_now() {
    local t
    t=$(date +%s 2>/dev/null)
    case "$t" in ''|*[!0-9]*) t=0 ;; esac
    printf '%s' "$t"
}

# 跨开机比较专用的时间基准。
# 墙钟重启后只会变大，「now < at 说明重启过」永远不成立，cool.orig / ovp.hold
# 这些落在 /data 上的记录就永远判不出来，只能拿上次开机的基准去误判这一次。
# uptime 归零后 now < at 一定成立。
_sd_up() {
    local t
    t=$(qc_up 2>/dev/null)
    case "$t" in ''|*[!0-9]*) t=0 ;; esac
    printf '%s' "$t"
}

sd_pwr_cause() {
    local cool="${1:-}" mode _bt
    _sd_pwr_cause=""
    mode=$(sd_state_get temp_mode off)
    case "$mode" in off|'') _sd_pwr_cause=spoof_off; return 0 ;; esac
    case "$cool" in
        ''|*[!0-9]*) _sd_pwr_cause=unknown; return 0 ;;
    esac
    if [ "$cool" = 0 ]; then
        _sd_pwr_cause=ok
        return 0
    fi
    if [ "$cool" = 1 ]; then
        _sd_pwr_cause=low_power
        return 0
    fi
    sd_shell_state_get >/dev/null 2>&1
    if [ "${_sd_sh_st_ok:-0}" != 1 ]; then
        _sd_pwr_cause=spoof_failed
        return 0
    fi
    # 壳温压住了、电流却仍然很大：这个节点在本机不是「限流档位」。
    # 一加 13T（OPD2413）实测 cool=10 对应 43W、cool=0 对应 18W，负相关；
    # 此时归因 thermal 是错的，写 0 也可能反而降速，标 odd 让上层不介入。
    if sd_chg_current_v; then
        local ma=${_sd_rv#-}
        case "$ma" in ''|*[!0-9]*) ma=0 ;; esac
        if [ "$ma" -gt 2500000 ]; then
            _sd_pwr_cause=odd
            return 0
        fi
    fi
    _sd_pwr_cause=thermal
    return 0
}

# 归因一行：[chg] cool=6 cause=spoof_failed shell=30/38
sd_pwr_brief() {
    local cool="${1:-?}" real=""
    sd_batt_temp_v && real=$_sd_rv
    # 壳温一个数、电池温度一个数，两个都放在同一行：cool_down 到底跟谁走，看一眼就知道。
    printf 'cool=%s cause=%s shell=%s/%s batt=%s/%s' \
        "$cool" "${_sd_pwr_cause:-?}" \
        "$(sd_state_get shell_temp 30)" "${_sd_sh_st_max:-${_sd_sh_max:-?}}" \
        "${real:-?}" "${_sd_batt_sp_last:-off}"
}

# 亮屏降流（cool_down）
# 这个档位是「结果」不是开关：驱动只在屏幕状态这类事件时重算，被压在 2 档时不会自己
# 回到 0，亮屏充电就停在 6~9W。3.0.x 直接写 0，多数机器立刻满速；3.1.13 实测到反例
# （PKB110 18W→9.7W、PJD110 33.6W→2.2W，且只能拔插线恢复）就改成了只读，代价是
# 这类机器一直卡在 7W。
# 这一版重新写，但补齐三件事：只在确实被降流时写、写完复查功率、反噬就回退并本次
# 开机拉黑。原值落盘，关闭开关与卸载都会还原。
SD_COOL_ORIG="$SD_RUN/cool.orig"
SD_COOL_BAD="$SD_RUN/cool.bad"
# cool.bad 内容：`uptime|连续失败次数`。只在同一次开机内有效（重启后 uptime 归零即作废），
# 且连续失败 3 次才真正拉黑：实测系统会反复把 cool_down 写回 3/6，一次复查没起来
# 就整机放弃等于把本来能用的解锁废掉。
SD_COOL_WAIT="$SD_RUN/cool.wait"
# cool.wait 内容：`写入uptime|冷却秒数`。系统重新压制后冷却 60 秒再试，
# 避免每 15 秒和驱动的重算节拍硬碰硬。
_sd_cool_bad=""
_sd_cool_prev_p=0

# 电池侧功率（W，取绝对值）。读不到返回 1。
# 双电芯机型的 battery/voltage_now 报单芯、current_now 报串联电流（整包），
# 直接相乘只有实际一半：电压 < 6V 时按电芯数补乘（≥6V 说明已经是整包口径，
# 再乘就重复了）。sd_power_json 走的是 sd_volt_pack，本来就没这个问题。
sd_cool_pwr_v() {
    local v="" i="" n=1
    sd_ps_attr_v voltage_now && v=$_sd_rv
    sd_chg_current_v && i=$_sd_rv
    case "$v" in ''|*[!0-9]*) return 1 ;; esac
    case "$i" in ''|*[!0-9-]*) return 1 ;; esac
    sd_uv_norm "$v" || return 1
    v=$_sd_rv
    [ "$i" -lt 0 ] && i=$((-i))
    if [ "$v" -lt 6000000 ]; then
        sd_cells_resolve "" "" >/dev/null 2>&1 && [ "$_sd_rv" -ge 2 ] && n=$_sd_rv
    fi
    # 先除到 mA/mV 再乘：µA×µV 在 6A×9V 时已到 5e13，32 位 shell 会溢出
    _sd_rv=$(( (i / 1000) * (v / 1000) / 1000000 * n ))
}

# 把我们写的 0 还原成原值；没有备份就什么都不做。
sd_cool_restore() {
    local p o at cur=""
    [ -f "$SD_COOL_ORIG" ] || return 0
    IFS='|' read -r p o at <"$SD_COOL_ORIG" 2>/dev/null
    if [ -n "$p" ] && [ -e "$p" ]; then
        # 只还原我们自己写进去的 0：驱动/系统已经把档位改成别的值，就别再压回去
        # （卸载脚本一直有这个判断，守护这边漏了，跨开机残留时会写回过期档位）
        sd_read1 "$p" && cur=$_sd_rv
        if [ "$cur" = 0 ]; then
            case "$o" in
                ''|*[!0-9]*) ;;
                *) printf '%s\n' "$o" >"$p" 2>/dev/null ;;
            esac
        fi
    fi
    rm -f "$SD_COOL_ORIG"
    _sd_cool_log=""
    return 0
}

sd_cool_tick() {
    local cur bt now on pwr p o at cur2 w_at w_cd
    local _sd_cool_bad_n=0 _sd_cool_bad_at=0

    # 电压红线锁存期间不碰 cool_down：此时要的是最少干预，再写一次可能把上限重新抬开
    [ -f "$SD_RUN/ovp.hold" ] && return 0

    if ! sd_cool_node; then
        if [ "$_sd_cool_log" != none ]; then
            sd_warn charge "cool_down：本机没有这个节点，跳过"
            _sd_cool_log=none
        fi
        return 0
    fi

    sd_batt_status_v
    case "$_sd_rv" in Charging|Full) ;; *) return 0 ;; esac

    if ! sd_read1 "$SD_COOL_NODE"; then
        if [ "$_sd_cool_log" != readfail ]; then
            sd_warn charge "cool_down 节点存在但读不到（$SD_COOL_NODE），本机降流状态未知"
            _sd_cool_log=readfail
        fi
        return 0
    fi
    cur=$_sd_rv
    case "$cur" in ''|*[!0-9]*) return 0 ;; esac

    on=$(sd_state_get cool_unlock 1)
    # 拉黑只对本次开机有效：文件里记的是 uptime，重启后 now < at 必须作废。
    _sd_cool_bad=""
    _sd_cool_bad_n=0
    if [ -f "$SD_COOL_BAD" ]; then
        IFS='|' read -r _sd_cool_bad_at _sd_cool_bad_n <"$SD_COOL_BAD" 2>/dev/null
        case "$_sd_cool_bad_at" in ''|*[!0-9]*) _sd_cool_bad_at=0 ;; esac
        case "$_sd_cool_bad_n" in ''|*[!0-9]*) _sd_cool_bad_n=0 ;; esac
        now=$(_sd_up)
        if [ "$now" -lt "$_sd_cool_bad_at" ]; then
            rm -f "$SD_COOL_BAD"
            _sd_cool_bad_n=0
        elif [ "$_sd_cool_bad_n" -ge 3 ]; then
            _sd_cool_bad=1
        fi
    fi

    # 复查上一轮写入：20 秒后功率没起来（或更差）就回退。
    # 关键是分清两种失败：
    #   1) cool_down 又被系统写成非 0（重压）→ 不是我们写坏了，冷却后重试，不计失败；
    #   2) cool_down 仍是我们写的 0、功率却没起来 → 本机这个节点确实没用，计一次失败。
    # 连续 3 次第 2 种才拉黑本次开机。
    if [ -f "$SD_COOL_ORIG" ] && [ "$_sd_cool_bad" != 1 ]; then
        IFS='|' read -r p o at _sd_cool_prev_p <"$SD_COOL_ORIG" 2>/dev/null
        case "$_sd_cool_prev_p" in ''|*[!0-9]*) _sd_cool_prev_p=0 ;; esac
        now=$(_sd_up)
        case "$at" in ''|*[!0-9]*) at=0 ;; esac
        if [ "$now" -lt "$at" ]; then
            # 重启过，uptime 归零：这次写入的结果已经无从判断。
            # 只丢弃备份、不写回——重启后驱动多半已把档位重置，这时读到的 0
            # 更可能是系统自己设的，把上次开机的旧档位压回去等于替系统做决定。
            rm -f "$SD_COOL_ORIG"
            sd_info charge "降流解锁：丢弃上次开机的 cool_down 备份（原值 ${o:-?} 不写回）"
            return 0
        elif [ $((now - at)) -ge 20 ]; then
            pwr=0
            sd_cool_pwr_v && pwr=$_sd_rv
            if [ "$pwr" -lt $((_sd_cool_prev_p + 2)) ]; then
                # 读当前档位：非 0 说明系统已重新压制，我们的 0 被覆盖，不是节点无效。
                cur2=""
                sd_read1 "$p" && cur2=$_sd_rv
                case "$cur2" in ''|*[!0-9]*) cur2="" ;; esac
                if [ -n "$cur2" ] && [ "$cur2" != 0 ]; then
                    rm -f "$SD_COOL_ORIG"
                    printf '%s|60\n' "$now" >"$SD_COOL_WAIT" 2>/dev/null
                    sd_info charge "降流解锁：系统把档位重压回 ${cur2}（${_sd_cool_prev_p}W→${pwr}W），冷却 60 秒再试"
                    return 0
                fi
                # 我们写的 0 还在、功率还是没起来：这个节点在本机对功率没用，计一次失败。
                _sd_cool_bad_n=$((_sd_cool_bad_n + 1))
                sd_cool_restore
                printf '%s|%s\n' "$now" "$_sd_cool_bad_n" >"$SD_COOL_BAD" 2>/dev/null
                if [ "$_sd_cool_bad_n" -ge 3 ]; then
                    _sd_cool_bad=1
                    sd_warn charge "降流解锁：写入后功率没起来（${_sd_cool_prev_p}W→${pwr}W，连续 ${_sd_cool_bad_n} 次），已还原 cool_down=${o:-?}，本次开机不再尝试"
                else
                    printf '%s|120\n' "$now" >"$SD_COOL_WAIT" 2>/dev/null
                    sd_warn charge "降流解锁：写入后功率没起来（${_sd_cool_prev_p}W→${pwr}W，第 ${_sd_cool_bad_n}/3 次），已还原 cool_down=${o:-?}，2 分钟后再试"
                fi
                return 0
            fi
            rm -f "$SD_COOL_ORIG" "$SD_COOL_BAD"
            _sd_cool_bad_n=0
            sd_info charge "降流解锁生效：${_sd_cool_prev_p}W→${pwr}W"
        fi
    fi

    sd_pwr_cause "$cur"
    # 档位没变、归因也没变：不重复记
    if [ "$cur" = "$_sd_cool_log" ] && [ "$_sd_pwr_cause" = "$_sd_pwr_log" ]; then
        :
    else
        _sd_cool_log=$cur
        _sd_pwr_log=$_sd_pwr_cause
        if [ "$cur" = 0 ]; then
            sd_info charge "$(sd_pwr_brief "$cur")（当前没被降流）"
        else
            sd_info charge "$(sd_pwr_brief "$cur")"
        fi
        case "$_sd_pwr_cause" in
            thermal)
                # 壳温压住了还在降流：把另一个可能的触发源摆到明面上。
                _bt="?"
                sd_batt_temp_v && _bt=$_sd_rv
                sd_info charge "壳温已压住，降流来源不在壳温：电池温度 ${_bt}℃（电池温区伪装=${_sd_batt_sp_last:-off}）" ;;
            spoof_failed)
                sd_warn charge "壳温没压住，降流是它触发的：target=$(sd_state_get shell_temp 30)℃ 实测=${_sd_sh_st_max:-?}℃ reason=${_sd_sh_st_why:-?}" ;;
            low_power)
                sd_warn charge "cool_down=1 = ColorOS 的「仅 10W 充电」开关被打开，与温度无关；关掉它才会恢复" ;;
            odd)
                sd_info charge "cool_down=${cur} 但电池电流仍 ≥2.5A，按设计不介入（避免把正常充电误判成降流）" ;;
        esac
    fi

    [ "$cur" = 0 ] && return 0
    [ "$on" = 1 ] || return 0
    [ "$_sd_cool_bad" = 1 ] && return 0
    [ -f "$SD_COOL_ORIG" ] && return 0

    # 电池真到 45℃ 以上就不动它：降流是对的，替它解降流只会更热。
    bt=""
    sd_batt_temp_v && bt=$_sd_rv
    case "$bt" in ''|*[!0-9]*) bt=0 ;; esac
    [ "$bt" -ge 45 ] && return 0

    # 只在确实被降流时写：电流已经 2.5A 以上说明没被压，写它反而触发重选档。
    local iab=0
    sd_chg_current_v && iab=$_sd_rv
    case "$iab" in ''|*[!0-9-]*) iab=0 ;; esac
    [ "$iab" -lt 0 ] && iab=$((-iab))
    [ "$iab" -ge 2500000 ] && return 0

    # 功率已经在 15W 以上同理。
    pwr=0
    sd_cool_pwr_v && pwr=$_sd_rv
    [ "$pwr" -ge 15 ] && return 0

    # 冷却中不写：系统重压后立刻再写只会和它的重算节拍互相打架。
    if [ -f "$SD_COOL_WAIT" ]; then
        IFS='|' read -r w_at w_cd <"$SD_COOL_WAIT" 2>/dev/null
        case "$w_at" in ''|*[!0-9]*) w_at=0 ;; esac
        case "$w_cd" in ''|*[!0-9]*) w_cd=60 ;; esac
        now=$(_sd_up)
        if [ "$now" -lt "$w_at" ]; then
            rm -f "$SD_COOL_WAIT"        # 重启过，作废
        elif [ $((now - w_at)) -lt "$w_cd" ]; then
            return 0
        else
            rm -f "$SD_COOL_WAIT"
        fi
    fi

    p=$SD_COOL_NODE
    if printf '0\n' >"$p" 2>/dev/null; then
        _sd_cool_prev_p=$pwr
        printf '%s|%s|%s|%s\n' "$p" "$cur" "$(_sd_up)" "$pwr" >"$SD_COOL_ORIG" 2>/dev/null
        # 刚写下去的就是 0，下一轮别再当成「档位变化」记一条
        _sd_cool_log=0
        sd_info charge "降流解锁：cool_down ${cur} → 0（电池 ${bt:-?}℃ 电流 $((iab / 1000))mA 功率 ${pwr}W），20 秒后复查"
    elif [ "$_sd_cool_log" != fail ]; then
        _sd_cool_log=fail
        sd_warn charge "降流解锁失败：$p 写不进去"
    fi
    return 0
}

# 充电阶梯解锁
SD_UNLOCK_ORIG="$SD_RUN/unlock.orig"
_sd_unlock_log=""
_sd_unlock_at=0
# 写 0 后的功率观测：起点 uptime / 起点功率（0 表示还没开始观测）
_sd_unlock_p_at=0
_sd_unlock_p_w=0

sd_unlock_list() {
    printf '%s\n' \
        "$SD_PS/battery/charge_control_limit" \
        "$SD_PS/battery/thermal_charging" \
        "$SD_PS/battery/step_charging" \
        "$SD_OPLUS_CHG/thermal_charging" \
        "$SD_OPLUS_CHG/step_charging"
}

sd_unlock_restore() {
    local p v n=0
    [ -f "$SD_UNLOCK_ORIG" ] || return 0
    while IFS='|' read -r p v; do
        [ -n "$p" ] && [ -e "$p" ] || continue
        printf '%s\n' "$v" >"$p" 2>/dev/null && n=$((n + 1))
    done <"$SD_UNLOCK_ORIG"
    rm -f "$SD_UNLOCK_ORIG"
    _sd_unlock_log=""
    [ "$n" -gt 0 ] && sd_dbg charge "阶梯解锁：还原 $n 个节点"
    return 0
}

sd_unlock_tick() {
    local on p cur pwr n=0 now
    on=$(sd_state_get chg_unlock 0)
    if [ "$on" != 1 ]; then
        sd_unlock_restore
        return 0
    fi

    # 只在充电时动这些节点：没插电时写 0 没有意义，还可能影响下次插电的握手行为
    sd_batt_status_v
    case "$_sd_rv" in
        Charging|Full) ;;
        *) return 0 ;;
    esac

    # 不看温度：开着就一直压 0，HAL 写回来也再压。
    for p in $(sd_unlock_list); do
        [ -e "$p" ] && [ -w "$p" ] || continue
        sd_read1 "$p" || continue
        cur=$_sd_rv
        [ "$cur" = 0 ] && continue
        grep -qxF "$p|$cur" "$SD_UNLOCK_ORIG" 2>/dev/null ||
            printf '%s|%s\n' "$p" "$cur" >>"$SD_UNLOCK_ORIG"
        if printf '0\n' >"$p" 2>/dev/null; then
            # 回读：只读节点会静默吞掉写入，不回读就会把「没写进去」算成成功
            if sd_read1 "$p" && [ "$_sd_rv" = 0 ]; then
                n=$((n + 1))
            elif [ "$_sd_unlock_log" != nowrite ]; then
                sd_warn charge "阶梯解锁：${p#$SD_PS/} 写不进 0（节点只读或值被拒）"
                _sd_unlock_log=nowrite
            fi
        elif [ "$_sd_unlock_log" != fail ]; then
            sd_warn charge "阶梯解锁失败：${p#$SD_PS/} 写不进去"
            _sd_unlock_log=fail
        fi
    done

    # HAL 可能过一轮又写回去，这里会再压 0；日志按分钟节流，免得刷屏。
    now=$(_sd_now)
    if [ "$n" -gt 0 ] && [ $((now - _sd_unlock_at)) -ge 60 ]; then
        sd_info charge "阶梯解锁：$n 个节点写 0（原值备份在 run/unlock.orig）"
        _sd_unlock_at=$now
    fi

    # 写入后 20 秒看一次功率：这些节点是不是真的限流点，只能靠功率验证。
    # 只记日志、不回退——写 0 本身没有副作用，开关又是用户自己开的，
    # 本机无效也不该偷偷关掉；但要让用户知道「开了可能没效果」。
    now=$(_sd_up)
    if [ "$n" -gt 0 ] && [ "${_sd_unlock_p_at:-0}" = 0 ]; then
        _sd_unlock_p_at=$now
        _sd_unlock_p_w=0
        sd_cool_pwr_v && _sd_unlock_p_w=$_sd_rv
    elif [ "${_sd_unlock_p_at:-0}" != 0 ] && [ "$now" -ge "${_sd_unlock_p_at:-0}" ] && \
         [ $((now - ${_sd_unlock_p_at:-0})) -ge 20 ]; then
        pwr=0; sd_cool_pwr_v && pwr=$_sd_rv
        if [ "${_sd_unlock_p_w:-0}" -ge 5 ]; then
            if [ "$pwr" -lt $((_sd_unlock_p_w + 1)) ]; then
                sd_warn charge "阶梯解锁：写 0 后功率没变化（${_sd_unlock_p_w}W→${pwr}W），本机限流可能不在这些节点上"
            else
                sd_info charge "阶梯解锁生效：${_sd_unlock_p_w}W→${pwr}W"
            fi
        fi
        _sd_unlock_p_at=0
        _sd_unlock_p_w=0
    fi
    return 0
}

# 电压红线
# 过压比过热更不可逆：原厂 CV 把单芯压在 4.45~4.50V，真看到 4.575V 说明上限被谁抬开了
# （票值、阶梯末档、或我们自己）。这里不写 CHG_DISABLE——那是停充，归原厂管——只做一件事：
# 撤掉本模块的全部干预，让原厂 CV 重新接管，并锁存到拔线为止。
# 硬线 4610mV 单拍触发（已经越过电芯 4.60V 的绝对上限），软线按 ovp_mv 连两拍触发。
SD_OVP_WARN_DEF=4575
SD_OVP_HARD=4610
SD_OVP_RELEASE=4200
SD_OVP_HOLD="$SD_RUN/ovp.hold"
_sd_ovp_n=0

# 单芯电压（mV）。2S 整包按芯数折算，别把 8.4V 直接拿去比 4.575V。
sd_ovp_mv() {
    local v n=1
    sd_ps_attr_v voltage_now || return 1
    sd_uv_norm "$_sd_rv" || return 1
    v=$(( _sd_rv / 1000 ))          # 内部统一 µV，这里换成 mV 比阈值
    case "$v" in ''|*[!0-9]*) return 1 ;; esac
    [ "$v" -ge 3000 ] || return 1
    if [ "$v" -ge 6000 ]; then
        n=1
        sd_cells_resolve "" "" >/dev/null 2>&1 && [ "$_sd_rv" -ge 2 ] && n=$_sd_rv
        v=$((v / n))
    fi
    _sd_rv=$v
    return 0
}

_sd_ovp_fire() {
    local mv="$1" kind="$2" why
    [ "$kind" = hard ] && why="硬线 4610mV 单拍" || why="连两拍超 ${SD_OVP_WARN_DEF}mV"
    printf '%s|%s|%s\n' "$(_sd_up)" "$mv" "$kind" >"$SD_OVP_HOLD" 2>/dev/null
    _sd_ovp_n=0
    sd_uf_release "电压红线 ${mv}mV"
    sd_cool_restore
    # 电池侧也要一起收：以前只撤了协议票和 cool_down，boost 每 2 秒仍把 FCC 写回目标值，
    # 「撤掉全部干预」名不副实。boost_reset 会按 boost.orig 还原节点。
    sd_boost_reset
    sd_scr_release
    sd_warn charge "电压红线：${mv}mV 触发（$why），已撤票、还原 cool_down 与 FCC，锁存到拔线"
    return 0
}

sd_ovp_tick() {
    local on mv warn

    on=$(sd_state_get ovp_guard 1)
    if [ "$on" != 1 ]; then
        [ -f "$SD_OVP_HOLD" ] && rm -f "$SD_OVP_HOLD" 2>/dev/null
        _sd_ovp_n=0
        return 0
    fi
    warn=$(sd_state_int ovp_mv "$SD_OVP_WARN_DEF" 4300 4650)

    # 拔线才解锁：插着线时 status 会在 Not charging / Full 之间跳，拿它当判据会误放。
    if ! sd_usb_present; then
        if [ -f "$SD_OVP_HOLD" ]; then
            rm -f "$SD_OVP_HOLD" 2>/dev/null
            _sd_ovp_n=0
            sd_info charge "电压红线：已拔线，锁存解除"
        fi
        return 0
    fi
    [ -f "$SD_OVP_HOLD" ] && return 0

    sd_ovp_mv || return 0
    mv=$_sd_rv

    # 只有回落得足够低才重新武装，否则会在阈值边上反复触发
    [ "$mv" -le "$SD_OVP_RELEASE" ] && { _sd_ovp_n=0; return 0; }

    if [ "$mv" -ge "$SD_OVP_HARD" ]; then
        _sd_ovp_fire "$mv" hard
        return 0
    fi
    if [ "$mv" -ge "$warn" ]; then
        _sd_ovp_n=$((_sd_ovp_n + 1))
        [ "$_sd_ovp_n" -ge 2 ] && _sd_ovp_fire "$mv" soft
        return 0
    fi
    _sd_ovp_n=0
    return 0
}

# 充电快照

# 以前查一次充电问题要 cat 七八个节点：usb 电压、电流上限、电池电流、 cool_down、voocchg_ing、charge_technology…… 这里压成一行。
_sd_chg_last=""
_sd_chg_last_st=""
_sd_chg_at=0
_sd_chg_scan=0
_sd_chg_key=""
_sd_chg_line_v=""
_sd_chg_sig_v=""

# 有的机型 power_supply 的 voltage_now / current_max 报 mV/mA（4000 表示 4.0V），多数报 µV/µA，两者差 1000 倍。

sd_bcc_parse() {
    local raw oifs
    _sd_cell_ok=0
    _sd_cell_v0=0
    _sd_cell_v1=0
    _sd_cell_ma=""
    _sd_cell_raw=""
    raw=""
    sd_read1 "$SD_OPLUS_CHG/bcc_parms" && raw=$_sd_rv
    _sd_cell_raw=$raw
    [ -n "$raw" ] || return 0
    oifs=$IFS
    IFS=,
    set -f
    set -- $raw
    set +f
    IFS=$oifs
    [ "$#" -eq 19 ] || return 0
    _sd_cell_v0=$7
    _sd_cell_ma=$9
    _sd_cell_v1=${12}
    case "$_sd_cell_v0" in ''|*[!0-9]*) _sd_cell_v0=0 ;; esac
    case "$_sd_cell_v1" in ''|*[!0-9]*) _sd_cell_v1=0 ;; esac
    case "$_sd_cell_ma" in ''|*[!0-9-]*) _sd_cell_ma="" ;; esac
    [ "$_sd_cell_v0" -gt 0 ] && [ -n "$_sd_cell_ma" ] && _sd_cell_ok=1
    return 0
}

sd_cells_count_v() {
    local v0="$1" v1="$2" d sum
    _sd_rv=1
    [ "$v0" -ge 2500 ] && [ "$v0" -le 5000 ] || return 0
    [ "$v1" -ge 2500 ] && [ "$v1" -le 5000 ] || return 0
    d=$((v0 - v1)); [ "$d" -lt 0 ] && d=$((-d))
    [ "$d" -le 500 ] || return 0
    sum=$((v0 + v1))
    [ "$sum" -ge 7000 ] && [ "$sum" -le 9600 ] || return 0
    _sd_rv=2
    return 0
}

sd_cells_resolve() {
    local v0="${1:-}" v1="${2:-}" raw rest n mode pv=""
    _sd_cell_src=default
    _sd_rv=1
    mode=$(sd_state_get cells_mode auto)
    case "$mode" in
        1) _sd_rv=1; _sd_cell_src=manual; return 0 ;;
        2) _sd_rv=2; _sd_cell_src=manual; return 0 ;;
    esac
    raw=""
    sd_read1 "$SD_OPLUS_CHG/aging_ffc_data" && raw=$_sd_rv
    if [ -n "$raw" ]; then
        rest=${raw#*,}
        n=${rest%%,*}
        case "$n" in
            1) _sd_rv=1; _sd_cell_src=aging; return 0 ;;
            2) _sd_rv=2; _sd_cell_src=aging; return 0 ;;
        esac
    fi
    if [ -n "$v0" ]; then
        sd_cells_count_v "$v0" "$v1"
        _sd_cell_src=bcc
        return 0
    fi
    pv=""
    sd_ps_attr_v voltage_now && pv=$_sd_rv
    case "$pv" in ''|*[!0-9]*) pv="" ;; esac
    if [ -n "$pv" ]; then
        [ "$pv" -ge 100000 ] && pv=$((pv / 1000))
        if [ "$pv" -ge 6000 ] && [ "$pv" -le 9600 ]; then
            _sd_rv=2; _sd_cell_src=volt; return 0
        fi
    fi
    _sd_rv=1
    return 0
}

sd_volt_pack() {
    local mv="${1:-}" n="${2:-2}" b=""
    _sd_vsrc=""
    case "$mv" in ''|*[!0-9]*) _sd_rv=""; return 0 ;; esac
    [ "$n" = 2 ] || { _sd_rv=$mv; _sd_vsrc=raw; return 0; }
    [ "$mv" -ge 6000 ] && { _sd_rv=$mv; _sd_vsrc=raw; return 0; }
    [ "$mv" -ge 2500 ] || { _sd_rv=$mv; _sd_vsrc=raw; return 0; }

    local p
    for p in "$SD_PS/bms/voltage_now" "$SD_PS/mtk-gauge/voltage_now"; do
        sd_read1 "$p" || continue
        b=$_sd_rv
        case "$b" in ''|*[!0-9]*) continue ;; esac
        [ "$b" -ge 100000 ] && b=$((b / 1000))
        if [ "$b" -ge 6000 ] && [ "$b" -le 9600 ]; then
            _sd_rv=$b; _sd_vsrc=bms; return 0
        fi
    done
    _sd_rv=$((mv * n)); _sd_vsrc=scale
    return 0
}

# 掉功率/掉压事件：2 秒一采，只记不改。
# 功率看电池侧，电压看输入侧：功率掉可能只是恒压段收流，电压跨档一定是重新协商。

# 输入档位：1=5V 2=9V 3=高压直充（>10V）0=读不到
_sd_vband() {
    local v=$1
    case "$v" in ''|*[!0-9]*) printf 0; return 0 ;; esac
    if [ "$v" -ge 10000000 ]; then printf 3
    elif [ "$v" -ge 7000000 ]; then printf 2
    elif [ "$v" -ge 4000000 ]; then printf 1
    else printf 0; fi
}

_sd_vtxt() {
    local v=$1
    case "$v" in ''|*[!0-9]*) printf '?V'; return 0 ;; esac
    v=$(( (v + 50000) / 100000 ))
    printf '%s.%sV' "$((v / 10))" "$((v % 10))"
}

# 电流上限按 mA 打：掉功率时要能一眼看出是「电压掉了」还是「上限被砍」
_sd_matxt() {
    local v=$1
    case "$v" in ''|*[!0-9]*) printf '?mA'; return 0 ;; esac
    printf '%smA' "$((v / 1000))"
}

# 掉功率现场：票值、force_active、FCC 节点当前值、lease 是否在手。
# 只看 vusb/imax 分不清「系统砍的」还是「自己的票被收回」，这几个数一起看才够。
_sd_pwr_detail() {
    local fv="" fa="" fcc="" lease="-"
    [ -f "$SD_UF_LEASE" ] && lease=on
    if [ -n "${_sd_uf_d:-}" ] && [ -e "$_sd_uf_d/force_val" ]; then
        sd_read1 "$_sd_uf_d/force_val" && fv=$_sd_rv
        sd_read1 "$_sd_uf_d/force_active" && fa=$_sd_rv
    fi
    if [ -n "${_sd_sf:-}" ] && [ -e "$_sd_sf" ]; then
        sd_read1 "$_sd_sf" && fcc=$_sd_rv
    fi
    printf 'vote=%s/%s fcc=%s lease=%s' "${fv:-?}" "${fa:-?}" "${fcc:-?}" "$lease"
}

sd_pwr_drop_watch() {
    local st="" vbat="" ibat="" pb=0 prev="${_sd_pwr_prev:-0}" now chg=0 pn=1
    local vusb="" imax="" bt="" cool="" band=0 pband="${_sd_vband_prev:-0}" pv="${_sd_vprev:-0}"

    sd_batt_status_v && st=$_sd_rv
    sd_chg_current_v && ibat=$_sd_rv
    case "$st" in
        *Charging*|Full) chg=1 ;;
        *)
            # 插电头两秒 status 还挂在 Discharging，电流却已经是灌进去的方向（负）。
            # 只看 status 会把这段判成「没在充」，于是「插上就是低功率」永远抓不到。
            case "$ibat" in
                ''|*[!0-9-]*) ;;
                *) [ "$ibat" -le -300000 ] && chg=1 ;;
            esac ;;
    esac
    if [ "$chg" != 1 ]; then
        _sd_st_miss=$(( ${_sd_st_miss:-0} + 1 ))
        if [ "$_sd_st_miss" -ge 2 ]; then
            _sd_pwr_prev=0; _sd_pwr_low=0; _sd_vband_prev=0; _sd_vprev=0
        fi
        return 0
    fi
    _sd_st_miss=0

    sd_read1 "$SD_OPLUS_USB/voltage_now" && { sd_uv_norm "$_sd_rv" && vusb=$_sd_rv; }
    sd_read1 "$SD_OPLUS_USB/current_max" && { sd_i_norm "$SD_OPLUS_USB/current_max" "$_sd_rv" && imax=$_sd_rv; }
    band=$(_sd_vband "$vusb")
    if [ "$band" -ge 1 ]; then
        _sd_vband_prev=$band
        _sd_vprev=$vusb
    fi
    if [ "$band" -ge 1 ] && [ "$pband" -ge 2 ] && [ "$band" -lt "$pband" ]; then
        now=$(_sd_now)
        if [ $((now - ${_sd_vdrop_at:-0})) -ge 30 ]; then
            _sd_vdrop_at=$now
            sd_read1 "$SD_OPLUS_CHG/cool_down" && cool=$_sd_rv
            sd_batt_temp_v && bt=$_sd_rv
            sd_warn charge "输入降档 $(_sd_vtxt "$pv")→$(_sd_vtxt "$vusb") imax=$(_sd_matxt "$imax") batt=${bt:-?}℃ cool=${cool:-?} uf=$(sd_uf_state 2>/dev/null || echo ?) $(_sd_pwr_detail)"
        fi
    fi

    sd_ps_attr_v voltage_now && vbat=$_sd_rv
    [ -n "$vbat" ] && [ -n "$ibat" ] || return 0
    sd_uv_norm "$vbat" && vbat=$_sd_rv
    case "$vbat$ibat" in *[!0-9-]*) return 0 ;; esac
    [ "$ibat" -lt 0 ] && ibat=$((-ibat))
    # 双电芯：电压是单芯口径，功率要乘芯数（同 sd_cool_pwr_v）
    pn=1
    if [ "$vbat" -lt 6000000 ]; then
        sd_cells_resolve "" "" >/dev/null 2>&1 && [ "$_sd_rv" -ge 2 ] && pn=$_sd_rv
    fi
    # 同 sd_cool_pwr_v：先落到 mA/mV 再乘，别让 32 位 shell 溢出
    pb=$(( (ibat / 1000) * (vbat / 1000) / 1000000 * pn ))
    _sd_pwr_prev=$pb

    # 相对降幅：80W 掉到 8W 以前不算「掉功率」（旧判据要 <4W），正好漏掉用户抱怨的那一段。
    if [ "$prev" -ge 12 ] && [ "$pb" -le $((prev / 2)) ]; then
        now=$(_sd_now)
        if [ $((now - ${_sd_pwr_drop_at:-0})) -ge 30 ]; then
            _sd_pwr_drop_at=$now
            sd_read1 "$SD_OPLUS_CHG/cool_down" && cool=$_sd_rv
            sd_batt_temp_v && bt=$_sd_rv
            sd_warn charge "掉功率 ${prev}W→${pb}W vusb=$(_sd_vtxt "$vusb") imax=$(_sd_matxt "$imax") batt=${bt:-?}℃ cool=${cool:-?} uf=$(sd_uf_state 2>/dev/null || echo ?) $(_sd_pwr_detail)"
        fi
        _sd_pwr_low=1
    elif [ "$pb" -ge 12 ] && [ "${_sd_pwr_low:-0}" = 1 ]; then
        _sd_pwr_low=0
        sd_info charge "功率恢复 ${pb}W"
    fi
    return 0
}

# 电池电流的 5 点中值。
sd_power_median() {
    local raw="$1" code="$2" now t c v tmp n sorted mid
    _sd_rv=""
    case "$raw" in ''|*[!0-9-]*) return 1 ;; esac
    now=$(_sd_now)
    tmp="$SD_RUN/power.tmp.$$"
    : >"$tmp" 2>/dev/null || return 1
    if [ -f "$SD_PWR_HIST" ]; then
        while read -r t c v; do
            case "$t" in ''|*[!0-9]*) continue ;; esac
            [ "$c" = "$code" ] || continue
            case "$v" in ''|*[!0-9-]*) continue ;; esac
            # 时间戳必须落在最近 60 秒内。
            [ "$t" -le "$now" ] && [ "$t" -ge $((now - 60)) ] || continue
            printf '%s %s %s\n' "$t" "$c" "$v"
        done <"$SD_PWR_HIST" >>"$tmp" 2>/dev/null
    fi
    printf '%s %s %s\n' "$now" "$code" "$raw" >>"$tmp"

    n=$(wc -l <"$tmp" 2>/dev/null | tr -d ' \t')
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    # 只留最近 5 条
    if [ "$n" -gt 5 ]; then
        sed -n "$((n - 4)),\$p" "$tmp" >"$tmp.2" 2>/dev/null && mv "$tmp.2" "$tmp"
        n=5
    fi
    mv "$tmp" "$SD_PWR_HIST" 2>/dev/null || rm -f "$tmp" 2>/dev/null

    if [ "$n" -lt 3 ]; then _sd_rv="$raw"; return 0; fi
    sorted=$(sed -n 's/^[0-9]* [0-9]* //p' "$SD_PWR_HIST" 2>/dev/null | sort -n)
    n=$(printf '%s' "$sorted" | grep -c . 2>/dev/null)
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    [ "$n" -ge 3 ] || { _sd_rv="$raw"; return 0; }
    mid=$(( (n + 1) / 2 ))
    _sd_rv=$(printf '%s\n' "$sorted" | sed -n "${mid}p")
    [ -n "$_sd_rv" ] || _sd_rv="$raw"
    return 0
}
