#!/bin/sh
# Quick Charge 3.2.5 回归：钉住「NoMount 被自动补挂打死」这条链 3.2.4 的形状。
set -u

SRC=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d /tmp/qc325.XXXXXX) || exit 1
NMROOT=/data/adb/modules/nomount
NMMADE=""

cleanup() {
    [ -n "$NMMADE" ] && rm -rf "$NMROOT" 2>/dev/null
    rm -rf "$T"
}
trap cleanup EXIT INT TERM

MOD=$T/mod
mkdir -p "$MOD/files" "$MOD/system" "$T/data"
cp -a "$SRC/lib" "$MOD/lib" || exit 1
cp "$SRC/service.sh" "$SRC/action.sh" "$SRC/post-fs-data.sh" "$SRC/module.prop" "$MOD/" 2>/dev/null

export MODDIR=$MOD SD_MODDIR=$MOD
export SD_DATA=$T/data
export SD_PS=$T/ps
export SD_OPLUS_CHG=$T/ps/battery
export SD_OPLUS_USB=$T/ps/usb
export SD_BL=$T/bl
export SD_FB=$T/fb0/blank
export SD_SHELL_TEMP=$T/proc/shell-temp
export SD_ZONE_GLOB=$T/tz/thermal_zone*
export SD_VOTABLE=$T/votable
export SD_MTK_CMD=$T/mtk
export SD_SPOOF_DEF=$T/dev/qc
mkdir -p "$SD_OPLUS_CHG" "$SD_OPLUS_USB" "$SD_BL" "$T/fb0" "$T/tz" "$T/dev"

printf 'boot-3250-aaaa-bbbb-0001\n' >"$T/boot_id"
export SD_BOOT_ID_FILE=$T/boot_id
printf 'log_level=2\ntick=15\ntemp_mode=static\n' >"$SD_DATA/state.conf"

. "$MOD/lib/qc.sh" || { echo "无法加载 lib/qc.sh"; exit 1; }
sd_state_load

ok=0; bad=0
ck() {
    if [ "$2" = "$3" ]; then ok=$((ok + 1)); printf '  ok   %s\n' "$1"
    else bad=$((bad + 1)); printf '  FAIL %s（期望 %s，实际 %s）\n' "$1" "$2" "$3"; fi
}
ckhas() {
    if printf '%s' "$3" | grep -qF "$2"; then ok=$((ok + 1)); printf '  ok   %s\n' "$1"
    else bad=$((bad + 1)); printf '  FAIL %s（找不到「%s」于：%s）\n' "$1" "$2" "$3"; fi
}
ckhasnt() {
    if printf '%s' "$3" | grep -qF "$2"; then bad=$((bad + 1)); printf '  FAIL %s（不该出现「%s」：%s）\n' "$1" "$2" "$3"
    else ok=$((ok + 1)); printf '  ok   %s\n' "$1"; fi
}

# 1. 静态约束
exec_meta=$(grep -n "metamount\.sh" "$MOD/lib/cfg/mount.sh" | grep -v '^[0-9]*: *#' | wc -l | tr -d ' ')
ck "静态：没有执行 metamount.sh 的代码" 0 "$exec_meta"
ckhasnt "静态：reload 不再回退全量重扫" "sd_nm_meta_rescan" "$(grep -v '^ *#' "$MOD/lib/cfg/mount.sh")"

# 2. NoMount 不应答时不碰它
mkdir -p "$NMROOT/bin"
NMMADE=1
cat >"$NMROOT/bin/nm" <<'EOS'
#!/bin/sh
echo "$*" >>"${NMLOG:-/dev/null}"
case "$1" in
    ver) exit "${NM_VER_RC:-0}" ;;
    del) exit 0 ;;
    ls)  exit 0 ;;
    add) exit "${NM_ADD_RC:-0}" ;;
esac
exit 1
EOS
chmod 755 "$NMROOT/bin/nm"
# 元模块脚本：任何一次执行都会留下标记
cat >"$NMROOT/metamount.sh" <<EOS
#!/bin/sh
echo called >>"$T/metamount.called"
EOS
chmod 755 "$NMROOT/metamount.sh"

export NMLOG=$T/nm.log
export NM_VER_RC=0 NM_ADD_RC=0
: >"$NMLOG"
mkdir -p "$MOD/system/odm/etc"
printf 'a' >"$MOD/system/odm/etc/a.xml"
printf 'odm/etc/a.xml\n' >"$SD_NM_LIST"

NM_VER_RC=1
sd_nm_reload; ck "无响应：reload 返回 1" 1 $?
ck "无响应：不发 del/add" 0 "$(grep -cE '^(del|add) ' "$NMLOG" 2>/dev/null)"
ckhas "无响应：原因点名 nm ver" "NoMount 无响应" "${_sd_nm_why:-}"
NM_VER_RC=0

# 3. add 失败也不跑 metamount
NM_ADD_RC=1
: >"$NMLOG"
sd_nm_reload; ck "add 失败：返回 1" 1 $?
ck "add 失败：没有执行 metamount.sh" 0 "$( [ -f "$T/metamount.called" ] && echo 1 || echo 0 )"
ckhas "add 失败：计数写清" "失败 1" "${_sd_nm_why:-}"
NM_ADD_RC=0

# 4. 注入互斥锁
: >"$NMLOG"
mkdir -p "$SD_RUN/nm.lock"
printf '%s\n' "$(qc_up)" >"$SD_RUN/nm.lock/at"
sd_nm_reload; ck "锁占用：返回 1" 1 $?
ck "锁占用：不发 add" 0 "$(grep -c '^add ' "$NMLOG" 2>/dev/null)"
ckhas "锁占用：原因写清" "另一处正在注入" "${_sd_nm_why:-}"
rm -rf "$SD_RUN/nm.lock"

# 正常路径仍然能注入
: >"$NMLOG"
sd_nm_reload; ck "正常：返回 0" 0 $?
ck "正常：注入了 1 条" 1 "$(grep -c '^add ' "$NMLOG" 2>/dev/null)"
ck "正常：用完释放锁" 0 "$( [ -d "$SD_RUN/nm.lock" ] && echo 1 || echo 0 )"

# 5. 补挂退避 3 次上限
: >"$SD_NM_LIST"
printf 'x\n' >"$SD_BUILT"

# n=3 → 直接停手，不碰 nm
: >"$NMLOG"
printf '10000 3\n' >"$SD_RUN/mw.state"
SD_MW_UP=10000 SD_NM_BOOT_GRACE=0 sd_mount_watch
ck "退避：第 3 次之后不再尝试" 3 "$(awk '{print $2}' "$SD_RUN/mw.state" 2>/dev/null)"
ck "退避：上限后不发 add" 0 "$(grep -c '^add ' "$NMLOG" 2>/dev/null)"

# n=1 且距上次只有 60 秒 → 还没到 180 秒，不动
: >"$NMLOG"
printf '10000 1\n' >"$SD_RUN/mw.state"
SD_MW_UP=10000 SD_NM_BOOT_GRACE=0 sd_mount_watch
ck "退避：第 2 次要等 180 秒" 1 "$(awk '{print $2}' "$SD_RUN/mw.state" 2>/dev/null)"

# NoMount 不应答、已过开机保护期 → 挂起本次开机
rm -f "$SD_RUN/mw.hold"
: >"$T/data/log.txt"
printf '9800 0\n' >"$SD_RUN/mw.state"
NM_VER_RC=1
SD_MW_UP=10000 SD_NM_BOOT_GRACE=0 sd_mount_watch
ck "无响应：写 hold" 1 "$( [ -f "$SD_RUN/mw.hold" ] && echo 1 || echo 0 )"
ckhas "无响应：日志说明暂停" "已暂停自动补挂" "$(cat "$T/data/log.txt" 2>/dev/null)"
rm -f "$SD_RUN/mw.hold"
NM_VER_RC=0

# 6. 入口仍然接着兜底
ckhas "入口：service 调 sd_mount_watch" "sd_mount_watch" "$(cat "$MOD/service.sh")"

printf '\n通过 %s，失败 %s\n' "$ok" "$bad"
[ "$bad" -eq 0 ]
