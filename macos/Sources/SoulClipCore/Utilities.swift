import AppKit
import CryptoKit
import Foundation
import ImageIO

func nowSecs() -> Int64 {
    Int64(Date().timeIntervalSince1970)
}

func isoTime(_ seconds: Int64) -> String {
    let date = Date(timeIntervalSince1970: TimeInterval(seconds))
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.string(from: date)
}

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func collapseWhitespace(_ text: String) -> String {
    text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
}

func previewText(_ text: String) -> String {
    let line = String(collapseWhitespace(text).prefix(120))
    return line.isEmpty ? "（空白）" : line
}

/// 单条文本上限 1 MiB；在 UTF-8 字符边界截断。
func truncateForStorage(_ text: String) -> (String, Bool) {
    let data = Data(text.utf8)
    guard data.count > maxTextBytes else {
        return (text, false)
    }
    var boundary = maxTextBytes
    while boundary > 0 && !isUTF8Boundary(data, boundary) {
        boundary -= 1
    }
    let stored = String(data: data.prefix(boundary), encoding: .utf8) ?? ""
    return (stored, true)
}

private func isUTF8Boundary(_ data: Data, _ index: Int) -> Bool {
    guard index < data.count else { return true }
    return (data[index] & 0b1100_0000) != 0b1000_0000
}

private func decodeEntities(_ text: String) -> String {
    text
        .replacingOccurrences(of: "&nbsp;", with: " ")
        .replacingOccurrences(of: "&amp;", with: "&")
        .replacingOccurrences(of: "&lt;", with: "<")
        .replacingOccurrences(of: "&gt;", with: ">")
        .replacingOccurrences(of: "&quot;", with: "\"")
        .replacingOccurrences(of: "&#39;", with: "'")
        .replacingOccurrences(of: "&apos;", with: "'")
}

func htmlToPlain(_ html: String) -> String {
    var text = html
    text = text.replacingOccurrences(
        of: "(?is)<script[^>]*>.*?</script>",
        with: " ",
        options: .regularExpression
    )
    text = text.replacingOccurrences(
        of: "(?is)<style[^>]*>.*?</style>",
        with: " ",
        options: .regularExpression
    )
    text = text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
    return collapseWhitespace(decodeEntities(text))
}

func rtfToPlain(_ rtf: String) -> String {
    if let data = rtf.data(using: .utf8),
       let attributed = try? NSAttributedString(
           data: data,
           options: [.documentType: NSAttributedString.DocumentType.rtf],
           documentAttributes: nil
       ) {
        return collapseWhitespace(attributed.string)
    }
    return collapseWhitespace(rtf)
}

func normalizeFilePath(_ raw: String) -> String {
    var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
        value = String(value.dropFirst().dropLast())
    }
    if value.hasPrefix("file://"), let url = URL(string: value), url.isFileURL {
        return url.path
    }
    return value
}

struct FileFacts {
    var hash: String
    var size: UInt64
    var count: Int
    var preview: String
    var meta: ItemMeta
    var normalized: [String]
    var filesJson: String
}

func inspectFiles(_ rawPaths: [String]) -> FileFacts {
    let normalized = rawPaths.map(normalizeFilePath).filter { !$0.isEmpty }
    let fm = FileManager.default
    var hashParts: [String] = []
    var size: UInt64 = 0
    for path in normalized {
        let attributes = try? fm.attributesOfItem(atPath: path)
        let length = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
        let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let millis = Int64(modified * 1000)
        size &+= length
        hashParts.append("\(path)\u{1f}\(length)\u{1f}\(millis)")
    }
    let sorted = hashParts.sorted()
    let payload = "file\u{1e}" + sorted.joined(separator: "\u{1e}")
    let hash = sha256Hex(Data(payload.utf8))
    let count = normalized.count
    let first = normalized.first.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "文件"
    let preview = previewText(count > 1 ? "\(first) 等 \(count) 个文件" : first)
    let filesJson = (try? String(data: JSONEncoder().encode(normalized), encoding: .utf8)) ?? "[]"
    return FileFacts(
        hash: hash,
        size: size,
        count: count,
        preview: preview,
        meta: ItemMeta(files: count),
        normalized: normalized,
        filesJson: filesJson
    )
}

func isAppExcluded(source: Source, excluded: [String]) -> Bool {
    func normalize(_ value: String) -> String {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasSuffix(".exe") {
            text.removeLast(4)
        }
        return text
    }
    let candidates = [source.bundle, source.name].compactMap { $0 }.map(normalize)
    return excluded.map(normalize).contains { entry in
        !entry.isEmpty && candidates.contains(entry)
    }
}

/// 生成 ≤160px 的 PNG 缩略图；解码失败返回 nil，不阻塞条目落盘。
func makeThumbnailPNG(_ pngData: Data, maxPixel: Int = 160) -> Data? {
    guard let source = CGImageSourceCreateWithData(pngData as CFData, nil) else {
        return nil
    }
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixel,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
        return nil
    }
    let rep = NSBitmapImageRep(cgImage: image)
    return rep.representation(using: .png, properties: [:])
}

/// 把 TIFF/其他 NSBitmapImageRep 数据转成 PNG。
func pngFromBitmapData(_ data: Data) -> Data? {
    guard let rep = NSBitmapImageRep(data: data) else {
        return nil
    }
    return rep.representation(using: .png, properties: [:])
}

func defaultExcludedAppsMacOS() -> [String] {
    [
        "1Password",
        "com.1password.1password",
        "Bitwarden",
        "com.bitwarden.desktop",
        "Keychain Access",
        "com.apple.keychainaccess",
        "KeePassXC",
        "org.keepassxc.keepassxc",
        "KeePass",
        "LastPass",
        "Dashlane",
        "Keeper",
    ]
}

func encodeJSON<T: Encodable>(_ value: T) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let data = try encoder.encode(value)
    guard let text = String(data: data, encoding: .utf8) else {
        throw ClipError("JSON 编码失败")
    }
    return text
}

func errorReport(_ code: String, _ reason: String) -> ErrorReport {
    ErrorReport(version: reportVersion, error: ErrorDetail(code: code, reason: reason))
}
