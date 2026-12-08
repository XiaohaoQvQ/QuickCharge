#!/bin/sh
# 挂载存活判定单元测试：/proc/mounts 看不到时用内容比对兜底用法：sh tests/mount-unit.sh
set -u
BASE=/tmp/qcm
ROOT=$BASE/root
MOD=$BASE/mod
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望 $3，实际 $2）"; fi; }

SRC=$(cd "$(dirname "$0")/.." && pwd)

setup() {
    rm -rf "$BASE"
    mkdir -p "$BASE/data" "$MOD" "$ROOT/vendor/etc"
    ln -s "$SRC/lib" "$MOD/lib"
    mkdir -p "$MOD/files/vendor/etc"
    printf 'rewritten\n' >"$MOD/files/vendor/etc/a.xml"
    printf '/vendor/etc/a.xml\n' >"$BASE/data/mounts.list"
}

alive() {
    SD_DATA=$BASE/data MODDIR=$MOD SD_ROOT=$ROOT SD_PS=$ROOT/ps \
    sh -c '. "$MODDIR/lib/qc.sh"; sd_mounts_alive' 2>/dev/null
    echo "rc=$?"
}

echo "[1] 目标文件内容与改写版一致（跨 namespace 看不到挂载）"
# 3.2.0 起不再拿「内容相同」当挂载证据：上一轮挂载残留、用户手改、模块更新后文件被换成本地副本，三种情况内容都一致，但没有一条是真挂载。
setup
printf 'rewritten\n' >"$ROOT/vendor/etc/a.xml"
chk "内容相同不再当已生效" "$(alive | tail -1)" "rc=1"

echo "[2] 目标文件仍是原始内容"
setup
printf 'original\n' >"$ROOT/vendor/etc/a.xml"
chk "判定为未生效" "$(alive | tail -1)" "rc=1"

echo "[3] 清单为空"
setup
: >"$BASE/data/mounts.list"
chk "无记录直接失败" "$(alive | tail -1)" "rc=1"

echo "[4] 清单有记录但改写版缺失"
setup
rm -f "$MOD/files/vendor/etc/a.xml"
printf 'rewritten\n' >"$ROOT/vendor/etc/a.xml"
chk "无对应文件不误判" "$(alive | tail -1)" "rc=1"

echo "[5] 按路径卸载只认本模块的挂载来源"
setup
cat >"$BASE/mountinfo" <<EOF
36 35 98:0 $MOD/files/vendor/etc/a.xml /vendor/etc/a.xml rw,relatime - ext4 /dev/block/sda1 rw
37 35 98:0 /data/adb/modules/other/files/vendor/etc/b.xml /vendor/etc/b.xml rw,relatime - ext4 /dev/block/sda1 rw
38 35 98:0 / /vendor/etc/c.xml rw,relatime - ext4 /dev/block/sda1 rw
EOF
chk "只列出本模块的挂载点" \
    "$(SD_DATA=$BASE/data MODDIR=$MOD SD_MOUNTINFO=$BASE/mountinfo \
       sh -c '. "$MODDIR/lib/qc.sh"; _sd_mnt_ours_list' 2>/dev/null | tr '\n' ' ')" \
    "/vendor/etc/a.xml "

echo "[6] mountinfo 的 root 是文件系统内路径（/data 是独立分区）"
# 真机上 /data/adb/modules/quickcharge/x 的 root 是 /adb/modules/quickcharge/x，
# 不含 /data 这个挂载点。只认完整路径的话，按来源匹配会全部落空。
cat >"$BASE/mountinfo2" <<EOF
38 35 253:5 /adb/modules/quickcharge/files/vendor/etc/a.xml /vendor/etc/a.xml rw,relatime - ext4 /dev/block/dm-6 rw
39 35 253:5 /adb/modules/other/files/vendor/etc/b.xml /vendor/etc/b.xml rw,relatime - ext4 /dev/block/dm-6 rw
EOF
chk "内核格式的 root 也认" \
    "$(SD_DATA=$BASE/data MODDIR=$MOD SD_MOUNTINFO=$BASE/mountinfo2 \
       sh -c '. "$MODDIR/lib/qc.sh"; MODDIR=/data/adb/modules/quickcharge; _sd_mnt_ours_list' 2>/dev/null | tr '\n' ' ')" \
    "/vendor/etc/a.xml "

echo
echo "结果：通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
