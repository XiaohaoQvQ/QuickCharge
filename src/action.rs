use crate::cfg;
use crate::ctx::{boot_id, cmd_out, read1, read_int, read_lines, sysbin, uptime_secs, write1, Ctx};
use crate::diag;
use crate::features::{self, Rt};
use crate::log;
use crate::power;
use crate::state::State;
use crate::thermal::{self, Class, Zone};
use std::fs;
use std::path::Path;
use std::process::Command;

fn jesc(s: &str) -> String {
    s.replace('\\', "\\\\").replace('"', "\\\"").replace('\n', " ").replace('\r', " ")
}

fn modprop(ctx: &Ctx) -> (String, i64, bool) {
    let mut ver = String::new();
    let mut vc = 0i64;
    let mut upd = false;
    for l in read_lines(&ctx.moddir.join("module.prop")) {
        if let Some(v) = l.strip_prefix("version=") { ver = v.trim().to_string(); }
        else if let Some(v) = l.strip_prefix("versionCode=") { vc = v.trim().parse().unwrap_or(0); }
        else if l.starts_with("updateJson=") { upd = true; }
    }
    (ver, vc, upd)
}

pub fn daemon_pid(ctx: &Ctx) -> Option<i64> { diag::daemon_pid(ctx) }

fn hb_age(ctx: &Ctx) -> i64 { diag::hb_age(ctx).unwrap_or(-1) }

fn boot_count(ctx: &Ctx) -> i64 {
    read_int(&ctx.data.join("boot.count")).unwrap_or(0)
}

/* 手动重挂/重建/切换配置属于明确恢复动作，必须同时退出安全模式；
 * 否则本次能挂上，但 phase.pfs 仍是 step=safe-mode，下次开机继续跳过。 */
fn clear_safe_mode(ctx: &Ctx) {
    let had = ctx.data.join("phase.pfs").exists() || boot_count(ctx) > 3;
    let _ = fs::write(ctx.data.join("boot.count"), "0\n");
    let _ = fs::remove_file(ctx.data.join("phase.pfs"));
    if had { log::info(ctx, "cmd", "已退出安全模式（手动恢复）"); }
}

fn scr_state(ctx: &Ctx, state: &State) -> String {
    if state.get_or("temp_mode", "static") == "off" { return "disabled".into(); }
    if ctx.run.join("scr.fail").exists() { return "none".into(); }
    if let Some(w) = read1(&ctx.run.join("scr.way")) {
        if w == "kernel" || w == "fcc" { return w; }
    }
    "idle".into()
}

fn hz_list(ctx: &Ctx) -> String {
    let f = ctx.run.join("hz.list");
    if let Ok(s) = fs::read_to_string(&f) {
        if !s.trim().is_empty() { return s.trim().to_string(); }
    }
    let v = features::hz_supported(ctx);
    if v.is_empty() {
        let _ = fs::write(ctx.run.join("hz.list.retry"), format!("{}\n", uptime_secs()));
        return String::new();
    }
    let s = v.iter().map(|x| x.to_string()).collect::<Vec<_>>().join(" ");
    let _ = fs::write(&f, &s);
    s
}

fn uf_state(ctx: &Ctx) -> (String, i64, i64) {
    let s = fs::read_to_string(ctx.run.join("ufcs.state")).unwrap_or_default();
    let f: Vec<&str> = s.split_whitespace().collect();
    let p = f.first().unwrap_or(&"").to_string();
    let ma = f.get(1).and_then(|x| x.parse().ok()).unwrap_or(0);
    let mv = f.get(2).and_then(|x| x.parse().ok()).unwrap_or(0);
    (p, ma, mv)
}

fn boot_seen(ctx: &Ctx) -> bool {
    let s = fs::read_to_string(ctx.data.join(".boot_id")).unwrap_or_default();
    let bid = s.split_whitespace().find_map(|x| x.strip_prefix("boot=")).unwrap_or("");
    !bid.is_empty() && bid == boot_id()
}

fn module_state(ctx: &Ctx) -> (String, String) {
    // 待重启优先：安装新版本时旧守护仍在运行，但 KSU 列表显示的是 modules_update
    // 里的新模块；此时绝不能显示成“运行中”，否则安装器写进去的 0 项描述会被
    // 当成新版本的真实状态。
    if Path::new("/data/adb/modules_update/quickcharge/module.prop").exists() {
        return ("reboot".into(), "新版本已解包，重启后生效".into());
    }
    if ctx.data.join("need_reboot").exists() {
        return ("reboot".into(), "刚安装，重启后生效".into());
    }
    if let Some(pid) = daemon_pid(ctx) {
        if let Some(age) = diag::hb_age(ctx) {
            if age > 180 {
                return ("dead".into(), format!("守护 pid={} 已 {} 秒没有心跳", pid, age));
            }
            if age <= 5 {
                return ("ok".into(), format!("守护 pid={} 心跳正常", pid));
            }
            return ("ok".into(), format!("守护 pid={}，{} 秒前心跳", pid, age));
        }
        return ("ok".into(), format!("守护 pid={} 刚启动", pid));
    }
    if !boot_seen(ctx) {
        return ("reboot".into(), "这次开机还没加载过模块".into());
    }
    ("dead".into(), "启动脚本跑过了，守护没起来".into())
}

pub fn json(ctx: &Ctx) -> String {
    let st = State::load(ctx);
    let zones = thermal::scan_zones(ctx);
    let mode = { let m = st.get_or("temp_mode", "static"); if m == "dyn" { "static".into() } else { m } };
    let core = st.get_or("core_temp", "36");
    let noncore = st.get_or("noncore_temp", "40");
    let shell_temp = st.get_int_clamped("shell_temp", 30, 20, 33);
    let log_level = st.get_int_clamped("log_level", 2, 0, 2);
    let batt_stop = st.get_int_clamped("batt_stop", 0, 0, 50);
    let batt_stop_chg = st.get_int_clamped("batt_stop_chg", 0, 0, 50);
    let ovp_guard = st.get_int_clamped("ovp_guard", 1, 0, 1);
    let ovp_mv = st.get_int_clamped("ovp_mv", 4575, 4300, 4650);
    let boost = st.get_int_clamped("boost", 1, 0, 1);
    let boost_ma = st.get_int_clamped("boost_ma", 0, 0, 12000);
    let cool_unlock = st.get_int_clamped("cool_unlock", 1, 0, 1);
    let pscale = st.get_int_clamped("power_scale", 100, 50, 200);
    let overrides_off = st.get_int_clamped("overrides_off", 0, 0, 1);
    let uf_auto = st.get_int_clamped("ufcs_auto", 1, 0, 1);
    let uf_t = st.get_int_clamped("ufcs_t", 0, 0, 100);
    let uf_mv = st.get_int_clamped("ufcs_mv", 4400, 4000, 4600);
    let uf_pmax = st.get_int_clamped("ufcs_pmax", 75, 0, 110);
    let tick = st.get_int_clamped("tick", 15, 5, 300);
    let (zone, real, src, why, _emul) = thermal::read_real(ctx, &zones);
    let (mut real_age, mut real_src) = (-1i64, src.clone());
    if src == "cache" { real_age = read1(&ctx.run.join("sensor")).and_then(|s| s.split_whitespace().next().and_then(|x| x.parse::<u64>().ok())).map(|t| uptime_secs().saturating_sub(t) as i64).unwrap_or(-1); }
    if real_src.is_empty() { real_src = "live".into(); }
    let mounted = { let mut v: Vec<String> = read_lines(&ctx.mounts_file).into_iter().map(|x| x.trim().to_string()).filter(|x| !x.is_empty()).collect(); v.sort(); v.dedup(); v.len() };
    let dm = daemon_pid(ctx).is_some();
    let dage = hb_age(ctx);
    let bc = boot_count(ctx);
    let chg = { let s = power::battery_status(ctx); s == "Charging" || s == "Full" };
    let target = if mode == "static" || (mode == "charge" && chg) { shell_temp } else { 0 };
    let sh = thermal::shell_state_file(ctx);
    let emul_ok = if sh.ok { 1 } else { 0 };
    let screen = if features::screen_on(ctx) { 1 } else { 0 };
    let screen_mode = scr_state(ctx, &st);
    let screen_base = read_int(&ctx.run.join("fcc.norm")).unwrap_or(0);
    let hz = st.get_or("hz", "off");
    let (hzn, hzh, hzs) = if hz == "off" || hz.is_empty() { (0, 0, "off".to_string()) } else {
        (features::hz_now(ctx).unwrap_or(0), st.get_int_clamped("hz_hard", 0, 0, 1), features::hz_state_text(ctx, &st))
    };
    let (ver, vc, upd) = modprop(ctx);
    let (proto, _) = features::resolve_proto(ctx);
    let (ufp, ufma, ufmv) = uf_state(ctx);
    let (ms, mw) = module_state(ctx);
    let mmn = cfg::mm_active().map(|p| cfg::mm_name(&p)).unwrap_or_default();
    let nmn = read_lines(&ctx.nm_list).into_iter().filter(|x| !x.trim().is_empty()).count();
    let real_s = real.map(|x| x.to_string()).unwrap_or_else(|| "null".into());
    let batt_real = power::battery_temp(ctx).map(|x| x.to_string()).unwrap_or_else(|| "null".into());
    let uptime_hb = if dm { dage } else { -1 };
    let safety = bc > 3 || fs::read_to_string(ctx.data.join("phase.pfs")).map(|x| x.contains("step=safe-mode")).unwrap_or(false);
    // 原版 json 每次被 WebUI 拉取都会顺手刷新模块描述，避免 KSU 列表停留在旧计数
    sync_desc(ctx, &st);
    format!(
        "{{\"version\":\"{}\",\"version_code\":{},\"mode\":\"{}\",\"shell_temp\":{},\"shell_set\":{},\"target\":{},\"core\":\"{}\",\"noncore\":\"{}\",\"level\":\"{}\",\"sentinel\":\"{}\",\"real\":{},\"real_src\":\"{}\",\"real_age\":{},\"real_why\":\"{}\",\"emul_ok\":{},\"screen\":{},\"screen_mode\":\"{}\",\"screen_base\":{},\"batt_spoof\":\"{}\",\"batt_real\":{},\"batt_stop\":{},\"batt_stop_chg\":{},\"upd_check\":{},\"ovp\":{},\"ovp_mv\":{},\"boost\":{},\"boost_ma\":{},\"cool\":{},\"pscale\":{},\"cells\":\"{}\",\"ov_off\":{},\"proto\":\"{}\",\"uf\":\"{}\",\"uf_auto\":{},\"uf_ma\":{},\"uf_mv\":{},\"uf_t\":{},\"uf_tgt\":{},\"uf_force\":{},\"uf_max\":{},\"uf_pmax\":{},\"log_level\":{},\"tick\":{},\"mounted\":{},\"daemon\":{},\"daemon_age\":{},\"boot_count\":{},\"safety\":{},\"zones\":{},\"hz\":\"{}\",\"hz_now\":{},\"hz_hard\":{},\"hz_state\":\"{}\",\"hz_list\":\"{}\",\"charging\":{},\"mount_mode\":\"{}\",\"mm_name\":\"{}\",\"nm_files\":{},\"module_state\":\"{}\",\"module_why\":\"{}\"}}\n",
        jesc(&ver), vc, jesc(&mode), shell_temp, shell_temp, target,
        jesc(&core), jesc(&noncore), log_level, jesc(&zone), real_s, jesc(&real_src), real_age, jesc(&why), emul_ok,
        screen, jesc(&screen_mode), screen_base, jesc(&st.get_or("batt_spoof", "30")), batt_real, batt_stop, batt_stop_chg,
        if upd { 1 } else { 0 }, ovp_guard, ovp_mv, boost, boost_ma, cool_unlock, pscale,
        jesc(&st.get_or("cells_mode", "auto")), overrides_off, jesc(&proto), if ctx.run.join("ufcs.lease").exists() { "on" } else { "off" },
        uf_auto, ufma, ufmv, uf_t, uf_mv, st.get_int_clamped("ufcs_force",1,0,1), st.get_int_clamped("ufcs_max",12000,3000,12000), uf_pmax, log_level, tick, mounted, dm, uptime_hb, bc, safety, zones.len(),
        jesc(&hz), hzn, hzh, jesc(&hzs), jesc(&hz_list(ctx)), chg, jesc(&cfg::mount_mode(ctx)), jesc(&mmn), nmn, jesc(&ms), jesc(&mw)
    )
}

fn status(ctx: &Ctx) -> String {
    let st = State::load(ctx);
    let zones = thermal::scan_zones(ctx);
    let mode = st.get_or("temp_mode", "static");
    let (zone, real, src, why, _) = thermal::read_real(ctx, &zones);
    let bt = power::battery_temp(ctx);
    let bcc = power::bcc_parse(ctx);
    let cells = power::cells_resolve(ctx, &st, bcc.v0, bcc.v1, None);
    let (proto, pwhy) = features::resolve_proto(ctx);
    let dc = daemon_pid(ctx).is_some();
    let mut o = String::new();
    o.push_str(&format!("模式      {} · 恒定 {}℃\n", mode, thermal::shell_target(&st)));
    o.push_str(&format!("真实温度  {}℃ · 哨兵 {}\n", real.map(|x| x.to_string()).unwrap_or_else(|| "?".into()), zone));
    o.push_str(&format!("电池      {} {}% {}℃\n", power::battery_status(ctx),
        power::capacity(ctx).map(|x| x.to_string()).unwrap_or_else(|| "?".into()),
        bt.map(|x| x.to_string()).unwrap_or_else(|| "?".into())));
    o.push_str(&format!("协议      {}（{}）\n", proto, pwhy));
    o.push_str(&format!("平台      {}\n", power::platform(ctx).0));
    o.push_str(&format!("电芯      {} 芯（{}）\n", cells.cells, cells.src));
    o.push_str(&format!("刷新率    {}\n", st.get_or("hz", "off")));
    o.push_str(&format!("守护      {} pid={}\n", if dc { "运行" } else { "未运行" }, daemon_pid(ctx).map(|x| x.to_string()).unwrap_or_else(|| "-".into())));
    o.push_str(&format!("日志      等级 {}\n", st.get_int("log_level", 2)));
    o.push_str(&format!("覆盖层    {}\n", cfg::mount_mode(ctx)));
    o.push_str(&format!("诊断日志  {}\n", if st.get_int("log_level", 2) == 0 { "关闭" } else { "开启（详细）" }));
    let bc = boot_count(ctx);
    if bc > 3 { o.push_str(&format!("⚠ 安全模式：连续 {} 次开机未完成，本次未挂载配置\n", bc)); }
    o
}

pub fn help() -> String {
    "Quick Charge (QC) 控制入口。\n\n  无参数     打印状态\n  带子命令   供元模块 / 脚本 / WebUI 调用\n\n子命令：\n  help                         显示这段帮助\n  status                       当前状态\n  json                         机器可读状态（JSON，供 WebUI 使用）\n  probe                        温度读取自检\n  zones                        温区判定全表\n  check                        适配检查\n  diag [秒] [间隔]             现场诊断采样\n  temp <off|static|charge> [℃] 温度模式（默认 charge 30℃）\n  shell <℃|off>                等同 temp static\n  core <off|20-100>            CPU/GPU/DDR 固定伪装\n  noncore <off|20-100>         其它温区固定伪装\n  batt <off|20-45>             电池 NTC 伪装（默认 30℃）\n  batt stop <0|36-50>          真实电池到线撤销伪装\n  batt stop chg <0|36-50>      纯充电时的撤销线\n  base <20-33>                 伪装温度（只改数值）\n  restart                      重启守护进程\n  hz <60-185|off> [soft|hard]  设置刷新率\n  hzguard <on|off>             开关强制锁定\n  update <on|off>              模块更新检查\n  ufcs <on|off>                UFCS / PPS 自动提流\n  ufcs mv <4000-4600>          目标电池电压 mV\n  ufcs t <0|36-100>            提流熔断温度\n  ufcs force <on|off>          系统已接管时也强制接管提流（默认开）\n  ufcs max <3000-12000>        UFCS 最大电流（默认 12000mA）\n  ufcs pmax <0-110>            UFCS 功率上限 W（默认 75；0 关闭）\n  ovp <on|off|4300-4650>       电压红线\n  boost <on|off|2500-12000>    功率助推\n  power [hist]                 电流/电压/功率 JSON（hist 取充电历史）\n  pscale <50-200>              功率系数\n  cells <auto|1|2>             电芯数\n  cool <on|off>                亮屏降流解锁\n  pkbunlock <on|off>           PKB110 兼容锁：默认开（允许 cool_down 解锁）\n  tiers                        充电阶梯诊断\n  level <on|off>               诊断日志开关\n  logs [e|w|i|d|boot|daemon|N] 查看日志\n  report [save]                预览报告 / 保存到 Download/QuickCharge\n  mount | umount               手动挂载/卸载配置覆盖层\n  overrides <on|off>           配置改写总开关\n  rebuild                      重新生成并挂载\n  reboot-safe                  退出安全模式并重挂\n  reset                        恢复初始状态\n  menu                         交互菜单（终端）\n".into()
}

fn spawn_daemon(ctx: &Ctx) -> bool {
    let exe = std::env::current_exe().unwrap_or_else(|_| ctx.moddir.join("bin/qcmon"));
    let p = sysbin("setsid");
    let mut cmd = if Path::new(&p).exists() { let mut c = Command::new(&p); c.arg(&exe); c } else { Command::new(&exe) };
    cmd.arg("service")
        .env("SD_MODDIR", &ctx.moddir).env("MODDIR", &ctx.moddir).env("SD_DATA", &ctx.data)
        .stdin(std::process::Stdio::null()).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null());
    cmd.spawn().is_ok()
}

fn restart_daemon(ctx: &Ctx) -> bool {
    if let Some(pid) = daemon_pid(ctx) {
        let _ = Command::new(sysbin("kill")).args(["-TERM", &pid.to_string()]).output();
        for _ in 0..20 {
            if !Path::new(&format!("/proc/{}", pid)).exists() { break; }
            std::thread::sleep(std::time::Duration::from_millis(100));
        }
    }
    let _ = fs::remove_file(ctx.run.join("daemon.pid"));
    let _ = fs::remove_file(ctx.run.join("daemon.lock/pid"));
    let _ = fs::remove_dir_all(ctx.run.join("daemon.lock"));
    if !spawn_daemon(ctx) { return false; }
    for _ in 0..50 {
        if daemon_pid(ctx).is_some() { return true; }
        std::thread::sleep(std::time::Duration::from_millis(100));
    }
    false
}

fn set_temp(ctx: &Ctx, st: &mut State, mode: &str, t: Option<&str>) -> i32 {
    if let Some(t) = t {
        let Ok(v) = t.parse::<i64>() else { println!("温度必须是整数"); return 1; };
        if !(20..=33).contains(&v) { println!("温度需在 20-33℃"); return 1; }
        st.set(ctx, "shell_temp", &v.to_string());
        st.set(ctx, "shell_temp_manual", "1");
    }
    match mode {
        "off" => {
            st.set(ctx, "temp_mode", "off");
            st.set(ctx, "off_manual", "1");
            let zones = thermal::scan_zones(ctx);
            thermal::shell_apply(ctx, &zones, 0);
            thermal::clear_scope(ctx, &zones, "batt");
            log::info(ctx, "cmd", "温度模式 → off");
            println!("温度模式 -> off");
        }
        "static" | "charge" => {
            if mode == "static" { st.set(ctx, "temp_mode", "static"); st.set(ctx, "off_manual", "0"); }
            else { st.set(ctx, "temp_mode", "charge"); st.set(ctx, "off_manual", "0"); }
            let zones = thermal::scan_zones(ctx);
            let tgt = thermal::shell_target(st);
            let s = thermal::shell_apply(ctx, &zones, tgt);
            log::info(ctx, "cmd", &format!("温度模式 → {} 目标={}℃，壳温ok={}", mode, tgt, s.ok));
            println!("温度模式 -> {}（{}℃）", mode, tgt);
        }
        _ => { println!("用法: temp off|static|charge [℃]"); return 1; }
    }
    0
}

fn set_scope(ctx: &Ctx, st: &mut State, scope: &str, val: &str) -> i32 {
    let key = if scope == "core" { "core_temp" } else { "noncore_temp" };
    let zones = thermal::scan_zones(ctx);
    if val == "off" || val.is_empty() {
        thermal::clear_scope(ctx, &zones, scope);
        st.set(ctx, key, "off");
        log::info(ctx, "cmd", &format!("{} 伪装 → off", scope));
        println!("{} 伪装 -> 关闭", scope);
        return 0;
    }
    let Ok(v) = val.parse::<i64>() else { println!("温度必须是整数或 off"); return 1; };
    if !(20..=100).contains(&v) { println!("温度需在 20-100℃"); return 1; }
    st.set(ctx, key, &v.to_string());
    let ok = thermal::apply(ctx, &zones, scope, v);
    if ok { let _ = fs::remove_file(ctx.run.join("spoof.pending")); println!("{} 伪装 -> {}℃", scope, v); }
    else {
        let _ = fs::write(ctx.run.join("spoof.pending"), "");
        println!("{} 伪装写入失败，已请求守护重试", scope);
    }
    log::info(ctx, "cmd", &format!("{} 伪装 → {}", scope, v));
    0
}

fn set_batt(ctx: &Ctx, st: &mut State, val: &str) -> i32 {
    let zones = thermal::scan_zones(ctx);
    if val == "off" || val.is_empty() {
        thermal::batt_off(ctx, &zones);
        st.set(ctx, "batt_spoof", "off");
        println!("电池 NTC 伪装 -> 关闭");
        return 0;
    }
    let Ok(v) = val.parse::<i64>() else { println!("温度必须是整数或 off"); return 1; };
    if !(20..=45).contains(&v) { println!("电池伪装需在 20-45℃"); return 1; }
    let real = power::battery_temp(ctx).unwrap_or(0);
    let stop = st.get_int_clamped("batt_stop", 0, 0, 50);
    let stop_chg = st.get_int_clamped("batt_stop_chg", 0, 0, 50);
    let charging = power::battery_status(ctx) == "Charging" || power::battery_status(ctx) == "Full";
    if (stop > 0 && real >= stop) || (charging && stop_chg > 0 && real >= stop_chg) {
        println!("真实电池 {}℃ 已达到撤销线，拒绝覆盖", real);
        return 1;
    }
    st.set(ctx, "batt_spoof", &v.to_string());
    if thermal::apply(ctx, &zones, "batt", v) {
        log::info(ctx, "cmd", &format!("电池 NTC 伪装 → {}℃（真实 {}℃）", v, real));
        println!("电池 NTC 伪装 -> {}℃（真实 {}℃）", v, real);
    } else {
        st.set(ctx, "batt_spoof", "off");
        println!("电池伪装写入失败：本机电池温区没有可挂载的 temp 节点");
        return 1;
    }
    0
}

fn set_hz_command(ctx: &Ctx, st: &mut State, args: &[String]) -> i32 {
    let Some(v) = args.first() else { println!("用法: hz <60-185|off> [soft|hard]"); return 1; };
    let force = args.get(1).map(|x| x.as_str());
    match features::hz_set(ctx, st, v, force) {
        Ok(()) => { log::info(ctx, "cmd", &format!("刷新率 → {}", v)); println!("刷新率 -> {}", v); 0 }
        Err(e) => { println!("{}", e); 1 }
    }
}

fn set_ufcs(ctx: &Ctx, st: &mut State, args: &[String]) -> i32 {
    let Some(a) = args.first() else { println!("用法: ufcs <on|off|mv N|t N|force on/off|max N|pmax N>"); return 1; };
    match a.as_str() {
        "on" | "off" => {
            st.set(ctx, "ufcs_auto", if a == "on" { "1" } else { "0" });
            if a == "on" {
                let _ = fs::remove_file(ctx.run.join("ufcs.hold"));
                let _ = fs::remove_file(ctx.run.join("ufcs.soft"));
                let _ = fs::remove_file(ctx.run.join("ufcs.cool"));
            }
            if a == "off" { features::uf_release(ctx, st, "命令关闭"); }
            println!("UFCS 自动提流 -> {}", a);
        }
        "mv" => {
            let v = args.get(1).and_then(|x| x.parse::<i64>().ok()).unwrap_or(-1);
            if !(4000..=4600).contains(&v) { println!("4000-4600 mV"); return 1; }
            st.set(ctx, "ufcs_mv", &v.to_string());
            if st.get_or("ufcs_force", "1") == "1" {
                let _ = fs::remove_file(ctx.run.join("ufcs.hold"));
                let _ = fs::remove_file(ctx.run.join("ufcs.soft"));
                let _ = fs::remove_file(ctx.run.join("ufcs.cool"));
                if ctx.run.join("ufcs.lease").exists() {
                    features::uf_release(ctx, st, "目标电压变更");
                }
            }
            println!("UFCS 目标电压 -> {}mV", v);
        }
        "t" => {
            let v = args.get(1).and_then(|x| x.parse::<i64>().ok()).unwrap_or(-1);
            if !(v == 0 || (36..=100).contains(&v)) { println!("0 或 36-100"); return 1; }
            st.set(ctx, "ufcs_t", &v.to_string()); println!("UFCS 熔断温度 -> {}", if v == 0 { "无上限".into() } else { format!("{}℃", v) });
        }
        "force" => {
            let on = matches!(args.get(1).map(|x| x.as_str()), Some("on"));
            if !on && !matches!(args.get(1).map(|x| x.as_str()), Some("off")) { println!("用法: ufcs force <on|off>"); return 1; }
            st.set(ctx, "ufcs_force", if on { "1" } else { "0" });
            if on {
                st.set(ctx, "ufcs_auto", "1");
                let _ = fs::remove_file(ctx.run.join("ufcs.hold"));
                let _ = fs::remove_file(ctx.run.join("ufcs.soft"));
                let _ = fs::remove_file(ctx.run.join("ufcs.cool"));
                if ctx.run.join("ufcs.lease").exists() {
                    features::uf_release(ctx, st, "强制接管重开");
                }
            }
            if !on { features::uf_release(ctx, st, "强制接管关闭"); }
            println!("UFCS 强制接管 -> {}", if on { "开" } else { "关" });
        }
        "max" => {
            let v = args.get(1).and_then(|x| x.parse::<i64>().ok()).unwrap_or(-1);
            if !(3000..=12000).contains(&v) { println!("3000-12000 mA"); return 1; }
            st.set(ctx, "ufcs_max", &v.to_string()); println!("UFCS 最大电流 -> {}mA", v);
        }
        "pmax" => {
            let v = args.get(1).and_then(|x| x.parse::<i64>().ok()).unwrap_or(-1);
            if !(0..=110).contains(&v) { println!("0-110 W（0 关闭）"); return 1; }
            st.set(ctx, "ufcs_pmax", &v.to_string());
            println!("UFCS 功率上限 -> {}", if v == 0 { "关闭".to_string() } else { format!("{}W", v) });
        }
        _ => { println!("用法: ufcs <on|off|mv N|t N|force on/off|max N|pmax N>"); return 1; }
    }
    0
}

fn set_ovp(ctx: &Ctx, st: &mut State, arg: Option<&str>) -> i32 {
    match arg.unwrap_or("") {
        "on" => { st.set(ctx, "ovp_guard", "1"); println!("电压红线 -> 开"); }
        "off" => {
            st.set(ctx, "ovp_guard", "0");
            let _ = fs::remove_file(ctx.run.join("ovp.hold"));
            let _ = fs::remove_file(ctx.run.join("ufcs.cool"));
            let _ = fs::remove_file(ctx.run.join("ufcs.soft"));
            if ctx.run.join("ufcs.lease").exists() {
                features::uf_release(ctx, st, "关闭红线重开");
            }
            println!("电压红线 -> 关");
        }
        s if s.parse::<i64>().is_ok() => {
            let v = s.parse::<i64>().unwrap();
            if !(4300..=4650).contains(&v) { println!("4300-4650 mV"); return 1; }
            st.set(ctx, "ovp_guard", "1"); st.set(ctx, "ovp_mv", &v.to_string()); println!("电压红线 -> 开，阈值 {}mV", v);
        }
        _ => { println!("用法: ovp <on|off|4300-4650>"); return 1; }
    }
    0
}

fn set_boost(ctx: &Ctx, st: &mut State, arg: Option<&str>) -> i32 {
    match arg.unwrap_or("") {
        "on" => { st.set(ctx, "boost", "1"); st.set(ctx, "boost_ma", "0"); println!("功率助推 -> 开（自动）"); }
        "off" => { st.set(ctx, "boost", "0"); println!("功率助推 -> 关"); }
        s if s.parse::<i64>().is_ok() => {
            let v = s.parse::<i64>().unwrap();
            if v == 0 { st.set(ctx, "boost", "0"); println!("功率助推 -> 关"); }
            else if (2500..=12000).contains(&v) { st.set(ctx, "boost", "1"); st.set(ctx, "boost_ma", &v.to_string()); println!("功率助推 -> 固定 {}mA", v); }
            else { println!("boost 需 on|off|0|2500-12000"); return 1; }
        }
        _ => { println!("用法: boost <on|off|2500-12000>"); return 1; }
    }
    0
}

fn update_toggle(ctx: &Ctx, on: bool) -> i32 {
    let f = ctx.moddir.join("module.prop");
    let Ok(s) = fs::read_to_string(&f) else { println!("找不到 module.prop"); return 1; };
    let mut out = String::new();
    for line in s.lines() {
        if line.starts_with("updateJson=") && !on { out.push_str("#"); }
        if line.starts_with("#updateJson=") && on { out.push_str(&line[1..]); }
        else { out.push_str(line); }
        out.push('\n');
    }
    if fs::write(&f, out).is_ok() { println!("模块更新检查 -> {}", if on { "开" } else { "关" }); 0 } else { 1 }
}

fn reset(ctx: &Ctx, st: &mut State) -> i32 {
    clear_safe_mode(ctx);
    if let Some(pid) = daemon_pid(ctx) {
        let _ = Command::new(sysbin("kill")).args(["-TERM", &pid.to_string()]).output();
        for _ in 0..20 { if !Path::new(&format!("/proc/{}", pid)).exists() { break; } std::thread::sleep(std::time::Duration::from_millis(100)); }
    }
    let zones = thermal::scan_zones(ctx);
    features::hz_restore(ctx, st);
    let mut rt = Rt::new(ctx);
    features::reset_charge(ctx, st, &mut rt);
    thermal::batt_off(ctx, &zones);
    thermal::clear_all(ctx, &zones);
    thermal::shell_apply(ctx, &zones, 0);
    features::horae_start(ctx);
    cfg::umount_overrides(ctx, true);
    let _ = fs::remove_dir_all(&ctx.overrides);
    let _ = fs::remove_dir_all(&ctx.nm_root);
    let _ = fs::remove_file(&ctx.built);
    let _ = fs::remove_file(&ctx.nm_list);
    let _ = fs::write(ctx.data.join("boot.count"), "0\n");
    let _ = fs::remove_file(&ctx.state_file);
    let _ = fs::remove_file(ctx.run.join("ovp.hold"));
    let _ = fs::remove_file(ctx.run.join("sensor"));
    let _ = fs::remove_file(ctx.run.join("bind.fallback"));
    for ent in fs::read_dir(&ctx.run).into_iter().flatten().flatten() {
        let n = ent.file_name().to_string_lossy().to_string();
        if n.starts_with("spoof.applied.") || n.starts_with("ps_") || n.ends_with(".temp") { let _ = fs::remove_file(ent.path()); }
    }
    log::info(ctx, "cmd", "已恢复初始状态");
    println!("已恢复初始状态，建议重启");
    0
}

fn real_target(st: &State) -> i64 { thermal::shell_target(st) }

pub fn sync_desc(ctx: &Ctx, st: &State) -> bool {
    let path = ctx.moddir.join("module.prop");
    let Ok(s) = fs::read_to_string(&path) else { return false; };
    let mode = st.get_or("temp_mode", "static");
    let target = thermal::shell_target(st);
    let mut t = match mode.as_str() {
        "static" | "charge" => format!("温度伪装 {}℃", target),
        _ => "温度伪装关闭".into(),
    };
    if mode == "charge" { t.push_str("（仅充电）"); }
    let hz = st.get_or("hz", "off");
    if hz != "off" && !hz.is_empty() {
        t.push_str(&format!(" · 高刷 {}Hz", hz));
        if st.get_int_clamped("hz_hard", 0, 0, 1) == 1 { t.push_str(" 锁定"); }
    }
    let mounts_n = {
        let mut v: Vec<String> = read_lines(&ctx.mounts_file).into_iter().map(|x| x.trim().to_string()).filter(|x| !x.is_empty()).collect();
        v.sort(); v.dedup();
        v.len()
    };
    let nm_n = if (cfg::nm_active().is_some() || cfg::mm_active().is_some()) && ctx.nm_list.is_file() {
        read_lines(&ctx.nm_list).into_iter().filter(|x| !x.trim().is_empty()).count()
    } else { 0 };
    // 只信实际生效的内容：bind/NoMount 规则丢了就不能继续显示“配置 N 项”。
    let active = cfg::overrides_state(ctx) == "yes";
    let n = if active && cfg::bind_alive(ctx) {
        mounts_n
    } else if active && nm_n > 0 {
        nm_n
    } else if active {
        mounts_n
    } else {
        0
    };
    if n > 0 {
        t.push_str(&format!(" · 配置 {} 项", n));
    } else if st.get_or("overrides_off", "0") == "1" {
        t.push_str(" · 配置改写已关闭");
    } else if ctx.built.is_file() {
        t.push_str(" · 配置 0 项·需重建");
    } else {
        t.push_str(" · 配置待生成");
    }
    let (ms, _) = module_state(ctx);
    let desc = match ms.as_str() {
        "ok" => format!("✅ 运行中 · {}", t),
        "reboot" => "❌ 请重启 · 重启后开始工作".into(),
        _ => "❌ 未运行 · 把 /data/adb/quickcharge/ 的日志发给作者".into(),
    };
    let mut out = String::new();
    let mut found = false;
    for line in s.lines() {
        if line.starts_with("description=") {
            out.push_str("description="); out.push_str(&desc); out.push('\n'); found = true;
        } else {
            out.push_str(line); out.push('\n');
        }
    }
    if !found { out.push_str("description="); out.push_str(&desc); out.push('\n'); }
    if out == s { return false; }
    let old = s.lines().find_map(|l| l.strip_prefix("description=")).unwrap_or("");
    log::info(ctx, "desc", &format!(
        "描述更新: {} -> {}（bind={} nm={} mounts={} moddir={}）",
        old, desc, cfg::bind_alive(ctx), nm_n, mounts_n, ctx.moddir.display()
    ));
    fs::write(&path, out).is_ok()
}

fn get_mount_count(ctx: &Ctx) -> i64 {
    read_lines(&ctx.mounts_file).into_iter().filter(|x| !x.trim().is_empty()).count() as i64
}

pub fn run_action(ctx: &Ctx, args: &[String]) -> i32 {
    let mut st = State::load(ctx);
    let cmd = args.first().map(|x| x.as_str()).unwrap_or("");
    let rest = if args.len() > 1 { &args[1..] } else { &[][..] };
    match cmd {
        "" => { println!("{}", status(ctx)); 0 }
        "help" | "--help" | "-h" => { println!("{}", help()); 0 }
        "status" => { println!("{}", status(ctx)); 0 }
        "json" => { print!("{}", json(ctx)); 0 }
        "power" => {
            if rest.first().map(|x| x.as_str()) == Some("hist") {
                print!("{}", power::hist_json(ctx));
            } else {
                print!("{}", power::power_json(ctx, &st));
            }
            0
        }
        "ver" | "version" => { let (v, c, _) = modprop(ctx); println!("Quick Charge v{}（{}）", v, c); 0 }
        "logs" => { println!("{}", diag::logs(ctx, rest.first().map(|x| x.as_str()))); 0 }
        "txt" => {
            if rest.first().map(|x| x.as_str()) == Some("save") {
                match diag::save_txt(ctx) { Some(p) => { println!("{}", p); 0 } None => { println!("保存 txt 日志失败"); 1 } }
            } else { print!("{}", diag::txt_dump(ctx)); 0 }
        }
        "report" => {
            let zones = thermal::scan_zones(ctx);
            if rest.first().map(|x| x.as_str()) == Some("save") {
                match diag::save_report(ctx, &st, &zones) { Some(p) => { println!("{}", p); 0 } None => { println!("保存报告失败"); 1 } }
            } else { print!("{}", diag::report(ctx, &st, &zones)); 0 }
        }
        "zones" => { let zones = thermal::scan_zones(ctx); print!("{}", diag::zones_report(&zones)); 0 }
        "probe" => { let zones = thermal::scan_zones(ctx); print!("{}", diag::probe(ctx, &st, &zones)); 0 }
        "check" => { let zones = thermal::scan_zones(ctx); print!("{}", diag::check(ctx, &st, &zones)); 0 }
        "tiers" => { print!("{}", diag::tiers(ctx)); 0 }
        "diag" => {
            let secs: u64 = rest.first().and_then(|x| x.parse().ok()).unwrap_or(120);
            let iv: u64 = rest.get(1).and_then(|x| x.parse().ok()).unwrap_or(2).max(1);
            let zones = thermal::scan_zones(ctx);
            let start = std::time::Instant::now();
            let mut i = 0;
            while start.elapsed().as_secs() < secs {
                let st = State::load(ctx);
                let bt = power::battery_temp(ctx).map(|x| x.to_string()).unwrap_or_else(|| "?".into());
                let bcc = power::bcc_parse(ctx);
                let ma = power::current_ma(ctx, &bcc).unwrap_or(0);
                let mv = power::pack_mv(ctx, &st).unwrap_or(0);
                let pwr = power::battery_power_w(ctx, &st).unwrap_or(0.0);
                let (real, _, src, _, _) = thermal::read_real(ctx, &zones);
                println!("[{}s] 电池 {}℃ {}mA {}mV {:.1}W real={} ({})", i, bt, ma, mv, pwr, real, src);
                std::thread::sleep(std::time::Duration::from_secs(iv));
                i += iv;
            }
            0
        }
        "temp" => {
            let mode = rest.first().map(|x| x.as_str()).unwrap_or("");
            let t = rest.get(1).map(|x| x.as_str());
            if mode.is_empty() { let tgt = real_target(&st); println!("当前模式 {} 目标 {}℃", st.get_or("temp_mode", "static"), tgt); 0 }
            else { let v = set_temp(ctx, &mut st, mode, t); if v == 0 { sync_desc(ctx, &st); } v }
        }
        "shell" => {
            let Some(a) = rest.first() else { println!("用法: shell <℃|off>"); return 1; };
            if a == "off" { set_temp(ctx, &mut st, "off", None) }
            else {
                let Ok(v) = a.parse::<i64>() else { println!("温度需在 20-33℃"); return 1; };
                if !(20..=33).contains(&v) { println!("温度需在 20-33℃"); return 1; }
                st.set(ctx, "shell_temp", &v.to_string()); st.set(ctx, "shell_temp_manual", "1");
                st.set(ctx, "temp_mode", "static"); st.set(ctx, "off_manual", "0");
                let zones = thermal::scan_zones(ctx);
                let s = thermal::shell_apply(ctx, &zones, v);
                println!("壳温 -> {}℃（ok={}）", v, s.ok);
                sync_desc(ctx, &st); 0
            }
        }
        "core" | "noncore" => {
            let val = rest.first().map(|x| x.as_str()).unwrap_or("off");
            let v = set_scope(ctx, &mut st, cmd, val); if v == 0 { sync_desc(ctx, &st); } v
        }
        "base" => {
            let Some(a) = rest.first() else { println!("用法: base <20-33>"); return 1; };
            let Ok(v) = a.parse::<i64>() else { println!("温度需在 20-33℃"); return 1; };
            if !(20..=33).contains(&v) { println!("温度需在 20-33℃"); return 1; }
            st.set(ctx, "shell_temp", &v.to_string()); st.set(ctx, "shell_temp_manual", "1");
            let zones = thermal::scan_zones(ctx);
            if st.get_or("temp_mode", "static") == "static" { thermal::shell_apply(ctx, &zones, v); }
            println!("伪装温度 -> {}℃", v); sync_desc(ctx, &st); 0
        }
        "batt" => {
            if rest.first().map(|x| x.as_str()) == Some("stop") {
                if rest.get(1).map(|x| x.as_str()) == Some("chg") {
                    let Some(a) = rest.get(2) else { println!("用法: batt stop chg <0|36-50>"); return 1; };
                    let Ok(v) = a.parse::<i64>() else { println!("用法: batt stop chg <0|36-50>"); return 1; };
                    if !(v == 0 || (36..=50).contains(&v)) { println!("用法: batt stop chg <0|36-50>"); return 1; }
                    st.set(ctx, "batt_stop_chg", &v.to_string()); println!("仅充电撤销线 -> {}", if v == 0 { "无上限".into() } else { format!("{}℃", v) });
                } else {
                    let Some(a) = rest.get(1) else { println!("用法: batt stop <0|36-50>"); return 1; };
                    let Ok(v) = a.parse::<i64>() else { println!("用法: batt stop <0|36-50>"); return 1; };
                    if !(v == 0 || (36..=50).contains(&v)) { println!("用法: batt stop <0|36-50>"); return 1; }
                    st.set(ctx, "batt_stop", &v.to_string());
                    // 主页温度墙联动充电墙：0 关闭、<=40 跟随、>40 固定 40℃。
                    let chg = if v == 0 { 0 } else if v <= 40 { v } else { 40 };
                    st.set(ctx, "batt_stop_chg", &chg.to_string());
                    println!("日常撤销线 -> {}", if v == 0 { "无上限".into() } else { format!("{}℃", v) });
                }
                sync_desc(ctx, &st); 0
            } else {
                let val = rest.first().map(|x| x.as_str()).unwrap_or("off");
                let v = set_batt(ctx, &mut st, val); if v == 0 { sync_desc(ctx, &st); } v
            }
        }
        "restart" => { let ok = restart_daemon(ctx); println!("守护{}", if ok { "已重启" } else { "重启失败" }); 0 }
        "hz" => { let v = set_hz_command(ctx, &mut st, rest); if v == 0 { sync_desc(ctx, &st); } v }
        "hzguard" => {
            match rest.first().map(|x| x.as_str()).unwrap_or("") {
                "on" | "hard" | "1" => {
                    let v = st.get_or("hz", "off");
                    if v == "off" {
                        println!("先选一个刷新率档位");
                        return 1;
                    }
                    if let Err(e) = features::hz_set(ctx, &mut st, &v, Some("hard")) {
                        println!("写入失败：{}", e);
                        return 1;
                    }
                    println!("强制锁定已开启（{}Hz）", v);
                }
                "off" | "soft" | "0" => { features::hz_unforce(ctx, &mut st); println!("强制锁定已关闭，交回系统策略"); }
                _ => { println!("用法: hzguard <on|off>"); return 1; }
            }
            sync_desc(ctx, &st); 0
        }
        "update" => {
            let Some(a) = rest.first().map(|x| x.as_str()) else { println!("用法: update <on|off>"); return 1; };
            let on = match a {
                "on" => true,
                "off" => false,
                _ => { println!("用法: update <on|off>"); return 1; }
            };
            update_toggle(ctx, on)
        }
        "ufcs" => set_ufcs(ctx, &mut st, rest),
        "ovp" => { let v = set_ovp(ctx, &mut st, rest.first().map(|x| x.as_str())); sync_desc(ctx, &st); v }
        "boost" => { let v = set_boost(ctx, &mut st, rest.first().map(|x| x.as_str())); sync_desc(ctx, &st); v }
        "pscale" => {
            let v = rest.first().and_then(|x| x.parse::<i64>().ok()).unwrap_or(0);
            if !(50..=200).contains(&v) { println!("pscale 需 50-200"); return 1; }
            st.set(ctx, "power_scale", &v.to_string()); println!("功率系数 -> {}%", v); sync_desc(ctx, &st); 0
        }
        "cells" => {
            let v = rest.first().map(|x| x.as_str()).unwrap_or("");
            if !["auto", "1", "2"].contains(&v) { println!("用法: cells <auto|1|2>"); return 1; }
            st.set(ctx, "cells_mode", v); println!("电芯数 -> {}", v); sync_desc(ctx, &st); 0
        }
        "cool" => {
            match rest.first().map(|x| x.as_str()) {
                Some("on") => { st.set(ctx, "cool_unlock", "1"); println!("降流解锁 -> 开"); }
                Some("off") => { st.set(ctx, "cool_unlock", "0"); println!("降流解锁 -> 关"); }
                _ => { println!("用法: cool <on|off>"); return 1; }
            }
            sync_desc(ctx, &st); 0
        }
        "pkbunlock" => {
            match rest.first().map(|x| x.as_str()) {
                Some("on") => { st.set(ctx, "pkb_unlock", "1"); println!("PKB110 cool_down 解锁 -> 允许"); }
                Some("off") => { st.set(ctx, "pkb_unlock", "0"); println!("PKB110 cool_down 解锁 -> 保持兼容锁"); }
                _ => { println!("用法: pkbunlock <on|off>"); return 1; }
            }
            0
        }
        "level" => {
            match rest.first().map(|x| x.as_str()) {
                Some("on") | Some("1") | Some("2") => { st.set(ctx, "log_level", "2"); log::set_level(2); log::info(ctx, "log", "日志开启 level=2"); println!("诊断日志 -> 开（详细）"); }
                Some("off") | Some("0") => { st.set(ctx, "log_level", "0"); log::set_level(0); println!("诊断日志 -> 关"); }
                _ => { println!("用法: level <on|off>"); return 1; }
            }
            0
        }
        "mount" => { clear_safe_mode(ctx); cfg::build_overrides(ctx, &st); cfg::mount_overrides(ctx, &st); sync_desc(ctx, &st); println!("已执行覆盖层挂载"); 0 }
        "umount" => { cfg::umount_overrides(ctx, true); sync_desc(ctx, &st); println!("已卸载配置覆盖层"); 0 }
        "overrides" => {
            match rest.first().map(|x| x.as_str()) {
                Some("on") => { st.set(ctx, "overrides_off", "0"); st.set(ctx, "overrides_manual", "1"); clear_safe_mode(ctx); cfg::build_overrides(ctx, &st); cfg::mount_overrides(ctx, &st); features::horae_stop(ctx); println!("配置改写 -> 开"); }
                Some("off") => { st.set(ctx, "overrides_off", "1"); st.set(ctx, "overrides_manual", "1"); cfg::umount_overrides(ctx, true); features::horae_start(ctx); println!("配置改写 -> 关"); }
                _ => { println!("用法: overrides <on|off>"); return 1; }
            }
            sync_desc(ctx, &st); 0
        }
        "rebuild" => {
            clear_safe_mode(ctx);
            cfg::umount_overrides(ctx, false);
            let _ = fs::remove_file(&ctx.built);
            let _ = fs::remove_dir_all(&ctx.overrides);
            cfg::build_overrides(ctx, &st);
            cfg::mount_overrides(ctx, &st);
            println!("覆盖层已重建"); sync_desc(ctx, &st); 0
        }
        "reboot-safe" => {
            clear_safe_mode(ctx);
            cfg::build_overrides(ctx, &st);
            cfg::mount_overrides(ctx, &st);
            sync_desc(ctx, &st);
            println!("已退出安全模式并重挂");
            0
        }
        "reset" => reset(ctx, &mut st),
        "menu" => { println!("当前环境没有交互终端，请用 WebUI 或子命令。"); 1 }
        "env" => { let zones = thermal::scan_zones(ctx); print!("{}", diag::snapshot(ctx, &st, &zones)); 0 }
        "chg" => {
            let (proto, why) = features::resolve_proto(ctx);
            println!("protocol={} why={} status={} power={}", proto, why, power::battery_status(ctx), power::battery_power_w(ctx, &st).map(|x| format!("{:.1}W", x)).unwrap_or_else(|| "?".into()));
            0
        }
        _ => { println!("未知命令: {}\n", cmd); println!("{}", help()); 1 }
    }
}
