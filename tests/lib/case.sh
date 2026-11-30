#!/system/bin/sh
# Quick Charge 最小 TDD 断言库（POSIX sh，主仓与 C 仓共用）
#
# 只做四件事：计数、打印、按名字过滤、给出退出码。不引入外部框架，
# 因为模块本身要在 Android 的 mksh 下跑，测试也不该依赖 bash/expect。
#
# 用法：
#   . "$(dirname "$0")/../lib/case.sh"   # 从 tests/cases/xxx.sh 里
#   t_case "空镜像 + 空清单 → 要重建"
#   t_eq  "返回 2" 2 $?
#   t_has "日志点명 rebuild" "重建覆盖层" "$(cat "$LOG")"
#   t_done
#
# 过滤：TDD_FILTER=关键字 只跑用例名包含该关键字的断言。
# 退出码：有失败 → 1；全跳过 → 0（`tdd.sh red` 会据此提示「用例没跑起来」）。

_t_pass=0
_t_fail=0
_t_skip=0
_t_on=1
_t_name=""

t_case() {
    _t_name=$1
    case "${TDD_FILTER:-}" in
        '') _t_on=1 ;;
        *) case "$1" in *"$TDD_FILTER"*) _t_on=1 ;; *) _t_on=0 ;; esac ;;
    esac
    [ "$_t_on" = 1 ] && printf '\n# %s\n' "$1"
    return 0
}

t_ok() { [ "$_t_on" = 1 ] || return 0; _t_pass=$((_t_pass + 1)); printf '  ok   %s\n' "$1"; }
t_no() { [ "$_t_on" = 1 ] || return 0; _t_fail=$((_t_fail + 1)); printf '  FAIL %s\n' "$1"; }

# t_eq 描述 期望 实际
t_eq() {
    if [ "$2" = "$3" ]; then t_ok "$1"; else t_no "$1（期望 $2，实际 $3）"; fi
}

# t_ne 描述 不该等于 实际
t_ne() {
    if [ "$2" != "$3" ]; then t_ok "$1"; else t_no "$1（不该等于 $2）"; fi
}

# t_has 描述 子串 文本
t_has() {
    case "$3" in
        *"$2"*) t_ok "$1" ;;
        *) t_no "$1（找不到「$2」于：$3）" ;;
    esac
}

# t_hasnt 描述 不该出现的子串 文本
t_hasnt() {
    case "$3" in
        *"$2"*) t_no "$1（不该出现「$2」）" ;;
        *) t_ok "$1" ;;
    esac
}

# t_rc 描述 期望返回码 实际返回码
t_rc() {
    if [ "$2" = "$3" ]; then t_ok "$1"; else t_no "$1（期望 rc=$2，实际 rc=$3）"; fi
}

t_skip() { [ "$_t_on" = 1 ] || return 0; _t_skip=$((_t_skip + 1)); printf '  skip %s\n' "$1"; }

# t_red 描述 —— 断言「这里还没实现」。新用例的第一次提交应该只剩它。
t_red() {
    [ "$_t_on" = 1 ] || return 0
    _t_fail=$((_t_fail + 1)); printf '  RED  %s\n' "$1"
}

t_done() {
    printf '\n通过 %s，失败 %s，跳过 %s\n' "$_t_pass" "$_t_fail" "$_t_skip"
    [ "$_t_fail" -eq 0 ] || return 1
    # 过滤后一条都没跑，不能算绿：否则 `TDD_FILTER=typo` 会静默通过。
    if [ "$_t_pass" -eq 0 ] && [ "$_t_skip" -eq 0 ] && [ -n "${TDD_FILTER:-}" ]; then
        printf '（过滤条件没命中任何断言：%s）\n' "$TDD_FILTER"
        return 2
    fi
    return 0
}
