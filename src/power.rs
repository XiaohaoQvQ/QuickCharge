use crate::ctx::{boot_id, prop, read1, read_int, read_lines, uptime_secs, write1, Ctx};
use crate::state::State;
use std::fs;
use std::path::Path;

pub fn temp_norm_zone(raw: &str) -> Option<i64> {
    let mut s = raw.trim().to_string();
    if let Some((a, _)) = s.split_once('.') {
        s = a.to_string();
    }
    let v: i64 = s.parse().ok()?;
    if v < 0 { return None; }
    let c = if v >= 2000 { v / 1000 } else if v >= 150 { v / 10 } else { v };
    if c <= 150 { Some(c) } else { None }
}

pub fn batt_temp_norm(raw: i64) -> Option<i64> {
    if raw < 0 { return None; }
    let c = if raw >= 1000 { raw / 1000 } else { raw / 10 };
    if (0..=120).contains(&c) { Some(c) } else { None }
}

fn temp_auto(raw: i64) -> Option<i64> {
    if raw < 0 { return None; }
    let c = if raw >= 1000 { raw / 1000 } else if raw >= 100 { raw / 10 } else { raw };
    if (0..=120).contains(&c) { Some(c) } else { None }
}

fn ps_temp_name(p: &str) -> String {
    if p.ends_with("/power_supply/battery/temp") {
        "power_supply_battery_temp".into()
    } else if p.ends_with("/power_supply/bms/temp") {
        "power_supply_bms_temp".into()
    } else if p.ends_with("/power_supply/mtk-battery/temp") {
        "power_supply_mtk_battery_temp".into()
    } else if p.ends_with("/power_supply/mtk-gauge/temp") {
        "power_supply_mtk_gauge_temp".into()
    } else if p.ends_with("/oplus_chg/battery/batt_temp") {
        "oplus_chg_battery_batt_temp".into()
    } else {
        let mut out = String::new();
        for c in p.chars() {
            out.push(if c == '/' || c == '.' { '_' } else { c });
        }
        out.trim_start_matches("sys_class_").trim_start_matches("_sys_class_").to_string()
    }
}

fn live_batt_zone_temp_src() -> Option<(i64, String)> {
    let rd = fs::read_dir("/sys/class/thermal").ok()?;
    let mut best: Option<(i32, i64)> = None;
    for e in rd.flatten() {
        let p = e.path();
        let Some(ty) = fs::read_to_string(p.join("type")).ok() else { continue; };
        let ty = ty.trim().to_lowercase();
        if !(ty == "battery" || ty == "batt" || ty.contains("battery")) { continue; }
        let Some(raw) = fs::read_to_string(p.join("temp")).ok() else { continue; };
        let Some(v) = temp_norm_zone(raw.trim()) else { continue; };
        // 0 常表示温区未就绪/占位，不能当成有效 0℃ 电池温度。
        if v <= 0 { continue; }
        let rank = if ty == "battery" || ty == "batt" { 0 } else { 1 };
        if best.map(|(r, _)| rank < r).unwrap_or(true) { best = Some((rank, v)); }
    }
    best.map(|(_, v)| (v, "thermal_zone".into()))
}

pub fn battery_temp(ctx: &Ctx) -> Option<i64> {
    battery_temp_with_src(ctx).map(|(v, _)| v)
}

pub fn battery_temp_with_src(ctx: &Ctx) -> Option<(i64, String)> {
    // 优先读取未被伪装的电池 thermal_zone，避免使用启动时保存的静态
    // power_supply 备份；后者会让 UI/温控长期停在旧温度。
    if let Some(v) = live_batt_zone_temp_src() { return Some(v); }
    let marker = ctx.run.join("spoof.applied.batt");
    let nodes = [
        ctx.ps.join("battery/temp"),
        ctx.ps.join("mtk-battery/temp"),
        ctx.ps.join("mtk-gauge/temp"),
        ctx.ps.join("bms/temp"),
    ];
    let mut zero_seen = false;
    for p in nodes.iter() {
        if !p.is_file() { continue; }
        let raw = if marker.exists() {
            let b = ctx.run.join(format!("ps_{}.real", ps_temp_name(&p.to_string_lossy())));
            read1(&b).or_else(|| read1(p))
        } else {
            read1(p)
        };
        if let Some(raw) = raw {
            if let Ok(v) = raw.parse::<i64>() {
                if let Some(c) = batt_temp_norm(v) {
                    // 某些设备/模块会把第一个 battery/temp 写成 0；优先找非零真实节点，
                    // 否则 real=0 会把 PS 节点的单位判断带偏。
                    if c > 0 { return Some((c, ps_temp_name(&p.to_string_lossy()))); }
                    zero_seen = true;
                }
            }
        }
    }
    for p in [
        ctx.ps.join("battery/uevent"),
        ctx.ps.join("mtk-gauge/uevent"),
        ctx.ps.join("bms/uevent"),
    ] {
        if let Ok(s) = fs::read_to_string(&p) {
            for line in s.lines() {
                if let Some(v) = line.strip_prefix("TEMP=").or_else(|| line.strip_prefix("POWER_SUPPLY_TEMP=")) {
                    if let Ok(n) = v.trim().parse::<i64>() {
                        if let Some(c) = batt_temp_norm(n) {
                            if c > 0 { return Some((c, "power_supply_uevent".into())); }
                            zero_seen = true;
                        }
                    }
                }
            }
        }
    }
    // 非标准别名节点（battery/batt_temp、oplus_chg/battery/batt_temp 等）可能使用
    // °C / 0.1°C / 毫°C 中任意一种；用数值量级自适应，只在前面节点都没读到非零值时兜底。
    for p in [
        ctx.ps.join("battery/batt_temp"),
        ctx.ps.join("battery/battery_temp"),
        ctx.oplus_chg.join("batt_temp"),
        std::path::PathBuf::from("/sys/devices/virtual/oplus_chg/battery/batt_temp"),
    ] {
        if !p.is_file() { continue; }
        let raw = if marker.exists() {
            let b = ctx.run.join(format!("ps_{}.real", ps_temp_name(&p.to_string_lossy())));
            read1(&b).or_else(|| read1(&p))
        } else { read1(&p) };
        if let Some(raw) = raw {
            if let Ok(v) = raw.parse::<i64>() {
                if let Some(c) = temp_auto(v) {
                    if c > 0 { return Some((c, ps_temp_name(&p.to_string_lossy()))); }
                    zero_seen = true;
                }
            }
        }
    }
    if zero_seen { Some((0, "power_supply_zero".into())) } else { None }
}

pub fn ps_attr(ctx: &Ctx, attr: &str) -> Option<String> {
    for n in ["battery", "mtk-battery", "mtk-gauge", "bms"] {
        if let Some(v) = read1(&ctx.ps.join(n).join(attr)) {
            return Some(v);
        }
    }
    None
}

pub fn battery_status(ctx: &Ctx) -> String {
    ps_attr(ctx, "status").unwrap_or_else(|| "Unknown".into())
}

pub fn capacity(ctx: &Ctx) -> Option<i64> {
    ps_attr(ctx, "capacity")?.parse().ok()
}

pub fn voltage_now(ctx: &Ctx) -> Option<i64> {
    let v: i64 = ps_attr(ctx, "voltage_now")?.parse().ok()?;
    let mut v = if v > 0 && v < 20000 { v * 1000 } else { v };
    if v > 100000 { v /= 1000; }
    Some(v)
}

#[derive(Clone, Default)]
pub struct Bcc {
    pub ok: bool,
    pub v0: i64,
    pub v1: i64,
    pub ma: Option<i64>,
    pub raw: String,
}

pub fn bcc_parse(ctx: &Ctx) -> Bcc {
    let mut b = Bcc::default();
    let Some(raw) = read1(&ctx.oplus_chg.join("bcc_parms")) else { return b; };
    b.raw = raw.clone();
    let fields: Vec<&str> = raw.split(',').collect();
    if fields.len() != 19 { return b; }
    b.v0 = fields[6].trim().parse().unwrap_or(0);
    b.ma = fields[8].trim().parse().ok();
    b.v1 = fields[11].trim().parse().unwrap_or(0);
    b.ok = b.v0 > 0 && b.ma.is_some();
    b
}

#[derive(Clone, Default)]
pub struct Cells {
    pub cells: i64,
    pub src: String,
}

pub fn cells_resolve(ctx: &Ctx, state: &State, v0: i64, v1: i64, pv: Option<i64>) -> Cells {
    let mode = state.get_or("cells_mode", "auto");
    if mode == "1" { return Cells { cells: 1, src: "manual".into() }; }
    if mode == "2" { return Cells { cells: 2, src: "manual".into() }; }
    if let Some(raw) = read1(&ctx.oplus_chg.join("aging_ffc_data")) {
        let mut it = raw.split(',');
        let _ = it.next();
        if let Some(n) = it.next() {
            match n.trim() {
                "1" => return Cells { cells: 1, src: "aging".into() },
                "2" => return Cells { cells: 2, src: "aging".into() },
                _ => {}
            }
        }
    }
    if v0 > 0 {
        let ok = (2500..=5000).contains(&v0) && (2500..=5000).contains(&v1)
            && (v0 - v1).abs() <= 500 && (7000..=9600).contains(&(v0 + v1));
        if ok { return Cells { cells: 2, src: "bcc".into() }; }
        return Cells { cells: 1, src: "bcc".into() };
    }
    let pv = pv.or_else(|| voltage_now(ctx)).unwrap_or(0);
    let pv = if pv > 100000 { pv / 1000 } else { pv };
    if (6000..=9600).contains(&pv) {
        return Cells { cells: 2, src: "volt".into() };
    }
    Cells { cells: 1, src: "default".into() }
}

pub fn i_norm(ctx: &Ctx, path: &str, raw: i64) -> i64 {
    let a = raw.abs();
    if a > 100000 { return raw; }
    if path.ends_with("/bcc_current") || path.ends_with("/bcc_max")
        || path.ends_with("/normal_current_now") || path.ends_with("/step_charging_current")
        || path.ends_with("/chg_current_max") || path.ends_with("/input_current_limit")
        || path.ends_with("/charger/current_max")
    {
        return raw * 1000;
    }
    if path.ends_with("/battery/current_now") || path.ends_with("/bms/current_now")
        || path.ends_with("/battery/current_avg") || path.ends_with("/battery/input_current_now")
    {
        if a > 12000 { return raw; }
        let lock = ctx.data.join("cur.unit");
        if read1(&lock).as_deref() == Some("ma") { return raw * 1000; }
        if battery_status(ctx) == "Charging" {
            if let Some(bcc) = read1(&ctx.oplus_chg.join("bcc_current")) {
                if let Ok(b) = bcc.parse::<i64>() {
                    if b >= 50 && a >= b / 3 && a <= b * 3 {
                        let _ = write1(&lock, "ma");
                        return raw * 1000;
                    }
                }
            }
        }
    }
    raw
}

pub fn chg_current(ctx: &Ctx, bcc: &Bcc) -> Option<i64> {
    if bcc.ok {
        if let Some(ma) = bcc.ma {
            let best = ma * 1000;
            /* 高电量尾段常见 10~30mA；旧 50mA 门槛会让 UI 直接显示“—”。 */
            if best.abs() <= 15000000 { return Some(best); }
        }
    }
    let paths = [
        ctx.ps.join("battery/current_now"),
        ctx.ps.join("bms/current_now"),
        ctx.ps.join("battery/current_avg"),
    ];
    let mut best: Option<i64> = None;
    let mut best_abs = 0i64;
    for p in paths.iter() {
        let Some(raw) = read1(p) else { continue; };
        let Ok(v) = raw.parse::<i64>() else { continue; };
        let mut n = i_norm(ctx, &p.to_string_lossy(), v);
        let abs = n.abs();
        if abs == 0 || abs >= 15000000 { continue; }
        if best.is_none() || abs > best_abs {
            best = Some(n);
            best_abs = abs;
        }
        let _ = &mut n;
    }
    best
}

pub fn platform(ctx: &Ctx) -> (String, String) {
    let cache = ctx.run.join("power.plat");
    if let Ok(s) = fs::read_to_string(&cache) {
        if let Some(first) = s.split_whitespace().next() {
            if first == "mtk" || first == "qcom" { return (first.into(), String::new()); }
            if first == "other" {
                let stamp: u64 = s.split_whitespace().nth(1).and_then(|x| x.parse().ok()).unwrap_or(0);
                let up = uptime_secs();
                if up >= stamp && up - stamp < 60 { return ("other".into(), "缓存".into()); }
            }
        }
    }
    let bp = prop("ro.board.platform");
    let sm = prop("ro.soc.manufacturer");
    let hw = prop("ro.hardware");
    let all = format!("{}{}", bp, hw);
    let (plat, why) = if sm.to_lowercase().contains("mediatek") || sm.contains("MTK") {
        ("mtk", bp.clone())
    } else if sm.to_lowercase().contains("qualcomm") {
        ("qcom", bp.clone())
    } else if all.contains("mt") || all.contains("MT") || all.contains("MTK") {
        ("mtk", bp.clone())
    } else if all.contains("qcom") || all.contains("msm") || all.contains("kona")
        || all.contains("taro") || all.contains("kalama") || all.contains("crow")
        || all.contains("pineapple") || all.contains("canoe")
    {
        ("qcom", bp.clone())
    } else {
        ("other", bp.clone())
    };
    let why = if why.is_empty() { "未知".into() } else { why };
    let _ = fs::write(&cache, format!("{} {}\n", plat, uptime_secs()));
    (plat.into(), why)
}

fn median(ctx: &Ctx, raw: i64, code: i64) -> i64 {
    let now = crate::ctx::now_epoch();
    let hist = ctx.run.join("power.hist");
    let mut vals: Vec<i64> = Vec::new();
    if let Ok(s) = fs::read_to_string(&hist) {
        for line in s.lines().rev() {
            let parts: Vec<&str> = line.split_whitespace().collect();
            if parts.len() != 3 { continue; }
            let t: i64 = parts[0].parse().unwrap_or(0);
            let c: i64 = parts[1].parse().unwrap_or(-1);
            let v: i64 = parts[2].parse().unwrap_or(0);
            if c == code && t <= now && t >= now - 60 {
                vals.push(v);
                if vals.len() >= 4 { break; }
            }
        }
    }
    let mut keep: Vec<String> = Vec::new();
    for line in read_lines(&hist) {
        let parts: Vec<&str> = line.split_whitespace().collect();
        if parts.len() != 3 { continue; }
        let t: i64 = parts[0].parse().unwrap_or(0);
        let c: i64 = parts[1].parse().unwrap_or(-1);
        if c == code && t <= now && t >= now - 60 { keep.push(line); }
    }
    keep.push(format!("{} {} {}", now, code, raw));
    if keep.len() > 5 { keep = keep.split_off(keep.len() - 5); }
    let _ = fs::write(&hist, format!("{}\n", keep.join("\n")));
    vals.push(raw);
    vals.sort();
    match vals.len() {
        5 => vals[2],
        3 | 4 => vals[1],
        _ => raw,
    }
}

const CHGLOG_HEADER: &str = "sec,cap,ma,mv,w,temp,proto,status\n";
const CHGLOG_KEEP: usize = 3600;

fn trim_chglog(ctx: &Ctx) {
    let p = ctx.data.join("chglog.csv");
    /* 先看大小再读文件：原来每 2 秒整读一次（最多 300KB），纯浪费 I/O。 */
    let Ok(m) = std::fs::metadata(&p) else { return; };
    if m.len() < 300_000 { return; }
    let Ok(s) = std::fs::read_to_string(&p) else { return; };
    let lines: Vec<&str> = s.lines().collect();
    if lines.len() <= CHGLOG_KEEP + 100 { return; }
    let mut out = String::from(CHGLOG_HEADER);
    for l in &lines[lines.len() - CHGLOG_KEEP..] { out.push_str(l); out.push('\n'); }
    let _ = fs::write(&p, out);
}

/* 记录本次充电开始的时刻，给 UI 画“从充电开始的秒数”横轴。
 * 充电期间同时把完整样本写入 data/chglog.csv，WebUI 没开也在记；
 * 不充电时不写。协商瞬间 battery_status 会短暂变 Not charging，用 5 拍（约 10s）宽限。 */
pub fn charge_tick(ctx: &Ctx, state: &State) {
    let st = battery_status(ctx);
    let f = ctx.run.join("chg.start");
    let gap = ctx.run.join("chg.gap");
    if st == "Charging" || st == "Full" {
        let _ = fs::remove_file(&gap);
        if charge_start(ctx).is_none() {
            let _ = fs::write(&f, format!("{}|{}\n", crate::ctx::now_epoch(), crate::ctx::boot_id()));
            let _ = fs::write(ctx.data.join("chglog.csv"), CHGLOG_HEADER);
        }
        if let Some(cs) = charge_secs(ctx) {
            let bcc = bcc_parse(ctx);
            let ma = current_ma(ctx, &bcc).unwrap_or(0).abs();
            let mv = pack_mv(ctx, state).unwrap_or(0);
            let w = battery_power_w(ctx, state).unwrap_or(0.0);
            let temp = battery_temp(ctx).unwrap_or(0);
            let cap = capacity(ctx).unwrap_or(-1);
            let (proto, _) = crate::features::resolve_proto(ctx);
            let line = format!("{},{},{},{},{:.1},{},{},{}\n", cs, cap, ma, mv, w, temp, proto, st);
            if let Ok(mut fh) = std::fs::OpenOptions::new()
                .create(true).append(true).open(ctx.data.join("chglog.csv"))
            {
                use std::io::Write;
                let _ = fh.write_all(line.as_bytes());
            }
            trim_chglog(ctx);
        }
    } else {
        let n = crate::ctx::read1(&gap).and_then(|x| x.parse::<i64>().ok()).unwrap_or(0) + 1;
        let _ = fs::write(&gap, format!("{}\n", n));
        if n >= 5 {
            let _ = fs::remove_file(&f);
        }
    }
}

fn charge_start(ctx: &Ctx) -> Option<i64> {
    let s = crate::ctx::read1(&ctx.run.join("chg.start"))?;
    let mut it = s.split('|');
    let t0 = it.next()?.trim().parse::<i64>().ok()?;
    let boot = it.next().unwrap_or("").trim();
    /* 开机号缺失（早期格式）或与本次开机不一致：都属于残留会话，丢弃后重开，
     * 否则跨开机残留会让横轴秒数变成一个很大的值。 */
    if boot.is_empty() || boot != crate::ctx::boot_id() { return None; }
    Some(t0)
}

pub fn charge_secs(ctx: &Ctx) -> Option<i64> {
    Some((crate::ctx::now_epoch() - charge_start(ctx)?).max(0))
}

pub fn hist_json(ctx: &Ctx) -> String {
    let s = std::fs::read_to_string(ctx.data.join("chglog.csv")).unwrap_or_default();
    let rows: Vec<&str> = s.lines().skip(1).filter(|l| !l.trim().is_empty()).collect();
    let n = rows.len();
    let step = if n > 900 { (n + 899) / 900 } else { 1 };
    let mut out = String::from("{\"n\":");
    out.push_str(&n.to_string());
    out.push_str(",\"rows\":[");
    let mut first = true;
    let mut i = 0;
    while i < n {
        if i % step != 0 && i != n - 1 { i += 1; continue; }
        let f: Vec<&str> = rows[i].split(',').collect();
        if f.len() >= 6 {
            if !first { out.push(','); }
            first = false;
            out.push('[');
            out.push_str(f[0]); out.push(',');
            out.push_str(f[2]); out.push(',');
            out.push_str(f[3]); out.push(',');
            out.push_str(f[4]); out.push(',');
            out.push_str(f[5]); out.push(',');
            out.push_str(f[1]);
            out.push(']');
        }
        i += 1;
    }
    out.push_str("]}");
    out
}

pub fn power_json(ctx: &Ctx, state: &State) -> String {
    let st = battery_status(ctx);
    let cap = capacity(ctx);
    let temp_info = battery_temp_with_src(ctx);
    let temp = temp_info.as_ref().map(|(v, _)| *v);
    let temp_src = temp_info.map(|(_, s)| s).unwrap_or_default();
    let bcc = bcc_parse(ctx);
    let (mut c, mut mv, cells, cells_src, src);
    if bcc.ok {
        src = "bcc";
        let resolved = cells_resolve(ctx, state, bcc.v0, bcc.v1, None);
        cells = resolved.cells;
        cells_src = resolved.src;
        mv = Some(if cells == 2 {
            if (2500..=5000).contains(&bcc.v1) { bcc.v0 + bcc.v1 } else { bcc.v0 * 2 }
        } else { bcc.v0 });
        c = Some(bcc.ma.unwrap());
    } else {
        src = "ps";
        let mut vv = voltage_now(ctx);
        let resolved = cells_resolve(ctx, state, 0, 0, vv);
        cells = resolved.cells;
        cells_src = resolved.src;
        if let Some(v) = vv {
            if v < 6000 && cells == 2 {
                let mut pack = None;
                for p in [ctx.ps.join("bms/voltage_now"), ctx.ps.join("mtk-gauge/voltage_now")] {
                    if let Some(raw) = read1(&p) {
                        if let Ok(mut x) = raw.parse::<i64>() {
                            if x > 100000 { x /= 1000; }
                            if (6000..=9600).contains(&x) { pack = Some(x); break; }
                        }
                    }
                }
                vv = Some(pack.unwrap_or(v * 2));
            }
        }
        mv = vv;
        c = chg_current(ctx, &bcc).map(|x| x / 1000);
    }
    let mut ma: Option<i64> = None;
    let mut w: Option<f64> = None;
    let mut wr: Option<f64> = None;
    if let Some(mut cc) = c {
        if st.contains("Discharging") || st == "Not charging" {
            if cc > 0 { cc = -cc; }
        } else if st.contains("Charging") || st == "Full" {
            if cc < 0 { cc = -cc; }
        }
        let scale = state.get_int_clamped("power_scale", 100, 50, 200);
        cc = cc * scale / 100;
        let raw_c = cc;
        let code = if st.contains("Charging") || st == "Full" { 1 } else { 0 };
        let med = median(ctx, cc, code);
        ma = Some(med);
        if let Some(mvv) = mv {
            /* 充电为正、放电/未充电为负，UI 直接显示带符号瓦数。 */
            w = Some((med as f64) * (mvv as f64) / 1_000_000.0);
            wr = Some((raw_c as f64) * (mvv as f64) / 1_000_000.0);
        }
    }
    let (plat, _) = platform(ctx);
    let json_num = |o: Option<i64>| o.map(|v| v.to_string()).unwrap_or_else(|| "null".into());
    let wstr = w.map(|v| format!("{:.2}", v)).unwrap_or_else(|| "null".into());
    let wrstr = wr.map(|v| format!("{:.2}", v)).unwrap_or_else(|| "null".into());
    let st_clean = st.replace('"', "").replace('\\', "");
    format!(
        "{{\"ma\":{},\"mv\":{},\"w\":{},\"wr\":{},\"status\":\"{}\",\"cap\":{},\"temp\":{},\"temp_src\":\"{}\",\"cells\":{},\"cells_src\":\"{}\",\"src\":\"{}\",\"plat\":\"{}\",\"chg_s\":{}}}\n",
        json_num(ma), json_num(mv), wstr, wrstr, st_clean, json_num(cap), json_num(temp),
        temp_src.replace('"', "").replace('\\', ""), cells, cells_src, src, plat, json_num(charge_secs(ctx))
    )
}

pub fn real_battery_temp(ctx: &Ctx) -> Option<i64> {
    battery_temp(ctx)
}

pub fn current_ma(ctx: &Ctx, bcc: &Bcc) -> Option<i64> {
    chg_current(ctx, bcc).map(|v| v / 1000)
}

pub fn pack_mv(ctx: &Ctx, state: &State) -> Option<i64> {
    let bcc = bcc_parse(ctx);
    if bcc.ok {
        let c = cells_resolve(ctx, state, bcc.v0, bcc.v1, None);
        let mv = if c.cells == 2 {
            if (2500..=5000).contains(&bcc.v1) { bcc.v0 + bcc.v1 } else { bcc.v0 * 2 }
        } else { bcc.v0 };
        return Some(mv);
    }
    let mut v = voltage_now(ctx)?;
    let c = cells_resolve(ctx, state, 0, 0, Some(v));
    if v < 6000 && c.cells == 2 {
        for p in [ctx.ps.join("bms/voltage_now"), ctx.ps.join("mtk-gauge/voltage_now")] {
            if let Some(raw) = read1(&p) {
                if let Ok(mut x) = raw.parse::<i64>() {
                    if x > 100000 { x /= 1000; }
                    if (6000..=9600).contains(&x) { return Some(x); }
                }
            }
        }
        v *= 2;
    }
    Some(v)
}

pub fn cell_mv(ctx: &Ctx, state: &State) -> Option<i64> {
    let bcc = bcc_parse(ctx);
    let cells = cells_resolve(ctx, state, bcc.v0, bcc.v1, None).cells;
    let mv = pack_mv(ctx, state)?;
    Some(if cells == 2 { mv / 2 } else { mv })
}

pub fn battery_power_w(ctx: &Ctx, state: &State) -> Option<f64> {
    let bcc = bcc_parse(ctx);
    let ma = current_ma(ctx, &bcc)?.abs();
    let mv = pack_mv(ctx, state)?;
    Some(ma as f64 * mv as f64 / 1_000_000.0)
}

pub fn input_voltage_mv(ctx: &Ctx) -> Option<i64> {
    for p in [ctx.oplus_usb.join("voltage_now"), ctx.ps.join("usb/voltage_now")] {
        if let Some(v) = read1(&p) {
            if let Ok(mut x) = v.parse::<i64>() {
                if x > 100000 { x /= 1000; }
                if x >= 3000 { return Some(x); }
            }
        }
    }
    None
}

pub fn input_current_ua(ctx: &Ctx) -> Option<i64> {
    for p in [ctx.oplus_usb.join("current_now"), ctx.ps.join("usb/current_now")] {
        if let Some(v) = read1(&p) {
            if let Ok(mut x) = v.parse::<i64>() {
                if x.abs() > 100000 { return Some(x); }
                if x.abs() > 0 { x *= 1000; return Some(x); }
            }
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hist_json_parses_rows() {
        let _env = crate::ctx::TEST_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let root = std::env::temp_dir().join(format!("qc_hist_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let _ = std::fs::create_dir_all(&root);
        let old = std::env::var("SD_DATA").ok();
        unsafe { std::env::set_var("SD_DATA", &root); }
        let _ = std::fs::write(root.join("chglog.csv"),
            "sec,cap,ma,mv,w,temp,proto,status\n10,50,3000,8300,24.9,31,pps,Charging\n12,50,3100,8310,25.7,31,pps,Charging\n");
        let ctx = Ctx::new();
        let out = hist_json(&ctx);
        match old {
            Some(v) => unsafe { std::env::set_var("SD_DATA", v); },
            None => unsafe { std::env::remove_var("SD_DATA"); },
        }
        let _ = std::fs::remove_dir_all(&root);
        assert!(out.contains("\"n\":2"), "{}", out);
        assert!(out.contains("[10,3000,8300,24.9,31,50]"), "{}", out);
        assert!(out.contains("[12,3100,8310,25.7,31,50]"), "{}", out);
    }

    #[test]
    fn charge_start_rejects_other_boot() {
        let _env = crate::ctx::TEST_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let root = std::env::temp_dir().join(format!("qc_chgstart_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let _ = std::fs::create_dir_all(root.join("run"));
        let old = std::env::var("SD_DATA").ok();
        unsafe { std::env::set_var("SD_DATA", &root); }
        let ctx = Ctx::new();
        let _ = std::fs::create_dir_all(&ctx.run);
        let _ = std::fs::write(ctx.run.join("chg.start"), "1700000000|not-this-boot\n");
        let bad = charge_start(&ctx);
        let _ = std::fs::write(ctx.run.join("chg.start"), "1700000000\n");
        let legacy = charge_start(&ctx);
        let _ = std::fs::write(ctx.run.join("chg.start"),
            format!("1700000000|{}\n", crate::ctx::boot_id()));
        let good = charge_start(&ctx);
        match old {
            Some(v) => unsafe { std::env::set_var("SD_DATA", v); },
            None => unsafe { std::env::remove_var("SD_DATA"); },
        }
        let _ = std::fs::remove_dir_all(&root);
        assert!(bad.is_none(), "开机号不符应作废");
        assert!(legacy.is_none(), "缺少开机号的旧格式应作废");
        assert_eq!(good, Some(1700000000), "当前开机的会话应保留");
    }

    #[test]
    fn hist_json_downsamples_large_log() {
        let _env = crate::ctx::TEST_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let root = std::env::temp_dir().join(format!("qc_hist_ds_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let _ = std::fs::create_dir_all(&root);
        let old = std::env::var("SD_DATA").ok();
        unsafe { std::env::set_var("SD_DATA", &root); }
        let mut s = String::from("sec,cap,ma,mv,w,temp,proto,status\n");
        for i in 1..=3000 {
            s.push_str(&format!("{i},50,3000,8300,24.9,31,pps,Charging\n"));
        }
        let _ = std::fs::write(root.join("chglog.csv"), &s);
        let ctx = Ctx::new();
        let out = hist_json(&ctx);
        match old {
            Some(v) => unsafe { std::env::set_var("SD_DATA", v); },
            None => unsafe { std::env::remove_var("SD_DATA"); },
        }
        let _ = std::fs::remove_dir_all(&root);
        assert!(out.contains("\"n\":3000"), "{}", &out[..80.min(out.len())]);
        let points = out.matches('[').count();
        assert!(points <= 902, "应降采样到 900 点内，实际 {}", points);
        assert!(out.contains("[3000,3000,8300,24.9,31,50]"), "最后一点应保留");
    }
}
