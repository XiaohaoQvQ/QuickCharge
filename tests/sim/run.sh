#!/bin/sh
# QC 仿真测试：alpine + tmpfs 伪造 Android 根文件系统

PASS=0; FAIL=0; T0=$(date +%s); FAILED=""

SD_SPOOF_DIR="${SD_SPOOF_DIR:-/tmp/qc-sim-spoof}"
export SD_SPOOF_DIR

# lib 已按域拆成多个文件，聚合入口要用「模块根」找 lib/*。
# 个别用例会临时把 MODDIR 指到只放 module.prop 的目录，那里没有 lib，
# 所以加载根单独用 SD_MODDIR 指定，不被那些用例带偏。
export SD_MODDIR="${SD_MODDIR:-/opt/qc}"

# 仿真环境没开 SELinux，ls -Z 只返回 "?"。给一个固定上下文，模拟真机
# /vendor/etc 下配置文件的标签，否则 chcon 兜底路径永远走失败分支。
export SD_CTX_OVERRIDE="u:object_r:vendor_configs_file:s0"

# 超长实际值截断：守护日志、整段 JSON 都可能几百字符，一条失败不该刷屏
_short() {
    local v="$1"
    [ -n "$v" ] || { printf '<空>'; return 0; }
    if [ ${#v} -gt 160 ]; then printf '%s…' "$(printf '%s' "$v" | cut -c1-160)"
    else printf '%s' "$v"; fi
}
ok()  { PASS=$((PASS+1)); printf 'PASS  %s\n' "$*"; }
ng()  { FAIL=$((FAIL+1)); printf 'FAIL  %s\n' "$*"; FAILED="${FAILED}  $*
"; }
eq()  { if [ "$1" = "$2" ]; then ok "$3"; else ng "$3 (want=$(_short "$2") got=$(_short "$1"))"; fi; }
# 子串断言。之前这两个函数只在机型号矩阵里有定义，run.sh 里写了调用却是
# "command not found" —— 不计入 PASS 也不计入 FAIL，静默失效了三条。
has()   { case "$1" in *"$2"*) ok "$3" ;; *) ng "$3 (缺: $2)";; esac; }
hasnt() { case "$1" in *"$2"*) ng "$3 (不该出现: $2)" ;; *) ok "$3" ;; esac; }

# ---------------------------------------------------------------- 轮询等待
# 守护第一次 tick 落在 0~tick 秒之间，固定 sleep 只能按最坏情况取值：
# 要么白等十几秒，要么偶发不够。轮询到条件成立就返回，总耗时从
# "用例数 × 固定秒数"降到"实际生效所需的时间"。
_GAP=0.2
wait_eq() {   # 文件 期望 [超时] 描述
    local f="$1" want="$2" to="${3:-25}" d="$4" i=0 max got=""
    max=$((to * 5))
    while [ "$i" -lt "$max" ]; do
        got=$(cat "$f" 2>/dev/null)
        [ "$got" = "$want" ] && { ok "$d"; return 0; }
        sleep $_GAP; i=$((i + 1))
    done
    ng "$d (want=$(_short "$want") got=$(_short "$got")；等满 ${to}s)"
    return 1
}
wait_grep() { # 文件 模式 [超时] 描述
    local f="$1" pat="$2" to="${3:-25}" d="$4" i=0 max
    max=$((to * 5))
    while [ "$i" -lt "$max" ]; do
        grep -q "$pat" "$f" 2>/dev/null && { ok "$d"; return 0; }
        sleep $_GAP; i=$((i + 1))
    done
    ng "$d（${to}s 内未出现 $pat）"
    return 1
}
wait_hold() { # 文件 模式 持续秒 描述：整段时间内都不能出现
    local f="$1" pat="$2" secs="${3:-10}" d="$4" i=0 max
    max=$((secs * 5))
    while [ "$i" -lt "$max" ]; do
        grep -q "$pat" "$f" 2>/dev/null && { ng "$d（出现了 $pat）"; return 1; }
        sleep $_GAP; i=$((i + 1))
    done
    ok "$d"
    return 0
}
wait_dead() { # pid [超时]：等进程真正退出，替代 kill 后 sleep 1
    local p="$1" to="${2:-5}" i=0 max
    max=$((to * 10))
    while kill -0 "$p" 2>/dev/null && [ "$i" -lt "$max" ]; do sleep 0.1; i=$((i + 1)); done
    return 0
}

# ---------------------------------------------------------------- 重跑清理
# 套件在同一台机器上跑第二遍时，上一遍留下的 bind mount、数据目录与残留
# 守护会让"备份与原件一致"、"开机计数 1"这些用例必挂。先拆干净再开始。
# pkill 的模式要宽：手工联调时装进 /data/adb/modules 的模块也会起守护，
# 和套件共用 /data/adb/quickcharge，抢锁、抢写 run 文件，污染一切。
pkill -f 'service[.]sh --daemon' 2>/dev/null && sleep 1
rm -rf /data/adb/modules/quickcharge /data/adb/modules_update/quickcharge
for _m in $(awk '$2 ~ "^/vendor/etc/" {print $2}' /proc/mounts 2>/dev/null); do
    umount "$_m" 2>/dev/null || umount -l "$_m" 2>/dev/null
done
rm -rf /data/adb/quickcharge /opt/qc

# /mod 是套件里的"安装包"，下面全部用例都从它拷进 /opt/qc 跑。以前靠手工
# 同步，忘了就是整套跑旧代码、断言全绿或全红都不作数。每次从仓库本体刷新。
_SRC=$(cd "$(dirname "$0")/../.." 2>/dev/null && pwd)
if [ -n "$_SRC" ] && [ -f "$_SRC/lib/qc.sh" ]; then
    rm -rf /mod
    cp -a "$_SRC" /mod || { echo "无法把仓库拷到 /mod"; exit 1; }
    rm -rf /mod/.git
    chmod +x /mod/*.sh 2>/dev/null
fi

# ---------------------------------------------------------------- 桩
cat >/usr/local/bin/getprop <<'EOF'
#!/bin/sh
case "$1" in
  ro.product.odm.manufacturer)     echo "${FAKE_MFR:-OPPO}" ;;
  ro.product.vendor.manufacturer)  echo "${FAKE_MFR:-OPPO}" ;;
  ro.product.manufacturer)         echo "${FAKE_MFR:-OPPO}" ;;
  ro.product.model)                echo PJZ110 ;;
  ro.vendor.oplus.market.name)     echo "OPPO Find X8" ;;
  ro.soc.model)                    echo SM8750 ;;
  ro.board.platform)               echo "${FAKE_PLAT-}" ;;
  ro.soc.manufacturer)             echo "${FAKE_SOCMFR-Qualcomm}" ;;
  ro.hardware)                     echo "${FAKE_HW-qcom}" ;;
  ro.build.display.id)             echo "PJZ110_16.0.1_A.1" ;;
  ro.build.version.release)        echo 16 ;;
  ro.build.version.security_patch) echo 2026-10-01 ;;
  sys.boot_completed)              echo 1 ;;
  *) echo "" ;;
esac
EOF
printf '#!/bin/sh\necho "UI: $*"\n' >/usr/local/bin/ui_print
printf '#!/bin/sh\necho "ABORT: $*" >&2\nexit 1\n' >/usr/local/bin/abort
printf '#!/bin/sh\nexit 0\n' >/usr/local/bin/start
printf '#!/bin/sh\nexit 0\n' >/usr/local/bin/stop
# 模拟 toybox 的 chcon：不认 GNU 的 --reference，只接受显式上下文。
# 真实机型上就是这个行为，旧代码在这里全数失败。
cat >/usr/local/bin/chcon <<'EOS'
#!/bin/sh
case "$1" in
    --reference=*) exit 1 ;;
    u:object_r:*)  exit 0 ;;
    *)             exit 1 ;;
esac
EOS
printf '#!/bin/sh\necho "$@" >/tmp/am.args\n' >/usr/local/bin/am
cat >/usr/local/bin/settings <<'EOS'
#!/bin/sh
DB=/tmp/settings.db
case "$1" in
  get)    grep "^$3=" "$DB" 2>/dev/null | cut -d= -f2- ;;
  put)    k=$3; v=$4
          grep -v "^$k=" "$DB" 2>/dev/null >"$DB.t"
          printf '%s=%s\n' "$k" "$v" >>"$DB.t"
          mv -f "$DB.t" "$DB" ;;
  delete) grep -v "^$3=" "$DB" 2>/dev/null >"$DB.t"; mv -f "$DB.t" "$DB" ;;
esac
EOS
cat >/usr/local/bin/cmd <<'EOS'
#!/bin/sh
case "$2" in
  get-supported-modes)
    printf 'Supported modes for display 0:\n'
    printf '  Mode ID: 1, Resolution: 1264x2780, Refresh Rate: 60.00 Hz\n'
    printf '  Mode ID: 2, Resolution: 1264x2780, Refresh Rate: 90.00 Hz\n'
    printf '  Mode ID: 3, Resolution: 1264x2780, Refresh Rate: 120.00 Hz\n'
    printf '  Mode ID: 4, Resolution: 1264x2780, Refresh Rate: 144.00 Hz\n'
    printf '  Mode ID: 5, Resolution: 1264x2780, Refresh Rate: 165.00 Hz\n'
    printf '  Mode ID: 6, Resolution: 1264x2780, Refresh Rate: 185.00 Hz\n' ;;
  get-active-mode)
    r=$(settings get system peak_refresh_rate 2>/dev/null)
    case "$r" in ''|null) r=60 ;; esac
    printf 'Active mode for display 0: Mode ID: 3, Resolution: 1264x2780, Refresh Rate: %s.00 Hz\n' "$r" ;;
esac
EOS
chmod +x /usr/local/bin/*

# ---------------------------------------------------------------- 假 sysfs
# 容器里 /sys 可能已被上一轮或别的测试占着（再 mount 会 EBUSY）。
# 这种情况直接清空复用，不要退出——否则整套用例在 CI 里跑第二遍就挂。
if ! mount -t tmpfs tmpfs /sys 2>/dev/null; then
    [ -d /sys/class ] || { echo "NO_TMPFS_SYS"; exit 1; }
    rm -rf /sys/class/thermal /sys/class/power_supply /sys/class/backlight 2>/dev/null
    rm -rf /sys/module/oplus_chg /sys/module/oplus_chg_v2 /sys/module/oplus_charge 2>/dev/null
fi
mkzone() {  # dir type temp
    mkdir -p "/sys/class/thermal/$1"
    printf '%s\n' "$2" >"/sys/class/thermal/$1/type"
    printf '%s\n' "$3" >"/sys/class/thermal/$1/temp"
    : >"/sys/class/thermal/$1/emul_temp"
}
mkzone thermal_zone0 shell-back 30000
mkzone thermal_zone1 battery    46000
mkzone thermal_zone2 xo-therm   45000
mkzone thermal_zone3 cpu-0-0    50000
mkdir -p /sys/class/power_supply/battery
printf 'Charging\n' >/sys/class/power_supply/battery/status
printf '80\n'        >/sys/class/power_supply/battery/capacity

# ---------------------------------------------------------------- 假 vendor 配置
mkdir -p /vendor/etc /odm/etc
cat >/vendor/etc/sys_high_temp_protect_0.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<high_temp_protect>
    <item enable="true" threshold="65000"/>
    <item enable="true" threshold="70000"/>
</high_temp_protect>
EOF
# 真实机型上这个文件带 UTF-8 BOM（EF BB BF），head -c 1 取到 0xEF，
# 旧校验会判"非 XML"整份拒绝。这里就用 BOM 版本，确保这条路径被测到。
printf '\357\273\277<?xml version="1.0" encoding="utf-8"?>\n<thermal_control enable="true">\n    <level value="1" enable="true"/>\n    <level value="2" enable="true"/>\n</thermal_control>\n' >/vendor/etc/sys_thermal_control_config.xml
cat >/vendor/etc/thermallevel_to_fps.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<ThermalLevel>
    <level name="0" fps="120" temp="40000"/>
    <level name="1" fps="90.5" temp="42000"/>
    <level name="2" fps="60" temp="45000"/>
</ThermalLevel>
EOF
cat >/vendor/etc/sys_thermal_config.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<config>
    <cpu enable="1">1</cpu>
    <gpu enable="1">1</gpu>
    <other>1</other>
</config>
EOF
cat >/vendor/etc/devices_config.json <<'EOF'
{
  "battery": { "temp_window": "[150,450]", "high.capacity.threshold": "[150,450]" }
}
EOF
cat >/vendor/etc/QEGA_Config.txt <<'EOF'
SkinTemperatureNode: xo-therm
100001 hok 48000 1200
0 adaptive 50000
EOF
cat >/vendor/etc/charging_0.txt <<'EOF'
350,3000,4500
400,2500,4200
410,2000,4000
450,1000,3000
EOF
printf 'some=1\nother=2\n' >/vendor/etc/horae_0.conf

# 负例：CDATA（开闭标签计数会被误判）
cat >/vendor/etc/sys_thermal_control_config_cdata.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<root enable="true"><data><![CDATA[ a < b ]]></data></root>
EOF
# 负例：非配平
printf '<root enable="true"><item></root>\n' >/vendor/etc/sys_thermal_control_config_bad.xml

# ---------------------------------------------------------------- 模块副本
cp -a /mod /opt/qc
chmod +x /opt/qc/*.sh
SDD=/data/adb/quickcharge
mkdir -p "$SDD"

# 描述里的状态段取自真实守护。测描述时用这个假现场：cmdline 带 service.sh，
# 与 sd_pid_is_daemon 的判定路径一致，不必真起一个守护。
# 必须忽略 USR1：action.sh 改完参数会 sd_daemon_kick，默认动作是终止进程，
# 第一脚就把假守护踢死，后面全变成「未运行」。
FAKE_DPID=""
fake_daemon_start() {
    mkdir -p /tmp/qcfake "$SDD/run"
    printf '#!/bin/sh\ntrap "" USR1\nwhile :; do sleep 5; done\n' >/tmp/qcfake/service.sh
    sh /tmp/qcfake/service.sh </dev/null >/dev/null 2>&1 &
    FAKE_DPID=$!
    printf '%s\n' "$FAKE_DPID" >"$SDD/run/daemon.pid"
    printf '%s %s\n' "$(cut -d. -f1 /proc/uptime)" "$FAKE_DPID" >"$SDD/run/hb"
}
fake_daemon_stop() {
    [ -n "$FAKE_DPID" ] && kill -9 "$FAKE_DPID" 2>/dev/null
    FAKE_DPID=""
    rm -f "$SDD/run/daemon.pid" "$SDD/run/hb" 2>/dev/null
}

echo "===== T1 安装 ====="
rm -f /tmp/am.args
MODPATH=/opt/qc sh -c '. /usr/local/bin/ui_print 2>/dev/null; MODPATH=/opt/qc . /opt/qc/customize.sh' >/tmp/install.log 2>&1
eq "$?" "0" "customize.sh 退出码 0"
grep -q "Quick Charge  v" /tmp/install.log && ok "横幅含模块名与版本" || ng "横幅缺模块名/版本"
grep -q "by Xiaohao" /tmp/install.log && ok "横幅含作者" || ng "缺作者"
grep -q "反馈  QQ 群" /tmp/install.log && ok "安装末尾显示反馈入口" || ng "缺反馈入口"
case "$(cat /tmp/install.log)" in *coolapk*) ng "安装输出仍有酷安链接" ;; *) ok "安装输出已无酷安链接" ;; esac
sleep 1
# 链接含 & 与 +，必须整串传给 am；被截断就说明少加了引号
grep -q 'qun.qq.com/universal-share/share?ac=1&authKey=' /tmp/am.args 2>/dev/null && ok "刷写后调用 am 跳转加群页" || ng "未触发加群跳转"
grep -q 'svctype=4&tempid=h5_group_info' /tmp/am.args 2>/dev/null && ok "加群链接完整未被 & 截断" || ng "加群链接被截断"
grep -q "覆盖  8 个配置" /tmp/install.log && ok "安装日志有覆盖计数" || ng "安装日志缺覆盖计数"

OV=/opt/qc/files
n=$(find "$OV" -type f 2>/dev/null | wc -l | tr -d ' ')
eq "$n" "8" "生成 8 个覆盖文件"

eq "$(grep -c 'fps="144"' "$OV/vendor/etc/thermallevel_to_fps.xml" 2>/dev/null)" "3" "fps 全部改为 144"
eq "$(grep -c 'fps="90.5"' "$OV/vendor/etc/thermallevel_to_fps.xml" 2>/dev/null)" "0" "小数 fps 也被替换"
eq "$(grep -c 'enable="true"' "$OV/vendor/etc/sys_high_temp_protect_0.xml" 2>/dev/null)" "0" "高温保护 true→false"
grep -q 'threshold="65000"' "$OV/vendor/etc/sys_high_temp_protect_0.xml" && ok "高温阈值未被改动" || ng "高温阈值被改"
eq "$(grep -c 'enable="true"' "$OV/vendor/etc/sys_thermal_control_config.xml" 2>/dev/null)" "0" "温控开关 true→false"
grep -q '<level value="1"' "$OV/vendor/etc/sys_thermal_control_config.xml" && ok "温控档位数据保留" || ng "温控档位丢失"
eq "$(head -c 3 "$OV/vendor/etc/sys_thermal_control_config.xml" | od -An -tx1 | tr -d ' \n')" "efbbbf" "BOM 开头的温控表未被整份丢弃"
eq "$(grep -c '>0<' "$OV/vendor/etc/sys_thermal_config.xml" 2>/dev/null)" "2" "legacy 含 enable 行的 1→0"
grep -q '<other>1</other>' "$OV/vendor/etc/sys_thermal_config.xml" && ok "legacy 非 enable 行未被误伤" || ng "legacy 误伤其他行"
grep -q '150,550\]' "$OV/vendor/etc/devices_config.json" && ok "充电窗口改到 55℃" || ng "充电窗口未改"
eq "$(grep -o '150,550\]' "$OV/vendor/etc/devices_config.json" 2>/dev/null | wc -l | tr -d ' ')" "2" "两处窗口都改"
# 取样点只在电池伪装打开时才指向 battery：battery 默认不在伪装范围，
# 改成它等于让壳温伪装进不了充电决策。默认必须保持原厂 xo-therm。
grep -q 'SkinTemperatureNode: xo-therm' "$OV/vendor/etc/QEGA_Config.txt" && ok "QEGA 取样点保持原厂（batt_spoof 关）" || ng "QEGA 取样点被误改"
SD_MODDIR=/opt/qc SD_DATA="$SDD" sh -c '. /opt/qc/lib/qc.sh; sd_state_set batt_spoof 30; sd_xf_qega /vendor/etc/QEGA_Config.txt /tmp/qega.bs' >/dev/null 2>&1
grep -q 'SkinTemperatureNode: battery' /tmp/qega.bs 2>/dev/null && ok "batt_spoof 开启时才改 battery" || ng "batt_spoof 开启后取样点未改"
SD_MODDIR=/opt/qc SD_DATA="$SDD" sh -c '. /opt/qc/lib/qc.sh; sd_state_set batt_spoof off' >/dev/null 2>&1
rm -f /tmp/qega.bs
eq "$(head -1 "$OV/vendor/etc/charging_0.txt")" "470,3000,4500" "充电曲线温度轴 +120"
[ -f "$OV/vendor/etc/horae_0.conf" ] && ng "horae 配置不再改写" || ok "horae 配置不再改写"
[ -f "$OV/vendor/etc/sys_thermal_control_config_cdata.xml" ] && ok "CDATA 文件结构可正常改写" || ng "CDATA 文件被误拒绝"
grep -q 'a < b' "$OV/vendor/etc/sys_thermal_control_config_cdata.xml" && ok "CDATA 内容未被破坏" || ng "CDATA 内容被破坏"
[ -f "$OV/vendor/etc/sys_thermal_control_config_bad.xml" ] && ng "非配平文件被误接受" || ok "非配平文件被拒绝"
[ -f "$SDD/backup/vendor/etc/thermallevel_to_fps.xml" ] && ok "原件已备份" || ng "原件未备份"
cmp -s "$SDD/backup/vendor/etc/charging_0.txt" /vendor/etc/charging_0.txt && ok "备份与原件逐字节一致" || ng "备份与原件不一致"
eq "$(grep '^temp_mode=' "$SDD/state.conf")" "temp_mode=charge" "默认仅充电时生效"
eq "$(grep '^shell_temp=' "$SDD/state.conf")" "shell_temp=30" "默认伪装 30℃"
grep -q '^wall=' "$SDD/state.conf" && ng "默认配置里仍有 wall" || ok "默认配置无 wall"

echo "===== T1b 覆盖安装不叠加 ====="
MODPATH=/opt/qc sh -c 'MODPATH=/opt/qc . /opt/qc/customize.sh' >/tmp/install2.log 2>&1
eq "$(head -1 "$OV/vendor/etc/charging_0.txt")" "470,3000,4500" "二次安装曲线未叠加"
eq "$(grep -c 'fps="144"' "$OV/vendor/etc/thermallevel_to_fps.xml")" "3" "二次安装 fps 未叠加"

echo "===== T1c 非欧加真拒绝 ====="
FAKE_MFR=Xiaomi MODPATH=/opt/qc sh -c 'MODPATH=/opt/qc . /opt/qc/customize.sh' >/tmp/install3.log 2>&1
eq "$?" "1" "Xiaomi 安装退出码 1"
grep -q "仅支持" /tmp/install3.log && ok "提示不支持机型" || ng "缺少不支持提示"

echo "===== T1d 通道判定：只认 channel ====="
# 3.1.2~3.1.3 的 shell 包误带 bin/qcmon，service.sh 见到就 exec，
# 结果 shell 版跑的是 C 守护，shell 侧的修复对这批用户完全没生效。
# 这一条要同时适用于两个仓（shell 包 channel=shell、C 包 channel=c），
# 所以按 module.prop 的原值恢复，不能写死。
mkdir -p /opt/qc/bin && printf '#!/bin/sh\nexit 0\n' >/opt/qc/bin/qcmon && chmod +x /opt/qc/bin/qcmon
_orig_ch=$(sed -n 's/^channel=//p' /opt/qc/module.prop 2>/dev/null | head -1)
[ -n "$_orig_ch" ] || _orig_ch=shell
sed -i "s/^channel=.*/channel=shell/" /opt/qc/module.prop
MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_use_c' && ng "channel=shell 时仍判定用 C" || ok "channel=shell 时不用 C 守护"
sed -i "s/^channel=.*/channel=c/" /opt/qc/module.prop
MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_use_c' && ok "channel=c 时才用 C" || ng "channel=c 未识别"
sed -i "s/^channel=.*/channel=$_orig_ch/" /opt/qc/module.prop
rm -rf /opt/qc/bin

echo "===== T1e 充电曲线列语义校验 ====="
printf '35,3000,4500\n40,2500,4000\n' >/vendor/etc/charging_9.txt      # ℃ 整数
printf '2000,3000,4500\n2200,2500,4000\n' >/vendor/etc/charging_8.txt  # 首列不是温度
printf '300,3000,4500\n350,2500,4000\n' >/vendor/etc/charging_7.txt     # 正常 0.1℃
printf '0,3000,4500\n50,3050,4550\n250,3100,4600\n' >/vendor/etc/charging_6.txt  # 低温段从 0 起
printf '450,3000,4500\n400,3100,4600\n' >/vendor/etc/charging_5.txt     # 降序排列
rm -f "$SDD/built.id"
MODPATH=/opt/qc sh -c 'MODPATH=/opt/qc . /opt/qc/customize.sh' >/tmp/install9.log 2>&1
[ -f /opt/qc/files/vendor/etc/charging_9.txt ] && ng "℃ 整数曲线被改写" || ok "℃ 整数曲线被跳过"
[ -f /opt/qc/files/vendor/etc/charging_8.txt ] && ng "非温度首列被改写" || ok "非温度首列被跳过"
grep -q '^420,3000,4500' /opt/qc/files/vendor/etc/charging_7.txt && ok "正常曲线照常 +120" || ng "正常曲线未改写"
grep -q '^120,3000,4500' /opt/qc/files/vendor/etc/charging_6.txt && ok "从 0℃ 起的曲线照常 +120" || ng "低温段曲线被误跳过"
grep -q '^570,3000,4500' /opt/qc/files/vendor/etc/charging_5.txt && ok "降序曲线照常 +120" || ng "降序曲线被误跳过"
grep -q '跳过改写(格式不符)' "$SDD/log.txt" && ok "跳过记 W 日志" || ng "跳过无日志"
rm -f /vendor/etc/charging_9.txt /vendor/etc/charging_8.txt /vendor/etc/charging_7.txt
rm -f /vendor/etc/charging_6.txt /vendor/etc/charging_5.txt
# 回到干净的 8 个覆盖文件，后面的挂载断言按这个数走
rm -f "$SDD/built.id"
MODPATH=/opt/qc sh -c 'MODPATH=/opt/qc . /opt/qc/customize.sh' >/dev/null 2>&1

echo "===== T2 挂载 ====="
orig_md5=$(md5sum /vendor/etc/charging_0.txt | awk '{print $1}')
SD_MODDIR=/opt/qc sh /opt/qc/post-fs-data.sh >/tmp/pfd.log 2>&1
eq "$?" "0" "post-fs-data 退出码 0"
m=$(grep -c ' /vendor/etc/' /proc/mounts)
eq "$m" "8" "8 个 vendor 配置已挂载"
eq "$(cat "$SDD/run/chcon.fail" 2>/dev/null | wc -l | tr -d ' ')" "0" "chcon 走显式上下文兜底，无失败清单"
grep -q 'fps="144"' /vendor/etc/thermallevel_to_fps.xml && ok "挂载后读到的是覆盖层内容" || ng "挂载未生效"
eq "$(cat "$SDD/boot.count")" "1" "开机计数 1"

echo "===== T2b overrides 开关 ====="
SD_MODDIR=/opt/qc sh /opt/qc/action.sh overrides off >/tmp/ovoff.log 2>&1
eq "$?" "0" "overrides off 退出码 0"
eq "$(find /opt/qc/files -type f 2>/dev/null | wc -l | tr -d ' ')" "0" "off 后覆盖层清空"
eq "$(grep -c ' /vendor/etc/' /proc/mounts)" "0" "off 后 vendor 挂载已卸"
grep -q "温度伪装照常" /tmp/ovoff.log && ok "off 回执说明伪装不受影响" || ng "off 回执缺说明"
SD_MODDIR=/opt/qc sh /opt/qc/action.sh overrides on >/tmp/ovon.log 2>&1
[ -f /opt/qc/files/vendor/etc/thermallevel_to_fps.xml ] && ok "on 后覆盖层重建" || ng "on 后未重建"
eq "$(grep -c ' /vendor/etc/' /proc/mounts)" "8" "on 后重新挂载 8 个"

echo "===== T3 温度决策 ====="
MODDIR=/opt/qc
. /opt/qc/lib/qc.sh
sd_state_load
set_temp() { printf '%s\n' "$1" >/sys/class/thermal/thermal_zone1/temp; }
set_mode() { sd_state_set temp_mode static; sd_state_set shell_temp "$1"; _sd_st_loaded=0; sd_state_load; }

set_mode 25
set_temp 38000; t=$(sd_shell_target); eq "$t" "25" "真实 38℃ → 仍报 25℃"
set_temp 47000; t=$(sd_shell_target); eq "$t" "25" "真实 47℃ → 不交还，仍报 25℃"
set_temp 52000; t=$(sd_shell_target); eq "$t" "25" "真实 52℃ → 仍报 25℃"
set_temp 20000; t=$(sd_shell_target); eq "$t" "25" "真实 20℃ → 不跟着抬高"
set_mode 20
set_temp 39000; t=$(sd_shell_target); eq "$t" "20" "下限 20℃ 可用"
set_mode 33
t=$(sd_shell_target); eq "$t" "33" "上限 33℃ 可用"
set_mode 99
t=$(sd_shell_target); eq "$t" "33" "越界回落 33℃"
set_mode 5
t=$(sd_shell_target); eq "$t" "20" "过低抬到 20℃（避免判 NTC 开路）"

echo "===== T3c 写入与守卫 ====="
set_mode 30 42 10
set_temp 38000
sd_shell_emul 30
eq "$(cat /sys/class/thermal/thermal_zone0/emul_temp)" "30000" "壳温节点写入毫摄氏度"
eq "$(cat /sys/class/thermal/thermal_zone1/emul_temp)" "" "电池节点未被写"
eq "$(cat /sys/class/thermal/thermal_zone2/emul_temp)" "" "xo-therm 未被写"
sd_shell_emul 0
eq "$(cat /sys/class/thermal/thermal_zone0/emul_temp)" "0" "0 表示关闭模拟"

echo "===== T4 参数与写入边界 ====="
sd_state_set shell_temp 25
eq "$(sd_state_int shell_temp 25 20 33)" "25" "shell_temp 缺省 25"
sd_state_set shell_temp 99
eq "$(sd_state_int shell_temp 25 20 33)" "25" "shell_temp=99 回落 25"
sd_state_set shell_temp abc
eq "$(sd_state_int shell_temp 25 20 33)" "25" "shell_temp=abc 回落 25"
sd_state_set shell_temp -5
eq "$(sd_state_int shell_temp 25 20 33)" "25" "shell_temp 负数回落 25"
sd_shell_emul 15; eq "$?" "1" "15℃ 拒绝写入（emul 下限 20）"
sd_shell_emul 101; eq "$?" "1" "101℃ 拒绝写入"
sd_shell_emul 20; eq "$?" "0" "20℃ 允许写入"

echo "===== T4b 路径保护 ====="
( SD_DATA=/ ; . /opt/qc/lib/qc.sh; printf '%s' "$SD_DATA" ) >/tmp/pathguard.txt
eq "$(cat /tmp/pathguard.txt)" "/data/adb/quickcharge" "SD_DATA=/ 被纠正"

echo "===== T5 卸载还原 ====="
SD_DATA=$SDD sh /opt/qc/uninstall.sh >/tmp/unin.log 2>&1
eq "$?" "0" "卸载退出码 0"
eq "$(grep -c ' /vendor/etc/' /proc/mounts)" "0" "挂载全部解除"
after=$(md5sum /vendor/etc/charging_0.txt | awk '{print $1}')
eq "$after" "$orig_md5" "原文件逐字节恢复"
eq "$(cat /sys/class/thermal/thermal_zone0/emul_temp)" "0" "emul_temp 归零"
[ -d "$SDD" ] && ng "数据目录残留" || ok "数据目录已删除"
SD_DATA=$SDD sh /opt/qc/uninstall.sh >/dev/null 2>&1
eq "$?" "0" "重复卸载不报错"

echo "===== T5b 清单丢失反推卸载 ====="
MODPATH=/opt/qc sh -c 'MODPATH=/opt/qc . /opt/qc/customize.sh' >/dev/null 2>&1
SD_MODDIR=/opt/qc sh /opt/qc/post-fs-data.sh >/dev/null 2>&1
eq "$(grep -c ' /vendor/etc/' /proc/mounts)" "8" "重建后重新挂载"
rm -f "$SDD/mounts.list"
SD_DATA=$SDD sh /opt/qc/uninstall.sh >/dev/null 2>&1
eq "$(grep -c ' /vendor/etc/' /proc/mounts)" "0" "清单丢失时按覆盖层反推卸载"
eq "$(md5sum /vendor/etc/charging_0.txt | awk '{print $1}')" "$orig_md5" "反推卸载后原文件一致"

echo "===== T5c 守护进程清理 ====="
MODPATH=/opt/qc sh -c 'MODPATH=/opt/qc . /opt/qc/customize.sh' >/dev/null 2>&1
sd_state_set() { :; }
printf 'temp_mode=static\nshell_temp=25\ntick=5\n' >"$SDD/state.conf"
SD_MODDIR=/opt/qc sh /opt/qc/service.sh --daemon >/tmp/daemon.log 2>&1 &
DPID=$!
sleep 2
kill -0 "$DPID" 2>/dev/null && ok "守护进程已启动" || ng "守护未能启动"
SD_DATA=$SDD sh /opt/qc/uninstall.sh >/dev/null 2>&1
sleep 1
kill -0 "$DPID" 2>/dev/null && { ng "守护进程残留"; kill -9 "$DPID" 2>/dev/null; } || ok "守护进程已停止"
# service.sh --daemon 用 setsid 起了子进程，uninstall 杀的父 PID 死了，子进程
# 可能还活着。它会跑进 T6/T8 把 run/sensor 覆盖成当时的 state，T8 的 json 读
# 缓存就报错 —— 3.1.8 那次 612/1 的假红是这么来的。按命令行清一遍场。
pkill -f "service.sh --daemon" 2>/dev/null
sleep 1
[ -d "$SDD" ] && ng "数据目录残留(守护轮)" || ok "数据目录已删除(守护轮)"

echo "===== T6 安全边界 ====="
MODPATH=/opt/qc sh -c 'MODPATH=/opt/qc . /opt/qc/customize.sh' >/dev/null 2>&1
SD_MODDIR=/opt/qc sh /opt/qc/post-fs-data.sh >/dev/null 2>&1
MODDIR=/opt/qc
. /opt/qc/lib/qc.sh

printf 'temp_mode=static\nshell_temp=25\nbattery_limit=200\nsentinel_limit=85\nwall=42\naggr=10\n' >"$SDD/state.conf"
_sd_st_loaded=0; sd_state_load
printf '49000\n' >/sys/class/thermal/thermal_zone1/temp
eq "$(sd_shell_target)" "25" "旧熔断配置留着也不再生效（49℃ 仍报 25℃）"

mkdir -p /evil
mount -t tmpfs tmpfs /evil 2>/dev/null
grep -q ' /evil ' /proc/mounts && ok "测试挂载点已建立" || ng "测试挂载点未建立"
printf '/evil\n/vendor\n/data\n' >"$SDD/mounts.list"
SD_DATA=$SDD sh /opt/qc/uninstall.sh >/dev/null 2>&1
grep -q ' /evil ' /proc/mounts && ok "清单里的目录路径未被 umount" || ng "清单污染导致目录分区被卸载"
umount /evil 2>/dev/null

echo "===== T7 决策循环耗时 ====="
MODPATH=/opt/qc sh -c 'MODPATH=/opt/qc . /opt/qc/customize.sh' >/dev/null 2>&1
MODDIR=/opt/qc; . /opt/qc/lib/qc.sh
printf 'temp_mode=static\nshell_temp=25\n' >"$SDD/state.conf"
sd_state_load
printf '38000\n' >/sys/class/thermal/thermal_zone1/temp
i=0; t0=$(date +%s)
while [ $i -lt 2000 ]; do sd_shell_target >/dev/null; i=$((i+1)); done
t1=$(date +%s)
echo "INFO  2000 次决策 $((t1-t0))s（容器 busybox ash，仅供量级参考）"
[ $((t1-t0)) -le 20 ] && ok "2000 次决策 <20s" || ng "决策循环异常缓慢"

echo "===== T8 WebUI 接口 ====="
rm -f "$SDD/state.conf"
MODPATH=/opt/qc sh -c 'MODPATH=/opt/qc . /opt/qc/customize.sh' >/dev/null 2>&1
printf 'Discharging\n' >/sys/class/power_supply/battery/status
J=$(SD_NO_DAEMON=1 sh /opt/qc/action.sh json 2>/dev/null)
echo "$J" | grep -q '^{.*}$' && ok "json 输出为单行对象" || ng "json 输出格式异常"
echo "$J" | grep -q '"aggr"' && ng "json 仍带已删除的 aggr" || ok "json 不再输出 aggr"
echo "$J" | grep -q '"wall"' && ng "json 仍带已删除的 wall" || ok "json 不再输出 wall"
echo "$J" | grep -q '"sentinel_limit"' && ng "json 仍带已删除的 sentinel_limit" || ok "json 不再输出熔断字段"
echo "$J" | grep -q '"mode":"charge"' && ok "json mode=charge" || ng "json mode 错误"
echo "$J" | grep -q '"charging":false' && ok "json charging=false" || ng "json charging 错误"
echo "$J" | grep -q '"mounted":0' && ok "json mounted=0(未挂载)" || ng "json mounted 错误"
echo "$J" | grep -q '"daemon":false' && ok "json daemon=false" || ng "json daemon 错误"
echo "$J" | grep -q '"module_state":"\(ok\|reboot\|dead\)"' && ok "json 带模块状态三态" || ng "json 缺模块状态: $J"
echo "$J" | grep -q '"module_why":"[^"]' && ok "json 带状态原因" || ng "json 缺状态原因: $J"
V=$(grep '^version=' /opt/qc/module.prop | cut -d= -f2)
echo "$J" | grep -q "\"version\":\"$V\"" && ok "json 带版本号" || ng "json 缺版本号"
# 仅充电档未插电：不算目标温度，target 保持 0
echo "$J" | grep -q '"target":0' && ok "json 未插电 target=0" || ng "json target 异常"
# 面板的 json 优先用守护读到的缓存（设计如此，真机最多滞后一个 tick）。用例
# 直接改 state.conf，缓存里还是上一轮的 30，得先清掉，否则测的是缓存不是计算。
rm -f "$SDD/run/sensor"
printf 'temp_mode=static\nshell_temp=25\n' >"$SDD/state.conf"
printf '41000\n' >/sys/class/thermal/thermal_zone1/temp
J2=$(SD_NO_DAEMON=1 sh /opt/qc/action.sh json 2>/dev/null)
echo "$J2" | grep -q '"target":25' && ok "json 上报值恒定 25℃（真实 41℃ 不影响）" || ng "json target 未按恒定计算: $J2"

SD_NO_DAEMON=1 sh /opt/qc/action.sh base 30 >/dev/null 2>&1
eq "$?" "0" "base 30 执行成功"
eq "$(grep '^shell_temp=' "$SDD/state.conf")" "shell_temp=30" "base 写入 30"
SD_NO_DAEMON=1 sh /opt/qc/action.sh base 99 >/dev/null 2>&1
eq "$?" "1" "base 99 被拒绝"
eq "$(grep '^shell_temp=' "$SDD/state.conf")" "shell_temp=30" "拒绝后原值不变"
SD_NO_DAEMON=1 sh /opt/qc/action.sh base 19 >/dev/null 2>&1
eq "$?" "1" "base 19 被拒绝（低于下限）"

echo "===== T9 参数即时生效 ====="
SD_DATA=$SDD SD_MODDIR=/opt/qc sh /opt/qc/uninstall.sh >/dev/null 2>&1
sleep 1
MODPATH=/opt/qc sh -c 'MODPATH=/opt/qc . /opt/qc/customize.sh' >/dev/null 2>&1
printf 'temp_mode=static\nshell_temp=30\ntick=300\ndefrev=4\n' >"$SDD/state.conf"
printf '46000\n' >/sys/class/thermal/thermal_zone1/temp
printf '100000\n' >/sys/class/thermal/thermal_zone2/temp
SD_DATA=$SDD SD_MODDIR=/opt/qc sh /opt/qc/service.sh --daemon >/tmp/d9.log 2>&1 &
D9=$!
sleep 3
eq "$(cat /sys/class/thermal/thermal_zone0/emul_temp)" "30000" "守护按 30℃ 写入（真实 46℃ 不影响）"
# 主板 100℃ 也不该让伪装停手：熔断这套已经删掉了
eq "$(cat /sys/class/thermal/thermal_zone0/emul_temp)" "30000" "主板 100℃ 仍继续伪装"
: >"$SD_LOG"
kill -USR1 "$D9" 2>/dev/null
sleep 2
grep -q '收到重载信号' "$SD_LOG" && ok "USR1 立即重载参数" || ng "USR1 未重载"
kill -TERM "$D9" 2>/dev/null; wait_dead "$D9"
printf '46000\n' >/sys/class/thermal/thermal_zone2/temp

echo "===== T10 升级保留配置 ====="
printf 'temp_mode=static\nshell_temp=38\nsentinel_limit=95\nbattery_limit=52\nwall=45\naggr=3\ncurr_max=2500\nfast_cap=70\ncurve_offset=200\nlog_level=4\ntick=20\ndefrev=2\n' >"$SDD/state.conf"
MODPATH=/opt/qc sh -c 'MODPATH=/opt/qc . /opt/qc/customize.sh' >/tmp/install5.log 2>&1
eq "$(grep '^temp_mode=' "$SDD/state.conf")" "temp_mode=static" "升级保留 temp_mode"
eq "$(grep '^curve_offset=' "$SDD/state.conf")" "curve_offset=200" "升级保留 curve_offset"
eq "$(grep '^shell_temp=' "$SDD/state.conf")" "shell_temp=30" "旧的高基准收到 30℃"
for _k in aggr wall fast_cap sentinel_limit battery_limit curr_max curr_edge cool_guard; do
    grep -q "^$_k=" "$SDD/state.conf" && ng "升级后仍残留已删除的键 $_k" || ok "升级清掉废弃键 $_k"
done
eq "$(head -1 /opt/qc/files/vendor/etc/charging_0.txt)" "550,3000,4500" "覆盖层按用户 curve_offset 重建"

# 手动关过（off_manual=1）：升级不能把用户重新打开
printf 'temp_mode=off\nshell_temp=30\nwall=42\naggr=10\noff_manual=1\ndefrev=2\ntick=15\n' >"$SDD/state.conf"
MODPATH=/opt/qc sh -c 'MODPATH=/opt/qc . /opt/qc/customize.sh' >/dev/null 2>&1
eq "$(grep '^temp_mode=' "$SDD/state.conf")" "temp_mode=off" "手动关闭的用户升级后仍保持 off"

# 旧版被熔断写成 off（没有 off_manual 标记）：升级回到默认值
# 这是用户实际遇到的情况——一次过热就永久 off，重装也回不来。
printf 'temp_mode=off\nshell_temp=30\nwall=42\naggr=10\ndefrev=2\ntick=15\n' >"$SDD/state.conf"
MODPATH=/opt/qc sh -c 'MODPATH=/opt/qc . /opt/qc/customize.sh' >/dev/null 2>&1
eq "$(grep '^temp_mode=' "$SDD/state.conf")" "temp_mode=charge" "被熔断改成 off 的升级后自动恢复"
eq "$(grep '^off_manual=' "$SDD/state.conf")" "off_manual=0" "恢复后写入 off_manual=0"

# 手动关闭会留下标记，下次升级不再覆盖
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh temp off >/dev/null 2>&1
eq "$(grep '^off_manual=' "$SDD/state.conf")" "off_manual=1" "手动关闭写入标记"
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh temp charge >/dev/null 2>&1
eq "$(grep '^off_manual=' "$SDD/state.conf")" "off_manual=0" "重新开启清除标记"

# 3.1.4：迁移不再覆盖用户手改的伪装温度（3.1.3 把所有人的 25 都改成了 30）
printf 'temp_mode=charge\nshell_temp=25\nshell_temp_manual=1\ndefrev=3\n' >"$SDD/state.conf"
MODPATH=/opt/qc sh -c 'MODPATH=/opt/qc . /opt/qc/customize.sh' >/tmp/install6.log 2>&1
eq "$(grep '^shell_temp=' "$SDD/state.conf")" "shell_temp=25" "手改过的 25℃ 升级后保留"

# 3.1.2 及更早的默认就是 25（3.1.3 之前没有 manual 标记，无法区分默认和手改）：
# 25 贴着部分平台的低温限流线，统一抬到 30，并明确告诉用户怎么回退。
printf 'temp_mode=charge\nshell_temp=25\ndefrev=3\n' >"$SDD/state.conf"
MODPATH=/opt/qc sh -c 'MODPATH=/opt/qc . /opt/qc/customize.sh' >/tmp/install7.log 2>&1
eq "$(grep '^shell_temp=' "$SDD/state.conf")" "shell_temp=30" "无标记的 25℃ 抬到 30"
grep -q "伪装温度 25℃ → 30℃" /tmp/install7.log && ok "给出 25→30 的迁移提示" || ng "缺 25→30 提示"

# 3.1.3 被无条件迁移过的人：值是 30、没有标记、defrev=5。
# 不能静默改，但必须给出提示。3.1.8 前提示的是「可试回旧基准 25℃」—— 而 25℃
# 正是低温限流区间，往那儿调只会更慢，所以改成往高处建议并写明代价。
printf 'temp_mode=charge\nshell_temp=30\ndefrev=5\n' >"$SDD/state.conf"
MODPATH=/opt/qc sh -c 'MODPATH=/opt/qc . /opt/qc/customize.sh' >/tmp/install8.log 2>&1
eq "$(grep '^shell_temp=' "$SDD/state.conf")" "shell_temp=30" "3.1.3 迁移来的 30℃ 保持"
eq "$(grep '^defrev=' "$SDD/state.conf")" "defrev=6" "defrev 升到 6"
grep -q "可试 base 32" /tmp/install8.log && ok "30℃ 用户收到调温提示" || ng "缺调温提示"
grep -q "base 25" /tmp/install8.log && ng "仍在建议调回 25℃（更慢）" || ok "不再建议调回 25℃"

echo "===== T10b 关闭伪装不再伪造 shell-temp ====="
# 3.1.4 为了避开「写 0 被读成 0℃」在关闭时写死 30℃，结果节点永久停在假值，
# 与「关闭」语义相反。现在关闭时整段不写，交还驱动。
: >/tmp/st.fake
out=$(SD_SHELL_TEMP=/tmp/st.fake MODDIR=/opt/qc sh -c '
. /opt/qc/lib/qc.sh
sd_shell_emul 30
a=$(tail -1 "$SD_SHELL_TEMP" 2>/dev/null)
sd_shell_emul 0
b=$(tail -1 "$SD_SHELL_TEMP" 2>/dev/null)
printf "%s|%s" "$a" "$b"')
eq "$(printf "%s" "$out" | cut -d"|" -f1)" "9 30000" "开启时写 30℃"
eq "$(printf '%s' "$out" | cut -d'|' -f2)" "9 30000" "关闭时不再改写 shell-temp"
rm -f /tmp/st.fake

echo "===== T10c overrides off 时开机不重建 ====="
printf 'temp_mode=charge\nshell_temp=30\ndefrev=6\noverrides_off=1\n' >"$SDD/state.conf"
printf '0\n' >"$SDD/boot.count"
SD_MODDIR=/opt/qc SD_DATA=$SDD sh /opt/qc/post-fs-data.sh >/dev/null 2>&1
grep -q "配置改写已关闭" "$SD_LOG" && ok "开机跳过覆盖层" || ng "未跳过覆盖层"
grep -q "覆盖层为空，现场生成" "$SD_LOG" && ng "仍在打「覆盖层为空」噪音" || ok "无多余生成日志"
printf 'temp_mode=charge\nshell_temp=30\ndefrev=6\noverrides_off=0\n' >"$SDD/state.conf"
printf '0\n' >"$SDD/boot.count"

echo "===== T11 刷新率 ====="
rm -f /tmp/settings.db
MODPATH=/opt/qc sh -c 'MODPATH=/opt/qc . /opt/qc/customize.sh' >/dev/null 2>&1
printf 'peak_refresh_rate=90\n' >/tmp/settings.db
SD_MODDIR=/opt/qc sh /opt/qc/action.sh hz 120 >/tmp/hz.log 2>&1
eq "$?" "0" "hz 120 执行成功"
eq "$(settings get system peak_refresh_rate)" "120" "peak 写入 120"
eq "$(settings get system min_refresh_rate)" "120" "min 写入 120"
eq "$(grep '^hz=' "$SDD/state.conf")" "hz=120" "state 记录 hz=120"
eq "$(grep '^hz_prev_peak=' "$SDD/state.conf")" "hz_prev_peak=90" "备份原值 90"
J=$(SD_NO_DAEMON=1 sh /opt/qc/action.sh json 2>/dev/null)
echo "$J" | grep -q '"hz":"120"' && ok "json hz=120" || ng "json hz 错误"
echo "$J" | grep -q '"hz_now":120' && ok "json hz_now=120" || ng "json hz_now 错误"
# WebUI 靠 hz_list 把本机没有的档位灰掉、拖不过去。顺序必须和
# get-supported-modes 一致（按 Hz 升序），否则前端格子和实际档位会错位。
eq "$(echo "$J" | sed -n 's/.*"hz_list":"\([^"]*\)".*/\1/p')"    "60 90 120 144 165 185" "json hz_list 是本机模式表"
# 缓存：第二次不能再拉一次 app_process（json 每秒被拉一次）
rm -f "$SDD/run/hz.list" 2>/dev/null
SD_NO_DAEMON=1 sh /opt/qc/action.sh json >/dev/null 2>&1
[ -s "$SDD/run/hz.list" ] && ok "hz_list 落盘缓存" || ng "hz_list 没缓存"
eq "$(cat "$SDD/run/hz.list" 2>/dev/null)" "60 90 120 144 165 185" "缓存内容完整"
SD_MODDIR=/opt/qc sh /opt/qc/action.sh hz 75 >/dev/null 2>&1
eq "$?" "1" "不支持的 75Hz 被拒绝（不在设备模式表里）"
eq "$(settings get system peak_refresh_rate)" "120" "拒绝后原值不变"
# 165 / 185 是 2025 年机型的主力档，必须能写进去；186 超出范围要拦
SD_MODDIR=/opt/qc sh /opt/qc/action.sh hz 165 >/dev/null 2>&1
eq "$?" "0" "hz 165 执行成功"
eq "$(settings get system peak_refresh_rate)" "165" "peak 写入 165"
SD_MODDIR=/opt/qc sh /opt/qc/action.sh hz 185 >/dev/null 2>&1
eq "$?" "0" "hz 185 执行成功"
eq "$(settings get system peak_refresh_rate)" "185" "peak 写入 185"
eq "$(grep '^hz=' "$SDD/state.conf")" "hz=185" "state 记录 hz=185"
SD_MODDIR=/opt/qc sh /opt/qc/action.sh hz 186 >/dev/null 2>&1
eq "$?" "1" "186 超出范围被拒绝"
eq "$(settings get system peak_refresh_rate)" "185" "拒绝后仍是 185"
SD_MODDIR=/opt/qc sh /opt/qc/action.sh hz off >/dev/null 2>&1
eq "$(settings get system peak_refresh_rate)" "90" "关闭后还原到 90"
eq "$(grep '^hz=' "$SDD/state.conf")" "hz=off" "state hz=off"

rm -f /tmp/settings.db
SD_MODDIR=/opt/qc sh /opt/qc/action.sh hz 144 >/dev/null 2>&1
eq "$(grep '^hz_prev_peak=' "$SDD/state.conf")" "hz_prev_peak=" "原值为空时备份为空"
SD_MODDIR=/opt/qc sh /opt/qc/action.sh hz off >/dev/null 2>&1
eq "$(settings get system peak_refresh_rate)" "" "原值为空时关闭即删除"

echo "===== T12 功耗读数 ====="
printf '%s\n' '-1500000' >/sys/class/power_supply/battery/current_now
printf '%s\n' '4200000' >/sys/class/power_supply/battery/voltage_now
printf 'Discharging\n' >/sys/class/power_supply/battery/status
printf '80\n' >/sys/class/power_supply/battery/capacity
printf '380\n' >/sys/class/power_supply/battery/temp
P=$(sh /opt/qc/action.sh power 2>/dev/null)
echo "$P" | grep -q '"ma":-1500' && ok "电流 µA→mA" || ng "电流换算错误: $P"
echo "$P" | grep -q '"mv":4200' && ok "电压 µV→mV" || ng "电压换算错误: $P"
echo "$P" | grep -q '"w":6.30' && ok "功率 6.30W" || ng "功率计算错误: $P"
echo "$P" | grep -q '"temp":38' && ok "温度 380→38℃" || ng "温度换算错误"
echo "$P" | grep -q '"cap":80' && ok "电量 80" || ng "电量错误"
echo "$P" | grep -q '"status":"Discharging"' && ok "状态字段" || ng "状态字段错误"
printf '%s\n' '1200' >/sys/class/power_supply/battery/current_now
printf '%s\n' '4200' >/sys/class/power_supply/battery/voltage_now
P2=$(sh /opt/qc/action.sh power 2>/dev/null)
echo "$P2" | grep -q '"ma":-1200' && ok "mA 单位保留，放电符号归一为负" || ng "mA 单位误判: $P2"
echo "$P2" | grep -q '"w":5.04' && ok "mA×mV 功率 5.04W" || ng "mA 功率错误"
printf 'Charging\n' >/sys/class/power_supply/battery/status
printf '%s\n' '-1500000' >/sys/class/power_supply/battery/current_now
printf '%s\n' '4200000' >/sys/class/power_supply/battery/voltage_now

echo "===== T13 模块描述同步 ====="
SD_DATA=$SDD SD_MODDIR=/opt/qc sh /opt/qc/uninstall.sh >/dev/null 2>&1
sleep 1
MODPATH=/opt/qc sh -c 'MODPATH=/opt/qc . /opt/qc/customize.sh' >/dev/null 2>&1
SD_MODDIR=/opt/qc sh /opt/qc/post-fs-data.sh >/dev/null 2>&1

# 装完还没重启：描述只留状态，不写档位（配置还没生效，写摘要反而误导）
D=$(sed -n 's/^description=//p' /opt/qc/module.prop)
case "$D" in *"请重启"*) ok "安装后描述提示重启" ;; *) ng "安装后描述: $D" ;; esac
case "$D" in *"温控档位"*) ng "未重启不该写档位: $D" ;; *) ok "未重启不写档位摘要" ;; esac
eq "$(grep -c '^description=' /opt/qc/module.prop)" "1" "description 只有一行"
eq "$(grep '^version=' /opt/qc/module.prop)" "$(grep '^version=' /mod/module.prop)" "版本行未被改写"
eq "$(grep '^author=' /opt/qc/module.prop)" "author=Xiaohao" "作者行未被改写"
eq "$(grep '^id=' /opt/qc/module.prop)" "id=quickcharge" "id 行未被改写"

# 守护起来之后才写摘要，状态排在最前
fake_daemon_start
MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_sync_desc' >/dev/null 2>&1
D=$(sed -n 's/^description=//p' /opt/qc/module.prop)
case "$D" in "✅ 运行中 · 温度伪装"*) ok "运行中描述：状态在前，温度紧随" ;; *) ng "运行中描述: $D" ;; esac
# 装机默认 temp_mode=charge，描述应如实写"仅充电"
case "$D" in *"仅充电"*) ok "默认仅充电状态写进描述" ;; *) ng "默认状态不符: $D" ;; esac
case "$D" in *"配置 8 项"*) ok "描述含挂载数" ;; *) ng "描述缺挂载数: $D" ;; esac

# 幂等：状态没变时不该再写盘
M1=$(md5sum /opt/qc/module.prop | awk '{print $1}')
MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_sync_desc' >/dev/null 2>&1
M2=$(md5sum /opt/qc/module.prop | awk '{print $1}')
eq "$M2" "$M1" "状态未变时不重写 module.prop"

SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh temp static >/dev/null 2>&1
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh base 28 >/dev/null 2>&1
D=$(sed -n 's/^description=//p' /opt/qc/module.prop)
case "$D" in *"温度伪装 28℃"*) ok "base 28 同步到描述" ;; *) ng "伪装温度未同步: $D" ;; esac

SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh gear 4 >/dev/null 2>&1
D=$(sed -n 's/^description=//p' /opt/qc/module.prop)
case "$D" in *"温度伪装 28℃"*) ok "已删的 gear 命令不影响描述" ;; *) ng "gear 改坏了描述: $D" ;; esac

SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh hz 120 >/dev/null 2>&1
D=$(sed -n 's/^description=//p' /opt/qc/module.prop)
case "$D" in *"高刷 120Hz"*) ok "高刷状态同步" ;; *) ng "高刷未同步: $D" ;; esac
case "$D" in *"配置 8 项"*) ok "改高刷后挂载数仍在" ;; *) ng "挂载数丢失: $D" ;; esac

SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh temp off >/dev/null 2>&1
D=$(sed -n 's/^description=//p' /opt/qc/module.prop)
case "$D" in *"温度伪装关闭"*) ok "关闭伪装后描述改为温度伪装关闭" ;; *) ng "关闭状态未同步: $D" ;; esac

SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh temp charge >/dev/null 2>&1
D=$(sed -n 's/^description=//p' /opt/qc/module.prop)
case "$D" in *"仅充电"*) ok "仅充电模式有标注" ;; *) ng "仅充电未标注: $D" ;; esac

# 切到「仅充电」时若没插电，已写入的伪装必须立刻撤掉。
# 不能等下一个 tick —— tick 调到 300 秒时就是五分钟的高温伪装。
printf 'Discharging\n' >/sys/class/power_supply/battery/status
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh temp static 30 >/dev/null 2>&1
eq "$(cat /sys/class/thermal/thermal_zone0/emul_temp)" "30000" "static 立即写入伪装"
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh temp charge >/dev/null 2>&1
eq "$(cat /sys/class/thermal/thermal_zone0/emul_temp)" "0" "未插电切仅充电：立即撤掉伪装"
eq "$(SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_state_get temp_mode off')" "charge" "未插电切仅充电：模式已记录"

printf 'Charging\n' >/sys/class/power_supply/battery/status
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh temp static 30 >/dev/null 2>&1
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh temp charge >/dev/null 2>&1
eq "$(cat /sys/class/thermal/thermal_zone0/emul_temp)" "30000" "插电切仅充电：保留伪装"

# 越界命令不写盘：描述应保持上一条
B1=$(md5sum /opt/qc/module.prop | awk '{print $1}')
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh base 99 >/dev/null 2>&1
B2=$(md5sum /opt/qc/module.prop | awk '{print $1}')
eq "$B2" "$B1" "被拒绝的 base 99 不改描述"

# 管理器列表会截断长描述：状态必须排最前，档位紧随其后
case "$D" in "✅ 运行中 · 温度伪装"*) ok "描述状态在前、温度紧随" ;; *) ng "描述格式异常: $D" ;; esac
fake_daemon_stop

echo "===== T14 功耗读取（bcc_parms 双电芯）====="
mkdir -p /sys/class/oplus_chg/battery
: >/sys/class/oplus_chg/battery/bcc_parms

# 双电芯串联：每芯 4.4V、电流 3A → 总压 8.8V、26.40W。
# power_supply 故意只报单芯 4.4V，用来验证确实走了 bcc_parms。
printf '0,0,0,0,0,0,4400,0,3000,0,0,4400,0,0,0,0,0,0,0\n' >/sys/class/oplus_chg/battery/bcc_parms
printf 'Charging\n'       >/sys/class/power_supply/battery/status
printf '4400000\n'        >/sys/class/power_supply/battery/voltage_now
printf '3000000\n'        >/sys/class/power_supply/battery/current_now
printf '370\n'            >/sys/class/power_supply/battery/temp
printf '66\n'             >/sys/class/power_supply/battery/capacity
P=$(SD_NO_DAEMON=1 sh /opt/qc/action.sh power 2>/dev/null)
echo "$P"
echo "$P" | grep -q '"ma":3000'    && ok "bcc 电流原值取用"      || ng "电流错误: $P"
echo "$P" | grep -q '"mv":8800'    && ok "双电芯电压相加 8.8V"   || ng "电压未相加: $P"
echo "$P" | grep -q '"w":26.40'    && ok "功率 26.40W"          || ng "功率错误: $P"
echo "$P" | grep -q '"cells":2'    && ok "标记双电芯"            || ng "cells 错误: $P"
echo "$P" | grep -q '"src":"bcc"'  && ok "数据来源 bcc"          || ng "来源错误: $P"
echo "$P" | grep -q '"temp":37'    && ok "温度仍走 power_supply" || ng "温度错误: $P"

# 单电芯：第二位电压为 0，不该相加
printf '0,0,0,0,0,0,4400,0,3000,0,0,0,0,0,0,0,0,0,0\n' >/sys/class/oplus_chg/battery/bcc_parms
P=$(SD_NO_DAEMON=1 sh /opt/qc/action.sh power 2>/dev/null)
echo "$P" | grep -q '"mv":4400'   && ok "单电芯不相加"  || ng "单芯电压错误: $P"
echo "$P" | grep -q '"w":13.20'   && ok "单芯功率 13.20W" || ng "单芯功率错误: $P"
echo "$P" | grep -q '"cells":1'   && ok "标记单电芯"    || ng "单芯 cells 错误: $P"

# 字段数不对就必须放弃，不能拿错位的索引去算
printf '0,0,0,0,0,0,4400,0,3000,0,0,0,0,0,0,0,0,0\n' >/sys/class/oplus_chg/battery/bcc_parms
P=$(SD_NO_DAEMON=1 sh /opt/qc/action.sh power 2>/dev/null)
echo "$P" | grep -q '"src":"ps"' && ok "字段数不符时退回通用节点" || ng "未退回: $P"
echo "$P" | grep -q '"w":13.20'  && ok "退回后按 µV/µA 换算"      || ng "退回功率错误: $P"

# 第一路电压为 0 → 同样放弃
printf '0,0,0,0,0,0,0,0,3000,0,0,4400,0,0,0,0,0,0,0\n' >/sys/class/oplus_chg/battery/bcc_parms
P=$(SD_NO_DAEMON=1 sh /opt/qc/action.sh power 2>/dev/null)
echo "$P" | grep -q '"src":"ps"' && ok "电压为 0 时退回通用节点" || ng "v0=0 未退回: $P"

# 符号校正：充电状态给负电流，应翻正
printf '0,0,0,0,0,0,4400,0,-3000,0,0,4400,0,0,0,0,0,0,0\n' >/sys/class/oplus_chg/battery/bcc_parms
printf 'Charging\n' >/sys/class/power_supply/battery/status
P=$(SD_NO_DAEMON=1 sh /opt/qc/action.sh power 2>/dev/null)
echo "$P" | grep -q '"ma":3000' && ok "充电时负电流翻正" || ng "符号未校正: $P"

# 放电状态给正电流，应翻负
printf '0,0,0,0,0,0,4400,0,2000,0,0,4400,0,0,0,0,0,0,0\n' >/sys/class/oplus_chg/battery/bcc_parms
printf 'Discharging\n' >/sys/class/power_supply/battery/status
P=$(SD_NO_DAEMON=1 sh /opt/qc/action.sh power 2>/dev/null)
echo "$P" | grep -q '"ma":-2000' && ok "放电时正电流翻负" || ng "放电符号未校正: $P"
echo "$P" | grep -q '"w":17.60' && ok "功率用绝对值 17.60W" || ng "放电功率错误: $P"

# 校准倍率
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh pscale 200 >/dev/null 2>&1
P=$(SD_NO_DAEMON=1 sh /opt/qc/action.sh power 2>/dev/null)
echo "$P" | grep -q '"ma":-4000' && ok "校准 200% 电流翻倍" || ng "校准未生效: $P"
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh pscale 49 >/dev/null 2>&1
eq "$?" "1" "pscale 49 被拒绝"
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh pscale 100 >/dev/null 2>&1

rm -rf /sys/class/oplus_chg
printf 'Charging\n' >/sys/class/power_supply/battery/status
printf '%s\n' '-1500000' >/sys/class/power_supply/battery/current_now
printf '%s\n' '4200000' >/sys/class/power_supply/battery/voltage_now
P=$(SD_NO_DAEMON=1 sh /opt/qc/action.sh power 2>/dev/null)
echo "$P" | grep -q '"src":"ps"' && ok "无 bcc 节点时走通用路径" || ng "降级失败: $P"

echo "===== T15 全局高刷：稳定性 / 覆盖场景 / 安全边界 ====="

# 升级 settings 桩：区分 system / secure / global 命名空间（真机就是这样），
# 并加两个开关：reject 模拟厂商锁死写入，writes 记录实际尝试写入的次数。
cat >/usr/local/bin/settings <<'EOS'
#!/bin/sh
DB=/tmp/settings.db
ns=$2; k=$3; v=$4
key="$ns/$k"
case "$1" in
  get)
    r=$(grep "^$key=" "$DB" 2>/dev/null | cut -d= -f2-)
    printf '%s\n' "${r:-null}" ;;
  put)
    printf '%s\n' "$key" >>/tmp/settings.writes
    [ -f /tmp/settings.reject ] && exit 0
    grep -v "^$key=" "$DB" 2>/dev/null >"$DB.t"
    printf '%s=%s\n' "$key" "$v" >>"$DB.t"
    mv -f "$DB.t" "$DB" ;;
  delete)
    grep -v "^$key=" "$DB" 2>/dev/null >"$DB.t"; mv -f "$DB.t" "$DB" ;;
  list)
    # 真机 settings list system 输出 key=value；模块用它一次取回 peak+min
    [ "$ns" = "system" ] && sed -n 's|^system/||p' "$DB" ;;
esac
EOS
chmod +x /usr/local/bin/settings

# 清掉 T13 留下的高刷状态，重置成"系统原本 120Hz 智能切换"
sed -i '/^hz=/d;/^hz_hard=/d;/^hz_prev_/d' "$SDD/state.conf" 2>/dev/null
printf 'system/peak_refresh_rate=120\nsystem/min_refresh_rate=60\nsecure/match_content_frame_rate=3\nglobal/low_power=0\n' >/tmp/settings.db
rm -f /tmp/settings.reject /tmp/settings.writes

cat >/tmp/hzenv <<'EOS'
. /opt/qc/lib/qc.sh
EOS

# --- soft 档：只表达偏好
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh hz 144 >/dev/null 2>&1
eq "$(settings get system peak_refresh_rate)" "144" "soft: peak 写 144"
eq "$(settings get system min_refresh_rate)" "144" "soft: min 写 144"
eq "$(settings get secure match_content_frame_rate)" "3" "soft: 不碰内容帧率策略"
eq "$(SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_state_get hz_hard 0')" "0" "soft: hz_hard=0"

# --- hard 档：额外的内容帧率锁定
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh hz 144 hard >/dev/null 2>&1
eq "$(settings get secure match_content_frame_rate)" "1" "hard: 内容帧率置 NEVER"
eq "$(SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_state_get hz_hard 0')" "1" "hard: hz_hard=1"
eq "$(SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_state_get hz_prev_mcfr')" "3" "hard: 记住原始偏好 3"

# --- 系统把键改回 60：看护必须补写
settings put system peak_refresh_rate 60
settings put system min_refresh_rate 60
R=$(SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_hz_guard; echo $?')
eq "$R" "1" "hard: 检测到改回并补写"
eq "$(settings get system peak_refresh_rate)" "144" "hard: peak 补回 144"
eq "$(settings get system min_refresh_rate)" "144" "hard: min 补回 144"

R=$(SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_hz_guard; echo $?')
eq "$R" "0" "hard: 键值正确时零写入"

# --- 省电模式：投票优先级高于用户设置，主动退让
settings put global low_power 1
settings put system peak_refresh_rate 60
R=$(SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_hz_guard; echo $?')
eq "$R" "3" "省电模式: 返回 3 并退让"
eq "$(settings get system peak_refresh_rate)" "60" "省电模式: 不与系统抢写"
settings put global low_power 0

# --- 厂商锁死写入：连续失败后必须停手，不能每 tick 打一次架
settings put system peak_refresh_rate 60
rm -f /tmp/settings.writes
touch /tmp/settings.reject
R=$(SD_MODDIR=/opt/qc sh -c '
    . /opt/qc/lib/qc.sh
    sd_hz_guard; a=$?
    sd_hz_guard; b=$?
    sd_hz_guard; c=$?
    sd_hz_guard; d=$?
    echo "$a$b$c$d"')
eq "$R" "2222" "写不进去: 始终报 2"
eq "$(grep -c 'system/peak_refresh_rate' /tmp/settings.writes)" "3" "写不进去: 第 4 次起停止写入"
rm -f /tmp/settings.reject

# --- 状态文本
settings put system peak_refresh_rate 144
settings put system min_refresh_rate 144
eq "$(SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_hz_state_text')" "ok" "状态: ok"
settings put system peak_refresh_rate 60
eq "$(SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_hz_state_text')" "drift" "状态: drift"
settings put system peak_refresh_rate 144
settings put global low_power 1
eq "$(SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_hz_state_text')" "low_power" "状态: low_power"
settings put global low_power 0

# --- JSON 契约
J=$(SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh json)
echo "$J" | grep -q '"hz":"144"'        && ok "JSON: hz=144"       || ng "JSON hz: $J"
echo "$J" | grep -q '"hz_hard":1'       && ok "JSON: hz_hard=1"    || ng "JSON hz_hard: $J"
echo "$J" | grep -q '"hz_state":"ok"'   && ok "JSON: hz_state=ok"  || ng "JSON hz_state: $J"

# --- 描述（要守护在跑才写摘要，造个现场）
fake_daemon_start
MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_sync_desc' >/dev/null 2>&1
D=$(sed -n 's/^description=//p' /opt/qc/module.prop)
case "$D" in *"高刷 144Hz 锁定"*) ok "描述标注「锁定」" ;; *) ng "描述缺锁定: $D" ;; esac

# --- 关闭强制锁定：档位保留，内容帧率交还系统
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh hzguard off >/dev/null 2>&1
eq "$(settings get secure match_content_frame_rate)" "3" "关闭锁定: 内容帧率还原 3"
eq "$(settings get system peak_refresh_rate)" "144" "关闭锁定: 档位仍是 144Hz"
D=$(sed -n 's/^description=//p' /opt/qc/module.prop)
case "$D" in *"锁定"*) ng "关闭锁定后描述仍写锁定" ;; *) ok "关闭锁定后描述不再写锁定" ;; esac
fake_daemon_stop

# --- 完全关闭：逐键还原
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh hz off >/dev/null 2>&1
eq "$(settings get system peak_refresh_rate)" "120" "关闭: peak 还原 120"
eq "$(settings get system min_refresh_rate)" "60" "关闭: min 还原 60"
eq "$(settings get secure match_content_frame_rate)" "3" "关闭: 内容帧率还原 3"
eq "$(SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_state_get hz off')" "off" "关闭: 状态 off"

# --- 原本没有该键：关闭必须是 delete，不能留下 "null" 字符串
printf 'global/low_power=0\n' >/tmp/settings.db
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh hz 120 >/dev/null 2>&1
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh hz off >/dev/null 2>&1
eq "$(settings get system peak_refresh_rate)" "null" "原值为空: 关闭后回到 null"

# --- 写失败必须回滚，不留"显示已开、实际没开"的半套状态
printf 'system/peak_refresh_rate=120\nsystem/min_refresh_rate=60\nglobal/low_power=0\n' >/tmp/settings.db
touch /tmp/settings.reject
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh hz 144 >/tmp/hzset.log 2>&1
eq "$?" "1" "写失败: 退出码 1"
grep -q "写入失败" /tmp/hzset.log && ok "写失败: 有明确提示" || ng "写失败: 无提示"
eq "$(SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_state_get hz off')" "off" "写失败: 状态未开启"
rm -f /tmp/settings.reject

# --- 非法档位
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh hz 30 >/dev/null 2>&1
eq "$?" "1" "30Hz 被拒绝"
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh hz 200 >/dev/null 2>&1
eq "$?" "1" "200Hz 被拒绝"
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh hz abc >/dev/null 2>&1
eq "$?" "1" "非数字被拒绝"

# --- 重启后 hard 档要连内容帧率一起补
printf 'system/peak_refresh_rate=60\nsystem/min_refresh_rate=60\nsecure/match_content_frame_rate=2\nglobal/low_power=0\n' >/tmp/settings.db
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh hz 144 hard >/dev/null 2>&1
settings put system peak_refresh_rate 60
settings put secure match_content_frame_rate 2
SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_hz_boot'
eq "$(settings get system peak_refresh_rate)" "144" "开机: peak 补写"
eq "$(settings get secure match_content_frame_rate)" "1" "开机: 内容帧率策略补写"

# --- soft 档守护零干预
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh hzguard off >/dev/null 2>&1
settings put system peak_refresh_rate 60
R=$(SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_hz_guard; echo $?')
eq "$R" "0" "soft: 守护不干预"
eq "$(settings get system peak_refresh_rate)" "60" "soft: 保留系统选择"

echo "===== T16 仅充电模式：守护级验证 ====="

# 这个模式的每 tick 实现曾在 2.6.3 重构时被整段删掉，但 service.sh 仍在调
# sd_charge_tick —— 结果是每 tick 报 not found，「仅充电」完全不生效。
# 这里直接跑真守护，不调函数，防的是同一种回归。

: >/sys/class/thermal/thermal_zone0/emul_temp
printf 'Charging\n' >/sys/class/power_supply/battery/status
printf '50\n'       >/sys/class/power_supply/battery/capacity
printf '38000\n'    >/sys/class/thermal/thermal_zone1/temp
printf '40000\n'    >/sys/class/thermal/thermal_zone2/temp
printf 'temp_mode=charge\nshell_temp=28\ntick=5\ndefrev=3\n' >"$SDD/state.conf"
SD_DATA=$SDD SD_MODDIR=/opt/qc sh /opt/qc/service.sh --daemon >/tmp/d16.log 2>&1 &
D16=$!
wait_eq "/sys/class/thermal/thermal_zone0/emul_temp" "28000" 4 "仅充电+插电：写入伪装"
grep -q 'sd_charge_tick: not found' /tmp/d16.log && ng "守护调用 sd_charge_tick 失败" || ok "守护无 not found"

# 拔电：下一 tick 必须归零，交回系统真实读数
printf 'Discharging\n' >/sys/class/power_supply/battery/status
# charge 档内部固定 10 秒一轮，不受 tick 影响；超时按这个周期给足，
# 不能按"守护 tick=5"拍脑袋，否则偶发挂在启动相位上。
wait_eq "/sys/class/thermal/thermal_zone0/emul_temp" "0" 14 "仅充电+拔电：还原真实读数"

# 重新插电：伪装恢复（charge 档内部 10 秒一轮，等待要够两个周期）
printf 'Charging\n' >/sys/class/power_supply/battery/status
wait_eq "/sys/class/thermal/thermal_zone0/emul_temp" "28000" 14 "仅充电+重新插电：恢复伪装"

# 电量过了老阈值也不再交还：3.1.0 起没有这根线
printf '60\n' >/sys/class/power_supply/battery/capacity
sleep 6
eq "$(cat /sys/class/thermal/thermal_zone0/emul_temp)" "28000" "仅充电+电量 60%：仍继续伪装"
kill -TERM "$D16" 2>/dev/null; wait_dead "$D16"

# 全局方案：拔电也继续伪装（与仅充电的差别就在这一条）
: >/sys/class/thermal/thermal_zone0/emul_temp
printf 'temp_mode=static\nshell_temp=28\ntick=5\ndefrev=3\n' >"$SDD/state.conf"
printf 'Discharging\n' >/sys/class/power_supply/battery/status
SD_DATA=$SDD SD_MODDIR=/opt/qc sh /opt/qc/service.sh --daemon >/tmp/d16b.log 2>&1 &
D16B=$!
wait_eq "/sys/class/thermal/thermal_zone0/emul_temp" "28000" 4 "全局运行+拔电：仍伪装"
kill -TERM "$D16B" 2>/dev/null; wait_dead "$D16B"

# 关闭再开启不能丢壳温档位（原来 off 会把 shell_temp 清零，再开回落 30℃）
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh temp static 30 >/dev/null 2>&1
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh temp off >/dev/null 2>&1
eq "$(SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_state_get shell_temp')" "30" "关闭后保留壳温档位"
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh temp static >/dev/null 2>&1
eq "$(cat /sys/class/thermal/thermal_zone0/emul_temp)" "30000" "重新开启用回 30℃"

# 开机恢复：charge 档在位时不能等第一个 tick（tick=30，3 秒内不可能轮到）。
# 必须走无参启动：--daemon 会直接进循环，跳过 sd_apply_state。
: >/sys/class/thermal/thermal_zone0/emul_temp
printf 'temp_mode=charge\nshell_temp=28\ntick=30\ndefrev=3\n' >"$SDD/state.conf"
printf 'Charging\n' >/sys/class/power_supply/battery/status
printf '50\n'     >/sys/class/power_supply/battery/capacity
SD_DATA=$SDD SD_MODDIR=/opt/qc sh /opt/qc/service.sh >/tmp/d16c.log 2>&1 &
wait_eq "/sys/class/thermal/thermal_zone0/emul_temp" "28000" 3 "开机即伪装：不等 tick"
# 这一步以前是「读 pid 文件再 kill」：emul 是 sd_apply_state 写的，写在启动守护之前，
# 抢在这中间时 pid 文件还不存在，kill 落空 → 旧守护活着 → 下面的 --daemon 直接
# 退出「已有守护在运行」，tick=60 的用例要等满一个 30s 周期才看到写入。
# 改走 sd_daemon_stop：它按「谁是守护」找进程并清锁，不依赖文件何时出现。
SD_DATA=$SDD SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_daemon_stop' >/dev/null 2>&1
sleep 1

# tick 很大时，仅充电档也必须尽快感知拔电（内部周期固定 10 秒，不受 tick 拖累）
: >/sys/class/thermal/thermal_zone0/emul_temp
printf 'temp_mode=charge\nshell_temp=28\ntick=60\ndefrev=3\n' >"$SDD/state.conf"
printf 'Charging\n' >/sys/class/power_supply/battery/status
printf '50\n'       >/sys/class/power_supply/battery/capacity
SD_DATA=$SDD SD_MODDIR=/opt/qc sh /opt/qc/service.sh --daemon >/tmp/d16d.log 2>&1 &
D16D=$!
wait_eq "/sys/class/thermal/thermal_zone0/emul_temp" "28000" 4 "tick=60 插电仍伪装"
printf 'Discharging\n' >/sys/class/power_supply/battery/status
wait_eq "/sys/class/thermal/thermal_zone0/emul_temp" "0" 12 "tick=60 拔电 12 秒内还原"
kill -TERM "$D16D" 2>/dev/null; wait_dead "$D16D"

# ============================================================ T17 传感器容错
echo
echo "===== T17 传感器容错 / 读数来源 ====="
# 上一组守护写的读数缓存还新鲜，不清掉这里会读到缓存而不是现场
rm -f "$SDD/run/sensor"
printf 'battery\n' >/sys/class/thermal/thermal_zone1/type
printf '46000\n'   >/sys/class/thermal/thermal_zone1/temp
printf 'xo-therm\n' >/sys/class/thermal/thermal_zone2/type
printf '45000\n'   >/sys/class/thermal/thermal_zone2/temp
printf 'temp_mode=charge\nshell_temp=25\ndefrev=3\n' >"$SDD/state.conf"

# 小数温度：部分平台 temp 写成 45.000，按整数校验会整条读不到
printf '47.000\n' >/sys/class/thermal/thermal_zone1/temp
eq "$(SD_MODDIR=/opt/qc sh /opt/qc/action.sh json | sed 's/.*"real":\([^,]*\).*/\1/')" "47" "小数温度被正确解析"

# 电池温区读不到时，必须换一个可用来源，而不是返回空。
# 顺序是电池温区 → 电量计 → 其余温区：电量计本身就在测电池，比板温准，
# 所以这里先落到 battery(ps)。
rm -f /sys/class/thermal/thermal_zone1/temp
J=$(SD_MODDIR=/opt/qc sh /opt/qc/action.sh json)
eq "$(printf '%s' "$J" | sed 's/.*"sentinel":"\([^"]*\)".*/\1/')" "battery(ps)" "坏温区被跳过（先接电量计）"
eq "$(printf '%s' "$J" | sed 's/.*"real":\([^,]*\).*/\1/')" "37" "坏温区改用可读来源的读数"
# 电量计也读不到时，才轮到备用温区
mv /sys/class/power_supply/battery/temp /tmp/batt.temp.bak
J=$(SD_MODDIR=/opt/qc sh /opt/qc/action.sh json)
eq "$(printf '%s' "$J" | sed 's/.*"sentinel":"\([^"]*\)".*/\1/')" "thermal_zone2" "电量计也没有时退到备用温区"
eq "$(printf '%s' "$J" | sed 's/.*"real":\([^,]*\).*/\1/')" "45" "备用温区读数 45℃"
mv /tmp/batt.temp.bak /sys/class/power_supply/battery/temp
printf '46000\n' >/sys/class/thermal/thermal_zone1/temp

# ============================================================ T18 NoMount 适配
echo
echo "===== T18 NoMount 注入 / 零挂载 ====="

NMD=/data/adb/modules/meta-nomount
mkdir -p "$NMD/bin/arm64-v8a"
# 桩要按真 CLI 的样子回话：ver 打协议版本、ls 列活跃规则。ls 恒返回空会让
# sd_nm_needs_inject 每轮都判「规则丢了」，于是「内容没变不该注入」的用例
# 反而被测出注入 —— 那是桩不真实，不是代码有问题。NM_LS_EMPTY=1 用来
# 专门模拟「重启后规则没了的」现场。
cat >"$NMD/bin/arm64-v8a/nomount" <<'EOS'
#!/bin/sh
printf '%s\n' "$*" >>/tmp/nm.calls
case "$1" in
    ver) echo 1 ;;
    ls)  [ -n "$NM_LS_EMPTY" ] || \
         find /opt/qc/system -type f 2>/dev/null | sed 's|^/opt/qc/system||' ;;
esac
exit 0
EOS
chmod +x "$NMD/bin/arm64-v8a/nomount"
rm -f /tmp/nm.calls
# 只有 del/add 才算真注入；`ls` 只是校验规则还在不在，每轮都会调一次。
_inj() { grep -q "^add " /tmp/nm.calls 2>/dev/null || grep -q "^del " /tmp/nm.calls 2>/dev/null; }

# 干净重装：customize 阶段就应该把镜像写进模块目录，开机不用再 reload
rm -rf "$SDD" /opt/qc
cp -a /mod /opt/qc && chmod +x /opt/qc/*.sh
MODPATH=/opt/qc sh -c 'MODPATH=/opt/qc . /opt/qc/customize.sh' >/tmp/t18inst.log 2>&1
eq "$?" "0" "NoMount 环境下安装成功"
eq "$(find /opt/qc/system -type f 2>/dev/null | wc -l | tr -d ' ')" "8" "安装即生成 8 个注入文件"
eq "$(wc -l <"$SDD/nm.list" 2>/dev/null | tr -d ' ')" "8" "注入清单 8 行"
grep -q "NoMount 接管" /tmp/t18inst.log && ok "安装日志说明 NoMount 接管" || ng "安装日志未说明 NoMount 接管"
eq "$(find /opt/qc/system -name "*.xml" | wc -l | tr -d " ")" "5" "注入路径结构与系统一致"

# 简介：NoMount 下 mounts.list 恒空，必须按注入数算，否则管理器里永远写"未挂载"
# 安装后是「待重启」，摘要要等守护起来才写，这里造个守护现场
fake_daemon_start
MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_sync_desc' >/dev/null 2>&1
grep -q '配置 8 项' /opt/qc/module.prop && ok "简介显示配置 8 项" || ng "简介未按注入数显示"
grep -q '未挂载' /opt/qc/module.prop && ng "简介仍写未挂载" || ok "简介不再写未挂载"
fake_daemon_stop

# post-fs-data：走注入，一条 bind mount 都不产生
SD_MODDIR=/opt/qc sh /opt/qc/post-fs-data.sh >/tmp/t18pfd.log 2>&1
eq "$(wc -l <"$SDD/mounts.list" 2>/dev/null | tr -d ' ')" "0" "开机零挂载（mounts.list 为空）"
# 清单与镜像在 customize 阶段已就位，开机这轮集合没变：只做 ls 校验
_inj && ng "集合未变却重复注入" || ok "集合未变不重复注入（只做 ls 校验）"
# 再跑一遍：同样只校验，不重复注入
rm -f /tmp/nm.calls
SD_MODDIR=/opt/qc sh /opt/qc/post-fs-data.sh >/tmp/t18pfd2.log 2>&1
_inj && ng "第二遍开机又注入了一次" || ok "开机第二遍幂等"

# 内容变更：必须原地覆盖（inode 不变），否则内核 rule 失效且要重扫
rm -f /tmp/nm.calls
INO1=$(stat -c %i /opt/qc/system/vendor/etc/thermallevel_to_fps.xml 2>/dev/null)
printf '<x/>' >>/opt/qc/files/vendor/etc/thermallevel_to_fps.xml
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh mount >/tmp/t18m1.log 2>&1
INO2=$(stat -c %i /opt/qc/system/vendor/etc/thermallevel_to_fps.xml 2>/dev/null)
eq "$INO2" "$INO1" "内容更新保持 inode"
grep -q '<x/>' /opt/qc/system/vendor/etc/thermallevel_to_fps.xml && ok "新内容已同步" || ng "新内容未同步"
_inj && ng "仅内容变化就重新注入了" || ok "仅内容变化不重新注入"

# 重启后 NoMount 的规则活在 RAM 里、清单还在：ls 空就该自动补注，
# 而不是等用户去面板点「热加载」。这是 3.2.3 修的第三个现象。
rm -f /tmp/nm.calls
NM_LS_EMPTY=1 SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh mount >/tmp/t18m3.log 2>&1
grep -q "^add " /tmp/nm.calls 2>/dev/null && ok "规则缺失时自动补注" || ng "规则缺失未补注"
rm -f /tmp/nm.calls

# 删掉一个覆盖文件：镜像要跟着删，并且必须重新注入一次
# （horae*.conf 3.0.8 起不再改写，这里用一个临时文件走同一条同步路径）
printf 'probe\n' >/opt/qc/files/vendor/etc/qc-sync-probe.conf
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh mount >/dev/null 2>&1
rm -f /opt/qc/files/vendor/etc/qc-sync-probe.conf
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh mount >/tmp/t18m2.log 2>&1
[ -f /opt/qc/system/vendor/etc/qc-sync-probe.conf ] && ng "多余注入文件没删" || ok "多余注入文件已删"
grep -q "^del " /tmp/nm.calls 2>/dev/null && grep -q "^add " /tmp/nm.calls 2>/dev/null \
    && ok "集合变化走 nm del + add 热注入" || ng "集合变化未重新注入"
eq "$(wc -l <"$SDD/nm.list" 2>/dev/null | tr -d ' ')" "8" "清单同步为 8 行"

# json 暴露生效方式，面板靠它区分"没挂"和"用注入代替挂载"
J=$(SD_MODDIR=/opt/qc sh /opt/qc/action.sh json)
printf '%s' "$J" | grep -q '"mount_mode":"nomount"' && ok "json 标注 nomount" || ng "json 未标注 nomount"
printf '%s' "$J" | grep -q '"nm_files":8' && ok "json 注入文件数正确" || ng "json 注入文件数错误"

# 彻底撤下：system 镜像清空，再撤规则
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh umount >/tmp/t18um.log 2>&1
eq "$(find /opt/qc/system -type f 2>/dev/null | wc -l | tr -d ' ')" "0" "purge 清空镜像"
eq "$(wc -l <"$SDD/nm.list" 2>/dev/null | tr -d ' ')" "0" "purge 清空清单"

# NoMount 被禁用时不能走注入，要回到 bind
printf '' >"$NMD/disable"
rm -f /tmp/nm.calls
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh mount >/tmp/t18m3.log 2>&1
SD_MODDIR=/opt/qc sh /opt/qc/action.sh json | grep -q '"mount_mode":"bind"' && ok "NoMount 禁用后回到 bind" || ng "NoMount 禁用后仍走注入"
rm -f "$NMD/disable"
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh umount >/dev/null 2>&1
rm -rf "$NMD"

# ============================================================ T19 守护可观测性
echo
echo "===== T19 心跳 / 读数缓存 / 无参数入口 ====="

# 无参数必须直接出状态。KernelSU 的执行环境没有 tty，进菜单只会卡住，
# 用户看到的就是"执行了但只有一堆选择:"。
printf 'temp_mode=static\nshell_temp=30\nwall=off\naggr=10\ntick=5\ndefrev=3\n' >"$SDD/state.conf"
OUT=$(SD_DATA=$SDD SD_MODDIR=/opt/qc timeout 10 sh /opt/qc/action.sh </dev/null 2>&1)
printf '%s' "$OUT" | grep -q '模式' && ok "无参数直接打印状态" || ng "无参数没打印状态"
printf '%s' "$OUT" | grep -q '选择:' && ng "无参数仍进交互菜单" || ok "无参数不进菜单"
printf '%s' "$OUT" | grep -q 'WebUI' && ok "提示改用 WebUI" || ng "没有提示 WebUI"

# 心跳 + 读数缓存：页面要靠它们判断"守护活着"并显示真实温度
printf '38000\n' >/sys/class/thermal/thermal_zone1/temp
rm -f "$SDD/run/hb" "$SDD/run/sensor"
SD_DATA=$SDD SD_MODDIR=/opt/qc sh /opt/qc/service.sh --daemon >/tmp/d19.log 2>&1 &
D19=$!
_i=0
while [ "$_i" -lt 50 ]; do
    [ -s "$SDD/run/hb" ] && [ -s "$SDD/run/sensor" ] && break
    sleep 0.2; _i=$((_i + 1))
done
[ -s "$SDD/run/hb" ] && ok "守护写心跳" || ng "没有心跳文件"
[ -s "$SDD/run/sensor" ] && ok "守护写读数缓存" || ng "没有读数缓存"

J=$(SD_DATA=$SDD SD_MODDIR=/opt/qc sh /opt/qc/action.sh json)
printf '%s' "$J" | grep -q '"real_src":"cache"' && ok "json 优先用缓存" || ng "json 没用缓存"
printf '%s' "$J" | grep -q '"daemon":true' && ok "json 认定守护在跑" || ng "json 没认出守护"
printf '%s' "$J" | grep -q '"daemon_age":[0-9-]' && ok "json 给出心跳年龄" || ng "json 缺心跳年龄"
printf '%s' "$J" | grep -q '"real":38' && ok "缓存里是守护读到的真实温度" || ng "缓存温度不对"

# 缓存过期后必须回退现场读，不能拿旧值冒充"现在"。
# 用"当前 uptime - 400 秒"构造，不能写 0：机器刚开机时 uptime 本身就小于
# 阈值，0 会被当成刚写过，测试自己骗自己。
UP=$(cut -d. -f1 /proc/uptime)
printf '%s 0 0 - 0 off\n' "$((UP - 400))" >"$SDD/run/sensor"
J=$(SD_DATA=$SDD SD_MODDIR=/opt/qc sh /opt/qc/action.sh json)
printf '%s' "$J" | grep -q '"real_src":"live"' && ok "缓存过期回退现场读" || ng "过期缓存仍被采用"
kill -TERM "$D19" 2>/dev/null; wait_dead "$D19"

# 拉起方式：必须真的脱离会话，否则脚本一退出就被管理器收走
rm -f "$SDD/run/daemon.pid" "$SDD/run/hb"
SD_DATA=$SDD SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_daemon_launch; echo rc=$?' >/tmp/d19b.log 2>&1
grep -q 'rc=0' /tmp/d19b.log && ok "sd_daemon_launch 起得来" || ng "sd_daemon_launch 失败"
J=$(SD_DATA=$SDD SD_MODDIR=/opt/qc sh /opt/qc/action.sh json)
printf '%s' "$J" | grep -q '"daemon":true' && ok "launch 后守护在跑" || ng "launch 后守护不在"
SD_DATA=$SDD SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_daemon_stop'
sleep 1
J=$(SD_DATA=$SDD SD_MODDIR=/opt/qc sh /opt/qc/action.sh json)
printf '%s' "$J" | grep -q '"daemon":false' && ok "停止后状态同步" || ng "停止后仍报在跑"

printf 'temp_mode=static\ncurr_max=0\nwall=off\naggr=10\ndefrev=3\n' >"$SDD/state.conf"

# ============================================================ T22 高温继续伪装
echo
echo "===== T22 电池 49℃：仍继续伪装，不暂停 ====="

# 3.1.0 起熔断整套删除：电池再热也不交还，由用户自己控制散热。
printf 'temp_mode=static\nshell_temp=30\ntick=5\n' >"$SDD/state.conf"
printf 'Charging\n' >/sys/class/power_supply/battery/status
printf '30000\n'  >/sys/class/thermal/thermal_zone1/temp
: >/sys/class/thermal/thermal_zone0/emul_temp
rm -f "$SDD/run/hb" "$SDD/run/sensor"
SD_DATA=$SDD SD_MODDIR=/opt/qc sh /opt/qc/service.sh --daemon >/tmp/d22a.log 2>&1 &
D22A=$!
wait_eq "/sys/class/thermal/thermal_zone0/emul_temp" "30000" 6 "常温下正常伪装"
printf '49000\n' >/sys/class/thermal/thermal_zone1/temp
_i=0
while [ "$_i" -lt 40 ]; do
    case "$(cat "$SDD/run/sensor" 2>/dev/null)" in *"49 "*) break ;; esac
    sleep 0.2; _i=$((_i + 1))
done
eq "$(cat /sys/class/thermal/thermal_zone0/emul_temp)" "30000" "电池 49℃ 仍写 30℃"
grep -q '熔断' "$SDD/log.txt" 2>/dev/null && ng "仍出现熔断日志" || ok "不再有熔断日志"
[ -s "$SDD/run/hb" ] && ok "高温期心跳照常" || ng "高温期心跳停写"
# 守护刚写完 sensor 就被读到，偶尔会撞上写一半的行（截断后还没写完），
# 那种情况下 json 会退回现场读，值仍是 49。这里轮询几轮再断言，避免假失败。
J=""; _i=0
while [ "$_i" -lt 12 ]; do
    J=$(SD_DATA=$SDD SD_MODDIR=/opt/qc sh /opt/qc/action.sh json)
    case "$J" in *'"real":49'*) break ;; esac
    sleep 0.3; _i=$((_i + 1))
done
printf '%s' "$J" | grep -q '"real":49' && ok "面板仍能看到真实 49℃" || ng "面板读不到真实温度: $J"
kill -TERM "$D22A" 2>/dev/null; wait_dead "$D22A"

# ============================================================ T23 卸载还原系统设置
echo
echo "===== T23 卸载：刷新率锁定 / horae 必须还原 ====="

# 高刷锁定写的是持久键（peak/min_refresh_rate、secure 的内容帧率匹配），
# 卸载脚本删掉 state.conf 前必须先还原，否则系统永远锁在最后一档。
# T15 起的桩按命名空间存键（system/xxx），get 缺键返回 null（同真机）。
rm -f /tmp/settings.db
printf 'system/peak_refresh_rate=60\nsystem/min_refresh_rate=60\nsecure/match_content_frame_rate=3\n' >/tmp/settings.db
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh hz 120 >/dev/null 2>&1
SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh hzguard on >/dev/null 2>&1
eq "$(settings get system peak_refresh_rate)" "120" "锁定已写入 120"
eq "$(settings get secure match_content_frame_rate)" "1" "内容帧率匹配已锁 1"
SD_DATA=$SDD sh /opt/qc/uninstall.sh >/dev/null 2>&1
eq "$(settings get system peak_refresh_rate)" "60" "卸载还原 peak_refresh_rate"
eq "$(settings get system min_refresh_rate)" "60" "卸载还原 min_refresh_rate"
eq "$(settings get secure match_content_frame_rate)" "3" "卸载还原内容帧率匹配"
[ -d "$SDD" ] && ng "数据目录残留(T23)" || ok "数据目录已删除(T23)"
# ============================================================ T20 简介同步
echo
echo "===== T20 覆盖安装后简介恢复 ====="

# T23 的 uninstall.sh 已经把数据目录整个删了，先建回来再写配置
mkdir -p "$SDD/run"
printf 'temp_mode=charge\nhz=off\ndefrev=4\n' >"$SDD/state.conf"
rm -f "$SDD/run/desc.last"
fake_daemon_start
# 出厂状态：module.prop 是安装包里的原始文案，从未同步过
cp /mod/module.prop /opt/qc/module.prop
MODDIR=/opt/qc SD_DATA=$SDD sh -c '. /opt/qc/lib/qc.sh; sd_state_load; sd_sync_desc'
grep -q '温度伪装 30℃' /opt/qc/module.prop && ok "首次同步写入实际状态" || ng "首次同步没写"
grep -q '欧加真温控' /opt/qc/module.prop && ng "简介仍是出厂文案" || ok "出厂文案已被替换"

# 覆盖安装：新包的 module.prop 把 description 换回出厂文案，
# 而 desc.last 在 /data 下、升级不清 —— 只比缓存会误判"已同步"。
cp /mod/module.prop /opt/qc/module.prop
[ -s "$SDD/run/desc.last" ] && ok "升级后 desc.last 仍保留" || ng "desc.last 缺失，用例无效"
MODDIR=/opt/qc SD_DATA=$SDD sh -c '. /opt/qc/lib/qc.sh; sd_state_load; sd_sync_desc'
grep -q '温度伪装 30℃' /opt/qc/module.prop && ok "覆盖安装后简介自动改回状态" || ng "升级后简介停在出厂文案"

# 已经一致时不该重写：闪存写入比一次字符串比较贵得多
T1=$(stat -c '%y' /opt/qc/module.prop)
sleep 1
MODDIR=/opt/qc SD_DATA=$SDD sh -c '. /opt/qc/lib/qc.sh; sd_state_load; sd_sync_desc'
T2=$(stat -c '%y' /opt/qc/module.prop)
eq "$T2" "$T1" "内容一致时不重写"
fake_daemon_stop

# ============================================================ T25 温度源兜底
echo
echo "===== T25 温区读不到时：电池节点兜底 / 面板要说原因 ====="

printf 'temp_mode=static\nshell_temp=30\ntick=15\ndefrev=4\n' >"$SDD/state.conf"
rm -f "$SDD/run/sensor"
# 温区全部消失，只留 power_supply —— ColorOS 上 SELinux 挡住温区的典型现场
mount -t tmpfs tmpfs /sys 2>/dev/null
mkdir -p /sys/class/power_supply/battery
printf 'Charging\n' >/sys/class/power_supply/battery/status
printf '380\n' >/sys/class/power_supply/battery/temp
J=$(SD_DATA=$SDD SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh json)
printf '%s' "$J" | grep -q '"real":38' && ok "温区缺失时用电池节点读数" || ng "电池节点兜底失败: $J"
printf '%s' "$J" | grep -q '"target":30' && ok "兜底读数参与改写决策" || ng "兜底后仍不改写: $J"

# 两条路都断：real 为 null，并且必须给出原因，不能只丢一句"未改写"
rm -f /sys/class/power_supply/battery/temp
J=$(SD_DATA=$SDD SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh json)
printf '%s' "$J" | grep -q '"real":null' && ok "全断时 real 为 null" || ng "全断时仍有温度: $J"
printf '%s' "$J" | grep -q '"real_why":"' && ok "给出读取失败原因" || ng "没有失败原因: $J"
# 极速模式：伪装值与真实温度无关，读不到温度也照常写 30℃，只是 real 为 null。
printf '%s' "$J" | grep -q '"target":30' && ok "读不到温度也照常伪装 30℃" || ng "读不到就停写: $J"

P=$(SD_DATA=$SDD SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh probe)
case "$P" in *"== 温区 =="*) ok "probe 输出温区段" ;; *) ng "probe 缺温区段" ;; esac
case "$P" in *"== 决策 =="*) ok "probe 输出决策段" ;; *) ng "probe 缺决策段" ;; esac

# ============================================================ T26 写入回执
echo
echo "===== T26 emul_temp 写不进去时必须报出来 ====="

mkdir -p /sys/class/thermal/thermal_zone0 /sys/class/thermal/thermal_zone1
printf 'shell_back\n' >/sys/class/thermal/thermal_zone0/type
printf '36000\n' >/sys/class/thermal/thermal_zone0/temp
: >/sys/class/thermal/thermal_zone0/emul_temp
printf 'battery\n' >/sys/class/thermal/thermal_zone1/type
printf '38000\n' >/sys/class/thermal/thermal_zone1/temp

OUT=$(SD_DATA=$SDD SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_zone_scan; sd_shell_emul 30; echo ok=$_sd_emul_ok')
case "$OUT" in *ok=1*) ok "写得进去时回执 1" ;; *) ng "写成功却报失败: $OUT" ;; esac

# 把 emul_temp 换成目录：节点还在，但写入必然失败
rm -f /sys/class/thermal/thermal_zone0/emul_temp
mkdir -p /sys/class/thermal/thermal_zone0/emul_temp
OUT=$(SD_DATA=$SDD SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_zone_scan; sd_shell_emul 30; echo ok=$_sd_emul_ok')
case "$OUT" in *ok=0*) ok "写不进去时回执 0" ;; *) ng "写失败仍报成功: $OUT" ;; esac

# 面板从缓存读回执，不能把"算出来的目标"当成"已经生效"。
# UP 必须用模块自己的 sd_now_up 取：部分容器的 /proc/uptime 不支持 read(2)，
# 模块内读到的是 0，手写真实 uptime 反而会让缓存"来自未来"而被丢弃。
UP=$(SD_DATA=$SDD SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_now_up; echo $_sd_rv')
printf '%s 36 48 thermal_zone1 30 static 0\n' "$UP" >"$SDD/run/sensor"
J=$(SD_DATA=$SDD SD_MODDIR=/opt/qc sh /opt/qc/action.sh json)
printf '%s' "$J" | grep -q '"emul_ok":0' && ok "面板显示写入失败" || ng "面板没显示写入失败: $J"

printf '%s 36 48 thermal_zone1 30 static 1\n' "$UP" >"$SDD/run/sensor"
J=$(SD_DATA=$SDD SD_MODDIR=/opt/qc sh /opt/qc/action.sh json)
printf '%s' "$J" | grep -q '"emul_ok":1' && ok "写得进去时面板显示正常" || ng "正常写入被误报: $J"

# ============================================================ T27 电芯数判定
echo
echo "===== T27 单电芯不能被认成双电芯 ====="
# bcc_parms 的第二颗电压槽位在单电芯机型上不是恒为 0：有的驱动留残值，
# 有的把 mAh 之类的量塞进同一字段。旧判据只看 v1>1000mV，会把单芯认成
# 双芯，总压和功率一起翻倍。
mkdir -p /sys/class/oplus_chg/battery "$SDD"
# 本节验证的是"没有直报值时"的电压判据，先把直报节点摘掉
rm -f /sys/class/oplus_chg/battery/aging_ffc_data

printf '0,0,0,0,0,0,4400,0,3000,0,0,1500,0,0,0,0,0,0,0\n' >/sys/class/oplus_chg/battery/bcc_parms
P=$(SD_DATA=$SDD SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh power)
echo "$P" | grep -q '"cells":1' && ok "v1 残值 1500mV 不判双芯" || ng "仍误判双芯: $P"
echo "$P" | grep -q '"mv":4400'  && ok "单芯总压不被相加" || ng "电压错误: $P"

printf '0,0,0,0,0,0,4400,0,3000,0,0,5000,0,0,0,0,0,0,0\n' >/sys/class/oplus_chg/battery/bcc_parms
P=$(SD_DATA=$SDD SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh power)
echo "$P" | grep -q '"cells":1' && ok "v1 非电压量不判双芯" || ng "仍误判: $P"

# 真双芯：两颗接近、总压 8.8V，必须仍然认得出
printf '0,0,0,0,0,0,4400,0,3000,0,0,4420,0,0,0,0,0,0,0\n' >/sys/class/oplus_chg/battery/bcc_parms
P=$(SD_DATA=$SDD SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh power)
echo "$P" | grep -q '"cells":2' && ok "真双芯仍识别" || ng "双芯漏判: $P"
echo "$P" | grep -q '"mv":8820'  && ok "双芯总压相加" || ng "总压错误: $P"

# 自动判断仍不准的机型，用 cells 强制覆盖
SD_DATA=$SDD SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh cells 1 >/dev/null 2>&1
P=$(SD_DATA=$SDD SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh power)
echo "$P" | grep -q '"cells":1' && ok "cells 1 强制单芯" || ng "强制单芯失败: $P"
echo "$P" | grep -q '"mv":4400'  && ok "强制单芯后取单芯电压" || ng "强制后电压错误: $P"

printf '0,0,0,0,0,0,4400,0,3000,0,0,0,0,0,0,0,0,0,0\n' >/sys/class/oplus_chg/battery/bcc_parms
SD_DATA=$SDD SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh cells 2 >/dev/null 2>&1
P=$(SD_DATA=$SDD SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh power)
echo "$P" | grep -q '"cells":2' && ok "cells 2 强制双芯" || ng "强制双芯失败: $P"

SD_DATA=$SDD SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh cells auto >/dev/null 2>&1
SD_DATA=$SDD SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh cells 3 >/dev/null 2>&1 \
    && ng "非法参数未拒绝" || ok "非法参数被拒绝"

# 用户回报时只要能贴这一段，就能判断是驱动槽位问题还是判据问题
P=$(SD_DATA=$SDD SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh probe)
case "$P" in *"== 电芯 =="*) ok "probe 输出电芯段" ;; *) ng "probe 缺电芯段" ;; esac

# ============================================================ T28 直报优先与适配检查
echo
echo "===== T28 aging_ffc_data 直报优先 / check 一次采样 ====="

B=/sys/class/oplus_chg/battery
mkdir -p "$B"

# 驱动自己数出来的电芯数最可靠，哪怕 bcc 两路电压看起来像双芯也要听它的。
# 单电芯骁龙机型上 bcc 第二槽位常留残值，只靠电压推会误判。
printf '0,1,0,0,186,4550,4490,4520,4475\n' >"$B/aging_ffc_data"
printf '0,0,0,0,0,0,4420,0,2950,0,0,4420,0,0,0,0,0,0,0\n' >"$B/bcc_parms"
P=$(SD_DATA=$SDD SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh power)
echo "$P" | grep -q '"cells":1' && ok "直报单芯压过电压判据" || ng "未听直报: $P"
echo "$P" | grep -q '"cells_src":"aging"' && ok "标注依据 aging" || ng "依据错误: $P"
echo "$P" | grep -q '"mv":4420' && ok "单芯电压不相加" || ng "电压错误: $P"

# 直报双芯但第二槽位没填：按单芯电压翻倍，不能只报一半
printf '0,2,0,0,186,4550,4490,4520,4475\n' >"$B/aging_ffc_data"
printf '0,0,0,0,0,0,4420,0,2950,0,0,0,0,0,0,0,0,0,0\n' >"$B/bcc_parms"
P=$(SD_DATA=$SDD SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh power)
echo "$P" | grep -q '"cells":2' && ok "直报双芯被采用" || ng "双芯漏判: $P"
echo "$P" | grep -q '"mv":8840' && ok "第二路空时按单芯翻倍" || ng "总压错误: $P"

# 手动指定优先级最高：现场觉得直报也不对时能立刻纠正
SD_DATA=$SDD SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh cells 1 >/dev/null 2>&1
P=$(SD_DATA=$SDD SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh power)
echo "$P" | grep -q '"cells":1' && ok "手动压过直报" || ng "手动未生效: $P"
echo "$P" | grep -q '"cells_src":"manual"' && ok "标注依据 manual" || ng "依据错误: $P"
SD_DATA=$SDD SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh cells auto >/dev/null 2>&1

# check：一次采样给结论，不需要守护、不需要等 tick
C=$(SD_DATA=$SDD SD_MODDIR=/opt/qc SD_NO_DAEMON=1 sh /opt/qc/action.sh check)
case "$C" in *"[ok] 温区"*) ok "check 报告温区" ;; *) ng "check 缺温区: $C" ;; esac
case "$C" in *"电芯"*) ok "check 报告电芯" ;; *) ng "check 缺电芯: $C" ;; esac
case "$C" in *"结论:"*) ok "check 给出结论" ;; *) ng "check 缺结论: $C" ;; esac
# 版本号从 module.prop 读，避免每次发版都要回来改断言
_V=$(sed -n 's/^version=//p' /opt/qc/module.prop)
case "$C" in *"v$_V"*) ok "check 打印版本 v$_V" ;; *) ng "check 缺版本: $C" ;; esac


# ---------------------------------------------------------------- T29 MTK
# 天玑机的四件事：温区叫 mtkts*、电池 mC 编码、限流节点在 power_supply、
# 内核另有一套 charger-manager 温控。逐条验证，不能只看"能跑起来"。
echo
echo "===== T29 MTK 适配 ====="
rm -rf /sys/class/thermal/thermal_zone*
mkzone thermal_zone0 shell-back   30000
mkzone thermal_zone1 mtktsbattery 26000
mkzone thermal_zone2 mtktscpu     40000
mkzone thermal_zone3 mtktspmic    38000
mkzone thermal_zone4 tzts1        39000
printf '3000000\n' >/sys/class/power_supply/battery/input_current_limit
mkdir -p /tmp/mtk_battery_cmd /tmp/oplus-votable/UFCS_CURR
printf '0 0\n' >/tmp/mtk_battery_cmd/current_cmd
MTKD=/data/adb/qc-mtk
rm -rf "$MTKD"; mkdir -p "$MTKD"
mtk() {
    env SD_DATA=$MTKD SD_MODDIR=/opt/qc SD_NO_DAEMON=1 \
        SD_MTK_CMD=/tmp/mtk_battery_cmd SD_VOTABLE=/tmp/oplus-votable \
        FAKE_PLAT=mt6895 FAKE_SOCMFR=MediaTek "$@"
}

C=$(mtk sh /opt/qc/action.sh check)
case "$C" in *"哨兵 thermal_zone1"*) ok "MTK 电池温区被选为哨兵" ;; *) ng "哨兵选错: $C" ;; esac
case "$C" in *"MediaTek（MTK）"*) ok "check 识别 MTK 平台" ;; *) ng "平台未识别: $C" ;; esac
case "$C" in *"降档提前"*) ng "check 不该再报 MTK 提前降档: $C" ;; *) ok "check 不再报 MTK 提前降档（四档与高通一致）" ;; esac
case "$C" in *"[ok] 投票"*) ok "check 报告投票接口存在" ;; *) ng "投票未报告: $C" ;; esac

P=$(mtk sh /opt/qc/action.sh probe)
case "$P" in *"== 平台 / 协议 =="*) ok "probe 输出平台段" ;; *) ng "probe 缺平台段" ;; esac
case "$P" in *"mtk_battery_cmd: 存在"*) ok "probe 标注 MTK 开关接口" ;; *) ng "probe 缺 mtk 提示" ;; esac
case "$P" in *"mtktsbattery"*"battery"*) ok "probe 标注温区语义类" ;; *) ng "probe 缺语义列: $P" ;; esac

# 三种温度编码并存
R=$(mtk sh -c '. /opt/qc/lib/qc.sh; sd_sentinel_temp_v /sys/class/thermal/thermal_zone1; echo $_sd_rv')
eq "$R" "26" "mC 编码 26000 → 26℃"
printf '450\n' >/sys/class/thermal/thermal_zone1/temp
R=$(mtk sh -c '. /opt/qc/lib/qc.sh; sd_sentinel_temp_v /sys/class/thermal/thermal_zone1; echo $_sd_rv')
eq "$R" "45" "0.1℃ 编码 450 → 45℃"
printf '45\n' >/sys/class/thermal/thermal_zone1/temp
R=$(mtk sh -c '. /opt/qc/lib/qc.sh; sd_sentinel_temp_v /sys/class/thermal/thermal_zone1; echo $_sd_rv')
eq "$R" "45" "整数摄氏度 45 → 45℃"
printf '999999\n' >/sys/class/thermal/thermal_zone1/temp
R=$(mtk sh -c '. /opt/qc/lib/qc.sh; sd_sentinel_temp_v /sys/class/thermal/thermal_zone1; echo rc=$?')
case "$R" in *"rc=1"*) ok "无法识别的编码判为读不到" ;; *) ng "异常编码被接受: $R" ;; esac
printf '26000\n' >/sys/class/thermal/thermal_zone1/temp

# 伪装范围：core 能写 mtktscpu，但电池 NTC 必须原样不动
mtk sh -c '. /opt/qc/lib/qc.sh; sd_zone_scan; sd_spoof_apply core 50' >/dev/null 2>&1
eq "$(cat /sys/class/thermal/thermal_zone2/temp)" "50000" "core 伪装写入 mtktscpu"
eq "$(cat /sys/class/thermal/thermal_zone1/temp)" "26000" "电池温区不被 core 伪装覆盖"
mtk sh -c '. /opt/qc/lib/qc.sh; sd_zone_scan; sd_spoof_apply noncore 55' >/dev/null 2>&1
eq "$(cat /sys/class/thermal/thermal_zone1/temp)" "26000" "noncore 伪装不碰电池"
eq "$(cat /sys/class/thermal/thermal_zone3/temp)" "38000" "PMIC 温区不被 noncore 覆盖"

# 限流节点：MTK 的 power_supply 节点进表，开关接口绝不进表
N=$(mtk sh -c '. /opt/qc/lib/qc.sh; sd_curr_nodes' | grep -c 'input_current_limit')
eq "$N" "1" "MTK input_current_limit 进入限流节点表"
N=$(mtk sh -c '. /opt/qc/lib/qc.sh; sd_curr_nodes' | grep -c 'mtk_battery_cmd')
eq "$N" "0" "充电开关接口不进入限流节点表"

# 协议：10V/7.3A 只能是私有快充
mkdir -p /sys/class/power_supply/usb
printf '10000000\n' >/sys/class/power_supply/usb/voltage_max
printf '7300000\n' >/sys/class/power_supply/usb/current_max
C=$(mtk sh /opt/qc/action.sh check)
case "$C" in *"私有快充"*) ok "协商 10V/7.3A 判为私有快充" ;; *) ng "协议误判: $C" ;; esac



# ---------------------------------------------------------------- T30 天玑 8100
# 真我 GT Neo3（RMX3562 / mt6895 / 天玑 8100）的节点布局，顺序故意做成
# "电池温区排在最后"：按名字列表匹配的实现会先撞上 PMIC，然后拿 PMIC 当哨兵，
# 电池 50℃ 也不熔断。这里跑真守护，不调单函数。
echo
echo "===== T30 天玑 8100 / GT Neo3 全链路 ====="
# 上一组用例可能还挂着 bind mount，直接 rm 会 "Device or resource busy"，
# 残留的温区会带进这一组，先卸再删。
for _m in /sys/class/thermal/*/temp; do umount -l "$_m" 2>/dev/null; done
rm -rf /sys/class/thermal/thermal_zone*
mkzone thermal_zone0 mtktscpu      42000
mkzone thermal_zone1 mtktspmic     40000
mkzone thermal_zone2 mtktswmt      45000
mkzone thermal_zone3 shell-back    31000
mkzone thermal_zone4 tzts1         41000
mkzone thermal_zone5 mtktsbattery  40000
mkzone thermal_zone6 mtktsbtsmdpa  43000

rm -rf /sys/class/power_supply/battery /sys/class/power_supply/usb
mkdir -p /sys/class/power_supply/battery /sys/class/power_supply/usb
printf 'Charging\n'   >/sys/class/power_supply/battery/status
printf '62\n'         >/sys/class/power_supply/battery/capacity
printf '400\n'        >/sys/class/power_supply/battery/temp          # 0.1℃
printf '4400000\n'    >/sys/class/power_supply/battery/voltage_now
printf '7300000\n'    >/sys/class/power_supply/battery/input_current_limit
printf '7300000\n'    >/sys/class/power_supply/battery/current_now
printf 'USB_DCP\n'    >/sys/class/power_supply/usb/real_type
printf '10000000\n'   >/sys/class/power_supply/usb/voltage_max
printf '7300000\n'    >/sys/class/power_supply/usb/current_max

rm -rf /sys/class/oplus_chg
mkdir -p /sys/class/oplus_chg/battery /sys/class/oplus_chg/charger
for f in chg_enable chg_current_max current_max batt_temp fastcharge_mode; do
    printf '0\n' >"/sys/class/oplus_chg/battery/$f"
done
printf '1\n'    >/sys/class/oplus_chg/battery/chg_enable
printf '400\n'  >/sys/class/oplus_chg/battery/batt_temp
printf '7300000\n' >/sys/class/oplus_chg/battery/chg_current_max

GT=/data/adb/qc-gt
rm -rf "$GT"; mkdir -p "$GT"
gt() {
    env SD_DATA=$GT SD_MODDIR=/opt/qc SD_NO_DAEMON=1 \
        FAKE_MFR=realme FAKE_PLAT=mt6895 FAKE_SOCMFR=MediaTek FAKE_HW=mt6895 "$@"
}

C=$(gt sh /opt/qc/action.sh check)
case "$C" in *"MediaTek（MTK） · mt6895"*) ok "GT Neo3 识别为 MTK" ;; *) ng "平台行不符: $C" ;; esac
case "$C" in *"哨兵 thermal_zone5"*) ok "哨兵选中 mtktsbattery（不是 PMIC/CPU）" ;; *) ng "哨兵选错: $(printf '%s' "$C" | grep 哨兵)" ;; esac
case "$C" in *"私有快充"*) ok "10V/7.3A 判为私有快充" ;; *) ng "协议误判" ;; esac
case "$C" in *"10V/7300mA"*) ok "协议电压按 V 显示（不是 10000V）" ;; *) ng "电压单位错: $(printf '%s' "$C" | grep 协议)" ;; esac

P=$(gt sh /opt/qc/action.sh probe)
case "$P" in *"mtktsbattery"*"battery"*) ok "probe 把 mtktsbattery 归到 battery 类" ;; *) ng "probe 语义列缺失" ;; esac
case "$P" in *"== oplus_chg =="*) ok "probe 输出 oplus_chg 现场" ;; *) ng "probe 缺 oplus_chg" ;; esac
case "$P" in *"batt_temp"*"400"*) ok "probe 读到 oplus_chg 的 batt_temp" ;; *) ng "oplus_chg 读数缺失" ;; esac

# 守护：真实 40℃、基准 30℃、不设墙（屏障 = 熔断值 - 2 = 46）
printf 'temp_mode=static\nshell_temp=30\ntick=5\ndefrev=4\n' >"$GT/state.conf"
gt sh /opt/qc/service.sh --daemon >/tmp/gt.log 2>&1 &
GTP=$!
wait_eq "/sys/class/thermal/thermal_zone3/emul_temp" "30000" 7 "MTK 壳温伪装落到 shell-back"
eq "$(cat /sys/class/thermal/thermal_zone5/temp)" "40000" "电池 NTC 未被伪装改写"
eq "$(cat /sys/class/thermal/thermal_zone1/temp)" "40000" "PMIC 未被伪装改写"
eq "$(cat /sys/class/power_supply/battery/temp)" "400" "battery/temp 原样保留"
eq "$(cat /sys/class/power_supply/battery/input_current_limit)" "7300000" "未设 curr_max 时不动 MTK 限流节点"

# 电池 50℃：3.1.0 起不再熔断，伪装必须继续
printf '50000\n' >/sys/class/thermal/thermal_zone5/temp
sleep 7
eq "$(cat /sys/class/thermal/thermal_zone3/emul_temp)" "30000" "电池 50℃ 仍继续伪装"
grep -q '熔断' "$GT/log.txt" 2>/dev/null && ng "仍出现熔断日志" || ok "无熔断日志"
eq "$(grep '^temp_mode=' "$GT/state.conf")" "temp_mode=static" "温度不影响用户配置"
kill -TERM "$GTP" 2>/dev/null; wait_dead "$GTP"
# 上一段把电池温区手动改成 50℃ 验证「不熔断」，这里先还原，否则下面
# "core 伪装跳过电池" 断言会拿到 50000 而误报。
printf '40000\n' >/sys/class/thermal/thermal_zone5/temp

# core / noncore 伪装都不能碰电池与 PMIC
gt sh -c '. /opt/qc/lib/qc.sh; sd_zone_scan; sd_spoof_apply core 50' >/dev/null 2>&1
eq "$(cat /sys/class/thermal/thermal_zone0/temp)" "50000" "core 伪装命中 mtktscpu"
eq "$(cat /sys/class/thermal/thermal_zone5/temp)" "40000" "core 伪装跳过电池"
eq "$(cat /sys/class/thermal/thermal_zone1/temp)" "40000" "core 伪装跳过 PMIC"
gt sh -c '. /opt/qc/lib/qc.sh; sd_zone_scan; sd_spoof_clear' >/dev/null 2>&1

# ---------------------------------------------------------------- T31 平台判定
# 判定顺序：厂商字段 > 板级/硬件型号 > cpuinfo 兜底。逐条过一遍，
# 并锁死"高通拿到的限流节点表与 2.7.x 完全一致"。
echo
echo "===== T31 平台判定矩阵 / 骁龙无回归 ====="
plat() {
    env SD_DATA=$GT SD_MODDIR=/opt/qc SD_NO_DAEMON=1 \
        FAKE_PLAT="$1" FAKE_SOCMFR="$2" FAKE_HW="$3" \
        sh -c '. /opt/qc/lib/qc.sh; sd_plat_resolve; printf "%s" "$_sd_plat"'
}
eq "$(plat mt6895 MediaTek mt6895)"  "mtk"  "天玑 8100（mt6895）判 MTK"
eq "$(plat mt6983 MediaTek mt6983)"  "mtk"  "天玑 9000（mt6983）判 MTK"
eq "$(plat mt6989 MediaTek mt6989)"  "mtk"  "天玑 9300（mt6989）判 MTK"
eq "$(plat mt6991 "" mt6991)"        "mtk"  "天玑 9400（mt6991）只有硬件字段也判 MTK"
eq "$(plat '' MediaTek '')"          "mtk"  "只有厂商字段也判 MTK"
eq "$(plat '' '' mt6833)"            "mtk"  "只有 ro.hardware 型号也判 MTK"
eq "$(plat MT6895 '' '')"            "mtk"  "大写 MT6895 判 MTK"
eq "$(plat sm8750 Qualcomm qcom)"    "qcom" "骁龙 8 Elite（sm8750）判高通"
eq "$(plat sun '' hw-unknown)"       "qcom" "板级代号 sun（8 Elite）判高通"
eq "$(plat canoe '' hw-unknown)"     "qcom" "板级代号 canoe（SM8850）判高通"
eq "$(plat taro Qualcomm qcom)"      "qcom" "骁龙 8 Gen1（taro）判高通"
eq "$(plat msm8998 '' qcom)"         "qcom" "msm8998 判高通"
eq "$(plat '' '' qcom)"              "qcom" "只有 ro.hardware=qcom 也判高通"
eq "$(plat '' Xiaomi hw-unknown)"    "other" "识别不了不硬猜，落 other"

# 限流节点表：高通名单必须与 2.7.x 逐项一致，不能多出 MTK 专属项。
# 造一套两个平台都有的节点，只让平台字段不同，才能证明差异只来自判定。
rm -rf /sys/class/power_supply/*
for d in battery main bms usb charger; do mkdir -p "/sys/class/power_supply/$d"; done
printf '7300000\n' >/sys/class/power_supply/battery/constant_charge_current_max
printf '7300000\n' >/sys/class/power_supply/battery/constant_charge_current
printf '7300000\n' >/sys/class/power_supply/battery/current_max
printf '7300000\n' >/sys/class/power_supply/battery/input_current_limit
printf '3000000\n' >/sys/class/power_supply/main/constant_charge_current_max
printf '3000000\n' >/sys/class/power_supply/bms/current_max
printf '3000000\n' >/sys/class/power_supply/usb/current_max
printf '3000000\n' >/sys/class/power_supply/charger/current_max
nl() {
    env SD_DATA=$GT SD_MODDIR=/opt/qc SD_NO_DAEMON=1 SD_OPLUS_CHG=/nonexistent/oplus \
        FAKE_PLAT="$1" FAKE_SOCMFR="$2" FAKE_HW="$3" \
        sh -c '. /opt/qc/lib/qc.sh; sd_curr_nodes' | sed 's#^/sys/class/power_supply/##' | tr '\n' '|'
}
QN=$(nl sm8750 Qualcomm qcom)
EQ_Q="battery/constant_charge_current_max|battery/constant_charge_current|battery/current_max|main/constant_charge_current_max|bms/current_max|usb/current_max|"
eq "$QN" "$EQ_Q" "高通限流名单与旧版逐项一致"
MN=$(nl mt6895 MediaTek mt6895)
eq "$MN" "battery/input_current_limit|charger/current_max|${EQ_Q}" "MTK 名单只多两项专属节点且排在最前"
# 平台判不出来时按通用名单走：高通的 input_current_limit 是输入电流，
# 多写一个就等于额外砍功率，宁可少写。
ON=$(nl "" Xiaomi hw-unknown)
eq "$ON" "$EQ_Q" "other 平台不追加 MTK 节点"

# 骁龙侧：电池 50℃ 也继续伪装
rm -rf /sys/class/thermal/thermal_zone*
mkzone thermal_zone0 shell-back 30000
mkzone thermal_zone1 battery    50000
mkzone thermal_zone2 xo-therm   45000
mkzone thermal_zone3 cpu-0-0    50000
printf '500\n' >/sys/class/power_supply/battery/temp
Q=/data/adb/qc-q
rm -rf "$Q"; mkdir -p "$Q"
printf 'temp_mode=static\nshell_temp=30\ntick=5\ndefrev=4\n' >"$Q/state.conf"
env SD_DATA=$Q SD_MODDIR=/opt/qc FAKE_PLAT=sm8750 FAKE_SOCMFR=Qualcomm FAKE_HW=qcom \
    sh /opt/qc/service.sh --daemon >/tmp/q.log 2>&1 &
QP=$!
wait_eq "/sys/class/thermal/thermal_zone0/emul_temp" "30000" 7 "骁龙：电池 50℃ 仍写 30℃"
kill -TERM "$QP" 2>/dev/null; wait_dead "$QP"
rm -f /sys/class/power_supply/battery/input_current_limit


# ---------------------------------------------------------------- T32 真机布局
# 用户实测输出的 GT Neo3 节点表：电池温区叫 mtk-battery（不是 mtktsbattery），
# 读数是 2000；shell_* 全是 0；两个 div-charger 是 -40000；电源节点是
# mtk-battery / mtk-gauge。这套名字和数值跟仿真假设都不一致，按真机复刻。
echo
echo "===== T32 GT Neo3 实测节点布局 ====="
for _m in /sys/class/thermal/*/temp; do umount -l "$_m" 2>/dev/null; done
rm -rf /sys/class/thermal/thermal_zone*
mkzone thermal_zone0 cpu_big1           43786
mkzone thermal_zone1 cpu_big2           46842
mkzone thermal_zone2 mtk-mst-div-charger -40000
mkzone thermal_zone3 mtk-slv-div-charger -40000
mkzone thermal_zone4 mtk-battery          2000
mkzone thermal_zone5 shell_front             0
mkzone thermal_zone6 shell_frame             0
mkzone thermal_zone7 shell_back              0

rm -rf /sys/class/power_supply/*
for d in battery mtk-battery mtk-gauge usb; do mkdir -p "/sys/class/power_supply/$d"; done
printf 'Charging\n' >/sys/class/power_supply/battery/status
printf '69\n'       >/sys/class/power_supply/battery/capacity
printf '350\n'      >/sys/class/power_supply/battery/temp
printf '350\n'      >/sys/class/power_supply/mtk-battery/temp
printf '350\n'      >/sys/class/power_supply/mtk-gauge/temp
printf 'USB_DCP\n'  >/sys/class/power_supply/usb/real_type
printf '10000000\n' >/sys/class/power_supply/usb/voltage_max
printf '7300000\n'  >/sys/class/power_supply/usb/current_max

G2=/data/adb/qc-gt2
rm -rf "$G2"; mkdir -p "$G2"
# 真机跑一遍 check/probe 需要的数据目录
printf 'temp_mode=static\nshell_temp=30\ntick=5\ndefrev=4\n' >"$G2/state.conf"
g2() {
    env SD_DATA=$G2 SD_MODDIR=/opt/qc SD_NO_DAEMON=1 \
        FAKE_MFR=realme FAKE_PLAT=mt6895 FAKE_SOCMFR=MediaTek FAKE_HW=mt6895 "$@"
}

C=$(g2 sh /opt/qc/action.sh check)
case "$C" in *"哨兵 thermal_zone4"*) ok "mtk-battery 被选为哨兵" ;; *) ng "哨兵没选中 mtk-battery: $(printf '%s' "$C" | grep 哨兵)" ;; esac
case "$C" in *"可读 6 个"*) ok "-40000 的 div-charger 不计入可读" ;; *) ng "无效温度被当成可读: $(printf '%s' "$C" | grep 温区)" ;; esac

P=$(g2 sh /opt/qc/action.sh probe)
case "$P" in *"mtk-battery/temp"*"350"*) ok "probe 列出 mtk-battery 电量计" ;; *) ng "probe 没列 mtk-battery" ;; esac
case "$P" in *"mtk-gauge/temp"*"350"*) ok "probe 列出 mtk-gauge 电量计" ;; *) ng "probe 没列 mtk-gauge" ;; esac
case "$P" in *"不在 8-90℃"*) ok "probe 标出温区读数未初始化" ;; *) ng "probe 未提示未初始化读数" ;; esac

# MTK 分体充电 IC 的 current_max 也要进表（GT Neo3 是主从两路）
mkdir -p /sys/class/power_supply/mtk-master-charger /sys/class/power_supply/mtk-slave-charger
printf '7300000\n' >/sys/class/power_supply/mtk-master-charger/current_max
printf '7300000\n' >/sys/class/power_supply/mtk-slave-charger/current_max
printf '7300000\n' >/sys/class/power_supply/mtk-battery/current_max
N=$(g2 sh -c '. /opt/qc/lib/qc.sh; sd_curr_nodes' | grep -c 'mtk-master-charger/current_max')
eq "$N" "1" "主充电 IC 的 current_max 进入限流表"
# 30℃ 时是满功率档，直接验证节点值，不掺降档比例
printf '300\n' >/sys/class/power_supply/battery/temp
printf '300\n' >/sys/class/power_supply/mtk-battery/temp
printf '300\n' >/sys/class/power_supply/mtk-gauge/temp
printf '350\n' >/sys/class/power_supply/battery/temp
printf '350\n' >/sys/class/power_supply/mtk-battery/temp
printf '350\n' >/sys/class/power_supply/mtk-gauge/temp

# 温区 2℃、电量计 35℃ → 目标必须按 35℃ 算，得到 30
T=$(g2 sh -c '. /opt/qc/lib/qc.sh; sd_shell_target')
eq "$T" "30" "决策采信电量计（35℃），不是温区的 2℃"

g2 sh /opt/qc/service.sh --daemon >/tmp/gt2.log 2>&1 &
G2P=$!
wait_eq "/sys/class/thermal/thermal_zone7/emul_temp" "30000" 7 "shell_back 写入伪装"
eq "$(cat /sys/class/thermal/thermal_zone4/temp)" "2000" "mtk-battery 温区不被改写"
eq "$(cat /sys/class/thermal/thermal_zone2/temp)" "-40000" "div-charger 不被改写"
eq "$(cat /sys/class/thermal/thermal_zone0/temp)" "43786" "cpu_big1 不被壳温伪装碰到"

# 电量计 50℃：3.1.0 起不再熔断，伪装必须保持
printf '500\n' >/sys/class/power_supply/battery/temp
printf '500\n' >/sys/class/power_supply/mtk-battery/temp
printf '500\n' >/sys/class/power_supply/mtk-gauge/temp
sleep 7
eq "$(cat /sys/class/thermal/thermal_zone7/emul_temp)" "30000" "电量计 50℃ 仍继续伪装"
grep -q '熔断' "$G2/log.txt" 2>/dev/null && ng "仍出现熔断日志" || ok "无熔断日志"
kill -TERM "$G2P" 2>/dev/null; wait_dead "$G2P"

# 真实 18℃：伪装照样写 30℃，不因为"本来就很凉"就放手
printf '2000\n' >/sys/class/thermal/thermal_zone4/temp
printf '180\n'  >/sys/class/power_supply/battery/temp
printf '180\n'  >/sys/class/power_supply/mtk-battery/temp
printf '180\n'  >/sys/class/power_supply/mtk-gauge/temp
: >"$G2/log.txt"
g2 sh /opt/qc/service.sh --daemon >/tmp/gt2b.log 2>&1 &
G2B=$!
wait_eq "/sys/class/thermal/thermal_zone7/emul_temp" "30000" 7 "真实 18℃ 也照常写 30℃"
kill -TERM "$G2B" 2>/dev/null; wait_dead "$G2B"

echo

# ---------------------------------------------------------------- T33 电芯判定
# 判据顺序与加加电池一致：驱动直报 > bcc 电压 > 整包电压 > 单芯。
# 同时锁死"单芯机型读数一个字节都不变"——这是高通侧的回归底线。
echo
echo "===== T33 单双电芯：加加电池判据 ====="
rm -rf /sys/class/power_supply/*
mkdir -p /sys/class/power_supply/battery /sys/class/power_supply/bms
printf 'Charging\n'  >/sys/class/power_supply/battery/status
printf '50\n'        >/sys/class/power_supply/battery/capacity
printf '4400000\n'   >/sys/class/power_supply/battery/voltage_now
printf '2000000\n'   >/sys/class/power_supply/battery/current_now
G3=/data/adb/qc-g3
rm -rf "$G3"; mkdir -p "$G3"
printf 'cells_mode=auto\npower_scale=100\n' >"$G3/state.conf"
p3() {
    env SD_DATA=$G3 SD_MODDIR=/opt/qc SD_NO_DAEMON=1 \
        FAKE_PLAT=sm8750 FAKE_SOCMFR=Qualcomm FAKE_HW=qcom "$@"
}
pj()     { p3 sh -c '. /opt/qc/lib/qc.sh; sd_power_json'; }
cellof() { pj | sed 's/.*"cells":\([0-9]*\).*/\1/'; }
mvof()   { pj | sed 's/.*"mv":\([0-9]*\).*/\1/'; }

# 1 单芯：只有 power_supply，4.4V × 2000mA = 8.80W
eq "$(cellof)" "1" "单芯：判 1 芯"
eq "$(mvof)"   "4400" "单芯：电压原样 4400mV"
case "$(pj)" in *'"w":8.80'*) ok "单芯 2000mA×4.4V = 8.80W" ;; *) ng "单芯功率错: $(pj)" ;; esac

# 2 单芯 + 电量计报 8.8V（异常）：不能因此翻倍
printf '8800000\n' >/sys/class/power_supply/bms/voltage_now
eq "$(mvof)"   "4400" "单芯：电量计异常 8.8V 也不翻倍"
eq "$(cellof)" "1"    "单芯：电量计异常不改判定"

# 3 双芯（aging 直报）+ 单节电压 + 电量计整包 8600
rm -rf /sys/class/oplus_chg; mkdir -p /sys/class/oplus_chg/battery
printf '0,2,0,0,186,4550,4400,4400,2000,0,0,4400,0,0,0,0,0,0,0\n' >/sys/class/oplus_chg/battery/aging_ffc_data
printf '8600000\n' >/sys/class/power_supply/bms/voltage_now
eq "$(cellof)" "2" "aging 第二位=2 → 双芯"
eq "$(mvof)"   "8600" "双芯：优先用电量计整包读数（不是 ×2 的 8800）"
case "$(pj)" in *'"cells_src":"aging"'*) ok "来源标 aging" ;; *) ng "来源不是 aging" ;; esac

# 4 双芯但电量计读不到：按串联数折算
rm -f /sys/class/power_supply/bms/voltage_now
eq "$(mvof)" "8800" "双芯：无整包读数时单节 ×2"

# 5 双芯且 voltage_now 已是整包：不能再乘一次
printf '8800000\n' >/sys/class/power_supply/battery/voltage_now
eq "$(mvof)" "8800" "双芯：已是整包电压不重复翻倍"
printf '4400000\n' >/sys/class/power_supply/battery/voltage_now

# 6 aging 不可用：整包电压 >6V 反推双芯
rm -f /sys/class/oplus_chg/battery/aging_ffc_data
printf '8800000\n' >/sys/class/power_supply/battery/voltage_now
eq "$(cellof)" "2" "无 aging：整包电压反推 2 芯"
case "$(pj)" in *'"cells_src":"volt"'*) ok "来源标 volt" ;; *) ng "来源不是 volt" ;; esac
printf '4400000\n' >/sys/class/power_supply/battery/voltage_now

# 7 手动指定压过一切
p3 sh -c '. /opt/qc/lib/qc.sh; sd_state_set cells_mode 1' >/dev/null 2>&1
eq "$(cellof)" "1" "手动 cells 1 压过驱动推断"
p3 sh -c '. /opt/qc/lib/qc.sh; sd_state_set cells_mode 2' >/dev/null 2>&1
eq "$(cellof)" "2" "手动 cells 2 压过驱动推断"
p3 sh -c '. /opt/qc/lib/qc.sh; sd_state_set cells_mode auto' >/dev/null 2>&1

echo "===== T35 每次开机清理上一轮日志 ====="
D5=/data/adb/qc-g5
rm -rf "$D5"; mkdir -p "$D5/run"
printf 'OLD-ROUND-MARK\n' >"$D5/log.txt"
printf 'OLD-ROUND-MARK\n' >"$D5/log.old.txt"
# 时间要拉到"上一轮开机"之外，不能只往前推 2 小时：sd_boot_ts 是
# now - uptime，仿真宿主的 uptime 超过 2 小时后，2 小时前会被判成本轮，
# 用例就会假失败。3 天前对任何真实开机间隔都成立。
touch -d '3 days ago' "$D5/log.txt" 2>/dev/null || touch -t 202001010000 "$D5/log.txt"

# service.sh 兜底路径：post-fs-data 没跑时，日志的 mtime 早于本次开机
SD_DATA=$D5 SD_MODDIR=/opt/qc sh /opt/qc/service.sh >/tmp/d35.log 2>&1
grep -q 'OLD-ROUND-MARK' "$D5/log.txt" 2>/dev/null && ng "上一轮日志未被清理" || ok "上一轮日志已清理"
grep -q 'service 阶段启动' "$D5/log.txt" 2>/dev/null && ok "本轮记录从 boot 段落开始" || ng "本轮日志缺失: $(head -3 "$D5/log.txt" 2>/dev/null)"
[ -f "$D5/log.old.txt" ] && ng "轮转旧档未清理" || ok "轮转旧档一并删除"

# 本轮日志（刚写的）不能被二次清理误删
_b=$(SD_DATA=$D5 SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_boot_ts; printf " "; sd_file_mtime "$SD_LOG"')
case "$_b" in
    *" "*) _bt=${_b% *}; _mt=${_b#* }; \
           [ "$_mt" -ge "$_bt" ] && ok "本轮日志晚于开机时刻（不会被误清）" \
                                 || ng "时间判据异常: $_b" ;;
    *) ng "sd_boot_ts / sd_file_mtime 无输出" ;;
esac

# 直接调用也要真的删掉
SD_DATA=$D5 SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_log_reset'
[ -f "$D5/log.txt" ] && ng "sd_log_reset 未删除日志" || ok "sd_log_reset 删除日志文件"
pkill -f 'service[.]sh --daemon' 2>/dev/null
sleep 1

echo "===== T37 限流恢复 / 状态同步 / 熔断复查 ====="
D7=/data/adb/qc-g7
rm -rf "$D7"; mkdir -p "$D7"
printf 'temp_mode=static\nshell_temp=30\n' >"$D7/state.conf"
g7() {
    SD_DATA=$D7 SD_MODDIR=/opt/qc SD_NO_DAEMON=1 \
        FAKE_PLAT=sm8750 FAKE_SOCMFR=Qualcomm FAKE_HW=qcom "$@"
}

eq "$(g7 sh -c '. /opt/qc/lib/qc.sh; sd_state_set cells_mode 2; sd_state_get cells_mode auto')" "2" \
   "cells_mode 写入后内存同步"

rm -rf /sys/class/thermal/thermal_zone*
mkzone thermal_zone0 shell-back 30000
mkzone thermal_zone1 battery     40000
rm -rf /sys/class/power_supply
mkdir -p /sys/class/power_supply/battery
printf '8000000\n' >/sys/class/power_supply/battery/constant_charge_current_max
printf '8000000\n' >/sys/class/power_supply/battery/current_max
printf '4200000\n' >/sys/class/power_supply/battery/voltage_now
printf 'Charging\n' >/sys/class/power_supply/battery/status
printf '50\n'      >/sys/class/power_supply/battery/capacity
printf '400\n'     >/sys/class/power_supply/battery/temp
CCM=/sys/class/power_supply/battery/constant_charge_current_max

# 单芯时电芯数不能被 sd_ps_attr_v 留在 _sd_rv 里的微伏值污染
# 前面把 cells_mode 设成 2 了，这里先恢复 auto
g7 sh -c '. /opt/qc/lib/qc.sh; sd_state_load; sd_state_set cells_mode auto' >/dev/null 2>&1
rm -rf /sys/class/power_supply
mkdir -p /sys/class/power_supply/battery
printf '4400000\n' >/sys/class/power_supply/battery/voltage_now
eq "$(g7 sh -c '. /opt/qc/lib/qc.sh; sd_cells_resolve; echo $_sd_rv')" "1" \
   "单芯：电芯数不被电压值污染"

# 天玑机型：status / capacity / temp / 电流 / 电压 都在 mtk-* 节点下
rm -rf /sys/class/power_supply
mkdir -p /sys/class/power_supply/mtk-battery /sys/class/power_supply/mtk-gauge
printf 'Charging\n' >/sys/class/power_supply/mtk-battery/status
printf '62\n'       >/sys/class/power_supply/mtk-battery/capacity
printf '350\n'      >/sys/class/power_supply/mtk-gauge/temp
printf '8800000\n'  >/sys/class/power_supply/mtk-gauge/voltage_now
printf '2000000\n'  >/sys/class/power_supply/mtk-gauge/current_now
PJ=$(g7 sh -c '. /opt/qc/lib/qc.sh; sd_power_json')
case "$PJ" in *'"mv":8800'*) ok "天玑节点：电压读到 8800mV" ;;
              *) ng "天玑节点：电压 ($(_short "$PJ"))" ;; esac
case "$PJ" in *'"ma":2000'*) ok "天玑节点：电流读到 2000mA" ;;
              *) ng "天玑节点：电流 ($(_short "$PJ"))" ;; esac
case "$PJ" in *'"w":17.60'*) ok "天玑节点：功率 17.60W" ;;
              *) ng "天玑节点：功率 ($(_short "$PJ"))" ;; esac
case "$PJ" in *'"cells":2'*) ok "天玑节点：整包 8.8V 判双芯" ;;
              *) ng "天玑节点：电芯数 ($(_short "$PJ"))" ;; esac
eq "$(g7 sh -c '. /opt/qc/lib/qc.sh; sd_batt_status')" "Charging" "天玑节点：status 走 mtk-battery"

# 并发写两个键：读-改-写不加锁会丢掉其中一个
printf 'temp_mode=static\n' >"$D7/state.conf"
i=0
while [ "$i" -lt 8 ]; do
    g7 sh -c '. /opt/qc/lib/qc.sh; sd_state_set shell_temp 27' &
    g7 sh -c '. /opt/qc/lib/qc.sh; sd_state_set tick 21' &
    wait
    i=$((i + 1))
done
eq "$(grep -cE '^(shell_temp=27|tick=21)$' "$D7/state.conf")" "2" "并发写两个键不丢更新"


echo "===== T39 CPU 伪装 ====="
for _m in /sys/class/thermal/*/temp; do umount -l "$_m" 2>/dev/null; done
rm -rf /sys/class/thermal/*
mkzone thermal_zone0 cpu-0-0   50000
mkzone thermal_zone1 battery    40000
mkzone thermal_zone2 shell-back 30000

D9=/data/adb/qc-t39
rm -rf "$D9"; mkdir -p "$D9"
printf 'temp_mode=off\nshell_temp=30\n' >"$D9/state.conf"
q9() {
    env SD_DATA=$D9 SD_MODDIR=/opt/qc SD_NO_DAEMON=1 FAKE_PLAT=sm8750 FAKE_SOCMFR=Qualcomm FAKE_HW=qcom \
        sh /opt/qc/action.sh "$@"
}

# 守护没跑时 $SD_RUN 可能还不存在。旧版所有节点在"写临时文件"这一步失败，
# 最后报的却是"没有节点被伪装"，被误判成机型不支持。
rm -rf "$D9/run"
# 回执第一行是结果，后面可能跟提醒行（3.1.13 起核心伪装会提示"写得越高越早降频"）
_o9=$(q9 core 45)
eq "$(printf '%s\n' "$_o9" | head -1)" "核心 伪装 -> 45℃" "core 45 回执（SD_RUN 不存在）"
case "$_o9" in *"越早降频"*) ok "core 回执带降频提醒" ;;
    *) bad "core 回执缺提醒：$_o9" ;; esac
eq "$(sed -n 's/^core_temp=//p' "$D9/state.conf")" "45" "core 45 写入状态"
eq "$(cat /sys/class/thermal/thermal_zone0/temp)" "45000" "core 45：核心节点被顶成 45000"
eq "$(cat /sys/class/thermal/thermal_zone1/temp)" "40000" "core 45：电池温区不动"
case "$(q9 json)" in *'"core":"45"'*) ok "json 带出 core=45" ;;
                     *) ng "json 带出 core ($(_short "$(q9 json)"))" ;; esac
eq "$(q9 core off)" "核心 伪装 -> 关闭" "core off 回执"
eq "$(sed -n 's/^core_temp=//p' "$D9/state.conf")" "off" "core off 写入状态"
eq "$(cat /sys/class/thermal/thermal_zone0/temp)" "50000" "core off：核心节点还原 50000"
case "$(q9 core 15)" in *"20~100"*) ok "core 15 越界被拒" ;; *) ng "core 15 越界被拒" ;; esac

# ============================================================ T39b WebUI 通道读不到温区
# 真实场景：ksu.exec / apatch.exec 的 SELinux 域读不到 /sys/class/thermal，
# 页面上温度正常（走守护缓存），但 core 命令扫到 0 个温区。旧实现直接报
# "没有节点被伪装"，用户会以为机型不支持。正确行为是落状态、留条子、
# 由守护补挂。
echo "===== T39b 执行域读不到温区 ====="
D10=/data/adb/qc-t39b
rm -rf "$D10"; mkdir -p "$D10"
printf 'temp_mode=off\nwall=42\n' >"$D10/state.conf"
q10() {
    env SD_DATA=$D10 SD_ZONE_GLOB=/nonexistent-zone SD_MODDIR=/opt/qc SD_NO_DAEMON=1 \
        FAKE_PLAT=sm8750 FAKE_SOCMFR=Qualcomm FAKE_HW=qcom sh /opt/qc/action.sh "$@"
}
eq "$(q10 core 50)" "核心 伪装 -> 50℃（当前通道读不到温度节点，已交给守护应用）" "读不到温区：命令不报错"
eq "$(sed -n 's/^core_temp=//p' "$D10/state.conf")" "50" "读不到温区：状态照写"
if [ -f "$D10/run/spoof.pending" ]; then ok "读不到温区：留下待落地标记"
else ng "读不到温区：缺待落地标记"; fi

# 守护用自己的域扫温区，补挂必须成功并把标记清掉，否则每 tick 都会重试。
# 先把真实值改成 55℃，挂上之后读到的必须是 50℃ —— 同一个值分不出"挂上了"
# 还是"压根没挂"。
printf '55000\n' >/sys/class/thermal/thermal_zone0/temp
Q10() {
    env SD_DATA=$D10 SD_MODDIR=/opt/qc SD_NO_DAEMON=1 \
        FAKE_PLAT=sm8750 FAKE_SOCMFR=Qualcomm FAKE_HW=qcom \
        sh -c '. /opt/qc/lib/qc.sh; sd_state_load; sd_zone_scan; sd_spoof_pending'
}
Q10 >/dev/null 2>&1
eq "$(cat /sys/class/thermal/thermal_zone0/temp)" "50000" "守护补齐：核心节点被顶成 50000"
if [ -f "$D10/run/spoof.pending" ]; then ng "守护补齐后标记仍残留"
else ok "守护补齐后标记已清"; fi

# 温区表能读但没有 core 类型：这是真的不支持，必须明确说类型缺失，
# 不能再混成"内核禁止挂载"。
q10n() {
    env SD_DATA=$D10 SD_MODDIR=/opt/qc SD_NO_DAEMON=1 \
        FAKE_PLAT=sm8750 FAKE_SOCMFR=Qualcomm FAKE_HW=qcom sh /opt/qc/action.sh "$@"
}
for _m in /sys/class/thermal/*/temp; do umount -l "$_m" 2>/dev/null; done
rm -rf /sys/class/thermal/*
mkzone thermal_zone0 battery 40000
q10n core off >/dev/null 2>&1
eq "$(q10n core 50 | tail -1)" "核心 伪装失败：本机 1 个温区里没有 core 类型" "无 core 温区：报类型缺失"
has "$(q10n core 50)" "action.sh zones" "无 core 温区：提示可用 zones 看全表"
eq "$(q10n zones | tail -1)" "共 1 个温区，core 候选 0 个，哨兵 thermal_zone0" "zones：列出温区数与候选数"

# ============================================================ T39c 温区表解析 + 温度读不到
# GT8 Pro 的现场：check 说"99 个温区"，probe 每一行 ok，core 45 却报
# "99 个温区里没有 core 类型（样例 /sys/.../thermal_zone0|cpullc-0-0→temp缺失）"。
# 样例里带着路径和竖线，说明 ${e%%|*} 压根没切开 —— mksh 把模式里的 |
# 当成"或"，最短匹配是空串，整条原样返回。于是 z 变成"路径|类型"，
# 每个节点都被判成没有 temp。分隔符改冒号之后这类解析不会再翻车。
echo "===== T39c 温区表解析与温度读不到 ====="
qp() {
    env SD_DATA=$D10 SD_MODDIR=/opt/qc SD_NO_DAEMON=1 \
        FAKE_PLAT=sm8850 FAKE_SOCMFR=Qualcomm FAKE_HW=qcom sh /opt/qc/action.sh "$@"
}
rm -rf /sys/class/thermal/*
mkzone thermal_zone0 cpullc-0-0 54800
mkzone thermal_zone1 gpuss-0    48600

# 每一项都必须是"真实存在的路径:类型"：切完能 stat 到目录，且没有残留竖线
_bad=$(qp zones 2>/dev/null >/dev/null; sh -c '. /opt/qc/lib/qc.sh; sd_zone_scan;
    for e in $_sd_zones; do
        z=${e%%:*}
        [ -d "$z" ] || echo "坏路径:$e"
        case "$e" in *"|"*) echo "含竖线:$e" ;; esac
    done' 2>/dev/null)
eq "$_bad" "" "温区表：每项都能切成存在的路径"
eq "$(qp zones | tail -1)" "共 2 个温区，core 候选 2 个，哨兵 battery(ps)" "温区表：core 候选被正确数出来"

# 分类命中、温度读不到（执行域把 temp 挡住的情形）：不能说成"没有 core 类型"，
# 要落状态并交给守护。用目录顶替 temp 文件来模拟"读不到"——
# 换成真实文件时 root 读得到，模拟不出被挡的效果。
for _z in /sys/class/thermal/*; do rm -f "$_z/temp"; mkdir -p "$_z/temp"; done
out=$(qp core 45 2>&1 | tail -1)
has "$out" "已交给守护应用" "温度读不到：交守护而不是报类型缺失"
hasnt "$out" "没有 core 类型" "温度读不到：不再误报成类型缺失"
eq "$(sed -n 's/^core_temp=//p' "$D10/state.conf")" "45" "温度读不到：状态照写"

# 页面结构：按钮少一个 / 跨列类丢了，编译期发现不了，只能在这里钉住
H=/opt/qc/webroot/index.html
for _p in 'acts acts3' 'id="coreT"' 'id="refresh"' 'id="rebuild"' 'id="restart"'; do
    grep -qF "$_p" "$H" && ok "页面含 $_p" || ng "页面缺 $_p"
done
# 环境自检、暴力模式、跨列样式、状态牌都已删除：留着就是死代码
for _p in 'id="boost"' 'id="diagCard"' 'diagPre' 'acts button.wide' 'id="mst"' 'setState('; do
    grep -qF "$_p" "$H" && ng "页面仍含已删元素 $_p" || ok "已删元素不残留: $_p"
done
# 结论行回到左对齐：居中会把「真实 41℃ < 基准 43℃」推到卡片中间，与上方四列对不上
grep -qF 'line-height:1.55;text-align:center' "$H" && ng "结论行又被居中" || ok "结论行左对齐"

# ============================================================ T40 残留守护锁
# 现场（OPPO Find X8 Pro / 天玑）：面板"守护停止"，点启动回
# "已有守护在运行(pid=5821)"，日志里既没有"守护启动 pid="，也没有一条 tick
# —— 5821 是重启后被系统进程复用的号，而锁里存的是上一轮异常退出时的旧号码。
# 旧逻辑只做 kill -0，于是整轮开机都在"停止"和"已有守护"之间打转。
echo
echo "===== T40 残留锁：pid 被复用后仍能启动 ====="
D40=/data/adb/qc-t40
rm -rf "$D40"; mkdir -p "$D40/run/daemon.lock"
sleep 600 &
FOREIGN=$!
printf '%s\n' "$FOREIGN" >"$D40/run/daemon.lock/pid"
printf '%s\n' "$FOREIGN" >"$D40/run/daemon.pid"

t40() { env SD_DATA=$D40 SD_MODDIR=/opt/qc FAKE_PLAT=sm8850 FAKE_SOCMFR=Qualcomm \
        FAKE_HW=qcom "$@"; }
t40q() { env SD_DATA=$D40 SD_MODDIR=/opt/qc SD_NO_DAEMON=1 FAKE_PLAT=sm8850 \
        FAKE_SOCMFR=Qualcomm FAKE_HW=qcom "$@"; }

eq "$(t40q sh /opt/qc/action.sh json | grep -o '"daemon":[a-z]*')" \
   '"daemon":false' "被复用的 pid 不算守护"
# 面板靠这一项决定"运行/停止"，判错就是"显示停止、又拒绝启动"的根源
eq "$(t40q sh /opt/qc/action.sh status | grep -c '^守护  *未运行')" \
   "1" "状态条：如实写未运行"

# 拉起：必须能起，且不能顺手杀掉那个陌生进程
out=$(t40 sh /opt/qc/action.sh restart 2>&1)
has "$out" "守护已重启" "残留锁：restart 能真正拉起守护"
kill -0 "$FOREIGN" 2>/dev/null && ok "残留锁：没有误杀被复用的 pid" || ng "残留锁：误杀了陌生进程"
_p=$(cat "$D40/run/daemon.pid" 2>/dev/null)
[ -n "$_p" ] && [ "$_p" != "$FOREIGN" ] && ok "残留锁：pid 文件换成真守护" || ng "pid 文件没更新($_p)"
grep -q '清理残留锁' "$D40/log.txt" 2>/dev/null && ok "日志写明清理了残留锁" || ng "日志没有清理记录"

# 真守护在跑时，第二个实例必须让位，不能把锁抢走
t40 sh /opt/qc/service.sh --daemon >/tmp/t40b.log 2>&1
eq "$(cat "$D40/run/daemon.pid" 2>/dev/null)" "$_p" "第二个实例让位，pid 文件没被改写"
kill -0 "$_p" 2>/dev/null && ok "原守护仍在跑" || ng "原守护被第二个实例挤掉了"

# 停止只清锁，不碰陌生进程
t40 sh -c '. /opt/qc/lib/qc.sh; sd_daemon_stop' >/dev/null 2>&1
kill -0 "$FOREIGN" 2>/dev/null && ok "停止：陌生进程没被 TERM 掉" || ng "停止：误杀了陌生进程"
[ -d "$D40/run/daemon.lock" ] && ng "停止：锁目录残留" || ok "停止：锁目录一起清掉"

# 只剩残留锁（没有真守护）时，停止也必须清干净 —— 这正是"启动失败"的直接原因
mkdir -p "$D40/run/daemon.lock"
printf '%s\n' "$FOREIGN" >"$D40/run/daemon.lock/pid"
printf '%s\n' "$FOREIGN" >"$D40/run/daemon.pid"
t40 sh -c '. /opt/qc/lib/qc.sh; sd_daemon_stop' >/dev/null 2>&1
[ -d "$D40/run/daemon.lock" ] && ng "残留锁：停止后仍留着锁" || ok "残留锁：停止后清干净，下次能起"
kill -0 "$FOREIGN" 2>/dev/null && ok "残留锁：仍然没误杀" || ng "残留锁：误杀"
kill -TERM "$FOREIGN" 2>/dev/null; wait_dead "$FOREIGN"
rm -rf "$D40"

# ---------------------------------------------------------------- T41 息屏快充
# 判据只是"背光是不是 0"。仿真用 SD_BL 指到临时目录，真机是 /sys/class/backlight。
D41=/tmp/qc41; rm -rf "$D41"; mkdir -p "$D41"
B41=/tmp/qc41-bl; rm -rf "$B41"; mkdir -p "$B41/panel0-backlight"
B41F="$B41/panel0-backlight/actual_brightness"
printf '200\n' >"$B41F"

t41() { env SD_DATA=$D41 SD_MODDIR=/opt/qc SD_NO_DAEMON=1 SD_BL=$B41 SD_FB=/nonexistent \
        FAKE_PLAT=sm8850 FAKE_SOCMFR=Qualcomm FAKE_HW=qcom "$@"; }

# 温区重建：哨兵必须是唯一的 battery 且温度确定，否则前面用例留下的
# 多个电池类温区会让 _sd_wall_eff 的对比失去意义。
rm -rf /sys/class/thermal/thermal_zone*
mkzone thermal_zone0 battery 40000
mkdir -p /sys/class/power_supply/battery
printf 'Charging\n' >/sys/class/power_supply/battery/status
printf '80\n'       >/sys/class/power_supply/battery/capacity

eq "$(t41 sh -c ". /opt/qc/lib/qc.sh
sd_screen_tick
echo \"\$_sd_screen_on\"")" \
   "1" "亮屏：判定为屏幕亮"

eq "$(t41 sh -c ". /opt/qc/lib/qc.sh
printf '0\n' >'$B41F'
sd_screen_tick
echo \"\$_sd_screen_on\"")" \
   "1" "首次读到 0 仍算亮屏（AOD 防抖）"

eq "$(t41 sh -c ". /opt/qc/lib/qc.sh
printf '0\n' >'$B41F'
sd_screen_tick; sd_screen_tick
echo \"\$_sd_screen_on\"")" \
   "0" "连续两次读到 0：判定息屏"

eq "$(t41 sh -c ". /opt/qc/lib/qc.sh
printf '0\n' >'$B41F'
sd_screen_tick; sd_screen_tick
printf '200\n' >'$B41F'
sd_screen_tick
echo \"\$_sd_screen_on\"")" \
   "1" "重新亮屏立即恢复"

eq "$(env SD_DATA=$D41 SD_MODDIR=/opt/qc SD_NO_DAEMON=1 SD_BL=/nonexistent SD_FB=/nonexistent \
       sh -c '. /opt/qc/lib/qc.sh; sd_screen_tick; echo $_sd_screen_on')" \
   "1" "读不到屏幕：按亮屏处理"

# json 要能分开报"开关开着"和"此刻是不是真的息屏"
eq "$(t41 sh /opt/qc/action.sh json | grep -c '"screen":[01],"screen_mode":"[a-z]*"')" \
   "1" "json：屏幕状态与接管模式分开报"

# ---------------------------------------------------------------- T42 电池 NTC 伪装
# 电池是最后一条真实传感器：伪装后温区读到的是假值，熔断必须改读 power_supply，
# 硬上限 46℃ 不开放给用户，到点就撤。
D42=/tmp/qc42; rm -rf "$D42"; mkdir -p "$D42"
t42() { env SD_DATA=$D42 SD_MODDIR=/opt/qc SD_NO_DAEMON=1 SD_BL=/nonexistent SD_FB=/nonexistent \
        FAKE_PLAT=sm8850 FAKE_SOCMFR=Qualcomm FAKE_HW=qcom "$@"; }

for z in /sys/class/thermal/thermal_zone*; do umount -l "$z/temp" 2>/dev/null; done
rm -rf /sys/class/thermal/thermal_zone*
mkzone thermal_zone0 battery 38000
mkdir -p /sys/class/power_supply/battery
printf 'Charging\n' >/sys/class/power_supply/battery/status
printf '380\n'       >/sys/class/power_supply/battery/temp

eq "$(t42 sh /opt/qc/action.sh json | grep -o '"batt_spoof":"[a-z0-9]*"')" \
   '"batt_spoof":"off"' "默认：电池 NTC 不伪装"

_o42=$(t42 sh /opt/qc/action.sh batt 30 2>&1)
eq "$(printf '%s\n' "$_o42" | head -1 | grep -c '真实 38℃')" \
   "1" "batt 30：回显真实温度"
case "$_o42" in *"功率可能跟着抖"*) ok "batt 回执提示读数固定值的影响" ;;
    *) bad "batt 回执缺提示：$_o42" ;; esac

eq "$(t42 cat /sys/class/thermal/thermal_zone0/temp)" \
   "30000" "batt 30：温区读到 30℃"

eq "$(t42 sh /opt/qc/action.sh json | grep -o '"batt_spoof":"[a-z0-9]*","batt_real":[0-9]*')" \
   '"batt_spoof":"30","batt_real":38' "json：伪装值与真实值分开报"


printf '470\n' >/sys/class/power_supply/battery/temp
eq "$(t42 sh /opt/qc/action.sh batt 35 2>&1 | grep -c '电池 NTC 伪装')" \
   "1" "真实 47℃：仍然允许开启（不再按温度撤销）"

eq "$(t42 sh -c '. /opt/qc/lib/qc.sh
sd_state_set temp_mode static
sd_batt_sp_guard >/dev/null 2>&1; echo "$?"')" \
   "0" "守护不因真实 47℃ 撤销电池伪装"

eq "$(t42 cat /sys/class/thermal/thermal_zone0/temp)" \
   "35000" "47℃ 下伪装保持 35℃"

printf '380\n' >/sys/class/power_supply/battery/temp
eq "$(t42 sh /opt/qc/action.sh batt off 2>&1 | grep -c '关闭')" \
   "1" "batt off：关闭"

# thermal/horae 已在 3.0.8 删除：只管性能/亮度，和充电无关
eq "$(t42 sh /opt/qc/action.sh thermal off 2>&1 | grep -c '未知命令')" \
   "1" "thermal 命令已删除（未知命令）"

eq "$(t42 sh /opt/qc/action.sh json | grep -c '"unlock":')" \
   "1" "json：带 unlock 字段"

# ---------------------------------------------------------------- T44 元模块接管挂载
# Hybrid Mount / Magic Mount / Mountify 都在 metamount（KSU）或 post-mount（APatch）
# 阶段挂载，晚于所有模块的 post-fs-data。这时自己 bind 会被它们的 OverlayFS 覆盖，
# 所以检测到其中任一个在位就只交付 system/，把挂载权让出去。
D44=/tmp/qc44; rm -rf "$D44"; mkdir -p "$D44"
t44() { env SD_DATA=$D44 SD_MODDIR=/opt/qc SD_NO_DAEMON=1 SD_BL=/nonexistent SD_FB=/nonexistent \
        FAKE_PLAT=sm8850 FAKE_SOCMFR=Qualcomm FAKE_HW=qcom "$@"; }
HMD=/data/adb/modules/hybrid_mount
rm -rf "$HMD" /opt/qc/system

eq "$(t44 sh -c '. /opt/qc/lib/qc.sh; sd_mm_active; echo $?')" \
   "1" "没装 Hybrid Mount：不误判"

mkdir -p "$HMD"
eq "$(t44 sh -c '. /opt/qc/lib/qc.sh; sd_mm_active; echo $?')" \
   "0" "识别 Hybrid Mount"

t44 sh /opt/qc/action.sh rebuild >/tmp/t44r.log 2>&1
eq "$(t44 sh -c '. /opt/qc/lib/qc.sh; sd_mount_mode')" \
   "meta" "挂载模式 meta"

eq "$(wc -l <"$D44/mounts.list" 2>/dev/null | tr -d ' ')" \
   "0" "meta 下一条 bind 都不产生"

eq "$(find /opt/qc/system -type f 2>/dev/null | wc -l | tr -d ' ')" \
   "8" "8 个文件交付到 system/"

has "$(cat "$D44/log.txt" 2>/dev/null)" "已交给 Hybrid Mount" "日志写明交给 Hybrid"

has "$(t44 sh /opt/qc/action.sh status 2>&1)" "Hybrid Mount 托管" "status 标出 Hybrid 托管"

printf '' >"$HMD/disable"
eq "$(t44 sh -c '. /opt/qc/lib/qc.sh; sd_mm_active; echo $?')" \
   "1" "disable 的 Hybrid 不接管"
rm -f "$HMD/disable"

rm -rf /opt/qc/system
: >"$D44/nm.list"
eq "$(t44 sh -c '. /opt/qc/lib/qc.sh; sd_mount_mode')" \
   "meta-idle" "没有交付文件时是 meta-idle"

rm -rf "$HMD"

# ---------------------------------------------------------------- T45 Magic Mount / Mountify
# 三家元模块读的是同一个交付区（含 system/ 的模块目录），所以共用一条分支，
# 只有显示名不同。这一组确认名字映射、零 bind、以及没装时的空名字。
D45=/tmp/qc45; rm -rf "$D45"; mkdir -p "$D45"
t45() { env SD_DATA=$D45 SD_MODDIR=/opt/qc SD_NO_DAEMON=1 SD_BL=/nonexistent SD_FB=/nonexistent \
        FAKE_PLAT=sm8850 FAKE_SOCMFR=Qualcomm FAKE_HW=qcom "$@"; }
MD=/data/adb/modules
rm -rf "$MD/meta-magic_mount" "$MD/meta-magic_mount-rs" "$MD/meta-mm" "$MD/magic_mount" "$MD/mountify" /opt/qc/system
rm -rf "$D45"; mkdir -p "$D45"

eq "$(t45 sh -c '. /opt/qc/lib/qc.sh; sd_mm_active; echo $?')" \
   "1" "Magic Mount / Mountify 都没装：不接管"
eq "$(t45 sh -c '. /opt/qc/lib/qc.sh; sd_mm_name' 2>/dev/null)" \
   "" "没接管时名字为空"

mkdir -p "$MD/meta-magic_mount"
eq "$(t45 sh -c '. /opt/qc/lib/qc.sh; sd_mm_name')" \
   "Magic Mount" "meta-magic_mount -> Magic Mount"
rm -rf "$MD/meta-magic_mount"

mkdir -p "$MD/meta-mm"
eq "$(t45 sh -c '. /opt/qc/lib/qc.sh; sd_mm_name')" \
   "Magic Mount" "meta-mm -> Magic Mount"
rm -rf "$MD/meta-mm"

mkdir -p "$MD/mountify"
eq "$(t45 sh -c '. /opt/qc/lib/qc.sh; sd_mm_name')" \
   "Mountify" "mountify -> Mountify"

t45 sh /opt/qc/action.sh rebuild >/dev/null 2>&1
eq "$(t45 sh -c '. /opt/qc/lib/qc.sh; sd_mount_mode')" \
   "meta" "Mountify 在位：挂载模式 meta"
eq "$(wc -l <"$D45/mounts.list" 2>/dev/null | tr -d ' ')" \
   "0" "Mountify 下一条 bind 都不产生"
eq "$(find /opt/qc/system -type f 2>/dev/null | wc -l | tr -d ' ')" \
   "8" "8 个文件交付到 system/"

has "$(cat "$D45/log.txt" 2>/dev/null)" "已交给 Mountify" "日志写明交给 Mountify"
has "$(t45 sh /opt/qc/action.sh status 2>&1)" "Mountify 托管" "status 标出 Mountify 托管"
eq "$(t45 sh /opt/qc/action.sh json | grep -o '"mm_name":"[^"]*"')" \
   '"mm_name":"Mountify"' "json 带 mm_name"

printf '' >"$MD/mountify/disable"
eq "$(t45 sh -c '. /opt/qc/lib/qc.sh; sd_mm_active; echo $?')" \
   "1" "disable 的 Mountify 不接管"
eq "$(t45 sh -c '. /opt/qc/lib/qc.sh; sd_mount_mode')" \
   "none" "停用后不再算 meta（本轮没有 bind）"
rm -f "$MD/mountify/disable"

rm -rf "$MD/mountify" /opt/qc/system
: >"$D45/nm.list"
eq "$(t45 sh /opt/qc/action.sh json | grep -o '"mm_name":"[^"]*"')" \
   '"mm_name":""' "没元模块时 json 的 mm_name 为空"

# ---------------------------------------------------------------- T46 伪装落点挪出 /data/adb
# 假温度文件原来写在 /data/adb/quickcharge/run，bind 之后 mountinfo 第 4 段就是
# /adb/quickcharge/run/xxx.temp，普通 App 读 mountinfo 就能看见这个 root 目录。
# 改放 tmpfs（默认 /dev/qc）：记录变成 tmpfs /qc/xxx.temp。目录 700 挡列目录，
# 文件必须 644 —— 读方不一定是 root，收紧到 600 会让伪装"成功但没人读到"。
D46=/tmp/qc46; rm -rf "$D46"; mkdir -p "$D46"
t46() { env SD_DATA=$D46 SD_MODDIR=/opt/qc SD_NO_DAEMON=1 SD_BL=/nonexistent SD_FB=/nonexistent \
        SD_SPOOF_DIR="$D46/spoof" FAKE_PLAT=sm8850 FAKE_SOCMFR=Qualcomm FAKE_HW=qcom "$@"; }
t46f() { env SD_DATA=$D46 SD_MODDIR=/opt/qc SD_NO_DAEMON=1 SD_BL=/nonexistent SD_FB=/nonexistent \
         SD_SPOOF_DIR=/proc/qc-nope SD_SPOOF_DEF=/proc/qc-nope \
         FAKE_PLAT=sm8850 FAKE_SOCMFR=Qualcomm FAKE_HW=qcom "$@"; }

for z in /sys/class/thermal/thermal_zone*; do umount -l "$z/temp" 2>/dev/null; done
rm -rf /sys/class/thermal/thermal_zone* /dev/qc
mkzone thermal_zone0 battery 38000
mkdir -p /sys/class/power_supply/battery
printf '380\n' >/sys/class/power_supply/battery/temp

t46 sh /opt/qc/action.sh batt 30 >/dev/null 2>&1
eq "$(cat /sys/class/thermal/thermal_zone0/temp)" "30000" "改落点后伪装照旧生效"
eq "$(ls "$D46/spoof" 2>/dev/null | tr -d '\n')" "thermal_zone0.temp" "临时文件落在指定目录"
eq "$(stat -c %a "$D46/spoof" 2>/dev/null)" "700" "落点目录 700"
eq "$(stat -c %a "$D46/spoof/thermal_zone0.temp" 2>/dev/null)" "644" "临时文件 644（读方不一定是 root）"
eq "$(ls "$D46/run"/*.temp 2>/dev/null | wc -l | tr -d ' ')" "0" "不再写进 /data/adb 下的 run"
has "$(grep -F 'thermal_zone0/temp ' /proc/self/mountinfo 2>/dev/null)" \
    "$D46/spoof/thermal_zone0.temp" "mountinfo 的源路径就是落点"

t46 sh /opt/qc/action.sh batt off >/dev/null 2>&1
eq "$(cat /sys/class/thermal/thermal_zone0/temp)" "38000" "撤销后回真实读数"
eq "$(ls -A "$D46/spoof" 2>/dev/null | wc -l | tr -d ' ')" "0" "撤销后临时文件清掉"

# 落点全不可用（只读分区、SELinux 拒绝）→ 回退 run，功能不能丢
t46f sh -c '. /opt/qc/lib/qc.sh; sd_zone_scan; sd_spoof_apply batt 31' >/dev/null 2>&1
eq "$(cat /sys/class/thermal/thermal_zone0/temp)" "31000" "落点不可用：回退 run 也能伪装"
eq "$(ls "$D46/run"/*.temp 2>/dev/null | wc -l | tr -d ' ')" "1" "回退时写进 run"
t46f sh -c '. /opt/qc/lib/qc.sh; sd_spoof_clear' >/dev/null 2>&1

# 不指定落点：默认 /dev/qc，mountinfo 里不该再有 /adb/
env -u SD_SPOOF_DIR SD_DATA=$D46 SD_MODDIR=/opt/qc SD_NO_DAEMON=1 SD_BL=/nonexistent SD_FB=/nonexistent \
    FAKE_PLAT=sm8850 FAKE_SOCMFR=Qualcomm FAKE_HW=qcom sh /opt/qc/action.sh batt 32 >/dev/null 2>&1
eq "$(stat -c %a /dev/qc 2>/dev/null)" "700" "默认落点 /dev/qc，目录 700"
eq "$(cat /dev/qc/thermal_zone0.temp 2>/dev/null)" "32000" "默认落点写出假温度"
hasnt "$(grep -F 'thermal_zone0/temp ' /proc/self/mountinfo 2>/dev/null)" "/adb/" \
      "mountinfo 里不再出现 /adb/"

# 卸载要顺手清掉落点目录，否则留下一个空目录
SD_DATA=$D46 SD_MODDIR=/opt/qc sh /opt/qc/uninstall.sh >/dev/null 2>&1
eq "$(ls -d /dev/qc 2>/dev/null | wc -l | tr -d ' ')" "0" "卸载脚本清掉落点目录"
eq "$(cat /sys/class/thermal/thermal_zone0/temp)" "38000" "卸载后温区回真实读数"

# ---------------------------------------------------------------- T47 亮屏快充
# 亮屏掉功率的落点在 kernel fb_notifier：亮屏 → reset_max_fcc_ma(SCREEN_ON_MAX_FCC_MA)。
# 模块两条路：写 ignore_screen_state；没有就记住息屏时的 FCC，亮屏被压低后写回。
D47=/tmp/qc47; rm -rf "$D47"; mkdir -p "$D47/bl"
printf '200\n' >"$D47/bl/brightness"
t47() { env SD_DATA=$D47 SD_MODDIR=/opt/qc SD_NO_DAEMON=1 SD_BL="$D47/bl" SD_FB=/nonexistent \
        SD_SPOOF_DIR="$D47/spoof" FAKE_PLAT=sm8850 FAKE_SOCMFR=Qualcomm FAKE_HW=qcom "$@"; }

rm -rf /sys/module/oplus_chg
mkdir -p /sys/class/power_supply/battery
printf 'Charging\n' >/sys/class/power_supply/battery/status
printf '380\n' >/sys/class/power_supply/battery/temp
printf '6000000\n' >/sys/class/power_supply/battery/constant_charge_current_max

# A. 有 ignore_screen_state：直接置 1，切「关闭」模式还原
mkdir -p /sys/module/oplus_chg/parameters
printf '0\n' >/sys/module/oplus_chg/parameters/ignore_screen_state
t47 sh -c '. /opt/qc/lib/qc.sh; sd_state_set temp_mode charge; sd_scr_tick' >/dev/null 2>&1
eq "$(cat /sys/module/oplus_chg/parameters/ignore_screen_state)" "1" "有内核参数：置 1 接管"
t47 sh -c '. /opt/qc/lib/qc.sh; sd_state_set temp_mode charge; _sd_screen_on=0; sd_scr_tick' >/dev/null 2>&1
eq "$(cat /sys/module/oplus_chg/parameters/ignore_screen_state)" "0" "有内核参数：息屏还原，交给驱动"
t47 sh -c '. /opt/qc/lib/qc.sh; sd_state_set temp_mode charge; sd_scr_tick' >/dev/null 2>&1
t47 sh -c '. /opt/qc/lib/qc.sh; sd_state_set temp_mode off; sd_scr_tick' >/dev/null 2>&1
eq "$(cat /sys/module/oplus_chg/parameters/ignore_screen_state)" "0" "切关闭模式：参数还原 0"
hasnt "$(cat "$D47/run/scr.orig" 2>/dev/null)" "ignore" "退出后临时备份已清"

# B. 没有该参数：息屏学基准，亮屏被压后写回
rm -rf /sys/module/oplus_chg
t47 sh -c '. /opt/qc/lib/qc.sh; sd_state_set temp_mode charge; _sd_screen_on=0; sd_scr_tick' >/dev/null 2>&1
eq "$(cat "$D47/run/fcc.norm" 2>/dev/null)" "6000" "息屏充电：记录基准 6000mA"
printf '2000000\n' >/sys/class/power_supply/battery/constant_charge_current_max
t47 sh -c '. /opt/qc/lib/qc.sh; sd_state_set temp_mode charge; _sd_screen_on=1; sd_scr_tick' >/dev/null 2>&1
eq "$(cat /sys/class/power_supply/battery/constant_charge_current_max)" "6000000" "亮屏被压到 2A 后写回 6A"
eq "$(t47 sh /opt/qc/action.sh json | grep -o '"screen_mode":"[^"]*"')" \
   '"screen_mode":"fcc"' "json 报 fcc 模式"

# C. 47℃ 也接管：3.1.0 起亮屏快充不看温度
printf '430\n' >/sys/class/power_supply/battery/temp
printf '2000000\n' >/sys/class/power_supply/battery/constant_charge_current_max
rm -f "$D47/run/scr.orig" "$D47/run/scr.way"
t47 sh -c '. /opt/qc/lib/qc.sh; sd_state_set temp_mode charge; _sd_screen_on=1; sd_scr_tick' >/dev/null 2>&1
eq "$(cat /sys/class/power_supply/battery/constant_charge_current_max)" "6000000" "43℃ 仍接管"
printf '470\n' >/sys/class/power_supply/battery/temp
printf '2000000\n' >/sys/class/power_supply/battery/constant_charge_current_max
rm -f "$D47/run/scr.orig" "$D47/run/scr.way"
t47 sh -c '. /opt/qc/lib/qc.sh; sd_state_set temp_mode charge; _sd_screen_on=1; sd_scr_tick' >/dev/null 2>&1
eq "$(cat /sys/class/power_supply/battery/constant_charge_current_max)" "6000000" "47℃ 也接管"

# E. 拔线：立即还原
printf '380\n' >/sys/class/power_supply/battery/temp
t47 sh -c '. /opt/qc/lib/qc.sh; _sd_screen_on=1; sd_scr_tick' >/dev/null 2>&1
eq "$(cat /sys/class/power_supply/battery/constant_charge_current_max)" "6000000" "接管后恢复原值 6A"
printf 'Discharging\n' >/sys/class/power_supply/battery/status
printf '2000000\n' >/sys/class/power_supply/battery/constant_charge_current_max
t47 sh -c '. /opt/qc/lib/qc.sh; _sd_screen_on=1; sd_scr_tick' >/dev/null 2>&1
eq "$(cat /sys/class/power_supply/battery/constant_charge_current_max)" "2000000" "未充电不接管"
printf 'Charging\n' >/sys/class/power_supply/battery/status

# E2. 还原时只许往上，不许把驱动已经放宽的值压回去
printf '2000000\n' >/sys/class/power_supply/battery/constant_charge_current_max
t47 sh -c '. /opt/qc/lib/qc.sh; _sd_screen_on=1; sd_scr_tick' >/dev/null 2>&1
eq "$(cat /sys/class/power_supply/battery/constant_charge_current_max)" "6000000" "接管写入 6A"
printf '7000000\n' >/sys/class/power_supply/battery/constant_charge_current_max
t47 sh -c '. /opt/qc/lib/qc.sh; sd_state_set temp_mode off; _sd_screen_on=1; sd_scr_tick' >/dev/null 2>&1
eq "$(cat /sys/class/power_supply/battery/constant_charge_current_max)" "7000000" "还原不压回更小的旧值"
t47 sh -c '. /opt/qc/lib/qc.sh; sd_state_set temp_mode charge' >/dev/null 2>&1

# F. 卸载：参数归零 + 按备份还原
mkdir -p /sys/module/oplus_chg/parameters
printf '1\n' >/sys/module/oplus_chg/parameters/ignore_screen_state
printf '/sys/module/oplus_chg/parameters/ignore_screen_state|0\n' >"$D47/run/scr.orig"
SD_DATA=$D47 SD_MODDIR=/opt/qc sh /opt/qc/uninstall.sh >/dev/null 2>&1
eq "$(cat /sys/module/oplus_chg/parameters/ignore_screen_state)" "0" "卸载后屏幕状态参数归 0"

# G. 只暴露 usb/current_max 的机型（模块限流本来也走这个节点）
D47b=/tmp/qc47b; rm -rf "$D47b"; mkdir -p "$D47b/bl" "$D47b/run"
printf '200\n' >"$D47b/bl/brightness"
rm -rf /sys/module/oplus_chg
rm -f /sys/class/power_supply/battery/constant_charge_current_max
mkdir -p /sys/class/power_supply/usb
printf '6000000\n' >/sys/class/power_supply/usb/current_max
printf 'Charging\n' >/sys/class/power_supply/battery/status
printf '380\n' >/sys/class/power_supply/battery/temp
t47b() { env SD_DATA=$D47b SD_MODDIR=/opt/qc SD_NO_DAEMON=1 SD_BL="$D47b/bl" SD_FB=/nonexistent \
         SD_CURR_NODES=/sys/class/power_supply/usb/current_max \
         FAKE_PLAT=sm8850 FAKE_SOCMFR=Qualcomm FAKE_HW=qcom "$@"; }
# 3.0.4 起 usb/current_max 不再当 FCC 目标：它是端口能力上限，写它会重新协商
# PD/VOOC（实测欧加机型从 60W 掉到 37W）。只有输入侧节点时必须判定不支持。
t47b sh -c '. /opt/qc/lib/qc.sh; sd_state_set temp_mode charge; _sd_screen_on=0; sd_scr_tick' >/dev/null 2>&1
eq "$(cat "$D47b/run/fcc.norm" 2>/dev/null)" "" "只有 usb 节点：不记基准"
printf '2000000\n' >/sys/class/power_supply/usb/current_max
t47b sh -c '. /opt/qc/lib/qc.sh; sd_state_set temp_mode charge; _sd_screen_on=1; sd_scr_tick' >/dev/null 2>&1
eq "$(cat /sys/class/power_supply/usb/current_max)" "2000000" "只有 usb 节点：亮屏不写端口上限"
eq "$(t47b sh /opt/qc/action.sh status 2>/dev/null | grep -c '本机不支持')" "1" "只有 usb 节点：状态报不支持"
t47b sh -c '. /opt/qc/lib/qc.sh; sd_state_set temp_mode off; _sd_screen_on=1; sd_scr_tick' >/dev/null 2>&1
eq "$(cat /sys/class/power_supply/usb/current_max)" "2000000" "切关闭模式：usb 节点还原 2A"

# H. 常开：状态文件里什么都没写，也要接管
D47c=/tmp/qc47c; rm -rf "$D47c"; mkdir -p "$D47c/bl"
printf '200\n' >"$D47c/bl/brightness"
rm -rf /sys/module/oplus_chg
mkdir -p /sys/class/power_supply/battery
printf '6000000\n' >/sys/class/power_supply/battery/constant_charge_current_max
printf 'Charging\n' >/sys/class/power_supply/battery/status
printf '380\n' >/sys/class/power_supply/battery/temp
t47c() { env SD_DATA=$D47c SD_MODDIR=/opt/qc SD_NO_DAEMON=1 SD_BL="$D47c/bl" SD_FB=/nonexistent \
         SD_CURR_NODES=/sys/class/power_supply/battery/constant_charge_current_max \
         FAKE_PLAT=sm8850 FAKE_SOCMFR=Qualcomm FAKE_HW=qcom "$@"; }

t47c sh -c '. /opt/qc/lib/qc.sh; sd_state_set temp_mode charge' >/dev/null 2>&1
hasnt "$(t47c sh /opt/qc/action.sh json 2>/dev/null)" "screen_boost" "常开：不再输出开关字段"

t47c sh -c '. /opt/qc/lib/qc.sh; _sd_screen_on=0; sd_scr_tick' >/dev/null 2>&1
eq "$(cat "$D47c/run/fcc.norm" 2>/dev/null)" "6000" "默认开启：息屏自动记基准"
printf '2000000\n' >/sys/class/power_supply/battery/constant_charge_current_max
t47c sh -c '. /opt/qc/lib/qc.sh; _sd_screen_on=1; sd_scr_tick' >/dev/null 2>&1
eq "$(cat /sys/class/power_supply/battery/constant_charge_current_max)" "6000000" \
   "默认开启：亮屏自动写回 6A"

# I. 息屏不写：驱动/热管理把 FCC 压回 2A，息屏这一轮不许再往节点写，
# 否则等于替驱动踩刹车——欧加实测 60W 掉到 30W，且压住后驱动没机会放开，
# 基准也永远学不到真实峰值（2.9.73~3.0.4 的回退）。
printf '2000000\n' >/sys/class/power_supply/battery/constant_charge_current_max
t47c sh -c '. /opt/qc/lib/qc.sh; _sd_screen_on=0; sd_scr_tick' >/dev/null 2>&1
eq "$(cat /sys/class/power_supply/battery/constant_charge_current_max)" "2000000" \
   "息屏：不写节点，交还驱动"
eq "$(cat "$D47c/run/fcc.norm" 2>/dev/null)" "6000" "息屏不写后基准没被拉低"
# 亮屏再接管：基准还是 6000，被压到 2A 也要顶回去
t47c sh -c '. /opt/qc/lib/qc.sh; _sd_screen_on=1; sd_scr_tick' >/dev/null 2>&1
eq "$(cat /sys/class/power_supply/battery/constant_charge_current_max)" "6000000" \
   "亮屏：仍按 6A 基准顶回"

# 47℃：照样接管（3.1.0 起亮屏快充不看电池温度）
printf '470\n' >/sys/class/power_supply/battery/temp
printf '2000000\n' >/sys/class/power_supply/battery/constant_charge_current_max
rm -f "$D47c/run/scr.orig" "$D47c/run/scr.way" "$D47c/run/scr.fail"
t47c sh -c '. /opt/qc/lib/qc.sh; _sd_screen_on=1; sd_scr_tick' >/dev/null 2>&1
eq "$(cat /sys/class/power_supply/battery/constant_charge_current_max)" "6000000" "默认开启：47℃ 仍接管"
eq "$(t47c sh /opt/qc/action.sh json 2>/dev/null | grep -o '"screen_mode":"[a-z]*"')" \
   '"screen_mode":"fcc"' "高温时面板报 fcc 接管"

mkdir -p /sys/module/oplus_chg/parameters
printf '0\n' >/sys/module/oplus_chg/parameters/ignore_screen_state
t47c sh -c '. /opt/qc/lib/qc.sh; _sd_screen_on=1; sd_scr_tick' >/dev/null 2>&1
eq "$(cat /sys/module/oplus_chg/parameters/ignore_screen_state)" "1" "内核参数路径：47℃ 照样写 1"

# 温度降回来要能重新接管
printf '380\n' >/sys/class/power_supply/battery/temp
printf '2000000\n' >/sys/class/power_supply/battery/constant_charge_current_max
t47c sh -c '. /opt/qc/lib/qc.sh; _sd_screen_on=1; sd_scr_tick' >/dev/null 2>&1
eq "$(cat /sys/module/oplus_chg/parameters/ignore_screen_state)" "1" "降温后恢复接管（内核参数）"
rm -rf /sys/module/oplus_chg

# ------------------------------------------------------- T47d cool_down 只读
# 3.0~3.1.12 会往 cool_down 写 0（"降流解除"），三次实测全是净损失：
# PKB110 2→0 掉到 9.7W、PKX110 0→1 掉到 9W、PJD110 3→0 从 33.6W 掉到 2.2W
# 且 45 分钟没回来（vusb 8V→5.15V、vooc 1→0，只能拔插线）。
# 3.1.13 起一律只读：任何电流、任何档位都不写。
D47d=/tmp/qc47d; rm -rf "$D47d"; mkdir -p "$D47d/bl" "$D47d/run"
printf '200\n' >"$D47d/bl/brightness"
mkdir -p /sys/class/power_supply/battery /sys/class/oplus_chg/battery
printf 'Charging\n' >/sys/class/power_supply/battery/status
printf '380\n' >/sys/class/power_supply/battery/temp
printf '60\n' >/sys/class/power_supply/battery/capacity
printf '4000000\n' >/sys/class/power_supply/battery/current_now
printf '2\n' >/sys/class/oplus_chg/battery/cool_down
t47d() { env SD_DATA=$D47d SD_MODDIR=/opt/qc SD_NO_DAEMON=1 SD_BL="$D47d/bl" SD_FB=/nonexistent \
         SD_CURR_NODES=/sys/class/power_supply/battery/constant_charge_current_max \
         FAKE_PLAT=sm8850 FAKE_SOCMFR=Qualcomm FAKE_HW=qcom "$@"; }
t47d sh -c '. /opt/qc/lib/qc.sh; sd_state_load; sd_cool_tick' >/dev/null 2>&1
eq "$(cat /sys/class/oplus_chg/battery/cool_down)" "2" "电流 4A：不写 cool_down"
printf '1000000\n' >/sys/class/power_supply/battery/current_now
t47d sh -c '. /opt/qc/lib/qc.sh; sd_state_load; sd_cool_tick' >/dev/null 2>&1
eq "$(cat /sys/class/oplus_chg/battery/cool_down)" "2" "电流 1A：仍然不写（只读）"
printf '300000\n' >/sys/class/power_supply/battery/current_now
printf '7\n'     >/sys/class/oplus_chg/battery/cool_down
t47d sh -c '. /opt/qc/lib/qc.sh; sd_state_load; sd_cool_tick' >/dev/null 2>&1
eq "$(cat /sys/class/oplus_chg/battery/cool_down)" "7" "亮屏 7 档 + 368mA：不写"
rm -rf /sys/class/oplus_chg

# ---------------------------------------------------------------- T48 节点读取
# sd_read1 从 $(tr ...) 改为 read 内建，省掉每轮几十次 fork。
# 这里锁住行为：换行/CRLF/空格/无换行/空文件/不存在，六种输入结果必须和旧实现一致。
D48=/tmp/qc48; rm -rf "$D48"; mkdir -p "$D48"
t48() { env SD_DATA=$D48 SD_MODDIR=/opt/qc SD_NO_DAEMON=1 SD_BL=/nonexistent SD_FB=/nonexistent sh "$@"; }
rd48() { t48 -c '. /opt/qc/lib/qc.sh; sd_read1 "$1" && printf "%s" "$_sd_rv" || printf "ERR"' rd "$1"; }

printf '38000\n'      >"$D48/n_lf"
printf '38000\r\n'    >"$D48/n_crlf"
printf '  38000  \n'  >"$D48/n_sp"
printf '38000'        >"$D48/n_nonl"
printf '  380  \r\n'  >"$D48/n_mix"
: >"$D48/n_empty"
printf '  \n'         >"$D48/n_blank"

eq "$(rd48 "$D48/n_lf")"    "38000" "读取：普通换行"
eq "$(rd48 "$D48/n_crlf")"  "38000" "读取：CRLF 去掉回车"
eq "$(rd48 "$D48/n_sp")"    "38000" "读取：前后空格裁掉"
eq "$(rd48 "$D48/n_nonl")"  "38000" "读取：无换行结尾也认"
eq "$(rd48 "$D48/n_mix")"   "380"   "读取：空格+CRLF 混合"
eq "$(rd48 "$D48/n_empty")" "ERR"   "读取：空文件返回失败"
eq "$(rd48 "$D48/n_blank")" "ERR"   "读取：只有空白算空"
eq "$(rd48 "$D48/nonexist")" "ERR"  "读取：文件不存在返回失败"

# 值里带空格不能被截断（部分节点的 type 是 "quiet-therm-adc" 这类长名）
printf 'quiet-therm-adc\n' >"$D48/n_word"
eq "$(rd48 "$D48/n_word")" "quiet-therm-adc" "读取：含连字符的名字完整"

# 空行在中间时只取第一行
printf '12345\n67890\n' >"$D48/n_two"
eq "$(rd48 "$D48/n_two")" "12345" "读取：多行只取第一行"

# ---------------------------------------------------------------- T49 module.prop 被存成 UTF-16
# 编辑器（MT / VS Code）另存为 UTF-16 后，每个字符后面跟一个 NUL，整份文件在
# grep 眼里是二进制，输出去的是 "Binary file ... matches"，面板版本号就成了那句。
D49=/data/adb/qc-t49
rm -rf "$D49"; mkdir -p "$D49/sd"
cp /opt/qc/module.prop "$D49/u8.prop"
iconv -f UTF-8 -t UTF-16LE "$D49/u8.prop" >"$D49/module.prop" 2>/dev/null ||
    cp "$D49/u8.prop" "$D49/module.prop"
t49() { env SD_DATA=$D49/sd MODDIR=$D49 "$@"; }

eq "$(t49 sh -c '. /opt/qc/lib/qc.sh; sd_prop_get version')" \
   "$(sed -n 's/^version=//p' /mod/module.prop)" "UTF-16：版本号读得出来"
eq "$(t49 sh -c '. /opt/qc/lib/qc.sh; sd_prop_get version' | grep -c 'Binary file')" \
   "0" "UTF-16：不再吐 Binary file 提示"
eq "$(tr -d '\000' <"$D49/module.prop" | wc -c | tr -d ' ')" \
   "$(wc -c <"$D49/module.prop" | tr -d ' ')" "UTF-16：文件已转回 UTF-8"
eq "$(sed -n 's/^description=//p' "$D49/module.prop")" \
   "$(sed -n 's/^description=//p' "$D49/u8.prop")" "UTF-16：转回后描述与原文一致"
[ -f "$D49/module.prop.utf16.bak" ] && ok "UTF-16：原件留了备份" || ng "UTF-16：没留备份"
eq "$(sed -n 's/^version=//p' "$D49/module.prop")" \
   "$(sed -n 's/^version=//p' /mod/module.prop)" "UTF-16：修复后版本行未变"

# 正常文件不该被动：只读一次，内容和 mtime 都不变
cp "$D49/u8.prop" "$D49/plain.prop"
_b49=$(md5sum "$D49/plain.prop" | cut -d' ' -f1)
t49 sh -c '. /opt/qc/lib/qc.sh; sd_prop_get version' >/dev/null 2>&1
eq "$(md5sum "$D49/plain.prop" | cut -d' ' -f1)" "$_b49" "UTF-8 文件只读不写"
[ -f "$D49/plain.prop.utf16.bak" ] && ng "UTF-8 文件被误备份" || ok "UTF-8 文件没被误处理"
rm -rf "$D49"

# ---------------------------------------------------------------- T50 日志不带协议结论
# 面板 2.9.67 起取消协议显示；日志只留 type/vooc/tech 现场，不写判定结果。
for _f in /mod/lib/qc.sh /mod/src/qcmon.c; do
    grep -q 'proto=%s' "$_f" && ng "仍输出 proto 字段: $_f" || ok "不再输出 proto 字段: $(basename "$_f")"
done
grep -q 'log_msg("I", "proto"' /mod/src/qcmon.c \
    && ng "C 守护仍写 [proto] 事件" || ok "C 守护不再写 [proto] 事件"
D50=/data/adb/qc-t50
rm -rf "$D50"; mkdir -p "$D50/run"
line=$(env SD_DATA=$D50 SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_chg_line' 2>/dev/null)
case "$line" in
    *proto=*) ng "充电行仍带 proto: $line" ;;
    *)        ok "充电行不带 proto" ;;
esac
rm -rf "$D50"

# ---------------------------------------------------------------- T51 充电阶梯诊断
# 用户反馈「停用热管理并不能取消阶梯充电」：thermal off 实际只 setprop + stop horae，
# 与充电无关。之前的 status 写「热管理 已停用」，看起来像总开关，属于文案误导。
mkdir -p /sys/class/power_supply/battery /sys/class/oplus_chg/battery
printf '0\n'       >/sys/class/power_supply/battery/charge_control_limit
printf '3000000\n' >/sys/class/power_supply/battery/charge_control_limit_max
printf '1\n'       >/sys/class/power_supply/battery/thermal_charging
printf '7\n'       >/sys/class/oplus_chg/battery/cool_down
_t51=$(sh /opt/qc/action.sh tiers 2>&1)
has "$_t51" "charge_control_limit" "tiers：列出 thermal HAL 限流节点"
has "$_t51" "thermal_charging"     "tiers：列出温控限充开关"
has "$_t51" "cool_down"            "tiers：列出 oplus 降流档"
has "$_t51" "unlock on"            "tiers：指向 unlock 解除限流"
hasnt "$_t51" "一个都没找到"        "tiers：找到节点时不报空"

_t51=$(sh /opt/qc/action.sh status 2>&1)
has "$_t51" "阶梯解锁  关闭" "status：列出阶梯解锁状态"
hasnt "$_t51" "热管理    " "status：不再出现热管理行"

# ---------------------------------------------------------------- T52 充电阶梯解锁
# thermal off 已删除：它只停 horae，管的是性能/亮度，与充电无关。
# unlock 才是真正动 HAL 限流节点的开关，必须有原值备份。注意模块不按温度
# 撤销（下面两条用例守的就是这一点），热了也不会自己退。
B52=/sys/class/power_supply/battery
mkdir -p "$B52"
printf '38\n' >"$B52/temp"
printf '0\n'  >"$B52/charge_control_limit"
printf '1\n'  >"$B52/thermal_charging"
D52=/data/adb/qc-t52
rm -rf "$D52"; mkdir -p "$D52/run"
u52() { env SD_NO_DAEMON=1 SD_DATA=$D52 SD_MODDIR=/opt/qc sh /opt/qc/action.sh "$@" 2>&1; }
has "$(u52 status)" "阶梯解锁  关闭" "unlock：默认关闭"
hasnt "$(u52 help)" "thermal <on|off>" "help：thermal 命令已移除"

u52 unlock on >/dev/null 2>&1
eq "$(cat "$B52/thermal_charging")" "0" "unlock on：thermal_charging 写 0"
[ -f "$D52/run/unlock.orig" ] && ok "unlock on：原值已备份" || ng "unlock on：没备份原值"
has "$(u52 status)" "阶梯解锁  已开启" "unlock：status 显示已开启"

u52 unlock off >/dev/null 2>&1
eq "$(cat "$B52/thermal_charging")" "1" "unlock off：还原原值 1"
[ -f "$D52/run/unlock.orig" ] && ng "unlock off：备份文件没删" || ok "unlock off：备份文件已清"

# 3.1.0 起不按温度撤销：46℃ 也允许开，开着就一直压 0
printf '46\n' >"$B52/temp"
u52 unlock on >/dev/null 2>&1
eq "$(cat "$B52/thermal_charging")" "0" "unlock on：46℃ 同样生效"
eq "$(grep -c '^chg_unlock=1' "$D52/state.conf" 2>/dev/null)" "1" "unlock on：46℃ 也置状态位"

# HAL 写回来时，下一轮再压 0
printf '1\n' >"$B52/thermal_charging"
env SD_DATA=$D52 SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_unlock_tick' 2>/dev/null
eq "$(cat "$B52/thermal_charging")" "0" "HAL 写回 1：下一轮再压 0"
eq "$(grep -c '^chg_unlock=1' "$D52/state.conf" 2>/dev/null)" "1" "状态位仍是 1"
rm -rf "$D52"

# ---------------------------------------------------------------- T53 日志里要有功率
# 3.1.13 的 PLG110 日志是 log_level=1，[chg] 计 0 条 —— 用户说「10–20W」，
# 日志里连「在不在充」都没有。快照属于事件，1 级就该记。
D53=/tmp/qc53; rm -rf "$D53"; mkdir -p "$D53/bl/panel0-backlight"
printf '200\n' >"$D53/bl/panel0-backlight/actual_brightness"
t53() { env SD_DATA=$D53 SD_MODDIR=/opt/qc SD_NO_DAEMON=1 SD_BL="$D53/bl" SD_FB=/nonexistent \
        SD_CURR_NODES=/sys/class/power_supply/usb/current_max \
        FAKE_PLAT=sm8850 FAKE_SOCMFR=Qualcomm FAKE_HW=qcom "$@"; }

rm -rf /sys/class/oplus_chg
mkdir -p /sys/class/power_supply/battery /sys/class/power_supply/usb
printf 'Charging\n'  >/sys/class/power_supply/battery/status
printf '380\n'       >/sys/class/power_supply/battery/temp
printf '60\n'        >/sys/class/power_supply/battery/capacity
printf '4000000\n'   >/sys/class/power_supply/battery/current_now
printf '4219000\n'   >/sys/class/power_supply/battery/voltage_now
printf '8850000\n'   >/sys/class/power_supply/usb/voltage_now
printf '2000000\n'   >/sys/class/power_supply/usb/current_max
printf 'USB_DCP\n'   >/sys/class/power_supply/usb/type

printf 'temp_mode=off\nshell_temp=28\ntick=5\nlog_level=1\ndefrev=3\n' >"$D53/state.conf"
SD_DATA=$D53 SD_MODDIR=/opt/qc SD_BL="$D53/bl" SD_FB=/nonexistent \
    sh /opt/qc/service.sh --daemon >/tmp/t53.log 2>&1 &
D53P=$!
wait_grep "$D53/log.txt" '\[chg\]' 8 "1 级日志也有充电快照"
has "$(cat "$D53/log.txt" 2>/dev/null)" "vusb=" "快照里带 vusb（功率的输入）"
has "$(cat "$D53/log.txt" 2>/dev/null)" "ibat=" "快照里带 ibat"

# 两个主人共用一个变量时，「屏幕 判定」会每轮记一条（3.1.13 实测 77 条）
sleep 8
eq "$(grep -c '屏幕 判定' "$D53/log.txt")" "1" "屏幕 判定只记一次"
has "$(cat "$D53/log.txt" 2>/dev/null)" "代码指纹 service.sh=" "启动日志带代码指纹"
has "$(cat "$D53/log.txt" 2>/dev/null)" "lib/qc.sh=" "指纹带 lib/qc.sh"
kill -TERM "$D53P" 2>/dev/null; wait_dead "$D53P"

# ------------------------------------------------------- T53b 满电不算「本机不支持」
# 3.1.13 把 Full 也走同一条分支：插着线满电放一夜，日志被这条 W 占满，
# 而且这 78 条反被当成「当时在充电」的证据。
: >"$D53/log.txt"
printf 'Full\n' >/sys/class/power_supply/battery/status
t53 sh -c '. /opt/qc/lib/qc.sh; sd_state_set temp_mode charge; _sd_screen_on=1; sd_scr_tick' >/dev/null 2>&1
hasnt "$(cat "$D53/log.txt" 2>/dev/null)" "本机不支持" "满电：不刷「本机不支持」"

# 充电但确实没节点：状态变化记一条，后面同状态不再记
printf 'Charging\n' >/sys/class/power_supply/battery/status
: >"$D53/log.txt"
t53 sh -c '. /opt/qc/lib/qc.sh; sd_state_set temp_mode charge; _sd_screen_on=1
           sd_scr_tick; sd_scr_tick; sd_scr_tick' >/dev/null 2>&1
eq "$(grep -c '本机不支持' "$D53/log.txt")" "1" "三轮同状态只记一条"

# 一直不支持要留心跳：同一进程里把上次记录时刻往前推 30 分钟，下一轮必须再记
# （单次命令每次都是新进程，计数没有意义，所以两轮必须写在一个 sh -c 里）
: >"$D53/log.txt"
t53 sh -c '. /opt/qc/lib/qc.sh; sd_state_set temp_mode charge; _sd_screen_on=1
           sd_scr_tick; sd_scr_tick
           _sd_scr_fail_at=$(( $(date +%s) - 1801 )); sd_scr_tick' >/dev/null 2>&1
eq "$(grep -c '本机不支持' "$D53/log.txt")" "2" "两轮一条，满 30 分钟再记一条"

# env 行：存在/候选两个数都要对。3.1.13 写的是 1/0 —— ce 在 sd_curr_nodes
# 之前就算，拿到的是还没填的空候选表，第二位永远是 0。
: >"$D53/log.txt"
t53 sh /opt/qc/action.sh temp static 28 >/dev/null 2>&1
t53 sh -c '. /opt/qc/lib/qc.sh; sd_state_load; sd_dump_env' >/dev/null 2>&1
_cn=$(sed -n 's/.*charge-nodes=\([0-9][0-9]*\)\/\([0-9][0-9]*\).*/\1 \2/p' "$D53/log.txt" | head -1)
case "${_cn#* }" in
    ''|0) ng "env 候选数恒 0（cn/ce 顺序错）：$_cn" ;;
    *)    ok "env 报 存在/候选 = $_cn" ;;
esac
has "$(cat "$D53/log.txt" 2>/dev/null)" "charge nodes 命中=/sys/class/power_supply/usb/current_max" \
    "env 命中清单带全路径"

# cool_down 节点在、读不到：以前静默，日志里看不出「根本没在管」
# 用目录占位：root 无视权限位，但读目录一定失败，正好模拟「节点在、读不到」
mkdir -p /sys/class/oplus_chg/battery/cool_down
: >"$D53/log.txt"
t53 sh -c '. /opt/qc/lib/qc.sh; sd_state_load; sd_cool_tick; sd_cool_tick' >/dev/null 2>&1
has "$(cat "$D53/log.txt" 2>/dev/null)" "cool_down 节点存在但读不到" "读不到就记一条"
eq "$(grep -c '读不到' "$D53/log.txt")" "1" "同进程两轮只记一次"
rm -rf /sys/class/oplus_chg

# ---------------------------------------------------------------- T54 收掉并存的 qcmon
# C 包装过又刷回 shell 包、旧包残留、用户手跑过一次：run/ 下的 scr.orig / fcc.norm /
# unlock.orig 是共用的，两个守护会互相覆盖；≤3.1.12 的 qcmon 还会写 cool_down。
# 3.1.14 之前 preflight 只断言「收掉并存的 qcmon」这行文字在，行为没人测。
D54=/tmp/qc54; rm -rf "$D54" /tmp/qc54b; mkdir -p "$D54" /tmp/qc54b/bin
printf 'temp_mode=off\nlog_level=1\ntick=5\n' >"$D54/state.conf"
# 假 qcmon 不能用 exec：exec 会把 cmdline 换成被执行的命令，grep bin/qcmon 就落空了，
# 用例会「假绿」—— 代码没清掉进程，测试也看不见。
cat >/tmp/qc54b/bin/qcmon <<'EOS'
#!/bin/sh
while :; do sleep 1; done
EOS
chmod +x /tmp/qc54b/bin/qcmon
/tmp/qc54b/bin/qcmon &
F54=$!
sleep 0.3
# 清理分支只对非 C 通道生效；C 仓副本跑这套仿真时 module.prop 是 channel=c，
# 这里临时改成 shell，跑完原样写回。
_oc54=$(sed -n 's/^channel=//p' /opt/qc/module.prop 2>/dev/null | head -1)
sed -i 's/^channel=.*/channel=shell/' /opt/qc/module.prop 2>/dev/null
SD_DATA=$D54 SD_MODDIR=/opt/qc sh /opt/qc/service.sh --daemon >/tmp/t54.log 2>&1 &
D54P=$!
wait_grep "$D54/log.txt" '收掉并存的 qcmon' 8 "启动时收掉并存的 qcmon"
wait_dead "$F54" 3
kill -0 "$F54" 2>/dev/null && ng "并存的 qcmon 还活着(pid=$F54)" || ok "并存的 qcmon 已退出"
kill -TERM "$D54P" 2>/dev/null; wait_dead "$D54P"
sed -i "s/^channel=.*/channel=${_oc54:-shell}/" /opt/qc/module.prop 2>/dev/null

# ---------------------------------------------------------------- T55 旧守护让位
# 覆盖模块文件不会重启已经起来的进程。3.1.14 的 PLG110 现场就是「装的 3.1.14、
# 跑的是 3.1.11」：boot 段看到 cmdline 里有 service.sh 就跳过，修了三个版本的东西
# 一条没生效，用户对着旧行为报了半个月的「功率上不去」。
D55=/data/adb/qc-g55; rm -rf "$D55"; mkdir -p "$D55"
printf 'temp_mode=off\nlog_level=1\ntick=5\ndefrev=3\n' >"$D55/state.conf"
SD_DATA=$D55 SD_MODDIR=/opt/qc sh /opt/qc/service.sh --daemon >/tmp/t55a.log 2>&1 &
P55=$!
_i=0; while [ ! -s "$D55/run/daemon.pid" ] && [ "$_i" -lt 60 ]; do sleep 0.1; _i=$((_i + 1)); done
[ -s "$D55/run/daemon.ver" ] && ok "守护启动时写下 daemon.ver" || ng "没有 daemon.ver（无法判断跑的是不是这份）"
# pid 文件在 wait_boot 之前就写了，指纹行在之后 —— 要等，不能立刻断言
wait_grep "$D55/log.txt" "代码指纹 service.sh=" 10 "守护启动日志带指纹"

# 指纹一致时不能误杀：boot 段重跑一遍，旧守护必须继续活着
# （boot 段的 sd_dump_env 才是「包是哪份」的那条，也是旧版缺失的那条）
SD_DATA=$D55 SD_MODDIR=/opt/qc sh /opt/qc/service.sh >/tmp/t55b.log 2>&1
sleep 0.3
wait_grep "$D55/log.txt" 'env\] 代码指纹' 5 "boot 段的 env 里也有指纹"
kill -0 "$P55" 2>/dev/null && ok "指纹一致时不动守护" || ng "指纹一致却把守护杀了"
hasnt "$(cat "$D55/log.txt" 2>/dev/null)" "跑的不是磁盘上这份代码" "一致时不报换人"

# 没有 daemon.ver = 那份守护是 3.1.14 或更早起的，按旧代码处理：换掉、重新拉起
rm -f "$D55/run/daemon.ver"
SD_DATA=$D55 SD_MODDIR=/opt/qc sh /opt/qc/service.sh >/tmp/t55c.log 2>&1
wait_dead "$P55" 6
kill -0 "$P55" 2>/dev/null && ng "旧守护没让位(pid=$P55)" || ok "旧守护已让位"
has "$(cat "$D55/log.txt" 2>/dev/null)" "跑的不是磁盘上这份代码" "日志写明换人的理由"
_new55=$(cat "$D55/run/daemon.pid" 2>/dev/null)
if [ -n "$_new55" ] && [ "$_new55" != "$P55" ]; then
    ok "已拉起新守护(pid=$_new55)"
else
    ng "旧守护走了，新的没起来(pid=${_new55:-空})"
fi
[ -s "$D55/run/daemon.ver" ] && ok "新守护重新写下 daemon.ver" || ng "新守护没写 daemon.ver"
[ -n "$_new55" ] && { kill -TERM "$_new55" 2>/dev/null; wait_dead "$_new55"; }

# ---------------------------------------------------------------- T56 平台认对后候选表重算
# _sd_curr_prepare 只填一次，第一次填的时候 plat 若还是 other，MTK 那 5 个候选
# 就永久缺失 —— 8 次重试看着在，实际被缓存让成了空转。
# 生产路径就是「连续两次 _sd_curr_prepare」，中间没有任何显式 sd_plat_resolve。
# 3.1.15 的版本写的是 `sd_plat_resolve; _sd_curr_prepare` —— 那是测试里才有的
# 序列，测的是实现不是行为，所以它绿着、线上却空转。
_pl56=$(SD_DATA=/tmp/qc56 SD_MODDIR=/opt/qc sh -c '
getprop() { case "$1" in *) echo "" ;; esac; }
. /opt/qc/lib/qc.sh
_sd_curr_prepare
a=$(printf "%s" "$_sd_curr_nodes" | wc -w | tr -d " ")
getprop() { case "$1" in ro.soc.manufacturer) echo MediaTek ;; ro.board.platform) echo mt6993 ;; ro.hardware) echo mt6993 ;; *) echo "" ;; esac; }
_sd_curr_prepare
b=$(printf "%s" "$_sd_curr_nodes" | wc -w | tr -d " ")
printf "%s %s" "$a" "$b"' 2>/dev/null)
eq "${_pl56% *}" "17" "首轮 plat=other 时先按 17 个建表（含 bcc 系）"
eq "${_pl56#* }" "22" "平台从 other 认成 MTK 后候选表重算（17 → 22）"

# ---------------------------------------------------------------- T57 env 覆盖层状态
# 一加 15 那次「完全不生效」，只能靠「有没有那句未生效」反推 —— 因为 env 里没有
# 可对照的数字。这四个字段就是给现场用的。
rm -rf /tmp/qc57; mkdir -p /tmp/qc57
printf 'log_level=2\n' >/tmp/qc57/state.conf
SD_DATA=/tmp/qc57 SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_state_load; sd_dump_env' >/dev/null 2>&1
has "$(cat /tmp/qc57/log.txt 2>/dev/null)" "overrides=" "env 输出覆盖层状态（overrides/mounts/alive）"

# ---------------------------------------------------------------- T58 post-fs-data 判活三分支
# 3.1.16 的卖点是「post-fs-data 没跑完要看得见、要兜住」，但这条路径当时只有
# preflight 的字符串检查，没有一条用例真把 phase.pfs 摆成各阶段跑一遍。于是
# safe-mode 被 service 当成 stuck 重建 —— 安全模式刚跳过挂载，又被原样挂回去。
_v58=$(mktemp -d)
mkdir -p /vendor/etc 2>/dev/null
printf '<Thermal>\n\t<Enable>1</Enable>\n</Thermal>\n' >/vendor/etc/sys_thermal_config.xml
p58() {  # $1=SD_DATA 目录  $2=phase.pfs 内容
    mkdir -p "$1/run"
    printf '%s\n' "$2" >"$1/phase.pfs"
}
_ts58=$(date +%s)

# done 但产物为 0：3.2.3 在这里信了 phase=done，覆盖层空着也当没事，
# 于是每次开机 0 挂载、只能手点「重挂」。phase=done 只说明脚本跑到最后，
# 不代表真生成了东西 —— 产物为 0 就必须补建。
rm -rf /opt/qc/files
p58 "$_v58/a" "at=$_ts58 pid=1 step=done moddir=/opt/qc cwd=/ argv0=post-fs-data.sh"
SD_DATA="$_v58/a" SD_MODDIR=/opt/qc sh /opt/qc/service.sh >/dev/null 2>&1
_a58=$(cat "$_v58/a/log.txt" 2>/dev/null)
hasnt "$_a58" "post-fs-data 未完成" "phase=done：不报未完成"
has "$_a58" "覆盖层产物为 0" "phase=done 但产物 0：仍然重建"
[ -n "$(ls -A /opt/qc/files 2>/dev/null)" ] && ok "phase=done 但产物 0：覆盖层已补建" || ng "phase=done 但产物 0：覆盖层仍为空"

# build：告警要写明停在哪一步，并且真的把覆盖层重建出来
rm -rf /opt/qc/files
p58 "$_v58/b" "at=$_ts58 pid=1 step=build moddir=/opt/qc cwd=/ argv0=post-fs-data.sh"
SD_DATA="$_v58/b" SD_MODDIR=/opt/qc sh /opt/qc/service.sh >/dev/null 2>&1
_b58=$(cat "$_v58/b/log.txt" 2>/dev/null)
has "$_b58" "post-fs-data 未完成（停在 build）" "phase=build：告警写明停在哪一步"
has "$_b58" "走重建 + 补挂兜底" "phase=build：走重建兜底"
[ -n "$(ls -A /opt/qc/files 2>/dev/null)" ] && ok "phase=build：覆盖层确实重建出文件" || ng "phase=build：覆盖层仍为空"

# safe-mode：这是 post-fs-data 的结论，不是故障，不能被「兜底」推翻
rm -rf /opt/qc/files
p58 "$_v58/c" "at=$_ts58 pid=1 step=safe-mode moddir=/opt/qc cwd=/ argv0=post-fs-data.sh"
SD_DATA="$_v58/c" SD_MODDIR=/opt/qc sh /opt/qc/service.sh >/dev/null 2>&1
_c58=$(cat "$_v58/c/log.txt" 2>/dev/null)
has "$_c58" "按安全模式跳过挂载" "phase=safe-mode：识别为安全模式"
hasnt "$_c58" "走重建" "phase=safe-mode：不重建"
[ -z "$(ls -A /opt/qc/files 2>/dev/null)" ] && ok "phase=safe-mode：覆盖层保持不生成" || ng "phase=safe-mode：覆盖层被重建了"

# 残留锁只清一次、且要进日志（以前第一次 echo 到 stderr 就把锁删了，
# 第二次 sd_info 的条件永远不成立，日志里看不到这一笔）
_d58="$_v58/d"
mkdir -p "$_d58/run/daemon.lock"
printf '999999\n' >"$_d58/run/daemon.pid"
printf 'overrides_off=1\n' >"$_d58/state.conf"
SD_MODDIR=/opt/qc SD_DATA="$_d58" sh /opt/qc/post-fs-data.sh >/dev/null 2>&1
has "$(cat "$_d58/log.txt" 2>/dev/null)" "清理上一轮残留的守护锁" "残留锁清理进日志"
pkill -f 'service[.]sh --daemon' 2>/dev/null
sleep 1

# ---------------------------------------------------------------- T59 3.2.0 重构的四个契约
# 钉住这次重构改掉的东西：日志不再静默丢弃、开机判据用单调时钟、
# 覆盖层判活分三态、reset 留开机标记。任何一项回退，用户侧就会重现
# 「日志里什么都没有」「重启后不重建」「只挂上一半却显示已生效」。
_up59=$(cut -d. -f1 /proc/uptime 2>/dev/null)
case "$_up59" in ''|*[!0-9]*) _up59=100 ;; esac
_v59=/data/adb/qc-t59

# (1) 级别未就绪时写的行，读完 state 后必须补写进去
rm -rf "$_v59"; mkdir -p "$_v59/a"
SD_DATA="$_v59/a" SD_MODDIR=/opt/qc sh -c '
    . /opt/qc/lib/qc.sh
    sd_info boot "load 之前的一条"
    sd_warn boot "load 之前的另一条"
    sd_state_load
    sd_info boot "load 之后的一条"' >/dev/null 2>&1
_l59=$(cat "$_v59/a/log.txt" 2>/dev/null)
has "$_l59" "load 之前的一条" "日志：load 之前的 I 级不丢"
has "$_l59" "load 之前的另一条" "日志：load 之前的 W 级不丢"
has "$_l59" "load 之后的一条" "日志：load 之后正常写"

# (2) 级别 0 时 I 级仍然不能落盘（补写不能把关闭状态也写出来）
rm -rf "$_v59/b"; mkdir -p "$_v59/b"
printf 'log_level=0\n' >"$_v59/b/state.conf"
SD_DATA="$_v59/b" SD_MODDIR=/opt/qc sh -c '
    . /opt/qc/lib/qc.sh
    sd_info boot "级别 0 的 I 级"
    sd_state_load
    sd_info boot "load 之后的 I 级"' >/dev/null 2>&1
hasnt "$(cat "$_v59/b/log.txt" 2>/dev/null)" "级别 0 的 I 级" "日志：级别 0 不补写 I 级"

# (3) 开机判据：up 大于当前 uptime = 重启过，不能当本次
printf 'up=%s at=1 pid=1 step=done\n' "$((_up59 + 5000))" >"$_v59/c.bad"
SD_DATA="$_v59" SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; qc_phase_fresh "$SD_DATA/c.bad"' \
    && ng "判据：uptime 倒退仍当本次开机" || ok "判据：uptime 倒退判为上次开机"
printf 'up=%s at=1 pid=1 step=done\n' "$((_up59 - 5))" >"$_v59/c.ok"
SD_DATA="$_v59" SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; qc_phase_fresh "$SD_DATA/c.ok"' \
    && ok "判据：本次开机认得出" || ng "判据：本次开机被当成上次"

# (4) 覆盖层三态：3 条只挂上 2 条要报 partial，不能报 yes
rm -rf "$_v59/d"; mkdir -p "$_v59/d"
printf '/proc\n/dev\n/qc-no-such-target\n' >"$_v59/d/mounts.list"
eq "$(SD_DATA="$_v59/d" SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; qc_overrides_state')" \
   "partial" "判活：部分挂载报 partial"
printf '/proc\n/dev\n' >"$_v59/d/mounts.list"
eq "$(SD_DATA="$_v59/d" SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; qc_overrides_state')" \
   "yes" "判活：全部挂上报 yes"

# (5) sd_log_reset 要留下本次开机标记
rm -rf "$_v59/e"; mkdir -p "$_v59/e"
SD_DATA="$_v59/e" SD_MODDIR=/opt/qc sh -c '. /opt/qc/lib/qc.sh; sd_log_reset' >/dev/null 2>&1
[ -f "$_v59/e/log.up" ] && ok "日志：reset 写下 log.up 标记" || ng "日志：没有 log.up 标记"
rm -rf "$_v59"

# ---------------------------------------------------------------- T60 壳温链路
# 5-10W 的根因链：ColorOS 按壳温（shell_front/frame/back 拟合）分级下发
# cool_down，壳温 36℃ 就进第 6 档。这一组把「压壳温 -> 回读确认 -> 归因」
# 三步钉死，任何一步回退都会立刻红。
echo
echo "===== T60 壳温：三路径 + 回读 + 归因 ====="
_v60=$(mktemp -d)
for _x in front back frame; do
    mkdir -p "$_v60/z/shell_$_x"
    printf 'shell_%s\n' "$_x" >"$_v60/z/shell_$_x/type"
    printf '38000\n' >"$_v60/z/shell_$_x/temp"
    : >"$_v60/z/shell_$_x/emul_temp"
done

# (1) 格式自适应：从 /proc/shell-temp 原文反推，不硬编码
printf 'shell_back:38000\nshell_front:37000\n' >"$_v60/st"
eq "$(V60="$_v60" SD_MODDIR=/opt/qc SD_DATA="$_v60/d" SD_ZONE_GLOB="$_v60/z/*" SD_SHELL_TEMP="$_v60/st" sh -c '. /opt/qc/lib/qc.sh; sd_zone_scan; sd_shell_fmt_detect; printf %s "$_sd_sh_fmt"')" \
   "name" "壳温格式：shell_back:38000 认成 name"

# (2) 写进 emul_temp 但 temp 没变 -> 必须报 no_effect，不能报生效
O=$(V60="$_v60" SD_MODDIR=/opt/qc SD_DATA="$_v60/d" SD_ZONE_GLOB="$_v60/z/*" SD_SHELL_TEMP="$_v60/st" sh -c '
. /opt/qc/lib/qc.sh
sd_zone_scan
sd_shell_apply 30 >/dev/null 2>&1
echo "ok=$_sd_sh_ok why=$_sd_sh_why emul=$(cat "$V60/z/shell_front/emul_temp" 2>/dev/null) proc=$(tail -1 "$SD_SHELL_TEMP" 2>/dev/null)"' 2>/dev/null)
case "$O" in
    *"ok=0 why=no_effect emul=30000"*) ok "回读不符报 no_effect（写到 emul_temp 不算生效）" ;;
    *) ng "回读判定错：$O" ;;
esac
case "$O" in
    *"proc=shell_back:30000"*) ok "壳温按 name 格式写回 shell-temp" ;;
    *) ng "shell-temp 写回格式错：$O" ;;
esac

# (3) temp 跟着变 -> 报生效
for _x in front back frame; do printf '30000\n' >"$_v60/z/shell_$_x/temp"; done
O=$(V60="$_v60" SD_MODDIR=/opt/qc SD_DATA="$_v60/d" SD_ZONE_GLOB="$_v60/z/*" SD_SHELL_TEMP="$_v60/st" sh -c '
. /opt/qc/lib/qc.sh; sd_zone_scan; sd_shell_apply 30 >/dev/null 2>&1; echo "ok=$_sd_sh_ok why=$_sd_sh_why"' 2>/dev/null)
case "$O" in *"ok=1"*) ok "回读一致报生效" ;; *) ng "压住了却报没生效：$O" ;; esac

# (4) 归因四态 + 未开伪装
O=$(V60="$_v60" SD_MODDIR=/opt/qc SD_DATA="$_v60/d" SD_ZONE_GLOB="$_v60/z/*" SD_SHELL_TEMP="$_v60/st" sh -c '
. /opt/qc/lib/qc.sh
sd_state_set temp_mode static; sd_state_load
sd_shell_apply 30 >/dev/null 2>&1
sd_pwr_cause 6; printf "c6=%s " "$_sd_pwr_cause"
sd_pwr_cause 1; printf "c1=%s " "$_sd_pwr_cause"
sd_pwr_cause 0; printf "c0=%s" "$_sd_pwr_cause"' 2>/dev/null)
case "$O" in
    *"c6=thermal"*)  ok "归因：壳温压住仍降流 = thermal" ;;
    *) ng "归因 thermal 错：$O" ;;
esac
case "$O" in
    *"c1=low_power"*) ok "归因：cool_down=1 = 仅 10W 开关" ;;
    *) ng "归因 low_power 错：$O" ;;
esac
case "$O" in
    *"c0=ok"*) ok "归因：cool_down=0 = 没被降流" ;;
    *) ng "归因 ok 错：$O" ;;
esac

# (5) 壳温没压住 + 有降流 -> spoof_failed（这是 5-10W 最常见的一支）
for _x in front back frame; do printf '39000\n' >"$_v60/z/shell_$_x/temp"; done
eq "$(V60="$_v60" SD_MODDIR=/opt/qc SD_DATA="$_v60/d" SD_ZONE_GLOB="$_v60/z/*" SD_SHELL_TEMP="$_v60/st" sh -c '. /opt/qc/lib/qc.sh; sd_zone_scan; sd_shell_apply 30 >/dev/null 2>&1; sd_pwr_cause 6; printf %s "$_sd_pwr_cause"')" \
   "spoof_failed" "归因：壳温没压住 = spoof_failed"

# (6) 伪装关闭时归因为 spoof_off，不误报
eq "$(V60="$_v60" SD_MODDIR=/opt/qc SD_DATA="$_v60/e" SD_ZONE_GLOB="$_v60/z/*" sh -c '. /opt/qc/lib/qc.sh; sd_state_set temp_mode off; sd_state_load; sd_pwr_cause 6; printf %s "$_sd_pwr_cause"')" \
   "spoof_off" "归因：伪装关闭 = spoof_off"

# (7) 连字符命名（shell-back）也要认：真机和测试构造都出现过两种写法
mkdir -p "$_v60/z2/x"
printf 'shell-back\n' >"$_v60/z2/x/type"
printf '38000\n' >"$_v60/z2/x/temp"
eq "$(SD_MODDIR=/opt/qc SD_DATA="$_v60/d2" SD_ZONE_GLOB="$_v60/z2/*" sh -c '. /opt/qc/lib/qc.sh; sd_zone_scan; sd_shell_scan; printf %s "$_sd_sh_n"')" \
   "1" "壳温：shell-back 连字符也认得出"
rm -rf "$_v60"

# ---------------------------------------------------------------- T61 ColorOS 节点与电池温区
# PMS110（一加 15）实测：10 个候选一个都不在，fcc 判成 none，亮屏快充整条放弃；
# 同时 charge 模式只压壳温，cool_down 仍随电池温度从 0 升到 7。
# 这一组把「节点名要对上」「单位不能猜错」「电池温区也要压」「真高温要撤手」钉死。
echo
echo "===== T61 ColorOS 节点名 + 电池温区 ====="
_v61=$(mktemp -d)
mkdir -p "$_v61/z/batt" "$_v61/oc" "$_v61/ps/battery"
printf 'batt\n' >"$_v61/z/batt/type"
printf '40000\n' >"$_v61/z/batt/temp"
: >"$_v61/z/batt/emul_temp"
printf '3000\n' >"$_v61/oc/bcc_current"
printf '360\n' >"$_v61/ps/battery/temp"

# (1) 只有 bcc_current 时也要认出来（AOSP 的 constant_charge_current* 不存在）
eq "$(SD_MODDIR=/opt/qc SD_DATA="$_v61/d" SD_OPLUS_CHG="$_v61/oc" SD_PS="$_v61/ps" \
      sh -c '. /opt/qc/lib/qc.sh; sd_scr_fcc_node && printf %s "$_sd_sf"' 2>/dev/null)" \
   "$_v61/oc/bcc_current" "bcc_current 被选作 FCC 节点"

# (2) bcc 系是 mA，不能按 µA 放大 1000 倍
eq "$(SD_MODDIR=/opt/qc SD_DATA="$_v61/d" \
      sh -c '. /opt/qc/lib/qc.sh; _sd_curr_unit /sys/class/power_supply/battery/bcc_current 3000; printf %s "$_sd_unit"' 2>/dev/null)" \
   "ma" "bcc_current 单位判为 mA"

# (3) 36℃ 压到 34℃：写进电池温区，并标记已压
O=$(SD_MODDIR=/opt/qc SD_DATA="$_v61/d" SD_ZONE_GLOB="$_v61/z/*" SD_PS="$_v61/ps" \
    SD_SPOOF_DIR="$_v61/sp" sh -c '
. /opt/qc/lib/qc.sh
sd_state_set shell_temp 35 >/dev/null 2>&1; sd_state_load
sd_charge_batt_spoof
printf "on=%s last=%s v=%s" "${_sd_batt_sp_on:-0}" "${_sd_batt_sp_last:-?}" "$(cat "$1/sp/batt.temp" 2>/dev/null)"' _ "$_v61" 2>/dev/null)
case "$O" in
    "on=1 last=34 v=34000") ok "电池温区：36℃ → 34℃（上限不超 shell_temp）" ;;
    *) ng "电池温区伪装没生效：$O" ;;
esac

# (4) 真值 43℃ ≥ 熔断线：必须撤手，不能继续压
printf '430\n' >"$_v61/ps/battery/temp"
O=$(SD_MODDIR=/opt/qc SD_DATA="$_v61/d" SD_ZONE_GLOB="$_v61/z/*" SD_PS="$_v61/ps" \
    SD_SPOOF_DIR="$_v61/sp" sh -c '
. /opt/qc/lib/qc.sh
sd_state_set shell_temp 30 >/dev/null 2>&1; sd_state_load
sd_charge_batt_spoof >/dev/null 2>&1
sd_charge_batt_spoof
printf "on=%s emul=%s" "${_sd_batt_sp_on:-0}" "$(cat "$1/z/batt/emul_temp" 2>/dev/null)"' _ "$_v61" 2>/dev/null)
case "$O" in
    "on=0 emul="*) ok "电池真值 43℃ 时撤销伪装" ;;
    *) ng "高温没撤手：$O" ;;
esac

# (5) 本来就比目标凉：不许往上写（那等于加热）
printf '300\n' >"$_v61/ps/battery/temp"
O=$(SD_MODDIR=/opt/qc SD_DATA="$_v61/d2" SD_ZONE_GLOB="$_v61/z/*" SD_PS="$_v61/ps" \
    SD_SPOOF_DIR="$_v61/sp" sh -c '
. /opt/qc/lib/qc.sh
sd_charge_batt_spoof
printf "on=%s emul=%s" "${_sd_batt_sp_on:-0}" "$(cat "$1/z/batt/emul_temp" 2>/dev/null)"' _ "$_v61" 2>/dev/null)
case "$O" in
    "on=0 emul="*) ok "电池温度低于目标时不写入" ;;
    *) ng "低温时误写：$O" ;;
esac

# (6) fcc 判 none 时，[env] 要能看出「找过哪些、谁可写」
printf '40000\n' >"$_v61/z/batt/temp"
R=$(SD_MODDIR=/opt/qc SD_DATA="$_v61/d3" SD_OPLUS_CHG="$_v61/oc" SD_PS="$_v61/ps" \
    sh -c '. /opt/qc/lib/qc.sh; sd_curr_report' 2>/dev/null)
case "$R" in
    *bcc_currentw*) ok "候选清单标出可写节点（bcc_current w）" ;;
    *) ng "候选清单没标出 bcc_current：$R" ;;
esac
rm -rf "$_v61"


if [ "$FAIL" -gt 0 ]; then
    printf '\n===== 失败清单 =====\n%s' "$FAILED"
fi
echo "===== 结果: PASS=$PASS FAIL=$FAIL 用时=$(( $(date +%s) - T0 ))s ====="
[ "$FAIL" -eq 0 ]
