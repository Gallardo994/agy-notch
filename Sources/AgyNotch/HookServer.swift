import Darwin
import Foundation

enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser.path
    static let dataDir = "\(home)/.local/share/agy-notch"
    static let socketPath = "\(dataDir)/hooks.sock"
    static let hooksFile = "\(home)/.gemini/config/hooks.json"
    static let summariesDBPath = "\(home)/.gemini/antigravity/conversation_summaries.db"
    static let hookKey = "agy-notch"
    static let appInstallDir = "\(home)/Applications/AgyNotch.app"
    static let cliSymlink = "\(home)/.local/bin/agy-notch"
    static let launchdLabel = "com.gallardo994.agy-notch"
    static let plistPath = "\(home)/Library/LaunchAgents/\(launchdLabel).plist"

    static func ensureDataDir() {
        try? FileManager.default.createDirectory(
            atPath: dataDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }
}

final class HookServer {
    private let socketPath: String
    private let queue = DispatchQueue(label: "com.gallardo994.agy-notch.socket")
    private var serverFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private let onMessage: ([String: Any], pid_t) -> [String: Any]?

    init(socketPath: String = Paths.socketPath, onMessage: @escaping ([String: Any], pid_t) -> [String: Any]?) {
        self.socketPath = socketPath
        self.onMessage = onMessage
    }

    deinit {
        stop()
    }

    func start() -> Bool {
        Paths.ensureDataDir()
        unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            Darwin.close(fd)
            return false
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }

        let oldMask = umask(0o077)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        umask(oldMask)

        guard bound == 0, chmod(socketPath, 0o600) == 0, listen(fd, 16) == 0 else {
            Darwin.close(fd)
            unlink(socketPath)
            return false
        }

        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        serverFD = fd

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in
            self?.acceptPending()
        }
        src.setCancelHandler { [weak self] in
            guard let self else { return }
            if self.serverFD >= 0 {
                Darwin.close(self.serverFD)
                self.serverFD = -1
            }
            unlink(self.socketPath)
        }
        acceptSource = src
        src.resume()
        return true
    }

    func stop() {
        acceptSource?.cancel()
        acceptSource = nil
    }

    private func acceptPending() {
        while true {
            let client = accept(serverFD, nil, nil)
            if client < 0 { break }

            var uid: uid_t = 0
            var gid: gid_t = 0
            guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
                Darwin.close(client)
                continue
            }

            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
            var noSigPipe: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            var peerPID: pid_t = 0
            var pidLen = socklen_t(MemoryLayout<pid_t>.size)
            _ = getsockopt(client, SOL_LOCAL, LOCAL_PEERPID, &peerPID, &pidLen)

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(fd: client, peerPID: peerPID)
            }
        }
    }

    private func handleClient(fd: Int32, peerPID: pid_t) {
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        let maxBytes = 1 << 20
        while data.count < maxBytes {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                data.append(buf, count: n)
            } else {
                break
            }
        }

        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        if let reply = onMessage(json, peerPID),
           let replyData = try? JSONSerialization.data(withJSONObject: reply) {
            replyData.withUnsafeBytes { raw in
                guard var ptr = raw.baseAddress else { return }
                var left = raw.count
                while left > 0 {
                    let written = Darwin.write(fd, ptr, left)
                    if written > 0 {
                        left -= written
                        ptr += written
                    } else if written < 0 && errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
            }
        }
    }

    static func send(_ payload: [String: Any], socketPath: String = Paths.socketPath) -> [String: Any]? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }

        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0,
              let data = try? JSONSerialization.data(withJSONObject: payload) else {
            return nil
        }

        data.withUnsafeBytes { raw in
            guard var ptr = raw.baseAddress else { return }
            var left = raw.count
            while left > 0 {
                let written = Darwin.write(fd, ptr, left)
                if written > 0 {
                    left -= written
                    ptr += written
                } else {
                    break
                }
            }
        }
        shutdown(fd, SHUT_WR)

        var replyData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                replyData.append(buf, count: n)
            } else {
                break
            }
        }

        guard !replyData.isEmpty else { return nil }
        return (try? JSONSerialization.jsonObject(with: replyData)) as? [String: Any]
    }
}

enum HookInstaller {
    private static func hookCommand(for eventName: String) -> String {
        let sock = Paths.socketPath.replacingOccurrences(of: "'", with: "'\\''")
        return "printf '{}'; { printf '{\"hook\":\"\(eventName)\",\"pid\":%d,\"lsAddress\":\"%s\",\"csrfToken\":\"%s\",\"event\":' \"$PPID\" \"${ANTIGRAVITY_LS_ADDRESS:-}\" \"${ANTIGRAVITY_CSRF_TOKEN:-}\"; cat; printf '}'; } | /usr/bin/nc -w 1 -U '\(sock)' >/dev/null 2>&1; exit 0"
    }

    static func install() -> Bool {
        let fm = FileManager.default
        let dir = (Paths.hooksFile as NSString).deletingLastPathComponent
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)

        var root: [String: Any] = [:]
        if fm.fileExists(atPath: Paths.hooksFile) {
            guard let data = fm.contents(atPath: Paths.hooksFile),
                  let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return false
            }
            root = existing
        }

        root[Paths.hookKey] = [
            "PreInvocation": [
                [
                    "type": "command",
                    "command": hookCommand(for: "PreInvocation"),
                    "timeout": 5,
                ]
            ],
            "Stop": [
                [
                    "type": "command",
                    "command": hookCommand(for: "Stop"),
                    "timeout": 5,
                ]
            ],
        ]

        guard let encoded = try? JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys]
        ) else {
            return false
        }
        do {
            try encoded.write(to: URL(fileURLWithPath: Paths.hooksFile), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func uninstall() -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: Paths.hooksFile),
              let data = fm.contents(atPath: Paths.hooksFile),
              var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return true
        }
        root.removeValue(forKey: Paths.hookKey)
        if root.isEmpty {
            try? fm.removeItem(atPath: Paths.hooksFile)
            return true
        }
        guard let encoded = try? JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys]
        ) else {
            return false
        }
        do {
            try encoded.write(to: URL(fileURLWithPath: Paths.hooksFile), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func isInstalled() -> Bool {
        guard let data = FileManager.default.contents(atPath: Paths.hooksFile),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return root[Paths.hookKey] != nil
    }
}
