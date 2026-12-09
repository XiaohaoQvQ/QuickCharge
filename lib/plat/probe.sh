#!/system/bin/sh
# 平台与协议探测

sd_check() {
    local n=0 ok=0 emul="" sh="" cfg=0 cur="" cells=1 why="" grade="" note=""
    local temp_ok=0 sname="" e z t pt pr ncur=0 raw="" nrm="" u=""

    printf '== Quick Charge 适配检查 ==\n'
    printf '模块: v%s · %s / Android %s\n' \
        "$(sd_prop_get version)" \
        "$(getprop ro.soc.model 2>/dev/null || echo '?')" \
        "$(getprop ro.build.version.release 2>/dev/null || echo '?')"

    _sd_scanned=0
    sd_zone_scan
    for e in $_sd_zones; do
        z=${e%%:*}
        n=$((n + 1))
        if _sd_temp_readable "$z"; then
            ok=$((ok + 1))
            if [ -z "$emul" ] && [ -e "$z/emul_temp" ]; then emul=$z; fi
        fi
    done
    if sd_pick_batt_zone_v; then
        sname=${_sd_rv##*/}
    elif sd_batt_temp_v; then
        sname="battery(ps)"
    else
        sd_pick_sentinel_v && sname=${_sd_rv##*/}
    fi
    [ -e "$SD_SHELL_TEMP" ] && sh=yes

    cfg=$(find "$SD_OVERRIDES" -type f 2>/dev/null | wc -l | tr -d ' ')
    [ -n "$cfg" ] || cfg=0
    cur=$(sd_curr_nodes 2>/dev/null)
    [ -n "$cur" ] && ncur=$(printf '%s\n' "$cur" | grep -c .)

    sd_bcc_parse
    if [ "$_sd_cell_ok" = 1 ]; then
        sd_cells_resolve "$_sd_cell_v0" "$_sd_cell_v1"
    else
        sd_cells_resolve
    fi
    cells=$_sd_rv
    case "$_sd_cell_src" in
        aging)  why="aging 直报" ;;
        bcc)    why="bcc 电压推算" ;;
        volt)   why="整包电压" ;;
        manual) why="手动指定" ;;
        *)      why="无依据，按单芯" ;;
    esac

    [ -n "$emul" ] && temp_ok=1
    [ "$sh" = yes ] && temp_ok=1

    if [ "$ok" -eq 0 ]; then
        printf '[--] 温区     %s 个 · 一个都读不到\n' "$n"
        z=$(printf '%s' "$_sd_zones" | awk '{print $1}')
        z=${z%%:*}
        if [ -n "$z" ]; then
            printf '     首个温区 %s · type=%s\n' "${z##*/}" \
                "$(tr -d '\r\n' <"$z/type" 2>/dev/null)"
            printf '     temp 原始: %s\n' \
                "$(od -An -c "$z/temp" 2>/dev/null | head -1 | tr -s ' ')"
        fi
    else
        printf '[ok] 温区     %s 个 · 可读 %s 个%s\n' "$n" "$ok" \
            "${sname:+ · 哨兵 $sname}"
    fi
    if [ -n "$emul" ]; then
        printf '[ok] 温度改写 emul_temp（%s）\n' "${emul##*/}"
    elif [ "$sh" = yes ]; then
        printf '[ok] 温度改写 %s\n' "$SD_SHELL_TEMP"
    else
        printf '[--] 温度改写 不可用（无 emul_temp，也无 shell-temp）\n'
    fi
    if [ "$cfg" -gt 0 ]; then
        printf '[ok] 配置改写 命中 %s 个\n' "$cfg"
    else
        printf '[--] 配置改写 未命中本机型的配置文件\n'
    fi
    if [ -n "$cur" ]; then
        printf '[ok] 限流     %s\n' "$(printf '%s\n' "$cur" | head -n 1)"
        [ "$ncur" -gt 1 ] && printf '             共 %s 个可写节点\n' "$ncur"
    else
        printf '[--] 限流     没找到可写的电流节点\n'
    fi
    case "$_sd_cell_src" in
        aging|bcc|manual) printf '[ok] 电芯     %s 芯 · %s\n' "$cells" "$why" ;;
        *)                printf '[--] 电芯     %s 芯 · %s\n' "$cells" "$why" ;;
    esac

    sd_plat_resolve
    sd_proto_resolve
    pt=$(sd_plat_text)
    pr=$(sd_proto_text)
    printf '[ok] 平台     %s · %s\n' "$pt" "$_sd_plat_why"
    case "$_sd_proto" in
        unknown|none) printf '[--] 协议     %s（%s）\n' "$pr" "$_sd_proto_why" ;;
        *)            printf '[ok] 协议     %s（%s）\n' "$pr" "$_sd_proto_why" ;;
    esac
    case "$_sd_proto" in
        ufcs|pps) printf '[ok] 提流     %s（检测到公有快充，自动接管）\n' "$(sd_uf_line)" ;;
        *)        printf '[--] 提流     %s（仅 UFCS / PPS 生效）\n' "$(sd_uf_line)" ;;
    esac

    # 输入侧三件套。排功率问题第一眼看这个：之前 check 只报协议不报电压，
    # 「9V 掉到 5V」这种关键事实只能翻日志才看得到。
    local iv="" ii="" im="" ib=""
    for e in "$SD_OPLUS_USB/voltage_now" "$SD_PS/usb/voltage_now"; do
        [ -e "$e" ] || continue
        sd_read1 "$e" || continue
        sd_uv_norm "$_sd_rv" && { iv=$_sd_rv; break; }
    done
    for e in "$SD_OPLUS_USB/current_now" "$SD_PS/usb/current_now"; do
        [ -e "$e" ] || continue
        sd_read1 "$e" || continue
        sd_i_norm "$e" "$_sd_rv" && { ii=$_sd_rv; break; }
    done
    for e in "$SD_PS/usb/current_max" "$SD_OPLUS_USB/current_max"; do
        [ -e "$e" ] || continue
        sd_read1 "$e" || continue
        sd_i_norm "$e" "$_sd_rv" && { im=$_sd_rv; break; }
    done
    case "$iv" in
        ''|*[!0-9]*) ;;
        *)
            if [ "$iv" -ge 10000000 ]; then ib="高压档"
            elif [ "$iv" -ge 7000000 ]; then ib="9V 档"
            elif [ "$iv" -ge 4000000 ]; then ib="5V 档"
            fi ;;
    esac
    if [ -n "$iv" ]; then
        printf '[ok] 输入     %sV' "$(awk -v v="$iv" 'BEGIN{printf "%.2f", v/1e6}' 2>/dev/null)"
        [ -n "$ii" ] && printf ' · %sA' "$(awk -v i="$ii" 'BEGIN{printf "%.2f", (i<0?-i:i)/1e6}' 2>/dev/null)"
        [ -n "$im" ] && printf ' · 上限 %sA' "$(awk -v i="$im" 'BEGIN{printf "%.2f", i/1e6}' 2>/dev/null)"
        [ -n "$ib" ] && printf '（%s）' "$ib"
        printf '\n'
    else
        printf '[--] 输入     读不到（usb 节点不报电压）\n'
    fi

    # 电芯电流的原始值与单位：真机上确认节点量纲就看这一行。
    for e in "$SD_PS/battery/current_now" "$SD_PS/bms/current_now" "$SD_OPLUS_CHG/bcc_current"; do
        [ -r "$e" ] || continue
        sd_read1 "$e" || continue
        raw=$_sd_rv
        sd_i_norm "$e" "$raw" && nrm=$_sd_rv || break
        case "$nrm" in ''|*[!0-9-]*) break ;; esac
        a=${nrm#-}; [ "$a" = "${raw#-}" ] && u=µA || u=mA
        printf '[ok] 电流     %s 原始 %s → %smA（按 %s）\n' "${e#*/class/}" "$raw" \
            "$(awk -v i="$nrm" 'BEGIN{printf "%.0f", i/1000}' 2>/dev/null)" "$u"
        break
    done

    if [ "$ok" -eq 0 ]; then
        grade=D; note="温区读不到，伪装没有依据"
    elif [ "$temp_ok" = 1 ] && [ "$cfg" -gt 0 ]; then
        grade=A; note="全功能可用"
    elif [ "$temp_ok" = 1 ]; then
        grade=B; note="仅运行时温度改写，本机型配置格式未适配"
    elif [ "$cfg" -gt 0 ]; then
        grade=C; note="仅配置文件改写，内核未开温度模拟"
    else
        grade=D; note="没有可用的改写路径"
    fi
    printf '结论: %s（%s）\n' "$note" "$grade"
    case "$_sd_plat:$_sd_proto" in
        mtk:vooc)
            printf '建议: MTK + 私有快充由内核 charger-manager 独立限温；模块不设温度墙，热量交给系统与硬件保护\n' ;;
        mtk:*)
            printf '建议: MTK 温度编码与命名都已归一；unlock 不生效时先确认 constant_charge_current_max\n' ;;
    esac
    return 0
}

sd_probe() {
    local z t v n=0 ok=0 p line pid s up r lim zn out md em a why zv pd
    printf '== Quick Charge probe ==\n'
    printf '模块: %s  %s\n' "$MODDIR" "v$(sd_prop_get version)"
    v=""; read -r v 2>/dev/null < /proc/self/attr/current
    printf 'SELinux: %s · %s\n' "${v:-未知}" "$(getenforce 2>/dev/null || echo '?')"
    if pid=$(sd_daemon_pid 2>/dev/null); then
        printf '守护: 运行中 pid=%s\n' "$pid"
    else
        printf '守护: 未运行\n'
    fi

    printf '\n== 温区 ==\n'
    _sd_zones_ready
    for z in $SD_ZONE_GLOB; do
        [ -d "$z" ] || continue
        n=$((n + 1))
        t=""; sd_read1 "$z/type" && t=$_sd_rv
        v=""; sd_read1 "$z/temp" && v=$_sd_rv
        if [ -n "$v" ]; then ok=$((ok + 1)); s=ok; else s=读不到; fi
        sd_zone_class "${t:-}"
        printf '  %-20s %-14s %-10s %-8s %s\n' "${z##*/}" "${t:-?}" "${v:--}" "$_sd_zc" "$s"
    done
    printf '  合计 %s 个，可读 %s 个\n' "$n" "$ok"
    if [ "$n" -eq 0 ]; then
        printf '  -> 没找到 %s，确认机型的温区路径\n' "$SD_ZONE_GLOB"
    elif [ "$ok" -eq 0 ]; then
        printf '  -> 温区存在但一个都读不到，多半是 SELinux 挡住了执行域\n'
    fi

    printf '\n== 电池节点 ==\n'
    for p in battery/temp battery/status battery/capacity mtk-battery/temp mtk-gauge/temp; do
        [ -e "$SD_PS/$p" ] || continue
        v=""; sd_read1 "$SD_PS/$p" && v=$_sd_rv
        printf '  %-18s %s\n' "$p" "${v:-读不到}"
    done
    for p in "$SD_PS/battery/uevent" "$SD_PS/bms/uevent"; do
        [ -f "$p" ] || continue
        while read -r line; do
            case "$line" in
                TEMP=*|STATUS=*|POWER_SUPPLY_TEMP=*)
                    printf '  %s: %s\n' "${p##*/}" "$line" ;;
            esac
        done <"$p"
    done
    if sd_batt_temp_v; then
        pd=$_sd_rv
        printf '  兜底读数: %s℃（温区全挂时用这个）\n' "$pd"
    else
        pd=""
        printf '  兜底读数: 无\n'
    fi
    if [ -n "$pd" ] && sd_pick_sentinel_v; then
        z=$_sd_rv
        if sd_sentinel_temp_v "$z"; then
            zv=$_sd_rv
            if [ "$zv" -lt 8 ] || [ "$zv" -gt 90 ]; then
                printf '  !! 温区 %s 报 %s℃（不在 8-90℃）→ 判定未初始化，改用电量计 %s℃\n' \
                    "${z##*/}" "$zv" "$pd"
            fi
        fi
    fi

    printf '\n== 平台 / 协议 ==\n'
    sd_plat_resolve
    sd_proto_resolve
    printf '  平台: %s（依据 %s）\n' "$(sd_plat_text)" "$_sd_plat_why"
    printf '  协议: %s（依据 %s）\n' "$(sd_proto_text)" "$_sd_proto_why"
    if [ -e "$SD_MTK_CMD/current_cmd" ]; then
        printf '  mtk_battery_cmd: 存在 · 开关接口（"0 0"/"0 1"），不能设电流，本模块不写\n'
    else
        printf '  mtk_battery_cmd: 无\n'
    fi
    if [ -d "$SD_VOTABLE" ]; then
        printf '  oplus-votable: 存在 · 仅 UFCS/PPS 有效，模块会写 force_val 提流\n'
    else
        printf '  oplus-votable: 无\n'
    fi

    printf '\n== oplus_chg ==\n'
    if [ -d "$SD_OPLUS_CHG" ]; then
        for p in chg_enable chg_current_max current_max batt_temp fastcharge_mode; do
            [ -e "$SD_OPLUS_CHG/$p" ] || continue
            v=""; sd_read1 "$SD_OPLUS_CHG/$p" && v=$_sd_rv
            printf '  %-16s %s\n' "$p" "${v:-—}"
        done
    else
        printf '  %s 不存在（非欧加真，或走通用 power_supply 路径）\n' "$SD_OPLUS_CHG"
    fi

    printf '\n== 电芯 ==\n'
    sd_bcc_parse
    printf '  bcc_parms: %s\n' "${_sd_cell_raw:-读不到}"
    [ "$_sd_cell_ok" = 1 ] && printf '  解析: v0=%smV v1=%smV 电流=%smA\n' \
        "$_sd_cell_v0" "$_sd_cell_v1" "$_sd_cell_ma"
    a=""; sd_read1 "$SD_OPLUS_CHG/aging_ffc_data" && a=$_sd_rv
    printf '  aging_ffc_data: %s\n' "${a:-读不到}"
    if [ "$_sd_cell_ok" = 1 ]; then
        sd_cells_resolve "$_sd_cell_v0" "$_sd_cell_v1"
    else
        sd_cells_resolve
    fi
    case "$_sd_cell_src" in
        aging)  why="aging_ffc_data 直报" ;;
        bcc)    why="bcc_parms 电压推算" ;;
        volt)   why="整包电压 >6V" ;;
        manual) why="手动 cells $(sd_state_get cells_mode auto)" ;;
        *)      why="无可用依据，按单芯" ;;
    esac
    printf '  判定: %s 芯（%s）\n' "$_sd_rv" "$why"

    printf '\n== 缓存 ==\n'
    v=""; read -r v 2>/dev/null <"$SD_RUN/sensor"
    printf '  run/sensor: %s\n' "${v:-无}"
    if sd_hb_age; then
        printf '  心跳: %s 秒前\n' "$_sd_rv"
    else
        printf '  心跳: 无\n'
    fi

    printf '\n== 决策 ==\n'
    em=-1
    read -r up r lim zn out md em 2>/dev/null <"$SD_RUN/sensor" && {
        case "$em" in 0|1) _sd_emul_ok=$em ;; esac
    }
    sd_shell_target >/dev/null
    printf '  目标=%s℃ 真实=%s 上限=%s 温区=%s 写入=%s\n' \
        "${_sd_last_out:-0}" "${_sd_last_cur:--}" "${_sd_last_lim:--}" \
        "${_sd_last_zone:--}" "$_sd_emul_ok"
    if [ "${_sd_last_out:-0}" = "0" ]; then
        printf '  -> 目标为 0 表示关闭模拟：要么读到温度失败，要么真实温度已到停止线\n'
    fi

    printf '\n== 状态 ==\n'
    sd_state_dump
}

_sd_st_loaded=0
_st_temp_mode=""
_st_off_manual=""
_st_shell_temp=""
_st_core_temp=""
_st_noncore_temp=""
_st_curve_offset=""
_st_log_level=""
_st_tick=""
_st_defrev=""
_st_hz=""
_st_hz_prev_peak=""
_st_hz_prev_min=""
_st_hz_hard=""
_st_hz_prev_mcfr=""
_st_power_scale=""
_st_batt_spoof=""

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

sd_plat_text() {
    sd_plat_resolve
    case "$_sd_plat" in
        mtk)   printf 'MediaTek（MTK）' ;;
        qcom)  printf 'Qualcomm（高通）' ;;
        *)     printf '其他' ;;
    esac
}

_sd_proto=""
_sd_proto_why=""
_sd_mms_n=0
_sd_mms_seen=0
_sd_mms_l=""
_sd_mms_p=""

# 协议缓存只在本拍内复用；守护是长期进程，协议会变（换头、UFCS→PPS、掉回 VOOC），每拍必须显式失效一次，否则永远停在开机那一刻的结论。
sd_proto_forget() {
    _sd_proto=""
    _sd_proto_why=""
    _sd_mms_n=0
    _sd_mms_seen=0
    _sd_mms_l=""
    _sd_mms_p=""
}

# 单条 MMS 在线位：item_id=0 且 data=1 才算在线。
sd_mms_bit() {
    local p="$1"
    [ -e "$SD_MMS/$p/item_id" ] || return 2
    sd_read1 "$SD_MMS/$p/item_id" || return 2
    [ "$_sd_rv" = 0 ] || return 1
    sd_read1 "$SD_MMS/$p/data" || return 2
    [ "$_sd_rv" = 1 ] || return 1
    return 0
}

sd_mms_scan() {
    local p st
    _sd_mms_n=0; _sd_mms_seen=0; _sd_mms_l=""; _sd_mms_p=""
    for p in ufcs pps vooc pd; do
        # 「见过」按 item_id 存不存在算：topic 在但 data 读不到，本机仍走 MMS
        [ -e "$SD_MMS/$p/item_id" ] || continue
        _sd_mms_seen=$((_sd_mms_seen + 1))
        sd_mms_bit "$p"; st=$?
        [ "$st" = 0 ] || continue
        _sd_mms_n=$((_sd_mms_n + 1))
        _sd_mms_l="${_sd_mms_l:+$_sd_mms_l,}$p"
        [ -n "$_sd_mms_p" ] || _sd_mms_p=$p
    done
    return 0
}

# 适配器在不在位。

sd_usb_present() {
    local o="" v="" i="" st="" _p
    sd_read1 "$SD_PS/usb/online" && o=$_sd_rv
    [ -n "$o" ] || { sd_read1 "$SD_PS/usb/present" && o=$_sd_rv; }
    case "$o" in
        1|Y|y|yes|true)  return 0 ;;
        0|N|n|no|false) return 1 ;;
    esac
    # ColorOS 16 上 power_supply/usb 可能只是空壳，实测电压得再看 oplus 节点
    v=""
    for _p in "$SD_PS/usb/voltage_now" "$SD_OPLUS_USB/voltage_now"; do
        sd_read1 "$_p" && { v=$_sd_rv; break; }
    done
    [ -n "$v" ] && sd_uv_norm "$v" && v=$_sd_rv
    i=""; sd_chg_input_v && i=$_sd_rv
    case "$i" in -*) i=${i#-} ;; esac
    case "$v" in ''|*[!0-9]*) v=0 ;; esac
    case "$i" in ''|*[!0-9]*) i=0 ;; esac
    [ "$v" -ge 4000000 ] && [ "$i" -ge 100000 ] && return 0
    st=""; sd_batt_status_v && st=$_sd_rv
    case "$st" in *Charging*|*Full*) return 0 ;; esac
    return 1
}

# votable 节点只有公有协议握手成功后才注册，节点在即协议在；比 tech 档位可靠
sd_proto_votable() {
    local up d a v hit=""
    [ -d "$SD_VOTABLE" ] || return 1
    for up in UFCS PPS; do
        for d in "$SD_VOTABLE/${up}_CURR" "$SD_VOTABLE/$up" "$SD_VOTABLE/${up}_curr"; do
            [ -e "$d/force_val" ] || continue
            # 空票（0/读不到）当节点没注册：拔线残留的目录不带 force_val 语义
            sd_read1 "$d/force_val" || continue
            v=$_sd_rv
            case "$v" in ''|0|*[!0-9]*) continue ;; esac
            a=0
            sd_read1 "$d/force_active" && a=$_sd_rv
            if [ "$a" = 1 ]; then
                _sd_proto=$(printf '%s' "$up" | tr 'A-Z' 'a-z')
                _sd_proto_why="votable:${up}_CURR 已激活"
                return 0
            fi
            [ -n "$hit" ] || hit=$up
        done
    done
    [ -n "$hit" ] || return 1
    _sd_proto=$(printf '%s' "$hit" | tr 'A-Z' 'a-z')
    _sd_proto_why="votable:${hit}_CURR"
    return 0
}

sd_proto_resolve() {
    [ -n "$_sd_proto" ] && return 0
    local t="" v="" c="" p tech="" vooc="" why=""

    # 0) 没插适配器就没有协议可言
    if ! sd_usb_present; then
        _sd_proto=none; _sd_proto_why="未接适配器"; return 0
    fi

    # 1) MMS 在线位优先：PMS110 上 type 恒 Unknown、tech 拔线后仍是旧值，两条老判据都失效。
    sd_mms_scan
    if [ "$_sd_mms_seen" -gt 0 ]; then
        case "$_sd_mms_n" in
            1) _sd_proto=$_sd_mms_p; _sd_proto_why="mms:$_sd_mms_p"; return 0 ;;
            0) ;;
            *) _sd_proto=unknown; _sd_proto_why="mms 同时在线 $_sd_mms_l"; return 0 ;;
        esac
    fi

    # 2) 欧加的 charge_technology 是驱动自己维护的档位。
    #    1~13 是私有 VOOC 各代；14/15 在 ColorOS 16 / 真我 UI 7 上是
    #    SVOOC / UFCS（实测 14 + 8.7V×7.8A=66W，PD 的 9V 档最多 3A，不可能是 PD）。
    sd_read1 "$SD_OPLUS_CHG/charge_technology" && tech=$_sd_rv
    sd_read1 "$SD_OPLUS_CHG/voocchg_ing" && vooc=$_sd_rv
    case "$tech" in
        ''|*[!0-9]*) ;;
        *)
            if [ -e "$SD_OPLUS_CHG/charge_technology" ] &&
               [ "$tech" -ge 1 ] && [ "$tech" -le 13 ]; then
                _sd_proto=vooc
                _sd_proto_why="tech=$tech"
                return 0
            fi ;;
    esac

    # 3) votable 节点是比 tech=14 更硬的证据：私有档已退时它分不出 UFCS/PPS/PD
    sd_proto_votable && return 0

    # 2) 类型串里的私有协议字样同样是硬证据，能压过 tech=14（降档时 type 还留着旧值）。
    for p in "$SD_PS/usb/real_type" "$SD_PS/usb/type" "$SD_PS/battery/charge_type"; do
        [ -e "$p" ] || continue
        sd_read1 "$p" || continue
        [ -n "$_sd_rv" ] || continue
        t="$t $_sd_rv"
        why="$why ${p##*/}=$_sd_rv"
    done
    why=${why# }
    case "$t" in
        *VOOC*|*vooc*|*SVOOC*|*SuperDart*|*DART*|*Flash*|*SUPERVOOC*)
            _sd_proto=vooc; _sd_proto_why=${why:-type}; return 0 ;;
    esac

    # 3) 驱动自己置的「正在 VOOC 充电」
    case "$vooc" in
        1) _sd_proto=vooc; _sd_proto_why="voocchg_ing=1"; return 0 ;;
    esac

    # 4) 公有协议字样
    case "$t" in
        *PPS*|*pps*)
            _sd_proto=pps; _sd_proto_why=${why:-type}; return 0 ;;
        *UFCS*|*ufcs*)
            _sd_proto=ufcs; _sd_proto_why=${why:-type}; return 0 ;;
    esac

    # 5) 到这一步 tech 只剩 14+：14=SVOOC、15=UFCS、16+ 才是公有档
    case "$tech" in
        ''|*[!0-9]*) ;;
        14) _sd_proto=vooc
            _sd_proto_why="tech=14"
            return 0 ;;
        15) _sd_proto=ufcs
            _sd_proto_why="tech=15"
            return 0 ;;
        *)
            if [ -e "$SD_OPLUS_CHG/charge_technology" ] && [ "$tech" -ge 16 ]; then
                _sd_proto=pd
                _sd_proto_why="tech=$tech"
                return 0
            fi ;;
    esac

    # 6) 最后才信类型串里的 PD
    case "$t" in
        *PD*|*pd*)
            _sd_proto=pd; _sd_proto_why=${why:-type}; return 0 ;;
    esac

    v=""; sd_read1 "$SD_PS/usb/voltage_max" && v=$_sd_rv
    c=""; sd_read1 "$SD_PS/usb/current_max" && c=$_sd_rv
    case "$v" in ''|*[!0-9]*) v=0 ;; esac
    case "$c" in ''|*[!0-9]*) c=0 ;; esac
    if [ "$v" -ge 8000000 ] && [ "$c" -ge 5000000 ]; then
        _sd_proto=vooc
        _sd_proto_why="协商 $((v / 1000000))V/$((c / 1000))mA"
    elif [ "$v" -gt 5000000 ]; then
        # 升压了说明确实在协商，但没有 VOOC/PPS/UFCS/PD 字样、也没有 tech 证据。
        _sd_proto=unknown
        _sd_proto_why="协商 $((v / 1000000))V/$((c / 1000))mA，无协议字样"
    else
        _sd_proto=unknown
        _sd_proto_why="普通 USB 口（$((v / 1000000))V/$((c / 1000))mA）"
    fi
    return 0
}

sd_proto_text() {
    sd_proto_resolve
    case "$_sd_proto" in
        none)    printf '未接适配器' ;;
        vooc)    printf 'VOOC / SuperVOOC 私有快充' ;;
        ufcs)    printf 'UFCS 公有快充' ;;
        pps)     printf 'PPS 公有快充' ;;
        pd)      printf 'PD / 普通快充' ;;
        *)       printf '未识别' ;;
    esac
}

_sd_zones=""
_sd_scanned=0
_sd_temp_fail=0
_sd_last_cur=""
_sd_last_out=""

sd_curr_watch() {
    local n ce
    _sd_curr_prepare
    n=$(sd_curr_nodes 2>/dev/null | wc -l | tr -d ' ')
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    [ "$n" = "$_sd_curr_ex" ] && return 0
    _sd_curr_ex=$n
    ce=$(printf '%s' "$_sd_curr_nodes" | wc -w | tr -d ' ')
    [ "$ce" -gt 0 ] 2>/dev/null || ce=0
    sd_info env "charge-nodes=${n}/${ce}（存在/候选，启动后重新探测）"
}

sd_curr_nodes() {
    local n
    _sd_curr_prepare
    for n in $_sd_curr_nodes; do
        [ -e "$n" ] && printf '%s\n' "$n"
    done
    return 0
}

_sd_bl_nodes=""
_sd_screen_on=1
_sd_screen_n=0
_sd_screen_ticks=0
_sd_scr_log=0
_sd_screen_node=""
_sd_screen_val=""

# 把候选亮度节点收成一份列表，只扫一次目录。

_sd_curr_unit() {
    local p="$1" cur="${2:-}"
    # 传进来的是节点原始值：>100000 说明这个节点报 µA（3A 是 3000000）。
    case "$cur" in
        ''|*[!0-9]*) ;;
        *) [ "$cur" -gt 100000 ] && { _sd_unit=ua; return 0; } ;;
    esac
    # 数值看不出单位时按节点名：欧加内核里 bcc 系与 input_current_limit 是 mA。
    case "$p" in
        */oplus_chg/*|*/input_current_limit|*/charger/current_max|\
        */bcc_current|*/bcc_max|*/normal_current_now|*/step_charging_current) _sd_unit=ma ;;
        *) _sd_unit=ua ;;
    esac
}

_sd_curr_prepare() {
    # 早退不能挡在 sd_plat_resolve 前面：表建好之后平台才认对的话，MTK 那 5 个候选节点就永久缺失。
    if [ -z "${SD_CURR_NODES:-}" ]; then
        case "$_sd_plat" in
            mtk|qcom) ;;
            *) sd_plat_resolve ;;
        esac
    fi
    [ -n "$_sd_curr_nodes" ] && return 0
    if [ -n "${SD_CURR_NODES:-}" ]; then
        _sd_curr_nodes=$(printf '%s' "$SD_CURR_NODES" | tr ',' ' ')
        _sd_curr_plat=override
    else
        # 先定平台再建表：sd_plat_resolve 会在平台从 other 认对时把旧表清掉，建完再调它等于刚填好就被清空（_sd_curr_plat 那时还是空）。
        sd_plat_resolve
        # ColorOS 15/16 的电池侧电流节点和 AOSP 命名对不上：oplus_chg 里是 bcc_current / bcc_max / normal_current_now。
        _sd_curr_nodes="$SD_PS/battery/constant_charge_current_max \
$SD_PS/battery/constant_charge_current \
$SD_PS/battery/bcc_current \
$SD_PS/battery/bcc_max \
$SD_PS/battery/charge_control_limit \
$SD_PS/battery/current_max \
$SD_PS/main/constant_charge_current_max \
$SD_PS/bms/current_max \
$SD_PS/usb/current_max \
$SD_OPLUS_CHG/bcc_current \
$SD_OPLUS_CHG/bcc_max \
$SD_OPLUS_CHG/normal_current_now \
$SD_OPLUS_CHG/chg_current_max \
$SD_OPLUS_CHG/current_max \
/sys/devices/virtual/oplus_chg/battery/bcc_current \
/sys/devices/virtual/oplus_chg/battery/chg_current_max \
/sys/devices/virtual/oplus_chg/battery/current_max"
        if [ "$_sd_plat" = mtk ]; then
            _sd_curr_nodes="$SD_PS/battery/input_current_limit \
$SD_PS/charger/current_max \
$SD_PS/mtk-master-charger/current_max \
$SD_PS/mtk-slave-charger/current_max \
$SD_PS/mtk-battery/current_max \
$_sd_curr_nodes"
        fi
        _sd_curr_plat=$_sd_plat
    fi
    return 0
}

# 本机到底有哪些「能改电流」的节点、能不能写。
sd_curr_report() {
    _sd_curr_prepare
    local n out="" k=0 w
    for n in $_sd_curr_nodes; do
        [ -e "$n" ] || continue
        [ -w "$n" ] && w=w || w=r
        out="$out ${n#/sys/class/}${w}"
        k=$((k + 1))
        [ "$k" -ge 8 ] && { out="$out …"; break; }
    done
    printf '%s' "${out:- none}"
}

sd_cool_node() {
    local p _t
    if [ "$_sd_cool_none" = 1 ]; then
        # 判死带 TTL：开机早期节点晚出现是常事，不能整场开机都不再试
        _t=$(qc_up 2>/dev/null)
        case "$_t" in ''|*[!0-9]*) _t=0 ;; esac
        [ $((_t - ${_sd_cool_at:-0})) -lt 300 ] && return 1
        _sd_cool_none=0
    fi
    if [ -n "$SD_COOL_NODE" ] && [ -e "$SD_COOL_NODE" ]; then return 0; fi
    for p in "$SD_OPLUS_CHG/cool_down" "$SD_OPLUS_CHG/oplus_cool_down" \
             /sys/class/oplus_chg/charger/cool_down; do
        [ -e "$p" ] && { SD_COOL_NODE=$p; return 0; }
    done
    _sd_cool_none=1
    _sd_cool_at=$(qc_up 2>/dev/null)
    return 1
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

sd_batt_status() { sd_batt_status_v; printf '%s' "$_sd_rv"; }
