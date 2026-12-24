#!/usr/bin/env bash
# 构建并组装 SoulClip.app：Swift 主程序 + CLI + 原生 MCP helper。
# 用法：macos/scripts/build-app.sh [debug|release]
# 环境变量：
#   UNIVERSAL=1     同时构建 arm64 与 x86_64（发布包用；默认只构本机架构）
#   BUILD_NUMBER=n  覆盖 CFBundleVersion
#   SWIFT_FLAGS=""  追加给 swift build 的参数
set -euo pipefail

CONFIG="${1:-release}"
if [[ "$CONFIG" != "debug" && "$CONFIG" != "release" ]]; then
  echo "用法：$0 [debug|release]" >&2
  exit 2
fi

cd "$(dirname "$0")/.."
ROOT="$(cd .. && pwd)"
APP_NAME="SoulClip"
APP="build/${APP_NAME}.app"

VERSION="$(sed -n 's/.*public static let value = "\([^"]*\)".*/\1/p' Sources/SoulClipCore/Version.swift | head -n 1)"
BUILD_NUMBER="${BUILD_NUMBER:-$VERSION}"
if [[ -z "$VERSION" ]]; then
  echo "无法从 Sources/SoulClipCore/Version.swift 读取版本" >&2
  exit 1
fi

SWIFT_ARGS=(-c "$CONFIG")
if [ -n "${SWIFT_FLAGS:-}" ]; then
  # shellcheck disable=SC2206
  EXTRA_FLAGS=($SWIFT_FLAGS)
  SWIFT_ARGS+=("${EXTRA_FLAGS[@]}")
fi

if [ "${UNIVERSAL:-0}" = "1" ]; then
  echo "==> swift build ${SWIFT_ARGS[*]}（arm64 + x86_64 分架构构建）"
  swift build "${SWIFT_ARGS[@]}" --arch arm64 --scratch-path .build/arm64
  swift build "${SWIFT_ARGS[@]}" --arch x86_64 --scratch-path .build/x86_64
  ARM_BIN_DIR="$(swift build "${SWIFT_ARGS[@]}" --arch arm64 --scratch-path .build/arm64 --show-bin-path)"
  X86_BIN_DIR="$(swift build "${SWIFT_ARGS[@]}" --arch x86_64 --scratch-path .build/x86_64 --show-bin-path)"
  BIN_DIR="build/universal"
  mkdir -p "$BIN_DIR"
  for bin in soul-clip soul-clip-cli; do
    lipo -create "$ARM_BIN_DIR/$bin" "$X86_BIN_DIR/$bin" -output "$BIN_DIR/$bin"
  done
else
  echo "==> swift build ${SWIFT_ARGS[*]}"
  swift build "${SWIFT_ARGS[@]}"
  BIN_DIR="$(swift build "${SWIFT_ARGS[@]}" --show-bin-path)"
fi

if [ "${UNIVERSAL:-0}" = "1" ]; then
  (cd ../mcp && cargo build --release --locked --target aarch64-apple-darwin)
  (cd ../mcp && cargo build --release --locked --target x86_64-apple-darwin)
  mkdir -p ../mcp/target/release
  lipo -create \
    ../mcp/target/aarch64-apple-darwin/release/soul-clip-mcp \
    ../mcp/target/x86_64-apple-darwin/release/soul-clip-mcp \
    -output ../mcp/target/release/soul-clip-mcp
else
  cargo build --manifest-path ../mcp/Cargo.toml --release --locked
fi
MCP_BIN="../mcp/target/release/soul-clip-mcp"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/soul-clip" "$APP/Contents/MacOS/soul-clip"
cp "$BIN_DIR/soul-clip-cli" "$APP/Contents/MacOS/soul-clip-cli"
cp "$MCP_BIN" "$APP/Contents/MacOS/soul-clip-mcp"
cp Resources/Info.plist "$APP/Contents/Info.plist"
if [[ -f ../LICENSE ]]; then
  cp ../LICENSE "$APP/Contents/Resources/LICENSE"
fi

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
plutil -replace CFBundleVersion -string "$BUILD_NUMBER" "$APP/Contents/Info.plist"
chmod 755 "$APP/Contents/MacOS/soul-clip" "$APP/Contents/MacOS/soul-clip-cli" "$APP/Contents/MacOS/soul-clip-mcp"

if [[ ! -f "$ROOT/tools/mac-sign.mjs" ]]; then
  echo "error: 找不到 $ROOT/tools/mac-sign.mjs" >&2
  exit 1
fi
node "$ROOT/tools/mac-sign.mjs" "$APP" --nested

echo "已生成 $APP"
echo "  GUI:   $APP/Contents/MacOS/soul-clip"
echo "  CLI:   $APP/Contents/MacOS/soul-clip-cli"
echo "  MCP:   $APP/Contents/MacOS/soul-clip-mcp"
