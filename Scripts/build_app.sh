#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "==> 编译 PhoneFiles..."
swift build --disable-sandbox -c release

APP="$ROOT/PhoneFiles.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

cp "$ROOT/.build/release/PhoneFiles" "$APP/Contents/MacOS/PhoneFiles"
cp "$ROOT/Info.plist" "$APP/Contents/Info.plist"
chmod +x "$APP/Contents/MacOS/PhoneFiles"

echo "==> 签名（ad-hoc）..."
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true

echo "✅ 已生成: $APP"
