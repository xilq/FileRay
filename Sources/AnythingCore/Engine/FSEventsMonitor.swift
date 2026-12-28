import Foundation
import CoreServices

/// 基于 CoreServices `FSEvents` 的实时文件系统监听与离线变更日志重放引擎。
/// 1. 实时监听：将短时间内的大量变更路径去重合并，防抖回调给索引进行增量更新，并持续记录最新 Event ID。
/// 2. 离线日志重放（对标 Windows Everything 的 NTFS USN Journal）：启动时向 macOS `fseventsd`
///    查询自上次快照 Event ID 以来的历史变更目录，仅增量重扫变更目录，实现毫秒级启动同步。
public final class FSEventsMonitor {
    public struct ReplayResult {
        public var requiresFullScan: Bool
        public var changedDirectories: [String]
        public var subtreeRescanDirectories: [String]
        public var latestEventID: UInt64
    }

    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "com.local.Anything.FSEvents", qos: .utility)
    private let stateLock = NSLock()
    private var pendingPaths = Set<String>()
    private var debounceWorkItem: DispatchWorkItem?
    private var isStopped = false
    private var _latestEventID: UInt64 = 0
    private let onDirectoriesChanged: ([String]) -> Void

    public init(onDirectoriesChanged: @escaping ([String]) -> Void) {
        self.onDirectoriesChanged = onDirectoriesChanged
    }

    deinit {
        stop()
    }

    /// 获取当前系统全局 FSEvents Event ID（全量扫描开始前调用，避免扫描窗口期遗漏变更）
    public static func currentSystemEventID() -> UInt64 {
        UInt64(FSEventsGetCurrentEventId())
    }

    /// 实时监听已消费到的最新 Event ID
    public var latestEventID: UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _latestEventID > 0 ? _latestEventID : Self.currentSystemEventID()
    }

    /// 通过 macOS `fseventsd` 持久化变更日志重放自 `eventID` 以来的历史目录变更，直到收到 `HistoryDone`。
    public static func replayChangesSince(
        eventID: UInt64,
        paths: [String],
        timeoutSeconds: Double = 5.0,
        completion: @escaping (ReplayResult) -> Void
    ) {
        let normalized = AppSettings.normalizePaths(paths)
        let currentNow = currentSystemEventID()
        guard eventID > 0, eventID <= currentNow, !normalized.isEmpty else {
            completion(ReplayResult(
                requiresFullScan: true,
                changedDirectories: [],
                subtreeRescanDirectories: [],
                latestEventID: currentNow
            ))
            return
        }

        // 如果系统自上次快照以来没有任何事件递增，直接零开销完成！
        if eventID == currentNow {
            completion(ReplayResult(
                requiresFullScan: false,
                changedDirectories: [],
                subtreeRescanDirectories: [],
                latestEventID: currentNow
            ))
            return
        }

        final class ReplayState {
            let lock = NSLock()
            var finished = false
            var requiresFullScan = false
            var changedDirs = Set<String>()
            var subtreeDirs = Set<String>()
            var maxEventID: UInt64
            var stream: FSEventStreamRef?
            let completion: (ReplayResult) -> Void

            init(startID: UInt64, completion: @escaping (ReplayResult) -> Void) {
                self.maxEventID = startID
                self.completion = completion
            }

            func finish(forceFullScan: Bool = false) {
                lock.lock()
                guard !finished else {
                    lock.unlock()
                    return
                }
                finished = true
                if forceFullScan {
                    requiresFullScan = true
                }
                let result = ReplayResult(
                    requiresFullScan: requiresFullScan,
                    changedDirectories: Array(changedDirs),
                    subtreeRescanDirectories: Array(subtreeDirs),
                    latestEventID: max(maxEventID, FSEventsMonitor.currentSystemEventID())
                )
                let activeStream = stream
                stream = nil
                lock.unlock()

                if let activeStream {
                    FSEventStreamStop(activeStream)
                    FSEventStreamInvalidate(activeStream)
                    FSEventStreamRelease(activeStream)
                }
                completion(result)
            }
        }

        let state = ReplayState(startID: eventID, completion: completion)
        let replayQueue = DispatchQueue(label: "com.local.Anything.FSEvents.Replay", qos: .userInitiated)

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passRetained(state).toOpaque(),
            retain: nil,
            release: { ptr in
                guard let ptr else { return }
                Unmanaged<ReplayState>.fromOpaque(ptr).release()
            },
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, eventIds in
            guard let info else { return }
            let st = Unmanaged<ReplayState>.fromOpaque(info).takeUnretainedValue()
            let cfPaths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
            let count = min(numEvents, CFArrayGetCount(cfPaths))

            var hitHistoryDone = false
            var hitFatal = false

            st.lock.lock()
            if st.finished {
                st.lock.unlock()
                return
            }
            for i in 0..<count {
                let flags = eventFlags[i]
                let eid = UInt64(eventIds[i])
                if eid > st.maxEventID && eid != UInt64(kFSEventStreamEventIdSinceNow) {
                    st.maxEventID = eid
                }

                if (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)) != 0 {
                    hitHistoryDone = true
                    continue
                }
                if (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagEventIdsWrapped)) != 0 ||
                    (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)) != 0 {
                    hitFatal = true
                    break
                }
                if (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped)) != 0 ||
                    (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped)) != 0 {
                    hitFatal = true
                    break
                }

                guard let ptr = CFArrayGetValueAtIndex(cfPaths, i) else { continue }
                let rawPath = Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
                let normalizedPath = rawPath.count > 1 && rawPath.hasSuffix("/")
                    ? String(rawPath.dropLast())
                    : rawPath

                if (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)) != 0 {
                    st.subtreeDirs.insert(normalizedPath)
                } else {
                    st.changedDirs.insert(normalizedPath)
                }
            }
            st.lock.unlock()

            if hitFatal {
                st.finish(forceFullScan: true)
            } else if hitHistoryDone {
                st.finish(forceFullScan: false)
            }
        }

        // 目录级日志重放 + NoDefer：fseventsd 直接吐出合并后的历史变更目录并紧跟 HistoryDone
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagNoDefer
        )

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            normalized as CFArray,
            FSEventStreamEventId(eventID),
            0.0,
            flags
        ) else {
            state.finish(forceFullScan: true)
            return
        }

        state.lock.lock()
        state.stream = stream
        state.lock.unlock()

        FSEventStreamSetDispatchQueue(stream, replayQueue)
        if !FSEventStreamStart(stream) {
            state.finish(forceFullScan: true)
            return
        }

        // 超时兜底，确保绝不会因系统日志异常阻塞启动
        replayQueue.asyncAfter(deadline: .now() + timeoutSeconds) {
            state.finish(forceFullScan: true)
        }
    }

    public func start(paths: [String]) {
        stop()
        let normalized = AppSettings.normalizePaths(paths)
        guard !normalized.isEmpty else { return }

        stateLock.lock()
        isStopped = false
        _latestEventID = Self.currentSystemEventID()
        stateLock.unlock()

        let pathsToWatch = normalized as CFArray
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, _, eventIds in
            guard let info else { return }
            let monitor = Unmanaged<FSEventsMonitor>.fromOpaque(info).takeUnretainedValue()
            let cfPaths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
            let count = min(numEvents, CFArrayGetCount(cfPaths))
            var changed: [String] = []
            changed.reserveCapacity(count)
            var maxID: UInt64 = 0
            for i in 0..<count {
                let eid = UInt64(eventIds[i])
                if eid > maxID && eid != UInt64(kFSEventStreamEventIdSinceNow) {
                    maxID = eid
                }
                if let ptr = CFArrayGetValueAtIndex(cfPaths, i) {
                    let str = Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
                    changed.append(str)
                }
            }
            monitor.enqueue(changed, latestEventID: maxID)
        }

        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagFileEvents
        )

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            1.0,
            flags
        ) else {
            return
        }

        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
    }

    public func stop() {
        stateLock.lock()
        isStopped = true
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        pendingPaths.removeAll()
        let activeStream = stream
        stream = nil
        stateLock.unlock()

        if let activeStream {
            FSEventStreamStop(activeStream)
            FSEventStreamInvalidate(activeStream)
            FSEventStreamRelease(activeStream)
        }
    }

    private func enqueue(_ paths: [String], latestEventID: UInt64) {
        var dirs: [String] = []
        dirs.reserveCapacity(paths.count)
        for raw in paths {
            var dir = raw
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: raw, isDirectory: &isDir) {
                if !isDir.boolValue {
                    dir = (raw as NSString).deletingLastPathComponent
                }
            } else {
                dir = (raw as NSString).deletingLastPathComponent
            }
            if !dir.isEmpty {
                dirs.append(dir)
            }
        }
        guard !dirs.isEmpty else { return }

        stateLock.lock()
        guard !isStopped else {
            stateLock.unlock()
            return
        }
        if latestEventID > _latestEventID {
            _latestEventID = latestEventID
        }
        for d in dirs {
            pendingPaths.insert(d)
        }
        debounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            guard !self.isStopped else {
                self.pendingPaths.removeAll()
                self.stateLock.unlock()
                return
            }
            let batch = Array(self.pendingPaths)
            self.pendingPaths.removeAll()
            self.stateLock.unlock()
            guard !batch.isEmpty else { return }
            self.onDirectoriesChanged(batch)
        }
        debounceWorkItem = work
        stateLock.unlock()

        queue.asyncAfter(deadline: .now() + 1.5, execute: work)
    }
}
