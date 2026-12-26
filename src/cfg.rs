use crate::ctx::{cmd_out, prop, read1, read_lines, run_cmd, sysbin, uptime_secs, write1, Ctx};
use crate::log;
use crate::state::State;
use std::fs;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::Command;

pub const CFG_DIRS: &[&str] = &[
    "/vendor/etc", "/odm/etc", "/my_stock/etc", "/my_product/etc",
    "/system/vendor/etc", "/system/system_ext/etc", "/vendor/qti/etc",
];

fn cfg_dirs() -> Vec<String> {
    let raw: Vec<String> = if let Ok(v) = std::env::var("SD_CFG_DIRS") {
        v.split(':').filter(|x| !x.is_empty()).map(|x| x.to_string()).collect()
    } else {
        CFG_DIRS.iter().map(|x| x.to_string()).collect()
    };
    /* /vendor/etc 与 /system/vendor/etc 在很多 OPlus ROM 上是同一个物理目录。
     * 两个别名都生成规则时，NoMount 对第二个虚拟路径会 rule add 失败；
     * 结果 7/8 成功后回退 bind。按 canonical path 去重，并优先保留
     * /system/vendor 这个该 ROM 上可注入的路径。 */
    let mut out: Vec<(String, PathBuf)> = Vec::new();
    for d in raw {
        let key = fs::canonicalize(&d).unwrap_or_else(|_| PathBuf::from(&d));
        if let Some((name, _)) = out.iter_mut().find(|(_, k)| *k == key) {
            if d.contains("/system/vendor") && !name.contains("/system/vendor") {
                *name = d;
            }
            continue;
        }
        out.push((d, key));
    }
    out.into_iter().map(|(d, _)| d).collect()
}
const MM_DIRS: &[&str] = &[
    "/data/adb/modules/meta-hybrid_mount", "/data/adb/modules/hybrid_mount",
    "/data/adb/modules/meta-magic_mount", "/data/adb/modules/meta-magic_mount-rs",
    "/data/adb/modules/meta-mm", "/data/adb/modules/magic_mount",
    "/data/adb/modules/mountify",
];

fn target_name(name: &str) -> bool {
    (name.starts_with("sys_high_temp_protect_") && name.ends_with(".xml"))
        || (name.starts_with("sys_thermal_control_config") && name.ends_with(".xml"))
        || name == "thermallevel_to_fps.xml" || name == "sys_thermal_config.xml"
        || name == "devices_config.json" || name == "QEGA_Config.txt"
        || (name.starts_with("charging_") && name.ends_with(".txt"))
}

fn collect_targets(base: &Path) -> Vec<PathBuf> {
    let mut out = Vec::new();
    let Ok(rd) = fs::read_dir(base) else { return out; };
    for e in rd.flatten() {
        let p = e.path();
        if p.is_file() {
            if let Some(n) = p.file_name().and_then(|x| x.to_str()) { if target_name(n) { out.push(p); } }
        } else if p.is_dir() {
            if let Ok(rd2) = fs::read_dir(&p) {
                for e2 in rd2.flatten() {
                    let p2 = e2.path();
                    if p2.is_file() {
                        if let Some(n) = p2.file_name().and_then(|x| x.to_str()) { if target_name(n) { out.push(p2); } }
                    }
                }
            }
        }
    }
    out.sort();
    out
}

pub fn fingerprint(ctx: &Ctx, state: &State) -> String {
    let vc = crate::ctx::read_lines(&ctx.moddir.join("module.prop")).into_iter()
        .find_map(|l| l.strip_prefix("versionCode=").map(|x| x.trim().to_string()))
        .unwrap_or_default();
    let off = state.get_int_clamped("curve_offset", 120, 0, 300);
    let bs = state.get_or("batt_spoof", "30");
    format!("{}-{}-{}-{}-{}", prop("ro.build.display.id"), prop("ro.build.version.security_patch"), vc, off, bs)
}

fn replace_all(s: &str, from: &str, to: &str) -> String { s.replace(from, to) }

fn xf_hightemp(s: &str) -> (String, Vec<String>, bool) {
    let mut names = Vec::new();
    let mut out: Vec<u8> = Vec::with_capacity(s.len());
    let bytes = s.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'=' && s[i..].starts_with("=\"true\"") {
            let start = s[..i].rfind(|c: char| !(c.is_ascii_alphanumeric() || c == '_'));
            let name = &s[start.map(|x| x + 1).unwrap_or(0)..i];
            names.push(name.to_string());
            out.extend_from_slice(b"=\"false\"");
            i += 7;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    let mut out = String::from_utf8(out).unwrap_or_else(|e| String::from_utf8_lossy(e.as_bytes()).into_owned());
    let mut changed = out != s;
    if out.contains(">true<") { out = replace_all(&out, ">true<", ">false<"); changed = true; }
    (out, names, changed)
}

fn xf_control(s: &str) -> String {
    let mut out: Vec<u8> = Vec::with_capacity(s.len());
    let bytes = s.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'=' && s[i..].starts_with("=\"true\"") {
            out.extend_from_slice(b"=\"false\""); i += 7;
        } else { out.push(bytes[i]); i += 1; }
    }
    String::from_utf8(out).unwrap_or_else(|e| String::from_utf8_lossy(e.as_bytes()).into_owned())
}

fn xf_fps(s: &str) -> String {
    let mut out = String::new();
    let mut i = 0;
    while i < s.len() {
        if s[i..].starts_with("fps=\"") {
            out.push_str("fps=\"144\"");
            i += 5;
            while i < s.len() && s.as_bytes()[i] != b'"' { i += 1; }
            if i < s.len() { i += 1; }
        } else {
            let ch = s[i..].chars().next().unwrap();
            out.push(ch); i += ch.len_utf8();
        }
    }
    out
}

fn xf_legacy(s: &str) -> String {
    let mut out = String::new();
    for line in s.split_inclusive('\n') {
        if line.contains("Enable") || line.contains("enable") {
            out.push_str(&line.replace(">1<", ">0<"));
        } else { out.push_str(line); }
    }
    out
}

fn xf_qega(s: &str, batt_spoof: &str) -> String {
    let sn = if batt_spoof != "off" && !batt_spoof.is_empty() { "battery" } else { "xo-therm" };
    let mut out = s.replace("SkinTemperatureNode: xo-therm", &format!("SkinTemperatureNode: {}", sn));
    out = out.replace("100001 hok 48000 1200", "180001 hok 55000 2000");
    out = out.replace("100001 hok   48000   1200", "180001 hok         55000          2000");
    out
}

fn xf_curve(offset: i64, s: &str) -> Option<String> {
    let mut valid = 0;
    let mut nz = 0;
    let mut prev = -1i64;
    let mut dir = 0i64;
    let mut mx = 0i64;
    let mut lines_out = Vec::new();
    for line in s.lines() {
        let f: Vec<&str> = line.split(',').collect();
        if f.len() == 3 && f.iter().all(|x| x.trim().parse::<i64>().is_ok()) {
            let v: i64 = f[0].parse().unwrap_or(0);
            valid += 1;
            if v > 600 { return None; }
            if v != 0 {
                if nz > 0 {
                    if v > prev { if dir < 0 { return None; } dir = 1; }
                    else if v < prev { if dir > 0 { return None; } dir = -1; }
                }
                prev = v; nz += 1;
                if v > mx { mx = v; }
            }
            let nv = (v + offset).min(600);
            let rest: Vec<&str> = f[1..].to_vec();
            lines_out.push(format!("{},{},{}", nv, rest[0], rest[1]));
        } else {
            lines_out.push(line.to_string());
        }
    }
    if valid == 0 || nz < 2 || mx < 100 { return None; }
    let mut out = lines_out.join("\n");
    if s.ends_with('\n') { out.push('\n'); }
    Some(out)
}

fn xml_balanced(s: &str) -> bool {
    let mut o = 0i64; let mut c = 0i64;
    let b = s.as_bytes();
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'<' {
            if i + 1 < b.len() && b[i + 1] == b'/' {
                c += 1;
            } else if i + 1 < b.len() && (b[i + 1].is_ascii_alphabetic() || b[i + 1] == b'_') {
                let mut j = i;
                while j < b.len() && b[j] != b'>' { j += 1; }
                if j == i || j == b.len() || b[j - 1] != b'/' { o += 1; }
                i = j;
            }
        }
        i += 1;
    }
    o == c
}

fn xml_tags(s: &str) -> i64 {
    let mut n = 0;
    let b = s.as_bytes();
    for i in 0..b.len() {
        if b[i] == b'<' && i + 1 < b.len() && (b[i + 1].is_ascii_alphabetic() || b[i + 1] == b'_' || b[i + 1] == b'/') { n += 1; }
    }
    n
}

fn verify_xml(orig: &str, out: &str) -> bool {
    if out.trim().is_empty() { return false; }
    let lead = out.trim_start_matches('\u{feff}');
    if !lead.starts_with('<') { return false; }
    if !xml_balanced(orig) { return false; }
    if !xml_balanced(out) { return false; }
    xml_tags(orig) == xml_tags(out)
}

fn verify_json(orig: &str, out: &str) -> bool {
    let a = orig.chars().filter(|c| *c == '{' || *c == '}').count();
    let b = out.chars().filter(|c| *c == '{' || *c == '}').count();
    a == b && !out.is_empty()
}

fn backup_orig(ctx: &Ctx, src: &Path) -> bool {
    let Ok(rel) = src.strip_prefix("/") else { return false; };
    let bk = ctx.backup.join(rel);
    if bk.exists() { return true; }
    if let Some(p) = bk.parent() { let _ = fs::create_dir_all(p); }
    fs::copy(src, &bk).is_ok()
}


/* 去温控配置。学习 SCENE Extreme GT 的配置层去温控逻辑，但保留
 * QuickCharge 的运行时覆盖、回滚与安全模式。 */
fn set_tag_value(s: &str, key: &str, val: &str) -> String {
    let open = format!("<{}>", key);
    let close = format!("</{}>", key);
    let mut out = s.to_string();
    if let Some(i) = out.find(&open) {
        let start = i + open.len();
        if let Some(j) = out[start..].find(&close) {
            out.replace_range(start..start + j, val);
        }
    }
    out
}

fn xf_high_temp_strong(s: &str) -> String {
    let mut out = xf_high_temp_only(s);
    for (k, v) in [
        ("isOpen", "0"),
        ("HighTemperatureProtectSwitch", "false"),
        ("HighTemperatureShutdownSwitch", "false"),
        ("HighTemperatureFirstStepSwitch", "false"),
        ("HighTemperatureProtectFirstStepIn", "550"),
        ("HighTemperatureProtectFirstStepOut", "530"),
        ("HighTemperatureProtectThresholdIn", "570"),
        ("HighTemperatureProtectThresholdOut", "550"),
        ("HighTemperatureProtectShutDown", "750"),
        ("MediumTemperatureProtectThreshold", "10000"),
        ("HighTemperatureDisableFlashSwitch", "false"),
        ("HighTemperatureDisableFlashLimit", "480"),
        ("HighTemperatureEnableFlashLimit", "470"),
        ("HighTemperatureDisableFlashChargeSwitch", "false"),
        ("HighTemperatureDisableFlashChargeLimit", "480"),
        ("HighTemperatureEnableFlashChargeLimit", "470"),
        ("camera_temperature_limit", "520"),
        ("HighTemperatureControlVideoRecordSwitch", "false"),
        ("HighTemperatureDisableVideoRecordLimit", "550"),
        ("HighTemperatureEnableVideoRecordLimit", "520"),
        ("ToleranceThreshold", "50"),
        ("ToleranceStart", "480"),
        ("ToleranceStop", "460"),
    ] {
        out = set_tag_value(&out, k, v);
    }
    out
}


fn set_attr_all(s: &str, key: &str, val: &str) -> String {
    let pat = format!("{}=\"", key);
    let mut out = s.to_string();
    let mut pos = 0usize;
    loop {
        let Some(i) = out[pos..].find(&pat) else { break; };
        let start = pos + i + pat.len();
        let Some(j) = out[start..].find('"') else { break; };
        out.replace_range(start..start + j, val);
        pos = start + val.len();
    }
    out
}

fn xf_control_strong(s: &str) -> String {
    let out = xf_control(s);
    let mut o = String::with_capacity(out.len());
    for line in out.split_inclusive('\n') {
        if line.contains("<gear_config") {
            o.push_str(&set_attr_all(line, "tempGear", "99"));
        } else {
            o.push_str(line);
        }
    }
    o
}

fn xf_legacy_strong(s: &str) -> String {
    let mut out = xf_legacy(s);
    for (k, v) in [
        ("isOpen", "0"),
        ("more_heat_threshold", "550"),
        ("heat_threshold", "530"),
        ("less_heat_threshold", "500"),
        ("preheat_threshold", "480"),
        ("preheat_dex_oat_threshold", "460"),
        ("thermal_battery_temp", "0"),
        ("is_feature_on", "0"),
        ("is_upload_log", "0"),
        ("is_upload_errlog", "0"),
    ] {
        out = set_tag_value(&out, k, v);
    }
    out
}

fn xf_devices_strong(s: &str) -> String {
    let mut out = replace_all(s, "150,450]", "100,500]");
    out = out.replace("\"high.capacity.threshold\": 100", "\"high.capacity.threshold\": 85");
    out
}

fn xf_qega_strong(s: &str, batt_spoof: &str) -> String {
    let mut out = xf_qega(s, batt_spoof);
    out = out.replace("100001 hok 48000 1200", "100001 hok 52000 2000 1800");
    out = out.replace("100001 hok   48000   1200", "100001 hok   52000   2000   1800");
    out
}

fn transform_one(ctx: &Ctx, state: &State, src: &Path, dst: &Path) -> i32 {
    let Ok(os) = fs::read_to_string(src) else { return 2; };
    let name = src.file_name().and_then(|x| x.to_str()).unwrap_or("");
    let mut out = os.clone();
    let mut kind = "xml";
    if name.starts_with("sys_high_temp_protect_") && name.ends_with(".xml") {
        out = xf_high_temp_strong(&os);
    } else if name.starts_with("sys_thermal_control_config") && name.ends_with(".xml") {
        out = xf_control_strong(&os);
    } else if name == "thermallevel_to_fps.xml" {
        out = xf_fps(&os);
    } else if name == "sys_thermal_config.xml" {
        out = xf_legacy_strong(&os);
    } else if name == "devices_config.json" {
        kind = "json"; out = xf_devices_strong(&os);
    } else if name == "QEGA_Config.txt" {
        kind = "text"; out = xf_qega_strong(&os, &state.get_or("batt_spoof", "30"));
    } else if name.starts_with("charging_") && name.ends_with(".txt") {
        kind = "text";
        let off = state.get_int_clamped("curve_offset", 120, 0, 300);
        match xf_curve(off, &os) { Some(v) => out = v, None => return 2 }
    } else { return 1; }
    let ok = match kind {
        "xml" => verify_xml(&os, &out),
        "json" => verify_json(&os, &out),
        _ => !out.is_empty(),
    };
    if !ok { return 1; }
    if out == os { return 3; }
    if !backup_orig(ctx, src) { log::warn(ctx, "override", &format!("备份失败: {}", src.display())); }
    if let Some(p) = dst.parent() { let _ = fs::create_dir_all(p); }
    if fs::write(dst, out).is_err() { return 1; }
    0
}

pub fn build_overrides(ctx: &Ctx, state: &State) {
    if state.get_or("overrides_off", "0") == "1" {
        log::info(ctx, "override", "配置改写已关闭(overrides off)，跳过生成");
        return;
    }
    let fp = fingerprint(ctx, state);
    let count = crate::ctx::collect_files(&ctx.overrides).len();
    if ctx.built.is_file() && fs::read_to_string(&ctx.built).map(|s| s.trim() == fp).unwrap_or(false) && count > 0 {
        log::info(ctx, "override", &format!("配置已是最新({})，沿用 {} 个文件", fp, count));
        return;
    }
    log::info(ctx, "override", &format!("开始生成，指纹={}", fp));
    // NoMount 规则仍在时读源文件会读到 Shadow 后的内容，导致“全部无差异”并生成 0 个文件。
    if nm_active().is_some() {
        nm_purge(ctx);
    }
    // 关键：旧 bind 覆盖层还挂着时，读 /odm /vendor 源文件会读到已改写内容，
    // 导致“看起来无差异”生成 0 个覆盖文件。先卸载，再读源文件。
    if has_ours_mounts(ctx) {
        umount_overrides(ctx, false);
    }
    let _ = fs::remove_dir_all(&ctx.overrides);
    let _ = fs::create_dir_all(&ctx.overrides);
    let mut total = 0;
    let dirs = cfg_dirs();
    for base in &dirs {
        let bp = Path::new(base);
        if !bp.is_dir() { continue; }
        let files = collect_targets(bp);
        let (mut ok, mut skip, mut fail, mut same) = (0, 0, 0, 0);
        for src in files {
            let Ok(rel) = src.strip_prefix("/") else { continue; };
            let dst = ctx.overrides.join(rel);
            match transform_one(ctx, state, &src, &dst) {
                0 => ok += 1, 2 => skip += 1, 3 => same += 1, _ => fail += 1,
            }
        }
        total += ok;
        if ok + skip + same + fail > 0 {
            log::info(ctx, "override", &format!("{}: 改写 {} · 无差异 {} · 跳过 {} · 失败 {}", base.trim_start_matches('/'), ok, same, skip, fail));
        }
        // 记录无差异文件，便于日志排查
        for src in collect_targets(bp) {
            let Ok(rel) = src.strip_prefix("/") else { continue; };
            let dst = ctx.overrides.join(rel);
            if !dst.exists() {
                if let Ok(os) = fs::read_to_string(&src) {
                    let n = src.file_name().and_then(|x| x.to_str()).unwrap_or("");
                    let out = if n == "QEGA_Config.txt" { xf_qega_strong(&os, &state.get_or("batt_spoof", "30")) }
                        else if n == "devices_config.json" { xf_devices_strong(&os) }
                        else if n == "thermallevel_to_fps.xml" { xf_fps(&os) }
                        else if n == "sys_thermal_config.xml" { xf_legacy_strong(&os) }
                        else if n.starts_with("sys_thermal_control_config") { xf_control_strong(&os) }
                        else if n.starts_with("sys_high_temp_protect_") { xf_high_temp_strong(&os) }
                        else if n.starts_with("charging_") {
                            let off = state.get_int_clamped("curve_offset", 120, 0, 300);
                            xf_curve(off, &os).unwrap_or_default()
                        } else { String::new() };
                    if out == os || (n.starts_with("charging_") && out.is_empty()) {
                        log::warn(ctx, "override", &format!("改写无差异: {}", src.display()));
                    }
                }
            }
        }
    }
    let final_count = crate::ctx::collect_files(&ctx.overrides).len();
    let _ = fs::write(&ctx.built, &fp);
    log::info(ctx, "override", &format!("扫描: {}", dirs.iter().filter(|d| Path::new(d).is_dir()).map(|d| d.trim_start_matches('/')).collect::<Vec<_>>().join(" ")));
    if final_count == 0 {
        log::warn(ctx, "override", "生成结果为空：本机没有可改写的配置，或本轮源文件不可读");
    } else {
        log::info(ctx, "override", &format!("生成完成，文件数={}", final_count));
    }
    let _ = total;
}

fn xf_high_temp_only(s: &str) -> String { xf_hightemp(s).0 }

pub fn nm_active() -> Option<PathBuf> {
    if let Ok(v) = std::env::var("SD_NM_ACTIVE") {
        if v == "0" { return None; }
        if v == "1" { return Some(PathBuf::from("/data/adb/modules/meta-nomount")); }
    }
    for d in ["/data/adb/modules/meta-nomount", "/data/adb/modules/nomount"] {
        let p = PathBuf::from(d);
        if p.is_dir() && !p.join("disable").exists() && !p.join("remove").exists() { return Some(p); }
    }
    None
}
pub fn mm_active() -> Option<PathBuf> {
    for d in MM_DIRS {
        let p = PathBuf::from(d);
        if p.is_dir() && !p.join("disable").exists() && !p.join("remove").exists() { return Some(p); }
    }
    None
}
pub fn mm_name(mm: &Path) -> String {
    let n = mm.file_name().and_then(|x| x.to_str()).unwrap_or("");
    if n.contains("hybrid") { "Hybrid Mount".into() }
    else if n.contains("mountify") { "Mountify".into() }
    else { "Magic Mount".into() }
}

pub fn nm_bin() -> Option<PathBuf> {
    if let Ok(v) = std::env::var("SD_NM_BIN") {
        let p = PathBuf::from(v);
        if p.is_file() { return Some(p); }
    }
    let mut v = Vec::new();
    for base in ["/data/adb/modules/meta-nomount", "/data/adb/modules/nomount"] {
        for sub in ["bin/arm64-v8a/nm", "bin/arm64/nm", "bin/nm", "bin/arm64-v8a/nomount", "bin/arm64/nomount", "bin/nomount"] {
            v.push(format!("{}/{}", base, sub));
        }
    }
    v.extend(["/data/adb/nomount/bin/nm", "/data/adb/nomount/bin/nomount", "/data/adb/ksu/bin/nm", "/data/adb/ap/bin/nm"].map(String::from).into_iter());
    for s in v {
        let p = PathBuf::from(&s);
        if p.is_file() && fs::metadata(&p).map(|m| m.mode() & 0o111 != 0).unwrap_or(false) { return Some(p); }
    }
    for s in ["/system/bin/nm", "/system/bin/nomount", "/data/adb/ksu/bin/nm", "/data/adb/ap/bin/nm"] {
        let p = PathBuf::from(s);
        if p.is_file() && (run_with_timeout(&p, &["version"], 5) || run_with_timeout(&p, &["ver"], 5)) { return Some(p); }
    }
    None
}

fn run_with_timeout(prog: &Path, args: &[&str], secs: u64) -> bool {
    let p = prog.to_string_lossy().to_string();
    let t = sysbin("timeout");
    let sec = secs.to_string();
    let mut a: Vec<String> = vec![sec, p];
    a.extend(args.iter().map(|x| x.to_string()));
    let o = if Path::new("/system/bin/timeout").exists() || Path::new("/usr/bin/timeout").exists() {
        Command::new(&t).args(&a).output()
    } else {
        Command::new(&a[1]).args(&a[2..]).output()
    };
    o.map(|x| x.status.success()).unwrap_or(false)
}

pub fn nm_mirror(ctx: &Ctx) -> i32 {
    if !ctx.overrides.is_dir() { return 2; }
    let files = crate::ctx::collect_files(&ctx.overrides);
    if files.is_empty() {
        if ctx.nm_root.exists() || ctx.nm_list.exists() {
            /* 清单/镜像清空时必须同时撤掉旧规则，否则残留规则会继续覆盖。 */
            nm_purge(ctx);
            log::info(ctx, "mount", "无覆盖文件，已清空 NoMount 镜像、清单与旧规则");
        }
        return 2;
    }
    let old = fs::read_to_string(&ctx.nm_list).unwrap_or_default();
    let mut cur = String::new();
    for src in files {
        let rel = match src.strip_prefix(&ctx.overrides) {
            Ok(r) => r.to_path_buf(),
            Err(_) => continue,
        };
        let dst = ctx.nm_root.join(&rel);
        if let Some(p) = dst.parent() { let _ = fs::create_dir_all(p); }
        if fs::copy(&src, &dst).is_err() { continue; }
        if let Ok(md) = fs::metadata(&src) { let _ = fs::set_permissions(&dst, fs::Permissions::from_mode(md.mode() & 0o777)); }
        let orig = Path::new("/").join(&rel);
        if orig.exists() {
            if let Ok(md) = fs::metadata(&orig) {
                let uid = format!("{}:{}", md.uid(), md.gid());
                let d = dst.to_string_lossy();
                let _ = cmd_out(&sysbin("chown"), &[&uid, &d]);
            }
            let o = orig.to_string_lossy();
            let d = dst.to_string_lossy();
            let _ = cmd_out(&sysbin("chcon"), &["--reference", &o, &d]);
        }
        cur.push_str(&format!("{}\n", rel.to_string_lossy()));
    }
    if cur.trim().is_empty() {
        nm_purge(ctx);
        log::warn(ctx, "mount", "NoMount 镜像复制失败，已撤回旧规则");
        return 2;
    }
    let mut miss = false;
    for oldrel in old.lines() {
        let r = oldrel.trim();
        if r.is_empty() || r.contains("..") { continue; }
        if !cur.lines().any(|x| x.trim() == r) {
            let _ = fs::remove_file(ctx.nm_root.join(r));
            miss = true;
        }
    }
    if miss {
        let _ = fs::write(&ctx.nm_list, &cur);
        return 0;
    }
    if old == cur { return 1; }
    let _ = fs::write(&ctx.nm_list, &cur);
    0
}

fn nm_needs_inject(ctx: &Ctx) -> bool {
    let list = fs::read_to_string(&ctx.nm_list).unwrap_or_default();
    let mark = ctx.run.join("nm.state");
    if let Ok(old) = fs::read_to_string(&mark) {
        if old == list && !list.trim().is_empty() {
            return false;
        }
    }
    let Some(b) = nm_bin() else { return true; };
    let Some(first) = read_lines(&ctx.nm_list).first().cloned() else { return true; };
    let out = run_with_timeout_get(&b, &["ls"], 10).unwrap_or_default();
    if out.is_empty() { return true; }
    !out.lines().any(|l| l.contains(&format!("/{}", first.trim())))
}

fn run_with_timeout_get(prog: &Path, args: &[&str], secs: u64) -> Option<String> {
    let p = prog.to_string_lossy().to_string();
    let sec = secs.to_string();
    let mut a: Vec<String> = vec![sec, p];
    a.extend(args.iter().map(|x| x.to_string()));
    if Path::new("/system/bin/timeout").exists() || Path::new("/usr/bin/timeout").exists() {
        Command::new("timeout").args(&a).output().ok().map(|o| String::from_utf8_lossy(&o.stdout).to_string())
    } else {
        Command::new(&a[1]).args(&a[2..]).output().ok().map(|o| String::from_utf8_lossy(&o.stdout).to_string())
    }
}

pub fn nm_health() -> bool {
    let Some(b) = nm_bin() else { return false; };
    /* 新版 NoMount CLI 是 `nm version`；旧版才是 `nm ver`。 */
    run_with_timeout(&b, &["version"], 5) || run_with_timeout(&b, &["ver"], 5)
}

fn nm_reload(ctx: &Ctx) -> bool {
    if !nm_health() { return false; }
    let Some(b) = nm_bin() else { return false; };
    let lines = read_lines(&ctx.nm_list);
    if lines.is_empty() { return false; }
    let mut ok = 0; let mut bad = 0;
    let mut failed: Vec<String> = Vec::new();
    for rel in lines {
        let rel = rel.trim();
        if rel.is_empty() || rel.contains("..") { continue; }
        let src = ctx.nm_root.join(rel);
        if !src.is_file() { bad += 1; failed.push(rel.to_string()); continue; }
        let target = format!("/{}", rel);
        let src_s = src.to_string_lossy();
        /* 新版 CLI：nm rule add <virtual_path> <real_path>
         * 旧版 CLI：nm add <virtual_path> <real_path>
         * 先试新版，失败再回退旧版；两种都支持删除旧规则。 */
        let _ = run_with_timeout(&b, &["rule", "del", &target], 10);
        let mut added = run_with_timeout(&b, &["rule", "add", &target, &src_s], 10);
        if !added {
            let _ = run_with_timeout(&b, &["del", &target], 10);
            added = run_with_timeout(&b, &["add", &target, &src_s], 10);
        }
        if added { ok += 1; } else { bad += 1; failed.push(rel.to_string()); }
    }
    if ok > 0 && bad == 0 {
        let _ = fs::write(ctx.run.join("nm.state"), fs::read_to_string(&ctx.nm_list).unwrap_or_default());
        true
    } else {
        let sample = if failed.is_empty() { "-".into() } else { failed.join(",") };
        log::warn(ctx, "mount", &format!("NoMount 规则注入成功 {} 失败 {}（{}），回退 bind 前清理部分规则", ok, bad, sample));
        nm_purge(ctx);
        false
    }
}

fn nm_purge(ctx: &Ctx) {
    let b = nm_bin();
    let lines = read_lines(&ctx.nm_list);
    if let Some(b) = b {
        for rel in lines {
            let rel = rel.trim();
            if rel.is_empty() || rel.contains("..") { continue; }
            let target = format!("/{}", rel);
            let _ = run_with_timeout(&b, &["rule", "del", &target], 10);
            let _ = run_with_timeout(&b, &["del", &target], 10);
            let _ = fs::remove_file(ctx.nm_root.join(rel));
        }
    }
    let _ = fs::remove_dir_all(&ctx.nm_root);
    let _ = fs::write(&ctx.nm_list, "");
    let _ = fs::remove_file(ctx.run.join("nm.state"));
    log::info(ctx, "mount", "已从 NoMount 撤下覆盖层");
}

fn chmod_chown_con(dst: &Path, src: &Path) {
    if let Ok(md) = fs::metadata(dst) {
        let _ = fs::set_permissions(src, fs::Permissions::from_mode(md.mode() & 0o777));
        let uid = format!("{}:{}", md.uid(), md.gid());
        let s = src.to_string_lossy();
        let _ = cmd_out(&sysbin("chown"), &[&uid, &s]);
    }
    let d = dst.to_string_lossy();
    let s = src.to_string_lossy();
    let _ = cmd_out(&sysbin("chcon"), &["--reference", &d, &s]);
}

fn mount_bind(src: &Path, dst: &Path) -> bool {
    let p = std::env::var("SD_MOUNT_BIN").unwrap_or_else(|_| sysbin("mount"));
    let s = src.to_string_lossy(); let d = dst.to_string_lossy();
    cmd_out(&p, &["-o", "bind", &s, &d]).map(|o| o.status.success()).unwrap_or(false)
        || cmd_out(&p, &["--bind", &s, &d]).map(|o| o.status.success()).unwrap_or(false)
}

fn umount_lazy(dst: &Path) -> bool {
    let p = std::env::var("SD_UMOUNT_BIN").unwrap_or_else(|_| sysbin("umount"));
    let d = dst.to_string_lossy();
    cmd_out(&p, &["-l", &d]).map(|o| o.status.success()).unwrap_or(false)
}

fn mount_prefixes(ctx: &Ctx) -> Vec<String> {
    let mut roots: Vec<PathBuf> = vec![
        ctx.moddir.clone(),
        ctx.overrides.clone(),
        ctx.backup.clone(),
        PathBuf::from("/data/adb/modules/quickcharge"),
        PathBuf::from("/data/adb/modules/quickcharge/files"),
        PathBuf::from("/data/adb/modules_update/quickcharge"),
        PathBuf::from("/data/adb/modules_update/quickcharge/files"),
    ];
    if let Some(m) = read1(&ctx.data.join("moddir")) {
        let p = PathBuf::from(m);
        roots.push(p.clone());
        roots.push(p.join("files"));
    }
    let mut pf = Vec::new();
    for d in roots {
        let s = d.to_string_lossy().trim_end_matches('/').to_string();
        if s.is_empty() { continue; }
        let p = format!("{}/", s);
        if !pf.contains(&p) { pf.push(p); }
        if let Some(rest) = s.strip_prefix("/data/") {
            let q = format!("/{}/", rest);
            if !pf.contains(&q) { pf.push(q); }
        }
    }
    pf
}

fn mountinfo_path() -> String {
    std::env::var("SD_MOUNTINFO").unwrap_or_else(|_| "/proc/self/mountinfo".into())
}

fn has_ours_mounts(ctx: &Ctx) -> bool {
    let Ok(s) = fs::read_to_string(mountinfo_path()) else { return false; };
    let pf = mount_prefixes(ctx);
    for line in s.lines() {
        let f: Vec<&str> = line.split_whitespace().collect();
        if f.len() < 6 { continue; }
        if pf.iter().any(|p| f[3].starts_with(p)) { return true; }
    }
    false
}

fn mountinfo_ours(ctx: &Ctx, target: &Path) -> bool {
    let Ok(s) = fs::read_to_string(mountinfo_path()) else { return false; };
    let t = target.to_string_lossy();
    let pf = mount_prefixes(ctx);
    for line in s.lines() {
        let f: Vec<&str> = line.split_whitespace().collect();
        if f.len() < 6 || f[4] != t { continue; }
        if pf.iter().any(|p| f[3].starts_with(p)) { return true; }
    }
    false
}

pub fn umount_overrides(ctx: &Ctx, purge: bool) {
    let files = crate::ctx::collect_files(&ctx.overrides);
    let mut left = Vec::new();
    for f in &files {
        let Ok(rel) = f.strip_prefix(&ctx.overrides) else { continue; };
        let dst = Path::new("/").join(rel);
        if dst.exists() && mountinfo_ours(ctx, &dst) {
            // 只卸载 bind，绝不能删除 /odm /vendor 下的系统原文件。
            if !umount_lazy(&dst) { left.push(dst); }
        }
    }
    // 按 mountinfo 兜底
    if let Ok(s) = fs::read_to_string(mountinfo_path()) {
        let pf = mount_prefixes(ctx);
        for line in s.lines() {
            let f: Vec<&str> = line.split_whitespace().collect();
            if f.len() < 6 { continue; }
            if pf.iter().any(|p| f[3].starts_with(p)) { let _ = umount_lazy(Path::new(f[4])); }
        }
    }
    // 兜底卸载后再核对一次，避免把已卸下的路径留在清单里
    let mut still = Vec::new();
    for p in &left {
        if mountinfo_ours(ctx, p) { still.push(p.clone()); }
    }
    left = still;
    if left.is_empty() {
        let _ = fs::write(&ctx.mounts_file, "");
        log::info(ctx, "mount", "配置覆盖已全部卸载");
    } else {
        let mut s = String::new();
        for p in &left { s.push_str(&format!("{}\n", p.display())); }
        let _ = fs::write(&ctx.mounts_file, s);
        log::warn(ctx, "mount", &format!("{} 条未卸净，清单已保留待下次重试", left.len()));
    }
    if purge { nm_purge(ctx); }
}

fn rebuild_guard(ctx: &Ctx) -> bool {
    let now = uptime_secs() as i64;
    let f = ctx.run.join("ovr.try");
    let last = read1(&f).and_then(|x| x.parse::<i64>().ok()).unwrap_or(0);
    if now >= last && now - last < 20 { return false; }
    let _ = write1(&f, &now.to_string());
    true
}

pub fn mount_overrides(ctx: &Ctx, state: &State) {
    if state.get_or("overrides_off", "0") == "1" {
        umount_overrides(ctx, true);
        log::info(ctx, "mount", "配置改写已关闭(overrides off)，不挂载");
        return;
    }
    if !ctx.overrides.is_dir() { return; }
    let mut total = crate::ctx::collect_files(&ctx.overrides).len();
    if total == 0 {
        // 产物为空但仍有 built/镜像残留时，原版会重建；否则一次失败后会一直停在
        // 「配置 0 项·需重建」。这里恢复自动重建，并用 20 秒节流避免反复扫描。
        let need = ctx.built.is_file() || !read_lines(&ctx.nm_list).is_empty() || ctx.nm_root.is_dir();
        if need && rebuild_guard(ctx) {
            log::warn(ctx, "mount", "覆盖层产物为 0（目录为空），重建覆盖层");
            build_overrides(ctx, state);
            total = crate::ctx::collect_files(&ctx.overrides).len();
        }
        if total == 0 {
            if has_ours_mounts(ctx) { umount_overrides(ctx, false); }
            let _ = fs::write(&ctx.mounts_file, "");
            log::warn(ctx, "mount", "没有可覆盖的配置（源文件缺失或本机无对应配置），温度伪装不受影响");
            return;
        }
    }
    if nm_active().is_some() {
        let rc = nm_mirror(ctx);
        let _ = fs::write(&ctx.mounts_file, "");
        let had_fallback = ctx.run.join("bind.fallback").exists();
        let mut ok = false;
        if !nm_health() {
            log::warn(ctx, "mount", "NoMount 无响应，尝试回退 bind mount");
        } else {
            match rc {
                1 => {
                    /* 内容相同不代表规则还在；新版 CLI 的 ls 也换成了 rule list。
                     * 统一重新注入，避免检查命令不兼容时误判。 */
                    if nm_reload(ctx) { log::info(ctx, "mount", "NoMount 规则已补注入，无挂载"); ok = true; }
                    else { log::warn(ctx, "mount", "NoMount 规则缺失且注入失败，尝试回退 bind mount"); }
                }
                0 => {
                    if nm_reload(ctx) { log::info(ctx, "mount", "已交给 NoMount 注入，无挂载"); ok = true; }
                    else { log::warn(ctx, "mount", "NoMount 注入失败，尝试回退 bind mount"); }
                }
                _ => log::warn(ctx, "mount", "NoMount 镜像写入失败，退回 bind mount"),
            }
        }
        if ok {
            if had_fallback { umount_overrides(ctx, false); }
            let _ = fs::remove_file(ctx.run.join("bind.fallback"));
            return;
        }
    }
    if let Some(mm) = mm_active() {
        let rc = nm_mirror(ctx);
        if rc != 2 {
            let _ = fs::write(&ctx.mounts_file, "");
            log::info(ctx, "mount", &format!("已交给 {}，system/ 下 {} 个文件，开机挂载", mm_name(&mm), read_lines(&ctx.nm_list).len()));
            return;
        }
    }
    umount_overrides(ctx, false);
    let mut list = String::new();
    for src in crate::ctx::collect_files(&ctx.overrides) {
        let Ok(rel) = src.strip_prefix(&ctx.overrides) else { continue; };
        let dst = Path::new("/").join(rel);
        if !dst.exists() { continue; }
        chmod_chown_con(&dst, &src);
        umount_lazy(&dst);
        if mount_bind(&src, &dst) { list.push_str(&format!("{}\n", dst.display())); }
        else { log::err(ctx, "mount", &format!("挂载失败: {}", dst.display())); }
    }
    let n = list.lines().count();
    let _ = fs::write(&ctx.mounts_file, list);
    if n > 0 && nm_active().is_some() {
        let _ = fs::write(ctx.run.join("bind.fallback"), "1\n");
    }
    log::info(ctx, "mount", &format!("配置覆盖已挂载，累计 {}/{} 条", n, total));
}

fn same_mount_path(a: &str, b: &str) -> bool {
    if a == b { return true; }
    // /vendor 等路径可能是 /system/vendor 的别名；/proc/mounts 会显示规范化后的目标。
    match (fs::canonicalize(a), fs::canonicalize(b)) {
        (Ok(x), Ok(y)) => x == y,
        _ => false,
    }
}

fn bind_mount_state(ctx: &Ctx) -> (usize, usize) {
    let want: Vec<String> = read_lines(&ctx.mounts_file).into_iter()
        .map(|l| l.trim().to_string()).filter(|l| !l.is_empty()).collect();
    if want.is_empty() { return (0, 0); }
    let mut hit = 0;
    if let Ok(s) = fs::read_to_string("/proc/mounts") {
        for line in s.lines() {
            let f: Vec<&str> = line.split_whitespace().collect();
            if f.len() >= 2 && want.iter().any(|w| same_mount_path(w, f[1])) { hit += 1; }
        }
    }
    (hit, want.len())
}

fn bind_state(ctx: &Ctx) -> (usize, usize) {
    /* 用目标文件内容判断覆盖是否真正生效。
     * 仅查 /proc/mounts 会因为 /vendor 与 /system/vendor 别名、
     * 文件 bind 挂载或挂载命名空间差异漏判，导致界面一直显示“未挂载”，
     * 并触发 mount_watch 反复卸载/重挂。 */
    let files = crate::ctx::collect_files(&ctx.overrides);
    let total = files.len();
    if total == 0 { return (0, 0); }
    let mut hit = 0;
    for src in files {
        let Ok(rel) = src.strip_prefix(&ctx.overrides) else { continue; };
        let dst = Path::new("/").join(rel);
        if let (Ok(a), Ok(b)) = (fs::read(&src), fs::read(&dst)) {
            if a == b { hit += 1; }
        }
    }
    (hit, total)
}

pub fn bind_alive(ctx: &Ctx) -> bool {
    /* NoMount / Meta 正常时，内容相等也可能来自镜像，不能据此误报成 bind。
     * 但 NoMount 注入失败、已经回退 bind 时，必须用内容验证兜底。 */
    let fallback = ctx.run.join("bind.fallback").exists();
    let (hit, total) = if !fallback && (nm_active().is_some() || mm_active().is_some()) {
        bind_mount_state(ctx)
    } else {
        bind_state(ctx)
    };
    total > 0 && hit >= total
}

pub fn mount_mode(ctx: &Ctx) -> String {
    // 先看真实 bind 挂载：NoMount/Hybrid 镜像失败时可能回退到 bind，
    // 此时不能仍按 nm.list 旧状态显示。
    if bind_alive(ctx) { return "bind".into(); }
    let active = overrides_state(ctx) == "yes";
    if nm_active().is_some() {
        return if active { "nomount".into() } else { "nomount-idle".into() };
    }
    if mm_active().is_some() {
        return if active { "meta".into() } else { "meta-idle".into() };
    }
    "none".into()
}

pub fn overrides_state(ctx: &Ctx) -> String {
    if bind_alive(ctx) { return "yes".into(); }
    /* NoMount/Meta 的清单存在不代表规则还在。只信实际目标文件内容；
     * 规则丢失时返回 no/partial，让 mount_watch 重新注入。 */
    let (hit, total) = bind_state(ctx);
    if total > 0 && hit >= total { "yes".into() }
    else if hit > 0 { "partial".into() }
    else { "no".into() }
}

pub fn mount_watch(ctx: &Ctx, state: &State) {
    if state.get_or("overrides_off", "0") == "1" { return; }
    let step = fs::read_to_string(ctx.data.join("phase.pfs")).ok()
        .and_then(|s| s.split_whitespace().find(|x| x.starts_with("step=")).map(|x| x[5..].to_string())).unwrap_or_default();
    if step == "safe-mode" { return; }
    if ctx.run.join("mw.hold").exists() { return; }
    if overrides_state(ctx) == "yes" {
        let _ = fs::remove_file(ctx.run.join("mw.state"));
        let _ = fs::remove_file(ctx.run.join("mw.hold"));
        return;
    }
    let up = crate::ctx::uptime_secs() as i64;
    let st = fs::read_to_string(ctx.run.join("mw.state")).unwrap_or_default();
    let f: Vec<&str> = st.split_whitespace().collect();
    let mut last: i64 = f.first().and_then(|x| x.parse().ok()).unwrap_or(0);
    let mut n: i64 = f.get(1).and_then(|x| x.parse().ok()).unwrap_or(0);
    if up < last { let _ = fs::remove_file(ctx.run.join("mw.state")); last = 0; n = 0; }
    let gap = match n { 0 => 60, 1 => 180, 2 => 600, _ => return };
    if up - last < gap { return; }
    if nm_active().is_some() && !nm_health() {
        if up < 180 { log::info(ctx, "mount", "NoMount 尚未就绪，稍后重试"); return; }
        let _ = fs::write(ctx.run.join("mw.hold"), "");
        log::warn(ctx, "mount", "NoMount 无响应，已暂停自动补挂（本次开机不再重试）");
        return;
    }
    let nn = n + 1;
    let _ = fs::write(ctx.run.join("mw.state"), format!("{} {}\n", up, nn));
    mount_overrides(ctx, state);
    if overrides_state(ctx) == "yes" {
        let _ = fs::remove_file(ctx.run.join("mw.state"));
        let _ = fs::remove_file(ctx.run.join("mw.hold"));
        log::info(ctx, "mount", &format!("覆盖层已自动补挂（第 {} 次尝试）", nn));
    } else {
        log::warn(ctx, "mount", &format!("覆盖层仍未生效，第 {} 次尝试", nn));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn strong_control_raises_gear_and_flips_true() {
        let src = r#"<root><feature><x flag="true" /></feature><globalPolicy><gear_config tempGear="5" cpu="3" /><gear_config tempGear="8" cpu="5" /></globalPolicy></root>"#;
        let out = xf_control_strong(src);
        assert!(out.contains("flag=\"false\""));
        assert_eq!(out.matches("tempGear=\"99\"").count(), 2);
        assert!(verify_xml(src, &out));
    }

    #[test]
    fn strong_high_temp_sets_switch_and_threshold() {
        let src = "<filter-conf><isOpen>1</isOpen><HighTemperatureProtectSwitch>true</HighTemperatureProtectSwitch><HighTemperatureProtectThresholdIn>490</HighTemperatureProtectThresholdIn></filter-conf>";
        let out = xf_high_temp_strong(src);
        assert!(out.contains("<HighTemperatureProtectSwitch>false</HighTemperatureProtectSwitch>"));
        assert!(out.contains("<HighTemperatureProtectThresholdIn>570</HighTemperatureProtectThresholdIn>"));
        assert!(out.contains("<isOpen>0</isOpen>"));
    }

    #[test]
    fn strong_devices_range() {
        let out = xf_devices_strong(r#"{"temp_window":"[150,450]"}"#);
        assert!(out.contains("[100,500]"));
    }

    #[test]
    fn strong_legacy_is_open() {
        let out = xf_legacy_strong("<root><isOpen>1</isOpen><thermal_battery_temp>30</thermal_battery_temp></root>");
        assert!(out.contains("<isOpen>0</isOpen>"));
        assert!(out.contains("<thermal_battery_temp>0</thermal_battery_temp>"));
    }

    #[test]
    fn cfg_dirs_dedup_vendor_alias() {
        use std::os::unix::fs::symlink;
        let root = std::env::temp_dir().join(format!("qc_cfg_dirs_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let sys = root.join("system/vendor/etc");
        let vendor = root.join("vendor");
        let _ = std::fs::create_dir_all(&sys);
        let _ = symlink(root.join("system/vendor"), &vendor);
        let old = std::env::var("SD_CFG_DIRS").ok();
        let dirs = format!("{}:{}", vendor.join("etc").display(), sys.display());
        unsafe { std::env::set_var("SD_CFG_DIRS", &dirs); }
        let out = cfg_dirs();
        match old {
            Some(v) => unsafe { std::env::set_var("SD_CFG_DIRS", v); },
            None => unsafe { std::env::remove_var("SD_CFG_DIRS"); },
        }
        let _ = std::fs::remove_dir_all(&root);
        assert_eq!(out.len(), 1, "vendor/system-vendor 别名应去重: {:?}", out);
        assert!(out[0].contains("/system/vendor/etc"), "应优先保留 system/vendor: {:?}", out);
    }
}
