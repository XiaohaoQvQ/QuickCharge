#!/system/bin/sh
# 通用工具

sd_file_sum() {
    local f="$1" h="" m=""
    [ -f "$f" ] || { printf '缺失'; return 0; }
    h=$(md5sum "$f" 2>/dev/null | cut -c1-8)
    [ -n "$h" ] || h=$(cksum "$f" 2>/dev/null | awk '{printf "%08x", $1}')
    m=$(date -r "$f" '+%m-%d %H:%M' 2>/dev/null)
    [ -n "$m" ] || m=$(stat -c %y "$f" 2>/dev/null | cut -c6-16)
    printf '%s@%s' "${h:-?}" "${m:-?}"
}

# 一份可比较的代码身份：守护启动时写进 run/daemon.ver，之后随时拿磁盘上的现算值来比。

sd_code_ver() {
    local m s
    m="${MODDIR:-${SD_MODDIR:-}}"
    [ -n "$m" ] && [ -f "$m/service.sh" ] || { printf 'unknown'; return 0; }
    s="service.sh=$(sd_file_sum "$m/service.sh") lib/qc.sh=$(sd_file_sum "$m/lib/qc.sh")"
    [ -f "$m/bin/qcmon" ] && s="$s bin/qcmon=$(sd_file_sum "$m/bin/qcmon")"
    printf '%s' "$s"
}

_sd_uptime() {
    local u="" rest=""
    read -r u rest 2>/dev/null </proc/uptime || u=""
    case "$u" in
        ''|*[!0-9.]*)
            u=$(cat /proc/uptime 2>/dev/null)
            u=${u%% *}
            ;;
    esac
    u=${u%%.*}
    case "$u" in ''|*[!0-9]*) u=0 ;; esac
    _sd_rv=$u
}

sd_boot_ts() {
    local up now
    _sd_uptime
    up=$_sd_rv
    now=$(date +%s 2>/dev/null) || now=0
    [ "${now:-0}" -gt 0 ] || { printf '0'; return 0; }
    [ "$up" -gt 0 ] || { printf '0'; return 0; }
    printf '%s' $((now - up))
}

sd_file_mtime() {
    local t
    t=$(stat -c %Y "$1" 2>/dev/null) || t=""
    case "$t" in
        ''|*[!0-9]*) t=$(date +%s 2>/dev/null || printf '0') ;;
    esac
    printf '%s' "$t"
}

# 单调时钟（秒）。
qc_up() {
    local u=""
    # 单测用：模拟「上一次开机写入的时间戳」与「本次开机的 uptime」。
    # 必须显式 SD_TESTING=1 才认——只看 SD_FAKE_UP 的话，模块从安装器/管理器
    # 继承的环境里万一有同名变量，所有时间基准都会跟着错。
    if [ "${SD_TESTING:-}" = 1 ] && [ -n "${SD_FAKE_UP:-}" ]; then
        printf '%s' "${SD_FAKE_UP%%.*}"; return 0
    fi
    read -r u _ 2>/dev/null </proc/uptime || u=""
    [ -n "$u" ] || u=$(cat /proc/uptime 2>/dev/null)
    u=${u%% *}
    u=${u%%.*}
    case "$u" in ''|*[!0-9]*) u=0 ;; esac
    printf '%s' "$u"
}

# 本次开机的唯一标识。
qc_boot_id() {
    local b="" f="${SD_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}"
    if [ -r "$f" ]; then
        # 不要写 `|| b=""`：没有结尾换行的文件（容器里的 boot_id 就是）read 返回非 0，但 b 已经读到值了，跟着清空会把「有 boot_id」变成「没有」。
        IFS= read -r b <"$f" 2>/dev/null
        [ -n "$b" ] || b=""
    fi
    b=${b%"$SD_CR"}
    printf '%s' "$b"
}

# 取文件里的 boot= 值（可能为空：3.2.2 及更早写的文件没有这一项）。
qc_phase_boot() {
    sed -n 's/.*[[:space:]]boot=\([^[:space:]]\{6,\}\).*/\1/p; s/^boot=\([^[:space:]]\{6,\}\).*/\1/p' \
        "${1:-$SD_DATA/phase.pfs}" 2>/dev/null | head -1
}

# $1 = 带 up= / boot= 标记的文件。
qc_phase_fresh() {
    local f="${1:-$SD_DATA/phase.pfs}" up now bid cbid
    [ -f "$f" ] || return 1
    bid=$(qc_phase_boot "$f")
    cbid=$(qc_boot_id)
    if [ -n "$bid" ] && [ -n "$cbid" ]; then
        [ "$bid" = "$cbid" ]
        return $?
    fi
    up=$(sed -n 's/^up=\([0-9]\{1,\}\).*/\1/p' "$f" 2>/dev/null | head -1)
    # up= 不一定在行首（旧格式 at= 在前），再按「空白 + up=」找一次
    [ -n "$up" ] || up=$(sed -n 's/.*[[:space:]]up=\([0-9]\{1,\}\).*/\1/p' "$f" 2>/dev/null | head -1)
    # 3.2 之前的 .boot_id 就是一行裸 uptime（没有 up= 前缀）。
    [ -n "$up" ] || up=$(sed -n 's/^\([0-9]\{1,\}\)$/\1/p' "$f" 2>/dev/null | head -1)
    if [ -z "$up" ]; then
        now=$(sd_boot_ts)
        [ "${now:-0}" -gt 0 ] || return 0
        [ "$(sd_file_mtime "$f")" -ge "$now" ]
        return $?
    fi
    now=$(qc_up)
    [ "$now" -ge "$up" ] || return 1
    # 旧格式（没有 boot=）只能看 up=。
    [ $((now - up)) -le 86400 ] || return 1
    return 0
}

sd_valid_temp() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    [ "$1" -ge 20 ] && [ "$1" -le 100 ]
}

sd_read1() {
    local v=""
    [ -e "$1" ] || return 1
    # 热路径：read 是 shell 内建，不像 $(tr ...) 那样每次 fork 一个进程。
    IFS= read -r v <"$1" 2>/dev/null || :
    v=${v%"$SD_CR"}
    # 极少数节点没有换行结尾，read 会返回非 0 但仍赋值，所以按内容判断；真读到空内容时再用 tr 兜底（不常见，且只在异常节点上发生）。
    if [ -z "$v" ] && [ -s "$1" ]; then
        v=$(tr -d ' \t\r\n' <"$1" 2>/dev/null) || return 1
    fi
    # 去两端空白，纯参数展开，不 fork
    while :; do case "$v" in " "*|"	"*) v=${v#?} ;; *) break ;; esac; done
    while :; do case "$v" in *" "|*"	") v=${v%?} ;; *) break ;; esac; done
    [ -n "$v" ] || return 1
    _sd_rv=$v
    return 0
}

_sd_clamp() {
    local v="$1"
    case "$v" in ''|*[!0-9]*) _sd_rv="$4"; return 0 ;; esac
    if [ "$v" -lt "$2" ] || [ "$v" -gt "$3" ]; then
        _sd_rv="$4"
        return 0
    fi
    _sd_rv="$v"
}

sd_uv_norm() {
    local v="$1"
    case "$v" in ''|*[!0-9-]*) _sd_rv=$v; return 1 ;; esac
    if [ "$v" -gt 0 ] && [ "$v" -lt 20000 ]; then
        local t=$((v * 1000))
        if [ "$t" -ge 100000 ] && [ "$t" -le 30000000 ]; then _sd_rv=$t; return 0; fi
    fi
    _sd_rv=$v
    return 0
}

# 电流归一：统一到 µA。
# 不能按量级猜：usb/current_now 待机报 14000 是 µA（14mA），按「小于 20000 就是 mA」
# 去乘 1000 会变成 14A / 70W，日志和面板全被带偏。量级只用来确认「一定是 µA」。
_sd_cur_lock=""

# 电芯电流的单位判一次就锁住：见过 >12A 的原始读数，这个节点就只能是 µA
# （没有哪个电芯节点用 mA 报 12000）。锁存到 data/cur.unit，重启后照样认得。
_sd_cur_ua_locked() {
    local f="${SD_DATA:-}/cur.unit"
    [ "${_sd_cur_lock:-}" = ua ] && return 0
    local cached=""
    if [ -n "${SD_DATA:-}" ] && [ -f "$f" ]; then
        IFS= read -r cached <"$f" || :
        if [ "${cached%"$SD_CR"}" = ua ]; then _sd_cur_lock=ua; return 0; fi
    fi
    return 1
}

_sd_cur_ua_lock() {
    _sd_cur_ua_locked && return 0
    _sd_cur_lock=ua
    [ -n "${SD_DATA:-}" ] && printf 'ua\n' >"${SD_DATA}/cur.unit" 2>/dev/null
    return 0
}

# 充电中的小读数（≤12000）要不要按 mA 认。单看这一个数分不出来，要找旁证：
#  1. bcc_current 按节点名是 mA，与原始读数同量级（0.3~3 倍）→ 原始值也是 mA；
#  2. 电量 <85% 时充电电流不会长期低于 12mA（那只有 0.05W）→ 只可能是 mA 节点。
# 涓流只出现在临近满电，那时按 µA；等出现 >12A 的读数再锁死。不按调用次数计。
# 第 2 条要等充电状态持续 3 秒：刚插上电时状态已经是 Charging，电流却还没上来，
# 这个窗口里的 µA 小读数按 mA 认会被放大一千倍，而且会在本进程内锁存。
_sd_cur_chg_t0=""
_sd_cur_small_charging_ma() {
    local a="$1" bcc cap now
    [ "${_sd_cur_lock:-}" = ma ] && return 0
    if sd_read1 "$SD_OPLUS_CHG/bcc_current" 2>/dev/null; then
        bcc=${_sd_rv#-}
        case "$bcc" in
            ''|*[!0-9]*) ;;
            *)
                if [ "$bcc" -ge 50 ] && [ "$a" -ge $((bcc / 3)) ] && [ "$a" -le $((bcc * 3)) ]; then
                    _sd_cur_lock=ma
                    return 0
                fi ;;
        esac
    fi
    if sd_ps_attr_v capacity; then
        cap=$_sd_rv
        case "$cap" in ''|*[!0-9]*) return 1 ;; esac
        [ "$cap" -lt 85 ] || return 1
        now=$(qc_up)
        case "$now" in ''|*[!0-9]*) now=0 ;; esac
        if [ -z "${_sd_cur_chg_t0:-}" ] || [ $((now - ${_sd_cur_chg_t0:-0})) -gt 5 ]; then
            # 第一次见到充电，或起点是上一次插电留下的（中间拔过线、但没读过这类节点）
            _sd_cur_chg_t0=$now
            return 1
        fi
        [ $((now - ${_sd_cur_chg_t0:-0})) -ge 3 ] && { _sd_cur_lock=ma; return 0; }
        return 1
    fi
    return 1
}

sd_i_norm() {
    local p="$1" v="${2:-}" a
    case "$v" in ''|*[!0-9-]*) _sd_rv=$v; return 1 ;; esac
    a=${v#-}
    if [ "$a" -gt 100000 ]; then
        case "$p" in
            */battery/current_now|*/bms/current_now|*/battery/current_avg|*/battery/input_current_now) _sd_cur_ua_lock ;;
        esac
        _sd_rv=$v
        return 0
    fi
    case "$p" in
        */bcc_current|*/bcc_max|*/normal_current_now|*/step_charging_current|\
        */chg_current_max|*/input_current_limit|*/charger/current_max)
            _sd_rv=$((v * 1000)) ;;
        */battery/current_now|*/bms/current_now|*/battery/current_avg|*/battery/input_current_now)
            if _sd_cur_ua_locked || [ "$a" -gt 12000 ]; then
                _sd_cur_ua_lock
                _sd_rv=$v
            elif [ "${_sd_cur_lock:-}" = ma ]; then
                _sd_rv=$((v * 1000))
            else
                # 小读数两可：µA 节点涓流时报 8000 是 8mA，mA 节点快充时报 3000 是 3A。
                # 只在充电中、且有旁证时按 mA；其余按 Linux 口径 µA。
                sd_batt_status_v
                case "$_sd_rv" in
                    Charging) _sd_cur_small_charging_ma "$a" && _sd_rv=$((v * 1000)) || _sd_rv=$v ;;
                    # 拔线/停充：下一次插电重新计时，别拿上一次的起点当「已持续充电」
                    *) _sd_cur_chg_t0=""; _sd_rv=$v ;;
                esac
            fi ;;
        *) _sd_rv=$v ;;
    esac
    return 0
}

sd_prop_has_nul() {
    local f="$1"
    [ -f "$f" ] || return 1
    [ "$(tr -d '\000' <"$f" 2>/dev/null | wc -c)" -ne "$(wc -c <"$f" 2>/dev/null)" ]
}

# 有 NUL 就转回 UTF-8。

sd_prop_fix() {
    local f="${1:-$MODDIR/module.prop}" t enc="" ok=0
    sd_prop_has_nul "$f" || return 0
    mkdir -p "$SD_DATA" 2>/dev/null
    t="$SD_DATA/.prop.$$.tmp"
    if command -v iconv >/dev/null 2>&1; then
        for enc in UTF-16 UTF-16LE UTF-16BE; do
            iconv -f "$enc" -t UTF-8 "$f" >"$t" 2>/dev/null || continue
            [ -s "$t" ] || continue
            sd_prop_has_nul "$t" && continue
            # U+FFFD 说明编码猜错了，中文会变问号，宁可换下一种
            grep -q "$(printf '\357\277\275')" "$t" 2>/dev/null && continue
            ok=1; break
        done
    fi
    if [ "$ok" != 1 ]; then
        enc=""
        tr -d '\000' <"$f" >"$t" 2>/dev/null
        if [ -s "$t" ] && ! sd_prop_has_nul "$t"; then ok=1; fi
    fi
    if [ "$ok" = 1 ]; then
        cp -f "$f" "$f.utf16.bak" 2>/dev/null
        mv -f "$t" "$f" 2>/dev/null
        _sd_emit W prop "module.prop 不是 UTF-8（${enc:-删 NUL}），已转回，原件存为 module.prop.utf16.bak"
    fi
    rm -f "$t" 2>/dev/null
    return 0
}

# 统一走 -a：即使修复失败也不让 "Binary file ... matches" 混进版本号

sd_prop_get() {
    local k="$1" f="${2:-$MODDIR/module.prop}"
    [ -f "$f" ] || return 1
    sd_prop_fix "$f"
    grep -a "^$k=" "$f" 2>/dev/null | head -1 | cut -d= -f2-
}

# 模块更新检查开关：管理器（KSU / Magisk / APatch）只认 module.prop 的 updateJson 行。
# 关掉就把它注释掉，管理器扫描模块时读不到声明，自然不再提示更新；打开再恢复。
# 不改版本号、不动远端清单，任何管理器都能立刻生效（重新进模块页即可）。
sd_set_update_check() {
    local on="$1" f="${MODDIR:-}/module.prop"
    [ -n "${MODDIR:-}" ] && [ -f "$f" ] || { echo "找不到 module.prop"; return 1; }
    case "$on" in
        on|1)
            if grep -q '^updateJson=' "$f" 2>/dev/null; then
                sd_state_set upd_check 1
                echo "模块更新检查 -> 开启（管理器会检测新版本）"
                return 0
            fi
            if grep -q '^#updateJson=' "$f" 2>/dev/null; then
                sed -i 's|^#updateJson=|updateJson=|' "$f"
            else
                printf 'updateJson=https://github.com/XiaohaoQvQ/QuickCharge/releases/latest/download/update.json\n' >>"$f"
            fi
            grep -q '^updateJson=' "$f" 2>/dev/null || { echo "写入 module.prop 失败"; return 1; }
            sd_state_set upd_check 1
            echo "模块更新检查 -> 开启（管理器会检测新版本）" ;;
        off|0)
            sed -i 's|^updateJson=|#updateJson=|' "$f" 2>/dev/null
            sd_state_set upd_check 0
            echo "模块更新检查 -> 关闭（管理器不再检测）" ;;
        *) echo "用法: update on|off"; return 1 ;;
    esac
}

# 通道判定：两个包共用同一份脚本，靠 module.prop 的 channel 决定谁来跑。

sd_channel() {
    local c=""
    [ -n "${SD_CHANNEL:-}" ] || SD_CHANNEL=$(sd_prop_get channel)
    c=$SD_CHANNEL
    case "$c" in c|C) printf 'c' ;; *) printf 'shell' ;; esac
}

sd_use_c() {
    [ "$(sd_channel)" = c ] || return 1
    [ -x "$MODDIR/bin/qcmon" ] || return 1
    "$MODDIR/bin/qcmon" -v >/dev/null 2>&1
}

sd_temp_norm() {
    local v="$1"
    case "$v" in *.*) v=${v%%.*} ;; esac
    case "$v" in ''|*[!0-9-]*) return 1 ;; esac
    case "$v" in -*) return 1 ;; esac
    if [ "$v" -ge 2000 ]; then v=$((v / 1000))
    elif [ "$v" -ge 150 ]; then v=$((v / 10))
    fi
    [ "$v" -le 150 ] || return 1
    _sd_rv=$v
    return 0
}

_sd_batt_temp_norm() {
    sd_temp_norm "$1" || return 1
    [ "$_sd_rv" -ge 10 ] && [ "$_sd_rv" -le 120 ] || return 1
    return 0
}

SD_BATT_TEMP_NODES="${SD_PS}/battery/temp ${SD_PS}/mtk-battery/temp ${SD_PS}/mtk-gauge/temp ${SD_PS}/bms/temp"
SD_BATT_UEVENT_NODES="${SD_PS}/battery/uevent ${SD_PS}/mtk-gauge/uevent ${SD_PS}/bms/uevent"

sd_batt_temp_v() {
    local p line v
    for p in $SD_BATT_TEMP_NODES; do
        [ -f "$p" ] || continue
        sd_read1 "$p" || continue
        _sd_batt_temp_norm "$_sd_rv" && return 0
    done
    for p in $SD_BATT_UEVENT_NODES; do
        [ -f "$p" ] || continue
        while read -r line; do
            case "$line" in
                TEMP=*|POWER_SUPPLY_TEMP=*) _sd_batt_temp_norm "${line#*=}" && return 0 ;;
            esac
        done <"$p"
    done
    # 不要退到热区去读：电池温区伪装就是把假值挂到热区 temp 上，退过去会读到自己
    # 写进去的 30℃，于是「看起来不用压」→ 卸载 → 下一拍又读到真实值 → 再挂，
    # 每两拍反复挂载卸载，系统看到的电池温度也在一半时间失真。
    # 3.2.47 曾加过这个兜底，3.2.48 撤掉：实测 PKB110（mt6991）的 power_supply
    # 电池温度是可读的（日志里 batt=33 就是这里返回的），前提本身不成立。
    return 1
}

sd_batt_real_v() {
    sd_batt_temp_v || return 1
    sd_temp_norm "$_sd_rv"
}

_sd_plat=""
_sd_plat_why=""
