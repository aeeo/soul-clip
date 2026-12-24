//! Windows GUI：Tauri 2 托盘 + 无边框浮窗面板。
//!
//! - 普通启动只常驻托盘；`--show` 或 `soulclip://` 会打开面板；
//! - 剪贴板监听线程每 350ms 比较系统序号；暂停、安全输入、排除应用与密码标记都不落盘；
//! - 面板读取与写入的是同一份 SQLite；CLI / MCP 不需要 GUI 在运行；
//! - 自动粘贴顺序：写回剪贴板 → 隐藏面板 → 120ms → 还原原前台窗口 → Ctrl+V。

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU32, Ordering};
use std::sync::Mutex;
use std::time::Duration;

use base64::engine::general_purpose::STANDARD as BASE64;
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tauri::menu::{Menu, MenuItem, PredefinedMenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{
    AppHandle, Emitter, Manager, PhysicalPosition, PhysicalSize, State, WebviewUrl, WebviewWindowBuilder,
    WindowEvent,
};
use tauri_plugin_global_shortcut::{GlobalShortcutExt, ShortcutState};

use crate::model::{ItemRow, Source, StatusReport, REPORT_VERSION};
use crate::store::{GuiLock, Store};
use crate::util::{is_app_excluded, now_secs};
use crate::win;

const PANEL_LABEL: &str = "panel";
const TRAY_ID: &str = "main";
const PANEL_WIDTH: f64 = 456.0;
const PANEL_HEIGHT: f64 = 624.0;

struct AppState {
    store: Store,
    _gui_lock: Mutex<Option<GuiLock>>,
    previous_window: AtomicI64,
    last_external_window: AtomicI64,
    ignore_sequence: AtomicU32,
    hotkey: Mutex<String>,
    hotkey_registered: AtomicBool,
    pending_focus: Mutex<Option<FocusRequest>>,
    last_paste_error: Mutex<Option<String>>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct FocusRequest {
    #[serde(skip_serializing_if = "Option::is_none")]
    query: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    select_id: Option<i64>,
    #[serde(default)]
    settings: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct UiCounts {
    all: usize,
    text: usize,
    rich: usize,
    image: usize,
    file: usize,
}

impl UiCounts {
    fn zero() -> Self {
        Self {
            all: 0,
            text: 0,
            rich: 0,
            image: 0,
            file: 0,
        }
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct UiItem {
    id: i64,
    kind: String,
    preview: String,
    source: Source,
    pinned: bool,
    created_at: String,
    updated_at: String,
    truncated: bool,
    byte_size: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    meta: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    thumb: Option<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct UiSnapshot {
    version: u32,
    items: Vec<UiItem>,
    total: usize,
    counts: UiCounts,
    status: StatusReport,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SnapshotArgs {
    query: Option<String>,
    kind: Option<String>,
    limit: Option<u32>,
    #[serde(default)]
    select_id: Option<i64>,
}

#[derive(Deserialize)]
struct IdArgs {
    id: i64,
}

#[derive(Deserialize)]
struct PinArgs {
    id: i64,
    pinned: bool,
}

#[derive(Deserialize)]
struct PasteArgs {
    id: i64,
    #[serde(default)]
    plain: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PauseArgs {
    minutes: Option<i64>,
    #[serde(default)]
    until_restart: bool,
}

#[derive(Deserialize)]
struct HotkeyArgs {
    hotkey: String,
}

#[derive(Deserialize)]
struct ExcludedArgs {
    apps: Vec<String>,
}

fn focus_default() -> FocusRequest {
    FocusRequest::default()
}

fn emit_changed(handle: &AppHandle) {
    let _ = handle.emit("history-changed", ());
}

fn status_of(state: &AppState) -> Result<StatusReport, String> {
    state.store.status(
        win::secure_input_active(),
        win::accessibility_granted(),
        state.hotkey_registered.load(Ordering::SeqCst),
    )
}

fn counts_of(store: &Store) -> Result<UiCounts, String> {
    let by_kind = store.insertion_counts()?;
    let get = |kind: &str| by_kind.get(kind).copied().unwrap_or(0);
    let text = get("text");
    let rtf = get("rtf");
    let html = get("html");
    let image = get("image");
    let file = get("file");
    Ok(UiCounts {
        all: text + rtf + html + image + file,
        text,
        rich: rtf + html,
        image,
        file,
    })
}

fn thumbnail_data_url(store: &Store, row: &ItemRow) -> Option<String> {
    if row.kind != "image" {
        return None;
    }
    let rel = row.thumb_path.as_deref()?;
    let bytes = std::fs::read(store.dir().join(rel)).ok()?;
    Some(format!("data:image/png;base64,{}", BASE64.encode(bytes)))
}

fn ui_item(store: &Store, row: &ItemRow) -> UiItem {
    let summary = row.summary();
    UiItem {
        id: summary.id,
        kind: summary.kind,
        preview: summary.preview,
        source: summary.source,
        pinned: summary.pinned,
        created_at: summary.created_at,
        updated_at: summary.updated_at,
        truncated: summary.truncated,
        byte_size: summary.byte_size,
        meta: summary.meta,
        thumb: thumbnail_data_url(store, row),
    }
}

#[tauri::command]
fn ui_snapshot(state: State<'_, AppState>, args: SnapshotArgs) -> Result<UiSnapshot, String> {
    let status = status_of(&state)?;
    if status.secure_input {
        return Ok(UiSnapshot {
            version: REPORT_VERSION,
            items: Vec::new(),
            total: 0,
            counts: UiCounts::zero(),
            status,
        });
    }
    let counts = counts_of(&state.store)?;
    let limit = args.limit.unwrap_or(120).clamp(1, 500) as usize;
    let (mut rows, total) = state
        .store
        .list(args.query.as_deref(), args.kind.as_deref(), limit, 0)?;
    // 「put --reveal / select」即使落在 120 条之外，也要让面板能选中它。
    if let Some(select_id) = args.select_id {
        if !rows.iter().any(|row| row.id == select_id) {
            if let Some(row) = state.store.get(select_id)? {
                rows.insert(0, row);
            }
        }
    }
    let items = rows.iter().map(|row| ui_item(&state.store, row)).collect();
    Ok(UiSnapshot {
        version: REPORT_VERSION,
        items,
        total,
        counts,
        status,
    })
}

#[tauri::command]
fn ui_take_focus(state: State<'_, AppState>) -> Result<Option<FocusRequest>, String> {
    Ok(state.pending_focus.lock().unwrap().take())
}

#[tauri::command]
fn ui_pin(state: State<'_, AppState>, args: PinArgs) -> Result<(), String> {
    state.store.set_pinned(args.id, args.pinned)?;
    Ok(())
}

#[tauri::command]
fn ui_delete(state: State<'_, AppState>, args: IdArgs) -> Result<bool, String> {
    state.store.delete(args.id)
}

#[tauri::command]
fn ui_clear(state: State<'_, AppState>) -> Result<crate::model::ClearReport, String> {
    state.store.clear()
}

#[tauri::command]
fn ui_pause(state: State<'_, AppState>, args: PauseArgs) -> Result<(), String> {
    if args.until_restart {
        state.store.pause_until_restart()?;
    } else {
        state.store.pause_for(args.minutes.unwrap_or(15))?;
    }
    Ok(())
}

#[tauri::command]
fn ui_resume(state: State<'_, AppState>) -> Result<(), String> {
    state.store.resume()?;
    Ok(())
}

#[tauri::command]
fn ui_set_excluded(state: State<'_, AppState>, args: ExcludedArgs) -> Result<Vec<String>, String> {
    state.store.set_excluded_apps(&args.apps)
}

#[tauri::command]
fn ui_set_hotkey(app: AppHandle, state: State<'_, AppState>, args: HotkeyArgs) -> Result<(), String> {
    let next = args.hotkey.trim().to_string();
    if next.is_empty() || next.len() > 64 {
        return Err("快捷键不能为空且不能超过 64 个字符".to_string());
    }
    let current = state.hotkey.lock().unwrap().clone();
    if next == current {
        return Ok(());
    }
    let was_registered = state.hotkey_registered.load(Ordering::SeqCst);
    let manager = app.global_shortcut();
    let _ = manager.unregister(current.as_str());
    match manager.register(next.as_str()) {
        Ok(()) => {
            *state.hotkey.lock().unwrap() = next.clone();
            state.hotkey_registered.store(true, Ordering::SeqCst);
            state.store.set_hotkey(&next)?;
            let _ = state.store.set_setting_string("hotkey_registered", "1");
            refresh_tray_tooltip(&app);
            Ok(())
        }
        Err(error) => {
            if was_registered {
                let _ = manager.register(current.as_str());
            }
            let _ = state.store.set_setting_string(
                "hotkey_registered",
                if was_registered { "1" } else { "0" },
            );
            Err(format!(
                "“{}”不可用或已被其他工具占用，已保留原快捷键（{error}）",
                next
            ))
        }
    }
}

fn paste_failed(handle: &AppHandle, message: &str, error: Option<String>) {
    if let Some(error) = error {
        if let Some(state) = handle.try_state::<AppState>() {
            *state.last_paste_error.lock().unwrap() = Some(error);
        }
    }
    let show_handle = handle.clone();
    let _ = handle.run_on_main_thread(move || {
        show_panel(&show_handle, focus_default());
    });
    let _ = handle.emit("paste-failed", message);
}

#[tauri::command]
fn ui_paste(app: AppHandle, state: State<'_, AppState>, args: PasteArgs) -> Result<(), String> {
    let row = state
        .store
        .get(args.id)?
        .ok_or_else(|| format!("条目 {} 不存在", args.id))?;
    {
        // 写入与登记忽略序号必须在同一把轮询锁内，否则轮询线程可能抓到
        // “已写入剪贴板、尚未记录 ignore_sequence”的中间状态。
        let _capture = win::lock_clipboard_capture();
        win::write_item(&row, args.plain, state.store.dir())?;
        let sequence = win::clipboard_sequence();
        state.ignore_sequence.store(sequence, Ordering::SeqCst);
    }
    let previous = state.previous_window.load(Ordering::SeqCst);
    if previous == 0 {
        let _ = app.emit(
            "paste-failed",
            "找不到打开面板前的前台窗口；内容已复制到剪贴板，请手动按 Ctrl+V",
        );
        return Ok(());
    }
    if let Some(window) = app.get_webview_window(PANEL_LABEL) {
        let _ = window.hide();
    }
    let handle = app.clone();
    std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(120));
        // 优先回到打开面板前的窗口；它已失效时，按需求退回到当前仍然存在的前台窗口。
        let target = if win::focus_window(Some(previous as isize)) {
            previous
        } else {
            win::foreground_window_if_external()
                .map(|hwnd| hwnd as i64)
                .unwrap_or(0)
        };
        if target == 0 {
            paste_failed(
                &handle,
                "找不到可粘贴的前台窗口；内容已复制到剪贴板，请手动按 Ctrl+V",
                None,
            );
            return;
        }
        std::thread::sleep(Duration::from_millis(70));
        // 这 70ms 内焦点可能已经变了；发 Ctrl+V 前必须复核目标仍是前台的外部窗口，
        // 否则会把内容粘到别的 app。失败时保留写回的剪贴板并提示手动粘贴。
        if !win::is_foreground_external(target as isize) {
            paste_failed(
                &handle,
                "目标窗口已不在前台，已取消自动粘贴；内容已复制到剪贴板，请手动按 Ctrl+V",
                Some("目标窗口已不在前台".to_string()),
            );
            return;
        }
        if let Err(error) = win::simulate_paste() {
            eprintln!("[soul-clip] {error}");
            paste_failed(
                &handle,
                "自动粘贴失败；内容已经复制到剪贴板，请手动按 Ctrl+V",
                Some(error),
            );
        }
    });
    Ok(())
}

#[tauri::command]
fn ui_hide(app: AppHandle) {
    hide_panel_restoring(&app);
}

/// 关闭面板时回到打开前的前台窗口；只在实际隐藏时还原，避免隐藏态抢焦点。
fn hide_panel_restoring(handle: &AppHandle) {
    let Some(window) = handle.get_webview_window(PANEL_LABEL) else {
        return;
    };
    let was_visible = window.is_visible().unwrap_or(false);
    let _ = window.hide();
    if !was_visible {
        return;
    }
    if let Some(state) = handle.try_state::<AppState>() {
        let previous = state.previous_window.load(Ordering::SeqCst);
        if previous != 0 {
            let _ = win::focus_window(Some(previous as isize));
        }
    }
}

fn position_panel(handle: &AppHandle, window: &tauri::WebviewWindow) {
    let (cursor_x, cursor_y) = win::cursor_position().unwrap_or((0, 0));
    let monitor = handle
        .monitor_from_point(cursor_x as f64, cursor_y as f64)
        .ok()
        .flatten()
        .or_else(|| window.primary_monitor().ok().flatten());
    let Some(monitor) = monitor else {
        return;
    };
    let work = monitor.work_area();
    let size = window
        .outer_size()
        .ok()
        .filter(|size| size.width > 0 && size.height > 0)
        .unwrap_or_else(|| PhysicalSize::new(PANEL_WIDTH as u32, PANEL_HEIGHT as u32));
    let x = work.position.x + ((work.size.width as i32 - size.width as i32) / 2).max(0);
    let y = work.position.y + ((work.size.height as i32 - size.height as i32) / 3).max(0);
    let _ = window.set_position(PhysicalPosition::new(x, y));
}

/// 显示面板并记下打开前的原前台窗口。已显示时只替换焦点请求，不覆盖原窗口。
fn show_panel(handle: &AppHandle, focus: FocusRequest) {
    let Some(window) = handle.get_webview_window(PANEL_LABEL) else {
        return;
    };
    let Some(state) = handle.try_state::<AppState>() else {
        return;
    };
    let visible = window.is_visible().unwrap_or(false);
    if !visible {
        // 不能用本进程自己的面板窗口当“打开前的窗口”，否则自动粘贴会发给自己。
        // 前台是本进程窗口时沿用最近一次外部窗口（与 macOS 的 lastExternalApp 一致）。
        let previous = match win::foreground_window_if_external() {
            Some(hwnd) => {
                let hwnd = hwnd as i64;
                state.last_external_window.store(hwnd, Ordering::SeqCst);
                hwnd
            }
            None => state.last_external_window.load(Ordering::SeqCst),
        };
        state.previous_window.store(previous, Ordering::SeqCst);
    }
    *state.pending_focus.lock().unwrap() = Some(focus);
    position_panel(handle, &window);
    let _ = window.show();
    let _ = window.set_focus();
    let _ = handle.emit("panel-shown", ());
}

fn toggle_panel(handle: &AppHandle) {
    if let Some(window) = handle.get_webview_window(PANEL_LABEL) {
        if window.is_visible().unwrap_or(false) {
            hide_panel_restoring(handle);
        } else {
            show_panel(handle, focus_default());
        }
    }
}

fn refresh_tray_tooltip(handle: &AppHandle) {
    let Some(state) = handle.try_state::<AppState>() else {
        return;
    };
    let Some(tray) = handle.tray_by_id(TRAY_ID) else {
        return;
    };
    let count = state.store.count().unwrap_or(0);
    let paused = state
        .store
        .pause_info()
        .map(|info| info.paused)
        .unwrap_or(false);
    let registered = state.hotkey_registered.load(Ordering::SeqCst);
    let mut parts = vec![format!("soul 粘贴板 · {count} 条")];
    if paused {
        parts.push("已暂停".to_string());
    }
    if !registered {
        parts.push("快捷键未注册".to_string());
    }
    let _ = tray.set_tooltip(Some(parts.join(" · ")));
}

fn handle_tray_menu(handle: &AppHandle, id: &str) {
    let Some(state) = handle.try_state::<AppState>() else {
        return;
    };
    match id {
        "open" => show_panel(handle, focus_default()),
        "settings" => show_panel(
            handle,
            FocusRequest {
                settings: true,
                ..Default::default()
            },
        ),
        "pause15" => {
            let _ = state.store.pause_for(15);
            emit_changed(handle);
            refresh_tray_tooltip(handle);
        }
        "pause60" => {
            let _ = state.store.pause_for(60);
            emit_changed(handle);
            refresh_tray_tooltip(handle);
        }
        "pauseRestart" => {
            let _ = state.store.pause_until_restart();
            emit_changed(handle);
            refresh_tray_tooltip(handle);
        }
        "resume" => {
            let _ = state.store.resume();
            emit_changed(handle);
            refresh_tray_tooltip(handle);
        }
        "clear" => {
            if !win::confirm(
                "清空未固定记录？",
                "固定项会保留；此操作无法撤销。",
            ) {
                return;
            }
            if let Ok(report) = state.store.clear() {
                let _ = handle.emit(
                    "toast",
                    format!("已清空 {} 条未固定记录；固定项保留", report.deleted),
                );
            }
            emit_changed(handle);
            refresh_tray_tooltip(handle);
        }
        "quit" => handle.exit(0),
        _ => {}
    }
}

fn setup_tray(handle: &AppHandle) -> tauri::Result<()> {
    let open = MenuItem::with_id(handle, "open", "打开面板", true, None::<&str>)?;
    let pause15 = MenuItem::with_id(handle, "pause15", "暂停 15 分钟", true, None::<&str>)?;
    let pause60 = MenuItem::with_id(handle, "pause60", "暂停 1 小时", true, None::<&str>)?;
    let pause_restart = MenuItem::with_id(
        handle,
        "pauseRestart",
        "暂停直到重启",
        true,
        None::<&str>,
    )?;
    let resume = MenuItem::with_id(handle, "resume", "恢复记录", true, None::<&str>)?;
    let clear = MenuItem::with_id(handle, "clear", "清空（保留固定）", true, None::<&str>)?;
    let settings = MenuItem::with_id(handle, "settings", "设置", true, None::<&str>)?;
    let quit = MenuItem::with_id(handle, "quit", "退出", true, None::<&str>)?;
    let separator = PredefinedMenuItem::separator(handle)?;
    let separator2 = PredefinedMenuItem::separator(handle)?;
    let menu = Menu::with_items(
        handle,
        &[
            &open,
            &pause15,
            &pause60,
            &pause_restart,
            &resume,
            &separator,
            &clear,
            &separator2,
            &settings,
            &quit,
        ],
    )?;
    let builder = TrayIconBuilder::with_id(TRAY_ID)
        .icon(tauri::include_image!("icons/icon.png"))
        .tooltip("soul 粘贴板")
        .menu(&menu)
        .show_menu_on_left_click(false)
        .on_menu_event(|app, event| handle_tray_menu(app, event.id().as_ref()))
        .on_tray_icon_event(|tray, event| {
            if let TrayIconEvent::Click {
                button: MouseButton::Left,
                button_state: MouseButtonState::Up,
                ..
            } = event
            {
                toggle_panel(tray.app_handle());
            }
        });
    builder.build(handle)?;
    Ok(())
}

fn spawn_monitor(handle: AppHandle) {
    std::thread::spawn(move || {
        let mut last_sequence = win::clipboard_sequence();
        loop {
            std::thread::sleep(Duration::from_millis(350));
            let Some(state) = handle.try_state::<AppState>() else {
                return;
            };

            match state.store.take_open_requests() {
                Ok(requests) => {
                    for request in requests {
                        let focus = FocusRequest {
                            query: request.query,
                            select_id: request.select_id,
                            settings: false,
                        };
                        let show_handle = handle.clone();
                        let _ = handle.run_on_main_thread(move || {
                            show_panel(&show_handle, focus);
                        });
                    }
                }
                Err(error) => eprintln!("[soul-clip] 读取打开请求失败：{error}"),
            }

            // 与 ui_paste 的“写入剪贴板 + 登记 ignore_sequence”共用同一把锁：
            // 轮询不会在登记完成前读到我们自己写回的富文本降级条目。
            let captured = {
                let _capture = win::lock_clipboard_capture();
                let sequence = win::clipboard_sequence();
                if sequence == last_sequence {
                    continue;
                }
                last_sequence = sequence;
                if state.ignore_sequence.load(Ordering::SeqCst) == sequence {
                    continue;
                }
                if win::secure_input_active() {
                    continue;
                }
                match state.store.pause_info() {
                    Ok(info) if info.paused => continue,
                    Err(error) => {
                        eprintln!("[soul-clip] 读取暂停状态失败：{error}");
                        continue;
                    }
                    Ok(_) => {}
                }
                let source = win::foreground_app();
                let excluded = state.store.excluded_apps().unwrap_or_default();
                if is_app_excluded(&source, &excluded) {
                    continue;
                }
                match win::read_clipboard() {
                    Ok(item) => item,
                    Err(error) => {
                        eprintln!("[soul-clip] 读取剪贴板失败：{error}");
                        None
                    }
                }
            };
            if let Some(item) = captured {
                match state.store.insert(item) {
                    Ok(_) => {
                        let _ = handle.emit("history-changed", ());
                        refresh_tray_tooltip(&handle);
                    }
                    Err(error) => eprintln!("[soul-clip] 写入记录失败：{error}"),
                }
            }
        }
    });
}

fn parse_start_args(args: &[String]) -> (bool, Option<String>) {
    let mut show = false;
    let mut query = None;
    for arg in args {
        if arg == "--show" {
            show = true;
            continue;
        }
        if arg.starts_with("soulclip:") {
            show = true;
            if let Ok(url) = url::Url::parse(arg) {
                query = url
                    .query_pairs()
                    .find(|(key, _)| key == "q")
                    .map(|(_, value)| value.into_owned());
            }
        }
    }
    (show, query)
}

/// 定位协议处理程序使用的主 GUI exe；若当前由 CLI 调用，取同目录的 soul-clip.exe。
fn gui_executable() -> Option<PathBuf> {
    if let Ok(value) = std::env::var("SOUL_CLIP_GUI") {
        let path = PathBuf::from(value);
        if path.exists() {
            return Some(path);
        }
    }
    let current = std::env::current_exe().ok()?;
    let dir = current.parent()?;
    let candidate = dir.join("soul-clip.exe");
    candidate.exists().then_some(candidate)
}

pub fn run(args: Vec<String>) {
    let store = match Store::open_default() {
        Ok(store) => store,
        Err(error) => {
            eprintln!("[soul-clip] {error}");
            return;
        }
    };
    let (show_requested, initial_query) = parse_start_args(&args);
    let lock = match store.try_gui_lock() {
        Ok(Some(lock)) => lock,
        Ok(None) => {
            // 已有 GUI：只入队一个打开请求，由正在运行的实例消费。
            let _ = store.enqueue_open(initial_query.as_deref(), None);
            return;
        }
        Err(error) => {
            eprintln!("[soul-clip] {error}");
            return;
        }
    };
    let _ = store.clear_until_restart_pause();
    if show_requested {
        let has_pending = store.has_pending_open().unwrap_or(false);
        if initial_query.is_some() || !has_pending {
            let _ = store.enqueue_open(initial_query.as_deref(), None);
        }
    }
    if let Some(exe) = gui_executable() {
        if let Err(error) = win::register_url_scheme(&exe) {
            eprintln!("[soul-clip] {error}");
        }
    }
    let initial_hotkey = store.hotkey().unwrap_or_else(|_| "ctrl+shift+v".to_string());

    let builder = tauri::Builder::default()
        .plugin(
            tauri_plugin_global_shortcut::Builder::new()
                .with_handler(|app, _shortcut, event| {
                    if event.state == ShortcutState::Pressed {
                        toggle_panel(app);
                    }
                })
                .build(),
        )
        .invoke_handler(tauri::generate_handler![
            ui_snapshot,
            ui_take_focus,
            ui_pin,
            ui_delete,
            ui_clear,
            ui_pause,
            ui_resume,
            ui_set_excluded,
            ui_set_hotkey,
            ui_paste,
            ui_hide
        ]);

    let app = match builder
        .setup(move |app| {
            let handle = app.handle().clone();
            let window = WebviewWindowBuilder::new(
                &handle,
                PANEL_LABEL,
                WebviewUrl::App("index.html".into()),
            )
            .title("soul 粘贴板")
            .inner_size(PANEL_WIDTH, PANEL_HEIGHT)
            .resizable(false)
            .maximizable(false)
            .minimizable(false)
            .decorations(false)
            .transparent(true)
            .always_on_top(true)
            .skip_taskbar(true)
            .visible(false)
            .shadow(false)
            .build()?;
            let close_handle = handle.clone();
            window.on_window_event(move |event| {
                if let WindowEvent::CloseRequested { api, .. } = event {
                    api.prevent_close();
                    hide_panel_restoring(&close_handle);
                }
            });

            let gui_lock = Mutex::new(Some(lock));
            let state = AppState {
                store,
                _gui_lock: gui_lock,
                previous_window: AtomicI64::new(0),
                last_external_window: AtomicI64::new(0),
                ignore_sequence: AtomicU32::new(0),
                hotkey: Mutex::new(initial_hotkey),
                hotkey_registered: AtomicBool::new(false),
                pending_focus: Mutex::new(None),
                last_paste_error: Mutex::new(None),
            };
            app.manage(state);

            setup_tray(&handle)?;
            let Some(state) = handle.try_state::<AppState>() else {
                return Ok(());
            };
            let hotkey = state.hotkey.lock().unwrap().clone();
            let registered = handle.global_shortcut().register(hotkey.as_str()).is_ok();
            if !registered {
                eprintln!("[soul-clip] 全局快捷键 {hotkey} 注册失败；可在设置中更换");
            }
            state.hotkey_registered.store(registered, Ordering::SeqCst);
            let _ = state.store.set_setting_string(
                "hotkey_registered",
                if registered { "1" } else { "0" },
            );
            refresh_tray_tooltip(&handle);
            spawn_monitor(handle.clone());
            Ok(())
        })
        .build(tauri::generate_context!())
    {
        Ok(app) => app,
        Err(error) => {
            eprintln!("[soul-clip] 启动 Tauri 失败：{error}");
            return;
        }
    };

    app.run(|_handle, _event| {});
}

// 保留给后续诊断/测试使用，避免 unused import 警告。
#[allow(dead_code)]
fn _now() -> i64 {
    now_secs()
}
