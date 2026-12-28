import Foundation
import Darwin

/// 基于 Darwin `getattrlistbulk` 的多线程并行高速目录扫描引擎。
/// 采用多核工作窃取（含空闲线程感知切分）+ 每线程独立 512 KiB 复用缓冲区
/// + 零分配原始字节预过滤 + 并行分片合并，最大化压榨 Apple Silicon + APFS SSD 吞吐。
public final class FastScanner {
    public struct ScanOptions {
        public var includePaths: [String]
        public var excludePaths: [String]
        public var excludedExtensions: [String]
        public var indexAppBundleContents: Bool
        public var indexHiddenFiles: Bool
        internal let excludedExtensionSet: Set<String>

        public init(
            includePaths: [String],
            excludePaths: [String],
            indexAppBundleContents: Bool,
            indexHiddenFiles: Bool,
            excludedExtensions: [String] = []
        ) {
            self.includePaths = includePaths
            self.excludePaths = excludePaths
            let normalizedExts = CustomFilter.normalizeExtensions(excludedExtensions)
            self.excludedExtensions = normalizedExts
            self.excludedExtensionSet = Set(normalizedExts)
            self.indexAppBundleContents = indexAppBundleContents
            self.indexHiddenFiles = indexHiddenFiles
        }

        /// 64 位 FNV-1a 确定性指纹：用于判断索引配置是否变更，决定启动时能否走 FSEvents 日志增量同步
        public var fingerprint: UInt64 {
            var hash: UInt64 = 0xcbf29ce484222325
            @inline(__always) func mix(_ byte: UInt8) {
                hash ^= UInt64(byte)
                hash = hash &* 0x100000001b3
            }
            @inline(__always) func mixString(_ s: String) {
                for b in s.utf8 { mix(b) }
                mix(0xFF)
            }
            for p in AppSettings.normalizePaths(includePaths).sorted() { mixString(p) }
            mix(0xFE)
            for p in AppSettings.normalizePaths(excludePaths).sorted() { mixString(p) }
            mix(0xFE)
            for ext in excludedExtensions.sorted() { mixString(ext) }
            mix(0xFE)
            mix(indexAppBundleContents ? 1 : 0)
            mix(indexHiddenFiles ? 1 : 0)
            return hash == 0 ? 1 : hash
        }
    }

    public struct ScanResult {
        public var directories: [String]
        public var entries: [FileEntry]
        public var elapsedSeconds: Double
        public var cancelled: Bool
    }

    public init() {}

    /// 每次 `getattrlistbulk` 调用的缓冲区大小（512 KiB，大幅减少大目录 syscall 次数）
    private static let bufferSize = 512 * 1024

    /// 每线程独立结果分片，扫描期间完全无锁写入
    private final class WorkerShard {
        var directories: [String] = []
        var entries: [FileEntry] = []

        init() {
            directories.reserveCapacity(8_192)
            entries.reserveCapacity(65_536)
        }
    }

    /// 并发目录任务队列（支持空闲线程感知的工作窃取与按时间节流的进度汇报）
    private final class ParallelWorkQueue {
        let condition = NSCondition()
        var pendingDirs: [String] = []
        var activeWorkers: Int = 0
        var waitingWorkers: Int = 0
        var cancelled: Bool = false
        var totalEntries: Int = 0
        var lastProgressTime: CFAbsoluteTime = 0
        let shareThreshold: Int

        init(initialRoots: [String], workerCount: Int) {
            self.pendingDirs = initialRoots
            self.shareThreshold = workerCount * 6
        }

        /// 弹出一个待扫描目录；若队列为空且仍有活跃线程则阻塞等待，全部完成或取消时返回 nil
        func popNext(wasActive: inout Bool) -> String? {
            condition.lock()
            if wasActive {
                activeWorkers -= 1
                wasActive = false
            }

            while pendingDirs.isEmpty && !cancelled && activeWorkers > 0 {
                waitingWorkers += 1
                condition.wait()
                waitingWorkers -= 1
            }

            if cancelled || pendingDirs.isEmpty {
                condition.broadcast()
                condition.unlock()
                return nil
            }

            let dir = pendingDirs.removeLast()
            activeWorkers += 1
            wasActive = true
            condition.unlock()
            return dir
        }

        /// 将多余子目录或本地栈的一半分享给空闲线程（完全无数据竞争）
        func tryPushShared(_ dirs: ArraySlice<String>) -> Bool {
            guard !dirs.isEmpty else { return false }
            condition.lock()
            guard !cancelled, (waitingWorkers > 0 || pendingDirs.count < shareThreshold) else {
                condition.unlock()
                return false
            }
            pendingDirs.append(contentsOf: dirs)
            if dirs.count > 1 || waitingWorkers > 1 {
                condition.broadcast()
            } else {
                condition.signal()
            }
            condition.unlock()
            return true
        }

        /// 当存在空闲线程时，将当前线程本地栈的一半切分到共享队列，消除大子树尾部饥饿
        func shareHalfIfIdle(_ localStack: inout [String]) {
            guard localStack.count >= 4 else { return }
            condition.lock()
            let needWork = !cancelled && (waitingWorkers > 0 || pendingDirs.isEmpty)
            if needWork {
                let split = localStack.count / 2
                pendingDirs.append(contentsOf: localStack[split...])
                localStack.removeSubrange(split...)
                condition.broadcast()
            }
            condition.unlock()
        }

        /// 累加已扫描条目数并按 ~80ms 间隔决定是否触发进度回调
        func recordProgress(delta: Int, checkCancelled: () -> Bool) -> (shouldReport: Bool, total: Int, isCancelled: Bool) {
            let now = CFAbsoluteTimeGetCurrent()
            condition.lock()
            totalEntries += delta
            if !cancelled && checkCancelled() {
                cancelled = true
                condition.broadcast()
            }
            let isCanc = cancelled
            var shouldReport = false
            if !isCanc && (now - lastProgressTime) >= 0.08 {
                lastProgressTime = now
                shouldReport = true
            }
            let total = totalEntries
            condition.unlock()
            return (shouldReport, total, isCanc)
        }
    }

    /// 执行多线程并行全量扫描
    public func scan(
        options: ScanOptions,
        isCancelled: @escaping () -> Bool = { false },
        onProgress: ((Int, String) -> Void)? = nil
    ) -> ScanResult {
        let startTime = CFAbsoluteTimeGetCurrent()

        let normalizedIncludes = AppSettings.normalizePaths(options.includePaths)
        let normalizedExcludes = Set(AppSettings.normalizePaths(options.excludePaths))
        let excludePrefixes: [String] = normalizedExcludes.compactMap { $0 == "/" ? nil : $0 + "/" }

        let validRoots = normalizedIncludes.filter { !isExcludedWithPrefixes($0, excludes: normalizedExcludes, prefixes: excludePrefixes) }
        let dedupedRoots = deduplicateRoots(validRoots)

        guard !dedupedRoots.isEmpty else {
            return ScanResult(
                directories: [],
                entries: [],
                elapsedSeconds: CFAbsoluteTimeGetCurrent() - startTime,
                cancelled: false
            )
        }

        let cpuCount = ProcessInfo.processInfo.activeProcessorCount
        let workerCount = max(4, min(cpuCount, 16))

        let workQueue = ParallelWorkQueue(initialRoots: dedupedRoots, workerCount: workerCount)
        let shards = (0..<workerCount).map { _ in WorkerShard() }

        let group = DispatchGroup()
        let concurrentQueue = DispatchQueue(
            label: "com.local.Anything.FastScanner.Workers",
            qos: .userInitiated,
            attributes: .concurrent
        )

        for workerIdx in 0..<workerCount {
            let shard = shards[workerIdx]
            group.enter()
            concurrentQueue.async {
                defer { group.leave() }

                let rawBuffer = UnsafeMutableRawPointer.allocate(byteCount: Self.bufferSize, alignment: 8)
                defer { rawBuffer.deallocate() }

                var attrList = self.makeAttrList()
                var localStack: [String] = []
                localStack.reserveCapacity(512)
                var subDirsScratch: [String] = []
                subDirsScratch.reserveCapacity(64)

                var wasActive = false
                var unreportedEntries = 0
                var dirsSinceShareCheck = 0

                while true {
                    let dirPath: String
                    if let local = localStack.popLast() {
                        dirPath = local
                    } else if let shared = workQueue.popNext(wasActive: &wasActive) {
                        dirPath = shared
                    } else {
                        break
                    }

                    let parentIndex = Int32(shard.directories.count)
                    shard.directories.append(dirPath)

                    let beforeCount = shard.entries.count
                    subDirsScratch.removeAll(keepingCapacity: true)

                    self.scanSingleDirectory(
                        dirPath: dirPath,
                        parentIndex: parentIndex,
                        attrList: &attrList,
                        rawBuffer: rawBuffer,
                        options: options,
                        excludes: normalizedExcludes,
                        entries: &shard.entries,
                        subDirectories: &subDirsScratch
                    )

                    let added = shard.entries.count - beforeCount
                    unreportedEntries += added
                    dirsSinceShareCheck += 1

                    if !subDirsScratch.isEmpty {
                        if subDirsScratch.count > 1 && workQueue.tryPushShared(subDirsScratch[1...]) {
                            localStack.append(subDirsScratch[0])
                        } else {
                            localStack.append(contentsOf: subDirsScratch)
                        }
                    }

                    // 每处理 16 个目录检查一次是否有空闲核心等待工作，避免大子树尾部拖慢
                    if dirsSinceShareCheck >= 16 {
                        dirsSinceShareCheck = 0
                        if localStack.count >= 4 {
                            workQueue.shareHalfIfIdle(&localStack)
                        }
                    }

                    if unreportedEntries >= 8_192 {
                        let delta = unreportedEntries
                        unreportedEntries = 0
                        let status = workQueue.recordProgress(delta: delta, checkCancelled: isCancelled)
                        if status.isCancelled {
                            break
                        }
                        if status.shouldReport, let onProgress {
                            onProgress(status.total, dirPath)
                        }
                    }
                }

                if wasActive {
                    workQueue.condition.lock()
                    workQueue.activeWorkers -= 1
                    workQueue.condition.broadcast()
                    workQueue.condition.unlock()
                }
            }
        }

        group.wait()

        if workQueue.cancelled || isCancelled() {
            return ScanResult(
                directories: [],
                entries: [],
                elapsedSeconds: CFAbsoluteTimeGetCurrent() - startTime,
                cancelled: true
            )
        }

        // 计算每个分片的目录与条目偏移量
        var dirOffsets = [Int32](repeating: 0, count: workerCount)
        var entryOffsets = [Int](repeating: 0, count: workerCount)
        var totalDirs = 0
        var totalEntries = 0
        for i in 0..<workerCount {
            dirOffsets[i] = Int32(totalDirs)
            entryOffsets[i] = totalEntries
            totalDirs += shards[i].directories.count
            totalEntries += shards[i].entries.count
        }

        // 目录数相对较少（通常 < 30 万），顺序预分配合并
        var mergedDirs: [String] = []
        mergedDirs.reserveCapacity(totalDirs)
        for shard in shards {
            mergedDirs.append(contentsOf: shard.directories)
        }

        // 并行将各分片条目写入最终数组并同步修正 parentIndex，避免单线程拷贝 200 万 ARC Struct
        let mergedEntries = [FileEntry](unsafeUninitializedCapacity: totalEntries) { destBuf, initializedCount in
            guard let basePtr = destBuf.baseAddress else {
                initializedCount = 0
                return
            }
            DispatchQueue.concurrentPerform(iterations: workerCount) { i in
                let src = shards[i].entries
                guard !src.isEmpty else { return }
                let destStart = basePtr.advanced(by: entryOffsets[i])
                let dOff = dirOffsets[i]
                if dOff == 0 {
                    src.withUnsafeBufferPointer { sBuf in
                        if let sBase = sBuf.baseAddress {
                            destStart.initialize(from: sBase, count: sBuf.count)
                        }
                    }
                } else {
                    for j in 0..<src.count {
                        var e = src[j]
                        e.parentIndex &+= dOff
                        destStart.advanced(by: j).initialize(to: e)
                    }
                }
            }
            initializedCount = totalEntries
        }

        return ScanResult(
            directories: mergedDirs,
            entries: mergedEntries,
            elapsedSeconds: CFAbsoluteTimeGetCurrent() - startTime,
            cancelled: false
        )
    }

    /// 并行增量扫描一批指定目录（不递归），用于 FSEvents 日志快速同步
    public func scanDirectoriesFlatParallel(
        dirPaths: [String],
        options: ScanOptions
    ) -> (updates: [String: [FileEntry]], deletedDirs: [String]) {
        guard !dirPaths.isEmpty else { return ([:], []) }
        let normalizedExcludes = Set(AppSettings.normalizePaths(options.excludePaths))
        let prefixes = normalizedExcludes.compactMap { $0 == "/" ? nil : $0 + "/" }

        // 过滤掉被排除路径
        let validDirs = dirPaths.filter { dir in
            guard let norm = AppSettings.normalizePaths([dir]).first else { return false }
            if isExcludedWithPrefixes(norm, excludes: normalizedExcludes, prefixes: prefixes) { return false }
            if !options.indexAppBundleContents && norm.lowercased().contains(".app/") { return false }
            if !options.indexHiddenFiles {
                for comp in norm.split(separator: "/") where comp.hasPrefix(".") { return false }
            }
            return true
        }
        guard !validDirs.isEmpty else { return ([:], []) }

        let count = validDirs.count
        let workerCount = max(1, min(count, min(ProcessInfo.processInfo.activeProcessorCount, 12)))
        let chunkSize = (count + workerCount - 1) / workerCount

        var partialUpdates = [[String: [FileEntry]]](repeating: [:], count: workerCount)
        var partialDeleted = [[String]](repeating: [], count: workerCount)

        DispatchQueue.concurrentPerform(iterations: workerCount) { w in
            let start = w * chunkSize
            let end = min(count, start + chunkSize)
            guard start < end else { return }

            let rawBuffer = UnsafeMutableRawPointer.allocate(byteCount: 64 * 1024, alignment: 8)
            defer { rawBuffer.deallocate() }
            var attrList = self.makeAttrList()
            var unusedSubDirs: [String] = []
            var localUpdates: [String: [FileEntry]] = [:]
            localUpdates.reserveCapacity(end - start)
            var localDeleted: [String] = []

            for i in start..<end {
                let dir = validDirs[i]
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue {
                    var entries: [FileEntry] = []
                    entries.reserveCapacity(32)
                    unusedSubDirs.removeAll(keepingCapacity: true)
                    self.scanSingleDirectory(
                        dirPath: dir,
                        parentIndex: -1,
                        attrList: &attrList,
                        rawBuffer: rawBuffer,
                        bufferSize: 64 * 1024,
                        options: options,
                        excludes: normalizedExcludes,
                        entries: &entries,
                        subDirectories: &unusedSubDirs
                    )
                    localUpdates[dir] = entries
                } else {
                    localDeleted.append(dir)
                }
            }
            partialUpdates[w] = localUpdates
            partialDeleted[w] = localDeleted
        }

        var mergedUpdates: [String: [FileEntry]] = [:]
        mergedUpdates.reserveCapacity(count)
        var mergedDeleted: [String] = []
        for w in 0..<workerCount {
            for (k, v) in partialUpdates[w] { mergedUpdates[k] = v }
            mergedDeleted.append(contentsOf: partialDeleted[w])
        }
        return (mergedUpdates, mergedDeleted)
    }

    /// 判断给定路径是否应被排除（综合 excludePaths、.app 包开关、隐藏目录开关）
    public func isPathExcluded(_ path: String, options: ScanOptions) -> Bool {
        guard let normalizedPath = AppSettings.normalizePaths([path]).first else { return true }
        let normalizedExcludes = Set(AppSettings.normalizePaths(options.excludePaths))
        let prefixes = normalizedExcludes.compactMap { $0 == "/" ? nil : $0 + "/" }
        if isExcludedWithPrefixes(normalizedPath, excludes: normalizedExcludes, prefixes: prefixes) {
            return true
        }
        if !options.indexAppBundleContents {
            if normalizedPath.lowercased().contains(".app/") {
                return true
            }
        }
        if !options.indexHiddenFiles {
            for component in normalizedPath.split(separator: "/") {
                if component.hasPrefix(".") {
                    return true
                }
            }
        }
        return false
    }

    /// 增量扫描单个目录（不递归），用于 FSEvents 实时更新
    public func scanSingleDirectoryFlat(
        dirPath: String,
        parentIndex: Int32,
        options: ScanOptions
    ) -> [FileEntry] {
        guard !isPathExcluded(dirPath, options: options) else { return [] }
        let normalizedExcludes = Set(AppSettings.normalizePaths(options.excludePaths))

        let flatBufSize = 64 * 1024
        let rawBuffer = UnsafeMutableRawPointer.allocate(byteCount: flatBufSize, alignment: 8)
        defer { rawBuffer.deallocate() }

        var attrList = makeAttrList()
        var entries: [FileEntry] = []
        entries.reserveCapacity(64)
        var unusedSubDirs: [String] = []

        scanSingleDirectory(
            dirPath: dirPath,
            parentIndex: parentIndex,
            attrList: &attrList,
            rawBuffer: rawBuffer,
            bufferSize: flatBufSize,
            options: options,
            excludes: normalizedExcludes,
            entries: &entries,
            subDirectories: &unusedSubDirs
        )

        return entries
    }

    private func makeAttrList() -> attrlist {
        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrList.commonattr =
            attrgroup_t(ATTR_CMN_RETURNED_ATTRS) |
            attrgroup_t(ATTR_CMN_NAME) |
            attrgroup_t(ATTR_CMN_OBJTYPE) |
            attrgroup_t(ATTR_CMN_CRTIME) |
            attrgroup_t(ATTR_CMN_MODTIME) |
            attrgroup_t(ATTR_CMN_ACCESSMASK)
        attrList.fileattr = attrgroup_t(ATTR_FILE_DATALENGTH)
        return attrList
    }

    private func scanSingleDirectory(
        dirPath: String,
        parentIndex: Int32,
        attrList: inout attrlist,
        rawBuffer: UnsafeMutableRawPointer,
        bufferSize: Int = FastScanner.bufferSize,
        options: ScanOptions,
        excludes: Set<String>,
        entries: inout [FileEntry],
        subDirectories: inout [String]
    ) {
        let fd = open(dirPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return }
        defer { close(fd) }

        let isRoot = (dirPath == "/")
        let indexHidden = options.indexHiddenFiles
        let indexAppBundle = options.indexAppBundleContents
        let hasExcludedExts = !options.excludedExtensionSet.isEmpty

        while true {
            let ret = getattrlistbulk(fd, &attrList, rawBuffer, bufferSize, 0)
            if ret <= 0 {
                break
            }

            var entryPtr = rawBuffer
            let bufferEnd = rawBuffer.advanced(by: bufferSize)
            for _ in 0..<ret {
                guard entryPtr.advanced(by: MemoryLayout<UInt32>.size) <= bufferEnd else { break }
                let entryLength = entryPtr.loadUnaligned(as: UInt32.self)
                guard entryLength >= 4 else { break }
                let intLength = Int(entryLength)
                guard intLength <= entryPtr.distance(to: bufferEnd) else { break }
                let entryEnd = entryPtr.advanced(by: intLength)

                var cursor = entryPtr.advanced(by: 4)

                // 1. ATTR_CMN_RETURNED_ATTRS (20 bytes)
                guard cursor.advanced(by: MemoryLayout<attribute_set_t>.size) <= entryEnd else {
                    entryPtr = entryEnd
                    continue
                }
                let returned = cursor.loadUnaligned(as: attribute_set_t.self)
                cursor = cursor.advanced(by: MemoryLayout<attribute_set_t>.size)

                // 2. ATTR_CMN_NAME（先保留原始字节指针，过滤后再构造 Swift String，避免无效分配）
                var namePtr: UnsafePointer<UInt8>? = nil
                var nameByteCount: Int = 0
                if (returned.commonattr & attrgroup_t(ATTR_CMN_NAME)) != 0 {
                    guard cursor.advanced(by: MemoryLayout<attrreference_t>.size) <= entryEnd else {
                        entryPtr = entryEnd
                        continue
                    }
                    let refStart = cursor
                    let nameRef = refStart.loadUnaligned(as: attrreference_t.self)
                    cursor = cursor.advanced(by: MemoryLayout<attrreference_t>.size)

                    let offset = Int(nameRef.attr_dataoffset)
                    let length = Int(nameRef.attr_length)
                    if offset >= 0 && length > 0 && offset <= refStart.distance(to: entryEnd) {
                        let maxReadable = refStart.distance(to: entryEnd) - offset
                        let safeLength = min(length, maxReadable)
                        if safeLength > 0 {
                            let ptr = refStart.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
                            let bc = ptr[safeLength - 1] == 0 ? safeLength - 1 : safeLength
                            if bc > 0 {
                                namePtr = UnsafePointer(ptr)
                                nameByteCount = bc
                            }
                        }
                    }
                }

                // 零分配预过滤：跳过空名称、"."、".." 以及未启用索引的隐藏文件
                guard let nPtr = namePtr, nameByteCount > 0 else {
                    entryPtr = entryEnd
                    continue
                }
                let firstByte = nPtr[0]
                let isHidden = (firstByte == 0x2E) // '.'
                if isHidden {
                    if nameByteCount == 1 {
                        entryPtr = entryEnd
                        continue
                    }
                    if nameByteCount == 2 && nPtr[1] == 0x2E {
                        entryPtr = entryEnd
                        continue
                    }
                    if !indexHidden {
                        entryPtr = entryEnd
                        continue
                    }
                }

                // 3. ATTR_CMN_OBJTYPE
                var objType: UInt32 = UInt32(VNON.rawValue)
                if (returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE)) != 0 {
                    guard cursor.advanced(by: MemoryLayout<UInt32>.size) <= entryEnd else {
                        entryPtr = entryEnd
                        continue
                    }
                    objType = cursor.loadUnaligned(as: UInt32.self)
                    cursor = cursor.advanced(by: MemoryLayout<UInt32>.size)
                }

                // 4. ATTR_CMN_CRTIME
                var ctime: Int64 = 0
                if (returned.commonattr & attrgroup_t(ATTR_CMN_CRTIME)) != 0 {
                    guard cursor.advanced(by: MemoryLayout<timespec>.size) <= entryEnd else {
                        entryPtr = entryEnd
                        continue
                    }
                    let ts = cursor.loadUnaligned(as: timespec.self)
                    ctime = Int64(ts.tv_sec)
                    cursor = cursor.advanced(by: MemoryLayout<timespec>.size)
                }

                // 5. ATTR_CMN_MODTIME
                var mtime: Int64 = 0
                if (returned.commonattr & attrgroup_t(ATTR_CMN_MODTIME)) != 0 {
                    guard cursor.advanced(by: MemoryLayout<timespec>.size) <= entryEnd else {
                        entryPtr = entryEnd
                        continue
                    }
                    let ts = cursor.loadUnaligned(as: timespec.self)
                    mtime = Int64(ts.tv_sec)
                    cursor = cursor.advanced(by: MemoryLayout<timespec>.size)
                }

                // 6. ATTR_CMN_ACCESSMASK
                var accessMask: UInt32 = 0
                if (returned.commonattr & attrgroup_t(ATTR_CMN_ACCESSMASK)) != 0 {
                    guard cursor.advanced(by: MemoryLayout<UInt32>.size) <= entryEnd else {
                        entryPtr = entryEnd
                        continue
                    }
                    accessMask = cursor.loadUnaligned(as: UInt32.self)
                    cursor = cursor.advanced(by: MemoryLayout<UInt32>.size)
                }

                // 7. ATTR_FILE_DATALENGTH (仅普通文件返回)
                var fileSize: Int64 = 0
                if (returned.fileattr & attrgroup_t(ATTR_FILE_DATALENGTH)) != 0 {
                    guard cursor.advanced(by: MemoryLayout<Int64>.size) <= entryEnd else {
                        entryPtr = entryEnd
                        continue
                    }
                    fileSize = cursor.loadUnaligned(as: Int64.self)
                    cursor = cursor.advanced(by: MemoryLayout<Int64>.size)
                }

                entryPtr = entryEnd

                let isDir = (objType == UInt32(VDIR.rawValue))
                let isLink = (objType == UInt32(VLNK.rawValue))

                // 零分配检查 ".app" 后缀
                let isAppBundle: Bool
                if isDir && nameByteCount >= 4 {
                    isAppBundle =
                        nPtr[nameByteCount - 4] == 0x2E &&
                        (nPtr[nameByteCount - 3] | 0x20) == 0x61 &&
                        (nPtr[nameByteCount - 2] | 0x20) == 0x70 &&
                        (nPtr[nameByteCount - 1] | 0x20) == 0x70
                } else {
                    isAppBundle = false
                }

                let name = String(decoding: UnsafeBufferPointer(start: nPtr, count: nameByteCount), as: UTF8.self)

                // KAUTH_VNODE_EXECUTE = 1 << 7 (0x80)
                let isExec = !isDir && !isLink && (accessMask & 0x80) != 0

                var flags: FileEntry.Flags = []
                if isDir { flags.insert(.isDirectory) }
                if isHidden { flags.insert(.isHidden) }
                if isLink { flags.insert(.isSymlink) }
                if isExec { flags.insert(.isExecutable) }
                if isAppBundle { flags.insert(.isAppBundle) }

                let entry = FileEntry(
                    name: name,
                    parentIndex: parentIndex,
                    size: isDir ? 0 : fileSize,
                    mtime: mtime,
                    ctime: ctime,
                    flags: flags
                )
                if !isDir && hasExcludedExts {
                    let ext = entry.fileExtensionLowercased
                    if !ext.isEmpty && options.excludedExtensionSet.contains(ext) {
                        continue
                    }
                }
                entries.append(entry)

                // 自顶向下遍历：只需 O(1) 查 excludes.contains(childPath)
                if isDir && !isLink {
                    if isAppBundle && !indexAppBundle {
                        continue
                    }
                    let childPath = isRoot ? "/\(name)" : "\(dirPath)/\(name)"
                    if !excludes.contains(childPath) {
                        subDirectories.append(childPath)
                    }
                }
            }
        }
    }

    private func isExcludedWithPrefixes(_ path: String, excludes: Set<String>, prefixes: [String]) -> Bool {
        if excludes.contains(path) {
            return true
        }
        for prefix in prefixes {
            if path.hasPrefix(prefix) {
                return true
            }
        }
        return false
    }

    /// 去除重复或被更浅根目录包含的子根目录，保证树形遍历不重不漏
    private func deduplicateRoots(_ roots: [String]) -> [String] {
        let sorted = roots.sorted { $0.count < $1.count }
        var result: [String] = []
        result.reserveCapacity(sorted.count)
        for root in sorted {
            let covered = result.contains { existing in
                if existing == "/" { return true }
                return root == existing || root.hasPrefix(existing + "/")
            }
            if !covered {
                result.append(root)
            }
        }
        return result
    }
}
