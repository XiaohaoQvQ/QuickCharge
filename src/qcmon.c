/* qcmon — Quick Charge 守护进程（C 版），与 lib/qc.sh 的 sd_daemon 一一对应 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>
#include <fcntl.h>
#include <dirent.h>
#include <errno.h>
#include <signal.h>
#include <time.h>
#include <ctype.h>
#include <sys/stat.h>
#include <sys/mount.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <sys/xattr.h>

/* 版本号由 build-qcmon.sh 从 module.prop 注入，手改源码不会再和包版本脱节 */
#ifndef QC_VER
#define QC_VER "dev"
#endif
#define VER QC_VER

#define MAXZ 192
#define MAXLINE 512
#define MAXPATH 256

/* 侵入作用域。shell 版没有单独的 shell 作用域：壳温走 emul_temp，不走 bind mount */
enum { SC_CORE = 1, SC_NONCORE, SC_BATT };

/* 温区分类，与 sd_zone_class 一一对应 */
enum { C_OTHER = 0, C_BATTERY, C_SHELL, C_CORE, C_BOARD };

static const char *CLS_NAME[] = { "other", "battery", "shell", "core", "board" };

typedef struct {
    char path[MAXPATH];
    char type[64];
    int cls;
} zone_t;

static zone_t g_z[MAXZ];
static int g_zn = 0;
static int g_scanned = 0;
static int g_temp_fail = 0;

/* 电压红线阈值：单芯 mV */
#define OVP_WARN_DEF 4575
#define OVP_HARD     4610
#define OVP_RELEASE  4200

/* 配置，键名与 state.conf 相同 */
typedef struct {
    char temp_mode[16];
    int shell_temp;      /* 0=off */
    int core_temp;
    int noncore_temp;
    int batt_spoof;      /* 0=off */
    int batt_stop;       /* 真实电池到这条线撤销伪装；0=关闭 */
    int tick;
    int chg_unlock;       /* 1=压 0 解除 HAL 阶梯限流 */
    int cool_unlock;      /* 1=亮屏降流时写 cool_down=0（带复查） */
    int cells_mode;       /* 0=自动 1=单芯 2=双芯 */
    int ufcs_auto;        /* 1=识别到 UFCS/PPS 就接管票值 */
    int ufcs_mv;          /* 目标电池电压 mV */
    int ufcs_t;           /* 交还温度 ℃（超过就撤票） */
    int ovp_guard;        /* 1=电压红线开着：超阈值就撤票交还原厂 */
    int ovp_mv;           /* 软线阈值，单芯 mV */
    int overrides_off;    /* 1=配置改写关闭，不挂覆盖层 */
    int log_level;
    char hz[8];          /* "off" 或数值 */
    int hz_hard;
    char hz_prev_mcfr[16];
} conf_t;

static conf_t g_c;

static char g_data[MAXPATH] = "/data/adb/quickcharge";
static char g_adb[128] = "/data/adb";   /* 元模块目录的父路径，测试可用 SD_ADB 覆盖 */
static char g_state[300];
static char g_log[320];
static char g_log_old[320];
static char g_run[300];
static char g_moddir[MAXPATH] = "";
static char g_sys[128] = "";       /* 测试用：把 / 换成别的根，真机留空 */

static char g_ps[MAXPATH];
static char g_therm[MAXPATH];
static char g_zone_pref[64] = "thermal_zone";
static char g_bl[MAXPATH];
static char g_fb[MAXPATH];
static char g_oplus[MAXPATH];
static char g_shellproc[MAXPATH];

/* 运行时状态文件，命名与 shell 版一致 */
static char g_scr_orig[320], g_scr_way[320], g_scr_fail[320], g_fcc_norm[320];
static char g_unlock_orig[320];
static char g_ovp_hold[320];
static char g_spoof_flag[320];
static char g_sensor[320];
static char g_hb[320];
static char g_votable[MAXPATH];
static char g_mms[MAXPATH];
static char g_oplus_usb[MAXPATH];
static char g_uf_lease[MAXPATH + 32], g_uf_hold[MAXPATH + 32];
static char g_uf_cool[MAXPATH + 32], g_uf_soft[MAXPATH + 32];
static char g_uf_state_f[MAXPATH + 32];
/* 配置覆盖层路径（对应 sd 版的 SD_OVERRIDES / SD_BACKUP / SD_MOUNTS / SD_BUILT / SD_NM_*） */
static char g_overrides[300], g_backup[300], g_mounts[320], g_built[300];
static char g_nm_list[320], g_nm_root[300];
static char g_cool_orig[320], g_cool_bad[320], g_cool_wait[320];

static volatile sig_atomic_t g_stop = 0;
static volatile sig_atomic_t g_reload = 0;

static int g_screen_on = 1;
static int g_screen_n = 0;
static char g_bl_list[16][MAXPATH];
static int g_bl_cnt = -1;
static int g_fb_blank = -1;

static char g_plat[8] = "";
static int g_tick_n = 0;

/* 遥测字段（对应 shell 的 _sd_last_cur 等） */
static char g_tl_real[24] = "";
static char g_tl_lim[16] = "";
static char g_tl_zone[64] = "";
static char g_tl_out[16] = "";
static int g_emul_ok = -1;

/* 上次成功应用的 core / noncore 目标，-1 表示未应用 */
static int g_core_last = -1, g_nc_last = -1;

/* 域不残留：上次伪装目标值，用来判断"这一轮要不要重做" */
static int g_spoof_val[5] = { 0, 0, 0, 0, 0 };
static int g_spoof_ok[5] = { 0, 0, 0, 0, 0 };
static int g_spoof_force = 0;

/* 电池伪装 */
static int g_batt_sp_on = 0;
static int g_batt_sp_last = 0;

/* 亮屏快充 */
static int g_scr_on = 0;
static char g_scr_way_s[16] = "";
static int g_scr_cur = 0;          /* 接管时 FCC 节点实读值，只用于日志 */
static char g_scr_node[64] = "";

/* 高刷 */
static int g_hz_bad = 0;

/* 日志轮转计数 */
static int g_log_rot = 0;

/* ------------------------------------------------------------------ 基础 */

static void on_term(int s) { (void)s; g_stop = 1; }
static void on_usr1(int s) { (void)s; g_reload = 1; }

/* 清理/退出恢复会回写 module.prop 描述，先声明 */
static void sync_desc(void);
static void uf_release(const char *why);
static int overrides_dir(char *out, size_t n);
static void mount_watch(void);
/* 壳温写入带缓存，模式切换时要能重置 */
static void shell_emul_reset(void);
/* cool_down 记日志要读电池电流与功率，定义在快照段 */
static long chg_current(void);
static int ps_num(const char *attr, long *out);
static long uv_norm(long v);
static int f_exists(const char *p);

/* 静态二进制没有 tzdata，localtime_r 会落 UTC，启动时拼一次 POSIX TZ 串 */
static void tz_init(void)
{
    /* 优先用 service.sh 导出的 SD_TZ，popen 拿不到再问 date */
    const char *env = getenv("SD_TZ");
    char b[16] = {0};
    FILE *f = NULL;
    if (env && (env[0] == '+' || env[0] == '-')) {
        snprintf(b, sizeof b, "%s", env);
    } else {
        f = popen("/system/bin/date +%z 2>/dev/null", "r");
        if (!f) f = popen("date +%z 2>/dev/null", "r");
        if (!f) return;
        if (!fgets(b, sizeof b, f) || !(b[0] == '+' || b[0] == '-')) {
            pclose(f);
            return;
        }
    }
    if (isdigit((unsigned char)b[1]) && isdigit((unsigned char)b[2]) &&
        isdigit((unsigned char)b[3]) && isdigit((unsigned char)b[4])) {
        int hh = (b[1] - '0') * 10 + (b[2] - '0');
        int mm = (b[3] - '0') * 10 + (b[4] - '0');
        if (hh <= 14 && mm < 60) {
            char tz[32];
            /* POSIX 的符号与直觉相反：TZ="XXX-8" 表示 UTC+8 */
            snprintf(tz, sizeof tz, "XXX%c%d:%02d", b[0] == '-' ? '+' : '-', hh, mm);
            setenv("TZ", tz, 1);
            tzset();
        }
    }
    if (f) pclose(f);
}

static void ts_str(char *out, size_t n)
{
    time_t t = time(NULL);
    struct tm tm;
    localtime_r(&t, &tm);
    strftime(out, n, "%m-%d %H:%M:%S", &tm);
}

/* 拼一个以 g_sys 为根的绝对路径 */
static const char *rp(const char *rel, char *out, size_t n)
{
    snprintf(out, n, "%s%s", g_sys, rel);
    return out;
}

/* 读一行，去掉首尾空白与 CR。成功返回 0。 */
static int read_line(const char *path, char *buf, size_t n)
{
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    ssize_t r = read(fd, buf, n - 1);
    close(fd);
    if (r <= 0) return -1;
    buf[r] = 0;
    char *p = buf;
    while (*p == ' ' || *p == '\t') p++;
    char *e = p + strlen(p);
    while (e > p && (e[-1] == '\n' || e[-1] == '\r' || e[-1] == ' ' || e[-1] == '\t')) e--;
    *e = 0;
    if (p != buf) memmove(buf, p, strlen(p) + 1);
    return buf[0] ? 0 : -1;
}

static int read_int(const char *path, int *out)
{
    char b[64];
    if (read_line(path, b, sizeof b) < 0) return -1;
    char *end = NULL;
    long v = strtol(b, &end, 10);
    if (end == b) return -1;
    *out = (int)v;
    return 0;
}

static int write_str(const char *path, const char *s)
{
    int fd = open(path, O_WRONLY | O_CREAT | O_CLOEXEC | O_TRUNC, 0644);
    if (fd < 0) return -1;
    size_t len = strlen(s);
    ssize_t w = write(fd, s, len);
    close(fd);
    return (w == (ssize_t)len) ? 0 : -1;
}

static void log_msg(const char *lvl, const char *tag, const char *fmt, ...)
{
    char t[32], msg[400], line[512];
    va_list ap;
    const char *l = "I";
    int need = 1;

    /* 与 shell 版一致：0 关（只留 E）/ 1 事件 / 2 现场 / 3 逐轮 / 4 调试。
     * 以前 I 级不看级别，log_level=0 也照样写，用户关了日志还在长。 */
    if (lvl && lvl[0] == 'W') { l = "W"; need = 1; }
    else if (lvl && lvl[0] == 'E') { l = "E"; need = 0; }
    else if (lvl && lvl[0] == 'D') { l = "D"; need = 3; }
    else { l = "I"; need = 1; }
    if (g_c.log_level < need) return;

    ts_str(t, sizeof t);
    va_start(ap, fmt);
    vsnprintf(msg, sizeof msg, fmt, ap);
    va_end(ap);
    snprintf(line, sizeof line, "%s %s [%s] %s\n", t, l, tag, msg);

    int fd = open(g_log, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd < 0) return;
    if (write(fd, line, strlen(line)) < 0) { /* 日志写失败不影响守护 */ }
    close(fd);

    /* 与 shell 版一致：每 64 条看一次体积，超过 512KB 轮转一次 */
    g_log_rot++;
    if ((g_log_rot & 63) == 0) {
        struct stat st;
        if (stat(g_log, &st) == 0 && st.st_size > 524288) rename(g_log, g_log_old);
    }
}

static void mkdir_p(const char *p)
{
    char tmp[300];
    snprintf(tmp, sizeof tmp, "%s", p);
    for (char *s = tmp + 1; *s; s++) {
        if (*s == '/') { *s = 0; mkdir(tmp, 0755); *s = '/'; }
    }
    mkdir(tmp, 0755);
}

static int up_ticks(void)
{
    char p[MAXPATH], b[64];
    if (read_line(rp("/proc/uptime", p, sizeof p), b, sizeof b) < 0) return 0;
    return atoi(b);
}

/* ------------------------------------------------------------------ 配置 */

static void conf_defaults(void)
{
    memset(&g_c, 0, sizeof g_c);
    snprintf(g_c.temp_mode, sizeof g_c.temp_mode, "off");
    snprintf(g_c.hz, sizeof g_c.hz, "off");
    g_c.shell_temp = 30;   /* 与 shell 侧 sd_shell_target 的缺省一致 */
    g_c.tick = 15;
    g_c.chg_unlock = 0;
    g_c.cool_unlock = 1;
    g_c.cells_mode = 0;
    g_c.ufcs_auto = 1;
    g_c.ufcs_mv = 4400;
    g_c.ufcs_t = 42;
    g_c.ovp_guard = 1;
    g_c.ovp_mv = 4575;
    g_c.batt_stop = 40;    /* 真实电池到 40℃ 撤销伪装；0 关闭 */
    /* 默认事件级：0 只留 E，日志面板会空得没法排查 */
    g_c.log_level = 2;
}

static int parse_i(const char *v, int def)
{
    if (!v || !*v) return def;
    if (!strcmp(v, "off")) return 0;
    char *e = NULL;
    long n = strtol(v, &e, 10);
    if (e == v) return def;
    return (int)n;
}

/* 只读 state.conf 里仍在用的键，删掉的键（wall/aggr/curr_max 等）出现也不认 */
static void conf_load(void)
{
    /* 先回到默认值，再按文件覆盖：state.conf 被删掉（卸载/换包）时不能留着
     * 上一份配置，否则残留的守护会继续按旧值伪装。 */
    conf_defaults();
    FILE *f = fopen(g_state, "r");
    if (!f) return;
    char line[MAXLINE];
    while (fgets(line, sizeof line, f)) {
        char *p = line;
        while (*p == ' ' || *p == '\t') p++;
        if (*p == '#' || *p == '\n' || !*p) continue;
        char *eq = strchr(p, '=');
        if (!eq) continue;
        *eq = 0;
        char *k = p, *v = eq + 1;
        char *e = v + strlen(v);
        while (e > v && (e[-1] == '\n' || e[-1] == '\r' || e[-1] == ' ' || e[-1] == '\t')) *--e = 0;

        if (!strcmp(k, "temp_mode")) snprintf(g_c.temp_mode, sizeof g_c.temp_mode, "%s", v);
        else if (!strcmp(k, "shell_temp")) g_c.shell_temp = parse_i(v, 30);
        else if (!strcmp(k, "core_temp")) g_c.core_temp = parse_i(v, 0);
        else if (!strcmp(k, "noncore_temp")) g_c.noncore_temp = parse_i(v, 0);
        else if (!strcmp(k, "batt_spoof")) g_c.batt_spoof = parse_i(v, 0);
        else if (!strcmp(k, "batt_stop")) {
            int n = parse_i(v, 40);
            g_c.batt_stop = (n == 0 || (n >= 36 && n <= 50)) ? n : 40;
        }
        else if (!strcmp(k, "tick")) g_c.tick = parse_i(v, 15);
        else if (!strcmp(k, "chg_unlock")) g_c.chg_unlock = parse_i(v, 0);
        else if (!strcmp(k, "cool_unlock")) g_c.cool_unlock = parse_i(v, 1);
        else if (!strcmp(k, "overrides_off")) g_c.overrides_off = parse_i(v, 0);
        else if (!strcmp(k, "cells_mode")) g_c.cells_mode = parse_i(v, 0);
        else if (!strcmp(k, "ufcs_auto")) g_c.ufcs_auto = parse_i(v, 1);
        else if (!strcmp(k, "ufcs_mv")) g_c.ufcs_mv = parse_i(v, 4400);
        else if (!strcmp(k, "ufcs_t")) g_c.ufcs_t = parse_i(v, 42);
        else if (!strcmp(k, "ovp_guard")) g_c.ovp_guard = parse_i(v, 1);
        else if (!strcmp(k, "ovp_mv")) g_c.ovp_mv = parse_i(v, 4575);
        else if (!strcmp(k, "log_level")) g_c.log_level = parse_i(v, 2);
        else if (!strcmp(k, "hz")) snprintf(g_c.hz, sizeof g_c.hz, "%s", v);
        else if (!strcmp(k, "hz_hard")) g_c.hz_hard = parse_i(v, 0);
        else if (!strcmp(k, "hz_prev_mcfr")) snprintf(g_c.hz_prev_mcfr, sizeof g_c.hz_prev_mcfr, "%s", v);
    }
    fclose(f);

    /* 与 shell 版 _sd_clamp 的兜底值保持一致 */
    if (g_c.tick < 5 || g_c.tick > 300) g_c.tick = 15;
    if (g_c.shell_temp < 20 || g_c.shell_temp > 33) g_c.shell_temp = 30;
    if (g_c.log_level < 0 || g_c.log_level > 4) g_c.log_level = 2;
    if (g_c.temp_mode[0] == 0) snprintf(g_c.temp_mode, sizeof g_c.temp_mode, "off");
    if (g_c.ufcs_mv < 4000 || g_c.ufcs_mv > 4600) g_c.ufcs_mv = 4400;
    if (g_c.ufcs_t < 36 || g_c.ufcs_t > 60) g_c.ufcs_t = 42;
    /* dyn 是旧键值，等价 static */
    if (!strcmp(g_c.temp_mode, "dyn")) snprintf(g_c.temp_mode, sizeof g_c.temp_mode, "static");
}

/* 只改一行，其余保留。用于 batt_spoof 自行关闭等场景 */
static int state_set(const char *k, const char *v)
{
    char tmp[340];
    struct stat sb;
    size_t cap = 8192;

    /* 按现有文件大小分配：以前固定 8KB，state.conf 超过就静默截断丢行。
     * 上限 256KB——再大说明文件已经坏了，读这么多也够把键找出来。 */
    if (stat(g_state, &sb) == 0 && sb.st_size > 0) cap = (size_t)sb.st_size + 4096;
    if (cap < 8192) cap = 8192;
    if (cap > 262144) cap = 262144;

    char *buf = malloc(cap), *out = malloc(cap);
    if (!buf || !out) { free(buf); free(out); return -1; }

    int fd = open(g_state, O_RDONLY | O_CLOEXEC);
    ssize_t r = 0;
    if (fd >= 0) {
        r = read(fd, buf, cap - 1);
        close(fd);
        if (r < 0) r = 0;
    }
    buf[r] = 0;

    size_t o = 0;
    int found = 0;
    char *p = buf;
    while (*p) {
        char *nl = strchr(p, '\n');
        size_t len = nl ? (size_t)(nl - p) + 1 : strlen(p);
        char tmpk[64];
        size_t kl = 0;
        while (kl < len && kl < sizeof tmpk - 1 && p[kl] != '=') kl++;
        memcpy(tmpk, p, kl);
        tmpk[kl] = 0;
        int w = (kl < len && !strcmp(tmpk, k));
        if (w) {
            o += snprintf(out + o, cap - o, "%s=%s\n", k, v);
            found = 1;
        } else if (o + len < cap) {
            memcpy(out + o, p, len);
            o += len;
        }
        if (!nl) break;
        p = nl + 1;
    }
    if (!found) o += snprintf(out + o, cap - o, "%s=%s\n", k, v);
    out[o] = 0;

    int rc = -1;
    snprintf(tmp, sizeof tmp, "%s.t.%d", g_state, (int)getpid());
    if (write_str(tmp, out) == 0 && rename(tmp, g_state) == 0) rc = 0;
    else unlink(tmp);
    free(buf); free(out);
    return rc;
}

/* ------------------------------------------------------------------ 温区 */

/* 与 sd_zone_is_not_temp 一致：这些不是温度节点 */
static int is_not_temp(const char *t)
{
    if (!t || !*t) return 0;
    if (strstr(t, "hw-trip") || strstr(t, "hw_trip")) return 1;
    if (strstr(t, "bcl-lvl") || strstr(t, "bcl_lvl")) return 1;
    if (strstr(t, "ibat-lvl") || strstr(t, "ibat_lvl")) return 1;
    if (!strncmp(t, "vbat", 4) || !strncmp(t, "vbatt", 5)) return 1;
    return 0;
}

/* 与 sd_zone_is_hot_load 一致：充电器/无线/功放这类热点，不参与伪装 */
static int is_hot_load(const char *t)
{
    if (!t || !*t) return 0;
    size_t n = strlen(t);
    if (n >= 2 && !strcmp(t + n - 2, "pa")) return 1;
    if (n >= 3 && !strcmp(t + n - 3, "_pa")) return 1;
    if (strstr(t, "wifi") || strstr(t, "wlan")) return 1;
    if (strstr(t, "mtktswmt") || strstr(t, "mtktsbtsmdpa")) return 1;
    return 0;
}

static int cls_of(const char *t)
{
    if (!t || !*t) return C_OTHER;
    if (is_not_temp(t)) return C_OTHER;
    if (strstr(t, "batt") || strstr(t, "Batt")) return C_BATTERY;
    if (strstr(t, "shell") || strstr(t, "Shell") || strstr(t, "back") ||
        strstr(t, "case") || strstr(t, "skin") || strstr(t, "cover") ||
        strstr(t, "frame")) return C_SHELL;
    if (strstr(t, "cpu") || strstr(t, "CPU") || strstr(t, "cpullc") ||
        strstr(t, "cpuss") || strstr(t, "gpu") || strstr(t, "GPU") ||
        strstr(t, "ddr") || strstr(t, "mtktsap") || strstr(t, "mtktsabb") ||
        strstr(t, "tzts") || strstr(t, "tsen_max") || strstr(t, "soc") ||
        strstr(t, "Soc") || !strncmp(t, "ap", 2) || strstr(t, "ap0")) return C_CORE;
    /* wifi_pa / pa_therm 这类：shell 侧 sd_zone_class 有 `*_pa` 规则判 board，
     * 这里一直漏着，落到 C_OTHER，于是 noncore 伪装会把 PA 温度也钉死。
     * 放在 core 之后 —— cpu_pa 先被上面命中，仍按 core 处理（与 shell 一致）。 */
    {
        size_t n = strlen(t);
        if (n >= 3 && !strcmp(t + n - 3, "_pa")) return C_BOARD;
    }
    if (strstr(t, "xo-therm") || strstr(t, "xtherm") || strstr(t, "pmic") ||
        strstr(t, "charger") || strstr(t, "board") || strstr(t, "sys-therm") ||
        strstr(t, "mtktspa") || strstr(t, "mtktswmt") || strstr(t, "mtktsbtsmdpa") ||
        !strcmp(t, "pa") || strstr(t, "pm") ) {
        /* pm 开头的 *_tz 也要算 board，但不能把 "pmic" 之外的杂项吞掉 */
        if (!strcmp(t, "pa") || strstr(t, "therm") || strstr(t, "pmic") ||
            strstr(t, "charger") || strstr(t, "board") || strstr(t, "mtkts") ||
            strstr(t, "pm8") || strstr(t, "pmr") || strstr(t, "pm5") ||
            strstr(t, "pm6") || strstr(t, "pm7")) return C_BOARD;
    }
    return C_OTHER;
}

/* 伪装作用域，与 sd_zone_in_scope 一致 */
static int in_scope(const char *t, int scope)
{
    if (is_not_temp(t)) return 0;
    int c = cls_of(t);
    switch (scope) {
        case SC_CORE:
            return c == C_CORE;
        case SC_BATT:
            return c == C_BATTERY && !is_hot_load(t);
        case SC_NONCORE:
            if (c == C_CORE || c == C_SHELL) return 0;
            if (c == C_BATTERY || c == C_BOARD) return 0;
            return 1;
        default:
            return 0;
    }
}

/* core 无候选时的兜底：与 _sd_spoof_fallback_ok 一致 */
static int fallback_ok(const char *t)
{
    if (is_not_temp(t)) return 0;
    int c = cls_of(t);
    if (c == C_BATTERY || c == C_BOARD || c == C_SHELL) return 0;
    if (is_hot_load(t)) return 0;
    return 1;
}

/* 温度归一：>=2000 毫度、>=150 十分之一度、其余摄氏度；负数与 >150 视为无效 */
static int temp_norm(const char *s)
{
    char t[32];
    size_t i = 0;
    if (!s || !*s) return -1000;
    while (s[i] && i < sizeof t - 1) { t[i] = s[i]; i++; }
    t[i] = 0;
    char *dot = strchr(t, '.');
    if (dot) *dot = 0;
    if (!t[0]) return -1000;
    for (char *p = t; *p; p++)
        if (*p < '0' || *p > '9') return -1000;
    long v = atol(t);
    if (v >= 2000) v /= 1000;
    else if (v >= 150) v /= 10;
    if (v > 150) return -1000;
    return (int)v;
}

static int zone_temp(const zone_t *z)
{
    char b[MAXPATH + 8], v[64];
    snprintf(b, sizeof b, "%s/temp", z->path);
    if (read_line(b, v, sizeof v) < 0) return -1000;
    return temp_norm(v);
}

/* 写伪装时按当前读数推断单位，与 sd_zone_temp_unit 一致 */
static int zone_unit(const char *zp)
{
    char b[MAXPATH + 8], v[64];
    snprintf(b, sizeof b, "%s/temp", zp);
    if (read_line(b, v, sizeof v) < 0) return 0;   /* 毫度 */
    char *dot = strchr(v, '.');
    if (dot) *dot = 0;
    long n = atol(v);
    if (n >= 2000) return 0;
    if (n >= 150) return 1;
    return 2;
}

static void zones_scan(void)
{
    g_zn = 0;
    g_temp_fail = 0;
    DIR *d = opendir(g_therm);
    if (!d) { g_scanned = 1; return; }
    struct dirent *de;
    while ((de = readdir(d)) && g_zn < MAXZ) {
        if (strncmp(de->d_name, g_zone_pref, strlen(g_zone_pref))) continue;
        zone_t *z = &g_z[g_zn];
        snprintf(z->path, sizeof z->path, "%s/%s", g_therm, de->d_name);
        char tp[MAXPATH + 8];
        snprintf(tp, sizeof tp, "%s/type", z->path);
        if (read_line(tp, z->type, sizeof z->type) < 0) continue;
        z->cls = cls_of(z->type);
        g_zn++;
    }
    closedir(d);
    g_scanned = 1;
    g_spoof_force = 1;   /* 重扫后节点可能变了，伪装必须重做一遍 */
    log_msg("D", "scan", "温区 %d 个", g_zn);
}

/* ------------------------------------------------------------------ 电池 */

static const char *PS_NODES[] = { "battery", "mtk-battery", "mtk-gauge", "bms", NULL };

static int ps_attr(const char *attr, char *out, size_t n)
{
    for (int i = 0; PS_NODES[i]; i++) {
        char p[MAXPATH + 96];
        snprintf(p, sizeof p, "%s/%s/%s", g_ps, PS_NODES[i], attr);
        if (read_line(p, out, n) == 0) return 0;
    }
    return -1;
}

static int batt_status(char *out, size_t n)
{
    if (ps_attr("status", out, n) == 0) return 0;
    snprintf(out, n, "Unknown");
    return -1;
}

/* 与 sd_batt_temp_v 一致：四个 temp 节点，再退到 uevent 的 TEMP= */
static int batt_temp_ps(void)
{
    char b[128], p[MAXPATH + 96];
    for (int i = 0; PS_NODES[i]; i++) {
        snprintf(p, sizeof p, "%s/%s/temp", g_ps, PS_NODES[i]);
        if (read_line(p, b, sizeof b) < 0) continue;
        int v = temp_norm(b);
        if (v >= 10 && v <= 120) return v;
    }
    for (int i = 0; PS_NODES[i]; i++) {
        snprintf(p, sizeof p, "%s/%s/uevent", g_ps, PS_NODES[i]);
        FILE *f = fopen(p, "r");
        if (!f) continue;
        while (fgets(b, sizeof b, f)) {
            if (!strncmp(b, "TEMP=", 5)) {
                int v = temp_norm(b + 5);
                if (v >= 10 && v <= 120) { fclose(f); return v; }
            }
        }
        fclose(f);
    }
    /* 不要退到热区去读：电池温区伪装就是把假值挂到热区 temp 上，退过去会读到自己
     * 写进去的 30℃，于是「看起来不用压」→ 卸载 → 下一拍读到真实值 → 再挂，
     * 每两拍反复挂载卸载。3.2.47 加过这个兜底，3.2.48 撤掉。 */
    return -1000;
}/* ------------------------------------------------------------------ 哨兵 */

/* 电池类温区分三档：0 = 电芯本体，1 = 其它 batt*，2 = 连接器/充电侧。
 * 一加/OPPO 上 batt-therm 挂在电池连接器旁，比电芯 NTC 高 8~12℃，
 * 直接当电池用会让 real 虚高、壳温目标算高，还容易顶到系统温度墙。 */
static int batt_rank(const char *t)
{
    if (!t || !*t) return 9;
    if (strstr(t, "therm") || strstr(t, "conn") || strstr(t, "chg")) return 2;
    if (!strcasecmp(t, "battery") || !strcasecmp(t, "batt")) return 0;
    return 1;
}

static int pick_batt_zone(int *zi)
{
    int best = -1, bestr = 9;
    for (int i = 0; i < g_zn; i++) {
        if (g_z[i].cls != C_BATTERY) continue;
        if (is_hot_load(g_z[i].type)) continue;
        if (zone_temp(&g_z[i]) < -100) continue;
        int r = batt_rank(g_z[i].type);
        if (r < bestr) { bestr = r; best = i; if (r == 0) break; }
    }
    if (best < 0) return -1;
    *zi = best;
    return 0;
}

/* 1 = 本次 real 取自电量计（温区判为连接器侧或温区不可用），遥测里的 zone 要跟着改 */
static int g_batt_ps;

/* 与 sd_batt_best_v 一致：温区值与电量计值都在合理区间时优先温区，
 * 但温区明显高于电量计（连接器侧）时改用电量计。 */
static int batt_best(int zi, int *out)
{
    int zv = -1000, pv = -1000;
    g_batt_ps = 0;
    if (zi >= 0) {
        zv = zone_temp(&g_z[zi]);
        if (zv < 8 || zv > 90) zv = -1000;
    }
    pv = batt_temp_ps();
    if (pv >= 5 && pv <= 80) { /* keep */ } else pv = -1000;

    if (zv > -100 && pv > -100) {
        if (batt_rank(g_z[zi].type) > 0 && zv - pv > 8) { g_batt_ps = 1; *out = pv; return 0; }
        *out = zv;
        return 0;
    }
    if (zv > -100) { *out = zv; return 0; }
    if (pv > -100) { g_batt_ps = 1; *out = pv; return 0; }
    return -1;
}

static int pick_sentinel(int *zi, int *cls_out)
{
    static const int PASSES[] = { C_BATTERY, C_BOARD, C_OTHER, -1 };
    for (int p = 0; PASSES[p] >= 0; p++) {
        for (int i = 0; i < g_zn; i++) {
            if (g_z[i].cls != PASSES[p]) continue;
            if (is_hot_load(g_z[i].type)) continue;
            if (zone_temp(&g_z[i]) < -100) continue;
            *zi = i;
            if (cls_out) *cls_out = g_z[i].cls;
            return 0;
        }
    }
    /* 最后一轮：热点也认，总比没有哨兵强 */
    for (int i = 0; i < g_zn; i++) {
        if (!is_hot_load(g_z[i].type)) continue;
        if (g_z[i].cls == C_CORE || g_z[i].cls == C_SHELL) continue;
        if (zone_temp(&g_z[i]) < -100) continue;
        *zi = i;
        if (cls_out) *cls_out = g_z[i].cls;
        return 0;
    }
    return -1;
}

static int batt_spoof_on(void)
{
    return g_c.batt_spoof >= 20 && g_c.batt_spoof <= 45;
}

/* 哨兵温度：电池伪装开着时必须读电量计，否则读到的就是自己写进去的假值 */
static int sentinel_temp(int zi, int *out)
{
    if (zi < 0) return -1;
    if (g_z[zi].cls == C_BATTERY) {
        if (batt_spoof_on()) {
            int v = batt_temp_ps();
            if (v > -100) { *out = v; return 0; }
        }
        return batt_best(zi, out);
    }
    int v = zone_temp(&g_z[zi]);
    if (v < -100) return -1;
    *out = v;
    return 0;
}

/* ------------------------------------------------------------------ 伪装 */

static char g_spoof_dir[MAXPATH] = "/dev/qc";

/* 确保伪装落点可用；返回实际目录 */
static const char *spoof_dir(void)
{
    const char *env = getenv("SD_SPOOF_DIR");
    if (env && *env) {
        mkdir_p(env);
        chmod(env, 0700);
        if (access(env, W_OK) == 0) return env;
    }
    mkdir_p(g_spoof_dir);
    chmod(g_spoof_dir, 0700);
    if (access(g_spoof_dir, W_OK) == 0) return g_spoof_dir;
    return g_run;
}

static int spoof_one(zone_t *z, int celsius)
{
    int unit = zone_unit(z->path);
    int ms = unit == 1 ? celsius * 10 : (unit == 2 ? celsius : celsius * 1000);

    char target[MAXPATH + 8];
    snprintf(target, sizeof target, "%s/temp", z->path);
    umount2(target, MNT_DETACH);

    const char *base = strrchr(z->path, '/');
    base = base ? base + 1 : z->path;
    const char *sd = spoof_dir();

    char tf[MAXPATH + 64], body[24];
    snprintf(body, sizeof body, "%d\n", ms);
    snprintf(tf, sizeof tf, "%s/%s.temp", sd, base);
    if (write_str(tf, body) < 0) {
        snprintf(tf, sizeof tf, "%s/%s.temp", g_run, base);
        if (write_str(tf, body) < 0) return -1;
    }
    chmod(tf, 0644);
    if (mount(tf, target, NULL, MS_BIND, NULL) < 0) return -1;
    return 0;
}

/* core 分类完全没命中时（部分机型的 type 名不规范），放宽到"非电池/非板级/非壳温" */
static int scope_fallback(int scope, int sent)
{
    if (scope != SC_CORE) return 0;
    for (int i = 0; i < g_zn; i++) {
        if (i == sent) continue;
        if (in_scope(g_z[i].type, SC_CORE)) return 0;
    }
    return 1;
}

/* 作用域内是否全已达到目标值（稳态下就不用反复 umount/mount） */
static int spoof_satisfied(int scope, int celsius, int *total)
{
    int ok = 0, need = 0, sent = -1;
    pick_sentinel(&sent, NULL);
    int fallback = scope_fallback(scope, sent);
    for (int i = 0; i < g_zn; i++) {
        zone_t *z = &g_z[i];
        if (scope != SC_BATT && i == sent) continue;
        int in = in_scope(z->type, scope);
        if (!in && fallback && fallback_ok(z->type)) in = 1;
        if (!in) continue;
        int t = zone_temp(z);
        if (t < -100) continue;
        need++;
        if (t == celsius) ok++;
    }
    if (total) *total = need;
    return need > 0 && ok == need;
}

static int spoof_apply(int scope, int celsius, int quiet)
{
    if (celsius < 20 || celsius > 100) {
        log_msg("E", "thermal", "伪温度超出合理范围(20-100℃): %d", celsius);
        return -1;
    }
    if (scope == SC_BATT && celsius > 45) {
        log_msg("E", "thermal", "电池伪装上限 45℃: %d", celsius);
        return -1;
    }
    if (g_zn == 0) zones_scan();

    int total = 0;
    if (!g_spoof_force && g_spoof_ok[scope] && g_spoof_val[scope] == celsius &&
        spoof_satisfied(scope, celsius, &total)) {
        return 0;
    }

    int prev = g_spoof_val[scope] ? g_spoof_val[scope] : -1;
    int sent = -1;
    pick_sentinel(&sent, NULL);
    int fallback = scope_fallback(scope, sent);

    int hit = 0, fail = 0;
    for (int i = 0; i < g_zn; i++) {
        zone_t *z = &g_z[i];
        if (scope != SC_BATT && i == sent) continue;
        int in = in_scope(z->type, scope);
        if (!in && fallback && fallback_ok(z->type)) in = 1;
        if (!in) continue;
        int t = zone_temp(z);
        if (t < -100) continue;
        if (t == celsius) { hit++; continue; }
        if (spoof_one(z, celsius) == 0) hit++;
        else fail++;
    }

    const char *sn = scope == SC_CORE ? "core" : (scope == SC_NONCORE ? "noncore" : "batt");
    if (hit > 0) {
        g_spoof_val[scope] = celsius;
        g_spoof_ok[scope] = 1;
        /* 只有目标值变了才打日志，否则每轮刷屏 */
        if (!quiet || prev != celsius)
            log_msg("I", "thermal", "伪装 %s → %d℃，命中 %d，失败 %d", sn, celsius, hit, fail);
    } else {
        g_spoof_ok[scope] = 0;
        g_spoof_val[scope] = celsius;   /* 记住这次尝试，下一轮同值不再重复告警 */
        if (prev != celsius)
            log_msg("W", "thermal", "伪装 %s → %d℃ 未命中任何节点（失败 %d）", sn, celsius, fail);
    }
    g_spoof_force = 0;
    return hit > 0 ? 0 : -1;
}

static void spoof_clear(void)
{
    for (int i = 0; i < g_zn; i++) {
        char p[MAXPATH + 8];
        snprintf(p, sizeof p, "%s/temp", g_z[i].path);
        umount2(p, MNT_DETACH);
    }
    for (int s = 0; s < 5; s++) { g_spoof_ok[s] = 0; g_spoof_val[s] = 0; }
}

static void spoof_clear_scope(int scope)
{
    int n = 0;
    for (int i = 0; i < g_zn; i++) {
        if (!in_scope(g_z[i].type, scope)) continue;
        char p[MAXPATH + 8];
        snprintf(p, sizeof p, "%s/temp", g_z[i].path);
        if (umount2(p, MNT_DETACH) == 0) n++;
    }
    g_spoof_ok[scope] = 0;
    if (n > 0) log_msg("D", "thermal", "撤销作用域 %d 伪装，解除 %d 个节点", scope, n);
}

/* ------------------------------------------------------------------ 壳温模拟 */

/* 与 sd_shell_emul 一致：写 shell 类节点的 emul_temp，再补 /proc/shell-temp */
static int g_emul_last = -1;

static void shell_emul_reset(void) { g_emul_last = -1; }

/* /proc/shell-temp 的格式：idx（0 1234）/ name（shell_front:1234）/ plain（1234）。
 * 三种都是真机见过的；写错格式等于没写，而外壳只看「写成功」会报假绿。
 * 探测一次后缓存；文件不存在时保留 -1，下次再试。 */
static int g_shell_fmt = -1;
static void shell_fmt_detect(void)
{
    if (g_shell_fmt >= 0) return;
    FILE *f = fopen(g_shellproc, "r");
    if (!f) return;
    char b[128] = "";
    if (!fgets(b, sizeof b, f)) { fclose(f); g_shell_fmt = 0; return; }
    fclose(f);
    if (strchr(b, ':')) { g_shell_fmt = 1; return; }
    char *p = b;
    while (*p && !isdigit((unsigned char)*p)) p++;
    char *q = p;
    while (isdigit((unsigned char)*q)) q++;
    if (q > p && *q && isspace((unsigned char)*q)) g_shell_fmt = 0;
    else if (q > p) g_shell_fmt = 2;
    else g_shell_fmt = 0;
}

static void shell_emul(int celsius)
{
    if (celsius == g_emul_last) return;
    g_emul_last = celsius;

    int ms = celsius * 1000, n = 0, ps = 0;
    for (int i = 0; i < g_zn; i++) {
        if (g_z[i].cls != C_SHELL) continue;
        char p[MAXPATH + 16];
        snprintf(p, sizeof p, "%s/emul_temp", g_z[i].path);
        if (access(p, W_OK) != 0) continue;
        char b[24];
        snprintf(b, sizeof b, "%d\n", ms);
        if (write_str(p, b) == 0) n++;
    }
    /* 与 sd_shell_emul 一致：/proc/shell-temp 没有「写 0 = 关闭模拟」的语义，
     * 写 0 会被读成 0℃，插电头几秒进低温保护（锁 5V/500mA）。关闭时干脆不写，
     * 交还驱动自己更新；写死 30℃ 又会让节点永久停在假值。 */
    if (celsius != 0 && access(g_shellproc, W_OK) == 0) {
        shell_fmt_detect();
        char b[256];
        size_t o = 0;
        if (g_shell_fmt == 1) {
            snprintf(b, sizeof b, "shell_front:%d\nshell_frame:%d\nshell_back:%d\n",
                     ms, ms, ms);
        } else if (g_shell_fmt == 2) {
            snprintf(b, sizeof b, "%d\n", ms);
        } else {
            /* 一次写完：逐条重定向到普通文件时后一条会截断前一条，只剩最后一行 */
            for (int t = 0; t <= 9; t++)
                o += snprintf(b + o, sizeof b - o, "%d %d\n", t, ms);
        }
        if (write_str(g_shellproc, b) == 0) ps = 1;
    }

    if (celsius == 0) g_emul_ok = 1;
    else if (n > 0 || ps > 0) {
        g_emul_ok = 1;
        /* 写进去不等于生效：回读一次壳温，差超过 2℃ 说明被别的写者盖掉或
         * 节点没接受。只记 D 级，不改 g_emul_ok —— 有的机型 temp 更新有延迟，
         * 拿它当失败判据会误报「写入失败」。 */
        int mx = -1000;
        for (int i = 0; i < g_zn; i++) {
            if (g_z[i].cls != C_SHELL) continue;
            int t = zone_temp(&g_z[i]);
            if (t > mx) mx = t;
        }
        if (mx > -100) {
            int d = mx - celsius;
            if (d < 0) d = -d;
            if (d > 2)
                log_msg("D", "thermal", "壳温回读 %d℃ 与目标 %d℃ 差 %d℃，模拟可能没生效",
                        mx, celsius, d);
        }
    } else {
        g_emul_ok = 0;
        log_msg("W", "thermal", "壳温节点不可写（无 emul_temp 或权限被拒），目标 %d℃", celsius);
    }
}

/* ------------------------------------------------------------------ 电流墙 */

/* 候选表：MTK 5 + 电池侧 9 + oplus 5 + virtual 3 = 22（非 MTK 17）。
 * 以前 16 够用，是因为漏了 bcc 系；补上之后必须扩容，否则静默截尾。 */
#define MAXCURR 24
static char g_curr_nodes[MAXCURR][MAXPATH];
static int g_curr_n = 0;
static int g_curr_ex = -1;      /* 上一次数到的存在个数，-1 = 还没数过 */
static char g_curr_plat[16];    /* 建表时的平台判定；other/空 = 这张表可能是早产的 */

static void plat_resolve(void)
{
    /* mtk/qcom 认出来就定死；other 多半是启动早期 getprop 还没就绪，不缓存，
     * 试满 8 次还是 other 才认命。与 shell 的 sd_plat_resolve 对齐。 */
    static int tries = 0;
    static time_t t0 = 0;
    if (g_plat[0] && strcmp(g_plat, "other")) return;
    /* 预算按时间窗，不按调用次数：curr_prepare 每 4 轮调一次，8 次大约一分钟
     * 就烧完，启动早期 getprop 还没就绪就直接认命。与 shell 侧统一给 300 秒。 */
    if (!t0) t0 = time(NULL);
    if (time(NULL) - t0 >= 300) return;
    if (tries >= 400) return;
    tries++;
    char b[128] = "";
    FILE *p = popen("getprop ro.soc.manufacturer 2>/dev/null", "r");
    if (p) { if (fgets(b, sizeof b, p)) {} pclose(p); }
    if (strstr(b, "MediaTek") || strstr(b, "MTK")) { snprintf(g_plat, sizeof g_plat, "mtk"); return; }
    if (strstr(b, "Qualcomm")) { snprintf(g_plat, sizeof g_plat, "qcom"); return; }
    b[0] = 0;
    p = popen("getprop ro.board.platform 2>/dev/null", "r");
    if (p) { if (fgets(b, sizeof b, p)) {} pclose(p); }
    if (strstr(b, "mt") || strstr(b, "MT")) snprintf(g_plat, sizeof g_plat, "mtk");
    else if (strstr(b, "sm") || strstr(b, "msm") || strstr(b, "kona") ||
             strstr(b, "taro") || strstr(b, "sun") || strstr(b, "pineapple") ||
             strstr(b, "canoe") || strstr(b, "kalama") || strstr(b, "crow") ||
             strstr(b, "alor"))
        snprintf(g_plat, sizeof g_plat, "qcom");
    else snprintf(g_plat, sizeof g_plat, "other");
}

/* 节点顺序与 _sd_curr_prepare 一致 */
static void curr_prepare(void)
{
    plat_resolve();
    /* 平台从 other 认对之后要重算：表只填一次，第一次填在启动早期会漏掉 MTK
     * 那 5 个节点，之后认对也不补 —— 8 次重试等于空转。与 shell 侧一致。 */
    if (g_curr_n && strcmp(g_curr_plat, g_plat) && strcmp(g_plat, "other")) {
        if (!g_curr_plat[0] || !strcmp(g_curr_plat, "other")) {
            g_curr_n = 0;
            /* 重建不留痕的话，日志里和「压根没重建」长得一样。 */
            log_msg("I", "charge", "平台已认对（%s），候选表按新平台重算", g_plat);
        }
    }
    if (g_curr_n) return;
    snprintf(g_curr_plat, sizeof g_curr_plat, "%s", g_plat);

    /* 顺序即优先级，与 shell 的 _sd_curr_prepare 逐条对齐：MTK 输入侧在最前，
     * 其次电池侧（含 bcc 系），最后 oplus_chg 的 class 链接与 virtual 实名。
     * ColorOS 15/16 的 FCC 落在 bcc_max 上，漏了它亮屏快充会直接判「不支持」。 */
    if (!strcmp(g_plat, "mtk")) {
        const char *mtk[] = {
            "battery/input_current_limit",
            "charger/current_max",
            "mtk-master-charger/current_max",
            "mtk-slave-charger/current_max",
            "mtk-battery/current_max",
            NULL
        };
        for (int i = 0; mtk[i] && g_curr_n < MAXCURR; i++)
            snprintf(g_curr_nodes[g_curr_n++], MAXPATH, "%s/%s", g_ps, mtk[i]);
    }
    const char *base[] = {
        "battery/constant_charge_current_max",
        "battery/constant_charge_current",
        "battery/bcc_current",
        "battery/bcc_max",
        "battery/charge_control_limit",
        "battery/current_max",
        "main/constant_charge_current_max",
        "bms/current_max",
        "usb/current_max",
        NULL
    };
    for (int i = 0; base[i] && g_curr_n < MAXCURR; i++)
        snprintf(g_curr_nodes[g_curr_n++], MAXPATH, "%s/%s", g_ps, base[i]);
    {
        const char *op[] = { "bcc_current", "bcc_max", "normal_current_now",
                             "chg_current_max", "current_max", NULL };
        char p[MAXPATH + 32];
        for (int i = 0; op[i] && g_curr_n < MAXCURR; i++) {
            snprintf(p, sizeof p, "%s/%s", g_oplus, op[i]);
            snprintf(g_curr_nodes[g_curr_n++], MAXPATH, "%s", p);
        }
        const char *vir[] = {
            "/sys/devices/virtual/oplus_chg/battery/bcc_current",
            "/sys/devices/virtual/oplus_chg/battery/chg_current_max",
            "/sys/devices/virtual/oplus_chg/battery/current_max",
            NULL
        };
        for (int i = 0; vir[i] && g_curr_n < MAXCURR; i++)
            snprintf(g_curr_nodes[g_curr_n++], MAXPATH, "%s", vir[i]);
    }
}

/* 候选里真正存在的有几个。启动早期 sysfs 没就绪时是 0，但下一次调用会重新数
 * —— 不存在「缓存空结果」这回事，缓存的是候选路径本身。 */
static int curr_existing(void)
{
    int n = 0;
    for (int i = 0; i < g_curr_n; i++)
        if (access(g_curr_nodes[i], F_OK) == 0) n++;
    return n;
}

/* ------------------------------------------------------------------ 亮屏快充 */

static int scr_node(char *out, size_t n)
{
    const char *rel[] = {
        "/sys/module/oplus_chg/parameters/ignore_screen_state",
        "/sys/module/oplus_chg_v2/parameters/ignore_screen_state",
        "/sys/module/oplus_charge/parameters/ignore_screen_state",
        "/sys/module/oplus_chg/parameters/chg_ignore_screen_state",
        NULL
    };
    for (int i = 0; rel[i]; i++) {
        char p[MAXPATH];
        if (access(rp(rel[i], p, sizeof p), F_OK) == 0) { snprintf(out, n, "%s", p); return 0; }
    }
    return -1;
}

/* 输入侧节点：写它等于改 USB 端口/协议能力，会打断 PD/VOOC 协商。
 * 与 shell 的 sd_scr_is_input 对齐；宁可判「本机不支持」也不碰。 */
static int scr_is_input(const char *p)
{
    return strstr(p, "/usb/") || strstr(p, "/charger/") ||
           strstr(p, "/pc_port/") || strstr(p, "/wireless/") ||
           strstr(p, "input_current_limit");
}

/* 优先级：电池侧 FCC → 电池侧 current_max → 欧加 chg_current_max。
 * chg_current_max 才是欧加真正的充电电流上限；漏掉它会一路落到 usb/current_max
 * （充电器能力值，常见固定 2A），把 2A 当目标反而压功率。
 * 3.0.3 及更早把 usb/current_max 当兜底，实测 OPPO Find X8 60W→37W、
 * 一加 12 停 33W，3.0.4 在 shell 侧删掉了这个候选；C 版这里必须一致。 */
static int scr_fcc_node(char *out, size_t n)
{
    curr_prepare();
    const char *pref[] = { "constant_charge_current_max", "bcc_current", "bcc_max",
                           "normal_current_now", "battery/current_max",
                           "chg_current_max", NULL };
    for (int p = 0; pref[p]; p++) {
        for (int i = 0; i < g_curr_n; i++) {
            if (!strstr(g_curr_nodes[i], pref[p])) continue;
            if (scr_is_input(g_curr_nodes[i])) continue;
            if (access(g_curr_nodes[i], F_OK) == 0) { snprintf(out, n, "%s", g_curr_nodes[i]); return 0; }
        }
    }
    for (int i = 0; i < g_curr_n; i++) {
        const char *q = g_curr_nodes[i];
        if (scr_is_input(q)) continue;
        size_t l = strlen(q);
        /* 长度要按整段后缀算："/current_max" 是 12 字节，"/constant_charge_current" 是 24，
         * 之前写成 11/21，strcmp 永远不等，这条兜底其实一直没生效过。 */
        if ((l > 12 && !strcmp(q + l - 12, "/current_max")) ||
            (l > 24 && !strcmp(q + l - 24, "/constant_charge_current"))) {
            if (access(q, F_OK) == 0) { snprintf(out, n, "%s", q); return 0; }
        }
    }
    return -1;
}

static int scr_read_ma(const char *path, int *ma)
{
    int v;
    if (read_int(path, &v) < 0) return -1;
    if (v < 0) return -1;
    *ma = v > 100000 ? v / 1000 : v;
    return 0;
}

/* 记下息屏时的正常 FCC，作为亮屏接管的目标 */
static void scr_learn(void)
{
    char fcc[MAXPATH];
    int v = 0;
    if (scr_fcc_node(fcc, sizeof fcc) < 0) return;
    if (scr_read_ma(fcc, &v) < 0) return;
    /* 与 shell 的 sd_scr_learn 2500 对齐：低于 2.5A 多半是驱动已经压过流，
     * 学成基准会让亮屏接管一路按低值写，越提越低。 */
    if (v < 2500) return;
    if (v > 12000) v = 12000;

    int old = 0;
    char b[32];
    if (read_line(g_fcc_norm, b, sizeof b) == 0) old = atoi(b);
    if (v > old) {
        snprintf(b, sizeof b, "%d\n", v);
        write_str(g_fcc_norm, b);
    }
}

/* 0=有目标 2=还没基准 */
static int scr_target(int *tgt)
{
    char b[32];
    if (read_line(g_fcc_norm, b, sizeof b) < 0) return 2;
    int n = atoi(b);
    if (n <= 0) return 2;
    if (n > 12000) n = 12000;
    /* 不看电池温度：亮屏就按息屏学到的峰值顶回去 */
    *tgt = n;
    return *tgt >= 500 ? 0 : 2;
}

static void scr_release(void)
{
    /* 退出（拔线/关模式）时按原值还原。
     * 电流类节点先看现状：驱动已经放宽（息屏边界/温控回收）就别拿旧值压回去，
     * 与 shell 的 sd_scr_release 一致；开关型参数（ignore_screen_state 的 0/1）照常还原。 */
    FILE *f = fopen(g_scr_orig, "r");
    if (f) {
        char line[400];
        while (fgets(line, sizeof line, f)) {
            char *bar = strchr(line, '|');
            if (!bar) continue;
            *bar = 0;
            char *val = bar + 1;
            char *e = val + strlen(val);
            while (e > val && (e[-1] == '\n' || e[-1] == '\r')) *--e = 0;
            if (!line[0] || !val[0]) continue;
            if (access(line, F_OK) != 0) continue;
            int orig = atoi(val);
            if (orig >= 100) {              /* 电流量级才做放宽判断 */
                int now = 0;
                if (read_int(line, &now) == 0 && now > orig) continue;
            }
            write_str(line, val);
        }
        fclose(f);
        unlink(g_scr_orig);
    }
    g_scr_on = 0;
    g_scr_way_s[0] = 0;
    unlink(g_scr_way);
}

static int scr_active(void) { return g_scr_on || access(g_scr_orig, F_OK) == 0; }

static void scr_save_orig(const char *path, const char *raw)
{
    if (access(g_scr_orig, F_OK) == 0) return;
    char line[400];
    int n = snprintf(line, sizeof line, "%s|%s\n", path, raw);
    write_str(g_scr_orig, line);
    (void)n;
}

/* 0 成功；2 没基准；3 偏热；1 不支持 */
static int scr_apply(void)
{
    char node[MAXPATH];
    if (scr_node(node, sizeof node) == 0) {
        if (access(g_scr_orig, F_OK) != 0) {
            char raw[32] = "";
            read_line(node, raw, sizeof raw);
            if (raw[0]) scr_save_orig(node, raw);
        }
        if (write_str(node, "1\n") < 0) return 1;
        int v = 0;
        if (read_int(node, &v) < 0) return 1;
        if (v != 1) return 1;
        g_scr_on = 1;
        snprintf(g_scr_way_s, sizeof g_scr_way_s, "kernel");
        write_str(g_scr_way, "kernel\n");
        unlink(g_scr_fail);
        return 0;
    }

    char fcc[MAXPATH];
    if (scr_fcc_node(fcc, sizeof fcc) < 0) return 1;
    /* 息屏也走同一条写回逻辑：驱动在息屏边界会重算 FCC，热管理也可能顺手压下来 */

    int tgt = 0;
    int rc = scr_target(&tgt);
    if (rc == 3) return 3;
    if (rc != 0) return 2;

    int cur = 0;
    if (scr_read_ma(fcc, &cur) < 0) return 1;
    /* 单位看节点原始量级，别看归一后的 cur：cur 已经是 mA，拿它判永远不成立，
     * 对 µA 节点就会写进 3000（=3mA），接管等于没接管。 */
    char raw[32] = "";
    read_line(fcc, raw, sizeof raw);
    int ua = atoi(raw) > 100000;
    g_scr_cur = cur;
    {
        const char *base = strrchr(fcc, '/');
        snprintf(g_scr_node, sizeof g_scr_node, "%s", base ? base + 1 : fcc);
    }
    if (cur >= tgt) {
        g_scr_on = 1;
        snprintf(g_scr_way_s, sizeof g_scr_way_s, "fcc");
        write_str(g_scr_way, "fcc\n");
        unlink(g_scr_fail);
        return 0;
    }
    /* 死区：离目标不到 25% 不写。驱动自己也在按温度和电压动态算 FCC，
     * 贴着目标值来回覆盖，电流就在两档之间反复跳，曲线成锯齿。 */
    if (cur >= tgt * 3 / 4) {
        g_scr_on = 1;
        snprintf(g_scr_way_s, sizeof g_scr_way_s, "fcc");
        write_str(g_scr_way, "fcc\n");
        unlink(g_scr_fail);
        return 0;
    }

    if (access(g_scr_orig, F_OK) != 0) {
        /* 复用上面为判断单位读过的同一份原文，不再重读节点 */
        if (!raw[0]) snprintf(raw, sizeof raw, "%d", cur);
        scr_save_orig(fcc, raw);
    }
    char b[32];
    snprintf(b, sizeof b, "%d\n", ua ? tgt * 1000 : tgt);
    if (write_str(fcc, b) < 0) return 1;

    int back = 0;
    if (scr_read_ma(fcc, &back) < 0) return 1;
    if (back < tgt * 8 / 10) return 1;
    g_scr_on = 1;
    snprintf(g_scr_way_s, sizeof g_scr_way_s, "fcc");
    write_str(g_scr_way, "fcc\n");
    unlink(g_scr_fail);
    return 0;
}

static long g_scr_fail_at = 0;      /* 上一次记「本机不支持」的时刻 */

static void scr_tick(void)
{
    static char logged[16] = "";

    if (!strcmp(g_c.temp_mode, "off")) {
        if (scr_active()) {
            scr_release();
            logged[0] = 0;
            log_msg("I", "charge", "亮屏快充：已退出，屏幕状态恢复");
        }
        return;
    }

    char st[32];
    batt_status(st, sizeof st);
    if (!strcmp(st, "Full")) {
        /* 满电时系统自己就在收电流，接管/解除都没意义；也不能算「本机不支持」，
         * 否则插着线满电放一夜，日志被这条 W 淹掉。 */
        if (scr_active()) { scr_release(); logged[0] = 0; }
        return;
    }
    if (strcmp(st, "Charging")) {
        if (scr_active()) { scr_release(); logged[0] = 0; }
        return;
    }

    if (!g_screen_on) {
        /* 息屏只学基准，不写任何节点：驱动在息屏边界会自己把 FCC 放到协议峰值，
         * 模块这时候回写等于替驱动踩刹车（2.9.73~3.0.4 的老 bug，实测 60W 掉 30W）。
         * 内核参数那条一写就是「永久忽略屏幕」，息屏必须还原给驱动。 */
        scr_learn();
        char node[MAXPATH];
        if (scr_node(node, sizeof node) == 0 && scr_active()) { scr_release(); logged[0] = 0; }
        return;
    }

    /* 不设温度闸：亮屏就接管，直到没在充电为止 */

    switch (scr_apply()) {
        case 0: {
            g_scr_fail_at = 0;      /* 这次成功，下次失败要立刻记 */
            if (strcmp(g_scr_way_s, logged)) {
                if (!strcmp(g_scr_way_s, "kernel"))
                    log_msg("I", "charge", "亮屏快充：已接管（内核 ignore_screen_state）");
                else {
                    char b[32] = "";
                    read_line(g_fcc_norm, b, sizeof b);
                    log_msg("I", "charge",
                            "亮屏快充：已接管（回写 FCC，目标 %smA，节点 %s 实读 %dmA）",
                            b[0] ? b : "?", g_scr_node[0] ? g_scr_node : "?", g_scr_cur);
                }
                snprintf(logged, sizeof logged, "%s", g_scr_way_s);
            }
            break;
        }
        case 2:
            if (g_screen_on && strcmp(logged, "wait")) {
                log_msg("I", "charge", "亮屏快充：还没有基准值，先息屏充一次再亮屏");
                snprintf(logged, sizeof logged, "wait");
            }
            break;
        default:
            /* 息屏时失败不落「本机不支持」：节点偶尔读不到，落盘后要等重启才恢复 */
            if (scr_active()) scr_release();
            if (g_screen_on) {
                /* 状态变了记一条；一直不支持就每 30 分钟兜底一条 ——
                 * 按轮记会把日志占满（实测 78 条），只记一次又会让后来的人
                 * 以为这事早就过去了。 */
                long now = (long)time(NULL);
                if (strcmp(logged, "fail") || now - g_scr_fail_at >= 1800) {
                    log_msg("W", "charge", "亮屏快充：本机不支持（无屏幕状态参数，FCC 也写不进去）");
                    snprintf(logged, sizeof logged, "fail");
                    g_scr_fail_at = now;
                }
                write_str(g_scr_fail, "1\n");
            }
            break;
    }
}

/* -------------------------------------------------------------- cool_down */
/*
 * cool_down 是 OPlus 的亮屏降流标记：灭屏 0，亮屏 3~13，与温度无关
 * （实测电池 33.8℃ 照样跳到 7）。它是「结果」，不是开关。
 *
 * 3.0~3.1.12 这里往它写过 0（"降流解除"），三次实测全是净损失：
 *   PKB110 写 2→0：18W → 9.7W，一路抖到 6W
 *   PKX110 写 0→1：32W → 9W，tech 7→14
 *   PJD110 写 3→0：33.6W → 2.2W，随后 45 分钟没回到 10W 以上
 *     （同一秒 vusb 8V→5.15V、imax 2.00A→0.50A、vooc 1→0、type→Unknown，
 *      也就是写入这个动作让驱动重选档、重走协议协商，只能拔插线恢复）。
 * 对照组在同一分钟里：驱动自己把 cool_down 清到 0 时功率 31.5W 正常 ——
 * 同一个值、同一台机器，差别只在"谁写的"。所以这里只读不写。
 */

static char g_cool_path[MAXPATH];
static int g_cool_none = 0;
static int g_cool_logged = -99;      /* 上一次记下的档位，-99 = 还没记过 */

static int cool_node(char *out, size_t n)
{
    if (g_cool_none) return -1;
    if (g_cool_path[0] && access(g_cool_path, F_OK) == 0) {
        snprintf(out, n, "%s", g_cool_path);
        return 0;
    }
    static const char *cand[] = {
        "/sys/class/oplus_chg/battery/cool_down",
        "/sys/class/oplus_chg/battery/oplus_cool_down",
        "/sys/class/oplus_chg/charger/cool_down",
        NULL
    };
    for (int i = 0; cand[i]; i++) {
        char p[MAXPATH + 96];
        snprintf(p, sizeof p, "%s%s", g_sys, cand[i]);
        if (access(p, F_OK) == 0) {
            snprintf(g_cool_path, sizeof g_cool_path, "%s", p);
            snprintf(out, n, "%s", p);
            return 0;
        }
    }
    g_cool_none = 1;
    return -1;
}

/* 电池侧功率（W）。读不到返回 -1，调用方按 0 处理。 */
static int cells_count(void);   /* 定义在文件后部 */

static long cool_pwr_w(void)
{
    long v = 0;
    if (ps_num("voltage_now", &v) != 0 || v <= 0) return -1;
    long i = chg_current();
    if (i == 0) return -1;
    if (i < 0) i = -i;
    v = uv_norm(v);
    /* 双电芯机型的 voltage_now 报单芯、current_now 报串联电流，直接相乘只有实际一半。
     * 电压已是整包口径（≥6V）就不再乘，避免重复。 */
    long n = 1;
    if (v < 6000000) {
        int c = cells_count();
        if (c >= 2) n = c;
    }
    return i * v / 1000000000000LL * n;
}

/* 把写下去的 0 还原成原值；没有备份就什么都不做。 */
static void cool_restore(void)
{
    if (!f_exists(g_cool_orig)) return;
    char line[400] = "";
    if (read_line(g_cool_orig, line, sizeof line) == 0) {
        char *b1 = strchr(line, '|');
        if (b1) {
            *b1 = 0;
            char *val = b1 + 1;
            char *b2 = strchr(val, '|');
            if (b2) *b2 = 0;
            if (line[0] && val[0] && access(line, F_OK) == 0) {
                char v[32];
                snprintf(v, sizeof v, "%s\n", val);
                write_str(line, v);
            }
        }
    }
    unlink(g_cool_orig);
    g_cool_logged = 999;   /* 强制下一次重新记录 */
}

/* cool_down 是「结果」不是开关：驱动只在屏幕状态变化时重算，被压在 2 档后不会
 * 自己回 0，亮屏充电就停在 6~9W。3.0.x 无条件写 0，多数机器立刻满速；3.1.13 实测
 * 到反例（PKB110 18W→9.7W、PJD110 33.6W→2.2W，只能拔插线恢复）改成只读，代价是
 * 这类机器一直卡在 7W。这里只在确实被降流时写，写完 20 秒复查功率，反噬就回退并
 * 本次开机拉黑；原值落盘，cool off 与卸载都会还原。 */
static void cool_tick(void)
{
    char node[MAXPATH];

    /* 电压红线锁存期间不碰 cool_down：此时要最少干预，再写一次可能把上限重新抬开 */
    if (f_exists(g_ovp_hold)) return;

    if (cool_node(node, sizeof node) < 0) {
        if (g_cool_logged != -1) {
            log_msg("W", "charge", "cool_down：本机没有这个节点，跳过");
            g_cool_logged = -1;
        }
        return;
    }

    char st[32];
    batt_status(st, sizeof st);
    if (strcmp(st, "Charging") && strcmp(st, "Full")) return;

    int cur = 0;
    if (read_int(node, &cur) < 0) {
        /* 节点在、读不到：以前是静默 return，日志里看不出「根本没在管」 */
        if (g_cool_logged != -2) {
            log_msg("W", "charge", "cool_down 节点存在但读不到（%s），降流状态未知", node);
            g_cool_logged = -2;
        }
        return;
    }

    int on = g_c.cool_unlock;
    /* cool.bad 内容：`uptime|连续失败次数`。只在同一次开机内有效（重启后 uptime 归零
     * 即作废），且连续失败 3 次才真正拉黑：实测系统会反复把 cool_down 写回 3/6，
     * 一次复查没起来就整机放弃，等于把本来能用的解锁废掉。 */
    int bad = 0;
    int bad_n = 0;
    if (f_exists(g_cool_bad)) {
        char bl[64] = "";
        long bat = 0;
        if (read_line(g_cool_bad, bl, sizeof bl) == 0) {
            char *sep = strchr(bl, '|');
            bat = strtol(bl, NULL, 10);
            if (sep) bad_n = (int)strtol(sep + 1, NULL, 10);
            if (bad_n < 0) bad_n = 0;
        }
        long nowb = up_ticks();
        if (nowb < bat) {
            unlink(g_cool_bad);           /* 重启过，作废 */
            bad_n = 0;
        } else if (bad_n >= 3) {
            bad = 1;
        }
    }

    /* 复查上一轮写入：20 秒后功率没起来（或更差）就回退。
     * 分清两种失败：系统重压（cool_down 又被写成非 0）不计失败、冷却重试；
     * 只有"我们写的 0 还在、功率却没起来"才算节点没用，连续 3 次才拉黑。 */
    if (f_exists(g_cool_orig) && !bad) {
        char line[400] = "", *p = NULL, *o = NULL, *at = NULL, *pv = NULL;
        long prevp = 0;
        if (read_line(g_cool_orig, line, sizeof line) == 0) {
            p = line;
            char *b1 = strchr(p, '|');
            if (b1) {
                *b1 = 0;
                o = b1 + 1;
                char *b2 = strchr(o, '|');
                if (b2) {
                    *b2 = 0;
                    at = b2 + 1;
                    char *b3 = strchr(at, '|');
                    if (b3) { *b3 = 0; pv = b3 + 1; }
                }
            }
        }
        long atn = at ? strtol(at, NULL, 10) : 0;
        if (pv) prevp = strtol(pv, NULL, 10);
        long now = up_ticks();

        if (now < atn) {
            /* 重启过，uptime 归零：这次写入的结果已经无从判断，直接还原 */
            char keep[16] = "?";
            if (o) snprintf(keep, sizeof keep, "%s", o);
            cool_restore();
            log_msg("I", "charge", "降流解锁：重启前进过 cool_down，已还原原值 %s", keep);
            return;
        } else if (now - atn >= 20) {
            long pwr = cool_pwr_w();
            if (pwr < 0) pwr = 0;
            if (pwr < prevp + 2) {
                /* 读当前档位：非 0 说明系统已重新压制，我们的 0 被覆盖，不是节点无效 */
                char rb[24] = "";
                long cur2 = 0;
                int cur_ok = 0;
                if (read_line(node, rb, sizeof rb) == 0) {
                    char *e = NULL;
                    cur2 = strtol(rb, &e, 10);
                    if (e != rb && cur2 >= 0) cur_ok = 1;
                }
                if (cur_ok && cur2 != 0) {
                    char b[32];
                    snprintf(b, sizeof b, "%ld|60\n", now);
                    write_str(g_cool_wait, b);
                    unlink(g_cool_orig);
                    log_msg("I", "charge",
                            "降流解锁：系统把档位重压回 %ld（%ldW→%ldW），冷却 60 秒再试",
                            cur2, prevp, pwr);
                    return;
                }
                char keep[16] = "?";
                if (o) snprintf(keep, sizeof keep, "%s", o);
                bad_n++;
                cool_restore();
                {
                    char b[48];
                    snprintf(b, sizeof b, "%ld|%d\n", now, bad_n);
                    write_str(g_cool_bad, b);
                }
                if (bad_n >= 3) {
                    bad = 1;
                    log_msg("W", "charge",
                            "降流解锁：写入后功率没起来（%ldW→%ldW，连续 %d 次），已还原 cool_down=%s，本次开机不再尝试",
                            prevp, pwr, bad_n, keep);
                } else {
                    char b[32];
                    snprintf(b, sizeof b, "%ld|120\n", now);
                    write_str(g_cool_wait, b);
                    log_msg("W", "charge",
                            "降流解锁：写入后功率没起来（%ldW→%ldW，第 %d/3 次），已还原 cool_down=%s，2 分钟后再试",
                            prevp, pwr, bad_n, keep);
                }
                return;
            }
            unlink(g_cool_orig);
            unlink(g_cool_bad);
            bad_n = 0;
            log_msg("I", "charge", "降流解锁生效：%ldW→%ldW", prevp, pwr);
        }
    }

    if (cur == g_cool_logged) return;
    if (cur > 0) {
        int bt = batt_temp_ps();
        log_msg("I", "charge", "cool_down=%d（亮屏降流档位，电池 %d℃ 壳温 %s）",
                cur, bt >= 0 ? bt : -1, g_tl_out[0] ? g_tl_out : "-");
    } else {
        log_msg("I", "charge", "cool_down=0（当前没被降流）");
    }
    g_cool_logged = cur;

    if (cur == 0 || !on || bad) return;
    if (f_exists(g_cool_orig)) return;

    /* 电池真到 45℃ 以上就不动它：降流是对的，替它解降流只会更热 */
    int bt = batt_temp_ps();
    if (bt < 0) bt = 0;
    if (bt >= 45) return;

    /* 只在确实被降流时写：电流已经 2.5A 以上说明没被压，写它反而触发重选档 */
    long iab = chg_current();
    if (iab < 0) iab = -iab;
    if (iab >= 2500000) return;

    long pwr = cool_pwr_w();
    if (pwr < 0) pwr = 0;
    if (pwr >= 15) return;

    /* 冷却中不写：系统重压后立刻再写只会和它的重算节拍互相打架。
     * 文件内容 `写入uptime|冷却秒数`，跨开机（now < at）自动作废。 */
    if (f_exists(g_cool_wait)) {
        char wl[48] = "";
        long wat = 0, wcd = 60;
        if (read_line(g_cool_wait, wl, sizeof wl) == 0) {
            char *sep = strchr(wl, '|');
            wat = strtol(wl, NULL, 10);
            if (sep) {
                wcd = strtol(sep + 1, NULL, 10);
                if (wcd <= 0) wcd = 60;
            }
        }
        long noww = up_ticks();
        if (noww < wat) {
            unlink(g_cool_wait);          /* 重启过，作废 */
        } else if (noww - wat < wcd) {
            return;
        } else {
            unlink(g_cool_wait);
        }
    }

    char b[32];
    snprintf(b, sizeof b, "0\n");
    if (write_str(node, b) == 0) {
        char line[400];
        snprintf(line, sizeof line, "%s|%d|%ld|%ld\n", node, cur, (long)up_ticks(), pwr);
        write_str(g_cool_orig, line);
        g_cool_logged = 0;   /* 刚写下去的就是 0，下一轮别再当成档位变化 */
        log_msg("I", "charge",
                "降流解锁：cool_down %d → 0（电池 %d℃ 电流 %ldmA 功率 %ldW），20 秒后复查",
                cur, bt, iab / 1000, pwr);
    } else if (g_cool_logged != -3) {
        g_cool_logged = -3;
        log_msg("W", "charge", "降流解锁失败：%s 写不进去", node);
    }
}

/* ---------------------------------------------------------------- 阶梯解锁 */
/* 系统 thermal HAL 会按温度写 charge_control_limit / thermal_charging /
 * step_charging。这里压 0 表示不限流；原值备份到 run/unlock.orig，关闭时还原。
 * 刻意不碰 usb/current_max（写它会打断 PD/VOOC 协商）与 cool_down（见 cool_tick）。 */
static void unlock_restore(void)
{
    FILE *f = fopen(g_unlock_orig, "r");
    int n = 0;
    if (f) {
        char line[400];
        while (fgets(line, sizeof line, f)) {
            char *bar = strchr(line, '|');
            if (!bar) continue;
            *bar = 0;
            char *val = bar + 1;
            char *e = val + strlen(val);
            while (e > val && (e[-1] == '\n' || e[-1] == '\r')) *--e = 0;
            if (!line[0] || !val[0]) continue;
            if (access(line, F_OK) == 0 && write_str(line, val) == 0) n++;
        }
        fclose(f);
        unlink(g_unlock_orig);
    }
    if (n) log_msg("D", "charge", "阶梯解锁：还原 %d 个节点", n);
}

static void unlock_note(const char *path, int cur)
{
    FILE *f = fopen(g_unlock_orig, "r");
    if (f) {
        char line[400];
        int dup = 0;
        while (fgets(line, sizeof line, f)) {
            char *bar = strchr(line, '|');
            if (bar) *bar = 0;
            if (!strcmp(line, path)) { dup = 1; break; }
        }
        fclose(f);
        if (dup) return;
    }
    int fd = open(g_unlock_orig, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd < 0) return;
    char line[400];
    int m = snprintf(line, sizeof line, "%s|%d\n", path, cur);
    if (write(fd, line, m) < 0) { /* 记录失败不影响限流 */ }
    close(fd);
}

static void unlock_tick(void)
{
    static const char *rel[] = {
        "battery/charge_control_limit",
        "battery/thermal_charging",
        "battery/step_charging",
        NULL
    };
    static const char *oplus[] = {
        "battery/thermal_charging",
        "battery/step_charging",
        NULL
    };

    if (g_c.chg_unlock != 1) { unlock_restore(); return; }

    int n = 0;
    char p[MAXPATH + 64];
    for (int i = 0; rel[i]; i++) {
        snprintf(p, sizeof p, "%s/%s", g_ps, rel[i]);
        if (access(p, F_OK) != 0 || access(p, W_OK) != 0) continue;
        int cur = 0;
        if (read_int(p, &cur) < 0) continue;
        if (cur == 0) continue;
        unlock_note(p, cur);
        if (write_str(p, "0\n") == 0) n++;
    }
    for (int i = 0; oplus[i]; i++) {
        snprintf(p, sizeof p, "%s/%s", g_oplus, oplus[i]);
        if (access(p, F_OK) != 0 || access(p, W_OK) != 0) continue;
        int cur = 0;
        if (read_int(p, &cur) < 0) continue;
        if (cur == 0) continue;
        unlock_note(p, cur);
        if (write_str(p, "0\n") == 0) n++;
    }

    /* HAL 可能过一轮又写回去，这里会再压 0；日志按分钟节流 */
    static long last = 0;
    long now = (long)time(NULL);
    if (n > 0 && now - last >= 60) {
        log_msg("I", "charge", "阶梯解锁：%d 个节点写 0（原值备份在 run/unlock.orig）", n);
        last = now;
    }
}

/* ---------------------------------------------------------------- 充电快照 */

/* 以前查一次充电问题，要在终端里 cat 七八个节点：usb 电压、电流上限、
 * 电池电流、cool_down、voocchg_ing、charge_technology……
 * 这里一次读齐压成一行，状态一变就落日志，充电中每 10 分钟补一条，
 * 日志自己就是时间线，排查只要一份 log。
 */
static char g_chg_last[384];
static char g_chg_key[384];
static char g_chg_last_st[24];
static long g_chg_at;
static long g_chg_scan;

static int path_num(const char *path, long *out)
{
    char b[48];
    if (read_line(path, b, sizeof b) < 0) return -1;
    char *p = b, *end = NULL;
    while (*p == ' ' || *p == '\t') p++;
    long v = strtol(p, &end, 10);
    if (end == p) return -1;
    *out = v;
    return 0;
}

static int ps_num(const char *attr, long *out)
{
    char b[48];
    if (ps_attr(attr, b, sizeof b) < 0) return -1;
    char *p = b, *end = NULL;
    while (*p == ' ' || *p == '\t') p++;
    long v = strtol(p, &end, 10);
    if (end == p) return -1;
    *out = v;
    return 0;
}

static int oplus_num(const char *attr, long *out)
{
    char p[MAXPATH + 96];
    snprintf(p, sizeof p, "%s/%s", g_oplus, attr);
    return path_num(p, out);
}

/* bcc_parms 的第 9 段是 mA、第 7 段是 mV，单位固定；但 power_supply 的
 * voltage_now / current_max 各机型不一样：多数报 µV/µA，也有的报 mV/mA
 * （PJD110 之外的机型见过 4000 表示 4.0V）。量级差 1000 倍，靠数值大小判：
 * 小于 20 的千位（即 <20V 或 <20A）先乘 1000，再看结果是否落在合理区间，
 * 这样 0.03V（30000µV）这类空载值不会被误乘。 */
static long uv_norm(long v)
{
    if (v <= 0 || v >= 20000) return v;
    long t = v * 1000;
    if (t >= 100000 && t <= 30000000) return t;
    return v;
}

static void fmt_uv(long uv, int dec, char *out, size_t n)
{
    if (uv < 0) { snprintf(out, n, "?"); return; }
    if (dec >= 3) snprintf(out, n, "%ld.%03ld", uv / 1000000, (uv % 1000000) / 1000);
    else          snprintf(out, n, "%ld.%02ld", uv / 1000000, (uv % 1000000) / 10000);
}

/* bcc_parms：19 段逗号分隔，第 7 段电芯电压 mV、第 9 段电流 mA。
 * 灭屏后 power_supply 的 current_now 常常停在 0 不刷新，而这里仍在更新。 */
static long bcc_current(void)
{
    char b[256];
    char p[MAXPATH + 64];
    snprintf(p, sizeof p, "%s/bcc_parms", g_oplus);
    if (read_line(p, b, sizeof b) < 0) return 0;
    int idx = 0;
    char *s = b;
    long ma = 0;
    for (;;) {
        idx++;
        char *c = strchr(s, ',');
        if (c) *c = 0;
        if (idx == 9) {
            char *e = NULL;
            long v = strtol(s, &e, 10);
            if (e != s) ma = v;
            break;
        }
        if (!c) break;
        s = c + 1;
    }
    return ma;
}

/* 电池电流，统一 µA：bcc 优先，再回退 current_now / bms / current_avg。
 * bcc 绝对值小于 50mA 视为噪声（有的机型第 9 段不是总电流），继续往下找更大的值。 */
/* 有的机型 current_now 报 mA、有的报 µA，判据与 shell 侧 sd_uv_norm 一致：
 * 0 < |v| < 20000 一定是 mA。不归一的话 4000mA 会被当成 4000µA=4mA，
 * 功率算成 0.03W、判重也全错 —— 报 mA 的机型上电流读数等于没有。 */
static long ua_norm(long v)
{
    long a = v < 0 ? -v : v;
    if (a > 0 && a < 20000) {
        long t = a * 1000;
        if (t >= 100000 && t <= 30000000) return v < 0 ? -t : t;
    }
    return v;
}

static long chg_current(void)
{
    long best = 0, babs = 0;
    long ma = bcc_current();
    if (ma != 0) {
        best = ma * 1000;
        babs = best < 0 ? -best : best;
        if (babs >= 50000) return best;
    }
    long c;
    if (ps_num("current_now", &c) == 0 && c != 0) {
        c = ua_norm(c);
        long a = c < 0 ? -c : c;
        if (a > babs) { best = c; babs = a; }
    }
    char p[MAXPATH + 32];
    snprintf(p, sizeof p, "%s/bms/current_now", g_ps);
    if (path_num(p, &c) == 0 && c != 0) {
        c = ua_norm(c);
        long a = c < 0 ? -c : c;
        if (a > babs) { best = c; babs = a; }
    }
    snprintf(p, sizeof p, "%s/battery/current_avg", g_ps);
    if (path_num(p, &c) == 0 && c != 0) {
        c = ua_norm(c);
        long a = c < 0 ? -c : c;
        if (a > babs) { best = c; babs = a; }
    }
    return best;
}

/* 电流 5 点中值，只为判重和快照分档服务。
 * 欧加机器报的 bcc 电流是瞬时值，充电时在两档之间脉动，直接分档会每轮都"变化"。
 * 充电/放电切换时整组作废，避免插拔瞬间把两种工况掺在一起算。 */
static long g_pw_ring[5];
static int  g_pw_n = 0;
static int  g_pw_st = -1;

static long pw_median(long ma, int chg)
{
    int i, j, k;
    long x, v[5];

    if (chg != g_pw_st) { g_pw_n = 0; g_pw_st = chg; }
    if (g_pw_n < 5) {
        g_pw_ring[g_pw_n++] = ma;
    } else {
        for (i = 1; i < 5; i++) g_pw_ring[i - 1] = g_pw_ring[i];
        g_pw_ring[4] = ma;
    }
    k = g_pw_n;
    for (i = 0; i < k; i++) v[i] = g_pw_ring[i];
    /* 排序副本，环形数组本身必须保持插入顺序 */
    for (i = 1; i < k; i++) {
        x = v[i];
        for (j = i - 1; j >= 0 && v[j] > x; j--) v[j + 1] = v[j];
        v[j + 1] = x;
    }
    return v[k / 2];
}

/* 输入侧实测电流（µA）。usb/current_max 是充电器能力上限，不是实际输入；
 * 日志里只写 imax 会让人以为一直卡在 2A 没上去。 */
static long chg_input(void)
{
    static const char *cand[] = { "usb/current_now", "usb/input_current_now",
                                  "usb/current_avg", "usb_input/current_now", NULL };
    char p[MAXPATH];
    long best = 0;
    for (int i = 0; cand[i]; i++) {
        long v;
        snprintf(p, sizeof p, "%s/%s", g_ps, cand[i]);
        if (path_num(p, &v) < 0 || v == 0) continue;
        v = uv_norm(v);
        if (v < 0) v = -v;
        if (v > best) best = v;
    }
    return best > 0 ? best : -1;
}

/* 组装一行充电现场。sig 非空时同时输出判重签名：
 * 电量按 5%、温度按 2℃ 归并，未充电时只比它，避免电压抖几十 mV 就落一条。 */
static void chg_line(char *out, size_t n, char *sig, size_t sn)
{
    long vusb = -1, imax = -1, vbat = -1, ibat = -1;
    long cool = -1, vooc = -1, tech = -1, cap = -1;
    long vmax = -1, iusb = -1, online = -1;
    char type[32] = "", rtype[32] = "", st[32] = "?";
    char p[MAXPATH + 96];
    char a[24], b2[24], b3[24];

    batt_status(st, sizeof st);
    ps_num("capacity", &cap);
    ps_num("voltage_now", &vbat);
    ibat = chg_current();
    snprintf(p, sizeof p, "%s/usb/voltage_now", g_ps);
    path_num(p, &vusb);
    snprintf(p, sizeof p, "%s/usb/current_max", g_ps);
    path_num(p, &imax);
    snprintf(p, sizeof p, "%s/usb/voltage_max", g_ps);
    path_num(p, &vmax);
    snprintf(p, sizeof p, "%s/usb/type", g_ps);
    if (read_line(p, type, sizeof type) < 0) type[0] = 0;
    for (char *q = type; *q; q++) if (*q == '\n' || *q == '\r') *q = 0;
    snprintf(p, sizeof p, "%s/usb/real_type", g_ps);
    if (read_line(p, rtype, sizeof rtype) < 0) rtype[0] = 0;
    for (char *q = rtype; *q; q++) if (*q == '\n' || *q == '\r') *q = 0;
    snprintf(p, sizeof p, "%s/usb/online", g_ps);
    if (path_num(p, &online) < 0) {
        snprintf(p, sizeof p, "%s/usb/present", g_ps);
        path_num(p, &online);
    }
    oplus_num("cool_down", &cool);
    oplus_num("voocchg_ing", &vooc);
    oplus_num("charge_technology", &tech);

    /* 有的机型 voltage_now / current_max 报 mV/mA，不归一会让 vbat 显示成
     * 0.004V、判重功率恒 0。 */
    vbat = uv_norm(vbat);
    vusb = uv_norm(vusb);
    imax = uv_norm(imax);
    vmax = uv_norm(vmax);
    iusb = chg_input();

    int bt = batt_temp_ps();

    fmt_uv(vusb, 2, a, sizeof a);
    fmt_uv(imax, 2, b2, sizeof b2);
    fmt_uv(vbat, 3, b3, sizeof b3);
    char tb[16], ib[24], ibs[24], pins[16] = "?", pbs[16] = "?";
    if (bt >= 0) snprintf(tb, sizeof tb, "%d℃", bt);
    else snprintf(tb, sizeof tb, "?");
    if (ibat != -1) snprintf(ib, sizeof ib, "%ldmA", ibat / 1000);
    else snprintf(ib, sizeof ib, "?");
    if (iusb > 0) snprintf(ibs, sizeof ibs, "%.2f", (double)iusb / 1e6);
    else snprintf(ibs, sizeof ibs, "?");
    if (iusb > 0 && vusb > 0) snprintf(pins, sizeof pins, "%.1f", (double)iusb * (double)vusb / 1e12);
    if (ibat != -1 && vbat > 0) {
        long iabs = ibat < 0 ? -ibat : ibat;
        /* 双电芯：电压单芯口径，功率乘芯数（与 cool_pwr_w 同规则） */
        long pn = 1;
        if (vbat < 6000000) {
            int c = cells_count();
            if (c >= 2) pn = c;
        }
        snprintf(pbs, sizeof pbs, "%.1f", (double)iabs * (double)vbat * (double)pn / 1e12);
    }
    snprintf(out, n,
             "vusb=%sV iusb=%sA imax=%sA vbat=%sV ibat=%s pin=%sW pb=%sW %ld%% %s cool=%ld vooc=%ld tech=%ld type=%s rtype=%s scr=%d cells=%d status=%s",
             a, ibs, b2, b3, ib, pins, pbs,
             cap, tb,
             cool, vooc, tech, type[0] ? type : "?", rtype[0] ? rtype : "?", g_screen_on, cells_count(), st);
    if (sig && sn) {
        /* 判重不看 vbat/ibat 瞬时值：bcc 电流会在两档间脉动（4.4V 电芯 ~60mΩ 内阻，
         * ±600mA 正好对应 ±40mV），按 100mV/200mA 分档照样每轮跨档，日志被灌成 3 秒一条。
         * 改用 5 点中值功率分档（1W），脉动滤掉，真实降档依然跨档。 */
        long pwk = 0;
        if (ibat != -1 && vbat > 0) {
            long ibm = ibat < 0 ? -ibat / 1000 : ibat / 1000;
            int chg = strstr(st, "Charging") || !strcmp(st, "Full") ? 1 : 0;
            ibm = pw_median(ibm, chg);
            pwk = ibm * vbat / 1000000000L;
        }
        snprintf(sig, sn,
                 "st=%s pw=%ldW cap=%ld bt=%d usb=%ld imax=%s type=%s cool=%ld vooc=%ld tech=%ld scr=%d",
                 st, pwk, cap < 0 ? 0 : cap / 5 * 5, bt < 0 ? 0 : bt / 2 * 2,
                 vusb > 0 ? (vusb + 500000) / 1000000 : -1, b2, type[0] ? type : "?", cool, vooc, tech,
                 g_screen_on);
    }
}

static void chg_snapshot(int charging)
{
    char line[384], sig[384], st[32] = "?";
    long now = (long)time(NULL);

    /* 1 级是「事件」：插电/停充/每 10 分钟的快照本来就属于事件，锁在 2 级
     * 等于用户默认配置下日志里完全没有功率（3.1.13 的 PLG110 那份 [chg] 为 0）。 */
    if (g_c.log_level < 1) return;
    /* 没充电时降频，省得空跑读一堆节点 */
    if (!charging && now - g_chg_scan < 30) return;
    g_chg_scan = now;

    batt_status(st, sizeof st);
    chg_line(line, sizeof line, sig, sizeof sig);
    const char *key = sig;

    const char *why = g_chg_key[0] ? "变化" : "首帧";
    if (strcmp(g_chg_last_st, st)) {
        snprintf(g_chg_last_st, sizeof g_chg_last_st, "%s", st);
        why = g_chg_key[0] ? (charging ? "插电" : "停充") : "首帧";
    }

    if (!strcmp(key, g_chg_key)) {
        /* 值没变就只在充电中每 10 分钟补一条，避免刷屏 */
        if (charging && now - g_chg_at >= 600) {
            log_msg("I", "chg", "定时 %s", line);
            g_chg_at = now;
        }
        return;
    }
    log_msg("I", "chg", "%s %s", why, line);
    snprintf(g_chg_key, sizeof g_chg_key, "%s", key);
    snprintf(g_chg_last, sizeof g_chg_last, "%s", line);
    g_chg_at = now;
}

/* ------------------------------------------------------------------ 屏幕 */

/* 收集所有亮度节点，只扫一次。
 * 不能"取第一个存在的就完事"：PJD110 的 panel0-backlight/actual_brightness
 * 恒为 0，排在前面的节点一旦是这种，屏幕就永远判成灭屏。全部读到 0 才算灭屏。 */
static void screen_scan(void)
{
    struct dirent *de;
    DIR *d;
    int n = 0;
    char p[MAXPATH];

    if (g_bl_cnt >= 0) return;
    if ((d = opendir(g_bl))) {
        while ((de = readdir(d)) && n < 16) {
            if (de->d_name[0] == '.') continue;
            snprintf(p, sizeof p, "%s/%s/actual_brightness", g_bl, de->d_name);
            if (access(p, F_OK) == 0) { snprintf(g_bl_list[n], MAXPATH, "%s", p); n++; }
        }
        rewinddir(d);
        while ((de = readdir(d)) && n < 16) {
            if (de->d_name[0] == '.') continue;
            snprintf(p, sizeof p, "%s/%s/brightness", g_bl, de->d_name);
            if (access(p, F_OK) == 0) { snprintf(g_bl_list[n], MAXPATH, "%s", p); n++; }
        }
        closedir(d);
    }
    /* /sys/class/backlight 是空的机型（亮度走 leds 或 panel 子节点），
     * 再试几个常见落点，否则整台机器判不出屏幕状态。 */
    if (n == 0) {
        static const char *rel[] = {
            "/sys/class/leds/lcd-backlight/actual_brightness",
            "/sys/class/leds/lcd-backlight/brightness",
            "/sys/class/leds/lcd/brightness",
            "/sys/class/backlight/panel0-backlight/brightness",
            NULL
        };
        char q[MAXPATH];
        for (int i = 0; rel[i] && n < 16; i++) {
            snprintf(q, sizeof q, "%s%s", g_sys, rel[i]);
            if (access(q, F_OK) == 0) { snprintf(g_bl_list[n], MAXPATH, "%s", q); n++; }
        }
    }
    g_bl_cnt = n;
}

static int screen_sample(void)
{
    int i, v, max = -1;

    screen_scan();
    for (i = 0; i < g_bl_cnt; i++) {
        int x;
        if (read_int(g_bl_list[i], &x) != 0) continue;
        if (x > max) max = x;
    }
    if (max >= 0) return max > 0 ? 1 : 0;
    if (g_fb_blank >= 0 && g_fb[0]) {
        /* 路径已定位，但值必须每拍重读：以前直接返回缓存，只有 fb_blank 的机型
         * 第一次判暗之后就永远醒不过来。blank 文件里 0 才是亮。 */
        if (read_int(g_fb, &v) == 0) { g_fb_blank = v == 0 ? 1 : 0; return g_fb_blank; }
        return g_fb_blank;
    }
    {
        static const char *fb_rel[] = {
            "/sys/class/graphics/fb0/blank",
            "/sys/devices/virtual/graphics/fb0/blank",
            "/sys/graphics/fb0/blank",       /* 少数 ROM 真的没有 class 这一层 */
            NULL
        };
        char q[MAXPATH];
        for (int k = 0; fb_rel[k]; k++) {
            if (k == 0 && g_fb[0]) snprintf(q, sizeof q, "%s", g_fb);
            else snprintf(q, sizeof q, "%s%s", g_sys, fb_rel[k]);
            if (read_int(q, &v) == 0) { g_fb_blank = v == 0 ? 1 : 0; return g_fb_blank; }
        }
    }
    return -1;
}

/* 与 sd_screen_tick 一致：连续两次读到暗才算息屏，避免息屏瞬间的抖动 */
static void screen_tick(void)
{
    int prev = g_screen_on;
    int on = screen_sample();
    if (on < 0) { g_screen_on = 1; g_screen_n = 0; }
    else if (on) { g_screen_on = 1; g_screen_n = 0; }
    else {
        g_screen_n++;
        if (g_screen_n >= 2) g_screen_on = 0;
    }
    /* 翻转记一条：延迟释放与轮询间隔都挂在屏幕状态上，出问题先看这一行 */
    if (prev != g_screen_on)
        log_msg("I", "screen", "%s（节点数=%d）", g_screen_on ? "亮屏" : "熄屏", g_bl_cnt);
}

/* ------------------------------------------------------------------ 电池伪装 */

static void batt_sp_off(void)
{
    spoof_clear_scope(SC_BATT);
    g_batt_sp_on = 0;
    g_batt_sp_last = 0;
}

static void batt_sp_guard(void)
{
    /* charge 模式由 charge_batt_spoof 自己管电池温区（真到 42℃ 交还原厂），
     * 这里再插一手会把它写的目标覆盖成手动值。 */
    if (!strcmp(g_c.temp_mode, "charge")) return;

    int want = g_c.batt_spoof;
    if (want <= 0) {
        if (g_batt_sp_on) batt_sp_off();
        return;
    }
    if (want < 20 || want > 45) { batt_sp_off(); return; }
    if (!strcmp(g_c.temp_mode, "off")) { batt_sp_off(); return; }

    /* 真实温度到线就撤销：伪装压低温度会让系统不降流，最后由硬件保护拉闸，
     * 功率掉到 30-40W 且不自己恢复。实测 RMX5200 41℃ 时 38W，撤掉后 50-65W。
     * g_c.batt_stop = 0 关闭，默认 40。 */
    if (g_c.batt_stop > 0) {
        int real = batt_temp_ps();
        if (real >= 0 && real >= g_c.batt_stop) {
            if (g_batt_sp_on) {
                batt_sp_off();
                log_msg("W", "thermal",
                        "电池真实 %d℃ ≥ %d℃，撤销电池温区伪装（交还原厂，避免硬件拉闸）",
                        real, g_c.batt_stop);
            }
            return;
        }
    }

    if (want == g_batt_sp_last && g_batt_sp_on) return;
    if (spoof_apply(SC_BATT, want, 1) == 0) {
        g_batt_sp_last = want;
        g_batt_sp_on = 1;
    }
}

/* 充电时的电池温区：压到 min(壳温目标, 34)。
 * cool_down 的触发源是电池温区，驱动只在屏幕状态变化时重算档位；电池看起来
 * 一直是 44℃，亮屏那一下必然被压。这里压住源头，比事后写 cool_down 更省事。
 * 真到 42℃ 就交还原厂——那说明确实该降流，替它解降流只会更热。 */
#define BATT_SPOOF_MAX  34
#define BATT_SPOOF_STOP 42

static void charge_batt_spoof(int shell_out)
{
    int real = batt_temp_ps();

    if (real < 0) {
        if (g_batt_sp_on) batt_sp_off();
        return;
    }
    if (real >= BATT_SPOOF_STOP) {
        if (g_batt_sp_on) {
            batt_sp_off();
            log_msg("W", "charge",
                    "电池真实温度 %d℃ ≥ %d℃，撤销电池温区伪装（交还原厂）",
                    real, BATT_SPOOF_STOP);
        }
        return;
    }

    int tgt = shell_out < BATT_SPOOF_MAX ? shell_out : BATT_SPOOF_MAX;
    if (tgt < 20) tgt = 20;

    /* 真实温度到线就撤销（同 batt_sp_guard） */
    if (g_c.batt_stop > 0 && real >= g_c.batt_stop) {
        if (g_batt_sp_on) {
            batt_sp_off();
            log_msg("W", "thermal",
                    "电池真实 %d℃ ≥ %d℃，撤销电池温区伪装（交还原厂，避免硬件拉闸）",
                    real, g_c.batt_stop);
        }
        return;
    }

    /* 本来就比目标凉：不压，也别把值往上写（那会变成加热） */
    if (real <= tgt) {
        if (g_batt_sp_on) batt_sp_off();
        return;
    }
    if (g_batt_sp_on && tgt == g_batt_sp_last) return;

    if (spoof_apply(SC_BATT, tgt, 1) == 0) {
        g_batt_sp_last = tgt;
        g_batt_sp_on = 1;
        log_msg("I", "charge", "电池温区伪装 %d℃ → %d℃（cool_down 的触发源）",
                real, tgt);
    }
}

/* ------------------------------------------------------------------ 遥测 */

/* 面板靠这个文件判断"守护在跑 + 真实温度"，缺了就只能实时读，会读到伪装值 */
static void telemetry(void)
{
    char line[320];
    snprintf(line, sizeof line, "%d %s %s %s %s %s %d\n",
             up_ticks(),
             g_tl_real[0] ? g_tl_real : "-",
             g_tl_lim[0] ? g_tl_lim : "-",
             g_tl_zone[0] ? g_tl_zone : "-",
             g_tl_out[0] ? g_tl_out : "-",
             g_c.temp_mode[0] ? g_c.temp_mode : "off",
             g_emul_ok);
    write_str(g_sensor, line);
}

static void hb_write(void)
{
    char b[64];
    snprintf(b, sizeof b, "%d %d\n", up_ticks(), (int)getpid());
    write_str(g_hb, b);
}

/* ------------------------------------------------------------------ 壳温目标 */

/* 与 sd_shell_target 一致：把壳温上报压到屏障下方，留 gap 并随余量爬升 */
static int shell_target(void)
{
    int base = g_c.shell_temp;

    g_tl_out[0] = 0;
    g_tl_real[0] = 0;
    g_tl_lim[0] = 0;
    g_tl_zone[0] = 0;

    /* 真实读数只用于遥测与日志，不再参与决策 */
    int cur = -1000;
    int bz = -1;
    if (pick_batt_zone(&bz) == 0) {
        const char *nm = strrchr(g_z[bz].path, '/');
        snprintf(g_tl_zone, sizeof g_tl_zone, "%s", nm ? nm + 1 : g_z[bz].path);
        /* 电池伪装开着时要读电量计，否则拿到的是自己写的假值 */
        if (sentinel_temp(bz, &cur) < 0) cur = -1000;
        if (g_batt_ps || batt_spoof_on()) snprintf(g_tl_zone, sizeof g_tl_zone, "battery(ps)");
    } else {
        int v = batt_temp_ps();
        if (v > -100) {
            cur = v;
            snprintf(g_tl_zone, sizeof g_tl_zone, "battery(ps)");
        } else {
            int si = -1, sc = 0;
            if (pick_sentinel(&si, &sc) == 0) {
                const char *nm = strrchr(g_z[si].path, '/');
                snprintf(g_tl_zone, sizeof g_tl_zone, "%s", nm ? nm + 1 : g_z[si].path);
                if (sentinel_temp(si, &cur) < 0) cur = -1000;
            }
        }
    }
    if (cur > -100) {
        g_temp_fail = 0;
        snprintf(g_tl_real, sizeof g_tl_real, "%d", cur);
    } else {
        g_temp_fail++;
    }

    /* 极速模式：恒定伪装，不看真实温度、不设温度墙。
     * 下限 20℃：再低不少平台判 NTC 开路，反而锁 5V/500mA，比不伪装更慢。 */
    if (base < 20) base = 20;
    if (base > 33) base = 33;
    snprintf(g_tl_out, sizeof g_tl_out, "%d", base);
    return base;
}

/* 与 sd_charge_tick 一致：只有电芯没到 fast_cap 才接管壳温 */
static void charge_tick(void)
{
    char st[32];
    batt_status(st, sizeof st);
    if (strcmp(st, "Charging") && strcmp(st, "Full")) {
        shell_emul(0);
        g_tl_real[0] = g_tl_out[0] = g_tl_lim[0] = g_tl_zone[0] = 0;
        return;
    }
    /* 不设电量阈值：插着电就一直伪装，充到 100% 也不再交还 */
    int out = shell_target();
    shell_emul(out);
    charge_batt_spoof(out);
}

/* ------------------------------------------------------------------ 高刷 */

static int cmd_capture(const char *cmd, char *out, size_t n)
{
    out[0] = 0;
    FILE *p = popen(cmd, "r");
    if (!p) return -1;
    size_t o = 0;
    int ch;
    while ((ch = fgetc(p)) != EOF && o < n - 1) out[o++] = (char)ch;
    out[o] = 0;
    pclose(p);
    return out[0] ? 0 : -1;
}

static int hz_want(void)
{
    if (!strcmp(g_c.hz, "off") || !g_c.hz[0]) return 0;
    for (const char *p = g_c.hz; *p; p++)
        if (*p < '0' || *p > '9') return 0;
    int v = atoi(g_c.hz);
    return v > 0 ? v : 0;
}

static int hz_read_pair(int *peak, int *mn)
{
    char out[8192];
    *peak = -1;
    *mn = -1;
    if (cmd_capture("settings list system 2>/dev/null", out, sizeof out) < 0) return -1;
    char *p = out;
    while (*p) {
        char *nl = strchr(p, '\n');
        size_t len = nl ? (size_t)(nl - p) : strlen(p);
        if (len > 17 && !strncmp(p, "peak_refresh_rate=", 18)) *peak = atoi(p + 18);
        else if (len > 16 && !strncmp(p, "min_refresh_rate=", 17)) *mn = atoi(p + 17);
        if (!nl) break;
        p = nl + 1;
    }
    return 0;
}

static int hz_lowpower(void)
{
    char out[64];
    if (cmd_capture("settings get global low_power 2>/dev/null", out, sizeof out) < 0) return 0;
    return atoi(out) == 1;
}

static void hz_mcfr_on(void)
{
    if (!g_c.hz_prev_mcfr[0]) {
        char out[64] = "";
        cmd_capture("settings get secure match_content_frame_rate 2>/dev/null", out, sizeof out);
        char *e = out + strlen(out);
        while (e > out && (e[-1] == '\n' || e[-1] == '\r' || e[-1] == ' ')) *--e = 0;
        if (!out[0]) snprintf(out, sizeof out, "none");
        snprintf(g_c.hz_prev_mcfr, sizeof g_c.hz_prev_mcfr, "%s", out);
        state_set("hz_prev_mcfr", g_c.hz_prev_mcfr);
    }
    if (system("settings put secure match_content_frame_rate 1 2>/dev/null") < 0) { /* 无 settings 命令 */ }
    if (system("cmd display set-match-content-frame-rate-policy 1 >/dev/null 2>&1") < 0) { /* 无 cmd 命令 */ }
}

/* 返回：0 无需处理 / 1 已补写 / 2 被拒绝 / 3 省电模式接管 */
static int hz_guard(void)
{
    if (!g_c.hz_hard) return 0;
    int v = hz_want();
    if (!v) return 0;

    int peak = -1, mn = -1;
    hz_read_pair(&peak, &mn);
    if (peak == v && mn == v) { g_hz_bad = 0; return 0; }
    if (hz_lowpower()) { g_hz_bad = 0; return 3; }
    if (g_hz_bad >= 3) return 2;

    char c[256];
    snprintf(c, sizeof c, "settings put system peak_refresh_rate %d 2>/dev/null", v);
    if (system(c) < 0) { /* settings 不存在时忽略 */ }
    snprintf(c, sizeof c, "settings put system min_refresh_rate %d 2>/dev/null", v);
    if (system(c) < 0) { /* settings 不存在时忽略 */ }
    hz_mcfr_on();

    hz_read_pair(&peak, &mn);
    if (peak == v) { g_hz_bad = 0; return 1; }
    g_hz_bad++;
    return 2;
}

/* ------------------------------------------------------------------ 描述同步 */

/* 元模块（NoMount / Magic Mount / Mountify / Hybrid Mount）激活时，
 * 配置文件的清单记在 nm.list 而不是 mounts.list，shell 版也是这么分的。
 * 目录名与 lib/qc.sh 里的 SD_MM_DIRS / sd_nm_active 保持一致。 */
static const char *g_nm_dirs[] = { "/modules/meta-nomount", "/modules/nomount", NULL };

static const char *g_mm_dirs[] = {
    "/modules/meta-hybrid_mount", "/modules/hybrid_mount",
    "/modules/meta-magic_mount", "/modules/meta-magic_mount-rs",
    "/modules/meta-mm", "/modules/magic_mount", "/modules/mountify",
    NULL
};

/* 目录存在、且没有 disable / remove 标记才算激活 */
static int dir_active(const char *rel)
{
    char p[MAXPATH];
    struct stat st;

    snprintf(p, sizeof p, "%s%s", g_adb, rel);
    if (stat(p, &st) < 0 || !S_ISDIR(st.st_mode)) return 0;

    snprintf(p, sizeof p, "%s%s/disable", g_adb, rel);
    if (stat(p, &st) == 0) return 0;

    snprintf(p, sizeof p, "%s%s/remove", g_adb, rel);
    if (stat(p, &st) == 0) return 0;

    return 1;
}

static int nm_or_mm_active(void)
{
    for (int i = 0; g_nm_dirs[i]; i++)
        if (dir_active(g_nm_dirs[i])) return 1;
    for (int i = 0; g_mm_dirs[i]; i++)
        if (dir_active(g_mm_dirs[i])) return 1;
    return 0;
}

/* 非空行计数（nm.list 用，shell 版是 wc -l，不去重） */
static int count_lines(const char *path)
{
    char b[512];
    FILE *f = fopen(path, "r");
    if (!f) return 0;

    int n = 0;
    while (fgets(b, sizeof b, f)) {
        char *e = b;
        while (*e && *e != '\n' && *e != '\r') e++;
        *e = 0;
        if (*b) n++;
    }
    fclose(f);
    return n;
}

/* 与 shell 版的 sort -u | wc -l 对齐：同一路径重复挂载只算一项 */
static int count_uniq(const char *path)
{
    char b[256];
    static char seen[64][MAXPATH];
    int n = 0, nseen = 0;

    FILE *f = fopen(path, "r");
    if (!f) return 0;
    while (fgets(b, sizeof b, f)) {
        char *e = b;
        while (*e && *e != '\n' && *e != '\r') e++;
        *e = 0;
        if (!b[0]) continue;

        int dup = 0;
        for (int i = 0; i < nseen; i++)
            if (!strcmp(seen[i], b)) { dup = 1; break; }
        if (dup) continue;

        if (nseen < 64) {
            snprintf(seen[nseen], MAXPATH, "%s", b);
            nseen++;
        }
        n++;
    }
    fclose(f);
    return n;
}

static int mounts_count(void)
{
    char p[MAXPATH];

    /* 与 sd_desc_text 同一套分支：元模块激活且 nm.list 非空时用它 */
    if (nm_or_mm_active()) {
        snprintf(p, sizeof p, "%s/nm.list", g_data);
        int n = count_lines(p);
        if (n > 0) return n;
    }

    snprintf(p, sizeof p, "%s/mounts.list", g_data);
    return count_uniq(p);
}

static void desc_build(char *out, size_t n)
{
    char gear[32], shape[96];
    int mode_static = !strcmp(g_c.temp_mode, "static");
    int mode_charge = !strcmp(g_c.temp_mode, "charge");

    if (mode_static || mode_charge) snprintf(gear, sizeof gear, "温度伪装 %d℃", g_c.shell_temp);
    else snprintf(gear, sizeof gear, "温度伪装关闭");

    int hv = hz_want();
    /* 没开高刷就什么都不写：描述是摘要，「高刷关闭」没有信息量 */
    if (!hv) shape[0] = 0;
    else if (g_c.hz_hard) snprintf(shape, sizeof shape, " · 高刷 %dHz 锁定", hv);
    else snprintf(shape, sizeof shape, " · 高刷 %dHz", hv);

    int mt = mounts_count();
    /* 状态段：这里只可能是「运行中」——描述是守护自己写的。刚装完/没跑起来
     * 那两种由 customize.sh 和 action.sh 走 shell 版 sd_desc_text 落下去。 */
    if (mt > 0) snprintf(out, n, "✅ 运行中 · %s%s · 配置 %d 项", gear, shape, mt);
    else snprintf(out, n, "✅ 运行中 · %s%s · 配置未挂载", gear, shape);
}

/* module.prop 里某个键的值。只在启动时读一次，目前用于通道闸。 */
static int prop_key(const char *key, char *out, size_t n)
{
    if (!g_moddir[0]) return -1;
    char p[MAXPATH + 32];
    snprintf(p, sizeof p, "%s/module.prop", g_moddir);
    FILE *f = fopen(p, "r");
    if (!f) return -1;

    size_t kl = strlen(key);
    char line[MAXLINE];
    int rc = -1;
    while (fgets(line, sizeof line, f)) {
        if (strncmp(line, key, kl) || line[kl] != '=') continue;
        char *v = line + kl + 1;
        char *e = v + strlen(v);
        while (e > v && (e[-1] == '\n' || e[-1] == '\r' || e[-1] == ' ')) *--e = 0;
        snprintf(out, n, "%s", v);
        rc = 0;
        break;
    }
    fclose(f);
    return rc;
}

static void sync_desc(void)
{
    if (!g_moddir[0]) return;
    char prop[MAXPATH + 32];
    snprintf(prop, sizeof prop, "%s/module.prop", g_moddir);
    if (access(prop, F_OK) != 0) return;

    char want[256], cur[256] = "";
    desc_build(want, sizeof want);

    FILE *f = fopen(prop, "r");
    if (!f) return;
    char line[MAXLINE], buf[8192];
    size_t o = 0;
    while (fgets(line, sizeof line, f)) {
        if (!strncmp(line, "description=", 12)) {
            char *e = line + strlen(line);
            while (e > line && (e[-1] == '\n' || e[-1] == '\r')) *--e = 0;
            snprintf(cur, sizeof cur, "%s", line + 12);
            o += snprintf(buf + o, sizeof buf - o, "description=%s\n", want);
        } else {
            o += snprintf(buf + o, sizeof buf - o, "%s", line);
        }
        if (o >= sizeof buf - MAXLINE) break;
    }
    fclose(f);
    if (!strcmp(cur, want)) return;

    char tmp[MAXPATH + 48];
    snprintf(tmp, sizeof tmp, "%s.t.%d", prop, (int)getpid());
    if (write_str(tmp, buf) < 0) return;
    if (rename(tmp, prop) < 0) unlink(tmp);
}

/* ------------------------------------------------------------------ 伪装补齐 */

/* action.sh 在自己域里读不到温区时会把请求写进 spoof.pending，等守护补齐 */
static void spoof_pending(void)
{
    if (access(g_spoof_flag, F_OK) != 0) return;
    int n = 0;
    char b[32];
    if (read_line(g_spoof_flag, b, sizeof b) == 0) n = atoi(b);

    int ok = 1;
    if (g_c.core_temp >= 20) { if (spoof_apply(SC_CORE, g_c.core_temp, 1) < 0) ok = 0; }
    if (g_c.noncore_temp >= 20) { if (spoof_apply(SC_NONCORE, g_c.noncore_temp, 1) < 0) ok = 0; }

    if (ok) {
        unlink(g_spoof_flag);
        log_msg("I", "thermal", "守护补齐伪装请求（core=%d noncore=%d）",
                g_c.core_temp >= 20 ? g_c.core_temp : 0,
                g_c.noncore_temp >= 20 ? g_c.noncore_temp : 0);
    } else if (n >= 8) {
        unlink(g_spoof_flag);
        log_msg("W", "thermal", "伪装请求连续 8 次无法落地，已放弃");
    } else {
        snprintf(b, sizeof b, "%d\n", n + 1);
        write_str(g_spoof_flag, b);
    }
}

/* ------------------------------------------------------------------ 锁 */

static char g_lock[340];

static void lock_acquire(void)
{
    snprintf(g_lock, sizeof g_lock, "%s/daemon.lock", g_run);
    if (mkdir(g_lock, 0755) < 0) {
        if (errno != EEXIST) return;
        char p[400], b[32] = "";
        snprintf(p, sizeof p, "%s/pid", g_lock);
        if (read_line(p, b, sizeof b) == 0) {
            int pid = atoi(b);
            if (pid > 1 && pid != (int)getpid() && kill(pid, 0) == 0) {
                fprintf(stderr, "qcmon: 已有实例 pid=%d\n", pid);
                exit(0);
            }
        }
        char q[400];
        snprintf(q, sizeof q, "%s/pid", g_lock);
        unlink(q);
        rmdir(g_lock);
        if (mkdir(g_lock, 0755) < 0) return;
    }
    char p[400], b[32];
    snprintf(p, sizeof p, "%s/pid", g_lock);
    snprintf(b, sizeof b, "%d\n", (int)getpid());
    write_str(p, b);
    snprintf(p, sizeof p, "%s/daemon.pid", g_run);
    write_str(p, b);
}

static void lock_release(void)
{
    if (!g_lock[0]) return;
    char p[400];
    snprintf(p, sizeof p, "%s/pid", g_lock);
    unlink(p);
    if (rmdir(g_lock) < 0) { /* 目录里有别的东西就留着 */ }
    snprintf(p, sizeof p, "%s/daemon.pid", g_run);
    unlink(p);
}

/* ------------------------------------------------------------------ 恢复 */

static void restore_all(void)
{
    /* 守护退出前先交还票权，否则驱动会停在「被接管」状态，拔插线才恢复 */
    if (access(g_uf_lease, F_OK) == 0) uf_release("守护退出");

    spoof_clear();
    shell_emul(0);
    scr_release();
    unlock_restore();
    g_batt_sp_on = 0;
    log_msg("I", "daemon", "收到退出信号，伪装/屏幕/阶梯状态已还原");
}

/* ------------------------------------------------------------------ 主循环 */

static void paths_init(void)
{
    rp("/sys/class/power_supply", g_ps, sizeof g_ps);
    rp("/sys/class/thermal", g_therm, sizeof g_therm);

    /* 允许像 shell 版那样用 SD_ZONE_GLOB 指定温区，路径仍按 g_sys 加前缀 */
    const char *zg = getenv("SD_ZONE_GLOB");
    if (zg && *zg) {
        char tmp[MAXPATH];
        snprintf(tmp, sizeof tmp, "%s", zg);
        char *slash = strrchr(tmp, '/');
        if (slash) {
            *slash = 0;
            snprintf(g_therm, sizeof g_therm, "%s%s", g_sys, tmp);
            snprintf(g_zone_pref, sizeof g_zone_pref, "%s", slash + 1);
            char *star = strchr(g_zone_pref, '*');
            if (star) *star = 0;
        }
    }
    rp("/sys/class/graphics/fb0/blank", g_fb, sizeof g_fb);
    rp("/sys/class/oplus_chg/battery", g_oplus, sizeof g_oplus);
    rp("/proc/shell-temp", g_shellproc, sizeof g_shellproc);

    const char *bl = getenv("SD_BL");
    if (bl && *bl) snprintf(g_bl, sizeof g_bl, "%s", bl);
    else rp("/sys/class/backlight", g_bl, sizeof g_bl);

    const char *fb = getenv("SD_FB");
    if (fb && *fb) snprintf(g_fb, sizeof g_fb, "%s", fb);

    const char *sp = getenv("SD_SPOOF_DIR");
    if (sp && *sp) snprintf(g_spoof_dir, sizeof g_spoof_dir, "%s", sp);

    snprintf(g_state, sizeof g_state, "%s/state.conf", g_data);
    snprintf(g_log, sizeof g_log, "%s/log.txt", g_data);
    snprintf(g_log_old, sizeof g_log_old, "%s/log.old.txt", g_data);
    snprintf(g_run, sizeof g_run, "%s/run", g_data);
    snprintf(g_scr_orig, sizeof g_scr_orig, "%s/scr.orig", g_run);
    snprintf(g_scr_way, sizeof g_scr_way, "%s/scr.way", g_run);
    snprintf(g_scr_fail, sizeof g_scr_fail, "%s/scr.fail", g_run);
    snprintf(g_fcc_norm, sizeof g_fcc_norm, "%s/fcc.norm", g_run);
    snprintf(g_unlock_orig, sizeof g_unlock_orig, "%s/unlock.orig", g_run);
    snprintf(g_ovp_hold, sizeof g_ovp_hold, "%s/ovp.hold", g_run);
    snprintf(g_spoof_flag, sizeof g_spoof_flag, "%s/spoof.pending", g_run);
    snprintf(g_sensor, sizeof g_sensor, "%s/sensor", g_run);
    snprintf(g_hb, sizeof g_hb, "%s/hb", g_run);

    /* oplus_chg/battery 的同级 usb 目录，ColorOS 16 上电压/限流只在这里 */
    snprintf(g_oplus_usb, sizeof g_oplus_usb, "%s", g_oplus);
    char *slash = strrchr(g_oplus_usb, '/');
    if (slash) snprintf(slash, sizeof g_oplus_usb - (size_t)(slash - g_oplus_usb), "/usb");

    const char *vo = getenv("SD_VOTABLE");
    if (vo && *vo) snprintf(g_votable, sizeof g_votable, "%s", vo);
    else rp("/proc/oplus-votable", g_votable, sizeof g_votable);
    const char *mm = getenv("SD_MMS");
    if (mm && *mm) snprintf(g_mms, sizeof g_mms, "%s", mm);
    else rp("/sys/class/oplus_mms", g_mms, sizeof g_mms);

    snprintf(g_uf_lease, sizeof g_uf_lease, "%s/ufcs.lease", g_run);
    snprintf(g_uf_hold, sizeof g_uf_hold, "%s/ufcs.hold", g_run);
    snprintf(g_uf_cool, sizeof g_uf_cool, "%s/ufcs.cool", g_run);
    snprintf(g_uf_soft, sizeof g_uf_soft, "%s/ufcs.soft", g_run);
    snprintf(g_uf_state_f, sizeof g_uf_state_f, "%s/ufcs.state", g_run);

    /* $MODDIR/files 可写就用它（模块更新时随包替换），否则退到 /data 下 */
    snprintf(g_overrides, sizeof g_overrides, "%s/files", g_moddir);
    mkdir_p(g_overrides);
    char wt[MAXPATH + 40];
    snprintf(wt, sizeof wt, "%s/.wtest", g_overrides);
    if (mkdir(wt, 0755) != 0) {
        snprintf(g_overrides, sizeof g_overrides, "%s/overrides", g_data);
        mkdir_p(g_overrides);
    } else {
        rmdir(wt);
    }

    snprintf(g_backup, sizeof g_backup, "%s/backup", g_data);
    mkdir_p(g_backup);
    snprintf(g_mounts, sizeof g_mounts, "%s/mounts.list", g_data);
    snprintf(g_built, sizeof g_built, "%s/built.id", g_data);
    snprintf(g_nm_list, sizeof g_nm_list, "%s/nm.list", g_data);
    snprintf(g_nm_root, sizeof g_nm_root, "%s/system", g_moddir);
    snprintf(g_cool_orig, sizeof g_cool_orig, "%s/cool.orig", g_run);
    snprintf(g_cool_bad, sizeof g_cool_bad, "%s/cool.bad", g_run);
    snprintf(g_cool_wait, sizeof g_cool_wait, "%s/cool.wait", g_run);
}

/* core / noncore 伪装：shell 版也只在启动与配置变化时应用，不做每轮重贴。
 * 这里按"值变了才贴"，另加每 40 轮一次兜底重试（mount 被系统清掉时能自愈）。 */
static void apply_core_nc(int force)
{
    int c = g_c.core_temp >= 20 ? g_c.core_temp : 0;
    int n = g_c.noncore_temp >= 20 ? g_c.noncore_temp : 0;

    if (c) {
        if (force || c != g_core_last) {
            spoof_apply(SC_CORE, c, 0);
            g_core_last = c;
        }
    } else {
        g_core_last = -1;
        if (g_spoof_ok[SC_CORE]) spoof_clear_scope(SC_CORE);
    }

    if (n) {
        if (force || n != g_nc_last) {
            spoof_apply(SC_NONCORE, n, 0);
            g_nc_last = n;
        }
    } else {
        g_nc_last = -1;
        if (g_spoof_ok[SC_NONCORE]) spoof_clear_scope(SC_NONCORE);
    }
}

/* 轮询间隔基本只看配置。3.1.12 及以前充电时一律压到 3s，为的是尽快把
 * cool_down 清零；现在 cool_down 只读，3 秒一次只剩耗电（每轮要把几十个
 * 温区读一遍），所以改回按配置走。
 * 例外：有伪装/接管在位时最多睡 10s —— 拔电、关开关要尽快还原，不能因为
 * 用户把 tick 设成 60 就干等一分钟。 */
static int next_tick(void)
{
    int t = g_c.tick;
    if (t > 10 && (g_emul_ok == 1 || g_spoof_ok[SC_BATT] || g_spoof_ok[SC_CORE] ||
                   g_spoof_ok[SC_NONCORE] || scr_active() ||
                   access(g_unlock_orig, F_OK) == 0))
        t = 10;
    return t;
}

/* 一轮热路径。返回本轮该睡多久。 */
static int loop_once(int *mode_changed)
{
    static char last_mode[16] = "";

    conf_load();
    g_tick_n++;

    if (!g_scanned || g_temp_fail >= 2 || g_tick_n % 40 == 0) zones_scan();
    screen_tick();
    /* 屏幕判定只影响日志与轮询间隔，不再决定是否解除降流；每轮守护启动记一次 */
    {
        static int scr_logged = 0;
        if (!scr_logged) {
            scr_logged = 1;
            if (g_bl_cnt > 0)
                log_msg("I", "daemon", "屏幕 判定=%s 节点数=%d",
                        g_screen_on ? "亮" : "灭", g_bl_cnt);
            else
                log_msg("I", "daemon", "屏幕 无亮度节点，按亮屏处理");
        }
    }

    /* 启动瞬间 sysfs 常常还没就绪，那一次 charge nodes=0 会被读成「永久没节点」。
     * 这里隔一阵重新数一次，数量变了才记一条 —— 缓存的是候选路径，不是空结果。
     * 周期与 shell 的 service.sh（cnt % 4）对齐：两边不同步时，排查同一个问题
     * 会看到 1 分钟和 5 分钟两种延迟，很容易误判成"版本不同"。 */
    if (g_tick_n % 4 == 1) {
        curr_prepare();
        int ex = curr_existing();
        if (g_curr_ex >= 0 && ex != g_curr_ex)
            log_msg("I", "env", "charge nodes=%d/%d（存在/候选，重新探测）", ex, g_curr_n);
        g_curr_ex = ex;
    }

    char st[32];
    batt_status(st, sizeof st);
    int charging = !strcmp(st, "Charging") || !strcmp(st, "Full");

    scr_tick();
    cool_tick();
    unlock_tick();
    chg_snapshot(charging);
    spoof_pending();
    batt_sp_guard();

    if (strcmp(g_c.temp_mode, last_mode)) {
        log_msg("I", "daemon", "温度模式: %s → %s",
                last_mode[0] ? last_mode : "<无>", g_c.temp_mode);
        snprintf(last_mode, sizeof last_mode, "%s", g_c.temp_mode);
        /* 换模式后壳温缓存必须作废，否则新值恰好等于旧值时不写 */
        shell_emul_reset();
        if (mode_changed) *mode_changed = 1;
    }

    if (!strcmp(g_c.temp_mode, "static")) {
        int out = shell_target();
        shell_emul(out);
        apply_core_nc(g_tick_n % 40 == 0);
    } else if (!strcmp(g_c.temp_mode, "charge")) {
        if (charging) {
            charge_tick();
            apply_core_nc(g_tick_n % 40 == 0);
        } else {
            shell_emul(0);
            if (g_batt_sp_on) batt_sp_off();
            if (g_spoof_ok[SC_CORE] || g_spoof_ok[SC_NONCORE]) {
                spoof_clear_scope(SC_CORE);
                spoof_clear_scope(SC_NONCORE);
                g_core_last = g_nc_last = -1;
            }
            int si = -1, sc = 0;
            if (pick_sentinel(&si, &sc) == 0) {
                const char *nm = strrchr(g_z[si].path, '/');
                snprintf(g_tl_zone, sizeof g_tl_zone, "%s", nm ? nm + 1 : g_z[si].path);
                int cur = 0;
                if (sentinel_temp(si, &cur) == 0) snprintf(g_tl_real, sizeof g_tl_real, "%d", cur);
            }
        }
    } else {
        /* off：什么都不接管，但遥测要有真实温度 */
        if (g_spoof_ok[SC_CORE] || g_spoof_ok[SC_NONCORE]) {
            spoof_clear_scope(SC_CORE);
            spoof_clear_scope(SC_NONCORE);
            g_core_last = g_nc_last = -1;
        }
        shell_emul(0);
        int si = -1, sc = 0;
        if (pick_sentinel(&si, &sc) == 0) {
            const char *nm = strrchr(g_z[si].path, '/');
            snprintf(g_tl_zone, sizeof g_tl_zone, "%s", nm ? nm + 1 : g_z[si].path);
            int cur = 0;
            if (sentinel_temp(si, &cur) == 0) snprintf(g_tl_real, sizeof g_tl_real, "%d", cur);
        }
    }

    hb_write();
    telemetry();

    /* 覆盖层兜底：开机没挂上、元模块规则晚到、中途被清过都在这里补 */
    if (g_tick_n % 8 == 1) mount_watch();

    switch (hz_guard()) {
        case 1:
            if (g_tick_n % 4 == 1) log_msg("I", "daemon", "刷新率被系统改回，已补写");
            break;
        case 2:
            if (g_tick_n % 40 == 0) log_msg("I", "daemon", "刷新率写入被拒绝，已暂停补写（厂商锁定显示策略）");
            break;
        case 3:
            if (g_tick_n % 40 == 0) log_msg("I", "daemon", "省电模式开启，刷新率交回系统管理");
            break;
        default:
            break;
    }

    return next_tick();
}

/* ---------------------------------------------------------------- 环境头 */

static void getprop_v(const char *k, char *out, size_t n)
{
    char cmd[128], b[192];
    out[0] = 0;
    snprintf(cmd, sizeof cmd, "getprop %s 2>/dev/null", k);
    FILE *p = popen(cmd, "r");
    if (!p) return;
    if (fgets(b, sizeof b, p)) {
        b[strcspn(b, "\r\n")] = 0;
        snprintf(out, n, "%s", b);
    }
    pclose(p);
}

/* 开启日志时一次性把「判断依据」写清：机型/内核/协议/屏幕/FCC。
 * 以前这些只在 daemon 启动时零散记一点，用户复现完导日志，
 * 还得回头问机型、节点、判定值，来回好几轮。 */
/* 目录下递归数普通文件；打不开返回 -1。 */
static int count_tree(const char *dir)
{
    DIR *d = opendir(dir);
    if (!d) return -1;
    int n = 0;
    struct dirent *de;
    char q[MAXPATH];
    while ((de = readdir(d))) {
        struct stat st;
        if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..")) continue;
        snprintf(q, sizeof q, "%s/%s", dir, de->d_name);
        if (lstat(q, &st) != 0) continue;
        if (S_ISDIR(st.st_mode)) {
            int r = count_tree(q);
            if (r > 0) n += r;
        } else if (S_ISREG(st.st_mode)) {
            n++;
        }
    }
    closedir(d);
    return n;
}

/* mountinfo 里 root 字段（第 4 列）以 prefix 开头的挂载条数。 */
static int count_mounts_under(const char *prefix)
{
    FILE *f = fopen("/proc/self/mountinfo", "r");
    if (!f) return -1;
    char line[1200];
    int n = 0;
    size_t pl = strlen(prefix);
    while (fgets(line, sizeof line, f)) {
        int col = 0;
        char *save = NULL;
        for (char *t = strtok_r(line, " ", &save); t; t = strtok_r(NULL, " ", &save)) {
            if (++col == 4) {
                if (!strncmp(t, prefix, pl)) n++;
                break;
            }
        }
    }
    fclose(f);
    return n;
}

static void log_env(void)
{
    char model[64], rom[64], soc[64], kver[64] = "";
    char type[32] = "", rt[32] = "", p[MAXPATH];
    long vooc = -1, tech = -1, vmax = -1, cmax = -1;
    FILE *f;

    getprop_v("ro.product.model", model, sizeof model);
    getprop_v("ro.build.display.id", rom, sizeof rom);
    getprop_v("ro.soc.model", soc, sizeof soc);
    plat_resolve();
    f = popen("uname -r 2>/dev/null", "r");
    if (f) { if (fgets(kver, sizeof kver, f)) kver[strcspn(kver, "\r\n")] = 0; pclose(f); }

    log_msg("I", "env", "device=%s rom=%s kernel=%s soc=%s(%s) tick=%ds mode=%s",
            model[0] ? model : "?", rom[0] ? rom : "?", kver[0] ? kver : "?",
            soc[0] ? soc : "?", g_plat, g_c.tick, g_c.temp_mode);

    snprintf(p, sizeof p, "%s/usb/type", g_ps);
    if (read_line(p, type, sizeof type) < 0) type[0] = 0;
    type[strcspn(type, "\r\n")] = 0;
    snprintf(p, sizeof p, "%s/usb/real_type", g_ps);
    if (read_line(p, rt, sizeof rt) < 0) rt[0] = 0;
    rt[strcspn(rt, "\r\n")] = 0;
    oplus_num("voocchg_ing", &vooc);
    oplus_num("charge_technology", &tech);
    snprintf(p, sizeof p, "%s/usb/voltage_max", g_ps);
    path_num(p, &vmax);
    snprintf(p, sizeof p, "%s/usb/current_max", g_ps);
    path_num(p, &cmax);
    vmax = uv_norm(vmax);
    cmax = uv_norm(cmax);
    log_msg("I", "env", "usb type=%s real_type=%s vooc=%ld tech=%ld vmax=%ld cmax=%ld",
            type[0] ? type : "?", rt[0] ? rt : "?", vooc, tech, vmax, cmax);

    screen_scan();
    log_msg("I", "env", "screen bl=%s nodes=%d fb=%s 判定=%s",
            g_bl, g_bl_cnt, g_fb, g_screen_on ? "亮" : "灭");

    curr_prepare();
    {
        /* 两个数一起给：只写一个「候选数」会让人以为节点都存在，
         * 只写「存在数」又会把启动早期那个 0 读成永久状态。 */
        int ex = curr_existing();
        if (ex > 0)
            log_msg("I", "env", "charge nodes=%d/%d（存在/候选）", ex, g_curr_n);
        else
            log_msg("W", "env", "charge nodes=0/%d（候选都在、文件还没出现，每轮重新探测）", g_curr_n);
        g_curr_ex = ex;

        /* 到底是哪几个节点在：只给数量时「fcc 节点=none」是一句没法追查的结论。
         * 打全路径（去掉测试用 sysroot 前缀），重名的 battery/current_max 与
         * usb/current_max 才分得开。 */
        if (ex > 0) {
            char hits[400];
            size_t o = 0, sl = strlen(g_sys);
            hits[0] = 0;
            for (int i = 0; i < g_curr_n && o < sizeof hits - 90; i++) {
                if (access(g_curr_nodes[i], F_OK) != 0) continue;
                const char *pp = g_curr_nodes[i];
                if (sl && !strncmp(pp, g_sys, sl)) pp += sl;
                o += snprintf(hits + o, sizeof hits - o, "%s%s", o ? " " : "", pp);
            }
            if (o) log_msg("I", "env", "charge nodes 命中=%s", hits);
        }
    }

    /* cool_down 在不在、读不读得到：只读它，但状态得先记清楚 */
    {
        char cn[MAXPATH];
        if (cool_node(cn, sizeof cn) == 0) {
            int v = 0;
            if (read_int(cn, &v) == 0) log_msg("I", "env", "cool_down=%d（%s）", v, cn);
            else log_msg("W", "env", "cool_down 节点存在但读不到（%s）", cn);
        } else {
            log_msg("I", "env", "cool_down=none（本机没有这个节点，不算失败）");
        }
    }

    /* 覆盖层状态：文件数 / 挂载条数 / 注入方式 / 是否存活。一加 15 那次
     * 「完全不生效」只能靠「有没有那句未生效」反推，因为 env 里没有可对照的数字。
     * nm= 与 shell 版 sd_dump_env 对齐：元模块激活时没有 bind mount，清单记在
     * nm.list 里；这时候还按 ovm>0 判存活会打出 alive=no —— 明明注入成功了，
     * 日志却说没生效，正好是这套字段要避免的那种误导。 */
    {
        char ov[MAXPATH], pre[MAXPATH + 2];
        int ovn = 0, ovm = 0, nm = nm_or_mm_active(), alive;
        if (g_moddir[0]) {
            snprintf(ov, sizeof ov, "%s/files", g_moddir);
            ovn = count_tree(ov); if (ovn < 0) ovn = 0;
            snprintf(pre, sizeof pre, "%s/files/", g_moddir);
            ovm = count_mounts_under(pre); if (ovm < 0) ovm = 0;
        }
        if (nm) {
            /* 与 sd_mounts_alive 的 nm 分支一致：nm.list 非空且 $MODDIR/system 存在 */
            char nl[MAXPATH], nr[MAXPATH];
            struct stat st;
            snprintf(nl, sizeof nl, "%s/nm.list", g_data);
            snprintf(nr, sizeof nr, "%s/system", g_moddir[0] ? g_moddir : "/nonexistent");
            alive = count_lines(nl) > 0 && stat(nr, &st) == 0 && S_ISDIR(st.st_mode);
        } else {
            alive = ovm > 0;
        }
        log_msg("I", "env", "overrides=%d mounts=%d nm=%s alive=%s",
                ovn, ovm, nm ? "nomount" : "bind",
                ovn == 0 ? "-" : (alive ? "yes" : "no"));
    }
}

/* ------------------------------------------------------------------ 协议识别 */

/* 与 sd_proto_resolve 一一对应。判定顺序是踩出来的：MMS 在线位 → tech 私有档 →
 * votable → 类型串 → voocchg_ing → 公有字样 → tech≥14 → 类型串 PD → 协商电压。 */

static char g_proto[16] = "";
static char g_proto_why[96] = "";
static int path_str(const char *p, char *out, size_t n)
{
    if (read_line(p, out, n) < 0) return -1;
    for (char *q = out; *q; q++) if (*q == '\n' || *q == '\r') { *q = 0; break; }
    return out[0] ? 0 : -1;
}

static int usb_present(void)
{
    char p[MAXPATH + 64], b[32] = "";
    long v = -1, i = -1;

    snprintf(p, sizeof p, "%s/usb/online", g_ps);
    if (path_str(p, b, sizeof b) < 0) {
        snprintf(p, sizeof p, "%s/usb/present", g_ps);
        b[0] = 0;
        path_str(p, b, sizeof b);
    }
    if (!strcmp(b, "1") || !strcmp(b, "Y") || !strcmp(b, "y") ||
        !strcmp(b, "yes") || !strcmp(b, "true")) return 1;
    if (!strcmp(b, "0") || !strcmp(b, "N") || !strcmp(b, "n") ||
        !strcmp(b, "no") || !strcmp(b, "false")) return 0;

    /* ColorOS 16 上 power_supply/usb 可能只是空壳，实测电压得再看 oplus 节点 */
    snprintf(p, sizeof p, "%s/usb/voltage_now", g_ps);
    if (path_num(p, &v) < 0) {
        snprintf(p, sizeof p, "%s/voltage_now", g_oplus_usb);
        path_num(p, &v);
    }
    v = uv_norm(v);
    i = chg_input();
    if (v >= 4000000 && i >= 100000) return 1;

    char st[32];
    batt_status(st, sizeof st);
    if (strstr(st, "Charging") || strstr(st, "Full")) return 1;
    return 0;
}

/* 单条 MMS 在线位：item_id=0 且 data=1 才算在线；-2 表示本机没这个 topic */
static int mms_bit(const char *name)
{
    char p[MAXPATH + 96], b[32];
    snprintf(p, sizeof p, "%s/%s/item_id", g_mms, name);
    if (access(p, F_OK) != 0) return -2;
    if (path_str(p, b, sizeof b) < 0 || strcmp(b, "0")) return -1;
    snprintf(p, sizeof p, "%s/%s/data", g_mms, name);
    if (path_str(p, b, sizeof b) < 0 || strcmp(b, "1")) return -1;
    return 0;
}

static int proto_votable(void)
{
    const char *UP[] = { "UFCS", "PPS", NULL };
    char d[MAXPATH + 64], b[MAXPATH + 96];
    const char *hit = NULL;
    for (int u = 0; UP[u]; u++) {
        const char *suf[] = { "_CURR", "", "_curr", NULL };
        for (int s = 0; suf[s]; s++) {
            snprintf(d, sizeof d, "%s/%s%s", g_votable, UP[u], suf[s]);
            snprintf(b, sizeof b, "%s/force_val", d);
            long v;
            if (path_num(b, &v) < 0 || v <= 0) continue;
            long a = 0;
            snprintf(b, sizeof b, "%s/force_active", d);
            path_num(b, &a);
            if (a == 1) {
                snprintf(g_proto, sizeof g_proto, "%s", !strcmp(UP[u], "UFCS") ? "ufcs" : "pps");
                snprintf(g_proto_why, sizeof g_proto_why, "votable:%s%s 已激活", UP[u], suf[s]);
                return 0;
            }
            if (!hit) hit = UP[u];
        }
    }
    if (!hit) return -1;
    snprintf(g_proto, sizeof g_proto, "%s", !strcmp(hit, "UFCS") ? "ufcs" : "pps");
    snprintf(g_proto_why, sizeof g_proto_why, "votable:%s_CURR", hit);
    return 0;
}

static void proto_forget(void)
{
    g_proto[0] = 0;
    g_proto_why[0] = 0;
}

static void proto_resolve(void)
{
    if (g_proto[0]) return;
    if (!usb_present()) {
        snprintf(g_proto, sizeof g_proto, "none");
        snprintf(g_proto_why, sizeof g_proto_why, "未接适配器");
        return;
    }

    /* MMS 在线位优先：PMS110 上 type 恒 Unknown、tech 拔线后仍是旧值 */
    int seen = 0, on = 0;
    const char *who[] = { "ufcs", "pps", "vooc", "pd", NULL };
    char list[48] = "", first[8] = "";
    for (int i = 0; who[i]; i++) {
        int r = mms_bit(who[i]);
        if (r == -2) continue;
        seen++;
        if (r != 0) continue;
        on++;
        size_t l = strlen(list);
        snprintf(list + l, sizeof list - l, "%s%s", l ? "," : "", who[i]);
        if (!first[0]) snprintf(first, sizeof first, "%s", who[i]);
    }
    if (seen > 0) {
        if (on == 1) {
            snprintf(g_proto, sizeof g_proto, "%s", first);
            snprintf(g_proto_why, sizeof g_proto_why, "mms:%s", first);
            return;
        }
        if (on > 1) {
            snprintf(g_proto, sizeof g_proto, "unknown");
            snprintf(g_proto_why, sizeof g_proto_why, "mms 同时在线 %s", list);
            return;
        }
    }

    char p[MAXPATH + 64], types[160] = "", why[120] = "";
    long tech = -1, vooc = -1;
    snprintf(p, sizeof p, "%s/charge_technology", g_oplus);
    path_num(p, &tech);
    snprintf(p, sizeof p, "%s/voocchg_ing", g_oplus);
    path_num(p, &vooc);

    if (tech >= 1 && tech <= 13 && access(p, F_OK) == 0) {
        /* 节点存在性用 charge_technology 判，不看 vooc */
        snprintf(p, sizeof p, "%s/charge_technology", g_oplus);
        if (access(p, F_OK) == 0) {
            snprintf(g_proto, sizeof g_proto, "vooc");
            snprintf(g_proto_why, sizeof g_proto_why, "tech=%ld", tech);
            return;
        }
    }

    if (proto_votable() == 0) return;

    const char *REL[] = { "/usb/real_type", "/usb/type", "/battery/charge_type", NULL };
    for (int i = 0; REL[i]; i++) {
        snprintf(p, sizeof p, "%s%s", g_ps, REL[i]);
        if (access(p, F_OK) != 0) continue;
        char t[48];
        if (path_str(p, t, sizeof t) < 0) continue;
        size_t l = strlen(types);
        snprintf(types + l, sizeof types - l, "%s%s", l ? " " : "", t);
        const char *base = strrchr(p, '/');
        l = strlen(why);
        snprintf(why + l, sizeof why - l, "%s%s=%s", l ? " " : "", base ? base + 1 : p, t);
    }
    if (strstr(types, "VOOC") || strstr(types, "vooc") || strstr(types, "SVOOC") ||
        strstr(types, "SuperDart") || strstr(types, "DART") || strstr(types, "Flash") ||
        strstr(types, "SUPERVOOC")) {
        snprintf(g_proto, sizeof g_proto, "vooc");
        snprintf(g_proto_why, sizeof g_proto_why, "%s", why[0] ? why : "type");
        return;
    }
    if (vooc == 1) {
        snprintf(g_proto, sizeof g_proto, "vooc");
        snprintf(g_proto_why, sizeof g_proto_why, "voocchg_ing=1");
        return;
    }
    if (strstr(types, "PPS") || strstr(types, "pps")) {
        snprintf(g_proto, sizeof g_proto, "pps");
        snprintf(g_proto_why, sizeof g_proto_why, "%s", why[0] ? why : "type");
        return;
    }
    if (strstr(types, "UFCS") || strstr(types, "ufcs")) {
        snprintf(g_proto, sizeof g_proto, "ufcs");
        snprintf(g_proto_why, sizeof g_proto_why, "%s", why[0] ? why : "type");
        return;
    }
    if (tech >= 14) {
        snprintf(g_proto, sizeof g_proto, "pd");
        snprintf(g_proto_why, sizeof g_proto_why, "tech=%ld（私有档已退）", tech);
        return;
    }
    if (strstr(types, "PD") || strstr(types, "pd")) {
        snprintf(g_proto, sizeof g_proto, "pd");
        snprintf(g_proto_why, sizeof g_proto_why, "%s", why[0] ? why : "type");
        return;
    }

    long v = 0, c = 0;
    snprintf(p, sizeof p, "%s/usb/voltage_max", g_ps);
    path_num(p, &v);
    snprintf(p, sizeof p, "%s/usb/current_max", g_ps);
    path_num(p, &c);
    if (v >= 8000000 && c >= 5000000) {
        snprintf(g_proto, sizeof g_proto, "vooc");
        snprintf(g_proto_why, sizeof g_proto_why, "协商 %ldV/%ldmA", v / 1000000, c / 1000);
    } else if (v > 5000000) {
        snprintf(g_proto, sizeof g_proto, "unknown");
        snprintf(g_proto_why, sizeof g_proto_why, "协商 %ldV/%ldmA，无协议字样", v / 1000000, c / 1000);
    } else {
        snprintf(g_proto, sizeof g_proto, "unknown");
        snprintf(g_proto_why, sizeof g_proto_why, "普通 USB 口（%ldV/%ldmA）", v / 1000000, c / 1000);
    }
}

/* ------------------------------------------------------------------ 电芯数 */

static int cells_count(void)
{
    if (g_c.cells_mode == 1 || g_c.cells_mode == 2) return g_c.cells_mode;

    char p[MAXPATH + 64], raw[96];
    snprintf(p, sizeof p, "%s/aging_ffc_data", g_oplus);
    if (path_str(p, raw, sizeof raw) == 0) {
        char *c1 = strchr(raw, ',');
        if (c1) {
            char *c2 = strchr(c1 + 1, ',');
            if (c2) *c2 = 0;
            if (!strcmp(c1 + 1, "2")) return 2;
            if (!strcmp(c1 + 1, "1")) return 1;
        }
    }
    long v = -1;
    snprintf(p, sizeof p, "%s/battery/voltage_now", g_ps);
    if (path_num(p, &v) < 0) {
        snprintf(p, sizeof p, "%s/voltage_now", g_ps);
        path_num(p, &v);
    }
    v = uv_norm(v);
    if (v >= 6000000 && v <= 9600000) return 2;
    return 1;
}

/* ------------------------------------------------------------------ UFCS */

/* 全量对应 lib/feat/ufcs.sh。四个状态文件（lease/hold/cool/soft）格式与 shell 一致，
 * 两版可以互相接手：C 版退出后 shell 守护能直接读这些残留。 */

static char g_uf_dir[MAXPATH];
static char g_uf_proto[8] = "";
static int g_uf_on = 0, g_uf_ma = 0, g_uf_val = 0, g_uf_eff = 0;
static int g_uf_ua = -1, g_uf_miss = 0, g_uf_revive = 0;
static int g_uf_pmiss = 0, g_uf_stmiss = 0;
static int g_uf_vusb_mv = 0;

static int uf_auto_on(void) { return g_c.ufcs_auto != 0; }
static int uf_tmax(void) { return g_c.ufcs_t; }

static int uf_locate(const char *p)
{
    const char *up = !strcmp(p, "pps") ? "PPS" : "UFCS";
    char d[MAXPATH + 64], f[MAXPATH + 64];
    const char *suf[] = { "_CURR", "", "_curr", NULL };
    for (int s = 0; suf[s]; s++) {
        snprintf(d, sizeof d, "%s/%s%s", g_votable, up, suf[s]);
        snprintf(f, sizeof f, "%s/force_val", d);
        if (access(f, F_OK) == 0) { snprintf(g_uf_dir, sizeof g_uf_dir, "%s", d); return 0; }
    }
    DIR *dp = opendir(g_votable);
    if (!dp) return -1;
    struct dirent *e;
    int rc = -1;
    while ((e = readdir(dp))) {
        if (e->d_name[0] == '.') continue;
        snprintf(d, sizeof d, "%s/%s", g_votable, e->d_name);
        snprintf(f, sizeof f, "%s/force_val", d);
        if (access(f, F_OK) != 0) continue;
        char low[128];
        size_t i = 0;
        for (; e->d_name[i] && i < sizeof low - 1; i++) low[i] = (char)tolower((unsigned char)e->d_name[i]);
        low[i] = 0;
        if (!strcmp(p, "ufcs") && !strstr(low, "ufcs")) continue;
        if (!strcmp(p, "pps") && !strstr(low, "pps")) continue;
        snprintf(g_uf_dir, sizeof g_uf_dir, "%s", d);
        rc = 0;
        break;
    }
    closedir(dp);
    return rc;
}

/* 票值统一成 mA。>12A 只可能是 µA：见过一次就落盘锁死，重启后不用再等一次大票值 */
static int uf_read(void)
{
    char p[MAXPATH + 64], b[64];
    snprintf(p, sizeof p, "%s/force_val", g_uf_dir);
    if (path_str(p, b, sizeof b) < 0) return -1;
    char *e = NULL;
    long v = strtol(b, &e, 10);
    if (e == b || v < 0) return -1;

    if (g_uf_ua != 1) {
        snprintf(p, sizeof p, "%s/ufcs.unit", g_data);
        char u[8] = "";
        if (path_str(p, u, sizeof u) == 0 && !strcmp(u, "ua")) g_uf_ua = 1;
    }
    if (v > 12000) {
        g_uf_ua = 1;
        snprintf(p, sizeof p, "%s/ufcs.unit", g_data);
        write_str(p, "ua\n");
    }
    g_uf_val = (int)(g_uf_ua == 1 ? v / 1000 : v);
    return 0;
}

/* 系统当前真正生效的票值在 status 的 effective 行（type=Min 仲裁结果）。
 * force_val 只是"待写入的强制槽"，没人接管时恒为 0，绝不能当额度用。 */
static int uf_effective(void)
{
    char p[MAXPATH + 64], line[256];
    snprintf(p, sizeof p, "%s/status", g_uf_dir);
    FILE *fp = fopen(p, "re");
    if (!fp) return -1;
    int v = -1;
    while (fgets(line, sizeof line, fp)) {
        char *seg = strstr(line, "effective=");
        if (!seg) continue;
        /* 只在 effective= 之后的片段里找，且优先认独立成字段的 v=NNNN */
        char *q = strstr(seg, " v=");
        if (q) q += 1;
        else { q = strstr(seg, "v="); if (!q) continue; }
        char *e = NULL;
        long n = strtol(q + 2, &e, 10);
        if (e != q + 2 && n >= 0) { v = (int)n; break; }
    }
    fclose(fp);
    if (v < 0) return -1;
    if (v > 12000) v /= 1000;   /* 与 uf_read 同口径：>12A 只可能是 uA */
    g_uf_eff = v;
    return 0;
}

static int uf_put(int ma)
{
    char p[MAXPATH + 64], b[32];
    if (g_uf_ua < 0) uf_read();
    long v = g_uf_ua == 1 ? (long)ma * 1000 : ma;
    snprintf(p, sizeof p, "%s/force_val", g_uf_dir);
    snprintf(b, sizeof b, "%ld\n", v);
    return write_str(p, b);
}

static int uf_active(void)
{
    char p[MAXPATH + 64], b[16];
    snprintf(p, sizeof p, "%s/force_active", g_uf_dir);
    if (path_str(p, b, sizeof b) < 0) return 0;
    return !strcmp(b, "1");
}

static int uf_vusb(void)
{
    char p[MAXPATH + 64];
    long v = -1;
    snprintf(p, sizeof p, "%s/voltage_now", g_oplus_usb);
    if (path_num(p, &v) < 0) {
        snprintf(p, sizeof p, "%s/usb/voltage_now", g_ps);
        path_num(p, &v);
    }
    v = uv_norm(v);
    if (v >= 4000000) { g_uf_vusb_mv = (int)(v / 1000); return 0; }
    return -1;
}

static int uf_batt_mv(int *out)
{
    char p[MAXPATH + 64];
    long v = -1;
    snprintf(p, sizeof p, "%s/battery/voltage_now", g_ps);
    if (path_num(p, &v) < 0) {
        snprintf(p, sizeof p, "%s/bms/voltage_now", g_ps);
        path_num(p, &v);
    }
    v = uv_norm(v);
    if (v < 2500000) return -1;
    v /= 1000;
    /* 双电芯机型报整包 7~9V：折半，否则会被 2500~5000 的窗口整条拒掉 */
    if (v > 5000 && v <= 10000 && cells_count() == 2) v /= 2;
    if (v < 2500 || v > 5000) return -1;
    *out = (int)v;
    return 0;
}

static int uf_next(int ma, int mv, int *out)
{
    int tgt = g_c.ufcs_mv;
    int err = tgt - mv;
    /* 端电压 = OCV + I×R，双芯串联 R 约 50mΩ：6A 时 IR 抬升能到 300mV。
     * 所以「超目标」必须快降（-1mV 约 -10mA，单拍最多 -3000），慢降追不上电压上涨——
     * 3.2.43 每拍只降几十 mA，5 分钟被顶到 4578mV 触发红线，撤票后 8W 锁死到拔线。 */
    if (err <= 50 && err >= -50) { *out = ma; return 0; }
    int raw;
    if (err < 0) {
        raw = err * 10;
        if (raw < -3000) raw = -3000;
    } else {
        /* 升流保持温和：宁可慢一点，也别自己把电压顶上去 */
        raw = err / 4;
        if (raw > 200) raw = 200;
    }
    raw += ma;
    if (raw < 800) raw = 800;
    if (raw > 6000) raw = 6000;
    *out = raw;
    return 0;
}

static void uf_mark(const char *path, int win)
{
    char b[48];
    snprintf(b, sizeof b, "%d %d\n", up_ticks(), win);
    write_str(path, b);
}

static int uf_window_ok(const char *path, int def)
{
    FILE *f = fopen(path, "r");
    if (!f) return 1;
    char b[64];
    if (!fgets(b, sizeof b, f)) { fclose(f); return 1; }
    fclose(f);
    long t = strtol(b, NULL, 10);
    char *sp = strchr(b, ' ');
    int w = def;
    if (sp) {
        int v = atoi(sp + 1);
        if (v > 0) w = v;
    }
    long now = up_ticks();
    return (now - t) >= w;
}

static void uf_release(const char *why)
{
    if (access(g_uf_lease, F_OK) != 0) { g_uf_on = 0; return; }
    char b[128] = "", proto[8] = "ufcs";
    long orig = 0, start = 0;
    FILE *f = fopen(g_uf_lease, "r");
    if (f) {
        if (fgets(b, sizeof b, f)) {
            char *sp = strchr(b, ' ');
            if (sp) {
                *sp = 0;
                snprintf(proto, sizeof proto, "%s", b);
                char *sp2 = strchr(sp + 1, ' ');
                if (sp2) *sp2 = 0;
                orig = strtol(sp + 1, NULL, 10);
                start = sp2 ? strtol(sp2 + 1, NULL, 10) : orig;  /* 两字段旧格式 */
            }
        }
        fclose(f);
    }

    if (uf_locate(proto) == 0) {
        /* 先读当前值再关 active：关掉后驱动常把 force_val 归 0，那时再也比不出「现在更大」 */
        long now = 0;
        if (uf_read() == 0) now = g_uf_val;
        char p[MAXPATH + 64];
        snprintf(p, sizeof p, "%s/force_active", g_uf_dir);
        write_str(p, "0\n");
        if (orig >= 0) {
            long v = g_uf_ua == 1 ? orig * 1000 : orig;
            /* 原值是 0 也要写回去：留着模块抬上去的值，下次接管会把它当成系统额度 */
            if (now != orig) {
                snprintf(p, sizeof p, "%s/force_val", g_uf_dir);
                char nb[32];
                snprintf(nb, sizeof nb, "%ld\n", v);
                write_str(p, nb);
            }
        }
    }
    unlink(g_uf_lease);
    unlink(g_uf_state_f);
    g_uf_on = 0; g_uf_ma = 0; g_uf_miss = 0;
    g_uf_revive = 0; g_uf_pmiss = 0; g_uf_stmiss = 0;
    if (why && *why) log_msg("I", "charge", "UFCS 交还：%s", why);
}

static void uf_note_soft(const char *msg)
{
    long old = 0;
    FILE *f = fopen(g_uf_soft, "r");
    if (f) { if (fscanf(f, "%ld", &old) != 1) old = 0; fclose(f); }
    long now = up_ticks();
    if (now > 0 && old > 0 && now - old < 600) return;
    log_msg("I", "charge", "%s", msg);
}

static int uf_charging(void)
{
    char st[32];
    batt_status(st, sizeof st);
    if (strstr(st, "Charging") || !strcmp(st, "Full")) return 1;
    long i = chg_current();
    if (i <= -300000) return 1;   /* chg_current 单位 µA，-300mA 才算在充 */
    return 0;
}

static int uf_engage(const char *p)
{
    if (uf_locate(p) < 0) return -1;
    char f[MAXPATH + 64];
    snprintf(f, sizeof f, "%s/force_val", g_uf_dir);
    if (access(f, W_OK) != 0) return -1;
    /* 拔线或刚插上还没协商出 5V：此刻票值必然是 0，不能当成「额度太小」记退避 */
    if (uf_vusb() < 0) return -1;
    /* 高电量不接管：原厂在这个区间本来就收流，接管只会把电流压得更低
     * （71% 实测：接管后 3.9W，不接管 15.9W）。70% 以上接管没有收益，只有副作用。 */
    {
        long cap = 0;
        if (ps_num("capacity", &cap) == 0 && cap >= 70) return 0;
    }
    if (uf_read() < 0) {
        uf_note_soft("UFCS 票值读不到，暂不接管（2 分钟后重试）");
        uf_mark(g_uf_soft, 120);
        return -1;
    }
    int orig = g_uf_val;      /* 接管前强制槽的真实值，交还时要原样写回 */
    int start = orig;         /* 起点：可能来自 effective，与 orig 不是一回事 */
    if (orig < 800) {
        /* force_val=0 是"无人强制"的常态，不等于系统额度为 0；真实额度在
         * status 的 effective 行。拿它当起点，否则这台机永远卡在门外不接管。 */
        if (uf_effective() == 0 && g_uf_eff >= 800) {
            /* 额度本来就够（>=3000）说明系统愿意给，别插手：原厂会按电量、温度合理收流，
             * 模块强行拉满只会把电压顶到红线，或把电流压得比原厂还低（71% 实测 3.9W）。
             * 只有额度被 voter 压到 3000 以下时，接管才有意义。 */
            if (g_uf_eff >= 3000) {
                char msg[96];
                snprintf(msg, sizeof msg, "UFCS 额度 %dmA 由系统自管，不接管", g_uf_eff);
                uf_note_soft(msg);
                uf_mark(g_uf_soft, 300);
                return -1;
            }
            start = g_uf_eff;
            if (start > 6000) start = 6000;   /* 与 uf_next 上限对齐，首拍不过冲 */
        } else {
            char msg[96];
            snprintf(msg, sizeof msg, "UFCS 票值 %dmA、effective 均过小，暂不接管（20 秒后重试）", orig);
            uf_note_soft(msg);
            uf_mark(g_uf_soft, 20);
            return -1;
        }
    }
    g_uf_ma = start;
    snprintf(g_uf_proto, sizeof g_uf_proto, "%s", p);
    {
        /* 三字段：路径、接管前真实值、起点。原值单独存——接管前 force_val 可能就是 0，
         * 若把 effective 当原值写进租约，交还时会在强制槽里留个几百上千的残值，
         * 下次接管读到它 >=800 就绕过「额度够就不接管」的判断。 */
        char b[80];
        snprintf(b, sizeof b, "%s %d %d\n", p, orig, start);
        write_str(g_uf_lease, b);
    }
    if (uf_put(g_uf_ma) < 0) {
        unlink(g_uf_lease);
        write_str(g_uf_hold, "1\n");
        log_msg("W", "charge", "UFCS 节点写不进，本次开机不再尝试");
        return -1;
    }
    /* 回读校验：内核可能按自己的单位解读或直接吞掉，票值变小就先撤 */
    if (uf_read() < 0 || g_uf_val < g_uf_ma * 9 / 10) {
        char p2[MAXPATH + 64];
        snprintf(p2, sizeof p2, "%s/force_active", g_uf_dir);
        write_str(p2, "0\n");
        if (g_uf_ua < 0) uf_read();
        uf_put(orig);
        unlink(g_uf_lease);
        write_str(g_uf_hold, "1\n");
        uf_mark(g_uf_cool, 300);
        log_msg("W", "charge", "UFCS 票值未被接受（写 %dmA），已撤销", g_uf_ma);
        return -1;
    }
    {
        char p2[MAXPATH + 64];
        snprintf(p2, sizeof p2, "%s/force_active", g_uf_dir);
        write_str(p2, "1\n");
    }
    g_uf_on = 1;
    /* UFCS 一接管，亮屏 FCC 必须立刻放手：两套限流同时压会互相拉扯 */
    if (access(g_scr_orig, F_OK) == 0) {
        scr_release();
        log_msg("D", "charge", "UFCS 接管后释放亮屏 FCC");
    }
    g_uf_miss = 0; g_uf_revive = 0; g_uf_pmiss = 0; g_uf_stmiss = 0;
    unlink(g_uf_soft);
    {
        char b[64];
        snprintf(b, sizeof b, "%s %d %d\n", p, g_uf_ma, g_c.ufcs_mv);
        write_str(g_uf_state_f, b);
    }
    log_msg("I", "charge", "UFCS 接管：协议=%s 起点=%dmA 目标=%dmV", p, g_uf_ma, g_c.ufcs_mv);
    return 0;
}

/* 掉功率现场：票值、force_active、FCC 当前值、lease 是否在手 */
static void pwr_detail(char *out, size_t n)
{
    char fv[24] = "?", fa[24] = "?", fcc[24] = "?";
    const char *lease = access(g_uf_lease, F_OK) == 0 ? "on" : "-";
    if (g_uf_dir[0]) {
        char p[MAXPATH + 64], b[32];
        snprintf(p, sizeof p, "%s/force_val", g_uf_dir);
        if (path_str(p, b, sizeof b) == 0) snprintf(fv, sizeof fv, "%s", b);
        snprintf(p, sizeof p, "%s/force_active", g_uf_dir);
        if (path_str(p, b, sizeof b) == 0) snprintf(fa, sizeof fa, "%s", b);
    }
    char node[64];
    if (scr_fcc_node(node, sizeof node) == 0) {
        char b[32];
        if (path_str(node, b, sizeof b) == 0) snprintf(fcc, sizeof fcc, "%s", b);
    }
    snprintf(out, n, "vote=%s/%s fcc=%s lease=%s", fv, fa, fcc, lease);
}

static void uf_tick(void)
{
    /* 电压红线锁存期间不再接管：撤票后马上重夺，等于红线没拉 */
    if (f_exists(g_ovp_hold)) return;

    proto_forget();
    proto_resolve();
    const char *p = g_proto;

    if (access(g_uf_lease, F_OK) == 0) {
        if (strcmp(p, "ufcs") && strcmp(p, "pps")) {
            /* 切应用、亮屏重协商时协议判定会抖一两拍：抖完还回来就继续守着 */
            g_uf_pmiss++;
            if (g_uf_pmiss < 4) return;
            uf_release("协议已变");
            return;
        }
        g_uf_pmiss = 0;
        g_uf_on = 1;
        if (!uf_charging()) {
            g_uf_stmiss++;
            if (g_uf_stmiss >= 3) uf_release("不在充电");
            return;
        }
        g_uf_stmiss = 0;

        int rv = -1000;
        {
            int zi;
            if (pick_batt_zone(&zi) == 0) batt_best(zi, &rv);
        }
        if (rv > -100 && rv >= uf_tmax()) {
            uf_release("电池过温");
            uf_mark(g_uf_cool, 300);
            return;
        }
        if (uf_locate(p) < 0) { uf_release("节点消失"); return; }
        {
            char ap[MAXPATH + 64];
            snprintf(ap, sizeof ap, "%s/force_active", g_uf_dir);
            if (access(ap, F_OK) == 0 && !uf_active()) {
                /* 系统会把票权收回去再还：连丢三拍算一次真收回，重夺四次才交还 */
                g_uf_miss++;
                write_str(ap, "1\n");
                if (g_uf_miss >= 3) {
                    g_uf_miss = 0;
                    g_uf_revive++;
                    if (g_uf_revive >= 4) {
                        g_uf_revive = 0;
                        uf_release("系统连续收回票权");
                        uf_mark(g_uf_cool, 60);
                        return;
                    }
                    log_msg("I", "charge", "票权被系统收回，重夺第 %d 次", g_uf_revive);
                }
            } else {
                g_uf_miss = 0;
                g_uf_revive = 0;
            }
        }
        int mv;
        if (uf_batt_mv(&mv) < 0) return;
        /* 逼近红线就别再指望 P 控制慢慢追：票值直接压到 1500，让 IR 抬升立刻消失。
         * 真到硬线附近主动交还（带冷却、不写 ovp.hold），比 OVP 锁存到拔线温和。 */
        {
            int warn = g_c.ovp_mv;
            if (warn < 4300 || warn > 4650) warn = OVP_WARN_DEF;
            if (mv >= warn - 35) {
                uf_release("端电压逼近红线");
                uf_mark(g_uf_cool, 60);
                return;
            }
            if (mv >= g_c.ufcs_mv + 120 && g_uf_ma > 1500) {
                g_uf_ma = 1500;
                if (uf_put(g_uf_ma) == 0) {
                    char b[64];
                    snprintf(b, sizeof b, "%s %d %d\n", p, g_uf_ma, mv);
                    write_str(g_uf_state_f, b);
                    log_msg("I", "charge", "UFCS 逼近红线：端电压 %dmV，票值压到 1500mA", mv);
                    return;
                }
                uf_release("票值写不进");
                return;
            }
        }
        /* 还在恒流段就守住票值：仲裁改小 force_val 会悄悄掉档 */
        if (mv < g_c.ufcs_mv - 80 && uf_read() == 0 && g_uf_val < g_uf_ma)
            uf_put(g_uf_ma);
        int nx;
        uf_next(g_uf_ma, mv, &nx);
        if (nx == g_uf_ma) return;
        g_uf_ma = nx;
        if (uf_put(g_uf_ma) < 0) { uf_release("票值写不进"); return; }
        {
            char b[64];
            snprintf(b, sizeof b, "%s %d %d\n", p, g_uf_ma, mv);
            write_str(g_uf_state_f, b);
        }
        return;
    }

    if (!uf_auto_on()) return;
    if (access(g_uf_hold, F_OK) == 0) return;
    if (strcmp(p, "ufcs") && strcmp(p, "pps")) return;
    /* 只在亮屏接管：息屏系统本来就给满，插一脚反而提前收流 */
    if (!g_screen_on) return;
    if (!uf_charging()) return;
    int rv = -1000, zi;
    if (pick_batt_zone(&zi) == 0) batt_best(zi, &rv);
    if (rv > -100 && rv >= uf_tmax()) return;
    if (!uf_window_ok(g_uf_cool, 300)) return;
    if (!uf_window_ok(g_uf_soft, 120)) return;
    uf_engage(p);
}

static void uf_recover(void)
{
    unlink(g_uf_hold);
    if (access(g_uf_lease, F_OK) == 0) uf_release("启动自检");
}

/* 输入档位：1=5V 2=9V 3=高压直充（>10V）0=读不到 */
static int vband(long v)
{
    if (v >= 10000000) return 3;
    if (v >= 7000000) return 2;
    if (v >= 4000000) return 1;
    return 0;
}

static void vtxt(long v, char *out, size_t n)
{
    if (v <= 0) { snprintf(out, n, "?V"); return; }
    long t = (v + 50000) / 100000;
    snprintf(out, n, "%ld.%ldV", t / 10, t % 10);
}

/* 掉功率/掉压事件：2 秒一采，只记不改 */
static int g_pwr_prev = 0, g_pwr_low = 0, g_pwr_band = 0, g_pwr_vprev = 0;
static int g_pwr_stmiss = 0, g_pwr_drop_at = 0, g_vdrop_at = 0;

static void pwr_drop_watch(void)
{
    char st[32] = "";
    long ibat = chg_current();
    int chg = 0;

    batt_status(st, sizeof st);
    if (strstr(st, "Charging") || !strcmp(st, "Full")) chg = 1;
    else if (ibat <= -300000) chg = 1;   /* 插电头两秒 status 还没翻过来（µA） */

    if (!chg) {
        g_pwr_stmiss++;
        if (g_pwr_stmiss >= 2) {
            g_pwr_prev = 0; g_pwr_low = 0; g_pwr_band = 0; g_pwr_vprev = 0;
        }
        return;
    }
    g_pwr_stmiss = 0;

    char p[MAXPATH + 64];
    long vusb = -1, imax = -1;
    snprintf(p, sizeof p, "%s/voltage_now", g_oplus_usb);
    path_num(p, &vusb);
    vusb = uv_norm(vusb);
    snprintf(p, sizeof p, "%s/current_max", g_oplus_usb);
    if (path_num(p, &imax) == 0) {
        if (imax > 100000) imax /= 1000;
    } else imax = -1;

    int band = vband(vusb);
    int pband = g_pwr_band;
    if (band >= 1) { g_pwr_band = band; g_pwr_vprev = (int)vusb; }
    if (band >= 1 && pband >= 2 && band < pband) {
        long now = up_ticks();
        if (now - g_vdrop_at >= 30) {
            g_vdrop_at = (int)now;
            long cool = -1;
            int bt = -1000;
            snprintf(p, sizeof p, "%s/cool_down", g_oplus);
            path_num(p, &cool);
            {
                int zi, tv;
                if (pick_batt_zone(&zi) == 0 && batt_best(zi, &tv) == 0) bt = tv;
            }
            char a[16], b[16], d[96];
            vtxt(g_pwr_vprev, a, sizeof a);
            vtxt(vusb, b, sizeof b);
            pwr_detail(d, sizeof d);
            log_msg("W", "charge", "输入降档 %s→%s imax=%ldmA batt=%ld℃ cool=%ld uf=%s %s",
                    a, b, imax > 0 ? imax / 1000 : -1,
                    bt > -100 ? bt : -1, cool, g_uf_on ? "on" : "off", d);
        }
    }

    long vbat = -1;
    snprintf(p, sizeof p, "%s/battery/voltage_now", g_ps);
    if (path_num(p, &vbat) < 0) {
        snprintf(p, sizeof p, "%s/bms/voltage_now", g_ps);
        path_num(p, &vbat);
    }
    vbat = uv_norm(vbat);
    if (vbat < 0 || ibat == -1) return;
    if (ibat < 0) ibat = -ibat;
    int pb = (int)(ibat * vbat / 1000000000000L);

    int prev = g_pwr_prev;
    g_pwr_prev = pb;
    if (prev >= 12 && pb <= prev / 2) {
        long now = up_ticks();
        if (now - g_pwr_drop_at >= 30) {
            g_pwr_drop_at = (int)now;
            long cool = -1;
            int bt = -1000;
            snprintf(p, sizeof p, "%s/cool_down", g_oplus);
            path_num(p, &cool);
            {
                int zi, tv;
                if (pick_batt_zone(&zi) == 0 && batt_best(zi, &tv) == 0) bt = tv;
            }
            char a[16], d[96];
            vtxt(vusb, a, sizeof a);
            pwr_detail(d, sizeof d);
            log_msg("W", "charge", "掉功率 %dW→%dW vusb=%s imax=%ldmA batt=%ld℃ cool=%ld uf=%s %s",
                    prev, pb, a, imax > 0 ? imax / 1000 : -1,
                    bt > -100 ? bt : -1, cool, g_uf_on ? "on" : "off", d);
        }
        g_pwr_low = 1;
    } else if (pb >= 12 && g_pwr_low) {
        g_pwr_low = 0;
        log_msg("I", "charge", "功率恢复 %dW", pb);
    }
}

/* ---------------- 电压红线 ----------------
 * 过压比过热更不可逆：原厂 CV 把单芯压在 4.45~4.50V，真看到 4.575V 说明上限被谁抬开了
 * （票值、阶梯末档、或我们自己）。这里不写 CHG_DISABLE——那是停充，归原厂管——只做一件事：
 * 撤掉本模块的全部干预，让原厂 CV 重新接管，并锁存到拔线为止。
 * 硬线 4610mV 单拍触发（已越过电芯 4.60V 绝对上限），软线按 ovp_mv 连两拍触发。 */
static int g_ovp_n = 0;

/* 单芯电压 mV。2S 整包按芯数折算，别把 8.4V 拿去比 4.575V。 */
static int ovp_mv(void)
{
    long v = 0;
    if (ps_num("voltage_now", &v) != 0 || v <= 0) return -1;
    v = uv_norm(v) / 1000;
    if (v < 3000) return -1;
    /* 单芯不可能到 6V：>=6000 一定整包。以前写 >6000，双芯恰好报 6000 时
     * 会按单芯比，直接误触红线。 */
    if (v >= 6000) {
        int n = cells_count();
        if (n >= 2) v /= n;
    }
    return (int)v;
}

static void ovp_fire(int mv, int hard)
{
    char b[128];
    snprintf(b, sizeof b, "%ld|%d|%s\n", (long)time(NULL), mv, hard ? "hard" : "soft");
    write_str(g_ovp_hold, b);
    g_ovp_n = 0;
    uf_release("电压红线");
    cool_restore();
    log_msg("W", "charge", "电压红线：%dmV 触发（%s），已撤票并还原 cool_down，锁存到拔线",
            mv, hard ? "硬线 4610mV 单拍" : "连两拍");
}

static void ovp_tick(void)
{
    int warn;

    if (!g_c.ovp_guard) {
        if (f_exists(g_ovp_hold)) unlink(g_ovp_hold);
        g_ovp_n = 0;
        return;
    }

    /* 拔线才解锁：插着线时 status 会在 Not charging / Full 之间跳，拿它当判据会误放 */
    if (!usb_present()) {
        if (f_exists(g_ovp_hold)) {
            unlink(g_ovp_hold);
            g_ovp_n = 0;
            log_msg("I", "charge", "电压红线：已拔线，锁存解除");
        }
        return;
    }
    if (f_exists(g_ovp_hold)) return;

    int mv = ovp_mv();
    if (mv < 0) return;
    if (mv <= OVP_RELEASE) { g_ovp_n = 0; return; }
    if (mv >= OVP_HARD) { ovp_fire(mv, 1); return; }

    warn = g_c.ovp_mv;
    if (warn < 4300 || warn > 4650) warn = OVP_WARN_DEF;
    if (mv >= warn) {
        if (++g_ovp_n >= 2) ovp_fire(mv, 0);
        return;
    }
    g_ovp_n = 0;
}

static void uf_state_write_line(char *out, size_t n)
{
    FILE *f = fopen(g_uf_state_f, "r");
    if (f) {
        char p[16] = "?", b[64];
        int ma = 0;
        if (fgets(b, sizeof b, f)) {
            if (sscanf(b, "%15s %d", p, &ma) >= 1)
                snprintf(out, n, "%s 接管中 %dmA", p, ma);
            else
                snprintf(out, n, "待协议");
        } else snprintf(out, n, "待协议");
        fclose(f);
        return;
    }
    if (!uf_auto_on()) { snprintf(out, n, "已停用（action.sh ufcs on 可恢复）"); return; }
    if (access(g_uf_hold, F_OK) == 0) { snprintf(out, n, "本机节点不可写"); return; }
    snprintf(out, n, "待协议");
}

static int app_ufcs(void)
{
    char line[96];
    proto_resolve();
    uf_state_write_line(line, sizeof line);
    printf("节点      %s\n", g_votable);
    printf("协议      %s（%s）\n", g_proto[0] ? g_proto : "?", g_proto_why);
    printf("票值      %s\n", line);
    return 0;
}

/* ------------------------------------------------------------------ check */

static int count_files(const char *dir)
{
    DIR *d = opendir(dir);
    if (!d) return 0;
    struct dirent *e;
    int n = 0;
    while ((e = readdir(d))) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        char p[MAXPATH * 2];
        snprintf(p, sizeof p, "%s/%s", dir, e->d_name);
        struct stat st;
        if (lstat(p, &st) < 0) continue;
        if (S_ISDIR(st.st_mode)) n += count_files(p);
        else if (S_ISREG(st.st_mode)) n++;
    }
    closedir(d);
    return n;
}

static const char *proto_text(void)
{
    if (!strcmp(g_proto, "none")) return "未接适配器";
    if (!strcmp(g_proto, "vooc")) return "VOOC / SuperVOOC 私有快充";
    if (!strcmp(g_proto, "ufcs")) return "UFCS 公有快充";
    if (!strcmp(g_proto, "pps")) return "PPS 公有快充";
    if (!strcmp(g_proto, "pd")) return "PD / 普通快充";
    return "未知";
}

static void app_check(void)
{
    char ver[32] = "?", soc[64] = "?", rom[48] = "?";
    prop_key("version", ver, sizeof ver);
    getprop_v("ro.soc.model", soc, sizeof soc);
    getprop_v("ro.build.version.release", rom, sizeof rom);

    printf("== Quick Charge 适配检查 ==\n");
    printf("模块: v%s · %s / Android %s\n", ver, soc[0] ? soc : "?", rom[0] ? rom : "?");

    zones_scan();
    int n = g_zn, ok = 0;
    char emul[MAXPATH] = "";
    for (int i = 0; i < g_zn; i++) {
        if (zone_temp(&g_z[i]) < -100) continue;
        ok++;
        if (!emul[0]) {
            char p[MAXPATH + 16];
            snprintf(p, sizeof p, "%s/emul_temp", g_z[i].path);
            if (access(p, F_OK) == 0) snprintf(emul, sizeof emul, "%s", g_z[i].path);
        }
    }

    char sname[64] = "";
    int zi;
    if (pick_batt_zone(&zi) == 0) {
        const char *b = strrchr(g_z[zi].path, '/');
        snprintf(sname, sizeof sname, "%s", b ? b + 1 : g_z[zi].path);
    }
    int has_shell = access(g_shellproc, F_OK) == 0;

    int cfg = 0;
    {
        char d[MAXPATH];
        if (overrides_dir(d, sizeof d) == 0) cfg = count_files(d);
    }

    curr_prepare();
    int ncur = 0;
    char cur0[MAXPATH] = "";
    for (int i = 0; i < g_curr_n; i++) {
        if (access(g_curr_nodes[i], F_OK) != 0) continue;
        ncur++;
        if (!cur0[0]) snprintf(cur0, sizeof cur0, "%s", g_curr_nodes[i]);
    }

    int cells = cells_count();
    const char *cwhy = "无依据，按单芯";
    if (g_c.cells_mode == 1 || g_c.cells_mode == 2) cwhy = "手动指定";
    else {
        char p[MAXPATH + 64];
        snprintf(p, sizeof p, "%s/aging_ffc_data", g_oplus);
        if (access(p, F_OK) == 0) cwhy = "aging 直报";
        else {
            long v = -1;
            snprintf(p, sizeof p, "%s/battery/voltage_now", g_ps);
            if (path_num(p, &v) < 0) {
                snprintf(p, sizeof p, "%s/voltage_now", g_ps);
                path_num(p, &v);
            }
            v = uv_norm(v);
            if (v >= 6000000 && v <= 9600000) cwhy = "整包电压";
        }
    }

    if (ok == 0) {
        printf("[--] 温区     %d 个 · 一个都读不到\n", n);
        if (g_zn > 0) {
            char b[64] = "";
            char p[MAXPATH + 16];
            snprintf(p, sizeof p, "%s/type", g_z[0].path);
            path_str(p, b, sizeof b);
            printf("     首个温区 %s · type=%s\n", strrchr(g_z[0].path, '/') + 1, b[0] ? b : "?");
        }
    } else {
        printf("[ok] 温区     %d 个 · 可读 %d 个%s%s\n", n, ok,
               sname[0] ? " · 哨兵 " : "", sname);
    }
    if (emul[0]) printf("[ok] 温度改写 emul_temp（%s）\n", strrchr(emul, '/') + 1);
    else if (has_shell) printf("[ok] 温度改写 %s\n", g_shellproc);
    else printf("[--] 温度改写 不可用（无 emul_temp，也无 shell-temp）\n");

    if (cfg > 0) printf("[ok] 配置改写 命中 %d 个\n", cfg);
    else printf("[--] 配置改写 未命中本机型的配置文件\n");

    if (cur0[0]) {
        printf("[ok] 限流     %s\n", cur0);
        if (ncur > 1) printf("             共 %d 个可写节点\n", ncur);
    } else {
        printf("[--] 限流     没找到可写的电流节点\n");
    }

    if (!strcmp(cwhy, "手动指定") || !strcmp(cwhy, "aging 直报"))
        printf("[ok] 电芯     %d 芯 · %s\n", cells, cwhy);
    else
        printf("[--] 电芯     %d 芯 · %s\n", cells, cwhy);

    plat_resolve();
    proto_resolve();
    const char *pt = !strcmp(g_plat, "mtk") ? "MediaTek（MTK）" :
                     !strcmp(g_plat, "qcom") ? "Qualcomm（高通）" : "其他";
    printf("[ok] 平台     %s · %s\n", pt, g_plat[0] ? g_plat : "未知");
    printf("%s 协议     %s（%s）\n",
           (!strcmp(g_proto, "unknown") || !strcmp(g_proto, "none")) ? "[--]" : "[ok]",
           proto_text(), g_proto_why);

    char ufl[96];
    uf_state_write_line(ufl, sizeof ufl);
    if (!strcmp(g_proto, "ufcs") || !strcmp(g_proto, "pps"))
        printf("[ok] 提流     %s（检测到公有快充，自动接管）\n", ufl);
    else
        printf("[--] 提流     %s（仅 UFCS / PPS 生效）\n", ufl);

    /* 输入侧三件套：排功率问题第一眼看这个 */
    long iv = -1, ii = -1, im = -1;
    char p[MAXPATH + 64];
    snprintf(p, sizeof p, "%s/voltage_now", g_oplus_usb);
    if (path_num(p, &iv) < 0) { snprintf(p, sizeof p, "%s/usb/voltage_now", g_ps); path_num(p, &iv); }
    iv = uv_norm(iv);
    snprintf(p, sizeof p, "%s/current_now", g_oplus_usb);
    if (path_num(p, &ii) < 0) { snprintf(p, sizeof p, "%s/usb/current_now", g_ps); path_num(p, &ii); }
    if (ii > 100000 || ii < -100000) ii /= 1000;
    snprintf(p, sizeof p, "%s/usb/current_max", g_ps);
    if (path_num(p, &im) < 0) { snprintf(p, sizeof p, "%s/current_max", g_oplus_usb); path_num(p, &im); }
    if (im > 100000) im /= 1000;

    if (iv > 0) {
        printf("[ok] 输入     %.2fV", (double)iv / 1e6);
        if (ii > 0) printf(" · %.2fA", (double)(ii < 0 ? -ii : ii) / 1000);
        if (im > 0) printf(" · 上限 %.2fA", (double)im / 1000);
        if (iv >= 10000000) printf("（高压档）");
        else if (iv >= 7000000) printf("（9V 档）");
        else if (iv >= 4000000) printf("（5V 档）");
        printf("\n");
    } else {
        printf("[--] 输入     读不到（usb 节点不报电压）\n");
    }

    /* 电芯电流原始值与单位：真机确认量纲就看这一行 */
    const char *CN[] = { "/battery/current_now", "/bms/current_now", NULL };
    for (int i = 0; CN[i]; i++) {
        snprintf(p, sizeof p, "%s%s", g_ps, CN[i]);
        if (access(p, R_OK) != 0) continue;
        long raw;
        if (path_num(p, &raw) < 0) continue;
        int is_ua = raw > 100000 || raw < -100000;
        long nrm = is_ua ? raw / 1000 : raw;
        const char *unit = is_ua ? "µA" : "mA";
        const char *rel = strstr(p, "/class/");
        printf("[ok] 电流     %s 原始 %ld → %ldmA（按 %s）\n",
               rel ? rel + 7 : p, raw, nrm, unit);
        break;
    }

    const char *grade, *note;
    if (ok == 0) { grade = "D"; note = "温区读不到，伪装没有依据"; }
    else if ((emul[0] || has_shell) && cfg > 0) { grade = "A"; note = "全功能可用"; }
    else if (emul[0] || has_shell) { grade = "B"; note = "仅运行时温度改写，本机型配置格式未适配"; }
    else if (cfg > 0) { grade = "C"; note = "仅配置文件改写，内核未开温度模拟"; }
    else { grade = "D"; note = "没有可用的改写路径"; }
    printf("结论: %s（%s）\n", note, grade);

    if (!strcmp(g_plat, "mtk") && !strcmp(g_proto, "vooc"))
        printf("建议: MTK + 私有快充由内核 charger-manager 独立限温；模块不设温度墙，热量交给系统与硬件保护\n");
    else if (!strcmp(g_plat, "mtk"))
        printf("建议: MTK 温度编码与命名都已归一；unlock 不生效时先确认 constant_charge_current_max\n");
}

/* ------------------------------------------------------------------ CLI */

/* 这一组 applet 是 action.sh 的 C 版。迁移期与 shell 并存，输出要与
 * sd_do_status / sd_do_logs 逐字对齐，方便用 diff 做回归。 */

static int f_exists(const char *p) { return p && *p && access(p, F_OK) == 0; }

static long f_size(const char *p)
{
    struct stat st;
    if (stat(p, &st) < 0) return -1;
    return (long)st.st_size;
}

static long f_num(const char *p, long def)
{
    char b[64];
    if (read_line(p, b, sizeof b) < 0) return def;
    char *e = NULL;
    long v = strtol(b, &e, 10);
    if (e == b) return def;
    return v;
}

static int pid_alive(long pid) { return pid > 1 && kill((pid_t)pid, 0) == 0; }

/* 模块目录被移走（手动 rm -rf、管理器强删）时守护自己退出。
 * 只看 module.prop：bin/qcmon 在升级瞬间可能短暂缺失，拿它当判据会误退。 */
static int mod_present(void)
{
    char p[MAXPATH + 32];
    if (!g_moddir[0] || !f_exists(g_moddir)) return 0;
    snprintf(p, sizeof p, "%s/module.prop", g_moddir);
    return f_exists(p);
}

static long daemon_pid(void)
{
    char p[MAXPATH + 32];
    snprintf(p, sizeof p, "%s/daemon.pid", g_run);
    long pid = f_num(p, 0);
    return pid_alive(pid) ? pid : 0;
}

/* 心跳第一列是开机秒数：跨重启后 now-up 为负，按「还没写过心跳」处理 */
static long hb_age(void)
{
    char b[64], p[MAXPATH + 32];
    snprintf(p, sizeof p, "%s/hb", g_run);
    FILE *f = fopen(p, "r");
    if (!f) return -1;
    if (!fgets(b, sizeof b, f)) { fclose(f); return -1; }
    fclose(f);
    long up = strtol(b, NULL, 10);
    long age = up_ticks() - up;
    return age >= 0 ? age : -1;
}

static int module_dir_ok(const char *d)
{
    char p[MAXPATH + 32];
    if (!f_exists(d)) return 0;
    snprintf(p, sizeof p, "%s/disable", d);
    if (f_exists(p)) return 0;
    snprintf(p, sizeof p, "%s/remove", d);
    if (f_exists(p)) return 0;
    return 1;
}

static int nm_active(void)
{
    static const char *N[] = { "meta-nomount", "nomount", NULL };
    char d[MAXPATH];
    for (int i = 0; N[i]; i++) {
        snprintf(d, sizeof d, "%s/modules/%s", g_adb, N[i]);
        if (module_dir_ok(d)) return 1;
    }
    return 0;
}

static const char *mm_dir(void)
{
    static const char *M[] = {
        "meta-hybrid_mount", "hybrid_mount", "meta-magic_mount",
        "meta-magic_mount-rs", "meta-mm", "magic_mount", "mountify", NULL
    };
    static char d[MAXPATH];
    for (int i = 0; M[i]; i++) {
        snprintf(d, sizeof d, "%s/modules/%s", g_adb, M[i]);
        if (module_dir_ok(d)) return d;
    }
    return NULL;
}

static const char *mm_name(void)
{
    const char *d = mm_dir();
    if (!d) return "";
    const char *b = strrchr(d, '/');
    b = b ? b + 1 : d;
    if (strstr(b, "hybrid")) return "Hybrid Mount";
    if (strstr(b, "mountify")) return "Mountify";
    return "Magic Mount";
}

static int overrides_dir(char *out, size_t n)
{
    snprintf(out, n, "%s/files", g_moddir);
    if (f_exists(out)) return 0;
    snprintf(out, n, "%s/overrides", g_data);
    if (f_exists(out)) return 0;
    return -1;
}

/* 与 sd_mounts_alive 同义：mountinfo 里能看到覆盖层，才算真的挂上了 */
static int mounts_alive(void)
{
    if (g_c.overrides_off) return 0;
    char d[MAXPATH], line[1024];
    if (overrides_dir(d, sizeof d) < 0) return 0;
    FILE *f = fopen("/proc/self/mountinfo", "r");
    if (!f) return 0;
    int hit = 0;
    while (fgets(line, sizeof line, f)) {
        if (strstr(line, d)) { hit = 1; break; }
    }
    fclose(f);
    return hit;
}

static const char *mount_mode(char *nm_list, size_t n)
{
    snprintf(nm_list, n, "%s/nm.list", g_data);
    if (nm_active()) return f_size(nm_list) > 0 ? "nomount" : "nomount-idle";
    if (mm_dir()) return f_size(nm_list) > 0 ? "meta" : "meta-idle";
    if (mounts_alive()) return "bind";
    return "none";
}

/* 与 sd_scr_state 一致；返回静态缓冲，别在一条 printf 里同时调两次 */
static const char *scr_state(void)
{
    static char w[32];
    if (!strcmp(g_c.temp_mode, "off")) return "disabled";
    if (f_exists(g_scr_fail)) {
        char node[64];
        if (scr_node(node, sizeof node) == 0 || scr_fcc_node(node, sizeof node) == 0)
            unlink(g_scr_fail);
        else
            return "none";
    }
    if (f_exists(g_scr_way)) {
        if (read_line(g_scr_way, w, sizeof w) >= 0) {
            char *e = w + strlen(w);
            while (e > w && (e[-1] == '\n' || e[-1] == '\r' || e[-1] == ' ')) *--e = 0;
            if (*w) return w;
        }
    }
    return "idle";
}

/* 真实温度：先用守护 330 秒内的遥测缓存，再现场读电池温区 */
static void real_temp(int *real, char *zone, size_t zn, const char **src)
{
    char s[320], rs[24], ls[16], zs[64], os[16], ms[16], es[8];
    long up = 0;

    *real = -1000;
    snprintf(zone, zn, "none");
    *src = "未读到";

    if (read_line(g_sensor, s, sizeof s) >= 0 &&
        sscanf(s, "%ld %23s %15s %63s %15s %15s %7s", &up, rs, ls, zs, os, ms, es) == 7) {
        long a = up_ticks() - up;
        if (a >= 0 && a <= 330 && strcmp(rs, "-") && *rs) {
            char *e = NULL;
            long v = strtol(rs, &e, 10);
            if (e != rs) {
                *real = (int)v;
                snprintf(zone, zn, "%s", strcmp(zs, "-") ? zs : "none");
                *src = "cache";
                return;
            }
        }
    }

    int zi;
    if (pick_batt_zone(&zi) == 0) {
        int v;
        if (batt_best(zi, &v) == 0) {
            const char *b = strrchr(g_z[zi].path, '/');
            snprintf(zone, zn, "%s", b ? b + 1 : g_z[zi].path);
            *real = v;
            *src = "live";
        }
    }
}

static void app_help(void)
{
    printf("qcmon %s —— Quick Charge 单一入口（C 版）\n\n", VER);
    printf("用法: qcmon <命令> [参数]\n\n");
    printf("  status                    当前状态：模式/伪装/哨兵/接管/配置/守护\n");
    printf("  json                      机器可读状态（JSON，供 WebUI 使用）\n");
    printf("  power                     电流 / 电压 / 功率读数（JSON，供面板采样）\n");
    printf("  check                     适配检查：温区/改写/限流/电芯/平台/协议/输入\n");
    printf("  probe                     温度读取自检（温区/电池节点/决策现场）\n");
    printf("  zones                     温区清单（类型/分类/温度）\n");
    printf("  tiers                     充电阶梯诊断：列出所有能限流的节点与当前值\n");
    printf("  diag [秒] [间隔]          现场诊断采样（默认 120s/2s）\n");
    printf("  env                       环境概要：路径/平台/协议/节点可写性\n\n");
    printf("  temp <off|static|charge> [℃] 温度模式（默认 charge 30℃）\n");
    printf("  shell <℃|off>              等同 temp static\n");
    printf("  base <20-33>               伪装温度（只改数值，不切换模式）\n");
    printf("  core <off|20-100>          CPU/GPU/DDR 固定伪装\n");
    printf("  noncore <off|20-100>       其它温区固定伪装\n");
    printf("  batt <off|20-45>           电池 NTC 伪装（默认关）\n\n");
    printf("  unlock <on|off>            取消充电阶梯限流（写 HAL 限流节点）\n");
    printf("  cool <on|off>              亮屏降流解锁（写 cool_down=0，没效果自动回退）\n");
    printf("  ufcs [on|off|mv N|t N]     UFCS / PPS 自动提流与目标电压/交还温度\n");
    printf("  ovp [on|off|4300-4650]     电压红线：单芯超阈值就撤票交还原厂\n");
    printf("  hz <60-185|off> [soft|hard] 设置刷新率；hard 额外锁定内容帧率匹配\n");
    printf("  hzguard <on|off>           开关强制锁定（档位不变，只切换力度）\n");
    printf("  pscale <50-200>            电流校准百分比\n");
    printf("  cells <auto|1|2>           电芯数：自动判断 / 强制单芯 / 强制双芯\n");
    printf("  level <on|off>             诊断日志开关\n\n");
    printf("  mount | umount             挂载 / 卸载配置覆盖层（umount 连注入一起撤）\n");
    printf("  rebuild                    重新生成并挂载配置覆盖层\n");
    printf("  overrides <on|off>         配置改写总开关\n");
    printf("  cfg                        配置覆盖层状态（产物/镜像/清单/指纹）\n");
    printf("  restart                    重启守护进程（改完参数后强制立即生效）\n");
    printf("  reboot-safe                退出安全模式并立即重挂\n");
    printf("  reset                      恢复初始状态（清空全部参数）\n");
    printf("  get <键> / set <键> <值>    直接读写 state.conf\n");
    printf("  log [e|w|boot|daemon|N]    看日志：级别过滤、段、最后 N 行\n");
    printf("  snap                       写一条充放电快照进日志\n");
    printf("  chg                        充放电快照（单行）\n");
    printf("  sensor                     传感器与屏幕状态快照\n");
    printf("  menu                       交互菜单（仅限有终端的终端模拟器里使用）\n");
    printf("  once / bench [N]           跑一轮决策 / 决策性能测量\n");
    printf("  -v | ver                   版本\n");
    printf("  （无参数）                 启动守护\n");
}

static void app_status(void)
{
    char core[16] = "off", nc[16] = "off", bs[16] = "off";
    char zone[64], nm_list[MAXPATH + 32], mode[32];
    char ml[MAXPATH + 32];
    const char *src = "";
    int real = -1000;

    zones_scan();
    /* 守护里靠连续两次读到暗确认息屏；单次命令没有历史，采两次 */
    screen_tick();
    screen_tick();
    real_temp(&real, zone, sizeof zone, &src);

    if (g_c.core_temp >= 20) snprintf(core, sizeof core, "%d", g_c.core_temp);
    if (g_c.noncore_temp >= 20) snprintf(nc, sizeof nc, "%d", g_c.noncore_temp);

    printf("模式      %s", g_c.temp_mode);
    if (!strcmp(g_c.temp_mode, "static"))
        printf(" · 恒定 %d℃", g_c.shell_temp);
    else if (!strcmp(g_c.temp_mode, "charge"))
        printf(" · 恒定 %d℃（插电即写，不设电量阈值）", g_c.shell_temp);
    else
        printf(" · 未启用（仅配置改写生效）");
    printf("\n");

    printf("固定伪装  核心 %s   非核心 %s\n", core, nc);

    if (batt_spoof_on()) {
        int bt = batt_temp_ps();
        snprintf(bs, sizeof bs, "%d", g_c.batt_spoof);
        if (bt > -100) printf("电池伪装  %s℃ · 真实 %d℃\n", bs, bt);
        else           printf("电池伪装  %s℃ · 真实温度读不到\n", bs);
    } else {
        printf("电池伪装  关闭（电池 NTC 真实）\n");
    }

    if (g_c.chg_unlock)
        printf("阶梯解锁  已开启（写 0 解除 HAL 限流，不按温度撤销）\n");
    else
        printf("阶梯解锁  关闭（系统按温度分档；unlock on 可解除）\n");

    if (g_c.cool_unlock) {
        char bad[MAXPATH + 32];
        snprintf(bad, sizeof bad, "%s/cool.bad", g_run);
        if (f_exists(bad))
            printf("降流解锁  已开启 · 本机写着有反噬，本次开机已停手\n");
        else
            printf("降流解锁  已开启（cool_down>0 时写 0，20 秒复查，没效果自动还原）\n");
    } else {
        printf("降流解锁  关闭（亮屏被降流时只记录）\n");
    }

    if (g_c.ovp_guard) {
        int w = g_c.ovp_mv;
        if (w < 4300 || w > 4650) w = OVP_WARN_DEF;
        if (f_exists(g_ovp_hold))
            printf("电压红线  %dmV · 已触发，锁存到拔线（撤票并还原 cool_down）\n", w);
        else
            printf("电压红线  %dmV 连两拍 / 4610mV 单拍（撤票交还原厂，锁存到拔线）\n", w);
    } else {
        printf("电压红线  关闭\n");
    }

    if (real > -100) printf("温度哨兵  %s %d℃  [%s]\n", zone, real, src);
    else             printf("温度哨兵  %s -℃  [%s]\n", zone, src);

    const char *ss = scr_state();
    if (!strcmp(ss, "kernel"))        printf("亮屏快充  已接管（内核 ignore_screen_state）\n");
    else if (!strcmp(ss, "fcc"))      printf("亮屏快充  %s\n", g_screen_on ? "已接管（回写 FCC）" : "息屏交还驱动（下次亮屏再接管）");
    else if (!strcmp(ss, "none"))     printf("亮屏快充  本机不支持（无屏幕状态参数，也没有可写的电池侧电流节点）\n");
    else if (!strcmp(ss, "disabled")) printf("亮屏快充  当前「关闭」模式，不接管\n");
    else {
        long base = f_num(g_fcc_norm, 0);
        if (!g_screen_on)  printf("亮屏快充  已记基准，等待接管\n");
        else if (base > 0) printf("亮屏快充  等待充电（已有基准 %ldmA）\n", base);
        else               printf("亮屏快充  等待充电（还没学到基准，息屏充一次即可）\n");
    }

    snprintf(mode, sizeof mode, "%s", mount_mode(nm_list, sizeof nm_list));
    snprintf(ml, sizeof ml, "%s/mounts.list", g_data);
    long nmn = f_exists(nm_list) ? count_lines(nm_list) : 0;
    int mt = count_uniq(ml);
    if (!strcmp(mode, "nomount"))
        printf("配置      注入 %ld 个文件（NoMount 注入，无挂载）\n", nmn);
    else if (!strcmp(mode, "nomount-idle"))
        printf("配置      NoMount 在位，但没有注入文件（产物未生成或 nm.list 为空，执行 rebuild）\n");
    else if (!strcmp(mode, "meta"))
        printf("配置      %ld 个文件（%s 托管，开机挂载）\n", nmn, mm_name());
    else if (!strcmp(mode, "meta-idle"))
        printf("配置      %s 在位，但没有交付文件\n", mm_name());
    else if (!strcmp(mode, "bind"))
        printf("配置      挂载 %d 个文件\n", mt);
    else if (mt > 0)
        printf("配置      %d 条记录，一条也没挂上\n", mt);
    else
        printf("配置      无需覆盖系统文件\n");

    long dp = daemon_pid();
    long age = hb_age();
    if (dp > 0) {
        if (age >= 0) printf("守护      运行中 pid=%ld（%ld 秒前心跳）\n", dp, age);
        else          printf("守护      运行中 pid=%ld（尚未写心跳）\n", dp);
    } else {
        printf("守护      未运行\n");
    }

    {
        char p[MAXPATH + 32];
        snprintf(p, sizeof p, "%s/boot.count", g_data);
        long bc = f_num(p, 0);
        if (bc > 3) printf("⚠ 安全模式：连续 %ld 次开机未完成，本次未挂载配置\n", bc);
    }
    printf("诊断日志  %s\n", g_c.log_level == 0 ? "关闭" : "开启（详细）");
}

/* 读 state.conf 里某个键的原始值；没有就返回 -1 */
static int conf_key(const char *k, char *out, size_t n)
{
    FILE *f = fopen(g_state, "r");
    if (!f) return -1;
    char line[MAXLINE];
    size_t kl = strlen(k);
    int found = -1;
    while (fgets(line, sizeof line, f)) {
        if (strncmp(line, k, kl) || line[kl] != '=') continue;
        char *v = line + kl + 1, *e = v + strlen(v);
        while (e > v && (e[-1] == '\n' || e[-1] == '\r')) *--e = 0;
        if (out && n) snprintf(out, n, "%s", v);
        found = 0;
        break;
    }
    fclose(f);
    return found;
}

static void daemon_kick(void)
{
    long pid = daemon_pid();
    if (pid > 0) kill((pid_t)pid, SIGHUP);
}

static int app_get(int argc, char **argv)
{
    if (argc < 3) { printf("用法: get <键>\n"); return 1; }
    char v[256];
    if (conf_key(argv[2], v, sizeof v) < 0) {
        printf("\n");
        return 1;
    }
    printf("%s\n", v);
    return 0;
}

static int app_set(int argc, char **argv)
{
    if (argc < 4) { printf("用法: set <键> <值>\n"); return 1; }
    const char *k = argv[2], *v = argv[3];
    for (const char *p = k; *p; p++) {
        if (!((*p >= 'a' && *p <= 'z') || *p == '_')) {
            printf("键名只能是小写字母和下划线: %s\n", k);
            return 1;
        }
    }
    if (state_set(k, v) < 0) { printf("写入失败: %s=%s\n", k, v); return 1; }
    conf_load();
    daemon_kick();
    printf("%s=%s\n", k, v);
    return 0;
}

/* 与 sd_do_logs 的过滤规则一致 */
static int log_line_match(const char *l, int mode)
{
    switch (mode) {
        case 1: return strstr(l, " E [") != NULL;
        case 2: return strstr(l, " E [") != NULL || strstr(l, " W [") != NULL;
        case 0: return strstr(l, " E [") != NULL || strstr(l, " W [") != NULL ||
                       strstr(l, " I [") != NULL;
        default: return 1;
    }
}

static int app_log(int argc, char **argv)
{
    const char *arg = argc > 2 ? argv[2] : "";
    int mode = 0, n = 40, sect = 0;
    if (!strcmp(arg, "e") || !strcmp(arg, "E")) mode = 1;
    else if (!strcmp(arg, "w") || !strcmp(arg, "W")) mode = 2;
    else if (!strcmp(arg, "boot")) { sect = 1; }
    else if (!strcmp(arg, "daemon")) { sect = 2; }
    else if (!strcmp(arg, "d") || !strcmp(arg, "D") || !*arg) mode = 3;
    else {
        char *e = NULL;
        long v = strtol(arg, &e, 10);
        if (e != arg && *e == 0) { n = (int)v; mode = 3; }  /* 纯数字：tail -n */
        else { n = 60; mode = 3; }                          /* 其它参数：整段尾部 */
    }
    if (n < 1) n = 1;

    int fd = open(g_log, O_RDONLY | O_CLOEXEC);
    if (fd < 0) { printf("（还没有日志）\n"); return 0; }
    long sz = lseek(fd, 0, SEEK_END);
    if (sz < 0) sz = 0;
    if (sz > (1 << 20)) sz = 1 << 20;
    lseek(fd, -sz, SEEK_END);
    char *buf = malloc((size_t)sz + 1);
    if (!buf) { close(fd); return 1; }
    ssize_t r = read(fd, buf, (size_t)sz);
    close(fd);
    if (r < 0) r = 0;
    buf[r] = 0;

    /* 切行，只留指针 */
    int cap = 256, cnt = 0;
    char **ln = malloc(sizeof(char *) * (size_t)cap);
    if (!ln) { free(buf); return 1; }
    char *p = buf;
    while (*p) {
        char *nl = strchr(p, '\n');
        if (cnt == cap) {
            cap *= 2;
            char **t = realloc(ln, sizeof(char *) * (size_t)cap);
            if (!t) break;
            ln = t;
        }
        ln[cnt++] = p;
        if (!nl) break;
        *nl = 0;
        p = nl + 1;
    }

    int start = 0;
    if (sect) {
        /* 取最后一个段头，与 awk 'f=1' 每次匹配都重置起点一致 */
        const char *tag = sect == 1 ? "| boot |" : "| daemon |";
        start = 0;
        for (int i = cnt - 1; i >= 0; i--) {
            if (strstr(ln[i], tag)) { start = i; break; }
        }
        n = 120;
    }

    int *idx = malloc(sizeof(int) * (size_t)(cnt > 0 ? cnt : 1));
    if (!idx) { free(ln); free(buf); return 1; }
    int k = 0;
    for (int i = start; i < cnt; i++) {
        if (sect || log_line_match(ln[i], mode)) idx[k++] = i;
    }
    int f = k > n ? k - n : 0;
    for (int i = f; i < k; i++) printf("%s\n", ln[idx[i]]);

    free(idx);
    free(ln);
    free(buf);
    return 0;
}

/* ============================================================== 配置改写 */
/* 对应 lib/cfg/transform.sh 与 lib/cfg/mount.sh。shell 版靠 sed/awk/find 拼，
 * 这里全部内联：文本改写走内存逐行替换，挂载走 mount(2)/setxattr，
 * NoMount / Magic Mount 走 fork+exec 调它们的 CLI。
 *
 * 目录约定与 shell 一致：
 *   $MODDIR/files/<rel>      改写产物（不可写时退到 $DATA/overrides）
 *   $DATA/backup/<rel>       原件备份（只给人手取，模块不自动回滚）
 *   $MODDIR/system/<rel>     元模块镜像
 *   $DATA/nm.list            注入清单
 *   $DATA/built.id           生成指纹
 *   $DATA/mounts.list        bind mount 清单
 */
enum { XF_NONE = 0, XF_HIGHTEMP, XF_CONTROL, XF_FPS, XF_LEGACY, XF_JSON, XF_QEGA, XF_CURVE };

/* 定义在配置运行时辅助段，这里先用 */
static int state_int(const char *k, int def, int lo, int hi);

/* 与 SD_CFG_DIRS 同序；值是相对根的前缀，真机上拼上 g_sys（测试用临时根） */
static const char *CFG_DIRS[] = {
    "/vendor/etc", "/odm/etc", "/my_stock/etc", "/my_product/etc",
    "/system/vendor/etc", "/system/system_ext/etc", "/vendor/qti/etc", NULL
};

static void dir_of(const char *path, char *out, size_t n)
{
    snprintf(out, n, "%s", path);
    char *s = strrchr(out, '/');
    if (s && s != out) *s = 0;
    else snprintf(out, n, "/");
}

static void mkdir_for(const char *path)
{
    char d[MAXPATH + 64];
    dir_of(path, d, sizeof d);
    mkdir_p(d);
}

static int copy_file(const char *src, const char *dst)
{
    int in = open(src, O_RDONLY | O_CLOEXEC);
    if (in < 0) return -1;
    mkdir_for(dst);
    int out = open(dst, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (out < 0) { close(in); return -1; }
    char buf[8192];
    ssize_t n;
    int rc = 0;
    while ((n = read(in, buf, sizeof buf)) > 0) {
        ssize_t off = 0;
        while (off < n) {
            ssize_t w = write(out, buf + off, (size_t)(n - off));
            if (w <= 0) { rc = -1; break; }
            off += w;
        }
        if (rc) break;
    }
    if (rc == 0 && n < 0) rc = -1;
    close(in);
    close(out);
    return rc;
}

/* 逐字节比较；两边任意一边打不开都算「不同」 */
static int same_file(const char *a, const char *b)
{
    int fa = open(a, O_RDONLY | O_CLOEXEC), fb = open(b, O_RDONLY | O_CLOEXEC);
    if (fa < 0 || fb < 0) { if (fa >= 0) close(fa); if (fb >= 0) close(fb); return 0; }
    char ba[8192], bb[8192];
    int same = 1;
    for (;;) {
        ssize_t na = read(fa, ba, sizeof ba);
        if (na < 0) { same = 0; break; }
        ssize_t got = 0;
        while (got < na) {
            ssize_t r = read(fb, bb + got, (size_t)(na - got));
            if (r <= 0) break;
            got += r;
        }
        if (got != na) { same = 0; break; }
        if (na == 0) break;
        if (memcmp(ba, bb, (size_t)na)) { same = 0; break; }
    }
    close(fa);
    close(fb);
    return same;
}

static void rm_rf(const char *p)
{
    struct stat st;
    if (lstat(p, &st) != 0) return;
    if (!S_ISDIR(st.st_mode)) { unlink(p); return; }
    DIR *d = opendir(p);
    if (d) {
        struct dirent *de;
        char q[MAXPATH + 64];
        while ((de = readdir(d))) {
            if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..")) continue;
            snprintf(q, sizeof q, "%s/%s", p, de->d_name);
            rm_rf(q);
        }
        closedir(d);
    }
    rmdir(p);
}

typedef int (*walk_cb)(const char *path, void *ud);

static void walk_dir(const char *dir, int depth, int maxdepth, walk_cb cb, void *ud)
{
    DIR *d = opendir(dir);
    if (!d) return;
    struct dirent *de;
    char q[MAXPATH + 96];
    while ((de = readdir(d))) {
        if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..")) continue;
        struct stat st;
        snprintf(q, sizeof q, "%s/%s", dir, de->d_name);
        if (lstat(q, &st) != 0) continue;
        if (S_ISDIR(st.st_mode)) {
            if (depth + 1 < maxdepth) walk_dir(q, depth + 1, maxdepth, cb, ud);
        } else if (S_ISREG(st.st_mode)) {
            cb(q, ud);
        }
    }
    closedir(d);
}

/* 把 s 里所有 pat 换成 rep；word_before 为真时要求命中点前一字符是 [A-Za-z_]，
 * 与 sed 的 \([A-Za-z_]\{1,\}="\)true\("\) 等价（属性名首字符受限，末尾必须落在类内）。 */
static char *str_repl(const char *s, const char *pat, const char *rep, int word_before)
{
    size_t n = strlen(s), pl = strlen(pat), rl = strlen(rep);
    size_t cap = n + 64, len = 0;
    char *out = malloc(cap);
    if (!out) return NULL;
    const char *p = s;
    int guard = 0;
    while (*p && guard++ < 4096) {
        const char *hit = strstr(p, pat);
        if (!hit) break;
        if (word_before && (hit == s || !(isalpha((unsigned char)hit[-1]) || hit[-1] == '_'))) {
            size_t seg = (size_t)(hit - p) + 1;
            if (len + seg + 1 > cap) {
                cap = (len + seg + 1) * 2;
                char *t = realloc(out, cap);
                if (!t) { free(out); return NULL; }
                out = t;
            }
            memcpy(out + len, p, seg);
            len += seg;
            p += seg;
            continue;
        }
        size_t seg = (size_t)(hit - p);
        if (len + seg + rl + 1 > cap) {
            cap = (len + seg + rl + 1) * 2;
            char *t = realloc(out, cap);
            if (!t) { free(out); return NULL; }
            out = t;
        }
        memcpy(out + len, p, seg);
        len += seg;
        memcpy(out + len, rep, rl);
        len += rl;
        p = hit + pl;
    }
    size_t rest = strlen(p);
    if (len + rest + 1 > cap) {
        cap = len + rest + 1;
        char *t = realloc(out, cap);
        if (!t) { free(out); return NULL; }
        out = t;
    }
    memcpy(out + len, p, rest);
    len += rest;
    out[len] = 0;
    return out;
}

/* 反复替换到不再变化（一行里可能有多处 true）；失败返回原串 */
static char *str_repl_g(char *s, const char *pat, const char *rep, int word_before)
{
    for (int i = 0; i < 64 && s; i++) {
        char *t = str_repl(s, pat, rep, word_before);
        if (!t) return s;
        if (!strcmp(t, s)) { free(t); return s; }
        free(s);
        s = t;
        if (!strstr(s, pat)) break;
        /* 替换结果还可能含 pat（rep 包含 pat 时会死循环），交给上限 */
        if (strstr(rep, pat)) break;
    }
    return s;
}

/* 扫整份文件取最大 fps；没有 fps 属性返回 -1。小数按数值比较（90.5 > 90）。 */
static double xf_fps_max(const char *src)
{
    FILE *f = fopen(src, "r");
    if (!f) return -1;
    char *line = NULL;
    size_t cap = 0;
    double max = -1;
    while (getline(&line, &cap, f) > 0) {
        char *q = line;
        while ((q = strstr(q, "fps=\""))) {
            char *num = q + 5, *e = num;
            while (*e >= '0' && *e <= '9') e++;
            if (*e == '.' && e[1] >= '0' && e[1] <= '9') {
                e++;
                while (*e >= '0' && *e <= '9') e++;
            }
            if (*e != '"') { q = num; continue; }
            double v = atof(num);
            if (v > max) max = v;
            q = e;
        }
    }
    free(line);
    fclose(f);
    return max;
}

static char *xf_line(char *l, int kind, const char *sn, double fps_tgt)
{
    switch (kind) {
    case XF_HIGHTEMP:
        l = str_repl_g(l, "=\"true\"", "=\"false\"", 1);
        l = str_repl_g(l, ">true<", ">false<", 0);
        return l;
    case XF_CONTROL:
        return str_repl_g(l, "=\"true\"", "=\"false\"", 1);
    case XF_LEGACY:
        if (strchr(l, 'E') || strchr(l, 'e')) l = str_repl_g(l, ">1<", ">0<", 0);
        return l;
    case XF_JSON:
        return str_repl_g(l, "150,450]", "150,550]", 0);
    case XF_FPS: {
        /* 统一写 144：越界值在 ColorOS 里等于「不限制」，系统拿不到该档会保持最高档。
         * 3.2.42 曾改成「文件内最大值 120」，实测反而锁到 60 帧，这里回滚。
         * fps_tgt 参数保留仅为兼容调用点，不再使用。 */
        (void)fps_tgt;
        char tgt[24];
        snprintf(tgt, sizeof tgt, "144");
        size_t tlen = strlen(tgt);
        char *q = l;
        while ((q = strstr(q, "fps=\""))) {
            char *num = q + 5, *e = num;
            while (*e >= '0' && *e <= '9') e++;
            if (*e == '.' && e[1] >= '0' && e[1] <= '9') {
                e++;
                while (*e >= '0' && *e <= '9') e++;
            }
            if (*e != '"') { q = num; continue; }
            size_t pre = (size_t)(num - l), suf = strlen(e);
            char *nl = malloc(pre + tlen + suf + 1);
            if (!nl) return l;
            memcpy(nl, l, pre);
            memcpy(nl + pre, tgt, tlen);
            memcpy(nl + pre + tlen, e, suf + 1);
            free(l);
            l = nl;
            q = l + pre + tlen;
        }
        return l;
    }
    case XF_QEGA: {
        char *q = strstr(l, "SkinTemperatureNode:");
        if (q) {
            char *r = q + strlen("SkinTemperatureNode:");
            while (*r == ' ' || *r == '\t') r++;
            if (!strncmp(r, "xo-therm", 8)) {
                size_t pre = (size_t)(r - l);
                char *nl = malloc(pre + strlen(sn) + strlen(r + 8) + 1);
                if (nl) {
                    memcpy(nl, l, pre);
                    strcpy(nl + pre, sn);
                    strcat(nl, r + 8);
                    free(l);
                    l = nl;
                }
            }
        }
        /* 100001<TAB>hok<TAB>48000<TAB>1200 → 180001 同分隔 hok 55000 2000 */
        if (!strncmp(l, "100001", 6) && (l[6] == ' ' || l[6] == '\t')) {
            char *p = l + 6;
            while (*p == ' ' || *p == '\t') p++;
            if (!strncmp(p, "hok", 3)) {
                char *q2 = p + 3;
                while (*q2 == ' ' || *q2 == '\t') q2++;
                if (!strncmp(q2, "48000", 5)) {
                    char *r2 = q2 + 5;
                    while (*r2 == ' ' || *r2 == '\t') r2++;
                    if (!strncmp(r2, "1200", 4)) {
                        memcpy(l, "180001", 6);
                        memcpy(q2, "55000", 5);
                        memcpy(r2, "2000", 4);
                        /* 55000 比 48000 长 1 位、2000 比 1200 长 1 位，剩余部分右移：
                         * 因为这里只覆盖前 4/5 字节而不增删字符，原有分隔空格会被吃掉，
                         * 但那几位本来就是分隔符，语义（四列）不变。 */
                    }
                }
            }
        }
        /* 0<TAB>adaptive 行里的 50000 提到 55000（只第一处） */
        if (l[0] == '0' && (l[1] == ' ' || l[1] == '\t')) {
            char *p = l + 1;
            while (*p == ' ' || *p == '\t') p++;
            if (!strncmp(p, "adaptive", 8)) {
                char *f = strstr(l, "50000");
                if (f) memcpy(f, "55000", 5);
            }
        }
        return l;
    }
    default:
        return l;
    }
}

static int xf_kind(const char *name)
{
    size_t n = strlen(name);
    if (!strncmp(name, "sys_high_temp_protect_", 22) && n > 4 && !strcmp(name + n - 4, ".xml"))
        return XF_HIGHTEMP;
    if (!strncmp(name, "sys_thermal_control_config", 26) && n > 4 && !strcmp(name + n - 4, ".xml"))
        return XF_CONTROL;
    if (!strcmp(name, "thermallevel_to_fps.xml")) return XF_FPS;
    if (!strcmp(name, "sys_thermal_config.xml")) return XF_LEGACY;
    if (!strcmp(name, "devices_config.json")) return XF_JSON;
    if (!strcmp(name, "QEGA_Config.txt")) return XF_QEGA;
    if (!strncmp(name, "charging_", 9) && n > 4 && !strcmp(name + n - 4, ".txt")) return XF_CURVE;
    return XF_NONE;
}

/* XML 配平：开标签数（排除自闭合）与闭标签数相等 */
static int xml_balanced(const char *path)
{
    FILE *f = fopen(path, "r");
    if (!f) return 1;
    int o = 0, c = 0;
    int ch;
    while ((ch = fgetc(f)) != EOF) {
        if (ch != '<') continue;
        int nx = fgetc(f);
        if (nx == '/') {
            c++;
            while ((ch = fgetc(f)) != EOF && ch != '>') { }
            continue;
        }
        if (isalpha(nx) || nx == '_') {
            int last = nx;
            while ((ch = fgetc(f)) != EOF && ch != '>') last = ch;
            if (last != '/') o++;
            continue;
        }
    }
    fclose(f);
    return o == c;
}

/* 不少 ROM 的温控 XML 带 UTF-8 BOM（EF BB BF），这时首字节是 0xEF 而不是 '<' */
static int xml_lead_ok(const char *path)
{
    unsigned char b[4] = { 0 };
    FILE *f = fopen(path, "r");
    if (!f) return 0;
    size_t n = fread(b, 1, 4, f);
    fclose(f);
    if (n >= 1 && b[0] == '<') return 1;
    if (n >= 4 && b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF && b[3] == '<') return 1;
    return 0;
}

static long count_tags(const char *path)
{
    FILE *f = fopen(path, "r");
    if (!f) return 0;
    long n = 0;
    int ch;
    while ((ch = fgetc(f)) != EOF) {
        if (ch != '<') continue;
        int nx = fgetc(f);
        if (nx == '/') {
            int nn = fgetc(f);
            if (isalpha(nn) || nn == '_') n++;
            continue;
        }
        if (isalpha(nx) || nx == '_') n++;
    }
    fclose(f);
    return n;
}

static long count_braces(const char *path)
{
    FILE *f = fopen(path, "r");
    if (!f) return 0;
    long n = 0;
    int ch;
    while ((ch = fgetc(f)) != EOF)
        if (ch == '{' || ch == '}') n++;
    fclose(f);
    return n;
}

static int verify_xml(const char *src, const char *dst)
{
    struct stat st;
    if (stat(dst, &st) != 0 || st.st_size == 0) {
        log_msg("W", "override", "校验失败(空文件): %s", dst);
        return 1;
    }
    if (!xml_lead_ok(dst)) {
        log_msg("W", "override", "校验失败(非 XML): %s", dst);
        return 1;
    }
    if (!xml_balanced(src)) {
        log_msg("W", "override", "校验失败(原件不配平，拒绝): %s", src);
        return 1;
    }
    if (!xml_balanced(dst)) {
        log_msg("W", "override", "校验失败(产物不配平): %s", dst);
        return 1;
    }
    long a = count_tags(src), b = count_tags(dst);
    if (a != b) {
        log_msg("W", "override", "校验失败(标签数 %ld → %ld): %s", a, b, dst);
        return 1;
    }
    return 0;
}

static int verify_json(const char *src, const char *dst)
{
    struct stat st;
    if (stat(dst, &st) != 0 || st.st_size == 0) return 1;
    long a = count_braces(src), b = count_braces(dst);
    if (a != b) {
        log_msg("W", "override", "校验失败(括号数 %ld → %ld): %s", a, b, dst);
        return 1;
    }
    return 0;
}

/* 温度曲线检测 + 平移。返回 0 已写；2 主动跳过；1 失败 */
static int xf_curve(const char *src, const char *dst, int off)
{
    FILE *f = fopen(src, "r");
    if (!f) return 1;
    char *line = NULL;
    size_t cap = 0;
    ssize_t n;
    long rows = 0, nz = 0, mx = 0, prev = -1;
    int dir = 0, ok = 1;

    while ((n = getline(&line, &cap, f)) > 0) {
        long a, b, c;
        if (sscanf(line, "%ld,%ld,%ld", &a, &b, &c) != 3) continue;
        char *p = line;
        int cols = 1;
        while (*p) {
            if (*p == ',') cols++;
            else if (*p != '\n' && *p != '\r' && (*p < '0' || *p > '9')) { cols = -1; break; }
            p++;
        }
        if (cols != 3) continue;
        rows++;
        if (a > 600) { ok = 0; continue; }
        if (a == 0) continue;
        if (nz > 0) {
            if (a > prev) { if (dir < 0) ok = 0; dir = 1; }
            else if (a < prev) { if (dir > 0) ok = 0; dir = -1; }
        }
        prev = a;
        nz++;
        if (a > mx) mx = a;
    }
    free(line);
    fclose(f);

    if (rows == 0) return 2;
    if (!ok || nz < 2 || mx < 100) return 2;

    f = fopen(src, "r");
    FILE *o = fopen(dst, "w");
    if (!f || !o) { if (f) fclose(f); if (o) fclose(o); return 1; }
    line = NULL;
    cap = 0;
    while ((n = getline(&line, &cap, f)) > 0) {
        long a, b, c;
        if (sscanf(line, "%ld,%ld,%ld", &a, &b, &c) == 3) {
            char *p = line;
            int cols = 1;
            while (*p) {
                if (*p == ',') cols++;
                else if (*p != '\n' && *p != '\r' && (*p < '0' || *p > '9')) { cols = -1; break; }
                p++;
            }
            if (cols == 3) {
                long v = a + off;
                if (v > 600) v = 600;
                char nb[64];
                int m = snprintf(nb, sizeof nb, "%ld,%ld,%ld\n", v, b, c);
                fwrite(nb, 1, (size_t)m, o);
                continue;
            }
        }
        fputs(line, o);
    }
    free(line);
    fclose(f);
    if (fclose(o) != 0) return 1;
    return 0;
}

/* 返回：0 成功；1 真失败；2 主动跳过；3 无差异 */
static int transform_one(const char *src, const char *dst)
{
    if (access(src, R_OK) != 0) return 2;

    const char *name = strrchr(src, '/');
    name = name ? name + 1 : src;
    int kind = xf_kind(name);
    if (kind == XF_NONE) return 1;

    char tmp[MAXPATH + 96];
    snprintf(tmp, sizeof tmp, "%s.sdtmp", dst);
    mkdir_for(tmp);

    int rc = 0;
    if (kind == XF_CURVE) {
        rc = xf_curve(src, tmp, state_int("curve_offset", 120, 0, 300));
    } else {
        FILE *in = fopen(src, "r");
        FILE *out = fopen(tmp, "w");
        if (!in || !out) {
            if (in) fclose(in);
            if (out) fclose(out);
            unlink(tmp);
            return (in ? 2 : 1);
        }
        char sn[16] = "xo-therm";
        if (g_c.batt_spoof > 0) snprintf(sn, sizeof sn, "battery");
        double fps_tgt = -1;
        if (kind == XF_FPS) fps_tgt = xf_fps_max(src);
        char *raw = NULL, *line = NULL;
        size_t cap = 0;
        ssize_t n;
        while ((n = getline(&raw, &cap, in)) > 0) {
            /* xf_line 会就地扩容并 free 旧指针，所以每行都给一份独立副本，
             * getline 的缓冲区始终归自己管 */
            line = strdup(raw);
            if (!line) break;
            line = xf_line(line, kind, sn, fps_tgt);
            fputs(line, out);
            free(line);
        }
        free(raw);
        fclose(in);
        if (fclose(out) != 0) rc = 1;
    }

    if (rc != 0) {
        unlink(tmp);
        if (rc == 2) {
            log_msg("W", "override", "跳过改写(格式不符): %s", src);
            return 2;
        }
        log_msg("E", "override", "改写失败: %s", src);
        return 1;
    }

    if (kind == XF_JSON) {
        if (verify_json(src, tmp)) { unlink(tmp); return 1; }
    } else if (kind == XF_CURVE || kind == XF_QEGA) {
        struct stat st;
        if (stat(tmp, &st) != 0 || st.st_size == 0) { unlink(tmp); return 1; }
    } else {
        if (verify_xml(src, tmp)) { unlink(tmp); return 1; }
    }

    if (same_file(tmp, src)) {
        unlink(tmp);
        log_msg("W", "override", "改写无差异: %s（目标值已是期望值，或格式不匹配）", src);
        return 3;
    }
    if (rename(tmp, dst) != 0) {
        /* 跨分区/目录不可写：退回拷贝 */
        if (copy_file(tmp, dst) != 0) { unlink(tmp); return 1; }
        unlink(tmp);
    }
    return 0;
}

/* ---------------------------------------------------------- 配置运行时辅助 */

/* sd_state_int：读 state.conf 的整数键，缺省/非法用 def，再夹到 [lo,hi] */
static int state_int(const char *k, int def, int lo, int hi)
{
    int v = def;
    FILE *f = fopen(g_state, "r");
    if (f) {
        char b[512];
        size_t kl = strlen(k);
        while (fgets(b, sizeof b, f)) {
            if (!strncmp(b, k, kl) && b[kl] == '=') {
                char *e = NULL;
                long x = strtol(b + kl + 1, &e, 10);
                if (e != b + kl + 1) v = (int)x;
                break;
            }
        }
        fclose(f);
    }
    if (v < lo) v = lo;
    if (v > hi) v = hi;
    return v;
}

static long ovr_count(void)
{
    int n = count_tree(g_overrides);
    return n > 0 ? n : 0;
}

/* 与 sd_fingerprint 同构成：系统版本 + 版本号 + 曲线偏移 + 电池伪装 */
static void cfg_fingerprint(char *out, size_t n)
{
    char id[96] = "", sp[32] = "", vc[16] = "", bs[16] = "off";
    getprop_v("ro.build.display.id", id, sizeof id);
    getprop_v("ro.build.version.security_patch", sp, sizeof sp);
    if (prop_key("versionCode", vc, sizeof vc) != 0 && !vc[0])
        prop_key("versioncode", vc, sizeof vc);
    if (!vc[0]) snprintf(vc, sizeof vc, "0");
    if (g_c.batt_spoof > 0) snprintf(bs, sizeof bs, "%d", g_c.batt_spoof);
    snprintf(out, n, "%s-%s-%s-%d-%s", id, sp, vc,
             state_int("curve_offset", 120, 0, 300), bs);
}

static int ovr_rebuild_guard(void)
{
    char p[MAXPATH + 32];
    snprintf(p, sizeof p, "%s/ovr.try", g_run);
    long last = f_num(p, 0);
    long now = up_ticks();
    if (now - last < 20) return 0;
    char b[32];
    snprintf(b, sizeof b, "%ld\n", now);
    write_str(p, b);
    return 1;
}

/* 产物自检：改写只是文本替换，语义可能被改坏 */
struct selft_ud { int bad_true, bad_lines; };

static int selft_hit(const char *path, void *ud)
{
    struct selft_ud *u = ud;
    const char *name = strrchr(path, '/');
    name = name ? name + 1 : path;

    if (!strncmp(name, "sys_high_temp_protect_", 22)) {
        FILE *f = fopen(path, "r");
        if (!f) return 0;
        char b[1024];
        int n = 0;
        while (fgets(b, sizeof b, f)) {
            const char *p = b;
            while ((p = strstr(p, "=\"true\""))) { n++; p += 7; }
        }
        fclose(f);
        if (n) {
            const char *rel = path + strlen(g_overrides);
            log_msg("W", "override", "自检: %s 仍有 %d 处 true", rel, n);
            u->bad_true += n;
        }
    } else if (!strncmp(name, "charging_", 9)) {
        const char *rel = path + strlen(g_overrides);
        char src[MAXPATH + 96];
        snprintf(src, sizeof src, "%s%s", g_backup, rel);
        if (!f_exists(src)) return 0;
        int a = count_lines(src), b = count_lines(path);
        if (a != b) {
            log_msg("W", "override", "自检: %s 行数 %d → %d", rel, a, b);
            u->bad_lines++;
        }
    }
    return 0;
}

struct build_ud {
    const char *base;
    int ok, skip, same, fail;
};

static int build_hit(const char *path, void *ud)
{
    struct build_ud *u = ud;
    const char *name = strrchr(path, '/');
    name = name ? name + 1 : path;
    if (xf_kind(name) == XF_NONE) return 0;

    const char *rel = path;
    size_t sl = strlen(g_sys);
    if (sl && !strncmp(rel, g_sys, sl)) rel += sl;
    if (*rel != '/') return 0;

    /* 备份是给用户手取的存档，模块不自动回滚 */
    char bk[MAXPATH + 96];
    snprintf(bk, sizeof bk, "%s%s", g_backup, rel);
    if (!f_exists(bk)) {
        mkdir_for(bk);
        if (copy_file(path, bk) != 0)
            log_msg("W", "override", "备份失败: %s", path);
    }

    char dst[MAXPATH + 96];
    snprintf(dst, sizeof dst, "%s%s", g_overrides, rel);
    switch (transform_one(path, dst)) {
    case 0:  u->ok++;   break;
    case 2:  u->skip++; break;
    case 3:  u->same++; break;
    default: u->fail++; break;
    }
    return 0;
}

static int build_overrides(void)
{
    char fp[256];

    if (g_c.overrides_off) {
        log_msg("I", "override", "配置改写已关闭(overrides off)，跳过生成");
        return 0;
    }
    if (!g_overrides[0] || !strcmp(g_overrides, "/") || !strcmp(g_overrides, "/files")) {
        log_msg("E", "override", "覆盖层路径异常(%s)，中止", g_overrides);
        return 1;
    }

    cfg_fingerprint(fp, sizeof fp);
    long fc = ovr_count();

    /* 指纹相同只是「同一份系统配置」，不代表覆盖层还在：模块更新会把 files 整个换掉 */
    if (f_exists(g_built)) {
        char old[256] = "";
        read_line(g_built, old, sizeof old);
        if (!strcmp(old, fp)) {
            if (fc > 0) {
                log_msg("I", "override", "配置已是最新(%s)，沿用 %ld 个文件", fp, fc);
                return 0;
            }
            log_msg("W", "override", "指纹一致但覆盖层是空的（只有目录残骸），重建");
        }
    }

    log_msg("I", "override", "开始生成，指纹=%s", fp);
    rm_rf(g_overrides);
    mkdir_p(g_overrides);
    mkdir_p(g_run);

    for (int i = 0; CFG_DIRS[i]; i++) {
        char base[MAXPATH + 64];
        snprintf(base, sizeof base, "%s%s", g_sys, CFG_DIRS[i]);
        if (!f_exists(base)) continue;

        struct build_ud u;
        memset(&u, 0, sizeof u);
        u.base = CFG_DIRS[i];
        walk_dir(base, 0, 2, build_hit, &u);
        if (u.ok + u.skip + u.same + u.fail > 0)
            log_msg("I", "override", "%s: 改写 %d · 无差异 %d · 跳过 %d · 失败 %d",
                    CFG_DIRS[i], u.ok, u.same, u.skip, u.fail);
    }

    struct selft_ud su;
    memset(&su, 0, sizeof su);
    walk_dir(g_overrides, 0, 32, selft_hit, &su);

    write_str(g_built, fp);

    /* 扫描清单：日志里列出来，才知道这一轮到底看了哪些目录 */
    {
        char list[512] = "";
        for (int i = 0; CFG_DIRS[i]; i++) {
            char base[MAXPATH + 64];
            snprintf(base, sizeof base, "%s%s", g_sys, CFG_DIRS[i]);
            if (!f_exists(base)) continue;
            size_t l = strlen(list);
            snprintf(list + l, sizeof list - l, "%s ", CFG_DIRS[i] + 1);
        }
        log_msg("I", "override", "扫描: %s", list);
    }

    fc = ovr_count();
    if (fc == 0)
        log_msg("W", "override", "生成结果为空：本机没有可改写的配置，或本轮源文件不可读");
    else
        log_msg("I", "override", "生成完成，文件数=%ld", fc);
    return 0;
}

/* ------------------------------------------------------------ 外部命令调用 */

/* fork+exec，超时硬杀；out 非空时收 stdout（最多 outn-1 字节，其余丢弃但不阻塞） */
static int run_cmd(char *const av[], int secs, char *out, size_t outn)
{
    int pfd[2] = { -1, -1 };
    if (out && outn) {
        if (pipe(pfd) != 0) return -1;
    }
    pid_t pid = fork();
    if (pid < 0) {
        if (pfd[0] >= 0) { close(pfd[0]); close(pfd[1]); }
        return -1;
    }
    if (pid == 0) {
        if (pfd[0] >= 0) {
            dup2(pfd[1], 1);
            close(pfd[0]);
            close(pfd[1]);
        } else {
            int fd = open("/dev/null", O_WRONLY);
            if (fd >= 0) { dup2(fd, 1); dup2(fd, 2); close(fd); }
        }
        execv(av[0], av);
        _exit(127);
    }

    if (pfd[0] >= 0) {
        close(pfd[1]);
        size_t o = 0;
        char b[256];
        ssize_t r;
        while ((r = read(pfd[0], b, sizeof b)) > 0) {
            for (ssize_t i = 0; i < r; i++)
                if (o < outn - 1) out[o++] = b[i];
        }
        out[o] = 0;
        close(pfd[0]);
    }

    int st = 0;
    for (int i = 0; i < secs * 20; i++) {
        pid_t w = waitpid(pid, &st, WNOHANG);
        if (w == pid) return WIFEXITED(st) ? WEXITSTATUS(st) : -1;
        if (w < 0) return -1;
        struct timespec ts = { 0, 50 * 1000 * 1000 };
        nanosleep(&ts, NULL);
    }
    kill(pid, SIGKILL);
    waitpid(pid, &st, 0);
    return -2;
}

/* ------------------------------------------------------------- NoMount 通道 */

static char g_nm_path[MAXPATH + 96];
static int g_nm_ok = 0, g_nm_bad = 0;
static char g_nm_why[192];

static int nm_bin(void)
{
    static const char *SUB[] = {
        "/modules/meta-nomount/bin/arm64-v8a/nm",
        "/modules/meta-nomount/bin/arm64/nm",
        "/modules/meta-nomount/bin/nm",
        "/modules/meta-nomount/bin/arm64-v8a/nomount",
        "/modules/meta-nomount/bin/arm64/nomount",
        "/modules/meta-nomount/bin/nomount",
        "/modules/nomount/bin/arm64-v8a/nm",
        "/modules/nomount/bin/arm64/nm",
        "/modules/nomount/bin/nm",
        "/modules/nomount/bin/arm64-v8a/nomount",
        "/modules/nomount/bin/arm64/nomount",
        "/modules/nomount/bin/nomount",
        "/nomount/bin/nm",
        "/nomount/bin/nomount",
        "/ksu/bin/nm",
        "/ap/bin/nm",
        NULL
    };
    char p[MAXPATH + 96];
    for (int i = 0; SUB[i]; i++) {
        snprintf(p, sizeof p, "%s%s", g_adb, SUB[i]);
        if (access(p, X_OK) == 0) {
            snprintf(g_nm_path, sizeof g_nm_path, "%s", p);
            return 0;
        }
    }
    /* PATH 里的同名命令要认一下：`nm` 很可能是 binutils（部分 ROM 自带）。
     * NoMount 的 `nm ver` 打印驱动协议版本并以 0 退出，用它区分。 */
    static const char *CN[] = { "nm", "nomount", NULL };
    for (int i = 0; CN[i]; i++) {
        char cmd[64], got[MAXPATH + 96] = "";
        snprintf(cmd, sizeof cmd, "command -v %s 2>/dev/null", CN[i]);
        if (cmd_capture(cmd, got, sizeof got) != 0) continue;
        got[strcspn(got, "\r\n")] = 0;
        if (!got[0] || access(got, X_OK) != 0) continue;
        char *av[] = { got, "ver", NULL };
        if (run_cmd(av, 5, NULL, 0) == 0) {
            snprintf(g_nm_path, sizeof g_nm_path, "%s", got);
            return 0;
        }
    }
    return -1;
}

static int nm_health(void)
{
    if (nm_bin() != 0) {
        snprintf(g_nm_why, sizeof g_nm_why, "找不到 nm 命令（NoMount 未安装或路径不同）");
        return 0;
    }
    char *av[] = { g_nm_path, "ver", NULL };
    if (run_cmd(av, 5, NULL, 0) != 0) {
        snprintf(g_nm_why, sizeof g_nm_why, "NoMount 无响应（nm ver 超时）");
        return 0;
    }
    return 1;
}

/* sd_nm_reload 的锁：同一时刻只允许一处注入 */
static int nm_reload(void)
{
    char lock[MAXPATH + 32], at[MAXPATH + 40];
    g_nm_ok = 0;
    g_nm_bad = 0;
    g_nm_why[0] = 0;

    if (!nm_health()) return 1;
    if (f_size(g_nm_list) <= 0) {
        snprintf(g_nm_why, sizeof g_nm_why, "nm.list 为空");
        return 1;
    }

    snprintf(lock, sizeof lock, "%s/nm.lock", g_run);
    snprintf(at, sizeof at, "%s/at", lock);
    mkdir_p(g_run);
    if (mkdir(lock, 0755) != 0) {
        long lt = f_num(at, 0);
        if (up_ticks() - lt < 60) {
            snprintf(g_nm_why, sizeof g_nm_why, "另一处正在注入，本轮跳过");
            return 1;
        }
        rm_rf(lock);
        if (mkdir(lock, 0755) != 0) {
            snprintf(g_nm_why, sizeof g_nm_why, "另一处正在注入，本轮跳过");
            return 1;
        }
    }
    {
        char b[32];
        snprintf(b, sizeof b, "%d\n", up_ticks());
        write_str(at, b);
    }

    int ok = 0, bad = 0;
    char firstbad[300] = "";
    FILE *f = fopen(g_nm_list, "r");
    if (f) {
        char rel[MAXPATH + 64];
        while (fgets(rel, sizeof rel, f)) {
            rel[strcspn(rel, "\r\n")] = 0;
            if (!rel[0] || strstr(rel, "..")) continue;
            char dst[MAXPATH + 96];
            snprintf(dst, sizeof dst, "%s/%s", g_nm_root, rel);
            if (!f_exists(dst)) {
                bad++;
                if (!firstbad[0]) snprintf(firstbad, sizeof firstbad, "/%s", rel);
                continue;
            }
            char mrel[MAXPATH + 64], *adv[] = { g_nm_path, "del", mrel, NULL };
            snprintf(mrel, sizeof mrel, "/%s", rel);
            run_cmd(adv, 10, NULL, 0);
            char *aav[] = { g_nm_path, "add", mrel, dst, NULL };
            if (run_cmd(aav, 10, NULL, 0) == 0) {
                ok++;
            } else {
                bad++;
                if (!firstbad[0]) snprintf(firstbad, sizeof firstbad, "/%s", rel);
            }
        }
        fclose(f);
    }
    rm_rf(lock);

    g_nm_ok = ok;
    g_nm_bad = bad;
    if (ok > 0 && bad == 0) return 0;
    if (bad > 0)
        snprintf(g_nm_why, sizeof g_nm_why, "nm add 成功 %d 失败 %d（首个失败 %s）",
                 ok, bad, firstbad[0] ? firstbad : "?");
    else
        snprintf(g_nm_why, sizeof g_nm_why, "nm.list 里没有可注入的文件");
    return 1;
}

/* 把参考文件的 SELinux 上下文贴到 dst 上（ls -Z 那一套换成 getxattr/setxattr） */
static int ctx_copy(const char *ref, const char *dst)
{
    char ctx[256];
    ssize_t n = getxattr(ref, "security.selinux", ctx, sizeof ctx - 1);
    if (n <= 0) return -1;
    ctx[n] = 0;
    return setxattr(dst, "security.selinux", ctx, (size_t)n + 1, 0);
}

static int perm_copy(const char *ref, const char *dst)
{
    struct stat st;
    if (stat(ref, &st) != 0) return -1;
    if (chmod(dst, st.st_mode & 07777) != 0) return -1;
    if (chown(dst, st.st_uid, st.st_gid) != 0) return -1;
    return 0;
}

/* 镜像到 $MODDIR/system；返回 2 没写到、1 无变化、0 有变化 */
static int nm_mirror(void)
{
    if (!f_exists(g_overrides)) return 2;
    mkdir_p(g_run);

    char cur[MAXPATH + 32];
    snprintf(cur, sizeof cur, "%s/nm.cur", g_run);
    FILE *cl = fopen(cur, "w");
    if (!cl) return 2;

    /* 用显式栈遍历，避免在回调里再开文件句柄 */
    char stack[64][MAXPATH];
    int sp = 0;
    snprintf(stack[sp++], MAXPATH, "%s", g_overrides);
    int written = 0;
    while (sp > 0) {
        char dir[MAXPATH];
        snprintf(dir, sizeof dir, "%s", stack[--sp]);
        DIR *d = opendir(dir);
        if (!d) continue;
        struct dirent *de;
        while ((de = readdir(d))) {
            if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..")) continue;
            char q[MAXPATH + 96];
            snprintf(q, sizeof q, "%s/%s", dir, de->d_name);
            struct stat st;
            if (lstat(q, &st) != 0) continue;
            if (S_ISDIR(st.st_mode)) {
                if (sp < 64) snprintf(stack[sp++], MAXPATH, "%s", q);
                continue;
            }
            const char *rel = q + strlen(g_overrides);
            while (*rel == '/') rel++;
            char dst[MAXPATH + 96];
            snprintf(dst, sizeof dst, "%s/%s", g_nm_root, rel);
            mkdir_for(dst);
            /* 已存在时也按内容覆写：保住原有 inode 与已注入的规则 */
            if (copy_file(q, dst) != 0 || !f_exists(dst)) continue;
            char real[MAXPATH + 96];
            snprintf(real, sizeof real, "%s/%s", g_sys, rel);
            if (f_exists(real)) {
                perm_copy(real, dst);
                ctx_copy(real, dst);
            }
            fprintf(cl, "%s\n", rel);
            written++;
        }
        closedir(d);
    }
    fclose(cl);

    if (written == 0) {
        /* 一个覆盖文件都没产出：把上一轮的镜像目录和清单一起清掉 */
        int dirty = 0;
        if (f_exists(g_nm_root)) {
            int n = count_tree(g_nm_root);
            if (n > 0) dirty = 1;
        }
        if (f_size(g_nm_list) > 0) dirty = 1;
        if (dirty) {
            rm_rf(g_nm_root);
            unlink(g_nm_list);
            log_msg("I", "mount", "无覆盖文件，已清空 NoMount 镜像与清单");
        }
        return 2;
    }

    /* 清单里多出来的条目：镜像文件删掉，清单要重写 */
    int miss = 0;
    if (f_size(g_nm_list) > 0) {
        FILE *lf = fopen(g_nm_list, "r");
        if (lf) {
            char rel[MAXPATH + 64];
            while (fgets(rel, sizeof rel, lf)) {
                rel[strcspn(rel, "\r\n")] = 0;
                if (!rel[0] || strstr(rel, "..")) continue;
                int found = 0;
                FILE *cf = fopen(cur, "r");
                if (cf) {
                    char x[MAXPATH + 64];
                    while (fgets(x, sizeof x, cf)) {
                        x[strcspn(x, "\r\n")] = 0;
                        if (!strcmp(x, rel)) { found = 1; break; }
                    }
                    fclose(cf);
                }
                if (!found) {
                    char p[MAXPATH + 96];
                    snprintf(p, sizeof p, "%s/%s", g_nm_root, rel);
                    unlink(p);
                    miss = 1;
                }
            }
            fclose(lf);
        }
    }

    if (miss) {
        copy_file(cur, g_nm_list);
        return 0;
    }
    if (same_file(g_nm_list, cur)) return 1;
    copy_file(cur, g_nm_list);
    return 0;
}

/* 注入规则还在不在（内容没变 ≠ 规则还在） */
static int nm_needs_inject(void)
{
    if (nm_bin() != 0) return 1;
    if (f_size(g_nm_list) <= 0) return 1;
    char rel[MAXPATH + 64] = "";
    read_line(g_nm_list, rel, sizeof rel);
    if (!rel[0] || strstr(rel, "..")) return 1;

    char out[4096] = "";
    char *av[] = { g_nm_path, "ls", NULL };
    if (run_cmd(av, 10, out, sizeof out) != 0) return 1;
    if (!out[0]) return 1;

    char want[MAXPATH + 64];
    snprintf(want, sizeof want, "/%s", rel);
    if (strstr(out, want)) return 0;
    return 1;
}

static void nm_purge(void)
{
    int alive = nm_health();
    if (f_size(g_nm_list) > 0) {
        FILE *f = fopen(g_nm_list, "r");
        if (f) {
            char rel[MAXPATH + 64];
            while (fgets(rel, sizeof rel, f)) {
                rel[strcspn(rel, "\r\n")] = 0;
                if (!rel[0] || strstr(rel, "..")) continue;
                /* 规则活在内核里，删源文件不会让它消失；必须逐条 nm del */
                if (alive) {
                    char mrel[MAXPATH + 64];
                    snprintf(mrel, sizeof mrel, "/%s", rel);
                    char *av[] = { g_nm_path, "del", mrel, NULL };
                    run_cmd(av, 10, NULL, 0);
                }
                char p[MAXPATH + 96];
                snprintf(p, sizeof p, "%s/%s", g_nm_root, rel);
                unlink(p);
            }
            fclose(f);
        }
    }
    unlink(g_nm_list);
    log_msg("I", "mount", "已从 NoMount 撤下覆盖层");
}

/* nm.list 丢了但镜像目录还在：按镜像目录复原清单 */
static int nm_adopt(void)
{
    if (!f_exists(g_nm_root)) return 0;
    if (f_size(g_nm_list) > 0) return 0;

    char cur[MAXPATH + 32];
    snprintf(cur, sizeof cur, "%s/nm.cur", g_run);
    mkdir_p(g_run);
    FILE *o = fopen(cur, "w");
    if (!o) return 0;

    char stack[64][MAXPATH];
    int sp = 0;
    snprintf(stack[sp++], MAXPATH, "%s", g_nm_root);
    int n = 0;
    while (sp > 0) {
        char dir[MAXPATH];
        snprintf(dir, sizeof dir, "%s", stack[--sp]);
        DIR *d = opendir(dir);
        if (!d) continue;
        struct dirent *de;
        while ((de = readdir(d))) {
            if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..")) continue;
            char q[MAXPATH + 96];
            snprintf(q, sizeof q, "%s/%s", dir, de->d_name);
            struct stat st;
            if (lstat(q, &st) != 0) continue;
            if (S_ISDIR(st.st_mode)) {
                if (sp < 64) snprintf(stack[sp++], MAXPATH, "%s", q);
                continue;
            }
            const char *rel = q + strlen(g_nm_root);
            while (*rel == '/') rel++;
            if (!rel[0] || strstr(rel, "..")) continue;
            fprintf(o, "%s\n", rel);
            n++;
        }
        closedir(d);
    }
    fclose(o);
    if (n == 0) return 0;
    if (copy_file(cur, g_nm_list) != 0) return 0;
    g_nm_ok = n;
    log_msg("W", "mount", "nm.list 丢失，已按镜像目录复原 %d 条", n);
    return 1;
}

/* --------------------------------------------------------------- 挂载状态 */

static int mounts_root_ok(void)
{
    if (!f_exists(g_overrides)) return 0;
    FILE *f = fopen("/proc/self/mountinfo", "r");
    if (!f) return 0;
    char line[1600];
    size_t bl = strlen(g_overrides);
    int hit = 0;
    while (fgets(line, sizeof line, f)) {
        /* 1 id 2 parent 3 maj:min 4 root 5 mountpoint */
        char *p = line;
        int col = 1;
        while (*p && col < 4) {
            while (*p && *p != ' ') p++;
            while (*p == ' ') p++;
            col++;
        }
        if (col == 4 && !strncmp(p, g_overrides, bl)) { hit = 1; break; }
    }
    fclose(f);
    return hit;
}

static int mounted_mp(const char *mp)
{
    FILE *f = fopen("/proc/mounts", "r");
    if (!f) return 0;
    char line[1200];
    int hit = 0;
    while (fgets(line, sizeof line, f)) {
        char *sp = strchr(line, ' ');
        if (!sp) continue;
        char *p = sp + 1;
        char *e = strchr(p, ' ');
        if (!e) continue;
        *e = 0;
        if (!strcmp(p, mp)) { hit = 1; break; }
    }
    fclose(f);
    return hit;
}

/* 0=yes 1=partial 2=no */
static int overrides_state(const char **why, int *hit, int *all)
{
    *why = "";
    *hit = 0;
    *all = 0;
    if (g_c.overrides_off) { *why = "配置改写已关闭"; return 2; }

    if (nm_active()) {
        if (f_size(g_nm_list) > 0 && f_exists(g_nm_root)) {
            *all = count_lines(g_nm_list);
            *hit = *all;
            *why = "元模块接管";
            return 0;
        }
        int n = f_exists(g_nm_root) ? count_tree(g_nm_root) : -1;
        *all = n > 0 ? n : 0;
        if (!f_exists(g_nm_root))
            *why = "NoMount 已启用，但镜像目录不存在（覆盖层没生成）";
        else if (*all == 0)
            *why = "NoMount 已启用，镜像目录为空且 nm.list 为空（覆盖层没生成）";
        else
            *why = "NoMount 已启用，镜像有文件但 nm.list 为空（清单丢了）";
        return 2;
    }

    if (f_size(g_mounts) <= 0) { *why = "mounts.list 为空"; return 2; }
    *all = count_lines(g_mounts);

    FILE *f = fopen(g_mounts, "r");
    if (f) {
        char b[MAXPATH + 64];
        while (fgets(b, sizeof b, f)) {
            b[strcspn(b, "\r\n")] = 0;
            if (!b[0]) continue;
            if (mounted_mp(b)) (*hit)++;
        }
        fclose(f);
    }
    if (*all > 0 && *hit >= *all) { *why = "全部挂上"; return 0; }
    if (*hit > 0) { *why = "部分挂载"; return 1; }
    if (mounts_root_ok()) {
        *why = "mounts.list 对不上，但 mountinfo 里有本模块的挂载源";
        *hit = 1;
        return 1;
    }
    *why = "没有本模块的挂载";
    return 2;
}

/* --------------------------------------------------------------- 卸载覆盖层 */

static void umount_module_mounts(void)
{
    FILE *f = fopen("/proc/self/mountinfo", "r");
    if (!f) return;
    char line[1600];
    char mp[1024], root[1024];
    while (fgets(line, sizeof line, f)) {
        /* mountpoint 第 5 列，root 第 4 列 */
        if (sscanf(line, "%*d %*d %*s %1023s %1023s", root, mp) != 2) continue;
        const char *pre[2] = { g_moddir, g_backup };
        for (int i = 0; i < 2; i++) {
            if (!pre[i][0]) continue;
            size_t l = strlen(pre[i]);
            if (!strncmp(root, pre[i], l) && root[l] == '/') {
                umount2(mp, MNT_DETACH);
                break;
            }
        }
    }
    fclose(f);
}

static void umount_overrides(int purge)
{
    umount_module_mounts();

    /* mounts.list 里的 + 覆盖层目录里每一个路径（只卸真的挂着的） */
    char list[256][MAXPATH];
    int n = 0;
    FILE *f = fopen(g_mounts, "r");
    if (f) {
        char b[MAXPATH + 64];
        while (fgets(b, sizeof b, f) && n < 256) {
            b[strcspn(b, "\r\n")] = 0;
            if (!b[0]) continue;
            int dup = 0;
            for (int i = 0; i < n; i++) if (!strcmp(list[i], b)) { dup = 1; break; }
            if (!dup) snprintf(list[n++], MAXPATH, "%s", b);
        }
        fclose(f);
    }
    if (f_exists(g_overrides)) {
        char stack[64][MAXPATH];
        int sp = 0;
        snprintf(stack[sp++], MAXPATH, "%s", g_overrides);
        while (sp > 0) {
            char dir[MAXPATH];
            snprintf(dir, sizeof dir, "%s", stack[--sp]);
            DIR *d = opendir(dir);
            if (!d) continue;
            struct dirent *de;
            while ((de = readdir(d))) {
                if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..")) continue;
                char q[MAXPATH + 96];
                snprintf(q, sizeof q, "%s/%s", dir, de->d_name);
                struct stat st;
                if (lstat(q, &st) != 0) continue;
                if (S_ISDIR(st.st_mode)) {
                    if (sp < 64) snprintf(stack[sp++], MAXPATH, "%s", q);
                    continue;
                }
                const char *rel = q + strlen(g_overrides);
                while (*rel == '/') rel++;
                char dst[MAXPATH + 160];
                snprintf(dst, sizeof dst, "%s/%s", g_sys, rel);
                if (mounted_mp(dst) && n < 256) {
                    int dup = 0;
                    for (int i = 0; i < n; i++) if (!strcmp(list[i], dst)) { dup = 1; break; }
                    if (!dup) snprintf(list[n++], MAXPATH, "%s", dst);
                }
            }
            closedir(d);
        }
    }

    for (int i = 0; i < n; i++) {
        if (!mounted_mp(list[i])) continue;
        if (umount2(list[i], MNT_DETACH) != 0)
            umount2(list[i], 0);
    }

    /* 复检：还挂着的写回清单，等下次重试 */
    char left[4096] = "";
    int ln = 0;
    for (int i = 0; i < n; i++) {
        if (!mounted_mp(list[i])) continue;
        if (!ln) unlink(g_mounts);
        FILE *o = fopen(g_mounts, "a");
        if (o) { fprintf(o, "%s\n", list[i]); fclose(o); }
        size_t l = strlen(left);
        snprintf(left + l, sizeof left - l, "%s ", list[i]);
        ln++;
    }
    if (ln) {
        log_msg("W", "mount", "%d 条未卸净（%s），清单已保留待下次重试", ln, left);
    } else {
        unlink(g_mounts);
        if (!nm_active()) log_msg("I", "mount", "配置覆盖已全部卸载");
    }

    if (purge) nm_purge();
}

/* --------------------------------------------------------------- 挂载 */

static int mount_overrides(void)
{
    if (g_c.overrides_off) {
        umount_overrides(0);
        log_msg("I", "mount", "配置改写已关闭(overrides off)，不挂载");
        return 0;
    }
    if (!f_exists(g_overrides)) return 1;

    long total = ovr_count();

    /* 产物为空时以前会一路落到 bind 分支，打一条「累计 0/0 条」——看起来像挂载成功 */
    if (total == 0) {
        unlink(g_mounts);
        if (f_exists(g_built) || f_size(g_nm_list) > 0 || f_exists(g_nm_root)) {
            if (ovr_rebuild_guard()) {
                log_msg("W", "mount", "覆盖层产物为 0（%s 为空），重建覆盖层", g_overrides);
                build_overrides();
                total = ovr_count();
            }
        }
        if (total == 0) {
            if (nm_adopt()) {
                if (nm_reload() == 0)
                    log_msg("I", "mount", "覆盖层为空，沿用 NoMount 现有镜像 %d 个文件", g_nm_ok);
                else
                    log_msg("W", "mount", "沿用 NoMount 镜像失败（%s）", g_nm_why);
                return 0;
            }
            log_msg("W", "mount", "没有可覆盖的配置（源文件缺失或本机无对应配置），温度伪装不受影响");
            return 0;
        }
        log_msg("I", "mount", "覆盖层已重建，产物 %ld 个", total);
    }

    if (nm_active()) {
        int r = nm_mirror();
        if (r == 1) {
            unlink(g_mounts);
            if (nm_needs_inject()) {
                if (nm_reload() == 0)
                    log_msg("I", "mount", "NoMount 规则缺失，已补注入 %d 个文件，无挂载", g_nm_ok);
                else
                    log_msg("W", "mount", "NoMount 规则缺失且注入失败（%s）：面板能开就点一次「热加载」，面板卡住就重启手机", g_nm_why);
            } else {
                log_msg("I", "mount", "已交给 NoMount（内容原地更新，无挂载）");
            }
            return 0;
        }
        if (r == 0) {
            unlink(g_mounts);
            if (nm_reload() == 0)
                log_msg("I", "mount", "已交给 NoMount 注入，%d 个文件，无挂载", g_nm_ok);
            else
                log_msg("W", "mount", "NoMount 注入失败（%s）：面板能开就点一次「热加载」，面板卡住就重启手机", g_nm_why);
            return 0;
        }
        if (total > 0) log_msg("W", "mount", "NoMount 镜像写入失败，退回 bind mount");
    }

    if (mm_dir()) {
        const char *mn = mm_name();
        int r = nm_mirror();
        if (r == 2) {
            if (total > 0) log_msg("W", "mount", "%s 镜像写入失败，退回 bind mount", mn);
        } else {
            unlink(g_mounts);
            log_msg("I", "mount", "已交给 %s，system/ 下 %d 个文件，开机挂载",
                    mn, count_lines(g_nm_list));
            return 0;
        }
    }

    umount_overrides(0);
    char chgfail[MAXPATH + 32];
    snprintf(chgfail, sizeof chgfail, "%s/chcon.fail", g_run);
    unlink(chgfail);

    int nchg = 0, nmount = 0;
    char stack[64][MAXPATH];
    int sp = 0;
    snprintf(stack[sp++], MAXPATH, "%s", g_overrides);
    while (sp > 0) {
        char dir[MAXPATH];
        snprintf(dir, sizeof dir, "%s", stack[--sp]);
        DIR *d = opendir(dir);
        if (!d) continue;
        struct dirent *de;
        while ((de = readdir(d))) {
            if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..")) continue;
            char q[MAXPATH + 96];
            snprintf(q, sizeof q, "%s/%s", dir, de->d_name);
            struct stat st;
            if (lstat(q, &st) != 0) continue;
            if (S_ISDIR(st.st_mode)) {
                if (sp < 64) snprintf(stack[sp++], MAXPATH, "%s", q);
                continue;
            }
            const char *rel = q + strlen(g_overrides);
            while (*rel == '/') rel++;
            char dst[MAXPATH + 160];
            snprintf(dst, sizeof dst, "%s/%s", g_sys, rel);
            if (!f_exists(dst)) continue;
            perm_copy(dst, q);
            if (ctx_copy(dst, q) != 0) {
                nchg++;
                FILE *cf = fopen(chgfail, "a");
                if (cf) { fprintf(cf, "%s\n", dst); fclose(cf); }
            }
            umount2(dst, MNT_DETACH);
            if (mount(q, dst, NULL, MS_BIND, NULL) == 0) {
                nmount++;
                FILE *o = fopen(g_mounts, "a");
                if (o) { fprintf(o, "%s\n", dst); fclose(o); }
            } else {
                log_msg("E", "mount", "挂载失败: %s", dst);
            }
        }
        closedir(d);
    }

    int nu = count_uniq(g_mounts);
    if (nchg > 0)
        log_msg("W", "mount", "%d/%ld 个文件 chcon 失败（清单: %s）", nchg, total, chgfail);
    log_msg("I", "mount", "配置覆盖已挂载，累计 %d/%ld 条", nu, total);
    (void)nmount;
    return 0;
}

/* 开机阶段没挂上时自动补一次，不必让用户去面板点「重挂」 */
static void mount_watch(void)
{
    if (g_c.overrides_off) return;

    /* 安全模式是 post-fs-data 的结论（连续开机没跑完，主动跳过挂载） */
    char pf[MAXPATH + 32];
    snprintf(pf, sizeof pf, "%s/phase.pfs", g_data);
    FILE *f = fopen(pf, "r");
    if (f) {
        char b[256];
        while (fgets(b, sizeof b, f)) {
            if (strstr(b, "step=safe-mode")) { fclose(f); return; }
        }
        fclose(f);
    }

    char hold[MAXPATH + 32], stf[MAXPATH + 32];
    snprintf(hold, sizeof hold, "%s/mw.hold", g_run);
    if (f_exists(hold)) return;

    const char *why = "";
    int hit = 0, all = 0;
    if (overrides_state(&why, &hit, &all) == 0) {
        unlink(hold);
        snprintf(stf, sizeof stf, "%s/mw.state", g_run);
        unlink(stf);
        return;
    }

    if (!f_exists(g_built) && f_size(g_nm_list) <= 0 && !f_exists(g_nm_root) &&
        f_size(g_mounts) <= 0)
        return;

    snprintf(stf, sizeof stf, "%s/mw.state", g_run);
    long last = 0, n = 0;
    f = fopen(stf, "r");
    if (f) {
        if (fscanf(f, "%ld %ld", &last, &n) != 2) { last = 0; n = 0; }
        fclose(f);
    }
    long now = up_ticks();
    long gap;
    switch (n) {
    case 0: gap = 60; break;
    case 1: gap = 180; break;
    case 2: gap = 600; break;
    default: return;
    }
    if (now - last < gap) return;

    if (nm_active() && !nm_health()) {
        /* 开机早期 NoMount 的 daemon 可能还没起来，一次不应答不能判死 */
        if (now < 180) {
            log_msg("I", "mount", "NoMount 尚未就绪（%s），稍后重试", g_nm_why);
            return;
        }
        write_str(hold, "1\n");
        log_msg("W", "mount", "NoMount 无响应（%s），已暂停自动补挂（本次开机不再重试）", g_nm_why);
        return;
    }

    n++;
    {
        char b[64];
        snprintf(b, sizeof b, "%ld %ld\n", now, n);
        write_str(stf, b);
    }
    mount_overrides();
    if (overrides_state(&why, &hit, &all) == 0) {
        unlink(stf);
        unlink(hold);
        log_msg("I", "mount", "覆盖层已自动补挂（第 %ld 次尝试）", n);
        sync_desc();
    } else {
        log_msg("W", "mount", "覆盖层仍未生效（%s），第 %ld 次尝试", why, n);
    }
}

/* ------------------------------------------------------------ 覆盖层 applet */

static int app_cfg(void)
{
    printf("生成目录  %s（%ld 个文件）\n", g_overrides, ovr_count());
    printf("镜像目录  %s（%s）\n", g_nm_root, f_exists(g_nm_root) ? "存在" : "不存在");
    printf("清单      nm.list %d 条 · mounts.list %d 条\n",
           count_lines(g_nm_list), count_uniq(g_mounts));
    if (f_exists(g_built)) {
        char b[256] = "";
        read_line(g_built, b, sizeof b);
        printf("指纹      %s\n", b[0] ? b : "空");
    } else {
        printf("指纹      未生成\n");
    }

    const char *why = "";
    int hit = 0, all = 0;
    int st = overrides_state(&why, &hit, &all);
    const char *name = st == 0 ? "全部生效" : st == 1 ? "部分生效" : "未生效";
    printf("状态      %s（%s", name, why);
    if (all > 0) printf("，%d/%d", hit, all);
    printf("）\n");

    if (nm_active()) {
        if (nm_bin() == 0)
            printf("NoMount   %s（%s）\n", g_nm_path, nm_health() ? "应答正常" : "无响应");
        else
            printf("NoMount   在位，但找不到 nm 命令\n");
    } else if (mm_dir()) {
        printf("元模块    %s\n", mm_name());
    } else {
        printf("元模块    没有（走 bind mount）\n");
    }
    printf("备份      %s\n", g_backup);
    return 0;
}

static int app_mount_cmd(void)
{
    mount_overrides();
    const char *why = "";
    int hit = 0, all = 0;
    int st = overrides_state(&why, &hit, &all);
    printf("%s（%s）\n", st == 0 ? "已生效" : st == 1 ? "部分生效" : "未生效", why);
    return st == 0 ? 0 : 1;
}

static int app_umount_cmd(void)
{
    umount_overrides(1);
    printf("已卸载并撤下注入\n");
    return 0;
}

static int app_rebuild_cmd(void)
{
    umount_overrides(0);
    build_overrides();
    mount_overrides();
    const char *why = "";
    int hit = 0, all = 0;
    int st = overrides_state(&why, &hit, &all);
    printf("%s（%s，产物 %ld 个）\n",
           st == 0 ? "已生效" : st == 1 ? "部分生效" : "未生效", why, ovr_count());
    return st == 0 ? 0 : 1;
}

static int app_ovr(int argc, char **argv)
{
    const char *v = argc > 2 ? argv[2] : "";
    if (!strcmp(v, "on") || !strcmp(v, "1")) {
        state_set("overrides_off", "0");
        state_set("overrides_manual", "1");
        g_c.overrides_off = 0;
        build_overrides();
        mount_overrides();
        printf("配置改写 -> 开启（已重新生成并挂载）\n");
        return 0;
    }
    if (!strcmp(v, "off") || !strcmp(v, "0")) {
        state_set("overrides_off", "1");
        state_set("overrides_manual", "1");
        g_c.overrides_off = 1;
        umount_overrides(0);
        printf("配置改写 -> 关闭（覆盖层已卸下，温度伪装照常）\n");
        return 0;
    }
    printf("用法: ovr on|off\n");
    return 1;
}

static int ovp_warn_mv(void)
{
    int v = g_c.ovp_mv;
    if (v < 4300 || v > 4650) v = OVP_WARN_DEF;
    return v;
}

static int app_ovp(int argc, char **argv)
{
    const char *v = argc > 2 ? argv[2] : "";
    char *e = NULL;
    long n;

    if (!*v || !strcmp(v, "on") || !strcmp(v, "1")) {
        state_set("ovp_guard", "1");
        g_c.ovp_guard = 1;
        unlink(g_ovp_hold);
        printf("电压红线 -> 开启（%dmV 连两拍 / 4610mV 单拍）\n", ovp_warn_mv());
        return 0;
    }
    if (!strcmp(v, "off") || !strcmp(v, "0")) {
        state_set("ovp_guard", "0");
        g_c.ovp_guard = 0;
        unlink(g_ovp_hold);
        printf("电压红线 -> 关闭\n");
        return 0;
    }
    n = strtol(v, &e, 10);
    if (e == v || *e || n < 4300 || n > 4650) {
        printf("用法: ovp on|off|4300-4650\n");
        return 1;
    }
    state_set("ovp_guard", "1");
    g_c.ovp_guard = 1;
    state_set("ovp_mv", v);
    g_c.ovp_mv = (int)n;
    printf("电压红线 -> %ldmV 连两拍（硬线固定 4610mV）\n", n);
    return 0;
}

/* ======================================================= 设置类 applet */
/* 对位 sd_set_temp / sd_set_scope / sd_set_batt / sd_set_pscale 等。
 * 输出与 shell 版逐字一致，WebUI 只看第一行，多行是给人看的提醒。 */

static void ensure_daemon(void)
{
    const char *nd = getenv("SD_NO_DAEMON");
    if (nd && *nd) return;
    if (daemon_pid() > 0) { daemon_kick(); return; }

    pid_t p = fork();
    if (p < 0) return;
    if (p == 0) {
        /* 命令行上下文没有终端：把三个标准流都接到 /dev/null，
         * 否则守护的日志会混进命令输出，WebUI 解析 json 会失败。 */
        int fd = open("/dev/null", O_RDWR);
        if (fd >= 0) { dup2(fd, 0); dup2(fd, 1); dup2(fd, 2); if (fd > 2) close(fd); }
        execl("/proc/self/exe", "qcmon", (char *)NULL);
        _exit(127);
    }
}

static void daemon_stop(void)
{
    long pid = daemon_pid();
    if (pid > 0) {
        kill((pid_t)pid, SIGTERM);
        for (int i = 0; i < 30 && pid_alive(pid); i++) usleep(100000);
        if (pid_alive(pid)) kill((pid_t)pid, SIGKILL);
    }
    char p[MAXPATH + 32];
    snprintf(p, sizeof p, "%s/daemon.lock", g_run);
    rm_rf(p);
    snprintf(p, sizeof p, "%s/daemon.pid", g_run);
    unlink(p);
    snprintf(p, sizeof p, "%s/launch.pid", g_run);
    unlink(p);
}

static int set_temp(const char *mode, const char *ts)
{
    int t;
    if (ts && *ts) {
        char *e = NULL;
        long v = strtol(ts, &e, 10);
        t = (e && *e == 0) ? (int)v : 30;
    } else {
        t = g_c.shell_temp >= 20 ? g_c.shell_temp : 30;
    }
    if (t < 20 || t > 33) {
        printf("壳温需在 20~33℃ 之间，已改用 30℃\n");
        t = 30;
    }

    if (!strcmp(mode, "off")) {
        shell_emul(0);
        state_set("temp_mode", "off");
        state_set("off_manual", "1");
        conf_load();
        log_msg("I", "cmd", "温度模式 → off");
        printf("温度模式 -> off\n");
    } else if (!strcmp(mode, "static")) {
        char b[8];
        snprintf(b, sizeof b, "%d", t);
        state_set("shell_temp", b);
        if (ts && *ts) state_set("shell_temp_manual", "1");
        state_set("temp_mode", "static");
        state_set("off_manual", "0");
        conf_load();
        shell_emul_reset();
        shell_emul(t);
        log_msg("I", "cmd", "温度模式 → static %d℃", t);
        printf("温度模式 -> static %d℃\n", t);
    } else if (!strcmp(mode, "charge")) {
        state_set("temp_mode", "charge");
        state_set("off_manual", "0");
        conf_load();
        char st[24] = "";
        batt_status(st, sizeof st);
        if (!strcmp(st, "Charging") || !strcmp(st, "Full")) shell_emul(t);
        else shell_emul(0);
        log_msg("I", "cmd", "温度模式 → charge");
        printf("温度模式 -> charge（插电即写，不设电量阈值）\n");
    } else {
        printf("未知模式: %s（可选 off|static|charge）\n", mode);
        return 1;
    }
    ensure_daemon();
    return 0;
}

static int set_scope(int scope, const char *v)
{
    const char *label = scope == SC_CORE ? "核心" : "非核心";
    const char *key = scope == SC_CORE ? "core_temp" : "noncore_temp";
    if (!v || !*v) v = "off";

    if (!strcmp(v, "off") || !strcmp(v, "0")) {
        spoof_clear_scope(scope);
        state_set(key, "off");
        conf_load();
        unlink(g_spoof_flag);
        log_msg("I", "cmd", "%s 伪装 → off", label);
        printf("%s 伪装 -> 关闭\n", label);
        return 0;
    }

    char *e = NULL;
    long t = strtol(v, &e, 10);
    if (!e || *e || t < 20 || t > 100) {
        printf("温度需为 20~100 的整数，收到: %s\n", v);
        return 1;
    }
    /* 先落盘：命令上下文读不到温区时，守护起来后要靠 state 恢复 */
    state_set(key, v);
    conf_load();

    if (spoof_apply(scope, (int)t, 0) == 0) {
        unlink(g_spoof_flag);
        log_msg("I", "cmd", "%s 伪装 → %ld℃", label, t);
        printf("%s 伪装 -> %ld℃\n", label, t);
        if (scope == SC_CORE)
            printf("  提醒：核心温区写得越高，整机越早降频；充电功率可能被一起压。\n");
        return 0;
    }

    if (g_zn == 0) {
        write_str(g_spoof_flag, "1\n");
        log_msg("I", "cmd", "%s 伪装 → %ld℃（待守护应用，本通道读不到温度节点）", label, t);
        printf("%s 伪装 -> %ld℃（当前通道读不到温度节点，已交给守护应用）\n", label, t);
        return 0;
    }
    int zn = g_zn;
    printf("全表判定: qcmon zones\n");
    printf("%s 伪装失败：本机 %d 个温区里没有该类型，或内核禁止 bind mount\n", label, zn);
    return 1;
}

/* batt_spoof 在覆盖层指纹里（决定 SkinTemperatureNode 指向谁），
 * 只改 state 不重建的话要等下次开机配置才跟着变。 */
static void rebuild_after_batt(void)
{
    if (g_c.overrides_off) return;
    umount_overrides(0);
    unlink(g_built);
    build_overrides();
    mount_overrides();
}

static int set_batt(const char *v)
{
    if (!v || !*v) v = "off";

    if (!strcmp(v, "off") || !strcmp(v, "0")) {
        state_set("batt_spoof", "off");
        conf_load();
        batt_sp_off();
        rebuild_after_batt();
        log_msg("I", "cmd", "电池 NTC 伪装 → 关闭");
        printf("电池 NTC 伪装 -> 关闭（电池温度恢复真实）\n");
        return 0;
    }

    char *e = NULL;
    long t = strtol(v, &e, 10);
    if (!e || *e) { printf("用法: batt off|20-45\n"); return 1; }
    if (t < 20 || t > 45) {
        printf("电池伪装只能设 20-45℃（超出范围拒绝写入）\n");
        return 1;
    }

    int real = batt_temp_ps();
    state_set("batt_spoof", v);
    conf_load();
    if (spoof_apply(SC_BATT, (int)t, 0) == 0) {
        log_msg("I", "cmd", "电池 NTC 伪装 → %ld℃（真实 %d℃）", t, real);
        if (real > -100) printf("电池 NTC 伪装 -> %ld℃（真实 %d℃；不按温度撤销）\n", t, real);
        else             printf("电池 NTC 伪装 -> %ld℃（不按温度撤销）\n", t);
        printf("  注意：系统读到的电池温度被钉在 %ld℃，与真实温度不一致；\n", t);
        printf("        按温区判档的策略会据此重新算电流，功率可能跟着抖。\n");
        rebuild_after_batt();
        return 0;
    }
    printf("电池伪装写入失败：本机电池温区没有可挂载的 temp 节点\n");
    state_set("batt_spoof", "off");
    conf_load();
    return 1;
}

static int set_pscale(const char *v)
{
    char *e = NULL;
    long t = v ? strtol(v, &e, 10) : 0;
    if (!v || !e || *e || t < 50 || t > 200) {
        printf("校准值需为 50~200 的整数\n");
        return 1;
    }
    state_set("power_scale", v);
    conf_load();
    log_msg("I", "cmd", "电流校准 → %ld%%", t);
    printf("电流校准 -> %ld%%（100 为原始读数）\n", t);
    return 0;
}

static int set_base(const char *v)
{
    char *e = NULL;
    long t = v ? strtol(v, &e, 10) : 0;
    if (!v || !e || *e || t < 20 || t > 33) {
        printf("伪装温度需为 20~33 的整数\n");
        return 1;
    }
    char b[8];
    snprintf(b, sizeof b, "%ld", t);
    state_set("shell_temp", b);
    /* 手改标记：升级迁移只改「从没被用户动过」的值 */
    state_set("shell_temp_manual", "1");
    conf_load();
    printf("伪装温度 -> %ld℃\n", t);
    return 0;
}

static int set_unlock(const char *v)
{
    if (!v || !*v) v = "on";
    if (!strcmp(v, "on") || !strcmp(v, "1")) {
        state_set("chg_unlock", "1");
        conf_load();
        unlock_tick();
        printf("阶梯解锁 -> 开启（写 0 解除 HAL 限流；不按温度撤销）\n");
        printf("原值备份在 %s；unlock off 还原\n", g_unlock_orig);
        return 0;
    }
    if (!strcmp(v, "off") || !strcmp(v, "0")) {
        state_set("chg_unlock", "0");
        conf_load();
        unlock_restore();
        printf("阶梯解锁 -> 关闭（已还原原值）\n");
        return 0;
    }
    printf("用法: unlock on|off\n");
    return 1;
}

static int set_cool(const char *v)
{
    if (!v || !*v) v = "on";
    if (!strcmp(v, "on") || !strcmp(v, "1")) {
        state_set("cool_unlock", "1");
        conf_load();
        unlink(g_cool_bad);
        printf("降流解锁 -> 开启（cool_down>0 时写 0，20 秒复查，没效果自动回退）\n");
        printf("原值备份在 %s；cool off 还原\n", g_cool_orig);
        return 0;
    }
    if (!strcmp(v, "off") || !strcmp(v, "0")) {
        state_set("cool_unlock", "0");
        conf_load();
        cool_restore();
        printf("降流解锁 -> 关闭（已还原原值）\n");
        return 0;
    }
    printf("用法: cool on|off\n");
    return 1;
}

static int set_cells(const char *v)
{
    if (!v || !*v) v = "auto";
    if (strcmp(v, "auto") && strcmp(v, "1") && strcmp(v, "2")) {
        printf("用法: cells auto|1|2\n");
        return 1;
    }
    state_set("cells_mode", v);
    conf_load();
    printf("电芯数: %s（auto=按 bcc_parms 自动判断）\n", v);
    return 0;
}

static int set_level(const char *v)
{
    if (!v || !*v) v = "on";
    if (!strcmp(v, "off") || !strcmp(v, "0")) {
        state_set("log_level", "0");
        conf_load();
        printf("诊断日志 -> 关闭\n");
        return 0;
    }
    if (!strcmp(v, "on") || !strcmp(v, "1") || !strcmp(v, "2")) {
        state_set("log_level", "2");
        conf_load();
        printf("诊断日志 -> 开启（详细）\n");
        return 0;
    }
    printf("用法: level on|off\n");
    return 1;
}

/* ---------------- 刷新率 ---------------- */

static void hz_apply_settings(int v)
{
    char c[256];
    snprintf(c, sizeof c, "settings put system peak_refresh_rate %d 2>/dev/null", v);
    if (system(c) < 0) { /* settings 不存在 */ }
    snprintf(c, sizeof c, "settings put system min_refresh_rate %d 2>/dev/null", v);
    if (system(c) < 0) { /* settings 不存在 */ }
}

/* 系统会在开机/切换省电模式时把 peak/min 重置回默认值，只写一次不够。
 * 与 shell 的 sd_hz_boot 对齐：目标没变就不动，变了补写并留痕。 */
static void hz_boot(void)
{
    if (!g_c.hz[0] || !strcmp(g_c.hz, "off")) return;
    char *e = NULL;
    long want = strtol(g_c.hz, &e, 10);
    if (e == g_c.hz || *e || want < 60 || want > 185) return;

    char cur[64] = "";
    if (cmd_capture("settings get system peak_refresh_rate 2>/dev/null", cur, sizeof cur) < 0)
        return;
    char *q = cur;
    while (*q == ' ' || *q == '\n' || *q == '\r') q++;
    if (atoi(q) == (int)want) {
        if (g_c.hz_hard) hz_mcfr_on();
        return;
    }
    hz_apply_settings((int)want);
    if (g_c.hz_hard) hz_mcfr_on();
    log_msg("I", "boot", "刷新率被系统重置，已补写 %ldHz", want);
}

static void hz_clear_settings(void)
{
    if (system("settings delete system peak_refresh_rate 2>/dev/null") < 0) { }
    if (system("settings delete system min_refresh_rate 2>/dev/null") < 0) { }
}

static int set_hz(const char *v, const char *mode)
{
    int hard = (mode && !strcmp(mode, "hard"));
    if (!v || !*v) v = "off";

    if (!strcmp(v, "off")) {
        state_set("hz", "off");
        state_set("hz_hard", "0");
        conf_load();
        hz_clear_settings();
        if (system("settings delete secure match_content_frame_rate 2>/dev/null") < 0) { }
        if (system("cmd display set-match-content-frame-rate-policy 2 >/dev/null 2>&1") < 0) { }
        printf("刷新率 -> 交回系统\n");
        return 0;
    }

    char *e = NULL;
    long t = strtol(v, &e, 10);
    if (!e || *e || t < 60 || t > 185) {
        printf("刷新率需为 60~185 的整数，或 off\n");
        return 1;
    }
    state_set("hz", v);
    state_set("hz_hard", hard ? "1" : "0");
    conf_load();
    hz_apply_settings((int)t);
    if (hard) hz_mcfr_on();

    int peak = -1, mn = -1;
    hz_read_pair(&peak, &mn);
    if (peak == (int)t) {
        printf("刷新率 -> %ldHz%s\n", t, hard ? "（锁定，定时补写）" : "");
        return 0;
    }
    state_set("hz_hard", "0");
    conf_load();
    printf("写入失败：系统拒绝修改刷新率（可能不支持该档位）\n");
    return 1;
}

static int set_hzguard(const char *v)
{
    if (!v || !*v) v = "on";
    if (!strcmp(v, "on") || !strcmp(v, "hard") || !strcmp(v, "1")) {
        int w = hz_want();
        if (!w) { printf("先选一个刷新率档位\n"); return 1; }
        state_set("hz_hard", "1");
        conf_load();
        hz_apply_settings(w);
        hz_mcfr_on();
        int peak = -1, mn = -1;
        hz_read_pair(&peak, &mn);
        if (peak != w) {
            state_set("hz_hard", "0");
            conf_load();
            printf("写入失败：系统拒绝修改刷新率\n");
            return 1;
        }
        printf("强制锁定已开启（%dHz）\n", w);
        return 0;
    }
    if (!strcmp(v, "off") || !strcmp(v, "soft") || !strcmp(v, "0")) {
        state_set("hz_hard", "0");
        conf_load();
        if (system("settings put secure match_content_frame_rate 2 2>/dev/null") < 0) { }
        if (system("cmd display set-match-content-frame-rate-policy 2 >/dev/null 2>&1") < 0) { }
        printf("强制锁定已关闭，交回系统策略\n");
        return 0;
    }
    printf("用法: hzguard on|off\n");
    return 1;
}

/* ---------------- 生命周期 ---------------- */

static int app_restart(void)
{
    daemon_stop();
    ensure_daemon();
    if (daemon_pid() > 0) { printf("守护已重启\n"); return 0; }
    /* 守护要 1~2 秒才把 pid 写下来，别急着判失败 */
    for (int i = 0; i < 20 && daemon_pid() <= 0; i++) usleep(100000);
    if (daemon_pid() > 0) { printf("守护已重启\n"); return 0; }
    sync_desc();
    printf("守护启动失败（残留锁已清）。再执行一次 restart；仍失败用 qcmon log e 20 查看原因\n");
    return 1;
}

static int app_reboot_safe(void)
{
    char p[MAXPATH + 32];
    snprintf(p, sizeof p, "%s/boot.count", g_data);
    write_str(p, "0\n");
    snprintf(p, sizeof p, "%s/mw.hold", g_run); unlink(p);
    snprintf(p, sizeof p, "%s/mw.state", g_run); unlink(p);
    snprintf(p, sizeof p, "%s/phase.pfs", g_data);

    long sz = f_size(p);
    if (sz > 0 && sz < 4096) {
        char *b = malloc((size_t)sz + 1);
        if (b) {
            FILE *f = fopen(p, "r");
            size_t r = f ? fread(b, 1, (size_t)sz, f) : 0;
            if (f) fclose(f);
            b[r] = 0;
            char *hit = strstr(b, "step=safe-mode");
            if (hit) {
                memcpy(hit, "step=done       ", 16);
                write_str(p, b);
            }
            free(b);
        }
    }

    umount_overrides(0);
    build_overrides();
    mount_overrides();
    log_msg("I", "cmd", "已退出安全模式并重新挂载");
    printf("已退出安全模式并重新挂载\n");
    return 0;
}

static int app_reset(void)
{
    daemon_stop();
    spoof_clear();
    shell_emul(0);
    umount_overrides(1);
    char p[MAXPATH + 32];
    snprintf(p, sizeof p, "%s/boot.count", g_data);
    write_str(p, "0\n");
    unlink(g_state);
    log_msg("I", "cmd", "已恢复初始状态");
    printf("已恢复初始状态，建议重启\n");
    return 0;
}

static int app_snap(void)
{
    zones_scan();
    screen_tick();
    screen_tick();
    char st[24] = "";
    batt_status(st, sizeof st);
    int chg = !strcmp(st, "Charging") || !strcmp(st, "Full");
    chg_snapshot(chg);
    char line[384];
    chg_line(line, sizeof line, NULL, 0);
    printf("已写入日志：%s\n", line);
    return 0;
}

/* ------------------------------------------------------------- 面板数据 */

static const char *module_state(const char **why)
{
    if (daemon_pid() > 0) { *why = ""; return "ok"; }
    char p[MAXPATH + 32];
    snprintf(p, sizeof p, "%s/need_reboot", g_data);
    if (f_exists(p)) { *why = "刚安装，等重启"; return "reboot"; }
    *why = "守护未运行";
    return "down";
}

static long sensor_age(void)
{
    char b[320];
    if (read_line(g_sensor, b, sizeof b) < 0) return -1;
    long up = strtol(b, NULL, 10);
    long a = up_ticks() - up;
    return a >= 0 ? a : -1;
}

static void json_str(const char *s)
{
    putchar('"');
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        if (*p == '"' || *p == '\\') { putchar('\\'); putchar(*p); }
        else if (*p == '\n') fputs("\\n", stdout);
        else if (*p < 0x20) putchar(' ');
        else putchar(*p);
    }
    putchar('"');
}

static int app_json(void)
{
    char zone[64] = "none", core[16] = "off", nc[16] = "off";
    char hznow[24] = "off", hzstate[24] = "off";
    const char *src = "";
    int real = -1000;

    zones_scan();
    screen_tick();
    screen_tick();
    real_temp(&real, zone, sizeof zone, &src);

    if (g_c.core_temp >= 20) snprintf(core, sizeof core, "%d", g_c.core_temp);
    if (g_c.noncore_temp >= 20) snprintf(nc, sizeof nc, "%d", g_c.noncore_temp);

    const char *mode = g_c.temp_mode;
    if (!strcmp(mode, "dyn")) mode = "static";

    /* 上报值：静态模式按设置值；仅充电模式插电才算 */
    int target = 0;
    char st[24] = "";
    batt_status(st, sizeof st);
    int chg = !strcmp(st, "Charging") || !strcmp(st, "Full");
    if (!strcmp(mode, "static") || (!strcmp(mode, "charge") && chg)) {
        if (shell_target() >= 20) target = atoi(g_tl_out);
    }
    int shv = g_c.shell_temp;
    if (target > 0) shv = target;

    /* 刷新率 */
    int hz = hz_want();
    if (hz) {
        int peak = -1, mn = -1;
        hz_read_pair(&peak, &mn);
        snprintf(hznow, sizeof hznow, "%d", peak > 0 ? peak : 0);
        if (peak != hz || mn != hz) snprintf(hzstate, sizeof hzstate, "drift");
        else if (hz_lowpower()) snprintf(hzstate, sizeof hzstate, "low_power");
        else snprintf(hzstate, sizeof hzstate, "ok");
    }

    char ver[32] = "";
    if (prop_key("version", ver, sizeof ver) < 0) snprintf(ver, sizeof ver, "%s", VER);

    char nm_list[MAXPATH + 32], mmn[64] = "";
    const char *mmode = mount_mode(nm_list, sizeof nm_list);
    long nmn = f_exists(nm_list) ? count_lines(nm_list) : 0;
    if (strstr(mmode, "meta") && mm_dir()) snprintf(mmn, sizeof mmn, "%s", mm_name());

    char hzlist[128] = "60 90 120 144 165 185";
    {
        char p[MAXPATH + 32];
        snprintf(p, sizeof p, "%s/hz.list", g_run);
        long z = f_size(p);
        if (z > 0 && z < (long)sizeof hzlist) {
            FILE *f = fopen(p, "r");
            if (f) {
                size_t r = fread(hzlist, 1, sizeof hzlist - 1, f);
                hzlist[r] = 0;
                fclose(f);
                for (char *q = hzlist; *q; q++) if (*q == '\n' || *q == '\r') *q = ' ';
            }
        }
    }

    long dp = daemon_pid();
    long dage = hb_age();
    char bc_p[MAXPATH + 32];
    snprintf(bc_p, sizeof bc_p, "%s/boot.count", g_data);
    long bc = f_num(bc_p, 0);

    proto_resolve();
    long ufma = 0;
    int ufmv = 0;
    {
        char p[16] = "";
        FILE *f = fopen(g_uf_state_f, "r");
        if (f) {
            if (fscanf(f, "%15s %ld %d", p, &ufma, &ufmv) < 1) { ufma = 0; ufmv = 0; }
            fclose(f);
        }
    }

    const char *why = "";
    const char *mst = module_state(&why);

    printf("{\"version\":"); json_str(ver);
    printf(",\"mode\":"); json_str(mode);
    printf(",\"shell_temp\":%d,\"shell_set\":%d,\"target\":%d", shv, g_c.shell_temp, target);
    printf(",\"core\":\"%s\",\"noncore\":\"%s\",\"level\":\"%d\"", core, nc, g_c.log_level);
    printf(",\"sentinel\":"); json_str(zone);
    if (real > -100) printf(",\"real\":%d", real);
    else             printf(",\"real\":null");
    printf(",\"real_src\":"); json_str(src);
    printf(",\"real_age\":%ld", src && !strcmp(src, "cache") ? sensor_age() : -1);
    printf(",\"real_why\":\"\",\"emul_ok\":%d", g_emul_ok);
    printf(",\"screen\":%d,\"screen_mode\":", g_screen_on ? 1 : 0);
    json_str(scr_state());
    printf(",\"screen_base\":%ld", f_num(g_fcc_norm, 0));
    if (g_c.batt_spoof > 0) printf(",\"batt_spoof\":\"%d\"", g_c.batt_spoof);
    else                    printf(",\"batt_spoof\":\"off\"");
    printf(",\"batt_real\":");
    {
        int bt = batt_temp_ps();
        if (bt > -100) printf("%d", bt); else printf("null");
    }
    printf(",\"unlock\":%s", g_c.chg_unlock ? "true" : "false");
    printf(",\"proto\":"); json_str(g_proto[0] ? g_proto : "unknown");
    printf(",\"uf\":%s", access(g_uf_lease, F_OK) == 0 ? "\"on\"" : "\"off\"");
    printf(",\"uf_auto\":%d,\"uf_ma\":%ld,\"uf_mv\":%d,\"uf_t\":%d,\"uf_tgt\":%d",
           g_c.ufcs_auto, ufma, ufmv, g_c.ufcs_t, g_c.ufcs_mv);
    printf(",\"log_level\":%d,\"tick\":%d,\"mounted\":%d", g_c.log_level, g_c.tick, mounts_count());
    printf(",\"daemon\":%s,\"daemon_age\":%ld,\"boot_count\":%ld,\"safety\":%s",
           dp > 0 ? "true" : "false", dage, bc, bc > 3 ? "true" : "false");
    printf(",\"hz\":\"%s\",\"hz_now\":%s,\"hz_hard\":%d,\"hz_state\":\"%s\",\"hz_list\":",
           hz ? g_c.hz : "off", hz ? hznow : "0", g_c.hz_hard, hzstate);
    json_str(hzlist);
    printf(",\"charging\":%s,\"zones\":%d", chg ? "true" : "false", g_zn);
    printf(",\"mount_mode\":"); json_str(mmode);
    printf(",\"mm_name\":"); json_str(mmn);
    printf(",\"nm_files\":%ld", nmn);
    printf(",\"module_state\":"); json_str(mst);
    printf(",\"module_why\":"); json_str(why);
    printf("}\n");
    return 0;
}

static int app_power(void)
{
    zones_scan();
    screen_tick();
    screen_tick();

    char st[32] = "Unknown";
    batt_status(st, sizeof st);
    int chg = !strcmp(st, "Charging") || !strcmp(st, "Full");

    long cap = -1, vbat = -1;
    ps_num("capacity", &cap);
    ps_num("voltage_now", &vbat);
    vbat = uv_norm(vbat);

    long ibat = chg_current();
    long ma = 0;
    const char *src = "ps";
    int cells = cells_count();

    long bma = bcc_current();
    if (bma != 0 && (bma < 0 ? -bma : bma) >= 50) {
        ma = bma;
        src = "bcc";
    } else if (ibat != 0) {
        ma = ibat / 1000;
    }

    /* 电流符号跟状态对齐：充电为正，其余为负 */
    if (ma) {
        if (chg && ma < 0) ma = -ma;
        else if (!chg && ma > 0 && strstr(st, "Discharging")) ma = -ma;
    }
    long scale = 100;
    {
        char v[16];
        if (conf_key("power_scale", v, sizeof v) == 0) {
            long s = strtol(v, NULL, 10);
            if (s >= 50 && s <= 200) scale = s;
        }
    }
    long ma_raw = ma;
    if (scale != 100 && ma) ma = ma * scale / 100;
    long ma_med = ma ? pw_median(ma, chg ? 1 : 0) : 0;

    int bt = batt_temp_ps();

    /* 电压：voltage_now 归一后是 µV（也有机型直接报 mV），面板要 mV */
    long mv;
    if (vbat >= 300000) mv = vbat / 1000;
    else if (vbat > 0)  mv = vbat;
    else                mv = 0;
    if (mv < 3000 || mv > 12000) {
        char p[MAXPATH + 32];
        long v = -1;
        snprintf(p, sizeof p, "%s/bms/voltage_now", g_ps);
        if (path_num(p, &v) == 0) {
            v = uv_norm(v);
            mv = v >= 300000 ? v / 1000 : v;
        }
    }
    if (mv < 3000 || mv > 12000) mv = 0;

    double w = mv && ma_med ? (double)(ma_med < 0 ? -ma_med : ma_med) * (double)mv / 1000000.0 : 0;
    double wr = mv && ma_raw ? (double)(ma_raw < 0 ? -ma_raw : ma_raw) * (double)mv / 1000000.0 : 0;

    printf("{\"ma\":%ld,\"mv\":%ld,\"w\":%.2f,\"wr\":%.2f,\"status\":",
           ma_med ? ma_med : (ma ? ma : 0), mv, w, wr);
    json_str(st);
    printf(",\"cap\":%ld,\"temp\":", cap >= 0 ? cap : 0);
    if (bt > -100) printf("%d", bt); else printf("null");
    printf(",\"cells\":%d,\"cells_src\":\"%s\",\"src\":\"%s\",\"plat\":\"%s\"}\n",
           cells, g_c.cells_mode == 0 ? "auto" : "manual", src, g_plat[0] ? g_plat : "unknown");
    return 0;
}

/* ------------------------------------------------------------- 诊断输出 */

static int app_env(void)
{
    char ver[32] = "";
    if (prop_key("version", ver, sizeof ver) < 0) snprintf(ver, sizeof ver, "%s", VER);
    char ch[16] = "";
    prop_key("channel", ch, sizeof ch);

    zones_scan();
    plat_resolve();
    proto_resolve();

    printf("版本      %s（channel=%s）\n", ver, ch[0] ? ch : "?");
    printf("模块      %s\n", g_moddir[0] ? g_moddir : "(未设置)");
    printf("数据      %s\n", g_data);
    printf("平台      %s  协议 %s  温区 %d 个\n", g_plat[0] ? g_plat : "?", g_proto[0] ? g_proto : "?", g_zn);
    printf("节点      shell-temp=%s  emul=%d  votable=%s\n",
           access(g_shellproc, W_OK) == 0 ? "可写" : "不可写", g_emul_ok, g_votable);
    printf("覆盖层    %s（%ld 个产物，%d 条挂载）\n", g_overrides, ovr_count(), mounts_count());
    printf("守护      %s\n", daemon_pid() > 0 ? "运行中" : "未运行");
    return 0;
}

static int app_probe(void)
{
    zones_scan();
    plat_resolve();
    proto_resolve();

    printf("温区自检\n");
    printf("  节点根    %s\n", g_therm);
    int nb = 0, nc2 = 0;
    for (int i = 0; i < g_zn; i++) {
        if (g_z[i].cls == C_BATTERY) nb++;
        else if (g_z[i].cls == C_CORE) nc2++;
    }
    printf("  温区       %d 个（电池 %d · 核心 %d · 其它 %d）\n", g_zn, nb, nc2, g_zn - nb - nc2);

    int bi = -1;
    if (pick_batt_zone(&bi) == 0) {
        const char *b = strrchr(g_z[bi].path, '/');
        printf("  电池温区   %s = %d\n", b ? b + 1 : g_z[bi].path, zone_temp(&g_z[bi]));
    } else {
        printf("  电池温区   未找到（回退 power_supply）\n");
    }
    int v = batt_temp_ps();
    printf("  电量计温度 %s\n", v > -100 ? "可读" : "读不到");
    if (v > -100) printf("  电量计值   %d℃\n", v);

    int si = -1, sc = 0;
    if (pick_sentinel(&si, &sc) == 0) {
        const char *b = strrchr(g_z[si].path, '/');
        printf("  哨兵       %s（cls=%s）\n", b ? b + 1 : g_z[si].path, CLS_NAME[g_z[si].cls]);
    } else {
        printf("  哨兵       无可用温区\n");
    }

    printf("  决策现场   mode=%s 目标=%d 真实=%s emul_ok=%d\n",
           g_c.temp_mode, g_c.shell_temp, g_tl_real[0] ? g_tl_real : "-", g_emul_ok);
    printf("  平台/协议  %s / %s（%s）\n",
           g_plat[0] ? g_plat : "?", g_proto[0] ? g_proto : "?", g_proto_why);
    return 0;
}

static int app_diag(int argc, char **argv)
{
    int dur = argc > 2 ? atoi(argv[2]) : 120;
    int iv = argc > 3 ? atoi(argv[3]) : 2;
    if (dur < 1) dur = 120;
    if (iv < 1) iv = 2;

    zones_scan();
    plat_resolve();
    proto_resolve();

    printf("采样 %ds / 每 %ds 一行（Ctrl-C 结束）\n", dur, iv);
    printf("%-6s %-7s %-7s %-6s %-6s %-5s %-5s %s\n",
           "t", "vusb", "vbat", "ibat", "pin", "cool", "vooc", "status");

    int n = dur / iv;
    for (int i = 0; i < n; i++) {
        char line[384];
        chg_line(line, sizeof line, NULL, 0);

        long vusb = -1, vbat = -1;
        char p[MAXPATH + 32];
        snprintf(p, sizeof p, "%s/usb/voltage_now", g_ps);
        path_num(p, &vusb);
        vusb = uv_norm(vusb);
        ps_num("voltage_now", &vbat);
        vbat = uv_norm(vbat);
        long ibat = chg_current();
        long cool = -1, vooc = -1;
        oplus_num("cool_down", &cool);
        oplus_num("voocchg_ing", &vooc);
        double w = (vbat > 0 && ibat != 0) ? (double)(ibat < 0 ? -ibat : ibat) * (double)vbat / 1e6 : 0;

        char st[24] = "";
        batt_status(st, sizeof st);
        printf("%-6d %-7.2f %-7.3f %-6ld %-6.1f %-5ld %-5ld %s\n",
               i * iv, vusb / 1e6, vbat / 1e6, ibat / 1000, w,
               cool, vooc, st);
        fflush(stdout);
        if (i + 1 < n) sleep((unsigned)iv);
    }
    return 0;
}

/* 无终端时明确拒绝，而不是傻等输入 */
static int app_menu(void)
{
    if (!isatty(0)) {
        printf("当前环境没有终端，交互菜单不可用。\n");
        printf("请用 WebUI，或 qcmon <命令> 直接设置。\n");
        return 1;
    }
    for (;;) {
        printf("\033[H\033[J");
        printf("Quick Charge (QC)\n────────────────────────\n");
        app_status();
        printf("\n1) 温度模式  2) 核心伪装  3) 其它  0) 退出\n选择: ");
        fflush(stdout);
        char b[16] = "";
        if (!fgets(b, sizeof b, stdin)) { printf("\n"); return 0; }
        int c = atoi(b);
        if (c == 0) { printf("\033[H\033[J"); return 0; }
        if (c == 1) {
            printf("\n1) 关闭  2) 静态 22℃  3) 静态 25℃  4) 静态 28℃  5) 仅充电 30℃  0) 返回\n选择: ");
            fflush(stdout);
            if (fgets(b, sizeof b, stdin)) {
                switch (atoi(b)) {
                    case 1: set_temp("off", NULL); break;
                    case 2: set_temp("static", "22"); break;
                    case 3: set_temp("static", "25"); break;
                    case 4: set_temp("static", "28"); break;
                    case 5: set_temp("charge", "30"); break;
                }
            }
        } else if (c == 2) {
            printf("\n1) 关闭  2) 40℃  3) 45℃  4) 50℃  5) 55℃  6) 60℃  0) 返回\n选择: ");
            fflush(stdout);
            if (fgets(b, sizeof b, stdin)) {
                switch (atoi(b)) {
                    case 1: set_scope(SC_CORE, "off"); break;
                    case 2: set_scope(SC_CORE, "40"); break;
                    case 3: set_scope(SC_CORE, "45"); break;
                    case 4: set_scope(SC_CORE, "50"); break;
                    case 5: set_scope(SC_CORE, "55"); break;
                    case 6: set_scope(SC_CORE, "60"); break;
                }
            }
        } else if (c == 3) {
            printf("\n1) 诊断日志：开启  2) 诊断日志：关闭  3) 看错误日志  4) 看开机日志  0) 返回\n选择: ");
            fflush(stdout);
            if (fgets(b, sizeof b, stdin)) {
                int k = atoi(b);
                if (k == 1) set_level("on");
                else if (k == 2) set_level("off");
                else if (k == 3) { char *av[] = { "log", "e", "40", NULL }; app_log(3, av); }
                else if (k == 4) { char *av[] = { "log", "boot", NULL }; app_log(2, av); }
            }
        }
        printf("\n按回车继续…");
        fflush(stdout);
        if (!fgets(b, sizeof b, stdin)) return 0;
    }
}

/* ------------------------------------------------------------- 充电阶梯 */

static int g_tier_hit;
static void tier_pair(const char *attr, const char *desc)
{
    char v[64];
    long n = 0;
    if (oplus_num(attr, &n) == 0) {
        snprintf(v, sizeof v, "%ld", n);
        printf("  %-28s %-9s %s\n", attr, v, desc);
        g_tier_hit++;
        return;
    }
    if (ps_num(attr, &n) == 0) {
        snprintf(v, sizeof v, "%ld", n);
        printf("  %-28s %-9s %s\n", attr, v, desc);
        g_tier_hit++;
        return;
    }
    char p[MAXPATH + 64];
    snprintf(p, sizeof p, "%s/%s", g_ps, attr);
    long sz = f_size(p);
    if (sz >= 0) {
        char b[64] = "";
        read_line(p, b, sizeof b);
        printf("  %-28s %-9s %s\n", attr, b[0] ? b : "-", desc);
        g_tier_hit++;
    }
}

static int app_tiers(void)
{
    zones_scan();
    proto_resolve();

    printf("充电阶梯诊断（能左右充电电流的节点）\n\n");
    printf("  %-28s %-9s %s\n", "node", "value", "wr");

    g_tier_hit = 0;
    tier_pair("charge_control_limit", "thermal HAL 额外限流，0=未限");
    tier_pair("charge_control_limit_max", "thermal HAL 可写到这个上限");
    tier_pair("thermal_charging", "1=系统温控正在限充");
    tier_pair("step_charging", "阶梯充电开关（部分机型有）");
    tier_pair("constant_charge_current_max", "电池侧 FCC，驱动当前允许值");
    tier_pair("constant_charge_current", "同上（瞬时目标）");
    tier_pair("current_max", "电池侧上限");
    tier_pair("bcc_current", "分电流档（双电芯）");
    tier_pair("chg_current_max", "驱动侧充电电流上限");
    tier_pair("cool_down", "亮屏降流档，0=不降");

    if (!g_tier_hit)
        printf("  （一个都没找到：这台机的限流在驱动内部，没有对外节点）\n");

    char st[24] = "";
    batt_status(st, sizeof st);
    int bt = batt_temp_ps();
    int chg = !strcmp(st, "Charging") || !strcmp(st, "Full");
    if (bt > -100) printf("\n电池 %d℃  协议 %s  状态 %s\n", bt, g_proto[0] ? g_proto : "?", st);
    else           printf("\n电池 ?℃  协议 %s  状态 %s\n", g_proto[0] ? g_proto : "?", st);
    if (!chg) printf("当前没在充电，上面输入侧的数值是待机默认值，不代表协商结果。\n");

    printf("\n判读：\n");
    printf("  阶梯来自两处：系统 thermal HAL 写 charge_control_limit / thermal_charging，\n");
    printf("  以及充电驱动按电池温度自己分档（oplus 的 cool_down）。\n");
    printf("  取消这些限制：unlock on（写入前备份原值；不看电池温度，要还原得手动 unlock off）\n");
    printf("  只想看当前谁在限：保持现状，用 diag 采样对比 unlock 前后。\n");
    return 0;
}

/* ============================================ 阶段入口（四个强制脚本的实体） */
/* Magisk 规定 customize / post-fs-data / service / uninstall 必须是 shell，
 * 四个脚本现在只剩一行 exec；真正的编排全在这里，路径与 shell 版逐字对齐。 */

static void raw_log(const char *s)
{
    int fd = open(g_log, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd < 0) return;
    if (write(fd, s, strlen(s)) < 0) { /* 日志写失败不影响流程 */ }
    close(fd);
}

static void log_section(const char *tag, const char *extra)
{
    char t[32], b[512];
    ts_str(t, sizeof t);
    if (extra && *extra)
        snprintf(b, sizeof b, "\n======== %s | %s | pid=%d ========\n  %s\n",
                 t, tag, (int)getpid(), extra);
    else
        snprintf(b, sizeof b, "\n======== %s | %s | pid=%d ========\n",
                 t, tag, (int)getpid());
    raw_log(b);
}

static void boot_id(char *out, size_t n)
{
    char p[MAXPATH];
    if (read_line(rp("/proc/sys/kernel/random/boot_id", p, sizeof p), out, n) < 0)
        out[0] = 0;
}

static void pfs_path(char *out, size_t n)
{
    snprintf(out, n, "%s/phase.pfs", g_data);
}

static void phase_write(const char *step)
{
    char p[MAXPATH + 32], bid[64], b[512];
    pfs_path(p, sizeof p);
    boot_id(bid, sizeof bid);
    snprintf(b, sizeof b, "up=%d boot=%s at=%ld pid=%d step=%s moddir=%s cwd=- argv0=qcmon\n",
             up_ticks(), bid, (long)time(NULL), (int)getpid(),
             step, g_moddir[0] ? g_moddir : "?");
    write_str(p, b);
}

static int phase_step(char *out, size_t n)
{
    char p[MAXPATH + 32], b[512];
    pfs_path(p, sizeof p);
    out[0] = 0;
    if (read_line(p, b, sizeof b) < 0) return -1;
    char *s = strstr(b, "step=");
    if (!s) return -1;
    s += 5;
    size_t i = 0;
    while (s[i] && s[i] != ' ' && i + 1 < n) { out[i] = s[i]; i++; }
    out[i] = 0;
    return 0;
}

/* 本次开机写过没有：boot_id 必须一致，up 也不能大于当前开机秒数 */
static int phase_fresh(void)
{
    char p[MAXPATH + 32], b[512], bid[64], cid[64];
    pfs_path(p, sizeof p);
    if (read_line(p, b, sizeof b) < 0) return 0;
    char *u = strstr(b, "up=");
    char *k = strstr(b, "boot=");
    if (!u || !k) return 0;
    long up = strtol(u + 3, NULL, 10);
    k += 5;
    size_t i = 0;
    while (k[i] && k[i] != ' ' && i + 1 < sizeof cid) { cid[i] = k[i]; i++; }
    cid[i] = 0;
    boot_id(bid, sizeof bid);
    if (!cid[0] || strcmp(cid, bid)) return 0;
    return up <= up_ticks();
}

static void log_up_path(char *out, size_t n)
{
    snprintf(out, n, "%s/log.up", g_data);
}

static void log_reset_all(void)
{
    char p[MAXPATH + 32], bid[64], b[128];
    unlink(g_log);
    unlink(g_log_old);
    log_up_path(p, sizeof p);
    boot_id(bid, sizeof bid);
    snprintf(b, sizeof b, "up=%d boot=%s\n", up_ticks(), bid);
    write_str(p, b);
}

static int log_is_current(void)
{
    char p[MAXPATH + 32], b[256], bid[64], cid[64];
    if (access(g_log, F_OK) != 0) return 1;
    log_up_path(p, sizeof p);
    if (read_line(p, b, sizeof b) < 0) return 1;
    char *u = strstr(b, "up="), *k = strstr(b, "boot=");
    if (!u || !k) return 1;
    long up = strtol(u + 3, NULL, 10);
    k += 5;
    size_t i = 0;
    while (k[i] && k[i] != ' ' && i + 1 < sizeof cid) { cid[i] = k[i]; i++; }
    cid[i] = 0;
    boot_id(bid, sizeof bid);
    if (cid[0] && strcmp(cid, bid)) return 0;
    return up <= up_ticks() + 5;
}

static void stale_clean(void)
{
    char p[MAXPATH + 32], b[32] = "";
    long pid = 0;
    snprintf(p, sizeof p, "%s/daemon.pid", g_run);
    if (read_line(p, b, sizeof b) == 0) pid = strtol(b, NULL, 10);
    if (pid > 1 && pid_alive(pid)) return;
    snprintf(p, sizeof p, "%s/daemon.lock", g_run);
    rm_rf(p);
    snprintf(p, sizeof p, "%s/daemon.pid", g_run);
    unlink(p);
    snprintf(p, sizeof p, "%s/daemon.ver", g_run);
    unlink(p);
    snprintf(p, sizeof p, "%s/launch.pid", g_run);
    unlink(p);
    if (pid > 1) log_msg("I", "boot", "清理上一轮残留的守护锁(旧 pid=%ld)", pid);
}

static void conf_del_key(const char *k)
{
    FILE *f = fopen(g_state, "r");
    if (!f) return;
    char out[8192], line[MAXLINE];
    size_t o = 0, kl = strlen(k);
    while (fgets(line, sizeof line, f)) {
        if (!strncmp(line, k, kl) && line[kl] == '=') continue;
        size_t l = strlen(line);
        if (o + l < sizeof out) { memcpy(out + o, line, l); o += l; }
    }
    fclose(f);
    out[o] = 0;
    write_str(g_state, out);
}

/* 守护自身：父进程等它把 pid 写下来，最多 4 秒 */
static int daemon_launch(void)
{
    const char *nd = getenv("SD_NO_DAEMON");
    if (nd && *nd) return 0;
    if (daemon_pid() > 0) return 1;
    pid_t c = fork();
    if (c < 0) return 0;
    if (c == 0) {
        setsid();
        int fd = open("/dev/null", O_RDWR);
        if (fd >= 0) { dup2(fd, 0); dup2(fd, 1); dup2(fd, 2); if (fd > 2) close(fd); }
        execl("/proc/self/exe", "qcmon", (char *)NULL);
        _exit(127);
    }
    for (int i = 0; i < 40 && daemon_pid() <= 0; i++) usleep(100000);
    return daemon_pid() > 0;
}

static int boot_completed(void)
{
    char out[32] = "";
    if (cmd_capture("getprop sys.boot_completed 2>/dev/null", out, sizeof out) < 0) return 0;
    return atoi(out) == 1;
}

/* ------------------------------------------------------------- post-fs-data */

static int app_pfs(void)
{
    char p[MAXPATH + 32];

    conf_load();
    log_reset_all();
    log_section("boot", "post-fs-data 启动");

    snprintf(p, sizeof p, "%s/hb", g_run); unlink(p);
    snprintf(p, sizeof p, "%s/sensor", g_run); unlink(p);
    stale_clean();

    /* 3.0.8 删掉了 horae 开关（只管性能/亮度，与充电无关） */
    {
        char hv[16];
        if (conf_key("horae", hv, sizeof hv) == 0) {
            if (!strcmp(hv, "0")) {
                if (system("setprop persist.sys.horae.enable 1 2>/dev/null") < 0) { }
                if (system("start horae 2>/dev/null") < 0) { }
                log_msg("I", "boot", "horae 开关已移除，恢复系统默认");
            }
            conf_del_key("horae");
        }
    }

    snprintf(p, sizeof p, "%s/boot.count", g_data);
    long cnt = f_num(p, 0) + 1;
    {
        char b[32];
        snprintf(b, sizeof b, "%ld\n", cnt);
        write_str(p, b);
    }
    snprintf(p, sizeof p, "%s/need_reboot", g_data);
    unlink(p);

    phase_write("zones");
    zones_scan();

    if (cnt > 3) {
        snprintf(p, sizeof p, "%s/mounts.list", g_data);
        write_str(p, "");
        phase_write("safe-mode");
        fprintf(stderr, "QC: 连续 %ld 次开机未完成，已跳过挂载（安全模式）\n", cnt);
        return 0;
    }

    log_msg("I", "boot", "模块=%s 覆盖层=%s", g_moddir[0] ? g_moddir : "?", g_overrides);

    if (g_c.overrides_off) {
        log_msg("I", "boot", "配置改写已关闭(overrides off)，跳过覆盖层");
        phase_write("done");
        return 0;
    }

    int need = 0;
    long fc = ovr_count();
    if (fc == 0) {
        need = 1;
        log_msg("I", "boot", "覆盖层为空(0 个文件)，现场生成");
    } else {
        char cur[64] = "", old[64] = "";
        cfg_fingerprint(cur, sizeof cur);
        read_line(g_built, old, sizeof old);
        if (cur[0] && strcmp(cur, old)) {
            need = 1;
            log_msg("I", "boot", "系统版本变化(%s → %s)，重建覆盖层", old[0] ? old : "未知", cur);
        } else {
            log_msg("I", "boot", "覆盖层 %ld 个文件，指纹一致，沿用", fc);
        }
    }

    if (need) {
        umount_overrides(0);
        phase_write("build");
        long t0 = (long)time(NULL);
        build_overrides();
        if ((long)time(NULL) - t0 > 10) log_msg("W", "boot", "配置生成耗时 %lds 偏长", (long)time(NULL) - t0);
    }

    phase_write("mount");
    mount_overrides();
    phase_write("done");
    log_msg("I", "boot", "post-fs-data 完成");
    return 0;
}

/* ---------------------------------------------------------------- service */

static int app_service(void)
{
    char p[MAXPATH + 32], step[32] = "";
    int pfs = 0;   /* 0=ok 1=missing 2=safe 3=stuck */

    conf_load();
    log_section("boot", "service 阶段启动");

    if (!log_is_current()) {
        log_reset_all();
        log_msg("I", "boot", "清理上一轮日志（post-fs-data 未执行）");
    }
    snprintf(p, sizeof p, "%s/hb", g_run); unlink(p);
    snprintf(p, sizeof p, "%s/sensor", g_run); unlink(p);

    if (!phase_fresh()) {
        pfs = 1;
    } else if (phase_step(step, sizeof step) == 0) {
        if (!strcmp(step, "safe-mode")) pfs = 2;
        else if (strcmp(step, "done")) pfs = 3;
    }
    if (pfs == 2) log_msg("W", "boot", "post-fs-data 按安全模式跳过挂载（连续开机未完成），本次不重建");
    else if (pfs == 1) log_msg("W", "boot", "post-fs-data 本次开机未正常执行（missing）：配置改写可能未落地");
    else if (pfs == 3) log_msg("W", "boot", "post-fs-data 未完成（停在 %s），走重建 + 补挂兜底", step);

    long ovn = ovr_count();
    if (pfs == 3 || (ovn == 0 && !g_c.overrides_off && pfs != 2)) {
        if (ovn == 0 && pfs != 3) log_msg("W", "boot", "覆盖层产物为 0，走重建 + 补挂兜底");
        umount_overrides(0);
        build_overrides();
        mount_overrides();
    } else if (pfs != 2) {
        const char *why = "";
        int hit = 0, all = 0;
        int st = overrides_state(&why, &hit, &all);
        if (st == 1) {
            log_msg("W", "boot", "覆盖层只挂上一部分（%d/%d，%s），补挂", hit, all, why);
            mount_overrides();
        } else if (st != 0) {
            log_msg("I", "boot", "覆盖层未生效（%s），补充挂载", why);
            mount_overrides();
        }
    }

    /* 状态恢复：与 sd_apply_state 一致 */
    zones_scan();
    if (!strcmp(g_c.temp_mode, "static")) shell_emul(shell_target());
    else if (!strcmp(g_c.temp_mode, "charge")) charge_tick();
    if (g_c.core_temp >= 20) spoof_apply(SC_CORE, g_c.core_temp, 0);
    if (g_c.noncore_temp >= 20) spoof_apply(SC_NONCORE, g_c.noncore_temp, 0);
    batt_sp_guard();
    screen_tick();
    screen_tick();
    scr_tick();
    sync_desc();
    log_msg("I", "boot", "状态恢复: temp=%s core=%d noncore=%d hz=%s",
            g_c.temp_mode, g_c.core_temp, g_c.noncore_temp, g_c.hz);

    if (getenv("SD_NO_DAEMON")) {
        /* 测试或手动编排：不拉起守护 */
    } else if (daemon_pid() > 0) {
        log_msg("I", "boot", "守护已在运行，跳过");
    } else if (daemon_launch()) {
        log_msg("I", "boot", "守护已拉起 pid=%ld", daemon_pid());
    } else {
        /* 开机头几十秒系统极忙，daemon 有时要 20 秒才被调度到 */
        sleep(8);
        if (daemon_pid() > 0) log_msg("I", "boot", "守护延迟拉起 pid=%ld", daemon_pid());
        else log_msg("W", "boot", "守护拉起失败，请查看日志");
    }

    for (int i = 0; i < 60 && !boot_completed(); i++) sleep(1);
    if (!boot_completed()) {
        log_msg("W", "boot", "boot_completed 未在 60s 内就绪，退出");
        return 0;
    }
    snprintf(p, sizeof p, "%s/boot.count", g_data);
    write_str(p, "0\n");
    return 0;
}

/* ---------------------------------------------------------------- install */

/* 安装期描述：守护还没起，写「请重启」而不是「运行中」 */
static void desc_set(const char *want)
{
    if (!g_moddir[0]) return;
    char prop[MAXPATH + 32];
    snprintf(prop, sizeof prop, "%s/module.prop", g_moddir);
    if (access(prop, F_OK) != 0) return;

    FILE *f = fopen(prop, "r");
    if (!f) return;
    char line[MAXLINE], buf[8192];
    size_t o = 0;
    int seen = 0;
    while (fgets(line, sizeof line, f)) {
        if (!strncmp(line, "description=", 12)) {
            o += snprintf(buf + o, sizeof buf - o, "description=%s\n", want);
            seen = 1;
        } else {
            size_t l = strlen(line);
            if (o + l < sizeof buf) { memcpy(buf + o, line, l); o += l; }
        }
        if (o >= sizeof buf - MAXLINE) break;
    }
    fclose(f);
    if (!seen) o += snprintf(buf + o, sizeof buf - o, "description=%s\n", want);
    buf[o] = 0;

    char tmp[MAXPATH + 48];
    snprintf(tmp, sizeof tmp, "%s.t.%d", prop, (int)getpid());
    if (write_str(tmp, buf) < 0) return;
    if (rename(tmp, prop) < 0) unlink(tmp);
}

#define QC_QQ_URL "https://qun.qq.com/universal-share/share?ac=1&authKey=sxretTuuUbT6DSq6WUsRcAhqpzEtEmLdUgjcJW5EFkih769NPI7mFOtBWBsiLb56&busi_data=eyJncm91cENvZGUiOiIxMDAzNDgxNjYwIiwidG9rZW4iOiJnaGZRMVVNSCtOZFNyWUV4cEk2bU9Jd05neVpwUmVkOTIxV3VpcVRwS2Iram1rNC81TmtnNUJ3MjRxYm9JcGJEIiwidWluIjoiMjExMTgzNTIyMCJ9&data=Gr9CwynFwy41T0Lgv3epv7_E3bgXVe1lKsqwWOnF338a3I7veanebrcFNu2aJI8_5AZAHr7NXTdhgkf2iFtq-g&svctype=4&tempid=h5_group_info"

static int app_install(void)
{
    char p[MAXPATH + 32];

    printf("*******************************\n");
    printf("  Quick Charge  v%s\n", VER);
    printf("  by Xiaohao\n");
    printf("*******************************\n");

    char mfr[64] = "", model[96] = "", pm[64] = "", soc[32] = "", rel[32] = "";
    getprop_v("ro.product.odm.manufacturer", mfr, sizeof mfr);
    if (!mfr[0]) getprop_v("ro.product.vendor.manufacturer", mfr, sizeof mfr);
    if (!mfr[0]) getprop_v("ro.product.manufacturer", mfr, sizeof mfr);
    getprop_v("ro.vendor.oplus.market.name", model, sizeof model);
    getprop_v("ro.product.model", pm, sizeof pm);
    getprop_v("ro.soc.model", soc, sizeof soc);
    getprop_v("ro.build.version.release", rel, sizeof rel);
    for (char *q = soc; *q; q++) *q = (char)toupper((unsigned char)*q);

    printf("- 机型  %s (%s) · %s · Android %s\n",
           model[0] ? model : "未知", pm[0] ? pm : "?", soc[0] ? soc : "未知",
           rel[0] ? rel : "?");

    if (!strcasestr(mfr, "oppo") && !strcasestr(mfr, "oneplus") &&
        !strcasestr(mfr, "realme")) {
        printf("! 仅支持 OPPO / 一加 / realme（ColorOS / RealmeUI）\n");
        printf("! 当前厂商: %s\n", mfr[0] ? mfr : "未知");
        printf("! 不支持的机型，已中止安装\n");
        return 1;
    }

    {
        static const char *need[] = { "mount", "umount", "sed", "awk", NULL };
        for (int i = 0; need[i]; i++) {
            char c[96];
            snprintf(c, sizeof c, "command -v %s >/dev/null 2>&1", need[i]);
            if (system(c) != 0) {
                printf("! 缺少 %s，中止安装\n", need[i]);
                return 1;
            }
        }
    }

    printf("- 扫描温控 / 充电配置…\n");
    conf_load();
    mkdir_p(g_data);
    snprintf(p, sizeof p, "%s/need_reboot", g_data);
    {
        char b[32];
        snprintf(b, sizeof b, "%ld", (long)time(NULL));
        if (write_str(p, b) < 0) write_str(p, "1");
    }

    zones_scan();
    umount_overrides(0);
    unlink(g_built);
    build_overrides();

    long ovn = ovr_count();
    long nmn = 0;
    const char *nmtag = "";
    int rc = 2;

    if (nm_active()) {
        rc = nm_mirror();
        if (rc != 2) {
            nmn = count_lines(g_nm_list);
            nmtag = "NoMount";
        } else if (ovn > 0) {
            printf("! NoMount 写入失败，重启后改用 bind mount\n");
        }
    } else if (mm_dir()) {
        rc = nm_mirror();
        if (rc != 2) {
            nmn = count_lines(g_nm_list);
            nmtag = mm_name();
        } else if (ovn > 0) {
            printf("! %s 写入失败，重启后改用 bind mount\n", mm_name());
        }
    }

    /* 默认值：只补缺，不覆盖用户已有配置 */
    {
        static const char *DEFS[] = {
            "temp_mode=charge", "shell_temp=30", "core_temp=off", "noncore_temp=off",
            "chg_unlock=0", "cool_unlock=1", "curve_offset=120", "hz=off",
            "power_scale=100", "cells_mode=auto", "off_manual=0", "overrides_off=0",
            "overrides_manual=0", "log_level=2", "tick=15", NULL
        };
        mkdir_p(g_data);
        if (access(g_state, F_OK) != 0) write_str(g_state, "");
        for (int i = 0; DEFS[i]; i++) {
            char k[48], v[64];
            const char *eq = strchr(DEFS[i], '=');
            size_t kl = eq ? (size_t)(eq - DEFS[i]) : strlen(DEFS[i]);
            if (kl >= sizeof k) continue;
            memcpy(k, DEFS[i], kl);
            k[kl] = 0;
            snprintf(v, sizeof v, "%s", eq ? eq + 1 : "");
            if (conf_key(k, NULL, 0) < 0) state_set(k, v);
        }
    }

    /* defrev 迁移：每一档都保留，老用户升级不能掉配置 */
    {
        char dv[16] = "";
        int defrev = 3, defrev0 = 3, fresh = 0;
        if (conf_key("defrev", dv, sizeof dv) == 0) {
            defrev = atoi(dv);
            if (defrev < 0) defrev = 3;
            defrev0 = defrev;
        } else {
            state_set("defrev", "3");
            defrev = 3;
            fresh = 1;
        }

        if (defrev < 2) {
            char sv[16] = "";
            if (conf_key("shell_temp", sv, sizeof sv) == 0 && !strcmp(sv, "0")) {
                state_set("shell_temp", "30");
                printf("- 基础温度接到 30℃（温度墙参数已在新模型里取消）\n");
            }
            state_set("defrev", "2");
        }
        if (defrev < 3) {
            char m[16] = "", om[16] = "";
            conf_key("temp_mode", m, sizeof m);
            conf_key("off_manual", om, sizeof om);
            if ((!m[0] || !strcmp(m, "off")) && (!om[0] || !strcmp(om, "0"))) {
                state_set("temp_mode", "charge");
                printf("- 默认改为「仅充电」自动生效，插电即改写、拔电即还原\n");
            }
            state_set("defrev", "3");
        }
        if (defrev < 4) {
            static const char *OLD[] = { "aggr", "wall", "fast_cap", "sentinel_limit",
                                         "battery_limit", "curr_max", "curr_edge",
                                         "cool_guard", NULL };
            for (int i = 0; OLD[i]; i++) conf_del_key(OLD[i]);

            char man[8] = "";
            conf_key("shell_temp_manual", man, sizeof man);
            if (strcmp(man, "1")) {
                char sv[16] = "";
                if (conf_key("shell_temp", sv, sizeof sv) == 0) {
                    long sh = strtol(sv, NULL, 10);
                    if (sh > 33 || sh <= 0) state_set("shell_temp", "30");
                }
            }
            state_set("defrev", "4");
        }
        if (defrev < 6) {
            char man[8] = "", sv[16] = "";
            conf_key("shell_temp_manual", man, sizeof man);
            conf_key("shell_temp", sv, sizeof sv);
            if (strcmp(man, "1")) {
                if (!strcmp(sv, "25") && defrev0 <= 3) {
                    state_set("shell_temp", "30");
                    printf("- 伪装温度 25℃ → 30℃（避开低温限流；想回退: qcmon base 25）\n");
                } else if (!fresh) {
                    printf("- 若升级后感觉比以前慢，可试 base 32（更暖更容易满速，但机身更热）\n");
                }
            }
            char oo[8] = "", om[8] = "";
            conf_key("overrides_off", oo, sizeof oo);
            conf_key("overrides_manual", om, sizeof om);
            if (!strcmp(oo, "1") && strcmp(om, "1")) {
                state_set("overrides_off", "0");
                printf("- 旧版「关闭配置改写」当时未生效，本版按开启处理\n");
                printf("  确实要关闭: qcmon overrides off\n");
            }
            state_set("defrev", "6");
        }

        char m[16] = "";
        if (conf_key("temp_mode", m, sizeof m) == 0 && !strcmp(m, "dyn")) {
            state_set("temp_mode", "static");
            printf("- 旧 dyn 模式已并入 static\n");
        }
    }
    conf_load();

    /* 二进制权限；从 C 版刷回 shell 版时旧 bin 会残留，顺手清掉 */
    {
        char bin[MAXPATH + 32];
        snprintf(bin, sizeof bin, "%s/bin/qcmon", g_moddir);
        if (access(bin, F_OK) == 0) chmod(bin, 0755);
        char ch[16] = "";
        if (prop_key("channel", ch, sizeof ch) == 0 && strcmp(ch, "c")) {
            snprintf(bin, sizeof bin, "%s/bin", g_moddir);
            rm_rf(bin);
        }
    }

    snprintf(p, sizeof p, "%s/moddir", g_data);
    write_str(p, g_moddir);

    /* 描述与摘要 */
    {
        char desc[320], gear[64];
        if (!strcmp(g_c.temp_mode, "charge")) snprintf(gear, sizeof gear, "温度伪装 %d℃（仅充电）", g_c.shell_temp);
        else if (!strcmp(g_c.temp_mode, "static")) snprintf(gear, sizeof gear, "温度伪装 %d℃", g_c.shell_temp);
        else snprintf(gear, sizeof gear, "温度伪装关闭");

        long conf_n = nmn > 0 ? nmn : ovn;
        if (g_c.overrides_off) snprintf(desc, sizeof desc, "❌ 请重启 · 重启后开始工作 · %s · 配置改写已关闭", gear);
        else snprintf(desc, sizeof desc, "❌ 请重启 · 重启后开始工作 · %s · 配置 %ld 项", gear, conf_n);
        desc_set(desc);
    }

    if (g_c.overrides_off) {
        printf("- 配置改写已关闭（qcmon overrides on 可恢复）· 温度伪装照常生效\n");
    } else if (ovn == 0) {
        printf("- 无可改写配置 · 运行期温度伪装照常生效\n");
    } else if (nmn > 0) {
        printf("- 覆盖  %ld 个配置 · %s 接管 %ld 个\n", ovn, nmtag, nmn);
    } else {
        printf("- 覆盖  %ld 个配置（bind mount）\n", ovn);
    }

    printf("- 温控  %s\n",
           !strcmp(g_c.temp_mode, "charge") ? "仅充电时改写 · 重启后自动启动" :
           !strcmp(g_c.temp_mode, "static") ? "全场景改写 · 重启后自动启动" :
           "已关闭 · 可在面板打开");
    printf("- 反馈  QQ 群（浏览器自动打开）\n");
    printf("- 完成，重启后生效\n");

    log_msg("I", "install", "QQ群 %s", QC_QQ_URL);

    if (system("command -v am >/dev/null 2>&1") == 0)
        if (system("am start -a android.intent.action.VIEW -d '" QC_QQ_URL "' >/dev/null 2>&1 &") < 0) { }
    return 0;
}

/* -------------------------------------------------------------- uninstall */

static int app_uninstall(void)
{
    char p[MAXPATH + 32];

    /* 模块目录：优先 $DATA/moddir（安装时落的），再退 argv/环境 */
    snprintf(p, sizeof p, "%s/moddir", g_data);
    {
        char d[MAXPATH] = "";
        if (read_line(p, d, sizeof d) == 0 && d[0] && !g_moddir[0])
            snprintf(g_moddir, sizeof g_moddir, "%s", d);
    }

    daemon_stop();
    umount_module_mounts();
    umount_overrides(0);

    /* 温区：先清 emul_temp，再把被 bind 的 temp 卸掉 */
    zones_scan();
    for (int i = 0; i < g_zn; i++) {
        char e[MAXPATH + 16];
        snprintf(e, sizeof e, "%s/emul_temp", g_z[i].path);
        if (access(e, F_OK) == 0) write_str(e, "0\n");
        snprintf(e, sizeof e, "%s/temp", g_z[i].path);
        umount2(e, MNT_DETACH);
    }

    /* 守护已死，票权只能这里撤 */
    uf_recover();

    /* 伪装目录 */
    if (g_spoof_dir[0] && access(g_spoof_dir, F_OK) == 0) {
        DIR *d = opendir(g_spoof_dir);
        if (d) {
            struct dirent *de;
            while ((de = readdir(d))) {
                if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..")) continue;
                char q[MAXPATH + 96];
                snprintf(q, sizeof q, "%s/%s", g_spoof_dir, de->d_name);
                unlink(q);
            }
            closedir(d);
        }
        rmdir(g_spoof_dir);
    }

    /* shell-temp 全 0 */
    if (access(g_shellproc, F_OK) == 0) {
        FILE *f = fopen(g_shellproc, "w");
        if (f) {
            for (int i = 0; i <= 9; i++) fprintf(f, "%d 0\n", i);
            fclose(f);
        }
    }

    /* NoMount 规则还活在内核里，必须让它 reload */
    if (nm_active()) nm_reload();

    /* 刷新率 / 帧率 / horae */
    {
        char pv[32] = "", mv[32] = "", mcfr[32] = "";
        conf_key("hz_prev_peak", pv, sizeof pv);
        conf_key("hz_prev_min", mv, sizeof mv);
        conf_key("hz_prev_mcfr", mcfr, sizeof mcfr);

        char c[256];
        if (pv[0] && strcmp(pv, "null")) {
            snprintf(c, sizeof c, "settings put system peak_refresh_rate %s 2>/dev/null", pv);
            if (system(c) < 0) { }
        } else if (system("settings delete system peak_refresh_rate 2>/dev/null") < 0) { }

        if (mv[0] && strcmp(mv, "null")) {
            snprintf(c, sizeof c, "settings put system min_refresh_rate %s 2>/dev/null", mv);
            if (system(c) < 0) { }
        } else if (system("settings delete system min_refresh_rate 2>/dev/null") < 0) { }

        if (mcfr[0] && strcmp(mcfr, "none")) {
            snprintf(c, sizeof c, "settings put secure match_content_frame_rate %s 2>/dev/null", mcfr);
            if (system(c) < 0) { }
            snprintf(c, sizeof c, "cmd display set-match-content-frame-rate-policy %s >/dev/null 2>&1", mcfr);
            if (system(c) < 0) { }
        } else if (system("settings put secure match_content_frame_rate 2 2>/dev/null") < 0) { }

        char hv[8] = "";
        if (conf_key("horae", hv, sizeof hv) == 0 && !strcmp(hv, "0")) {
            if (system("setprop persist.sys.horae.enable 1 2>/dev/null") < 0) { }
            if (system("start horae 2>/dev/null") < 0) { }
        }
    }

    /* 亮屏降流 / 阶梯解锁：只把仍是我们写的值还原回去 */
    cool_restore();
    unlock_restore();

    /* 屏幕状态参数先归零，再按 scr.orig 还原被回写过的节点 */
    {
        static const char *IG[] = {
            "/sys/module/oplus_chg/parameters/ignore_screen_state",
            "/sys/module/oplus_chg_v2/parameters/ignore_screen_state",
            "/sys/module/oplus_charge/parameters/ignore_screen_state",
            "/sys/module/oplus_chg/parameters/chg_ignore_screen_state", NULL
        };
        for (int i = 0; IG[i]; i++) {
            char q[MAXPATH];
            rp(IG[i], q, sizeof q);
            if (access(q, F_OK) == 0) write_str(q, "0\n");
        }
    }
    scr_release();

    /* 最后删数据目录 */
    rm_rf(g_data);
    return 0;
}

int main(int argc, char **argv)
{
    const char *d = getenv("SD_DATA");
    if (d && *d) snprintf(g_data, sizeof g_data, "%s", d);
    /* 元模块目录的父路径，测试时指到临时根，真机默认 /data/adb */
    const char *ab = getenv("SD_ADB");
    if (ab && *ab) snprintf(g_adb, sizeof g_adb, "%s", ab);
    const char *sr = getenv("SD_SYSROOT");
    if (sr && *sr) snprintf(g_sys, sizeof g_sys, "%s", sr);
    /* SD_MODDIR 是正式名；MODDIR 兼容 2.9.43 的 service.sh 只导出了 MODDIR；
     * MODPATH 是 Magisk 安装期（customize.sh）的解压目录 */
    const char *md = getenv("SD_MODDIR");
    if (!md || !*md) md = getenv("MODDIR");
    if (!md || !*md) md = getenv("MODPATH");
    if (md && *md) snprintf(g_moddir, sizeof g_moddir, "%s", md);

    paths_init();
    tz_init();
    mkdir_p(g_data);
    mkdir_p(g_run);

    if (argc > 1) {
        if (!strcmp(argv[1], "-v") || !strcmp(argv[1], "--version") ||
            !strcmp(argv[1], "ver") || !strcmp(argv[1], "version")) {
            printf("qcmon %s\n", VER);
            return 0;
        }
        conf_load();
        if (!strcmp(argv[1], "install")) return app_install();
        if (!strcmp(argv[1], "post-fs-data") || !strcmp(argv[1], "pfs")) return app_pfs();
        if (!strcmp(argv[1], "service")) return app_service();
        if (!strcmp(argv[1], "uninstall")) return app_uninstall();
        if (!strcmp(argv[1], "help") || !strcmp(argv[1], "-h") || !strcmp(argv[1], "--help")) {
            app_help();
            return 0;
        }
        if (!strcmp(argv[1], "check")) { app_check(); return 0; }
        if (!strcmp(argv[1], "cfg")) return app_cfg();
        if (!strcmp(argv[1], "mount")) return app_mount_cmd();
        if (!strcmp(argv[1], "umount")) return app_umount_cmd();
        if (!strcmp(argv[1], "rebuild")) return app_rebuild_cmd();
        if (!strcmp(argv[1], "ovr") || !strcmp(argv[1], "overrides")) return app_ovr(argc, argv);
        if (!strcmp(argv[1], "ovp")) return app_ovp(argc, argv);
        if (!strcmp(argv[1], "status")) { app_status(); return 0; }
        if (!strcmp(argv[1], "json")) { app_json(); return 0; }
        if (!strcmp(argv[1], "power")) return app_power();
        if (!strcmp(argv[1], "env")) return app_env();
        if (!strcmp(argv[1], "probe")) return app_probe();
        if (!strcmp(argv[1], "diag")) return app_diag(argc, argv);
        if (!strcmp(argv[1], "tiers")) return app_tiers();
        if (!strcmp(argv[1], "snap")) return app_snap();
        if (!strcmp(argv[1], "restart")) return app_restart();
        if (!strcmp(argv[1], "reboot-safe")) return app_reboot_safe();
        if (!strcmp(argv[1], "reset")) return app_reset();
        if (!strcmp(argv[1], "menu")) return app_menu();
        if (!strcmp(argv[1], "ufcs")) return app_ufcs();
        if (!strcmp(argv[1], "get")) return app_get(argc, argv);
        if (!strcmp(argv[1], "set")) return app_set(argc, argv);
        if (!strcmp(argv[1], "log") || !strcmp(argv[1], "logs")) return app_log(argc, argv);
        if (!strcmp(argv[1], "temp")) {
            if (argc < 3) { printf("用法: temp <off|static|charge> [℃]\n"); return 1; }
            return set_temp(argv[2], argc > 3 ? argv[3] : NULL);
        }
        if (!strcmp(argv[1], "shell")) {
            const char *v = argc > 2 ? argv[2] : "";
            if (!*v || !strcmp(v, "off")) return set_temp("off", NULL);
            return set_temp("static", v);
        }
        if (!strcmp(argv[1], "core")) return set_scope(SC_CORE, argc > 2 ? argv[2] : "off");
        if (!strcmp(argv[1], "noncore")) return set_scope(SC_NONCORE, argc > 2 ? argv[2] : "off");
        if (!strcmp(argv[1], "base")) return set_base(argc > 2 ? argv[2] : "");
        if (!strcmp(argv[1], "pscale")) return set_pscale(argc > 2 ? argv[2] : "100");
        if (!strcmp(argv[1], "batt")) return set_batt(argc > 2 ? argv[2] : "off");
        if (!strcmp(argv[1], "unlock")) return set_unlock(argc > 2 ? argv[2] : "on");
        if (!strcmp(argv[1], "cool")) return set_cool(argc > 2 ? argv[2] : "on");
        if (!strcmp(argv[1], "cells")) return set_cells(argc > 2 ? argv[2] : "auto");
        if (!strcmp(argv[1], "level")) return set_level(argc > 2 ? argv[2] : "on");
        if (!strcmp(argv[1], "hz")) return set_hz(argc > 2 ? argv[2] : "off", argc > 3 ? argv[3] : NULL);
        if (!strcmp(argv[1], "hzguard")) return set_hzguard(argc > 2 ? argv[2] : "on");
        if (!strcmp(argv[1], "zones")) {
            zones_scan();
            for (int i = 0; i < g_zn; i++)
                printf("%-28s cls=%-8s temp=%d\n", g_z[i].type, CLS_NAME[g_z[i].cls], zone_temp(&g_z[i]));
            return 0;
        }
        if (!strcmp(argv[1], "bench")) {
            int n = argc > 2 ? atoi(argv[2]) : 50;
            if (n < 1) n = 1;
            zones_scan();
            struct timespec t0, t1;
            clock_gettime(CLOCK_MONOTONIC, &t0);
            for (int i = 0; i < n; i++) { int ch = 0; loop_once(&ch); }
            clock_gettime(CLOCK_MONOTONIC, &t1);
            double ms = ((t1.tv_sec - t0.tv_sec) * 1000.0 + (t1.tv_nsec - t0.tv_nsec) / 1e6) / n;
            printf("%d 轮，平均 %.3f ms/轮（%d 温区，tick=%ds）\n", n, ms, g_zn, g_c.tick);
            return 0;
        }
        if (!strcmp(argv[1], "once")) {
            zones_scan();
            int out = shell_target();
            printf("zones=%d mode=%s real=%s lim=%s zone=%s out=%s\n",
                   g_zn, g_c.temp_mode,
                   g_tl_real[0] ? g_tl_real : "-",
                   g_tl_lim[0] ? g_tl_lim : "-",
                   g_tl_zone[0] ? g_tl_zone : "-", g_tl_out);
            (void)out;
            return 0;
        }
        if (!strcmp(argv[1], "chg")) {
            /* 现场读一次充电快照，不写日志，供 action.sh / 面板用 */
            zones_scan();
            screen_tick();
            screen_tick();
            char line[384];
            chg_line(line, sizeof line, NULL, 0);
            printf("%s\n", line);
            return 0;
        }
        if (!strcmp(argv[1], "sensor")) {
            zones_scan();
            /* 守护里靠"连续两次读到暗"确认息屏；单次命令没有历史，直接采两次 */
            screen_tick();
            screen_tick();
            char st[32];
            batt_status(st, sizeof st);
            int charging = !strcmp(st, "Charging") || !strcmp(st, "Full");
                    scr_tick();
            cool_tick();
            batt_sp_guard();
            if (!strcmp(g_c.temp_mode, "static")) shell_emul(shell_target());
            else if (!strcmp(g_c.temp_mode, "charge")) charge_tick();
            hb_write();
            telemetry();
            sync_desc();
            char b[320];
            read_line(g_sensor, b, sizeof b);
            printf("sensor: %s\nscreen=%d charging=%d emul=%d\n", b, g_screen_on, charging, g_emul_ok);
            return 0;
        }
    }

    /* 通道闸：qcmon 只属于 channel=c 的包。shell 包里出现 qcmon 一定是残留
     * （旧包没删干净、C 包刷回 shell 包、手动执行过）。两个守护共用 run/ 下的
     * scr.orig / fcc.norm / unlock.orig，会互相覆盖备份；≤3.1.12 的 qcmon 还会
     * 写 cool_down，能把 VOOC 直接打到 2W 档 —— 3.1.13 的 PLG110 日志里那两套
     * 「熄屏/亮屏」就是双守护的证据。 */
    {
        char ch[16] = "";
        if (prop_key("channel", ch, sizeof ch) != 0 || strcmp(ch, "c")) {
            log_msg("E", "daemon",
                    "channel=%s 不是 c，qcmon 拒绝启动（避免与 shell 守护双写日志与备份）",
                    ch[0] ? ch : "缺失");
            return 0;
        }
    }

    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_term;
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);
    /* daemon_kick 用 SIGHUP 通知守卫重载；注册成 on_term 时，每次改设置都会
     * 把守护杀掉并走 restore_all，用户看到的是「设完温度立刻变回真实值」。 */
    sa.sa_handler = on_usr1;
    sigaction(SIGHUP, &sa, NULL);
    sigaction(SIGUSR1, &sa, NULL);   /* action.sh 每改一次配置都会发，不能让它退出 */

    conf_load();
    lock_acquire();
    uf_recover();      /* 上次崩在接管中途：先撤票，再允许一切重来 */
    curr_prepare();
    zones_scan();
    sync_desc();
    /* 开机编排：全新安装（没有指纹、没有产物、也没有注入）时才生成，其余情况
     * 只做挂载/补注入。避免守护重启把用户/元模块现有的覆盖层当成「过期」重建。 */
    if (!g_c.overrides_off) {
        if (!f_exists(g_built) && ovr_count() == 0 && f_size(g_nm_list) <= 0 &&
            !f_exists(g_nm_root))
            build_overrides();
        mount_overrides();
    }
    log_msg("I", "daemon", "qcmon %s 启动：tick=%ds mode=%s", VER, g_c.tick, g_c.temp_mode);
    /* 混合安装（二进制新、脚本旧）只能靠这行反推跑的是哪份代码 */
    {
        char fp[128], dv[MAXPATH + 32];
        cfg_fingerprint(fp, sizeof fp);
        snprintf(dv, sizeof dv, "%s/daemon.ver", g_run);
        {
            char b[192];
            snprintf(b, sizeof b, "%s-%s\n", VER, fp);
            write_str(dv, b);
        }
        log_msg("I", "daemon", "代码指纹 %s-%s", VER, fp);
    }
    if (g_c.log_level >= 1) log_env();
    hz_boot();

    while (!g_stop) {
        if (!mod_present()) {
            log_msg("I", "daemon", "模块目录已移除，守护退出");
            break;
        }
        int changed = 0;
        int sec = loop_once(&changed);
        if (changed) sync_desc();
        if (g_tick_n % 12 == 3) sync_desc();

        /* 2 秒切片：UFCS 的调流与掉功率取证都需要比 tick 更密的采样。
         * 重活仍在 loop_once 里，这里只跑两个轻量 watcher。 */
        int left = sec;
        while (left > 0 && !g_stop && !g_reload) {
            int step = left > 2 ? 2 : left;
            struct timespec ts = { step, 0 };
            while (!g_stop && !g_reload) {
                if (nanosleep(&ts, &ts) == 0) break;
                if (errno != EINTR) break;
            }
            left -= step;
            if (g_stop || g_reload) break;
            uf_tick();
            pwr_drop_watch();
            ovp_tick();
        }
        if (g_reload) {
            g_reload = 0;
            log_msg("I", "daemon", "收到重载信号，立即刷新参数");
            zones_scan();
        }
    }

    restore_all();
    lock_release();
    log_msg("I", "daemon", "守护已停止");
    return 0;
}
