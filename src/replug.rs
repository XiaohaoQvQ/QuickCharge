use crate::ctx::{boot_id, prop, read1, read_int, read_trim, uptime_secs, write1, Ctx};
use crate::features;
use crate::log;
use crate::power;
use crate::state::State;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::thread;
use std::time::Duration;

fn base() -> PathBuf {
    PathBuf::from(std::env::var("SD_OPLUS_BASE").unwrap_or_else(|_| "/sys/class/oplus_chg".into()))
}

fn run_dir() -> PathBuf {
    PathBuf::from(std::env::var("SD_REPLUG_DIR").unwrap_or_else(|_| "/data/adb/quickcharge-replug".into()))
}

fn node() -> PathBuf { base().join("battery/mmi_charging_enable") }

fn get(p: &Path) -> String { read1(p).unwrap_or_default() }

fn writable(p: &Path) -> bool {
    fs::metadata(p).map(|m| (m.permissions().mode() & 0o200) != 0).unwrap_or(false)
}

fn check(ctx: &Ctx) -> Result<(), String> {
    if run_dir().join("disabled").exists() { return Err("自动伪拔插已关闭".into()); }
    let model = prop("ro.product.model");
    if model.is_empty() || model == "unknown" || model == "PKB110" { return Err("机型未确认或已知不兼容".into()); }
    if model != "RMX5200" {
        let b = base();
        let mut proto = get(&b.join("usb/real_type"));
        if proto.is_empty() || proto.eq_ignore_ascii_case("unknown") { proto = get(&ctx.ps.join("usb/real_type")); }
        if proto.is_empty() || proto.eq_ignore_ascii_case("unknown") { proto = get(&b.join("usb/type")); }
        if proto.is_empty() || proto.eq_ignore_ascii_case("unknown") { proto = get(&ctx.ps.join("usb/type")); }
        if proto != "UFCS" && proto != "USB_UFCS" { return Err("未确认 UFCS 协议".into()); }
        if get(&b.join("usb/voocchg_ing")) != "0" { return Err("无法排除 VOOC".into()); }
    }
    if ctx.moddir.join("auto_replug.off").exists() { return Err("已关闭自动请求".into()); }
    if Path::new("/data/adb/modules/cvchg").exists() { return Err("存在其他充电控制器".into()); }
    if Path::new("/data/adb/modules/AAaTempSpoof/pid/旁路").exists() { return Err("其他模块正在旁路".into()); }
    let n = node();
    if get(&n) != "1" || !writable(&n) { return Err("开关不可用或已停充".into()); }
    if get(&ctx.ps.join("usb/online")) != "1" || power::battery_status(ctx) != "Charging" { return Err("未在有线充电".into()); }
    if get(&ctx.ps.join("battery/health")) != "Good" { return Err("健康状态未确认".into()); }
    let b = base();
    let plc = b.join("common/plc");
    if !plc.exists() { return Err("未找到旁路节点".into()); }
    let pv = get(&plc);
    match pv.as_str() {
        "0" => {}
        "status=2" => if model != "RMX5200" { return Err("旁路状态未确认".into()); },
        "status=3" => return Err("旁路已开启".into()),
        _ => return Err("旁路状态未确认".into()),
    }
    if get(&b.join("battery/cool_down")) != "0" { return Err("驱动限流或未知".into()); }
    if get(&b.join("usb/charge_type")) != "15" { return Err("协议编号不支持".into()); }
    let t = get(&ctx.ps.join("battery/temp")).parse::<i64>().unwrap_or(0);
    if !(150..=350).contains(&t) { return Err("温度不在测试区间".into()); }
    let soc = power::capacity(ctx).unwrap_or(-1);
    if !(15..=60).contains(&soc) { return Err("电量不在测试区间".into()); }
    let v = get(&ctx.ps.join("battery/voltage_now")).parse::<i64>().unwrap_or(0);
    if !(3_300_000..=4_250_000).contains(&v) { return Err("电压不在测试区间".into()); }
    Ok(())
}

fn note(ctx: &Ctx, boot: &str, msg: &str) {
    let b = base();
    let line = format!("{} {} plc={} type={} soc={} vusb={} ibat={}\n", crate::ctx::now_ts_short(), msg,
        get(&b.join("common/plc")), get(&b.join("usb/charge_type")),
        power::capacity(ctx).map(|x| x.to_string()).unwrap_or_default(),
        get(&ctx.ps.join("usb/voltage_now")), get(&ctx.ps.join("battery/current_now")));
    let f = run_dir().join(boot).join("events");
    if let Ok(mut fh) = fs::OpenOptions::new().create(true).append(true).open(f) {
        use std::io::Write;
        let _ = fh.write_all(line.as_bytes());
    }
}

pub fn status_line() -> String {
    let r = run_dir();
    let legacy = PathBuf::from("/data/adb/modules/quickcharge/auto_replug.off");
    if r.join("disabled").exists() || legacy.exists() { return "QC_AUTO_OFF".into(); }
    if r.join(boot_id()).is_dir() { return "QC_AUTO_USED".into(); }
    "QC_AUTO_ON".into()
}

pub fn cli(ctx: &Ctx, args: &[String]) -> i32 {
    let cmd = args.first().map(|x| x.as_str()).unwrap_or("status");
    let r = run_dir();
    let _ = fs::create_dir_all(&r);
    match cmd {
        "status" | "enable" | "disable" => {
            if cmd == "disable" { let _ = fs::write(r.join("disabled"), ""); }
            if cmd == "enable" { let _ = fs::remove_file(r.join("disabled")); let _ = fs::remove_file(ctx.moddir.join("auto_replug.off")); }
            println!("{}", status_line());
            0
        }
        "check" | "doctor" => {
            match check(ctx) {
                Ok(()) => println!("伪拔插条件满足"),
                Err(e) => println!("伪拔插条件不满足：{}", e),
            }
            0
        }
        "auto-ufcs" => {
            if let Err(e) = check(ctx) { println!("跳过：{}", e); return 1; }
            let boot = boot_id();
            if boot.is_empty() { println!("跳过：读不到 boot_id"); return 1; }
            if Path::new("/data/adb/modules/AAaTempSpoof/pid/旁路").exists() { println!("跳过：检测到其他模块旁路标志"); return 1; }
            if fs::create_dir(r.join(&boot)).is_err() { println!("跳过：本次开机已有请求"); return 1; }
            if let Err(e) = check(ctx) { let _ = fs::remove_dir_all(r.join(&boot)); println!("跳过：{}", e); return 1; }
            let n = node();
            let mut st = State::load(ctx);
            if ctx.run.join("ufcs.lease").exists() {
                features::uf_release(ctx, &mut st, "伪拔插前交还票值");
            }
            let _ = fs::remove_file(ctx.run.join("ufcs.hold"));
            let _ = fs::remove_file(ctx.run.join("ufcs.soft"));
            let _ = fs::remove_file(ctx.run.join("ufcs.cool"));
            let before_p = power::battery_power_w(ctx, &st).unwrap_or(0.0);
            let before_type = get(&base().join("usb/charge_type"));
            note(ctx, &boot, "before");
            if !write1(&n, "0") { println!("暂停未确认"); return 1; }
            let mut saw_reset = false;
            thread::sleep(Duration::from_millis(1200));
            for _ in 0..8 {
                if get(&ctx.ps.join("usb/online")) != "1" || get(&base().join("usb/charge_type")) != "15" {
                    saw_reset = true;
                }
                thread::sleep(Duration::from_millis(250));
            }
            if !write1(&n, "1") || get(&n) != "1" {
                println!("恢复未确认，请断开充电器并重启检查");
                return 2;
            }
            let mut after_p = 0.0;
            let mut after_type = String::new();
            let mut restored = false;
            for _ in 0..20 {
                after_p = power::battery_power_w(ctx, &st).unwrap_or(0.0);
                after_type = get(&base().join("usb/charge_type"));
                let online = get(&ctx.ps.join("usb/online")) == "1";
                let charging = power::battery_status(ctx) == "Charging";
                if online && charging && after_type == "15" { restored = true; break; }
                thread::sleep(Duration::from_millis(500));
            }
            note(ctx, &boot, "restored");
            if restored {
                log::info(ctx, "charge", &format!(
                    "伪拔插完成：{:.1}W/type {} -> {:.1}W/type {}；开关已恢复，协议 {}；{}",
                    before_p, before_type, after_p, after_type,
                    if saw_reset { "已观察到重置" } else { "未观察到 charge_type 重置" },
                    if saw_reset { "重协商已验证" } else { "仅充电开关已恢复，未证明重协商" }
                ));
                println!("伪拔插完成：{:.1}W -> {:.1}W；开关已恢复；{}", before_p, after_p,
                    if saw_reset { "重协商已验证" } else { "未观察到协议重置" });
                0
            } else {
                log::warn(ctx, "charge", &format!("伪拔插后协议未恢复：type={} online={} status={}", after_type,
                    get(&ctx.ps.join("usb/online")), power::battery_status(ctx)));
                println!("伪拔插后协议未恢复，请检查充电器/线缆");
                2
            }
        }
        _ => { println!("用法: replug <status|enable|disable|check|auto-ufcs>"); 1 }
    }
}

pub fn maybe_auto(ctx: &Ctx, state: &State, charging: bool) {
    if !charging { return; }
    if state.get_or("ufcs_auto", "1") != "1" { return; }
    if run_dir().join("disabled").exists() || ctx.moddir.join("auto_replug.off").exists() { return; }
    let boot = boot_id();
    if boot.is_empty() || run_dir().join(&boot).exists() || ctx.run.join("replug.done").exists() { return; }
    if ctx.run.join("ovp.hold").exists() || ctx.run.join("cool.wait").exists() || ctx.run.join("cool.bad").exists() { return; }
    if state.get_or("temp_mode", "static") == "off" { return; }
    let bt = power::battery_temp(ctx).unwrap_or(0);
    if !(15..=35).contains(&bt) { return; }
    let soc = power::capacity(ctx).unwrap_or(0);
    if !(15..=60).contains(&soc) { return; }
    let pwr = power::battery_power_w(ctx, state).unwrap_or(99.0);
    if pwr >= 12.0 { return; }
    let (proto, _) = crate::features::resolve_proto(ctx);
    if proto != "ufcs" { return; }
    if get(&base().join("battery/cool_down")) != "0" { return; }
    let plc = get(&base().join("common/plc"));
    if plc != "0" && plc != "status=2" { return; }
    if get(&base().join("usb/charge_type")) != "15" { return; }
    let _ = fs::write(ctx.run.join("replug.done"), "");
    match check(ctx) {
        Ok(()) => {
            log::info(ctx, "charge", &format!("低功率 {}W，触发一次 UFCS 重协商请求", pwr));
            let args = vec!["auto-ufcs".to_string()];
            let _ = cli(ctx, &args);
        }
        Err(e) => log::debug(ctx, "charge", &format!("自动重插条件不满足：{}", e)),
    }
    let _ = uptime_secs();
}
