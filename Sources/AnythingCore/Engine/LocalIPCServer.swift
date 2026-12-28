import Foundation
import Darwin

/// 本地只读 Unix Domain Socket IPC 服务端与客户端。
/// 仅供本机当前用户（socket 权限 0600）通过 MCP 桥接或 CLI 进行毫秒级只读文件索引查询。
public final class LocalIPCServer {
    public struct SecurityPolicy {
        public var allowedPaths: [String]
        public var hideSensitivePaths: Bool

        public init(allowedPaths: [String] = [], hideSensitivePaths: Bool = true) {
            self.allowedPaths = AppSettings.normalizePaths(allowedPaths)
            self.hideSensitivePaths = hideSensitivePaths
        }
    }

    public static var defaultSocketPath: String {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("Anything", isDirectory: true)
        return dir.appendingPathComponent("ipc.sock").path
    }

    private let fileIndex: FileIndex
    private let searchEngine = SearchEngine()
    private let socketPath: String
    private let policyProvider: () -> SecurityPolicy

    private let acceptQueue = DispatchQueue(label: "com.local.Anything.IPC.Accept", qos: .userInitiated)
    private let clientQueue = DispatchQueue(label: "com.local.Anything.IPC.Client", qos: .userInitiated, attributes: .concurrent)
    private let stateLock = NSLock()
    private var listenFD: Int32 = -1
    private var isRunning: Bool = false

    private static let sensitivePathSegments: [String] = [
        "/.ssh/",
        "/.gnupg/",
        "/.aws/",
        "/.kube/",
        "/library/keychains/",
        "/library/cookies/",
        "/1password",
        "/.password-store/"
    ]

    private static let sensitiveExactNames: Set<String> = [
        ".env", ".env.local", ".env.production", ".env.development",
        ".netrc", ".npmrc", ".pypirc", "id_rsa", "id_ed25519", "id_ecdsa",
        "credentials", "credentials.json", "secrets.json", "login data"
    ]

    public init(
        fileIndex: FileIndex,
        socketPath: String = LocalIPCServer.defaultSocketPath,
        policyProvider: @escaping () -> SecurityPolicy = {
            SecurityPolicy(
                allowedPaths: AppSettings.shared.mcpAllowedPaths,
                hideSensitivePaths: AppSettings.shared.mcpHideSensitivePaths
            )
        }
    ) {
        self.fileIndex = fileIndex
        self.socketPath = socketPath
        self.policyProvider = policyProvider
    }

    deinit {
        stop()
    }

    @discardableResult
    public func start() -> Bool {
        stateLock.lock()
        if isRunning {
            stateLock.unlock()
            return true
        }
        stateLock.unlock()

        let parentDir = (socketPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: parentDir, withIntermediateDirectories: true)
        unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8Path = Array(socketPath.utf8)
        guard utf8Path.count < maxLen else {
            close(fd)
            return false
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for i in 0..<utf8Path.count {
                raw[i] = utf8Path[i]
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            close(fd)
            return false
        }

        // 仅允许当前用户读写该 Unix Socket
        chmod(socketPath, 0o600)

        guard listen(fd, 16) == 0 else {
            close(fd)
            unlink(socketPath)
            return false
        }

        stateLock.lock()
        listenFD = fd
        isRunning = true
        stateLock.unlock()

        acceptQueue.async { [weak self] in
            self?.acceptLoop(fd: fd)
        }
        return true
    }

    public func stop() {
        stateLock.lock()
        let fd = listenFD
        listenFD = -1
        let wasRunning = isRunning
        isRunning = false
        stateLock.unlock()

        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        if wasRunning {
            unlink(socketPath)
        }
    }

    private func acceptLoop(fd: Int32) {
        while true {
            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr -> Int32 in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.accept(fd, saPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                stateLock.lock()
                let running = isRunning
                stateLock.unlock()
                if !running { break }
                if errno == EINTR { continue }
                break
            }

            clientQueue.async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }

        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let maxRequestBytes = 256 * 1024

        while buffer.count < maxRequestBytes {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(contentsOf: chunk[0..<n])
            if chunk[0..<n].contains(0x0A) { // '\n'
                break
            }
        }

        let responseDict = processRequestData(buffer)
        guard var outData = try? JSONSerialization.data(withJSONObject: responseDict, options: []) else {
            return
        }
        outData.append(0x0A)
        outData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var totalSent = 0
            while totalSent < raw.count {
                let sent = write(fd, base.advanced(by: totalSent), raw.count - totalSent)
                if sent <= 0 { break }
                totalSent += sent
            }
        }
    }

    public func processRequestData(_ data: Data) -> [String: Any] {
        guard let obj = try? JSONSerialization.jsonObject(with: data, options: []),
              let req = obj as? [String: Any],
              let command = req["command"] as? String else {
            return ["ok": false, "error": "Invalid JSON request or missing command"]
        }

        switch command {
        case "status":
            return handleStatus()
        case "search":
            return handleSearch(req)
        default:
            return ["ok": false, "error": "Unsupported command: \(command)"]
        }
    }

    private func handleStatus() -> [String: Any] {
        let policy = policyProvider()
        let iso = ISO8601DateFormatter()
        let lastScan = fileIndex.lastScanDate.map { iso.string(from: $0) } ?? ""
        return [
            "ok": true,
            "total_entries": fileIndex.count,
            "total_directories": fileIndex.directoryCount,
            "last_scan_iso": lastScan,
            "allowed_paths": policy.allowedPaths,
            "hide_sensitive_paths": policy.hideSensitivePaths,
            "socket_path": socketPath
        ]
    }

    private func handleSearch(_ req: [String: Any]) -> [String: Any] {
        let t0 = CFAbsoluteTimeGetCurrent()
        let policy = policyProvider()

        let queryText = (req["query"] as? String) ?? ""
        let matchPath = (req["match_path"] as? Bool) ?? false
        let matchCase = (req["match_case"] as? Bool) ?? false
        let useRegex = (req["use_regex"] as? Bool) ?? false

        let categoryStr = ((req["category"] as? String) ?? "all").lowercased()
        let category: FileCategory = {
            switch categoryStr {
            case "folder", "folders", "dir": return .folder
            case "image", "images": return .image
            case "video", "videos": return .video
            case "audio": return .audio
            case "document", "documents", "doc": return .document
            case "archive", "archives": return .archive
            case "executable", "app": return .executable
            default: return .all
            }
        }()

        let sortByStr = ((req["sort_by"] as? String) ?? "name").lowercased()
        let sortColumn: SortColumn = SortColumn(rawValue: sortByStr) ?? .name
        let sortOrderStr = ((req["sort_order"] as? String) ?? (sortColumn == .mtime || sortColumn == .size ? "desc" : "asc")).lowercased()
        let sortAscending = (sortOrderStr != "desc")

        let rawLimit = (req["limit"] as? Int) ?? 50
        let limit = max(1, min(200, rawLimit))
        let rawOffset = (req["offset"] as? Int) ?? 0
        let offset = max(0, rawOffset)

        let rawExtensions = (req["extensions"] as? [String]) ?? []
        let customFilter: CustomFilter? = rawExtensions.isEmpty
            ? nil
            : CustomFilter(name: "_mcp_ext", extensions: rawExtensions)

        let pathPrefixRaw = ((req["path_prefix"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedPathPrefix: String? = pathPrefixRaw.isEmpty
            ? nil
            : AppSettings.normalizePaths([pathPrefixRaw]).first

        let searchQuery = SearchEngine.SearchQuery(
            text: queryText,
            matchPath: matchPath,
            category: customFilter == nil ? category : .all,
            sortColumn: sortColumn,
            sortAscending: sortAscending,
            matchCase: matchCase,
            useRegex: useRegex,
            customFilter: customFilter,
            foldersFirst: AppSettings.shared.foldersFirst,
            hideResultsWhenEmpty: false
        )

        let result = searchEngine.execute(query: searchQuery, index: fileIndex, isCancelled: { false })
        if let regexErr = result.regexError {
            return ["ok": false, "error": regexErr]
        }

        let allowedPrefixes: [(exact: String, slash: String)] = policy.allowedPaths.map { p in
            (p, p == "/" ? "/" : p + "/")
        }
        let reqPrefixSlash: String? = normalizedPathPrefix.map { $0 == "/" ? "/" : $0 + "/" }

        var filteredCount = 0
        var items: [[String: Any]] = []
        items.reserveCapacity(limit)

        for idx in result.matchedIndices {
            let entry = result.entries[idx]
            let dir = FileIndex.directoryPath(for: entry, in: result.directories)
            let fullPath = FileIndex.fullPath(for: entry, in: result.directories)

            if let reqExact = normalizedPathPrefix, let reqSlash = reqPrefixSlash {
                if fullPath != reqExact && !fullPath.hasPrefix(reqSlash) && dir != reqExact && !dir.hasPrefix(reqSlash) {
                    continue
                }
            }

            if !allowedPrefixes.isEmpty {
                let allowed = allowedPrefixes.contains { p in
                    p.exact == "/" || fullPath == p.exact || fullPath.hasPrefix(p.slash)
                }
                if !allowed { continue }
            }

            if policy.hideSensitivePaths && Self.isSensitivePath(fullPath: fullPath, name: entry.name) {
                continue
            }

            if filteredCount >= offset && items.count < limit {
                items.append([
                    "name": entry.name,
                    "path": fullPath,
                    "directory": dir,
                    "size": entry.size,
                    "is_directory": entry.isDirectory,
                    "mtime": entry.mtime,
                    "ctime": entry.ctime
                ])
            }
            filteredCount += 1
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        return [
            "ok": true,
            "total_matched": filteredCount,
            "returned_count": items.count,
            "offset": offset,
            "elapsed_ms": (elapsedMs * 100).rounded() / 100,
            "items": items
        ]
    }

    public static func isSensitivePath(fullPath: String, name: String) -> Bool {
        let lowerName = name.lowercased()
        if sensitiveExactNames.contains(lowerName) {
            return true
        }
        if lowerName.hasSuffix(".pem") || lowerName.hasSuffix(".key") || lowerName.hasSuffix(".p12") || lowerName.hasSuffix(".keychain-db") {
            return true
        }
        let lowerPath = fullPath.lowercased()
        for seg in sensitivePathSegments {
            if lowerPath.contains(seg) {
                return true
            }
        }
        if lowerPath.hasSuffix("/.ssh") || lowerPath.hasSuffix("/.gnupg") || lowerPath.hasSuffix("/.aws") || lowerPath.hasSuffix("/.kube") {
            return true
        }
        return false
    }
}

/// 轻量级本地 Unix Socket 客户端，供 MCP stdio 桥接进程调用 Anything 主进程。
public enum LocalIPCClient {
    public static func send(
        request: [String: Any],
        socketPath: String = LocalIPCServer.defaultSocketPath,
        timeoutSeconds: Int = 5
    ) -> [String: Any] {
        guard var payload = try? JSONSerialization.data(withJSONObject: request, options: []) else {
            return ["ok": false, "error": "Failed to encode IPC request"]
        }
        payload.append(0x0A)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return ["ok": false, "error": "Failed to create Unix socket"]
        }
        defer { close(fd) }

        var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8Path = Array(socketPath.utf8)
        guard utf8Path.count < maxLen else {
            return ["ok": false, "error": "Socket path too long"]
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for i in 0..<utf8Path.count {
                raw[i] = utf8Path[i]
            }
        }

        let connectRes = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectRes == 0 else {
            return [
                "ok": false,
                "error": "无法连接到 Anything 本地服务（\(socketPath)）。请确认 Anything 已启动并在「设置 → MCP 接口」中开启了本地 MCP 查询服务。"
            ]
        }

        payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var totalSent = 0
            while totalSent < raw.count {
                let sent = write(fd, base.advanced(by: totalSent), raw.count - totalSent)
                if sent <= 0 { break }
                totalSent += sent
            }
        }

        var responseData = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            responseData.append(contentsOf: chunk[0..<n])
            if chunk[0..<n].contains(0x0A) {
                break
            }
        }

        guard let obj = try? JSONSerialization.jsonObject(with: responseData, options: []),
              let dict = obj as? [String: Any] else {
            return ["ok": false, "error": "Invalid JSON response from Anything IPC server"]
        }
        return dict
    }
}
