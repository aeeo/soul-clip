//! 纯函数：时间、哈希、预览、文件元数据与 HTML/RTF 文本提取。
//! macOS 侧按同一规则实现，只有本文件与测试覆盖这些转换。

use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::json;
use sha2::{Digest, Sha256};
use time::format_description::well_known::Rfc3339;
use time::OffsetDateTime;

use crate::model::MAX_TEXT_BYTES;
use crate::model::Source;

pub fn now_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

pub fn iso_time(seconds: i64) -> String {
    OffsetDateTime::from_unix_timestamp(seconds)
        .ok()
        .and_then(|dt| dt.format(&Rfc3339).ok())
        .unwrap_or_default()
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(digest.len() * 2);
    for byte in digest {
        use std::fmt::Write as _;
        let _ = write!(out, "{byte:02x}");
    }
    out
}

pub fn collapse_whitespace(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

pub fn truncate_chars(text: &str, max_chars: usize) -> String {
    let mut out = String::new();
    for (index, ch) in text.chars().enumerate() {
        if index >= max_chars {
            break;
        }
        out.push(ch);
    }
    out
}

/// 列表用的一行摘要，最多 120 个字符。
pub fn preview_text(text: &str) -> String {
    let one_line = collapse_whitespace(text);
    let preview = truncate_chars(&one_line, 120);
    if preview.is_empty() {
        "（空白）".to_string()
    } else {
        preview
    }
}

/// 单条文本上限 1 MiB；在 UTF-8 字符边界截断。
pub fn truncate_for_storage(text: &str) -> (String, bool) {
    if text.len() <= MAX_TEXT_BYTES {
        return (text.to_string(), false);
    }
    let mut boundary = MAX_TEXT_BYTES;
    while boundary > 0 && !text.is_char_boundary(boundary) {
        boundary -= 1;
    }
    (text[..boundary].to_string(), true)
}

fn decode_entities(text: &str) -> String {
    text.replace("&nbsp;", " ")
        .replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .replace("&apos;", "'")
}

/// 只为搜索/预览提取纯文本，不执行、不渲染 HTML。
pub fn html_to_plain(html: &str) -> String {
    let mut out = String::new();
    let mut in_tag = false;
    let mut in_script = false;
    let mut in_style = false;
    // ASCII 小写化不改变 UTF-8 字节长度，索引才能安全对应回原文。
    let lower = html.to_ascii_lowercase();
    let mut index = 0usize;
    while index < html.len() {
        let rest = &lower[index..];
        if !in_tag && !in_script && !in_style && (rest.starts_with("<script") || rest.starts_with("<style")) {
            if rest.starts_with("<script") {
                in_script = true;
            } else {
                in_style = true;
            }
            in_tag = true;
            index += "<script".len();
            continue;
        }
        if in_script {
            if rest.starts_with("</script") {
                in_script = false;
                index += "</script".len();
            } else {
                index += 1;
            }
            continue;
        }
        if in_style {
            if rest.starts_with("</style") {
                in_style = false;
                index += "</style".len();
            } else {
                index += 1;
            }
            continue;
        }
        let ch = html[index..].chars().next().unwrap_or(' ');
        if ch == '<' {
            in_tag = true;
            index += 1;
            continue;
        }
        if in_tag {
            if ch == '>' {
                in_tag = false;
                out.push(' ');
            }
            index += ch.len_utf8();
            continue;
        }
        out.push(ch);
        index += ch.len_utf8();
    }
    collapse_whitespace(&decode_entities(&out))
}

/// 极简 RTF 纯文本提取：仅在剪贴板没有同时给出纯文本时兜底。
pub fn rtf_to_plain(rtf: &str) -> String {
    let mut out = String::new();
    let chars: Vec<char> = rtf.chars().collect();
    let mut index = 0usize;
    while index < chars.len() {
        let ch = chars[index];
        if ch == '{' || ch == '}' {
            index += 1;
            continue;
        }
        if ch == '\\' {
            index += 1;
            if index >= chars.len() {
                break;
            }
            let next = chars[index];
            if next == '\\' || next == '{' || next == '}' {
                out.push(next);
                index += 1;
                continue;
            }
            if next == '\'' {
                index += 1;
                while index < chars.len() && chars[index].is_ascii_hexdigit() {
                    index += 1;
                }
                continue;
            }
            let mut word = String::new();
            while index < chars.len() && chars[index].is_ascii_alphabetic() {
                word.push(chars[index]);
                index += 1;
            }
            while index < chars.len() && (chars[index] == '-' || chars[index].is_ascii_digit()) {
                index += 1;
            }
            if index < chars.len() && chars[index] == ' ' {
                index += 1;
            }
            if word == "par" || word == "line" {
                out.push('\n');
            } else if word == "tab" {
                out.push('\t');
            }
            continue;
        }
        out.push(ch);
        index += 1;
    }
    collapse_whitespace(&decode_entities(&out))
}

/// 把 file:// URL 与 Windows 引号路径归一成文件系统路径；普通路径保持原样。
pub fn normalize_file_path(raw: &str) -> String {
    let trimmed = raw.trim().trim_matches('"').trim();
    if trimmed.is_empty() {
        return String::new();
    }
    if trimmed.starts_with("file://") {
        if let Ok(url) = url::Url::parse(trimmed) {
            if let Ok(path) = url.to_file_path() {
                return path.to_string_lossy().into_owned();
            }
        }
    }
    trimmed.to_string()
}

pub struct FileFacts {
    pub hash: String,
    pub size: u64,
    pub count: usize,
    pub preview: String,
    pub meta: serde_json::Value,
    pub normalized: Vec<String>,
    pub files_json: String,
}

/// 文件条目：按路径 + 大小 + mtime 去重；缺失文件仍保留路径，大小为 0。
pub fn inspect_files(raw_paths: &[String]) -> FileFacts {
    let normalized: Vec<String> = raw_paths
        .iter()
        .map(|path| normalize_file_path(path))
        .filter(|path| !path.is_empty())
        .collect();

    let mut hash_parts: Vec<String> = Vec::new();
    let mut size = 0u64;
    for path in &normalized {
        let meta = std::fs::metadata(path).ok();
        let len = meta.as_ref().map(|m| m.len()).unwrap_or(0);
        let modified = meta
            .as_ref()
            .and_then(|m| m.modified().ok())
            .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_millis().to_string())
            .unwrap_or_else(|| "0".to_string());
        size = size.saturating_add(len);
        hash_parts.push(format!("{path}\u{1f}{len}\u{1f}{modified}"));
    }
    let mut sorted = hash_parts.clone();
    sorted.sort();
    let hash = sha256_hex(format!("file\u{1e}{}", sorted.join("\u{1e}")).as_bytes());

    let count = normalized.len();
    let first = normalized
        .first()
        .and_then(|path| Path::new(path).file_name())
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| "文件".to_string());
    let preview = if count > 1 {
        preview_text(&format!("{first} 等 {count} 个文件"))
    } else {
        preview_text(&first)
    };
    let files_json = serde_json::to_string(&normalized).unwrap_or_else(|_| "[]".to_string());
    let meta = json!({ "files": count });
    FileFacts {
        hash,
        size,
        count,
        preview,
        meta,
        normalized,
        files_json,
    }
}

/// 排除名单匹配：大小写不敏感，忽略 .exe 后缀；bundle id 或显示名任一命中即排除。
pub fn is_app_excluded(source: &Source, excluded: &[String]) -> bool {
    let normalize = |value: &str| {
        value
            .trim()
            .trim_end_matches(".exe")
            .trim_end_matches(".EXE")
            .to_lowercase()
    };
    let candidates: Vec<String> = [source.bundle.as_deref(), source.name.as_deref()]
        .into_iter()
        .flatten()
        .map(normalize)
        .collect();
    excluded
        .iter()
        .map(|entry| normalize(entry))
        .any(|entry| !entry.is_empty() && candidates.iter().any(|candidate| *candidate == entry))
}
