import Carbon
import Foundation

private var globalHotKeyAction: (() -> Void)?

private func hotKeyCallback(
    _ callRef: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    globalHotKeyAction?()
    return noErr
}

/// Carbon 全局快捷键（⌘⇧V 等），不依赖辅助功能权限。
final class HotKeyManager {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let signature: OSType = 0x5343_4C50

    init() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(
            GetApplicationEventTarget(),
            hotKeyCallback,
            1,
            &eventType,
            nil,
            &handlerRef
        )
    }

    deinit {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
        }
        if let handlerRef {
            RemoveEventHandler(handlerRef)
        }
    }

    @discardableResult
    func register(_ combo: String, onPress: @escaping () -> Void) -> Bool {
        globalHotKeyAction = onPress
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        guard let parsed = Self.parse(combo) else {
            return false
        }
        var reference: EventHotKeyRef?
        let id = EventHotKeyID(signature: signature, id: 1)
        let status = RegisterEventHotKey(
            parsed.keyCode,
            parsed.modifiers,
            id,
            GetApplicationEventTarget(),
            0,
            &reference
        )
        guard status == noErr, let reference else {
            return false
        }
        hotKeyRef = reference
        return true
    }

    private static func parse(_ combo: String) -> (keyCode: UInt32, modifiers: UInt32)? {
        let parts = combo
            .lowercased()
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let keyName = parts.last else { return nil }
        var modifiers: UInt32 = 0
        for part in parts.dropLast() {
            switch part {
            case "cmd", "command":
                modifiers |= UInt32(cmdKey)
            case "shift":
                modifiers |= UInt32(shiftKey)
            case "option", "alt":
                modifiers |= UInt32(optionKey)
            case "control", "ctrl":
                modifiers |= UInt32(controlKey)
            default:
                return nil
            }
        }
        guard modifiers != 0 else { return nil }
        let keyCode: UInt32
        switch keyName {
        case "v": keyCode = UInt32(kVK_ANSI_V)
        case "c": keyCode = UInt32(kVK_ANSI_C)
        case "x": keyCode = UInt32(kVK_ANSI_X)
        case "space": keyCode = UInt32(kVK_Space)
        default: return nil
        }
        return (keyCode, modifiers)
    }
}
