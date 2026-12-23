// swift-tools-version: 6.0
// soul-clip：macOS 菜单栏剪贴板历史。Swift 6 语言模式暂按 v5（与同仓 Swift 应用一致），
// 界面用 SwiftUI，窗口/菜单栏/全局快捷键/Pasteboard 用 AppKit 与 Carbon。
import PackageDescription

let package = Package(
    name: "soul-clip",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "soul-clip", targets: ["SoulClipApp"]),
        .executable(name: "soul-clip-cli", targets: ["SoulClipCLI"]),
        .library(name: "SoulClipCore", targets: ["SoulClipCore"]),
    ],
    targets: [
        .systemLibrary(name: "CSQLite", path: "Sources/CSQLite"),
        .target(
            name: "SoulClipCore",
            dependencies: ["CSQLite"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "SoulClipApp",
            dependencies: ["SoulClipCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "SoulClipCLI",
            dependencies: ["SoulClipCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "SoulClipCoreTests",
            dependencies: ["SoulClipCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
