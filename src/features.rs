use crate::ctx::{cmd_out, read1, read_int, read_lines, read_trim, sysbin, uptime_secs, write1, Ctx};
use crate::log;
use crate::power::{self, battery_temp, battery_status};
use crate::state::State;
use crate::thermal::{self, shell_apply, shell_state_file, shell_target, Class, Zone};
use std::fs;
use std::path::{Path, PathBuf};

fn settings_get(ctx: &Ctx, ns: &str, key: &str) -> String {
    let _ = ctx;
    let p = sysbin("settings");
    cmd_out(&p, &["get", ns, key])
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        .unwrap_or_default()
}

fn settings_put(ctx: &Ctx, ns: &str, key: &str, val: &str) -> bool {
    let _ = ctx;
    let p = sysbin("settings");
    cmd_out(&p, &["put", ns, key, val])
        .map(|o| o.status.success())
        .unwrap_or(false)
}

fn settings_del(ctx: &Ctx, ns: &str, key: &str) -> bool {
    let _ = ctx;
    let p = sysbin("settings");
    cmd_out(&p, &["delete", ns, key])
        .map(|o| o.status.success())
        .unwrap_or(false)
}

fn parse_refresh(text: &str) -> Vec<i64> {
    let mut out = Vec::new();
    for line in text.lines() {
        if let Some(pos) = line.find("Refresh Rate:") {
            let rest = &line[pos + "Refresh Rate:".len()..];
            let num: String = rest.trim().chars().take_while(|c| c.is_ascii_digit() || *c == '.').collect();
            if let Ok(v) = num.parse::<f64>() {
                let n = (v + 0.5) as i64;
                if !out.contains(&n) { out.push(n); }
            }
        }
    }
    out.sort();
    out
}

pub fn hz_supported(ctx: &Ctx) -> Vec<i64> {
    let p = sysbin("cmd");
    if let Some(o) = cmd_out(&p, &["display", "get-supported-modes", "0"]) {
        let s = String::from_utf8_lossy(&o.stdout);
        let v = parse_refresh(&s);
        if !v.is_empty() { return v; }
    }
    let p = sysbin("dumpsys");
    if let Some(o) = cmd_out(&p, &["display"]) {
        let s = String::from_utf8_lossy(&o.stdout);
        let mut out = Vec::new();
        for line in s.lines() {
            let mut rest = line;
            while let Some(pos) = rest.find("fps=") {
                rest = &rest[pos + 4..];
                let num: String = rest.chars().take_while(|c| c.is_ascii_digit() || *c == '.').collect();
                if let Ok(v) = num.parse::<f64>() {
                    let n = (v + 0.5) as i64;
                    if !out.contains(&n) { out.push(n); }
                }
            }
        }
        out.sort();
        return out;
    }
    Vec::new()
}

pub fn hz_now(ctx: &Ctx) -> Option<i64> {
    let p = sysbin("cmd");
    if let Some(o) = cmd_out(&p, &["display", "get-active-mode", "0"]) {
        let s = String::from_utf8_lossy(&o.stdout);
        let v = parse_refresh(&s);
        if let Some(x) = v.first() { return Some(*x); }
    }
    let p = sysbin("dumpsys");
    let o = cmd_out(&p, &["display"])?;
    let s = String::from_utf8_lossy(&o.stdout);
    for line in s.lines() {
        if line.contains("mDisplayInfo=DisplayInfo") && (line.contains("displayId=0") || line.contains("displayId 0")) {
            if let Some(pos) = line.find("refreshRate=") {
                let rest = &line[pos + 12..];
                let num: String = rest.chars().take_while(|c| c.is_ascii_digit() || *c == '.').collect();
                if let Ok(v) = num.parse::<f64>() { return Some((v + 0.5) as i64); }
            }
        }
    }
    None
}

fn hz_readpair(ctx: &Ctx) -> Option<(String, String)> {
    let peak = settings_get(ctx, "system", "peak_refresh_rate");
    let min = settings_get(ctx, "system", "min_refresh_rate");
    Some((peak, min))
}

fn hz_match(peak: &str, min: &str, target: i64) -> bool {
    for v in [peak, min] {
        if v.is_empty() || v == "null" { return false; }
        let Ok(f) = v.parse::<f64>() else { return false; };
        if (f + 0.5) as i64 != target { return false; }
    }
    true
}

fn hz_lowpower(ctx: &Ctx) -> bool {
    let v = settings_get(ctx, "global", "low_power");
    !(v == "0" || v == "null" || v.is_empty())
}

const MCFR_KEY: &str = "match_content_frame_rate";

fn mcfr_cmd(ctx: &Ctx, val: &str) {
    let p = sysbin("cmd");
    let _ = cmd_out(&p, &["display", "set-match-content-frame-rate-policy", val]);
}

fn mcfr_on(ctx: &Ctx, state: &mut State) {
    if state.get_or("hz_prev_mcfr", "").is_empty() {
        let pv = settings_get(ctx, "secure", MCFR_KEY);
        let pv = if pv.is_empty() || pv == "null" { "none".to_string() } else { pv };
        state.set(ctx, "hz_prev_mcfr", &pv);
    }
    settings_put(ctx, "secure", MCFR_KEY, "1");
    mcfr_cmd(ctx, "1");
}

fn mcfr_off(ctx: &Ctx, state: &mut State) {
    let prev = state.get_or("hz_prev_mcfr", "");
    if prev.is_empty() { return; }
    let cmdv = match prev.as_str() {
        "none" | "null" => {
            settings_del(ctx, "secure", MCFR_KEY);
            "2"
        }
        "1" | "2" | "3" => {
            settings_put(ctx, "secure", MCFR_KEY, &prev);
            prev.as_str()
        }
        _ => {
            settings_put(ctx, "secure", MCFR_KEY, "2");
            "2"
        }
    };
    mcfr_cmd(ctx, cmdv);
    state.set(ctx, "hz_prev_mcfr", "");
}

pub fn mcfr_relax(ctx: &Ctx, state: &mut State) {
    if !state.get_or("hz_prev_mcfr", "").is_empty() {
        mcfr_off(ctx, state);
    }
}

pub fn hz_restore(ctx: &Ctx, state: &mut State) {
    let peak = state.get_or("hz_prev_peak", "");
    let min = state.get_or("hz_prev_min", "");
    for (k, v) in [("peak_refresh_rate", peak), ("min_refresh_rate", min)] {
        if v.is_empty() || v == "null" { settings_del(ctx, "system", k); }
        else { settings_put(ctx, "system", k, &v); }
    }
    mcfr_off(ctx, state);
    state.set(ctx, "hz", "off");
    state.set(ctx, "hz_hard", "0");
    state.set(ctx, "hz_prev_peak", "");
    state.set(ctx, "hz_prev_min", "");
}

pub fn hz_set(ctx: &Ctx, state: &mut State, v: &str, force: Option<&str>) -> Result<(), String> {
    if v == "off" {
        hz_restore(ctx, state);
        return Ok(());
    }
    let target: i64 = v.parse().map_err(|_| "刷新率必须是数字或 off".to_string())?;
    if !(60..=185).contains(&target) {
        return Err("刷新率需为 60~185 的整数或 off".into());
    }
    let sup = hz_supported(ctx);
    if !sup.is_empty() && !sup.contains(&target) {
        return Err(format!("本机未报告 {}Hz 模式（支持: {:?}）", target, sup));
    }
    let prev_hard = state.get_int_clamped("hz_hard", 0, 0, 1);
    if state.get_or("hz", "off") == "off" {
        if let Some((p, m)) = hz_readpair(ctx) {
            state.set(ctx, "hz_prev_peak", &p);
            state.set(ctx, "hz_prev_min", &m);
        }
        state.set(ctx, "hz_prev_mcfr", "");
    }
    settings_put(ctx, "system", "peak_refresh_rate", &target.to_string());
    settings_put(ctx, "system", "min_refresh_rate", &target.to_string());
    if let Some(f) = force {
        match f {
            "soft" => { state.set(ctx, "hz_hard", "0"); }
            "hard" => { state.set(ctx, "hz_hard", "1"); }
            _ => {}
        }
    }
    if state.get("hz_hard") == "1" { mcfr_on(ctx, state); } else { mcfr_relax(ctx, state); }
    let (p, m) = hz_readpair(ctx).unwrap_or_default();
    if !hz_match(&p, &m, target) {
        // 与原版一致：失败时把 peak/min、mcfr 和硬锁状态全部回滚
        let prev_p = state.get_or("hz_prev_peak", "");
        let prev_m = state.get_or("hz_prev_min", "");
        for (k, val) in [("peak_refresh_rate", prev_p), ("min_refresh_rate", prev_m)] {
            if val.is_empty() || val == "null" { settings_del(ctx, "system", k); }
            else { settings_put(ctx, "system", k, &val); }
        }
        mcfr_relax(ctx, state);
        state.set(ctx, "hz_hard", &prev_hard.to_string());
        return Err(format!("刷新率校验失败：目标 {}，最高/最低 {}/{}", target, p, m));
    }
    state.set(ctx, "hz", &target.to_string());
    Ok(())
}

pub fn hz_unforce(ctx: &Ctx, state: &mut State) {
    state.set(ctx, "hz_hard", "0");
    mcfr_relax(ctx, state);
}

pub fn hz_state_text(ctx: &Ctx, state: &State) -> String {
    let v = state.get_or("hz", "off");
    if v == "off" || v.is_empty() { return "off".into(); }
    let Ok(target) = v.parse::<i64>() else { return "off".into(); };
    let Some((p, m)) = hz_readpair(ctx) else { return "unknown".into(); };
    if hz_lowpower(ctx) { return "low_power".into(); }
    if !hz_match(&p, &m, target) { return "drift".into(); }
    "ok".into()
}

pub fn hz_guard(ctx: &Ctx, state: &mut State, fast: bool) -> i32 {
    let v = state.get_or("hz", "off");
    if v == "off" || v.is_empty() { return 0; }
    let Ok(target) = v.parse::<i64>() else { return 0; };
    if hz_lowpower(ctx) { return 2; }
    let Some((p, m)) = hz_readpair(ctx) else { return 2; };
    if hz_match(&p, &m, target) {
        if fast { return 0; }
        if state.get("hz_hard") == "1" {
            let pol = settings_get(ctx, "secure", MCFR_KEY);
            if pol == "1" { return 0; }
            mcfr_on(ctx, state);
            return 1;
        }
        return 0;
    }
    settings_put(ctx, "system", "peak_refresh_rate", &target.to_string());
    settings_put(ctx, "system", "min_refresh_rate", &target.to_string());
    if state.get("hz_hard") == "1" { mcfr_on(ctx, state); }
    let (p2, m2) = hz_readpair(ctx).unwrap_or_default();
    if hz_match(&p2, &m2, target) { 1 } else { 2 }
}

pub fn hz_boot(ctx: &Ctx, state: &mut State) {
    let v = state.get_or("hz", "off");
    if v == "off" || v.is_empty() || hz_lowpower(ctx) { return; }
    if let Ok(t) = v.parse::<i64>() {
        let Some((p, m)) = hz_readpair(ctx) else { return; };
        if !hz_match(&p, &m, t) {
            settings_put(ctx, "system", "peak_refresh_rate", &t.to_string());
            settings_put(ctx, "system", "min_refresh_rate", &t.to_string());
        }
        if state.get("hz_hard") == "1" { mcfr_on(ctx, state); }
    }
}

pub fn screen_on(ctx: &Ctx) -> bool {
    let mut any_node = false;
    let mut max = 0i64;
    if let Ok(rd) = fs::read_dir(&ctx.backlight) {
        for e in rd.flatten() {
            for n in ["actual_brightness", "brightness"] {
                let p = e.path().join(n);
                if let Some(v) = read_int(&p) {
                    any_node = true;
                    if v > max { max = v; }
                }
            }
        }
    }
    let p = Path::new("/sys/class/leds/lcd-backlight/brightness");
    if let Some(v) = read_int(p) {
        any_node = true;
        if v > max { max = v; }
    }
    if any_node { return max > 0; }
    if let Some(v) = read_int(&ctx.fb_blank) { return v == 0; }
    true
}

pub fn usb_present(ctx: &Ctx) -> bool {
    for p in [ctx.ps.join("usb/online"), ctx.ps.join("usb/present")] {
        if let Some(v) = read1(&p) {
            match v.as_str() {
                "1" | "Y" | "y" | "yes" | "true" => return true,
                "0" | "N" | "n" | "no" | "false" => return false,
                _ => {}
            }
        }
    }
    let st = battery_status(ctx);
    st.contains("Charging") || st == "Full"
}

fn mms_bit(ctx: &Ctx, p: &str) -> bool {
    let id = read1(&ctx.mms.join(p).join("item_id"));
    let data = read1(&ctx.mms.join(p).join("data"));
    id.as_deref() == Some("0") && data.as_deref() == Some("1")
}

pub fn resolve_proto(ctx: &Ctx) -> (String, String) {
    if !usb_present(ctx) { return ("none".into(), "未接适配器".into()); }
    let mut active = Vec::new();
    let mut seen = 0;
    for p in ["ufcs", "pps", "vooc", "pd"] {
        if ctx.mms.join(p).join("item_id").exists() {
            seen += 1;
            if mms_bit(ctx, p) { active.push(p.to_string()); }
        }
    }
    if seen > 0 {
        if active.len() == 1 { return (active[0].clone(), format!("mms:{}", active[0])); }
        if active.len() > 1 { return ("unknown".into(), format!("mms 同时在线 {}", active.join(","))); }
    }
    let tech = read1(&ctx.oplus_chg.join("charge_technology")).unwrap_or_default();
    if let Ok(t) = tech.parse::<i64>() {
        if (1..=13).contains(&t) { return ("vooc".into(), format!("tech={}", t)); }
    }
    for up in ["UFCS", "PPS"] {
        for d in [format!("{}_CURR", up), up.to_string(), format!("{}_curr", up.to_ascii_lowercase())] {
            let dir = ctx.votable.join(d);
            if let Some(v) = read1(&dir.join("force_val")) {
                if v != "0" {
                    if read1(&dir.join("force_active")).as_deref() == Some("1") {
                        return (up.to_ascii_lowercase(), format!("votable:{} 已激活", dir.display()));
                    }
                    if read1(&dir.join("force_active")).is_some() {
                        return (up.to_ascii_lowercase(), format!("votable:{}", dir.display()));
                    }
                }
            }
        }
    }
    let mut types = String::new();
    for p in [ctx.ps.join("usb/real_type"), ctx.ps.join("usb/type"), ctx.ps.join("battery/charge_type")] {
        if let Some(v) = read1(&p) { types.push(' '); types.push_str(&v); }
    }
    let tl = types.to_ascii_lowercase();
    if tl.contains("vooc") || tl.contains("superdart") || tl.contains("dart") || tl.contains("flash") {
        return ("vooc".into(), types.trim().to_string());
    }
    if read1(&ctx.oplus_chg.join("voocchg_ing")).as_deref() == Some("1") {
        return ("vooc".into(), "voocchg_ing=1".into());
    }
    if tl.contains("pps") { return ("pps".into(), types.trim().to_string()); }
    if tl.contains("ufcs") { return ("ufcs".into(), types.trim().to_string()); }
    if let Ok(t) = tech.parse::<i64>() {
        if t == 14 { return ("vooc".into(), "tech=14".into()); }
        if t == 15 { return ("ufcs".into(), "tech=15".into()); }
        if t >= 16 { return ("pd".into(), format!("tech={}", t)); }
    }
    if tl.contains("pd") { return ("pd".into(), types.trim().to_string()); }
    ("unknown".into(), "未识别".into())
}

#[derive(Clone)]
pub struct Rt {
    pub screen_on: bool,
    pub cool_log: String,
    pub cool_pwr_log: String,
    pub cool_low_at: i64,
    pub cool_prev_p: i64,
    pub cool_attach: i64,
    pub cool_level: i64,
    pub cool_pause_until: i64,
    pub unlock_p_at: i64,
    pub unlock_p_w: i64,
    pub unlock_at: i64,
    pub ovp_n: i64,
    pub boost_at: i64,
    pub boost_log: String,
    pub scr_log: String,
    pub scr_fail_at: i64,
    pub scr_on: bool,
    pub scr_way: String,
    pub uf_miss: i64,
    pub uf_revive: i64,
    pub uf_pmiss: i64,
    pub uf_stmiss: i64,
}
impl Rt {
    pub fn new(ctx: &Ctx) -> Self {
        Rt {
            screen_on: screen_on(ctx),
            cool_log: String::new(), cool_pwr_log: String::new(), cool_low_at: 0, cool_prev_p: 0,
            cool_attach: 0, cool_level: 0, cool_pause_until: 0,
            unlock_p_at: 0, unlock_p_w: 0, unlock_at: 0, ovp_n: 0, boost_at: 0, boost_log: String::new(),
            scr_log: String::new(), scr_fail_at: 0, scr_on: false, scr_way: String::new(),
            uf_miss: 0, uf_revive: 0, uf_pmiss: 0, uf_stmiss: 0,
        }
    }
}

pub fn screen_tick(ctx: &Ctx, rt: &mut Rt) {
    let on = screen_on(ctx);
    if on != rt.screen_on {
        rt.screen_on = on;
        log::info(ctx, "screen", if on { "亮屏" } else { "熄屏" });
    }
}

pub fn fcc_candidates(ctx: &Ctx) -> Vec<PathBuf> {
    let mut v = Vec::new();
    for p in [
        ctx.ps.join("battery/constant_charge_current_max"),
        ctx.ps.join("battery/constant_charge_current"),
        ctx.ps.join("battery/bcc_current"),
        ctx.ps.join("battery/bcc_max"),
        ctx.ps.join("battery/current_max"),
        ctx.ps.join("usb/current_max"),
        ctx.oplus_chg.join("bcc_current"),
        ctx.oplus_chg.join("bcc_max"),
        ctx.oplus_chg.join("normal_current_now"),
        ctx.oplus_chg.join("chg_current_max"),
        ctx.oplus_chg.join("current_max"),
        PathBuf::from("/sys/devices/virtual/oplus_chg/battery/bcc_current"),
        PathBuf::from("/sys/devices/virtual/oplus_chg/battery/normal_current_now"),
    ] {
        if p.is_file() && !scr_is_input(&p) { v.push(p); }
    }
    v
}

fn scr_is_input(p: &Path) -> bool {
    let s = p.to_string_lossy();
    s.contains("/usb/") || s.contains("/charger/") || s.contains("/pc_port/")
        || s.contains("/wireless/") || s.contains("input_current_limit")
}

fn fcc_read_ma(p: &Path) -> Option<i64> {
    let raw = read1(p)?.parse::<i64>().ok()?;
    let a = raw.abs();
    let s = p.to_string_lossy();
    if a > 100000 { return Some(raw / 1000); }
    if s.contains("oplus_chg") || s.contains("bcc_current") || s.contains("bcc_max")
        || s.contains("normal_current_now") || s.contains("chg_current_max")
        || s.contains("charge_control_limit") || s.contains("step_charging")
    {
        Some(raw)
    } else {
        Some(raw / 1000)
    }
}

fn fcc_unit_ua(p: &Path, cur_raw: i64) -> bool {
    if cur_raw > 100000 { return true; }
    let s = p.to_string_lossy();
    !(s.contains("oplus_chg") || s.contains("bcc_current") || s.contains("bcc_max")
        || s.contains("normal_current_now") || s.contains("step_charging_current")
        || s.contains("input_current_limit") || s.contains("charger/current_max"))
}

pub fn scr_node(ctx: &Ctx) -> Option<PathBuf> {
    let _ = ctx;
    for p in [
        "/sys/module/oplus_chg/parameters/ignore_screen_state",
        "/sys/module/oplus_chg_v2/parameters/ignore_screen_state",
        "/sys/module/oplus_charge/parameters/ignore_screen_state",
        "/sys/module/oplus_chg/parameters/chg_ignore_screen_state",
    ] {
        let pp = PathBuf::from(p);
        if pp.exists() { return Some(pp); }
    }
    None
}

fn scr_bad(ctx: &Ctx, p: &Path) -> bool {
    read_lines(&ctx.run.join("scr.bad")).iter().any(|l| l.trim() == p.to_string_lossy())
}
fn scr_mark_bad(ctx: &Ctx, p: &Path) {
    let f = ctx.run.join("scr.bad");
    let mut s = fs::read_to_string(&f).unwrap_or_default();
    if !s.lines().any(|l| l.trim() == p.to_string_lossy()) {
        s.push_str(&format!("{}\n", p.display()));
        let _ = fs::write(&f, s);
    }
}

fn scr_learned_node(ctx: &Ctx) -> Option<PathBuf> {
    let p = read1(&ctx.run.join("fcc.node"))?;
    let pb = PathBuf::from(p);
    if pb.is_file() && !scr_bad(ctx, &pb) { Some(pb) } else { None }
}

fn scr_pick(ctx: &Ctx, min: i64) -> Option<(PathBuf, i64)> {
    let mut cands = fcc_candidates(ctx);
    if let Some(l) = scr_learned_node(ctx) {
        cands.retain(|p| p != &l);
        cands.insert(0, l);
    }
    for p in cands {
        if let Some(v) = fcc_read_ma(&p) {
            if v >= min { return Some((p, v)); }
        }
    }
    None
}

fn scr_learn(ctx: &Ctx, min: i64) {
    let Some((p, v0)) = scr_pick(ctx, min) else {
        let mark = ctx.run.join("scr.nolearn");
        if !mark.exists() {
            let _ = fs::write(&mark, "");
            log::info(ctx, "charge", &format!("亮屏快充：没有可用的 FCC 候选节点（要求 >={}mA），暂不建立基准", min));
        }
        return;
    };
    let _ = fs::remove_file(ctx.run.join("scr.nolearn"));
    let mut v = v0.min(12000);
    let nodef = ctx.run.join("fcc.node");
    let prev_node = fs::read_to_string(&nodef).unwrap_or_default();
    if prev_node.trim() != p.to_string_lossy() {
        let _ = fs::remove_file(ctx.run.join("fcc.norm"));
        let _ = fs::write(&nodef, format!("{}\n", p.display()));
    }
    let normf = ctx.run.join("fcc.norm");
    let old = fs::read_to_string(&normf).ok().and_then(|x| x.trim().parse::<i64>().ok()).unwrap_or(0);
    if v > old {
        let _ = fs::write(&normf, format!("{}\n", v));
    }
    v = 0; let _ = v;
}

fn scr_release(ctx: &Ctx, rt: &mut Rt) {
    let f = ctx.run.join("scr.orig");
    if let Ok(s) = fs::read_to_string(&f) {
        for line in s.lines() {
            if let Some((p, v)) = line.split_once('|') {
                let pb = PathBuf::from(p);
                if pb.exists() {
                    if let Some(cur) = read1(&pb) {
                        if cur != v { let _ = write1(&pb, v); }
                    } else { let _ = write1(&pb, v); }
                }
            }
        }
    }
    let _ = fs::remove_file(&f);
    let _ = fs::remove_file(ctx.run.join("scr.way"));
    let _ = fs::remove_file(ctx.run.join("scr.bad"));
    rt.scr_on = false;
    rt.scr_way.clear();
}

fn scr_apply(ctx: &Ctx, rt: &mut Rt) -> i32 {
    if let Some(kn) = scr_node(ctx) {
        if !ctx.run.join("scr.orig").exists() {
            if let Some(v) = read1(&kn) {
                let _ = fs::write(ctx.run.join("scr.orig"), format!("{}|{}\n", kn.display(), v));
            }
        }
        if !write1(&kn, "1") || read1(&kn).as_deref() != Some("1") { return 1; }
        let _ = fs::write(ctx.run.join("scr.way"), "kernel\n");
        rt.scr_on = true; rt.scr_way = "kernel".into();
        let _ = fs::remove_file(ctx.run.join("scr.fail"));
        return 0;
    }
    let Some(p) = scr_learned_node(ctx) else { return 2; };
    let tgt = fs::read_to_string(ctx.run.join("fcc.norm")).ok()
        .and_then(|x| x.trim().parse::<i64>().ok()).map(|x| x.min(12000)).unwrap_or(0);
    if tgt < 2500 { return 2; }
    let Some(cur) = fcc_read_ma(&p) else { return 1; };
    if cur >= tgt * 3 / 4 {
        let _ = fs::write(ctx.run.join("scr.way"), "fcc\n");
        rt.scr_on = true; rt.scr_way = "fcc".into();
        let _ = fs::remove_file(ctx.run.join("scr.fail"));
        return 0;
    }
    let orig = ctx.run.join("scr.orig");
    if !orig.exists() {
        let raw = read1(&p).unwrap_or_else(|| cur.to_string());
        let _ = fs::write(&orig, format!("{}|{}\n", p.display(), raw));
    }
    let raw = read1(&p).and_then(|x| x.parse::<i64>().ok()).unwrap_or(cur);
    let val = if fcc_unit_ua(&p, raw) { tgt * 1000 } else { tgt };
    if !write1(&p, &val.to_string()) { scr_mark_bad(ctx, &p); return 1; }
    match fcc_read_ma(&p) {
        Some(n) if n >= tgt * 8 / 10 && n <= tgt * 3 => {
            let _ = fs::write(ctx.run.join("scr.way"), "fcc\n");
            rt.scr_on = true; rt.scr_way = "fcc".into();
            let _ = fs::remove_file(ctx.run.join("scr.fail"));
            0
        }
        _ => { scr_mark_bad(ctx, &p); 1 }
    }
}

pub fn scr_tick(ctx: &Ctx, state: &State, zones: &[Zone], rt: &mut Rt) {
    let mode = state.get_or("temp_mode", "static");
    if mode == "off" {
        if rt.scr_on || ctx.run.join("scr.orig").exists() { scr_release(ctx, rt); }
        return;
    }
    if ctx.run.join("ovp.hold").exists() {
        if rt.scr_on || ctx.run.join("scr.orig").exists() { scr_release(ctx, rt); }
        return;
    }
    if state.get_or("ufcs_auto", "1") == "1" && ctx.run.join("ufcs.lease").exists() {
        if rt.scr_on || ctx.run.join("scr.orig").exists() { scr_release(ctx, rt); }
        return;
    }
    if state.get_or("boost", "1") == "1" && ctx.run.join("boost.tgt").exists() {
        // 切到 boost 前先恢复屏幕快充改过的节点，避免 ignore_screen_state 或 FCC 残留
        if rt.scr_on || ctx.run.join("scr.orig").exists() { scr_release(ctx, rt); }
        rt.scr_way.clear();
        rt.scr_log.clear();
        let _ = fs::remove_file(ctx.run.join("scr.way"));
        return;
    }
    let st = battery_status(ctx);
    if st != "Charging" {
        if rt.scr_on || ctx.run.join("scr.orig").exists() { scr_release(ctx, rt); }
        return;
    }
    if !rt.screen_on {
        scr_learn(ctx, 500);
        if scr_node(ctx).is_some() && (rt.scr_on || ctx.run.join("scr.orig").exists()) { scr_release(ctx, rt); }
        return;
    }
    scr_learn(ctx, 2500);
    let rc = scr_apply(ctx, rt);
    match rc {
        0 => {
            if rt.scr_log != rt.scr_way {
                if rt.scr_way == "kernel" { log::info(ctx, "charge", "亮屏快充：已接管（内核 ignore_screen_state）"); }
                else if rt.scr_way == "fcc" {
                    let n = fs::read_to_string(ctx.run.join("fcc.norm")).unwrap_or_default();
                    log::info(ctx, "charge", &format!("亮屏快充：已接管（回写 FCC，目标 {}mA）", n.trim()));
                }
                rt.scr_log = rt.scr_way.clone();
            }
        }
        2 => {
            if rt.screen_on && rt.scr_log != "wait" {
                log::info(ctx, "charge", "亮屏快充：还没有基准值，先息屏充一次再亮屏");
                rt.scr_log = "wait".into();
            }
        }
        _ => {
            if rt.scr_on { scr_release(ctx, rt); }
            if rt.screen_on {
                let now = crate::ctx::now_epoch();
                if rt.scr_log != "fail" || now - rt.scr_fail_at >= 1800 {
                    log::warn(ctx, "charge", "亮屏快充：本机不支持（无屏幕状态参数，也没有写得进去的电池侧电流节点）");
                    rt.scr_log = "fail".into(); rt.scr_fail_at = now;
                }
                let _ = fs::write(ctx.run.join("scr.fail"), "1\n");
            }
        }
    }
    let _ = zones;
}

fn boost_reset(ctx: &Ctx, rt: &mut Rt) {
    rt.boost_at = 0;
    let orig = ctx.run.join("boost.orig");
    if let Ok(s) = fs::read_to_string(&orig) {
        for line in s.lines() {
            if let Some((p, v)) = line.split_once('|') {
                if v.chars().all(|c| c.is_ascii_digit()) { let _ = write1(Path::new(p), v); }
            }
        }
    }
    for n in ["boost.tgt","boost.best","boost.pwr","boost.lock","boost.at","boost.try","boost.orig"] {
        let _ = fs::remove_file(ctx.run.join(n));
    }
}

pub fn reset_charge(ctx: &Ctx, state: &mut State, rt: &mut Rt) {
    cool_restore(ctx);
    boost_reset(ctx, rt);
    scr_release(ctx, rt);
    unlock_restore(ctx);
    uf_release(ctx, state, "reset");
    for p in [
        "/sys/module/oplus_chg/parameters/ignore_screen_state",
        "/sys/module/oplus_chg_v2/parameters/ignore_screen_state",
        "/sys/module/oplus_charge/parameters/ignore_screen_state",
        "/sys/module/oplus_chg/parameters/chg_ignore_screen_state",
    ] {
        if Path::new(p).exists() { let _ = write1(Path::new(p), "0"); }
    }
}

fn boost_hold(ctx: &Ctx, state: &State, rt: &mut Rt) {
    if ctx.run.join("ovp.hold").exists() { return; }
    let tgtf = ctx.run.join("boost.tgt");
    let Some(tgts) = fs::read_to_string(&tgtf).ok() else { return; };
    let Ok(tgt) = tgts.trim().parse::<i64>() else { return; };
    if tgt < 2500 { return; }
    let Some((p, cur)) = scr_pick(ctx, 0) else { return; };
    if cur >= tgt { return; }
    let orig = ctx.run.join("boost.orig");
    if !orig.exists() {
        let raw = read1(&p).unwrap_or_else(|| cur.to_string());
        let _ = fs::write(&orig, format!("{}|{}\n", p.display(), raw));
    }
    let raw = read1(&p).and_then(|x| x.parse::<i64>().ok()).unwrap_or(cur);
    let val = if fcc_unit_ua(&p, raw) { tgt * 1000 } else { tgt };
    if write1(&p, &val.to_string()) {
        if let Some(n) = fcc_read_ma(&p) {
            if n > 0 && n < tgt && n >= tgt * 9 / 10 {
                let _ = fs::write(&tgtf, format!("{}\n", n));
            }
        }
    } else {
        scr_mark_bad(ctx, &p);
        *(&mut rt.boost_log) = String::new();
    }
    let _ = state;
}

pub fn boost_tick(ctx: &Ctx, state: &State, rt: &mut Rt) {
    if state.get_or("boost", "1") != "1" || state.get_or("temp_mode", "static") == "off" {
        if ctx.run.join("boost.tgt").exists() { boost_reset(ctx, rt); }
        return;
    }
    if power::capacity(ctx).map(|c| c >= 70).unwrap_or(false) {
        if ctx.run.join("boost.tgt").exists() {
            boost_reset(ctx, rt);
            log::info(ctx, "charge", "功率助推：电量达到70%，停止");
        }
        return;
    }
    if battery_status(ctx) != "Charging" { boost_reset(ctx, rt); return; }
    if ctx.run.join("ovp.hold").exists() { return; }
    let up = uptime_secs() as i64;
    if up - rt.boost_at < 20 { return; }
    rt.boost_at = up;
    if ctx.run.join("boost.lock").exists() {
        let _ = fs::write(ctx.run.join("boost.at"), format!("{}\n", up));
        return;
    }
    let Some((p, cur)) = scr_pick(ctx, 0) else { return; };
    if cur < 800 { return; }
    let Some(pwr) = power::battery_power_w(ctx, state) else { return; };
    if pwr < 0.5 { return; }
    let pwr10 = (pwr * 10.0) as i64;
    let fixed = state.get_int_clamped("boost_ma", 0, 0, 12000);
    let tgtf = ctx.run.join("boost.tgt");
    if fixed > 0 {
        let prev = read_int(&tgtf).unwrap_or(0);
        if fixed != prev {
            let _ = fs::write(&tgtf, format!("{}\n", fixed));
            log::info(ctx, "charge", &format!("功率助推：按设定压 {}mA（当前 {}mA，{:.1}W）", fixed, cur, pwr));
        }
        let _ = fs::write(ctx.run.join("boost.at"), format!("{}\n", up));
        return;
    }
    if !tgtf.exists() {
        let tgt = (cur * 13 / 10).min(12000);
        if tgt <= cur { return; }
        let _ = fs::write(ctx.run.join("boost.best"), format!("{}\n", cur));
        let _ = fs::write(ctx.run.join("boost.pwr"), format!("{}\n", pwr10));
        let _ = fs::write(&tgtf, format!("{}\n", tgt));
        let _ = fs::write(ctx.run.join("boost.at"), format!("{}\n", up));
        log::info(ctx, "charge", &format!("功率助推：起步 {}mA → {}mA（当前 {:.1}W）", cur, tgt, pwr));
        return;
    }
    let tgt = read_int(&tgtf).unwrap_or(0);
    let prev = read_int(&ctx.run.join("boost.pwr")).unwrap_or(0);
    if tgt <= 0 { return; }
    if pwr10 >= prev + 20 {
        let _ = fs::write(ctx.run.join("boost.best"), format!("{}\n", tgt));
        let _ = fs::write(ctx.run.join("boost.pwr"), format!("{}\n", pwr10));
        let nt = (tgt * 112 / 100).min(12000);
        let _ = fs::write(&tgtf, format!("{}\n", nt));
        log::info(ctx, "charge", &format!("功率助推：{:.1}W → {:.1}W，目标提到 {}mA", prev as f64 / 10.0, pwr, nt));
    } else {
        let best = read_int(&ctx.run.join("boost.best")).unwrap_or(cur);
        let _ = fs::write(&tgtf, format!("{}\n", best));
        let _ = fs::write(ctx.run.join("boost.lock"), "1\n");
        log::info(ctx, "charge", &format!("功率助推：{}mA 没换来功率（{:.1}W → {:.1}W），回退 {}mA 并锁定", tgt, prev as f64 / 10.0, pwr, best));
    }
    let _ = fs::write(ctx.run.join("boost.at"), format!("{}\n", up));
    let _ = p;
    boost_hold(ctx, state, rt);
}

fn cool_node(ctx: &Ctx) -> Option<PathBuf> {
    let _ = ctx;
    for p in [ctx.oplus_chg.join("cool_down"), ctx.oplus_chg.join("oplus_cool_down"), PathBuf::from("/sys/class/oplus_chg/charger/cool_down")] {
        if p.exists() { return Some(p); }
    }
    None
}

fn rec_append(ctx: &Ctx, name: &str, line: &str) {
    let f = ctx.run.join(name);
    let mut s = fs::read_to_string(&f).unwrap_or_default();
    if !s.lines().any(|l| l == line) {
        s.push_str(line);
        s.push('\n');
        let _ = fs::write(&f, s);
    }
}

fn cool_restore(ctx: &Ctx) {
    let f = ctx.run.join("cool.orig");
    if let Ok(s) = fs::read_to_string(&f) {
        for line in s.lines() {
            let p: Vec<&str> = line.split('|').collect();
            if p.len() >= 2 && Path::new(p[0]).exists() { let _ = write1(Path::new(p[0]), p[1]); }
        }
    }
    let _ = fs::remove_file(&f);
}

pub fn cool_tick(ctx: &Ctx, state: &State, rt: &mut Rt) {
    if ctx.run.join("ovp.hold").exists() { return; }
    let Some(node) = cool_node(ctx) else { return; };
    let Some(cur) = read_int(&node) else { return; };
    if cur == 0 {
        rt.cool_low_at = 0;
        rt.cool_attach = 0;
        return;
    }
    if state.get_or("temp_mode", "static") == "off" { return; }
    if state.get_or("cool_unlock", "1") != "1" { return; }
    if battery_status(ctx) != "Charging" {
        rt.cool_attach = 0;
        rt.cool_low_at = 0;
        return;
    }
    let up = uptime_secs() as i64;
    // PKB110 默认放开解锁；pkbunlock off 时才保持旧版兼容锁
    if crate::ctx::model() == "PKB110" && state.get_or("pkb_unlock", "1") != "1" {
        if rt.cool_log != "pkb-hold" {
            rt.cool_log = "pkb-hold".into();
            log::warn(ctx, "charge", "PKB110 兼容锁生效：cool_down 保持不干预（pkbunlock on 可放开）");
        }
        return;
    }
    // 壳温模拟没成功时，cool_down 的成因无法判断，不冒险写 0
    if !thermal::shell_state_file(ctx).ok { return; }
    // 2.5A 阈值会把 15W 档（约 3.5A）误判成“正常充电”，导致 cool_down
    // 一直不被清掉。改为只在非常高流（约 100W/9A 以上）时放弃干预。
    let bcc = power::bcc_parse(ctx);
    if let Some(ma) = power::current_ma(ctx, &bcc) {
        if ma.abs() >= 6000 { rt.cool_low_at = 0; return; }
    }
    if rt.cool_attach == 0 || up < rt.cool_attach {
        rt.cool_attach = up;
        rt.cool_low_at = 0;
        return;
    }
    if up - rt.cool_attach < 30 { return; }
    if rt.cool_pause_until > up { return; }
    if node.exists() {
        let orig = ctx.run.join("cool.orig");
        if let Ok(s) = fs::read_to_string(&orig) {
            let p: Vec<&str> = s.trim().split('|').collect();
            if p.len() >= 4 {
                let at: i64 = p[2].parse().unwrap_or(0);
                if up < at { let _ = fs::remove_file(&orig); return; }
                if up - at >= 20 {
                    let cur2 = read_int(&node).unwrap_or(-1);
                    if cur2 != 0 {
                        let _ = fs::write(ctx.run.join("cool.wait"), format!("{}|60\n", up));
                        let _ = fs::remove_file(&orig);
                        log::info(ctx, "charge", &format!("系统恢复档位 {}，暂停 cool_down 干预 60 秒", cur2));
                        return;
                    }
                    let prevp: i64 = p[3].parse().unwrap_or(0);
                    let pwr = power::battery_power_w(ctx, state).map(|x| x as i64).unwrap_or(0);
                    if pwr < prevp + 2 {
                        cool_restore(ctx);
                        let f = ctx.run.join("cool.bad");
                        let n = fs::read_to_string(&f).ok().and_then(|x| x.split('|').nth(1).and_then(|y| y.trim().parse::<i64>().ok())).unwrap_or(0) + 1;
                        let _ = fs::write(&f, format!("{}|{}\n", up, n));
                        if n >= 3 { log::warn(ctx, "charge", "降流解锁：写入后功率没起来，已还原 cool_down，本次开机不再尝试"); }
                        else {
                            let _ = fs::write(ctx.run.join("cool.wait"), format!("{}|120\n", up));
                            log::warn(ctx, "charge", &format!("降流解锁：写入后功率没起来（第 {}/3 次），已还原，2 分钟后再试", n));
                        }
                        return;
                    }
                    let _ = fs::remove_file(&orig);
                    let _ = fs::remove_file(ctx.run.join("cool.bad"));
                    log::info(ctx, "charge", &format!("档位仍为 0，电池侧功率回升：{}W→{}W", prevp, pwr));
                    rt.cool_pause_until = up + 60;
                    rt.cool_low_at = 0;
                    return;
                } else {
                    return;
                }
            }
        }
        let bad_n = fs::read_to_string(ctx.run.join("cool.bad")).ok()
            .and_then(|x| x.split('|').nth(1).and_then(|y| y.trim().parse::<i64>().ok())).unwrap_or(0);
        if bad_n >= 3 { return; }
        if let Ok(s) = fs::read_to_string(ctx.run.join("cool.wait")) {
            let p: Vec<&str> = s.trim().split('|').collect();
            if p.len() >= 2 {
                let at: i64 = p[0].parse().unwrap_or(0);
                let cd: i64 = p[1].parse().unwrap_or(60);
                if up < at { let _ = fs::remove_file(ctx.run.join("cool.wait")); }
                else if up - at < cd { return; }
                else { let _ = fs::remove_file(ctx.run.join("cool.wait")); }
            }
        }
        if cur > 0 {
            let Some(bt) = battery_temp(ctx) else { return; };
            if bt >= 40 { rt.cool_low_at = 0; return; }
            let pwr = power::battery_power_w(ctx, state).map(|x| x as i64).unwrap_or(0);
            // 15W 本身就是常见的 thermal 档；只有 >=30W 才认为不是降流。
            if pwr <= 0 || pwr >= 30 { rt.cool_low_at = 0; return; }
            // 档位必须稳定 8 秒才写入，避免插电瞬态被误判成降流
            if rt.cool_low_at == 0 || rt.cool_level != cur || up - rt.cool_low_at > 45 {
                rt.cool_level = cur;
                rt.cool_low_at = up;
                return;
            }
            if up - rt.cool_low_at < 8 { return; }
            let _ = fs::write(ctx.run.join("cool.orig"), format!("{}|{}|{}|{}\n", node.display(), cur, up, pwr));
            if write1(&node, "0") && read_int(&node) == Some(0) {
                rt.cool_prev_p = pwr; rt.cool_log = "0".into();
                rt.cool_pause_until = up + 60;
                rt.cool_low_at = 0;
                log::info(ctx, "charge", &format!("降流解锁：cool_down {} → 0（电池 {}℃ 功率 {}W），20 秒后复查", cur, bt, pwr));
            } else {
                let _ = fs::remove_file(ctx.run.join("cool.orig"));
                log::warn(ctx, "charge", &format!("降流解锁失败：{} 写不进去", node.display()));
            }
        }
    }
}

pub fn unlock_restore(ctx: &Ctx) {
    let f = ctx.run.join("unlock.orig");
    let Ok(s) = fs::read_to_string(&f) else { return; };
    let mut left = String::new();
    for line in s.lines() {
        if let Some((p, v)) = line.split_once('|') {
            let pb = Path::new(p);
            if !pb.exists() { continue; }
            match read1(pb) {
                Some(cur) if cur == v => continue,
                Some(cur) if cur == "0" && write1(pb, v) => continue,
                _ => {}
            }
            left.push_str(line); left.push('\n');
        }
    }
    if left.is_empty() { let _ = fs::remove_file(&f); }
    else { let _ = fs::write(&f, left); }
}

pub fn unlock_tick(ctx: &Ctx, state: &State, rt: &mut Rt) {
    if ctx.run.join("ovp.hold").exists() { unlock_restore(ctx); return; }
    if state.get_or("chg_unlock", "0") != "1" { unlock_restore(ctx); return; }
    if battery_status(ctx) != "Charging" { return; }
    let nodes = [
        ctx.ps.join("battery/charge_control_limit"),
        ctx.ps.join("battery/thermal_charging"),
        ctx.ps.join("battery/step_charging"),
        ctx.oplus_chg.join("thermal_charging"),
        ctx.oplus_chg.join("step_charging"),
    ];
    let mut n = 0;
    for p in nodes.iter() {
        if !p.is_file() { continue; }
        let Some(cur) = read_int(p) else { continue; };
        if cur == 0 { continue; }
        rec_append(ctx, "unlock.orig", &format!("{}|{}", p.display(), cur));
        if write1(p, "0") && read_int(p) == Some(0) { n += 1; }
    }
    let now = crate::ctx::now_epoch();
    if n > 0 && now - rt.unlock_at >= 60 {
        rt.unlock_at = now;
        log::info(ctx, "charge", &format!("阶梯解锁：{} 个节点写 0（原值备份在 run/unlock.orig）", n));
    }
}

pub fn ovp_mv(ctx: &Ctx, state: &State) -> Option<i64> {
    let v = power::ps_attr(ctx, "voltage_now")?.parse::<i64>().ok()?;
    let mut v = if v > 0 && v < 20000 { v * 1000 } else { v };
    v /= 1000;
    if v < 3000 { return None; }
    if v >= 6000 {
        let c = power::cells_resolve(ctx, state, 0, 0, Some(v));
        if c.cells >= 2 { v /= c.cells; }
    }
    Some(v)
}

pub fn ovp_fire(ctx: &Ctx, state: &mut State, zones: &[Zone], rt: &mut Rt, mv: i64, hard: bool) {
    let up = uptime_secs();
    let _ = fs::write(ctx.run.join("ovp.hold"), format!("{}|{}|{}\n", up, mv, if hard { "hard" } else { "soft" }));
    rt.ovp_n = 0;
    uf_release(ctx, state, "电压红线");
    cool_restore(ctx);
    boost_reset(ctx, rt);
    scr_release(ctx, rt);
    let _ = shell_apply(ctx, zones, 0);
    thermal::clear_scope(ctx, zones, "batt");
    unlock_restore(ctx);
    log::warn(ctx, "charge", &format!("电压红线：{}mV 触发（{}），已请求撤销干预，锁存到拔线", mv,
        if hard { "硬线 4610mV 单拍" } else { "连两拍超红线" }));
}

pub fn ovp_tick(ctx: &Ctx, state: &mut State, zones: &[Zone], rt: &mut Rt) {
    if state.get_or("ovp_guard", "1") != "1" {
        let _ = fs::remove_file(ctx.run.join("ovp.hold"));
        rt.ovp_n = 0;
        return;
    }
    let warn = state.get_int_clamped("ovp_mv", 4575, 4300, 4650);
    if !usb_present(ctx) {
        if ctx.run.join("ovp.hold").exists() {
            let _ = fs::remove_file(ctx.run.join("ovp.hold"));
            log::info(ctx, "charge", "电压红线：已拔线，锁存解除");
        }
        rt.ovp_n = 0;
        return;
    }
    if ctx.run.join("ovp.hold").exists() { return; }
    let Some(mv) = ovp_mv(ctx, state) else { rt.ovp_n = 0; return; };
    if mv <= 4200 { rt.ovp_n = 0; return; }
    if mv >= 4610 { ovp_fire(ctx, state, zones, rt, mv, true); return; }
    if mv >= warn {
        rt.ovp_n += 1;
        if rt.ovp_n >= 2 { ovp_fire(ctx, state, zones, rt, mv, false); }
    } else { rt.ovp_n = 0; }
}

fn uf_dir(ctx: &Ctx, proto: &str) -> Option<PathBuf> {
    let up = match proto { "ufcs" => "UFCS", "pps" => "PPS", _ => return None };
    for n in [format!("{}_CURR", up), up.to_string(), format!("{}_curr", up.to_ascii_lowercase())] {
        let d = ctx.votable.join(n);
        if d.join("force_val").exists() { return Some(d); }
    }
    if let Ok(rd) = fs::read_dir(&ctx.votable) {
        for e in rd.flatten() {
            let n = e.file_name().to_string_lossy().to_ascii_lowercase();
            let d = e.path();
            if !d.join("force_val").exists() { continue; }
            if proto == "ufcs" && n.contains("ufcs") { return Some(d); }
            if proto == "pps" && n.contains("pps") { return Some(d); }
        }
    }
    None
}

fn uf_unit_ua(ctx: &Ctx) -> bool {
    read1(&ctx.data.join("ufcs.unit")).as_deref() == Some("ua")
}

fn uf_read(ctx: &Ctx, dir: &Path) -> Option<(i64, bool)> {
    let raw = read1(&dir.join("force_val"))?.parse::<i64>().ok()?;
    let mut ua = uf_unit_ua(ctx) || raw > 12000;
    if raw > 12000 {
        ua = true;
        let _ = fs::write(ctx.data.join("ufcs.unit"), "ua\n");
    }
    Some((if ua { raw / 1000 } else { raw }, ua))
}

fn uf_put(ctx: &Ctx, dir: &Path, ma: i64, ua: bool) -> bool {
    let v = if ua { ma * 1000 } else { ma };
    let _ = ctx;
    write1(&dir.join("force_val"), &v.to_string())
}

fn uf_active(dir: &Path) -> bool {
    read1(&dir.join("force_active")).as_deref() == Some("1")
}

fn uf_soft(ctx: &Ctx, sec: i64) { let _ = fs::write(ctx.run.join("ufcs.soft"), format!("{} {}\n", uptime_secs(), sec)); }
fn uf_cool(ctx: &Ctx, sec: i64) { let _ = fs::write(ctx.run.join("ufcs.cool"), format!("{} {}\n", uptime_secs(), sec)); }

fn uf_wait_ok(file: &Path, def: i64) -> bool {
    let Ok(s) = fs::read_to_string(file) else { return true; };
    let f: Vec<&str> = s.split_whitespace().collect();
    let at: i64 = f.first().and_then(|x| x.parse().ok()).unwrap_or(0);
    let w: i64 = f.get(1).and_then(|x| x.parse().ok()).unwrap_or(def);
    let up = uptime_secs() as i64;
    if up < at { let _ = fs::remove_file(file); return true; }
    up - at >= w
}

fn uf_effective(ctx: &Ctx, dir: &Path) -> Option<i64> {
    let _ = ctx;
    let s = fs::read_to_string(dir.join("status")).ok()?;
    let mut eff = None;
    for line in s.lines() {
        let Some(pos) = line.find("effective=") else { continue; };
        let rest = &line[pos + 10..];
        // OPPO 的 status 行常见格式是 "effective=1 v=3000"；
        // 原版 shell 解析的是 v= 后面的值，而不是 effective= 后面的布尔/状态值。
        let val = if let Some(i) = rest.find(" v=") {
            Some(&rest[i + 3..])
        } else if let Some(i) = rest.rfind("v=") {
            Some(&rest[i + 2..])
        } else {
            Some(rest)
        };
        if let Some(val) = val {
            let n: String = val.chars().take_while(|c| c.is_ascii_digit()).collect();
            if let Ok(v) = n.parse::<i64>() {
                eff = Some(if v > 12000 { v / 1000 } else { v });
            }
        }
    }
    eff
}

pub fn uf_probe(ctx: &Ctx) -> String {
    let mut o = String::new();
    for proto in ["ufcs", "pps"] {
        let Some(dir) = uf_dir(ctx, proto) else { continue; };
        let fv = read1(&dir.join("force_val")).unwrap_or_default();
        let fa = read1(&dir.join("force_active")).unwrap_or_default();
        let eff = uf_effective(ctx, &dir).map(|v| v.to_string()).unwrap_or_else(|| "?".into());
        o.push_str(&format!("UFCS/PPS {}: force_val={} force_active={} effective={}\n", dir.display(), fv, fa, eff));
        if let Ok(s) = fs::read_to_string(dir.join("status")) {
            for line in s.lines() {
                if line.contains("effective=") { o.push_str(&format!("  {}\n", line.trim())); }
            }
        }
    }
    o
}

fn uf_charging(ctx: &Ctx) -> bool {
    let st = battery_status(ctx);
    if st == "Charging" || st == "Full" { return true; }
    if let Some(i) = power::chg_current(ctx, &power::bcc_parse(ctx)) {
        return i <= -300000;
    }
    false
}

pub fn uf_release(ctx: &Ctx, state: &mut State, why: &str) {
    let lease = ctx.run.join("ufcs.lease");
    if let Ok(s) = fs::read_to_string(&lease) {
        let f: Vec<&str> = s.split_whitespace().collect();
        if f.len() >= 2 {
            let p = f[0];
            let orig: i64 = f[1].parse().unwrap_or(0);
            if let Some(dir) = uf_dir(ctx, p) {
                let ua = uf_unit_ua(ctx);
                let now = uf_read(ctx, &dir).map(|x| x.0).unwrap_or(0);
                let act = fs::read_to_string(ctx.run.join("ufcs.act.orig")).unwrap_or_default();
                let act = act.trim();
                let _ = write1(&dir.join("force_active"), if act == "1" { "1" } else { "0" });
                if now != orig {
                    let _ = uf_put(ctx, &dir, orig, ua);
                }
            }
        }
    }
    let _ = fs::remove_file(&lease);
    let _ = fs::remove_file(ctx.run.join("ufcs.state"));
    let _ = fs::remove_file(ctx.run.join("ufcs.act.orig"));
    log::info(ctx, "charge", &format!("UFCS 交还：{}", why));
    let _ = state;
}

fn uf_state_write(ctx: &Ctx, p: &str, ma: i64, mv: i64) {
    let _ = fs::write(ctx.run.join("ufcs.state"), format!("{} {} {}\n", p, ma, mv));
}

fn uf_engage(ctx: &Ctx, state: &State, proto: &str) {
    let Some(dir) = uf_dir(ctx, proto) else { return; };
    if !dir.join("force_val").is_file() { return; }
    if power::capacity(ctx).map(|c| c >= 70).unwrap_or(false) { return; }
    let Some((orig, ua)) = uf_read(ctx, &dir) else {
        uf_soft(ctx, 120); log::info(ctx, "charge", "UFCS 票值读不到，暂不接管"); return;
    };
    let force = state.get_or("ufcs_force", "0") == "1";
    let max_ma = state.get_int_clamped("ufcs_max", 6000, 3000, 12000);
    let mut start = orig.min(max_ma);
    if orig < 800 {
        let eff = uf_effective(ctx, &dir).unwrap_or(0);
        if eff >= 800 {
            if eff >= 3000 && !force {
                log::info(ctx, "charge", &format!("UFCS 额度 {}mA 由系统自管，不接管（ufcs force on 可强制接管）", eff));
                uf_soft(ctx, 300); return;
            }
            if eff >= 3000 && force {
                log::info(ctx, "charge", &format!("UFCS 强制接管：系统额度 {}mA，上限 {}mA", eff, max_ma));
            }
            start = eff.min(max_ma);
        } else {
            let raw = fs::read_to_string(dir.join("status")).unwrap_or_default();
            let line = raw.lines().find(|l| l.contains("effective=")).unwrap_or("").trim().to_string();
            log::info(ctx, "charge", &format!("UFCS 票值 {}mA、effective={}，暂不接管（20 秒后重试） status={}", orig, eff, line));
            uf_soft(ctx, 20); return;
        }
    }
    let act = read1(&dir.join("force_active")).unwrap_or_else(|| "0".into());
    let _ = fs::write(ctx.run.join("ufcs.act.orig"), format!("{}\n", if act == "1" { "1" } else { "0" }));
    let _ = fs::write(ctx.run.join("ufcs.lease"), format!("{} {} {}\n", proto, orig, start));
    if !uf_put(ctx, &dir, start, ua) {
        let _ = fs::remove_file(ctx.run.join("ufcs.lease"));
        let _ = fs::remove_file(ctx.run.join("ufcs.act.orig"));
        let _ = fs::write(ctx.run.join("ufcs.hold"), "1\n");
        log::warn(ctx, "charge", "UFCS 节点写不进，本次开机不再尝试");
        return;
    }
    let ok = uf_read(ctx, &dir).map(|x| x.0 >= start * 9 / 10).unwrap_or(false);
    if !ok {
        let _ = write1(&dir.join("force_active"), &act);
        let _ = uf_put(ctx, &dir, orig, ua);
        let _ = fs::remove_file(ctx.run.join("ufcs.lease"));
        let _ = fs::remove_file(ctx.run.join("ufcs.act.orig"));
        let _ = fs::write(ctx.run.join("ufcs.hold"), "1\n");
        uf_cool(ctx, 300);
        log::warn(ctx, "charge", &format!("UFCS 票值未被接受（写 {}mA），已撤销", start));
        return;
    }
    let _ = write1(&dir.join("force_active"), "1");
    let _ = fs::remove_file(ctx.run.join("ufcs.soft"));
    let mv = state.get_int("ufcs_mv", 4400);
    uf_state_write(ctx, proto, start, mv);
    log::info(ctx, "charge", &format!("UFCS 接管：协议={} 起点={}mA 目标={}mV", proto, start, mv));
}

pub fn uf_tick(ctx: &Ctx, state: &State, rt: &mut Rt) {
    if ctx.run.join("ovp.hold").exists() { return; }
    let (p, _why) = resolve_proto(ctx);
    let lease = ctx.run.join("ufcs.lease");
    if lease.exists() {
        // 低电量接管后，功率/电压闭环不能一直持续到高电量；
        // 否则 PPS/UFCS 会把充电器电压推高，触发充电器降回 5V。
        if power::capacity(ctx).map(|c| c >= 70).unwrap_or(false) {
            let mut st = state.clone();
            uf_release(ctx, &mut st, "电量达到70%，交还");
            return;
        }
        if p != "ufcs" && p != "pps" {
            rt.uf_pmiss += 1;
            if rt.uf_pmiss >= 4 { uf_release(ctx, &mut state.clone(), &format!("协议转为 {}", p)); }
            return;
        }
        rt.uf_pmiss = 0;
        if !uf_charging(ctx) {
            rt.uf_stmiss += 1;
            if rt.uf_stmiss >= 3 { uf_release(ctx, &mut state.clone(), "不在充电"); }
            return;
        }
        rt.uf_stmiss = 0;
        let tmax = state.get_int("ufcs_t", 0);
        if tmax >= 36 {
            if let Some(t) = battery_temp(ctx) {
                if t >= tmax { uf_release(ctx, &mut state.clone(), &format!("电池 {}℃", t)); uf_cool(ctx, 300); return; }
            }
        }
        let Some(dir) = uf_dir(ctx, &p) else { uf_release(ctx, &mut state.clone(), "节点消失"); return; };
        if !uf_active(&dir) {
            rt.uf_miss += 1;
            let _ = write1(&dir.join("force_active"), "1");
            if rt.uf_miss >= 3 {
                rt.uf_miss = 0; rt.uf_revive += 1;
                if rt.uf_revive >= 4 { rt.uf_revive = 0; uf_release(ctx, &mut state.clone(), "系统连续收回票权"); uf_cool(ctx, 60); return; }
                log::info(ctx, "charge", &format!("票权被系统收回，重夺第 {} 次", rt.uf_revive));
            }
        } else { rt.uf_miss = 0; rt.uf_revive = 0; }
        let Some(mv) = power::cell_mv(ctx, state) else { return; };
        let tgt = state.get_int_clamped("ufcs_mv", 4400, 4000, 4600);
        let ovp_on = state.get_or("ovp_guard", "1") == "1";
        let warn = state.get_int_clamped("ovp_mv", 4575, 4300, 4650);
        let mut ma = fs::read_to_string(ctx.run.join("ufcs.state")).unwrap_or_default()
            .split_whitespace().nth(1).and_then(|x| x.parse::<i64>().ok())
            .or_else(|| fs::read_to_string(ctx.run.join("ufcs.lease")).ok()
                .and_then(|s| s.split_whitespace().nth(2).and_then(|x| x.parse::<i64>().ok())))
            .unwrap_or(0);
        // OVP 关闭时，UFCS 不应再按 ovp_mv 撤票；否则用户关闭红线后仍会被
        // 这里的独立红线判断反复交还，功率永远起不来。
        if ovp_on && mv >= warn - 35 {
            uf_release(ctx, &mut state.clone(), &format!("端电压 {}mV 逼近红线", mv));
            uf_cool(ctx, 60);
            return;
        }
        if mv >= tgt + 120 && ma > 1500 {
            ma = 1500;
            if uf_put(ctx, &dir, ma, uf_unit_ua(ctx)) {
                uf_state_write(ctx, &p, ma, mv);
                log::info(ctx, "charge", &format!("UFCS 端电压 {}mV 超过目标 +120mV，票值压到 1500mA", mv));
                return;
            }
            uf_release(ctx, &mut state.clone(), "票值写不进"); return;
        }
        if mv < tgt - 80 {
            if let Some((cur, _)) = uf_read(ctx, &dir) {
                if cur < ma && uf_put(ctx, &dir, ma, uf_unit_ua(ctx)) {
                    uf_state_write(ctx, &p, ma, mv);
                }
            }
        }
        let err = tgt - mv;
        if err.abs() <= 50 { return; }
        let max_ma = state.get_int_clamped("ufcs_max", 6000, 3000, 12000);
        if ma > max_ma {
            ma = max_ma;
            if !uf_put(ctx, &dir, ma, uf_unit_ua(ctx)) { uf_release(ctx, &mut state.clone(), "票值写不进"); return; }
            uf_state_write(ctx, &p, ma, mv);
        }
        let raw = if err < 0 { (err * 10).max(-3000) } else { (err / 4).min(200) };
        let nma = (ma + raw).clamp(800, max_ma);
        if nma != ma {
            ma = nma;
            if !uf_put(ctx, &dir, ma, uf_unit_ua(ctx)) { uf_release(ctx, &mut state.clone(), "票值写不进"); return; }
            uf_state_write(ctx, &p, ma, mv);
        }
        return;
    }
    if state.get_or("ufcs_auto", "1") != "1" { return; }
    if ctx.run.join("ufcs.hold").exists() { return; }
    if p != "ufcs" && p != "pps" { return; }
    if !rt.screen_on { return; }
    if !uf_charging(ctx) { return; }
    let tmax = state.get_int("ufcs_t", 0);
    if tmax >= 36 {
        if let Some(t) = battery_temp(ctx) { if t >= tmax { return; } }
    }
    if !uf_wait_ok(&ctx.run.join("ufcs.cool"), 300) { return; }
    if !uf_wait_ok(&ctx.run.join("ufcs.soft"), 120) { return; }
    uf_engage(ctx, state, &p);
}

pub fn boost_hold_tick(ctx: &Ctx, state: &State, rt: &mut Rt) {
    boost_hold(ctx, state, rt);
}
