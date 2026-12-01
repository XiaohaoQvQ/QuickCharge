#!/bin/sh
# Quick Charge TDD 入口：把「发版前一次性全量」拆成红-绿-重构的快循环。
#
# 用法：
#   sh tests/tdd.sh new <名字>      生成一个先红的用例骨架（tests/cases/<名字>.sh）
#   sh tests/tdd.sh red <用例>      确认它现在确实失败（红）
#   sh tests/tdd.sh green <用例>    实现后确认它通过（绿）
#   sh tests/tdd.sh quick           3 秒门禁：语法 + 单测 + 三个回归
#   sh tests/tdd.sh affected [base] 只跑改动涉及的套件（默认 HEAD）
#   sh tests/tdd.sh watch [用例]    文件一变就重跑（Ctrl-C 退出）
#   sh tests/tdd.sh list            列出套件与用例
#   sh tests/tdd.sh full            发版门禁：quick + sim + preflight --full
#
# 设计约束：测试运行在 Android 的 mksh 与开发机的 dash 上，只用 POSIX sh；
# 不引入 pytest/bats，避免模块仓库多一层运行时依赖。
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
CMD=${1:-help}
[ $# -gt 0 ] && shift

# 快层套件。顺序按「越便宜越先跑」，第一条红了就停，别让后面的噪声盖住它。
UNITS="chg-unit cool-unit state-unit mount-unit zone-rank ufcs-unit"
REGRESS="regress-3.2.3 regress-3.2.4 regress-3.2.5"

say() { printf '%s\n' "$*"; }
hr()  { printf '%s\n' "------------------------------------------------------------"; }

# 跑一个套件，输出只在失败时展开。返回 0/1，条数写进 _n。
_n=0
run_suite() {
    local s=$1 out rc
    out=$(mktemp /tmp/qc-tdd.XXXXXX) || return 1
    sh "tests/$s.sh" >"$out" 2>&1
    rc=$?
    _n=$(sed -n -e 's/.*通过 \([0-9][0-9]*\)，失败.*/\1/p' \
                -e 's/.*== \([0-9][0-9]*\) 通过.*/\1/p' "$out" | tail -1)
    case "$_n" in ''|*[!0-9]*) _n=0 ;; esac
    if [ "$rc" -eq 0 ]; then
        printf '  ok   %-14s %s 条\n' "$s" "$_n"
        rm -f "$out"
        return 0
    fi
    printf '  FAIL %-14s 退出码 %s\n' "$s" "$rc"
    sed -n '/FAIL\|RED\|错误\|Error/p' "$out" | head -12 | sed 's/^/       /'
    say "       （完整输出：$out）"
    return 1
}

syntax_check() {
    local f n=0 bad=0
    # sim 里的 fixture 会故意写坏脚本，排除；只查真正会被执行的入口与库。
    for f in $(find lib tests -name '*.sh' -not -path 'tests/sim/*' 2>/dev/null) \
             action.sh service.sh post-fs-data.sh customize.sh uninstall.sh; do
        [ -f "$f" ] || continue
        n=$((n + 1))
        sh -n "$f" 2>/dev/null || { bad=$((bad + 1)); printf '  FAIL 语法 %s\n' "$f"; }
    done
    [ "$bad" -eq 0 ] && printf '  ok   语法 %s 个脚本\n' "$n"
    return $bad
}

cmd_quick() {
    local t0 t1 fail=0
    t0=$(date +%s)
    say "[1/3] 语法"
    syntax_check || fail=1
    [ "$fail" -eq 0 ] || { say "快层中止：语法错误"; return 1; }

    say "[2/3] 单元"
    for u in $UNITS; do run_suite "$u" || { fail=1; break; }; done
    [ "$fail" -eq 0 ] || { say "快层中止：单测红"; return 1; }

    say "[3/3] 回归"
    for r in $REGRESS; do run_suite "$r" || { fail=1; break; }; done

    t1=$(date +%s)
    hr
    if [ "$fail" -eq 0 ]; then
        printf '快层全绿（%ss）。改动涉及 sim/c-test 时再跑 `sh tests/tdd.sh full`。\n' "$((t1 - t0))"
    else
        printf '快层有红（%ss），先修再往下走。\n' "$((t1 - t0))"
    fi
    return "$fail"
}

# 改动 → 套件。宁可多跑，不可漏跑；拿不准就回落到 quick。
cmd_affected() {
    local base=${1:-HEAD} files s hit="" rc=0 sim=0 ctest=0
    files=$( { git diff --name-only "$base" 2>/dev/null
               git diff --name-only --cached 2>/dev/null
               git ls-files --others --exclude-standard 2>/dev/null; } | sort -u)
    [ -n "$files" ] || { say "没有改动，跑 quick 兜底。"; cmd_quick; return $?; }

    say "改动文件："
    printf '%s\n' "$files" | sed 's/^/  /'

    add() { case " $hit " in *" $1 "*) ;; *) hit="$hit $1" ;; esac; }

    for s in $files; do
        case "$s" in
            lib/cfg/mount.sh)
                add mount-unit; add regress-3.2.3; add regress-3.2.4; add regress-3.2.5 ;;
            lib/cfg/transform.sh)
                add regress-3.2.3; add regress-3.2.4 ;;
            lib/core/state.sh)  add state-unit ;;
            lib/core/*)         add mount-unit; add state-unit ;;
            lib/feat/charge.sh) add chg-unit ;;
            lib/feat/scr.sh|lib/feat/hz.sh) add chg-unit ;;
            lib/feat/ufcs.sh)   add ufcs-unit ;;
            lib/thermal/*)      add cool-unit; add zone-rank ;;
            lib/plat/*)         add zone-rank; add cool-unit; add ufcs-unit ;;
            lib/ui/report.sh)   add regress-3.2.4; add regress-3.2.5 ;;
            service.sh|post-fs-data.sh|action.sh)
                add regress-3.2.3; add regress-3.2.4; add regress-3.2.5 ;;
            src/qcmon.c)        ctest=1 ;;
            webroot/index.html|customize.sh|module.prop|update.json) rc=1 ;;
            tests/sim/*)        sim=1 ;;
            tests/*)            add mount-unit; add state-unit; add regress-3.2.4; add regress-3.2.5 ;;
            *)                  rc=1 ;;
        esac
    done
    # 任何一处「拿不准」都回落到 quick，避免映射表漏项造成假绿。
    if [ "$rc" = 1 ] && [ -z "$hit" ]; then
        say "改动不在映射表里，跑 quick 兜底。"
        cmd_quick; return $?
    fi
    [ -n "$hit" ] || { say "只改了文档/打包文件，没有可跑的套件。发版前跑 full。"; return 0; }

    say "选中套件：$hit"
    hr
    for s in $hit; do run_suite "$s" || return 1; done
    [ "$sim" = 1 ] && say "提示：改了 sim 本身，接着跑 `sh tests/tdd.sh full`。"
    [ "$ctest" = 1 ] && say "提示：改了 C 源码，接着跑 `sh tests/c-test.sh`（或 full）。"
    return 0
}

resolve_case() {
    local n=$1 p
    for p in "tests/cases/$n.sh" "tests/$n.sh" "$n"; do
        [ -f "$p" ] && { printf '%s' "$p"; return 0; }
    done
    return 1
}

cmd_red() {
    local n=${1:-} p rc
    [ -n "$n" ] || { say "用法：sh tests/tdd.sh red <用例>"; return 2; }
    p=$(resolve_case "$n") || { say "找不到用例：$n"; return 2; }
    say "RED 检查：$p"
    hr
    TDD_FILTER=${TDD_FILTER:-} sh "$p"
    rc=$?
    hr
    case "$rc" in
        0) say "这个用例已经是绿的 —— TDD 的第一步应该是红：先把断言写成当前实现过不了的样子。"; return 1 ;;
        2) say "过滤条件没命中任何断言，不能算红。"; return 2 ;;
        *) say "RED 确认：用例按预期失败。现在去实现，然后跑 green。"; return 0 ;;
    esac
}

cmd_green() {
    local n=${1:-} p rc
    [ -n "$n" ] || { say "用法：sh tests/tdd.sh green <用例>"; return 2; }
    p=$(resolve_case "$n") || { say "找不到用例：$n"; return 2; }
    say "GREEN 检查：$p"
    hr
    TDD_FILTER=${TDD_FILTER:-} sh "$p"
    rc=$?
    hr
    if [ "$rc" -eq 0 ]; then
        say "GREEN：用例通过。下一轮重构后记得跑 quick 防回退。"; return 0
    fi
    say "还是红的（rc=$rc）。先让这一条过，再写第二条断言。"
    return 1
}

cmd_new() {
    local n=${1:-} p
    [ -n "$n" ] || { say "用法：sh tests/tdd.sh new <名字>"; return 2; }
    case "$n" in */*|*' '*) say "名字不要带路径或空格"; return 2 ;; esac
    p="tests/cases/$n.sh"
    [ -e "$p" ] && { say "已存在：$p"; return 1; }
    mkdir -p tests/cases
    cat >"$p" <<'EOF'
#!/bin/sh
# TDD 用例：@NAME@
#
# 第一次提交只写断言，跑 `sh tests/tdd.sh red @NAME@` 应当是红的。
# 实现完再跑 green；红了不要改断言去迁就实现，先想清楚哪边错了。
set -u
. "$(dirname "$0")/../lib/case.sh"

t_case "@NAME@"
t_red "把这一行换成真实断言：t_eq / t_has / t_hasnt / t_rc"

# 例：
# t_eq "产物为 0 时返回 2" 2 $?
# t_has "日志点名重建" "重建覆盖层" "$(cat "$LOG")"

t_done
EOF
    sed -i "s/@NAME@/$n/g" "$p"

    chmod 755 "$p"
    say "已生成 $p"
    say "下一步：把 t_red 换成断言，跑 red 确认它是红的。"
}

cmd_watch() {
    local target=${1:-} sig old=""
    say "监视 lib/ tests/ *.sh webroot/index.html src/qcmon.c；改一下就重跑。Ctrl-C 退出。"
    while :; do
        sig=$(find lib tests -type f 2>/dev/null | sort | xargs ls -l 2>/dev/null | md5sum)
        if [ "$sig" != "$old" ]; then
            old=$sig
            hr
            date '+%H:%M:%S 检测到改动'
            if [ -n "$target" ]; then cmd_green "$target"; else cmd_quick; fi
        fi
        sleep 2
    done
}

cmd_list() {
    say "单元/回归套件："
    for s in $UNITS $REGRESS; do printf '  %s\n' "$s"; done
    say "TDD 用例（tests/cases/）："
    if [ -d tests/cases ]; then
        local any=0
        for f in tests/cases/*.sh; do [ -f "$f" ] || continue; any=1; printf '  %s\n' "${f##*/}"; done
        [ "$any" = 1 ] || say "  （还没有，用 tdd.sh new <名字> 生成）"
    else
        say "  （还没有，用 tdd.sh new <名字> 生成）"
    fi
}

cmd_full() {
    local t0 t1
    t0=$(date +%s)
    cmd_quick || return 1
    hr
    say "[4/5] 仿真（约 2 分钟）"
    if sh tests/sim/run.sh >/tmp/qc-sim.log 2>&1; then
        grep -o 'PASS=[0-9]* FAIL=[0-9]*' /tmp/qc-sim.log | tail -1 | sed 's/^/  ok   仿真 /'
    else
        say "  FAIL 仿真（/tmp/qc-sim.log）"; tail -20 /tmp/qc-sim.log; return 1
    fi
    hr
    say "[5/5] 发版预检（含 c-test）"
    if sh tests/preflight.sh --full --self >/tmp/qc-preflight.log 2>&1; then
        tail -1 /tmp/qc-preflight.log | sed 's/^/  /'
    else
        grep -E 'FAIL|不合格' /tmp/qc-preflight.log | sed 's/^/  /'; return 1
    fi
    t1=$(date +%s)
    hr
    printf '全量通过（%ss）。可以发版。\n' "$((t1 - t0))"
}

case "$CMD" in
    quick)    cmd_quick ;;
    affected) cmd_affected "${1:-HEAD}" ;;
    red)      cmd_red "${1:-}" ;;
    green)    cmd_green "${1:-}" ;;
    new)      cmd_new "${1:-}" ;;
    watch)    cmd_watch "${1:-}" ;;
    list)     cmd_list ;;
    full)     cmd_full ;;
    *)
        sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
        exit 0 ;;
esac
