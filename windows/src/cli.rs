//! `soul-clip-cli`：与 macOS CLI 相同的子命令、退出码与 JSON 形状。
//!
//! stdout 只输出 JSON / 人话；日志走 stderr。退出码：0 成功 / 2 参数错误 /
//! 3 数据层错误 / 4 条目不存在。

use std::io::Read;
use std::path::PathBuf;
use std::process::Command;

use serde::Serialize;
use serde_json::json;

use crate::model::{
    ClearReport, ErrorReport, GetReport, PutReport, REPORT_VERSION,
};
use crate::store::Store;
use crate::util::now_secs;

const EXIT_OK: i32 = 0;
const EXIT_USAGE: i32 = 2;
const EXIT_FAIL: i32 = 3;
const EXIT_NOT_FOUND: i32 = 4;

#[derive(Debug)]
struct CliError {
    code: i32,
    message: String,
}

impl CliError {
    fn usage(message: impl Into<String>) -> Self {
        Self {
            code: EXIT_USAGE,
            message: message.into(),
        }
    }

    fn fail(message: impl Into<String>) -> Self {
        Self {
            code: EXIT_FAIL,
            message: message.into(),
        }
    }

    fn not_found(message: impl Into<String>) -> Self {
        Self {
            code: EXIT_NOT_FOUND,
            message: message.into(),
        }
    }
}

fn print_json<T: Serialize>(value: &T) -> Result<(), String> {
    serde_json::to_string_pretty(value)
        .map(|text| println!("{text}"))
        .map_err(|error| format!("JSON 编码失败：{error}"))
}

fn emit_error(error: &CliError, json: bool) {
    if json {
        let report = ErrorReport::new(
            if error.code == EXIT_USAGE {
                "bad-request"
            } else if error.code == EXIT_NOT_FOUND {
                "not-found"
            } else {
                "failed"
            },
            &error.message,
        );
        let _ = print_json(&report);
    }
    eprintln!("[soul-clip-cli] {}", error.message);
}

fn usage() -> String {
    "用法：
  soul-clip-cli status [--json]
  soul-clip-cli list [--limit N] [--offset N] [--kind text|rich|rtf|html|image|file] [--json]
  soul-clip-cli search <query> [--limit N] [--kind ...] [--json]
  soul-clip-cli get <id> [--json]
  soul-clip-cli put (--text <text> | --text - | --stdin | --file <path>...) [--reveal] [--json]
  soul-clip-cli pin <id> [--json]
  soul-clip-cli unpin <id> [--json]
  soul-clip-cli delete <id> [--json]
  soul-clip-cli clear --yes [--json]
  soul-clip-cli pause [--for 15m|1h|2d] [--until-restart] [--json]
  soul-clip-cli resume [--json]
  soul-clip-cli open [--query <text>] [--json]
  soul-clip-cli --version

退出码：0 成功 / 2 参数错误 / 3 数据层错误 / 4 条目不存在
所有 --json 报告带 version=1；stdout 只输出 JSON 或人话，日志走 stderr。"
        .to_string()
}

fn parse_limit(value: &str) -> Result<usize, CliError> {
    value
        .parse::<usize>()
        .ok()
        .filter(|value| (1..=500).contains(value))
        .ok_or_else(|| CliError::usage(format!("--limit 需要 1–500 的整数：{value}")))
}

fn parse_offset(value: &str) -> Result<usize, CliError> {
    value
        .parse::<usize>()
        .map_err(|_| CliError::usage(format!("--offset 需要非负整数：{value}")))
}

fn parse_kind(value: &str) -> Result<String, CliError> {
    if matches!(value, "text" | "rich" | "rtf" | "html" | "image" | "file") {
        Ok(value.to_string())
    } else {
        Err(CliError::usage(format!(
            "--kind 只能是 text / rich / rtf / html / image / file：{value}"
        )))
    }
}

struct ListOptions {
    query: Option<String>,
    kind: Option<String>,
    limit: usize,
    offset: usize,
}

fn parse_list_options(args: &[String], search: bool) -> Result<ListOptions, CliError> {
    let mut query: Option<String> = None;
    let mut kind: Option<String> = None;
    let mut limit = if search { 100 } else { 500 };
    let mut offset = 0usize;
    let mut index = 0usize;
    while index < args.len() {
        match args[index].as_str() {
            "--limit" => {
                index += 1;
                limit = parse_limit(args.get(index).map(String::as_str).unwrap_or(""))?;
            }
            "--offset" => {
                index += 1;
                offset = parse_offset(args.get(index).map(String::as_str).unwrap_or(""))?;
            }
            "--kind" => {
                index += 1;
                let value = args.get(index).map(String::as_str).unwrap_or("");
                kind = Some(parse_kind(value)?);
            }
            other if other.starts_with("--") => {
                return Err(CliError::usage(format!("未知参数 {other}")));
            }
            other => {
                if query.is_none() {
                    query = Some(other.to_string());
                } else {
                    return Err(CliError::usage(format!("多余的参数 {other}")));
                }
            }
        }
        index += 1;
    }
    if search && query.is_none() {
        return Err(CliError::usage("search 需要一个查询词：soul-clip-cli search <query>"));
    }
    Ok(ListOptions {
        query,
        kind,
        limit,
        offset,
    })
}

fn human_list(report: &crate::model::ListReport) {
    if report.items.is_empty() {
        println!("没有记录");
        return;
    }
    for item in &report.items {
        let pin = if item.pinned { "★" } else { " " };
        let source = item
            .source
            .name
            .clone()
            .or_else(|| item.source.bundle.clone())
            .unwrap_or_else(|| "未知来源".to_string());
        let truncated = if item.truncated { " [截断]" } else { "" };
        println!(
            "{pin} {:>6}  {:<5}  {}{}  — {}  ({})",
            item.id, item.kind, item.preview, truncated, source, item.created_at
        );
    }
    if report.total > report.count {
        println!("（显示 {}/{} 条）", report.count, report.total);
    }
    if report.paused {
        println!("（记录已暂停）");
    }
}

fn human_item(item: &crate::model::ItemDetail) {
    println!("id: {}", item.summary.id);
    println!("kind: {}", item.summary.kind);
    println!("pinned: {}", item.summary.pinned);
    println!("createdAt: {}", item.summary.created_at);
    println!(
        "source: {}",
        item.summary
            .source
            .name
            .clone()
            .or_else(|| item.summary.source.bundle.clone())
            .unwrap_or_else(|| "未知".to_string())
    );
    println!("preview: {}", item.summary.preview);
    if item.summary.truncated {
        println!("truncated: true");
    }
    if let Some(text) = item.text.as_ref() {
        println!("---");
        println!("{text}");
    }
    if let Some(files) = item.files.as_ref() {
        println!("---");
        for file in files {
            println!("{file}");
        }
    }
    if let Some(path) = item.image_path.as_ref() {
        println!("image: {path}");
    }
}

fn parse_id(value: Option<&String>) -> Result<i64, CliError> {
    value
        .and_then(|text| text.parse::<i64>().ok())
        .ok_or_else(|| CliError::usage("需要一个条目 id"))
}

fn parse_duration_minutes(text: &str) -> Result<i64, CliError> {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return Err(CliError::usage("--for 需要时长，例如 15m / 1h / 2d"));
    }
    let (number, unit) = match trimmed.chars().last() {
        Some('s') | Some('S') => (&trimmed[..trimmed.len() - 1], "s"),
        Some('m') | Some('M') => (&trimmed[..trimmed.len() - 1], "m"),
        Some('h') | Some('H') => (&trimmed[..trimmed.len() - 1], "h"),
        Some('d') | Some('D') => (&trimmed[..trimmed.len() - 1], "d"),
        _ => (trimmed, "m"),
    };
    let value: i64 = number
        .parse()
        .map_err(|_| CliError::usage(format!("无法解析时长：{trimmed}")))?;
    if value <= 0 {
        return Err(CliError::usage("时长必须大于 0"));
    }
    let minutes = match unit {
        "s" => (value + 59) / 60,
        "m" => value,
        "h" => value * 60,
        "d" => value * 24 * 60,
        _ => unreachable!(),
    };
    if !(1..=7 * 24 * 60).contains(&minutes) {
        return Err(CliError::usage("暂停时长必须在 1 分钟到 7 天之间"));
    }
    Ok(minutes)
}

/// 找到打包/开发目录里的 GUI 可执行文件。
fn gui_executable() -> Option<PathBuf> {
    if let Ok(value) = std::env::var("SOUL_CLIP_GUI") {
        let path = PathBuf::from(value);
        if path.exists() {
            return Some(path);
        }
    }
    let current = std::env::current_exe().ok()?;
    let dir = current.parent()?;
    #[cfg(windows)]
    let candidate = dir.join("soul-clip.exe");
    #[cfg(not(windows))]
    let candidate = dir.join("soul-clip");
    candidate.exists().then_some(candidate)
}

/// 入队打开请求；没有运行中的 GUI 时拉起它。返回是否实际拉起了新进程。
fn enqueue_and_open(store: &Store, query: Option<&str>, select_id: Option<i64>) -> Result<bool, CliError> {
    store
        .enqueue_open(query, select_id)
        .map_err(CliError::fail)?;
    match store.try_gui_lock() {
        Ok(Some(lock)) => {
            drop(lock);
            let Some(gui) = gui_executable() else {
                return Err(CliError::fail(
                    "GUI 不在当前目录，请直接打开 soul 粘贴板或在图形界面里启动",
                ));
            };
            let mut command = Command::new(gui);
            command.arg("--show");
            #[cfg(windows)]
            {
                use std::os::windows::process::CommandExt;
                const DETACHED_PROCESS: u32 = 0x0000_0008;
                const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
                command.creation_flags(DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP);
            }
            command
                .spawn()
                .map_err(|error| CliError::fail(format!("启动 GUI 失败：{error}")))?;
            Ok(true)
        }
        Ok(None) => Ok(false),
        Err(error) => Err(CliError::fail(error)),
    }
}

fn command_status(store: &Store, json: bool) -> Result<i32, CliError> {
    let registered = store
        .setting_string("hotkey_registered")
        .ok()
        .flatten()
        .as_deref()
        == Some("1");
    let secure = {
        #[cfg(windows)]
        {
            crate::win::secure_input_active()
        }
        #[cfg(not(windows))]
        {
            false
        }
    };
    let accessibility = {
        #[cfg(windows)]
        {
            crate::win::accessibility_granted()
        }
        #[cfg(not(windows))]
        {
            true
        }
    };
    let status = store.status(secure, accessibility, registered).map_err(CliError::fail)?;
    if json {
        print_json(&status).map_err(CliError::fail)?;
    } else {
        println!(
            "soul 粘贴板 {} · {} 条 · {}",
            status.version_string,
            status.count,
            if status.paused { "已暂停" } else { "正在记录" }
        );
        println!("数据目录 {}", status.data_dir);
        println!("快捷键 {}（{}）", status.hotkey, if status.hotkey_registered { "已注册" } else { "未确认" });
        println!(
            "容量 {}/{} 条 · {:.1}/{:.1} MB",
            status.count,
            status.capacity_items,
            status.usage_bytes as f64 / 1_048_576.0,
            status.capacity_bytes as f64 / 1_048_576.0
        );
    }
    Ok(EXIT_OK)
}

fn command_list(store: &Store, args: &[String], search: bool, json: bool) -> Result<i32, CliError> {
    let options = parse_list_options(args, search)?;
    let report = store
        .list_report(options.query.as_deref(), options.kind.as_deref(), options.limit, options.offset)
        .map_err(CliError::fail)?;
    if json {
        print_json(&report).map_err(CliError::fail)?;
    } else {
        human_list(&report);
    }
    Ok(EXIT_OK)
}

fn command_get(store: &Store, args: &[String], json: bool) -> Result<i32, CliError> {
    let id = parse_id(args.first())?;
    let item = store
        .detail(id)
        .map_err(|_| CliError::not_found(format!("条目 {id} 不存在")))?;
    if json {
        print_json(&GetReport {
            version: REPORT_VERSION,
            item,
        })
        .map_err(CliError::fail)?;
    } else {
        human_item(&item);
    }
    Ok(EXIT_OK)
}

fn read_stdin() -> Result<String, CliError> {
    let mut buffer = String::new();
    std::io::stdin()
        .read_to_string(&mut buffer)
        .map_err(|error| CliError::fail(format!("读取 stdin 失败：{error}")))?;
    Ok(buffer)
}

fn command_put(store: &Store, args: &[String], json: bool) -> Result<i32, CliError> {
    let mut text: Option<String> = None;
    let mut stdin = false;
    let mut files: Vec<String> = Vec::new();
    let mut reveal = false;
    let mut index = 0usize;
    while index < args.len() {
        match args[index].as_str() {
            "--text" => {
                index += 1;
                let value = args
                    .get(index)
                    .ok_or_else(|| CliError::usage("--text 需要内容"))?;
                if value == "-" {
                    stdin = true;
                } else {
                    text = Some(value.clone());
                }
            }
            "--stdin" => stdin = true,
            "--file" => {
                index += 1;
                let value = args
                    .get(index)
                    .ok_or_else(|| CliError::usage("--file 需要路径"))?;
                files.push(value.clone());
            }
            "--reveal" => reveal = true,
            other => return Err(CliError::usage(format!("未知参数 {other}"))),
        }
        index += 1;
    }
    let modes = usize::from(text.is_some()) + usize::from(stdin) + usize::from(!files.is_empty());
    if modes != 1 {
        return Err(CliError::usage(
            "put 需要且只能给出一种内容：--text / --stdin / --file",
        ));
    }

    let (new_item, clipboard_text, normalized_files) = if files.is_empty() {
        let value = if stdin {
            read_stdin()?
        } else {
            text.unwrap_or_default()
        };
        if value.trim().is_empty() {
            return Err(CliError::usage("不能把空白文本写入剪贴板"));
        }
        let item = Store::new_text_item(&value, "soul 粘贴板 CLI");
        (item, Some(value), None)
    } else {
        let item = Store::new_file_item(&files, "soul 粘贴板 CLI").map_err(CliError::fail)?;
        let normalized = item.files.clone().unwrap_or_default();
        (item, None, Some(normalized))
    };

    #[cfg(windows)]
    {
        if let Some(value) = clipboard_text.as_ref() {
            crate::win::write_plain_text(value).map_err(CliError::fail)?;
        }
        if let Some(paths) = normalized_files.as_ref() {
            crate::win::write_file_list(paths).map_err(CliError::fail)?;
        }
    }

    let row = store.insert(new_item).map_err(CliError::fail)?;
    let detail = row.detail();
    if reveal {
        let _ = enqueue_and_open(store, None, Some(row.id))?;
    }
    if json {
        print_json(&PutReport {
            version: REPORT_VERSION,
            item: detail,
        })
        .map_err(CliError::fail)?;
    } else {
        println!("已写入剪贴板并存为条目 {}", row.id);
        if reveal {
            println!("已请求打开面板并选中该条");
        }
    }
    Ok(EXIT_OK)
}

fn command_pin(store: &Store, args: &[String], pinned: bool, json: bool) -> Result<i32, CliError> {
    let id = parse_id(args.first())?;
    let row = store
        .set_pinned(id, pinned)
        .map_err(|_| CliError::not_found(format!("条目 {id} 不存在")))?;
    if json {
        print_json(&GetReport {
            version: REPORT_VERSION,
            item: row.detail(),
        })
        .map_err(CliError::fail)?;
    } else {
        println!("{} 条目 {id}", if pinned { "已固定" } else { "已取消固定" });
    }
    Ok(EXIT_OK)
}

fn command_delete(store: &Store, args: &[String], json: bool) -> Result<i32, CliError> {
    let id = parse_id(args.first())?;
    let deleted = store.delete(id).map_err(CliError::fail)?;
    if !deleted {
        return Err(CliError::not_found(format!("条目 {id} 不存在")));
    }
    if json {
        print_json(&json!({ "version": REPORT_VERSION, "deleted": true, "id": id }))
            .map_err(CliError::fail)?;
    } else {
        println!("已删除条目 {id}");
    }
    Ok(EXIT_OK)
}

fn command_clear(store: &Store, args: &[String], json: bool) -> Result<i32, CliError> {
    if !args.iter().any(|arg| arg == "--yes") {
        return Err(CliError::usage("clear 会删除全部未固定记录；加 --yes 确认"));
    }
    let report: ClearReport = store.clear().map_err(CliError::fail)?;
    if json {
        print_json(&report).map_err(CliError::fail)?;
    } else {
        println!("已删除 {} 条未固定记录；固定项保留", report.deleted);
    }
    Ok(EXIT_OK)
}

fn pause_report(info: &crate::model::PauseInfo) -> serde_json::Value {
    json!({
        "version": REPORT_VERSION,
        "paused": info.paused,
        "pausedUntil": info.paused_until,
        "untilRestart": info.until_restart,
    })
}

fn command_pause(store: &Store, args: &[String], json: bool) -> Result<i32, CliError> {
    let mut until_restart = false;
    let mut minutes: Option<i64> = None;
    let mut index = 0usize;
    while index < args.len() {
        match args[index].as_str() {
            "--until-restart" => until_restart = true,
            "--for" => {
                index += 1;
                let value = args
                    .get(index)
                    .ok_or_else(|| CliError::usage("--for 需要时长"))?;
                minutes = Some(parse_duration_minutes(value)?);
            }
            other => return Err(CliError::usage(format!("未知参数 {other}"))),
        }
        index += 1;
    }
    if until_restart && minutes.is_some() {
        return Err(CliError::usage("--for 与 --until-restart 只能选一个"));
    }
    let info = if until_restart {
        store.pause_until_restart().map_err(CliError::fail)?
    } else {
        store.pause_for(minutes.unwrap_or(15)).map_err(CliError::fail)?
    };
    if json {
        print_json(&pause_report(&info)).map_err(CliError::fail)?;
    } else if info.until_restart {
        println!("已暂停记录，直到 GUI 重启");
    } else {
        println!("已暂停记录 {} 分钟", minutes.unwrap_or(15));
    }
    Ok(EXIT_OK)
}

fn command_resume(store: &Store, json: bool) -> Result<i32, CliError> {
    let info = store.resume().map_err(CliError::fail)?;
    if json {
        print_json(&pause_report(&info)).map_err(CliError::fail)?;
    } else {
        println!("已恢复记录");
    }
    Ok(EXIT_OK)
}

fn command_open(store: &Store, args: &[String], json: bool) -> Result<i32, CliError> {
    let mut query: Option<String> = None;
    let mut index = 0usize;
    while index < args.len() {
        if args[index] == "--query" {
            index += 1;
            let value = args
                .get(index)
                .ok_or_else(|| CliError::usage("--query 需要内容"))?;
            query = Some(value.clone());
        } else {
            return Err(CliError::usage(format!("未知参数 {}", args[index])));
        }
        index += 1;
    }
    let launched = enqueue_and_open(store, query.as_deref(), None)?;
    if json {
        print_json(&json!({
            "version": REPORT_VERSION,
            "opened": true,
            "queued": true,
            "launched": launched,
        }))
        .map_err(CliError::fail)?;
    } else if launched {
        println!("已启动 soul 粘贴板并请求打开面板");
    } else {
        println!("已请求当前面板打开");
    }
    Ok(EXIT_OK)
}

fn dispatch(args: &[String], store: &Store, json: bool) -> Result<i32, CliError> {
    let command = args.first().map(String::as_str).unwrap_or("");
    let rest = &args[1..];
    match command {
        "status" => command_status(store, json),
        "list" => command_list(store, rest, false, json),
        "search" => command_list(store, rest, true, json),
        "get" => command_get(store, rest, json),
        "put" => command_put(store, rest, json),
        "pin" => command_pin(store, rest, true, json),
        "unpin" => command_pin(store, rest, false, json),
        "delete" => command_delete(store, rest, json),
        "clear" => command_clear(store, rest, json),
        "pause" => command_pause(store, rest, json),
        "resume" => command_resume(store, json),
        "open" => command_open(store, rest, json),
        other => Err(CliError::usage(format!(
            "未知子命令 {other}；用 --help 看用法"
        ))),
    }
}

pub fn run(raw_args: Vec<String>) -> i32 {
    let json = raw_args.iter().any(|arg| arg == "--json");
    let args: Vec<String> = raw_args
        .into_iter()
        .filter(|arg| arg != "--json")
        .collect();
    let result = (|| -> Result<i32, CliError> {
        match args.first().map(String::as_str) {
            None => {
                eprintln!("{}", usage());
                Ok(EXIT_USAGE)
            }
            Some("--help") | Some("-h") | Some("help") => {
                println!("{}", usage());
                Ok(EXIT_OK)
            }
            Some("--version") | Some("-V") => {
                println!("{}", crate::VERSION);
                Ok(EXIT_OK)
            }
            Some(_) => {
                let store = Store::open_default().map_err(CliError::fail)?;
                dispatch(&args, &store, json)
            }
        }
    })();
    match result {
        Ok(code) => code,
        Err(error) => {
            emit_error(&error, json);
            error.code
        }
    }
}

// 保留时间函数给后续状态字段使用，避免 util 在测试外被误删。
#[allow(dead_code)]
fn _now() -> i64 {
    now_secs()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn durations_are_minutes() {
        assert_eq!(parse_duration_minutes("15m").unwrap(), 15);
        assert_eq!(parse_duration_minutes("1h").unwrap(), 60);
        assert_eq!(parse_duration_minutes("2d").unwrap(), 2880);
        assert_eq!(parse_duration_minutes("30s").unwrap(), 1);
        assert!(parse_duration_minutes("0m").is_err());
        assert!(parse_duration_minutes("999d").is_err());
    }

    #[test]
    fn list_options_parse_kind_and_limit() {
        let args = vec![
            "needle".to_string(),
            "--kind".to_string(),
            "rich".to_string(),
            "--limit".to_string(),
            "20".to_string(),
        ];
        let options = parse_list_options(&args, true).unwrap();
        assert_eq!(options.query.as_deref(), Some("needle"));
        assert_eq!(options.kind.as_deref(), Some("rich"));
        assert_eq!(options.limit, 20);
        assert!(parse_list_options(&[], true).is_err());
        assert!(parse_list_options(&["x".to_string()], false).is_ok());
    }
}
