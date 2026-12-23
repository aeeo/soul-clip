import Foundation
import SoulClipCore
import SwiftUI

let clipPurple = Color(red: 0.408, green: 0.341, blue: 0.949)
let clipBlue = Color(red: 0.298, green: 0.537, blue: 1.0)
let clipGreen = Color(red: 0.208, green: 0.741, blue: 0.459)
let clipAmber = Color(red: 0.949, green: 0.639, blue: 0.192)

func hotkeyLabel(_ combo: String) -> String {
    let parts = combo.lowercased().split(separator: "+").map(String.init)
    var result = ""
    for part in parts {
        switch part {
        case "cmd", "command": result += "⌘"
        case "shift": result += "⇧"
        case "option", "alt": result += "⌥"
        case "control", "ctrl": result += "⌃"
        case "space": result += "Space"
        case "v": result += "V"
        case "c": result += "C"
        case "x": result += "X"
        default: result += part.uppercased()
        }
    }
    return result
}

func kindLabel(_ kind: String) -> String {
    switch kind {
    case "text": return "文本"
    case "rtf", "html": return "富文本"
    case "image": return "图片"
    case "file": return "文件"
    default: return kind
    }
}

func relativeTime(_ iso: String) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    guard let date = formatter.date(from: iso) else {
        return iso
    }
    let seconds = Int(Date().timeIntervalSince(date))
    if seconds < 60 { return "刚刚" }
    if seconds < 3600 { return "\(seconds / 60) 分钟前" }
    if seconds < 86_400 { return "\(seconds / 3600) 小时前" }
    let calendar = Calendar.current
    if calendar.isDateInYesterday(date) {
        return "昨天"
    }
    let output = DateFormatter()
    output.locale = Locale(identifier: "zh_CN")
    output.dateFormat = "M月d日"
    return output.string(from: date)
}

func formatBytes(_ bytes: UInt64) -> String {
    if bytes < 1024 { return "\(bytes) B" }
    let k = Double(bytes) / 1024.0
    if k < 1024 { return String(format: "%.0f KB", k) }
    let m = k / 1024.0
    if m < 1024 { return String(format: "%.1f MB", m) }
    return String(format: "%.2f GB", m / 1024.0)
}

func pauseBannerText(_ status: StatusReport) -> String {
    if status.untilRestart {
        return "记录已暂停，直到 soul 粘贴板重启"
    }
    guard let until = status.pausedUntil else {
        return "记录已暂停"
    }
    let remaining = max(0, until - Int64(Date().timeIntervalSince1970))
    if remaining >= 3600 {
        return "记录已暂停，还剩 \(remaining / 3600) 小时 \((remaining % 3600) / 60) 分钟"
    }
    return "记录已暂停，还剩 \(max(1, remaining / 60)) 分钟"
}
