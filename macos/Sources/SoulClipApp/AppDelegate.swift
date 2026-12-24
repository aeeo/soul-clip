import AppKit
import SoulClipCore
import SwiftUI

final class ClipPanel: NSPanel {
    var onKeyDown: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, let onKeyDown, onKeyDown(event) {
            return
        }
        super.sendEvent(event)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var store: ClipboardStore?
    private var model: PanelModel?
    private var panel: ClipPanel?
    private var statusItem: NSStatusItem?
    private var monitor: ClipboardMonitor?
    private var hotKeyManager: HotKeyManager?
    private var guiLock: GuiLock?
    private var previousApp: NSRunningApplication?
    private var lastExternalApp: NSRunningApplication?
    private var refreshTimer: Timer?
    private var currentHotkey = defaultHotkeyMacOS
    private var hotKeyRegistered = false
    private var pendingOpenQueries: [String?] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        let boot = bootShowRequest()
        let openedStore: ClipboardStore
        do {
            openedStore = try ClipboardStore.openDefault()
        } catch {
            fatalAlert(error.localizedDescription)
            NSApp.terminate(nil)
            return
        }
        do {
            if let lock = try openedStore.tryGuiLock() {
                guiLock = lock
            } else {
                try? openedStore.enqueueOpen(query: boot.query, selectId: nil)
                NSApp.terminate(nil)
                return
            }
        } catch {
            fatalAlert(error.localizedDescription)
            NSApp.terminate(nil)
            return
        }
        store = openedStore
        try? openedStore.clearUntilRestartPause()

        let createdModel = PanelModel(store: openedStore)
        model = createdModel
        createdModel.onPaste = { [weak self] id, plain in
            self?.performPaste(id: id, plain: plain)
        }

        currentHotkey = (try? openedStore.hotkey()) ?? defaultHotkeyMacOS
        let manager = HotKeyManager()
        hotKeyManager = manager
        createdModel.onHotkeyChange = { [weak self] combo in
            self?.changeHotkey(combo) ?? "快捷键管理器未就绪"
        }

        let registered = manager.register(currentHotkey) { [weak self] in
            DispatchQueue.main.async {
                self?.togglePanel()
            }
        }
        hotKeyRegistered = registered
        createdModel.hotkeyRegistered = registered
        try? openedStore.setSettingString("hotkey_registered", registered ? "1" : "0")
        try? openedStore.setSettingString("hotkey", currentHotkey)

        setupStatusItem()
        setupWorkspaceObserver()
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            lastExternalApp = front
        }
        updateStatusItem()

        let clipboardMonitor = ClipboardMonitor(
            store: openedStore,
            onChange: { [weak self] in
                DispatchQueue.main.async {
                    self?.refreshModelIfVisible()
                }
            },
            onOpenRequest: { [weak self] request in
                DispatchQueue.main.async {
                    self?.showPanel(query: request.query, selectId: request.selectId, settings: false)
                }
            },
            onSecurityChange: { [weak self] _ in
                DispatchQueue.main.async {
                    self?.updateStatusItem()
                    self?.refreshModelIfVisible()
                }
            }
        )
        monitor = clipboardMonitor
        clipboardMonitor.start()
        startRefreshTimer()

        createdModel.refresh()
        let pending = pendingOpenQueries
        pendingOpenQueries.removeAll()
        for query in pending {
            DispatchQueue.main.async { [weak self] in
                self?.showPanel(query: query, selectId: nil, settings: false)
            }
        }
        if boot.show {
            DispatchQueue.main.async { [weak self] in
                self?.showPanel(query: boot.query, selectId: nil, settings: false)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitor?.stop()
        refreshTimer?.invalidate()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showPanel()
        }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard url.scheme?.lowercased() == "soulclip" else { continue }
            let query = self.query(from: url)
            if model == nil {
                pendingOpenQueries.append(query)
            } else {
                showPanel(query: query, selectId: nil, settings: false)
            }
        }
    }

    // MARK: - Panel

    private func ensurePanel() -> ClipPanel? {
        if let panel {
            return panel
        }
        guard let model else { return nil }
        let created = ClipPanel(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 608),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        created.level = .floating
        created.isFloatingPanel = true
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = true
        created.hidesOnDeactivate = false
        created.isReleasedWhenClosed = false
        created.becomesKeyOnlyIfNeeded = false
        created.acceptsMouseMovedEvents = true
        created.worksWhenModal = true

        let root = PanelView(model: model) { [weak self] in
            self?.hidePanel()
        }
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(x: 0, y: 0, width: 440, height: 608)
        hosting.autoresizingMask = [.width, .height]
        created.contentView = hosting
        created.onKeyDown = { [weak self] event in
            self?.handleKey(event) ?? false
        }
        panel = created
        return created
    }

    private func showPanel(query: String? = nil, selectId: Int64? = nil, settings: Bool = false) {
        guard let model, let panel = ensurePanel() else { return }
        if !panel.isVisible {
            capturePreviousApp()
            position(panel)
        }
        model.requestShow(query: query, selectId: selectId, settings: settings)
        panel.makeKeyAndOrderFront(nil)
        panel.makeKey()
        if !settings {
            DispatchQueue.main.async { [weak self] in
                self?.model?.focusTick += 1
            }
        }
    }

    private func hidePanel() {
        panel?.orderOut(nil)
        if NSApp.isActive, let previousApp, !previousApp.isTerminated {
            previousApp.activate(options: [.activateIgnoringOtherApps])
        }
    }

    private func togglePanel() {
        if panel?.isVisible == true {
            hidePanel()
        } else {
            showPanel()
        }
    }

    private func position(_ panel: ClipPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen else { return }
        let visible = screen.visibleFrame
        let size = panel.frame.size
        let x = visible.midX - size.width / 2
        let preferred = visible.maxY - size.height - max(60, visible.height * 0.10)
        let y = max(visible.minY + 16, preferred)
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private func capturePreviousApp() {
        let front = NSWorkspace.shared.frontmostApplication
        if let front, front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = front
            lastExternalApp = front
        } else if let lastExternalApp, !lastExternalApp.isTerminated {
            previousApp = lastExternalApp
        } else {
            previousApp = nil
        }
    }

    private func refreshModelIfVisible() {
        guard panel?.isVisible == true else { return }
        model?.refresh()
    }

    // MARK: - Paste

    private func performPaste(id: Int64, plain: Bool) {
        guard let store, let model, let monitor else { return }
        if ClipboardSecurity.isSecureInputEnabled() {
            model.showToast("安全输入已开启，已取消粘贴。")
            model.refresh()
            return
        }
        do {
            try monitor.writeWithoutCapture {
                try ClipboardActions.writeItem(store: store, id: id, plainOnly: plain)
            }
        } catch {
            model.showToast("写入剪贴板失败：\(error.localizedDescription)")
            return
        }

        let accessibility = ClipboardSecurity.isAccessibilityTrusted()
        let current = NSWorkspace.shared.frontmostApplication
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let fallback: NSRunningApplication? =
            current?.processIdentifier != ownPID && current?.isTerminated == false ? current : nil
        let target: NSRunningApplication?
        if let previousApp, !previousApp.isTerminated {
            target = previousApp
        } else {
            target = fallback
        }
        if !accessibility || target == nil {
            let message = accessibility
                ? "已复制到剪贴板。请切换到目标窗口后按 ⌘V。"
                : "已复制到剪贴板。开启辅助功能后可自动粘贴，或关闭面板后按 ⌘V。"
            model.showToast(message)
            model.refresh()
            return
        }

        hidePanel()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            if ClipboardSecurity.isSecureInputEnabled() {
                self.showPanel()
                self.model?.showToast("安全输入已开启，未自动粘贴；内容已复制到剪贴板。")
                return
            }
            if let target, !target.isTerminated {
                target.activate(options: [.activateIgnoringOtherApps])
            } else if let front = NSWorkspace.shared.frontmostApplication,
                      front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                      !front.isTerminated {
                front.activate(options: [.activateIgnoringOtherApps])
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                guard let self else { return }
                // activate() 的 Bool 只能作为提示；真正发 ⌘V 前确认目标真的在前台，
                // 免得窗口刚退出或激活被拒绝时把内容粘到别的 app。
                let targetIsFront =
                    target != nil &&
                    NSWorkspace.shared.frontmostApplication?.processIdentifier ==
                        target?.processIdentifier
                if !targetIsFront || !ClipboardSecurity.sendPasteShortcut() {
                    self.showPanel()
                    self.model?.showToast("自动粘贴未成功；内容已复制到剪贴板，请手动按 ⌘V。")
                }
            }
        }
    }

    // MARK: - Keyboard

    private func handleKey(_ event: NSEvent) -> Bool {
        guard let model else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let command = flags.contains(.command)
        let option = flags.contains(.option)
        let control = flags.contains(.control)
        let shift = flags.contains(.shift)
        let noModifiers = !command && !option && !control && !shift

        if event.keyCode == 53 {
            if model.settingsOpen {
                model.settingsOpen = false
            } else if !model.query.isEmpty {
                model.clearSearch()
            } else {
                hidePanel()
            }
            return true
        }
        if model.settingsOpen {
            return false
        }
        if (event.keyCode == 125 || event.keyCode == 126), noModifiers {
            model.moveSelection(event.keyCode == 125 ? 1 : -1)
            return true
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            if option || control || shift {
                return false
            }
            if event.isARepeat {
                return true
            }
            model.activateSelected(plain: command)
            return true
        }
        if command, !option, !control, !shift,
           event.charactersIgnoringModifiers?.lowercased() == "p" {
            model.togglePin()
            return true
        }
        if event.keyCode == 51 || event.keyCode == 117 {
            let plainBackspace = event.keyCode == 51 && noModifiers && model.query.isEmpty
            if command || plainBackspace {
                if event.isARepeat {
                    return true
                }
                model.deleteSelected()
                return true
            }
        }
        return false
    }

    // MARK: - Hotkey

    private func changeHotkey(_ combo: String) -> String? {
        guard let manager = hotKeyManager, let model else {
            return "快捷键管理器未就绪"
        }
        let previous = currentHotkey
        let onPress: () -> Void = { [weak self] in
            DispatchQueue.main.async {
                self?.togglePanel()
            }
        }
        if manager.register(combo, onPress: onPress) {
            currentHotkey = combo
            hotKeyRegistered = true
            model.hotkeyRegistered = true
            try? store?.setHotkey(combo)
            try? store?.setSettingString("hotkey_registered", "1")
            updateStatusItem()
            return nil
        }
        let restored = manager.register(previous, onPress: onPress)
        currentHotkey = previous
        hotKeyRegistered = restored
        model.hotkeyRegistered = restored
        try? store?.setSettingString("hotkey_registered", restored ? "1" : "0")
        updateStatusItem()
        return "「\(hotkeyLabel(combo))」不可用或已被占用，已保留原快捷键。"
    }

    // MARK: - Menu bar

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.addItem(menuItem("打开面板", #selector(openPanelFromMenu)))
        menu.addItem(.separator())
        menu.addItem(menuItem("暂停 15 分钟", #selector(pause15FromMenu)))
        menu.addItem(menuItem("暂停 1 小时", #selector(pause60FromMenu)))
        menu.addItem(menuItem("暂停直到重启", #selector(pauseUntilRestartFromMenu)))
        menu.addItem(menuItem("恢复记录", #selector(resumeFromMenu)))
        menu.addItem(.separator())
        menu.addItem(menuItem("清空（保留固定）", #selector(clearFromMenu)))
        menu.addItem(menuItem("设置…", #selector(openSettingsFromMenu)))
        menu.addItem(.separator())
        menu.addItem(menuItem("退出", #selector(quitFromMenu)))
        item.menu = menu
        statusItem = item
    }

    private func menuItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    private func updateStatusItem() {
        guard let button = statusItem?.button else { return }
        let secure = ClipboardSecurity.isSecureInputEnabled()
        var paused = false
        var count: Int?
        if let store {
            paused = (try? store.pauseInfo().paused) ?? false
            count = try? store.count()
        }
        let symbol: String
        if !hotKeyRegistered {
            symbol = "exclamationmark.triangle"
        } else if secure {
            symbol = "lock.shield"
        } else if paused {
            symbol = "pause.circle"
        } else {
            symbol = "list.clipboard"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "soul 粘贴板")
            ?? NSImage(named: NSImage.applicationIconName)
        image?.isTemplate = true
        button.image = image
        button.imageScaling = .scaleProportionallyDown
        var parts = ["soul 粘贴板"]
        if !hotKeyRegistered { parts.append("快捷键未注册") }
        if secure { parts.append("安全输入中") }
        if paused { parts.append("已暂停") }
        if let count { parts.append("\(count) 条") }
        button.toolTip = parts.joined(separator: " · ")
    }

    @objc private func openPanelFromMenu() {
        showPanel()
    }

    @objc private func pause15FromMenu() {
        model?.pause(minutes: 15)
        updateStatusItem()
    }

    @objc private func pause60FromMenu() {
        model?.pause(minutes: 60)
        updateStatusItem()
    }

    @objc private func pauseUntilRestartFromMenu() {
        model?.pauseUntilRestart()
        updateStatusItem()
    }

    @objc private func resumeFromMenu() {
        model?.resume()
        updateStatusItem()
    }

    @objc private func clearFromMenu() {
        guard let store, let model else { return }
        let alert = NSAlert()
        alert.messageText = "清空未固定记录？"
        alert.informativeText = "固定项会保留；此操作无法撤销。"
        alert.addButton(withTitle: "清空未固定")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            if let report = try? store.clear() {
                model.refresh()
                if panel?.isVisible == true {
                    model.showToast("已清空 \(report.deleted) 条未固定记录；固定项保留")
                }
            }
        }
        updateStatusItem()
    }

    @objc private func openSettingsFromMenu() {
        showPanel(settings: true)
    }

    @objc private func quitFromMenu() {
        NSApp.terminate(nil)
    }

    private func fatalAlert(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "soul 粘贴板无法启动"
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    // MARK: - Workspace, timers, boot

    private func setupWorkspaceObserver() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(workspaceDidActivateApplication(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
    }

    @objc private func workspaceDidActivateApplication(_ notification: Notification) {
        guard let front = NSWorkspace.shared.frontmostApplication else { return }
        if front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            lastExternalApp = front
        }
    }

    private func startRefreshTimer() {
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.updateStatusItem()
            self.refreshModelIfVisible()
        }
    }

    private func bootShowRequest() -> (show: Bool, query: String?) {
        var show = false
        var query: String?
        for argument in CommandLine.arguments.dropFirst() {
            if argument == "--show" {
                show = true
            } else if argument.lowercased().hasPrefix("soulclip:"),
                      let url = URL(string: argument) {
                show = true
                if let value = self.query(from: url) {
                    query = value
                }
            }
        }
        return (show, query)
    }

    private func query(from url: URL) -> String? {
        guard url.scheme?.lowercased() == "soulclip" else { return nil }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        return components?
            .queryItems?
            .first(where: { $0.name.lowercased() == "q" })?
            .value
    }
}
