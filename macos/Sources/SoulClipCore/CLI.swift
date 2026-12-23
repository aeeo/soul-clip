import Foundation

private struct DeleteReport: Codable {
    var version: Int
    var deleted: Bool
    var id: Int64
}

private struct OpenReport: Codable {
    var version: Int
    var opened: Bool
    var queued: Bool
    var launched: Bool
}

private struct PauseReport: Codable {
    var version: Int
    var paused: Bool
    var pausedUntil: Int64?
    var untilRestart: Bool
}

private struct CLIError: Error {
    var code: Int32
    var message: String

    static func usage(_ message: String) -> CLIError {
        CLIError(code: 2, message: message)
    }

    static func failure(_ message: String) -> CLIError {
        CLIError(code: 3, message: message)
    }

    static func notFound(_ message: String) -> CLIError {
        CLIError(code: 4, message: message)
    }
}

private func printJSON<T: Encodable>(_ value: T) throws {
    print(try encodeJSON(value))
}

private func usageText() -> String {
    """
    用法：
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
    所有 --json 报告带 version=1；stdout 只输出 JSON 或人话，日志走 stderr。
    """
}

private func humanList(_ report: ListReport) {
    if report.items.isEmpty {
        print("没有记录")
        return
    }
    for item in report.items {
        let pin = item.pinned ? "★" : " "
        let source = item.source.name ?? item.source.bundle ?? "未知来源"
        let truncated = item.truncated ? " [截断]" : ""
        let idText = String(item.id).padding(toLength: 6, withPad: " ", startingAt: 0)
        let kindText = item.kind.padding(toLength: 5, withPad: " ", startingAt: 0)
        print("\(pin) \(idText)  \(kindText)  \(item.preview)\(truncated)  — \(source)  (\(item.createdAt))")
    }
    if report.total > report.count {
        print("（显示 \(report.count)/\(report.total) 条）")
    }
    if report.paused {
        print("（记录已暂停）")
    }
}

private func humanItem(_ item: ItemDetail) {
    print("id: \(item.id)")
    print("kind: \(item.kind)")
    print("pinned: \(item.pinned)")
    print("createdAt: \(item.createdAt)")
    print("source: \(item.source.name ?? item.source.bundle ?? "未知")")
    print("preview: \(item.preview)")
    if item.truncated { print("truncated: true") }
    if let text = item.text {
        print("---")
        print(text)
    }
    if let files = item.files {
        print("---")
        for file in files { print(file) }
    }
    if let path = item.imagePath {
        print("image: \(path)")
    }
}

private func parseID(_ value: String?) throws -> Int64 {
    guard let value, let id = Int64(value) else {
        throw CLIError.usage("需要一个条目 id")
    }
    return id
}

private func parseLimit(_ value: String?) throws -> Int {
    guard let value, let limit = Int(value), (1...500).contains(limit) else {
        throw CLIError.usage("--limit 需要 1–500 的整数")
    }
    return limit
}

private func parseOffset(_ value: String?) throws -> Int {
    guard let value, let offset = Int(value), offset >= 0 else {
        throw CLIError.usage("--offset 需要非负整数")
    }
    return offset
}

private func parseKind(_ value: String?) throws -> String {
    guard let value, ["text", "rich", "rtf", "html", "image", "file"].contains(value) else {
        throw CLIError.usage("--kind 只能是 text / rich / rtf / html / image / file")
    }
    return value
}

private struct ListOptions {
    var query: String?
    var kind: String?
    var limit: Int
    var offset: Int
}

private func parseListOptions(_ args: [String], search: Bool) throws -> ListOptions {
    var query: String?
    var kind: String?
    var limit = search ? 100 : 500
    var offset = 0
    var index = 0
    while index < args.count {
        switch args[index] {
        case "--limit":
            index += 1
            limit = try parseLimit(index < args.count ? args[index] : nil)
        case "--offset":
            index += 1
            offset = try parseOffset(index < args.count ? args[index] : nil)
        case "--kind":
            index += 1
            kind = try parseKind(index < args.count ? args[index] : nil)
        case let value where value.hasPrefix("--"):
            throw CLIError.usage("未知参数 \(value)")
        case let value:
            if query == nil {
                query = value
            } else {
                throw CLIError.usage("多余的参数 \(value)")
            }
        }
        index += 1
    }
    if search && query == nil {
        throw CLIError.usage("search 需要一个查询词：soul-clip-cli search <query>")
    }
    return ListOptions(query: query, kind: kind, limit: limit, offset: offset)
}

private func parseDurationMinutes(_ raw: String) throws -> Int64 {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else {
        throw CLIError.usage("--for 需要时长，例如 15m / 1h / 2d")
    }
    var unit = "m"
    var number = text
    if let last = text.last, "smhdSMHD".contains(last) {
        unit = String(last).lowercased()
        number = String(text.dropLast())
    }
    guard let value = Int64(number), value > 0 else {
        throw CLIError.usage("无法解析时长：\(text)")
    }
    let minutes: Int64
    switch unit {
    case "s": minutes = (value + 59) / 60
    case "m": minutes = value
    case "h": minutes = value * 60
    case "d": minutes = value * 24 * 60
    default: throw CLIError.usage("无法解析时长：\(text)")
    }
    guard (1...7 * 24 * 60).contains(minutes) else {
        throw CLIError.usage("暂停时长必须在 1 分钟到 7 天之间")
    }
    return minutes
}

private func readStdin() throws -> String {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    guard let text = String(data: data, encoding: .utf8) else {
        throw CLIError.failure("stdin 不是合法 UTF-8")
    }
    return text
}

private func guiExecutable() -> URL? {
    if let override = ProcessInfo.processInfo.environment["SOUL_CLIP_GUI"] {
        let url = URL(fileURLWithPath: override)
        if FileManager.default.isExecutableFile(atPath: url.path) {
            return url
        }
    }
    guard let current = Bundle.main.executableURL ?? (try? URL(fileURLWithPath: CommandLine.arguments[0])) else {
        return nil
    }
    let sibling = current.deletingLastPathComponent().appendingPathComponent("soul-clip")
    return FileManager.default.isExecutableFile(atPath: sibling.path) ? sibling : nil
}

private func enqueueAndOpen(store: ClipboardStore, query: String?, selectId: Int64?) throws -> Bool {
    try store.enqueueOpen(query: query, selectId: selectId)
    let guiRunning = try guiIsRunning(store)
    if !guiRunning {
        guard let gui = guiExecutable() else {
            throw CLIError.failure("GUI 不在当前目录，请直接打开 soul 粘贴板")
        }
        let process = Process()
        process.executableURL = gui
        process.arguments = []
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return true
    }
    return false
}

/// 短暂拿一次 GUI 锁再释放；返回当前是否已有 GUI 在运行。
private func guiIsRunning(_ store: ClipboardStore) throws -> Bool {
    guard let lock = try store.tryGuiLock() else {
        return true
    }
    _ = lock
    return false
}

private func logError(_ message: String) {
    FileHandle.standardError.write(Data("[soul-clip-cli] \(message)\n".utf8))
}

private func emitError(_ error: CLIError, json: Bool) {
    if json {
        let code = error.code == 2 ? "bad-request" : error.code == 4 ? "not-found" : "failed"
        if let text = try? encodeJSON(errorReport(code, error.message)) {
            print(text)
        }
    }
    logError(error.message)
}

private func withStore<T>(_ body: (ClipboardStore) throws -> T) throws -> T {
    let store = try ClipboardStore.openDefault()
    return try body(store)
}

private func commandStatus(_ store: ClipboardStore, json: Bool) throws -> Int32 {
    let registered = (try? store.settingString("hotkey_registered")) ?? nil
    let status = try store.status(
        secureInput: ClipboardSecurity.isSecureInputEnabled(),
        accessibility: ClipboardSecurity.isAccessibilityTrusted(),
        hotkeyRegistered: registered == "1"
    )
    if json {
        try printJSON(status)
    } else {
        print("soul 粘贴板 \(status.versionString) · \(status.count) 条 · \(status.paused ? "已暂停" : "正在记录")")
        print("数据目录 \(status.dataDir)")
        print("快捷键 \(status.hotkey)（\(status.hotkeyRegistered ? "已注册" : "未确认")）")
        print(
            String(
                format: "容量 %d/%lld 条 · %.1f/%.1f MB",
                status.count, status.capacityItems,
                Double(status.usageBytes) / 1_048_576.0,
                Double(status.capacityBytes) / 1_048_576.0
            )
        )
    }
    return 0
}

private func commandList(_ store: ClipboardStore, args: [String], search: Bool, json: Bool) throws -> Int32 {
    let options = try parseListOptions(args, search: search)
    let (items, total) = try store.list(
        query: options.query,
        kind: options.kind,
        limit: options.limit,
        offset: options.offset
    )
    let report = ListReport(
        version: reportVersion,
        count: items.count,
        total: total,
        paused: try store.pauseInfo().paused,
        items: items
    )
    if json { try printJSON(report) } else { humanList(report) }
    return 0
}

private func commandGet(_ store: ClipboardStore, args: [String], json: Bool) throws -> Int32 {
    let id = try parseID(args.first)
    let item = try store.detail(id)
    if json {
        try printJSON(GetReport(version: reportVersion, item: item))
    } else {
        humanItem(item)
    }
    return 0
}

private func commandPut(_ store: ClipboardStore, args: [String], json: Bool) throws -> Int32 {
    var text: String?
    var stdin = false
    var files: [String] = []
    var reveal = false
    var index = 0
    while index < args.count {
        switch args[index] {
        case "--text":
            index += 1
            guard index < args.count else { throw CLIError.usage("--text 需要内容") }
            if args[index] == "-" {
                stdin = true
            } else {
                text = args[index]
            }
        case "--stdin":
            stdin = true
        case "--file":
            index += 1
            guard index < args.count else { throw CLIError.usage("--file 需要路径") }
            files.append(args[index])
        case "--reveal":
            reveal = true
        case let value:
            throw CLIError.usage("未知参数 \(value)")
        }
        index += 1
    }
    let modes = (text != nil ? 1 : 0) + (stdin ? 1 : 0) + (!files.isEmpty ? 1 : 0)
    if modes != 1 {
        throw CLIError.usage("put 需要且只能给出一种内容：--text / --stdin / --file")
    }
    let item: NewItem
    if files.isEmpty {
        let value = stdin ? try readStdin() : (text ?? "")
        if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw CLIError.usage("不能把空白文本写入剪贴板")
        }
        item = ClipboardStore.newTextItem(value, sourceName: "soul 粘贴板 CLI")
    } else {
        item = try ClipboardStore.newFileItem(paths: files, sourceName: "soul 粘贴板 CLI")
    }
    let row = try store.insert(item)
    do {
        try ClipboardWriter.write(row: row, plainOnly: false, store: store)
    } catch {
        throw CLIError.failure(error.localizedDescription)
    }
    if reveal {
        _ = try enqueueAndOpen(store: store, query: nil, selectId: row.id)
    }
    if json {
        try printJSON(PutReport(version: reportVersion, item: row.detail))
    } else {
        print("已写入剪贴板并存为条目 \(row.id)")
        if reveal { print("已请求打开面板并选中该条") }
    }
    return 0
}

private func commandPin(_ store: ClipboardStore, args: [String], pinned: Bool, json: Bool) throws -> Int32 {
    let id = try parseID(args.first)
    do {
        try store.setPinned(id: id, pinned: pinned)
    } catch {
        throw CLIError.notFound("条目 \(id) 不存在")
    }
    let item = try store.detail(id)
    if json {
        try printJSON(GetReport(version: reportVersion, item: item))
    } else {
        print("\(pinned ? "已固定" : "已取消固定") 条目 \(id)")
    }
    return 0
}

private func commandDelete(_ store: ClipboardStore, args: [String], json: Bool) throws -> Int32 {
    let id = try parseID(args.first)
    guard try store.delete(id: id) else {
        throw CLIError.notFound("条目 \(id) 不存在")
    }
    if json {
        try printJSON(DeleteReport(version: reportVersion, deleted: true, id: id))
    } else {
        print("已删除条目 \(id)")
    }
    return 0
}

private func commandClear(_ store: ClipboardStore, args: [String], json: Bool) throws -> Int32 {
    if !args.contains("--yes") {
        throw CLIError.usage("clear 会删除全部未固定记录；加 --yes 确认")
    }
    let report = try store.clear()
    if json { try printJSON(report) } else { print("已删除 \(report.deleted) 条未固定记录；固定项保留") }
    return 0
}

private func pauseReport(_ info: PauseInfo) -> PauseReport {
    PauseReport(
        version: reportVersion,
        paused: info.paused,
        pausedUntil: info.pausedUntil,
        untilRestart: info.untilRestart
    )
}

private func commandPause(_ store: ClipboardStore, args: [String], json: Bool) throws -> Int32 {
    var untilRestart = false
    var minutes: Int64?
    var index = 0
    while index < args.count {
        switch args[index] {
        case "--until-restart":
            untilRestart = true
        case "--for":
            index += 1
            guard index < args.count else { throw CLIError.usage("--for 需要时长") }
            minutes = try parseDurationMinutes(args[index])
        case let value:
            throw CLIError.usage("未知参数 \(value)")
        }
        index += 1
    }
    if untilRestart && minutes != nil {
        throw CLIError.usage("--for 与 --until-restart 只能选一个")
    }
    let info = untilRestart
        ? try store.pauseUntilRestart()
        : try store.pauseFor(minutes: minutes ?? 15)
    if json {
        try printJSON(pauseReport(info))
    } else if info.untilRestart {
        print("已暂停记录，直到 GUI 重启")
    } else {
        print("已暂停记录 \(minutes ?? 15) 分钟")
    }
    return 0
}

private func commandResume(_ store: ClipboardStore, json: Bool) throws -> Int32 {
    let info = try store.resume()
    if json {
        try printJSON(pauseReport(info))
    } else {
        print("已恢复记录")
    }
    return 0
}

private func commandOpen(_ store: ClipboardStore, args: [String], json: Bool) throws -> Int32 {
    var query: String?
    var index = 0
    while index < args.count {
        if args[index] == "--query" {
            index += 1
            guard index < args.count else { throw CLIError.usage("--query 需要内容") }
            query = args[index]
        } else {
            throw CLIError.usage("未知参数 \(args[index])")
        }
        index += 1
    }
    let launched = try enqueueAndOpen(store: store, query: query, selectId: nil)
    if json {
        try printJSON(OpenReport(version: reportVersion, opened: true, queued: true, launched: launched))
    } else if launched {
        print("已启动 soul 粘贴板并请求打开面板")
    } else {
        print("已请求当前面板打开")
    }
    return 0
}

private func dispatch(_ args: [String], store: ClipboardStore, json: Bool) throws -> Int32 {
    let command = args.first ?? ""
    let rest = Array(args.dropFirst())
    switch command {
    case "status": return try commandStatus(store, json: json)
    case "list": return try commandList(store, args: rest, search: false, json: json)
    case "search": return try commandList(store, args: rest, search: true, json: json)
    case "get": return try commandGet(store, args: rest, json: json)
    case "put": return try commandPut(store, args: rest, json: json)
    case "pin": return try commandPin(store, args: rest, pinned: true, json: json)
    case "unpin": return try commandPin(store, args: rest, pinned: false, json: json)
    case "delete": return try commandDelete(store, args: rest, json: json)
    case "clear": return try commandClear(store, args: rest, json: json)
    case "pause": return try commandPause(store, args: rest, json: json)
    case "resume": return try commandResume(store, json: json)
    case "open": return try commandOpen(store, args: rest, json: json)
    default:
        throw CLIError.usage("未知子命令 \(command)；用 --help 看用法")
    }
}

public enum SoulClipCLI {
    public static func run(_ rawArgs: [String]) -> Int32 {
        let json = rawArgs.contains("--json")
        let args = rawArgs.filter { $0 != "--json" }
        do {
            if args.isEmpty {
                logError(usageText())
                return 2
            }
            if ["--help", "-h", "help"].contains(args[0]) {
                print(usageText())
                return 0
            }
            if ["--version", "-V"].contains(args[0]) {
                print(AppVersion.value)
                return 0
            }
            return try withStore { store in
                try dispatch(args, store: store, json: json)
            }
        } catch let error as CLIError {
            emitError(error, json: json)
            return error.code
        } catch {
            let wrapped = CLIError.failure(error.localizedDescription)
            emitError(wrapped, json: json)
            return wrapped.code
        }
    }
}
