use crate::ctx::{atomic_write, read_lines, Ctx};
use std::collections::BTreeMap;
use std::fs::OpenOptions;
use std::time::Duration;

pub const DEFAULTS: &[(&str, &str)] = &[
    ("temp_mode", "charge"),
    ("shell_temp", "30"),
    ("core_temp", "36"),
    ("noncore_temp", "40"),
    ("cool_unlock", "1"),
    ("pkb_unlock", "1"),
    ("curve_offset", "120"),
    ("hz", "off"),
    ("hz_hard", "0"),
    ("power_scale", "100"),
    ("cells_mode", "auto"),
    ("batt_spoof", "30"),
    ("batt_stop", "44"),
    ("batt_stop_chg", "0"),
    ("off_manual", "0"),
    ("overrides_off", "0"),
    ("overrides_manual", "0"),
    ("log_level", "2"),
    ("tick", "15"),
    ("defrev", "6"),
    ("ufcs_auto", "1"),
    ("ufcs_mv", "4400"),
    ("ufcs_t", "46"),
    ("ufcs_force", "1"),
    ("ufcs_max", "12000"),
    ("ovp_guard", "1"),
    ("ovp_mv", "4600"),
    ("boost", "1"),
    ("boost_ma", "0"),
    ("upd_check", "1"),
    ("shell_temp_manual", "0"),
    ("hz_prev_peak", ""),
    ("hz_prev_min", ""),
    ("hz_prev_mcfr", ""),
];

fn normalize_temp_wall(s: &mut State, key: &str, default: i64, max: i64) {
    let ok = s.get(key).parse::<i64>().map(|v| v == 0 || (36..=max).contains(&v)).unwrap_or(false);
    if !ok {
        s.map.insert(key.to_string(), default.to_string());
    }
}

struct StateLock {
    path: std::path::PathBuf,
}

impl Drop for StateLock {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

fn lock_state(ctx: &Ctx) -> Option<StateLock> {
    let path = ctx.run.join(".state.lock");
    for _ in 0..500 {
        match OpenOptions::new().write(true).create_new(true).open(&path) {
            Ok(_) => return Some(StateLock { path }),
            Err(_) => std::thread::sleep(Duration::from_millis(10)),
        }
    }
    None
}

#[derive(Clone)]
pub struct State {
    pub map: BTreeMap<String, String>,
}

impl State {
    pub fn load(ctx: &Ctx) -> Self {
        let mut s = State { map: BTreeMap::new() };
        for (k, v) in DEFAULTS {
            s.map.insert((*k).to_string(), (*v).to_string());
        }
        for line in read_lines(&ctx.state_file) {
            let line = line.trim_end_matches('\r');
            if let Some((k, v)) = line.split_once('=') {
                if !k.is_empty() && k.chars().all(|c| c.is_ascii_lowercase() || c == '_') {
                    s.map.insert(k.to_string(), v.to_string());
                }
            }
        }
        let lv = s.get("log_level");
        if lv != "0" {
            s.map.insert("log_level".into(), "2".into());
        }
        /* beta14 起 UFCS 默认强制接管并使用最大电流；旧状态只迁移一次，
         * 之后用户显式关闭 force 或调低 max 不会被反复覆盖。 */
        if s.get("ufcs_defaults_new") != "1" {
            s.map.insert("ufcs_force".into(), "1".into());
            s.map.insert("ufcs_auto".into(), "1".into());
            s.map.insert("ufcs_max".into(), "12000".into());
            s.map.insert("ufcs_defaults_new".into(), "1".into());
            let _ = s.save(ctx);
            let _ = std::fs::remove_file(ctx.run.join("ufcs.hold"));
            let _ = std::fs::remove_file(ctx.run.join("ufcs.soft"));
            let _ = std::fs::remove_file(ctx.run.join("ufcs.cool"));
        }
        normalize_temp_wall(&mut s, "batt_stop", 44, 50);
        normalize_temp_wall(&mut s, "ufcs_t", 46, 100);
        normalize_temp_wall(&mut s, "batt_stop_chg", 40, 50);
        s
    }

    pub fn get(&self, k: &str) -> String {
        self.map.get(k).cloned().unwrap_or_default()
    }

    pub fn get_or(&self, k: &str, def: &str) -> String {
        match self.map.get(k) {
            Some(v) if !v.is_empty() => v.clone(),
            _ => def.to_string(),
        }
    }

    pub fn get_int(&self, k: &str, def: i64) -> i64 {
        self.get_or(k, &def.to_string()).parse::<i64>().unwrap_or(def)
    }

    pub fn get_int_clamped(&self, k: &str, def: i64, min: i64, max: i64) -> i64 {
        let v = self.get_int(k, def);
        if v < min || v > max { def } else { v }
    }

    pub fn set(&mut self, ctx: &Ctx, k: &str, v: &str) -> bool {
        if k.is_empty() || !k.chars().all(|c| c.is_ascii_lowercase() || c == '_') {
            return false;
        }
        let mut val = v.to_string();
        if k == "log_level" && val != "0" {
            val = "2".into();
        }
        let _lock = lock_state(ctx);
        // 在锁内重新读取磁盘状态，避免并发进程覆盖彼此刚写入的其他键。
        let mut disk = State::load(ctx);
        disk.map.insert(k.to_string(), val);
        let ok = disk.save(ctx);
        if ok {
            self.map = disk.map;
        }
        ok
    }

    pub fn save(&self, ctx: &Ctx) -> bool {
        let mut out = String::new();
        for (k, v) in &self.map {
            out.push_str(k);
            out.push('=');
            out.push_str(v);
            out.push('\n');
        }
        atomic_write(&ctx.state_file, &out)
    }

    pub fn dump(&self) -> String {
        let mut out = String::new();
        for (k, v) in &self.map {
            if k == "log_level" && v != "0" {
                out.push_str("log_level=2");
            } else {
                out.push_str(k);
                out.push('=');
                out.push_str(v);
            }
            out.push(' ');
        }
        out.trim_end().to_string()
    }
}
