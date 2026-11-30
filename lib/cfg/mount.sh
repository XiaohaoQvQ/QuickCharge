#!/system/bin/sh
# Quick Charge (QC) — cfg/mount.sh
# 由 lib/qc.sh 拆分而来，函数体与 3.1.18 行为等价。

sd_nm_active() {
    local d
    for d in /data/adb/modules/meta-nomount /data/adb/modules/nomount; do
        [ -d "$d" ] || continue
        [ -f "$d/disable" ] && continue
        [ -f "$d/remove" ] && continue
        return 0
    done
    return 1
}

SD_MM_DIRS="/data/adb/modules/meta-hybrid_mount
/data/adb/modules/hybrid_mount
/data/adb/modules/meta-magic_mount
/data/adb/modules/meta-magic_mount-rs
/data/adb/modules/meta-mm
/data/adb/modules/magic_mount
/data/adb/modules/mountify"

sd_mm_active() {
    local d
    while IFS= read -r d; do
        [ -n "$d" ] || continue
        [ -d "$d" ] || continue
        [ -f "$d/disable" ] && continue
        [ -f "$d/remove" ] && continue
        _sd_mm=$d
        return 0
    done <<EOF
$SD_MM_DIRS
EOF
    return 1
}

sd_mm_name() {
    sd_mm_active || return 1
    case "${_sd_mm##*/}" in
        *hybrid*)  printf 'Hybrid Mount' ;;
        mountify*) printf 'Mountify' ;;
        *)         printf 'Magic Mount' ;;
    esac
}

sd_nm_bin() {
    local b
    # 新版 NoMount 的 CLI 叫 nm，老版本装的是同名 nomount；两种都得认，
    # 否则用户升级/降级元模块后这边直接报「NoMount 未安装」。
    for b in \
        /data/adb/modules/meta-nomount/bin/arm64-v8a/nm \
        /data/adb/modules/meta-nomount/bin/arm64/nm \
        /data/adb/modules/meta-nomount/bin/nm \
        /data/adb/modules/meta-nomount/bin/arm64-v8a/nomount \
        /data/adb/modules/meta-nomount/bin/arm64/nomount \
        /data/adb/modules/meta-nomount/bin/nomount \
        /data/adb/modules/nomount/bin/arm64-v8a/nm \
        /data/adb/modules/nomount/bin/arm64/nm \
        /data/adb/modules/nomount/bin/nm \
        /data/adb/modules/nomount/bin/arm64-v8a/nomount \
        /data/adb/modules/nomount/bin/arm64/nomount \
        /data/adb/modules/nomount/bin/nomount \
        /data/adb/nomount/bin/nm \
        /data/adb/nomount/bin/nomount \
        /data/adb/ksu/bin/nm \
        /data/adb/ap/bin/nm
    do
        [ -x "$b" ] && { _sd_rv=$b; return 0; }
    done
    # PATH 里的同名命令必须认一下：`nm` 很可能是 binutils（部分 ROM 自带），
    # NoMount 的 `nm ver` 打印驱动协议版本并以 0 退出，binutils 的会把 ver
    # 当成文件名报错。认不出来就不能拿它去注入，否则规则一条也下不去。
    for b in "$(command -v nm 2>/dev/null)" "$(command -v nomount 2>/dev/null)"; do
        [ -n "$b" ] && [ -x "$b" ] || continue
        # 必须带超时：NoMount 的 daemon 半死时 `nm ver` 会一直等 socket，
        # 没有超时就会把调用它的守护一起挂住。
        if command -v timeout >/dev/null 2>&1; then
            timeout 5 "$b" ver >/dev/null 2>&1 && { _sd_rv=$b; return 0; }
        else
            "$b" ver >/dev/null 2>&1 && { _sd_rv=$b; return 0; }
        fi
    done
    return 1
}

# NoMount 还在不在应答。
#
# 这里刻意不再提供「调元模块 metamount.sh 热加载」的入口。3.2.4 在 nm add
# 失败后会自动跑一次 NoMount 的 metamount.sh（timeout 90），而守护侧每 60
# 秒又会重试，等于每隔一两分钟就把元模块的注入器全量重启一遍；一旦某次被
# timeout 打断，NoMount 的 daemon 就停在半初始化状态，面板随之变成
# 「版本未知 / Calculating…」（RMX5200 + NoMount 2.3.1 实测）。
# metamount.sh 是元模块的私有启动脚本，不是给外部模块调的 API。外部只该用
# nm 的 add/del/ls/ver 四个子命令；不应答就停手，交给用户重启或重装。
sd_nm_health() {
    local b
    sd_nm_bin || { _sd_nm_why="找不到 nm 命令（NoMount 未安装或路径不同）"; return 1; }
    b=$_sd_rv
    if command -v timeout >/dev/null 2>&1; then
        timeout 5 "$b" ver >/dev/null 2>&1 || { _sd_nm_why="NoMount 无响应（nm ver 超时）"; return 1; }
    else
        "$b" ver >/dev/null 2>&1 || { _sd_nm_why="NoMount 无响应（nm ver 失败）"; return 1; }
    fi
    return 0
}

# NoMount 没有 `reload` 子命令 —— 3.2.2 一直在调 `nomount reload`，所以每次
# 都落到「无 reload 接口，新文件下次开机生效」。它的规则是内核 netlink 注入，
# 逐条 `nm add <目标绝对路径> <源文件>` 才是热生效的正路；先 del 再 add，
# 避免同目标规则越积越多。
# 返回：0 全部注入成功；1 失败（原因在 _sd_nm_why / _sd_nm_ok / _sd_nm_bad）
sd_nm_reload() {
    local lock="$SD_RUN/nm.lock" lt=0 rc
    _sd_nm_ok=0; _sd_nm_bad=0; _sd_nm_why=""

    # 先问一句再动手。NoMount 不应答时连 del 都不发 —— 规则活在内核里，
    # 删掉却加不回来，比不注入更糟。
    sd_nm_health || return 1
    [ -s "$SD_NM_LIST" ] || { _sd_nm_why="nm.list 为空"; return 1; }

    # 同一时刻只允许一处注入。守护和面板会并发进来，del/add 交错会让
    # NoMount 的规则表与它自己的内存状态对不上。拿不到锁就跳过本轮，
    # 不做等待（守护不能被 socket 操作拖住）。超过 60 秒的锁视为残留。
    mkdir -p "$SD_RUN" 2>/dev/null
    if ! mkdir "$lock" 2>/dev/null; then
        [ -f "$lock/at" ] && read -r lt 2>/dev/null <"$lock/at"
        case "$lt" in ''|*[!0-9]*) lt=0 ;; esac
        if [ $(( $(qc_up) - lt )) -lt 60 ]; then
            _sd_nm_why="另一处正在注入，本轮跳过"; return 1
        fi
        rm -rf "$lock" 2>/dev/null
        mkdir "$lock" 2>/dev/null || { _sd_nm_why="另一处正在注入，本轮跳过"; return 1; }
    fi
    printf '%s\n' "$(qc_up)" >"$lock/at" 2>/dev/null

    _sd_nm_reload_locked
    rc=$?
    rm -rf "$lock" 2>/dev/null
    return $rc
}

_sd_nm_reload_locked() {
    local b rel ok=0 bad=0 firstbad="" tmo=""
    b=$_sd_rv
    command -v timeout >/dev/null 2>&1 && tmo="timeout 10"
    while IFS= read -r rel; do
        case "$rel" in ''|*..*) continue ;; esac
        [ -f "$SD_NM_ROOT/$rel" ] || { bad=$((bad + 1)); [ -n "$firstbad" ] || firstbad="/$rel"; continue; }
        $tmo "$b" del "/$rel" >/dev/null 2>&1
        if $tmo "$b" add "/$rel" "$SD_NM_ROOT/$rel" >/dev/null 2>&1; then
            ok=$((ok + 1))
        else
            bad=$((bad + 1))
            [ -n "$firstbad" ] || firstbad="/$rel"
        fi
    done <"$SD_NM_LIST"
    _sd_nm_ok=$ok; _sd_nm_bad=$bad
    [ "$ok" -gt 0 ] && [ "$bad" -eq 0 ] && return 0
    # 失败只记录，不再回退去跑元模块的 metamount.sh。全量重扫会把 NoMount
    # 自己的注入器重启一遍，失败重试时等于反复打断它。
    if [ "$bad" -gt 0 ]; then
        _sd_nm_why="nm add 成功 $ok 失败 $bad（首个失败 ${firstbad:-?}）"
    else
        _sd_nm_why="nm.list 里没有可注入的文件"
    fi
    return 1
}

sd_nm_mirror() {
    local rel src dst cur="$SD_RUN/nm.cur" miss=0 found x
    [ -d "$SD_OVERRIDES" ] || return 2
    mkdir -p "$SD_RUN" 2>/dev/null
    : >"$cur" 2>/dev/null || return 2

    ( cd "$SD_OVERRIDES" 2>/dev/null || exit 1
      find . -type f 2>/dev/null | while IFS= read -r rel; do
          rel="${rel#./}"
          src="$SD_OVERRIDES/$rel"
          dst="$SD_NM_ROOT/$rel"
          mkdir -p "${dst%/*}" 2>/dev/null || continue
          if [ -f "$dst" ]; then
              cat "$src" >"$dst" 2>/dev/null || cp -f "$src" "$dst" 2>/dev/null
          else
              cp -f "$src" "$dst" 2>/dev/null
          fi
          [ -f "$dst" ] || continue
          if [ -e "/$rel" ]; then
              sd_chmod_ref "/$rel" "$dst"
              sd_chown_ref "/$rel" "$dst"
              sd_chcon_ref "/$rel" "$dst"
          fi
          printf '%s\n' "$rel"
      done ) >"$cur"

    if [ ! -s "$cur" ]; then
        # 一个覆盖文件都没产出：把上一轮的镜像目录和 nm.list 一起清掉。
        # 留着的话 NoMount 下次开机会照旧清单去挂已经不存在的源，留下
        # "目录项还在、stat 拿不到 inode"的断链挂载点，比不挂更糟。
        if [ -n "$(ls -A "$SD_NM_ROOT" 2>/dev/null)" ] || [ -s "$SD_NM_LIST" ]; then
            rm -rf "$SD_NM_ROOT" 2>/dev/null
            rm -f "$SD_NM_LIST" 2>/dev/null
            sd_info mount "无覆盖文件，已清空 NoMount 镜像与清单"
        fi
        return 2
    fi

    if [ -s "$SD_NM_LIST" ]; then
        while IFS= read -r rel; do
            case "$rel" in ''|*..*) continue ;; esac
            found=0
            while IFS= read -r x; do
                [ "$x" = "$rel" ] && { found=1; break; }
            done <"$cur"
            [ "$found" = 1 ] || { rm -f "$SD_NM_ROOT/$rel" 2>/dev/null; miss=1; }
        done <"$SD_NM_LIST"
    fi

    [ "$miss" = 1 ] && { cp -f "$cur" "$SD_NM_LIST" 2>/dev/null; return 0; }
    if command -v cmp >/dev/null 2>&1; then
        cmp -s "$SD_NM_LIST" "$cur" 2>/dev/null && return 1
    fi
    cp -f "$cur" "$SD_NM_LIST" 2>/dev/null
    return 0
}

# 注入规则还在不在。NoMount 的 `nm ls` 列出当前活跃规则；拿 nm.list 的
# 第一条对一下就知道。查不到（列不出、二进制缺失、输出为空）一律按「需要
# 重注」处理 —— 先 del 再 add 是幂等的，重复注入没有副作用。
sd_nm_needs_inject() {
    local b rel out
    sd_nm_bin || return 0
    b=$_sd_rv
    [ -s "$SD_NM_LIST" ] || return 0
    read -r rel 2>/dev/null <"$SD_NM_LIST"
    case "$rel" in ''|*..*) return 0 ;; esac
    if command -v timeout >/dev/null 2>&1; then
        out=$(timeout 10 "$b" ls 2>/dev/null)
    else
        out=$("$b" ls 2>/dev/null)
    fi
    [ -n "$out" ] || return 0
    printf '%s\n' "$out" | grep -qF "/$rel" && return 1
    return 0
}

sd_nm_purge() {
    local rel b="" tmo=""
    # 撤下也要先确认 NoMount 在应答；应答不了就只清本地清单，不发 del
    # （发出去也删不掉，反而可能在它的 socket 上排队）。
    sd_nm_health && b=$_sd_rv
    command -v timeout >/dev/null 2>&1 && tmo="timeout 10"
    if [ -s "$SD_NM_LIST" ]; then
        while IFS= read -r rel; do
            case "$rel" in ''|*..*) continue ;; esac
            # 规则活在内核里，删源文件不会让它消失；必须逐条 nm del。
            [ -n "$b" ] && $tmo "$b" del "/$rel" >/dev/null 2>&1
            rm -f "$SD_NM_ROOT/$rel" 2>/dev/null
        done <"$SD_NM_LIST"
    fi
    : >"$SD_NM_LIST" 2>/dev/null
    find "$SD_NM_ROOT" -type d -empty -delete 2>/dev/null
    sd_info mount "已从 NoMount 撤下覆盖层"
    return 0
}

# nm.list 丢了但镜像目录还在（清单被清、/data 被清过一类的残局）：
# 按镜像目录里的文件把清单复原，至少让这套覆盖继续生效。返回 0 = 复原了。
sd_nm_adopt() {
    local f rel n=0
    [ -d "$SD_NM_ROOT" ] || return 1
    [ -s "$SD_NM_LIST" ] && return 1
    mkdir -p "$SD_RUN" 2>/dev/null
    f="$SD_RUN/nm.cur"
    ( cd "$SD_NM_ROOT" 2>/dev/null || exit 1
      find . -type f 2>/dev/null | while IFS= read -r rel; do
          rel="${rel#./}"
          case "$rel" in ''|*..*) continue ;; esac
          printf '%s\n' "$rel"
      done ) >"$f" 2>/dev/null
    [ -s "$f" ] || return 1
    cp -f "$f" "$SD_NM_LIST" 2>/dev/null || return 1
    n=$(wc -l <"$f" 2>/dev/null | tr -d ' ')
    _sd_nm_ok=$n
    sd_warn mount "nm.list 丢失，已按镜像目录复原 ${n:-0} 条"
    return 0
}

# 重建节流。同一个「空覆盖层」在开机阶段会被 post-fs-data、service、守护
# 各问一次，每次都真去生成一遍既慢又刷日志。20 秒内只重建一次。
sd_ovr_rebuild_guard() {
    local now last=0
    now=$(qc_up)
    [ -f "$SD_RUN/ovr.try" ] && read -r last 2>/dev/null <"$SD_RUN/ovr.try"
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    [ $((now - last)) -lt 20 ] && return 1
    printf '%s\n' "$now" >"$SD_RUN/ovr.try" 2>/dev/null
    return 0
}

sd_mount_mode() {
    if sd_nm_active; then
        [ -s "$SD_NM_LIST" ] && { printf 'nomount'; return 0; }
        printf 'nomount-idle'; return 0
    fi
    if sd_mm_active; then
        [ -s "$SD_NM_LIST" ] && { printf 'meta'; return 0; }
        printf 'meta-idle'; return 0
    fi
    if sd_mounts_alive; then printf 'bind'; return 0; fi
    printf 'none'
}

sd_mount_overrides() {
    local src rel dst n=0 nchg=0 chgfail="$SD_RUN/chcon.fail" total mmn
    if [ "$(sd_state_get overrides_off 0)" = 1 ]; then
        sd_umount_overrides
        sd_info mount "配置改写已关闭(overrides off)，不挂载"
        return 0
    fi
    [ -d "$SD_OVERRIDES" ] || return 1

    # rc=2 既可能是镜像真写失败，也可能只是没有覆盖文件可镜像。后者在源配置
    # 缺失的机器上每轮都会遇到，不该报"写入失败"。先数一遍产物用来区分。
    total=$(find "$SD_OVERRIDES" -type f 2>/dev/null | wc -l | tr -d ' ')
    case "$total" in ''|*[!0-9]*) total=0 ;; esac

    # 产物为空时以前会一路落到 bind 分支，打一条「累计 0/0 条」—— 读起来像
    # 「挂载成功但只有 0 个」，实际是一个文件都没有。模块更新会把
    # $MODDIR/files 整个换掉，built.id 却还留在 /data，所以这种空必须点名。
    #
    # 3.2.3 在这里只打了一句「执行 rebuild 重建」，其实什么都没做：真正的
    # 重建只发生在 post-fs-data 与 action.sh rebuild 里，而 post-fs-data 的
    # 指纹判据又被空目录骗过去了。于是每次开机都是 0 挂载，用户只能手点
    # 「重挂」。现在改成：空就当场重建（有节流），重建不出来才认「本机没配置」。
    if [ "$total" -eq 0 ]; then
        : >"$SD_MOUNTS" 2>/dev/null
        if [ -f "$SD_BUILT" ] || [ -s "$SD_NM_LIST" ] || [ -d "$SD_NM_ROOT" ]; then
            if sd_ovr_rebuild_guard; then
                sd_warn mount "覆盖层产物为 0（$SD_OVERRIDES 为空），重建覆盖层"
                sd_build_overrides
                total=$(sd_ovr_file_count)
            fi
        fi
        if [ "$total" -eq 0 ]; then
            if sd_nm_adopt; then
                if sd_nm_reload >/dev/null 2>&1; then
                    sd_info mount "覆盖层为空，沿用 NoMount 现有镜像 ${_sd_nm_ok:-0} 个文件"
                else
                    sd_warn mount "沿用 NoMount 镜像失败（${_sd_nm_why:-未知}）"
                fi
                return 0
            fi
            sd_warn mount "没有可覆盖的配置（源文件缺失或本机无对应配置），温度伪装不受影响"
            return 0
        fi
        sd_info mount "覆盖层已重建，产物 $total 个"
    fi

    if sd_nm_active; then
        sd_nm_mirror
        case $? in
            1)
                : >"$SD_MOUNTS" 2>/dev/null
                # 内容没变 ≠ 规则还在。NoMount 的规则活在 RAM 里，重启后要等
                # 它自己重新注入；没注入时面板显示「未加载」，点一次热加载
                # 才回来。这里补一次校验，缺了就自动重注。
                if sd_nm_needs_inject; then
                    if sd_nm_reload; then
                        sd_info mount "NoMount 规则缺失，已补注入 ${_sd_nm_ok:-0} 个文件，无挂载"
                    else
                        sd_warn mount "NoMount 规则缺失且注入失败（${_sd_nm_why:-未知}）：面板能开就点一次「热加载」，面板卡住就重启手机"
                    fi
                else
                    sd_info mount "已交给 NoMount（内容原地更新，无挂载）"
                fi
                return 0 ;;
            0)
                : >"$SD_MOUNTS" 2>/dev/null
                if sd_nm_reload; then
                    sd_info mount "已交给 NoMount 注入，${_sd_nm_ok:-0} 个文件，无挂载"
                else
                    sd_warn mount "NoMount 注入失败（${_sd_nm_why:-未知}）：面板能开就点一次「热加载」，面板卡住就重启手机"
                fi
                return 0 ;;
            *)
                [ "$total" -gt 0 ] && sd_warn mount "NoMount 镜像写入失败，退回 bind mount" ;;
        esac
    fi

    if sd_mm_active; then
        mmn=$(sd_mm_name)
        sd_nm_mirror
        case $? in
            2) [ "$total" -gt 0 ] && sd_warn mount "$mmn 镜像写入失败，退回 bind mount" ;;
            *)
                : >"$SD_MOUNTS" 2>/dev/null
                sd_info mount "已交给 $mmn，system/ 下 $(wc -l <"$SD_NM_LIST" 2>/dev/null | tr -d ' ') 个文件，开机挂载"
                return 0 ;;
        esac
    fi

    sd_umount_overrides
    : >"$chgfail"

    ( cd "$SD_OVERRIDES" 2>/dev/null || exit 1
      find . -type f 2>/dev/null | while IFS= read -r rel; do
          rel="${rel#./}"
          src="$SD_OVERRIDES/$rel"
          dst="/$rel"
          [ -e "$dst" ] || continue
          sd_chmod_ref "$dst" "$src"
          sd_chown_ref "$dst" "$src"
          sd_chcon_ref "$dst" "$src" || { echo "$dst" >>"$chgfail"; }
          umount -l "$dst" 2>/dev/null
          if mount -o bind "$src" "$dst" 2>/dev/null; then
              echo "$dst" >>"$SD_MOUNTS"
          else
              sd_err mount "挂载失败: $dst"
          fi
      done )

    n=$(sort -u "$SD_MOUNTS" 2>/dev/null | wc -l | tr -d ' ')
    nchg=$(wc -l 2>/dev/null <"$chgfail" | tr -d ' ')
    case "$nchg" in ''|*[!0-9]*) nchg=0 ;; esac
    [ "$nchg" -gt 0 ] && sd_warn mount "$nchg/$total 个文件 chcon 失败（清单: $chgfail）"
    sd_info mount "配置覆盖已挂载，累计 $n/$total 条"
}

# 挂载源（mountinfo 的 root 字段）落在覆盖层目录下，才算「覆盖层真的挂上了」。
# 以前这里比的是「覆盖层文件 vs 系统同名文件内容是否相同」—— 但改写本身没产生
# 差异时两边本来就相同，于是「没改写成功」被判成「挂载还在」，一路静默到用户
# 侧；一加 15 那次「完全不生效」就是这么被藏住的。

sd_mounts_root_ok() {
    [ -d "$SD_OVERRIDES" ] || return 1
    [ -r /proc/self/mountinfo ] || return 1
    awk -v b="$SD_OVERRIDES/" '
        {
            i = 0
            for (k = 1; k <= NF; k++) if ($k == "-") { i = k; break }
            if (i > 0 && index($4, b) == 1) { f = 1; exit }
        }
        END { exit (f ? 0 : 1) }
    ' /proc/self/mountinfo 2>/dev/null
}

sd_mounts_alive() {
    case "$(qc_overrides_state)" in
        no) return 1 ;;
        *) return 0 ;;
    esac
}

# 覆盖层到底生效了多少：yes（全部挂上）/ partial（只挂上一部分）/ no。
# 3.1.18 只判「至少挂上一个」—— 8 个文件挂上 3 个也报 alive=yes，
# 用户看到「已生效」，实际还有 5 个没改。判定偏松本身就是一种误导。
# 明细放在 _qc_mnt_hit / _qc_mnt_all / _qc_mnt_why，调用方直接打日志。
qc_overrides_state() {
    _qc_mnt_hit=0; _qc_mnt_all=0; _qc_mnt_why=""; _qc_ov_state="no"
    if [ "$(sd_state_get overrides_off 0)" = 1 ]; then
        _qc_mnt_why="配置改写已关闭"
        printf 'no'; return 1
    fi
    # 元模块（NoMount / Magic Mount / Mountify）接管时没有 bind mount，
    # 判据是 nm.list 非空且 $MODDIR/system 存在，与 C 侧同一套规则。
    if sd_nm_active; then
        if [ -s "$SD_NM_LIST" ] && [ -d "$SD_NM_ROOT" ]; then
            _qc_mnt_all=$(grep -c . "$SD_NM_LIST" 2>/dev/null)
            case "$_qc_mnt_all" in ''|*[!0-9]*) _qc_mnt_all=0 ;; esac
            _qc_mnt_hit=$_qc_mnt_all
            _qc_mnt_why="元模块接管"
            _qc_ov_state="yes"
            printf 'yes'; return 0
        fi
        # 「清单空」和「目录不在」是两种完全不同的残局：前者是规则丢了
        # （镜像还在，能自愈），后者是根本没生成过（要重建）。混成一句话
        # 会让下一次排查又得从头猜。
        _qc_mnt_all=$(find "$SD_NM_ROOT" -type f 2>/dev/null | wc -l | tr -d ' ')
        case "$_qc_mnt_all" in ''|*[!0-9]*) _qc_mnt_all=0 ;; esac
        if [ ! -d "$SD_NM_ROOT" ]; then
            _qc_mnt_why="NoMount 已启用，但镜像目录 $SD_NM_ROOT 不存在（覆盖层没生成）"
        elif [ "$_qc_mnt_all" -eq 0 ]; then
            _qc_mnt_why="NoMount 已启用，镜像目录为空且 nm.list 为空（覆盖层没生成）"
        else
            _qc_mnt_why="NoMount 已启用，镜像有 $_qc_mnt_all 个文件但 nm.list 为空（清单丢了）"
        fi
        printf 'no'; return 1
    fi
    [ -s "$SD_MOUNTS" ] || { _qc_mnt_why="mounts.list 为空"; printf 'no'; return 1; }
    _qc_mnt_all=$(grep -c . "$SD_MOUNTS" 2>/dev/null)
    case "$_qc_mnt_all" in ''|*[!0-9]*) _qc_mnt_all=0 ;; esac
    _qc_mnt_hit=$(awk 'NR==FNR { if ($0!="") want[$0]=1; next }
                       ($2 in want) { hit[$2]=1 }
                       END { c=0; for (k in hit) c++; print c }' \
                  "$SD_MOUNTS" /proc/mounts 2>/dev/null)
    case "$_qc_mnt_hit" in ''|*[!0-9]*) _qc_mnt_hit=0 ;; esac
    if [ "$_qc_mnt_all" -gt 0 ] && [ "$_qc_mnt_hit" -ge "$_qc_mnt_all" ]; then
        _qc_mnt_why="全部挂上"
        _qc_ov_state="yes"
        printf 'yes'; return 0
    fi
    if [ "$_qc_mnt_hit" -gt 0 ]; then
        _qc_mnt_why="部分挂载"
        _qc_ov_state="partial"
        printf 'partial'; return 0
    fi
    if sd_mounts_root_ok; then
        _qc_mnt_why="mounts.list 对不上，但 mountinfo 里有本模块的挂载源"
        _qc_mnt_hit=1
        _qc_ov_state="partial"
        printf 'partial'; return 0
    fi
    _qc_mnt_why="没有本模块的挂载"
    printf 'no'; return 1
}

# 守护侧的兜底：开机阶段没挂上（生成失败、NoMount 规则晚到、用户中途清过
# 目录），这里自动补一次，不必让用户去面板点「重挂」。只在有历史产物时重试
# —— 一台本来就没有可改写配置的机器，重试毫无意义。
sd_mount_watch() {
    local st n=0 last=0 step gap now
    [ "$(sd_state_get overrides_off 0)" = 1 ] && return 0
    # 安全模式是 post-fs-data 的结论（连续开机没跑完，主动跳过挂载）。
    # 守护侧的兜底不能把它推翻，否则「安全模式」这一版等于不存在。
    step=$(sed -n 's/^.*step=\([A-Za-z-]*\).*$/\1/p' "$SD_DATA/phase.pfs" 2>/dev/null | head -1)
    [ "$step" = safe-mode ] && return 0
    [ -f "$SD_RUN/mw.hold" ] && return 0
    st=$(qc_overrides_state)
    [ "$st" = yes ] && { rm -f "$SD_RUN/mw.state" "$SD_RUN/mw.hold" 2>/dev/null; return 0; }
    [ -f "$SD_BUILT" ] || [ -s "$SD_NM_LIST" ] || [ -d "$SD_NM_ROOT" ] || \
        [ -s "$SD_MOUNTS" ] || return 0
    [ -f "$SD_RUN/mw.state" ] && read -r last n 2>/dev/null <"$SD_RUN/mw.state"
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    case "$n" in ''|*[!0-9]*) n=0 ;; esac

    # 3.2.4 是「每 60 秒 × 5 次」。NoMount 半死时这套节奏会持续敲它：每轮
    # 都 del/add，失败再跑 metamount.sh，等于反复打断它的注入器。现在改成
    # 60 秒 → 3 分钟 → 10 分钟，并且 NoMount 不应答就整轮挂起，本次开机
    # 不再试。用户的重启/重装永远比自动重试有效。
    # 时钟基准可注入：单元测试不能依赖宿主跑了多久（CI runner 开机才几秒，
    # 60 秒节流会恒真，用例在开发机绿、在 CI 红）。
    now=${SD_MW_UP:-$(qc_up)}
    case "$n" in
        0) gap=60 ;;
        1) gap=180 ;;
        2) gap=600 ;;
        *) return 0 ;;
    esac
    [ $(( now - last )) -ge "$gap" ] || return 0

    if sd_nm_active && ! sd_nm_health; then
        # 开机早期 NoMount 的 daemon 可能还没起来，一次不应答不能判死；
        # 3 分钟内只记一条、下一拍再来。超过 3 分钟仍不应答才是真挂了。
        if [ "$now" -lt "${SD_NM_BOOT_GRACE:-180}" ]; then
            sd_info mount "NoMount 尚未就绪（${_sd_nm_why:-nm ver 超时}），稍后重试"
            return 0
        fi
        : >"$SD_RUN/mw.hold" 2>/dev/null
        sd_warn mount "NoMount 无响应（${_sd_nm_why:-nm ver 超时}），已暂停自动补挂（本次开机不再重试）"
        return 0
    fi

    n=$((n + 1))
    printf '%s %s\n' "$now" "$n" >"$SD_RUN/mw.state" 2>/dev/null
    sd_mount_overrides
    st=$(qc_overrides_state)
    if [ "$st" = yes ]; then
        rm -f "$SD_RUN/mw.state" "$SD_RUN/mw.hold" 2>/dev/null
        sd_info mount "覆盖层已自动补挂（第 $n 次尝试）"
        sd_sync_desc
    else
        sd_warn mount "覆盖层仍未生效（${_qc_mnt_why:-未知}），第 $n 次尝试"
    fi
    return 0
}

# 扫 /proc/self/mountinfo，把挂载源（root 字段）落在本模块目录下的挂载点全卸掉。
# 只靠 mounts.list 与 files/ 会漏：files/ 被清空之后两边都对不上，上一版留下的
# bind mount 就一直挂着；源被删后它变成 stat 不到的断链挂载点，umount 按路径
# 也认不出来，只能按 root 字段匹配。

sd_umount_module_mounts() {
    [ -r /proc/self/mountinfo ] || return 0
    awk '
        {
            i = 0
            for (k = 1; k <= NF; k++) if ($k == "-") { i = k; break }
            if (i > 0 && $5 != "" && $4 != "") print $5 "\t" $4
        }
    ' /proc/self/mountinfo 2>/dev/null |
    while IFS="$(printf '\t')" read -r _mp _root; do
        case "$_root" in
            "$MODDIR"/*|"$SD_BACKUP"/*)
                umount "$_mp" 2>/dev/null || umount -l "$_mp" 2>/dev/null
                ;;
        esac
    done
    return 0
}

sd_umount_overrides() {
    local p left n mp purge="${1:-}"
    sd_umount_module_mounts
    mp=$(awk '{print $2}' /proc/mounts 2>/dev/null)
    {
        [ -f "$SD_MOUNTS" ] && sort -u "$SD_MOUNTS" 2>/dev/null
        if [ -d "$SD_OVERRIDES" ]; then
            ( cd "$SD_OVERRIDES" 2>/dev/null || exit 0
              find . -type f 2>/dev/null | while IFS= read -r rel; do
                  dst="/${rel#./}"
                  printf '%s\n' "$mp" | grep -qxF "$dst" && printf '%s\n' "$dst"
              done )
        fi
    } | sort -u | while IFS= read -r p; do
        [ -n "$p" ] || continue
        [ -f "$p" ] || continue
        umount "$p" 2>/dev/null || umount -l "$p" 2>/dev/null
    done

    left=""
    if [ -d "$SD_OVERRIDES" ]; then
        mp=$(awk '{print $2}' /proc/mounts 2>/dev/null)
        left=$( cd "$SD_OVERRIDES" 2>/dev/null || exit 0
                find . -type f 2>/dev/null | while IFS= read -r rel; do
                    dst="/${rel#./}"
                    printf '%s\n' "$mp" | grep -qxF "$dst" && printf '%s\n' "$dst"
                done )
    fi
    if [ -n "$left" ]; then
        printf '%s\n' "$left" >"$SD_MOUNTS"
        n=$(printf '%s\n' "$left" | wc -l | tr -d ' ')
        # 带路径：只说"N 条"，看日志的人既不知道该重试哪，也看不出是不是双层挂载
        sd_warn mount "$n 条未卸净（$(printf '%s' "$left" | tr '\n' ' ' | sed 's/ *$//')），清单已保留待下次重试"
    else
        : >"$SD_MOUNTS"
        sd_nm_active || sd_info mount "配置覆盖已全部卸载"
    fi

    [ "$purge" = "purge" ] && sd_nm_purge
    return 0
}

# 启动瞬间 sysfs 常常还没就绪，这时探测结果是 0，几秒后就变成 8。
# 只在启动时打一次的话，日志里只剩那个 0，看日志的人会当成「永久没节点」
# —— 3.1.12 的根因报告据此写了一条并不存在的 P2。数量变了就补一条。
_sd_curr_ex=-1
