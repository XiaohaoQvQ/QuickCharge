#!/system/bin/sh
# Magisk late_start 入口：守护进程由 Rust 运行时接管。
MODDIR="${SD_MODDIR:-}"
if [ -z "$MODDIR" ] || [ ! -x "$MODDIR/bin/qcmon" ]; then
    case "$0" in
        */*) MODDIR=$(cd "${0%/*}" 2>/dev/null && pwd) ;;
        *)   MODDIR=$(pwd) ;;
    esac
fi
[ -x "$MODDIR/bin/qcmon" ] || { echo "QC: 找不到 bin/qcmon" >&2; exit 1; }
export SD_MODDIR="$MODDIR" MODDIR
exec "$MODDIR/bin/qcmon" service
