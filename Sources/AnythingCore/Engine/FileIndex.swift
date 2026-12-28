import Foundation

/// 只读连续内存搜索加速区（Struct-of-Arrays + 连续 UTF-8 字节池）。
/// 同时维护小写字节池（不区分大小写）与原始字节池（区分大小写），
/// 搜索扫描与排序全程零 ARC、零 String 堆跳转，支持多核无锁分片并发读取。
public final class SearchArena {
    public let nameBytes: [UInt8]
    public let nameOffsets: [UInt32]
    public let rawNameBytes: [UInt8]
    public let rawNameOffsets: [UInt32]
    public let dirBytes: [UInt8]
    public let dirOffsets: [UInt32]
    public let rawDirBytes: [UInt8]
    public let rawDirOffsets: [UInt32]
    public let parentIndices: [Int32]
    public let sizes: [Int64]
    public let mtimes: [Int64]
    public let ctimes: [Int64]
    public let isDirectories: [UInt8]
    public let categoryMasks: [UInt8]

    public init(directories: [String], entries: [FileEntry]) {
        let dirCount = directories.count
        let entryCount = entries.count

        var dBytes: [UInt8] = []
        dBytes.reserveCapacity(dirCount * 40)
        var dOffsets: [UInt32] = []
        dOffsets.reserveCapacity(dirCount + 1)
        dOffsets.append(0)

        var rdBytes: [UInt8] = []
        rdBytes.reserveCapacity(dirCount * 40)
        var rdOffsets: [UInt32] = []
        rdOffsets.reserveCapacity(dirCount + 1)
        rdOffsets.append(0)

        for dir in directories {
            Self.appendLowerAndRawUTF8(dir, lowerInto: &dBytes, rawInto: &rdBytes)
            dOffsets.append(UInt32(dBytes.count))
            rdOffsets.append(UInt32(rdBytes.count))
        }

        var nBytes: [UInt8] = []
        nBytes.reserveCapacity(entryCount * 20)
        var nOffsets: [UInt32] = []
        nOffsets.reserveCapacity(entryCount + 1)
        nOffsets.append(0)

        var rnBytes: [UInt8] = []
        rnBytes.reserveCapacity(entryCount * 20)
        var rnOffsets: [UInt32] = []
        rnOffsets.reserveCapacity(entryCount + 1)
        rnOffsets.append(0)

        var pIndices: [Int32] = []
        pIndices.reserveCapacity(entryCount)
        var sz: [Int64] = []
        sz.reserveCapacity(entryCount)
        var mt: [Int64] = []
        mt.reserveCapacity(entryCount)
        var ct: [Int64] = []
        ct.reserveCapacity(entryCount)
        var isDirs: [UInt8] = []
        isDirs.reserveCapacity(entryCount)
        var catMasks: [UInt8] = []
        catMasks.reserveCapacity(entryCount)

        for e in entries {
            Self.appendLowerAndRawUTF8(e.name, lowerInto: &nBytes, rawInto: &rnBytes)
            nOffsets.append(UInt32(nBytes.count))
            rnOffsets.append(UInt32(rnBytes.count))
            pIndices.append(e.parentIndex)
            sz.append(e.size)
            mt.append(e.mtime)
            ct.append(e.ctime)
            isDirs.append(e.isDirectory ? 1 : 0)
            catMasks.append(FileCategory.categoryMask(for: e))
        }

        self.dirBytes = dBytes
        self.dirOffsets = dOffsets
        self.rawDirBytes = rdBytes
        self.rawDirOffsets = rdOffsets
        self.nameBytes = nBytes
        self.nameOffsets = nOffsets
        self.rawNameBytes = rnBytes
        self.rawNameOffsets = rnOffsets
        self.parentIndices = pIndices
        self.sizes = sz
        self.mtimes = mt
        self.ctimes = ct
        self.isDirectories = isDirs
        self.categoryMasks = catMasks
    }

    @inline(__always)
    private static func appendLowerAndRawUTF8(_ str: String, lowerInto: inout [UInt8], rawInto: inout [UInt8]) {
        var s = str
        let appendedASCII: Bool = s.withUTF8 { utf8 in
            for b in utf8 {
                if b >= 128 { return false }
            }
            for b in utf8 {
                rawInto.append(b)
                lowerInto.append((b >= 65 && b <= 90) ? (b &+ 32) : b)
            }
            return true
        }
        if !appendedASCII {
            rawInto.append(contentsOf: str.utf8)
            lowerInto.append(contentsOf: str.lowercased().utf8)
        }
    }
}

/// 内存文件索引 + 二进制磁盘快照（持久化 FSEvents Event ID 与配置指纹，支持毫秒级启动增量同步）。
/// 目录路径去重保存在 `directories` 数组中，`FileEntry.parentIndex` 指向它。
public final class FileIndex {
    public private(set) var directories: [String] = []
    public private(set) var entries: [FileEntry] = []
    public private(set) var lastScanDate: Date?
    public private(set) var lastFSEventID: UInt64 = 0
    public private(set) var optionsFingerprint: UInt64 = 0
    private var _version: UInt64 = 0
    private var cachedArena: SearchArena?
    private var cachedArenaVersion: UInt64 = UInt64.max

    private var directoryToIndex: [String: Int32] = [:]
    private let lock = NSLock()

    public init() {}

    /// 索引变更版本号（每次索引发生实质变化时递增，用于避免重复搜索）
    public var version: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _version
    }

    /// 更新最新已同步的 FSEvents Event ID
    public func updateLastFSEventID(_ eventID: UInt64) {
        guard eventID > 0 else { return }
        lock.lock()
        if eventID > lastFSEventID {
            lastFSEventID = eventID
        }
        lock.unlock()
    }

    /// 索引快照魔数与格式版本号
    private static let snapshotMagic: UInt32 = 0x414E5954 // "ANYT"
    private static let snapshotVersion: UInt32 = 1

    public static var snapshotURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("Anything", isDirectory: true)
        return dir.appendingPathComponent("index.bin")
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    public var directoryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return directories.count
    }

    /// 用全量扫描结果替换当前内存索引（O(1) 替换，directoryToIndex 延迟到增量更新时按需构建）
    public func replaceAll(
        directories newDirs: [String],
        entries newEntries: [FileEntry],
        date: Date = Date(),
        fsEventID: UInt64 = 0,
        optionsFingerprint: UInt64 = 0
    ) {
        lock.lock()
        self.directories = newDirs
        self.entries = newEntries
        self.directoryToIndex.removeAll(keepingCapacity: false)
        self.lastScanDate = date
        if fsEventID > 0 {
            self.lastFSEventID = fsEventID
        }
        if optionsFingerprint > 0 {
            self.optionsFingerprint = optionsFingerprint
        }
        self._version &+= 1
        self.cachedArena = nil
        lock.unlock()
    }

    private func ensureDirectoryIndexLocked() {
        guard directoryToIndex.isEmpty && !directories.isEmpty else { return }
        directoryToIndex.reserveCapacity(directories.count)
        for (idx, dir) in directories.enumerated() {
            directoryToIndex[dir] = Int32(idx)
        }
    }

    /// 读取当前快照引用（Swift Array 为 COW，锁内拷贝引用开销极低）
    public func snapshot() -> (directories: [String], entries: [FileEntry]) {
        lock.lock()
        defer { lock.unlock() }
        return (directories, entries)
    }

    /// 闲时节约内存：释放 `SearchArena` 加速缓冲区，下次搜索时按需自动重建
    public func releaseSearchArena() {
        lock.lock()
        cachedArena = nil
        cachedArenaVersion = UInt64.max
        lock.unlock()
    }

    /// 读取当前快照及对应的只读 `SearchArena`（按需懒构建并在同版本下零开销复用）
    public func snapshotWithArena() -> (directories: [String], entries: [FileEntry], arena: SearchArena) {
        lock.lock()
        let dirs = directories
        let ents = entries
        let ver = _version
        if let arena = cachedArena, cachedArenaVersion == ver {
            lock.unlock()
            return (dirs, ents, arena)
        }
        lock.unlock()

        let built = SearchArena(directories: dirs, entries: ents)

        lock.lock()
        if _version == ver {
            cachedArena = built
            cachedArenaVersion = ver
        }
        lock.unlock()
        return (dirs, ents, built)
    }

    /// 增量更新单个目录（替换该目录直接子项）
    @discardableResult
    public func updateDirectory(path: String, newDirectEntries: [FileEntry]) -> Bool {
        batchUpdateDirectories([path: newDirectEntries])
    }

    /// 批量增量更新多个目录，单次遍历移除旧条目，避免 O(K*N) 扫描；返回是否发生实质变更
    @discardableResult
    public func batchUpdateDirectories(_ updates: [String: [FileEntry]]) -> Bool {
        guard !updates.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        ensureDirectoryIndexLocked()

        var affectedIndices = Set<Int32>()
        affectedIndices.reserveCapacity(updates.count)
        var resolvedUpdates: [(parentIdx: Int32, entries: [FileEntry])] = []
        resolvedUpdates.reserveCapacity(updates.count)

        for (path, newDirectEntries) in updates {
            let parentIdx: Int32
            if let existing = directoryToIndex[path] {
                parentIdx = existing
            } else {
                if newDirectEntries.isEmpty { continue }
                parentIdx = Int32(directories.count)
                directories.append(path)
                directoryToIndex[path] = parentIdx
            }
            affectedIndices.insert(parentIdx)
            resolvedUpdates.append((parentIdx, newDirectEntries))
        }

        guard !affectedIndices.isEmpty else { return false }

        var oldByParent: [Int32: [FileEntry]] = [:]
        for e in entries where affectedIndices.contains(e.parentIndex) {
            oldByParent[e.parentIndex, default: []].append(e)
        }

        var actuallyChanged = false
        for (parentIdx, newList) in resolvedUpdates {
            let oldList = oldByParent[parentIdx] ?? []
            if oldList.count != newList.count {
                actuallyChanged = true
                break
            }
            let oldSig = Set(oldList.map { "\($0.name)|\($0.size)|\($0.mtime)|\($0.flags.rawValue)" })
            let newSig = Set(newList.map { "\($0.name)|\($0.size)|\($0.mtime)|\($0.flags.rawValue)" })
            if oldSig != newSig {
                actuallyChanged = true
                break
            }
        }

        guard actuallyChanged else { return false }

        entries.removeAll(where: { affectedIndices.contains($0.parentIndex) })

        for (parentIdx, list) in resolvedUpdates {
            for item in list {
                entries.append(
                    FileEntry(
                        name: item.name,
                        parentIndex: parentIdx,
                        size: item.size,
                        mtime: item.mtime,
                        ctime: item.ctime,
                        flags: item.flags
                    )
                )
            }
        }
        _version &+= 1
        return true
    }

    /// 移除已删除的路径（若为目录则同时清除其子孙目录条目）；返回是否发生实质变更
    @discardableResult
    public func removePath(_ path: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        ensureDirectoryIndexLocked()

        let beforeCount = entries.count
        let nsPath = path as NSString
        let parentPath = nsPath.deletingLastPathComponent
        let fileName = nsPath.lastPathComponent

        if let parentIdx = directoryToIndex[parentPath] {
            entries.removeAll { $0.parentIndex == parentIdx && $0.name == fileName }
        }

        let prefix = path.hasSuffix("/") ? path : path + "/"
        var removedDirIndices = Set<Int32>()
        for (idx, dir) in directories.enumerated() {
            if dir == path || dir.hasPrefix(prefix) {
                removedDirIndices.insert(Int32(idx))
            }
        }
        if !removedDirIndices.isEmpty {
            entries.removeAll { removedDirIndices.contains($0.parentIndex) }
        }

        let changed = entries.count != beforeCount
        if changed {
            _version &+= 1
        }
        return changed
    }

    /// 应用启动期 FSEvents 变更日志增量同步（支持平铺目录更新、已删目录清理及子树替换），单次遍历完成。
    @discardableResult
    public func applyIncrementalSync(
        flatUpdates: [String: [FileEntry]],
        deletedDirectories: [String],
        subtreeReplacements: [(root: String, directories: [String], entries: [FileEntry])],
        newEventID: UInt64
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        if newEventID > lastFSEventID {
            lastFSEventID = newEventID
        }
        guard !flatUpdates.isEmpty || !deletedDirectories.isEmpty || !subtreeReplacements.isEmpty else {
            return false
        }

        ensureDirectoryIndexLocked()

        var removeParentIndices = Set<Int32>()
        var deletedNamesByParent: [Int32: Set<String>] = [:]

        for delPath in deletedDirectories {
            let ns = delPath as NSString
            if let pIdx = directoryToIndex[ns.deletingLastPathComponent] {
                deletedNamesByParent[pIdx, default: []].insert(ns.lastPathComponent)
            }
            let prefix = delPath.hasSuffix("/") ? delPath : delPath + "/"
            for (idx, dir) in directories.enumerated() {
                if dir == delPath || dir.hasPrefix(prefix) {
                    removeParentIndices.insert(Int32(idx))
                }
            }
        }

        for rep in subtreeReplacements {
            let prefix = rep.root.hasSuffix("/") ? rep.root : rep.root + "/"
            for (idx, dir) in directories.enumerated() {
                if dir == rep.root || dir.hasPrefix(prefix) {
                    removeParentIndices.insert(Int32(idx))
                }
            }
        }

        var resolvedFlat: [(parentIdx: Int32, list: [FileEntry])] = []
        resolvedFlat.reserveCapacity(flatUpdates.count)
        for (dirPath, list) in flatUpdates {
            let parentIdx: Int32
            if let existing = directoryToIndex[dirPath] {
                parentIdx = existing
                removeParentIndices.insert(existing)
            } else {
                if list.isEmpty { continue }
                parentIdx = Int32(directories.count)
                directories.append(dirPath)
                directoryToIndex[dirPath] = parentIdx
            }
            resolvedFlat.append((parentIdx, list))
        }

        if !removeParentIndices.isEmpty || !deletedNamesByParent.isEmpty {
            entries.removeAll { e in
                if removeParentIndices.contains(e.parentIndex) {
                    return true
                }
                if let delNames = deletedNamesByParent[e.parentIndex], delNames.contains(e.name) {
                    return true
                }
                return false
            }
        }

        for (parentIdx, list) in resolvedFlat {
            for item in list {
                var e = item
                e.parentIndex = parentIdx
                entries.append(e)
            }
        }

        for rep in subtreeReplacements {
            var localToGlobal = [Int32](repeating: -1, count: rep.directories.count)
            for (localIdx, dirPath) in rep.directories.enumerated() {
                if let existing = directoryToIndex[dirPath] {
                    localToGlobal[localIdx] = existing
                } else {
                    let newIdx = Int32(directories.count)
                    directories.append(dirPath)
                    directoryToIndex[dirPath] = newIdx
                    localToGlobal[localIdx] = newIdx
                }
            }
            for item in rep.entries {
                let lIdx = Int(item.parentIndex)
                guard lIdx >= 0 && lIdx < localToGlobal.count else { continue }
                var e = item
                e.parentIndex = localToGlobal[lIdx]
                entries.append(e)
            }
        }

        lastScanDate = Date()
        _version &+= 1
        cachedArena = nil
        return true
    }

    /// 获取某条目的父目录路径
    public static func directoryPath(for entry: FileEntry, in directories: [String]) -> String {
        let idx = Int(entry.parentIndex)
        guard idx >= 0 && idx < directories.count else { return "" }
        return directories[idx]
    }

    /// 获取某条目的完整路径
    public static func fullPath(for entry: FileEntry, in directories: [String]) -> String {
        let dir = directoryPath(for: entry, in: directories)
        guard !dir.isEmpty else { return entry.name }
        if dir == "/" {
            return "/\(entry.name)"
        }
        return "\(dir)/\(entry.name)"
    }

    // MARK: - 磁盘快照持久化（单次预分配高速序列化）

    public func saveSnapshot(to url: URL = FileIndex.snapshotURL) throws {
        lock.lock()
        let dirs = directories
        let ents = entries
        let timestamp = Int64(lastScanDate?.timeIntervalSince1970 ?? Date().timeIntervalSince1970)
        let savedEventID = lastFSEventID
        let savedFingerprint = optionsFingerprint
        lock.unlock()

        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        var totalBytes = 40 // header: magic(4) + version(4) + timestamp(8) + dirCount(4) + entryCount(4) + eventID(8) + fingerprint(8)
        for dir in dirs {
            totalBytes += 4 + dir.utf8.count
        }
        for e in ents {
            totalBytes += 33 + e.name.utf8.count
        }

        var data = Data(count: totalBytes)
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0

            @inline(__always) func writeU32(_ v: UInt32) {
                var le = v.littleEndian
                memcpy(base.advanced(by: offset), &le, 4)
                offset += 4
            }
            @inline(__always) func writeI32(_ v: Int32) {
                var le = v.littleEndian
                memcpy(base.advanced(by: offset), &le, 4)
                offset += 4
            }
            @inline(__always) func writeI64(_ v: Int64) {
                var le = v.littleEndian
                memcpy(base.advanced(by: offset), &le, 8)
                offset += 8
            }
            @inline(__always) func writeU64(_ v: UInt64) {
                var le = v.littleEndian
                memcpy(base.advanced(by: offset), &le, 8)
                offset += 8
            }
            @inline(__always) func writeU8(_ v: UInt8) {
                base.storeBytes(of: v, toByteOffset: offset, as: UInt8.self)
                offset += 1
            }
            @inline(__always) func writeString(_ s: String) {
                var copy = s
                let wroteFast: Bool = copy.withUTF8 { buf in
                    writeU32(UInt32(buf.count))
                    if let src = buf.baseAddress, buf.count > 0 {
                        memcpy(base.advanced(by: offset), src, buf.count)
                        offset += buf.count
                    }
                    return true
                }
                if !wroteFast {
                    let utf8 = Array(s.utf8)
                    writeU32(UInt32(utf8.count))
                    if !utf8.isEmpty {
                        utf8.withUnsafeBytes { buf in
                            if let src = buf.baseAddress {
                                memcpy(base.advanced(by: offset), src, buf.count)
                                offset += buf.count
                            }
                        }
                    }
                }
            }

            writeU32(Self.snapshotMagic)
            writeU32(Self.snapshotVersion)
            writeI64(timestamp)
            writeU32(UInt32(dirs.count))
            writeU32(UInt32(ents.count))
            writeU64(savedEventID)
            writeU64(savedFingerprint)

            for dir in dirs {
                writeString(dir)
            }

            for e in ents {
                writeI32(e.parentIndex)
                writeI64(e.size)
                writeI64(e.mtime)
                writeI64(e.ctime)
                writeU8(e.flags.rawValue)
                writeString(e.name)
            }
        }

        try data.write(to: url, options: .atomic)
    }

    public func loadSnapshot(
        from url: URL = FileIndex.snapshotURL,
        onProgress: ((Int, Int) -> Void)? = nil
    ) -> Bool {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count >= 24 else {
            return false
        }

        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            let total = raw.count
            var offset = 0

            func readU32() -> UInt32? {
                guard offset + 4 <= total else { return nil }
                let v = base.advanced(by: offset).loadUnaligned(as: UInt32.self).littleEndian
                offset += 4
                return v
            }
            func readI32() -> Int32? {
                guard offset + 4 <= total else { return nil }
                let v = base.advanced(by: offset).loadUnaligned(as: Int32.self).littleEndian
                offset += 4
                return v
            }
            func readI64() -> Int64? {
                guard offset + 8 <= total else { return nil }
                let v = base.advanced(by: offset).loadUnaligned(as: Int64.self).littleEndian
                offset += 8
                return v
            }
            func readU64() -> UInt64? {
                guard offset + 8 <= total else { return nil }
                let v = base.advanced(by: offset).loadUnaligned(as: UInt64.self).littleEndian
                offset += 8
                return v
            }
            func readU8() -> UInt8? {
                guard offset + 1 <= total else { return nil }
                let v = base.advanced(by: offset).load(as: UInt8.self)
                offset += 1
                return v
            }
            func readString() -> String? {
                guard let lenU32 = readU32() else { return nil }
                let len = Int(lenU32)
                guard offset + len <= total else { return nil }
                let slice = UnsafeRawBufferPointer(start: base.advanced(by: offset), count: len)
                offset += len
                return String(decoding: slice, as: UTF8.self)
            }

            guard readU32() == Self.snapshotMagic,
                  readU32() == Self.snapshotVersion,
                  let ts = readI64(),
                  let dirCountU32 = readU32(),
                  let entryCountU32 = readU32(),
                  let savedEventID = readU64(),
                  let savedFingerprint = readU64() else {
                return false
            }

            let remainingBytes = total - offset
            guard Int64(dirCountU32) * 4 <= Int64(remainingBytes),
                  Int64(entryCountU32) * 33 <= Int64(remainingBytes) else {
                return false
            }

            let dirCount = Int(dirCountU32)
            let entryCount = Int(entryCountU32)

            var dirs: [String] = []
            dirs.reserveCapacity(dirCount)
            for _ in 0..<dirCount {
                guard let s = readString() else { return false }
                dirs.append(s)
            }

            var ents: [FileEntry] = []
            ents.reserveCapacity(entryCount)
            for idx in 0..<entryCount {
                guard let parentIdx = readI32(),
                      let size = readI64(),
                      let mtime = readI64(),
                      let ctime = readI64(),
                      let flagsRaw = readU8(),
                      let name = readString() else {
                    return false
                }
                guard parentIdx >= -1 && parentIdx < Int32(dirCount), size >= 0 else {
                    return false
                }
                ents.append(
                    FileEntry(
                        name: name,
                        parentIndex: parentIdx,
                        size: size,
                        mtime: mtime,
                        ctime: ctime,
                        flags: FileEntry.Flags(rawValue: flagsRaw)
                    )
                )
                if let onProgress, (idx & 0x7FFF) == 0 && idx > 0 {
                    onProgress(idx, entryCount)
                }
            }

            if let onProgress {
                onProgress(entryCount, entryCount)
            }

            replaceAll(
                directories: dirs,
                entries: ents,
                date: Date(timeIntervalSince1970: TimeInterval(ts)),
                fsEventID: savedEventID,
                optionsFingerprint: savedFingerprint
            )
            return true
        }
    }
}
