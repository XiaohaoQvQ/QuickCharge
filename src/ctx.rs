use std::env;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::sync::OnceLock;
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Clone)]
pub struct Ctx {
    pub moddir: PathBuf,
    pub data: PathBuf,
    pub run: PathBuf,
    pub state_file: PathBuf,
    pub log_file: PathBuf,
    pub old_log: PathBuf,
    pub backup: PathBuf,
    pub overrides: PathBuf,
    pub built: PathBuf,
    pub mounts_file: PathBuf,
    pub nm_root: PathBuf,
    pub nm_list: PathBuf,
    pub ps: PathBuf,
    pub oplus_chg: PathBuf,
    pub oplus_usb: PathBuf,
    pub mms: PathBuf,
    pub votable: PathBuf,
    pub shell_temp: PathBuf,
    pub backlight: PathBuf,
    pub fb_blank: PathBuf,
    pub thermal_dir: PathBuf,
    pub verbose: bool,
}

fn env_path(k: &str, def: &str) -> PathBuf {
    PathBuf::from(env::var(k).unwrap_or_else(|_| def.to_string()))
}

fn find_moddir() -> PathBuf {
    if let Ok(v) = env::var("SD_MODDIR") {
        if !v.is_empty() && Path::new(&v).join("module.prop").is_file() {
            return PathBuf::from(v);
        }
    }
    if let Ok(v) = env::var("MODDIR") {
        if !v.is_empty() && Path::new(&v).join("module.prop").is_file() {
            return PathBuf::from(v);
        }
    }
    if let Ok(exe) = env::current_exe() {
        let mut p = exe.clone();
        if p.file_name().map(|x| x == "qcmon").unwrap_or(false) {
            if let Some(bin) = p.parent() {
                if let Some(root) = bin.parent() {
                    if root.join("module.prop").is_file() {
                        return root.to_path_buf();
                    }
                }
            }
        }
    }
    for s in [
        "/data/adb/modules/quickcharge",
        "/data/adb/modules_update/quickcharge",
    ] {
        if Path::new(s).join("module.prop").is_file() {
            return PathBuf::from(s);
        }
    }
    env::current_dir().unwrap_or_else(|_| PathBuf::from("/data/adb/modules/quickcharge"))
}

impl Ctx {
    pub fn new() -> Self {
        let moddir = find_moddir();
        let mut data = env_path("SD_DATA", "/data/adb/quickcharge");
        let ds = data.to_string_lossy().to_string();
        if ds.is_empty() || ds == "/" || ds == "/data" || ds == "/data/adb" || ds == "/data/adb/" {
            data = PathBuf::from("/data/adb/quickcharge");
        }
        let run = data.join("run");
        let backup = data.join("backup");
        let mut overrides = env_path("SD_OVERRIDES", "");
        if overrides.as_os_str().is_empty() {
            let module_files = moddir.join("files");
            let probe = module_files.join(".wtest");
            if fs::create_dir_all(&probe).is_ok() {
                let _ = fs::remove_dir(&probe);
                overrides = module_files;
            } else {
                overrides = data.join("overrides");
            }
        }
        let ps = env_path("SD_PS", "/sys/class/power_supply");
        let oplus_chg = env_path("SD_OPLUS_CHG", "/sys/class/oplus_chg/battery");
        let oplus_usb = env::var("SD_OPLUS_USB")
            .map(PathBuf::from)
            .unwrap_or_else(|_| {
                oplus_chg
                    .parent()
                    .map(|p| p.join("usb"))
                    .unwrap_or_else(|| PathBuf::from("/sys/class/oplus_chg/usb"))
            });
        let c = Ctx {
            moddir: moddir.clone(),
            state_file: data.join("state.conf"),
            log_file: data.join("log.txt"),
            old_log: data.join("log.old.txt"),
            backup: backup.clone(),
            overrides: overrides.clone(),
            built: data.join("built.id"),
            mounts_file: data.join("mounts.list"),
            nm_root: moddir.join("system"),
            nm_list: data.join("nm.list"),
            run,
            data: data.clone(),
            ps,
            oplus_chg,
            oplus_usb,
            mms: env_path("SD_MMS", "/sys/class/oplus_mms"),
            votable: env_path("SD_VOTABLE", "/proc/oplus-votable"),
            shell_temp: env_path("SD_SHELL_TEMP", "/proc/shell-temp"),
            backlight: env_path("SD_BL", "/sys/class/backlight"),
            fb_blank: env_path("SD_FB", "/sys/class/graphics/fb0/blank"),
            thermal_dir: env_path("SD_ZONE_DIR", "/sys/class/thermal"),
            verbose: env::var("SD_VERBOSE").map(|v| !v.is_empty()).unwrap_or(false),
        };
        let _ = fs::create_dir_all(&c.data);
        let _ = fs::create_dir_all(&c.run);
        let _ = fs::create_dir_all(&c.backup);
        let _ = fs::create_dir_all(&c.overrides);
        c
    }
}

pub fn read1(path: &Path) -> Option<String> {
    let data = fs::read(path).ok()?;
    let s = String::from_utf8_lossy(&data);
    for line in s.split('\n') {
        let v = line.trim_matches(|c| c == ' ' || c == '\t' || c == '\r');
        if !v.is_empty() {
            return Some(v.to_string());
        }
    }
    None
}

pub fn read_trim(path: &Path) -> String {
    read1(path).unwrap_or_default()
}

pub fn read_int(path: &Path) -> Option<i64> {
    let v = read1(path)?;
    v.parse::<i64>().ok()
}

pub fn write1(path: &Path, value: &str) -> bool {
    let mut s = value.to_string();
    if !s.ends_with('\n') {
        s.push('\n');
    }
    fs::write(path, s).is_ok()
}

pub fn run_timeout(program: &str, args: &[String], secs: u64) -> Option<Output> {
    let timeout = sysbin("timeout");
    let mut cmd = if Path::new(&timeout).is_file() {
        let mut c = Command::new(&timeout);
        c.arg(secs.to_string()).arg(program);
        c
    } else {
        Command::new(program)
    };
    cmd.args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .output()
        .ok()
}

pub fn run_cmd(program: &str, args: &[&str]) -> Option<Output> {
    let owned: Vec<String> = args.iter().map(|s| s.to_string()).collect();
    run_timeout(program, &owned, 8)
}

pub fn cmd_stdout(program: &str, args: &[&str]) -> String {
    run_cmd(program, args)
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        .unwrap_or_default()
}

pub fn model() -> String {
    static MODEL: OnceLock<String> = OnceLock::new();
    MODEL.get_or_init(|| prop("ro.product.model")).clone()
}

pub fn prop(key: &str) -> String {
    let v = cmd_stdout(&sysbin("getprop"), &[key]);
    if !v.is_empty() {
        return v;
    }
    cmd_stdout("getprop", &[key])
}

pub fn uptime_secs() -> u64 {
    if let Ok(s) = fs::read_to_string("/proc/uptime") {
        if let Some(first) = s.split_whitespace().next() {
            if let Ok(v) = first.parse::<f64>() {
                return v as u64;
            }
        }
    }
    0
}

pub fn boot_id() -> String {
    fs::read_to_string("/proc/sys/kernel/random/boot_id")
        .map(|s| s.trim().to_string())
        .unwrap_or_default()
}

pub fn now_epoch() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

static TZ_OFF: OnceLock<i64> = OnceLock::new();

fn tz_offset() -> i64 {
    *TZ_OFF.get_or_init(|| {
        if let Ok(v) = env::var("SD_TZ") {
            let v = v.trim();
            if v.len() >= 5 {
                let sign = if v.starts_with('-') { -1 } else { 1 };
                let hh = v[1..3].parse::<i64>().unwrap_or(0);
                let mm = v[3..5].parse::<i64>().unwrap_or(0);
                return sign * (hh * 3600 + mm * 60);
            }
        }
        let o = cmd_stdout("/system/bin/date", &["+%z"]);
        let o = if o.is_empty() { cmd_stdout("date", &["+%z"]) } else { o };
        let b = o.trim().as_bytes();
        if b.len() >= 5 {
            let sign = if b[0] == b'-' { -1 } else { 1 };
            let hh = o[1..3].parse::<i64>().unwrap_or(0);
            let mm = o[3..5].parse::<i64>().unwrap_or(0);
            return sign * (hh * 3600 + mm * 60);
        }
        0
    })
}

fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719468;
    let era = if z >= 0 { z } else { z - 146096 } / 146097;
    let doe = z - era * 146097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = mp + if mp < 10 { 3 } else { -9 };
    (y + if m <= 2 { 1 } else { 0 }, m as u32, d as u32)
}

pub fn timestamp(epoch: i64) -> String {
    let t = epoch + tz_offset();
    let days = t.div_euclid(86400);
    let secs = t.rem_euclid(86400);
    let (_y, mo, d) = civil_from_days(days);
    let h = secs / 3600;
    let mi = (secs % 3600) / 60;
    let se = secs % 60;
    format!("{:02}-{:02} {:02}:{:02}:{:02}", mo, d, h, mi, se)
}

pub fn now_ts_short() -> String {
    timestamp(now_epoch())
}

pub fn atomic_write(path: &Path, content: &str) -> bool {
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let tmp = path.with_file_name(format!(
        ".{}.tmp.{}",
        path.file_name().and_then(|s| s.to_str()).unwrap_or("qc"),
        std::process::id()
    ));
    if fs::write(&tmp, content).is_err() {
        let _ = fs::remove_file(&tmp);
        return false;
    }
    if fs::rename(&tmp, path).is_err() {
        let _ = fs::remove_file(&tmp);
        return false;
    }
    true
}

pub fn read_lines(path: &Path) -> Vec<String> {
    fs::read_to_string(path)
        .map(|s| s.lines().map(|l| l.to_string()).collect())
        .unwrap_or_default()
}

pub fn collect_files(root: &Path) -> Vec<PathBuf> {
    let mut out = Vec::new();
    fn walk(root: &Path, cur: &Path, out: &mut Vec<PathBuf>) {
        let Ok(rd) = fs::read_dir(cur) else { return };
        for e in rd.flatten() {
            let p = e.path();
            if p.is_dir() {
                walk(root, &p, out);
            } else if p.is_file() {
                out.push(p);
            }
        }
    }
    if root.is_dir() {
        walk(root, root, &mut out);
    }
    out.sort();
    out
}

pub fn append_line(path: &Path, line: &str) {
    if let Ok(mut f) = fs::OpenOptions::new().create(true).append(true).open(path) {
        let _ = writeln!(f, "{}", line);
    }
}

pub fn write_all(path: &Path, data: &[u8]) -> bool {
    fs::write(path, data).is_ok()
}

pub fn sysbin(name: &str) -> String {
    if let Ok(dir) = env::var("SD_BIN_DIR") {
        let p = Path::new(&dir).join(name);
        if p.exists() {
            return p.to_string_lossy().to_string();
        }
    }
    let p = format!("/system/bin/{}", name);
    if Path::new(&p).exists() { p } else { name.to_string() }
}

pub fn cmd_out(program: &str, args: &[&str]) -> Option<Output> {
    let p = sysbin(program);
    let owned: Vec<String> = args.iter().map(|s| s.to_string()).collect();
    run_timeout(&p, &owned, 8)
}


/* 单元测试会改 SD_* 环境变量，所有涉及 Ctx 的测试共用这把锁串行执行。 */
#[cfg(test)]
pub static TEST_ENV_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());
