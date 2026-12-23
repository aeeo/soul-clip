//! 与 macOS 共用的数据模型、JSON 形状与版本常量。

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::util::iso_time;

/// 所有机器可读报告共用的协议版本；字段只增不改。
pub const REPORT_VERSION: u32 = 1;
/// 单条文本上限 1 MiB；超出截断并标记 truncated。
pub const MAX_TEXT_BYTES: usize = 1024 * 1024;
/// 默认保留条数与总字节上限。
pub const DEFAULT_CAPACITY_ITEMS: i64 = 500;
pub const DEFAULT_CAPACITY_BYTES: i64 = 200 * 1024 * 1024;
pub const DEFAULT_HOTKEY_WINDOWS: &str = "ctrl+shift+v";
pub const DEFAULT_HOTKEY_MACOS: &str = "cmd+shift+v";

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct Source {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bundle: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub icon: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ItemSummary {
    pub id: i64,
    pub kind: String,
    pub preview: String,
    pub source: Source,
    pub pinned: bool,
    pub created_at: String,
    pub updated_at: String,
    pub truncated: bool,
    pub byte_size: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub meta: Option<Value>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ItemDetail {
    #[serde(flatten)]
    pub summary: ItemSummary,
    pub hash: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub plain_text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub files: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub image_path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub thumbnail_path: Option<String>,
}

/// SQLite 中的完整行；GUI、CLI 与 MCP 都从这同一份模型派生输出。
#[derive(Clone, Debug, Default)]
pub struct ItemRow {
    pub id: i64,
    pub kind: String,
    pub text: Option<String>,
    pub plain_text: Option<String>,
    pub preview: String,
    pub hash: String,
    pub blob_path: Option<String>,
    pub thumb_path: Option<String>,
    pub source_bundle: Option<String>,
    pub source_name: Option<String>,
    pub source_icon: Option<String>,
    pub meta: Option<Value>,
    pub pinned: bool,
    pub truncated: bool,
    pub byte_size: u64,
    pub created_at: i64,
    pub updated_at: i64,
}

impl ItemRow {
    pub fn source(&self) -> Source {
        Source {
            bundle: self.source_bundle.clone(),
            name: self.source_name.clone(),
            icon: self.source_icon.clone(),
        }
    }

    pub fn summary(&self) -> ItemSummary {
        ItemSummary {
            id: self.id,
            kind: self.kind.clone(),
            preview: self.preview.clone(),
            source: self.source(),
            pinned: self.pinned,
            created_at: iso_time(self.created_at),
            updated_at: iso_time(self.updated_at),
            truncated: self.truncated,
            byte_size: self.byte_size,
            meta: self.meta.clone(),
        }
    }

    pub fn files(&self) -> Option<Vec<String>> {
        if self.kind != "file" {
            return None;
        }
        self.text
            .as_deref()
            .and_then(|text| serde_json::from_str::<Vec<String>>(text).ok())
    }

    pub fn detail(&self) -> ItemDetail {
        ItemDetail {
            summary: self.summary(),
            hash: self.hash.clone(),
            text: self.text.clone(),
            plain_text: self.plain_text.clone(),
            files: self.files(),
            image_path: self.blob_path.clone(),
            thumbnail_path: self.thumb_path.clone(),
        }
    }
}

/// 写入存储的新条目：平台层只负责采集与规范化，落盘规则由 `Store` 统一执行。
#[derive(Clone, Debug)]
pub struct NewItem {
    pub kind: String,
    pub text: Option<String>,
    pub plain_text: Option<String>,
    pub preview: String,
    pub hash: String,
    pub image_png: Option<Vec<u8>>,
    pub files: Option<Vec<String>>,
    pub meta: Option<Value>,
    pub byte_size: u64,
    pub truncated: bool,
    pub source_bundle: Option<String>,
    pub source_name: Option<String>,
    pub source_icon: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct PauseInfo {
    pub paused: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub paused_until: Option<i64>,
    pub until_restart: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ListReport {
    pub version: u32,
    pub count: usize,
    pub total: usize,
    pub paused: bool,
    pub items: Vec<ItemSummary>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GetReport {
    pub version: u32,
    pub item: ItemDetail,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PutReport {
    pub version: u32,
    pub item: ItemDetail,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClearReport {
    pub version: u32,
    pub deleted: usize,
    pub kept_pinned: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StatusReport {
    pub version: u32,
    pub app: String,
    pub id: String,
    pub platform: String,
    pub version_string: String,
    pub data_dir: String,
    pub count: usize,
    pub paused: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub paused_until: Option<i64>,
    pub until_restart: bool,
    pub secure_input: bool,
    pub accessibility: bool,
    pub hotkey: String,
    pub hotkey_registered: bool,
    pub capacity_items: i64,
    pub capacity_bytes: i64,
    pub usage_bytes: u64,
    pub excluded_apps: Vec<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ErrorReport {
    pub version: u32,
    pub error: ErrorDetail,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ErrorDetail {
    pub code: String,
    pub reason: String,
}

impl ErrorReport {
    pub fn new(code: &str, reason: impl Into<String>) -> Self {
        Self {
            version: REPORT_VERSION,
            error: ErrorDetail {
                code: code.to_string(),
                reason: reason.into(),
            },
        }
    }
}

pub fn list_report(items: Vec<ItemRow>, total: usize, paused: bool) -> ListReport {
    ListReport {
        version: REPORT_VERSION,
        count: items.len(),
        total,
        paused,
        items: items.iter().map(ItemRow::summary).collect(),
    }
}
