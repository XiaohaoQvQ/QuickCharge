# 3.2.34

## KSU 后台一删，守护跟着消失

日志能对上：18:36:23 起的守护活到 18:37:36 突然没了，**没有 `收到 TERM` 那一行**——
不是正常退出，是被整组收掉的；紧接着下一次刷新又拉起一个新的，如此循环。

### 原因

守护从 WebUI 里拉起时，走的是 `setsid sh service.sh --daemon &`。

`setsid` 只换 **session**，不换 **cgroup**。Android 的进程组由 cgroup 管
（`/sys/fs/cgroup/uid_0/pid_<pid>/`），KSU 退出时按 cgroup 整组清理，
守护再是新 session 也照样在里面。

### 改了三处

**1. 启动时提高 oom 优先级**

```sh
[ -w /proc/self/oom_score_adj ] && printf '%s\n' -1000 >/proc/self/oom_score_adj
```

至少不会被内存回收顺手带走。

**2. 尽量退出 WebUI 那个 pid 组**

读 `/proc/self/cgroup` 拿自己的路径，退到上一层：

```sh
# /uid_0/pid_1234 → /uid_0
printf '%s\n' "$$" >"/sys/fs/cgroup$_cgup/cgroup.procs"
```

写不进去就算了，不影响启动。

**3. `setsid` 改用绝对路径兜底**

WebUI 给的 PATH 很窄，`command -v setsid` 可能找不到，一找不到就退到 `nohup`——
而 `nohup` 不换进程组，等于白搭。现在按 `/system/bin/setsid` 等绝对路径先找一遍。

### 启动日志会多一个字段

```
I [daemon] 守护启动 pid=1234 cgroup=/uid_0/pid_1234
```

下次再出问题，这一行能直接看出它当时在哪个组里。

### 局限（说清楚）

Android 的 cgroup v2 有 **no internal process** 规则：一个 cgroup 有子组且启用了控制器时，
不允许直接把进程放进去。如果 `/uid_0` 正好是这个状态，第 2 步会写入失败，
此时**从 WebUI 重启的守护仍可能被 KSU 收掉**。

但**开机启动的那份守护不受影响**——它由 `service.sh` 从 magiskd/ksud 的上下文拉起，
本来就不在 WebUI 的 pid 组里。所以：

- 修好后从 WebUI 重启，看日志那行 `cgroup=` 有没有变到上一层
- 变了 → 划掉 KSU 也不会死
- 没变 → 只有开机那份安全，WebUI 重启的仍会被收；这种情况告诉我，我换方案

**版本：3.2.34 / 3023401**
