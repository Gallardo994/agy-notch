import Darwin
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
        var isDemo: Bool
        var generation: UInt64
        var lsAddress: String?
        var csrfToken: String?
        var transcriptPath: String?
        var initialNumSteps: Int?
        var initialTranscriptSize: UInt64
    }

    private let lock = NSLock()
    private let probeQueue = DispatchQueue(label: "com.gallardo994.agy-notch.probe", qos: .utility)
    private let urlSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 1.5
        cfg.timeoutIntervalForResource = 2.0
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()

    private var activeSessions: [String: SessionEntry] = [:]
    private var inFlightProbes: Set<String> = []
    private var nextGeneration: UInt64 = 0
    private var successUntil: Date?
    private var pruneTimer: Timer?
    private var successWorkItem: DispatchWorkItem?

    var onChange: ((NotchSnapshot) -> Void)?

    private let successDuration: TimeInterval = 3.2
    private let staleTimeout: TimeInterval = 600.0
    private let backgroundStaleTimeout: TimeInterval = 3600.0
    private let pollInterval: TimeInterval = 2.0
    private let lsProbeGracePeriod: TimeInterval = 2.0

    func start() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pruneTimer?.invalidate()
            self.pruneTimer = Timer.scheduledTimer(withTimeInterval: self.pollInterval, repeats: true) { [weak self] _ in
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

    func handleHook(
        hook: String,
        event: [String: Any],
        pid: pid_t,
        lsAddress: String? = nil,
        csrfToken: String? = nil,
        isDemo: Bool = false
    ) {
        if !isDemo && !Self.isAntigravityApp(event: event) {
            return
        }
        guard let convID = (event["conversationId"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !convID.isEmpty else {
            return
        }

        let cleanAddr = lsAddress?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanToken = csrfToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAddr = (cleanAddr?.isEmpty == false) ? cleanAddr : nil
        let resolvedToken = (cleanToken?.isEmpty == false) ? cleanToken : nil
        let resolvedTranscript = Self.resolveTranscriptPath(event: event)
        let initialSteps = event["initialNumSteps"] as? Int
        let transcriptSize = resolvedTranscript.map(Self.fileSize(atPath:)) ?? 0

        let now = Date()
        var scheduleSuccessClear = false

        lock.lock()
        let prev = activeSessions[convID]
        switch hook {
        case "PreInvocation", "SessionStart":
            nextGeneration &+= 1
            activeSessions[convID] = SessionEntry(
                pid: pid,
                lastSeen: now,
                waitingBackground: false,
                isDemo: isDemo,
                generation: nextGeneration,
                lsAddress: resolvedAddr ?? prev?.lsAddress,
                csrfToken: resolvedToken ?? prev?.csrfToken,
                transcriptPath: resolvedTranscript ?? prev?.transcriptPath,
                initialNumSteps: initialSteps ?? prev?.initialNumSteps,
                initialTranscriptSize: transcriptSize
            )
        case "Stop":
            let reason = (event["terminationReason"] as? String)?.uppercased() ?? ""
            let errStr = ((event["error"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let isFailureOrCancel = !errStr.isEmpty || reason == "ERROR" || reason.contains("CANCEL")
            let fullyIdle = (event["fullyIdle"] as? Bool) ?? true

            if !fullyIdle && !isFailureOrCancel {
                nextGeneration &+= 1
                activeSessions[convID] = SessionEntry(
                    pid: pid,
                    lastSeen: now,
                    waitingBackground: true,
                    isDemo: isDemo,
                    generation: nextGeneration,
                    lsAddress: resolvedAddr ?? prev?.lsAddress,
                    csrfToken: resolvedToken ?? prev?.csrfToken,
                    transcriptPath: resolvedTranscript ?? prev?.transcriptPath,
                    initialNumSteps: initialSteps ?? prev?.initialNumSteps,
                    initialTranscriptSize: transcriptSize
                )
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
        if activeSessions.isEmpty && successUntil == nil {
            lock.unlock()
            return
        }

        let before = activeSessions.count
        activeSessions = activeSessions.filter { _, entry in
            let limit = entry.waitingBackground ? backgroundStaleTimeout : staleTimeout
            if now.timeIntervalSince(entry.lastSeen) > limit {
                return false
            }
            if !entry.isDemo && entry.pid > 0 && !Self.isProcessAlive(entry.pid) {
                return false
            }
            return true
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
        let candidates = activeSessions.filter { convID, entry in
            !entry.isDemo && !inFlightProbes.contains(convID)
        }
        lock.unlock()

        if changed {
            notify(snap)
        }

        if !candidates.isEmpty {
            probeQueue.async { [weak self] in
                self?.reconcile(candidates: candidates, now: now)
            }
        }
    }

    private func reconcile(candidates: [String: SessionEntry], now: Date) {
        for (convID, entry) in candidates {
            if let path = entry.transcriptPath,
               Self.isTranscriptCanceled(
                   path: path,
                   initialNumSteps: entry.initialNumSteps,
                   initialSize: entry.initialTranscriptSize
               ) {
                removeIfMatching(convID: convID, generation: entry.generation)
                continue
            }

            if !entry.waitingBackground,
               now.timeIntervalSince(entry.lastSeen) >= lsProbeGracePeriod,
               let addr = entry.lsAddress,
               let token = entry.csrfToken {
                probeLanguageServer(convID: convID, generation: entry.generation, lsAddress: addr, csrfToken: token)
            }
        }
    }

    private func probeLanguageServer(convID: String, generation: UInt64, lsAddress: String, csrfToken: String) {
        guard let url = URL(string: "http://\(lsAddress)/product.v1.ConversationService/GetConversation"),
              let body = try? JSONSerialization.data(withJSONObject: ["conversationId": convID]) else {
            return
        }

        lock.lock()
        if inFlightProbes.contains(convID) {
            lock.unlock()
            return
        }
        inFlightProbes.insert(convID)
        lock.unlock()

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        req.setValue(csrfToken, forHTTPHeaderField: "x-antigravity-csrf-token")

        urlSession.dataTask(with: req) { [weak self] data, response, _ in
            guard let self else { return }
            self.lock.lock()
            self.inFlightProbes.remove(convID)
            self.lock.unlock()

            guard let http = response as? HTTPURLResponse,
                  http.statusCode == 200,
                  let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let state = json["state"] as? [String: Any],
                  let runState = state["runState"] as? String else {
                return
            }

            if runState == "RUN_STATE_IDLE" {
                self.removeIfMatching(convID: convID, generation: generation)
            }
        }.resume()
    }

    private func removeIfMatching(convID: String, generation: UInt64) {
        let now = Date()
        lock.lock()
        guard let current = activeSessions[convID], current.generation == generation else {
            lock.unlock()
            return
        }
        activeSessions.removeValue(forKey: convID)
        let snap = computeSnapshotLocked(now: now)
        lock.unlock()
        notify(snap)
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

    private static func isProcessAlive(_ pid: pid_t) -> Bool {
        if kill(pid, 0) == 0 {
            return true
        }
        return errno == EPERM
    }

    private static func resolveTranscriptPath(event: [String: Any]) -> String? {
        if let raw = (event["transcriptPath"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return raw
        }
        if let artDir = (event["artifactDirectoryPath"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !artDir.isEmpty {
            return (artDir as NSString).appendingPathComponent(".system_generated/logs/transcript.jsonl")
        }
        return nil
    }

    private static func fileSize(atPath path: String) -> UInt64 {
        var st = stat()
        guard stat(path, &st) == 0 else { return 0 }
        return UInt64(max(0, st.st_size))
    }

    private static func isTranscriptCanceled(
        path: String,
        initialNumSteps: Int?,
        initialSize: UInt64
    ) -> Bool {
        let size = fileSize(atPath: path)
        guard size > 0 else { return false }

        guard let fh = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? fh.close() }

        let window: UInt64 = 65_536
        let offset = size > window ? (size - window) : 0
        do {
            try fh.seek(toOffset: offset)
        } catch {
            return false
        }
        guard let data = try? fh.readToEnd(), !data.isEmpty else { return false }

        var end = data.count
        while end > 0 && (data[end - 1] == 0x0A || data[end - 1] == 0x0D) {
            end -= 1
        }
        guard end > 0 else { return false }

        var start = end - 1
        while start > 0 && data[start - 1] != 0x0A {
            start -= 1
        }
        let lineData = data.subdata(in: start..<end)
        guard let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              let status = (json["status"] as? String)?.uppercased() else {
            return false
        }

        guard status == "CANCELED" || status == "CANCELLED" else {
            return false
        }

        if let initialNumSteps, let stepIndex = json["step_index"] as? Int {
            return stepIndex >= initialNumSteps
        }
        return size > initialSize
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
