#!/system/bin/sh
# 配置改写

# 覆盖层里真正能挂出去的文件数。
sd_ovr_file_count() {
    local n
    n=$(find "$SD_OVERRIDES" -type f 2>/dev/null | wc -l | tr -d ' ')
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    printf '%s' "$n"
}

sd_count_tags() { grep -o '<[/]*[A-Za-z_]' "$1" 2>/dev/null | wc -l | tr -d ' '; }

sd_xml_balanced() {
    local o c
    o=$(grep -o '<[A-Za-z_][^<>]*>' "$1" 2>/dev/null | grep -vcE '/[[:space:]]*>$')
    c=$(grep -o '</[A-Za-z_][^<>]*>' "$1" 2>/dev/null | wc -l | tr -d ' ')
    case "$o" in ''|*[!0-9]*) o=0 ;; esac
    case "$c" in ''|*[!0-9]*) c=0 ;; esac
    [ "$o" = "$c" ]
}

# 不少 ROM 的温控 XML 带 UTF-8 BOM（EF BB BF），head -c 1 取到的是 0xEF。

sd_xml_lead_ok() {
    local c
    c=$(head -c 1 "$1" 2>/dev/null)
    [ "$c" = "<" ] && return 0
    if command -v od >/dev/null 2>&1; then
        [ "$(head -c 3 "$1" 2>/dev/null | od -An -tx1 2>/dev/null | tr -d ' \n')" = "efbbbf" ] || return 1
    fi
    [ "$(tail -c +4 "$1" 2>/dev/null | head -c 1)" = "<" ]
}

# 取参考文件的 SELinux 上下文。

sd_file_ctx() {
    local c
    [ -n "$SD_CTX_OVERRIDE" ] && { printf '%s' "$SD_CTX_OVERRIDE"; return 0; }
    c=$(ls -Zd "$1" 2>/dev/null | grep -o 'u:object_r:[A-Za-z0-9_]*:s[0-9]*' | head -n 1)
    [ -n "$c" ] && { printf '%s' "$c"; return 0; }
    c=$(ls -Zd "${1%/*}" 2>/dev/null | grep -o 'u:object_r:[A-Za-z0-9_]*:s[0-9]*' | head -n 1)
    [ -n "$c" ] && { printf '%s' "$c"; return 0; }
    return 1
}

# toybox 的 chcon 不认 GNU 的 --reference，直接调用必然失败（日志里"3/3 chcon 失败"就是这条）。

sd_chcon_ref() {
    local ctx
    chcon --reference="$1" "$2" 2>/dev/null && return 0
    ctx=$(sd_file_ctx "$1") || return 1
    chcon "$ctx" "$2" 2>/dev/null
}

# chmod / chown 的 --reference 同样是 GNU 扩展，toybox 不认时退回显式值。

sd_chmod_ref() {
    local m
    chmod --reference="$1" "$2" 2>/dev/null && return 0
    m=$(stat -c %a "$1" 2>/dev/null) || return 1
    [ -n "$m" ] && chmod "$m" "$2" 2>/dev/null
}

sd_chown_ref() {
    local ug
    chown --reference="$1" "$2" 2>/dev/null && return 0
    ug=$(stat -c '%u:%g' "$1" 2>/dev/null) || return 1
    [ -n "$ug" ] && chown "$ug" "$2" 2>/dev/null
}

sd_verify_xml() {
    local a b
    [ -s "$2" ] || { sd_warn override "校验失败(空文件): $2"; return 1; }
    sd_xml_lead_ok "$2" || { sd_warn override "校验失败(非 XML): $2"; return 1; }
    sd_xml_balanced "$1" || { sd_warn override "校验失败(原件不配平，拒绝): $1"; return 1; }
    sd_xml_balanced "$2" || { sd_warn override "校验失败(产物不配平): $2"; return 1; }
    a=$(sd_count_tags "$1")
    b=$(sd_count_tags "$2")
    [ "$a" = "$b" ] || { sd_warn override "校验失败(标签数 $a → $b): $2"; return 1; }
    return 0
}

sd_verify_json() {
    local a b
    [ -s "$2" ] || return 1
    a=$(grep -o '[{}]' "$1" 2>/dev/null | wc -l | tr -d ' ')
    b=$(grep -o '[{}]' "$2" 2>/dev/null | wc -l | tr -d ' ')
    [ "$a" = "$b" ] || { sd_warn override "校验失败(括号数 $a → $b): $2"; return 1; }
    return 0
}

sd_xf_hightemp() {
    local names
    # 这条规则把文件里所有 xxx="true" 都翻成 false，不区分属性含义。
    # 先把属性名统计出来写日志：真机上出现「该保护的没保护」时，能一眼看出翻过哪些开关。
    names=$(grep -o '[A-Za-z_]\{1,\}="true"' "$1" 2>/dev/null | sort -u | sed 's/="true"//' | tr '\n' ' ')
    [ -n "$names" ] && sd_info override "高温保护翻转: ${names}"
    sed -e 's/\([A-Za-z_]\{1,\}="\)true\("\)/\1false\2/g' -e 's/>true</>false</g' "$1" 2>/dev/null >"$2"
}

sd_xf_control() {
    sed 's/\([A-Za-z_]\{1,\}="\)true\("\)/\1false\2/g' "$1" 2>/dev/null >"$2"
}

# 温度等级 → 帧率表。目标是「不管多热都按这台机自己的最高档跑」，不是硬写某个数字：
#   原厂 120/90/60 的 120Hz 屏，改成 144 是越界值，部分 ROM 拿不到该档会回落到 90，
#   反而比原厂更卡（Find X9 系列 120Hz、一加 13T 120Hz 都踩得到）。
# 取文件里已有的最大值当目标：原厂给的档位一定是这台机验证过的，且不会跨过硬件上限。
sd_xf_fps() {
    local max
    max=$(grep -o 'fps="[0-9.]\{1,\}"' "$1" 2>/dev/null |
          sed 's/^fps="//; s/"$//' | sort -n | tail -1)
    case "$max" in
        ''|*[!0-9.]*)
            # 没有 fps 属性：原样复制，让上层按「无差异」计，不报失败。
            cp -f "$1" "$2" 2>/dev/null
            return 0 ;;
    esac
    sed "s/fps=\"[0-9.]\{1,\}\"/fps=\"$max\"/g" "$1" 2>/dev/null >"$2"
}

sd_xf_legacy() {
    sed '/[Ee]nable/ s/>1</>0</g' "$1" 2>/dev/null >"$2"
}

sd_xf_chargejson() {
    sed 's/150,450\]/150,550]/g' "$1" 2>/dev/null >"$2"
}

sd_xf_qega() {
    # 取样点只在电池伪装打开时才指向 battery。
    local sn=xo-therm
    [ "$(sd_state_get batt_spoof off)" != off ] && sn=battery
    sed \
        -e "s/\(SkinTemperatureNode:[[:space:]]*\)xo-therm/\1$sn/" \
        -e '/^100001/s/^100001\([[:space:]]\{1,\}\)hok[[:space:]]\{1,\}48000[[:space:]]\{1,\}1200/180001\1hok         55000          2000/' \
        -e '/^0[[:space:]]\{1,\}adaptive/s/50000/55000/' \
        "$1" 2>/dev/null >"$2"
}

# 返回值：0 改写完成；2 主动跳过（格式不像温度曲线，保持原厂）；1 真失败

sd_xf_curve() {
    local n
    # 先数「三列整数」的行：一条都没有说明不是这个格式，原样保留，别乱动。
    n=$(awk -F, '/^[0-9]+,[0-9]+,[0-9]+$/ {n++} END{print n+0}' "$2" 2>/dev/null)
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    [ "$n" -gt 0 ] || return 2
    # 列语义探测：首列是 0.1℃ 量级的温度轴。
    awk -F, 'BEGIN{ok=1;n=0;nz=0;mx=0;prev=-1;dir=0}
        /^[0-9]+,[0-9]+,[0-9]+$/ {
            v=$1+0; n++
            if (v>600) { ok=0; next }
            if (v==0) next
            if (nz>0) {
                if (v>prev) { if (dir<0) ok=0; dir=1 }
                else if (v<prev) { if (dir>0) ok=0; dir=-1 }
            }
            prev=v; nz++
            if (v>mx) mx=v
        }
        END{ if (n==0 || nz<2 || mx<100) ok=0; exit ok?0:1 }' "$2" 2>/dev/null || return 2
    awk -F, -v off="$1" 'BEGIN{OFS=","}
        /^[0-9]+,[0-9]+,[0-9]+$/ { $1=$1+off; if ($1>600) $1=600; print; next }
        { print }' "$2" 2>/dev/null >"$3"
}

sd_transform() {
    local src="$1" dst="$2" tmp rc=1 kind=xml bk
    tmp="$dst.sdtmp"

    # 源读不到（分区缺项、inode 已失效）属于环境问题，不是模块故障：按「跳过」计，
    # 不能 return 0——那会被统计成「改写成功」，日志里就出现「改写 12 个」但产物为空。
    [ -r "$src" ] || return 2

    bk="$SD_BACKUP$src"
    if [ ! -f "$bk" ]; then
        mkdir -p "$(dirname "$bk")" 2>/dev/null
        # 备份是给用户手取的存档（$SD_DATA/backup$src），模块不会自动回滚它。
        cp -p "$src" "$bk" 2>/dev/null || sd_warn override "备份失败: $src"
    fi
    mkdir -p "$(dirname "$dst")" 2>/dev/null

    case "${src##*/}" in
        sys_high_temp_protect_*.xml)   sd_xf_hightemp "$src" "$tmp"; rc=$? ;;
        sys_thermal_control_config*.xml) sd_xf_control "$src" "$tmp"; rc=$? ;;
        thermallevel_to_fps.xml)       sd_xf_fps "$src" "$tmp"; rc=$? ;;
        sys_thermal_config.xml)        sd_xf_legacy "$src" "$tmp"; rc=$? ;;
        devices_config.json)           kind=json; sd_xf_chargejson "$src" "$tmp"; rc=$? ;;
        QEGA_Config.txt)               kind=text; sd_xf_qega "$src" "$tmp"; rc=$? ;;
        charging_*.txt)                kind=text; sd_xf_curve "$(sd_state_int curve_offset 120 0 300)" "$src" "$tmp"; rc=$? ;;
        *) return 1 ;;
    esac

    if [ "$rc" -ne 0 ]; then
        rm -f "$tmp"
        # 2 = 主动跳过：格式不是温度曲线，保持原厂，不算故障。
        [ "$rc" = 2 ] && { sd_warn override "跳过改写(格式不符): $src"; return 2; }
        sd_err override "改写失败: $src"
        return 1
    fi

    case "$kind" in
        xml)   sd_verify_xml "$src" "$tmp" || { rm -f "$tmp"; return 1; } ;;
        json)  sd_verify_json "$src" "$tmp" || { rm -f "$tmp"; return 1; } ;;
        text)  [ -s "$tmp" ] || { rm -f "$tmp"; return 1; } ;;
        empty) [ -f "$tmp" ] || { rm -f "$tmp"; return 1; } ;;
    esac

    # 产物和原件逐字节相同 = 这次什么也没改到（格式不匹配、目标串不存在、或这份配置本来就是这个值）。
    if cmp -s "$tmp" "$src"; then
        rm -f "$tmp"
        # 两种可能：这份配置本来就是这个值（正常），或者改写规则压根没命中（格式不匹配）。
        sd_warn override "改写无差异: $src（目标值已是期望值，或格式不匹配）"
        return 3
    fi

    mv -f "$tmp" "$dst" 2>/dev/null || { rm -f "$tmp"; return 1; }
    return 0
}

sd_fingerprint() {
    local vc off
    # 规范键名是 versionCode（Magisk/KernelSU 都按这个读），旧版曾写成全小写，这里两个都试一次，升级过程中不会因为读到空值把指纹打成 0。
    vc=$(sd_prop_get versionCode)
    [ -n "$vc" ] || vc=$(sd_prop_get versioncode)
    off=$(sd_state_int curve_offset 120 0 300)
    # batt_spoof 也要进指纹：它决定 SkinTemperatureNode 指向哪个温区，
    # 不进指纹的话切换开关后覆盖层不会重建。
    printf '%s-%s-%s-%s-%s' \
        "$(getprop ro.build.display.id)" \
        "$(getprop ro.build.version.security_patch)" \
        "${vc:-0}" "$off" "$(sd_state_get batt_spoof off)"
}

# 产物自检：改写只是文本替换，语义可能被改坏。

sd_override_selftest() {
    local f s n m
    find "$SD_OVERRIDES" -type f -name 'sys_high_temp_protect_*.xml' 2>/dev/null |
        while IFS= read -r f; do
            s=$(grep -c '="true"' "$f" 2>/dev/null)
            [ "${s:-0}" = 0 ] || sd_warn override "自检: ${f#"$SD_OVERRIDES"/} 仍有 $s 处 true"
        done
    find "$SD_OVERRIDES" -type f -name 'charging_*.txt' 2>/dev/null |
        while IFS= read -r f; do
            s="$SD_BACKUP/${f#"$SD_OVERRIDES"/}"
            [ -f "$s" ] || continue
            n=$(wc -l <"$s" 2>/dev/null | tr -d ' ')
            m=$(wc -l <"$f" 2>/dev/null | tr -d ' ')
            [ "$n" = "$m" ] || sd_warn override "自检: ${f#"$SD_OVERRIDES"/} 行数 $n → $m"
        done
    return 0
}

sd_build_overrides() {
    local fp base f rel lf ok skip fail same _fc
    fp=$(sd_fingerprint)

    # 用户用 `action.sh overrides off` 关掉配置改写时，一个文件也不生成。
    if [ "$(sd_state_get overrides_off 0)" = 1 ]; then
        sd_info override "配置改写已关闭(overrides off)，跳过生成"
        return 0
    fi

    case "$SD_OVERRIDES" in
        ""|/|/files) sd_err override "覆盖层路径异常($SD_OVERRIDES)，中止"; return 1 ;;
    esac

    # 指纹相同只是「同一份系统配置」，不代表覆盖层还在：模块更新会把 $MODDIR/files 整个换掉，built.id 却留在 /data；上一次生成中途失败（分区没就绪。
    _fc=$(sd_ovr_file_count)
    if [ -f "$SD_BUILT" ] && [ "$(cat "$SD_BUILT" 2>/dev/null)" = "$fp" ]; then
        if [ "$_fc" -gt 0 ]; then
            sd_info override "配置已是最新($fp)，沿用 $_fc 个文件"
            return 0
        fi
        sd_warn override "指纹一致但覆盖层是空的（只有目录残骸），重建"
    fi

    sd_info override "开始生成，指纹=$fp"
    rm -rf "$SD_OVERRIDES"
    mkdir -p "$SD_OVERRIDES" "$SD_RUN" 2>/dev/null

    lf="$SD_RUN/ovr.list"
    for base in $SD_CFG_DIRS; do
        [ -d "$base" ] || continue
        # 用文件重定向而不是管道：管道会让 while 落进子 shell，计数全丢。
        find "$base" -maxdepth 2 -type f \( \
            -name 'sys_high_temp_protect_*.xml' -o \
            -name 'sys_thermal_control_config*.xml' -o \
            -name 'thermallevel_to_fps.xml' -o \
            -name 'sys_thermal_config.xml' -o \
            -name 'devices_config.json' -o \
            -name 'QEGA_Config.txt' -o \
            -name 'charging_*.txt' \
            \) 2>/dev/null >"$lf"
        ok=0; skip=0; fail=0; same=0
        while IFS= read -r f; do
            rel="${f#/}"
            sd_transform "$f" "$SD_OVERRIDES/$rel"
            case $? in
                0) ok=$((ok + 1)) ;;
                2) skip=$((skip + 1)) ;;
                3) same=$((same + 1)) ;;
                *) fail=$((fail + 1)) ;;
            esac
        done <"$lf"
        [ $((ok + skip + same + fail)) -gt 0 ] &&
            sd_info override "${base#/}: 改写 $ok · 无差异 $same · 跳过 $skip · 失败 $fail"
    done
    rm -f "$lf" 2>/dev/null

    sd_override_selftest

    printf '%s' "$fp" 2>/dev/null >"$SD_BUILT"
    sd_info override "扫描: $(for _d in $SD_CFG_DIRS; do [ -d "$_d" ] && printf '%s ' "${_d#/}"; done)"
    _fc=$(sd_ovr_file_count)
    if [ "$_fc" -eq 0 ]; then
        # 0 个产物不是「成功」：要么本机确实没有这些配置，要么这一轮 /vendor、/odm 还没挂上读不到源。
        sd_warn override "生成结果为空：本机没有可改写的配置，或本轮源文件不可读"
    else
        sd_info override "生成完成，文件数=$_fc"
    fi
}

SD_NM_ROOT="$MODDIR/system"
SD_NM_LIST="$SD_DATA/nm.list"
