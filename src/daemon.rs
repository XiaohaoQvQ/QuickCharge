use crate::action;
use crate::cfg;
use crate::ctx::{prop, read1, read_int, uptime_secs, write1, Ctx};
use crate::features::{self, Rt};
use crate::log;
use crate::power;
use crate::replug;
use crate::state::State;
use crate::thermal::{self, Class, Zone};
use std::fs;
use std::path::Path;
use std::thread;
use std::time::Duration;

fn cmdline_is_qcmon(cmd: &str) -> bool {
    cmd.contains("qcmon")
}

fn pid_alive(pid: i64) -> bool {
    if pid <= 1 { return false; }
    let Ok(cmd) = fs::read(format!("/proc/{}/cmdline", pid)) else { return false; };
    cmdline_is_qcmon(&String::from_utf8_lossy(&cmd))
}

fn acquire_pid(ctx: &Ctx) -> bool {
    let d = ctx.run.join("daemon.lock");
    let _ = fs::create_dir_all(&ctx.run);
    if let Ok(pid) = fs::read_to_string(d.join("pid")).or_else(|_| fs::read_to_string(ctx.run.join("daemon.pid"))) {
        if let Ok(p) = pid.trim().parse::<i64>() {
            if p != std::process::id() as i64 && pid_alive(p) {
                log::info(ctx, "daemon", &format!("已有守护在运行 pid={}", p));
                return false;
            }
            if p != std::process::id() as i64 {
                log::info(ctx, "daemon", &format!("忽略过期 pid={}（不是 qcmon）", p));
            }
        }
    }
    let _ = fs::remove_dir_all(&d);
    if fs::create_dir(&d).is_err() {
        let _ = fs::remove_dir(&d);
        if fs::create_dir(&d).is_err() { return false; }
    }
    let me = std::process::id().to_string();
    let _ = fs::write(d.join("pid"), format!("{}\n", me));
    let _ = fs::write(ctx.run.join("daemon.pid"), format!("{}\n", me));
    let _ = fs::write(ctx.run.join("launch.pid"), format!("{}\n", me));
    true
}

fn wait_boot(ctx: &Ctx) {
    if std::env::var("SD_SKIP_BOOT_WAIT").map(|v| v == "1").unwrap_or(false) { return; }
    for _ in 0..90 {
        if prop("sys.boot_completed") == "1" { return; }
        thread::sleep(Duration::from_secs(1));
    }
    log::warn(ctx, "daemon", "等待 sys.boot_completed 超时（90s），继续启动");
}

fn clear_runtime(ctx: &Ctx) {
    for n in [
        "fcc.norm", "fcc.node", "scr.orig", "scr.way", "scr.fail", "scr.bad", "scr.nolearn",
        "boost.tgt", "boost.best", "boost.pwr", "boost.lock", "boost.at", "boost.orig", "boost.try",
        "ovp.hold", "ufcs.lease", "ufcs.state", "ufcs.soft", "ufcs.cool", "ufcs.hold",
        "ufcs.act.orig", "ufcs.dbg", "ufcs.low", "cool.orig", "cool.wait", "cool.bad", "sensor", "hb", "mw.state", "mw.hold",
        "shell.state", "shell.fmt", "hz.list", "hz.list.retry", "replug.done", "spoof.pending",
        "bind.fallback",
        "spoof.pending.try", "power.plat", "power.hist", "nm.state",
        "core.try", "noncore.try", "batt.try", "shell.try",
    ] {
        let _ = fs::remove_file(ctx.run.join(n));
    }
    for ent in fs::read_dir(&ctx.run).into_iter().flatten().flatten() {
        let n = ent.file_name().to_string_lossy().to_string();
        if n.starts_with("spoof.applied.") || n.ends_with(".temp") || n.ends_with(".real") || n.starts_with("ps_") || n.starts_with("spoof.") {
            let _ = fs::remove_file(ent.path());
        }
    }
    for d in ["/dev/qc", "/qc"] {
        if let Ok(rd) = fs::read_dir(d) {
            for e in rd.flatten() {
                if e.file_name().to_string_lossy().ends_with(".temp") { let _ = fs::remove_file(e.path()); }
            }
        }
    }
}

fn state_int_marker(ctx: &Ctx, name: &str) -> Option<i64> {
    read1(&ctx.run.join(format!("spoof.applied.{}", name))).and_then(|x| x.parse::<i64>().ok())
}

fn try_gate(ctx: &Ctx, name: &str, secs: u64) -> bool {
    let f = ctx.run.join(format!("{}.try", name));
    let now = uptime_secs();
    let last = read_int(&f).unwrap_or(0) as u64;
    if now >= last && now - last < secs { return false; }
    let _ = write1(&f, &now.to_string());
    true
}

fn try_done(ctx: &Ctx, name: &str) {
    let _ = fs::remove_file(ctx.run.join(format!("{}.try", name)));
}

fn apply_scope_state(ctx: &Ctx, state: &State, zones: &[Zone], scope: &str) {
    let key = if scope == "core" { "core_temp" } else { "noncore_temp" };
    let val = state.get_or(key, if scope == "core" { "36" } else { "40" });
    let current = state_int_marker(ctx, scope);
    if ctx.run.join("ovp.hold").exists() {
        if current.is_some() { thermal::clear_scope(ctx, zones, scope); }
        return;
    }
    if val == "off" || val.is_empty() {
        if current.is_some() { thermal::clear_scope(ctx, zones, scope); }
        return;
    }
    if let Ok(v) = val.parse::<i64>() {
        if current != Some(v) && try_gate(ctx, scope, 30) {
            if thermal::apply(ctx, zones, scope, v) { try_done(ctx, scope); }
        }
    }
}

fn spoof_state_guard(ctx: &Ctx, state: &State, zones: &[Zone]) {
    if state.get_or("core_temp", "36") == "off" && state_int_marker(ctx, "core").is_some() {
        thermal::clear_scope(ctx, zones, "core");
    }
    if state.get_or("noncore_temp", "40") == "off" && state_int_marker(ctx, "noncore").is_some() {
        thermal::clear_scope(ctx, zones, "noncore");
    }
    if state.get_or("batt_spoof", "30") == "off" && (state_int_marker(ctx, "batt").is_some() || ctx.run.join("spoof.applied.batt").exists()) {
        thermal::batt_off(ctx, zones);
    }
}

fn spoof_pending(ctx: &Ctx, state: &State, zones: &[Zone]) {
    if !ctx.run.join("spoof.pending").exists() { return; }
    if ctx.run.join("ovp.hold").exists() { return; }
    apply_scope_state(ctx, state, zones, "core");
    apply_scope_state(ctx, state, zones, "noncore");
    if state.get_or("batt_spoof", "30") != "off" {
        if let Ok(v) = state.get_or("batt_spoof", "30").parse::<i64>() { thermal::apply(ctx, zones, "batt", v); }
    }
    let t = read_int(&ctx.run.join("spoof.pending.try")).unwrap_or(0) + 1;
    let _ = write1(&ctx.run.join("spoof.pending.try"), &t.to_string());
    if t >= 8 {
        let _ = fs::remove_file(ctx.run.join("spoof.pending"));
        let _ = fs::remove_file(ctx.run.join("spoof.pending.try"));
        log::warn(ctx, "thermal", "伪装重试达上限，放弃本批挂载");
    }
}

fn shell_mode_tick(ctx: &Ctx, state: &State, zones: &[Zone], rt: &mut Rt, last_shell: &mut Option<i64>) {
    if ctx.run.join("ovp.hold").exists() {
        if last_shell != &Some(0) {
            thermal::shell_apply(ctx, zones, 0);
            *last_shell = Some(0);
        }
        if state_int_marker(ctx, "batt").is_some() { thermal::batt_off(ctx, zones); }
        return;
    }
    let mode = state.get_or("temp_mode", "static");
    let target = thermal::shell_target(state);
    let status = power::battery_status(ctx);
    let charging = status == "Charging" || status == "Full";
    match mode.as_str() {
        "off" => {
            if last_shell != &Some(0) {
                thermal::shell_apply(ctx, zones, 0);
                *last_shell = Some(0);
            }
            if ctx.run.join("spoof.applied.batt").exists() { thermal::batt_off(ctx, zones); }
        }
        "charge" => {
            if charging {
                let shell_ok = thermal::shell_state_file(ctx).ok;
                if (last_shell != &Some(target) || !shell_ok) && (shell_ok || try_gate(ctx, "shell", 15)) {
                    let s = thermal::shell_apply(ctx, zones, target);
                    if s.ok { *last_shell = Some(target); try_done(ctx, "shell"); }
                }
                let want = target.min(34);
                let marker = state_int_marker(ctx, "batt");
                let real = power::battery_temp(ctx).unwrap_or(0);
                let stop_chg = state.get_int_clamped("batt_stop_chg", 0, 0, 50);
                if stop_chg > 0 && real >= stop_chg {
                    if marker.is_some() { thermal::batt_off(ctx, zones); }
                } else if marker != Some(want) && try_gate(ctx, "batt", 30) {
                    if thermal::apply(ctx, zones, "batt", want) { try_done(ctx, "batt"); }
                }
            } else {
                if last_shell != &Some(0) {
                    thermal::shell_apply(ctx, zones, 0);
                    *last_shell = Some(0);
                }
                if state_int_marker(ctx, "batt").is_some() { thermal::batt_off(ctx, zones); }
            }
        }
        _ => {
            // static（含旧 dyn）
            let shell_ok = thermal::shell_state_file(ctx).ok;
            if (last_shell != &Some(target) || !shell_ok) && (shell_ok || try_gate(ctx, "shell", 15)) {
                let s = thermal::shell_apply(ctx, zones, target);
                if s.ok { *last_shell = Some(target); try_done(ctx, "shell"); }
            }
            let want = state.get_or("batt_spoof", "30");
            if want != "off" && !want.is_empty() {
                if let Ok(v) = want.parse::<i64>() {
                    let stop = state.get_int_clamped("batt_stop", 0, 0, 50);
                    let real = power::battery_temp(ctx).unwrap_or(0);
                    /* 全局/static 只使用 batt_stop；batt_stop_chg 仅用于 charge 模式。
                     * 旧 shell 也是这个语义；Rust 移植误把 40℃ 的纯充电撤销线套进
                     * 全局模式，导致边充边玩到 42℃ 就撤销伪装、游戏助手弹高温。 */
                    let over = stop > 0 && real >= stop;
                    let marker = state_int_marker(ctx, "batt");
                    if over {
                        if marker.is_some() { thermal::batt_off(ctx, zones); }
                    } else if marker != Some(v) && try_gate(ctx, "batt", 30) {
                        if thermal::apply(ctx, zones, "batt", v) { try_done(ctx, "batt"); }
                    }
                }
            } else if state_int_marker(ctx, "batt").is_some() {
                thermal::batt_off(ctx, zones);
            }
        }
    }
    let _ = rt;
}

fn telemetry(ctx: &Ctx, state: &State, zones: &[Zone], out: i64, mode: &str) -> i64 {
    let (zone, real, _src, _why, _emul) = thermal::read_real_live(ctx, zones);
    let emul = if thermal::shell_state_file(ctx).ok { 1 } else { 0 };
    let real_s = real.map(|x| x.to_string()).unwrap_or_else(|| "-".into());
    let _ = fs::write(ctx.run.join("sensor"), format!("{} {} 0 {} {} {} {}\n", uptime_secs(), real_s, zone, out, mode, emul));
    real.unwrap_or(0)
}

pub fn service(ctx: &Ctx) {
    let _ = fs::create_dir_all(&ctx.run);
    if !acquire_pid(ctx) { return; }
    // 记录真正运行的模块路径，避免安装时留下的 modules_update 路径长期过期
    let _ = fs::write(ctx.data.join("moddir"), format!("{}\n", ctx.moddir.display()));
    let st0 = State::load(ctx);
    log::set_level(st0.get_int("log_level", 2) as i32);
    let ver = crate::ctx::read_lines(&ctx.moddir.join("module.prop")).into_iter()
        .find_map(|l| l.strip_prefix("version=").map(|x| x.trim().to_string()))
        .unwrap_or_else(|| "?".into());
    log::session(ctx, "daemon", &format!("model={} rom={} version={}", prop("ro.product.model"), prop("ro.build.display.id"), ver));
    wait_boot(ctx);
    // 守护重启不一定伴随重启手机：先恢复上次运行留下的节点/备份，
    // 再清运行态，否则 cool_down、force_active、ignore_screen_state 等会残留而无法还原。
    let mut state = State::load(ctx);
    let zones = thermal::scan_zones(ctx);
    let mut rt0 = Rt::new(ctx);
    features::reset_charge(ctx, &mut state, &mut rt0);
    thermal::clear_all(ctx, &zones);
    clear_runtime(ctx);
    /* 启动阶段先写一次心跳；否则 UI 在初始化/挂载期间会显示“心跳未知”，
     * 实际进程已经运行。 */
    let _ = fs::write(ctx.run.join("hb"), format!("{} {}\n", uptime_secs(), std::process::id()));
    let _ = fs::remove_file(ctx.data.join("need_reboot"));
    let _ = fs::write(ctx.data.join("boot.count"), "0\n");
    state = State::load(ctx);
    let safe_mode = fs::read_to_string(ctx.data.join("phase.pfs")).map(|s| s.contains("step=safe-mode")).unwrap_or(false);
    if !safe_mode && state.get_or("overrides_off", "0") != "1" {
        features::horae_stop(ctx);
    } else {
        features::horae_start(ctx);
    }
    if safe_mode || state.get_or("overrides_off", "0") == "1" {
        cfg::umount_overrides(ctx, true);
    }
    // 应用已保存的温区状态
    apply_scope_state(ctx, &state, &zones, "core");
    apply_scope_state(ctx, &state, &zones, "noncore");
    if state.get_or("batt_spoof", "30") != "off" {
        if let Ok(v) = state.get_or("batt_spoof", "30").parse::<i64>() { thermal::apply(ctx, &zones, "batt", v); }
    }
    // 覆盖层：缺失则重建
    if !safe_mode && state.get_or("overrides_off", "0") != "1" {
        let fp = cfg::fingerprint(ctx, &state);
        let count = crate::ctx::collect_files(&ctx.overrides).len();
        let need = !ctx.built.is_file() || fs::read_to_string(&ctx.built).map(|s| s.trim() != fp).unwrap_or(true) || count == 0;
        if need { cfg::build_overrides(ctx, &state); }
        cfg::mount_overrides(ctx, &state);
        action::sync_desc(ctx, &state);
    }
    features::hz_boot(ctx, &mut state);
    let mut rt = Rt::new(ctx);
    let mut last_shell: Option<i64> = None;
    let mut heavy = 0u64;
    let mut last_zone = 0u64;
    loop {
        state = State::load(ctx);
        log::set_level(state.get_int("log_level", 2) as i32);
        let zones = thermal::scan_zones(ctx);
        heavy += 1;
        features::screen_tick(ctx, &mut rt);
        spoof_state_guard(ctx, &state, &zones);
        spoof_pending(ctx, &state, &zones);
        apply_scope_state(ctx, &state, &zones, "core");
        apply_scope_state(ctx, &state, &zones, "noncore");
        let mode = state.get_or("temp_mode", "static");
        shell_mode_tick(ctx, &state, &zones, &mut rt, &mut last_shell);
        features::cool_tick(ctx, &state, &mut rt);
        features::boost_tick(ctx, &state, &mut rt);
        features::scr_tick(ctx, &state, &zones, &mut rt);
        features::ovp_tick(ctx, &mut state, &zones, &mut rt);
        features::uf_tick(ctx, &state, &mut rt);
        features::boost_hold_tick(ctx, &state, &mut rt);
        power::charge_tick(ctx, &state);
        let is_charging = power::battery_status(ctx) == "Charging";
        replug::maybe_auto(ctx, &state, is_charging);
        if heavy % 4 == 0 {
            let mut st2 = State::load(ctx);
            features::hz_guard(ctx, &mut st2, false);
        }
        if heavy % 8 == 0 {
            cfg::mount_watch(ctx, &state);
            action::sync_desc(ctx, &state);
        }
        if heavy % 12 == 0 {
            action::sync_desc(ctx, &state);
        }
        if heavy % 5 == 0 {
            thermal::refresh_battery_uevent(ctx);
        }
        if heavy % 30 == 0 {
            let _ns_ok = thermal::mirror_battery_to_namespaces(ctx);
        }
        if heavy % 6 == 0 {
            telemetry(ctx, &state, &zones, last_shell.unwrap_or(0), &mode);
        }
        let _ = fs::write(ctx.run.join("hb"), format!("{} {}\n", uptime_secs(), std::process::id()));
        // 每轮约 2 秒，保持低开销；需要更细的 tick 时由状态决定
        thread::sleep(Duration::from_secs(2));
        last_zone += 1;
        let _ = last_zone;
    }
}

pub fn post_fs_data(ctx: &Ctx) {
    let _ = fs::create_dir_all(&ctx.data);
    let _ = fs::write(ctx.data.join(".boot_id"), format!("up={} boot={}\n", uptime_secs(), crate::ctx::boot_id()));
    let state = State::load(ctx);
    log::set_level(state.get_int("log_level", 2) as i32);
    let mut bc = read_int(&ctx.data.join("boot.count")).unwrap_or(0) + 1;
    if bc > 3 {
        let _ = fs::write(ctx.data.join("phase.pfs"), format!("step=safe-mode boot={}\n", bc));
        log::warn(ctx, "boot", &format!("连续 {} 次开机未完成，进入安全模式，本次不挂载配置", bc));
        return;
    }
    log::info(ctx, "boot", &format!("post-fs-data 开始，boot={}", bc));
    let fp = cfg::fingerprint(ctx, &state);
    let count = crate::ctx::collect_files(&ctx.overrides).len();
    if state.get_or("overrides_off", "0") != "1" {
        let need = !ctx.built.is_file() || fs::read_to_string(&ctx.built).map(|s| s.trim() != fp).unwrap_or(true) || count == 0;
        if need { cfg::build_overrides(ctx, &state); }
        cfg::mount_overrides(ctx, &state);
    }
    // 电池温度在 post-fs-data 提前挂载：此时 zygote/系统服务还没启动，
    // 后续 App 的 mount namespace 能继承到 /sys 的 bind mount；只在 service 挂会太晚，
    // 第三方电池 App 会继续读原始 0℃ 节点。
    if state.get_or("batt_spoof", "30") != "off" {
        if let Ok(v) = state.get_or("batt_spoof", "30").parse::<i64>() {
            let zones = thermal::scan_zones(ctx);
            if thermal::apply(ctx, &zones, "batt", v) {
                log::info(ctx, "boot", &format!("post-fs-data 提前伪装电池温度 {}℃", v));
            }
        }
    }
    let _ = fs::write(ctx.data.join("phase.pfs"), format!("step=done boot={} fingerprint={}\n", bc, fp));
    log::info(ctx, "boot", "post-fs-data 完成");
    let _ = &mut bc;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cmdline_identifies_qcmon_only() {
        assert!(cmdline_is_qcmon("qcmon\0service\0"));
        assert!(cmdline_is_qcmon("/data/adb/modules/quickcharge/bin/qcmon\0service"));
        assert!(!cmdline_is_qcmon("system_server\0"));
        assert!(!cmdline_is_qcmon(""));
    }
}
