import Darwin
import Foundation
import SQLite3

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
        var lastCheckedTranscriptSize: UInt64
        var lastLSProbe: Date?
        var transcriptWaiting: WaitingKind?
        var waitingKind: WaitingKind?
    }

    private enum TranscriptInspection {
        case unchanged
        case canceled
        case active(waiting: WaitingKind?)
    }

    private let lock = NSLock()
    private let summariesDBPath: String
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

    init(summariesDBPath: String = Paths.summariesDBPath) {
        self.summariesDBPath = summariesDBPath
    }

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
                initialTranscriptSize: transcriptSize,
                lastCheckedTranscriptSize: 0,
                lastLSProbe: nil,
                transcriptWaiting: nil,
                waitingKind: nil
            )
        case "DemoWaiting":
            if isDemo, var entry = activeSessions[convID] {
                let raw = (event["waitingKind"] as? String)?.lowercased() ?? ""
                entry.lastSeen = now
                entry.waitingKind = WaitingKind(rawValue: raw)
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
                    initialNumSteps: initialSteps ?? prev?.initialNumSteps,
                    initialTranscriptSize: transcriptSize,
                    lastCheckedTranscriptSize: transcriptSize,
                    lastLSProbe: prev?.lastLSProbe,
                    transcriptWaiting: nil,
                    waitingKind: nil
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
        let dbWaitingByConv = Self.queryWaitingConversations(
            dbPath: summariesDBPath,
            activeIDs: Set(candidates.keys)
        )

        for (convID, entry) in candidates {
            var checkedSize: UInt64?
            var transcriptWaitingUpdate: WaitingKind??

            if let path = entry.transcriptPath {
                let size = Self.fileSize(atPath: path)
                if size != entry.lastCheckedTranscriptSize {
                    let inspection = Self.inspectTranscript(
                        path: path,
                        size: size,
                        initialNumSteps: entry.initialNumSteps,
                        initialSize: entry.initialTranscriptSize
                    )
                    switch inspection {
                    case .canceled:
                        removeIfMatching(convID: convID, generation: entry.generation)
                        continue
                    case .unchanged:
                        break
                    case .active(let waiting):
                        checkedSize = size
                        transcriptWaitingUpdate = .some(waiting)
                    }
                }
            }

            let dbWaiting = dbWaitingByConv?[convID]
            if checkedSize != nil || dbWaiting != nil {
                updateSessionState(
                    convID: convID,
                    generation: entry.generation,
                    checkedSize: checkedSize,
                    transcriptWaiting: transcriptWaitingUpdate,
                    dbWaiting: dbWaiting,
                    now: now
                )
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

    private func updateSessionState(
        convID: String,
        generation: UInt64,
        checkedSize: UInt64?,
        transcriptWaiting: WaitingKind??,
        dbWaiting: Bool?,
        now: Date
    ) {
        lock.lock()
        guard var current = activeSessions[convID], current.generation == generation else {
            lock.unlock()
            return
        }
        if let checkedSize {
            current.lastCheckedTranscriptSize = checkedSize
        }
        if let transcriptWaiting {
            current.transcriptWaiting = transcriptWaiting
        }

        let resolvedWaiting: WaitingKind?
        if let dbWaiting {
            if dbWaiting {
                resolvedWaiting = (current.transcriptWaiting == .question) ? .question : .permission
            } else {
                resolvedWaiting = nil
            }
        } else if current.waitingBackground {
            resolvedWaiting = nil
        } else {
            resolvedWaiting = current.transcriptWaiting
        }

        let changed = (resolvedWaiting != current.waitingKind)
        current.waitingKind = resolvedWaiting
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

    private static func inspectTranscript(
        path: String,
        size: UInt64,
        initialNumSteps: Int?,
        initialSize: UInt64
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
                return .active(waiting: nil)
            }
            if recType == "PLANNER_RESPONSE" {
                latestPlannerIdx = idx
                break
            }
        }

        guard let plannerIdx = latestPlannerIdx else {
            return .active(waiting: nil)
        }
        let planner = records[plannerIdx]
        guard let plannerStep = planner["step_index"] as? Int else {
            return .active(waiting: nil)
        }
        if let initialNumSteps, plannerStep < initialNumSteps {
            return .active(waiting: nil)
        }
        guard let toolCalls = planner["tool_calls"] as? [[String: Any]], !toolCalls.isEmpty else {
            return .active(waiting: nil)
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

        var waiting: WaitingKind?
        for (offsetIdx, call) in toolCalls.enumerated() {
            let expectedStep = plannerStep + 1 + offsetIdx
            if completedStepIndices.contains(expectedStep) {
                continue
            }
            guard let name = (call["name"] as? String)?.lowercased() else { continue }
            switch name {
            case "ask_question", "notify_user":
                if waiting == nil {
                    waiting = .question
                }
            case "ask_custom_permission":
                waiting = .permission
            default:
                break
            }
        }

        return .active(waiting: waiting)
    }

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func rawSummaryHasWaitingStep(_ bytes: UnsafeRawPointer?, length: Int) -> Bool {
        guard let bytes, length > 0 else { return false }
        let buf = bytes.assumingMemoryBound(to: UInt8.self)
        var i = 0

        func readVarint() -> UInt64? {
            var val: UInt64 = 0
            var shift: UInt64 = 0
            while i < length {
                let b = buf[i]
                i += 1
                val |= UInt64(b & 0x7F) << shift
                if (b & 0x80) == 0 {
                    return val
                }
                shift += 7
                if shift >= 64 {
                    return nil
                }
            }
            return nil
        }

        while i < length {
            guard let key = readVarint() else { break }
            let fieldNumber = key >> 3
            let wireType = key & 0x07
            switch wireType {
            case 0:
                guard readVarint() != nil else { return false }
            case 1:
                guard i + 8 <= length else { return false }
                i += 8
            case 2:
                guard let lenU64 = readVarint(), lenU64 <= UInt64(length - i) else { return false }
                let len = Int(lenU64)
                if fieldNumber == 8 && len > 0 {
                    return true
                }
                i += len
            case 5:
                guard i + 4 <= length else { return false }
                i += 4
            default:
                return false
            }
        }
        return false
    }

    private static func queryWaitingConversations(
        dbPath: String,
        activeIDs: Set<String>
    ) -> [String: Bool]? {
        guard !activeIDs.isEmpty, FileManager.default.fileExists(atPath: dbPath) else {
            return nil
        }

        var db: OpaquePointer?
        let openRC = sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE, nil)
        if openRC != SQLITE_OK {
            if let db { sqlite3_close(db) }
            db = nil
            guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, db != nil else {
                if let db { sqlite3_close(db) }
                return nil
            }
        }
        guard let db else { return nil }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 150)
        sqlite3_exec(db, "PRAGMA query_only = ON;", nil, nil, nil)

        var result: [String: Bool] = [:]

        var directStmt: OpaquePointer?
        let directSQL = "SELECT has_waiting_steps, killed, raw_summary FROM conversation_summaries WHERE conversation_id = ?1 LIMIT 1"
        if sqlite3_prepare_v2(db, directSQL, -1, &directStmt, nil) == SQLITE_OK, let directStmt {
            defer { sqlite3_finalize(directStmt) }
            for convID in activeIDs {
                sqlite3_reset(directStmt)
                sqlite3_clear_bindings(directStmt)
                sqlite3_bind_text(directStmt, 1, convID, -1, sqliteTransient)
                if sqlite3_step(directStmt) == SQLITE_ROW {
                    let hasWaitingCol = sqlite3_column_int(directStmt, 0) != 0
                    let killed = sqlite3_column_int(directStmt, 1) != 0
                    let rawPtr = sqlite3_column_blob(directStmt, 2)
                    let rawLen = Int(sqlite3_column_bytes(directStmt, 2))
                    let hasWaitingProto = rawSummaryHasWaitingStep(rawPtr, length: rawLen)
                    result[convID] = (hasWaitingCol || hasWaitingProto) && !killed
                }
            }
        } else {
            return nil
        }

        var activeStmt: OpaquePointer?
        let activeSQL = """
        SELECT conversation_id, parent_conversation_id, spawner_conversation_id, has_waiting_steps, raw_summary
        FROM conversation_summaries
        WHERE killed = 0
          AND (has_waiting_steps != 0
               OR not_fully_idle != 0
               OR status IN ('CASCADE_RUN_STATUS_RUNNING', 'CASCADE_RUN_STATUS_BUSY', 'CASCADE_RUN_STATUS_CANCELING'))
        """
        if sqlite3_prepare_v2(db, activeSQL, -1, &activeStmt, nil) == SQLITE_OK, let activeStmt {
            defer { sqlite3_finalize(activeStmt) }
            var unmatchedWaiting: [String] = []
            while sqlite3_step(activeStmt) == SQLITE_ROW {
                let hasWaitingCol = sqlite3_column_int(activeStmt, 3) != 0
                let rawPtr = sqlite3_column_blob(activeStmt, 4)
                let rawLen = Int(sqlite3_column_bytes(activeStmt, 4))
                guard hasWaitingCol || rawSummaryHasWaitingStep(rawPtr, length: rawLen) else {
                    continue
                }

                let cid = sqlite3_column_text(activeStmt, 0).map { String(cString: $0) } ?? ""
                let parent = sqlite3_column_text(activeStmt, 1).map { String(cString: $0) } ?? ""
                let spawner = sqlite3_column_text(activeStmt, 2).map { String(cString: $0) } ?? ""

                if activeIDs.contains(cid) {
                    result[cid] = true
                } else if !parent.isEmpty && activeIDs.contains(parent) {
                    result[parent] = true
                } else if !spawner.isEmpty && activeIDs.contains(spawner) {
                    result[spawner] = true
                } else if !cid.isEmpty {
                    unmatchedWaiting.append(cid)
                }
            }

            if !unmatchedWaiting.isEmpty {
                var parentStmt: OpaquePointer?
                let parentSQL = "SELECT parent_id FROM conversation_parents WHERE conversation_id = ?1 LIMIT 1"
                if sqlite3_prepare_v2(db, parentSQL, -1, &parentStmt, nil) == SQLITE_OK, let parentStmt {
                    defer { sqlite3_finalize(parentStmt) }
                    for waitingID in unmatchedWaiting {
                        var cursor = waitingID
                        for _ in 0..<8 {
                            sqlite3_reset(parentStmt)
                            sqlite3_clear_bindings(parentStmt)
                            sqlite3_bind_text(parentStmt, 1, cursor, -1, sqliteTransient)
                            guard sqlite3_step(parentStmt) == SQLITE_ROW,
                                  let ptr = sqlite3_column_text(parentStmt, 0) else {
                                break
                            }
                            let parentID = String(cString: ptr)
                            if parentID.isEmpty || parentID == cursor {
                                break
                            }
                            if activeIDs.contains(parentID) {
                                result[parentID] = true
                                break
                            }
                            cursor = parentID
                        }
                    }
                }
            }
        }

        return result.isEmpty ? nil : result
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
