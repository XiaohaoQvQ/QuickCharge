#!/system/bin/sh

_sd_now() {
    local t
    t=$(date +%s 2>/dev/null)
    case "$t" in ''|*[!0-9]*) t=0 ;; esac
    printf '%s' "$t"
}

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
    mode=${_st_cells_mode:-auto}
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
    if [ "$#" -ge 3 ]; then pv=$3; else sd_ps_attr_v voltage_now && pv=$_sd_rv; fi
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

sd_power_median() {
    local raw="$1" code="$2" now t c v tmp a='' b='' d='' e='' sorted='' out n=0 i inserted
    _sd_rv=""
    case "${raw#-}" in ''|*[!0-9]*) return 1 ;; esac
    now=$(_sd_now)
    if [ -f "$SD_PWR_HIST" ]; then
        while read -r t c v; do
            [ "$c" = "$code" ] || continue
            case "$t" in ''|*[!0-9]*) continue ;; esac
            case "${v#-}" in ''|*[!0-9]*) continue ;; esac
            [ "$t" -le "$now" ] && [ "$t" -ge $((now-60)) ] || continue
            a=$b; b=$d; d=$e; e="$t $code $v"
        done <"$SD_PWR_HIST"
    fi
    tmp="$SD_RUN/power.tmp.$$"
    {
        for i in "$a" "$b" "$d" "$e" "$now $code $raw"; do
            [ -n "$i" ] || continue
            printf '%s\n' "$i" || return 1
            v=${i##* }; out=''; inserted=0
            for t in $sorted; do
                if [ "$inserted" = 0 ] && [ "$v" -lt "$t" ]; then out="$out $v"; inserted=1; fi
                out="$out $t"
            done
            [ "$inserted" = 1 ] || out="$out $v"
            sorted=$out; n=$((n+1))
        done
    } >"$tmp" || return 1
    mv -f "$tmp" "$SD_PWR_HIST" || { rm -f "$tmp"; return 1; }
    set -- $sorted
    case "$n" in 5) _sd_rv=$3 ;; 3|4) _sd_rv=$2 ;; *) _sd_rv=$raw ;; esac
    return 0
}

sd_plat_resolve() {
    _sd_plat_probe
    # 平台从 other 认对之后，候选表要重算。
    [ -n "$_sd_curr_nodes" ] || return 0
    [ "$_sd_plat" = other ] && return 0
    case "$_sd_curr_plat" in
        other|"")
            _sd_curr_nodes=""; _sd_curr_plat=""
            # 重建成功不留痕的话，日志里和「压根没重建」长得一模一样，现场没法判断这次修复到底跑起来没有。
            sd_info charge "平台已认对（$_sd_plat ${_sd_plat_why:-}），候选表按新平台重算" ;;
    esac
    return 0
}

_sd_plat_probe() {
    # 认出 mtk/qcom 就定死；other 多半是启动早期 getprop 还没就绪，不缓存。
    case "$_sd_plat" in mtk|qcom) return 0 ;; esac
    # 预算按「时间窗」不按「调用次数」：_sd_curr_prepare 一轮可能被调多次（sd_scr_fcc_node 每轮都调），按次数算 8 次在一个 tick 内就烧完。
    local _now
    _now=$(date +%s 2>/dev/null)
    case "$_now" in ''|*[!0-9]*) _now=0 ;; esac
    [ -n "${_sd_plat_t0:-}" ] || _sd_plat_t0=$_now
    [ "$_now" -gt 0 ] && [ $((_now - ${_sd_plat_t0:-0})) -ge 300 ] && return 0
    [ "${_sd_plat_try:-0}" -ge 400 ] && return 0
    _sd_plat_try=$(( ${_sd_plat_try:-0} + 1 ))
    local bp sm hw hwline
    bp=$(getprop ro.board.platform 2>/dev/null)
    sm=$(getprop ro.soc.manufacturer 2>/dev/null)
    hw=$(getprop ro.hardware 2>/dev/null)
    case "$sm" in
        *[Mm]edia[Tt]ek*|*MTK*) _sd_plat=mtk; _sd_plat_why="${bp:-$sm}"; return 0 ;;
        *[Qq]ualcomm*)          _sd_plat=qcom; _sd_plat_why="${bp:-$sm}"; return 0 ;;
    esac
    case "$bp$hw" in
        *mt[0-9][0-9][0-9][0-9]*|*MT[0-9][0-9][0-9][0-9]*|*MTK*)
            _sd_plat=mtk
            _sd_plat_why="${bp:-$hw}" ;;
        *qcom*|*sm[0-9][0-9][0-9][0-9]*|*SM[0-9][0-9][0-9][0-9]*|*msm[0-9]*|*MSM[0-9]*|*kona*|*taro*|*kalama*|*crow*|*pineapple*|*canoe*|sun*)
            _sd_plat=qcom
            _sd_plat_why="${bp:-$hw}" ;;
        *)
            hwline=""
            hwline=$(grep -m1 -i '^Hardware' /proc/cpuinfo 2>/dev/null)
            case "$hwline" in
                *MT[0-9]*|*[Mm]edia[Tt]ek*)
                    _sd_plat=mtk; _sd_plat_why="cpuinfo:${hwline#*: }" ;;
                *[Qq]ualcomm*)
                    _sd_plat=qcom; _sd_plat_why="cpuinfo:${hwline#*: }" ;;
                *)
                    _sd_plat=other
                    _sd_plat_why="${bp:-${sm:-未知}}" ;;
            esac ;;
    esac
    [ -n "$_sd_plat_why" ] || _sd_plat_why="未知"
    return 0
}

sd_ps_attr_v() {
    local a="$1" p v
    for p in $_sd_ps_nodes; do
        sd_read1 "$SD_PS/$p/$a" || continue
        v=$_sd_rv
        _sd_rv=$v
        return 0
    done
    return 1
}

sd_batt_status_v() {
    sd_ps_attr_v status || _sd_rv=Unknown
    return 0
}

sd_chg_current_v() {
    local v abs babs=0 best=0 have=0 path
    [ "${1:-}" = sampled ] || sd_bcc_parse
    if [ "$_sd_cell_ok" = 1 ] && [ -n "$_sd_cell_ma" ]; then
        best=$((_sd_cell_ma * 1000))
        case "$best" in ''|*[!0-9-]*) best=0 ;; esac
        have=1
        babs=$best; [ "$babs" -lt 0 ] && babs=$((-babs))
        # 绝对值 ≥50mA 才认 bcc 的第 9 段；有的机型这一段不是总电流，读出来就是 -1~-5mA 这种噪声，会盖掉真实值。
        [ "$babs" -ge 50000 ] && [ "$babs" -lt 15000000 ] && { _sd_rv=$best; return 0; }
    fi
    for v in current_now bms/current_now battery/current_avg; do
        case "$v" in
            current_now)
                path="$SD_PS/battery/current_now"
                sd_ps_attr_v current_now || sd_read1 "$path" || continue
                ;;
            *)
                path="$SD_PS/$v"
                sd_read1 "$path" || continue
                ;;
        esac
        v=$_sd_rv
        case "$v" in ''|*[!0-9-]*) continue ;; esac
        # 单位归一在这里做：有的机型 current_now 报 mA，有的报 µA。
        abs=$v; [ "$abs" -lt 0 ] && abs=$((-abs))
        sd_i_norm "$path" "$abs" && abs=$_sd_rv
        [ "$abs" -eq 0 ] && continue
        [ "$abs" -ge 15000000 ] && continue
        have=1
        if [ "$best" -eq 0 ] || [ "$abs" -gt "$babs" ]; then
            if [ "$v" -lt 0 ]; then best=$((-abs)); else best=$abs; fi
            babs=$abs
        fi
    done
    [ "$have" = 1 ] && { _sd_rv=$best; return 0; }
    return 1
}

sd_power_json() {
    local c mv w st cap t ma src=ps cells=1 babs scale
    local v0 v1 bv pv ma_raw="" w_raw="" pw_code=0

    st=""
    sd_ps_attr_v status && st=$_sd_rv
    cap=""
    sd_ps_attr_v capacity && cap=$_sd_rv
    t=""
    sd_batt_temp_v && t=$_sd_rv

    sd_bcc_parse
    src=ps
    # BCC 第 9 段可能是噪声（-1~-5mA），与日志同一口径：≥50mA 才认。
    if [ "$_sd_cell_ok" = 1 ] && [ -n "$_sd_cell_ma" ]; then
        babs=$_sd_cell_ma; [ "$babs" -lt 0 ] && babs=$((-babs))
        [ "$babs" -ge 50 ] && src=bcc
    fi
    if [ "$src" = bcc ]; then
        v0=$_sd_cell_v0
        v1=$_sd_cell_v1
        c=$_sd_cell_ma
        sd_cells_resolve "$v0" "$v1"
        cells=$_sd_rv
        if [ "$cells" = 2 ]; then
            if [ "$v1" -ge 2500 ] && [ "$v1" -le 5000 ]; then
                mv=$((v0 + v1))
            else
                mv=$((v0 * 2))
            fi
        else
            mv=$v0
        fi
    else
        c=""
        vv=""
        sd_ps_attr_v voltage_now && vv=$_sd_rv
        case "$vv" in ''|*[!0-9]*) vv="" ;; esac
        if [ -n "$vv" ]; then
            [ "$vv" -ge 100000 ] && vv=$((vv / 1000))
            mv=$vv
        fi
    fi

    if [ "$src" = ps ]; then
        sd_cells_resolve "" "" "$mv"
        cells=$_sd_rv
        if [ -n "$mv" ]; then
            sd_volt_pack "$mv" "$cells"
            mv=$_sd_rv
        else
            for pv in "$SD_PS/bms/voltage_now" "$SD_PS/mtk-gauge/voltage_now"; do
                sd_read1 "$pv" || continue
                bv=$_sd_rv
                case "$bv" in ''|*[!0-9]*) continue ;; esac
                [ "$bv" -ge 100000 ] && bv=$((bv / 1000))
                [ "$bv" -ge 3000 ] && [ "$bv" -le 9600 ] && { mv=$bv; break; }
            done
        fi
    fi

    # 电流统一走 sd_chg_current_v：单位归一与「绝对值最大者胜」都在那里，
    # 面板不再自带一套 >=10000 就除 1000 的阈值（9999 与 10000 会差 1000 倍）。
    if [ "$src" = ps ] && sd_chg_current_v sampled; then
        c=$((_sd_rv / 1000))
    fi

    if [ -n "$c" ]; then
        case "$st" in
            Not\ charging|*Discharging*) [ "$c" -gt 0 ] && c=$((-c)) ;;
            *Charging*|Full)             [ "$c" -lt 0 ] && c=$((-c)) ;;
        esac
        _sd_clamp "${_st_power_scale:-100}" 50 200 100; scale=$_sd_rv
        [ "$scale" -ne 100 ] && c=$((c * scale / 100))
        ma=$c
        ma_raw=$c
        # 充电记 1、其余记 0：插拔那一刻两组样本不能混着算中值
        case "$st" in *Charging*|Full) pw_code=1 ;; *) pw_code=0 ;; esac
        sd_power_median "$ma" "$pw_code" && ma=$_sd_rv
    fi

    w=""
    if [ -n "$ma" ] && [ -n "$mv" ]; then
        local aa=${ma#-} cc=${ma_raw#-} ab="" cb=""
        if [ "$aa" -le 40000 ] && [ "$cc" -le 40000 ] && [ "$mv" -le 20000 ]; then
            ab=$((aa*mv)); cb=$((cc*mv))
        fi
        if [ -n "$ab" ] && [ $((ab%10000)) -ne 5000 ] && [ $((cb%10000)) -ne 5000 ]; then
            ab=$(((ab+5000)/10000)); cb=$(((cb+5000)/10000))
            w="$((ab/100)).$((ab/10%10))$((ab%10))"
            w_raw="$((cb/100)).$((cb/10%10))$((cb%10))"
        else
        w=$(awk -v a="$ma" -v b="$mv" -v c="$ma_raw" 'BEGIN {printf "%.2f:%.2f",(a<0?-a:a)*b/1000000,(c<0?-c:c)*b/1000000}')
        w_raw=${w#*:}; w=${w%:*}
        fi
    fi

    case "$t" in ''|*[!0-9]*) t="" ;; esac
    [ -n "$t" ] && { [ "$t" -ge 1 ] && [ "$t" -le 120 ] || t=""; }

    case "$cap" in ''|*[!0-9]*) cap="" ;; esac
    case "$st" in *\"*|*\\*) st="" ;; esac

    # 缓存只用于界面标签；未知平台短暂缓存，启动后可重新探测。
    local cached_plat='' stamp=0 up
    _sd_uptime; up=$_sd_rv
    if [ -f "$SD_RUN/power.plat" ]; then read -r cached_plat stamp <"$SD_RUN/power.plat" || :; fi
    case "$stamp" in ''|*[!0-9]*) stamp=0 ;; esac
    case "$cached_plat" in
        mtk|qcom) _sd_plat=$cached_plat ;;
        other) if [ "$up" -gt 0 ] && [ "$up" -ge "$stamp" ] && [ $((up-stamp)) -lt 60 ]; then _sd_plat=other; fi ;;
    esac
    if [ -z "$_sd_plat" ]; then
        sd_plat_resolve
        printf '%s %s\n' "$_sd_plat" "$up" >"$SD_RUN/power.plat" 2>/dev/null
    fi

    # 不再输出 protocol：面板 2.9.67 起就不显示，"未接充电器"由 status 判断。
    printf '{"ma":%s,"mv":%s,"w":%s,"wr":%s,"status":"%s","cap":%s,"temp":%s,"cells":%s,"cells_src":"%s","src":"%s","plat":"%s"}\n' \
        "${ma:-null}" "${mv:-null}" "${w:-null}" "${w_raw:-null}" "${st:-Unknown}" "${cap:-null}" "${t:-null}" \
        "$cells" "${_sd_cell_src:-default}" "$src" "$_sd_plat"
}
