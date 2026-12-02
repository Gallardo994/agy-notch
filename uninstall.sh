#!/usr/bin/env zsh
set -euo pipefail

APP_DEST="$HOME/Applications/AgyNotch.app"
BIN_LINK="$HOME/.local/bin/agy-notch"
LABEL="com.gallardo994.agy-notch"
PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"
UID_NUM="$(id -u)"

if [[ -x "$BIN_LINK" ]]; then
    "$BIN_LINK" uninstall-hooks 2>/dev/null || true
    "$BIN_LINK" quit 2>/dev/null || true
fi

launchctl bootout "gui/${UID_NUM}" "$PLIST" 2>/dev/null || true
rm -f "$PLIST" "$BIN_LINK"
rm -rf "$APP_DEST" "$HOME/.local/share/agy-notch"

echo "Uninstalled AgyNotch."
