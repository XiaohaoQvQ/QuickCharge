use crate::ctx::{read1, read_int, read_trim, run_cmd, sysbin, uptime_secs, write1, Ctx};
use crate::log;
use crate::power::{batt_temp_norm, battery_temp, temp_norm_zone};
use crate::state::State;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::process::Command;
use std::path::{Path, PathBuf};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Class { Battery, Shell, Core, Board, Other }

#[derive(Clone, Debug)]
pub struct Zone { pub path: PathBuf, pub ty: String }

fn lower(s: &str) -> String { s.to_ascii_lowercase() }

pub fn not_temp(ty: &str) -> bool {
    let t = lower(ty);
    t.contains("hw-trip") || t.contains("hw_trip") || t.contains("bcl-lvl") || t.contains("bcl_lvl")
        || t.contains("ibat-lvl") || t.contains("ibat_lvl") || t == "vbat" || t == "vbatt"
        || t.starts_with("vbat") || t.starts_with("vbatt")
}

pub fn class(ty: &str) -> Class {
    if ty.is_empty() { return Class::Other; }
    if not_temp(ty) { return Class::Other; }
    let t = lower(ty);
    if t.contains("batt") { return Class::Battery; }
    if t.starts_with("shell") || t.starts_with("back") || t.starts_with("case")
        || t.starts_with("skin") || t.starts_with("cover") || t.starts_with("frame")
    { return Class::Shell; }
    if t.contains("cpu") || t.contains("gpu") || t.contains("ddr") || t.contains("soc")
        || t.contains("mtktsap") || t.contains("mtktsabb") || t.starts_with("tzts")
        || t.starts_with("tsen_max") || (t.starts_with("ap") && t.chars().nth(2).map(|c| c.is_ascii_digit()).unwrap_or(false))
    { return Class::Core; }
    if t.contains("xo-therm") || t.contains("xtherm") || t.contains("pmic") || t.contains("charger")
        || t == "pa" || t.ends_with("_pa") || t.contains("board") || t.contains("sys-therm")
        || t.contains("mtktspa") || t.contains("mtktswmt") || t.contains("mtktsbtsmdpa")
        || t.contains("pm") && t.contains("_tz") || t.starts_with("pm") && t.contains("_tz")
    { return Class::Board; }
    Class::Other
}

pub fn hot_load(ty: &str) -> bool {
    let t = lower(ty);
    t.ends_with("pa") || t.ends_with("_pa") || t.contains("wifi") || t.contains("wlan")
        || t.contains("mtktswmt") || t.contains("mtktsbtsmdpa")
}

pub fn in_scope(ty: &str, scope: &str) -> bool {
    if not_temp(ty) { return false; }
    match scope {
        "core" => class(ty) == Class::Core,
        "batt" => class(ty) == Class::Battery && !hot_load(ty),
        "noncore" => {
            class(ty) != Class::Core && class(ty) != Class::Shell
                && class(ty) != Class::Battery && class(ty) != Class::Board && !hot_load(ty)
        }
        _ => true,
    }
}

pub fn scan_zones(ctx: &Ctx) -> Vec<Zone> {
    let mut out = Vec::new();
    let Ok(rd) = fs::read_dir(&ctx.thermal_dir) else { return out; };
    let mut entries: Vec<_> = rd.flatten().collect();
    entries.sort_by_key(|e| e.file_name());
    for e in entries {
        let n = e.file_name().to_string_lossy().to_string();
        if !n.starts_with("thermal_zone") { continue; }
        let p = e.path();
        if !p.is_dir() { continue; }
        if let Some(ty) = read1(&p.join("type")) {
            out.push(Zone { path: p, ty });
        }
    }
    out
}

pub fn zone_temp(z: &Zone) -> Option<i64> {
    temp_norm_zone(&read1(&z.path.join("temp"))?)
}

pub fn pick_batt_zone(zones: &[Zone]) -> Option<usize> {
    let mut best: Option<(i32, usize)> = None;
    for (i, z) in zones.iter().enumerate() {
        if class(&z.ty) != Class::Battery || hot_load(&z.ty) { continue; }
        if zone_temp(z).filter(|v| *v > 0).is_none() { continue; }
        let t = lower(&z.ty);
        let rank = if t == "battery" || t == "batt" { 0 }
            else if t.contains("therm") || t.contains("conn") || t.contains("chg") { 2 } else { 1 };
        if best.map(|(r, _)| rank < r).unwrap_or(true) {
            best = Some((rank, i));
            if rank == 0 { break; }
        }
    }
    best.map(|(_, i)| i)
}

pub fn pick_sentinel(zones: &[Zone]) -> Option<usize> {
    for pass in [Class::Battery, Class::Board, Class::Other] {
        for (i, z) in zones.iter().enumerate() {
            if class(&z.ty) != pass || hot_load(&z.ty) { continue; }
            if zone_temp(z).filter(|v| *v > 0).is_some() { return Some(i); }
        }
    }
    for (i, z) in zones.iter().enumerate() {
        if hot_load(&z.ty) && zone_temp(z).filter(|v| *v > 0).is_some() { return Some(i); }
    }
    None
}

fn sh(cmd: &str, args: &[&str]) -> bool {
    let p = format!("/system/bin/{}", cmd);
    let prog = if Path::new(&p).exists() { p.as_str() } else { cmd };
    run_cmd(prog, args).map(|o| o.status.success()).unwrap_or(false)
}

fn mount_bind(src: &Path, dst: &Path) -> bool {
    let s = src.to_string_lossy();
    let d = dst.to_string_lossy();
    let p = std::env::var("SD_MOUNT_BIN").unwrap_or_else(|_| {
        if Path::new("/system/bin/mount").exists() { "/system/bin/mount".into() } else { "mount".into() }
    });
    run_cmd(&p, &["-o", "bind", &s, &d]).map(|o| o.status.success()).unwrap_or(false)
        || run_cmd(&p, &["--bind", &s, &d]).map(|o| o.status.success()).unwrap_or(false)
}

fn umount_lazy(path: &Path) -> bool {
    let p = path.to_string_lossy();
    let u = std::env::var("SD_UMOUNT_BIN").unwrap_or_else(|_| {
        if Path::new("/system/bin/umount").exists() { "/system/bin/umount".into() } else { "umount".into() }
    });
    run_cmd(&u, &["-l", &p]).map(|o| o.status.success()).unwrap_or(false)
}

pub fn spoof_dir(ctx: &Ctx) -> (PathBuf, bool) {
    if let Ok(v) = std::env::var("SD_SPOOF_DIR") {
        if !v.is_empty() {
            let p = PathBuf::from(v);
            if fs::create_dir_all(&p).is_ok() {
                let _ = fs::set_permissions(&p, fs::Permissions::from_mode(0o700));
                return (p, true);
            }
        }
    }
    let p = PathBuf::from(std::env::var("SD_SPOOF_DEF").unwrap_or_else(|_| "/dev/qc".into()));
    if fs::create_dir_all(&p).is_ok() {
        let _ = fs::set_permissions(&p, fs::Permissions::from_mode(0o700));
        if p.is_dir() { return (p, true); }
    }
    (ctx.run.clone(), false)
}

pub fn spoof_file(ctx: &Ctx, z: &Zone) -> Option<PathBuf> {
    let b = z.path.file_name()?.to_string_lossy().to_string();
    let cand = [ctx.run.join(format!("{}.temp", b)), PathBuf::from("/dev/qc").join(format!("{}.temp", b))];
    if let Ok(v) = std::env::var("SD_SPOOF_DIR") {
        if !v.is_empty() {
            let p = PathBuf::from(v).join(format!("{}.temp", b));
            if p.is_file() { return Some(p); }
        }
    }
    cand.into_iter().find(|p| p.is_file())
}

fn mountinfo_has_prefix(ctx: &Ctx, target: &Path) -> bool {
    let mi = std::env::var("SD_MOUNTINFO").unwrap_or_else(|_| "/proc/self/mountinfo".into());
    let Ok(s) = fs::read_to_string(&mi) else { return false; };
    let mut ts: Vec<String> = vec![target.to_string_lossy().to_string()];
    if let Ok(c) = fs::canonicalize(target) {
        let cs = c.to_string_lossy().to_string();
        if !ts.contains(&cs) { ts.push(cs); }
    }
    let spdir = spoof_dir(ctx).0;
    let mut pfx: Vec<String> = Vec::new();
    for d in [&spdir, &ctx.run, &PathBuf::from("/dev/qc"), &PathBuf::from("/qc")] {
        let ds = d.to_string_lossy().trim_end_matches('/').to_string();
        if ds.is_empty() { continue; }
        let p = format!("{}/", ds);
        if !pfx.contains(&p) { pfx.push(p); }
        if let Some(rest) = ds.strip_prefix("/data/") { pfx.push(format!("/{}/", rest)); }
        if let Some(rest) = ds.strip_prefix("/dev/") { pfx.push(format!("/{}/", rest)); }
    }
    for line in s.lines() {
        let f: Vec<&str> = line.split_whitespace().collect();
        if f.len() < 6 { continue; }
        if !ts.iter().any(|t| f[4] == t) { continue; }
        let src = f[3];
        if pfx.iter().any(|p| src.starts_with(p)) { return true; }
    }
    false
}

fn unmount_ours(ctx: &Ctx, target: &Path) {
    if mountinfo_has_prefix(ctx, target) { umount_lazy(target); }
}

fn remove_spoof_files(ctx: &Ctx, base: &str) {
    let mut dirs = vec![ctx.run.clone(), PathBuf::from("/dev/qc"), PathBuf::from("/qc")];
    if let Ok(v) = std::env::var("SD_SPOOF_DIR") {
        if !v.is_empty() { dirs.push(PathBuf::from(v)); }
    }
    for d in dirs {
        let _ = fs::remove_file(d.join(format!("{}.temp", base)));
        let _ = fs::remove_file(d.join(format!("{}.real", base)));
    }
}

pub fn clear_scope(ctx: &Ctx, zones: &[Zone], scope: &str) {
    let list = ctx.run.join(format!("spoof.{}.list", scope));
    let mut left: Vec<PathBuf> = Vec::new();
    let push_left = |left: &mut Vec<PathBuf>, z: &PathBuf| {
        if !left.iter().any(|x| x == z) { left.push(z.clone()); }
    };
    if let Ok(s) = fs::read_to_string(&list) {
        for line in s.lines() {
            let z = PathBuf::from(line.trim());
            if z.as_os_str().is_empty() { continue; }
            let target = z.join("temp");
            if mountinfo_has_prefix(ctx, &target) {
                unmount_ours(ctx, &target);
                if mountinfo_has_prefix(ctx, &target) {
                    push_left(&mut left, &z);
                    continue;
                }
            }
            if let Some(b) = z.file_name() {
                remove_spoof_files(ctx, &b.to_string_lossy());
            }
        }
    }
    // 保险：按作用域再扫一遍；仍挂着的节点保留清单，避免丢失真实值与挂载关系
    for z in zones {
        if !in_scope(&z.ty, scope) { continue; }
        let target = z.path.join("temp");
        let mut keep = false;
        if mountinfo_has_prefix(ctx, &target) {
            unmount_ours(ctx, &target);
            if mountinfo_has_prefix(ctx, &target) { keep = true; }
        }
        if keep { push_left(&mut left, &z.path); continue; }
        if let Some(b) = z.path.file_name() {
            remove_spoof_files(ctx, &b.to_string_lossy());
        }
    }
    let pslist = ctx.run.join("spoof.battps.list");
    let mut ps_left = false;
    let mut ue_left = false;
    if scope == "batt" {
        clear_battery_namespaces(ctx);
        if ctx.run.join("cmd.batt").exists() { cmd_reset_battery(ctx); }
        let _ = fs::remove_file(ctx.run.join("spoof.battns.list"));
        let mut ps_keep: Vec<PathBuf> = Vec::new();
        if let Ok(s) = fs::read_to_string(&pslist) {
            for line in s.lines() {
                let n = PathBuf::from(line.trim());
                if n.as_os_str().is_empty() { continue; }
                if mountinfo_has_prefix(ctx, &n) {
                    unmount_ours(ctx, &n);
                    if mountinfo_has_prefix(ctx, &n) {
                        ps_left = true;
                        if !ps_keep.iter().any(|x| x == &n) { ps_keep.push(n); }
                        continue;
                    }
                }
                let name = ps_name_str(&n.to_string_lossy());
                remove_spoof_files(ctx, &format!("ps_{}", name));
            }
        }
        if ps_left {
            let mut out = String::new();
            for p in &ps_keep { out.push_str(&format!("{}\n", p.display())); }
            let _ = fs::write(&pslist, out);
        } else {
            let _ = fs::remove_file(&pslist);
        }
        let ulist = ctx.run.join("spoof.battuevent.list");
        let mut ukeep: Vec<PathBuf> = Vec::new();
        if let Ok(s) = fs::read_to_string(&ulist) {
            for line in s.lines() {
                let t = PathBuf::from(line.trim());
                if t.as_os_str().is_empty() { continue; }
                if mountinfo_has_prefix(ctx, &t) {
                    unmount_ours(ctx, &t);
                    if mountinfo_has_prefix(ctx, &t) {
                        ue_left = true;
                        if !ukeep.iter().any(|x| x == &t) { ukeep.push(t); }
                    }
                }
            }
        }
        if ue_left {
            let mut out = String::new();
            for p in &ukeep { out.push_str(&format!("{}\n", p.display())); }
            let _ = fs::write(&ulist, out);
        } else {
            let _ = fs::remove_file(&ulist);
            let _ = fs::remove_file(ctx.run.join("uevent.battery.orig"));
            let _ = fs::remove_file(ctx.run.join("uevent.battery.temp"));
        }
    }
    if left.is_empty() {
        let _ = fs::remove_file(&list);
    } else {
        let mut out = String::new();
        for p in &left { out.push_str(&format!("{}\n", p.display())); }
        let _ = fs::write(&list, out);
    }
    if left.is_empty() && !ps_left && !ue_left {
        let _ = fs::remove_file(ctx.run.join(format!("spoof.applied.{}", scope)));
        if scope == "batt" { notify_battery(ctx); }
    } else {
        log::warn(ctx, "thermal", &format!("撤销 {} 伪装仍有 {} 条未恢复，保留记录", scope, left.len() + if ps_left { 1 } else { 0 }));
    }
    log::info(ctx, "thermal", &format!("撤销 {} 伪装", scope));
}

pub fn clear_all(ctx: &Ctx, zones: &[Zone]) {
    for scope in ["core", "noncore", "batt"] { clear_scope(ctx, zones, scope); }
    for z in zones {
        let t = z.path.join("temp");
        unmount_ours(ctx, &t);
    }
    for ent in fs::read_dir(&ctx.run).into_iter().flatten().flatten() {
        let n = ent.file_name().to_string_lossy().to_string();
        if n.ends_with(".temp") || n.ends_with(".real") || n.starts_with("spoof.") || n == "uevent.battery.orig"
            || (n.starts_with("ns.") && n.ends_with(".done")) || n == "cmd.batt" {
            let _ = fs::remove_file(ent.path());
        }
    }
    let dev = PathBuf::from("/dev/qc");
    if let Ok(rd) = fs::read_dir(&dev) {
        for e in rd.flatten() {
            if e.file_name().to_string_lossy().ends_with(".temp") { let _ = fs::remove_file(e.path()); }
        }
    }
}

fn ps_name_str(p: &str) -> String {
    if p.ends_with("/power_supply/battery/temp") { "power_supply_battery_temp".into() }
    else if p.ends_with("/power_supply/bms/temp") { "power_supply_bms_temp".into() }
    else if p.ends_with("/power_supply/mtk-battery/temp") { "power_supply_mtk_battery_temp".into() }
    else if p.ends_with("/power_supply/mtk-gauge/temp") { "power_supply_mtk_gauge_temp".into() }
    else if p.ends_with("/oplus_chg/battery/batt_temp") { "oplus_chg_battery_batt_temp".into() }
    else {
        let mut out = String::new();
        for c in p.chars() { out.push(if c == '/' || c == '.' { '_' } else { c }); }
        out.trim_start_matches("sys_class_").trim_start_matches("_sys_class_").to_string()
    }
}

fn write_temp_file(ctx: &Ctx, name: &str, val: i64) -> Option<PathBuf> {
    let (dir, _) = spoof_dir(ctx);
    let mut p = dir.join(format!("{}.temp", name));
    let mut ok = fs::write(&p, format!("{}\n", val)).is_ok();
    if !ok {
        p = ctx.run.join(format!("{}.temp", name));
        ok = fs::write(&p, format!("{}\n", val)).is_ok();
    }
    if !ok { return None; }
    let _ = fs::set_permissions(&p, fs::Permissions::from_mode(0o644));
    Some(p)
}

fn battery_uevent_real_path(ctx: &Ctx) -> Option<PathBuf> {
    let p = fs::canonicalize(ctx.ps.join("battery")).ok()?;
    Some(p.join("uevent"))
}

fn notify_battery(ctx: &Ctx) {
    // 注意：/sys/class/power_supply/battery/uevent 可能已经被我们 bind 成合成文件，
    // 不能往它写 "change"（会覆盖内容）；要写真实 devices 路径。
    let target = ctx.ps.join("battery/uevent");
    let synthetic = mountinfo_has_prefix(ctx, &target);
    let mut paths = vec![ctx.ps.join("bms/uevent"), ctx.oplus_chg.join("uevent")];
    if !synthetic {
        if let Some(real) = battery_uevent_real_path(ctx) {
            if real != target { paths.push(real); }
        }
    }
    for p in paths {
        if p.is_file() { let _ = write1(&p, "change"); }
    }
}

fn render_battery_uevent(ctx: &Ctx, backup: &str, celsius: i64) -> String {
    let dir = ctx.ps.join("battery");
    let mut out = String::new();
    let mut has_temp = false;
    for line in backup.lines() {
        let Some((k, v)) = line.split_once('=') else {
            out.push_str(line); out.push('\n'); continue;
        };
        let mut val = v.to_string();
        if k == "POWER_SUPPLY_TEMP" || k == "TEMP" {
            has_temp = true;
            val = (celsius * 10).to_string();
        } else if let Some(fname) = k.strip_prefix("POWER_SUPPLY_") {
            let f = fname.to_ascii_lowercase();
            if let Some(cur) = read1(&dir.join(&f)) { val = cur; }
        }
        out.push_str(k); out.push('='); out.push_str(&val); out.push('\n');
    }
    // 某些设备的 battery/uevent 原本没有 TEMP 行；只替换不插入会让 healthd 继续读到 0。
    if !has_temp {
        out.push_str(&format!("POWER_SUPPLY_TEMP={}\n", celsius * 10));
    }
    out
}

fn apply_batt_uevent(ctx: &Ctx, celsius: i64) -> bool {
    let target = ctx.ps.join("battery/uevent");
    if !target.is_file() { return false; }
    let backup_path = ctx.run.join("uevent.battery.orig");
    if !backup_path.is_file() {
        // 已经挂着合成 uevent 但没有备份，说明备份丢了；不能再把合成内容当原始内容保存
        if mountinfo_has_prefix(ctx, &target) { return false; }
        let Ok(s) = fs::read_to_string(&target) else { return false; };
        if s.trim().is_empty() { return false; }
        let _ = fs::write(&backup_path, &s);
    }
    let Ok(backup) = fs::read_to_string(&backup_path) else { return false; };
    let text = render_battery_uevent(ctx, &backup, celsius);
    let (dir, _) = spoof_dir(ctx);
    let mut tf = dir.join("uevent.battery.temp");
    if fs::write(&tf, &text).is_err() {
        tf = ctx.run.join("uevent.battery.temp");
        if fs::write(&tf, &text).is_err() { return false; }
    }
    let _ = fs::set_permissions(&tf, fs::Permissions::from_mode(0o644));
    umount_lazy(&target);
    if mount_bind(&tf, &target) {
        let _ = fs::write(ctx.run.join("spoof.battuevent.list"), format!("{}\n", target.display()));
        let ns_path = ctx.run.join("spoof.battns.list");
        let mut ns = fs::read_to_string(&ns_path).unwrap_or_default();
        ns.push_str(&format!("{}|{}\n", target.display(), tf.display()));
        let _ = fs::write(&ns_path, ns);
        log::info(ctx, "thermal", &format!("电池 uevent TEMP -> {}（{}）", celsius, target.display()));
        notify_battery(ctx);
        true
    } else {
        log::warn(ctx, "thermal", &format!("电池 uevent 挂载失败 {}", target.display()));
        false
    }
}

fn ns_run(pid: i32, mount: bool, src: Option<&str>, target: &str) -> Result<(), String> {
    let mut base = vec!["-t".to_string(), pid.to_string(), "-m".to_string()];
    if mount {
        base.extend(["/system/bin/mount", "-o", "bind", src.unwrap_or(""), target].iter().map(|x| x.to_string()));
    } else {
        base.extend(["/system/bin/umount", target].iter().map(|x| x.to_string()));
    }
    let mut candidates: Vec<(String, Vec<String>)> = Vec::new();
    candidates.push((sysbin("nsenter"), base.clone()));
    let with_applet = |app: &str| {
        let mut a = vec![app.to_string()];
        a.extend(base.clone());
        a
    };
    if Path::new("/system/bin/toybox").exists() {
        candidates.push(("/system/bin/toybox".to_string(), with_applet("nsenter")));
    }
    for bb in ["/data/adb/magisk/busybox", "/data/adb/ksu/bin/busybox"] {
        if Path::new(bb).exists() { candidates.push((bb.to_string(), with_applet("nsenter"))); }
    }
    let mut last = String::new();
    for (prog, args) in candidates {
        match crate::ctx::run_timeout(&prog, &args, 3) {
            Some(o) if o.status.success() => return Ok(()),
            Some(o) => {
                let e = String::from_utf8_lossy(&o.stderr).trim().to_string();
                let e2 = String::from_utf8_lossy(&o.stdout).trim().to_string();
                last = if !e.is_empty() { e } else if !e2.is_empty() { e2 } else { format!("{} 退出码 {:?}", prog, o.status.code()) };
            }
            None => last = format!("{}: 执行超时或无法启动", prog),
        }
    }
    Err(last)
}

fn ns_mount(pid: i32, src: &str, target: &str) -> Result<(), String> {
    ns_run(pid, true, Some(src), target)
}

fn ns_umount(pid: i32, target: &str) -> Result<(), String> {
    ns_run(pid, false, None, target)
}

fn ns_data_source(ctx: &Ctx, src: &str) -> Option<PathBuf> {
    let name = Path::new(src).file_name()?.to_string_lossy().to_string();
    let dst = ctx.run.join(format!("ns_{}", name));
    fs::copy(src, &dst).ok()?;
    let _ = fs::set_permissions(&dst, fs::Permissions::from_mode(0o644));
    Some(dst)
}

fn battery_shell(ctx: &Ctx, args: &[&str]) -> Result<String, String> {
    let mut candidates = vec![
        (sysbin("cmd"), vec!["battery".to_string()]),
        (sysbin("dumpsys"), vec!["battery".to_string()]),
    ];
    let mut last = String::new();
    for (prog, mut a) in candidates.drain(..) {
        a.extend(args.iter().map(|x| x.to_string()));
        match run_cmd(&prog, &a.iter().map(|x| x.as_str()).collect::<Vec<_>>()) {
            Some(o) if o.status.success() => return Ok(prog),
            Some(o) => {
                let e = String::from_utf8_lossy(&o.stderr).trim().to_string();
                let o2 = String::from_utf8_lossy(&o.stdout).trim().to_string();
                last = format!("{} 退出码 {:?} stderr={} stdout={}", prog, o.status.code(), e, o2);
            }
            None => last = format!("{} 无法执行", prog),
        }
    }
    Err(last)
}

fn cmd_reset_battery(ctx: &Ctx) {
    let _ = battery_shell(ctx, &["reset"]);
    let _ = fs::remove_file(ctx.run.join("cmd.batt"));
}

fn proc_cmd(pid: i32) -> String {
    let s = fs::read(format!("/proc/{}/cmdline", pid)).ok()
        .map(|b| String::from_utf8_lossy(&b).replace('\0', " ").trim().to_string())
        .unwrap_or_default();
    let mut t: String = s.chars().take(180).collect();
    if s.chars().count() > 180 { t.push('…'); }
    t
}

fn proc_argv0(pid: i32) -> String {
    fs::read(format!("/proc/{}/cmdline", pid)).ok()
        .and_then(|b| b.split(|c| *c == 0).next().map(|x| String::from_utf8_lossy(x).to_string()))
        .unwrap_or_default()
}

fn is_health_core(argv0: &str) -> bool {
    let s = argv0.to_lowercase();
    s.contains("system_server")
        || s.contains("health-service")
        || s.contains("healthd")
        || s.contains("android.hardware.health")
        || s.contains("syshealthmon")
        || (s.starts_with("/vendor/bin/hw/") && s.contains("health"))
        || (s.starts_with("/system/bin/") && s.contains("health"))
}

fn is_health_target(argv0: &str) -> bool {
    let s = argv0.to_lowercase();
    is_health_core(argv0)
        || s.contains("plusplusbattery")
        || s.contains("omarea")
        || s.contains("zygote")
}

fn health_target_pids() -> Vec<i32> {
    let mut out = Vec::new();
    let me = std::process::id() as i32;
    let Ok(rd) = fs::read_dir("/proc") else { return out; };
    for e in rd.flatten() {
        let name = e.file_name().to_string_lossy().to_string();
        let Ok(pid) = name.parse::<i32>() else { continue; };
        if pid == me { continue; }
        let argv0 = proc_argv0(pid);
        if is_health_target(&argv0) { out.push(pid); }
    }
    out
}

pub fn battery_manager_temp(ctx: &Ctx) -> Option<i64> {
    let _ = ctx;
    let out = run_cmd(&sysbin("dumpsys"), &["battery"])?;
    let s = String::from_utf8_lossy(&out.stdout);
    for line in s.lines() {
        let t = line.trim();
        if let Some(rest) = t.strip_prefix("temperature:") {
            if let Ok(v) = rest.trim().parse::<i64>() { return Some(v); }
        }
    }
    None
}

pub fn health_core_present() -> bool {
    let me = std::process::id() as i32;
    let Ok(rd) = fs::read_dir("/proc") else { return false; };
    for e in rd.flatten() {
        let name = e.file_name().to_string_lossy().to_string();
        let Ok(pid) = name.parse::<i32>() else { continue; };
        if pid == me { continue; }
        if is_health_core(&proc_argv0(pid)) { return true; }
    }
    false
}

/// 有些设备的 healthd/health HAL 在独立 mount namespace 中启动，root namespace 里
/// 的 bind mount 它看不到。这里尝试用 nsenter 把电池 temp/uevent 挂进 health、系统服务
/// 和电池 App 的 mount namespace。没有 nsenter 或 SELinux 拒绝时只记录日志。
pub fn mirror_battery_to_namespaces(ctx: &Ctx) -> bool {
    let list = ctx.run.join("spoof.battns.list");
    let Ok(s) = fs::read_to_string(&list) else { return false; };
    let maps: Vec<(String, String)> = s.lines().filter_map(|l| l.split_once('|'))
        .map(|(a, b)| (a.trim().to_string(), b.trim().to_string())).collect();
    if maps.is_empty() { return false; }
    let pids = health_target_pids();
    if pids.is_empty() { log::warn(ctx, "thermal", "命名空间目标为空，未找到 health/system_server/zygote/App 进程"); return false; }
    let mut any = false;
    let mut found_health = false;
    for pid in pids {
        // 先识别目标进程，再判断是否已经挂过。
        // 旧顺序是先看 marker 再识别 health，导致已挂载的 health/system_server 被
        // continue 跳过后 found_health 仍为 false，每 60 秒误报“没有 health/system_server”。
        let is_core = is_health_core(&proc_argv0(pid));
        if is_core { found_health = true; }
        let marker = ctx.run.join(format!("ns.{}.done", pid));
        if marker.exists() {
            if is_core { any = true; }
            continue;
        }
        let mut all = true;
        for (target, src) in &maps {
            match ns_mount(pid, src, target) {
                Ok(_) => {
                    if is_core && (target.ends_with("/battery/temp") || target.ends_with("/battery/uevent")) { any = true; }
                    log::info(ctx, "thermal", &format!("命名空间挂载 pid={} cmd={} {} -> {}", pid, proc_cmd(pid), src, target));
                }
                Err(first_err) => {
                    let mut ok2 = false;
                    let mut err = first_err;
                    if let Some(ds) = ns_data_source(ctx, src) {
                        match ns_mount(pid, &ds.to_string_lossy(), target) {
                            Ok(_) => {
                                if is_core && (target.ends_with("/battery/temp") || target.ends_with("/battery/uevent")) { any = true; }
                                log::info(ctx, "thermal", &format!("命名空间挂载(数据路径) pid={} cmd={} {} -> {}", pid, proc_cmd(pid), ds.display(), target));
                                ok2 = true;
                            }
                            Err(e) => err = e,
                        }
                    }
                    if !ok2 {
                        all = false;
                        log::warn(ctx, "thermal", &format!("命名空间挂载失败 pid={} cmd={} {} -> {}: {}", pid, proc_cmd(pid), src, target, err));
                    }
                }
            }
        }
        if all { let _ = fs::write(&marker, ""); }
    }
    if !found_health { log::warn(ctx, "thermal", "命名空间目标中没有 health/system_server 进程"); }
    any
}

fn clear_battery_namespaces(ctx: &Ctx) {
    let list = ctx.run.join("spoof.battns.list");
    let Ok(s) = fs::read_to_string(&list) else { return; };
    let targets: Vec<String> = s.lines().filter_map(|l| l.split_once('|'))
        .map(|(a, _)| a.trim().to_string()).collect();
    if targets.is_empty() { return; }
    for pid in health_target_pids() {
        for target in &targets { let _ = ns_umount(pid, target); }
        let _ = fs::remove_file(ctx.run.join(format!("ns.{}.done", pid)));
    }
}

pub fn refresh_battery_uevent(ctx: &Ctx) {
    let backup_path = ctx.run.join("uevent.battery.orig");
    let Ok(backup) = fs::read_to_string(&backup_path) else { return; };
    let Ok(cs) = read1(&ctx.run.join("spoof.applied.batt")).unwrap_or_default().parse::<i64>() else { return; };
    let target = ctx.ps.join("battery/uevent");
    if !mountinfo_has_prefix(ctx, &target) { return; }
    let text = render_battery_uevent(ctx, &backup, cs);
    let (dir, _) = spoof_dir(ctx);
    let mut tf = dir.join("uevent.battery.temp");
    if !tf.is_file() { tf = ctx.run.join("uevent.battery.temp"); }
    if fs::write(&tf, &text).is_ok() {
        let _ = fs::set_permissions(&tf, fs::Permissions::from_mode(0o644));
        let ns_copy = ctx.run.join("ns_uevent.battery.temp");
        if ns_copy.exists() { let _ = fs::write(&ns_copy, &text); }
        notify_battery(ctx);
    }
}

pub fn apply(ctx: &Ctx, zones: &[Zone], scope: &str, celsius: i64) -> bool {
    if !(20..=100).contains(&celsius) {
        log::err(ctx, "thermal", &format!("伪温度超出范围: {}", celsius));
        return false;
    }
    if scope == "batt" && celsius > 45 {
        log::err(ctx, "thermal", &format!("电池伪装超出范围: {}", celsius));
        return false;
    }
    let list = ctx.run.join(format!("spoof.{}.list", scope));
    let mut list_s = String::new();
    let mut n = 0i64;
    // 哨兵必须和 read_real()/battery_temp() 优先使用的电池温区一致，
    // 否则真实值来自一个温区、系统伪装/电池监测来自另一个温区。
    let sentinel = pick_batt_zone(zones).or_else(|| pick_sentinel(zones));
    for (zi, z) in zones.iter().enumerate() {
        if !in_scope(&z.ty, scope) { continue; }
        // 哨兵温区始终保留真实值，包括 batt 范围；否则电池真实温度只剩
        // 启动时的静态备份，UI/温控会长期停在旧值。
        if sentinel == Some(zi) { continue; }
        let tp = z.path.join("temp");
        let Some(raw) = read1(&tp) else { continue; };
        let first = raw.split('.').next().unwrap_or(&raw).parse::<i64>().unwrap_or(0);
        let ctx_name = z.path.file_name().unwrap_or_default().to_string_lossy().to_string();
        let bak = ctx.run.join(format!("{}.real", ctx_name));
        if !bak.is_file() {
            let _ = write1(&bak, &raw);
        }
        let val = if first >= 2000 { celsius * 1000 } else if first >= 150 { celsius * 10 } else { celsius };
        let Some(tf) = write_temp_file(ctx, &ctx_name, val) else { continue; };
        umount_lazy(&tp);
        if mount_bind(&tf, &tp) {
            n += 1;
            list_s.push_str(&format!("{}\n", z.path.display()));
        } else {
            log::warn(ctx, "thermal", &format!("挂载失败: {}", z.path.display()));
        }
    }
    let mut ps_ok = false;
    if scope == "batt" {
        ps_ok = apply_batt_ps(ctx, celsius);
        if ps_ok { n += 1; }
        if apply_batt_uevent(ctx, celsius) { n += 1; }
    }
    let _ = fs::write(&list, list_s);
    if n > 0 {
        let _ = fs::write(ctx.run.join(format!("spoof.applied.{}", scope)), format!("{}\n", celsius));
        if scope == "batt" {
            notify_battery(ctx);
            let _ns_ok = mirror_battery_to_namespaces(ctx);
            // 已回滚 cmd battery set temp 兜底：保留 namespace 温度注入，
            // 让 BatteryService 保持原生更新。health HAL 读不到时温度由系统显示 0。
        }
        log::info(ctx, "thermal", &format!("伪装 {} → {}℃，命中 {}", scope, celsius, n));
        true
    } else {
        let _ = fs::remove_file(ctx.run.join(format!("spoof.applied.{}", scope)));
        false
    }
}

fn apply_batt_ps(ctx: &Ctx, celsius: i64) -> bool {
    let real = battery_temp(ctx).unwrap_or(0);
    let nodes = [
        ctx.ps.join("battery/temp"),
        ctx.ps.join("battery/batt_temp"),
        ctx.ps.join("battery/battery_temp"),
        ctx.ps.join("bms/temp"),
        ctx.ps.join("mtk-battery/temp"),
        ctx.ps.join("mtk-gauge/temp"),
        ctx.oplus_chg.join("batt_temp"),
        PathBuf::from("/sys/devices/virtual/oplus_chg/battery/batt_temp"),
    ];
    let list_path = ctx.run.join("spoof.battps.list");
    let ns_path = ctx.run.join("spoof.battns.list");
    let mut ls = String::new();
    let mut ns = String::new();
    let mut ok = false;
    for n in nodes {
        if !n.is_file() { continue; }
        let Some(raws) = read1(&n) else { continue; };
        let Ok(raw) = raws.parse::<i64>() else { continue; };
        let name = ps_name_str(&n.to_string_lossy());
        let bak = ctx.run.join(format!("ps_{}.real", name));
        let raw_real = read1(&bak).and_then(|x| x.parse::<i64>().ok()).unwrap_or(raw);
        // 原版：无法用 real 判断单位时，按原始值大小兜底；不能默认成毫摄氏度。
        // 否则原始值为 0/较小的 deci 节点会被写成 30000，第三方电池 App 可能显示 0。
        let mut unit: Option<i32> = None; // 0=mc,1=d1,2=c
        if real > 0 {
            if (raw_real - real * 1000).abs() <= 3000 { unit = Some(0); }
            else if (raw_real - real * 10).abs() <= 30 { unit = Some(1); }
            else if (raw_real - real).abs() <= 3 { unit = Some(2); }
        }
        let unit = unit.unwrap_or(if raw_real >= 1000 { 0 } else { 1 });
        let val = match unit { 0 => celsius * 1000, 2 => celsius, _ => celsius * 10 };
        log::info(ctx, "thermal", &format!(
            "PS温度 {} raw={} raw_real={} real={} unit={} -> {}",
            n.display(), raw, raw_real, real, unit, val
        ));
        let Some(tf) = write_temp_file(ctx, &format!("ps_{}", name), val) else { continue; };
        if !bak.is_file() { let _ = write1(&bak, &raw_real.to_string()); }
        umount_lazy(&n);
        if mount_bind(&tf, &n) {
            log::info(ctx, "thermal", &format!("PS温度挂载 {} -> {}", n.display(), val));
            ls.push_str(&format!("{}\n", n.display()));
            ns.push_str(&format!("{}|{}\n", n.display(), tf.display()));
            ok = true;
        } else {
            log::warn(ctx, "thermal", &format!("PS温度挂载失败 {}", n.display()));
        }
    }
    let _ = fs::write(&list_path, ls);
    let _ = fs::write(&ns_path, ns);
    ok
}

pub fn batt_off(ctx: &Ctx, zones: &[Zone]) -> bool {
    clear_scope(ctx, zones, "batt");
    true
}

#[derive(Clone, Default)]
pub struct ShellState { pub ok: bool, pub why: String, pub fmt: String, pub max: String }

fn shell_fmt(ctx: &Ctx) -> String {
    let f = ctx.run.join("shell.fmt");
    if let Some(v) = read1(&f) {
        if ["idx", "name", "plain", "none"].contains(&v.as_str()) { return v; }
    }
    let first = fs::read_to_string(&ctx.shell_temp).ok().and_then(|s| s.lines().next().map(|x| x.to_string())).unwrap_or_default();
    let fmt = if first.is_empty() { "none" }
        else if first.contains(':') { "name" }
        else if first.split_whitespace().count() >= 2 && first.chars().any(|c| c.is_ascii_digit()) { "idx" }
        else if first.chars().any(|c| c.is_ascii_digit()) { "plain" }
        else { "none" };
    let _ = fs::write(&f, format!("{}\n", fmt));
    fmt.into()
}

fn shell_write_proc(ctx: &Ctx, ms: i64, fmt: &str) -> bool {
    if !ctx.shell_temp.exists() { return false; }
    let s = match fmt {
        "name" => {
            let mut s = String::new();
            for n in ["shell_front", "shell_frame", "shell_back"] { s.push_str(&format!("{}:{}\n", n, ms)); }
            s
        }
        "plain" => format!("{}\n", ms),
        _ => {
            let mut s = String::new();
            for i in 0..10 { s.push_str(&format!("{} {}\n", i, ms)); }
            s
        }
    };
    fs::write(&ctx.shell_temp, s).is_ok()
}

fn shell_clear_proc(ctx: &Ctx, fmt: &str) -> bool {
    if !ctx.shell_temp.exists() { return false; }
    let s = match fmt {
        "name" => {
            let cur = fs::read_to_string(&ctx.shell_temp).unwrap_or_default();
            let mut out = String::new();
            for line in cur.lines() {
                let n = line.split(':').next().unwrap_or(line);
                out.push_str(&format!("{}:0\n", n));
            }
            if out.is_empty() { out = "0\n".into(); }
            out
        }
        "plain" => "0\n".into(),
        _ => {
            let mut out = String::new();
            for i in 0..10 { out.push_str(&format!("{} 0\n", i)); }
            out
        }
    };
    fs::write(&ctx.shell_temp, s).is_ok()
}

pub fn shell_apply(ctx: &Ctx, zones: &[Zone], celsius: i64) -> ShellState {
    let fmt = shell_fmt(ctx);
    let mut st = ShellState { ok: false, why: format!("{:?}", "none"), fmt: fmt.clone(), max: "-".into() };
    if celsius < 0 || celsius > 100 { st.why = "bad".into(); return st; }
    let shell_zones: Vec<&Zone> = zones.iter().filter(|z| class(&z.ty) == Class::Shell).collect();
    if celsius == 0 {
        for z in &shell_zones {
            let p = z.path.join("emul_temp");
            if p.exists() { let _ = write1(&p, "0"); }
        }
        if ctx.shell_temp.exists() { shell_clear_proc(ctx, &fmt); }
        st.ok = true; st.why = "off".into();
        let _ = fs::write(ctx.run.join("shell.state"), format!("ok=1 why=off fmt={} up={} max=-\n", fmt, uptime_secs()));
        return st;
    }
    let ms = celsius * 1000;
    let mut any = false;
    for z in &shell_zones {
        let p = z.path.join("emul_temp");
        if p.exists() && write1(&p, &ms.to_string()) { any = true; }
    }
    if ctx.shell_temp.exists() && shell_write_proc(ctx, ms, &fmt) { any = true; }
    let mut max: Option<i64> = None;
    let mut verified = false;
    for z in &shell_zones {
        if let Some(v) = read1(&z.path.join("temp")).and_then(|x| temp_norm_zone(&x)) {
            max = Some(max.map(|m| m.max(v)).unwrap_or(v));
            if (v - celsius).abs() <= 2 { verified = true; }
        }
    }
    if ctx.shell_temp.exists() {
        let s = fs::read_to_string(&ctx.shell_temp).unwrap_or_default();
        for line in s.lines() {
            let v = line.rsplit(|c| c == ':' || c == ' ').next().unwrap_or("");
            if let Ok(n) = v.parse::<i64>() {
                let c = if n >= 1000 { n / 1000 } else { n };
                max = Some(max.map(|m| m.max(c)).unwrap_or(c));
                if (c - celsius).abs() <= 2 { verified = true; }
            }
        }
    }
    // 原版只要 shell 温区或 /proc/shell-temp 任意一个来源回读匹配就算成功。
    // 不能取所有来源的最大值再比较，否则 /proc 已写入 30 但某个 shell 温区
    // 仍读 36 时会误报“写入失败”。
    st.ok = any && verified;
    st.why = if !any { "no_node".into() } else if st.ok { "ok".into() } else { "no_effect".into() };
    st.max = max.map(|v| v.to_string()).unwrap_or_else(|| "-".into());
    let _ = fs::write(ctx.run.join("shell.state"), format!("ok={} why={} fmt={} up={} max={}\n",
        if st.ok { 1 } else { 0 }, st.why, fmt, uptime_secs(), st.max));
    st
}

pub fn shell_target(state: &State) -> i64 {
    state.get_int_clamped("shell_temp", 30, 20, 33)
}

pub fn pick_sentinel_temp(ctx: &Ctx, zones: &[Zone]) -> Option<(String, i64)> {
    if let Some(i) = pick_batt_zone(zones) {
        let z = &zones[i];
        if let Some(raw) = read1(&ctx.run.join(format!("{}.real", z.path.file_name().unwrap_or_default().to_string_lossy()))) {
            if let Some(v) = temp_norm_zone(&raw) { return Some((z.path.file_name().unwrap_or_default().to_string_lossy().to_string(), v)); }
        }
        if let Some(v) = zone_temp(z) { return Some((z.path.file_name().unwrap_or_default().to_string_lossy().to_string(), v)); }
    }
    if let Some(v) = battery_temp(ctx) { return Some(("battery(ps)".into(), v)); }
    if let Some(i) = pick_sentinel(zones) {
        let z = &zones[i];
        let name = z.path.file_name().unwrap_or_default().to_string_lossy().to_string();
        let raw = read1(&ctx.run.join(format!("{}.real", name)));
        let v = raw.and_then(|r| temp_norm_zone(&r)).or_else(|| zone_temp(z));
        if let Some(v) = v { return Some((name, v)); }
    }
    None
}

pub fn zone_real(ctx: &Ctx, z: &Zone) -> Option<i64> {
    if spoof_file(ctx, z).is_some() {
        let name = z.path.file_name()?.to_string_lossy().to_string();
        if let Some(raw) = read1(&ctx.run.join(format!("{}.real", name))) {
            if let Some(v) = temp_norm_zone(&raw) { return Some(v); }
        }
    }
    zone_temp(z)
}

pub fn read_real(ctx: &Ctx, zones: &[Zone]) -> (String, Option<i64>, String, String, i64) {
    let sensor = ctx.run.join("sensor");
    if let Ok(s) = fs::read_to_string(&sensor) {
        let f: Vec<&str> = s.split_whitespace().collect();
        if f.len() >= 7 {
            let up = f[0].parse::<u64>().unwrap_or(0);
            let age = uptime_secs().saturating_sub(up);
            if age <= 330 {
                if let Ok(v) = f[1].parse::<i64>() {
                    if v >= 0 { return (f[3].to_string(), Some(v), "cache".into(), format!("age={}s", age), f[6].parse::<i64>().unwrap_or(-1)); }
                }
            }
        }
    }
    if let Some(i) = pick_batt_zone(zones) {
        let z = &zones[i];
        let name = z.path.file_name().unwrap_or_default().to_string_lossy().to_string();
        if let Some(v) = zone_real(ctx, z) { return (name, Some(v), "live".into(), String::new(), -1); }
    }
    if let Some(v) = battery_temp(ctx) { return ("battery(ps)".into(), Some(v), "live".into(), String::new(), -1); }
    if let Some(i) = pick_sentinel(zones) {
        let z = &zones[i];
        let name = z.path.file_name().unwrap_or_default().to_string_lossy().to_string();
        if let Some(v) = zone_real(ctx, z) { return (name, Some(v), "live".into(), String::new(), -1); }
    }
    for z in zones {
        if let Some(v) = zone_real(ctx, z) {
            return (z.path.file_name().unwrap_or_default().to_string_lossy().to_string(), Some(v), "live/备用".into(), String::new(), -1);
        }
    }
    if let Some(v) = battery_temp(ctx) { return ("battery(ps)".into(), Some(v), "live/电池节点".into(), String::new(), -1); }
    ("none".into(), None, "live".into(), if zones.is_empty() { "没有温区节点".into() } else { "被 SELinux 挡住".into() }, -1)
}

pub fn shell_state_file(ctx: &Ctx) -> ShellState {
    let s = fs::read_to_string(ctx.run.join("shell.state")).unwrap_or_default();
    let mut st = ShellState::default();
    for kv in s.split_whitespace() {
        if let Some((k, v)) = kv.split_once('=') {
            match k {
                "ok" => st.ok = v == "1",
                "why" => st.why = v.into(),
                "fmt" => st.fmt = v.into(),
                "max" => st.max = v.into(),
                _ => {}
            }
        }
    }
    st
}

pub fn need_uart_scale(_ctx: &Ctx) -> bool { false }
