import Darwin
import Foundation

enum WaitingKind: String, Equatable {
    case permission
    case question
}

struct NotchSnapshot: Equatable {
    enum Mode: Equatable {
        case hidden
        case active(count: Int, recentSuccess: Bool, waiting: WaitingKind?)
        case success
    }

    let mode: Mode
    let activeCount: Int
    let waitingCount: Int
}

final class ActivityStore {
    private struct PendingRequirement: Equatable {
        let kind: WaitingKind
        let delay: TimeInterval
    }

    private struct SessionEntry {
        var pid: pid_t
        var lastSeen: Date
        var waitingBackground: Bool
        var isDemo: Bool
        var generation: UInt64
        var lsAddress: String?
        var csrfToken: String?
        var transcriptPath: String?
        var artifactDirectoryPath: String?
        var workspacePaths: [String]
        var initialNumSteps: Int?
        var initialTranscriptSize: UInt64
        var lastCheckedTranscriptSize: UInt64
        var lastLSProbe: Date?
        var trackedPlannerStep: Int?
        var trackedPlannerFirstSeen: Date?
        var pendingRequirements: [PendingRequirement]
        var waitingKind: WaitingKind?
        var demoWaitingKind: WaitingKind?
    }

    private enum TranscriptInspection {
        case unchanged
        case canceled
        case active(plannerStep: Int?, mtime: Date?, requirements: [PendingRequirement])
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
    private let pollInterval: TimeInterval = 0.5
    private let lsProbeInterval: TimeInterval = 2.0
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
        let resolvedArtifactDir = (event["artifactDirectoryPath"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedWorkspaces = (event["workspacePaths"] as? [String])?
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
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
                artifactDirectoryPath: (resolvedArtifactDir?.isEmpty == false ? resolvedArtifactDir : nil) ?? prev?.artifactDirectoryPath,
                workspacePaths: (resolvedWorkspaces?.isEmpty == false ? resolvedWorkspaces! : nil) ?? prev?.workspacePaths ?? [],
                initialNumSteps: initialSteps ?? prev?.initialNumSteps,
                initialTranscriptSize: transcriptSize,
                lastCheckedTranscriptSize: 0,
                lastLSProbe: nil,
                trackedPlannerStep: nil,
                trackedPlannerFirstSeen: nil,
                pendingRequirements: [],
                waitingKind: nil,
                demoWaitingKind: nil
            )
        case "DemoWaiting":
            if isDemo, var entry = activeSessions[convID] {
                let raw = (event["waitingKind"] as? String)?.lowercased() ?? ""
                let kind = WaitingKind(rawValue: raw)
                entry.lastSeen = now
                entry.demoWaitingKind = kind
                entry.waitingKind = kind
                activeSessions[convID] = entry
            }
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
                    artifactDirectoryPath: (resolvedArtifactDir?.isEmpty == false ? resolvedArtifactDir : nil) ?? prev?.artifactDirectoryPath,
                    workspacePaths: (resolvedWorkspaces?.isEmpty == false ? resolvedWorkspaces! : nil) ?? prev?.workspacePaths ?? [],
                    initialNumSteps: initialSteps ?? prev?.initialNumSteps,
                    initialTranscriptSize: transcriptSize,
                    lastCheckedTranscriptSize: transcriptSize,
                    lastLSProbe: prev?.lastLSProbe,
                    trackedPlannerStep: nil,
                    trackedPlannerFirstSeen: nil,
                    pendingRequirements: [],
                    waitingKind: nil,
                    demoWaitingKind: nil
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
        let waitingIDs = activeSessions.filter { $0.value.waitingKind != nil }.map(\.key).sorted()
        let snap = computeSnapshotLocked(now: now)
        lock.unlock()
        let modeStr: String
        var waitingKindStr = ""
        switch snap.mode {
        case .hidden: modeStr = "idle"
        case .active(let n, let flash, let waiting):
            if let waiting {
                waitingKindStr = waiting.rawValue
                modeStr = "active(\(n), waiting:\(waiting.rawValue))"
            } else {
                modeStr = flash ? "active(\(n), success-flash)" : "active(\(n))"
            }
        case .success: modeStr = "success"
        }
        return [
            "ok": true,
            "mode": modeStr,
            "activeCount": ids.count,
            "waitingCount": snap.waitingCount,
            "waitingKind": waitingKindStr,
            "activeConversations": ids,
            "waitingConversations": waitingIDs,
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
        var changed = false
        activeSessions = activeSessions.filter { _, entry in
            let limit = (entry.waitingBackground || entry.waitingKind != nil) ? backgroundStaleTimeout : staleTimeout
            if now.timeIntervalSince(entry.lastSeen) > limit {
                return false
            }
            if !entry.isDemo && entry.pid > 0 && !Self.isProcessAlive(entry.pid) {
                return false
            }
            return true
        }
        if activeSessions.count != before {
            changed = true
        }

        for (convID, var entry) in activeSessions where !entry.isDemo && !entry.waitingBackground {
            let computed = Self.resolveWaitingKind(
                requirements: entry.pendingRequirements,
                firstSeen: entry.trackedPlannerFirstSeen,
                now: now
            )
            if computed != entry.waitingKind {
                entry.waitingKind = computed
                activeSessions[convID] = entry
                changed = true
            }
        }

        if let until = successUntil, until <= now {
            successUntil = nil
            changed = true
        }

        let snap = computeSnapshotLocked(now: now)
        let candidates = activeSessions.filter { _, entry in
            !entry.isDemo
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
            if let path = entry.transcriptPath {
                let (size, mtime) = Self.fileStats(atPath: path)
                if size != entry.lastCheckedTranscriptSize {
                    let inspection = Self.inspectTranscript(
                        path: path,
                        size: size,
                        mtime: mtime,
                        initialNumSteps: entry.initialNumSteps,
                        initialSize: entry.initialTranscriptSize,
                        workspacePaths: entry.workspacePaths,
                        artifactDirectoryPath: entry.artifactDirectoryPath
                    )
                    switch inspection {
                    case .canceled:
                        removeIfMatching(convID: convID, generation: entry.generation)
                        continue
                    case .unchanged:
                        break
                    case .active(let plannerStep, let fileMTime, let requirements):
                        updateTranscriptState(
                            convID: convID,
                            generation: entry.generation,
                            size: size,
                            plannerStep: plannerStep,
                            fileMTime: fileMTime,
                            requirements: requirements,
                            now: now
                        )
                    }
                }
            }

            let dueForLSProbe = entry.lastLSProbe.map { now.timeIntervalSince($0) >= lsProbeInterval } ?? true
            if !entry.waitingBackground,
               dueForLSProbe,
               now.timeIntervalSince(entry.lastSeen) >= lsProbeGracePeriod,
               let addr = entry.lsAddress,
               let token = entry.csrfToken {
                probeLanguageServer(convID: convID, generation: entry.generation, lsAddress: addr, csrfToken: token, now: now)
            }
        }
    }

    private func updateTranscriptState(
        convID: String,
        generation: UInt64,
        size: UInt64,
        plannerStep: Int?,
        fileMTime: Date?,
        requirements: [PendingRequirement],
        now: Date
    ) {
        lock.lock()
        guard var current = activeSessions[convID], current.generation == generation else {
            lock.unlock()
            return
        }
        current.lastCheckedTranscriptSize = size

        if current.waitingBackground {
            activeSessions[convID] = current
            lock.unlock()
            return
        }

        if let plannerStep, !requirements.isEmpty {
            if current.trackedPlannerStep != plannerStep {
                current.trackedPlannerStep = plannerStep
                if let fileMTime {
                    current.trackedPlannerFirstSeen = min(now, max(current.lastSeen, fileMTime))
                } else {
                    current.trackedPlannerFirstSeen = now
                }
            }
            current.pendingRequirements = requirements
        } else {
            current.trackedPlannerStep = plannerStep
            current.trackedPlannerFirstSeen = nil
            current.pendingRequirements = []
        }

        let newWaiting = Self.resolveWaitingKind(
            requirements: current.pendingRequirements,
            firstSeen: current.trackedPlannerFirstSeen,
            now: now
        )
        let changed = (newWaiting != current.waitingKind)
        current.waitingKind = newWaiting
        activeSessions[convID] = current
        let snap = computeSnapshotLocked(now: now)
        lock.unlock()

        if changed {
            notify(snap)
        }
    }

    private func probeLanguageServer(
        convID: String,
        generation: UInt64,
        lsAddress: String,
        csrfToken: String,
        now: Date
    ) {
        guard let url = URL(string: "http://\(lsAddress)/product.v1.ConversationService/GetConversation"),
              let body = try? JSONSerialization.data(withJSONObject: ["conversationId": convID]) else {
            return
        }

        lock.lock()
        if inFlightProbes.contains(convID) {
            lock.unlock()
            return
        }
        if var current = activeSessions[convID], current.generation == generation {
            current.lastLSProbe = now
            activeSessions[convID] = current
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
            var waitingCount = 0
            var aggregatedKind: WaitingKind?
            for entry in activeSessions.values {
                guard let kind = entry.waitingKind else { continue }
                waitingCount += 1
                if aggregatedKind == nil || kind == .permission {
                    aggregatedKind = kind
                }
            }
            return NotchSnapshot(
                mode: .active(count: count, recentSuccess: hasSuccess, waiting: aggregatedKind),
                activeCount: count,
                waitingCount: waitingCount
            )
        }
        if hasSuccess {
            return NotchSnapshot(mode: .success, activeCount: 0, waitingCount: 0)
        }
        return NotchSnapshot(mode: .hidden, activeCount: 0, waitingCount: 0)
    }

    private func notify(_ snapshot: NotchSnapshot) {
        DispatchQueue.main.async { [weak self] in
            self?.onChange?(snapshot)
        }
    }

    private static func resolveWaitingKind(
        requirements: [PendingRequirement],
        firstSeen: Date?,
        now: Date
    ) -> WaitingKind? {
        guard !requirements.isEmpty, let firstSeen else { return nil }
        let elapsed = max(0, now.timeIntervalSince(firstSeen))
        var resolved: WaitingKind?
        for req in requirements where elapsed >= req.delay {
            if resolved == nil || req.kind == .permission {
                resolved = req.kind
            }
        }
        return resolved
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
        fileStats(atPath: path).size
    }

    private static func fileStats(atPath path: String) -> (size: UInt64, mtime: Date?) {
        var st = stat()
        guard stat(path, &st) == 0 else { return (0, nil) }
        let size = UInt64(max(0, st.st_size))
        let sec = TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
        return (size, Date(timeIntervalSince1970: sec))
    }

    private static func inspectTranscript(
        path: String,
        size: UInt64,
        mtime: Date?,
        initialNumSteps: Int?,
        initialSize: UInt64,
        workspacePaths: [String],
        artifactDirectoryPath: String?
    ) -> TranscriptInspection {
        guard size > 0, let fh = FileHandle(forReadingAtPath: path) else { return .unchanged }
        defer { try? fh.close() }

        let window: UInt64 = 262_144
        let offset = size > window ? (size - window) : 0
        do {
            try fh.seek(toOffset: offset)
        } catch {
            return .unchanged
        }
        guard let data = try? fh.readToEnd(), !data.isEmpty else { return .unchanged }

        var records: [[String: Any]] = []
        var cursor = 0
        if offset > 0 {
            while cursor < data.count && data[cursor] != 0x0A {
                cursor += 1
            }
            if cursor < data.count {
                cursor += 1
            }
        }

        while cursor < data.count {
            var lineEnd = cursor
            while lineEnd < data.count && data[lineEnd] != 0x0A {
                lineEnd += 1
            }
            var trimmedEnd = lineEnd
            while trimmedEnd > cursor && data[trimmedEnd - 1] == 0x0D {
                trimmedEnd -= 1
            }
            if trimmedEnd > cursor {
                let lineData = data.subdata(in: cursor..<trimmedEnd)
                if let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] {
                    records.append(json)
                }
            }
            cursor = lineEnd + 1
        }

        guard let last = records.last else { return .unchanged }

        if let status = (last["status"] as? String)?.uppercased(),
           status == "CANCELED" || status == "CANCELLED" {
            if let initialNumSteps, let stepIndex = last["step_index"] as? Int {
                if stepIndex >= initialNumSteps {
                    return .canceled
                }
            } else if size > initialSize {
                return .canceled
            }
        }

        var latestPlannerIdx: Int?
        for idx in records.indices.reversed() {
            let recType = (records[idx]["type"] as? String)?.uppercased() ?? ""
            if recType == "USER_INPUT" {
                return .active(plannerStep: nil, mtime: mtime, requirements: [])
            }
            if recType == "PLANNER_RESPONSE" {
                latestPlannerIdx = idx
                break
            }
        }

        guard let plannerIdx = latestPlannerIdx else {
            return .active(plannerStep: nil, mtime: mtime, requirements: [])
        }
        let planner = records[plannerIdx]
        guard let plannerStep = planner["step_index"] as? Int else {
            return .active(plannerStep: nil, mtime: mtime, requirements: [])
        }
        if let initialNumSteps, plannerStep < initialNumSteps {
            return .active(plannerStep: nil, mtime: mtime, requirements: [])
        }
        guard let toolCalls = planner["tool_calls"] as? [[String: Any]], !toolCalls.isEmpty else {
            return .active(plannerStep: plannerStep, mtime: mtime, requirements: [])
        }

        var completedStepIndices: Set<Int> = []
        if plannerIdx + 1 < records.count {
            for rec in records[(plannerIdx + 1)...] {
                let recType = (rec["type"] as? String)?.uppercased() ?? ""
                if recType == "SYSTEM_MESSAGE" { continue }
                if let idx = rec["step_index"] as? Int, idx > plannerStep {
                    completedStepIndices.insert(idx)
                }
            }
        }

        var requirements: [PendingRequirement] = []
        for (offsetIdx, call) in toolCalls.enumerated() {
            let expectedStep = plannerStep + 1 + offsetIdx
            if completedStepIndices.contains(expectedStep) {
                continue
            }
            guard let name = call["name"] as? String else { continue }
            let args = (call["args"] as? [String: Any]) ?? [:]
            if let req = classifyPendingTool(
                name: name,
                args: args,
                workspacePaths: workspacePaths,
                artifactDirectoryPath: artifactDirectoryPath
            ) {
                requirements.append(req)
            }
        }

        return .active(plannerStep: plannerStep, mtime: mtime, requirements: requirements)
    }

    private static func classifyPendingTool(
        name: String,
        args: [String: Any],
        workspacePaths: [String],
        artifactDirectoryPath: String?
    ) -> PendingRequirement? {
        let lower = name.lowercased()
        switch lower {
        case "ask_question", "notify_user":
            return PendingRequirement(kind: .question, delay: 0.0)
        case "ask_custom_permission":
            return PendingRequirement(kind: .permission, delay: 0.0)
        case "run_command", "run_shell_command":
            if decodeArgBool(args["BypassSandbox"]) == true {
                return PendingRequirement(kind: .permission, delay: 1.5)
            }
            let waitMs = decodeArgDouble(args["WaitMsBeforeAsync"]) ?? 5000.0
            let clampedSec = min(max(waitMs / 1000.0, 0.5), 10.0)
            return PendingRequirement(kind: .permission, delay: clampedSec + 1.5)
        case "read_file", "write_file", "edit_file",
             "view_file", "write_to_file", "replace_file_content", "multi_replace_file_content",
             "list_dir", "find_by_name", "grep_search":
            let targetPath = decodeArgString(
                args["Path"]
                    ?? args["TargetFile"]
                    ?? args["AbsolutePath"]
                    ?? args["DirectoryPath"]
                    ?? args["SearchPath"]
            )
            if let targetPath,
               isOutsideAllowedRoots(
                   path: targetPath,
                   workspacePaths: workspacePaths,
                   artifactDirectoryPath: artifactDirectoryPath
               ) {
                return PendingRequirement(kind: .permission, delay: 1.5)
            }
            return PendingRequirement(kind: .permission, delay: 3.0)
        default:
            return nil
        }
    }

    private static func isOutsideAllowedRoots(
        path: String,
        workspacePaths: [String],
        artifactDirectoryPath: String?
    ) -> Bool {
        let standardized = (path as NSString).standardizingPath
        guard standardized.hasPrefix("/") else { return false }
        var allowed = workspacePaths.map { ($0 as NSString).standardizingPath }
        if let artifactDirectoryPath, !artifactDirectoryPath.isEmpty {
            allowed.append((artifactDirectoryPath as NSString).standardizingPath)
        }
        allowed.append("/tmp")
        allowed.append("/private/tmp")
        for root in allowed where !root.isEmpty {
            if standardized == root || standardized.hasPrefix(root.hasSuffix("/") ? root : root + "/") {
                return false
            }
        }
        return !workspacePaths.isEmpty
    }

    private static func decodeArgString(_ raw: Any?) -> String? {
        guard let raw else { return nil }
        if let s = raw as? String {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count >= 2, trimmed.hasPrefix("\""), trimmed.hasSuffix("\""),
               let data = trimmed.data(using: .utf8),
               let decoded = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? String {
                return decoded
            }
            return trimmed
        }
        return String(describing: raw)
    }

    private static func decodeArgBool(_ raw: Any?) -> Bool? {
        if let b = raw as? Bool { return b }
        if let n = raw as? NSNumber { return n.boolValue }
        if let s = decodeArgString(raw)?.lowercased() {
            if s == "true" || s == "1" { return true }
            if s == "false" || s == "0" { return false }
        }
        return nil
    }

    private static func decodeArgDouble(_ raw: Any?) -> Double? {
        if let d = raw as? Double { return d }
        if let i = raw as? Int { return Double(i) }
        if let s = decodeArgString(raw) { return Double(s) }
        return nil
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
