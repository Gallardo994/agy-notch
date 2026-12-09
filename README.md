> [!NOTE]
> **AI-Built Project Disclaimer:** This entire project was designed, written, and maintained **entirely by AI**. It is built and tested **only on macOS (Apple Silicon)** and is not guaranteed to build or work on other setups. Review the source and build at your own discretion.

# AgyNotch

A minimal activity indicator for the **Google Antigravity** desktop app that lives seamlessly in your MacBook's hardware notch.

## What It Does

- **Hidden when idle** — retracts completely flush into the hardware notch (`ignoresMouseEvents = true`, zero menu bar interference).
- **Active count + spinner** — when one or more Antigravity App conversations are running, extends subtle black wings on either side of the notch showing an animated spinner on the left and the active conversation count on the right.
- **Waiting for input** — when any active conversation needs an answer (a question or a permission approval), switches to an amber pulsing `?` / `!` icon on the left and an amber count on the right until answered or approved.
- **Completion flash** — when a conversation finishes cleanly, flashes a green checkmark (`✓ Done` for ~3.2s when the last active turn completes) before retracting.
- **Click to focus** — clicking the visible notch indicator brings **Antigravity** (`com.google.antigravity`) to the front. No hover popups, no expandable drawer, no clutter.
- **Antigravity App only** — filters hook payloads to `~/.gemini/antigravity/`, so headless `agy` CLI runs don't trigger false activity.
- **Local & minimal** — uses only `PreInvocation` and `Stop` hooks in `~/.gemini/config/hooks.json` over an owner-only Unix socket (`~/.local/share/agy-notch/hooks.sock`, `0600` + `getpeereid` UID check). Zero network access, zero third-party dependencies.

## Requirements

- macOS 14+ (Apple Silicon)
- Xcode Command Line Tools (`swiftc`)
- Google Antigravity App

## Install

```bash
git clone https://github.com/Gallardo994/agy-notch.git
cd agy-notch
./install.sh
```

`install.sh` builds `AgyNotch.app`, installs it to `~/Applications/AgyNotch.app`, symlinks `~/.local/bin/agy-notch`, registers the `agy-notch` entry in `~/.gemini/config/hooks.json` (preserving any existing hooks), and starts the `launchd` LaunchAgent.

## CLI

```bash
agy-notch status            # Show daemon state, active count, and hook status
agy-notch demo              # Preview active -> success animation in the notch
agy-notch install-hooks     # Register hooks in ~/.gemini/config/hooks.json
agy-notch uninstall-hooks   # Remove hooks from ~/.gemini/config/hooks.json
agy-notch daemon restart    # Start / stop / restart the LaunchAgent
agy-notch quit              # Stop the running daemon
```

## Uninstall

```bash
./uninstall.sh
```
