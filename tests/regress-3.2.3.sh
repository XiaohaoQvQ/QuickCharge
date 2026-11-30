#!/bin/sh
# Quick Charge 3.2.3 回归：这次只钉「用户看得见」的五处
#   1. phase.pfs 的「本次开机」判据（boot_id，不再用 24 小时窗口）
#   2. 覆盖层三态的明细能传到调用方（不出空括号）
#   3. 覆盖层产物为 0 时点名，而不是打「累计 0/0 条」
#   4. NoMount 用 nm add 热注入，不再调不存在的 reload
#   5. 亮屏快充：候选顺序 + 失败节点记忆；失败缓存能自愈
# 跑法：sh tests/regress-3.2.3.sh
set -u

SRC=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d /tmp/qc323.XXXXXX) || exit 1
NMROOT=/data/adb/modules/nomount
NMBACK=""
NMMADE=""
cleanup() {
    [ -n "$NMBACK" ] && mv "$NMBACK" "$NMROOT" 2>/dev/null
    [ -n "$NMMADE" ] && rm -rf "$NMROOT" 2>/dev/null
    rm -rf "$T"
}
trap cleanup EXIT INT TERM

MOD=$T/mod
mkdir -p "$MOD" "$MOD/files" "$MOD/system" "$T/data"
cp -a "$SRC/lib" "$MOD/lib" || exit 1
cp "$SRC/service.sh" "$SRC/action.sh" "$SRC/module.prop" "$MOD/" 2>/dev/null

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

# 容器里没有 /proc/sys/kernel/random/boot_id，用文件顶上；生产环境走默认路径
printf 'boot-aaaa-bbbb-cccc-0001\n' >"$T/boot_id"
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

# ---------------------------------------------------------------- 1. boot_id
printf 'up=8 boot=00000000-1111-2222-3333-444444444444 at=1 pid=1 step=done\n' \
    >"$SD_DATA/phase.pfs"
qc_phase_fresh "$SD_DATA/phase.pfs"; ck "phase：别的 boot 判旧" 1 $?

printf 'up=8 boot=%s at=1 pid=1 step=done\n' "$(qc_boot_id)" >"$SD_DATA/phase.pfs"
qc_phase_fresh "$SD_DATA/phase.pfs"; ck "phase：本 boot 判新" 0 $?

# 旧格式（无 boot=）在 up 很大时必须判旧：那是上一轮开机的痕迹
printf 'up=60000 at=1 pid=1 step=done\n' >"$SD_DATA/phase.pfs"
qc_phase_fresh "$SD_DATA/phase.pfs"; ck "phase：旧格式 up 过大判旧" 1 $?

# ------------------------------------------------------- 2. 三态明细出子 shell
mkdir -p /data/adb/modules 2>/dev/null
if [ -d "$NMROOT" ]; then NMBACK=$T/nomount.bak; mv "$NMROOT" "$NMBACK"; else NMMADE=1; fi
printf '/odm/etc/a.xml\n/odm/etc/b.xml\n' >"$SD_MOUNTS"
: >"$SD_NM_LIST"
qc_overrides_state >/dev/null
ck "三态：bind 未挂载 → no" no "$_qc_ov_state"
ck "三态：all=2 传出来" 2 "$_qc_mnt_all"
ck "三态：why 非空" 1 "$([ -n "$_qc_mnt_why" ] && echo 1 || echo 0)"
out=$(sd_dump_env 2>/dev/null; tail -n 50 "$SD_DATA/log.txt" 2>/dev/null)
ckhas "env 行不再出现空括号" "alive=no(0/2" "$out"
ckhas "env 行带原因" "没有本模块的挂载" "$out"

# --------------------------------------------- 3. 产物为 0 时点名并说明原因
# 3.2.4 起这里会真的重建（3.2.3 只打了一句「执行 rebuild 重建」），所以先把
# 扫描目录指向一个空目录：本机确实没有可改写配置时，重建结果仍是 0，此时
# 不能写 mounts.list、也不能假装挂上了。
rm -rf "$MOD/files"; mkdir -p "$MOD/files/vendor/etc"
printf 'old-fingerprint\n' >"$SD_BUILT"
mkdir -p "$T/cfg-empty"
_cfg_bak=$SD_CFG_DIRS
SD_CFG_DIRS="$T/cfg-empty"
rm -f "$SD_RUN/ovr.try"
: >"$SD_DATA/log.txt"
sd_mount_overrides >/dev/null 2>&1
lg=$(cat "$SD_DATA/log.txt" 2>/dev/null)
ckhas "空产物：报「产物为 0」" "覆盖层产物为 0" "$lg"
ckhas "空产物：真的去重建了" "重建覆盖层" "$lg"
ckhas "空产物：重建后仍空要说明" "没有可覆盖的配置" "$lg"
ck "空产物：不写 mounts.list" 0 "$(wc -c <"$SD_MOUNTS" 2>/dev/null | tr -d ' ')"
SD_CFG_DIRS=$_cfg_bak

# ------------------------------------------------- 4. NoMount 走 nm add 注入
mkdir -p "$NMROOT/bin"
cat >"$NMROOT/bin/nm" <<'EOS'
#!/bin/sh
echo "$*" >>"$NMLOG"
case "$1" in
    ver) exit 0 ;;
    del) exit 0 ;;
    ls)  cat "$NMLS" 2>/dev/null; exit 0 ;;
    add) exit "${NM_ADD_RC:-0}" ;;
esac
exit 1
EOS
chmod 755 "$NMROOT/bin/nm"
export NMLOG=$T/nm.log NMLS=$T/nm.ls NM_ADD_RC=0
: >"$NMLOG"; : >"$NMLS"

mkdir -p "$MOD/system/odm/etc"
printf 'a' >"$MOD/system/odm/etc/a.xml"
printf 'b' >"$MOD/system/odm/etc/b.xml"
printf 'odm/etc/a.xml\nodm/etc/b.xml\n' >"$SD_NM_LIST"

sd_nm_reload; ck "NoMount：注入成功" 0 $?
ck "NoMount：成功计数 2" 2 "${_sd_nm_ok:-x}"
ck "NoMount：调了 add 不是 reload" 2 "$(grep -c '^add ' "$NMLOG" 2>/dev/null)"
ckhas "NoMount：目标是绝对路径" "add /odm/etc/a.xml $MOD/system/odm/etc/a.xml" "$(cat "$NMLOG")"

NM_ADD_RC=1
: >"$NMLOG"
sd_nm_reload; ck "NoMount：add 全失败返回 1" 1 $?
ckhas "NoMount：失败原因带计数" "失败 2" "${_sd_nm_why:-}"
NM_ADD_RC=0

# 规则缺失 → 要补注；规则在 → 不重复注入
printf '/odm/etc/a.xml\n' >"$NMLS"
sd_nm_needs_inject; ck "NoMount：规则在，不需要注入" 1 $?
: >"$NMLS"
sd_nm_needs_inject; ck "NoMount：规则缺，需要注入" 0 $?

# --------------------------------------------- 5. 亮屏快充：选点与失败记忆
# /proc/sys/kernel/random/entropy_avail 是可读数字、写入返回 EACCES，
# 正好模拟一台「bcc_current 写不进去」的机器。
mkdir -p "$T/cur"
ln -s /proc/sys/kernel/random/entropy_avail "$T/cur/bcc_current"
printf '3000\n' >"$T/cur/normal_current_now"
export SD_CURR_NODES="$T/cur/bcc_current,$T/cur/normal_current_now"
_sd_curr_nodes=""; _sd_curr_plat=""
sd_scr_fcc_node
ck "scr：按语义优先选 bcc_current" "$T/cur/bcc_current" "${_sd_sf:-none}"

# 写不进去 → 记 bad，下一轮换 normal_current_now 并写成功
rm -f "$SD_SCR_BAD" "$SD_SCR_ORIG" "$SD_FCC_NORM"
printf '5000\n' >"$SD_FCC_NORM"
_sd_curr_nodes=""; _sd_curr_plat=""
sd_scr_apply; ck "scr：bcc_current 写入失败" 1 $?
ck "scr：失败节点进 bad" 1 "$(sd_scr_node_bad "$T/cur/bcc_current" && echo 1 || echo 0)"

_sd_curr_nodes=""; _sd_curr_plat=""
sd_scr_apply; ck "scr：换到可写节点后成功" 0 $?
ck "scr：接管方式是 fcc" fcc "$(cat "$SD_SCR_WAY" 2>/dev/null)"
ck "scr：写入落到 normal_current_now" 5000 "$(cat "$T/cur/normal_current_now")"

# bad 节点被跳过
_sd_curr_nodes=""; _sd_curr_plat=""
sd_scr_fcc_node
ck "scr：bad 节点被跳过" "$T/cur/normal_current_now" "${_sd_sf:-none}"

# 全 bad 时清表重来，不能永久锁死
rm -f "$SD_SCR_BAD"
printf '%s\n' "$T/cur/bcc_current" "$T/cur/normal_current_now" >"$SD_SCR_BAD"
_sd_curr_nodes=""; _sd_curr_plat=""
sd_scr_fcc_node; ck "scr：全 bad 后清表、返回不支持" 1 $?
ck "scr：bad 表已清" 0 "$([ -f "$SD_SCR_BAD" ] && echo 1 || echo 0)"

# 失败缓存自愈：只要还有候选节点就不再显示「不支持」
rm -f "$SD_SCR_BAD"
printf '1\n' >"$SD_SCR_FAIL"
_sd_curr_nodes=""; _sd_curr_plat=""
ck "scr：有候选节点时不再报不支持" 1 "$([ "$(sd_scr_state)" != none ] && echo 1 || echo 0)"
ck "scr：fail 文件已删" 0 "$([ -f "$SD_SCR_FAIL" ] && echo 1 || echo 0)"

# 低于 2500 的基线是「被压过的读数」，不能当目标写回去
printf '1500\n' >"$SD_FCC_NORM"
sd_scr_target; ck "scr：1500 基线不当目标" 1 $?
printf '4000\n' >"$SD_FCC_NORM"
sd_scr_target; ck "scr：4000 基线可当目标" 0 $?
ck "scr：目标值 4000" 4000 "$_sd_rv"

printf '\n== %s 通过 / %s 失败 ==\n' "$ok" "$bad"
[ "$bad" -eq 0 ]
