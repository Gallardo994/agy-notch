#!/usr/bin/env zsh
set -euo pipefail

cd "${0:A:h}"

APP_BUNDLE="build/AgyNotch.app"
MACOS_DIR="$APP_BUNDLE/Contents/MacOS"

rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR"

swiftc -module-cache-path /tmp/swift-module-cache -O \
    Sources/AgyNotch/*.swift \
    -o "$MACOS_DIR/agy-notch"

cp Info.plist "$APP_BUNDLE/Contents/Info.plist"
chmod +x "$MACOS_DIR/agy-notch"
codesign --force --deep --sign - "$APP_BUNDLE"

echo "Built: $APP_BUNDLE"
