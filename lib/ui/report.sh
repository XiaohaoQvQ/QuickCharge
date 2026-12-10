#!/system/bin/sh
# 读数与报告

sd_dump_env() {
    local dev rom kver zones emul sentinel stype stemp _e _sh _emul_n _emul_head
    dev="$(getprop ro.product.odm.manufacturer 2>/dev/null) $(getprop ro.product.model 2>/dev/null)"
    dev=$(printf '%s' "$dev" | sed 's/^ *//; s/ *$//')
    rom=$(getprop ro.build.display.id 2>/dev/null)
    kver=$(uname -r 2>/dev/null)
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    sd_zone_scan

    zones=0
    emul=""
    _emul_n=0
    for _e in $_sd_zones; do
        zones=$((zones + 1))
        [ -e "${_e%%:*}/emul_temp" ] || continue
        _emul_n=$((_emul_n + 1))
        [ "$_emul_n" -le 3 ] && emul="$emul $(basename "${_e%%:*}")"
    done
    # 80 个温区名铺一行会把日志冲成几百字符，只留数量和前三个
    _emul_head=""
    [ "$_emul_n" -gt 3 ] && _emul_head="（${emul# } …）"
    [ -e "$SD_SHELL_TEMP" ] && _sh=yes || _sh=no

    sentinel=""
    if sd_pick_sentinel_v; then
        sentinel=$_sd_rv
        stype=$_sd_sent_type
        # 哨兵若正好是被伪装的那块电池温区，直接读 temp 拿到的是自己写进去的 30℃。
        # 走 sd_zone_real_v：伪装中的电池改读电量计，日志里才不会再出现「真实 30℃」。
        sd_zone_real_v "$sentinel" && stemp=$_sd_rv
    fi

    _sd_emit I env "device=${dev:-?} rom=${rom:-?} kernel=${kver:-?}"
    local mv cv
    mv=$(sd_prop_get version)
    cv=""
    sd_use_c && cv=$("$MODDIR/bin/qcmon" -v 2>/dev/null | head -1)
    _sd_emit I env "module=${mv:-?} channel=$(sd_channel) daemon=${cv:-shell}"
    # 代码指纹放在 env 里，因为这里是 boot 段每次必跑的。
    _sd_emit I env "代码指纹 $(sd_code_ver)"
    sd_plat_resolve
    # 「存在/候选」两个数一起给：只写一个数时，启动早期那个 0 会被读成「这台机器没有电流节点」，3.1.12 的根因报告就是这么误判的。
    local cn ce
    # 候选表必须在本进程里填：sd_curr_nodes 跑在 $(...) 子 shell 里。
    _sd_curr_prepare
    cn=$(sd_curr_nodes 2>/dev/null | wc -l | tr -d ' ')
    ce=$(printf '%s' "$_sd_curr_nodes" | wc -w | tr -d ' ')
    [ "$ce" -gt 0 ] 2>/dev/null || ce=0
    sd_shell_scan
    _sd_emit I env "soc=${_sd_plat}（${_sd_plat_why}） emul=$_emul_n${_emul_head} shell-temp=$_sh shell-zone=$_sd_sh_n charge-nodes=${cn}/${ce}（存在/候选）"
    _sd_curr_ex=$cn
    # 只给数量，"fcc 节点=none" 就是一句没法追查的结论：到底是哪个节点在、 cool_down 能不能读，都在下面两行里。
    if [ "$cn" -gt 0 ] 2>/dev/null; then
        # 打全路径：只打文件名的话 battery/current_max 与 usb/current_max 分不开，而「输入侧节点」与「电池侧节点」正是接管成败的分界线。
        _sd_emit I env "charge nodes 命中=$(sd_curr_nodes 2>/dev/null | tr '\n' ' ')"
    fi
    if sd_cool_node; then
        if sd_read1 "$SD_COOL_NODE"; then
            sd_pwr_cause "$_sd_rv"
            sd_shell_state_get >/dev/null 2>&1
            _sd_emit I env "cool_down=${_sd_rv}（${SD_COOL_NODE}） cause=${_sd_pwr_cause} shell=$(sd_state_get shell_temp 30)/${_sd_sh_st_max:--} why=${_sd_sh_st_why:--}"
        else
            _sd_emit W env "cool_down 节点存在但读不到（${SD_COOL_NODE}）"
        fi
    else
        _sd_emit I env "cool_down=none（本机没有这个节点，不算失败）"
    fi
    if [ -n "$sentinel" ]; then
        _sd_emit I env "sentinel=$(basename "$sentinel") type=${stype:-?} temp=${stemp:-?}℃"
    else
        _sd_emit I env "sentinel=none（未找到电池/主板温度节点，伪装无法工作）"
    fi
    _sd_emit I env "state=$(sd_state_dump)"

    # 覆盖层状态：一加 15 那次「完全不生效」只能靠「有没有那句未生效」反推，因为 env 里没有任何可对照的数字。
    local _ovn _ovm _ovnm _ovalive
    _ovn=$(sd_ovr_file_count)
    _ovm=$(awk -v b="$SD_OVERRIDES/" '
        { i = 0
          for (k = 1; k <= NF; k++) if ($k == "-") { i = k; break }
          if (i > 0 && index($4, b) == 1) n++ }
        END { print n + 0 }' /proc/self/mountinfo 2>/dev/null)
    [ -n "$_ovm" ] 2>/dev/null || _ovm=0
    # 用 sd_mount_mode 而不是 sd_nm_active：NoMount 在位但清单空时前者是 nomount-idle，后者会写成 nomount，看起来像「注入方式已就绪」。
    _ovnm=$(sd_mount_mode)
    # 三态：yes / partial / no。
    qc_overrides_state >/dev/null
    _ovalive=$_qc_ov_state
    _sd_emit I env "overrides=$_ovn mounts=$_ovm nm=$_ovnm alive=$_ovalive(${_qc_mnt_hit}/${_qc_mnt_all}${_qc_mnt_why:+，$_qc_mnt_why})"

    # post-fs-data 是不是本次开机跑的：up/boot 一起给，一行就能判断覆盖层该不该重建。
    local _pfs _pstep _pb _cb
    if qc_phase_fresh "$SD_DATA/phase.pfs"; then _pfs=ok; else _pfs=stale; fi
    _pstep=$(sed -n 's/.*step=\([A-Za-z-]*\).*/\1/p' "$SD_DATA/phase.pfs" 2>/dev/null | head -1)
    _pb=$(qc_phase_boot "$SD_DATA/phase.pfs")
    _cb=$(qc_boot_id)
    if [ -z "$_pb" ]; then _pb=无
    elif [ "$_pb" = "$_cb" ]; then _pb=match
    else _pb=diff; fi
    # 产物数写进同一行：phase=ok 只说明 post-fs-data 跑到了最后一步，不代表它真生成了东西。
    _sd_emit I env "phase=$_pfs（step=${_pstep:-?} boot=$_pb 产物=$_ovn）"

    # 下面三行是「一次定位」的关键：协议、屏幕、FCC 三处判定的原始输入。
    local et ert ev ec
    for _p in "$SD_OPLUS_USB/type" "$SD_PS/usb/type"; do sd_read1 "$_p" && { et=$_sd_rv; break; }; done
    for _p in "$SD_OPLUS_USB/real_type" "$SD_PS/usb/real_type"; do sd_read1 "$_p" && { ert=$_sd_rv; break; }; done
    for _p in "$SD_OPLUS_CHG/voocchg_ing" "$SD_OPLUS_USB/voocchg_ing" "$SD_PS/battery/voocchg_ing"; do
        sd_read1 "$_p" && { ev=$_sd_rv; break; }
    done
    sd_read1 "$SD_OPLUS_CHG/charge_technology" && ec=$_sd_rv
    _sd_emit I env "usb type=${et:-?} real_type=${ert:-?} voocchg_ing=${ev:-?} tech=${ec:-?}（oplus_usb=$SD_OPLUS_USB）"

    sd_screen_nodes
    _sd_emit I env "screen bl=${SD_BL} 节点=$(printf '%s' "$_sd_bl_nodes" | wc -w | tr -d ' ') fb=${SD_FB}"
    if sd_scr_fcc_node; then
        _sd_emit I env "fcc 节点=${_sd_sf} 目标=$(cat "$SD_FCC_NORM" 2>/dev/null || printf '未学')"
    else
        # 只说 "none" 追不下去：把候选表的命中情况一起打出来（w=可写 r=只读），下一次日志就能看出是「名字没对上」还是「机器确实没有电池侧节点」。
        _sd_emit I env "fcc 节点=none 候选=$(sd_curr_report)（w=可写 r=只读；只认电池侧，不碰输入侧）"
    fi
    return 0
}

sd_chg_input_v() {
    local p v abs best=0 babs=0
    for p in "$SD_OPLUS_USB/current_now" "$SD_PS/usb/current_now" "$SD_PS/usb/input_current_now" \
             "$SD_PS/usb/current_avg" "$SD_PS/usb_input/current_now" \
             "$SD_OPLUS_CHG/charger/current_now" "$SD_OPLUS_CHG/current_now" \
             "$SD_PS/charger/current_now" "$SD_PS/battery/input_current_now"; do
        [ -e "$p" ] || continue
        sd_read1 "$p" || continue
        v=$_sd_rv
        case "$v" in ''|*[!0-9-]*) continue ;; esac
        sd_i_norm "$p" "$v" && v=$_sd_rv
        abs=$v; [ "$abs" -lt 0 ] && abs=$((-abs))
        [ "$abs" -eq 0 ] && continue
        # 15A 以上不可能是手机输入：多半是 mA 节点被当成 µA 放大 1000 倍，
        # 留着会盖掉真实值（取值策略是「绝对值最大者胜」）。
        [ "$abs" -ge 15000000 ] && continue
        if [ "$abs" -gt "$babs" ]; then best=$abs; babs=$abs; fi
    done
    [ "$babs" -gt 0 ] && { _sd_rv=$best; return 0; }
    return 1
}

# 电池电流，统一换算成 µA。

sd_chg_current_v() {
    local v abs babs=0 best=0 have=0 path
    sd_bcc_parse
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

# 填 _sd_chg_line_v（日志行）与 _sd_chg_sig_v（判重签名）。

_sd_chg_fmt() {
    awk -v a="$1" -v b="$2" -v c="$3" -v d="$4" 'BEGIN {
        printf "%s %s %s %s",
            (a ~ /^-?[0-9]+$/ ? sprintf("%.2f", a / 1000000) : "?"),
            (b ~ /^-?[0-9]+$/ ? sprintf("%.2f", b / 1000000) : "?"),
            (c ~ /^-?[0-9]+$/ ? sprintf("%.3f", c / 1000000) : "?"),
            (d ~ /^-?[0-9]+$/ ? sprintf("%d", d / 1000) : "?")
    }'
}

# 输入侧实测电流（µA）。

sd_chg_line_fill() {
    local cap vbat ibat vusb iusb imax type rtype cool vooc tech bt st f capk btk pwk pwc ibm usbk
    local _p _ibs vooc_unread
    local pin pb cells ibs
    st=""; sd_batt_status_v && st=$_sd_rv
    cap=""; sd_ps_attr_v capacity && cap=$_sd_rv
    vbat=""; sd_ps_attr_v voltage_now && vbat=$_sd_rv
    ibat=""; sd_chg_current_v && ibat=$_sd_rv
    # ColorOS 16 的一加 15 上，power_supply/usb 是空壳：type 恒 Unknown、 current_now 不存在、current_max 恒 2000。
    vusb=""
    for _p in "$SD_OPLUS_USB/voltage_now" "$SD_PS/usb/voltage_now"; do
        sd_read1 "$_p" && { vusb=$_sd_rv; break; }
    done
    iusb=""; sd_chg_input_v && iusb=$_sd_rv
    imax=""
    for _p in "$SD_OPLUS_USB/current_max" "$SD_PS/usb/current_max"; do
        sd_read1 "$_p" && { imax=$_sd_rv; break; }
    done
    type=""
    for _p in "$SD_OPLUS_USB/type" "$SD_PS/usb/type"; do
        sd_read1 "$_p" && { type=$_sd_rv; break; }
    done
    rtype=""
    for _p in "$SD_OPLUS_USB/real_type" "$SD_PS/usb/real_type"; do
        sd_read1 "$_p" && { rtype=$_sd_rv; break; }
    done
    cool=""; sd_read1 "$SD_OPLUS_CHG/cool_down" && cool=$_sd_rv
    vooc=""
    for _p in "$SD_OPLUS_CHG/voocchg_ing" "$SD_OPLUS_USB/voocchg_ing" "$SD_PS/battery/voocchg_ing"; do
        sd_read1 "$_p" && { vooc=$_sd_rv; break; }
    done
    tech=""; sd_read1 "$SD_OPLUS_CHG/charge_technology" && tech=$_sd_rv
    bt=""; sd_batt_temp_v && bt=$_sd_rv
    # 归一单位，否则报 mV 的机型日志里 vbat=0.004V、判重功率恒 0
    [ -n "$vbat" ] && sd_uv_norm "$vbat" && vbat=$_sd_rv
    [ -n "$vusb" ] && sd_uv_norm "$vusb" && vusb=$_sd_rv
    [ -n "$imax" ] && sd_i_norm "$SD_OPLUS_USB/current_max" "$imax" && imax=$_sd_rv

    cells=1
    sd_cells_resolve && cells=$_sd_rv

    # 输入侧与电池侧功率都算出来：输入掉、电池不掉是充电器/线的问题；两边一起掉才是负载或降档。
    # 电池侧带符号：充电为正（电流节点报负），放电为负。不带符号的话拔线那一帧会显示成正的 4.7W，
    # 看上去像还在充，实际上是电池在放。
    pin=""; pb=""
    if [ -n "$iusb" ] && [ -n "$vusb" ]; then
        pin=$(awk -v i="$iusb" -v v="$vusb" 'BEGIN{ printf "%.1f", (i<0?-i:i)*v/1e12 }' 2>/dev/null)
    fi
    if [ -n "$ibat" ] && [ -n "$vbat" ]; then
        # 双电芯：voltage_now 报单芯、current_now 报串联电流，直接相乘只有实际一半。
        # 电压已是整包口径（≥6V）就不再乘，避免重复（与 sd_cool_pwr_v 同规则）。
        pmult=1
        case "$vbat" in
            ''|*[!0-9]*) ;;
            *) [ "$vbat" -lt 6000000 ] && [ "${cells:-1}" -ge 2 ] && pmult=$cells ;;
        esac
        pb=$(awk -v i="$ibat" -v v="$vbat" -v n="$pmult" 'BEGIN{ printf "%.1f", -i*v*n/1e12 }' 2>/dev/null)
    fi
    case "$pin" in ''|*[!0-9.]*) pin="?" ;; esac
    case "$pb"  in ''|*[!0-9.-]*) pb="?"  ;; esac

    # 内核 status 比电流慢半拍：插上后几秒还报 Discharging，日志就变成「ibat=-2617mA 却在放电」。
    # 用电极性把这种自相矛盾标出来，不直接改状态，免得掩盖真实掉电。
    if [ -n "$ibat" ]; then
        if [ "$ibat" -le -200000 ]; then
            case "$st" in *Charging*|Full) ;; *) st="Charging?" ;; esac
        elif [ "$ibat" -ge 200000 ]; then
            case "$st" in *Charging*|Full) st="Discharging?" ;; esac
        fi
    fi

    f=$(_sd_chg_fmt "$vusb" "$imax" "$vbat" "$ibat")
    # shellcheck disable=SC2086
    set -- $f
    if [ -n "$iusb" ]; then
        ibs=$(awk -v x="$iusb" 'BEGIN{ printf "%.2f", (x<0?-x:x)/1e6 }' 2>/dev/null)
    else
        ibs="?"
    fi
    case "$ibs" in ''|*[!0-9.]*) ibs="?" ;; esac
    # 自相矛盾的组合要当场标出来：电池侧已经 8A 以上（30W+）不可能还是普通 DCP，这种时候 vooc=0 只说明「这个节点读不到」，不能当成「没在快充」。
    vooc_unread=0
    if [ -n "$ibat" ] && [ "$vooc" = 0 ]; then
        _ibs=$ibat; [ "$_ibs" -lt 0 ] && _ibs=$((-_ibs))
        [ "$_ibs" -ge 8000000 ] && { vooc="?"; vooc_unread=1; }
    fi
    _sd_chg_line_v=$(printf 'vusb=%sV iusb=%sA imax=%sA vbat=%sV ibat=%smA pin=%sW pb=%sW %s%% %s℃ cool=%s vooc=%s tech=%s type=%s rtype=%s scr=%s cells=%s status=%s' \
        "$1" "$ibs" "$2" "$3" "$4" "$pin" "$pb" "${cap:-?}" "${bt:-?}" "${cool:-?}" "${vooc:-?}" \
        "${tech:-?}" "${type:-?}" "${rtype:-?}" "${_sd_screen_on:-?}" "$cells" "${st:-?}")

    capk=${cap:-0}; btk=${bt:-0}
    case "$capk" in ''|*[!0-9]*) capk=0 ;; esac
    case "$btk" in ''|*[!0-9]*) btk=0 ;; esac

    # 判重不再看 vbat/ibat 的瞬时值：它们每 3 秒就掉一次档再弹回来（见 sd_power_median 的注释），按 100mV/200mA 分档照样每轮跨档。
    pwk=0
    if [ -n "$ibat" ] && [ -n "$vbat" ]; then
        case "$st" in *Charging*|Full) pwc=1 ;; *) pwc=0 ;; esac
        ibm=$ibat
        [ "$ibm" -lt 0 ] && ibm=$((-ibm))
        ibm=$((ibm / 1000))
        sd_power_median "$ibm" "$pwc" && ibm=$_sd_rv
        case "$ibm" in ''|*[!0-9]*) ibm=0 ;; esac
        # 先落到 mA×mV 再乘：ibm(6A)×vbat(4.4e6µV) 已到 2.6e10，32 位会溢出
        pwk=$(( ibm * (vbat / 1000) / 1000000 * ${pmult:-1} ))
    fi

    usbk=-1
    case "${vusb:-}" in ''|*[!0-9]*) ;; *) usbk=$(( (${vusb} + 500000) / 1000000 )) ;; esac
    _sd_chg_sig_v="st=${st:-?} pw=${pwk}W cap=$((capk / 5 * 5)) bt=$((btk / 2 * 2)) usb=$usbk imax=${imax:-?} type=${type:-?} cool=${cool:-?} vooc=${vooc:-?} tech=${tech:-?} scr=${_sd_screen_on:-?}"
}

sd_chg_line() {
    sd_chg_line_fill
    printf '%s' "$_sd_chg_line_v"
}

# 单位按节点名判定，不猜位数：Android 这些节点固定 µA，其余原样。

_sd_tier_fmt() {
    local p=$1 v=$2
    case "$v" in
        ''|*[!0-9]*) printf '%s' "$v"; return 0 ;;
    esac
    case "$p" in
        */charge_control_limit|*/charge_control_limit_max|\
        */constant_charge_current|*/constant_charge_current_max|*/current_max|\
        */input_current_limit|*/usb/current_max|*/bcc_current)
            [ "$v" -ge 1000 ] && { printf '%smA' "$((v / 1000))"; return 0; } ;;
    esac
    printf '%s' "$v"
}

_sd_tier_name() {
    local p=$1
    case "$p" in
        "$SD_PS/battery/"*) printf '%s' "${p##*/}" ;;
        "$SD_PS/"*)         printf 'usb/%s' "${p##*/}" ;;
        *)                  printf '%s' "${p##*/}" ;;
    esac
}

_sd_tier_row() {
    local p=$1 hint=$2 v w tag=""
    [ -e "$p" ] || return 1
    sd_read1 "$p" || return 1
    v=$(_sd_tier_fmt "$p" "$_sd_rv")
    [ -w "$p" ] && w=yes || w=no
    case "$p" in */oplus_chg/*) tag="[oplus] " ;; esac
    printf '  %-28s %-9s %s\n' "$(_sd_tier_name "$p")" "$v" "$w"
    printf '      %s%s\n' "$tag" "$hint"
    _sd_tier_hit=$((_sd_tier_hit + 1))
    return 0
}

# 同名节点两处都有：power_supply 是标准接口，oplus_chg 是欧加自己的，谁在就先报谁。
_sd_tier_pair() {
    local n=$1 hint=$2
    _sd_tier_row "$SD_PS/battery/$n" "$hint" && return 0
    _sd_tier_row "$SD_OPLUS_CHG/$n" "$hint" && return 0
    return 1
}

# 把真正能改充电电流的节点全列出来，谁在限一眼可见。

_sd_tier_get() {
    local n=$1
    [ -e "$SD_PS/battery/$n" ] && sd_read1 "$SD_PS/battery/$n" && return 0
    [ -e "$SD_OPLUS_CHG/$n" ] && sd_read1 "$SD_OPLUS_CHG/$n" && return 0
    return 1
}

# 用节点值直接指出限流点，不用人再算。
_sd_tier_verdict() {
    local fcc="" cmax="" lim="" cool="" th="" hit=""
    _sd_tier_get thermal_charging && th=$_sd_rv
    _sd_tier_get charge_control_limit && lim=$_sd_rv
    _sd_tier_get constant_charge_current_max && fcc=$_sd_rv
    _sd_tier_get current_max && cmax=$_sd_rv
    _sd_tier_get cool_down && cool=$_sd_rv

    [ "$th" = 1 ] && { printf '限流点：系统温控正在限充（thermal_charging=1）\n'; hit=1; }

    case "$lim" in
        ''|*[!0-9]*) ;;
        0) ;;
        *) printf '限流点：thermal HAL 写入了 %smA\n' "$((lim / 1000))"; hit=1 ;;
    esac
    case "$cool" in
        ''|*[!0-9]*) ;;
        0) ;;
        *) printf '限流点：驱动降流档 cool_down=%s\n' "$cool"; hit=1 ;;
    esac
    case "$fcc$cmax" in
        *[!0-9]*|'') ;;
        *)
            if [ "$fcc" -gt 0 ] && [ "$cmax" -gt 0 ] && [ $((fcc * 10)) -lt $((cmax * 9)) ]; then
                printf '限流点：FCC %smA，低于上限 %smA\n' "$((fcc / 1000))" "$((cmax / 1000))"
                hit=1
            fi ;;
    esac
    [ -n "$hit" ] || printf '限流点：没有节点在压，功率由充电器档位与电池电压决定\n'
}

sd_tier_report() {
    local bt="" proto="" st="" offline=""
    _sd_tier_hit=0

    sd_batt_temp_v && bt=$_sd_rv
    sd_proto_resolve && proto=$_sd_proto
    sd_batt_status_v && st=$_sd_rv
    case "$st" in Charging|Full) ;; *) offline=1 ;; esac
    case "$proto" in ''|unknown|none) proto="?" ;; esac

    printf '充电阶梯诊断（能左右充电电流的节点）\n\n'
    printf '  %-28s %-9s %s\n' "node" "value" "wr"

    _sd_tier_pair "charge_control_limit"    "thermal HAL 额外限流，0=未限"
    _sd_tier_pair "charge_control_limit_max" "thermal HAL 可写到这个上限"
    _sd_tier_pair "thermal_charging"        "1=系统温控正在限充"
    _sd_tier_pair "step_charging"           "阶梯充电开关（部分机型有）"
    _sd_tier_pair "constant_charge_current_max" "电池侧 FCC，驱动当前允许值"
    _sd_tier_pair "constant_charge_current" "同上（瞬时目标）"
    _sd_tier_pair "current_max"             "电池侧上限"
    _sd_tier_row "$SD_PS/battery/input_current_limit" "MTK 输入限流"
    _sd_tier_row "$SD_PS/usb/current_max"   "输入侧上限，写它会打断 PD/VOOC"
    _sd_tier_pair "bcc_current"             "分电流档（双电芯）"
    _sd_tier_pair "chg_current_max"         "驱动侧充电电流上限"
    _sd_tier_pair "cool_down"               "亮屏降流档，0=不降"

    if [ "$_sd_tier_hit" -eq 0 ]; then
        printf '  （一个都没找到：这台机的限流在驱动内部，没有对外节点）\n'
    fi

    printf '\n电池 %s℃  协议 %s  状态 %s\n' "${bt:-?}" "${proto:-?}" "${st:-?}"
    [ -n "$offline" ] && printf '当前没在充电，上面输入侧的数值是待机默认值，不代表协商结果。\n'
    _sd_tier_verdict

    printf '\n判读：\n'
    printf '  阶梯来自两处：系统 thermal HAL 写 charge_control_limit / thermal_charging，\n'
    printf '  以及充电驱动按电池温度自己分档（oplus 的 cool_down）。\n'
    printf '  取消这些限制：unlock on（写入前备份原值；不看电池温度，要还原得手动 unlock off）\n'
    printf '  只想看当前谁在限：保持现状，用 diag 采样对比 unlock 前后。\n'
}

sd_chg_snapshot() {
    local charging="${1:-0}" line st now why key
    [ "${_sd_lv:-0}" -ge 1 ] || return 0
    now=$(date +%s 2>/dev/null)
    case "$now" in ''|*[!0-9]*) now=0 ;; esac
    # 插拔的瞬间必须记下来，只有"状态没变"时才按 30s 节流
    if [ "$charging" = "${_sd_chg_last_chg:-x}" ] && [ "$charging" != 1 ] && \
       [ $((now - _sd_chg_scan)) -lt 30 ]; then
        return 0
    fi
    _sd_chg_scan=$now
    _sd_chg_last_chg=$charging

    st=""; sd_batt_status_v && st=$_sd_rv
    sd_chg_line_fill
    line=$_sd_chg_line_v
    key=$_sd_chg_sig_v

    why=变化
    if [ -z "$_sd_chg_key" ]; then
        why=首帧                      # 开启日志后第一帧必须是完整现场，否则要看历史得等下一次变化
    elif [ "$st" != "$_sd_chg_last_st" ]; then
        _sd_chg_last_st=$st
        if [ "$charging" = 1 ]; then why=插电; else why=停充; fi
    fi
    _sd_chg_last_st=$st

    if [ "$key" = "$_sd_chg_key" ]; then
        if [ "$charging" = 1 ] && [ $((now - _sd_chg_at)) -ge 600 ]; then
            _sd_chg_emit "定时 $line"
            _sd_chg_at=$now
        fi
        return 0
    fi
    _sd_chg_emit "$why $line"
    _sd_chg_key=$key
    _sd_chg_last=$line
    _sd_chg_at=$now
}

SD_MCFR_KEY=match_content_frame_rate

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
        sd_cells_resolve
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
    if [ "$src" = ps ] && sd_chg_current_v; then
        c=$((_sd_rv / 1000))
    fi

    if [ -n "$c" ]; then
        case "$st" in
            Not\ charging|*Discharging*) [ "$c" -gt 0 ] && c=$((-c)) ;;
            *Charging*|Full)             [ "$c" -lt 0 ] && c=$((-c)) ;;
        esac
        scale=$(sd_state_int power_scale 100 50 200)
        [ "$scale" -ne 100 ] && c=$((c * scale / 100))
        ma=$c
        ma_raw=$c
        # 充电记 1、其余记 0：插拔那一刻两组样本不能混着算中值
        case "$st" in *Charging*|Full) pw_code=1 ;; *) pw_code=0 ;; esac
        sd_power_median "$ma" "$pw_code" && ma=$_sd_rv
    fi

    w=""
    if [ -n "$ma" ] && [ -n "$mv" ]; then
        w=$(awk -v a="$ma" -v b="$mv" 'BEGIN { printf "%.2f", (a < 0 ? -a : a) * b / 1000000 }')
    fi
    if [ -n "$ma_raw" ] && [ -n "$mv" ]; then
        w_raw=$(awk -v a="$ma_raw" -v b="$mv" 'BEGIN { printf "%.2f", (a < 0 ? -a : a) * b / 1000000 }')
    fi

    case "$t" in ''|*[!0-9]*) t="" ;; esac
    [ -n "$t" ] && { [ "$t" -ge 1 ] && [ "$t" -le 120 ] || t=""; }

    case "$cap" in ''|*[!0-9]*) cap="" ;; esac
    case "$st" in *\"*|*\\*) st="" ;; esac

    sd_plat_resolve

    # 不再输出 protocol：面板 2.9.67 起就不显示，"未接充电器"由 status 判断。
    printf '{"ma":%s,"mv":%s,"w":%s,"wr":%s,"status":"%s","cap":%s,"temp":%s,"cells":%s,"cells_src":"%s","src":"%s","plat":"%s"}\n' \
        "${ma:-null}" "${mv:-null}" "${w:-null}" "${w_raw:-null}" "${st:-Unknown}" "${cap:-null}" "${t:-null}" \
        "$cells" "${_sd_cell_src:-default}" "$src" "$_sd_plat"
}

SD_DESC_LAST="$SD_RUN/desc.last"

sd_desc_text() {
    local mode t hz n
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    mode=${_st_temp_mode:-off}
    [ "$mode" = dyn ] && mode=static
    _sd_clamp "${_st_shell_temp:-30}" 20 33 30

    case "$mode" in
        static|charge) t="温度伪装 $_sd_rv℃" ;;
        *)             t="温度伪装关闭" ;;
    esac
    [ "$mode" = charge ] && t="$t（仅充电）"

    hz=${_st_hz:-off}
    case "$hz" in
        # 没开高刷就什么都不写：描述是给面板/管理器看的摘要，只有「开了」才值得占一段位置
        off|'') ;;
        *)      if [ "${_st_hz_hard:-0}" = "1" ]; then
                    t="$t · 高刷 ${hz}Hz 锁定"
                else
                    t="$t · 高刷 ${hz}Hz"
                fi ;;
    esac

    n=0
    if { sd_nm_active || sd_mm_active; } && [ -s "$SD_NM_LIST" ]; then
        n=$(wc -l <"$SD_NM_LIST" 2>/dev/null | tr -d ' ')
    else
        n=$(sort -u "$SD_MOUNTS" 2>/dev/null | wc -l | tr -d ' ')
    fi
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    if [ "$n" -gt 0 ]; then
        t="$t · 配置 $n 项"
    elif [ "$(sd_state_get overrides_off 0)" = 1 ]; then
        t="$t · 配置改写已关闭"
    elif [ -f "$SD_BUILT" ]; then
        # 描述是用户第一眼看到的东西：「配置未挂载」不说明是漏生成还是丢文件，面板上只能看到「0 项」。
        t="$t · 配置 0 项·需重建"
    else
        t="$t · 配置待生成"
    fi

    # 状态段放在最前面：管理器模块页第一眼看到的就是跑没跑。
    sd_module_state
    case "$_sd_ms" in
        ok)     t="✅ 运行中 · $t" ;;
        reboot) t="❌ 请重启 · 重启后开始工作" ;;
        *)      t="❌ 未运行 · 把 /data/adb/quickcharge/ 的日志发给作者" ;;
    esac

    printf '%s' "$t"
}

# module.prop 被编辑器按 UTF-16 存过时，每个字符后面跟一个 NUL，整份文件在 grep 眼里就是二进制。

sd_sync_desc() {
    [ -n "${MODDIR:-}" ] && [ -f "$MODDIR/module.prop" ] || return 0
    sd_prop_fix
    local d cur="" line tmp
    d=$(sd_desc_text)

    while IFS= read -r line; do
        case "$line" in
            description=*) cur=${line#description=}; break ;;
        esac
    done <"$MODDIR/module.prop" 2>/dev/null

    if [ "$cur" = "$d" ]; then
        printf '%s' "$d" >"$SD_DESC_LAST" 2>/dev/null
        return 0
    fi

    tmp="$SD_DATA/.module.prop.tmp.$$"
    awk -v d="$d" '
        /^description=/ { print "description=" d; seen = 1; next }
        { print }
        END { if (!seen) print "description=" d }
    ' "$MODDIR/module.prop" >"$tmp" 2>/dev/null || { rm -f "$tmp"; return 0; }
    [ -s "$tmp" ] || { rm -f "$tmp"; return 0; }
    mv -f "$tmp" "$MODDIR/module.prop" 2>/dev/null || { rm -f "$tmp"; return 0; }

    printf '%s' "$d" >"$SD_DESC_LAST" 2>/dev/null
}

_sd_diag_temp() {
    local z="$1"
    sd_read1 "$z/temp" || return 1
    sd_temp_norm "$_sd_rv" || return 1
    printf '%s' "$_sd_rv"
}

_sd_diag_zone_line() {
    local cls="$1" e z t v r out=""
    for e in $_sd_zones; do
        z=${e%%:*}; t=${e#*:}
        sd_zone_class "$t"
        [ "$_sd_zc" = "$cls" ] || continue
        v=$(_sd_diag_temp "$z") || continue
        if sd_spoof_file "$z"; then
            r=""
            read -r r 2>/dev/null <"$SD_RUN/$(basename "$z").real"
            case "$r" in ''|*[!0-9]*) out="$out ${t##*/}=${v}*" ;;
                         *) out="$out ${t##*/}=${v}(真实${r})*" ;; esac
        else
            out="$out ${t##*/}=${v}"
        fi
    done
    printf '%s' "${out# }"
}

sd_diag() {
    local dur="${1:-120}" iv="${2:-2}" i=0 t0 line f st bt ci cv cim cvm lim tgt pct
    case "$dur" in ''|*[!0-9]*) dur=120 ;; esac
    case "$iv"  in ''|*[!0-9]*) iv=2 ;; esac
    [ "$iv" -lt 1 ] && iv=1
    [ "$dur" -gt 1800 ] && dur=1800

    _sd_st_loaded=0
    sd_state_load
    sd_zone_scan

    if [ -d /sdcard/Download ] && [ -w /sdcard/Download ]; then
        f="/sdcard/Download/qc-diag-$(date '+%Y%m%d-%H%M%S').txt"
    else
        f="$SD_DATA/qc-diag-$(date '+%Y%m%d-%H%M%S').txt"
    fi

    {
        printf '# Quick Charge 诊断采样\n'
        printf '# 开始: %s  时长: %ss  间隔: %ss\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$dur" "$iv"
        printf '# 设备: %s\n' "$(getprop ro.product.model 2>/dev/null) $(getprop ro.build.display.id 2>/dev/null)"
        sd_plat_resolve
        printf '# 平台: %s  温度模式: %s  伪装: %s℃  core: %s  noncore: %s\n' \
            "$_sd_plat" "$(sd_state_get temp_mode off)" \
            "$(sd_state_int shell_temp 30 20 33)" \
            "$(sd_state_get core_temp off)" "$(sd_state_get noncore_temp off)"
        printf '# 带 * 的温区表示 temp 已被 bind mount 顶成固定值（系统读到的不是真实温度）\n'
    } | tee "$f" 2>/dev/null

    t0=$(date '+%s')
    while :; do
        i=$(( $(date '+%s') - t0 ))
        [ "$i" -ge "$dur" ] && break

        sd_batt_status_v; st=$_sd_rv
        bt=""; ci=""; cv=""
        sd_batt_temp_v && bt=$_sd_rv
        sd_ps_attr_v current_now && ci=$_sd_rv
        sd_ps_attr_v voltage_now && cv=$_sd_rv
        case "$ci" in ''|*[!0-9-]*) ci=0 ;; esac
        case "$cv" in ''|*[!0-9-]*) cv=0 ;; esac
        [ "${ci#-}" -gt 100000 ] 2>/dev/null && cim=$((ci / 1000)) || cim=$ci
        [ "$cv" -gt 100000 ] 2>/dev/null && cvm=$((cv / 1000)) || cvm=$cv
        lim=$(( (cim < 0 ? -cim : cim) * cvm / 1000000 ))

        line=$(printf '[%4ss] %-9s 电池 %3s℃  %5smA  %5smV  %4sW' \
            "$i" "${st:-?}" "${bt:--}" "$cim" "$cvm" "$lim")

        {
            printf '%s\n' "$line"
            printf '        core : %s\n' "$(_sd_diag_zone_line core)"
            printf '        board: %s\n' "$(_sd_diag_zone_line board)"
            printf '        shell: %s\n' "$(_sd_diag_zone_line shell)"
            printf '        其它 : %s\n' "$(_sd_diag_zone_line other)"
        } | tee -a "$f" 2>/dev/null

        sleep "$iv"
    done

    printf '\n采样结束，文件: %s\n' "$f"
    printf '判读要点:\n'
    printf '  1. 电池远低于墙、电流却比同电量的平时低 → 跑 tiers，看是 thermal HAL 还是 cool_down 在压\n'
    printf '  2. 电流隔几秒掉一截再爬回 → 对照 board 里的 charger-therm，多半是充电 IC 自己收的\n'
    printf '  3. core 全是固定值且充电时电流持续偏低 → 核心伪装让系统放开 CPU，真实功耗抢了充电功率\n'
    printf '  4. board 里 charger-therm 接近 80-85℃ 而电池才 35℃ → 降档来自充电 IC 自身保护，不是温度墙\n'
}
