#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h}"
APP="$ROOT/Wattch.app"

swift build --disable-sandbox -c release --package-path "$ROOT"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/.build/release/Wattch" "$APP/Contents/MacOS/Wattch"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

# 去掉本地符号表（release 构建仍会保留），体积约减少一半；必须在签名之前做。
strip -x "$APP/Contents/MacOS/Wattch" 2>/dev/null || true

# 本地 ad-hoc 签名，避免部分系统版本提示来源不明。
codesign --force --sign - "$APP" >/dev/null 2>&1 || true

echo "Built: $APP"
