# soul 粘贴板

> 把本机复制的文本、富文本、图片和文件，变成可搜索、可固定、可被 agent 读写的一段本地历史。

**状态：v1 P0 实现中。** Windows 侧已在本机编译；macOS 侧交给仓库 CI 的 macOS runner 编译与单测，界面和权限行为仍需真机验收。范围与验收见 [需求文档](../docs/requirements/soul-clip.md)，交互原型见 [完整界面草稿 v1.html](<完整界面草稿 v1.html>)，格式与边界见 [project.json](project.json)。

## 为什么

剪贴板管理器已经很多。这个项目只押三个差异点：

1. **agent 可读写**：MCP 让 agent 读取最近复制的内容，也能把生成的内容写回剪贴板并唤起面板。
2. **来源标注**：每条记录带来源应用，搜索可按应用名过滤。
3. **隐私默认**：密码管理器、安全输入、排除名单和暂停态是默认防线，不靠用户去设置里找。

## 形态

Mac + Windows 新应用按仓库双栈约定：

- **macOS**：Swift 6 + SwiftUI / AppKit，系统 `libsqlite3`，Carbon 全局快捷键，`NSStatusItem` 菜单栏，`NSPanel` 浮窗。
- **Windows**：Tauri 2 + Rust，前端为无依赖 HTML/CSS/JS；托盘、无边框面板、全局快捷键与自动粘贴在 Rust 侧。
- **共享**：SQLite schema、CLI `--json` 报告（`version=1`）、MCP 工具名、URL scheme 与验收约定。两端不共享源码。

CLI 和 MCP helper 都只读写本机 SQLite，不要求 GUI 正在运行。需要打开面板时，它们把请求写进 `requests` 表；GUI 轮询并弹出面板。

## P0 能力

- 记录文本 / RTF / HTML / 图片（PNG/TIFF）/ 文件 URL；同内容去重并更新时间。
- 面板内搜索内容与来源应用，按类型过滤；↑↓ 选择、Enter 粘贴、⌘↩（Windows 为 Ctrl+Enter）纯文本粘贴、⌘P / Ctrl+P 固定、⌫ / Delete 删除、Esc 关闭。
- 粘贴顺序：隐藏面板 → 延迟 120ms → 还原原前台窗口 → 合成粘贴键；失败时写回剪贴板并提示。
- 固定、删除、清空（保留固定）、暂停 15 分钟 / 1 小时 / 直到重启 / 恢复。
- 隐私：安全输入、剪贴板密码标记、排除应用、暂停态。安全输入时面板不显示历史。
- 菜单栏 / 托盘入口、全局快捷键（默认 ⌘⇧V / Ctrl+Shift+V）、来源标注、容量淘汰。
- CLI、内置 Rust stdio MCP（11 个工具）、`soulclip://?q=` URL scheme。

## 构建与测试

依赖：Node 24+（开发脚本与验收）、Rust stable 1.92+；macOS 需要 Xcode 命令行工具，Windows 需要 MSVC BuildTools 与 WebView2 Runtime。发布后的桌面应用不依赖 Node。

```bash
# macOS
swift test --package-path macos
bash macos/scripts/build-app.sh        # → macos/build/SoulClip.app

# Windows（PowerShell 里若 npm.ps1 被策略拦住，用 npm.cmd）
cargo test --locked --manifest-path windows/Cargo.toml --lib --no-default-features
cargo test --locked --manifest-path mcp/Cargo.toml
cargo build --release --locked --manifest-path windows/Cargo.toml --features gui
cargo build --release --locked --manifest-path mcp/Cargo.toml

# 两端构建完成后
node accept.mjs
```

Windows 产物在 `windows/target/release/soul-clip.exe`、`soul-clip-cli.exe`，MCP helper 在 `mcp/target/release/soul-clip-mcp.exe`。macOS 的 `.app` 内含 `soul-clip`、`soul-clip-cli` 与 `soul-clip-mcp`；签名入口是仓库的 `tools/mac-sign.mjs`。

## 命令行

```bash
soul-clip-cli status --json
soul-clip-cli list --limit 20 --json
soul-clip-cli search "报错" --json
soul-clip-cli put --text "要粘贴的内容" --reveal --json
soul-clip-cli pin 42 --json
soul-clip-cli pause --for 15m --json
soul-clip-cli clear --yes --json
```

所有 `--json` 报告带 `version: 1`；stdout 只输出报告，诊断写 stderr。退出码：0 成功，2 参数，3 数据层，4 条目不存在。`SOUL_APP_DATA_DIR` 可覆盖数据目录，用于开发和验收隔离。

## MCP

原生入口是 `soul-clip-mcp`（随 `.app` / Windows 构建产物分发），开发时可用 `node mcp/dev-bridge.mjs` 转发到 Rust helper。它只讲 stdio，不监听端口。工具：`soulclip_status`、`soulclip_list`、`soulclip_search`、`soulclip_get`、`soulclip_put`、`soulclip_pin`、`soulclip_delete`、`soulclip_clear`、`soulclip_pause`、`soulclip_resume`、`soulclip_open`。

`project.json` 暂不登记 `entrypoints.mcpServer`，因此这 11 个工具不会自动进入根工作台的 MCP 聚合；这与 `soul-thermal` 的处理一致——根 contracts job 在干净 Ubuntu 上不构建原生 helper，登记会让既有检查因 `mcp/dev-bridge.mjs` 找不到二进制而失败。客户端直接配置上面的原生入口即可；项目自己的 CI 仍会构建并验证 dev-bridge。

客户端配置示例（JSON）：

```json
{
  "mcpServers": {
    "soul-clip": {
      "command": "/Applications/SoulClip.app/Contents/MacOS/soul-clip-mcp"
    }
  }
}
```

Windows 换成 `C:\path\to\soul-clip-mcp.exe`。MCP helper 找不到 CLI 时可用 `SOUL_CLIP_CLI` 指定；`clear` 必须传 `confirm: true`。

## 数据与隐私

- macOS：`~/Library/Application Support/soul-clip/`；Windows：`%LOCALAPPDATA%\soul-clip\`。目录权限 0700，数据库与图片文件 0600（Windows 继承当前用户目录权限）。
- SQLite 保存条目、设置与打开请求；图片原图在 `images/`，缩略图在 `thumbs/`。
- 单条文本超过 1 MiB 会截断并标记；内容 hash 用于去重。文件按路径、大小与 mtime 生成 hash，不读取文件内容。
- 默认保留 500 条 / 200 MiB，超出从最旧非固定项开始淘汰，同时删图片文件。
- 不联网、不监听端口、不写遥测。界面与 CLI 不把密码管理器内容照抄到日志；`pause` 期间不读取剪贴板。

## 权限与平台差异

- **macOS**：自动粘贴需要辅助功能权限，只用于 `CGEvent` 合成 ⌘V；未授权时写回剪贴板并提示手动粘贴。读取 `NSPasteboard` 与 `NSWorkspace` 不需要额外授权。安全输入由系统 `IsSecureEventInputEnabled()` 检测。
- **Windows**：没有与 `IsSecureEventInputEnabled()` 对等的系统 API；主防线是剪贴板排除标记、排除应用名单和暂停态。自动粘贴用 `SendInput`，目标窗口权限更高时可能失败并退化为写回剪贴板。
- **macOS** 用 `nonactivatingPanel`，面板不抢焦点；**Windows** 的面板会接收键盘焦点，关闭或粘贴后还原打开前的前台窗口。
- 两端默认快捷键不同：macOS `cmd+shift+v`，Windows `ctrl+shift+v`；可在设置中换组合。
- 全局快捷键注册失败或暂停时，菜单栏 / 托盘图标与面板头部会显示状态。

## 已知限制

- Windows 未签名、无安装器和自动更新；macOS 本机构建使用 ad-hoc 签名（需要分发时另加 Developer ID 与公证）。
- macOS 不能在 Windows 上验证 Swift 编译；必须看 GitHub Actions 的 macOS 运行结果。
- 系统睡眠唤醒后只按 `changeCount` 补一次，不重放睡眠期间的复制。
- 这里不实现 P1：队列粘贴、OCR、分栏预览、可改编纯文本快捷键。

## 验收

`node accept.mjs` 检查当前平台的构建产物、CLI JSON 流、MCP 工具清单和基础数据操作；GUI 的辅助功能自动粘贴、安全输入、真实来源排除与面板截图仍需真机人工验收。验收记录写在 `build/acceptance.json`。

## 许可

MIT，见 [LICENSE](LICENSE)。
