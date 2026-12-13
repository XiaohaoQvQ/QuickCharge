#!/system/bin/sh
# UFCS / PPS 自动驾驶：识别到公有快充就接管协议侧电流票，拔线、换协议、超温立即交还。

SD_UF_LEASE="$SD_RUN/ufcs.lease"
SD_UF_HOLD="$SD_RUN/ufcs.hold"
SD_UF_COOL="$SD_RUN/ufcs.cool"
SD_UF_SOFT="$SD_RUN/ufcs.soft"
SD_UF_STATE="$SD_RUN/ufcs.state"

_sd_uf_on=0
_sd_uf_ma=0
_sd_uf_mv=0
_sd_uf_val=0
_sd_uf_eff=0
_sd_uf_miss=0
_sd_uf_ua=0
_sd_uf_revive=0
_sd_uf_pmiss=0
_sd_uf_stmiss=0
_sd_uf_d=""
_sd_uf_u=""

# 参数：auto=0 手动停用；mv 目标电压；t 熔断温度
sd_uf_auto()  { [ "${_st_ufcs_auto:-1}" = 0 ] && return 1; return 0; }
sd_uf_mv()    { sd_state_int ufcs_mv 4400 4000 4600; }
# 提流熔断温度：默认 46℃，0 = 不设温度墙，36~100 才是熔断线。
# 3.2.30 起整机没有温度上限，这是唯一一条「UFCS/PPS 专用」的保护线；
# WebUI 滑块给 36~50，拖到最右（51）写 0 = 无上限。
# 1~35 不是有效线（比人体还低），按默认 46 处理。
sd_uf_tmax() {
    local t
    _sd_clamp "${_st_ufcs_t:-46}" 0 100 46; t=$_sd_rv
    if [ "$t" -eq 0 ] || [ "$t" -ge 36 ]; then printf '%s' "$t"; else printf '46'; fi
}

# 节点目录：各机型大小写与后缀不一致，先试常见名，再扫一遍
sd_uf_locate() {
    local d n up
    case "$1" in
        ufcs) up=UFCS ;;
        pps)  up=PPS ;;
        *) return 1 ;;
    esac
    for d in "$SD_VOTABLE/${up}_CURR" "$SD_VOTABLE/$up" "$SD_VOTABLE/${up}_curr"; do
        [ -e "$d/force_val" ] && { _sd_uf_d=$d; return 0; }
    done
    for d in "$SD_VOTABLE"/*; do
        [ -e "$d/force_val" ] || continue
        n=${d##*/}
        case "$n" in
            *[Uu][Ff][Cc][Ss]*) [ "$1" = ufcs ] || continue ;;
            *[Pp][Pp][Ss]*)     [ "$1" = pps ]  || continue ;;
            *) continue ;;
        esac
        _sd_uf_d=$d
        return 0
    done
    return 1
}

# 票值统一成 mA（_sd_uf_val），顺手记住单位，写回时按同一单位写
sd_uf_read() {
    local v
    sd_read1 "$1/force_val" || return 1
    v=$_sd_rv
    case "$v" in ''|*[!0-9]*) return 1 ;; esac
    # 票值 >12A 不存在：这种读数只可能是 µA 节点。见过一次就锁住单位，
    # 之后涓流时报 8000 也按 8mA 认，不再回到「≤12000 一律 mA」。
    # 锁存落盘：守护重启后不用再等一次大票值。
    if [ "${_sd_uf_ua:-0}" != 1 ] && [ -n "${SD_DATA:-}" ] &&
       [ "$(tr -d '\r\n' <"$SD_DATA/ufcs.unit" 2>/dev/null)" = ua ]; then
        _sd_uf_ua=1
    fi
    if [ "$v" -gt 12000 ]; then
        _sd_uf_ua=1
        [ -n "${SD_DATA:-}" ] && printf 'ua\n' >"$SD_DATA/ufcs.unit" 2>/dev/null
    fi
    if [ "${_sd_uf_ua:-0}" = 1 ]; then _sd_uf_u=ua; v=$((v / 1000)); else _sd_uf_u=ma; fi
    _sd_uf_val=$v
    return 0
}

# 系统当前真正生效的票值在 status 的 effective 行（type=Min 仲裁结果）。
# force_val 只是"待写入的强制槽"，没人接管时恒为 0，绝不能当额度用。
# 这里解析 effective=... v=NNNN 的 NNNN，按与 sd_uf_read 相同口径换算成 mA，
# 结果放 _sd_uf_eff；读不到返回 1。
sd_uf_effective() {
    local line rest tmp v=""
    [ -r "$1/status" ] || return 1
    while IFS= read -r line; do
        case "$line" in *effective=*) ;; *) continue ;; esac
        # 只在 effective= 之后的片段里找，别把行内别的键的 v= 读进来
        rest=${line#*effective=}
        case "$rest" in
            # 优先取独立成字段的 v=NNNN（真机格式：`type=Min v=7300`）
            *" v="*) tmp=${rest#* v=}; v=${tmp%%[!0-9]*} ;;
            # 兜底：至少限制在 effective 段内，不跨到别的键
            *v=*)    tmp=${rest##*v=}; v=${tmp%%[!0-9]*} ;;
        esac
        [ -n "$v" ] && break
    done <"$1/status"
    case "$v" in ''|*[!0-9]*) return 1 ;; esac
    [ "$v" -gt 12000 ] && v=$((v / 1000))
    _sd_uf_eff=$v
    return 0
}

sd_uf_put() {
    local v="$2"
    [ -n "$_sd_uf_u" ] || sd_uf_read "$1"
    [ "$_sd_uf_u" = ua ] && v=$((v * 1000))
    printf '%s\n' "$v" >"$1/force_val" 2>/dev/null
}

sd_uf_active_bit() {
    sd_read1 "$1/force_active" || return 1
    [ "$_sd_rv" = 1 ]
}

# 输入侧电压 mV。拔线读 0、刚插上还没协商，都返回 1。
sd_uf_vusb() {
    local p v
    for p in "$SD_OPLUS_USB/voltage_now" "$SD_PS/usb/voltage_now"; do
        [ -e "$p" ] || continue
        sd_read1 "$p" || continue
        sd_uv_norm "$_sd_rv" || continue
        v=$((_sd_rv / 1000))
        [ "$v" -ge 4000 ] && { _sd_uf_vusb_mv=$v; return 0; }
    done
    return 1
}

# 电池电压 mV（单芯口径）。
sd_uf_batt_mv() {
    local p v
    for p in "$SD_PS/battery/voltage_now" "$SD_PS/bms/voltage_now"; do
        [ -e "$p" ] || continue
        sd_read1 "$p" || continue
        sd_uv_norm "$_sd_rv" || continue
        v=$((_sd_rv / 1000))
        # 双电芯机型报的是整包电压（7~9V）：换算成单芯，否则会被 2500~5000 的窗口整条拒掉，
        # 接管后永远不调流。
        if [ "$v" -gt 5000 ] && [ "$v" -le 10000 ]; then
            sd_cells_resolve
            [ "$_sd_rv" = 2 ] && v=$((v / 2))
        fi
        [ "$v" -ge 2500 ] && [ "$v" -le 5000 ] && { _sd_uf_mv=$v; return 0; }
    done
    return 1
}

# 比例步进：离目标越远动得越多，贴住目标不动。
# 端电压 = OCV + I×R，双芯串联 R 约 50mΩ：6A 时 IR 抬升能到 300mV。
# 所以「超目标」必须快降（-1mV 约 -10mA，单拍最多 -3000），慢降追不上电压上涨——
# 3.2.43 就是每拍只降几十 mA，5 分钟被顶到 4578mV 触发红线，撤票后 8W 锁死到拔线。
sd_uf_next() {
    local ma="$1" mv="$2" tgt err raw
    tgt=$(sd_uf_mv)
    err=$((tgt - mv))
    # 死区收窄到 ±50：±80 会让端电压 4.48V 还按兵不动，而 6A 下每拍还能再涨几十 mV
    if [ "$err" -le 50 ] && [ "$err" -ge -50 ]; then _sd_uf_next=$ma; return 0; fi
    if [ "$err" -lt 0 ]; then
        raw=$((err * 10))
        [ "$raw" -lt -3000 ] && raw=-3000
    else
        # 升流保持温和：宁可慢一点，也别自己把电压顶上去
        raw=$((err / 4))
        [ "$raw" -gt 200 ] && raw=200
    fi
    raw=$((ma + raw))
    [ "$raw" -lt 800 ] && raw=800
    [ "$raw" -gt 6000 ] && raw=6000
    _sd_uf_next=$raw
    return 0
}

# 握手慢的机型票值会先给 0 或几百 mA：这里只退避一段时间再试，不写死「本机不可用」。
# 幅度分开：票值 0 只是没协商完，等 20 秒就够；节点打不开才是真异常，退 2 分钟。
sd_uf_soft() {
    printf '%s %s\n' "$(qc_up)" "${1:-120}" >"$SD_UF_SOFT" 2>/dev/null
}
sd_uf_soft_ok() {
    local t w now
    [ -f "$SD_UF_SOFT" ] || return 0
    read -r t w <"$SD_UF_SOFT" 2>/dev/null
    case "$t" in ''|*[!0-9]*) return 0 ;; esac
    case "$w" in ''|*[!0-9]*) w=120 ;; esac
    now=$(qc_up)
    case "$now" in ''|*[!0-9]*) return 0 ;; esac
    # now < t 说明这个文件是上一次开机写的（uptime 归零），直接作废。
    # 否则 now-t 是负数，「够了」永远不成立，重启后能卡上几小时。
    if [ "$now" -lt "$t" ]; then
        rm -f "$SD_UF_SOFT" 2>/dev/null
        return 0
    fi
    [ $((now - t)) -ge "$w" ] && return 0
    return 1
}

# 熔断后冷却，默认 5 分钟：避免在温度边界上反复接管。
# 系统收回票权这种「不是我们判断错、只是被抢了一下」的场景传更短的值。
sd_uf_cool() {
    printf '%s %s\n' "$(qc_up)" "${1:-300}" >"$SD_UF_COOL" 2>/dev/null
}
sd_uf_cool_ok() {
    local t w now
    [ -f "$SD_UF_COOL" ] || return 0
    read -r t w <"$SD_UF_COOL" 2>/dev/null
    case "$t" in ''|*[!0-9]*) return 0 ;; esac
    case "$w" in ''|*[!0-9]*) w=300 ;; esac
    now=$(qc_up)
    case "$now" in ''|*[!0-9]*) return 0 ;; esac
    if [ "$now" -lt "$t" ]; then
        rm -f "$SD_UF_COOL" 2>/dev/null
        return 0
    fi
    [ $((now - t)) -ge "$w" ] && return 0
    return 1
}

sd_uf_release() {
    local p orig start v now=0
    [ -f "$SD_UF_LEASE" ] || { _sd_uf_on=0; return 0; }
    read -r p orig start <"$SD_UF_LEASE" 2>/dev/null
    # 旧格式只有两个字段：那时的第二字段既当原值又当起点，退回旧语义
    case "$start" in ''|*[!0-9]*) start=$orig ;; esac
    if sd_uf_locate "${p:-ufcs}"; then
        # 先读当前值再关 active：关掉之后多数驱动会把 force_val 归 0，
        # 那时再读到的 0 永远不等于原值，「写回原值」这一步就静默跳过了。
        sd_uf_read "$_sd_uf_d" && now=$_sd_uf_val
        printf '0\n' >"$_sd_uf_d/force_active" 2>/dev/null
        case "$orig" in
            ''|*[!0-9]*) ;;
            *)
                v=$orig
                [ "$_sd_uf_u" = ua ] && v=$((orig * 1000))
                # 原值是 0（接管前本来就没人强制）也必须写回去：留着模块抬上去的值，
                # 下次接管读到 ≥800 会把它当成系统额度，绕过「额度够就不接管」的判断。
                [ "$now" != "$orig" ] && printf '%s\n' "$v" >"$_sd_uf_d/force_val" 2>/dev/null
                ;;
        esac
    fi
    rm -f "$SD_UF_LEASE" "$SD_UF_STATE" 2>/dev/null
    _sd_uf_on=0; _sd_uf_ma=0; _sd_uf_miss=0
    _sd_uf_revive=0; _sd_uf_pmiss=0; _sd_uf_stmiss=0
    [ -n "${1:-}" ] && sd_info charge "UFCS 交还：$1"
    return 0
}

# 票值为 0 只是「节点在、额度没协商出来」，不是故障；10 分钟记一次就够
sd_uf_note_soft() {
    local msg="$1" old now w
    old=0
    read -r old w <"$SD_UF_SOFT" 2>/dev/null
    now=$(qc_up)
    case "$old" in ''|*[!0-9]*) old=0 ;; esac
    case "$now" in ''|*[!0-9]*) now=0 ;; esac
    [ "$now" -gt 0 ] && [ $((now - old)) -lt 600 ] && return 0
    sd_info charge "$msg"
}

sd_uf_engage() {
    local p="$1" orig=0 start=0
    sd_uf_locate "$p" || return 1
    [ -w "$_sd_uf_d/force_val" ] || return 1
    # 拔线或刚插上还没协商出 5V：此刻票值必然是 0，不能当成「额度太小」去记一次退避，
    # 否则插上后要白等一整轮才允许接管，中间只能跑最低档。
    sd_uf_vusb || return 1
    # 高电量不接管：原厂在这个区间本来就收流，接管只会把电流压得更低
    # （71% 实测：接管后 3.9W，不接管 15.9W）。70% 以上接管没有收益，只有副作用。
    if sd_ps_attr_v capacity; then
        case "$_sd_rv" in
            ''|*[!0-9]*) ;;
            *) [ "$_sd_rv" -ge 70 ] && return 0 ;;
        esac
    fi
    # 票值读不出来就不接管：拿不到系统当前允许值，任何猜测都可能把电流压到 1A 以下
    if ! sd_uf_read "$_sd_uf_d"; then
        sd_uf_note_soft "UFCS 票值读不到，暂不接管（2 分钟后重试）"
        sd_uf_soft 120
        return 1
    fi
    orig=$_sd_uf_val
    start=$orig
    if [ "$orig" -lt 800 ]; then
        # force_val=0 是"无人强制"的常态，不等于系统额度为 0；真实额度在
        # status 的 effective 行。拿它当起点，否则这台机永远卡在门外不接管。
        if sd_uf_effective "$_sd_uf_d" && [ "$_sd_uf_eff" -ge 800 ]; then
            # 额度本来就够（≥3000）说明系统愿意给，别插手：原厂会按电量、温度合理收流，
            # 模块强行拉满只会把电压顶到红线，或者把电流压得比原厂还低
            # （71% 实测：接管后 3.9W，不接管 15.9W）。只有额度被 voter 压到 3000
            # 以下时，接管才有意义——那正是「系统不让充」的场景。
            if [ "$_sd_uf_eff" -ge 3000 ]; then
                sd_uf_note_soft "UFCS 额度 ${_sd_uf_eff}mA 由系统自管，不接管"
                sd_uf_soft 300
                return 1
            fi
            start=$_sd_uf_eff
            [ "$start" -gt 6000 ] && start=6000   # 与 sd_uf_next 上限对齐，首拍不过冲
        else
            sd_uf_note_soft "UFCS 票值 ${orig}mA、effective 均过小，暂不接管（20 秒后重试）"
            sd_uf_soft 20
            return 1
        fi
    fi
    _sd_uf_ma=$start
    # 租约记三字段：路径、接管前的真实值、起点。
    # 原值必须单独存——接管前 force_val 可能就是 0，若把 effective 当原值写进租约，
    # 交还时会往强制槽里留下一个几百上千的残值，下次接管读到它 ≥800 就绕过
    # 「额度够就不接管」的判断，等于规则只在每次开机第一次有效。
    printf '%s %s %s\n' "$p" "$orig" "$start" >"$SD_UF_LEASE" 2>/dev/null
    if ! sd_uf_put "$_sd_uf_d" "$_sd_uf_ma"; then
        rm -f "$SD_UF_LEASE" 2>/dev/null
        printf '1\n' >"$SD_UF_HOLD" 2>/dev/null
        sd_warn charge "UFCS 节点写不进，本次开机不再尝试"
        return 1
    fi
    # 回读校验：内核可能按自己的单位解读或直接吞掉，票值变小就先撤
    if ! sd_uf_read "$_sd_uf_d" || [ "$_sd_uf_val" -lt $((_sd_uf_ma * 9 / 10)) ]; then
        printf '0\n' >"$_sd_uf_d/force_active" 2>/dev/null
        sd_uf_put "$_sd_uf_d" "$orig"
        rm -f "$SD_UF_LEASE" 2>/dev/null
        printf '1\n' >"$SD_UF_HOLD" 2>/dev/null
        sd_uf_cool
        sd_warn charge "UFCS 票值未被接受（写 ${_sd_uf_ma}mA），已撤销"
        return 1
    fi
    printf '1\n' >"$_sd_uf_d/force_active" 2>/dev/null
    _sd_uf_on=1
    # UFCS 一接管，亮屏 FCC 必须立刻放手：两套限流同时压电流会互相拉扯，
    # 而下一次 sd_scr_tick 最长要等一个 tick（默认 15 秒）。
    if [ -f "$SD_SCR_ORIG" ]; then
        sd_scr_release
        sd_dbg charge "UFCS 接管后释放亮屏 FCC"
    fi
    _sd_uf_miss=0
    _sd_uf_revive=0
    _sd_uf_pmiss=0
    _sd_uf_stmiss=0
    rm -f "$SD_UF_SOFT" 2>/dev/null
    printf '%s %s %s\n' "$p" "$_sd_uf_ma" "$(sd_uf_mv)" >"$SD_UF_STATE" 2>/dev/null
    sd_info charge "UFCS 接管：协议=$p 起点=${_sd_uf_ma}mA 目标=$(sd_uf_mv)mV"
    return 0
}

# 是否真的在充：status 节点比电流慢半拍，插电头两秒还挂着 Discharging，
# 只看 status 会把这半拍判成「没充」，接管要白等几秒。
sd_uf_charging() {
    local i
    sd_batt_status_v
    case "$_sd_rv" in Charging|Full) return 0 ;; esac
    sd_chg_current_v && i=$_sd_rv || return 1
    case "$i" in ''|*[!0-9-]*) return 1 ;; esac
    [ "$i" -le -300000 ] && return 0
    return 1
}

# 一拍：先看要不要交还，再看要不要接管，最后才调电流
sd_uf_tick() {
    local p rv _sd_uf_warn

    # 电压红线锁存期间不再接管：撤票后马上重夺，等于红线没拉
    [ -f "$SD_RUN/ovp.hold" ] && return 0

    sd_proto_forget
    sd_proto_resolve
    p=$_sd_proto

    if [ -f "$SD_UF_LEASE" ]; then
        case "$p" in
            ufcs|pps) _sd_uf_pmiss=0 ;;
            *)
                # 切应用、亮屏重协商时协议判定会抖一两拍。抖完还回到 ufcs/pps 就继续守着，
                # 别把已经拿到的票当场扔了——扔了就得重新握手，功率掉下去要好几秒才爬回来。
                _sd_uf_pmiss=$(( ${_sd_uf_pmiss:-0} + 1 ))
                [ "$_sd_uf_pmiss" -lt 4 ] && return 0
                sd_uf_release "协议转为 $p"
                return 0 ;;
        esac
        _sd_uf_on=1
        if ! sd_uf_charging; then
            _sd_uf_stmiss=$(( ${_sd_uf_stmiss:-0} + 1 ))
            [ "$_sd_uf_stmiss" -ge 3 ] && { sd_uf_release "不在充电"; return 0; }
            return 0
        fi
        _sd_uf_stmiss=0
        sd_batt_real_v && rv=$_sd_rv
        _sd_uf_t=$(sd_uf_tmax)
        if [ "$_sd_uf_t" -gt 0 ] && [ -n "$rv" ] && [ "$rv" -ge "$_sd_uf_t" ]; then
            sd_uf_release "电池 ${rv}℃"
            sd_uf_cool
            return 0
        fi
        sd_uf_locate "$p" || { sd_uf_release "节点消失"; return 0; }
        if [ -e "$_sd_uf_d/force_active" ] && ! sd_uf_active_bit "$_sd_uf_d"; then
            # 切应用时系统会把票权收回去再还，连丢三拍才算一次「真收回」。
            # 真收回了也只说明被抢了一下，先重夺；连续四轮（约 24 秒）都抢不回才交还，
            # 交还后只退避 60 秒——退避 5 分钟等于切一次应用就废掉一轮快充。
            _sd_uf_miss=$(( ${_sd_uf_miss:-0} + 1 ))
            printf '1\n' >"$_sd_uf_d/force_active" 2>/dev/null
            if [ "$_sd_uf_miss" -ge 3 ]; then
                _sd_uf_miss=0
                _sd_uf_revive=$(( ${_sd_uf_revive:-0} + 1 ))
                if [ "$_sd_uf_revive" -ge 4 ]; then
                    _sd_uf_revive=0
                    sd_uf_release "系统连续收回票权"
                    sd_uf_cool 60
                    return 0
                fi
                sd_info charge "票权被系统收回，重夺第 ${_sd_uf_revive} 次"
            fi
        else
            _sd_uf_miss=0
            _sd_uf_revive=0
        fi
        sd_uf_batt_mv || return 0
        # 逼近红线就别再指望 P 控制慢慢追：票值直接压到 1500，让 IR 抬升立刻消失。
        # 真到硬线附近主动交还（带冷却、不写 ovp.hold），比 OVP 锁存到拔线温和得多。
        _sd_clamp "${_st_ovp_mv:-4575}" 4300 4650 4575; _sd_uf_warn=$_sd_rv
        if [ "$_sd_uf_mv" -ge $((_sd_uf_warn - 35)) ]; then
            sd_uf_release "端电压 ${_sd_uf_mv}mV 逼近红线"
            sd_uf_cool 60
            return 0
        fi
        if [ "$_sd_uf_mv" -ge $(( $(sd_uf_mv) + 120 )) ] && [ "$_sd_uf_ma" -gt 1500 ]; then
            _sd_uf_ma=1500
            if sd_uf_put "$_sd_uf_d" "$_sd_uf_ma"; then
                printf '%s %s %s\n' "$p" "$_sd_uf_ma" "$_sd_uf_mv" >"$SD_UF_STATE" 2>/dev/null
                sd_info charge "UFCS 逼近红线：端电压 ${_sd_uf_mv}mV，票值压到 1500mA"
                return 0
            fi
            sd_uf_release "票值写不进"
            return 1
        fi
        # 还在恒流段就守住票值：仲裁把 force_val 改小、或驱动自己回写，功率都会悄悄掉档
        if [ "$_sd_uf_mv" -lt $(( $(sd_uf_mv) - 80 )) ] &&
           sd_uf_read "$_sd_uf_d" && [ "$_sd_uf_val" -lt "$_sd_uf_ma" ]; then
            sd_uf_put "$_sd_uf_d" "$_sd_uf_ma"
        fi
        sd_uf_next "$_sd_uf_ma" "$_sd_uf_mv"
        [ "$_sd_uf_next" = "$_sd_uf_ma" ] && return 0
        _sd_uf_ma=$_sd_uf_next
        sd_uf_put "$_sd_uf_d" "$_sd_uf_ma" || { sd_uf_release "票值写不进"; return 1; }
        printf '%s %s %s\n' "$p" "$_sd_uf_ma" "$_sd_uf_mv" >"$SD_UF_STATE" 2>/dev/null
        return 0
    fi

    sd_uf_auto || return 0
    [ -f "$SD_UF_HOLD" ] && return 0
    case "$p" in ufcs|pps) ;; *) return 0 ;; esac
    # 只在亮屏接管：息屏系统本来就给满，插一脚反而提前收流
    [ "${_sd_screen_on:-1}" = 1 ] || return 0
    sd_uf_charging || return 0
    sd_batt_real_v && rv=$_sd_rv
    _sd_uf_t=$(sd_uf_tmax)
    [ "$_sd_uf_t" -gt 0 ] && [ -n "$rv" ] && [ "$rv" -ge "$_sd_uf_t" ] && return 0
    sd_uf_cool_ok || return 0
    sd_uf_soft_ok || return 0
    sd_uf_engage "$p"
}

# 开机复位：上次崩在接管中途时先撤票，再允许一切重来
sd_uf_recover() {
    rm -f "$SD_UF_HOLD" 2>/dev/null
    # 退避/冷却按 uptime 记，跨开机没有意义（见 sd_uf_soft_ok）
    rm -f "$SD_UF_SOFT" "$SD_UF_COOL" 2>/dev/null
    [ -f "$SD_UF_LEASE" ] && sd_uf_release "启动自检"
    return 0
}

sd_uf_state() { [ -f "$SD_UF_LEASE" ] && printf on || printf off; }

# 供 check / 面板用的一句话
sd_uf_line() {
    local p ma mv
    if [ -s "$SD_UF_STATE" ]; then
        read -r p ma mv <"$SD_UF_STATE" 2>/dev/null
        case "$ma" in ''|*[!0-9]*) ma=0 ;; esac
        printf '%s 接管中 %smA' "${p:-?}" "$ma"
        return 0
    fi
    [ "${_st_ufcs_auto:-1}" = 0 ] && { printf '已停用（action.sh ufcs on 可恢复）'; return 0; }
    [ -f "$SD_UF_HOLD" ] && { printf '本机节点不可写'; return 0; }
    printf '待协议'
}
