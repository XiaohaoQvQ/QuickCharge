#!/system/bin/sh

SD_DATA="${SD_DATA:-/data/adb/quickcharge}"
case "$SD_DATA" in ""|/|/data|/data/adb|/data/adb/) SD_DATA=/data/adb/quickcharge ;; esac

SD_MOUNTS="$SD_DATA/mounts.list"
SD_RUN="$SD_DATA/run"

MODDIR=""
read -r MODDIR 2>/dev/null <"$SD_DATA/moddir"
if [ -z "$MODDIR" ] || [ ! -d "$MODDIR/files" ]; then
    MODDIR=$(cd "${0%/*}" 2>/dev/null && pwd)
fi

pid=""
read -r pid 2>/dev/null <"$SD_RUN/daemon.pid"
case "$pid" in
    ''|*[!0-9]*) ;;
    *)
        if [ "$pid" -gt 1 ] && kill -0 "$pid" 2>/dev/null; then
            # 两个通道都认：shell 守护的 cmdline 含 service.sh，C 守护是 bin/qcmon。
            # 只认前者时，装过 C 版再刷回 shell 包的用户卸载后 qcmon 会活着。
            # cmdline 是 NUL 分隔的，必须 -a，否则 grep 当二进制文件处理。
            if [ -r "/proc/$pid/cmdline" ] && \
               ! grep -qa -e "service\.sh" -e "qcmon" "/proc/$pid/cmdline" 2>/dev/null; then
                :
            else
                kill -TERM "$pid" 2>/dev/null
                i=0
                while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 20 ]; do
                    sleep 0.1
                    i=$((i + 1))
                done
                kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null
            fi
        fi
        ;;
esac
rm -rf "$SD_RUN/daemon.lock" "$SD_RUN/daemon.pid" 2>/dev/null

# pid 文件可能丢失或损坏（写失败 / rm -rf 后残留），此时按路径兜底扫一遍，
# 防止 shell 守护（cmdline 含本模块 service.sh）或 C 守护（files/qcmon）活着残留。
# 路径里带本模块目录，不会误伤其他模块的同名脚本。
if [ -n "$MODDIR" ] && command -v pkill >/dev/null 2>&1; then
    pkill -TERM -f "$MODDIR/service.sh" 2>/dev/null
    pkill -TERM -f "$MODDIR/files/qcmon" 2>/dev/null
    pkill -TERM -f "$MODDIR/bin/qcmon" 2>/dev/null
fi

unmount_one() {
    [ -n "$1" ] || return 0
    umount "$1" 2>/dev/null || umount -l "$1" 2>/dev/null
}

if [ -s "$SD_MOUNTS" ]; then
    sort -u "$SD_MOUNTS" 2>/dev/null | while IFS= read -r p; do
        case "$p" in /*) [ -f "$p" ] || continue ;; *) continue ;; esac
        unmount_one "$p"
    done
fi

if [ -n "$MODDIR" ] && [ -d "$MODDIR/files" ]; then
    mp=$(awk '{print $2}' /proc/mounts 2>/dev/null)
    ( cd "$MODDIR/files" 2>/dev/null || exit 0
      find . -type f 2>/dev/null | while IFS= read -r rel; do
          dst="/${rel#./}"
          printf '%s\n' "$mp" | grep -qxF "$dst" && unmount_one "$dst"
      done )
fi

for z in /sys/class/thermal/thermal_zone*; do
    [ -d "$z" ] || continue
    [ -e "$z/emul_temp" ] && printf '0\n' 2>/dev/null >"$z/emul_temp"
    unmount_one "$z/temp"
done

# 守护活着时 TERM 会走 trap 里的 sd_uf_release；守护已经死了（崩溃/被系统杀）
# 就没人撤票了，force_active 会一直留在 1。这里兜一层，不依赖守护是否还活着。
_up=""; _orig=""; _start=""
[ -s "$SD_RUN/ufcs.lease" ] && read -r _up _orig _start <"$SD_RUN/ufcs.lease" 2>/dev/null
# 租约三字段：路径、接管前真实值、起点。旧格式只有两字段，第二字段按原值用。
case "$_start" in ''|*[!0-9]*) _start=$_orig ;; esac
case "$_up" in ufcs) _vd=/proc/oplus-votable/UFCS_CURR ;; pps) _vd=/proc/oplus-votable/PPS_CURR ;; *) _vd="" ;; esac
# 先读原值再关 active：关掉之后驱动可能把 force_val 归零，那时判不出节点量纲。
_raw=""
[ -n "$_vd" ] && [ -e "$_vd/force_val" ] && _raw=$(cat "$_vd/force_val" 2>/dev/null)
for d in /proc/oplus-votable/UFCS_CURR /proc/oplus-votable/PPS_CURR \
         /proc/oplus-votable/UFCS /proc/oplus-votable/PPS; do
    [ -e "$d/force_active" ] || continue
    printf '0\n' 2>/dev/null >"$d/force_active"
done
case "$_orig" in
    ''|0|*[!0-9]*) ;;
    *)
        # lease 里的原值归一成了 mA；节点报 µA 时要乘回去，否则驱动下次自己激活
        # 会沿用一个小 1000 倍的额度（3mA），充电直接趴下。
        case "$_raw" in ''|*[!0-9]*) _raw=0 ;; esac
        if [ "$_raw" -gt 20000 ]; then _wv=$((_orig * 1000)); else _wv=$_orig; fi
        printf '%s\n' "$_wv" 2>/dev/null >"$_vd/force_val" ;;
esac

for d in /dev/qc "${SD_SPOOF_DIR:-}"; do
    [ -n "$d" ] && [ -d "$d" ] || continue
    for f in "$d"/*.temp; do
        [ -f "$f" ] && rm -f "$f" 2>/dev/null
    done
    rmdir "$d" 2>/dev/null
done

if [ -e /proc/shell-temp ]; then
    # 按守护探测到的格式写（run/shell.fmt 里是 idx/name/plain/none）。
    # 以前固定按通道号写 10 行，名称格式的机型上会被驱动忽略，伪装值留到下次重算。
    _sfmt=""
    [ -f "$SD_RUN/shell.fmt" ] && read -r _sfmt <"$SD_RUN/shell.fmt" 2>/dev/null
    case "$_sfmt" in
        name)
            _slst=$(sed -e 's/:.*$/:0/' /proc/shell-temp 2>/dev/null)
            [ -n "$_slst" ] && printf '%s\n' "$_slst" 2>/dev/null >/proc/shell-temp ;;
        plain)
            printf '0\n' 2>/dev/null >/proc/shell-temp ;;
        *)
            {
                t=0
                while [ "$t" -le 9 ]; do
                    printf '%s 0\n' "$t"
                    t=$((t + 1))
                done
            } 2>/dev/null >/proc/shell-temp ;;
    esac
fi

if [ -d /data/adb/modules/meta-nomount ] || [ -d /data/adb/modules/nomount ]; then
    for b in \
        /data/adb/modules/meta-nomount/bin/arm64-v8a/nomount \
        /data/adb/modules/nomount/bin/arm64-v8a/nomount
    do
        [ -x "$b" ] || continue
        if command -v timeout >/dev/null 2>&1; then
            timeout 20 "$b" reload >/dev/null 2>&1
        else
            "$b" reload >/dev/null 2>&1
        fi
        break
    done
fi

ST="$SD_DATA/state.conf"
if [ -f "$ST" ]; then
    sget() { sed -n "s/^$1=//p" "$ST" | tail -n 1; }
    if command -v settings >/dev/null 2>&1; then
        p=$(sget hz_prev_peak)
        m=$(sget hz_prev_min)
        case "$p" in
            ''|null|*[!0-9.]*) settings delete system peak_refresh_rate 2>/dev/null ;;
            *)                  settings put system peak_refresh_rate "$p" 2>/dev/null ;;
        esac
        case "$m" in
            ''|null|*[!0-9.]*) settings delete system min_refresh_rate 2>/dev/null ;;
            *)                  settings put system min_refresh_rate "$m" 2>/dev/null ;;
        esac
        pm=$(sget hz_prev_mcfr)
        case "$pm" in
            ''|none)
                settings delete secure match_content_frame_rate 2>/dev/null
                command -v cmd >/dev/null 2>&1 && \
                    cmd display set-match-content-frame-rate-policy 2 >/dev/null 2>&1 ;;
            1|2|3)
                settings put secure match_content_frame_rate "$pm" 2>/dev/null
                command -v cmd >/dev/null 2>&1 && \
                    cmd display set-match-content-frame-rate-policy "$pm" >/dev/null 2>&1 ;;
            *)
                settings put secure match_content_frame_rate 2 2>/dev/null
                command -v cmd >/dev/null 2>&1 && \
                    cmd display set-match-content-frame-rate-policy 2 >/dev/null 2>&1 ;;
        esac
    fi
    if [ "$(sget horae)" = "0" ] && command -v setprop >/dev/null 2>&1; then
        setprop persist.sys.horae.enable 1 2>/dev/null
        command -v start >/dev/null 2>&1 && start horae 2>/dev/null
    fi
fi

# 亮屏降流：只在值仍是我们写的 0 时写回原档位；驱动已经自己改过就不动它
if [ -f "$SD_RUN/cool.orig" ]; then
    while IFS='|' read -r p o at; do
        [ -n "$p" ] && [ -e "$p" ] || continue
        case "$o" in ''|*[!0-9]*) continue ;; esac
        cur=$(cat "$p" 2>/dev/null)
        [ "$cur" = 0 ] || continue
        printf '%s\n' "$o" 2>/dev/null >"$p"
    done <"$SD_RUN/cool.orig"
    rm -f "$SD_RUN/cool.orig"
fi
rm -f "$SD_RUN/cool.bad" "$SD_RUN/cool.wait" "$SD_RUN/ovp.hold" 2>/dev/null

# 功率助推：boost.orig 是写 FCC 之前的原值。助推期间 sd_scr_tick 直接让位，
# 不会生成 scr.orig，所以这里经常是唯一记录。
if [ -f "$SD_RUN/boost.orig" ]; then
    while IFS='|' read -r p o; do
        [ -n "$p" ] && [ -e "$p" ] || continue
        case "$o" in ''|*[!0-9-]*) continue ;; esac
        cur=$(cat "$p" 2>/dev/null)
        case "$cur" in ''|*[!0-9-]*) continue ;; esac
        [ "$cur" = "$o" ] && continue
        printf '%s\n' "$o" 2>/dev/null >"$p"
    done <"$SD_RUN/boost.orig"
    rm -f "$SD_RUN/boost.orig"
fi

# 阶梯解锁：把 HAL 限流节点写回原值，别让它们停在 0
if [ -f "$SD_RUN/unlock.orig" ]; then
    while IFS='|' read -r p o; do
        [ -n "$p" ] && [ -e "$p" ] || continue
        printf '%s\n' "$o" 2>/dev/null >"$p"
    done <"$SD_RUN/unlock.orig"
    rm -f "$SD_RUN/unlock.orig"
fi

# 亮屏快充：屏幕状态参数先复位，再按 scr.orig 还原被回写过的节点
for p in /sys/module/oplus_chg/parameters/ignore_screen_state \
         /sys/module/oplus_chg_v2/parameters/ignore_screen_state \
         /sys/module/oplus_charge/parameters/ignore_screen_state \
         /sys/module/oplus_chg/parameters/chg_ignore_screen_state; do
    [ -e "$p" ] && printf '0\n' 2>/dev/null >"$p"
done
if [ -f "$SD_RUN/scr.orig" ]; then
    while IFS='|' read -r p o; do
        [ -n "$p" ] && [ -e "$p" ] || continue
        printf '%s\n' "$o" 2>/dev/null >"$p"
    done <"$SD_RUN/scr.orig"
fi

rm -rf "$SD_DATA" 2>/dev/null

exit 0
