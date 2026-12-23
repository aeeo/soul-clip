// release 版是 GUI 子系统，不弹控制台；--show / --log-file 的说明见 app.rs。
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    #[cfg(windows)]
    soul_clip_core::app::run(args);
    #[cfg(not(windows))]
    {
        eprintln!("soul-clip 的桌面面板只支持 Windows 构建：{args:?}");
        std::process::exit(2);
    }
}
