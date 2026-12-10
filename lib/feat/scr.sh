#!/system/bin/sh
# 亮屏快充

sd_screen_nodes() {
    local p
    [ -n "$_sd_bl_nodes" ] && return 0
    for p in "$SD_BL"/*/actual_brightness "$SD_BL"/*/brightness \
             /sys/class/leds/lcd-backlight/brightness; do
        [ -e "$p" ] && _sd_bl_nodes="$_sd_bl_nodes $p"
    done
    [ -n "$_sd_bl_nodes" ]
}

sd_screen_sample_v() {
    local p v max=0 any=0 hit=""
    if sd_screen_nodes; then
        for p in $_sd_bl_nodes; do
            sd_read1 "$p" || continue
            v=$_sd_rv
            case "$v" in ''|*[!0-9]*) continue ;; esac
            any=1
            [ "$v" -gt "$max" ] && { max=$v; hit=$p; }
        done
        [ "$any" = 1 ] || return 1
        [ "$max" -gt 0 ] && _sd_screen_raw=1 || _sd_screen_raw=0
        _sd_screen_node=${hit:-${_sd_bl_nodes%% *}}
        _sd_screen_val=$max
        return 0
    fi
    if [ -e "$SD_FB" ]; then
        sd_read1 "$SD_FB" || return 1
        v=$_sd_rv
        case "$v" in ''|*[!0-9]*) return 1 ;; esac
        [ "$v" -eq 0 ] && _sd_screen_raw=1 || _sd_screen_raw=0
        _sd_screen_node=$SD_FB
        _sd_screen_val=$v
        return 0
    fi
    return 1
}

sd_screen_tick() {
    local prev="$_sd_screen_on"
    _sd_screen_ticks=1
    if ! sd_screen_sample_v; then
        _sd_screen_on=1
        _sd_screen_n=0
    elif [ "$_sd_screen_raw" = 1 ]; then
        _sd_screen_on=1
        _sd_screen_n=0
    else
        _sd_screen_n=$((_sd_screen_n + 1))
        [ "$_sd_screen_n" -ge 2 ] && _sd_screen_on=0
    fi
    # 状态翻转记一条：熄屏/亮屏相关的判断（延迟释放、轮询间隔）都挂在这上面
    if [ "$prev" != "$_sd_screen_on" ]; then
        sd_info screen "$( [ "$_sd_screen_on" = 1 ] && printf '亮屏' || printf '熄屏' )（节点 ${_sd_screen_node:-?}=${_sd_screen_val:-?}）"
    fi
    return 0
}

# 亮屏快充

SD_SCR_NODE=""
SD_SCR_NODE_AT=0
SD_SCR_ORIG="$SD_RUN/scr.orig"
SD_SCR_WAY="$SD_RUN/scr.way"
SD_SCR_FAIL="$SD_RUN/scr.fail"
SD_SCR_BAD="$SD_RUN/scr.bad"
SD_FCC_NORM="$SD_RUN/fcc.norm"
SD_FCC_NORM_NODE="$SD_RUN/fcc.node"
_sd_scr_on=0
_sd_scr_way=""
_sd_scr_log=""
_sd_scr_cur=0
_sd_scr_node=""

# 写不进去过的节点。
sd_scr_node_bad() {
    [ -n "${1:-}" ] && [ -f "$SD_SCR_BAD" ] && grep -qxF "$1" "$SD_SCR_BAD" 2>/dev/null
}
sd_scr_mark_bad() {
    [ -n "${1:-}" ] || return 0
    mkdir -p "$SD_RUN" 2>/dev/null
    grep -qxF "$1" "$SD_SCR_BAD" 2>/dev/null || printf '%s\n' "$1" >>"$SD_SCR_BAD" 2>/dev/null
}

sd_scr_node() {
    local p _t
    if [ -n "$SD_SCR_NODE" ]; then
        if [ "$SD_SCR_NODE" = none ]; then
            # 判死不是永久属性：开机早期节点就是会晚出现，给 5 分钟 TTL 再探。
            _t=$(qc_up 2>/dev/null)
            case "$_t" in ''|*[!0-9]*) _t=0 ;; esac
            [ $((_t - ${SD_SCR_NODE_AT:-0})) -lt 300 ] && return 1
            SD_SCR_NODE=""
        else
            [ -e "$SD_SCR_NODE" ] && return 0
            SD_SCR_NODE=""
        fi
    fi
    for p in /sys/module/oplus_chg/parameters/ignore_screen_state \
             /sys/module/oplus_chg_v2/parameters/ignore_screen_state \
             /sys/module/oplus_charge/parameters/ignore_screen_state \
             /sys/module/oplus_chg/parameters/chg_ignore_screen_state ; do
        [ -e "$p" ] && { SD_SCR_NODE=$p; return 0; }
    done
    SD_SCR_NODE=none
    SD_SCR_NODE_AT=$(qc_up 2>/dev/null)
    return 1
}

# 输入侧节点：USB 端口能力、充电器能力、MTK 输入限流。

sd_scr_is_input() {
    case "$1" in
        */usb/*|*/charger/*|*/pc_port/*|*/wireless/*|*input_current_limit*) return 0 ;;
    esac
    return 1
}

sd_scr_fcc_node() {
    _sd_curr_prepare
    local n pref skipped=0

    # 优先级按「语义最接近 FCC」排。bcc_current 在欧加平台上是双电芯的分电流上限
    # （可写），bcc_parms 第 9 段才是实测电流，两者不能混为一谈。
    # normal_current_now 按名字是「当前普通充电电流」，更像读数，沉到最后只作兜底。
    for pref in constant_charge_current_max bcc_current bcc_max \
                battery/current_max chg_current_max normal_current_now; do
        for n in $_sd_curr_nodes; do
            case "$n" in
                *"$pref"*)
                    sd_scr_is_input "$n" && continue
                    [ -e "$n" ] || continue
                    if sd_scr_node_bad "$n"; then skipped=$((skipped + 1)); continue; fi
                    _sd_sf=$n; return 0
                    ;;
            esac
        done
    done
    for n in $_sd_curr_nodes; do
        sd_scr_is_input "$n" && continue
        case "$n" in
            */current_max|*/constant_charge_current)
                [ -e "$n" ] || continue
                if sd_scr_node_bad "$n"; then skipped=$((skipped + 1)); continue; fi
                _sd_sf=$n; return 0 ;;
        esac
    done
    # 全被标过 bad：清掉重来一次。
    if [ "$skipped" -gt 0 ] && [ -f "$SD_SCR_BAD" ]; then
        rm -f "$SD_SCR_BAD" 2>/dev/null
    fi
    return 1
}

sd_scr_read_ma() {
    local v
    sd_read1 "$1" || return 1
    v=$_sd_rv
    case "$v" in ''|*[!0-9]*) return 1 ;; esac
    # 留一份原始值：判单位要靠「节点报的是 µA 还是 mA」，除完之后这个信息就没了。
    _sd_scr_raw=$v
    # 单位按节点名判（bcc 系是 mA，标准 power_supply 是 µA），不按量级猜：
    # µA 节点报 50000（50mA）以前会被当成 50000mA 存进基线。
    sd_i_norm "$1" "$v" || return 1
    _sd_rv=$((_sd_rv / 1000))
    return 0
}

sd_scr_learn() {
    local v old=0 nprev="" min="${1:-500}"
    sd_scr_fcc_node || return 1
    sd_scr_read_ma "$_sd_sf" || return 1
    v=$_sd_rv
    [ "$v" -ge "$min" ] || return 1
    [ "$v" -gt 12000 ] && v=12000
    # 基线必须绑在节点上：换了节点（例如从 usb/current_max 换到电池侧 FCC）就把旧基线作废重学，否则会拿旧节点的历史最大值去压新节点。
    [ -f "$SD_FCC_NORM_NODE" ] && nprev=$(cat "$SD_FCC_NORM_NODE" 2>/dev/null)
    if [ "$nprev" != "$_sd_sf" ]; then
        rm -f "$SD_FCC_NORM" 2>/dev/null
        printf '%s\n' "$_sd_sf" >"$SD_FCC_NORM_NODE" 2>/dev/null
    fi
    if [ -f "$SD_FCC_NORM" ]; then
        old=$(cat "$SD_FCC_NORM" 2>/dev/null)
        case "$old" in ''|*[!0-9]*) old=0 ;; esac
    fi
    [ "$v" -gt "$old" ] && printf '%s\n' "$v" >"$SD_FCC_NORM" 2>/dev/null
    return 0
}

# 目标电流：息屏学到的正常值。这里不看电池温度——3.2.30 起没有温度上限，
# 亮屏只管把被砍的电流顶回去；UFCS 提流自己的熔断（默认 46℃，可设 0 关闭）
# 在 ufcs.sh 里判断。

sd_scr_target() {
    local n
    _sd_rv=0
    [ -f "$SD_FCC_NORM" ] || return 1
    n=$(cat "$SD_FCC_NORM" 2>/dev/null)
    case "$n" in ''|*[!0-9]*) return 1 ;; esac
    [ "$n" -gt 12000 ] && n=12000
    # 不看电池温度：亮屏就按息屏学到的峰值顶回去。
    [ "$n" -ge 2500 ] || return 1
    _sd_rv=$n
    return 0
}

# 返回值：0 成功；2 还没学到正常值；1 本机不支持

sd_scr_apply() {
    local tgt cur raw prev_raw
    if sd_scr_node; then
        if [ ! -f "$SD_SCR_ORIG" ]; then
            sd_read1 "$SD_SCR_NODE" && printf '%s|%s\n' "$SD_SCR_NODE" "$_sd_rv" >"$SD_SCR_ORIG" 2>/dev/null
        fi
        printf '1\n' >"$SD_SCR_NODE" 2>/dev/null || return 1
        sd_read1 "$SD_SCR_NODE" || return 1
        [ "$_sd_rv" = 1 ] || return 1
        _sd_scr_on=1; _sd_scr_way=kernel
        printf 'kernel\n' >"$SD_SCR_WAY" 2>/dev/null
        rm -f "$SD_SCR_FAIL" 2>/dev/null
        return 0
    fi

    sd_scr_fcc_node || return 1
    # 只在亮屏时调用（息屏由 sd_scr_tick 直接返回，把 FCC 交还驱动）。
    sd_scr_target
    case $? in
        0) ;;
        *) return 2 ;;      # 还没有基准
    esac
    tgt=$_sd_rv
    sd_scr_read_ma "$_sd_sf" || return 1
    cur=$_sd_rv
    _sd_scr_cur=$cur
    _sd_scr_node=${_sd_sf##*/}
    if [ "$cur" -ge "$tgt" ]; then
        _sd_scr_on=1; _sd_scr_way=fcc
        printf 'fcc\n' >"$SD_SCR_WAY" 2>/dev/null
        rm -f "$SD_SCR_FAIL" 2>/dev/null
        return 0
    fi
    # 死区：离目标不到 25% 不写。
    if [ "$cur" -ge $((tgt * 3 / 4)) ]; then
        _sd_scr_on=1; _sd_scr_way=fcc
        printf 'fcc\n' >"$SD_SCR_WAY" 2>/dev/null
        rm -f "$SD_SCR_FAIL" 2>/dev/null
        return 0
    fi
    if [ ! -f "$SD_SCR_ORIG" ]; then
        raw=""
        sd_read1 "$_sd_sf" && raw=$_sd_rv
        case "$raw" in ''|*[!0-9]*) raw=$cur ;; esac
        printf '%s|%s\n' "$_sd_sf" "$raw" >"$SD_SCR_ORIG" 2>/dev/null
    fi
    _sd_curr_unit "$_sd_sf" "${_sd_scr_raw:-$cur}"
    prev_raw="${_sd_scr_raw:-}"
    if [ "$_sd_unit" = ua ]; then
        printf '%s\n' "$((tgt * 1000))" >"$_sd_sf" 2>/dev/null || { sd_scr_mark_bad "$_sd_sf"; return 1; }
    else
        printf '%s\n' "$tgt" >"$_sd_sf" 2>/dev/null || { sd_scr_mark_bad "$_sd_sf"; return 1; }
    fi
    # 写成功不等于生效：只读节点常常直接返回 EINVAL，也可能静默吞掉。
    if ! sd_scr_read_ma "$_sd_sf"; then
        sd_scr_mark_bad "$_sd_sf"
        return 1
    fi
    # 上界也要判。读回只校下界的话，量纲判错（把 mA 节点当 µA）写大 1000 倍也算「成功」，
    # 而节点会被内核截到上限，看起来一切正常。超 3 倍就把原值写回去，标记该节点不参与提速。
    if [ "$_sd_rv" -gt $((tgt * 3)) ]; then
        case "$prev_raw" in
            ''|*[!0-9]*) ;;
            *) printf '%s\n' "$prev_raw" >"$_sd_sf" 2>/dev/null ;;
        esac
        sd_scr_mark_bad "$_sd_sf"
        return 1
    fi
    if [ "$_sd_rv" -lt $((tgt * 8 / 10)) ]; then
        sd_scr_mark_bad "$_sd_sf"
        return 1
    fi
    _sd_scr_on=1; _sd_scr_way=fcc
    printf 'fcc\n' >"$SD_SCR_WAY" 2>/dev/null
    rm -f "$SD_SCR_FAIL" 2>/dev/null
    return 0
}

# 接管状态要跨进程可判：守护、action.sh、卸载脚本各自起进程，只靠 _sd_scr_on 会让"关开关"这一下落在新进程里判成没接管过。

sd_scr_active() { [ "$_sd_scr_on" = 1 ] || [ -f "$SD_SCR_ORIG" ]; }

# 退出（拔线/关模式）时按原值还原。

sd_scr_release() {
    local p v now
    if [ -f "$SD_SCR_ORIG" ]; then
        while IFS='|' read -r p v; do
            [ -n "$p" ] && [ -e "$p" ] || continue
            # 电流类节点：驱动已经放宽（息屏边界/温控回收）就别用旧值压回去。
            now=""
            case "$v" in
                ''|*[!0-9]*) ;;
                *) if [ "$v" -ge 100 ]; then
                       sd_read1 "$p" && now=$_sd_rv
                       case "$now" in
                           ''|*[!0-9]*) ;;
                           *) [ "$now" -gt "$v" ] && continue ;;
                       esac
                   fi ;;
            esac
            printf '%s\n' "$v" >"$p" 2>/dev/null
        done <"$SD_SCR_ORIG"
        rm -f "$SD_SCR_ORIG" 2>/dev/null
    fi
    _sd_scr_on=0; _sd_scr_way=""
    rm -f "$SD_SCR_WAY" 2>/dev/null
    return 0
}

sd_scr_state() {
    [ "$(sd_state_get temp_mode off)" = off ] && { printf 'disabled'; return 0; }
    if [ -f "$SD_SCR_FAIL" ]; then
        # 「不支持」是某次写照失败后的快照，不是机器的永久属性：节点换了、权限变了、系统升级补上了可写节点，都应该重试。
        if sd_scr_node || sd_scr_fcc_node 2>/dev/null; then
            rm -f "$SD_SCR_FAIL" "$SD_SCR_BAD" 2>/dev/null
        else
            printf 'none'; return 0
        fi
    fi
    if [ -f "$SD_SCR_WAY" ]; then
        local w=""
        read -r w 2>/dev/null <"$SD_SCR_WAY"
        [ -n "$w" ] && { printf '%s' "$w"; return 0; }
    fi
    printf 'idle'
}

sd_scr_tick() {
    local mode bt rc key hot_lim now
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    mode=$(sd_state_get temp_mode off)

    if [ "$mode" = off ]; then
        if sd_scr_active; then
            sd_scr_release
            _sd_scr_log=""
            sd_info charge "亮屏快充：已退出，屏幕状态恢复"
        fi
        return 0
    fi

    # 电压红线锁存期间不碰 FCC：这时候要的是「撤掉全部干预」，
    # 否则亮屏快充每一拍都会把刚还原的节点重新顶回去（boost 那边同理）。
    if [ -f "$SD_OVP_HOLD" ]; then
        if sd_scr_active; then sd_scr_release; fi
        _sd_scr_log=""
        return 0
    fi

    # UFCS/PPS 接管的是协议侧票；电池侧 FCC 再压一道会把票架空，交给 ufcs
    if [ -f "$SD_UF_LEASE" ]; then
        if sd_scr_active; then sd_scr_release; _sd_scr_log=""; fi
        return 0
    fi

    # 助推接管 FCC 时让位：两个都写同一个节点会互相踩，而助推的目标比「回息屏峰值」更高。
    # 只清自己的状态，不调 sd_scr_release——那会把旧原值写回去，正好盖掉 boost 刚写的值。
    if sd_boost_on && [ -f "$SD_BOOST_TGT" ]; then
        _sd_scr_on=0; _sd_scr_way=""; _sd_scr_log=""
        rm -f "$SD_SCR_WAY" 2>/dev/null
        return 0
    fi

    sd_batt_status_v
    case "$_sd_rv" in
        Charging) ;;
        Full)
            # 满电时系统自己就在收电流，「亮屏快充」接管或解除都没有意义。
            if sd_scr_active; then sd_scr_release; _sd_scr_log=""; fi
            return 0 ;;
        *) if sd_scr_active; then sd_scr_release; _sd_scr_log=""; fi
           return 0 ;;
    esac

    if [ "$_sd_screen_on" = 0 ]; then
        # 息屏只更新基准（记录驱动在息屏放开的峰值），不写任何节点。
        sd_scr_learn
        if sd_scr_node && sd_scr_active; then
            sd_scr_release; _sd_scr_log=""
        fi
        return 0
    fi

    # 不设温度闸：亮屏就接管，直到没在充电为止。

    # 亮屏也学基准，但门槛高：驱动没压流时（≥2500mA）才记。
    sd_scr_learn 2500

    sd_scr_apply
    rc=$?
    key=$_sd_scr_way
    case "$rc" in
        0)
            _sd_scr_fail_at=0          # 这次成功了，下次失败要立刻记，不用等兜底
            if [ "$key" != "$_sd_scr_log" ]; then
                case "$_sd_scr_way" in
                    kernel) sd_info charge "亮屏快充：已接管（内核 ignore_screen_state）" ;;
                    fcc)    sd_info charge "亮屏快充：已接管（回写 FCC，目标 $(cat "$SD_FCC_NORM" 2>/dev/null)mA，节点 ${_sd_scr_node:-?} 实读 ${_sd_scr_cur:-?}mA）" ;;
                esac
                _sd_scr_log=$key
            fi ;;
        2)
            if [ "$_sd_screen_on" = 1 ] && [ "$_sd_scr_log" != "wait" ]; then
                sd_info charge "亮屏快充：还没有基准值，先息屏充一次再亮屏"
                _sd_scr_log=wait
            fi ;;
        *)
            # 息屏时 apply 失败不落「本机不支持」：息屏边缘节点偶尔读不到，落盘后要等重启才恢复，亮屏那次才是可信的判定。
            sd_scr_active && sd_scr_release
            if [ "$_sd_screen_on" = 1 ]; then
                # 状态变了记一条；一直不支持就每 30 分钟兜底一条。
                now=$(date +%s 2>/dev/null)
                case "$now" in ''|*[!0-9]*) now=0 ;; esac
                if [ "$_sd_scr_log" != "fail" ] || \
                   [ $((now - ${_sd_scr_fail_at:-0})) -ge 1800 ]; then
                    sd_warn charge "亮屏快充：本机不支持（无屏幕状态参数，也没有写得进去的电池侧电流节点）"
                    _sd_scr_log=fail
                    _sd_scr_fail_at=$now
                fi
                printf '1\n' >"$SD_SCR_FAIL" 2>/dev/null
            fi ;;
    esac
    return 0
}

_sd_curr_nodes=""
_sd_curr_plat=""      # 建表时的平台判定；other/空 说明这张表可能是早产的

# 功率助推（boost）
#
# 电池侧 FCC 是驱动按温度/电压/SOC 算出来的结果：真实电芯一热，它就自己往下收，
# 而模块以前只在亮屏时把 FCC 顶回「息屏学到的峰值」——等于承认了驱动给的上限。
# boost 换一个思路：在当前值上主动加一档，20 秒后看电池侧实际功率涨没涨；
# 涨了继续加，没涨就退回上一档并锁定这次充电。
#
# 为什么用「相对爬坡」而不是查表给绝对值：同一台机器在 12V 固定档（36W 上限）
# 和 PPS 档（45W+ 上限）的余量完全不同，写死一个数总有一边会掉压重协商。
# 让功率自己说话，就不会超出充电器能力。

SD_BOOST_TGT="$SD_RUN/boost.tgt"
SD_BOOST_BEST="$SD_RUN/boost.best"
SD_BOOST_PWR="$SD_RUN/boost.pwr"
SD_BOOST_LOCK="$SD_RUN/boost.lock"
SD_BOOST_AT="$SD_RUN/boost.at"
SD_BOOST_ORIG="$SD_RUN/boost.orig"
SD_BOOST_TRY="$SD_RUN/boost.try"
_sd_boost_at=0
_sd_boost_log=""

sd_boost_on() { [ "$(sd_state_get boost 1)" = 1 ]; }

sd_boost_reset() {
    rm -f "$SD_BOOST_TGT" "$SD_BOOST_BEST" "$SD_BOOST_PWR" "$SD_BOOST_LOCK" \
          "$SD_BOOST_AT" "$SD_BOOST_TRY" 2>/dev/null
    _sd_boost_at=0
    # 还原节点：拔线时驱动本来就会重算，这里只是别把我们的值留在 sysfs 里。
    if [ -f "$SD_BOOST_ORIG" ]; then
        local p v
        while IFS='|' read -r p v; do
            [ -n "$p" ] && [ -e "$p" ] || continue
            case "$v" in ''|*[!0-9]*) continue ;; esac
            printf '%s\n' "$v" >"$p" 2>/dev/null
        done <"$SD_BOOST_ORIG"
        rm -f "$SD_BOOST_ORIG" 2>/dev/null
    fi
}

# 电池侧功率，单位 0.1W。拿不到返回 1，调用方用「跳过这一轮」处理，
# 不能当 0 去比——0 会被当成「功率掉了」而误回退。
sd_boost_pwr() {
    local v i n=1
    sd_ps_attr_v voltage_now || return 1
    sd_uv_norm "$_sd_rv" || return 1
    v=$((_sd_rv / 1000))                 # mV
    [ "$v" -ge 2500 ] || return 1
    sd_chg_current_v || return 1
    i=$_sd_rv                            # µA，带符号
    [ "$i" -lt 0 ] && i=$((-i))
    [ "$i" -ge 100000 ] || return 1
    # 双电芯：电压报单芯、电流报串联，乘积只有实际一半（同 sd_cool_pwr_v）
    if [ "$v" -lt 6000 ]; then
        sd_cells_resolve "" "" >/dev/null 2>&1 && [ "$_sd_rv" -ge 2 ] && n=$_sd_rv
    fi
    # mA × mV = µW；/100000 得 0.1W。先除再乘，避免 4.2e3 × 8e6 溢出 32 位。
    _sd_rv=$(( (i / 1000) * v / 100000 * n ))
}

# 决策：只在主循环调，20 秒一档。
sd_boost_tick() {
    local cur pwr now tgt prev best

    if ! sd_boost_on; then
        [ -f "$SD_BOOST_TGT" ] && sd_boost_reset
        return 0
    fi

    # 温度模式关掉 = 用户不想让模块干预充电，boost 也一起停
    if [ "$(sd_state_get temp_mode off)" = off ]; then
        [ -f "$SD_BOOST_TGT" ] && sd_boost_reset
        return 0
    fi

    sd_batt_status_v
    case "$_sd_rv" in
        Charging) ;;
        *) sd_boost_reset; return 0 ;;
    esac

    # 电压红线锁存期间不插手：这时候要最少干预
    [ -f "$SD_OVP_HOLD" ] && return 0

    now=$(_sd_up)
    [ $((now - ${_sd_boost_at:-0})) -ge 20 ] || return 0
    _sd_boost_at=$now

    # 已锁定：这一档就是本机上限，只保持，不再加
    if [ -f "$SD_BOOST_LOCK" ]; then
        printf '%s\n' "$now" >"$SD_BOOST_AT" 2>/dev/null
        [ "$_sd_boost_log" != lock ] && {
            _sd_boost_log=lock
            sd_dbg charge "功率助推：本轮已锁定在 $(cat "$SD_BOOST_TGT" 2>/dev/null)mA"
        }
        return 0
    fi

    sd_scr_fcc_node || return 0
    sd_scr_read_ma "$_sd_sf" || return 0
    cur=$_sd_rv
    # 门槛按「预充/涓流」定，不按「快充起步」定：12V 固定档的 FCC 本来就只有
    # 2400mA 左右，用 2500 当门槛会把最该提的那一档直接排除。
    [ "$cur" -ge 800 ] || return 0

    sd_boost_pwr || return 0
    pwr=$_sd_rv

    # 手动指定目标：跳过爬坡，直接压住
    tgt=$(sd_state_int boost_ma 0 0 12000)
    if [ "$tgt" -gt 0 ]; then
        prev=$(cat "$SD_BOOST_TGT" 2>/dev/null)
        case "$prev" in ''|*[!0-9]*) prev=0 ;; esac
        if [ "$tgt" -ne "$prev" ]; then
            printf '%s\n' "$tgt" >"$SD_BOOST_TGT"
            sd_info charge "功率助推：按设定压 ${tgt}mA（当前 ${cur}mA，$((pwr / 10)).$((pwr % 10))W）"
        fi
        printf '%s\n' "$now" >"$SD_BOOST_AT" 2>/dev/null
        return 0
    fi

    if [ ! -f "$SD_BOOST_TGT" ]; then
        # 首档：+30%。这一档只是探路，不指望它一步到位。
        tgt=$((cur * 13 / 10))
        [ "$tgt" -gt 12000 ] && tgt=12000
        [ "$tgt" -le "$cur" ] && return 0
        printf '%s\n' "$cur"  >"$SD_BOOST_BEST"
        printf '%s\n' "$pwr"  >"$SD_BOOST_PWR"
        printf '%s\n' "$tgt"  >"$SD_BOOST_TGT"
        printf '%s\n' "$now"  >"$SD_BOOST_AT"
        sd_info charge "功率助推：起步 ${cur}mA → ${tgt}mA（当前 $((pwr / 10)).$((pwr % 10))W）"
        return 0
    fi

    tgt=$(cat "$SD_BOOST_TGT" 2>/dev/null)
    prev=$(cat "$SD_BOOST_PWR" 2>/dev/null)
    case "$tgt" in ''|*[!0-9]*) return 0 ;; esac
    case "$prev" in ''|*[!0-9]*) prev=0 ;; esac

    # 涨 2W 以上才算这一档有效：1W 在采样噪声里
    if [ "$pwr" -ge $((prev + 20)) ]; then
        printf '%s\n' "$tgt" >"$SD_BOOST_BEST"
        printf '%s\n' "$pwr" >"$SD_BOOST_PWR"
        tgt=$((tgt * 112 / 100))
        [ "$tgt" -gt 12000 ] && tgt=12000
        printf '%s\n' "$tgt" >"$SD_BOOST_TGT"
        sd_info charge "功率助推：$((prev / 10)).$((prev % 10))W → $((pwr / 10)).$((pwr % 10))W，目标提到 ${tgt}mA"
    else
        best=$(cat "$SD_BOOST_BEST" 2>/dev/null)
        case "$best" in ''|*[!0-9]*) best=$cur ;; esac
        printf '%s\n' "$best" >"$SD_BOOST_TGT"
        printf '1\n' >"$SD_BOOST_LOCK"
        sd_info charge "功率助推：${tgt}mA 没换来功率（$((prev / 10)).$((prev % 10))W → $((pwr / 10)).$((pwr % 10))W），回退 ${best}mA 并锁定"
    fi
    printf '%s\n' "$now" >"$SD_BOOST_AT" 2>/dev/null
    return 0
}

# 保持：切片里每 2 秒补写一次。驱动按自己节拍重算 FCC，我们只比它快一点；
# 读回已经达到目标就不写，避免无意义的 sysfs 写。
sd_boost_hold() {
    # _bt_fail 以前是全局变量、只在失败时置 1、从不复位：第一次写失败之后，
    # 之后每轮都走失败分支，换到新节点也判失败，三次就锁死。
    local tgt cur _bt_fail=0
    # 电压红线锁存期间不再写 FCC：这时候要的是「撤掉全部干预」，
    # 否则 tick 停了、hold 还在每 2 秒把节点压回去。
    [ -f "$SD_OVP_HOLD" ] && return 0
    [ -f "$SD_BOOST_TGT" ] || return 0
    sd_boost_on || return 0
    tgt=$(cat "$SD_BOOST_TGT" 2>/dev/null)
    case "$tgt" in ''|*[!0-9]*) return 0 ;; esac
    [ "$tgt" -ge 2500 ] || return 0
    sd_scr_fcc_node || return 0
    sd_scr_read_ma "$_sd_sf" || return 0
    cur=$_sd_rv
    [ "$cur" -ge "$tgt" ] && return 0

    if [ ! -f "$SD_BOOST_ORIG" ]; then
        local raw=""
        sd_read1 "$_sd_sf" && raw=$_sd_rv
        case "$raw" in ''|*[!0-9]*) raw=$cur ;; esac
        printf '%s|%s\n' "$_sd_sf" "$raw" >"$SD_BOOST_ORIG" 2>/dev/null
    fi
    _sd_curr_unit "$_sd_sf" "${_sd_scr_raw:-$cur}"
    if [ "$_sd_unit" = ua ]; then
        printf '%s\n' "$((tgt * 1000))" >"$_sd_sf" 2>/dev/null || _bt_fail=1
    else
        printf '%s\n' "$tgt" >"$_sd_sf" 2>/dev/null || _bt_fail=1
    fi
    if [ "${_bt_fail:-0}" = 0 ] && sd_scr_read_ma "$_sd_sf"; then
        # 内核可能按 bcc_max 截断：目标 3120、上限 3000 时读回 3000。
        # 差距在 10% 内按截断处理，把目标收到实际值——否则每 2 秒白写一次。
        # 掉回原值（差距大）是驱动重算，继续压，这才是 boost 要对抗的。
        if [ "$_sd_rv" -gt 0 ] && [ "$_sd_rv" -lt "$tgt" ] && \
           [ "$_sd_rv" -ge $((tgt * 9 / 10)) ]; then
            printf '%s\n' "$_sd_rv" >"$SD_BOOST_TGT" 2>/dev/null
            [ "$_sd_boost_log" != clamp ] && {
                _sd_boost_log=clamp
                sd_dbg charge "功率助推：节点上限 ${_sd_rv}mA，目标收到该值"
            }
        fi
    fi
    if [ "${_bt_fail:-0}" = 1 ]; then
        # 当前节点写不进去：标 bad 让下一轮换下一个候选，别每 2 秒重试同一处。
        sd_scr_mark_bad "$_sd_sf"
        rm -f "$SD_BOOST_TGT" 2>/dev/null
        _bt_n=$(cat "$SD_BOOST_TRY" 2>/dev/null)
        case "$_bt_n" in ''|*[!0-9]*) _bt_n=0 ;; esac
        _bt_n=$((_bt_n + 1))
        printf '%s\n' "$_bt_n" >"$SD_BOOST_TRY" 2>/dev/null
        if [ "$_bt_n" -ge 3 ] || [ ! "$(sd_boost_on)" = 1 ]; then
            # 连续三个候选都写不进，本机就没有可写的电池侧电流节点了
            printf '1\n' >"$SD_BOOST_LOCK" 2>/dev/null
            [ "$_sd_boost_log" != nowrite ] && {
                _sd_boost_log=nowrite
                sd_warn charge "功率助推：候选电流节点都写不进去，已停止（本机只读）"
            }
        else
            sd_dbg charge "功率助推：${_sd_sf##*/} 写不进去，换下一个候选"
        fi
    fi
    return 0
}
