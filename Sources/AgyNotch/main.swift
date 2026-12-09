import AppKit
import Foundation

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = ActivityStore()
    private let notch = NotchWindowController()
    private var server: HookServer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        notch.start()
        store.onChange = { [weak self] snap in
            self?.notch.update(snap)
        }
        store.start()

        let srv = HookServer { [weak self] msg, peerPID in
            guard let self else { return nil }
            if let action = msg["action"] as? String {
                switch action {
                case "status":
                    return self.store.statusSummary()
                case "quit":
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        NSApp.terminate(nil)
                    }
                    return ["ok": true]
                default:
                    return ["ok": false, "error": "unknown action"]
                }
            }
            if let hook = msg["hook"] as? String {
                let event = (msg["event"] as? [String: Any]) ?? [:]
                let rawPID = (msg["pid"] as? Int32) ?? (msg["pid"] as? Int).map(Int32.init) ?? peerPID
                let isDemo = (msg["demo"] as? Bool) ?? false
                let lsAddress = msg["lsAddress"] as? String
                let csrfToken = msg["csrfToken"] as? String
                self.store.handleHook(
                    hook: hook,
                    event: event,
                    pid: rawPID,
                    lsAddress: lsAddress,
                    csrfToken: csrfToken,
                    isDemo: isDemo
                )
                return ["ok": true]
            }
            return nil
        }

        if !srv.start() {
            fputs("agy-notch: failed to bind \(Paths.socketPath)\n", stderr)
            NSApp.terminate(nil)
            return
        }
        server = srv
    }

    func applicationWillTerminate(_ notification: Notification) {
        server?.stop()
        store.stop()
    }
}

func runShell(_ cmd: String) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/zsh")
    p.arguments = ["-c", cmd]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try? p.run()
    p.waitUntilExit()
    return p.terminationStatus
}

func runDaemon() {
    if HookServer.send(["action": "status"]) != nil {
        print("agy-notch daemon is already running.")
        return
    }
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}

func printUsage() {
    print("""
    agy-notch — Minimal Antigravity App notch activity indicator

    USAGE:
        agy-notch                     Run notch daemon
        agy-notch status              Show daemon & active conversation count
        agy-notch demo                Preview active -> success animation in notch
        agy-notch install-hooks       Install Antigravity hooks into ~/.gemini/config/hooks.json
        agy-notch uninstall-hooks     Remove AgyNotch entry from ~/.gemini/config/hooks.json
        agy-notch daemon <start|stop|restart>  Manage LaunchAgent
        agy-notch quit                Stop running daemon
    """)
}

let rawArgs = Array(CommandLine.arguments.dropFirst()).filter { !$0.hasPrefix("-psn_") }

if rawArgs.isEmpty {
    runDaemon()
} else {
    switch rawArgs[0] {
    case "status":
        let hooksOK = HookInstaller.isInstalled()
        if let res = HookServer.send(["action": "status"]) {
            let mode = res["mode"] as? String ?? "unknown"
            let count = res["activeCount"] as? Int ?? 0
            let waiting = res["waitingCount"] as? Int ?? 0
            print("Daemon: RUNNING")
            if waiting > 0 {
                print("State:  \(mode) (active: \(count), waiting: \(waiting))")
            } else {
                print("State:  \(mode) (active: \(count))")
            }
            print("Hooks:  \(hooksOK ? "installed (\(Paths.hooksFile))" : "not installed")")
        } else {
            print("Daemon: STOPPED")
            print("Hooks:  \(hooksOK ? "installed (\(Paths.hooksFile))" : "not installed")")
        }

    case "demo":
        let pid = Int(getpid())
        guard HookServer.send([
            "hook": "PreInvocation",
            "pid": pid,
            "demo": true,
            "event": ["conversationId": "demo-1"],
        ]) != nil else {
            print("agy-notch daemon is not running.")
            exit(1)
        }
        print("Active: 1")
        usleep(1_400_000)
        _ = HookServer.send([
            "hook": "DemoWaiting",
            "pid": pid,
            "demo": true,
            "event": ["conversationId": "demo-1", "waitingKind": "permission"],
        ])
        print("Waiting (permission): 1")
        usleep(2_200_000)
        _ = HookServer.send([
            "hook": "PreInvocation",
            "pid": pid,
            "demo": true,
            "event": ["conversationId": "demo-1"],
        ])
        _ = HookServer.send([
            "hook": "PreInvocation",
            "pid": pid,
            "demo": true,
            "event": ["conversationId": "demo-2"],
        ])
        print("Active: 2")
        usleep(1_200_000)
        _ = HookServer.send([
            "hook": "DemoWaiting",
            "pid": pid,
            "demo": true,
            "event": ["conversationId": "demo-2", "waitingKind": "question"],
        ])
        print("Waiting (question): 2")
        usleep(2_200_000)
        _ = HookServer.send([
            "hook": "PreInvocation",
            "pid": pid,
            "demo": true,
            "event": ["conversationId": "demo-2"],
        ])
        _ = HookServer.send([
            "hook": "Stop",
            "pid": pid,
            "demo": true,
            "event": ["conversationId": "demo-1", "terminationReason": "NO_TOOL_CALL", "fullyIdle": true, "error": ""],
        ])
        print("Completed 1 -> Active: 1 (with brief success flash)")
        usleep(1_800_000)
        _ = HookServer.send([
            "hook": "Stop",
            "pid": pid,
            "demo": true,
            "event": ["conversationId": "demo-2", "terminationReason": "NO_TOOL_CALL", "fullyIdle": true, "error": ""],
        ])
        print("Completed 2 -> Done")

    case "install-hooks":
        if HookInstaller.install() {
            print("Installed Antigravity hooks in \(Paths.hooksFile)")
        } else {
            print("Failed to install hooks.")
            exit(1)
        }

    case "uninstall-hooks":
        if HookInstaller.uninstall() {
            print("Removed AgyNotch hooks from \(Paths.hooksFile)")
        } else {
            print("Failed to remove hooks.")
            exit(1)
        }

    case "daemon":
        let uid = getuid()
        let sub = rawArgs.count > 1 ? rawArgs[1] : ""
        switch sub {
        case "start":
            _ = runShell("launchctl enable gui/\(uid)/\(Paths.launchdLabel)")
            _ = runShell("launchctl bootstrap gui/\(uid) '\(Paths.plistPath)' 2>/dev/null || true")
            print("agy-notch daemon started")
        case "stop":
            _ = HookServer.send(["action": "quit"])
            _ = runShell("launchctl bootout gui/\(uid) '\(Paths.plistPath)' 2>/dev/null || true")
            print("agy-notch daemon stopped")
        case "restart":
            _ = HookServer.send(["action": "quit"])
            _ = runShell("launchctl bootout gui/\(uid) '\(Paths.plistPath)' 2>/dev/null || true")
            usleep(300_000)
            _ = runShell("launchctl enable gui/\(uid)/\(Paths.launchdLabel)")
            _ = runShell("launchctl bootstrap gui/\(uid) '\(Paths.plistPath)' 2>/dev/null || true")
            print("agy-notch daemon restarted")
        default:
            print("Usage: agy-notch daemon <start|stop|restart>")
            exit(1)
        }

    case "quit":
        _ = HookServer.send(["action": "quit"])

    case "--help", "-h", "help":
        printUsage()

    default:
        printUsage()
        exit(1)
    }
}
