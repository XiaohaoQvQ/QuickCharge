mod action;
mod cfg;
mod ctx;
mod daemon;
mod diag;
mod features;
mod install;
mod log;
mod power;
mod replug;
mod state;
mod thermal;

use ctx::Ctx;

fn main() {
    std::panic::set_hook(Box::new(|info| {
        let s = info.to_string();
        if s.contains("Broken pipe") {
            std::process::exit(0);
        }
        eprintln!("{}", s);
    }));
    let args: Vec<String> = std::env::args().skip(1).collect();
    let cmd = args.first().map(|x| x.as_str()).unwrap_or("");
    let ctx = Ctx::new();
    let st = state::State::load(&ctx);
    log::set_level(st.get_int("log_level", 2) as i32);
    let rest = if args.len() > 1 { &args[1..] } else { &[][..] };
    let code = match cmd {
        "action" => action::run_action(&ctx, rest),
        "service" | "daemon" => { daemon::service(&ctx); 0 }
        "post-fs-data" | "postfs" => { daemon::post_fs_data(&ctx); 0 }
        "install" => { install::install(&ctx); 0 }
        "uninstall" => { install::uninstall(&ctx); 0 }
        "replug" => replug::cli(&ctx, rest),
        "version" | "--version" | "-V" => { println!("qcmon 3.3.74 (Rust)"); 0 }
        "" => { println!("{}", action::help()); 1 }
        _ => action::run_action(&ctx, &args),
    };
    std::process::exit(code);
}
