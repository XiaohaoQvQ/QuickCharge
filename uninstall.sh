#!/system/bin/sh
# Magisk 卸载入口：恢复节点由 Rust 运行时完成。
MODDIR="${SD_MODDIR:-}"
if [ -z "$MODDIR" ] || [ ! -x "$MODDIR/bin/qcmon" ]; then
    case "$0" in
        */*) MODDIR=$(cd "${0%/*}" 2>/dev/null && pwd) ;;
        *)   MODDIR=$(pwd) ;;
    esac
fi
[ -x "$MODDIR/bin/qcmon" ] || exit 0
export SD_MODDIR="$MODDIR" MODDIR
exec "$MODDIR/bin/qcmon" uninstall
