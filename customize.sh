#!/system/bin/sh
SKIPMOUNT=true
PROPFILE=false
POSTFSDATA=true
LATESTARTSERVICE=true
MODDIR="${MODPATH:-}"
if [ -z "$MODDIR" ]; then
    case "$0" in
        */*) MODDIR=$(cd "${0%/*}" 2>/dev/null && pwd) ;;
        *)   MODDIR=$(pwd) ;;
    esac
fi
[ -f "$MODDIR/bin/qcmon" ] || { echo "! 缺少 bin/qcmon，无法安装" >&2; exit 1; }
# KernelSU 的模块解包可能不保留 zip 权限位，这里主动补执行位
chmod 755 "$MODDIR/bin/qcmon" 2>/dev/null
for f in action.sh service.sh post-fs-data.sh replug.sh uninstall.sh customize.sh; do
    [ -f "$MODDIR/$f" ] && chmod 755 "$MODDIR/$f" 2>/dev/null
done
[ -x "$MODDIR/bin/qcmon" ] || { echo "! bin/qcmon 无执行权限，无法安装" >&2; exit 1; }
export SD_MODDIR="$MODDIR" MODDIR
out=$("$MODDIR/bin/qcmon" install 2>&1)
rc=$?
printf '%s\n' "$out" | while IFS= read -r line; do
    if type ui_print >/dev/null 2>&1; then ui_print "$line"; else printf '%s\n' "$line"; fi
done
if [ "$rc" -ne 0 ]; then
    # 安装脚本失败时仍然让模块落盘；post-fs-data 会重试初始化，便于真机查日志
    msg="! qcmon install 返回 $rc，模块已解包；首次启动会重试初始化，请查看日志"
    if type ui_print >/dev/null 2>&1; then ui_print "$msg"; else printf '%s\n' "$msg" >&2; fi
    exit "$rc"
fi
exit 0
