import AppKit
import Combine
import Foundation
import SoulClipCore

enum ClipFilter: String, CaseIterable, Identifiable {
    case all
    case text
    case rich
    case image
    case file

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "全部"
        case .text: return "文本"
        case .rich: return "富文本"
        case .image: return "图片"
        case .file: return "文件"
        }
    }

    var kind: String? {
        self == .all ? nil : rawValue
    }
}

final class PanelModel: ObservableObject {
    let store: ClipboardStore

    @Published var items: [ItemSummary] = []
    @Published var counts: [String: Int] = [:]
    @Published var query = ""
    @Published var filter: ClipFilter = .all
    @Published var selectedId: Int64?
    @Published var status: StatusReport?
    @Published var thumbnails: [Int64: NSImage] = [:]
    @Published var settingsOpen = false
    @Published var hotkeyRegistered = true
    @Published var focusTick = 0
    @Published var toast: String?

    var onPaste: ((Int64, Bool) -> Void)?
    var onHotkeyChange: ((String) -> String?)?

    private var toastGeneration = 0

    init(store: ClipboardStore) {
        self.store = store
        refresh()
    }

    func count(for filter: ClipFilter) -> Int {
        counts[filter.rawValue] ?? 0
    }

    func refresh() {
        let secure = ClipboardSecurity.isSecureInputEnabled()
        let accessibility = ClipboardSecurity.isAccessibilityTrusted()
        guard let status = try? store.status(
            secureInput: secure,
            accessibility: accessibility,
            hotkeyRegistered: hotkeyRegistered
        ) else {
            return
        }
        self.status = status
        if secure {
            items = []
            counts = [:]
            thumbnails = [:]
            selectedId = nil
            return
        }

        let byKind = (try? store.countsByKind()) ?? [:]
        let textCount = byKind["text"] ?? 0
        let richCount = (byKind["rtf"] ?? 0) + (byKind["html"] ?? 0)
        let imageCount = byKind["image"] ?? 0
        let fileCount = byKind["file"] ?? 0
        counts = [
            "all": byKind.values.reduce(0, +),
            "text": textCount,
            "rich": richCount,
            "image": imageCount,
            "file": fileCount,
        ]

        var summaries: [ItemSummary] = []
        if let result = try? store.list(query: query, kind: filter.kind, limit: 500) {
            summaries = result.items
        }
        items = summaries
        if let current = selectedId, summaries.contains(where: { $0.id == current }) {
            // 保持选择。
        } else {
            selectedId = summaries.first?.id
        }

        var cache: [Int64: NSImage] = [:]
        let imageIds = Set(summaries.filter { $0.kind == "image" }.map(\.id))
        for (id, image) in thumbnails where imageIds.contains(id) {
            cache[id] = image
        }
        for item in summaries where item.kind == "image" && cache[item.id] == nil {
            if let data = try? store.thumbnailPNG(for: item.id), let image = NSImage(data: data) {
                cache[item.id] = image
            }
        }
        thumbnails = cache
    }

    func refreshIfNeeded() {
        refresh()
    }

    func requestShow(query: String? = nil, selectId: Int64? = nil, settings: Bool) {
        if let query, !query.isEmpty {
            self.query = query
            filter = .all
        } else if selectId != nil {
            self.query = ""
            filter = .all
        } else if !settings {
            self.query = ""
            filter = .all
        }
        if let selectId {
            self.selectedId = selectId
            filter = .all
        }
        settingsOpen = settings
        refresh()
        if !settings {
            focusTick += 1
        }
    }

    func setQuery(_ value: String) {
        query = value
        refresh()
    }

    func setFilter(_ value: ClipFilter) {
        filter = value
        refresh()
    }

    func clearSearch() {
        query = ""
        refresh()
        focusTick += 1
    }

    func select(_ id: Int64) {
        selectedId = id
    }

    func moveSelection(_ delta: Int) {
        guard !items.isEmpty else { return }
        let current = items.firstIndex(where: { $0.id == selectedId }) ?? 0
        let next = min(max(current + delta, 0), items.count - 1)
        selectedId = items[next].id
    }

    func activateSelected(plain: Bool) {
        guard let id = selectedId else { return }
        onPaste?(id, plain)
    }

    func togglePin() {
        guard let id = selectedId, let item = items.first(where: { $0.id == id }) else { return }
        do {
            try store.setPinned(id: id, pinned: !item.pinned)
            refresh()
            showToast(item.pinned ? "已取消固定" : "已固定；固定项不会被自动清理")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func deleteSelected() {
        guard let id = selectedId else { return }
        do {
            if try store.delete(id: id) {
                selectedId = nil
                refresh()
                showToast("已删除这条记录")
            }
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func pause(minutes: Int64) {
        do {
            _ = try store.pauseFor(minutes: minutes)
            refresh()
            showToast(minutes >= 60 ? "已暂停记录 1 小时" : "已暂停记录 \(minutes) 分钟")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func pauseUntilRestart() {
        do {
            _ = try store.pauseUntilRestart()
            refresh()
            showToast("已暂停记录，直到 GUI 重启")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func resume() {
        do {
            _ = try store.resume()
            refresh()
            showToast("已恢复记录")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func clearUnpinned() {
        do {
            let report = try store.clear()
            refresh()
            showToast("已清空 \(report.deleted) 条未固定记录；固定项保留")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func changeHotkey(_ value: String) {
        if let error = onHotkeyChange?(value) {
            showToast(error)
            refresh()
        } else {
            refresh()
            showToast("全局快捷键已更新")
        }
    }

    func addExcluded(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let current = status?.excludedApps ?? []
        if current.contains(where: { $0.lowercased() == trimmed.lowercased() }) {
            showToast("这个应用已经在排除名单里")
            return
        }
        do {
            _ = try store.setExcludedApps(current + [trimmed])
            refresh()
            showToast("已排除「\(trimmed)」")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func removeExcluded(_ value: String) {
        let current = status?.excludedApps ?? []
        do {
            _ = try store.setExcludedApps(current.filter { $0 != value })
            refresh()
            showToast("已从排除名单移除「\(value)」")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func openAccessibilitySettings() {
        ClipboardSecurity.openAccessibilitySettings()
    }

    func showToast(_ message: String) {
        toast = message
        toastGeneration += 1
        let generation = toastGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { [weak self] in
            guard let self, self.toastGeneration == generation else { return }
            self.toast = nil
        }
    }
}
