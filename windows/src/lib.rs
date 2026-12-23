//! soul 粘贴板的 Windows 实现核心。
//!
//! 业务核心只写一份：Tauri 面板、CLI 与 MCP helper（通过 CLI）共用它和同一份 SQLite。
//! macOS 是独立的 Swift 实现；两端共享数据模型、SQLite schema、CLI JSON 与验收约定。

pub mod model;
pub mod store;
pub mod util;

#[cfg(windows)]
pub mod win;

pub mod cli;

#[cfg(all(windows, feature = "gui"))]
pub mod app;

/// 版本号的唯一事实源是 `macos/Sources/SoulClipCore/Version.swift`，构建脚本注入。
pub const VERSION: &str = env!("SOUL_CLIP_VERSION");

/// 与 macOS 一致的 bundle identifier。
pub const APP_ID: &str = "space.soul.soul-clip";

/// Windows 实现形态。
pub const SHAPE: &str = "tauri";
