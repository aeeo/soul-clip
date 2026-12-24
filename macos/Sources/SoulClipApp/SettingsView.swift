import AppKit
import SoulClipCore
import SwiftUI

struct SettingsView: View {
    @ObservedObject var model: PanelModel
    @State private var newExcluded = ""
    @State private var confirmClear = false

    var body: some View {
        ZStack {
            VisualEffectView(material: .popover, blendingMode: .behindWindow)
            Color(nsColor: .windowBackgroundColor).opacity(0.30)
            VStack(spacing: 0) {
                header
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 14) {
                        hotkeySection
                        pasteSection
                        privacySection
                        recordsSection
                        storageSection
                        aboutSection
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 18)
                }
                .frame(maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .alert("清空未固定记录？", isPresented: $confirmClear) {
            Button("取消", role: .cancel) {}
            Button("清空未固定", role: .destructive) {
                model.clearUnpinned()
            }
        } message: {
            Text("固定项会保留；此操作无法撤销。")
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button {
                model.settingsOpen = false
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                    Text("设置")
                }
                .font(.system(size: 13, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.primary)
            Spacer()
            Text("soul 粘贴板")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 8)
    }

    private var hotkeySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(text: "全局快捷键")
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("打开 / 关闭面板")
                            .font(.system(size: 12.5, weight: .medium))
                        Text("在任意应用里都生效")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Picker("", selection: hotkeyBinding) {
                        ForEach(hotkeyChoices, id: \.self) { combo in
                            Text(hotkeyLabel(combo)).tag(combo)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 150)
                }
                if !model.hotkeyRegistered {
                    Text("当前组合无法注册，可能被其他应用占用。请换一个。")
                        .font(.system(size: 11))
                        .foregroundStyle(clipAmber)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .settingsCard()
        }
    }

    private var pasteSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(text: "粘贴")
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("自动粘贴")
                        .font(.system(size: 12.5, weight: .medium))
                    Text("写回剪贴板并合成 ⌘V；没有辅助功能权限时只复制。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if model.status?.accessibility == true {
                    Label("已授权", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(clipGreen)
                } else {
                    Button("去授权") {
                        model.openAccessibilitySettings()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .settingsCard()
        }
    }

    private var privacySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(text: "隐私")
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("安全输入时隐藏历史")
                        .font(.system(size: 12.5, weight: .medium))
                    Spacer()
                    Text("始终开启")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Divider().opacity(0.5)
                Text("排除的应用")
                    .font(.system(size: 12.5, weight: .medium))
                Text("这些应用的复制不会记录。默认包含密码管理器与钥匙串。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(model.status?.excludedApps ?? [], id: \.self) { app in
                        HStack(spacing: 6) {
                            Image(systemName: "app.badge")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Text(app)
                                .font(.system(size: 11.5))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            Button {
                                model.removeExcluded(app)
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("移出排除名单")
                        }
                    }
                }
                HStack(spacing: 6) {
                    TextField("应用名或 bundle id", text: $newExcluded)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5))
                        .onSubmit {
                            addExcluded()
                        }
                    Button("添加") {
                        addExcluded()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .settingsCard()
        }
    }

    private var recordsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(text: "记录")
            HStack(spacing: 6) {
                Button("暂停 15 分钟") {
                    model.pause(minutes: 15)
                }
                Button("暂停 1 小时") {
                    model.pause(minutes: 60)
                }
                Button("直到重启") {
                    model.pauseUntilRestart()
                }
                Button("恢复记录") {
                    model.resume()
                }
                Spacer(minLength: 0)
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
            .settingsCard()
        }
    }

    private var storageSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(text: "存储")
            if let status = model.status {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("保留上限")
                            .font(.system(size: 12.5, weight: .medium))
                        Spacer()
                        Text("\(status.capacityItems) 条 · \(formatBytes(UInt64(status.capacityBytes)))")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("内容占用")
                            .font(.system(size: 12.5, weight: .medium))
                        Spacer()
                        Text(formatBytes(status.usageBytes))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(
                        value: Double(status.usageBytes),
                        total: Double(max(status.capacityBytes, 1))
                    )
                    .progressViewStyle(.linear)
                    .tint(clipPurple)
                    Text(status.dataDir)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Divider().opacity(0.5)
                    HStack(spacing: 8) {
                        Button("清空未固定…") {
                            confirmClear = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Text("固定项永远保留，不会自动清理。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                }
                .settingsCard()
            }
        }
    }

    private var aboutSection: some View {
        HStack {
            Text("soul 粘贴板 \(model.status?.versionString ?? AppVersion.value)")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
            Spacer()
            Text("离线 · 本机存储")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 2)
        .padding(.top, 2)
    }

    private var hotkeyBinding: Binding<String> {
        Binding(
            get: { model.status?.hotkey ?? defaultHotkeyMacOS },
            set: { model.changeHotkey($0) }
        )
    }

    private var hotkeyChoices: [String] {
        let current = model.status?.hotkey ?? defaultHotkeyMacOS
        var choices = ["cmd+shift+v", "cmd+option+v", "cmd+shift+space"]
        if !choices.contains(current) {
            choices.append(current)
        }
        return choices
    }

    private func addExcluded() {
        model.addExcluded(newExcluded)
        newExcluded = ""
    }
}

private struct SectionTitle: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 2)
    }
}

private struct SettingsCardBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(0.035))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
            )
    }
}

private extension View {
    func settingsCard() -> some View {
        modifier(SettingsCardBackground())
    }
}
