use crate::ctx::{cmd_out, prop, read1, read_int, read_lines, sysbin, uptime_secs, Ctx};
use crate::features;
use crate::power;
use crate::state::State;
use crate::thermal::{self, class, in_scope, not_temp, Class};
use std::fs;
use std::path::Path;

fn module_version(ctx: &Ctx) -> String {
    read_lines(&ctx.moddir.join("module.prop")).into_iter()
        .find_map(|l| l.strip_prefix("version=").map(|x| x.trim().to_string())).unwrap_or_default()
}

pub fn daemon_pid(ctx: &Ctx) -> Option<i64> {
    let pid = read1(&ctx.run.join("daemon.pid")).and_then(|x| x.parse::<i64>().ok())?;
    if pid <= 1 || !Path::new(&format!("/proc/{}", pid)).exists() { return None; }
    // PID 会被系统复用：必须确认它确实是 qcmon。
    let cmd = fs::read(format!("/proc/{}/cmdline", pid)).ok()?;
    let cmd = String::from_utf8_lossy(&cmd);
    if !cmd.contains("qcmon") { return None; }
    Some(pid)
}

pub fn hb_age(ctx: &Ctx) -> Option<i64> {
    let s = read1(&ctx.run.join("hb"))?;
    let t: i64 = s.split_whitespace().next()?.parse().ok()?;
    let up = uptime_secs() as i64;
    if up >= t { Some(up - t) } else { None }
}

pub fn snapshot(ctx: &Ctx, state: &State, zones: &[thermal::Zone]) -> String {
    let mut o = String::new();
    let model = prop("ro.product.model");
    let rom = prop("ro.build.display.id");
    let mut lines = Vec::new();
    lines.push(format!("Quick Charge {} | {}", module_version(ctx), crate::ctx::now_ts_short()));
    lines.push(format!("Device: {} | ROM: {} | kernel: {}", model, rom,
        cmd_out(&sysbin("uname"), &["-r"]).map(|x| String::from_utf8_lossy(&x.stdout).trim().to_string()).unwrap_or_default()));
    let daemon = if daemon_pid(ctx).is_some() { "running" } else { "missing" };
    let age = hb_age(ctx).map(|x| x.to_string()).unwrap_or_else(|| "?".into());
    lines.push(format!("Daemon: {} heartbeat={}s tick={}s log={}", daemon, age,
        state.get_int("tick", 15), state.get_int("log_level", 2)));
    let (_, real, src, why, emul) = thermal::read_real(ctx, zones);
    let bt = power::battery_temp(ctx);
    let (batt, cap, st, volt) = (power::ps_attr(ctx, "voltage_now").unwrap_or_else(|| "?".into()),
        power::capacity(ctx).map(|x| x.to_string()).unwrap_or_else(|| "?".into()),
        power::battery_status(ctx), power::voltage_now(ctx).map(|x| x.to_string()).unwrap_or_else(|| "?".into()));
    let proto = features::resolve_proto(ctx).0;
    lines.push(format!("Battery: {} {}% temp={}℃ voltage_raw={} protocol={} screen={}", st, cap,
        bt.map(|x| x.to_string()).unwrap_or_else(|| "?".into()), volt, proto,
        if features::screen_on(ctx) { "on" } else { "off" }));
    lines.push(format!("Thermal: mode={} target={} battery={} stop={}/{} core={} noncore={} | {} real={} src={} why={} emul={}",
        state.get_or("temp_mode", "static"), state.get_int_clamped("shell_temp", 30, 20, 33),
        state.get_or("batt_spoof", "30"), state.get_int("batt_stop", 0), state.get_int("batt_stop_chg", 0),
        state.get_or("core_temp", "36"), state.get_or("noncore_temp", "40"),
        zones.len(), real.map(|x| x.to_string()).unwrap_or_else(|| "?".into()), src, why, emul));
    lines.push(format!("Charging: UFCS={} active={} boost={} target_mA={} OVP={}/{} latch={} unlock={} cool={} cells={} scale={}%",
        state.get_or("ufcs_auto", "1"), if ctx.run.join("ufcs.lease").exists() { "on" } else { "off" },
        state.get_or("boost", "1"), state.get_int("boost_ma", 0), state.get_or("ovp_guard", "1"),
        state.get_int("ovp_mv", 4575), if ctx.run.join("ovp.hold").exists() { "held" } else { "off" },
        state.get_or("chg_unlock", "0"), state.get_or("cool_unlock", "1"),
        state.get_or("cells_mode", "auto"), state.get_int("power_scale", 100)));
    let hz = state.get_or("hz", "off");
    lines.push(format!("Display: target={} hard={} active={}Hz policy={} (Hz, not app FPS)", hz,
        state.get_or("hz_hard", "0"), features::hz_now(ctx).map(|x| x.to_string()).unwrap_or_else(|| "?".into()),
        features::hz_state_text(ctx, state)));
    if daemon_pid(ctx).is_none() { lines.push("! 未检测到守护进程，请核对启动状态。".into()); }
    if bt.is_none() { lines.push("! 当前无法读取电池温度。".into()); }
    if ctx.run.join("ovp.hold").exists() { lines.push("! 已触发电压保护锁存。".into()); }
    o.push_str(&lines.join("\n"));
    o.push('\n');
    o
}

fn clean(s: &str) -> String {
    let l = s.to_ascii_lowercase();
    for k in ["token", "authorization", "cookie", "password", "passwd", "secret", "imei", "imsi", "serialno", "android_id", "authkey", "http://", "https://", "bearer ", "github_pat_", "ghp_"] {
        if l.contains(k) {
            // 只隐藏敏感内容，保留时间戳和级别，保证报告里的 W/E 统计仍准确。
            let head: String = s.split_whitespace().take(3).collect::<Vec<_>>().join(" ");
            if head.is_empty() {
                return "[已隐藏可能含隐私的行]".into();
            }
            return format!("{} [已隐藏可能含隐私的内容]", head);
        }
    }
    let mut out = s.replace("/storage/emulated/", "[private]").replace("/sdcard/", "[private]").replace("/data/user/", "[private]");
    out = out.chars().map(|c| if c.is_control() { ' ' } else { c }).collect();
    if out.len() > 640 { "[长记录省略]".into() } else { out }
}

pub fn report(ctx: &Ctx, state: &State, zones: &[thermal::Zone]) -> String {
    let mut out = snapshot(ctx, state, zones);
    out.push_str("--- EVENTS ---\n");
    let mut lines = read_lines(&ctx.old_log);
    lines.extend(read_lines(&ctx.log_file));
    let mut ev: Vec<String> = Vec::new();
    for line in lines {
        if line.len() < 15 || !line.starts_with(|c: char| c.is_ascii_digit()) { continue; }
        if line.contains(" [env] state=") || line.contains(" [daemon] 摘要 ") || line.contains(" D [") { continue; }
        ev.push(clean(&line));
    }
    let mut warnings = 0;
    let mut errs: Vec<String> = Vec::new();
    let mut last_key = String::new();
    let mut recent: Vec<String> = Vec::new();
    let mut repeats = 0;
    for line in &ev {
        // 脱敏后的行可能含多字节字符，不能用固定字节偏移强切。
        let key = line.char_indices().nth(15).map(|(i, _)| &line[i..]).unwrap_or(line.as_str());
        let is_err = line.contains(" W [") || line.contains(" E [")
            || line.contains(" [W] [") || line.contains(" [E] [");
        if is_err { warnings += 1; if errs.last().map(|x| x != line).unwrap_or(true) { errs.push(line.clone()); } }
        if key == last_key && !(line.contains(" E [") || line.contains(" [E] [")) { repeats += 1; continue; }
        last_key = key.to_string();
        recent.push(line.clone());
    }
    out.push_str(&format!("\n[近期警告和错误] 共 {} 条，最多列出 12 条\n", warnings));
    for l in errs.iter().rev().take(12).rev() { out.push_str(l); out.push('\n'); }
    out.push_str(&format!("\n[事件时间线] 最近 {} 条，合并连续重复 {} 条\n", recent.len().min(100), repeats));
    if recent.is_empty() { out.push_str("暂无事件。请开启诊断日志并复现后再次导出。\n"); }
    for l in recent.iter().rev().take(100).rev() { out.push_str(l); out.push('\n'); }
    out.push_str("--- END QC ---\n");
    out
}

pub fn save_report(ctx: &Ctx, state: &State, zones: &[thermal::Zone]) -> Option<String> {
    let dir = Path::new("/sdcard/Download/QuickCharge");
    fs::create_dir_all(dir).ok()?;
    let now = crate::ctx::now_epoch();
    let t = crate::ctx::timestamp(now).replace(|c: char| !c.is_ascii_digit(), "");
    let path = dir.join(format!("QuickCharge-{}-{:05}.txt", t, std::process::id() % 100000));
    let text = report(ctx, state, zones);
    fs::write(&path, text).ok()?;
    Some(path.to_string_lossy().to_string())
}

pub fn logs(ctx: &Ctx, arg: Option<&str>) -> String {
    let mut lines = read_lines(&ctx.old_log);
    lines.extend(read_lines(&ctx.log_file));
    let mut out = Vec::new();
    if let Some(a) = arg {
        if let Ok(n) = a.parse::<usize>() {
            for l in lines.iter().rev().take(n).rev() { out.push(l.clone()); }
        } else if a == "boot" || a == "daemon" {
            for l in lines { if l.contains(&format!("[{}]", a)) { out.push(l); } }
        } else if a == "e" || a == "w" || a == "i" || a == "d" {
            let pat = format!(" {} [", a.to_ascii_uppercase());
            for l in lines { if l.contains(&pat) { out.push(l); } }
        } else {
            for l in lines.iter().rev().take(200).rev() { out.push(l.clone()); }
        }
    } else {
        for l in lines.iter().rev().take(200).rev() { out.push(l.clone()); }
    }
    out.join("\n")
}

fn txt_files(ctx: &Ctx) -> Vec<std::path::PathBuf> {
    let mut files: Vec<std::path::PathBuf> = fs::read_dir(&ctx.data).into_iter().flatten().flatten()
        .map(|e| e.path())
        .filter(|p| p.is_file() && p.extension().map(|x| x == "txt").unwrap_or(false))
        .collect();
    files.sort_by(|a, b| a.file_name().cmp(&b.file_name()));
    files
}

pub fn txt_dump(ctx: &Ctx) -> String {
    let files = txt_files(ctx);
    if files.is_empty() { return "未找到 txt 文件\n".into(); }
    let mut out = String::new();
    for p in files {
        let name = p.file_name().unwrap_or_default().to_string_lossy();
        let data = fs::read_to_string(&p).unwrap_or_else(|e| format!("<读取失败: {}>\n", e));
        out.push_str(&format!("===== {} =====\n", name));
        out.push_str(&data);
        if !data.ends_with('\n') { out.push('\n'); }
    }
    out
}

pub fn save_txt(ctx: &Ctx) -> Option<String> {
    let dir = Path::new("/sdcard/Download/QuickCharge");
    fs::create_dir_all(dir).ok()?;
    let now = crate::ctx::now_epoch();
    let t = crate::ctx::timestamp(now).replace(|c: char| !c.is_ascii_digit(), "");
    let path = dir.join(format!("QuickCharge-logs-{}-{:05}.txt", t, std::process::id() % 100000));
    fs::write(&path, txt_dump(ctx)).ok()?;
    Some(path.to_string_lossy().to_string())
}

pub fn zones_report(zones: &[thermal::Zone]) -> String {
    if zones.is_empty() { return "温区表为空：当前执行域读不到热区节点\n".into(); }
    let mut out = String::new();
    let mut core = 0;
    for z in zones {
        let name = z.path.file_name().unwrap_or_default().to_string_lossy();
        if not_temp(&z.ty) {
            out.push_str(&format!("{:<26} {:<8} {:<5} {}\n", if z.ty.is_empty() { "?" } else { &z.ty }, "非温度", "-", name));
            continue;
        }
        let cls = match class(&z.ty) { Class::Battery => "battery", Class::Shell => "shell", Class::Core => "core", Class::Board => "board", Class::Other => "other" };
        let mark = if in_scope(&z.ty, "core") { core += 1; "core" } else { "-" };
        out.push_str(&format!("{:<26} {:<8} {:<5} {}\n", if z.ty.is_empty() { "?" } else { &z.ty }, cls, mark, name));
    }
    let sentinel = thermal::pick_sentinel(zones).map(|i| zones[i].path.file_name().unwrap_or_default().to_string_lossy().to_string()).unwrap_or_else(|| "none".into());
    out.push_str(&format!("共 {} 个温区，core 候选 {} 个，哨兵 {}\n", zones.len(), core, sentinel));
    out
}

pub fn probe(ctx: &Ctx, state: &State, zones: &[thermal::Zone]) -> String {
    let mut o = String::new();
    o.push_str(&format!("== Quick Charge 现场自检 ==\n设备: {} {}\n", prop("ro.product.model"), prop("ro.soc.model")));
    o.push_str(&format!("模块: v{} | 平台: {:?}\n", module_version(ctx), power::platform(ctx).0));
    let (zone, real, src, why, emul) = thermal::read_real(ctx, zones);
    o.push_str(&format!("真实温度: {} = {}℃ ({}) {}\n", zone, real.map(|x| x.to_string()).unwrap_or_else(|| "?".into()), src, why));
    o.push_str(&format!("壳温状态: {}\n", if thermal::shell_state_file(ctx).ok { "ok" } else { "fail" }));
    let bcc = power::bcc_parse(ctx);
    o.push_str(&format!("bcc: ok={} v0={} v1={} ma={:?} cells={}\n", bcc.ok, bcc.v0, bcc.v1, bcc.ma,
        power::cells_resolve(ctx, state, bcc.v0, bcc.v1, None).cells));
    let pj = power::power_json(ctx, state);
    o.push_str(&format!("power: {}\n", pj.trim()));
    o.push_str(&format!("协议: {:?}\n", features::resolve_proto(ctx)));
    o.push_str(&features::uf_probe(ctx));
    o.push_str("电池温度节点:\n");
    for p in [
        ctx.ps.join("battery/temp"),
        ctx.ps.join("battery/batt_temp"),
        ctx.ps.join("battery/battery_temp"),
        ctx.ps.join("bms/temp"),
        ctx.ps.join("mtk-battery/temp"),
        ctx.ps.join("mtk-gauge/temp"),
        ctx.oplus_chg.join("batt_temp"),
        std::path::PathBuf::from("/sys/devices/virtual/oplus_chg/battery/batt_temp"),
    ] {
        if p.exists() {
            o.push_str(&format!("  {} = {}\n", p.display(), read1(&p).unwrap_or_else(|| "?".into())));
        }
    }
    for p in [ctx.ps.join("battery/uevent"), ctx.ps.join("bms/uevent"), ctx.oplus_chg.join("uevent")] {
        if let Ok(s) = fs::read_to_string(&p) {
            for line in s.lines() {
                if line.starts_with("TEMP=") || line.starts_with("POWER_SUPPLY_TEMP=") {
                    o.push_str(&format!("  {} -> {}\n", p.display(), line));
                }
            }
        }
    }
    if let Some(out) = cmd_out(&sysbin("dumpsys"), &["battery"]) {
        let s = String::from_utf8_lossy(&out.stdout);
        for line in s.lines() {
            if line.to_ascii_lowercase().contains("temperature") {
                o.push_str(&format!("BatteryManager: {}\n", line.trim()));
            }
        }
    }
    if let Some(out) = cmd_out(&sysbin("cmd"), &["battery", "get", "temp"]) {
        let s = String::from_utf8_lossy(&out.stdout).trim().to_string();
        let e = String::from_utf8_lossy(&out.stderr).trim().to_string();
        o.push_str(&format!("cmd battery get temp: ok={} out={} err={}\n", out.status.success(), s, e));
    }
    o.push_str(&format!("温区: {} 个；核心候选 {} 个\n", zones.len(), zones.iter().filter(|z| in_scope(&z.ty, "core")).count()));
    o
}

pub fn check(ctx: &Ctx, state: &State, zones: &[thermal::Zone]) -> String {
    let mut o = String::new();
    o.push_str("== Quick Charge 适配检查 ==\n");
    o.push_str(&format!("模块: v{} · {} / Android {}\n", module_version(ctx), prop("ro.soc.model"), prop("ro.build.version.release")));
    let readable = zones.iter().filter(|z| z.path.join("temp").is_file()).count();
    o.push_str(&format!("[{}] 温区 {} 个 · 可读 {} 个\n", if readable > 0 { "ok" } else { "--" }, zones.len(), readable));
    let sh = zones.iter().filter(|z| class(&z.ty) == Class::Shell).count();
    o.push_str(&format!("[{}] 壳温改写 shell-zone={} shell-temp={}\n", if sh > 0 || ctx.shell_temp.exists() { "ok" } else { "--" }, sh, if ctx.shell_temp.exists() { "yes" } else { "no" }));
    let cfg = crate::ctx::collect_files(&ctx.overrides).len();
    o.push_str(&format!("[{}] 配置改写 命中 {} 个\n", if cfg > 0 { "ok" } else { "--" }, cfg));
    let bcc = power::bcc_parse(ctx);
    o.push_str(&format!("[{}] 电池电流 bcc={} cells={}\n", if bcc.ok { "ok" } else { "--" }, bcc.ok, power::cells_resolve(ctx, state, bcc.v0, bcc.v1, None).cells));
    let (p, why) = features::resolve_proto(ctx);
    let proto_ok = p != "none" && p != "unknown";
    o.push_str(&format!("[{}] 协议 {}（{}）\n", if proto_ok { "ok" } else { "--" }, p, why));
    o.push_str(&format!("[{}] 平台 {}\n", if power::platform(ctx).0 == "other" { "--" } else { "ok" }, power::platform(ctx).0));
    o
}

pub fn tiers(ctx: &Ctx) -> String {
    let mut o = String::from("== 充电阶梯 / 限流节点 ==\n");
    let nodes = [
        ctx.ps.join("battery/charge_control_limit"), ctx.ps.join("battery/thermal_charging"),
        ctx.ps.join("battery/step_charging"), ctx.ps.join("battery/current_max"),
        ctx.oplus_chg.join("cool_down"), ctx.oplus_chg.join("thermal_charging"),
        ctx.oplus_chg.join("step_charging"), ctx.oplus_chg.join("bcc_current"),
        ctx.oplus_chg.join("bcc_max"), ctx.oplus_chg.join("normal_current_now"),
        ctx.oplus_chg.join("chg_current_max"),
    ];
    for p in nodes.iter() {
        if p.is_file() {
            let v = read1(p).unwrap_or_else(|| "?".into());
            o.push_str(&format!("{:<58} {}\n", p.display(), v));
        }
    }
    o
}
