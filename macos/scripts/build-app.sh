#!/usr/bin/env bash
# 构建并组装 SoulClip.app：Swift 主程序 + CLI + 原生 MCP helper。
# 用法：macos/scripts/build-app.sh [debug|release]
set -euo pipefail

CONFIG="${1:-release}"
if [[ "$CONFIG" != "debug" && "$CONFIG" != "release" ]]; then
  echo "用法：$0 [debug|release]" >&2
  exit 2
fi

cd "$(dirname "$0")/.."
ROOT="$(cd ../.. && pwd)"
APP_NAME="SoulClip"
APP="build/${APP_NAME}.app"

VERSION="$(sed -n 's/.*public static let value = "\([^"]*\)".*/\1/p' Sources/SoulClipCore/Version.swift | head -n 1)"
if [[ -z "$VERSION" ]]; then
  echo "无法从 Sources/SoulClipCore/Version.swift 读取版本" >&2
  exit 1
fi

swift build -c "$CONFIG"
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

cargo build --manifest-path ../mcp/Cargo.toml --release --locked
MCP_BIN="../mcp/target/release/soul-clip-mcp"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/soul-clip" "$APP/Contents/MacOS/soul-clip"
cp "$BIN_DIR/soul-clip-cli" "$APP/Contents/MacOS/soul-clip-cli"
cp "$MCP_BIN" "$APP/Contents/MacOS/soul-clip-mcp"
cp Resources/Info.plist "$APP/Contents/Info.plist"

# 只在构建时生成 .icns：.icns 是二进制，仓库守卫不允许入库；AppIcon.png 1024px 才是源。
ICONSET="build/AppIcon.iconset"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" Resources/AppIcon.png --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z "$double" "$double" Resources/AppIcon.png --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$VERSION" "$APP/Contents/Info.plist"
chmod 755 "$APP/Contents/MacOS/soul-clip" "$APP/Contents/MacOS/soul-clip-cli" "$APP/Contents/MacOS/soul-clip-mcp"

if [[ -f "$ROOT/tools/mac-sign.mjs" ]]; then
  node "$ROOT/tools/mac-sign.mjs" "$APP" --nested
else
  echo "未找到 tools/mac-sign.mjs；跳过签名" >&2
fi

echo "已生成 $APP"
echo "  GUI:   $APP/Contents/MacOS/soul-clip"
echo "  CLI:   $APP/Contents/MacOS/soul-clip-cli"
echo "  MCP:   $APP/Contents/MacOS/soul-clip-mcp"
