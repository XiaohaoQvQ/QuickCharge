use crate::ctx::{cmd_out, read1, read_int, read_lines, read_trim, run_cmd, sysbin, uptime_secs, write1, Ctx};
use crate::log;
use crate::power::{self, battery_temp, battery_status};
use crate::state::State;
use crate::thermal::{self, shell_apply, shell_state_file, shell_target, Class, Zone};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};


/* Horae 温控服务：配置覆盖开启时停用；关闭覆盖层、reset、uninstall 时恢复。 */
pub fn horae_stop(ctx: &Ctx) {
    let p = sysbin("stop");
    let _ = run_cmd(&p, &["horae"]);
    log::info(ctx, "thermal", "horae：已停止");
}

pub fn horae_start(ctx: &Ctx) {
    let p = sysbin("start");
    let _ = run_cmd(&p, &["horae"]);
    log::info(ctx, "thermal", "horae：已尝试启动");
}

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
            /* usb/online=0 只说明没有有线输入；无线充电时电池状态仍可能是
             * Charging。不能在这里直接返回 false，否则 OVP 整段被跳过。 */
            if matches!(v.as_str(), "1" | "Y" | "y" | "yes" | "true") { return true; }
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
            ovp_n: 0, boost_at: 0, boost_log: String::new(),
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
        /* RMX5200 实际是 WIRED_FCC / WLS_FCC；优先于 sysfs 里那些只读的
         * bcc_current / normal_current_now，否则会先选中只读节点后写失败。 */
        ctx.votable.join("WIRED_FCC/force_val"),
        ctx.votable.join("WLS_FCC/force_val"),
        ctx.votable.join("FCC/force_val"),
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

fn fcc_is_votable(p: &Path) -> bool {
    let name = p.parent().and_then(|x| x.file_name())
        .map(|x| x.to_string_lossy().to_ascii_uppercase()).unwrap_or_default();
    p.to_string_lossy().contains("/oplus-votable/") || name.contains("FCC")
}

fn fcc_active_path(p: &Path) -> Option<PathBuf> {
    if p.file_name().map(|x| x == "force_val").unwrap_or(false) {
        let a = p.with_file_name("force_active");
        if a.is_file() { return Some(a); }
    }
    None
}

fn fcc_active(p: &Path) -> bool {
    fcc_active_path(p).and_then(|a| read1(&a)).map(|v| v == "1").unwrap_or(true)
}

fn fcc_write_proc(p: &Path, s: &str) -> Result<(), String> {
    /* proc 的 force_val 不接受 O_TRUNC；write1/fs::write 会带 O_TRUNC 导致 EINVAL。 */
    let mut f = fs::OpenOptions::new().write(true).open(p)
        .map_err(|e| format!("open {}: {}", p.display(), e))?;
    f.write_all(s.as_bytes()).map_err(|e| format!("write {}: {}", p.display(), e))
}

fn fcc_write(p: &Path, val: i64) -> Result<(), String> {
    /* 新平台有的 votable 要求先置 force_active，才接受 force_val；原版顺序
     * 是 val 后 active，这里先激活再写值，并保留具体 IO 错误给日志。 */
    if let Some(a) = fcc_active_path(p) {
        fcc_write_proc(&a, "1\n")?;
    }
    fcc_write_proc(p, &format!("{}\n", val))?;
    Ok(())
}

fn fcc_restore(p: &Path, val: &str, act: Option<&str>) {
    if fcc_is_votable(p) {
        let _ = fcc_write_proc(p, &format!("{}\n", val));
    } else {
        let _ = write1(p, val);
    }
    if let Some(a) = fcc_active_path(p) {
        if let Some(act) = act {
            if fcc_is_votable(p) { let _ = fcc_write_proc(&a, &format!("{}\n", act)); }
            else { let _ = write1(&a, act); }
        }
    }
}

fn fcc_orig_line(p: &Path, raw: &str) -> String {
    let act = fcc_active_path(p).and_then(|a| read1(&a)).unwrap_or_else(|| "-".into());
    format!("{}|{}|{}\n", p.display(), raw, act)
}

fn fcc_read_ma(p: &Path) -> Option<i64> {
    let raw = read1(p)?.parse::<i64>().ok()?;
    let a = raw.abs();
    let s = p.to_string_lossy();
    if fcc_is_votable(p) {
        /* FCC/force_val 的单位是 mA，65000 是驱动使用的最大值。 */
        return Some(if a > 100000 { raw / 1000 } else { raw });
    }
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
    if fcc_is_votable(p) { return false; }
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
            /* OPlus votable FCC 在未激活时 force_val 常为 0；它仍然是可用节点，
             * 需要由写入流程置 force_active=1，不能因为当前值是 0 就丢掉。 */
            if fcc_is_votable(&p) && fcc_active_path(&p).is_some() {
                return Some((p, 12000));
            }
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
            let mut it = line.split('|');
            let (Some(p), Some(v)) = (it.next(), it.next()) else { continue; };
            let act = it.next();
            let pb = PathBuf::from(p);
            if pb.exists() {
                /* 即使 force_val 已经是原值，也要恢复 force_active，不能只看值。 */
                fcc_restore(&pb, v, act);
            }
        }
    }
    let _ = fs::remove_file(&f);
    let _ = fs::remove_file(ctx.run.join("scr.way"));
    let _ = fs::remove_file(ctx.run.join("scr.bad"));
    rt.scr_on = false;
    rt.scr_way.clear();
}

fn fcc_off(ctx: &Ctx) {
    /* scr_apply 发现 FCC 已经是目标值时不会写 scr.orig，后续 scr_release
     * 无法还原，FCC 票权会残留；UFCS 接管时必须直接关闭 force_active。
     * 不能只关 fcc.node：boost 可能选到另一个候选，或者 fcc.node 还没建立。 */
    for p in fcc_candidates(ctx) {
        let Some(a) = fcc_active_path(&p) else { continue; };
        if read1(&a).as_deref() == Some("1") {
            let _ = fcc_write_proc(&a, "0\n");
            log::info(ctx, "charge", &format!("UFCS 接管：关闭 FCC 票权 {}", p.display()));
        }
    }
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
    if cur >= tgt * 3 / 4 && fcc_active(&p) {
        let _ = fs::write(ctx.run.join("scr.way"), "fcc\n");
        rt.scr_on = true; rt.scr_way = "fcc".into();
        let _ = fs::remove_file(ctx.run.join("scr.fail"));
        return 0;
    }
    let orig = ctx.run.join("scr.orig");
    if !orig.exists() {
        let raw = read1(&p).unwrap_or_else(|| cur.to_string());
        let _ = fs::write(&orig, fcc_orig_line(&p, &raw));
    }
    let raw = read1(&p).and_then(|x| x.parse::<i64>().ok()).unwrap_or(cur);
    let val = if fcc_unit_ua(&p, raw) { tgt * 1000 } else { tgt };
    if let Err(e) = fcc_write(&p, val) {
        log::warn(ctx, "charge", &format!("亮屏快充：FCC 写入失败 path={} val={} err={}", p.display(), val, e));
        scr_mark_bad(ctx, &p);
        return 1;
    }
    match fcc_read_ma(&p) {
        Some(n) if n >= tgt * 8 / 10 && n <= tgt * 3 => {
            let _ = fs::write(ctx.run.join("scr.way"), "fcc\n");
            rt.scr_on = true; rt.scr_way = "fcc".into();
            let _ = fs::remove_file(ctx.run.join("scr.fail"));
            0
        }
        other => {
            log::warn(ctx, "charge", &format!("亮屏快充：FCC 回读不匹配 path={} val={} read={:?}", p.display(), val, other));
            scr_mark_bad(ctx, &p);
            1
        }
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
    /* lease 是 UFCS 已实际接管的唯一标志；不能再用 ufcs_auto 判断，
     * 否则 force=1 但 auto=0 时会同时保留 FCC 与 UFCS，两条电流环互相打架。 */
    if ctx.run.join("ufcs.lease").exists() {
        if rt.scr_on || ctx.run.join("scr.orig").exists() { scr_release(ctx, rt); }
        fcc_off(ctx);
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
            let mut it = line.split('|');
            let (Some(p), Some(v)) = (it.next(), it.next()) else { continue; };
            let act = it.next();
            if v.chars().all(|c| c.is_ascii_digit()) {
                let pb = Path::new(p);
                fcc_restore(pb, v, act);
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
    if ctx.run.join("ufcs.lease").exists() { return; }
    let tgtf = ctx.run.join("boost.tgt");
    let Some(tgts) = fs::read_to_string(&tgtf).ok() else { return; };
    let Ok(tgt) = tgts.trim().parse::<i64>() else { return; };
    if tgt < 2500 { return; }
    let Some((p, cur)) = scr_pick(ctx, 0) else { return; };
    if cur >= tgt && fcc_active(&p) { return; }
    let orig = ctx.run.join("boost.orig");
    if !orig.exists() {
        let raw = read1(&p).unwrap_or_else(|| cur.to_string());
        let _ = fs::write(&orig, fcc_orig_line(&p, &raw));
    }
    let raw = read1(&p).and_then(|x| x.parse::<i64>().ok()).unwrap_or(cur);
    let val = if fcc_unit_ua(&p, raw) { tgt * 1000 } else { tgt };
    if fcc_write(&p, val).is_ok() {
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
    /* UFCS 接管期间 FCC 与 UFCS 同时改电流会互相打架，表现为 40W↔0W 振荡。 */
    if ctx.run.join("ufcs.lease").exists() {
        if ctx.run.join("boost.tgt").exists() { boost_reset(ctx, rt); }
        fcc_off(ctx);
        return;
    }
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
    let up = uptime_secs() as i64;
    let disabled = state.get_or("temp_mode", "static") == "off"
        || state.get_or("cool_unlock", "1") != "1"
        || battery_status(ctx) != "Charging"
        || !thermal::shell_state_file(ctx).ok
        || (crate::ctx::model() == "PKB110" && state.get_or("pkb_unlock", "1") != "1");
    if disabled {
        if ctx.run.join("cool.orig").exists() { cool_restore(ctx); }
        rt.cool_attach = 0;
        rt.cool_low_at = 0;
        return;
    }
    /* 写入 0 后下一轮 cur 就是 0。旧代码在这里立刻 return，导致 cool.orig
     * 的 20 秒复查永远不可达，cool_down 会一直停在 0。先处理复查，再决定
     * 是否需要重新写入。 */
    let orig = ctx.run.join("cool.orig");
    if let Ok(s) = fs::read_to_string(&orig) {
        let p: Vec<&str> = s.trim().split('|').collect();
        if p.len() >= 4 {
            let at: i64 = p[2].parse().unwrap_or(0);
            if up < at {
                let _ = fs::remove_file(&orig);
            } else if cur != 0 {
                let _ = fs::write(ctx.run.join("cool.wait"), format!("{}|60\n", up));
                let _ = fs::remove_file(&orig);
                log::info(ctx, "charge", &format!("系统恢复档位 {}，暂停 cool_down 干预 60 秒", cur));
                rt.cool_attach = 0;
                rt.cool_low_at = 0;
                return;
            } else if up - at >= 20 {
                let prevp: i64 = p[3].parse().unwrap_or(0);
                let pwr = power::battery_power_w(ctx, state).map(|x| x as i64).unwrap_or(0);
                if pwr < prevp + 2 {
                    cool_restore(ctx);
                    let f = ctx.run.join("cool.bad");
                    let n = fs::read_to_string(&f).ok().and_then(|x| x.split('|').nth(1).and_then(|y| y.trim().parse::<i64>().ok())).unwrap_or(0) + 1;
                    let _ = fs::write(&f, format!("{}|{}\n", up, n));
                    if n >= 3 {
                        log::warn(ctx, "charge", "降流解锁：写入后功率没起来，已还原 cool_down，本次开机不再尝试");
                    } else {
                        let _ = fs::write(ctx.run.join("cool.wait"), format!("{}|120\n", up));
                        log::warn(ctx, "charge", &format!("降流解锁：写入后功率没起来（第 {}/3 次），已还原，2 分钟后再试", n));
                    }
                    rt.cool_attach = 0;
                    rt.cool_low_at = 0;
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
        } else {
            let _ = fs::remove_file(&orig);
        }
    }
    if cur == 0 {
        rt.cool_low_at = 0;
        rt.cool_attach = 0;
        return;
    }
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
    thermal::clear_scope(ctx, zones, "core");
    thermal::clear_scope(ctx, zones, "noncore");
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

/* UFCS 自适应上限：12000mA 超过适配器能力时，协议会反复掉回 none/vooc，
 * 每次重协商又立刻从 12000 起跳，表现就是 40W↔0W 循环。协议掉线后按
 * 实际使用值降 1/4，稳定 10 分钟后每次恢复 500mA。 */
fn uf_cap(ctx: &Ctx, max_ma: i64) -> i64 {
    let c = read1(&ctx.data.join("ufcs.cap"))
        .and_then(|x| x.trim().parse::<i64>().ok())
        .unwrap_or(max_ma);
    c.clamp(3000, max_ma)
}

fn uf_cap_set(ctx: &Ctx, v: i64) {
    let _ = fs::write(ctx.data.join("ufcs.cap"), format!("{}\n", v.clamp(3000, 12000)));
}

/* 功率采样会有单拍尖峰（适配器重协商、bcc 读瞬时值），直接用会把上限
 * 一下打到底；取最近 3 次的中位数再参与控制。 */
fn uf_pw_med(ctx: &Ctx, pw: f64) -> f64 {
    let f = ctx.run.join("ufcs.pw");
    let mut v: Vec<f64> = read1(&f).unwrap_or_default()
        .split(',')
        .filter_map(|x| x.trim().parse::<f64>().ok())
        .collect();
    v.push(pw);
    while v.len() > 3 { v.remove(0); }
    let _ = fs::write(&f, v.iter().map(|x| format!("{:.1}", x)).collect::<Vec<_>>().join(","));
    let mut s = v.clone();
    s.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    s[s.len() / 2]
}

/* 电压环单步：低于目标缓升（<=200mA），高于目标快降（<=1000mA），
 * 40mV 死区。纯函数，便于用模拟充电曲线验证不会形成极限环。 */
pub fn uf_step(ma: i64, mv: i64, tgt: i64, max_ma: i64) -> i64 {
    let err = tgt - mv;
    let n = if err > 40 {
        ma + (err / 4).min(200)
    } else if err < -40 {
        ma - ((-err) * 4).min(1000)
    } else {
        ma
    };
    n.clamp(800, max_ma.max(800))
}

/* 功率上限单步：返回新的自适应上限（None 表示不降）。纯函数，可模拟验证。 */
pub fn uf_power_step(ma: i64, pw: f64, pmax: i64, cur_cap: i64) -> Option<i64> {
    if pmax < 20 || ma <= 3000 || pw <= pmax as f64 * 1.03 { return None; }
    let nma = ((ma as f64) * (pmax as f64) * 92.0 / (pw * 100.0)).floor() as i64;
    let nma = nma.clamp(3000, (cur_cap - 100).max(3000));
    if nma < cur_cap { Some(nma) } else { None }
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
            let start: i64 = f.get(2).and_then(|x| x.parse().ok()).unwrap_or(0);
            let at: u64 = f.get(3).and_then(|x| x.parse().ok()).unwrap_or(0);
            if let Some(dir) = uf_dir(ctx, p) {
                let ua = uf_unit_ua(ctx);
                let now = uf_read(ctx, &dir).map(|x| x.0).unwrap_or(0);
                if (why.contains("协议转为") || why.contains("不在充电"))
                    && at > 0 && uptime_secs().saturating_sub(at) <= 180
                {
                    let used = if now > 0 { now } else { start };
                    if used > 3000 {
                        let cap = uf_cap(ctx, 12000);
                        let newcap = (used * 3 / 4).max(3000);
                        if newcap < cap {
                            uf_cap_set(ctx, newcap);
                            log::warn(ctx, "charge", &format!(
                                "UFCS 自适应降额：{}mA → {}mA（协议 {} 秒后掉线）",
                                used, newcap, uptime_secs().saturating_sub(at)));
                        }
                    }
                }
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
    let _ = fs::remove_file(ctx.run.join("ufcs.low"));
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
    let force = state.get_or("ufcs_force", "1") == "1";
    let max_ma = state.get_int_clamped("ufcs_max", 12000, 3000, 12000);
    let cap = uf_cap(ctx, max_ma);
    /* 从 8A 起跳：直接跳 12A 会瞬间把适配器打到过功率保护，再被降额。
     * 电压环每拍最多 +200mA 继续往上走，仍能到达上限。 */
    let ramp_start = cap.min(8000);
    let mut start = if force { ramp_start } else { orig.min(cap) };
    if orig < 800 {
        let eff = uf_effective(ctx, &dir).unwrap_or(0);
        if eff >= 800 {
            if eff >= 3000 && !force {
                log::info(ctx, "charge", &format!("UFCS 额度 {}mA 由系统自管，不接管（ufcs force on 可强制接管）", eff));
                uf_soft(ctx, 300); return;
            }
            if eff >= 3000 && force {
                log::info(ctx, "charge", &format!("UFCS 强制接管：系统额度 {}mA，上限 {}mA（自适应 {}mA），从 {}mA 起跳", eff, max_ma, cap, ramp_start));
            }
            start = if force { ramp_start } else { eff.min(cap) };
        } else {
            let raw = fs::read_to_string(dir.join("status")).unwrap_or_default();
            let line = raw.lines().find(|l| l.contains("effective=")).unwrap_or("").trim().to_string();
            log::info(ctx, "charge", &format!("UFCS 票值 {}mA、effective={}，暂不接管（20 秒后重试） status={}", orig, eff, line));
            uf_soft(ctx, 20); return;
        }
    }
    let act = read1(&dir.join("force_active")).unwrap_or_else(|| "0".into());
    let _ = fs::write(ctx.run.join("ufcs.act.orig"), format!("{}\n", if act == "1" { "1" } else { "0" }));
    let _ = fs::write(ctx.run.join("ufcs.lease"), format!("{} {} {} {}\n", proto, orig, start, uptime_secs()));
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
    if !ctx.run.join("ufcs.lease").exists() {
        /* 只能按真正断开（放电）清空；协议重协商瞬间 battery_status 会是
         * Not charging，之前用它判定会把刚降下来的上限立刻清掉。 */
        if power::battery_status(ctx) == "Discharging" {
            let _ = fs::remove_file(ctx.data.join("ufcs.cap"));
        }
    }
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
        if ovp_on && mv >= warn - 80 {
            uf_release(ctx, &mut state.clone(), &format!("端电压 {}mV 接近红线（提前 80mV）", mv));
            let _ = fs::write(ctx.run.join("ufcs.hold"), "1\n");
            uf_cool(ctx, 300);
            log::warn(ctx, "charge", &format!("UFCS 提前交还并锁定到拔线：{}mV / 红线 {}mV", mv, warn));
            return;
        }
        /* 以前超过目标 +120mV 直接把票值砍到 1500mA，电压掉下去再慢慢爬，
         * 形成 N 秒一个的锯齿；现在交给 uf_step 每拍最多 -1000mA 平滑降。 */
        if mv >= tgt + 120 && ma <= 1500 {
            uf_release(ctx, &mut state.clone(), &format!("端电压 {}mV 持续高于目标", mv));
            let _ = fs::write(ctx.run.join("ufcs.hold"), "1\n");
            uf_cool(ctx, 300);
            log::warn(ctx, "charge", &format!("UFCS 目标电压不可达，交还并锁定到拔线：{}mV / 目标 {}mV", mv, tgt));
            return;
        }
        if mv < tgt - 80 {
            if let Some((cur, _)) = uf_read(ctx, &dir) {
                if cur < ma && uf_put(ctx, &dir, ma, uf_unit_ua(ctx)) {
                    uf_state_write(ctx, &p, ma, mv);
                }
            }
        }
        /* 每 30 秒打一次运行快照，方便判断 40W↔0W 时是票值、effective
         * 还是电池侧电流在跳。 */
        let dbg = ctx.run.join("ufcs.dbg");
        let last = read1(&dbg).and_then(|x| x.trim().parse::<u64>().ok()).unwrap_or(0);
        let now_up = uptime_secs();
        if now_up.saturating_sub(last) >= 30 {
            let _ = fs::write(&dbg, format!("{}\n", now_up));
            let fv = read1(&dir.join("force_val")).unwrap_or_default();
            let fa = read1(&dir.join("force_active")).unwrap_or_default();
            let eff = uf_effective(ctx, &dir).map(|v| v.to_string()).unwrap_or_else(|| "?".into());
            let bcc = power::bcc_parse(ctx);
            let cur = power::current_ma(ctx, &bcc).unwrap_or(0).abs();
            let pw = power::battery_power_w(ctx, state).unwrap_or(0.0);
            log::info(ctx, "charge", &format!(
                "UFCS 运行：票值={}mA active={} effective={} 端电压={}mV 电池={}mA {:.1}W 上限={}mA",
                fv.trim(), fa.trim(), eff, mv, cur, pw, uf_cap(ctx, state.get_int_clamped("ufcs_max", 12000, 3000, 12000))));
        }
        /* 票值写进去了但实测功率远低于票值（force_val/effective 都正常、
         * 电池电流只有几百 mA）时，按实测继续降额，而不是等协议掉线。 */
        let lowf = ctx.run.join("ufcs.low");
        let pw_now = power::battery_power_w(ctx, state).unwrap_or(0.0);
        if ma >= 6000 && pw_now < 10.0 {
            let since = read1(&lowf).and_then(|x| x.trim().parse::<u64>().ok()).unwrap_or(0);
            if since == 0 {
                let _ = fs::write(&lowf, format!("{}\n", uptime_secs()));
            } else if uptime_secs().saturating_sub(since) >= 15 {
                let hard = state.get_int_clamped("ufcs_max", 12000, 3000, 12000);
                let nc = (uf_cap(ctx, hard) * 3 / 4).max(3000);
                if nc < uf_cap(ctx, hard) {
                    uf_cap_set(ctx, nc);
                    uf_put(ctx, &dir, nc, uf_unit_ua(ctx));
                    uf_state_write(ctx, &p, nc, mv);
                    log::warn(ctx, "charge", &format!(
                        "UFCS 实测 {:.1}W 远低于票值 {}mA（effective={}），上限降至 {}mA",
                        pw_now, ma, uf_effective(ctx, &dir).map(|v| v.to_string()).unwrap_or_else(|| "?".into()), nc));
                }
                let _ = fs::remove_file(&lowf);
            }
        } else {
            let _ = fs::remove_file(&lowf);
        }
        /* 适配器过功率保护：实测功率超过上限（默认 70W，ufcs_pmax 可调，0 关闭）
         * 时按比例降票值。日志里 9000mA 稳定在 78W 后突然掉到 0W 再回来，
         * 是适配器 OCP 在动作，不是票值没写进去。 */
        let pmax = state.get_int_clamped("ufcs_pmax", 75, 0, 110);
        let pw_s = uf_pw_med(ctx, pw_now);
        let hard = state.get_int_clamped("ufcs_max", 12000, 3000, 12000);
        if let Some(nma) = uf_power_step(ma, pw_s, pmax, uf_cap(ctx, hard)) {
            if uf_put(ctx, &dir, nma, uf_unit_ua(ctx)) {
                uf_state_write(ctx, &p, nma, mv);
                uf_cap_set(ctx, nma);
                log::info(ctx, "charge", &format!(
                    "UFCS 功率 {:.1}W 超过上限 {}W，票值 {}mA → {}mA（上限已锁定）", pw_s, pmax, ma, nma));
            }
            return;
        }
        if pmax >= 20 && pw_s > pmax as f64 * 1.03 { return; }
        let max_ma = state.get_int_clamped("ufcs_max", 12000, 3000, 12000);
        let max_ma = max_ma.min(uf_cap(ctx, max_ma));
        if ma > max_ma {
            ma = max_ma;
            if !uf_put(ctx, &dir, ma, uf_unit_ua(ctx)) { uf_release(ctx, &mut state.clone(), "票值写不进"); return; }
            uf_state_write(ctx, &p, ma, mv);
        }
        let nma = uf_step(ma, mv, tgt, max_ma);
        if nma != ma {
            if !uf_put(ctx, &dir, nma, uf_unit_ua(ctx)) { uf_release(ctx, &mut state.clone(), "票值写不进"); return; }
            uf_state_write(ctx, &p, nma, mv);
        }
        return;
    }
    let uf_force = state.get_or("ufcs_force", "1") == "1";
    if state.get_or("ufcs_auto", "1") != "1" && !uf_force { return; }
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    /* 测试会改 SD_* 环境变量，统一用 ctx 里的全局锁，和 power 的测试互斥。 */
    use crate::ctx::TEST_ENV_LOCK as ENV_LOCK;

    struct EnvGuard {
        saved: Vec<(String, Option<String>)>,
    }
    impl EnvGuard {
        fn set(&mut self, k: &str, v: &PathBuf) {
            self.saved.push((k.to_string(), std::env::var(k).ok()));
            unsafe { std::env::set_var(k, v); }
        }
    }
    impl Drop for EnvGuard {
        fn drop(&mut self) {
            for (k, v) in &self.saved {
                match v {
                    Some(v) => unsafe { std::env::set_var(k, v); },
                    None => unsafe { std::env::remove_var(k); },
                }
            }
        }
    }

    #[test]
    fn cool_tick_restores_when_power_does_not_improve() {
        let _env = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let root = std::env::temp_dir().join(format!("qc_cool_test_{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let ps = root.join("ps");
        let chg = root.join("oplus");
        let data = root.join("data");
        let zones = root.join("zones");
        let ov = root.join("ov");
        for d in [&ps.join("battery"), &chg, &data, &zones, &ov] { let _ = fs::create_dir_all(d); }
        let mut env = EnvGuard { saved: Vec::new() };
        env.set("SD_PS", &ps);
        env.set("SD_OPLUS_CHG", &chg);
        env.set("SD_DATA", &data);
        env.set("SD_ZONE_DIR", &zones);
        env.set("SD_OVERRIDES", &ov);
        let shell_temp = root.join("shell-temp");
        env.set("SD_SHELL_TEMP", &shell_temp);
        let votable = root.join("votable");
        env.set("SD_VOTABLE", &votable);
        let ctx = Ctx::new();
        let _ = fs::create_dir_all(&ctx.run);
        let _ = fs::write(ctx.ps.join("battery/status"), "Charging\n");
        let _ = fs::write(ctx.ps.join("usb/online"), "0\n");
        let _ = fs::write(ctx.oplus_chg.join("cool_down"), "0\n");
        let _ = fs::write(ctx.oplus_chg.join("bcc_parms"), "0,0,0,0,0,0,4000,0,1000,0,0,0,0,0,0,0,0,0,0\n");
        let _ = fs::write(ctx.run.join("shell.state"), "ok=1 fmt=x max=x\n");
        let fcc = ctx.votable.join("WIRED_FCC/force_val");
        let _ = fs::create_dir_all(fcc.parent().unwrap());
        let _ = fs::write(&fcc, "65000\n");
        let _ = fs::write(fcc.with_file_name("force_active"), "0\n");
        assert!(fcc_candidates(&ctx).contains(&fcc), "应识别 votable FCC");
        assert_eq!(fcc_read_ma(&fcc), Some(65000), "FCC 按 mA 读取");
        assert!(!fcc_active(&fcc), "force_active=0 应判定为未激活");
        assert!(fcc_write(&fcc, 9000).is_ok(), "应能写 FCC 并置 active");
        assert_eq!(read_int(&fcc.with_file_name("force_active")), Some(1));
        let _ = fs::write(&fcc, "0\n");
        let _ = fs::write(fcc.with_file_name("force_active"), "0\n");
        let picked = scr_pick(&ctx, 2500);
        assert!(picked.is_some(), "未激活的 FCC force_val=0 也应作为候选");
        assert!(picked.unwrap().0.ends_with("WIRED_FCC/force_val"), "应优先 WIRED_FCC");
        let bcc = ctx.ps.join("battery/bcc_current");
        let _ = fs::create_dir_all(bcc.parent().unwrap());
        let _ = fs::write(&bcc, "5000\n");
        let picked = scr_pick(&ctx, 2500);
        assert!(picked.unwrap().0.ends_with("WIRED_FCC/force_val"), "只读 bcc_current 不应抢在 FCC 前");
        let _ = fs::write(&ctx.shell_temp, "0\n");
        let sh = thermal::shell_apply(&ctx, &[], 30);
        assert!(sh.ok, "索引格式写入后应通过回读");
        assert!(fs::read_to_string(&ctx.shell_temp).unwrap_or_default().contains("0 30000"));
        let up = uptime_secs() as i64;
        let _ = fs::write(ctx.run.join("cool.orig"), format!("{}|1|{}|10\n", ctx.oplus_chg.join("cool_down").display(), up - 21));
        assert!(usb_present(&ctx), "wireless/usb fallback should treat Charging as present");
        let st = State::load(&ctx);
        let mut rt = Rt::new(&ctx);
        cool_tick(&ctx, &st, &mut rt);
        assert_eq!(read_int(&ctx.oplus_chg.join("cool_down")), Some(1), "cool_down 应恢复为原值");
        assert!(!ctx.run.join("cool.orig").exists(), "cool.orig 应被清理");
        let _ = fs::remove_dir_all(&root);
    }
    #[test]
    fn uf_protocol_loss_reduces_cap() {
        let _env = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let root = std::env::temp_dir().join(format!("qc_uf_cap_test_{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let ps = root.join("ps");
        let chg = root.join("oplus");
        let data = root.join("data");
        let votable = root.join("votable");
        let mut env = EnvGuard { saved: Vec::new() };
        for d in [&ps.join("battery"), &chg, &votable.join("PPS_CURR")] {
            let _ = fs::create_dir_all(d);
        }
        env.set("SD_PS", &ps);
        env.set("SD_OPLUS_CHG", &chg);
        env.set("SD_DATA", &data);
        env.set("SD_VOTABLE", &votable);
        let _ = fs::write(ps.join("battery/status"), "Charging\n");
        let _ = fs::write(ps.join("battery/capacity"), "32\n");
        let dir = votable.join("PPS_CURR");
        let _ = fs::write(dir.join("force_val"), "12000\n");
        let _ = fs::write(dir.join("force_active"), "1\n");
        let _ = fs::write(dir.join("status"), "effective=1 v=12000\n");
        let ctx = Ctx::new();
        let _ = fs::create_dir_all(&ctx.run);
        let now = uptime_secs();
        let _ = fs::write(ctx.run.join("ufcs.lease"), format!("pps 5000 12000 {}\n", now));
        let mut st = State::load(&ctx);
        uf_release(&ctx, &mut st, "协议转为 none");
        assert_eq!(uf_cap(&ctx, 12000), 9000, "协议掉线后应把 12000 降到 9000");
        assert!(!ctx.run.join("ufcs.lease").exists());
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn uf_step_converges_without_limit_cycle() {
        /* 模拟：单芯电压 = 3600mV + 电流 * 0.1mV/mA，目标 4400mV -> 平衡点 8000mA */
        let mut ma = 12000i64;
        let mut mv = 3600 + ma / 10;
        let mut flips = 0;
        let mut last_dir = 0i64;
        for _ in 0..300 {
            let n = uf_step(ma, mv, 4400, 12000);
            let dir = (n - ma).signum();
            if dir != 0 && last_dir != 0 && dir != last_dir { flips += 1; }
            if dir != 0 { last_dir = dir; }
            ma = n;
            mv = 3600 + ma / 10;
        }
        assert!((7600..=8400).contains(&ma), "应收敛到 8000mA 死区附近，实际 {}", ma);
        assert!((mv - 4400).abs() <= 40, "电压应停在目标死区内，实际 {}", mv);
        assert!(flips <= 2, "不应反复来回，flips={}", flips);
    }

    #[test]
    fn uf_power_median_ignores_single_spike() {
        let _env = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let root = std::env::temp_dir().join(format!("qc_uf_med_test_{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let ps = root.join("ps");
        let chg = root.join("oplus");
        let data = root.join("data");
        let votable = root.join("votable");
        let mut env = EnvGuard { saved: Vec::new() };
        for d in [&ps.join("battery"), &chg, &votable] {
            let _ = fs::create_dir_all(d);
        }
        env.set("SD_PS", &ps);
        env.set("SD_OPLUS_CHG", &chg);
        env.set("SD_DATA", &data);
        env.set("SD_VOTABLE", &votable);
        let ctx = Ctx::new();
        let _ = fs::create_dir_all(&ctx.run);
        let _ = uf_pw_med(&ctx, 60.0);
        let _ = uf_pw_med(&ctx, 95.0);
        let m = uf_pw_med(&ctx, 62.0);
        assert!((m - 62.0).abs() < 0.01, "单拍尖峰应被中位数滤掉，实际 {}", m);
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn uf_power_loop_settles_under_limit() {
        /* 模拟：单芯电压 = 3600 + 电流*0.09mV/mA，双芯功率 = I * 2V。
         * 平衡点在 ~8889mA / 78W，70W 上限应把票值压到 ~7900mA 并停住。 */
        let mut ma = 12000i64;
        let mut cap = 12000i64;
        let mut max_dev = 0i64;
        let mut hist: Vec<i64> = Vec::new();
        for _ in 0..120 {
            let mv = 3600 + ma * 9 / 100;
            let pw = (ma as f64) * (mv as f64) * 2.0 / 1_000_000.0;
            if let Some(n) = uf_power_step(ma, pw, 70, cap) {
                cap = n;
                ma = n;
            } else {
                let n = uf_step(ma, mv, 4400, cap);
                ma = n;
            }
            hist.push(ma);
        }
        let tail = &hist[hist.len() - 40..];
        let hi = *tail.iter().max().unwrap();
        let lo = *tail.iter().min().unwrap();
        max_dev = hi - lo;
        assert!(max_dev <= 300, "后段不应振荡，实际波动 {}mA", max_dev);
        let mv = 3600 + ma * 9 / 100;
        let pw = (ma as f64) * (mv as f64) * 2.0 / 1_000_000.0;
        assert!(pw <= 70.0 * 1.03, "功率应稳定在上限附近，实际 {:.1}W", pw);
    }

}
