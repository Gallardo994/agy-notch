import Foundation

struct NotchSnapshot: Equatable {
    enum Mode: Equatable {
        case hidden
        case active(count: Int, recentSuccess: Bool)
        case success
    }

    let mode: Mode
    let activeCount: Int
}

final class ActivityStore {
    private struct SessionEntry {
        var pid: pid_t
        var lastSeen: Date
        var waitingBackground: Bool
    }

    private let lock = NSLock()
    private var activeSessions: [String: SessionEntry] = [:]
    private var successUntil: Date?
    private var pruneTimer: Timer?
    private var successWorkItem: DispatchWorkItem?

    var onChange: ((NotchSnapshot) -> Void)?

    private let successDuration: TimeInterval = 3.2
    private let staleTimeout: TimeInterval = 600.0
    private let backgroundStaleTimeout: TimeInterval = 3600.0

    func start() {
        DispatchQueue.main.async { [weak self] in
            self?.pruneTimer?.invalidate()
            self?.pruneTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
                self?.pruneStale()
            }
        }
    }

    func stop() {
        DispatchQueue.main.async { [weak self] in
            self?.pruneTimer?.invalidate()
            self?.pruneTimer = nil
            self?.successWorkItem?.cancel()
            self?.successWorkItem = nil
        }
    }

    func handleHook(hook: String, event: [String: Any], pid: pid_t, isDemo: Bool = false) {
        if !isDemo && !Self.isAntigravityApp(event: event) {
            return
        }
        guard let convID = (event["conversationId"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !convID.isEmpty else {
            return
        }

        let now = Date()
        var scheduleSuccessClear = false

        lock.lock()
        switch hook {
        case "PreInvocation", "SessionStart":
            activeSessions[convID] = SessionEntry(pid: pid, lastSeen: now, waitingBackground: false)
        case "Stop":
            let reason = (event["terminationReason"] as? String)?.uppercased() ?? ""
            let errStr = ((event["error"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let isFailureOrCancel = !errStr.isEmpty || reason == "ERROR" || reason.contains("CANCEL")
            let fullyIdle = (event["fullyIdle"] as? Bool) ?? true

            if !fullyIdle && !isFailureOrCancel {
                activeSessions[convID] = SessionEntry(pid: pid, lastSeen: now, waitingBackground: true)
            } else {
                activeSessions.removeValue(forKey: convID)
                if !isFailureOrCancel {
                    successUntil = now.addingTimeInterval(successDuration)
                    scheduleSuccessClear = true
                }
            }
        default:
            break
        }
        let snap = computeSnapshotLocked(now: now)
        lock.unlock()

        if scheduleSuccessClear {
            scheduleSuccessExpiry()
        }
        notify(snap)
    }

    func snapshot() -> NotchSnapshot {
        lock.lock()
        let snap = computeSnapshotLocked(now: Date())
        lock.unlock()
        return snap
    }

    func statusSummary() -> [String: Any] {
        lock.lock()
        let now = Date()
        let ids = Array(activeSessions.keys).sorted()
        let snap = computeSnapshotLocked(now: now)
        lock.unlock()
        let modeStr: String
        switch snap.mode {
        case .hidden: modeStr = "idle"
        case .active(let n, let flash): modeStr = flash ? "active(\(n), success-flash)" : "active(\(n))"
        case .success: modeStr = "success"
        }
        return [
            "ok": true,
            "mode": modeStr,
            "activeCount": ids.count,
            "activeConversations": ids,
        ]
    }

    private func pruneStale() {
        let now = Date()
        lock.lock()
        let before = activeSessions.count
        activeSessions = activeSessions.filter { _, entry in
            let limit = entry.waitingBackground ? backgroundStaleTimeout : staleTimeout
            return now.timeIntervalSince(entry.lastSeen) <= limit
        }
        let expiredSuccess: Bool
        if let until = successUntil, until <= now {
            successUntil = nil
            expiredSuccess = true
        } else {
            expiredSuccess = false
        }
        let changed = (activeSessions.count != before) || expiredSuccess
        let snap = computeSnapshotLocked(now: now)
        lock.unlock()
        if changed {
            notify(snap)
        }
    }

    private func scheduleSuccessExpiry() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.successWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let now = Date()
                self.lock.lock()
                if let until = self.successUntil, until <= now.addingTimeInterval(0.05) {
                    self.successUntil = nil
                }
                let snap = self.computeSnapshotLocked(now: now)
                self.lock.unlock()
                self.notify(snap)
            }
            self.successWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + self.successDuration, execute: item)
        }
    }

    private func computeSnapshotLocked(now: Date) -> NotchSnapshot {
        let hasSuccess = (successUntil.map { $0 > now } ?? false)
        let count = activeSessions.count
        if count > 0 {
            return NotchSnapshot(mode: .active(count: count, recentSuccess: hasSuccess), activeCount: count)
        }
        if hasSuccess {
            return NotchSnapshot(mode: .success, activeCount: 0)
        }
        return NotchSnapshot(mode: .hidden, activeCount: 0)
    }

    private func notify(_ snapshot: NotchSnapshot) {
        DispatchQueue.main.async { [weak self] in
            self?.onChange?(snapshot)
        }
    }

    private static func isAntigravityApp(event: [String: Any]) -> Bool {
        let paths = [
            event["artifactDirectoryPath"] as? String,
            event["transcriptPath"] as? String,
        ].compactMap { $0 }

        if paths.isEmpty {
            return true
        }
        for path in paths {
            if path.contains("/.gemini/antigravity/") {
                return true
            }
            if path.contains("/.gemini/antigravity-cli/") || path.contains("/.gemini/antigravity-ide/") {
                return false
            }
        }
        return false
    }
}
