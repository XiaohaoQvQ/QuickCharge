#!/system/bin/sh
# 温度伪装

sd_spoof_dir() {
    local d
    if [ -n "$SD_SPOOF_DIR" ]; then
        [ -d "$SD_SPOOF_DIR" ] || mkdir -p "$SD_SPOOF_DIR" 2>/dev/null
        if [ -d "$SD_SPOOF_DIR" ]; then
            chmod 700 "$SD_SPOOF_DIR" 2>/dev/null
            _sd_sd=$SD_SPOOF_DIR; return 0
        fi
    fi
    d=$SD_SPOOF_DEF
    if [ ! -d "$d" ]; then
        mkdir -p "$d" 2>/dev/null && chmod 700 "$d" 2>/dev/null
    fi
    if [ -d "$d" ]; then _sd_sd=$d; return 0; fi
    _sd_sd=$SD_RUN
    return 1
}

sd_spoof_file() {
    local b
    b=$(basename "$1")
    _sd_sf="$SD_RUN/$b.temp"
    [ -f "$_sd_sf" ] && return 0
    [ -n "$SD_SPOOF_DIR" ] && [ -f "$SD_SPOOF_DIR/$b.temp" ] && { _sd_sf="$SD_SPOOF_DIR/$b.temp"; return 0; }
    [ -f "$SD_SPOOF_DEF/$b.temp" ] && { _sd_sf="$SD_SPOOF_DEF/$b.temp"; return 0; }
    return 1
}

sd_spoof_unlink() {
    local b
    b=$(basename "$1")
    # .real 是伪装前那一刻的读数，撤销后必须一起删：留着的话下次伪装前
    # 面板会读到上一次的旧值。
    rm -f "$SD_RUN/$b.temp" "$SD_RUN/$b.real" "$SD_SPOOF_DEF/$b.temp" 2>/dev/null
    [ -n "$SD_SPOOF_DIR" ] && rm -f "$SD_SPOOF_DIR/$b.temp" 2>/dev/null
    rmdir "$SD_SPOOF_DEF" 2>/dev/null
    [ -n "$SD_SPOOF_DIR" ] && rmdir "$SD_SPOOF_DIR" 2>/dev/null
    return 0
}

sd_spoof_apply() {
    local scope="$1" celsius="$2" sentinel ms e z t n=0 fail=0 spd tf lf
    case "$celsius" in
        ''|*[!0-9]*) sd_err thermal "伪温度参数非法: $celsius"; return 1 ;;
    esac
    if [ "$celsius" -lt 20 ] || [ "$celsius" -gt 100 ]; then
        sd_err thermal "伪温度超出合理范围(20-100℃): $celsius"
        return 1
    fi
    if [ "$scope" = batt ] && [ "$celsius" -gt 45 ]; then
        sd_err thermal "电池伪装只能设 20-45℃（超出范围拒绝写入）: $celsius"
        return 1
    fi

    _sd_zones_ready
    [ -d "$SD_RUN" ] || mkdir -p "$SD_RUN" 2>/dev/null
    if sd_spoof_dir; then
        spd=$_sd_sd
    else
        spd=$_sd_sd
        [ "${_sd_spd_warned:-0}" = 0 ] && {
            _sd_spd_warned=1
            sd_warn thermal "临时文件落点不可用，回退到 $SD_RUN"
        }
    fi
    _sd_spoof_total=0
    _sd_spoof_fail=0
    _sd_spoof_need=0
    _sd_spoof_sample=""
    sentinel=""
    sd_pick_sentinel_v && sentinel=$_sd_rv
    ms=$((celsius * 1000))

    _sd_spoof_fallback=0
    if [ "$scope" = core ]; then
        _sd_cand=0
        for e in $_sd_zones; do
            z=${e%%:*}
            t=${e#*:}
            if [ -n "$sentinel" ] && [ "$z" = "$sentinel" ]; then
                continue
            fi
            sd_zone_in_scope "$t" core && { _sd_cand=1; break; }
        done
        [ "$_sd_cand" = 1 ] || _sd_spoof_fallback=1
    fi

    # 这一轮实际挂过哪些节点：撤销时按清单走。
    # 只看 scope 会漏掉 fallback 放行的那批（它们本来就在 scope 之外），关掉后温度还是假的。
    lf="$SD_RUN/spoof.$scope.list"
    : >"$lf" 2>/dev/null

    for e in $_sd_zones; do
        z=${e%%:*}
        t=${e#*:}
        if [ "$scope" != batt ] && [ -n "$sentinel" ] && [ "$z" = "$sentinel" ]; then
            continue
        fi
        if ! sd_zone_in_scope "$t" "$scope"; then
            if [ "$_sd_spoof_fallback" = 1 ] && _sd_spoof_fallback_ok "$t"; then
                :
            else
                if [ "${#_sd_spoof_sample}" -lt 120 ]; then
                    if sd_zone_is_not_temp "$t"; then
                        _sd_spoof_sample="$_sd_spoof_sample ${t:-空}→非温度"
                    elif sd_zone_is_hot_load "$t"; then
                        # 热源是被热保护挡掉的，不是分类问题；只打分类会让人以为 zones 表写错了。
                        _sd_spoof_sample="$_sd_spoof_sample ${t:-空}→热源跳过"
                    else
                        sd_zone_class "$t"
                        _sd_spoof_sample="$_sd_spoof_sample ${t:-空}→$_sd_zc"
                    fi
                fi
                continue
            fi
        fi
        if ! sd_read1 "$z/temp"; then
            _sd_spoof_need=$((_sd_spoof_need + 1))
            [ "${#_sd_spoof_sample}" -lt 120 ] &&
                _sd_spoof_sample="$_sd_spoof_sample ${t:-空}→温度读不到"
            continue
        fi
        _sd_spoof_total=$((_sd_spoof_total + 1))

        # 只在这个温区还没被伪装时取备份：已经挂着的话 temp 读到的是自己写的假值。
        if [ ! -f "$SD_RUN/$(basename "$z").real" ] || ! sd_spoof_file "$z"; then
            _sd_diag_temp "$z" >"$SD_RUN/$(basename "$z").real" 2>/dev/null
        fi
        sd_zone_temp_unit "$z"
        case "$_sd_tu" in
            d1) ms=$((celsius * 10)) ;;
            c)  ms=$celsius ;;
            *)  ms=$((celsius * 1000)) ;;
        esac

        umount -l "$z/temp" 2>/dev/null
        tf="$spd/$(basename "$z").temp"
        if ! printf '%s\n' "$ms" >"$tf" 2>/dev/null; then
            tf="$SD_RUN/$(basename "$z").temp"
            if ! printf '%s\n' "$ms" >"$tf" 2>/dev/null; then
                sd_err thermal "写临时文件失败: $(basename "$z")"
                fail=$((fail + 1))
                continue
            fi
        fi
        chmod 644 "$tf" 2>/dev/null
        umount -l "$z/temp" 2>/dev/null
        if mount -o bind "$tf" "$z/temp" 2>/dev/null \
           || mount --bind "$tf" "$z/temp" 2>/dev/null; then
            n=$((n + 1))
            printf '%s\n' "$z" >>"$lf" 2>/dev/null
            sd_dbg thermal "  ok $(basename "$z") ($t) → ${celsius}℃（编码 $_sd_tu）"
        else
            fail=$((fail + 1))
            sd_warn thermal "  挂载失败: $(basename "$z") ($t)"
        fi
    done

    _sd_spoof_fail=$fail
    sd_info thermal "伪装 $scope → ${celsius}℃，命中 $n，失败 $fail，哨兵=$(basename "${sentinel:-none}")"
    [ "$n" -gt 0 ]
}

sd_spoof_clear_scope() {
    local e z t n=0 lf="$SD_RUN/spoof.$1.list"
    # 先按清单收：scope 命中的和 fallback 放行的都在里面，漏一个就关不干净。
    if [ -s "$lf" ]; then
        while IFS= read -r z; do
            [ -n "$z" ] || continue
            { umount "$z/temp" 2>/dev/null || umount -l "$z/temp" 2>/dev/null; } && n=$((n + 1))
            sd_spoof_unlink "$z"
        done <"$lf"
        : >"$lf" 2>/dev/null
    fi
    # 清单可能是旧版本写的（没有这个文件），再按 scope 扫一遍兜底
    _sd_zones_ready
    for e in $_sd_zones; do
        z=${e%%:*}
        t=${e#*:}
        sd_zone_in_scope "$t" "$1" || continue
        { umount "$z/temp" 2>/dev/null || umount -l "$z/temp" 2>/dev/null; } && n=$((n + 1))
        sd_spoof_unlink "$z"
    done
    rm -f "$lf" 2>/dev/null
    sd_info thermal "撤销 $1 伪装，解除 $n 个节点"
    _sd_spoof_reapply_others "$1"
}

# 关掉一个 scope 不能顺手把另一个还开着的 scope 拔掉：core 走 fallback 时挂的正是
# noncore 那批节点，两份清单重叠，按清单收 core 会把 noncore 的挂载一起卸掉。
# 清完按状态把还开着的 scope 重挂一遍；温度按它自己的设定，不会被 core 的值带走。
_sd_spoof_reapply_others() {
    local s v
    for s in core noncore batt; do
        [ "$s" = "$1" ] && continue
        case "$s" in
            core)    v=${_st_core_temp:-off} ;;
            noncore) v=${_st_noncore_temp:-off} ;;
            batt)    v="${_sd_batt_sp_last:-}" ;;
            *)       continue ;;
        esac
        case "$v" in ''|off|*[!0-9]*) continue ;; esac
        [ "$s" = batt ] && [ "${_sd_batt_sp_on:-0}" != 1 ] && continue
        sd_spoof_apply "$s" "$v" >/dev/null 2>&1
    done
    return 0
}

sd_spoof_clear() {
    local e n=0
    _sd_zones_ready
    for e in $_sd_zones; do
        { umount "${e%%:*}/temp" 2>/dev/null || umount -l "${e%%:*}/temp" 2>/dev/null; } \
            && n=$((n + 1))
    done
    rm -f "$SD_RUN"/*.temp "$SD_RUN"/*.real "$SD_RUN"/spoof.*.list 2>/dev/null
    rm -f "$SD_SPOOF_DEF"/*.temp 2>/dev/null
    [ -n "$SD_SPOOF_DIR" ] && rm -f "$SD_SPOOF_DIR"/*.temp 2>/dev/null
    rmdir "$SD_SPOOF_DEF" 2>/dev/null
    [ -n "$SD_SPOOF_DIR" ] && rmdir "$SD_SPOOF_DIR" 2>/dev/null
    sd_info thermal "撤销全部伪装，解除 $n 个节点"
}

_sd_emul_last=""
_sd_emul_ok=-1

# 壳温总入口的薄封装：真正的实现在 plat/shell.sh（三路径写入 + 回读校验）。
sd_shell_emul() {
    local rc
    sd_shell_apply "$1"; rc=$?
    # 「写进去了」不等于「生效」：回读没通过时 _sd_sh_ok=0，面板不能显示已改写。
    if [ "$rc" = 0 ] && [ "${_sd_sh_ok:-1}" = 1 ]; then _sd_emul_ok=1; else _sd_emul_ok=0; fi
    return $rc
}

_sd_batt_sp_last=""
_sd_batt_sp_on=0

sd_spoof_batt_off() {
    local e z t n=0 pending=0
    _sd_zones_ready
    for e in $_sd_zones; do
        z=${e%%:*}; t=${e#*:}
        sd_zone_in_scope "$t" batt || continue
        sd_spoof_file "$z" || continue
        # 仅解除本模块的绑定，失败时保留记录。
        if [ ! -e "$z/temp" ]; then pending=1; continue; fi
        if [ "$_sd_sf" -ef "$z/temp" ]; then
            if ! umount "$z/temp" 2>/dev/null && ! umount -l "$z/temp" 2>/dev/null; then
                pending=1; continue
            fi
            if [ "$_sd_sf" -ef "$z/temp" ]; then pending=1; continue; fi
            n=$((n + 1))
        fi
        sd_spoof_unlink "$z"
    done
    if [ "$pending" = 1 ]; then
        _sd_batt_sp_on=1; _sd_batt_sp_last=""
        sd_warn thermal "电池温区尚未完全恢复，保留记录"
        return 1
    fi
    _sd_batt_sp_last=""
    _sd_batt_sp_on=0
    [ "$n" -gt 0 ] && sd_dbg thermal "撤销电池温区伪装 $n 个"
    return 0
}

sd_batt_sp_guard() {
    local want _bs
    # charge 模式由 sd_charge_tick 自己管电池温区（目标 = min(壳温, 34)）。
    [ "${_st_temp_mode:-}" = charge ] && return 0
    want=${_st_batt_spoof:-off}
    case "$want" in
        ''|off|0)
            [ "${_sd_batt_sp_on:-0}" = 1 ] && sd_spoof_batt_off
            return 0 ;;
        *[!0-9]*) sd_spoof_batt_off; return 1 ;;
    esac
    [ "$want" -ge 20 ] && [ "$want" -le 45 ] || { sd_spoof_batt_off; return 1; }
    [ "${_st_temp_mode:-}" = off ] && { sd_spoof_batt_off; return 0; }

    # 真实温度到线就撤销：伪装把系统看到的电池温度压低，系统就不主动降流，
    # 最后只能由充电 IC / 电池保护板硬件拉闸——功率从 60W+ 掉到 30-40W 且不会自己恢复。
    #
    # 日常/游戏这条线是 44℃，不是充电时的 40℃：撤销伪装后系统立刻读到真值，
    # 游戏（尤其边充边玩）会直接弹「设备温度过高」。历史教训：3.2.27 用 42℃ 就弹，
    # 3.2.29 抬到 44 才安静；44 仍能在 45~46℃ 硬件拉闸前收手。
    # `batt stop <0|36-50>` 可调，0 = 不熔断。
    _sd_clamp "${_st_batt_stop:-44}" 0 50 44; _bs=$_sd_rv
    if ! sd_batt_temp_v; then
        sd_spoof_batt_off
        return 1
    fi
    local real="$_sd_rv"
    if [ "$_bs" -gt 0 ] && [ "$real" -ge "$_bs" ]; then
        if [ "${_sd_batt_sp_on:-0}" = 1 ]; then
            sd_spoof_batt_off || return 1
            sd_warn thermal "电池真实 ${real}℃ ≥ ${_bs}℃，撤销电池温区伪装（交还原厂，避免硬件拉闸）"
        fi
        return 1
    fi

    [ "$want" = "$_sd_batt_sp_last" ] && [ "${_sd_batt_sp_on:-0}" = 1 ] && return 0
    if sd_spoof_apply batt "$want" >/dev/null 2>&1; then
        _sd_batt_sp_last=$want
        _sd_batt_sp_on=1
    fi
    return 0
}

sd_spoof_request() {
    [ -d "$SD_RUN" ] || mkdir -p "$SD_RUN" 2>/dev/null
    : >"$SD_SPOOF_FLAG" 2>/dev/null
}

sd_spoof_pending() {
    [ -f "$SD_SPOOF_FLAG" ] || return 0
    local c nc ok=1 n=0
    read -r n 2>/dev/null <"$SD_SPOOF_FLAG"
    case "$n" in ''|*[!0-9]*) n=0 ;; esac

    c=${_st_core_temp:-off}
    case "$c" in ''|off) ;; *)
        sd_valid_temp "$c" && sd_spoof_apply core "$c" || ok=0 ;;
    esac
    nc=${_st_noncore_temp:-off}
    case "$nc" in ''|off) ;; *)
        sd_valid_temp "$nc" && sd_spoof_apply noncore "$nc" || ok=0 ;;
    esac

    if [ "$ok" = 1 ]; then
        rm -f "$SD_SPOOF_FLAG" 2>/dev/null
        sd_info thermal "守护补齐伪装请求（core=${c:-off} noncore=${nc:-off}）"
    elif [ "$n" -ge 8 ]; then
        rm -f "$SD_SPOOF_FLAG" 2>/dev/null
        sd_warn thermal "伪装请求连续 8 次无法落地，已放弃；用 diag 看温区是否可读"
    else
        printf '%s\n' "$((n + 1))" >"$SD_SPOOF_FLAG" 2>/dev/null
    fi
    return 0
}

# /my_stock 与 /my_product 是 ColorOS 14+ 新起的配置分区，OPPO 把一半温控表挪到了这里。
SD_CFG_DIRS="/vendor/etc /odm/etc /my_stock/etc /my_product/etc /system/vendor/etc /system/system_ext/etc /vendor/qti/etc"
