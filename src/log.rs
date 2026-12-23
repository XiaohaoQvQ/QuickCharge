use crate::ctx::{append_line, now_epoch, timestamp, Ctx};
use std::fs;
use std::sync::atomic::{AtomicI32, Ordering};

static LEVEL: AtomicI32 = AtomicI32::new(2);

pub fn set_level(v: i32) {
    LEVEL.store(v.clamp(0, 4), Ordering::Relaxed);
}

pub fn level() -> i32 {
    LEVEL.load(Ordering::Relaxed)
}

fn need_for(lv: char) -> i32 {
    match lv {
        'E' => 0,
        'W' => 1,
        'S' => 2,
        'D' => 3,
        _ => 1,
    }
}

pub fn emit(ctx: &Ctx, lv: char, tag: &str, msg: &str) {
    let cur = level();
    if cur < 1 || cur < need_for(lv) {
        return;
    }
    if ctx.verbose {
        eprintln!("{}", msg);
    }
    if let Ok(m) = fs::metadata(&ctx.log_file) {
        if m.len() > 512 * 1024 {
            let _ = fs::rename(&ctx.log_file, &ctx.old_log);
        }
    }
    let plv = if lv == 'S' { 'I' } else { lv };
    let line = format!("{} {} [{}] {}", timestamp(now_epoch()), plv, tag, msg);
    append_line(&ctx.log_file, &line);
}

pub fn info(ctx: &Ctx, tag: &str, msg: &str) { emit(ctx, 'I', tag, msg); }
pub fn warn(ctx: &Ctx, tag: &str, msg: &str) { emit(ctx, 'W', tag, msg); }
pub fn err(ctx: &Ctx, tag: &str, msg: &str) { emit(ctx, 'E', tag, msg); }
pub fn dbg(ctx: &Ctx, tag: &str, msg: &str) { emit(ctx, 'D', tag, msg); }
pub fn session(ctx: &Ctx, tag: &str, extra: &str) {
    if level() <= 0 { return; }
    let mut m = format!("======== {} | {} | pid={} ========", crate::ctx::now_ts_short(), tag, std::process::id());
    if !extra.is_empty() {
        m.push_str("\n  ");
        m.push_str(extra);
    }
    emit(ctx, 'I', "session", &m);
}

pub fn debug(ctx: &Ctx, tag: &str, msg: &str) { dbg(ctx, tag, msg); }
