import CSQLite
import Darwin
import Foundation

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private let selectColumns = """
id, kind, text, plain_text, preview, hash, blob_path, thumb_path,
source_bundle, source_name, source_icon, meta, pinned, truncated, byte_size,
created_at, updated_at
"""

private func sqlErrorMessage(_ db: OpaquePointer?, _ fallback: String) -> String {
    guard let db else { return fallback }
    return String(cString: sqlite3_errmsg(db))
}

private func sqlExec(_ db: OpaquePointer, _ sql: String) throws {
    var error: UnsafeMutablePointer<CChar>?
    let code = sqlite3_exec(db, sql, nil, nil, &error)
    if code != SQLITE_OK {
        let message = error.map { String(cString: $0) } ?? sqlErrorMessage(db, "SQLite 执行失败")
        if let error {
            sqlite3_free(error)
        }
        throw ClipError(message)
    }
}

private func sqlPrepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
    var statement: OpaquePointer?
    let code = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
    guard code == SQLITE_OK, let statement else {
        throw ClipError(sqlErrorMessage(db, "SQLite 准备语句失败"))
    }
    return statement
}

private func sqlBind(_ statement: OpaquePointer, _ index: Int32, _ value: String?) {
    if let value {
        value.withCString { pointer in
            _ = sqlite3_bind_text(statement, index, pointer, -1, SQLITE_TRANSIENT)
        }
    } else {
        _ = sqlite3_bind_null(statement, index)
    }
}

private func sqlBind(_ statement: OpaquePointer, _ index: Int32, _ value: Int64) {
    _ = sqlite3_bind_int64(statement, index, value)
}

private func sqlColumnText(_ statement: OpaquePointer, _ index: Int32) -> String? {
    guard let pointer = sqlite3_column_text(statement, index) else { return nil }
    return String(cString: UnsafeRawPointer(pointer).assumingMemoryBound(to: CChar.self))
}

private func sqlColumnInt(_ statement: OpaquePointer, _ index: Int32) -> Int64 {
    sqlite3_column_int64(statement, index)
}

private func sqlStepDone(_ db: OpaquePointer, _ statement: OpaquePointer) throws {
    let code = sqlite3_step(statement)
    guard code == SQLITE_DONE else {
        throw ClipError(sqlErrorMessage(db, "SQLite 写入失败"))
    }
}

private func sqlScalarInt(_ db: OpaquePointer, _ sql: String) throws -> Int64 {
    let statement = try sqlPrepare(db, sql)
    defer { sqlite3_finalize(statement) }
    let code = sqlite3_step(statement)
    guard code == SQLITE_ROW else {
        if code == SQLITE_DONE { return 0 }
        throw ClipError(sqlErrorMessage(db, "SQLite 查询失败"))
    }
    return sqlColumnInt(statement, 0)
}

private func readItemRow(_ statement: OpaquePointer) -> ItemRow {
    let metaText = sqlColumnText(statement, 11)
    let meta = metaText.flatMap { try? JSONDecoder().decode(ItemMeta.self, from: Data($0.utf8)) }
    return ItemRow(
        id: sqlColumnInt(statement, 0),
        kind: sqlColumnText(statement, 1) ?? "",
        text: sqlColumnText(statement, 2),
        plainText: sqlColumnText(statement, 3),
        preview: sqlColumnText(statement, 4) ?? "",
        hash: sqlColumnText(statement, 5) ?? "",
        blobPath: sqlColumnText(statement, 6),
        thumbPath: sqlColumnText(statement, 7),
        sourceBundle: sqlColumnText(statement, 8),
        sourceName: sqlColumnText(statement, 9),
        sourceIcon: sqlColumnText(statement, 10),
        meta: meta,
        pinned: sqlColumnInt(statement, 12) != 0,
        truncated: sqlColumnInt(statement, 13) != 0,
        byteSize: UInt64(max(0, sqlColumnInt(statement, 14))),
        createdAt: sqlColumnInt(statement, 15),
        updatedAt: sqlColumnInt(statement, 16)
    )
}

private func likePattern(_ query: String) -> String {
    var out = "%"
    for character in query {
        switch character {
        case "\\", "%", "_":
            out.append("\\")
            out.append(character)
        default:
            out.append(character)
        }
    }
    out.append("%")
    return out
}

/// 应用数据只在本机 `~/Library/Application Support/soul-clip/`（或 SOUL_APP_DATA_DIR 覆盖）。
public final class ClipboardStore: @unchecked Sendable {
    public let directory: URL
    private let fileManager = FileManager.default

    public var databaseURL: URL {
        directory.appendingPathComponent("soul-clip.db")
    }

    public var imagesURL: URL {
        directory.appendingPathComponent("images", isDirectory: true)
    }

    public var thumbsURL: URL {
        directory.appendingPathComponent("thumbs", isDirectory: true)
    }

    public static func openDefault() throws -> ClipboardStore {
        if let override = ProcessInfo.processInfo.environment["SOUL_APP_DATA_DIR"],
           !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return try ClipboardStore(directory: URL(fileURLWithPath: override, isDirectory: true))
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let url = home
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("soul-clip", isDirectory: true)
        return try ClipboardStore(directory: url)
    }

    public init(directory: URL) throws {
        self.directory = directory
        try createPrivateDirectory(directory)
        try createPrivateDirectory(imagesURL)
        try createPrivateDirectory(thumbsURL)
        try withDB { db in
            try migrate(db)
        }
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: databaseURL.path)
    }

    private func createPrivateDirectory(_ url: URL) throws {
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private func openDatabase() throws -> OpaquePointer {
        var db: OpaquePointer?
        let code = sqlite3_open_v2(
            databaseURL.path,
            &db,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard code == SQLITE_OK, let db else {
            let message = sqlErrorMessage(db, "无法打开数据库")
            if let db {
                sqlite3_close(db)
            }
            throw ClipError(message)
        }
        sqlite3_busy_timeout(db, 5000)
        do {
            try sqlExec(
                db,
                "PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON;"
            )
        } catch {
            sqlite3_close(db)
            throw error
        }
        return db
    }

    private func withDB<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        return try body(db)
    }

    private func migrate(_ db: OpaquePointer) throws {
        try sqlExec(
            db,
            """
            CREATE TABLE IF NOT EXISTS migrations (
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
            );
            """
        )
        let current = try sqlScalarInt(db, "SELECT COALESCE(MAX(version), 0) FROM migrations")
        if current > 2 {
            throw ClipError("数据库版本 \(current) 高于本程序支持的 2；未修改")
        }
        if current < 1 {
            let excluded = (try? String(
                data: JSONEncoder().encode(defaultExcludedAppsMacOS()),
                encoding: .utf8
            )) ?? "[]"
            let defaults: [(String, String)] = [
                ("excluded_apps", excluded),
                ("capacity_items", String(defaultCapacityItems)),
                ("capacity_bytes", String(defaultCapacityBytes)),
                ("hotkey", defaultHotkeyMacOS),
                ("paused_until", "0"),
            ]
            try sqlExec(db, "BEGIN IMMEDIATE")
            do {
                let statement = try sqlPrepare(
                    db,
                    "INSERT INTO migrations(version, applied_at) VALUES (1, ?1)"
                )
                defer { sqlite3_finalize(statement) }
                sqlBind(statement, 1, nowSecs())
                try sqlStepDone(db, statement)
                for (key, value) in defaults {
                    let insert = try sqlPrepare(
                        db,
                        "INSERT OR IGNORE INTO settings(key, value) VALUES (?1, ?2)"
                    )
                    defer { sqlite3_finalize(insert) }
                    sqlBind(insert, 1, key)
                    sqlBind(insert, 2, value)
                    try sqlStepDone(db, insert)
                }
                try sqlExec(db, "COMMIT")
            } catch {
                _ = try? sqlExec(db, "ROLLBACK")
                throw error
            }
        }
        if current < 2 {
            // 排序序号：同一秒内 A → B → 再复制 A 时，只有单调递增的 touch_seq
            // 才能保证去重后的 A 一定排到最前（updated_at 只有秒级，id 又不变）。
            try sqlExec(db, "BEGIN IMMEDIATE")
            do {
                try sqlExec(
                    db,
                    """
                    ALTER TABLE items ADD COLUMN touch_seq INTEGER NOT NULL DEFAULT 0;
                    CREATE INDEX IF NOT EXISTS idx_items_touch
                      ON items(pinned DESC, touch_seq DESC);
                    """
                )
                let statement = try sqlPrepare(
                    db,
                    "INSERT INTO migrations(version, applied_at) VALUES (2, ?1)"
                )
                defer { sqlite3_finalize(statement) }
                sqlBind(statement, 1, nowSecs())
                try sqlStepDone(db, statement)
                try sqlExec(db, "COMMIT")
            } catch {
                _ = try? sqlExec(db, "ROLLBACK")
                throw error
            }
        }
    }

    // MARK: - Settings

    private func setting(_ db: OpaquePointer, _ key: String) -> String? {
        guard let statement = try? sqlPrepare(db, "SELECT value FROM settings WHERE key = ?1") else {
            return nil
        }
        defer { sqlite3_finalize(statement) }
        sqlBind(statement, 1, key)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return sqlColumnText(statement, 0)
    }

    private func writeSetting(_ db: OpaquePointer, _ key: String, _ value: String) throws {
        let statement = try sqlPrepare(
            db,
            "INSERT INTO settings(key, value) VALUES (?1, ?2) ON CONFLICT(key) DO UPDATE SET value = excluded.value"
        )
        defer { sqlite3_finalize(statement) }
        sqlBind(statement, 1, key)
        sqlBind(statement, 2, value)
        try sqlStepDone(db, statement)
    }

    private func settingInt(_ db: OpaquePointer, _ key: String, _ fallback: Int64) -> Int64 {
        Int64(setting(db, key) ?? "") ?? fallback
    }

    public func settingString(_ key: String) throws -> String? {
        try withDB { db in setting(db, key) }
    }

    public func setSettingString(_ key: String, _ value: String) throws {
        try withDB { db in try writeSetting(db, key, value) }
    }

    public func excludedApps() throws -> [String] {
        try withDB { db in
            // 只有“没有这个设置”才回退默认名单；显式保存的空数组必须原样返回，
            // 否则用户永远无法清空排除名单。
            guard let raw = setting(db, "excluded_apps") else {
                return defaultExcludedAppsMacOS()
            }
            guard let decoded = try? JSONDecoder().decode([String].self, from: Data(raw.utf8)) else {
                return defaultExcludedAppsMacOS()
            }
            return decoded
        }
    }

    public func setExcludedApps(_ apps: [String]) throws -> [String] {
        var seen = Set<String>()
        var cleaned: [String] = []
        for app in apps {
            let value = app.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.isEmpty { continue }
            if value.count > 80 {
                throw ClipError("排除应用名过长：\(value)")
            }
            let key = value.lowercased()
            if seen.insert(key).inserted {
                cleaned.append(value)
            }
        }
        let raw = (try? String(data: JSONEncoder().encode(cleaned), encoding: .utf8)) ?? "[]"
        try withDB { db in try writeSetting(db, "excluded_apps", raw) }
        return cleaned
    }

    public func hotkey() throws -> String {
        try withDB { db in setting(db, "hotkey") ?? defaultHotkeyMacOS }
    }

    public func setHotkey(_ hotkey: String) throws {
        let value = hotkey.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty || value.count > 64 {
            throw ClipError("快捷键不能为空且不能超过 64 个字符")
        }
        try withDB { db in try writeSetting(db, "hotkey", value) }
    }

    public func capacityItems() throws -> Int64 {
        try withDB { db in max(1, settingInt(db, "capacity_items", defaultCapacityItems)) }
    }

    public func capacityBytes() throws -> Int64 {
        try withDB { db in max(1024, settingInt(db, "capacity_bytes", defaultCapacityBytes)) }
    }

    // MARK: - Pause

    public func pauseFor(minutes: Int64) throws -> PauseInfo {
        guard (1...7 * 24 * 60).contains(minutes) else {
            throw ClipError("暂停分钟数必须在 1–10080 之间")
        }
        let until = nowSecs() + minutes * 60
        try withDB { db in try writeSetting(db, "paused_until", String(until)) }
        return PauseInfo(paused: true, pausedUntil: until, untilRestart: false)
    }

    public func pauseUntilRestart() throws -> PauseInfo {
        try withDB { db in try writeSetting(db, "paused_until", "-1") }
        return PauseInfo(paused: true, pausedUntil: nil, untilRestart: true)
    }

    public func resume() throws -> PauseInfo {
        try withDB { db in try writeSetting(db, "paused_until", "0") }
        return PauseInfo(paused: false, pausedUntil: nil, untilRestart: false)
    }

    public func pauseInfo() throws -> PauseInfo {
        try withDB { db in
            let raw = settingInt(db, "paused_until", 0)
            if raw == -1 {
                return PauseInfo(paused: true, pausedUntil: nil, untilRestart: true)
            }
            if raw > 0 {
                if raw > nowSecs() {
                    return PauseInfo(paused: true, pausedUntil: raw, untilRestart: false)
                }
                try writeSetting(db, "paused_until", "0")
            }
            return PauseInfo(paused: false, pausedUntil: nil, untilRestart: false)
        }
    }

    public func clearUntilRestartPause() throws {
        try withDB { db in
            if settingInt(db, "paused_until", 0) == -1 {
                try writeSetting(db, "paused_until", "0")
            }
        }
    }

    // MARK: - Items

    private func privateWrite(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func writeImageFiles(_ item: NewItem) throws -> (String?, String?) {
        guard let png = item.imagePng else { return (nil, nil) }
        let blob = imagesURL.appendingPathComponent("\(item.hash).png")
        if !fileManager.fileExists(atPath: blob.path) {
            try privateWrite(png, to: blob)
        }
        let thumb = thumbsURL.appendingPathComponent("\(item.hash).png")
        if !fileManager.fileExists(atPath: thumb.path), let thumbnail = makeThumbnailPNG(png) {
            try? privateWrite(thumbnail, to: thumb)
        }
        return ("images/\(item.hash).png", "thumbs/\(item.hash).png")
    }

    private func removeFiles(for row: ItemRow) {
        for relative in [row.blobPath, row.thumbPath].compactMap({ $0 }) {
            try? fileManager.removeItem(at: directory.appendingPathComponent(relative))
        }
    }

    private func row(byHash hash: String, db: OpaquePointer) throws -> ItemRow? {
        let statement = try sqlPrepare(
            db,
            "SELECT \(selectColumns) FROM items WHERE hash = ?1"
        )
        defer { sqlite3_finalize(statement) }
        sqlBind(statement, 1, hash)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return readItemRow(statement)
    }

    @discardableResult
    func insert(_ item: NewItem, now: Int64 = nowSecs()) throws -> ItemRow {
        try withDB { db in
            let (blobPath, thumbPath) = try writeImageFiles(item)
            let metaText: String? = item.meta.flatMap {
                try? String(data: JSONEncoder().encode($0), encoding: .utf8)
            }
            try sqlExec(db, "BEGIN IMMEDIATE")
            let storedRow: ItemRow
            do {
                let statement = try sqlPrepare(
                    db,
                    """
                    INSERT INTO items (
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
                      touch_seq = excluded.touch_seq
                    """
                )
                defer { sqlite3_finalize(statement) }
                sqlBind(statement, 1, item.kind)
                sqlBind(statement, 2, item.text)
                sqlBind(statement, 3, item.plainText)
                sqlBind(statement, 4, item.preview)
                sqlBind(statement, 5, item.hash)
                sqlBind(statement, 6, blobPath)
                sqlBind(statement, 7, thumbPath)
                sqlBind(statement, 8, item.source.bundle)
                sqlBind(statement, 9, item.source.name)
                sqlBind(statement, 10, item.source.icon)
                sqlBind(statement, 11, metaText)
                sqlBind(statement, 12, item.truncated ? 1 : 0)
                sqlBind(statement, 13, Int64(clamping: item.byteSize))
                sqlBind(statement, 14, now)
                try sqlStepDone(db, statement)
                guard let inserted = try row(byHash: item.hash, db: db) else {
                    throw ClipError("读回新条目失败")
                }
                storedRow = inserted
                try sqlExec(db, "COMMIT")
            } catch {
                _ = try? sqlExec(db, "ROLLBACK")
                throw error
            }
            try prune(db)
            return storedRow
        }
    }

    public func list(
        query: String?,
        kind: String?,
        limit: Int = 120,
        offset: Int = 0
    ) throws -> (items: [ItemSummary], total: Int) {
        try withDB { db in
            let trimmedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines)
            let needle = (trimmedQuery?.isEmpty ?? true) ? nil : trimmedQuery
            let kindFilter = kind?.trimmingCharacters(in: .whitespacesAndNewlines)

            var whereClause = " WHERE 1 = 1"
            switch kindFilter {
            case "rich": whereClause += " AND kind IN ('rtf', 'html')"
            case "text": whereClause += " AND kind = 'text'"
            case "rtf": whereClause += " AND kind = 'rtf'"
            case "html": whereClause += " AND kind = 'html'"
            case "image": whereClause += " AND kind = 'image'"
            case "file": whereClause += " AND kind = 'file'"
            case .some: whereClause += " AND 1 = 0"
            case .none: break
            }
            var values: [String] = []
            if let needle {
                whereClause += """
                 AND (
                   LOWER(COALESCE(preview, '')) LIKE ? ESCAPE '\\'
                   OR LOWER(COALESCE(text, '')) LIKE ? ESCAPE '\\'
                   OR LOWER(COALESCE(plain_text, '')) LIKE ? ESCAPE '\\'
                   OR LOWER(COALESCE(source_name, '')) LIKE ? ESCAPE '\\'
                   OR LOWER(COALESCE(source_bundle, '')) LIKE ? ESCAPE '\\'
                 )
                """
                let pattern = likePattern(needle.lowercased())
                values = Array(repeating: pattern, count: 5)
            }

            let total: Int
            do {
                let statement = try sqlPrepare(db, "SELECT COUNT(*) FROM items\(whereClause)")
                defer { sqlite3_finalize(statement) }
                for (index, value) in values.enumerated() {
                    sqlBind(statement, Int32(index + 1), value)
                }
                guard sqlite3_step(statement) == SQLITE_ROW else {
                    throw ClipError("查询总数失败")
                }
                total = Int(sqlColumnInt(statement, 0))
            }

            let safeLimit = Int64(min(max(limit, 1), 500))
            let safeOffset = Int64(max(offset, 0))
            let sql = """
                SELECT \(selectColumns) FROM items\(whereClause)
                ORDER BY pinned DESC, touch_seq DESC, updated_at DESC, id DESC LIMIT ? OFFSET ?
                """
            let statement = try sqlPrepare(db, sql)
            defer { sqlite3_finalize(statement) }
            var bindIndex: Int32 = 1
            for value in values {
                sqlBind(statement, bindIndex, value)
                bindIndex += 1
            }
            sqlBind(statement, bindIndex, safeLimit)
            sqlBind(statement, bindIndex + 1, safeOffset)
            var rows: [ItemRow] = []
            while true {
                let code = sqlite3_step(statement)
                if code == SQLITE_ROW {
                    rows.append(readItemRow(statement))
                } else if code == SQLITE_DONE {
                    break
                } else {
                    throw ClipError(sqlErrorMessage(db, "查询条目失败"))
                }
            }
            return (rows.map(\.summary), total)
        }
    }

    func get(_ id: Int64) throws -> ItemRow? {
        try withDB { db in
            let statement = try sqlPrepare(
                db,
                "SELECT \(selectColumns) FROM items WHERE id = ?1"
            )
            defer { sqlite3_finalize(statement) }
            sqlBind(statement, 1, id)
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return readItemRow(statement)
        }
    }

    func detail(_ id: Int64) throws -> ItemDetail {
        guard let row = try get(id) else {
            throw ClipError("条目 \(id) 不存在")
        }
        return row.detail
    }

    public func thumbnailPNG(for id: Int64) throws -> Data? {
        try withDB { db in
            let statement = try sqlPrepare(db, "SELECT thumb_path FROM items WHERE id = ?1")
            defer { sqlite3_finalize(statement) }
            sqlBind(statement, 1, id)
            guard sqlite3_step(statement) == SQLITE_ROW, let relative = sqlColumnText(statement, 0) else {
                return nil
            }
            return try? Data(contentsOf: directory.appendingPathComponent(relative))
        }
    }

    public func setPinned(id: Int64, pinned: Bool) throws {
        try withDB { db in
            let statement = try sqlPrepare(db, "UPDATE items SET pinned = ?1 WHERE id = ?2")
            defer { sqlite3_finalize(statement) }
            sqlBind(statement, 1, pinned ? 1 : 0)
            sqlBind(statement, 2, id)
            try sqlStepDone(db, statement)
            if sqlite3_changes(db) == 0 {
                throw ClipError("条目 \(id) 不存在")
            }
        }
    }

    public func delete(id: Int64) throws -> Bool {
        guard let row = try get(id) else { return false }
        try withDB { db in
            let statement = try sqlPrepare(db, "DELETE FROM items WHERE id = ?1")
            defer { sqlite3_finalize(statement) }
            sqlBind(statement, 1, id)
            try sqlStepDone(db, statement)
        }
        removeFiles(for: row)
        return true
    }

    public func clear() throws -> ClearReport {
        let result: (ids: [Int64], rows: [ItemRow]) = try withDB { db in
            var rows: [ItemRow] = []
            let select = try sqlPrepare(
                db,
                "SELECT \(selectColumns) FROM items WHERE pinned = 0"
            )
            defer { sqlite3_finalize(select) }
            while true {
                let code = sqlite3_step(select)
                if code == SQLITE_ROW {
                    rows.append(readItemRow(select))
                } else if code == SQLITE_DONE {
                    break
                } else {
                    throw ClipError(sqlErrorMessage(db, "查询可清空条目失败"))
                }
            }
            try sqlExec(db, "DELETE FROM items WHERE pinned = 0")
            return (rows.map(\.id), rows)
        }
        for row in result.rows {
            removeFiles(for: row)
        }
        return ClearReport(
            version: reportVersion,
            deleted: result.ids.count,
            keptPinned: true
        )
    }

    public func count() throws -> Int {
        try withDB { db in Int(try sqlScalarInt(db, "SELECT COUNT(*) FROM items")) }
    }

    public func countsByKind() throws -> [String: Int] {
        try withDB { db in
            let statement = try sqlPrepare(db, "SELECT kind, COUNT(*) FROM items GROUP BY kind")
            defer { sqlite3_finalize(statement) }
            var counts: [String: Int] = [:]
            while true {
                let code = sqlite3_step(statement)
                if code == SQLITE_ROW {
                    counts[sqlColumnText(statement, 0) ?? ""] = Int(sqlColumnInt(statement, 1))
                } else if code == SQLITE_DONE {
                    break
                } else {
                    throw ClipError(sqlErrorMessage(db, "查询类型计数失败"))
                }
            }
            return counts
        }
    }

    private func directorySize(_ url: URL) -> UInt64 {
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values?.isRegularFile == true {
                total &+= UInt64(max(0, values?.fileSize ?? 0))
            }
        }
        return total
    }

    /// 容量只统计“活数据”：行内实际保存的字节，加上仍被引用的图片与缩略图。
    ///
    /// 不能把 SQLite 主库 / WAL / SHM 的文件大小算进容量：DELETE 不会立刻把页还给
    /// 文件系统（默认 auto_vacuum=0，VACUUM 不能在事务里跑，WAL 下还要 checkpoint），
    /// 若按文件大小淘汰，删完指标不降，循环会把所有非固定项删光，新条目也会立刻被删。
    private func storedContentBytes(_ db: OpaquePointer) throws -> UInt64 {
        let sql = """
            SELECT COALESCE(SUM(
              LENGTH(CAST(COALESCE(text, '') AS BLOB)) +
              LENGTH(CAST(COALESCE(plain_text, '') AS BLOB)) +
              LENGTH(CAST(COALESCE(preview, '') AS BLOB)) +
              LENGTH(CAST(COALESCE(source_bundle, '') AS BLOB)) +
              LENGTH(CAST(COALESCE(source_name, '') AS BLOB)) +
              LENGTH(CAST(COALESCE(source_icon, '') AS BLOB)) +
              LENGTH(CAST(COALESCE(meta, '') AS BLOB))
            ), 0) FROM items
            """
        return UInt64(max(0, try sqlScalarInt(db, sql)))
    }

    private func usageBytes(_ db: OpaquePointer) throws -> UInt64 {
        try storedContentBytes(db)
            + directorySize(imagesURL)
            + directorySize(thumbsURL)
    }

    public func usageBytes() -> UInt64 {
        ((try? withDB { db in try usageBytes(db) }) ?? 0)
    }

    private func prune(_ db: OpaquePointer) throws {
        let capItems = max(1, settingInt(db, "capacity_items", defaultCapacityItems))
        let capBytes = max(1024, settingInt(db, "capacity_bytes", defaultCapacityBytes))
        while true {
            let count = try sqlScalarInt(db, "SELECT COUNT(*) FROM items")
            let overCount = count > capItems
            let overBytes = try usageBytes(db) > UInt64(capBytes)
            if !overCount && !overBytes {
                break
            }
            let statement = try sqlPrepare(
                db,
                "SELECT \(selectColumns) FROM items WHERE pinned = 0 ORDER BY touch_seq ASC, updated_at ASC, id ASC LIMIT 1"
            )
            let code = sqlite3_step(statement)
            guard code == SQLITE_ROW else {
                sqlite3_finalize(statement)
                if code == SQLITE_DONE { break }
                throw ClipError(sqlErrorMessage(db, "选择淘汰条目失败"))
            }
            let row = readItemRow(statement)
            sqlite3_finalize(statement)
            let delete = try sqlPrepare(db, "DELETE FROM items WHERE id = ?1")
            sqlBind(delete, 1, row.id)
            try sqlStepDone(db, delete)
            sqlite3_finalize(delete)
            removeFiles(for: row)
        }
    }

    // MARK: - Open requests

    public func enqueueOpen(query: String?, selectId: Int64?) throws {
        let payload = String(
            data: try JSONEncoder().encode(OpenRequest(query: query, selectId: selectId)),
            encoding: .utf8
        ) ?? "{}"
        try withDB { db in
            let statement = try sqlPrepare(
                db,
                "INSERT INTO requests(kind, payload, created_at, consumed_at) VALUES ('open', ?1, ?2, NULL)"
            )
            defer { sqlite3_finalize(statement) }
            sqlBind(statement, 1, payload)
            sqlBind(statement, 2, nowSecs())
            try sqlStepDone(db, statement)
        }
    }

    public func hasPendingOpen() throws -> Bool {
        try withDB { db in
            try sqlScalarInt(
                db,
                "SELECT COUNT(*) FROM requests WHERE kind = 'open' AND consumed_at IS NULL"
            ) > 0
        }
    }

    public func takeOpenRequests() throws -> [OpenRequest] {
        try withDB { db in
            try sqlExec(db, "BEGIN IMMEDIATE")
            do {
                let select = try sqlPrepare(
                    db,
                    "SELECT id, COALESCE(payload, '') FROM requests WHERE kind = 'open' AND consumed_at IS NULL ORDER BY id ASC LIMIT 20"
                )
                defer { sqlite3_finalize(select) }
                var pending: [(Int64, String)] = []
                while true {
                    let code = sqlite3_step(select)
                    if code == SQLITE_ROW {
                        pending.append((sqlColumnInt(select, 0), sqlColumnText(select, 1) ?? ""))
                    } else if code == SQLITE_DONE {
                        break
                    } else {
                        throw ClipError(sqlErrorMessage(db, "查询打开请求失败"))
                    }
                }
                let now = nowSecs()
                for (id, _) in pending {
                    let update = try sqlPrepare(
                        db,
                        "UPDATE requests SET consumed_at = ?1 WHERE id = ?2"
                    )
                    sqlBind(update, 1, now)
                    sqlBind(update, 2, id)
                    try sqlStepDone(db, update)
                    sqlite3_finalize(update)
                }
                let cleanup = try sqlPrepare(
                    db,
                    "DELETE FROM requests WHERE consumed_at IS NOT NULL AND consumed_at < ?1"
                )
                sqlBind(cleanup, 1, now - 86_400)
                try sqlStepDone(db, cleanup)
                sqlite3_finalize(cleanup)
                try sqlExec(db, "COMMIT")
                return pending.compactMap { _, payload in
                    guard let data = payload.data(using: .utf8),
                          let request = try? JSONDecoder().decode(OpenRequest.self, from: data) else {
                        return OpenRequest(query: payload.isEmpty ? nil : payload, selectId: nil)
                    }
                    let query = request.query?.trimmingCharacters(in: .whitespacesAndNewlines)
                    return OpenRequest(
                        query: (query?.isEmpty ?? true) ? nil : query,
                        selectId: request.selectId
                    )
                }
            } catch {
                _ = try? sqlExec(db, "ROLLBACK")
                throw error
            }
        }
    }

    // MARK: - GUI single instance

    public func tryGuiLock() throws -> GuiLock? {
        let path = directory.appendingPathComponent("gui.lock").path
        let descriptor = Darwin.open(path, O_CREAT | O_RDWR, 0o600)
        if descriptor < 0 {
            throw ClipError("打开 GUI 锁失败：\(String(cString: strerror(errno)))")
        }
        if flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            Darwin.close(descriptor)
            if errno == EWOULDBLOCK || errno == EAGAIN {
                return nil
            }
            throw ClipError("检查 GUI 单例失败：\(String(cString: strerror(errno)))")
        }
        _ = ftruncate(descriptor, 0)
        let pid = "\(getpid())\n"
        _ = pid.withCString { Darwin.write(descriptor, $0, strlen($0)) }
        return GuiLock(descriptor: descriptor)
    }

    // MARK: - Status & builders

    public func status(
        secureInput: Bool,
        accessibility: Bool,
        hotkeyRegistered: Bool
    ) throws -> StatusReport {
        let pause = try pauseInfo()
        let count = try count()
        let hotkey = try hotkey()
        let excluded = try excludedApps()
        let capItems = try capacityItems()
        let capBytes = try capacityBytes()
        return StatusReport(
            version: reportVersion,
            app: "soul 粘贴板",
            id: "soul-clip",
            platform: "darwin",
            versionString: AppVersion.value,
            dataDir: directory.path,
            count: count,
            paused: pause.paused,
            pausedUntil: pause.pausedUntil,
            untilRestart: pause.untilRestart,
            secureInput: secureInput,
            accessibility: accessibility,
            hotkey: hotkey,
            hotkeyRegistered: hotkeyRegistered,
            capacityItems: capItems,
            capacityBytes: capBytes,
            usageBytes: usageBytes(),
            excludedApps: excluded
        )
    }

    static func newTextItem(_ text: String, sourceName: String) -> NewItem {
        let (stored, truncated) = truncateForStorage(text)
        return NewItem(
            kind: "text",
            text: stored,
            plainText: stored,
            preview: previewText(stored),
            hash: sha256Hex(Data("text\u{1e}\(text)".utf8)),
            imagePng: nil,
            files: nil,
            meta: nil,
            byteSize: UInt64(text.utf8.count),
            truncated: truncated,
            source: Source(bundle: nil, name: sourceName, icon: nil)
        )
    }

    static func newFileItem(paths: [String], sourceName: String) throws -> NewItem {
        let facts = inspectFiles(paths)
        if facts.count == 0 {
            throw ClipError("文件路径不能为空")
        }
        let missing = facts.normalized.filter { !FileManager.default.fileExists(atPath: $0) }
        if !missing.isEmpty {
            throw ClipError("文件不存在：\(missing.joined(separator: "、"))")
        }
        return NewItem(
            kind: "file",
            text: facts.filesJson,
            plainText: facts.normalized.joined(separator: "\n"),
            preview: facts.preview,
            hash: facts.hash,
            imagePng: nil,
            files: facts.normalized,
            meta: facts.meta,
            byteSize: facts.size,
            truncated: false,
            source: Source(bundle: nil, name: sourceName, icon: nil)
        )
    }
}

public final class GuiLock {
    private var descriptor: Int32

    init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        if descriptor >= 0 {
            _ = flock(descriptor, LOCK_UN)
            Darwin.close(descriptor)
        }
    }
}
