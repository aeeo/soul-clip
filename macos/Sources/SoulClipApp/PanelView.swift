import AppKit
import SoulClipCore
import SwiftUI

struct VisualEffectView: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.isEmphasized = false
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}

struct PanelView: View {
    @ObservedObject var model: PanelModel
    var onClose: () -> Void
    @FocusState private var searchFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            background
            mainContent
            if model.settingsOpen {
                SettingsView(model: model)
                    .transition(.opacity)
            }
            if let toast = model.toast {
                VStack {
                    Spacer()
                    ToastView(text: toast)
                }
                .padding(.bottom, 20)
                .transition(.opacity)
                .allowsHitTesting(false)
            }
        }
        .frame(width: 440, height: 608)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.16 : 0.55), lineWidth: 1)
        )
        .tint(clipPurple)
        .onAppear {
            if !model.settingsOpen {
                searchFocused = true
            }
        }
        .onChange(of: model.focusTick) { _, _ in
            searchFocused = true
        }
        .onChange(of: model.settingsOpen) { _, isOpen in
            if !isOpen {
                searchFocused = true
            }
        }
        .onChange(of: model.status?.secureInput ?? false) { _, isSecure in
            if !isSecure {
                searchFocused = true
            }
        }
    }

    private var background: some View {
        ZStack {
            VisualEffectView(material: .popover, blendingMode: .behindWindow)
            LinearGradient(
                colors: [clipPurple.opacity(0.10), clipBlue.opacity(0.045), Color.clear],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    private var mainContent: some View {
        VStack(spacing: 0) {
            header
            if model.status?.secureInput == true {
                SecureStateView()
            } else {
                searchBar
                filterRow
                banners
                content
                footer
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    private var header: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [clipPurple, clipBlue],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Image(systemName: "flame.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 34, height: 34)
            .shadow(color: clipPurple.opacity(0.25), radius: 8, y: 3)

            VStack(alignment: .leading, spacing: 2) {
                Text("soul 粘贴板")
                    .font(.system(size: 14, weight: .semibold))
                statusLine
            }
            Spacer(minLength: 6)
            if model.status?.secureInput != true {
                if model.status?.paused == true {
                    IconButton(icon: "play.fill", help: "恢复记录") {
                        model.resume()
                    }
                } else {
                    IconButton(icon: "pause.fill", help: "暂停记录 15 分钟") {
                        model.pause(minutes: 15)
                    }
                }
            }
            IconButton(icon: "gearshape", help: "设置") {
                model.settingsOpen = true
            }
            IconButton(icon: "xmark", help: "关闭面板") {
                onClose()
            }
        }
        .padding(.bottom, 10)
    }

    private var statusLine: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(statusColor)
                .frame(width: 6, height: 6)
            Text(statusText)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private var statusColor: Color {
        if model.status?.secureInput == true { return clipAmber }
        if model.status?.paused == true { return clipAmber }
        if !model.hotkeyRegistered { return Color.red.opacity(0.85) }
        return clipGreen
    }

    private var statusText: String {
        guard let status = model.status else { return "加载中" }
        if status.secureInput { return "安全输入中 · 历史已隐藏" }
        if status.paused { return "已暂停记录" }
        if !model.hotkeyRegistered { return "全局快捷键未注册" }
        return "正在记录 · \(status.count) 条"
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            TextField(
                "搜索内容、来源应用…",
                text: Binding(
                    get: { model.query },
                    set: { model.setQuery($0) }
                )
            )
            .textFieldStyle(.plain)
            .font(.system(size: 13))
            .focused($searchFocused)
            .onSubmit {
                model.activateSelected(plain: false)
            }
            if !model.query.isEmpty {
                Button {
                    model.clearSearch()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("清除搜索")
            }
            KeyCap(text: hotkeyLabel(model.status?.hotkey ?? defaultHotkeyMacOS))
        }
        .padding(.horizontal, 11)
        .frame(height: 40)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(
                    searchFocused ? clipPurple.opacity(0.42) : Color.primary.opacity(0.08),
                    lineWidth: 1
                )
        )
    }

    private var filterRow: some View {
        HStack(spacing: 5) {
            ForEach(ClipFilter.allCases) { filter in
                FilterChip(
                    title: filter.title,
                    count: model.count(for: filter),
                    selected: model.filter == filter
                ) {
                    model.setFilter(filter)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private var banners: some View {
        if let status = model.status {
            if status.paused {
                BannerRow(
                    icon: "pause.circle.fill",
                    tint: clipAmber,
                    text: pauseBannerText(status),
                    actionTitle: "恢复"
                ) {
                    model.resume()
                }
            }
            if !model.hotkeyRegistered {
                BannerRow(
                    icon: "exclamationmark.triangle.fill",
                    tint: Color.red.opacity(0.85),
                    text: "全局快捷键未注册，可能被其他应用占用。",
                    actionTitle: "更换"
                ) {
                    model.settingsOpen = true
                }
            }
            if !status.accessibility {
                BannerRow(
                    icon: "hand.raised.fill",
                    tint: clipAmber,
                    text: "自动粘贴需要辅助功能权限；现在只会写回剪贴板。",
                    actionTitle: "去开启"
                ) {
                    model.openAccessibilitySettings()
                }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if model.items.isEmpty {
            if model.count(for: .all) == 0 {
                EmptyHistoryView()
            } else {
                NoResultsView(
                    query: model.query,
                    filter: model.filter,
                    onReset: {
                        model.setQuery("")
                        model.setFilter(.all)
                    }
                )
            }
        } else {
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if !pinnedItems.isEmpty {
                        SectionLabel(text: "固定")
                        ForEach(pinnedItems) { item in
                            row(for: item)
                        }
                    }
                    if !recentItems.isEmpty {
                        SectionLabel(text: "最近")
                        ForEach(recentItems) { item in
                            row(for: item)
                        }
                    }
                }
                .padding(.bottom, 6)
            }
            .frame(maxHeight: .infinity)
        }
    }

    private var pinnedItems: [ItemSummary] {
        model.items.filter { $0.pinned }
    }

    private var recentItems: [ItemSummary] {
        model.items.filter { !$0.pinned }
    }

    private func row(for item: ItemSummary) -> some View {
        ItemRowView(
            item: item,
            selected: model.selectedId == item.id,
            thumbnail: model.thumbnails[item.id],
            onSelect: {
                model.select(item.id)
            },
            onPaste: {
                model.select(item.id)
                model.activateSelected(plain: false)
            },
            onPin: {
                model.select(item.id)
                model.togglePin()
            },
            onDelete: {
                model.select(item.id)
                model.deleteSelected()
            }
        )
    }

    private var footer: some View {
        HStack {
            Text("↑↓ 选择  ·  ↩ 粘贴  ·  ⌘↩ 纯文本  ·  ⌘P 固定  ·  ⌫ 删除  ·  esc 关闭")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 0)
        }
        .padding(.top, 6)
    }
}

private struct IconButton: View {
    let icon: String
    let help: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11.5, weight: .semibold))
                .frame(width: 27, height: 27)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.primary.opacity(hovered ? 0.95 : 0.55))
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(hovered ? Color.primary.opacity(0.08) : Color.clear)
        )
        .onHover { hovered = $0 }
        .help(help)
    }
}

private struct FilterChip: View {
    let title: String
    let count: Int
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                Text("\(count)")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(selected ? clipPurple : Color.secondary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.primary.opacity(0.06)))
            }
            .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
            .foregroundStyle(selected ? Color.primary : Color.secondary)
            .padding(.horizontal, 7)
            .frame(height: 25)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selected ? clipPurple.opacity(0.12) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(selected ? clipPurple.opacity(0.28) : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

private struct KeyCap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
            )
            .fixedSize()
    }
}

private struct BannerRow: View {
    let icon: String
    let tint: Color
    let text: String
    let actionTitle: String
    let action: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(Color.primary.opacity(0.86))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(actionTitle, action: action)
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(tint.opacity(0.10)))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(tint.opacity(0.18), lineWidth: 1)
        )
        .padding(.bottom, 6)
    }
}

private struct SectionLabel: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 4)
            .padding(.top, 7)
            .padding(.bottom, 3)
    }
}

private struct ToastView: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.primary)
            .multilineTextAlignment(.center)
            .lineLimit(3)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(.regularMaterial)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.12), radius: 8, y: 3)
            .padding(.horizontal, 30)
    }
}

private struct EmptyHistoryView: View {
    var body: some View {
        VStack(spacing: 10) {
            Spacer(minLength: 0)
            Image(systemName: "list.clipboard")
                .font(.system(size: 32, weight: .regular))
                .foregroundStyle(Color.primary.opacity(0.25))
            Text("还没有剪贴板记录")
                .font(.system(size: 14, weight: .semibold))
            Text("复制文本、图片或文件后，会出现在这里。\n按 \(hotkeyLabel(defaultHotkeyMacOS)) 随时打开面板。")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 40)
    }
}

private struct NoResultsView: View {
    let query: String
    let filter: ClipFilter
    let onReset: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Spacer(minLength: 0)
            Image(systemName: "magnifyingglass")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(Color.primary.opacity(0.25))
            Text("没有匹配的记录")
                .font(.system(size: 14, weight: .semibold))
            Text(description)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("清除搜索与筛选", action: onReset)
                .buttonStyle(.bordered)
                .controlSize(.small)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 40)
    }

    private var description: String {
        if query.isEmpty {
            return "当前筛选「\(filter.title)」下没有记录。"
        }
        return "没有找到包含「\(query)」的\(filter == .all ? "记录" : filter.title)。"
    }
}

private struct SecureStateView: View {
    var body: some View {
        VStack(spacing: 12) {
            Spacer(minLength: 0)
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 36, weight: .regular))
                .foregroundStyle(clipAmber)
            Text("安全输入已开启")
                .font(.system(size: 16, weight: .semibold))
            Text("密码输入框正在接管键盘。面板不会读取剪贴板，也不会显示历史。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(width: 290)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Text("退出密码输入后，历史会恢复显示。")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ItemRowView: View {
    let item: ItemSummary
    let selected: Bool
    let thumbnail: NSImage?
    let onSelect: () -> Void
    let onPaste: () -> Void
    let onPin: () -> Void
    let onDelete: () -> Void

    @State private var hovered = false

    var body: some View {
        HStack(spacing: 9) {
            SourceBadge(source: item.source)
            if item.kind == "image" {
                ThumbnailView(image: thumbnail)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(item.preview)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(metaText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 2)
            if item.pinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(clipPurple)
                    .padding(.trailing, 1)
            }
            HStack(spacing: 1) {
                RowIconButton(icon: item.pinned ? "pin.slash" : "pin", help: item.pinned ? "取消固定" : "固定") {
                    onPin()
                }
                RowIconButton(icon: "trash", help: "删除") {
                    onDelete()
                }
            }
            .opacity(hovered || selected ? 1.0 : 0.0)
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 54)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: selected
                            ? [clipPurple.opacity(0.18), clipBlue.opacity(0.06)]
                            : (hovered
                                ? [Color.primary.opacity(0.045), Color.primary.opacity(0.02)]
                                : [Color.clear, Color.clear]),
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(selected ? clipPurple.opacity(0.30) : Color.clear, lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .onTapGesture(count: 2) {
            onSelect()
            onPaste()
        }
        .onTapGesture {
            onSelect()
        }
        .onHover { hovered = $0 }
    }

    private var metaText: String {
        var parts: [String] = []
        if let name = item.source.name, !name.isEmpty {
            parts.append(name)
        } else if let bundle = item.source.bundle, !bundle.isEmpty {
            parts.append(bundle)
        }
        if item.kind != "text" {
            parts.append(kindLabel(item.kind))
        }
        if let files = item.meta?.files, files > 1 {
            parts.append("\(files) 个文件")
        } else if let width = item.meta?.width, let height = item.meta?.height, width > 0, height > 0 {
            parts.append("\(width) × \(height)")
        }
        parts.append(relativeTime(item.updatedAt))
        return parts.joined(separator: " · ")
    }
}

private struct SourceBadge: View {
    let source: Source

    var body: some View {
        Group {
            if let iconImage {
                Image(nsImage: iconImage)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 28, height: 28)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: badgeColors,
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    Text(label)
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                }
                .frame(width: 30, height: 30)
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
                )
            }
        }
        .frame(width: 30, height: 30)
        .help(source.name ?? source.bundle ?? "未知来源")
    }

    private var iconImage: NSImage? {
        guard let value = source.icon,
              value.hasPrefix("data:image/"),
              let comma = value.firstIndex(of: ",") else {
            return nil
        }
        let encoded = String(value[value.index(after: comma)...])
        guard let data = Data(base64Encoded: encoded) else { return nil }
        return sourceIconCache.image(for: value, data: data)
    }

    private var label: String {
        let name = source.name ?? source.bundle ?? "?"
        guard let first = name.first else { return "?" }
        return String(first).uppercased()
    }

    private var badgeColors: [Color] {
        let name = (source.name ?? source.bundle ?? "").lowercased()
        if name.contains("safari") {
            return [Color(red: 0.95, green: 0.45, blue: 0.25), Color(red: 0.85, green: 0.25, blue: 0.18)]
        }
        if name.contains("chrome") {
            return [Color(red: 0.25, green: 0.55, blue: 0.95), Color(red: 0.10, green: 0.65, blue: 0.50)]
        }
        if name.contains("code") || name.contains("cursor") {
            return [Color(red: 0.23, green: 0.46, blue: 0.93), Color(red: 0.35, green: 0.28, blue: 0.85)]
        }
        if name.contains("wechat") || name.contains("微信") {
            return [Color(red: 0.13, green: 0.75, blue: 0.38), Color(red: 0.06, green: 0.56, blue: 0.29)]
        }
        if name.contains("terminal") || name.contains("iterm") {
            return [Color(red: 0.25, green: 0.27, blue: 0.30), Color(red: 0.12, green: 0.13, blue: 0.15)]
        }
        if name.contains("finder") {
            return [Color(red: 0.25, green: 0.62, blue: 0.95), Color(red: 0.10, green: 0.42, blue: 0.85)]
        }
        if name.contains("slack") {
            return [Color(red: 0.55, green: 0.25, blue: 0.65), Color(red: 0.86, green: 0.20, blue: 0.46)]
        }
        return [clipPurple, clipBlue]
    }
}

private let sourceIconCache: SourceIconCache = SourceIconCache()

private final class SourceIconCache {
    private let cache = NSCache<NSString, NSImage>()

    func image(for key: String, data: Data) -> NSImage? {
        let cacheKey = key as NSString
        if let cached = cache.object(forKey: cacheKey) {
            return cached
        }
        guard let image = NSImage(data: data) else { return nil }
        cache.setObject(image, forKey: cacheKey)
        return image
    }
}

private struct ThumbnailView: View {
    let image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    LinearGradient(
                        colors: [clipPurple.opacity(0.22), clipBlue.opacity(0.18)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    Image(systemName: "photo")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Color.primary.opacity(0.35))
                }
            }
        }
        .frame(width: 62, height: 40)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}

private struct RowIconButton: View {
    let icon: String
    let help: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .medium))
                .frame(width: 23, height: 23)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.primary.opacity(hovered ? 0.9 : 0.55))
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(hovered ? Color.primary.opacity(0.10) : Color.clear)
        )
        .onHover { hovered = $0 }
        .help(help)
    }
}
