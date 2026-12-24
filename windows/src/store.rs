//! SQLite 存储：GUI、CLI、MCP helper 与测试共用同一份真实状态。
//!
//! 所有写入按 `hash` 去重；图片落 `images/<hash>.png` 与 `thumbs/<hash>.png`，
//! 文件条目把路径数组存进 `text`。macOS Swift 侧使用同一份 schema 与语义。

use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io::{BufWriter, Write};
use std::path::{Path, PathBuf};
use std::time::Duration;

use fs2::FileExt;
use rusqlite::{params, Connection, OptionalExtension, Row, TransactionBehavior};
use serde_json::Value;

use crate::model::{
    ClearReport, ItemDetail, ItemRow, ListReport, NewItem, PauseInfo, StatusReport, DEFAULT_CAPACITY_BYTES,
    DEFAULT_CAPACITY_ITEMS, DEFAULT_HOTKEY_WINDOWS, REPORT_VERSION,
};
use crate::util::{inspect_files, now_secs, sha256_hex, truncate_for_storage};

const SELECT_COLUMNS: &str = "id, kind, text, plain_text, preview, hash, blob_path, thumb_path, source_bundle, source_name, source_icon, meta, pinned, truncated, byte_size, created_at, updated_at";

pub struct Store {
    dir: PathBuf,
}

/// 持有 GUI 单例文件锁；drop 即释放。MCP/CLI 不以它为前提。
pub struct GuiLock {
    _file: File,
}

pub struct StoreStats {
    pub count: usize,
    pub counts_by_kind: BTreeMap<String, usize>,
    pub usage_bytes: u64,
}

#[derive(Clone, Debug, Default)]
pub struct OpenRequest {
    pub query: Option<String>,
    pub select_id: Option<i64>,
}

fn row_from_row(row: &Row<'_>) -> rusqlite::Result<ItemRow> {
    let meta_text: Option<String> = row.get(11)?;
    Ok(ItemRow {
        id: row.get(0)?,
        kind: row.get(1)?,
        text: row.get(2)?,
        plain_text: row.get(3)?,
        preview: row.get(4)?,
        hash: row.get(5)?,
        blob_path: row.get(6)?,
        thumb_path: row.get(7)?,
        source_bundle: row.get(8)?,
        source_name: row.get(9)?,
        source_icon: row.get(10)?,
        meta: meta_text.and_then(|text| serde_json::from_str::<Value>(&text).ok()),
        pinned: row.get::<_, i64>(12)? != 0,
        truncated: row.get::<_, i64>(13)? != 0,
        byte_size: row.get::<_, i64>(14)?.max(0) as u64,
        created_at: row.get(15)?,
        updated_at: row.get(16)?,
    })
}

fn file_size(path: &Path) -> u64 {
    fs::metadata(path).map(|meta| meta.len()).unwrap_or(0)
}

fn dir_size(path: &Path) -> u64 {
    let Ok(entries) = fs::read_dir(path) else {
        return 0;
    };
    entries
        .filter_map(Result::ok)
        .map(|entry| {
            let path = entry.path();
            if path.is_dir() {
                dir_size(&path)
            } else {
                file_size(&path)
            }
        })
        .sum()
}

fn escape_like(query: &str) -> String {
    let mut out = String::with_capacity(query.len() + 2);
    out.push('%');
    for ch in query.chars() {
        match ch {
            '\\' | '%' | '_' => {
                out.push('\\');
                out.push(ch);
            }
            other => out.push(other),
        }
    }
    out.push('%');
    out
}

#[cfg(unix)]
fn private_file(path: &Path) -> Result<(), String> {
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(path, fs::Permissions::from_mode(0o600))
        .map_err(|error| format!("设置权限 {} 失败：{error}", path.display()))
}

#[cfg(not(unix))]
fn private_file(_path: &Path) -> Result<(), String> {
    Ok(())
}

#[cfg(unix)]
fn private_dir(path: &Path) -> Result<(), String> {
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(path, fs::Permissions::from_mode(0o700))
        .map_err(|error| format!("设置权限 {} 失败：{error}", path.display()))
}

#[cfg(not(unix))]
fn private_dir(_path: &Path) -> Result<(), String> {
    Ok(())
}

fn default_excluded_apps() -> Vec<String> {
    [
        "1password",
        "bitwarden",
        "keepassxc",
        "keepass",
        "lastpass",
        "dashlane",
        "keeper",
    ]
    .iter()
    .map(|name| name.to_string())
    .collect()
}

impl Store {
    pub fn open_default() -> Result<Store, String> {
        let dir = data_dir()?;
        Store::open(&dir)
    }

    pub fn open(dir: &Path) -> Result<Store, String> {
        fs::create_dir_all(dir).map_err(|error| format!("创建数据目录 {} 失败：{error}", dir.display()))?;
        let _ = private_dir(dir);
        let store = Store { dir: dir.to_path_buf() };
        for sub in ["images", "thumbs"] {
            let path = dir.join(sub);
            fs::create_dir_all(&path)
                .map_err(|error| format!("创建目录 {} 失败：{error}", path.display()))?;
            let _ = private_dir(&path);
        }
        let conn = store.connect()?;
        store.migrate(&conn)?;
        let _ = private_file(&store.db_path());
        Ok(store)
    }

    pub fn dir(&self) -> &Path {
        &self.dir
    }

    pub fn db_path(&self) -> PathBuf {
        self.dir.join("soul-clip.db")
    }

    pub fn images_dir(&self) -> PathBuf {
        self.dir.join("images")
    }

    pub fn thumbs_dir(&self) -> PathBuf {
        self.dir.join("thumbs")
    }

    fn connect(&self) -> Result<Connection, String> {
        let conn = Connection::open(self.db_path())
            .map_err(|error| format!("打开数据库 {} 失败：{error}", self.db_path().display()))?;
        conn.busy_timeout(Duration::from_millis(5000))
            .map_err(|error| format!("设置 busy_timeout 失败：{error}"))?;
        conn.execute_batch(
            "PRAGMA journal_mode = WAL;
             PRAGMA synchronous = NORMAL;
             PRAGMA foreign_keys = ON;
             PRAGMA busy_timeout = 5000;",
        )
        .map_err(|error| format!("初始化数据库连接失败：{error}"))?;
        Ok(conn)
    }

    fn migrate(&self, conn: &Connection) -> Result<(), String> {
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS migrations (
               version INTEGER PRIMARY KEY,
               applied_at INTEGER NOT NULL
             );
             CREATE TABLE IF NOT EXISTS items (
               id INTEGER PRIMARY KEY AUTOINCREMENT,
               kind TEXT NOT NULL,
               text TEXT,
               plain_text TEXT,
               preview TEXT NOT NULL,
               hash TEXT NOT NULL UNIQUE,
               blob_path TEXT,
               thumb_path TEXT,
               source_bundle TEXT,
               source_name TEXT,
               source_icon TEXT,
               meta TEXT,
               pinned INTEGER NOT NULL DEFAULT 0,
               truncated INTEGER NOT NULL DEFAULT 0,
               byte_size INTEGER NOT NULL DEFAULT 0,
               created_at INTEGER NOT NULL,
               updated_at INTEGER NOT NULL
             );
             CREATE INDEX IF NOT EXISTS idx_items_updated
               ON items(pinned DESC, updated_at DESC, id DESC);
             CREATE TABLE IF NOT EXISTS settings (
               key TEXT PRIMARY KEY,
               value TEXT NOT NULL
             );
             CREATE TABLE IF NOT EXISTS requests (
               id INTEGER PRIMARY KEY AUTOINCREMENT,
               kind TEXT NOT NULL,
               payload TEXT,
               created_at INTEGER NOT NULL,
               consumed_at INTEGER
             );",
        )
        .map_err(|error| format!("创建数据库结构失败：{error}"))?;

        let current: i64 = conn
            .query_row("SELECT COALESCE(MAX(version), 0) FROM migrations", [], |row| row.get(0))
            .map_err(|error| format!("读取迁移版本失败：{error}"))?;
        if current > 2 {
            return Err(format!("数据库版本 {current} 高于本程序支持的 2；未修改"));
        }
        if current < 1 {
            let now = now_secs();
            let tx = conn
                .unchecked_transaction()
                .map_err(|error| format!("开始迁移事务失败：{error}"))?;
            tx.execute(
                "INSERT INTO migrations(version, applied_at) VALUES (1, ?1)",
                params![now],
            )
            .map_err(|error| format!("写入迁移版本失败：{error}"))?;
            let excluded = serde_json::to_string(&default_excluded_apps()).unwrap_or_else(|_| "[]".to_string());
            for (key, value) in [
                ("excluded_apps", excluded),
                ("capacity_items", DEFAULT_CAPACITY_ITEMS.to_string()),
                ("capacity_bytes", DEFAULT_CAPACITY_BYTES.to_string()),
                ("hotkey", DEFAULT_HOTKEY_WINDOWS.to_string()),
                ("paused_until", "0".to_string()),
            ] {
                tx.execute(
                    "INSERT OR IGNORE INTO settings(key, value) VALUES (?1, ?2)",
                    params![key, value],
                )
                .map_err(|error| format!("写入默认设置失败：{error}"))?;
            }
            tx.commit().map_err(|error| format!("提交迁移失败：{error}"))?;
        }
        if current < 2 {
            // 排序序号：同一秒内 A → B → 再复制 A 时，只有单调递增的 touch_seq
            // 才能保证去重后的 A 一定排到最前（updated_at 只有秒级，id 又不变）。
            let tx = conn
                .unchecked_transaction()
                .map_err(|error| format!("开始排序迁移事务失败：{error}"))?;
            tx.execute_batch(
                "ALTER TABLE items ADD COLUMN touch_seq INTEGER NOT NULL DEFAULT 0;
                 CREATE INDEX IF NOT EXISTS idx_items_touch
                   ON items(pinned DESC, touch_seq DESC);",
            )
            .map_err(|error| format!("添加排序序号失败：{error}"))?;
            tx.execute(
                "INSERT INTO migrations(version, applied_at) VALUES (2, ?1)",
                params![now_secs()],
            )
            .map_err(|error| format!("写入排序迁移版本失败：{error}"))?;
            tx.commit().map_err(|error| format!("提交排序迁移失败：{error}"))?;
        }
        Ok(())
    }

    fn write_image_files(&self, item: &NewItem) -> Result<(Option<String>, Option<String>), String> {
        let Some(png) = item.image_png.as_ref() else {
            return Ok((None, None));
        };
        let images = self.images_dir();
        let thumbs = self.thumbs_dir();
        let blob = images.join(format!("{}.png", item.hash));
        if !blob.exists() {
            fs::write(&blob, png).map_err(|error| format!("写入图片 {} 失败：{error}", blob.display()))?;
            let _ = private_file(&blob);
        }
        let thumb = thumbs.join(format!("{}.png", item.hash));
        if !thumb.exists() {
            if let Ok(image) = image::load_from_memory(png) {
                let resized = image.thumbnail(160, 160);
                if let Ok(file) = File::create(&thumb) {
                    let mut writer = BufWriter::new(file);
                    if resized.write_to(&mut writer, image::ImageFormat::Png).is_ok() {
                        let _ = private_file(&thumb);
                    }
                }
            }
        }
        Ok((
            Some(format!("images/{}.png", item.hash)),
            Some(format!("thumbs/{}.png", item.hash)),
        ))
    }

    fn remove_item_files(&self, row: &ItemRow) {
        for rel in [row.blob_path.as_deref(), row.thumb_path.as_deref()] {
            if let Some(rel) = rel {
                let path = self.dir.join(rel);
                let _ = fs::remove_file(path);
            }
        }
    }

    fn insert_tx(&self, conn: &Connection, item: NewItem, now: i64) -> Result<ItemRow, String> {
        let (blob_path, thumb_path) = self.write_image_files(&item)?;
        let (text, plain_text) = if item.kind == "file" {
            (Some(inspect_files(item.files.as_deref().unwrap_or(&[])).files_json), item.plain_text.clone())
        } else {
            (item.text.clone(), item.plain_text.clone())
        };
        let meta_text = item
            .meta
            .as_ref()
            .and_then(|value| serde_json::to_string(value).ok());
        let tx = conn
            .unchecked_transaction()
            .map_err(|error| format!("开始写入事务失败：{error}"))?;
        tx.execute(
            "INSERT INTO items (
               kind, text, plain_text, preview, hash, blob_path, thumb_path,
               source_bundle, source_name, source_icon, meta, pinned, truncated,
               byte_size, created_at, updated_at, touch_seq
             ) VALUES (
               ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, 0, ?12, ?13, ?14, ?14,
               (SELECT COALESCE(MAX(touch_seq), 0) + 1 FROM items)
             )
             ON CONFLICT(hash) DO UPDATE SET
               kind = excluded.kind,
               text = excluded.text,
               plain_text = excluded.plain_text,
               preview = excluded.preview,
               blob_path = excluded.blob_path,
               thumb_path = excluded.thumb_path,
               source_bundle = excluded.source_bundle,
               source_name = excluded.source_name,
               source_icon = excluded.source_icon,
               meta = excluded.meta,
               truncated = excluded.truncated,
               byte_size = excluded.byte_size,
               updated_at = excluded.updated_at,
               touch_seq = excluded.touch_seq",
            params![
                item.kind,
                text,
                plain_text,
                item.preview,
                item.hash,
                blob_path,
                thumb_path,
                item.source_bundle,
                item.source_name,
                item.source_icon,
                meta_text,
                if item.truncated { 1 } else { 0 },
                item.byte_size as i64,
                now
            ],
        )
        .map_err(|error| format!("写入条目失败：{error}"))?;
        let row = tx
            .query_row(
                &format!("SELECT {SELECT_COLUMNS} FROM items WHERE hash = ?1"),
                params![item.hash],
                row_from_row,
            )
            .map_err(|error| format!("读回新条目失败：{error}"))?;
        tx.commit().map_err(|error| format!("提交条目失败：{error}"))?;
        Ok(row)
    }

    /// 写入一条记录；重复 hash 会更新时间并保持固定状态。
    pub fn insert(&self, item: NewItem) -> Result<ItemRow, String> {
        self.insert_at(item, now_secs())
    }

    fn insert_at(&self, item: NewItem, now: i64) -> Result<ItemRow, String> {
        let conn = self.connect()?;
        let row = self.insert_tx(&conn, item, now)?;
        self.prune(&conn)?;
        Ok(row)
    }

    pub fn insertion_counts(&self) -> Result<BTreeMap<String, usize>, String> {
        let conn = self.connect()?;
        let mut stmt = conn
            .prepare("SELECT kind, COUNT(*) FROM items GROUP BY kind")
            .map_err(|error| format!("准备类型计数失败：{error}"))?;
        let rows = stmt
            .query_map([], |row| Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)? as usize)))
            .map_err(|error| format!("查询类型计数失败：{error}"))?;
        let mut counts = BTreeMap::new();
        for entry in rows {
            let (kind, count) = entry.map_err(|error| format!("读取类型计数失败：{error}"))?;
            counts.insert(kind, count);
        }
        Ok(counts)
    }

    pub fn list(
        &self,
        query: Option<&str>,
        kind: Option<&str>,
        limit: usize,
        offset: usize,
    ) -> Result<(Vec<ItemRow>, usize), String> {
        let conn = self.connect()?;
        let trimmed = query.map(str::trim).filter(|text| !text.is_empty());
        let kind = kind.map(str::trim).filter(|text| !text.is_empty());

        let kind_clause = match kind {
            Some("rich") => " kind IN ('rtf', 'html')",
            Some("text") => " kind = 'text'",
            Some("rtf") => " kind = 'rtf'",
            Some("html") => " kind = 'html'",
            Some("image") => " kind = 'image'",
            Some("file") => " kind = 'file'",
            Some(_) => " 1 = 0",
            None => "",
        };

        let mut where_clause = String::from(" WHERE 1 = 1");
        if !kind_clause.is_empty() {
            where_clause.push_str(" AND");
            where_clause.push_str(kind_clause);
        }
        let mut values: Vec<String> = Vec::new();
        if let Some(needle) = trimmed {
            where_clause.push_str(
                " AND (
                   LOWER(COALESCE(preview, '')) LIKE ? ESCAPE '\\'
                   OR LOWER(COALESCE(text, '')) LIKE ? ESCAPE '\\'
                   OR LOWER(COALESCE(plain_text, '')) LIKE ? ESCAPE '\\'
                   OR LOWER(COALESCE(source_name, '')) LIKE ? ESCAPE '\\'
                   OR LOWER(COALESCE(source_bundle, '')) LIKE ? ESCAPE '\\'
                 )",
            );
            let pattern = escape_like(&needle.to_lowercase());
            for _ in 0..5 {
                values.push(pattern.clone());
            }
        }
        let total: i64 = {
            let sql = format!("SELECT COUNT(*) FROM items{where_clause}");
            let mut stmt = conn
                .prepare(&sql)
                .map_err(|error| format!("准备计数查询失败：{error}"))?;
            let param_refs: Vec<&dyn rusqlite::ToSql> =
                values.iter().map(|value| value as &dyn rusqlite::ToSql).collect();
            stmt.query_row(param_refs.as_slice(), |row| row.get(0))
                .map_err(|error| format!("查询总数失败：{error}"))?
        };

        let safe_limit = limit.clamp(1, 500) as i64;
        let safe_offset = offset.min(i64::MAX as usize) as i64;
        let sql = format!(
            "SELECT {SELECT_COLUMNS} FROM items{where_clause}
             ORDER BY pinned DESC, touch_seq DESC, updated_at DESC, id DESC LIMIT ? OFFSET ?"
        );
        let mut stmt = conn
            .prepare(&sql)
            .map_err(|error| format!("准备列表查询失败：{error}"))?;
        let mut param_refs: Vec<&dyn rusqlite::ToSql> =
            values.iter().map(|value| value as &dyn rusqlite::ToSql).collect();
        param_refs.push(&safe_limit);
        param_refs.push(&safe_offset);
        let rows = stmt
            .query_map(param_refs.as_slice(), row_from_row)
            .map_err(|error| format!("查询条目失败：{error}"))?;
        let mut items = Vec::new();
        for entry in rows {
            items.push(entry.map_err(|error| format!("读取条目失败：{error}"))?);
        }
        Ok((items, total.max(0) as usize))
    }

    pub fn get(&self, id: i64) -> Result<Option<ItemRow>, String> {
        let conn = self.connect()?;
        let mut stmt = conn
            .prepare(&format!("SELECT {SELECT_COLUMNS} FROM items WHERE id = ?1"))
            .map_err(|error| format!("准备读取条目失败：{error}"))?;
        stmt.query_row(params![id], row_from_row)
            .optional()
            .map_err(|error| format!("读取条目失败：{error}"))
    }

    pub fn get_by_hash(&self, hash: &str) -> Result<Option<ItemRow>, String> {
        let conn = self.connect()?;
        let mut stmt = conn
            .prepare(&format!("SELECT {SELECT_COLUMNS} FROM items WHERE hash = ?1"))
            .map_err(|error| format!("准备按 hash 读取失败：{error}"))?;
        stmt.query_row(params![hash], row_from_row)
            .optional()
            .map_err(|error| format!("按 hash 读取失败：{error}"))
    }

    pub fn set_pinned(&self, id: i64, pinned: bool) -> Result<ItemRow, String> {
        let conn = self.connect()?;
        let changed = conn
            .execute(
                "UPDATE items SET pinned = ?1 WHERE id = ?2",
                params![if pinned { 1 } else { 0 }, id],
            )
            .map_err(|error| format!("更新固定状态失败：{error}"))?;
        if changed == 0 {
            return Err(format!("条目 {id} 不存在"));
        }
        self.get(id)?.ok_or_else(|| format!("条目 {id} 不存在"))
    }

    pub fn delete(&self, id: i64) -> Result<bool, String> {
        let Some(row) = self.get(id)? else {
            return Ok(false);
        };
        let conn = self.connect()?;
        conn.execute("DELETE FROM items WHERE id = ?1", params![id])
            .map_err(|error| format!("删除条目失败：{error}"))?;
        self.remove_item_files(&row);
        Ok(true)
    }

    /// 清空未固定条目；固定项永不自动或手动清空（P0 的「清空（保留固定）」）。
    pub fn clear(&self) -> Result<ClearReport, String> {
        let conn = self.connect()?;
        let ids: Vec<i64> = {
            let mut stmt = conn
                .prepare("SELECT id FROM items WHERE pinned = 0")
                .map_err(|error| format!("准备清空查询失败：{error}"))?;
            let rows = stmt
                .query_map([], |row| row.get::<_, i64>(0))
                .map_err(|error| format!("查询可清空条目失败：{error}"))?;
            rows.filter_map(Result::ok).collect()
        };
        for id in &ids {
            if let Some(row) = self.get(*id)? {
                self.remove_item_files(&row);
            }
        }
        conn.execute("DELETE FROM items WHERE pinned = 0", [])
            .map_err(|error| format!("清空条目失败：{error}"))?;
        Ok(ClearReport {
            version: REPORT_VERSION,
            deleted: ids.len(),
            kept_pinned: true,
        })
    }

    pub fn count(&self) -> Result<usize, String> {
        let conn = self.connect()?;
        let count: i64 = conn
            .query_row("SELECT COUNT(*) FROM items", [], |row| row.get(0))
            .map_err(|error| format!("统计条目失败：{error}"))?;
        Ok(count.max(0) as usize)
    }

    /// 容量只统计“活数据”：行内实际保存的字节，加上仍被引用的图片与缩略图。
    ///
    /// 不能把 SQLite 主库 / WAL / SHM 的文件大小算进容量：DELETE 不会立刻把页还给
    /// 文件系统（默认 auto_vacuum=0，VACUUM 不能在事务里跑，WAL 下还要 checkpoint），
    /// 若按文件大小淘汰，删完指标不降，循环会把所有非固定项删光，新条目也会立刻被删。
    fn stored_content_bytes(conn: &Connection) -> Result<u64, String> {
        conn.query_row(
            "SELECT COALESCE(SUM(
               LENGTH(CAST(COALESCE(text, '') AS BLOB)) +
               LENGTH(CAST(COALESCE(plain_text, '') AS BLOB)) +
               LENGTH(CAST(COALESCE(preview, '') AS BLOB)) +
               LENGTH(CAST(COALESCE(source_bundle, '') AS BLOB)) +
               LENGTH(CAST(COALESCE(source_name, '') AS BLOB)) +
               LENGTH(CAST(COALESCE(source_icon, '') AS BLOB)) +
               LENGTH(CAST(COALESCE(meta, '') AS BLOB))
             ), 0) FROM items",
            [],
            |row| row.get::<_, i64>(0),
        )
        .map(|value| value.max(0) as u64)
        .map_err(|error| format!("统计内容占用失败：{error}"))
    }

    fn usage_bytes_with(&self, conn: &Connection) -> Result<u64, String> {
        Ok(Self::stored_content_bytes(conn)?
            + dir_size(&self.images_dir())
            + dir_size(&self.thumbs_dir()))
    }

    pub fn usage_bytes(&self) -> u64 {
        self.connect()
            .and_then(|conn| self.usage_bytes_with(&conn))
            .unwrap_or(0)
    }

    pub fn stats(&self) -> Result<StoreStats, String> {
        Ok(StoreStats {
            count: self.count()?,
            counts_by_kind: self.insertion_counts()?,
            usage_bytes: self.usage_bytes(),
        })
    }

    /// 超过条数或字节上限时，从最旧的非固定项开始删；图片文件同步删除。
    pub fn prune(&self, conn: &Connection) -> Result<(), String> {
        let cap_items = self.capacity_items(conn)?;
        let cap_bytes = self.capacity_bytes(conn)?;
        loop {
            let count: i64 = conn
                .query_row("SELECT COUNT(*) FROM items", [], |row| row.get(0))
                .map_err(|error| format!("容量统计失败：{error}"))?;
            let over_count = count > cap_items;
            let over_bytes = self.usage_bytes_with(conn)? > cap_bytes as u64;
            if !over_count && !over_bytes {
                break;
            }
            let candidate: Option<ItemRow> = conn
                .query_row(
                    &format!(
                        "SELECT {SELECT_COLUMNS} FROM items WHERE pinned = 0
                         ORDER BY touch_seq ASC, updated_at ASC, id ASC LIMIT 1"
                    ),
                    [],
                    row_from_row,
                )
                .optional()
                .map_err(|error| format!("选择淘汰条目失败：{error}"))?;
            let Some(row) = candidate else {
                break;
            };
            conn.execute("DELETE FROM items WHERE id = ?1", params![row.id])
                .map_err(|error| format!("淘汰条目失败：{error}"))?;
            self.remove_item_files(&row);
        }
        Ok(())
    }

    fn setting(&self, conn: &Connection, key: &str) -> Option<String> {
        conn.query_row(
            "SELECT value FROM settings WHERE key = ?1",
            params![key],
            |row| row.get::<_, String>(0),
        )
        .optional()
        .ok()
        .flatten()
    }

    fn write_setting(&self, conn: &Connection, key: &str, value: &str) -> Result<(), String> {
        conn.execute(
            "INSERT INTO settings(key, value) VALUES (?1, ?2)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            params![key, value],
        )
        .map_err(|error| format!("写入设置 {key} 失败：{error}"))?;
        Ok(())
    }

    pub fn setting_string(&self, key: &str) -> Result<Option<String>, String> {
        let conn = self.connect()?;
        Ok(self.setting(&conn, key))
    }

    pub fn set_setting_string(&self, key: &str, value: &str) -> Result<(), String> {
        let conn = self.connect()?;
        self.write_setting(&conn, key, value)
    }

    fn setting_i64(conn: &Connection, key: &str, fallback: i64) -> i64 {
        conn.query_row(
            "SELECT value FROM settings WHERE key = ?1",
            params![key],
            |row| row.get::<_, String>(0),
        )
        .optional()
        .ok()
        .flatten()
        .and_then(|value| value.parse::<i64>().ok())
        .unwrap_or(fallback)
    }

    pub fn capacity_items(&self, conn: &Connection) -> Result<i64, String> {
        Ok(Self::setting_i64(conn, "capacity_items", DEFAULT_CAPACITY_ITEMS).max(1))
    }

    pub fn capacity_bytes(&self, conn: &Connection) -> Result<i64, String> {
        Ok(Self::setting_i64(conn, "capacity_bytes", DEFAULT_CAPACITY_BYTES).max(1024))
    }

    pub fn set_capacity(&self, items: Option<i64>, bytes: Option<i64>) -> Result<(), String> {
        let conn = self.connect()?;
        if let Some(items) = items {
            if !(1..=100_000).contains(&items) {
                return Err("容量条数必须在 1–100000 之间".to_string());
            }
            self.write_setting(&conn, "capacity_items", &items.to_string())?;
        }
        if let Some(bytes) = bytes {
            if bytes < 1024 {
                return Err("容量字节上限不能小于 1024".to_string());
            }
            self.write_setting(&conn, "capacity_bytes", &bytes.to_string())?;
        }
        self.prune(&conn)?;
        Ok(())
    }

    pub fn excluded_apps(&self) -> Result<Vec<String>, String> {
        let conn = self.connect()?;
        // 只有“没有这个设置”才回退默认名单；显式保存的空数组必须原样返回，
        // 否则用户永远无法清空排除名单。
        let Some(raw) = self.setting(&conn, "excluded_apps") else {
            return Ok(default_excluded_apps());
        };
        match serde_json::from_str::<Vec<String>>(&raw) {
            Ok(parsed) => Ok(parsed),
            Err(_) => Ok(default_excluded_apps()),
        }
    }

    pub fn set_excluded_apps(&self, apps: &[String]) -> Result<Vec<String>, String> {
        let mut seen = std::collections::BTreeSet::new();
        let mut cleaned = Vec::new();
        for app in apps {
            let value = app.trim();
            if value.is_empty() {
                continue;
            }
            if value.chars().count() > 80 {
                return Err(format!("排除应用名过长：{value}"));
            }
            let key = value.to_lowercase();
            if seen.insert(key) {
                cleaned.push(value.to_string());
            }
        }
        let conn = self.connect()?;
        let json = serde_json::to_string(&cleaned).map_err(|error| format!("序列化排除名单失败：{error}"))?;
        self.write_setting(&conn, "excluded_apps", &json)?;
        Ok(cleaned)
    }

    pub fn hotkey(&self) -> Result<String, String> {
        let conn = self.connect()?;
        Ok(self
            .setting(&conn, "hotkey")
            .unwrap_or_else(|| DEFAULT_HOTKEY_WINDOWS.to_string()))
    }

    pub fn set_hotkey(&self, hotkey: &str) -> Result<(), String> {
        let value = hotkey.trim();
        if value.is_empty() || value.len() > 64 {
            return Err("快捷键不能为空且不能超过 64 个字符".to_string());
        }
        let conn = self.connect()?;
        self.write_setting(&conn, "hotkey", value)
    }

    pub fn pause_for(&self, minutes: i64) -> Result<PauseInfo, String> {
        if !(1..=7 * 24 * 60).contains(&minutes) {
            return Err("暂停分钟数必须在 1–10080 之间".to_string());
        }
        let conn = self.connect()?;
        let until = now_secs() + minutes * 60;
        self.write_setting(&conn, "paused_until", &until.to_string())?;
        Ok(PauseInfo {
            paused: true,
            paused_until: Some(until),
            until_restart: false,
        })
    }

    pub fn pause_until_restart(&self) -> Result<PauseInfo, String> {
        let conn = self.connect()?;
        self.write_setting(&conn, "paused_until", "-1")?;
        Ok(PauseInfo {
            paused: true,
            paused_until: None,
            until_restart: true,
        })
    }

    pub fn resume(&self) -> Result<PauseInfo, String> {
        let conn = self.connect()?;
        self.write_setting(&conn, "paused_until", "0")?;
        Ok(PauseInfo {
            paused: false,
            paused_until: None,
            until_restart: false,
        })
    }

    /// 读取暂停状态；到期的定时暂停在这里结算为 0。
    pub fn pause_info(&self) -> Result<PauseInfo, String> {
        let conn = self.connect()?;
        let raw = Self::setting_i64(&conn, "paused_until", 0);
        if raw == -1 {
            return Ok(PauseInfo {
                paused: true,
                paused_until: None,
                until_restart: true,
            });
        }
        if raw > 0 {
            if raw > now_secs() {
                return Ok(PauseInfo {
                    paused: true,
                    paused_until: Some(raw),
                    until_restart: false,
                });
            }
            self.write_setting(&conn, "paused_until", "0")?;
        }
        Ok(PauseInfo {
            paused: false,
            paused_until: None,
            until_restart: false,
        })
    }

    /// GUI 启动时调用；「暂停直到重启」不跨 GUI 重启保留。
    pub fn clear_until_restart_pause(&self) -> Result<(), String> {
        let conn = self.connect()?;
        if Self::setting_i64(&conn, "paused_until", 0) == -1 {
            self.write_setting(&conn, "paused_until", "0")?;
        }
        Ok(())
    }

    pub fn enqueue_open(&self, query: Option<&str>, select_id: Option<i64>) -> Result<i64, String> {
        let conn = self.connect()?;
        let payload = serde_json::json!({
            "query": query.unwrap_or(""),
            "select": select_id,
        })
        .to_string();
        conn.execute(
            "INSERT INTO requests(kind, payload, created_at, consumed_at) VALUES ('open', ?1, ?2, NULL)",
            params![payload, now_secs()],
        )
        .map_err(|error| format!("写入打开请求失败：{error}"))?;
        Ok(conn.last_insert_rowid())
    }

    pub fn has_pending_open(&self) -> Result<bool, String> {
        let conn = self.connect()?;
        let count: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM requests WHERE kind = 'open' AND consumed_at IS NULL",
                [],
                |row| row.get(0),
            )
            .map_err(|error| format!("查询打开请求失败：{error}"))?;
        Ok(count > 0)
    }

    pub fn take_open_requests(&self) -> Result<Vec<OpenRequest>, String> {
        let mut conn = self.connect()?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|error| format!("开始请求消费事务失败：{error}"))?;
        let pending: Vec<(i64, String)> = {
            let mut stmt = tx
                .prepare(
                    "SELECT id, COALESCE(payload, '') FROM requests
                     WHERE kind = 'open' AND consumed_at IS NULL ORDER BY id ASC LIMIT 20",
                )
                .map_err(|error| format!("查询打开请求失败：{error}"))?;
            let rows = stmt
                .query_map([], |row| Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?)))
                .map_err(|error| format!("读取打开请求失败：{error}"))?;
            rows.filter_map(Result::ok).collect()
        };
        let now = now_secs();
        for (id, _) in &pending {
            tx.execute(
                "UPDATE requests SET consumed_at = ?1 WHERE id = ?2",
                params![now, id],
            )
            .map_err(|error| format!("确认打开请求失败：{error}"))?;
        }
        tx.execute(
            "DELETE FROM requests WHERE consumed_at IS NOT NULL AND consumed_at < ?1",
            params![now - 86_400],
        )
        .ok();
        tx.commit().map_err(|error| format!("提交打开请求失败：{error}"))?;
        Ok(pending
            .into_iter()
            .map(|(_, payload)| {
                if let Ok(value) = serde_json::from_str::<Value>(&payload) {
                    let query = value
                        .get("query")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|text| !text.is_empty())
                        .map(str::to_string);
                    let select_id = value.get("select").and_then(Value::as_i64);
                    OpenRequest { query, select_id }
                } else {
                    OpenRequest {
                        query: Some(payload).filter(|text| !text.trim().is_empty()),
                        select_id: None,
                    }
                }
            })
            .collect())
    }

    pub fn try_gui_lock(&self) -> Result<Option<GuiLock>, String> {
        let path = self.dir.join("gui.lock");
        let file = OpenOptions::new()
            .create(true)
            .read(true)
            .write(true)
            .truncate(false)
            .open(&path)
            .map_err(|error| format!("打开 GUI 锁 {} 失败：{error}", path.display()))?;
        match file.try_lock_exclusive() {
            Ok(()) => {
                let _ = file.set_len(0);
                let mut file = file;
                let _ = writeln!(file, "{}", std::process::id());
                Ok(Some(GuiLock { _file: file }))
            }
            // fs2 在 Windows 上用 LockFileEx，冲突时返回 ERROR_LOCK_VIOLATION(33)，
            // 不一定会映射成 ErrorKind::WouldBlock；两种都按“已有 GUI”处理。
            Err(error)
                if error.kind() == std::io::ErrorKind::WouldBlock
                    || (cfg!(windows) && error.raw_os_error() == Some(33)) =>
            {
                Ok(None)
            }
            Err(error) => Err(format!("检查 GUI 单例失败：{error}")),
        }
    }

    pub fn status(&self, secure_input: bool, accessibility: bool, hotkey_registered: bool) -> Result<StatusReport, String> {
        let conn = self.connect()?;
        let count = self.count()?;
        let pause = self.pause_info()?;
        let usage = self.usage_bytes_with(&conn)?;
        let cap_items = self.capacity_items(&conn)?;
        let cap_bytes = self.capacity_bytes(&conn)?;
        let hotkey = self
            .setting(&conn, "hotkey")
            .unwrap_or_else(|| DEFAULT_HOTKEY_WINDOWS.to_string());
        let excluded = self.excluded_apps()?;
        Ok(StatusReport {
            version: REPORT_VERSION,
            app: "soul 粘贴板".to_string(),
            id: "soul-clip".to_string(),
            platform: if cfg!(windows) { "win32" } else if cfg!(target_os = "macos") { "darwin" } else { "other" }.to_string(),
            version_string: crate::VERSION.to_string(),
            data_dir: self.dir.display().to_string(),
            count,
            paused: pause.paused,
            paused_until: pause.paused_until,
            until_restart: pause.until_restart,
            secure_input,
            accessibility,
            hotkey,
            hotkey_registered,
            capacity_items: cap_items,
            capacity_bytes: cap_bytes,
            usage_bytes: usage,
            excluded_apps: excluded,
        })
    }

    /// CLI `put --text` 的输入规范化；返回可直接写入存储的新条目。
    pub fn new_text_item(text: &str, source_name: &str) -> NewItem {
        let (stored, truncated) = truncate_for_storage(text);
        let hash = sha256_hex(format!("text\u{1e}{text}").as_bytes());
        NewItem {
            kind: "text".to_string(),
            text: Some(stored.clone()),
            plain_text: Some(stored.clone()),
            preview: crate::util::preview_text(&stored),
            hash,
            image_png: None,
            files: None,
            meta: None,
            byte_size: text.len() as u64,
            truncated,
            source_bundle: None,
            source_name: Some(source_name.to_string()),
            source_icon: None,
        }
    }

    pub fn new_file_item(paths: &[String], source_name: &str) -> Result<NewItem, String> {
        let facts = inspect_files(paths);
        if facts.count == 0 {
            return Err("文件路径不能为空".to_string());
        }
        if facts.normalized.iter().any(|path| !Path::new(path).exists()) {
            let missing: Vec<String> = facts
                .normalized
                .iter()
                .filter(|path| !Path::new(path).exists())
                .cloned()
                .collect();
            return Err(format!("文件不存在：{}", missing.join("、")));
        }
        Ok(NewItem {
            kind: "file".to_string(),
            text: Some(facts.files_json.clone()),
            plain_text: Some(facts.normalized.join("\n")),
            preview: facts.preview,
            hash: facts.hash,
            image_png: None,
            files: Some(facts.normalized),
            meta: Some(facts.meta),
            byte_size: facts.size,
            truncated: false,
            source_bundle: None,
            source_name: Some(source_name.to_string()),
            source_icon: None,
        })
    }

    pub fn list_report(
        &self,
        query: Option<&str>,
        kind: Option<&str>,
        limit: usize,
        offset: usize,
    ) -> Result<ListReport, String> {
        let (rows, total) = self.list(query, kind, limit, offset)?;
        let paused = self.pause_info()?.paused;
        Ok(crate::model::list_report(rows, total, paused))
    }

    pub fn detail(&self, id: i64) -> Result<ItemDetail, String> {
        self.get(id)?
            .map(|row| row.detail())
            .ok_or_else(|| format!("条目 {id} 不存在"))
    }
}

fn data_dir() -> Result<PathBuf, String> {
    if let Ok(value) = std::env::var("SOUL_APP_DATA_DIR") {
        if !value.trim().is_empty() {
            return Ok(PathBuf::from(value));
        }
    }
    #[cfg(target_os = "windows")]
    {
        if let Ok(local) = std::env::var("LOCALAPPDATA") {
            if !local.trim().is_empty() {
                return Ok(PathBuf::from(local).join("soul-clip"));
            }
        }
        if let Ok(roaming) = std::env::var("APPDATA") {
            if !roaming.trim().is_empty() {
                return Ok(PathBuf::from(roaming).join("soul-clip"));
            }
        }
    }
    #[cfg(target_os = "macos")]
    {
        if let Ok(home) = std::env::var("HOME") {
            if !home.trim().is_empty() {
                return Ok(PathBuf::from(home)
                    .join("Library/Application Support")
                    .join("soul-clip"));
            }
        }
    }
    Err("找不到用户数据目录：设置 SOUL_APP_DATA_DIR 后重试".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::NewItem;

    fn temp_store(name: &str) -> (Store, PathBuf) {
        let dir = std::env::temp_dir().join(format!(
            "soul-clip-test-{name}-{}-{}",
            std::process::id(),
            now_secs()
        ));
        let _ = fs::remove_dir_all(&dir);
        (Store::open(&dir).expect("open store"), dir)
    }

    fn text_item(text: &str) -> NewItem {
        Store::new_text_item(text, "Test")
    }

    #[test]
    fn dedupe_promotes_and_keeps_pinned() {
        let (store, dir) = temp_store("dedupe");
        let first = store.insert(text_item("same")).unwrap();
        let pinned = store.set_pinned(first.id, true).unwrap();
        assert!(pinned.pinned);
        let second = store.insert(text_item("same")).unwrap();
        assert_eq!(first.id, second.id);
        assert!(second.pinned);
        assert_eq!(store.count().unwrap(), 1);
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn dedupe_moves_to_front_within_same_second() {
        let (store, dir) = temp_store("same-second");
        let a = store.insert_at(text_item("A"), 1_700_000_000).unwrap();
        store.insert_at(text_item("B"), 1_700_000_000).unwrap();
        let again = store.insert_at(text_item("A"), 1_700_000_000).unwrap();
        assert_eq!(again.id, a.id);
        let (rows, total) = store.list(None, None, 50, 0).unwrap();
        assert_eq!(total, 2);
        assert_eq!(rows[0].preview, "A");
        assert_eq!(rows[1].preview, "B");
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn clear_keeps_pinned() {
        let (store, dir) = temp_store("clear");
        let a = store.insert(text_item("a")).unwrap();
        store.insert(text_item("b")).unwrap();
        store.set_pinned(a.id, true).unwrap();
        let report = store.clear().unwrap();
        assert_eq!(report.deleted, 1);
        assert_eq!(store.count().unwrap(), 1);
        assert!(store.get(a.id).unwrap().unwrap().pinned);
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn search_matches_content_and_source() {
        let (store, dir) = temp_store("search");
        store.insert(text_item("find 中文 needle")).unwrap();
        store.insert(Store::new_text_item("other", "Terminal")).unwrap();
        let (rows, total) = store.list(Some("needle"), None, 50, 0).unwrap();
        assert_eq!(total, 1);
        assert_eq!(rows[0].preview, "find 中文 needle");
        let (rows, total) = store.list(Some("terminal"), None, 50, 0).unwrap();
        assert_eq!(total, 1);
        assert_eq!(rows[0].source_name.as_deref(), Some("Terminal"));
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn capacity_evicts_oldest_unpinned() {
        let (store, dir) = temp_store("capacity");
        store.set_capacity(Some(2), None).unwrap();
        let pinned = store.insert(text_item("pinned")).unwrap();
        store.set_pinned(pinned.id, true).unwrap();
        store.insert(text_item("one")).unwrap();
        store.insert(text_item("two")).unwrap();
        store.insert(text_item("three")).unwrap();
        let cache = store.insert(text_item("four")).unwrap();
        assert_eq!(store.count().unwrap(), 2);
        assert!(store.get(pinned.id).unwrap().is_some());
        assert!(store.get(cache.id).unwrap().is_some());
        assert!(store.list(Some("one"), None, 50, 0).unwrap().0.is_empty());
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn byte_capacity_evicts_one_item_and_keeps_newest() {
        let (store, dir) = temp_store("capacity-bytes");
        store.set_capacity(Some(500), Some(4096)).unwrap();
        let a = store.insert(text_item(&"a".repeat(1200))).unwrap();
        let b = store.insert(text_item(&"b".repeat(1200))).unwrap();
        assert_eq!(store.count().unwrap(), 1);
        assert!(store.get(a.id).unwrap().is_none());
        assert!(store.get(b.id).unwrap().is_some());
        let c = store.insert(text_item(&"c".repeat(1200))).unwrap();
        assert_eq!(store.count().unwrap(), 1);
        assert!(store.get(c.id).unwrap().is_some());
        let (rows, _) = store.list(None, None, 50, 0).unwrap();
        assert_eq!(rows[0].id, c.id);
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn explicit_empty_excluded_apps_stays_empty() {
        let (store, dir) = temp_store("excluded-empty");
        assert!(!store.excluded_apps().unwrap().is_empty());
        let saved = store.set_excluded_apps(&[]).unwrap();
        assert!(saved.is_empty());
        assert!(store.excluded_apps().unwrap().is_empty());
        assert!(store.status(false, false, false).unwrap().excluded_apps.is_empty());
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn pause_roundtrip_and_settings() {
        let (store, dir) = temp_store("pause");
        assert!(!store.pause_info().unwrap().paused);
        assert!(store.pause_for(15).unwrap().paused);
        assert!(store.pause_info().unwrap().paused);
        store.resume().unwrap();
        assert!(!store.pause_info().unwrap().paused);
        store.pause_until_restart().unwrap();
        assert!(store.pause_info().unwrap().until_restart);
        store.clear_until_restart_pause().unwrap();
        assert!(!store.pause_info().unwrap().paused);
        store.set_hotkey("ctrl+alt+v").unwrap();
        assert_eq!(store.hotkey().unwrap(), "ctrl+alt+v");
        store.set_excluded_apps(&["Foo".to_string(), "foo".to_string()]).unwrap();
        assert_eq!(store.excluded_apps().unwrap(), vec!["Foo".to_string()]);
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn open_requests_are_consumed_once() {
        let (store, dir) = temp_store("requests");
        store.enqueue_open(Some("abc"), Some(7)).unwrap();
        let requests = store.take_open_requests().unwrap();
        assert_eq!(requests.len(), 1);
        assert_eq!(requests[0].query.as_deref(), Some("abc"));
        assert_eq!(requests[0].select_id, Some(7));
        assert!(store.take_open_requests().unwrap().is_empty());
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn gui_lock_detects_running_instance() {
        let (store, dir) = temp_store("lock");
        let lock = store.try_gui_lock().unwrap().expect("first lock should succeed");
        assert!(store.try_gui_lock().unwrap().is_none());
        drop(lock);
        assert!(store.try_gui_lock().unwrap().is_some());
        let _ = fs::remove_dir_all(dir);
    }
}
