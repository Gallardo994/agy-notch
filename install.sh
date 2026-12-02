#!/usr/bin/env zsh
set -euo pipefail

cd "${0:A:h}"

./build.sh

APP_DEST="$HOME/Applications/AgyNotch.app"
BIN_LINK="$HOME/.local/bin/agy-notch"
LABEL="com.gallardo994.agy-notch"
PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"
UID_NUM="$(id -u)"

mkdir -p "$HOME/Applications" "$HOME/.local/bin" "$HOME/Library/LaunchAgents"
rm -rf "$APP_DEST"
cp -R "build/AgyNotch.app" "$APP_DEST"
ln -sf "$APP_DEST/Contents/MacOS/agy-notch" "$BIN_LINK"

cat > "$PLIST" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${APP_DEST}/Contents/MacOS/agy-notch</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
</dict>
</plist>
EOF

"$BIN_LINK" install-hooks
launchctl bootout "gui/${UID_NUM}" "$PLIST" 2>/dev/null || true
launchctl enable "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
launchctl bootstrap "gui/${UID_NUM}" "$PLIST"
sleep 1
"$BIN_LINK" status
