use crate::action;
use crate::cfg;
use crate::ctx::{prop, read_lines, write1, Ctx};
use crate::features;
use crate::features::Rt;
use crate::log;
use crate::state::State;
use crate::thermal;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::Command;

pub fn install(ctx: &Ctx) {
    let mfr = {
        let a = prop("ro.product.odm.manufacturer");
        if !a.is_empty() { a } else {
            let b = prop("ro.product.vendor.manufacturer");
            if !b.is_empty() { b } else { prop("ro.product.manufacturer") }
        }
    };
    let ml = mfr.to_ascii_lowercase();
    if !(ml.contains("oppo") || ml.contains("oneplus") || ml.contains("realme")) {
        println!("! 未确认厂商（{}），继续安装；如无法运行请检查机型", if mfr.is_empty() { "未知" } else { &mfr });
    }
    println!("- 机型 {} ({}) · {} · Android {}", prop("ro.vendor.oplus.market.name"), prop("ro.product.model"),
        prop("ro.soc.model"), prop("ro.build.version.release"));
    let _ = fs::create_dir_all(&ctx.data);
    let _ = fs::create_dir_all(&ctx.run);
    let _ = fs::write(ctx.data.join("moddir"), format!("{}\n", ctx.moddir.display()));
    /* 更新模块时旧守护仍在使用旧二进制；先停掉它，避免安装后继续跑旧逻辑。 */
    if let Some(pid) = crate::diag::daemon_pid(ctx) {
        let _ = Command::new(crate::ctx::sysbin("kill")).args(["-TERM", &pid.to_string()]).output();
        for _ in 0..20 {
            if !Path::new(&format!("/proc/{}", pid)).exists() { break; }
            std::thread::sleep(std::time::Duration::from_millis(100));
        }
    }
    let _ = fs::remove_dir_all(ctx.run.join("daemon.lock"));
    let _ = fs::remove_file(ctx.run.join("daemon.pid"));
    /* 卸掉旧覆盖层，直到重启后再应用新版本。旧守护留下的温控/充电节点
     * 也要恢复；否则安装后到重启前会残留伪装温度或限流解除状态。 */
    cfg::umount_overrides(ctx, true);

    let existed = ctx.state_file.exists();
    let mut st = State::load(ctx);
    if !existed {
        st.save(ctx);
        log::info(ctx, "install", "首次安装：写入默认配置");
    }
    let zones = thermal::scan_zones(ctx);
    let mut rt = Rt::new(ctx);
    features::reset_charge(ctx, &mut st, &mut rt);
    thermal::clear_all(ctx, &zones);
    features::horae_start(ctx);
    // 确认 module.prop 保留二进制通道
    let mp = ctx.moddir.join("module.prop");
    if let Ok(s) = fs::read_to_string(&mp) {
        let mut out = String::new();
        let mut has_channel = false;
        for line in s.lines() {
            if line.starts_with("channel=") { out.push_str("channel=c\n"); has_channel = true; }
            else { out.push_str(line); out.push('\n'); }
        }
        if !has_channel { out.push_str("channel=c\n"); }
        if out != s { let _ = fs::write(&mp, out); }
    }
    // 权限
    let _ = fs::set_permissions(&mp, fs::Permissions::from_mode(0o644));
    let bin = ctx.moddir.join("bin/qcmon");
    if bin.exists() { let _ = fs::set_permissions(&bin, fs::Permissions::from_mode(0o755)); }
    for s in ["service.sh", "action.sh", "post-fs-data.sh", "uninstall.sh", "replug.sh", "customize.sh"] {
        let p = ctx.moddir.join(s);
        if p.exists() { let _ = fs::set_permissions(&p, fs::Permissions::from_mode(0o755)); }
    }
    let _ = fs::create_dir_all(ctx.moddir.join("webroot"));
    // 生成覆盖层（不挂载，重启后生效）
    if st.get_or("overrides_off", "0") != "1" {
        cfg::build_overrides(ctx, &st);
        if cfg::nm_active().is_some() || cfg::mm_active().is_some() { cfg::nm_mirror(ctx); }
    } else {
        let _ = fs::remove_dir_all(&ctx.nm_root);
        let _ = fs::remove_file(&ctx.nm_list);
    }
    let _ = fs::write(ctx.data.join("need_reboot"), "");
    let _ = fs::write(ctx.data.join("boot.count"), "0\n");
    let _ = fs::remove_file(ctx.data.join("phase.pfs"));
    action::sync_desc(ctx, &st);
    const QQ_URL: &str = "https://qun.qq.com/universal-share/share?ac=1&authKey=sxretTuuUbT6DSq6WUsRcAhqpzEtEmLdUgjcJW5EFkih769NPI7mFOtBWBsiLb56&busi_data=eyJncm91cENvZGUiOiIxMDAzNDgxNjYwIiwidG9rZW4iOiJnaGZRMVVNSCtOZFNyWUV4cEk2bU9Jd05neVpwUmVkOTIxV3VpcVRwS2Iram1rNC81TmtnNUJ3MjRxYm9JcGJEIiwidWluIjoiMjExMTgzNTIyMCJ9&data=Gr9CwynFwy41T0Lgv3epv7_E3bgXVe1lKsqwWOnF338a3I7veanebrcFNu2aJI8_5AZAHr7NXTdhgkf2iFtq-g&svctype=4&tempid=h5_group_info";
    println!("- 反馈  QQ 群（浏览器自动打开）");
    println!("- 完成，重启后生效");
    log::info(ctx, "install", &format!("QQ群 {}", QQ_URL));
    let am = crate::ctx::sysbin("am");
    if Path::new(&am).exists() {
        let _ = Command::new(&am)
            .args(["start", "-a", "android.intent.action.VIEW", "-d", QQ_URL])
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn();
        std::thread::sleep(std::time::Duration::from_secs(1));
    }
}

pub fn uninstall(ctx: &Ctx) {
    if let Some(pid) = crate::diag::daemon_pid(ctx) {
        let _ = Command::new(crate::ctx::sysbin("kill")).args(["-TERM", &pid.to_string()]).output();
        for _ in 0..20 {
            if !Path::new(&format!("/proc/{}", pid)).exists() { break; }
            std::thread::sleep(std::time::Duration::from_millis(100));
        }
    }
    let _ = fs::remove_dir_all(ctx.run.join("daemon.lock"));
    let _ = fs::remove_file(ctx.run.join("daemon.pid"));
    features::horae_start(ctx);
    let mut st = State::load(ctx);
    if ctx.state_file.exists() {
        features::hz_restore(ctx, &mut st);
    }
    let mut rt = Rt::new(ctx);
    features::reset_charge(ctx, &mut st, &mut rt);
    let zones = thermal::scan_zones(ctx);
    // 壳温模拟清理
    let shell_used = ctx.run.join("shell.state").exists() || ctx.run.join("shell.fmt").exists();
    if shell_used {
        let fmt = crate::ctx::read1(&ctx.run.join("shell.fmt")).unwrap_or_else(|| "idx".into());
        if ctx.shell_temp.exists() {
            let s = match fmt.as_str() {
                "name" => {
                    let cur = fs::read_to_string(&ctx.shell_temp).unwrap_or_default();
                    let mut out = String::new();
                    for line in cur.lines() { out.push_str(&format!("{}:0\n", line.split(':').next().unwrap_or(line))); }
                    out
                }
                "plain" => "0\n".into(),
                _ => (0..10).map(|i| format!("{} 0\n", i)).collect::<String>(),
            };
            let _ = fs::write(&ctx.shell_temp, s);
        }
    }
    for z in &zones {
        let p = z.path.join("emul_temp");
        if shell_used && p.exists() { let _ = write1(&p, "0"); }
    }
    thermal::clear_all(ctx, &zones);
    // 恢复充电节点
    let _ = fs::remove_file(ctx.run.join("cool.orig"));
    if let Ok(s) = fs::read_to_string(ctx.run.join("boost.orig")) {
        for line in s.lines() {
            if let Some((p, v)) = line.split_once('|') {
                if v.chars().all(|c| c.is_ascii_digit() || c == '-') { let _ = write1(Path::new(p), v); }
            }
        }
    }
    if let Ok(s) = fs::read_to_string(ctx.run.join("scr.orig")) {
        for line in s.lines() {
            if let Some((p, v)) = line.split_once('|') { let _ = write1(Path::new(p), v); }
        }
    }
    for p in [
        "/sys/module/oplus_chg/parameters/ignore_screen_state",
        "/sys/module/oplus_chg_v2/parameters/ignore_screen_state",
        "/sys/module/oplus_charge/parameters/ignore_screen_state",
        "/sys/module/oplus_chg/parameters/chg_ignore_screen_state",
    ] {
        if Path::new(p).exists() { let _ = write1(Path::new(p), "0"); }
    }
    cfg::umount_overrides(ctx, true);
    for d in ["/dev/qc", "/qc"] {
        if let Ok(rd) = fs::read_dir(d) {
            for e in rd.flatten() {
                if e.file_name().to_string_lossy().ends_with(".temp") { let _ = fs::remove_file(e.path()); }
            }
        }
        let _ = fs::remove_dir(d);
    }
    let _ = fs::remove_dir_all(&ctx.data);
    let _ = fs::remove_dir_all("/data/adb/quickcharge-replug");
    println!("Quick Charge 已卸载并恢复节点");
    let _ = read_lines(&ctx.moddir.join("module.prop"));
}
