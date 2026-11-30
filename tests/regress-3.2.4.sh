#!/bin/sh
# Quick Charge 3.2.4 回归：钉住「开机 0 挂载、必须手点重挂」这条链
#
# 真机日志（RMX5200 / 3.2.3）里的形状：
#   post-fs-data: 覆盖层产物为 0 ... 执行 rebuild 重建   ← 其实什么都没做
#   service:      覆盖层未生效 ... 补充挂载              ← 又被 mounts.list 条件挡住
#   env:          overrides=0 mounts=0 alive=no(...)     ← 用户看到「需重建」
# 根因是三处「空」判据各自为政，且 NoMount 模式下 mounts.list 永远是空的。
#
# 跑法：sh tests/regress-3.2.4.sh
set -u

SRC=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d /tmp/qc324.XXXXXX) || exit 1
NMROOT=/data/adb/modules/nomount
NMBACK=""
NMMADE=""

cleanup() {
    [ -n "$NMBACK" ] && mv "$NMBACK" "$NMROOT" 2>/dev/null
    [ -n "$NMMADE" ] && rm -rf "$NMROOT" 2>/dev/null
    rm -rf "$T" /vendor/etc/qc324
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

printf 'boot-3240-aaaa-bbbb-0001\n' >"$T/boot_id"
export SD_BOOT_ID_FILE=$T/boot_id
printf 'log_level=2\ntick=15\ntemp_mode=static\n' >"$SD_DATA/state.conf"

# 一份能被改写出差异的配置：sd_xf_fps 把 fps="数字" 统一改成 144。
# 必须放在 /vendor/etc 下：产物的相对路径是「从 / 算起」的原系统路径，
# 放在 /tmp 下会变成 files/tmp/... 这种没法对应到系统路径的东西。
# 基目录用 /vendor/etc/qc324：rel 取的是「从 / 算起」的原路径，产物才会落到
# files/vendor/etc/qc324/... 并映射回 /vendor/etc/qc324/...。直接扫 /vendor/etc
# 会把容器里别的测试留下的配置一起算进来。
rm -rf /vendor/etc/qc324
mkdir -p /vendor/etc/qc324
printf '<Thermal fps="90">\n</Thermal>\n' >/vendor/etc/qc324/thermallevel_to_fps.xml
CFGDIR=/vendor/etc/qc324

. "$MOD/lib/qc.sh" || { echo "无法加载 lib/qc.sh"; exit 1; }
sd_state_load
SD_CFG_DIRS="$CFGDIR"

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

# ------------------------------------------- 1. 空目录残骸 + 指纹一致 → 必须重建
# sd_transform 先 mkdir -p 再决定跳过/无差异，生成失败留下的是一串空目录。
# 3.2.3 用 [ -n "$(ls -A)" ] 判空，把这些残骸当成「有内容」，指纹又对得上，
# 于是永远不再重建 —— 这就是用户侧「模块显示需重建、0 挂载」的第一因。
mkdir -p "$MOD/files/vendor/etc" "$MOD/files/odm/etc/ThermalServiceConfig"
printf '%s' "$(sd_fingerprint)" >"$SD_BUILT"
: >"$SD_DATA/log.txt"
sd_build_overrides
ck "空目录残骸：按文件数判空并重建" 1 "$(sd_ovr_file_count)"
ckhas "空目录残骸：日志点名" "指纹一致但覆盖层是空的" "$(cat "$SD_DATA/log.txt" 2>/dev/null)"
ckhas "空目录残骸：真的生成了" "生成完成，文件数=1" "$(cat "$SD_DATA/log.txt" 2>/dev/null)"

# 正常沿用：文件在、指纹一致 → 不重写（inode 与 mtime 都不变）
_rel=qc324/thermallevel_to_fps.xml
_ino1=$(stat -c %i "$MOD/files/vendor/etc/$_rel" 2>/dev/null)
sleep 1
: >"$SD_DATA/log.txt"
sd_build_overrides
_ino2=$(stat -c %i "$MOD/files/vendor/etc/$_rel" 2>/dev/null)
ck "指纹一致且产物非空：沿用不重写" "$_ino1" "$_ino2"
ckhas "沿用有数字可对照" "沿用 1 个文件" "$(cat "$SD_DATA/log.txt" 2>/dev/null)"

# ------------------------------------------- 2. sd_mount_overrides 自己会重建
if [ -d "$NMROOT" ]; then NMBACK=$T/nomount.bak; mv "$NMROOT" "$NMBACK"; else NMMADE=1; fi
mkdir -p "$NMROOT/bin"
cat >"$NMROOT/bin/nm" <<'EOS'
#!/bin/sh
echo "$*" >>"$NMLOG"
case "$1" in
    ver) exit 0 ;;
    del|add) exit 0 ;;
    ls)  cat "$NMLS" 2>/dev/null ;;
esac
exit 0
EOS
chmod 755 "$NMROOT/bin/nm"
export NMLOG=$T/nm.calls NMLS=$T/nm.ls
: >"$NMLOG"; : >"$NMLS"

rm -rf "$MOD/files" "$MOD/system" "$SD_NM_LIST" "$SD_MOUNTS"
mkdir -p "$MOD/files/vendor/etc"
printf '%s' "$(sd_fingerprint)" >"$SD_BUILT"
rm -f "$SD_RUN/ovr.try"
: >"$SD_DATA/log.txt"
sd_mount_overrides >/dev/null 2>&1; ck "空覆盖层：mount 返回 0" 0 $?
_lg=$(cat "$SD_DATA/log.txt" 2>/dev/null)
ckhas "空覆盖层：先点名 0 产物" "覆盖层产物为 0" "$_lg"
ckhas "空覆盖层：当场重建而不是只说一句" "覆盖层已重建，产物 1 个" "$_lg"
ckhas "空覆盖层：重建后交给 NoMount" "已交给 NoMount 注入，1 个文件" "$_lg"
ck "空覆盖层：产物落在 files/" 1 "$(sd_ovr_file_count)"
ck "空覆盖层：nm.list 有 1 条" 1 "$(wc -l <"$SD_NM_LIST" 2>/dev/null | tr -d ' ')"
ck "空覆盖层：镜像目录有文件" 1 "$([ -f "$MOD/system/vendor/etc/$_rel" ] && echo 1 || echo 0)"
ck "空覆盖层：规则真的下发了" 1 "$(grep -c '^add /vendor/etc/qc324/thermallevel_to_fps.xml' "$NMLOG" 2>/dev/null)"

# 重建节流：20 秒内第二次调用不再生成（否则每次 status 都要等 1 秒）
rm -rf "$MOD/files"; mkdir -p "$MOD/files/vendor/etc"
: >"$SD_DATA/log.txt"
sd_mount_overrides >/dev/null 2>&1
ckhasnt "重建节流：20 秒内不重复生成" "覆盖层产物为 0" "$(cat "$SD_DATA/log.txt" 2>/dev/null)"

# ------------------------------------------- 3. nm.list 丢失 → 按镜像复原
rm -rf "$MOD/system" "$SD_NM_LIST"
mkdir -p "$MOD/system/odm/etc"
printf 'x' >"$MOD/system/odm/etc/keep.xml"
sd_nm_adopt; ck "清单复原：返回值 0" 0 $?
ck "清单复原：条数 1" 1 "$(wc -l <"$SD_NM_LIST" 2>/dev/null | tr -d ' ')"
ckhas "清单复原：日志说明来源" "已按镜像目录复原" "$(cat "$SD_DATA/log.txt" 2>/dev/null)"

# ------------------------------------------- 4. 三态原因要分清「没生成」和「清单丢」
rm -rf "$MOD/system"; : >"$SD_NM_LIST"
qc_overrides_state >/dev/null
ck "三态：目录不在 → no" no "$_qc_ov_state"
ckhas "三态：说清是镜像目录不存在" "镜像目录" "$_qc_mnt_why"
ckhas "三态：说清没生成" "不存在（覆盖层没生成）" "$_qc_mnt_why"

mkdir -p "$MOD/system/vendor/etc"; printf 'x' >"$MOD/system/vendor/etc/a.xml"; : >"$SD_NM_LIST"
qc_overrides_state >/dev/null
ckhas "三态：镜像有文件、清单空 → 清单丢了" "清单丢了" "$_qc_mnt_why"

# ------------------------------------------- 5. 守护兜底：节流 + 次数上限
rm -rf "$MOD/system" "$SD_MOUNTS"; : >"$SD_NM_LIST"
rm -f "$SD_RUN/ovr.try"
printf '10000 1\n' >"$SD_RUN/mw.state"
: >"$SD_DATA/log.txt"
SD_MW_UP=10000 sd_mount_watch
ck "守护兜底：60 秒内不重复尝试" 1 "$(awk '{print $2}' "$SD_RUN/mw.state" 2>/dev/null)"
ckhasnt "守护兜底：节流期没有挂载动作" "覆盖层已重建" "$(cat "$SD_DATA/log.txt" 2>/dev/null)"

# 上限 5 次：到了就彻底安静（本机确实没配置时不能每 tick 刷）
printf '9800 5\n' >"$SD_RUN/mw.state"
: >"$SD_DATA/log.txt"
SD_MW_UP=10000 sd_mount_watch
ck "守护兜底：第 5 次之后不再尝试" 5 "$(awk '{print $2}' "$SD_RUN/mw.state" 2>/dev/null)"
ckhasnt "守护兜底：上限后不打日志" "第 5 次尝试" "$(cat "$SD_DATA/log.txt" 2>/dev/null)"

# 未到上限但要真的尝试：源目录为空 → 生成不出东西，记一条「仍未生效」
mkdir -p "$T/cfg-empty"
SD_CFG_DIRS="$T/cfg-empty"
rm -f "$SD_RUN/ovr.try"
printf '9800 0\n' >"$SD_RUN/mw.state"
: >"$SD_DATA/log.txt"
SD_MW_UP=10000 sd_mount_watch
ck "守护兜底：未到上限会尝试" 1 "$(awk '{print $2}' "$SD_RUN/mw.state" 2>/dev/null)"
ckhas "守护兜底：失败留一句原因" "仍未生效" "$(cat "$SD_DATA/log.txt" 2>/dev/null)"
SD_CFG_DIRS="$CFGDIR"

# 安全模式（post-fs-data 主动跳过）不能被守护兜底推翻
printf 'up=%s step=safe-mode\n' "$(qc_up)" >"$SD_DATA/phase.pfs"
rm -f "$SD_RUN/ovr.try"
printf '9800 0\n' >"$SD_RUN/mw.state"
: >"$SD_DATA/log.txt"
SD_MW_UP=10000 sd_mount_watch
ck "安全模式：守护兜底不尝试" 0 "$(awk '{print $2}' "$SD_RUN/mw.state" 2>/dev/null)"
ckhasnt "安全模式：没有挂载动作" "覆盖层已自动补挂" "$(cat "$SD_DATA/log.txt" 2>/dev/null)"

# ------------------------------------------- 6. 入口接线（静态）
ck "service.sh 守护循环调了 sd_mount_watch" 1 "$(grep -c 'sd_mount_watch' "$SRC/service.sh" 2>/dev/null)"
ck "service.sh 不再用 mounts.list 当兜底闸门" 0 "$(grep -c '_mnt_n' "$SRC/service.sh" 2>/dev/null)"
ck "post-fs-data 按文件数判空" 1 "$(grep -c 'sd_ovr_file_count' "$SRC/post-fs-data.sh" 2>/dev/null)"
ck "env 行带产物数（phase=ok 也可能是 0）" 1 "$(grep -c '产物=\$_ovn' "$SRC/lib/ui/report.sh" 2>/dev/null)"

# ------------------------------------------- 7. env 行现场
: >"$SD_DATA/log.txt"
sd_dump_env >/dev/null 2>&1
ckhas "env：phase 行带产物数" "产物=" "$(cat "$SD_DATA/log.txt" 2>/dev/null)"
ckhas "env：nm 用实际模式（nomount-idle 而不是 nomount）" "nm=nomount" "$(cat "$SD_DATA/log.txt" 2>/dev/null)"

printf '\n== %s 通过 / %s 失败 ==\n' "$ok" "$bad"
[ "$bad" -eq 0 ]
