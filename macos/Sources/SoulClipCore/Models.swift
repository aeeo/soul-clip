import Foundation

public let reportVersion = 1
public let maxTextBytes = 1024 * 1024
public let defaultCapacityItems: Int64 = 500
public let defaultCapacityBytes: Int64 = 200 * 1024 * 1024
public let defaultHotkeyMacOS = "cmd+shift+v"

public struct ClipError: Error, LocalizedError {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? {
        message
    }
}

public struct Source: Codable, Equatable, Sendable {
    public var bundle: String?
    public var name: String?
    public var icon: String?

    public init(bundle: String? = nil, name: String? = nil, icon: String? = nil) {
        self.bundle = bundle
        self.name = name
        self.icon = icon
    }
}

/// 与 Windows 侧 `meta` 对应的三个已知字段；其余 JSON 不参与两端契约。
public struct ItemMeta: Codable, Equatable, Sendable {
    public var width: Int?
    public var height: Int?
    public var files: Int?

    public init(width: Int? = nil, height: Int? = nil, files: Int? = nil) {
        self.width = width
        self.height = height
        self.files = files
    }
}

public struct ItemSummary: Codable, Identifiable, Equatable, Sendable {
    public var id: Int64
    public var kind: String
    public var preview: String
    public var source: Source
    public var pinned: Bool
    public var createdAt: String
    public var updatedAt: String
    public var truncated: Bool
    public var byteSize: UInt64
    public var meta: ItemMeta?
}

public struct ItemDetail: Codable, Sendable {
    public var id: Int64
    public var kind: String
    public var preview: String
    public var source: Source
    public var pinned: Bool
    public var createdAt: String
    public var updatedAt: String
    public var truncated: Bool
    public var byteSize: UInt64
    public var meta: ItemMeta?
    public var hash: String
    public var text: String?
    public var plainText: String?
    public var files: [String]?
    public var imagePath: String?
    public var thumbnailPath: String?
}

public struct ListReport: Codable, Sendable {
    public var version: Int
    public var count: Int
    public var total: Int
    public var paused: Bool
    public var items: [ItemSummary]
}

public struct GetReport: Codable, Sendable {
    public var version: Int
    public var item: ItemDetail
}

public struct PutReport: Codable, Sendable {
    public var version: Int
    public var item: ItemDetail
}

public struct ClearReport: Codable, Sendable {
    public var version: Int
    public var deleted: Int
    public var keptPinned: Bool
}

public struct PauseInfo: Codable, Equatable, Sendable {
    public var paused: Bool
    public var pausedUntil: Int64?
    public var untilRestart: Bool
}

public struct StatusReport: Codable, Sendable {
    public var version: Int
    public var app: String
    public var id: String
    public var platform: String
    public var versionString: String
    public var dataDir: String
    public var count: Int
    public var paused: Bool
    public var pausedUntil: Int64?
    public var untilRestart: Bool
    public var secureInput: Bool
    public var accessibility: Bool
    public var hotkey: String
    public var hotkeyRegistered: Bool
    public var capacityItems: Int64
    public var capacityBytes: Int64
    public var usageBytes: UInt64
    public var excludedApps: [String]
}

public struct ErrorReport: Codable, Sendable {
    public var version: Int
    public var error: ErrorDetail
}

public struct ErrorDetail: Codable, Sendable {
    public var code: String
    public var reason: String
}

public struct OpenRequest: Codable, Equatable, Sendable {
    public var query: String?
    public var selectId: Int64?

    enum CodingKeys: String, CodingKey {
        case query
        case selectId = "select"
    }

    public init(query: String? = nil, selectId: Int64? = nil) {
        self.query = query
        self.selectId = selectId
    }
}

/// SQLite 内部行；不直接编码给 CLI/MCP。
struct ItemRow {
    var id: Int64
    var kind: String
    var text: String?
    var plainText: String?
    var preview: String
    var hash: String
    var blobPath: String?
    var thumbPath: String?
    var sourceBundle: String?
    var sourceName: String?
    var sourceIcon: String?
    var meta: ItemMeta?
    var pinned: Bool
    var truncated: Bool
    var byteSize: UInt64
    var createdAt: Int64
    var updatedAt: Int64

    var source: Source {
        Source(bundle: sourceBundle, name: sourceName, icon: sourceIcon)
    }

    var summary: ItemSummary {
        ItemSummary(
            id: id,
            kind: kind,
            preview: preview,
            source: source,
            pinned: pinned,
            createdAt: isoTime(createdAt),
            updatedAt: isoTime(updatedAt),
            truncated: truncated,
            byteSize: byteSize,
            meta: meta
        )
    }

    var files: [String]? {
        guard kind == "file", let text else { return nil }
        return try? JSONDecoder().decode([String].self, from: Data(text.utf8))
    }

    var detail: ItemDetail {
        ItemDetail(
            id: id,
            kind: kind,
            preview: preview,
            source: source,
            pinned: pinned,
            createdAt: isoTime(createdAt),
            updatedAt: isoTime(updatedAt),
            truncated: truncated,
            byteSize: byteSize,
            meta: meta,
            hash: hash,
            text: text,
            plainText: plainText,
            files: files,
            imagePath: blobPath,
            thumbnailPath: thumbPath
        )
    }
}

/// 采集层传给 Store 的新条目；落盘/去重规则由 Store 统一执行。
struct NewItem {
    var kind: String
    var text: String?
    var plainText: String?
    var preview: String
    var hash: String
    var imagePng: Data?
    var files: [String]?
    var meta: ItemMeta?
    var byteSize: UInt64
    var truncated: Bool
    var source: Source
}
